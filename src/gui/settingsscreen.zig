//! Settings' engine side (gui-design spec 10): its facts, read by a look, and its four buttons as
//! the window's tasks (Switch to the normal .dll, Turn it on, Use a newer file, Delete the
//! copy). The page only draws what `facts` gives it.

const std = @import("std");
const zift = @import("zift");
const game_mod = @import("../game.zig");
const livesetup = @import("../livesetup.zig");
const menu = @import("menu.zig");
const lock = @import("../lock.zig");
const logger_mod = @import("../logger.zig");
const loggersetup = @import("../loggersetup.zig");
const servers = @import("../servers.zig");
const sourcetable = @import("../sourcetable.zig");
const setup = @import("../setup.zig");
const state_mod = @import("../state.zig");
const voiceimport = @import("../voiceimport.zig");
const heldvoices = @import("../heldvoices.zig");
const words = @import("../words.zig");
const worker = @import("worker.zig");
const updatescreen = @import("updatescreen.zig");

/// The tasks' titles, for the command table and each task's log heading.
pub const logger_on_title = "Turning the combat logger on";
pub const logger_off_title = "Switching to the normal .dll";
pub const logger_file_title = "Using a newer combat logger file";
pub const delete_live_copy_title = "Deleting the live audio copy";
pub const voices_import_title = "Putting in the live game's voices";
pub const voices_delete_title = "Deleting the held voices";

/// The combat logger's part: only on Battle-stats with a logger to show.
const LoggerPart = struct {
    /// `logger.describe`'s kind: on, off, gone or unasked.
    state: []const u8,
    /// The version it's made for, when it names one.
    named: ?[]const u8,
    fits: bool,
    has_copy: bool,
};

/// The logger's part on Kaysanrooms, where it's part of the patch: no buttons, only this note.
const BundledLoggerPart = struct {
    state: []const u8 = "bundled",
    note: []const u8 = bundled_logger_note,
};

pub const bundled_logger_note = "Part of Kaysanrooms: its patch brings its own combat logger, so there's nothing to switch here.";

/// Either shape of the combat logger part; the plain one is exactly what Battle-stats gets.
const LoggerFacts = union(enum) {
    plain: LoggerPart,
    bundled: BundledLoggerPart,

    pub fn jsonStringify(self: LoggerFacts, jw: anytype) !void {
        switch (self) {
            inline else => |part| try jw.write(part),
        }
    }
};

/// The live audio part: only when there's a copy.
const LivePart = struct {
    /// Its size, as words.size says it.
    copy: []const u8,
    /// Live audio is on, so Delete the copy is off.
    on: bool,
};

/// The live audio part on Kaysanrooms (with voices): shown with or without a kept copy.
const VoicesPart = struct {
    /// The kept copy's size as words, or null when there is none.
    copy: ?[]const u8,
    /// Live audio is never on here, so Delete the copy is never off for that.
    on: bool,
    imports: bool,
    elsewhere: ?[]const u8,
    /// What Kaysanrooms does about voices, for the page to show.
    note: []const u8,
};

/// Either shape of the live audio part; the plain one is exactly what other servers get.
const LiveFacts = union(enum) {
    plain: LivePart,
    voices: VoicesPart,

    pub fn jsonStringify(self: LiveFacts, jw: anytype) !void {
        switch (self) {
            inline else => |part| try jw.write(part),
        }
    }
};

/// About's line when the window has heard of a newer ZZZPSTools, with its button, which runs
/// `call`: `update.tool`, or `release.open` when ZZZPSTools can't install that release itself.
const Newer = struct { text: []const u8, button: []const u8, call: []const u8 };

fn newerOf(allocator: std.mem.Allocator, release: ?[]const u8, installable: bool) !?Newer {
    const version = release orelse return null;
    return .{
        .text = try std.fmt.allocPrint(allocator, "ZZZPSTools {s} is available.", .{version}),
        .button = if (installable) updatescreen.tool_button else "Open the download page",
        .call = if (installable) "update.tool" else "release.open",
    };
}

/// The `settings` look's reply: the window's settings, ZZZPSTools' version and a newer one the
/// window has heard of (or null), why the buttons are off (or null), and the combat logger and
/// live audio parts (or null). A damaged state.zon reads as not set up, as the menu reads it.
pub fn facts(look: worker.Look, _: std.json.Value) ![]const u8 {
    const a = look.allocator;
    const io = look.io;
    var root = try std.Io.Dir.cwd().openDir(io, look.layout.root, .{});
    defer root.close(io);
    const current = state_mod.load(a, io, root) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => state_mod.State{},
    };
    return std.json.Stringify.valueAlloc(a, .{
        .theme = look.settings.theme,
        .show_updates = look.settings.show_updates,
        .other_updates = look.settings.other_updates,
        // Updates for other servers only counts with Show new updates on.
        .others_usable = look.settings.show_updates,
        .version = look.version,
        .newer = try newerOf(a, look.newer_release, look.newer_installable),
        .busy = try menu.busyReason(a, look.servers, look.task_label),
        .logger = try loggerPart(look, current),
        .live_audio = try livePart(look, current),
        .held = try heldPart(look, current),
    }, .{});
}

