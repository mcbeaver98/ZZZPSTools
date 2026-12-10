//! Update files in steps (stepped-updates spec): reading a `.ziff`'s versions, connecting several
//! from the game's version, and checking the whole update against the game before anything changes.
//! Asks only the one question the whole check needs; `setup` owns the rest of the questions.

const std = @import("std");
const zift = @import("zift");
const catalog = @import("catalog.zig");
const game = @import("game.zig");
const words = @import("words.zig");
const Events = @import("events.zig").Events;

/// What these steps use from outside: the same as the commands', so tests share their fakes.
pub const Context = struct {
    /// An arena.
    allocator: std.mem.Allocator,
    io: std.Io,
    events: Events,
    free_space: *const fn (std.Io, []const u8) anyerror!?u64,
};

/// A `.ziff` update file.
pub const Ziff = struct {
    path: []const u8,
    /// The versions its header names, once read (`read`).
    from: []const u8 = "",
    to: []const u8 = "",
    /// Filled by `checkAll`: game files to leave as they are, as the player agreed.
    leave: []const []const u8 = &.{},
    /// Filled by `checkAll`: shared game files (hard links) get their own copy first.
    copy_shared: bool = false,
};

/// The `.ziff` at `path` with its header read. When it can't be read or isn't for this game, says
/// why and returns null.
pub fn read(ctx: Context, path: []const u8) !?Ziff {
    const info = zift.readZiffInfo(ctx.allocator, ctx.io, path) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            ctx.events.say(.failure, "Can't read {s} as a .ziff update.", .{path});
            words.report(ctx.events, err);
            return null;
        },
    };
    if (info.software != .zzz) {
        ctx.events.say(.failure, "That .ziff isn't for Zenless Zone Zero.", .{});
        return null;
    }
    return .{ .path = path, .from = info.source_version, .to = info.target_version };
}

pub const sameStep = game.sameStep;

/// Whether both versions have a full name, and they name different clients.
fn otherClient(a: []const u8, b: []const u8) bool {
    if (catalog.numberPart(a).len == a.len or catalog.numberPart(b).len == b.len) return false;
    return !game.sameClient(a, b);
}

/// What `connect` found.
pub const Connected = struct {
    /// The files that connect, in the order they apply; possibly none.
    chain: []Ziff,
    /// Where the chain ends: `start` when it's empty.
    end: []const u8,
    /// Files that are neither in the chain nor ones the game is past.
    stray: []const Ziff = &.{},
    /// How many files were skipped because the game is past them (each is said).
    past: usize = 0,
};

/// Connects `files` from the version `start` (spec 3.3), by the versions in their headers. With
/// `first`, that file starts the chain whatever else starts there, as a stopped one does. Two
/// files starting from one version are refused (`error.Reported`).
pub fn connect(ctx: Context, start: []const u8, files: []const Ziff, first: ?usize) !Connected {
    const used = try ctx.allocator.alloc(bool, files.len);
    @memset(used, false);
    var chain: std.ArrayList(Ziff) = .empty;
    var at = start;
    if (first) |index| {
        used[index] = true;
        try chain.append(ctx.allocator, files[index]);
        at = files[index].to;
    }
    while (true) {
        var found: ?usize = null;
        for (files, 0..) |file, index| {
            if (used[index] or !sameStep(file.from, at)) continue;
            if (found) |other| {
                ctx.events.say(.failure, "{s} and {s} both update from {s}, so ZZZPSTools can't tell which to use. Give only one of them.", .{
                    std.fs.path.basename(files[other].path),
                    std.fs.path.basename(file.path),
                    at,
                });
                return error.Reported;
            }
            found = index;
        }
        const next = found orelse break;
        used[next] = true;
        try chain.append(ctx.allocator, files[next]);
        at = files[next].to;
    }
    const anchor = if (first) |index| files[index].from else start;
    var stray: std.ArrayList(Ziff) = .empty;
    var past: usize = 0;
    for (files, used) |file, in_chain| {
        if (in_chain) continue;
        if (!otherClient(file.to, anchor) and catalog.compareVersions(file.to, anchor) != .gt) {
            ctx.events.say(.info, "Not needed: {s} (the game is already past it).", .{std.fs.path.basename(file.path)});
            past += 1;
        } else try stray.append(ctx.allocator, file);
    }
    return .{ .chain = chain.items, .end = at, .stray = stray.items, .past = past };
}

