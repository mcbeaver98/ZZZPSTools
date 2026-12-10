//! `ZZZPSTools.log`: what a command showed, asked and found out, for players to send when
//! asking for help (spec section 4). Logging never stops a command: any problem with the
//! file turns the log off and nothing else.

const std = @import("std");

pub const file_name = "ZZZPSTools.log";
pub const old_name = "ZZZPSTools.log.old";

/// A moment, for the heading and line times.
pub const Time = struct {
    year: u16 = 0,
    month: u8 = 0,
    day: u8 = 0,
    hour: u8 = 0,
    minute: u8 = 0,
    second: u8 = 0,
};

/// Local and UTC time now. `windows` reads Windows' clock; tests pass their own.
pub const Clock = struct {
    context: ?*anyopaque = null,
    nowFn: *const fn (context: ?*anyopaque) Now,

    pub const Now = struct { local: Time, utc: Time };

    pub fn now(self: Clock) Now {
        return self.nowFn(self.context);
    }

    pub const windows: Clock = .{ .nowFn = windowsNow };
};

pub const Mode = enum {
    /// Look-only commands (`status`, `ctl`, `logs`): add to the current log at once.
    add,
    /// Commands that take `run.lock`: keep lines until `startFresh`, or add them at the end
    /// when the lock was never taken.
    fresh_at_lock,
};

pub const Log = struct {
    io: std.Io,
    dir: std.Io.Dir,
    clock: Clock,
    file: ?std.Io.File = null,
    /// Lines kept until the fresh start (mode `fresh_at_lock`).
    pending: ?std.Io.Writer.Allocating = null,
    /// False once the file couldn't be used. Nothing more is written then.
    working: bool = true,

    /// Opens the log in `dir`, the ZZZPSTools folder. Never fails: when the file can't be
    /// opened, the log is off (`working` is false).
    pub fn open(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, mode: Mode, clock: Clock) Log {
        var log: Log = .{ .io = io, .dir = dir, .clock = clock };
        if (mode == .fresh_at_lock) log.pending = .init(allocator);
        log.file = dir.createFile(io, file_name, .{ .truncate = false }) catch {
            log.working = false;
            return log;
        };
        return log;
    }

    /// The command's heading: name, times, versions, folder and what was typed.
    pub fn heading(self: *Log, command: []const u8, typed: []const u8, version: []const u8, windows: []const u8, folder: []const u8) void {
        const now = self.clock.now();
        const l = now.local;
        const u = now.utc;
        self.print("=== {s} · {d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} ({d:0>2}:{d:0>2}:{d:0>2} UTC) ===\n", .{ command, l.year, l.month, l.day, l.hour, l.minute, l.second, u.hour, u.minute, u.second });
        self.print("ZZZPSTools {s} · Windows {s} · folder {s}\n", .{ version, windows, folder });
        self.print("Command: {s}\n", .{typed});
    }

    /// One line: the local time, `[tag]` and `text`.
    pub fn line(self: *Log, tag: []const u8, text: []const u8) void {
        const now = self.clock.now().local;
        var tag_buffer: [16]u8 = undefined;
        const label = std.fmt.bufPrint(&tag_buffer, "[{s}]", .{tag}) catch "[?]";
        self.print("{d:0>2}:{d:0>2}:{d:0>2} {s: <11}{s}\n", .{ now.hour, now.minute, now.second, label, text });
    }

    /// The command took `run.lock`: the current log becomes `ZZZPSTools.log.old` and a new
    /// log starts with this command's lines so far (spec 4.2). Does nothing for look-only
    /// commands. If the rename fails, the lines are added to the current log instead.
    pub fn startFresh(self: *Log) void {
        const pending = if (self.pending) |*kept| kept else return;
        defer {
            pending.deinit();
            self.pending = null;
        }
        if (!self.working) return;
        if (self.file) |file| file.close(self.io);
        self.file = null;
        self.dir.deleteFile(self.io, old_name) catch {};
        self.dir.rename(file_name, self.dir, old_name, self.io) catch {};
        self.file = self.dir.createFile(self.io, file_name, .{ .truncate = false }) catch {
            self.working = false;
            return;
        };
        self.append(pending.written());
    }

    /// Writes the end line and closes the file. A `fresh_at_lock` command that never took the
    /// lock adds its kept lines to the current log now.
    pub fn finish(self: *Log, end: []const u8) void {
        self.print("=== {s} ===\n\n", .{end});
        if (self.pending) |*pending| {
            self.append(pending.written());
            pending.deinit();
            self.pending = null;
        }
        if (self.file) |file| file.close(self.io);
        self.file = null;
    }

    fn print(self: *Log, comptime format: []const u8, args: anytype) void {
        if (!self.working) return;
        var buffer: [8192]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        const bytes = if (w.print(format, args)) |_| w.buffered() else |_| cut: {
            // Too long: cut, keeping one entry per line.
            const cut = w.buffered();
            cut[cut.len - 1] = '\n';
            break :cut cut;
        };
        if (self.pending) |*pending| {
            pending.writer.writeAll(bytes) catch {
                self.working = false;
            };
            return;
        }
        self.append(bytes);
    }

    /// Adds `bytes` at the end of the file under an exclusive lock, so lines from two windows
    /// never mix (spec 4.3).
    fn append(self: *Log, bytes: []const u8) void {
        const file = self.file orelse return;
        file.lock(self.io, .exclusive) catch {
            self.working = false;
            return;
        };
        defer file.unlock(self.io);
        const end = file.length(self.io) catch {
            self.working = false;
            return;
        };
        file.writePositionalAll(self.io, bytes, end) catch {
            self.working = false;
        };
    }
};

