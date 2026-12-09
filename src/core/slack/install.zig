const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const text_utils = @import("../shared/text_utils.zig");
const builtin = @import("builtin");
const oauth = @import("../auth/oauth.zig");
const io = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const browser = @import("../auth/browser_callback.zig");
const login_flow = @import("../auth/login_flow.zig");
const terminal_hangup = @import("../shared/terminal_hangup.zig");
const transport_mod = @import("../auth/oauth_transport.zig");
const host = @import("../hosts/host.zig");
const output = @import("../output/output_contracts.zig");
const json_decode = @import("../shared/json_decode.zig");
const cli_flags = @import("../cli/cli_flags.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const Allocator = std.mem.Allocator;
const callback_path = "/api/slack/oauth/callback";
const bot_scope = "app_mentions:read";
const authorization_lifetime: std.Io.Clock.Duration = .{ .raw = .fromSeconds(300), .clock = .boot };

pub const Action = enum { install, status, refresh };
pub const Options = struct { action: Action, format: output.OutputFormat = .text };
pub fn parse(args: []const [:0]const u8) !Options {
    var action: ?Action = null;
    var format: output.OutputFormat = .text;
    var parser: cli_flags.Parser = .init(command_specs.packed_slack_options, args);
    while (parser.next() catch return error.InvalidSlackArguments) |item| switch (item) {
        .positional => |word| {
            if (action != null) return error.InvalidSlackArguments;
            action = std.meta.stringToEnum(Action, word) orelse return error.InvalidSlackArguments;
        },
        .option => format = .json,
    };
    return .{ .action = action orelse return error.InvalidSlackArguments, .format = format };
}

const Config = struct { client_id: []const u8, app_id: []const u8, team_id: []const u8, redirect_uri: []const u8, scope: []const u8 };
const Installation = struct {
    version: u8 = 1,
    bridge_origin: []const u8,
    client_id: []const u8,
    app_id: []const u8,
    team_id: []const u8,
    bot_user_id: []const u8,
    bot_id: []const u8,
    installed_by: []const u8,
    scope: []const u8,
    access_token: []const u8,
    refresh_token: ?[]const u8,
    expires_at_ms: ?i64,
    refresh_expires_at_ms: ?i64,
};

// The caller supplies an arena; the returned snapshot borrows its allocations.
pub fn run(alloc: Allocator, action: Action, transport: transport_mod.Provider, opener: host.UrlOpener) !output.SlackSnapshot {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SlackInstallationUnsupported;
    const test_bridge = if (action == .status) null else try testBridgeOrigin();
    const home = io.homeDir() orelse return error.HomeNotSet;
    var home_dir = io.VerifiedDir{ .dir = try std.Io.Dir.openDirAbsolute(io.getIo(), profile_paths.rootParent(home), .{ .iterate = true }) };
    defer home_dir.close();
    var root = try io.openOrCreateVerifiedPrivateDir(&home_dir, profile_paths.rootName());
    defer root.close();
    var dir = try io.openOrCreateVerifiedPrivateDir(&root, "slack");
    defer dir.close();
    var lock = try io.acquireTimedAdvisoryLock(&dir, "installation.lock", 2_000);
    defer lock.release();
    const previous = try load(alloc, &dir);
    const origin = test_bridge orelse return snapshot(action, previous);
    if (previous) |value| {
        if (!std.mem.eql(u8, value.bridge_origin, origin)) return error.SlackInstallationOriginMismatch;
    }
    if (action == .refresh and previous == null) return error.SlackInstallationMissing;
    // Checked before the config request, so a hung-up terminal ends the install with no request.
    if (action == .install) try failIfTerminalsHungUp();
    const config_url = try fmt_rt.allocPrint(alloc, "{s}/api/slack/install/config", .{origin});
    // The bridge answers with JSON strings, which `validate_config` then checks,
    // so a field as an array of numbers is refused.
    const config = (try json_decode.text_only.parseFromSlice(Config, alloc, try request(alloc, transport, .get, config_url, null, null, .stops_at_cancel), .{ .allocate = .alloc_always })).value;
    const callback_url = try fmt_rt.allocPrint(alloc, "{s}{s}", .{ origin, callback_path });
    try validate_config(config, callback_url);
    const token_url = try fmt_rt.allocPrint(alloc, "{s}/api/oauth.v2.access", .{origin});
    const identity_url = try fmt_rt.allocPrint(alloc, "{s}/api/auth.test", .{origin});
    var form: std.Io.Writer.Allocating = .init(alloc);
    try append(&form.writer, "client_id", config.client_id, true);
    var accepted: ?browser.Accepted(oauth.FormCallback) = null;
    var saved = false;
    defer if (accepted) |*value| {
        respond_completion(value.stream, origin, saved) catch {};
        value.deinit();
    };
    if (action == .install) {
        const deadline = std.Io.Clock.Timestamp.fromNow(io.getIo(), authorization_lifetime);
        var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var listener = try address.listen(io.getIo(), .{ .reuse_address = false });
        defer listener.deinit(io.getIo());
        var entropy: [32]u8 = undefined;
        try io.getIo().randomSecure(&entropy);
        var verifier_buf: [43]u8 = undefined;
        const verifier = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).encode(&verifier_buf, &entropy);
        defer std.crypto.secureZero(u8, @volatileCast(verifier_buf[0..]));
        defer std.crypto.secureZero(u8, @volatileCast(entropy[0..]));
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(verifier, &digest, .{});
        var challenge_buf: [43]u8 = undefined;
        const challenge = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).encode(&challenge_buf, &digest);
        try io.getIo().randomSecure(&entropy);
        var state_buf: [43]u8 = undefined;
        const state = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).encode(&state_buf, &entropy);
        const start_url = try fmt_rt.allocPrint(alloc, "{s}/api/slack/install?state={s}&challenge={s}&port={d}", .{ origin, state, challenge, listener.socket.address.getPort() });
        // Checked before the message, so a hung-up terminal ends quietly with no output and no browser.
        try failIfTerminalsHungUp();
        try writeProgress("Authorize the workspace installation in your browser. Keep tx running.\n");
        if (io.getenv("TX_NO_OPEN_BROWSER") != null or !try opener.open(alloc, start_url)) {
            try writeProgress(try fmt_rt.allocPrint(alloc, "Open on this computer: {s}\n", .{start_url}));
        }
        var context = oauth.FormCallbackContext{
            .expected_state = state,
            .invalid_error = error.InvalidSlackCallback,
            .require_visible_ascii = true,
            .max_value_bytes = 8192,
        };
        var cancelled: std.atomic.Value(bool) = .init(false);
        while (accepted == null) {
            if (deadline.durationFromNow(io.getIo()).raw.nanoseconds <= 0) return error.SlackAuthorizationExpired;
            try failIfTerminalsHungUp();
            accepted = try browser.await_form(oauth.FormCallback, oauth.parseFormCallback, alloc, &listener, &context, &cancelled, null, origin);
        }
        if (deadline.durationFromNow(io.getIo()).raw.nanoseconds <= 0) return error.SlackAuthorizationExpired;
        if (accepted.?.callback.denied) return error.SlackAuthorizationDenied;
        try append(&form.writer, "redirect_uri", callback_url, false);
        try append(&form.writer, "code", accepted.?.callback.code.?, false);
        try append(&form.writer, "code_verifier", verifier, false);
    } else {
        const current = previous.?;
        if (!std.mem.eql(u8, current.client_id, config.client_id) or !std.mem.eql(u8, current.app_id, config.app_id) or !std.mem.eql(u8, current.team_id, config.team_id)) return error.SlackInstallationIdentityMismatch;
        const refresh = current.refresh_token orelse return snapshot(action, previous);
        if (current.refresh_expires_at_ms.? <= io.milliTimestamp()) return error.SlackRefreshExpired;
        try append(&form.writer, "grant_type", "refresh_token", false);
        try append(&form.writer, "refresh_token", refresh, false);
    }
    const issued_at = io.milliTimestamp();
    const exchange = try request(alloc, transport, .post_form, token_url, form.written(), null, .runs_once_sent);
    var record = try installation(alloc, exchange, config, origin, if (action == .refresh) previous else null, issued_at);
    const authorization = try fmt_rt.allocPrint(alloc, "Bearer {s}", .{record.access_token});
    const identity = try request(alloc, transport, .post_form, identity_url, "", authorization, .runs_once_sent);
    try validate_identity(alloc, identity, &record, if (action == .refresh) previous else null);
    var serialized: std.Io.Writer.Allocating = .init(alloc);
    try text_utils.writeJsonCompact(record, &serialized.writer);
    try io.durableReplaceVerified(alloc, &dir, "installation.json", serialized.written());
    saved = true;
    return snapshot(action, record);
}

