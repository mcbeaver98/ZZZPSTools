//! The window's background check (gui-design spec 13): what the window doesn't have yet, got on a thread
//! of its own, once when the window opens (`gamecheck.run`: nanoka's lists when none are kept with the
//! rotations' dates, then the rotations' details and the pictures) and once more after each Setup or
//! Update in it (`gamecheck.runPictures`: that task read the lists). It waits for something to be set up
//! and gives way to any task. No Windows code here.

const std = @import("std");
const events_mod = @import("../events.zig");
const gamecheck = @import("../gamecheck.zig");
const log_mod = @import("../log.zig");
const net_mod = @import("../net.zig");
const state_mod = @import("../state.zig");
const checks = @import("checks.zig");
const taskstate = @import("taskstate.zig");
const updatescreen = @import("updatescreen.zig");
const worker = @import("worker.zig");

/// Its section of the log: the heading's name, and what it says was typed.
const log_name = "names and pictures";
const log_typed = "Names and pictures (window, in the background)";

/// Whether the background check should start now: set up, no task running, not running already, and not
/// settled. The first launch needs no rule of its own: before its setup nothing is set up, and while it
/// runs a task does, so the check starts once that setup has ended.
pub fn due(set_up: bool, task_running: bool, running: bool, settled: bool) bool {
    return set_up and !task_running and !running and !settled;
}

/// Whether a window task named `task_name` brings the check back once it has ended, however it ended: a
/// setup or update reads only the names, and may have made a build active whose rotations and pictures
/// the window doesn't have yet.
pub fn looksAgainAfter(task_name: []const u8) bool {
    for ([_][]const u8{ "setup", "setup.first", "update" }) |name| {
        if (std.mem.eql(u8, name, task_name)) return true;
    }
    return false;
}

/// Where its lines go: the Activity strip and the page (as a task's lines go), and its log section.
/// The call writes them to the Activity and the page; the check writes its log section itself.
pub const Say = struct { context: *anyopaque, call: *const fn (*anyopaque, events_mod.Level, []const u8) void };

/// What a run gets: `all` when the window opens (nanoka's lists when none are kept, then the rotations
/// and pictures); `pictures` once a Setup or Update in the window has read the lists itself, so they
/// aren't read (and their line said) again right after it.
pub const Part = enum(u8) { all, pictures };

/// The check itself, `.when_missing`: `gamecheck.run` or `gamecheck.runPictures`.
pub fn runCheck(ctx: gamecheck.Context, lists: gamecheck.Lists, part: Part) gamecheck.Outcome {
    return switch (part) {
        .all => gamecheck.run(ctx, lists),
        .pictures => gamecheck.runPictures(ctx, lists),
    };
}

