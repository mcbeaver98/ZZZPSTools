//! The Play screen's engine side (gui-design spec 7): what Play shows (the server and the game,
//! the checkboxes, the UID box's last kick, the latest battle), whose UID the box holds, and `run`
//! and a kick as the window's tasks. The page only draws what it's given. No window code.

const std = @import("std");
const battlelist = @import("../battlelist.zig");
const catalog = @import("../catalog.zig");
const sourcetable = @import("../sourcetable.zig");
const layout_mod = @import("../layout.zig");
const livesetup = @import("../livesetup.zig");
const run_mod = @import("../run.zig");
const servers = @import("../servers.zig");
const voiceimport = @import("../voiceimport.zig");
const setup = @import("../setup.zig");
const state_mod = @import("../state.zig");
const battlecard = @import("battlecard.zig");
const battlesscreen = @import("battlesscreen.zig");
const changeparts = @import("changeparts.zig");
const menu = @import("menu.zig");
const settingsscreen = @import("settingsscreen.zig");
const setupscreen = @import("setupscreen.zig");
const taskstate = @import("taskstate.zig");
const worker = @import("worker.zig");

const not_set_up_text = "ZZZPSTools isn't set up yet.";

// ---- the look ----

const Checks = struct {
    /// Show server console: the answer `run` starts with.
    console: bool,
    /// Save server logs: the answer `run` starts with.
    logs: bool,
    /// Live audio: whether it goes in; null when it isn't set up for this game.
    live: ?bool,
};

const Latest = struct {
    card: battlecard.Card,
    /// The battle is from the session that's running.
    new: bool,
};

const Facts = struct {
    set_up: bool = false,
    upstream: bool = false,
    /// "Battle-stats for CNBetaWin3.4.2"; null when nothing is set up.
    server: ?[]const u8 = null,
    /// "<game folder> · <its version>"; the folder alone when its version can't be told.
    game: ?[]const u8 = null,
    checks: ?Checks = null,
    /// Why Show server console and Save server logs are greyed (their hover), or null.
    checks_off: ?[]const u8 = null,
    /// Why Live audio is greyed, or null. While the servers run from this window it switches at
    /// once through `play.key a`; from a terminal nothing reaches that run.
    live_off: ?[]const u8 = null,
    /// Why Live audio is greyed for good (Kaysanrooms gets its voices another way), or null; it
    /// holds while the run's own words for the checkbox say nothing.
    live_never: ?[]const u8 = null,
    /// What the UID box starts with (`boxStart`).
    uid: []const u8 = "",
    /// Why Kick is off (its hover), or null. A Kick while the servers are still starting is
    /// refused when it's clicked.
    kick_off: ?[]const u8 = null,
    /// The battle that started last; none on Upstream remielle.
    latest: ?Latest = null,
    /// Why Start servers and game is off, or null when it can be pressed.
    start_off: ?[]const u8 = null,
    /// The servers card's words for when no run task speaks.
    card: taskstate.RunWords = .{ .state = "Stopped", .button = .start },
};

/// The checkboxes' words while the servers run: what they change is read when the servers start.
pub const next_start_text = "This applies the next time the servers start.";
/// Kick's words while the servers are stopped.
pub const kick_stopped_text = "Start the servers to kick a player.";

/// The `play.facts` look. {} → {"set_up","upstream","server","game","checks":{"console","logs",
/// "live"},"checks_off","live_off","live_never","uid","kick_off","latest":{"card","new"},"start_off","card":{"state","note","steps","live","logger","button",
/// "kick_off","live_off","language","replaced"}}. With nothing set up (or a damaged state.zon, read as the menu
/// reads it) nothing else is read: server, game, checks and latest are null. Which parts are off
/// comes from where the servers run.
pub fn facts(look: worker.Look, args: std.json.Value) ![]const u8 {
    try noArgs(args);
    const a = look.allocator;
    var root = try std.Io.Dir.cwd().openDir(look.io, look.layout.root, .{});
    defer root.close(look.io);
    const current = state_mod.load(a, look.io, root) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => state_mod.State{},
    };
    var reply: Facts = .{
        .checks_off = if (look.servers != .stopped) next_start_text else null,
        .live_off = if (look.servers == .terminal) next_start_text else null,
        .kick_off = if (look.servers == .stopped) kick_stopped_text else null,
        .start_off = not_set_up_text,
        .card = switch (look.servers) {
            .stopped => .{ .state = "Stopped", .button = .start },
            .terminal => .{ .state = "Running", .note = "\u{b7} started from a command-line window. Stop them in that window." },
            .here => .{ .state = "Running" },
        },
    };
    const active = current.active orelse return stringify(a, reply);
    // Upstream remielle has no battles anywhere (spec 5 and 7).
    const upstream = !sourcetable.of(active.selection.source).battle_logs;
    reply.set_up = true;
    reply.upstream = upstream;
    reply.server = try setupscreen.installedTitle(a, active.selection);
    reply.game = if (current.game) |game| try gameLine(a, look.io, game) else null;
    reply.checks = .{ .console = current.answers.show_console, .logs = current.answers.save_logs, .live = liveCheck(current) };
    // Kaysanrooms with voices keeps the checkbox, greyed, with the way its voices come instead.
    if (livesetup.importsVoices(current) and current.live_audio != null) {
        reply.live_off = voiceimport.words.elsewhere;
        reply.live_never = voiceimport.words.elsewhere;
    }
    reply.uid = try boxStart(look, current, active.selection);
    reply.start_off = try menu.busyReason(a, look.servers, look.task_label);
    if (!upstream) reply.latest = try latestOf(look, root, current, active.selection);
    return stringify(a, reply);
}

