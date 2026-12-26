//! The Change lane (gui-design spec 8): changes to a running game, such as a character's, one at a
//! time on a thread of their own beside the worker, which is busy with Play's servers. A change
//! asks no questions; its lines go to the Activity and the log, and its warnings and failures to
//! one error card. No Windows code here.

const std = @import("std");
const zift = @import("zift");
const builder = @import("../builder.zig");
const ctl = @import("../ctl.zig");
const catalog = @import("../catalog.zig");
const events_mod = @import("../events.zig");
const layout_mod = @import("../layout.zig");
const log_mod = @import("../log.zig");
const names_mod = @import("../names.zig");
const puton = @import("../puton.zig");
const savefile = @import("../savefile.zig");
const state_mod = @import("../state.zig");
const system_mod = @import("../system.zig");
const words = @import("../words.zig");
const activity_mod = @import("activity.zig");
const taskstate = @import("taskstate.zig");
const wording = @import("wording.zig");
const worker = @import("worker.zig");
const Activity = activity_mod.Activity;
const Events = events_mod.Events;
const Level = events_mod.Level;

/// A kind of change, from the command table. The strings must outlive the lane.
pub const Change = struct {
    /// For the log's heading and the `changed` event, e.g. "Character" and "character".
    label: []const u8,
    screen: []const u8,
    run: *const fn (ctx: Context, args: std.json.Value) anyerror!void,
};

/// What a change gets.
pub const Context = struct {
    /// The change's own arena.
    allocator: std.mem.Allocator,
    io: std.Io,
    layout: layout_mod.Layout,
    runner: builder.Runner,
    system: system_mod.System,
    /// Lines go to the Activity and the log; warnings and failures also to the card; a question is
    /// error.NoQuestions.
    events: Events,
    /// The active build, from state.zon.
    selection: catalog.Entry,
    /// `names.saved`: a change never downloads.
    names: names_mod.Names,
    sent: *Sent,
    put_on: *PutOn,
    /// Unix seconds when the change started.
    now: i64,
};

/// Keeps `uid` as the last player used, once the server took a change for them. A failure is only
/// noted in the log: the change itself went through.
pub fn remember(ctx: Context, uid: u32) void {
    var root = std.Io.Dir.cwd().openDir(ctx.io, ctx.layout.root, .{}) catch |err| {
        return ctx.events.note("last player not kept: {s}", .{@errorName(err)});
    };
    defer root.close(ctx.io);
    state_mod.rememberUid(ctx.allocator, ctx.io, root, uid) catch |err| {
        ctx.events.note("last player not kept: {s}", .{@errorName(err)});
    };
}

/// Sends one `ctl` command for a change: notes `ctl: …` in the log, then runs it. What the outcome
/// means is the change's to say (`ctl.explain`).
pub fn send(ctx: Context, command: []const []const u8) !ctl.Outcome {
    return (try sendSaying(ctx, command)).outcome;
}

/// `send`, with what the command printed when it went through (`ctl.runSaying`).
pub fn sendSaying(ctx: Context, command: []const []const u8) !ctl.Said {
    const ctl_ctx: ctl.Context = .{ .allocator = ctx.allocator, .io = ctx.io, .layout = ctx.layout, .runner = ctx.runner, .selection = ctx.selection };
    ctx.events.note("ctl: {s}", .{try std.mem.join(ctx.allocator, " ", command)});
    return ctl.runSaying(ctl_ctx, command);
}

