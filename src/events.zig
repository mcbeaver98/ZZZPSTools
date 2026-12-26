//! How the engine talks to whoever runs it: the CLI now, a GUI later.
//! The engine never prints or reads the keyboard itself; it goes through `Events`.

const std = @import("std");
const zift = @import("zift");

pub const Level = enum { info, success, warning, failure };

/// What a progress line counts.
pub const Unit = enum { bytes, items };

/// The first launch's steps across the top (gui-design spec 6).
pub const Step = enum { server, version, game, extras, install };

/// A line under the next question, and one under each of its choices (null: none).
pub const Notes = struct { question: ?[]const u8 = null, choices: []const ?[]const u8 = &.{} };

/// A file the task's ending can open, such as the build log.
pub const Offer = struct { label: []const u8, path: []const u8 };

/// Polish for a front end that can show it (spec 3.5). The terminal ignores every hint.
pub const Hint = union(enum) {
    /// The task has reached this first-launch step; it holds until the next.
    step: Step,
    /// For the next question only.
    notes: Notes,
    /// From here the task changes the install or the game, so its ending can no longer say nothing changed.
    changing,
    file: Offer,
    /// For the next question only: a front end with a Cancel button takes Cancel as No, since No
    /// loses nothing there. The terminal ignores it.
    cancel_is_no,
};

/// What `run` is doing, for a front end that shows it (Play; gui-design spec 2 and 7). Sent whole
/// each time something in it changes. Plain values only: a front end never reads `run`'s
/// sentences to learn its state. The terminal ignores it.
pub const RunState = struct {
    phase: Phase = .starting,
    /// While starting, the step it's on; afterwards the last one.
    step: RunState.Step = .checking,
    /// The game is running, as `run` last saw it.
    game: bool = false,
    /// The game-folder program the run starts the game with, as the table names it (static text, so
    /// the state stays a plain value).
    launcher: []const u8 = "remielle.exe",
    /// A combat logger is kept for this session (Battle-stats only).
    logger: bool = false,
    /// The combat logger can't make its files, because Node.js isn't on this PC.
    node_missing: bool = false,
    /// Null when live audio isn't set up for this game; otherwise whether it's on (`a`).
    live_on: ?bool = null,
    live: Live = .no,
    /// When the servers got ready, in seconds since 1970; null before.
    since: ?i64 = null,
    /// Once stopped: whether every player was saved first. Null when nobody could have played.
    saved: ?bool = null,
    /// The voice language added in the game whose rest is still to come (live-audio-kick spec).
    language: ?Language = null,
    /// The voice language switched to in the game, whose own voices the game put over live's until a
    /// kick. One of the two at a time: the later notice wins.
    replaced: ?Language = null,

    /// A voice language's name. The letters are in here, because states are copied, kept and
    /// compared by value.
    pub const Language = struct {
        letters: [max]u8 = @splat(0),
        len: usize,

        pub const max = 8;

        /// `name` is at most `max` long.
        pub fn of(name: []const u8) Language {
            var language: Language = .{ .len = name.len };
            @memcpy(language.letters[0..name.len], name);
            return language;
        }

        /// Good as long as `self` is.
        pub fn text(self: *const Language) []const u8 {
            return self.letters[0..self.len];
        }
    };

    pub const Phase = enum {
        /// Getting everything ready; `step` says which part.
        starting,
        /// The game is running and the keys work.
        running,
        /// "The game is still running. Stop the servers anyway?" is being asked.
        confirm_stop,
        /// The servers are being stopped.
        stopping,
        /// The servers have stopped. `run` may still wait for the game to close
        /// (`live == .coming_out`).
        stopped,
    };
    pub const Step = enum {
        /// The game, the patch, the logger, live audio, the ports and the item names.
        checking,
        /// Last session's battles (Battle-stats only).
        filing,
        /// Until the servers are ready.
        servers,
        /// The game is launched, until it's seen running (up to 60 s).
        game,
    };
    pub const Live = enum {
        /// Not going in this session.
        no,
        /// Goes in a few seconds after the game's login check.
        planned,
        /// The game is running and it hasn't gone in: `v` works.
        waiting,
        in,
        /// The servers have stopped and `run` waits for the game to close to take it out; `q`
        /// leaves that for the next command.
        coming_out,
    };
};

