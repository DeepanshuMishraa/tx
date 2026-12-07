//! Tool catalog core, one server. Events are its actions, and effects say
//! what to do with the
//! tool data, which lives in `protocol/tools.zig` (`Store`). Pure: no I/O,
//! clock, allocation, or globals.
//!
//! The list is cached as one unit. It is fresh only if nothing was
//! invalidated since its listing started and, on a modern server, if
//! every page had a positive TTL; the shortest one sets its expiry. A legacy
//! list stays fresh until an invalidation or a new process.
//!
//! TLA+ model: `tests/tla/mcp/Catalog.tla`.

const std = @import("std");
const trace = @import("../io/trace.zig");

pub const Era = enum { modern, legacy };
pub const Cache = enum { none, fresh, stale };
pub const Pending = enum { none, first, next };
pub const Generation = u64;

pub const Config = struct {
    max_pages: u32 = 100,
};

pub const Event = union(enum) {
    /// A new server process is ready, in this era (after version detection).
    process_started: Era,
    /// The host needs the tool list.
    need,
    /// A complete page arrived and its tools were added to the store.
    /// `more`: it has a cursor. `ttl_ms`: from `tools.parsePage`. `now_ms`:
    /// when it arrived, on a clock that never goes back; each page is fresh
    /// for its own TTL from then.
    page_received: struct { more: bool, ttl_ms: u32, now_ms: i64 },
    /// -32602 for a continuation page.
    invalid_cursor,
    /// The server answered the page request, and the answer was no page fx
    /// could use: an error, `input_required`, a malformed page, or an HTTP
    /// answer with no JSON-RPC message (a status, or a body that is no JSON)
    /// that no other flow reads. The listing fails, and `refused` says so
    /// until the next list or process.
    page_refused,
    /// Any other end of the page request: a timeout, a lost connection, a
    /// cancel, or a sign-in needed first. The server gave no answer fx could
    /// judge, so `refused` stays as it was.
    page_failed,
    /// `notifications/tools/list_changed`, a call answer that suggests
    /// the list changed, or the host.
    invalidated,
    /// An expiry timer, armed for this generation.
    expired: Generation,
};

pub const Effect = union(enum) {
    /// Request a page: the first without a cursor, the next with the store's cursor.
    send_page: Pending,
    /// Drop the pages gathered so far (`Store.discard`).
    discard_pages,
    /// The listing ended: the gathered list becomes current (`Store.publish`)
    /// and goes to everyone waiting. `fresh`: it may be served from the cache.
    publish: bool,
    /// The listing failed and no list was ever listed: everyone waiting
    /// gets the failure.
    fail,
    /// The listing failed: everyone waiting gets the current list, the last
    /// one listed. It stays stale, so the next need lists again.
    serve_last,
    /// Serve the current list from the cache to this need.
    serve,
    /// Expire the current list after this long.
    arm_expiry: struct { generation: Generation, after_ms: u32 },
};

pub const max_effects = 2;

/// What the last listing to end gave its waiters.
pub const Answer = enum { none, list, last_good, failure };

pub const Projection = struct {
    era: ?Era,
    process: u32,
    generation: Generation,
    cache: Cache,
    cache_generation: Generation,
    cached_zero: bool,
    cached_lapsed: bool,
    listing: bool,
    start_generation: Generation,
    page: u32,
    restarts: u1,
    zero_ttl: bool,
    lapsed: bool,
    pending: Pending,
    waiting: bool,
    answer: Answer,
    refused: bool,
};

pub const Transition = struct {
    event: []const u8,
    more: ?bool = null,
    ttl_zero: ?bool = null,
    lapse: ?bool = null,
    era: ?Era = null,
    state: Projection,
};

pub const Output = struct {
    effect_buffer: [max_effects]Effect = undefined,
    effect_count: usize = 0,
    /// Null for an expiry timer that no longer applies, which is no model step.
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
    /// No server process is ready yet.
    NotReady,
    /// A new process while a listing runs: its page request must end first (the stdio connection ends it as lost).
    Listing,
};