/// What this window sent since it opened, per player and thing ("character 1331" and a row key),
/// so a screen shows it before the save has it. A rotation is for everyone, so there the servers'
/// process stands for the player (`rotationsscreen.life`). Any thread: it has a lock of its own.
pub const Sent = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    /// The latest value sent for each player, thing and key; each key is owned by `gpa`.
    values: std.ArrayList(Value) = .empty,

    const Value = struct { uid: u32, thing: u32, key: []const u8, value: u32, at: i64 };

    pub fn init(gpa: std.mem.Allocator, io: std.Io) Sent {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(self: *Sent) void {
        for (self.values.items) |kept| self.gpa.free(kept.key);
        self.values.deinit(self.gpa);
    }

    /// `value` was sent for `uid`'s `thing` at `at` (Unix seconds); it replaces any sent before.
    pub fn put(self: *Sent, uid: u32, thing: u32, key: []const u8, value: u32, at: i64) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.find(uid, thing, key)) |kept| {
            kept.value = value;
            kept.at = at;
            return;
        }
        const owned = try self.gpa.dupe(u8, key);
        errdefer self.gpa.free(owned);
        try self.values.append(self.gpa, .{ .uid = uid, .thing = thing, .key = owned, .value = value, .at = at });
    }

    /// The latest value sent after `saved_at` (the save's modified time), or null.
    pub fn after(self: *Sent, uid: u32, thing: u32, key: []const u8, saved_at: i64) ?u32 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const kept = self.find(uid, thing, key) orelse return null;
        return if (kept.at > saved_at) kept.value else null;
    }

    /// Called with the mutex held.
    fn find(self: *Sent, uid: u32, thing: u32, key: []const u8) ?*Value {
        for (self.values.items) |*kept| {
            if (kept.uid == uid and kept.thing == thing and std.mem.eql(u8, kept.key, key)) return kept;
        }
        return null;
    }
};

/// The gear this window put on characters since it opened, so a screen knows it before the save does:
/// Battle-stats writes a player's save only when they leave. Any thread: it has a lock of its own.
pub const PutOn = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    /// The latest gear put on for each player and character.
    all: std.ArrayList(Kept) = .empty,

    /// The stat lines are kept in place, so an entry owns nothing.
    const Kept = struct { uid: u32, character: u32, engine: ?puton.Engine, discs: [6]?KeptDisc, at: i64 };
    const KeptDisc = struct { id: u32, level: u32, star: u32, lines: [5]savefile.Line = @splat(.{}), count: usize };

    pub fn init(gpa: std.mem.Allocator, io: std.Io) PutOn {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(self: *PutOn) void {
        self.all.deinit(self.gpa);
    }

    /// `gear` is what `uid`'s character `who` has on since `at` (Unix seconds), as `puton.afterwards` gives it.
    pub fn put(self: *PutOn, uid: u32, who: u32, gear: puton.Gear, at: i64) !void {
        var new: Kept = .{ .uid = uid, .character = who, .engine = gear.engine, .discs = @splat(null), .at = at };
        for (gear.discs, &new.discs) |given, *kept| {
            const disc = given orelse continue;
            var copy: KeptDisc = .{ .id = disc.id, .level = disc.level, .star = disc.star, .count = @min(disc.lines.len, 5) };
            @memcpy(copy.lines[0..copy.count], disc.lines[0..copy.count]);
            kept.* = copy;
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.find(uid, who)) |known| known.* = new else try self.all.append(self.gpa, new);
    }

    /// What was put on after `saved_at` (the save's modified time), copied into `a`, or null.
    pub fn after(self: *PutOn, a: std.mem.Allocator, uid: u32, who: u32, saved_at: i64) !?puton.Gear {
        const kept = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const known = self.find(uid, who) orelse return null;
            if (known.at <= saved_at) return null;
            break :blk known.*;
        };
        var gear: puton.Gear = .{ .engine = kept.engine };
        for (kept.discs, &gear.discs) |disc, *out| if (disc) |one| {
            out.* = .{ .id = one.id, .level = one.level, .star = one.star, .lines = try a.dupe(savefile.Line, one.lines[0..one.count]) };
        };
        return gear;
    }

    /// Called with the mutex held.
    fn find(self: *PutOn, uid: u32, who: u32) ?*Kept {
        for (self.all.items) |*kept| if (kept.uid == uid and kept.character == who) return kept;
        return null;
    }
};

