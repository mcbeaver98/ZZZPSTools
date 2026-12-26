//! Live audio (live-audio spec 3.1, 3.5): finding the live game on this PC, and keeping a
//! copy of its audio next to the beta. The live game is only ever read.

const std = @import("std");
const zift = @import("zift");
const liveaudio = @import("liveaudio.zig");
const testing = @import("testing.zig");
const Events = @import("events.zig").Events;
const Recorder = @import("events.zig").Recorder;
const System = @import("system.zig").System;
const win = @import("win.zig");

/// The live game's program; its audio is only copied while it isn't running.
pub const live_exe = "ZenlessZoneZero.exe";

/// Whether `folder` is the live game: it has `ZenlessZoneZero_Data\StreamingAssets\Audio`.
pub fn isLive(io: std.Io, folder: []const u8) bool {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const audio = std.fmt.bufPrint(&buffer, "{s}\\ZenlessZoneZero_Data\\StreamingAssets\\Audio", .{folder}) catch return false;
    var dir = std.Io.Dir.cwd().openDir(io, audio, .{}) catch return false;
    dir.close(io);
    return true;
}

/// A folder as a player or the registry writes it: without quotes, spaces or a trailing
/// slash, with `\`, and without a trailing `\ZenlessZoneZero_Data`.
pub fn cleanFolder(allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\"");
    const slashed = try std.mem.replaceOwned(u8, allocator, trimmed, "/", "\\");
    var folder: []const u8 = std.mem.trimEnd(u8, slashed, "\\");
    if (std.ascii.endsWithIgnoreCase(folder, "\\ZenlessZoneZero_Data")) folder = folder[0 .. folder.len - "\\ZenlessZoneZero_Data".len];
    return folder;
}

/// The live game folders on this PC (live-audio spec 3.1): HoYoPlay's, then Steam's libraries,
/// then the usual folders on each drive. Only real live games, each once.
pub fn find(allocator: std.mem.Allocator, io: std.Io, system: System) ![]const []const u8 {
    var candidates: std.ArrayList([]const u8) = .empty;
    try candidates.appendSlice(allocator, try system.registryStrings(allocator, "Software\\Cognosphere\\HYP", "GameInstallPath"));
    for (try system.registryStrings(allocator, "Software\\Valve\\Steam", "SteamPath")) |raw| {
        const steam = try cleanFolder(allocator, raw);
        var libraries: std.ArrayList([]const u8) = .empty;
        try libraries.append(allocator, steam);
        const vdf = try std.fs.path.join(allocator, &.{ steam, "steamapps", "libraryfolders.vdf" });
        if (std.Io.Dir.cwd().readFileAlloc(io, vdf, allocator, .limited(1024 * 1024))) |text| {
            try libraries.appendSlice(allocator, try libraryPaths(allocator, text));
        } else |_| {}
        for (libraries.items) |library| try candidates.append(allocator, try std.fs.path.join(allocator, &.{ library, "steamapps", "common", "Zenless Zone Zero", "games", "ZenlessZoneZero Game" }));
    }
    for (try system.drives(allocator)) |letter| {
        for ([_][]const u8{ "Program Files\\HoYoPlay\\games\\ZenlessZoneZero Game", "HoYoPlay\\games\\ZenlessZoneZero Game", "Program Files\\Epic Games\\ZenlessZoneZero", "Games\\ZenlessZoneZero Game" }) |place| {
            try candidates.append(allocator, try std.fmt.allocPrint(allocator, "{c}:\\{s}", .{ letter, place }));
        }
    }
    var found: std.ArrayList([]const u8) = .empty;
    outer: for (candidates.items) |raw| {
        const folder = try cleanFolder(allocator, raw);
        if (folder.len == 0 or !isLive(io, folder)) continue;
        for (found.items) |seen| if (std.ascii.eqlIgnoreCase(seen, folder)) continue :outer;
        try found.append(allocator, folder);
    }
    return found.items;
}

