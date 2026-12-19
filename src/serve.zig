//! `ZZZPSTools serve`: the server helper (spec section 7.2). `run` starts it in a console
//! of its own. It starts the servers (the active build's server's `helper`) in that console
//! and, when `run` signals its stop event, stops them with Ctrl+C so they shut down normally.
//! With logs on, it also keeps what each server prints in `server-logs/`.

const std = @import("std");
const sourcetable = @import("sourcetable.zig");
const layout_mod = @import("layout.zig");
const state_mod = @import("state.zig");
const win = @import("win.zig");
const HANDLE = std.os.windows.HANDLE;

/// The most servers a helper starts.
pub const max_servers = 8;

/// How the helper ended. Its exit code carries this to `run`.
pub const Ending = union(enum) {
    /// `run` asked it to stop.
    stopped,
    /// A server's program couldn't be started: it's missing, usually because of antivirus.
    missing,
    /// The servers were stopped from their own window, with Ctrl+C or by closing it.
    closed,
    /// This server (an index into the server's `helper`) ended with an error, so the others were stopped.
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
            10...10 + max_servers - 1 => .{ .failed = code - 10 },
            else => .{ .crashed = code },
        };
    }
};

/// The name of the event `run` (process `run_pid`) signals to stop the helper.
pub fn stopEventName(buffer: *[64]u8, run_pid: u32) []const u8 {
    return std.fmt.bufPrint(buffer, "Local\\ZZZPSTools-stop-{d}", .{run_pid}) catch unreachable;
}

pub const Options = struct {
    /// How to start each server, in `helper` order; at most `max_servers`.
    argv: []const []const []const u8,
    /// The servers' working folder, `data/`.
    cwd: []const u8,
    /// The log file for each server, in `argv` order, or null when logs are off.
    logs: ?[]const []const u8 = null,
    /// Signalled when the servers should stop.
    stop: HANDLE,
    /// Asks the servers to shut down. The real one sends Ctrl+C to this console;
    /// tests end the servers instead, because Ctrl+C would reach the test runner too.
    interrupt: *const fn (servers: []const HANDLE) void = sendCtrlC,
    /// Where the servers' output is repeated when logs are on: this console.
    echo: ?std.Io.File = null,
    /// Puts a started server in the kill-on-close job. It can fail, for example for a program
    /// Windows already keeps in a job of its own (the Microsoft Store's Python); that server
    /// then runs without the job's protection and is ended by `supervise` itself.
    join: *const fn (job: HANDLE, process: HANDLE) anyerror!void = win.addToJob,
};

fn sendCtrlC(_: []const HANDLE) void {
    _ = win.sendCtrlC();
}

/// How long the servers get to shut down before they're ended.
const shutdown_ms = 8000;

/// Starts the servers and waits until `options.stop` is signalled or a server ends.
/// The servers never outlive this: they're in a job that ends them when it closes.
pub fn supervise(io: std.Io, options: Options) !Ending {
    const count = options.argv.len;
    std.debug.assert(count > 0 and count <= max_servers);
    if (options.logs) |logs| std.debug.assert(logs.len == count);
    const job = try win.killOnCloseJob();
    defer win.close(job);
    // The stop event, then the servers.
    var wait_buffer: [max_servers + 1]HANDLE = undefined;
    const waits = wait_buffer[0 .. count + 1];
    waits[0] = options.stop;
    var pumps: [max_servers]?std.Thread = @splat(null);
    defer for (pumps) |started| if (started) |thread| thread.join();
    // If the helper stops on an error, no started server is left behind, joined or not.
    var started_count: usize = 0;
    errdefer for (waits[1 .. started_count + 1]) |started| win.terminate(started);

    for (0..count) |index| {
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
        started_count = index + 1;
        // A server that can't join the job still runs; it stays in `waits` and is ended with the rest.
        options.join(job, child.id.?) catch {};
        if (options.logs) |logs| pumps[index] = try std.Thread.spawn(.{}, pump, .{ io, child.stderr.?, logs[index], options.echo });
    }

    const servers = waits[1..];
    const index = win.waitAny(waits, std.math.maxInt(u32)) orelse unreachable;
    if (index == 0) {
        options.interrupt(servers);
        if (!win.waitAll(servers, shutdown_ms)) for (servers) |server| win.terminate(server);
        return .stopped;
    }
    // Ctrl+C in the servers' own window, or closing it, ends them all this way.
    if (stoppedFromWindow(win.exitCode(waits[index])) and win.waitAll(servers, shutdown_ms) and allClean(servers)) return .closed;
    for (servers) |server| win.terminate(server);
    return .{ .failed = index - 1 };
}

