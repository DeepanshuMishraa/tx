//! Version detection core. Events are the client's actions, and effects are
//! the detection messages to send. Pure: no I/O, clock, allocation, or globals.
//!
//! The client's versions live in `Config`. A server's version lists arrive as
//! a `Listed` mask over them, so the core never stores the server's strings.
//! The `classify*` functions turn a server's answer into an event, and the
//! `write*` functions build the detection messages.
//!
//! TLA+ model: `tests/tla/mcp/Era.tla`.

const std = @import("std");
const trace = @import("../io/trace.zig");
const wire = @import("../protocol/wire.zig");

pub const max_preferred = 8;

pub const State = enum { unknown, probing, initializing, modern, legacy, failed };

pub const Config = struct {
    /// Modern versions, most preferred first.
    preferred: []const []const u8 = &.{"2026-07-28"},
    /// The 2025-era versions `initialize` may agree on, newest first. The
    /// first is the one offered.
    legacy: []const []const u8 = &.{ "2025-11-25", "2025-06-18", "2025-03-26" },
    probe_timeout_ms: u32 = 10_000,
};

/// Which of the client's versions a server listed.
pub const Listed = struct {
    /// Bit i stands for `Config.preferred[i]`.
    preferred: u8 = 0,
    legacy: bool = false,

    pub fn has(listed: Listed, index: usize) bool {
        return listed.preferred & (@as(u8, 1) << @intCast(index)) != 0;
    }
};

/// A version as the core sees it: one of the client's, by index, or another.
pub const Version = union(enum) {
    none,
    /// Index into `Config.legacy`.
    legacy: u8,
    /// Index into `Config.preferred`.
    preferred: u8,
    other,
};

/// The version string for `version`, if it is one of the client's.
pub fn versionName(config: Config, version: Version) ?[]const u8 {
    return switch (version) {
        .legacy => |i| config.legacy[i],
        .preferred => |i| config.preferred[i],
        .none, .other => null,
    };
}

pub const Failure = enum {
    /// The server lists no version the client supports.
    no_shared_version,
    /// -32020 or -32021: a modern server that won't serve this client.
    rejected,
    /// A server that answered like a modern one stopped answering.
    went_quiet,
    /// initialize was answered with a version other than the legacy one.
    unsupported_version,
    /// initialize was rejected, or never answered.
    initialize_failed,
};

pub const Event = union(enum) {
    /// A new server process is running.
    process_started,
    detect_requested,
    discover_result: Listed,
    /// The probe got -32022.
    unsupported_version: Listed,
    /// The probe got -32020 or -32021.
    modern_rejection,
    /// The probe got any other error, or an error without an id.
    legacy_answer,
    /// HTTP only: the probe got 404 with -32601, from a modern server
    /// that doesn't implement discovery. It is served with the probe's version.
    discover_not_implemented,
    /// The probe's timer. A timer from an earlier probe changes nothing.
    probe_timer_fired: u32,
    /// The version initialize was answered with.
    initialize_result: Version,
    /// initialize was rejected; true when the error hints at a modern server.
    initialize_error: bool,
    initialize_timed_out,
    /// An operation request is about to go out; `Output.meta` says what it carries.
    operation_sent,
    /// An operation request got -32022.
    operation_version_rejected: Listed,
};

pub const Effect = union(enum) {
    /// Send server/discover with `Config.preferred[index]`.
    send_discover: u8,
    send_initialize,
    send_initialized,
    arm_probe_timer: struct { probe: u32, after_ms: u32 },
    /// Requests may go out, on a modern server with this version or on a legacy one.
    ready: Version,
    failed: Failure,
};

/// The version an operation request carried, for the trace.
pub const Meta = union(enum) {
    unset,
    none,
    preferred: u8,
};

pub const Pending = enum { none, discover, initialize };

/// The model's variables after a step, for the trace.
pub const Projection = struct {
    version: Version,
    pending: Pending,
    modern_seen: bool,
    process: u32,
    last_meta: Meta,
};

