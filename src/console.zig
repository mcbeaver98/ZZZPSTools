//! The CLI's side of `Events`: messages and progress on the console, and questions
//! asked the same way Zift's own CLI asks them.

const std = @import("std");
const zift = @import("zift");
const events_mod = @import("events.zig");
const words = @import("words.zig");
const Events = events_mod.Events;
const Level = events_mod.Level;
const log_mod = @import("log.zig");
const Log = log_mod.Log;

pub const Console = struct {
    out: *std.Io.Writer,
    mode: std.Io.Terminal.Mode,
    /// The console is a real window, so progress can redraw one line.
    live: bool,
    terminal: zift.TerminalPrompter,
    progress_open: bool = false,
    progress_label: []const u8 = "",
    /// Where every message, detail, question and Zift line is also written (spec 4.4).
    log: ?*Log = null,
    asking: Asking = undefined,
    zift_tee: ZiftLines = undefined,

    /// `allocator` keeps typed answers; use the process arena.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, file: std.Io.File, out: *std.Io.Writer, no_color: bool) Console {
        return .{
            .out = out,
            .mode = std.Io.Terminal.Mode.detect(io, file, no_color, false) catch .no_color,
            .live = file.isTty(io) catch false,
            .terminal = .{ .allocator = allocator, .io = io, .out = out },
        };
    }

    pub fn events(self: *Console) Events {
        self.asking = .{ .inner = self.terminal.prompter(), .log = self.log };
        if (self.log) |log| self.zift_tee = .{ .out = self.out, .sink = .{ .context = log, .line = logZiftLine } };
        return .{
            .context = self,
            .vtable = &vtable,
            .prompter = self.asking.prompter(),
            .zift_out = if (self.log != null) &self.zift_tee.writer else self.out,
        };
    }

    /// A finished Zift line goes to the log as `[zift]`.
    fn logZiftLine(context: *anyopaque, text: []const u8) void {
        const log: *Log = @ptrCast(@alignCast(context));
        log.line("zift", text);
    }

    const vtable: Events.VTable = .{ .message = message, .progress = progress, .progressDone = progressDone, .detail = detail, .startFreshLog = startFreshLog };

    fn detail(context: ?*anyopaque, text: []const u8) void {
        const self = from(context);
        if (self.log) |log| {
            self.settleLog();
            log.line("detail", text);
        }
    }

    fn startFreshLog(context: ?*anyopaque) void {
        if (from(context).log) |log| log.startFresh();
    }

    fn from(context: ?*anyopaque) *Console {
        return @ptrCast(@alignCast(context.?));
    }

    fn message(context: ?*anyopaque, level: Level, text: []const u8) void {
        const self = from(context);
        self.endProgress();
        self.write(level, text) catch {};
        if (self.log) |log| {
            self.settleLog();
            log.line(@tagName(level), text);
        }
    }

    fn write(self: *Console, level: Level, text: []const u8) !void {
        var terminal: std.Io.Terminal = .{ .writer = self.out, .mode = self.mode };
        switch (level) {
            .info => {},
            .success => try terminal.setColor(.green),
            .warning => {
                try terminal.setColor(.yellow);
                try self.out.writeAll("Warning:");
                try terminal.setColor(.reset);
                try self.out.writeByte(' ');
            },
            .failure => {
                try terminal.setColor(.red);
                try self.out.writeAll("Error:");
                try terminal.setColor(.reset);
                try self.out.writeByte(' ');
            },
        }
        try self.out.writeAll(text);
        if (level == .success) try terminal.setColor(.reset);
        try self.out.writeByte('\n');
        try self.out.flush();
    }

    fn progress(context: ?*anyopaque, label: []const u8, done: u64, total: u64, unit: events_mod.Unit) void {
        const self = from(context);
        self.drawProgress(label, done, total, unit) catch {};
    }

    fn drawProgress(self: *Console, label: []const u8, done: u64, total: u64, unit: events_mod.Unit) !void {
        if (!self.live) {
            if (!std.mem.eql(u8, self.progress_label, label)) try self.out.print("{s}...\n", .{label});
            self.progress_label = label;
            return self.out.flush();
        }
        var done_buffer: [32]u8 = undefined;
        var total_buffer: [32]u8 = undefined;
        try self.out.writeByte('\r');
        switch (unit) {
            .bytes => if (total != 0)
                try self.out.print("{s}: {s} of {s}   ", .{ label, words.size(&done_buffer, done), words.size(&total_buffer, total) })
            else
                try self.out.print("{s}: {s}   ", .{ label, words.size(&done_buffer, done) }),
            .items => if (total != 0)
                try self.out.print("{s}: {d} of {d}   ", .{ label, done, total })
            else
                try self.out.print("{s}: {d}   ", .{ label, done }),
        }
        self.progress_open = true;
        try self.out.flush();
    }

    fn progressDone(context: ?*anyopaque) void {
        from(context).endProgress();
    }

    fn endProgress(self: *Console) void {
        self.progress_label = "";
        if (!self.progress_open) return;
        self.progress_open = false;
        self.out.writeByte('\n') catch {};
    }

    /// Shows what's still in the buffer when the command ends: Zift writes its last lines
    /// without flushing them, and an open progress line still needs its line ending.
    /// Writes Zift's last finished line to the log, so it comes before whatever follows.
    pub fn settleLog(self: *Console) void {
        if (self.log != null) self.zift_tee.release();
    }

    pub fn finish(self: *Console) void {
        self.endProgress();
        self.out.flush() catch {};
    }
};