/// One change at a time. The window's thread calls every method; a change's thread only ends
/// with `finish`.
pub const Changes = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// What this window sent; the looks read it through `worker.Look.changes`.
    sent: Sent,
    /// The gear it put on, for Loadout.
    put_on: PutOn,
    /// The change on a thread of its own, until it's joined. The window's thread only.
    current: ?*Run = null,
    /// Guards `running`.
    mutex: std.Io.Mutex = .init,
    running: bool = false,

    /// On a thread of its own (the window), or at once on the caller's (tests).
    pub const How = enum { thread, now };

    pub fn init(gpa: std.mem.Allocator, io: std.Io) Changes {
        return .{ .gpa = gpa, .io = io, .sent = .init(gpa, io), .put_on = .init(gpa, io) };
    }

    /// Waits for a change's thread, then frees what was sent.
    pub fn deinit(self: *Changes) void {
        self.join();
        self.sent.deinit();
        self.put_on.deinit();
    }

    /// Starts `change` with `args_json` (empty: null) and state.zon's active build. Its lines go to
    /// `activity` and `outbox`, and at its end `outbox` gets the card and `changed`.
    /// error.ChangeBusy while one runs; error.NotSetUp with no active build.
    pub fn start(self: *Changes, how: How, base: worker.Base, outbox: *worker.Outbox, activity: *Activity, change: Change, args_json: []const u8) !void {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.running) return error.ChangeBusy;
            self.running = true;
        }
        // An earlier change's thread has finished, or is about to.
        self.join();
        const run = Run.create(self, base, outbox, activity, change, args_json) catch |err| {
            self.finish();
            return err;
        };
        switch (how) {
            .now => {
                run.main();
                run.destroy();
            },
            .thread => {
                run.thread = std.Thread.spawn(.{}, Run.main, .{run}) catch |err| {
                    run.arena.deinit();
                    run.destroy();
                    self.finish();
                    return err;
                };
                self.current = run;
            },
        }
    }

    /// Whether a change is being sent.
    pub fn busy(self: *Changes) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.running;
    }

    /// Waits for the change's thread, if there is one. The window's thread only.
    pub fn join(self: *Changes) void {
        const run = self.current orelse return;
        if (run.thread) |thread| thread.join();
        run.destroy();
        self.current = null;
    }

    fn finish(self: *Changes) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.running = false;
    }
};

