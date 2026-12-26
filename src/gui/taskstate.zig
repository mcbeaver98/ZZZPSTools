//! The rules for a task as the page sees it: what an answer must look like, how a task
//! ended, what the menu's footer says, how often progress is sent, and the JSON the page draws.
//! No window code here, so all of it is tested without one.

const std = @import("std");
const zift = @import("zift");
const events = @import("../events.zig");
const log = @import("../log.zig");
const sourcetable = @import("../sourcetable.zig");

pub const Question = union(enum) {
    yes_no: struct { label: []const u8, default: bool },
    choose: struct { label: []const u8, choices: []const []const u8, default: usize },
    /// `path` marks a question whose answer is a file or folder; its answer is still typed text.
    text: struct { label: []const u8, default: ?[]const u8, path: ?zift.PathHint = null },
    toggles: struct { title: []const u8, items: []zift.ToggleItem },
};

pub const Answer = union(enum) {
    cancel,
    yes_no: bool,
    choose: usize,
    text: []const u8,
    toggles: []const bool,
};

/// `args` looks like {"question":<id>,"kind":"answer"|"cancel","value":...}. Fails with
/// error.DoesNotFit when the value's type, a choice's range or the number of toggles
/// doesn't fit the question. A text answer is copied into `allocator`.
pub fn parseAnswer(allocator: std.mem.Allocator, question: Question, args: std.json.Value) !Answer {
    if (args != .object) return error.DoesNotFit;
    const kind = args.object.get("kind") orelse return error.DoesNotFit;
    if (kind != .string) return error.DoesNotFit;
    if (std.mem.eql(u8, kind.string, "cancel")) return .cancel;
    if (!std.mem.eql(u8, kind.string, "answer")) return error.DoesNotFit;
    const value = args.object.get("value") orelse return error.DoesNotFit;
    switch (question) {
        .yes_no => {
            if (value != .bool) return error.DoesNotFit;
            return .{ .yes_no = value.bool };
        },
        .choose => |q| {
            if (value != .integer) return error.DoesNotFit;
            if (value.integer < 0 or value.integer >= q.choices.len) return error.DoesNotFit;
            return .{ .choose = @intCast(value.integer) };
        },
        .text => {
            if (value != .string) return error.DoesNotFit;
            return .{ .text = try allocator.dupe(u8, value.string) };
        },
        .toggles => |q| {
            if (value != .array) return error.DoesNotFit;
            if (value.array.items.len != q.items.len) return error.DoesNotFit;
            const checked = try allocator.alloc(bool, q.items.len);
            errdefer allocator.free(checked);
            for (value.array.items, checked) |item, *slot| {
                if (item != .bool) return error.DoesNotFit;
                slot.* = item.bool;
            }
            return .{ .toggles = checked };
        },
    }
}

pub const Outcome = enum { done, failed, cancelled, stopped };

/// No error is done, even when Stop was asked. Aborted is the player cancelling; Interrupted, or
/// any error after Stop, is the player stopping it; anything else went wrong.
pub fn outcomeOf(err: ?anyerror, stop_asked: bool) Outcome {
    const e = err orelse return .done;
    if (e == error.Interrupted or stop_asked) return .stopped;
    if (e == error.Aborted) return .cancelled;
    return .failed;
}

/// The log's closing line for a task.
pub fn endLine(allocator: std.mem.Allocator, name: []const u8, err: ?anyerror, stop_asked: bool) ![]const u8 {
    return switch (outcomeOf(err, stop_asked)) {
        .done => std.fmt.allocPrint(allocator, "{s} ended: done", .{name}),
        .cancelled => std.fmt.allocPrint(allocator, "{s} ended: cancelled", .{name}),
        .stopped => std.fmt.allocPrint(allocator, "{s} ended: stopped", .{name}),
        .failed => std.fmt.allocPrint(allocator, "{s} ended: stopped with an error ({s})", .{ name, @errorName(err.?) }),
    };
}

/// A task row's words for how it ends and for Stop.
pub const Ends = struct {
    done: []const u8 = "Done",
    failed: []const u8 = "Stopped with an error",
    stopped: []const u8 = "Stopped",
    cancelled: []const u8 = "Cancelled",
    /// What hasn't changed: said under a stop, a cancel, or a failure the engine explained only by
    /// its reason (any error but error.Reported), as long as the task hasn't hinted `changing`.
    unchanged: ?[]const u8 = null,
    /// Said under a stop: how to carry on.
    carry_on: ?[]const u8 = null,
    /// The button that runs it again after a failure, a stop or a cancel; null: none.
    again: ?[]const u8 = "Try again",
    back: []const u8 = "Back",
    stop: []const u8 = "Stop",
    stop_question: []const u8 = "Stop this?",
    stop_note: []const u8 = "A download or build already under way finishes first, so stopping can take a little while.",
    stop_confirm: []const u8 = "Stop",
    /// Shown while it stops.
    stopping: []const u8 = "Stopping after this step...",
};

/// A task row's own words for the close box and for the box shown while it stops before the
/// window closes, in place of the usual "{label} is still working.".
pub const Closing = struct {
    title: []const u8,
    text: []const u8,
    /// The button that keeps it running.
    keep: []const u8,
    /// The button that stops it and closes.
    stop: []const u8,
    stopping_title: []const u8,
    stopping_text: []const u8,
};

/// How an ended task reads: its heading and the words and buttons under it.
pub const End = struct {
    heading: []const u8,
    unchanged: ?[]const u8,
    carry_on: ?[]const u8,
    again: ?[]const u8,
    back: []const u8,
    file: ?[]const u8,
};

/// The ending's words. `unchanged` is said for a stop, a cancel, or a failure that isn't
/// error.Reported (the task explained that one itself), and never once the task has hinted
/// `changing`. `file` (the file the task offered) is only on a failure.
pub fn ending(ends: Ends, outcome: Outcome, err: ?anyerror, changing: bool, file_label: ?[]const u8) End {
    const reasoned = if (err) |e| e != error.Reported else true;
    const unchanged_applies = !changing and switch (outcome) {
        .done => false,
        .stopped, .cancelled => true,
        .failed => reasoned,
    };
    return .{
        .heading = switch (outcome) {
            .done => ends.done,
            .failed => ends.failed,
            .stopped => ends.stopped,
            .cancelled => ends.cancelled,
        },
        .unchanged = if (unchanged_applies) ends.unchanged else null,
        .carry_on = if (outcome == .stopped) ends.carry_on else null,
        .again = if (outcome == .done) null else ends.again,
        .back = ends.back,
        .file = if (outcome == .failed) file_label else null,
    };
}

/// Copy's text: the title, each line (warnings and failures marked), then the ending's words.
pub fn copyText(allocator: std.mem.Allocator, snapshot: Snapshot) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    try w.print("{s}\n", .{snapshot.title});
    for (snapshot.lines) |line| {
        const mark: []const u8 = switch (line.level) {
            .warning => "Warning: ",
            .failure => "Error: ",
            else => "",
        };
        try w.print("{s}{s}\n", .{ mark, line.text });
    }
    if (snapshot.state == .ended) {
        if (snapshot.outcome) |outcome| {
            const end = ending(snapshot.ends, outcome, snapshot.err, snapshot.changing, snapshot.file_label);
            try w.print("{s}\n", .{end.heading});
            if (end.unchanged) |text| try w.print("{s}\n", .{text});
            if (end.carry_on) |text| try w.print("{s}\n", .{text});
        }
    }
    return out.toOwnedSlice();
}

pub const Files = struct { done: u64, total: u64 };

/// What the task is doing right now within its progress ("Checking files", "Writing"...).
pub const Step = struct {
    /// Borrowed, like `Progress.label`.
    label: []const u8,
    done: u64,
    total: u64,
    unit: events.Unit,
};

pub const Progress = struct {
    /// Borrowed.
    label: []const u8,
    done: u64,
    total: u64,
    unit: events.Unit,
    /// The files Zift has done, when it counts them beside the bytes.
    files: ?Files = null,
    step: ?Step = null,
};

/// Zift's numbers as the task's progress: bytes when Zift counts them (files alongside), else
/// files as items, else bytes with no total (not known yet). A done count never passes a known
/// total, as Zift's own drawing never shows it.
pub fn fromZift(report: zift.ProgressReport) Progress {
    const counts = ziftCounts(report.done_bytes, report.total_bytes, report.done_files, report.total_files);
    return .{
        .label = report.label,
        .done = counts.done,
        .total = counts.total,
        .unit = counts.unit,
        .files = if (report.total_bytes > 0 and report.total_files > 0)
            .{ .done = @min(report.done_files, report.total_files), .total = report.total_files }
        else
            null,
        .step = if (report.step) |step| stepOf(step) else null,
    };
}

const Counts = struct { done: u64, total: u64, unit: events.Unit };

fn ziftCounts(done_bytes: u64, total_bytes: u64, done_files: u64, total_files: u64) Counts {
    if (total_bytes > 0) return .{ .done = @min(done_bytes, total_bytes), .total = total_bytes, .unit = .bytes };
    if (total_files > 0) return .{ .done = @min(done_files, total_files), .total = total_files, .unit = .items };
    return .{ .done = done_bytes, .total = 0, .unit = .bytes };
}

fn stepOf(step: zift.ProgressStep) Step {
    const counts = ziftCounts(step.done_bytes, step.total_bytes, step.done_files, step.total_files);
    return .{ .label = step.label, .done = counts.done, .total = counts.total, .unit = counts.unit };
}

