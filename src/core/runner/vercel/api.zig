//! The Vercel calls that setup makes (U5, U6, U8, R5): the account, the teams,
//! the projects and the sandbox project. Each call returns an `Outcome`, and
//! the caller maps it to E6, E8 or E9. Every path segment and query value that
//! comes from user or API text is escaped here, every path segment in this folder
//! passes `pathSegment`, and every value the API returns is bounded before a caller
//! sees it. The arena a call is given owns everything it returns.

const std = @import("std");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const transport = @import("transport.zig");
const credentials = @import("credentials.zig");
const reply = @import("reply.zig");
const setup_retry = @import("setup_retry.zig");
const io_mod = @import("../../shared/io.zig");
const json_decode = @import("../../shared/json_decode.zig");

const Allocator = std.mem.Allocator;

/// The most teams one listing returns (U5).
pub const max_teams: usize = 300;
/// The most team pages one listing reads. A page holds up to `team_page_limit` teams.
pub const max_team_pages: usize = 16;
pub const max_team_hints: usize = 10;
pub const team_page_limit: usize = 100;
pub const project_page_limit: usize = 20;
/// The most bytes one setup reply may hold. Real list entries are large, and a page of
/// projects can be several MiB (U5). Every other REST reply keeps the transport's limit.
pub const setup_reply_bytes: usize = 8 * 1024 * 1024;
/// The sandbox project that setup creates, or reuses on a 409 (U6, U8).
pub const sandbox_project_name = "tx-sandbox";
pub const max_id_bytes: usize = 128;
pub const max_name_bytes: usize = 256;
pub const max_cursor_bytes: usize = 64;
/// The most items one reply may hold.
pub const max_reply_items: usize = 300;

/// What one call needs: where it goes, the login, the call's cancel flag, and
/// where its trace lines go.
pub const Link = struct {
    base: transport.BaseUrl,
    token: credentials.Token,
    cancel_flag: *std.atomic.Value(bool),
    trace: credentials.Trace,
    /// The deadline of one send. Tests shorten it.
    request_deadline_ms: i64 = transport.request_deadline_ms,
};

pub const User = struct {
    id: []const u8,
    default_team_id: ?[]const u8 = null,
};

pub const Team = struct {
    id: []const u8,
    slug: []const u8,
    name: []const u8,
};

pub const Project = struct {
    id: []const u8,
    name: []const u8,
};

/// A failed step: the step's name and a short reason. `describe` makes the text for E9.
pub const Failure = struct {
    step: []const u8,
    reason: Reason,

    pub const Reason = union(enum) {
        status: u16,
        timeout,
        transport,
        too_large,
        bad_reply,
    };
};

/// The result of one call. The caller maps `rejected` to E6, `failed` to E9, and
/// `canceled` to a call that ends with no mark (U7). `not_found` is the caller's to map.
pub fn Outcome(comptime T: type) type {
    return union(enum) {
        ok: T,
        /// 401 or 403: the login is rejected.
        rejected,
        /// 404: the object is not there.
        not_found,
        /// The call's cancel flag was set.
        canceled,
        failed: Failure,
    };
}

/// The account of the login. The result holds the user's id (R5).
pub fn getUser(arena: Allocator, link: Link) Allocator.Error!Outcome(User) {
    const fetched = try fetch(arena, link, "user", .GET, "/v2/user", null);
    return settle(User, arena, "user", fetched, parseUser);
}

/// The teams of the account, in the order the API returns them, up to `max_teams`.
/// A listing that reaches `max_team_pages` pages returns the teams it has read.
pub fn listTeams(arena: Allocator, link: Link) Allocator.Error!Outcome([]const Team) {
    var teams: std.ArrayList(Team) = .empty;
    var cursor: ?[]const u8 = null;
    var pages: usize = 0;
    while (pages < max_team_pages) : (pages += 1) {
        const path = if (cursor) |value|
            try fmt_rt.allocPrint(arena, "/v2/teams?limit={d}&until={s}", .{ team_page_limit, try escapeComponent(arena, value) })
        else
            try fmt_rt.allocPrint(arena, "/v2/teams?limit={d}", .{team_page_limit});
        const fetched = try fetch(arena, link, "teams", .GET, path, null);
        const page = switch (try settle(TeamsPage, arena, "teams", fetched, parseTeamsPage)) {
            .ok => |value| value,
            .rejected => return .rejected,
            .not_found => return .not_found,
            .canceled => return .canceled,
            .failed => |failure| return .{ .failed = failure },
        };
        if (page.teams.len == 0 and page.next != null) return failedAs([]const Team, "teams", .bad_reply);
        for (page.teams) |team| {
            if (teams.items.len == max_teams) break;
            try teams.append(arena, team);
        }
        if (teams.items.len == max_teams) break;
        const next = page.next orelse break;
        if (cursor) |previous| {
            if (std.mem.eql(u8, previous, next)) return failedAs([]const Team, "teams", .bad_reply);
        }
        cursor = next;
    }
    return .{ .ok = teams.items };
}

