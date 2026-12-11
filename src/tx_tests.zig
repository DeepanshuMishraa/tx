//! Tx's own tests run without network, Rex, or filesystem dependencies.
const std = @import("std");
const testing = std.testing;
const Value = std.json.Value;

const t3 = @import("core/t3/t3.zig");
const session = @import("core/t3/session.zig");
const turn = @import("core/t3/turn.zig");
const activity = @import("core/t3/activity.zig");
const requests = @import("core/t3/requests.zig");
const websocket = @import("core/t3/websocket.zig");
const rex_plan = @import("core/rex_rename/plan.zig");
const rex_workspace = @import("core/rex_workspace/rex_workspace.zig");
const rex_plugin = @import("core/rex_workspace/rex_plugin.zig");
const thread_group = @import("core/t3/thread_group.zig");
const threads_command = @import("core/t3/threads_command.zig");
const program_resume = @import("ui/terminal/program_resume.zig");
const feedback = @import("core/feedback/runtime.zig");
const settings_schema = @import("core/config/settings_schema.zig");
const github_reference = @import("core/input/github_reference.zig");
const image_attachments = @import("core/images/image_attachments.zig");
const diff_output = @import("core/output/diff.zig");
const leaf = @import("core/leaf/leaf.zig");

test {
    _ = @import("core/app/github_completion/github_completion.zig");
    _ = @import("core/app/t3_app_runtime.zig");
}

fn parse(arena: std.mem.Allocator, json: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, arena, json, .{});
}

test "composer image placeholders never open the GitHub picker" {
    var first_buf: [32]u8 = undefined;
    var second_buf: [32]u8 = undefined;
    const first = try image_attachments.formatImagePlaceholder(&first_buf, 1);
    const second = try image_attachments.formatImagePlaceholder(&second_buf, 20);
    var input_buf: [96]u8 = undefined;
    const input = try std.mem.print(&input_buf, "{s}{s}, see #42 and ##bug", .{ first, second });
    for (0..first.len + second.len + 2) |cursor| {
        try testing.expectEqual(@as(?github_reference.Query, null), github_reference.find(input, cursor));
    }

    const pr = github_reference.find(input, input.len - " and ##bug".len).?;
    try testing.expectEqual(.pull_request, pr.kind);
    try testing.expectEqual(@as(?u32, 42), pr.number());
    const issue = github_reference.find(input, input.len).?;
    try testing.expectEqual(.issue, issue.kind);
    try testing.expectEqualStrings("bug", issue.text);
}

test "composer thumbnails wrap in paste order within the available rows" {
    const space: image_preview.Box = .{ .cols = 10, .rows = 6 };
    var layout: image_preview.ComposerPreviews = .{};
    try testing.expect(layout.append(.{ .id = 1, .size = .{ .cols = 4, .rows = 1 } }, space));
    try testing.expect(layout.append(.{ .id = 2, .size = .{ .cols = 5, .rows = 2 } }, space));
    try testing.expect(layout.append(.{ .id = 3, .size = .{ .cols = 7, .rows = 3 } }, space));
    try testing.expect(!layout.append(.{ .id = 4, .size = .{ .cols = 4, .rows = 1 } }, space));
    try testing.expectEqual(@as(u16, 6), layout.rows);

    var buf: [512]u8 = undefined;
    var first: std.Io.Writer = .fixed(&buf);
    try layout.writeRow(&first, 0);
    const first_image = std.mem.find(u8, first.buffered(), "\x1b[38;2;0;0;1m").?;
    const second_image = std.mem.find(u8, first.buffered(), "\x1b[38;2;0;0;2m").?;
    try testing.expect(first_image < second_image);

    var gap: std.Io.Writer = .fixed(&buf);
    try layout.writeRow(&gap, 2);
    try testing.expectEqualStrings("", gap.buffered());

    var wrapped: std.Io.Writer = .fixed(&buf);
    try layout.writeRow(&wrapped, 3);
    try testing.expect(std.mem.startsWith(u8, wrapped.buffered(), "\x1b[38;2;0;0;3m"));
}

test "feedback opens the tx issue tracker" {
    try testing.expectEqualStrings("https://github.com/DeepanshuMishraa/tx/issues/new/choose", feedback.url);
}

test "config schemas have distinct tx identifiers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_]settings_schema.File{ .profile, .project }, [_][]const u8{
        "https://github.com/DeepanshuMishraa/tx/schemas/settings.json",
        "https://github.com/DeepanshuMishraa/tx/schemas/project.json",
    }) |file, expected_id| {
        var out: std.Io.Writer.Allocating = .init(alloc);
        try settings_schema.write(&out.writer, file);
        const schema = try parse(alloc, out.written());
        try testing.expectEqualStrings(expected_id, schema.object.get("$id").?.string);
    }
}

// --- follow-ups and messages ---

test "a queued follow-up omits the delivery intent so T3 does not steer it" {
    const p = session.messagePayload("thread", "cmd", "msg", .{ .text = "later", .mode = .queue });
    try testing.expectEqualStrings("queue_after_active", p.dispatchMode.type);
    try testing.expectEqual(@as(?[]const u8, null), p.deliveryIntent);
    try testing.expectEqual(@as(?bool, true), p.explicitQueue);
}