/// Whole percent, rounded down, or null when the total isn't known.
fn percentOf(progress: anytype) ?u64 {
    if (progress.total == 0) return null;
    const done = @min(progress.done, progress.total);
    return @intCast(@as(u128, done) * 100 / progress.total);
}

/// 512 bytes, 46 KB, 97 MB, 1.56 GB. `buffer` needs 32 bytes.
pub fn sizeText(buffer: []u8, bytes: u64) []const u8 {
    const printed = if (bytes >= 1_000_000_000)
        std.fmt.bufPrint(buffer, "{d:.2} GB", .{@as(f64, @floatFromInt(bytes)) / 1e9})
    else if (bytes >= 1_000_000)
        std.fmt.bufPrint(buffer, "{d} MB", .{(bytes + 500_000) / 1_000_000})
    else if (bytes >= 1_000)
        std.fmt.bufPrint(buffer, "{d} KB", .{(bytes + 500) / 1_000})
    else
        std.fmt.bufPrint(buffer, "{d} bytes", .{bytes});
    return printed catch buffer[0..0];
}

/// 14,200. `buffer` needs 32 bytes.
pub fn grouped(buffer: []u8, n: u64) []const u8 {
    var digits: [20]u8 = undefined;
    const raw = std.fmt.bufPrint(&digits, "{d}", .{n}) catch return buffer[0..0];
    var at: usize = 0;
    for (raw, 0..) |digit, i| {
        if (i != 0 and (raw.len - i) % 3 == 0) {
            if (at >= buffer.len) return buffer[0..0];
            buffer[at] = ',';
            at += 1;
        }
        if (at >= buffer.len) return buffer[0..0];
        buffer[at] = digit;
        at += 1;
    }
    return buffer[0..at];
}

fn writeAmount(w: *std.Io.Writer, n: u64, unit: events.Unit) !void {
    var buffer: [32]u8 = undefined;
    try w.writeAll(if (unit == .bytes) sizeText(&buffer, n) else grouped(&buffer, n));
}

fn writeSeparator(w: *std.Io.Writer, first: *bool) !void {
    if (!first.*) try w.writeAll(" \u{b7} ");
    first.* = false;
}

/// The words under a bar: "37% · 1.56 GB of 4.21 GB · 5,254 of 14,200 files · 312 MB/s".
pub fn progressText(allocator: std.mem.Allocator, p: Progress, per_second: ?u64) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    var first = true;
    if (percentOf(p)) |percent| {
        try writeSeparator(w, &first);
        try w.print("{d}%", .{percent});
    }
    if (p.total > 0) {
        try writeSeparator(w, &first);
        try writeAmount(w, p.done, p.unit);
        try w.writeAll(" of ");
        try writeAmount(w, p.total, p.unit);
    } else if (p.done > 0) {
        try writeSeparator(w, &first);
        try writeAmount(w, p.done, p.unit);
    }
    if (p.files) |counted| {
        try writeSeparator(w, &first);
        try writeAmount(w, counted.done, .items);
        try w.writeAll(" of ");
        try writeAmount(w, counted.total, .items);
        try w.writeAll(" files");
    }
    if (per_second) |rate| {
        try writeSeparator(w, &first);
        try writeAmount(w, rate, .bytes);
        try w.writeAll("/s");
    }
    return out.toOwnedSlice();
}

/// "8 s so far", "2 min 5 s so far", "1 h 2 min so far".
pub fn soFar(allocator: std.mem.Allocator, seconds: u64) ![]const u8 {
    if (seconds < 60) return std.fmt.allocPrint(allocator, "{d} s so far", .{seconds});
    if (seconds < 3600) return std.fmt.allocPrint(allocator, "{d} min {d} s so far", .{ seconds / 60, seconds % 60 });
    return std.fmt.allocPrint(allocator, "{d} h {d} min so far", .{ seconds / 3600, seconds % 3600 / 60 });
}

/// Bytes per second over the newest 3 seconds of samples.
pub const Speed = struct {
    const window_ms = 3_000;
    /// Samples are at least this far apart, so the array always holds the window.
    const spacing_ms = 100;

    const Sample = struct { ms: i64, done: u64 };

    samples: [40]Sample = undefined,
    len: usize = 0,

    pub fn add(self: *Speed, ms: i64, done: u64) void {
        if (self.len != 0) {
            const newest = self.samples[self.len - 1];
            // A clock that went backwards gives no sample; a count that fell starts over.
            if (ms < newest.ms) return;
            if (done < newest.done) self.len = 0;
        }
        // The newest sample takes the new one's place while it's less than 100 ms after the one before.
        if (self.len >= 2 and self.samples[self.len - 1].ms - self.samples[self.len - 2].ms < spacing_ms) {
            self.samples[self.len - 1] = .{ .ms = ms, .done = done };
        } else if (self.len == self.samples.len) {
            self.samples[self.len - 1] = .{ .ms = ms, .done = done };
        } else {
            self.samples[self.len] = .{ .ms = ms, .done = done };
            self.len += 1;
        }
        // Samples older than the window go, except the last of them, which starts it.
        var start: usize = 0;
        for (self.samples[0..self.len], 0..) |sample, i| {
            if (sample.ms < ms - window_ms) start = i else break;
        }
        if (start != 0) {
            std.mem.copyForwards(Sample, self.samples[0 .. self.len - start], self.samples[start..self.len]);
            self.len -= start;
        }
    }

    /// Null until the samples span a second, and once the newest is more than 3 s old.
    pub fn perSecond(self: *const Speed, now_ms: i64) ?u64 {
        if (self.len < 2) return null;
        const first = self.samples[0];
        const newest = self.samples[self.len - 1];
        if (now_ms - newest.ms > window_ms) return null;
        const span = newest.ms - first.ms;
        if (span < 1_000) return null;
        const gained: u128 = newest.done - first.done;
        return @intCast(gained * 1_000 / @as(u128, @intCast(span)));
    }
};

/// What the menu's footer says about the running task.
pub fn footer(allocator: std.mem.Allocator, label: []const u8, progress: ?Progress, asking: bool) ![]const u8 {
    if (asking) return std.fmt.allocPrint(allocator, "{s} needs an answer", .{label});
    if (progress) |p| {
        if (percentOf(p)) |percent| return std.fmt.allocPrint(allocator, "{s} running \u{b7} {d}%", .{ label, percent });
    }
    return std.fmt.allocPrint(allocator, "{s} running", .{label});
}

/// A new label goes to the page at once; the same label at most every 100 ms.
pub fn shouldPost(last_ms: ?i64, now_ms: i64, same_label: bool) bool {
    if (!same_label) return true;
    const last = last_ms orelse return true;
    return now_ms - last >= 100;
}

pub const Line = struct { level: events.Level, text: []const u8 };

/// Why a run ended as it did: its lines from the first failure to the end (they say what to do
/// next), or, with no failure, its warnings. A failure's lines are borrowed from `lines`; the
/// warnings' list is made in `allocator`.
pub fn reasonsOf(allocator: std.mem.Allocator, lines: []const Line) ![]const Line {
    for (lines, 0..) |line, i| {
        if (line.level == .failure) return lines[i..];
    }
    var warnings: std.ArrayList(Line) = .empty;
    for (lines) |line| {
        if (line.level == .warning) try warnings.append(allocator, line);
    }
    return warnings.toOwnedSlice(allocator);
}

pub const Snapshot = struct {
    id: u32,
    name: []const u8,
    label: []const u8,
    title: []const u8,
    screen: []const u8,
    state: enum { running, asking, stopping, ended },
    /// The first launch's step the task has reached, if it said.
    step: ?events.Step = null,
    /// A `run` task's latest state; null for any other task, and before `run` first says it.
    /// The JSON leaves it out when null.
    run: ?events.RunState = null,
    /// The words for `run`'s servers card, in the snapshot's `run.words`; null when `run` is.
    run_words: ?RunWords = null,
    lines: []const Line,
    /// An ended run task's lines that say why it ended (`reasonsOf`), which Play shows over its
    /// ending; null for any other task. The JSON leaves it out when null.
    reasons: ?[]const Line = null,
    progress: ?Progress,
    /// Bytes per second now, when the progress counts bytes and there is a speed to say.
    per_second: ?u64 = null,
    /// How long a running task with no progress has been quiet, in whole seconds, once it's a second.
    waiting_seconds: ?u64 = null,
    question: ?struct {
        id: u32,
        question: Question,
        notes: events.Notes = .{},
        /// The lines said since the last answer, newest last; the box shows them above the question.
        before: []const Line = &.{},
    },
    outcome: ?Outcome,
    /// The task row's words for its ending and for Stop.
    ends: Ends = .{},
    /// The error the task ended with, if any.
    err: ?anyerror = null,
    /// The task has said it changes the install or the game.
    changing: bool = false,
    /// The label of the file the task offered, if any.
    file_label: ?[]const u8 = null,
};

