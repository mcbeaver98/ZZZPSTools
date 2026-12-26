//! What the window knows, with no Windows code, so it's tested like the rest of the engine: its
//! settings, the Activity, the worker and its task, the facts the menu is drawn from, closing,
//! and the jobs only the window can do (open a file, copy, set the theme...). The window
//! (gui.zig) hands it the page's messages and its timer, sends what it posts, and runs its jobs.

const std = @import("std");
const events_mod = @import("../events.zig");
const files = @import("files.zig");
const words = @import("../words.zig");
const activity_mod = @import("activity.zig");
const changes_mod = @import("changes.zig");
const checks_mod = @import("checks.zig");
const commands = @import("commands.zig");
const log_mod = @import("../log.zig");
const menu = @import("menu.zig");
const net_mod = @import("../net.zig");
const playscreen = @import("playscreen.zig");
const settingsfile = @import("settingsfile.zig");
const selfupdate = @import("../selfupdate.zig");
const startcheck = @import("startcheck.zig");
const state_mod = @import("../state.zig");
const taskstate = @import("taskstate.zig");
const updatescreen = @import("updatescreen.zig");
const worker = @import("worker.zig");
const Activity = activity_mod.Activity;

/// Something only the window can do. `takeJobs` hands each one over with its text.
pub const Job = union(enum) {
    /// Open this file with its usual program.
    open_file: []const u8,
    /// Open this folder in File Explorer.
    open_folder: []const u8,
    /// Open a folder in File Explorer with an item in it selected (Battle logs folder).
    show: Show,
    /// Offer this battle folder for dragging out of the window (Copy or Link only), then tell the
    /// page `dropped`.
    drag: []const u8,
    /// Open this address in the usual browser.
    open_url: []const u8,
    /// Put this text on the clipboard.
    copy: []const u8,
    /// Draw the title bar and the background dark (true) or light.
    theme: bool,
    /// A question is waiting: flash the taskbar button, unless the window is in front.
    flash,
    /// Show Windows' file or folder picker for a question, then tell `App.browsed`.
    browse: Browse,
    /// Load the page again.
    reload,
    /// Remember where the window is, then close it.
    close,
};

/// Browse…: what the picker is opened for. The filter's texts are owned like the other jobs'.
pub const Browse = struct { question: i64, folder: bool, filter: files.Filter };

/// A folder to open with `item` (a path in it) selected, or nothing selected when null. Its texts
/// are owned like the other jobs'.
pub const Show = struct { folder: []const u8, item: ?[]const u8 };

/// What a click on X does now.
pub const Close = enum {
    /// Close the window.
    close,
    /// Keep it open: the page shows the close box, or the task is stopping and the `close` job
    /// comes when it has ended.
    ask,
};

/// What other threads reach (the task's thread, through the worker's hooks), on the heap so
/// `App` itself can be moved.
pub const Shared = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    outbox: *worker.Outbox,
    activity: Activity,
    worker: worker.Worker,
    /// The update checks; a check's thread reaches them and the worker's gate.
    checks: checks_mod.Checks,
    /// The Change lane, beside the worker; a change's thread reaches it, the Activity and the outbox.
    changes: changes_mod.Changes,
    /// The background check, when the window opens and after each Setup or Update in it; its thread
    /// reaches it, the Activity and the outbox.
    start_check: startcheck.StartCheck,
    /// For the times of the window's own lines.
    clock: log_mod.Clock,
    /// Guards `jobs`, `closing`, `stopped_box` and `close_queued`.
    mutex: std.Io.Mutex = .init,
    /// Oldest first; their text is owned by `gpa`.
    jobs: std.ArrayList(Job) = .empty,
    closing: Closing = .no,
    /// With `confirmed`: the task being stopped is `run`, and the player asked from the page, so
    /// when it has ended the `stopped` box shows instead of the window closing at once.
    stopped_box: bool = false,
    /// The `close` job has been queued; it's queued once.
    close_queued: bool = false,

    const Closing = enum {
        no,
        /// The close box is showing.
        asking,
        /// Stop and close: the window closes when the task has ended (or the `stopped` box shows).
        confirmed,
        /// The servers stopped for closing, and the `stopped` box shows: the window closes on its
        /// Close (`window.close`) or the next X.
        stopped,
    };

    /// What closing does once the task has ended.
    const AfterEnd = enum { nothing, close, stopped_box };

    /// With Stop and close confirmed: the `stopped` box, or the window closes. Once only, since
    /// it leaves `confirmed`. Called with the mutex held.
    fn afterEndLocked(self: *Shared) AfterEnd {
        if (self.closing != .confirmed) return .nothing;
        if (!self.stopped_box) return .close;
        self.closing = .stopped;
        return .stopped_box;
    }

    /// Does what `afterEndLocked` said, with the mutex released.
    fn afterEnd(self: *Shared, what: AfterEnd) void {
        switch (what) {
            .nothing => {},
            .close => self.queueClose(),
            .stopped_box => self.postStopped(),
        }
    }

    /// The `stopped` event: the box after the servers stopped for closing, worded by whether every
    /// player was saved first (`run`'s last state, kept until the next task starts).
    fn postStopped(self: *Shared) void {
        const saved = if (self.worker.runState()) |state| state.saved else null;
        const data = std.json.Stringify.valueAlloc(self.gpa, .{
            .title = playscreen.stopped_title,
            .text = playscreen.stoppedText(saved),
            .close = playscreen.stopped_close,
        }, .{}) catch return;
        defer self.gpa.free(data);
        self.outbox.event("stopped", data);
    }

    /// Queues `job` with a copy of its text, and wakes the window to run it.
    fn queue(self: *Shared, job: Job) !void {
        const owned: Job = switch (job) {
            .open_file => |text| .{ .open_file = try self.gpa.dupe(u8, text) },
            .open_folder => |text| .{ .open_folder = try self.gpa.dupe(u8, text) },
            .show => |show| .{ .show = try dupeShow(self.gpa, show) },
            .drag => |text| .{ .drag = try self.gpa.dupe(u8, text) },
            .open_url => |text| .{ .open_url = try self.gpa.dupe(u8, text) },
            .copy => |text| .{ .copy = try self.gpa.dupe(u8, text) },
            .browse => |browse| .{ .browse = try dupeBrowse(self.gpa, browse) },
            else => job,
        };
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.jobs.append(self.gpa, owned) catch |err| {
                freeJob(self.gpa, owned);
                return err;
            };
        }
        self.wake();
    }

    /// Queues the `close` job, once.
    fn queueClose(self: *Shared) void {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.close_queued) return;
            self.jobs.append(self.gpa, .close) catch return;
            self.close_queued = true;
        }
        self.wake();
    }

    fn wake(self: *Shared) void {
        self.outbox.wake.call(self.outbox.wake.context);
    }

    /// A line of the window's own, to the Activity and the page. Any thread: both take their own locks.
    fn say(self: *Shared, level: events_mod.Level, text: []const u8) void {
        const time = self.clock.now().local;
        self.activity.add(time, level, text);
        const data = activity_mod.lineJson(self.gpa, time, level, text) catch return;
        defer self.gpa.free(data);
        self.outbox.line(data);
    }

    fn from(context: *anyopaque) *Shared {
        return @ptrCast(@alignCast(context));
    }

    /// The check when the window opens says `text`: its thread, or the window's when it runs at once.
    fn startCheckSaid(context: *anyopaque, level: events_mod.Level, text: []const u8) void {
        from(context).say(level, text);
    }

    /// The worker's `on_ask`: the task's thread, with the worker's lock held.
    fn questionAsked(context: *anyopaque) void {
        from(context).queue(.flash) catch {};
    }

    /// The worker's `on_end`: the task's thread, once the page has the ended task.
    fn taskEnded(context: *anyopaque) void {
        const self = from(context);
        var box_gone = false;
        const after = was: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            // A close box for a task that ended by itself asks nothing now.
            if (self.closing == .asking) {
                self.closing = .no;
                box_gone = true;
            }
            break :was self.afterEndLocked();
        };
        // `closing` with null data: the page takes the close box away (protocol.md: `closing`).
        if (box_gone) self.outbox.event("closing", "null");
        self.afterEnd(after);
    }
};

fn dupeBrowse(allocator: std.mem.Allocator, browse: Browse) !Browse {
    const name = try allocator.dupe(u8, browse.filter.name);
    errdefer allocator.free(name);
    const pattern = try allocator.dupe(u8, browse.filter.pattern);
    return .{ .question = browse.question, .folder = browse.folder, .filter = .{ .name = name, .pattern = pattern } };
}

fn dupeShow(allocator: std.mem.Allocator, show: Show) !Show {
    const folder = try allocator.dupe(u8, show.folder);
    errdefer allocator.free(folder);
    const item = if (show.item) |text| try allocator.dupe(u8, text) else null;
    return .{ .folder = folder, .item = item };
}

fn freeJob(gpa: std.mem.Allocator, job: Job) void {
    switch (job) {
        .open_file, .open_folder, .drag, .open_url, .copy => |text| gpa.free(text),
        .show => |show| {
            gpa.free(show.folder);
            if (show.item) |text| gpa.free(text);
        },
        .browse => |browse| {
            gpa.free(browse.filter.name);
            gpa.free(browse.filter.pattern);
        },
        else => {},
    }
}

/// The `settings.zon` warning, said once when the window opens.
const settings_damaged = "settings.zon couldn't be read, so Settings are back to their defaults.";

/// Whether the window closes and reopens on the new version once this task has ended: only after
/// Update ZZZPSTools has updated it.
fn reopensAfter(task_name: []const u8, outcome: taskstate.Outcome) bool {
    return outcome == .done and std.mem.eql(u8, task_name, "update.tool");
}
/// The `state.zon` warning, said the first time the facts find it damaged.
const state_damaged = "state.zon is damaged, so the window can't tell what's installed. Rename it, then set up again.";