test "a steered follow-up goes into the active run" {
    const p = session.messagePayload("thread", "cmd", "msg", .{ .text = "now", .mode = .steer });
    try testing.expectEqualStrings("start_immediately", p.dispatchMode.type);
    try testing.expectEqualStrings("steer", p.deliveryIntent orelse return error.MissingIntent);
    try testing.expectEqual(@as(?bool, null), p.explicitQueue);
}

test "only the first message seeds the title, from its first line" {
    const first = session.messagePayload("t", "c", "m", .{ .text = "  fix the build\nmore detail", .mode = .start, .first_message = true });
    try testing.expectEqualStrings("fix the build", first.titleSeed orelse return error.MissingSeed);

    const blank = session.messagePayload("t", "c", "m", .{ .text = " \n ", .mode = .start, .first_message = true });
    try testing.expectEqualStrings("New thread", blank.titleSeed orelse return error.MissingSeed);

    const later = session.messagePayload("t", "c", "m", .{ .text = "fix the build", .mode = .start });
    try testing.expectEqual(@as(?[]const u8, null), later.titleSeed);
}

test "a long title seed is cut at a character boundary" {
    const text = @as([79]u8, @splat('a')) ++ "é tail";
    const p = session.messagePayload("t", "c", "m", .{ .text = text, .mode = .start, .first_message = true });
    const seed = p.titleSeed orelse return error.MissingSeed;
    try testing.expect(seed.len <= 80);
    try testing.expect(std.unicode.utf8ValidateSlice(seed));
}

test "/mode and /plan names parse to T3's runtime and interaction modes" {
    try testing.expectEqual(t3.RuntimeMode.@"full-access", t3.RuntimeMode.parse("full-access").?);
    try testing.expectEqual(t3.RuntimeMode.@"approval-required", t3.RuntimeMode.parse("approval-required").?);
    try testing.expectEqual(@as(?t3.RuntimeMode, null), t3.RuntimeMode.parse("yolo"));
    try testing.expectEqual(t3.InteractionMode.plan, t3.InteractionMode.parse("plan").?);
}

// --- runs and transcript order ---

test "the active run is the first one still working" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const projection = try parse(arena.allocator(),
        \\{"runs":[{"id":"r1","status":"completed"},{"id":"r2","status":"waiting"},{"id":"r3","status":"running"}]}
    );
    try testing.expectEqualStrings("r2", turn.activeRun(projection).object.get("id").?.string);

    const idle = try parse(arena.allocator(), "{\"runs\":[{\"id\":\"r1\",\"status\":\"completed\"}]}");
    try testing.expect(turn.activeRun(idle) == .null);
}

test "queued, steering and rolled-back prompts get their own visibility" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const projection = try parse(arena.allocator(),
        \\{"runs":[
        \\  {"id":"r1","status":"running"},
        \\  {"id":"r2","status":"queued"},
        \\  {"id":"r3","status":"rolled_back"}
        \\],"messages":[
        \\  {"id":"m3","role":"user","runId":"r3"},
        \\  {"id":"m2","role":"user","runId":"r2"},
        \\  {"id":"m1","role":"user","runId":"r1","inputIntent":"steer"}
        \\]}
    );
    const messages = try turn.orderedMessages(arena.allocator(), projection);
    try testing.expectEqual(@as(usize, 3), messages.len);
    // Sorted by run, not by the order T3 listed them.
    try testing.expectEqualStrings("m1", messages[0].value.object.get("id").?.string);
    try testing.expectEqual(turn.Visibility.steering, messages[0].visibility);
    try testing.expectEqual(turn.Visibility.queued, messages[1].visibility);
    try testing.expectEqual(turn.Visibility.hidden, messages[2].visibility);
}

test "a steer T3 delivered into the running run shows at once" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const projection = try parse(arena.allocator(),
        \\{"runs":[{"id":"r1","status":"running"}],
        \\"messages":[{"id":"m1","role":"user","runId":"r1","inputIntent":"steer"}],
        \\"turnItems":[{"type":"user_message","messageId":"m1","runId":"r1","status":"completed","inputIntent":"steer"}]}
    );
    const messages = try turn.orderedMessages(arena.allocator(), projection);
    try testing.expectEqual(turn.Visibility.steered, messages[0].visibility);
}

test "a completed run is not done while its reply still streams" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const run = try parse(arena.allocator(), "{\"id\":\"r1\",\"status\":\"completed\"}");
    const streaming = try parse(arena.allocator(), "{\"messages\":[{\"runId\":\"r1\",\"streaming\":true}]}");
    const settled = try parse(arena.allocator(), "{\"messages\":[{\"runId\":\"r1\",\"streaming\":false}]}");
    try testing.expectEqual(@as(@TypeOf(turn.outcome(streaming, run)), null), turn.outcome(streaming, run));
    try testing.expectEqual(.completed, turn.outcome(settled, run).?);

    const cancelled = try parse(arena.allocator(), "{\"id\":\"r1\",\"status\":\"cancelled\"}");
    try testing.expectEqual(.interrupted, turn.outcome(settled, cancelled).?);
}

// --- tool rows ---