/// The servers card's button: Start servers and game, Stop (while starting), Stop servers (while
/// running), or Leave it for next time (while `run` waits for the game to close to put the beta's
/// audio back: a Stop leaves it for the next command).
pub const Button = enum { start, stop, stop_servers, leave };
pub const CardStep = struct { text: []const u8, under: ?[]const u8 = null, done: bool };
/// The words of Play's servers card.
pub const RunWords = struct {
    state: []const u8,
    note: ?[]const u8 = null,
    steps: []const CardStep = &.{},
    live: ?[]const u8 = null,
    logger: ?[]const u8 = null,
    button: ?Button = null,
    /// Why Kick is off (its hover), or null; Play takes it over the facts' while the run speaks.
    kick_off: ?[]const u8 = null,
    /// Why Live audio is off (its hover), or null; as `kick_off`.
    live_off: ?[]const u8 = null,
    /// Play's banner, at the top above the servers card (one of the two, or neither): what's left to
    /// do after a voice language was added in the game, or after the game put its own voices over
    /// live's.
    language: ?LanguageWords = null,
    replaced: ?LanguageWords = null,
};

/// The steps are numbered from 1; the tip goes under them.
pub const LanguageWords = struct { title: []const u8, steps: []const []const u8, tip: []const u8 };

/// Under the banner's steps: how to switch the voice language without a kick.
const banner_tip = "Next time, switch the voice language on the title screen: no kick needed.";

/// Kick's and Live audio's words while the run starts: the words their refusal says then.
const still_starting_text = "The servers are still starting.";
/// Kick's words once the run is stopping or stopped, as playscreen.kick_stopped_text.
const kick_stopped_text = "Start the servers to kick a player.";

/// Play's servers card for a run task. `steps` are the steps the run reported, in order (Upstream
/// never reports `filing`, so it never shows). `since` is the local time the servers got ready.
/// Kick and Live audio work while it runs. While it starts both are off. Stopping or stopped (the
/// wait for the game to close included), Kick is off and Live audio is a saved choice again.
pub fn runWords(allocator: std.mem.Allocator, state: events.RunState, steps: []const events.RunState.Step, since: ?log.Time) !RunWords {
    var words: RunWords = .{ .state = "" };
    switch (state.phase) {
        .starting => {
            words.state = "Starting";
            words.button = .stop;
            words.kick_off = still_starting_text;
            words.live_off = still_starting_text;
            const shown = try allocator.alloc(CardStep, steps.len);
            for (steps, shown, 0..) |step, *out, i| {
                const done = i + 1 < steps.len;
                out.* = switch (step) {
                    .checking => .{ .text = "The game and the patch are ready.", .done = done },
                    .filing => .{ .text = "Last session's battles are filed.", .done = done },
                    .servers => .{ .text = "The servers are ready.", .done = done },
                    .game => .{
                        .text = "Starting the game.",
                        .under = try std.fmt.allocPrint(allocator, "Windows will ask for permission: {s} needs administrator rights to start the game with the patch.", .{state.launcher}),
                        .done = done,
                    },
                };
            }
            words.steps = shown;
        },
        .running, .confirm_stop => {
            words.state = if (since) |t| try std.fmt.allocPrint(allocator, "Running since {d:0>2}:{d:0>2}", .{ t.hour, t.minute }) else "Running";
            words.note = "\u{b7} the game is running";
            if (state.phase == .running) words.button = .stop_servers;
            // The banner is above the servers card, and its Kick.
            if (state.language) |*language| words.language = .{
                .title = try std.fmt.allocPrint(allocator, "You added {s} voices. They're silent until the game has the rest of them:", .{language.text()}),
                .steps = &.{
                    "Click Kick below.",
                    "Let the game download the rest on the title screen (once, 1 to 2 GB).",
                    "Wait until live audio is back in, then log in.",
                },
                .tip = banner_tip,
            };
            if (state.replaced) |*replaced| words.replaced = .{
                .title = try std.fmt.allocPrint(allocator, "The game put its own {s} voices over live audio's, because the voice language was switched in the game. They're silent until a kick:", .{replaced.text()}),
                .steps = &.{
                    "Click Kick below.",
                    "Wait until live audio is back in, then log in.",
                },
                .tip = banner_tip,
            };
            if (state.phase == .running and state.live == .waiting) words.live = "Live audio goes in after the game's next file check.";
        },
        .stopping => {
            words.state = "Saving and stopping\u{2026}";
            words.kick_off = kick_stopped_text;
        },
        .stopped => {
            words.state = "Stopped";
            words.kick_off = kick_stopped_text;
            if (state.live == .coming_out) {
                // `run` waits for the game to close to put the beta's audio back.
                words.note = "Waiting for the game to close, to put the beta's audio back.";
                words.button = .leave;
            } else {
                words.button = .start;
                if (state.saved) |saved| words.note = if (saved)
                    "Changes are saved. You can safely close the game now."
                else
                    "Not every change could be saved. The Activity says why.";
            }
        },
    }
    if (state.logger and (state.phase == .starting or state.phase == .running)) words.logger = if (state.node_missing)
        "The combat logger can't make its files without Node.js. Setup can download it."
    else
        "The combat logger is active.";
    return words;
}

/// The JSON the page draws a task from.
pub fn json(allocator: std.mem.Allocator, snapshot: Snapshot) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var s: std.json.Stringify = .{ .writer = &out.writer };
    try s.beginObject();
    try s.objectField("id");
    try s.write(snapshot.id);
    try s.objectField("name");
    try s.write(snapshot.name);
    try s.objectField("label");
    try s.write(snapshot.label);
    try s.objectField("title");
    try s.write(snapshot.title);
    try s.objectField("screen");
    try s.write(snapshot.screen);
    try s.objectField("state");
    try s.write(@tagName(snapshot.state));
    try s.objectField("step");
    if (snapshot.step) |step| try s.write(@tagName(step)) else try s.write(null);
    if (snapshot.run) |run| {
        try s.objectField("run");
        try writeRun(&s, run, snapshot.run_words);
    }
    try s.objectField("lines");
    try writeLines(&s, snapshot.lines);
    if (snapshot.reasons) |reasons| {
        try s.objectField("reasons");
        try writeLines(&s, reasons);
    }
    try s.objectField("progress");
    if (snapshot.progress) |p| {
        try s.beginObject();
        try s.objectField("label");
        try s.write(p.label);
        try s.objectField("done");
        try s.write(p.done);
        try s.objectField("total");
        try s.write(p.total);
        try s.objectField("unit");
        try s.write(@tagName(p.unit));
        if (percentOf(p)) |percent| {
            try s.objectField("percent");
            try s.write(percent);
        }
        if (p.files) |counted| {
            try s.objectField("files");
            try s.write(counted);
        }
        const words = try progressText(allocator, p, snapshot.per_second);
        defer allocator.free(words);
        try s.objectField("text");
        try s.write(words);
        if (p.step) |step| {
            try s.objectField("step");
            try s.beginObject();
            try s.objectField("label");
            try s.write(step.label);
            try s.objectField("done");
            try s.write(step.done);
            try s.objectField("total");
            try s.write(step.total);
            try s.objectField("unit");
            try s.write(@tagName(step.unit));
            if (percentOf(step)) |percent| {
                try s.objectField("percent");
                try s.write(percent);
            }
            const step_words = try progressText(allocator, .{ .label = step.label, .done = step.done, .total = step.total, .unit = step.unit }, null);
            defer allocator.free(step_words);
            try s.objectField("text");
            try s.write(step_words);
            try s.endObject();
        }
        try s.endObject();
    } else try s.write(null);
    try s.objectField("waiting");
    if (snapshot.waiting_seconds) |seconds| {
        const words = try soFar(allocator, seconds);
        defer allocator.free(words);
        try s.write(words);
    } else try s.write(null);
    try s.objectField("question");
    if (snapshot.question) |q| try writeQuestion(&s, q.id, q.question, q.notes, q.before) else try s.write(null);
    try s.objectField("outcome");
    if (snapshot.outcome) |o| try s.write(@tagName(o)) else try s.write(null);
    try s.objectField("stop");
    if (snapshot.state == .ended) try s.write(null) else {
        try s.beginObject();
        try s.objectField("button");
        try s.write(snapshot.ends.stop);
        try s.objectField("question");
        try s.write(snapshot.ends.stop_question);
        try s.objectField("note");
        try s.write(snapshot.ends.stop_note);
        try s.objectField("confirm");
        try s.write(snapshot.ends.stop_confirm);
        try s.objectField("stopping");
        try s.write(snapshot.ends.stopping);
        try s.endObject();
    }
    try s.objectField("end");
    if (snapshot.state == .ended and snapshot.outcome != null) {
        try s.write(ending(snapshot.ends, snapshot.outcome.?, snapshot.err, snapshot.changing, snapshot.file_label));
    } else try s.write(null);
    try s.endObject();
    return out.toOwnedSlice();
}

/// `run`'s state as plain values, its enums as their names.
fn writeRun(s: *std.json.Stringify, run: events.RunState, words: ?RunWords) !void {
    try s.beginObject();
    try s.objectField("phase");
    try s.write(@tagName(run.phase));
    try s.objectField("step");
    try s.write(@tagName(run.step));
    try s.objectField("game");
    try s.write(run.game);
    try s.objectField("logger");
    try s.write(run.logger);
    try s.objectField("live_on");
    try s.write(run.live_on);
    try s.objectField("live");
    try s.write(@tagName(run.live));
    try s.objectField("since");
    try s.write(run.since);
    try s.objectField("saved");
    try s.write(run.saved);
    try s.objectField("language");
    if (run.language) |*language| try s.write(language.text()) else try s.write(null);
    try s.objectField("replaced");
    if (run.replaced) |*replaced| try s.write(replaced.text()) else try s.write(null);
    if (words) |card| {
        try s.objectField("words");
        try s.write(card);
    }
    try s.endObject();
}

