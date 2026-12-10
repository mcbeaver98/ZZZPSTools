//! The players on this server, read from the server's `Persistent/` files, and backups of them.

const std = @import("std");
const words = @import("words.zig");
const zon = @import("zon.zig");

pub const default_base_uid: u32 = 666;
/// How many `Persistent-<date>` backups `update` keeps in `backups/` (spec section 9.1).
pub const kept_backups = 10;

pub const Save = struct {
    bytes: u64,
    /// Unix seconds.
    modified: i64,
};

pub const Player = struct {
    uid: u32,
    /// From `Persistent/SDK/passwd`, when it's there.
    username: ?[]const u8,
    /// `USD_<uid>.bin`, once the player has logged in and been saved.
    save: ?Save,
};

const account_ids_path = "Persistent/LocalStorage/GENERAL_DATA.bin";
const passwd_path = "Persistent/SDK/passwd";
const name_bytes = 32;

/// Every account the game server knows, in UID order. UID = `base_uid` + the account's
/// position in `GENERAL_DATA.bin` (a list of little-endian u64 account IDs). Account ID
/// *k* is username number *k − 1* in `passwd`. `data_dir` is the servers' working folder.
pub fn list(allocator: std.mem.Allocator, io: std.Io, data_dir: std.Io.Dir, base_uid: u32) ![]Player {
    const ids = data_dir.readFileAlloc(io, account_ids_path, allocator, .limited(64 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => |e| return e,
    };
    if (ids.len % 8 != 0) return error.SaveDataDamaged;
    const passwd = data_dir.readFileAlloc(io, passwd_path, allocator, .limited(64 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => |e| return e,
    };
    const names = if (passwd.len >= 8) blk: {
        const count = std.mem.readInt(u64, passwd[0..8], .little);
        const available = (passwd.len - 8) / name_bytes;
        break :blk passwd[8..][0 .. @min(count, available) * name_bytes];
    } else "";

    const players = try allocator.alloc(Player, ids.len / 8);
    for (players, 0..) |*player, index| {
        const account = std.mem.readInt(u64, ids[index * 8 ..][0..8], .little);
        const uid = base_uid + @as(u32, @intCast(index));
        player.* = .{ .uid = uid, .username = username(names, account), .save = try saveOf(allocator, io, data_dir, uid) };
    }
    return players;
}

/// One line about `player` for lists: `UID 666  tester  save 9 bytes, 2026-10-07`.
pub fn describe(allocator: std.mem.Allocator, player: Player) ![]const u8 {
    const name = player.username orelse "(name unknown)";
    const save = player.save orelse return std.fmt.allocPrint(allocator, "UID {d}  {s}  no save yet", .{ player.uid, name });
    var size_buffer: [32]u8 = undefined;
    var date_buffer: [19]u8 = undefined;
    return std.fmt.allocPrint(allocator, "UID {d}  {s}  save {s}, {s}", .{ player.uid, name, words.size(&size_buffer, save.bytes), stamp(&date_buffer, save.modified)[0..10] });
}

fn username(names: []const u8, account: u64) ?[]const u8 {
    if (account == 0 or account > names.len / name_bytes) return null;
    const slot = names[(account - 1) * name_bytes ..][0..name_bytes];
    const name = slot[0 .. std.mem.indexOfScalar(u8, slot, 0) orelse name_bytes];
    return if (name.len == 0) null else name;
}

fn saveOf(allocator: std.mem.Allocator, io: std.Io, data_dir: std.Io.Dir, uid: u32) !?Save {
    const path = try savePath(allocator, uid);
    const stat = data_dir.statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => |e| return e,
    };
    return .{ .bytes = stat.size, .modified = stat.mtime.toSeconds() };
}

/// Where a player's save is, inside the servers' working folder.
pub fn savePath(allocator: std.mem.Allocator, uid: u32) ![]u8 {
    return std.fmt.allocPrint(allocator, "Persistent/LocalStorage/USD_{d}.bin", .{uid});
}

/// Copies a player's save to `backups_dir/USD_<uid>-<stamp>.bin`, or `-2`, `-3`... when that name
/// is taken, so a backup is never replaced. Returns the name.
pub fn backupSave(allocator: std.mem.Allocator, io: std.Io, data_dir: std.Io.Dir, backups_dir: std.Io.Dir, uid: u32, seconds: i64) ![]const u8 {
    var buffer: [19]u8 = undefined;
    const when = stamp(&buffer, seconds);
    const save = try savePath(allocator, uid);
    var attempt: usize = 1;
    while (true) : (attempt += 1) {
        const name = if (attempt == 1)
            try std.fmt.allocPrint(allocator, "USD_{d}-{s}.bin", .{ uid, when })
        else
            try std.fmt.allocPrint(allocator, "USD_{d}-{s}-{d}.bin", .{ uid, when, attempt });
        data_dir.copyFile(save, backups_dir, name, io, .{ .replace = false }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => |e| return e,
        };
        return name;
    }
}

/// `base_player_uid` from the server's `gamesv/config.zon`, or 666 if it isn't set.
pub fn baseUid(allocator: std.mem.Allocator, config_text: []const u8) u32 {
    var doc = zon.Document.parse(allocator, config_text) catch return default_base_uid;
    defer doc.deinit(allocator);
    const value = doc.integer(doc.field(.root, "base_player_uid") orelse return default_base_uid) orelse return default_base_uid;
    return std.math.cast(u32, value) orelse default_base_uid;
}

/// Copies `data_dir/Persistent` to `backups_dir/Persistent-<stamp>/`. Returns the new
/// folder's name, or null when there's no `Persistent` folder yet.
pub fn backupPersistent(allocator: std.mem.Allocator, io: std.Io, data_dir: std.Io.Dir, backups_dir: std.Io.Dir, stamp_text: []const u8) !?[]const u8 {
    var persistent = data_dir.openDir(io, "Persistent", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => |e| return e,
    };
    defer persistent.close(io);
    const name = try std.fmt.allocPrint(allocator, "Persistent-{s}", .{stamp_text});
    var target = try backups_dir.createDirPathOpen(io, name, .{});
    defer target.close(io);
    var walker = try persistent.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| switch (entry.kind) {
        .directory => try target.createDirPath(io, entry.path),
        .file => try entry.dir.copyFile(entry.basename, target, entry.path, io, .{}),
        else => {},
    };
    return name;
}

/// Removes the oldest `Persistent-<date>` folders in `backups_dir` (opened with `.iterate`),
/// so at most `keep` are left. Their names sort by date. Returns how many were removed.
pub fn pruneBackups(allocator: std.mem.Allocator, io: std.Io, backups_dir: std.Io.Dir, keep: usize) !usize {
    var names: std.ArrayList([]const u8) = .empty;
    var it = backups_dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory and std.mem.startsWith(u8, entry.name, "Persistent-")) try names.append(allocator, try allocator.dupe(u8, entry.name));
    }
    if (names.items.len <= keep) return 0;
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    const old = names.items[0 .. names.items.len - keep];
    for (old) |name| try backups_dir.deleteTree(io, name);
    return old.len;
}

