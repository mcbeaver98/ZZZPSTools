//! `ZZZPSTools clean` and `ZZZPSTools verify`: Zift's clean and verify on the game folder
//! (spec section 4.5). The game's own file list, `pkg_version`, says what belongs there.

const std = @import("std");
const zift = @import("zift");
const game = @import("game.zig");
const lock = @import("lock.zig");
const servers = @import("servers.zig");
const livesetup = @import("livesetup.zig");
const logger_mod = @import("logger.zig");
const setup = @import("setup.zig");
const sourcetable = @import("sourcetable.zig");
const state_mod = @import("state.zig");

pub const Which = enum { clean, verify };

pub fn run(ctx: setup.Context, which: Which) !void {
    const io = ctx.io;
    var root = try std.Io.Dir.cwd().openDir(io, ctx.layout.root, .{});
    defer root.close(io);
    var current = try state_mod.load(ctx.allocator, io, root);
    const installed = current.game orelse {
        ctx.events.say(.failure, "ZZZPSTools isn't set up yet. Run `ZZZPSTools setup` first.", .{});
        return error.Reported;
    };
    // Not while the game runs, or while an update changes its files.
    try servers.takeLockFor(setup.lockContext(ctx, current), root, &current, switch (which) {
        .clean => .clean,
        .verify => .verify,
    });
    defer lock.release(ctx.allocator, io, root, ctx.program.pid);
    try livesetup.settle(ctx.allocator, io, ctx.events, ctx.system, current);
    try game.refuseUnfinished(io, ctx.events, installed.folder);
    switch (which) {
        .clean => try clean(ctx, installed.folder),
        .verify => try verify(ctx, current),
    }
}

/// Removes files in the game's StreamingAssets folders that its file list doesn't name,
/// after Zift shows them and asks.
fn clean(ctx: setup.Context, folder: []const u8) !void {
    ctx.events.say(.info, "Cleaning removes files in the game's StreamingAssets folder that the game's own file list (pkg_version) doesn't name, such as leftovers from older versions. Nothing outside that folder is touched, so the patch and saves are safe.", .{});
    zift.clean(ctx.allocator, ctx.io, .{ .directory = folder, .list_files = true, .prompter = ctx.events.prompter, .out = ctx.events.zift_out }) catch |err| switch (err) {
        error.CompletedWithErrors => {
            ctx.events.say(.warning, "Cleaning finished, but with problems (shown above).", .{});
            ctx.events.say(.info, "Run `ZZZPSTools verify` to check every game file.", .{});
            return error.Reported;
        },
        else => |e| return e,
    };
    // Not "no leftover files now": without the game's full file list, Zift only reports.
    ctx.events.say(.success, "Clean finished.", .{});
}

/// Checks every file the game's list names, and the patch files. Changes nothing.
fn verify(ctx: setup.Context, current: state_mod.State) !void {
    const folder = current.game.?.folder;
    ctx.events.say(.info, "Checking every game file against the game's own file list (pkg_version). This reads the whole game folder, so it can take a while; Ctrl+C stops it.", .{});
    const problems = try zift.verify(ctx.allocator, ctx.io, .{ .directory = folder, .out = ctx.events.zift_out });
    // Setup records the game folder and the active build together.
    const files = try sourcetable.gameFiles(ctx.allocator, current.active.?.selection.source, current.active.?.selection.client_version);
    if (try game.checkPatch(ctx.allocator, ctx.io, folder, files, current.patch_files)) |patch| {
        const combat_logger = try logger_mod.describe(ctx.allocator, ctx.io, ctx.system, ctx.layout, current, "");
        const about_logger = std.mem.eql(u8, patch.name, "thaumiel.dll");
        if (about_logger and combat_logger.kind == .unasked) {
            ctx.events.say(.info, "thaumiel.dll in the game folder is a combat logger. `ZZZPSTools run` asks whether to keep it.", .{});
        } else if (about_logger and combat_logger.kind == .upstream) {
            ctx.events.say(.info, "thaumiel.dll in the game folder is a combat logger, and Upstream remielle doesn't use one. `ZZZPSTools run` puts the normal thaumiel.dll back.", .{});
        } else if (about_logger and combat_logger.kind == .gone) {
            ctx.events.say(.warning, "The combat logger is missing from the game folder. `ZZZPSTools run` {s}.", .{if (combat_logger.has_copy) "asks whether to put it back" else "puts the normal thaumiel.dll back"});
        } else ctx.events.say(.warning, "{s} in the game folder is {s}. `ZZZPSTools run` reinstalls it before starting.", .{ patch.name, if (patch.missing) "missing" else "not the installed version" });
    }
    if (problems) {
        ctx.events.say(.failure, "Some game files are missing or damaged (listed above). Restore them from your full-client archive or a backup of the game folder, then run `ZZZPSTools verify` again.", .{});
        return error.Reported;
    }
    ctx.events.say(.success, "Every game file is there and matches the game's file list.", .{});
}