/// One check when the window opens, and one after each Setup or Update in it. The window's thread calls
/// every method; the check's thread only ends with `finish`.
pub const StartCheck = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// The check itself; tests swap it.
    run: *const fn (gamecheck.Context, gamecheck.Lists, Part) gamecheck.Outcome = runCheck,
    /// The check on a thread of its own, until it's joined. The window's thread only.
    current: ?*Run = null,
    /// Its own Stop (`gamecheck.Pictures.stop`): `pause` and `deinit` set it, `start` clears it.
    stop: std.atomic.Value(bool) = .init(false),
    /// Guards `running`, `settled`, `again` and `part`.
    mutex: std.Io.Mutex = .init,
    running: bool = false,
    /// Not again until `lookAgain`.
    settled: bool = false,
    /// `lookAgain` came while a check ran (paused by the task that has just ended): that one doesn't
    /// settle it, even when it ends by itself, so another runs after it.
    again: bool = false,
    /// What the next run gets: `pictures` from the first `lookAgain` on.
    part: Part = .all,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) StartCheck {
        return .{ .gpa = gpa, .io = io };
    }

    /// On a thread of its own (or at once, for tests), with its own arena and network failure slot, `.when_missing`,
    /// getting what `part` says. False when it runs already or is settled. An error when there's no memory or no thread for it; it's
    /// settled then, so it isn't tried again at every tick.
    pub fn start(self: *StartCheck, how: checks.Checks.How, base: worker.Base, say: Say) !bool {
        const part = part: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.running or self.settled) return false;
            self.running = true;
            break :part self.part;
        };
        // An earlier (paused) check's thread has finished, or is about to.
        self.joinRun();
        self.stop.store(false, .release);
        const run = self.gpa.create(Run) catch |err| {
            self.finish(true);
            return err;
        };
        run.* = .{ .check = self, .base = base, .say = say, .part = part };
        switch (how) {
            .now => {
                run.main();
                self.gpa.destroy(run);
            },
            .thread => {
                run.thread = std.Thread.spawn(.{}, Run.main, .{run}) catch |err| {
                    self.gpa.destroy(run);
                    self.finish(true);
                    return err;
                };
                self.current = run;
            },
        }
        return true;
    }

    /// A task has started: the check ends before its next request, and starts again when no task runs.
    pub fn pause(self: *StartCheck) void {
        self.stop.store(true, .release);
    }

    /// A Setup or Update in the window has ended (`looksAgainAfter`): the check runs once more, at the
    /// next tick with no task running, for the rotations and pictures only (that task read the lists).
    pub fn lookAgain(self: *StartCheck) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.settled = false;
        self.part = .pictures;
        if (self.running) self.again = true;
    }

    pub fn busy(self: *StartCheck) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.running;
    }

    pub fn isSettled(self: *StartCheck) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.settled;
    }

    /// Stops it and waits for its thread.
    pub fn deinit(self: *StartCheck) void {
        self.pause();
        self.joinRun();
    }

    /// Waits for the check's thread, if there is one. The window's thread only.
    fn joinRun(self: *StartCheck) void {
        const run = self.current orelse return;
        if (run.thread) |thread| thread.join();
        self.gpa.destroy(run);
        self.current = null;
    }

    /// The check has ended. One that ended by itself (done, a site out of reach, pictures that couldn't
    /// be saved, a task's Stop) settles it, unless `lookAgain` came while it ran; one `pause` ended
    /// starts again when no task runs.
    fn finish(self: *StartCheck, by_itself: bool) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.running = false;
        if (by_itself and !self.again) self.settled = true;
        self.again = false;
    }
};

