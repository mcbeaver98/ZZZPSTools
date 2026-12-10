//! `ZZZPSTools serve`: the server helper (spec section 7.2). `run` starts it in a console
//! of its own. It starts the three servers in that console and, when `run` signals its stop
//! event, stops them with Ctrl+C so they shut down normally. With logs on, it also keeps
//! what each server prints in `server-logs/`.

const std = @import("std");
const builder = @import("builder.zig");
const layout_mod = @import("layout.zig");
const state_mod = @import("state.zig");
const win = @import("win.zig");
const HANDLE = std.os.windows.HANDLE;

/// The servers, in the order they're started: dispatch, login (SDK) and game.
pub const programs = builder.outputs(.server);

/// The names `run` uses for the servers, in `programs` order.
pub const titles = [_][]const u8{ "dispatch server", "login server", "game server" };

/// How the helper ended. Its exit code carries this to `run`.
pub const Ending = union(enum) {
    /// `run` asked it to stop.
    stopped,
    /// A server's program couldn't be started: it's missing, usually because of antivirus.
    missing,
    /// The servers were stopped from their own window, with Ctrl+C or by closing it.
    closed,
    /// This server (an index into `programs`) ended with an error, so the others were stopped.
    failed: usize,
    /// The helper itself stopped unexpectedly, with this exit code.
    crashed: u32,

    /// What Windows gives a program ended by closing its console window.
    const closed_window: u32 = 0xC000013A;

    pub fn exitCode(self: Ending) u8 {
        return switch (self) {
            .stopped => 0,
            .missing => 2,
            // Not 3: Zig ends a program that panics with code 3.
            .closed => 4,
            .failed => |index| 10 + @as(u8, @intCast(index)),
            .crashed => 1,
        };
    }

    pub fn fromExitCode(code: u32) Ending {
        return switch (code) {
            0 => .stopped,
            2 => .missing,
            4, closed_window => .closed,
            10, 11, 12 => .{ .failed = code - 10 },
            else => .{ .crashed = code },
        };
    }
};

/// The name of the event `run` (process `run_pid`) signals to stop the helper.
pub fn stopEventName(buffer: *[64]u8, run_pid: u32) []const u8 {
    return std.fmt.bufPrint(buffer, "Local\\ZZZPSTools-stop-{d}", .{run_pid}) catch unreachable;
}

pub const Options = struct {
    /// How to start each server, in `programs` order.
    argv: [3][]const []const u8,
    /// The servers' working folder, `data/`.
    cwd: []const u8,
    /// The log file for each server, in `programs` order, or null when logs are off.
    logs: ?[3][]const u8 = null,
    /// Signalled when the servers should stop.
    stop: HANDLE,
    /// Asks the servers to shut down. The real one sends Ctrl+C to this console;
    /// tests end the servers instead, because Ctrl+C would reach the test runner too.
    interrupt: *const fn (servers: []const HANDLE) void = sendCtrlC,
    /// Where the servers' output is repeated when logs are on: this console.
    echo: ?std.Io.File = null,
};

fn sendCtrlC(_: []const HANDLE) void {
    _ = win.sendCtrlC();
}

/// How long the servers get to shut down before they're ended.
const shutdown_ms = 8000;

/// Starts the servers and waits until `options.stop` is signalled or a server ends.
/// The servers never outlive this: they're in a job that ends them when it closes.
pub fn supervise(io: std.Io, options: Options) !Ending {
    const job = try win.killOnCloseJob();
    defer win.close(job);
    // The stop event, then the three servers.
    var waits: [4]HANDLE = undefined;
    waits[0] = options.stop;
    var pumps: [3]?std.Thread = @splat(null);
    defer for (pumps) |started| if (started) |thread| thread.join();

    for (0..3) |index| {
        const child = std.process.spawn(io, .{
            .argv = options.argv[index],
            .cwd = .{ .path = options.cwd },
            .stdin = .ignore,
            .stderr = if (options.logs != null) .pipe else .inherit,
        }) catch |err| {
            if (!blockedOrMissing(err)) return err;
            for (waits[1 .. index + 1]) |started| win.terminate(started);
            return .missing;
        };
        waits[index + 1] = child.id.?;
        try win.addToJob(job, child.id.?);
        if (options.logs) |logs| pumps[index] = try std.Thread.spawn(.{}, pump, .{ io, child.stderr.?, logs[index], options.echo });
    }

    const servers = waits[1..];
    const index = win.waitAny(&waits, std.math.maxInt(u32)) orelse unreachable;
    if (index == 0) {
        options.interrupt(servers);
        if (!win.waitAll(servers, shutdown_ms)) for (servers) |server| win.terminate(server);
        return .stopped;
    }
    // Ctrl+C in the servers' own window, or closing it, ends all three this way.
    if (stoppedFromWindow(win.exitCode(waits[index])) and win.waitAll(servers, shutdown_ms) and allClean(servers)) return .closed;
    for (servers) |server| win.terminate(server);
    return .{ .failed = index - 1 };
}

