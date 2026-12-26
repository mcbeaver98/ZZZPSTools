//! `state.zon`, next to ZZZPSTools.exe: what's installed, and answers to remember.

const std = @import("std");
const catalog = @import("catalog.zig");
const swap = @import("swap.zig");

pub const file_name = "state.zon";

pub const Game = struct {
    folder: []const u8,
    /// The client program, e.g. `ZenlessZoneZeroBeta.exe`.
    exe_name: []const u8,
};

/// A finished build in `builds/<folder>/` and the versions it was built from.
pub const Build = struct {
    folder: []const u8,
    selection: catalog.Entry,
    /// Whether the player picked this build's commit on purpose, rather than taking the newest.
    picked: bool = false,
};

pub const FileHash = struct {
    name: []const u8,
    /// Lowercase hex SHA-256.
    sha256: []const u8,
};

pub const Answers = struct {
    show_console: bool = true,
    save_logs: bool = false,
    /// The battle summary after each battle (spec section 9.6), turned on or off with b.
    show_summary: bool = true,
    last_uid: ?u32 = null,
};

/// Live audio (live-audio spec 3.1): the live game's voices and sounds swapped into the beta.
pub const LiveAudio = struct {
    on: bool = false,
    /// The live game's folder, the one with `ZenlessZoneZero_Data`.
    live_folder: []const u8 = "",
    /// The beta folder whose `live-audio` holds the copy of the live audio.
    game_folder: []const u8 = "",
    /// The live audio's fingerprint when it was last copied (`livecopy.livePrint`).
    live_print: []const u8 = "",
    /// The beta's lists' fingerprint when its store was made (`liveaudio.betaPrint`).
    beta_print: []const u8 = "",
};

/// An update in steps under way (stepped-updates spec 3.8): what it's going to, and where it is.
pub const SteppedUpdate = struct {
    /// The version the update ends on, with the server and patch built for it.
    selection: catalog.Entry,
    picked: bool = false,
    /// The step being applied.
    from: []const u8,
    to: []const u8,
};

pub const State = struct {
    format: u32 = 1,
    game: ?Game = null,
    active: ?Build = null,
    previous: ?Build = null,
    /// `remielle.exe` and `thaumiel.dll` as installed in the game folder.
    patch_files: []const FileHash = &.{},
    /// Whether `patch_files`' `thaumiel.dll` is a combat logger the player chose to keep
    /// (combat-logger spec 3.2), so reinstalling the patch leaves it in the game folder.
    combat_logger: bool = false,
    /// The game version the "doesn't support" question was last answered for (complete-logger
    /// spec 3.2). While it's the game's version, that question isn't asked.
    logger_answered: []const u8 = "",
    /// The game version the logger's status file said it wasn't made for (complete-logger spec 3.5).
    logger_refused: []const u8 = "",
    /// Each downloaded source archive, by its `sources/` folder name.
    source_archives: []const FileHash = &.{},
    /// The last version list fetched, and when (Unix seconds).
    catalog: []const catalog.Entry = &.{},
    /// Each used server branch's newest commit, as of the same fetch as `catalog`.
    heads: []const catalog.Head = &.{},
    catalog_time: i64 = 0,
    answers: Answers = .{},
    /// The session folder whose battles are being filed (spec 3.3). Cleared once they all are.
    battle_session: ?[]const u8 = null,
    /// Null until live audio was asked about with a yes, or found set up.
    live_audio: ?LiveAudio = null,
    /// Written by `update` for two or more steps. `finish` and `rollback` clear it.
    stepped: ?SteppedUpdate = null,
    /// The folder a full client is being unpacked into while its archive is used up, until it's done.
    unpacking: ?[]const u8 = null,
};

/// The SHA-256 of the kept combat logger, as `game.installPatch` takes it, or null when none is kept.
pub fn loggerHash(state: State) ?[]const u8 {
    if (!state.combat_logger) return null;
    for (state.patch_files) |file| {
        if (std.mem.eql(u8, file.name, "thaumiel.dll")) return file.sha256;
    }
    return null;
}