/// The held voices' size, as words.size says it; null when there are none. On a server that imports
/// voices the game has them too, so only what takes space of its own counts.
fn heldPart(look: worker.Look, current: state_mod.State) !?[]const u8 {
    const size = heldvoices.heldSize(look.allocator, look.io, current) orelse return null;
    const shown = if (livesetup.importsVoices(current)) size.own else size.all;
    if (shown == 0) return null;
    var buffer: [32]u8 = undefined;
    return try look.allocator.dupe(u8, words.size(&buffer, shown));
}

fn loggerPart(look: worker.Look, current: state_mod.State) !?LoggerFacts {
    const active = current.active orelse return null;
    const game = current.game orelse return null;
    if (sourcetable.of(active.selection.source).logger == .bundled) return .{ .bundled = .{} };
    // Upstream remielle never uses the logger (gui-design spec 10).
    if (!loggersetup.allowed(current)) return null;
    const version = try detectedVersion(look.allocator, look.io, game.folder);
    const report = try logger_mod.describe(look.allocator, look.io, look.system, look.layout, current, version);
    return switch (report.kind) {
        .none, .upstream => null,
        // Handled above, before describe is asked.
        .bundled => unreachable,
        else => |kind| .{ .plain = .{ .state = @tagName(kind), .named = report.named, .fits = report.fits, .has_copy = report.has_copy } },
    };
}

fn livePart(look: worker.Look, current: state_mod.State) !?LiveFacts {
    const game = current.game orelse return null;
    if (!livesetup.isBeta(game.exe_name)) return null;
    // A copy that can't be read hides only this part; Theme and About still work.
    const size = livesetup.copySize(look.allocator, look.io, game) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => if (livesetup.importsVoices(current)) 0 else return null,
    };
    var buffer: [32]u8 = undefined;
    if (livesetup.importsVoices(current)) return .{ .voices = .{
        .copy = if (size == 0) null else try look.allocator.dupe(u8, words.size(&buffer, size)),
        .on = false,
        .imports = true,
        .elsewhere = voiceimport.words.elsewhere,
        .note = voiceimport.words.voices_note,
    } };
    if (size == 0) return null;
    return .{ .plain = .{
        .copy = try look.allocator.dupe(u8, words.size(&buffer, size)),
        .on = if (current.live_audio) |live| live.on else false,
    } };
}

/// The version Zift detects in the game `folder`, or "" when it can't be told (Play's game line too).
pub fn detectedVersion(allocator: std.mem.Allocator, io: std.Io, folder: []const u8) ![]const u8 {
    const identity = zift.detectIdentity(allocator, io, folder) catch |err| {
        if (err == error.OutOfMemory) return err;
        return "";
    };
    return if (identity) |found| found.version else "";
}

/// Turn it on: the logger comes back from the game folder or ZZZPSTools' copy, or from a file it
/// asks for.
pub fn loggerOn(ctx: setup.Context, _: std.json.Value) !void {
    return loggerTask(ctx, .on);
}

/// Switch to the normal .dll: the build's file goes in, and the copy stays.
pub fn loggerOff(ctx: setup.Context, _: std.json.Value) !void {
    return loggerTask(ctx, .off);
}

/// Use a newer file: asks for a logger file and puts it in.
pub fn loggerFile(ctx: setup.Context, _: std.json.Value) !void {
    return loggerTask(ctx, .file);
}

/// Delete the copy: asks, then deletes the live audio copy.
pub fn deleteLiveCopy(ctx: setup.Context, _: std.json.Value) !void {
    return livesetup.deleteCopy(ctx);
}

/// Put in the live game's voices (Kaysanrooms): refuses in the window's words, takes `run.lock`
/// as setup does, then offers as `ZZZPSTools voices` does; the question box asks.
pub fn voicesImport(ctx: setup.Context, _: std.json.Value) !void {
    const io = ctx.io;
    var root = try std.Io.Dir.cwd().openDir(io, ctx.layout.root, .{});
    defer root.close(io);
    var current = try state_mod.load(ctx.allocator, io, root);
    const game = current.game orelse return refuse(ctx, "ZZZPSTools isn't set up yet.");
    if (!livesetup.importsVoices(current)) return refuse(ctx, "Only Kaysanrooms puts in the live game's voices.");
    try servers.takeLockFor(setup.lockContext(ctx, current), root, &current, .setup);
    defer lock.release(ctx.allocator, io, root, ctx.program.pid);
    if (current.live_audio != null) try livesetup.settle(ctx.allocator, io, ctx.events, ctx.system, current);
    try voiceimport.clearLeftoverOn(ctx, root, &current);
    try voiceimport.offer(ctx, root, &current, game, .asked);
}

/// Delete the held voices: asks, then deletes them, on any server.
pub fn voicesDelete(ctx: setup.Context, _: std.json.Value) !void {
    return heldvoices.deleteCommand(ctx);
}

const LoggerJob = enum { on, off, file };

