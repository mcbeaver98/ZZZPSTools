//! What `run`, and the lock in `setup`, need from Windows, behind one interface so tests
//! can pretend: running programs, ports in use, the server helper, the game's launch, the
//! keyboard and time. `Real` is Windows itself; tests use `testing.FakeSystem`.

const std = @import("std");
const win = @import("win.zig");
const log = @import("log.zig");

/// Something `System.repeat` calls again and again.
pub const Job = struct {
    context: *anyopaque,
    call: *const fn (context: *anyopaque) void,
};

pub const System = struct {
    context: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        processes: *const fn (context: ?*anyopaque, allocator: std.mem.Allocator) anyerror![]win.Process,
        portUser: *const fn (context: ?*anyopaque, allocator: std.mem.Allocator, protocol: win.Protocol, port: u16) anyerror!?u32,
        accepts: *const fn (context: ?*anyopaque, port: u16) bool,
        createEvent: *const fn (context: ?*anyopaque, allocator: std.mem.Allocator, name: []const u8) anyerror!void,
        signalEvent: *const fn (context: ?*anyopaque, allocator: std.mem.Allocator, name: []const u8) bool,
        startHelper: *const fn (context: ?*anyopaque, allocator: std.mem.Allocator, argv: []const []const u8, cwd: []const u8, window: win.Window) anyerror!u32,
        exitCode: *const fn (context: ?*anyopaque, pid: u32) ?u32,
        terminate: *const fn (context: ?*anyopaque, pid: u32) void,
        runAsAdmin: *const fn (context: ?*anyopaque, allocator: std.mem.Allocator, exe: []const u8, cwd: []const u8) anyerror!win.Elevation,
        openFolder: *const fn (context: ?*anyopaque, allocator: std.mem.Allocator, folder: []const u8, select: ?[]const u8) void,
        openUrl: *const fn (context: ?*anyopaque, allocator: std.mem.Allocator, url: []const u8) void,
        readKey: *const fn (context: ?*anyopaque, ms: u32) ?u8,
        now: *const fn (context: ?*anyopaque) i64,
        unixNow: *const fn (context: ?*anyopaque) i64,
        localTime: *const fn (context: ?*anyopaque, unix_seconds: i64) log.Time,
        sleep: *const fn (context: ?*anyopaque, ms: u32) void,
        registryStrings: *const fn (context: ?*anyopaque, allocator: std.mem.Allocator, key: []const u8, value: []const u8) anyerror![]const []const u8,
        drives: *const fn (context: ?*anyopaque, allocator: std.mem.Allocator) anyerror![]const u8,
        onPath: *const fn (context: ?*anyopaque, allocator: std.mem.Allocator, name: []const u8) bool,
        pathMatches: *const fn (context: ?*anyopaque, allocator: std.mem.Allocator, name: []const u8) anyerror![]const []const u8,
        smartAppControl: *const fn (context: ?*anyopaque) win.SmartAppControl,
        fileUsers: *const fn (context: ?*anyopaque, allocator: std.mem.Allocator, path: []const u8) anyerror![]u32,
        fileVersion: *const fn (context: ?*anyopaque, allocator: std.mem.Allocator, path: []const u8) anyerror![]const u8,
        repeat: *const fn (context: ?*anyopaque, job: Job, ms: u32) anyerror!void,
        stopRepeat: *const fn (context: ?*anyopaque) void,
    };

    /// Every running program.
    pub fn processes(self: System, allocator: std.mem.Allocator) ![]win.Process {
        return self.vtable.processes(self.context, allocator);
    }

    /// The process ID of the program using `port`, or null when it's free.
    pub fn portUser(self: System, allocator: std.mem.Allocator, protocol: win.Protocol, port: u16) !?u32 {
        return self.vtable.portUser(self.context, allocator, protocol, port);
    }

    /// Whether a program accepts TCP connections on 127.0.0.1:`port`.
    pub fn accepts(self: System, port: u16) bool {
        return self.vtable.accepts(self.context, port);
    }

    /// Creates the named event `name`. It lasts until this program ends.
    pub fn createEvent(self: System, allocator: std.mem.Allocator, name: []const u8) !void {
        return self.vtable.createEvent(self.context, allocator, name);
    }

    /// Signals the named event `name`; false when nothing has it open.
    pub fn signalEvent(self: System, allocator: std.mem.Allocator, name: []const u8) bool {
        return self.vtable.signalEvent(self.context, allocator, name);
    }

    /// Starts the server helper and returns its process ID.
    pub fn startHelper(self: System, allocator: std.mem.Allocator, argv: []const []const u8, cwd: []const u8, window: win.Window) !u32 {
        return self.vtable.startHelper(self.context, allocator, argv, cwd, window);
    }

    /// The exit code of process `pid` once it has ended, or null while it runs.
    pub fn exitCode(self: System, pid: u32) ?u32 {
        return self.vtable.exitCode(self.context, pid);
    }

    pub fn terminate(self: System, pid: u32) void {
        self.vtable.terminate(self.context, pid);
    }

    /// Starts `exe` as administrator in the folder `cwd`: one UAC prompt.
    pub fn runAsAdmin(self: System, allocator: std.mem.Allocator, exe: []const u8, cwd: []const u8) !win.Elevation {
        return self.vtable.runAsAdmin(self.context, allocator, exe, cwd);
    }

    pub fn openFolder(self: System, allocator: std.mem.Allocator, folder: []const u8, select: ?[]const u8) void {
        self.vtable.openFolder(self.context, allocator, folder, select);
    }

    /// Opens `url` in the default web browser.
    pub fn openUrl(self: System, allocator: std.mem.Allocator, url: []const u8) void {
        self.vtable.openUrl(self.context, allocator, url);
    }

    /// Waits up to `ms` milliseconds for a key; the key in lowercase, or null.
    pub fn readKey(self: System, ms: u32) ?u8 {
        return self.vtable.readKey(self.context, ms);
    }

    /// Milliseconds on a clock that only goes forward.
    pub fn now(self: System) i64 {
        return self.vtable.now(self.context);
    }

    /// Seconds since 1970 on the wall clock.
    pub fn unixNow(self: System) i64 {
        return self.vtable.unixNow(self.context);
    }

    /// `unix_seconds` since 1970 as the time on a clock in the player's time zone.
    pub fn localTime(self: System, unix_seconds: i64) log.Time {
        return self.vtable.localTime(self.context, unix_seconds);
    }

    pub fn sleep(self: System, ms: u32) void {
        self.vtable.sleep(self.context, ms);
    }

    /// The string `value` of `HKEY_CURRENT_USER\<key>` and of every key under it, at any depth;
    /// empty when there's none.
    pub fn registryStrings(self: System, allocator: std.mem.Allocator, key: []const u8, value: []const u8) ![]const []const u8 {
        return self.vtable.registryStrings(self.context, allocator, key, value);
    }

    /// The letters of the drives Windows has, such as "CD".
    pub fn drives(self: System, allocator: std.mem.Allocator) ![]const u8 {
        return self.vtable.drives(self.context, allocator);
    }

    /// Whether a program named `name` is in a folder on PATH. It's only looked for, never run.
    pub fn onPath(self: System, allocator: std.mem.Allocator, name: []const u8) bool {
        return self.vtable.onPath(self.context, allocator, name);
    }

    /// Every PATH folder's file `name`, in PATH order. Files are only looked for, never run.
    pub fn pathMatches(self: System, allocator: std.mem.Allocator, name: []const u8) ![]const []const u8 {
        return self.vtable.pathMatches(self.context, allocator, name);
    }

    /// Smart App Control's setting.
    pub fn smartAppControl(self: System) win.SmartAppControl {
        return self.vtable.smartAppControl(self.context);
    }

    /// The process IDs of the programs that have the file at `path` open.
    pub fn fileUsers(self: System, allocator: std.mem.Allocator, path: []const u8) ![]u32 {
        return self.vtable.fileUsers(self.context, allocator, path);
    }

    /// The program file's version, `major.minor.patch`; `error.NoVersion` when it has none.
    pub fn fileVersion(self: System, allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
        return self.vtable.fileVersion(self.context, allocator, path);
    }

    /// Calls `job` every `ms` milliseconds, on another thread, until `stopRepeat`. One job at a
    /// time: `error.AlreadyRepeating`.
    pub fn repeat(self: System, job: Job, ms: u32) !void {
        return self.vtable.repeat(self.context, job, ms);
    }

    /// When it returns, the job isn't running and won't run again. Nothing when there's none.
    /// Don't call it from the job, or while holding a lock the job takes: it waits for the job to finish.
    pub fn stopRepeat(self: System) void {
        self.vtable.stopRepeat(self.context);
    }
};