/// First page of teams for a login, capped at `max_team_hints`.
pub fn listTeamsFirstPage(arena: Allocator, link: Link) Allocator.Error!Outcome([]const Team) {
    const path = try fmt_rt.allocPrint(arena, "/v2/teams?limit={d}", .{max_team_hints});
    const fetched = try fetch(arena, link, "teams", .GET, path, null);
    const page = switch (try settle(TeamsPage, arena, "teams", fetched, parseTeamsPage)) {
        .ok => |value| value,
        .rejected => return .rejected,
        .not_found => return .not_found,
        .canceled => return .canceled,
        .failed => |failure| return .{ .failed = failure },
    };
    return .{ .ok = page.teams[0..@min(page.teams.len, max_team_hints)] };
}

/// One team by its slug or id. A segment is path text, so it is escaped.
pub fn getTeam(arena: Allocator, link: Link, slug_or_id: []const u8) Allocator.Error!Outcome(Team) {
    return getTeamBySlug(arena, link, slug_or_id);
}

/// The one rule for text that tx puts in a URL path as one segment. Escaping keeps a `/` from
/// adding a segment, but an empty, `.` or `..` segment still changes the path: the server or a
/// proxy drops it or goes up one level, so the request reaches another resource.
fn isSafePathSegment(segment: []const u8) bool {
    return segment.len > 0 and !std.mem.eql(u8, segment, ".") and !std.mem.eql(u8, segment, "..");
}

pub const PathError = Allocator.Error || error{UnsafePathSegment};

/// What a run says when a path could not be built because a segment broke `isSafePathSegment`.
pub const unsafe_segment_detail = "a name or id in the request path is empty, . or ..";

/// The detail a run prints for a path it could not build.
pub fn pathErrorText(err: PathError) []const u8 {
    return switch (err) {
        error.OutOfMemory => "out of memory",
        error.UnsafePathSegment => unsafe_segment_detail,
    };
}

/// `text` as one escaped path segment. Every path builder in this folder puts its segments in
/// through here, so no request goes out with a segment that `isSafePathSegment` refuses. A query
/// value uses `escapeComponent`.
pub fn pathSegment(arena: Allocator, text: []const u8) PathError![]u8 {
    if (!isSafePathSegment(text)) return error.UnsafePathSegment;
    return escapeComponent(arena, text);
}

/// A required id field of a reply that tx later puts in a path: `reply.textField`, and then
/// `isSafePathSegment`, so the reply is refused by the field's name before the id is used.
pub fn idField(arena: Allocator, value: ?std.json.Value, field: []const u8, max: usize, problem: *reply.Problem) reply.ParseError![]const u8 {
    const text = try reply.textField(arena, value, field, max, problem);
    if (!isSafePathSegment(text)) return problem.fail(field, .dot_segment);
    return text;
}

/// One team by its slug. A slug is path text, so it is escaped.
pub fn getTeamBySlug(arena: Allocator, link: Link, slug: []const u8) Allocator.Error!Outcome(Team) {
    const segment = pathSegment(arena, slug) catch |err| return segmentRefused(Team, "team", err);
    const path = try fmt_rt.allocPrint(arena, "/v2/teams/{s}", .{segment});
    const fetched = try fetch(arena, link, "team", .GET, path, null);
    return settle(Team, arena, "team", fetched, parseTeamReply);
}

/// The first `project_page_limit` projects of a team, newest first.
pub fn listProjects(arena: Allocator, link: Link, team_id: []const u8) Allocator.Error!Outcome([]const Project) {
    if (team_id.len == 0) return failedAs([]const Project, "projects", .bad_reply);
    const path = try fmt_rt.allocPrint(arena, "/v10/projects?teamId={s}&limit={d}", .{ try escapeComponent(arena, team_id), project_page_limit });
    const fetched = try fetch(arena, link, "projects", .GET, path, null);
    return settle([]const Project, arena, "projects", fetched, parseProjectsPage);
}