/// How many files a list in a message shows before it says how many more there are.
pub const shown_rows: usize = 3;

/// The first `shown_rows` of `rows`, a message each, and how many more; all go to the log.
pub fn sayRows(ctx: Context, rows: []const []const u8) void {
    for (rows, 0..) |row, index| {
        if (index < shown_rows) ctx.events.say(.info, "{s}", .{row}) else ctx.events.note("{s}", .{row});
    }
    if (rows.len > shown_rows) ctx.events.say(.info, "…and {d} more (all are in ZZZPSTools.log).", .{rows.len - shown_rows});
}

/// Checks every step of `chain` against the game in `folder` before anything changes (spec 3.5;
/// ziff-misfits 3.4 for one step), each later step as the earlier ones would leave the game. Zift
/// knows the files an earlier update left, stop or no stop. Refuses (`error.Reported`) when a game
/// file that must fit doesn't, or there's too little room for several steps. Says the shared files
/// get their own copy, and asks once about files that can be left as they are (No: `error.Aborted`).
/// Fills each step's `copy_shared` and `leave`. `moved_on`: earlier steps of this update already
/// changed the game, so a refusal can't say nothing was.
pub fn checkAll(ctx: Context, folder: []const u8, chain: []Ziff, moved_on: bool) !void {
    // It reads every game file the update needs, which takes a while on a full game.
    ctx.events.say(.info, "Checking the game's files against the update...", .{});
    var earlier: std.ArrayList(zift.ZiffEarlier) = .empty;
    var refused: std.ArrayList([]const u8) = .empty;
    var left_rows: std.ArrayList([]const u8) = .empty;
    var listed: std.StringHashMapUnmanaged(void) = .empty;
    var shared_paths: usize = 0;
    var shared_bytes: u64 = 0;
    var needed: u64 = 0;
    var growth: i128 = 0;
    for (chain) |*step| {
        const found = zift.checkZiff(ctx.allocator, ctx.io, .{ .delta_path = step.path, .directory_path = folder, .earlier = earlier.items }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                ctx.events.say(.failure, "Can't check {s} against the game in {s}.", .{ step.path, folder });
                words.report(ctx.events, err);
                return error.Reported;
            },
        };
        var leave: std.ArrayList([]const u8) = .empty;
        for (found.cant) |cant| {
            const row = try cantRow(ctx.allocator, cant, step.*, chain.len > 1);
            if (mayLeave(cant)) {
                try leave.append(ctx.allocator, cant.path);
                if (!(try listed.getOrPut(ctx.allocator, cant.path)).found_existing) try left_rows.append(ctx.allocator, row);
            } else try refused.append(ctx.allocator, row);
        }
        for (found.shared) |shared| ctx.events.note("shared with another folder: {s} ({d} bytes)", .{ shared.path, shared.size });
        shared_paths += found.shared.len;
        shared_bytes +|= found.shared_bytes;
        step.copy_shared = found.shared.len != 0;
        step.leave = leave.items;
        try earlier.append(ctx.allocator, .{ .delta_path = step.path, .leave = step.leave });
        needed = @max(needed, @as(u64, @intCast(@max(growth + found.extra_bytes, 0))));
        growth += found.growth_bytes;
    }
    if (refused.items.len != 0) {
        ctx.events.say(.failure, "This update can't be applied: {d} game {s} it, and only sound files or files the game doesn't have can be left as they are:", .{
            refused.items.len,
            if (refused.items.len == 1) "file doesn't fit" else "files don't fit",
        });
        sayRows(ctx, refused.items);
        if (moved_on) {
            ctx.events.say(.info, "Nothing more was changed in the game, and the steps already done stay done.", .{});
            ctx.events.say(.info, "Get an update file made from this game's files, or install the game again.", .{});
        } else {
            ctx.events.say(.info, "Nothing in the game was changed. Install the game again, or get an update file made from this game's version.", .{});
        }
        return error.Reported;
    }
    if (shared_paths != 0) {
        var size_buffer: [32]u8 = undefined;
        ctx.events.say(.info, "{d} game {s} also kept in another folder (hard links, such as the LiveAudio tool's). The update gives the game its own copy of each before changing it; the other folder's copies stay as they are. This needs about {s} more space.", .{
            shared_paths,
            if (shared_paths == 1) "file is" else "files are",
            words.size(&size_buffer, shared_bytes),
        });
    }
    // One step leaves this to Zift, which can go past it with Force.
    if (chain.len > 1) if (ctx.free_space(ctx.io, folder) catch null) |free| if (free < needed) {
        var needed_buffer: [32]u8 = undefined;
        var free_buffer: [32]u8 = undefined;
        ctx.events.say(.failure, "Not enough space on {s} for this update. It needs about {s} while it runs; {s} is free.", .{
            std.fs.path.diskDesignator(folder),
            words.size(&needed_buffer, needed),
            words.size(&free_buffer, free),
        });
        if (moved_on) {
            ctx.events.say(.info, "Nothing more was changed in the game, and the steps already done stay done. Free some space, then run the same command again.", .{});
        } else {
            ctx.events.say(.info, "Nothing in the game was changed. Free some space, then run the same command again.", .{});
        }
        return error.Reported;
    };
    if (left_rows.items.len != 0) {
        ctx.events.say(.warning, "These files can't be updated, so they would stay as they are:", .{});
        sayRows(ctx, left_rows.items);
        if (!try ctx.events.prompter.yesNo("Update everything else and leave these files as they are?", true)) return error.Aborted;
    }
}