test "provider tools map onto Tx tool rows" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const read = (try activity.tool(a, try parse(a,
        \\{"type":"dynamic_tool","toolName":"Read","status":"completed","input":{"file_path":"/repo/src/main.zig"}}
    ))) orelse return error.NotATool;
    try testing.expectEqualStrings("read_file", read.name);
    try testing.expectEqualStrings("Read src/main.zig", try read.phrase(a, "/repo"));

    const agent = (try activity.tool(a, try parse(a,
        \\{"type":"dynamic_tool","toolName":"Task","status":"inProgress","input":{"description":"audit auth"}}
    ))) orelse return error.NotATool;
    try testing.expectEqualStrings("subagent", agent.name);
    try testing.expectEqualStrings("Subagent running: audit auth", try agent.phrase(a, "/repo"));

    const unknown = (try activity.tool(a, try parse(a,
        \\{"type":"mcp_tool_call","toolName":"linear_search","status":"completed","input":{"q":"bug"}}
    ))) orelse return error.NotATool;
    try testing.expectEqualStrings("linear_search", unknown.name);
    try testing.expectEqualStrings("Called linear_search", try unknown.phrase(a, "/repo"));

    try testing.expectEqual(@as(?activity.Tool, null), try activity.tool(a, try parse(a, "{\"type\":\"assistant_message\"}")));
}

test "a command that exits non-zero shows as failed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const row = (try activity.tool(a, try parse(a,
        \\{"type":"command_execution","status":"completed","input":"zig build","exitCode":1}
    ))) orelse return error.NotATool;
    try testing.expectEqual(activity.State.failed, row.state);
    try testing.expectEqualStrings("Ran zig build", try row.phrase(a, "/repo"));
}

test "an edit's diff comes from T3's whole turn item" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("@@ -1 +1 @@\n-x\n+y\n", activity.editDiff(try parse(a,
        \\{"type":"file_change","diffStr":"@@ -1 +1 @@\n-x\n+y\n"}
    )));
    try testing.expectEqualStrings("@@ -1 +1 @@\n", activity.editDiff(try parse(a,
        \\{"item":{"type":"file_change","diffStr":"@@ -1 +1 @@\n"}}
    )));
    try testing.expectEqualStrings("", activity.editDiff(try parse(a, "{\"type\":\"file_change\"}")));
}

// --- diffs ---

const plain_diff_styles: diff_output.FormatStyles = .{ .added_fg = "", .removed_fg = "", .context_fg = "", .reset = "" };

test "a unified diff draws as Tx's numbered diff rows" {
    const out = try diff_output.formatUnifiedDiff(testing.allocator,
        \\--- /repo/a.zig
        \\+++ /repo/a.zig
        \\@@ -9,3 +9,3 @@ fn main
        \\ keep
        \\-old
        \\+new
        \\\ No newline at end of file
        \\@@ -40 +40,2 @@
        \\ tail
        \\+++ added row that looks like a header
        \\
    , diff_output.max_unified_rows, 0, plain_diff_styles);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(
        "  │  9   keep\n" ++
            "  │ 10 - old\n" ++
            "  │ 10 + new\n" ++
            "  │      ⋯\n" ++
            "  │ 40   tail\n" ++
            "  │ 41 + ++ added row that looks like a header\n",
        out,
    );
}

test "a long unified diff stops at its row cap" {
    var unified: std.ArrayList(u8) = .empty;
    defer unified.deinit(testing.allocator);
    try unified.appendSlice(testing.allocator, "@@ -0,0 +1,5 @@\n");
    for (0..5) |_| try unified.appendSlice(testing.allocator, "+row\n");
    const out = try diff_output.formatUnifiedDiff(testing.allocator, unified.items, 2, 0, plain_diff_styles);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("  │ 1 + row\n  │ 2 + row\n  │     ⋯ 3 more lines\n", out);
}

test "a unified diff row wider than the pane ends in an ellipsis" {
    const out = try diff_output.formatUnifiedDiff(testing.allocator, "@@ -1 +1 @@\n-abcdefghij\n+é123456789\n", 50, 16, plain_diff_styles);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("  │ 1 - abcdefg…\n  │ 1 + é123456…\n", out);
}

test "text that is not a unified diff draws no rows" {
    const none = try diff_output.formatUnifiedDiff(testing.allocator, "hello\nworld\n", 50, 0, plain_diff_styles);
    defer testing.allocator.free(none);
    try testing.expectEqualStrings("", none);
}

test "any bytes after a hunk header draw without a crash" {
    var prng = std.Random.DefaultPrng.init(0x7a11);
    var input: [272]u8 = undefined;
    const header = "@@ -1,9 +1,9 @@\n";
    @memcpy(input[0..header.len], header);
    for (0..500) |_| {
        prng.random().bytes(input[header.len..]);
        const out = try diff_output.formatUnifiedDiff(testing.allocator, &input, 50, 20, plain_diff_styles);
        testing.allocator.free(out);
    }
}

// --- leaf ---