/// What the UID box starts with: the last UID kicked, else the server's first account, as the command
/// line's menus offer. "" with no account yet, or when the accounts can't be read.
fn boxStart(look: worker.Look, current: state_mod.State, selection: catalog.Entry) ![]const u8 {
    const a = look.allocator;
    if (current.answers.last_uid) |last| return std.fmt.allocPrint(a, "{d}", .{last});
    const accounts = servers.accounts(a, look.io, look.layout, selection) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return "",
    };
    if (accounts.len == 0) return "";
    return std.fmt.allocPrint(a, "{d}", .{accounts[0].uid});
}

fn stringify(a: std.mem.Allocator, value: anytype) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, value, .{});
}

/// "<game folder> · <the version Zift detects in it>", or the folder alone.
fn gameLine(a: std.mem.Allocator, io: std.Io, game: state_mod.Game) ![]const u8 {
    const version = try settingsscreen.detectedVersion(a, io, game.folder);
    if (version.len == 0) return game.folder;
    return std.fmt.allocPrint(a, "{s} \u{b7} {s}", .{ game.folder, version });
}

/// Whether live audio goes in, or null when it isn't set up for this game: set up as `run` reads
/// it (state.zon has it, and the game is the beta).
fn liveCheck(current: state_mod.State) ?bool {
    const live = current.live_audio orelse return null;
    const game = current.game orelse return null;
    if (!livesetup.isBeta(game.exe_name)) return null;
    // Greyed and off on Kaysanrooms with voices: run never swaps it.
    if (livesetup.importsVoices(current)) return false;
    return live.on;
}

/// The battle that started last, as Battles' card, New while it's the running session's. Null
/// with none, or when the battles can't be read (Battles says why).
fn latestOf(look: worker.Look, root: std.Io.Dir, current: state_mod.State, selection: catalog.Entry) !?Latest {
    const a = look.allocator;
    const read = switch (battlesscreen.readEvery(look, root, selection) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        else => return null,
    }) {
        .found => |found| found,
        .no_logs, .problem => return null,
    };
    const i = battlelist.latest(read.all) orelse return null;
    const battle = read.all[i];
    const best = try battlelist.bests(a, read.all);
    const this_session = if (current.battle_session) |session| std.mem.eql(u8, battle.session, session) else false;
    return .{
        .card = try battlecard.card(a, battle, best[i], read.words),
        .new = look.servers != .stopped and this_session,
    };
}

// ---- the UID box ----

const on_server_text = "on this server";
const not_uid_text = "isn't a UID";

/// The `play.uid` look. {"uid":"667"} → {"text": the player's username | "on this server" (no
/// username kept) | "not on this server yet" | "isn't a UID"}, from the active server's accounts.
/// error.NotSetUp with nothing set up.
pub fn uid(look: worker.Look, args: std.json.Value) ![]const u8 {
    const a = look.allocator;
    const text = try onlyString(args, "uid");
    var root = try std.Io.Dir.cwd().openDir(look.io, look.layout.root, .{});
    defer root.close(look.io);
    const current = state_mod.load(a, look.io, root) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => state_mod.State{},
    };
    const active = current.active orelse return error.NotSetUp;
    return stringify(a, .{ .text = try whose(look, active.selection, text) });
}

/// Read as `run`'s kick reads the box: spaces trimmed, then a whole number.
fn whose(look: worker.Look, selection: catalog.Entry, text: []const u8) ![]const u8 {
    if (changeparts.parseUid(text) == null) return not_uid_text;
    const line = try changeparts.uidLine(look.allocator, text, try servers.accounts(look.allocator, look.io, look.layout, selection));
    if (line.uid == null) return not_uid_text;
    if (line.note) |note| return note;
    return line.name orelse on_server_text;
}