/// One change: its own arena, its section of the log, its lines for the card, and its side of
/// `Events` and a `Prompter` that never asks.
const Run = struct {
    changes: *Changes,
    base: worker.Base,
    outbox: *worker.Outbox,
    activity: *Activity,
    change: Change,
    /// Freed by `main` as it ends.
    arena: std.heap.ArenaAllocator,
    args: std.json.Value = .null,
    selection: catalog.Entry,
    /// Unix seconds when it started.
    started: i64,
    /// The ZZZPSTools folder, open while the change runs, for the log and the names.
    root: ?std.Io.Dir = null,
    log: ?log_mod.Log = null,
    /// The warnings and failures said, in the window's words, for the card; in the arena.
    trouble: std.ArrayList([]const u8) = .empty,
    /// Where Zift would draw: nowhere, since a change runs no Zift.
    discard: std.Io.Writer.Discarding = .init(&.{}),
    thread: ?std.Thread = null,

    /// Reads state.zon's active build into the change's arena: error.NotSetUp without one.
    fn create(changes: *Changes, base: worker.Base, outbox: *worker.Outbox, activity: *Activity, change: Change, args_json: []const u8) !*Run {
        const self = try changes.gpa.create(Run);
        errdefer changes.gpa.destroy(self);
        self.* = .{
            .changes = changes,
            .base = base,
            .outbox = outbox,
            .activity = activity,
            .change = change,
            .arena = .init(changes.gpa),
            .selection = undefined,
            .started = base.now(base.io),
        };
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        if (args_json.len != 0) self.args = try std.json.parseFromSliceLeaky(std.json.Value, a, try a.dupe(u8, args_json), .{});
        self.selection = try activeBuild(a, base);
        return self;
    }

    /// The Run itself; its arena is freed by `main`.
    fn destroy(self: *Run) void {
        self.changes.gpa.destroy(self);
    }

    /// The change's thread: runs it, says how it ended, closes the log, posts the card and
    /// `changed`, and frees the arena.
    fn main(self: *Run) void {
        const base = self.base;
        const io = base.io;
        const a = self.arena.allocator();
        self.openLog();
        const said = self.events();
        const err: ?anyerror = if (self.root) |root| ran: {
            const names = names_mod.saved(a, io, root) catch |e| break :ran e;
            const ctx: Context = .{
                .allocator = a,
                .io = io,
                .layout = base.layout,
                .runner = base.runner,
                .system = base.system,
                .events = said,
                .selection = self.selection,
                .names = names,
                .sent = &self.changes.sent,
                .put_on = &self.changes.put_on,
                .now = self.started,
            };
            break :ran if (self.change.run(ctx, self.args)) |_| null else |e| e;
        } else error.FileNotFound;
        // Nothing for error.Reported: the change said why itself.
        if (err) |e| words.report(said, e);
        if (self.log) |*opened| opened.finish(taskstate.endLine(a, "change", err, false) catch "change ended");
        if (self.root) |dir| dir.close(io);
        const ok = err == null and self.trouble.items.len == 0;
        if (self.trouble.items.len != 0) {
            if (std.mem.join(a, " ", self.trouble.items)) |text| {
                if (std.json.Stringify.valueAlloc(a, .{ .text = text }, .{})) |card| self.outbox.event("error", card) else |_| {}
            } else |_| {}
        }
        const changed = std.json.Stringify.valueAlloc(a, .{ .screen = self.change.screen, .ok = ok }, .{}) catch null;
        // Before `changed`, so a screen asking again after it sees nothing being sent.
        self.changes.finish();
        if (changed) |data| self.outbox.event("changed", data);
        self.arena.deinit();
    }

    /// The change's own section of ZZZPSTools.log, added to it as it goes, as `ctl`'s is: Play's
    /// servers hold run.lock, so it never starts the log fresh.
    fn openLog(self: *Run) void {
        const base = self.base;
        const dir = std.Io.Dir.cwd().openDir(base.io, base.layout.root, .{}) catch return;
        self.root = dir;
        const a = self.arena.allocator();
        self.log = log_mod.Log.open(a, base.io, dir, .add, base.clock);
        const typed = std.fmt.allocPrint(a, "Change: {s} (window)", .{self.change.label}) catch self.change.label;
        if (self.log) |*opened| opened.heading("change", typed, base.version, base.windows, base.layout.root);
    }

    fn events(self: *Run) Events {
        return .{
            .context = self,
            .vtable = &vtable,
            .prompter = .{ .context = self, .vtable = &prompter_vtable },
            .zift_out = &self.discard.writer,
        };
    }

    fn from(context: ?*anyopaque) *Run {
        return @ptrCast(@alignCast(context.?));
    }

    /// A line for the player: in the window's words, to the Activity, the log and the page; a
    /// warning or failure also to the card.
    fn show(self: *Run, level: Level, text: []const u8) void {
        const a = self.arena.allocator();
        const found = (wording.forWindow(a, wording.rows, text) catch null) orelse wording.Found{ .text = text, .default = .keep };
        if (found.hidden) {
            if (self.log) |*opened| opened.line(@tagName(level), text);
            return;
        }
        const shown = found.text;
        const time = self.base.clock.now().local;
        self.activity.add(time, level, shown);
        if (self.log) |*opened| opened.line(@tagName(level), shown);
        if (activity_mod.lineJson(self.changes.gpa, time, level, shown)) |data| {
            defer self.changes.gpa.free(data);
            self.outbox.line(data);
        } else |_| {}
        if (level == .warning or level == .failure) {
            // `text` may be the caller's buffer, so the card keeps a copy.
            if (a.dupe(u8, shown)) |copy| self.trouble.append(a, copy) catch {} else |_| {}
        }
    }

    const vtable: Events.VTable = .{
        .message = message,
        .progress = progress,
        .progressDone = progressDone,
        .detail = detail,
        .startFreshLog = startFreshLog,
    };

    fn message(context: ?*anyopaque, level: Level, text: []const u8) void {
        from(context).show(level, text);
    }

    /// A change shows no progress bar.
    fn progress(_: ?*anyopaque, _: []const u8, _: u64, _: u64, _: events_mod.Unit) void {}

    fn progressDone(_: ?*anyopaque) void {}

    fn detail(context: ?*anyopaque, text: []const u8) void {
        if (from(context).log) |*opened| opened.line("detail", text);
    }

    /// A change never takes run.lock, so its log never starts fresh.
    fn startFreshLog(_: ?*anyopaque) void {}

    const prompter_vtable: zift.Prompter.VTable = .{ .yesNo = yesNo, .choose = choose, .text = textQuestion, .toggles = toggles };

    fn yesNo(_: ?*anyopaque, _: []const u8, _: bool) anyerror!bool {
        return error.NoQuestions;
    }

    fn choose(_: ?*anyopaque, _: []const u8, _: []const []const u8, _: usize) anyerror!usize {
        return error.NoQuestions;
    }

    fn textQuestion(_: ?*anyopaque, _: []const u8, _: ?[]const u8) anyerror![]const u8 {
        return error.NoQuestions;
    }

    fn toggles(_: ?*anyopaque, _: []const u8, _: []zift.ToggleItem) anyerror!void {
        return error.NoQuestions;
    }
};