/// Asks through `inner`, and writes each question with the answer picked to the log.
const Asking = struct {
    inner: zift.Prompter,
    log: ?*Log,

    fn prompter(self: *Asking) zift.Prompter {
        return .{ .context = self, .vtable = &vtable };
    }

    const vtable: zift.Prompter.VTable = .{ .yesNo = yesNo, .choose = choose, .text = text, .toggles = toggles };

    fn from(context: ?*anyopaque) *Asking {
        return @ptrCast(@alignCast(context.?));
    }

    fn record(self: *Asking, label: []const u8, answer: []const u8) void {
        const log = self.log orelse return;
        var buffer: [4096]u8 = undefined;
        log.line("question", questionLine(&buffer, label, answer));
    }

    fn yesNo(context: ?*anyopaque, label: []const u8, default: bool) anyerror!bool {
        const self = from(context);
        const answer = try self.inner.yesNo(label, default);
        self.record(label, if (answer) "yes" else "no");
        return answer;
    }

    fn choose(context: ?*anyopaque, label: []const u8, choices: []const []const u8, default: usize) anyerror!usize {
        const self = from(context);
        const picked = try self.inner.choose(label, choices, default);
        self.record(label, choices[picked]);
        return picked;
    }

    fn text(context: ?*anyopaque, label: []const u8, default: ?[]const u8) anyerror![]const u8 {
        const self = from(context);
        const answer = try self.inner.text(label, default);
        self.record(label, answer);
        return answer;
    }

    fn toggles(context: ?*anyopaque, title: []const u8, items: []zift.ToggleItem) anyerror!void {
        const self = from(context);
        try self.inner.toggles(title, items);
        var buffer: [4096]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        togglesSummary(&w, items);
        self.record(title, w.buffered());
    }
};

/// A question and the answer picked, as the log writes it: `<label> -> <answer>`. The
/// window's log writes its questions the same way. Just the label when it doesn't fit `buffer`.
pub fn questionLine(buffer: []u8, label: []const u8, answer: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer, "{s} -> {s}", .{ label, answer }) catch label;
}

/// The answer to a toggles question, as the log writes it: `Back up: on, Verify: off`.
/// What doesn't fit in `w` is left out.
pub fn togglesSummary(w: *std.Io.Writer, items: []const zift.ToggleItem) void {
    for (items, 0..) |item, i| {
        if (i != 0) w.writeAll(", ") catch {};
        w.print("{s}: {s}", .{ item.label, if (item.checked) "on" else "off" }) catch {};
    }
}