pub const App = struct {
    gpa: std.mem.Allocator,
    base: worker.Base,
    outbox: *worker.Outbox,
    /// A look runs on a thread of its own (the window) or at once in `handle` (tests).
    looks: enum { threads, inline_for_tests } = .threads,
    /// An update check runs on a thread of its own (the window), at once (tests of checks), or
    /// never (the other tests).
    checks: enum { threads, inline_for_tests, off } = .threads,
    /// The check when the window opens runs on a thread of its own (the window), at once (tests of
    /// it), or never (the other tests).
    start_check: enum { threads, inline_for_tests, off } = .threads,
    /// A change runs on the lane's thread (the window) or at once (tests).
    change_how: changes_mod.Changes.How = .thread,
    shared: *Shared,
    /// The rest is the window's thread's own.
    settings: settingsfile.Settings,
    windows_dark: bool,
    /// The facts the page has, and their JSON (owned by `gpa`).
    facts: menu.Facts = .{},
    facts_json: ?[]u8 = null,
    /// state.zon's damage has been told.
    damage_told: bool = false,
    /// The window opened on a folder with nothing set up: it shows the first launch (spec 6)
    /// until something is set up and the player goes on to Play.
    first_launch: bool = false,
    /// Ticks so far, for reading the facts every second one.
    ticks: u32 = 0,
    /// The latest ended task `tick` has seen (`Worker.lastEnded`'s id).
    ended_seen: u32 = 0,
    /// Update ZZZPSTools has ended done: the tick at which the window closes, so its ending shows
    /// for a moment first.
    reopen_at: ?u32 = null,
    /// The window is closing to reopen on the new version: `gui.zig` starts it once the window
    /// has gone.
    reopen: bool = false,
    /// Looks on threads of their own, until they're joined.
    running: std.ArrayList(*LookRun) = .empty,
    /// The files and folders dropped with the message being handled: the window's memory, valid
    /// only during `handle`, and empty otherwise.
    dropped: []const []const u8 = &.{},
    /// The words a command set for `error.RefusedWith`, owned by `handle`'s scratch.
    refusal: ?[]const u8 = null,

    /// Loads `settings.zon` from the ZZZPSTools folder; a damaged one gives the defaults and a
    /// warning in the Activity. `outbox` is where replies and events go.
    pub fn init(gpa: std.mem.Allocator, base: worker.Base, outbox: *worker.Outbox, windows_dark: bool) !App {
        const shared = try gpa.create(Shared);
        shared.* = .{
            .gpa = gpa,
            .io = base.io,
            .outbox = outbox,
            .activity = .init(gpa, base.io),
            .worker = undefined,
            .checks = .init(gpa, base.io),
            .changes = .init(gpa, base.io),
            .start_check = .init(gpa, base.io),
            .clock = base.clock,
        };
        shared.worker = .init(gpa, base, outbox, &shared.activity);
        shared.worker.on_end = .{ .context = shared, .call = Shared.taskEnded };
        shared.worker.on_ask = .{ .context = shared, .call = Shared.questionAsked };
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const loaded = loadSettings(arena.allocator(), base);
        // The page asks for the newest line in `hello`.
        if (loaded.damaged) shared.activity.add(base.clock.now().local, .warning, settings_damaged);
        // An update of ZZZPSTools that reopened the window: said once.
        if (selfupdate.takeDone(arena.allocator(), base.io, base.layout.root)) |done| {
            if (std.fmt.allocPrint(arena.allocator(), "ZZZPSTools was updated from {s} to {s}.", .{ done.from, done.to })) |text|
                shared.activity.add(base.clock.now().local, .success, text)
            else |_| {}
        }
        return .{
            .gpa = gpa,
            .base = base,
            .outbox = outbox,
            .shared = shared,
            .settings = loaded.settings,
            .windows_dark = windows_dark,
            .first_launch = isFirstLaunch(arena.allocator(), base),
        };
    }

    /// One message from the page: {"call":"<name>","id":7,"args":{...}}. Its reply, and any events,
    /// go to the outbox. `scratch` is freed by the caller afterwards. `dropped` holds the paths of
    /// what was dropped with the message (none for most); `drop` reads them, and only during this call.
    pub fn handle(self: *App, scratch: std.mem.Allocator, text: []const u8, dropped: []const []const u8) void {
        self.dropped = dropped;
        self.refusal = null;
        defer self.dropped = &.{};
        self.joinLooks(.finished);
        const message = std.json.parseFromSliceLeaky(std.json.Value, scratch, text, .{}) catch return self.notUnderstood();
        if (message != .object) return self.notUnderstood();
        const call = message.object.get("call") orelse return self.notUnderstood();
        if (call != .string) return self.notUnderstood();
        const id = message.object.get("id") orelse .null;
        const args = message.object.get("args") orelse .null;
        const command = commands.find(call.string) orelse return self.refuse(scratch, id, commands.not_understood);
        switch (command.does) {
            .now => |run| {
                const data = run(self, scratch, args) catch |err| {
                    const own = if (err == error.RefusedWith) self.refusal else null;
                    return self.refuse(scratch, id, own orelse failureText(scratch, err, null));
                };
                self.reply(scratch, id, data);
            },
            .look => |run| switch (self.looks) {
                .threads => LookRun.start(self, run, text) catch |err| self.refuse(scratch, id, failureText(scratch, err, null)),
                .inline_for_tests => self.lookNow(scratch, id, run, args),
            },
            .task => |task| self.startTask(scratch, id, task, args),
        }
    }

    /// Every second: the running task's time words move; a task that ended and can change what's
    /// installed, or (every second tick) a build in state.zon other than the kept update check's,
    /// makes that check stale; a background check starts when one is due; a check that has ended
    /// is joined, and the page gets `update` and the facts with the news. Every second tick (the
    /// first included) the facts are read and sent when they changed. When they can't be read,
    /// the page keeps the last ones. Then the background check starts, when it's due.
    /// `scratch` is freed by the caller afterwards.
    pub fn tick(self: *App, scratch: std.mem.Allocator) void {
        self.joinLooks(.finished);
        self.shared.worker.tick();
        const reads_facts = self.ticks % 2 == 0;
        self.ticks +%= 1;
        self.noteEndedTask();
        if (self.reopen_at) |at| if (self.ticks == at) {
            self.reopen_at = null;
            self.reopen = true;
            self.closeNow() catch {
                self.reopen = false;
            };
        };
        if (reads_facts) self.noteInstall(scratch);
        // A check that can't start now is tried again later (`Checks.abandon`).
        if (self.checkDue()) _ = self.startCheck() catch false;
        const checked = self.shared.checks.announce();
        // The Update screen asks for its facts again.
        if (checked) self.outbox.event("update", "null");
        read: {
            const facts = (if (reads_facts) self.readFacts(scratch) else null) orelse {
                // The reminder and the dot change with what the check found.
                if (checked) self.sendFacts(scratch);
                break :read;
            };
            _ = self.keepFacts(scratch, facts, .post) catch {};
            // Set up in a terminal while the window was open: nothing to walk the player through.
            if (self.first_launch and facts.set_up and !self.shared.worker.holdsFirstLaunch()) self.endFirstLaunch();
        }
        // After the facts, which say whether something is set up. One that can't start is settled.
        if (self.startCheckDue()) _ = self.startStartCheck() catch false;
    }

    /// Go to Play: ends the first launch once the facts say something is set up; error.NotSetUp
    /// before that. `scratch` is freed by the caller afterwards.
    pub fn finishFirstLaunch(self: *App, scratch: std.mem.Allocator) !void {
        const facts = self.readFacts(scratch) orelse return error.NotSetUp;
        if (!facts.set_up) return error.NotSetUp;
        if (self.first_launch) self.endFirstLaunch();
    }

    /// The first launch is over: the page shows the menu and goes on to Play (`first` false).
    fn endFirstLaunch(self: *App) void {
        self.first_launch = false;
        self.outbox.event("first", "false");
    }

    /// A click on X. No task: close (also once the `stopped` box shows). A task: the page shows the
    /// close box (`closing`), in the task's own words when it has them. Asked again while the box
    /// shows, it's taken as Stop and close, in case the page can't show the box.
    pub fn closeRequested(self: *App) Close {
        const task = self.shared.worker.runningTask() orelse return .close;
        const was = was: {
            self.shared.mutex.lockUncancelable(self.base.io);
            defer self.shared.mutex.unlock(self.base.io);
            const before = self.shared.closing;
            // A task started under the `stopped` box asks as any other would.
            if (before == .no or before == .stopped) self.shared.closing = .asking;
            break :was before;
        };
        switch (was) {
            .no, .stopped => self.postClosing(task),
            .asking => self.confirmClose(),
            .confirmed => {},
        }
        return .ask;
    }

    /// Stop and close: the task stops the way Stop stops it (a waiting question gets "cancel"),
    /// and the `close` job comes when it has ended; at once with no task. For `run` (Play), the
    /// `stopped` box shows once it has ended instead, and the window closes on its Close or the
    /// next X: the player reads whether everyone was saved before closing the game.
    pub fn confirmClose(self: *App) void {
        self.stopToClose(.stopped_box);
    }

    /// The page has gone (WebView2's browser part stopped): a running task stops the way Stop stops
    /// it, and the `close` job comes when it has ended, at once with none. No box is shown.
    pub fn closeWhenStopped(self: *App) void {
        self.stopToClose(.no_box);
    }

    /// The stopped box's Close (`window.close`): the window closes. error.Busy while a task runs, so
    /// the window never closes before the servers have stopped.
    pub fn closeNow(self: *App) !void {
        if (self.shared.worker.busy()) return error.Busy;
        self.shared.queueClose();
    }

    fn stopToClose(self: *App, how: enum { stopped_box, no_box }) void {
        const task = self.shared.worker.runningTask();
        {
            self.shared.mutex.lockUncancelable(self.base.io);
            defer self.shared.mutex.unlock(self.base.io);
            self.shared.closing = .confirmed;
            self.shared.stopped_box = how == .stopped_box and task != null and task.?.run_task;
        }
        if (task) |row| {
            self.postStopping(row);
            self.shared.worker.stop();
        }
        // Ended already (maybe just now): nothing will call `taskEnded` for this close. If it did
        // meanwhile, closing has left `confirmed` and this does nothing.
        if (!self.shared.worker.busy()) {
            const after = was: {
                self.shared.mutex.lockUncancelable(self.base.io);
                defer self.shared.mutex.unlock(self.base.io);
                break :was self.shared.afterEndLocked();
            };
            self.shared.afterEnd(after);
        }
    }

    /// Keep it running: the close box goes, and the next click on X asks again.
    pub fn cancelClose(self: *App) void {
        self.shared.mutex.lockUncancelable(self.base.io);
        defer self.shared.mutex.unlock(self.base.io);
        if (self.shared.closing == .asking) self.shared.closing = .no;
    }

    /// Windows' own light or dark changed. It matters only while the window follows it.
    pub fn windowsThemeChanged(self: *App, dark: bool) void {
        const before = settingsfile.dark(self.settings.theme, self.windows_dark);
        self.windows_dark = dark;
        if (settingsfile.dark(self.settings.theme, dark) != before) self.sendTheme();
    }

    /// Windows is shutting down: a running task stops, without asking, and the window closes
    /// when it has ended, with no box. What Windows shows while it waits for that (`waitForEnd`).
    /// Null with no task: there's nothing to do, and Windows closes the window.
    pub fn ending(self: *App) ?[]const u8 {
        const task = self.shared.worker.runningTask() orelse return null;
        self.stopToClose(.no_box);
        return if (task.run_task) "Saving the game and stopping the servers\u{2026}" else "Finishing the step it's on\u{2026}";
    }

    /// Waits up to `timeout_ms`, in short sleeps, for the running task and a change being sent to
    /// end; whether they have. While Windows shuts down, which ends the program right after.
    pub fn waitForEnd(self: *App, timeout_ms: u32) bool {
        const io = self.base.io;
        const until = worker.awakeMs(io) + timeout_ms;
        while (self.shared.worker.busy() or self.shared.changes.busy()) {
            const left = until - worker.awakeMs(io);
            if (left <= 0) return false;
            io.sleep(.fromMilliseconds(@min(left, 50)), .awake) catch return false;
        }
        return true;
    }

    /// The jobs queued since the last call, oldest first, with their text copied into
    /// `allocator` (an arena is simplest: the caller frees it all). App keeps nothing of them.
    pub fn takeJobs(self: *App, allocator: std.mem.Allocator) ![]Job {
        const s = self.shared;
        s.mutex.lockUncancelable(self.base.io);
        defer s.mutex.unlock(self.base.io);
        const taken = try allocator.alloc(Job, s.jobs.items.len);
        var copied: usize = 0;
        errdefer {
            for (taken[0..copied]) |job| freeJob(allocator, job);
            allocator.free(taken);
        }
        for (s.jobs.items, taken) |job, *slot| {
            slot.* = switch (job) {
                .open_file => |text| .{ .open_file = try allocator.dupe(u8, text) },
                .open_folder => |text| .{ .open_folder = try allocator.dupe(u8, text) },
                .show => |show| .{ .show = try dupeShow(allocator, show) },
                .drag => |text| .{ .drag = try allocator.dupe(u8, text) },
                .open_url => |text| .{ .open_url = try allocator.dupe(u8, text) },
                .copy => |text| .{ .copy = try allocator.dupe(u8, text) },
                .browse => |browse| .{ .browse = try dupeBrowse(allocator, browse) },
                else => job,
            };
            copied += 1;
        }
        for (s.jobs.items) |job| freeJob(self.gpa, job);
        s.jobs.clearRetainingCapacity();
        return taken;
    }

    /// The picker's result for question `question`: the page fills that question's box with
    /// `path`. Nothing when the question isn't waiting any more (Stop, or another question).
    pub fn browsed(self: *App, question: i64, path: []const u8) void {
        _ = self.shared.worker.pathHint(question) catch return;
        const data = std.json.Stringify.valueAlloc(self.gpa, .{ .question = question, .path = path }, .{}) catch return;
        defer self.gpa.free(data);
        self.outbox.event("browsed", data);
    }

    /// Where the window was when it closed, saved to settings.zon. A save that fails is let go:
    /// the window opens where Windows puts it next time.
    pub fn remember(self: *App, placement: settingsfile.Placement) void {
        var next = self.settings;
        next.window = placement;
        self.saveSettings(next) catch return;
        self.settings = next;
    }

    /// Starts the task row `name` with `args_json` (empty: none), as the page's call to it would.
    /// error.Busy while a task runs.
    pub fn startNamed(self: *App, name: []const u8, args_json: []const u8) !void {
        const command = commands.find(name) orelse return error.NotUnderstood;
        const task = switch (command.does) {
            .task => |task| task,
            else => return error.NotUnderstood,
        };
        // A task that ended since the last tick is noted before this one takes its place.
        self.noteEndedTask();
        try self.shared.worker.start(task, args_json);
        // Once it has started: a refused start leaves the check running. It's read before each request.
        self.shared.start_check.pause();
    }

    /// The reminder's close button: hidden until the next launch; the dot stays. The page gets
    /// the facts without it.
    pub fn closeReminder(self: *App) void {
        self.shared.checks.closeReminder();
        self.resendFacts();
    }

    /// The window has gone (WebView2 failed under a task, say): a running task stops the way Stop
    /// stops it (a waiting question gets "cancel"), and this waits until it has ended, so it's never
    /// cut off mid-step. Nothing with no task. The background check ends before its next request
    /// (`idle` waits for it).
    pub fn stopAndWait(self: *App) void {
        self.shared.start_check.pause();
        self.shared.worker.stop();
        self.shared.worker.join();
    }

    /// Starts `change` on the lane, beside the worker (so while Play's servers run), with
    /// `args_json` (empty: none); the menu's facts say it's being sent. error.ChangeBusy while one
    /// is; error.NotSetUp with no active build.
    pub fn startChange(self: *App, change: changes_mod.Change, args_json: []const u8) !void {
        try self.shared.changes.start(self.change_how, self.base, self.outbox, &self.shared.activity, change, args_json);
        self.resendFacts();
    }

    /// Waits up to `timeout_ms`, in short sleeps, for a change being sent to end; whether none is
    /// running. After the window has closed: a change's first command can build rmctl first, and a
    /// kick waits for the save, so it gets longer than `idle` gives the rest. The limit is for an
    /// rmctl that hangs.
    pub fn finishChange(self: *App, timeout_ms: u32) bool {
        const io = self.base.io;
        const until = worker.awakeMs(io) + timeout_ms;
        while (self.shared.changes.busy()) {
            const left = until - worker.awakeMs(io);
            if (left <= 0) return false;
            io.sleep(.fromMilliseconds(@min(left, 50)), .awake) catch return false;
        }
        return true;
    }

    /// Waits up to `timeout_ms`, in short sleeps, for every look, update check, change and the
    /// background check to end; whether they have. After the window has closed, so a check on a
    /// slow site doesn't keep ZZZPSTools open; a change has had its own wait by then (`finishChange`).
    pub fn idle(self: *App, timeout_ms: u32) bool {
        const io = self.base.io;
        const until = worker.awakeMs(io) + timeout_ms;
        while (true) {
            self.joinLooks(.finished);
            if (self.running.items.len == 0 and !self.shared.checks.busy() and !self.shared.changes.busy() and !self.shared.start_check.busy()) return true;
            const left = until - worker.awakeMs(io);
            if (left <= 0) return false;
            io.sleep(.fromMilliseconds(@min(left, 50)), .awake) catch return false;
        }
    }

    /// The Update screen's facts (`update.facts`): the kept check's screen while it still fits
    /// what's installed (`Checks.seen`); otherwise a check starts, unless a task runs, and one run
    /// at once (tests) is in the reply. One on a thread ends with the `update` event.
    pub fn updateFacts(self: *App, scratch: std.mem.Allocator) ![]const u8 {
        const now = self.base.now(self.base.io);
        const label = self.shared.worker.label();
        const install = try self.installNow(scratch);
        var seen = try self.shared.checks.seen(scratch, now, install.build);
        if (seen.screen == null and label == null and try self.startCheck()) {
            seen = try self.shared.checks.seen(scratch, now, install.build);
        }
        // Updates for other servers off: none to show.
        const others: ?[]const u8 = if (seen.screen == null) null else if (settingsfile.othersOn(self.settings)) seen.others else "[]";
        return std.json.Stringify.valueAlloc(scratch, .{
            .checked = try updatescreen.checkedText(scratch, now, seen.checked_at),
            .checking = seen.running,
            .check_off = if (label) |running| try menu.busyReason(scratch, .stopped, running) else null,
            .waiting = if (label) |running| try std.fmt.allocPrint(scratch, "The update check waits until {s} has finished.", .{running}) else null,
            .busy = try menu.busyReason(scratch, self.facts.servers, label),
            .servers = self.facts.servers,
            .set_up = install.set_up,
            .screen = commands.Raw{ .text = seen.screen },
            .others = commands.Raw{ .text = others },
        }, .{});
    }

    /// Check now: an update check starts, unless one runs. Refused while a task runs, and with
    /// the failure's words when it can't start.
    pub fn checkNow(self: *App, scratch: std.mem.Allocator) !void {
        if (self.shared.worker.label()) |label| {
            self.refusal = try menu.busyReason(scratch, .stopped, label);
            return error.RefusedWith;
        }
        _ = try self.startCheck();
    }

    /// The refusal for a task that can't start while `fallback` (or whichever runs) does.
    pub fn busyRefusal(self: *App, scratch: std.mem.Allocator, fallback: []const u8) ![]const u8 {
        const label = self.shared.worker.label() orelse fallback;
        return std.fmt.allocPrint(scratch, "{s} is running. Wait for it to finish, or stop it first.", .{label});
    }

    /// Waits for an update check (its thread uses the worker's gate), stops the background check
    /// and waits for it (its thread uses the Activity and the outbox), stops a running task the
    /// way Stop does and waits for it, waits for any look, then for a change (its thread uses the
    /// Activity and the outbox; looks read what it sent, so that goes last), and frees the rest.
    pub fn deinit(self: *App) void {
        self.shared.checks.deinit();
        self.shared.start_check.deinit();
        self.shared.worker.deinit();
        self.joinLooks(.all);
        self.shared.changes.deinit();
        self.running.deinit(self.gpa);
        const s = self.shared;
        for (s.jobs.items) |job| freeJob(self.gpa, job);
        s.jobs.deinit(self.gpa);
        s.activity.deinit();
        if (self.facts_json) |text| self.gpa.free(text);
        self.gpa.destroy(s);
    }

    /// The `theme` event's data: what's picked, and whether the window draws dark.
    pub fn theme(self: *App) struct { setting: settingsfile.Theme, dark: bool } {
        return .{ .setting = self.settings.theme, .dark = settingsfile.dark(self.settings.theme, self.windows_dark) };
    }

    /// The `facts` event's data, read now; the defaults (nothing set up, servers stopped) when the
    /// facts can't be read. The page has them after this, so `tick` sends them only when they change.
    pub fn factsJson(self: *App, scratch: std.mem.Allocator) ![]const u8 {
        return self.keepFacts(scratch, self.readFacts(scratch) orelse .{}, .keep);
    }

    /// Saves `next` to settings.zon and uses it; a new theme reaches the page and the window, and
    /// the update switches show or hide the reminder and the dot at once.
    pub fn changeSettings(self: *App, next: settingsfile.Settings) !void {
        try self.saveSettings(next);
        const new_theme = next.theme != self.settings.theme;
        self.settings = next;
        if (new_theme) self.sendTheme();
        self.resendFacts();
    }

    /// Queues `job` for the window, with a copy of its text.
    pub fn queue(self: *App, job: Job) !void {
        return self.shared.queue(job);
    }

    fn reply(self: *App, scratch: std.mem.Allocator, id: std.json.Value, data: []const u8) void {
        const text = std.json.Stringify.valueAlloc(scratch, .{ .reply = id, .ok = true, .data = commands.Raw{ .text = data } }, .{}) catch return;
        self.outbox.post(text);
    }

    fn refuse(self: *App, scratch: std.mem.Allocator, id: std.json.Value, text: []const u8) void {
        const json = std.json.Stringify.valueAlloc(scratch, .{ .reply = id, .ok = false, .text = text }, .{}) catch return;
        self.outbox.post(json);
    }

    fn notUnderstood(self: *App) void {
        var buffer: [128]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        std.json.Stringify.value(.{ .text = commands.not_understood }, .{}, &w) catch return;
        self.outbox.event("error", w.buffered());
    }

    /// Starts a task row on the worker. Only one runs at a time, and the background check gives way
    /// to it. A task that ended since the last tick is noted first, before this one takes its place.
    fn startTask(self: *App, scratch: std.mem.Allocator, id: std.json.Value, task: worker.Task, args: std.json.Value) void {
        const args_json = if (args == .null) "" else std.json.Stringify.valueAlloc(scratch, args, .{}) catch |err| return self.refuse(scratch, id, failureText(scratch, err, null));
        self.noteEndedTask();
        self.shared.worker.start(task, args_json) catch |err| {
            if (err != error.Busy) return self.refuse(scratch, id, failureText(scratch, err, null));
            const text = self.busyRefusal(scratch, task.label) catch return;
            return self.refuse(scratch, id, text);
        };
        // Once it has started: a refused start leaves the check running. It's read before each request.
        self.shared.start_check.pause();
        self.reply(scratch, id, "null");
    }

    /// A task that ended since the last tick and can change what's installed makes the kept
    /// update check stale; a setup or update, however it ended, brings the background check back, so
    /// the next tick with no task gets the rotations and pictures it may have left missing. Called
    /// before anything that starts a task (Try again too), so no ended task is missed. The window's
    /// thread only.
    pub fn noteEndedTask(self: *App) void {
        const ended = self.shared.worker.lastEnded() orelse return;
        if (ended.id == self.ended_seen) return;
        self.ended_seen = ended.id;
        if (checks_mod.changesInstall(ended.name)) self.shared.checks.markStale();
        if (startcheck.looksAgainAfter(ended.name)) self.shared.start_check.lookAgain();
        if (reopensAfter(ended.name, ended.outcome)) self.reopen_at = self.ticks +% 2;
    }

    /// A build in state.zon other than the kept update check's makes it stale.
    fn noteInstall(self: *App, scratch: std.mem.Allocator) void {
        if (self.checks == .off) return;
        const install = self.installNow(scratch) catch return;
        self.shared.checks.noteBuild(install.build);
    }

    /// Whether a background update check is due now. Never once the window is closing.
    fn checkDue(self: *App) bool {
        if (self.checks == .off) return false;
        if (self.closeConfirmed()) return false;
        const task_running = self.shared.worker.busy();
        return self.shared.checks.dueNow(self.base.now(self.base.io), self.settings.show_updates, self.first_launch, task_running);
    }

    /// Whether the background check is due now (`startcheck.due`): set up, no task running, once when
    /// the window opens and once after each Setup or Update. Never once the window is closing.
    fn startCheckDue(self: *App) bool {
        if (self.start_check == .off) return false;
        if (self.closeConfirmed()) return false;
        // Before `noteEndedTask`, as `notice` does: a Setup ending in between is then still running
        // here, so its `lookAgain` always comes before the check starts, never while it runs.
        const task_running = self.shared.worker.label() != null;
        self.noteEndedTask();
        const check = &self.shared.start_check;
        return startcheck.due(self.facts.set_up, task_running, check.busy(), check.isSettled());
    }

    /// Starts the background check, unless it runs or is settled: whether it started. An error when
    /// there's no memory or no thread for it (it's settled then).
    fn startStartCheck(self: *App) !bool {
        const how: checks_mod.Checks.How = switch (self.start_check) {
            .threads => .thread,
            .inline_for_tests => .now,
            .off => return false,
        };
        return self.shared.start_check.start(how, self.base, .{ .context = self.shared, .call = Shared.startCheckSaid });
    }

    /// Stop and close was confirmed: the task is stopping, or the `stopped` box shows.
    fn closeConfirmed(self: *App) bool {
        self.shared.mutex.lockUncancelable(self.base.io);
        defer self.shared.mutex.unlock(self.base.io);
        return self.shared.closing == .confirmed or self.shared.closing == .stopped;
    }

    /// Starts an update check, unless one runs or checks are off: whether it started. It uses the
    /// worker's gate, so it never saves state.zon while a window task runs. An error when there's
    /// no memory or no thread for it.
    fn startCheck(self: *App) !bool {
        const how: checks_mod.Checks.How = switch (self.checks) {
            .threads => .thread,
            .inline_for_tests => .now,
            .off => return false,
        };
        return self.shared.checks.start(how, self.base, self.shared.worker.gate(), self.outbox.wake);
    }

    /// Whether something is set up now, and its `updatescreen.buildKey`. A state.zon that can't be
    /// read counts as nothing set up, as the check reads it.
    fn installNow(self: *App, scratch: std.mem.Allocator) !struct { set_up: bool, build: []const u8 } {
        const io = self.base.io;
        var root = std.Io.Dir.cwd().openDir(io, self.base.layout.root, .{}) catch return .{ .set_up = false, .build = "" };
        defer root.close(io);
        const current = state_mod.load(scratch, io, root) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return .{ .set_up = false, .build = "" },
        };
        return .{ .set_up = current.active != null, .build = try updatescreen.buildKey(scratch, current) };
    }

    /// The reminder and the dot as the kept check, Settings and a running task make them. A task
    /// that has just ended is noted first, so an update's end never shows the check it moved past.
    fn notice(self: *App) menu.Notice {
        // Before `noteEndedTask`: a task ending in between is then still running here, which
        // hides the notice too.
        const task_running = self.shared.worker.busy();
        self.noteEndedTask();
        return self.shared.checks.noticeNow(self.settings.show_updates, settingsfile.othersOn(self.settings), task_running);
    }

    /// Runs a look here and now, as tests do, and replies.
    fn lookNow(self: *App, scratch: std.mem.Allocator, id: std.json.Value, run: *const fn (worker.Look, std.json.Value) anyerror![]const u8, args: std.json.Value) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        var failure: ?net_mod.Failure = null;
        var copies: net_mod.Copies = .{ .root = self.base.layout.root, .allocator = arena.allocator() };
        const data = run(self.lookWith(arena.allocator(), &failure, &copies), args) catch |err| return self.refuse(scratch, id, failureText(scratch, err, if (failure) |*f| f else null));
        self.reply(scratch, id, data);
    }

    /// What a look knows, with `allocator` as its memory.
    /// `failure` is the look's own slot for its network's last failure, and `copies` its own
    /// record of the local git copies (each updated at most once per look).
    fn lookWith(self: *App, allocator: std.mem.Allocator, failure: *?net_mod.Failure, copies: *net_mod.Copies) worker.Look {
        var look_net = self.base.net;
        look_net.notes = null;
        look_net.failure = failure;
        look_net.copies = copies;
        return .{
            .allocator = allocator,
            .io = self.base.io,
            .layout = self.base.layout,
            .system = self.base.system,
            .settings = self.settings,
            .servers = self.facts.servers,
            .task_label = self.shared.worker.label(),
            .version = self.base.version,
            .net = look_net,
            .now = self.base.now(self.base.io),
            .newer_release = self.shared.checks.newerRelease(allocator),
            .newer_installable = self.shared.checks.newerInstallable(),
            .changes = &self.shared.changes,
        };
    }

    /// Joins the looks that are done (`.finished`), or waits for every one (`.all`).
    fn joinLooks(self: *App, which: enum { finished, all }) void {
        var i: usize = 0;
        while (i < self.running.items.len) {
            const run = self.running.items[i];
            if (which == .finished and !run.done.load(.acquire)) {
                i += 1;
                continue;
            }
            run.thread.join();
            self.gpa.destroy(run);
            _ = self.running.swapRemove(i);
        }
    }

    /// The facts now, or null when they can't be read. A damaged state.zon is told once.
    fn readFacts(self: *App, scratch: std.mem.Allocator) ?menu.Facts {
        const facts = menu.gather(scratch, self.base.io, self.base.layout, self.base.system, self.base.program.pid) catch return null;
        if (facts.damaged and !self.damage_told) {
            self.damage_told = true;
            self.say(.warning, state_damaged);
        }
        return facts;
    }

    /// `facts` as the `facts` event's data, now what the page has, with whether a change is being
    /// sent now. With `.post` it's sent when it differs from what the page had.
    fn keepFacts(self: *App, scratch: std.mem.Allocator, read: menu.Facts, how: enum { post, keep }) ![]const u8 {
        var facts = read;
        facts.sending = self.shared.changes.busy();
        const json = try menu.json(scratch, facts, try self.shared.worker.footer(scratch), self.notice());
        self.facts = facts;
        if (self.facts_json) |old| {
            if (std.mem.eql(u8, old, json)) return json;
        }
        const copy = try self.gpa.dupe(u8, json);
        if (self.facts_json) |old| self.gpa.free(old);
        self.facts_json = copy;
        if (how == .post) self.outbox.event("facts", json);
        return json;
    }

    /// The facts the page has, sent again when the reminder, the dot or the footer changed them.
    /// Nothing before the page has had any: it asks for them first.
    fn sendFacts(self: *App, scratch: std.mem.Allocator) void {
        if (self.facts_json == null) return;
        _ = self.keepFacts(scratch, self.facts, .post) catch {};
    }

    /// `sendFacts`, with scratch memory of its own.
    fn resendFacts(self: *App) void {
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        self.sendFacts(scratch.allocator());
    }

    /// A line of the window's own, to the Activity and the page.
    fn say(self: *App, level: events_mod.Level, text: []const u8) void {
        self.shared.say(level, text);
    }

    /// The `closing` event: the close box's words, which the page draws as they are; the task's
    /// own (Play's) when it has them.
    fn postClosing(self: *App, task: worker.Task) void {
        const label = task.label;
        if (task.closing) |own| return self.postEvent("closing", .{
            .label = label,
            .title = own.title,
            .text = own.text,
            .keep = own.keep,
            .confirm = own.stop,
        });
        const title = std.fmt.allocPrint(self.gpa, "{s} is still working.", .{label}) catch return;
        defer self.gpa.free(title);
        self.postEvent("closing", .{
            .label = label,
            .title = title,
            .text = "Stop it and close ZZZPSTools?",
            .keep = "Keep it running",
            .confirm = "Stop and close",
        });
    }

    /// The `stopping` event: the words of the box shown while the task stops before the window
    /// closes; the task's own (Play's) when it has them.
    fn postStopping(self: *App, task: worker.Task) void {
        const label = task.label;
        if (task.closing) |own| return self.postEvent("stopping", .{
            .label = label,
            .title = own.stopping_title,
            .text = own.stopping_text,
        });
        const title = std.fmt.allocPrint(self.gpa, "Stopping {s}\u{2026}", .{label}) catch return;
        defer self.gpa.free(title);
        self.postEvent("stopping", .{
            .label = label,
            .title = title,
            .text = "The window closes when it has stopped. A download or build already under way finishes first.",
        });
    }

    /// The event `name` with `data` as its JSON.
    fn postEvent(self: *App, name: []const u8, data: anytype) void {
        const json = std.json.Stringify.valueAlloc(self.gpa, data, .{}) catch return;
        defer self.gpa.free(json);
        self.outbox.event(name, json);
    }

    /// The theme to the page (`theme`) and the window (the `theme` job).
    fn sendTheme(self: *App) void {
        const data = std.json.Stringify.valueAlloc(self.gpa, self.theme(), .{}) catch return;
        defer self.gpa.free(data);
        self.outbox.event("theme", data);
        self.queue(.{ .theme = self.theme().dark }) catch {};
    }

    fn saveSettings(self: *App, next: settingsfile.Settings) !void {
        var root = try std.Io.Dir.cwd().openDir(self.base.io, self.base.layout.root, .{});
        defer root.close(self.base.io);
        try settingsfile.save(self.base.io, root, next);
    }
};

/// A folder with nothing set up. A state.zon that can't be read isn't one: the player isn't
/// walked through setup again over a damaged file; the facts tell them what to do instead.
fn isFirstLaunch(arena: std.mem.Allocator, base: worker.Base) bool {
    const facts = menu.gather(arena, base.io, base.layout, base.system, base.program.pid) catch return false;
    return !facts.set_up and !facts.damaged;
}

/// settings.zon from the ZZZPSTools folder; the defaults when there's no folder to read.
fn loadSettings(arena: std.mem.Allocator, base: worker.Base) settingsfile.Loaded {
    var root = std.Io.Dir.cwd().openDir(base.io, base.layout.root, .{}) catch return .{ .settings = .{}, .damaged = false };
    defer root.close(base.io);
    return settingsfile.load(arena, base.io, root);
}

