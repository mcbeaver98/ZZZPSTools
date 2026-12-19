//! The worker: runs one task at a time for the window, on a thread of its own, and is the
//! window's side of `Events` and `Prompter`. A task's messages reach the page through the
//! outbox, and its questions wait for the page's answer, as the command line waits for typing.
//! No window code here, so all of it is tested without one.

const std = @import("std");
const zift = @import("zift");
const builder = @import("../builder.zig");
const catalog = @import("../catalog.zig");
const console = @import("../console.zig");
const events_mod = @import("../events.zig");
const gameinfo = @import("../gameinfo.zig");
const layout_mod = @import("../layout.zig");
const log_mod = @import("../log.zig");
const net_mod = @import("../net.zig");
const picture = @import("../picture.zig");
const setup = @import("../setup.zig");
const state_mod = @import("../state.zig");
const status = @import("../status.zig");
const system_mod = @import("../system.zig");
const win = @import("../win.zig");
const words = @import("../words.zig");
const activity_mod = @import("activity.zig");
const changes_mod = @import("changes.zig");
const Activity = activity_mod.Activity;
const menu = @import("menu.zig");
const settingsfile = @import("settingsfile.zig");
const taskstate = @import("taskstate.zig");
const wording = @import("wording.zig");

const Events = events_mod.Events;
const Level = events_mod.Level;
const RunState = events_mod.RunState;

/// JSON for the page, from any thread. `wake` asks the window's thread to send it
/// (window.wake in the program).
pub const Outbox = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    wake: Wake,
    mutex: std.Io.Mutex = .init,
    /// Replies and events waiting, oldest first, each owned by `gpa`.
    waiting: std.ArrayList([]u8) = .empty,
    /// Activity lines' JSON waiting, oldest first, each owned by `gpa`.
    lines: std.ArrayList([]u8) = .empty,
    /// The task snapshot changed since `take` last sent it.
    task_changed: bool = false,
    /// Where `take` gets the latest task snapshot; null when no worker is watched.
    task_source: ?TaskSource = null,
    /// The window has been woken and has not yet taken what's waiting.
    wake_pending: bool = false,

    pub const Wake = struct { context: *anyopaque, call: *const fn (*anyopaque) void };

    /// Builds the latest task snapshot's JSON ("null" before the first task) when `take` sends it.
    pub const TaskSource = struct { context: *anyopaque, json: *const fn (*anyopaque, std.mem.Allocator) anyerror![]const u8 };

    pub fn init(gpa: std.mem.Allocator, io: std.Io, wake: Wake) Outbox {
        return .{ .gpa = gpa, .io = io, .wake = wake };
    }

    pub fn deinit(self: *Outbox) void {
        for (self.waiting.items) |text| self.gpa.free(text);
        self.waiting.deinit(self.gpa);
        for (self.lines.items) |text| self.gpa.free(text);
        self.lines.deinit(self.gpa);
    }

    /// Where `take` gets the task snapshot, until `forgetTask`. The source's context must stay
    /// put and alive until then.
    pub fn watchTask(self: *Outbox, source: TaskSource) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.task_source = source;
    }

    /// Stops `take` calling the task source, which is about to go.
    pub fn forgetTask(self: *Outbox) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.task_source = null;
    }

    /// Queues one Activity line's JSON (`activity.lineJson`); `take` sends every waiting line as
    /// one `activity` event whose data is an array, oldest first.
    pub fn line(self: *Outbox, line_json: []const u8) void {
        const copy = self.gpa.dupe(u8, line_json) catch return;
        const woken = wakes: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.lines.append(self.gpa, copy) catch {
                self.gpa.free(copy);
                return;
            };
            break :wakes self.claimWake();
        };
        if (woken) self.wake.call(self.wake.context);
    }

    /// The task snapshot changed: `take` sends the newest one, once, as the `task` event.
    pub fn markTask(self: *Outbox) void {
        const woken = wakes: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.task_changed = true;
            break :wakes self.claimWake();
        };
        if (woken) self.wake.call(self.wake.context);
    }

    /// Moves the waiting lines into one `activity` batch at the end of `waiting`, so a message
    /// pushed next comes after them, as it happened. With no memory for it they stay as lines.
    /// Called with the mutex held.
    fn sealLines(self: *Outbox) void {
        if (self.lines.items.len == 0) return;
        const batch = activityBatch(self.gpa, self.lines.items) catch return;
        self.waiting.append(self.gpa, @constCast(batch)) catch {
            self.gpa.free(batch);
            return;
        };
        for (self.lines.items) |text| self.gpa.free(text);
        self.lines.clearRetainingCapacity();
    }

    /// Whether the caller must wake the window: only when no wake is pending. Called with the
    /// mutex held.
    fn claimWake(self: *Outbox) bool {
        if (self.wake_pending) return false;
        self.wake_pending = true;
        return true;
    }

    /// Queues a copy of `json` and wakes the window's thread. With no memory for it, it's dropped.
    pub fn post(self: *Outbox, json: []const u8) void {
        const copy = self.gpa.dupe(u8, json) catch return;
        self.push(copy);
    }

    /// Queues `{"event":"<name>","data":<data_json>}`.
    pub fn event(self: *Outbox, name: []const u8, data_json: []const u8) void {
        var out: std.Io.Writer.Allocating = .init(self.gpa);
        writeEvent(&out.writer, name, data_json) catch {
            out.deinit();
            return;
        };
        const text = out.toOwnedSlice() catch {
            out.deinit();
            return;
        };
        self.push(text);
    }

    fn push(self: *Outbox, text: []u8) void {
        const woken = wakes: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.sealLines();
            self.waiting.append(self.gpa, text) catch {
                self.gpa.free(text);
                return;
            };
            break :wakes self.claimWake();
        };
        if (woken) self.wake.call(self.wake.context);
    }

    /// Everything waiting, oldest first, copied into `allocator`: the messages, then one
    /// `activity` event with every waiting line, then the `task` event with the newest snapshot
    /// when it changed. What's taken is gone from the outbox, and whatever is pushed from now on
    /// wakes the window again. With no memory for it all, nothing is taken.
    pub fn take(self: *Outbox, allocator: std.mem.Allocator) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        errdefer out.deinit(allocator);
        errdefer for (out.items) |text| allocator.free(text);
        var source: ?TaskSource = null;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            // First, so anything pushed after this wakes the window again.
            self.wake_pending = false;
            try out.ensureTotalCapacity(allocator, self.waiting.items.len + 2);
            for (self.waiting.items) |text| out.appendAssumeCapacity(try allocator.dupe(u8, text));
            if (self.lines.items.len != 0) out.appendAssumeCapacity(try activityBatch(allocator, self.lines.items));
            if (self.task_changed) source = self.task_source;
            for (self.waiting.items) |text| self.gpa.free(text);
            self.waiting.clearRetainingCapacity();
            for (self.lines.items) |text| self.gpa.free(text);
            self.lines.clearRetainingCapacity();
            self.task_changed = false;
        }
        // Outside the lock: the source takes the worker's, which holds this one's when it posts.
        if (source) |s| {
            const json = s.json(s.context, allocator) catch |err| {
                self.markTaskQuietly();
                return err;
            };
            out.appendAssumeCapacity(try writeEventAlloc(allocator, "task", json));
        }
        return out.toOwnedSlice(allocator);
    }

    /// The task snapshot is still owed to the page, but no wake is needed: `take` is running.
    fn markTaskQuietly(self: *Outbox) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.task_changed = true;
    }
};

/// `{"event":"activity","data":[<line>,...]}`, in `allocator`.
fn activityBatch(allocator: std.mem.Allocator, lines: []const []u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.writeAll("{\"event\":\"activity\",\"data\":[");
    for (lines, 0..) |text, n| {
        if (n != 0) try out.writer.writeByte(',');
        try out.writer.writeAll(text);
    }
    try out.writer.writeAll("]}");
    return out.toOwnedSlice();
}

fn writeEventAlloc(allocator: std.mem.Allocator, name: []const u8, data_json: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try writeEvent(&out.writer, name, data_json);
    return out.toOwnedSlice();
}

fn writeEvent(w: *std.Io.Writer, name: []const u8, data_json: []const u8) !void {
    try w.writeAll("{\"event\":");
    try std.json.Stringify.value(name, .{}, w);
    try w.writeAll(",\"data\":");
    try w.writeAll(data_json);
    try w.writeByte('}');
}

/// A task row's fixed facts (filled from the command table). The strings must outlive the worker.
pub const Task = struct {
    name: []const u8,
    label: []const u8,
    title: []const u8,
    screen: []const u8,
    run: *const fn (ctx: setup.Context, args: std.json.Value) anyerror!void,
    /// The words for how the task ends and for Stop.
    ends: taskstate.Ends = .{},
    /// The task is `run`: its Stop is `Events.stopAsked` (Zift's flag only while the phase is
    /// `starting`), it takes keys and kicks, its `run` state goes in the snapshot.
    run_task: bool = false,
    /// The close box's words for this task, or null for the usual "{label} is still working."
    closing: ?taskstate.Closing = null,
};

/// What a look (a command that reads facts on a short thread of its own) gets: its own arena, and
/// what the window knew when it started. Every screen's looks share it here, since the command
/// table imports the screens.
pub const Look = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    layout: layout_mod.Layout,
    system: system_mod.System,
    settings: settingsfile.Settings,
    servers: menu.Servers,
    /// The running task's label, or null when none runs.
    task_label: ?[]const u8,
    /// ZZZPSTools' version.
    version: []const u8,
    /// The base's network, with no notes, the look's own slot for its last failure and its own
    /// record of the local git copies.
    net: net_mod.Net,
    /// Unix seconds when the look started.
    now: i64,
    /// A newer ZZZPSTools release the window has heard of, or null.
    newer_release: ?[]const u8,
    /// Whether ZZZPSTools can install `newer_release` itself.
    newer_installable: bool = false,
    /// The Change lane: what this window sent (`sent`), and whether a change is being sent.
    changes: *changes_mod.Changes,
};

/// What every task's setup.Context is made from.
pub const Base = struct {
    io: std.Io,
    layout: layout_mod.Layout,
    /// Each task gets a copy whose notes go to its own log.
    net: net_mod.Net,
    runner: builder.Runner,
    system: system_mod.System,
    program: system_mod.Program,
    /// For the log's times and the Activity's.
    clock: log_mod.Clock,
    /// ZZZPSTools' version and Windows', for each task's log heading.
    version: []const u8,
    windows: []const u8,
    /// Unix seconds now, for `setup.Context.now`.
    now: *const fn (std.Io) i64,
    free_space: *const fn (std.Io, []const u8) anyerror!?u64 = zift.freeSpace,
    /// The servers Setup offers, for every task's and check's `setup.Context`.
    offered: []const catalog.Source = &catalog.offered,
    /// Milliseconds on a clock that only moves forward, for speeds and "so far". Tests move their own.
    ms: *const fn (std.Io) i64 = awakeMs,
    /// How each picture the window gets is shrunk. Tests keep them as they came.
    shrink: *const fn (std.mem.Allocator, []const u8, gameinfo.Ext) error{OutOfMemory}!picture.Shrunk = picture.shrink,
};

/// The real clock for `Base.ms`.
pub fn awakeMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

/// A task's state as the page sees it.
const State = @FieldType(taskstate.Snapshot, "state");

/// The latest task, as the page sees it. The worker owns it, so it outlives the task's arena.
const Current = struct {
    id: u32,
    task: Task,
    state: State = .running,
    /// The first launch's step the task has reached.
    step: ?events_mod.Step = null,
    /// Set once the task says it changes the install or the game (for the page's ending).
    changing: bool = false,
    /// A file the task's ending can open; both strings are owned by the worker's gpa.
    offered: ?events_mod.Offer = null,
    /// The arguments the task was started with, for Try again; owned by the worker's gpa.
    args_json: []const u8 = "",
    /// The error the task ended with, for its ending's words.
    err: ?anyerror = null,
    /// Oldest first, at most `Worker.max_lines`; each text is owned by the worker's gpa.
    lines: std.ArrayList(taskstate.Line) = .empty,
    /// How many lines the task has said in all, which the cap on `lines` doesn't change.
    lines_added: usize = 0,
    /// `lines_added` when the task last got an answer (0 at its start): the lines since are the
    /// ones the question's box shows.
    answered_at: usize = 0,
    /// The first `before_head` lines said since the last answer, kept past the cap on `lines`
    /// so a long list's first lines (Zift's count) still reach the question's box.
    head: std.ArrayList(taskstate.Line) = .empty,
    /// Its label is owned by the worker's gpa.
    progress: ?taskstate.Progress = null,
    /// When progress last reached the page, in milliseconds.
    progress_posted_ms: ?i64 = null,
    /// The bytes done over the last seconds; starts over when the label changes.
    speed: taskstate.Speed = .{},
    /// When the task last said a line, ended its progress or got an answer; starts as the task does.
    quiet_since_ms: i64 = 0,
    /// The question waiting for the page.
    question: ?Waiting = null,
    /// The page's answer, or Stop's cancel, until the task's thread takes it.
    reply: ?taskstate.Answer = null,
    stop_asked: bool = false,
    outcome: ?taskstate.Outcome = null,
    /// A run task's latest state, as `run` last said it; null until it first does.
    run: ?RunState = null,
    /// The distinct steps a run task reported while starting, in order (`run_step_count` of them).
    run_steps: [4]RunState.Step = undefined,
    run_step_count: usize = 0,
    /// A run task's keys from the page, oldest first, until its `readKey` takes them.
    keys: [Worker.max_keys]u8 = undefined,
    key_count: usize = 0,
    /// The UID box's text, until the run task's next look takes it; owned by the worker's gpa.
    kick: ?[]u8 = null,
};

const Waiting = struct {
    id: u32,
    question: taskstate.Question,
    /// What a hint said about this question; owned by the task's arena.
    notes: events_mod.Notes = .{},
    /// The task's arena (thread-safe), for a typed answer or the toggles' new states.
    allocator: std.mem.Allocator,
};

