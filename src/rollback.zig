//! `ZZZPSTools rollback`: switch back to the previous build (spec section 9.2). Only when
//! the game is still the client version that build is for, because an update of the game can't be undone.

const std = @import("std");
const catalog = @import("catalog.zig");
const zift = @import("zift");
const game = @import("game.zig");
const lock = @import("lock.zig");
const loggersetup = @import("loggersetup.zig");
const servers = @import("servers.zig");
const livesetup = @import("livesetup.zig");
const setup = @import("setup.zig");
const state_mod = @import("state.zig");

pub fn run(ctx: setup.Context) !void {
    const io = ctx.io;
    var root = try std.Io.Dir.cwd().openDir(io, ctx.layout.root, .{});
    defer root.close(io);
    var current = try state_mod.load(ctx.allocator, io, root);
    const active = current.active orelse return notSetUp(ctx);
    const installed = current.game orelse return notSetUp(ctx);
    try servers.takeLock(setup.lockContext(ctx, current), root, .rollback);
    defer lock.release(ctx.allocator, io, root, ctx.program.pid);
    try livesetup.settle(ctx.allocator, io, ctx.events, ctx.system, current);
    try game.refuseUnfinished(io, ctx.events, installed.folder);

    const previous = current.previous orelse {
        sayReason(ctx, .no_previous);
        return error.Reported;
    };
    const wanted = previous.selection.client_version;
    const client = try setup.clientVersion(ctx, installed.folder);
    if (!std.mem.eql(u8, client, wanted)) {
        sayReason(ctx, .{ .other_version = .{ .wanted = wanted, .game = client } });
        ctx.events.say(.info, "To go back anyway, restore the game folder from a backup, then run `ZZZPSTools setup`.", .{});
        return error.Reported;
    }
    const build_dir = try ctx.layout.path(ctx.allocator, &.{ "builds", previous.folder });
    if (!try setup.buildComplete(ctx, build_dir)) {
        sayReason(ctx, .{ .incomplete = previous.folder });
        return error.Reported;
    }

    // Upstream never uses the logger (gui-design spec 10): its copy is made sure of first, then
    // the normal thaumiel.dll replaces it.
    const to_upstream = previous.selection.source != .battlestats;
    const logger_out = to_upstream and try loggersetup.keepForUpstream(setup.loggerContext(ctx), current, installed.folder);

    ctx.events.say(.info, "Installing the previous build's patch into the game folder...", .{});
    ctx.events.hint(.changing);
    const patch_dir = try std.fs.path.join(ctx.allocator, &.{ build_dir, "patch" });
    const patch = game.installPatch(ctx.allocator, io, patch_dir, installed.folder, if (to_upstream) null else state_mod.loggerHash(current)) catch |err| switch (err) {
        error.PatchFilesMissing => return game.explainAntivirus(ctx.events, installed.folder, ctx.layout.root, null),
        else => |e| return e,
    };
    current.patch_files = patch.files;
    current.combat_logger = patch.logger_kept;
    // Going back to a commit that isn't the branch's newest is staying there on purpose (spec 3.6).
    var back = previous;
    back.picked = !catalog.isNewest(current.heads, previous.selection);
    current.active = back;
    current.previous = active;
    current.game = .{ .folder = installed.folder, .exe_name = previous.selection.exe_name };
    current.stepped = null;
    try state_mod.save(io, root, current);
    if (logger_out) loggersetup.sayUpstream(setup.loggerContext(ctx));
    if (patch.logger_gone) _ = try loggersetup.offerBack(setup.loggerContext(ctx), root, &current, .{
        .game = current.game.?,
        .game_version = client,
        .patch_dir = patch_dir,
    });
    const s = previous.selection;
    ctx.events.say(.success, "Switched back to the previous build: {s} for {s} (server commit {s}, patch commit {s}).", .{ s.source.title(), s.client_version, short(s.server.commit), short(s.patch.commit) });
    ctx.events.say(.info, "Run `ZZZPSTools rollback` again to switch to the other build.", .{});
    if (back.picked) ctx.events.say(.info, "`ZZZPSTools update` will offer to stay on this commit.", .{});
}