test "leaf commands open pull requests, checks, and diffs" {
    var buf: [leaf.max_argv][]const u8 = undefined;
    const Case = struct { text: []const u8, argv: []const []const u8, command: []const u8 };
    const cases = [_]Case{
        .{ .text = "/pr", .argv = &.{ "leaf", "pr" }, .command = "leaf pr" },
        .{ .text = "/pr 12", .argv = &.{ "leaf", "pr", "12" }, .command = "leaf pr 12" },
        .{ .text = "/checks owner/repo#3", .argv = &.{ "leaf", "pr", "owner/repo#3" }, .command = "leaf pr owner/repo#3" },
        .{ .text = "/diff", .argv = &.{ "leaf", "diff" }, .command = "leaf diff" },
        .{ .text = "/diff staged", .argv = &.{ "leaf", "diff", "--staged" }, .command = "leaf diff --staged" },
        .{ .text = " /diff branch ", .argv = &.{ "leaf", "diff", "--branch" }, .command = "leaf diff --branch" },
        .{ .text = "/diff main...HEAD", .argv = &.{ "leaf", "diff", "main...HEAD" }, .command = "leaf diff main...HEAD" },
    };
    for (cases) |case| {
        const view = switch (leaf.parse(case.text) orelse return error.NotLeaf) {
            .view => |view| view,
            .usage => return error.UnexpectedUsage,
        };
        const args = leaf.argv(view, &buf);
        try testing.expectEqual(case.argv.len, args.len);
        for (case.argv, args) |want, got| try testing.expectEqualStrings(want, got);
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try leaf.writeCommand(view, &out.writer);
        try testing.expectEqualStrings(case.command, out.written());
        try testing.expect(!view.opensChecks());
    }

    const checks = (leaf.parse("/checks") orelse return error.NotLeaf).view;
    try testing.expect(checks.opensChecks());
    try testing.expectEqualStrings("/bin/sh", leaf.argv(checks, &buf)[0]);
}

test "leaf commands refuse arguments leaf would read as flags" {
    for ([_][]const u8{ "/pr --web", "/checks 1 2", "/diff -s", "/diff a\x1bb" }) |text| {
        switch (leaf.parse(text) orelse return error.NotLeaf) {
            .usage => {},
            .view => return error.ExpectedUsage,
        }
    }
    for ([_][]const u8{ "/prs", "/provider", "/differ", "pr" }) |text| {
        try testing.expectEqual(@as(?leaf.Parsed, null), leaf.parse(text));
    }
}

test "T3 run IDs end in the turn ordinal" {
    try testing.expectEqual(@as(u64, 7), activity.turnId("thread-abc:run:7"));
    try testing.expect(activity.turnId("no-ordinal") == activity.turnId("no-ordinal"));
}

// --- approvals and questions ---

test "the oldest pending request is the one the composer answers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const projection = try parse(arena.allocator(),
        \\{"runtimeRequests":[
        \\  {"id":"q0","status":"resolved"},
        \\  {"id":"q1","status":"pending"},
        \\  {"id":"q2","status":"pending"}
        \\],"turnItems":[
        \\  {"type":"approval_request","requestId":"q0","prompt":"old"},
        \\  {"type":"user_input_request","requestId":"q2","questions":[{"id":"x"}]},
        \\  {"type":"approval_request","requestId":"q1","title":"Run rm -rf build?"}
        \\]}
    );
    const request = requests.pending(projection) orelse return error.NoRequest;
    try testing.expectEqualStrings("q1", request.id);
    try testing.expectEqual(requests.Kind.approval, request.kind);
    try testing.expectEqualStrings("Run rm -rf build?", request.prompt());

    const none = try parse(arena.allocator(), "{\"runtimeRequests\":[]}");
    try testing.expect(requests.pending(none) == null);
}

test "approval choices follow T3's options, or fall back to the defaults" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var buf: [8]requests.Choice = undefined;

    const offered: requests.Pending = .{ .id = "q", .kind = .approval, .item = try parse(arena.allocator(),
        \\{"options":[{"decision":"accept","label":"Yes"},{"decision":"bogus"},{"decision":"cancel"}]}
    ) };
    const picked = requests.choices(offered, &buf);
    try testing.expectEqual(@as(usize, 2), picked.len);
    try testing.expectEqualStrings("Yes", picked[0].label);
    try testing.expectEqual(t3.ApprovalDecision.cancel, picked[1].decision);
    try testing.expectEqualStrings("cancel", picked[1].label);

    const bare: requests.Pending = .{ .id = "q", .kind = .approval, .item = .null };
    const defaults = requests.choices(bare, &buf);
    try testing.expectEqual(@as(usize, 3), defaults.len);
    try testing.expectEqual(t3.ApprovalDecision.decline, defaults[2].decision);
}

// --- transport ---

test "websocket accept key matches RFC 6455's example" {
    var out: [28]u8 = undefined;
    try testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", websocket.acceptKey("dGhlIHNhbXBsZSBub25jZQ==", &out));
}

// --- Rex ---

test "the Rex session takes the project folder's name" {
    try testing.expectEqualStrings("tx", rex_workspace.sessionLabel("/Users/me/code/tx"));
    try testing.expectEqualStrings("tx", rex_workspace.sessionLabel("/Users/me/code/tx/"));
}

test "thread titles become clean Rex labels" {
    var out: [rex_plan.max_label_bytes]u8 = undefined;
    try testing.expectEqualStrings("fix the build", rex_plan.labelFromTitle("  fix\tthe\x07 build\n", &out).?);
    try testing.expectEqual(@as(?[]const u8, null), rex_plan.labelFromTitle(" \x01 ", &out));
    const accents: [200][2]u8 = @splat("é".*);
    const long = rex_plan.labelFromTitle(std.mem.sliceAsBytes(&accents), &out).?;
    try testing.expectEqual(rex_plan.max_label_chars, std.unicode.utf8CountCodepoints(long) catch unreachable);
}

test "Tx renames only sessions Rex or Tx named" {
    try testing.expectEqual(rex_plan.Decision.rename, rex_plan.decide("morning-atoll", "tx", null));
    try testing.expectEqual(rex_plan.Decision.already_named, rex_plan.decide("tx", "tx", null));
    try testing.expectEqual(rex_plan.Decision.rename, rex_plan.decide("old title", "new title", "old title"));
    try testing.expectEqual(rex_plan.Decision.named_by_someone_else, rex_plan.decide("My Work", "tx", "old title"));
}