/// Writes a prompt to stderr, which carries it because `--json` owns stdout. A
/// terminal that hung up ends the run, and so does a closed reader, as the
/// `login` writes do (`tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`).
fn writeProgress(text: []const u8) !void {
    std.Io.File.stderr().writeStreamingAll(io.getIo(), text) catch |err| {
        if (err == error.BrokenPipe) return error.OutputReaderGone;
        if (terminal_hangup.terminalGone(std.posix.STDERR_FILENO, err)) return error.TerminalHungUp;
        return err;
    };
}

/// Ends the browser wait when stdin, stdout, or stderr is a terminal that hung
/// up. stdin and stdout are checked as `login` checks them; stderr is checked
/// too, because the prompt goes there.
fn failIfTerminalsHungUp() error{TerminalHungUp}!void {
    try login_flow.failIfTerminalHungUp(std.posix.STDIN_FILENO, std.posix.STDOUT_FILENO);
    if (terminal_hangup.terminalHungUp(std.posix.STDERR_FILENO)) return error.TerminalHungUp;
}

fn respond_completion(stream: std.Io.net.Stream, origin: []const u8, saved: bool) !void {
    var buffer: [1024]u8 = undefined;
    var writer = stream.writer(io.getIo(), &buffer);
    try fmt_rt.print(
        &writer.interface,
        "HTTP/1.1 303 See Other\r\n" ++
            "Location: {s}/api/slack/install/complete?result={s}\r\n" ++
            "Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\n" ++
            "Content-Length: 0\r\nConnection: close\r\n\r\n",
        .{ origin, if (saved) "success" else "failed" },
    );
    try writer.interface.flush();
}