/// Whether `run` can switch back, and why not, in its order.
pub const Verdict = union(enum) {
    can: state_mod.Build,
    /// An update was stopped part-way (game.zig words it).
    unfinished,
    no_previous,
    /// Zift can't tell the game's version; the game folder.
    game_unknown: []const u8,
    other_version: struct { wanted: []const u8, game: []const u8 },
    /// The previous build's folder under builds\.
    incomplete: []const u8,
};

/// `run`'s rule: unfinished, then no previous build, then a game it can't read, then another
/// version, then an incomplete build. `game_version` null: Zift couldn't tell.
pub fn decide(previous: ?state_mod.Build, unfinished: bool, folder: []const u8, game_version: ?[]const u8, complete: bool) Verdict {
    if (unfinished) return .unfinished;
    const prev = previous orelse return .no_previous;
    const client = game_version orelse return .{ .game_unknown = folder };
    if (!std.mem.eql(u8, client, prev.selection.client_version)) return .{ .other_version = .{ .wanted = prev.selection.client_version, .game = client } };
    if (!complete) return .{ .incomplete = prev.folder };
    return .{ .can = prev };
}

/// The failure line `run` says for `verdict` (`game_unknown`: setup.clientVersion's line); null for `.can` and `.unfinished`.
pub fn reasonText(allocator: std.mem.Allocator, verdict: Verdict) !?[]const u8 {
    return switch (verdict) {
        .can, .unfinished => null,
        .no_previous => "There's no previous build to go back to. One is kept when `ZZZPSTools update` or `ZZZPSTools setup` installs another.",
        .game_unknown => |folder| try std.fmt.allocPrint(allocator, "Can't tell which version the game in {s} is.", .{folder}),
        .other_version => |v| try std.fmt.allocPrint(allocator, "The previous build is for {s}, but the game is now {s}. An update of the game can't be undone, so ZZZPSTools can't go back.", .{ v.wanted, v.game }),
        .incomplete => |folder| try std.fmt.allocPrint(allocator, "The previous build in builds\\{s} is incomplete, so ZZZPSTools can't go back to it. Run `ZZZPSTools setup` to install that version again.", .{folder}),
    };
}

/// Go back's verdict, read without the lock and without saying anything.
pub fn look(ctx: setup.Context, current: state_mod.State) !Verdict {
    const installed = current.game orelse return .no_previous;
    const unfinished = if (zift.unfinishedUpdateKind(ctx.io, installed.folder)) |kind| kind != null else |_| true;
    const version: ?[]const u8 = blk: {
        const identity = zift.detectIdentity(ctx.allocator, ctx.io, installed.folder) catch break :blk null;
        const found = identity orelse break :blk null;
        break :blk if (found.version.len == 0) null else found.version;
    };
    const complete = if (current.previous) |previous|
        try setup.buildComplete(ctx, try ctx.layout.path(ctx.allocator, &.{ "builds", previous.folder }))
    else
        false;
    return decide(current.previous, unfinished, installed.folder, version, complete);
}

fn sayReason(ctx: setup.Context, verdict: Verdict) void {
    const text = (reasonText(ctx.allocator, verdict) catch null) orelse return;
    ctx.events.say(.failure, "{s}", .{text});
}

fn notSetUp(ctx: setup.Context) error{Reported} {
    ctx.events.say(.failure, "ZZZPSTools isn't set up yet. Run `ZZZPSTools setup` first.", .{});
    return error.Reported;
}

fn short(commit: []const u8) []const u8 {
    return commit[0..@min(12, commit.len)];
}

const testing = @import("testing.zig");
const update = @import("update.zig");
const logger = @import("logger.zig");
const net = @import("net.zig");
const Recorder = @import("events.zig").Recorder;
const liveaudio = @import("liveaudio.zig");
const layout_mod = @import("layout.zig");
const World = setup.World;

const newer_server = "8888888888888888888888888888888888888888";
const newer_patch = "9999999999999999999999999999999999999999";