fn writeLines(s: *std.json.Stringify, lines: []const Line) !void {
    try s.beginArray();
    for (lines) |line| {
        try s.beginObject();
        try s.objectField("level");
        try s.write(@tagName(line.level));
        try s.objectField("text");
        try s.write(line.text);
        try s.endObject();
    }
    try s.endArray();
}

fn writeQuestion(s: *std.json.Stringify, id: u32, question: Question, notes: events.Notes, before: []const Line) !void {
    try s.beginObject();
    try s.objectField("id");
    try s.write(id);
    switch (question) {
        .yes_no => |q| {
            try s.objectField("kind");
            try s.write("yes_no");
            try s.objectField("label");
            try s.write(q.label);
            try s.objectField("default");
            try s.write(q.default);
        },
        .choose => |q| {
            try s.objectField("kind");
            try s.write("choose");
            try s.objectField("label");
            try s.write(q.label);
            try s.objectField("choices");
            try s.write(q.choices);
            try s.objectField("default");
            try s.write(q.default);
        },
        .text => |q| {
            try s.objectField("kind");
            try s.write("text");
            try s.objectField("label");
            try s.write(q.label);
            try s.objectField("default");
            try s.write(q.default);
            if (q.path) |hint| {
                try s.objectField("path");
                try s.write(@tagName(hint.kind));
                if (hint.kind == .file and hint.types.len != 0) {
                    try s.objectField("types");
                    try s.write(hint.types);
                }
            }
        },
        .toggles => |q| {
            try s.objectField("kind");
            try s.write("toggles");
            try s.objectField("title");
            try s.write(q.title);
            try s.objectField("items");
            try s.beginArray();
            for (q.items) |item| {
                try s.beginObject();
                try s.objectField("label");
                try s.write(item.label);
                try s.objectField("checked");
                try s.write(item.checked);
                try s.endObject();
            }
            try s.endArray();
        },
    }
    if (notes.question) |note| {
        try s.objectField("note");
        try s.write(note);
    }
    // Only a list question has choices to note.
    if (question == .choose and notes.choices.len != 0) {
        try s.objectField("choice_notes");
        try s.write(notes.choices);
    }
    try s.objectField("before");
    try writeLines(s, before);
    try s.endObject();
}

/// Why a dropped file or folder can't answer a question wanting `hint`, in the window's words,
/// or null when it fits. A file's ending is compared ignoring case.
pub fn dropRefusal(allocator: std.mem.Allocator, hint: zift.PathHint, path: []const u8, is_folder: bool) !?[]const u8 {
    switch (hint.kind) {
        .folder => if (!is_folder) return "That's a file. This needs a folder.",
        .file => {
            if (is_folder) return "That's a folder. This needs a file.";
            if (hint.types.len == 0) return null;
            for (hint.types) |kind_end| {
                if (std.ascii.endsWithIgnoreCase(path, kind_end)) return null;
            }
            var list: std.ArrayList(u8) = .empty;
            for (hint.types, 0..) |kind_end, i| {
                if (i > 0) try list.appendSlice(allocator, if (i + 1 == hint.types.len) " or " else ", ");
                try list.appendSlice(allocator, kind_end);
            }
            return try std.fmt.allocPrint(allocator, "That file isn't a {s}.", .{list.items});
        },
    }
    return null;
}

fn parsed(a: std.mem.Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
}

test "a dropped file or folder must fit the question" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const folder: zift.PathHint = .{ .kind = .folder };
    const file: zift.PathHint = .{ .kind = .file, .types = &.{ ".ziff", ".zip", ".tar.zst" } };
    try std.testing.expectEqualStrings("That's a file. This needs a folder.", (try dropRefusal(a, folder, "D:\\x\\notes.txt", false)).?);
    try std.testing.expectEqualStrings("That's a folder. This needs a file.", (try dropRefusal(a, file, "D:\\x\\stuff", true)).?);
    try std.testing.expectEqualStrings("That file isn't a .ziff, .zip or .tar.zst.", (try dropRefusal(a, file, "D:\\x\\notes.txt", false)).?);
    try std.testing.expectEqualStrings("That file isn't a .ziff.", (try dropRefusal(a, .{ .kind = .file, .types = &.{".ziff"} }, "D:\\x\\a.zip", false)).?);
    try std.testing.expect(try dropRefusal(a, file, "D:\\x\\UPDATE.ZIFF", false) == null);
    try std.testing.expect(try dropRefusal(a, file, "D:\\x\\pack.tar.zst", false) == null);
    try std.testing.expect(try dropRefusal(a, folder, "D:\\Spiele\\Zenless Zone Zero \u{fc}", true) == null);
    // A file question that names no endings takes any file.
    try std.testing.expect(try dropRefusal(a, .{ .kind = .file }, "D:\\x\\anything.bin", false) == null);
}

test "an answer must fit its question" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const yes_no: Question = .{ .yes_no = .{ .label = "Keep?", .default = false } };
    const choices = [_][]const u8{ "a", "b", "c" };
    const choose: Question = .{ .choose = .{ .label = "Which?", .choices = &choices, .default = 0 } };
    const text: Question = .{ .text = .{ .label = "Path", .default = null } };
    var items = [_]zift.ToggleItem{
        .{ .label = "One", .description = "", .checked = true },
        .{ .label = "Two", .description = "", .checked = false },
    };
    const toggles: Question = .{ .toggles = .{ .title = "Options", .items = &items } };

    try std.testing.expectEqual(Answer{ .yes_no = true }, try parseAnswer(a, yes_no, try parsed(a, "{\"question\":1,\"kind\":\"answer\",\"value\":true}")));
    try std.testing.expectEqual(Answer{ .choose = 2 }, try parseAnswer(a, choose, try parsed(a, "{\"question\":1,\"kind\":\"answer\",\"value\":2}")));
    try std.testing.expectError(error.DoesNotFit, parseAnswer(a, choose, try parsed(a, "{\"question\":1,\"kind\":\"answer\",\"value\":3}")));
    try std.testing.expectError(error.DoesNotFit, parseAnswer(a, choose, try parsed(a, "{\"question\":1,\"kind\":\"answer\",\"value\":-1}")));
    const got_text = try parseAnswer(a, text, try parsed(a, "{\"question\":1,\"kind\":\"answer\",\"value\":\"D:\\\\x.dll\"}"));
    try std.testing.expectEqualStrings("D:\\x.dll", got_text.text);
    const got_toggles = try parseAnswer(a, toggles, try parsed(a, "{\"question\":1,\"kind\":\"answer\",\"value\":[true,false]}"));
    try std.testing.expectEqualSlices(bool, &.{ true, false }, got_toggles.toggles);
    try std.testing.expectError(error.DoesNotFit, parseAnswer(a, toggles, try parsed(a, "{\"question\":1,\"kind\":\"answer\",\"value\":[true]}")));
    try std.testing.expectError(error.DoesNotFit, parseAnswer(a, toggles, try parsed(a, "{\"question\":1,\"kind\":\"answer\",\"value\":[true,1]}")));
    for ([_]Question{ yes_no, choose, text, toggles }) |q| {
        try std.testing.expectEqual(Answer.cancel, try parseAnswer(a, q, try parsed(a, "{\"question\":1,\"kind\":\"cancel\"}")));
    }
    try std.testing.expectError(error.DoesNotFit, parseAnswer(a, yes_no, try parsed(a, "{\"question\":1,\"kind\":\"answer\",\"value\":\"yes\"}")));
    try std.testing.expectError(error.DoesNotFit, parseAnswer(a, yes_no, try parsed(a, "{\"question\":1,\"kind\":\"answer\"}")));
}

test "how a task ended, in the log's words" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("logger.on ended: done", try endLine(a, "logger.on", null, false));
    try std.testing.expectEqualStrings("logger.on ended: done", try endLine(a, "logger.on", null, true));
    try std.testing.expectEqualStrings("logger.on ended: cancelled", try endLine(a, "logger.on", error.Aborted, false));
    try std.testing.expectEqualStrings("logger.on ended: stopped", try endLine(a, "logger.on", error.Interrupted, false));
    try std.testing.expectEqualStrings("logger.on ended: stopped", try endLine(a, "logger.on", error.Reported, true));
    try std.testing.expectEqualStrings("logger.on ended: stopped with an error (SiteBlocked)", try endLine(a, "logger.on", error.SiteBlocked, false));
    // A Stop that cancels a waiting question comes back as Aborted: stop wins.
    try std.testing.expectEqual(Outcome.stopped, outcomeOf(error.Aborted, true));
    try std.testing.expectEqualStrings("logger.on ended: stopped", try endLine(a, "logger.on", error.Aborted, true));
    try std.testing.expectEqual(Outcome.cancelled, outcomeOf(error.Aborted, false));
    try std.testing.expectEqual(Outcome.failed, outcomeOf(error.Reported, false));
}

/// Setup's words, as its row gives them.
const setup_ends: Ends = .{
    .done = "Setup complete",
    .failed = "Setup stopped with an error",
    .stopped = "Setup stopped",
    .cancelled = "Setup cancelled",
    .unchanged = "Nothing about your install was changed.",
    .carry_on = "Run Setup again to carry on.",
};