const logger = @import("logger.zig");
const net = @import("net.zig");
const testing = @import("testing.zig");
const Recorder = @import("events.zig").Recorder;
const liveaudio = @import("liveaudio.zig");
const layout_mod = @import("layout.zig");
const World = setup.World;

test "verify checks every file the game lists, and changes nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addFileList(allocator, io, game_path);

    var fine: Recorder = .init(allocator, &.{});
    try run(world.context(&fine), .verify);
    try std.testing.expect(fine.saw("success: Every game file is there and matches the game's file list."));
    try std.testing.expect(std.mem.indexOf(u8, fine.zift_output.written(), "Complete!") != null);

    // Same size, different content: only the hash shows it.
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/ZenlessZoneZeroBeta_Data/StreamingAssets/data.blk", .data = "damaged game data" });
    try world.tmp.dir.deleteFile(io, "game/thaumiel.dll");
    var damaged: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(world.context(&damaged), .verify));
    try std.testing.expect(std.mem.indexOf(u8, damaged.zift_output.written(), "ZenlessZoneZeroBeta_Data/StreamingAssets/data.blk has the wrong MD5") != null);
    try std.testing.expect(damaged.saw("warning: thaumiel.dll in the game folder is missing. `ZZZPSTools run` reinstalls it before starting."));
    try std.testing.expect(damaged.saw("failure: Some game files are missing or damaged (listed above)."));
    try std.testing.expectEqualStrings("damaged game data", try world.tmp.dir.readFileAlloc(io, "game/ZenlessZoneZeroBeta_Data/StreamingAssets/data.blk", allocator, .limited(64)));
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "verify doesn't call a logger not the installed version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addFileList(allocator, io, game_path);
    const dll = try logger.fakeLogger(allocator, "CNBetaWin3.3.4", "a");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/thaumiel.dll", .data = dll });

    var unasked: Recorder = .init(allocator, &.{});
    try run(world.context(&unasked), .verify);
    try std.testing.expect(unasked.saw("info: thaumiel.dll in the game folder is a combat logger. `ZZZPSTools run` asks whether to keep it."));
    try std.testing.expect(!unasked.saw("not the installed version"));

    const sha = try net.sha256File(io, try std.fs.path.join(allocator, &.{ game_path, "thaumiel.dll" }));
    var current = try world.state();
    current.patch_files = try logger.recorded(allocator, current.patch_files, &sha);
    current.combat_logger = true;
    var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
    defer root.close(io);
    try state_mod.save(io, root, current);
    try world.tmp.dir.deleteFile(io, "game/thaumiel.dll");
    try world.tmp.dir.createDirPath(io, "ZZZPSTools/logger");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/logger/thaumiel.dll", .data = dll });

    var gone: Recorder = .init(allocator, &.{});
    try run(world.context(&gone), .verify);
    try std.testing.expect(gone.saw("warning: The combat logger is missing from the game folder. `ZZZPSTools run` asks whether to put it back."));
    try std.testing.expect(!gone.saw("thaumiel.dll in the game folder is missing"));

    try world.tmp.dir.deleteFile(io, "ZZZPSTools/logger/thaumiel.dll");
    var no_copy: Recorder = .init(allocator, &.{});
    try run(world.context(&no_copy), .verify);
    try std.testing.expect(no_copy.saw("warning: The combat logger is missing from the game folder. `ZZZPSTools run` puts the normal thaumiel.dll back."));
}

test "verify on Kaysanrooms counts its logger as patch files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addFileList(allocator, io, game_path);
    var current = try world.state();
    current.active.?.selection = testing.kaysanEntry(.kaysanrooms);
    // The patch files of the build, its logger (kaysan_ui_352.dll) among them, recorded as installed.
    const files = try sourcetable.gameFiles(allocator, .kaysanrooms, "CNBetaWin3.5.2");
    var recorded: std.ArrayList(state_mod.FileHash) = .empty;
    for (files) |name| {
        try world.tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(allocator, &.{ "game", name }), .data = name });
        const sha = try net.sha256File(io, try std.fs.path.join(allocator, &.{ game_path, name }));
        try recorded.append(allocator, .{ .name = name, .sha256 = try allocator.dupe(u8, &sha) });
    }
    current.patch_files = recorded.items;
    var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
    defer root.close(io);
    try state_mod.save(io, root, current);

    var fine: Recorder = .init(allocator, &.{});
    try run(world.context(&fine), .verify);
    try std.testing.expect(fine.saw("success: Every game file is there and matches the game's file list."));
    try std.testing.expect(!fine.saw("warning:"));

    // A damaged logger file is a patch file that `run` reinstalls, and no logger is said.
    try world.tmp.dir.deleteFile(io, "game/kaysan_ui_352.dll");
    var damaged: Recorder = .init(allocator, &.{});
    try run(world.context(&damaged), .verify);
    try std.testing.expect(damaged.saw("warning: kaysan_ui_352.dll in the game folder is missing. `ZZZPSTools run` reinstalls it before starting."));
    try std.testing.expect(!damaged.saw("ombat logger"));
}