// --- thread groups ---

test "threads group as needs input, working, done, settled" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(thread_group.Group.working, thread_group.of(try parse(a, "{\"status\":\"running\",\"settled\":false}")));
    try testing.expectEqual(thread_group.Group.working, thread_group.of(try parse(a, "{\"status\":\"completed\",\"blockedOnThreadWait\":true}")));
    try testing.expectEqual(thread_group.Group.working, thread_group.of(try parse(a, "{\"status\":\"waiting\"}")));
    // Only a pending approval or question needs the person.
    try testing.expectEqual(thread_group.Group.needs_input, thread_group.of(try parse(a, "{\"status\":\"running\",\"pendingRuntimeRequest\":{\"kind\":\"user_input\"}}")));
    try testing.expectEqual(thread_group.Group.needs_input, thread_group.of(try parse(a, "{\"status\":\"running\",\"pendingRequestCount\":1}")));
    try testing.expectEqual(thread_group.Group.settled, thread_group.of(try parse(a, "{\"status\":\"completed\",\"pendingRuntimeRequest\":null,\"pendingRequestCount\":0,\"settled\":true}")));
    try testing.expectEqual(thread_group.Group.done, thread_group.of(try parse(a, "{\"status\":\"completed\",\"settled\":false}")));
    try testing.expectEqual(thread_group.Group.done, thread_group.of(try parse(a, "{\"status\":\"interrupted\"}")));
    try testing.expectEqual(thread_group.Group.settled, thread_group.of(try parse(a, "{\"status\":\"running\",\"settled\":true}")));
    try testing.expectEqual(thread_group.Group.settled, thread_group.of(try parse(a, "{\"settledAt\":\"2026-12-07T06:14:19.629Z\"}")));
}

// --- error messages and /errors ---

test "T3 connection errors explain what to do" {
    const unreachable_server = t3.failure.explain(error.ConnectionRefused) orelse return error.TestExpectedExplanation;
    try testing.expect(std.mem.indexOf(u8, unreachable_server, "T3 Code") != null);
    try testing.expect(t3.failure.explain(error.T3SignInRequired) != null);
    // An error with no specific advice is named by the caller instead.
    try testing.expectEqual(@as(?[]const u8, null), t3.failure.explain(error.OutOfMemory));
}

test "/errors takes on or off" {
    try testing.expectEqual(t3.preference.ErrorNotices.off, t3.preference.ErrorNotices.parseName("off\n").?);
    try testing.expectEqual(t3.preference.ErrorNotices.on, t3.preference.ErrorNotices.parseName("on").?);
    try testing.expectEqual(@as(?t3.preference.ErrorNotices, null), t3.preference.ErrorNotices.parseName("maybe"));
}

test "T3 command usage reads counts for known commands and skips the rest" {
    const names = [_][]const u8{ "/model", "/mode", "/new" };
    var counts: [names.len]u32 = @splat(0);
    t3.preference.parseCommandUsage("/mode 7\n/gone 3\n/model x\nbad\n/new 2\n", &names, &counts);
    try testing.expectEqualSlices(u32, &.{ 0, 7, 2 }, &counts);
}

test "/fast finds a model's fast switch and flips it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const claude: t3.Model = .{ .id = "claude-opus-5-5", .label = "", .options = (try parse(a,
        \\[{"id":"effort","type":"select","options":[]},{"id":"fastMode","label":"Fast Mode","type":"boolean"}]
    )).array.items };
    const claude_fast = claude.fast().?;
    try testing.expect(!claude_fast.isOn(null));
    try testing.expect(claude_fast.toggled(null).bool);
    try testing.expect(claude_fast.isOn(.{ .bool = true }));
    try testing.expect(!claude_fast.toggled(.{ .bool = true }).bool);

    const codex: t3.Model = .{ .id = "gpt", .label = "", .options = (try parse(a,
        \\[{"id":"serviceTier","label":"Service Tier","type":"select","options":[{"id":"default","label":"Standard"},{"id":"priority","label":"Fast","isDefault":true},{"id":"ultrafast","label":"Ultrafast"}],"currentValue":"priority"}]
    )).array.items };
    const codex_fast = codex.fast().?;
    try testing.expect(codex_fast.isOn(null));
    try testing.expectEqualStrings("default", codex_fast.toggled(null).string);
    try testing.expect(codex_fast.isOn(.{ .string = "ultrafast" }));
    try testing.expectEqualStrings("priority", codex_fast.toggled(.{ .string = "default" }).string);

    const plain: t3.Model = .{ .id = "grok", .label = "", .options = (try parse(a,
        \\[{"id":"reasoningEffort","type":"select","options":[{"id":"high","label":"High"}]}]
    )).array.items };
    try testing.expect(plain.fast() == null);
}