/// This program: its process ID, for `run.lock` and the helper's stop event, and its path,
/// for starting the server helper.
pub const Program = struct {
    pid: u32,
    path: []const u8,

    pub fn current(io: std.Io, allocator: std.mem.Allocator) !Program {
        return .{ .pid = win.currentPid(), .path = try std.process.executablePathAlloc(io, allocator) };
    }
};

/// The newest 8 processes opened by ID; putting a 9th forgets the oldest and returns its handle to close.
pub const OpenedSet = struct {
    /// Oldest first.
    items: [8]Item = undefined,
    count: usize = 0,

    const Item = struct { pid: u32, handle: std.os.windows.HANDLE };

    /// Remembers `handle` for `pid`. Returns the handle that is no longer kept, for the caller to
    /// close: the one `pid` had, or the oldest's when the set was full.
    pub fn put(self: *OpenedSet, pid: u32, handle: std.os.windows.HANDLE) ?std.os.windows.HANDLE {
        for (self.items[0..self.count]) |*one| if (one.pid == pid) {
            const old = one.handle;
            one.handle = handle;
            return old;
        };
        var dropped: ?std.os.windows.HANDLE = null;
        if (self.count == self.items.len) {
            dropped = self.items[0].handle;
            std.mem.copyForwards(Item, self.items[0 .. self.count - 1], self.items[1..self.count]);
            self.count -= 1;
        }
        self.items[self.count] = .{ .pid = pid, .handle = handle };
        self.count += 1;
        return dropped;
    }

    pub fn get(self: *const OpenedSet, pid: u32) ?std.os.windows.HANDLE {
        for (self.items[0..self.count]) |one| if (one.pid == pid) return one.handle;
        return null;
    }
};