pub const Events = struct {
    context: ?*anyopaque,
    vtable: *const VTable,
    /// Questions. Also handed to Zift, so its pre-update menu asks the same way.
    prompter: zift.Prompter,
    /// Where Zift draws its own progress and messages.
    zift_out: *std.Io.Writer,

    pub const VTable = struct {
        message: *const fn (context: ?*anyopaque, level: Level, text: []const u8) void,
        /// `total` 0 means the size isn't known. Called repeatedly with the same label.
        progress: *const fn (context: ?*anyopaque, label: []const u8, done: u64, total: u64, unit: Unit) void,
        /// Ends the current progress line.
        progressDone: *const fn (context: ?*anyopaque) void,
        /// A line for the log only: technical details the player isn't shown (spec 4.4).
        detail: *const fn (context: ?*anyopaque, text: []const u8) void,
        /// The command now holds `run.lock`, so the log starts fresh (spec 4.2).
        startFreshLog: *const fn (context: ?*anyopaque) void,
        /// Polish for a front end that can show it. Left null by a front end that ignores hints.
        hint: ?*const fn (context: ?*anyopaque, hint: Hint) void = null,
        /// `run`'s state each time it changes. Left null by a front end that doesn't show it.
        runState: ?*const fn (context: ?*anyopaque, state: RunState) void = null,
        /// Whether the front end has asked `run` to stop at once, with no question (Play's Stop).
        /// Stays true once asked. Left null by a front end that never asks: the terminal stops
        /// with Ctrl+C or `q`.
        stopAsked: ?*const fn (context: ?*anyopaque) bool = null,
        /// The text of a UID the front end asked `run` to kick (Play's UID box), given once; null
        /// when none is waiting. Valid until the next call. Left null by a front end that never asks.
        kickAsked: ?*const fn (context: ?*anyopaque) ?[]const u8 = null,
    };

    /// Passes a hint on when the front end takes hints; otherwise does nothing.
    pub fn hint(self: Events, h: Hint) void {
        if (self.vtable.hint) |call| call(self.context, h);
    }

    /// Passes `run`'s state on when the front end shows it; otherwise does nothing.
    pub fn runState(self: Events, state: RunState) void {
        if (self.vtable.runState) |call| call(self.context, state);
    }

    /// Whether the front end has asked `run` to stop at once. False when it never asks.
    pub fn stopAsked(self: Events) bool {
        if (self.vtable.stopAsked) |call| return call(self.context);
        return false;
    }

    /// The UID text the front end asked `run` to kick, once. Null when none is waiting.
    pub fn kickAsked(self: Events) ?[]const u8 {
        if (self.vtable.kickAsked) |call| return call(self.context);
        return null;
    }

    /// Shows a message. Long text is cut at 4 KiB.
    pub fn say(self: Events, level: Level, comptime format: []const u8, args: anytype) void {
        var buffer: [4096]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        w.print(format, args) catch {};
        self.vtable.message(self.context, level, w.buffered());
    }

    /// Progress through `total` bytes, such as a download.
    pub fn progress(self: Events, label: []const u8, done: u64, total: u64) void {
        self.vtable.progress(self.context, label, done, total, .bytes);
    }

    /// Progress through `total` things, such as commits read.
    pub fn count(self: Events, label: []const u8, done: u64, total: u64) void {
        self.vtable.progress(self.context, label, done, total, .items);
    }

    pub fn progressDone(self: Events) void {
        self.vtable.progressDone(self.context);
    }

    /// Writes a line to the log only. Long text is cut at 4 KiB.
    pub fn note(self: Events, comptime format: []const u8, args: anytype) void {
        var buffer: [4096]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        w.print(format, args) catch {};
        self.vtable.detail(self.context, w.buffered());
    }

    pub fn startFreshLog(self: Events) void {
        self.vtable.startFreshLog(self.context);
    }

    /// These events with every message going to the log only, for a look that may well find
    /// nothing. Questions still reach the player.
    pub fn quiet(self: Events, allocator: std.mem.Allocator) !Events {
        const parent = try allocator.create(Events);
        parent.* = self;
        return .{ .context = parent, .vtable = &quiet_vtable, .prompter = self.prompter, .zift_out = self.zift_out };
    }

    fn parentOf(context: ?*anyopaque) *const Events {
        return @ptrCast(@alignCast(context.?));
    }

    const quiet_vtable: VTable = .{
        .message = struct {
            fn call(context: ?*anyopaque, _: Level, text: []const u8) void {
                const parent = parentOf(context);
                parent.vtable.detail(parent.context, text);
            }
        }.call,
        .progress = struct {
            fn call(_: ?*anyopaque, _: []const u8, _: u64, _: u64, _: Unit) void {}
        }.call,
        .progressDone = struct {
            fn call(_: ?*anyopaque) void {}
        }.call,
        .detail = struct {
            fn call(context: ?*anyopaque, text: []const u8) void {
                const parent = parentOf(context);
                parent.vtable.detail(parent.context, text);
            }
        }.call,
        .startFreshLog = struct {
            fn call(context: ?*anyopaque) void {
                const parent = parentOf(context);
                parent.vtable.startFreshLog(parent.context);
            }
        }.call,
        .hint = struct {
            fn call(context: ?*anyopaque, h: Hint) void {
                parentOf(context).hint(h);
            }
        }.call,
        .runState = struct {
            fn call(context: ?*anyopaque, state: RunState) void {
                parentOf(context).runState(state);
            }
        }.call,
        .stopAsked = struct {
            fn call(context: ?*anyopaque) bool {
                return parentOf(context).stopAsked();
            }
        }.call,
        .kickAsked = struct {
            fn call(context: ?*anyopaque) ?[]const u8 {
                return parentOf(context).kickAsked();
            }
        }.call,
    };
};