pub const Worker = struct {
    gpa: std.mem.Allocator,
    base: Base,
    outbox: *Outbox,
    activity: *Activity,
    /// Called by the task's thread as it ends, after the snapshot says `ended` (App closes the
    /// window from it). It must not wait for the worker: no `join`, `start` or `deinit` in it.
    on_end: ?OnEnd = null,
    /// Called by the task's thread as a question is asked, just before the page is sent it, with
    /// the worker's lock held (App queues `flash` from it). It must not call the worker.
    on_ask: ?OnEnd = null,
    /// Guards every field below.
    mutex: std.Io.Mutex = .init,
    /// Signalled when the waiting question gets the page's answer or Stop's cancel.
    answered: std.Io.Condition = .init,
    /// Update checks about to save state.zon, which `start` waits out (see `holdTasks`).
    holds: u32 = 0,
    /// Signalled when `holds` falls to zero.
    released: std.Io.Condition = .init,
    /// The latest task's thread, until it's joined.
    thread: ?std.Thread = null,
    /// The latest task, running or ended; null before the first.
    current: ?Current = null,
    last_task_id: u32 = 0,
    last_question_id: u32 = 0,

    pub const OnEnd = struct { context: *anyopaque, call: *const fn (*anyopaque) void };

    /// A task's lines kept for the page; older ones go.
    pub const max_lines = 500;

    /// A run task's keys waiting for its `readKey`; one pressed past these is dropped.
    pub const max_keys = 8;

    /// Why a key or a kick can't go to the run task now. It's refused, never kept for later.
    pub const RunRefusal = error{
        /// No run task plays here: none started, it ended, or it's past its play loop (stopping,
        /// or stopped and waiting for the game to close).
        NotRunningHere,
        /// It isn't in its play loop yet (phase `starting`, or no state yet).
        StillStarting,
    };

    pub fn init(gpa: std.mem.Allocator, base: Base, outbox: *Outbox, activity: *Activity) Worker {
        return .{ .gpa = gpa, .base = base, .outbox = outbox, .activity = activity };
    }

    /// Starts `task` on a thread of its own with its own arena; `args_json` is copied (empty
    /// means null). error.Busy while one runs. It may wait briefly while an update check saves
    /// state.zon (`holdTasks`). Call it from one thread only (the window's).
    pub fn start(self: *Worker, task: Task, args_json: []const u8) !void {
        const io = self.base.io;
        const finished = taken: {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.busyLocked()) return error.Busy;
            const previous = self.thread;
            self.thread = null;
            break :taken previous;
        };
        // The last task has ended, so its thread has finished or is about to.
        if (finished) |old| old.join();

        const run = try Run.create(self, task, args_json);
        errdefer run.destroy();
        // Kept for Try again; owned by `current` once it's set.
        const args_copy = try self.gpa.dupe(u8, args_json);
        var args_kept = false;
        errdefer if (!args_kept) self.gpa.free(args_copy);
        zift.clearStop();
        // `self` is stable once a task starts, and `deinit` lets go again.
        self.outbox.watchTask(.{ .context = self, .json = taskJson });
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            // A check saving state.zon goes first. No hold can start from here to the slot's
            // taking: `holdTasks` needs this mutex, and it's kept from the wait's end on.
            while (self.holds > 0) self.released.waitUncancelable(io, &self.mutex);
            self.dropCurrent();
            self.last_task_id +%= 1;
            self.current = .{ .id = self.last_task_id, .task = task, .args_json = args_copy, .quiet_since_ms = self.base.ms(io) };
            args_kept = true;
            self.postTask();
        }
        const spawned = std.Thread.spawn(.{}, Run.main, .{run}) catch |err| {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.dropCurrent();
            self.postTask();
            return err;
        };
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.thread = spawned;
    }

    /// For an update check about to save state.zon (which takes no run.lock): true, and `start`
    /// waits until `letTasksGo`. False while a task runs; the check then keeps its list unsaved.
    /// Holds count, so two checks never clash.
    pub fn holdTasks(self: *Worker) bool {
        self.mutex.lockUncancelable(self.base.io);
        defer self.mutex.unlock(self.base.io);
        if (self.busyLocked()) return false;
        self.holds += 1;
        return true;
    }

    /// Ends a `holdTasks` that gave true.
    pub fn letTasksGo(self: *Worker) void {
        self.mutex.lockUncancelable(self.base.io);
        defer self.mutex.unlock(self.base.io);
        // Only after a `holdTasks` that gave true.
        std.debug.assert(self.holds > 0);
        if (self.holds == 0) return;
        self.holds -= 1;
        if (self.holds == 0) self.released.broadcast(self.base.io);
    }

    /// For a save of state.zon from the window's side (an update check's version list, Play's
    /// checkboxes): a hold (`holdTasks`), then `state.turn`, the one lock such saves share (`run` and
    /// the Change lane take it too), so two never overlap and no task starts meanwhile. False while
    /// a task runs (it may be saving state.zon itself).
    /// The lock is waited for with no other lock held; hold it only across a load, a change and a save.
    pub fn holdForSave(self: *Worker) bool {
        if (!self.holdTasks()) return false;
        state_mod.turn.lockUncancelable(self.base.io);
        return true;
    }

    /// Ends a `holdForSave` that gave true, on the same thread.
    pub fn letGoAfterSave(self: *Worker) void {
        state_mod.turn.unlock(self.base.io);
        self.letTasksGo();
    }

    /// `holdForSave` and `letGoAfterSave` as a status.Gate.
    pub fn gate(self: *Worker) status.Gate {
        return .{ .context = self, .enter = &gateEnter, .leave = &gateLeave };
    }

    fn gateEnter(context: *anyopaque) bool {
        const self: *Worker = @ptrCast(@alignCast(context));
        return self.holdForSave();
    }

    fn gateLeave(context: *anyopaque) void {
        const self: *Worker = @ptrCast(@alignCast(context));
        self.letGoAfterSave();
    }

    /// The page's answer to the waiting question: {"question":<id>,"kind":"answer"|"cancel","value":...}.
    /// error.NoQuestion when none waits; error.NotThisQuestion when "question" isn't the waiting
    /// question's id, so a late or doubled click can't answer the next question; error.DoesNotFit
    /// when the value doesn't fit. A refused answer leaves the question waiting.
    pub fn answer(self: *Worker, args: std.json.Value) !void {
        const io = self.base.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const cur = if (self.current) |*c| c else return error.NoQuestion;
        const waiting = cur.question orelse return error.NoQuestion;
        const named = questionNamed(args) orelse return error.NotThisQuestion;
        if (named != waiting.id) return error.NotThisQuestion;
        cur.reply = try taskstate.parseAnswer(waiting.allocator, waiting.question, args);
        cur.question = null;
        cur.answered_at = cur.lines_added;
        self.clearHead(cur);
        cur.quiet_since_ms = self.base.ms(io);
        cur.state = if (cur.stop_asked) .stopping else .running;
        self.postTask();
        self.answered.broadcast(io);
    }

    /// The hint of the file or folder question `question_id`, for Browse. error.NotThisQuestion
    /// when that question isn't the one waiting now, or isn't a file or folder question. Its
    /// `types` stay valid only while the question waits.
    pub fn pathHint(self: *Worker, question_id: i64) !zift.PathHint {
        const io = self.base.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const cur = if (self.current) |*c| c else return error.NotThisQuestion;
        const waiting = cur.question orelse return error.NotThisQuestion;
        if (question_id != waiting.id) return error.NotThisQuestion;
        return switch (waiting.question) {
            .text => |text| text.path orelse error.NotThisQuestion,
            else => error.NotThisQuestion,
        };
    }

    /// Starts the latest ended task's row again with the same arguments. error.Busy while one
    /// runs; error.NothingToRepeat before any task. Call it from the window's thread, as `start`.
    pub fn again(self: *Worker) !void {
        const io = self.base.io;
        // `start` frees the old record, so the row and the arguments are copied first.
        var args_copy: []u8 = undefined;
        var task: Task = undefined;
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.busyLocked()) return error.Busy;
            const cur = self.current orelse return error.NothingToRepeat;
            // Only an ending that shows Try again can be repeated (not a done task or a Settings row).
            const end = taskstate.ending(cur.task.ends, cur.outcome orelse .done, cur.err, cur.changing, null);
            if (end.again == null) return error.NothingToRepeat;
            task = cur.task;
            args_copy = try self.gpa.dupe(u8, cur.args_json);
        }
        defer self.gpa.free(args_copy);
        return self.start(task, args_copy);
    }

    /// Stop: Zift's stop flag, and a waiting question gets "cancel". Nothing once the task has ended.
    /// A run task gets Zift's flag only while it starts (`stopTask`).
    pub fn stop(self: *Worker) void {
        self.stopTask(null);
    }

    /// Stop for the task numbered `id`; a Stop naming another task than the one running (it
    /// ended, and the next started) does nothing. Null: whichever runs.
    /// A run task's Stop is its Stop flag (`Events.stopAsked`), which `run` stops on without a
    /// question; Zift's flag is raised for it only while it starts (or before its first state),
    /// since in its play loop Zift's flag is Ctrl+C, which asks "Stop the servers anyway?".
    pub fn stopTask(self: *Worker, id: ?i64) void {
        const io = self.base.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const cur = if (self.current) |*c| c else return;
        if (id) |named| {
            if (named != cur.id) return;
        }
        if (cur.state == .ended) return;
        cur.stop_asked = true;
        const starting = if (cur.run) |state| state.phase == .starting else true;
        if (!cur.task.run_task or starting) zift.requestStop();
        if (cur.question != null) {
            cur.question = null;
            cur.reply = .cancel;
            self.answered.broadcast(io);
        }
        cur.state = .stopping;
        self.postTask();
    }

    /// A key for the run task's play loop (`a`, `v`, `q`), which its `readKey` takes in turn.
    /// Only while it plays (phase running or confirm_stop). NotRunningHere: no run task, it ended,
    /// or it's stopping or stopped; StillStarting: it isn't in its play loop yet (phase starting).
    /// With `max_keys` already waiting, the key is dropped.
    pub fn key(self: *Worker, k: u8) RunRefusal!void {
        self.mutex.lockUncancelable(self.base.io);
        defer self.mutex.unlock(self.base.io);
        const cur = try self.playingLocked();
        if (cur.key_count == max_keys) return;
        cur.keys[cur.key_count] = k;
        cur.key_count += 1;
    }

    /// The UID box's text for the run task's next look, copied; it replaces text not yet looked
    /// at. The same refusals as `key`.
    pub fn kick(self: *Worker, text: []const u8) (RunRefusal || error{OutOfMemory})!void {
        self.mutex.lockUncancelable(self.base.io);
        defer self.mutex.unlock(self.base.io);
        const cur = try self.playingLocked();
        const copy = try self.gpa.dupe(u8, text);
        if (cur.kick) |old| self.gpa.free(old);
        cur.kick = copy;
    }

    /// The latest task's `run` state, as its snapshot has it: while it runs, and once it has
    /// ended until the next task starts (so its `saved` can be read). Null when the latest task
    /// isn't a run task, or `run` hasn't said its state yet.
    pub fn runState(self: *Worker) ?RunState {
        self.mutex.lockUncancelable(self.base.io);
        defer self.mutex.unlock(self.base.io);
        const cur = self.current orelse return null;
        if (!cur.task.run_task) return null;
        return cur.run;
    }

    pub fn busy(self: *Worker) bool {
        self.mutex.lockUncancelable(self.base.io);
        defer self.mutex.unlock(self.base.io);
        return self.busyLocked();
    }

    /// The running task's label, for refusals and the close box; null when none runs.
    pub fn label(self: *Worker) ?[]const u8 {
        self.mutex.lockUncancelable(self.base.io);
        defer self.mutex.unlock(self.base.io);
        if (!self.busyLocked()) return null;
        return self.current.?.task.label;
    }

    /// The running task's row (its label, its close box's words, whether it's `run`), for closing
    /// the window; null when none runs.
    pub fn runningTask(self: *Worker) ?Task {
        self.mutex.lockUncancelable(self.base.io);
        defer self.mutex.unlock(self.base.io);
        if (!self.busyLocked()) return null;
        return self.current.?.task;
    }

    /// Whether the window's own `setup.first` holds the first launch: it runs, or it ended done, so
    /// the first launch ends on the player's Go to Play. A failed, stopped or cancelled one doesn't.
    pub fn holdsFirstLaunch(self: *Worker) bool {
        self.mutex.lockUncancelable(self.base.io);
        defer self.mutex.unlock(self.base.io);
        const cur = self.current orelse return false;
        if (!std.mem.eql(u8, cur.task.name, "setup.first")) return false;
        return cur.state != .ended or cur.outcome == .done;
    }

    /// The latest task once it has ended: its id, its row's name and how it ended. Null before the
    /// first task and while one runs.
    pub fn lastEnded(self: *Worker) ?struct { id: u32, name: []const u8, outcome: taskstate.Outcome } {
        self.mutex.lockUncancelable(self.base.io);
        defer self.mutex.unlock(self.base.io);
        const cur = self.current orelse return null;
        if (cur.state != .ended) return null;
        return .{ .id = cur.id, .name = cur.task.name, .outcome = cur.outcome orelse .done };
    }

    /// The latest task's snapshot, ended or not, as the `task` event's data; null before the first.
    pub fn snapshot(self: *Worker, allocator: std.mem.Allocator) !?[]const u8 {
        self.mutex.lockUncancelable(self.base.io);
        defer self.mutex.unlock(self.base.io);
        const cur = if (self.current) |*c| c else return null;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        return try taskstate.json(allocator, try snapshotOf(arena.allocator(), cur, self.base.ms(self.base.io), self.base.system));
    }

    /// Once a second: a task that runs with no progress, or with progress in bytes, has words
    /// that move with time (how long so far, the speed), so its snapshot is news again. A run task
    /// isn't: Play's card has none of those words, and its state changes post by themselves.
    pub fn tick(self: *Worker) void {
        self.mutex.lockUncancelable(self.base.io);
        defer self.mutex.unlock(self.base.io);
        const cur = if (self.current) |*c| c else return;
        if (cur.task.run_task) return;
        if (cur.state != .running and cur.state != .stopping) return;
        if (cur.progress) |p| {
            if (p.unit != .bytes) return;
        }
        self.postTask();
    }

    /// Copy's text for the latest task: its title, lines and ending; null before the first task.
    pub fn copyText(self: *Worker, allocator: std.mem.Allocator) !?[]const u8 {
        self.mutex.lockUncancelable(self.base.io);
        defer self.mutex.unlock(self.base.io);
        const cur = if (self.current) |*c| c else return null;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        return try taskstate.copyText(allocator, try snapshotOf(arena.allocator(), cur, self.base.ms(self.base.io), self.base.system));
    }

    /// A copy (in `allocator`) of the path of the file the latest task offered, or null.
    pub fn offeredFile(self: *Worker, allocator: std.mem.Allocator) ?[]const u8 {
        self.mutex.lockUncancelable(self.base.io);
        defer self.mutex.unlock(self.base.io);
        const cur = if (self.current) |*c| c else return null;
        const offer = cur.offered orelse return null;
        return allocator.dupe(u8, offer.path) catch null;
    }

    /// What the menu's footer says about the running task; null when none runs.
    pub fn footer(self: *Worker, allocator: std.mem.Allocator) !?[]const u8 {
        self.mutex.lockUncancelable(self.base.io);
        defer self.mutex.unlock(self.base.io);
        const cur = if (self.current) |*c| c else return null;
        if (cur.state == .ended) return null;
        return try taskstate.footer(allocator, cur.task.label, cur.progress, cur.state == .asking);
    }

    /// Waits for the latest task's thread, if any. Never from `on_end`.
    pub fn join(self: *Worker) void {
        const finished = taken: {
            self.mutex.lockUncancelable(self.base.io);
            defer self.mutex.unlock(self.base.io);
            const previous = self.thread;
            self.thread = null;
            break :taken previous;
        };
        if (finished) |old| old.join();
    }

    /// Stops a running task the way Stop does, waits for it, and frees what's left.
    pub fn deinit(self: *Worker) void {
        self.stop();
        self.join();
        self.outbox.forgetTask();
        self.mutex.lockUncancelable(self.base.io);
        defer self.mutex.unlock(self.base.io);
        self.dropCurrent();
    }

    fn busyLocked(self: *const Worker) bool {
        const cur = self.current orelse return false;
        return cur.state != .ended;
    }

    /// The run task in its play loop (running, or asking its stop question), for a key or a kick.
    /// Once it's stopping it takes neither: they'd never be read. Called with the mutex held.
    fn playingLocked(self: *Worker) RunRefusal!*Current {
        const cur = if (self.current) |*c| c else return error.NotRunningHere;
        if (!cur.task.run_task or cur.state == .ended) return error.NotRunningHere;
        const state = cur.run orelse return error.StillStarting;
        return switch (state.phase) {
            .starting => error.StillStarting,
            .running, .confirm_stop => cur,
            .stopping, .stopped => error.NotRunningHere,
        };
    }

    /// Tells the outbox the snapshot changed; it builds the latest one when the window takes it.
    /// Called with the mutex held.
    fn postTask(self: *Worker) void {
        self.outbox.markTask();
    }

    /// The outbox's task source: the latest snapshot's JSON, "null" before the first task. It
    /// takes the mutex itself, so the outbox calls it with its own lock released.
    fn taskJson(context: *anyopaque, allocator: std.mem.Allocator) anyerror![]const u8 {
        const self: *Worker = @ptrCast(@alignCast(context));
        return (try self.snapshot(allocator)) orelse try allocator.dupe(u8, "null");
    }

    /// Frees the latest task's record. Called with the mutex held.
    fn dropCurrent(self: *Worker) void {
        const cur = if (self.current) |*c| c else return;
        for (cur.lines.items) |line| self.gpa.free(line.text);
        cur.lines.deinit(self.gpa);
        self.clearHead(cur);
        cur.head.deinit(self.gpa);
        if (cur.progress) |p| self.freeProgress(p);
        if (cur.offered) |o| {
            self.gpa.free(o.label);
            self.gpa.free(o.path);
        }
        if (cur.kick) |text| self.gpa.free(text);
        self.gpa.free(cur.args_json);
        self.current = null;
    }

    /// A line the task showed: kept with the task, and sent with the next `activity` batch and `task` snapshot.
    fn addLine(self: *Worker, time: log_mod.Time, level: Level, text: []const u8) void {
        self.mutex.lockUncancelable(self.base.io);
        defer self.mutex.unlock(self.base.io);
        const cur = if (self.current) |*c| c else return;
        if (self.gpa.dupe(u8, text)) |copy| {
            if (cur.lines.append(self.gpa, .{ .level = level, .text = copy })) |_| {
                cur.lines_added += 1;
                if (cur.lines_added - cur.answered_at <= before_head) {
                    if (self.gpa.dupe(u8, text)) |head_copy| {
                        cur.head.append(self.gpa, .{ .level = level, .text = head_copy }) catch self.gpa.free(head_copy);
                    } else |_| {}
                }
                if (cur.lines.items.len > max_lines) {
                    self.gpa.free(cur.lines.items[0].text);
                    _ = cur.lines.orderedRemove(0);
                }
            } else |_| self.gpa.free(copy);
        } else |_| {}
        cur.quiet_since_ms = self.base.ms(self.base.io);
        if (activity_mod.lineJson(self.gpa, time, level, text)) |data| {
            defer self.gpa.free(data);
            self.outbox.line(data);
        } else |_| {}
        self.postTask();
    }

    /// Frees the kept first lines. Called with the mutex held.
    fn clearHead(self: *Worker, cur: *Current) void {
        for (cur.head.items) |line| self.gpa.free(line.text);
        cur.head.clearRetainingCapacity();
    }

    /// Frees the labels `setProgress` copied.
    fn freeProgress(self: *Worker, progress: taskstate.Progress) void {
        self.gpa.free(progress.label);
        if (progress.step) |step| self.gpa.free(step.label);
    }

    /// A new label or step reaches the page at once; the same ones at most ten times a second.
    /// The labels in `numbers` (the progress's and its step's) are copied.
    fn setProgress(self: *Worker, numbers: taskstate.Progress) void {
        const io = self.base.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const cur = if (self.current) |*c| c else return;
        const old = cur.progress;
        const same_label = if (old) |p| std.mem.eql(u8, p.label, numbers.label) else false;
        const same_step = if (numbers.step) |step|
            (if (old) |p| (if (p.step) |before| std.mem.eql(u8, before.label, step.label) else false) else false)
        else
            old == null or old.?.step == null;
        var kept = numbers;
        // Each label is copied unless the one kept already says the same; what's replaced goes.
        const kept_label: []const u8 = if (same_label) old.?.label else self.gpa.dupe(u8, numbers.label) catch return;
        if (numbers.step) |step| {
            kept.step.?.label = if (same_step) old.?.step.?.label else self.gpa.dupe(u8, step.label) catch {
                if (!same_label) self.gpa.free(kept_label);
                return;
            };
        }
        kept.label = kept_label;
        if (old) |p| {
            if (!same_label) self.gpa.free(p.label);
            if (p.step) |before| {
                if (!same_step or numbers.step == null) self.gpa.free(before.label);
            }
        }
        const same = same_label and same_step;
        cur.progress = kept;
        const now_ms = self.base.ms(io);
        // Only bytes have a speed, and a new label starts it over.
        if (!same_label) cur.speed = .{};
        if (numbers.unit == .bytes) cur.speed.add(now_ms, numbers.done) else cur.speed = .{};
        if (taskstate.shouldPost(cur.progress_posted_ms, now_ms, same)) {
            cur.progress_posted_ms = now_ms;
            self.postTask();
        }
    }

    fn endProgress(self: *Worker) void {
        self.mutex.lockUncancelable(self.base.io);
        defer self.mutex.unlock(self.base.io);
        const cur = if (self.current) |*c| c else return;
        const p = cur.progress orelse return;
        self.freeProgress(p);
        cur.progress = null;
        cur.progress_posted_ms = null;
        cur.speed = .{};
        cur.quiet_since_ms = self.base.ms(self.base.io);
        self.postTask();
    }

    /// Shows `question` to the page and waits for the answer. Cancel, or Stop, is error.Aborted;
    /// after Stop a new question is cancelled at once. With `cancel_is_no`, a Cancel (but never a
    /// Stop) on a yes/no answers No instead. `allocator` is the task's arena.
    fn ask(self: *Worker, question: taskstate.Question, notes: events_mod.Notes, cancel_is_no: bool, allocator: std.mem.Allocator) !taskstate.Answer {
        const io = self.base.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const cur = if (self.current) |*c| c else return error.Aborted;
        if (cur.stop_asked) return error.Aborted;
        self.last_question_id +%= 1;
        cur.question = .{ .id = self.last_question_id, .question = question, .notes = notes, .allocator = allocator };
        cur.reply = null;
        cur.state = .asking;
        // Before the page can see the question, so what the hook does is done by then.
        if (self.on_ask) |hook| hook.call(hook.context);
        self.postTask();
        while (cur.reply == null) self.answered.waitUncancelable(io, &self.mutex);
        const reply = cur.reply.?;
        cur.reply = null;
        if (reply == .cancel) {
            if (cancel_is_no and !cur.stop_asked and question == .yes_no) return .{ .yes_no = false };
            return error.Aborted;
        }
        return reply;
    }

    /// The task reached a first-launch step; the page gets it with the next snapshot.
    fn setStep(self: *Worker, step: events_mod.Step) void {
        self.mutex.lockUncancelable(self.base.io);
        defer self.mutex.unlock(self.base.io);
        const cur = if (self.current) |*c| c else return;
        cur.step = step;
        self.postTask();
    }

    /// The task now changes the install or the game.
    fn setChanging(self: *Worker) void {
        self.mutex.lockUncancelable(self.base.io);
        defer self.mutex.unlock(self.base.io);
        const cur = if (self.current) |*c| c else return;
        cur.changing = true;
    }

    /// Keeps a copy of the file the task's ending can open, in place of an earlier one.
    fn setOffered(self: *Worker, offer: events_mod.Offer) void {
        const label_copy = self.gpa.dupe(u8, offer.label) catch return;
        const path = self.gpa.dupe(u8, offer.path) catch {
            self.gpa.free(label_copy);
            return;
        };
        self.mutex.lockUncancelable(self.base.io);
        defer self.mutex.unlock(self.base.io);
        const cur = if (self.current) |*c| c else {
            self.gpa.free(label_copy);
            self.gpa.free(path);
            return;
        };
        if (cur.offered) |old| {
            self.gpa.free(old.label);
            self.gpa.free(old.path);
        }
        cur.offered = .{ .label = label_copy, .path = path };
    }

    fn stopAsked(self: *Worker) bool {
        self.mutex.lockUncancelable(self.base.io);
        defer self.mutex.unlock(self.base.io);
        const cur = self.current orelse return false;
        return cur.stop_asked;
    }

    /// `run` said its state: a copy is kept for the snapshot, which goes to the page. Only a run
    /// task has one.
    fn setRunState(self: *Worker, state: RunState) void {
        {
            self.mutex.lockUncancelable(self.base.io);
            defer self.mutex.unlock(self.base.io);
            const cur = if (self.current) |*c| c else return;
            if (!cur.task.run_task) return;
            cur.run = state;
            if (state.phase == .starting and (cur.run_step_count == 0 or cur.run_steps[cur.run_step_count - 1] != state.step) and cur.run_step_count < cur.run_steps.len) {
                cur.run_steps[cur.run_step_count] = state.step;
                cur.run_step_count += 1;
            }
            // Zift's flag, raised by a Stop while starting, goes down once `run` is past starting:
            // from there it stops on the Stop flag alone, and in its play loop Zift's flag would be
            // Ctrl+C, which asks "Stop the servers anyway?". Under the mutex, as `stopTask` raises it.
            if (cur.stop_asked and state.phase != .starting) zift.clearStop();
        }
        // After the lock: the outbox builds the snapshot (under it) when the window takes it.
        self.outbox.markTask();
    }

    /// The oldest key waiting for the run task, or null.
    fn takeKey(self: *Worker) ?u8 {
        self.mutex.lockUncancelable(self.base.io);
        defer self.mutex.unlock(self.base.io);
        const cur = if (self.current) |*c| c else return null;
        if (cur.key_count == 0) return null;
        const oldest = cur.keys[0];
        std.mem.copyForwards(u8, cur.keys[0 .. cur.key_count - 1], cur.keys[1..cur.key_count]);
        cur.key_count -= 1;
        return oldest;
    }

    /// The UID box's text waiting for the run task, moved into `allocator` (the task's arena), or
    /// null. With no room for it, it waits for the next look.
    fn takeKick(self: *Worker, allocator: std.mem.Allocator) ?[]const u8 {
        self.mutex.lockUncancelable(self.base.io);
        defer self.mutex.unlock(self.base.io);
        const cur = if (self.current) |*c| c else return null;
        const text = cur.kick orelse return null;
        const moved = allocator.dupe(u8, text) catch return null;
        self.gpa.free(text);
        cur.kick = null;
        return moved;
    }

    /// The task's thread is done with the task: the snapshot says how it ended, then `on_end`.
    fn finish(self: *Worker, outcome: taskstate.Outcome, err: ?anyerror) void {
        const call = called: {
            self.mutex.lockUncancelable(self.base.io);
            defer self.mutex.unlock(self.base.io);
            if (self.current) |*cur| {
                cur.state = .ended;
                cur.outcome = outcome;
                cur.err = err;
                cur.question = null;
                cur.reply = null;
            }
            // Under the mutex, so a Stop pressed now finds the task ended and sets nothing.
            zift.clearStop();
            self.postTask();
            break :called self.on_end;
        };
        if (call) |on_end| on_end.call(on_end.context);
    }
};