/// Windows itself.
pub const Real = struct {
    io: std.Io,
    /// Processes opened by ID, kept open so their exit codes can still be read once they end.
    /// Used by the window's 2-second facts and by the run task at once: `lock` guards every use,
    /// and a handle is used only while it is held, so no other thread can close it meanwhile.
    opened: OpenedSet = .{},
    lock: std.Io.Mutex = .init,
    /// The thread `repeat` started, and the flag that stops it. `repeat_lock` guards the thread, and
    /// is held while it is joined, so a second `stopRepeat` waits for the first.
    repeater: ?std.Thread = null,
    stop_repeater: std.atomic.Value(bool) = .init(false),
    repeat_lock: std.Io.Mutex = .init,

    pub fn system(self: *Real) System {
        return .{ .context = self, .vtable = &vtable };
    }

    const vtable: System.VTable = .{
        .processes = processes,
        .portUser = portUser,
        .accepts = accepts,
        .createEvent = createEvent,
        .signalEvent = signalEvent,
        .startHelper = startHelper,
        .exitCode = exitCode,
        .terminate = terminate,
        .runAsAdmin = runAsAdmin,
        .openFolder = openFolder,
        .openUrl = openUrl,
        .readKey = readKey,
        .now = now,
        .unixNow = unixNow,
        .localTime = localTime,
        .sleep = sleep,
        .registryStrings = registryStrings,
        .drives = drives,
        .onPath = onPath,
        .pathMatches = pathMatches,
        .smartAppControl = smartAppControl,
        .fileUsers = fileUsers,
        .fileVersion = fileVersion,
        .repeat = repeat,
        .stopRepeat = stopRepeat,
    };

    fn from(context: ?*anyopaque) *Real {
        return @ptrCast(@alignCast(context.?));
    }

    fn processes(_: ?*anyopaque, allocator: std.mem.Allocator) anyerror![]win.Process {
        return win.processes(allocator);
    }

    fn portUser(_: ?*anyopaque, allocator: std.mem.Allocator, protocol: win.Protocol, port: u16) anyerror!?u32 {
        return win.portUser(allocator, protocol, port);
    }

    fn accepts(context: ?*anyopaque, port: u16) bool {
        const io = from(context).io;
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
        const stream = address.connect(io, .{ .mode = .stream }) catch return false;
        stream.close(io);
        return true;
    }

    fn createEvent(_: ?*anyopaque, allocator: std.mem.Allocator, name: []const u8) anyerror!void {
        // Kept open until ZZZPSTools ends.
        _ = try win.createEvent(allocator, name);
    }

    fn signalEvent(_: ?*anyopaque, allocator: std.mem.Allocator, name: []const u8) bool {
        return win.signalEvent(allocator, name) catch false;
    }

    fn startHelper(context: ?*anyopaque, allocator: std.mem.Allocator, argv: []const []const u8, cwd: []const u8, window: win.Window) anyerror!u32 {
        const self = from(context);
        const started = try win.startInConsole(allocator, argv, cwd, window, "ZZZPSTools: servers");
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        self.remember(started.pid, started.handle);
        return started.pid;
    }

    /// With `lock` held.
    fn remember(self: *Real, pid: u32, handle: std.os.windows.HANDLE) void {
        if (self.opened.put(pid, handle)) |forgotten| win.close(forgotten);
    }

    /// With `lock` held; the handle is good until it is released.
    fn handleOf(self: *Real, pid: u32) ?std.os.windows.HANDLE {
        if (self.opened.get(pid)) |handle| return handle;
        const handle = win.openProcess(pid) orelse return null;
        self.remember(pid, handle);
        return handle;
    }

    fn exitCode(context: ?*anyopaque, pid: u32) ?u32 {
        const self = from(context);
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        // A process that can't be opened has ended.
        const handle = self.handleOf(pid) orelse return 0;
        return win.exitCode(handle);
    }

    fn terminate(context: ?*anyopaque, pid: u32) void {
        const self = from(context);
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        const handle = self.handleOf(pid) orelse return;
        win.terminate(handle);
    }

    fn runAsAdmin(_: ?*anyopaque, allocator: std.mem.Allocator, exe: []const u8, cwd: []const u8) anyerror!win.Elevation {
        return win.runAsAdmin(allocator, exe, cwd);
    }

    fn openFolder(_: ?*anyopaque, allocator: std.mem.Allocator, folder: []const u8, select: ?[]const u8) void {
        win.openFolder(allocator, folder, select) catch {};
    }

    fn openUrl(_: ?*anyopaque, allocator: std.mem.Allocator, url: []const u8) void {
        win.openUrl(allocator, url) catch {};
    }

    fn readKey(_: ?*anyopaque, ms: u32) ?u8 {
        return win.readKey(std.Io.File.stdin().handle, ms);
    }

    fn now(context: ?*anyopaque) i64 {
        return std.Io.Timestamp.now(from(context).io, .awake).toMilliseconds();
    }

    fn unixNow(context: ?*anyopaque) i64 {
        return std.Io.Timestamp.now(from(context).io, .real).toSeconds();
    }

    fn localTime(_: ?*anyopaque, unix_seconds: i64) log.Time {
        return win.localTime(unix_seconds);
    }

    fn sleep(context: ?*anyopaque, ms: u32) void {
        from(context).io.sleep(.fromMilliseconds(ms), .awake) catch {};
    }

    fn registryStrings(_: ?*anyopaque, allocator: std.mem.Allocator, key: []const u8, value: []const u8) anyerror![]const []const u8 {
        return win.registryStrings(allocator, key, value);
    }

    fn drives(_: ?*anyopaque, allocator: std.mem.Allocator) anyerror![]const u8 {
        return win.driveLetters(allocator);
    }

    fn onPath(_: ?*anyopaque, allocator: std.mem.Allocator, name: []const u8) bool {
        return win.onPath(allocator, name);
    }

    fn pathMatches(_: ?*anyopaque, allocator: std.mem.Allocator, name: []const u8) anyerror![]const []const u8 {
        return win.pathMatches(allocator, name);
    }

    fn smartAppControl(_: ?*anyopaque) win.SmartAppControl {
        return win.smartAppControl();
    }

    fn fileUsers(_: ?*anyopaque, allocator: std.mem.Allocator, path: []const u8) anyerror![]u32 {
        return win.fileUsers(allocator, path);
    }

    fn fileVersion(_: ?*anyopaque, allocator: std.mem.Allocator, path: []const u8) anyerror![]const u8 {
        return win.fileVersion(allocator, path);
    }

    fn repeat(context: ?*anyopaque, job: Job, ms: u32) anyerror!void {
        const self = from(context);
        self.repeat_lock.lockUncancelable(self.io);
        defer self.repeat_lock.unlock(self.io);
        if (self.repeater != null) return error.AlreadyRepeating;
        self.stop_repeater.store(false, .release);
        self.repeater = try std.Thread.spawn(.{}, repeating, .{ self, job, ms });
    }

    fn repeating(self: *Real, job: Job, ms: u32) void {
        while (true) {
            self.io.sleep(.fromMilliseconds(ms), .awake) catch {};
            if (self.stop_repeater.load(.acquire)) return;
            job.call(job.context);
        }
    }

    fn stopRepeat(context: ?*anyopaque) void {
        const self = from(context);
        self.repeat_lock.lockUncancelable(self.io);
        defer self.repeat_lock.unlock(self.io);
        const thread = self.repeater orelse return;
        self.stop_repeater.store(true, .release);
        thread.join();
        self.repeater = null;
    }
};