/// The `"path"` values of Steam's `libraryfolders.vdf`, unescaped.
fn libraryPaths(allocator: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (!std.mem.startsWith(u8, trimmed, "\"path\"")) continue;
        const rest = std.mem.trim(u8, trimmed["\"path\"".len..], " \t");
        if (rest.len < 2 or rest[0] != '"' or rest[rest.len - 1] != '"') continue;
        try paths.append(allocator, try std.mem.replaceOwned(u8, allocator, rest[1 .. rest.len - 1], "\\\\", "\\"));
    }
    return paths.items;
}

/// The live game's two audio folders and where each is copied.
fn pairs(allocator: std.mem.Allocator, live_folder: []const u8, p: ?liveaudio.Paths) ![2]struct { from: []const u8, to: []const u8 } {
    return .{
        .{ .from = try std.fs.path.join(allocator, &.{ live_folder, "ZenlessZoneZero_Data", "StreamingAssets", "Audio" }), .to = if (p) |paths| paths.live_sa else "" },
        .{ .from = try std.fs.path.join(allocator, &.{ live_folder, "ZenlessZoneZero_Data", "Persistent", "Audio" }), .to = if (p) |paths| paths.live_pers else "" },
    };
}

/// The size of the live game's audio, both folders.
pub fn audioSize(allocator: std.mem.Allocator, io: std.Io, live_folder: []const u8) !u64 {
    var total: u64 = 0;
    for (try pairs(allocator, live_folder, null)) |pair| {
        for (try liveaudio.filesUnder(allocator, io, pair.from)) |rel| {
            total += (try std.Io.Dir.cwd().statFile(io, try std.fs.path.join(allocator, &.{ pair.from, rel }), .{})).size;
        }
    }
    return total;
}