// ---- the tasks ----

/// Play's close box, and its box while the servers stop before the window closes (Appendix A).
pub const play_closing: taskstate.Closing = .{
    .title = "The servers are running",
    .text = "Stop them and close ZZZPSTools? Changes are saved first.",
    .keep = "Cancel",
    .stop = "Stop and close",
    .stopping_title = "Saving and stopping\u{2026}",
    .stopping_text = "Every player is kicked first, so their changes are saved.",
};

/// However `run` ends, the servers are stopped: a Stop while starting ends `stopped`, Stop servers
/// (or a Stop while running) `done`. Play's card draws from `run`'s own state, not from these, and
/// has Start servers and game, so there's no Try again.
const play_ends: taskstate.Ends = .{
    .done = stopped_title,
    .stopped = stopped_title,
    .cancelled = stopped_title,
    .again = null,
    .back = "Done",
};

/// Start servers and game: `run`, with the checkboxes' answers and battle summaries on for this run.
pub const play_task: worker.Task = .{
    .name = "play",
    .label = "Play",
    .title = "Play",
    .screen = "play",
    .run = &playTask,
    .ends = play_ends,
    .run_task = true,
    .closing = play_closing,
};

/// The UID box's Kick, for servers started from a terminal.
pub const kick_task: worker.Task = .{
    .name = "kick",
    .label = "Kick",
    .title = "Kick",
    .screen = "play",
    .run = &kickTask,
    .ends = .{ .again = null, .back = "Done" },
};

/// `run`'s flags from the saved answers: Show server console and Save server logs as ticked, so
/// it asks nothing, and battle summaries on for this run only (the saved choice is left as it is).
pub fn playFlags(answers: state_mod.Answers) run_mod.Flags {
    return .{ .console = answers.show_console, .logs = answers.save_logs, .summary_once = true };
}

/// `run`'s context from the task's, as the command line makes it; the task's `system` is the
/// worker's, whose `readKey` takes the page's keys.
fn runContext(ctx: setup.Context, flags: run_mod.Flags) run_mod.Context {
    return .{
        .allocator = ctx.allocator,
        .io = ctx.io,
        .layout = ctx.layout,
        .system = ctx.system,
        .runner = ctx.runner,
        .net = ctx.net,
        .events = ctx.events,
        .program = ctx.program,
        .flags = flags,
    };
}

/// Play's task: `run`, with the answers state.zon holds when it starts.
pub fn playTask(ctx: setup.Context, args: std.json.Value) !void {
    try noArgs(args);
    var root = try std.Io.Dir.cwd().openDir(ctx.io, ctx.layout.root, .{});
    defer root.close(ctx.io);
    const current = try state_mod.load(ctx.allocator, ctx.io, root);
    return run_mod.run(runContext(ctx, playFlags(current.answers)));
}

/// Kick's task: {"uid":"667"}, kicked as `k` kicks the box's text.
pub fn kickTask(ctx: setup.Context, args: std.json.Value) !void {
    return run_mod.kickNow(runContext(ctx, .{}), try kickText(args));
}

// ---- the stopped box ----

/// The box after the servers stopped for closing the window (Appendix A).
pub const stopped_title = "Servers stopped";
pub const stopped_close = "Close";

/// The stopped box's words, by whether every player was saved first (null: nobody could have played).
pub fn stoppedText(saved: ?bool) []const u8 {
    const all = saved orelse return "The servers are stopped.";
    return if (all) "Changes are saved. You can safely close the game now." else "Not every change could be saved. The Activity says why.";
}

// ---- what the page sends ----

fn noArgs(args: std.json.Value) !void {
    switch (args) {
        .null => {},
        .object => |object| if (object.count() != 0) return error.NotUnderstood,
        else => return error.NotUnderstood,
    }
}

/// {"<name>": "<text>"} and nothing else.
fn onlyString(args: std.json.Value, name: []const u8) ![]const u8 {
    if (args != .object or args.object.count() != 1) return error.NotUnderstood;
    const value = args.object.get(name) orelse return error.NotUnderstood;
    if (value != .string) return error.NotUnderstood;
    return value.string;
}

/// `play.key`'s {"key":"a"|"v"|"q"}: live audio off or on, Put it in now, Stop servers.
pub fn keyOf(args: std.json.Value) !u8 {
    const text = try onlyString(args, "key");
    if (text.len != 1) return error.NotUnderstood;
    return switch (text[0]) {
        'a', 'v', 'q' => text[0],
        else => error.NotUnderstood,
    };
}