/// The most lines a question's box shows above it.
const max_before = 200;
/// Past `max_before`, the box keeps the first this many lines since the answer.
const before_head = 20;

/// The lines said since the task's last answer. With more than `max_before`: the first
/// `before_head`, one info line saying how many are left out, then the newest ones, 200 in all.
/// The kept lines are capped, so the count comes from `lines_added`, not from `lines.len`.
/// `arena` holds the joined list.
/// A question with a note under it has none: the box shows the note, not the lines before it
/// (the owner, 2026-11-14). The lines still go to the task's list, the Activity and the log.
fn linesBefore(arena: std.mem.Allocator, cur: *const Current) ![]const taskstate.Line {
    if (cur.question) |q| if (q.notes.question != null) return &.{};
    const since = cur.lines_added - cur.answered_at;
    if (since <= max_before) {
        const count = @min(since, cur.lines.items.len);
        return cur.lines.items[cur.lines.items.len - count ..];
    }
    const tail_count = max_before - before_head - 1;
    const left_out = since - before_head - tail_count;
    var buffer: [32]u8 = undefined;
    const said = try std.fmt.allocPrint(arena, "\u{2026} {s} more lines \u{2026}", .{taskstate.grouped(&buffer, left_out)});
    var joined: std.ArrayList(taskstate.Line) = .empty;
    try joined.appendSlice(arena, cur.head.items);
    try joined.append(arena, .{ .level = .info, .text = said });
    try joined.appendSlice(arena, cur.lines.items[cur.lines.items.len - tail_count ..]);
    return joined.items;
}

/// `now_ms` is the worker's clock, for the words that move with time.
fn snapshotOf(arena: std.mem.Allocator, cur: *const Current, now_ms: i64, system: system_mod.System) !taskstate.Snapshot {
    const quiet_ms = now_ms - cur.quiet_since_ms;
    return .{
        .per_second = if (cur.progress) |p| (if (p.unit == .bytes) cur.speed.perSecond(now_ms) else null) else null,
        .waiting_seconds = if (cur.state == .running and cur.progress == null and quiet_ms >= 1000) @intCast(@divTrunc(quiet_ms, 1000)) else null,
        .id = cur.id,
        .name = cur.task.name,
        .label = cur.task.label,
        .title = cur.task.title,
        .screen = cur.task.screen,
        .state = cur.state,
        .step = cur.step,
        .run = cur.run,
        .run_words = if (cur.run) |state| try taskstate.runWords(arena, state, cur.run_steps[0..cur.run_step_count], if (state.since) |t| system.localTime(t) else null) else null,
        .lines = cur.lines.items,
        .reasons = if (cur.task.run_task and cur.state == .ended) try taskstate.reasonsOf(arena, cur.lines.items) else null,
        .progress = cur.progress,
        .question = if (cur.question) |q| .{ .id = q.id, .question = q.question, .notes = q.notes, .before = try linesBefore(arena, cur) } else null,
        .outcome = cur.outcome,
        .ends = cur.task.ends,
        .err = cur.err,
        .changing = cur.changing,
        .file_label = if (cur.offered) |o| o.label else null,
    };
}

/// The question id an answer names, or null.
fn questionNamed(args: std.json.Value) ?i64 {
    if (args != .object) return null;
    const id = args.object.get("question") orelse return null;
    return if (id == .integer) id.integer else null;
}

/// One task's run, on its own thread: its arena, its section of the log, and its side of
/// `Events` and `Prompter`.
const Run = struct {
    worker: *Worker,
    task: Task,
    arena: std.heap.ArenaAllocator,
    args: std.json.Value = .null,
    /// The ZZZPSTools folder, open while the task runs, for the log.
    root: ?std.Io.Dir = null,
    log: ?log_mod.Log = null,
    /// Zift's text, split into the lines that stay on screen.
    zift_lines: console.ZiftLines = undefined,
    /// What a hint said for the next question; copied into the arena, taken by that question.
    pending_notes: events_mod.Notes = .{},
    /// A hint said Cancel on the next question means No; taken by that question, whatever its kind.
    pending_cancel_is_no: bool = false,
    /// A run task's System: the base's, with the page's keys for `readKey`.
    keyed: RunSystem,

    fn create(worker: *Worker, task: Task, args_json: []const u8) !*Run {
        const self = try worker.gpa.create(Run);
        self.* = .{ .worker = worker, .task = task, .arena = .init(worker.gpa), .keyed = .{ .base = worker.base.system, .worker = worker } };
        errdefer self.destroy();
        const a = self.arena.allocator();
        if (args_json.len != 0) self.args = try std.json.parseFromSliceLeaky(std.json.Value, a, try a.dupe(u8, args_json), .{});
        self.zift_lines = .{ .out = null, .sink = .{ .context = self, .line = ziftLine } };
        return self;
    }

    fn destroy(self: *Run) void {
        const gpa = self.worker.gpa;
        self.arena.deinit();
        gpa.destroy(self);
    }

    /// The task's thread: runs the task, says how it ended, closes the log and frees the arena.
    fn main(self: *Run) void {
        const w = self.worker;
        const base = w.base;
        const io = base.io;
        const a = self.arena.allocator();
        self.openLog();
        const said = self.events();
        var network = base.net;
        network.notes = said;
        // Stop ends this task's stalled download at once, and its retries; background checks,
        // which copy `base.net` themselves, are left alone.
        network.stopped = zift.stopRequested;
        // Every task shares the network's last failure; an earlier task's must never explain
        // this one's error.
        if (network.failure) |kept| kept.* = null;
        // The task's own record of the local git copies: each is updated at most once in it.
        var copies: net_mod.Copies = .{ .root = base.layout.root, .allocator = a, .events = said };
        network.copies = &copies;
        const ctx: setup.Context = .{
            .allocator = a,
            .io = io,
            .layout = base.layout,
            .net = network,
            .runner = base.runner,
            .events = said,
            // The Run stays put until the task has ended, so the keyed System does too.
            .system = if (self.task.run_task) self.keyed.system() else base.system,
            .program = base.program,
            .now = base.now(io),
            .free_space = base.free_space,
            .offered = base.offered,
        };
        // Zift's progress numbers on the task's writer come to the task while it runs. The
        // writer stays put (the Run is on the heap) until it's no longer watched.
        zift.watchProgress(&self.zift_lines.writer, .{ .context = self, .report = ziftNumbers }) catch |full| {
            said.note("Zift's progress numbers can't reach the window ({s}); the task goes on without them.", .{@errorName(full)});
        };
        const err: ?anyerror = if (self.task.run(ctx, self.args)) |_| null else |e| e;
        // Never fails: stopping a watch needs no room (and does nothing if there was none).
        zift.watchProgress(&self.zift_lines.writer, null) catch {};
        // A display that never said it ended must not leave a bar on an ended task.
        w.endProgress();
        self.zift_lines.release();
        const stop_asked = w.stopAsked();
        const outcome = taskstate.outcomeOf(err, stop_asked);
        switch (outcome) {
            .done => {},
            // "Cancelled." for error.Aborted, and nothing for error.Reported, come from `words`.
            .failed, .cancelled => words.explain(said, err.?, network.lastFailure()),
            .stopped => said.say(.warning, "Stopped.", .{}),
        }
        if (self.log) |*opened| opened.finish(taskstate.endLine(a, self.task.name, err, stop_asked) catch "ended");
        if (self.root) |dir| dir.close(io);
        self.destroy();
        w.finish(outcome, err);
    }

    /// The task's own section of ZZZPSTools.log, kept until it takes run.lock, as a command's is.
    fn openLog(self: *Run) void {
        const base = self.worker.base;
        const dir = std.Io.Dir.cwd().openDir(base.io, base.layout.root, .{}) catch return;
        self.root = dir;
        const a = self.arena.allocator();
        self.log = log_mod.Log.open(a, base.io, dir, .fresh_at_lock, base.clock);
        const typed = std.fmt.allocPrint(a, "{s} (window)", .{self.task.title}) catch self.task.title;
        if (self.log) |*opened| opened.heading(self.task.name, typed, base.version, base.windows, base.layout.root);
    }

    fn events(self: *Run) Events {
        return .{
            .context = self,
            .vtable = &vtable,
            .prompter = .{ .context = self, .vtable = &prompter_vtable },
            .zift_out = &self.zift_lines.writer,
        };
    }

    fn from(context: ?*anyopaque) *Run {
        return @ptrCast(@alignCast(context.?));
    }

    /// The window's words for `text`, or `text` as it is.
    fn windowWords(self: *Run, text: []const u8) wording.Found {
        const found = wording.forWindow(self.arena.allocator(), wording.rows, text) catch null;
        return found orelse .{ .text = text, .default = .keep };
    }

    /// A line for the player: in the window's words, to the Activity, the log, the task and the page.
    fn show(self: *Run, level: Level, tag: []const u8, text: []const u8) void {
        const found = self.windowWords(text);
        if (found.hidden) {
            if (self.log) |*opened| opened.line(tag, text);
            return;
        }
        const shown = found.text;
        const time = self.worker.base.clock.now().local;
        self.worker.activity.add(time, level, shown);
        if (self.log) |*opened| opened.line(tag, shown);
        self.worker.addLine(time, level, shown);
    }

    /// A finished Zift line is an info message, written to the log as `[zift]`.
    fn ziftLine(context: *anyopaque, text: []const u8) void {
        const self: *Run = @ptrCast(@alignCast(context));
        self.show(.info, "zift", text);
    }

    const vtable: Events.VTable = .{
        .message = message,
        .progress = progress,
        .progressDone = progressDone,
        .detail = detail,
        .startFreshLog = startFreshLog,
        .hint = onHint,
        .runState = onRunState,
        .stopAsked = onStopAsked,
        .kickAsked = onKickAsked,
    };

    fn onRunState(context: ?*anyopaque, state: RunState) void {
        from(context).worker.setRunState(state);
    }

    /// The task's Stop flag (Play's Stop, or closing the window).
    fn onStopAsked(context: ?*anyopaque) bool {
        return from(context).worker.stopAsked();
    }

    /// The UID box's text, once, in the task's arena.
    fn onKickAsked(context: ?*anyopaque) ?[]const u8 {
        const self = from(context);
        return self.worker.takeKick(self.arena.allocator());
    }

    fn message(context: ?*anyopaque, level: Level, text: []const u8) void {
        const self = from(context);
        // Zift's last line first, so the order stays as it happened.
        self.zift_lines.release();
        self.show(level, @tagName(level), text);
    }

    fn progress(context: ?*anyopaque, label: []const u8, done: u64, total: u64, unit: events_mod.Unit) void {
        from(context).worker.setProgress(.{ .label = label, .done = done, .total = total, .unit = unit });
    }

    /// A Zift display's numbers, on whichever thread does the work (some are Zift's own): only
    /// the worker's locked methods are called, never Zift.
    fn ziftNumbers(context: ?*anyopaque, numbers: zift.ProgressReport) void {
        const worker = from(context).worker;
        if (numbers.ended) worker.endProgress() else worker.setProgress(taskstate.fromZift(numbers));
    }

    fn progressDone(context: ?*anyopaque) void {
        from(context).worker.endProgress();
    }

    fn detail(context: ?*anyopaque, text: []const u8) void {
        const self = from(context);
        self.zift_lines.release();
        if (self.log) |*opened| opened.line("detail", text);
    }

    fn onHint(context: ?*anyopaque, h: events_mod.Hint) void {
        const self = from(context);
        switch (h) {
            .step => |step| self.worker.setStep(step),
            .notes => |n| self.keepNotes(n),
            .changing => self.worker.setChanging(),
            .file => |offer| self.worker.setOffered(offer),
            .cancel_is_no => self.pending_cancel_is_no = true,
        }
    }

    /// A question that isn't a yes/no takes the mark and ignores it.
    fn dropCancelIsNo(self: *Run) bool {
        _ = self.takeCancelIsNo();
        return false;
    }

    /// Whether the last hint marked the question being asked now; the mark is used once.
    fn takeCancelIsNo(self: *Run) bool {
        const marked = self.pending_cancel_is_no;
        self.pending_cancel_is_no = false;
        return marked;
    }

    /// Copies `n` into the arena for the next question. If there's no room the notes are dropped.
    fn keepNotes(self: *Run, n: events_mod.Notes) void {
        const a = self.arena.allocator();
        self.pending_notes = .{};
        const question = if (n.question) |text| (a.dupe(u8, text) catch return) else null;
        const choices = a.alloc(?[]const u8, n.choices.len) catch return;
        for (n.choices, choices) |from_note, *slot| {
            slot.* = if (from_note) |text| (a.dupe(u8, text) catch null) else null;
        }
        self.pending_notes = .{ .question = question, .choices = choices };
    }

    /// The notes the last hint left, for the question being asked now; a choice question gets
    /// exactly one per choice (missing ones null, extra ones dropped). They are used once.
    fn takeNotes(self: *Run, choice_count: usize) events_mod.Notes {
        const kept = self.pending_notes;
        self.pending_notes = .{};
        if (kept.choices.len == 0 or choice_count == 0) return .{ .question = kept.question };
        const a = self.arena.allocator();
        const fitted = a.alloc(?[]const u8, choice_count) catch return .{ .question = kept.question };
        for (fitted, 0..) |*slot, i| slot.* = if (i < kept.choices.len) kept.choices[i] else null;
        return .{ .question = kept.question, .choices = fitted };
    }

    fn startFreshLog(context: ?*anyopaque) void {
        if (from(context).log) |*opened| opened.startFresh();
    }

    const prompter_vtable: zift.Prompter.VTable = .{ .yesNo = yesNo, .choose = choose, .text = textQuestion, .toggles = toggles, .path = pathQuestion };

    /// The log gets each question with the answer picked, as the console's `Asking` writes it.
    fn record(self: *Run, label: []const u8, picked: []const u8) void {
        const opened = if (self.log) |*l| l else return;
        var buffer: [4096]u8 = undefined;
        opened.line("question", console.questionLine(&buffer, label, picked));
    }

    fn yesNo(context: ?*anyopaque, label: []const u8, default: bool) anyerror!bool {
        const self = from(context);
        self.zift_lines.release();
        const shown = self.windowWords(label).text;
        const reply = try self.worker.ask(.{ .yes_no = .{ .label = shown, .default = default or wording.yesInWindow(shown, self.task.name) } }, self.takeNotes(0), self.takeCancelIsNo(), self.arena.allocator());
        const yes = switch (reply) {
            .yes_no => |value| value,
            else => return error.Aborted,
        };
        self.record(shown, if (yes) "yes" else "no");
        return yes;
    }

    fn choose(context: ?*anyopaque, label: []const u8, choices: []const []const u8, default: usize) anyerror!usize {
        const self = from(context);
        self.zift_lines.release();
        const shown = self.windowWords(label).text;
        // Each choice in the window's words; the answer is still the engine's index.
        const shown_choices = try self.arena.allocator().alloc([]const u8, choices.len);
        for (choices, shown_choices) |choice, *slot| slot.* = self.windowWords(choice).text;
        const reply = try self.worker.ask(.{ .choose = .{ .label = shown, .choices = shown_choices, .default = default } }, self.takeNotes(choices.len), self.dropCancelIsNo(), self.arena.allocator());
        const picked = switch (reply) {
            .choose => |index| index,
            else => return error.Aborted,
        };
        self.record(shown, shown_choices[picked]);
        return picked;
    }

    fn textQuestion(context: ?*anyopaque, label: []const u8, default: ?[]const u8) anyerror![]const u8 {
        return from(context).askText(label, default, null);
    }

    /// Asked as a text question, with the hint for the page.
    fn pathQuestion(context: ?*anyopaque, label: []const u8, default: ?[]const u8, hint: zift.PathHint) anyerror![]const u8 {
        return from(context).askText(label, default, hint);
    }

    fn askText(self: *Run, label: []const u8, default: ?[]const u8, hint: ?zift.PathHint) ![]const u8 {
        self.zift_lines.release();
        const found = self.windowWords(label);
        // A default the window's words can't offer (such as Enter to skip) is left out.
        const offered = if (found.default == .empty) null else default;
        const reply = try self.worker.ask(.{ .text = .{ .label = found.text, .default = offered, .path = hint } }, self.takeNotes(0), self.dropCancelIsNo(), self.arena.allocator());
        const typed = switch (reply) {
            .text => |value| value,
            else => return error.Aborted,
        };
        self.record(found.text, typed);
        return typed;
    }

    fn toggles(context: ?*anyopaque, title: []const u8, items: []zift.ToggleItem) anyerror!void {
        const self = from(context);
        self.zift_lines.release();
        const shown = self.windowWords(title).text;
        const reply = try self.worker.ask(.{ .toggles = .{ .title = shown, .items = items } }, self.takeNotes(0), self.dropCancelIsNo(), self.arena.allocator());
        const checked = switch (reply) {
            .toggles => |value| value,
            else => return error.Aborted,
        };
        for (items, checked) |*item, on| item.checked = on;
        var buffer: [4096]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        console.togglesSummary(&w, items);
        self.record(shown, w.buffered());
    }
};