/// Zift's text: everything goes to `out` (the console, or nowhere) as before, and each
/// finished line to `sink`; the console's sink writes it to the log as `[zift]` (spec 4.4).
/// Zift draws live progress by redrawing rows: `\r`, erase codes,
/// and a cursor move back up for its two-row display, every 100 ms. The sink gets only what
/// stays on screen:
/// - colour and cursor codes are left out;
/// - a line redrawn with `\r` keeps only its last drawing;
/// - a finished line is held back, and dropped if the cursor goes back up to redraw it.
/// The held line is passed on at Zift's next flush or finished line, or by `release`.
pub const ZiftLines = struct {
    out: ?*std.Io.Writer,
    sink: Sink,
    line: [1024]u8 = undefined,
    len: usize = 0,
    /// The last finished line, until it's clear nothing redraws it.
    held: [1024]u8 = undefined,
    held_len: usize = 0,
    holding: bool = false,
    /// The last byte was `\r`: a `\n` next ends the line; anything else redraws it.
    after_return: bool = false,
    /// Inside an escape code: after `ESC`, or inside `ESC [` … up to its final byte.
    escape: enum { none, start, csi } = .none,
    writer: std.Io.Writer = .{ .vtable = &tee_vtable, .buffer = &.{} },

    /// Where finished lines go.
    pub const Sink = struct {
        context: *anyopaque,
        line: *const fn (context: *anyopaque, text: []const u8) void,
    };

    const tee_vtable: std.Io.Writer.VTable = .{ .drain = drain, .flush = flush };

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *ZiftLines = @fieldParentPtr("writer", w);
        var written: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try self.pass(bytes);
            written += bytes.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| try self.pass(last);
        return written + last.len * splat;
    }

    fn flush(w: *std.Io.Writer) std.Io.Writer.Error!void {
        const self: *ZiftLines = @fieldParentPtr("writer", w);
        // Zift flushes after each drawing, once any move back up has been written.
        self.release();
        if (self.out) |out| try out.flush();
    }

    fn pass(self: *ZiftLines, bytes: []const u8) std.Io.Writer.Error!void {
        if (self.out) |out| try out.writeAll(bytes);
        for (bytes) |byte| self.take(byte);
    }

    fn take(self: *ZiftLines, byte: u8) void {
        switch (self.escape) {
            .start => {
                self.escape = if (byte == '[') .csi else .none;
                return;
            },
            .csi => {
                // Parameters and intermediate bytes come before the final byte (0x40-0x7e).
                if (byte < 0x40 or byte > 0x7e) return;
                self.escape = .none;
                switch (byte) {
                    // The cursor goes back up: the rows it passes are drawn again.
                    'A' => {
                        self.holding = false;
                        self.len = 0;
                    },
                    // The line, or the screen from here down, is erased.
                    'J', 'K' => self.len = 0,
                    else => {},
                }
                return;
            },
            .none => {},
        }
        switch (byte) {
            0x1b => self.escape = .start,
            '\r' => self.after_return = true,
            '\n' => {
                self.release();
                if (self.len != 0) {
                    @memcpy(self.held[0..self.len], self.line[0..self.len]);
                    self.held_len = self.len;
                    self.holding = true;
                }
                self.len = 0;
                self.after_return = false;
            },
            else => {
                if (self.after_return) {
                    self.len = 0;
                    self.after_return = false;
                }
                if (self.len < self.line.len) {
                    self.line[self.len] = byte;
                    self.len += 1;
                }
            },
        }
    }

    /// Writes the held line to the log.
    pub fn release(self: *ZiftLines) void {
        if (!self.holding) return;
        self.holding = false;
        self.sink.line(self.sink.context, self.held[0..self.held_len]);
    }
};

const Collected = struct {
    gpa: std.mem.Allocator,
    lines: std.ArrayList([]u8) = .empty,

    fn take(context: *anyopaque, text: []const u8) void {
        const self: *Collected = @ptrCast(@alignCast(context));
        const copy = self.gpa.dupe(u8, text) catch return;
        self.lines.append(self.gpa, copy) catch self.gpa.free(copy);
    }

    fn sink(self: *Collected) ZiftLines.Sink {
        return .{ .context = self, .line = take };
    }

    fn deinit(self: *Collected) void {
        for (self.lines.items) |line| self.gpa.free(line);
        self.lines.deinit(self.gpa);
    }
};

test "Zift's finished lines reach a front end with no console" {
    var got: Collected = .{ .gpa = std.testing.allocator };
    defer got.deinit();
    var lines: ZiftLines = .{ .out = null, .sink = got.sink() };
    try lines.writer.writeAll("Applying 10%\rApplying 100%\nComplete!\n");
    try lines.writer.flush();
    try std.testing.expectEqual(@as(usize, 2), got.lines.items.len);
    try std.testing.expectEqualStrings("Applying 100%", got.lines.items[0]);
    try std.testing.expectEqualStrings("Complete!", got.lines.items[1]);

    var again: Collected = .{ .gpa = std.testing.allocator };
    defer again.deinit();
    var redrawn: ZiftLines = .{ .out = null, .sink = again.sink() };
    try redrawn.writer.writeAll("Row one\n\x1b[1ARow one again\n");
    try redrawn.writer.flush();
    try std.testing.expectEqual(@as(usize, 1), again.lines.items.len);
    try std.testing.expectEqualStrings("Row one again", again.lines.items[0]);
}