/// `play.kick`'s {"uid":"667"}: the box's text as it is, not empty.
pub fn kickText(args: std.json.Value) ![]const u8 {
    const text = try onlyString(args, "uid");
    if (std.mem.trim(u8, text, " ").len == 0) return error.NotUnderstood;
    return text;
}

/// One checkbox: Show server console, Save server logs or Live audio.
pub const Choice = union(enum) { console: bool, logs: bool, live: bool };

/// `play.choose`'s {"console"|"logs"|"live": bool}, exactly one.
pub fn choiceOf(args: std.json.Value) !Choice {
    if (args != .object or args.object.count() != 1) return error.NotUnderstood;
    var it = args.object.iterator();
    const entry = it.next().?;
    const value = entry.value_ptr.*;
    if (value != .bool) return error.NotUnderstood;
    const which = std.meta.stringToEnum(std.meta.Tag(Choice), entry.key_ptr.*) orelse return error.NotUnderstood;
    return switch (which) {
        .console => .{ .console = value.bool },
        .logs => .{ .logs = value.bool },
        .live => .{ .live = value.bool },
    };
}

/// Battle logs folder's and ZZZ Combat Analytics' refusal on Upstream remielle.
pub const upstream_logs_text = "Upstream remielle doesn't write battle logs; Battle-stats does. To switch, use Setup.";

/// error.UpstreamHasNoLogs when the active server is Upstream remielle, which writes no battle
/// logs (spec 5 and 7). Anything else, a state.zon that can't be read included, goes on.
pub fn writesBattleLogs(allocator: std.mem.Allocator, io: std.Io, layout: layout_mod.Layout) !void {
    var root = try std.Io.Dir.cwd().openDir(io, layout.root, .{});
    defer root.close(io);
    const current = state_mod.load(allocator, io, root) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    const active = current.active orelse return;
    if (!sourcetable.of(active.selection.source).battle_logs) return error.UpstreamHasNoLogs;
}

/// Saves a checkbox to state.zon at once. Call it only inside `Worker.holdForSave` (no task runs,
/// and no other save from the window's side is under way) and while the servers are stopped.
/// error.NotSetUp with nothing set up; Live audio that isn't set up isn't understood.
pub fn choose(allocator: std.mem.Allocator, io: std.Io, layout: layout_mod.Layout, choice: Choice) !void {
    var root = try std.Io.Dir.cwd().openDir(io, layout.root, .{});
    defer root.close(io);
    var current = try state_mod.load(allocator, io, root);
    if (current.active == null) return error.NotSetUp;
    switch (choice) {
        .console => |on| current.answers.show_console = on,
        .logs => |on| current.answers.save_logs = on,
        .live => |on| {
            if (liveCheck(current) == null or livesetup.importsVoices(current)) return error.NotUnderstood;
            current.live_audio.?.on = on;
        },
    }
    try state_mod.save(io, root, current);
}

// ---- tests ----

const battles = @import("../battles.zig");
const battlereport = @import("../battlereport.zig");
const players_mod = @import("../players.zig");
const settingsfile = @import("settingsfile.zig");

const World = setup.World;
const testing = std.testing;
const Recorder = @import("../events.zig").Recorder;
const changes_mod = @import("changes.zig");
const testing_mod = @import("../testing.zig");

fn lookAt(world: *World, running: menu.Servers, task_label: ?[]const u8) worker.Look {
    return .{
        .allocator = world.allocator,
        .io = testing.io,
        .layout = .{ .root = world.root },
        .system = world.system.system(),
        .settings = settingsfile.Settings{},
        .servers = running,
        .task_label = task_label,
        .version = "0.1.0",
        .net = world.fake.net(),
        .now = world.now,
        .newer_release = null,
        .changes = &changes_mod.idle_for_tests,
    };
}

fn parsed(a: std.mem.Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
}

fn get(v: std.json.Value, name: []const u8) std.json.Value {
    return v.object.get(name).?;
}

/// Writes `state` back to the world's state.zon.
fn saveState(world: *World, state: state_mod.State) !void {
    var root = try std.Io.Dir.cwd().openDir(testing.io, world.root, .{});
    defer root.close(testing.io);
    try state_mod.save(testing.io, root, state);
}