/// The page's words for a command that failed: its refusal, or the program's own words, or a
/// code to report. The window uses them for a job that failed too. `failure` is the look's own
/// last network failure: when it caused `err`, the words name its site.
pub fn failureText(scratch: std.mem.Allocator, err: anyerror, failure: ?*const net_mod.Failure) []const u8 {
    if (commands.refusal(err)) |text| return text;
    if (words.reasonText(scratch, err, failure) catch null) |text| return text;
    if (words.text(err)) |text| return text;
    return std.fmt.allocPrint(scratch, "Something unexpected went wrong. If it keeps happening, report it with this code: {s}", .{@errorName(err)}) catch "Something unexpected went wrong.";
}

/// A look on a thread of its own, with its own arena; it posts its reply when done.
const LookRun = struct {
    arena: std.heap.ArenaAllocator,
    outbox: *worker.Outbox,
    run: *const fn (look: worker.Look, args: std.json.Value) anyerror![]const u8,
    look: worker.Look = undefined,
    /// Where the look's network keeps its last failure.
    failure: ?net_mod.Failure = null,
    /// The look's own record of the local git copies, in its arena.
    copies: net_mod.Copies = undefined,
    id: std.json.Value = .null,
    args: std.json.Value = .null,
    thread: std.Thread = undefined,
    /// Set as the thread's last step; App joins it then.
    done: std.atomic.Value(bool) = .init(false),

    /// `text` is the page's message, copied: its id and args are the look's.
    fn start(app: *App, run: *const fn (worker.Look, std.json.Value) anyerror![]const u8, text: []const u8) !void {
        const self = try app.gpa.create(LookRun);
        errdefer app.gpa.destroy(self);
        self.* = .{ .arena = .init(app.gpa), .outbox = app.outbox, .run = run };
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        const message = try std.json.parseFromSliceLeaky(std.json.Value, a, try a.dupe(u8, text), .{});
        self.id = message.object.get("id") orelse .null;
        self.args = message.object.get("args") orelse .null;
        self.copies = .{ .root = app.base.layout.root, .allocator = a };
        self.look = app.lookWith(a, &self.failure, &self.copies);
        try app.running.ensureUnusedCapacity(app.gpa, 1);
        self.thread = try std.Thread.spawn(.{}, main, .{self});
        app.running.appendAssumeCapacity(self);
    }

    fn main(self: *LookRun) void {
        const a = self.arena.allocator();
        const posted = if (self.run(self.look, self.args)) |data|
            std.json.Stringify.valueAlloc(a, .{ .reply = self.id, .ok = true, .data = commands.Raw{ .text = data } }, .{})
        else |err|
            std.json.Stringify.valueAlloc(a, .{ .reply = self.id, .ok = false, .text = failureText(a, err, if (self.failure) |*f| f else null) }, .{});
        if (posted) |text| self.outbox.post(text) else |_| {}
        self.arena.deinit();
        self.done.store(true, .release);
    }
};

// ---------------------------------------------------------------------------------------------
// Tests

const testing = @import("../testing.zig");
const zift = @import("zift");
const logger_mod = @import("../logger.zig");
const loggersetup = @import("../loggersetup.zig");
const setup = @import("../setup.zig");
const hosts = @import("../hosts.zig");
const older = @import("../older.zig");
const status = @import("../status.zig");
const wording = @import("wording.zig");
const Recorder = @import("../events.zig").Recorder;
const World = setup.World;
const gamecheck = @import("../gamecheck.zig");
const gameinfo = @import("../gameinfo.zig");
const picture = @import("../picture.zig");

fn fixedClock(_: ?*anyopaque) log_mod.Clock.Now {
    return .{
        .local = .{ .year = 2026, .month = 10, .day = 15, .hour = 14, .minute = 2, .second = 11 },
        .utc = .{ .year = 2026, .month = 10, .day = 15, .hour = 18, .minute = 2, .second = 11 },
    };
}

fn fixedNow(_: std.Io) i64 {
    return 1790622917;
}

/// Tests: pictures kept as they came, with no Windows picture tools.
fn keptAsTheyCame(_: std.mem.Allocator, bytes: []const u8, ext: gameinfo.Ext) error{OutOfMemory}!picture.Shrunk {
    return .{ .bytes = bytes, .ext = ext };
}

/// An App on a made-up ZZZPSTools folder (`setup.World`), with the page played by a `PageDouble`.
pub const Fixture = struct {
    /// The world's memory and what the test reads back.
    arena: std.heap.ArenaAllocator,
    world: *World,
    page: worker.PageDouble,
    app: App,
    last_id: i64 = 0,
    /// The paths the window hands over with the next message.
    dropped: []const []const u8 = &.{},

    /// In place, since the page's outbox points back into it. Looks run at once.
    pub fn init(self: *Fixture) !void {
        self.arena = .init(std.testing.allocator);
        errdefer self.arena.deinit();
        self.world = try World.init(self.arena.allocator());
        errdefer self.world.deinit();
        self.page.init(std.testing.allocator, std.testing.io);
        errdefer self.page.deinit();
        self.last_id = 0;
        self.app = try App.init(std.testing.allocator, self.base(), &self.page.outbox, false);
        self.app.looks = .inline_for_tests;
        // Tests of the update checks turn them on, and so do tests of the check when it opens.
        self.app.checks = .off;
        self.app.start_check = .off;
    }

    pub fn deinit(self: *Fixture) void {
        self.app.deinit();
        self.page.deinit();
        self.world.deinit();
        self.arena.deinit();
    }

    /// Closes the App and opens a fresh one, as opening the window again does. Checks run as before.
    fn reopen(self: *Fixture, windows_dark: bool) !void {
        const checks = self.app.checks;
        const start_check = self.app.start_check;
        self.app.deinit();
        // The new App's worker numbers its tasks and questions from 1 again.
        self.page.last_asked = 0;
        self.page.last_ended = 0;
        self.app = try App.init(std.testing.allocator, self.base(), &self.page.outbox, windows_dark);
        self.app.looks = .inline_for_tests;
        self.app.checks = checks;
        self.app.start_check = start_check;
    }

    fn base(self: *Fixture) worker.Base {
        const world = self.world;
        return .{
            .io = std.testing.io,
            .layout = .{ .root = world.root },
            .net = world.fake.net(),
            .runner = world.builds.runner(),
            .system = world.system.system(),
            .program = .{ .pid = 100, .path = "C:\\ZZZPSTools\\ZZZPSTools.exe" },
            .clock = .{ .nowFn = fixedClock },
            .version = "0.1.0",
            .windows = "10.0.26200",
            .now = fixedNow,
            .free_space = world.free_space,
            .offered = world.offered,
            .shrink = keptAsTheyCame,
        };
    }

    /// The page sends `text`, as the window hands it over.
    fn send(self: *Fixture, text: []const u8) void {
        var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer scratch.deinit();
        self.app.handle(scratch.allocator(), text, self.dropped);
    }

    /// The window's 2-second timer.
    fn tick(self: *Fixture) void {
        var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer scratch.deinit();
        self.app.tick(scratch.allocator());
    }

    /// The page calls `name` with `args_json` (none when null) and gets the reply's JSON text.
    pub fn call(self: *Fixture, name: []const u8, args_json: ?[]const u8) ![]const u8 {
        self.last_id += 1;
        const a = self.arena.allocator();
        const text = if (args_json) |args|
            try std.fmt.allocPrint(a, "{{\"call\":\"{s}\",\"id\":{d},\"args\":{s}}}", .{ name, self.last_id, args })
        else
            try std.fmt.allocPrint(a, "{{\"call\":\"{s}\",\"id\":{d}}}", .{ name, self.last_id });
        self.send(text);
        return self.page.replyTo(self.last_id);
    }

    /// `call`, expecting an ok reply: its data, as JSON text.
    pub fn ok(self: *Fixture, name: []const u8, args_json: ?[]const u8) ![]const u8 {
        const reply = try self.call(name, args_json);
        const prefix = try std.fmt.allocPrint(self.arena.allocator(), "{{\"reply\":{d},\"ok\":true,\"data\":", .{self.last_id});
        if (!std.mem.startsWith(u8, reply, prefix)) {
            std.debug.print("\n== expected an ok reply, got ==\n{s}\n", .{reply});
            return error.TestExpectedOk;
        }
        return reply[prefix.len .. reply.len - 1];
    }

    /// `call`, expecting a refusal that says `text`.
    pub fn refused(self: *Fixture, name: []const u8, args_json: ?[]const u8, text: []const u8) !void {
        const reply = try self.call(name, args_json);
        const want = try std.fmt.allocPrint(self.arena.allocator(), "{{\"reply\":{d},\"ok\":false,\"text\":{f}}}", .{ self.last_id, std.json.fmt(text, .{}) });
        try std.testing.expectEqualStrings(want, reply);
    }

    /// The jobs the window would run now.
    fn jobs(self: *Fixture) ![]Job {
        return self.app.takeJobs(self.arena.allocator());
    }

    /// settings.zon as it is on disk.
    fn saved(self: *Fixture) !settingsfile.Loaded {
        var root = try std.Io.Dir.cwd().openDir(std.testing.io, self.world.root, .{});
        defer root.close(std.testing.io);
        return settingsfile.load(self.arena.allocator(), std.testing.io, root);
    }

    fn writeRoot(self: *Fixture, name: []const u8, data: []const u8) !void {
        const path = try std.fs.path.join(self.arena.allocator(), &.{ "ZZZPSTools", name });
        try self.world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
    }

    fn activityText(self: *Fixture) ![]const u8 {
        return self.app.shared.activity.copyText(self.arena.allocator());
    }

    /// Runs the task `name` from the page, answering its questions with `answers` (JSON values)
    /// in order, and gives its outcome once its thread is done.
    fn runTask(self: *Fixture, name: []const u8, answers: []const []const u8) ![]const u8 {
        try std.testing.expectEqualStrings("null", try self.ok(name, null));
        for (answers) |value| {
            const asked = try self.page.question();
            const args = try std.fmt.allocPrint(self.arena.allocator(), "{{\"question\":{d},\"kind\":\"answer\",\"value\":{s}}}", .{ asked.id, value });
            try std.testing.expectEqualStrings("null", try self.ok("answer", args));
        }
        const end = try self.page.ended();
        self.app.shared.worker.join();
        return end.object.get("outcome").?.string;
    }

    /// How many `close` jobs the window has now.
    fn closes(self: *Fixture) !usize {
        var found: usize = 0;
        for (try self.jobs()) |job| {
            if (job == .close) found += 1;
        }
        return found;
    }
};

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("\n== expected to find ==\n{s}\n== in ==\n{s}\n==\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

/// The game folder as state.zon names it.
fn gameFolder(world: *World) ![]const u8 {
    return (try world.state()).game.?.folder;
}

/// Keeps the logger `bytes` as setup would: in the game folder, recorded, with ZZZPSTools' copy.
fn keepLogger(world: *World, bytes: []const u8) !void {
    const io = std.testing.io;
    var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
    defer root.close(io);
    var current = try world.state();
    var quiet: Recorder = .init(world.allocator, &.{});
    const ctx = world.context(&quiet);
    try loggersetup.install(setup.loggerContext(ctx), root, &current, .{
        .game = current.game.?,
        .game_version = "CNBetaWin3.3.4",
        .patch_dir = try ctx.layout.path(world.allocator, &.{ "builds", current.active.?.folder, "patch" }),
    }, bytes);
    if (!current.combat_logger) return error.NotKept;
}

/// A world set up with a live audio copy, so Delete the copy asks before it deletes.
fn withLiveCopy(f: *Fixture) !void {
    _ = try f.world.installed();
    _ = try testing.writeLiveCopy(f.arena.allocator(), std.testing.io, try gameFolder(f.world));
}

const delete_question = "Delete the live audio copy (20 bytes)? Turning live audio on again copies it again.";
const live_sfx = "game/live-audio/live/StreamingAssets/Windows/Full/SoundBank_SFX_0.pck";

test "the page's messages are answered by name, and anything else isn't understood" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    // A command in the table answers its call, by the call's id.
    try std.testing.expectEqualStrings("[]", try f.ok("activity", null));
    // A field the page adds that ZZZPSTools doesn't know is ignored.
    f.send("{\"call\":\"activity\",\"id\":40,\"args\":{},\"later\":1}");
    try std.testing.expectEqualStrings("{\"reply\":40,\"ok\":true,\"data\":[]}", try f.page.replyTo(40));
    // A call that isn't in the table.
    try f.refused("nope", "{}", "ZZZPSTools didn't understand that message.");
    // A message that isn't JSON, or has no call: an error event, and no reply.
    const said = "{\"event\":\"error\",\"data\":{\"text\":\"ZZZPSTools didn't understand that message.\"}}";
    for ([_][]const u8{ "not json", "[1,2]", "{\"id\":4}", "{\"call\":5,\"id\":6}" }, 1..) |text, n| {
        f.send(text);
        try std.testing.expectEqual(n, f.page.count(said));
    }
    try std.testing.expectEqual(@as(usize, 0), f.page.count("\"reply\":4,"));
    try std.testing.expectEqual(@as(usize, 0), f.page.count("\"reply\":6,"));
}

test "hello tells the page everything it draws first" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();

    const first = try f.ok("hello", null);
    const want = try std.fmt.allocPrint(a, "{{\"version\":\"0.1.0\",\"theme\":{{\"setting\":\"follow\",\"dark\":false}},\"facts\":{s},\"task\":null,\"latest\":null,\"first\":true,\"screen\":\"welcome\"}}", .{try menu.json(a, .{}, null, .{})});
    try std.testing.expectEqualStrings(want, first);

    // Light picked while Windows is dark, and a line in the Activity.
    try f.writeRoot(settingsfile.file_name, ".{ .theme = .light }");
    try f.reopen(true);
    f.app.shared.activity.add(.{ .hour = 9, .minute = 5, .second = 3 }, .success, "Done.");
    const second = try f.ok("hello", null);
    try expectContains(second, "\"theme\":{\"setting\":\"light\",\"dark\":false}");
    try expectContains(second, "\"latest\":{\"time\":\"09:05:03\",\"level\":\"success\",\"text\":\"Done.\"}");
}

test "settings.set saves settings.zon, and the theme reaches the window" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    // Where the window was is kept through every change.
    f.app.remember(.{ .x = -1200, .y = 40, .width = 1280, .height = 860, .maximized = true });
    try std.testing.expectEqual(@as(i32, -1200), (try f.saved()).settings.window.?.x);

    try std.testing.expectEqualStrings("null", try f.ok("settings.set", "{\"theme\":\"dark\"}"));
    var saved = (try f.saved()).settings;
    try std.testing.expectEqual(settingsfile.Theme.dark, saved.theme);
    try std.testing.expect(saved.window.?.maximized);
    try std.testing.expectEqual(@as(usize, 1), f.page.count("{\"event\":\"theme\",\"data\":{\"setting\":\"dark\",\"dark\":true}}"));
    var jobs = try f.jobs();
    try std.testing.expectEqual(@as(usize, 1), jobs.len);
    try std.testing.expect(jobs[0].theme);

    // Not the theme: nothing for the window.
    try std.testing.expectEqualStrings("null", try f.ok("settings.set", "{\"show_updates\":false}"));
    saved = (try f.saved()).settings;
    try std.testing.expect(!saved.show_updates);
    try std.testing.expectEqual(settingsfile.Theme.dark, saved.theme);
    try std.testing.expectEqual(@as(usize, 0), (try f.jobs()).len);

    // Windows' own theme matters only while the window follows it.
    f.app.windowsThemeChanged(true);
    try std.testing.expectEqual(@as(usize, 0), (try f.jobs()).len);
    try std.testing.expectEqualStrings("null", try f.ok("settings.set", "{\"theme\":\"follow\"}"));
    try std.testing.expectEqual(@as(usize, 1), f.page.count("{\"event\":\"theme\",\"data\":{\"setting\":\"follow\",\"dark\":true}}"));
    jobs = try f.jobs();
    try std.testing.expectEqual(@as(usize, 1), jobs.len);
    try std.testing.expect(jobs[0].theme);
    f.app.windowsThemeChanged(false);
    try std.testing.expectEqual(@as(usize, 1), f.page.count("{\"event\":\"theme\",\"data\":{\"setting\":\"follow\",\"dark\":false}}"));
    jobs = try f.jobs();
    try std.testing.expectEqual(@as(usize, 1), jobs.len);
    try std.testing.expect(!jobs[0].theme);

    // Something the page can't mean changes nothing.
    try f.refused("settings.set", "{\"theme\":\"purple\"}", "ZZZPSTools didn't understand that message.");
    try f.refused("settings.set", "{\"show_updates\":\"yes\"}", "ZZZPSTools didn't understand that message.");
    try f.refused("settings.set", null, "ZZZPSTools didn't understand that message.");
    saved = (try f.saved()).settings;
    try std.testing.expectEqual(settingsfile.Theme.follow, saved.theme);
    try std.testing.expect(!saved.show_updates);
    try std.testing.expectEqual(@as(i32, -1200), saved.window.?.x);
}

test "Updates for other servers can't be turned on while Show new updates is off" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try std.testing.expectEqualStrings("null", try f.ok("settings.set", "{\"show_updates\":false}"));
    try f.refused("settings.set", "{\"other_updates\":true}", "Turn on Show new updates first.");
    try std.testing.expect(!(try f.saved()).settings.other_updates);

    // Both at once is fine.
    try std.testing.expectEqualStrings("null", try f.ok("settings.set", "{\"show_updates\":true,\"other_updates\":true}"));
    var saved = (try f.saved()).settings;
    try std.testing.expect(saved.show_updates and saved.other_updates);

    // Show new updates off again: Updates for other servers stays as picked, and doesn't count.
    try std.testing.expectEqualStrings("null", try f.ok("settings.set", "{\"show_updates\":false}"));
    saved = (try f.saved()).settings;
    try std.testing.expect(saved.other_updates);
    try std.testing.expect(!settingsfile.othersOn(saved));
}

test "Open the log opens ZZZPSTools.log, and says so when there isn't one" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.refused("log.open", null, "There's no ZZZPSTools.log yet.");
    try std.testing.expectEqual(@as(usize, 0), (try f.jobs()).len);

    try f.writeRoot(log_mod.file_name, "=== a ===\n");
    try std.testing.expectEqualStrings("null", try f.ok("log.open", null));
    const jobs = try f.jobs();
    try std.testing.expectEqual(@as(usize, 1), jobs.len);
    try std.testing.expectEqualStrings(try std.fs.path.join(f.arena.allocator(), &.{ f.world.root, "ZZZPSTools.log" }), jobs[0].open_file);
}

test "Open the licence opens LICENSE next to ZZZPSTools, or the licence's page" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try std.testing.expectEqualStrings("null", try f.ok("licence.open", null));
    var jobs = try f.jobs();
    try std.testing.expectEqual(@as(usize, 1), jobs.len);
    try std.testing.expectEqualStrings("https://www.gnu.org/licenses/agpl-3.0.html", jobs[0].open_url);

    try f.writeRoot("LICENSE", "GNU AFFERO GENERAL PUBLIC LICENSE\n");
    try std.testing.expectEqualStrings("null", try f.ok("licence.open", null));
    jobs = try f.jobs();
    try std.testing.expectEqual(@as(usize, 1), jobs.len);
    try std.testing.expectEqualStrings(try std.fs.path.join(f.arena.allocator(), &.{ f.world.root, "LICENSE" }), jobs[0].open_file);
}

test "Copy puts the Activity on the clipboard as text" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.app.shared.activity.add(.{ .hour = 14, .minute = 2, .second = 11 }, .info, "Ready.");
    f.app.shared.activity.add(.{ .hour = 14, .minute = 2, .second = 12 }, .failure, "The server didn't build.");

    // The window does the copying; nothing here touches the real clipboard.
    try std.testing.expectEqualStrings("null", try f.ok("activity.copy", null));
    const jobs = try f.jobs();
    try std.testing.expectEqual(@as(usize, 1), jobs.len);
    try std.testing.expectEqualStrings("14:02:11 Ready.\n14:02:12 Error: The server didn't build.\n", jobs[0].copy);
    // Show all lists them newest first.
    try std.testing.expectEqualStrings("[{\"time\":\"14:02:12\",\"level\":\"failure\",\"text\":\"The server didn't build.\"},{\"time\":\"14:02:11\",\"level\":\"info\",\"text\":\"Ready.\"}]", try f.ok("activity", null));
}

test "a task starts on the worker, and its label reaches the footer" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try withLiveCopy(&f);

    try std.testing.expectEqualStrings("null", try f.ok("liveaudio.delete", null));
    const asked = try f.page.question();
    try expectContains(asked.json, delete_question);
    // The question reached the page: the window flashes if it isn't in front.
    const jobs = try f.jobs();
    try std.testing.expectEqual(@as(usize, 1), jobs.len);
    try std.testing.expect(jobs[0] == .flash);
    f.tick();
    try std.testing.expectEqual(@as(usize, 1), f.page.count("\"task\":\"Settings needs an answer\""));
    // One task at a time.
    try f.refused("logger.on", null, "Settings is running. Wait for it to finish, or stop it first.");
    // An answer that doesn't fit, then one that does.
    try f.refused("answer", try std.fmt.allocPrint(f.arena.allocator(), "{{\"question\":{d},\"kind\":\"answer\",\"value\":\"maybe\"}}", .{asked.id}), "That answer doesn't fit the question.");
    try std.testing.expectEqualStrings("null", try f.ok("answer", try std.fmt.allocPrint(f.arena.allocator(), "{{\"question\":{d},\"kind\":\"answer\",\"value\":true}}", .{asked.id})));
    try std.testing.expectEqualStrings("done", (try f.page.ended()).object.get("outcome").?.string);
    f.app.shared.worker.join();
    try std.testing.expect(!f.world.exists(live_sfx));
    // The footer lets it go (the facts are read every other tick), and hello has the ended task.
    f.tick();
    f.tick();
    try std.testing.expectEqual(@as(usize, 1), f.page.count("\"task\":null,\"set_up\":true"));
    try expectContains(try f.ok("hello", null), "\"task\":{\"id\":1,\"name\":\"liveaudio.delete\",\"label\":\"Settings\",\"title\":\"Deleting the live audio copy\",\"screen\":\"settings\",\"state\":\"ended\"");
}