/// Test helper: keeps every message and answers questions from a script.
pub const Recorder = struct {
    script: zift.ScriptedPrompter,
    /// Every message as `<level>: <text>\n`.
    log: std.Io.Writer.Allocating,
    /// Every text, yes/no or list question as `<label> [<answer offered>]\n`: the default text,
    /// `yes` or `no`, or the preselected choice. A list question is followed by a line
    /// `  - <choice>\n` for each choice. A file or folder question is a text
    /// question's line, then `  = folder\n` or `  = file` with ` <type>` for each type and `\n`.
    /// The script ignores what's offered.
    questions: std.Io.Writer.Allocating,
    zift_output: std.Io.Writer.Allocating,
    /// Every log-only line as `<text>\n`.
    notes: std.Io.Writer.Allocating,
    /// Every hint, one line each: `step server`, `notes <question or ->` then `  - <choice note or ->`
    /// per choice, `changing`, `file <label>: <path>`.
    hints: std.Io.Writer.Allocating,
    /// How many times the log was told to start fresh.
    fresh_starts: usize = 0,
    /// How many progress updates were shown.
    progress_calls: usize = 0,
    /// Set to press Ctrl+C (`zift.requestStop`) once progress has reached this many.
    stop_after_bytes: ?u64 = null,
    /// Set to press Ctrl+C (`zift.requestStop`) when a log-only line contains this.
    stop_on_note: ?[]const u8 = null,
    allocator: std.mem.Allocator,
    /// Every state `run` reported, in order.
    states: std.ArrayList(RunState) = .empty,
    /// One line each time the phase changes, or the step while starting: `starting checking`,
    /// `starting filing`, `starting servers`, `starting game`, `running`, `confirm_stop`,
    /// `stopping`, `stopped`.
    stages: std.Io.Writer.Allocating,
    /// Set to have the front end ask `run` to stop once a stage line equals this.
    stop_at: ?[]const u8 = null,
    /// Whether stop has been asked; set it to ask from the start.
    stop_asked: bool = false,
    /// Set to have the front end ask `run` to stop once a reported state's `live` is this.
    stop_at_live: ?RunState.Live = null,
    /// Set to have the front end ask `run` to kick `kick_text` once a stage line equals this.
    kick_at: ?[]const u8 = null,
    kick_text: []const u8 = "",
    /// The `kick_at` stage was reached and the kick not yet given.
    kick_due: bool = false,

    pub fn init(allocator: std.mem.Allocator, answers: []const zift.ScriptedPrompter.Answer) Recorder {
        return .{ .script = .{ .answers = answers }, .log = .init(allocator), .questions = .init(allocator), .zift_output = .init(allocator), .notes = .init(allocator), .hints = .init(allocator), .allocator = allocator, .stages = .init(allocator) };
    }

    pub fn deinit(self: *Recorder) void {
        self.states.deinit(self.allocator);
        self.stages.deinit();
        self.log.deinit();
        self.questions.deinit();
        self.zift_output.deinit();
        self.notes.deinit();
        self.hints.deinit();
    }

    pub fn events(self: *Recorder) Events {
        return .{ .context = self, .vtable = &vtable, .prompter = .{ .context = self, .vtable = &prompter_vtable }, .zift_out = &self.zift_output.writer };
    }

    /// The same events with `run`'s state and asks left out, as the terminal's are.
    pub fn terminalEvents(self: *Recorder) Events {
        var e = self.events();
        e.vtable = &terminal_vtable;
        return e;
    }

    /// Whether `stages` contains `text`.
    pub fn staged(self: *Recorder, text: []const u8) bool {
        return std.mem.indexOf(u8, self.stages.written(), text) != null;
    }

    /// The last state `run` reported.
    pub fn lastState(self: *Recorder) ?RunState {
        return if (self.states.items.len == 0) null else self.states.items[self.states.items.len - 1];
    }

    /// Whether any message contains `text`.
    pub fn saw(self: *Recorder, text: []const u8) bool {
        return std.mem.indexOf(u8, self.log.written(), text) != null;
    }

    /// Whether any question, as `<label> [<answer offered>]` or a list question's choice, contains `text`.
    pub fn asked(self: *Recorder, text: []const u8) bool {
        return std.mem.indexOf(u8, self.questions.written(), text) != null;
    }

    /// Whether any log-only line contains `text`.
    pub fn noted(self: *Recorder, text: []const u8) bool {
        return std.mem.indexOf(u8, self.notes.written(), text) != null;
    }

    /// Whether any hint line contains `text`.
    pub fn hinted(self: *Recorder, text: []const u8) bool {
        return std.mem.indexOf(u8, self.hints.written(), text) != null;
    }

    const prompter_vtable: zift.Prompter.VTable = .{ .yesNo = yesNo, .choose = choose, .text = textQuestion, .toggles = toggles, .path = pathQuestion };

    fn scripted(context: ?*anyopaque) zift.Prompter {
        const self: *Recorder = @ptrCast(@alignCast(context.?));
        return self.script.prompter();
    }

    fn yesNo(context: ?*anyopaque, label: []const u8, default: bool) anyerror!bool {
        const self: *Recorder = @ptrCast(@alignCast(context.?));
        self.questions.writer.print("{s} [{s}]\n", .{ label, if (default) "yes" else "no" }) catch {};
        return scripted(context).yesNo(label, default);
    }

    fn choose(context: ?*anyopaque, label: []const u8, choices: []const []const u8, default: usize) anyerror!usize {
        const self: *Recorder = @ptrCast(@alignCast(context.?));
        self.questions.writer.print("{s} [{s}]\n", .{ label, choices[default] }) catch {};
        for (choices) |choice| self.questions.writer.print("  - {s}\n", .{choice}) catch {};
        return scripted(context).choose(label, choices, default);
    }

    fn textQuestion(context: ?*anyopaque, label: []const u8, default: ?[]const u8) anyerror![]const u8 {
        const self: *Recorder = @ptrCast(@alignCast(context.?));
        self.questions.writer.print("{s} [{s}]\n", .{ label, default orelse "" }) catch {};
        return scripted(context).text(label, default);
    }

    fn pathQuestion(context: ?*anyopaque, label: []const u8, default: ?[]const u8, hint: zift.PathHint) anyerror![]const u8 {
        const self: *Recorder = @ptrCast(@alignCast(context.?));
        self.questions.writer.print("{s} [{s}]\n", .{ label, default orelse "" }) catch {};
        switch (hint.kind) {
            .folder => self.questions.writer.writeAll("  = folder\n") catch {},
            .file => {
                self.questions.writer.writeAll("  = file") catch {};
                for (hint.types) |ending| self.questions.writer.print(" {s}", .{ending}) catch {};
                self.questions.writer.writeAll("\n") catch {};
            },
        }
        return scripted(context).text(label, default);
    }

    fn toggles(context: ?*anyopaque, title: []const u8, items: []zift.ToggleItem) anyerror!void {
        return scripted(context).toggles(title, items);
    }

    /// Whether every scripted answer was used.
    pub fn finished(self: *Recorder) bool {
        return self.script.finished();
    }

    const vtable: Events.VTable = .{ .message = message, .progress = progress, .progressDone = progressDone, .detail = detail, .startFreshLog = startFreshLog, .hint = recordHint, .runState = recordState, .stopAsked = askedStop, .kickAsked = askedKick };
    const terminal_vtable: Events.VTable = .{ .message = message, .progress = progress, .progressDone = progressDone, .detail = detail, .startFreshLog = startFreshLog, .hint = recordHint };

    fn recordState(context: ?*anyopaque, state: RunState) void {
        const self: *Recorder = @ptrCast(@alignCast(context.?));
        const changed = if (self.lastState()) |last|
            last.phase != state.phase or (state.phase == .starting and last.step != state.step)
        else
            true;
        self.states.append(self.allocator, state) catch {};
        if (self.stop_at_live) |at| if (state.live == at) {
            self.stop_asked = true;
        };
        if (!changed) return;
        var buffer: [32]u8 = undefined;
        const line = if (state.phase == .starting)
            std.fmt.bufPrint(&buffer, "starting {t}", .{state.step}) catch return
        else
            std.fmt.bufPrint(&buffer, "{t}", .{state.phase}) catch return;
        self.stages.writer.print("{s}\n", .{line}) catch {};
        if (self.stop_at) |at| if (std.mem.eql(u8, at, line)) {
            self.stop_asked = true;
        };
        if (self.kick_at) |at| if (std.mem.eql(u8, at, line)) {
            self.kick_due = true;
        };
    }

    fn askedStop(context: ?*anyopaque) bool {
        const self: *Recorder = @ptrCast(@alignCast(context.?));
        return self.stop_asked;
    }

    fn askedKick(context: ?*anyopaque) ?[]const u8 {
        const self: *Recorder = @ptrCast(@alignCast(context.?));
        if (!self.kick_due) return null;
        self.kick_due = false;
        return self.kick_text;
    }

    fn recordHint(context: ?*anyopaque, h: Hint) void {
        const self: *Recorder = @ptrCast(@alignCast(context.?));
        const w = &self.hints.writer;
        switch (h) {
            .step => |step| w.print("step {t}\n", .{step}) catch {},
            .notes => |n| {
                w.print("notes {s}\n", .{n.question orelse "-"}) catch {};
                for (n.choices) |c| w.print("  - {s}\n", .{c orelse "-"}) catch {};
            },
            .changing => w.writeAll("changing\n") catch {},
            .file => |o| w.print("file {s}: {s}\n", .{ o.label, o.path }) catch {},
            .cancel_is_no => w.writeAll("cancel_is_no\n") catch {},
        }
    }

    fn message(context: ?*anyopaque, level: Level, text: []const u8) void {
        const self: *Recorder = @ptrCast(@alignCast(context.?));
        self.log.writer.print("{t}: {s}\n", .{ level, text }) catch {};
    }

    fn detail(context: ?*anyopaque, text: []const u8) void {
        const self: *Recorder = @ptrCast(@alignCast(context.?));
        self.notes.writer.print("{s}\n", .{text}) catch {};
        if (self.stop_on_note) |wanted| if (std.mem.indexOf(u8, text, wanted) != null) zift.requestStop();
    }

    fn startFreshLog(context: ?*anyopaque) void {
        const self: *Recorder = @ptrCast(@alignCast(context.?));
        self.fresh_starts += 1;
    }

    fn progress(context: ?*anyopaque, _: []const u8, done: u64, _: u64, _: Unit) void {
        const self: *Recorder = @ptrCast(@alignCast(context.?));
        self.progress_calls += 1;
        if (self.stop_after_bytes) |at| if (done >= at) zift.requestStop();
    }

    fn progressDone(_: ?*anyopaque) void {}
};