/// Whether a server program couldn't be started because it's gone or antivirus blocked it.
/// Zig reports CreateProcess's VIRUS_INFECTED and VIRUS_DELETED as `error.Unexpected`.
fn blockedOrMissing(err: anyerror) bool {
    return switch (err) {
        error.FileNotFound, error.AccessDenied, error.InvalidExe, error.Unexpected => true,
        else => false,
    };
}

fn allClean(servers: []const HANDLE) bool {
    for (servers) |server| if (!stoppedFromWindow(win.exitCode(server))) return false;
    return true;
}

/// Whether a server's exit code means it was stopped from its window: 0 after Ctrl+C,
/// or Windows' code for a closed window, which ends the servers before they finish.
fn stoppedFromWindow(code: ?u32) bool {
    return code == 0 or code == Ending.closed_window;
}

/// Copies what a server prints to its log file, without color codes, and repeats it
/// to `echo`. It keeps reading even if the log can't be written, so the server never blocks.
fn pump(io: std.Io, output: std.Io.File, log_path: []const u8, echo: ?std.Io.File) void {
    const cwd = std.Io.Dir.cwd();
    var log: ?std.Io.File = cwd.createFile(io, log_path, .{}) catch null;
    defer if (log) |file| file.close(io);
    var plain: Plain = .{};
    var buffer: [4096]u8 = undefined;
    var stripped: [4096]u8 = undefined;
    while (true) {
        const count = output.readStreaming(io, &.{&buffer}) catch break;
        if (echo) |console| console.writeStreamingAll(io, buffer[0..count]) catch {};
        if (log) |file| file.writeStreamingAll(io, plain.strip(buffer[0..count], &stripped)) catch {
            log = null;
            file.close(io);
        };
    }
}

/// Removes the color codes the servers write (`ESC [ … m`), even when one is split
/// between two reads.
pub const Plain = struct {
    escape: bool = false,
    in_code: bool = false,

    /// `input` without color codes, written into `out` (at least as long as `input`).
    pub fn strip(self: *Plain, input: []const u8, out: []u8) []const u8 {
        var len: usize = 0;
        for (input) |char| {
            if (self.in_code) {
                if (char >= 0x40 and char <= 0x7e) self.in_code = false;
                continue;
            }
            if (self.escape) {
                self.escape = false;
                if (char == '[') {
                    self.in_code = true;
                    continue;
                }
            }
            if (char == 0x1b) {
                self.escape = true;
                continue;
            }
            out[len] = char;
            len += 1;
        }
        return out[0..len];
    }
};

/// Keeps the last session's log as `<name>.log.old`. If that can't be done, for example
/// because a viewer still has it open, the servers start anyway.
fn keepOldLog(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    cwd.rename(path, cwd, try std.fmt.allocPrint(allocator, "{s}.old", .{path}), io) catch {};
}

pub const Flags = struct {
    /// The process ID of the `run` that started this helper.
    run_pid: u32,
    logs: bool,
};

/// `serve --for <pid> [--logs]`, without the program name and `serve`.
pub fn parseFlags(args: []const []const u8) ?Flags {
    var flags: Flags = .{ .run_pid = 0, .logs = false };
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        if (std.mem.eql(u8, args[index], "--logs")) {
            flags.logs = true;
        } else if (std.mem.eql(u8, args[index], "--for") and index + 1 < args.len) {
            index += 1;
            flags.run_pid = std.fmt.parseInt(u32, args[index], 10) catch return null;
        } else return null;
    }
    return if (flags.run_pid == 0) null else flags;
}

const banner =
    \\ZZZPSTools: servers
    \\To stop the servers safely, press q in the ZZZPSTools window. Closing this window
    \\stops them without saving changes first.
    \\
    \\
;