test "Stop from the page stops the task, and the window stays open" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try withLiveCopy(&f);

    try std.testing.expectEqualStrings("null", try f.ok("liveaudio.delete", null));
    _ = try f.page.question();
    try std.testing.expectEqualStrings("null", try f.ok("task.stop", null));
    try std.testing.expectEqualStrings("stopped", (try f.page.ended()).object.get("outcome").?.string);
    f.app.shared.worker.join();
    try std.testing.expect(f.world.exists(live_sfx));
    try std.testing.expectEqual(@as(usize, 0), try f.closes());
    // With nothing running, Stop does nothing.
    try std.testing.expectEqualStrings("null", try f.ok("task.stop", null));
}

const stopping_event = "{\"event\":\"stopping\",\"data\":{\"label\":\"Settings\",\"title\":\"Stopping Settings\u{2026}\",\"text\":\"The window closes when it has stopped. A download or build already under way finishes first.\"}}";

fn hintsFileThenFails(ctx: setup.Context, _: std.json.Value) anyerror!void {
    ctx.events.hint(.{ .file = .{ .label = "Open build log", .path = "D:\\x\\build.log" } });
    return error.SiteBlocked;
}

fn failsPlainly(_: setup.Context, _: std.json.Value) anyerror!void {
    return error.SiteBlocked;
}

fn testRow(run: *const fn (setup.Context, std.json.Value) anyerror!void) worker.Task {
    return .{ .name = "t", .label = "Test", .title = "Testing", .screen = "settings", .run = run };
}

test "Open build log opens the file the task offered" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.app.shared.worker.start(testRow(&hintsFileThenFails), "");
    try std.testing.expectEqualStrings("failed", (try f.page.ended()).object.get("outcome").?.string);
    f.app.shared.worker.join();
    try std.testing.expectEqualStrings("null", try f.ok("task.file", null));
    const jobs = try f.jobs();
    try std.testing.expectEqual(@as(usize, 1), jobs.len);
    try std.testing.expectEqualStrings("D:\\x\\build.log", jobs[0].open_file);

    // The next task offered nothing.
    try f.app.shared.worker.start(testRow(&failsPlainly), "");
    _ = try f.page.ended();
    f.app.shared.worker.join();
    try f.refused("task.file", null, "There's no file to open.");
    try std.testing.expectEqual(@as(usize, 0), (try f.jobs()).len);
}

test "Try again and Copy answer from the latest task" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try f.refused("task.again", null, "There's nothing to run again.");
    try f.app.shared.worker.start(testRow(&failsPlainly), "");
    _ = try f.page.ended();
    f.app.shared.worker.join();
    try std.testing.expectEqualStrings("null", try f.ok("task.copy", null));
    const jobs = try f.jobs();
    try std.testing.expectEqual(@as(usize, 1), jobs.len);
    try std.testing.expectEqualStrings("Testing\nError: ", jobs[0].copy[0..15]);
    try std.testing.expectEqualStrings("null", try f.ok("task.again", null));
    _ = try f.page.ended();
    f.app.shared.worker.join();
}

fn endsDone(_: setup.Context, _: std.json.Value) anyerror!void {}

test "Try again is refused when the latest task's ending offers none" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    // A task that finished well has no Try again.
    try f.app.shared.worker.start(testRow(&endsDone), "");
    _ = try f.page.ended();
    f.app.shared.worker.join();
    try f.refused("task.again", null, "There's nothing to run again.");

    // A Settings row ends with Done only, even when it fails.
    var row = testRow(&failsPlainly);
    row.ends.again = null;
    try f.app.shared.worker.start(row, "");
    _ = try f.page.ended();
    f.app.shared.worker.join();
    try f.refused("task.again", null, "There's nothing to run again.");
}

test "a Stop for a task that has ended does nothing to the next" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try withLiveCopy(&f);

    try std.testing.expectEqualStrings("null", try f.ok("liveaudio.delete", null));
    const first = try f.page.question();
    try std.testing.expectEqualStrings("null", try f.ok("answer", try std.fmt.allocPrint(f.arena.allocator(), "{{\"question\":{d},\"kind\":\"answer\",\"value\":false}}", .{first.id})));
    _ = try f.page.ended();
    f.app.shared.worker.join();

    try std.testing.expectEqualStrings("null", try f.ok("liveaudio.delete", null));
    const second = try f.page.question();
    // The page's Stop was for task 1, which has ended: task 2 goes on asking.
    try std.testing.expectEqualStrings("null", try f.ok("task.stop", "{\"task\":1}"));
    const waiting = (try f.app.shared.worker.snapshot(f.arena.allocator())).?;
    try expectContains(waiting, "\"state\":\"asking\"");
    // A Stop for the running task stops it.
    try std.testing.expectEqualStrings("null", try f.ok("task.stop", "{\"task\":2}"));
    try std.testing.expectEqualStrings("stopped", (try f.page.ended()).object.get("outcome").?.string);
    f.app.shared.worker.join();
    _ = second;
    try std.testing.expect(f.world.exists(live_sfx));
}

test "closing with no task closes; during a task or a question it asks, then stops it and closes when it has ended" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try withLiveCopy(&f);

    try std.testing.expectEqual(Close.close, f.app.closeRequested());
    try std.testing.expectEqual(@as(usize, 0), (try f.jobs()).len);

    try std.testing.expectEqualStrings("null", try f.ok("liveaudio.delete", null));
    _ = try f.page.question();
    const closing = "{\"event\":\"closing\",\"data\":{\"label\":\"Settings\",\"title\":\"Settings is still working.\",\"text\":\"Stop it and close ZZZPSTools?\",\"keep\":\"Keep it running\",\"confirm\":\"Stop and close\"}}";
    try std.testing.expectEqual(Close.ask, f.app.closeRequested());
    try std.testing.expectEqual(@as(usize, 1), f.page.count(closing));
    // Keep it running: the next click on X asks again.
    try std.testing.expectEqualStrings("null", try f.ok("close.cancel", null));
    try std.testing.expectEqual(Close.ask, f.app.closeRequested());
    try std.testing.expectEqual(@as(usize, 2), f.page.count(closing));
    try std.testing.expectEqual(@as(usize, 0), f.page.count("\"event\":\"stopping\""));
    try std.testing.expectEqual(@as(usize, 0), try f.closes());

    // Stop and close: the question is cancelled, the task stops as Stop stops it, then the window closes.
    try std.testing.expectEqualStrings("null", try f.ok("close.confirm", null));
    try std.testing.expectEqual(@as(usize, 1), f.page.count(stopping_event));
    try std.testing.expectEqualStrings("stopped", (try f.page.ended()).object.get("outcome").?.string);
    f.app.shared.worker.join();
    try std.testing.expectEqual(@as(usize, 1), try f.closes());
    const logged = try f.world.tmp.dir.readFileAlloc(std.testing.io, "ZZZPSTools/" ++ log_mod.file_name, f.arena.allocator(), .limited(1 << 20));
    try std.testing.expect(std.mem.endsWith(u8, logged, "=== liveaudio.delete ended: stopped ===\n\n"));
    try std.testing.expect(f.world.exists(live_sfx));
}

test "a close box for a task that ends by itself is taken away" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try withLiveCopy(&f);

    try std.testing.expectEqualStrings("null", try f.ok("liveaudio.delete", null));
    const asked = try f.page.question();
    try std.testing.expectEqual(Close.ask, f.app.closeRequested());
    try std.testing.expectEqual(@as(usize, 0), f.page.count("{\"event\":\"closing\",\"data\":null}"));
    // The player says no in the task's own question; the task ends, and the box has no use now.
    try std.testing.expectEqualStrings("null", try f.ok("answer", try std.fmt.allocPrint(f.arena.allocator(), "{{\"question\":{d},\"kind\":\"answer\",\"value\":false}}", .{asked.id})));
    _ = try f.page.ended();
    f.app.shared.worker.join();
    try std.testing.expectEqual(@as(usize, 1), f.page.count("{\"event\":\"closing\",\"data\":null}"));
    try std.testing.expectEqual(@as(usize, 0), try f.closes());
    // The next click on X, with nothing running, closes.
    try std.testing.expectEqual(Close.close, f.app.closeRequested());
}

test "a second click on X while asking closes anyway" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try withLiveCopy(&f);

    try std.testing.expectEqualStrings("null", try f.ok("liveaudio.delete", null));
    _ = try f.page.question();
    try std.testing.expectEqual(Close.ask, f.app.closeRequested());
    // The page didn't show the box, so X is clicked again.
    try std.testing.expectEqual(Close.ask, f.app.closeRequested());
    try std.testing.expectEqual(@as(usize, 1), f.page.count("\"event\":\"closing\""));
    try std.testing.expectEqual(@as(usize, 1), f.page.count(stopping_event));
    try std.testing.expectEqualStrings("stopped", (try f.page.ended()).object.get("outcome").?.string);
    f.app.shared.worker.join();
    try std.testing.expectEqual(@as(usize, 1), try f.closes());
    try std.testing.expect(f.world.exists(live_sfx));
}

test "Windows shutting down stops the task without asking" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try withLiveCopy(&f);

    // No task: nothing to do, and nothing to wait for; Windows closes the window itself.
    try std.testing.expect(f.app.ending() == null);
    try std.testing.expect(f.app.waitForEnd(0));
    try std.testing.expectEqual(@as(usize, 0), (try f.jobs()).len);

    try std.testing.expectEqualStrings("null", try f.ok("liveaudio.delete", null));
    _ = try f.page.question();
    try std.testing.expectEqualStrings("Finishing the step it's on\u{2026}", f.app.ending() orelse return error.NothingToWaitFor);
    try std.testing.expectEqualStrings("stopped", (try f.page.ended()).object.get("outcome").?.string);
    f.app.shared.worker.join();
    try std.testing.expectEqual(@as(usize, 1), try f.closes());
    try std.testing.expectEqual(@as(usize, 0), f.page.count("\"event\":\"closing\""));
    try std.testing.expect(f.world.exists(live_sfx));
}

test "once the window has gone, a running task stops as Stop stops it, and is waited for" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try withLiveCopy(&f);

    // No task: nothing to do.
    f.app.stopAndWait();
    try std.testing.expectEqualStrings("null", try f.ok("liveaudio.delete", null));
    _ = try f.page.question();
    f.app.stopAndWait();
    // It has ended, and its thread is done, before this returns.
    try std.testing.expect(!f.app.shared.worker.busy());
    try std.testing.expect(f.app.shared.worker.thread == null);
    try std.testing.expectEqualStrings("stopped", (try f.page.ended()).object.get("outcome").?.string);
    const logged = try f.world.tmp.dir.readFileAlloc(std.testing.io, "ZZZPSTools/" ++ log_mod.file_name, f.arena.allocator(), .limited(1 << 20));
    try std.testing.expect(std.mem.endsWith(u8, logged, "=== liveaudio.delete ended: stopped ===\n\n"));
    try std.testing.expect(f.world.exists(live_sfx));
    // No close box: the window has gone already.
    try std.testing.expectEqual(@as(usize, 0), f.page.count("\"event\":\"closing\""));
}

test "Settings' tasks never tell the player to type a command" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const io = std.testing.io;
    const world = f.world;
    const game_path = try world.installed();
    try keepLogger(world, try logger_mod.fakeLogger(a, "CNBetaWin3.3.4", "a"));

    // Switch to the normal thaumiel.dll, then Turn it on.
    try std.testing.expectEqualStrings("done", try f.runTask("logger.off", &.{}));
    try std.testing.expectEqualStrings("done", try f.runTask("logger.on", &.{}));
    // Use a newer file made for another version, and "no".
    try testing.writeGame(a, io, game_path, "CNBetaWin3.4.2");
    const newer = try world.at("newer.dll");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = newer, .data = try logger_mod.fakeLogger(a, "CNBetaWin3.4.1", "b") });
    const newer_json = try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(newer, .{})});
    try std.testing.expectEqualStrings("done", try f.runTask("logger.file", &.{ newer_json, "false" }));
    // Delete the copy, yes.
    _ = try testing.writeLiveCopy(a, io, game_path);
    try std.testing.expectEqualStrings("done", try f.runTask("liveaudio.delete", &.{"true"}));

    // Each of them while another command holds run.lock: update, then a running run.
    _ = try testing.writeLiveCopy(a, io, game_path);
    world.system.others = &.{.{ .pid = 900, .name = "ZZZPSTools.exe" }};
    for ([_][]const u8{ "update", "run" }) |holder| {
        try f.writeRoot("run.lock", try std.fmt.allocPrint(a, ".{{ .command = .{s}, .pid = 900, .program = \"ZZZPSTools.exe\" }}", .{holder}));
        for ([_][]const u8{ "logger.on", "logger.off", "logger.file", "liveaudio.delete" }) |name| {
            try std.testing.expectEqualStrings("failed", try f.runTask(name, &.{}));
        }
    }
    // Kaysanrooms (with voices): Put in the live game's voices refuses the same way.
    {
        var current = try world.state();
        current.active.?.selection.source = .kaysanrooms;
        var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
        defer root.close(io);
        try state_mod.save(io, root, current);
    }
    for ([_][]const u8{ "update", "run" }) |holder| {
        try f.writeRoot("run.lock", try std.fmt.allocPrint(a, ".{{ .command = .{s}, .pid = 900, .program = \"ZZZPSTools.exe\" }}", .{holder}));
        try std.testing.expectEqualStrings("failed", try f.runTask("voices.import", &.{}));
    }

    // The window's own words were used...
    const shown = try f.activityText();
    try expectContains(shown, "The combat logger is off. Turn it on again here in Settings.");
    try expectContains(shown, "A logger made for CNBetaWin3.4.2 can be picked with Use a newer file.");
    try expectContains(shown, "ZZZPSTools is busy with update in another window. Wait for it to finish, then try again.");
    try expectContains(shown, "The servers are running. Stop them first, in the command-line window they were started from.");
    try std.testing.expect(f.page.saw("\"label\":\"The combat logger file (its thaumiel.dll)\""));
    // ...and no Activity line, question or anything else the page got names a command or a key.
    var lines = std.mem.splitScalar(u8, shown, '\n');
    while (lines.next()) |line| {
        if (wording.namesCommand(line)) {
            std.debug.print("the Activity names a command: {s}\n", .{line});
            return error.NamesCommand;
        }
    }
    for (f.page.messages.items) |message| {
        if (wording.namesCommand(message)) {
            std.debug.print("the page got a command: {s}\n", .{message});
            return error.NamesCommand;
        }
    }
}

test "a damaged state.zon is said once, and the window carries on" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.writeRoot(state_mod.file_name, "this is not a state file");
    const warning = "state.zon is damaged, so the window can't tell what's installed. Rename it, then set up again.";

    f.tick();
    f.tick();
    try expectContains(try f.ok("hello", null), "\"set_up\":false");
    _ = try f.ok("facts", null);
    f.tick();
    try std.testing.expectEqualStrings("14:02:11 Warning: " ++ warning ++ "\n", try f.activityText());
    try std.testing.expectEqual(@as(usize, 1), f.page.count("{\"event\":\"activity\",\"data\":[{\"time\":\"14:02:11\",\"level\":\"warning\",\"text\":\"" ++ warning ++ "\"}]}"));
    try std.testing.expectEqual(@as(usize, 1), f.page.count("{\"event\":\"facts\","));
}

var quiet_ms: std.atomic.Value(i64) = .init(0);
var quiet_release: std.atomic.Value(bool) = .init(false);

fn quietClock(_: std.Io) i64 {
    return quiet_ms.load(.monotonic);
}

/// Says nothing and shows no progress until the test lets it go; gives up after 5 s.
fn staysQuiet(ctx: setup.Context, _: std.json.Value) anyerror!void {
    for (0..500) |_| {
        if (quiet_release.load(.acquire)) return;
        try ctx.io.sleep(.fromMilliseconds(10), .awake);
    }
}

test "every tick refreshes a quiet task's time, and the facts are read every other tick" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    quiet_ms.store(0, .monotonic);
    quiet_release.store(false, .release);
    f.app.shared.worker.base.ms = quietClock;
    try f.app.shared.worker.start(.{ .name = "quiet", .label = "Quiet", .title = "Waiting", .screen = "settings", .run = &staysQuiet }, "");

    // The first tick reads the facts; a task that is quiet gets its time said.
    f.tick();
    try std.testing.expectEqual(@as(usize, 1), f.page.count("{\"event\":\"facts\","));
    try std.testing.expect(f.page.saw("\"waiting\":null"));
    // The facts are read every other tick: a damaged state.zon is only found by the third.
    try f.writeRoot(state_mod.file_name, "this is not a state file");
    quiet_ms.store(3_000, .monotonic);
    f.tick();
    try std.testing.expect(f.page.saw("\"waiting\":\"3 s so far\""));
    try std.testing.expectEqualStrings("", try f.activityText());
    quiet_ms.store(5_000, .monotonic);
    f.tick();
    try std.testing.expect(f.page.saw("\"waiting\":\"5 s so far\""));
    try expectContains(try f.activityText(), "state.zon is damaged");

    quiet_release.store(true, .release);
    f.app.shared.worker.join();
}

test "only a finished Update ZZZPSTools reopens the window" {
    try std.testing.expect(reopensAfter("update.tool", .done));
    try std.testing.expect(!reopensAfter("update.tool", .failed));
    try std.testing.expect(!reopensAfter("update.tool", .cancelled));
    try std.testing.expect(!reopensAfter("update.tool", .stopped));
    try std.testing.expect(!reopensAfter("update", .done));
}

test "the window says once which version it was updated from" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.writeRoot("update-done.txt", "0.2.0\n0.2.1\n");
    try f.reopen(false);
    try std.testing.expectEqualStrings("14:02:11 ZZZPSTools was updated from 0.2.0 to 0.2.1.\n", try f.activityText());
    try std.testing.expect(!f.world.exists("ZZZPSTools/update-done.txt"));
    try f.reopen(false);
    try std.testing.expectEqualStrings("", try f.activityText());
}

test "a damaged settings.zon is said at start, and Settings are back to their defaults" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.writeRoot(settingsfile.file_name, "not zon");
    try f.reopen(false);
    const warning = "settings.zon couldn't be read, so Settings are back to their defaults.";

    try std.testing.expectEqualStrings("14:02:11 Warning: " ++ warning ++ "\n", try f.activityText());
    const first = try f.ok("hello", null);
    try expectContains(first, "\"theme\":{\"setting\":\"follow\",\"dark\":false}");
    try expectContains(first, "\"latest\":{\"time\":\"14:02:11\",\"level\":\"warning\",\"text\":\"" ++ warning ++ "\"}");
    try expectContains(try f.ok("settings", null), "{\"theme\":\"follow\",\"show_updates\":true,\"other_updates\":false,");
    _ = try f.ok("hello", null);
    try std.testing.expectEqualStrings("14:02:11 Warning: " ++ warning ++ "\n", try f.activityText());
}

test "a hundred hellos and ticks leave nothing allocated" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // Looks on threads of their own, as in the window.
    f.app.looks = .threads;
    f.world.system.others = &.{.{ .pid = 900, .name = "ZZZPSTools.exe" }};
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    for (0..100) |n| {
        // Servers started from a terminal come and go, so each tick has new facts.
        if (n % 2 == 0) {
            try f.writeRoot("run.lock", ".{ .command = .run, .pid = 900, .program = \"ZZZPSTools.exe\" }");
        } else {
            try f.world.tmp.dir.deleteFile(std.testing.io, "ZZZPSTools/run.lock");
        }
        // The facts are read every other tick: this one reads them, the next doesn't.
        f.app.tick(scratch.allocator());
        f.app.tick(scratch.allocator());
        _ = scratch.reset(.retain_capacity);
        _ = try f.ok("hello", null);
        if (n % 10 == 0) try expectContains(try f.ok("settings", null), "\"version\":\"0.1.0\"");
    }
    try std.testing.expectEqual(@as(usize, 100), f.page.count("{\"event\":\"facts\","));
    // A look still running when the window closes is waited for.
    f.send("{\"call\":\"settings\",\"id\":999}");
}

test "the first launch is for a folder with nothing set up" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try expectContains(try f.ok("hello", null), "\"first\":true,\"screen\":\"welcome\"}");

    // Something set up: the later launches open on Play.
    _ = try f.world.installed();
    try f.reopen(false);
    try expectContains(try f.ok("hello", null), "\"first\":false,\"screen\":\"play\"}");

    // A state.zon that can't be read is no reason to walk a player through setup again.
    try f.world.tmp.dir.deleteFile(std.testing.io, "ZZZPSTools/state.zon");
    try f.writeRoot(state_mod.file_name, "this is not a state file");
    try f.reopen(false);
    try expectContains(try f.ok("hello", null), "\"first\":false,\"screen\":\"play\"}");
}

test "a first launch whose setup fails can try again and go back to the start" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // No version list to download, and none saved.
    f.world.fake.pages.clearRetainingCapacity();

    try std.testing.expectEqualStrings("failed", try f.runTask("setup.first", &.{}));
    const hello = try f.ok("hello", null);
    try expectContains(hello, "\"name\":\"setup.first\",\"label\":\"Setup\",\"title\":\"Setting up ZZZPSTools\",\"screen\":\"welcome\",\"state\":\"ended\"");
    try expectContains(hello, "\"heading\":\"Setup stopped with an error\",\"unchanged\":null,\"carry_on\":null,\"again\":\"Try again\",\"back\":\"Back to the start\"");
    try expectContains(hello, "\"first\":true,\"screen\":\"welcome\"}");
    try f.refused("welcome.done", null, "ZZZPSTools isn't set up yet.");

    // Try again runs the same row again.
    try std.testing.expectEqualStrings("null", try f.ok("task.again", null));
    _ = try f.page.ended();
    f.app.shared.worker.join();
    try expectContains(try f.ok("hello", null), "\"name\":\"setup.first\"");
    try expectContains(try f.ok("hello", null), "\"first\":true,");
}