test "rollback clears a record of an update in steps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    try testing.addNewerBattlestats(allocator, &world.fake, newer_server, newer_patch, "CNBetaWin3.3.4");
    var updating: Recorder = .init(allocator, &.{.{ .choose = 1 }});
    try update.run(world.context(&updating), &.{});
    var current = try world.state();
    current.stepped = .{ .selection = current.active.?.selection, .from = "CNBetaWin3.3.1", .to = "CNBetaWin3.3.2" };
    var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
    defer root.close(io);
    try state_mod.save(io, root, current);

    var recorder: Recorder = .init(allocator, &.{});
    try run(world.context(&recorder));
    try std.testing.expect((try world.state()).stepped == null);
}

test "rollback switches to the previous build, and again switches back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    const first = (try world.state()).active.?.folder;
    try testing.addNewerBattlestats(allocator, &world.fake,newer_server, newer_patch, "CNBetaWin3.3.4");
    var updating: Recorder = .init(allocator, &.{.{ .choose = 1 }});
    try update.run(world.context(&updating), &.{});
    const second = (try world.state()).active.?.folder;
    // A patch file changed since: rolling back installs the previous build's again.
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/thaumiel.dll", .data = "changed" });

    var recorder: Recorder = .init(allocator, &.{});
    try run(world.context(&recorder));
    try std.testing.expect(recorder.saw("success: Switched back to the previous build: Battle-stats (adds combat logs) for CNBetaWin3.3.4 (server commit 111111111111, patch commit 444444444444)."));
    // Saves on both versions was never tested, so it isn't claimed (release spec 6.6).
    try std.testing.expect(recorder.saw("Run `ZZZPSTools rollback` again to switch to the other build.\n"));
    try std.testing.expect(!recorder.saw("aves work"));
    const back = try world.state();
    try std.testing.expectEqualStrings(first, back.active.?.folder);
    try std.testing.expectEqualStrings(second, back.previous.?.folder);
    // The head is the newer commit, so going back to the old one is picking it on purpose.
    try std.testing.expect(back.active.?.picked);
    try std.testing.expect(recorder.saw("`ZZZPSTools update` will offer to stay on this commit."));
    try std.testing.expectEqual(@as(?game.PatchProblem, null), try game.checkPatch(allocator, io, game_path, back.patch_files));
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));

    var again: Recorder = .init(allocator, &.{});
    try run(world.context(&again));
    try std.testing.expectEqualStrings(second, (try world.state()).active.?.folder);
    try std.testing.expect(!(try world.state()).active.?.picked);
    try std.testing.expect(!again.saw("will offer to stay on this commit."));
    try std.testing.expectEqual(@as(usize, 4), world.builds.runs);
}

test "a kept logger survives update and rollback" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    const dll = try logger.fakeDll(allocator, &.{ "capture_battle_awake", "capture_battle_destroy" });
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/thaumiel.dll", .data = dll });
    const sha = try net.sha256File(io, try std.fs.path.join(allocator, &.{ game_path, "thaumiel.dll" }));
    var current = try world.state();
    var files: std.ArrayList(state_mod.FileHash) = .empty;
    for (current.patch_files) |file| {
        try files.append(allocator, if (std.mem.eql(u8, file.name, "thaumiel.dll")) .{ .name = file.name, .sha256 = &sha } else file);
    }
    current.patch_files = files.items;
    current.combat_logger = true;
    var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
    try state_mod.save(io, root, current);
    root.close(io);

    try testing.addNewerBattlestats(allocator, &world.fake,newer_server, newer_patch, "CNBetaWin3.3.4");
    var updating: Recorder = .init(allocator, &.{.{ .choose = 1 }});
    try update.run(world.context(&updating), &.{});
    try std.testing.expectEqualSlices(u8, dll, try world.tmp.dir.readFileAlloc(io, "game/thaumiel.dll", allocator, .limited(1 << 20)));
    try std.testing.expect((try world.state()).combat_logger);

    var recorder: Recorder = .init(allocator, &.{});
    try run(world.context(&recorder));
    try std.testing.expect(recorder.saw("success: Switched back to the previous build"));
    try std.testing.expectEqualSlices(u8, dll, try world.tmp.dir.readFileAlloc(io, "game/thaumiel.dll", allocator, .limited(1 << 20)));
    try std.testing.expect((try world.state()).combat_logger);
}

