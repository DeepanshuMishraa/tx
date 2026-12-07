//! A nesting limit for JSON that a provider sends, and for an MCP config file
//! that `fx mcp add` and `remove` rewrite, checked on the raw text before fx
//! parses it. std.json parses any depth, but std.json.Stringify stops past
//! 256 levels in safe builds, and a recursive walk can run out of stack, so
//! text deeper than this must never reach either one.
const std = @import("std");

/// Deep enough for any real tool input or provider metadata, and far enough
/// under Stringify's 256 levels that fx can wrap a value when it saves it.
pub const max_depth = 64;

/// The most arrays and objects one value may nest and still be stringified:
/// std.json.Stringify aborts past this depth in safe builds.
pub const stringify_max_depth = 256;

/// Whether `text` nests objects and arrays deeper than `max_depth`. Brackets
/// inside strings do not count, and a stray closer never drops below zero.
pub fn exceeds(text: []const u8) bool {
    return exceedsDepth(text, max_depth);
}

/// The same for any limit: whether `text` nests deeper than `max` levels.
pub fn exceedsDepth(text: []const u8, max: usize) bool {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        switch (text[i]) {
            '"' => i = stringEnd(text, i + 1),
            '{', '[' => {
                if (depth == max) return true;
                depth += 1;
            },
            '}', ']' => if (depth > 0) {
                depth -= 1;
            },
            else => {},
        }
    }
    return false;
}

/// The index of the quote that ends a string whose text starts at `start`, or
/// `text.len` when the string never ends. A quote ends the string unless an odd
/// number of backslashes come right before it. Saved tool arguments are mostly
/// long strings, so this search for the next quote, not a loop over each byte,
/// keeps the check cheap when fx loads a session.
fn stringEnd(text: []const u8, start: usize) usize {
    var from = start;
    while (std.mem.findScalarPos(u8, text, from, '"')) |quote| {
        var backslashes: usize = 0;
        while (quote - backslashes > start and text[quote - backslashes - 1] == '\\') backslashes += 1;
        if (backslashes % 2 == 0) return quote;
        from = quote + 1;
    }
    return text.len;
}
