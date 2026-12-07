//! Limits that keep one hook from slowing down or flooding fx.

const std = @import("std");

/// How long one hook may run when it sets no timeout of its own.
pub const default_timeout_ms: u32 = 60_000;
/// The longest timeout a hook may ask for.
pub const max_timeout_ms: u32 = 600_000;
/// The most characters in each of these, per field: added context, a reason, continue text,
/// a stop reason, and a message. A longer one is cut, and the person sees a notice.
pub const text_chars: usize = 10_000;
/// How many times Stop may keep one turn going.
pub const stop_continuations_per_turn: u8 = 3;
/// How many times SubagentStop may keep one subagent going.
pub const subagent_stop_continuations: u8 = 3;
/// The most stdout bytes fx reads from one hook.
pub const stdout_bytes: usize = 1024 * 1024;
/// The most stderr bytes fx reads from one hook.
pub const stderr_bytes: usize = 64 * 1024;
/// The most bytes in a hook id.
pub const hook_id_bytes: usize = 128;
/// The most bytes in a hook matcher.
pub const matcher_bytes: usize = 1024;
/// The most hooks fx reads from one file.
pub const hooks_per_file: usize = 256;

/// Text after a cut, and whether the cut took anything away.
const Cut = struct { text: []const u8, was_cut: bool };

/// Returns the longest prefix of `text` with at most `max_chars` characters, cut only on
/// a UTF-8 boundary. The result borrows `text`; no memory is allocated.
pub fn cutChars(text: []const u8, max_chars: usize) Cut {
    var count: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (count == max_chars) return .{ .text = text[0..i], .was_cut = true };
        const seq_len: usize = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const len = if (i + seq_len > text.len) 1 else seq_len;
        count += 1;
        i += len;
    }
    return .{ .text = text, .was_cut = false };
}
