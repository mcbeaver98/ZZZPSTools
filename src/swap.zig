//! Putting a file written whole in the place of the one before it (`createFileAtomic`), waiting a
//! moment for another program that has the old one open: a sync client, antivirus software, a backup.

const std = @import("std");

/// How long it waits before each new try, in milliseconds: about a second and a half in all.
const waits_ms = [_]i64{ 50, 100, 200, 400, 800 };

/// `atomic.replace`, tried again while another program has the old file open and lets nobody
/// replace it. Zig's own replace waits when the new file is held, or when Windows says access is
/// denied, but not then: Windows' answer there is `error.Unexpected`. When the other program
/// doesn't let go, it's `error.LockViolation`, which has words of its own (words.zig).
pub fn replace(io: std.Io, atomic: *std.Io.File.Atomic) !void {
    return replaceAfter(io, atomic, &waits_ms);
}

fn replaceAfter(io: std.Io, atomic: *std.Io.File.Atomic, waits: []const i64) !void {
    var tries: usize = 0;
    while (true) : (tries += 1) {
        atomic.replace(io) catch |err| switch (err) {
            error.Unexpected => {
                if (tries == waits.len) return error.LockViolation;
                try io.sleep(.fromMilliseconds(waits[tries]), .awake);
                continue;
            },
            else => |e| return e,
        };
        return;
    }
}

test "a file another program keeps open stays as it was, and the reason has words" {
    const testing = @import("testing.zig");
    const words = @import("words.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "kept.zon", .data = "old" });
    const held = try testing.holdLikeGame(a, try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, "kept.zon" }));
    {
        defer testing.release(held);
        var atomic = try tmp.dir.createFileAtomic(io, "kept.zon", .{ .replace = true });
        defer atomic.deinit(io);
        try atomic.file.writeStreamingAll(io, "new");
        try std.testing.expectError(error.LockViolation, replaceAfter(io, &atomic, &.{1}));
    }
    try std.testing.expect(std.mem.startsWith(u8, words.text(error.LockViolation).?, "Another program has the file open."));
    try std.testing.expectEqualStrings("old", try tmp.dir.readFileAlloc(io, "kept.zon", a, .limited(64)));
    // The new one isn't left behind.
    var it = tmp.dir.iterate();
    var files: usize = 0;
    while (try it.next(io)) |_| files += 1;
    try std.testing.expectEqual(@as(usize, 1), files);
}
