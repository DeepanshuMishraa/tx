//! On-demand GitHub references for the composer.
const std = @import("std");
const indexer = @import("../../indexer/indexer.zig");
const io_mod = @import("../../shared/io.zig");
const bounded_process = @import("../../shared/bounded_process.zig");
const json_decode = @import("../../shared/json_decode.zig");
const text_utils = @import("../../shared/text_utils.zig");
const list_window = @import("../../shared/list_window.zig");
const reference = @import("../../input/github_reference.zig");
const shell_runtime = @import("../../../ui/shell_runtime.zig");

const recent_per_kind = 50;
const capacity = 2 * recent_per_kind;
const request_timeout_ms = 4_000;
const exact_debounce: std.Io.Duration = .fromMilliseconds(100);
const cache_ms = 60 * std.time.ms_per_s;
const Allocator = std.mem.Allocator;

const recent_query = std.fmt.comptimePrint(
    \\query($owner: String!, $name: String!) {{
    \\  repository(owner: $owner, name: $name) {{
    \\    pullRequests(states: OPEN, first: {d}, orderBy: {{field: UPDATED_AT, direction: DESC}}) {{ nodes {{ number title }} }}
    \\    issues(states: OPEN, first: {d}, orderBy: {{field: UPDATED_AT, direction: DESC}}) {{ nodes {{ number title }} }}
    \\  }}
    \\}}
,
    .{ recent_per_kind, recent_per_kind },
);
const exact_projection = "[select(.state == \"open\") | {number,title,pr:has(\"pull_request\")}]";

const Entry = struct {
    number: u32,
    kind: reference.Kind,
    title: []const u8,
    label: []const u8,
};

const Request = union(enum) {
    recent,
    exact: u32,
};

const Job = struct {
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    request: Request,
    done: std.atomic.Value(bool) = .init(false),
    cancel: std.atomic.Value(bool) = .init(false),
    supported: bool = false,
    failure: bool = false,
    entries: []const Entry = &.{},

    fn destroy(self: *Job, alloc: Allocator) void {
        self.arena.deinit();
        alloc.destroy(self);
    }
};

pub const View = struct {
    pub const max_rows = capacity;
    labels: [max_rows][]const u8 = undefined,
    numbers: [max_rows]u32 = undefined,
    count: usize = 0,
    index: usize = 0,
    window_start: usize = 0,
    status: ?[]const u8 = null,
    loading: bool = false,

    fn add(self: *View, entry: Entry) void {
        self.labels[self.count] = entry.label;
        self.numbers[self.count] = entry.number;
        self.count += 1;
    }
};