/// A logger button's task: refuses in the window's words before anything changes, takes
/// `run.lock` as setup does, then swaps as `run` would.
fn loggerTask(ctx: setup.Context, job: LoggerJob) !void {
    const io = ctx.io;
    var root = try std.Io.Dir.cwd().openDir(io, ctx.layout.root, .{});
    defer root.close(io);
    var current = try state_mod.load(ctx.allocator, io, root);
    const active = current.active orelse return refuse(ctx, "ZZZPSTools isn't set up yet.");
    const game = current.game orelse return refuse(ctx, "ZZZPSTools isn't set up yet.");
    if (!loggersetup.allowed(current)) return refuse(ctx, "The combat logger works only with Battle-stats.");
    try servers.takeLockFor(setup.lockContext(ctx, current), root, &current, .setup);
    defer lock.release(ctx.allocator, io, root, ctx.program.pid);
    const where: loggersetup.Where = .{
        .game = game,
        // Turning it on and a newer file check the logger against the game, so its version must
        // be known; the normal file goes in without.
        .game_version = switch (job) {
            .on, .file => try setup.clientVersion(ctx, game.folder),
            .off => try detectedVersion(ctx.allocator, io, game.folder),
        },
        .patch_dir = try ctx.layout.path(ctx.allocator, &.{ "builds", active.folder, "patch" }),
    };
    const swaps = setup.loggerContext(ctx);
    switch (job) {
        .on => try loggersetup.turnOn(swaps, root, &current, where),
        .off => return loggersetup.turnOff(swaps, root, &current, where),
        .file => try loggersetup.useFile(swaps, root, &current, where),
    }
    // Only when it's true: kept, and in the game folder. A no, or no file, can leave a kept
    // logger missing from it. A file that can't be read claims nothing; the swap is done.
    const problem = game_mod.checkFile(ctx.allocator, io, game.folder, current.patch_files, "thaumiel.dll") catch |err| {
        if (err == error.OutOfMemory) return err;
        return;
    };
    if (!current.combat_logger or problem != null) return;
    // A No to Node.js, or a failure, has been said; the logger is on all the same.
    _ = loggersetup.offerNode(swaps, game.folder, active.selection.source) catch |err| {
        // A Stop there: the logger went in before it, so the last lines still say so.
        ctx.events.say(.success, "The combat logger is on.", .{});
        return err;
    };
    ctx.events.say(.success, "The combat logger is on.", .{});
}

fn refuse(ctx: setup.Context, comptime text: []const u8) error{Reported} {
    ctx.events.say(.failure, text, .{});
    return error.Reported;
}

const testing = @import("../testing.zig");
const settingsfile = @import("settingsfile.zig");
const wording = @import("wording.zig");
const Recorder = @import("../events.zig").Recorder;
const World = setup.World;
const changes_mod = @import("changes.zig");

/// What the window knew when the look started, over `world`.
fn lookAt(world: *World, settings: settingsfile.Settings, running: menu.Servers, task_label: ?[]const u8) worker.Look {
    return .{
        .allocator = world.allocator,
        .io = std.testing.io,
        .layout = .{ .root = world.root },
        .system = world.system.system(),
        .settings = settings,
        .servers = running,
        .task_label = task_label,
        .version = "0.1.0",
        .net = world.fake.net(),
        .now = world.now,
        .newer_release = null,
        .changes = &changes_mod.idle_for_tests,
    };
}

/// The facts with the default settings, nothing running.
fn idleFacts(world: *World) ![]const u8 {
    return facts(lookAt(world, .{}, .stopped, null), .null);
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("\n== expected to find ==\n{s}\n== in ==\n{s}\n==\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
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

fn saveState(world: *World, current: state_mod.State) !void {
    var root = try std.Io.Dir.cwd().openDir(std.testing.io, world.root, .{});
    defer root.close(std.testing.io);
    try state_mod.save(std.testing.io, root, current);
}

/// The file `name` beside the ZZZPSTools folder.
fn read(world: *World, name: []const u8) ![]const u8 {
    return world.tmp.dir.readFileAlloc(std.testing.io, name, world.allocator, .limited(1 << 20));
}

/// The game folder as state.zon names it.
fn gameFolder(world: *World) ![]const u8 {
    return (try world.state()).game.?.folder;
}

/// The build's own thaumiel.dll, as the pretend builds make it.
const normal_dll = "thaumiel.dll";

test "About's button updates ZZZPSTools when it can" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const can = (try newerOf(a, "0.2.1", true)) orelse return error.TestExpectedNewer;
    try std.testing.expectEqualStrings("ZZZPSTools 0.2.1 is available.", can.text);
    try std.testing.expectEqualStrings("Update ZZZPSTools", can.button);
    try std.testing.expectEqualStrings("update.tool", can.call);
    const cannot = (try newerOf(a, "0.2.1", false)) orelse return error.TestExpectedNewer;
    try std.testing.expectEqualStrings("Open the download page", cannot.button);
    try std.testing.expectEqualStrings("release.open", cannot.call);
    try std.testing.expect(try newerOf(a, null, true) == null);
}

test "Settings shows the combat logger part only on Battle-stats with a logger" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(a);
    defer world.deinit();

    // Nothing set up: no logger part, no live audio part.
    try std.testing.expectEqualStrings("{\"theme\":\"follow\",\"show_updates\":true,\"other_updates\":false,\"others_usable\":true,\"version\":\"0.1.0\",\"newer\":null,\"busy\":null,\"logger\":null,\"live_audio\":null,\"held\":null}", try idleFacts(world));

    // Set up on Battle-stats with no logger: still none.
    const game_path = try world.installed();
    try expectContains(try idleFacts(world), "\"logger\":null");

    // A logger dropped into the game folder that nobody has been asked about.
    const bytes = try logger_mod.fakeLogger(a, "CNBetaWin3.3.4", "a");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/thaumiel.dll", .data = bytes });
    try expectContains(try idleFacts(world), "\"logger\":{\"state\":\"unasked\",\"named\":\"CNBetaWin3.3.4\",\"fits\":true,\"has_copy\":false}");

    // Kept: on, with ZZZPSTools' copy.
    try keepLogger(world, bytes);
    try expectContains(try idleFacts(world), "\"logger\":{\"state\":\"on\",\"named\":\"CNBetaWin3.3.4\",\"fits\":true,\"has_copy\":true}");

    // The game is now 3.4.2, which the logger wasn't made for.
    try testing.writeGame(a, io, game_path, "CNBetaWin3.4.2");
    try expectContains(try idleFacts(world), "\"logger\":{\"state\":\"on\",\"named\":\"CNBetaWin3.3.4\",\"fits\":false,\"has_copy\":true}");

    // Upstream remielle never uses it: no logger part, though one is in the game folder.
    var current = try world.state();
    current.active.?.selection.source = .remielle;
    try saveState(world, current);
    try expectContains(try idleFacts(world), "\"logger\":null");
}