/// One check: its own arena, network failure slot and log section, and what it was started with.
const Run = struct {
    check: *StartCheck,
    base: worker.Base,
    say: Say,
    part: Part,
    failure: ?net_mod.Failure = null,
    thread: ?std.Thread = null,
    /// Its section of the log, opened with its heading at its first line or note; the ZZZPSTools
    /// folder is open while it is.
    log: ?log_mod.Log = null,
    root: ?std.Io.Dir = null,
    log_tried: bool = false,
    /// Zift's output, which it never has.
    discard: std.Io.Writer.Discarding = .init(&.{}),

    fn main(self: *Run) void {
        const check = self.check;
        const io = self.base.io;
        var arena = std.heap.ArenaAllocator.init(check.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var net = self.base.net;
        // Its requests go to its own log section (`gamecheck.run` notes them with its events), and
        // their failures to its own slot, never a task's.
        net.notes = null;
        net.failure = &self.failure;
        const said = self.events();
        const source = activeSource(a, self.base) catch |err| none: {
            said.note("names and pictures: the active build: {s}", .{@errorName(err)});
            break :none null;
        };
        const outcome = check.run(.{
            .allocator = a,
            .io = io,
            .net = net,
            .events = said,
            .root = self.base.layout.root,
            .source = source,
            .now = self.base.now(io),
            .pictures = .{ .gpa = check.gpa, .shrink = self.base.shrink, .stop = &check.stop },
        }, .when_missing, self.part);
        if (self.log) |*section| section.finish(taskstate.endLine(a, log_name, if (outcome.stopped) error.Interrupted else null, outcome.stopped) catch log_name ++ " ended");
        if (self.root) |dir| dir.close(io);
        // Only a pause stops it short of settling: a task's Stop (zift's flag) doesn't set its own.
        check.finish(!(outcome.stopped and check.stop.load(.acquire)));
    }

    fn events(self: *Run) events_mod.Events {
        // A look's events: they refuse any question, and the check asks none.
        var said = updatescreen.quiet(&self.discard.writer);
        said.context = self;
        said.vtable = &vtable;
        return said;
    }

    fn from(context: ?*anyopaque) *Run {
        return @ptrCast(@alignCast(context.?));
    }

    const vtable: events_mod.Events.VTable = .{ .message = message, .progress = progress, .progressDone = progressDone, .detail = detail, .startFreshLog = startFreshLog };

    /// To the Activity and the page, and its log section.
    fn message(context: ?*anyopaque, level: events_mod.Level, text: []const u8) void {
        const self = from(context);
        if (self.logSection()) |section| section.line(@tagName(level), text);
        self.say.call(self.say.context, level, text);
    }

    /// Nothing shows its progress: it isn't a task.
    fn progress(_: ?*anyopaque, _: []const u8, _: u64, _: u64, _: events_mod.Unit) void {}

    fn progressDone(_: ?*anyopaque) void {}

    /// Its log section only.
    fn detail(context: ?*anyopaque, text: []const u8) void {
        const self = from(context);
        if (self.logSection()) |section| section.line("detail", text);
    }

    /// It takes no run.lock, so its section is added to the log as a look-only command's is.
    fn startFreshLog(_: ?*anyopaque) void {}

    /// Its log section, opened with its heading the first time; null when the folder can't be opened.
    fn logSection(self: *Run) ?*log_mod.Log {
        if (!self.log_tried) {
            self.log_tried = true;
            const base = self.base;
            const dir = std.Io.Dir.cwd().openDir(base.io, base.layout.root, .{}) catch return null;
            self.root = dir;
            self.log = log_mod.Log.open(self.check.gpa, base.io, dir, .add, base.clock);
            self.log.?.heading(log_name, log_typed, base.version, base.windows, base.layout.root);
        }
        return if (self.log) |*section| section else null;
    }
};

/// The active build's server source folder, as state.zon names it; null with nothing set up.
fn activeSource(allocator: std.mem.Allocator, base: worker.Base) !?[]const u8 {
    var root = try std.Io.Dir.cwd().openDir(base.io, base.layout.root, .{});
    defer root.close(base.io);
    const current = try state_mod.load(allocator, base.io, root);
    const active = current.active orelse return null;
    return try base.layout.serverSource(allocator, base.io, active.selection);
}

// ---------------------------------------------------------------------------------------------
// Tests

test "the background check waits for setup and tasks, and runs once until it's brought back" {
    // Set up, no task (the first launch's included, once its setup has ended): now.
    try std.testing.expect(due(true, false, false, false));
    // Nothing set up, a task, one running, or settled: not now.
    try std.testing.expect(!due(false, false, false, false));
    try std.testing.expect(!due(true, true, false, false));
    try std.testing.expect(!due(true, false, true, false));
    try std.testing.expect(!due(true, false, false, true));
}

test "a setup or update in the window brings the background check back, however it ended; other tasks don't" {
    for ([_][]const u8{ "setup", "setup.first", "update" }) |name| try std.testing.expect(looksAgainAfter(name));
    for ([_][]const u8{ "rollback", "verify", "clean", "import-save", "liveaudio.delete", "t" }) |name| {
        try std.testing.expect(!looksAgainAfter(name));
    }
}

test "brought back while one runs, the check that runs doesn't settle it, and the next one does" {
    var check: StartCheck = .init(std.testing.allocator, std.testing.io);
    // When the window opens, the lists too; brought back after a Setup or Update, the pictures only.
    try std.testing.expectEqual(Part.all, check.part);
    check.settled = true;
    check.lookAgain();
    try std.testing.expect(!check.isSettled());
    try std.testing.expectEqual(Part.pictures, check.part);
    // It started, then a Setup paused it and ended while it still ran; it ended by itself all the same.
    check.running = true;
    check.lookAgain();
    check.finish(true);
    try std.testing.expect(!check.isSettled());
    try std.testing.expect(!check.busy());
    // The run after it settles it.
    check.running = true;
    check.finish(true);
    try std.testing.expect(check.isSettled());
    // A pause never does.
    check.lookAgain();
    check.running = true;
    check.finish(false);
    try std.testing.expect(!check.isSettled());
}
