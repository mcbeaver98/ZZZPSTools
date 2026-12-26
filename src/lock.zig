//! `run.lock`, next to ZZZPSTools.exe. It stops `run`, `setup`, `update`, `rollback`,
//! `import-save`, `clean` and `verify` from running at the same time (spec section 11). It
//! names the command holding it and its process, and for `run` the server helper's process.

const std = @import("std");
const win = @import("win.zig");
const swap = @import("swap.zig");

pub const file_name = "run.lock";

pub const Command = enum {
    setup,
    run,
    update,
    rollback,
    import_save,
    clean,
    verify,
    update_tool,

    /// The command as it's typed, e.g. `import-save`.
    pub fn typed(self: Command) []const u8 {
        return switch (self) {
            .import_save => "import-save",
            .update_tool => "update-tool",
            else => @tagName(self),
        };
    }
};

pub const Lock = struct {
    command: Command,
    /// The ZZZPSTools process holding the lock.
    pid: u32,
    /// Its program's file name, e.g. `ZZZPSTools.exe`. A process ID only counts while it
    /// runs this program, because Windows reuses the IDs of programs that have ended.
    program: []const u8,
    /// `run` only: the server helper's process ID, once it has started.
    helper: ?u32 = null,
};

pub const Outcome = union(enum) {
    /// The lock is ours now.
    acquired,
    /// This command, still running, holds it.
    busy: Command,
    /// The `run` holding it has ended, but the servers it started are still running.
    servers_left: Lock,
};

/// Takes the lock for `mine`. `running` is the list of running programs: a lock whose
/// holder has ended, and whose servers aren't running, is left over and replaced.
pub fn acquire(arena: std.mem.Allocator, io: std.Io, root: std.Io.Dir, mine: Lock, running: []const win.Process) !Outcome {
    for (0..3) |_| {
        if (try create(io, root, mine)) return .acquired;
        const held = read(arena, io, root) catch |err| switch (err) {
            error.FileNotFound => continue,
            error.LockDamaged => {
                try remove(io, root);
                continue;
            },
            else => |e| return e,
        };
        if (win.isRunning(running, held.pid, held.program)) return .{ .busy = held.command };
        if (held.helper) |helper| if (win.isRunning(running, helper, held.program)) return .{ .servers_left = held };
        // ponytail: two commands replacing the same leftover lock at the same moment could
        // both get it; add a check-after-write if that's ever seen.
        try remove(io, root);
    }
    return error.LockBusy;
}

/// Creates the lock file, complete, or returns false when one is already there.
fn create(io: std.Io, root: std.Io.Dir, lock: Lock) !bool {
    var atomic = try root.createFileAtomic(io, file_name, .{});
    defer atomic.deinit(io);
    try write(io, &atomic.file, lock);
    atomic.link(io) catch |err| switch (err) {
        error.PathAlreadyExists => return false,
        else => |e| return e,
    };
    return true;
}

/// Rewrites the lock we hold, e.g. to add the server helper's process ID.
pub fn update(io: std.Io, root: std.Io.Dir, lock: Lock) !void {
    var atomic = try root.createFileAtomic(io, file_name, .{ .replace = true });
    defer atomic.deinit(io);
    try write(io, &atomic.file, lock);
    try swap.replace(io, &atomic);
}

fn write(io: std.Io, file: *std.Io.File, lock: Lock) !void {
    var buffer: [512]u8 = undefined;
    var writer = file.writer(io, &buffer);
    try std.zon.stringify.serialize(lock, .{}, &writer.interface);
    try writer.interface.flush();
}

/// The lock as it is now. `error.FileNotFound` when there's none.
pub fn read(arena: std.mem.Allocator, io: std.Io, root: std.Io.Dir) !Lock {
    const text = try root.readFileAllocOptions(io, file_name, arena, .limited(4096), .of(u8), 0);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(Lock, .{
        .gpa = arena,
        .arena = arena,
        .source = text,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => err,
        error.ParseZon => error.LockDamaged,
    };
}

/// Removes the lock if process `pid` holds it.
pub fn release(arena: std.mem.Allocator, io: std.Io, root: std.Io.Dir, pid: u32) void {
    const held = read(arena, io, root) catch return;
    if (held.pid == pid) remove(io, root) catch {};
}

pub fn remove(io: std.Io, root: std.Io.Dir) !void {
    root.deleteFile(io, file_name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
}

const program = "ZZZPSTools.exe";

test "the lock is taken, refused while its holder runs, and released" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const mine: Lock = .{ .command = .run, .pid = 100, .program = program };
    try std.testing.expectEqual(Outcome.acquired, try acquire(allocator, io, tmp.dir, mine, &.{}));
    try update(io, tmp.dir, .{ .command = .run, .pid = 100, .program = program, .helper = 101 });
    try std.testing.expectEqual(@as(?u32, 101), (try read(allocator, io, tmp.dir)).helper);

    const running = [_]win.Process{ .{ .pid = 100, .name = program }, .{ .pid = 101, .name = program } };
    const other: Lock = .{ .command = .setup, .pid = 200, .program = program };
    try std.testing.expectEqual(Outcome{ .busy = .run }, try acquire(allocator, io, tmp.dir, other, &running));

    release(allocator, io, tmp.dir, 200); // not the holder: nothing happens
    try std.testing.expectEqual(@as(u32, 100), (try read(allocator, io, tmp.dir)).pid);
    release(allocator, io, tmp.dir, 100);
    try std.testing.expectError(error.FileNotFound, read(allocator, io, tmp.dir));
    try std.testing.expectEqual(Outcome.acquired, try acquire(allocator, io, tmp.dir, other, &running));
}

test "a lock left by a command that ended is replaced, even if its process ID was reused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = ".{ .command = .setup, .pid = 300, .program = \"ZZZPSTools.exe\" }" });

    const reused = [_]win.Process{.{ .pid = 300, .name = "notepad.exe" }};
    const mine: Lock = .{ .command = .run, .pid = 400, .program = program };
    try std.testing.expectEqual(Outcome.acquired, try acquire(allocator, io, tmp.dir, mine, &reused));
    try std.testing.expectEqual(@as(u32, 400), (try read(allocator, io, tmp.dir)).pid);
}

test "servers left running by a run that ended are reported" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = ".{ .command = .run, .pid = 500, .program = \"ZZZPSTools.exe\", .helper = 501 }" });

    const helper_only = [_]win.Process{.{ .pid = 501, .name = "zzzpstools.exe" }};
    const outcome = try acquire(allocator, io, tmp.dir, .{ .command = .run, .pid = 600, .program = program }, &helper_only);
    try std.testing.expectEqual(@as(u32, 500), outcome.servers_left.pid);
    try std.testing.expectEqual(@as(?u32, 501), outcome.servers_left.helper);
}

test "a damaged lock is replaced" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = "" });
    try std.testing.expectEqual(Outcome.acquired, try acquire(allocator, io, tmp.dir, .{ .command = .setup, .pid = 700, .program = program }, &.{}));
}