/// A run task's System: every call goes to the base's, except `readKey`, which takes the keys
/// the page sent (`Worker.key`) instead of the console's, which the window has none of.
const RunSystem = struct {
    base: system_mod.System,
    worker: *Worker,

    fn system(self: *RunSystem) system_mod.System {
        return .{ .context = self, .vtable = &vtable };
    }

    const vtable: system_mod.System.VTable = .{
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

    fn baseOf(context: ?*anyopaque) system_mod.System {
        const self: *RunSystem = @ptrCast(@alignCast(context.?));
        return self.base;
    }

    /// The oldest key the page sent; with none, a sleep of `ms` on the base's clock and one
    /// more look. The worker's lock is never held while it sleeps.
    fn readKey(context: ?*anyopaque, ms: u32) ?u8 {
        const self: *RunSystem = @ptrCast(@alignCast(context.?));
        if (self.worker.takeKey()) |k| return k;
        self.base.sleep(ms);
        return self.worker.takeKey();
    }

    fn processes(context: ?*anyopaque, allocator: std.mem.Allocator) anyerror![]win.Process {
        return baseOf(context).processes(allocator);
    }

    fn portUser(context: ?*anyopaque, allocator: std.mem.Allocator, protocol: win.Protocol, port: u16) anyerror!?u32 {
        return baseOf(context).portUser(allocator, protocol, port);
    }

    fn accepts(context: ?*anyopaque, port: u16) bool {
        return baseOf(context).accepts(port);
    }

    fn createEvent(context: ?*anyopaque, allocator: std.mem.Allocator, name: []const u8) anyerror!void {
        return baseOf(context).createEvent(allocator, name);
    }

    fn signalEvent(context: ?*anyopaque, allocator: std.mem.Allocator, name: []const u8) bool {
        return baseOf(context).signalEvent(allocator, name);
    }

    fn startHelper(context: ?*anyopaque, allocator: std.mem.Allocator, argv: []const []const u8, cwd: []const u8, window: win.Window) anyerror!u32 {
        return baseOf(context).startHelper(allocator, argv, cwd, window);
    }

    fn exitCode(context: ?*anyopaque, pid: u32) ?u32 {
        return baseOf(context).exitCode(pid);
    }

    fn terminate(context: ?*anyopaque, pid: u32) void {
        baseOf(context).terminate(pid);
    }

    fn runAsAdmin(context: ?*anyopaque, allocator: std.mem.Allocator, exe: []const u8, cwd: []const u8) anyerror!win.Elevation {
        return baseOf(context).runAsAdmin(allocator, exe, cwd);
    }

    fn openFolder(context: ?*anyopaque, allocator: std.mem.Allocator, folder: []const u8, select: ?[]const u8) void {
        baseOf(context).openFolder(allocator, folder, select);
    }

    fn openUrl(context: ?*anyopaque, allocator: std.mem.Allocator, url: []const u8) void {
        baseOf(context).openUrl(allocator, url);
    }

    fn now(context: ?*anyopaque) i64 {
        return baseOf(context).now();
    }

    fn unixNow(context: ?*anyopaque) i64 {
        return baseOf(context).unixNow();
    }

    fn localTime(context: ?*anyopaque, unix_seconds: i64) log_mod.Time {
        return baseOf(context).localTime(unix_seconds);
    }

    fn sleep(context: ?*anyopaque, ms: u32) void {
        baseOf(context).sleep(ms);
    }

    fn registryStrings(context: ?*anyopaque, allocator: std.mem.Allocator, key: []const u8, value: []const u8) anyerror![]const []const u8 {
        return baseOf(context).registryStrings(allocator, key, value);
    }

    fn drives(context: ?*anyopaque, allocator: std.mem.Allocator) anyerror![]const u8 {
        return baseOf(context).drives(allocator);
    }

    fn onPath(context: ?*anyopaque, allocator: std.mem.Allocator, name: []const u8) bool {
        return baseOf(context).onPath(allocator, name);
    }

    fn pathMatches(context: ?*anyopaque, allocator: std.mem.Allocator, name: []const u8) anyerror![]const []const u8 {
        return baseOf(context).pathMatches(allocator, name);
    }

    fn smartAppControl(context: ?*anyopaque) win.SmartAppControl {
        return baseOf(context).smartAppControl();
    }

    fn fileUsers(context: ?*anyopaque, allocator: std.mem.Allocator, path: []const u8) anyerror![]u32 {
        return baseOf(context).fileUsers(allocator, path);
    }

    fn fileVersion(context: ?*anyopaque, allocator: std.mem.Allocator, path: []const u8) anyerror![]const u8 {
        return baseOf(context).fileVersion(allocator, path);
    }

    fn repeat(context: ?*anyopaque, job: system_mod.Job, ms: u32) anyerror!void {
        return baseOf(context).repeat(job, ms);
    }

    fn stopRepeat(context: ?*anyopaque) void {
        baseOf(context).stopRepeat();
    }
};

/// Test helper: plays the page. It holds the outbox the worker (or App) posts to, takes what's
/// posted on the test's thread, and fails with error.TimedOut rather than wait longer than
/// `limit_ms`, so a bug fails a test instead of hanging the suite. Everything it hands out
/// lives until `deinit`.
pub const PageDouble = struct {
    io: std.Io,
    outbox: Outbox,
    arena: std.heap.ArenaAllocator,
    mutex: std.Io.Mutex = .init,
    woken: std.Io.Condition = .init,
    /// How many times the outbox has woken the page.
    wakes: u64 = 0,
    /// Every message the page has taken, oldest first.
    messages: std.ArrayList([]const u8) = .empty,
    /// How many of `messages` `next` has handed out.
    read: usize = 0,
    /// How long each wait (`next`, `nextEvent`, `replyTo`, `question`, `ended`) may take in all.
    limit_ms: i64 = 5000,
    /// The id of the question `question` last handed out. The outbox builds the snapshot when it's
    /// taken, so a question can reach the page in two snapshots (a take between the ask and the
    /// answer, then another): `question` hands out only a newer one. A new worker's ids start at 1
    /// again, so whoever makes one sets this back to 0.
    last_asked: i64 = 0,
    /// The id of the task whose ended snapshot `ended` last handed out; as `last_asked`.
    last_ended: i64 = 0,

    /// A question as the page got it.
    pub const Asked = struct {
        id: i64,
        /// The question's JSON: {"id":1,"kind":"yes_no","label":...}.
        json: []const u8,
    };

    /// In place, since the outbox's wake points back here.
    pub fn init(self: *PageDouble, gpa: std.mem.Allocator, io: std.Io) void {
        self.* = .{ .io = io, .outbox = undefined, .arena = .init(gpa) };
        self.outbox = .init(gpa, io, .{ .context = self, .call = onWake });
    }

    pub fn deinit(self: *PageDouble) void {
        self.outbox.deinit();
        self.arena.deinit();
    }

    fn onWake(context: *anyopaque) void {
        const self: *PageDouble = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.wakes += 1;
        self.woken.broadcast(self.io);
    }

    fn wakeCount(self: *PageDouble) u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.wakes;
    }

    /// Moves what the outbox holds into `messages`.
    fn collect(self: *PageDouble) !void {
        const a = self.arena.allocator();
        try self.messages.appendSlice(a, try self.outbox.take(a));
    }

    /// When a wait that starts now must give up.
    fn deadline(self: *PageDouble) std.Io.Clock.Timestamp {
        return .fromNow(self.io, .{ .raw = .fromMilliseconds(self.limit_ms), .clock = .awake });
    }

    /// The next message posted, as its JSON text.
    pub fn next(self: *PageDouble) ![]const u8 {
        return self.nextBy(self.deadline());
    }

    /// The next message posted, or error.TimedOut at `by`.
    fn nextBy(self: *PageDouble, by: std.Io.Clock.Timestamp) ![]const u8 {
        while (true) {
            const seen = self.wakeCount();
            try self.collect();
            if (self.read < self.messages.items.len) {
                self.read += 1;
                return self.messages.items[self.read - 1];
            }
            try self.waitPast(seen, by);
        }
    }

    /// Waits until the outbox wakes the page again after `seen` wakes.
    fn waitPast(self: *PageDouble, seen: u64, by: std.Io.Clock.Timestamp) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.wakes == seen) {
            self.woken.waitTimeout(self.io, &self.mutex, .{ .deadline = by }) catch return error.TimedOut;
        }
    }

    /// Parses `json_text` into the page's arena.
    pub fn parsed(self: *PageDouble, json_text: []const u8) !std.json.Value {
        return std.json.parseFromSliceLeaky(std.json.Value, self.arena.allocator(), json_text, .{});
    }

    /// The data of the next `name` event, passing over other messages. Each of these waits
    /// gives up `limit_ms` after it starts, however many other messages arrive meanwhile.
    pub fn nextEvent(self: *PageDouble, name: []const u8) !std.json.Value {
        return self.eventBy(name, self.deadline());
    }

    fn eventBy(self: *PageDouble, name: []const u8, by: std.Io.Clock.Timestamp) !std.json.Value {
        while (true) {
            const message = try self.parsed(try self.nextBy(by));
            if (message != .object) continue;
            const got = message.object.get("event") orelse continue;
            if (got == .string and std.mem.eql(u8, got.string, name)) return message.object.get("data") orelse .null;
        }
    }

    /// The reply to call `id` ({"reply":<id>,"ok":...}) as its JSON text, wherever it is among
    /// the messages. It leaves what `next` hands out as it was, so an event posted before the
    /// reply (a task's first question, say) is still there to be read.
    pub fn replyTo(self: *PageDouble, id: i64) ![]const u8 {
        const by = self.deadline();
        var checked: usize = 0;
        while (true) {
            const seen = self.wakeCount();
            try self.collect();
            while (checked < self.messages.items.len) : (checked += 1) {
                const text = self.messages.items[checked];
                const message = self.parsed(text) catch continue;
                if (message != .object) continue;
                const reply = message.object.get("reply") orelse continue;
                if (reply == .integer and reply.integer == id) return text;
            }
            try self.waitPast(seen, by);
        }
    }

    /// How many messages the page has got so far that contain `text`.
    pub fn count(self: *PageDouble, text: []const u8) usize {
        self.collect() catch {};
        var found: usize = 0;
        for (self.messages.items) |message| {
            if (std.mem.indexOf(u8, message, text) != null) found += 1;
        }
        return found;
    }

    /// The question in the next `task` event that shows one newer than the last handed out.
    pub fn question(self: *PageDouble) !Asked {
        const by = self.deadline();
        while (true) {
            const data = try self.eventBy("task", by);
            if (data != .object) continue;
            const shown = data.object.get("question") orelse continue;
            if (shown != .object) continue;
            const id = shown.object.get("id") orelse return error.QuestionWithoutId;
            if (id != .integer) return error.QuestionWithoutId;
            // The same question in a second snapshot.
            if (id.integer <= self.last_asked) continue;
            self.last_asked = id.integer;
            return .{ .id = id.integer, .json = try std.json.Stringify.valueAlloc(self.arena.allocator(), shown, .{}) };
        }
    }

    /// The snapshot in the next `task` event whose task has ended, a newer task than the last
    /// handed out.
    pub fn ended(self: *PageDouble) !std.json.Value {
        const by = self.deadline();
        while (true) {
            const data = try self.eventBy("task", by);
            if (data != .object) continue;
            const state = data.object.get("state") orelse continue;
            if (state != .string or !std.mem.eql(u8, state.string, "ended")) continue;
            const id = data.object.get("id") orelse return error.TaskWithoutId;
            if (id != .integer) return error.TaskWithoutId;
            // The same ended task in a second snapshot.
            if (id.integer <= self.last_ended) continue;
            self.last_ended = id.integer;
            return data;
        }
    }

    /// Whether any message the page got so far contains `text`.
    pub fn saw(self: *PageDouble, text: []const u8) bool {
        self.collect() catch {};
        for (self.messages.items) |message| {
            if (std.mem.indexOf(u8, message, text) != null) return true;
        }
        return false;
    }

    /// The page's answer to question `id`, with `value_json` as the value.
    pub fn answer(self: *PageDouble, id: i64, value_json: []const u8) !std.json.Value {
        return self.parsed(try std.fmt.allocPrint(self.arena.allocator(), "{{\"question\":{d},\"kind\":\"answer\",\"value\":{s}}}", .{ id, value_json }));
    }

    /// The page cancelling question `id`.
    pub fn cancel(self: *PageDouble, id: i64) !std.json.Value {
        return self.parsed(try std.fmt.allocPrint(self.arena.allocator(), "{{\"question\":{d},\"kind\":\"cancel\"}}", .{id}));
    }
};

const testing = @import("../testing.zig");
const servers = @import("../servers.zig");
const lock = @import("../lock.zig");

fn fixedClock(_: ?*anyopaque) log_mod.Clock.Now {
    return .{
        .local = .{ .year = 2026, .month = 10, .day = 15, .hour = 14, .minute = 2, .second = 11 },
        .utc = .{ .year = 2026, .month = 10, .day = 15, .hour = 18, .minute = 2, .second = 11 },
    };
}

fn fixedNow(_: std.Io) i64 {
    return 1790622917;
}

const heading_start = "=== t \u{b7} 2026-10-15 14:02:11 (18:02:11 UTC) ===\n";

fn testTask(body: *const fn (setup.Context, std.json.Value) anyerror!void) Task {
    return .{ .name = "t", .label = "Test", .title = "Testing", .screen = "settings", .run = body };
}

fn onOff(on: bool) []const u8 {
    return if (on) "on" else "off";
}

