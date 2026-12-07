const std = @import("std");

const UpdateChannel = enum { stable, dev };

const WasmSurface = enum {
    none,
    core,
    term,
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sanitize_thread = b.option(
        bool,
        "sanitize-thread",
        "Build fx and its tests with ThreadSanitizer",
    ) orelse false;

    const git_commit = readGitCommit(b);
    const build_number = readBuildNumber(b);
    const app_version = readAppVersion(b);
    const update_channel = b.option(UpdateChannel, "update-channel", "Build update channel (stable or dev)") orelse .stable;

    const build_options = b.addOptions();
    build_options.addOption([]const u8, "git_commit", git_commit);
    build_options.addOption(u32, "build_number", build_number);
    build_options.addOption([]const u8, "app_version", app_version);
    build_options.addOption([]const u8, "update_channel", @tagName(update_channel));
    build_options.addOption(WasmSurface, "wasm_surface", .none);
    // Whether this is a libfx artifact, which leaves out what only the fx
    // binary uses, such as its E2E test controls.
    build_options.addOption(bool, "libfx", false);
    build_options.addOption(bool, "trace_log", true);
    build_options.addOption(bool, "builtin_tools", true);
    // Whether this build runs libfx's ACP kernel (fx-core.wasm and the
    // Node addon). Its switches are then constants, so the branches it
    // never takes are not compiled in. `fx acp` and fx-term.wasm run the
    // full kernel; unit tests set the switches per config
    // (src/core/cli/acp_runner.zig).
    build_options.addOption(bool, "libfx_kernel", false);
    build_options.addOption([]const u8, "google_oauth_client_secret", readGoogleOAuthClientSecret(b));

    const exe = b.addExecutable(.{
        .name = "tx",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .stack_check = false,
            .stack_protector = false,
            // A sanitized build keeps its frame pointers and symbols, so race
            // reports show whole stacks and name the code.
            .omit_frame_pointer = !sanitize_thread,
            .unwind_tables = .none,
            .error_tracing = false,
            .strip = optimize != .debug and !sanitize_thread,
            .sanitize_thread = sanitize_thread,
        }),
    });
    exe.root_module.addImport("build_options", build_options.createModule());
    const session_manager = addSessionManager(b, exe.root_module, target, optimize, null);
    session_manager.sanitize_thread = sanitize_thread;

    attachColdBlobs(b, exe.root_module);
    b.installArtifact(exe);
    // Upstream scripts still look for the original executable name.
    b.getInstallStep().dependOn(&b.addInstallArtifact(exe, .{ .dest_sub_path = "fx" }).step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run Tx");
    run_step.dependOn(&run_cmd.step);

    const test_filters = b.option([]const []const u8, "test-filter", "Only build and run tests whose names contain one of these") orelse &.{};
    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
        .filters = test_filters,
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    if (sanitize_thread and target.result.os.tag == .linux and
        (target.result.cpu.arch == .x86_64 or target.result.cpu.arch == .aarch64))
    {
        // Lets ThreadSanitizer see pages that `mremap` releases (see the
        // file). fx reaches it through the session manager.
        const tsan_mremap = b.addObject(.{
            .name = "tsan_mremap",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/tsan_mremap.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .sanitize_thread = true,
            }),
        });
        session_manager.addObject(tsan_mremap);
    }

    b.step("test", "Run Tx's tests (src/tx_tests.zig)").dependOn(&run_exe_tests.step);
    b.step("test-fx", "Same as `test`").dependOn(&run_exe_tests.step);
}

fn readGitCommit(b: *std.Build) []const u8 {
    // The configure cache cannot see a new commit, so rerun configure.
    b.graph.poisonCache();
    const out = switch (b.runFallible(
        &.{ "git", "rev-parse", "--short=12", "HEAD" },
        .{ .stderr_behavior = .ignore },
    )) {
        .success => |stdout| stdout,
        .spawn_failed, .bad_exit_code, .crashed => return "unknown",
    };
    const trimmed = std.mem.trim(u8, out, " \t\r\n");
    return b.allocator.dupe(u8, trimmed) catch "unknown";
}