test "a setup finished in a terminal ends the first launch" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try expectContains(try f.ok("hello", null), "\"first\":true,");

    // Nothing is set up yet: a tick changes nothing.
    f.tick();
    try std.testing.expectEqual(@as(usize, 0), f.page.count("\"event\":\"first\""));

    _ = try f.world.installed();
    f.tick();
    f.tick();
    try std.testing.expectEqual(false, (try f.page.nextEvent("first")).bool);
    try std.testing.expectEqual(@as(usize, 1), f.page.count("\"event\":\"first\""));
    try expectContains(try f.ok("hello", null), "\"first\":false,\"screen\":\"play\"}");
}

test "a setup finished in a terminal ends the first launch after the window's own setup failed" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // The window's own setup is cancelled at its first question.
    try std.testing.expectEqualStrings("null", try f.ok("setup.first", null));
    const asked = try f.page.question();
    const cancel = try std.fmt.allocPrint(f.arena.allocator(), "{{\"question\":{d},\"kind\":\"cancel\"}}", .{asked.id});
    try std.testing.expectEqualStrings("null", try f.ok("answer", cancel));
    try std.testing.expectEqualStrings("cancelled", (try f.page.ended()).object.get("outcome").?.string);
    f.app.shared.worker.join();
    f.tick();
    f.tick();
    try std.testing.expectEqual(@as(usize, 0), f.page.count("\"event\":\"first\""));

    // The player sets up in a terminal instead.
    _ = try f.world.installed();
    f.tick();
    f.tick();
    try std.testing.expectEqual(false, (try f.page.nextEvent("first")).bool);
    try expectContains(try f.ok("hello", null), "\"first\":false,\"screen\":\"play\"}");
}

test "a first launch's own setup ends it only when the player goes to Play" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const game_path = try f.world.at("game");
    try testing.writeGame(a, std.testing.io, game_path, "CNBetaWin3.3.4");

    const game = try std.json.Stringify.valueAlloc(a, game_path, .{});
    const answers = [_][]const u8{ "0", "0", "0", game, "false", "false" };
    try std.testing.expectEqualStrings("done", try f.runTask("setup.first", &answers));
    // The setup is done, but the window's first launch carries on to its ending page.
    f.tick();
    f.tick();
    try std.testing.expectEqual(@as(usize, 0), f.page.count("\"event\":\"first\""));
    try expectContains(try f.ok("hello", null), "\"first\":true,\"screen\":\"welcome\"}");

    try std.testing.expectEqualStrings("null", try f.ok("welcome.done", null));
    try std.testing.expectEqual(false, (try f.page.nextEvent("first")).bool);
    try expectContains(try f.ok("hello", null), "\"first\":false,\"screen\":\"play\"}");
}

test "Open this folder opens the ZZZPSTools folder, and the welcome page asks the folder check" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try std.testing.expectEqualStrings("null", try f.ok("folder.open", null));
    const jobs = try f.jobs();
    try std.testing.expectEqual(@as(usize, 1), jobs.len);
    try std.testing.expectEqualStrings(f.world.root, jobs[0].open_folder);
    try std.testing.expectEqualStrings("{\"folder_problem\":null}", try f.ok("welcome", null));
}

const players_mod = @import("../players.zig");
const items_mod = @import("../items.zig");
const savefile = @import("../savefile.zig");
const layout_mod = @import("../layout.zig");

/// Made-up accounts that have logged in, a 15-byte save for each of `saved`, the sample tables
/// in the active server's source, and an imported save (no characters) as USD_700.bin.
fn withSaves(f: *Fixture, accounts: []const u64, saved: []const u32) ![]const u8 {
    const a = f.arena.allocator();
    const io = std.testing.io;
    const world = f.world;
    _ = try world.installed();
    try world.tmp.dir.createDirPath(io, "ZZZPSTools/data");
    var data = try world.tmp.dir.openDir(io, "ZZZPSTools/data", .{});
    defer data.close(io);
    try players_mod.writeSample(io, data, accounts, &.{ "tester", "friend" });
    for (saved) |uid| {
        try data.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "Persistent/LocalStorage/USD_{d}.bin", .{uid}), .data = try std.fmt.allocPrint(a, "old save of {d}", .{uid}) });
    }
    const selection = (try world.state()).active.?.selection;
    try items_mod.writeSampleSource(io, std.Io.Dir.cwd(), try (layout_mod.Layout{ .root = world.root }).serverSource(a, io, selection));
    try world.tmp.dir.writeFile(io, .{ .sub_path = "USD_700.bin", .data = try savefile.sample(a, .{ .characters = &.{} }) });
    return std.fmt.allocPrint(a, "{f}", .{std.json.fmt(try world.at("USD_700.bin"), .{})});
}

const new_characters_question = "Add the 2 new characters to UID 666's save? (Anby and Character 1991)";

test "Import a save runs in the window: the file, the player, the result and the new-characters question" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const path = try withSaves(&f, &.{1}, &.{666});

    try std.testing.expectEqualStrings("done", try f.runTask("import-save", &.{ path, "true", "true" }));
    try expectContains(try f.activityText(), "Imported USD_700.bin as UID 666's save.");
    try std.testing.expect(f.page.saw("\"label\":\"Save file (USD_<number>.bin)\""));
    try std.testing.expect(f.page.saw("\"path\":\"file\""));
    try std.testing.expect(f.page.saw("\"types\":[\".bin\"]"));
    try std.testing.expect(f.page.saw(new_characters_question));
    try std.testing.expect(f.page.saw("\"heading\":\"Save imported\""));
}

test "Cancel on the new-characters question keeps the import and adds nobody" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const path = try withSaves(&f, &.{1}, &.{666});

    try std.testing.expectEqualStrings("null", try f.ok("import-save", null));
    for ([_][]const u8{ path, "true" }) |value| {
        const asked = try f.page.question();
        const args = try std.fmt.allocPrint(a, "{{\"question\":{d},\"kind\":\"answer\",\"value\":{s}}}", .{ asked.id, value });
        try std.testing.expectEqualStrings("null", try f.ok("answer", args));
    }
    const last = try f.page.question();
    try expectContains(last.json, new_characters_question);
    try std.testing.expectEqualStrings("null", try f.ok("answer", try std.fmt.allocPrint(a, "{{\"question\":{d},\"kind\":\"cancel\"}}", .{last.id})));
    const end = try f.page.ended();
    f.app.shared.worker.join();
    try std.testing.expectEqualStrings("done", end.object.get("outcome").?.string);
    try std.testing.expectEqualStrings("Save imported", end.object.get("end").?.object.get("heading").?.string);

    const io = std.testing.io;
    const saved = try f.world.tmp.dir.readFileAlloc(io, "ZZZPSTools/data/Persistent/LocalStorage/USD_666.bin", a, .limited(64 * 1024));
    const imported = try f.world.tmp.dir.readFileAlloc(io, "USD_700.bin", a, .limited(64 * 1024));
    try std.testing.expectEqualSlices(u8, imported, saved);
}

test "Import a save while the servers run is refused before anything is asked" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    _ = try withSaves(&f, &.{1}, &.{666});
    f.world.system.others = &.{.{ .pid = 900, .name = "ZZZPSTools.exe" }};
    try f.writeRoot("run.lock", ".{ .command = .run, .pid = 900, .program = \"ZZZPSTools.exe\" }");

    try std.testing.expectEqualStrings("failed", try f.runTask("import-save", &.{}));
    try expectContains(try f.activityText(), "The servers are running. Stop them first, in the command-line window they were started from.");
    try std.testing.expect(!f.page.saw("\"question\":{"));
}

test "a player with no save is refused with the real reason" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const io = std.testing.io;
    const path = try withSaves(&f, &.{ 1, 2 }, &.{666});

    try std.testing.expectEqualStrings("failed", try f.runTask("import-save", &.{ path, "1" }));
    const shown = try f.activityText();
    try expectContains(shown, "UID 667 has no save yet: that account hasn't been saved on this server.");
    try expectContains(shown, "Log in once with it, close the game, then try again. Otherwise its first login would overwrite the imported save.");
    const old = try f.world.tmp.dir.readFileAlloc(io, "ZZZPSTools/data/Persistent/LocalStorage/USD_666.bin", a, .limited(1024));
    try std.testing.expectEqualStrings("old save of 666", old);
    try std.testing.expectError(error.FileNotFound, f.world.tmp.dir.statFile(io, "ZZZPSTools/data/Persistent/LocalStorage/USD_667.bin", .{}));
    // The engine explained the refusal itself, so the ending adds no "unchanged" line.
    try std.testing.expect(f.page.saw("\"unchanged\":null"));
}

test "Open backups folder opens it, making it when there's none yet" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const io = std.testing.io;
    try std.testing.expectError(error.FileNotFound, f.world.tmp.dir.statFile(io, "ZZZPSTools/backups", .{}));

    try std.testing.expectEqualStrings("null", try f.ok("backups.open", null));
    const stat = try f.world.tmp.dir.statFile(io, "ZZZPSTools/backups", .{});
    try std.testing.expect(stat.kind == .directory);
    const jobs = try f.jobs();
    try std.testing.expectEqual(@as(usize, 1), jobs.len);
    try std.testing.expect(std.mem.endsWith(u8, jobs[0].open_folder, "backups"));
}

test "Open folder and a drag name only a battle folder" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const io = std.testing.io;
    const session = "2026-11-02_21-02-11";
    try f.world.tmp.dir.createDirPath(io, "ZZZPSTools/data/logs/" ++ session ++ "/battle-one");
    try f.world.tmp.dir.createDirPath(io, "ZZZPSTools/data/logs/" ++ session ++ "/battle-gone");
    const good = "{\"session\":\"" ++ session ++ "\",\"folder\":\"battle-one\"}";

    try std.testing.expectEqualStrings("null", try f.ok("battle.open", good));
    try std.testing.expectEqualStrings("null", try f.ok("battle.drag", good));
    const jobs = try f.jobs();
    try std.testing.expectEqual(@as(usize, 2), jobs.len);
    try std.testing.expect(std.mem.endsWith(u8, jobs[0].open_folder, "battle-one"));
    try std.testing.expect(std.mem.indexOf(u8, jobs[0].open_folder, session) != null);
    try std.testing.expectEqualStrings(jobs[0].open_folder, jobs[1].drag);

    const gone_words = "That battle's folder isn't there any more.";
    const bad = [_][]const u8{
        "{\"session\":\"" ++ session ++ "\",\"folder\":\"x\"}",
        "{\"session\":\"" ++ session ++ "\",\"folder\":\"..\"}",
        "{\"session\":\"" ++ session ++ "\",\"folder\":\"a\\\\b\"}",
        "{\"session\":\"" ++ session ++ "\",\"folder\":\"\"}",
        "{\"session\":\"..\",\"folder\":\"battle-one\"}",
        "{\"session\":\"C:\",\"folder\":\"battle-one\"}",
    };
    for (bad) |args| {
        try f.refused("battle.open", args, gone_words);
        try f.refused("battle.drag", args, gone_words);
    }
    // A folder that was deleted since the list was shown.
    try f.world.tmp.dir.deleteTree(io, "ZZZPSTools/data/logs/" ++ session ++ "/battle-gone");
    const gone = "{\"session\":\"" ++ session ++ "\",\"folder\":\"battle-gone\"}";
    try f.refused("battle.open", gone, gone_words);
    try f.refused("battle.drag", gone, gone_words);
    try std.testing.expectEqual(@as(usize, 0), (try f.jobs()).len);
}

fn asksForFolder(ctx: setup.Context, _: std.json.Value) anyerror!void {
    _ = try ctx.events.prompter.path("Game folder", null, setup.folder_hint);
}

fn asksForName(ctx: setup.Context, _: std.json.Value) anyerror!void {
    _ = try ctx.events.prompter.text("Name", null);
}

test "Browse fills only the question it was opened for" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const path = "D:\\Spiele\\Zenless Zone Zero \u{fc}";

    try f.app.shared.worker.start(testRow(&asksForFolder), "");
    const asked = try f.page.question();
    _ = try f.jobs();
    try std.testing.expectEqualStrings("null", try f.ok("browse", try std.fmt.allocPrint(a, "{{\"question\":{d}}}", .{asked.id})));
    const jobs = try f.jobs();
    try std.testing.expectEqual(@as(usize, 1), jobs.len);
    try std.testing.expect(jobs[0] == .browse);
    try std.testing.expectEqual(@as(i64, asked.id), jobs[0].browse.question);
    try std.testing.expect(jobs[0].browse.folder);
    // Another question's id is refused.
    try f.refused("browse", try std.fmt.allocPrint(a, "{{\"question\":{d}}}", .{asked.id + 1}), "That answer doesn't fit the question.");
    try std.testing.expectEqual(@as(usize, 0), (try f.jobs()).len);

    // The picked folder reaches the page, for that question.
    f.app.browsed(asked.id, path);
    const want = try std.fmt.allocPrint(a, "{{\"event\":\"browsed\",\"data\":{{\"question\":{d},\"path\":{f}}}}}", .{ asked.id, std.json.fmt(path, .{}) });
    try std.testing.expect(f.page.saw(want));
    // Not for a question that isn't waiting.
    f.app.browsed(asked.id + 1, path);
    try std.testing.expectEqual(@as(usize, 1), f.page.count("\"event\":\"browsed\""));

    // After Stop, the question has gone, and a late result posts nothing.
    try std.testing.expectEqualStrings("null", try f.ok("task.stop", null));
    _ = try f.page.ended();
    f.app.shared.worker.join();
    f.app.browsed(asked.id, path);
    try std.testing.expectEqual(@as(usize, 1), f.page.count("\"event\":\"browsed\""));

    // A plain text question has nothing to browse.
    try f.app.shared.worker.start(testRow(&asksForName), "");
    const plain = try f.page.question();
    try f.refused("browse", try std.fmt.allocPrint(a, "{{\"question\":{d}}}", .{plain.id}), "That answer doesn't fit the question.");
    try f.refused("browse", null, "That answer doesn't fit the question.");
    try std.testing.expectEqualStrings("null", try f.ok("task.stop", null));
    _ = try f.page.ended();
    f.app.shared.worker.join();
}

test "a drop fills the question it was dropped on" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const io = std.testing.io;
    try f.world.tmp.dir.createDirPath(io, "Dropped\\Zenless Zone Zero \u{fc}");
    try f.world.tmp.dir.writeFile(io, .{ .sub_path = "Dropped\\notes.txt", .data = "" });
    const folder = try f.world.at("Dropped\\Zenless Zone Zero \u{fc}");
    const file = try f.world.at("Dropped\\notes.txt");

    try f.app.shared.worker.start(testRow(&asksForFolder), "");
    const asked = try f.page.question();
    const args = try std.fmt.allocPrint(a, "{{\"question\":{d}}}", .{asked.id});

    // A folder fits a folder question: the page gets `browsed` for it.
    f.dropped = &.{folder};
    try std.testing.expectEqualStrings("null", try f.ok("drop", args));
    const want = try std.fmt.allocPrint(a, "{{\"event\":\"browsed\",\"data\":{{\"question\":{d},\"path\":{f}}}}}", .{ asked.id, std.json.fmt(folder, .{}) });
    try std.testing.expect(f.page.saw(want));
    try std.testing.expectEqual(@as(usize, 1), f.page.count("\"event\":\"browsed\""));
    // No paths: the window couldn't tell where it came from.
    f.dropped = &.{};
    try f.refused("drop", args, "ZZZPSTools couldn't tell where that came from. Use Browse\u{2026} instead.");
    // A file doesn't fit a folder question.
    f.dropped = &.{file};
    try f.refused("drop", args, "That's a file. This needs a folder.");
    // Nothing but the first drop reached the page; a drop that isn't for this question is refused.
    try std.testing.expectEqual(@as(usize, 1), f.page.count("\"event\":\"browsed\""));
    f.dropped = &.{folder};
    try f.refused("drop", try std.fmt.allocPrint(a, "{{\"question\":{d}}}", .{asked.id + 1}), "That answer doesn't fit the question.");
    try f.refused("drop", null, "That answer doesn't fit the question.");

    // After Stop the question has gone: the same drop is refused and posts nothing.
    try std.testing.expectEqualStrings("null", try f.ok("task.stop", null));
    _ = try f.page.ended();
    f.app.shared.worker.join();
    try f.refused("drop", args, "That answer doesn't fit the question.");
    try std.testing.expectEqual(@as(usize, 1), f.page.count("\"event\":\"browsed\""));
    // The paths belong to one call only.
    try std.testing.expectEqual(@as(usize, 0), f.app.dropped.len);
}

// ---- The update checks ----

const newer_server = "8888888888888888888888888888888888888888";
const newer_patch = "9999999999999999999999999999999999999999";
const update_event = "{\"event\":\"update\",\"data\":null}";
const update_dot_on = "{\"id\":\"update\",\"label\":\"Update\",\"group\":\"manage\",\"script\":\"screens/update.js\",\"off\":false,\"hint\":null,\"dot\":true}";
const update_dot_off = "{\"id\":\"update\",\"label\":\"Update\",\"group\":\"manage\",\"script\":\"screens/update.js\",\"off\":false,\"hint\":null,\"dot\":false}";
const update_reminder = "\"reminder\":{\"text\":\"An update is available.\",\"button\":\"Go to Update\",\"screen\":\"update\"}";

/// The window opened again on a folder that's set up, so the first launch is over; checks run at once.
fn launchSetUp(f: *Fixture) !void {
    try f.reopen(false);
    f.app.checks = .inline_for_tests;
}

/// Set up on Battle-stats with a newer server and patch on the list, then `launchSetUp`.
fn withNewerBuild(f: *Fixture) !void {
    _ = try f.world.installed();
    try testing.addNewerBattlestats(f.arena.allocator(), &f.world.fake, newer_server, newer_patch, "CNBetaWin3.3.4");
    try launchSetUp(f);
}

/// Set up on Battle-stats, whose newest is still CNBetaWin3.3.4, while Upstream remielle has
/// moved on to CNBetaWin3.3.5; then `launchSetUp`.
fn withOtherServerNewer(f: *Fixture) !void {
    const a = f.arena.allocator();
    const fake = &f.world.fake;
    _ = try f.world.installed();
    const other_server = "2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b";
    const next_patch = "6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b";
    try fake.put(try hosts.branchesUrl(a, hosts.remielle),
        \\[{"name":"0.1.x","commit":{"id":"2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b","timestamp":"2026-10-25T18:44:16+02:00"}}]
    );
    try fake.put(try hosts.fileUrl(a, hosts.remielle, other_server, "dpsv/config.zon"), ".{ .listen_address = \"127.0.0.1:12401\", .versions = .{ .@\"CNBetaWin3.3.5\" = .{ .servers = .{\"remielle\"} } } }");
    try fake.put(try hosts.fileUrl(a, hosts.remielle, other_server, "build.zig.zon"), testing.build_zon);
    try fake.put(try hosts.branchesUrl(a, hosts.thaumiel),
        \\[{"name":"master","commit":{"id":"4444444444444444444444444444444444444444","timestamp":"2026-09-28T22:15:17+03:00"}},
        \\ {"name":"next","commit":{"id":"6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b","timestamp":"2026-10-25T10:00:00+02:00"}}]
    );
    try fake.put(try hosts.fileUrl(a, hosts.thaumiel, next_patch, "README.md"), "# thaumiel\n#### Currently supported client version: `CNBetaWin3.3.5`\n");
    try fake.put(try hosts.fileUrl(a, hosts.thaumiel, next_patch, "src/launcher.zig"), "const exe_name = \"ZenlessZoneZeroBeta.exe\";\n");
    try fake.put(try hosts.fileUrl(a, hosts.thaumiel, next_patch, "build.zig.zon"), testing.build_zon);
    try launchSetUp(f);
}

/// The facts the page has now.
fn pageFacts(f: *Fixture) []const u8 {
    return f.app.facts_json orelse "";
}

test "a check at launch feeds the reminder and the dot, and closing the reminder lasts until the next launch" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try withNewerBuild(&f);

    f.tick();
    try std.testing.expectEqual(@as(usize, 1), f.page.count(update_event));
    try expectContains(pageFacts(&f), update_reminder);
    try expectContains(pageFacts(&f), update_dot_on);
    try std.testing.expect(f.page.saw(update_reminder));
    // The next one is 4 hours away.
    const requests = f.world.fake.requests;
    f.tick();
    f.tick();
    try std.testing.expectEqual(requests, f.world.fake.requests);
    try std.testing.expectEqual(@as(usize, 1), f.page.count(update_event));

    // Closed: the reminder goes at once; the dot stays.
    try std.testing.expectEqualStrings("null", try f.ok("reminder.close", null));
    try expectContains(pageFacts(&f), "\"reminder\":null}");
    try expectContains(pageFacts(&f), update_dot_on);
    try std.testing.expect(f.page.saw("\"reminder\":null}}"));
    f.tick();
    f.tick();
    try expectContains(pageFacts(&f), "\"reminder\":null}");

    // The next launch reminds again.
    try f.reopen(false);
    f.tick();
    try expectContains(pageFacts(&f), update_reminder);
    try expectContains(pageFacts(&f), update_dot_on);
}

test "Show new updates off hides the reminder and the dot and stops the background checks" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try withNewerBuild(&f);
    try std.testing.expectEqualStrings("null", try f.ok("settings.set", "{\"show_updates\":false}"));

    const requests = f.world.fake.requests;
    f.tick();
    f.tick();
    f.tick();
    try std.testing.expectEqual(requests, f.world.fake.requests);
    try expectContains(pageFacts(&f), "\"reminder\":null}");
    try expectContains(pageFacts(&f), update_dot_off);

    // The Update screen still checks, and finds the newer build; the reminder and the dot stay hidden.
    try expectContains(try f.ok("update.facts", null), "\"title\":\"The newest server and patch for CNBetaWin3.3.4\"");
    try std.testing.expect(f.world.fake.requests > requests);
    f.tick();
    f.tick();
    try expectContains(pageFacts(&f), "\"reminder\":null}");
    try expectContains(pageFacts(&f), update_dot_off);

    // On again: both show at once.
    try std.testing.expectEqualStrings("null", try f.ok("settings.set", "{\"show_updates\":true}"));
    try expectContains(pageFacts(&f), update_reminder);
    try expectContains(pageFacts(&f), update_dot_on);
}

