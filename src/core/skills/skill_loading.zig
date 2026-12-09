const std = @import("std");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const skill_contract = @import("skill_contract.zig");
const skill_runtime = @import("skill_runtime.zig");

const Allocator = std.mem.Allocator;
pub const LoadSkillsError = Allocator.Error;

pub const LoadedSkills = struct {
    dir: []u8 = &.{},
    skills: []skill_runtime.Skill = &.{},
    diagnostics: []skill_runtime.SkillDiagnostic = &.{},
    /// The mod pins `skills` were read through. Adopting the loaded skills moves them into the catalog.
    mod_pins: ?skill_runtime.ModPinsSet = null,

    pub fn deinit(self: *LoadedSkills, alloc: Allocator) void {
        if (self.dir.len > 0) alloc.free(self.dir);
        skill_runtime.freeSkills(alloc, self.skills);
        skill_runtime.freeSkillDiagnostics(alloc, self.diagnostics);
        skill_runtime.deinitModPins(alloc, &self.mod_pins);
        self.* = .{};
    }
};

pub fn resolveSkillsHome(alloc: Allocator) Allocator.Error!?[]u8 {
    const configured_home = io_mod.homeDir() orelse return null;
    return io_mod.realpathAlloc(alloc, configured_home) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => try alloc.dupe(u8, configured_home),
    };
}

/// The managed skills directory under the configured HOME, or null without
/// one. The caller owns the returned path.
pub fn resolveManagedSkillsDir(alloc: Allocator) Allocator.Error!?[]u8 {
    const home = (try resolveSkillsHome(alloc)) orelse return null;
    defer alloc.free(home);
    return try managedSkillsDirFor(alloc, home, profile_paths.txHomeParent());
}

/// The managed skills directory. With `TX_HOME`, the folder that holds it is
/// resolved as `resolveSkillsHome` resolves HOME, so a symlinked parent such
/// as macOS's /tmp does not make a missing skills folder read as a symlinked
/// root. The caller owns the returned path.
fn managedSkillsDirFor(alloc: Allocator, home: []const u8, tx_home_parent: ?[]const u8) Allocator.Error![]u8 {
    const parent = tx_home_parent orelse return try profile_paths.managedSkillsDir(alloc, home);
    const real_parent = io_mod.realpathAlloc(alloc, parent) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return try profile_paths.managedSkillsDir(alloc, home),
    };
    defer alloc.free(real_parent);
    return try profile_paths.managedSkillsDirIn(alloc, real_parent);
}

pub fn loadSkills(
    alloc: Allocator,
    workspace_root: []const u8,
    root_policy: skill_contract.RootPolicy,
) LoadSkillsError!LoadedSkills {
    const home = (try resolveSkillsHome(alloc)) orelse return .{};
    defer alloc.free(home);
    const dir = try managedSkillsDirFor(alloc, home, profile_paths.txHomeParent());
    errdefer alloc.free(dir);
    var discovery = try skill_runtime.loadDiscoveryWithMods(alloc, workspace_root, home, dir, root_policy);
    errdefer discovery.deinit(alloc);

    return .{
        .dir = dir,
        .skills = discovery.skills,
        .diagnostics = discovery.diagnostics,
        .mod_pins = discovery.mod_pins,
    };
}

const TestHome = struct {
    alloc: Allocator,
    map: std.process.Environ.Map,

    fn deinit(self: *TestHome) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};
