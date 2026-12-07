//! Decides the Rex session label for a chat title, and whether fx may set it.
//! No I/O, no clock, no allocation: the caller reads Rex and carries out the
//! decision.

const std = @import("std");
const display_width = @import("../shared/display_width.zig");

/// Rex refuses a longer label: `rex session rename` fails with exit 2.
pub const max_label_chars = 128;
/// Room for `max_label_chars` characters of 4 bytes each.
pub const max_label_bytes = max_label_chars * 4;

pub const Decision = enum {
    /// The label is Rex's own or the one fx last applied, and differs.
    rename,
    /// The session already has the label.
    already_named,
    /// A person or another program named the session. fx leaves it alone.
    named_by_someone_else,
};

/// True for the label Rex gives a session that nobody named, such as
/// `morning-atoll`: two runs of lowercase ASCII letters joined by one hyphen.
fn isRexMadeUpLabel(label: []const u8) bool {
    const hyphen = std.mem.findScalar(u8, label, '-') orelse return false;
    return isLowercaseWord(label[0..hyphen]) and isLowercaseWord(label[hyphen + 1 ..]);
}

fn isLowercaseWord(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| {
        if (byte < 'a' or byte > 'z') return false;
    }
    return true;
}

/// The label fx asks Rex for: `title` without control characters or broken
/// UTF-8, trimmed of spaces at both ends, and cut at a whole character after
/// `max_label_chars` characters. Null when nothing is left. The result points
/// into `out`.
pub fn labelFromTitle(title: []const u8, out: *[max_label_bytes]u8) ?[]const u8 {
    var written: usize = 0;
    var chars: usize = 0;
    var index: usize = 0;
    while (index < title.len and chars < max_label_chars) {
        const sequence = nextSequence(title, index) orelse {
            index += 1;
            continue;
        };
        index += sequence.len;
        const kept: []const u8 = switch (classify(sequence)) {
            .text => sequence,
            .space => " ",
            .dropped => continue,
        };
        @memcpy(out[written .. written + kept.len], kept);
        written += kept.len;
        chars += 1;
    }
    const label = std.mem.trim(u8, out[0..written], " ");
    return if (label.len == 0) null else label;
}

const Kind = enum { text, space, dropped };

/// The whole UTF-8 sequence that starts at `index`, or null for a byte that
/// does not start one.
fn nextSequence(title: []const u8, index: usize) ?[]const u8 {
    const len = std.unicode.utf8ByteSequenceLength(title[index]) catch return null;
    if (len > title.len - index) return null;
    const sequence = title[index .. index + len];
    _ = display_width.decodeUtf8Sequence(sequence) catch return null;
    return sequence;
}

/// Line breaks and tabs become spaces, so words stay apart. Every other C0
/// control, DEL, and C1 control is dropped: Rex refuses a label with one.
fn classify(sequence: []const u8) Kind {
    const codepoint = display_width.decodeUtf8Sequence(sequence) catch return .dropped;
    if (codepoint == '\n' or codepoint == '\r' or codepoint == '\t') return .space;
    if (codepoint < 0x20 or (codepoint >= 0x7f and codepoint <= 0x9f)) return .dropped;
    return .text;
}

/// Whether fx renames a session that has `current` to `wanted`. fx renames
/// only a session that still has Rex's made-up label, or the label fx itself
/// last set (`last_applied`), so a name that a person gave stays.
pub fn decide(current: []const u8, wanted: []const u8, last_applied: ?[]const u8) Decision {
    if (std.mem.eql(u8, current, wanted)) return .already_named;
    if (isRexMadeUpLabel(current)) return .rename;
    if (last_applied) |label| {
        if (std.mem.eql(u8, current, label)) return .rename;
    }
    return .named_by_someone_else;
}