/// A fingerprint of the live audio (lowercase hex SHA-256 of the sorted `rel|size|mtime`
/// lines of both folders), to notice that the live game was updated.
pub fn livePrint(allocator: std.mem.Allocator, io: std.Io, live_folder: []const u8) ![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    for (try pairs(allocator, live_folder, null), [_][]const u8{ "StreamingAssets", "Persistent" }) |pair, kind| {
        for (try liveaudio.filesUnder(allocator, io, pair.from)) |rel| {
            const stat = try std.Io.Dir.cwd().statFile(io, try std.fs.path.join(allocator, &.{ pair.from, rel }), .{});
            try lines.append(allocator, try std.fmt.allocPrint(allocator, "{s}\\{s}|{d}|{d}", .{ kind, rel, stat.size, stat.mtime.nanoseconds }));
        }
    }
    std.mem.sort([]const u8, lines.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(try std.mem.join(allocator, "\n", lines.items), &digest, .{});
    return allocator.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

/// A live file the copy lacks, or has with another size or time.
const Needed = struct { from: []const u8, to: []const u8, size: u64, mtime: std.Io.Timestamp };

fn needed(allocator: std.mem.Allocator, io: std.Io, live_folder: []const u8, p: liveaudio.Paths) ![]Needed {
    const cwd = std.Io.Dir.cwd();
    var list: std.ArrayList(Needed) = .empty;
    for (try pairs(allocator, live_folder, p)) |pair| {
        for (try liveaudio.filesUnder(allocator, io, pair.from)) |rel| {
            const from = try std.fs.path.join(allocator, &.{ pair.from, rel });
            const to = try std.fs.path.join(allocator, &.{ pair.to, rel });
            const live = try cwd.statFile(io, from, .{});
            if (cwd.statFile(io, to, .{})) |copy| {
                if (copy.size == live.size and copy.mtime.nanoseconds == live.mtime.nanoseconds) continue;
            } else |_| {}
            try list.append(allocator, .{ .from = from, .to = to, .size = live.size, .mtime = live.mtime });
        }
    }
    return list.items;
}

/// How many bytes the copy still needs from the live game.
pub fn copyNeeded(allocator: std.mem.Allocator, io: std.Io, live_folder: []const u8, p: liveaudio.Paths) !u64 {
    var total: u64 = 0;
    for (try needed(allocator, io, live_folder, p)) |file| total += file.size;
    return total;
}

const part_suffix = ".zzzps-part";

/// Brings the copy in `live-audio\live` up to date with the live game (live-audio spec 3.1):
/// files missing or of another size or time are copied (to `<name>.zzzps-part`, then renamed,
/// with the live file's time), and files the live game no longer has are removed. Ctrl+C is
/// noticed between files (`error.Interrupted`).
pub fn mirror(allocator: std.mem.Allocator, io: std.Io, events: Events, live_folder: []const u8, p: liveaudio.Paths) !void {
    const cwd = std.Io.Dir.cwd();
    const todo = try needed(allocator, io, live_folder, p);
    var total: u64 = 0;
    for (todo) |file| total += file.size;
    var done: u64 = 0;
    defer if (todo.len != 0) events.progressDone();
    for (todo) |file| {
        if (zift.stopRequested()) return error.Interrupted;
        const part = try std.fmt.allocPrint(allocator, "{s}{s}", .{ file.to, part_suffix });
        try cwd.createDirPath(io, std.fs.path.dirname(file.to).?);
        errdefer cwd.deleteFile(io, part) catch {};
        try liveaudio.copyInPlace(io, file.from, part);
        {
            var copy = try cwd.openFile(io, part, .{ .mode = .read_write });
            defer copy.close(io);
            try copy.setTimestamps(io, .{ .modify_timestamp = .{ .new = file.mtime } });
        }
        try std.Io.Dir.rename(cwd, part, cwd, file.to, io);
        done += file.size;
        events.progress("Copying live audio", done, total);
    }
    // What the live game dropped (and anything half-copied before) goes.
    for (try pairs(allocator, live_folder, p)) |pair| {
        for (try liveaudio.filesUnder(allocator, io, pair.to)) |rel| {
            const live = try std.fs.path.join(allocator, &.{ pair.from, rel });
            if (!std.mem.endsWith(u8, rel, part_suffix) and isFile(io, live)) continue;
            try cwd.deleteFile(io, try std.fs.path.join(allocator, &.{ pair.to, rel }));
        }
    }
}

fn isFile(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

/// Whether the live game is running.
pub fn liveRunning(system: System, allocator: std.mem.Allocator) !bool {
    return win.anyNamed(try system.processes(allocator), live_exe);
}

/// Whether `dir`'s drive can hold hard links: one is made there and removed.
pub fn canHardLink(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) bool {
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, dir) catch return false;
    const first = std.fs.path.join(allocator, &.{ dir, ".zzzps-link-test" }) catch return false;
    const second = std.fs.path.join(allocator, &.{ dir, ".zzzps-link-test-2" }) catch return false;
    defer cwd.deleteFile(io, first) catch {};
    defer cwd.deleteFile(io, second) catch {};
    cwd.writeFile(io, .{ .sub_path = first, .data = "" }) catch return false;
    win.hardLink(allocator, first, second) catch return false;
    return true;
}

fn writeAt(allocator: std.mem.Allocator, io: std.Io, folder: []const u8, rel: []const u8, data: []const u8) !void {
    const full = try std.fs.path.join(allocator, &.{ folder, rel });
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(full).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = data });
}

fn readAt(allocator: std.mem.Allocator, io: std.Io, folder: []const u8, rel: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(allocator, &.{ folder, rel }), allocator, .unlimited);
}

fn tmpPath(allocator: std.mem.Allocator, tmp: *const std.testing.TmpDir) ![]const u8 {
    return std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
}

/// A pretend live game at `folder`, with two StreamingAssets audio files and one Persistent.
fn pretendLiveGame(allocator: std.mem.Allocator, io: std.Io, folder: []const u8) !void {
    try writeAt(allocator, io, folder, "ZenlessZoneZero_Data\\StreamingAssets\\Audio\\Windows\\Full\\SoundBank_SFX_0.pck", "live sfx");
    try writeAt(allocator, io, folder, "ZenlessZoneZero_Data\\StreamingAssets\\Audio\\Windows\\Min\\Minimum.pck", "live min");
    try writeAt(allocator, io, folder, "ZenlessZoneZero_Data\\Persistent\\Audio\\Windows\\Full\\En\\SoundBank_En_0.pck", "live english");
}

