//! The AI Gateway provider routing list (`provider_order`): which provider
//! slugs it takes, and the one parser of its comma-separated text, which
//! `--provider-order` and `FX_PROVIDER_ORDER` use. Settings files hold the
//! same list as a JSON array, which `checkJson` checks.

const std = @import("std");

pub const max_entries: usize = 8;
pub const max_slug_bytes: usize = 64;

/// What a list takes, in the words every refusal of one uses.
pub const slugs_rule = std.fmt.comptimePrint("provider slugs (letters, digits, '-'), at most {d}, with no repeats", .{max_entries});
/// What the text form takes.
pub const text_rule = "comma-separated " ++ slugs_rule;

const whitespace = " \t\r\n";

/// A slug is the gateway's provider identifier, such as `anthropic`,
/// `bedrock`, or `vertexAnthropic`; case matters.
pub fn validSlug(slug: []const u8) bool {
    if (slug.len == 0 or slug.len > max_slug_bytes) return false;
    if (!std.ascii.isAlphanumeric(slug[0])) return false;
    for (slug) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-') return false;
    }
    return true;
}

/// Whether fx can send `slugs` as a routing list: each a valid slug, at most
/// `max_entries`, and none twice. An empty list clears an inherited one.
pub fn check(slugs: []const []const u8) bool {
    if (slugs.len > max_entries) return false;
    for (slugs, 0..) |slug, index| {
        if (!validSlug(slug)) return false;
        for (slugs[0..index]) |previous| {
            if (std.mem.eql(u8, previous, slug)) return false;
        }
    }
    return true;
}

/// Whether a settings file's `provider_order` value is a JSON array of
/// strings that `check` takes.
pub fn checkJson(value: std.json.Value) bool {
    if (value != .array or value.array.items.len > max_entries) return false;
    var slugs: [max_entries][]const u8 = undefined;
    for (value.array.items, 0..) |item, index| {
        if (item != .string) return false;
        slugs[index] = item.string;
    }
    return check(slugs[0..value.array.items.len]);
}

pub const Parsed = union(enum) {
    /// The text is blank, so it names no list.
    unset,
    /// Owned by the caller; free it with `free`.
    list: [][]const u8,
    /// Text fx cannot use, such as a bad slug or commas with no slug.
    invalid,
};

/// Parses "azure, anthropic" into its slugs, trimmed. Empty pieces between
/// commas are skipped, but text with no slug at all, such as ",", is invalid:
/// under `provider_strict` it would send requests with no restriction.
/// Checks every slug before it copies one.
pub fn parse(alloc: std.mem.Allocator, raw: []const u8) error{OutOfMemory}!Parsed {
    if (std.mem.trim(u8, raw, whitespace).len == 0) return .unset;
    var slugs: [max_entries][]const u8 = undefined;
    var count: usize = 0;
    var pieces = std.mem.tokenizeScalar(u8, raw, ',');
    while (pieces.next()) |piece| {
        const slug = std.mem.trim(u8, piece, whitespace);
        if (slug.len == 0) continue;
        if (count == max_entries) return .invalid;
        slugs[count] = slug;
        count += 1;
    }
    if (count == 0 or !check(slugs[0..count])) return .invalid;

    const list = try alloc.alloc([]const u8, count);
    var filled: usize = 0;
    errdefer {
        for (list[0..filled]) |slug| alloc.free(slug);
        alloc.free(list);
    }
    for (slugs[0..count]) |slug| {
        list[filled] = try alloc.dupe(u8, slug);
        filled += 1;
    }
    return .{ .list = list };
}

pub fn free(alloc: std.mem.Allocator, list: []const []const u8) void {
    for (list) |slug| alloc.free(slug);
    alloc.free(list);
}