/// state.zon's active build, in `arena`: error.NotSetUp with none (or no ZZZPSTools folder).
fn activeBuild(arena: std.mem.Allocator, base: worker.Base) !catalog.Entry {
    var root = std.Io.Dir.cwd().openDir(base.io, base.layout.root, .{}) catch return error.NotSetUp;
    defer root.close(base.io);
    const current = try state_mod.load(arena, base.io, root);
    const active = current.active orelse return error.NotSetUp;
    return active.selection;
}

/// Test helper: a gate a change waits at until the test lets it go.
pub const Hold = struct {
    mutex: std.Io.Mutex = .init,
    opened: std.Io.Condition = .init,
    open: bool = false,

    pub fn wait(self: *Hold, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (!self.open) self.opened.waitUncancelable(io, &self.mutex);
    }

    pub fn letGo(self: *Hold, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.open = true;
        self.opened.broadcast(io);
    }
};

/// Test helper: an idle lane for the looks of tests that never send a change.
pub var idle_for_tests: Changes = .{ .gpa = std.testing.allocator, .io = std.testing.io, .sent = .{ .gpa = std.testing.allocator, .io = std.testing.io }, .put_on = .{ .gpa = std.testing.allocator, .io = std.testing.io } };

// ---------------------------------------------------------------------------------------------
// Tests

const testing = @import("../testing.zig");
const net_mod = @import("../net.zig");

fn fixedClock(_: ?*anyopaque) log_mod.Clock.Now {
    return .{
        .local = .{ .year = 2026, .month = 10, .day = 15, .hour = 14, .minute = 2, .second = 11 },
        .utc = .{ .year = 2026, .month = 10, .day = 15, .hour = 18, .minute = 2, .second = 11 },
    };
}

fn fixedNow(_: std.Io) i64 {
    return 1790622917;
}

/// The lane on a made-up ZZZPSTools folder with a build set up, the page played by a `PageDouble`.
const Bench = struct {
    tmp: std.testing.TmpDir,
    scratch: std.heap.ArenaAllocator,
    root: []const u8,
    fake: net_mod.Fake,
    builds: testing.FakeBuilds,
    system: testing.FakeSystem,
    activity: activity_mod.Activity,
    page: worker.PageDouble,
    changes: Changes,

    /// In place, since the page's outbox points back into it.
    fn init(self: *Bench) !void {
        const io = std.testing.io;
        self.tmp = std.testing.tmpDir(.{});
        self.scratch = .init(std.testing.allocator);
        self.root = try std.fs.path.join(self.scratch.allocator(), &.{ ".zig-cache", "tmp", &self.tmp.sub_path });
        try state_mod.save(io, self.tmp.dir, .{ .active = .{ .folder = "x", .selection = state_mod.sample_entry } });
        self.fake = .{ .allocator = std.testing.allocator };
        self.builds = .{};
        self.system = .{};
        self.activity = .init(std.testing.allocator, io);
        self.page.init(std.testing.allocator, io);
        self.changes = .init(std.testing.allocator, io);
    }

    fn deinit(self: *Bench) void {
        self.changes.deinit();
        self.page.deinit();
        self.activity.deinit();
        self.fake.deinit();
        self.scratch.deinit();
        self.tmp.cleanup();
    }

    fn base(self: *Bench) worker.Base {
        return .{
            .io = std.testing.io,
            .layout = .{ .root = self.root },
            .net = self.fake.net(),
            .runner = self.builds.runner(),
            .system = self.system.system(),
            .program = .{ .pid = 100, .path = "C:\\ZZZPSTools\\ZZZPSTools.exe" },
            .clock = .{ .nowFn = fixedClock },
            .version = "0.1.0",
            .windows = "10.0.26200",
            .now = fixedNow,
        };
    }

    fn start(self: *Bench, how: Changes.How, change: Change) !void {
        return self.changes.start(how, self.base(), &self.page.outbox, &self.activity, change, "");
    }

    fn logText(self: *Bench) ![]const u8 {
        return self.tmp.dir.readFileAlloc(std.testing.io, log_mod.file_name, self.scratch.allocator(), .limited(1 << 20));
    }
};