pub const Transition = struct {
    event: []const u8,
    from: State,
    to: State,
    listed: ?Listed = null,
    result_version: ?Version = null,
    hint: ?bool = null,
    /// The event isn't enabled in the model here, so nothing changed.
    ignored: bool = false,
    state: Projection,
};

pub const max_effects = 2;

pub const Output = struct {
    effect_buffer: [max_effects]Effect = undefined,
    effect_count: usize = 0,
    /// For `operation_sent`: the version the request carries.
    meta: ?Version = null,
    /// Null for a timer from an earlier probe, which is no model step.
    transition: ?Transition = null,

    pub fn effects(output: *const Output) []const Effect {
        return output.effect_buffer[0..output.effect_count];
    }

    fn push(output: *Output, effect: Effect) void {
        std.debug.assert(output.effect_count < max_effects);
        output.effect_buffer[output.effect_count] = effect;
        output.effect_count += 1;
    }
};

pub const StepError = error{
    /// Operation requests wait until detection finishes.
    NotReady,
};

pub const Detector = struct {
    config: Config,
    state: State = .unknown,
    version: Version = .none,
    tried: [max_preferred]u8 = @splat(0),
    pending: Pending = .none,
    advertised: Listed = .{},
    process: u32 = 0,
    last_meta: Meta = .unset,
    modern_seen: bool = false,
    /// Counts probes, so a timer from an earlier one is recognized.
    probe: u32 = 0,
    failure: ?Failure = null,

    pub fn init(config: Config) Detector {
        std.debug.assert(config.preferred.len > 0 and config.preferred.len <= max_preferred);
        return .{ .config = config };
    }

    pub fn ready(d: *const Detector) bool {
        return d.state == .modern or d.state == .legacy;
    }

    /// Applies one event. Resets `out` first. Errors leave the detector unchanged.
    pub fn step(d: *Detector, event: Event, out: *Output) StepError!void {
        out.* = .{};
        const from = d.state;
        var ignored = false;
        switch (event) {
            .process_started => d.* = .{ .config = d.config, .process = d.process + 1, .probe = d.probe },
            .detect_requested => {
                if (d.state == .unknown and d.process > 0) d.startProbe(0, out) else ignored = true;
            },
            .discover_result => |listed| {
                if (d.pending != .discover) {
                    ignored = true;
                } else {
                    d.advertised = listed;
                    d.modern_seen = true;
                    if (d.firstShared(listed)) |index| {
                        d.becomeReady(.{ .preferred = index }, out);
                    } else if (listed.legacy) d.startInitialize(out) else d.fail(.no_shared_version, out);
                }
            },
            .unsupported_version => |listed| {
                if (d.pending != .discover) {
                    ignored = true;
                } else {
                    d.advertised = listed;
                    d.modern_seen = true;
                    if (d.nextCandidate(listed)) |index| {
                        d.startProbe(index, out);
                    } else if (listed.legacy) d.startInitialize(out) else d.fail(.no_shared_version, out);
                }
            },
            .modern_rejection => {
                if (d.pending != .discover) {
                    ignored = true;
                } else {
                    d.modern_seen = true;
                    d.fail(.rejected, out);
                }
            },
            .legacy_answer => {
                if (d.pending == .discover) d.legacyAnswer(out) else ignored = true;
            },
            .discover_not_implemented => {
                if (d.pending != .discover) {
                    ignored = true;
                } else {
                    d.modern_seen = true;
                    d.becomeReady(d.version, out);
                }
            },
            .probe_timer_fired => |probe| {
                // A timer from an earlier probe, or for one already answered, is no step.
                if (probe != d.probe or d.pending != .discover) return;
                d.legacyAnswer(out);
            },
            .initialize_result => |version| {
                if (d.pending != .initialize) {
                    ignored = true;
                } else if (version == .legacy) {
                    out.push(.send_initialized);
                    d.becomeReady(version, out);
                } else d.fail(.unsupported_version, out);
            },
            .initialize_error => |hint| {
                if (d.pending != .initialize) {
                    ignored = true;
                } else if (hint and d.tried[0] < 2) {
                    // A modern server that missed the probe; probe once more.
                    // Detection always starts with the first preferred version,
                    // so its two-probe limit allows exactly one fall forward.
                    d.modern_seen = true;
                    d.startProbe(0, out);
                } else d.fail(.initialize_failed, out);
            },
            .initialize_timed_out => {
                if (d.pending == .initialize) d.fail(.initialize_failed, out) else ignored = true;
            },
            .operation_sent => {
                if (!d.ready()) return error.NotReady;
                d.last_meta = switch (d.state) {
                    .modern => .{ .preferred = d.version.preferred },
                    else => .none,
                };
                out.meta = if (d.state == .modern) d.version else .none;
            },
            .operation_version_rejected => |listed| {
                if (d.state != .modern) {
                    ignored = true;
                } else {
                    d.advertised = listed;
                    // Never switch eras mid-process.
                    if (d.nextCandidate(listed)) |index| {
                        d.tried[index] += 1;
                        d.version = .{ .preferred = index };
                        d.last_meta = .unset;
                        out.push(.{ .ready = d.version });
                    } else d.fail(.no_shared_version, out);
                }
            },
        }
        out.transition = .{
            .event = @tagName(event),
            .from = from,
            .to = d.state,
            .listed = switch (event) {
                .discover_result, .unsupported_version, .operation_version_rejected => |listed| listed,
                else => null,
            },
            .result_version = if (event == .initialize_result) event.initialize_result else null,
            .hint = if (event == .initialize_error) event.initialize_error else null,
            .ignored = ignored,
            .state = .{
                .version = d.version,
                .pending = d.pending,
                .modern_seen = d.modern_seen,
                .process = d.process,
                .last_meta = d.last_meta,
            },
        };
    }

    /// The first preferred version the server listed and hasn't been tried;
    /// else the current version, tried once, if listed (a server that rejects
    /// a version it lists gets one retry).
    fn nextCandidate(d: *const Detector, listed: Listed) ?u8 {
        for (0..d.config.preferred.len) |i| {
            if (listed.has(i) and d.tried[i] == 0) return @intCast(i);
        }
        return switch (d.version) {
            .preferred => |i| if (listed.has(i) and d.tried[i] == 1) i else null,
            else => null,
        };
    }

    fn firstShared(d: *const Detector, listed: Listed) ?u8 {
        for (0..d.config.preferred.len) |i| {
            if (listed.has(i)) return @intCast(i);
        }
        return null;
    }

    fn startProbe(d: *Detector, index: u8, out: *Output) void {
        d.state = .probing;
        d.version = .{ .preferred = index };
        d.tried[index] += 1;
        d.pending = .discover;
        d.probe += 1;
        out.push(.{ .send_discover = index });
        out.push(.{ .arm_probe_timer = .{ .probe = d.probe, .after_ms = d.config.probe_timeout_ms } });
    }

    /// Fall back to initialize.
    fn startInitialize(d: *Detector, out: *Output) void {
        d.state = .initializing;
        d.version = .{ .legacy = 0 };
        d.pending = .initialize;
        out.push(.send_initialize);
    }

    /// The server is legacy, unless it already answered like a modern one in
    /// this process and didn't list the legacy version.
    fn legacyAnswer(d: *Detector, out: *Output) void {
        if (d.modern_seen and !d.advertised.legacy) d.fail(.went_quiet, out) else d.startInitialize(out);
    }

    fn becomeReady(d: *Detector, version: Version, out: *Output) void {
        d.state = if (version == .legacy) .legacy else .modern;
        d.version = version;
        d.pending = .none;
        out.push(.{ .ready = version });
    }

    fn fail(d: *Detector, failure: Failure, out: *Output) void {
        d.state = .failed;
        d.pending = .none;
        d.failure = failure;
        out.push(.{ .failed = failure });
    }
};