test "messages get Error and Warning labels; progress prints once without a console window" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var console: Console = .{
        .out = &output.writer,
        .mode = .no_color,
        .live = false,
        .terminal = .{ .allocator = std.testing.allocator, .io = std.testing.io, .out = &output.writer },
    };
    const events = console.events();
    events.say(.info, "Setup complete.", .{});
    events.say(.warning, "The saved list may be out of date.", .{});
    events.say(.failure, "The server didn't build.", .{});
    events.progress("Zig 0.16.0", 1_000_000, 97_000_000);
    events.progress("Zig 0.16.0", 2_000_000, 97_000_000);
    events.progressDone();
    try std.testing.expectEqualStrings(
        "Setup complete.\n" ++
            "Warning: The saved list may be out of date.\n" ++
            "Error: The server didn't build.\n" ++
            "Zig 0.16.0...\n",
        output.written(),
    );
}

test "what's still waiting to be shown, such as Zift's last line or an open progress line, is shown when the command ends" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // The console's buffer, as in `main`: a file writer that only writes when flushed.
    const ending = struct {
        fn shown(dir: std.Io.Dir, name: []const u8, comptime act: fn (Events) anyerror!void) ![]u8 {
            const file = try dir.createFile(io, name, .{});
            defer file.close(io);
            var buffer: [4096]u8 = undefined;
            var file_writer = file.writer(io, &buffer);
            var console: Console = .{
                .out = &file_writer.interface,
                .mode = .no_color,
                .live = true,
                .terminal = .{ .allocator = std.testing.allocator, .io = io, .out = &file_writer.interface },
            };
            try act(console.events());
            console.finish();
            return dir.readFileAlloc(io, name, std.testing.allocator, .limited(1024));
        }
    };

    // Zift writes its last lines without flushing them.
    const zift_last = try ending.shown(tmp.dir, "zift.txt", struct {
        fn act(events: Events) !void {
            events.say(.info, "Checking...", .{});
            try events.zift_out.writeAll("\nComplete!\n");
        }
    }.act);
    defer std.testing.allocator.free(zift_last);
    try std.testing.expectEqualStrings("Checking...\n\nComplete!\n", zift_last);

    // A progress line still open when the command ends gets its line ending.
    const progress_last = try ending.shown(tmp.dir, "progress.txt", struct {
        fn act(events: Events) !void {
            events.progress("Downloading", 500, 0);
        }
    }.act);
    defer std.testing.allocator.free(progress_last);
    try std.testing.expectEqualStrings("\rDownloading: 500 bytes   \n", progress_last);
}

test "progress that counts things shows plain numbers, not sizes" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var console: Console = .{
        .out = &output.writer,
        .mode = .no_color,
        .live = true,
        .terminal = .{ .allocator = std.testing.allocator, .io = std.testing.io, .out = &output.writer },
    };
    const events = console.events();
    events.count("Reading commits", 3, 20);
    events.count("Reading commits", 20, 20);
    events.progressDone();
    try std.testing.expectEqualStrings("\rReading commits: 3 of 20   \rReading commits: 20 of 20   \n", output.written());
}

fn testNow(_: ?*anyopaque) log_mod.Clock.Now {
    return .{ .local = .{ .hour = 9, .minute = 30, .second = 5 }, .utc = .{ .hour = 13, .minute = 30, .second = 5 } };
}