test "tx threads lists every project's threads by group, newest first, without subagents or archived ones" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const snapshot = try parse(a,
        \\{"projects":[{"id":"p1","title":"tx","workspaceRoot":"/w/tx"},{"id":"p2","title":"rec","workspaceRoot":"/w/rec"}],
        \\ "threads":[
        \\  {"id":"old","title":"Old","projectId":"p1","status":"completed","settledAt":"2026-01-01T00:00:00.000Z","updatedAt":"2026-01-01T00:00:00.000Z","archivedAt":null,"deletedAt":null},
        \\  {"id":"new","title":"New","projectId":"p2","status":"completed","settledAt":"2026-02-01T00:00:00.000Z","updatedAt":"2026-02-01T00:00:00.000Z","archivedAt":null,"deletedAt":null},
        \\  {"id":"ask","title":"","projectId":"p2","status":"running","pendingRuntimeRequest":{"kind":"approval"},"archivedAt":null,"deletedAt":null},
        \\  {"id":"sub","title":"Sub","projectId":"p1","status":"running","lineage":{"parentThreadId":"ask"},"archivedAt":null,"deletedAt":null},
        \\  {"id":"gone","title":"Gone","projectId":"p1","status":"completed","archivedAt":"2026-01-02T00:00:00.000Z","deletedAt":null}
        \\ ]}
    );
    const rows = try threads_command.rows(a, snapshot);
    try testing.expectEqual(@as(usize, 3), rows.len);
    try testing.expectEqualStrings("ask", rows[0].threadId);
    try testing.expectEqualStrings("needs_input", rows[0].group);
    try testing.expectEqualStrings("Untitled thread", rows[0].title);
    try testing.expectEqualStrings("new", rows[1].threadId);
    try testing.expectEqualStrings("/w/rec", rows[1].projectRoot);
    try testing.expectEqualStrings("old", rows[2].threadId);
}

test "pinned threads come first in T3's pin order, unless they need input" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const snapshot = try parse(a,
        \\{"projects":[],"threads":[
        \\  {"id":"later","title":"Later","status":"completed","settledAt":"2026-01-01T00:00:00.000Z","pinnedAt":"2026-01-03T00:00:00.000Z","pinOrderKey":"b","updatedAt":"2026-03-01T00:00:00.000Z","archivedAt":null,"deletedAt":null},
        \\  {"id":"first","title":"First","status":"completed","pinnedAt":"2026-01-02T00:00:00.000Z","pinOrderKey":"a","updatedAt":"2026-01-01T00:00:00.000Z","archivedAt":null,"deletedAt":null},
        \\  {"id":"asks","title":"Asks","status":"running","pinnedAt":"2026-01-02T00:00:00.000Z","pinOrderKey":"c","pendingRuntimeRequest":{"kind":"user_input"},"archivedAt":null,"deletedAt":null},
        \\  {"id":"plain","title":"Plain","status":"completed","archivedAt":null,"deletedAt":null}
        \\]}
    );
    const rows = try threads_command.rows(a, snapshot);
    try testing.expectEqual(@as(usize, 4), rows.len);
    try testing.expectEqualStrings("first", rows[0].threadId);
    try testing.expectEqualStrings("pinned", rows[0].group);
    try testing.expectEqualStrings("later", rows[1].threadId);
    try testing.expectEqualStrings("asks", rows[2].threadId);
    try testing.expectEqualStrings("needs_input", rows[2].group);
    try testing.expectEqualStrings("plain", rows[3].threadId);
}

test "settledOverride wins over the settled fields" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(thread_group.Group.done, thread_group.of(try parse(a, "{\"status\":\"completed\",\"settledAt\":\"2026-01-01T00:00:00.000Z\",\"settledOverride\":\"active\"}")));
    try testing.expectEqual(thread_group.Group.settled, thread_group.of(try parse(a, "{\"status\":\"completed\",\"settledOverride\":\"settled\"}")));
}

// --- effort ---

test "Claude's `effort` option is the model's thinking level, as Codex's `reasoningEffort` is" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const options = try parse(arena.allocator(),
        \\[{"id":"effort","label":"Reasoning","type":"select","options":[{"id":"low"},{"id":"medium","isDefault":true},{"id":"high"}]},
        \\{"id":"fastMode","label":"Fast Mode","type":"boolean"}]
    );
    const model: t3.Model = .{ .id = "claude-opus-5-5", .label = "Claude Opus 5.5", .options = options.array.items };
    const descriptor = model.reasoning() orelse return error.TestExpectedEffort;
    try testing.expectEqualStrings("medium", t3.reasoningDefault(descriptor));
}

test "any provider's thinking level is found by its id or its label" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        // Cursor
        \\[{"id":"fastMode","type":"boolean"},{"id":"reasoning","label":"Reasoning","type":"select","options":[{"id":"high","isDefault":true}]}]
        ,
        // Pi
        \\[{"id":"thinking","label":"Thinking","type":"select","options":[{"id":"off"},{"id":"high","isDefault":true}]}]
        ,
        // A provider Tx doesn't know, labeled for people
        \\[{"id":"speed","label":"Speed","type":"select","options":[{"id":"fast"}]},{"id":"depth","label":"Effort","type":"select","options":[{"id":"high","isDefault":true}]}]
        ,
    }) |json| {
        const model: t3.Model = .{ .id = "m", .label = "m", .options = (try parse(a, json)).array.items };
        const descriptor = model.reasoning() orelse return error.TestExpectedEffort;
        try testing.expectEqualStrings("high", t3.reasoningDefault(descriptor));
    }
    const plain: t3.Model = .{ .id = "m", .label = "m", .options = (try parse(a, "[{\"id\":\"serviceTier\",\"label\":\"Speed\",\"type\":\"select\"}]")).array.items };
    try testing.expectEqual(@as(?Value, null), plain.reasoning());
}

// --- /usage and /widget ---

const usage_limits = t3.usage_limits;