/// `2026-10-06_14-03-22` (UTC) for `seconds` since 1970, for backup names.
pub fn stamp(buffer: *[19]u8, seconds: i64) []const u8 {
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(seconds, 0)) };
    const day = epoch.getEpochDay().calculateYearDay();
    const month_day = day.calculateMonthDay();
    const time = epoch.getDaySeconds();
    return std.fmt.bufPrint(buffer, "{d:0>4}-{d:0>2}-{d:0>2}_{d:0>2}-{d:0>2}-{d:0>2}", .{
        day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        time.getHoursIntoDay(),
        time.getMinutesIntoHour(),
        time.getSecondsIntoMinute(),
    }) catch unreachable;
}

/// Writes made-up `Persistent/` files: account IDs, and `passwd` with these usernames.
pub fn writeSample(io: std.Io, dir: std.Io.Dir, account_ids: []const u64, usernames: []const []const u8) !void {
    try dir.createDirPath(io, "Persistent/LocalStorage");
    try dir.createDirPath(io, "Persistent/SDK");
    var ids: [64]u8 = undefined;
    for (account_ids, 0..) |id, index| std.mem.writeInt(u64, ids[index * 8 ..][0..8], id, .little);
    try dir.writeFile(io, .{ .sub_path = account_ids_path, .data = ids[0 .. account_ids.len * 8] });
    var passwd: [8 + 4 * (32 + 64 + 257)]u8 = @splat(0);
    std.mem.writeInt(u64, passwd[0..8], usernames.len, .little);
    for (usernames, 0..) |name, index| @memcpy(passwd[8 + index * name_bytes ..][0..name.len], name);
    try dir.writeFile(io, .{ .sub_path = passwd_path, .data = passwd[0 .. 8 + usernames.len * (32 + 64 + 257)] });
}

test "players are listed with their UID, username and save" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Three accounts have logged in, but `passwd` only names the first: the same shape
    // as a real server whose `passwd` was reset.
    try writeSample(io, tmp.dir, &.{ 1, 2, 3 }, &.{"tester"});
    try tmp.dir.writeFile(io, .{ .sub_path = "Persistent/LocalStorage/USD_666.bin", .data = "save data" });

    const players = try list(allocator, io, tmp.dir, 666);
    try std.testing.expectEqual(@as(usize, 3), players.len);
    try std.testing.expectEqual(@as(u32, 666), players[0].uid);
    try std.testing.expectEqualStrings("tester", players[0].username.?);
    try std.testing.expectEqual(@as(u64, 9), players[0].save.?.bytes);
    try std.testing.expectEqual(@as(u32, 668), players[2].uid);
    try std.testing.expect(players[1].username == null and players[1].save == null);
}