/// One project of a team by its name. A name is path text, so it is escaped.
pub fn getProjectByName(arena: Allocator, link: Link, team_id: []const u8, name: []const u8) Allocator.Error!Outcome(Project) {
    if (!isSafePathSegment(team_id)) return failedAs(Project, "project", .bad_reply);
    const segment = pathSegment(arena, name) catch |err| return segmentRefused(Project, "project", err);
    const path = try fmt_rt.allocPrint(arena, "/v9/projects/{s}?teamId={s}", .{ segment, try escapeComponent(arena, team_id) });
    const fetched = try fetch(arena, link, "project", .GET, path, null);
    return settle(Project, arena, "project", fetched, parseProjectReply);
}

/// Creates the sandbox project (U8). A 409 means it exists, so the existing
/// `sandbox_project_name` project is read and returned.
pub fn createProject(arena: Allocator, link: Link, team_id: []const u8) Allocator.Error!Outcome(Project) {
    if (team_id.len == 0) return failedAs(Project, "create project", .bad_reply);
    const path = try fmt_rt.allocPrint(arena, "/v11/projects?teamId={s}", .{try escapeComponent(arena, team_id)});
    const fetched = try fetch(arena, link, "create project", .POST, path, "{\"name\":\"" ++ sandbox_project_name ++ "\"}");
    switch (fetched) {
        .conflict => return getProjectByName(arena, link, team_id, sandbox_project_name),
        else => return settle(Project, arena, "create project", fetched, parseProjectReply),
    }
}

/// The E9 reason text: `{step}: {reason}`. The caller adds the rest of the line.
pub fn describe(buffer: []u8, failure: Failure) []const u8 {
    const text = switch (failure.reason) {
        .status => |code| fmt_rt.bufPrint(buffer, "{s}: HTTP {d}", .{ failure.step, code }),
        .timeout => fmt_rt.bufPrint(buffer, "{s}: timed out", .{failure.step}),
        .transport => fmt_rt.bufPrint(buffer, "{s}: the request failed", .{failure.step}),
        .too_large => fmt_rt.bufPrint(buffer, "{s}: the reply was too large", .{failure.step}),
        .bad_reply => fmt_rt.bufPrint(buffer, "{s}: unexpected reply", .{failure.step}),
    };
    return text catch failure.step;
}

/// `text` as one path segment or one query value. Every byte outside the RFC
/// 3986 unreserved set becomes %XX, so a `/`, `?`, `#`, `&`, `=`, `%` or space
/// cannot change the path or the query.
pub fn escapeComponent(arena: Allocator, text: []const u8) Allocator.Error![]u8 {
    const hex = "0123456789ABCDEF";
    var out: std.ArrayList(u8) = .empty;
    for (text) |byte| {
        if (isUnreserved(byte)) {
            try out.append(arena, byte);
        } else {
            try out.append(arena, '%');
            try out.append(arena, hex[byte >> 4]);
            try out.append(arena, hex[byte & 0x0f]);
        }
    }
    return out.toOwnedSlice(arena);
}

fn isUnreserved(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '.' or byte == '_' or byte == '~';
}

// --- Requests and outcomes -------------------------------------------------

const Fetched = union(enum) {
    body: []const u8,
    rejected,
    not_found,
    conflict,
    canceled,
    failed: Failure,
};

fn failed(step: []const u8, reason: Failure.Reason) Fetched {
    return .{ .failed = .{ .step = step, .reason = reason } };
}

fn failedAs(comptime T: type, step: []const u8, reason: Failure.Reason) Outcome(T) {
    return .{ .failed = .{ .step = step, .reason = reason } };
}

/// A segment `pathSegment` refused is a bad reply of that step, and no request goes out.
fn segmentRefused(comptime T: type, step: []const u8, err: PathError) Allocator.Error!Outcome(T) {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.UnsafePathSegment => failedAs(T, step, .bad_reply),
    };
}

/// Sends one setup request. `setup_retry.plan` decides whether a failed send goes out again.
fn fetch(
    arena: Allocator,
    link: Link,
    step: []const u8,
    method: std.http.Method,
    path: []const u8,
    body: ?[]const u8,
) Allocator.Error!Fetched {
    const call: transport.Call = .{ .step = step, .method = method, .path = path, .body = body, .max_bytes = setup_reply_bytes };
    const started_ms = io_mod.awakeMilliTimestamp();
    var deadline_ms = link.request_deadline_ms;
    var sends: u8 = 1;
    while (true) : (sends += 1) {
        const sent = transport.requestWithin(arena, link.cancel_flag, link.base, link.token, link.trace, call, deadline_ms);
        const next = setup_retry.plan(.{
            .method = method,
            .result = sendResult(sent),
            .sends = sends,
            .elapsed_ms = io_mod.awakeMilliTimestamp() - started_ms,
            .request_deadline_ms = link.request_deadline_ms,
        });
        switch (next) {
            .done => return fetchedOf(step, sent),
            .send_again => |again| {
                if (!waitUnlessCanceled(link.cancel_flag, again.wait_ms)) return .canceled;
                traceSendAgain(link.trace, step, sends + 1);
                deadline_ms = again.deadline_ms;
            },
        }
    }
}