fn testBridgeOrigin() ![]const u8 {
    const origin = io.getenv("TX_TEST_SLACK_ORIGIN") orelse return error.SlackBridgeUnavailable;
    const prefix = "http://127.0.0.1:";
    if (!std.mem.startsWith(u8, origin, prefix)) return error.InvalidSlackTestOrigin;
    const digits = origin[prefix.len..];
    for (digits) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidSlackTestOrigin;
    const port = std.fmt.parseInt(u16, digits, 10) catch return error.InvalidSlackTestOrigin;
    if (port < 1024) return error.InvalidSlackTestOrigin;
    return origin;
}

/// How a cancel from the caller's transport ends a request.
const OnCancel = enum {
    stops_at_cancel,
    /// The code or refresh exchange and the identity check after it. Once
    /// the exchange is sent, Slack has spent the code or rotated the refresh
    /// token, so both run to their end and the new tokens are saved
    /// (`transport_mod.Request.outlives_cancel`).
    runs_once_sent,
};

fn request(alloc: Allocator, transport: transport_mod.Provider, method: transport_mod.Method, url: []const u8, payload: ?[]const u8, authorization: ?[]const u8, on_cancel: OnCancel) ![]u8 {
    var response = try transport.execute(alloc, .{
        .method = method,
        .url = url,
        .payload = payload,
        .authorization = authorization,
        .deadline = .{ .raw = std.Io.Clock.awake.now(io.getIo()).addDuration(.fromSeconds(15)), .clock = .awake },
        .outlives_cancel = on_cancel == .runs_once_sent,
    });
    if (response.disposition != .accepted or response.body.len > 65536) {
        response.deinit(alloc);
        return error.SlackRequestFailed;
    }
    return response.takeBody();
}