/// A World set up on Battle-stats, with the sample server source's report layout and two
/// battles in two sessions: B01 on 1 Nov and B03 on 2 Nov, the one that started last.
fn withBattles(a: std.mem.Allocator) !*World {
    const world = try World.init(a);
    _ = try world.installed();
    const current = try world.state();
    const source = try (layout_mod.Layout{ .root = world.root }).serverSource(a, testing.io, current.active.?.selection);
    const desc = try std.fs.path.join(a, &.{ source, "rmpb", "src", "pb.main.desc.zig" });
    try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(desc).?);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = desc, .data = battlereport.sample_desc });
    var older = try world.tmp.dir.createDirPathOpen(testing.io, "ZZZPSTools/data/logs/2026-11-01_20-00-00", .{});
    defer older.close(testing.io);
    // The test files share one report time: a longer results-screen time starts it earlier than
    // B03's battle.txt says B03 started.
    try battles.battleIn(older, "B01 older", .{ .number = 1, .report = try battlereport.sampleReportOf(a, .{ .score = 1500, .time = 300 }) });
    var newer = try world.tmp.dir.createDirPathOpen(testing.io, "ZZZPSTools/data/logs/2026-11-02_21-02-11", .{});
    defer newer.close(testing.io);
    try battles.battleIn(newer, "B03 newer", .{ .number = 3, .report = try battlereport.sampleReportOf(a, .{ .time = 183 }), .loadout = battles.team_loadout, .log = battles.team_log, .start = battles.start_text });
    return world;
}

test "Play greys live audio on Kaysanrooms" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try World.init(a);
    defer world.deinit();
    _ = try world.installed();
    var current = try world.state();
    current.active.?.selection = testing_mod.kaysanEntry(.kaysanrooms);
    current.live_audio = .{ .on = true, .live_folder = "D:\\Live", .game_folder = current.game.?.folder };
    try saveState(world, current);
    const got = try parsed(a, try facts(lookAt(world, .stopped, null), .null));
    try testing.expect(!get(get(got, "checks"), "live").bool);
    try testing.expectEqualStrings(voiceimport.words.elsewhere, get(got, "live_off").string);

    // Kaysanrooms (no voices) keeps live audio as on Battle-stats.
    current.active.?.selection = testing_mod.kaysanEntry(.kaysanrooms_no_voices);
    try saveState(world, current);
    const same = try parsed(a, try facts(lookAt(world, .stopped, null), .null));
    try testing.expect(get(get(same, "checks"), "live").bool);
    try testing.expect(get(same, "live_off") == .null);
}