/// Whether a server program couldn't be started because it's gone or antivirus blocked it.
/// Zig reports CreateProcess's VIRUS_INFECTED and VIRUS_DELETED as `error.Unexpected`.
pub fn blockedOrMissing(err: anyerror) bool {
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

/// What `run` found that the helper's programs need when the server has a prepare step.
pub const RunValues = struct { python: []const u8, resources: []const u8 };

/// A program's command line: its program and its filled arguments, each path one element
/// (the system quotes it, so paths with spaces work). Python runs as `<python> -B <script>`.
pub fn argvFor(allocator: std.mem.Allocator, program: sourcetable.Program, values: sourcetable.Values, server_folder: []const u8, python: ?[]const u8) ![]const []const u8 {
    var filled = values;
    filled.port = program.port;
    var out: std.ArrayList([]const u8) = .empty;
    switch (program.from) {
        .build => try out.append(allocator, try std.fs.path.join(allocator, &.{ server_folder, program.exe })),
        .python => {
            try out.append(allocator, python orelse return error.NoPython);
            try out.append(allocator, "-B");
            // Filled before it's joined: a `{` in the ZZZPSTools path is part of the path.
            try out.append(allocator, try std.fs.path.join(allocator, &.{ values.source, try fill(allocator, program.exe, filled) }));
        },
    }
    for (program.args) |arg| try out.append(allocator, try fill(allocator, arg, filled));
    return out.items;
}

const fill = sourcetable.fill;

pub const Flags = struct {
    /// The process ID of the `run` that started this helper.
    run_pid: u32,
    logs: bool,
    /// The Python and the resource list `run` found; both or neither.
    python: ?[]const u8 = null,
    resources: ?[]const u8 = null,
};

/// `serve --for <pid> [--logs] [--python <path> --resources <path>]`, without the program name and `serve`.
pub fn parseFlags(args: []const []const u8) ?Flags {
    var flags: Flags = .{ .run_pid = 0, .logs = false };
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        if (std.mem.eql(u8, args[index], "--logs")) {
            flags.logs = true;
        } else if (std.mem.eql(u8, args[index], "--for") and index + 1 < args.len) {
            index += 1;
            flags.run_pid = std.fmt.parseInt(u32, args[index], 10) catch return null;
        } else if (std.mem.eql(u8, args[index], "--python") and index + 1 < args.len) {
            index += 1;
            flags.python = args[index];
        } else if (std.mem.eql(u8, args[index], "--resources") and index + 1 < args.len) {
            index += 1;
            flags.resources = args[index];
        } else return null;
    }
    if ((flags.python == null) != (flags.resources == null)) return null;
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
    const helper = sourcetable.of(active.selection.source).helper;
    const data = try layout.path(arena, &.{"data"});
    try std.Io.Dir.cwd().createDirPath(io, data);
    const game = (current.game orelse return Ending.exitCode(.{ .crashed = 1 })).folder;
    const values: sourcetable.Values = .{
        .version = active.selection.client_version,
        .source = try layout_mod.cleanPath(arena, io, try layout.serverSource(arena, io, active.selection)),
        .game = try layout_mod.cleanPath(arena, io, game),
        .data = try layout_mod.cleanPath(arena, io, data),
        .resources = if (flags.resources) |resources| try layout_mod.cleanPath(arena, io, resources) else "",
    };
    const server_folder = try layout.path(arena, &.{ "builds", active.folder, "server" });
    const python = if (flags.python) |path| try layout_mod.cleanPath(arena, io, path) else null;
    const argv = try arena.alloc([]const []const u8, helper.len);
    for (helper, argv) |program, *one| {
        one.* = argvFor(arena, program, values, server_folder, python) catch |err| switch (err) {
            error.NoPython => return Ending.exitCode(.{ .crashed = 1 }),
            else => return err,
        };
    }

    var logs: ?[]const []const u8 = null;
    if (flags.logs) {
        try root.createDirPath(io, "server-logs");
        const paths = try arena.alloc([]const u8, helper.len);
        for (helper, paths) |program, *path| {
            path.* = try layout.path(arena, &.{ "server-logs", try std.fmt.allocPrint(arena, "{s}.log", .{sourcetable.logName(program)}) });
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
        .argv = &.{ waiting, &.{ cmd, "/c", "exit 7" }, waiting },
        .cwd = root,
        .logs = &.{ try std.fs.path.join(allocator, &.{ root, "a.log" }), try std.fs.path.join(allocator, &.{ root, "b.log" }), try std.fs.path.join(allocator, &.{ root, "c.log" }) },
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
        .argv = &.{ waiting, waiting, waiting },
        .cwd = root,
        .logs = &.{ try std.fs.path.join(allocator, &.{ root, "a.log" }), try std.fs.path.join(allocator, &.{ root, "b.log" }), try std.fs.path.join(allocator, &.{ root, "c.log" }) },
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
    const logs: []const []const u8 = &.{ try std.fs.path.join(allocator, &.{ root, "a.log" }), try std.fs.path.join(allocator, &.{ root, "b.log" }), try std.fs.path.join(allocator, &.{ root, "c.log" }) };
    const result = try supervise(io, .{ .argv = &.{ talking, talking, talking }, .cwd = root, .logs = logs, .stop = stop, .interrupt = endAll });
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
    const result = try supervise(io, .{ .argv = &.{ clean, closed_window, closed_window }, .cwd = root, .stop = stop, .interrupt = endAll });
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
        .argv = &.{ waiting, &.{try std.fs.path.join(allocator, &.{ root, "remielle-sdksv.exe" })}, waiting },
        .cwd = root,
        .logs = &.{ try std.fs.path.join(allocator, &.{ root, "a.log" }), try std.fs.path.join(allocator, &.{ root, "b.log" }), try std.fs.path.join(allocator, &.{ root, "c.log" }) },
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

test "every server's helper fits the helper, and each of its servers failing is told back to run" {
    for (sourcetable.all) |source| {
        const count = sourcetable.of(source).helper.len;
        try std.testing.expect(count > 0 and count <= max_servers);
        for (0..count) |index| try std.testing.expectEqual(Ending{ .failed = index }, Ending.fromExitCode(Ending.exitCode(.{ .failed = index })));
    }
}

test "a fourth server failing is told back to run, up to the most servers a helper starts" {
    try std.testing.expectEqual(Ending{ .failed = 3 }, Ending.fromExitCode(13));
    try std.testing.expectEqual(Ending{ .failed = max_servers - 1 }, Ending.fromExitCode(10 + max_servers - 1));
    try std.testing.expectEqual(Ending{ .crashed = 10 + max_servers }, Ending.fromExitCode(10 + max_servers));
}

test "serve's flags are read" {
    try std.testing.expectEqual(Flags{ .run_pid = 1234, .logs = true }, parseFlags(&.{ "--for", "1234", "--logs" }).?);
    try std.testing.expectEqual(Flags{ .run_pid = 7, .logs = false }, parseFlags(&.{ "--for", "7" }).?);
    try std.testing.expect(parseFlags(&.{"--logs"}) == null);
    try std.testing.expect(parseFlags(&.{ "--for", "x" }) == null);
    try std.testing.expect(parseFlags(&.{ "--for", "7", "--what" }) == null);
}

test "a helper program's command line is its program and its filled arguments, each path one piece" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const values: sourcetable.Values = .{ .version = "CNBetaWin3.5.2", .source = "C:\\Program Files\\Z\\sources\\k", .game = "D:\\Games\\ZZZ Beta", .data = "C:\\Program Files\\Z\\data", .resources = "C:\\Program Files\\Z\\data\\resource-hotfix-352\\res_version" };
    const folder = "C:\\Program Files\\Z\\builds\\b\\server";
    const python = "C:\\Program Files\\Python312\\python.exe";
    const today = try argvFor(a, sourcetable.of(.battlestats).helper[0], values, folder, null);
    try std.testing.expectEqual(@as(usize, 1), today.len);
    try std.testing.expectEqualStrings("C:\\Program Files\\Z\\builds\\b\\server\\remielle-dpsv.exe", today[0]);
    const dispatch = try argvFor(a, sourcetable.of(.kaysanrooms).helper[0], values, folder, python);
    try std.testing.expectEqualStrings(values.resources, dispatch[2]);
    const files = try argvFor(a, sourcetable.of(.kaysanrooms).helper[3], values, folder, python);
    try std.testing.expectEqualStrings(python, files[0]);
    try std.testing.expectEqualStrings("-B", files[1]);
    try std.testing.expectEqualStrings("C:\\Program Files\\Z\\sources\\k\\scripts\\client352_assets.py", files[2]);
    const all = [_][]const []const u8{ dispatch, files };
    var saw_client = false;
    var saw_port = false;
    var saw_output = false;
    for (all) |argv| for (argv, 0..) |arg, index| {
        try std.testing.expect(arg.len == 0 or arg[0] != '"');
        try std.testing.expect(!std.mem.eql(u8, arg, "-I") and !std.mem.eql(u8, arg, "-P") and !std.mem.eql(u8, arg, "-E"));
        if (std.mem.eql(u8, arg, "--client")) {
            try std.testing.expectEqualStrings("D:\\Games\\ZZZ Beta", argv[index + 1]);
            saw_client = true;
        }
        if (std.mem.eql(u8, arg, "--port")) {
            try std.testing.expectEqualStrings("18080", argv[index + 1]);
            saw_port = true;
        }
        if (std.mem.eql(u8, arg, "--output")) {
            try std.testing.expectEqualStrings("C:\\Program Files\\Z\\data\\resource-hotfix-352", argv[index + 1]);
            saw_output = true;
        }
    };
    try std.testing.expect(saw_client and saw_port and saw_output);
    try std.testing.expectError(error.NoPython, argvFor(a, sourcetable.of(.kaysanrooms).helper[3], values, folder, null));

    // A brace in the ZZZPSTools path is part of the path, never a placeholder.
    var braces = values;
    braces.source = "C:\\{x}\\Z\\sources\\k";
    braces.data = "C:\\{game}\\Z\\data";
    const odd = try argvFor(a, sourcetable.of(.kaysanrooms).helper[3], braces, folder, python);
    try std.testing.expectEqualStrings("C:\\{x}\\Z\\sources\\k\\scripts\\client352_assets.py", odd[2]);
    for (odd, 0..) |arg, index| if (std.mem.eql(u8, arg, "--output")) try std.testing.expectEqualStrings("C:\\{game}\\Z\\data\\resource-hotfix-352", odd[index + 1]);
}

test "serve takes the Python and the resource list run found, both or neither" {
    const flags = parseFlags(&.{ "--for", "7", "--python", "C:\\P\\python.exe", "--resources", "D:\\r" }).?;
    try std.testing.expectEqualStrings("C:\\P\\python.exe", flags.python.?);
    try std.testing.expectEqualStrings("D:\\r", flags.resources.?);
    try std.testing.expect(parseFlags(&.{ "--for", "7", "--python", "C:\\P\\python.exe" }) == null);
    try std.testing.expect(parseFlags(&.{ "--for", "7", "--resources" }) == null);
}

/// Test joins: refuse every server (as Windows does for a program already in a job of its own),
/// or only the one started second, and remember each server's handle to check it was ended.
var refused: [max_servers]?HANDLE = @splat(null);
var refused_count: usize = 0;

fn refuseJoin(_: HANDLE, process: HANDLE) anyerror!void {
    refused[refused_count] = process;
    refused_count += 1;
    return error.Unexpected;
}

fn refuseSecondJoin(job: HANDLE, process: HANDLE) anyerror!void {
    refused[refused_count] = process;
    refused_count += 1;
    if (refused_count == 2) return error.Unexpected;
    return win.addToJob(job, process);
}

fn expectAllEnded(count: usize) !void {
    try std.testing.expectEqual(count, refused_count);
    for (refused[0..count]) |maybe| {
        const process = maybe.?;
        _ = win.wait(process, 5000);
        try std.testing.expect(win.exitCode(process) != null);
    }
}

test "servers that can't join the job still run, and the stop event still ends them all" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const stop = try win.createEvent(allocator, "Local\\ZZZPSTools-test-nojob-stop");
    defer win.close(stop);
    win.setEvent(stop);
    refused_count = 0;
    const waiting = &[_][]const u8{ cmd, "/c", "ping -n 30 127.0.0.1 >nul" };
    const result = try supervise(io, .{ .argv = &.{ waiting, waiting, waiting }, .cwd = root, .stop = stop, .interrupt = endAll, .join = refuseJoin });
    try std.testing.expectEqual(Ending.stopped, result);
    try expectAllEnded(3);
}

test "a server that can't join the job and another that fails: failed, and the rest are ended" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const stop = try win.createEvent(allocator, "Local\\ZZZPSTools-test-nojob-fail");
    defer win.close(stop);
    refused_count = 0;
    const waiting = &[_][]const u8{ cmd, "/c", "ping -n 30 127.0.0.1 >nul" };
    const result = try supervise(io, .{ .argv = &.{ waiting, waiting, &.{ cmd, "/c", "exit 7" } }, .cwd = root, .stop = stop, .interrupt = endAll, .join = refuseSecondJoin });
    try std.testing.expectEqual(Ending{ .failed = 2 }, result);
    try expectAllEnded(3);
}