test "the live game is found through HoYoPlay, Steam and drive folders" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpPath(a, &tmp);
    const hoyoplay = try std.fs.path.join(a, &.{ root, "HoYoPlay", "games", "ZenlessZoneZero Game" });
    try pretendLiveGame(a, io, hoyoplay);
    const steam = try std.fs.path.join(a, &.{ root, "Steam" });
    const library = try std.fs.path.join(a, &.{ root, "SteamLibrary" });
    const steam_game = try std.fs.path.join(a, &.{ library, "steamapps", "common", "Zenless Zone Zero", "games", "ZenlessZoneZero Game" });
    try pretendLiveGame(a, io, steam_game);
    const escaped = try std.mem.replaceOwned(u8, a, library, "\\", "\\\\");
    try writeAt(a, io, steam, "steamapps\\libraryfolders.vdf", try std.fmt.allocPrint(a, "\"libraryfolders\"\n{{\n\t\"0\"\n\t{{\n\t\t\"path\"\t\t\"{s}\"\n\t}}\n}}\n", .{escaped}));
    const no_audio = try std.fs.path.join(a, &.{ root, "Empty" });
    try std.Io.Dir.cwd().createDirPath(io, no_audio);

    var fake: testing.FakeSystem = .{ .registry = &.{
        .{ .key = "Software\\Cognosphere\\HYP\\1_0\\nap_cn", .value = "GameInstallPath", .data = hoyoplay },
        .{ .key = "Software\\Cognosphere\\HYP\\1_0\\other", .value = "GameInstallPath", .data = no_audio },
        .{ .key = "Software\\Valve\\Steam", .value = "SteamPath", .data = try std.mem.replaceOwned(u8, a, steam, "\\", "/") },
    } };
    const found = try find(a, io, fake.system());
    try std.testing.expectEqual(@as(usize, 2), found.len);
    try std.testing.expectEqualStrings(hoyoplay, found[0]);
    try std.testing.expectEqualStrings(steam_game, found[1]);
}

test "a live game folder written with quotes and a trailing backslash is found once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const game = try std.fs.path.join(a, &.{ try tmpPath(a, &tmp), "Zenless Zone Zero", "games", "ZenlessZoneZero Game" });
    try pretendLiveGame(a, io, game);
    var fake: testing.FakeSystem = .{ .registry = &.{
        .{ .key = "Software\\Cognosphere\\HYP\\1_0\\nap_global", .value = "GameInstallPath", .data = try std.fmt.allocPrint(a, "\"{s}\\\"", .{game}) },
        .{ .key = "Software\\Cognosphere\\HYP\\1_0\\nap_cn", .value = "GameInstallPath", .data = try std.ascii.allocUpperString(a, game) },
    } };
    const found = try find(a, io, fake.system());
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings(game, found[0]);
    try std.testing.expect(isLive(io, game));
}

test "the copy copies only what changed and drops what live dropped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpPath(a, &tmp);
    const live = try std.fs.path.join(a, &.{ root, "live" });
    try pretendLiveGame(a, io, live);
    const p = try liveaudio.paths(a, try std.fs.path.join(a, &.{ root, "beta" }), "ZenlessZoneZeroBeta.exe");
    var recorder: Recorder = .init(a, &.{});

    try std.testing.expectEqual(@as(u64, "live sfx".len + "live min".len + "live english".len), try audioSize(a, io, live));
    try std.testing.expectEqual(try audioSize(a, io, live), try copyNeeded(a, io, live, p));
    try mirror(a, io, recorder.events(), live, p);
    try std.testing.expectEqualStrings("live sfx", try readAt(a, io, p.live_sa, "Windows\\Full\\SoundBank_SFX_0.pck"));
    try std.testing.expectEqualStrings("live english", try readAt(a, io, p.live_pers, "Windows\\Full\\En\\SoundBank_En_0.pck"));
    try std.testing.expectEqual(@as(u64, 0), try copyNeeded(a, io, live, p));

    const sa = try std.fs.path.join(a, &.{ live, "ZenlessZoneZero_Data", "StreamingAssets", "Audio" });
    try writeAt(a, io, sa, "Windows\\Full\\SoundBank_SFX_0.pck", "live sfx, patched");
    try std.Io.Dir.cwd().deleteFile(io, try std.fs.path.join(a, &.{ sa, "Windows\\Min\\Minimum.pck" }));
    try std.testing.expectEqual(@as(u64, "live sfx, patched".len), try copyNeeded(a, io, live, p));
    try mirror(a, io, recorder.events(), live, p);
    try std.testing.expectEqualStrings("live sfx, patched", try readAt(a, io, p.live_sa, "Windows\\Full\\SoundBank_SFX_0.pck"));
    try std.testing.expectError(error.FileNotFound, readAt(a, io, p.live_sa, "Windows\\Min\\Minimum.pck"));
    for (try liveaudio.filesUnder(a, io, p.store)) |rel| try std.testing.expect(!std.mem.endsWith(u8, rel, ".zzzps-part"));
    // The live game itself is only read.
    try std.testing.expectEqualStrings("live sfx, patched", try readAt(a, io, sa, "Windows\\Full\\SoundBank_SFX_0.pck"));
    try std.testing.expectEqual(@as(u64, 0), try copyNeeded(a, io, live, p));
}