test "a player is described in one line" {
    const allocator = std.testing.allocator;
    const saved = try describe(allocator, .{ .uid = 666, .username = "tester", .save = .{ .bytes = 9, .modified = 1790622917 } });
    defer allocator.free(saved);
    try std.testing.expectEqualStrings("UID 666  tester  save 9 bytes, 2026-09-28", saved);
    const new = try describe(allocator, .{ .uid = 667, .username = null, .save = null });
    defer allocator.free(new);
    try std.testing.expectEqualStrings("UID 667  (name unknown)  no save yet", new);
}

test "only the newest save backups are kept" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for (1..13) |day| {
        const name = try std.fmt.allocPrint(allocator, "Persistent-2026-10-{d:0>2}_12-00-00/SDK", .{day});
        try tmp.dir.createDirPath(io, name);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "USD_666-2026-10-01_12-00-00.bin", .data = "save" });
    try std.testing.expectEqual(@as(usize, 2), try pruneBackups(allocator, io, tmp.dir, 10));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "Persistent-2026-10-01_12-00-00", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "Persistent-2026-10-02_12-00-00", .{}));
    _ = try tmp.dir.statFile(io, "Persistent-2026-10-03_12-00-00/SDK", .{});
    _ = try tmp.dir.statFile(io, "Persistent-2026-10-12_12-00-00", .{});
    // Saves backed up by import-save aren't counted or removed.
    _ = try tmp.dir.statFile(io, "USD_666-2026-10-01_12-00-00.bin", .{});
    try std.testing.expectEqual(@as(usize, 0), try pruneBackups(allocator, io, tmp.dir, 10));
}

test "no Persistent folder means no players, and a damaged account list is reported" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectEqual(@as(usize, 0), (try list(allocator, io, tmp.dir, 666)).len);
    try tmp.dir.createDirPath(io, "Persistent/LocalStorage");
    try tmp.dir.writeFile(io, .{ .sub_path = account_ids_path, .data = "12345" });
    try std.testing.expectError(error.SaveDataDamaged, list(allocator, io, tmp.dir, 666));
}

test "the base UID comes from gamesv/config.zon" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(u32, 666), baseUid(allocator, ".{ .ctl_bind_address = \"127.0.0.1:15810\", .base_player_uid = 666, // the number of the beast\n}"));
    try std.testing.expectEqual(@as(u32, 1000), baseUid(allocator, ".{ .base_player_uid = 1000 }"));
    try std.testing.expectEqual(@as(u32, 666), baseUid(allocator, ".{ .other = 1 }"));
    try std.testing.expectEqual(@as(u32, 666), baseUid(allocator, "not zon"));
}

test "Persistent is copied into a dated backup folder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "data");
    try tmp.dir.createDirPath(io, "backups");
    var data = try tmp.dir.openDir(io, "data", .{});
    defer data.close(io);
    var backups = try tmp.dir.openDir(io, "backups", .{});
    defer backups.close(io);
    try std.testing.expect((try backupPersistent(allocator, io, data, backups, "x")) == null);

    try writeSample(io, data, &.{1}, &.{"tester"});
    var buffer: [19]u8 = undefined;
    const name = (try backupPersistent(allocator, io, data, backups, stamp(&buffer, 1790622917))).?;
    try std.testing.expectEqualStrings("Persistent-2026-09-28_19-15-17", name);
    _ = try backups.statFile(io, "Persistent-2026-09-28_19-15-17/SDK/passwd", .{});
    _ = try backups.statFile(io, "Persistent-2026-09-28_19-15-17/LocalStorage/GENERAL_DATA.bin", .{});
}

// Review Focus 1.
test "a save's backup never replaces one from the same second" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "data/Persistent/LocalStorage");
    try tmp.dir.createDirPath(io, "backups");
    var data = try tmp.dir.openDir(io, "data", .{});
    defer data.close(io);
    var backups = try tmp.dir.openDir(io, "backups", .{});
    defer backups.close(io);
    try data.writeFile(io, .{ .sub_path = "Persistent/LocalStorage/USD_666.bin", .data = "first" });
    try std.testing.expectEqualStrings("USD_666-2026-09-28_19-15-17.bin", try backupSave(allocator, io, data, backups, 666, 1790622917));
    try data.writeFile(io, .{ .sub_path = "Persistent/LocalStorage/USD_666.bin", .data = "second" });
    try std.testing.expectEqualStrings("USD_666-2026-09-28_19-15-17-2.bin", try backupSave(allocator, io, data, backups, 666, 1790622917));
    try std.testing.expectEqualStrings("USD_666-2026-09-28_19-15-17-3.bin", try backupSave(allocator, io, data, backups, 666, 1790622917));
    try std.testing.expectEqualStrings("first", try backups.readFileAlloc(io, "USD_666-2026-09-28_19-15-17.bin", allocator, .limited(64)));
    try std.testing.expectEqualStrings("second", try backups.readFileAlloc(io, "USD_666-2026-09-28_19-15-17-2.bin", allocator, .limited(64)));
}