test "the recorder keeps messages and answers from its script" {
    var recorder: Recorder = .init(std.testing.allocator, &.{ .{ .yes_no = true }, .{ .text = "667" } });
    defer recorder.deinit();
    const events = recorder.events();
    events.say(.warning, "Free space is low: {d} GB", .{3});
    try std.testing.expect(recorder.saw("warning: Free space is low: 3 GB\n"));
    try std.testing.expect(try events.prompter.yesNo("Continue?", false));
    try std.testing.expectEqualStrings("667", try events.prompter.text("UID to kick", "666"));
    try std.testing.expect(recorder.asked("UID to kick [666]"));
    try std.testing.expect(recorder.asked("Continue? [no]"));
    try std.testing.expect(!recorder.asked("Continue? [yes]"));
    try std.testing.expect(recorder.finished());
}

test "the recorder notes a path question's hint after its line" {
    var recorder: Recorder = .init(std.testing.allocator, &.{ .{ .text = "a.ziff" }, .{ .text = "D:\\g" } });
    defer recorder.deinit();
    const events = recorder.events();
    try std.testing.expectEqualStrings("a.ziff", try events.prompter.path("Update file (.ziff)", null, .{ .kind = .file, .types = &.{".ziff"} }));
    _ = try events.prompter.path("Game folder", null, .{ .kind = .folder });
    try std.testing.expect(recorder.asked("Update file (.ziff) []\n  = file .ziff\n"));
    try std.testing.expect(recorder.asked("Game folder []\n  = folder\n"));
    try std.testing.expect(recorder.finished());
}