/// `<path>: <why it can't be updated>.`, with the step it's in when there are several.
fn cantRow(allocator: std.mem.Allocator, cant: zift.ZiffCant, step: Ziff, name_step: bool) ![]const u8 {
    const why = switch (cant.reason) {
        .different_version => try std.fmt.allocPrint(allocator, "{s}: it's a different version from the one this update was made from.", .{cant.path}),
        .missing => if (std.mem.eql(u8, cant.path, cant.from))
            try std.fmt.allocPrint(allocator, "{s}: it isn't in the game folder.", .{cant.path})
        else
            try std.fmt.allocPrint(allocator, "{s}: it's made from {s}, which can't be updated.", .{ cant.path, cant.from }),
        .depends_on => try std.fmt.allocPrint(allocator, "{s}: it's made from {s}, which can't be updated.", .{ cant.path, cant.from }),
    };
    if (!name_step) return why;
    return std.fmt.allocPrint(allocator, "{s} (Step {s} -> {s}.)", .{ why, step.from, step.to });
}

/// Whether a file a `.ziff` can't update may be left as it is: a sound file (under a
/// `<game>_Data\StreamingAssets\Audio` or `<game>_Data\Persistent\Audio` folder, either slash, any
/// letter case), or a file the game doesn't have at all.
fn mayLeave(cant: zift.ZiffCant) bool {
    if (cant.reason == .missing and std.mem.eql(u8, cant.path, cant.from)) return true;
    var parts = std.mem.tokenizeAny(u8, cant.path, "/\\");
    var before: [2][]const u8 = .{ "", "" };
    while (parts.next()) |part| {
        if (std.ascii.endsWithIgnoreCase(before[0], "_Data") and
            (std.ascii.eqlIgnoreCase(before[1], "StreamingAssets") or std.ascii.eqlIgnoreCase(before[1], "Persistent")) and
            std.ascii.eqlIgnoreCase(part, "Audio"))
            return parts.peek() != null;
        before = .{ before[1], part };
    }
    return false;
}

