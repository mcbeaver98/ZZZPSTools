//! The window's update checks (gui-design spec 5, 9 and 10): when one runs, the check the window
//! keeps, and the reminder and the dot drawn from it. A check is `updatescreen.check` on a thread
//! of its own, with its own arena and network failure slot; it saves state.zon only through the
//! worker's gate, so never while a window task runs. No Windows code here.

const std = @import("std");
const catalog = @import("../catalog.zig");
const net_mod = @import("../net.zig");
const setup = @import("../setup.zig");
const status = @import("../status.zig");
const menu = @import("menu.zig");
const setupscreen = @import("setupscreen.zig");
const updatescreen = @import("updatescreen.zig");
const worker = @import("worker.zig");

/// Background checks run at launch, then this often (seconds).
pub const every_s = 4 * 60 * 60;
/// After a check that couldn't reach the sites.
pub const retry_s = 30 * 60;
/// The Update screen reuses a check this young.
pub const fresh_s = 10 * 60;

/// Rows whose end can change what's installed, so the kept check is stale after them.
pub fn changesInstall(task_name: []const u8) bool {
    for ([_][]const u8{ "update", "rollback", "setup", "setup.first" }) |name| {
        if (std.mem.eql(u8, name, task_name)) return true;
    }
    return false;
}

/// Whether a background check should start now (Unix seconds): at launch, `every_s` after the
/// last one started, `retry_s` after one that couldn't reach the sites, and at once when what's
/// installed may have changed (`stale`). Never with Show new updates off, during the first
/// launch, or while a task runs (`busy`).
pub fn due(last_start: ?i64, last_problem: bool, stale: bool, now: i64, show_updates: bool, first_launch: bool, busy: bool) bool {
    if (!show_updates or first_launch or busy) return false;
    const started = last_start orelse return true;
    if (stale) return true;
    const wait: i64 = if (last_problem) retry_s else every_s;
    return now - started >= wait;
}

/// The reminder's words and the dot, from the kept news: an update stopped part-way, then one
/// available, then (with Updates for other servers on) another server's. Closing the reminder
/// leaves the dot. Neither with Show new updates off or while a task runs (`busy`).
pub fn notice(news: ?updatescreen.News, show_updates: bool, other_updates: bool, closed: bool, busy: bool) menu.Notice {
    if (!show_updates or busy) return .{};
    const found = news orelse return .{};
    const text: []const u8 = if (found.partway)
        "An update stopped part-way."
    else if (found.available)
        "An update is available."
    else if (found.newer_release != null)
        "A new version of ZZZPSTools is available."
    else if (!other_updates)
        return .{}
    else if (found.other) |other|
        otherText(other) orelse return .{}
    else
        return .{};
    return .{ .reminder = if (closed) null else text, .dot = true };
}

/// "<server> has an update available.", for each server there is.
fn otherText(name: []const u8) ?[]const u8 {
    inline for (@typeInfo(catalog.Source).@"enum".field_names) |field| {
        const server = comptime setupscreen.sourceName(@field(catalog.Source, field));
        if (std.mem.eql(u8, name, server)) return server ++ " has an update available.";
    }
    return null;
}

/// What a check found, copied into memory of its own.
const Kept = struct {
    arena: std.heap.ArenaAllocator,
    found: updatescreen.Found,
    /// When its check started (Unix seconds).
    at: i64,

    fn create(gpa: std.mem.Allocator, found: updatescreen.Found, at: i64) !*Kept {
        const self = try gpa.create(Kept);
        self.* = .{ .arena = .init(gpa), .found = undefined, .at = at };
        self.found = copyFound(self.arena.allocator(), found) catch |err| {
            self.destroy();
            return err;
        };
        return self;
    }

    fn destroy(self: *Kept) void {
        const gpa = self.arena.child_allocator;
        self.arena.deinit();
        gpa.destroy(self);
    }
};

fn copyFound(allocator: std.mem.Allocator, found: updatescreen.Found) !updatescreen.Found {
    const news = found.worded.news;
    return .{
        .worded = .{
            .screen = try allocator.dupe(u8, found.worded.screen),
            .others = try allocator.dupe(u8, found.worded.others),
            .news = .{
                .available = news.available,
                .partway = news.partway,
                .other = if (news.other) |text| try allocator.dupe(u8, text) else null,
                .newer_release = if (news.newer_release) |text| try allocator.dupe(u8, text) else null,
                .installable = news.installable,
            },
        },
        .build = try allocator.dupe(u8, found.build),
        .checked_at = found.checked_at,
        .problem = found.problem,
    };
}