/// Windows' version as `major.minor.build`, for the heading.
pub fn windowsVersion(buffer: []u8) []const u8 {
    var info: std.os.windows.RTL_OSVERSIONINFOW = undefined;
    info.dwOSVersionInfoSize = @sizeOf(std.os.windows.RTL_OSVERSIONINFOW);
    if (std.os.windows.ntdll.RtlGetVersion(&info) != .SUCCESS) return "unknown";
    return std.fmt.bufPrint(buffer, "{d}.{d}.{d}", .{ info.dwMajorVersion, info.dwMinorVersion, info.dwBuildNumber }) catch "unknown";
}

const SYSTEMTIME = extern struct {
    wYear: u16,
    wMonth: u16,
    wDayOfWeek: u16,
    wDay: u16,
    wHour: u16,
    wMinute: u16,
    wSecond: u16,
    wMilliseconds: u16,
};

extern "kernel32" fn GetLocalTime(time: *SYSTEMTIME) callconv(.winapi) void;
extern "kernel32" fn GetSystemTime(time: *SYSTEMTIME) callconv(.winapi) void;

fn fromSystem(t: SYSTEMTIME) Time {
    return .{ .year = t.wYear, .month = @intCast(t.wMonth), .day = @intCast(t.wDay), .hour = @intCast(t.wHour), .minute = @intCast(t.wMinute), .second = @intCast(t.wSecond) };
}

fn windowsNow(_: ?*anyopaque) Clock.Now {
    var local: SYSTEMTIME = undefined;
    var utc: SYSTEMTIME = undefined;
    GetLocalTime(&local);
    GetSystemTime(&utc);
    return .{ .local = fromSystem(local), .utc = fromSystem(utc) };
}

fn fixedNow(_: ?*anyopaque) Clock.Now {
    return .{
        .local = .{ .year = 2026, .month = 10, .day = 15, .hour = 14, .minute = 2, .second = 11 },
        .utc = .{ .year = 2026, .month = 10, .day = 15, .hour = 18, .minute = 2, .second = 11 },
    };
}
const fixed: Clock = .{ .nowFn = fixedNow };

fn readBack(io: std.Io, dir: std.Io.Dir, name: []const u8) ![]u8 {
    return dir.readFileAlloc(io, name, std.testing.allocator, .limited(1 << 20));
}

const status_heading =
    "=== status · 2026-10-15 14:02:11 (18:02:11 UTC) ===\n" ++
    "ZZZPSTools 0.1.0 · Windows 10.0.26200 · folder C:\\ZZZPSTools\n" ++
    "Command: ZZZPSTools status\n";

test "a look-only command adds its heading and lines to the current log" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = "earlier\n" });
    var log: Log = .open(std.testing.allocator, io, tmp.dir, .add, fixed);
    log.heading("status", "ZZZPSTools status", "0.1.0", "10.0.26200", "C:\\ZZZPSTools");
    log.line("info", "ZZZPSTools isn't set up yet.");
    log.finish("status ended: done (exit code 0)");
    try std.testing.expect(log.working);
    const text = try readBack(io, tmp.dir, file_name);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("earlier\n" ++ status_heading ++
        "14:02:11 [info]     ZZZPSTools isn't set up yet.\n" ++
        "=== status ended: done (exit code 0) ===\n\n", text);
}