fn valid_id(value: []const u8, prefixes: []const u8) bool {
    if (value.len < 2 or value.len > 64 or std.mem.findScalar(u8, prefixes, value[0]) == null) return false;
    for (value[1..]) |c| if (!std.ascii.isUpper(c) and !std.ascii.isDigit(c)) return false;
    return true;
}

fn validate_config(value: Config, callback_url: []const u8) !void {
    var digits = std.mem.splitScalar(u8, value.client_id, '.');
    var count: usize = 0;
    while (digits.next()) |part| {
        if (part.len == 0 or part.len > 32) return error.InvalidSlackConfiguration;
        for (part) |c| if (!std.ascii.isDigit(c)) return error.InvalidSlackConfiguration;
        count += 1;
    }
    if (count != 2 or !valid_id(value.app_id, "A") or !valid_id(value.team_id, "T") or !std.mem.eql(u8, value.scope, bot_scope) or !std.mem.eql(u8, value.redirect_uri, callback_url)) return error.InvalidSlackConfiguration;
}

fn object(alloc: Allocator, bytes: []const u8) !std.json.ObjectMap {
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{ .allocate = .alloc_always });
    if (parsed.value != .object) return error.InvalidSlackResponse;
    const value = parsed.value.object;
    const ok = value.get("ok") orelse return error.InvalidSlackResponse;
    if (ok != .bool or !ok.bool) return error.SlackRequestFailed;
    return value;
}

fn string(value: std.json.ObjectMap, key: []const u8) ![]const u8 {
    const entry = value.get(key) orelse return error.InvalidSlackResponse;
    if (entry != .string or entry.string.len == 0 or entry.string.len > 4096) return error.InvalidSlackResponse;
    for (entry.string) |c| if (c < 0x21 or c > 0x7e) return error.InvalidSlackResponse;
    return entry.string;
}

fn identity_field(value: std.json.ObjectMap, key: []const u8, previous: ?[]const u8) ![]const u8 {
    if (!value.contains(key)) return previous orelse error.InvalidSlackResponse;
    return string(value, key);
}

fn installation(alloc: Allocator, bytes: []const u8, config: Config, origin: []const u8, previous: ?Installation, now: i64) !Installation {
    const value = try object(alloc, bytes);
    const token_type = try identity_field(value, "token_type", if (previous != null) "bot" else null);
    const scope = try identity_field(value, "scope", if (previous) |old| old.scope else null);
    const app_id = try identity_field(value, "app_id", if (previous) |old| old.app_id else null);
    const bot_user_id = try identity_field(value, "bot_user_id", if (previous) |old| old.bot_user_id else null);
    var team_id = if (previous) |old| old.team_id else @as([]const u8, "");
    if (value.get("team")) |team| {
        if (team != .object) return error.InvalidSlackResponse;
        team_id = try string(team.object, "id");
    }
    if (!std.mem.eql(u8, token_type, "bot") or !std.mem.eql(u8, scope, bot_scope) or
        !std.mem.eql(u8, app_id, config.app_id) or !std.mem.eql(u8, team_id, config.team_id) or !valid_id(bot_user_id, "UW")) return error.SlackInstallationIdentityMismatch;
    if (value.get("is_enterprise_install")) |enterprise| {
        if (enterprise != .bool or enterprise.bool) return error.SlackInstallationIdentityMismatch;
    }
    if (previous) |old| if (!std.mem.eql(u8, bot_user_id, old.bot_user_id)) return error.SlackInstallationIdentityMismatch;
    const installed_by = if (previous) |old| old.installed_by else blk: {
        const authorizer = value.get("authed_user") orelse return error.InvalidSlackResponse;
        if (authorizer != .object) return error.InvalidSlackResponse;
        break :blk try string(authorizer.object, "id");
    };
    if (!valid_id(installed_by, "UW")) return error.InvalidSlackResponse;
    const rotating = value.contains("refresh_token") or value.contains("expires_in");
    var expires: ?i64 = null;
    var refresh: ?[]const u8 = null;
    if (rotating) {
        refresh = try string(value, "refresh_token");
        const expiry = value.get("expires_in") orelse return error.InvalidSlackResponse;
        if (expiry != .integer or expiry.integer <= 0 or expiry.integer > 86400) return error.InvalidSlackResponse;
        expires = now + expiry.integer * 1000;
    } else if (previous) |old| {
        if (old.refresh_token != null) return error.InvalidSlackResponse;
    }
    return .{ .bridge_origin = origin, .client_id = config.client_id, .app_id = app_id, .team_id = team_id, .bot_user_id = bot_user_id, .bot_id = "", .installed_by = installed_by, .scope = scope, .access_token = try string(value, "access_token"), .refresh_token = refresh, .expires_at_ms = expires, .refresh_expires_at_ms = if (rotating) now + 30 * 86400_000 else null };
}