pub const Catalog = struct {
    config: Config = .{},
    era: ?Era = null,
    process: u32 = 0,
    generation: Generation = 0,
    cache: Cache = .none,
    cache_generation: Generation = 0,
    cached_zero: bool = false,
    cached_lapsed: bool = false,
    listing: bool = false,
    start_generation: Generation = 0,
    page: u32 = 0,
    /// Restarts of the running listing after an invalid cursor: 0 when it starts from a need, 1 after its restart.
    restarts: u1 = 0,
    /// The shortest TTL of the running listing's pages so far.
    ttl_min: u32 = std.math.maxInt(u32),
    /// When the first of the running listing's pages with a TTL expires.
    due_ms: ?i64 = null,
    /// A page of the running listing expired before the listing ended.
    lapsed: bool = false,
    pending: Pending = .none,
    waiting: bool = false,
    answer: Answer = .none,
    /// The last listing the server answered was refused: its answer was no
    /// usable page (`page_refused`, or an invalid cursor again after the
    /// restart). A published list and a new process clear it; a listing the
    /// server never answered leaves it.
    refused: bool = false,

    pub fn init(config: Config) Catalog {
        std.debug.assert(config.max_pages > 0);
        return .{ .config = config };
    }

    /// Applies one event. Resets `out` first. Errors leave the catalog unchanged.
    pub fn step(c: *Catalog, event: Event, out: *Output) StepError!void {
        out.* = .{};
        var lapse = false;
        switch (event) {
            .process_started => |era| {
                if (c.listing) return error.Listing;
                c.process += 1;
                c.era = era;
                c.refused = false;
                c.invalidate();
            },
            .need => {
                if (c.era == null) return error.NotReady;
                if (c.listing) {
                    c.waiting = true;
                } else if (c.cache == .fresh) {
                    out.push(.serve);
                } else {
                    c.listing = true;
                    c.waiting = true;
                    // Each listing may restart once: the count is the listing's own, as `StartListing` has it.
                    c.restarts = 0;
                    c.startListing(out);
                }
            },
            .page_received => |page| {
                if (c.pending == .none) return error.NotReady;
                if (c.due_ms) |due| lapse = c.era == .modern and due <= page.now_ms;
                c.lapsed = c.lapsed or lapse;
                c.page += 1;
                c.ttl_min = @min(c.ttl_min, page.ttl_ms);
                if (page.ttl_ms > 0) {
                    const due = page.now_ms +| page.ttl_ms;
                    c.due_ms = if (c.due_ms) |earlier| @min(earlier, due) else due;
                }
                if (page.more and c.page < c.config.max_pages) {
                    c.pending = .next;
                    out.push(.{ .send_page = .next });
                } else c.finish(out, page.now_ms);
            },
            .invalid_cursor => {
                if (c.pending != .next) return error.NotReady;
                if (c.restarts == 0) {
                    c.restarts = 1;
                    out.push(.discard_pages);
                    c.startListing(out);
                } else {
                    c.refused = true;
                    c.failListing(out);
                }
            },
            .page_refused => {
                if (c.pending == .none) return error.NotReady;
                c.refused = true;
                c.failListing(out);
            },
            .page_failed => {
                if (c.pending == .none) return error.NotReady;
                c.failListing(out);
            },
            .invalidated => c.invalidate(),
            .expired => |generation| {
                // A timer for an earlier list or generation is no step.
                if (generation != c.generation or c.cache != .fresh or c.era != .modern) return;
                c.cache = .stale;
            },
        }
        out.transition = .{
            .event = @tagName(event),
            .more = if (event == .page_received) event.page_received.more else null,
            .ttl_zero = if (event == .page_received) event.page_received.ttl_ms == 0 else null,
            .lapse = if (event == .page_received) lapse else null,
            .era = if (event == .process_started) event.process_started else null,
            .state = c.projection(),
        };
    }

    pub fn projection(c: *const Catalog) Projection {
        return .{
            .era = c.era,
            .process = c.process,
            .generation = c.generation,
            .cache = c.cache,
            .cache_generation = c.cache_generation,
            .cached_zero = c.cached_zero,
            .cached_lapsed = c.cached_lapsed,
            .listing = c.listing,
            .start_generation = c.start_generation,
            .page = c.page,
            .restarts = c.restarts,
            .zero_ttl = c.ttl_min == 0,
            .lapsed = c.lapsed,
            .pending = c.pending,
            .waiting = c.waiting,
            .answer = c.answer,
            .refused = c.refused,
        };
    }

    fn invalidate(c: *Catalog) void {
        c.generation += 1;
        if (c.cache == .fresh) c.cache = .stale;
    }

    /// Starts, or restarts, the listing from the first page.
    fn startListing(c: *Catalog, out: *Output) void {
        c.start_generation = c.generation;
        c.page = 0;
        c.ttl_min = std.math.maxInt(u32);
        c.due_ms = null;
        c.lapsed = false;
        c.pending = .first;
        out.push(.{ .send_page = .first });
    }

    fn finish(c: *Catalog, out: *Output, now_ms: i64) void {
        const zero = c.ttl_min == 0;
        const fresh = c.start_generation == c.generation and (c.era == .legacy or (!zero and !c.lapsed));
        c.cache = if (fresh) .fresh else .stale;
        c.cache_generation = c.start_generation;
        c.cached_zero = zero;
        c.cached_lapsed = c.lapsed;
        c.answer = .list;
        c.refused = false;
        c.endListing();
        out.push(.{ .publish = fresh });
        // Fresh and modern: every page has a TTL and none has expired, so
        // the first to expire is still ahead, within the last page's TTL.
        if (fresh and c.era == .modern) out.push(.{ .arm_expiry = .{
            .generation = c.generation,
            .after_ms = @intCast(c.due_ms.? - now_ms),
        } });
    }

    fn failListing(c: *Catalog, out: *Output) void {
        c.answer = if (c.cache == .none) .failure else .last_good;
        c.endListing();
        out.push(if (c.answer == .failure) .fail else .serve_last);
    }

    fn endListing(c: *Catalog) void {
        c.listing = false;
        c.pending = .none;
        c.waiting = false;
    }
};

