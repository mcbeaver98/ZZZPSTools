//! Protobuf fields, read one by one and written the way the server writes them.

const std = @import("std");

/// Reads protobuf fields one by one.
pub const Reader = struct {
    bytes: []const u8,
    at: usize = 0,

    pub const Item = struct {
        number: u32,
        value: union(enum) { varint: u64, bytes: []const u8, other },
    };

    pub fn next(self: *Reader) error{Malformed}!?Item {
        if (self.at == self.bytes.len) return null;
        const key = try self.varint();
        const number = std.math.cast(u32, key >> 3) orelse return error.Malformed;
        switch (key & 7) {
            0 => return .{ .number = number, .value = .{ .varint = try self.varint() } },
            1 => try self.skip(8),
            2 => {
                const length = std.math.cast(usize, try self.varint()) orelse return error.Malformed;
                const start = self.at;
                try self.skip(length);
                return .{ .number = number, .value = .{ .bytes = self.bytes[start..self.at] } };
            },
            5 => try self.skip(4),
            else => return error.Malformed,
        }
        return .{ .number = number, .value = .other };
    }

    pub fn varint(self: *Reader) error{Malformed}!u64 {
        var result: u64 = 0;
        var shift: u32 = 0;
        while (shift < 64) : (shift += 7) {
            if (self.at == self.bytes.len) return error.Malformed;
            const byte = self.bytes[self.at];
            self.at += 1;
            result |= @as(u64, byte & 0x7f) << @intCast(shift);
            if (byte & 0x80 == 0) return result;
        }
        return error.Malformed;
    }

    fn skip(self: *Reader, count: usize) error{Malformed}!void {
        if (count > self.bytes.len - self.at) return error.Malformed;
        self.at += count;
    }
};

pub fn appendVarint(list: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u64) !void {
    var rest = value;
    while (rest >= 0x80) : (rest >>= 7) try list.append(allocator, @as(u8, @truncate(rest)) | 0x80);
    try list.append(allocator, @truncate(rest));
}

/// A number field: its tag (wire type 0), then the value.
pub fn appendNumber(list: *std.ArrayList(u8), allocator: std.mem.Allocator, number: u32, value: u64) !void {
    try appendVarint(list, allocator, @as(u64, number) << 3);
    try appendVarint(list, allocator, value);
}

/// A message field: its tag (wire type 2), the length, then the bytes.
pub fn appendMessage(list: *std.ArrayList(u8), allocator: std.mem.Allocator, number: u32, message: []const u8) !void {
    try appendVarint(list, allocator, @as(u64, number) << 3 | 2);
    try appendVarint(list, allocator, message.len);
    try list.appendSlice(allocator, message);
}

test "fields are read in order, whatever their wire type" {
    var reader: Reader = .{ .bytes = &.{ 0x08, 0x96, 0x01, 0x12, 0x02, 0xAA, 0xBB, 0x1D, 1, 2, 3, 4, 0x21, 1, 2, 3, 4, 5, 6, 7, 8 } };
    const first = (try reader.next()).?;
    try std.testing.expectEqual(@as(u32, 1), first.number);
    try std.testing.expectEqual(@as(u64, 150), first.value.varint);
    const second = (try reader.next()).?;
    try std.testing.expectEqual(@as(u32, 2), second.number);
    try std.testing.expectEqualSlices(u8, &.{ 0xAA, 0xBB }, second.value.bytes);
    try std.testing.expect((try reader.next()).?.value == .other); // field 3, fixed32
    try std.testing.expect((try reader.next()).?.value == .other); // field 4, fixed64
    try std.testing.expect((try reader.next()) == null);
}

test "a cut-off or impossible field is malformed" {
    const too_long: [11]u8 = @splat(0x80);
    for ([_][]const u8{ &.{0x08}, &.{ 0x12, 0x05, 0x01 }, &.{0x0B}, &.{0x0C}, &too_long, &.{ 0x09, 1, 2 } }) |bytes| {
        var reader: Reader = .{ .bytes = bytes };
        try std.testing.expectError(error.Malformed, reader.next());
    }
}

test "numbers and messages are written as the server writes them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var list: std.ArrayList(u8) = .empty;
    try appendVarint(&list, a, 300);
    try appendNumber(&list, a, 16, 0);
    try appendNumber(&list, a, 15, 255);
    try appendMessage(&list, a, 1, "ab");
    try std.testing.expectEqualSlices(u8, &.{ 0xAC, 0x02, 0x80, 0x01, 0x00, 0x78, 0xFF, 0x01, 0x0A, 0x02, 'a', 'b' }, list.items);
}