test "messages, details and questions reach the log; the screen shows only messages" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var log: log_mod.Log = .open(std.testing.allocator, io, tmp.dir, .add, .{ .nowFn = testNow });
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var console: Console = .{
        .out = &output.writer,
        .mode = .no_color,
        .live = false,
        .terminal = .{ .allocator = std.testing.allocator, .io = io, .out = &output.writer },
        .log = &log,
    };
    const events = console.events();
    var script: zift.ScriptedPrompter = .{ .answers = &.{ .{ .choose = 1 }, .{ .yes_no = false }, .{ .text = "667" } } };
    console.asking.inner = script.prompter();

    events.say(.warning, "The saved list may be out of date.", .{});
    events.note("GET {s}", .{"https://git.xeondev.com/a"});
    _ = try events.prompter.choose("Server", &.{ "Battle-stats", "Upstream remielle" }, 0);
    _ = try events.prompter.yesNo("Stop them now?", true);
    _ = try events.prompter.text("UID to kick", "666");
    log.finish("ctl ended: done (exit code 0)");

    try std.testing.expectEqualStrings("Warning: The saved list may be out of date.\n", output.written());
    const text = try tmp.dir.readFileAlloc(io, log_mod.file_name, std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        "09:30:05 [warning]  The saved list may be out of date.\n" ++
            "09:30:05 [detail]   GET https://git.xeondev.com/a\n" ++
            "09:30:05 [question] Server -> Upstream remielle\n" ++
            "09:30:05 [question] Stop them now? -> no\n" ++
            "09:30:05 [question] UID to kick -> 667\n" ++
            "=== ctl ended: done (exit code 0) ===\n\n",
        text,
    );
}

test "the terminal ignores hints" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var log: log_mod.Log = .open(std.testing.allocator, io, tmp.dir, .add, .{ .nowFn = testNow });
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var console: Console = .{
        .out = &output.writer,
        .mode = .no_color,
        .live = false,
        .terminal = .{ .allocator = std.testing.allocator, .io = io, .out = &output.writer },
        .log = &log,
    };
    const events = console.events();
    events.hint(.{ .step = .game });
    events.hint(.{ .notes = .{ .question = "Q", .choices = &.{ "a", null } } });
    events.hint(.changing);
    events.hint(.{ .file = .{ .label = "Open build log", .path = "D:\\x\\build.log" } });
    log.finish("ctl ended: done (exit code 0)");
    try std.testing.expectEqualStrings("", output.written());
    const text = try tmp.dir.readFileAlloc(io, log_mod.file_name, std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("=== ctl ended: done (exit code 0) ===\n\n", text);
}

test "the terminal asks a file or folder question as it always did" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var log: log_mod.Log = .open(std.testing.allocator, io, tmp.dir, .add, .{ .nowFn = testNow });
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var console: Console = .{
        .out = &output.writer,
        .mode = .no_color,
        .live = false,
        .terminal = .{ .allocator = std.testing.allocator, .io = io, .out = &output.writer },
        .log = &log,
    };
    const events = console.events();
    try std.testing.expect(events.prompter.vtable.path == null);
    var script: zift.ScriptedPrompter = .{ .answers = &.{.{ .text = "D:\\Games\\ZZZ" }} };
    console.asking.inner = script.prompter();

    const answer = try events.prompter.path("Game folder (type it, or drag it here)", null, .{ .kind = .folder });
    log.finish("ctl ended: done (exit code 0)");

    try std.testing.expectEqualStrings("D:\\Games\\ZZZ", answer);
    try std.testing.expectEqualStrings("", output.written());
    const text = try tmp.dir.readFileAlloc(io, log_mod.file_name, std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "09:30:05 [question] Game folder (type it, or drag it here) -> D:\\Games\\ZZZ\n") != null);
}

test "a toggles question reaches the log with each item on or off" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var log: log_mod.Log = .open(std.testing.allocator, io, tmp.dir, .add, .{ .nowFn = testNow });
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var console: Console = .{
        .out = &output.writer,
        .mode = .no_color,
        .live = false,
        .terminal = .{ .allocator = std.testing.allocator, .io = io, .out = &output.writer },
        .log = &log,
    };
    const events = console.events();
    var script: zift.ScriptedPrompter = .{ .answers = &.{.{ .toggles = &.{ false, true } }} };
    console.asking.inner = script.prompter();
    var items = [_]zift.ToggleItem{
        .{ .label = "Back up", .description = "", .checked = true },
        .{ .label = "Verify", .description = "", .checked = false },
    };
    try events.prompter.toggles("Options", &items);
    log.finish("update ended: done (exit code 0)");

    const text = try tmp.dir.readFileAlloc(io, log_mod.file_name, std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        "09:30:05 [question] Options -> Back up: off, Verify: on\n" ++
            "=== update ended: done (exit code 0) ===\n\n",
        text,
    );
}