test "update and rollback ask about a kept logger that's gone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    const dll = try logger.fakeLogger(allocator, "CNBetaWin3.3.4", "a");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/thaumiel.dll", .data = dll });
    const sha = try net.sha256File(io, try std.fs.path.join(allocator, &.{ game_path, "thaumiel.dll" }));
    var current = try world.state();
    current.patch_files = try logger.recorded(allocator, current.patch_files, &sha);
    current.combat_logger = true;
    var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
    try state_mod.save(io, root, current);
    root.close(io);
    try world.tmp.dir.createDirPath(io, "ZZZPSTools/logger");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/logger/thaumiel.dll", .data = dll });

    try world.tmp.dir.deleteFile(io, "game/thaumiel.dll");
    try testing.addNewerBattlestats(allocator, &world.fake, newer_server, newer_patch, "CNBetaWin3.3.4");
    var updating: Recorder = .init(allocator, &.{ .{ .choose = 1 }, .{ .yes_no = true } });
    try update.run(world.context(&updating), &.{});
    try std.testing.expect(updating.finished());
    try std.testing.expect(updating.saw("warning: The combat logger is missing from the game folder.\n"));
    try std.testing.expect(updating.asked("Put the combat logger back? [yes]"));
    try std.testing.expectEqualSlices(u8, dll, try world.tmp.dir.readFileAlloc(io, "game/thaumiel.dll", allocator, .limited(1 << 20)));
    try std.testing.expect((try world.state()).combat_logger);

    try world.tmp.dir.deleteFile(io, "game/thaumiel.dll");
    var rolling: Recorder = .init(allocator, &.{.{ .yes_no = false }});
    try run(world.context(&rolling));
    try std.testing.expect(rolling.finished());
    try std.testing.expect(rolling.asked("Put the combat logger back? [yes]"));
    try std.testing.expect(!std.mem.eql(u8, dll, try world.tmp.dir.readFileAlloc(io, "game/thaumiel.dll", allocator, .limited(1 << 20))));
    try std.testing.expect(!(try world.state()).combat_logger);
}

/// Battle-stats active with the logger `dll` kept in the game folder and no copy of it, and
/// Upstream remielle as the previous build.
fn loggerWithUpstreamBehind(world: *World, allocator: std.mem.Allocator, dll: []const u8) !void {
    const io = std.testing.io;
    const game_path = try world.installed();
    var upstream: Recorder = .init(allocator, &.{ .{ .choose = 1 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .yes_no = false } });
    try setup.run(world.context(&upstream));
    var back: Recorder = .init(allocator, &.{});
    try run(world.context(&back));
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/thaumiel.dll", .data = dll });
    const sha = try net.sha256File(io, try std.fs.path.join(allocator, &.{ game_path, "thaumiel.dll" }));
    var current = try world.state();
    if (current.active.?.selection.source != .battlestats) return error.NotBattlestats;
    current.patch_files = try logger.recorded(allocator, current.patch_files, &sha);
    current.combat_logger = true;
    var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
    defer root.close(io);
    try state_mod.save(io, root, current);
}