/// Writes the step in `out` as one trace line for machine "catalog".
/// Generations are written as integers below 2^53.
pub fn writeTrace(writer: *trace.Writer, instance: []const u8, out: *const Output) std.Io.Writer.Error!void {
    const t = out.transition orelse return;
    const s = t.state;
    var fields: [20]trace.Field = undefined;
    var count: usize = 0;
    if (t.more) |more| {
        fields[0] = .{ .name = "more", .value = .{ .boolean = more } };
        fields[1] = .{ .name = "ttl_zero", .value = .{ .boolean = t.ttl_zero.? } };
        fields[2] = .{ .name = "lapse", .value = .{ .boolean = t.lapse.? } };
        count = 3;
    }
    if (t.era) |era| {
        fields[count] = .{ .name = "arg_era", .value = .{ .string = @tagName(era) } };
        count += 1;
    }
    const projected = [_]trace.Field{
        .{ .name = "era", .value = .{ .string = if (s.era) |e| @tagName(e) else "none" } },
        .{ .name = "process", .value = .{ .int = s.process } },
        .{ .name = "gen", .value = .{ .int = @intCast(s.generation) } },
        .{ .name = "cache", .value = .{ .string = @tagName(s.cache) } },
        .{ .name = "cache_gen", .value = .{ .int = @intCast(s.cache_generation) } },
        .{ .name = "cached_zero", .value = .{ .boolean = s.cached_zero } },
        .{ .name = "cached_lapsed", .value = .{ .boolean = s.cached_lapsed } },
        .{ .name = "listing", .value = .{ .boolean = s.listing } },
        .{ .name = "start_gen", .value = .{ .int = @intCast(s.start_generation) } },
        .{ .name = "page", .value = .{ .int = s.page } },
        .{ .name = "restarts", .value = .{ .int = s.restarts } },
        .{ .name = "zero_ttl", .value = .{ .boolean = s.zero_ttl } },
        .{ .name = "lapsed", .value = .{ .boolean = s.lapsed } },
        .{ .name = "pending", .value = .{ .string = @tagName(s.pending) } },
        .{ .name = "waiting", .value = .{ .boolean = s.waiting } },
        .{ .name = "answer", .value = .{ .string = switch (s.answer) {
            .last_good => "lastGood",
            else => |a| @tagName(a),
        } } },
        .{ .name = "refused", .value = .{ .boolean = s.refused } },
    };
    @memcpy(fields[count..][0..projected.len], &projected);
    count += projected.len;
    var effect_names: [max_effects][]const u8 = undefined;
    for (out.effects(), 0..) |effect, index| effect_names[index] = @tagName(effect);
    try writer.write(.{
        .machine = "catalog",
        .instance = instance,
        .event = t.event,
        .from = "-",
        .to = "-",
        .effects = effect_names[0..out.effect_count],
        .data = fields[0..count],
    });
}
