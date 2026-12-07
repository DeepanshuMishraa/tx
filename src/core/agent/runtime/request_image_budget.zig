//! Keeps the images re-sent with every request under the provider's request
//! size limit. Each request carries every earlier image, so its body grows
//! with every screenshot while its token estimate barely moves. The oldest
//! images leave the request first, each with a note for loading it again.
//! History is never changed.
const std = @import("std");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const types = @import("../../shared/types.zig");
const image_attachments = @import("../../images/image_attachments.zig");
const utf8PrefixLength = @import("../../config/context_limits.zig").utf8PrefixLength;

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;

/// Claude routes reject request bodies over 32 MiB, the strictest limit
/// measured through AI Gateway. Gemini and OpenAI routes accept larger ones.
pub const default_max_request_bytes: usize = 30 * 1024 * 1024;
/// Anthropic accepts at most 100 images in one request.
pub const default_max_request_images: usize = 100;
/// Planning allowance for the note that replaces each withheld image.
const notice_reserve_bytes: usize = 320;

pub const Limits = struct {
    max_request_bytes: usize = default_max_request_bytes,
    max_images: usize = default_max_request_images,
};

/// The size a request must fit: the limit learned from the provider, else
/// the default, and never more than the transport can carry.
pub fn maxRequestBytes(learned: ?usize, transport: ?usize) usize {
    const limit = learned orelse default_max_request_bytes;
    return if (transport) |cap| @min(limit, cap) else limit;
}

/// Returns how many of the oldest images must leave a request of
/// `request_bytes` for it to fit `limits`. `image_bytes` holds each image's
/// serialized size, oldest first. Returns `image_bytes.len` when the request
/// does not fit even without images.
pub fn oldestImagesToWithhold(image_bytes: []const usize, request_bytes: usize, limits: Limits) usize {
    var withheld: usize = 0;
    var bytes = request_bytes;
    while (withheld < image_bytes.len) : (withheld += 1) {
        if (image_bytes.len - withheld <= limits.max_images and bytes <= limits.max_request_bytes) break;
        bytes = (bytes -| image_bytes[withheld]) +| notice_reserve_bytes;
    }
    return withheld;
}

pub const Projection = struct {
    messages: []const ChatMessage,
    withheld: usize = 0,
};

/// Leaves the oldest images out of a request whose serialized size is
/// `request_bytes` until it fits `limits`. Returned messages are `messages`
/// itself when nothing is withheld, otherwise a copy allocated in `arena`.
/// `tool_text_limit` bounds tool result content after the note is added.
pub fn withholdOldestImages(
    arena: Allocator,
    messages: []const ChatMessage,
    request_bytes: usize,
    limits: Limits,
    tool_text_limit: usize,
) Allocator.Error!Projection {
    const sizes = try imageSizes(arena, messages);
    return withhold(arena, messages, oldestImagesToWithhold(sizes, request_bytes, limits), tool_text_limit);
}

/// The number of oldest images to leave out when the fewest that fit is
/// `minimal`, rounded up to the end of a block. Leaving out one more image
/// for each new one would change the cached prompt at its oldest image on
/// every request. Blocks count from the oldest image: each holds a quarter of
/// `limits.max_images` images, or ends sooner at the image that brings it to
/// a quarter of `limits.max_request_bytes`. A new image never moves an
/// earlier block, so as a session grows the cut moves only forward, about
/// once per block. The newest block is never left out to round, and a
/// request that needs nothing left out leaves nothing out. `sizes` holds
/// every image's serialized size, oldest first.
pub fn blockCut(sizes: []const usize, minimal: usize, limits: Limits) usize {
    if (minimal == 0 or minimal >= sizes.len) return minimal;
    const block_images = @max(1, limits.max_images / 4);
    const block_bytes = @max(1, limits.max_request_bytes / 4);
    var count: usize = 0;
    var bytes: usize = 0;
    for (sizes, 0..) |size, index| {
        count += 1;
        bytes +|= size;
        if (count < block_images and bytes < block_bytes) continue;
        const end = index + 1;
        if (end >= sizes.len) return minimal;
        if (end >= minimal) return end;
        count = 0;
        bytes = 0;
    }
    return minimal;
}

/// A size no request is fit below: the default, or a larger limit learned
/// from a provider's rejection. A transport may lower either, never raise it.
pub fn largestRequestBytes(learned: ?usize) usize {
    return @max(default_max_request_bytes, learned orelse 0);
}

