//! `ZZZPSTools run`: start the servers and the game, and stop them safely (spec section 7).

const std = @import("std");
const zift = @import("zift");
const battlelogs = @import("battlelogs.zig");
const battlereport = @import("battlereport.zig");
const builder = @import("builder.zig");
const catalog = @import("catalog.zig");
const clientpin = @import("clientpin.zig");
const sourcetable = @import("sourcetable.zig");
const ctl = @import("ctl.zig");
const game = @import("game.zig");
const launch = @import("launch.zig");
const layout_mod = @import("layout.zig");
const liveaudio = @import("liveaudio.zig");
const livecopy = @import("livecopy.zig");
const livesetup = @import("livesetup.zig");
const heldvoices = @import("heldvoices.zig");
const livewatch = @import("livewatch.zig");
const lock = @import("lock.zig");
const logs_mod = @import("logs.zig");
const menus = @import("menus.zig");
const names_mod = @import("names.zig");
const net_mod = @import("net.zig");
const logger_mod = @import("logger.zig");
const loggersetup = @import("loggersetup.zig");
const prestart = @import("prestart.zig");
const serve = @import("serve.zig");
const servers = @import("servers.zig");
const state_mod = @import("state.zig");
const system_mod = @import("system.zig");
const win_mod = @import("win.zig");
const words = @import("words.zig");
const Events = @import("events.zig").Events;
const RunState = @import("events.zig").RunState;

/// `--console` / `--no-console`, `--logs` / `--no-logs` and `--summary` / `--no-summary`.
/// Null asks the question, or for the summary, uses the last choice. `--logger` / `--no-logger`:
/// swaps the combat logger and the normal `thaumiel.dll`; null leaves what's there.
pub const Flags = struct {
    console: ?bool = null,
    logs: ?bool = null,
    summary: ?bool = null,
    logger: ?bool = null,
    /// The window's: battle summaries for this run only, never saved; wins over `summary`.
    summary_once: ?bool = null,
};

/// `run`'s options, or null when one isn't known.
pub fn parseFlags(options: []const [:0]const u8) ?Flags {
    var flags: Flags = .{};
    for (options) |option| {
        if (std.mem.eql(u8, option, "--console")) {
            flags.console = true;
        } else if (std.mem.eql(u8, option, "--no-console")) {
            flags.console = false;
        } else if (std.mem.eql(u8, option, "--logs")) {
            flags.logs = true;
        } else if (std.mem.eql(u8, option, "--no-logs")) {
            flags.logs = false;
        } else if (std.mem.eql(u8, option, "--summary")) {
            flags.summary = true;
        } else if (std.mem.eql(u8, option, "--no-summary")) {
            flags.summary = false;
        } else if (std.mem.eql(u8, option, "--logger")) {
            flags.logger = true;
        } else if (std.mem.eql(u8, option, "--no-logger")) {
            flags.logger = false;
        } else return null;
    }
    return flags;
}

/// Everything `run` uses from outside. Tests swap in fakes.
pub const Context = struct {
    /// An arena.
    allocator: std.mem.Allocator,
    io: std.Io,
    layout: layout_mod.Layout,
    system: system_mod.System,
    /// Runs `zig build ctl` for kicks.
    runner: builder.Runner,
    /// Downloads the newest `names.json`.
    net: net_mod.Net,
    events: Events,
    program: system_mod.Program,
    flags: Flags = .{},
    /// Whether a filed battle's loose originals may go yet (battle-log folders spec 3.4).
    gate: battlelogs.Gate = .open,
    /// The active server's entry, set by `run`: where it writes its battle files (`data\logs`
    /// for Battle-stats and Upstream, `data\battlestats` for Kaysanrooms). Null: `data\logs`.
    battle_entry: ?catalog.Entry = null,

    /// The name of the active server's battle folder under `data`, for the words that name it.
    fn battleName(self: Context) []const u8 {
        if (self.battle_entry) |entry| return sourcetable.of(entry.source).battle_folder;
        return "logs";
    }

    /// The folder the active server writes its battle files in.
    fn battleRoot(self: Context, allocator: std.mem.Allocator) ![]u8 {
        if (self.battle_entry) |entry| return self.layout.battleRoot(allocator, entry);
        return self.layout.path(allocator, &.{ "data", "logs" });
    }
};

pub fn run(given: Context) !void {
    var ctx = given;
    const io = ctx.io;
    var root = try std.Io.Dir.cwd().openDir(io, ctx.layout.root, .{});
    defer root.close(io);
    var current = try state_mod.load(ctx.allocator, io, root);
    const active = current.active orelse return notSetUp(ctx);
    ctx.battle_entry = active.selection;
    const installed = current.game orelse return notSetUp(ctx);
    if (!sourcetable.of(active.selection.source).playable) return notPlayable(ctx, active.selection.source);
    try game.refuseSmartAppControl(ctx.events, ctx.system.smartAppControl());
    const sctx: servers.Context = .{
        .allocator = ctx.allocator,
        .io = io,
        .layout = ctx.layout,
        .system = ctx.system,
        .runner = ctx.runner,
        .events = ctx.events,
        .program = ctx.program,
        .selection = active.selection,
    };

    try servers.takeLockFor(sctx, root, &current, .run);
    defer lock.release(ctx.allocator, io, root, ctx.program.pid);
    // Made below, by `prepareLive`; declared first because `shown`'s last send reads it.
    var live: Live = .{};
    // What run is doing, for a front end that shows it: nothing before the lock.
    var shown: Shown = .{ .events = ctx.events, .state = .{ .launcher = sourcetable.of(active.selection.source).launcher } };
    shown.send();
    defer shown.phase(.stopped);
    const where: loggersetup.Where = .{
        .game = installed,
        .game_version = try checkClient(ctx, installed, active.selection, current),
        .patch_dir = try ctx.layout.path(ctx.allocator, &.{ "builds", active.folder, "patch" }),
    };
    const kept_before = state_mod.loggerHash(current) orelse "";
    const logger_kept = try checkPatch(ctx, root, &current, where);
    // A logger added just now (`--logger`, or a yes to keeping it, also a newer one over the old)
    // is offered Node.js, once. The same one put back from ZZZPSTools' copy isn't.
    const added = logger_kept and !std.mem.eql(u8, kept_before, state_mod.loggerHash(current) orelse "");
    const node_said = added and
        !try loggersetup.offerNode(loggerContext(ctx), installed.folder, active.selection.source);
    shown.state.logger = logger_kept;
    // By `status`'s look for now: the launch, which puts a kept Node.js back, has the last word.
    shown.state.node_missing = logger_kept and (node_said or !try nodeThere(ctx, installed.folder));
    // Live audio left in the game goes back first: the beta's check mustn't meet the live
    // files (live-audio spec 3.3).
    try livesetup.settle(ctx.allocator, io, ctx.events, ctx.system, current);
    live = try prepareLive(ctx, root, &current, installed);
    shown.live = &live;
    shown.send();
    const ports = try servers.portsFor(ctx.allocator, io, ctx.layout, active.selection);
    try servers.checkPorts(sctx, ports);
    // What a server with a prepare step (Kaysanrooms) needs before its helper starts; null for
    // the others. A failure here starts nothing.
    const values = try prestart.run(.{
        .allocator = ctx.allocator,
        .io = io,
        .layout = ctx.layout,
        .system = ctx.system,
        .runner = ctx.runner,
        .events = ctx.events,
    }, active.selection, try ctx.layout.path(ctx.allocator, &.{ "builds", active.folder }), installed.folder);
    const names = try names_mod.get(ctx.allocator, io, ctx.net, root, ctx.events);
    const battle_logs = sourcetable.of(active.selection.source).battle_logs;
    // A kept combat logger decides when a battle's loose originals may go (combat-logger spec 3.6).
    // Kaysanrooms' own logger is part of its patch, and waits for its copy in the same way.
    const description = sourcetable.of(active.selection.source);
    const has_logger = logger_kept or description.logger == .bundled;
    // The bundled logger gates the filing, so Play says it is active too.
    if (description.logger == .bundled and battle_logs) {
        shown.state.logger = true;
        shown.state.node_missing = !try nodeThere(ctx, installed.folder);
    }
    var keeper: logger_mod.Logger = .{ .io = io, .game_folder = installed.folder, .system = ctx.system, .events = ctx.events, .battle_name = ctx.battleName() };
    if (has_logger and battle_logs) ctx.gate = keeper.gate();
    if (battle_logs and !names.report().checked(active.selection.client_version)) {
        ctx.events.say(.info, "Battle scores haven't been checked for {s} yet. If a battle folder's score doesn't match the game's results screen, report it.", .{active.selection.client_version});
    }

    const console = ctx.flags.console orelse try ctx.events.prompter.yesNo("Show the server console?", current.answers.show_console);
    const logs = ctx.flags.logs orelse try ctx.events.prompter.yesNo("Save server logs?", current.answers.save_logs);
    const summary = ctx.flags.summary orelse current.answers.show_summary;
    // For this run only, never saved: the save below compares the saved choice, not this one.
    const shown_summary = ctx.flags.summary_once orelse summary;
    if (console != current.answers.show_console or logs != current.answers.save_logs or summary != current.answers.show_summary) {
        current.answers.show_console = console;
        current.answers.save_logs = logs;
        current.answers.show_summary = summary;
        try state_mod.save(io, root, current);
    }

    var battles: Battles = .{ .fields = null, .show = shown_summary, .tracker = .{ .allocator = ctx.allocator }, .logger = if (has_logger) &keeper else null };
    try stopIfAsked(ctx);
    if (battle_logs) {
        shown.step(.filing);
        // The report description first: the tidy names battle folders with it.
        battles.fields = battlereport.loadFields(ctx.allocator, io, try ctx.layout.serverCode(ctx.allocator, io, active.selection), battlereport.fieldsPathFor(ctx.allocator, active.selection), names.report());
        try tidyBattleLogs(ctx, root, names, battles.fields);
        battles.tracker = try trackBattles(ctx);
    }
    try stopIfAsked(ctx);
    shown.step(.servers);
    const helper = try servers.startFor(sctx, if (console) .new_console else .hidden, logs, values);
    // From here on, anything that fails stops the servers again. Once the game has been
    // started, everyone is saved first.
    var played = false;
    errdefer {
        if (ctx.system.exitCode(helper) == null) shown.phase(.stopping);
        const saved = servers.stopSaved(sctx, helper, ctx.program.pid, played) catch false;
        // Nobody could have played before the game was launched: nothing to save. Already
        // stopped (`endLive` failed after the stop): what was said about saving stands.
        if (shown.state.phase != .stopped) shown.stopped(if (played) saved else null);
    }
    if (battle_logs) battles.session = try nameSession(ctx, root);
    try lock.update(io, root, .{ .command = .run, .pid = ctx.program.pid, .program = std.fs.path.basename(ctx.program.path), .helper = helper });
    try servers.waitReady(sctx, helper, ports, logs);
    ctx.events.say(.success, "The servers are ready.", .{});
    if (zift.stopRequested()) return error.Interrupted;
    try stopIfAsked(ctx);
    shown.state.since = ctx.system.unixNow();
    shown.step(.game);

    var status_watch: ?loggersetup.StatusWatch = null;
    // Where the game server writes its battle logs: data\logs for Battle-stats.
    const battle_folder = try ctx.battleRoot(ctx.allocator);
    if (description.logger == .bundled) {
        // The patch's own logger is told where the game server writes, as the author's Play does,
        // and its status file is read as a kept logger's is. Its question about an older logger
        // never comes up here, so it counts as answered.
        status_watch = .{
            .since_unix = 0,
            .game_folder = installed.folder,
            .game_version = where.game_version,
            .answered = where.game_version,
            .refused = "",
            .node_warned = try loggersetup.nodeMissing(loggerContext(ctx), installed.folder, active.selection.source),
            .bundled = true,
        };
        tellBundled(ctx, installed.folder, battle_folder) catch |err| {
            if (err == error.OutOfMemory) return err;
            ctx.events.say(.warning, "The combat logger couldn't be told where the battle logs are, so it may not save this session's battles.", .{});
            words.report(ctx.events, err);
        };
    } else if (logger_kept) {
        // Upstream remielle writes no battle logs for the logger to find.
        if (battle_logs) logger_mod.tellServer(ctx.allocator, io, installed.folder, battle_folder) catch |err| {
            if (err == error.OutOfMemory) return err;
            ctx.events.say(.warning, "The combat logger couldn't be told where the battle logs are, so it may not save this session's battles.", .{});
            words.report(ctx.events, err);
        };
        status_watch = .{
            .since_unix = 0,
            .game_folder = installed.folder,
            .game_version = where.game_version,
            .answered = current.logger_answered,
            .refused = current.logger_refused,
            .node_warned = try loggersetup.beforeLaunch(loggerContext(ctx), current, where, node_said),
        };
    }
    // Play's card mustn't call a logger active that can't make its files.
    if (status_watch) |watch| {
        shown.state.node_missing = watch.node_warned;
        shown.send();
    }
    // On Kaysanrooms a client update makes the game clear its voices as it starts (held-voices spec).
    const voices: ?liveaudio.Paths = if (livesetup.importsVoices(current)) try liveaudio.paths(ctx.allocator, installed.folder, installed.exe_name) else null;
    const clears = if (voices) |p| try heldvoices.begin(ctx.allocator, io, ctx.events, p) else false;
    try launch.start(ctx.allocator, ctx.system, ctx.events, ctx.layout.root, installed, try sourcetable.launcherFor(ctx.allocator, active.selection.source, active.selection.client_version));
    played = true;
    live.since_unix = ctx.system.unixNow() - 5;
    if (status_watch) |*watch| watch.since_unix = live.since_unix;
    // Something failing after the swap: the live audio comes out if the game has closed.
    errdefer endLive(ctx, &live, installed, false, &shown) catch {};
    var held: ?heldvoices.Watch = if (voices) |p| .init(io, p, clears, live.since_unix) else null;
    defer stopHeld(ctx, &held);
    // Live audio, which has the only other job, isn't used on this server.
    if (held) |*watch| ctx.system.repeat(watch.job(), heldvoices.Watch.every_ms) catch |err|
        ctx.events.note("The voices aren't watched this time ({s}).", .{@errorName(err)});
    const ended = try play(ctx, sctx, root, helper, installed, names, if (battle_logs) &battles else null, &live, if (held) |*watch| watch else null, if (status_watch) |*watch| watch else null, &shown);
    stopHeld(ctx, &held);
    // Stopping the servers kicks everyone: from here on only `endLive` touches the files.
    stopWatch(ctx, &live);
    switch (ended) {
        .stop => {
            shown.phase(.stopping);
            shown.stopped(try servers.stopSaved(sctx, helper, ctx.program.pid, true));
            try endLive(ctx, &live, installed, true, &shown);
        },
        .never_started => {
            played = false;
            return launch.explainNeverStarted(ctx.allocator, ctx.events, ctx.layout.root, installed, active.selection.source, active.selection.client_version);
        },
        .servers_ended => |code| {
            shown.stopped(false);
            const explained = servers.explainEnding(sctx, serve.Ending.fromExitCode(code), logs);
            try endLive(ctx, &live, installed, true, &shown);
            if (battle_logs) {
                battles.showNew(ctx, ctx.allocator, names, true);
                battles.summarize(ctx, root);
            }
            return explained;
        },
    }
    if (battle_logs) {
        battles.showNew(ctx, ctx.allocator, names, true);
        battles.summarize(ctx, root);
    }
}

/// Makes `battle_folder` and writes it into the bundled logger's `server-logs.txt` in the game folder.
fn tellBundled(ctx: Context, game_folder: []const u8, battle_folder: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(ctx.io, battle_folder);
    try logger_mod.tellServer(ctx.allocator, ctx.io, game_folder, battle_folder);
}

fn notSetUp(ctx: Context) error{Reported} {
    ctx.events.say(.failure, "ZZZPSTools isn't set up yet. Run `ZZZPSTools setup` first.", .{});
    return error.Reported;
}

/// Before anything starts or changes: this server is installed and built, but playing it isn't ready yet.
fn notPlayable(ctx: Context, source: sourcetable.Source) error{Reported} {
    ctx.events.say(.failure, "Playing on {s} isn't ready in this version of ZZZPSTools yet, so nothing was started.", .{source.name()});
    ctx.events.say(.info, "It's installed and built; playing it comes in a later update. Until then, run Setup and pick Battle-stats to play.", .{});
    return error.Reported;
}

/// A front end's Stop before the game is launched: `error.Interrupted`, as Ctrl+C then.
fn stopIfAsked(ctx: Context) !void {
    if (ctx.events.stopAsked()) return error.Interrupted;
}

/// Battle-stats only: a summary of each battle as it ends (spec section 9.6), and its logs
/// filed into the session's folder (battle-log folders spec 3.3).
const Battles = struct {
    /// Where the numbers sit in a report; null when the server source doesn't say.
    fields: ?battlereport.Fields,
    /// The last battle summarized: summaries go in order, each once.
    shown: u32 = 0,
    /// Whether summaries are on; b turns them off or on.
    show: bool,
    /// Which battles are finished at each look, to summarize and to file.
    tracker: battlelogs.Tracker,
    /// The session folder in data\logs that this session's battles go into, named when the
    /// servers started. It's made when the first one is filed.
    session: []const u8 = "",
    /// The last look couldn't look in data\logs, so something of the session may still be
    /// loose there: the session stays in state.zon.
    unchecked: bool = false,
    /// The kept combat logger's gate, told at each look whether the game is running.
    logger: ?*logger_mod.Logger = null,

    /// Shows the summary of each battle finished since the last look, then files each one,
    /// whether summaries are on or off. `last`: the servers have stopped, so every loose battle
    /// of the session is finished. A problem is tried again at the next look; at the last, it's
    /// said. What it reads is allocated with `allocator`.
    fn showNew(self: *Battles, ctx: Context, allocator: std.mem.Allocator, names: names_mod.Names, last: bool) void {
        self.look(ctx, allocator, names, last) catch |err| {
            if (!last) return;
            self.unchecked = true;
            ctx.events.say(.warning, "The battle logs in data\\{s} couldn't be put into their folders, so some may still be there. ZZZPSTools tries again at the next run.", .{ctx.battleName()});
            words.report(ctx.events, err);
        };
    }

    fn look(self: *Battles, ctx: Context, allocator: std.mem.Allocator, names: names_mod.Names, last: bool) !void {
        const folder = try ctx.battleRoot(allocator);
        var logs = std.Io.Dir.cwd().openDir(ctx.io, folder, .{ .iterate = true }) catch |err| switch (err) {
            // No battle logs yet.
            error.FileNotFound => return,
            else => |e| return e,
        };
        defer logs.close(ctx.io);
        // Summaries and filing go by the same look, and a battle is summarized before it's filed.
        const numbers = try self.tracker.due(allocator, ctx.io, logs, last);
        self.showSummaries(ctx, allocator, names, logs, numbers);
        try self.fileFinished(ctx, allocator, names, .{ .dir = logs, .path = folder }, numbers, last);
    }

    /// Shows, in order, the summary of each of the finished battles `numbers` that's next. A
    /// missing battle stops the rest (a known leftover). Filing never does: a battle filed
    /// earlier, while one before it was still missing, is passed over without its summary.
    fn showSummaries(self: *Battles, ctx: Context, allocator: std.mem.Allocator, names: names_mod.Names, logs: std.Io.Dir, numbers: []const u32) void {
        while (true) {
            const battle = self.shown + 1;
            const finished = std.mem.indexOfScalar(u32, numbers, battle) != null;
            if (!finished and !self.tracker.done.contains(battle)) return;
            self.shown = battle;
            // A late loadout's battle was summarized with its report.
            if (!finished or !self.tracker.hasReport(ctx.io, logs, battle)) continue;
            // Battles that end while summaries are off aren't shown later; their logs are still filed.
            if (!self.show) continue;
            const text = battlereport.describe(allocator, ctx.io, logs, battle, self.fields, names) catch return;
            ctx.events.say(.info, "{s}", .{text});
        }
    }

    /// Files each of the finished battles `numbers` into the session's folder. One that can't
    /// be filed stays loose and is tried again at the next look; at the last, it's said once.
    /// The session folder is only kept once a battle is filed into it.
    fn fileFinished(self: *Battles, ctx: Context, allocator: std.mem.Allocator, names: names_mod.Names, logs: battlelogs.Place, numbers: []const u32, last: bool) !void {
        if (numbers.len == 0) return;
        const path = try std.fs.path.join(allocator, &.{ logs.path, self.session });
        const status = logs.dir.createDirPathStatus(ctx.io, self.session, .default_dir) catch |err| {
            if (last) for (numbers) |number| self.unfiled(ctx, number, .{ .failed = err });
            return;
        };
        const filed = self.fileInto(ctx, allocator, names, logs, path, numbers, last);
        if (status == .created and !filed) logs.dir.deleteDir(ctx.io, self.session) catch {};
    }

    /// `fileFinished` into the session folder at `path`, there now. Whether any was filed.
    fn fileInto(self: *Battles, ctx: Context, allocator: std.mem.Allocator, names: names_mod.Names, logs: battlelogs.Place, path: []const u8, numbers: []const u32, last: bool) bool {
        var session = logs.dir.openDir(ctx.io, self.session, .{ .iterate = true }) catch |err| {
            if (last) for (numbers) |number| self.unfiled(ctx, number, .{ .failed = err });
            return false;
        };
        defer session.close(ctx.io);
        const into: battlelogs.Place = .{ .dir = session, .path = path };
        const filer: battlelogs.Filer = .{ .allocator = allocator, .io = ctx.io, .names = names, .fields = self.fields, .gate = ctx.gate };
        var filed = false;
        for (numbers) |number| {
            // The server may still be writing it, or another program may have it open, so it's
            // tried again at the next look. A different file already in its folder is never
            // replaced, so at the last look it's a problem. Only the files this look found
            // settled are taken: one the server made since waits until it settles.
            const outcome = filer.fileOnly(logs, into, number, true, self.tracker.taking(number, last)) catch |err| {
                if (last) self.unfiled(ctx, number, .{ .failed = err });
                continue;
            };
            switch (outcome) {
                .filed => {
                    filed = true;
                    self.tracker.done.put(self.tracker.allocator, number, {}) catch {};
                    _ = self.tracker.failed.swapRemove(number);
                },
                .differs => if (last) self.unfiled(ctx, number, .changed),
                .clash => |found| if (last) self.unfiled(ctx, number, .{ .clash = .{ .session = self.session, .found = found } }),
                .nothing => {},
            }
        }
        return filed;
    }

    /// Says, once per battle, that battle `number` couldn't be filed, and why.
    fn unfiled(self: *Battles, ctx: Context, number: u32, why: Why) void {
        if (self.tracker.failed.contains(number)) return;
        self.tracker.failed.put(self.tracker.allocator, number, {}) catch {};
        sayUnfiled(ctx.events, ctx.battleName(), number, why);
    }

    /// The end of the session: where its battle logs are, and how many couldn't be filed. A
    /// battle filed whose late loadout couldn't be counts in both. With nothing of the session
    /// left loose, state.zon lets go of it.
    fn summarize(self: *Battles, ctx: Context, root: std.Io.Dir) void {
        const done = self.tracker.done.count();
        if (done > 0) ctx.events.say(.info, "This session's {d} battle log{s} {s} in data\\{s}\\{s}.", .{ done, if (done == 1) "" else "s", if (done == 1) "is" else "are", ctx.battleName(), self.session });
        const failed = self.tracker.failed.count();
        if (failed > 0) ctx.events.say(.info, "{d} couldn't be filed and {s} still in data\\{s}; ZZZPSTools tries again at the next run.", .{ failed, if (failed == 1) "is" else "are", ctx.battleName() });
        if (failed > 0 or self.unchecked) return;
        // A session left in state.zon does no harm: the next run finds nothing of it loose, and
        // replaces it when its servers start.
        rememberSession(ctx, root, null) catch {};
    }
};

/// Why a battle couldn't be filed.
const Why = union(enum) {
    /// Something went wrong: a file another program holds open, a folder that can't be made.
    failed: anyerror,
    /// One of its files kept changing while it was copied, so the copy didn't match.
    changed,
    /// A different file of that name is already in its battle folder in the session folder
    /// `session`, and is never replaced.
    clash: struct { session: []const u8, found: battlelogs.Clash },
};

/// Says that battle `number`'s logs couldn't be put into their folder, and why.
fn sayUnfiled(events: Events, folder: []const u8, number: u32, why: Why) void {
    events.say(.warning, "Battle {d}'s logs couldn't be put into their folder, so they're still in data\\{s}. ZZZPSTools tries again at the next run.", .{ number, folder });
    sayWhy(events, folder, why);
}

/// Says why a battle couldn't be filed, and for a different file in its battle folder, what to do.
fn sayWhy(events: Events, folder: []const u8, why: Why) void {
    switch (why) {
        .failed => |err| words.report(events, err),
        .changed => events.say(.info, "One of its files kept changing while it was copied, so the copy didn't match it.", .{}),
        .clash => |clash| {
            events.say(.info, "A different {s} is already in its battle folder, data\\{s}\\{s}\\{s}, and ZZZPSTools never replaces a file there.", .{ clash.found.file, folder, clash.session, clash.found.folder });
            events.say(.info, "Compare the two files, then move the one directly in data\\{s} somewhere else, or delete whichever is wrong.", .{folder});
        },
    }
}

/// Notes the battle files already loose in data\logs when the servers start, so this
/// session's are told apart from them. When data\logs can't be looked in, that's said, and
/// nothing is noted: run carries on.
fn trackBattles(ctx: Context) !battlelogs.Tracker {
    var logs = std.Io.Dir.cwd().openDir(ctx.io, try ctx.battleRoot(ctx.allocator), .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return battlelogs.Tracker.init(ctx.allocator, ctx.io, null),
        else => |e| return untracked(ctx, e),
    };
    defer logs.close(ctx.io);
    return battlelogs.Tracker.init(ctx.allocator, ctx.io, logs) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => |e| return untracked(ctx, e),
    };
}

/// `trackBattles` couldn't look in data\logs: said, and nothing is noted.
fn untracked(ctx: Context, err: anyerror) battlelogs.Tracker {
    ctx.events.say(.warning, "ZZZPSTools couldn't look in data\\{s} before the servers started, so a battle log left there from an earlier session may be shown and filed as one of this session's.", .{ctx.battleName()});
    words.report(ctx.events, err);
    return .{ .allocator = ctx.allocator };
}

/// The session folder's name: when the servers started, in local time, with ` (2)` ... when
/// it's taken in data\logs. It's kept in state.zon until the session's battles are all filed.
fn nameSession(ctx: Context, root: std.Io.Dir) ![]const u8 {
    var buffer: [19]u8 = undefined;
    const wanted = battlelogs.sessionName(&buffer, ctx.system.localTime(ctx.system.unixNow()));
    const logs: ?std.Io.Dir = std.Io.Dir.cwd().openDir(ctx.io, try ctx.battleRoot(ctx.allocator), .{}) catch |err| switch (err) {
        error.FileNotFound => null,
        else => |e| return e,
    };
    defer if (logs) |dir| dir.close(ctx.io);
    const session = try battlelogs.freeName(ctx.allocator, ctx.io, logs, wanted);
    try rememberSession(ctx, root, session);
    return session;
}

fn rememberSession(ctx: Context, root: std.Io.Dir, session: ?[]const u8) !void {
    state_mod.turn.lockUncancelable(ctx.io);
    defer state_mod.turn.unlock(ctx.io);
    // Read again: the menus, or ctl in another window, may have changed it since run started.
    var current = try state_mod.load(ctx.allocator, ctx.io, root);
    current.battle_session = session;
    try state_mod.save(ctx.io, root, current);
}

/// The game folder should hold the client version the installed build is for. A version that can't
/// be read is refused; a known one that differs is started only when the player says so.
fn checkClient(ctx: Context, installed: state_mod.Game, selection: catalog.Entry, current: state_mod.State) ![]const u8 {
    try game.refuseUnfinished(ctx.io, ctx.events, installed.folder);
    const identity = zift.detectIdentity(ctx.allocator, ctx.io, installed.folder) catch |err| {
        if (err == error.OutOfMemory) return err;
        ctx.events.say(.failure, "Can't open the game folder {s}.", .{installed.folder});
        words.report(ctx.events, err);
        return error.Reported;
    };
    const version = if (identity) |found| found.version else "";
    const same = std.mem.eql(u8, version, selection.client_version);
    const again = "Run `ZZZPSTools setup` again: it can update the game with an update file (.ziff or hdiff package), or install a version for this game.";
    if (!same) {
        if (version.len == 0) {
            ctx.events.say(.failure, "Can't tell which version the game in {s} is.", .{installed.folder});
            ctx.events.say(.info, again, .{});
            return error.Reported;
        }
        // An update in steps that stopped: the game can't connect until it carries on (stepped-updates spec 3.8).
        if (game.stoppedUpdate(current, version)) |record| {
            game.sayStoppedUpdate(ctx.events, .failure, record, version);
            return error.Reported;
        }
    }
    // A pinned server's game is checked every time, and one that isn't its client is never started anyway.
    try checkPinnedClient(ctx, installed, version, selection);
    if (!same) {
        // A known version that differs can be started anyway (spec 3.8): a build installed on purpose
        // for another version, or a game the official launcher updated.
        ctx.events.say(.warning, "The game is {s}, but the installed server is for {s}.", .{ version, selection.client_version });
        ctx.events.say(.info, "The game most likely won't connect to it.", .{});
        ctx.events.say(.info, again, .{});
        if (!try ctx.events.prompter.yesNo("Start anyway?", false)) return error.Aborted;
    }
    const exe = try std.fs.path.join(ctx.allocator, &.{ installed.folder, installed.exe_name });
    _ = std.Io.Dir.cwd().statFile(ctx.io, exe, .{}) catch {
        ctx.events.say(.failure, "The game's program, {s}, isn't in {s}.", .{ installed.exe_name, installed.folder });
        return error.Reported;
    };
    return version;
}

/// For a server that pins the game's GameAssembly.dll (spec 7b): the game in `installed` against
/// the pin in the installed source, for its version and its file. Any version that isn't the
/// commit's, even one with the same numbers, is refused: "Start anyway?" is never offered there.
/// Does nothing for a server with no pin.
fn checkPinnedClient(ctx: Context, installed: state_mod.Game, version: []const u8, selection: catalog.Entry) !void {
    const pattern = sourcetable.of(selection.source).client_pin orelse return;
    try clientpin.checkGame(ctx.allocator, ctx.io, ctx.events, try ctx.layout.serverSource(ctx.allocator, ctx.io, selection), installed.folder, version, selection);
    if (std.mem.eql(u8, version, selection.client_version)) return;
    const pin_file = try sourcetable.named(ctx.allocator, pattern, selection.client_version);
    return clientpin.refuse(ctx.events, selection.source, selection.client_version, installed.folder, selection.server.commit, pin_file, .{ .other_version = version });
}

/// Whether the logger in `game_folder` will have Node.js, as `status` looks. Changes nothing.
fn nodeThere(ctx: Context, game_folder: []const u8) !bool {
    return logger_mod.nodeThere(ctx.allocator, ctx.io, ctx.system, ctx.layout, game_folder);
}

fn loggerContext(ctx: Context) loggersetup.Context {
    return .{ .allocator = ctx.allocator, .io = ctx.io, .layout = ctx.layout, .net = ctx.net, .events = ctx.events, .system = ctx.system };
}

/// Reinstalls the patch files if one is missing or isn't the installed version. A combat logger
/// in place of thaumiel.dll, one that's gone, and one that doesn't fit the game are asked about
/// (complete-logger spec 3.4); on Upstream remielle a logger is never used, nor asked about
/// (gui-design spec 10). Whether a logger is kept for this run.
fn checkPatch(ctx: Context, root: std.Io.Dir, current: *state_mod.State, where: loggersetup.Where) !bool {
    const installed = where.game;
    const was = current.*;
    const swaps = loggerContext(ctx);
    const source = current.active.?.selection.source;
    const logger = sourcetable.of(source).logger;
    if (logger == .bundled) {
        // Its logger is part of the patch: a player's own thaumiel.dll is left alone, and so is the stored choice.
        if (ctx.flags.logger != null) ctx.events.say(.info, "On {s}, the combat logger is part of the patch, so `--logger` and `--no-logger` change nothing.", .{source.name()});
    } else {
        const allowed = loggersetup.allowed(current.*);
        if (ctx.flags.logger) |on| {
            // `--logger` is refused on Upstream; `--no-logger` has nothing to add to what follows there.
            if (on) try loggersetup.turnOn(swaps, root, current, where) else if (allowed) try loggersetup.turnOff(swaps, root, current, where);
        }
        if (logger.replacesPlayerDll()) {
            try loggersetup.leaveUpstream(swaps, root, current, where);
        } else if (try game.checkFile(ctx.allocator, ctx.io, installed.folder, current.patch_files, "thaumiel.dll")) |dll| {
            if (dll.missing and current.combat_logger) {
                _ = try loggersetup.offerBack(swaps, root, current, where);
            } else {
                const path = try std.fs.path.join(ctx.allocator, &.{ installed.folder, "thaumiel.dll" });
                current.combat_logger = false;
                if (!dll.missing and logger_mod.isLogger(ctx.allocator, ctx.io, path)) try loggersetup.askKeep(swaps, root, current, where);
            }
        } else if (ctx.flags.logger orelse true) {
            // `--no-logger` has just tried, and said so if it couldn't.
            try loggersetup.keepCopy(swaps, current.*, where);
        }
    }
    // `run` has an active build, and `where.patch_dir` is its patch.
    const files = try sourcetable.gameFiles(ctx.allocator, current.active.?.selection.source, current.active.?.selection.client_version);
    const problem = try game.checkPatch(ctx.allocator, ctx.io, installed.folder, files, current.patch_files) orelse {
        if (current.combat_logger != was.combat_logger or current.patch_files.ptr != was.patch_files.ptr) try state_mod.save(ctx.io, root, current.*);
        if (logger.keepsPlayerDll()) try loggersetup.checkVersion(swaps, root, current, where);
        return logger != .bundled and current.combat_logger;
    };
    ctx.events.say(.info, "{s} in the game folder is {s}, so the patch is being reinstalled...", .{ problem.name, if (problem.missing) "missing" else "not the installed version" });
    const patch = game.installPatch(ctx.allocator, ctx.io, where.patch_dir, installed.folder, files, if (logger == .bundled) null else state_mod.loggerHash(current.*)) catch |err| switch (err) {
        error.PatchFilesMissing => return game.explainAntivirusFor(ctx.allocator, ctx.events, installed.folder, ctx.layout.root, current.active.?.selection.source, current.active.?.selection.client_version),
        else => |e| return e,
    };
    current.patch_files = patch.files;
    // Battle-stats' choice stays as stored while a server with its own logger is in use.
    if (logger != .bundled) current.combat_logger = patch.logger_kept;
    try state_mod.save(ctx.io, root, current.*);
    if (logger.keepsPlayerDll()) try loggersetup.checkVersion(swaps, root, current, where);
    return logger != .bundled and current.combat_logger;
}

/// The server numbers battle logs from 1 again each time it starts, so before the servers
/// start (battle-log folders spec 3.5 and 3.6):
/// - the older flat session folders are filed once, when the reports can be read (`fields`);
/// - each battle left loose in data\logs is filed. One already filed somewhere goes the way
///   of its copies: the gate decides whether its loose files go, and a problem is only a
///   warning. One that isn't goes into the session state.zon names, or else into a new one
///   named after when its files were written. If one of those can't be filed, run stops
///   here: the new session would overwrite it.
/// A data\logs that's there but can't be looked in stops run too: what's in it can't be checked.
fn tidyBattleLogs(ctx: Context, root: std.Io.Dir, names: names_mod.Names, fields: ?battlereport.Fields) !void {
    const path = try ctx.battleRoot(ctx.allocator);
    var dir = std.Io.Dir.cwd().openDir(ctx.io, path, .{ .iterate = true }) catch |err| switch (err) {
        // The first run: nothing to tidy.
        error.FileNotFound => return,
        else => |e| return stopUnchecked(ctx, e),
    };
    defer dir.close(ctx.io);
    const logs: battlelogs.Place = .{ .dir = dir, .path = path };
    var work: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer work.deinit();
    const filer: battlelogs.Filer = .{ .allocator = work.allocator(), .io = ctx.io, .names = names, .fields = fields, .gate = ctx.gate };

    // Names made here are kept for good, so the older folders wait for a description to read
    // the reports with.
    if (fields != null) fileOlder(ctx, filer, logs) catch |err| switch (err) {
        error.OutOfMemory => return err,
        // Only a warning: the loose battles below are still checked.
        else => |e| {
            ctx.events.say(.warning, "ZZZPSTools couldn't look through the older session folders in data\\{s}, so their battle logs weren't put into battle folders. ZZZPSTools tries again at the next run.", .{ctx.battleName()});
            words.report(ctx.events, e);
        },
    };

    const numbers = battlelogs.looseBattles(filer.allocator, ctx.io, dir) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => |e| return stopUnchecked(ctx, e),
    };
    var unfiled: std.ArrayList(u32) = .empty;
    for (numbers) |number| {
        // One whose files can't be read isn't known to be filed: it's filed below, or else run stops.
        const session = filer.filedIn(dir, number) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        };
        if (session) |found| fileFiled(ctx, filer, logs, found, number) else try unfiled.append(filer.allocator, number);
    }
    if (unfiled.items.len > 0) try fileUnfiled(ctx, root, filer, logs, unfiled.items);
}

/// Files the older flat session folders in data\logs once (spec 3.6), and says what it did.
fn fileOlder(ctx: Context, filer: battlelogs.Filer, logs: battlelogs.Place) !void {
    const older = try battlelogs.fileOlderFolders(filer, logs);
    if (older.battles > 0) ctx.events.say(.info, "Your earlier battle logs ({d} in {d} session{s}) were put into battle folders, one per battle.", .{ older.battles, older.sessions, if (older.sessions == 1) "" else "s" });
    for (older.problems) |folder| {
        ctx.events.say(.warning, "Some battle logs in data\\{s}\\{s} couldn't be put into battle folders, so they're still there. Another program may have one open; ZZZPSTools tries again at the next run.", .{ ctx.battleName(), folder });
    }
}

/// data\logs is there but couldn't be opened or listed, so the battles left loose in it can't
/// be checked. run stops before the servers start: the new session could overwrite them.
fn stopUnchecked(ctx: Context, err: anyerror) error{Reported} {
    ctx.events.say(.failure, "The battle logs in data\\{s} couldn't be checked, so the servers weren't started: the new session could overwrite them.", .{ctx.battleName()});
    words.report(ctx.events, err);
    ctx.events.say(.info, close_and_run_again, .{});
    return error.Reported;
}

/// What to do after the tidy stops run.
const close_and_run_again = "Close anything that has it open, then run `ZZZPSTools run` again.";

/// Files battle `number`, already filed in the session folder `session`, there again: its
/// copies are found, and the gate decides whether its loose files go. A loose file that isn't
/// the copy stays. A problem is said and passed over: the copies are safe.
fn fileFiled(ctx: Context, filer: battlelogs.Filer, logs: battlelogs.Place, session: []const u8, number: u32) void {
    const outcome = fileInSession(filer, logs, session, number) catch |err| return sayUnfiled(ctx.events, ctx.battleName(), number, .{ .failed = err });
    switch (outcome) {
        .differs => sayUnfiled(ctx.events, ctx.battleName(), number, .changed),
        .clash => |found| sayUnfiled(ctx.events, ctx.battleName(), number, .{ .clash = .{ .session = session, .found = found } }),
        .filed, .nothing => {},
    }
}

/// `Filer.file` of battle `number`, loose in data\logs, into its session folder `session` there.
fn fileInSession(filer: battlelogs.Filer, logs: battlelogs.Place, session: []const u8, number: u32) !battlelogs.Outcome {
    var dir = try logs.dir.openDir(filer.io, session, .{ .iterate = true });
    defer dir.close(filer.io);
    const path = try std.fs.path.join(filer.allocator, &.{ logs.path, session });
    return filer.file(logs, .{ .dir = dir, .path = path }, number, true);
}

/// Files the battles `numbers`, loose in data\logs with no copy anywhere, into the session
/// state.zon names (made if missing), or else into a new one named after the earliest of
/// their files' times. One that can't be filed stops run.
fn fileUnfiled(ctx: Context, root: std.Io.Dir, filer: battlelogs.Filer, logs: battlelogs.Place, numbers: []const u32) !void {
    const first = numbers[0];
    // A name that isn't a session's (state.zon edited by hand) could lead out of data\logs.
    const recorded = (try state_mod.load(filer.allocator, ctx.io, root)).battle_session;
    // state.zon holds one session for every server: it counts only when its folder is in this server's battle root.
    const usable = recorded != null and battlelogs.isSessionName(recorded.?) and (if (logs.dir.statFile(ctx.io, recorded.?, .{})) |_| true else |_| false);
    const session = if (usable) recorded.? else blk: {
        const since = battlelogs.earliest(ctx.io, logs.dir, numbers) catch |err| return stopUnfiled(ctx, logs.dir, first, .{ .failed = err });
        var buffer: [19]u8 = undefined;
        const wanted = battlelogs.sessionName(&buffer, ctx.system.localTime(since));
        break :blk battlelogs.freeName(filer.allocator, ctx.io, logs.dir, wanted) catch |err| return stopUnfiled(ctx, logs.dir, first, .{ .failed = err });
    };
    const status = logs.dir.createDirPathStatus(ctx.io, session, .default_dir) catch |err| return stopUnfiled(ctx, logs.dir, first, .{ .failed = err });
    var filed: usize = 0;
    // No empty session folder is left behind.
    defer if (status == .created and filed == 0) logs.dir.deleteDir(ctx.io, session) catch {};
    var dir = logs.dir.openDir(ctx.io, session, .{ .iterate = true }) catch |err| return stopUnfiled(ctx, logs.dir, first, .{ .failed = err });
    defer dir.close(ctx.io);
    const into: battlelogs.Place = .{ .dir = dir, .path = try std.fs.path.join(filer.allocator, &.{ logs.path, session }) };
    for (numbers) |number| {
        const outcome = filer.file(logs, into, number, true) catch |err| return stopUnfiled(ctx, logs.dir, number, .{ .failed = err });
        switch (outcome) {
            .filed => filed += 1,
            .differs => return stopUnfiled(ctx, logs.dir, number, .changed),
            .clash => |found| return stopUnfiled(ctx, logs.dir, number, .{ .clash = .{ .session = session, .found = found } }),
            // Gone since data\logs was read.
            .nothing => {},
        }
    }
    if (filed > 0) ctx.events.say(.info, "The last session's {d} battle log{s}, left in data\\{s}, {s} filed into data\\{s}\\{s}.", .{ filed, if (filed == 1) "" else "s", ctx.battleName(), if (filed == 1) "was" else "were", ctx.battleName(), session });
}

/// Battle `number`, loose in `logs` with no copy anywhere, couldn't be filed, for `why`. run
/// stops before the servers start, so the new session can't overwrite it.
fn stopUnfiled(ctx: Context, logs: std.Io.Dir, number: u32, why: Why) error{Reported} {
    var buffer: [48]u8 = undefined;
    const report = std.fmt.bufPrint(&buffer, "endbattle_{d}.pb", .{number}) catch unreachable;
    const lone = if (logs.statFile(ctx.io, report, .{})) |_| false else |_| true;
    ctx.events.say(.failure, "Battle {d} of the last session (endbattle_{d}{s}) couldn't be put into its folder in data\\{s}, so the servers weren't started: the new session would overwrite it.", .{ number, number, if (lone) "_loadout.json" else ".pb", ctx.battleName() });
    sayWhy(ctx.events, ctx.battleName(), why);
    if (why == .clash) {
        ctx.events.say(.info, "Then run `ZZZPSTools run` again.", .{});
    } else {
        ctx.events.say(.info, close_and_run_again, .{});
    }
    return error.Reported;
}

const Ended = union(enum) {
    /// Stop the servers: the game closed, or the player asked.
    stop,
    /// The game never appeared.
    never_started,
    /// The server helper ended by itself, with this exit code.
    servers_ended: u32,
};

/// `run`'s state for a front end that shows it (`Events.runState`); the terminal ignores it.
const Shown = struct {
    events: Events,
    state: RunState = .{},
    /// Live audio once `prepareLive` has made it: the state's live fields come from it.
    live: ?*const Live = null,
    /// `endLive` is waiting for the game to close to take the live audio out.
    putting_back: bool = false,
    last: ?RunState = null,

    /// Works out `live_on`, `live`, `language` and `replaced` again, then sends the state unless it equals the last one sent.
    fn send(self: *Shown) void {
        if (self.live) |session| {
            self.state.live_on = if (session.set_up) session.on else null;
            self.state.live = liveStage(session.*, self.state.phase, self.state.game, self.putting_back);
            // With live audio not going in any more, there's nothing to wait for.
            const shows = switch (self.state.phase) {
                .running, .confirm_stop => session.planned,
                .starting, .stopping, .stopped => false,
            };
            self.state.language = if (shows) session.language else null;
            self.state.replaced = if (shows) session.replaced else null;
        }
        if (self.last) |last| if (std.meta.eql(last, self.state)) return;
        self.last = self.state;
        self.events.runState(self.state);
    }

    fn step(self: *Shown, now: RunState.Step) void {
        self.state.step = now;
        self.send();
    }

    fn phase(self: *Shown, to: RunState.Phase) void {
        self.state.phase = to;
        self.send();
    }

    /// The servers have stopped; `saved` says whether every player was saved first.
    fn stopped(self: *Shown, saved: ?bool) void {
        self.state.phase = .stopped;
        self.state.saved = saved;
        self.send();
    }
};

/// Live audio's stage for the state report (live-audio spec 3.3).
fn liveStage(live: Live, phase: RunState.Phase, game_running: bool, putting_back: bool) RunState.Live {
    if (putting_back) return .coming_out;
    if (live.swapped) return .in;
    if (!live.planned) return .no;
    return switch (phase) {
        // `v` works once the game is running.
        .running => if (game_running) .waiting else .planned,
        .starting, .confirm_stop => .planned,
        .stopping, .stopped => .no,
    };
}

/// While the game runs: keys in this window, and a look at the game and the servers
/// every 2 seconds.
/// `report` keeps `run`'s state for a front end that shows it.
fn play(ctx: Context, sctx: servers.Context, root: std.Io.Dir, helper: u32, installed: state_mod.Game, names: names_mod.Names, battles: ?*Battles, live: *Live, held: ?*heldvoices.Watch, status_watch: ?*loggersetup.StatusWatch, report: *Shown) !Ended {
    showKeys(ctx, battles, live);
    ctx.events.say(.info, "The servers also stop by themselves when the game closes.", .{});

    var watch: launch.Watch = .{ .exe_name = installed.exe_name, .launched_at = ctx.system.now() };
    live.started_at = watch.launched_at;
    var next_look: i64 = 0;
    // What each look reads is let go of before the next one, so a long session doesn't
    // keep using more memory.
    var look: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer look.deinit();
    while (true) {
        if (zift.stopRequested()) {
            zift.clearStop();
            if (try confirmStop(ctx, watch.seen, report)) return .stop;
        }
        // A front end's Stop asks nothing: everyone is saved, then the servers stop.
        if (ctx.events.stopAsked()) return .stop;
        if (ctx.system.readKey(250)) |key| switch (key) {
            'b' => if (battles) |shown| try toggleSummaries(ctx, root, shown),
            'c' => {
                try openMenus(ctx, sctx.selection.?, names);
                // The keys depend on where live audio is now.
                hearWatch(ctx, live, report);
                showKeys(ctx, battles, live);
            },
            'k' => try kick(ctx, sctx, root, null),
            'l' => if (battles != null) logs_mod.open(ctx.allocator, ctx.io, ctx.layout, ctx.system, ctx.events),
            'a' => if (live.set_up) {
                toggleLive(ctx, root, live);
                report.send();
            },
            // Only once the game is running: the swap must come after its login check.
            'v' => if (live.watch) |live_watch| putLiveIn(ctx, live, live_watch),
            'q' => if (try confirmStop(ctx, watch.seen, report)) return .stop,
            else => {},
        };
        hearWatch(ctx, live, report);
        if (held) |voices| sayHeld(ctx, voices);
        if (ctx.events.kickAsked()) |text| try kick(ctx, sctx, root, text);
        const now = ctx.system.now();
        if (now < next_look) continue;
        next_look = now + 2000;
        _ = look.reset(.retain_capacity);
        if (status_watch) |logger_status| {
            var looking = loggerContext(ctx);
            looking.allocator = look.allocator();
            logger_status.look(looking, root);
        }
        if (battles) |shown| {
            if (shown.logger) |keeper| keeper.game_running = watch.seen;
            shown.showNew(ctx, look.allocator(), names, false);
        }
        if (ctx.system.exitCode(helper)) |code| return .{ .servers_ended = code };
        switch (watch.update(now, try ctx.system.processes(look.allocator()))) {
            .none => {},
            .started => {
                ctx.events.say(.success, "The game is running.", .{});
                if (live.planned) startWatch(ctx, live, installed.exe_name);
                report.state.game = true;
                report.phase(.running);
            },
            .closed => {
                // A battle the logger was still recording can't finish now. Stopped with q while
                // the game still runs, it can.
                if (battles) |shown| if (shown.logger) |keeper| {
                    keeper.game_running = false;
                };
                report.state.game = false;
                // Live audio that's out stays out now.
                live.planned = false;
                report.send();
                ctx.events.say(.info, "The game has closed.", .{});
                return .stop;
            },
            .never_started => return .never_started,
        }
    }
}

/// The keys that work while the game runs. Shown again when the ctl menus close.
fn showKeys(ctx: Context, battles: ?*Battles, live: *const Live) void {
    ctx.events.say(.info, "While you play, press a key in this window:", .{});
    if (battles) |shown| ctx.events.say(.info, "  b  Turn battle summaries on or off (they're {s} now).", .{if (shown.show) "on" else "off"});
    ctx.events.say(.info, "  c  Change characters, W-Engines, discs, or Shiyu Defense / Deadly Assault.", .{});
    ctx.events.say(.info, "  k  Kick player. Changes are saved when a player is kicked, so this also works as a save.", .{});
    if (battles != null) ctx.events.say(.info, "  l  Open the battle-logs folder.", .{});
    if (live.set_up) ctx.events.say(.info, "  a  Turn live audio off or on (it's {s} now).", .{if (live.on) "on" else "off"});
    if (live.planned and !live.swapped) ctx.events.say(.info, "  v  Put the live audio in now.", .{});
    ctx.events.say(.info, "  q  Stop the servers. Changes are saved first.", .{});
}

/// Live audio during a session (live-audio spec 3.3).
const Live = struct {
    /// Live audio was set up, so `a` switches it.
    set_up: bool = false,
    /// Whether it's on in `state.zon`.
    on: bool = false,
    p: ?liveaudio.Paths = null,
    /// It goes in this session, after each of the game's checks.
    planned: bool = false,
    /// Live's files are in the game, or some may be, as `run` last heard.
    swapped: bool = false,
    /// It has been in this session.
    was_in: bool = false,
    /// The voice language added in the game since it last went in.
    language: ?RunState.Language = null,
    /// The voice language switched to in the game since then, whose own voices the game put over
    /// live's. Only one of these two is set: the later.
    replaced: ?RunState.Language = null,
    /// What the last put-back during the session found (`PutBack.mismatched`), for the end.
    mismatched: []const []const u8 = &.{},
    /// Seconds since 1970, a little before the launch: the check's files are newer.
    since_unix: i64 = 0,
    /// When the game was launched, and when the watch began (`System.now`).
    started_at: i64 = 0,
    watched_at: i64 = 0,
    /// Swaps it in and out while the game runs. Not in here itself: it can't be moved or copied.
    watch: ?*livewatch.Watch = null,
};

/// Gets live audio ready before the servers start: the copy brought up to date if the player
/// wants, and the beta's own files kept aside. Anything wrong is a warning, and this session
/// has no live audio.
fn prepareLive(ctx: Context, root: std.Io.Dir, current: *state_mod.State, installed: state_mod.Game) !Live {
    const set_up = current.live_audio orelse return .{};
    if (!livesetup.isBeta(installed.exe_name)) return .{};
    // Kaysanrooms with voices gets the live game's voice files put in by Setup instead.
    if (livesetup.importsVoices(current.*)) return .{};
    var live: Live = .{ .set_up = true, .on = set_up.on, .p = try liveaudio.paths(ctx.allocator, installed.folder, installed.exe_name) };
    if (!set_up.on) return live;
    live.planned = readyLive(ctx, root, current, live.p.?) catch |err| switch (err) {
        error.OutOfMemory, error.Interrupted => |e| return e,
        else => blk: {
            ctx.events.say(.warning, "Live audio is skipped this time.", .{});
            words.report(ctx.events, err);
            break :blk false;
        },
    };
    return live;
}

fn readyLive(ctx: Context, root: std.Io.Dir, current: *state_mod.State, p: liveaudio.Paths) !bool {
    const a = ctx.allocator;
    const io = ctx.io;
    const set_up = &current.live_audio.?;
    try bringCopy(ctx, root, current, p);
    if (!livecopy.isLive(io, set_up.live_folder)) {
        ctx.events.say(.warning, "The live game isn't in {s} any more, so the old copy of its audio is used. Run `ZZZPSTools live-audio` to pick it again.", .{set_up.live_folder});
    } else if (!std.mem.eql(u8, try livecopy.livePrint(a, io, set_up.live_folder), set_up.live_print)) {
        if (try ctx.events.prompter.yesNo("The live game was updated. Copy its new audio now?", true)) try refreshCopy(ctx, root, current, p);
    }
    if ((try liveaudio.filesUnder(a, io, p.live_sa)).len == 0) {
        ctx.events.say(.warning, "Live audio is skipped this time: there's no copy of the live audio. Run `ZZZPSTools live-audio on` to make one.", .{});
        return false;
    }
    const print = try liveaudio.betaPrint(a, io, p);
    // Made again when the game replaced a file since (its check downloads what doesn't match).
    if (!try liveaudio.storeCurrent(a, io, p) or !std.mem.eql(u8, print, set_up.beta_print)) {
        const bad = try liveaudio.mismatched(a, io, p, try liveaudio.betaAudio(a, io, p));
        if (bad.len != 0) {
            const first = try std.mem.join(a, ", ", bad[0..@min(bad.len, 3)]);
            ctx.events.say(.warning, "Live audio is skipped this time: the game's own audio doesn't match its file list ({s}), so the game downloads those files itself at the login screen.", .{first});
            return false;
        }
        try liveaudio.makeStore(a, io, p);
        set_up.beta_print = print;
        try state_mod.save(io, root, current.*);
    }
    return true;
}

/// Setup moved to this game folder with live audio answered no, and it was turned on later: the
/// copy in the folder used before comes along, when this one has none. When it can't, nothing is
/// changed or said here.
fn bringCopy(ctx: Context, root: std.Io.Dir, current: *state_mod.State, p: liveaudio.Paths) !void {
    const a = ctx.allocator;
    const io = ctx.io;
    const set_up = &current.live_audio.?;
    const before = set_up.game_folder;
    if (before.len == 0 or std.ascii.eqlIgnoreCase(before, p.game)) return;
    if ((try liveaudio.filesUnder(a, io, p.live_sa)).len != 0) return;
    if (win_mod.anyNamed(try ctx.system.processes(a), current.game.?.exe_name)) return;
    if (try livesetup.bringCopy(a, io, before, current.game.?, p, null) != null) return;
    // None there either.
    if ((try liveaudio.filesUnder(a, io, p.live_sa)).len == 0) return;
    set_up.game_folder = p.game;
    // The store is made anew, for this folder.
    set_up.beta_print = "";
    ctx.events.say(.info, "The live audio copy was moved here from {s}, the game folder used before.", .{before});
    try state_mod.save(io, root, current.*);
}

/// The live game was updated and the player wants its new audio: copied as setup does, with
/// the same refusals (then the old copy is used).
fn refreshCopy(ctx: Context, root: std.Io.Dir, current: *state_mod.State, p: liveaudio.Paths) !void {
    const a = ctx.allocator;
    const io = ctx.io;
    const set_up = &current.live_audio.?;
    if (try livecopy.liveRunning(ctx.system, a)) {
        ctx.events.say(.warning, "The live game is running. Close it first: its audio is only copied while it's closed.", .{});
        return;
    }
    const missing = try livecopy.copyNeeded(a, io, set_up.live_folder, p);
    if (try zift.freeSpace(io, p.game)) |free| if (free < missing + 2 * 1024 * 1024 * 1024) {
        var size_buffer: [32]u8 = undefined;
        ctx.events.say(.warning, "Live audio needs {s} free on the game's drive.", .{words.size(&size_buffer, missing + 2 * 1024 * 1024 * 1024)});
        return;
    };
    try livecopy.mirror(a, io, ctx.events, set_up.live_folder, p);
    set_up.live_print = try livecopy.livePrint(a, io, set_up.live_folder);
    // A copy in the game folder used before is outdated now.
    set_up.game_folder = p.game;
    try state_mod.save(io, root, current.*);
}

/// The game is running: from here on the watch swaps live audio in and out
/// (live-audio-kick spec). When it can't be started, this session has no live audio.
fn startWatch(ctx: Context, live: *Live, exe_name: []const u8) void {
    live.watched_at = ctx.system.now();
    live.watch = beginWatch(ctx, live, exe_name) catch |err| {
        live.planned = false;
        ctx.events.say(.warning, "Live audio is skipped this time.", .{});
        return words.report(ctx.events, err);
    };
}

fn beginWatch(ctx: Context, live: *const Live, exe_name: []const u8) !*livewatch.Watch {
    const watch = try ctx.allocator.create(livewatch.Watch);
    watch.* = .init(ctx.io, ctx.system, live.p.?, exe_name, live.since_unix);
    errdefer watch.deinit();
    try ctx.system.repeat(watch.job(), livewatch.Watch.every_ms);
    return watch;
}

/// Says what the watch did since the last time, and reports where live audio is now.
fn hearWatch(ctx: Context, live: *Live, report: *Shown) void {
    const watch = live.watch orelse return;
    sayNews(ctx, live, watch, true);
    report.send();
}

/// Says that the voices were put back, once, and notes what went wrong.
fn sayHeld(ctx: Context, watch: *heldvoices.Watch) void {
    if (watch.trouble()) |err| ctx.events.note("The voices couldn't all be held or put back ({s}).", .{@errorName(err)});
    const done = watch.news() orelse return;
    if (done.back == done.cleared) {
        ctx.events.say(.info, heldvoices.words.put_back, .{done.cleared});
    } else ctx.events.say(.info, heldvoices.words.put_back_some, .{ done.cleared, done.back });
}

/// Ends the voices' watch, if it's still on, and says what it did last.
fn stopHeld(ctx: Context, held: *?heldvoices.Watch) void {
    if (held.*) |*watch| {
        ctx.system.stopRepeat();
        sayHeld(ctx, watch);
        watch.deinit();
    } else return;
    held.* = null;
}

/// Ends the watch, if there's one, and says what it did last, without what to do next: the
/// session is ending.
fn stopWatch(ctx: Context, live: *Live) void {
    const watch = live.watch orelse return;
    ctx.system.stopRepeat();
    sayNews(ctx, live, watch, false);
    watch.deinit();
    live.watch = null;
}

/// `goes_on`: the session does, so the player can still do what some of these say.
fn sayNews(ctx: Context, live: *Live, watch: *livewatch.Watch, goes_on: bool) void {
    while (watch.next()) |news| switch (news) {
        .in => |in| {
            live.was_in = true;
            live.language = null;
            live.replaced = null;
            if (goes_on and live.planned) sayIn(ctx, in.again, in.stayed.len);
            for (in.stayed) |line| ctx.events.note("Stayed the beta's: {s}", .{line});
            if (in.again) {
                ctx.events.note("Live audio went back in {d} ms after it came out.", .{in.ms});
            } else ctx.events.note("Live audio went in {d} s after the start.", .{@divFloor(live.watched_at - live.started_at + in.ms, 1000)});
        },
        .not_in => |err| {
            ctx.events.say(.warning, "The live audio couldn't go in.", .{});
            words.report(ctx.events, err);
            live.planned = false;
        },
        // `a` pressed since: it doesn't go in at all any more.
        .early => if (live.planned) {
            if (live.was_in) {
                // Off from the next start (`a` pressed): only a kick brings it in.
                if (live.on) {
                    ctx.events.say(.warning, "Live audio isn't back in yet, because you logged in before it could go in. It goes in after the next kick or restart.", .{});
                } else ctx.events.say(.warning, "Live audio isn't back in yet, because you logged in before it could go in. It goes in after the next kick.", .{});
            } else ctx.events.say(.warning, "Live audio didn't go in, because you logged in before it could. It goes in after the next kick or restart.", .{});
        },
        .out => |out| {
            ctx.events.note("Live audio came out for the game's check in {d} ms.", .{out.ms});
            live.mismatched = copyNames(ctx.allocator, out.mismatched) catch &.{};
        },
        .left => |left| {
            if (left.len == 1) {
                ctx.events.say(.warning, "Some of the beta's own audio couldn't be put back in time (1 file), so the game may download it.", .{});
            } else ctx.events.say(.warning, "Some of the beta's own audio couldn't be put back in time ({d} files), so the game may download them.", .{left.len});
            for (left) |line| ctx.events.note("Not put back in time: {s}", .{line});
        },
        .language => |name| {
            live.language = .of(name);
            live.replaced = null;
            if (goes_on and live.planned) ctx.events.say(.info, "You added {s} voices. They're silent until the game has the rest of them: kick yourself (k), let the game download the rest on the title screen (once, 1 to 2 GB), and log in when live audio is back in.", .{name});
        },
        .replaced => |name| {
            live.replaced = .of(name);
            live.language = null;
            if (goes_on and live.planned) ctx.events.say(.info, "The game put its own {s} voices over live audio's, because the voice language was switched in the game, so they're silent until a kick: kick yourself (k), and log in when live audio is back in. Switching on the title screen needs no kick.", .{name});
        },
    };
    live.swapped = watch.isOpen();
}

/// Live audio went in (`again`: not for the first time), except `stayed` files.
fn sayIn(ctx: Context, again: bool, stayed: usize) void {
    if (again) {
        if (stayed == 0) {
            ctx.events.say(.success, "Live audio is back in. Log in to keep playing.", .{});
        } else if (stayed == 1) {
            ctx.events.say(.success, "Live audio is back in, except 1 file that couldn't be swapped (ZZZPSTools.log names it); it stays the beta's. Log in to keep playing.", .{});
        } else ctx.events.say(.success, "Live audio is back in, except {d} files that couldn't be swapped (ZZZPSTools.log names them); those stay the beta's. Log in to keep playing.", .{stayed});
    } else if (stayed == 0) {
        ctx.events.say(.success, "Live audio is in. Enter the game.", .{});
    } else if (stayed == 1) {
        ctx.events.say(.success, "Live audio is in, except 1 file that couldn't be swapped (ZZZPSTools.log names it); it stays the beta's.", .{});
    } else ctx.events.say(.success, "Live audio is in, except {d} files that couldn't be swapped (ZZZPSTools.log names them); those stay the beta's.", .{stayed});
}

/// A copy of `names` that outlives the watch.
fn copyNames(allocator: std.mem.Allocator, names: []const []const u8) ![]const []const u8 {
    const copy = try allocator.alloc([]const u8, names.len);
    for (names, copy) |name, *one| one.* = try allocator.dupe(u8, name);
    return copy;
}

/// `v`: puts live audio in now. What came of it is in the watch's news.
fn putLiveIn(ctx: Context, live: *const Live, watch: *livewatch.Watch) void {
    switch (watch.putIn()) {
        .done, .nothing_to_do => {},
        .game_has_it => if (live.on) {
            ctx.events.say(.info, "The game has its audio open, so live audio can't go in now. It goes in after the next kick or restart.", .{});
        } else ctx.events.say(.info, "The game has its audio open, so live audio can't go in now. It goes in after the next kick.", .{}),
        .check_first => ctx.events.say(.info, "The game is about to check its files, so live audio can't go in yet. It goes in after the check.", .{}),
    }
}

/// Keeps live audio out for the rest of the session; false when it's in (or some of it is), or
/// not planned anyway.
fn cancelLive(live: *Live) bool {
    if (!live.planned) return false;
    if (live.watch) |watch| {
        if (watch.isOpen()) return false;
        watch.cancel();
        // Does nothing when it went in just now.
        if (watch.isOpen()) return false;
    }
    live.planned = false;
    return true;
}

/// `a`: switches live audio off or on, remembered at once (live-audio spec 3.3).
fn toggleLive(ctx: Context, root: std.Io.Dir, live: *Live) void {
    live.on = !live.on;
    if (live.on) {
        ctx.events.say(.info, "Live audio is on from the next start.", .{});
    } else if (cancelLive(live)) {
        ctx.events.say(.info, "Live audio is off; it won't go in this time.", .{});
    } else ctx.events.say(.info, "Live audio is off from the next start.", .{});
    rememberLive(ctx, root, live.on) catch |err| {
        ctx.events.say(.warning, "This couldn't be saved for next time.", .{});
        words.report(ctx.events, err);
    };
}

fn rememberLive(ctx: Context, root: std.Io.Dir, on: bool) !void {
    state_mod.turn.lockUncancelable(ctx.io);
    defer state_mod.turn.unlock(ctx.io);
    var current = try state_mod.load(ctx.allocator, ctx.io, root);
    if (current.live_audio) |*set_up| set_up.on = on;
    try state_mod.save(ctx.io, root, current);
}

/// What `endLive` says when the game is still open and it doesn't wait for it to close.
const live_stays_in = "Live audio stays in the game until it closes; the next ZZZPSTools command puts the beta's audio back.";

/// After the servers stop: the beta's audio goes back. With the game still running and
/// `wait`, run waits for it to close (q, or a front end's Stop, leaves it for the next command).
fn endLive(ctx: Context, live: *Live, installed: state_mod.Game, wait: bool, shown: *Shown) !void {
    stopWatch(ctx, live);
    // Out already: what was found when it came out is still to say.
    if (!live.swapped) return sayMismatched(ctx, live);
    // However it ends, the report says where live audio is now: back, or still in.
    defer {
        shown.putting_back = false;
        shown.send();
    }
    var look: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer look.deinit();
    if (win_mod.anyNamed(try ctx.system.processes(look.allocator()), installed.exe_name)) {
        if (!wait or ctx.events.stopAsked()) return ctx.events.say(.warning, live_stays_in, .{});
        ctx.events.say(.info, "Waiting for the game to close, to put the beta's audio back. Press q to leave that for the next ZZZPSTools command.", .{});
        shown.putting_back = true;
        shown.send();
        var next_look: i64 = 0;
        while (true) {
            if (zift.stopRequested()) {
                zift.clearStop();
                return;
            }
            // A front end's Stop leaves it for the next command, saying so as when asked before the wait.
            if (ctx.events.stopAsked()) return ctx.events.say(.warning, live_stays_in, .{});
            if (ctx.system.readKey(250)) |key| if (key == 'q') return;
            const now = ctx.system.now();
            if (now < next_look) continue;
            next_look = now + 2000;
            _ = look.reset(.retain_capacity);
            if (!win_mod.anyNamed(try ctx.system.processes(look.allocator()), installed.exe_name)) break;
        }
    }
    // The game is gone: the first look, or the wait, found it closed.
    shown.state.game = false;
    const back = liveaudio.putBack(ctx.allocator, ctx.io, live.p.?) catch |err| {
        ctx.events.say(.warning, "The beta's own audio couldn't be put back. The next ZZZPSTools command puts it back.", .{});
        words.report(ctx.events, err);
        return;
    };
    live.swapped = false;
    // Out for this session: the report says `no` at once, even when a failure puts it back before the stop.
    live.planned = false;
    if (back.failed.len == 1) {
        ctx.events.say(.warning, "Some of the beta's own audio couldn't be put back (1 file). The next ZZZPSTools command puts it back.", .{});
    } else if (back.failed.len != 0) ctx.events.say(.warning, "Some of the beta's own audio couldn't be put back ({d} files). The next ZZZPSTools command puts it back.", .{back.failed.len});
    live.mismatched = back.mismatched;
    sayMismatched(ctx, live);
}

/// Says it once, however often `endLive` is called.
fn sayMismatched(ctx: Context, live: *Live) void {
    livesetup.sayMismatched(ctx.allocator, ctx.events, live.mismatched);
    live.mismatched = &.{};
}

fn confirmStop(ctx: Context, game_running: bool, shown: *Shown) !bool {
    if (!game_running) return true;
    shown.phase(.confirm_stop);
    const stop = try ctx.events.prompter.yesNo("The game is still running. Stop the servers anyway? Changes are saved first.", false);
    if (!stop) shown.phase(.running);
    return stop;
}

/// `b`: turns battle summaries off or on at once, and remembers that for next time. If it
/// can't be remembered, it still applies to this session.
fn toggleSummaries(ctx: Context, root: std.Io.Dir, battles: *Battles) !void {
    battles.show = !battles.show;
    if (battles.show) {
        ctx.events.say(.info, "Battle summaries are on.", .{});
    } else {
        ctx.events.say(.info, "Battle summaries are off. Press b to turn them back on.", .{});
    }
    rememberSummaries(ctx, root, battles.show) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            ctx.events.say(.warning, "Battle summaries stay {s} until the servers stop, but this couldn't be saved for next time.", .{if (battles.show) "on" else "off"});
            words.report(ctx.events, err);
        },
    };
}

fn rememberSummaries(ctx: Context, root: std.Io.Dir, show: bool) !void {
    state_mod.turn.lockUncancelable(ctx.io);
    defer state_mod.turn.unlock(ctx.io);
    // Read again: the menus, or ctl in another window, may have changed it since run started.
    var current = try state_mod.load(ctx.allocator, ctx.io, root);
    current.answers.show_summary = show;
    try state_mod.save(ctx.io, root, current);
}

/// `c`: the ctl menus (spec section 8). A problem in them never ends the session. The
/// server's lists are read again on each visit, and let go of when it ends.
fn openMenus(ctx: Context, selection: catalog.Entry, names: names_mod.Names) !void {
    var visit: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer visit.deinit();
    menus.run(.{
        .allocator = visit.allocator(),
        .io = ctx.io,
        .layout = ctx.layout,
        .runner = ctx.runner,
        .events = ctx.events,
        .selection = selection,
        .names = names,
        .system = ctx.system,
    }) catch |err| switch (err) {
        // Ctrl+C: back in the loop, which asks whether to stop.
        error.Interrupted => {},
        error.OutOfMemory => return err,
        else => words.report(ctx.events, err),
    };
}

/// `k`, or a kick a front end asked for with `asked`, the UID box's text: kicks a player, which
/// saves them. With several accounts and nothing asked, asks which UID.
fn kick(ctx: Context, sctx: servers.Context, root: std.Io.Dir, asked: ?[]const u8) !void {
    const selection = sctx.selection.?;
    const accounts = try servers.accounts(ctx.allocator, ctx.io, ctx.layout, selection);
    if (accounts.len == 0) return ctx.events.say(.info, "Nobody has logged in yet, so there's nobody to kick.", .{});
    // Read again: the menus, or ctl in another window, may have changed it since run started.
    const current = try state_mod.load(ctx.allocator, ctx.io, root);
    var uid = accounts[0].uid;
    if (asked != null or accounts.len > 1) {
        var default_buffer: [16]u8 = undefined;
        const default = std.fmt.bufPrint(&default_buffer, "{d}", .{current.answers.last_uid orelse uid}) catch unreachable;
        // The UID box's text takes the place of the answer.
        const answer = asked orelse try ctx.events.prompter.text("UID to kick", default);
        uid = std.fmt.parseInt(u32, std.mem.trim(u8, answer, " "), 10) catch
            return ctx.events.say(.warning, "{s} isn't a UID, so nobody was kicked.", .{answer});
    }
    ctx.events.say(.info, "Kicking UID {d}...", .{uid});
    switch (try ctl.kick(servers.ctlContext(sctx, selection), uid)) {
        .ok => ctx.events.say(.success, "Kicked UID {d}. Changes are saved; log in again to keep playing.", .{uid}),
        .no_server => ctx.events.say(.warning, "The game server isn't answering, so UID {d} wasn't kicked.", .{uid}),
        .failed => |text| ctx.events.say(.warning, "Couldn't kick UID {d}:\n{s}", .{ uid, text }),
        else => |outcome| ctl.explain(ctx.events, outcome, uid),
    }
    try state_mod.rememberUid(ctx.allocator, ctx.io, root, uid);
}

/// Kick from outside a run (the window's Kick while the servers run from a terminal): the same
/// words and the same `last_uid` save as `k` with the UID box's text.
pub fn kickNow(ctx: Context, text: []const u8) !void {
    var root = try std.Io.Dir.cwd().openDir(ctx.io, ctx.layout.root, .{});
    defer root.close(ctx.io);
    const current = try state_mod.load(ctx.allocator, ctx.io, root);
    const active = current.active orelse return notSetUp(ctx);
    const sctx: servers.Context = .{
        .allocator = ctx.allocator,
        .io = ctx.io,
        .layout = ctx.layout,
        .system = ctx.system,
        .runner = ctx.runner,
        .events = ctx.events,
        .program = ctx.program,
        .selection = active.selection,
    };
    try kick(ctx, sctx, root, text);
}

const testing = @import("testing.zig");
const players = @import("players.zig");
const Recorder = @import("events.zig").Recorder;

/// A ZZZPSTools folder with battle-stats installed, a game folder with the patch, and
/// accounts that have logged in.
const World = struct {
    allocator: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    root: []const u8,
    game: []const u8,
    system: testing.FakeSystem = .{},
    /// What `statusOnLaunch` has the logger write.
    status_text: []const u8 = "",
    ctl: testing.FakeCtl,
    /// Has no pages, as while the ZZZPSTools repo is private: names.json can't be downloaded.
    net: net_mod.Fake,

    fn init(allocator: std.mem.Allocator, accounts: []const u64) !*World {
        const io = std.testing.io;
        const self = try allocator.create(World);
        self.* = .{ .allocator = allocator, .tmp = std.testing.tmpDir(.{}), .root = undefined, .game = undefined, .ctl = .{ .allocator = allocator }, .net = .{ .allocator = allocator } };
        const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &self.tmp.sub_path });
        self.root = try std.fs.path.join(allocator, &.{ base, "ZZZPSTools" });
        self.game = try std.fs.path.join(allocator, &.{ base, "game" });
        try testing.writeGame(allocator, io, self.game, "CNBetaWin3.3.4");
        const selection = state_mod.sample_entry;
        const build = try layout_mod.buildFolder(allocator, selection);
        var root = try self.tmp.dir.createDirPathOpen(io, "ZZZPSTools", .{});
        defer root.close(io);
        var patch = try root.createDirPathOpen(io, try std.fs.path.join(allocator, &.{ "builds", build, "patch" }), .{});
        try patch.writeFile(io, .{ .sub_path = "remielle.exe", .data = "launcher" });
        try patch.writeFile(io, .{ .sub_path = "thaumiel.dll", .data = "patch" });
        patch.close(io);
        const layout: layout_mod.Layout = .{ .root = self.root };
        const installed = (try game.installPatch(allocator, io, try layout.path(allocator, &.{ "builds", build, "patch" }), self.game, try sourcetable.gameFiles(allocator, selection.source, selection.client_version), null)).files;
        try root.createDirPath(io, "data");
        var data = try root.openDir(io, "data", .{});
        try players.writeSample(io, data, accounts, &.{"tester"});
        data.close(io);
        try state_mod.save(io, root, .{
            .game = .{ .folder = self.game, .exe_name = "ZenlessZoneZeroBeta.exe" },
            .active = .{ .folder = build, .selection = selection },
            .patch_files = installed,
        });
        return self;
    }

    /// Kaysanrooms (`source`) installed for CNBetaWin3.5.2 over a game with its pinned
    /// GameAssembly.dll, a downloaded source and a built, installed patch. `accounts` as in `init`.
    fn initKaysan(allocator: std.mem.Allocator, accounts: []const u64, source: catalog.Source) !*World {
        const io = std.testing.io;
        const self = try allocator.create(World);
        self.* = .{ .allocator = allocator, .tmp = std.testing.tmpDir(.{}), .root = undefined, .game = undefined, .ctl = .{ .allocator = allocator }, .net = .{ .allocator = allocator } };
        const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &self.tmp.sub_path });
        self.root = try std.fs.path.join(allocator, &.{ base, "ZZZPSTools" });
        self.game = try std.fs.path.join(allocator, &.{ base, "game" });
        const selection = testing.kaysanEntry(source);
        const layout: layout_mod.Layout = .{ .root = self.root };
        try testing.writeKaysanGame(allocator, io, self.game, selection.client_version, testing.game_assembly_352);
        try testing.writeKaysanSource(allocator, io, try layout.serverSource(allocator, io, selection), selection.client_version, testing.game_assembly_352, source == .kaysanrooms);
        const build = try layout_mod.buildFolder(allocator, selection);
        var root = try self.tmp.dir.createDirPathOpen(io, "ZZZPSTools", .{});
        defer root.close(io);
        var server = try root.createDirPathOpen(io, try std.fs.path.join(allocator, &.{ "builds", build, "server" }), .{});
        for ([_][]const u8{ "remielle-dpsv.exe", "remielle-sdksv.exe", "remielle-gamesv.exe" }) |exe| try server.writeFile(io, .{ .sub_path = exe, .data = exe });
        server.close(io);
        var patch = try root.createDirPathOpen(io, try std.fs.path.join(allocator, &.{ "builds", build, "patch" }), .{});
        for ([_][]const u8{ "kaysan.exe", "kaysan_base_352.dll", "kaysan_ui_352.dll" }) |name| try patch.writeFile(io, .{ .sub_path = name, .data = name });
        patch.close(io);
        const installed = (try game.installPatch(allocator, io, try layout.path(allocator, &.{ "builds", build, "patch" }), self.game, try sourcetable.gameFiles(allocator, source, selection.client_version), null)).files;
        try root.createDirPath(io, "data");
        var data = try root.openDir(io, "data", .{});
        try players.writeSample(io, data, accounts, &.{"tester"});
        data.close(io);
        self.system = .{ .path_programs = &.{"C:\\Python312\\python.exe"} };
        try state_mod.save(io, root, .{
            .game = .{ .folder = self.game, .exe_name = "ZenlessZoneZeroBeta.exe" },
            .active = .{ .folder = build, .selection = selection },
            .patch_files = installed,
        });
        return self;
    }

    /// Writes the pretend resource list the check of the game's files names, and returns the JSON
    /// line for `ctl.prepared`, naming it by its full path as the real check does.
    fn prepared(self: *World) ![]const u8 {
        const io = std.testing.io;
        const manifest = try layout_mod.cleanPath(self.allocator, io, try std.fs.path.join(self.allocator, &.{ self.root, "data", "resource-hotfix-352", "res_version" }));
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(manifest).?);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = manifest, .data = "pretend resource list" });
        const sha = try net_mod.sha256File(io, manifest);
        const made: @import("prestart.zig").Prepared = .{ .path = manifest, .sha256 = &sha, .version = "CNBetaWin3.5.2", .audio_revision = "20949743", .resource_revision = "21262118" };
        return std.fmt.allocPrint(self.allocator, "{s}\n", .{try std.json.Stringify.valueAlloc(self.allocator, made, .{})});
    }

    fn deinit(self: *World) void {
        self.tmp.cleanup();
    }

    /// What `run` is given, reporting to `recorder`.
    fn ctxFor(self: *World, recorder: *Recorder, flags: Flags) Context {
        return .{
            .allocator = self.allocator,
            .io = std.testing.io,
            .layout = .{ .root = self.root },
            .system = self.system.system(),
            .runner = self.ctl.runner(),
            .net = self.net.net(),
            .events = recorder.events(),
            .program = .{ .pid = 100, .path = "C:\\ZZZPSTools\\ZZZPSTools.exe" },
            .flags = flags,
        };
    }

    fn run(self: *World, recorder: *Recorder, flags: Flags) !void {
        return @import("run.zig").run(self.ctxFor(recorder, flags));
    }

    /// Writes (or replaces) `name` in data\logs, modified at `seconds` since 1970.
    fn writeLog(self: *World, name: []const u8, data: []const u8, seconds: i64) !void {
        return self.writeIn("logs", name, data, seconds);
    }

    /// Writes (or replaces) `name` in data\`folder`, modified at `seconds` since 1970.
    fn writeIn(self: *World, folder: []const u8, name: []const u8, data: []const u8, seconds: i64) !void {
        const io = std.testing.io;
        var logs = try self.tmp.dir.createDirPathOpen(io, try std.fs.path.join(self.allocator, &.{ "ZZZPSTools", "data", folder }), .{});
        defer logs.close(io);
        try logs.writeFile(io, .{ .sub_path = name, .data = data });
        var written = try logs.openFile(io, name, .{ .mode = .read_write });
        defer written.close(io);
        try written.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(@as(i96, seconds) * std.time.ns_per_s) } });
    }

    /// The commit's own field list for 3.5.2 (the sample's), so Kaysanrooms' battle folders get a score and a team.
    fn writeKaysanDesc(self: *World, source: catalog.Source) !void {
        const io = std.testing.io;
        const code = try (layout_mod.Layout{ .root = self.root }).serverCode(self.allocator, io, testing.kaysanEntry(source));
        const path = try std.fs.path.join(self.allocator, &.{ code, "rmpb", "src", "pb.client352.desc.zig" });
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = battlereport.sample_desc });
    }

    /// Kaysanrooms' server saving a finished battle's report in data\battlestats, as `FakeSystem.on_launch` calls it.
    fn kaysanBattle(context: *anyopaque) anyerror!void {
        const self: *World = @ptrCast(@alignCast(context));
        try self.writeIn("battlestats", "endbattle_1.pb", try battlereport.sampleReport(self.allocator), 1_792_680_100);
        try self.writeIn("battlestats", "endbattle_1_loadout.json", "{}", 1_792_680_101);
    }

    /// The installed server's report description, so battle folders are named with a score and a team.
    fn writeDesc(self: *World) !void {
        const io = std.testing.io;
        const source = "ZZZPSTools/sources/battlestats-0.1.x-99b9293b9595/rmpb/src";
        try self.tmp.dir.createDirPath(io, source);
        try self.tmp.dir.writeFile(io, .{ .sub_path = source ++ "/pb.main.desc.zig", .data = battlereport.sample_desc });
    }

    /// state.zon names `session` as the one whose battles are being filed, as a crash leaves it.
    fn recordSession(self: *World, session: []const u8) !void {
        var root = try std.Io.Dir.cwd().openDir(std.testing.io, self.root, .{});
        defer root.close(std.testing.io);
        var saved = try self.state();
        saved.battle_session = session;
        try state_mod.save(std.testing.io, root, saved);
    }

    /// Opens `name` in data\logs locked, as a program holding it open would: it can't be read
    /// until the caller closes it.
    fn holdLog(self: *World, name: []const u8) !std.Io.File {
        const io = std.testing.io;
        var logs = try self.tmp.dir.openDir(io, "ZZZPSTools/data/logs", .{});
        defer logs.close(io);
        return logs.openFile(io, name, .{ .lock = .exclusive });
    }

    /// Battle-stats saving a finished battle's report, as `FakeSystem.on_launch` calls it.
    fn battle(context: *anyopaque) anyerror!void {
        const self: *World = @ptrCast(@alignCast(context));
        const io = std.testing.io;
        try self.tmp.dir.createDirPath(io, "ZZZPSTools/data/logs");
        try self.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/data/logs/endbattle_1.pb", .data = try battlereport.sampleReport(self.allocator) });
        try self.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/data/logs/endbattle_1_loadout.json", .data = "{}" });
    }

    /// Battle-stats saving battle 2 only, as `FakeSystem.on_launch` calls it.
    fn secondBattle(context: *anyopaque) anyerror!void {
        const self: *World = @ptrCast(@alignCast(context));
        const io = std.testing.io;
        try self.tmp.dir.createDirPath(io, "ZZZPSTools/data/logs");
        try self.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/data/logs/endbattle_2.pb", .data = try battlereport.sampleReport(self.allocator) });
        try self.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/data/logs/endbattle_2_loadout.json", .data = "{}" });
    }

    /// A battle whose session folder can't be made, as `FakeSystem.on_launch` calls it: a file
    /// has taken the session's name in data\logs.
    fn blockSession(context: *anyopaque) anyerror!void {
        const self: *World = @ptrCast(@alignCast(context));
        const io = std.testing.io;
        const session = (try self.state()).battle_session orelse return error.NoSession;
        try self.tmp.dir.createDirPath(io, "ZZZPSTools/data/logs");
        try self.tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(self.allocator, &.{ "ZZZPSTools/data/logs", session }), .data = "in the way" });
        try battle(context);
    }

    /// A battle whose folder already holds a different loadout of that name, as
    /// `FakeSystem.on_launch` calls it.
    fn clashInSession(context: *anyopaque) anyerror!void {
        const self: *World = @ptrCast(@alignCast(context));
        const io = std.testing.io;
        const session = (try self.state()).battle_session orelse return error.NoSession;
        const folder = try std.fs.path.join(self.allocator, &.{ "ZZZPSTools/data/logs", session, "B01 ----" });
        try self.tmp.dir.createDirPath(io, folder);
        try self.tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(self.allocator, &.{ folder, "endbattle_1.pb" }), .data = try battlereport.sampleReport(self.allocator) });
        try self.tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(self.allocator, &.{ folder, "endbattle_1_loadout.json" }), .data = "{\"another\":1}" });
        try battle(context);
    }

    /// Battle 1, and the combat logger publishing it with its combat log, as `FakeSystem.on_launch` calls it.
    fn loggedBattle(context: *anyopaque) anyerror!void {
        const self: *World = @ptrCast(@alignCast(context));
        try battle(context);
        try self.publishLogged();
    }

    /// The logger's own folder for battle 1: copies of the server's two files, and its combat log.
    fn publishLogged(self: *World) !void {
        const io = std.testing.io;
        var published = try self.tmp.dir.createDirPathOpen(io, "game/Combat Logs/2026-10-22/Battle 1", .{});
        defer published.close(io);
        var logs = try self.tmp.dir.openDir(io, "ZZZPSTools/data/logs", .{});
        defer logs.close(io);
        try logs.copyFile("endbattle_1.pb", published, "endbattle_1.pb", io, .{});
        try logs.copyFile("endbattle_1_loadout.json", published, "endbattle_1_loadout.json", io, .{});
        try published.writeFile(io, .{ .sub_path = "combat-log.json", .data = "{\"format\":\"combat-log/2\"}" });
        try published.writeFile(io, .{ .sub_path = "combat-log.xlsx", .data = "workbook" });
        try published.writeFile(io, .{ .sub_path = "hits.tsv", .data = "hits" });
    }

    /// Battle 1 while the combat logger is still at work on it, as `FakeSystem.on_launch` calls it.
    fn battleWhileLogging(context: *anyopaque) anyerror!void {
        const self: *World = @ptrCast(@alignCast(context));
        const io = std.testing.io;
        try battle(context);
        var tools = try self.tmp.dir.createDirPathOpen(io, "game/Combat Logs/.tools", .{});
        defer tools.close(io);
        try tools.writeFile(io, .{ .sub_path = "summarize.lock", .data = "4242" });
        var lock_file = try tools.openFile(io, "summarize.lock", .{ .mode = .read_write });
        defer lock_file.close(io);
        try lock_file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(@as(i96, self.system.unix_now) * std.time.ns_per_s) } });
    }

    /// Battle 1 while the logger is still recording the next one, as `FakeSystem.on_launch` calls it.
    fn battleWhileRecording(context: *anyopaque) anyerror!void {
        const self: *World = @ptrCast(@alignCast(context));
        try battle(context);
        try self.tmp.dir.createDirPath(std.testing.io, "game/Combat Logs/.diagnostics/2026-10-22 14.46.39/battle 2");
    }

    /// The one battle folder of the one session in data\logs.
    fn onlyBattle(self: *World) ![]const u8 {
        const sessions = try self.folders("ZZZPSTools/data/logs");
        if (sessions.len != 1) return error.NotOneSession;
        const session = try std.fs.path.join(self.allocator, &.{ "ZZZPSTools/data/logs", sessions[0] });
        const battles = try self.folders(session);
        if (battles.len != 1) return error.NotOneBattle;
        return std.fs.path.join(self.allocator, &.{ session, battles[0] });
    }

    /// state.zon spoiled while the game runs, as `FakeSystem.on_launch` calls it.
    fn damageState(context: *anyopaque) anyerror!void {
        const self: *World = @ptrCast(@alignCast(context));
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ZZZPSTools/state.zon", .data = ".{ .game = " });
    }

    /// Puts a pretend combat logger in the game folder in place of thaumiel.dll, and returns
    /// its SHA-256. `extra` is one more export, so two loggers can differ.
    fn dropLogger(self: *World, extra: []const u8) ![]const u8 {
        const io = std.testing.io;
        try self.tmp.dir.writeFile(io, .{ .sub_path = "game/thaumiel.dll", .data = try logger_mod.fakeDll(self.allocator, &.{ "DllMain", "capture_battle_awake", "capture_battle_destroy", extra }) });
        const sha = try net_mod.sha256File(io, try std.fs.path.join(self.allocator, &.{ self.game, "thaumiel.dll" }));
        return self.allocator.dupe(u8, &sha);
    }

    /// Puts a pretend combat logger made for `version` in the game folder in place of
    /// thaumiel.dll, and returns its SHA-256.
    fn dropLoggerFor(self: *World, version: []const u8, extra: []const u8) ![]const u8 {
        const io = std.testing.io;
        try self.tmp.dir.writeFile(io, .{ .sub_path = "game/thaumiel.dll", .data = try logger_mod.fakeLogger(self.allocator, version, extra) });
        const sha = try net_mod.sha256File(io, try std.fs.path.join(self.allocator, &.{ self.game, "thaumiel.dll" }));
        return self.allocator.dupe(u8, &sha);
    }

    /// A kept logger made for another version than the game's, with no answer remembered.
    fn keepMisfit(self: *World) !void {
        _ = try self.dropLoggerFor("CNBetaWin3.3.3", "a");
        var recorder: Recorder = .init(self.allocator, &.{.{ .yes_no = true }});
        try self.run(&recorder, .{ .console = false, .logs = false });
        self.system = .{};
        var cleared = try self.state();
        cleared.logger_answered = "";
        try self.saveState(cleared);
    }

    /// Has the logger write `text` as its status file when the game is launched.
    fn statusOnLaunch(self: *World, text: []const u8) void {
        self.status_text = text;
        self.system.on_launch = .{ .context = self, .call = writeStatusNow };
    }

    fn writeStatusNow(context: *anyopaque) anyerror!void {
        const self: *World = @ptrCast(@alignCast(context));
        try self.writeStatus(self.system.system().unixNow());
    }

    /// Writes `status_text` as the logger's status file, modified at `seconds` since 1970.
    fn writeStatus(self: *World, seconds: i64) !void {
        const io = std.testing.io;
        var logs = try self.tmp.dir.createDirPathOpen(io, "game/Combat Logs", .{});
        defer logs.close(io);
        try logs.writeFile(io, .{ .sub_path = "logger status.txt", .data = self.status_text });
        var written = try logs.openFile(io, "logger status.txt", .{ .mode = .read_write });
        defer written.close(io);
        try written.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(@as(i96, seconds) * std.time.ns_per_s) } });
    }

    /// Writes ZZZPSTools' copy of the logger.
    fn writeCopy(self: *World, bytes: []const u8) !void {
        const io = std.testing.io;
        try self.tmp.dir.createDirPath(io, "ZZZPSTools/logger");
        try self.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/logger/thaumiel.dll", .data = bytes });
    }

    /// The full path of `name` beside the game folder, holding `bytes` unless that's null.
    fn fileAt(self: *World, name: []const u8, bytes: ?[]const u8) ![]const u8 {
        if (bytes) |data| try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = data });
        return std.fs.path.join(self.allocator, &.{ std.fs.path.dirname(self.game).?, name });
    }

    /// The SHA-256 recorded for thaumiel.dll in state.zon.
    fn recordedDll(self: *World) ![]const u8 {
        for ((try self.state()).patch_files) |file| {
            if (std.mem.eql(u8, file.name, "thaumiel.dll")) return file.sha256;
        }
        return error.NotRecorded;
    }

    fn read(self: *World, name: []const u8) ![]const u8 {
        return self.tmp.dir.readFileAlloc(std.testing.io, name, self.allocator, .limited(1 << 20));
    }

    /// Makes the installed server Upstream remielle, keeping everything else: what switching to it
    /// left before 2026-11-11, a kept logger included.
    fn onUpstream(self: *World) !void {
        var current = try self.state();
        current.active.?.selection.source = .remielle;
        try self.saveState(current);
    }

    /// Runs with a combat logger dropped in and kept with yes; returns its SHA-256.
    fn keepLogger(self: *World, extra: []const u8) ![]const u8 {
        const sha = try self.dropLogger(extra);
        var recorder: Recorder = .init(self.allocator, &.{.{ .yes_no = true }});
        try self.run(&recorder, .{ .console = false, .logs = false });
        // Ready for the next run.
        self.system = .{};
        if (!(try self.state()).combat_logger) return error.NotKept;
        return sha;
    }

    fn state(self: *World) !state_mod.State {
        var root = try std.Io.Dir.cwd().openDir(std.testing.io, self.root, .{});
        defer root.close(std.testing.io);
        return state_mod.load(self.allocator, std.testing.io, root);
    }

    fn saveState(self: *World, current: state_mod.State) !void {
        var root = try std.Io.Dir.cwd().openDir(std.testing.io, self.root, .{});
        defer root.close(std.testing.io);
        try state_mod.save(std.testing.io, root, current);
    }

    fn exists(self: *World, name: []const u8) bool {
        _ = self.tmp.dir.statFile(std.testing.io, name, .{}) catch return false;
        return true;
    }

    /// The names of the folders in `path`.
    fn folders(self: *World, path: []const u8) ![]const []const u8 {
        const io = std.testing.io;
        var dir = try self.tmp.dir.openDir(io, path, .{ .iterate = true });
        defer dir.close(io);
        var found: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind == .directory) try found.append(self.allocator, try self.allocator.dupe(u8, entry.name));
        }
        return found.items;
    }

    /// Every file under `path` with its bytes, sorted by name, to see that nothing in it changed.
    fn snapshot(self: *World, path: []const u8) ![]const u8 {
        const io = std.testing.io;
        var dir = try self.tmp.dir.openDir(io, path, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(self.allocator);
        defer walker.deinit();
        var files: std.ArrayList([]const u8) = .empty;
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            const bytes = try entry.dir.readFileAlloc(io, entry.basename, self.allocator, .limited(1 << 20));
            try files.append(self.allocator, try std.fmt.allocPrint(self.allocator, "{s}\n{s}\n", .{ entry.path, bytes }));
        }
        std.mem.sort([]const u8, files.items, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);
        return std.mem.concat(self.allocator, u8, files.items);
    }
};

test "run starts the servers and the game, and stops safely when the game closes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{ 1, 2 });
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{
        .{ .yes_no = true }, // Show the server console?
        .{ .yes_no = false }, // Save server logs?
    });
    try world.run(&recorder, .{});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("success: The servers are ready."));
    try std.testing.expect(recorder.saw("success: The game is running.\n"));
    try std.testing.expect(recorder.saw("k  Kick player. Changes are saved when a player is kicked, so this also works as a save."));
    try std.testing.expect(recorder.saw("q  Stop the servers. Changes are saved first."));
    try std.testing.expect(recorder.saw("The game has closed."));
    try std.testing.expect(recorder.saw("success: The servers have stopped."));
    try std.testing.expectEqual(win_mod.Window.new_console, world.system.helper_window.?);
    try std.testing.expectEqualStrings("serve", world.system.helper_argv[1]);
    try std.testing.expectEqualStrings("100", world.system.helper_argv[3]);
    try std.testing.expectEqual(@as(usize, 4), world.system.helper_argv.len);
    // Both accounts were kicked, so the server saved them, before the servers stopped.
    try std.testing.expectEqual(@as(usize, 2), world.ctl.commands.items.len);
    try std.testing.expectEqualStrings("kick-player 667", world.ctl.commands.items[1]);
    try std.testing.expectEqual(@as(usize, 1), world.system.signals);
    try std.testing.expectEqual(@as(usize, 0), world.system.terminated);
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
    const saved = try world.state();
    try std.testing.expect(saved.answers.show_console and !saved.answers.save_logs);
}

test "Kaysanrooms plays: prepared, four servers with run's values, the logger told, kaysan.exe as admin, all stopped when the game closes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_]sourcetable.Source{ .kaysanrooms, .kaysanrooms_no_voices }) |source| {
        const world = try World.initKaysan(allocator, &.{1}, source);
        defer world.deinit();
        world.ctl.prepared = .{ .ok = true, .output = try world.prepared() };
        var recorder: Recorder = .init(allocator, &.{});
        try world.run(&recorder, no_questions);
        try std.testing.expect(recorder.saw("success: The servers are ready."));
        // Python's own check, the check of the game's files and both profile checks ran before the helper started.
        try std.testing.expectEqual(@as(usize, 4), world.ctl.others.items.len);
        try std.testing.expectEqual(@as(usize, 8), world.system.helper_argv.len);
        try std.testing.expectEqualStrings("serve", world.system.helper_argv[1]);
        try std.testing.expectEqualStrings("--python", world.system.helper_argv[4]);
        try std.testing.expectEqualStrings("C:\\Python312\\python.exe", world.system.helper_argv[5]);
        try std.testing.expectEqualStrings("--resources", world.system.helper_argv[6]);
        try std.testing.expect(std.mem.endsWith(u8, world.system.helper_argv[7], "\\data\\resource-hotfix-352\\res_version"));
        try std.testing.expect(recorder.saw("Starting the game. Windows asks for permission first, because kaysan.exe needs administrator rights."));
        try std.testing.expect(world.system.launched_at != null);
        const told = try world.read("game/Combat Logs/.tools/server-logs.txt");
        try std.testing.expect(std.fs.path.isAbsolute(told));
        try std.testing.expect(std.mem.endsWith(u8, told, "\\ZZZPSTools\\data\\battlestats"));
        try std.testing.expect(world.exists("ZZZPSTools/data/battlestats"));
        try std.testing.expect(!recorder.saw("combat logger is on"));
        try std.testing.expectEqualStrings("kick-player 666", world.ctl.commands.items[0]);
        try std.testing.expect(std.mem.endsWith(u8, world.ctl.last_cwd, "\\server"));
        try std.testing.expect(recorder.saw("success: The servers have stopped."));
        try std.testing.expectEqual(@as(usize, 1), world.system.signals);
        try std.testing.expectEqual(@as(usize, 0), world.system.terminated);
        try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
        try std.testing.expect(!recorder.saw("Upstream"));
        try std.testing.expect(!recorder.saw("isn't ready in this version"));
    }
}

test "Stop on Kaysanrooms kicks through server\\ before the servers stop" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_]sourcetable.Source{ .kaysanrooms, .kaysanrooms_no_voices }) |source| {
        const world = try World.initKaysan(allocator, &.{1}, source);
        defer world.deinit();
        world.ctl.prepared = .{ .ok = true, .output = try world.prepared() };
        world.system.game_closes_after = null;
        world.system.keys = &.{
            .{ .at = 10_000, .key = 'k' },
            .{ .at = 12_000, .key = 'q' },
        };
        var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }}); // The game is still running. Stop anyway? Yes.
        try world.run(&recorder, no_questions);
        try std.testing.expect(recorder.finished());
        try std.testing.expect(recorder.saw("Kicked UID 666. Changes are saved; log in again to keep playing."));
        // The kick from k, then the one before stopping, both through the commit's server folder.
        try std.testing.expectEqual(@as(usize, 2), world.ctl.commands.items.len);
        for (world.ctl.commands.items) |command| try std.testing.expectEqualStrings("kick-player 666", command);
        try std.testing.expect(std.mem.endsWith(u8, world.ctl.last_cwd, "\\server"));
        try std.testing.expectEqual(@as(usize, 1), world.system.signals);
        try std.testing.expect(recorder.saw("success: The servers have stopped."));
        try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
    }
}

test "a failed check of the game's files on Kaysanrooms starts nothing and leaves nothing running" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.initKaysan(allocator, &.{1}, .kaysanrooms);
    defer world.deinit();
    world.ctl.prepared = .{ .ok = false, .output = "Traceback (most recent call last):\nValueError: base descriptor mismatch\n" };
    const before = try world.snapshot("game");
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, world.run(&recorder, no_questions));
    try std.testing.expect(recorder.saw("failure: The check of the game's files for Kaysanrooms failed, so nothing was started.\n"));
    try std.testing.expect(world.system.helper_window == null);
    try std.testing.expect(world.system.helper_started_at == null);
    try std.testing.expect(world.system.launched_at == null);
    try std.testing.expectEqual(@as(usize, 0), world.system.signals);
    try std.testing.expectEqual(@as(usize, 0), world.ctl.commands.items.len);
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
    try std.testing.expectEqualStrings(before, try world.snapshot("game"));
}

test "a file server that stops while Kaysanrooms starts stops the others and is named" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.initKaysan(allocator, &.{1}, .kaysanrooms);
    defer world.deinit();
    world.ctl.prepared = .{ .ok = true, .output = try world.prepared() };
    world.system.helper_ends = .{ .after = 300, .code = 13 };
    try world.tmp.dir.createDirPath(std.testing.io, "ZZZPSTools/server-logs");
    try world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ZZZPSTools/server-logs/file-server.log", .data = "Traceback (most recent call last):\nOSError: [WinError 10048] address in use\n" });
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, world.run(&recorder, .{ .console = false, .logs = true }));
    try std.testing.expect(recorder.saw("failure: The file server stopped with an error, so the other servers were stopped too."));
    try std.testing.expect(recorder.saw("file-server.log):\nTraceback (most recent call last):\nOSError: [WinError 10048] address in use"));
    try std.testing.expectEqualStrings("--logs", world.system.helper_argv[4]);
    try std.testing.expectEqualStrings("--python", world.system.helper_argv[5]);
    try std.testing.expect(world.system.launched_at == null);
    try std.testing.expect(!world.exists("game/Combat Logs/.tools/server-logs.txt"));
    try std.testing.expectEqual(@as(usize, 0), world.ctl.commands.items.len);
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "a declined UAC prompt on Kaysanrooms stops all four servers again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.initKaysan(allocator, &.{1}, .kaysanrooms_no_voices);
    defer world.deinit();
    world.ctl.prepared = .{ .ok = true, .output = try world.prepared() };
    world.system.elevation = .declined;
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, world.run(&recorder, no_questions));
    try std.testing.expect(recorder.saw("failure: The permission prompt was declined, so the game wasn't started."));
    try std.testing.expect(recorder.saw("info: kaysan.exe needs administrator rights to start the game with the patch. Run `ZZZPSTools run` again and choose Yes."));
    try std.testing.expect(recorder.saw("success: The servers have stopped."));
    try std.testing.expectEqual(@as(usize, 1), world.system.signals);
    try std.testing.expectEqual(@as(usize, 0), world.system.terminated);
    try std.testing.expect(world.system.helper_ended_at != null);
    // Nobody could have played, so nobody was kicked.
    try std.testing.expectEqual(@as(usize, 0), world.ctl.commands.items.len);
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "Battle-stats runs no Python and its helper is told nothing new" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try std.testing.expectEqual(@as(usize, 0), world.ctl.others.items.len);
    try std.testing.expectEqual(@as(usize, 4), world.system.helper_argv.len);
    try std.testing.expect(!world.exists("game/Combat Logs/.tools/server-logs.txt"));
    try std.testing.expect(!world.exists("ZZZPSTools/data/battlestats"));
    try std.testing.expect(!recorder.saw("Python"));
    try std.testing.expect(world.system.launched_at != null);
}

test "options skip the questions, and the answers are remembered" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, parseFlags(&.{ "--no-console", "--logs", "--no-summary" }).?);
    try std.testing.expectEqual(win_mod.Window.hidden, world.system.helper_window.?);
    try std.testing.expectEqualStrings("--logs", world.system.helper_argv[4]);
    const saved = try world.state();
    try std.testing.expect(!saved.answers.show_console and saved.answers.save_logs and !saved.answers.show_summary);
    try std.testing.expectEqual(@as(?bool, true), parseFlags(&.{"--summary"}).?.summary);
    try std.testing.expect(parseFlags(&.{"--fast"}) == null);
}

test "keys while playing: k kicks and remembers the UID, l opens the logs, q asks while the game runs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try world.tmp.dir.createDirPath(io, "ZZZPSTools/data/logs");
    world.system.game_closes_after = null;
    world.system.keys = &.{
        .{ .at = 10_000, .key = 'k' },
        .{ .at = 11_000, .key = 'l' },
        .{ .at = 12_000, .key = 'q' },
        .{ .at = 13_000, .key = 'q' },
    };
    var recorder: Recorder = .init(allocator, &.{
        .{ .yes_no = true },
        .{ .yes_no = false },
        .{ .yes_no = false }, // The game is still running. Stop anyway? No.
        .{ .yes_no = true }, // Yes.
    });
    try world.run(&recorder, .{});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("Kicked UID 666. Changes are saved; log in again to keep playing."));
    try std.testing.expectEqual(@as(usize, 1), world.system.folders_opened);
    try std.testing.expectEqual(@as(?u32, 666), (try world.state()).answers.last_uid);
    // The kick from k, then the one before stopping.
    try std.testing.expectEqual(@as(usize, 2), world.ctl.commands.items.len);
    try std.testing.expect(recorder.saw("The servers have stopped."));
}

test "something failing while the game runs still saves everyone and stops the servers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    world.system.keys = &.{.{ .at = 10_000, .key = 'k' }};
    world.ctl.broken = true;
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.SystemResources, world.run(&recorder, .{ .console = false, .logs = false }));
    try std.testing.expect(recorder.saw("Couldn't save changes before stopping."));
    try std.testing.expect(recorder.saw("The servers have stopped."));
    try std.testing.expectEqual(@as(usize, 1), world.system.signals);
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "a declined UAC prompt stops the servers again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    world.system.elevation = .declined;
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, world.run(&recorder, .{ .console = false, .logs = false }));
    try std.testing.expect(recorder.saw("The permission prompt was declined"));
    try std.testing.expect(recorder.saw("The servers have stopped."));
    // Nobody could have played, so nobody was kicked.
    try std.testing.expectEqual(@as(usize, 0), world.ctl.commands.items.len);
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "Ctrl+C while the servers start stops them before the game is launched" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    zift.requestStop();
    defer zift.clearStop();
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Interrupted, world.run(&recorder, .{ .console = false, .logs = false }));
    try std.testing.expect(world.system.launched_at == null);
    try std.testing.expect(recorder.saw("The servers have stopped."));
}

test "a game that never starts is explained, and the servers stopped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    world.system.game_starts_after = null;
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, world.run(&recorder, .{ .console = false, .logs = false }));
    try std.testing.expect(recorder.saw("The game didn't start within 60 seconds."));
    try std.testing.expect(recorder.saw("The servers have stopped."));
}

test "servers stopped from their own window are noticed, with no kick" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    world.system.helper_ends = .{ .after = 20_000, .code = serve.Ending.exitCode(.closed) };
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, world.run(&recorder, .{ .console = true, .logs = false }));
    try std.testing.expect(recorder.saw("The servers were stopped from their own window, so changes since the last save may be lost."));
    try std.testing.expect(recorder.saw("Next time, stop them with q in this window: changes are saved first."));
    try std.testing.expectEqual(@as(usize, 0), world.ctl.commands.items.len);
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "run is refused while another run is active, and servers left by a closed run are stopped first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/run.lock", .data = ".{ .command = .run, .pid = 900, .program = \"ZZZPSTools.exe\", .helper = 901 }" });

    world.system.others = &.{ .{ .pid = 900, .name = "ZZZPSTools.exe" }, .{ .pid = 901, .name = "ZZZPSTools.exe" } };
    var busy: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, world.run(&busy, .{}));
    try std.testing.expect(busy.saw("`ZZZPSTools run` is already active in another window."));
    try std.testing.expect(world.exists("ZZZPSTools/run.lock"));

    // That run's window was closed, but its helper and servers kept running.
    world.system.others = &.{};
    world.system.leftover_helper = 901;
    var recorder: Recorder = .init(allocator, &.{
        .{ .yes_no = true }, // Stop them now?
        .{ .yes_no = false },
        .{ .yes_no = false },
    });
    try world.run(&recorder, .{});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("Servers started by an earlier `ZZZPSTools run` are still running."));
    try std.testing.expect(world.system.leftover_ended);
    // The leftover servers' stop and this run's own.
    try std.testing.expectEqual(@as(usize, 2), world.system.signals);
}

/// Changes state.zon as another ZZZPSTools would, once, the first time the server is asked something.
const Meddler = struct {
    world: *World,
    change: *const fn (*state_mod.State) void,
    done: bool = false,

    fn hook(self: *Meddler) @FieldType(testing.FakeCtl, "on_command") {
        return .{ .context = self, .call = call };
    }

    fn call(context: *anyopaque) anyerror!void {
        const self: *Meddler = @ptrCast(@alignCast(context));
        if (self.done) return;
        self.done = true;
        const io = std.testing.io;
        var root = try self.world.tmp.dir.openDir(io, "ZZZPSTools", .{});
        defer root.close(io);
        var current = try state_mod.load(self.world.allocator, io, root);
        self.change(&current);
        try state_mod.save(io, root, current);
    }
};

test "what another window saved while run waited for the lock is kept" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    // Servers an earlier run left: they're stopped first, which can take a while.
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/run.lock", .data = ".{ .command = .run, .pid = 900, .program = \"ZZZPSTools.exe\", .helper = 901 }" });
    world.system.leftover_helper = 901;
    var meddler: Meddler = .{ .world = world, .change = struct {
        fn change(current: *state_mod.State) void {
            current.answers.last_uid = 777;
        }
    }.change };
    world.ctl.on_command = meddler.hook();
    // Not the console choice saved before, so this run saves state.zon too.
    var recorder: Recorder = .init(allocator, &.{ .{ .yes_no = true }, .{ .yes_no = false }, .{ .yes_no = false } });
    try world.run(&recorder, .{});
    try std.testing.expect(meddler.done);
    const saved = try world.state();
    try std.testing.expect(!saved.answers.show_console);
    try std.testing.expectEqual(@as(?u32, 777), saved.answers.last_uid);
}

test "run is refused when another window changed the setup while it waited for the lock" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/run.lock", .data = ".{ .command = .run, .pid = 900, .program = \"ZZZPSTools.exe\", .helper = 901 }" });
    world.system.leftover_helper = 901;
    var meddler: Meddler = .{ .world = world, .change = struct {
        fn change(current: *state_mod.State) void {
            current.active.?.folder = "another-build";
        }
    }.change };
    world.ctl.on_command = meddler.hook();
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try std.testing.expectError(error.Reported, world.run(&recorder, .{ .console = false, .logs = false }));
    try std.testing.expect(recorder.saw("failure: What's installed was changed in another ZZZPSTools window while this one waited, so nothing was done. Try again."));
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
    try std.testing.expectEqualStrings("another-build", (try world.state()).active.?.folder);
}

test "a changed patch file is reinstalled before starting" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/thaumiel.dll", .data = "something else" });
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.saw("thaumiel.dll in the game folder is not the installed version, so the patch is being reinstalled"));
    const dll = try world.tmp.dir.readFileAlloc(io, "game/thaumiel.dll", allocator, .limited(64));
    try std.testing.expectEqualStrings("patch", dll);
}

test "a combat logger in the game folder is kept when the player says yes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const sha = try world.dropLogger("a");
    const dll = try world.read("game/thaumiel.dll");
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("info: thaumiel.dll in the game folder is a combat logger."));
    try std.testing.expect(recorder.asked("Keep the combat logger?"));
    try std.testing.expect(!recorder.saw("so the patch is being reinstalled"));
    try std.testing.expectEqualSlices(u8, dll, try world.read("game/thaumiel.dll"));
    try std.testing.expect((try world.state()).combat_logger);
    try std.testing.expectEqualStrings(sha, try world.recordedDll());
}

test "no to the logger puts the normal thaumiel.dll back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.dropLogger("a");
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = false }});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("thaumiel.dll in the game folder is not the installed version, so the patch is being reinstalled"));
    try std.testing.expectEqualStrings("patch", try world.read("game/thaumiel.dll"));
    try std.testing.expect(!(try world.state()).combat_logger);
}

test "a kept logger that's gone is said, and put back on yes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const sha = try world.keepLogger("a");
    const dll = try world.read("game/thaumiel.dll");
    try world.tmp.dir.deleteFile(std.testing.io, "game/thaumiel.dll");
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("warning: The combat logger is missing from the game folder.\n"));
    try std.testing.expect(recorder.asked("Put the combat logger back? [yes]"));
    try std.testing.expectEqualSlices(u8, dll, try world.read("game/thaumiel.dll"));
    try std.testing.expect((try world.state()).combat_logger);
    try std.testing.expectEqualStrings(sha, try world.recordedDll());
}

test "no to a kept logger that's gone brings the normal one, and the copy stays" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.keepLogger("a");
    const dll = try world.read("game/thaumiel.dll");
    try world.tmp.dir.deleteFile(std.testing.io, "game/thaumiel.dll");
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = false }});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.finished());
    try std.testing.expectEqualStrings("patch", try world.read("game/thaumiel.dll"));
    try std.testing.expect(!(try world.state()).combat_logger);
    try std.testing.expectEqualSlices(u8, dll, try world.read("ZZZPSTools/logger/thaumiel.dll"));
}

test "a kept logger that's gone with no usable copy is said, and not asked about" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_]?[]const u8{ null, "junk" }) |copy| {
        const world = try World.init(allocator, &.{1});
        defer world.deinit();
        _ = try world.keepLogger("a");
        try world.tmp.dir.deleteFile(std.testing.io, "game/thaumiel.dll");
        try world.tmp.dir.deleteFile(std.testing.io, "ZZZPSTools/logger/thaumiel.dll");
        if (copy) |bytes| try world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ZZZPSTools/logger/thaumiel.dll", .data = bytes });
        var recorder: Recorder = .init(allocator, &.{});
        try world.run(&recorder, .{ .console = false, .logs = false });
        try std.testing.expect(recorder.finished());
        try std.testing.expect(recorder.saw("warning: The combat logger is missing from the game folder.\n"));
        try std.testing.expect(!recorder.saw("Add exclusions"));
        try std.testing.expect(recorder.saw("The normal thaumiel.dll goes in for now."));
        try std.testing.expectEqualStrings("patch", try world.read("game/thaumiel.dll"));
        try std.testing.expect(!(try world.state()).combat_logger);
    }
}

test "the logger flags are read, and the later one wins" {
    try std.testing.expectEqual(@as(?bool, true), parseFlags(&.{"--logger"}).?.logger);
    try std.testing.expectEqual(@as(?bool, false), parseFlags(&.{"--no-logger"}).?.logger);
    try std.testing.expectEqual(@as(?bool, false), parseFlags(&.{ "--logger", "--no-logger" }).?.logger);
    try std.testing.expectEqual(@as(?bool, true), parseFlags(&.{ "--no-logger", "--logger" }).?.logger);
    try std.testing.expectEqual(@as(?bool, null), parseFlags(&.{}).?.logger);
}

test "--no-logger puts the normal one back and is remembered, and --logger brings it back from the copy" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const sha = try world.keepLogger("a");
    const dll = try world.read("game/thaumiel.dll");
    const launcher = try world.read("game/remielle.exe");

    var off: Recorder = .init(allocator, &.{});
    try world.run(&off, .{ .console = false, .logs = false, .logger = false });
    try std.testing.expect(off.finished());
    try std.testing.expect(off.saw("info: The combat logger is off. `ZZZPSTools run --logger` turns it back on."));
    try std.testing.expect(!off.saw("The combat logger is on."));
    try std.testing.expectEqualStrings("patch", try world.read("game/thaumiel.dll"));
    try std.testing.expect(!(try world.state()).combat_logger);
    try std.testing.expectEqualSlices(u8, dll, try world.read("ZZZPSTools/logger/thaumiel.dll"));

    world.system = .{};
    var still: Recorder = .init(allocator, &.{});
    try world.run(&still, .{ .console = false, .logs = false });
    try std.testing.expect(still.finished());
    try std.testing.expect(!still.saw("combat logger"));
    try std.testing.expectEqualStrings("patch", try world.read("game/thaumiel.dll"));

    world.system = .{};
    var on: Recorder = .init(allocator, &.{});
    try world.run(&on, .{ .console = false, .logs = false, .logger = true });
    try std.testing.expect(on.finished());
    try std.testing.expect(on.saw("info: The combat logger is on."));
    try std.testing.expectEqualSlices(u8, dll, try world.read("game/thaumiel.dll"));
    try std.testing.expectEqualSlices(u8, launcher, try world.read("game/remielle.exe"));
    try std.testing.expect((try world.state()).combat_logger);
    try std.testing.expectEqualStrings(sha, try world.recordedDll());

    world.system = .{};
    var kept: Recorder = .init(allocator, &.{});
    try world.run(&kept, .{ .console = false, .logs = false });
    try std.testing.expect(kept.finished());
    try std.testing.expect(kept.saw("info: The combat logger is on."));
}

test "--logger on a kept logger does nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const sha = try world.keepLogger("a");
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false, .logger = true });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("info: The combat logger is on."));
    try std.testing.expectEqualStrings(sha, try world.recordedDll());
}

test "--logger on a kept logger that doesn't fit asks once, the usual question" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try world.keepMisfit();
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = false }});
    try world.run(&recorder, .{ .console = false, .logs = false, .logger = true });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("The combat logger doesn't support CNBetaWin3.3.4 yet."));
    try std.testing.expect(!recorder.asked("Turn it on anyway?"));
}

test "--logger takes a logger dropped in, without Keep?" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const sha = try world.dropLogger("a");
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false, .logger = true });
    try std.testing.expect(recorder.finished());
    try std.testing.expect((try world.state()).combat_logger);
    try std.testing.expectEqualStrings(sha, try world.recordedDll());
    try std.testing.expectEqualSlices(u8, try world.read("game/thaumiel.dll"), try world.read("ZZZPSTools/logger/thaumiel.dll"));
}

test "--logger asks for a file when there's no copy, until it gets a logger" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const logger_file = try logger_mod.fakeLogger(allocator, "CNBetaWin3.3.4", "a");
    var recorder: Recorder = .init(allocator, &.{
        .{ .text = try world.fileAt("missing.dll", null) },
        .{ .text = world.game },
        .{ .text = try world.fileAt("normal.dll", "patch") },
        .{ .text = try std.fmt.allocPrint(allocator, "\"{s}\"", .{try world.fileAt("logger.dll", logger_file)}) },
    });
    try world.run(&recorder, .{ .console = false, .logs = false, .logger = true });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Combat logger file (its thaumiel.dll), or Enter to skip [skip]\n  = file .dll\n"));
    try std.testing.expect(recorder.asked("Combat logger file (its thaumiel.dll), or Enter to skip"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, recorder.log.written(), "can't be opened"));
    try std.testing.expect(recorder.saw("isn't a combat logger."));
    try std.testing.expectEqualSlices(u8, logger_file, try world.read("game/thaumiel.dll"));
    try std.testing.expectEqualSlices(u8, logger_file, try world.read("ZZZPSTools/logger/thaumiel.dll"));
    try std.testing.expect((try world.state()).combat_logger);
}

test "--logger with no copy and Enter changes nothing, and the game still starts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{.{ .text = "skip" }});
    try world.run(&recorder, .{ .console = false, .logs = false, .logger = true });
    try std.testing.expect(recorder.finished());
    // The default is what makes Enter work: the real question asks again without one.
    try std.testing.expect(recorder.asked("Combat logger file (its thaumiel.dll), or Enter to skip [skip]"));
    try std.testing.expect(recorder.saw("The combat logger stays off."));
    try std.testing.expectEqualStrings("patch", try world.read("game/thaumiel.dll"));
    try std.testing.expect(!(try world.state()).combat_logger);
    try std.testing.expect(world.system.launched_at != null);
}

test "--logger with a damaged copy asks for a file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try world.writeCopy("junk");
    var recorder: Recorder = .init(allocator, &.{.{ .text = "SKIP" }});
    try world.run(&recorder, .{ .console = false, .logs = false, .logger = true });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Combat logger file (its thaumiel.dll), or Enter to skip"));
}

test "--logger on a copy that doesn't fit asks first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const copy = try logger_mod.fakeLogger(allocator, "CNBetaWin3.3.3", "a");
    {
        const world = try World.init(allocator, &.{1});
        defer world.deinit();
        try world.writeCopy(copy);
        var no: Recorder = .init(allocator, &.{.{ .yes_no = false }});
        try world.run(&no, .{ .console = false, .logs = false, .logger = true });
        try std.testing.expect(no.finished());
        try std.testing.expect(no.saw("It was made for CNBetaWin3.3.3, but the game is CNBetaWin3.3.4, so it will switch itself off."));
        try std.testing.expect(no.asked("Turn it on anyway? [no]"));
        try std.testing.expect(no.saw("A logger made for CNBetaWin3.3.4 can be dropped into the game folder, or given to `ZZZPSTools setup`."));
        try std.testing.expectEqualStrings("patch", try world.read("game/thaumiel.dll"));
        try std.testing.expect(!(try world.state()).combat_logger);
    }
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try world.writeCopy(copy);
    var yes: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try world.run(&yes, .{ .console = false, .logs = false, .logger = true });
    try std.testing.expect(yes.finished());
    try std.testing.expectEqualSlices(u8, copy, try world.read("game/thaumiel.dll"));
    const saved = try world.state();
    try std.testing.expect(saved.combat_logger);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", saved.logger_answered);
}

test "--logger on a dropped-in logger that doesn't fit, answered no, leaves the copy alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const copy = try logger_mod.fakeLogger(allocator, "CNBetaWin3.3.4", "good");
    try world.writeCopy(copy);
    _ = try world.dropLoggerFor("CNBetaWin3.3.3", "a");
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = false }});
    try world.run(&recorder, .{ .console = false, .logs = false, .logger = true });
    try std.testing.expect(recorder.finished());
    try std.testing.expectEqualStrings("patch", try world.read("game/thaumiel.dll"));
    try std.testing.expectEqualSlices(u8, copy, try world.read("ZZZPSTools/logger/thaumiel.dll"));
    try std.testing.expect(!(try world.state()).combat_logger);
}

test "--no-logger on a dropped-in logger keeps it only when there's no copy" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    {
        const world = try World.init(allocator, &.{1});
        defer world.deinit();
        _ = try world.dropLoggerFor("CNBetaWin3.3.4", "a");
        const dll = try world.read("game/thaumiel.dll");
        var recorder: Recorder = .init(allocator, &.{});
        try world.run(&recorder, .{ .console = false, .logs = false, .logger = false });
        try std.testing.expect(recorder.finished());
        try std.testing.expectEqualStrings("patch", try world.read("game/thaumiel.dll"));
        try std.testing.expectEqualSlices(u8, dll, try world.read("ZZZPSTools/logger/thaumiel.dll"));
    }
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const copy = try logger_mod.fakeLogger(allocator, "CNBetaWin3.3.4", "good");
    try world.writeCopy(copy);
    _ = try world.dropLoggerFor("CNBetaWin3.3.3", "a");
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false, .logger = false });
    try std.testing.expect(recorder.finished());
    try std.testing.expectEqualStrings("patch", try world.read("game/thaumiel.dll"));
    try std.testing.expectEqualSlices(u8, copy, try world.read("ZZZPSTools/logger/thaumiel.dll"));
}

test "--no-logger leaves a kept logger in place when it can't be copied" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.keepLogger("a");
    const dll = try world.read("game/thaumiel.dll");
    try world.tmp.dir.deleteTree(io, "ZZZPSTools/logger");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/logger", .data = "in the way" });
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false, .logger = false });
    try std.testing.expect(recorder.finished());
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, recorder.log.written(), "couldn't keep its own copy"));
    try std.testing.expect(recorder.saw("warning: The combat logger stays in the game folder for now, so it isn't lost."));
    try std.testing.expect(!recorder.saw("turns it back on"));
    try std.testing.expectEqualSlices(u8, dll, try world.read("game/thaumiel.dll"));
    try std.testing.expect((try world.state()).combat_logger);
}

test "--no-logger on a dropped-in logger it can't copy leaves it, and Keep? decides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/logger", .data = "in the way" });
    _ = try world.dropLoggerFor("CNBetaWin3.3.4", "a");
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = false }});
    try world.run(&recorder, .{ .console = false, .logs = false, .logger = false });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("warning: The combat logger stays in the game folder for now, so it isn't lost."));
    try std.testing.expect(recorder.asked("Keep the combat logger?"));
    try std.testing.expect(!recorder.saw("turns it back on"));
}

test "the version question's yes leaves a logger it can't copy in place" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try world.keepMisfit();
    const dll = try world.read("game/thaumiel.dll");
    try world.tmp.dir.deleteTree(io, "ZZZPSTools/logger");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/logger", .data = "in the way" });
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("warning: The combat logger stays in the game folder for now, so it isn't lost."));
    try std.testing.expect(!recorder.saw("turns it back on"));
    try std.testing.expectEqualSlices(u8, dll, try world.read("game/thaumiel.dll"));
    const saved = try world.state();
    try std.testing.expect(saved.combat_logger);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", saved.logger_answered);
}

test "--no-logger when already off says nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false, .logger = false });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!recorder.saw("combat logger"));
}

test "with Node.js missing, run warns and still starts, and there's no on line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.keepLogger("a");
    world.system.no_node = true;
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.saw("warning: The combat logger needs Node.js"));
    try std.testing.expect(recorder.saw("https://nodejs.org"));
    try std.testing.expect(recorder.saw("data\\logs"));
    try std.testing.expect(!recorder.saw("The combat logger is on."));
    try std.testing.expect(world.system.launched_at != null);
}

test "Node.js in the logger's own tools folder counts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.keepLogger("a");
    world.system.no_node = true;
    try world.tmp.dir.createDirPath(std.testing.io, "game/Combat Logs/.tools/node");
    try world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "game/Combat Logs/.tools/node/node.exe", .data = "pretend" });
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(!recorder.saw("needs Node.js"));
    try std.testing.expect(recorder.saw("info: The combat logger is on."));
}

const node_warning = "warning: The combat logger needs Node.js";

/// Hides Node.js from `world`, and serves a pretend nodejs.org to download it from.
fn withoutNode(world: *World) !void {
    world.system.no_node = true;
    world.net.record_urls = true;
    try world.tmp.dir.createDirPath(std.testing.io, "scratch");
    const scratch = try std.fs.path.join(world.allocator, &.{ std.fs.path.dirname(world.game).?, "scratch" });
    try testing.addNode(world.allocator, std.testing.io, &world.net, scratch, &testing.node_files);
}

/// Puts a Node.js that was downloaded earlier in `world`'s toolchain folder.
fn writeKeptNode(world: *World) !void {
    const io = std.testing.io;
    try world.tmp.dir.createDirPath(io, "ZZZPSTools/toolchain/node/v26.15.1");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/toolchain/node/v26.15.1/node.exe", .data = "pretend node" });
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/toolchain/node/v26.15.1/LICENSE", .data = "pretend licence" });
}

/// Puts a file where the logger's own Node.js folder belongs, so none can be put in the game.
fn blockNodeFolder(world: *World) !void {
    try world.tmp.dir.createDirPath(std.testing.io, "game/Combat Logs/.tools");
    try world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "game/Combat Logs/.tools/node", .data = "in the way" });
}

fn askedNodeSite(world: *World) bool {
    for (world.net.urls.items) |url| {
        if (std.mem.startsWith(u8, url, "https://nodejs.org/")) return true;
    }
    return false;
}

/// A world with a logger that was kept, then turned off: only ZZZPSTools' copy has it.
fn withLoggerOff(allocator: std.mem.Allocator) !*World {
    const world = try World.init(allocator, &.{1});
    errdefer world.deinit();
    _ = try world.keepLogger("a");
    var off: Recorder = .init(allocator, &.{});
    try world.run(&off, .{ .console = false, .logs = false, .logger = false });
    world.system = .{};
    return world;
}

test "--logger offers Node.js, and starts with it in" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try withLoggerOff(allocator);
    defer world.deinit();
    try withoutNode(world);
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try world.run(&recorder, .{ .console = false, .logs = false, .logger = true });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Download Node.js 26.15.1"));
    try std.testing.expect(recorder.saw("info: Node.js 26.15.1 is in the game's Combat Logs folder now"));
    try std.testing.expect(recorder.saw("info: The combat logger is on."));
    try std.testing.expect(!recorder.saw(node_warning));
    try std.testing.expect(world.exists("game/Combat Logs/.tools/node/node.exe"));
    try std.testing.expect(world.system.launched_at != null);
}

test "--logger with Node.js there asks and requests nothing about it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try withLoggerOff(allocator);
    defer world.deinit();
    try withoutNode(world);
    world.system.no_node = false;
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false, .logger = true });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!recorder.asked("Node.js"));
    try std.testing.expect(!recorder.saw("Node.js"));
    try std.testing.expect(!askedNodeSite(world));
    try std.testing.expect(recorder.saw("info: The combat logger is on."));
}

test "a No to Node.js at run warns once and still starts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try withLoggerOff(allocator);
    defer world.deinit();
    try withoutNode(world);
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = false }});
    try world.run(&recorder, .{ .console = false, .logs = false, .logger = true });
    try std.testing.expect(recorder.finished());
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, recorder.log.written(), node_warning));
    try std.testing.expect(!recorder.saw("The combat logger is on."));
    try std.testing.expect(!world.exists("game/Combat Logs/.tools/node/node.exe"));
    try std.testing.expect(world.system.launched_at != null);
}

test "a logger kept at run is offered Node.js" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.dropLogger("a");
    try withoutNode(world);
    var recorder: Recorder = .init(allocator, &.{ .{ .yes_no = true }, .{ .yes_no = true } });
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.finished());
    const questions = recorder.questions.written();
    const keep = std.mem.indexOf(u8, questions, "Keep the combat logger?").?;
    try std.testing.expect(keep < std.mem.indexOf(u8, questions, "Download Node.js").?);
    try std.testing.expect(world.exists("game/Combat Logs/.tools/node/node.exe"));
    try std.testing.expect(!recorder.saw(node_warning));
}

test "a newer logger kept over the old one is offered Node.js" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.keepLogger("a");
    const newer = try world.dropLogger("b");
    try withoutNode(world);
    var recorder: Recorder = .init(allocator, &.{ .{ .yes_no = true }, .{ .yes_no = true } });
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.asked("Keep the combat logger?"));
    try std.testing.expectEqualStrings(newer, try world.recordedDll());
    try std.testing.expect(recorder.asked("Download Node.js 26.15.1"));
    try std.testing.expect(recorder.finished());
    try std.testing.expect(world.exists("game/Combat Logs/.tools/node/node.exe"));
    try std.testing.expect(!recorder.saw(node_warning));
}

test "the same logger put back from the copy is only warned about" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.keepLogger("a");
    try world.tmp.dir.deleteFile(std.testing.io, "game/thaumiel.dll");
    try withoutNode(world);
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.asked("Put the combat logger back? [yes]"));
    try std.testing.expect((try world.state()).combat_logger);
    try std.testing.expect(!recorder.asked("Node.js"));
    try std.testing.expect(!askedNodeSite(world));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, recorder.log.written(), node_warning));
}

test "a logger that was already on is only warned about" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.keepLogger("a");
    try withoutNode(world);
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(!recorder.asked("Node.js"));
    try std.testing.expect(!askedNodeSite(world));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, recorder.log.written(), node_warning));
}

test "a kept Node.js goes back in when Combat Logs was deleted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.keepLogger("a");
    try writeKeptNode(world);
    try world.tmp.dir.deleteTree(io, "game/Combat Logs");
    try withoutNode(world);
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(!recorder.asked("Node.js"));
    try std.testing.expect(!askedNodeSite(world));
    try std.testing.expect(!recorder.saw(node_warning));
    try std.testing.expect(recorder.saw("info: The combat logger is on."));
    try std.testing.expect(world.exists("game/Combat Logs/.tools/node/node.exe"));
}

test "Kaysanrooms without Node.js warns before the game starts, and only once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_]sourcetable.Source{ .kaysanrooms, .kaysanrooms_no_voices }) |source| {
        const world = try World.initKaysan(allocator, &.{1}, source);
        defer world.deinit();
        world.ctl.prepared = .{ .ok = true, .output = try world.prepared() };
        world.system.no_node = true;
        world.statusOnLaunch("Combat logger: ON\r\nSummaries: OFF - Node.js was not found.\r\n");
        var recorder: Recorder = .init(allocator, &.{});
        try world.run(&recorder, no_questions);
        const said = recorder.log.written();
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, said, node_warning));
        try std.testing.expect(std.mem.indexOf(u8, said, node_warning).? < std.mem.indexOf(u8, said, "Starting the game.").?);
        try std.testing.expect(recorder.saw("stay loose in data\\battlestats"));
        try std.testing.expect(!recorder.saw("The combat logger says it can't make its files."));
        try std.testing.expect(!recorder.asked("Node.js"));
    }
}

/// Whether the states reported while the game ran say Node.js is missing: all of them alike.
fn nodeShownMissing(recorder: *Recorder) !bool {
    var running: ?bool = null;
    for (recorder.states.items) |reported| {
        if (reported.phase != .running) continue;
        if (running) |before| try std.testing.expectEqual(before, reported.node_missing);
        running = reported.node_missing;
    }
    return running orelse error.NeverRan;
}

test "Play's state says when the logger can't make its files without Node.js" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_]bool{ true, false }) |missing| {
        const kaysan = try World.initKaysan(allocator, &.{1}, .kaysanrooms);
        defer kaysan.deinit();
        kaysan.ctl.prepared = .{ .ok = true, .output = try kaysan.prepared() };
        kaysan.system.no_node = missing;
        var bundled: Recorder = .init(allocator, &.{});
        try kaysan.run(&bundled, no_questions);
        try std.testing.expectEqual(missing, try nodeShownMissing(&bundled));

        const world = try World.init(allocator, &.{1});
        defer world.deinit();
        _ = try world.keepLogger("a");
        world.system.no_node = missing;
        var kept: Recorder = .init(allocator, &.{});
        try world.run(&kept, .{ .console = false, .logs = false });
        try std.testing.expectEqual(missing, try nodeShownMissing(&kept));
    }
}

/// Two worlds on a PC without Node.js on PATH: Kaysanrooms with its own logger, and Battle-stats
/// with a kept one.
fn loggerWorlds(allocator: std.mem.Allocator) ![2]*World {
    const kaysan = try World.initKaysan(allocator, &.{1}, .kaysanrooms);
    kaysan.ctl.prepared = .{ .ok = true, .output = try kaysan.prepared() };
    const kept = try World.init(allocator, &.{1});
    _ = try kept.keepLogger("a");
    for ([_]*World{ kaysan, kept }) |world| world.system.no_node = true;
    return .{ kaysan, kept };
}

/// Every state with a logger says whether Node.js is `missing`, from before the game starts.
fn expectNodeShown(recorder: *Recorder, missing: bool) !void {
    var starting = false;
    for (recorder.states.items) |state| {
        try std.testing.expectEqual(state.logger and missing, state.node_missing);
        starting = starting or (state.logger and state.phase == .starting);
    }
    try std.testing.expect(starting);
}

test "Play's state never calls a logger active that lacks Node.js, from the first one on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    // One kept in the toolchain folder goes back in before the launch, so it isn't missing.
    for ([_]bool{ false, true }) |kept| {
        for (try loggerWorlds(allocator)) |world| {
            defer world.deinit();
            if (kept) try writeKeptNode(world);
            var recorder: Recorder = .init(allocator, &.{});
            try world.run(&recorder, .{ .console = false, .logs = false });
            try expectNodeShown(&recorder, !kept);
        }
    }
}

test "Node.js that couldn't be copied in after a Yes is missing in Play's state from the first one on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.dropLogger("a");
    try withoutNode(world);
    try blockNodeFolder(world);
    var recorder: Recorder = .init(allocator, &.{ .{ .yes_no = true }, .{ .yes_no = true } });
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.saw("warning: Node.js couldn't be put in the game's Combat Logs folder."));
    try expectNodeShown(&recorder, true);
}

test "a kept Node.js that can't go back in is on Play's card before the game starts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const Launch = struct {
        recorder: *Recorder,
        shown: ?RunState = null,

        fn call(context: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.shown = self.recorder.lastState();
        }
    };
    for (try loggerWorlds(allocator)) |world| {
        defer world.deinit();
        try writeKeptNode(world);
        try blockNodeFolder(world);
        var recorder: Recorder = .init(allocator, &.{});
        var launch_: Launch = .{ .recorder = &recorder };
        world.system.on_launch = .{ .context = &launch_, .call = Launch.call };
        try world.run(&recorder, .{ .console = false, .logs = false });
        try std.testing.expect(recorder.saw("warning: Node.js couldn't be put in the game's Combat Logs folder."));
        try std.testing.expect(launch_.shown.?.logger and launch_.shown.?.node_missing);
    }
}

test "without a logger, run says nothing about Node.js" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try withoutNode(world);
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(!recorder.asked("Node.js"));
    try std.testing.expect(!recorder.saw("Node.js"));
    try std.testing.expect(!askedNodeSite(world));
    try std.testing.expect(!try nodeShownMissing(&recorder));
}

test "a Stop while run looks up Node.js starts no servers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try withLoggerOff(allocator);
    defer world.deinit();
    world.system.no_node = true;
    try world.net.failWith("https://nodejs.org/", .{ .err = error.Interrupted }, 1);
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Interrupted, world.run(&recorder, .{ .console = false, .logs = false, .logger = true }));
    try std.testing.expectEqual(@as(usize, 0), world.system.helper_argv.len);
    try std.testing.expect(world.system.launched_at == null);
}

test "a logger that doesn't fit, tried anyway, says so instead of the on line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try world.keepMisfit();
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = false }});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.saw("warning: The combat logger is on, but it was made for CNBetaWin3.3.3 and the game is CNBetaWin3.3.4, so it will probably switch itself off."));
    try std.testing.expect(!recorder.saw("info: The combat logger is on."));
}

test "the status file saying ON says nothing, and clears what it refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.keepLogger("a");
    var refused = try world.state();
    refused.logger_refused = "CNBetaWin3.3.3";
    try world.saveState(refused);
    world.statusOnLaunch("Combat logger: ON\r\nGame version: CNBetaWin3.3.4 (supported)\r\nSummaries: ON\r\n");
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expectEqualStrings("", (try world.state()).logger_refused);
    try std.testing.expect(!recorder.saw("warning: "));
}

test "the status file saying it wasn't made for this version warns, and the next run asks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.keepLogger("a");
    world.statusOnLaunch("Combat logger: OFF\r\n\r\nThis game version is not the one this logger was made for (CNBetaWin3.3.3),\r\n");
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.saw("warning: The combat logger switched itself off: it wasn't made for this version of the game. The game plays normally without it."));
    try std.testing.expect(recorder.saw("The next `ZZZPSTools run` asks what to do."));
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try world.state()).logger_refused);

    world.system = .{};
    var next: Recorder = .init(allocator, &.{.{ .yes_no = false }});
    try world.run(&next, .{ .console = false, .logs = false });
    try std.testing.expect(next.finished());
    try std.testing.expect(next.asked("The combat logger doesn't support CNBetaWin3.3.4 yet."));
}

test "already answered for this version, the status warning doesn't promise a question" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.keepLogger("a");
    var answered = try world.state();
    answered.logger_answered = "CNBetaWin3.3.4";
    try world.saveState(answered);
    world.statusOnLaunch("Combat logger: OFF\r\n\r\nThis game version is not the one this logger was made for (CNBetaWin3.3.3),\r\n");
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.saw("The combat logger switched itself off"));
    try std.testing.expect(!recorder.saw("The next `ZZZPSTools run`"));
}

test "logger-disable.txt is only an info line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.keepLogger("a");
    world.statusOnLaunch("Combat logger: OFF\r\n\r\nTurned off by logger-disable.txt next to remielle.exe. The game itself works normally.\r\n");
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.saw("info: The combat logger is switched off by logger-disable.txt next to remielle.exe."));
    try std.testing.expectEqualStrings("", (try world.state()).logger_refused);
}

test "any other OFF points at the file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.keepLogger("a");
    world.statusOnLaunch("Combat logger: OFF\r\n\r\nSomething new.\r\n");
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.saw("warning: The combat logger says it's off. Combat Logs\\logger status.txt in the game folder says why."));
}

test "summaries off warns unless Node.js already did" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_]bool{ false, true }) |no_node| {
        const world = try World.init(allocator, &.{1});
        defer world.deinit();
        _ = try world.keepLogger("a");
        world.system.no_node = no_node;
        world.statusOnLaunch("Combat logger: ON\r\nSummaries: OFF - Node.js was not found.\r\n");
        var recorder: Recorder = .init(allocator, &.{});
        try world.run(&recorder, .{ .console = false, .logs = false });
        try std.testing.expectEqual(!no_node, recorder.saw("warning: The combat logger says it can't make its files. Combat Logs\\logger status.txt in the game folder says why."));
    }
}

test "a status file from before this launch is ignored" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.keepLogger("a");
    world.status_text = "Combat logger: OFF\r\nSomething old.\r\n";
    try world.writeStatus(world.system.unix_now - 60);
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(!recorder.saw("says it's off"));
}

test "keeping a logger makes a copy" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.keepLogger("a");
    try std.testing.expectEqualSlices(u8, try world.read("game/thaumiel.dll"), try world.read("ZZZPSTools/logger/thaumiel.dll"));
}

test "a logger kept before there was a copy gets one, without a word" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.keepLogger("a");
    try world.tmp.dir.deleteFile(std.testing.io, "ZZZPSTools/logger/thaumiel.dll");
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.finished());
    try std.testing.expectEqualSlices(u8, try world.read("game/thaumiel.dll"), try world.read("ZZZPSTools/logger/thaumiel.dll"));
    try std.testing.expect(!recorder.saw("copy"));
}

test "a copy that can't be made is one warning, and the game still starts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ZZZPSTools/logger", .data = "in the way" });
    _ = try world.dropLogger("a");
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, recorder.log.written(), "couldn't keep its own copy"));
    try std.testing.expect(recorder.saw("warning: ZZZPSTools couldn't keep its own copy of the combat logger"));
    try std.testing.expect((try world.state()).combat_logger);
    try std.testing.expect(world.system.launched_at != null);
}

test "a logger that doesn't fit says so, and Keep? defaults to no" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.dropLoggerFor("CNBetaWin3.3.3", "a");
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = false }});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("It was made for CNBetaWin3.3.3, but the game is CNBetaWin3.3.4, so it will switch itself off."));
    try std.testing.expect(recorder.asked("Keep the combat logger? [no]"));
    try std.testing.expectEqualStrings("patch", try world.read("game/thaumiel.dll"));
    try std.testing.expect(!world.exists("ZZZPSTools/logger/thaumiel.dll"));
}

test "yes to a logger that doesn't fit is the answer for this version, with no second question" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.dropLoggerFor("CNBetaWin3.3.3", "a");
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.finished());
    const saved = try world.state();
    try std.testing.expect(saved.combat_logger);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", saved.logger_answered);
}

test "a fitting logger's Keep? still defaults to yes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.dropLoggerFor("CNBetaWin3.3.4", "a");
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Keep the combat logger? [yes]"));
    try std.testing.expect(!recorder.saw("It was made for"));
}

test "a kept logger that doesn't fit is asked about, and no is remembered for this version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try world.keepMisfit();
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = false }});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("The combat logger doesn't support CNBetaWin3.3.4 yet. Switch to the normal thaumiel.dll for now? [yes]"));
    const saved = try world.state();
    try std.testing.expect(saved.combat_logger);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", saved.logger_answered);

    world.system = .{};
    var again: Recorder = .init(allocator, &.{});
    try world.run(&again, .{ .console = false, .logs = false });
    try std.testing.expect(again.finished());
    try std.testing.expect((try world.state()).combat_logger);
}

test "yes to a kept logger that doesn't fit brings the normal one, and is remembered" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try world.keepMisfit();
    const dll = try world.read("game/thaumiel.dll");
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("The combat logger is off. A logger made for CNBetaWin3.3.4 turns it back on: drop it into the game folder, or use `ZZZPSTools setup`."));
    try std.testing.expectEqualStrings("patch", try world.read("game/thaumiel.dll"));
    try std.testing.expectEqualSlices(u8, dll, try world.read("ZZZPSTools/logger/thaumiel.dll"));
    const saved = try world.state();
    try std.testing.expect(!saved.combat_logger);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", saved.logger_answered);

    world.system = .{};
    var again: Recorder = .init(allocator, &.{});
    try world.run(&again, .{ .console = false, .logs = false });
    try std.testing.expect(again.finished());
    try std.testing.expectEqualStrings("patch", try world.read("game/thaumiel.dll"));
}

test "a new game version asks again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try world.keepMisfit();
    var answered = try world.state();
    answered.logger_answered = "CNBetaWin3.3.3";
    try world.saveState(answered);
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = false }});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("The combat logger doesn't support CNBetaWin3.3.4 yet."));
}

test "a logger that said it wasn't made for this version is asked about, whatever it names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.keepLogger("a");
    var refused = try world.state();
    refused.logger_refused = "CNBetaWin3.3.4";
    try world.saveState(refused);
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = false }});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("The combat logger doesn't support CNBetaWin3.3.4 yet."));
}

test "a different logger clears what was remembered" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.keepLogger("a");
    var remembered = try world.state();
    remembered.logger_answered = "CNBetaWin3.3.4";
    remembered.logger_refused = "CNBetaWin3.3.4";
    try world.saveState(remembered);
    _ = try world.dropLoggerFor("CNBetaWin3.3.4", "b");
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.finished());
    const saved = try world.state();
    try std.testing.expect(saved.combat_logger);
    try std.testing.expectEqualStrings("", saved.logger_answered);
    try std.testing.expectEqualStrings("", saved.logger_refused);
}

test "a kept logger replaced by another file is reinstalled, and a newer logger is asked about again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.keepLogger("a");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/thaumiel.dll", .data = "something else" });
    var replaced: Recorder = .init(allocator, &.{});
    try world.run(&replaced, .{ .console = false, .logs = false });
    try std.testing.expect(replaced.finished());
    try std.testing.expectEqualStrings("patch", try world.read("game/thaumiel.dll"));
    try std.testing.expect(!(try world.state()).combat_logger);
    world.system = .{};

    const first = try world.keepLogger("a");
    const newer = try world.dropLogger("b");
    try std.testing.expect(!std.mem.eql(u8, first, newer));
    var asked: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try world.run(&asked, .{ .console = false, .logs = false });
    try std.testing.expect(asked.finished());
    try std.testing.expect(asked.asked("Keep the combat logger?"));
    try std.testing.expectEqualStrings(newer, try world.recordedDll());
    try std.testing.expect((try world.state()).combat_logger);
}

test "remielle.exe is reinstalled alone while a logger is kept" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const sha = try world.keepLogger("a");
    const dll = try world.read("game/thaumiel.dll");
    try world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "game/remielle.exe", .data = "changed" });
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("remielle.exe in the game folder is not the installed version, so the patch is being reinstalled"));
    try std.testing.expectEqualStrings("launcher", try world.read("game/remielle.exe"));
    try std.testing.expectEqualSlices(u8, dll, try world.read("game/thaumiel.dll"));
    try std.testing.expect((try world.state()).combat_logger);
    try std.testing.expectEqualStrings(sha, try world.recordedDll());
}

test "with the logger kept, run tells it where the logs are and says it's on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.dropLogger("a");
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.saw("info: The combat logger is on."));
    const told = try world.read("game/Combat Logs/.tools/server-logs.txt");
    try std.testing.expect(std.fs.path.isAbsolute(told));
    try std.testing.expect(std.mem.endsWith(u8, told, "ZZZPSTools\\data\\logs"));
}

test "a logger that can't be told where the logs are is only a warning" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    // A file where its folder would go.
    try world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "game/Combat Logs", .data = "in the way" });
    _ = try world.dropLogger("a");
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.saw("warning: The combat logger couldn't be told where the battle logs are, so it may not save this session's battles."));
    try std.testing.expect(recorder.saw("info: The combat logger is on."));
    try std.testing.expect(world.system.launched_at != null);
}

test "without a kept logger nothing is written into the game folder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(!world.exists("game/Combat Logs"));
    try std.testing.expect(!recorder.saw("combat logger"));
}

const upstream_swap = "info: thaumiel.dll in the game folder is a combat logger, and Upstream remielle doesn't use one, so the normal thaumiel.dll went back in.";
const upstream_copy = "info: ZZZPSTools keeps its copy of the logger. After switching back to Battle-stats, `ZZZPSTools run --logger` turns it on.";

test "on Upstream, a kept logger makes way for the normal thaumiel.dll, and its copy is kept" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.keepLogger("a");
    const dll = try world.read("game/thaumiel.dll");
    // Battle-stats' run told the logger where its logs are; Upstream's mustn't.
    try world.tmp.dir.deleteTree(io, "game/Combat Logs");
    // The copy is made from the game folder's logger.
    try world.tmp.dir.deleteTree(io, "ZZZPSTools/logger");
    try world.onUpstream();
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw(upstream_swap));
    try std.testing.expect(recorder.saw(upstream_copy));
    try std.testing.expect(!recorder.saw("The combat logger is on."));
    try std.testing.expectEqualStrings("patch", try world.read("game/thaumiel.dll"));
    try std.testing.expectEqualSlices(u8, dll, try world.read("ZZZPSTools/logger/thaumiel.dll"));
    try std.testing.expect(!(try world.state()).combat_logger);
    try std.testing.expect(!world.exists("game/Combat Logs"));
    try std.testing.expect(world.system.launched_at != null);

    world.system = .{};
    var again: Recorder = .init(allocator, &.{});
    try world.run(&again, .{ .console = false, .logs = false });
    try std.testing.expect(!again.saw("combat logger"));
}

test "on Upstream, a logger dropped in isn't asked about, and becomes the copy when there's none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.dropLogger("a");
    const dll = try world.read("game/thaumiel.dll");
    try world.onUpstream();
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!recorder.asked("Keep the combat logger?"));
    try std.testing.expect(recorder.saw(upstream_swap));
    try std.testing.expectEqualStrings("patch", try world.read("game/thaumiel.dll"));
    try std.testing.expectEqualSlices(u8, dll, try world.read("ZZZPSTools/logger/thaumiel.dll"));
    try std.testing.expect(!(try world.state()).combat_logger);
}

test "on Upstream, a logger dropped in leaves an existing copy alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const copy = try logger_mod.fakeLogger(allocator, "CNBetaWin3.3.4", "kept");
    try world.writeCopy(copy);
    _ = try world.dropLogger("a");
    try world.onUpstream();
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw(upstream_swap));
    try std.testing.expectEqualStrings("patch", try world.read("game/thaumiel.dll"));
    try std.testing.expectEqualSlices(u8, copy, try world.read("ZZZPSTools/logger/thaumiel.dll"));
}

test "on Upstream, a kept logger that's gone isn't asked about" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.keepLogger("a");
    const dll = try world.read("game/thaumiel.dll");
    try world.tmp.dir.deleteFile(std.testing.io, "game/thaumiel.dll");
    try world.onUpstream();
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!recorder.saw("The combat logger is missing"));
    try std.testing.expect(recorder.saw("thaumiel.dll in the game folder is missing, so the patch is being reinstalled"));
    try std.testing.expectEqualStrings("patch", try world.read("game/thaumiel.dll"));
    try std.testing.expectEqualSlices(u8, dll, try world.read("ZZZPSTools/logger/thaumiel.dll"));
    try std.testing.expect(!(try world.state()).combat_logger);
}

test "--logger on Upstream is refused before anything starts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    // A copy --logger would bring back on Battle-stats.
    try world.writeCopy(try logger_mod.fakeLogger(allocator, "CNBetaWin3.3.4", "a"));
    try world.onUpstream();
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, world.run(&recorder, .{ .console = false, .logs = false, .logger = true }));
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("failure: The combat logger works only with Battle-stats (adds combat logs), and the installed server is Upstream remielle, so `--logger` can't turn it on."));
    try std.testing.expect(recorder.saw("info: To use it, run `ZZZPSTools setup` and pick Battle-stats (adds combat logs)."));
    try std.testing.expectEqualStrings("patch", try world.read("game/thaumiel.dll"));
    try std.testing.expect(!(try world.state()).combat_logger);
    try std.testing.expect(world.system.launched_at == null);
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "--no-logger on Upstream says why the normal thaumiel.dll went in, not how to turn it back on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.keepLogger("a");
    try world.onUpstream();
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false, .logger = false });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw(upstream_swap));
    try std.testing.expect(!recorder.saw("turns it back on"));
    try std.testing.expectEqualStrings("patch", try world.read("game/thaumiel.dll"));
    try std.testing.expect(!(try world.state()).combat_logger);
}

test "on Upstream, a logger that can't be copied stops run, and nothing changes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.keepLogger("a");
    const dll = try world.read("game/thaumiel.dll");
    try world.tmp.dir.deleteTree(io, "ZZZPSTools/logger");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/logger", .data = "in the way" });
    try world.onUpstream();
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, world.run(&recorder, .{ .console = false, .logs = false }));
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("failure: thaumiel.dll in the game folder is a combat logger, and ZZZPSTools couldn't keep its own copy of it, so nothing was changed."));
    try std.testing.expect(recorder.saw("info: To keep the logger, move thaumiel.dll out of the game folder yourself, then try again."));
    try std.testing.expectEqualSlices(u8, dll, try world.read("game/thaumiel.dll"));
    try std.testing.expect(world.system.launched_at == null);
}

test "with the logger kept, a battle's originals go once the logger has its copy, with everything it made" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try world.writeDesc();
    _ = try world.dropLogger("a");
    world.system.on_launch = .{ .context = world, .call = World.loggedBattle };
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!world.exists("ZZZPSTools/data/logs/endbattle_1.pb"));
    try std.testing.expect(!world.exists("ZZZPSTools/data/logs/endbattle_1_loadout.json"));
    const folder = try world.onlyBattle();
    try std.testing.expectEqualStrings("{\"format\":\"combat-log/2\"}", try world.read(try std.fs.path.join(allocator, &.{ folder, "combat-log.json" })));
    try std.testing.expect(world.exists(try std.fs.path.join(allocator, &.{ folder, "endbattle_1.pb" })));
    try std.testing.expectEqualStrings("workbook", try world.read(try std.fs.path.join(allocator, &.{ folder, "combat-log.xlsx" })));
    try std.testing.expectEqualStrings("hits", try world.read(try std.fs.path.join(allocator, &.{ folder, "hits.tsv" })));
    // The logger's own folder stays as it made it.
    try std.testing.expect(world.exists("game/Combat Logs/2026-10-22/Battle 1/combat-log.json"));
    try std.testing.expect(world.exists("game/Combat Logs/2026-10-22/Battle 1/hits.tsv"));
    try std.testing.expect(world.exists("game/Combat Logs/2026-10-22/Battle 1/endbattle_1.pb"));
}

test "while the logger is working the originals stay, and the next run finishes the job" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try world.writeDesc();
    _ = try world.dropLogger("a");
    world.system.on_launch = .{ .context = world, .call = World.battleWhileLogging };
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!recorder.saw("warning: "));
    const folder = try world.onlyBattle();
    try std.testing.expect(world.exists(try std.fs.path.join(allocator, &.{ folder, "endbattle_1.pb" })));
    try std.testing.expect(world.exists("ZZZPSTools/data/logs/endbattle_1.pb"));
    try std.testing.expect(!world.exists(try std.fs.path.join(allocator, &.{ folder, "combat-log.json" })));

    // The logger finished after the game closed.
    try world.tmp.dir.deleteFile(io, "game/Combat Logs/.tools/summarize.lock");
    try world.publishLogged();
    world.system = .{};
    var again: Recorder = .init(allocator, &.{});
    try world.run(&again, .{ .console = false, .logs = false });
    try std.testing.expect(again.finished());
    try std.testing.expect(!world.exists("ZZZPSTools/data/logs/endbattle_1.pb"));
    try std.testing.expect(!world.exists("ZZZPSTools/data/logs/endbattle_1_loadout.json"));
    try std.testing.expectEqualStrings(folder, try world.onlyBattle());
    try std.testing.expect(world.exists(try std.fs.path.join(allocator, &.{ folder, "combat-log.json" })));
}

test "stopping with q while the game still runs doesn't take a battle the logger is recording for cut off" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try world.writeDesc();
    _ = try world.dropLogger("a");
    world.system.on_launch = .{ .context = world, .call = World.battleWhileRecording };
    world.system.keys = &.{.{ .at = 20_000, .key = 'q' }};
    // The battle is written while the game runs, as it always is.
    world.system.game_starts_after = 0;
    var recorder: Recorder = .init(allocator, &.{ .{ .yes_no = true }, .{ .yes_no = true } });
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("The game is still running. Stop the servers anyway?"));
    // Filed, but kept loose for the logger.
    _ = try world.onlyBattle();
    try std.testing.expect(world.exists("ZZZPSTools/data/logs/endbattle_1.pb"));
}

test "a game of the wrong version stops run before anything starts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try testing.writeGame(allocator, std.testing.io, world.game, "CNBetaWin3.3.3");
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = false }});
    try std.testing.expectError(error.Aborted, world.run(&recorder, .{}));
    try std.testing.expect(recorder.saw("warning: The game is CNBetaWin3.3.3, but the installed server is for CNBetaWin3.3.4."));
    try std.testing.expect(recorder.saw("The game most likely won't connect to it."));
    try std.testing.expect(recorder.saw("Run `ZZZPSTools setup` again: it can update the game with an update file (.ziff or hdiff package), or install a version for this game."));
    try std.testing.expect(recorder.asked("Start anyway? [no]"));
    try std.testing.expect(world.system.helper_started_at == null);
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

/// What `checkClient` and `checkPatch` are given on Kaysanrooms: the state, the game and where
/// the patch is.
fn kaysanChecks(world: *World) !struct { current: state_mod.State, where: loggersetup.Where } {
    const current = try world.state();
    return .{ .current = current, .where = .{
        .game = current.game.?,
        .game_version = "CNBetaWin3.5.2",
        .patch_dir = try std.fs.path.join(world.allocator, &.{ world.root, "builds", current.active.?.folder, "patch" }),
    } };
}

test "on Kaysanrooms, a game that isn't the pinned client is refused, with no Start anyway?" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.initKaysan(allocator, &.{1}, .kaysanrooms);
    defer world.deinit();
    try world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "game/GameAssembly.dll", .data = testing.game_assembly_351 });
    var recorder: Recorder = .init(allocator, &.{});
    const checks = try kaysanChecks(world);
    try std.testing.expectError(error.Reported, checkClient(world.ctxFor(&recorder, .{}), checks.where.game, checks.current.active.?.selection, checks.current));
    try std.testing.expect(recorder.saw("failure: This Kaysanrooms commit works only with the CNBetaWin3.5.2 game whose GameAssembly.dll its author pinned"));
    try std.testing.expect(!recorder.saw("Start anyway?"));
}

test "on Kaysanrooms, a game of another version is refused, not offered Start anyway?" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.initKaysan(allocator, &.{1}, .kaysanrooms_no_voices);
    defer world.deinit();
    try testing.writeKaysanGame(allocator, std.testing.io, world.game, "CNBetaWin3.5.1", testing.game_assembly_352);
    var recorder: Recorder = .init(allocator, &.{});
    const checks = try kaysanChecks(world);
    try std.testing.expectError(error.Reported, checkClient(world.ctxFor(&recorder, .{}), checks.where.game, checks.current.active.?.selection, checks.current));
    try std.testing.expect(recorder.saw("failure: This Kaysanrooms (no voices) commit is for CNBetaWin3.5.2, but the game in "));
    try std.testing.expect(recorder.saw(" is CNBetaWin3.5.1, so nothing was changed."));
    try std.testing.expect(!recorder.saw("Start anyway?"));
    try std.testing.expect(!recorder.asked("Start anyway?"));
}

test "on Kaysanrooms, a version that differs only in its prefix is refused, not offered Start anyway?" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.initKaysan(allocator, &.{1}, .kaysanrooms);
    defer world.deinit();
    // The same numbers as the commit's CNBetaWin3.5.2, and the pinned GameAssembly.dll.
    try testing.writeKaysanGame(allocator, std.testing.io, world.game, "OSBetaWin3.5.2", testing.game_assembly_352);
    var recorder: Recorder = .init(allocator, &.{});
    const checks = try kaysanChecks(world);
    try std.testing.expectError(error.Reported, checkClient(world.ctxFor(&recorder, .{}), checks.where.game, checks.current.active.?.selection, checks.current));
    try std.testing.expect(recorder.saw("failure: This Kaysanrooms commit is for CNBetaWin3.5.2, but the game in "));
    try std.testing.expect(recorder.saw(" is OSBetaWin3.5.2, so nothing was changed."));
    try std.testing.expect(!recorder.saw("Start anyway?"));
    try std.testing.expect(!recorder.asked("Start anyway?"));
    try std.testing.expect(!recorder.saw("most likely won't connect"));
}

test "on Kaysanrooms, the pinned client passes and gives the game's version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.initKaysan(allocator, &.{1}, .kaysanrooms);
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    const checks = try kaysanChecks(world);
    const version = try checkClient(world.ctxFor(&recorder, .{}), checks.where.game, checks.current.active.?.selection, checks.current);
    try std.testing.expectEqualStrings("CNBetaWin3.5.2", version);
    try std.testing.expectEqual(@as(usize, 0), recorder.log.written().len);
}

test "on Kaysanrooms, a player's own thaumiel.dll logger is left alone and not asked about" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.initKaysan(allocator, &.{1}, .kaysanrooms);
    defer world.deinit();
    const sha = try world.dropLogger("a");
    var checks = try kaysanChecks(world);
    checks.current.combat_logger = true;
    var recorder: Recorder = .init(allocator, &.{});
    var root = try std.Io.Dir.cwd().openDir(std.testing.io, world.root, .{});
    defer root.close(std.testing.io);
    try std.testing.expect(!try checkPatch(world.ctxFor(&recorder, .{}), root, &checks.current, checks.where));
    try std.testing.expect(checks.current.combat_logger);
    const after = try net_mod.sha256File(std.testing.io, try std.fs.path.join(allocator, &.{ world.game, "thaumiel.dll" }));
    try std.testing.expectEqualStrings(sha, &after);
    try std.testing.expect(!recorder.saw("Upstream"));
    try std.testing.expect(!recorder.saw("combat logger is on"));
    try std.testing.expectEqual(@as(usize, 0), recorder.log.written().len);
}

test "--logger and --no-logger on Kaysanrooms change nothing and say so" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.initKaysan(allocator, &.{1}, .kaysanrooms);
    defer world.deinit();
    const sha = try world.dropLogger("a");
    for ([_]bool{ true, false }) |on| {
        var checks = try kaysanChecks(world);
        var recorder: Recorder = .init(allocator, &.{});
        var root = try std.Io.Dir.cwd().openDir(std.testing.io, world.root, .{});
        defer root.close(std.testing.io);
        try std.testing.expect(!try checkPatch(world.ctxFor(&recorder, .{ .logger = on }), root, &checks.current, checks.where));
        try std.testing.expect(recorder.saw("info: On Kaysanrooms, the combat logger is part of the patch, so `--logger` and `--no-logger` change nothing."));
        const after = try net_mod.sha256File(std.testing.io, try std.fs.path.join(allocator, &.{ world.game, "thaumiel.dll" }));
        try std.testing.expectEqualStrings(sha, &after);
    }
}

test "on Kaysanrooms, a changed patch file is reinstalled before starting" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.initKaysan(allocator, &.{1}, .kaysanrooms);
    defer world.deinit();
    try world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "game/kaysan_ui_352.dll", .data = "tampered" });
    var checks = try kaysanChecks(world);
    var recorder: Recorder = .init(allocator, &.{});
    var root = try std.Io.Dir.cwd().openDir(std.testing.io, world.root, .{});
    defer root.close(std.testing.io);
    try std.testing.expect(!try checkPatch(world.ctxFor(&recorder, .{}), root, &checks.current, checks.where));
    try std.testing.expect(recorder.saw("info: kaysan_ui_352.dll in the game folder is not the installed version, so the patch is being reinstalled..."));
    const back = try world.tmp.dir.readFileAlloc(std.testing.io, "game/kaysan_ui_352.dll", allocator, .limited(1024));
    try std.testing.expectEqualStrings("kaysan_ui_352.dll", back);
}

/// Records an update in steps from `from` to `to` on the way to `target` in state.zon.
fn recordSteps(world: *World, target: []const u8, from: []const u8, to: []const u8) !void {
    const io = std.testing.io;
    var root = try world.tmp.dir.openDir(io, "ZZZPSTools", .{});
    defer root.close(io);
    var current = try state_mod.load(world.allocator, io, root);
    var selection = current.active.?.selection;
    selection.client_version = target;
    current.stepped = .{ .selection = selection, .from = from, .to = to };
    try state_mod.save(io, root, current);
}

test "run refuses a game stopped between the steps of an update" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try testing.writeGame(allocator, std.testing.io, world.game, "CNBetaWin3.3.5");
    try recordSteps(world, "CNBetaWin3.3.6", "CNBetaWin3.3.4", "CNBetaWin3.3.5");
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, world.run(&recorder, .{}));
    try std.testing.expect(recorder.saw("failure: An update to CNBetaWin3.3.6 stopped at CNBetaWin3.3.5. Run `ZZZPSTools update` to carry on."));
    try std.testing.expect(!recorder.asked("Start anyway?"));
    try std.testing.expect(world.system.helper_started_at == null);
}

test "a game the launcher took elsewhere isn't that update: run still asks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try testing.writeGame(allocator, std.testing.io, world.game, "CNBetaWin3.3.9");
    try recordSteps(world, "CNBetaWin3.3.6", "CNBetaWin3.3.4", "CNBetaWin3.3.5");
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = false }});
    try std.testing.expectError(error.Aborted, world.run(&recorder, .{}));
    try std.testing.expect(recorder.asked("Start anyway? [no]"));
}

test "run stops before the servers start while Smart App Control is on" {
    // It blocks the built servers and remielle.exe (seen on a clean Windows 11 when it was
    // turned on after an install).
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    world.system.smart_app_control = .on;
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, world.run(&recorder, .{ .console = false, .logs = false }));
    try std.testing.expect(recorder.saw("failure: Smart App Control is on"));
    try std.testing.expect(world.system.helper_started_at == null);
    try std.testing.expect(world.system.launched_at == null);
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "run starts the servers while Smart App Control is in evaluation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    world.system.smart_app_control = .evaluation;
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(world.system.helper_started_at != null);
}

test "a game of another version is started when asked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try testing.writeGame(allocator, std.testing.io, world.game, "CNBetaWin3.3.3");
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.saw("warning: The game is CNBetaWin3.3.3, but the installed server is for CNBetaWin3.3.4."));
    try std.testing.expect(recorder.saw("success: The servers are ready."));
    try std.testing.expect(world.system.helper_started_at != null);
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "a game whose version can't be read is still refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    // Nothing in the game folder says which client it is.
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/ZenlessZoneZeroBeta_Data/resources.assets", .data = "damaged" });
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, world.run(&recorder, .{}));
    try std.testing.expect(recorder.saw("Can't tell which version the game in"));
    try std.testing.expect(!recorder.asked("Start anyway?"));
    try std.testing.expect(world.system.helper_started_at == null);
}

test "a game whose .ziff update was stopped part-way isn't started" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const update = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &world.tmp.sub_path, "update.ziff" });
    try testing.writeUpdate(allocator, io, update, "CNBetaWin3.3.4", "CNBetaWin3.3.5");
    try zift.testing.stopUpdatePartWay(allocator, io, update, world.game);
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, world.run(&recorder, .{}));
    try std.testing.expect(recorder.saw("The game's last update with a .ziff was stopped part-way"));
    try std.testing.expect(recorder.saw("run `ZZZPSTools update <file.ziff>` with the same .ziff file"));
    try std.testing.expect(world.system.helper_started_at == null);
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "a game whose package swap was cut short isn't started" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try testing.addFileList(allocator, io, world.game);
    const package = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &world.tmp.sub_path, "update.tar.zst" });
    try testing.writePackage(allocator, io, package, "CNBetaWin3.3.4", "CNBetaWin3.3.5");
    try zift.testing.stopPackageSwapPartWay(allocator, io, package, world.game);
    try std.testing.expectEqual(@as(?zift.UnfinishedKind, .package), try zift.unfinishedUpdateKind(io, world.game));
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, world.run(&recorder, .{}));
    try std.testing.expect(recorder.saw("failure: The game's last update with an hdiff package was cut short while swapping files, so some game files are new and some aren't."));
    try std.testing.expect(recorder.saw("info: To finish it, run `ZZZPSTools update <package>...` with the same package files, or `ZZZPSTools setup` again if setup was updating the game."));
    try std.testing.expect(!recorder.saw(".ziff"));
    try std.testing.expect(world.system.helper_started_at == null);
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "battles from servers started by hand get a session named after their time" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try world.writeDesc();
    // 14:40:00 UTC, so 10:40:00 at the fake's offset. Its loadout was written a moment later.
    try world.writeLog("endbattle_1.pb", try battlereport.sampleReport(allocator), 1_792_680_000);
    try world.writeLog("endbattle_1_loadout.json", "{}", 1_792_680_003);
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.saw("info: The last session's 1 battle log, left in data\\logs, was filed into data\\logs\\2026-10-22_10-40-00.\n"));
    const battle = "ZZZPSTools/data/logs/2026-10-22_10-40-00/B01 2887 PHX-VEL-REM";
    try std.testing.expect(world.exists(battle ++ "/endbattle_1.pb"));
    try std.testing.expect(world.exists(battle ++ "/endbattle_1_loadout.json"));
    try std.testing.expect(!world.exists("ZZZPSTools/data/logs/endbattle_1.pb"));
    try std.testing.expect(!world.exists("ZZZPSTools/data/logs/endbattle_1_loadout.json"));
    // Before the servers started.
    const log = recorder.log.written();
    try std.testing.expect(std.mem.indexOf(u8, log, "The last session's").? < std.mem.indexOf(u8, log, "The servers are ready.").?);
}

test "Kaysanrooms files its battles in data\\battlestats" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_]sourcetable.Source{ .kaysanrooms, .kaysanrooms_no_voices }) |source| {
        const world = try World.initKaysan(allocator, &.{1}, source);
        defer world.deinit();
        world.ctl.prepared = .{ .ok = true, .output = try world.prepared() };
        try world.writeKaysanDesc(source);
        // A battle left loose by an earlier session, then one ending during this run.
        try world.writeIn("battlestats", "endbattle_1.pb", try battlereport.sampleReport(allocator), 1_792_680_000);
        try world.writeIn("battlestats", "endbattle_1_loadout.json", "{}", 1_792_680_003);
        world.system.on_launch = .{ .context = world, .call = World.kaysanBattle };
        var recorder: Recorder = .init(allocator, &.{});
        try world.run(&recorder, no_questions);
        const older = "ZZZPSTools/data/battlestats/2026-10-22_10-40-00/B01 2887 PHX-VEL-REM";
        try std.testing.expect(world.exists(older ++ "/endbattle_1.pb"));
        try std.testing.expect(world.exists(older ++ "/endbattle_1_loadout.json"));
        try std.testing.expect(!world.exists("ZZZPSTools/data/battlestats/endbattle_1.pb"));
        try std.testing.expect(!world.exists("ZZZPSTools/data/battlestats/endbattle_1_loadout.json"));
        // This session's battle went into its own session folder.
        const sessions = try world.folders("ZZZPSTools/data/battlestats");
        try std.testing.expectEqual(@as(usize, 2), sessions.len);
        for (sessions) |name| {
            if (std.mem.eql(u8, name, "2026-10-22_10-40-00")) continue;
            try std.testing.expect(world.exists(try std.fs.path.join(allocator, &.{ "ZZZPSTools/data/battlestats", name, "B01 2887 PHX-VEL-REM", "endbattle_1.pb" })));
        }
        // data\logs is neither made nor used.
        try std.testing.expect(!world.exists("ZZZPSTools/data/logs"));
        try std.testing.expect((try world.state()).battle_session == null);
    }
}

test "a session remembered from another server's folder isn't used for Kaysanrooms' leftovers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.initKaysan(allocator, &.{1}, .kaysanrooms);
    defer world.deinit();
    world.ctl.prepared = .{ .ok = true, .output = try world.prepared() };
    try world.writeKaysanDesc(.kaysanrooms);
    // A crashed Battle-stats session: its folder exists only under data\logs.
    try world.tmp.dir.createDirPath(std.testing.io, "ZZZPSTools/data/logs/2026-01-01_00-00-00");
    try world.recordSession("2026-01-01_00-00-00");
    try world.writeIn("battlestats", "endbattle_1.pb", try battlereport.sampleReport(allocator), 1_792_680_000);
    try world.writeIn("battlestats", "endbattle_1_loadout.json", "{}", 1_792_680_003);
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try std.testing.expect(!world.exists("ZZZPSTools/data/battlestats/2026-01-01_00-00-00"));
    try std.testing.expect(world.exists("ZZZPSTools/data/battlestats/2026-10-22_10-40-00/B01 2887 PHX-VEL-REM/endbattle_1.pb"));
}

test "Kaysanrooms reports its bundled logger as active" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.initKaysan(allocator, &.{1}, .kaysanrooms);
    defer world.deinit();
    world.ctl.prepared = .{ .ok = true, .output = try world.prepared() };
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try std.testing.expect(recorder.staged("stopped\n"));
    for (recorder.states.items[1..]) |reported| try std.testing.expect(reported.logger);
}

test "Kaysanrooms never touches data\\logs\\battlestats" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const folder = "ZZZPSTools/data/logs/battlestats/1797587324955022900_1";
    for ([_]bool{ true, false }) |kaysan| {
        const world = if (kaysan) try World.initKaysan(allocator, &.{1}, .kaysanrooms) else try World.init(allocator, &.{1});
        defer world.deinit();
        if (kaysan) world.ctl.prepared = .{ .ok = true, .output = try world.prepared() };
        try world.writeIn("logs/battlestats/1797587324955022900_1", "body.pb", "raw bytes", 1_790_000_000);
        try world.writeIn("logs/battlestats/1797587324955022900_1", "event.json", "{\"raw capture\":true}", 1_790_000_001);
        const before = try world.tmp.dir.statFile(io, folder ++ "/body.pb", .{});
        var recorder: Recorder = .init(allocator, &.{});
        try world.run(&recorder, if (kaysan) no_questions else .{ .console = false, .logs = false });
        try std.testing.expectEqualStrings("raw bytes", try world.read(folder ++ "/body.pb"));
        try std.testing.expectEqualStrings("{\"raw capture\":true}", try world.read(folder ++ "/event.json"));
        const after = try world.tmp.dir.statFile(io, folder ++ "/body.pb", .{});
        try std.testing.expect(before.mtime.nanoseconds == after.mtime.nanoseconds);
        const event = try world.tmp.dir.statFile(io, folder ++ "/event.json", .{});
        try std.testing.expectEqual(@as(i96, 1_790_000_001) * std.time.ns_per_s, event.mtime.nanoseconds);
        // No battle was filed from them, on either server: Kaysanrooms' own folder has no
        // session, and Battle-stats' data\logs holds only the diagnostics folder.
        if (kaysan) {
            try std.testing.expectEqual(@as(usize, 0), (try world.folders("ZZZPSTools/data/battlestats")).len);
        } else {
            const names = try world.folders("ZZZPSTools/data/logs");
            try std.testing.expectEqual(@as(usize, 1), names.len);
            try std.testing.expectEqualStrings("battlestats", names[0]);
        }
    }
}

test "Kaysanrooms filing waits for its logger" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.initKaysan(allocator, &.{1}, .kaysanrooms);
    defer world.deinit();
    world.ctl.prepared = .{ .ok = true, .output = try world.prepared() };
    try world.writeKaysanDesc(.kaysanrooms);
    const report = try battlereport.sampleReport(allocator);
    // Left loose before the run, as the server saved them at 1_792_680_000 s.
    try world.writeIn("battlestats", "endbattle_1.pb", report, 1_792_680_000);
    try world.writeIn("battlestats", "endbattle_1_loadout.json", "{}", 1_792_680_001);
    // The logger is still working on battle 1: its raw folder says it covers the report's time.
    try world.tmp.dir.createDirPath(io, "game/Combat Logs/.diagnostics/2026-12-18_10-00-00/battle 1");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/Combat Logs/.diagnostics/2026-12-18_10-00-00/battle 1/battle.txt", .data = "awake_unix_ms=1792679990000\ndestroy_unix_ms=1792680000000\n" });

    var waiting: Recorder = .init(allocator, &.{});
    try world.run(&waiting, no_questions);
    // Filed, but the loose files stay until the logger has its copy.
    const sessions = try world.folders("ZZZPSTools/data/battlestats");
    var filed: usize = 0;
    for (sessions) |name| {
        if (world.exists(try std.fs.path.join(allocator, &.{ "ZZZPSTools/data/battlestats", name, "B01 2887 PHX-VEL-REM", "endbattle_1.pb" }))) filed += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), filed);
    try std.testing.expect(world.exists("ZZZPSTools/data/battlestats/endbattle_1.pb"));
    try std.testing.expect(world.exists("ZZZPSTools/data/battlestats/endbattle_1_loadout.json"));

    // The logger has its copy now: the next run lets the loose files go, and brings its files.
    try world.tmp.dir.createDirPath(io, "game/Combat Logs/2026-12-18/Battle 1");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/Combat Logs/2026-12-18/Battle 1/endbattle_1.pb", .data = report });
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/Combat Logs/2026-12-18/Battle 1/combat-log.json", .data = "{}" });
    world.system = .{ .path_programs = &.{"C:\\Python312\\python.exe"} };
    var done: Recorder = .init(allocator, &.{});
    try world.run(&done, no_questions);
    try std.testing.expect(!world.exists("ZZZPSTools/data/battlestats/endbattle_1.pb"));
    try std.testing.expect(!world.exists("ZZZPSTools/data/battlestats/endbattle_1_loadout.json"));
    var with_log: usize = 0;
    for (try world.folders("ZZZPSTools/data/battlestats")) |name| {
        if (world.exists(try std.fs.path.join(allocator, &.{ "ZZZPSTools/data/battlestats", name, "B01 2887 PHX-VEL-REM", "combat-log.json" }))) with_log += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), with_log);
}

test "Kaysanrooms' filing words name data\\battlestats, and Battle-stats' stay data\\logs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.initKaysan(allocator, &.{1}, .kaysanrooms);
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    var ctx = world.ctxFor(&recorder, .{});
    ctx.battle_entry = testing.kaysanEntry(.kaysanrooms);
    try std.testing.expectEqual(error.Reported, stopUnchecked(ctx, error.AccessDenied));
    try std.testing.expect(recorder.saw("failure: The battle logs in data\\battlestats couldn't be checked, so the servers weren't started: the new session could overwrite them.\n"));
    sayUnfiled(ctx.events, ctx.battleName(), 3, .changed);
    try std.testing.expect(recorder.saw("warning: Battle 3's logs couldn't be put into their folder, so they're still in data\\battlestats. ZZZPSTools tries again at the next run.\n"));
    try std.testing.expect(!recorder.saw("data\\logs"));

    ctx.battle_entry = null;
    var plain: Recorder = .init(allocator, &.{});
    ctx.events = plain.events();
    try std.testing.expectEqual(error.Reported, stopUnchecked(ctx, error.AccessDenied));
    try std.testing.expect(plain.saw("failure: The battle logs in data\\logs couldn't be checked, so the servers weren't started: the new session could overwrite them.\n"));
}

test "Kaysanrooms restart keeps the earlier B01" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.initKaysan(allocator, &.{1}, .kaysanrooms);
    defer world.deinit();
    world.ctl.prepared = .{ .ok = true, .output = try world.prepared() };
    try world.writeKaysanDesc(.kaysanrooms);
    for (0..2) |_| {
        world.system = .{ .path_programs = &.{"C:\\Python312\\python.exe"}, .on_launch = .{ .context = world, .call = World.kaysanBattle } };
        var recorder: Recorder = .init(allocator, &.{});
        try world.run(&recorder, no_questions);
    }
    // The server numbers from 1 again each time it starts; each run's B01 is in its own session.
    const sessions = try world.folders("ZZZPSTools/data/battlestats");
    try std.testing.expectEqual(@as(usize, 2), sessions.len);
    for (sessions) |name| {
        try std.testing.expect(world.exists(try std.fs.path.join(allocator, &.{ "ZZZPSTools/data/battlestats", name, "B01 2887 PHX-VEL-REM", "endbattle_1.pb" })));
    }
}

test "Kaysanrooms with no client field list still files battles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.initKaysan(allocator, &.{1}, .kaysanrooms);
    defer world.deinit();
    world.ctl.prepared = .{ .ok = true, .output = try world.prepared() };
    // No pb.client352.desc.zig in the server source.
    try world.writeIn("battlestats", "endbattle_1.pb", try battlereport.sampleReport(allocator), 1_792_680_000);
    try world.writeIn("battlestats", "endbattle_1_loadout.json", "{}", 1_792_680_003);
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    const battle = "ZZZPSTools/data/battlestats/2026-10-22_10-40-00/B01 ----";
    try std.testing.expect(world.exists(battle ++ "/endbattle_1.pb"));
    try std.testing.expect(world.exists(battle ++ "/endbattle_1_loadout.json"));
    try std.testing.expect(!world.exists("ZZZPSTools/data/battlestats/endbattle_1.pb"));
}

test "a crashed session's leftovers go into its own folder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try world.writeDesc();
    const report = try battlereport.sampleReport(allocator);
    // Battle 1 was filed, then ZZZPSTools was closed before battle 2 could be.
    try world.recordSession("2026-10-21_09-00-00");
    try world.tmp.dir.createDirPath(io, "ZZZPSTools/data/logs/2026-10-21_09-00-00/B01 2887 PHX-VEL-REM");
    try world.writeLog("2026-10-21_09-00-00/B01 2887 PHX-VEL-REM/endbattle_1.pb", report, 1_792_580_000);
    try world.writeLog("2026-10-21_09-00-00/B01 2887 PHX-VEL-REM/endbattle_1_loadout.json", "{}", 1_792_580_000);
    try world.writeLog("endbattle_2.pb", report, 1_792_580_300);
    try world.writeLog("endbattle_2_loadout.json", "{}", 1_792_580_300);
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.saw("info: The last session's 1 battle log, left in data\\logs, was filed into data\\logs\\2026-10-21_09-00-00.\n"));
    const battle = "ZZZPSTools/data/logs/2026-10-21_09-00-00/B02 2887 PHX-VEL-REM";
    try std.testing.expect(world.exists(battle ++ "/endbattle_2.pb"));
    try std.testing.expect(world.exists(battle ++ "/endbattle_2_loadout.json"));
    try std.testing.expect(!world.exists("ZZZPSTools/data/logs/endbattle_2.pb"));
    try std.testing.expect(!world.exists("ZZZPSTools/data/logs/endbattle_2_loadout.json"));
    try std.testing.expectEqual(@as(usize, 2), (try world.folders("ZZZPSTools/data/logs/2026-10-21_09-00-00")).len);
    // Replaced when the servers started, then cleared: this session had no battles.
    try std.testing.expect((try world.state()).battle_session == null);
}

test "a leftover whose original can't be deleted yet is filed all the same, and run carries on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try world.writeDesc();
    try world.writeLog("endbattle_1.pb", try battlereport.sampleReport(allocator), 1_792_680_000);
    try world.writeLog("endbattle_1_loadout.json", "{}", 1_792_680_000);
    const battle = "ZZZPSTools/data/logs/2026-10-22_10-40-00/B01 2887 PHX-VEL-REM";
    {
        // Another program has the report open: it lets others read it, but not delete it.
        const held = try testing.holdUndeletable(allocator, try std.fs.path.join(allocator, &.{ world.root, "data", "logs", "endbattle_1.pb" }));
        defer testing.release(held);
        var recorder: Recorder = .init(allocator, &.{});
        try world.run(&recorder, .{ .console = false, .logs = false });
        // Its copies are in place, so it counts as filed, and the servers start.
        try std.testing.expect(recorder.saw("info: The last session's 1 battle log, left in data\\logs, was filed into data\\logs\\2026-10-22_10-40-00.\n"));
        try std.testing.expect(!recorder.saw("warning: "));
        try std.testing.expect(!recorder.saw("failure: "));
        try std.testing.expect(recorder.saw("The servers are ready."));
        try std.testing.expect(world.exists(battle ++ "/endbattle_1.pb"));
        try std.testing.expect(world.exists(battle ++ "/endbattle_1_loadout.json"));
        try std.testing.expect(world.exists("ZZZPSTools/data/logs/endbattle_1.pb"));
        try std.testing.expect(!world.exists("ZZZPSTools/data/logs/endbattle_1_loadout.json"));
    }
    // Let go of, the next run deletes it: its copy is in place.
    world.system = .{};
    var next: Recorder = .init(allocator, &.{});
    try world.run(&next, .{ .console = false, .logs = false });
    try std.testing.expect(!world.exists("ZZZPSTools/data/logs/endbattle_1.pb"));
    try std.testing.expect(!next.saw("warning: "));
    try std.testing.expect(!next.saw("last session's"));
    try std.testing.expectEqual(@as(usize, 1), (try world.folders("ZZZPSTools/data/logs/2026-10-22_10-40-00")).len);
}

test "an unfiled battle that can't be filed stops run before the servers start" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const report = try battlereport.sampleReport(allocator);
    try world.writeLog("endbattle_1.pb", report, 1_792_580_300);
    {
        // Another program holds it open, so it can't be copied, and no copy is filed anywhere.
        var held = try world.holdLog("endbattle_1.pb");
        defer held.close(io);
        var busy: Recorder = .init(allocator, &.{});
        try std.testing.expectError(error.Reported, world.run(&busy, .{ .console = false, .logs = false }));
        try std.testing.expect(busy.saw("failure: Battle 1 of the last session (endbattle_1.pb) couldn't be put into its folder in data\\logs, so the servers weren't started: the new session would overwrite it.\nfailure: Another program has the file open."));
        try std.testing.expect(busy.saw("info: Close anything that has it open, then run `ZZZPSTools run` again.\n"));
        try std.testing.expect(world.system.helper_started_at == null);
    }
    try std.testing.expect(world.exists("ZZZPSTools/data/logs/endbattle_1.pb"));
    // The session folder made for it was taken away again.
    try std.testing.expectEqual(@as(usize, 0), (try world.folders("ZZZPSTools/data/logs")).len);

    // A file has taken the name of the session its battles go into.
    try world.recordSession("2026-10-21_09-00-00");
    try world.writeLog("2026-10-21_09-00-00", "in the way", 1_792_580_000);
    world.system = .{};
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, world.run(&recorder, .{ .console = false, .logs = false }));
    try std.testing.expect(recorder.saw("failure: Battle 1 of the last session (endbattle_1.pb) couldn't be put into its folder in data\\logs, so the servers weren't started: the new session would overwrite it.\nfailure: A file is where a folder should be"));
    try std.testing.expect(recorder.saw("info: Close anything that has it open, then run `ZZZPSTools run` again.\n"));
    try std.testing.expect(world.system.helper_started_at == null);
    try std.testing.expect(world.exists("ZZZPSTools/data/logs/endbattle_1.pb"));
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));

    // A battle already filed never stops run, even when its loose loadout was rewritten and
    // isn't the one in its folder: that's said once, and the loose files stay.
    try world.tmp.dir.deleteFile(io, "ZZZPSTools/data/logs/2026-10-21_09-00-00");
    try world.tmp.dir.createDirPath(io, "ZZZPSTools/data/logs/2026-10-21_09-00-00/B01 ----");
    try world.writeLog("2026-10-21_09-00-00/B01 ----/endbattle_1.pb", report, 1_792_580_300);
    try world.writeLog("2026-10-21_09-00-00/B01 ----/endbattle_1_loadout.json", "{}", 1_792_580_300);
    try world.writeLog("endbattle_1_loadout.json", "{\"rewritten\":1}", 1_792_580_400);
    world.system = .{};
    var next: Recorder = .init(allocator, &.{});
    try world.run(&next, .{ .console = false, .logs = false });
    // The other file's folder is named, and what to do about it is said.
    try std.testing.expect(next.saw("warning: Battle 1's logs couldn't be put into their folder, so they're still in data\\logs. ZZZPSTools tries again at the next run.\n" ++
        "info: A different endbattle_1_loadout.json is already in its battle folder, data\\logs\\2026-10-21_09-00-00\\B01 ----, and ZZZPSTools never replaces a file there.\n" ++
        "info: Compare the two files, then move the one directly in data\\logs somewhere else, or delete whichever is wrong.\n"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, next.log.written(), "warning: "));
    try std.testing.expect(!next.saw("failure: "));
    try std.testing.expect(next.saw("The servers have stopped."));
    try std.testing.expect(world.exists("ZZZPSTools/data/logs/endbattle_1.pb"));
    try std.testing.expect(world.exists("ZZZPSTools/data/logs/endbattle_1_loadout.json"));
}

test "a lone loadout is filed, not lost" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try world.writeDesc();
    try world.writeLog("endbattle_3_loadout.json", "{}", 1_792_680_000);
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(world.exists("ZZZPSTools/data/logs/2026-10-22_10-40-00/B03 ----/endbattle_3_loadout.json"));
    try std.testing.expect(!world.exists("ZZZPSTools/data/logs/endbattle_3_loadout.json"));
    try std.testing.expect(recorder.saw("info: The last session's 1 battle log, left in data\\logs, was filed into data\\logs\\2026-10-22_10-40-00.\n"));
    try std.testing.expect(recorder.saw("The servers are ready."));
    try std.testing.expect(recorder.saw("The servers have stopped."));
}

test "the first run ever, with no data\\logs, says nothing about battle logs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(!recorder.saw("earlier battle logs"));
    try std.testing.expect(!recorder.saw("last session's"));
    try std.testing.expect(!recorder.saw("warning: "));
    try std.testing.expect(!recorder.saw("failure: "));
    try std.testing.expect(recorder.saw("The servers have stopped."));
    // Nothing was made for it either.
    try std.testing.expect(!world.exists("ZZZPSTools/data/logs"));

    // One that's there but can't be looked in might hold the last session's battles, so run
    // stops before the servers start.
    try world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ZZZPSTools/data/logs", .data = "in the way" });
    world.system = .{};
    var next: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, world.run(&next, .{ .console = false, .logs = false }));
    try std.testing.expect(next.saw("failure: The battle logs in data\\logs couldn't be checked, so the servers weren't started: the new session could overwrite them.\nfailure: A file is where a folder should be"));
    try std.testing.expect(next.saw("info: Close anything that has it open, then run `ZZZPSTools run` again.\n"));
    try std.testing.expect(world.system.helper_started_at == null);
}

test "older folders wait while the report description can't be read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    // A session folder as earlier versions of ZZZPSTools made it: its battle logs directly in it.
    const older = "ZZZPSTools/data/logs/2026-10-17_21-52-33";
    try world.tmp.dir.createDirPath(io, older);
    try world.writeLog("2026-10-17_21-52-33/endbattle_1.pb", try battlereport.sampleReport(allocator), 1_792_000_000);
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(world.exists(older ++ "/endbattle_1.pb"));
    try std.testing.expectEqual(@as(usize, 0), (try world.folders(older)).len);
    try std.testing.expect(!recorder.saw("earlier battle logs"));
    try std.testing.expect(!recorder.saw("warning: "));

    // The first run that can read it files them, and says so.
    try world.writeDesc();
    world.system = .{};
    var next: Recorder = .init(allocator, &.{});
    try world.run(&next, .{ .console = false, .logs = false });
    try std.testing.expect(next.saw("info: Your earlier battle logs (1 in 1 session) were put into battle folders, one per battle.\n"));
    try std.testing.expect(world.exists(older ++ "/B01 2887 PHX-VEL-REM/endbattle_1.pb"));
    try std.testing.expect(!world.exists(older ++ "/endbattle_1.pb"));
}

test "an unchecked game version is mentioned once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    // Kept from an earlier download, next to ZZZPSTools.exe: checked on an older version only.
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/names.json", .data =
        \\{ "format": 1,
        \\  "battle_report": { "score_field": 27, "result_field": 1, "checked_versions": ["CNBetaWin3.3.3"] } }
    });
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.saw("info: Battle scores haven't been checked for CNBetaWin3.3.4 yet. If a battle folder's score doesn't match the game's results screen, report it.\n"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, recorder.log.written(), "Battle scores haven't been checked for CNBetaWin3.3.4 yet."));

    // The built-in names.json was checked on it.
    try world.tmp.dir.deleteFile(io, "ZZZPSTools/names.json");
    world.system = .{};
    var next: Recorder = .init(allocator, &.{});
    try world.run(&next, .{ .console = false, .logs = false });
    try std.testing.expect(!next.saw("Battle scores haven't been checked"));
}

/// Test helper: a gate that keeps every loose original, as the planned add-on may.
fn never(_: ?*anyopaque, _: battlelogs.Pair) bool {
    return false;
}

test "originals kept by the gate aren't taken for the next session's battles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try world.writeDesc();
    const report = try battlereport.sampleReport(allocator);
    // Battle 1 of the last session is filed, but the gate kept its originals loose.
    const earlier = "2026-10-21_09-00-00";
    try world.tmp.dir.createDirPath(io, "ZZZPSTools/data/logs/" ++ earlier ++ "/B01 2887 PHX-VEL-REM");
    for ([_][]const u8{ earlier ++ "/B01 2887 PHX-VEL-REM/", "" }) |folder| {
        try world.writeLog(try std.mem.concat(allocator, u8, &.{ folder, "endbattle_1.pb" }), report, 1_792_580_000);
        try world.writeLog(try std.mem.concat(allocator, u8, &.{ folder, "endbattle_1_loadout.json" }), "{}", 1_792_580_000);
    }
    world.system.on_launch = .{ .context = world, .call = World.secondBattle };
    var recorder: Recorder = .init(allocator, &.{});
    var ctx = world.ctxFor(&recorder, .{ .console = false, .logs = false });
    ctx.gate = .{ .allowsFn = never };
    try run(ctx);
    try std.testing.expect(world.exists("ZZZPSTools/data/logs/endbattle_1.pb"));
    try std.testing.expect(world.exists("ZZZPSTools/data/logs/endbattle_1_loadout.json"));
    try std.testing.expect(!recorder.saw("The last session's"));
    try std.testing.expect(!recorder.saw("Battle 1 finished"));
    try std.testing.expect(!recorder.saw("warning: "));
    // The new session holds this session's battle 2, and not the last session's battle 1.
    const sessions = try world.folders("ZZZPSTools/data/logs");
    try std.testing.expectEqual(@as(usize, 2), sessions.len);
    const new = if (std.mem.eql(u8, sessions[0], earlier)) sessions[1] else sessions[0];
    const battles = try world.folders(try std.fs.path.join(allocator, &.{ "ZZZPSTools/data/logs", new }));
    try std.testing.expectEqual(@as(usize, 1), battles.len);
    try std.testing.expectEqualStrings("B02 2887 PHX-VEL-REM", battles[0]);
    try std.testing.expectEqual(@as(usize, 1), (try world.folders("ZZZPSTools/data/logs/" ++ earlier)).len);
}

test "each battle's contribution is shown as it ends, with names from the built-in names.json" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    // The installed server's source says where the report's numbers are.
    try world.writeDesc();
    world.system.on_launch = .{ .context = world, .call = World.battle };
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.saw("info: Couldn't download the newest item names, so the ones ZZZPSTools already has are used."));
    try std.testing.expect(recorder.saw(
        \\info: Battle 1 finished — contribution
        \\                   Damage    Daze   Anomaly
        \\  Remielle          31.0%   33.8%         —
    ));
    try std.testing.expect(recorder.saw("This session's 1 battle log is in data\\logs\\2026-10-22_14-45-1"));
    // Shown once, while playing: before the game closed.
    const log = recorder.log.written();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, "Battle 1 finished"));
    try std.testing.expect(std.mem.indexOf(u8, log, "Battle 1 finished").? < std.mem.indexOf(u8, log, "The game has closed.").?);

    // Filed into the session's folder, named after when the servers started (local time), in a
    // battle folder named after its score and team. Nothing is left loose.
    const sessions = try world.folders("ZZZPSTools/data/logs");
    try std.testing.expectEqual(@as(usize, 1), sessions.len);
    try std.testing.expect(std.mem.startsWith(u8, sessions[0], "2026-10-22_14-45-1"));
    const battle = try std.fs.path.join(allocator, &.{ "ZZZPSTools/data/logs", sessions[0], "B01 2887 PHX-VEL-REM" });
    const report = try world.tmp.dir.readFileAlloc(io, try std.fs.path.join(allocator, &.{ battle, "endbattle_1.pb" }), allocator, .unlimited);
    try std.testing.expectEqualStrings(try battlereport.sampleReport(allocator), report);
    try std.testing.expect(world.exists(try std.fs.path.join(allocator, &.{ battle, "endbattle_1_loadout.json" })));
    try std.testing.expect(!world.exists("ZZZPSTools/data/logs/endbattle_1.pb"));
    try std.testing.expect(!world.exists("ZZZPSTools/data/logs/endbattle_1_loadout.json"));
}

test "a battle report the server source can't explain gets one line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    // No pb.main.desc.zig in the (pretend) server source.
    world.system.on_launch = .{ .context = world, .call = World.battle };
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.saw("info: Battle 1 finished (couldn't read its contribution stats)\n"));
    try std.testing.expect(recorder.saw("The servers have stopped."));
}

test "c opens the ctl menus while playing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try @import("items.zig").writeSampleSource(std.testing.io, world.tmp.dir, "ZZZPSTools/sources/battlestats-0.1.x-99b9293b9595");
    world.system.keys = &.{.{ .at = 10_000, .key = 'c' }};
    var recorder: Recorder = .init(allocator, &.{
        .{ .choose = 4 }, .{ .choose = 1 }, .{ .text = "1" }, // Deadly Assault Trials 2, first zone
        .{ .choose = 6 }, // Done
    });
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.finished());
    // The keys are listed when the game starts, and again when the menus close.
    const log = recorder.log.written();
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, log, "c  Change characters, W-Engines, discs, or Shiyu Defense / Deadly Assault."));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, log, "b  Turn battle summaries on or off (they're on now)."));
    try std.testing.expect(std.mem.lastIndexOf(u8, log, "q  Stop the servers.").? > std.mem.indexOf(u8, log, "ctl: mod-hadal-entrance").?);
    try std.testing.expect(!recorder.saw("Back to playing."));
    // The change, then the kick that saves everyone before stopping.
    try std.testing.expectEqualStrings("mod-hadal-entrance boss_challenge_trial_2 6904911", world.ctl.commands.items[0]);
    try std.testing.expectEqualStrings("kick-player 666", world.ctl.commands.items[1]);
}

test "a problem in the ctl menus doesn't end the session" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    world.system.keys = &.{.{ .at = 10_000, .key = 'c' }};
    // An answer the menu doesn't expect stands in for anything going wrong in it.
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.saw("report it with this code: UnexpectedPrompt"));
    try std.testing.expect(recorder.saw("The game has closed."));
    try std.testing.expect(recorder.saw("The servers have stopped."));
}

test "b turns battle summaries off at once, and that's remembered for next time" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    world.system.on_launch = .{ .context = world, .call = World.battle };
    // Pressed before the first look for finished battles, right after the launch.
    world.system.keys = &.{.{ .at = 0, .key = 'b' }};
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.saw("b  Turn battle summaries on or off (they're on now)."));
    try std.testing.expect(recorder.saw("info: Battle summaries are off. Press b to turn them back on.\n"));
    try std.testing.expect(!recorder.saw("Battle 1 finished"));
    // The battle log itself is kept as always.
    try std.testing.expect(recorder.saw("This session's 1 battle log is in data\\logs\\2026-10-22_14-45-1"));
    try std.testing.expect(!(try world.state()).answers.show_summary);

    // The next run starts with them off.
    world.system = .{ .on_launch = .{ .context = world, .call = World.battle } };
    var next: Recorder = .init(allocator, &.{});
    try world.run(&next, .{ .console = false, .logs = false });
    try std.testing.expect(next.saw("b  Turn battle summaries on or off (they're off now)."));
    try std.testing.expect(!next.saw("Battle 1 finished"));
    try std.testing.expect(next.saw("This session's 1 battle log is in data\\logs\\2026-10-22_14-45-1"));
}

test "battles are filed while summaries are off, and the session is kept until all are filed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    world.system.on_launch = .{ .context = world, .call = World.battle };
    world.system.keys = &.{.{ .at = 0, .key = 'b' }};
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(!recorder.saw("Battle 1 finished"));
    // No report description in this server source: the battle folder has no score or team.
    const sessions = try world.folders("ZZZPSTools/data/logs");
    try std.testing.expectEqual(@as(usize, 1), sessions.len);
    try std.testing.expect(world.exists(try std.fs.path.join(allocator, &.{ "ZZZPSTools/data/logs", sessions[0], "B01 ----", "endbattle_1.pb" })));
    try std.testing.expect(!world.exists("ZZZPSTools/data/logs/endbattle_1.pb"));
    // Everything was filed, so no session is waiting for its battles.
    try std.testing.expect((try world.state()).battle_session == null);

    // Next time, a file has taken the session folder's name, so it can't be made.
    world.system = .{ .on_launch = .{ .context = world, .call = World.blockSession } };
    var next: Recorder = .init(allocator, &.{});
    try world.run(&next, .{ .console = false, .logs = false });
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, next.log.written(), "warning: "));
    try std.testing.expect(next.saw("warning: Battle 1's logs couldn't be put into their folder, so they're still in data\\logs. ZZZPSTools tries again at the next run.\nfailure: A file is where a folder should be"));
    // Tried again quietly at each look: only the last, after the servers stop, says so.
    try std.testing.expect(std.mem.indexOf(u8, next.log.written(), "warning: Battle 1's logs").? > std.mem.indexOf(u8, next.log.written(), "The servers have stopped.").?);
    try std.testing.expect(next.saw("info: 1 couldn't be filed and is still in data\\logs; ZZZPSTools tries again at the next run.\n"));
    try std.testing.expect(!next.saw("This session's"));
    try std.testing.expect(next.saw("The servers have stopped."));
    try std.testing.expect(world.exists("ZZZPSTools/data/logs/endbattle_1.pb"));
    try std.testing.expect(world.exists("ZZZPSTools/data/logs/endbattle_1_loadout.json"));
    // The session is kept for the next run, which files the rest into it.
    const kept = (try world.state()).battle_session.?;
    try std.testing.expect(std.mem.startsWith(u8, kept, "2026-10-22_14-45-1"));
    try std.testing.expect(!std.mem.eql(u8, kept, sessions[0]));
    const blocking = try std.fs.path.join(allocator, &.{ "ZZZPSTools/data/logs", kept });
    try std.testing.expect(world.exists(blocking));

    // A different loadout already in the battle's folder is never replaced. It's tried again
    // quietly at each look, and only the last look, after the servers stop, counts it.
    for ([_][]const u8{ blocking, "ZZZPSTools/data/logs/endbattle_1.pb", "ZZZPSTools/data/logs/endbattle_1_loadout.json" }) |name| {
        try world.tmp.dir.deleteFile(std.testing.io, name);
    }
    world.system = .{ .on_launch = .{ .context = world, .call = World.clashInSession } };
    var third: Recorder = .init(allocator, &.{});
    try world.run(&third, .{ .console = false, .logs = false });
    const log = third.log.written();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, "warning: "));
    try std.testing.expect(std.mem.indexOf(u8, log, "warning: Battle 1's logs").? > std.mem.indexOf(u8, log, "The servers have stopped.").?);
    const clash = try std.fmt.allocPrint(allocator, "info: A different endbattle_1_loadout.json is already in its battle folder, data\\logs\\{s}\\B01 ----, and ZZZPSTools never replaces a file there.\n" ++
        "info: Compare the two files, then move the one directly in data\\logs somewhere else, or delete whichever is wrong.\n", .{(try world.state()).battle_session.?});
    try std.testing.expect(third.saw(clash));
    try std.testing.expect(third.saw("info: 1 couldn't be filed and is still in data\\logs; ZZZPSTools tries again at the next run.\n"));
    try std.testing.expect(world.exists("ZZZPSTools/data/logs/endbattle_1_loadout.json"));
    try std.testing.expect((try world.state()).battle_session != null);
}

test "files there before the servers started are left alone, and filing never holds up a summary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    const ctx = world.ctxFor(&recorder, .{});
    const names = try names_mod.parse(allocator, names_mod.built_in);
    const report = try battlereport.sampleReport(allocator);
    // Left loose by an earlier session, as when the gate kept them.
    try world.writeLog("endbattle_1.pb", report, 1_700_000_000);
    try world.writeLog("endbattle_1_loadout.json", "{}", 1_700_000_000);
    var battles: Battles = .{ .fields = battlereport.readFields(battlereport.sample_desc, names.report()), .show = true, .tracker = try trackBattles(ctx), .session = "S" };
    battles.showNew(ctx, allocator, names, false);
    battles.showNew(ctx, allocator, names, true);
    try std.testing.expect(!recorder.saw("Battle 1 finished"));
    try std.testing.expect(!world.exists("ZZZPSTools/data/logs/S"));

    // The server writes battle 1 again, its report first: the loadout there is still the earlier one.
    try world.writeLog("endbattle_1.pb", report, 1_700_000_100);
    battles.showNew(ctx, allocator, names, false);
    try std.testing.expect(!recorder.saw("Battle 1 finished"));
    // With its own loadout it's finished once that has settled (the same at two looks):
    // summarized, then filed, at the same look.
    try world.writeLog("endbattle_1_loadout.json", "{}", 1_700_000_100);
    battles.showNew(ctx, allocator, names, false);
    try std.testing.expect(!recorder.saw("Battle 1 finished"));
    battles.showNew(ctx, allocator, names, false);
    try std.testing.expect(recorder.saw("info: Battle 1 finished"));
    try std.testing.expect(world.exists("ZZZPSTools/data/logs/S/B01 2887 PHX-VEL-REM/endbattle_1_loadout.json"));
    try std.testing.expect(!world.exists("ZZZPSTools/data/logs/endbattle_1.pb"));

    // The next battle's summary isn't held up by the one filed before it. Each battle below is
    // finished at the second look after it's written, once its files have settled.
    try world.writeLog("endbattle_2.pb", report, 1_700_000_200);
    try world.writeLog("endbattle_2_loadout.json", "{}", 1_700_000_200);
    for (0..2) |_| battles.showNew(ctx, allocator, names, false);
    try std.testing.expect(recorder.saw("info: Battle 2 finished"));
    try std.testing.expect(world.exists("ZZZPSTools/data/logs/S/B02 2887 PHX-VEL-REM/endbattle_2.pb"));

    // Battle 4 is filed while battle 3 is missing, so it isn't summarized (a gap stops the
    // summaries). When battle 3 turns up, battle 4, already filed, doesn't hold up battle 5's.
    try world.writeLog("endbattle_4.pb", report, 1_700_000_400);
    try world.writeLog("endbattle_4_loadout.json", "{}", 1_700_000_400);
    for (0..2) |_| battles.showNew(ctx, allocator, names, false);
    try std.testing.expect(world.exists("ZZZPSTools/data/logs/S/B04 2887 PHX-VEL-REM/endbattle_4.pb"));
    try world.writeLog("endbattle_3.pb", report, 1_700_000_300);
    try world.writeLog("endbattle_3_loadout.json", "{}", 1_700_000_300);
    for (0..2) |_| battles.showNew(ctx, allocator, names, false);
    try world.writeLog("endbattle_5.pb", report, 1_700_000_500);
    try world.writeLog("endbattle_5_loadout.json", "{}", 1_700_000_500);
    for (0..2) |_| battles.showNew(ctx, allocator, names, false);
    const log = recorder.log.written();
    for ([_][]const u8{ "Battle 1 finished", "Battle 2 finished", "Battle 3 finished", "Battle 5 finished" }) |line| {
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, line));
    }
    try std.testing.expect(!recorder.saw("Battle 4 finished"));
}

test "a battle is filed once its files have settled, and at the last look as they are" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    const ctx = world.ctxFor(&recorder, .{});
    const names = try names_mod.parse(allocator, names_mod.built_in);
    const report = try battlereport.sampleReport(allocator);
    var battles: Battles = .{ .fields = battlereport.readFields(battlereport.sample_desc, names.report()), .show = true, .tracker = try trackBattles(ctx), .session = "S" };

    // The server has written battle 1's report and made its loadout, but not written that yet.
    try world.writeLog("endbattle_1.pb", report, 1_700_000_100);
    try world.writeLog("endbattle_1_loadout.json", "", 1_700_000_100);
    for (0..3) |_| battles.showNew(ctx, allocator, names, false);
    // The report has settled, but an empty loadout never does: nothing is copied or deleted.
    try std.testing.expect(!recorder.saw("Battle 1 finished"));
    try std.testing.expect(!world.exists("ZZZPSTools/data/logs/S"));
    try std.testing.expect(world.exists("ZZZPSTools/data/logs/endbattle_1.pb"));
    try std.testing.expect(world.exists("ZZZPSTools/data/logs/endbattle_1_loadout.json"));

    // Written, the loadout is filed once it's the same at two looks: identical copies, and the
    // originals gone.
    const loadout = "{\"avatars\":[]}";
    try world.writeLog("endbattle_1_loadout.json", loadout, 1_700_000_101);
    battles.showNew(ctx, allocator, names, false);
    try std.testing.expect(!recorder.saw("Battle 1 finished"));
    try std.testing.expect(!world.exists("ZZZPSTools/data/logs/S"));
    battles.showNew(ctx, allocator, names, false);
    try std.testing.expect(recorder.saw("info: Battle 1 finished"));
    const first = "ZZZPSTools/data/logs/S/B01 2887 PHX-VEL-REM/";
    try std.testing.expectEqualStrings(report, try world.tmp.dir.readFileAlloc(io, first ++ "endbattle_1.pb", allocator, .unlimited));
    try std.testing.expectEqualStrings(loadout, try world.tmp.dir.readFileAlloc(io, first ++ "endbattle_1_loadout.json", allocator, .unlimited));
    try std.testing.expect(!world.exists("ZZZPSTools/data/logs/endbattle_1.pb"));
    try std.testing.expect(!world.exists("ZZZPSTools/data/logs/endbattle_1_loadout.json"));

    // At the last look the servers have stopped, so an empty loadout is final: filed as it is.
    try world.writeLog("endbattle_2.pb", report, 1_700_000_200);
    try world.writeLog("endbattle_2_loadout.json", "", 1_700_000_200);
    battles.showNew(ctx, allocator, names, false);
    battles.showNew(ctx, allocator, names, true);
    try std.testing.expect(recorder.saw("info: Battle 2 finished"));
    const second = "ZZZPSTools/data/logs/S/B02 2887 PHX-VEL-REM/";
    try std.testing.expectEqualStrings(report, try world.tmp.dir.readFileAlloc(io, second ++ "endbattle_2.pb", allocator, .unlimited));
    try std.testing.expectEqualStrings("", try world.tmp.dir.readFileAlloc(io, second ++ "endbattle_2_loadout.json", allocator, .unlimited));
    try std.testing.expect(!world.exists("ZZZPSTools/data/logs/endbattle_2.pb"));
    try std.testing.expect(!world.exists("ZZZPSTools/data/logs/endbattle_2_loadout.json"));
    try std.testing.expect(!recorder.saw("warning: "));
}

test "a loadout the server makes between a look and its filing is left alone until it settles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    var ctx = world.ctxFor(&recorder, .{});
    const names = try names_mod.parse(allocator, names_mod.built_in);
    const report = try battlereport.sampleReport(allocator);
    var battles: Battles = .{ .fields = battlereport.readFields(battlereport.sample_desc, names.report()), .show = false, .tracker = try trackBattles(ctx), .session = "S" };
    try world.writeLog("endbattle_1.pb", report, 1_700_000_100);
    const path = try ctx.layout.path(allocator, &.{ "data", "logs" });
    var logs = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer logs.close(io);
    const place: battlelogs.Place = .{ .dir = logs, .path = path };

    // Battle 1's report has settled, so it's due. The server makes its loadout (empty, not
    // written yet) after the look has read data\logs, before the battle is filed.
    try std.testing.expectEqual(@as(usize, 0), (try battles.tracker.due(allocator, io, logs, false)).len);
    const due = try battles.tracker.due(allocator, io, logs, false);
    try std.testing.expectEqualSlices(u32, &.{1}, due);
    try world.writeLog("endbattle_1_loadout.json", "", 1_700_000_101);
    try battles.fileFinished(ctx, allocator, names, place, due, false);
    // Only the report is filed: the loadout is neither copied nor deleted.
    const first = "ZZZPSTools/data/logs/S/B01 2887 PHX-VEL-REM/";
    try std.testing.expect(world.exists(first ++ "endbattle_1.pb"));
    try std.testing.expect(!world.exists(first ++ "endbattle_1_loadout.json"));
    try std.testing.expect(!world.exists("ZZZPSTools/data/logs/endbattle_1.pb"));
    try std.testing.expect(world.exists("ZZZPSTools/data/logs/endbattle_1_loadout.json"));

    // Written, it joins its battle's folder once it has settled.
    const loadout = "{\"avatars\":[]}";
    try world.writeLog("endbattle_1_loadout.json", loadout, 1_700_000_102);
    battles.showNew(ctx, allocator, names, false);
    try std.testing.expect(!world.exists(first ++ "endbattle_1_loadout.json"));
    battles.showNew(ctx, allocator, names, false);
    try std.testing.expectEqualStrings(loadout, try world.tmp.dir.readFileAlloc(io, first ++ "endbattle_1_loadout.json", allocator, .unlimited));
    try std.testing.expect(!world.exists("ZZZPSTools/data/logs/endbattle_1_loadout.json"));

    // The same for a battle already filed whose report is still loose (the gate said not yet).
    ctx.gate = .{ .allowsFn = never };
    try world.writeLog("endbattle_2.pb", report, 1_700_000_200);
    battles.showNew(ctx, allocator, names, false);
    battles.showNew(ctx, allocator, names, false);
    const second = "ZZZPSTools/data/logs/S/B02 2887 PHX-VEL-REM/";
    try std.testing.expect(world.exists(second ++ "endbattle_2.pb"));
    try std.testing.expect(world.exists("ZZZPSTools/data/logs/endbattle_2.pb"));
    const again = try battles.tracker.due(allocator, io, logs, false);
    try std.testing.expectEqualSlices(u32, &.{2}, again);
    try world.writeLog("endbattle_2_loadout.json", "", 1_700_000_201);
    try battles.fileFinished(ctx, allocator, names, place, again, false);
    try std.testing.expect(!world.exists(second ++ "endbattle_2_loadout.json"));
    try std.testing.expect(world.exists("ZZZPSTools/data/logs/endbattle_2_loadout.json"));
    // Once written and settled, its copy is filed (and kept loose, as the gate says).
    try world.writeLog("endbattle_2_loadout.json", loadout, 1_700_000_202);
    battles.showNew(ctx, allocator, names, false);
    battles.showNew(ctx, allocator, names, false);
    try std.testing.expectEqualStrings(loadout, try world.tmp.dir.readFileAlloc(io, second ++ "endbattle_2_loadout.json", allocator, .unlimited));
    try std.testing.expect(!recorder.saw("warning: "));
}

test "what can't be filed is said once, at the last look, and the session is kept" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
    defer root.close(io);
    var recorder: Recorder = .init(allocator, &.{});
    const ctx = world.ctxFor(&recorder, .{});
    const names = try names_mod.parse(allocator, names_mod.built_in);
    const report = try battlereport.sampleReport(allocator);
    try rememberSession(ctx, root, "S");
    var battles: Battles = .{ .fields = null, .show = false, .tracker = try trackBattles(ctx), .session = "S" };

    {
        // Another program holds battle 1's report open, so it can't be copied. It's tried again
        // quietly at each look, and no session folder is left for it.
        try world.writeLog("endbattle_1.pb", report, 1_700_000_100);
        try world.writeLog("endbattle_1_loadout.json", "{}", 1_700_000_100);
        var held_report = try world.holdLog("endbattle_1.pb");
        defer held_report.close(io);
        battles.showNew(ctx, allocator, names, false);
        battles.showNew(ctx, allocator, names, false);
        try std.testing.expect(!recorder.saw("warning: "));
        try std.testing.expect(!world.exists("ZZZPSTools/data/logs/S"));

        // Battle 2 is filed, then its late loadout is held open too.
        try world.writeLog("endbattle_2.pb", report, 1_700_000_200);
        battles.showNew(ctx, allocator, names, false);
        battles.showNew(ctx, allocator, names, false);
        try std.testing.expect(world.exists("ZZZPSTools/data/logs/S/B02 ----/endbattle_2.pb"));
        try world.writeLog("endbattle_2_loadout.json", "{}", 1_700_000_300);
        var held_loadout = try world.holdLog("endbattle_2_loadout.json");
        defer held_loadout.close(io);
        battles.showNew(ctx, allocator, names, false);
        try std.testing.expect(!recorder.saw("warning: "));

        // The last look says each once. Battle 2 counts as filed, and its loadout as still loose.
        battles.showNew(ctx, allocator, names, true);
        battles.summarize(ctx, root);
        const log = recorder.log.written();
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, log, "warning: "));
        try std.testing.expect(recorder.saw("warning: Battle 1's logs couldn't be put into their folder, so they're still in data\\logs. ZZZPSTools tries again at the next run.\n"));
        try std.testing.expect(recorder.saw("warning: Battle 2's logs couldn't be put into their folder, so they're still in data\\logs. ZZZPSTools tries again at the next run.\n"));
        try std.testing.expect(recorder.saw("info: This session's 1 battle log is in data\\logs\\S.\n"));
        try std.testing.expect(recorder.saw("info: 2 couldn't be filed and are still in data\\logs; ZZZPSTools tries again at the next run.\n"));
        for ([_][]const u8{ "endbattle_1.pb", "endbattle_1_loadout.json", "endbattle_2_loadout.json" }) |name| {
            try std.testing.expect(world.exists(try std.fs.path.join(allocator, &.{ "ZZZPSTools/data/logs", name })));
        }
        try std.testing.expectEqualStrings("S", (try world.state()).battle_session.?);
    }

    // When data\logs itself can't be looked in at the last look, that's said once, and the
    // session is kept too: something of it may still be loose.
    try world.tmp.dir.deleteTree(io, "ZZZPSTools/data/logs");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/data/logs", .data = "in the way" });
    var later: Recorder = .init(allocator, &.{});
    const later_ctx = world.ctxFor(&later, .{});
    try rememberSession(later_ctx, root, "T");
    var other: Battles = .{ .fields = null, .show = false, .tracker = .{ .allocator = allocator }, .session = "T" };
    other.showNew(later_ctx, allocator, names, false);
    try std.testing.expect(!later.saw("warning: "));
    other.showNew(later_ctx, allocator, names, true);
    other.summarize(later_ctx, root);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, later.log.written(), "warning: "));
    try std.testing.expect(later.saw("warning: The battle logs in data\\logs couldn't be put into their folders, so some may still be there. ZZZPSTools tries again at the next run.\n"));
    try std.testing.expectEqualStrings("T", (try world.state()).battle_session.?);
}

test "--no-summary starts with battle summaries off, and b turns them on at once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    world.system.on_launch = .{ .context = world, .call = World.battle };
    world.system.keys = &.{.{ .at = 0, .key = 'b' }};
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, parseFlags(&.{ "--no-console", "--no-logs", "--no-summary" }).?);
    try std.testing.expect(recorder.saw("b  Turn battle summaries on or off (they're off now)."));
    try std.testing.expect(recorder.saw("info: Battle summaries are on.\n"));
    try std.testing.expect(recorder.saw("info: Battle 1 finished"));
    try std.testing.expect((try world.state()).answers.show_summary);
}

test "when b's choice can't be saved for next time, it still applies and the session carries on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    world.system.on_launch = .{ .context = world, .call = World.damageState };
    world.system.keys = &.{.{ .at = 10_000, .key = 'b' }};
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.saw("info: Battle summaries are off. Press b to turn them back on.\n"));
    try std.testing.expect(recorder.saw("warning: Battle summaries stay off until the servers stop, but this couldn't be saved for next time.\n"));
    try std.testing.expect(recorder.saw("state.zon, is damaged."));
    try std.testing.expect(recorder.saw("The game has closed."));
    try std.testing.expect(recorder.saw("The servers have stopped."));
}

test "the player picked in the menus isn't undone by pressing b afterwards, and k offers it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{ 1, 2 });
    defer world.deinit();
    try @import("items.zig").writeSampleSource(std.testing.io, world.tmp.dir, "ZZZPSTools/sources/battlestats-0.1.x-99b9293b9595");
    world.system.keys = &.{ .{ .at = 10_000, .key = 'c' }, .{ .at = 11_000, .key = 'b' }, .{ .at = 12_000, .key = 'k' } };
    var recorder: Recorder = .init(allocator, &.{
        .{ .choose = 1 }, .{ .text = "1" }, .{ .text = "667" }, .{ .text = "60" }, .{ .text = "5" }, .{ .text = "1" }, // a W-Engine for UID 667
        .{ .choose = 6 }, // Done
        .{ .text = "667" }, // k: UID to kick
    });
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("UID to kick [667]"));
    const saved = try world.state();
    try std.testing.expectEqual(@as(?u32, 667), saved.answers.last_uid);
    try std.testing.expect(!saved.answers.show_summary);
}

/// 300 other programs running, as on a busy PC.
const many_programs = blk: {
    var list: [300]win_mod.Process = undefined;
    for (&list, 0..) |*one, index| one.* = .{ .pid = 10_000 + index, .name = "other.exe" };
    break :blk list;
};

test "a long session doesn't keep using more memory" {
    // The same session, played for 2 minutes and for 2 hours.
    var capacity: [2]usize = undefined;
    for ([_]i64{ 120_000, 7_200_000 }, &capacity) |length, *used| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const world = try World.init(allocator, &.{1});
        defer world.deinit();
        world.system.others = &many_programs;
        world.system.game_closes_after = length;
        world.system.keys = &.{ .{ .at = 30_000, .key = 'c' }, .{ .at = 60_000, .key = 'c' } };
        var recorder: Recorder = .init(allocator, &.{ .{ .choose = 6 }, .{ .choose = 6 } });
        try world.run(&recorder, .{ .console = false, .logs = false });
        try std.testing.expect(recorder.saw("The servers have stopped."));
        used.* = arena.queryCapacity();
    }
    // Before, every look at the running programs (every 2 seconds) was kept: about 30 MB here.
    try std.testing.expect(capacity[1] < capacity[0] + 1024 * 1024);
}

test "a state.zon with a build but no game folder is explained" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var root = try std.Io.Dir.cwd().openDir(std.testing.io, world.root, .{});
    defer root.close(std.testing.io);
    var saved = try world.state();
    saved.game = null;
    try state_mod.save(std.testing.io, root, saved);
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, world.run(&recorder, .{}));
    try std.testing.expect(recorder.saw("ZZZPSTools isn't set up yet. Run `ZZZPSTools setup` first."));
}

test "a battle that ends while summaries are off isn't shown when they're turned back on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    world.system.on_launch = .{ .context = world, .call = World.battle };
    world.system.keys = &.{ .{ .at = 0, .key = 'b' }, .{ .at = 10_000, .key = 'b' } };
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false });
    try std.testing.expect(recorder.saw("Battle summaries are off."));
    try std.testing.expect(recorder.saw("Battle summaries are on."));
    try std.testing.expect(!recorder.saw("Battle 1 finished"));
}

const sfx_rel = "Windows\\Full\\SoundBank_SFX_0.pck";
const min_rel = "Windows\\Min\\Minimum.pck";
/// A second sound file of the Full folder, for the tests that count files.
const vo_rel = "Windows\\Full\\SoundBank_VO_0.pck";
/// A voice bank the live copy keeps in its Persistent (`Player.withJapanese`).
const jp_rel = "Windows\\Full\\Jp\\SoundBank_Jp_0.pck";

fn writeIn(folder: []const u8, rel: []const u8, data: []const u8) !void {
    const io = std.testing.io;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const full = try std.fmt.bufPrint(&buffer, "{s}\\{s}", .{ folder, rel });
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(full).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = data });
}

fn readIn(allocator: std.mem.Allocator, folder: []const u8, rel: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fs.path.join(allocator, &.{ folder, rel }), allocator, .unlimited);
}

const LiveFixture = struct { live: []const u8, p: liveaudio.Paths };

/// Live audio set up for the World's game: two beta audio files and their list, a pretend
/// live game beside it whose audio is copied into the game's live-audio, and live audio on.
fn withLiveAudio(world: *World) !LiveFixture {
    return withLiveAudioAnd(world, &.{});
}

/// The same, with more sound files (their paths from `Audio`, in `Windows\Full`) in the beta's lists and in live's.
fn withLiveAudioAnd(world: *World, more: []const []const u8) !LiveFixture {
    const allocator = world.allocator;
    const io = std.testing.io;
    const p = try liveaudio.paths(allocator, world.game, "ZenlessZoneZeroBeta.exe");
    try writeIn(p.streaming, sfx_rel, "beta sfx");
    try writeIn(p.streaming, min_rel, "beta min");
    var rows: std.ArrayList([]const u8) = .empty;
    try rows.append(allocator, try testing.manifestRow(allocator, "ZenlessZoneZeroBeta_Data/StreamingAssets/Audio/Windows/Full/SoundBank_SFX_0.pck", "beta sfx"));
    try rows.append(allocator, try testing.manifestRow(allocator, "ZenlessZoneZeroBeta_Data/StreamingAssets/Audio/Windows/Min/Minimum.pck", "beta min"));
    for (more) |name| {
        try writeIn(p.streaming, name, "beta more");
        try rows.append(allocator, try testing.manifestRow(allocator, try std.fmt.allocPrint(allocator, "ZenlessZoneZeroBeta_Data/StreamingAssets/Audio/{s}", .{try std.mem.replaceOwned(u8, allocator, name, "\\", "/")}), "beta more"));
    }
    try writeIn(world.game, "pkg_version", try std.mem.concat(allocator, u8, rows.items));
    const live = try std.fs.path.join(allocator, &.{ std.fs.path.dirname(world.game).?, "Live" });
    const live_audio = try std.fs.path.join(allocator, &.{ live, "ZenlessZoneZero_Data", "StreamingAssets", "Audio" });
    try writeIn(live_audio, sfx_rel, "live sfx");
    try writeIn(live_audio, min_rel, "live min");
    for (more) |name| try writeIn(live_audio, name, "live more");
    var quiet: Recorder = .init(allocator, &.{});
    try livecopy.mirror(allocator, io, quiet.events(), live, p);
    var current = try world.state();
    current.live_audio = .{ .on = true, .live_folder = live, .game_folder = world.game, .live_print = try livecopy.livePrint(allocator, io, live) };
    try world.saveState(current);
    return .{ .live = live, .p = p };
}

/// The beta's login check, done: its two last files written after any launch.
fn checkDone(world: *World, p: liveaudio.Paths) !void {
    const persistent = try std.fs.path.join(world.allocator, &.{ p.data, "Persistent" });
    for ([_][]const u8{ "KDelResource", "res_category_launcher" }) |name| {
        try writeIn(persistent, name, "done");
        try liveaudio.setModified(world.allocator, std.testing.io, persistent, name, world.system.unix_now + 100_000);
    }
}

/// Reads the game's sound-effect file when the game closes, before run puts the audio back.
const AtClose = struct {
    allocator: std.mem.Allocator,
    streaming: []const u8,
    seen: ?[]u8 = null,

    fn call(context: *anyopaque) anyerror!void {
        const self: *AtClose = @ptrCast(@alignCast(context));
        self.seen = try readIn(self.allocator, self.streaming, sfx_rel);
    }
};

const no_questions: Flags = .{ .console = false, .logs = false };

test "live audio goes in after the login check and comes out when the game closes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const fx = try withLiveAudio(world);
    try checkDone(world, fx.p);
    var at_close: AtClose = .{ .allocator = allocator, .streaming = fx.p.streaming };
    world.system.on_game_close = .{ .context = &at_close, .call = AtClose.call };

    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try std.testing.expect(recorder.saw("  a  Turn live audio off or on (it's on now)."));
    try std.testing.expect(recorder.saw("  v  Put the live audio in now."));
    try std.testing.expect(recorder.saw("success: Live audio is in. Enter the game."));
    try std.testing.expectEqualStrings("live sfx", at_close.seen.?);
    try std.testing.expectEqualStrings("beta sfx", try readIn(allocator, fx.p.streaming, sfx_rel));
    try std.testing.expectEqualStrings("beta min", try readIn(allocator, fx.p.streaming, min_rel));
    try std.testing.expect(!try liveaudio.sessionOpen(allocator, std.testing.io, fx.p));
    try std.testing.expect(recorder.noted("Live audio went in "));
    try std.testing.expect(recorder.saw("success: The servers have stopped."));
}

test "v puts the live audio in at once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const fx = try withLiveAudio(world);
    var at_close: AtClose = .{ .allocator = allocator, .streaming = fx.p.streaming };
    world.system.on_game_close = .{ .context = &at_close, .call = AtClose.call };
    world.system.keys = &.{.{ .at = 10_000, .key = 'v' }};

    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try std.testing.expect(recorder.saw("success: Live audio is in. Enter the game."));
    try std.testing.expectEqualStrings("live sfx", at_close.seen.?);
    try std.testing.expectEqualStrings("beta sfx", try readIn(allocator, fx.p.streaming, sfx_rel));
}

test "a turns live audio off before the swap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const fx = try withLiveAudio(world);
    world.system.keys = &.{ .{ .at = 6_000, .key = 'a' }, .{ .at = 12_000, .key = 'v' } };

    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try std.testing.expect(recorder.saw("  a  Turn live audio off or on (it's on now)."));
    try std.testing.expect(recorder.saw("info: Live audio is off; it won't go in this time."));
    try std.testing.expect(!recorder.saw("Live audio is in"));
    try std.testing.expect(!(try world.state()).live_audio.?.on);
    try std.testing.expectEqualStrings("beta sfx", try readIn(allocator, fx.p.streaming, sfx_rel));
}

test "a stale live copy asks first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const fx = try withLiveAudio(world);
    try checkDone(world, fx.p);
    const live_audio = try std.fs.path.join(allocator, &.{ fx.live, "ZenlessZoneZero_Data", "StreamingAssets", "Audio" });
    try writeIn(live_audio, sfx_rel, "live sfx, patched");

    var yes: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try world.run(&yes, no_questions);
    try std.testing.expect(yes.finished());
    try std.testing.expect(yes.asked("The live game was updated. Copy its new audio now? [yes]"));
    try std.testing.expectEqualStrings("live sfx, patched", try readIn(allocator, fx.p.live_sa, sfx_rel));
    try std.testing.expectEqualStrings(try livecopy.livePrint(allocator, io, fx.live), (try world.state()).live_audio.?.live_print);

    try writeIn(live_audio, sfx_rel, "live sfx, patched again");
    world.system = .{};
    var no: Recorder = .init(allocator, &.{.{ .yes_no = false }});
    try world.run(&no, no_questions);
    try std.testing.expect(no.finished());
    try std.testing.expectEqualStrings("live sfx, patched", try readIn(allocator, fx.p.live_sa, sfx_rel));
    try std.testing.expect(no.saw("success: Live audio is in. Enter the game."));
}

test "a beta that doesn't match its lists gets no live audio" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const fx = try withLiveAudio(world);
    try checkDone(world, fx.p);
    // As a half-updated game: a file shorter than its list says.
    try writeIn(fx.p.streaming, sfx_rel, "short");

    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try std.testing.expect(recorder.saw("warning: Live audio is skipped this time: the game's own audio doesn't match its file list (Windows\\Full\\SoundBank_SFX_0.pck), so the game downloads those files itself at the login screen."));
    try std.testing.expect(!recorder.saw("Live audio is in"));
    try std.testing.expect(recorder.saw("success: The game is running."));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, fx.p.beta, .{}));
    try std.testing.expectEqualStrings("short", try readIn(allocator, fx.p.streaming, sfx_rel));
}

test "q with the game still running waits to put the audio back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const fx = try withLiveAudio(world);
    try checkDone(world, fx.p);
    world.system.game_closes_after = 40_000;
    world.system.keys = &.{.{ .at = 20_000, .key = 'q' }};

    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }}); // Stop anyway?
    try world.run(&recorder, no_questions);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("success: The servers have stopped.\ninfo: Waiting for the game to close, to put the beta's audio back. Press q to leave that for the next ZZZPSTools command."));
    try std.testing.expectEqualStrings("beta sfx", try readIn(allocator, fx.p.streaming, sfx_rel));
    try std.testing.expect(!try liveaudio.sessionOpen(allocator, std.testing.io, fx.p));
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "q twice leaves the audio for the next command" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const fx = try withLiveAudio(world);
    try checkDone(world, fx.p);
    world.system.game_closes_after = null;
    world.system.keys = &.{ .{ .at = 20_000, .key = 'q' }, .{ .at = 30_000, .key = 'q' } };

    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try world.run(&recorder, no_questions);
    try std.testing.expect(recorder.saw("Waiting for the game to close"));
    try std.testing.expectEqualStrings("live sfx", try readIn(allocator, fx.p.streaming, sfx_rel));
    try std.testing.expect(try liveaudio.sessionOpen(allocator, io, fx.p));
    // The next command refuses while the game still runs, and puts it back once it has closed.
    var early: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, livesetup.settle(allocator, io, early.events(), world.system.system(), try world.state()));
    try std.testing.expectEqualStrings("live sfx", try readIn(allocator, fx.p.streaming, sfx_rel));
    world.system.game_closes_after = 0;
    var next: Recorder = .init(allocator, &.{});
    try livesetup.settle(allocator, io, next.events(), world.system.system(), try world.state());
    try std.testing.expectEqualStrings("beta sfx", try readIn(allocator, fx.p.streaming, sfx_rel));
}

test "a session left open that can't be put back refuses run" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const fx = try withLiveAudio(world);
    try liveaudio.makeStore(allocator, io, fx.p);
    _ = try liveaudio.swapIn(allocator, io, fx.p);
    const held = try testing.holdOpen(allocator, try std.fs.path.join(allocator, &.{ fx.p.streaming, sfx_rel }));
    defer testing.release(held);

    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, world.run(&recorder, no_questions));
    try std.testing.expect(recorder.saw("failure: The beta's own audio couldn't be put back (1 file). Close the game (and check antivirus software isn't holding the file), then run the command again."));
    try std.testing.expect(world.system.helper_started_at == null);
}

test "two files that can't be put back are counted as files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const fx = try withLiveAudio(world);
    try liveaudio.makeStore(allocator, io, fx.p);
    _ = try liveaudio.swapIn(allocator, io, fx.p);
    const held = try testing.holdOpen(allocator, try std.fs.path.join(allocator, &.{ fx.p.streaming, sfx_rel }));
    defer testing.release(held);
    const held_min = try testing.holdOpen(allocator, try std.fs.path.join(allocator, &.{ fx.p.streaming, min_rel }));
    defer testing.release(held_min);

    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, world.run(&recorder, no_questions));
    try std.testing.expect(recorder.saw("failure: The beta's own audio couldn't be put back (2 files). Close the game (and check antivirus software isn't holding the files), then run the command again."));
}

test "v does nothing before the game is running" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const fx = try withLiveAudio(world);
    var at_close: AtClose = .{ .allocator = allocator, .streaming = fx.p.streaming };
    world.system.on_game_close = .{ .context = &at_close, .call = AtClose.call };
    // The game appears 5 s after the launch; v comes before that.
    world.system.keys = &.{.{ .at = 2_000, .key = 'v' }};

    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try std.testing.expect(!recorder.saw("Live audio is in"));
    try std.testing.expectEqualStrings("beta sfx", at_close.seen.?);
}

test "a beta file downloaded again since the last session gets a fresh store" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const fx = try withLiveAudio(world);
    try checkDone(world, fx.p);
    var first: Recorder = .init(allocator, &.{});
    try world.run(&first, no_questions);
    try std.testing.expect(first.saw("success: Live audio is in. Enter the game."));

    // The game replaced its sound bank (same size, as its check does) between sessions.
    const sfx = try std.fs.path.join(allocator, &.{ fx.p.streaming, sfx_rel });
    try std.Io.Dir.cwd().deleteFile(io, sfx);
    try writeIn(fx.p.streaming, sfx_rel, "beta SFX");
    world.system = .{};
    try checkDone(world, fx.p);
    var at_close: AtClose = .{ .allocator = allocator, .streaming = fx.p.streaming };
    world.system.on_game_close = .{ .context = &at_close, .call = AtClose.call };
    var second: Recorder = .init(allocator, &.{});
    try world.run(&second, no_questions);
    try std.testing.expect(second.saw("success: Live audio is in. Enter the game."));
    try std.testing.expectEqualStrings("live sfx", at_close.seen.?);
    try std.testing.expectEqualStrings("beta SFX", try readIn(allocator, fx.p.streaming, sfx_rel));
}

const skipped_no_copy = "warning: Live audio is skipped this time: there's no copy of the live audio. Run `ZZZPSTools live-audio on` to make one.";

/// Setup moved to the World's game folder with live audio answered no, and it was turned on
/// later: the copy (with a store of that folder's own) is still in `before`, the game folder
/// used before, which state.zon names.
fn leaveCopyBehind(world: *World, fx: LiveFixture) !liveaudio.Paths {
    const allocator = world.allocator;
    const before = try std.fs.path.join(allocator, &.{ std.fs.path.dirname(world.game).?, "before" });
    const old = try liveaudio.paths(allocator, before, "ZenlessZoneZeroBeta.exe");
    try writeIn(old.streaming, sfx_rel, "before sfx");
    try win_mod.moveFile(allocator, fx.p.store, old.store);
    try liveaudio.makeStore(allocator, std.testing.io, old);
    var current = try world.state();
    current.live_audio.?.game_folder = before;
    current.live_audio.?.beta_print = "the folder before's";
    try world.saveState(current);
    return old;
}

/// The copy and the store `leaveCopyBehind` left in the folder used before are still there, and
/// state.zon names that folder.
fn expectLeftBehind(world: *World, old: liveaudio.Paths) !void {
    try std.testing.expectEqualStrings("live sfx", try readIn(world.allocator, old.live_sa, sfx_rel));
    try std.testing.expectEqualStrings("live min", try readIn(world.allocator, old.live_sa, min_rel));
    try std.testing.expectEqualStrings("before sfx", try readIn(world.allocator, old.beta, sfx_rel));
    const saved = (try world.state()).live_audio.?;
    try std.testing.expect(saved.on);
    try std.testing.expectEqualStrings(old.game, saved.game_folder);
    try std.testing.expectEqualStrings("the folder before's", saved.beta_print);
}

fn isThere(path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(std.testing.io, path, .{}) catch return false;
    return true;
}

test "live audio comes along to a new game folder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const fx = try withLiveAudio(world);
    const old = try leaveCopyBehind(world, fx);
    const print = (try world.state()).live_audio.?.live_print;
    const copied = try std.Io.Dir.cwd().statFile(io, try std.fs.path.join(allocator, &.{ old.live_sa, sfx_rel }), .{});
    // As turning live audio off and deleting the copy once left it: an empty folder.
    try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(allocator, &.{ fx.p.parked, "Windows" }));
    try checkDone(world, fx.p);
    var at_close: AtClose = .{ .allocator = allocator, .streaming = fx.p.streaming };
    world.system.on_game_close = .{ .context = &at_close, .call = AtClose.call };

    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try std.testing.expect(recorder.saw(try std.fmt.allocPrint(allocator, "info: The live audio copy was moved here from {s}, the game folder used before.\n", .{old.game})));
    try std.testing.expect(recorder.saw("success: Live audio is in. Enter the game."));
    try std.testing.expect(!recorder.asked("The live game was updated."));
    try std.testing.expectEqualStrings("live sfx", at_close.seen.?);
    // Moved, not copied again, and the store is this folder's.
    const moved = try std.Io.Dir.cwd().statFile(io, try std.fs.path.join(allocator, &.{ fx.p.live_sa, sfx_rel }), .{});
    try std.testing.expectEqual(copied.inode, moved.inode);
    try std.testing.expect(!isThere(old.store));
    try std.testing.expectEqualStrings("beta sfx", try readIn(allocator, fx.p.beta, sfx_rel));
    try std.testing.expectEqualStrings("beta sfx", try readIn(allocator, fx.p.streaming, sfx_rel));
    try std.testing.expectEqualStrings("before sfx", try readIn(allocator, old.streaming, sfx_rel));
    const saved = (try world.state()).live_audio.?;
    try std.testing.expectEqualStrings(world.game, saved.game_folder);
    try std.testing.expectEqualStrings(print, saved.live_print);
    try std.testing.expectEqualStrings(try liveaudio.betaPrint(allocator, io, fx.p), saved.beta_print);

    // The next time there's nothing to bring.
    world.system = .{};
    var next: Recorder = .init(allocator, &.{});
    try world.run(&next, no_questions);
    try std.testing.expect(!next.saw("was moved here"));
    try std.testing.expect(next.saw("success: Live audio is in. Enter the game."));
}

test "a copy that can't come along is left where it is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const fx = try withLiveAudio(world);
    const old = try leaveCopyBehind(world, fx);
    try checkDone(world, fx.p);
    {
        const held = try testing.holdOpen(allocator, try std.fs.path.join(allocator, &.{ old.live_sa, min_rel }));
        defer testing.release(held);
        var recorder: Recorder = .init(allocator, &.{});
        try world.run(&recorder, no_questions);
        try std.testing.expect(recorder.saw(skipped_no_copy));
        try std.testing.expect(!recorder.saw("was moved here"));
        try std.testing.expect(!recorder.saw("Live audio is in"));
        try std.testing.expect(recorder.saw("success: The game is running."));
    }
    try expectLeftBehind(world, old);
    try std.testing.expect(!isThere(fx.p.store));

    // A `live-audio` in this folder with something of the player's in it: neither is touched.
    try writeIn(fx.p.store, "notes.txt", "mine");
    world.system = .{};
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try std.testing.expect(recorder.saw(skipped_no_copy));
    try expectLeftBehind(world, old);
    try std.testing.expectEqualStrings("mine", try readIn(allocator, fx.p.store, "notes.txt"));
}

test "a copy already in this folder stays the one used" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const fx = try withLiveAudio(world);
    const old = try leaveCopyBehind(world, fx);
    try writeIn(fx.p.live_sa, sfx_rel, "this folder's live sfx");
    try checkDone(world, fx.p);
    var at_close: AtClose = .{ .allocator = allocator, .streaming = fx.p.streaming };
    world.system.on_game_close = .{ .context = &at_close, .call = AtClose.call };

    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try std.testing.expect(!recorder.saw("was moved here"));
    try std.testing.expect(recorder.saw("success: Live audio is in. Enter the game."));
    try std.testing.expectEqualStrings("this folder's live sfx", at_close.seen.?);
    try std.testing.expectEqualStrings("this folder's live sfx", try readIn(allocator, fx.p.live_sa, sfx_rel));
    try std.testing.expectEqualStrings("live sfx", try readIn(allocator, old.live_sa, sfx_rel));
    try std.testing.expectEqualStrings(old.game, (try world.state()).live_audio.?.game_folder);
}

test "with the game folder used before gone, live audio is skipped as without a copy" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const fx = try withLiveAudio(world);
    const old = try leaveCopyBehind(world, fx);
    try std.Io.Dir.cwd().deleteTree(std.testing.io, old.game);

    // Deleted, and on a drive that isn't there.
    for ([_][]const u8{ old.game, "B:\\before" }) |folder| {
        var current = try world.state();
        current.live_audio.?.game_folder = folder;
        try world.saveState(current);
        world.system = .{};
        var recorder: Recorder = .init(allocator, &.{});
        try world.run(&recorder, no_questions);
        try std.testing.expect(recorder.saw(skipped_no_copy));
        try std.testing.expect(!recorder.saw("was moved here"));
        try std.testing.expect(recorder.saw("success: The game is running."));
        try std.testing.expect(!isThere(fx.p.store));
        try std.testing.expectEqualStrings(folder, (try world.state()).live_audio.?.game_folder);
    }
}

test "the copy isn't taken from under a running game" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const fx = try withLiveAudio(world);
    const old = try leaveCopyBehind(world, fx);
    var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
    defer root.close(io);
    var current = try world.state();

    world.system.others = &.{.{ .pid = 41, .name = "zenlesszonezerobeta.exe" }};
    var running: Recorder = .init(allocator, &.{});
    const without = try prepareLive(world.ctxFor(&running, no_questions), root, &current, current.game.?);
    try std.testing.expect(!without.planned);
    try std.testing.expect(running.saw(skipped_no_copy));
    try expectLeftBehind(world, old);
    try std.testing.expect(!isThere(fx.p.store));

    world.system.others = &.{};
    var closed: Recorder = .init(allocator, &.{});
    const with = try prepareLive(world.ctxFor(&closed, no_questions), root, &current, current.game.?);
    try std.testing.expect(with.planned);
    try std.testing.expect(closed.saw("was moved here"));
    try std.testing.expect(!isThere(old.store));
}

test "an old copy left behind isn't brought once this folder had a newer one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const fx = try withLiveAudio(world);
    const old = try leaveCopyBehind(world, fx);
    try checkDone(world, fx.p);
    try writeIn(try std.fs.path.join(allocator, &.{ fx.live, "ZenlessZoneZero_Data", "StreamingAssets", "Audio" }), sfx_rel, "live sfx, patched");
    {
        const held = try testing.holdOpen(allocator, try std.fs.path.join(allocator, &.{ old.live_sa, min_rel }));
        defer testing.release(held);
        var yes: Recorder = .init(allocator, &.{.{ .yes_no = true }});
        try world.run(&yes, no_questions);
        try std.testing.expect(yes.asked("The live game was updated. Copy its new audio now? [yes]"));
        try std.testing.expect(yes.saw("success: Live audio is in. Enter the game."));
    }
    try std.testing.expectEqualStrings(world.game, (try world.state()).live_audio.?.game_folder);

    // The player deletes the copy here: the outdated one isn't taken for it.
    try std.Io.Dir.cwd().deleteTree(std.testing.io, fx.p.store);
    world.system = .{};
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try std.testing.expect(!recorder.saw("was moved here"));
    try std.testing.expect(recorder.saw(skipped_no_copy));
    try std.testing.expectEqualStrings("live sfx", try readIn(allocator, old.live_sa, sfx_rel));
}

test "part of a copy to a new game folder doesn't go in without asking" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const fx = try withLiveAudio(world);
    const old = try leaveCopyBehind(world, fx);
    {
        // The copy can't come along, and the copying is cancelled after its first file.
        const held = try testing.holdOpen(allocator, try std.fs.path.join(allocator, &.{ old.live_sa, min_rel }));
        defer testing.release(held);
        var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
        defer root.close(io);
        var current = try world.state();
        var cancelled: Recorder = .init(allocator, &.{});
        cancelled.stop_after_bytes = 1;
        defer zift.clearStop();
        const ctx = world.ctxFor(&cancelled, no_questions);
        try std.testing.expectError(error.Interrupted, livesetup.turnOn(.{
            .allocator = allocator,
            .io = io,
            .layout = ctx.layout,
            .net = ctx.net,
            .runner = ctx.runner,
            .events = ctx.events,
            .system = ctx.system,
            .program = ctx.program,
            .now = ctx.system.unixNow(),
        }, root, &current, current.game.?, .{ .live_folder = fx.live }));
    }
    try std.testing.expectEqual(@as(usize, 1), (try liveaudio.filesUnder(allocator, io, fx.p.live_sa)).len);

    world.system = .{};
    try checkDone(world, fx.p);
    var next: Recorder = .init(allocator, &.{});
    try world.run(&next, no_questions);
    try std.testing.expect(!next.saw("Live audio is in"));
    var saved = try world.state();
    try std.testing.expect(!saved.live_audio.?.on);
    try std.testing.expectEqualStrings(world.game, saved.live_audio.?.game_folder);

    // Turned on again with `a` or on Play: the rest is copied first.
    saved.live_audio.?.on = true;
    try world.saveState(saved);
    world.system = .{};
    var yes: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try world.run(&yes, no_questions);
    try std.testing.expect(yes.asked("Copy its new audio now? [yes]"));
    try std.testing.expect(yes.saw("success: Live audio is in. Enter the game."));
    try std.testing.expectEqual(@as(u64, 0), try livecopy.copyNeeded(allocator, io, fx.live, fx.p));
}

test "that the copy was moved is said even when state.zon can't be saved" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const fx = try withLiveAudio(world);
    const old = try leaveCopyBehind(world, fx);
    var current = try world.state();
    // Nothing can be made in a "folder" that is a file.
    const file = try world.tmp.dir.createFile(io, "not a folder", .{ .read = true });
    defer file.close(io);

    var recorder: Recorder = .init(allocator, &.{});
    const live = try prepareLive(world.ctxFor(&recorder, no_questions), .{ .handle = file.handle }, &current, current.game.?);
    try std.testing.expect(!live.planned);
    try std.testing.expect(recorder.saw("was moved here"));
    try std.testing.expect(recorder.saw("warning: Live audio is skipped this time.\n"));
    try std.testing.expect(!isThere(old.store));
}

/// A player with live audio whose game does things at set times (`FakeSystem.moments`).
const Player = struct {
    world: *World,
    p: liveaudio.Paths,
    /// What the game's sound-effect file held each time it was looked at.
    seen: std.ArrayList([]const u8) = .empty,
    /// When set, how many times it had been told live audio is back in, each time `seen` was added to.
    recorder: ?*Recorder = null,
    said_back_in: std.ArrayList(usize) = .empty,
    held: ?std.os.windows.HANDLE = null,
    held_min: ?std.os.windows.HANDLE = null,

    const Call = *const fn (context: *anyopaque) anyerror!void;

    fn init(world: *World) !Player {
        return .{ .world = world, .p = (try withLiveAudio(world)).p };
    }

    /// With a second sound file, `vo_rel`, that `holdBoth` holds with the first.
    fn initWithVo(world: *World) !Player {
        return .{ .world = world, .p = (try withLiveAudioAnd(world, &.{vo_rel})).p };
    }

    fn at(self: *Player, ms: i64, call: Call) testing.FakeSystem.Moment {
        return .{ .at = ms, .context = self, .call = call };
    }

    fn from(context: *anyopaque) *Player {
        return @ptrCast(@alignCast(context));
    }

    /// The game's file check, done.
    fn check(context: *anyopaque) anyerror!void {
        try from(context).write(&.{ "KDelResource", "res_category_launcher" });
    }

    /// The first two things the game does in a check.
    fn checkBegins(context: *anyopaque) anyerror!void {
        try from(context).write(&.{"base_version_hash"});
    }

    fn checkDeletes(context: *anyopaque) anyerror!void {
        const self = from(context);
        try std.Io.Dir.cwd().deleteFile(std.testing.io, try std.fs.path.join(self.world.allocator, &.{ self.p.data, "Persistent", "KDelResource" }));
    }

    /// The files `names` in `Persistent`, written now.
    fn write(self: *Player, names: []const []const u8) !void {
        const persistent = try std.fs.path.join(self.world.allocator, &.{ self.p.data, "Persistent" });
        for (names) |name| {
            try writeIn(persistent, name, "done");
            try liveaudio.setModified(self.world.allocator, std.testing.io, persistent, name, self.world.system.system().unixNow());
        }
    }

    /// The voice languages the game has: the first at the start, the others added while playing.
    fn hasChinese(context: *anyopaque) anyerror!void {
        try from(context).list("Cn\r\n");
    }

    fn addsEnglish(context: *anyopaque) anyerror!void {
        try from(context).list("Cn\r\nEn\r\n");
    }

    fn addsJapanese(context: *anyopaque) anyerror!void {
        try from(context).list("Cn\r\nEn\r\nJp\r\n");
    }

    fn list(self: *Player, text: []const u8) !void {
        const persistent = try std.fs.path.join(self.world.allocator, &.{ self.p.data, "Persistent" });
        try writeIn(persistent, "audio_lang", text);
        try liveaudio.setModified(self.world.allocator, std.testing.io, persistent, "audio_lang", self.world.system.system().unixNow());
    }

    /// The live copy keeps Japanese voices in its Persistent, so live audio puts them in the game's.
    fn withJapanese(self: *Player) !void {
        try writeIn(self.p.live_pers, jp_rel, "live japanese");
    }

    /// The voice languages the game has, with Japanese among them; and English added to them.
    fn hasJapanese(context: *anyopaque) anyerror!void {
        try from(context).list("Cn\r\nJp\r\n");
    }

    fn addsEnglishToJapanese(context: *anyopaque) anyerror!void {
        try from(context).list("Cn\r\nJp\r\nEn\r\n");
    }

    /// Japanese picked in the game: its download begins by deleting live's Japanese voices. The game
    /// writes its list again once it's done (`hasJapanese` or `addsEnglishToJapanese` again).
    fn switchesToJapanese(context: *anyopaque) anyerror!void {
        const self = from(context);
        try std.Io.Dir.cwd().deleteFile(std.testing.io, try std.fs.path.join(self.world.allocator, &.{ self.p.persistent, jp_rel }));
    }

    /// The front end asks `run` to stop.
    fn asksStop(context: *anyopaque) anyerror!void {
        from(context).recorder.?.stop_asked = true;
    }

    fn look(context: *anyopaque) anyerror!void {
        const self = from(context);
        try self.seen.append(self.world.allocator, try self.sfx());
        if (self.recorder) |recorder| try self.said_back_in.append(self.world.allocator, times(recorder, "Live audio is back in."));
    }

    /// The sound-effect file can't be replaced from now on.
    fn hold(context: *anyopaque) anyerror!void {
        const self = from(context);
        self.held = try testing.holdLikeGame(self.world.allocator, try std.fs.path.join(self.world.allocator, &.{ self.p.streaming, sfx_rel }));
    }

    fn letGo(context: *anyopaque) anyerror!void {
        const self = from(context);
        testing.release(self.held.?);
        self.held = null;
    }

    /// The second sound file can't be replaced either, so two files are held.
    fn holdBoth(context: *anyopaque) anyerror!void {
        try hold(context);
        const self = from(context);
        self.held_min = try testing.holdLikeGame(self.world.allocator, try std.fs.path.join(self.world.allocator, &.{ self.p.streaming, vo_rel }));
    }

    fn letGoBoth(context: *anyopaque) anyerror!void {
        try letGo(context);
        const self = from(context);
        testing.release(self.held_min.?);
        self.held_min = null;
    }

    /// The beta's lists name another size for the sound-effect file from now on.
    fn changeList(context: *anyopaque) anyerror!void {
        const self = from(context);
        try writeIn(self.world.game, "pkg_version", try testing.manifestRow(self.world.allocator, "ZenlessZoneZeroBeta_Data/StreamingAssets/Audio/Windows/Full/SoundBank_SFX_0.pck", "another beta sfx"));
    }

    fn sfx(self: *Player) ![]u8 {
        return readIn(self.world.allocator, self.p.streaming, sfx_rel);
    }

    fn expectSeen(self: *Player, expected: []const []const u8) !void {
        try std.testing.expectEqual(expected.len, self.seen.items.len);
        for (expected, self.seen.items) |want, got| try std.testing.expectEqualStrings(want, got);
    }

    /// The beta's audio is back, nothing is left of live's, and nothing looks any more.
    fn expectBeta(self: *Player) !void {
        try std.testing.expectEqualStrings("beta sfx", try self.sfx());
        try std.testing.expectEqualStrings("beta min", try readIn(self.world.allocator, self.p.streaming, min_rel));
        try std.testing.expect(!try liveaudio.sessionOpen(self.world.allocator, std.testing.io, self.p));
        try std.testing.expect(self.world.system.job == null);
    }
};

/// How many times `recorder` was told `text`.
fn times(recorder: *Recorder, text: []const u8) usize {
    return std.mem.count(u8, recorder.log.written(), text);
}

/// `recorder`'s `live` states, each change once.
fn liveTrail(allocator: std.mem.Allocator, recorder: *Recorder) ![]const RunState.Live {
    var trail: std.ArrayList(RunState.Live) = .empty;
    for (recorder.states.items) |reported| {
        if (trail.items.len == 0 or trail.items[trail.items.len - 1] != reported.live) try trail.append(allocator, reported.live);
    }
    return trail.items;
}

test "after a kick live audio is back, and the next login finds it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var player: Player = try .init(world);
    world.system.audio_open = &.{ .{ .from = 15_000, .to = 30_000 }, .{ .from = 40_000, .to = 55_000 } };
    world.system.moments = &.{
        player.at(8_000, Player.check),
        player.at(20_000, Player.look),
        player.at(31_700, Player.look),
        player.at(31_800, Player.check),
        player.at(41_000, Player.look),
    };
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try player.expectSeen(&.{ "live sfx", "beta sfx", "live sfx" });
    try std.testing.expectEqual(@as(usize, 1), times(&recorder, "success: Live audio is in. Enter the game.\n"));
    try std.testing.expectEqual(@as(usize, 1), times(&recorder, "success: Live audio is back in. Log in to keep playing.\n"));
    try std.testing.expect(std.mem.indexOf(u8, recorder.log.written(), "is back in.").? > std.mem.indexOf(u8, recorder.log.written(), "is in. Enter").?);
    // The check was 8 s after the launch, and it goes in 3 s after it.
    try std.testing.expect(recorder.noted("Live audio went in 11 s after the start.\n"));
    try std.testing.expect(recorder.noted("Live audio came out for the game's check in "));
    try std.testing.expect(recorder.noted("Live audio went back in 4"));
    try std.testing.expect(!recorder.saw("came out for"));
    // Nothing was left to put back, or to say.
    try std.testing.expect(!recorder.saw("couldn't be put back"));
    try std.testing.expect(!recorder.saw("don't match its file list"));
    try player.expectBeta();
}

test "a language picked at the title screen takes live audio out until the game has checked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var player: Player = try .init(world);
    var recorder: Recorder = .init(allocator, &.{});
    player.recorder = &recorder;
    world.system.game_closes_after = 400_000;
    world.system.audio_open = &.{.{ .from = 330_000, .to = 400_000 }};
    world.system.moments = &.{
        player.at(5_000, Player.checkBegins),
        player.at(8_000, Player.check),
        player.at(19_900, Player.look),
        player.at(20_000, Player.checkBegins),
        player.at(21_200, Player.checkDeletes),
        // Before the game compares its files, and while it downloads the language.
        player.at(21_300, Player.look),
        player.at(299_000, Player.look),
        player.at(300_000, Player.check),
        player.at(302_900, Player.look),
        player.at(310_000, Player.look),
    };
    world.system.keys = &.{.{ .at = 120_000, .key = 'v' }};
    try world.run(&recorder, no_questions);
    try player.expectSeen(&.{ "live sfx", "beta sfx", "beta sfx", "beta sfx", "live sfx" });
    const back_in = "success: Live audio is back in. Log in to keep playing.\n";
    try std.testing.expectEqualSlices(usize, &.{ 0, 0, 0, 0, 1 }, player.said_back_in.items);
    try std.testing.expectEqual(@as(usize, 1), times(&recorder, back_in));
    try std.testing.expectEqual(@as(usize, 1), times(&recorder, "success: Live audio is in. Enter the game.\n"));
    try std.testing.expectEqual(@as(usize, 1), times(&recorder, "info: The game is about to check its files, so live audio can't go in yet. It goes in after the check.\n"));
    try std.testing.expect(!recorder.saw("you logged in before"));
    try std.testing.expectEqualSlices(RunState.Live, &.{ .no, .planned, .waiting, .in, .waiting, .in, .waiting, .no }, try liveTrail(allocator, &recorder));
    try player.expectBeta();
}

test "a kick while the ctl menus are open is seen too" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try @import("items.zig").writeSampleSource(std.testing.io, world.tmp.dir, "ZZZPSTools/sources/battlestats-0.1.x-99b9293b9595");
    var player: Player = try .init(world);
    world.system.audio_open = &.{ .{ .from = 15_000, .to = 30_000 }, .{ .from = 50_000, .to = 55_000 } };
    world.system.moments = &.{
        player.at(8_000, Player.check),
        player.at(31_700, Player.look),
        player.at(31_800, Player.check),
        player.at(41_000, Player.look),
    };
    // The change takes until 44 s.
    world.system.keys = &.{.{ .at = 29_000, .key = 'c' }};
    world.ctl.slow = .{ .system = &world.system, .ms = 15_000 };
    var recorder: Recorder = .init(allocator, &.{
        .{ .choose = 4 }, .{ .choose = 1 }, .{ .text = "1" }, // Deadly Assault Trials 2, first zone
        .{ .choose = 6 }, // Done
    });
    try world.run(&recorder, no_questions);
    try std.testing.expect(recorder.finished());
    try player.expectSeen(&.{ "beta sfx", "live sfx" });
    // It's said once the menus have closed, and how long it took is what it really took.
    const said = recorder.log.written();
    try std.testing.expect(std.mem.indexOf(u8, said, "success: Live audio is back in. Log in to keep playing.").? > std.mem.indexOf(u8, said, "ctl: mod-hadal-entrance").?);
    try std.testing.expect(recorder.noted("Live audio went back in 4"));
    try player.expectBeta();
}

test "live audio that went in while the ctl menus were open isn't offered again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try @import("items.zig").writeSampleSource(std.testing.io, world.tmp.dir, "ZZZPSTools/sources/battlestats-0.1.x-99b9293b9595");
    var player: Player = try .init(world);
    world.system.moments = &.{player.at(8_000, Player.check)};
    world.system.keys = &.{.{ .at = 9_000, .key = 'c' }};
    world.ctl.slow = .{ .system = &world.system, .ms = 15_000 };
    var recorder: Recorder = .init(allocator, &.{
        .{ .choose = 4 }, .{ .choose = 1 }, .{ .text = "1" }, // Deadly Assault Trials 2, first zone
        .{ .choose = 6 }, // Done
    });
    try world.run(&recorder, no_questions);
    try std.testing.expectEqual(@as(usize, 2), times(&recorder, "  a  Turn live audio off or on"));
    try std.testing.expectEqual(@as(usize, 1), times(&recorder, "  v  Put the live audio in now."));
    try std.testing.expectEqual(@as(usize, 1), times(&recorder, "success: Live audio is in. Enter the game."));
    try std.testing.expect(recorder.noted("Live audio went in 11 s after the start."));
    try player.expectBeta();
}

test "the report goes in, waiting, in through a kick" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var player: Player = try .init(world);
    world.system.audio_open = &.{ .{ .from = 15_000, .to = 30_000 }, .{ .from = 40_000, .to = 60_000 } };
    world.system.moments = &.{ player.at(8_000, Player.check), player.at(31_800, Player.check) };
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    // The last waiting: the game let go of its audio as it closed.
    try std.testing.expectEqualSlices(RunState.Live, &.{ .no, .planned, .waiting, .in, .waiting, .in, .waiting, .no }, try liveTrail(allocator, &recorder));
    try player.expectBeta();
}

/// `recorder`'s `language` states, each change once; "" for none.
fn languageTrail(allocator: std.mem.Allocator, recorder: *Recorder) ![]const []const u8 {
    var trail: std.ArrayList([]const u8) = .empty;
    for (recorder.states.items) |*reported| {
        const name = if (reported.language) |*language| language.text() else "";
        if (trail.items.len == 0 or !std.mem.eql(u8, trail.items[trail.items.len - 1], name)) try trail.append(allocator, name);
    }
    return trail.items;
}

fn expectLanguageTrail(allocator: std.mem.Allocator, expected: []const []const u8, recorder: *Recorder) !void {
    const trail = try languageTrail(allocator, recorder);
    try std.testing.expectEqual(expected.len, trail.len);
    for (expected, trail) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "a voice language added in the game is said, and reported until live audio is back in" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var player: Player = try .init(world);
    world.system.audio_open = &.{ .{ .from = 15_000, .to = 30_000 }, .{ .from = 40_000, .to = 55_000 } };
    world.system.moments = &.{
        player.at(7_000, Player.hasChinese),
        player.at(8_000, Player.check),
        player.at(20_000, Player.addsEnglish),
        player.at(25_000, Player.addsJapanese),
        player.at(31_800, Player.check),
    };
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try std.testing.expectEqual(@as(usize, 1), times(&recorder, "info: You added English voices. They're silent until the game has the rest of them: kick yourself (k), let the game download the rest on the title screen (once, 1 to 2 GB), and log in when live audio is back in.\n"));
    try std.testing.expectEqual(@as(usize, 1), times(&recorder, "info: You added Japanese voices. They're silent until the game has the rest of them: "));
    try std.testing.expectEqual(@as(usize, 2), times(&recorder, "You added "));
    try expectLanguageTrail(allocator, &.{ "", "English", "Japanese", "" }, &recorder);
    // Through the kick, until live audio is in again: not only until the servers stop.
    var was: RunState = .{};
    for (recorder.states.items) |reported| {
        if (was.language != null and reported.language == null) {
            try std.testing.expectEqual(RunState.Phase.running, reported.phase);
            try std.testing.expectEqual(RunState.Live.waiting, was.live);
            try std.testing.expectEqual(RunState.Live.in, reported.live);
        }
        was = reported;
    }
    try player.expectBeta();
}

test "an added voice language isn't reported any more once nothing brings it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    // The game closes; the servers are stopped (the question still has it); and live audio is turned off after a kick.
    for ([_]?u8{ null, 'q', 'a' }) |key| {
        const world = try World.init(allocator, &.{1});
        defer world.deinit();
        var player: Player = try .init(world);
        world.system.audio_open = &.{.{ .from = 15_000, .to = 30_000 }};
        world.system.moments = &.{ player.at(7_000, Player.hasChinese), player.at(8_000, Player.check), player.at(20_000, Player.addsEnglish) };
        if (key) |pressed| world.system.keys = try allocator.dupe(testing.FakeSystem.Key, &.{.{ .at = if (pressed == 'q') 25_000 else 31_000, .key = pressed }});
        var recorder: Recorder = .init(allocator, if (key == 'q') &.{.{ .yes_no = true }} else &.{}); // Stop anyway?
        try world.run(&recorder, no_questions);
        try std.testing.expect(recorder.finished());
        try expectLanguageTrail(allocator, &.{ "", "English", "" }, &recorder);
        var asked = false;
        for (recorder.states.items) |reported| {
            if (reported.phase == .confirm_stop) {
                asked = true;
                try std.testing.expect(reported.language != null);
            }
            if (reported.phase == .stopping or reported.phase == .stopped) try std.testing.expect(reported.language == null);
            if (reported.phase == .running and !reported.game) try std.testing.expect(reported.language == null);
        }
        try std.testing.expectEqual(key == 'q', asked);
        if (key == 'a') {
            const off_while_running = for (recorder.states.items) |reported| {
                if (reported.live_on == false and reported.game and reported.phase == .running) break reported.language == null;
            } else false;
            try std.testing.expect(off_while_running);
        }
    }
}

test "a with the notice of an added voice language up leaves it, until a kick brings live audio back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var player: Player = try .init(world);
    world.system.audio_open = &.{ .{ .from = 15_000, .to = 30_000 }, .{ .from = 40_000, .to = 55_000 } };
    world.system.moments = &.{
        player.at(7_000, Player.hasChinese),
        player.at(8_000, Player.check),
        player.at(20_000, Player.addsEnglish),
        player.at(31_800, Player.check),
        player.at(41_000, Player.look),
    };
    world.system.keys = &.{.{ .at = 25_000, .key = 'a' }};
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try std.testing.expect(recorder.saw("info: Live audio is off from the next start."));
    try expectLanguageTrail(allocator, &.{ "", "English", "" }, &recorder);
    var was: RunState = .{};
    var after_a: std.ArrayList(RunState.Live) = .empty;
    for (recorder.states.items) |reported| {
        if (reported.live_on == false and reported.language != null) try after_a.append(allocator, reported.live);
        if (was.language != null and reported.language == null) try std.testing.expectEqual(RunState.Live.in, reported.live);
        was = reported;
    }
    // Still in, and out for the kick.
    try std.testing.expectEqualSlices(RunState.Live, &.{ .in, .waiting }, after_a.items);
    try std.testing.expectEqual(@as(usize, 1), times(&recorder, "success: Live audio is back in. Log in to keep playing.\n"));
    try player.expectSeen(&.{"live sfx"});
    try player.expectBeta();
}

/// `recorder`'s notices for Play's banner, each change once: "added <name>", "replaced <name>",
/// or "" for none. Never both at once.
fn noticeTrail(allocator: std.mem.Allocator, recorder: *Recorder) ![]const []const u8 {
    var trail: std.ArrayList([]const u8) = .empty;
    for (recorder.states.items) |*reported| {
        try std.testing.expect(reported.language == null or reported.replaced == null);
        const notice = if (reported.language) |*language|
            try std.fmt.allocPrint(allocator, "added {s}", .{language.text()})
        else if (reported.replaced) |*replaced|
            try std.fmt.allocPrint(allocator, "replaced {s}", .{replaced.text()})
        else
            "";
        if (trail.items.len == 0 or !std.mem.eql(u8, trail.items[trail.items.len - 1], notice)) try trail.append(allocator, notice);
    }
    return trail.items;
}

test "voices switched in the game are said, and reported in place of an added language until live audio is back in" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    // English added first, then Japanese switched to in the game; and the other way round.
    for ([_]bool{ true, false }) |added_first| {
        const world = try World.init(allocator, &.{1});
        defer world.deinit();
        var player: Player = try .init(world);
        try player.withJapanese();
        world.system.audio_open = &.{ .{ .from = 15_000, .to = 30_000 }, .{ .from = 40_000, .to = 55_000 } };
        const moments = [_]testing.FakeSystem.Moment{
            player.at(7_000, Player.hasJapanese),
            player.at(8_000, Player.check),
            player.at(18_000, Player.addsEnglishToJapanese),
            player.at(21_000, Player.switchesToJapanese),
            player.at(23_000, Player.addsEnglishToJapanese),
            player.at(31_800, Player.check),
        };
        const switched_first = [_]testing.FakeSystem.Moment{
            player.at(7_000, Player.hasJapanese),
            player.at(8_000, Player.check),
            player.at(18_000, Player.switchesToJapanese),
            player.at(20_000, Player.hasJapanese),
            player.at(23_000, Player.addsEnglishToJapanese),
            player.at(31_800, Player.check),
        };
        world.system.moments = if (added_first) &moments else &switched_first;
        var recorder: Recorder = .init(allocator, &.{});
        try world.run(&recorder, no_questions);
        try std.testing.expectEqual(@as(usize, 1), times(&recorder, "info: The game put its own Japanese voices over live audio's, because the voice language was switched in the game, so they're silent until a kick: kick yourself (k), and log in when live audio is back in. Switching on the title screen needs no kick.\n"));
        try std.testing.expectEqual(@as(usize, 1), times(&recorder, "The game put its own "));
        try std.testing.expectEqual(@as(usize, 1), times(&recorder, "info: You added English voices. "));
        const trail = try noticeTrail(allocator, &recorder);
        const want: []const []const u8 = if (added_first) &.{ "", "added English", "replaced Japanese", "" } else &.{ "", "replaced Japanese", "added English", "" };
        try std.testing.expectEqual(want.len, trail.len);
        for (want, trail) |one, got| try std.testing.expectEqualStrings(one, got);
        // Through the kick, until live audio is in again.
        var was: RunState = .{};
        for (recorder.states.items) |reported| {
            if ((was.language != null or was.replaced != null) and reported.language == null and reported.replaced == null) {
                try std.testing.expectEqual(RunState.Phase.running, reported.phase);
                try std.testing.expectEqual(RunState.Live.waiting, was.live);
                try std.testing.expectEqual(RunState.Live.in, reported.live);
            }
            was = reported;
        }
        try player.expectBeta();
    }
}

test "voices switched in the game aren't reported once the servers stop" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var player: Player = try .init(world);
    try player.withJapanese();
    world.system.audio_open = &.{.{ .from = 15_000, .to = 60_000 }};
    world.system.moments = &.{
        player.at(7_000, Player.hasJapanese),
        player.at(8_000, Player.check),
        player.at(18_000, Player.switchesToJapanese),
        player.at(20_000, Player.hasJapanese),
    };
    world.system.keys = &.{.{ .at = 25_000, .key = 'q' }};
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }}); // Stop anyway?
    try world.run(&recorder, no_questions);
    try std.testing.expect(recorder.finished());
    const trail = try noticeTrail(allocator, &recorder);
    try std.testing.expectEqual(@as(usize, 3), trail.len);
    try std.testing.expectEqualStrings("replaced Japanese", trail[1]);
    for (recorder.states.items) |reported| {
        if (reported.phase == .confirm_stop) try std.testing.expect(reported.replaced != null);
        if (reported.phase == .stopping or reported.phase == .stopped) try std.testing.expect(reported.replaced == null);
    }
}

test "what to do next isn't said once the session ends" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    // A kick keeps `run` busy while live audio goes in, English is added, and live audio comes out
    // and goes back in. The game has closed by then, or the servers are to stop.
    for ([_]bool{ true, false }) |closes| {
        const world = try World.init(allocator, &.{1});
        defer world.deinit();
        var player: Player = try .init(world);
        var recorder: Recorder = .init(allocator, &.{});
        player.recorder = &recorder;
        world.system.game_closes_after = if (closes) 36_000 else 60_000;
        world.system.audio_open = &.{.{ .from = 15_000, .to = 30_000 }};
        const moments = [_]testing.FakeSystem.Moment{
            player.at(7_000, Player.hasChinese),
            player.at(8_000, Player.check),
            player.at(20_000, Player.addsEnglish),
            player.at(31_800, Player.check),
            player.at(36_000, Player.asksStop),
        };
        world.system.moments = if (closes) moments[0..4] else &moments;
        recorder.kick_at = "running";
        recorder.kick_text = "666";
        world.ctl.slow = .{ .system = &world.system, .ms = 32_000 };
        try world.run(&recorder, no_questions);
        try std.testing.expectEqual(closes, recorder.saw("info: The game has closed.\n"));
        try std.testing.expect(!recorder.saw("You added "));
        try std.testing.expect(!recorder.saw("Live audio is in"));
        try std.testing.expect(!recorder.saw("Live audio is back in"));
        // The log has it all the same, and what's live's is known to be in.
        try std.testing.expect(recorder.noted("Live audio went in 11 s after the start.\n"));
        try std.testing.expect(recorder.noted("Live audio came out for the game's check in "));
        try std.testing.expect(recorder.noted("Live audio went back in 4"));
        try player.expectBeta();
    }
}

test "q during a kick leaves the beta's audio behind it" {
    // Before and after the watch has seen the game let go of its audio.
    for ([_]i64{ 30_010, 30_200 }, [_]bool{ true, false }) |q_at, waits| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const world = try World.init(allocator, &.{1});
        defer world.deinit();
        var player: Player = try .init(world);
        world.system.audio_open = &.{.{ .from = 15_000, .to = 30_000 }};
        world.system.game_closes_after = 50_000;
        // The check after the kick: nothing goes in any more.
        world.system.moments = &.{ player.at(8_000, Player.check), player.at(31_800, Player.check), player.at(45_000, Player.look) };
        world.system.keys = &.{.{ .at = q_at, .key = 'q' }};
        var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }}); // Stop anyway?
        try world.run(&recorder, no_questions);
        try std.testing.expect(recorder.finished());
        try std.testing.expectEqual(waits, recorder.saw("Waiting for the game to close"));
        try std.testing.expect(!recorder.saw("is back in"));
        try player.expectBeta();
        // Out already, run doesn't wait for the game, so it ends long before 45 s.
        try player.expectSeen(if (waits) &.{"live sfx"} else &.{});
        try std.testing.expectEqual(RunState.Live.no, recorder.lastState().?.live);
    }
}

test "run failing with live audio in stops the watch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    // The servers end by themselves, and run waits for the game to close; or a kick fails while the game runs.
    for ([_]bool{ true, false }) |servers_end| {
        const world = try World.init(allocator, &.{1});
        defer world.deinit();
        var player: Player = try .init(world);
        world.system.audio_open = &.{.{ .from = 15_000, .to = 60_000 }};
        world.system.moments = &.{player.at(8_000, Player.check)};
        var recorder: Recorder = .init(allocator, &.{});
        if (servers_end) {
            world.system.helper_ends = .{ .after = 25_000, .code = serve.Ending.exitCode(.closed) };
            try std.testing.expectError(error.Reported, world.run(&recorder, no_questions));
            try player.expectBeta();
        } else {
            world.system.keys = &.{.{ .at = 20_000, .key = 'k' }};
            world.ctl.broken = true;
            try std.testing.expectError(error.SystemResources, world.run(&recorder, no_questions));
            try std.testing.expectEqualStrings("live sfx", try player.sfx());
            try std.testing.expect(recorder.saw(live_stays_in));
        }
        try std.testing.expectEqual(@as(usize, 1), times(&recorder, "success: Live audio is in. Enter the game."));
        try world.system.system().repeat(.{ .context = &player, .call = noCall }, 100);
        world.system.system().stopRepeat();
    }
}

fn noCall(_: *anyopaque) void {}

test "logging in before live audio could go in is said once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const not_in = "warning: Live audio didn't go in, because you logged in before it could. It goes in after the next kick or restart.\n";
    const not_back = "warning: Live audio isn't back in yet, because you logged in before it could go in. It goes in after the next kick or restart.\n";
    // At the first login, and it goes in after the next kick.
    {
        const world = try World.init(allocator, &.{1});
        defer world.deinit();
        var player: Player = try .init(world);
        world.system.audio_open = &.{ .{ .from = 9_000, .to = 30_000 }, .{ .from = 40_000, .to = 55_000 } };
        world.system.moments = &.{ player.at(8_000, Player.check), player.at(29_000, Player.look), player.at(31_800, Player.check), player.at(41_000, Player.look) };
        var recorder: Recorder = .init(allocator, &.{});
        try world.run(&recorder, no_questions);
        try std.testing.expectEqual(@as(usize, 1), times(&recorder, not_in));
        try std.testing.expect(!recorder.saw(not_back));
        try std.testing.expectEqual(@as(usize, 1), times(&recorder, "success: Live audio is in. Enter the game."));
        try player.expectSeen(&.{ "beta sfx", "live sfx" });
        try player.expectBeta();
    }
    // After a kick.
    {
        const world = try World.init(allocator, &.{1});
        defer world.deinit();
        var player: Player = try .init(world);
        world.system.audio_open = &.{ .{ .from = 15_000, .to = 30_000 }, .{ .from = 33_000, .to = 55_000 } };
        world.system.moments = &.{ player.at(8_000, Player.check), player.at(31_800, Player.check), player.at(50_000, Player.look) };
        var recorder: Recorder = .init(allocator, &.{});
        try world.run(&recorder, no_questions);
        try std.testing.expectEqual(@as(usize, 1), times(&recorder, not_back));
        try std.testing.expect(!recorder.saw(not_in));
        try std.testing.expect(!recorder.saw("is back in."));
        try player.expectSeen(&.{"beta sfx"});
        try player.expectBeta();
    }
}

test "v while the game has its audio open changes nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var player: Player = try .init(world);
    world.system.audio_open = &.{.{ .from = 9_000, .to = 60_000 }};
    world.system.moments = &.{player.at(50_000, Player.look)};
    world.system.keys = &.{.{ .at = 12_000, .key = 'v' }};
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try std.testing.expectEqual(@as(usize, 1), times(&recorder, "info: The game has its audio open, so live audio can't go in now. It goes in after the next kick or restart.\n"));
    try std.testing.expect(!recorder.saw("Live audio is in"));
    try player.expectSeen(&.{"beta sfx"});
    try player.expectBeta();
}

test "v between a kick and the game's check waits for it, and v with live audio in says nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var player: Player = try .init(world);
    world.system.audio_open = &.{ .{ .from = 15_000, .to = 30_000 }, .{ .from = 40_000, .to = 55_000 } };
    world.system.moments = &.{
        player.at(8_000, Player.check),
        // The first of the v's comes while this file is still live's.
        player.at(29_000, Player.hold),
        player.at(30_800, Player.letGo),
        player.at(31_800, Player.check),
        player.at(41_000, Player.look),
    };
    world.system.keys = &.{ .{ .at = 20_000, .key = 'v' }, .{ .at = 30_600, .key = 'v' }, .{ .at = 31_500, .key = 'v' } };
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try std.testing.expectEqual(@as(usize, 2), times(&recorder, "info: The game is about to check its files, so live audio can't go in yet. It goes in after the check.\n"));
    try std.testing.expect(!recorder.saw("The game has its audio open"));
    try std.testing.expectEqual(@as(usize, 1), times(&recorder, "Live audio is back in."));
    try player.expectSeen(&.{"live sfx"});
    try player.expectBeta();
}

test "without live audio there's no watch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    // Never set up, and set up but off.
    for ([_]bool{ false, true }) |set_up| {
        const world = try World.init(allocator, &.{1});
        defer world.deinit();
        if (set_up) {
            _ = try withLiveAudio(world);
            var current = try world.state();
            current.live_audio.?.on = false;
            try world.saveState(current);
        }
        world.system.keys = &.{.{ .at = 10_000, .key = 'v' }};
        var recorder: Recorder = .init(allocator, &.{});
        try world.run(&recorder, no_questions);
        try std.testing.expect(recorder.saw("The game is running."));
        // `repeat` was never called, and nobody was asked who has a file open.
        try std.testing.expectEqual(@as(i64, 0), world.system.job_ms);
        try std.testing.expectEqualStrings("", world.system.looked_at);
        try std.testing.expect(!recorder.noted("ive audio"));
    }
}

test "a once the game is running keeps live audio out, and later only for the next start" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    // Still out: it doesn't go in this time, whatever the game has just done.
    {
        const world = try World.init(allocator, &.{1});
        defer world.deinit();
        var player: Player = try .init(world);
        // Logged in too early, 100 ms before a: that isn't worth saying any more.
        world.system.audio_open = &.{.{ .from = 9_500, .to = 20_000 }};
        world.system.moments = &.{ player.at(8_000, Player.check), player.at(21_800, Player.check), player.at(50_000, Player.look) };
        world.system.keys = &.{ .{ .at = 9_600, .key = 'a' }, .{ .at = 40_000, .key = 'v' } };
        var recorder: Recorder = .init(allocator, &.{});
        try world.run(&recorder, no_questions);
        try std.testing.expect(recorder.saw("info: Live audio is off; it won't go in this time."));
        try std.testing.expect(!recorder.saw("It goes in after"));
        try player.expectSeen(&.{"beta sfx"});
        try std.testing.expectEqualSlices(RunState.Live, &.{ .no, .planned, .waiting, .no }, try liveTrail(allocator, &recorder));
        try player.expectBeta();
    }
    // In: a kick still brings it back.
    {
        const world = try World.init(allocator, &.{1});
        defer world.deinit();
        var player: Player = try .init(world);
        world.system.audio_open = &.{ .{ .from = 15_000, .to = 30_000 }, .{ .from = 40_000, .to = 55_000 } };
        world.system.moments = &.{ player.at(8_000, Player.check), player.at(31_800, Player.check), player.at(41_000, Player.look) };
        world.system.keys = &.{.{ .at = 20_000, .key = 'a' }};
        var recorder: Recorder = .init(allocator, &.{});
        try world.run(&recorder, no_questions);
        try std.testing.expect(recorder.saw("info: Live audio is off from the next start."));
        try std.testing.expect(recorder.saw("success: Live audio is back in."));
        try player.expectSeen(&.{"live sfx"});
        try player.expectBeta();
    }
}

test "files that can't be put back in time are said, and go back when the game has closed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var player: Player = try .init(world);
    world.system.audio_open = &.{.{ .from = 15_000, .to = 30_000 }};
    world.system.moments = &.{ player.at(8_000, Player.check), player.at(29_000, Player.hold), player.at(40_000, Player.letGo) };
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try std.testing.expectEqual(@as(usize, 1), times(&recorder, "warning: Some of the beta's own audio couldn't be put back in time (1 file), so the game may download it.\n"));
    try std.testing.expect(recorder.noted("Not put back in time: StreamingAssets\\Windows\\Full\\SoundBank_SFX_0.pck\n"));
    // Some of live's is still in, so that's what the report says until it's out.
    try std.testing.expectEqualSlices(RunState.Live, &.{ .no, .planned, .waiting, .in, .no }, try liveTrail(allocator, &recorder));
    try player.expectBeta();
}

test "a while some of live's files couldn't be put back counts from the next start" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var player: Player = try .init(world);
    world.system.audio_open = &.{.{ .from = 15_000, .to = 30_000 }};
    world.system.moments = &.{ player.at(8_000, Player.check), player.at(29_000, Player.hold), player.at(40_000, Player.letGo), player.at(41_800, Player.check) };
    world.system.keys = &.{.{ .at = 37_000, .key = 'a' }};
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try std.testing.expect(recorder.saw("couldn't be put back in time"));
    try std.testing.expect(recorder.saw("info: Live audio is off from the next start."));
    // So it still comes back after the check.
    try std.testing.expect(recorder.saw("success: Live audio is back in."));
    try player.expectBeta();
}

test "files that stay the beta's are named the second time too" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var player: Player = try .init(world);
    world.system.audio_open = &.{.{ .from = 15_000, .to = 30_000 }};
    world.system.moments = &.{
        player.at(8_000, Player.check),
        player.at(31_700, Player.hold),
        player.at(31_800, Player.check),
        player.at(40_000, Player.letGo),
    };
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try std.testing.expect(recorder.saw("success: Live audio is in. Enter the game.\n"));
    try std.testing.expectEqual(@as(usize, 1), times(&recorder, "success: Live audio is back in, except 1 file that couldn't be swapped (ZZZPSTools.log names it); it stays the beta's. Log in to keep playing.\n"));
    try std.testing.expect(recorder.noted("Stayed the beta's: StreamingAssets\\Windows\\Full\\SoundBank_SFX_0.pck: "));
    try player.expectBeta();
}

test "one file or two that couldn't be swapped, put back in time or put back at the end are counted right" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    // Held before the first swap: live audio goes in without them.
    {
        const world = try World.init(allocator, &.{1});
        defer world.deinit();
        var player: Player = try .init(world);
        world.system.audio_open = &.{.{ .from = 15_000, .to = 30_000 }};
        world.system.moments = &.{ player.at(8_000, Player.check), player.at(8_100, Player.hold), player.at(40_000, Player.letGo) };
        var recorder: Recorder = .init(allocator, &.{});
        try world.run(&recorder, no_questions);
        try std.testing.expectEqual(@as(usize, 1), times(&recorder, "success: Live audio is in, except 1 file that couldn't be swapped (ZZZPSTools.log names it); it stays the beta's.\n"));
    }
    {
        const world = try World.init(allocator, &.{1});
        defer world.deinit();
        var player: Player = try .initWithVo(world);
        world.system.audio_open = &.{.{ .from = 15_000, .to = 30_000 }};
        world.system.moments = &.{ player.at(8_000, Player.check), player.at(8_100, Player.holdBoth), player.at(40_000, Player.letGoBoth) };
        var recorder: Recorder = .init(allocator, &.{});
        try world.run(&recorder, no_questions);
        try std.testing.expectEqual(@as(usize, 1), times(&recorder, "success: Live audio is in, except 2 files that couldn't be swapped (ZZZPSTools.log names them); those stay the beta's.\n"));
    }
    // Held when the game's check takes live audio out: left, and put back when it lets go.
    {
        const world = try World.init(allocator, &.{1});
        defer world.deinit();
        var player: Player = try .initWithVo(world);
        world.system.audio_open = &.{.{ .from = 15_000, .to = 30_000 }};
        world.system.moments = &.{ player.at(8_000, Player.check), player.at(29_000, Player.holdBoth), player.at(40_000, Player.letGoBoth) };
        var recorder: Recorder = .init(allocator, &.{});
        try world.run(&recorder, no_questions);
        try std.testing.expectEqual(@as(usize, 1), times(&recorder, "warning: Some of the beta's own audio couldn't be put back in time (2 files), so the game may download them.\n"));
    }
    // Still held when run ends.
    for ([_]bool{ false, true }) |both| {
        const world = try World.init(allocator, &.{1});
        defer world.deinit();
        var player: Player = if (both) try .initWithVo(world) else try .init(world);
        world.system.audio_open = &.{.{ .from = 15_000, .to = 30_000 }};
        world.system.moments = &.{ player.at(8_000, Player.check), player.at(29_000, if (both) Player.holdBoth else Player.hold) };
        var recorder: Recorder = .init(allocator, &.{});
        try world.run(&recorder, no_questions);
        if (both) {
            try std.testing.expectEqual(@as(usize, 1), times(&recorder, "warning: Some of the beta's own audio couldn't be put back (2 files). The next ZZZPSTools command puts it back.\n"));
            try Player.letGoBoth(&player);
        } else {
            try std.testing.expectEqual(@as(usize, 1), times(&recorder, "warning: Some of the beta's own audio couldn't be put back (1 file). The next ZZZPSTools command puts it back.\n"));
            try Player.letGo(&player);
        }
    }
}

test "after a, a login too early or a v that finds the audio open says the next kick only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var player: Player = try .init(world);
    world.system.audio_open = &.{ .{ .from = 15_000, .to = 30_000 }, .{ .from = 33_000, .to = 55_000 } };
    world.system.moments = &.{ player.at(8_000, Player.check), player.at(31_800, Player.check), player.at(50_000, Player.look) };
    world.system.keys = &.{ .{ .at = 20_000, .key = 'a' }, .{ .at = 45_000, .key = 'v' } };
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try std.testing.expectEqual(@as(usize, 1), times(&recorder, "warning: Live audio isn't back in yet, because you logged in before it could go in. It goes in after the next kick.\n"));
    try std.testing.expectEqual(@as(usize, 1), times(&recorder, "info: The game has its audio open, so live audio can't go in now. It goes in after the next kick.\n"));
    try std.testing.expect(!recorder.saw("next kick or restart"));
}

test "what doesn't match the beta's lists is said once at the end, with live audio out already" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const mismatch = "warning: Some of the beta's own audio files don't match its file list (Windows\\Full\\SoundBank_SFX_0.pck); the game downloads them itself at the login screen.\n";
    // The game closes; q during the kick; the servers end by themselves during it.
    for ([_]enum { closes, q, servers_end }{ .closes, .q, .servers_end }) |ends| {
        const world = try World.init(allocator, &.{1});
        defer world.deinit();
        var player: Player = try .init(world);
        world.system.audio_open = &.{.{ .from = 15_000, .to = 30_000 }};
        world.system.moments = &.{ player.at(8_000, Player.check), player.at(20_000, Player.changeList) };
        var recorder: Recorder = .init(allocator, if (ends == .q) &.{.{ .yes_no = true }} else &.{}); // Stop anyway?
        switch (ends) {
            .closes => {},
            .q => world.system.keys = &.{.{ .at = 35_000, .key = 'q' }},
            .servers_end => world.system.helper_ends = .{ .after = 35_000, .code = serve.Ending.exitCode(.closed) },
        }
        if (ends == .servers_end) {
            try std.testing.expectError(error.Reported, world.run(&recorder, no_questions));
        } else try world.run(&recorder, no_questions);
        try std.testing.expectEqual(@as(usize, 1), times(&recorder, mismatch));
        try std.testing.expect(!recorder.saw("Waiting for the game to close"));
        try player.expectBeta();
    }
}

test "live audio that can't go in is said once, and the session goes on without it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var player: Player = try .init(world);
    world.system.moments = &.{ player.at(8_000, Player.check), player.at(8_100, spoilStore) };
    world.system.keys = &.{.{ .at = 20_000, .key = 'v' }};
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try std.testing.expectEqual(@as(usize, 1), times(&recorder, "warning: The live audio couldn't go in.\n"));
    try std.testing.expectEqualSlices(RunState.Live, &.{ .no, .planned, .waiting, .no }, try liveTrail(allocator, &recorder));
    // From then on, not only once the game has closed.
    const no_more = for (recorder.states.items) |reported| {
        if (reported.phase == .running and reported.game and reported.live == .no) break true;
    } else false;
    try std.testing.expect(no_more);
    try std.testing.expectEqualStrings("beta sfx", try player.sfx());
    try std.testing.expect(world.system.job == null);
}

/// A moment: the live-audio folder is a file, so nothing can go in.
fn spoilStore(context: *anyopaque) anyerror!void {
    const player = Player.from(context);
    try std.Io.Dir.cwd().deleteTree(std.testing.io, player.p.store);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = player.p.store, .data = "not a folder" });
}

test "a watch that can't start skips live audio" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var player: Player = try .init(world);
    world.system.moments = &.{player.at(8_000, Player.check)};
    world.system.keys = &.{.{ .at = 20_000, .key = 'v' }};
    // Something is repeated already, so the watch can't be.
    world.system.job = .{ .context = &player, .call = noCall };
    world.system.job_ms = 100;
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try std.testing.expect(recorder.saw("success: The game is running.\nwarning: Live audio is skipped this time.\n"));
    try std.testing.expect(recorder.noted("error behind that message: AlreadyRepeating"));
    try std.testing.expect(!recorder.saw("Live audio is in"));
    try std.testing.expectEqualSlices(RunState.Live, &.{ .no, .planned, .no }, try liveTrail(allocator, &recorder));
    try std.testing.expectEqualStrings("beta sfx", try player.sfx());
    // That other job is left alone.
    try std.testing.expect(world.system.job != null);
}

test "live audio's stage follows the swap" {
    const off: Live = .{ .set_up = true };
    const planned: Live = .{ .set_up = true, .on = true, .planned = true };
    const swapped: Live = .{ .set_up = true, .on = true, .planned = true, .swapped = true };
    const Case = struct { live: Live, phase: RunState.Phase, game_running: bool = false, putting_back: bool = false, stage: RunState.Live };
    const cases = [_]Case{
        .{ .live = off, .phase = .running, .game_running = true, .stage = .no },
        .{ .live = planned, .phase = .starting, .stage = .planned },
        .{ .live = planned, .phase = .running, .game_running = true, .stage = .waiting },
        .{ .live = planned, .phase = .running, .stage = .planned },
        .{ .live = planned, .phase = .confirm_stop, .game_running = true, .stage = .planned },
        .{ .live = planned, .phase = .stopping, .game_running = true, .stage = .no },
        .{ .live = swapped, .phase = .stopped, .stage = .in },
        .{ .live = swapped, .phase = .stopped, .game_running = true, .putting_back = true, .stage = .coming_out },
        .{ .live = planned, .phase = .stopped, .stage = .no },
    };
    for (cases) |case| try std.testing.expectEqual(case.stage, liveStage(case.live, case.phase, case.game_running, case.putting_back));
}

test "run reports each stage as it starts, plays and stops" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{ 1, 2 });
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try std.testing.expectEqualStrings("starting checking\nstarting filing\nstarting servers\nstarting game\nrunning\nstopping\nstopped\n", recorder.stages.written());
    const first = recorder.states.items[0];
    try std.testing.expectEqual(@as(?i64, null), first.since);
    try std.testing.expectEqual(@as(?bool, null), first.live_on);
    const last = recorder.lastState().?;
    try std.testing.expectEqual(@as(?bool, true), last.saved);
    try std.testing.expect(!last.game);
    try std.testing.expect(!last.logger);
    try std.testing.expectEqual(RunState.Live.no, last.live);
    // When the servers got ready, a second or two after the fake clock's start.
    try std.testing.expect(last.since.? >= world.system.unix_now and last.since.? <= world.system.unix_now + 5);
}

test "on Upstream there's no filing step" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try world.onUpstream();
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try std.testing.expectEqualStrings("starting checking\nstarting servers\nstarting game\nrunning\nstopping\nstopped\n", recorder.stages.written());
}

test "q while the game runs reports the question, and running again after No" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    world.system.game_closes_after = null;
    world.system.keys = &.{ .{ .at = 10_000, .key = 'q' }, .{ .at = 12_000, .key = 'q' } };
    var recorder: Recorder = .init(allocator, &.{
        .{ .yes_no = false }, // The game is still running. Stop anyway? No.
        .{ .yes_no = true }, // Yes.
    });
    try world.run(&recorder, no_questions);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.staged("running\nconfirm_stop\nrunning\nconfirm_stop\nstopping\nstopped\n"));
    const last = recorder.lastState().?;
    try std.testing.expect(last.game);
    try std.testing.expectEqual(@as(?bool, true), last.saved);
}

test "a kept logger is reported from the check on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try world.keepLogger("a");
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try std.testing.expect(recorder.staged("stopped\n"));
    try std.testing.expect(!recorder.states.items[0].logger);
    for (recorder.states.items[1..]) |reported| try std.testing.expect(reported.logger);

    const plain = try World.init(allocator, &.{1});
    defer plain.deinit();
    var without: Recorder = .init(allocator, &.{});
    try plain.run(&without, no_questions);
    try std.testing.expect(without.staged("stopped\n"));
    for (without.states.items) |reported| try std.testing.expect(!reported.logger);
}

test "live audio's stages are reported as it goes in and out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const fx = try withLiveAudio(world);
    try checkDone(world, fx.p);
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try std.testing.expect(recorder.saw("success: Live audio is in. Enter the game."));
    var trail: std.ArrayList(RunState.Live) = .empty;
    for (recorder.states.items) |reported| {
        if (trail.items.len == 0 or trail.items[trail.items.len - 1] != reported.live) try trail.append(allocator, reported.live);
    }
    try std.testing.expectEqualSlices(RunState.Live, &.{ .no, .planned, .waiting, .in, .no }, trail.items);
    for (recorder.states.items[1..]) |reported| try std.testing.expectEqual(@as(?bool, true), reported.live_on);
}

test "stopping with the game open reports live audio coming out until the game closes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const fx = try withLiveAudio(world);
    try checkDone(world, fx.p);
    world.system.game_closes_after = 40_000;
    world.system.keys = &.{.{ .at = 20_000, .key = 'q' }};
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }}); // Stop anyway?
    try world.run(&recorder, no_questions);
    try std.testing.expect(recorder.finished());
    var coming_out = false;
    for (recorder.states.items) |reported| {
        if (reported.phase == .stopped and reported.live == .coming_out and reported.game) coming_out = true;
    }
    try std.testing.expect(coming_out);
    const last = recorder.lastState().?;
    try std.testing.expectEqual(RunState.Live.no, last.live);
    try std.testing.expect(!last.game);
}

test "a turns live audio off in the report" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    _ = try withLiveAudio(world);
    world.system.keys = &.{.{ .at = 6_000, .key = 'a' }};
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try std.testing.expect(recorder.saw("info: Live audio is off; it won't go in this time."));
    var off: ?usize = null;
    for (recorder.states.items, 0..) |reported, i| {
        if (off == null and std.meta.eql(reported.live_on, @as(?bool, false))) off = i;
    }
    const from = off orelse return error.NeverOff;
    // Before a, on and going in; from a on, off and not going in.
    try std.testing.expectEqual(RunState.Live.planned, recorder.states.items[from - 1].live);
    for (recorder.states.items[from..]) |reported| {
        try std.testing.expectEqual(@as(?bool, false), reported.live_on);
        try std.testing.expectEqual(RunState.Live.no, reported.live);
    }
}

test "a game that never starts ends stopped, with nothing to save" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    world.system.game_starts_after = null;
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, world.run(&recorder, no_questions));
    try std.testing.expect(std.mem.endsWith(u8, recorder.stages.written(), "starting game\nstopping\nstopped\n"));
    try std.testing.expectEqual(@as(?bool, null), recorder.lastState().?.saved);
}

test "servers stopped from their own window end stopped, not saved" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    world.system.helper_ends = .{ .after = 20_000, .code = serve.Ending.exitCode(.closed) };
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, world.run(&recorder, .{ .console = true, .logs = false }));
    try std.testing.expect(std.mem.endsWith(u8, recorder.stages.written(), "running\nstopped\n"));
    try std.testing.expectEqual(@as(?bool, false), recorder.lastState().?.saved);
}

test "a failure while playing ends stopped and not saved" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    world.system.keys = &.{.{ .at = 10_000, .key = 'k' }};
    world.ctl.broken = true;
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.SystemResources, world.run(&recorder, no_questions));
    try std.testing.expect(recorder.staged("running\nstopping\nstopped\n"));
    const last = recorder.lastState().?;
    try std.testing.expectEqual(RunState.Phase.stopped, last.phase);
    try std.testing.expectEqual(@as(?bool, false), last.saved);
}

test "only changes are reported" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    // Ten minutes of looks, one every 2 seconds.
    world.system.game_closes_after = 600_000;
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, no_questions);
    try std.testing.expect(recorder.staged("stopped\n"));
    const states = recorder.states.items;
    try std.testing.expect(states.len < 12);
    for (states[1..], states[0 .. states.len - 1]) |reported, before| try std.testing.expect(!std.meta.eql(reported, before));
}

test "nothing is reported when run doesn't get the lock" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/run.lock", .data = ".{ .command = .run, .pid = 900, .program = \"ZZZPSTools.exe\", .helper = 901 }" });
    world.system.others = &.{ .{ .pid = 900, .name = "ZZZPSTools.exe" }, .{ .pid = 901, .name = "ZZZPSTools.exe" } };
    var busy: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, world.run(&busy, .{}));
    try std.testing.expect(busy.saw("`ZZZPSTools run` is already active in another window."));
    try std.testing.expectEqual(@as(usize, 0), busy.states.items.len);
}

/// Live audio with the login check done, and keys for a whole session: `v`, `k`, and `q` twice.
fn wholeSession(world: *World) !void {
    const fx = try withLiveAudio(world);
    try checkDone(world, fx.p);
    world.system.game_closes_after = 40_000;
    world.system.keys = &.{
        .{ .at = 8_000, .key = 'v' },
        .{ .at = 10_000, .key = 'k' },
        .{ .at = 20_000, .key = 'q' },
        .{ .at = 25_000, .key = 'q' },
    };
}

/// What a recorder kept, with `world`'s temporary folder name as `<tmp>`.
fn tmpless(world: *World, kept: *std.Io.Writer.Allocating) ![]const u8 {
    return std.mem.replaceOwned(u8, world.allocator, kept.written(), &world.tmp.sub_path, "<tmp>");
}

/// A front end that took `run`'s state (`front`'s `told`) and the terminal (`terminal`'s
/// `plain`), in two worlds set up the same way: what each was told, asked and noted is the same.
fn expectSameAsTerminal(front: *World, told: *Recorder, terminal: *World, plain: *Recorder) !void {
    try std.testing.expect(told.states.items.len != 0);
    try std.testing.expectEqual(@as(usize, 0), plain.states.items.len);
    try std.testing.expectEqualStrings(try tmpless(terminal, &plain.log), try tmpless(front, &told.log));
    try std.testing.expectEqualStrings(try tmpless(terminal, &plain.questions), try tmpless(front, &told.questions));
    try std.testing.expectEqualStrings(try tmpless(terminal, &plain.notes), try tmpless(front, &told.notes));
    try std.testing.expect(told.finished());
    try std.testing.expect(plain.finished());
}

test "a front end that takes run's state hears exactly what the terminal hears" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const answers: []const zift.ScriptedPrompter.Answer = &.{
        .{ .text = "667" }, // UID to kick
        .{ .yes_no = false }, // The game is still running. Stop anyway? No.
        .{ .yes_no = true }, // Yes.
    };
    {
        const front = try World.init(allocator, &.{ 1, 2 });
        defer front.deinit();
        try wholeSession(front);
        var told: Recorder = .init(allocator, answers);
        try front.run(&told, no_questions);

        const terminal = try World.init(allocator, &.{ 1, 2 });
        defer terminal.deinit();
        try wholeSession(terminal);
        var plain: Recorder = .init(allocator, answers);
        var ctx = terminal.ctxFor(&plain, no_questions);
        ctx.events = plain.terminalEvents();
        try run(ctx);

        try expectSameAsTerminal(front, &told, terminal, &plain);
        // The session did what the keys asked.
        try std.testing.expect(plain.saw("success: Live audio is in. Enter the game."));
        try std.testing.expect(plain.saw("Kicked UID 667."));
        try std.testing.expect(plain.saw("Waiting for the game to close"));
    }
    // An error ending: the game never starts.
    {
        const front = try World.init(allocator, &.{ 1, 2 });
        defer front.deinit();
        front.system.game_starts_after = null;
        var told: Recorder = .init(allocator, &.{});
        try std.testing.expectError(error.Reported, front.run(&told, no_questions));

        const terminal = try World.init(allocator, &.{ 1, 2 });
        defer terminal.deinit();
        terminal.system.game_starts_after = null;
        var plain: Recorder = .init(allocator, &.{});
        var ctx = terminal.ctxFor(&plain, no_questions);
        ctx.events = plain.terminalEvents();
        try std.testing.expectError(error.Reported, run(ctx));

        try expectSameAsTerminal(front, &told, terminal, &plain);
        try std.testing.expect(plain.saw("The game didn't start within 60 seconds."));
    }
}

test "live audio put back after the game closed is reported at once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const fx = try withLiveAudio(world);
    // As `run` is when the game has closed at 60 s and the servers have stopped: the live audio
    // in, and the report saying so.
    try liveaudio.makeStore(allocator, io, fx.p);
    _ = try liveaudio.swapIn(allocator, io, fx.p);
    var recorder: Recorder = .init(allocator, &.{});
    const ctx = world.ctxFor(&recorder, no_questions);
    var live: Live = .{ .set_up = true, .on = true, .p = fx.p, .planned = true, .swapped = true };
    var shown: Shown = .{ .events = ctx.events, .live = &live };
    shown.stopped(true);
    try std.testing.expectEqual(RunState.Live.in, recorder.lastState().?.live);

    try endLive(ctx, &live, (try world.state()).game.?, true, &shown);
    try std.testing.expect(!recorder.saw("Waiting for the game to close"));
    try std.testing.expectEqualStrings("beta sfx", try readIn(allocator, fx.p.streaming, sfx_rel));
    // Reported by `endLive` itself, so before anything `run` does after it (the battle summaries).
    try std.testing.expectEqual(@as(usize, 2), recorder.states.items.len);
    const last = recorder.lastState().?;
    try std.testing.expectEqual(RunState.Phase.stopped, last.phase);
    try std.testing.expectEqual(RunState.Live.no, last.live);
}

test "a stop asked while checking ends run before the servers start" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    recorder.stop_at = "starting checking";
    try std.testing.expectError(error.Interrupted, world.run(&recorder, no_questions));
    try std.testing.expect(world.system.helper_started_at == null);
    try std.testing.expect(!recorder.saw("Starting the servers..."));
    try std.testing.expectEqualStrings("starting checking\nstopped\n", recorder.stages.written());
    try std.testing.expectEqual(@as(?bool, null), recorder.lastState().?.saved);
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "a stop asked while the servers start stops them at once, before the game" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    world.system.ready_after = 20_000;
    var recorder: Recorder = .init(allocator, &.{});
    recorder.stop_at = "starting servers";
    try std.testing.expectError(error.Interrupted, world.run(&recorder, no_questions));
    try std.testing.expect(!recorder.saw("The servers are ready."));
    try std.testing.expect(recorder.saw("success: The servers have stopped."));
    try std.testing.expect(world.system.launched_at == null);
    try std.testing.expectEqual(@as(usize, 0), world.ctl.commands.items.len);
    // At once: long before they would have been ready.
    try std.testing.expect(world.system.clock < 20_000);
    try std.testing.expect(std.mem.endsWith(u8, recorder.stages.written(), "starting servers\nstopping\nstopped\n"));
}

test "a stop asked while waiting for the game saves everyone and stops, with no question" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{ 1, 2 });
    defer world.deinit();
    world.system.game_starts_after = null;
    var recorder: Recorder = .init(allocator, &.{});
    recorder.stop_at = "starting game";
    try world.run(&recorder, no_questions);
    try std.testing.expect(world.system.launched_at != null);
    // Both accounts were kicked, so the server saved them.
    try std.testing.expectEqual(@as(usize, 2), world.ctl.commands.items.len);
    try std.testing.expectEqualStrings("kick-player 666", world.ctl.commands.items[0]);
    try std.testing.expectEqualStrings("kick-player 667", world.ctl.commands.items[1]);
    try std.testing.expect(!recorder.saw("The game didn't start"));
    try std.testing.expectEqualStrings("", recorder.questions.written());
    try std.testing.expect(recorder.finished());
    try std.testing.expectEqual(@as(?bool, true), recorder.lastState().?.saved);
}

test "a stop asked while the game runs stops without the question" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    world.system.game_closes_after = null;
    var recorder: Recorder = .init(allocator, &.{});
    recorder.stop_at = "running";
    try world.run(&recorder, no_questions);
    try std.testing.expect(!recorder.asked("Stop the servers anyway?"));
    const last = recorder.lastState().?;
    try std.testing.expect(last.game);
    try std.testing.expectEqual(@as(?bool, true), last.saved);
}

test "a stop asked during a question is noticed after the answer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const fx = try withLiveAudio(world);
    const live_audio = try std.fs.path.join(allocator, &.{ fx.live, "ZenlessZoneZero_Data", "StreamingAssets", "Audio" });
    try writeIn(live_audio, sfx_rel, "live sfx, patched");
    // Asked while "Copy its new audio now?" waits for its answer.
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = false }});
    recorder.stop_asked = true;
    try std.testing.expectError(error.Interrupted, world.run(&recorder, no_questions));
    try std.testing.expect(recorder.asked("The live game was updated. Copy its new audio now? [yes]"));
    try std.testing.expect(recorder.finished());
    try std.testing.expect(world.system.helper_started_at == null);
}

test "a stop asked while waiting to take live audio out leaves it for the next command" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const fx = try withLiveAudio(world);
    try liveaudio.makeStore(allocator, io, fx.p);
    _ = try liveaudio.swapIn(allocator, io, fx.p);
    // The servers have stopped and the game still runs.
    world.system.launched_at = 0;
    world.system.clock = 10_000;
    world.system.game_closes_after = null;
    var recorder: Recorder = .init(allocator, &.{});
    const ctx = world.ctxFor(&recorder, no_questions);
    recorder.stop_asked = true;
    var live: Live = .{ .set_up = true, .on = true, .p = fx.p, .planned = true, .swapped = true };
    var shown: Shown = .{ .events = ctx.events, .live = &live };
    try endLive(ctx, &live, (try world.state()).game.?, true, &shown);
    try std.testing.expect(recorder.saw("Live audio stays in the game until it closes; the next ZZZPSTools command puts the beta's audio back."));
    try std.testing.expect(!recorder.saw("Waiting for the game to close"));
    try std.testing.expect(live.swapped);
    try std.testing.expectEqualStrings("live sfx", try readIn(allocator, fx.p.streaming, sfx_rel));
    try std.testing.expectEqual(RunState.Live.in, recorder.lastState().?.live);
    try std.testing.expectEqual(@as(i64, 10_000), world.system.clock);
}

test "endLive finds the game gone and reports it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const fx = try withLiveAudio(world);
    try liveaudio.makeStore(allocator, io, fx.p);
    _ = try liveaudio.swapIn(allocator, io, fx.p);
    var recorder: Recorder = .init(allocator, &.{});
    const ctx = world.ctxFor(&recorder, no_questions);
    var live: Live = .{ .set_up = true, .on = true, .p = fx.p, .planned = true, .swapped = true };
    // The report last said the game was running; the fake game isn't.
    var shown: Shown = .{ .events = ctx.events, .live = &live, .state = .{ .game = true } };
    shown.stopped(true);
    try endLive(ctx, &live, (try world.state()).game.?, true, &shown);
    try std.testing.expect(!shown.state.game);
    const last = recorder.lastState().?;
    try std.testing.expect(!last.game);
    try std.testing.expectEqual(RunState.Live.no, last.live);
}

test "Kick with the UID box kicks that UID with no question, and remembers it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{ 1, 2 });
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    recorder.kick_at = "running";
    recorder.kick_text = " 667 ";
    try world.run(&recorder, no_questions);
    try std.testing.expect(!recorder.asked("UID to kick"));
    try std.testing.expect(recorder.saw("Kicked UID 667. Changes are saved; log in again to keep playing."));
    // The box's kick, then the saves before stopping.
    try std.testing.expectEqualStrings("kick-player 667", world.ctl.commands.items[0]);
    try std.testing.expectEqual(@as(?u32, 667), (try world.state()).answers.last_uid);
}

test "Kick with text that isn't a UID kicks nobody" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_][]const u8{ "66x", "4294967296" }) |text| {
        const world = try World.init(allocator, &.{ 1, 2 });
        defer world.deinit();
        var recorder: Recorder = .init(allocator, &.{});
        recorder.kick_at = "running";
        recorder.kick_text = text;
        try world.run(&recorder, no_questions);
        try std.testing.expect(recorder.saw(try std.fmt.allocPrint(allocator, "warning: {s} isn't a UID, so nobody was kicked.", .{text})));
        try std.testing.expect(!recorder.saw("Kicking UID"));
        // Only the saves before stopping.
        try std.testing.expectEqual(@as(usize, 2), world.ctl.commands.items.len);
        try std.testing.expectEqualStrings("kick-player 666", world.ctl.commands.items[0]);
        try std.testing.expectEqualStrings("kick-player 667", world.ctl.commands.items[1]);
    }
}

test "Kick with nobody logged in kicks nobody" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{});
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    recorder.kick_at = "running";
    recorder.kick_text = "666";
    try world.run(&recorder, no_questions);
    try std.testing.expect(recorder.saw("Nobody has logged in yet, so there's nobody to kick."));
    try std.testing.expectEqual(@as(usize, 0), world.ctl.commands.items.len);
}

/// Notes how many ctl commands had been run when the game was launched, as `FakeSystem.on_launch` calls it.
const AtLaunch = struct {
    ctl: *testing.FakeCtl,
    commands: ?usize = null,

    fn call(context: *anyopaque) anyerror!void {
        const self: *AtLaunch = @ptrCast(@alignCast(context));
        self.commands = self.ctl.commands.items.len;
    }
};

test "a Kick asked before the game is launched waits until then" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var at_launch: AtLaunch = .{ .ctl = &world.ctl };
    world.system.on_launch = .{ .context = &at_launch, .call = AtLaunch.call };
    var recorder: Recorder = .init(allocator, &.{});
    recorder.kick_at = "starting checking";
    recorder.kick_text = "666";
    try world.run(&recorder, no_questions);
    // Nothing was kicked before the launch; the box's kick came first after it, and once.
    try std.testing.expectEqual(@as(?usize, 0), at_launch.commands);
    try std.testing.expectEqualStrings("kick-player 666", world.ctl.commands.items[0]);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, recorder.log.written(), "Kicked UID 666."));
}

test "a stop asked during the wait to take live audio out says it stays for the next command" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const fx = try withLiveAudio(world);
    try checkDone(world, fx.p);
    world.system.game_closes_after = null;
    // The second q only ends the wait when the stop isn't noticed, so the test fails instead of waiting forever.
    world.system.keys = &.{ .{ .at = 20_000, .key = 'q' }, .{ .at = 30_000, .key = 'q' } };
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }}); // Stop anyway?
    // Asked once the report says the audio is coming out: while run waits for the game to close.
    recorder.stop_at_live = .coming_out;
    try world.run(&recorder, no_questions);
    try std.testing.expect(recorder.finished());
    const said = recorder.log.written();
    const waiting = std.mem.indexOf(u8, said, "Waiting for the game to close") orelse return error.NeverWaited;
    const stays = std.mem.indexOf(u8, said, "warning: Live audio stays in the game until it closes; the next ZZZPSTools command puts the beta's audio back.") orelse return error.NotSaid;
    try std.testing.expect(stays > waiting);
    // Noticed at once, not by the second q.
    try std.testing.expect(world.system.clock < world.system.launched_at.? + 30_000);
    try std.testing.expectEqualStrings("live sfx", try readIn(allocator, fx.p.streaming, sfx_rel));
    try std.testing.expect(try liveaudio.sessionOpen(allocator, std.testing.io, fx.p));
    try std.testing.expectEqual(RunState.Live.in, recorder.lastState().?.live);
}

test "a stop asked while filing ends run before the servers start" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    recorder.stop_at = "starting filing";
    try std.testing.expectError(error.Interrupted, world.run(&recorder, no_questions));
    try std.testing.expect(world.system.helper_started_at == null);
    try std.testing.expectEqualStrings("starting checking\nstarting filing\nstopped\n", recorder.stages.written());
}

/// Asks `run` to stop in `waitReady`'s last second, once the servers take connections, as
/// `FakeSystem.on_sleep` calls it.
const StopWhenReady = struct {
    system: *testing.FakeSystem,
    recorder: *Recorder,

    fn call(context: *anyopaque) void {
        const self: *StopWhenReady = @ptrCast(@alignCast(context));
        const started = self.system.helper_started_at orelse return;
        // The 250 ms sleeps before they take connections end sooner than this; the 1 s one after doesn't.
        if (self.system.clock >= started + self.system.ready_after + 1000) self.recorder.stop_asked = true;
    }
};

test "a stop asked as the servers get ready stops them before the game is launched" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    var when_ready: StopWhenReady = .{ .system = &world.system, .recorder = &recorder };
    world.system.on_sleep = .{ .context = &when_ready, .call = StopWhenReady.call };
    try std.testing.expectError(error.Interrupted, world.run(&recorder, no_questions));
    try std.testing.expect(recorder.saw("success: The servers are ready."));
    try std.testing.expect(world.system.launched_at == null);
    try std.testing.expectEqual(@as(usize, 0), world.ctl.commands.items.len);
    try std.testing.expect(recorder.saw("success: The servers have stopped."));
    try std.testing.expect(std.mem.endsWith(u8, recorder.stages.written(), "starting servers\nstopping\nstopped\n"));
}

test "Kick with the UID box on a one-account server kicks the UID in the box" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    recorder.kick_at = "running";
    recorder.kick_text = "667";
    try world.run(&recorder, no_questions);
    try std.testing.expect(!recorder.asked("UID to kick"));
    // The box's kick, then the save before stopping.
    try std.testing.expectEqualStrings("kick-player 667", world.ctl.commands.items[0]);
    try std.testing.expectEqual(@as(?u32, 667), (try world.state()).answers.last_uid);
}

/// Fails, as `FakeSystem.on_game_close` calls it: the look that finds the game closed can't list the programs.
fn failAtClose(_: *anyopaque) anyerror!void {
    return error.ListFailed;
}

test "a stop that saved everyone stays saved when taking live audio out fails after it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    const fx = try withLiveAudio(world);
    try checkDone(world, fx.p);
    world.system.game_closes_after = 40_000;
    world.system.keys = &.{.{ .at = 20_000, .key = 'q' }};
    // endLive's wait fails at its look once the game has closed.
    world.system.on_game_close = .{ .context = world, .call = failAtClose };
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }}); // Stop anyway?
    try std.testing.expectError(error.ListFailed, world.run(&recorder, no_questions));
    try std.testing.expect(recorder.saw("Waiting for the game to close"));
    const last = recorder.lastState().?;
    try std.testing.expectEqual(RunState.Phase.stopped, last.phase);
    try std.testing.expectEqual(@as(?bool, true), last.saved);
}

test "a run for this time only shows summaries and leaves the saved choice" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var saved = try world.state();
    saved.answers.show_summary = false;
    try world.saveState(saved);
    world.system.on_launch = .{ .context = world, .call = World.battle };
    var recorder: Recorder = .init(allocator, &.{});
    try world.run(&recorder, .{ .console = false, .logs = false, .summary_once = true });
    try std.testing.expect(recorder.saw("info: Battle 1 finished"));
    try std.testing.expect(!(try world.state()).answers.show_summary);
}

test "kickNow kicks the box's UID with the same words as k" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator, &.{1});
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    try kickNow(world.ctxFor(&recorder, .{}), "667");
    try std.testing.expect(!recorder.asked("UID to kick"));
    try std.testing.expect(recorder.saw("info: Kicking UID 667...\n"));
    try std.testing.expectEqualStrings("kick-player 667", world.ctl.commands.items[0]);
    try std.testing.expectEqual(@as(?u32, 667), (try world.state()).answers.last_uid);
}

test "Kaysanrooms runs without live audio's swap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    inline for (.{ .kaysanrooms, .kaysanrooms_no_voices }) |source| {
        const world = try World.initKaysan(allocator, &.{1}, source);
        defer world.deinit();
        world.ctl.prepared = .{ .ok = true, .output = try world.prepared() };
        const fx = try withLiveAudio(world);
        try checkDone(world, fx.p);
        var at_close: AtClose = .{ .allocator = allocator, .streaming = fx.p.streaming };
        world.system.on_game_close = .{ .context = &at_close, .call = AtClose.call };
        var recorder: Recorder = .init(allocator, &.{});
        try world.run(&recorder, no_questions);
        if (source == .kaysanrooms) {
            // No swap: the beta's own audio stays, no session was made, and live audio isn't mentioned.
            try std.testing.expectEqualStrings("beta sfx", at_close.seen.?);
            try std.testing.expectEqualStrings("beta sfx", try readIn(allocator, fx.p.streaming, sfx_rel));
            try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, fx.p.session, .{}));
            try std.testing.expect(!try liveaudio.sessionOpen(allocator, std.testing.io, fx.p));
            try std.testing.expect(!recorder.saw("ive audio"));
            try std.testing.expect(!recorder.saw("  a  Turn live audio off or on"));
        } else {
            try std.testing.expect(recorder.saw("  a  Turn live audio off or on (it's on now)."));
            try std.testing.expectEqualStrings("live sfx", at_close.seen.?);
        }
    }
}

/// A Kaysanrooms player whose game clears its voices, and checks its files, at set times.
const VoiceGame = struct {
    world: *World,
    a: std.mem.Allocator,
    p: liveaudio.Paths,
    /// The game's voices, and what's held.
    voices: []const u8,
    held: []const u8,
    persistent: []const u8,
    record: []const u8,
    /// What the game deletes at its clean-up.
    clears: []const []const u8 = &.{},
    /// The voices there when the game was launched, and when it checked its files.
    at_launch: []const u8 = "not looked",
    at_check: []const u8 = "not looked",

    const all = [_][]const u8{ "Full\\A.pck", "Full\\En\\X.pck", "Full\\Jp\\B.pck", "Min\\Minimum.pck" };

    /// With A, B and Min in the game; the client's record fits.
    fn init(allocator: std.mem.Allocator, source: catalog.Source) !*VoiceGame {
        const world = try World.initKaysan(allocator, &.{1}, source);
        world.ctl.prepared = .{ .ok = true, .output = try world.prepared() };
        const p = try liveaudio.paths(allocator, world.game, "ZenlessZoneZeroBeta.exe");
        const self = try allocator.create(VoiceGame);
        self.* = .{
            .world = world,
            .a = allocator,
            .p = p,
            .voices = try std.fs.path.join(allocator, &.{ p.persistent, "Windows" }),
            .held = try heldvoices.folder(allocator, p),
            .persistent = try std.fs.path.join(allocator, &.{ p.data, "Persistent" }),
            .record = "",
        };
        const streaming = try std.fs.path.join(allocator, &.{ p.data, "StreamingAssets" });
        for ([_][]const u8{ "res_version", "silence_version", "data_version", "audio_version" }) |name| try writeIn(streaming, name, name);
        self.record = heldvoices.clientRecord(allocator, std.testing.io, p).?;
        try self.wrote(self.record, -1000);
        for ([_][]const u8{ "Full\\A.pck", "Full\\Jp\\B.pck", "Min\\Minimum.pck" }) |rel| try writeIn(self.voices, rel, rel);
        world.system.on_launch = .{ .context = self, .call = launched };
        return self;
    }

    fn at(self: *VoiceGame, ms: i64, call: Player.Call) testing.FakeSystem.Moment {
        return .{ .at = ms, .context = self, .call = call };
    }

    fn from(context: *anyopaque) *VoiceGame {
        return @ptrCast(@alignCast(context));
    }

    fn there(self: *VoiceGame, folder: []const u8) ![]const u8 {
        var found: std.ArrayList([]const u8) = .empty;
        for (all) |rel| {
            _ = std.Io.Dir.cwd().statFile(std.testing.io, try std.fs.path.join(self.a, &.{ folder, rel }), .{}) catch continue;
            try found.append(self.a, std.fs.path.stem(rel));
        }
        return std.mem.join(self.a, " ", found.items);
    }

    fn remove(self: *VoiceGame, rels: []const []const u8) !void {
        for (rels) |rel| try std.Io.Dir.cwd().deleteFile(std.testing.io, try std.fs.path.join(self.a, &.{ self.voices, rel }));
    }

    fn launched(context: *anyopaque) anyerror!void {
        const self = from(context);
        self.at_launch = try self.there(self.voices);
    }

    /// The game's clean-up after a client update, then its new record.
    fn clear(context: *anyopaque) anyerror!void {
        const self = from(context);
        try self.remove(self.clears);
        try self.wrote(self.record, 0);
    }

    /// The client's record, written `seconds` from now.
    fn wrote(self: *VoiceGame, record: []const u8, seconds: i64) !void {
        try writeIn(self.persistent, "base_version_hash", record);
        try liveaudio.setModified(self.a, std.testing.io, self.persistent, "base_version_hash", self.world.system.system().unixNow() + seconds);
    }

    /// The game's file check: what's there by then is what it doesn't download.
    fn check(context: *anyopaque) anyerror!void {
        const self = from(context);
        self.at_check = try self.there(self.voices);
        for ([_][]const u8{ "KDelResource", "res_category_launcher" }) |name| {
            try writeIn(self.persistent, name, "done");
            try liveaudio.setModified(self.a, std.testing.io, self.persistent, name, self.world.system.system().unixNow());
        }
    }

    /// The player takes a voice out in the game.
    fn takeOut(context: *anyopaque) anyerror!void {
        try from(context).remove(&.{"Full\\A.pck"});
    }
};

fn heldLine(allocator: std.mem.Allocator, comptime line: []const u8, args: anytype) ![]const u8 {
    return std.fmt.allocPrint(allocator, "info: " ++ line ++ "\n", args);
}

test "Play puts the voices back after a client update" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const game_ = try VoiceGame.init(a, .kaysanrooms);
    defer game_.world.deinit();
    try game_.wrote("1_2_3_4", -1000);
    game_.clears = &.{ "Full\\A.pck", "Min\\Minimum.pck" };
    game_.world.system.moments = &.{ game_.at(6_000, VoiceGame.clear), game_.at(26_000, VoiceGame.check) };
    var recorder: Recorder = .init(a, &.{});
    try game_.world.run(&recorder, no_questions);
    try std.testing.expectEqualStrings("A B Minimum", game_.at_check);
    try std.testing.expectEqual(@as(usize, 1), times(&recorder, try heldLine(a, heldvoices.words.put_back, .{2})));
    try std.testing.expectEqualStrings("A B Minimum", try game_.there(game_.held));
    try std.testing.expect(!heldvoices.waiting(a, std.testing.io, game_.p));
    try std.testing.expect(game_.world.system.job == null);
}

test "an unchanged client is left alone, and a voice taken out in the game stays out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const game_ = try VoiceGame.init(a, .kaysanrooms);
    defer game_.world.deinit();
    // English was held last time, and taken out in the game after that session's check.
    try writeIn(game_.voices, "Full\\En\\X.pck", "x");
    try heldvoices.hold(a, std.testing.io, game_.p);
    try game_.remove(&.{"Full\\En\\X.pck"});
    game_.world.system.moments = &.{ game_.at(8_000, VoiceGame.takeOut), game_.at(10_000, VoiceGame.check) };
    var recorder: Recorder = .init(a, &.{});
    try game_.world.run(&recorder, no_questions);
    try std.testing.expectEqualStrings("A B Minimum", game_.at_launch);
    try std.testing.expectEqualStrings("B Minimum", game_.at_check);
    try std.testing.expectEqualStrings("B Minimum", try game_.there(game_.voices));
    try std.testing.expectEqualStrings("B Minimum", try game_.there(game_.held));
    try std.testing.expect(!recorder.saw("voice files"));
}

test "coming back from another server puts the voices in before the start" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const game_ = try VoiceGame.init(a, .kaysanrooms);
    defer game_.world.deinit();
    try heldvoices.hold(a, std.testing.io, game_.p);
    // What leaving Kaysanrooms and a session on another server leave.
    try heldvoices.wait(a, std.testing.io, game_.p);
    try game_.remove(&.{ "Full\\A.pck", "Full\\Jp\\B.pck" });
    game_.world.system.moments = &.{game_.at(10_000, VoiceGame.check)};
    var recorder: Recorder = .init(a, &.{});
    try game_.world.run(&recorder, no_questions);
    try std.testing.expectEqualStrings("A B Minimum", game_.at_launch);
    try std.testing.expect(recorder.saw(try heldLine(a, heldvoices.words.came_back, .{2})));
    try std.testing.expect(!heldvoices.waiting(a, std.testing.io, game_.p));
}

test "a session that ends before the check changes nothing held" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const game_ = try VoiceGame.init(a, .kaysanrooms);
    defer game_.world.deinit();
    try heldvoices.hold(a, std.testing.io, game_.p);
    try game_.wrote("1_2_3_4", -1000);
    game_.clears = &.{"Full\\A.pck"};
    game_.world.system.moments = &.{game_.at(6_000, VoiceGame.clear)};
    game_.world.system.game_closes_after = 12_000;
    var recorder: Recorder = .init(a, &.{});
    try game_.world.run(&recorder, no_questions);
    try std.testing.expectEqualStrings("A B Minimum", try game_.there(game_.held));
    try std.testing.expectEqualStrings("A B Minimum", try game_.there(game_.voices));
}

test "the voices' watch ends with the session, however it ends" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Ends = enum { stopped, servers_ended, never_started };
    for (std.enums.values(Ends)) |ends| {
        const game_ = try VoiceGame.init(a, .kaysanrooms);
        defer game_.world.deinit();
        try game_.wrote("1_2_3_4", -1000);
        var recorder: Recorder = .init(a, if (ends == .stopped) &.{.{ .yes_no = true }} else &.{});
        switch (ends) {
            .stopped => {
                game_.world.system.keys = &.{.{ .at = 7_000, .key = 'q' }};
                try game_.world.run(&recorder, no_questions);
            },
            .servers_ended => {
                game_.world.system.helper_ends = .{ .after = 20_000, .code = 13 };
                try std.testing.expectError(error.Reported, game_.world.run(&recorder, no_questions));
            },
            .never_started => {
                game_.world.system.game_starts_after = null;
                try std.testing.expectError(error.Reported, game_.world.run(&recorder, no_questions));
            },
        }
        try std.testing.expect(game_.world.system.launched_at != null);
        try std.testing.expect(game_.world.system.job == null);
        try std.testing.expectEqualStrings("A B Minimum", try game_.there(game_.held));
    }
}

test "the other servers hold nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const game_ = try VoiceGame.init(a, .kaysanrooms_no_voices);
    defer game_.world.deinit();
    try game_.wrote("1_2_3_4", -1000);
    game_.world.system.moments = &.{game_.at(10_000, VoiceGame.check)};
    var recorder: Recorder = .init(a, &.{});
    try game_.world.run(&recorder, no_questions);
    try std.testing.expectEqualStrings("", try game_.there(game_.held));
    try std.testing.expect(!recorder.saw("voice files"));
}

test "voices that can't all go back are said" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const game_ = try VoiceGame.init(a, .kaysanrooms);
    defer game_.world.deinit();
    try game_.wrote("1_2_3_4", -1000);
    // A folder where the copy of Minimum.pck is made.
    try std.Io.Dir.cwd().createDirPath(std.testing.io, try std.fs.path.join(a, &.{ game_.voices, "Min\\Minimum.pck.zzzps-part" }));
    game_.clears = &.{ "Full\\A.pck", "Min\\Minimum.pck" };
    game_.world.system.moments = &.{game_.at(6_000, VoiceGame.clear)};
    var recorder: Recorder = .init(a, &.{});
    try game_.world.run(&recorder, no_questions);
    try std.testing.expect(recorder.saw(try heldLine(a, heldvoices.words.put_back_some, .{ 2, 1 })));
    try std.testing.expectEqualStrings("A B", try game_.there(game_.voices));
}

test "a language taken out in the game doesn't come back with a client update" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const game_ = try VoiceGame.init(a, .kaysanrooms);
    defer game_.world.deinit();
    // English was held last session, and taken out in the game after that session's check.
    try writeIn(game_.voices, "Full\\En\\X.pck", "x");
    try heldvoices.hold(a, std.testing.io, game_.p);
    try game_.remove(&.{"Full\\En\\X.pck"});
    try game_.wrote("1_2_3_4", -1000);
    game_.clears = &.{"Full\\A.pck"};
    game_.world.system.moments = &.{ game_.at(6_000, VoiceGame.clear), game_.at(26_000, VoiceGame.check) };
    var recorder: Recorder = .init(a, &.{});
    try game_.world.run(&recorder, no_questions);
    try std.testing.expectEqualStrings("A B Minimum", game_.at_check);
    try std.testing.expect(recorder.saw(try heldLine(a, heldvoices.words.put_back, .{1})));
}

test "voices the game cleared while ZZZPSTools was gone go back at the next start" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const game_ = try VoiceGame.init(a, .kaysanrooms);
    defer game_.world.deinit();
    // The start after an update: ZZZPSTools was closed right after it launched the game.
    try game_.wrote("1_2_3_4", -1000);
    var cut_short: Recorder = .init(a, &.{});
    try std.testing.expect(try heldvoices.begin(a, std.testing.io, cut_short.events(), game_.p));
    try game_.remove(&.{ "Full\\A.pck", "Full\\Jp\\B.pck" });
    try game_.wrote(game_.record, -500);
    game_.world.system.moments = &.{game_.at(10_000, VoiceGame.check)};
    var recorder: Recorder = .init(a, &.{});
    try game_.world.run(&recorder, no_questions);
    try std.testing.expectEqualStrings("A B Minimum", game_.at_launch);
}

test "voices the game's check refuses are let go before the download needs their space" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]bool{ true, false }) |updated| {
        const game_ = try VoiceGame.init(a, .kaysanrooms);
        defer game_.world.deinit();
        if (updated) try game_.wrote("1_2_3_4", -1000);
        game_.clears = &.{ "Full\\A.pck", "Full\\Jp\\B.pck" };
        // Its check finds A changed on the server, deletes it and starts to download; it isn't done
        // when the game closes.
        const refuses = game_.at(20_000, VoiceGame.takeOut);
        game_.world.system.moments = if (updated) &.{ game_.at(6_000, VoiceGame.clear), refuses } else &.{refuses};
        game_.world.system.game_closes_after = 30_000;
        var recorder: Recorder = .init(a, &.{});
        try game_.world.run(&recorder, no_questions);
        try std.testing.expectEqualStrings("B Minimum", try game_.there(game_.held));
    }
}