test "the recorder notes each list question with its preselected answer and choices" {
    var recorder: Recorder = .init(std.testing.allocator, &.{.{ .choose = 0 }});
    defer recorder.deinit();
    const events = recorder.events();
    try std.testing.expectEqual(@as(usize, 0), try events.prompter.choose("Install which?", &.{ "Keep this build", "An older commit..." }, 1));
    try std.testing.expect(recorder.asked("Install which? [An older commit...]"));
    try std.testing.expect(recorder.asked("  - Keep this build"));
    try std.testing.expect(recorder.asked("  - An older commit..."));
    try std.testing.expect(recorder.finished());
}

test "the recorder keeps log-only lines and fresh starts apart from messages" {
    var recorder: Recorder = .init(std.testing.allocator, &.{});
    defer recorder.deinit();
    const events = recorder.events();
    events.note("GET {s}", .{"https://example.test/a"});
    events.startFreshLog();
    try std.testing.expect(recorder.noted("GET https://example.test/a\n"));
    try std.testing.expect(!recorder.saw("GET"));
    try std.testing.expectEqual(@as(usize, 1), recorder.fresh_starts);
}

test "the recorder notes each hint" {
    var recorder: Recorder = .init(std.testing.allocator, &.{});
    defer recorder.deinit();
    const events = recorder.events();
    events.hint(.{ .step = .version });
    events.hint(.{ .notes = .{ .question = "Pick one", .choices = &.{null} } });
    events.hint(.changing);
    events.hint(.{ .file = .{ .label = "Open build log", .path = "D:\\x\\build.log" } });
    try std.testing.expect(recorder.hinted("step version"));
    try std.testing.expect(recorder.hinted("notes Pick one"));
    try std.testing.expect(recorder.hinted("  - -"));
    try std.testing.expect(recorder.hinted("changing"));
    try std.testing.expect(recorder.hinted("file Open build log: D:\\x\\build.log"));
}