test "the Update screen reuses a recent check, and checks again once the install changed" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try withNewerBuild(&f);

    const first = try f.ok("update.facts", null);
    try expectContains(first, "{\"checked\":\"Checked just now\",\"checking\":false,\"check_off\":null,\"waiting\":null,\"busy\":null,\"servers\":\"stopped\",\"set_up\":true,\"screen\":{");
    try expectContains(first, "\"title\":\"The newest server and patch for CNBetaWin3.3.4\"");
    try std.testing.expect(std.mem.endsWith(u8, first, ",\"others\":[]}"));
    const requests = f.world.fake.requests;
    try std.testing.expectEqualStrings(first, try f.ok("update.facts", null));
    try std.testing.expectEqual(requests, f.world.fake.requests);

    // Update installs the newest; once it has ended, the kept check no longer counts.
    try std.testing.expectEqualStrings("null", try f.ok("update", "{\"pick\":\"newest_build\"}"));
    try std.testing.expectEqualStrings("done", (try f.page.ended()).object.get("outcome").?.string);
    f.app.shared.worker.join();
    f.tick();
    try std.testing.expect(f.world.fake.requests > requests);
    try expectContains(pageFacts(&f), update_dot_off);
    try expectContains(pageFacts(&f), "\"reminder\":null}");
    const after = try f.ok("update.facts", null);
    try expectContains(after, "\"available\":[{\"kind\":\"none\",\"title\":\"You're up to date\"");

    // An update from a terminal changes the active build meanwhile: the screen checks again.
    var current = try f.world.state();
    current.active.?.selection.patch.commit = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    {
        var root = try std.Io.Dir.cwd().openDir(std.testing.io, f.world.root, .{});
        defer root.close(std.testing.io);
        try state_mod.save(std.testing.io, root, current);
    }
    const before_terminal = f.world.fake.requests;
    _ = try f.ok("update.facts", null);
    try std.testing.expect(f.world.fake.requests > before_terminal);
}

test "a check never starts while a task runs" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try withLiveCopy(&f);
    try launchSetUp(&f);

    try std.testing.expectEqualStrings("null", try f.ok("liveaudio.delete", null));
    _ = try f.page.question();
    const requests = f.world.fake.requests;
    f.tick();
    f.tick();
    f.tick();
    try std.testing.expectEqual(requests, f.world.fake.requests);
    try std.testing.expectEqual(@as(usize, 0), f.page.count(update_event));
    try f.refused("update.check", null, "Settings is running. Wait for it to finish first.");
    try std.testing.expectEqualStrings(
        "{\"checked\":null,\"checking\":false,\"check_off\":\"Settings is running. Wait for it to finish first.\",\"waiting\":\"The update check waits until Settings has finished.\",\"busy\":\"Settings is running. Wait for it to finish first.\",\"servers\":\"stopped\",\"set_up\":true,\"screen\":null,\"others\":null}",
        try f.ok("update.facts", null),
    );
    try std.testing.expectEqual(requests, f.world.fake.requests);

    // Once it has ended, the background check runs.
    try std.testing.expectEqualStrings("null", try f.ok("task.stop", null));
    _ = try f.page.ended();
    f.app.shared.worker.join();
    f.tick();
    try std.testing.expect(f.world.fake.requests > requests);
    try std.testing.expectEqual(@as(usize, 1), f.page.count(update_event));
}

test "About names a newer ZZZPSTools, with the download page" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.app.checks = .inline_for_tests;
    try expectContains(try f.ok("settings", null), "\"version\":\"0.1.0\",\"newer\":null,");

    try f.world.fake.put(status.releases_url, "{\"tag_name\":\"v0.2.0\"}");
    try std.testing.expectEqualStrings("null", try f.ok("update.check", null));
    try expectContains(try f.ok("settings", null), "\"version\":\"0.1.0\",\"newer\":{\"text\":\"ZZZPSTools 0.2.0 is available.\",\"button\":\"Open the download page\",\"call\":\"release.open\"},");

    try std.testing.expectEqualStrings("null", try f.ok("release.open", null));
    const jobs = try f.jobs();
    try std.testing.expectEqual(@as(usize, 1), jobs.len);
    try std.testing.expectEqualStrings(status.releases_page, jobs[0].open_url);

    // A release with its zip: About's button updates ZZZPSTools.
    try f.world.fake.put(status.releases_url, "{\"tag_name\":\"v0.2.0\",\"assets\":[{\"name\":\"ZZZPSTools-v0.2.0.zip\",\"size\":5,\"digest\":\"sha256:88868806027a99e7e84155b4b68fe69eb81ad85e69fbfa4a70d0cfa123164d1d\",\"browser_download_url\":\"https://github.com/mcbeaver98/ZZZPSTools/releases/download/v0.2.0/ZZZPSTools-v0.2.0.zip\"}]}");
    try std.testing.expectEqualStrings("null", try f.ok("update.check", null));
    try expectContains(try f.ok("settings", null), "\"newer\":{\"text\":\"ZZZPSTools 0.2.0 is available.\",\"button\":\"Update ZZZPSTools\",\"call\":\"update.tool\"},");
}

test "Updates for other servers adds another server's news only while it's on" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try withOtherServerNewer(&f);
    const reminder = "\"reminder\":{\"text\":\"Upstream remielle has an update available.\",\"button\":\"Go to Update\",\"screen\":\"update\"}";

    f.tick();
    try std.testing.expectEqual(@as(usize, 1), f.page.count(update_event));
    try expectContains(pageFacts(&f), "\"reminder\":null}");
    try expectContains(pageFacts(&f), update_dot_off);
    try std.testing.expect(std.mem.endsWith(u8, try f.ok("update.facts", null), ",\"others\":[]}"));

    try std.testing.expectEqualStrings("null", try f.ok("settings.set", "{\"other_updates\":true}"));
    try expectContains(pageFacts(&f), reminder);
    try expectContains(pageFacts(&f), update_dot_on);
    try std.testing.expect(std.mem.endsWith(u8, try f.ok("update.facts", null), ",\"others\":[{\"title\":\"Upstream remielle has an update\",\"note\":\"Upstream remielle has CNBetaWin3.3.5, which Battle-stats doesn't have yet. You can switch servers in Setup.\",\"button\":\"Go to Setup\"}]}"));

    try std.testing.expectEqualStrings("null", try f.ok("settings.set", "{\"other_updates\":false}"));
    try expectContains(pageFacts(&f), "\"reminder\":null}");
    try expectContains(pageFacts(&f), update_dot_off);
    try std.testing.expect(std.mem.endsWith(u8, try f.ok("update.facts", null), ",\"others\":[]}"));
}

test "a typed commit ID is checked before anything starts" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    _ = try f.world.installed();

    for ([_][]const u8{ "{\"commit\":\"xyz\"}", "{\"commit\":\"abc12\"}", "{\"commit\":\"\"}" }) |args| {
        try f.refused("update.typed", args, older.id_words);
    }
    try f.refused("update.typed", null, commands.not_understood);
    try f.refused("update.typed", "{\"commit\":7}", commands.not_understood);
    try std.testing.expect((try f.app.shared.worker.snapshot(a)) == null);

    // A good one starts Update with it, as Install on a listed commit does.
    try std.testing.expectEqualStrings("null", try f.ok("update.typed", "{\"commit\":\" ABCDEF0123 \"}"));
    try expectContains((try f.app.shared.worker.snapshot(a)).?, "\"name\":\"update\",\"label\":\"Update\",\"title\":\"Updating\",\"screen\":\"update\"");
    try std.testing.expectEqualStrings("null", try f.ok("task.stop", null));
    _ = try f.page.ended();
    f.app.shared.worker.join();
    try std.testing.expectEqualStrings("{\"commit\":\"abcdef0123\"}", f.app.shared.worker.current.?.args_json);
}

var check_release: std.atomic.Value(bool) = .init(false);

/// A check that finds nothing, once the test lets it go (after 5 s at most).
fn waitsToBeLetGo(ctx: setup.Context, _: []const u8, _: ?status.Gate) anyerror!updatescreen.Found {
    for (0..500) |_| {
        if (check_release.load(.acquire)) break;
        try ctx.io.sleep(.fromMilliseconds(10), .awake);
    }
    return .{ .worded = .{ .screen = "{}", .others = "[]", .news = .{} }, .build = "", .checked_at = 0, .problem = false };
}

test "closing waits for a check at most so long" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    check_release.store(false, .release);
    // Let go before the App closes, however the test ends.
    defer check_release.store(true, .release);
    f.app.checks = .threads;
    f.app.shared.checks.run = &waitsToBeLetGo;

    try std.testing.expectEqualStrings("null", try f.ok("update.check", null));
    try expectContains(try f.ok("update.facts", null), "\"checking\":true,");
    try std.testing.expect(!f.app.idle(50));
    check_release.store(true, .release);
    try std.testing.expect(f.app.idle(2000));
    // The page hears of it at the next tick.
    f.tick();
    try std.testing.expectEqual(@as(usize, 1), f.page.count(update_event));
}

test "a hundred checks leave nothing allocated" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    _ = try f.world.installed();
    try launchSetUp(&f);
    for (0..100) |n| {
        try std.testing.expectEqualStrings("null", try f.ok("update.check", null));
        f.tick();
        if (n % 10 == 0) try expectContains(try f.ok("update.facts", null), "\"screen\":{");
        if (n % 25 == 0) _ = try f.ok("settings", null);
    }
    try std.testing.expectEqual(@as(usize, 100), f.page.count(update_event));
}

/// From now on, checks run on a thread of their own and wait until the test lets them go.
fn slowChecks(f: *Fixture) void {
    check_release.store(false, .release);
    f.app.checks = .threads;
    f.app.shared.checks.run = &waitsToBeLetGo;
}

/// Lets a slow check go, and the tick after it tells the page.
fn letCheckEnd(f: *Fixture) !void {
    check_release.store(true, .release);
    try std.testing.expect(f.app.idle(2000));
    f.tick();
}

test "after the window's own update, the reminder and the dot wait for the check again" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // Let go before the App closes, however the test ends.
    defer check_release.store(true, .release);
    try withNewerBuild(&f);
    f.tick();
    try expectContains(pageFacts(&f), update_dot_on);
    try expectContains(pageFacts(&f), update_reminder);

    // The next check is slow, as on a slow site.
    slowChecks(&f);
    try std.testing.expectEqualStrings("null", try f.ok("update", "{\"pick\":\"newest_build\"}"));
    try std.testing.expectEqualStrings("done", (try f.page.ended()).object.get("outcome").?.string);
    f.app.shared.worker.join();
    // Asked before any tick: the check the update has moved past says nothing.
    const asked = try f.ok("facts", null);
    try expectContains(asked, update_dot_off);
    try expectContains(asked, "\"reminder\":null}");
    // The ticks start the check again; until it ends, neither comes back.
    f.tick();
    f.tick();
    try std.testing.expect(f.app.shared.checks.busy());
    try expectContains(pageFacts(&f), update_dot_off);
    try expectContains(pageFacts(&f), "\"reminder\":null}");
    // Only the launch's facts ever had the dot.
    try std.testing.expectEqual(@as(usize, 1), f.page.count(update_dot_on));
    try expectContains(try f.ok("update.facts", null), "\"checking\":true,");

    try letCheckEnd(&f);
    try std.testing.expectEqual(@as(usize, 2), f.page.count(update_event));
    try expectContains(pageFacts(&f), update_dot_off);
}

test "an update from a terminal takes the reminder and the dot away until the check says otherwise" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    defer check_release.store(true, .release);
    try withNewerBuild(&f);
    f.tick();
    try expectContains(pageFacts(&f), update_reminder);
    try expectContains(pageFacts(&f), update_dot_on);

    // A terminal's update moves the active build to the newest.
    var current = try f.world.state();
    current.active.?.selection.server.commit = newer_server;
    current.active.?.selection.patch.commit = newer_patch;
    {
        var root = try std.Io.Dir.cwd().openDir(std.testing.io, f.world.root, .{});
        defer root.close(std.testing.io);
        try state_mod.save(std.testing.io, root, current);
    }
    slowChecks(&f);
    // The facts are read every other tick: one of these two notices the change.
    f.tick();
    f.tick();
    try std.testing.expect(f.app.shared.checks.busy());
    try expectContains(pageFacts(&f), "\"reminder\":null}");
    try expectContains(pageFacts(&f), update_dot_off);
    try std.testing.expectEqual(@as(usize, 1), f.page.count(update_dot_on));

    try letCheckEnd(&f);
    try std.testing.expectEqual(@as(usize, 2), f.page.count(update_event));
    try expectContains(pageFacts(&f), "\"reminder\":null}");
}

test "a check that can't start says why" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    _ = try f.world.installed();
    try launchSetUp(&f);
    const gpa = f.app.shared.checks.gpa;
    defer f.app.shared.checks.gpa = gpa;
    // No memory for the check.
    f.app.shared.checks.gpa = std.testing.failing_allocator;
    const why = failureText(f.arena.allocator(), error.OutOfMemory, null);
    try f.refused("update.check", null, why);
    try f.refused("update.facts", null, why);
    try std.testing.expect(!f.app.shared.checks.busy());
    // With memory again, it checks.
    f.app.shared.checks.gpa = gpa;
    try expectContains(try f.ok("update.facts", null), "\"screen\":{");
}

test "a check that failed shows on the Update screen, and isn't started again each time it's asked" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    _ = try f.world.installed();
    // The players' folder can't be read, so the check fails after reading state.zon.
    f.world.tmp.dir.deleteTree(std.testing.io, "ZZZPSTools/data") catch {};
    try f.world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ZZZPSTools/data", .data = "not a folder" });
    try launchSetUp(&f);

    const first = try f.ok("update.facts", null);
    try expectContains(first, "\"failed\":\"");
    const requests = f.world.fake.requests;
    // The page asks again when the check has ended (the `update` event): the same failure, and
    // no second check.
    try std.testing.expectEqualStrings(first, try f.ok("update.facts", null));
    try std.testing.expectEqual(requests, f.world.fake.requests);
    f.tick();
    f.tick();
    try std.testing.expectEqual(requests, f.world.fake.requests);
}

test "a check that Stop interrupted keeps what the last one found" {
    defer zift.clearStop();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    _ = try f.world.installed();
    // A newer game version, so a check looks for its likely steps, where Stop is noticed.
    try testing.addNewerBattlestats(f.arena.allocator(), &f.world.fake, newer_server, newer_patch, "CNBetaWin3.4.1");
    try launchSetUp(&f);
    f.tick();
    try expectContains(pageFacts(&f), update_reminder);
    try expectContains(pageFacts(&f), update_dot_on);
    const before = try f.ok("update.facts", null);
    try expectContains(before, "\"checked\":\"Checked just now\"");

    // Stop on a task is for every task at once, so a check running meanwhile stops too.
    zift.requestStop();
    try std.testing.expectEqualStrings("null", try f.ok("update.check", null));
    zift.clearStop();
    f.tick();
    f.tick();
    // The reminder, the dot and the screen stay as the last check left them.
    try expectContains(pageFacts(&f), update_reminder);
    try expectContains(pageFacts(&f), update_dot_on);
    try std.testing.expectEqualStrings(before, try f.ok("update.facts", null));
    // Tried again 30 minutes later, as a check that couldn't reach the sites is.
    try std.testing.expect(f.app.shared.checks.last_problem);

    // Once the install has moved past the kept check, an interrupted one leaves it stale: the
    // reminder stays away, and the next check is due at once.
    f.app.shared.checks.markStale();
    zift.requestStop();
    try std.testing.expectEqualStrings("null", try f.ok("update.check", null));
    zift.clearStop();
    try std.testing.expect(f.app.shared.checks.stale);
    try std.testing.expect(f.app.shared.checks.dueNow(f.world.now, true, false, false));
}

test "no check starts once closing is confirmed" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    _ = try f.world.installed();
    try launchSetUp(&f);
    f.app.confirmClose();
    try std.testing.expectEqual(@as(usize, 1), try f.closes());
    const requests = f.world.fake.requests;
    f.tick();
    f.tick();
    try std.testing.expectEqual(requests, f.world.fake.requests);
}

// ---- The check when the window opens ----

/// The sample tables in the active build's source, and nanoka's and gachabase's made-up pages on the
/// network; then the window opened again, with its check when it opens run at once.
fn withPictureSites(f: *Fixture) !void {
    const a = f.arena.allocator();
    const io = std.testing.io;
    const selection = (try f.world.state()).active.?.selection;
    try items_mod.writeSampleSource(io, std.Io.Dir.cwd(), try (layout_mod.Layout{ .root = f.world.root }).serverSource(a, io, selection));
    try testing.addNanoka(&f.world.fake);
    try testing.onlyBuildRotations(&f.world.fake);
    try testing.addGachabase(&f.world.fake);
    try f.reopen(false);
    f.app.start_check = .inline_for_tests;
}

/// A check that waits until it's paused (5 s at most), then ends as a paused one does.
fn waitsForPause(ctx: gamecheck.Context, _: gamecheck.Lists, _: startcheck.Part) gamecheck.Outcome {
    const paused = ctx.pictures.?.stop.?;
    for (0..500) |_| {
        if (paused.load(.acquire)) break;
        ctx.io.sleep(.fromMilliseconds(10), .awake) catch break;
    }
    return .{ .lists = .kept, .stopped = true };
}

/// Set by a test: `endsByItself` may end now.
var check_may_end: std.atomic.Value(bool) = .init(false);

/// A check whose last request had already gone out when it was paused: it waits until it's paused and
/// the test lets it end (5 s at most), then ends by itself.
fn endsByItself(ctx: gamecheck.Context, _: gamecheck.Lists, _: startcheck.Part) gamecheck.Outcome {
    const paused = ctx.pictures.?.stop.?;
    for (0..500) |_| {
        if (paused.load(.acquire) and check_may_end.load(.acquire)) break;
        ctx.io.sleep(.fromMilliseconds(10), .awake) catch break;
    }
    return .{ .lists = .kept };
}

/// How many times `countsRuns` ran, and the part its last run got.
var check_runs: std.atomic.Value(u32) = .init(0);
var check_part: std.atomic.Value(startcheck.Part) = .init(.all);

/// A check that finds nothing missing, counted.
fn countsRuns(_: gamecheck.Context, _: gamecheck.Lists, part: startcheck.Part) gamecheck.Outcome {
    _ = check_runs.fetchAdd(1, .acq_rel);
    check_part.store(part, .release);
    return .{ .lists = .kept };
}

/// The background check's first line, and a task's progress for rotations and pictures.
const background_line = "Getting rotations and pictures in the background...";
const pictures_progress = "\"progress\":{\"label\":\"Getting rotations and pictures\"";

/// The opening check has run (its one run this launch) and got everything there is; then `name` goes
/// missing, as a new build's picture would be.
fn openedWithAllBut(f: *Fixture, name: []const u8) !void {
    f.tick();
    try std.testing.expect(f.app.shared.start_check.isSettled());
    try std.testing.expect(f.world.exists(name));
    try f.world.tmp.dir.deleteFile(std.testing.io, name);
}

/// The Activity's lines from `from` on contain each of `texts`, in that order.
fn expectInOrder(f: *Fixture, from: usize, texts: []const []const u8) !void {
    const lines = (try f.activityText())[from..];
    var at: usize = 0;
    for (texts) |text| {
        const found = std.mem.indexOfPos(u8, lines, at, text) orelse {
            std.debug.print("\n== expected, in order ==\n{s}\n== in ==\n{s}\n==\n", .{ text, lines });
            return error.TestExpectedInOrder;
        };
        at = found + text.len;
    }
}

test "the window gets what's missing when it opens, and pauses for a task" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try withLiveCopy(&f);
    try withPictureSites(&f);

    // A task runs at the ticks: the check waits until it has ended.
    try std.testing.expectEqualStrings("null", try f.ok("liveaudio.delete", null));
    _ = try f.page.question();
    const requests = f.world.fake.requests;
    f.tick();
    f.tick();
    try std.testing.expectEqual(requests, f.world.fake.requests);
    try std.testing.expect(!f.app.shared.start_check.busy());
    try std.testing.expect(!f.app.shared.start_check.isSettled());
    try std.testing.expectEqualStrings("null", try f.ok("task.stop", null));
    _ = try f.page.ended();
    f.app.shared.worker.join();

    // The first tick after it gets what's missing; nothing more until a Setup or Update brings it back.
    f.tick();
    try std.testing.expect(f.world.exists("ZZZPSTools/images/agent-1011.png"));
    try expectInOrder(&f, 0, &.{ background_line, "Got 12 pictures and 2 rotations." });
    try std.testing.expect(f.page.saw(background_line));
    try std.testing.expect(f.page.saw("Got 12 pictures and 2 rotations."));
    try std.testing.expect(f.app.shared.start_check.isSettled());
    // No progress shows for it: it isn't a task.
    try std.testing.expect(!f.page.saw(pictures_progress));
    const logged = try f.world.tmp.dir.readFileAlloc(std.testing.io, "ZZZPSTools/" ++ log_mod.file_name, f.arena.allocator(), .limited(1 << 20));
    try expectContains(logged, "=== names and pictures \u{b7} 2026-10-15 14:02:11 (18:02:11 UTC) ===\n");
    try expectContains(logged, "Command: Names and pictures (window, in the background)\n");
    try expectContains(logged, "14:02:11 [info]     " ++ background_line ++ "\n");
    try expectContains(logged, "14:02:11 [info]     Got 12 pictures and 2 rotations.\n");
    try expectContains(logged, "[detail]   names and pictures: w-engine-12016 from zzz.gachabase.net: ");
    try expectContains(logged, "=== names and pictures ended: done ===\n");
    const after = f.world.fake.requests;
    f.tick();
    f.tick();
    try std.testing.expectEqual(after, f.world.fake.requests);

    // The next launch: a task that starts while it runs pauses it, which leaves it unsettled, and it
    // starts again at the first tick after the task has ended.
    try f.reopen(false);
    f.app.start_check = .threads;
    f.app.shared.start_check.run = &waitsForPause;
    f.tick();
    try std.testing.expect(f.app.shared.start_check.busy());
    try std.testing.expectEqualStrings("null", try f.ok("liveaudio.delete", null));
    _ = try f.page.question();
    try std.testing.expect(f.app.idle(2000));
    try std.testing.expect(!f.app.shared.start_check.isSettled());
    f.tick();
    try std.testing.expect(!f.app.shared.start_check.busy());
    try std.testing.expectEqualStrings("null", try f.ok("task.stop", null));
    _ = try f.page.ended();
    f.app.shared.worker.join();
    f.app.start_check = .inline_for_tests;
    f.app.shared.start_check.run = &startcheck.runCheck;
    // With nothing missing now, it says nothing: no Activity line, and no log section.
    for ([_][]const u8{ "w-engine-12016.png", "disc-set-317.png", "bangboo-50001.png" }) |name| {
        try f.world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = try std.fmt.allocPrint(f.arena.allocator(), "ZZZPSTools/images/{s}", .{name}), .data = testing.gachabase.png });
    }
    const before = try f.activityText();
    const log_path = "ZZZPSTools/" ++ log_mod.file_name;
    const log_before = try f.world.tmp.dir.readFileAlloc(std.testing.io, log_path, f.arena.allocator(), .limited(1 << 20));
    const quiet_requests = f.world.fake.requests;
    f.tick();
    try std.testing.expect(f.app.shared.start_check.isSettled());
    try std.testing.expectEqualStrings(before, try f.activityText());
    try std.testing.expectEqual(quiet_requests, f.world.fake.requests);
    try std.testing.expectEqualStrings(log_before, try f.world.tmp.dir.readFileAlloc(std.testing.io, log_path, f.arena.allocator(), .limited(1 << 20)));
}

