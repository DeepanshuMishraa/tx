//! RFC 6455 client framing for T3's JSON RPC stream.
const std = @import("std");

const max_message_bytes = 128 * 1024 * 1024;
const websocket_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

pub fn acceptKey(key: []const u8, out: *[28]u8) []const u8 {
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(key);
    sha.update(websocket_guid);
    return std.base64.standard.Encoder.encode(out, &sha.finalResult());
}

pub const Socket = struct {
    io: std.Io,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,

    pub fn sendText(self: Socket, text: []const u8) !void {
        try self.sendFrame(1, text);
    }

    fn sendFrame(self: Socket, opcode: u8, payload: []const u8) !void {
        if (payload.len > max_message_bytes) return error.WebSocketMessageTooLarge;
        var mask: [4]u8 = undefined;
        try self.io.randomSecure(&mask);
        try self.writer.writeByte(0x80 | opcode);
        if (payload.len <= 125) {
            try self.writer.writeByte(0x80 | @as(u8, @intCast(payload.len)));
        } else if (payload.len <= std.math.maxInt(u16)) {
            try self.writer.writeByte(0xfe);
            try self.writer.writeInt(u16, @intCast(payload.len), .big);
        } else {
            try self.writer.writeByte(0xff);
            try self.writer.writeInt(u64, payload.len, .big);
        }
        try self.writer.writeAll(&mask);

        var buffer: [4096]u8 = undefined;
        var offset: usize = 0;
        while (offset < payload.len) {
            const size = @min(buffer.len, payload.len - offset);
            for (buffer[0..size], payload[offset..][0..size], 0..) |*dst, byte, index| {
                dst.* = byte ^ mask[(offset + index) % mask.len];
            }
            try self.writer.writeAll(buffer[0..size]);
            offset += size;
        }
        try self.writer.flush();
    }

    /// The caller owns the returned UTF-8 message.
    pub fn receiveText(self: Socket, alloc: std.mem.Allocator) ![]u8 {
        var message: std.ArrayList(u8) = .empty;
        defer message.deinit(alloc);
        var started = false;
        while (true) {
            const first = try self.reader.takeByte();
            const second = try self.reader.takeByte();
            const final = first & 0x80 != 0;
            const opcode = first & 0x0f;
            if (first & 0x70 != 0 or second & 0x80 != 0) return error.InvalidWebSocketFrame;

            const short_size = second & 0x7f;
            const size: u64 = switch (short_size) {
                126 => try readInt(self.reader, u16),
                127 => try readInt(self.reader, u64),
                else => short_size,
            };
            if (size > max_message_bytes - message.items.len) return error.WebSocketMessageTooLarge;
            if (opcode >= 8) {
                if (!final or short_size > 125) return error.InvalidWebSocketFrame;
                var control: [125]u8 = undefined;
                const payload = control[0..short_size];
                try self.reader.readSliceAll(payload);
                switch (opcode) {
                    8 => {
                        if (payload.len == 1) return error.InvalidWebSocketFrame;
                        try self.sendFrame(8, payload);
                        return error.WebSocketClosed;
                    },
                    9 => try self.sendFrame(10, payload),
                    10 => {},
                    else => return error.InvalidWebSocketFrame,
                }
                continue;
            }
            if (opcode != @as(u8, if (started) 0 else 1)) return error.InvalidWebSocketFrame;
            started = true;
            const piece = try message.addManyAsSlice(alloc, @intCast(size));
            try self.reader.readSliceAll(piece);
            if (final) {
                if (!std.unicode.utf8ValidateSlice(message.items)) return error.InvalidWebSocketText;
                return message.toOwnedSlice(alloc);
            }
        }
    }
};

fn readInt(reader: *std.Io.Reader, comptime T: type) !T {
    var bytes: [@sizeOf(T)]u8 = undefined;
    try reader.readSliceAll(&bytes);
    return std.mem.readInt(T, &bytes, .big);
}

test "validates the WebSocket server proof" {
    var proof: [28]u8 = undefined;
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", acceptKey("dGhlIHNhbXBsZSBub25jZQ==", &proof));
}

test "joins text fragments and answers an interleaved ping" {
    var reader: std.Io.Reader = .fixed("\x01\x02he\x89\x01?\x80\x03llo");
    var buffer: [16]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    const socket: Socket = .{ .io = std.testing.io, .reader = &reader, .writer = &writer };
    const message = try socket.receiveText(std.testing.allocator);
    defer std.testing.allocator.free(message);
    try std.testing.expectEqualStrings("hello", message);
    try std.testing.expectEqual(@as(u8, 0x8a), buffer[0]);
    try std.testing.expectEqual(@as(u8, 0x81), buffer[1]);
    try std.testing.expectEqual(@as(u8, '?'), buffer[6] ^ buffer[2]);
}

test "refuses oversized lengths before allocation" {
    var reader: std.Io.Reader = .fixed("\x81\x7f\xff\xff\xff\xff\xff\xff\xff\xff");
    const socket: Socket = .{ .io = std.testing.io, .reader = &reader, .writer = undefined };
    try std.testing.expectError(error.WebSocketMessageTooLarge, socket.receiveText(std.testing.allocator));
}

test "T3 WebSocket framing handles fuzzed server bytes" {
    try std.testing.fuzz({}, fuzzFrame, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "\x81\x02ok",
        "\x01\x01o\x80\x01k",
        "\x89\x01!",
        "\x81\x7f\xff\xff\xff\xff\xff\xff\xff\xff",
    }) ++ @import("fuzz_corpus").t3_websocket.*) });
}

fn fuzzFrame(_: void, smith: *std.testing.Smith) !void {
    var source: [4096]u8 = undefined;
    const input = source[0..smith.slice(&source)];
    var memory: [8192]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&memory);
    var reader: std.Io.Reader = .fixed(input);
    var reply: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&reply);
    const socket: Socket = .{ .io = std.testing.io, .reader = &reader, .writer = &writer };
    const text = socket.receiveText(fixed.allocator()) catch return;
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
}