test "Settings shows the live audio copy only when there is one, and Delete is off while live audio is on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(a);
    defer world.deinit();
    _ = try world.installed();
    try expectContains(try idleFacts(world), "\"live_audio\":null");

    _ = try testing.writeLiveCopy(a, io, try gameFolder(world));
    try expectContains(try idleFacts(world), "\"live_audio\":{\"copy\":\"20 bytes\",\"on\":false}");

    try world.liveAudioOn(try gameFolder(world));
    try expectContains(try idleFacts(world), "\"live_audio\":{\"copy\":\"20 bytes\",\"on\":true}");

    // Delete the copy refuses while live audio is on, and asks nothing.
    var refused: Recorder = .init(a, &.{});
    try std.testing.expectError(error.Reported, deleteLiveCopy(world.context(&refused), .null));
    try std.testing.expectEqualStrings("failure: Live audio is on, so its copy is in use. Turn live audio off first.\n", refused.log.written());
    try std.testing.expectEqualStrings("", refused.questions.written());
    try std.testing.expectEqualStrings("live sfx", try read(world, "game/live-audio/live/StreamingAssets/Windows/Full/SoundBank_SFX_0.pck"));
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "Settings still shows its facts when the live audio copy can't be read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try World.init(a);
    defer world.deinit();
    _ = try world.installed();
    // A file where the copy's folder should be.
    try world.tmp.dir.createDirPath(std.testing.io, "game/live-audio");
    try world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "game/live-audio/live", .data = "not a folder" });
    const got = try idleFacts(world);
    try expectContains(got, "\"live_audio\":null");
    try expectContains(got, "\"theme\":\"follow\"");
}

test "Settings' buttons are off while servers or a task run, with the reason" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try World.init(a);
    defer world.deinit();

    const Case = struct { servers: menu.Servers, task: ?[]const u8, busy: []const u8 };
    for ([_]Case{
        .{ .servers = .stopped, .task = null, .busy = "null" },
        .{ .servers = .terminal, .task = null, .busy = "\"The servers are running. Stop them in the command-line window they were started from first.\"" },
        .{ .servers = .here, .task = null, .busy = "\"The servers are running. Stop them on Play first.\"" },
        .{ .servers = .stopped, .task = "Update", .busy = "\"Update is running. Wait for it to finish first.\"" },
        // Servers running outlast a task, so they're the reason given.
        .{ .servers = .here, .task = "Update", .busy = "\"The servers are running. Stop them on Play first.\"" },
    }) |case| {
        const got = try facts(lookAt(world, .{}, case.servers, case.task), .null);
        try expectContains(got, try std.fmt.allocPrint(a, "\"busy\":{s},", .{case.busy}));
    }

    // The settings themselves: Updates for other servers can be used only with Show new updates on.
    const own = try facts(lookAt(world, .{ .theme = .dark, .show_updates = false, .other_updates = true }, .stopped, null), .null);
    try expectContains(own, "{\"theme\":\"dark\",\"show_updates\":false,\"other_updates\":true,\"others_usable\":false,\"version\":\"0.1.0\",");
}

test "Switch to the normal thaumiel.dll from Settings keeps a copy of the logger" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(a);
    defer world.deinit();
    _ = try world.installed();
    const bytes = try logger_mod.fakeLogger(a, "CNBetaWin3.3.4", "a");
    try keepLogger(world, bytes);
    // Kept before ZZZPSTools made copies: only the game folder has it.
    try world.tmp.dir.deleteFile(io, "ZZZPSTools/logger/thaumiel.dll");

    var recorder: Recorder = .init(a, &.{});
    try loggerOff(world.context(&recorder), .null);
    try std.testing.expectEqualStrings("info: The combat logger is off. `ZZZPSTools run --logger` turns it back on.\n", recorder.log.written());
    try std.testing.expectEqualStrings("", recorder.questions.written());
    try std.testing.expectEqualStrings(normal_dll, try read(world, "game/thaumiel.dll"));
    try std.testing.expect(!(try world.state()).combat_logger);
    try std.testing.expectEqualSlices(u8, bytes, try read(world, "ZZZPSTools/logger/thaumiel.dll"));
    // The lock went with the task.
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
    try expectContains(try idleFacts(world), "\"logger\":{\"state\":\"off\",\"named\":\"CNBetaWin3.3.4\",\"fits\":true,\"has_copy\":true}");
}