test "Play's facts say the server, the game, the checks and the latest battle" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withBattles(a);
    defer world.deinit();
    var current = try world.state();
    current.battle_session = "2026-11-02_21-02-11";
    current.answers.show_console = false;
    current.answers.save_logs = true;
    current.answers.last_uid = 666;
    try saveState(world, current);

    const got = try parsed(a, try facts(lookAt(world, .stopped, null), .null));
    try testing.expect(get(got, "set_up").bool);
    try testing.expect(!get(got, "upstream").bool);
    try testing.expectEqualStrings("Battle-stats for CNBetaWin3.3.4", get(got, "server").string);
    const game = get(got, "game").string;
    try testing.expect(std.mem.startsWith(u8, game, current.game.?.folder));
    try testing.expect(std.mem.endsWith(u8, game, " \u{b7} CNBetaWin3.3.4"));
    const checks = get(got, "checks");
    try testing.expect(!get(checks, "console").bool);
    try testing.expect(get(checks, "logs").bool);
    try testing.expect(get(checks, "live") == .null);
    try testing.expectEqualStrings("666", get(got, "uid").string);
    const latest = get(got, "latest");
    try testing.expectEqualStrings("Battle 3", get(get(latest, "card"), "title").string);
    try testing.expectEqualStrings("2026-11-02_21-02-11", get(get(latest, "card"), "session").string);
    // New only while the servers run and the battle is this session's.
    try testing.expect(!get(latest, "new").bool);
    try testing.expect(get(got, "start_off") == .null);
    // Stopped: the checkboxes can be changed, and Kick is off.
    const next_start = "This applies the next time the servers start.";
    try testing.expect(get(got, "checks_off") == .null);
    try testing.expect(get(got, "live_off") == .null);
    try testing.expectEqualStrings("Start the servers to kick a player.", get(got, "kick_off").string);

    const here = try parsed(a, try facts(lookAt(world, .here, "Play"), .null));
    try testing.expect(get(get(here, "latest"), "new").bool);
    try testing.expectEqualStrings("The servers are running. Stop them on Play first.", get(here, "start_off").string);
    // From this window: the first two wait for the next start; Live audio goes through `a`.
    try testing.expectEqualStrings(next_start, get(here, "checks_off").string);
    try testing.expect(get(here, "live_off") == .null);
    try testing.expect(get(here, "kick_off") == .null);
    // The card for when no run task speaks.
    try testing.expectEqualStrings("Stopped", get(get(got, "card"), "state").string);
    try testing.expectEqualStrings("start", get(get(got, "card"), "button").string);
    try testing.expect(get(get(got, "card"), "note") == .null);
    const terminal = try parsed(a, try facts(lookAt(world, .terminal, null), .null));
    try testing.expectEqualStrings("Running", get(get(terminal, "card"), "state").string);
    try testing.expectEqualStrings("\u{b7} started from a command-line window. Stop them in that window.", get(get(terminal, "card"), "note").string);
    try testing.expect(get(get(terminal, "card"), "button") == .null);
    try testing.expect(get(get(terminal, "card"), "steps").array.items.len == 0);
    try testing.expect(get(get(terminal, "latest"), "new").bool);
    try testing.expectEqualStrings("The servers are running. Stop them in the command-line window they were started from first.", get(terminal, "start_off").string);
    // From a terminal: no checkbox reaches that run.
    try testing.expectEqualStrings(next_start, get(terminal, "checks_off").string);
    try testing.expectEqualStrings(next_start, get(terminal, "live_off").string);
    try testing.expect(get(terminal, "kick_off") == .null);
    const busy = try parsed(a, try facts(lookAt(world, .stopped, "Update"), .null));
    try testing.expectEqualStrings("Update is running. Wait for it to finish first.", get(busy, "start_off").string);

    // Another session's battle is never New; no last kick and no account leave the box empty.
    current.battle_session = "2026-11-01_20-00-00";
    current.answers.last_uid = null;
    try saveState(world, current);
    const other = try parsed(a, try facts(lookAt(world, .here, "Play"), .null));
    try testing.expect(!get(get(other, "latest"), "new").bool);
    try testing.expectEqualStrings("", get(other, "uid").string);

    // Live audio set up: its checkbox is whether it's on.
    try world.liveAudioOn(current.game.?.folder);
    const live = try parsed(a, try facts(lookAt(world, .stopped, null), .null));
    try testing.expect(get(get(live, "checks"), "live").bool);

    // Upstream remielle has no battles.
    current = try world.state();
    current.active.?.selection.source = .remielle;
    try saveState(world, current);
    const up = try parsed(a, try facts(lookAt(world, .stopped, null), .null));
    try testing.expect(get(up, "upstream").bool);
    try testing.expectEqualStrings("Upstream remielle for CNBetaWin3.3.4", get(up, "server").string);
    try testing.expect(get(up, "latest") == .null);

    // Nothing set up: nothing else is read, and Start servers and game is off.
    const fresh = try World.init(a);
    defer fresh.deinit();
    const unset = try parsed(a, try facts(lookAt(fresh, .stopped, null), .null));
    try testing.expect(!get(unset, "set_up").bool);
    try testing.expect(get(unset, "server") == .null);
    try testing.expect(get(unset, "game") == .null);
    try testing.expect(get(unset, "checks") == .null);
    try testing.expect(get(unset, "latest") == .null);
    try testing.expectEqualStrings("ZZZPSTools isn't set up yet.", get(unset, "start_off").string);
    // A damaged state.zon reads as not set up, as the menu reads it.
    try fresh.tmp.dir.writeFile(testing.io, .{ .sub_path = "ZZZPSTools/state.zon", .data = "this is not a state file" });
    try testing.expect(!get(try parsed(a, try facts(lookAt(fresh, .stopped, null), .null)), "set_up").bool);
}

test "Play's latest battle is null with no battles yet, and a game whose version can't be told is its folder" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try World.init(a);
    defer world.deinit();
    _ = try world.installed();
    try testing.expect(get(try parsed(a, try facts(lookAt(world, .stopped, null), .null)), "latest") == .null);
    try world.tmp.dir.createDirPath(testing.io, "ZZZPSTools/data/logs");
    try testing.expect(get(try parsed(a, try facts(lookAt(world, .stopped, null), .null)), "latest") == .null);
    try testing.expectError(error.NotUnderstood, facts(lookAt(world, .stopped, null), try parsed(a, "{\"day\":1}")));

    var current = try world.state();
    current.game.?.folder = try world.at("gone");
    try saveState(world, current);
    try testing.expectEqualStrings(current.game.?.folder, get(try parsed(a, try facts(lookAt(world, .stopped, null), .null)), "game").string);
}