const setup = @import("setup.zig");
const testing = @import("testing.zig");
const Recorder = @import("events.zig").Recorder;

const sound_dir = "ZenlessZoneZeroBeta_Data/StreamingAssets/Audio/Windows/Full";
const voice_file = sound_dir ++ "/Cn/SoundBank_Cn_0.pck";

fn plain(from: []const u8, to: []const u8, name: []const u8) Ziff {
    return .{ .path = name, .from = from, .to = to };
}

fn contextOf(world: *setup.World, recorder: *Recorder) Context {
    return setup.stepsContext(world.context(recorder));
}

test "connect orders files by their versions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try setup.World.init(allocator);
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    const found = try connect(contextOf(world, &recorder), "CNBetaWin3.3.4", &.{
        plain("CNBetaWin3.4.1", "CNBetaWin3.4.2", "second.ziff"),
        plain("CNBetaWin3.3.4", "CNBetaWin3.4.1", "first.ziff"),
    }, null);
    try std.testing.expectEqual(@as(usize, 2), found.chain.len);
    try std.testing.expectEqualStrings("first.ziff", found.chain[0].path);
    try std.testing.expectEqualStrings("second.ziff", found.chain[1].path);
    try std.testing.expectEqualStrings("CNBetaWin3.4.2", found.end);
    try std.testing.expectEqual(@as(usize, 0), found.stray.len);
}

test "connect takes a .ziff made without full names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try setup.World.init(allocator);
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    const found = try connect(contextOf(world, &recorder), "CNBetaWin3.3.4", &.{
        plain("3.3.4", "3.4.1", "first.ziff"),
        plain("CNBetaWin3.4.1", "CNBetaWin3.4.2", "second.ziff"),
    }, null);
    try std.testing.expectEqual(@as(usize, 2), found.chain.len);
    try std.testing.expectEqualStrings("CNBetaWin3.4.2", found.end);
}

test "connect skips files the game is past, and says so" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try setup.World.init(allocator);
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    const found = try connect(contextOf(world, &recorder), "CNBetaWin3.3.4", &.{
        plain("CNBetaWin3.3.3", "CNBetaWin3.3.4", "old.ziff"),
        plain("CNBetaWin3.3.4", "CNBetaWin3.4.1", "first.ziff"),
    }, null);
    try std.testing.expectEqual(@as(usize, 1), found.chain.len);
    try std.testing.expectEqual(@as(usize, 1), found.past);
    try std.testing.expect(recorder.saw("info: Not needed: old.ziff (the game is already past it)."));
}

test "connect refuses two from one version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try setup.World.init(allocator);
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, connect(contextOf(world, &recorder), "CNBetaWin3.3.4", &.{
        plain("CNBetaWin3.3.4", "CNBetaWin3.4.1", "one.ziff"),
        plain("CNBetaWin3.3.4", "CNBetaWin3.4.2", "other.ziff"),
    }, null));
    try std.testing.expect(recorder.saw("failure: one.ziff and other.ziff both update from CNBetaWin3.3.4"));
}

test "connect keeps a file that doesn't connect apart" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try setup.World.init(allocator);
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    const found = try connect(contextOf(world, &recorder), "CNBetaWin3.3.4", &.{
        plain("CNBetaWin3.3.4", "CNBetaWin3.4.1", "first.ziff"),
        plain("CNBetaWin3.4.2", "CNBetaWin3.4.3", "later.ziff"),
    }, null);
    try std.testing.expectEqual(@as(usize, 1), found.chain.len);
    try std.testing.expectEqualStrings("CNBetaWin3.4.1", found.end);
    try std.testing.expectEqual(@as(usize, 1), found.stray.len);
    try std.testing.expectEqualStrings("later.ziff", found.stray[0].path);
}