/// Reads `state.zon` from `dir`. No file means nothing is set up yet; a file that can't be
/// read as a state is `error.StateDamaged`. Everything is allocated with `arena`.
pub fn load(arena: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !State {
    const text = dir.readFileAllocOptions(io, file_name, arena, .limited(16 * 1024 * 1024), .of(u8), 0) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => |e| return e,
    };
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(State, .{
        .gpa = arena,
        .arena = arena,
        .source = text,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => err,
        error.ParseZon => error.StateDamaged,
    };
}

/// Writes `state.zon` in `dir` through a temporary file and a rename, so it's never half-written.
pub fn save(io: std.Io, dir: std.Io.Dir, state: State) !void {
    var atomic = try dir.createFileAtomic(io, file_name, .{ .replace = true });
    defer atomic.deinit(io);
    var buffer: [4096]u8 = undefined;
    var writer = atomic.file.writer(io, &buffer);
    try std.zon.stringify.serialize(state, .{}, &writer.interface);
    try writer.interface.writeByte('\n');
    try writer.interface.flush();
    try swap.replace(io, &atomic);
}

/// Held around each load, change and save of state.zon that the window can race with while the
/// servers run, so two threads of this program never undo each other's. Hold it only for that:
/// never take it twice on one thread, and never with another lock held. The saves before `run`'s
/// servers start don't take it, and that is harmless: no change can be sent yet. Another program
/// (ctl in another window) can still save in between, so a save always loads the state again first
/// (`rememberUid`, `servers.takeLockFor`), rather than writing back one read before a question.
pub var turn: std.Io.Mutex = .init;

/// Keeps `uid` as the last player used (`answers.last_uid`), taking its turn. Writes nothing when it is already.
pub fn rememberUid(arena: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, uid: u32) !void {
    turn.lockUncancelable(io);
    defer turn.unlock(io);
    var current = try load(arena, io, dir);
    if (current.answers.last_uid == uid) return;
    current.answers.last_uid = uid;
    try save(io, dir, current);
}

test "a save waits for a program that has state.zon open for a moment" {
    const testing_mod = @import("testing.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try save(io, tmp.dir, .{ .answers = .{ .last_uid = 666 } });

    // As a sync client or antivirus software has it: others may read and write it, not replace it.
    const held = try testing_mod.holdLikeGame(a, try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, file_name }));
    const Reader = struct {
        fn done(handle: std.os.windows.HANDLE) void {
            std.testing.io.sleep(.fromMilliseconds(250), .awake) catch {};
            testing_mod.release(handle);
        }
    };
    const reader = try std.Thread.spawn(.{}, Reader.done, .{held});
    defer reader.join();
    try save(io, tmp.dir, .{ .answers = .{ .last_uid = 667 } });
    try std.testing.expectEqual(@as(?u32, 667), (try load(a, io, tmp.dir)).answers.last_uid);
}

pub const sample_entry: catalog.Entry = .{
    .source = .battlestats,
    .client_version = "CNBetaWin3.3.4",
    .server = .{ .branch = "0.1.x", .commit = "99b9293b95950043ef45d7e901624c6c56791238", .zig = "0.16.0" },
    .patch = .{ .branch = "master", .commit = "5834079284e01d020830d86e6877a714cb608ac7", .zig = "0.16.0" },
    .exe_name = "ZenlessZoneZeroBeta.exe",
};

test "an update in steps round-trips, and an older state.zon without one still loads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try save(io, tmp.dir, .{ .stepped = .{ .selection = sample_entry, .picked = true, .from = "CNBetaWin3.3.4", .to = "CNBetaWin3.4.1" } });
    const loaded = (try load(allocator, io, tmp.dir)).stepped.?;
    try std.testing.expect(loaded.picked);
    try std.testing.expectEqualStrings("CNBetaWin3.4.1", loaded.to);

    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = ".{ .format = 1 }" });
    try std.testing.expect((try load(allocator, io, tmp.dir)).stepped == null);
}