test "the fake system plays out a session in time" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var fake: @import("testing.zig").FakeSystem = .{};
    const system = fake.system();
    const helper = try system.startHelper(allocator, &.{"ZZZPSTools.exe"}, "C:\\ZZZPSTools", .hidden);
    try std.testing.expect(!system.accepts(12401));
    system.sleep(600);
    try std.testing.expect(system.accepts(12401));
    try std.testing.expectEqual(win.Elevation.started, try system.runAsAdmin(allocator, "remielle.exe", "C:\\Games\\ZZZ"));
    try std.testing.expect(!win.anyNamed(try system.processes(allocator), "ZenlessZoneZeroBeta.exe"));
    system.sleep(5000);
    try std.testing.expect(win.anyNamed(try system.processes(allocator), "ZenlessZoneZeroBeta.exe"));
    try std.testing.expect(system.signalEvent(allocator, "Local\\ZZZPSTools-stop-100"));
    try std.testing.expectEqual(@as(?u32, null), system.exitCode(helper));
    system.sleep(200);
    try std.testing.expectEqual(@as(?u32, 0), system.exitCode(helper));
}

test "the fake system's local time is its wall clock plus its offset" {
    var fake: @import("testing.zig").FakeSystem = .{};
    const system = fake.system();
    try std.testing.expectEqual(log.Time{ .year = 2026, .month = 10, .day = 22, .hour = 14, .minute = 45, .second = 10 }, system.localTime(system.unixNow()));
    fake.clock += 2000;
    try std.testing.expectEqual(log.Time{ .year = 2026, .month = 10, .day = 22, .hour = 14, .minute = 45, .second = 12 }, system.localTime(system.unixNow()));
}