test "verify on Upstream says a logger in the game folder goes at the next run" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addFileList(allocator, io, game_path);
    var current = try world.state();
    current.active.?.selection.source = .remielle;
    var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
    defer root.close(io);
    try state_mod.save(io, root, current);
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/thaumiel.dll", .data = try logger.fakeLogger(allocator, "CNBetaWin3.3.4", "a") });

    var recorder: Recorder = .init(allocator, &.{});
    try run(world.context(&recorder), .verify);
    try std.testing.expect(recorder.saw("info: thaumiel.dll in the game folder is a combat logger, and Upstream remielle doesn't use one. `ZZZPSTools run` puts the normal thaumiel.dll back."));
    try std.testing.expect(!recorder.saw("asks whether to keep it"));
    try std.testing.expect(!recorder.saw("not the installed version"));
}

test "clean removes what the game's list doesn't name, once confirmed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addFileList(allocator, io, game_path);
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/ZenlessZoneZeroBeta_Data/StreamingAssets/old.blk", .data = "left from an older version" });

    var declined: Recorder = .init(allocator, &.{.{ .yes_no = false }}); // Zift: Continue?
    try std.testing.expectError(error.Aborted, run(world.context(&declined), .clean));
    try std.testing.expect(world.exists("game/ZenlessZoneZeroBeta_Data/StreamingAssets/old.blk"));
    // Each file is shown before the question, not only how many.
    try std.testing.expect(std.mem.indexOf(u8, declined.zift_output.written(), "    ZenlessZoneZeroBeta_Data/StreamingAssets/old.blk\n") != null);

    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try run(world.context(&recorder), .clean);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!world.exists("game/ZenlessZoneZeroBeta_Data/StreamingAssets/old.blk"));
    try std.testing.expect(world.exists("game/ZenlessZoneZeroBeta_Data/StreamingAssets/data.blk"));
    try std.testing.expect(world.exists("game/thaumiel.dll") and world.exists("game/remielle.exe"));
    try std.testing.expect(recorder.saw("success: Clean finished."));

    // Nothing left to remove: no question.
    var again: Recorder = .init(allocator, &.{});
    try run(world.context(&again), .clean);
    try std.testing.expect(std.mem.indexOf(u8, again.zift_output.written(), "Nothing to clean.") != null);
    try std.testing.expect(again.saw("success: Clean finished."));
}

test "clean without the game's full file list only reports, and doesn't say the leftovers are gone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed(); // no pkg_version
    try world.tmp.dir.createDirPath(io, "game/ZenlessZoneZeroBeta_Data/StreamingAssets");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/ZenlessZoneZeroBeta_Data/StreamingAssets/old.blk", .data = "left over" });
    var recorder: Recorder = .init(allocator, &.{});
    try run(world.context(&recorder), .clean);
    try std.testing.expect(std.mem.indexOf(u8, recorder.zift_output.written(), "report only") != null);
    try std.testing.expect(!recorder.saw("no leftover files"));
    try std.testing.expect(recorder.saw("success: Clean finished."));
    try std.testing.expect(world.exists("game/ZenlessZoneZeroBeta_Data/StreamingAssets/old.blk"));
}

test "clean and verify wait for the servers to stop, and need setup first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    var fresh: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(world.context(&fresh), .verify));
    try std.testing.expect(fresh.saw("ZZZPSTools isn't set up yet."));

    const game_path = try world.installed();
    try testing.addFileList(allocator, io, game_path);
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/ZenlessZoneZeroBeta_Data/StreamingAssets/old.blk", .data = "left over" });
    world.system.others = &.{.{ .pid = 900, .name = "ZZZPSTools.exe" }};
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/run.lock", .data = ".{ .command = .run, .pid = 900, .program = \"ZZZPSTools.exe\" }" });
    for ([_]Which{ .clean, .verify }) |which| {
        var recorder: Recorder = .init(allocator, &.{});
        try std.testing.expectError(error.Reported, run(world.context(&recorder), which));
        try std.testing.expect(recorder.saw("The servers are running. Stop them first"));
    }
    try std.testing.expect(world.exists("game/ZenlessZoneZeroBeta_Data/StreamingAssets/old.blk"));
}

test "clean and verify put the beta's audio back first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try layout_mod.cleanPath(allocator, io, try world.installed());
    try testing.addFileList(allocator, io, game_path);
    var p = try testing.leaveLiveAudioIn(allocator, io, game_path);
    try world.liveAudioOn(game_path);

    var verifying: Recorder = .init(allocator, &.{});
    try run(world.context(&verifying), .verify);
    try std.testing.expectEqualStrings("beta sfx", try testing.liveAudioSfx(allocator, io, p));
    try std.testing.expect(!try liveaudio.sessionOpen(allocator, io, p));

    p = try testing.leaveLiveAudioIn(allocator, io, game_path);
    var cleaning: Recorder = .init(allocator, &.{.{ .yes_no = false }}); // Zift: Continue? No.
    run(world.context(&cleaning), .clean) catch {};
    try std.testing.expectEqualStrings("beta sfx", try testing.liveAudioSfx(allocator, io, p));
    try std.testing.expect(!try liveaudio.sessionOpen(allocator, io, p));
}
