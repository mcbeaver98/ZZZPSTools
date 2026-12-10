//! Git sources: checking a fetched pack out into its folder, on top of Zig's own git code
//! (`zig_git.zig`). The fetch itself is `net.Http`'s, which saves the pack here first.

const std = @import("std");
const zig_git = @import("zig_git.zig");

/// Where a fetched pack is saved: `<dest>\.git\pkg.pack`, removed once it's checked out.
pub const pack_folder = ".git";
pub const pack_name = "pkg.pack";

/// Checks `commit` (40 hex characters) out of the pack saved at `<dest>\.git\pkg.pack` into
/// `dest`, then deletes `<dest>\.git`, as Zig's own fetch does. A file or link that couldn't be
/// made is `error.SourceFileNotWritten`, with the first one's path (relative to `dest`) in
/// `unwritten`.
pub fn checkout(allocator: std.mem.Allocator, io: std.Io, dest: []const u8, commit: []const u8, unwritten: ?*[]const u8) !void {
    const oid = try zig_git.Oid.parse(.sha1, commit);
    var worktree = try std.Io.Dir.cwd().openDir(io, dest, .{});
    defer worktree.close(io);
    {
        var pack_dir = try worktree.openDir(io, pack_folder, .{});
        defer pack_dir.close(io);
        var pack_file = try pack_dir.openFile(io, pack_name, .{});
        defer pack_file.close(io);
        var pack_buffer: [4096]u8 = undefined;
        var pack_reader = pack_file.reader(io, &pack_buffer);
        var index_file = try pack_dir.createFile(io, "pkg.idx", .{ .read = true });
        defer index_file.close(io);
        var index_buffer: [2000]u8 = undefined;
        var index_writer = index_file.writer(io, &index_buffer);
        zig_git.indexPack(allocator, .sha1, &pack_reader, &index_writer) catch |err|
            return reason(err, pack_reader.err, index_writer.err);

        var index_reader = index_file.reader(io, &index_buffer);
        var repository: zig_git.Repository = undefined;
        repository.init(allocator, .sha1, &pack_reader, &index_reader) catch |err|
            return reason(err, pack_reader.err orelse index_reader.err, null);
        defer repository.deinit();
        var diagnostics: zig_git.Diagnostics = .{ .allocator = allocator };
        repository.checkout(io, worktree, oid, &diagnostics) catch |err|
            return reason(err, pack_reader.err orelse index_reader.err, null);
        if (diagnostics.errors.items.len != 0) {
            if (unwritten) |slot| slot.* = switch (diagnostics.errors.items[0]) {
                inline else => |problem| problem.file_name,
            };
            return error.SourceFileNotWritten;
        }
    }
    try worktree.deleteTree(io, pack_folder);
}

/// Zig's git code reports a failed read or write as `ReadFailed` or `WriteFailed`. The real
/// reason is the file's own error when it has one; a read with none is data that didn't
/// decompress, so the pack is damaged.
fn reason(err: anyerror, read: ?anyerror, written: ?anyerror) anyerror {
    return switch (err) {
        error.ReadFailed => read orelse error.PackDamaged,
        error.WriteFailed => written orelse err,
        else => err,
    };
}

/// Whether `err` from `checkout` means the pack itself is damaged, so a new download may help.
pub fn damaged(err: anyerror) bool {
    return switch (err) {
        error.PackDamaged, error.IncompletePack, error.InvalidDeltaInstruction, error.InvalidFormat, error.InvalidHeader, error.InvalidObject, error.InvalidTree, error.InvalidCommit, error.NotACommit, error.NotATree, error.ObjectNotFound, error.ObjectTooLarge, error.InvalidFile, error.InvalidOid => true,
        else => false,
    };
}

/// Writes the pretend pack into `<dest>\.git\pkg.pack`.
fn savePack(allocator: std.mem.Allocator, io: std.Io, dest: []const u8, bytes: []const u8) !void {
    const folder = try std.fs.path.join(allocator, &.{ dest, pack_folder });
    var dir = try std.Io.Dir.cwd().createDirPathOpen(io, folder, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = pack_name, .data = bytes });
}

const testing = @import("testing.zig");

test "a saved pack is checked out into its folder, and the pack is removed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dest = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "source" });
    const pack = try testing.pretendPack(allocator);
    try savePack(allocator, io, dest, pack.bytes);

    try checkout(allocator, io, dest, &pack.commit, null);
    const build = try tmp.dir.readFileAlloc(io, "source/build.zig", allocator, .limited(1024));
    try std.testing.expectEqualStrings("// build", build);
    const launcher = try tmp.dir.readFileAlloc(io, "source/src/launcher.zig", allocator, .limited(1024));
    try std.testing.expectEqualStrings("const exe_name = \"ZenlessZoneZeroBeta.exe\";\n", launcher);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "source/.git", .{}));
}

test "a file that can't be written is named" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dest = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "source" });
    const pack = try testing.pretendPack(allocator);
    try savePack(allocator, io, dest, pack.bytes);
    // The checkout creates each file only when it isn't there yet.
    try tmp.dir.writeFile(io, .{ .sub_path = "source/build.zig", .data = "in the way" });

    var unwritten: []const u8 = "";
    try std.testing.expectError(error.SourceFileNotWritten, checkout(allocator, io, dest, &pack.commit, &unwritten));
    try std.testing.expectEqualStrings("build.zig", unwritten);
}

test "a damaged pack is told apart from other errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    try std.testing.expect(damaged(error.InvalidObject));
    try std.testing.expect(damaged(error.IncompletePack));
    try std.testing.expect(!damaged(error.AccessDenied));
    try std.testing.expect(!damaged(error.OutOfMemory));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dest = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "source" });
    const pack = try testing.pretendPack(allocator);
    // One byte of the last object's stored data changed: its zlib check and the pack's own fail.
    pack.bytes[pack.bytes.len - 30] ^= 0xff;
    try savePack(allocator, io, dest, pack.bytes);
    if (checkout(allocator, io, dest, &pack.commit, null)) |_| {
        return error.TestUnexpectedResult;
    } else |err| try std.testing.expect(damaged(err));
}

test "a pack with broken compressed data, or cut short, is damaged" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dest = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "source" });
    const pack = try testing.pretendPack(allocator);
    // Byte 19 is in the first object's stored-block header (its length's complement).
    const broken = try allocator.dupe(u8, pack.bytes);
    broken[19] ^= 0xff;
    for ([_][]const u8{ broken, pack.bytes[0 .. pack.bytes.len / 2] }) |bytes| {
        try tmp.dir.deleteTree(io, "source");
        try savePack(allocator, io, dest, bytes);
        try std.testing.expectError(error.PackDamaged, checkout(allocator, io, dest, &pack.commit, null));
    }
    try std.testing.expect(damaged(error.PackDamaged));
}