pub const State = struct {
    future: ?std.Io.Future(void) = null,
    running: ?*Job = null,
    recent: ?*Job = null,
    exact: ?*Job = null,
    cached_at_ms: i64 = 0,
    query_text: [reference.Query.max_query_bytes]u8 = undefined,
    query_len: usize = 0,
    query_kind: ?reference.Kind = null,
    query_start: usize = 0,
    index: usize = 0,
    window_start: usize = 0,

    pub fn cancelFetch(self: *State) void {
        if (self.running) |job| job.cancel.store(true, .release);
    }

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.cancelFetch();
        if (self.future) |*future| future.cancel(io_mod.getIo());
        if (self.running) |job| job.destroy(alloc);
        if (self.recent) |job| job.destroy(alloc);
        if (self.exact) |job| job.destroy(alloc);
        self.* = .{};
    }

    /// Returns true when a completed fetch or a new loading state needs painting.
    pub fn collect(self: *State, alloc: Allocator, root: []const u8, query: ?reference.Query) !bool {
        var changed = false;
        if (self.running) |job| {
            const matching_root = std.mem.eql(u8, root, job.root);
            if (!matching_root or (job.request == .exact and
                job.request.exact != if (query) |q| q.number() else null))
            {
                job.cancel.store(true, .release);
            }
            if (job.done.load(.acquire)) {
                self.future.?.await(io_mod.getIo());
                self.future = null;
                self.running = null;
                if (!job.cancel.load(.acquire)) {
                    const slot = if (job.request == .recent) &self.recent else &self.exact;
                    if (slot.*) |old| old.destroy(alloc);
                    slot.* = job;
                    self.cached_at_ms = io_mod.milliTimestamp();
                    self.index = 0;
                    self.window_start = 0;
                    changed = true;
                } else job.destroy(alloc);
            }
        }
        for ([_]*?*Job{ &self.recent, &self.exact }) |slot| {
            if (slot.*) |job| if (!std.mem.eql(u8, root, job.root)) {
                job.destroy(alloc);
                slot.* = null;
                self.query_kind = null;
            };
        }
        const active = query orelse {
            self.query_kind = null;
            return changed;
        };
        if (!self.sameQuery(active)) {
            const opening = self.query_kind == null;
            self.query_kind = active.kind;
            self.query_start = active.start;
            self.query_len = active.text.len;
            @memcpy(self.query_text[0..self.query_len], active.text);
            self.index = 0;
            self.window_start = 0;
            if (opening and io_mod.milliTimestamp() - self.cached_at_ms >= cache_ms) {
                if (self.recent) |job| job.destroy(alloc);
                self.recent = null;
                if (self.exact) |job| job.destroy(alloc);
                self.exact = null;
            }
        }
        if (self.running != null) return changed;
        if (self.recent == null) {
            try self.start(alloc, root, if (active.number()) |number| blk: {
                if (self.exact == null or self.exact.?.request.exact != number) break :blk .{ .exact = number };
                return changed;
            } else .recent);
            return true;
        }
        const recent = self.recent.?;
        if (recent.supported and !recent.failure) {
            if (active.number()) |number| {
                if (exactEntry(recent.entries, number) == null and
                    (self.exact == null or self.exact.?.request.exact != number))
                {
                    try self.start(alloc, root, .{ .exact = number });
                    return true;
                }
            }
        }
        return changed;
    }

    fn sameQuery(self: *const State, query: reference.Query) bool {
        return self.query_kind == query.kind and self.query_start == query.start and
            std.mem.eql(u8, self.query_text[0..self.query_len], query.text);
    }

    pub fn view(self: *const State, root: []const u8, query: reference.Query) ?View {
        const recent = if (self.recent) |job| if (std.mem.eql(u8, root, job.root)) job else null else null;
        const exact = if (self.exact) |job| if (std.mem.eql(u8, root, job.root) and
            query.number() == job.request.exact) job else null else null;
        const snapshot = exact orelse recent orelse return .{ .status = "Loading GitHub references…", .loading = true };
        if (snapshot.failure) return .{ .status = "Could not load GitHub references. Check gh auth status." };
        if (!snapshot.supported) return null;
        var result: View = .{};
        if (query.number()) |number| {
            const entry = if (exact) |job| exactEntry(job.entries, number) else exactEntry(snapshot.entries, number);
            if (entry) |row| {
                if (row.kind == query.kind) result.add(row);
            } else if (exact == null) return .{ .status = "Looking up GitHub reference…", .loading = true };
        } else if (recent) |job| {
            for (job.entries) |row| {
                if (row.kind != query.kind) continue;
                if (std.ascii.findIgnoreCase(row.title, query.text) != null) result.add(row);
            }
        }
        if (result.count == 0) return .{ .status = switch (query.kind) {
            .pull_request => "No matching pull requests",
            .issue => "No matching issues",
        } };
        if (self.sameQuery(query)) {
            result.index = @min(self.index, result.count - 1);
            result.window_start = list_window.updateEdgeStart(self.window_start, result.count, result.index, list_window.default_max_picker_rows);
        }
        return result;
    }

    pub fn move(self: *State, picker: View, delta: i32, max_rows: u16) void {
        if (picker.count == 0) return;
        list_window.advanceSelectionWithin(&self.index, &self.window_start, picker.count, delta, max_rows);
    }

    fn start(self: *State, alloc: Allocator, root: []const u8, request: Request) !void {
        const job = try alloc.create(Job);
        job.* = .{ .arena = .init(std.heap.page_allocator), .root = undefined, .request = request };
        errdefer job.destroy(alloc);
        job.root = try job.arena.allocator().dupe(u8, root);
        self.future = try io_mod.getIo().concurrent(fetch, .{job});
        self.running = job;
    }
};

fn exactEntry(entries: []const Entry, number: u32) ?Entry {
    for (entries) |row| if (row.number == number) return row;
    return null;
}

fn fetch(job: *Job) void {
    job.entries = fetchEntries(job) catch &.{};
    job.done.store(true, .release);
    shell_runtime.wakeLoop();
}

fn fetchEntries(job: *Job) ![]const Entry {
    errdefer job.failure = true;
    const io = io_mod.getIo();
    if (job.request == .exact) {
        try io.sleep(exact_debounce, .awake);
        if (job.cancel.load(.acquire)) return &.{};
    }
    const arena = job.arena.allocator();
    const urls = try indexer.repoRemoteUrls(arena, job.root);
    const repo = for (urls) |url| {
        if (githubRepo(url)) |repo| break repo;
    } else return &.{};
    job.supported = true;
    const argv: []const []const u8 = switch (job.request) {
        .recent => &.{
            "gh",
            "api",
            "graphql",
            "--hostname",
            "github.com",
            "-f",
            "query=" ++ recent_query,
            "-f",
            try arena.print("owner={s}", .{repo.owner}),
            "-f",
            try arena.print("name={s}", .{repo.name}),
            "--jq",
            ".data.repository | ([.pullRequests.nodes[] | . + {pr:true}] + [.issues.nodes[] | . + {pr:false}])",
        },
        .exact => |number| &.{
            "gh",
            "api",
            "--hostname",
            "github.com",
            "--method",
            "GET",
            "--jq",
            exact_projection,
            try arena.print("repos/{s}/{s}/issues/{d}", .{ repo.owner, repo.name, number }),
        },
    };
    var env = try io_mod.cloneEnvironMap(arena);
    defer env.deinit();
    try env.put("GH_PROMPT_DISABLED", "1");
    _ = env.swapRemove("GH_DEBUG");
    const output = switch (bounded_process.run(arena, io, .{
        .argv = argv,
        .cwd = "/",
        .environ_map = &env,
        .stdout_limit = 256 * 1024,
        .stderr_limit = 16 * 1024,
        .timeout_ms = request_timeout_ms,
        .cancel = &job.cancel,
    })) {
        .finished => |result| try result,
        .unavailable => |err| return err,
        .cancelled => return &.{},
    };
    if (output.term != .exited or output.term.exited != 0) {
        if (job.request == .exact and std.mem.find(u8, output.stderr, "(HTTP 404)") != null) return &.{};
        return error.GitHubLookupFailed;
    }
    return parseEntries(arena, output.stdout);
}