/// The client versions a JSON array of strings lists.
pub fn listedIn(config: Config, array: []const u8) wire.DecodeError!Listed {
    var listed: Listed = .{};
    for (config.legacy) |version| listed.legacy = listed.legacy or try wire.arrayHasString(array, version);
    for (config.preferred, 0..) |version, i| {
        if (try wire.arrayHasString(array, version)) listed.preferred |= @as(u8, 1) << @intCast(i);
    }
    return listed;
}

/// The versions in the `supported` list of a -32022 error's data, if any.
fn supportedIn(config: Config, failure: wire.Failure) Listed {
    var found: [1]?[]const u8 = undefined;
    wire.objectFields(failure.data orelse return .{}, &.{"supported"}, &found) catch return .{};
    return listedIn(config, found[0] orelse return .{}) catch .{};
}

/// The event for the answer to the current probe. A result without a
/// `supportedVersions` list isn't a DiscoverResult, so it counts as legacy,
/// like every error that isn't a recognized modern one. So does a result whose
/// `resultType` isn't complete: an unknown one is invalid, and a discover
/// result is never input_required (WIRE-07).
pub fn classifyDiscover(config: Config, body: @FieldType(wire.Response, "body")) Event {
    switch (body) {
        .result => |result| {
            if (result.kind != .complete) return .legacy_answer;
            var found: [1]?[]const u8 = undefined;
            wire.objectFields(result.raw, &.{"supportedVersions"}, &found) catch return .legacy_answer;
            return .{ .discover_result = listedIn(config, found[0] orelse return .legacy_answer) catch return .legacy_answer };
        },
        .failure => |failure| return switch (failure.code) {
            wire.code.unsupported_protocol_version => .{ .unsupported_version = supportedIn(config, failure) },
            wire.code.header_mismatch, wire.code.missing_required_client_capability => .modern_rejection,
            else => .legacy_answer,
        },
    }
}