/// Whether the opening check runs and hasn't been paused.
fn startCheckGoesOn(f: *Fixture) bool {
    const check = &f.app.shared.start_check;
    return check.busy() and !check.stop.load(.acquire);
}

test "a start that's refused leaves the opening check running" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try withLiveCopy(&f);
    try f.reopen(false);
    f.app.start_check = .threads;
    f.app.shared.start_check.run = &waitsForPause;
    f.tick();
    try std.testing.expect(startCheckGoesOn(&f));

    // Try again with nothing to repeat starts nothing.
    try expectContains(try f.call("task.again", null), "\"ok\":false");
    try std.testing.expect(startCheckGoesOn(&f));

    // A task that starts pauses it.
    try std.testing.expectEqualStrings("null", try f.ok("liveaudio.delete", null));
    _ = try f.page.question();
    try std.testing.expect(f.app.idle(2000));
    // Started by hand while that task runs (no tick would), then refused starts: a second task, and
    // Update with a typed commit.
    try std.testing.expect(try f.app.shared.start_check.start(.thread, f.app.base, .{ .context = f.app.shared, .call = Shared.startCheckSaid }));
    try expectContains(try f.call("liveaudio.delete", null), "\"ok\":false");
    try expectContains(try f.call("update.typed", "{\"commit\":\"abcdef0\"}"), "\"ok\":false");
    try std.testing.expect(startCheckGoesOn(&f));

    try std.testing.expectEqualStrings("null", try f.ok("task.stop", null));
    _ = try f.page.ended();
    f.app.shared.worker.join();
}

test "a Setup cancelled at its first question, before the opening check ran, brings it back for the pictures only" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    _ = try f.world.installed();
    try withPictureSites(&f);

    try std.testing.expectEqualStrings("null", try f.ok("setup", null));
    const asked = try f.page.question();
    const cancel = try std.fmt.allocPrint(f.arena.allocator(), "{{\"question\":{d},\"kind\":\"cancel\"}}", .{asked.id});
    try std.testing.expectEqualStrings("null", try f.ok("answer", cancel));
    try std.testing.expectEqualStrings("cancelled", (try f.page.ended()).object.get("outcome").?.string);
    f.app.shared.worker.join();
    try std.testing.expect(!f.world.exists("ZZZPSTools/images"));

    // The tick that notes its end leaves the check unsettled: it hasn't run yet.
    f.app.start_check = .off;
    f.tick();
    try std.testing.expect(!f.app.shared.start_check.isSettled());
    // The next idle tick gets what's missing of the pictures. A run after a Setup reads no lists, so
    // with none kept there are no rotations or nanoka picture names until the next opening: gachabase's
    // four and the six attributes.
    f.app.start_check = .inline_for_tests;
    f.tick();
    try std.testing.expect(f.world.exists("ZZZPSTools/images/agent-1011.png"));
    try expectInOrder(&f, 0, &.{ background_line, "Got 10 pictures." });
    try std.testing.expect(std.mem.indexOf(u8, try f.activityText(), "Names and game details") == null);
    try std.testing.expect(f.app.shared.start_check.isSettled());
}

test "Setup in the window reads only the names, and the rotations and pictures come in the background after it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    _ = try f.world.installed();
    try withPictureSites(&f);
    try openedWithAllBut(&f, "ZZZPSTools/images/agent-1011.png");
    const before = (try f.activityText()).len;

    // Set up again from the Setup screen: the same server, version and game; no live audio or logger.
    try std.testing.expectEqualStrings("done", try f.runTask("setup", &.{ "0", "0", "0", "false", "false" }));
    // Its names line, and no rotation or picture: none got, and no progress for them.
    try std.testing.expect(!f.world.exists("ZZZPSTools/images/agent-1011.png"));
    try std.testing.expect(!f.page.saw(pictures_progress));
    try expectInOrder(&f, before, &.{ "Names and game details updated from zzz.nanoka.cc.", "Setup complete." });
    const during = (try f.activityText())[before..];
    try std.testing.expect(std.mem.indexOf(u8, during, "rotations") == null);
    try std.testing.expect(!f.app.shared.start_check.busy());

    // The next idle tick looks again for what's missing, in the background.
    const ended = (try f.activityText()).len;
    f.tick();
    try std.testing.expect(f.world.exists("ZZZPSTools/images/agent-1011.png"));
    try expectInOrder(&f, ended, &.{ background_line, "Got 1 picture." });
    try std.testing.expect(f.page.saw(background_line));
    try std.testing.expect(f.app.shared.start_check.isSettled());
    // Its log section, after the Setup's, says what it is.
    const logged = try f.world.tmp.dir.readFileAlloc(std.testing.io, "ZZZPSTools/" ++ log_mod.file_name, f.arena.allocator(), .limited(1 << 20));
    const setup_at = std.mem.lastIndexOf(u8, logged, "=== setup \u{b7} ") orelse return error.TestNoSetupSection;
    const check_at = std.mem.lastIndexOf(u8, logged, "Command: Names and pictures (window, in the background)\n") orelse return error.TestNoCheckSection;
    try std.testing.expect(setup_at < check_at);

    // Once: nothing more is asked this launch.
    const requests = f.world.fake.requests;
    f.tick();
    f.tick();
    try std.testing.expect(!f.app.shared.start_check.busy());
    try std.testing.expectEqual(requests, f.world.fake.requests);
}

test "after a window Setup whose lists couldn't be read, the background run reads no lists and doesn't say the names line again" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    _ = try f.world.installed();
    try withPictureSites(&f);
    // nanoka out of reach, on a folder that has no lists kept yet.
    try f.world.fake.failWith("https://static.nanoka.cc/", .{ .err = error.ConnectionResetByPeer }, 100);
    const unreachable_line = "Couldn't reach zzz.nanoka.cc for the newest names";

    try std.testing.expectEqualStrings("done", try f.runTask("setup", &.{ "0", "0", "0", "false", "false" }));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, try f.activityText(), unreachable_line));

    // The run after it gets only what's missing of the rotations and pictures.
    f.tick();
    try std.testing.expect(f.app.shared.start_check.isSettled());
    try std.testing.expect(f.world.exists("ZZZPSTools/images/agent-1011.png"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, try f.activityText(), unreachable_line));
    const logged = try f.world.tmp.dir.readFileAlloc(std.testing.io, "ZZZPSTools/" ++ log_mod.file_name, f.arena.allocator(), .limited(1 << 20));
    const check_at = std.mem.lastIndexOf(u8, logged, "Command: Names and pictures (window, in the background)\n") orelse return error.TestNoCheckSection;
    const section = logged[check_at..];
    try std.testing.expect(std.mem.indexOf(u8, section, "manifest.json") == null);
    try std.testing.expect(std.mem.indexOf(u8, section, unreachable_line) == null);
}

test "a Setup that ends just before another task starts, with no tick between, still brings the background check back" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    _ = try f.world.installed();
    try withPictureSites(&f);
    try openedWithAllBut(&f, "ZZZPSTools/images/agent-1011.png");

    try std.testing.expectEqualStrings("done", try f.runTask("setup", &.{ "0", "0", "0", "false", "false" }));
    // Another task at once (there's no live audio copy, so it ends with its reason).
    try std.testing.expectEqualStrings("failed", try f.runTask("liveaudio.delete", &.{}));

    const ended = (try f.activityText()).len;
    f.tick();
    try std.testing.expect(f.world.exists("ZZZPSTools/images/agent-1011.png"));
    try expectInOrder(&f, ended, &.{ background_line, "Got 1 picture." });
    try std.testing.expect(f.app.shared.start_check.isSettled());
}

test "a Setup stopped in the window is followed by the background check too" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    _ = try f.world.installed();
    try withPictureSites(&f);
    try openedWithAllBut(&f, "ZZZPSTools/images/agent-1011.png");

    try std.testing.expectEqualStrings("null", try f.ok("setup", null));
    _ = try f.page.question();
    try std.testing.expectEqualStrings("null", try f.ok("task.stop", null));
    try std.testing.expectEqualStrings("stopped", (try f.page.ended()).object.get("outcome").?.string);
    f.app.shared.worker.join();

    const ended = (try f.activityText()).len;
    f.tick();
    try std.testing.expect(f.world.exists("ZZZPSTools/images/agent-1011.png"));
    try expectInOrder(&f, ended, &.{ background_line, "Got 1 picture." });
    try std.testing.expect(f.app.shared.start_check.isSettled());
    const requests = f.world.fake.requests;
    f.tick();
    f.tick();
    try std.testing.expectEqual(requests, f.world.fake.requests);
}

test "Update in the window reads only the names, and the rotations and pictures come in the background after it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    _ = try f.world.installed();
    // A newer patch for the same server: a new build, with the same tables.
    try testing.addNewerBattlestats(f.arena.allocator(), &f.world.fake, testing.battlestats_commit, newer_patch, "CNBetaWin3.3.4");
    try withPictureSites(&f);
    try openedWithAllBut(&f, "ZZZPSTools/images/agent-1011.png");
    const before = (try f.activityText()).len;

    try std.testing.expectEqualStrings("null", try f.ok("update", "{\"pick\":\"newest_build\"}"));
    try std.testing.expectEqualStrings("done", (try f.page.ended()).object.get("outcome").?.string);
    f.app.shared.worker.join();
    try std.testing.expectEqualStrings(newer_patch, (try f.world.state()).active.?.selection.patch.commit);
    try std.testing.expect(!f.world.exists("ZZZPSTools/images/agent-1011.png"));
    try std.testing.expect(!f.page.saw(pictures_progress));
    try expectInOrder(&f, before, &.{ "Names and game details updated from zzz.nanoka.cc.", "Update complete." });
    try std.testing.expect(std.mem.indexOf(u8, (try f.activityText())[before..], "rotations") == null);

    const ended = (try f.activityText()).len;
    f.tick();
    try std.testing.expect(f.world.exists("ZZZPSTools/images/agent-1011.png"));
    try expectInOrder(&f, ended, &.{ background_line, "Got 1 picture." });
    try std.testing.expect(f.app.shared.start_check.isSettled());
    const requests = f.world.fake.requests;
    f.tick();
    f.tick();
    try std.testing.expectEqual(requests, f.world.fake.requests);
}

test "after a first launch's own setup, the background check runs while its ending shows, once" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.app.start_check = .inline_for_tests;
    f.app.shared.start_check.run = &countsRuns;
    check_runs.store(0, .release);
    check_part.store(.all, .release);
    // Nothing set up: nothing to look for.
    f.tick();
    f.tick();
    try std.testing.expectEqual(@as(u32, 0), check_runs.load(.acquire));

    const a = f.arena.allocator();
    const game_path = try f.world.at("game");
    try testing.writeGame(a, std.testing.io, game_path, "CNBetaWin3.3.4");
    const game = try std.json.Stringify.valueAlloc(a, game_path, .{});
    try std.testing.expectEqualStrings("done", try f.runTask("setup.first", &.{ "0", "0", "0", game, "false", "false" }));
    f.tick();
    f.tick();
    try std.testing.expectEqual(@as(u32, 1), check_runs.load(.acquire));
    // The setup read the lists: the run after it gets the rotations and pictures only.
    try std.testing.expectEqual(startcheck.Part.pictures, check_part.load(.acquire));
    // Still the first launch's ending page.
    try expectContains(try f.ok("hello", null), "\"first\":true,\"screen\":\"welcome\"}");

    // Going on to Play starts no other.
    try std.testing.expectEqualStrings("null", try f.ok("welcome.done", null));
    f.tick();
    f.tick();
    try std.testing.expectEqual(@as(u32, 1), check_runs.load(.acquire));
}

test "a check a Setup paused that still ends by itself runs again after that Setup, once" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    _ = try f.world.installed();
    try f.reopen(false);
    f.app.start_check = .threads;
    f.app.shared.start_check.run = &endsByItself;
    check_may_end.store(false, .release);
    f.tick();
    try std.testing.expect(f.app.shared.start_check.busy());

    // A Setup pauses it, and is cancelled at its first question.
    try std.testing.expectEqualStrings("null", try f.ok("setup", null));
    const asked = try f.page.question();
    const cancel = try std.fmt.allocPrint(f.arena.allocator(), "{{\"question\":{d},\"kind\":\"cancel\"}}", .{asked.id});
    try std.testing.expectEqualStrings("null", try f.ok("answer", cancel));
    _ = try f.page.ended();
    f.app.shared.worker.join();
    // Its end is noted while the check still runs; then the check ends by itself.
    f.tick();
    try std.testing.expect(f.app.shared.start_check.busy());
    check_may_end.store(true, .release);
    try std.testing.expect(f.app.idle(5000));
    try std.testing.expect(!f.app.shared.start_check.isSettled());

    // The next tick runs it once more, and that run settles it.
    f.app.start_check = .inline_for_tests;
    f.app.shared.start_check.run = &countsRuns;
    check_runs.store(0, .release);
    check_part.store(.all, .release);
    f.tick();
    f.tick();
    f.tick();
    try std.testing.expectEqual(@as(u32, 1), check_runs.load(.acquire));
    try std.testing.expectEqual(startcheck.Part.pictures, check_part.load(.acquire));
    try std.testing.expect(f.app.shared.start_check.isSettled());
}

// ---- Play ----

const battles_mod = @import("../battles.zig");
const logs_mod = @import("../logs.zig");

fn onOff(on: bool) []const u8 {
    return if (on) "on" else "off";
}

/// Play's row running `run` in place of `run`, as the window's worker runs it.
fn playRow(run: *const fn (setup.Context, std.json.Value) anyerror!void) worker.Task {
    var row = playscreen.play_task;
    row.run = run;
    return row;
}

/// Waits for the Activity line `text` to reach the page.
fn lineShown(f: *Fixture, text: []const u8) !void {
    while (true) {
        const batch = try f.page.nextEvent("activity");
        for (batch.array.items) |line| {
            if (std.mem.eql(u8, line.object.get("text").?.string, text)) return;
        }
    }
}

/// As `run` with the window: `starting` until a question is answered, then `running` with the
/// game; in its play loop it takes a key and the UID box's kick, says them, and ends.
fn playsAKey(ctx: setup.Context, _: std.json.Value) anyerror!void {
    ctx.events.runState(.{ .phase = .starting, .step = .game });
    _ = try ctx.events.prompter.yesNo("Go on?", true);
    ctx.events.runState(.{ .phase = .running, .step = .game, .game = true });
    ctx.events.say(.info, "Listening.", .{});
    var key: ?u8 = null;
    var kick: ?[]const u8 = null;
    // The fake system's sleep takes no time, so an empty look waits a little for real; 5 s at most.
    for (0..1000) |_| {
        if (key == null) key = ctx.system.readKey(250);
        if (kick == null) kick = ctx.events.kickAsked();
        if (key != null and kick != null) break;
        try ctx.io.sleep(.fromMilliseconds(5), .awake);
    } else return error.NothingPressed;
    ctx.events.say(.info, "Read {c}; kick {s}.", .{ key.?, kick.? });
}

test "keys and kicks go to the run only when it plays" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    _ = try f.world.installed();
    const not_here = "The servers aren't running from this window.";

    // No run: refused in words; a key that isn't Play's, or an empty box, isn't understood.
    try f.refused("play.key", "{\"key\":\"q\"}", not_here);
    try f.refused("play.key", "{\"key\":\"x\"}", commands.not_understood);
    try f.refused("play.kick", "{\"uid\":\"667\"}", "Start the servers to kick a player.");
    try f.refused("play.kick", "{\"uid\":\"\"}", commands.not_understood);

    // The servers here: refused while they start, then the key and the kick reach the run.
    try f.app.shared.worker.start(playRow(&playsAKey), "");
    const asked = try f.page.question();
    try f.refused("play.key", "{\"key\":\"q\"}", "The servers are still starting.");
    try f.refused("play.kick", "{\"uid\":\"667\"}", "The servers are still starting.");
    try std.testing.expectEqualStrings("null", try f.ok("answer", try std.fmt.allocPrint(f.arena.allocator(), "{{\"question\":{d},\"kind\":\"answer\",\"value\":true}}", .{asked.id})));
    try lineShown(&f, "Listening.");
    try std.testing.expectEqualStrings("null", try f.ok("play.key", "{\"key\":\"q\"}"));
    try std.testing.expectEqualStrings("null", try f.ok("play.kick", "{\"uid\":\"667\"}"));
    try std.testing.expectEqualStrings("done", (try f.page.ended()).object.get("outcome").?.string);
    f.app.shared.worker.join();
    try expectContains(try f.activityText(), "Read q; kick 667.");
    // Ended: refused again, never kept for a later run.
    try f.refused("play.key", "{\"key\":\"a\"}", not_here);
    try std.testing.expect(!f.page.saw("\"name\":\"kick\""));

    // The servers from a terminal: no key reaches them, and Kick runs as its own task, as `k` does.
    f.world.system.others = &.{.{ .pid = 900, .name = "ZZZPSTools.exe" }};
    try f.writeRoot("run.lock", ".{ .command = .run, .pid = 900, .program = \"ZZZPSTools.exe\" }");
    try f.refused("play.key", "{\"key\":\"q\"}", not_here);
    try std.testing.expectEqualStrings("null", try f.ok("play.kick", "{\"uid\":\"667\"}"));
    const kicked = try f.page.ended();
    f.app.shared.worker.join();
    try std.testing.expectEqualStrings("kick", kicked.object.get("name").?.string);
    try std.testing.expectEqualStrings("play", kicked.object.get("screen").?.string);
    try std.testing.expectEqualStrings("done", kicked.object.get("outcome").?.string);
    try expectContains(try f.activityText(), "Nobody has logged in yet, so there's nobody to kick.");
}

test "the checkboxes save only while nothing runs" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const busy = "A task is still running. Wait for it to finish, or stop it first.";

    // Nothing set up: nothing is saved, not even a state.zon of answers.
    try f.refused("play.choose", "{\"console\":false}", "ZZZPSTools isn't set up yet.");
    try std.testing.expect(!f.world.exists("ZZZPSTools/state.zon"));

    const game = try f.world.installed();
    const folder = try gameFolder(f.world);
    try std.testing.expectEqualStrings("null", try f.ok("play.choose", "{\"console\":false}"));
    try std.testing.expect(!(try f.world.state()).answers.show_console);
    try std.testing.expectEqualStrings("null", try f.ok("play.choose", "{\"logs\":true}"));
    try std.testing.expect((try f.world.state()).answers.save_logs);

    // While a task runs, nothing is saved: the task may be saving state.zon itself.
    try f.app.shared.worker.start(testRow(&asksForName), "");
    _ = try f.page.question();
    try f.refused("play.choose", "{\"console\":true}", busy);
    try f.refused("play.choose", "{\"logs\":false}", busy);
    try std.testing.expectEqualStrings("null", try f.ok("task.stop", null));
    _ = try f.page.ended();
    f.app.shared.worker.join();
    var saved = (try f.world.state()).answers;
    try std.testing.expect(!saved.show_console and saved.save_logs);

    // Live audio, once it's set up.
    try f.refused("play.choose", "{\"live\":true}", commands.not_understood);
    var current = try f.world.state();
    current.live_audio = .{ .on = false, .live_folder = "D:\\Live", .game_folder = game };
    var root = try std.Io.Dir.cwd().openDir(std.testing.io, f.world.root, .{});
    defer root.close(std.testing.io);
    try state_mod.save(std.testing.io, root, current);
    try std.testing.expectEqualStrings("null", try f.ok("play.choose", "{\"live\":true}"));
    try std.testing.expect((try f.world.state()).live_audio.?.on);
    try std.testing.expectEqualStrings("null", try f.ok("play.choose", "{\"live\":false}"));
    try std.testing.expect(!(try f.world.state()).live_audio.?.on);

    // One checkbox at a time.
    try f.refused("play.choose", "{\"console\":true,\"logs\":true}", commands.not_understood);
    try f.refused("play.choose", "{}", commands.not_understood);
    saved = (try f.world.state()).answers;
    try std.testing.expect(!saved.show_console and saved.save_logs);
    // The rest of state.zon is left as it was.
    try std.testing.expectEqualStrings(folder, try gameFolder(f.world));
    try std.testing.expectEqualStrings("D:\\Live", (try f.world.state()).live_audio.?.live_folder);
}