test "Turn it on from Settings brings the logger back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try World.init(a);
    defer world.deinit();
    _ = try world.installed();
    const bytes = try logger_mod.fakeLogger(a, "CNBetaWin3.3.4", "a");
    try keepLogger(world, bytes);
    var off: Recorder = .init(a, &.{});
    try loggerOff(world.context(&off), .null);
    try std.testing.expectEqualStrings(normal_dll, try read(world, "game/thaumiel.dll"));

    var recorder: Recorder = .init(a, &.{});
    try loggerOn(world.context(&recorder), .null);
    try std.testing.expectEqualStrings("", recorder.questions.written());
    try std.testing.expect(recorder.saw("success: The combat logger is on.\n"));
    try std.testing.expectEqualSlices(u8, bytes, try read(world, "game/thaumiel.dll"));
    try std.testing.expect((try world.state()).combat_logger);
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
    try expectContains(try idleFacts(world), "\"logger\":{\"state\":\"on\",");

    // Already on: nothing changes, and it says so.
    var again: Recorder = .init(a, &.{});
    try loggerOn(world.context(&again), .null);
    try std.testing.expectEqualStrings("success: The combat logger is on.\n", again.log.written());
}

test "Turn it on offers Node.js, and a Cancel there is a No" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]bool{ true, false }) |answer| {
        const world = try World.init(a);
        defer world.deinit();
        _ = try world.installed();
        try keepLogger(world, try logger_mod.fakeLogger(a, "CNBetaWin3.3.4", "a"));
        var off: Recorder = .init(a, &.{});
        try loggerOff(world.context(&off), .null);
        world.system.no_node = true;
        try testing.addNode(a, std.testing.io, &world.fake, try world.at("scratch"), &testing.node_files);

        var recorder: Recorder = .init(a, &.{.{ .yes_no = answer }});
        try loggerOn(world.context(&recorder), .null);
        try std.testing.expect(recorder.finished());
        try std.testing.expect(recorder.asked("Download Node.js 26.15.1"));
        try std.testing.expect(recorder.hinted("cancel_is_no"));
        const said = recorder.log.written();
        try std.testing.expect(std.mem.endsWith(u8, said, "success: The combat logger is on.\n"));
        const node_exe = try std.fs.path.join(a, &.{ try gameFolder(world), "Combat Logs", ".tools", "node", "node.exe" });
        if (answer) {
            try std.Io.Dir.cwd().access(std.testing.io, node_exe, .{});
            try std.testing.expect(!recorder.saw("warning: The combat logger needs Node.js"));
        } else {
            try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, node_exe, .{}));
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, said, "warning: The combat logger needs Node.js"));
        }
    }
}

/// A world with a kept logger, on a PC without Node.js that can download it.
fn keptWithoutNode(a: std.mem.Allocator) !*World {
    const world = try World.init(a);
    errdefer world.deinit();
    _ = try world.installed();
    try keepLogger(world, try logger_mod.fakeLogger(a, "CNBetaWin3.3.4", "a"));
    world.system.no_node = true;
    try testing.addNode(a, std.testing.io, &world.fake, try world.at("scratch"), &testing.node_files);
    return world;
}

test "a Stop at Settings' Node.js offer still says the logger is on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try keptWithoutNode(a);
    defer world.deinit();
    try world.fake.failWith("https://nodejs.org/", .{ .err = error.Interrupted }, 1);
    var recorder: Recorder = .init(a, &.{});
    try std.testing.expectError(error.Interrupted, loggerOn(world.context(&recorder), .null));
    try std.testing.expect(std.mem.endsWith(u8, recorder.log.written(), "success: The combat logger is on.\n"));
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "Settings asks about Node.js only when a logger goes in" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const world = try keptWithoutNode(a);
    defer world.deinit();
    const file = try world.at("newer.dll");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = try logger_mod.fakeLogger(a, "CNBetaWin3.3.4", "b") });

    var newer: Recorder = .init(a, &.{ .{ .text = file }, .{ .yes_no = false } });
    try loggerFile(world.context(&newer), .null);
    try std.testing.expect(newer.finished());
    try std.testing.expect(newer.asked("Download Node.js"));

    // The logger gone, with no copy, and no file given: nothing goes in.
    try world.tmp.dir.deleteFile(io, "game/thaumiel.dll");
    try world.tmp.dir.deleteFile(io, "ZZZPSTools/logger/thaumiel.dll");
    var nothing: Recorder = .init(a, &.{.{ .text = "" }});
    try loggerOn(world.context(&nothing), .null);
    try std.testing.expect(nothing.finished());
    try std.testing.expect(!nothing.asked("Node.js"));
    try std.testing.expect(!nothing.saw("Node.js"));
}