/// The event for an HTTP answer to the current probe: its status, and the
/// JSON-RPC message in its body, if any. A 404 with -32601 is a modern server
/// without discovery; a body that isn't a JSON-RPC message counts as
/// legacy.
pub fn classifyDiscoverHttp(config: Config, status: u16, body: ?@FieldType(wire.Response, "body")) Event {
    const b = body orelse return .legacy_answer;
    if (status == 404 and b == .failure and b.failure.code == wire.code.method_not_found) return .discover_not_implemented;
    return classifyDiscover(config, b);
}

/// The event for the answer to initialize. An error hints at a modern server
/// when it is a recognized modern error, or names a preferred version in its
/// supported list or message.
pub fn classifyInitialize(config: Config, body: @FieldType(wire.Response, "body")) Event {
    switch (body) {
        .result => |result| {
            var found: [1]?[]const u8 = undefined;
            wire.objectFields(result.raw, &.{"protocolVersion"}, &found) catch return .{ .initialize_result = .other };
            const version = wire.plainString(found[0] orelse return .{ .initialize_result = .other }) orelse return .{ .initialize_result = .other };
            for (config.legacy, 0..) |v, i| {
                if (std.mem.eql(u8, version, v)) return .{ .initialize_result = .{ .legacy = @intCast(i) } };
            }
            for (config.preferred, 0..) |v, i| {
                if (std.mem.eql(u8, version, v)) return .{ .initialize_result = .{ .preferred = @intCast(i) } };
            }
            return .{ .initialize_result = .other };
        },
        .failure => |failure| {
            const modern_code = switch (failure.code) {
                wire.code.unsupported_protocol_version, wire.code.header_mismatch, wire.code.missing_required_client_capability => true,
                else => false,
            };
            var named = supportedIn(config, failure).preferred != 0;
            for (config.preferred) |v| named = named or std.mem.find(u8, failure.message, v) != null;
            return .{ .initialize_error = modern_code or named };
        },
    }
}

/// The event for -32022 in reply to an operation request.
pub fn classifyOperationRejection(config: Config, failure: wire.Failure) ?Event {
    if (failure.code != wire.code.unsupported_protocol_version) return null;
    return .{ .operation_version_rejected = supportedIn(config, failure) };
}