test "with no last kick, the UID box starts with the server's first account" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try World.init(a);
    defer world.deinit();
    _ = try world.installed();
    const boxOf = struct {
        fn boxOf(in: std.mem.Allocator, w: *World) ![]const u8 {
            const got = try parsed(in, try facts(lookAt(w, .stopped, null), .null));
            // The rest of the facts are there whatever the accounts say.
            try testing.expectEqualStrings("Battle-stats for CNBetaWin3.3.4", get(got, "server").string);
            try testing.expect(get(got, "checks") != .null);
            return get(got, "uid").string;
        }
    }.boxOf;
    // Nobody has logged in: no data folder, then one with no account list.
    try testing.expectEqualStrings("", try boxOf(a, world));
    try world.tmp.dir.createDirPath(testing.io, "ZZZPSTools/data");
    try testing.expectEqualStrings("", try boxOf(a, world));

    var data = try world.tmp.dir.openDir(testing.io, "ZZZPSTools/data", .{});
    defer data.close(testing.io);
    try players_mod.writeSample(testing.io, data, &.{1}, &.{"tester"});
    try testing.expectEqualStrings("666", try boxOf(a, world));
    try players_mod.writeSample(testing.io, data, &.{ 1, 2 }, &.{"tester"});
    try testing.expectEqualStrings("666", try boxOf(a, world));
    // The last one kicked comes first.
    var current = try world.state();
    current.answers.last_uid = 667;
    try saveState(world, current);
    try testing.expectEqualStrings("667", try boxOf(a, world));

    // An account list that can't be read leaves the box empty.
    current.answers.last_uid = null;
    try saveState(world, current);
    try data.writeFile(testing.io, .{ .sub_path = "Persistent/LocalStorage/GENERAL_DATA.bin", .data = "123" });
    try testing.expectEqualStrings("", try boxOf(a, world));
}

test "the UID box says whose UID it is" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try World.init(a);
    defer world.deinit();
    _ = try world.installed();
    try world.tmp.dir.createDirPath(testing.io, "ZZZPSTools/data");
    var data = try world.tmp.dir.openDir(testing.io, "ZZZPSTools/data", .{});
    defer data.close(testing.io);
    // UID 666 is "tester"; 667 has logged in with no username kept.
    try players_mod.writeSample(testing.io, data, &.{ 1, 2 }, &.{"tester"});

    const cases = [_]struct { uid: []const u8, text: []const u8 }{
        .{ .uid = "666", .text = "tester" },
        .{ .uid = " 667 ", .text = "on this server" },
        .{ .uid = "668", .text = "not on this server yet" },
        .{ .uid = "abc", .text = "isn't a UID" },
        .{ .uid = "", .text = "isn't a UID" },
    };
    for (cases) |case| {
        const args = try parsed(a, try std.json.Stringify.valueAlloc(a, .{ .uid = case.uid }, .{}));
        const got = try parsed(a, try uid(lookAt(world, .stopped, null), args));
        try testing.expectEqualStrings(case.text, get(got, "text").string);
    }
    try testing.expectError(error.NotUnderstood, uid(lookAt(world, .stopped, null), .null));
    try testing.expectError(error.NotUnderstood, uid(lookAt(world, .stopped, null), try parsed(a, "{\"uid\":666}")));
    try testing.expectError(error.NotUnderstood, uid(lookAt(world, .stopped, null), try parsed(a, "{\"uid\":\"666\",\"more\":1}")));

    const fresh = try World.init(a);
    defer fresh.deinit();
    try testing.expectError(error.NotSetUp, uid(lookAt(fresh, .stopped, null), try parsed(a, "{\"uid\":\"666\"}")));
}

test "the UID box answers a non-number without reading the accounts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try World.init(a);
    defer world.deinit();
    _ = try world.installed();
    try world.tmp.dir.createDirPath(testing.io, "ZZZPSTools/data");
    var data = try world.tmp.dir.openDir(testing.io, "ZZZPSTools/data", .{});
    defer data.close(testing.io);
    try players_mod.writeSample(testing.io, data, &.{ 1, 2 }, &.{"tester"});
    // Damage the account list: reading it fails, but a non-number never needs it.
    try data.createDirPath(testing.io, "Persistent/LocalStorage");
    try data.writeFile(testing.io, .{ .sub_path = "Persistent/LocalStorage/GENERAL_DATA.bin", .data = "123" });
    for ([_][]const u8{ "abc", "" }) |text| {
        const args = try parsed(a, try std.json.Stringify.valueAlloc(a, .{ .uid = text }, .{}));
        const got = try parsed(a, try uid(lookAt(world, .stopped, null), args));
        try testing.expectEqualStrings("isn't a UID", get(got, "text").string);
    }
}

test "Play's run takes the checkboxes and shows battle summaries for this run only" {
    const flags = playFlags(.{ .show_console = false, .save_logs = true, .show_summary = false });
    try testing.expectEqual(@as(?bool, false), flags.console);
    try testing.expectEqual(@as(?bool, true), flags.logs);
    try testing.expectEqual(@as(?bool, true), flags.summary_once);
    // The saved choice is left as it is.
    try testing.expectEqual(@as(?bool, null), flags.summary);
    try testing.expectEqual(@as(?bool, null), flags.logger);
}