test "Turn it on from Settings says it's on only when it is: a missing logger and no file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(a);
    defer world.deinit();
    _ = try world.installed();
    try keepLogger(world, try logger_mod.fakeLogger(a, "CNBetaWin3.3.4", "a"));
    // Kept, then gone from the game folder, with no copy to bring back.
    try world.tmp.dir.deleteFile(io, "game/thaumiel.dll");
    try world.tmp.dir.deleteFile(io, "ZZZPSTools/logger/thaumiel.dll");
    try expectContains(try idleFacts(world), "\"logger\":{\"state\":\"gone\",");
    const state_before = try read(world, "ZZZPSTools/state.zon");

    var recorder: Recorder = .init(a, &.{.{ .text = "" }});
    try loggerOn(world.context(&recorder), .null);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Combat logger file (its thaumiel.dll), or Enter to skip"));
    try std.testing.expectEqualStrings("info: The combat logger stays off.\n", recorder.log.written());
    try std.testing.expect(!world.exists("game/thaumiel.dll"));
    try std.testing.expectEqualStrings(state_before, try read(world, "ZZZPSTools/state.zon"));
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "Turn it on from Settings says it's on only when it is: a missing logger and a no" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(a);
    defer world.deinit();
    _ = try world.installed();
    // Kept, then gone from the game folder; its copy was made for an older game.
    try keepLogger(world, try logger_mod.fakeLogger(a, "CNBetaWin3.3.3", "a"));
    try world.tmp.dir.deleteFile(io, "game/thaumiel.dll");
    const state_before = try read(world, "ZZZPSTools/state.zon");

    var recorder: Recorder = .init(a, &.{.{ .yes_no = false }});
    try loggerOn(world.context(&recorder), .null);
    try std.testing.expect(recorder.finished());
    try std.testing.expectEqualStrings("Turn it on anyway? [no]\n", recorder.questions.written());
    try std.testing.expect(recorder.saw("warning: It was made for CNBetaWin3.3.3, but the game is CNBetaWin3.3.4, so it will switch itself off.\n"));
    try std.testing.expect(!recorder.saw("The combat logger is on."));
    try std.testing.expect(!world.exists("game/thaumiel.dll"));
    try std.testing.expectEqualStrings(state_before, try read(world, "ZZZPSTools/state.zon"));
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "Use a newer file from Settings checks its version and puts it in" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(a);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.writeGame(a, io, game_path, "CNBetaWin3.4.2");
    const bytes = try logger_mod.fakeLogger(a, "CNBetaWin3.4.1", "b");
    const file = try world.at("newer.dll");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = bytes });

    // No: nothing goes in.
    var refused: Recorder = .init(a, &.{ .{ .text = file }, .{ .yes_no = false } });
    try loggerFile(world.context(&refused), .null);
    try std.testing.expect(refused.finished());
    try std.testing.expect(refused.asked("Turn it on anyway? [no]"));
    try std.testing.expect(refused.saw("warning: It was made for CNBetaWin3.4.1, but the game is CNBetaWin3.4.2, so it will switch itself off.\n"));
    try std.testing.expect(refused.saw("info: A logger made for CNBetaWin3.4.2 can be dropped into the game folder, or given to `ZZZPSTools setup`.\n"));
    try std.testing.expect(!refused.saw("The combat logger is on."));
    try std.testing.expectEqualStrings(normal_dll, try read(world, "game/thaumiel.dll"));
    try std.testing.expect(!(try world.state()).combat_logger);
    try std.testing.expect(!world.exists("ZZZPSTools/logger/thaumiel.dll"));

    // Yes: it goes in, with its copy, and the answer is remembered for this game version.
    var recorder: Recorder = .init(a, &.{ .{ .text = file }, .{ .yes_no = true } });
    try loggerFile(world.context(&recorder), .null);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Combat logger file (its thaumiel.dll), or Enter to skip"));
    try std.testing.expect(recorder.asked("Turn it on anyway? [no]"));
    try std.testing.expect(recorder.saw("success: The combat logger is on.\n"));
    try std.testing.expectEqualSlices(u8, bytes, try read(world, "game/thaumiel.dll"));
    try std.testing.expectEqualSlices(u8, bytes, try read(world, "ZZZPSTools/logger/thaumiel.dll"));
    const saved = try world.state();
    try std.testing.expect(saved.combat_logger);
    try std.testing.expectEqualStrings("CNBetaWin3.4.2", saved.logger_answered);
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "Use a newer file, then an empty answer, changes nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try World.init(a);
    defer world.deinit();
    _ = try world.installed();
    const bytes = try logger_mod.fakeLogger(a, "CNBetaWin3.3.4", "a");
    try keepLogger(world, bytes);
    const state_before = try read(world, "ZZZPSTools/state.zon");

    var recorder: Recorder = .init(a, &.{.{ .text = "" }});
    try loggerFile(world.context(&recorder), .null);
    try std.testing.expect(recorder.finished());
    // The kept logger is still there, and still on.
    try std.testing.expectEqualStrings("info: The combat logger stays as it was.\nsuccess: The combat logger is on.\n", recorder.log.written());
    try std.testing.expectEqualStrings(state_before, try read(world, "ZZZPSTools/state.zon"));
    try std.testing.expectEqualSlices(u8, bytes, try read(world, "game/thaumiel.dll"));
    try std.testing.expectEqualSlices(u8, bytes, try read(world, "ZZZPSTools/logger/thaumiel.dll"));
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "Delete the copy asks first; no keeps it, yes deletes it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(a);
    defer world.deinit();
    _ = try world.installed();
    const folder = try gameFolder(world);
    _ = try testing.writeLiveCopy(a, io, folder);
    var current = try world.state();
    current.live_audio = .{ .on = false, .live_folder = try world.at("Live"), .game_folder = folder };
    try saveState(world, current);
    const question = "Delete the live audio copy (20 bytes)? Turning live audio on again copies it again. [no]\n";

    var kept: Recorder = .init(a, &.{.{ .yes_no = false }});
    try deleteLiveCopy(world.context(&kept), .null);
    try std.testing.expect(kept.finished());
    try std.testing.expectEqualStrings(question, kept.questions.written());
    try std.testing.expectEqualStrings("", kept.log.written());
    try std.testing.expectEqualStrings("live sfx", try read(world, "game/live-audio/live/StreamingAssets/Windows/Full/SoundBank_SFX_0.pck"));
    try std.testing.expect(world.exists("game/live-audio/beta/Windows/Full/SoundBank_SFX_0.pck"));

    var deleted: Recorder = .init(a, &.{.{ .yes_no = true }});
    try deleteLiveCopy(world.context(&deleted), .null);
    try std.testing.expect(deleted.finished());
    try std.testing.expectEqualStrings(question, deleted.questions.written());
    try std.testing.expectEqualStrings("success: The live audio copy is deleted.\n", deleted.log.written());
    try std.testing.expect(!world.exists("game/live-audio/live"));
    try std.testing.expect(!world.exists("game/live-audio/beta"));
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
    // Live audio still knows the live game, so turning it on again copies it again.
    const live = (try world.state()).live_audio.?;
    try std.testing.expect(!live.on);
    try std.testing.expectEqualStrings(try world.at("Live"), live.live_folder);
    try expectContains(try idleFacts(world), "\"live_audio\":null");

    // Nothing left to delete.
    var again: Recorder = .init(a, &.{});
    try std.testing.expectError(error.Reported, deleteLiveCopy(world.context(&again), .null));
    try std.testing.expectEqualStrings("failure: There's no live audio copy to delete.\n", again.log.written());
}