/// One check at a time, and the latest one's result. The window's thread calls every method; a
/// check's thread only ends with `finish`. The mutex is never held while calling the worker.
pub const Checks = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// The check itself; tests swap it.
    run: *const fn (ctx: setup.Context, version: []const u8, gate: ?status.Gate) anyerror!updatescreen.Found = updatescreen.check,
    /// The check on a thread of its own, until it's joined. The window's thread only.
    current: ?*Run = null,
    /// Guards every field below.
    mutex: std.Io.Mutex = .init,
    /// The latest check's result.
    kept: ?*Kept = null,
    running: bool = false,
    /// A check has ended since the window last told the page.
    ended: bool = false,
    /// What's installed may have changed since the kept check: the next one is due at once.
    stale: bool = false,
    /// Counts the times it went stale, so a check that started before then doesn't clear it.
    generation: u32 = 0,
    /// When the latest check started (Unix seconds), and whether it couldn't reach the sites.
    last_start: ?i64 = null,
    last_problem: bool = false,
    /// The reminder was closed: it stays hidden until the next launch.
    closed: bool = false,

    /// On a thread of its own (the window), or at once on the caller's (tests).
    pub const How = enum { thread, now };

    /// What the Update screen shows of the kept check, copied.
    pub const Seen = struct {
        /// When the kept check's version list was fetched; 0 with none.
        checked_at: i64 = 0,
        running: bool,
        screen: ?[]const u8 = null,
        others: ?[]const u8 = null,
    };

    pub fn init(gpa: std.mem.Allocator, io: std.Io) Checks {
        return .{ .gpa = gpa, .io = io };
    }

    /// Waits for a check's thread, then frees the kept check.
    pub fn deinit(self: *Checks) void {
        self.joinRun();
        if (self.kept) |kept| kept.destroy();
        self.kept = null;
    }

    /// Starts a check with `base`'s version and `gate`, unless one runs (false then). On a thread,
    /// `wake` is called when it's done; `announce` then tells the window.
    pub fn start(self: *Checks, how: How, base: worker.Base, gate: status.Gate, wake: worker.Outbox.Wake) !bool {
        const now = base.now(base.io);
        const generation = begun: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.running) return false;
            self.running = true;
            self.last_start = now;
            break :begun self.generation;
        };
        // An earlier check's thread has finished, or is about to.
        self.joinRun();
        const run = self.gpa.create(Run) catch |err| {
            self.abandon();
            return err;
        };
        run.* = .{ .checks = self, .base = base, .gate = gate, .wake = wake, .generation = generation, .started = now };
        switch (how) {
            .now => {
                run.main();
                self.gpa.destroy(run);
            },
            .thread => {
                run.thread = std.Thread.spawn(.{}, Run.main, .{run}) catch |err| {
                    self.gpa.destroy(run);
                    self.abandon();
                    return err;
                };
                self.current = run;
            },
        }
        return true;
    }

    /// True once for each time checks have ended since the last call; a finished thread is joined.
    pub fn announce(self: *Checks) bool {
        const finished = told: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (!self.ended) return false;
            self.ended = false;
            // A check running now is a newer one: `start` joined the one that ended.
            break :told !self.running;
        };
        if (finished) self.joinRun();
        return true;
    }

    pub fn busy(self: *Checks) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.running;
    }

    /// What's installed may have changed: the kept check no longer counts for the Update screen,
    /// and the next background check is due at once.
    pub fn markStale(self: *Checks) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.stale = true;
        self.generation +%= 1;
    }

    /// The reminder's close button: hidden until the next launch.
    pub fn closeReminder(self: *Checks) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.closed = true;
    }

    /// `due`, with what's kept here; never while a check runs.
    pub fn dueNow(self: *Checks, now: i64, show_updates: bool, first_launch: bool, task_running: bool) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.running) return false;
        return due(self.last_start, self.last_problem, self.stale, now, show_updates, first_launch, task_running);
    }

    /// `notice`, from the kept check's news. Its words are the program's own, not the kept check's.
    /// Nothing while the kept check is stale: what's installed has moved past it, and the check
    /// that says what's new now is due at once (or the notice is hidden anyway).
    pub fn noticeNow(self: *Checks, show_updates: bool, other_updates: bool, task_running: bool) menu.Notice {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stale) return .{};
        const news: ?updatescreen.News = if (self.kept) |kept| kept.found.worded.news else null;
        return notice(news, show_updates, other_updates, self.closed, task_running);
    }

    /// The build `build_key` names is installed now: a kept check for another one is stale (a
    /// terminal's update, say). A kept check that couldn't tell the build ("") has no news to
    /// take back, and would otherwise be checked again and again.
    pub fn noteBuild(self: *Checks, build_key: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const kept = self.kept orelse return;
        if (self.stale or kept.found.build.len == 0) return;
        if (std.mem.eql(u8, kept.found.build, build_key)) return;
        self.stale = true;
        self.generation +%= 1;
    }

    /// The kept check for the Update screen, copied into `allocator`: its screen and others only
    /// while it's younger than `fresh_s` at `now`, not stale, and for the build `build_key` names.
    pub fn seen(self: *Checks, allocator: std.mem.Allocator, now: i64, build_key: []const u8) !Seen {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const kept = self.kept orelse return .{ .running = self.running };
        var out: Seen = .{ .checked_at = kept.found.checked_at, .running = self.running };
        if (now - kept.at < fresh_s and !self.stale and std.mem.eql(u8, kept.found.build, build_key)) {
            out.screen = try allocator.dupe(u8, kept.found.worded.screen);
            out.others = try allocator.dupe(u8, kept.found.worded.others);
        }
        return out;
    }

    /// The newer ZZZPSTools release the kept check heard of, copied into `allocator`; null with
    /// none, or no memory for it.
    pub fn newerRelease(self: *Checks, allocator: std.mem.Allocator) ?[]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const kept = self.kept orelse return null;
        const version = kept.found.worded.news.newer_release orelse return null;
        return allocator.dupe(u8, version) catch null;
    }

    /// Whether ZZZPSTools can install the newer release the kept check heard of itself.
    pub fn newerInstallable(self: *Checks) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const kept = self.kept orelse return false;
        return kept.found.worded.news.installable;
    }

    /// A check that never started (no memory or no thread for it): tried again `retry_s` later.
    fn abandon(self: *Checks) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.running = false;
        self.last_problem = true;
    }

    /// Waits for the check's thread, if there is one. The window's thread only.
    fn joinRun(self: *Checks) void {
        const run = self.current orelse return;
        if (run.thread) |thread| thread.join();
        self.gpa.destroy(run);
        self.current = null;
    }

    /// A check is done: what it found is kept (null: it found nothing to keep, as with no memory or
    /// a Stop, and the last one stays, to be tried again `retry_s` later). A check kept that
    /// started after the install last changed clears `stale`; with none kept, the last one is
    /// still the one the install has moved past.
    fn finish(self: *Checks, kept: ?*Kept, generation: u32) void {
        const replaced = swap: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.running = false;
            self.ended = true;
            const fresh = kept orelse {
                self.last_problem = true;
                break :swap null;
            };
            if (generation == self.generation) self.stale = false;
            self.last_problem = fresh.found.problem;
            const before = self.kept;
            self.kept = fresh;
            break :swap before;
        };
        if (replaced) |old| old.destroy();
    }
};