/// A worker on a made-up ZZZPSTools folder, with the page played by a `PageDouble`.
const Bench = struct {
    tmp: std.testing.TmpDir,
    /// For what the test reads back.
    scratch: std.heap.ArenaAllocator,
    root: []const u8,
    fake: net_mod.Fake,
    builds: testing.FakeBuilds,
    system: testing.FakeSystem,
    activity: Activity,
    page: PageDouble,
    worker: Worker,

    /// In place, since the worker points into it. `gpa` is the worker's.
    fn init(self: *Bench, gpa: std.mem.Allocator) !void {
        const io = std.testing.io;
        self.tmp = std.testing.tmpDir(.{});
        self.scratch = .init(std.testing.allocator);
        self.root = try std.fs.path.join(self.scratch.allocator(), &.{ ".zig-cache", "tmp", &self.tmp.sub_path });
        self.fake = .{ .allocator = std.testing.allocator };
        self.fake.copies = try testing.copiesAt(self.scratch.allocator(), self.root);
        self.builds = .{};
        self.system = .{};
        self.activity = .init(std.testing.allocator, io);
        self.page.init(std.testing.allocator, io);
        self.worker = .init(gpa, .{
            .io = io,
            .layout = .{ .root = self.root },
            .net = self.fake.net(),
            .runner = self.builds.runner(),
            .system = self.system.system(),
            .program = .{ .pid = 100, .path = "C:\\ZZZPSTools\\ZZZPSTools.exe" },
            .clock = .{ .nowFn = fixedClock },
            .version = "0.1.0",
            .windows = "10.0.26200",
            .now = fixedNow,
        }, &self.page.outbox, &self.activity);
    }

    fn deinit(self: *Bench) void {
        self.worker.deinit();
        self.page.deinit();
        self.activity.deinit();
        self.fake.deinit();
        self.scratch.deinit();
        self.tmp.cleanup();
    }

    fn logText(self: *Bench) ![]const u8 {
        return self.tmp.dir.readFileAlloc(std.testing.io, log_mod.file_name, self.scratch.allocator(), .limited(1 << 20));
    }

    fn activityText(self: *Bench) ![]const u8 {
        return self.activity.copyText(self.scratch.allocator());
    }

    fn print(self: *Bench, comptime format: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(self.scratch.allocator(), format, args);
    }
};

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("\n== expected to find ==\n{s}\n== in ==\n{s}\n==\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

fn outcomeOf(snapshot: std.json.Value) []const u8 {
    const outcome = snapshot.object.get("outcome") orelse return "";
    return if (outcome == .string) outcome.string else "";
}

const letters = [_][]const u8{ "a", "b", "c" };

fn asksDelete(ctx: setup.Context, _: std.json.Value) anyerror!void {
    const yes = try ctx.events.prompter.yesNo("Delete it?", false);
    ctx.events.say(.info, "The task heard {s}.", .{if (yes) "yes" else "no"});
}

fn asksEveryKind(ctx: setup.Context, _: std.json.Value) anyerror!void {
    const p = ctx.events.prompter;
    const picked = try p.choose("Which?", &letters, 0);
    const path = try p.text("Path", null);
    var items = [_]zift.ToggleItem{
        .{ .label = "One", .description = "The first", .checked = true },
        .{ .label = "Two", .description = "The second", .checked = false },
    };
    try p.toggles("Options", &items);
    ctx.events.say(.info, "Picked {s}; path {s}; One {s}, Two {s}.", .{ letters[picked], path, onOff(items[0].checked), onOff(items[1].checked) });
}

fn hintsThenAsks(ctx: setup.Context, _: std.json.Value) anyerror!void {
    ctx.events.hint(.{ .step = .server });
    ctx.events.hint(.{ .notes = .{ .question = "Q note", .choices = &.{ "a note", null } } });
    ctx.events.hint(.changing);
    ctx.events.hint(.{ .file = .{ .label = "Open build log", .path = "D:\\x\\build.log" } });
    _ = try ctx.events.prompter.choose("Which?", &letters, 0);
    _ = try ctx.events.prompter.yesNo("Sure?", true);
}

fn asksForArchive(ctx: setup.Context, _: std.json.Value) anyerror!void {
    const archive = try ctx.events.prompter.path("Full-client archive (type it, or drag it here)", null, setup.archive_hint);
    ctx.events.say(.info, "Got {s}.", .{archive});
}

/// Unpacks a made-up two-file ZIP with Zift, into a folder of its own named after `args`' "n".
fn unpacksAZip(ctx: setup.Context, args: std.json.Value) anyerror!void {
    const a = ctx.allocator;
    const n = args.object.get("n").?.integer;
    const archive = try std.fs.path.join(a, &.{ ctx.layout.root, try std.fmt.allocPrint(a, "client{d}.zip", .{n}) });
    try zift.testing.writeZip(a, ctx.io, archive, &.{
        .{ .path = "one.txt", .data = "one" },
        .{ .path = "two.txt", .data = "two" },
    });
    const folder = try std.fs.path.join(a, &.{ ctx.layout.root, try std.fmt.allocPrint(a, "game{d}", .{n}) });
    try zift.extractArchive(a, ctx.io, .{ .archive_path = archive, .destination = folder, .out = ctx.events.zift_out });
}

/// Lets `unpacksAndHolds` end; a test sets it.
var unpacked_may_end: std.atomic.Value(bool) = .init(false);

/// `unpacksAZip`, then waits (at most 5 s) until the test lets it end, so the page can be shown
/// the task still running after Zift's display has ended, however late it looks.
fn unpacksAndHolds(ctx: setup.Context, args: std.json.Value) anyerror!void {
    try unpacksAZip(ctx, args);
    for (0..1000) |_| {
        if (unpacked_may_end.load(.acquire)) return;
        try ctx.io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.NeverLetEnd;
}

/// `unpacksAZip`, then it fails, so its ending offers Try again.
fn unpacksThenFails(ctx: setup.Context, args: std.json.Value) anyerror!void {
    try unpacksAZip(ctx, args);
    return error.SiteBlocked;
}

/// The progress in the next `task` event that shows Zift's "Unpacking".
fn unpackingShown(page: *PageDouble) !std.json.Value {
    while (true) {
        const data = try page.nextEvent("task");
        if (data != .object) continue;
        const shown = data.object.get("progress") orelse continue;
        if (shown != .object) continue;
        const named = shown.object.get("label") orelse continue;
        if (named == .string and std.mem.eql(u8, named.string, "Unpacking")) return shown;
    }
}

/// A watch that does nothing with Zift's numbers.
fn ignoresNumbers(_: ?*anyopaque, _: zift.ProgressReport) void {}

fn asksForLoggerFile(ctx: setup.Context, _: std.json.Value) anyerror!void {
    const file = try ctx.events.prompter.text("Combat logger file (its thaumiel.dll), or Enter to skip", "C:\\old\\thaumiel.dll");
    ctx.events.say(.info, "Using {s}.", .{file});
}

fn asksVersion(ctx: setup.Context, _: std.json.Value) anyerror!void {
    _ = try ctx.events.prompter.choose("Version", &.{ "CNBetaWin3.4.2 - Live (prod): emulates the current live version of ZZZ", "Battle-stats (adds combat logs)" }, 0);
}

fn picksTwice(ctx: setup.Context, _: std.json.Value) anyerror!void {
    const p = ctx.events.prompter;
    const picked = try p.choose("Which?", &letters, 0);
    const sure = try p.yesNo("Sure?", true);
    ctx.events.say(.info, "Picked {s}, sure: {s}.", .{ letters[picked], if (sure) "yes" else "no" });
}

fn marksThenAsksTwice(ctx: setup.Context, _: std.json.Value) anyerror!void {
    ctx.events.hint(.cancel_is_no);
    const first = try ctx.events.prompter.yesNo("Add them?", true);
    ctx.events.say(.info, "The task heard {s}.", .{if (first) "yes" else "no"});
    _ = try ctx.events.prompter.yesNo("Again?", true);
}

fn marksThenAsksTextThenYesNo(ctx: setup.Context, _: std.json.Value) anyerror!void {
    ctx.events.hint(.cancel_is_no);
    _ = try ctx.events.prompter.text("Which file?", null);
    _ = try ctx.events.prompter.yesNo("Go on?", true);
}

fn asksAndTellsStop(ctx: setup.Context, _: std.json.Value) anyerror!void {
    _ = ctx.events.prompter.yesNo("Delete it?", false) catch |err| {
        ctx.events.say(.info, "Stop flag: {s}.", .{onOff(zift.stopRequested())});
        return err;
    };
    ctx.events.say(.info, "Deleted.", .{});
}

fn tellsStop(ctx: setup.Context, _: std.json.Value) anyerror!void {
    ctx.events.say(.info, "Stop flag: {s}.", .{onOff(zift.stopRequested())});
}

/// Works until Stop is pressed, as a download does; gives up after 5 s.
fn worksUntilStopped(ctx: setup.Context, _: std.json.Value) anyerror!void {
    ctx.events.say(.info, "Working.", .{});
    for (0..500) |_| {
        if (zift.stopRequested()) return error.Interrupted;
        try ctx.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.NeverStopped;
}

fn saysDone(ctx: setup.Context, _: std.json.Value) anyerror!void {
    ctx.events.say(.success, "Done.", .{});
}

fn saysLoggerOff(ctx: setup.Context, _: std.json.Value) anyerror!void {
    ctx.events.say(.info, "The combat logger is off. `ZZZPSTools run --logger` turns it back on.", .{});
    ctx.events.note("GET {s}", .{"https://example.test/a"});
    ctx.events.say(.warning, "Careful.", .{});
}

fn saysKeyLine(ctx: setup.Context, _: std.json.Value) anyerror!void {
    ctx.events.say(.info, "  q  Stop the servers. Changes are saved first.", .{});
    ctx.events.say(.info, "Done after the keys.", .{});
}

fn showsProgress(ctx: setup.Context, _: std.json.Value) anyerror!void {
    ctx.events.progress("Downloading", 50, 100);
    _ = try ctx.events.prompter.yesNo("Go on?", true);
    ctx.events.progressDone();
    ctx.events.count("Applying", 3, 0);
    _ = try ctx.events.prompter.yesNo("Go on again?", true);
}

/// Shows a progress and returns without saying it is over, as a display that never ended would.
fn leavesProgressUp(ctx: setup.Context, _: std.json.Value) anyerror!void {
    ctx.events.progress("Downloading", 50, 100);
}

fn failsBlocked(_: setup.Context, _: std.json.Value) anyerror!void {
    return error.SiteBlocked;
}

fn downloadsMissing(ctx: setup.Context, _: std.json.Value) anyerror!void {
    _ = try ctx.net.text(ctx.allocator, ctx.io, "https://example.test/missing");
}

/// Asks for a page the bench's network never answers, when it stalls.
fn downloadsStalled(ctx: setup.Context, _: std.json.Value) anyerror!void {
    _ = try ctx.net.text(ctx.allocator, ctx.io, "https://example.test/stalled");
}

fn reportsItself(ctx: setup.Context, _: std.json.Value) anyerror!void {
    ctx.events.say(.failure, "The servers are running.", .{});
    return error.Reported;
}

fn writesZift(ctx: setup.Context, _: std.json.Value) anyerror!void {
    // Zift writes its last line without flushing it.
    try ctx.events.zift_out.writeAll("Applying 10%\rApplying 100%\nComplete!\n");
    ctx.events.say(.success, "Updated.", .{});
    try ctx.events.zift_out.writeAll("Verified.\n");
}

fn holdsTheLock(ctx: setup.Context, _: std.json.Value) anyerror!void {
    var root = try std.Io.Dir.cwd().openDir(ctx.io, ctx.layout.root, .{});
    defer root.close(ctx.io);
    try servers.takeLock(setup.lockContext(ctx, .{}), root, .setup);
    defer lock.release(ctx.allocator, ctx.io, root, ctx.program.pid);
    ctx.events.say(.info, "Holding run.lock.", .{});
}

/// Says a line every 10 ms until Stop is pressed; gives up after 5 s.
fn keepsTalking(ctx: setup.Context, _: std.json.Value) anyerror!void {
    for (0..500) |_| {
        if (zift.stopRequested()) return error.Interrupted;
        ctx.events.say(.info, "Still working.", .{});
        try ctx.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.NeverStopped;
}

/// Fails with the error a missing download gives, without downloading anything.
fn failsNotFound(_: setup.Context, _: std.json.Value) anyerror!void {
    return error.NotFound;
}

fn usesAMebibyte(ctx: setup.Context, args: std.json.Value) anyerror!void {
    const block = try ctx.allocator.alloc(u8, 1 << 20);
    @memset(block, 7);
    ctx.events.say(.info, "Used {d} bytes for task {d}.", .{ block.len, args.object.get("n").?.integer });
}

test "the outbox hands the page what was posted, oldest first, and a page waiting for nothing gives up" {
    var page: PageDouble = undefined;
    page.init(std.testing.allocator, std.testing.io);
    defer page.deinit();
    page.outbox.post("{\"reply\":1,\"ok\":true}");
    page.outbox.event("theme", "{\"dark\":true}");
    // Both wait for one take, so the window is woken once.
    try std.testing.expectEqual(@as(u64, 1), page.wakes);
    try std.testing.expectEqualStrings("{\"reply\":1,\"ok\":true}", try page.next());
    try std.testing.expectEqualStrings("{\"event\":\"theme\",\"data\":{\"dark\":true}}", try page.next());
    page.limit_ms = 50;
    try std.testing.expectError(error.TimedOut, page.next());
}

test "the page double hands out a question or an ended task once, however many snapshots show it" {
    var page: PageDouble = undefined;
    page.init(std.testing.allocator, std.testing.io);
    defer page.deinit();
    // A take between the ask and the answer, then another: question 1 comes twice.
    const first = "{\"id\":1,\"state\":\"asking\",\"question\":{\"id\":1,\"kind\":\"yes_no\"}}";
    page.outbox.event("task", first);
    page.outbox.event("task", first);
    page.outbox.event("task", "{\"id\":1,\"state\":\"asking\",\"question\":{\"id\":2,\"kind\":\"yes_no\"}}");
    try std.testing.expectEqual(@as(i64, 1), (try page.question()).id);
    try std.testing.expectEqual(@as(i64, 2), (try page.question()).id);
    // Task 1's ending comes twice too, before task 2's.
    const ended_one = "{\"id\":1,\"state\":\"ended\",\"outcome\":\"done\"}";
    page.outbox.event("task", ended_one);
    page.outbox.event("task", ended_one);
    page.outbox.event("task", "{\"id\":2,\"state\":\"ended\",\"outcome\":\"stopped\"}");
    try std.testing.expectEqual(@as(i64, 1), (try page.ended()).object.get("id").?.integer);
    const second = try page.ended();
    try std.testing.expectEqual(@as(i64, 2), second.object.get("id").?.integer);
    try std.testing.expectEqualStrings("stopped", second.object.get("outcome").?.string);
}

test "a page waiting on a task that keeps talking still gives up in time" {
    defer zift.clearStop();
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const page = &bench.page;

    try bench.worker.start(testTask(&keepsTalking), "{}");
    // Lines keep coming, but the task doesn't end: the wait as a whole is bounded.
    page.limit_ms = 300;
    const before = std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds();
    try std.testing.expectError(error.TimedOut, page.ended());
    const waited = std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds() - before;
    try std.testing.expect(waited < 2000);
    page.limit_ms = 5000;
    bench.worker.stop();
    try std.testing.expectEqualStrings("stopped", outcomeOf(try page.ended()));
    bench.worker.join();
}

test "Stop during a stalled download ends the task at once, without retrying" {
    defer zift.clearStop();
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    bench.fake.stalls = std.testing.io;
    bench.worker.base.net.stall_ms = 3000;

    try bench.worker.start(testTask(&downloadsStalled), "{}");
    try std.testing.io.sleep(.fromMilliseconds(100), .awake);
    const before = std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds();
    bench.worker.stop();
    try std.testing.expectEqualStrings("stopped", outcomeOf(try bench.page.ended()));
    try std.testing.expect(std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds() - before < 2500);
    bench.worker.join();
    try std.testing.expectEqual(@as(usize, 1), bench.fake.requests);
}

/// Says "Line 1." to "Line 3000.", as Zift can print thousands of lines.
fn saysMany(ctx: setup.Context, _: std.json.Value) anyerror!void {
    for (1..3001) |n| ctx.events.say(.info, "Line {d}.", .{n});
}

test "a task's many lines reach the page in one batch, every line kept in order" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const a = bench.scratch.allocator();

    try bench.worker.start(testTask(&saysMany), "{}");
    // The window takes nothing meanwhile: the task ends with everything waiting.
    for (0..500) |_| {
        if (!bench.worker.busy()) break;
        try std.testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    try std.testing.expect(!bench.worker.busy());
    bench.worker.join();

    const taken = try bench.page.outbox.take(a);
    try std.testing.expectEqual(@as(usize, 2), taken.len);
    const batch = try bench.page.parsed(taken[0]);
    try std.testing.expectEqualStrings("activity", batch.object.get("event").?.string);
    const lines = batch.object.get("data").?.array.items;
    try std.testing.expectEqual(@as(usize, 3000), lines.len);
    for (lines, 1..) |line, n| {
        try std.testing.expectEqualStrings(try bench.print("Line {d}.", .{n}), line.object.get("text").?.string);
    }
    const task = try bench.page.parsed(taken[1]);
    try std.testing.expectEqualStrings("task", task.object.get("event").?.string);
    const snapshot = task.object.get("data").?;
    try std.testing.expectEqualStrings("ended", snapshot.object.get("state").?.string);
    const kept = snapshot.object.get("lines").?.array.items;
    try std.testing.expectEqual(@as(usize, 500), kept.len);
    try std.testing.expectEqualStrings("Line 2501.", kept[0].object.get("text").?.string);
    try std.testing.expectEqualStrings("Line 3000.", kept[499].object.get("text").?.string);
    try std.testing.expectEqual(@as(u64, 1), bench.page.wakes);
}

test "the outbox wakes the window once until the window takes what's waiting" {
    var page: PageDouble = undefined;
    page.init(std.testing.allocator, std.testing.io);
    defer page.deinit();
    page.outbox.post("{\"a\":1}");
    page.outbox.post("{\"a\":2}");
    page.outbox.event("theme", "{}");
    page.outbox.line("{\"time\":\"14:02:11\",\"level\":\"info\",\"text\":\"Hi.\"}");
    page.outbox.markTask();
    try std.testing.expectEqual(@as(u64, 1), page.wakes);
    _ = try page.outbox.take(page.arena.allocator());
    page.outbox.post("{\"a\":3}");
    try std.testing.expectEqual(@as(u64, 2), page.wakes);
}

test "activity lines keep their place among the other messages, and runs of them coalesce" {
    var page: PageDouble = undefined;
    page.init(std.testing.allocator, std.testing.io);
    defer page.deinit();
    const one = "{\"time\":\"14:02:11\",\"level\":\"info\",\"text\":\"One.\"}";
    const two = "{\"time\":\"14:02:11\",\"level\":\"info\",\"text\":\"Two.\"}";
    const three = "{\"time\":\"14:02:11\",\"level\":\"info\",\"text\":\"Three.\"}";
    page.outbox.line(one);
    page.outbox.line(two);
    page.outbox.post("{\"reply\":1,\"ok\":true}");
    page.outbox.line(three);
    const taken = try page.outbox.take(page.arena.allocator());
    try std.testing.expectEqual(@as(usize, 3), taken.len);
    try std.testing.expectEqualStrings("{\"event\":\"activity\",\"data\":[" ++ one ++ "," ++ two ++ "]}", taken[0]);
    try std.testing.expectEqualStrings("{\"reply\":1,\"ok\":true}", taken[1]);
    try std.testing.expectEqualStrings("{\"event\":\"activity\",\"data\":[" ++ three ++ "]}", taken[2]);
}

test "a task's question waits for the page, and the answer comes back" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const worker = &bench.worker;
    const page = &bench.page;
    const a = bench.scratch.allocator();

    try worker.start(testTask(&asksDelete), "{}");
    const asked = try page.question();
    try std.testing.expectEqualStrings("{\"id\":1,\"kind\":\"yes_no\",\"label\":\"Delete it?\",\"default\":false,\"before\":[]}", asked.json);
    // The task waits: nothing after the question has happened.
    try std.testing.expect(worker.busy());
    try std.testing.expect(!page.saw("The task heard"));
    try std.testing.expectEqualStrings("Test", worker.label().?);
    try std.testing.expectEqualStrings("Test needs an answer", (try worker.footer(a)).?);
    try expectContains((try worker.snapshot(a)).?, "\"state\":\"asking\"");

    try worker.answer(try page.answer(asked.id, "true"));
    const end = try page.ended();
    try std.testing.expectEqualStrings("done", outcomeOf(end));
    worker.join();
    try std.testing.expect(!worker.busy());
    try std.testing.expect(worker.label() == null);
    try std.testing.expect((try worker.footer(a)) == null);
    try std.testing.expectEqualStrings("14:02:11 The task heard yes.\n", try bench.activityText());
    const logged = try bench.logText();
    try std.testing.expect(std.mem.startsWith(u8, logged, heading_start));
    try expectContains(logged, "\nCommand: Testing (window)\n");
    try std.testing.expect(std.mem.endsWith(u8, logged, "14:02:11 [question] Delete it? -> yes\n" ++
        "14:02:11 [info]     The task heard yes.\n" ++
        "=== t ended: done ===\n\n"));
}

/// An `on_ask` hook that notes whether the page could already see the question.
const AskWatch = struct {
    outbox: *Outbox,
    io: std.Io,
    heard: std.Io.Event = .unset,

    fn call(context: *anyopaque) void {
        const self: *AskWatch = @ptrCast(@alignCast(context));
        self.heard.set(self.io);
    }
};

test "the window hears of a question before the page can see it" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    var watch: AskWatch = .{ .outbox = &bench.page.outbox, .io = std.testing.io };
    bench.worker.on_ask = .{ .context = &watch, .call = AskWatch.call };

    try bench.worker.start(testTask(&asksDelete), "{}");
    const asked = try bench.page.question();
    // The page only gets the question once the hook has run (the snapshot is built under the
    // worker's lock, which the hook holds).
    try std.testing.expect(watch.heard.isSet());
    try bench.worker.answer(try bench.page.answer(asked.id, "false"));
    try std.testing.expectEqualStrings("done", outcomeOf(try bench.page.ended()));
    bench.worker.join();
}

test "every kind of question reaches the page and comes back" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const worker = &bench.worker;
    const page = &bench.page;

    try worker.start(testTask(&asksEveryKind), "{}");
    const which = try page.question();
    try std.testing.expectEqualStrings("{\"id\":1,\"kind\":\"choose\",\"label\":\"Which?\",\"choices\":[\"a\",\"b\",\"c\"],\"default\":0,\"before\":[]}", which.json);
    try worker.answer(try page.answer(which.id, "1"));
    const path = try page.question();
    try std.testing.expectEqualStrings("{\"id\":2,\"kind\":\"text\",\"label\":\"Path\",\"default\":null,\"before\":[]}", path.json);
    try worker.answer(try page.answer(path.id, "\"D:\\\\x.dll\""));
    const options = try page.question();
    try std.testing.expectEqualStrings("{\"id\":3,\"kind\":\"toggles\",\"title\":\"Options\",\"items\":[{\"label\":\"One\",\"checked\":true},{\"label\":\"Two\",\"checked\":false}],\"before\":[]}", options.json);
    try worker.answer(try page.answer(options.id, "[false,true]"));

    try std.testing.expectEqualStrings("done", outcomeOf(try page.ended()));
    worker.join();
    try std.testing.expectEqualStrings("14:02:11 Picked b; path D:\\x.dll; One off, Two on.\n", try bench.activityText());
    try expectContains(try bench.logText(), "14:02:11 [question] Which? -> b\n" ++
        "14:02:11 [question] Path -> D:\\x.dll\n" ++
        "14:02:11 [question] Options -> One: off, Two: on\n");
}

test "a question gets the window's words, and a default the window can't offer is left out" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const page = &bench.page;

    try bench.worker.start(testTask(&asksForLoggerFile), "{}");
    const asked = try page.question();
    try std.testing.expectEqualStrings("{\"id\":1,\"kind\":\"text\",\"label\":\"The combat logger file (its thaumiel.dll)\",\"default\":null,\"before\":[]}", asked.json);
    try bench.worker.answer(try page.answer(asked.id, "\"D:\\\\new.dll\""));
    try std.testing.expectEqualStrings("done", outcomeOf(try page.ended()));
    bench.worker.join();
    try std.testing.expect(!page.saw("Enter to skip"));
    try std.testing.expect(!page.saw("old"));
    try expectContains(try bench.logText(), "14:02:11 [question] The combat logger file (its thaumiel.dll) -> D:\\new.dll\n");
}

test "a list question's choices get the window's words" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const page = &bench.page;

    try bench.worker.start(testTask(&asksVersion), "{}");
    const asked = try page.question();
    try std.testing.expectEqualStrings("{\"id\":1,\"kind\":\"choose\",\"label\":\"Version\",\"choices\":[\"CNBetaWin3.4.2 - Live (prod): emulates the currently available live version of ZZZ\",\"Battle-stats\"],\"default\":0,\"before\":[]}", asked.json);
    try bench.worker.answer(try page.answer(asked.id, "1"));
    try std.testing.expectEqualStrings("done", outcomeOf(try page.ended()));
    bench.worker.join();
    // The log records the choice the window showed.
    try expectContains(try bench.logText(), "14:02:11 [question] Version -> Battle-stats\n");
}

fn asksContinueTwice(ctx: setup.Context, _: std.json.Value) anyerror!void {
    _ = try ctx.events.prompter.yesNo("Continue?", false);
    _ = try ctx.events.prompter.yesNo("Continue without them? They stay as they are.", false);
}

/// Runs `asksContinueTwice` as a row named `name`; returns whether the first question's default is true.
fn continueDefault(name: []const u8) !bool {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const page = &bench.page;
    var task = testTask(&asksContinueTwice);
    task.name = name;
    try bench.worker.start(task, "{}");
    const one = try page.question();
    const yes = std.mem.indexOf(u8, one.json, "\"label\":\"Continue?\",\"default\":true") != null;
    try bench.worker.answer(try page.answer(one.id, "false"));
    const two = try page.question();
    // The other yes/no question keeps the engine's default in every row.
    try std.testing.expect(std.mem.indexOf(u8, two.json, "\"default\":false") != null);
    try bench.worker.answer(try page.answer(two.id, "false"));
    try std.testing.expectEqualStrings("done", outcomeOf(try page.ended()));
    bench.worker.join();
    return yes;
}

test "Zift's Continue? has Yes in the window before an update, but not before Clean deletes files" {
    // Zift asks "Continue?" itself (default No, `[y/N]` in a terminal); this pins its exact label.
    try std.testing.expect(try continueDefault("update"));
    try std.testing.expect(try continueDefault("setup.first"));
    try std.testing.expect(!(try continueDefault("clean")));
}