test "Delete the copy refuses while the LiveAudio script's session holds it, in the window's words" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(a);
    defer world.deinit();
    _ = try world.installed();
    // The script's copy, swapped in, and live audio never set up in ZZZPSTools: Settings
    // shows the copy, off.
    const p = try testing.leaveLiveAudioIn(a, io, try gameFolder(world));
    try expectContains(try idleFacts(world), "\"live_audio\":{\"copy\":\"8 bytes\",\"on\":false}");

    var recorder: Recorder = .init(a, &.{});
    try std.testing.expectError(error.Reported, deleteLiveCopy(world.context(&recorder), .null));
    const said = "The LiveAudio script's live audio is still in the game folder. Run its RESTORE beta audio.cmd first (or turn on live audio in ZZZPSTools with `ZZZPSTools live-audio on`).";
    try std.testing.expectEqualStrings("failure: " ++ said ++ "\n", recorder.log.written());
    try std.testing.expectEqualStrings("", recorder.questions.written());
    // The window says it without the command.
    const shown = (try wording.forWindow(a, wording.rows, said)) orelse return error.NoWindowWords;
    try std.testing.expectEqualStrings("The LiveAudio script's live audio is still in the game folder. Run its RESTORE beta audio.cmd first, then try again.", shown.text);
    // The copy, the beta's store and the swap are as the script left them.
    try std.testing.expectEqualStrings("live sfx", try read(world, "game/live-audio/live/StreamingAssets/Windows/Full/SoundBank_SFX_0.pck"));
    try std.testing.expect(world.exists("game/live-audio/beta/Windows/Full/SoundBank_SFX_0.pck"));
    try std.testing.expect(world.exists("game/live-audio/session-persistent.txt"));
    try std.testing.expectEqualStrings("live sfx", try testing.liveAudioSfx(a, io, p));
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "Settings' tasks refuse while another command holds run.lock" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(a);
    defer world.deinit();
    _ = try world.installed();
    const bytes = try logger_mod.fakeLogger(a, "CNBetaWin3.3.4", "a");
    try keepLogger(world, bytes);
    _ = try testing.writeLiveCopy(a, io, try gameFolder(world));
    const held = ".{ .command = .update, .pid = 900, .program = \"ZZZPSTools.exe\" }";
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/run.lock", .data = held });
    world.system.others = &.{.{ .pid = 900, .name = "ZZZPSTools.exe" }};
    const state_before = try read(world, "ZZZPSTools/state.zon");

    for ([_]*const fn (setup.Context, std.json.Value) anyerror!void{ &loggerOn, &loggerOff, &loggerFile, &deleteLiveCopy }) |task| {
        var recorder: Recorder = .init(a, &.{});
        try std.testing.expectError(error.Reported, task(world.context(&recorder), .null));
        try std.testing.expectEqualStrings("failure: `ZZZPSTools update` is running in another window. Wait for it to finish, then try again.\n", recorder.log.written());
        try std.testing.expectEqualStrings("", recorder.questions.written());
    }
    try std.testing.expectEqualStrings(state_before, try read(world, "ZZZPSTools/state.zon"));
    try std.testing.expectEqualStrings(held, try read(world, "ZZZPSTools/run.lock"));
    try std.testing.expectEqualSlices(u8, bytes, try read(world, "game/thaumiel.dll"));
    try std.testing.expectEqualStrings("live sfx", try read(world, "game/live-audio/live/StreamingAssets/Windows/Full/SoundBank_SFX_0.pck"));
}