test "connect never calls a file for another client not needed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try setup.World.init(allocator);
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    const found = try connect(contextOf(world, &recorder), "CNBetaWin3.3.4", &.{plain("OSPRODWin3.2.0", "OSPRODWin3.2.1", "live.ziff")}, null);
    try std.testing.expectEqual(@as(usize, 0), found.chain.len);
    try std.testing.expectEqual(@as(usize, 0), found.past);
    try std.testing.expectEqual(@as(usize, 1), found.stray.len);
    try std.testing.expect(!recorder.saw("Not needed"));
}

test "connect starts from a stopped file, whatever else starts there" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try setup.World.init(allocator);
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    const found = try connect(contextOf(world, &recorder), "CNBetaWin3.3.4", &.{
        plain("CNBetaWin3.3.4", "CNBetaWin3.4.1", "first.ziff"),
        plain("CNBetaWin3.4.1", "CNBetaWin3.4.2", "stopped.ziff"),
        plain("CNBetaWin3.4.2", "CNBetaWin3.4.3", "last.ziff"),
    }, 1);
    try std.testing.expectEqual(@as(usize, 2), found.chain.len);
    try std.testing.expectEqualStrings("stopped.ziff", found.chain[0].path);
    try std.testing.expectEqualStrings("last.ziff", found.chain[1].path);
    try std.testing.expectEqual(@as(usize, 1), found.past);
}

test "read gives a file's versions, and explains a damaged one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try setup.World.init(allocator);
    defer world.deinit();
    const good = try world.at("good.ziff");
    try testing.writeUpdate(allocator, std.testing.io, good, "CNBetaWin3.3.4", "CNBetaWin3.3.5");
    var recorder: Recorder = .init(allocator, &.{});
    const ziff = (try read(contextOf(world, &recorder), good)).?;
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", ziff.from);
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", ziff.to);

    try world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bad.ziff", .data = "ZIFF but not really one" });
    const bad = try world.at("bad.ziff");
    try std.testing.expect(try read(contextOf(world, &recorder), bad) == null);
    try std.testing.expect(recorder.saw(try std.fmt.allocPrint(allocator, "failure: Can't read {s} as a .ziff update.", .{bad})));
}

test "mayLeave: sound files, and files the game doesn't have" {
    try std.testing.expect(mayLeave(.{ .path = sound_dir ++ "/SoundBank_SFX_0.pck", .reason = .different_version, .from = sound_dir ++ "/SoundBank_SFX_0.pck" }));
    try std.testing.expect(mayLeave(.{ .path = "ZenlessZoneZeroBeta_Data\\persistent\\AUDIO\\Windows\\Full\\En\\x.pck", .reason = .depends_on, .from = "other.pck" }));
    try std.testing.expect(mayLeave(.{ .path = "UnityCrashHandler64.exe", .reason = .missing, .from = "UnityCrashHandler64.exe" }));
    try std.testing.expect(!mayLeave(.{ .path = "ZenlessZoneZeroBeta_Data/StreamingAssets/data.blk", .reason = .different_version, .from = "ZenlessZoneZeroBeta_Data/StreamingAssets/data.blk" }));
    try std.testing.expect(!mayLeave(.{ .path = "made_from_crash.bin", .reason = .missing, .from = "UnityCrashHandler64.exe" }));
    try std.testing.expect(!mayLeave(.{ .path = "StreamingAssets/Audio/x.pck", .reason = .different_version, .from = "StreamingAssets/Audio/x.pck" }));
}