fn hintsFileNote(ctx: setup.Context, _: std.json.Value) anyerror!void {
    ctx.events.hint(.{ .notes = .{ .question = "Needs an update file from CNBetaWin3.3.4 to CNBetaWin3.3.5." } });
    _ = try ctx.events.prompter.path("Update file (.ziff, .zip or .tar.zst)", null, setup.update_file_hint);
}

test "the update-file question carries the note the engine hinted" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const page = &bench.page;
    try bench.worker.start(testTask(&hintsFileNote), "{}");
    const q = try page.question();
    try std.testing.expect(std.mem.indexOf(u8, q.json, "\"note\":\"Needs an update file from CNBetaWin3.3.4 to CNBetaWin3.3.5.\"") != null);
    bench.worker.stop();
    bench.worker.join();
}

fn saysThenHintsFileNote(ctx: setup.Context, _: std.json.Value) anyerror!void {
    ctx.events.say(.info, "Checking which versions are available...", .{});
    try hintsFileNote(ctx, .null);
}

test "a question with its own note shows that note in the box, not the lines before it" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const page = &bench.page;
    try bench.worker.start(testTask(&saysThenHintsFileNote), "{}");
    const q = try page.question();
    try std.testing.expect(std.mem.indexOf(u8, q.json, "\"before\":[]") != null);
    try std.testing.expect(std.mem.indexOf(u8, q.json, "\"note\":\"Needs an update file from CNBetaWin3.3.4 to CNBetaWin3.3.5.\"") != null);
    bench.worker.stop();
    bench.worker.join();
}

test "a hint's step and notes reach the page with the next question only" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const page = &bench.page;

    try bench.worker.start(testTask(&hintsThenAsks), "{}");
    const first = try page.question();
    try std.testing.expect(std.mem.indexOf(u8, first.json, "\"note\":\"Q note\",\"choice_notes\":[\"a note\",null,null]") != null);
    try std.testing.expect(page.count("\"step\":\"server\"") > 0);
    try bench.worker.answer(try page.answer(first.id, "0"));
    const second = try page.question();
    try std.testing.expect(std.mem.indexOf(u8, second.json, "\"note\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, second.json, "\"choice_notes\"") == null);
    try bench.worker.answer(try page.answer(second.id, "true"));
    try std.testing.expectEqualStrings("done", outcomeOf(try page.ended()));
    bench.worker.join();
}

test "a file question reaches the page marked, and comes back as text" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const page = &bench.page;

    try bench.worker.start(testTask(&asksForArchive), "{}");
    const asked = try page.question();
    try std.testing.expectEqualStrings("{\"id\":1,\"kind\":\"text\",\"label\":\"Full-client archive (type it, or drag it here)\",\"default\":null," ++
        "\"path\":\"file\",\"types\":[\".zip\",\".tar.zst\"],\"before\":[]}", asked.json);
    try bench.worker.answer(try page.answer(asked.id, "\"D:\\\\client.zip\""));
    try std.testing.expectEqualStrings("done", outcomeOf(try page.ended()));
    bench.worker.join();
    try std.testing.expectEqualStrings("14:02:11 Got D:\\client.zip.\n", try bench.activityText());
    try expectContains(try bench.logText(), "14:02:11 [question] Full-client archive (type it, or drag it here) -> D:\\client.zip\n");
}

fn saysBetweenQuestions(ctx: setup.Context, _: std.json.Value) anyerror!void {
    ctx.events.say(.info, "One.", .{});
    _ = try ctx.events.prompter.yesNo("First?", true);
    ctx.events.say(.info, "Two.", .{});
    ctx.events.say(.warning, "Three.", .{});
    _ = try ctx.events.prompter.yesNo("Second?", true);
}

fn saysManyThenAsks(ctx: setup.Context, _: std.json.Value) anyerror!void {
    for (1..601) |n| ctx.events.say(.info, "Line {d}.", .{n});
    _ = try ctx.events.prompter.yesNo("Now?", true);
}

test "the box shows the lines since the last answer" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const page = &bench.page;

    try bench.worker.start(testTask(&saysBetweenQuestions), "{}");
    const first = try page.question();
    const first_before = (try page.parsed(first.json)).object.get("before").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), first_before.len);
    try std.testing.expectEqualStrings("One.", first_before[0].object.get("text").?.string);
    try bench.worker.answer(try page.answer(first.id, "true"));
    const second = try page.question();
    const second_before = (try page.parsed(second.json)).object.get("before").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), second_before.len);
    try std.testing.expectEqualStrings("Two.", second_before[0].object.get("text").?.string);
    try std.testing.expectEqualStrings("info", second_before[0].object.get("level").?.string);
    try std.testing.expectEqualStrings("Three.", second_before[1].object.get("text").?.string);
    try std.testing.expectEqualStrings("warning", second_before[1].object.get("level").?.string);
    try bench.worker.answer(try page.answer(second.id, "true"));
    _ = try page.ended();
    bench.worker.join();

    // Past 200 lines since the answer: the first 20, a line for the 401 left out, the newest 179.
    try bench.worker.start(testTask(&saysManyThenAsks), "{}");
    const many = try page.question();
    const many_before = (try page.parsed(many.json)).object.get("before").?.array.items;
    try std.testing.expectEqual(@as(usize, 200), many_before.len);
    try std.testing.expectEqualStrings("Line 1.", many_before[0].object.get("text").?.string);
    try std.testing.expectEqualStrings("Line 20.", many_before[19].object.get("text").?.string);
    try std.testing.expectEqualStrings("\u{2026} 401 more lines \u{2026}", many_before[20].object.get("text").?.string);
    try std.testing.expectEqualStrings("info", many_before[20].object.get("level").?.string);
    try std.testing.expectEqualStrings("Line 422.", many_before[21].object.get("text").?.string);
    try std.testing.expectEqualStrings("Line 600.", many_before[199].object.get("text").?.string);
    try bench.worker.answer(try page.answer(many.id, "true"));
    _ = try page.ended();
    bench.worker.join();
}

test "a file or folder question's hint is told only for the question that waits" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const page = &bench.page;

    try std.testing.expectError(error.NotThisQuestion, bench.worker.pathHint(1));
    try bench.worker.start(testTask(&asksForArchive), "{}");
    const asked = try page.question();
    const hint = try bench.worker.pathHint(asked.id);
    try std.testing.expectEqual(zift.PathKind.file, hint.kind);
    try std.testing.expectEqual(@as(usize, 2), hint.types.len);
    try std.testing.expectEqualStrings(".zip", hint.types[0]);
    try std.testing.expectError(error.NotThisQuestion, bench.worker.pathHint(asked.id + 1));
    try bench.worker.answer(try page.answer(asked.id, "\"D:\\\\client.zip\""));
    _ = try page.ended();
    bench.worker.join();
    try std.testing.expectError(error.NotThisQuestion, bench.worker.pathHint(asked.id));
}

test "an answer that doesn't fit is refused and the question keeps waiting" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const worker = &bench.worker;
    const page = &bench.page;
    const a = bench.scratch.allocator();

    // Nothing is asked yet.
    try std.testing.expectError(error.NoQuestion, worker.answer(try page.answer(1, "1")));
    try worker.start(testTask(&picksTwice), "{}");
    const which = try page.question();
    try std.testing.expectError(error.DoesNotFit, worker.answer(try page.answer(which.id, "3")));
    try std.testing.expectError(error.DoesNotFit, worker.answer(try page.answer(which.id, "\"b\"")));
    try std.testing.expectError(error.DoesNotFit, worker.answer(try page.parsed("{\"question\":1,\"kind\":\"maybe\"}")));
    // An answer must name the question waiting now.
    try std.testing.expectError(error.NotThisQuestion, worker.answer(try page.answer(which.id + 1, "1")));
    try std.testing.expectError(error.NotThisQuestion, worker.answer(try page.parsed("{\"kind\":\"answer\",\"value\":1}")));
    // Still waiting, for the same question.
    const still = (try worker.snapshot(a)).?;
    try expectContains(still, "\"state\":\"asking\"");
    try expectContains(still, "\"question\":{\"id\":1,\"kind\":\"choose\"");
    try std.testing.expect(!page.saw("Picked"));

    try worker.answer(try page.answer(which.id, "1"));
    const sure = try page.question();
    try std.testing.expectEqual(which.id + 1, sure.id);
    // A late second click on the first question doesn't answer the next one.
    try std.testing.expectError(error.NotThisQuestion, worker.answer(try page.answer(which.id, "1")));
    try worker.answer(try page.answer(sure.id, "false"));
    try std.testing.expectEqualStrings("done", outcomeOf(try page.ended()));
    worker.join();
    try std.testing.expectError(error.NoQuestion, worker.answer(try page.answer(sure.id, "true")));
    try std.testing.expectEqualStrings("14:02:11 Picked b, sure: no.\n", try bench.activityText());
}

test "Cancel ends the task as cancelled" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const page = &bench.page;

    try bench.worker.start(testTask(&asksDelete), "{}");
    const asked = try page.question();
    try bench.worker.answer(try page.cancel(asked.id));
    try std.testing.expectEqualStrings("cancelled", outcomeOf(try page.ended()));
    bench.worker.join();
    try std.testing.expectEqualStrings("14:02:11 Warning: Cancelled.\n", try bench.activityText());
    const logged = try bench.logText();
    try expectContains(logged, "14:02:11 [warning]  Cancelled.\n");
    try std.testing.expect(std.mem.endsWith(u8, logged, "=== t ended: cancelled ===\n\n"));
}

test "Cancel answers No to a question marked so, and Stop still stops it" {
    defer zift.clearStop();
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const worker = &bench.worker;
    const page = &bench.page;

    try worker.start(testTask(&marksThenAsksTwice), "{}");
    const first = try page.question();
    try worker.answer(try page.cancel(first.id));
    // The mark was for the first question only: the second is asked, and Cancel there cancels.
    const second = try page.question();
    try std.testing.expect(second.id != first.id);
    try worker.answer(try page.cancel(second.id));
    try std.testing.expectEqualStrings("cancelled", outcomeOf(try page.ended()));
    worker.join();
    try expectContains(try bench.activityText(), "The task heard no.\n");
    try expectContains(try bench.logText(), "[question] Add them? -> no\n");

    try worker.start(testTask(&marksThenAsksTwice), "{}");
    _ = try page.question();
    worker.stop();
    try std.testing.expectEqualStrings("stopped", outcomeOf(try page.ended()));
    worker.join();
    // Stop was not taken as No: the task never said it heard an answer the second time.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, try bench.activityText(), "The task heard"));
}

test "A text question takes the Cancel-is-No mark, so it doesn't leak to a later yes/no" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const worker = &bench.worker;
    const page = &bench.page;

    try worker.start(testTask(&marksThenAsksTextThenYesNo), "{}");
    const file = try page.question();
    try worker.answer(try page.answer(file.id, "\"a.bin\""));
    const go_on = try page.question();
    try worker.answer(try page.cancel(go_on.id));
    try std.testing.expectEqualStrings("cancelled", outcomeOf(try page.ended()));
    worker.join();
}

test "Stop cancels a waiting question, and the next task starts with the stop flag clear" {
    defer zift.clearStop();
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const worker = &bench.worker;
    const page = &bench.page;

    try worker.start(testTask(&asksAndTellsStop), "{}");
    _ = try page.question();
    worker.stop();
    const end = try page.ended();
    try std.testing.expectEqualStrings("stopped", outcomeOf(end));
    try std.testing.expect(page.saw("\"state\":\"stopping\""));
    worker.join();
    try std.testing.expectEqualStrings("14:02:11 Stop flag: on.\n14:02:11 Warning: Stopped.\n", try bench.activityText());
    try std.testing.expect(std.mem.endsWith(u8, try bench.logText(), "14:02:11 [warning]  Stopped.\n=== t ended: stopped ===\n\n"));

    // Stop while a task works, not asking: Zift's flag stops it.
    try worker.start(testTask(&worksUntilStopped), "{}");
    working: while (true) {
        const batch = try page.nextEvent("activity");
        for (batch.array.items) |line| {
            if (std.mem.eql(u8, line.object.get("text").?.string, "Working.")) break :working;
        }
    }
    worker.stop();
    try std.testing.expectEqualStrings("stopped", outcomeOf(try page.ended()));
    worker.join();
    try std.testing.expect(!zift.stopRequested());

    // Even a stop flag left set from elsewhere is cleared before the next task starts.
    zift.requestStop();
    try worker.start(testTask(&tellsStop), "{}");
    try std.testing.expectEqualStrings("done", outcomeOf(try page.ended()));
    worker.join();
    const text = try bench.activityText();
    try std.testing.expect(std.mem.endsWith(u8, text, "14:02:11 Working.\n14:02:11 Warning: Stopped.\n14:02:11 Stop flag: off.\n"));
    // Stop with no task running does nothing.
    worker.stop();
    try std.testing.expect(!zift.stopRequested());
}

fn tasksStarted(worker: *Worker) u32 {
    worker.mutex.lockUncancelable(worker.base.io);
    defer worker.mutex.unlock(worker.base.io);
    return worker.last_task_id;
}

fn startsInThread(worker: *Worker, started: *std.atomic.Value(bool)) void {
    started.store(true, .release);
    worker.start(testTask(&saysDone), "{}") catch {};
}

test "a held check holds a task back only until it lets go, and never holds a running task" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const worker = &bench.worker;
    const page = &bench.page;
    const io = std.testing.io;

    try std.testing.expect(worker.holdTasks());
    var started: std.atomic.Value(bool) = .init(false);
    const starter = try std.Thread.spawn(.{}, startsInThread, .{ worker, &started });
    var waited: usize = 0;
    while (!started.load(.acquire) and waited < 300) : (waited += 1) try io.sleep(.fromMilliseconds(10), .awake);
    try io.sleep(.fromMilliseconds(50), .awake);
    try std.testing.expectEqual(@as(u32, 0), tasksStarted(worker));
    worker.letTasksGo();
    starter.join();
    try std.testing.expectEqualStrings("done", outcomeOf(try page.ended()));
    worker.join();

    // Two holds count: the task waits for both.
    try std.testing.expect(worker.holdTasks());
    try std.testing.expect(worker.holdTasks());
    started.store(false, .release);
    const second = try std.Thread.spawn(.{}, startsInThread, .{ worker, &started });
    while (!started.load(.acquire) and waited < 600) : (waited += 1) try io.sleep(.fromMilliseconds(10), .awake);
    worker.letTasksGo();
    try io.sleep(.fromMilliseconds(50), .awake);
    try std.testing.expectEqual(@as(u32, 1), tasksStarted(worker));
    worker.letTasksGo();
    second.join();
    try std.testing.expectEqual(@as(u32, 2), tasksStarted(worker));
    worker.join();

    // A task waiting on a question is running: no hold.
    try worker.start(testTask(&asksDelete), "{}");
    const asked = try page.question();
    try std.testing.expect(!worker.holdTasks());
    try worker.answer(try page.answer(asked.id, "false"));
    worker.join();
}

/// Saves state.zon "from the window's side" over and over, as an update check's list and Play's
/// checkboxes do, noting whether another such save was inside at the same time.
const Saver = struct {
    worker: *Worker,
    inside: std.atomic.Value(u32) = .init(0),
    overlapped: std.atomic.Value(bool) = .init(false),
    saves: std.atomic.Value(u32) = .init(0),

    fn run(self: *Saver) void {
        for (0..40) |_| {
            if (!self.worker.holdForSave()) continue;
            defer self.worker.letGoAfterSave();
            if (self.inside.fetchAdd(1, .acq_rel) != 0) self.overlapped.store(true, .release);
            // A load, a change and a save take a moment.
            std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
            _ = self.inside.fetchSub(1, .acq_rel);
            _ = self.saves.fetchAdd(1, .monotonic);
        }
    }
};

test "two saves of state.zon from the window's side never overlap, and a task waits for a save" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const worker = &bench.worker;

    var saver: Saver = .{ .worker = worker };
    const one = try std.Thread.spawn(.{}, Saver.run, .{&saver});
    const two = try std.Thread.spawn(.{}, Saver.run, .{&saver});
    one.join();
    two.join();
    try std.testing.expectEqual(@as(u32, 80), saver.saves.load(.acquire));
    try std.testing.expect(!saver.overlapped.load(.acquire));

    // It's a hold too: a task waits until the save has let go; and none is let in while a task runs.
    try std.testing.expect(worker.holdForSave());
    var started: std.atomic.Value(bool) = .init(false);
    const starter = try std.Thread.spawn(.{}, startsInThread, .{ worker, &started });
    var waited: usize = 0;
    while (!started.load(.acquire) and waited < 300) : (waited += 1) try std.testing.io.sleep(.fromMilliseconds(10), .awake);
    try std.testing.io.sleep(.fromMilliseconds(50), .awake);
    try std.testing.expectEqual(@as(u32, 0), tasksStarted(worker));
    worker.letGoAfterSave();
    starter.join();
    _ = try bench.page.ended();
    worker.join();
    try worker.start(testTask(&asksDelete), "{}");
    const asked = try bench.page.question();
    try std.testing.expect(!worker.holdForSave());
    try worker.answer(try bench.page.answer(asked.id, "false"));
    worker.join();
}

test "a second task while one runs is refused" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const worker = &bench.worker;
    const page = &bench.page;

    try worker.start(testTask(&asksDelete), "{}");
    const asked = try page.question();
    try std.testing.expectError(error.Busy, worker.start(testTask(&saysDone), "{}"));
    try std.testing.expectEqualStrings("Test", worker.label().?);
    try worker.answer(try page.answer(asked.id, "false"));
    try std.testing.expectEqualStrings("done", outcomeOf(try page.ended()));
    worker.join();
    try worker.start(testTask(&saysDone), "{}");
    try std.testing.expectEqualStrings("done", outcomeOf(try page.ended()));
    worker.join();
    try std.testing.expectEqualStrings("14:02:11 The task heard no.\n14:02:11 Done.\n", try bench.activityText());
}

test "a task's messages reach the Activity, the log and the page, in the window's words" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const page = &bench.page;
    const window_words = "The combat logger is off. Turn it on again here in Settings.";

    try bench.worker.start(testTask(&saysLoggerOff), "{}");
    const end = try page.ended();
    bench.worker.join();
    try std.testing.expectEqualStrings("14:02:11 " ++ window_words ++ "\n14:02:11 Warning: Careful.\n", try bench.activityText());
    try expectContains(try bench.logText(), "14:02:11 [info]     " ++ window_words ++ "\n" ++
        "14:02:11 [detail]   GET https://example.test/a\n" ++
        "14:02:11 [warning]  Careful.\n");
    // The page: each line in an `activity` batch, as the Activity writes it, and the task's lines.
    try std.testing.expect(page.saw("{\"time\":\"14:02:11\",\"level\":\"info\",\"text\":\"" ++ window_words ++ "\"}"));
    const newest = (try bench.activity.latest(bench.scratch.allocator())).?;
    try std.testing.expect(page.saw(newest));
    try std.testing.expect(page.saw("{\"event\":\"activity\",\"data\":["));
    const lines = end.object.get("lines").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), lines.len);
    try std.testing.expectEqualStrings(window_words, lines[0].object.get("text").?.string);
    try std.testing.expectEqualStrings("warning", lines[1].object.get("level").?.string);
    // Neither the command line's words nor the log-only line reach the page.
    try std.testing.expect(!page.saw("ZZZPSTools run"));
    try std.testing.expect(!page.saw("example.test"));
}

test "a hidden row keeps the line out of the window but in the log" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const page = &bench.page;

    try bench.worker.start(testTask(&saysKeyLine), "{}");
    const end = try page.ended();
    bench.worker.join();
    try std.testing.expectEqualStrings("14:02:11 Done after the keys.\n", try bench.activityText());
    try expectContains(try bench.logText(), "14:02:11 [info]       q  Stop the servers. Changes are saved first.\n");
    const lines = end.object.get("lines").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), lines.len);
    try std.testing.expectEqualStrings("Done after the keys.", lines[0].object.get("text").?.string);
    try std.testing.expect(!page.saw("Stop the servers. Changes"));
}