/// The `serve` command. Returns the helper's exit code. `main` has already installed
/// Zift's Ctrl+C handler, so Ctrl+C in this window reaches the servers but not the helper.
pub fn main(arena: std.mem.Allocator, io: std.Io, layout: layout_mod.Layout, flags: Flags) !u8 {
    // The servers must see the Ctrl+C that stops them, whatever started `run`.
    win.acceptCtrlC();
    const stdout = std.Io.File.stdout();
    win.enableColors(stdout.handle);
    win.disableQuickEdit(std.Io.File.stdin().handle);
    stdout.writeStreamingAll(io, banner) catch {};

    var root = try std.Io.Dir.cwd().openDir(io, layout.root, .{});
    defer root.close(io);
    const current = try state_mod.load(arena, io, root);
    const active = current.active orelse return Ending.exitCode(.missing);
    var argv: [3][]const []const u8 = undefined;
    for (programs, &argv) |name, *one| {
        const path = try layout.path(arena, &.{ "builds", active.folder, "server", name });
        one.* = try arena.dupe([]const u8, &.{path});
    }
    const data = try layout.path(arena, &.{"data"});
    try std.Io.Dir.cwd().createDirPath(io, data);

    var logs: ?[3][]const u8 = null;
    if (flags.logs) {
        try root.createDirPath(io, "server-logs");
        var paths: [3][]const u8 = undefined;
        for (programs, &paths) |name, *path| {
            path.* = try layout.path(arena, &.{ "server-logs", try std.fmt.allocPrint(arena, "{s}.log", .{std.fs.path.stem(name)}) });
            try keepOldLog(arena, io, path.*);
        }
        logs = paths;
    }

    var name_buffer: [64]u8 = undefined;
    const stop = try win.openEvent(arena, stopEventName(&name_buffer, flags.run_pid)) orelse return Ending.exitCode(.{ .crashed = 1 });
    defer win.close(stop);
    return (try supervise(io, .{ .argv = argv, .cwd = data, .logs = logs, .stop = stop, .echo = stdout })).exitCode();
}

fn endAll(servers: []const HANDLE) void {
    for (servers) |server| win.terminate(server);
}

const cmd = "C:\\Windows\\System32\\cmd.exe";

test "a server that fails stops the others, and says which one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const stop = try win.createEvent(allocator, "Local\\ZZZPSTools-test-fail");
    defer win.close(stop);
    const waiting = &[_][]const u8{ cmd, "/c", "ping -n 30 127.0.0.1 >nul" };
    const result = try supervise(io, .{
        .argv = .{ waiting, &.{ cmd, "/c", "exit 7" }, waiting },
        .cwd = root,
        .logs = .{ try std.fs.path.join(allocator, &.{ root, "a.log" }), try std.fs.path.join(allocator, &.{ root, "b.log" }), try std.fs.path.join(allocator, &.{ root, "c.log" }) },
        .stop = stop,
        .interrupt = endAll,
    });
    try std.testing.expectEqual(Ending{ .failed = 1 }, result);
}

test "the stop event stops the servers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const stop = try win.createEvent(allocator, "Local\\ZZZPSTools-test-stop");
    defer win.close(stop);
    win.setEvent(stop);
    const waiting = &[_][]const u8{ cmd, "/c", "ping -n 30 127.0.0.1 >nul" };
    const result = try supervise(io, .{
        .argv = .{ waiting, waiting, waiting },
        .cwd = root,
        .logs = .{ try std.fs.path.join(allocator, &.{ root, "a.log" }), try std.fs.path.join(allocator, &.{ root, "b.log" }), try std.fs.path.join(allocator, &.{ root, "c.log" }) },
        .stop = stop,
        .interrupt = endAll,
    });
    try std.testing.expectEqual(Ending.stopped, result);
}

test "servers that all end cleanly were stopped from their window, and their logs are kept without color codes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const stop = try win.createEvent(allocator, "Local\\ZZZPSTools-test-closed");
    defer win.close(stop);
    const talking = &[_][]const u8{ cmd, "/c", "echo \x1b[32minfo\x1b[0m: shutting down...>&2" };
    const logs: [3][]const u8 = .{ try std.fs.path.join(allocator, &.{ root, "a.log" }), try std.fs.path.join(allocator, &.{ root, "b.log" }), try std.fs.path.join(allocator, &.{ root, "c.log" }) };
    const result = try supervise(io, .{ .argv = .{ talking, talking, talking }, .cwd = root, .logs = logs, .stop = stop, .interrupt = endAll });
    try std.testing.expectEqual(Ending.closed, result);
    const log = try tmp.dir.readFileAlloc(io, "b.log", allocator, .limited(1024));
    try std.testing.expectEqualStrings("info: shutting down...\r\n", log);
}