/// Two steps from 3.3.4 to 3.3.6, each changing `changed` (`first` and `second` are its contents
/// before each step), as a chain read from real `.ziff` files.
fn twoSteps(world: *setup.World, recorder: *Recorder, path: []const u8, first: []const u8, second: []const u8) ![]Ziff {
    const allocator = world.allocator;
    const io = std.testing.io;
    const step1 = try world.at("step1.ziff");
    const step2 = try world.at("step2.ziff");
    try testing.writeDeltaUpdate(allocator, io, step1, "CNBetaWin3.3.4", "CNBetaWin3.3.5", &.{.{ .path = path, .old = first, .new = try std.mem.concat(allocator, u8, &.{ first, "v5" }) }});
    try testing.writeDeltaUpdate(allocator, io, step2, "CNBetaWin3.3.5", "CNBetaWin3.3.6", &.{.{ .path = path, .old = second, .new = try std.mem.concat(allocator, u8, &.{ second, "v6" }) }});
    const chain = try allocator.alloc(Ziff, 2);
    chain[0] = (try read(contextOf(world, recorder), step1)).?;
    chain[1] = (try read(contextOf(world, recorder), step2)).?;
    return chain;
}

test "checkAll asks once about files left at any step" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try setup.World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.4");
    const long = try testing.repeated(allocator, "voice bank line\n", 700);
    const short = long[0 .. long.len / 2];
    try world.tmp.dir.createDirPath(io, "game/" ++ sound_dir ++ "/Cn");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/" ++ voice_file, .data = short });

    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    const chain = try twoSteps(world, &recorder, voice_file, long, try std.mem.concat(allocator, u8, &.{ long, "v5" }));
    try checkAll(contextOf(world, &recorder), game_path, chain, false);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Update everything else and leave these files as they are? [yes]"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, recorder.log.written(), voice_file));
    try std.testing.expectEqual(@as(usize, 1), chain[0].leave.len);
    try std.testing.expectEqual(@as(usize, 1), chain[1].leave.len);
    try std.testing.expectEqualStrings(voice_file, chain[1].leave[0]);

    // No changes nothing.
    var declined: Recorder = .init(allocator, &.{.{ .yes_no = false }});
    try std.testing.expectError(error.Aborted, checkAll(contextOf(world, &declined), game_path, chain, false));
    try std.testing.expectEqualStrings(short, try world.tmp.dir.readFileAlloc(io, "game/" ++ voice_file, allocator, .unlimited));
}

test "checkAll refuses a later step's misfit before anything changes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try setup.World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.4");
    const old = try testing.repeated(allocator, "game data line\n", 700);
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/data.bin", .data = old[0 .. old.len / 2] });
    const step1 = try world.at("step1.ziff");
    const step2 = try world.at("step2.ziff");
    try testing.writeDeltaUpdate(allocator, io, step1, "CNBetaWin3.3.4", "CNBetaWin3.3.5", &.{});
    try testing.writeDeltaUpdate(allocator, io, step2, "CNBetaWin3.3.5", "CNBetaWin3.3.6", &.{.{ .path = "data.bin", .old = old, .new = try std.mem.concat(allocator, u8, &.{ old, "v6" }) }});
    var recorder: Recorder = .init(allocator, &.{});
    const chain = try allocator.dupe(Ziff, &.{ (try read(contextOf(world, &recorder), step1)).?, (try read(contextOf(world, &recorder), step2)).? });

    try std.testing.expectError(error.Reported, checkAll(contextOf(world, &recorder), game_path, chain, false));
    try std.testing.expect(recorder.saw("failure: This update can't be applied: 1 game file doesn't fit it"));
    try std.testing.expect(recorder.saw("data.bin: it's a different version from the one this update was made from. (Step CNBetaWin3.3.5 -> CNBetaWin3.3.6.)"));
    try std.testing.expectEqualStrings(old[0 .. old.len / 2], try world.tmp.dir.readFileAlloc(io, "game/data.bin", allocator, .unlimited));
}