test "how a task's ending reads" {
    // Failed with a reason only: nothing changed, and it can be tried again.
    const blocked = ending(setup_ends, .failed, error.SiteBlocked, false, null);
    try std.testing.expectEqualStrings("Setup stopped with an error", blocked.heading);
    try std.testing.expectEqualStrings("Nothing about your install was changed.", blocked.unchanged.?);
    try std.testing.expectEqualStrings("Try again", blocked.again.?);
    try std.testing.expectEqualStrings("Back", blocked.back);
    try std.testing.expect(blocked.carry_on == null);
    try std.testing.expect(blocked.file == null);
    // The task explained itself: the engine can't say what is unchanged.
    try std.testing.expect(ending(setup_ends, .failed, error.Reported, false, null).unchanged == null);
    // After the task said it was changing things, never.
    try std.testing.expect(ending(setup_ends, .failed, error.SiteBlocked, true, null).unchanged == null);
    try std.testing.expect(ending(setup_ends, .stopped, error.Interrupted, true, null).unchanged == null);
    // A stop says how to carry on.
    const stopped = ending(setup_ends, .stopped, error.Interrupted, false, null);
    try std.testing.expectEqualStrings("Setup stopped", stopped.heading);
    try std.testing.expectEqualStrings("Nothing about your install was changed.", stopped.unchanged.?);
    try std.testing.expectEqualStrings("Run Setup again to carry on.", stopped.carry_on.?);
    try std.testing.expectEqualStrings("Try again", stopped.again.?);
    // Done has no Try again and nothing unchanged.
    const done = ending(setup_ends, .done, null, false, null);
    try std.testing.expectEqualStrings("Setup complete", done.heading);
    try std.testing.expect(done.again == null);
    try std.testing.expect(done.unchanged == null);
    // Cancelled: unchanged and Try again, no way to carry on.
    const cancelled = ending(setup_ends, .cancelled, error.Aborted, false, null);
    try std.testing.expectEqualStrings("Setup cancelled", cancelled.heading);
    try std.testing.expect(cancelled.unchanged != null);
    try std.testing.expect(cancelled.again != null);
    try std.testing.expect(cancelled.carry_on == null);
    // The offered file is only on a failure.
    try std.testing.expectEqualStrings("Open build log", ending(setup_ends, .failed, error.SiteBlocked, false, "Open build log").file.?);
    try std.testing.expect(ending(setup_ends, .stopped, error.Interrupted, false, "Open build log").file == null);
    // A row without a Try again button has none.
    var once = setup_ends;
    once.again = null;
    try std.testing.expect(ending(once, .failed, error.SiteBlocked, false, null).again == null);
}

test "Stop's words and the ending are in the snapshot JSON, one at a time" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const running = try json(a, .{ .id = 1, .name = "n", .label = "N", .title = "T", .screen = "s", .state = .running, .lines = &.{}, .progress = null, .question = null, .outcome = null });
    try std.testing.expect(std.mem.endsWith(u8, running, "\"outcome\":null,\"stop\":{\"button\":\"Stop\",\"question\":\"Stop this?\",\"note\":\"A download or build already under way finishes first, so stopping can take a little while.\",\"confirm\":\"Stop\",\"stopping\":\"Stopping after this step...\"},\"end\":null}"));
    const ended = try json(a, .{ .id = 1, .name = "n", .label = "N", .title = "T", .screen = "s", .state = .ended, .lines = &.{}, .progress = null, .question = null, .outcome = .failed, .ends = setup_ends, .err = error.SiteBlocked, .file_label = "Open build log" });
    try std.testing.expect(std.mem.endsWith(u8, ended, "\"outcome\":\"failed\",\"stop\":null,\"end\":{\"heading\":\"Setup stopped with an error\",\"unchanged\":\"Nothing about your install was changed.\",\"carry_on\":null,\"again\":\"Try again\",\"back\":\"Back\",\"file\":\"Open build log\"}}"));
}

test "Copy holds the title, each line and the ending" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = [_]Line{
        .{ .level = .info, .text = "Starting." },
        .{ .level = .warning, .text = "Careful." },
        .{ .level = .failure, .text = "It broke." },
    };
    const text = try copyText(a, .{ .id = 1, .name = "n", .label = "N", .title = "Setting up", .screen = "s", .state = .ended, .lines = &lines, .progress = null, .question = null, .outcome = .failed, .ends = setup_ends, .err = error.SiteBlocked });
    try std.testing.expectEqualStrings("Setting up\nStarting.\nWarning: Careful.\nError: It broke.\nSetup stopped with an error\nNothing about your install was changed.\n", text);
    // Not ended: no ending.
    const going = try copyText(a, .{ .id = 1, .name = "n", .label = "N", .title = "Setting up", .screen = "s", .state = .running, .lines = lines[0..1], .progress = null, .question = null, .outcome = null });
    try std.testing.expectEqualStrings("Setting up\nStarting.\n", going);
}

test "the menu's footer says what the task is doing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p: Progress = .{ .label = "Downloading", .done = 37, .total = 100, .unit = .bytes };
    try std.testing.expectEqualStrings("Update running \u{b7} 37%", try footer(a, "Update", p, false));
    try std.testing.expectEqualStrings("Update running", try footer(a, "Update", null, false));
    try std.testing.expectEqualStrings("Update running", try footer(a, "Update", .{ .label = "x", .done = 5, .total = 0, .unit = .items }, false));
    try std.testing.expectEqualStrings("Update needs an answer", try footer(a, "Update", p, true));
    try std.testing.expectEqualStrings("Update needs an answer", try footer(a, "Update", null, true));
}

test "progress reaches the page at most ten times a second" {
    try std.testing.expect(shouldPost(null, 0, true));
    try std.testing.expect(!shouldPost(0, 99, true));
    try std.testing.expect(shouldPost(0, 100, true));
    try std.testing.expect(shouldPost(0, 1, false));
}

test "a task snapshot is the JSON the page draws" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = [_]Line{.{ .level = .warning, .text = "Careful \"now\"" }};
    const text = try json(a, .{
        .id = 7,
        .name = "update",
        .label = "Update",
        .title = "Updating",
        .screen = "setup",
        .state = .asking,
        .lines = &lines,
        .progress = .{ .label = "Downloading", .done = 37, .total = 100, .unit = .bytes },
        .question = .{ .id = 1, .question = .{ .yes_no = .{ .label = "Keep it?", .default = false } } },
        .outcome = null,
    });
    try std.testing.expectEqualStrings(
        "{\"id\":7,\"name\":\"update\",\"label\":\"Update\",\"title\":\"Updating\",\"screen\":\"setup\",\"state\":\"asking\",\"step\":null," ++
            "\"lines\":[{\"level\":\"warning\",\"text\":\"Careful \\\"now\\\"\"}]," ++
            "\"progress\":{\"label\":\"Downloading\",\"done\":37,\"total\":100,\"unit\":\"bytes\",\"percent\":37,\"text\":\"37% \u{b7} 37 bytes of 100 bytes\"},\"waiting\":null," ++
            "\"question\":{\"id\":1,\"kind\":\"yes_no\",\"label\":\"Keep it?\",\"default\":false,\"before\":[]},\"outcome\":null,\"stop\":{\"button\":\"Stop\",\"question\":\"Stop this?\",\"note\":\"A download or build already under way finishes first, so stopping can take a little while.\",\"confirm\":\"Stop\",\"stopping\":\"Stopping after this step...\"},\"end\":null}",
        text,
    );

    // The other question kinds, no progress total, and an ended task.
    const choices = [_][]const u8{ "a", "b" };
    var items = [_]zift.ToggleItem{.{ .label = "Back up", .description = "", .checked = true }};
    const kinds = [_]Question{
        .{ .choose = .{ .label = "Which?", .choices = &choices, .default = 0 } },
        .{ .text = .{ .label = "Path", .default = null } },
        .{ .toggles = .{ .title = "Options", .items = &items } },
    };
    const expected = [_][]const u8{
        "{\"id\":2,\"kind\":\"choose\",\"label\":\"Which?\",\"choices\":[\"a\",\"b\"],\"default\":0,\"before\":[]}",
        "{\"id\":2,\"kind\":\"text\",\"label\":\"Path\",\"default\":null,\"before\":[]}",
        "{\"id\":2,\"kind\":\"toggles\",\"title\":\"Options\",\"items\":[{\"label\":\"Back up\",\"checked\":true}],\"before\":[]}",
    };
    for (kinds, expected) |q, want| {
        const got = try json(a, .{
            .id = 1,
            .name = "n",
            .label = "N",
            .title = "T",
            .screen = "s",
            .state = .running,
            .lines = &.{},
            .progress = null,
            .question = .{ .id = 2, .question = q },
            .outcome = null,
        });
        try std.testing.expect(std.mem.indexOf(u8, got, want) != null);
    }
    const ended = try json(a, .{
        .id = 1,
        .name = "n",
        .label = "N",
        .title = "T",
        .screen = "s",
        .state = .ended,
        .lines = &.{},
        .progress = .{ .label = "x", .done = 1, .total = 0, .unit = .items },
        .question = null,
        .outcome = .cancelled,
    });
    try std.testing.expectEqualStrings(
        "{\"id\":1,\"name\":\"n\",\"label\":\"N\",\"title\":\"T\",\"screen\":\"s\",\"state\":\"ended\",\"step\":null,\"lines\":[]," ++
            "\"progress\":{\"label\":\"x\",\"done\":1,\"total\":0,\"unit\":\"items\",\"text\":\"1\"},\"waiting\":null,\"question\":null,\"outcome\":\"cancelled\",\"stop\":null,\"end\":{\"heading\":\"Cancelled\",\"unchanged\":null,\"carry_on\":null,\"again\":\"Try again\",\"back\":\"Back\",\"file\":null}}",
        ended,
    );
}