test "Play and Kick are the window's run and kick" {
    try testing.expectEqualStrings("play", play_task.name);
    try testing.expectEqualStrings("Play", play_task.label);
    try testing.expectEqualStrings("Play", play_task.title);
    try testing.expectEqualStrings("play", play_task.screen);
    try testing.expect(play_task.run_task);
    const closing = play_task.closing.?;
    try testing.expectEqualStrings("The servers are running", closing.title);
    try testing.expectEqualStrings("Stop them and close ZZZPSTools? Changes are saved first.", closing.text);
    try testing.expectEqualStrings("Cancel", closing.keep);
    try testing.expectEqualStrings("Stop and close", closing.stop);
    try testing.expectEqualStrings("Saving and stopping\u{2026}", closing.stopping_title);
    try testing.expectEqualStrings("Every player is kicked first, so their changes are saved.", closing.stopping_text);
    // A window Stop while running ends done, a Stop while starting stopped: both read the same.
    try testing.expectEqualStrings(play_task.ends.done, play_task.ends.stopped);
    try testing.expect(play_task.ends.again == null);
    try testing.expectEqualStrings("kick", kick_task.name);
    try testing.expectEqualStrings("Kick", kick_task.label);
    try testing.expectEqualStrings("Kick", kick_task.title);
    try testing.expectEqualStrings("play", kick_task.screen);
    try testing.expect(!kick_task.run_task);
    try testing.expect(kick_task.closing == null);

    // The stopped box's words, by whether everyone was saved.
    try testing.expectEqualStrings("Changes are saved. You can safely close the game now.", stoppedText(true));
    try testing.expectEqualStrings("Not every change could be saved. The Activity says why.", stoppedText(false));
    try testing.expectEqualStrings("The servers are stopped.", stoppedText(null));
}

test "the tasks take only the arguments they understand, and say when nothing is set up" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fresh = try World.init(a);
    defer fresh.deinit();

    var quiet: Recorder = .init(a, &.{});
    try testing.expectError(error.NotUnderstood, playTask(fresh.context(&quiet), try parsed(a, "{\"console\":true}")));
    try testing.expectError(error.NotUnderstood, kickTask(fresh.context(&quiet), .null));
    try testing.expectError(error.NotUnderstood, kickTask(fresh.context(&quiet), try parsed(a, "{\"uid\":\"\"}")));
    try testing.expectError(error.NotUnderstood, kickTask(fresh.context(&quiet), try parsed(a, "{\"uid\":667}")));

    var recorder: Recorder = .init(a, &.{});
    try testing.expectError(error.Reported, playTask(fresh.context(&recorder), .null));
    try testing.expect(recorder.saw("ZZZPSTools isn't set up yet."));
    var kicked: Recorder = .init(a, &.{});
    try testing.expectError(error.Reported, kickTask(fresh.context(&kicked), try parsed(a, "{\"uid\":\"667\"}")));
    try testing.expect(kicked.saw("ZZZPSTools isn't set up yet."));
}

test "the page's keys, kicks and checkboxes are read as the engine takes them" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(u8, 'a'), try keyOf(try parsed(a, "{\"key\":\"a\"}")));
    try testing.expectEqual(@as(u8, 'v'), try keyOf(try parsed(a, "{\"key\":\"v\"}")));
    try testing.expectEqual(@as(u8, 'q'), try keyOf(try parsed(a, "{\"key\":\"q\"}")));
    for ([_][]const u8{ "{\"key\":\"x\"}", "{\"key\":\"qq\"}", "{\"key\":\"\"}", "{\"key\":113}", "{}", "null", "{\"key\":\"q\",\"more\":1}" }) |text| {
        try testing.expectError(error.NotUnderstood, keyOf(try parsed(a, text)));
    }
    try testing.expectEqualStrings("667", try kickText(try parsed(a, "{\"uid\":\"667\"}")));
    for ([_][]const u8{ "{\"uid\":\"\"}", "{\"uid\":\"   \"}", "{\"uid\":667}", "{}", "null" }) |text| {
        try testing.expectError(error.NotUnderstood, kickText(try parsed(a, text)));
    }
    try testing.expectEqual(Choice{ .console = false }, try choiceOf(try parsed(a, "{\"console\":false}")));
    try testing.expectEqual(Choice{ .logs = true }, try choiceOf(try parsed(a, "{\"logs\":true}")));
    try testing.expectEqual(Choice{ .live = true }, try choiceOf(try parsed(a, "{\"live\":true}")));
    for ([_][]const u8{ "{\"console\":true,\"logs\":true}", "{}", "{\"console\":\"yes\"}", "{\"summary\":true}", "null", "[true]" }) |text| {
        try testing.expectError(error.NotUnderstood, choiceOf(try parsed(a, text)));
    }
}