test "servers ended by closing their window count as closed, not as failed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const stop = try win.createEvent(allocator, "Local\\ZZZPSTools-test-window");
    defer win.close(stop);
    // Closing the window ends each server with 0xC000013A, or 0 if it finished shutting down first.
    const closed_window = &[_][]const u8{ cmd, "/c", "exit -1073741510" };
    const clean = &[_][]const u8{ cmd, "/c", "exit 0" };
    const result = try supervise(io, .{ .argv = .{ clean, closed_window, closed_window }, .cwd = root, .stop = stop, .interrupt = endAll });
    try std.testing.expectEqual(Ending.closed, result);
}

test "a missing server program is reported as missing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const stop = try win.createEvent(allocator, "Local\\ZZZPSTools-test-missing");
    defer win.close(stop);
    const waiting = &[_][]const u8{ cmd, "/c", "ping -n 30 127.0.0.1 >nul" };
    const result = try supervise(io, .{
        .argv = .{ waiting, &.{try std.fs.path.join(allocator, &.{ root, "remielle-sdksv.exe" })}, waiting },
        .cwd = root,
        .logs = .{ try std.fs.path.join(allocator, &.{ root, "a.log" }), try std.fs.path.join(allocator, &.{ root, "b.log" }), try std.fs.path.join(allocator, &.{ root, "c.log" }) },
        .stop = stop,
        .interrupt = endAll,
    });
    try std.testing.expectEqual(Ending.missing, result);
}

test "color codes are removed, even when split between reads" {
    var plain: Plain = .{};
    var out: [64]u8 = undefined;
    const line = "\x1b[32m\x1b[1minfo\x1b[0m\x1b[2m\x1b[1m(remielle-gamesv): \x1b[0mwaiting for game clients\n";
    try std.testing.expectEqualStrings("info(remielle-gamesv): waiting for game clients\n", plain.strip(line, &out));
    var first: [16]u8 = undefined;
    var second: [16]u8 = undefined;
    try std.testing.expectEqualStrings("err", plain.strip("err\x1b[3", &first));
    try std.testing.expectEqualStrings("or\n", plain.strip("1mor\n", &second));
}

test "the helper's exit code says how it ended" {
    for ([_]Ending{ .stopped, .missing, .closed, .{ .failed = 0 }, .{ .failed = 2 } }) |one| {
        try std.testing.expectEqual(one, Ending.fromExitCode(one.exitCode()));
    }
    try std.testing.expectEqual(Ending.closed, Ending.fromExitCode(0xC000013A));
    try std.testing.expectEqual(Ending{ .crashed = 1 }, Ending.fromExitCode(1));
    // Zig ends a program that panics with code 3, so 3 must mean a crash, not a closed window.
    try std.testing.expectEqual(Ending{ .crashed = 3 }, Ending.fromExitCode(3));
}

test "a log that can't be kept as .old doesn't stop the servers starting" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try tmp.dir.writeFile(io, .{ .sub_path = "remielle-dpsv.log", .data = "last session" });
    // Something in the way of the rename, as a viewer holding the old log open would be.
    try tmp.dir.createDirPath(io, "remielle-dpsv.log.old/inside");
    try keepOldLog(allocator, io, try std.fs.path.join(allocator, &.{ root, "remielle-dpsv.log" }));
}

test "a server program antivirus blocks is reported as missing" {
    // Zig reports CreateProcess's VIRUS_INFECTED and VIRUS_DELETED as Unexpected.
    try std.testing.expect(blockedOrMissing(error.Unexpected));
    try std.testing.expect(blockedOrMissing(error.FileNotFound));
    try std.testing.expect(!blockedOrMissing(error.SystemResources));
}

test "serve's flags are read" {
    try std.testing.expectEqual(Flags{ .run_pid = 1234, .logs = true }, parseFlags(&.{ "--for", "1234", "--logs" }).?);
    try std.testing.expectEqual(Flags{ .run_pid = 7, .logs = false }, parseFlags(&.{ "--for", "7" }).?);
    try std.testing.expect(parseFlags(&.{"--logs"}) == null);
    try std.testing.expect(parseFlags(&.{ "--for", "x" }) == null);
    try std.testing.expect(parseFlags(&.{ "--for", "7", "--what" }) == null);
}