test "a run task's state is in the snapshot JSON, and a plain task's has none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const playing = try json(a, .{
        .id = 1,
        .name = "play",
        .label = "Play",
        .title = "Play",
        .screen = "play",
        .state = .running,
        .run = .{ .phase = .stopped, .step = .game, .game = true, .logger = true, .live_on = false, .live = .coming_out, .since = 1790622930, .saved = true },
        .lines = &.{},
        .progress = null,
        .question = null,
        .outcome = null,
    });
    try std.testing.expect(std.mem.indexOf(u8, playing, "\"step\":null,\"run\":{\"phase\":\"stopped\",\"step\":\"game\",\"game\":true,\"logger\":true,\"live_on\":false,\"live\":\"coming_out\",\"since\":1790622930,\"saved\":true,\"language\":null,\"replaced\":null},\"lines\":[]") != null);
    const added: events.RunState = .{ .phase = .running, .step = .game, .game = true, .live_on = true, .live = .in, .language = .of("English") };
    const with_language = try json(a, .{
        .id = 1,
        .name = "play",
        .label = "Play",
        .title = "Play",
        .screen = "play",
        .state = .running,
        .run = added,
        .run_words = try runWords(a, added, &.{}, null),
        .lines = &.{},
        .progress = null,
        .question = null,
        .outcome = null,
    });
    try std.testing.expect(std.mem.indexOf(u8, with_language, "\"live\":\"in\",\"since\":null,\"saved\":null,\"language\":\"English\",\"replaced\":null,\"words\":{") != null);
    try std.testing.expect(std.mem.indexOf(u8, with_language, "\"live_off\":null,\"language\":{\"title\":\"You added English voices. They're silent until the game has the rest of them:\"," ++
        "\"steps\":[\"Click Kick below.\",\"Let the game download the rest on the title screen (once, 1 to 2 GB).\",\"Wait until live audio is back in, then log in.\"]," ++
        "\"tip\":\"Next time, switch the voice language on the title screen: no kick needed.\"},\"replaced\":null}") != null);
    const switched: events.RunState = .{ .phase = .running, .step = .game, .game = true, .live_on = true, .live = .in, .replaced = .of("Korean") };
    const with_replaced = try json(a, .{
        .id = 1,
        .name = "play",
        .label = "Play",
        .title = "Play",
        .screen = "play",
        .state = .running,
        .run = switched,
        .run_words = try runWords(a, switched, &.{}, null),
        .lines = &.{},
        .progress = null,
        .question = null,
        .outcome = null,
    });
    try std.testing.expect(std.mem.indexOf(u8, with_replaced, "\"live\":\"in\",\"since\":null,\"saved\":null,\"language\":null,\"replaced\":\"Korean\",\"words\":{") != null);
    try std.testing.expect(std.mem.indexOf(u8, with_replaced, "\"live_off\":null,\"language\":null,\"replaced\":{\"title\":\"The game put its own Korean voices over live audio's, because the voice language was switched in the game. They're silent until a kick:\"," ++
        "\"steps\":[\"Click Kick below.\",\"Wait until live audio is back in, then log in.\"]," ++
        "\"tip\":\"Next time, switch the voice language on the title screen: no kick needed.\"}}") != null);
    const plain = try jsonWith(a, null, null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "\"run\":") == null);
}

test "an ended run's reasons are its lines from the first failure on, or else its warnings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const failed = [_]Line{
        .{ .level = .info, .text = "Starting." },
        .{ .level = .warning, .text = "Careful." },
        .{ .level = .failure, .text = "Port 20501 is in use." },
        .{ .level = .info, .text = "Close that program, then try again." },
        .{ .level = .failure, .text = "Still broken." },
    };
    // From the first failure to the end: they say what to do next.
    try std.testing.expectEqualDeep(@as([]const Line, failed[2..]), try reasonsOf(a, &failed));
    // No failure: only the warnings.
    const warned = [_]Line{
        .{ .level = .info, .text = "Starting." },
        .{ .level = .warning, .text = "One." },
        .{ .level = .success, .text = "Ready." },
        .{ .level = .warning, .text = "Two." },
    };
    try std.testing.expectEqualDeep(@as([]const Line, &.{ warned[1], warned[3] }), try reasonsOf(a, &warned));
    try std.testing.expectEqual(@as(usize, 0), (try reasonsOf(a, warned[0..1])).len);
    try std.testing.expectEqual(@as(usize, 0), (try reasonsOf(a, &.{})).len);

    // In the JSON right after the lines, only when the snapshot has them.
    const ended = try json(a, .{
        .id = 1,
        .name = "play",
        .label = "Play",
        .title = "Play",
        .screen = "play",
        .state = .ended,
        .lines = failed[1..3],
        .reasons = failed[2..3],
        .progress = null,
        .question = null,
        .outcome = .failed,
    });
    try std.testing.expect(std.mem.indexOf(u8, ended, "\"lines\":[{\"level\":\"warning\",\"text\":\"Careful.\"},{\"level\":\"failure\",\"text\":\"Port 20501 is in use.\"}]," ++
        "\"reasons\":[{\"level\":\"failure\",\"text\":\"Port 20501 is in use.\"}],\"progress\":null") != null);
    try std.testing.expect(std.mem.indexOf(u8, try jsonWith(a, null, null), "\"reasons\"") == null);
}

/// A running task's snapshot with only `question` or `progress` set, as JSON.
fn jsonWith(a: std.mem.Allocator, question: ?Question, progress: ?Progress) ![]const u8 {
    return json(a, .{
        .id = 1,
        .name = "n",
        .label = "N",
        .title = "T",
        .screen = "s",
        .state = .running,
        .lines = &.{},
        .progress = progress,
        .question = if (question) |q| .{ .id = 3, .question = q } else null,
        .outcome = null,
    });
}

test "a question carries its notes only when it has them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const q: Question = .{ .choose = .{ .label = "Which?", .choices = &.{ "a", "b" }, .default = 0 } };
    const text = try json(a, .{
        .id = 1,
        .name = "n",
        .label = "N",
        .title = "T",
        .screen = "s",
        .state = .running,
        .step = .game,
        .lines = &.{},
        .progress = null,
        .question = .{ .id = 3, .question = q, .notes = .{ .question = "Hi", .choices = &.{ "x", null } } },
        .outcome = null,
    });
    try std.testing.expect(std.mem.indexOf(u8, text, "\"state\":\"running\",\"step\":\"game\",\"lines\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"default\":0,\"note\":\"Hi\",\"choice_notes\":[\"x\",null],\"before\":[]}") != null);
}

test "a file or folder question tells the page which, and a plain one doesn't" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // As setup.archive_hint and setup.folder_hint say it.
    const file: Question = .{ .text = .{ .label = "Archive", .default = null, .path = .{ .kind = .file, .types = &.{ ".zip", ".tar.zst" } } } };
    const folder: Question = .{ .text = .{ .label = "Folder", .default = "D:\\game", .path = .{ .kind = .folder } } };
    const plain: Question = .{ .text = .{ .label = "Name", .default = null } };
    try std.testing.expect(std.mem.indexOf(u8, try jsonWith(a, file, null), "\"question\":{\"id\":3,\"kind\":\"text\",\"label\":\"Archive\",\"default\":null," ++
        "\"path\":\"file\",\"types\":[\".zip\",\".tar.zst\"],\"before\":[]}") != null);
    try std.testing.expect(std.mem.indexOf(u8, try jsonWith(a, folder, null), "\"question\":{\"id\":3,\"kind\":\"text\",\"label\":\"Folder\",\"default\":\"D:\\\\game\"," ++
        "\"path\":\"folder\",\"before\":[]}") != null);
    const plain_json = try jsonWith(a, plain, null);
    try std.testing.expect(std.mem.indexOf(u8, plain_json, "\"question\":{\"id\":3,\"kind\":\"text\",\"label\":\"Name\",\"default\":null,\"before\":[]}") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain_json, "\"path\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain_json, "\"types\"") == null);
    // A path question's answer is typed text, as any text question's is.
    const got = try parseAnswer(a, file, try parsed(a, "{\"question\":3,\"kind\":\"answer\",\"value\":\"D:\\\\client.zip\"}"));
    try std.testing.expectEqualStrings("D:\\client.zip", got.text);
    try std.testing.expectError(error.DoesNotFit, parseAnswer(a, folder, try parsed(a, "{\"question\":3,\"kind\":\"answer\",\"value\":1}")));
}