/// Who the client is, for the detection messages and per-request `_meta`.
pub const Client = struct {
    info: wire.Implementation,
    /// A JSON object; `{}` declares no capabilities.
    capabilities: []const u8 = "{}",
};

/// The `_meta` for a request: the 2026 fields when `version` is a preferred
/// version, only the progress token otherwise. The progress token
/// is the request id.
pub fn meta(config: Config, client: Client, version: Version, id: wire.RequestId) wire.Meta {
    return .{
        .progress_token = id,
        .modern = switch (version) {
            .preferred => |i| .{
                .protocol_version = config.preferred[i],
                .client_capabilities = client.capabilities,
                .client_info = client.info,
            },
            else => null,
        },
    };
}

pub fn writeDiscover(out: *std.Io.Writer, config: Config, client: Client, index: u8, id: wire.RequestId) wire.EncodeError!void {
    var w: wire.Writer = try .request(out, id, "server/discover", meta(config, client, .{ .preferred = index }, id));
    try w.end();
}

/// The newest legacy version, the client's capabilities, and who it is.
pub fn writeInitialize(out: *std.Io.Writer, config: Config, client: Client, id: wire.RequestId) wire.EncodeError!void {
    var w: wire.Writer = try .request(out, id, "initialize", meta(config, client, .{ .legacy = 0 }, id));
    try w.field("protocolVersion");
    try w.string(config.legacy[0]);
    try w.field("capabilities");
    try w.raw(client.capabilities);
    try w.field("clientInfo");
    try w.json.write(client.info);
    try w.end();
}

pub fn writeInitialized(out: *std.Io.Writer) wire.EncodeError!void {
    var w: wire.Writer = try .notification(out, "notifications/initialized", .{});
    try w.end();
}

fn versionCode(version: Version) i64 {
    return switch (version) {
        .none => -1,
        .legacy => 0,
        .preferred => |i| @as(i64, i) + 1,
        .other => -2,
    };
}

/// Writes the step in `out` as one trace line for machine "era". Versions
/// are written as codes: -1 none, 0 legacy, k for preferred version k (from
/// 1), -2 another; a listed set is a bitmask over the preferred versions.
pub fn writeTrace(writer: *trace.Writer, instance: []const u8, out: *const Output) std.Io.Writer.Error!void {
    const t = out.transition orelse return;
    const s = t.state;
    var fields: [10]trace.Field = undefined;
    var count: usize = 0;
    if (t.listed) |listed| {
        fields[0] = .{ .name = "listed", .value = .{ .int = listed.preferred } };
        fields[1] = .{ .name = "listed_legacy", .value = .{ .boolean = listed.legacy } };
        count = 2;
    }
    if (t.result_version) |v| {
        fields[count] = .{ .name = "result_version", .value = .{ .int = versionCode(v) } };
        count += 1;
    }
    if (t.hint) |hint| {
        fields[count] = .{ .name = "hint", .value = .{ .boolean = hint } };
        count += 1;
    }
    const projected = [_]trace.Field{
        .{ .name = "ignored", .value = .{ .boolean = t.ignored } },
        .{ .name = "version", .value = .{ .int = versionCode(s.version) } },
        .{ .name = "pending", .value = .{ .string = @tagName(s.pending) } },
        .{ .name = "modern_seen", .value = .{ .boolean = s.modern_seen } },
        .{ .name = "process", .value = .{ .int = s.process } },
        .{ .name = "last_meta", .value = .{ .int = switch (s.last_meta) {
            .unset => -3,
            .none => -1,
            .preferred => |i| @as(i64, i) + 1,
        } } },
    };
    @memcpy(fields[count..][0..projected.len], &projected);
    count += projected.len;
    var effect_names: [max_effects][]const u8 = undefined;
    for (out.effects(), 0..) |effect, index| effect_names[index] = @tagName(effect);
    try writer.write(.{
        .machine = "era",
        .instance = instance,
        .event = t.event,
        .from = @tagName(t.from),
        .to = @tagName(t.to),
        .effects = effect_names[0..out.effect_count],
        .data = fields[0..count],
    });
}