test "state.zon round-trips, including Windows paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const fresh = try load(allocator, io, tmp.dir);
    try std.testing.expect(fresh.active == null and fresh.game == null);

    try save(io, tmp.dir, .{
        .game = .{ .folder = "D:\\Games\\ZZZ 3.3.4", .exe_name = "ZenlessZoneZeroBeta.exe" },
        .active = .{ .folder = "battlestats-CNBetaWin3.3.4-99b9293b-58340792", .selection = sample_entry, .picked = true },
        .patch_files = &.{.{ .name = "thaumiel.dll", .sha256 = &@as([64]u8, @splat('a')) }},
        .catalog = &.{sample_entry},
        .heads = &.{.{ .source = .battlestats, .branch = "0.1.x", .commit = "99b9293b95950043ef45d7e901624c6c56791238", .zig = "0.16.0", .versions = &.{ "CNBetaWin3.3.4", "CNBetaWin3.3.5" } }},
        .catalog_time = 1790622917,
        .answers = .{ .save_logs = true, .last_uid = 666 },
    });
    const loaded = try load(allocator, io, tmp.dir);
    try std.testing.expectEqualStrings("D:\\Games\\ZZZ 3.3.4", loaded.game.?.folder);
    try std.testing.expectEqualStrings("0.1.x", loaded.active.?.selection.server.branch);
    try std.testing.expectEqual(catalog.Source.battlestats, loaded.catalog[0].source);
    try std.testing.expect(loaded.active.?.picked);
    try std.testing.expectEqual(@as(usize, 1), loaded.heads.len);
    try std.testing.expectEqualStrings("0.1.x", loaded.heads[0].branch);
    try std.testing.expectEqual(@as(usize, 2), loaded.heads[0].versions.len);
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", loaded.heads[0].versions[1]);
    try std.testing.expect(loaded.previous == null);
    try std.testing.expectEqual(@as(?u32, 666), loaded.answers.last_uid);
    try std.testing.expect(loaded.answers.save_logs and loaded.answers.show_console);

    var it = tmp.dir.iterate();
    var names: usize = 0;
    while (try it.next(io)) |entry| {
        try std.testing.expectEqualStrings(file_name, entry.name);
        names += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), names);
}

test "an older state.zon without heads or picked still loads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // As the version before heads and picked wrote it.
    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data =
        \\.{
        \\    .format = 1,
        \\    .active = .{
        \\        .folder = "b",
        \\        .selection = .{
        \\            .source = .battlestats,
        \\            .client_version = "CNBetaWin3.3.4",
        \\            .server = .{ .branch = "0.1.x", .commit = "99b9293b95950043ef45d7e901624c6c56791238", .zig = "0.16.0" },
        \\            .patch = .{ .branch = "master", .commit = "5834079284e01d020830d86e6877a714cb608ac7", .zig = "0.16.0" },
        \\            .exe_name = "ZenlessZoneZeroBeta.exe",
        \\        },
        \\    },
        \\    .catalog = .{
        \\        .{
        \\            .source = .battlestats,
        \\            .client_version = "CNBetaWin3.3.4",
        \\            .server = .{ .branch = "0.1.x", .commit = "99b9293b95950043ef45d7e901624c6c56791238", .zig = "0.16.0" },
        \\            .patch = .{ .branch = "master", .commit = "5834079284e01d020830d86e6877a714cb608ac7", .zig = "0.16.0" },
        \\            .exe_name = "ZenlessZoneZeroBeta.exe",
        \\        },
        \\    },
        \\}
    });
    const loaded = try load(arena.allocator(), io, tmp.dir);
    try std.testing.expectEqualStrings("b", loaded.active.?.folder);
    try std.testing.expect(!loaded.active.?.picked);
    try std.testing.expectEqual(@as(usize, 1), loaded.catalog.len);
    try std.testing.expectEqual(@as(usize, 0), loaded.heads.len);
}

test "an older state.zon without the logger's memory loads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = ".{ .combat_logger = true }" });
    const older = try load(arena.allocator(), io, tmp.dir);
    try std.testing.expectEqualStrings("", older.logger_answered);
    try std.testing.expectEqualStrings("", older.logger_refused);

    try save(io, tmp.dir, .{ .logger_answered = "CNBetaWin3.4.2", .logger_refused = "CNBetaWin3.4.1" });
    const saved = try load(arena.allocator(), io, tmp.dir);
    try std.testing.expectEqualStrings("CNBetaWin3.4.2", saved.logger_answered);
    try std.testing.expectEqualStrings("CNBetaWin3.4.1", saved.logger_refused);
}