/// Leaves out the oldest images a request of at most `max_request_bytes`
/// can't carry by their serialized size alone, before the request is built.
/// A request re-sends every image the session keeps, so building it whole
/// would hold all of them, encoded, at once. A body is never smaller than
/// its images, so this withholds no image `withholdOldestImages` would keep
/// for a limit of at most `max_request_bytes`.
pub fn withholdImagesPastLimit(
    arena: Allocator,
    messages: []const ChatMessage,
    max_request_bytes: usize,
    tool_text_limit: usize,
) Allocator.Error!Projection {
    const sizes = try imageSizes(arena, messages);
    var images_bytes: usize = 0;
    for (sizes) |size| images_bytes +|= size;
    const withheld = oldestImagesToWithhold(sizes, images_bytes, .{ .max_request_bytes = max_request_bytes });
    return withhold(arena, messages, withheld, tool_text_limit);
}

/// Each image's serialized size, oldest first, allocated in `arena`.
pub fn imageSizes(arena: Allocator, messages: []const ChatMessage) Allocator.Error![]const usize {
    var sizes: std.ArrayList(usize) = .empty;
    for (messages) |message| {
        for (message.images) |image| {
            // An unreadable attachment cannot be serialized either; it
            // still counts toward the image limit.
            try sizes.append(arena, image_attachments.attachmentEncodedBytes(image) orelse 0);
        }
        if (message.tool_result_memory) |memory| {
            for (memory.tool_images) |image| try sizes.append(arena, image.data.len);
        }
    }
    return sizes.items;
}

/// `messages` with its `withheld` oldest images replaced by notes.
pub fn withhold(arena: Allocator, messages: []const ChatMessage, withheld: usize, tool_text_limit: usize) Allocator.Error!Projection {
    if (withheld == 0) return .{ .messages = messages };

    const projected = try arena.dupe(ChatMessage, messages);
    var remaining = withheld;
    for (projected) |*message| {
        if (remaining == 0) break;
        if (message.images.len > 0) {
            const count = @min(remaining, message.images.len);
            var notice: std.Io.Writer.Allocating = .init(arena);
            for (message.images[0..count]) |image| writeAttachmentNotice(&notice.writer, image) catch return error.OutOfMemory;
            message.images = message.images[count..];
            message.content = try std.mem.concat(arena, u8, &.{ notice.written(), message.content orelse "" });
            remaining -= count;
        }
        if (remaining == 0) break;
        if (message.tool_result_memory) |*memory| {
            if (memory.tool_images.len == 0) continue;
            const count = @min(remaining, memory.tool_images.len);
            const notice = try toolImagesNotice(arena, count, memory.tool_image_handle);
            memory.tool_images = memory.tool_images[count..];
            message.content = try prependNotice(arena, notice, message.content orelse "", tool_text_limit);
            remaining -= count;
        }
    }
    return .{ .messages = projected, .withheld = withheld };
}

fn writeAttachmentNotice(writer: *std.Io.Writer, image: types.ImageAttachment) std.Io.Writer.Error!void {
    try fmt_rt.print(writer, "[Image #{d} not sent to keep the request under the provider's size limit.", .{image.id});
    if (image_attachments.savedImagePath(image)) |path| try fmt_rt.print(writer, " The original is saved at {s}; read_file it to see it again.", .{path});
    try writer.writeAll("]\n");
}

fn toolImagesNotice(arena: Allocator, count: usize, handle: ?[]const u8) Allocator.Error![]u8 {
    const subject = if (count == 1) "1 image" else try fmt_rt.allocPrint(arena, "{d} images", .{count});
    if (handle) |value| {
        const object = if (count == 1) "it" else "them";
        return fmt_rt.allocPrint(arena, "[{s} from this result not sent to keep the request under the provider's size limit. Use read_tool_result with handle {s} to load {s} again.]\n", .{ subject, value, object });
    }
    return fmt_rt.allocPrint(arena, "[{s} from this result not sent to keep the request under the provider's size limit.]\n", .{subject});
}

fn prependNotice(arena: Allocator, notice: []const u8, content: []const u8, limit: usize) Allocator.Error![]u8 {
    const notice_keep = utf8PrefixLength(notice, limit);
    const keep = utf8PrefixLength(content, limit -| notice.len);
    return std.mem.concat(arena, u8, &.{ notice[0..notice_keep], content[0..keep] });
}