test "the recorder keeps run's states, with a stage line for each change" {
    var recorder: Recorder = .init(std.testing.allocator, &.{});
    defer recorder.deinit();
    const events = recorder.events();
    events.runState(.{});
    events.runState(.{ .logger = true });
    events.runState(.{ .step = .servers });
    events.runState(.{ .phase = .running, .step = .game, .game = true });
    events.runState(.{ .phase = .stopped, .saved = true });
    try std.testing.expectEqual(@as(usize, 5), recorder.states.items.len);
    try std.testing.expectEqualStrings("starting checking\nstarting servers\nrunning\nstopped\n", recorder.stages.written());
    try std.testing.expect(recorder.staged("starting servers\nrunning"));
    try std.testing.expect(recorder.lastState().?.saved.?);
}

test "the recorder asks run to stop or kick once a stage is reported" {
    var recorder: Recorder = .init(std.testing.allocator, &.{});
    defer recorder.deinit();
    recorder.stop_at = "starting servers";
    recorder.kick_at = "running";
    recorder.kick_text = "667";
    const events = recorder.events();
    try std.testing.expect(!events.stopAsked());
    try std.testing.expect(events.kickAsked() == null);
    events.runState(.{});
    try std.testing.expect(!events.stopAsked());
    events.runState(.{ .step = .servers });
    try std.testing.expect(events.stopAsked());
    try std.testing.expect(events.stopAsked());
    try std.testing.expect(events.kickAsked() == null);
    events.runState(.{ .phase = .running, .step = .game });
    try std.testing.expectEqualStrings("667", events.kickAsked().?);
    try std.testing.expect(events.kickAsked() == null);

    var eager: Recorder = .init(std.testing.allocator, &.{});
    defer eager.deinit();
    eager.stop_asked = true;
    try std.testing.expect(eager.events().stopAsked());
}