/// One check: its own arena and network failure slot, and what it was started with.
const Run = struct {
    checks: *Checks,
    base: worker.Base,
    gate: status.Gate,
    wake: worker.Outbox.Wake,
    generation: u32,
    /// Unix seconds when it started.
    started: i64,
    failure: ?net_mod.Failure = null,
    thread: ?std.Thread = null,

    fn main(self: *Run) void {
        const checks = self.checks;
        var arena = std.heap.ArenaAllocator.init(checks.gpa);
        var discard: std.Io.Writer.Discarding = .init(&.{});
        var net = self.base.net;
        net.notes = null;
        net.failure = &self.failure;
        // The check's own record of the local git copies: each is updated at most once in it.
        var copies: net_mod.Copies = .{ .root = self.base.layout.root, .allocator = arena.allocator() };
        net.copies = &copies;
        const ctx: setup.Context = .{
            .allocator = arena.allocator(),
            .io = self.base.io,
            .layout = self.base.layout,
            .net = net,
            .runner = self.base.runner,
            .events = updatescreen.quiet(&discard.writer),
            .system = self.base.system,
            .program = self.base.program,
            .now = self.started,
            .free_space = self.base.free_space,
            .offered = self.base.offered,
        };
        const kept: ?*Kept = if (checks.run(ctx, self.base.version, self.gate)) |found|
            Kept.create(checks.gpa, found, self.started) catch null
        else |_|
            null;
        arena.deinit();
        checks.finish(kept, self.generation);
        self.wake.call(self.wake.context);
    }
};

// ---------------------------------------------------------------------------------------------
// Tests