test "usage limits list the session window before the weekly one, as % left" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const provider = try parse(arena.allocator(),
        \\{"instanceId":"claudeAgent","usageLimits":{"checkedAt":"2026-12-07T14:58:12.955Z","windows":[
        \\{"id":"seven_day","kind":"weekly","label":"Weekly","usedPercent":65,"resetsAt":"2026-12-09T01:00:00.245Z","windowDurationMins":10080},
        \\{"id":"five_hour","kind":"session","label":"Session","usedPercent":4.4,"resetsAt":"2026-12-07T15:40:00.245Z","windowDurationMins":300}]}}
    );
    const report = usage_limits.parse(provider) orelse return error.TestExpectedLimits;
    const windows = switch (report.limits) {
        .windows => |*windows| windows.slice(),
        .unavailable => return error.TestExpectedWindows,
    };
    try testing.expectEqual(@as(usize, 2), windows.len);
    try testing.expectEqual(usage_limits.Kind.session, windows[0].kind);
    try testing.expectEqual(@as(u8, 96), windows[0].remainingPercent());
    try testing.expectEqual(@as(u8, 35), windows[1].remainingPercent());
    var label: [16]u8 = undefined;
    try testing.expectEqualStrings("5h", windows[0].shortLabel(&label));
    try testing.expectEqualStrings("week", windows[1].shortLabel(&label));
    try testing.expectEqual(@as(?i64, 1796658000245), windows[0].resets_at_ms);
}

test "usage limits say why a provider has none" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(?usage_limits.Report, null), usage_limits.parse(try parse(a, "{\"instanceId\":\"cursor\"}")));
    const unsupported = usage_limits.parse(try parse(a, "{\"usageLimits\":{\"windows\":[],\"unavailable\":{\"reason\":\"unsupported\"}}}")) orelse return error.TestExpectedLimits;
    try testing.expectEqualStrings("This account has no subscription limits.", unsupported.limits.unavailable);
}

test "T3 timestamps parse to Unix milliseconds" {
    try testing.expectEqual(@as(?i64, 0), usage_limits.parseTimestamp("1970-01-01T00:00:00Z"));
    try testing.expectEqual(@as(?i64, 951782400500), usage_limits.parseTimestamp("2000-02-29T00:00:00.5Z"));
    try testing.expectEqual(@as(?i64, null), usage_limits.parseTimestamp("2026-12-07 15:40:00"));
    try testing.expectEqual(@as(?i64, null), usage_limits.parseTimestamp("2026-13-07T15:40:00Z"));
}

test "reset times read as minutes, hours or days" {
    var out: [32]u8 = undefined;
    const minute = std.time.ms_per_min;
    try testing.expectEqualStrings("42m", usage_limits.formatDuration(&out, 0, 42 * minute));
    try testing.expectEqualStrings("3h 5m", usage_limits.formatDuration(&out, 0, 185 * minute));
    try testing.expectEqualStrings("1d 10h", usage_limits.formatDuration(&out, 0, (34 * 60 + 20) * minute));
    try testing.expectEqualStrings("now", usage_limits.formatDuration(&out, 10, 5));
}

test "/widget takes on or off" {
    try testing.expectEqual(t3.preference.UsageWidget.on, t3.preference.UsageWidget.parseName(" on\n").?);
    try testing.expectEqual(t3.preference.UsageWidget.off, t3.preference.UsageWidget.parseName("off").?);
    try testing.expectEqual(@as(?t3.preference.UsageWidget, null), t3.preference.UsageWidget.parseName("maybe"));
}

test "the saved inline diff choice reads on or off" {
    try testing.expectEqual(t3.preference.InlineDiffs.on, t3.preference.InlineDiffs.parseName("on\n").?);
    try testing.expectEqual(t3.preference.InlineDiffs.off, t3.preference.InlineDiffs.parseName(" off").?);
    try testing.expectEqual(@as(?t3.preference.InlineDiffs, null), t3.preference.InlineDiffs.parseName("yes"));
}

// --- Rex plugin install ---

test "Rex's config path follows REX_CONFIG, then XDG, then HOME" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const explicit = try rex_plugin.Paths.resolve(a, "/etc/rex/main.lua", "/x", "/h");
    try testing.expectEqualStrings("/etc/rex/main.lua", explicit.init_file);
    try testing.expectEqualStrings("/etc/rex/plugins/tx/init.lua", explicit.plugin_file);
    const xdg = try rex_plugin.Paths.resolve(a, "", "/x", "/h");
    try testing.expectEqualStrings("/x/rex/init.lua", xdg.init_file);
    const home = try rex_plugin.Paths.resolve(a, null, null, "/h");
    try testing.expectEqualStrings("/h/.config/rex/init.lua", home.init_file);
    try testing.expectError(error.RexConfigFolderUnknown, rex_plugin.Paths.resolve(a, null, null, null));
}

test "install adds Tx's block once, reinstall replaces it, uninstall removes only it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const user = "rex.bind(\"cmd+b\", \"client.sidebar.toggle\")\n";
    const block = try rex_plugin.managedBlock(a, "/h/plugins/tx/init.lua", "/bin/t\"x");
    try testing.expect(std.mem.indexOf(u8, block, "setup({ tx = \"/bin/t\\\"x\" })") != null);

    const installed = try rex_plugin.withBlock(a, user, block);
    try testing.expect(std.mem.startsWith(u8, installed, user));
    try testing.expect(std.mem.endsWith(u8, installed, block));

    const newer = try rex_plugin.managedBlock(a, "/h/plugins/tx/init.lua", "/opt/tx");
    const reinstalled = try rex_plugin.withBlock(a, installed, newer);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, reinstalled, "-- >>> tx >>>"));
    try testing.expect(std.mem.indexOf(u8, reinstalled, "/opt/tx") != null);

    const removed = try rex_plugin.withBlock(a, reinstalled, null);
    try testing.expectEqualStrings(user ++ "\n", removed);

    try testing.expectError(error.RexInitBlockUnterminated, rex_plugin.withBlock(a, "-- >>> tx >>>\nno end", null));
}