test "the real system sees this program, and a port that nothing uses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var real: Real = .{ .io = std.testing.io };
    const system = real.system();
    const list = try system.processes(arena.allocator());
    try std.testing.expect(list.len > 1);
    // Port 1 is reserved and never used on Windows.
    try std.testing.expect(!system.accepts(1));
    try std.testing.expectEqual(@as(?u32, null), try system.portUser(arena.allocator(), .tcp, 1));
    const any_port: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try any_port.listen(std.testing.io, .{});
    defer server.deinit(std.testing.io);
    try std.testing.expect(system.accepts(server.socket.address.getPort()));
    const before = system.now();
    system.sleep(20);
    try std.testing.expect(system.now() >= before + 15);
    // The wall clock is after 2023, and its local time is a real date.
    try std.testing.expect(system.unixNow() > 1_700_000_000);
    try std.testing.expect(system.localTime(system.unixNow()).year >= 2023);
}

test "the opened set keeps the newest eight" {
    var set: OpenedSet = .{};
    const fake = struct {
        fn handle(n: usize) std.os.windows.HANDLE {
            return @ptrFromInt(n * 16);
        }
    }.handle;
    var pid: u32 = 1;
    while (pid <= 8) : (pid += 1) try std.testing.expectEqual(@as(?std.os.windows.HANDLE, null), set.put(pid, fake(pid)));
    // The ninth forgets the oldest and hands its handle back to close.
    try std.testing.expectEqual(@as(?std.os.windows.HANDLE, fake(1)), set.put(9, fake(9)));
    try std.testing.expectEqual(@as(?std.os.windows.HANDLE, null), set.get(1));
    try std.testing.expectEqual(@as(?std.os.windows.HANDLE, fake(9)), set.get(9));
    try std.testing.expectEqual(@as(?std.os.windows.HANDLE, fake(2)), set.get(2));
    // A pid put again replaces its handle and returns the old one; nothing else is forgotten.
    try std.testing.expectEqual(@as(?std.os.windows.HANDLE, fake(5)), set.put(5, fake(55)));
    try std.testing.expectEqual(@as(?std.os.windows.HANDLE, fake(55)), set.get(5));
    try std.testing.expectEqual(@as(?std.os.windows.HANDLE, fake(2)), set.get(2));
}