test "Zift's lines reach the log once each, without progress redraws" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var log: log_mod.Log = .open(std.testing.allocator, io, tmp.dir, .add, .{ .nowFn = testNow });
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var console: Console = .{
        .out = &output.writer,
        .mode = .no_color,
        .live = true,
        .terminal = .{ .allocator = std.testing.allocator, .io = io, .out = &output.writer },
        .log = &log,
    };
    const events = console.events();
    try events.zift_out.writeAll("Checking...\r\n");
    try events.zift_out.writeAll("Applying 10%\rApplying 55%\rApplying 100%\n");
    try events.zift_out.writeAll("Complete!\n");
    try events.zift_out.flush();
    log.finish("update ended: done (exit code 0)");

    // The screen still gets everything Zift wrote.
    try std.testing.expectEqualStrings("Checking...\r\nApplying 10%\rApplying 55%\rApplying 100%\nComplete!\n", output.written());
    const text = try tmp.dir.readFileAlloc(io, log_mod.file_name, std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        "09:30:05 [zift]     Checking...\n" ++
            "09:30:05 [zift]     Applying 100%\n" ++
            "09:30:05 [zift]     Complete!\n" ++
            "=== update ended: done (exit code 0) ===\n\n",
        text,
    );
}

test "Zift's live progress reaches the log as its final rows only, without colour or cursor codes" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var log: log_mod.Log = .open(std.testing.allocator, io, tmp.dir, .add, .{ .nowFn = testNow });
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var console: Console = .{
        .out = &output.writer,
        .mode = .no_color,
        .live = true,
        .terminal = .{ .allocator = std.testing.allocator, .io = io, .out = &output.writer },
        .log = &log,
    };
    const zift_out = console.events().zift_out;
    // Zift's `ui.Operation`: its first row, then two rows redrawn every 100 ms by moving the
    // cursor back up, then the first row's final drawing.
    try zift_out.writeAll("\x1b[1mApplying:\x1b[0m [\x1b[36m>---\x1b[0m]   0%\r");
    try zift_out.flush();
    for (0..3) |_| {
        try zift_out.writeAll("\r\x1b[0J\x1b[1mApplying:\x1b[0m [\x1b[36m#>--\x1b[0m]  40%");
        try zift_out.writeAll("\n\r\x1b[2K\x1b[1mWriting:\x1b[0m  game.exe\x1b[1A\r");
        try zift_out.flush();
    }
    try zift_out.writeAll("\r\x1b[0J\x1b[1mApplying:\x1b[0m [\x1b[36m####\x1b[0m] 100%");
    try zift_out.flush();
    try zift_out.writeAll("\n");
    try zift_out.flush();
    // Zift's `ui.Progress`: one row redrawn, then its final drawing.
    for (0..3) |_| {
        try zift_out.writeAll("\r\x1b[2K\x1b[1mVerifying:\x1b[0m [\x1b[36m##--\x1b[0m]  50%\r");
        try zift_out.flush();
    }
    try zift_out.writeAll("\r\x1b[2K\x1b[1mVerifying:\x1b[0m [\x1b[36m####\x1b[0m] 100%");
    try zift_out.flush();
    try zift_out.writeAll("\n");
    try zift_out.flush();
    // Zift's last line, written without a flush.
    try zift_out.writeAll("\x1b[32mComplete!\x1b[0m\n");
    console.settleLog();
    log.finish("verify ended: done (exit code 0)");

    // The screen still gets every byte, cursor moves included.
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\x1b[1A\r") != null);
    const text = try tmp.dir.readFileAlloc(io, log_mod.file_name, std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        "09:30:05 [zift]     Applying: [####] 100%\n" ++
            "09:30:05 [zift]     Verifying: [####] 100%\n" ++
            "09:30:05 [zift]     Complete!\n" ++
            "=== verify ended: done (exit code 0) ===\n\n",
        text,
    );
}

test "the terminal ignores run's state and never asks" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var log: log_mod.Log = .open(std.testing.allocator, io, tmp.dir, .add, .{ .nowFn = testNow });
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var console: Console = .{
        .out = &output.writer,
        .mode = .no_color,
        .live = false,
        .terminal = .{ .allocator = std.testing.allocator, .io = io, .out = &output.writer },
        .log = &log,
    };
    const events = console.events();
    events.runState(.{ .phase = .running, .game = true });
    try std.testing.expect(!events.stopAsked());
    try std.testing.expect(events.kickAsked() == null);
    log.finish("ctl ended: done (exit code 0)");
    try std.testing.expectEqualStrings("", output.written());
    const text = try tmp.dir.readFileAlloc(io, log_mod.file_name, std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("=== ctl ended: done (exit code 0) ===\n\n", text);
}