test "checkAll says shared files once, and gives each step its own answer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try setup.World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.4");
    const a_path = sound_dir ++ "/SoundBank_SFX_0.pck";
    const b_path = sound_dir ++ "/SoundBank_SFX_1.pck";
    const a_old = try testing.repeated(allocator, "shared sound a\n", 700);
    const b_old = try testing.repeated(allocator, "shared sound b\n", 700);
    const a_new = try std.mem.concat(allocator, u8, &.{ a_old, "v5" });
    try world.tmp.dir.createDirPath(io, "outside");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "outside/a.pck", .data = a_old });
    try world.tmp.dir.writeFile(io, .{ .sub_path = "outside/b.pck", .data = b_old });
    try world.tmp.dir.createDirPath(io, "game/" ++ sound_dir);
    try zift.testing.hardLink(allocator, try world.at("outside/a.pck"), try world.at("game/" ++ a_path));
    try zift.testing.hardLink(allocator, try world.at("outside/b.pck"), try world.at("game/" ++ b_path));
    const step1 = try world.at("step1.ziff");
    const step2 = try world.at("step2.ziff");
    const step3 = try world.at("step3.ziff");
    try testing.writeDeltaUpdate(allocator, io, step1, "CNBetaWin3.3.4", "CNBetaWin3.3.5", &.{.{ .path = a_path, .old = a_old, .new = a_new }});
    // `a` has its own copy by now, so only `b` counts here.
    try testing.writeDeltaUpdate(allocator, io, step2, "CNBetaWin3.3.5", "CNBetaWin3.3.6", &.{
        .{ .path = a_path, .old = a_new, .new = try std.mem.concat(allocator, u8, &.{ a_new, "v6" }) },
        .{ .path = b_path, .old = b_old, .new = try std.mem.concat(allocator, u8, &.{ b_old, "v6" }) },
    });
    try testing.writeDeltaUpdate(allocator, io, step3, "CNBetaWin3.3.6", "CNBetaWin3.3.7", &.{});
    var recorder: Recorder = .init(allocator, &.{});
    const context = contextOf(world, &recorder);
    const chain = try allocator.dupe(Ziff, &.{ (try read(context, step1)).?, (try read(context, step2)).?, (try read(context, step3)).? });

    try checkAll(context, game_path, chain, false);
    try std.testing.expect(chain[0].copy_shared);
    try std.testing.expect(chain[1].copy_shared);
    try std.testing.expect(!chain[2].copy_shared);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, recorder.log.written(), "also kept in another folder"));
    try std.testing.expect(recorder.saw("info: 2 game files are also kept in another folder"));
}

fn tinySpace(_: std.Io, _: []const u8) anyerror!?u64 {
    return 1000;
}

fn unknownSpace(_: std.Io, _: []const u8) anyerror!?u64 {
    return null;
}

test "checkAll refuses too little space for the whole update" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try setup.World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.4");
    const old = try testing.repeated(allocator, "game data line\n", 700);
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/data.bin", .data = old });

    var recorder: Recorder = .init(allocator, &.{});
    const chain = try twoSteps(world, &recorder, "data.bin", old, try std.mem.concat(allocator, u8, &.{ old, "v5" }));
    world.free_space = tinySpace;
    try std.testing.expectError(error.Reported, checkAll(contextOf(world, &recorder), game_path, chain, false));
    try std.testing.expect(recorder.saw("failure: Not enough space on"));
    try std.testing.expect(recorder.saw("Nothing in the game was changed."));

    // Space that can't be told isn't a refusal.
    world.free_space = unknownSpace;
    var unknown: Recorder = .init(allocator, &.{});
    try checkAll(contextOf(world, &unknown), game_path, chain, false);

    // One step leaves the space to Zift, as before.
    world.free_space = tinySpace;
    var single: Recorder = .init(allocator, &.{});
    try checkAll(contextOf(world, &single), game_path, chain[0..1], false);
    try std.testing.expect(!single.saw("Not enough space"));
}