test "rolling back to Upstream puts the normal thaumiel.dll in, and back to Battle-stats leaves the logger off" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const dll = try logger.fakeLogger(allocator, "CNBetaWin3.3.4", "a");
    try loggerWithUpstreamBehind(world, allocator, dll);

    var recorder: Recorder = .init(allocator, &.{});
    try run(world.context(&recorder));
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("success: Switched back to the previous build: Upstream remielle"));
    try std.testing.expect(recorder.saw("info: thaumiel.dll in the game folder is a combat logger, and Upstream remielle doesn't use one, so the normal thaumiel.dll went back in."));
    try std.testing.expect(recorder.saw("info: ZZZPSTools keeps its copy of the logger. After switching back to Battle-stats, `ZZZPSTools run --logger` turns it on."));
    const upstream = try world.state();
    try std.testing.expect(!upstream.combat_logger);
    try std.testing.expect(!std.mem.eql(u8, dll, try world.tmp.dir.readFileAlloc(io, "game/thaumiel.dll", allocator, .limited(1 << 20))));
    try std.testing.expectEqual(@as(?game.PatchProblem, null), try game.checkPatch(allocator, io, try world.at("game"), upstream.patch_files));
    try std.testing.expectEqualSlices(u8, dll, try world.tmp.dir.readFileAlloc(io, "ZZZPSTools/logger/thaumiel.dll", allocator, .limited(1 << 20)));

    var again: Recorder = .init(allocator, &.{});
    try run(world.context(&again));
    try std.testing.expect(again.finished());
    try std.testing.expect(again.saw("success: Switched back to the previous build: Battle-stats"));
    try std.testing.expect(!again.saw("combat logger"));
    try std.testing.expect(!(try world.state()).combat_logger);
    try std.testing.expect(!std.mem.eql(u8, dll, try world.tmp.dir.readFileAlloc(io, "game/thaumiel.dll", allocator, .limited(1 << 20))));
    try std.testing.expectEqualSlices(u8, dll, try world.tmp.dir.readFileAlloc(io, "ZZZPSTools/logger/thaumiel.dll", allocator, .limited(1 << 20)));
}

test "rolling back to Upstream stops before anything changes when the logger can't be copied" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const dll = try logger.fakeLogger(allocator, "CNBetaWin3.3.4", "a");
    try loggerWithUpstreamBehind(world, allocator, dll);
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/logger", .data = "in the way" });

    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(world.context(&recorder)));
    try std.testing.expect(recorder.saw("failure: thaumiel.dll in the game folder is a combat logger, and ZZZPSTools couldn't keep its own copy of it, so nothing was changed."));
    const saved = try world.state();
    try std.testing.expectEqual(catalog.Source.battlestats, saved.active.?.selection.source);
    try std.testing.expect(saved.combat_logger);
    try std.testing.expectEqualSlices(u8, dll, try world.tmp.dir.readFileAlloc(io, "game/thaumiel.dll", allocator, .limited(1 << 20)));
}

test "rollback is refused with no previous build, and after a .ziff changed the game" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    var none: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(world.context(&none)));
    try std.testing.expect(none.saw("There's no previous build to go back to."));

    try testing.addNewerBattlestats(allocator, &world.fake,newer_server, newer_patch, "CNBetaWin3.3.5");
    const ziff = try world.at("zzz-3.3.4-3.3.5.ziff");
    try testing.writeUpdate(allocator, io, ziff, "CNBetaWin3.3.4", "CNBetaWin3.3.5");
    var updating: Recorder = .init(allocator, &.{ .{ .toggles = &.{ false, true, false } }, .{ .yes_no = true } });
    try update.run(world.context(&updating), &.{ziff});
    const updated = try world.state();

    var refused: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(world.context(&refused)));
    try std.testing.expect(refused.saw("The previous build is for CNBetaWin3.3.4, but the game is now CNBetaWin3.3.5. An update of the game can't be undone, so ZZZPSTools can't go back."));
    try std.testing.expect(refused.saw("info: To go back anyway, restore the game folder from a backup, then run `ZZZPSTools setup`."));
    try std.testing.expect(!refused.saw("aves work"));
    try std.testing.expectEqualStrings(updated.active.?.folder, (try world.state()).active.?.folder);
}

test "Go back's verdict is the rule rollback follows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    const first = (try world.state()).active.?;
    var wanted = first;
    wanted.selection.client_version = "CNBetaWin3.3.3";

    try std.testing.expect(decide(null, false, "game", "CNBetaWin3.3.3", true) == .no_previous);
    try std.testing.expect(decide(null, true, "game", null, false) == .unfinished);
    try std.testing.expect(decide(wanted, true, "game", "CNBetaWin3.3.3", true) == .unfinished);
    try std.testing.expectEqualStrings("game", decide(wanted, false, "game", null, true).game_unknown);
    const other = decide(wanted, false, "game", "CNBetaWin3.3.4", true).other_version;
    try std.testing.expectEqualStrings("CNBetaWin3.3.3", other.wanted);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", other.game);
    try std.testing.expectEqualStrings(wanted.folder, decide(wanted, false, "game", "CNBetaWin3.3.3", false).incomplete);
    try std.testing.expectEqualStrings(wanted.folder, decide(wanted, false, "game", "CNBetaWin3.3.3", true).can.folder);

    const text = (try reasonText(allocator, .no_previous)).?;
    try std.testing.expectEqualStrings("There's no previous build to go back to. One is kept when `ZZZPSTools update` or `ZZZPSTools setup` installs another.", text);
    try std.testing.expect((try reasonText(allocator, .unfinished)) == null);
    try std.testing.expect((try reasonText(allocator, .{ .can = wanted })) == null);
    try std.testing.expectEqualStrings("Can't tell which version the game in G is.", (try reasonText(allocator, .{ .game_unknown = "G" })).?);
}