test "Zift's numbers become the task's progress" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Bytes when Zift counts them, with its files alongside.
    const applying = fromZift(.{ .label = "Applying", .done_bytes = 1_560, .total_bytes = 4_210, .done_files = 5_254, .total_files = 14_200, .ended = false });
    try std.testing.expectEqualDeep(Progress{ .label = "Applying", .done = 1_560, .total = 4_210, .unit = .bytes, .files = .{ .done = 5_254, .total = 14_200 } }, applying);
    try std.testing.expect(std.mem.indexOf(u8, try jsonWith(a, null, applying), "\"progress\":{\"label\":\"Applying\",\"done\":1560,\"total\":4210,\"unit\":\"bytes\"," ++
        "\"percent\":37,\"files\":{\"done\":5254,\"total\":14200},\"text\":\"37% \u{b7} 2 KB of 4 KB \u{b7} 5,254 of 14,200 files\"}") != null);
    // Bytes with no files counted: no files.
    try std.testing.expectEqualDeep(Progress{ .label = "Verifying", .done = 10, .total = 20, .unit = .bytes, .files = null }, fromZift(.{ .label = "Verifying", .done_bytes = 10, .total_bytes = 20, .done_files = 0, .total_files = 0, .ended = false }));
    // Files only: files as items.
    try std.testing.expectEqualDeep(Progress{ .label = "Checking", .done = 4, .total = 10, .unit = .items, .files = null }, fromZift(.{ .label = "Checking", .done_bytes = 0, .total_bytes = 0, .done_files = 4, .total_files = 10, .ended = false }));
    // No totals yet: bytes with no total, so no percent.
    const unpacking = fromZift(.{ .label = "Unpacking", .done_bytes = 700, .total_bytes = 0, .done_files = 0, .total_files = 0, .ended = false });
    try std.testing.expectEqualDeep(Progress{ .label = "Unpacking", .done = 700, .total = 0, .unit = .bytes, .files = null }, unpacking);
    try std.testing.expect(std.mem.indexOf(u8, try jsonWith(a, null, unpacking), "\"progress\":{\"label\":\"Unpacking\",\"done\":700,\"total\":0,\"unit\":\"bytes\",\"text\":\"700 bytes\"}") != null);
    // A count that passed its total (a raw "4.3 GB of 4.21 GB") never reaches the page.
    try std.testing.expectEqualDeep(
        Progress{ .label = "Applying", .done = 4_210, .total = 4_210, .unit = .bytes, .files = .{ .done = 10, .total = 10 } },
        fromZift(.{ .label = "Applying", .done_bytes = 4_300, .total_bytes = 4_210, .done_files = 11, .total_files = 10, .ended = false }),
    );
    try std.testing.expectEqualDeep(
        Progress{ .label = "Checking", .done = 10, .total = 10, .unit = .items, .files = null },
        fromZift(.{ .label = "Checking", .done_bytes = 0, .total_bytes = 0, .done_files = 12, .total_files = 10, .ended = false }),
    );
}

test "Zift's step becomes the progress's step" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const with_step = fromZift(.{
        .label = "Applying",
        .done_bytes = 10,
        .total_bytes = 100,
        .done_files = 0,
        .total_files = 0,
        .ended = false,
        .step = .{ .label = "Verifying", .done_bytes = 300, .total_bytes = 1000, .done_files = 1, .total_files = 4 },
    });
    try std.testing.expectEqualDeep(Step{ .label = "Verifying", .done = 300, .total = 1000, .unit = .bytes }, with_step.step.?);
    try std.testing.expect(std.mem.indexOf(u8, try jsonWith(a, null, with_step), "\"step\":{\"label\":\"Verifying\",\"done\":300,\"total\":1000,\"unit\":\"bytes\",\"percent\":30,\"text\":\"30% \u{b7} 300 bytes of 1 KB\"}") != null);
    // Files only: items, clamped like the rest. Nothing known: bytes with no total, no percent.
    const counted = fromZift(.{
        .label = "Applying",
        .done_bytes = 0,
        .total_bytes = 0,
        .done_files = 0,
        .total_files = 0,
        .ended = false,
        .step = .{ .label = "Checking files", .done_bytes = 0, .total_bytes = 0, .done_files = 5, .total_files = 4 },
    });
    try std.testing.expectEqualDeep(Step{ .label = "Checking files", .done = 4, .total = 4, .unit = .items }, counted.step.?);
    const unknown = fromZift(.{
        .label = "Applying",
        .done_bytes = 0,
        .total_bytes = 0,
        .done_files = 0,
        .total_files = 0,
        .ended = false,
        .step = .{ .label = "Syncing", .done_bytes = 7, .total_bytes = 0, .done_files = 0, .total_files = 0 },
    });
    try std.testing.expectEqualDeep(Step{ .label = "Syncing", .done = 7, .total = 0, .unit = .bytes }, unknown.step.?);
    try std.testing.expect(std.mem.indexOf(u8, try jsonWith(a, null, unknown), "\"step\":{\"label\":\"Syncing\",\"done\":7,\"total\":0,\"unit\":\"bytes\",\"text\":\"7 bytes\"}") != null);
    // No step, no key.
    const plain = fromZift(.{ .label = "Applying", .done_bytes = 10, .total_bytes = 100, .done_files = 0, .total_files = 0, .ended = false });
    try std.testing.expect(plain.step == null);
    try std.testing.expect(std.mem.indexOf(u8, try jsonWith(a, null, plain), "\"step\":{") == null);
}

test "sizes and counts are written as the window shows them" {
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("512 bytes", sizeText(&buffer, 512));
    try std.testing.expectEqualStrings("46 KB", sizeText(&buffer, 46_000));
    try std.testing.expectEqualStrings("97 MB", sizeText(&buffer, 97_400_000));
    try std.testing.expectEqualStrings("1.56 GB", sizeText(&buffer, 1_560_000_000));
    try std.testing.expectEqualStrings("14,200", grouped(&buffer, 14_200));
    try std.testing.expectEqualStrings("999", grouped(&buffer, 999));
    try std.testing.expectEqualStrings("1,234,567", grouped(&buffer, 1_234_567));
}

test "progress words: sizes, counts, files and speed" {
    const a = std.testing.allocator;
    const applying = try progressText(a, .{ .label = "Applying", .done = 1_560_000_000, .total = 4_210_000_000, .unit = .bytes, .files = .{ .done = 5_254, .total = 14_200 } }, 312_000_000);
    defer a.free(applying);
    try std.testing.expectEqualStrings("37% \u{b7} 1.56 GB of 4.21 GB \u{b7} 5,254 of 14,200 files \u{b7} 312 MB/s", applying);
    const items = try progressText(a, .{ .label = "Checking", .done = 3, .total = 20, .unit = .items }, null);
    defer a.free(items);
    try std.testing.expectEqualStrings("15% \u{b7} 3 of 20", items);
    const unknown = try progressText(a, .{ .label = "Unpacking", .done = 41_800_000, .total = 0, .unit = .bytes }, 5_200_000);
    defer a.free(unknown);
    try std.testing.expectEqualStrings("42 MB \u{b7} 5 MB/s", unknown);
    const nothing = try progressText(a, .{ .label = "Starting", .done = 0, .total = 0, .unit = .bytes }, null);
    defer a.free(nothing);
    try std.testing.expectEqualStrings("", nothing);
}

test "a quiet task says how long it has been working" {
    const a = std.testing.allocator;
    const cases = [_]struct { u64, []const u8 }{
        .{ 8, "8 s so far" },
        .{ 125, "2 min 5 s so far" },
        .{ 3725, "1 h 2 min so far" },
    };
    for (cases) |case| {
        const said = try soFar(a, case[0]);
        defer a.free(said);
        try std.testing.expectEqualStrings(case[1], said);
    }
}

test "speed is worked out over the last few seconds" {
    var speed: Speed = .{};
    speed.add(0, 0);
    speed.add(500, 500_000);
    try std.testing.expectEqual(@as(?u64, null), speed.perSecond(500));
    speed.add(1000, 1_000_000);
    try std.testing.expectEqual(@as(?u64, 1_000_000), speed.perSecond(1000));
    // Only the newest 3 seconds count: from the 1000 ms sample.
    speed.add(5000, 2_000_000);
    try std.testing.expectEqual(@as(?u64, 250_000), speed.perSecond(5000));
    // Stalled: nothing for more than 3 seconds.
    try std.testing.expectEqual(@as(?u64, null), speed.perSecond(8_100));
    // A count that falls (a new file) starts over.
    speed.add(9000, 10);
    try std.testing.expectEqual(@as(?u64, null), speed.perSecond(9000));
    speed.add(10_000, 1_000_010);
    try std.testing.expectEqual(@as(?u64, 1_000_000), speed.perSecond(10_000));
    // A clock that goes backwards adds nothing and breaks nothing.
    speed.add(4_000, 5_000_000);
    try std.testing.expectEqual(@as(?u64, 1_000_000), speed.perSecond(10_000));
    try std.testing.expectEqual(@as(?u64, 1_000_000), speed.perSecond(3_000));
    // Many quick samples never overflow the window.
    var busy: Speed = .{};
    var ms: i64 = 0;
    while (ms < 20_000) : (ms += 1) busy.add(ms, @intCast(ms * 1_000));
    try std.testing.expectEqual(@as(?u64, 1_000_000), busy.perSecond(20_000));
}