test "the Rex plugin defines the palette action" {
    try testing.expect(std.mem.indexOf(u8, rex_plugin.source, "name = \"tx_threads\"") != null);
    try testing.expect(std.mem.indexOf(u8, rex_plugin.source, "rex.ui.pick") != null);
}

// --- thread resume record ---

test "a thread's resume record carries TX_T3_THREAD and changes only with the thread" {
    const token = "abcdefghijklmnopqrstuvwxyz012345";
    var reporter: program_resume.Reporter = .{};
    const process: program_resume.Reporter.Process = .{ .pid = 42, .time_s = 1_800_000_000, .executable = "tx", .cwd = "/repo" };
    const argv = [_][]const u8{ "/usr/bin/env", "TX_T3_THREAD=t-1", "tx" };
    const report = reporter.updateArgv(token, process, "t-1", &argv) orelse return error.NoReport;
    try testing.expect(std.mem.startsWith(u8, report, "\x1b]7577;pid=42:time=1800000000:argv="));
    var encoded: [64]u8 = undefined;
    const thread_arg = std.base64.standard.Encoder.encode(&encoded, "TX_T3_THREAD=t-1");
    try testing.expect(std.mem.indexOf(u8, report, thread_arg) != null);
    try testing.expect(reporter.reported);

    try testing.expectEqual(@as(?[]const u8, null), reporter.updateArgv(token, process, "t-1", &argv));
    try testing.expect(reporter.updateArgv(token, process, "t-2", &argv) != null);
}

test "a provider's Skill and ToolSearch calls show as Tx toolbox rows" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const skill = (try activity.tool(a, try parse(a,
        \\{"type":"dynamic_tool","toolName":"Skill","status":"completed","input":{"skill":"research"}}
    ))) orelse return error.NotATool;
    try testing.expectEqualStrings("toolbox", skill.name);
    try testing.expectEqualStrings("Opened skill research", try skill.phrase(a, "/repo"));

    const search = (try activity.tool(a, try parse(a,
        \\{"type":"dynamic_tool","toolName":"ToolSearch","status":"inProgress","input":{"query":"slack"}}
    ))) orelse return error.NotATool;
    try testing.expectEqualStrings("toolbox", search.name);
    try testing.expectEqualStrings("Searching tools for slack", try search.phrase(a, "/repo"));
}

// --- image thumbnails ---

const image_preview = @import("ui/image_preview/image_preview.zig");
const user_message_card = @import("ui/assistant/user_message_card.zig");

test {
    _ = image_preview;
}

/// A PNG's signature and IHDR chunk for a 1600x900 image: all a preview
/// reads of the file.
const png_1600x900_header = "\x89PNG\r\n\x1a\n" ++ "\x00\x00\x00\x0dIHDR" ++ "\x00\x00\x06\x40" ++ "\x00\x00\x03\x84" ++ "\x08\x06\x00\x00\x00" ++ "\x00\x00\x00\x00";

test "a sent message draws a PNG large under its text, and only where the terminal can" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "shot.png", .data = png_1600x900_header });
    const relative = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/shot.png", .{tmp.sub_path});
    defer testing.allocator.free(relative);
    const png_path = try @import("core/shared/io.zig").realpathAlloc(testing.allocator, relative);
    defer testing.allocator.free(png_path);
    var png_type = "image/png".*;
    var images = [_]@import("core/shared/types.zig").ImageAttachment{.{ .id = 1, .path = png_path, .media_type = &png_type }};
    const placeholder = "\u{10EEEE}";

    const plain = try user_message_card.buildUserPromptCardWithSkillTokensForTerminalPresentation(testing.allocator, "look", &images, 80, &.{});
    defer testing.allocator.free(plain);
    try testing.expect(std.mem.indexOf(u8, plain, placeholder) == null);

    image_preview.enabled = true;
    defer image_preview.enabled = false;
    const card = try user_message_card.buildUserPromptCardWithSkillTokensForTerminalPresentation(testing.allocator, "look", &images, 80, &.{});
    defer testing.allocator.free(card);
    // The text row, a blank row, then 17 rows of 60 cells: 16:9 at full width.
    try testing.expectEqual(@as(usize, 1 + 1 + 17), std.mem.count(u8, card, "\n"));
    try testing.expectEqual(@as(usize, 17 * 60), std.mem.count(u8, card, placeholder));

    // The terminal gets the image once, by path.
    var buf: [image_preview.max_transmit_bytes]u8 = undefined;
    const sequence = image_preview.nextTransmit(&buf) orelse return error.NothingSent;
    try testing.expect(std.mem.startsWith(u8, sequence, "\x1b_Ga=T,U=1,q=2,f=100,t=f,"));
    try testing.expectEqual(@as(?[]const u8, null), image_preview.nextTransmit(&buf));
    image_preview.forgetSent();
    try testing.expect(image_preview.nextTransmit(&buf) != null);
}