test "the live fingerprint changes with the live audio" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const live = try tmpPath(a, &tmp);
    try pretendLiveGame(a, io, live);
    const first = try livePrint(a, io, live);
    try std.testing.expectEqual(@as(usize, 64), first.len);
    try std.testing.expectEqualStrings(first, try livePrint(a, io, live));
    try liveaudio.setModified(a, io, try std.fs.path.join(a, &.{ live, "ZenlessZoneZero_Data", "StreamingAssets", "Audio", "Windows", "Full" }), "SoundBank_SFX_0.pck", 1_800_000_000);
    try std.testing.expect(!std.mem.eql(u8, first, try livePrint(a, io, live)));
}

test "Ctrl+C stops the copy between files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpPath(a, &tmp);
    const live = try std.fs.path.join(a, &.{ root, "live" });
    try pretendLiveGame(a, io, live);
    const p = try liveaudio.paths(a, try std.fs.path.join(a, &.{ root, "beta" }), "ZenlessZoneZeroBeta.exe");
    var recorder: Recorder = .init(a, &.{});
    recorder.stop_after_bytes = 1;
    defer zift.clearStop();

    try std.testing.expectError(error.Interrupted, mirror(a, io, recorder.events(), live, p));
    // One file was copied, then it stopped; nothing is left half-copied.
    try std.testing.expectEqual(@as(usize, 1), (try liveaudio.filesUnder(a, io, p.store)).len);
    try std.testing.expect(try copyNeeded(a, io, live, p) > 0);
}

test "the copy is brought up to date over files the game made read-only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpPath(a, &tmp);
    const live = try std.fs.path.join(a, &.{ root, "Live" });
    try pretendLiveGame(a, io, live);
    const p = try liveaudio.paths(a, try std.fs.path.join(a, &.{ root, "game" }), "ZenlessZoneZeroBeta.exe");
    var recorder: Recorder = .init(a, &.{});
    try mirror(a, io, recorder.events(), live, p);
    // What a voices import leaves: links into the beta, which the game's file check marks read-only.
    const sfx = "Windows\\Full\\SoundBank_SFX_0.pck";
    const english = "Windows\\Full\\En\\SoundBank_En_0.pck";
    for ([_][2][]const u8{ .{ p.live_sa, sfx }, .{ p.live_pers, english } }) |file| {
        const from = try std.fs.path.join(a, &.{ file[0], file[1] });
        const to = try std.fs.path.join(a, &.{ p.persistent, file[1] });
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(to).?);
        try win.hardLink(a, from, to);
        try win.setReadOnly(a, to, true);
    }
    // The live game was updated: one file changed, one gone.
    try writeAt(a, io, live, "ZenlessZoneZero_Data\\StreamingAssets\\Audio\\" ++ sfx, "newer live sfx");
    try std.Io.Dir.cwd().deleteFile(io, try std.fs.path.join(a, &.{ live, "ZenlessZoneZero_Data\\Persistent\\Audio", english }));
    try mirror(a, io, recorder.events(), live, p);
    try std.testing.expectEqualStrings("newer live sfx", try readAt(a, io, p.live_sa, sfx));
    try std.testing.expect(!isFile(io, try std.fs.path.join(a, &.{ p.live_pers, english })));
    // The beta's own names keep what they had.
    try std.testing.expectEqualStrings("live sfx", try readAt(a, io, p.persistent, sfx));
    try std.testing.expectEqualStrings("live english", try readAt(a, io, p.persistent, english));
}