test "look agrees with what rollback does" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    const first = (try world.state()).active.?.folder;

    var fresh: Recorder = .init(allocator, &.{});
    const none = try look(world.context(&fresh), try world.state());
    try std.testing.expect(none == .no_previous);
    try std.testing.expect(!fresh.saw("failure"));
    try std.testing.expectError(error.Reported, run(world.context(&fresh)));
    try std.testing.expect(fresh.saw((try reasonText(allocator, none)).?));

    try testing.addNewerBattlestats(allocator, &world.fake, newer_server, newer_patch, "CNBetaWin3.3.4");
    var updating: Recorder = .init(allocator, &.{.{ .choose = 1 }});
    try update.run(world.context(&updating), &.{});
    var quiet: Recorder = .init(allocator, &.{});
    const can = try look(world.context(&quiet), try world.state());
    try std.testing.expectEqualStrings(first, can.can.folder);
    try run(world.context(&quiet));
    const again = try look(world.context(&quiet), try world.state());
    try std.testing.expect(again == .can);
    try std.testing.expect(!std.mem.eql(u8, first, again.can.folder));

    // The previous build is now the newer one; break it.
    const broken = again.can.folder;
    try world.tmp.dir.deleteFile(io, try std.fmt.allocPrint(allocator, "ZZZPSTools/builds/{s}/server/remielle-gamesv.exe", .{broken}));
    const incomplete = try look(world.context(&quiet), try world.state());
    try std.testing.expectEqualStrings(broken, incomplete.incomplete);
    var said: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(world.context(&said)));
    try std.testing.expect(said.saw((try reasonText(allocator, incomplete)).?));
}

test "rollback says it is changing things before the patch goes in" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    try testing.addNewerBattlestats(allocator, &world.fake, newer_server, newer_patch, "CNBetaWin3.3.4");
    var updating: Recorder = .init(allocator, &.{.{ .choose = 1 }});
    try update.run(world.context(&updating), &.{});
    var recorder: Recorder = .init(allocator, &.{});
    try run(world.context(&recorder));
    try std.testing.expect(recorder.hinted("changing"));
}

test "rollback is refused when the previous build is incomplete" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    const first = (try world.state()).active.?.folder;
    try testing.addNewerBattlestats(allocator, &world.fake,newer_server, newer_patch, "CNBetaWin3.3.4");
    var updating: Recorder = .init(allocator, &.{.{ .choose = 1 }});
    try update.run(world.context(&updating), &.{});
    try world.tmp.dir.deleteFile(io, try std.fmt.allocPrint(allocator, "ZZZPSTools/builds/{s}/server/remielle-gamesv.exe", .{first}));

    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(world.context(&recorder)));
    try std.testing.expect(recorder.saw("is incomplete, so ZZZPSTools can't go back to it. Run `ZZZPSTools setup` to install that version again."));
}

test "rollback puts the beta's audio back first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try layout_mod.cleanPath(allocator, io, try world.installed());
    const p = try testing.leaveLiveAudioIn(allocator, io, game_path);
    try world.liveAudioOn(game_path);
    var recorder: Recorder = .init(allocator, &.{});
    // No previous build, so it stops there; the audio is back all the same.
    try std.testing.expectError(error.Reported, run(world.context(&recorder)));
    try std.testing.expectEqualStrings("beta sfx", try testing.liveAudioSfx(allocator, io, p));
    try std.testing.expect(!try liveaudio.sessionOpen(allocator, io, p));
}