/// The slice a wait sleeps before it checks the cancel flag again.
const wait_slice_ms: i64 = 20;

/// Waits `wait_ms`. Returns false as soon as the call is canceled (R2.4).
fn waitUnlessCanceled(cancel_flag: *std.atomic.Value(bool), wait_ms: i64) bool {
    const end_ms = io_mod.awakeMilliTimestamp() + wait_ms;
    while (!cancel_flag.load(.seq_cst)) {
        const left_ms = end_ms - io_mod.awakeMilliTimestamp();
        if (left_ms <= 0) return true;
        io_mod.sleep(@intCast(@min(left_ms, wait_slice_ms) * std.time.ns_per_ms));
    }
    return false;
}

/// One trace line per extra send: the step and the send's number only (R4.8).
fn traceSendAgain(trace: credentials.Trace, step: []const u8, send_number: u8) void {
    var buffer: [256]u8 = undefined;
    const text = fmt_rt.bufPrint(&buffer, "vercel request: step {s}, send {d}", .{ step, send_number }) catch return;
    trace.write(text);
}

/// The outcome of a send tx keeps. The arena owns the reply body.
fn fetchedOf(step: []const u8, sent: transport.RequestError!transport.Response) Allocator.Error!Fetched {
    const response = sent catch |err| return requestFailure(step, err);
    if (response.status >= 200 and response.status <= 299) return .{ .body = response.body };
    return switch (response.status) {
        401, 403 => .rejected,
        404 => .not_found,
        409 => .conflict,
        else => failed(step, .{ .status = response.status }),
    };
}

/// What one send ended with, as `setup_retry` reads it.
fn sendResult(sent: transport.RequestError!transport.Response) setup_retry.Result {
    const response = sent catch |err| return switch (err) {
        error.Timeout, error.TransportFailed => .no_answer,
        error.OutOfMemory, error.Cancelled, error.BodyTooLarge, error.InvalidPath => .stopped,
    };
    return .{ .status = response.status };
}

fn requestFailure(step: []const u8, err: transport.RequestError) Allocator.Error!Fetched {
    switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Cancelled => return .canceled,
        error.Timeout => return failed(step, .timeout),
        error.BodyTooLarge => return failed(step, .too_large),
        error.TransportFailed, error.InvalidPath => return failed(step, .transport),
    }
}

fn settle(
    comptime T: type,
    arena: Allocator,
    step: []const u8,
    fetched: Fetched,
    comptime parse: fn (Allocator, []const u8) ParseError!T,
) Allocator.Error!Outcome(T) {
    switch (fetched) {
        .body => |bytes| {
            const value = parse(arena, bytes) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.BadReply => return failedAs(T, step, .bad_reply),
            };
            return .{ .ok = value };
        },
        .rejected => return .rejected,
        .not_found => return .not_found,
        .conflict => return failedAs(T, step, .{ .status = 409 }),
        .canceled => return .canceled,
        .failed => |failure| return .{ .failed = failure },
    }
}

// --- Reply parsing -----------------------------------------------------------

const ParseError = reply.ParseError;
const objectOf = reply.objectOf;
const requiredText = reply.requiredText;

const TeamsPage = struct {
    teams: []const Team,
    next: ?[]const u8,
};

// The fields tx reads from a setup reply. A field is an optional JSON value so `requiredText`
// checks its type and length; a field tx does not read is not in these structs, so it is
// skipped while parsing, never kept (U5).
const UserEntry = struct {
    id: ?std.json.Value = null,
    defaultTeamId: ?std.json.Value = null,
};
const UserReply = struct { user: ?UserEntry = null };
const TeamEntry = struct {
    id: ?std.json.Value = null,
    slug: ?std.json.Value = null,
    name: ?std.json.Value = null,
};
const TeamsPageReply = struct {
    teams: ?[]const TeamEntry = null,
    pagination: ?std.json.Value = null,
};
const ProjectEntry = struct {
    id: ?std.json.Value = null,
    name: ?std.json.Value = null,
};
const ProjectsPageReply = struct { projects: ?[]const ProjectEntry = null };