test "a command that takes the lock starts a fresh log and keeps one old log" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = old_name, .data = "older\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = "previous\n" });
    var log: Log = .open(std.testing.allocator, io, tmp.dir, .fresh_at_lock, fixed);
    log.heading("setup", "ZZZPSTools setup", "0.1.0", "10.0.26200", "C:\\ZZZPSTools");
    log.line("info", "Checking which versions are available...");
    // Nothing is written before the lock is taken.
    const before = try readBack(io, tmp.dir, file_name);
    defer std.testing.allocator.free(before);
    try std.testing.expectEqualStrings("previous\n", before);

    log.startFresh();
    log.line("success", "Setup complete. Run `ZZZPSTools run`.");
    log.finish("setup ended: done (exit code 0)");
    const old = try readBack(io, tmp.dir, old_name);
    defer std.testing.allocator.free(old);
    try std.testing.expectEqualStrings("previous\n", old);
    const fresh = try readBack(io, tmp.dir, file_name);
    defer std.testing.allocator.free(fresh);
    try std.testing.expectEqualStrings(
        "=== setup · 2026-10-15 14:02:11 (18:02:11 UTC) ===\n" ++
            "ZZZPSTools 0.1.0 · Windows 10.0.26200 · folder C:\\ZZZPSTools\n" ++
            "Command: ZZZPSTools setup\n" ++
            "14:02:11 [info]     Checking which versions are available...\n" ++
            "14:02:11 [success]  Setup complete. Run `ZZZPSTools run`.\n" ++
            "=== setup ended: done (exit code 0) ===\n\n",
        fresh,
    );
}

test "a command refused before the lock adds its lines instead of starting fresh" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = "run's session\n" });
    var log: Log = .open(std.testing.allocator, io, tmp.dir, .fresh_at_lock, fixed);
    log.heading("setup", "ZZZPSTools setup", "0.1.0", "10.0.26200", "C:\\ZZZPSTools");
    log.line("failure", "The servers are running.");
    log.finish("setup ended: stopped with an error (Reported) (exit code 1)");
    const text = try readBack(io, tmp.dir, file_name);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "run's session\n=== setup · "));
    try std.testing.expect(std.mem.endsWith(u8, text, "14:02:11 [failure]  The servers are running.\n=== setup ended: stopped with an error (Reported) (exit code 1) ===\n\n"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, old_name, .{}));
}

test "two windows adding to the log keep every line whole and in order" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var run_log: Log = .open(std.testing.allocator, io, tmp.dir, .add, fixed);
    var ctl_log: Log = .open(std.testing.allocator, io, tmp.dir, .add, fixed);
    run_log.line("info", "Servers started.");
    ctl_log.line("question", "Character -> Velina");
    run_log.line("info", "Battle 1 ended.");
    run_log.finish("run ended: done (exit code 0)");
    ctl_log.finish("ctl ended: done (exit code 0)");
    const text = try readBack(io, tmp.dir, file_name);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        "14:02:11 [info]     Servers started.\n" ++
            "14:02:11 [question] Character -> Velina\n" ++
            "14:02:11 [info]     Battle 1 ended.\n" ++
            "=== run ended: done (exit code 0) ===\n\n" ++
            "=== ctl ended: done (exit code 0) ===\n\n",
        text,
    );
}

test "a log that can't be written is turned off without stopping anything" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A folder where the file should be: the file can't be opened.
    try tmp.dir.createDirPath(io, file_name);
    for ([_]Mode{ .add, .fresh_at_lock }) |mode| {
        var log: Log = .open(std.testing.allocator, io, tmp.dir, mode, fixed);
        try std.testing.expect(!log.working);
        log.heading("setup", "ZZZPSTools setup", "0.1.0", "10.0.26200", "C:\\ZZZPSTools");
        log.line("info", "still fine");
        log.startFresh();
        log.finish("setup ended: done (exit code 0)");
        try std.testing.expect(!log.working);
    }
}

test "an over-long line is cut, and the file keeps one entry per line" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var log: Log = .open(std.testing.allocator, io, tmp.dir, .add, fixed);
    const long: [10_000]u8 = @splat('x');
    log.line("detail", &long);
    log.line("info", "after");
    log.finish("status ended: done (exit code 0)");
    const text = try readBack(io, tmp.dir, file_name);
    defer std.testing.allocator.free(text);
    var lines = std.mem.splitScalar(u8, text, '\n');
    const first = lines.next().?;
    try std.testing.expectEqual(@as(usize, 8191), first.len);
    try std.testing.expectEqualStrings("14:02:11 [info]     after", lines.next().?);
}
