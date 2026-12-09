//! Decodes a mod's `mod.json` from bytes. This module does no I/O: the caller
//! reads the file. Every slice and the providers tree live in the arena the
//! caller passes in.

const std = @import("std");

pub const max_bytes: usize = 64 * 1024;
pub const max_mods: usize = 32;
pub const max_name_bytes: usize = 64;
pub const max_version_bytes: usize = 64;
pub const max_description_bytes: usize = 512;

const known_fields = [_][]const u8{ "name", "version", "description", "providers", "mcp" };

pub const Manifest = struct {
    name: []const u8,
    version: []const u8,
    /// Empty when the file has no description.
    description: []const u8,
    /// The `providers` object, or null when the file has none. Its connections
    /// are decoded later by the configured provider registry.
    providers: ?std.json.Value,
    /// The `mcp` object, or null when the file has none. Its servers are
    /// decoded later by the mod MCP parser.
    mcp: ?std.json.Value,
};

pub const DecodeError = error{
    TooLarge,
    NotJson,
    NotObject,
    UnknownField,
    MissingName,
    BadName,
    MissingVersion,
    BadVersion,
    BadDescription,
    BadProviders,
    BadMcp,
} || std.mem.Allocator.Error;

/// Decodes one `mod.json`. Every slice and the providers tree live in `arena`.
pub fn decode(arena: std.mem.Allocator, bytes: []const u8) DecodeError!Manifest {
    if (bytes.len > max_bytes) return error.TooLarge;
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{
        .duplicate_field_behavior = .@"error",
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotJson,
    };
    if (root != .object) return error.NotObject;
    const fields = root.object;
    try rejectUnknownFields(fields);
    return .{
        .name = try requiredName(fields),
        .version = try requiredVersion(fields),
        .description = try optionalDescription(fields),
        .providers = try optionalProviders(fields),
        .mcp = try optionalMcp(fields),
    };
}

/// The rule for a mod's name, its link name and its store folder prefix: 1 to
/// `max_name_bytes` bytes of `a-z`, `0-9` and `-`, not starting with `-`. The
/// name never holds a `.`, so it can never end in `.off`, the suffix a
/// disabled mod's folder uses.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_bytes) return false;
    if (name[0] == '-') return false;
    for (name) |byte| {
        if (!isNameByte(byte)) return false;
    }
    return true;
}

/// One plain sentence for the person, for each refusal.
pub fn message(err: DecodeError) []const u8 {
    return switch (err) {
        error.TooLarge => std.fmt.comptimePrint("mod.json is larger than {d} KiB.", .{max_bytes / 1024}),
        error.NotJson => "mod.json is not valid JSON.",
        error.NotObject => "mod.json must hold one JSON object.",
        error.UnknownField => "mod.json has a field tx does not know.",
        error.MissingName => "mod.json needs a name.",
        error.BadName => std.fmt.comptimePrint(
            "The mod name uses lowercase letters, digits and hyphens only, does not start with a hyphen, and is at most {d} characters.",
            .{max_name_bytes},
        ),
        error.MissingVersion => "mod.json needs a version.",
        error.BadVersion => std.fmt.comptimePrint(
            "The mod version uses letters, digits, dots, plus signs and hyphens only, and is at most {d} characters.",
            .{max_version_bytes},
        ),
        error.BadDescription => std.fmt.comptimePrint(
            "The mod description must be plain text of at most {d} bytes, with no control or bidirectional formatting characters.",
            .{max_description_bytes},
        ),
        error.BadProviders => std.fmt.comptimePrint("The mod providers must be an object with at most {d} entries.", .{max_mods}),
        error.BadMcp => std.fmt.comptimePrint("The mod mcp servers must be an object with at most {d} entries.", .{max_mods}),
        error.OutOfMemory => "tx ran out of memory while it read mod.json.",
    };
}

fn isNameByte(byte: u8) bool {
    return std.ascii.isDigit(byte) or (byte >= 'a' and byte <= 'z') or byte == '-';
}

fn validVersion(version: []const u8) bool {
    if (version.len == 0 or version.len > max_version_bytes) return false;
    for (version) |byte| {
        if (!isVersionByte(byte)) return false;
    }
    return true;
}

fn isVersionByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '.' or byte == '+' or byte == '-';
}

/// Plain text: valid UTF-8 with no C0 or DEL control, no C1 control, and no
/// bidirectional formatting character. The text is refused, not escaped.
fn validDescription(text: []const u8) bool {
    if (text.len > max_description_bytes) return false;
    if (!std.unicode.utf8ValidateSlice(text)) return false;
    var codepoints = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (codepoints.nextCodepoint()) |codepoint| {
        if (isRefusedCodepoint(codepoint)) return false;
    }
    return true;
}

fn isRefusedCodepoint(codepoint: u21) bool {
    return codepoint < 0x20 or
        codepoint == 0x7f or
        (codepoint >= 0x80 and codepoint <= 0x9f) or
        (codepoint >= 0x202a and codepoint <= 0x202e) or
        (codepoint >= 0x2066 and codepoint <= 0x2069);
}

fn rejectUnknownFields(fields: std.json.ObjectMap) DecodeError!void {
    var entries = fields.iterator();
    while (entries.next()) |entry| {
        if (!isKnownField(entry.key_ptr.*)) return error.UnknownField;
    }
}

fn isKnownField(key: []const u8) bool {
    for (known_fields) |known| {
        if (std.mem.eql(u8, key, known)) return true;
    }
    return false;
}

fn requiredName(fields: std.json.ObjectMap) DecodeError![]const u8 {
    const name = stringField(fields, "name") orelse return error.MissingName;
    if (!validName(name)) return error.BadName;
    return name;
}

fn requiredVersion(fields: std.json.ObjectMap) DecodeError![]const u8 {
    const version = stringField(fields, "version") orelse return error.MissingVersion;
    if (!validVersion(version)) return error.BadVersion;
    return version;
}

fn optionalDescription(fields: std.json.ObjectMap) DecodeError![]const u8 {
    const value = fields.get("description") orelse return "";
    if (value != .string or !validDescription(value.string)) return error.BadDescription;
    return value.string;
}

fn optionalProviders(fields: std.json.ObjectMap) DecodeError!?std.json.Value {
    const value = fields.get("providers") orelse return null;
    if (value != .object or value.object.count() > max_mods) return error.BadProviders;
    return value;
}

fn optionalMcp(fields: std.json.ObjectMap) DecodeError!?std.json.Value {
    const value = fields.get("mcp") orelse return null;
    if (value != .object or value.object.count() > max_mods) return error.BadMcp;
    return value;
}

fn stringField(fields: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = fields.get(key) orelse return null;
    return if (value == .string) value.string else null;
}