/// The build's number: how many commits main's first-parent history holds up
/// to HEAD, so a later commit on main always has a higher number. The dev
/// channel installs only a higher one (`update_target.Target.shouldInstall`).
/// 0 when unknown, such as in a shallow checkout, where the count is wrong.
fn readBuildNumber(b: *std.Build) u32 {
    const shallow = switch (b.runFallible(
        &.{ "git", "rev-parse", "--is-shallow-repository" },
        .{ .stderr_behavior = .ignore },
    )) {
        .success => |stdout| stdout,
        .spawn_failed, .bad_exit_code, .crashed => return 0,
    };
    if (!std.mem.eql(u8, std.mem.trim(u8, shallow, " \t\r\n"), "false")) return 0;
    const out = switch (b.runFallible(
        &.{ "git", "rev-list", "--count", "--first-parent", "HEAD" },
        .{ .stderr_behavior = .ignore },
    )) {
        .success => |stdout| stdout,
        .spawn_failed, .bad_exit_code, .crashed => return 0,
    };
    return std.fmt.parseInt(u32, std.mem.trim(u8, out, " \t\r\n"), 10) catch 0;
}

/// The session manager as its own module, rooted at its API. It imports
/// nothing but its own options, and a file cannot belong to two modules, so
/// fx reaches it only through `@import("session_manager")`. Its fault and
/// trace hooks (`hooks`) stay compiled out.
fn addSessionManager(
    b: *std.Build,
    importer: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    single_threaded: ?bool,
) *std.Build.Module {
    const options = b.addOptions();
    options.addOption(bool, "hooks", false);
    options.addOptionPathUntracked("trace_dir", b.graph.path(.install_prefix, "session-manager-traces"));
    options.addOptionPathUntracked("src_dir", b.path("src/core/session_manager"));
    const module = b.createModule(.{
        .root_source_file = b.path("src/core/session_manager/api.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .single_threaded = single_threaded,
    });
    module.addImport("build_options", options.createModule());
    importer.addImport("session_manager", module);
    return module;
}

/// fx's Google Desktop OAuth client secret, which stays out of the source:
/// the `google-oauth-client-secret` option, else FX_GOOGLE_OAUTH_CLIENT_SECRET
/// (release workflows set it), else the git-ignored
/// `.google-oauth-client-secret` file for hand builds. Empty when none is
/// set; plan sign-in then says the build has no Google client secret.
fn readGoogleOAuthClientSecret(b: *std.Build) []const u8 {
    const value = b.option(
        []const u8,
        "google-oauth-client-secret",
        "fx's Google Desktop OAuth client secret, for Google AI Ultra plan sign-in",
    ) orelse b.graph.environ_map.get("FX_GOOGLE_OAUTH_CLIENT_SECRET") orelse readGoogleOAuthClientSecretFile(b);
    return std.mem.trim(u8, value, " \t\r\n");
}

fn readGoogleOAuthClientSecretFile(b: *std.Build) []const u8 {
    const path = b.pathJoin(&.{ b.root.sub_path, ".google-oauth-client-secret" });
    return b.root.root_dir.handle.readFileAlloc(b.graph.io, path, b.allocator, .limited(4096)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => std.debug.panic("could not read .google-oauth-client-secret: {t}", .{err}),
    };
}

fn readAppVersion(b: *std.Build) []const u8 {
    b.dependOnFileContents(b.path("src/main.zig"));
    const main_path = b.pathJoin(&.{ b.root.sub_path, "src/main.zig" });
    const bytes = b.root.root_dir.handle.readFileAlloc(b.graph.io, main_path, b.allocator, .limited(1024 * 1024)) catch
        @panic("could not read src/main.zig to resolve app version");
    defer b.allocator.free(bytes);

    const prefix = "pub const version = \"";
    const start = (std.mem.find(u8, bytes, prefix) orelse
        @panic("could not find pub const version in src/main.zig")) + prefix.len;
    const end_rel = std.mem.findScalar(u8, bytes[start..], '"') orelse
        @panic("could not parse pub const version in src/main.zig");
    return b.allocator.dupe(u8, bytes[start .. start + end_rel]) catch
        @panic("could not allocate app version");
}

var cached_cold_blobs: ?*std.Build.Module = null;

fn attachColdBlobs(b: *std.Build, mod: *std.Build.Module) void {
    const cold_blobs = cached_cold_blobs orelse blk: {
        const created = @import("build_cold_blobs.zig").addModule(b);
        cached_cold_blobs = created;
        break :blk created;
    };
    mod.addImport("cold_blobs", cold_blobs);
}