test "progress reaches the page with the task" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const page = &bench.page;

    try bench.worker.start(testTask(&showsProgress), "{}");
    // The page gets the newest snapshot, so each question shows the progress it was asked under.
    const asked = try page.question();
    try std.testing.expect(page.saw("\"progress\":{\"label\":\"Downloading\",\"done\":50,\"total\":100,\"unit\":\"bytes\",\"percent\":50,\"text\":\"50% \u{b7} 50 bytes of 100 bytes\"}"));
    try bench.worker.answer(try page.answer(asked.id, "true"));
    const again = try page.question();
    try std.testing.expect(page.saw("\"progress\":{\"label\":\"Applying\",\"done\":3,\"total\":0,\"unit\":\"items\",\"text\":\"3\"}"));
    try expectContains((try bench.worker.snapshot(bench.scratch.allocator())).?, "\"progress\":{\"label\":\"Applying\",\"done\":3,\"total\":0,\"unit\":\"items\",\"text\":\"3\"}");
    try bench.worker.answer(try page.answer(again.id, "true"));
    try std.testing.expectEqualStrings("done", outcomeOf(try page.ended()));
    bench.worker.join();
}

test "a task that ends leaves no progress on its last snapshot" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();

    try bench.worker.start(testTask(&leavesProgressUp), "{}");
    try std.testing.expectEqualStrings("done", outcomeOf(try bench.page.ended()));
    bench.worker.join();
    const last = (try bench.worker.snapshot(bench.scratch.allocator())).?;
    try expectContains(last, "\"progress\":null");
    try expectContains(last, "\"state\":\"ended\"");
}

/// The clock a test moves.
var test_ms: std.atomic.Value(i64) = .init(0);

fn movingMs(_: std.Io) i64 {
    return test_ms.load(.monotonic);
}

test "a download's words carry its speed, and a quiet step how long it has taken" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const page = &bench.page;
    const a = bench.scratch.allocator();
    test_ms.store(0, .monotonic);
    bench.worker.base.ms = movingMs;

    try bench.worker.start(testTask(&worksUntilStopped), "{}");
    // The task has said its line (at 0 ms) before the clock moves.
    var heard = false;
    for (0..500) |_| {
        if (std.mem.indexOf(u8, (try bench.worker.snapshot(a)).?, "Working.") != null) {
            heard = true;
            break;
        }
        try std.testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    try std.testing.expect(heard);

    bench.worker.setProgress(.{ .label = "Downloading", .done = 0, .total = 100_000_000, .unit = .bytes });
    // One sample is no speed yet.
    try expectContains((try bench.worker.snapshot(a)).?, "\"text\":\"0% \u{b7} 0 bytes of 100 MB\"");
    test_ms.store(1000, .monotonic);
    bench.worker.setProgress(.{ .label = "Downloading", .done = 50_000_000, .total = 100_000_000, .unit = .bytes });
    try expectContains((try bench.worker.snapshot(a)).?, "\"text\":\"50% \u{b7} 50 MB of 100 MB \u{b7} 50 MB/s\"");
    try expectContains((try bench.worker.snapshot(a)).?, "\"waiting\":null");
    // A new label starts the speed over.
    bench.worker.setProgress(.{ .label = "Verifying", .done = 1_000_000, .total = 100_000_000, .unit = .bytes });
    try expectContains((try bench.worker.snapshot(a)).?, "\"text\":\"1% \u{b7} 1 MB of 100 MB\"");

    // The progress ends and the task says nothing: eight seconds later the page is told.
    bench.worker.endProgress();
    test_ms.store(9000, .monotonic);
    bench.worker.tick();
    try std.testing.expect(page.saw("\"progress\":null,\"waiting\":\"8 s so far\""));
    try expectContains((try bench.worker.snapshot(a)).?, "\"waiting\":\"8 s so far\"");
    // Under a second is not news, and a clock that went backwards says nothing and breaks nothing.
    test_ms.store(1_500, .monotonic);
    try expectContains((try bench.worker.snapshot(a)).?, "\"waiting\":null");
    test_ms.store(0, .monotonic);
    try expectContains((try bench.worker.snapshot(a)).?, "\"waiting\":null");
    bench.worker.stop();
    try std.testing.expectEqualStrings("stopped", outcomeOf(try page.ended()));
    bench.worker.join();
}

/// Plays quietly until Stop, as `run`'s play loop does when nothing happens; gives up after 5 s.
fn playsQuietly(ctx: setup.Context, _: std.json.Value) anyerror!void {
    ctx.events.runState(.{ .phase = .running, .step = .game, .game = true });
    ctx.events.say(.info, "Playing.", .{});
    for (0..500) |_| {
        if (ctx.events.stopAsked()) return;
        try ctx.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.NeverStopped;
}

test "a run task's snapshot isn't sent again every second" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const page = &bench.page;
    test_ms.store(0, .monotonic);
    bench.worker.base.ms = movingMs;

    try bench.worker.start(runTask(&playsQuietly), "{}");
    // Its snapshot with its line has reached the page, and nothing more is owed to it.
    while (true) {
        const data = try page.nextEvent("task");
        if (data.object.get("lines").?.array.items.len != 0) break;
    }
    _ = page.count("");
    const sent = page.count("{\"event\":\"task\"");
    // Quiet for 9 s: nothing on its card moves with time, so the tick sends nothing.
    test_ms.store(9000, .monotonic);
    bench.worker.tick();
    try std.testing.expectEqual(sent, page.count("{\"event\":\"task\""));
    bench.worker.stop();
    try std.testing.expectEqualStrings("done", outcomeOf(try page.ended()));
    bench.worker.join();
}

test "a progress's step reaches the page, is copied, and is freed with the task" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const page = &bench.page;

    try bench.worker.start(testTask(&asksDelete), "{}");
    const asked = try page.question();
    var label = "Checking files".*;
    bench.worker.setProgress(.{
        .label = "Applying",
        .done = 1,
        .total = 10,
        .unit = .bytes,
        .step = .{ .label = &label, .done = 1, .total = 4, .unit = .items },
    });
    @memset(&label, 'x');
    try expectContains((try bench.worker.snapshot(bench.scratch.allocator())).?, "\"step\":{\"label\":\"Checking files\",\"done\":1,\"total\":4,\"unit\":\"items\",\"percent\":25,\"text\":\"25% \u{b7} 1 of 4\"}");
    // A new step under the same label is news at once; a step that goes away leaves no key.
    bench.worker.setProgress(.{
        .label = "Applying",
        .done = 2,
        .total = 10,
        .unit = .bytes,
        .step = .{ .label = "Writing", .done = 0, .total = 0, .unit = .bytes },
    });
    try std.testing.expect(page.saw("\"step\":{\"label\":\"Writing\",\"done\":0,\"total\":0,\"unit\":\"bytes\",\"text\":\"\"}"));
    bench.worker.setProgress(.{ .label = "Applying", .done = 3, .total = 10, .unit = .bytes });
    try std.testing.expect(std.mem.indexOf(u8, (try bench.worker.snapshot(bench.scratch.allocator())).?, "\"step\":{") == null);
    bench.worker.setProgress(.{
        .label = "Applying",
        .done = 4,
        .total = 10,
        .unit = .bytes,
        .step = .{ .label = "Verifying", .done = 0, .total = 0, .unit = .bytes },
    });
    try bench.worker.answer(try page.answer(asked.id, "false"));
    try std.testing.expectEqualStrings("done", outcomeOf(try page.ended()));
    bench.worker.join();
}

test "Zift's numbers reach the page with the task, and go when it's done" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const page = &bench.page;

    // The page only ever gets the newest snapshot, so the task holds until the test has seen
    // it running without progress.
    unpacked_may_end.store(false, .release);
    try bench.worker.start(testTask(&unpacksAndHolds), "{\"n\":1}");
    const shown = try unpackingShown(page);
    try std.testing.expectEqualStrings("bytes", shown.object.get("unit").?.string);
    try std.testing.expectEqual(@as(i64, 6), shown.object.get("total").?.integer);
    try std.testing.expectEqual(@as(i64, 2), shown.object.get("files").?.object.get("total").?.integer);
    // A busy PC's page can be slow to take what's waiting; the task is still running meanwhile.
    try std.testing.io.sleep(.fromMilliseconds(200), .awake);
    // Zift's display ends while the task still runs: the progress goes with it.
    while (true) {
        const data = try page.nextEvent("task");
        if (data != .object or data.object.get("progress").? != .null) continue;
        try std.testing.expectEqualStrings("running", data.object.get("state").?.string);
        break;
    }
    unpacked_may_end.store(true, .release);
    try std.testing.expectEqualStrings("done", outcomeOf(try page.ended()));
    bench.worker.join();
    // Zift's text is still a line.
    try expectContains(try bench.activityText(), "14:02:11 Unpacking...\n");
    try std.testing.expect(page.saw("\"text\":\"Unpacking...\""));
}

test "every task's Zift writer is watched only while it runs" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    var args_buffer: [16]u8 = undefined;

    // Zift watches four writers at most: a writer left watched would fill them by the fifth.
    for (0..5) |n| {
        try bench.worker.start(testTask(&unpacksAZip), try std.fmt.bufPrint(&args_buffer, "{{\"n\":{d}}}", .{n}));
        _ = try unpackingShown(&bench.page);
        try std.testing.expectEqualStrings("done", outcomeOf(try bench.page.ended()));
        bench.worker.join();
    }
    // None is left (even where a task's writer took an earlier one's place): all four are free.
    var spare: [4][8]u8 = undefined;
    var writers: [4]std.Io.Writer = undefined;
    for (&writers, &spare) |*writer, *buffer| writer.* = .fixed(buffer);
    defer for (&writers) |*writer| zift.watchProgress(writer, null) catch {};
    for (&writers) |*writer| try zift.watchProgress(writer, .{ .context = null, .report = ignoresNumbers });
}

test "with no room to watch Zift, a task goes on without its numbers and the log says so" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    var spare: [4][8]u8 = undefined;
    var writers: [4]std.Io.Writer = undefined;
    for (&writers, &spare) |*writer, *buffer| writer.* = .fixed(buffer);
    defer for (&writers) |*writer| zift.watchProgress(writer, null) catch {};
    for (&writers) |*writer| try zift.watchProgress(writer, .{ .context = null, .report = ignoresNumbers });

    try bench.worker.start(testTask(&unpacksAZip), "{\"n\":1}");
    try std.testing.expectEqualStrings("done", outcomeOf(try bench.page.ended()));
    bench.worker.join();
    try std.testing.expect(!bench.page.saw("\"label\":\"Unpacking\""));
    // Zift's text still shows; the note is the log's alone.
    const shown_lines = try bench.activityText();
    try expectContains(shown_lines, "14:02:11 Unpacking...\n");
    try std.testing.expect(std.mem.indexOf(u8, shown_lines, "progress numbers") == null);
    try std.testing.expect(!bench.page.saw("progress numbers"));
    try expectContains(try bench.logText(), "14:02:11 [detail]   Zift's progress numbers can't reach the window (TooManyWatched); the task goes on without them.\n");
}

test "a task that fails says why, in the program's own words" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const worker = &bench.worker;
    const page = &bench.page;

    try worker.start(testTask(&failsBlocked), "{}");
    try std.testing.expectEqualStrings("failed", outcomeOf(try page.ended()));
    worker.join();
    try std.testing.expectEqualStrings(try bench.print("14:02:11 Error: {s}\n", .{words.text(error.SiteBlocked).?}), try bench.activityText());
    var logged = try bench.logText();
    try expectContains(logged, "[detail]   error behind that message: SiteBlocked\n");
    try std.testing.expect(std.mem.endsWith(u8, logged, "=== t ended: stopped with an error (SiteBlocked) ===\n\n"));

    // A download that fails names the site; the task's own log has its tries.
    try worker.start(testTask(&downloadsMissing), "{}");
    try std.testing.expectEqualStrings("failed", outcomeOf(try page.ended()));
    worker.join();
    try expectContains(try bench.activityText(), "Error: example.test doesn't have a file ZZZPSTools needs.");
    logged = try bench.logText();
    try expectContains(logged, "[detail]   GET https://example.test/missing\n");

    // A task that said what went wrong itself gets nothing more.
    try worker.start(testTask(&reportsItself), "{}");
    try std.testing.expectEqualStrings("failed", outcomeOf(try page.ended()));
    worker.join();
    try std.testing.expect(std.mem.endsWith(u8, try bench.activityText(), "needs. The source may have just changed; try again later.\n14:02:11 Error: The servers are running.\n"));
}

test "an earlier task's failed download never explains a later task's error" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const worker = &bench.worker;
    const page = &bench.page;

    try worker.start(testTask(&downloadsMissing), "{}");
    try std.testing.expectEqualStrings("failed", outcomeOf(try page.ended()));
    worker.join();
    try expectContains(try bench.activityText(), "Error: example.test doesn't have a file ZZZPSTools needs.");

    // The same error, with no download in this task: the plain words, with no site named.
    try worker.start(testTask(&failsNotFound), "{}");
    try std.testing.expectEqualStrings("failed", outcomeOf(try page.ended()));
    worker.join();
    try std.testing.expect(std.mem.endsWith(u8, try bench.activityText(), try bench.print("14:02:11 Error: {s}\n", .{words.text(error.NotFound).?})));
}

test "Zift's text reaches the Activity and the log as lines" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();

    try bench.worker.start(testTask(&writesZift), "{}");
    try std.testing.expectEqualStrings("done", outcomeOf(try bench.page.ended()));
    bench.worker.join();
    try std.testing.expectEqualStrings("14:02:11 Applying 100%\n14:02:11 Complete!\n14:02:11 Updated.\n14:02:11 Verified.\n", try bench.activityText());
    try expectContains(try bench.logText(), "14:02:11 [zift]     Applying 100%\n" ++
        "14:02:11 [zift]     Complete!\n" ++
        "14:02:11 [success]  Updated.\n" ++
        "14:02:11 [zift]     Verified.\n" ++
        "=== t ended: done ===\n\n");
}

test "a task that takes run.lock starts the log fresh; the old log is kept" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const io = std.testing.io;
    try bench.tmp.dir.writeFile(io, .{ .sub_path = log_mod.file_name, .data = "previous\n" });

    try bench.worker.start(testTask(&holdsTheLock), "{}");
    try std.testing.expectEqualStrings("done", outcomeOf(try bench.page.ended()));
    bench.worker.join();
    const old = try bench.tmp.dir.readFileAlloc(io, log_mod.old_name, bench.scratch.allocator(), .limited(1024));
    try std.testing.expectEqualStrings("previous\n", old);
    const fresh = try bench.logText();
    try std.testing.expect(std.mem.startsWith(u8, fresh, heading_start));
    try std.testing.expect(std.mem.endsWith(u8, fresh, "\nCommand: Testing (window)\n" ++
        "14:02:11 [info]     Holding run.lock.\n" ++
        "=== t ended: done ===\n\n"));
    // The lock went with the task.
    try std.testing.expectError(error.FileNotFound, bench.tmp.dir.statFile(io, "run.lock", .{}));

    // A task that never takes the lock adds its section to the end.
    try bench.worker.start(testTask(&saysDone), "{}");
    try std.testing.expectEqualStrings("done", outcomeOf(try bench.page.ended()));
    bench.worker.join();
    const after = try bench.logText();
    try std.testing.expect(std.mem.startsWith(u8, after, fresh));
    try std.testing.expect(std.mem.endsWith(u8, after, "14:02:11 [success]  Done.\n=== t ended: done ===\n\n"));
    try std.testing.expectEqualStrings("previous\n", try bench.tmp.dir.readFileAlloc(io, log_mod.old_name, bench.scratch.allocator(), .limited(1024)));
}

fn failsAfterChanging(ctx: setup.Context, _: std.json.Value) anyerror!void {
    ctx.events.hint(.changing);
    return error.SiteBlocked;
}

fn failsWithFile(ctx: setup.Context, _: std.json.Value) anyerror!void {
    ctx.events.hint(.{ .file = .{ .label = "Open build log", .path = "D:\\x\\build.log" } });
    return error.SiteBlocked;
}

/// `task` with a row's words for what hasn't changed.
fn saysUnchanged(task: Task) Task {
    var row = task;
    row.ends = .{ .unchanged = "Nothing was changed." };
    return row;
}

fn endOf(snapshot: std.json.Value) std.json.ObjectMap {
    return snapshot.object.get("end").?.object;
}

test "a failed task's ending says what's unchanged, until the task says it's changing things" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const worker = &bench.worker;
    const page = &bench.page;

    try worker.start(saysUnchanged(testTask(&failsBlocked)), "{}");
    var end = endOf(try page.ended());
    try std.testing.expectEqualStrings("Nothing was changed.", end.get("unchanged").?.string);
    try std.testing.expectEqualStrings("Stopped with an error", end.get("heading").?.string);
    try std.testing.expect(end.get("file").? == .null);
    worker.join();

    try worker.start(saysUnchanged(testTask(&failsAfterChanging)), "{}");
    end = endOf(try page.ended());
    try std.testing.expect(end.get("unchanged").? == .null);
    worker.join();

    // A task that explained itself gets no "unchanged" either.
    try worker.start(saysUnchanged(testTask(&reportsItself)), "{}");
    end = endOf(try page.ended());
    try std.testing.expect(end.get("unchanged").? == .null);
    worker.join();

    // A failure carries the file the task offered.
    try worker.start(saysUnchanged(testTask(&failsWithFile)), "{}");
    end = endOf(try page.ended());
    try std.testing.expectEqualStrings("Open build log", end.get("file").?.string);
    worker.join();
    const path = worker.offeredFile(bench.scratch.allocator()).?;
    try std.testing.expectEqualStrings("D:\\x\\build.log", path);
}

test "Try again runs the same task with the same arguments" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const worker = &bench.worker;
    const page = &bench.page;
    const io = std.testing.io;

    try std.testing.expectError(error.NothingToRepeat, worker.again());
    try worker.start(testTask(&unpacksAZip), "{\"n\":9}");
    try std.testing.expectEqualStrings("done", outcomeOf(try page.ended()));
    worker.join();
    // A task that finished well has no Try again.
    try std.testing.expectError(error.NothingToRepeat, worker.again());

    try worker.start(testTask(&unpacksThenFails), "{\"n\":7}");
    try std.testing.expectEqualStrings("failed", outcomeOf(try page.ended()));
    worker.join();
    _ = try bench.tmp.dir.statFile(io, "game7/one.txt", .{});
    try bench.tmp.dir.deleteTree(io, "game7");
    try bench.tmp.dir.deleteFile(io, "client7.zip");

    try worker.again();
    try std.testing.expectEqualStrings("failed", outcomeOf(try page.ended()));
    worker.join();
    _ = try bench.tmp.dir.statFile(io, "game7/two.txt", .{});

    // While one runs, there is nothing to start.
    try worker.start(testTask(&asksDelete), "{}");
    const asked = try page.question();
    try std.testing.expectError(error.Busy, worker.again());
    try worker.answer(try page.answer(asked.id, "false"));
    try std.testing.expectEqualStrings("done", outcomeOf(try page.ended()));
    worker.join();
}

test "Copy holds the task's title, lines and ending" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const worker = &bench.worker;
    const page = &bench.page;

    try std.testing.expect((try worker.copyText(bench.scratch.allocator())) == null);
    try worker.start(testTask(&reportsItself), "{}");
    try std.testing.expectEqualStrings("failed", outcomeOf(try page.ended()));
    worker.join();
    try std.testing.expectEqualStrings(
        "Testing\nError: The servers are running.\nStopped with an error\n",
        (try worker.copyText(bench.scratch.allocator())).?,
    );
}