test "Settings' tasks refuse in the window's words before anything changes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try World.init(a);
    defer world.deinit();
    const tasks = [_]*const fn (setup.Context, std.json.Value) anyerror!void{ &loggerOn, &loggerOff, &loggerFile, &deleteLiveCopy };

    // Not set up.
    for (tasks) |task| {
        var recorder: Recorder = .init(a, &.{});
        try std.testing.expectError(error.Reported, task(world.context(&recorder), .null));
        try std.testing.expectEqualStrings("failure: ZZZPSTools isn't set up yet.\n", recorder.log.written());
        try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
        try std.testing.expect(!world.exists("ZZZPSTools/state.zon"));
    }

    // Upstream remielle: the logger's buttons refuse, and the game folder keeps the normal file.
    _ = try world.installed();
    var current = try world.state();
    current.active.?.selection.source = .remielle;
    try saveState(world, current);
    const state_before = try read(world, "ZZZPSTools/state.zon");
    for (tasks[0..3]) |task| {
        var recorder: Recorder = .init(a, &.{});
        try std.testing.expectError(error.Reported, task(world.context(&recorder), .null));
        try std.testing.expectEqualStrings("failure: The combat logger works only with Battle-stats.\n", recorder.log.written());
        try std.testing.expectEqualStrings("", recorder.questions.written());
    }
    try std.testing.expectEqualStrings(state_before, try read(world, "ZZZPSTools/state.zon"));
    try std.testing.expectEqualStrings(normal_dll, try read(world, "game/thaumiel.dll"));
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

/// Makes the installed world a Kaysanrooms one, as Setup leaves it.
fn makeKaysanrooms(world: *World) !void {
    var current = try world.state();
    current.active.?.selection.source = .kaysanrooms;
    try saveState(world, current);
}

test "Settings on Kaysanrooms offers the live voices" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(a);
    defer world.deinit();
    _ = try world.installed();
    // Other servers with no copy: no section.
    try expectContains(try idleFacts(world), "\"live_audio\":null");
    try makeKaysanrooms(world);
    // Even with no kept copy.
    const empty = try idleFacts(world);
    try expectContains(empty, "\"live_audio\":{\"copy\":null,\"on\":false,\"imports\":true,");
    // With one, its size shows.
    _ = try testing.writeLiveCopy(a, io, try gameFolder(world));
    try expectContains(try idleFacts(world), "\"copy\":\"20 bytes\",\"on\":false,\"imports\":true");
}

test "Settings on Kaysanrooms shows the logger as part of it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try World.init(a);
    defer world.deinit();
    _ = try world.installed();
    try expectContains(try idleFacts(world), "\"logger\":null");
    try makeKaysanrooms(world);
    try expectContains(try idleFacts(world), "\"logger\":{\"state\":\"bundled\",\"note\":\"Part of Kaysanrooms: its patch brings its own combat logger, so there's nothing to switch here.\"}");
    // The buttons refuse there too.
    var recorder: Recorder = .init(a, &.{});
    try std.testing.expectError(error.Reported, loggerOn(world.context(&recorder), .null));
    try std.testing.expect(recorder.saw("failure: The combat logger works only with Battle-stats."));
}

test "voices.import clears a leftover live-audio on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(a);
    defer world.deinit();
    _ = try world.installed();
    try makeKaysanrooms(world);
    _ = try testing.writeLiveCopy(a, io, try gameFolder(world));
    var current = try world.state();
    current.live_audio = .{ .on = true, .live_folder = "", .game_folder = try gameFolder(world) };
    try saveState(world, current);
    var recorder: Recorder = .init(a, &.{.{ .yes_no = true }});
    try voicesImport(world.context(&recorder), .null);
    try std.testing.expect(!(try world.state()).live_audio.?.on);
}

test "voices.import puts them in" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(a);
    defer world.deinit();
    _ = try world.installed();
    var none: Recorder = .init(a, &.{});
    try std.testing.expectError(error.Reported, voicesImport(world.context(&none), .null));
    try std.testing.expectEqualStrings("failure: Only Kaysanrooms puts in the live game's voices.\n", none.log.written());

    try makeKaysanrooms(world);
    _ = try testing.writeLiveCopy(a, io, try gameFolder(world));
    var recorder: Recorder = .init(a, &.{.{ .yes_no = true }});
    try voicesImport(world.context(&recorder), .null);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("info: " ++ voiceimport.words.voices_note ++ "\n"));
    try std.testing.expect(recorder.asked(voiceimport.words.question));
    try std.testing.expect(recorder.saw("success: Put in "));
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));

    // While another command holds run.lock it refuses.
    const held = ".{ .command = .update, .pid = 900, .program = \"ZZZPSTools.exe\" }";
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/run.lock", .data = held });
    world.system.others = &.{.{ .pid = 900, .name = "ZZZPSTools.exe" }};
    var busy: Recorder = .init(a, &.{});
    try std.testing.expectError(error.Reported, voicesImport(world.context(&busy), .null));
    try std.testing.expectEqualStrings("failure: `ZZZPSTools update` is running in another window. Wait for it to finish, then try again.\n", busy.log.written());
}

test "Settings shows held voices, and deletes them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(a);
    defer world.deinit();
    _ = try world.installed();
    try expectContains(try idleFacts(world), "\"held\":null");
    // On another server they show at once: Setup has just said they can be deleted here.
    const p = try heldvoices.pretendHeld(a, io, try gameFolder(world));
    try expectContains(try idleFacts(world), "\"held\":\"12 bytes\"");
    // On Kaysanrooms only while they take space: the game has them too.
    try makeKaysanrooms(world);
    try expectContains(try idleFacts(world), "\"held\":null");
    try std.Io.Dir.cwd().deleteTree(io, try std.fs.path.join(a, &.{ p.persistent, "Windows" }));
    try expectContains(try idleFacts(world), "\"held\":\"12 bytes\"");
    var recorder: Recorder = .init(a, &.{.{ .yes_no = true }});
    try voicesDelete(world.context(&recorder), .null);
    try expectContains(try idleFacts(world), "\"held\":null");
}