test "the checkboxes wait for the next start while the servers run" {
    defer zift.clearStop();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const next_start = "This applies the next time the servers start.";
    const game = try f.world.installed();
    var current = try f.world.state();
    current.live_audio = .{ .on = false, .live_folder = "D:\\Live", .game_folder = game };
    var root = try std.Io.Dir.cwd().openDir(std.testing.io, f.world.root, .{});
    defer root.close(std.testing.io);
    try state_mod.save(std.testing.io, root, current);
    const choices = [_][]const u8{ "{\"console\":false}", "{\"logs\":true}", "{\"live\":true}" };

    // From this window: Play's run.
    try f.app.shared.worker.start(playRow(&playsUntilStopped), "{\"saved\":true}");
    try lineShown(&f, "Playing.");
    for (choices) |args| try f.refused("play.choose", args, next_start);
    f.app.shared.worker.stop();
    _ = try f.page.ended();
    f.app.shared.worker.join();

    // From a terminal.
    f.world.system.others = &.{.{ .pid = 900, .name = "ZZZPSTools.exe" }};
    try f.writeRoot("run.lock", ".{ .command = .run, .pid = 900, .program = \"ZZZPSTools.exe\" }");
    for (choices) |args| try f.refused("play.choose", args, next_start);

    // Nothing was saved.
    const after = try f.world.state();
    try std.testing.expect(after.answers.show_console);
    try std.testing.expect(!after.answers.save_logs);
    try std.testing.expect(!after.live_audio.?.on);
}

/// As `run` does once the servers have stopped with the beta's audio still out: `stopped`, waiting
/// for the game to close (here, for a question's answer).
fn waitsForTheGame(ctx: setup.Context, _: std.json.Value) anyerror!void {
    ctx.events.runState(.{ .phase = .stopped, .step = .game, .game = true, .live_on = false, .live = .coming_out, .saved = true });
    _ = try ctx.events.prompter.yesNo("Has the game closed?", true);
}

test "Live audio waits for the run's end once the servers have stopped" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const next_start = "This applies the next time the servers start.";
    const not_here = "The servers aren't running from this window.";
    const game = try f.world.installed();
    var current = try f.world.state();
    current.live_audio = .{ .on = false, .live_folder = "D:\\Live", .game_folder = game };
    var root = try std.Io.Dir.cwd().openDir(std.testing.io, f.world.root, .{});
    defer root.close(std.testing.io);
    try state_mod.save(std.testing.io, root, current);

    // While `run` waits for the game to close, Live audio (its key, or the checkbox) is refused in
    // the words the checkboxes have while the servers run; the other keys aren't for it.
    try f.app.shared.worker.start(playRow(&waitsForTheGame), "");
    const asked = try f.page.question();
    try f.refused("play.key", "{\"key\":\"a\"}", next_start);
    try f.refused("play.choose", "{\"live\":true}", next_start);
    try f.refused("play.key", "{\"key\":\"q\"}", not_here);
    try f.refused("play.key", "{\"key\":\"v\"}", not_here);
    try std.testing.expectEqualStrings("null", try f.ok("answer", try std.fmt.allocPrint(f.arena.allocator(), "{{\"question\":{d},\"kind\":\"answer\",\"value\":true}}", .{asked.id})));
    _ = try f.page.ended();
    f.app.shared.worker.join();
    try std.testing.expect(!(try f.world.state()).live_audio.?.on);

    // Once the run has ended, it's a saved choice again; no key reaches a run that isn't there.
    try std.testing.expectEqualStrings("null", try f.ok("play.choose", "{\"live\":true}"));
    try std.testing.expect((try f.world.state()).live_audio.?.on);
    try f.refused("play.key", "{\"key\":\"a\"}", not_here);
}

/// As `run` does when the window closes while its stop question waits: `running`, then
/// `confirm_stop` asking "Stop the servers anyway?"; a Stop cancels it, and the errdefer stops the
/// servers, saving everyone first.
fn asksToStopThenIsStopped(ctx: setup.Context, _: std.json.Value) anyerror!void {
    ctx.events.runState(.{ .phase = .running, .step = .game, .game = true, .since = 1790622930 });
    ctx.events.runState(.{ .phase = .confirm_stop, .step = .game, .game = true, .since = 1790622930 });
    _ = ctx.events.prompter.yesNo("The game is still running. Stop the servers anyway? Changes are saved first.", false) catch |err| {
        ctx.events.say(.info, "The stop question was cancelled; Zift's flag: {s}.", .{onOff(zift.stopRequested())});
        ctx.events.runState(.{ .phase = .stopping, .step = .game, .game = true, .since = 1790622930 });
        ctx.events.runState(.{ .phase = .stopped, .step = .game, .game = true, .since = 1790622930, .saved = true });
        return err;
    };
    return error.NotCancelled;
}

test "closing while the stop question waits" {
    defer zift.clearStop();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.app.shared.worker.start(playRow(&asksToStopThenIsStopped), "");
    _ = try f.page.question();
    try std.testing.expectEqual(Close.ask, f.app.closeRequested());
    try std.testing.expectEqual(@as(usize, 1), f.page.count(play_closing_event));
    try std.testing.expectEqualStrings("null", try f.ok("close.confirm", null));
    try std.testing.expectEqual(@as(usize, 1), f.page.count(play_stopping_event));
    try std.testing.expectEqualStrings("stopped", (try f.page.ended()).object.get("outcome").?.string);
    f.app.shared.worker.join();
    try expectContains(try f.activityText(), "The stop question was cancelled; Zift's flag: off.");
    try std.testing.expectEqual(@as(usize, 1), f.page.count("{\"event\":\"stopped\",\"data\":{\"title\":\"Servers stopped\",\"text\":\"Changes are saved. You can safely close the game now.\",\"close\":\"Close\"}}"));
    try std.testing.expectEqual(@as(usize, 0), try f.closes());
    try std.testing.expectEqualStrings("null", try f.ok("window.close", null));
    try std.testing.expectEqual(@as(usize, 1), try f.closes());
}

/// As `run` does with the window's Stop: `running` with the game (with {"starting":true}, first
/// `starting`, waiting on a question) until Stop is asked; then `stopping` and `stopped` with args'
/// "saved". It says Zift's flag as it saw it.
fn playsUntilStopped(ctx: setup.Context, args: std.json.Value) anyerror!void {
    const saved: ?bool = switch (args.object.get("saved") orelse .null) {
        .bool => |b| b,
        else => null,
    };
    if (args.object.get("starting") != null) {
        ctx.events.runState(.{ .phase = .starting, .step = .servers });
        _ = ctx.events.prompter.yesNo("Go on?", true) catch |err| {
            ctx.events.say(.info, "Stopped while starting; Zift's flag: {s}.", .{onOff(zift.stopRequested())});
            ctx.events.runState(.{ .phase = .stopped, .step = .servers });
            return err;
        };
    }
    ctx.events.runState(.{ .phase = .running, .step = .game, .game = true, .since = 1790622930 });
    ctx.events.say(.info, "Playing.", .{});
    for (0..1000) |_| {
        if (ctx.events.stopAsked()) break;
        _ = ctx.system.readKey(250);
        try ctx.io.sleep(.fromMilliseconds(5), .awake);
    } else return error.NeverStopped;
    ctx.events.say(.info, "Stop asked; Zift's flag: {s}.", .{onOff(zift.stopRequested())});
    ctx.events.runState(.{ .phase = .stopping, .step = .game, .game = true, .since = 1790622930 });
    ctx.events.runState(.{ .phase = .stopped, .step = .game, .since = 1790622930, .saved = saved });
}

const play_closing_event = "{\"event\":\"closing\",\"data\":{\"label\":\"Play\",\"title\":\"The servers are running\",\"text\":\"Stop them and close ZZZPSTools? Changes are saved first.\",\"keep\":\"Cancel\",\"confirm\":\"Stop and close\"}}";
const play_stopping_event = "{\"event\":\"stopping\",\"data\":{\"label\":\"Play\",\"title\":\"Saving and stopping\u{2026}\",\"text\":\"Every player is kicked first, so their changes are saved.\"}}";

test "closing while the servers run" {
    const cases = [_]struct { args: []const u8, text: []const u8, said: []const u8, outcome: []const u8 }{
        .{ .args = "{\"saved\":true}", .text = "Changes are saved. You can safely close the game now.", .said = "Stop asked; Zift's flag: off.", .outcome = "done" },
        .{ .args = "{\"saved\":false}", .text = "Not every change could be saved. The Activity says why.", .said = "Stop asked; Zift's flag: off.", .outcome = "done" },
        .{ .args = "{\"starting\":true}", .text = "The servers are stopped.", .said = "Stopped while starting; Zift's flag: on.", .outcome = "stopped" },
    };
    for (cases) |case| {
        defer zift.clearStop();
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const a = f.arena.allocator();

        try f.app.shared.worker.start(playRow(&playsUntilStopped), case.args);
        if (std.mem.indexOf(u8, case.args, "starting") != null) _ = try f.page.question() else try lineShown(&f, "Playing.");
        // X: the close box in Play's words; the page's Close can't close it while the run goes on.
        try std.testing.expectEqual(Close.ask, f.app.closeRequested());
        try std.testing.expectEqual(@as(usize, 1), f.page.count(play_closing_event));
        try f.refused("window.close", null, "A task is still running. Wait for it to finish, or stop it first.");
        // Stop and close: the run's own Stop (it asks nothing), with Play's box while it stops.
        try std.testing.expectEqualStrings("null", try f.ok("close.confirm", null));
        try std.testing.expectEqual(@as(usize, 1), f.page.count(play_stopping_event));
        try std.testing.expectEqualStrings(case.outcome, (try f.page.ended()).object.get("outcome").?.string);
        f.app.shared.worker.join();
        try expectContains(try f.activityText(), case.said);
        try std.testing.expect(!f.page.saw("Stop the servers anyway?"));

        // Then the stopped box, and the window waits for its Close.
        const stopped = try std.fmt.allocPrint(a, "{{\"event\":\"stopped\",\"data\":{{\"title\":\"Servers stopped\",\"text\":\"{s}\",\"close\":\"Close\"}}}}", .{case.text});
        try std.testing.expectEqual(@as(usize, 1), f.page.count(stopped));
        try std.testing.expectEqual(@as(usize, 0), try f.closes());
        f.tick();
        f.tick();
        try std.testing.expectEqual(@as(usize, 0), try f.closes());
        try std.testing.expectEqualStrings("null", try f.ok("window.close", null));
        try std.testing.expectEqual(@as(usize, 1), try f.closes());
        // The next X closes at once too.
        try std.testing.expectEqual(Close.close, f.app.closeRequested());
    }
}

test "the next X after the servers stopped for closing closes at once" {
    defer zift.clearStop();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.app.shared.worker.start(playRow(&playsUntilStopped), "{\"saved\":true}");
    try lineShown(&f, "Playing.");
    try std.testing.expectEqual(Close.ask, f.app.closeRequested());
    // A second X while the box shows is Stop and close, as for any task.
    try std.testing.expectEqual(Close.ask, f.app.closeRequested());
    try std.testing.expectEqual(@as(usize, 1), f.page.count(play_stopping_event));
    _ = try f.page.ended();
    f.app.shared.worker.join();
    try std.testing.expectEqual(@as(usize, 1), f.page.count("\"event\":\"stopped\""));
    try std.testing.expectEqual(@as(usize, 0), try f.closes());
    try std.testing.expectEqual(Close.close, f.app.closeRequested());
}

test "Windows shutting down, or the page gone, stops the servers and closes with no box" {
    for (0..2) |which| {
        defer zift.clearStop();
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        try f.app.shared.worker.start(playRow(&playsUntilStopped), "{\"saved\":true}");
        try lineShown(&f, "Playing.");
        if (which == 0) _ = f.app.ending() else f.app.closeWhenStopped();
        try std.testing.expectEqualStrings("done", (try f.page.ended()).object.get("outcome").?.string);
        f.app.shared.worker.join();
        try std.testing.expectEqual(@as(usize, 1), try f.closes());
        try std.testing.expectEqual(@as(usize, 0), f.page.count("\"event\":\"stopped\""));
        try std.testing.expectEqual(@as(usize, 0), f.page.count("\"event\":\"closing\""));
    }
    // The page gone with no task: the window closes at once.
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.app.closeWhenStopped();
    try std.testing.expectEqual(@as(usize, 1), try f.closes());
}

test "Windows shutting down is held until the servers have stopped, but not for ever" {
    defer zift.clearStop();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.app.shared.worker.start(playRow(&playsUntilStopped), "{\"saved\":true}");
    try lineShown(&f, "Playing.");
    // Nothing has asked it to stop, so the wait runs out.
    try std.testing.expect(!f.app.waitForEnd(60));
    try std.testing.expect(f.app.shared.worker.busy());
    try std.testing.expectEqualStrings("Saving the game and stopping the servers\u{2026}", f.app.ending() orelse return error.NothingToWaitFor);
    try std.testing.expect(f.app.waitForEnd(10_000));
    try std.testing.expect(!f.app.shared.worker.busy());
    f.app.shared.worker.join();
}

test "Battle logs folder and the site" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const io = std.testing.io;
    const sep = std.fs.path.sep_str;

    try f.refused("play.logs", null, "No battles yet. They appear here when a battle ends while the servers run.");
    try std.testing.expectEqual(@as(usize, 0), (try f.jobs()).len);

    // data\logs with no battle in it yet: the folder, nothing selected.
    try f.world.tmp.dir.createDirPath(io, "ZZZPSTools/data/logs");
    try std.testing.expectEqualStrings("null", try f.ok("play.logs", null));
    var jobs = try f.jobs();
    try std.testing.expectEqual(@as(usize, 1), jobs.len);
    try std.testing.expect(std.mem.endsWith(u8, jobs[0].show.folder, "data" ++ sep ++ "logs"));
    try std.testing.expect(jobs[0].show.item == null);

    // The newest battle: its session folder, with it selected.
    var session = try f.world.tmp.dir.createDirPathOpen(io, "ZZZPSTools/data/logs/2026-11-02_21-02-11", .{});
    defer session.close(io);
    try battles_mod.battleIn(session, "B01 test", .{ .number = 1, .report = "a report" });
    try std.testing.expectEqualStrings("null", try f.ok("play.logs", null));
    jobs = try f.jobs();
    try std.testing.expectEqual(@as(usize, 1), jobs.len);
    try std.testing.expect(std.mem.endsWith(u8, jobs[0].show.folder, "logs" ++ sep ++ "2026-11-02_21-02-11"));
    try std.testing.expect(std.mem.endsWith(u8, jobs[0].show.item.?, "2026-11-02_21-02-11" ++ sep ++ "B01 test"));

    try std.testing.expectEqualStrings("null", try f.ok("play.site", null));
    jobs = try f.jobs();
    try std.testing.expectEqual(@as(usize, 1), jobs.len);
    try std.testing.expectEqualStrings(logs_mod.site, jobs[0].open_url);

    // Upstream remielle writes no battle logs: neither opens.
    _ = try f.world.installed();
    try std.testing.expectEqualStrings("null", try f.ok("play.logs", null));
    _ = try f.jobs();
    var current = try f.world.state();
    current.active.?.selection.source = .remielle;
    var root = try std.Io.Dir.cwd().openDir(io, f.world.root, .{});
    defer root.close(io);
    try state_mod.save(io, root, current);
    const upstream = "Upstream remielle doesn't write battle logs; Battle-stats does. To switch, use Setup.";
    try f.refused("play.logs", null, upstream);
    try f.refused("play.site", null, upstream);
    try std.testing.expectEqual(@as(usize, 0), (try f.jobs()).len);
}

test "Play's facts and the UID box are looks" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try expectContains(try f.ok("play.facts", null), "\"set_up\":false");
    _ = try f.world.installed();
    try expectContains(try f.ok("play.facts", null), "\"server\":\"Battle-stats for CNBetaWin3.3.4\"");
    try std.testing.expectEqualStrings("{\"text\":\"not on this server yet\"}", try f.ok("play.uid", "{\"uid\":\"666\"}"));
}

var lane_hold: changes_mod.Hold = .{};
var lane_ended: std.atomic.Value(bool) = .init(false);

/// A change that waits until the test lets it go, then says so.
fn heldChange(ctx: changes_mod.Context, _: std.json.Value) anyerror!void {
    lane_hold.wait(ctx.io);
    ctx.events.say(.info, "Sent.", .{});
    lane_ended.store(true, .release);
}

/// Lets the held change go a moment after it's called, on a thread of its own.
fn letTheLaneGoSoon() void {
    std.testing.io.sleep(.fromMilliseconds(100), .awake) catch {};
    lane_hold.letGo(std.testing.io);
}

test "closing waits for the lane" {
    const io = std.testing.io;
    var f: Fixture = undefined;
    try f.init();
    var closed = false;
    defer if (!closed) f.deinit();
    {
        var root = try std.Io.Dir.cwd().openDir(io, f.world.root, .{});
        defer root.close(io);
        try state_mod.save(io, root, .{ .active = .{ .folder = "x", .selection = state_mod.sample_entry } });
    }
    const change: changes_mod.Change = .{ .label = "Character", .screen = "character", .run = heldChange };
    lane_hold = .{};
    lane_ended.store(false, .release);
    try f.app.startChange(change, "");
    try expectContains(try f.app.factsJson(f.arena.allocator()), "\"sending\":true");
    try std.testing.expectError(error.ChangeBusy, f.app.startChange(change, ""));

    // `idle` returns only once the change has ended.
    const releaser = try std.Thread.spawn(.{}, letTheLaneGoSoon, .{});
    try std.testing.expect(f.app.idle(10_000));
    releaser.join();
    try std.testing.expect(lane_ended.load(.acquire));
    try std.testing.expect(!f.app.shared.changes.busy());
    try expectContains(try f.app.factsJson(f.arena.allocator()), "\"sending\":false");
    try std.testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":true}", try std.json.Stringify.valueAlloc(f.arena.allocator(), try f.page.nextEvent("changed"), .{}));

    // `deinit` waits for one still being sent.
    lane_hold = .{};
    lane_ended.store(false, .release);
    try f.app.startChange(change, "");
    const second = try std.Thread.spawn(.{}, letTheLaneGoSoon, .{});
    closed = true;
    f.deinit();
    second.join();
    try std.testing.expect(lane_ended.load(.acquire));
}

test "closing gives a change its own wait, up to a limit" {
    const io = std.testing.io;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    _ = try f.world.installed();
    // None is running.
    try std.testing.expect(f.app.finishChange(0));

    lane_hold = .{};
    lane_ended.store(false, .release);
    // Let go before the App closes, however the test ends.
    defer lane_hold.letGo(io);
    try f.app.startChange(.{ .label = "Character", .screen = "character", .run = heldChange }, "");
    // One that hangs is given up on, and is still running.
    try std.testing.expect(!f.app.finishChange(50));
    try std.testing.expect(!lane_ended.load(.acquire));
    try std.testing.expect(f.app.shared.changes.busy());

    const releaser = try std.Thread.spawn(.{}, letTheLaneGoSoon, .{});
    try std.testing.expect(f.app.finishChange(10_000));
    releaser.join();
    try std.testing.expect(lane_ended.load(.acquire));
}

var look_read: std.atomic.Value(u32) = .init(0);

/// A look that waits until the test lets it go, then reads what the window sent.
fn heldLookReadsSent(look: worker.Look, _: std.json.Value) anyerror![]const u8 {
    lane_hold.wait(look.io);
    look_read.store(look.changes.sent.after(666, 1331, "level", 100) orelse 1, .release);
    return "null";
}

test "closing frees what was sent only after the looks that read it" {
    var f: Fixture = undefined;
    try f.init();
    var closed = false;
    defer if (!closed) f.deinit();
    try f.app.shared.changes.sent.put(666, 1331, "level", 50, 120);
    lane_hold = .{};
    look_read.store(0, .release);
    // A look on a thread of its own, still running when the window closes.
    try LookRun.start(&f.app, heldLookReadsSent, "{\"call\":\"character.view\",\"id\":1}");
    const releaser = try std.Thread.spawn(.{}, letTheLaneGoSoon, .{});
    closed = true;
    f.deinit();
    releaser.join();
    try std.testing.expectEqual(@as(u32, 50), look_read.load(.acquire));
}

test "a failed look names the site that refused it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const failure = net_mod.Failure.of(.rate_limited, "gitlab.com");
    try std.testing.expectEqualStrings(
        "gitlab.com is limiting downloads from this connection. Try again in a few minutes.",
        failureText(a, error.RateLimited, &failure),
    );
    try std.testing.expectEqualStrings(
        "GitHub is limiting downloads from this connection (60 an hour without an account). Try again in an hour.",
        failureText(a, error.RateLimited, null),
    );
}

/// What `seesCopiesLook` found in its look's network, for the tests.
var look_copies: struct { set: bool = false, root: []const u8 = "", fresh: bool = false, said: bool = false } = .{};

/// Notes what its network's copies are, then marks a repo as tried in them.
fn seesCopiesLook(look: worker.Look, _: std.json.Value) anyerror![]const u8 {
    const copies = look.net.copies orelse return "null";
    look_copies = .{ .set = true, .root = copies.root, .fresh = copies.tried.count() == 0, .said = copies.events != null };
    try copies.tried.put(copies.allocator, "b", .{});
    return "null";
}

test "each look gets its own record of the repo copies, rooted at the ZZZPSTools folder" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // Inline, as tests run looks, twice: the second look's record is a new one.
    for (0..2) |_| {
        look_copies = .{};
        var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer scratch.deinit();
        f.app.lookNow(scratch.allocator(), .null, seesCopiesLook, .null);
        try std.testing.expect(look_copies.set);
        try std.testing.expectEqualStrings(f.world.root, look_copies.root);
        try std.testing.expect(look_copies.fresh);
    }
    // On a thread of its own, as the window runs them.
    look_copies = .{};
    try LookRun.start(&f.app, seesCopiesLook, "{\"call\":\"character.view\",\"id\":1}");
    f.app.joinLooks(.all);
    try std.testing.expect(look_copies.set);
    try std.testing.expectEqualStrings(f.world.root, look_copies.root);
    try std.testing.expect(look_copies.fresh);
    // A look fetches a copy without a word.
    try std.testing.expect(!look_copies.said);
}