test "the servers card says each phase in the mock-up's words" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const eql = std.testing.expectEqualStrings;
    const at_21_02: log.Time = .{ .hour = 21, .minute = 2 };

    // Starting: each reported step, all done but the last; Stop is the button.
    const starting = try runWords(a, .{ .phase = .starting, .step = .servers }, &.{ .checking, .filing, .servers }, null);
    try eql("Starting", starting.state);
    try std.testing.expect(starting.note == null);
    try std.testing.expectEqual(@as(usize, 3), starting.steps.len);
    try eql("The game and the patch are ready.", starting.steps[0].text);
    try std.testing.expect(starting.steps[0].done);
    try eql("Last session's battles are filed.", starting.steps[1].text);
    try std.testing.expect(starting.steps[1].done);
    try eql("The servers are ready.", starting.steps[2].text);
    try std.testing.expect(!starting.steps[2].done);
    try std.testing.expectEqual(Button.stop, starting.button.?);
    // Upstream never reports filing.
    const upstream = try runWords(a, .{ .phase = .starting, .step = .servers }, &.{ .checking, .servers }, null);
    try std.testing.expectEqual(@as(usize, 2), upstream.steps.len);
    // The game's step says what Windows will ask.
    const game = try runWords(a, .{ .phase = .starting, .step = .game }, &.{ .checking, .servers, .game }, null);
    try eql("Starting the game.", game.steps[2].text);
    try eql("Windows will ask for permission: remielle.exe needs administrator rights to start the game with the patch.", game.steps[2].under.?);
    // Kaysanrooms starts the game with its own launcher.
    const kaysan = try runWords(a, .{ .phase = .starting, .step = .game, .launcher = sourcetable.of(.kaysanrooms).launcher }, &.{ .checking, .servers, .game }, null);
    try eql("Windows will ask for permission: kaysan.exe needs administrator rights to start the game with the patch.", kaysan.steps[2].under.?);
    try std.testing.expect(game.steps[0].under == null);
    try std.testing.expect(starting.live == null);
    // Kick and Live audio are off while it starts, in the words the engine refuses them with.
    try eql("The servers are still starting.", starting.kick_off.?);
    try eql("The servers are still starting.", starting.live_off.?);

    // Running, with the time the servers got ready; the question state words the same.
    const running = try runWords(a, .{ .phase = .running, .step = .game, .game = true }, &.{}, at_21_02);
    try eql("Running since 21:02", running.state);
    try eql("\u{b7} the game is running", running.note.?);
    try std.testing.expectEqual(@as(usize, 0), running.steps.len);
    try std.testing.expectEqual(Button.stop_servers, running.button.?);
    const asking = try runWords(a, .{ .phase = .confirm_stop, .game = true }, &.{}, at_21_02);
    try eql("Running since 21:02", asking.state);
    try eql("\u{b7} the game is running", asking.note.?);
    try std.testing.expect(asking.button == null);
    try eql("Running", (try runWords(a, .{ .phase = .running }, &.{}, null)).state);
    try eql("Running since 09:05", (try runWords(a, .{ .phase = .running }, &.{}, .{ .hour = 9, .minute = 5 })).state);
    // Running, or asking: Kick and Live audio work.
    try std.testing.expect(running.kick_off == null and running.live_off == null);
    try std.testing.expect(asking.kick_off == null and asking.live_off == null);

    // Stopping: nobody left to kick; Live audio is a saved choice again.
    const stopping = try runWords(a, .{ .phase = .stopping }, &.{}, at_21_02);
    try eql("Saving and stopping\u{2026}", stopping.state);
    try std.testing.expect(stopping.note == null and stopping.button == null);
    try eql("Start the servers to kick a player.", stopping.kick_off.?);
    try std.testing.expect(stopping.live_off == null);

    // Stopped: the note follows `saved`; Start is the button.
    const saved = try runWords(a, .{ .phase = .stopped, .saved = true }, &.{}, null);
    try eql("Stopped", saved.state);
    try eql("Changes are saved. You can safely close the game now.", saved.note.?);
    try std.testing.expectEqual(Button.start, saved.button.?);
    const unsaved = try runWords(a, .{ .phase = .stopped, .saved = false }, &.{}, null);
    try eql("Not every change could be saved. The Activity says why.", unsaved.note.?);
    try std.testing.expect((try runWords(a, .{ .phase = .stopped }, &.{}, null)).note == null);
    // Stopped while `run` waits for the game to close to put the beta's audio back: the wait is
    // said, and its button leaves the audio for the next command.
    const leaving = try runWords(a, .{ .phase = .stopped, .saved = true, .live = .coming_out }, &.{}, null);
    try eql("Stopped", leaving.state);
    try eql("Waiting for the game to close, to put the beta's audio back.", leaving.note.?);
    try std.testing.expectEqual(Button.leave, leaving.button.?);
    // Stopped, the wait included: as while stopping.
    for ([_]RunWords{ saved, unsaved, leaving }) |stopped| {
        try eql("Start the servers to kick a player.", stopped.kick_off.?);
        try std.testing.expect(stopped.live_off == null);
    }
    // Once the audio is back (or left in), the stopped card again.
    const back = try runWords(a, .{ .phase = .stopped, .saved = true, .live = .no }, &.{}, null);
    try eql("Changes are saved. You can safely close the game now.", back.note.?);
    try std.testing.expectEqual(Button.start, back.button.?);
    try std.testing.expectEqual(Button.start, (try runWords(a, .{ .phase = .stopped, .saved = true, .live = .in }, &.{}, null)).button.?);

    // Live audio and the logger.
    const waiting = try runWords(a, .{ .phase = .running, .live = .waiting }, &.{}, null);
    try eql("Live audio goes in after the game's next file check.", waiting.live.?);
    try std.testing.expect((try runWords(a, .{ .phase = .running, .live = .in }, &.{}, null)).live == null);
    try std.testing.expect((try runWords(a, .{ .phase = .stopped, .live = .waiting }, &.{}, null)).live == null);
    const logging = try runWords(a, .{ .phase = .running, .logger = true }, &.{}, null);
    try eql("The combat logger is active.", logging.logger.?);
    try std.testing.expect((try runWords(a, .{ .phase = .starting, .logger = true }, &.{.checking}, null)).logger != null);
    try std.testing.expect((try runWords(a, .{ .phase = .stopped, .logger = true }, &.{}, null)).logger == null);
    try std.testing.expect((try runWords(a, .{ .phase = .running }, &.{}, null)).logger == null);
    for ([_]events.RunState.Phase{ .starting, .running }) |phase| {
        try eql("The combat logger can't make its files without Node.js. Setup can download it.", (try runWords(a, .{ .phase = phase, .logger = true, .node_missing = true }, &.{.checking}, null)).logger.?);
        try eql("The combat logger is active.", (try runWords(a, .{ .phase = phase, .logger = true }, &.{.checking}, null)).logger.?);
    }
    try std.testing.expect((try runWords(a, .{ .phase = .stopped, .logger = true, .node_missing = true }, &.{}, null)).logger == null);
}

test "the banner says what to do after a voice language was added, while it runs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const eql = std.testing.expectEqualStrings;
    // Through the kick (waiting), and while the stop question is asked.
    const shown = [_]events.RunState{
        .{ .phase = .running, .game = true, .live = .in, .language = .of("Japanese") },
        .{ .phase = .running, .game = true, .live = .waiting, .language = .of("Japanese") },
        .{ .phase = .confirm_stop, .game = true, .live = .in, .language = .of("Japanese") },
    };
    for (shown) |state| {
        const words = try runWords(a, state, &.{}, null);
        const language = words.language orelse return error.NoLanguageWords;
        try eql("You added Japanese voices. They're silent until the game has the rest of them:", language.title);
        try std.testing.expectEqual(@as(usize, 3), language.steps.len);
        // The banner is above the servers card, and its Kick.
        try eql("Click Kick below.", language.steps[0]);
        try eql("Let the game download the rest on the title screen (once, 1 to 2 GB).", language.steps[1]);
        try eql("Wait until live audio is back in, then log in.", language.steps[2]);
        try eql("Next time, switch the voice language on the title screen: no kick needed.", language.tip);
        try std.testing.expect(words.replaced == null);
    }
    try std.testing.expect((try runWords(a, .{ .phase = .running, .game = true, .live = .in }, &.{}, null)).language == null);
    for ([_]events.RunState.Phase{ .starting, .stopping, .stopped }) |phase| {
        try std.testing.expect((try runWords(a, .{ .phase = phase, .language = .of("Japanese") }, &.{}, null)).language == null);
    }
}

test "the banner says what to do after voices were switched in the game, while it runs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const eql = std.testing.expectEqualStrings;
    const shown = [_]events.RunState{
        .{ .phase = .running, .game = true, .live = .in, .replaced = .of("Japanese") },
        .{ .phase = .running, .game = true, .live = .waiting, .replaced = .of("Japanese") },
        .{ .phase = .confirm_stop, .game = true, .live = .in, .replaced = .of("Japanese") },
    };
    for (shown) |state| {
        const words = try runWords(a, state, &.{}, null);
        const replaced = words.replaced orelse return error.NoReplacedWords;
        try eql("The game put its own Japanese voices over live audio's, because the voice language was switched in the game. They're silent until a kick:", replaced.title);
        try std.testing.expectEqual(@as(usize, 2), replaced.steps.len);
        try eql("Click Kick below.", replaced.steps[0]);
        try eql("Wait until live audio is back in, then log in.", replaced.steps[1]);
        try eql("Next time, switch the voice language on the title screen: no kick needed.", replaced.tip);
        try std.testing.expect(words.language == null);
    }
    try std.testing.expect((try runWords(a, .{ .phase = .running, .game = true, .live = .in }, &.{}, null)).replaced == null);
    for ([_]events.RunState.Phase{ .starting, .stopping, .stopped }) |phase| {
        try std.testing.expect((try runWords(a, .{ .phase = phase, .replaced = .of("Japanese") }, &.{}, null)).replaced == null);
    }
}