fn character(run: *const fn (Context, std.json.Value) anyerror!void) Change {
    return .{ .label = "Character", .screen = "character", .run = run };
}

fn saysThenWarns(ctx: Context, _: std.json.Value) anyerror!void {
    ctx.events.say(.info, "Sending one change.", .{});
    ctx.events.say(.warning, "The game server refused it.", .{});
}

fn asksYesNo(ctx: Context, _: std.json.Value) anyerror!void {
    if (try ctx.events.prompter.yesNo("Go on?", true)) ctx.events.say(.info, "Went on.", .{});
}

var held: Hold = .{};

fn waitsUntilLetGo(ctx: Context, _: std.json.Value) anyerror!void {
    held.wait(ctx.io);
    ctx.events.say(.info, "Let go.", .{});
}

fn changedJson(page: *worker.PageDouble) ![]const u8 {
    return std.json.Stringify.valueAlloc(page.arena.allocator(), try page.nextEvent("changed"), .{});
}

test "a change's lines go to the Activity and the log, its refusals to one card" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.start(.now, character(saysThenWarns));

    const card = try b.page.nextEvent("error");
    try std.testing.expectEqualStrings("The game server refused it.", card.object.get("text").?.string);
    try std.testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":false}", try changedJson(&b.page));
    try std.testing.expectEqual(@as(usize, 1), b.page.count("{\"event\":\"error\","));
    try std.testing.expect(b.page.saw("\"Sending one change.\""));
    try std.testing.expect(b.page.saw("\"The game server refused it.\""));
    const shown = try b.activity.copyText(b.scratch.allocator());
    try std.testing.expect(std.mem.indexOf(u8, shown, "Sending one change.") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "The game server refused it.") != null);

    const want = try std.fmt.allocPrint(b.scratch.allocator(), "=== change \u{b7} 2026-10-15 14:02:11 (18:02:11 UTC) ===\n" ++
        "ZZZPSTools 0.1.0 \u{b7} Windows 10.0.26200 \u{b7} folder {s}\n" ++
        "Command: Change: Character (window)\n" ++
        "14:02:11 [info]     Sending one change.\n" ++
        "14:02:11 [warning]  The game server refused it.\n" ++
        "=== change ended: done ===\n\n", .{b.root});
    try std.testing.expectEqualStrings(want, try b.logText());
    try std.testing.expect(!b.changes.busy());
}

test "a change that says nothing wrong ends ok with no card" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.start(.now, character(struct {
        fn run(ctx: Context, _: std.json.Value) anyerror!void {
            ctx.events.say(.success, "Sent.", .{});
        }
    }.run));
    try std.testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":true}", try changedJson(&b.page));
    try std.testing.expectEqual(@as(usize, 0), b.page.count("{\"event\":\"error\","));
}

test "one change at a time" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    held = .{};
    try b.start(.thread, character(waitsUntilLetGo));
    try std.testing.expect(b.changes.busy());
    try std.testing.expectError(error.ChangeBusy, b.start(.thread, character(saysThenWarns)));
    held.letGo(std.testing.io);
    try std.testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":true}", try changedJson(&b.page));
    b.changes.join();
    try std.testing.expect(!b.changes.busy());
    // After it ends, the next one starts.
    try b.start(.thread, character(saysThenWarns));
    try std.testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":false}", try changedJson(&b.page));
    try std.testing.expect(b.page.saw("\"Let go.\""));
}