fn runTask(body: *const fn (setup.Context, std.json.Value) anyerror!void) Task {
    var task = testTask(body);
    task.run_task = true;
    return task;
}

/// Waits for the Activity line `text` to reach the page.
fn lineShown(page: *PageDouble, text: []const u8) !void {
    while (true) {
        const batch = try page.nextEvent("activity");
        for (batch.array.items) |line| {
            if (std.mem.eql(u8, line.object.get("text").?.string, text)) return;
        }
    }
}

/// Reports `starting servers`, waits on a question, then reports `running` with `since`, as `run` does.
fn reportsItsState(ctx: setup.Context, _: std.json.Value) anyerror!void {
    ctx.events.runState(.{ .phase = .starting, .step = .checking });
    ctx.events.runState(.{ .phase = .starting, .step = .servers });
    _ = try ctx.events.prompter.yesNo("Go on?", true);
    ctx.events.runState(.{ .phase = .running, .step = .game, .game = true, .since = 1790622930 });
}

test "a run task's state is in its snapshot" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const worker = &bench.worker;
    const page = &bench.page;
    const a = bench.scratch.allocator();

    try std.testing.expect(worker.runState() == null);
    try worker.start(runTask(&reportsItsState), "{}");
    const asked = try page.question();
    try expectContains((try worker.snapshot(a)).?, "\"step\":null,\"run\":{\"phase\":\"starting\",\"step\":\"servers\",\"game\":false,\"logger\":false,\"live_on\":null,\"live\":\"no\",\"since\":null,\"saved\":null,\"language\":null,\"replaced\":null,\"words\":{\"state\":\"Starting\",\"note\":null,\"steps\":[{\"text\":\"The game and the patch are ready.\",\"under\":null,\"done\":true},{\"text\":\"The servers are ready.\",\"under\":null,\"done\":false}],\"live\":null,\"logger\":null,\"button\":\"stop\",\"kick_off\":\"The servers are still starting.\",\"live_off\":\"The servers are still starting.\",\"language\":null,\"replaced\":null}},\"lines\":");
    try std.testing.expectEqual(events_mod.RunState{ .phase = .starting, .step = .servers }, worker.runState().?);
    try worker.answer(try page.answer(asked.id, "true"));
    const end = try page.ended();
    const run = end.object.get("run").?;
    try std.testing.expectEqualStrings("running", run.object.get("phase").?.string);
    try std.testing.expectEqualStrings("game", run.object.get("step").?.string);
    try std.testing.expect(run.object.get("game").?.bool);
    try std.testing.expect(!run.object.get("logger").?.bool);
    try std.testing.expect(run.object.get("live_on").? == .null);
    try std.testing.expectEqualStrings("no", run.object.get("live").?.string);
    try std.testing.expectEqual(@as(i64, 1790622930), run.object.get("since").?.integer);
    const card = run.object.get("words").?;
    try std.testing.expect(std.mem.startsWith(u8, card.object.get("state").?.string, "Running since "));
    try std.testing.expectEqual(@as(usize, 0), card.object.get("steps").?.array.items.len);
    try std.testing.expectEqualStrings("stop_servers", card.object.get("button").?.string);
    try std.testing.expect(run.object.get("saved").? == .null);
    worker.join();
    // Ended, the run's last state stays with it until the next task starts.
    try std.testing.expectEqual(events_mod.RunState{ .phase = .running, .step = .game, .game = true, .since = 1790622930 }, worker.runState().?);

    // A plain task has none.
    try worker.start(testTask(&saysDone), "{}");
    try std.testing.expect((try page.ended()).object.get("run") == null);
    worker.join();
    try std.testing.expect(std.mem.indexOf(u8, (try worker.snapshot(a)).?, "\"run\":") == null);
    try std.testing.expect(worker.runState() == null);
}

/// Fails as `run` does when a port is taken: a warning first, then the failure and what to do next.
fn failsWithReasons(ctx: setup.Context, _: std.json.Value) anyerror!void {
    ctx.events.runState(.{ .phase = .starting, .step = .checking });
    ctx.events.say(.info, "Checking.", .{});
    ctx.events.say(.warning, "Careful.", .{});
    ctx.events.say(.failure, "Port 20501 is in use.", .{});
    ctx.events.say(.info, "Close that program, then try again.", .{});
    return error.Reported;
}

test "an ended run task's snapshot says why it ended, and no other snapshot does" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const worker = &bench.worker;
    const page = &bench.page;
    const a = bench.scratch.allocator();

    // From its first failure on.
    try worker.start(runTask(&failsWithReasons), "{}");
    const failed = try page.ended();
    worker.join();
    const reasons = failed.object.get("reasons").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), reasons.len);
    try std.testing.expectEqualStrings("failure", reasons[0].object.get("level").?.string);
    try std.testing.expectEqualStrings("Port 20501 is in use.", reasons[0].object.get("text").?.string);
    try std.testing.expectEqualStrings("Close that program, then try again.", reasons[1].object.get("text").?.string);

    // While it runs, none; ended with no failure or warning, none to say.
    try worker.start(runTask(&reportsItsState), "{}");
    const asked = try page.question();
    try std.testing.expect(std.mem.indexOf(u8, (try worker.snapshot(a)).?, "\"reasons\"") == null);
    try worker.answer(try page.answer(asked.id, "true"));
    try std.testing.expectEqual(@as(usize, 0), (try page.ended()).object.get("reasons").?.array.items.len);
    worker.join();

    // A plain task's ending has none.
    try worker.start(testTask(&reportsItself), "{}");
    try std.testing.expect((try page.ended()).object.get("reasons") == null);
    worker.join();
}

/// Reports `starting`, then once a question is answered `running`, and reads two keys as `run`'s
/// play loop does.
fn readsTwoKeys(ctx: setup.Context, _: std.json.Value) anyerror!void {
    ctx.events.runState(.{ .phase = .starting, .step = .game });
    _ = try ctx.events.prompter.yesNo("Go on?", true);
    ctx.events.runState(.{ .phase = .running, .step = .game, .game = true });
    ctx.events.say(.info, "Listening.", .{});
    var heard: usize = 0;
    // The fake system's sleep takes no time, so an empty read waits a little for real; 5 s at most.
    for (0..1000) |_| {
        if (ctx.system.readKey(250)) |k| {
            ctx.events.say(.info, "Read {c}.", .{k});
            heard += 1;
            if (heard == 2) return;
        } else try ctx.io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.NoKeys;
}

test "keys reach the run task's readKey in order" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const worker = &bench.worker;
    const page = &bench.page;

    try std.testing.expectError(error.NotRunningHere, worker.key('a'));
    try worker.start(runTask(&readsTwoKeys), "{}");
    // Not in its play loop yet: before its first state, and while it's starting. Refused keys
    // are never kept for later.
    try std.testing.expectError(error.StillStarting, worker.key('a'));
    const asked = try page.question();
    try std.testing.expectError(error.StillStarting, worker.key('a'));
    try worker.answer(try page.answer(asked.id, "true"));
    try lineShown(page, "Listening.");
    try worker.key('a');
    try worker.key('q');
    try std.testing.expectEqualStrings("done", outcomeOf(try page.ended()));
    worker.join();
    try std.testing.expect(std.mem.endsWith(u8, try bench.activityText(), "14:02:11 Listening.\n14:02:11 Read a.\n14:02:11 Read q.\n"));
    // Ended: refused.
    try std.testing.expectError(error.NotRunningHere, worker.key('a'));

    // A plain task takes no keys.
    try worker.start(testTask(&asksDelete), "{}");
    const plain = try page.question();
    try std.testing.expectError(error.NotRunningHere, worker.key('a'));
    try worker.answer(try page.answer(plain.id, "false"));
    try std.testing.expectEqualStrings("done", outcomeOf(try page.ended()));
    worker.join();
}

/// Reports `running`, waits on a question while the test presses keys, then reads keys until
/// none comes and says them with the system's clock.
fn readsUntilNone(ctx: setup.Context, _: std.json.Value) anyerror!void {
    ctx.events.runState(.{ .phase = .running, .step = .game, .game = true });
    _ = try ctx.events.prompter.yesNo("Go on?", true);
    var read: [16]u8 = undefined;
    var n: usize = 0;
    while (n < read.len) : (n += 1) read[n] = ctx.system.readKey(250) orelse break;
    ctx.events.say(.info, "Read {s} by {d} ms.", .{ read[0..n], ctx.system.now() });
}

/// Presses `z` the first time the fake system sleeps.
const KeyInSleep = struct {
    worker: *Worker,
    pressed: bool = false,

    fn call(context: *anyopaque) void {
        const self: *KeyInSleep = @ptrCast(@alignCast(context));
        if (self.pressed) return;
        self.pressed = true;
        self.worker.key('z') catch {};
    }
};

test "a run task keeps eight keys at most, and one pressed while it waits is read at once" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const worker = &bench.worker;
    const page = &bench.page;
    var in_sleep: KeyInSleep = .{ .worker = worker };
    bench.system.on_sleep = .{ .context = &in_sleep, .call = KeyInSleep.call };

    try worker.start(runTask(&readsUntilNone), "{}");
    const asked = try page.question();
    // The ninth is dropped, not refused.
    for ("123456789") |k| try worker.key(k);
    try worker.answer(try page.answer(asked.id, "true"));
    try std.testing.expectEqualStrings("done", outcomeOf(try page.ended()));
    worker.join();
    // Eight at once; then a read sleeps 250 ms on the system and tries once more, finding the z
    // pressed meanwhile; the next sleeps and finds none.
    try std.testing.expect(std.mem.endsWith(u8, try bench.activityText(), "14:02:11 Read 12345678z by 500 ms.\n"));
}

/// Reports `starting` until one question is answered, then `running`, and looks for a kick twice
/// once a second question is answered, as `run`'s play loop does.
fn looksForKicks(ctx: setup.Context, _: std.json.Value) anyerror!void {
    ctx.events.runState(.{ .phase = .starting, .step = .servers });
    _ = try ctx.events.prompter.yesNo("Ready?", true);
    ctx.events.runState(.{ .phase = .running, .step = .game, .game = true });
    _ = try ctx.events.prompter.yesNo("Kicked?", true);
    for (0..2) |_| {
        if (ctx.events.kickAsked()) |text| ctx.events.say(.info, "Kick {s}.", .{text}) else ctx.events.say(.info, "No kick.", .{});
    }
}

test "a kick is the box's text once" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const worker = &bench.worker;
    const page = &bench.page;

    try std.testing.expectError(error.NotRunningHere, worker.kick("667"));
    try worker.start(runTask(&looksForKicks), "{}");
    const ready = try page.question();
    try std.testing.expectError(error.StillStarting, worker.kick("667"));
    try worker.answer(try page.answer(ready.id, "true"));
    const kicked = try page.question();
    try worker.kick("666");
    // The box's newer text replaces one not yet looked at, and it's copied.
    var box: [3]u8 = "667".*;
    try worker.kick(&box);
    box = "000".*;
    try worker.answer(try page.answer(kicked.id, "true"));
    try std.testing.expectEqualStrings("done", outcomeOf(try page.ended()));
    worker.join();
    try std.testing.expect(std.mem.endsWith(u8, try bench.activityText(), "14:02:11 Kick 667.\n14:02:11 No kick.\n"));
    try std.testing.expectError(error.NotRunningHere, worker.kick("667"));
}

/// Reports each phase past starting in turn, waiting on a question in each while the test presses
/// keys and kicks, then reads every key and the kick that were kept.
fn passesEveryPhase(ctx: setup.Context, _: std.json.Value) anyerror!void {
    const phases = [_]events_mod.RunState.Phase{ .running, .confirm_stop, .stopping, .stopped };
    for (phases) |phase| {
        ctx.events.runState(.{ .phase = phase, .step = .game, .game = true });
        _ = try ctx.events.prompter.yesNo("Next?", true);
    }
    var read: [8]u8 = undefined;
    var n: usize = 0;
    while (n < read.len) : (n += 1) read[n] = ctx.system.readKey(1) orelse break;
    ctx.events.say(.info, "Read {s}; kick {s}.", .{ read[0..n], ctx.events.kickAsked() orelse "none" });
}

test "a key or a kick reaches the run only while it plays" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const worker = &bench.worker;
    const page = &bench.page;

    try worker.start(runTask(&passesEveryPhase), "{}");
    // Running, and the stop question (the play loop's own): kept.
    var asked = try page.question();
    try worker.key('a');
    try worker.answer(try page.answer(asked.id, "true"));
    asked = try page.question();
    try worker.key('v');
    try worker.kick("667");
    try worker.answer(try page.answer(asked.id, "true"));
    // Stopping, and stopped (waiting for the game to close): refused, never kept for later.
    for (0..2) |_| {
        asked = try page.question();
        try std.testing.expectError(error.NotRunningHere, worker.key('q'));
        try std.testing.expectError(error.NotRunningHere, worker.kick("668"));
        try worker.answer(try page.answer(asked.id, "true"));
    }
    try std.testing.expectEqualStrings("done", outcomeOf(try page.ended()));
    worker.join();
    try std.testing.expect(std.mem.endsWith(u8, try bench.activityText(), "14:02:11 Read av; kick 667.\n"));
}

/// Reports the phase `args` names ("starting" or "running"; none: no state yet), then waits on a
/// question and says what a Stop raised.
fn stopsWhileAsking(ctx: setup.Context, args: std.json.Value) anyerror!void {
    if (args.object.get("phase")) |phase| {
        ctx.events.runState(.{ .phase = std.meta.stringToEnum(events_mod.RunState.Phase, phase.string).?, .step = .game });
    }
    ctx.events.say(.info, "Stop asked before: {s}.", .{onOff(ctx.events.stopAsked())});
    _ = ctx.events.prompter.yesNo("Go on?", true) catch |err| {
        ctx.events.say(.info, "Stop asked: {s}; Zift's flag: {s}.", .{ onOff(ctx.events.stopAsked()), onOff(zift.stopRequested()) });
        return err;
    };
    ctx.events.say(.info, "Went on.", .{});
}

test "a Stop while starting asks nothing" {
    defer zift.clearStop();
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const worker = &bench.worker;
    const page = &bench.page;

    // Zift's flag only while starting (or before the first state): in the play loop it would have
    // `run` ask "Stop the servers anyway?". The waiting question is cancelled either way.
    const cases = [_]struct { args: []const u8, flag: []const u8 }{
        .{ .args = "{\"phase\":\"starting\"}", .flag = "on" },
        .{ .args = "{}", .flag = "on" },
        .{ .args = "{\"phase\":\"running\"}", .flag = "off" },
    };
    for (cases) |case| {
        try worker.start(runTask(&stopsWhileAsking), case.args);
        _ = try page.question();
        worker.stop();
        try std.testing.expectEqualStrings("stopped", outcomeOf(try page.ended()));
        worker.join();
        const said = try bench.print("14:02:11 Stop asked before: off.\n14:02:11 Stop asked: on; Zift's flag: {s}.\n14:02:11 Warning: Stopped.\n", .{case.flag});
        try std.testing.expect(std.mem.endsWith(u8, try bench.activityText(), said));
        try std.testing.expect(!zift.stopRequested());
    }
}

/// Reports `starting`, is stopped at a question, then reports `running` anyway, as `run` does when
/// a Stop comes just before its look sees the game; it says Zift's flag each time.
fn runsOnAfterStop(ctx: setup.Context, _: std.json.Value) anyerror!void {
    ctx.events.runState(.{ .phase = .starting, .step = .game });
    _ = ctx.events.prompter.yesNo("Go on?", true) catch {};
    ctx.events.say(.info, "Zift's flag while starting: {s}.", .{onOff(zift.stopRequested())});
    ctx.events.runState(.{ .phase = .running, .step = .game, .game = true });
    ctx.events.say(.info, "Zift's flag once running: {s}; Stop asked: {s}.", .{ onOff(zift.stopRequested()), onOff(ctx.events.stopAsked()) });
}

test "a Stop while starting leaves Zift's flag down once the run is past starting" {
    defer zift.clearStop();
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    const worker = &bench.worker;
    const page = &bench.page;

    try worker.start(runTask(&runsOnAfterStop), "{}");
    _ = try page.question();
    worker.stop();
    _ = try page.ended();
    worker.join();
    // The play loop then sees only the Stop flag, which stops it without a question.
    try std.testing.expect(std.mem.endsWith(u8, try bench.activityText(), "14:02:11 Zift's flag while starting: on.\n14:02:11 Zift's flag once running: off; Stop asked: on.\n"));
}

/// Counts the bytes allocated and not yet freed, from any thread.
const Counted = struct {
    inner: std.mem.Allocator,
    live: std.atomic.Value(usize) = .init(0),

    fn allocator(self: *Counted) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn from(context: *anyopaque) *Counted {
        return @ptrCast(@alignCast(context));
    }

    fn moved(self: *Counted, old_len: usize, new_len: usize) void {
        if (new_len > old_len) _ = self.live.fetchAdd(new_len - old_len, .monotonic) else _ = self.live.fetchSub(old_len - new_len, .monotonic);
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self = from(context);
        const got = self.inner.rawAlloc(len, alignment, ret_addr) orelse return null;
        _ = self.live.fetchAdd(len, .monotonic);
        return got;
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self = from(context);
        if (!self.inner.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.moved(memory.len, new_len);
        return true;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self = from(context);
        const got = self.inner.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.moved(memory.len, new_len);
        return got;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self = from(context);
        self.inner.rawFree(memory, alignment, ret_addr);
        _ = self.live.fetchSub(memory.len, .monotonic);
    }
};

test "a hundred tasks leave nothing allocated" {
    var counted: Counted = .{ .inner = std.testing.allocator };
    {
        var bench: Bench = undefined;
        try bench.init(counted.allocator());
        defer bench.deinit();
        var args_buffer: [32]u8 = undefined;
        for (0..100) |n| {
            try bench.worker.start(testTask(&usesAMebibyte), try std.fmt.bufPrint(&args_buffer, "{{\"n\":{d}}}", .{n}));
            bench.worker.join();
            try std.testing.expect(!bench.worker.busy());
            // Each task's arena went when it ended: what's left is the last task's one line.
            try std.testing.expect(counted.live.load(.monotonic) < 64 * 1024);
        }
        const last = (try bench.worker.snapshot(bench.scratch.allocator())).?;
        try expectContains(last, "\"outcome\":\"done\"");
        try expectContains(last, "Used 1048576 bytes for task 99.");
    }
    try std.testing.expectEqual(@as(usize, 0), counted.live.load(.monotonic));
}

/// What `seesCopies` found in its task's network, for the test.
var task_copies: struct { set: bool = false, root: []const u8 = "", fresh: bool = false, said: bool = false } = .{};

/// Notes what its network's copies are, then marks a repo as tried in them.
fn seesCopies(ctx: setup.Context, _: std.json.Value) anyerror!void {
    const copies = ctx.net.copies orelse return;
    task_copies = .{ .set = true, .root = copies.root, .fresh = copies.tried.count() == 0, .said = copies.events != null };
    try copies.tried.put(copies.allocator, "b", .{});
}

test "each window task gets its own record of the repo copies, rooted at the ZZZPSTools folder" {
    var bench: Bench = undefined;
    try bench.init(std.testing.allocator);
    defer bench.deinit();
    for (0..2) |_| {
        task_copies = .{};
        try bench.worker.start(testTask(&seesCopies), "{}");
        try std.testing.expectEqualStrings("done", outcomeOf(try bench.page.ended()));
        bench.worker.join();
        try std.testing.expect(task_copies.set);
        try std.testing.expectEqualStrings(bench.root, task_copies.root);
        // The second task's record is a new one: the first task's mark isn't in it.
        try std.testing.expect(task_copies.fresh);
        // A fetch of a whole copy is said, and its progress shown, in the task.
        try std.testing.expect(task_copies.said);
    }
}