test "the real system calls a job again and again until it's stopped" {
    const Counter = struct {
        count: std.atomic.Value(u32) = .init(0),

        fn add(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            _ = self.count.fetchAdd(1, .release);
        }
    };
    var counter: Counter = .{};
    var real: Real = .{ .io = std.testing.io };
    const system = real.system();
    const job: Job = .{ .context = &counter, .call = Counter.add };
    try system.repeat(job, 5);
    defer system.stopRepeat();
    try std.testing.expectError(error.AlreadyRepeating, system.repeat(job, 5));
    // Up to 5 seconds for three calls, so a slow machine doesn't fail it.
    var waited: u32 = 0;
    while (counter.count.load(.acquire) < 3 and waited < 5000) : (waited += 5) system.sleep(5);
    try std.testing.expect(counter.count.load(.acquire) >= 3);
    system.stopRepeat();
    const stopped_at = counter.count.load(.acquire);
    system.sleep(30);
    try std.testing.expectEqual(stopped_at, counter.count.load(.acquire));
    system.stopRepeat(); // harmless
    try system.repeat(job, 5); // and it can start again
    system.stopRepeat();
}

test "the fake system runs a job and its moments as its clock moves" {
    const Notes = struct {
        fake: *@import("testing.zig").FakeSystem,
        seen: [8]i64 = undefined,
        count: usize = 0,

        fn note(self: *@This()) void {
            self.seen[self.count] = self.fake.clock;
            self.count += 1;
        }

        fn job(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.note();
        }

        fn moment(context: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.note();
        }
    };
    var fake: @import("testing.zig").FakeSystem = .{};
    var notes: Notes = .{ .fake = &fake };
    fake.moments = &.{.{ .at = 150, .context = &notes, .call = Notes.moment }};
    const system = fake.system();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    _ = try system.runAsAdmin(arena.allocator(), "remielle.exe", "C:\\Games\\ZZZ");
    try system.repeat(.{ .context = &notes, .call = Notes.job }, 100);
    try std.testing.expectError(error.AlreadyRepeating, system.repeat(.{ .context = &notes, .call = Notes.job }, 100));
    try std.testing.expectEqual(@as(?u8, null), system.readKey(250));
    system.sleep(100);
    try std.testing.expectEqualSlices(i64, &.{ 100, 150, 200, 300 }, notes.seen[0..notes.count]);
    try std.testing.expectEqual(@as(i64, 350), system.now());
    system.stopRepeat();
    system.sleep(500);
    try std.testing.expectEqual(@as(usize, 4), notes.count);
}

test "the fake system says who has a file open: the game inside its spans, and always the others" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var path_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer path_arena.deinit();
    const a = arena.allocator();
    const FakeSystem = @import("testing.zig").FakeSystem;
    var fake: FakeSystem = .{ .audio_open = &.{.{ .from = 6_000, .to = 8_000 }}, .other_users = &.{77} };
    const system = fake.system();
    _ = try system.runAsAdmin(a, "remielle.exe", "C:\\Games\\ZZZ");
    const audio = "C:\\Game\\Persistent\\Audio\\Full\\Windows\\sfx.pck";
    system.sleep(5_000); // the game runs, its audio isn't open yet
    try std.testing.expectEqualSlices(u32, &.{77}, try system.fileUsers(a, audio));
    // The allocator the path was given with is reset; the fake still has it.
    const asked = try path_arena.allocator().dupe(u8, audio);
    _ = try system.fileUsers(path_arena.allocator(), asked);
    _ = path_arena.reset(.free_all);
    try std.testing.expectEqualStrings(audio, fake.looked_at);
    system.sleep(1_500);
    try std.testing.expectEqualSlices(u32, &.{ 77, FakeSystem.game_pid }, try system.fileUsers(a, audio));
    // Not an audio path.
    try std.testing.expectEqualSlices(u32, &.{77}, try system.fileUsers(a, "C:\\Game\\config.ini"));
    system.sleep(1_500);
    try std.testing.expectEqualSlices(u32, &.{77}, try system.fileUsers(a, audio));
    fake.file_users_fail = true;
    try std.testing.expectError(error.SystemResources, system.fileUsers(a, audio));
}