test "quiet events pass run's state and asks through" {
    var recorder: Recorder = .init(std.testing.allocator, &.{});
    defer recorder.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const quiet = try recorder.events().quiet(arena.allocator());
    quiet.runState(.{ .phase = .running });
    try std.testing.expectEqual(@as(usize, 1), recorder.states.items.len);
    try std.testing.expect(!quiet.stopAsked());
    recorder.stop_asked = true;
    try std.testing.expect(quiet.stopAsked());
}

test "the terminal's events from a recorder leave run's state and asks out" {
    var recorder: Recorder = .init(std.testing.allocator, &.{});
    defer recorder.deinit();
    recorder.stop_asked = true;
    // A kick waiting to be given, as after its stage.
    recorder.kick_due = true;
    recorder.kick_text = "667";
    const events = recorder.terminalEvents();
    events.runState(.{});
    try std.testing.expectEqual(@as(usize, 0), recorder.states.items.len);
    try std.testing.expect(!events.stopAsked());
    try std.testing.expect(events.kickAsked() == null);
    try std.testing.expect(recorder.kick_due);
    events.say(.info, "Hello", .{});
    try std.testing.expect(recorder.saw("info: Hello\n"));
}

test "the recorder asks run to stop once a state's live audio reaches a stage" {
    var recorder: Recorder = .init(std.testing.allocator, &.{});
    defer recorder.deinit();
    recorder.stop_at_live = .coming_out;
    const events = recorder.events();
    events.runState(.{ .phase = .stopped, .live = .in });
    try std.testing.expect(!events.stopAsked());
    // The same phase: no new stage line, but the live stage still counts.
    events.runState(.{ .phase = .stopped, .live = .coming_out });
    try std.testing.expect(events.stopAsked());
}
