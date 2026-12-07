//! ASCII case-insensitive search. It imports only `std`, so modules that
//! must stay free of fx's I/O, such as the fuzzy matcher, can share it with
//! `text_utils.zig`.

const std = @import("std");

/// Whether `haystack` contains `needle`, ignoring ASCII case. Linear on
/// purpose: `std.ascii.findIgnoreCase` fills a 2 KiB skip table on every
/// call, which costs more than the short fields menus search take to scan.
pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;

    const first = std.ascii.toLower(needle[0]);
    const rest = needle[1..];
    for (0..haystack.len - needle.len + 1) |start| {
        if (std.ascii.toLower(haystack[start]) != first) continue;
        if (std.ascii.eqlIgnoreCase(haystack[start + 1 ..][0..rest.len], rest)) return true;
    }
    return false;
}

/// Whether `word` is in `text`, any case, with no letter or digit right
/// before or after it: `pro` in `gpt-5.5-pro`, not in `prover`. Linear, as
/// `containsIgnoreCase` is: the catalog sort calls it for every comparison.
pub fn hasWordIgnoreCase(text: []const u8, word: []const u8) bool {
    std.debug.assert(word.len > 0);
    if (word.len > text.len) return false;
    const first = std.ascii.toLower(word[0]);
    const rest = word[1..];
    for (0..text.len - word.len + 1) |at| {
        if (std.ascii.toLower(text[at]) != first) continue;
        if (!std.ascii.eqlIgnoreCase(text[at + 1 ..][0..rest.len], rest)) continue;
        const end = at + word.len;
        const starts_word = at == 0 or !std.ascii.isAlphanumeric(text[at - 1]);
        const ends_word = end == text.len or !std.ascii.isAlphanumeric(text[end]);
        if (starts_word and ends_word) return true;
    }
    return false;
}

/// Whether `text` holds `family`, ignoring case, followed by a version whose
/// major number is `min_major` or more, such as `openai/gpt-6.1-sol` for
/// `gpt-` at 5. A model check written this way keeps matching each new major
/// release. `family` must not be empty.
pub fn hasMajorVersionAtLeast(text: []const u8, family: []const u8, min_major: u32) bool {
    std.debug.assert(family.len > 0);
    if (family.len > text.len) return false;
    // Linear, as `containsIgnoreCase` is: the catalog sort calls it for
    // every comparison.
    const first = std.ascii.toLower(family[0]);
    const rest = family[1..];
    for (0..text.len - family.len + 1) |at| {
        if (std.ascii.toLower(text[at]) != first) continue;
        if (!std.ascii.eqlIgnoreCase(text[at + 1 ..][0..rest.len], rest)) continue;
        const start = at + family.len;
        var end = start;
        while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
        const major = std.fmt.parseUnsigned(u32, text[start..end], 10) catch continue;
        if (major >= min_major) return true;
    }
    return false;
}