const Repository = struct {
    owner: []const u8,
    name: []const u8,
};

fn githubRepo(url: []const u8) ?Repository {
    const prefixes = [_][]const u8{
        "https://github.com/",
        "git@github.com:",
        "ssh://git@github.com/",
        "ssh://git@github.com:22/",
    };
    const path = for (prefixes) |prefix| {
        if (std.ascii.startsWithIgnoreCase(url, prefix)) break url[prefix.len..];
    } else return null;
    const trimmed = std.mem.trimEnd(u8, path, "/");
    const slug = if (std.mem.endsWith(u8, trimmed, ".git")) trimmed[0 .. trimmed.len - 4] else trimmed;
    const slash = std.mem.findScalar(u8, slug, '/') orelse return null;
    const owner = slug[0..slash];
    const name = slug[slash + 1 ..];
    if (!validSlugPart(owner) or !validSlugPart(name)) return null;
    return .{ .owner = owner, .name = name };
}

fn validSlugPart(part: []const u8) bool {
    if (part.len == 0 or part.len > 100 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    for (part) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.') return false;
    }
    return true;
}

/// Storage belongs to the caller's arena.
fn parseEntries(arena: Allocator, bytes: []const u8) ![]const Entry {
    const Row = struct { number: u32, title: []const u8, pr: bool };
    const rows = try json_decode.parseFromSliceLeaky([]const Row, arena, bytes, .{});
    if (rows.len > capacity) return error.TooManyGitHubReferences;
    const entries = try arena.alloc(Entry, rows.len);
    for (rows, entries) |row, *entry| {
        var buffer: [384]u8 = undefined;
        const title = try arena.dupe(u8, text_utils.writeTerminalSafePrefix(&buffer, row.title));
        entry.* = .{
            .number = row.number,
            .kind = if (row.pr) .pull_request else .issue,
            .title = title,
            .label = try arena.print("{s}{d}  {s}", .{ if (row.pr) "#" else "##", row.number, title }),
        };
    }
    return entries;
}

test "GitHub completion requests only open references" {
    try std.testing.expect(std.mem.find(u8, recent_query, "pullRequests(states: OPEN,") != null);
    try std.testing.expect(std.mem.find(u8, recent_query, "issues(states: OPEN,") != null);
    try std.testing.expect(std.mem.find(u8, exact_projection, "select(.state == \"open\")") != null);
}

test "GitHub completion accepts GitHub remotes and filters numbered references by kind" {
    const ssh = githubRepo("git@github.com:a/b.git").?;
    const https = githubRepo("https://github.com/a/b").?;
    try std.testing.expectEqualStrings("a", ssh.owner);
    try std.testing.expectEqualStrings("b", ssh.name);
    try std.testing.expectEqualStrings(ssh.owner, https.owner);
    try std.testing.expectEqualStrings(ssh.name, https.name);
    try std.testing.expect(githubRepo("https://github.com.evil.test/a/b") == null);
    try std.testing.expect(githubRepo("ssh://git@github.com/a/..") == null);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const rows = try parseEntries(arena.allocator(), "[{\"number\":152,\"title\":\"Fix \\u001b[2Jthe picker\",\"pr\":true},{\"number\":9,\"title\":\"Picker issue\",\"pr\":false}]");
    var recent: Job = .{ .arena = undefined, .root = "/repo", .request = .recent, .supported = true, .entries = rows };
    const state: State = .{ .recent = &recent };
    const pr = state.view("/repo", reference.find("#152", 4).?).?;
    try std.testing.expectEqual(@as(usize, 1), pr.count);
    try std.testing.expect(std.mem.findScalar(u8, pr.labels[0], 0x1b) == null);
    try std.testing.expectEqual(@as(usize, 0), state.view("/repo", reference.find("##152", 5).?).?.count);
    const issues = state.view("/repo", reference.find("##picker", 8).?).?;
    try std.testing.expectEqual(@as(u32, 9), issues.numbers[0]);
}
