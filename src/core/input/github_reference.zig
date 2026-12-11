const std = @import("std");
const image_attachments = @import("../images/image_attachments.zig");

pub const Kind = enum { pull_request, issue };

pub const Query = struct {
    kind: Kind,
    start: usize,
    end: usize,
    text: []const u8,

    pub const max_query_bytes = 80;

    pub fn number(self: Query) ?u32 {
        if (self.text.len == 0) return null;
        for (self.text) |byte| if (!std.ascii.isDigit(byte)) return null;
        const value = std.fmt.parseInt(u32, self.text, 10) catch return null;
        return if (value == 0) null else value;
    }
};

pub fn find(input: []const u8, cursor: usize) ?Query {
    if (cursor > input.len) return null;
    var start = cursor;
    while (start > 0 and !std.ascii.isWhitespace(input[start - 1])) : (start -= 1) {
        if (cursor - start > Query.max_query_bytes + 2) return null;
    }
    const token = input[start..cursor];
    if (!std.mem.startsWith(u8, token, "#")) return null;
    const marks: usize = if (std.mem.startsWith(u8, token, "##")) 2 else 1;
    if (token.len > marks and token[marks] == '#') return null;
    if (token.len - marks > Query.max_query_bytes) return null;

    var end = cursor;
    while (end < input.len and !std.ascii.isWhitespace(input[end])) : (end += 1) {
        if (end - start >= Query.max_query_bytes + marks) return null;
    }
    if (image_attachments.isImagePlaceholderHash(input[0..end], start)) return null;
    return .{
        .kind = if (marks == 1) .pull_request else .issue,
        .start = start,
        .end = end,
        .text = token[marks..],
    };
}

test "GitHub references find the active token and its replacement range" {
    const input = "check ##1520 today";
    const query = find(input, "check ##152".len).?;
    try std.testing.expectEqual(.issue, query.kind);
    try std.testing.expectEqual(@as(?u32, 152), query.number());
    try std.testing.expectEqualStrings("##1520", input[query.start..query.end]);
    try std.testing.expectEqual(.pull_request, find("#", 1).?.kind);
    try std.testing.expect(find("owner#12", 8) == null);
    try std.testing.expect(find("### heading", 3) == null);
}