fn expectNotice(reminder: ?[]const u8, dot: bool, got: menu.Notice) !void {
    if (reminder) |text| {
        try std.testing.expectEqualStrings(text, got.reminder orelse return error.TestExpectedReminder);
    } else {
        try std.testing.expect(got.reminder == null);
    }
    try std.testing.expectEqual(dot, got.dot);
}

test "background checks run at launch, every 4 hours, 30 minutes after one that failed, never during a task or the first launch" {
    const now: i64 = 1_790_622_917;
    // Never started: at launch.
    try std.testing.expect(due(null, false, false, now, true, false, false));
    // An hour after the last one, not yet; 4 hours after, again.
    try std.testing.expect(!due(now - 3600, false, false, now, true, false, false));
    try std.testing.expect(!due(now - every_s + 1, false, false, now, true, false, false));
    try std.testing.expect(due(now - every_s, false, false, now, true, false, false));
    // After one that couldn't reach the sites: 30 minutes later, not every tick.
    try std.testing.expect(!due(now - 60, true, false, now, true, false, false));
    try std.testing.expect(!due(now - 29 * 60, true, false, now, true, false, false));
    try std.testing.expect(due(now - 31 * 60, true, false, now, true, false, false));
    // What's installed changed since: at once.
    try std.testing.expect(due(now - 60, false, true, now, true, false, false));
    // Never with a task running, during the first launch, or with Show new updates off.
    try std.testing.expect(!due(null, false, true, now, true, false, true));
    try std.testing.expect(!due(null, false, true, now, true, true, false));
    try std.testing.expect(!due(null, false, true, now, false, false, false));
}

test "a newer ZZZPSTools is a reminder of its own, after server updates" {
    const tool: updatescreen.News = .{ .newer_release = "0.2.1", .installable = true };
    // Whatever Updates for other servers says.
    try expectNotice("A new version of ZZZPSTools is available.", true, notice(tool, true, false, false, false));
    try expectNotice("A new version of ZZZPSTools is available.", true, notice(.{ .newer_release = "0.2.1", .other = "Upstream remielle" }, true, true, false, false));
    try expectNotice("An update is available.", true, notice(.{ .available = true, .newer_release = "0.2.1" }, true, true, false, false));
    try expectNotice("An update stopped part-way.", true, notice(.{ .partway = true, .newer_release = "0.2.1" }, true, true, false, false));
    try expectNotice(null, false, notice(tool, false, true, false, false));
    try expectNotice(null, true, notice(tool, true, true, true, false));
}

test "the reminder says the most pressing news, and the dot stays once it's closed" {
    const all: updatescreen.News = .{ .available = true, .partway = true, .other = "Upstream remielle" };
    try expectNotice("An update stopped part-way.", true, notice(all, true, true, false, false));
    try expectNotice("An update is available.", true, notice(.{ .available = true, .other = "Upstream remielle" }, true, true, false, false));
    try expectNotice("Upstream remielle has an update available.", true, notice(.{ .other = "Upstream remielle" }, true, true, false, false));
    try expectNotice("Battle-stats has an update available.", true, notice(.{ .other = "Battle-stats" }, true, true, false, false));
    // Another server's news only with Updates for other servers on.
    try expectNotice(null, false, notice(.{ .other = "Upstream remielle" }, true, false, false, false));
    try expectNotice("An update is available.", true, notice(.{ .available = true, .other = "Upstream remielle" }, true, false, false, false));
    // Nothing new, or no check yet.
    try expectNotice(null, false, notice(.{}, true, true, false, false));
    try expectNotice(null, false, notice(null, true, true, false, false));
    // Closed: the reminder goes until the next launch; the dot stays.
    try expectNotice(null, true, notice(all, true, true, true, false));
    try expectNotice(null, true, notice(.{ .other = "Upstream remielle" }, true, true, true, false));
    // Show new updates off, or a task running: neither.
    try expectNotice(null, false, notice(all, false, true, false, false));
    try expectNotice(null, false, notice(all, true, true, false, true));
    try expectNotice(null, false, notice(all, true, true, true, true));
}

test "update, roll back and setup make the kept check stale; verify and clean don't" {
    for ([_][]const u8{ "update", "rollback", "setup", "setup.first" }) |name| {
        try std.testing.expect(changesInstall(name));
    }
    for ([_][]const u8{ "verify", "clean", "logger.on", "logger.off", "logger.file", "liveaudio.delete", "t" }) |name| {
        try std.testing.expect(!changesInstall(name));
    }
}