test "a change never asks" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.start(.now, character(asksYesNo));
    const card = try b.page.nextEvent("error");
    try std.testing.expectEqualStrings("Something unexpected went wrong. If it keeps happening, report it with this code: NoQuestions", card.object.get("text").?.string);
    try std.testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":false}", try changedJson(&b.page));
    try std.testing.expect(!b.page.saw("Went on."));
    try std.testing.expect(std.mem.indexOf(u8, try b.logText(), "=== change ended: stopped with an error (NoQuestions) ===") != null);
}

test "a change needs a build set up" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try state_mod.save(std.testing.io, b.tmp.dir, .{});
    try std.testing.expectError(error.NotSetUp, b.start(.now, character(saysThenWarns)));
    try std.testing.expect(!b.changes.busy());
    try std.testing.expectEqual(@as(usize, 0), b.page.count("\"changed\""));
}

test "a change gets the active build, the saved names and its arguments" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.changes.start(.now, b.base(), &b.page.outbox, &b.activity, character(struct {
        fn run(ctx: Context, args: std.json.Value) anyerror!void {
            ctx.events.say(.info, "{s} {s} {d} {d}", .{ ctx.selection.client_version, ctx.names.character(1331) orelse "?", args.object.get("uid").?.integer, ctx.now });
        }
    }.run), "{\"uid\":666}");
    try std.testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":true}", try changedJson(&b.page));
    try std.testing.expect(b.page.saw("\"CNBetaWin3.3.4 Vivian 666 1790622917\""));
}

test "Sent gives the latest value sent after the save" {
    var sent: Sent = .init(std.testing.allocator, std.testing.io);
    defer sent.deinit();
    try sent.put(666, 1331, "level", 60, 100);
    try sent.put(666, 1331, "level", 50, 120);
    try std.testing.expectEqual(@as(?u32, 50), sent.after(666, 1331, "level", 110));
    try std.testing.expectEqual(@as(?u32, 50), sent.after(666, 1331, "level", 90));
    try std.testing.expectEqual(@as(?u32, null), sent.after(666, 1331, "level", 130));
    try std.testing.expectEqual(@as(?u32, null), sent.after(667, 1331, "level", 110));
    try std.testing.expectEqual(@as(?u32, null), sent.after(666, 1041, "level", 110));
    try std.testing.expectEqual(@as(?u32, null), sent.after(666, 1331, "talents", 110));
}

test "what was put on is kept until the save is newer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var put_on = PutOn.init(std.testing.allocator, std.testing.io);
    defer put_on.deinit();

    var lines = [_]savefile.Line{ .{ .key = 11103, .base = 550 }, .{ .key = 21103, .base = 480, .add = 6 } };
    var gear: puton.Gear = .{ .engine = .{ .id = 14164, .level = 60, .star = 5, .refine = 1 } };
    gear.discs[0] = .{ .id = 34341, .level = 15, .lines = &lines };
    try put_on.put(666, 1041, gear, 100);
    // It has a copy of its own.
    lines[1].add = 1;

    const kept = (try put_on.after(a, 666, 1041, 99)).?;
    try std.testing.expectEqual(gear.engine, kept.engine);
    try std.testing.expectEqual(@as(u32, 34341), kept.discs[0].?.id);
    try std.testing.expectEqual(@as(usize, 2), kept.discs[0].?.lines.len);
    try std.testing.expectEqual(@as(u32, 6), kept.discs[0].?.lines[1].add);
    try std.testing.expectEqual(null, kept.discs[1]);
    // The save has it by then.
    try std.testing.expectEqual(null, try put_on.after(a, 666, 1041, 100));
    // Another player or character.
    try std.testing.expectEqual(null, try put_on.after(a, 667, 1041, 0));
    try std.testing.expectEqual(null, try put_on.after(a, 666, 1331, 0));

    // The latest one counts.
    try put_on.put(666, 1041, .{}, 200);
    const later = (try put_on.after(a, 666, 1041, 150)).?;
    try std.testing.expectEqual(null, later.engine);
    try std.testing.expectEqual(null, later.discs[0]);
}