/// Parses a setup reply into its typed fields, skipping every other field.
fn parseSetup(comptime T: type, arena: Allocator, bytes: []const u8) ParseError!T {
    return json_decode.parseFromSliceLeaky(T, arena, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadReply,
    };
}

fn optionalText(arena: Allocator, value: ?std.json.Value, max: usize) ParseError!?[]const u8 {
    const found = value orelse return null;
    return switch (found) {
        .null => null,
        .string => |text| if (text.len == 0) null else try requiredText(arena, found, max),
        else => return error.BadReply,
    };
}

fn parseUser(arena: Allocator, bytes: []const u8) ParseError!User {
    const user = (try parseSetup(UserReply, arena, bytes)).user orelse return error.BadReply;
    return .{
        .id = try requiredText(arena, user.id, max_id_bytes),
        .default_team_id = try optionalText(arena, user.defaultTeamId, max_id_bytes),
    };
}

fn teamFrom(arena: Allocator, entry: TeamEntry) ParseError!Team {
    return .{
        .id = try requiredText(arena, entry.id, max_id_bytes),
        .slug = try requiredText(arena, entry.slug, max_name_bytes),
        .name = try requiredText(arena, entry.name, max_name_bytes),
    };
}

fn parseTeamReply(arena: Allocator, bytes: []const u8) ParseError!Team {
    return teamFrom(arena, try parseSetup(TeamEntry, arena, bytes));
}

fn parseTeamsPage(arena: Allocator, bytes: []const u8) ParseError!TeamsPage {
    const page = try parseSetup(TeamsPageReply, arena, bytes);
    const items = page.teams orelse return error.BadReply;
    if (items.len > max_reply_items) return error.BadReply;
    const teams = try arena.alloc(Team, items.len);
    for (items, 0..) |item, index| {
        teams[index] = try teamFrom(arena, item);
    }
    return .{ .teams = teams, .next = try cursorOf(arena, page.pagination) };
}

/// The `pagination.next` cursor. Absent or null means the last page. A number or
/// a string is a cursor. Anything else is a bad reply.
fn cursorOf(arena: Allocator, pagination: ?std.json.Value) ParseError!?[]const u8 {
    const value = pagination orelse return null;
    switch (value) {
        .null => return null,
        else => {},
    }
    const next = (try objectOf(value)).get("next") orelse return null;
    switch (next) {
        .null => return null,
        .integer => |number| {
            if (number < 0) return error.BadReply;
            return try fmt_rt.allocPrint(arena, "{d}", .{number});
        },
        .string => return try requiredText(arena, next, max_cursor_bytes),
        else => return error.BadReply,
    }
}

fn projectFrom(arena: Allocator, entry: ProjectEntry) ParseError!Project {
    return .{
        .id = try requiredText(arena, entry.id, max_id_bytes),
        .name = try requiredText(arena, entry.name, max_name_bytes),
    };
}

fn parseProjectReply(arena: Allocator, bytes: []const u8) ParseError!Project {
    return projectFrom(arena, try parseSetup(ProjectEntry, arena, bytes));
}

fn parseProjectsPage(arena: Allocator, bytes: []const u8) ParseError![]const Project {
    const items = (try parseSetup(ProjectsPageReply, arena, bytes)).projects orelse return error.BadReply;
    if (items.len > max_reply_items) return error.BadReply;
    const projects = try arena.alloc(Project, items.len);
    for (items, 0..) |item, index| {
        projects[index] = try projectFrom(arena, item);
    }
    return projects;
}

// --- Tests -----------------------------------------------------------------

/// Counts the bytes its backing allocator holds at once, so a test can bound a parse's peak (U5).
const PeakCounter = struct {
    backing: std.mem.Allocator,
    live: usize = 0,
    peak: usize = 0,

    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *PeakCounter = @ptrCast(@alignCast(ptr));
        const memory = self.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.live += len;
        self.peak = @max(self.peak, self.live);
        return memory;
    }
};

/// Sets the cancel flag when the first 503 is traced, so the cancel comes after the failed send
/// and before the wait for the next one.
const CancelOn503 = struct {
    cancel: *std.atomic.Value(bool),
    capture: *credentials.CaptureTrace,

    fn line(context: ?*anyopaque, text: []const u8) void {
        const self: *CancelOn503 = @ptrCast(@alignCast(context.?));
        self.capture.trace().write(text);
        if (std.mem.endsWith(u8, text, "status 503")) self.cancel.store(true, .seq_cst);
    }

    fn trace(self: *CancelOn503) credentials.Trace {
        return .{ .context = self, .line = line };
    }
};