fn validate_identity(alloc: Allocator, bytes: []const u8, record: *Installation, previous: ?Installation) !void {
    const value = try object(alloc, bytes);
    const bot_id = try string(value, "bot_id");
    if (!valid_id(bot_id, "B") or !std.mem.eql(u8, try string(value, "team_id"), record.team_id) or !std.mem.eql(u8, try string(value, "user_id"), record.bot_user_id)) return error.SlackInstallationIdentityMismatch;
    if (value.get("is_enterprise_install")) |enterprise| if (enterprise != .bool or enterprise.bool) return error.SlackInstallationIdentityMismatch;
    if (previous) |old| if (!std.mem.eql(u8, bot_id, old.bot_id)) return error.SlackInstallationIdentityMismatch;
    record.bot_id = bot_id;
}

fn load(alloc: Allocator, dir: *io.VerifiedDir) !?Installation {
    var file = io.openExistingReadOnlyRegularFile(dir.dir, "installation.json", .no_follow) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io.getIo());
    const stat = try file.stat(io.getIo());
    if (stat.kind != .file or stat.nlink != 1 or stat.permissions.toMode() & 0o777 != 0o600) return error.UnsafeSlackCredentialFile;
    const bytes = try io.readFileToEnd(alloc, &file, 65536);
    return try decode(alloc, bytes);
}

/// The installation a saved `installation.json` holds, when tx could have
/// written it. Every text tx saves here is visible ASCII (`string`,
/// `validate_config`), written as a JSON string, so one saved as an array of
/// numbers is not tx's. The result belongs to `alloc`, an arena.
fn decode(alloc: Allocator, bytes: []const u8) !Installation {
    const record = (try json_decode.text_only.parseFromSlice(Installation, alloc, bytes, .{ .allocate = .alloc_always })).value;
    if (record.version != 1 or !valid_id(record.app_id, "A") or !valid_id(record.team_id, "T") or !valid_id(record.bot_user_id, "UW") or !valid_id(record.bot_id, "B") or !valid_id(record.installed_by, "UW") or !std.mem.eql(u8, record.scope, bot_scope) or record.access_token.len == 0 or
        (record.refresh_token != null) != (record.expires_at_ms != null) or (record.refresh_token != null) != (record.refresh_expires_at_ms != null)) return error.InvalidSlackCredentialFile;
    return record;
}

fn snapshot(action: Action, record: ?Installation) output.SlackSnapshot {
    return .{ .action = @tagName(action), .installed = record != null, .app_id = if (record) |r| r.app_id else null, .team_id = if (record) |r| r.team_id else null, .bot_user_id = if (record) |r| r.bot_user_id else null, .expires_at_ms = if (record) |r| r.expires_at_ms else null, .refresh_expires_at_ms = if (record) |r| r.refresh_expires_at_ms else null };
}

fn append(writer: *std.Io.Writer, key: []const u8, value: []const u8, first: bool) !void {
    if (!first) try writer.writeByte('&');
    try writer.print("{s}=", .{key});
    for (value) |byte| {
        if (std.ascii.isAlphanumeric(byte) or std.mem.findScalar(u8, "-_.~", byte) != null) try writer.writeByte(byte) else try writer.print("%{X:0>2}", .{byte});
    }
}