test "an older state.zon without combat_logger loads with no logger kept" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = ".{ .patch_files = .{.{ .name = \"thaumiel.dll\", .sha256 = \"abc\" }} }" });
    const older = try load(arena.allocator(), io, tmp.dir);
    try std.testing.expect(!older.combat_logger);
    try std.testing.expectEqual(@as(?[]const u8, null), loggerHash(older));

    try save(io, tmp.dir, .{
        .patch_files = &.{ .{ .name = "remielle.exe", .sha256 = "def" }, .{ .name = "thaumiel.dll", .sha256 = "abc" } },
        .combat_logger = true,
    });
    const kept = try load(arena.allocator(), io, tmp.dir);
    try std.testing.expect(kept.combat_logger);
    try std.testing.expectEqualStrings("abc", loggerHash(kept).?);
}

test "an older state.zon without live_audio loads with it null, and live_audio round-trips" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = ".{ .format = 1 }" });
    try std.testing.expect((try load(arena.allocator(), io, tmp.dir)).live_audio == null);

    try save(io, tmp.dir, .{ .live_audio = .{
        .on = true,
        .live_folder = "D:\\SteamLibrary\\steamapps\\common\\Zenless Zone Zero\\games\\ZenlessZoneZero Game",
        .game_folder = "D:\\Games\\ZZZ 3.4.1",
        .live_print = "abc",
        .beta_print = "def",
    } });
    const loaded = (try load(arena.allocator(), io, tmp.dir)).live_audio.?;
    try std.testing.expect(loaded.on);
    try std.testing.expectEqualStrings("D:\\SteamLibrary\\steamapps\\common\\Zenless Zone Zero\\games\\ZenlessZoneZero Game", loaded.live_folder);
    try std.testing.expectEqualStrings("D:\\Games\\ZZZ 3.4.1", loaded.game_folder);
    try std.testing.expectEqualStrings("abc", loaded.live_print);
    try std.testing.expectEqualStrings("def", loaded.beta_print);
}

test "a damaged state.zon is reported, not guessed at" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = ".{ .game = .{ .folder = " });
    try std.testing.expectError(error.StateDamaged, load(arena.allocator(), io, tmp.dir));
}

test "the last UID and another answer, saved from two threads, are both kept" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try save(io, tmp.dir, .{ .answers = .{ .show_summary = true, .last_uid = 667 } });

    const Remember = struct {
        fn run(dir: std.Io.Dir, failed: *bool) void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            for (0..50) |n| {
                rememberUid(arena.allocator(), io, dir, if (n % 2 == 0) 667 else 666) catch {
                    failed.* = true;
                };
            }
        }
    };
    const Flip = struct {
        fn run(dir: std.Io.Dir, failed: *bool) void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            for (0..50) |n| {
                turn.lockUncancelable(io);
                defer turn.unlock(io);
                var current = load(arena.allocator(), io, dir) catch {
                    failed.* = true;
                    continue;
                };
                // Ends on false.
                current.answers.show_summary = n % 2 == 0;
                save(io, dir, current) catch {
                    failed.* = true;
                };
            }
        }
    };
    var remember_failed = false;
    var flip_failed = false;
    const first = try std.Thread.spawn(.{}, Remember.run, .{ tmp.dir, &remember_failed });
    const second = try std.Thread.spawn(.{}, Flip.run, .{ tmp.dir, &flip_failed });
    first.join();
    second.join();
    try std.testing.expect(!remember_failed and !flip_failed);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const kept = try load(arena.allocator(), io, tmp.dir);
    try std.testing.expectEqual(@as(?u32, 666), kept.answers.last_uid);
    try std.testing.expect(!kept.answers.show_summary);
}

test "remembering the same UID again writes nothing" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try rememberUid(arena.allocator(), io, tmp.dir, 667);
    const past: std.Io.Timestamp = .fromNanoseconds(@as(i96, 1_000_000_000) * std.time.ns_per_s);
    {
        var file = try tmp.dir.openFile(io, file_name, .{ .mode = .read_write });
        defer file.close(io);
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = past } });
    }
    try rememberUid(arena.allocator(), io, tmp.dir, 667);
    try std.testing.expectEqual(past.toSeconds(), (try tmp.dir.statFile(io, file_name, .{})).mtime.toSeconds());
    try rememberUid(arena.allocator(), io, tmp.dir, 666);
    try std.testing.expect((try tmp.dir.statFile(io, file_name, .{})).mtime.toSeconds() != past.toSeconds());
    try std.testing.expectEqual(@as(?u32, 666), (try load(arena.allocator(), io, tmp.dir)).answers.last_uid);
}
