//! Live audio (live-audio spec): the beta played with the live game's voices and sound
//! effects, as the community LiveAudio script does. This is the engine: where everything
//! lives in `<game>\live-audio\`, the beta's own audio kept aside, the swap and the put-back.
//! It asks nothing; `livesetup` and `run` do.

const std = @import("std");
const testing = @import("testing.zig");
const win = @import("win.zig");
const swap_mod = @import("swap.zig");

/// Where everything is, for the beta in `game`. The folder names inside `live-audio` are the
/// LiveAudio script's, so either can undo what the other left.
pub const Paths = struct {
    game: []const u8,
    /// `<game>\<exe name>_Data`.
    data: []const u8,
    /// The beta's `StreamingAssets\Audio` and `Persistent\Audio`.
    streaming: []const u8,
    persistent: []const u8,
    /// `<game>\live-audio`.
    store: []const u8,
    /// The beta's own `StreamingAssets\Audio` files, kept aside (hard links; `Min\` copies).
    beta: []const u8,
    /// The copy of the live game's `StreamingAssets\Audio` and `Persistent\Audio`.
    live_sa: []const u8,
    live_pers: []const u8,
    /// The beta's `Persistent` files moved aside while live audio is in.
    parked: []const u8,
    /// The `Persistent` files a swap replaces, written before it.
    session: []const u8,
    /// A copy being made, until it's whole and moved to where it belongs.
    part: []const u8,
};

pub fn paths(allocator: std.mem.Allocator, game_folder: []const u8, exe_name: []const u8) !Paths {
    const stem = if (std.ascii.endsWithIgnoreCase(exe_name, ".exe")) exe_name[0 .. exe_name.len - 4] else exe_name;
    const data = try std.fmt.allocPrint(allocator, "{s}\\{s}_Data", .{ game_folder, stem });
    const store = try std.fs.path.join(allocator, &.{ game_folder, "live-audio" });
    return .{
        .game = game_folder,
        .data = data,
        .streaming = try std.fs.path.join(allocator, &.{ data, "StreamingAssets", "Audio" }),
        .persistent = try std.fs.path.join(allocator, &.{ data, "Persistent", "Audio" }),
        .store = store,
        .beta = try std.fs.path.join(allocator, &.{ store, "beta" }),
        .live_sa = try std.fs.path.join(allocator, &.{ store, "live", "StreamingAssets" }),
        .live_pers = try std.fs.path.join(allocator, &.{ store, "live", "Persistent" }),
        .parked = try std.fs.path.join(allocator, &.{ store, "parked" }),
        .session = try std.fs.path.join(allocator, &.{ store, "session-persistent.txt" }),
        .part = try std.fs.path.join(allocator, &.{ store, "copy.zzzps-part" }),
    };
}

/// One of the beta's audio files, as its lists name it: the path under `Audio\`, with `\`.
pub const BetaFile = struct { rel: []const u8, size: u64 };

const audio_marker = "StreamingAssets/Audio/";

/// An audio line of the beta's file lists.
const Listed = struct { remote: []const u8, md5: []const u8, size: u64 };

/// Every audio line in the beta's lists: `pkg_version` and each `Audio_*_pkg_version`.
fn listedAudio(allocator: std.mem.Allocator, io: std.Io, game: []const u8) ![]Listed {
    var dir = try std.Io.Dir.cwd().openDir(io, game, .{ .iterate = true });
    defer dir.close(io);
    var found: std.ArrayList(Listed) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const list = std.mem.eql(u8, entry.name, "pkg_version") or
            (std.mem.startsWith(u8, entry.name, "Audio_") and std.mem.endsWith(u8, entry.name, "_pkg_version"));
        if (!list) continue;
        const text = try dir.readFileAlloc(io, entry.name, allocator, .limited(64 * 1024 * 1024));
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |line| {
            if (std.mem.indexOf(u8, line, audio_marker) == null) continue;
            const row = std.json.parseFromSliceLeaky(struct { remoteName: []const u8, md5: []const u8 = "", fileSize: u64 }, allocator, line, .{ .ignore_unknown_fields = true }) catch continue;
            if (std.mem.indexOf(u8, row.remoteName, audio_marker) == null) continue;
            try found.append(allocator, .{ .remote = row.remoteName, .md5 = row.md5, .size = row.fileSize });
        }
    }
    return found.items;
}

/// The beta's audio files, from its lists, each once.
pub fn betaAudio(allocator: std.mem.Allocator, io: std.Io, p: Paths) ![]BetaFile {
    var files: std.ArrayList(BetaFile) = .empty;
    for (try listedAudio(allocator, io, p.game)) |row| {
        const after = row.remote[std.mem.indexOf(u8, row.remote, audio_marker).? + audio_marker.len ..];
        const rel = try std.mem.replaceOwned(u8, allocator, after, "/", "\\");
        const seen = for (files.items) |file| {
            if (std.ascii.eqlIgnoreCase(file.rel, rel)) break true;
        } else false;
        if (!seen) try files.append(allocator, .{ .rel = rel, .size = row.size });
    }
    return files.items;
}

/// A fingerprint of the beta's audio lists (lowercase hex SHA-256 of the sorted
/// `remoteName|md5|fileSize` lines), to notice that the beta changed.
pub fn betaPrint(allocator: std.mem.Allocator, io: std.Io, p: Paths) ![]const u8 {
    const rows = try listedAudio(allocator, io, p.game);
    const lines = try allocator.alloc([]const u8, rows.len);
    for (rows, lines) |row, *line| line.* = try std.fmt.allocPrint(allocator, "{s}|{s}|{d}", .{ row.remote, row.md5, row.size });
    std.mem.sort([]const u8, lines, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(try std.mem.join(allocator, "\n", lines), &digest, .{});
    return allocator.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

/// The rels of `files` missing from the beta's `StreamingAssets\Audio` or of another size. A
/// file the beta keeps a copy of in `Persistent\Audio` is skipped: the game reads that one.
pub fn mismatched(allocator: std.mem.Allocator, io: std.Io, p: Paths, files: []const BetaFile) ![]const []const u8 {
    const cwd = std.Io.Dir.cwd();
    var bad: std.ArrayList([]const u8) = .empty;
    for (files) |file| {
        if (cwd.statFile(io, try std.fs.path.join(allocator, &.{ p.persistent, file.rel }), .{})) |_| continue else |_| {}
        const stat = cwd.statFile(io, try std.fs.path.join(allocator, &.{ p.streaming, file.rel }), .{}) catch {
            try bad.append(allocator, file.rel);
            continue;
        };
        if (stat.size != file.size) try bad.append(allocator, file.rel);
    }
    return bad.items;
}

/// `Windows\Min\` files: the game holds `Minimum.pck` open from the login screen on, so these
/// are copied over in place, never linked.
pub fn inPlace(rel: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(rel, "Windows\\Min\\");
}

/// Every file under `folder`, as paths relative to it.
pub fn filesUnder(allocator: std.mem.Allocator, io: std.Io, folder: []const u8) ![]const []const u8 {
    var dir = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => |e| return e,
    };
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    var found: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |entry| {
        if (entry.kind == .file) try found.append(allocator, try allocator.dupe(u8, entry.path));
    }
    return found.items;
}

/// Keeps the beta's own `StreamingAssets\Audio` files aside in `beta\`: hard links (no extra
/// space), `Min\` files as their own copies. A store from before is removed first.
pub fn makeStore(allocator: std.mem.Allocator, io: std.Io, p: Paths) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.deleteTree(io, p.beta);
    for (try filesUnder(allocator, io, p.streaming)) |rel| {
        const from = try std.fs.path.join(allocator, &.{ p.streaming, rel });
        const to = try std.fs.path.join(allocator, &.{ p.beta, rel });
        try cwd.createDirPath(io, std.fs.path.dirname(to).?);
        if (inPlace(rel)) {
            try std.Io.Dir.copyFile(cwd, from, cwd, to, io, .{});
        } else try win.hardLink(allocator, from, to);
    }
}

/// Removes `beta\`. It only holds links to files the game also has (and `Min\` copies the
/// game has its own of), so nothing is lost.
pub fn dropStore(io: std.Io, p: Paths) !void {
    try std.Io.Dir.cwd().deleteTree(io, p.beta);
}

fn exists(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

/// Whether `a` and `b` are names of the same file.
pub fn sameFile(io: std.Io, a: []const u8, b: []const u8) bool {
    const cwd = std.Io.Dir.cwd();
    const first = cwd.statFile(io, a, .{}) catch return false;
    const second = cwd.statFile(io, b, .{}) catch return false;
    return first.inode == second.inode;
}

/// Writes `from`'s content into the file at `to` itself (truncated, the same file), or makes
/// it: what a `Min\` file needs while the game holds it open. Two names of one file are left
/// alone (truncating one would empty both).
pub fn copyInPlace(io: std.Io, from: []const u8, to: []const u8) !void {
    if (sameFile(io, from, to)) return;
    const cwd = std.Io.Dir.cwd();
    var source = try cwd.openFile(io, from, .{});
    defer source.close(io);
    var target = try cwd.createFile(io, to, .{});
    defer target.close(io);
    var in_buffer: [64 * 1024]u8 = undefined;
    var out_buffer: [64 * 1024]u8 = undefined;
    var reader = source.reader(io, &in_buffer);
    var writer = target.writer(io, &out_buffer);
    _ = try reader.interface.streamRemaining(&writer.interface);
    try writer.interface.flush();
}

/// Copies `from` to `to`, where there's no file yet, read-only or not. It's made at `p.part`
/// and then moved, so a crash never leaves part of it at `to`. `error.PathAlreadyExists` when
/// there is a file.
fn copyWhole(allocator: std.mem.Allocator, io: std.Io, p: Paths, from: []const u8, to: []const u8, read_only: bool) !void {
    const cwd = std.Io.Dir.cwd();
    // What a crash left.
    cwd.deleteFile(io, p.part) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
    try cwd.createDirPath(io, p.store);
    errdefer cwd.deleteFile(io, p.part) catch {};
    try copyInPlace(io, from, p.part);
    if (read_only) try win.setReadOnly(allocator, p.part, true);
    try cwd.createDirPath(io, std.fs.path.dirname(to).?);
    try win.moveFile(allocator, p.part, to);
}

/// Whether the files at `a` and `b` have the same bytes. An error when one can't be read.
fn sameContent(io: std.Io, a: []const u8, b: []const u8) !bool {
    const cwd = std.Io.Dir.cwd();
    if ((try cwd.statFile(io, a, .{})).size != (try cwd.statFile(io, b, .{})).size) return false;
    return startOf(io, a, b);
}

/// Whether the file at `at` has the bytes of the one at `whole`, or only the first of them, as
/// a copy that was cut short leaves it. An error when one can't be read.
fn startOf(io: std.Io, at: []const u8, whole: []const u8) !bool {
    const cwd = std.Io.Dir.cwd();
    var first = try cwd.openFile(io, at, .{});
    defer first.close(io);
    var second = try cwd.openFile(io, whole, .{});
    defer second.close(io);
    const size = (try first.stat(io)).size;
    if (size > (try second.stat(io)).size) return false;
    var first_buffer: [64 * 1024]u8 = undefined;
    var second_buffer: [64 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (offset < size) {
        const n: usize = @intCast(@min(@as(u64, first_buffer.len), size - offset));
        const got = try first.readPositionalAll(io, first_buffer[0..n], offset);
        const other = try second.readPositionalAll(io, second_buffer[0..n], offset);
        if (got != n or other != n or !std.mem.eql(u8, first_buffer[0..n], second_buffer[0..n])) return false;
        offset += n;
    }
    return true;
}

/// Whether the beta's file at `at` is the live copy's file `live` (`Min\` files are copies,
/// so for them the same bytes).
fn isLive(io: std.Io, at: []const u8, live: []const u8, rel: []const u8) bool {
    return sameFile(io, at, live) or (inPlace(rel) and sameContent(io, at, live) catch false);
}

/// Whether `beta\` holds the beta's file at `rel` as the game has it now: the same file, or for
/// `Min\` its own copy with the same bytes.
fn stores(io: std.Io, stored: []const u8, at: []const u8, rel: []const u8) bool {
    if (inPlace(rel)) return exists(io, stored) and !sameFile(io, stored, at) and sameContent(io, stored, at) catch false;
    return sameFile(io, stored, at);
}

/// Whether `beta\` holds exactly the beta's `StreamingAssets\Audio` as it is now. When the game
/// replaced a file since (its login check downloads what doesn't match), it doesn't.
pub fn storeCurrent(allocator: std.mem.Allocator, io: std.Io, p: Paths) !bool {
    const game = try filesUnder(allocator, io, p.streaming);
    const stored = try filesUnder(allocator, io, p.beta);
    if (game.len != stored.len) return false;
    for (game) |rel| {
        if (!stores(io, try std.fs.path.join(allocator, &.{ p.beta, rel }), try std.fs.path.join(allocator, &.{ p.streaming, rel }), rel)) return false;
    }
    return true;
}

/// A `Persistent` file the swap replaces, and the live file that goes in its place.
const Swapped = struct { rel: []const u8, source: []const u8 };

/// The beta's `Persistent\Audio` wins over `StreamingAssets`, so a live `StreamingAssets` file
/// the beta also keeps in `Persistent` goes there too, and every live `Persistent` file goes
/// on top. A `Min\` file that already has the live one's bytes is left out: putting it back
/// couldn't tell the beta's own from a copy of live's.
fn persistentSwap(allocator: std.mem.Allocator, io: std.Io, p: Paths) ![]Swapped {
    var list: std.ArrayList(Swapped) = .empty;
    for (try filesUnder(allocator, io, p.live_sa)) |rel| {
        if (exists(io, try std.fs.path.join(allocator, &.{ p.persistent, rel })))
            try list.append(allocator, .{ .rel = rel, .source = try std.fs.path.join(allocator, &.{ p.live_sa, rel }) });
    }
    outer: for (try filesUnder(allocator, io, p.live_pers)) |rel| {
        const source = try std.fs.path.join(allocator, &.{ p.live_pers, rel });
        for (list.items) |*item| if (std.ascii.eqlIgnoreCase(item.rel, rel)) {
            item.source = source;
            continue :outer;
        };
        try list.append(allocator, .{ .rel = rel, .source = source });
    }
    var swap: std.ArrayList(Swapped) = .empty;
    for (list.items) |item| {
        const same = inPlace(item.rel) and sameContent(io, try std.fs.path.join(allocator, &.{ p.persistent, item.rel }), item.source) catch false;
        if (!same) try swap.append(allocator, item);
    }
    return swap.items;
}

/// The live file that a swap put at `Persistent\<rel>`.
fn persistentSource(allocator: std.mem.Allocator, io: std.Io, p: Paths, rel: []const u8) ![]const u8 {
    const live = try std.fs.path.join(allocator, &.{ p.live_pers, rel });
    return if (exists(io, live)) live else std.fs.path.join(allocator, &.{ p.live_sa, rel });
}

/// The `Persistent` files `session` names. None when it isn't there.
fn sessionNames(allocator: std.mem.Allocator, io: std.Io, p: Paths) !std.ArrayList([]const u8) {
    var names: std.ArrayList([]const u8) = .empty;
    const text = std.Io.Dir.cwd().readFileAlloc(io, p.session, allocator, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return names,
        else => |e| return e,
    };
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        const rel = std.mem.trim(u8, line, " \t");
        if (rel.len != 0) try addName(allocator, &names, rel);
    }
    return names;
}

/// Adds `rel` to `names`, unless it's there.
fn addName(allocator: std.mem.Allocator, names: *std.ArrayList([]const u8), rel: []const u8) !void {
    for (names.items) |known| if (std.ascii.eqlIgnoreCase(known, rel)) return;
    try names.append(allocator, rel);
}

/// Writes `names` to `session`, beside it first: the one there may be the only record of what
/// an earlier swap placed.
fn writeSession(io: std.Io, p: Paths, names: []const []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, p.store);
    var atomic = try cwd.createFileAtomic(io, p.session, .{ .replace = true });
    defer atomic.deinit(io);
    var buffer: [4096]u8 = undefined;
    var writer = atomic.file.writer(io, &buffer);
    for (names) |rel| try writer.interface.print("{s}\r\n", .{rel});
    try writer.interface.flush();
    try swap_mod.replace(io, &atomic);
}

/// Swaps the live audio in (live-audio spec 3.4): `session` first, then each live
/// `StreamingAssets` file in place of the beta's (a hard link; `Min\` copied in place), then
/// each `Persistent` file, the beta's moved to `parked\` first (`Min\` copied there, and live's
/// copied in place). A file that can't be swapped (the game holds it) stays the beta's; returns
/// those, with why, as `StreamingAssets\…: <reason>` or `Persistent\…: <reason>`. A beta file
/// is only replaced while `beta\` holds it as it is now (or it's in `parked\`). A file that is
/// live's already (a put-back left it) is passed over, and the names an earlier swap wrote in
/// `session` are kept, whenever this is stopped.
pub fn swapIn(allocator: std.mem.Allocator, io: std.Io, p: Paths) ![]const []const u8 {
    const swap = try persistentSwap(allocator, io, p);
    var names = try sessionNames(allocator, io, p);
    const known = names.items.len;
    for (swap) |item| try addName(allocator, &names, item.rel);
    if (names.items.len != known or !exists(io, p.session)) try writeSession(io, p, names.items);

    var stayed: std.ArrayList([]const u8) = .empty;
    for (try filesUnder(allocator, io, p.live_sa)) |rel| {
        const from = try std.fs.path.join(allocator, &.{ p.live_sa, rel });
        const to = try std.fs.path.join(allocator, &.{ p.streaming, rel });
        if (exists(io, to)) {
            if (isLive(io, to, from, rel)) continue;
            if (!stores(io, try std.fs.path.join(allocator, &.{ p.beta, rel }), to, rel)) {
                try stayed.append(allocator, try std.fmt.allocPrint(allocator, "StreamingAssets\\{s}: not kept aside as it is now", .{rel}));
                continue;
            }
        }
        swapFile(allocator, io, from, to, inPlace(rel)) catch |err| {
            try stayed.append(allocator, try std.fmt.allocPrint(allocator, "StreamingAssets\\{s}: {s}", .{ rel, @errorName(err) }));
            continue;
        };
    }
    for (swap) |item| {
        const at = try std.fs.path.join(allocator, &.{ p.persistent, item.rel });
        const park = try std.fs.path.join(allocator, &.{ p.parked, item.rel });
        // Live's already (`persistentSwap` leaves out such `Min\` files).
        if (sameFile(io, at, item.source)) continue;
        const swapped = if (inPlace(item.rel)) parkAndCopy(allocator, io, p, item.source, at, park) else parkAndLink(allocator, io, item.source, at, park);
        swapped catch |err| {
            try stayed.append(allocator, try std.fmt.allocPrint(allocator, "Persistent\\{s}: {s}", .{ item.rel, @errorName(err) }));
            continue;
        };
    }
    return stayed.items;
}

fn swapFile(allocator: std.mem.Allocator, io: std.Io, from: []const u8, to: []const u8, in_place: bool) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, std.fs.path.dirname(to).?);
    if (in_place) return copyInPlace(io, from, to);
    cwd.deleteFile(io, to) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
    try win.hardLink(allocator, from, to);
}

fn parkAndLink(allocator: std.mem.Allocator, io: std.Io, source: []const u8, at: []const u8, park: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    if (exists(io, at)) {
        // A parked file from before is never overwritten.
        if (exists(io, park)) return error.PathAlreadyExists;
        try cwd.createDirPath(io, std.fs.path.dirname(park).?);
        try win.moveFile(allocator, at, park);
    }
    try cwd.createDirPath(io, std.fs.path.dirname(at).?);
    try win.hardLink(allocator, source, at);
}

/// `parkAndLink` for a `Min\` file, which the game may have open and which is read-only when
/// the game downloaded it: the beta's is copied to `park`, then live's written into it. Live's
/// is never linked, because a later write in place would change the live copy.
fn parkAndCopy(allocator: std.mem.Allocator, io: std.Io, p: Paths, source: []const u8, at: []const u8, park: []const u8) !void {
    if (!exists(io, at)) return copyWhole(allocator, io, p, source, at, false);
    // A parked file from before is never overwritten.
    if (exists(io, park)) return error.PathAlreadyExists;
    const read_only = try win.isReadOnly(allocator, at);
    try copyWhole(allocator, io, p, at, park, read_only);
    errdefer unpark(allocator, io, at, park, read_only) catch {};
    try win.setReadOnly(allocator, at, false);
    try copyInPlace(io, source, at);
}

/// Puts the parked `Min\` file at `park` back into the file at `at`, read-only or not, and
/// removes it once that's done.
fn unpark(allocator: std.mem.Allocator, io: std.Io, at: []const u8, park: []const u8, read_only: bool) !void {
    if (!try sameContent(io, at, park)) {
        try win.setReadOnly(allocator, at, false);
        try copyInPlace(io, park, at);
    }
    try win.setReadOnly(allocator, at, read_only);
    try std.Io.Dir.cwd().deleteFile(io, park);
}

pub const PutBack = struct {
    /// Files that couldn't be put back, as `StreamingAssets\…` or `Persistent\…` paths.
    failed: []const []const u8,
    /// The beta's files that don't match its lists afterwards (the game downloads those).
    mismatched: []const []const u8,
};

/// Puts the beta's own audio back (live-audio spec 3.4). Only a file that is the live copy's
/// (or missing) is replaced; a file that is the beta's own stays as it is, whatever was kept
/// aside for it. `Persistent`: the files `session` names and any left in `parked\` (a parked
/// file moved back, `Min\` copied back in place; without one the live file is removed, so
/// nothing is there that wasn't before). `StreamingAssets`: live files the beta doesn't have
/// removed, the beta's own put back from `beta\`. `session` is removed last, once everything
/// is back; until then this can be called again for the rest.
pub fn putBack(allocator: std.mem.Allocator, io: std.Io, p: Paths) !PutBack {
    const cwd = std.Io.Dir.cwd();
    var failed: std.ArrayList([]const u8) = .empty;

    var rels = try sessionNames(allocator, io, p);
    for (try filesUnder(allocator, io, p.parked)) |rel| try addName(allocator, &rels, rel);
    for (rels.items) |rel| restorePersistent(allocator, io, p, rel) catch {
        try failed.append(allocator, try std.fmt.allocPrint(allocator, "Persistent\\{s}", .{rel}));
    };

    const stored = try filesUnder(allocator, io, p.beta);
    for (try filesUnder(allocator, io, p.streaming)) |rel| {
        const kept = for (stored) |name| {
            if (std.ascii.eqlIgnoreCase(name, rel)) break true;
        } else false;
        if (kept) continue;
        const at = try std.fs.path.join(allocator, &.{ p.streaming, rel });
        // Only what came from the live copy goes; anything else is the beta's.
        if (!isLive(io, at, try std.fs.path.join(allocator, &.{ p.live_sa, rel }), rel)) continue;
        if (stored.len == 0) {
            // No beta copy to put back: this file stays the live one.
            try failed.append(allocator, try std.fmt.allocPrint(allocator, "StreamingAssets\\{s}", .{rel}));
            continue;
        }
        cwd.deleteFile(io, at) catch {
            try failed.append(allocator, try std.fmt.allocPrint(allocator, "StreamingAssets\\{s}", .{rel}));
        };
    }
    for (stored) |rel| {
        const from = try std.fs.path.join(allocator, &.{ p.beta, rel });
        const to = try std.fs.path.join(allocator, &.{ p.streaming, rel });
        // The beta's own file (as kept aside, or newer) stays; only the live one goes.
        if (exists(io, to) and !isLive(io, to, try std.fs.path.join(allocator, &.{ p.live_sa, rel }), rel)) continue;
        swapFile(allocator, io, from, to, inPlace(rel)) catch {
            try failed.append(allocator, try std.fmt.allocPrint(allocator, "StreamingAssets\\{s}", .{rel}));
        };
    }
    if (failed.items.len == 0) cwd.deleteFile(io, p.session) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
    return .{ .failed = failed.items, .mismatched = try mismatched(allocator, io, p, try betaAudio(allocator, io, p)) };
}

/// Puts `Persistent\<rel>` back. The game's file is only replaced when it's the live one (or
/// missing): then the parked file goes back, or else the live one is just removed. A file that
/// is the beta's own stays, and a parked copy that it has replaced since goes.
fn restorePersistent(allocator: std.mem.Allocator, io: std.Io, p: Paths, rel: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const at = try std.fs.path.join(allocator, &.{ p.persistent, rel });
    const park = try std.fs.path.join(allocator, &.{ p.parked, rel });
    const source = try persistentSource(allocator, io, p, rel);
    // A file that can't be looked at (someone holds it) is there, and may be live's.
    const there = if (cwd.statFile(io, at, .{})) |_| true else |err| switch (err) {
        error.FileNotFound => false,
        else => |e| return e,
    };
    const linked = there and sameFile(io, at, source);
    // A `Min\` file the script or an older version linked goes back as the others do: writing
    // in it would change the live copy.
    if (inPlace(rel) and there and !linked) return restoreCopied(allocator, io, at, park, source);
    if (exists(io, park)) {
        if (there and !linked) return cwd.deleteFile(io, park);
        if (there) try cwd.deleteFile(io, at);
        try cwd.createDirPath(io, std.fs.path.dirname(at).?);
        return win.moveFile(allocator, park, at);
    }
    if (linked) try cwd.deleteFile(io, at);
}

/// `restorePersistent` for a `Min\` file that isn't a link. With one in `park`, only the
/// beginning of live's, or of the parked one, counts as well: a write in place that a crash cut
/// short. With none, no such write was under way, so the file is live's only when all of it is,
/// and otherwise the beta's own.
fn restoreCopied(allocator: std.mem.Allocator, io: std.Io, at: []const u8, park: []const u8, source: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const has_live = exists(io, source);
    if (exists(io, park)) {
        if ((has_live and try startOf(io, at, source)) or try startOf(io, at, park))
            return unpark(allocator, io, at, park, try win.isReadOnly(allocator, park));
        return cwd.deleteFile(io, park);
    }
    if (has_live and try sameContent(io, at, source)) try cwd.deleteFile(io, at);
}

/// After the voice language was switched in the game with live audio in, the game puts its own
/// voices of it over live's (live-audio-kick spec): the folder name (`Cn`, `En`, `Jp`, `Kr` or
/// another) of the first `Windows\Full\<name>\` file the swap put into the game's
/// `Persistent\Audio` that isn't the live copy's any more, gone or another file. Null when they're
/// all still live's. The swap puts the live copy's `Persistent` files there. One that can't be
/// looked at (held as nobody else may) may well be live's, so it doesn't count.
pub fn replacedLanguage(allocator: std.mem.Allocator, io: std.Io, p: Paths) !?[]const u8 {
    for (try filesUnder(allocator, io, p.live_pers)) |rel| {
        const name = voiceLanguage(rel) orelse continue;
        const at = try std.fs.path.join(allocator, &.{ p.persistent, rel });
        _ = std.Io.Dir.cwd().statFile(io, at, .{}) catch |err| switch (err) {
            error.FileNotFound => return name,
            else => continue,
        };
        if (!isLive(io, at, try std.fs.path.join(allocator, &.{ p.live_pers, rel }), rel)) return name;
    }
    return null;
}

/// The language folder of a `Windows\Full\<name>\…` path, or null for any other.
fn voiceLanguage(rel: []const u8) ?[]const u8 {
    const full = "Windows\\Full\\";
    if (!std.ascii.startsWithIgnoreCase(rel, full)) return null;
    const end = std.mem.indexOfScalar(u8, rel[full.len..], '\\') orelse return null;
    return if (end == 0) null else rel[full.len..][0..end];
}

/// Whether a file under `streaming` is the same file as the one at its path under `live`.
fn linkedInto(allocator: std.mem.Allocator, io: std.Io, streaming: []const u8, live: []const u8) !bool {
    for (try filesUnder(allocator, io, live)) |rel| {
        if (sameFile(io, try std.fs.path.join(allocator, &.{ streaming, rel }), try std.fs.path.join(allocator, &.{ live, rel }))) return true;
    }
    return false;
}

/// Whether live audio was left in the game: `session` there, a parked file, or a beta
/// `StreamingAssets` file that is the live copy's.
pub fn sessionOpen(allocator: std.mem.Allocator, io: std.Io, p: Paths) !bool {
    if (exists(io, p.session)) return true;
    if ((try filesUnder(allocator, io, p.parked)).len != 0) return true;
    return linkedInto(allocator, io, p.streaming, p.live_sa);
}

/// The same, for a LiveAudio script kept in the folder above the beta (`<game>\..\live-audio`).
pub fn scriptSessionAbove(allocator: std.mem.Allocator, io: std.Io, p: Paths) !bool {
    const parent = std.fs.path.dirname(p.game) orelse return false;
    const store = try std.fs.path.join(allocator, &.{ parent, "live-audio" });
    if (exists(io, try std.fs.path.join(allocator, &.{ store, "session-persistent.txt" }))) return true;
    if ((try filesUnder(allocator, io, try std.fs.path.join(allocator, &.{ store, "parked" }))).len != 0) return true;
    return linkedInto(allocator, io, p.streaming, try std.fs.path.join(allocator, &.{ store, "live", "StreamingAssets" }));
}

/// The two files the beta's login check rewrites last (live-audio spec section 2). The second is
/// the game's list of voice languages to delete, which isn't written when every voice language is
/// installed, so it may be missing.
const check_files = [_][]const u8{ "KDelResource", "res_category_launcher" };

/// The file the game writes first in a check, and the one it deletes next, before it compares its
/// files. It writes that one again at the end, after any download (live-audio-kick spec).
pub const check_first_file = "base_version_hash";
pub const check_deleted_file = check_files[0];

/// How a file in `Persistent` is: when it was written (seconds since 1970), or that it's missing.
pub const CheckFile = union(enum) {
    written: i64,
    missing,

    pub fn writtenSince(self: CheckFile, since_unix: i64) bool {
        return self == .written and self.written >= since_unix;
    }
};

/// Null when Windows can't say. The file isn't opened, because this is asked again and again
/// while the game writes it.
pub fn checkFile(allocator: std.mem.Allocator, p: Paths, name: []const u8) ?CheckFile {
    const path = std.fs.path.join(allocator, &.{ p.data, "Persistent", name }) catch return null;
    defer allocator.free(path);
    return .{ .written = win.fileModified(allocator, path) catch |err| return if (err == error.FileNotFound) .missing else null };
}

/// Whether the login check is done: `KDelResource` modified at or after `since_unix`, and
/// `res_category_launcher` too, or missing. That second file is the game's list of voice languages
/// to delete (one line per language that isn't installed); once every voice language is installed
/// the list is empty and the game doesn't write the file at all.
pub fn checkDone(allocator: std.mem.Allocator, p: Paths, since_unix: i64) bool {
    for (check_files, 0..) |name, i| {
        const file = checkFile(allocator, p, name) orelse return false;
        if (file == .missing and i != 0) continue;
        if (!file.writtenSince(since_unix)) return false;
    }
    return true;
}

const pretend_audio = [_]struct { rel: []const u8, data: []const u8 }{
    .{ .rel = "Windows\\Full\\SoundBank_SFX_0.pck", .data = "beta sound effects" },
    .{ .rel = "Windows\\Full\\Cn\\SoundBank_Cn_0.pck", .data = "beta chinese voices" },
    .{ .rel = "Windows\\Min\\Minimum.pck", .data = "beta minimum bank" },
};

/// A pretend beta at `dir`: the three audio files of `pretend_audio` in StreamingAssets\Audio,
/// and a `pkg_version` naming them (plus a file that isn't audio).
pub fn pretendBeta(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) !Paths {
    const p = try paths(allocator, dir, "ZenlessZoneZeroBeta.exe");
    var list: std.Io.Writer.Allocating = .init(allocator);
    try list.writer.writeAll(try testing.manifestRow(allocator, "ZenlessZoneZeroBeta_Data/StreamingAssets/data.blk", "game data"));
    for (pretend_audio) |file| {
        try writeAt(allocator, io, p.streaming, file.rel, file.data);
        const remote = try std.mem.replaceOwned(u8, allocator, file.rel, "\\", "/");
        try list.writer.writeAll(try testing.manifestRow(allocator, try std.fmt.allocPrint(allocator, "ZenlessZoneZeroBeta_Data/StreamingAssets/Audio/{s}", .{remote}), file.data));
    }
    try writeAt(allocator, io, dir, "pkg_version", list.written());
    return p;
}

pub fn writeAt(allocator: std.mem.Allocator, io: std.Io, folder: []const u8, rel: []const u8, data: []const u8) !void {
    const full = try std.fs.path.join(allocator, &.{ folder, rel });
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(full).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = data });
}

pub fn readAt(allocator: std.mem.Allocator, io: std.Io, folder: []const u8, rel: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(allocator, &.{ folder, rel }), allocator, .unlimited);
}

fn statAt(allocator: std.mem.Allocator, io: std.Io, folder: []const u8, rel: []const u8) !std.Io.File.Stat {
    return std.Io.Dir.cwd().statFile(io, try std.fs.path.join(allocator, &.{ folder, rel }), .{});
}

/// The test's temporary folder, as a path from the working folder.
pub fn tmpPath(allocator: std.mem.Allocator, tmp: *const std.testing.TmpDir) ![]const u8 {
    return std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
}

test "the beta's audio list comes from its file lists" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
    try writeAt(a, io, p.game, "Audio_Chinese_pkg_version", try testing.manifestRow(a, "ZenlessZoneZeroBeta_Data/StreamingAssets/Audio/Windows/Full/Cn/Extra.pck", "more voices"));

    const files = try betaAudio(a, io, p);
    try std.testing.expectEqual(@as(usize, 4), files.len);
    for (pretend_audio) |expected| {
        const found = for (files) |file| {
            if (std.mem.eql(u8, file.rel, expected.rel)) break file;
        } else return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u64, expected.data.len), found.size);
    }
    const extra = for (files) |file| {
        if (std.mem.eql(u8, file.rel, "Windows\\Full\\Cn\\Extra.pck")) break file;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, "more voices".len), extra.size);
    // The same lists give the same fingerprint; a changed list another.
    const print = try betaPrint(a, io, p);
    try std.testing.expectEqual(@as(usize, 64), print.len);
    try std.testing.expectEqualStrings(print, try betaPrint(a, io, p));
    try writeAt(a, io, p.game, "Audio_Chinese_pkg_version", "");
    try std.testing.expect(!std.mem.eql(u8, print, try betaPrint(a, io, p)));
}

test "a file the game keeps in Persistent isn't counted as mismatched" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
    const files = try betaAudio(a, io, p);
    try std.testing.expectEqual(@as(usize, 0), (try mismatched(a, io, p, files)).len);

    // An older Chinese bank: the game reads its own newer copy in Persistent.
    try writeAt(a, io, p.streaming, "Windows\\Full\\Cn\\SoundBank_Cn_0.pck", "old");
    const short = try mismatched(a, io, p, files);
    try std.testing.expectEqual(@as(usize, 1), short.len);
    try std.testing.expectEqualStrings("Windows\\Full\\Cn\\SoundBank_Cn_0.pck", short[0]);
    try writeAt(a, io, p.persistent, "Windows\\Full\\Cn\\SoundBank_Cn_0.pck", "beta chinese voices, newer");
    try std.testing.expectEqual(@as(usize, 0), (try mismatched(a, io, p, files)).len);

    // A missing file counts.
    try std.Io.Dir.cwd().deleteFile(io, try std.fs.path.join(a, &.{ p.streaming, "Windows\\Min\\Minimum.pck" }));
    const missing = try mismatched(a, io, p, files);
    try std.testing.expectEqual(@as(usize, 1), missing.len);
    try std.testing.expectEqualStrings("Windows\\Min\\Minimum.pck", missing[0]);
}

test "the store links the beta's files and copies Min" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
    // A store from an older beta is never mixed in.
    try writeAt(a, io, p.beta, "Windows\\Full\\Old.pck", "older beta");

    try makeStore(a, io, p);
    const sfx = "Windows\\Full\\SoundBank_SFX_0.pck";
    const game_sfx = try statAt(a, io, p.streaming, sfx);
    const stored_sfx = try statAt(a, io, p.beta, sfx);
    try std.testing.expectEqual(game_sfx.inode, stored_sfx.inode);
    try std.testing.expectEqual(@as(std.Io.File.NLink, 2), stored_sfx.nlink);
    const min = "Windows\\Min\\Minimum.pck";
    try std.testing.expectEqual(@as(std.Io.File.NLink, 1), (try statAt(a, io, p.beta, min)).nlink);
    try std.testing.expectEqualStrings("beta minimum bank", try readAt(a, io, p.beta, min));
    try std.testing.expectError(error.FileNotFound, statAt(a, io, p.beta, "Windows\\Full\\Old.pck"));

    try dropStore(io, p);
    try std.testing.expectError(error.FileNotFound, statAt(a, io, p.beta, sfx));
    for (pretend_audio) |file| {
        try std.testing.expectEqual(@as(std.Io.File.NLink, 1), (try statAt(a, io, p.streaming, file.rel)).nlink);
        try std.testing.expectEqualStrings(file.data, try readAt(a, io, p.streaming, file.rel));
    }
}

pub const live_sfx = "live sound effects, longer than the beta's";
pub const live_min = "live minimum bank";
pub const live_only = "Windows\\Min\\PlaceHolderAudio_CutScene_DoNotShip.pck";
pub const en_bank = "Windows\\Full\\En\\SoundBank_En_0.pck";
pub const min_bank = "Windows\\Min\\Minimum.pck";

/// Beside `pretendBeta`: a copy of the live audio in `live-audio\live` (another SFX bank and
/// Minimum.pck, a file only live has, an English voice bank), and the beta's own English bank
/// in its Persistent\Audio.
pub fn pretendLive(allocator: std.mem.Allocator, io: std.Io, p: Paths) !void {
    try writeAt(allocator, io, p.live_sa, "Windows\\Full\\SoundBank_SFX_0.pck", live_sfx);
    try writeAt(allocator, io, p.live_sa, "Windows\\Min\\Minimum.pck", live_min);
    try writeAt(allocator, io, p.live_sa, live_only, "live placeholder");
    try writeAt(allocator, io, p.live_pers, en_bank, "live english voices");
    try writeAt(allocator, io, p.persistent, en_bank, "beta english voices");
}

/// Whether the beta's audio and the live copy are exactly as `pretendBeta` and `pretendLive`
/// made them, with no session left.
pub fn expectUntouched(allocator: std.mem.Allocator, io: std.Io, p: Paths) !void {
    for (pretend_audio) |file| try std.testing.expectEqualStrings(file.data, try readAt(allocator, io, p.streaming, file.rel));
    try std.testing.expectEqualStrings("beta english voices", try readAt(allocator, io, p.persistent, en_bank));
    try std.testing.expectError(error.FileNotFound, statAt(allocator, io, p.streaming, live_only));
    try std.testing.expectEqualStrings(live_sfx, try readAt(allocator, io, p.live_sa, "Windows\\Full\\SoundBank_SFX_0.pck"));
    try std.testing.expectEqualStrings(live_min, try readAt(allocator, io, p.live_sa, "Windows\\Min\\Minimum.pck"));
    try std.testing.expectEqualStrings("live english voices", try readAt(allocator, io, p.live_pers, en_bank));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, p.session, .{}));
    try std.testing.expect(!try sessionOpen(allocator, io, p));
}

test "a swap and a put-back leave the beta as it was" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
    try pretendLive(a, io, p);
    try makeStore(a, io, p);

    try std.testing.expectEqual(@as(usize, 0), (try swapIn(a, io, p)).len);
    try std.testing.expectEqualStrings(live_sfx, try readAt(a, io, p.streaming, "Windows\\Full\\SoundBank_SFX_0.pck"));
    try std.testing.expectEqualStrings(live_min, try readAt(a, io, p.streaming, "Windows\\Min\\Minimum.pck"));
    try std.testing.expectEqualStrings("live placeholder", try readAt(a, io, p.streaming, live_only));
    try std.testing.expectEqualStrings("live english voices", try readAt(a, io, p.persistent, en_bank));
    try std.testing.expectEqualStrings("beta english voices", try readAt(a, io, p.parked, en_bank));
    try std.testing.expect(try sessionOpen(a, io, p));

    const back = try putBack(a, io, p);
    try std.testing.expectEqual(@as(usize, 0), back.failed.len);
    try std.testing.expectEqual(@as(usize, 0), back.mismatched.len);
    try expectUntouched(a, io, p);
}

test "a file the game holds open stays the beta's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
    try pretendLive(a, io, p);
    try makeStore(a, io, p);

    const held = try testing.holdOpen(a, try std.fs.path.join(a, &.{ p.streaming, "Windows\\Full\\SoundBank_SFX_0.pck" }));
    try std.testing.expectEqual(@as(usize, 1), (try swapIn(a, io, p)).len);
    testing.release(held);
    try std.testing.expectEqualStrings("beta sound effects", try readAt(a, io, p.streaming, "Windows\\Full\\SoundBank_SFX_0.pck"));
    const back = try putBack(a, io, p);
    try std.testing.expectEqual(@as(usize, 0), back.failed.len);
    try expectUntouched(a, io, p);
}

test "read-only beta files are parked and put back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
    try pretendLive(a, io, p);
    try makeStore(a, io, p);
    // As the game leaves its own downloaded audio, and robocopy the script's copy.
    const beta_en = try std.fs.path.join(a, &.{ p.persistent, en_bank });
    const live_en = try std.fs.path.join(a, &.{ p.live_pers, en_bank });
    try win.setReadOnly(a, beta_en, true);
    try win.setReadOnly(a, live_en, true);
    defer win.setReadOnly(a, live_en, false) catch {};

    try std.testing.expectEqual(@as(usize, 0), (try swapIn(a, io, p)).len);
    try std.testing.expectEqualStrings("live english voices", try readAt(a, io, p.persistent, en_bank));
    try std.testing.expectEqualStrings("beta english voices", try readAt(a, io, p.parked, en_bank));
    const back = try putBack(a, io, p);
    try std.testing.expectEqual(@as(usize, 0), back.failed.len);
    try std.testing.expectEqualStrings("beta english voices", try readAt(a, io, p.persistent, en_bank));
    try std.testing.expect(!try sessionOpen(a, io, p));
    try win.setReadOnly(a, beta_en, false);
}

test "a Persistent file that can't be moved stays the beta's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
    try pretendLive(a, io, p);
    try makeStore(a, io, p);

    // As a file the elevated game made, which this program may read but not move.
    const held = try testing.holdUndeletable(a, try std.fs.path.join(a, &.{ p.persistent, en_bank }));
    try std.testing.expectEqual(@as(usize, 1), (try swapIn(a, io, p)).len);
    testing.release(held);
    try std.testing.expectEqualStrings("beta english voices", try readAt(a, io, p.persistent, en_bank));
    try std.testing.expectError(error.FileNotFound, statAt(a, io, p.parked, en_bank));
    const back = try putBack(a, io, p);
    try std.testing.expectEqual(@as(usize, 0), back.failed.len);
    try expectUntouched(a, io, p);
}

test "a swap stopped part-way is put back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
    try pretendLive(a, io, p);
    try makeStore(a, io, p);
    // As a crash leaves it: the session written, only the SFX bank swapped.
    try writeAt(a, io, p.store, "session-persistent.txt", en_bank ++ "\r\n");
    const sfx = try std.fs.path.join(a, &.{ p.streaming, "Windows\\Full\\SoundBank_SFX_0.pck" });
    try std.Io.Dir.cwd().deleteFile(io, sfx);
    try win.hardLink(a, try std.fs.path.join(a, &.{ p.live_sa, "Windows\\Full\\SoundBank_SFX_0.pck" }), sfx);

    try std.testing.expect(try sessionOpen(a, io, p));
    const back = try putBack(a, io, p);
    try std.testing.expectEqual(@as(usize, 0), back.failed.len);
    try std.testing.expectEqual(@as(usize, 0), back.mismatched.len);
    try expectUntouched(a, io, p);
}

test "a session is noticed by its links" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpPath(a, &tmp);
    const p = try pretendBeta(a, io, try std.fs.path.join(a, &.{ root, "game" }));
    try pretendLive(a, io, p);
    try std.testing.expect(!try sessionOpen(a, io, p));
    try std.testing.expect(!try scriptSessionAbove(a, io, p));

    // No session file, but the game's SFX bank is the live copy's file.
    const sfx = try std.fs.path.join(a, &.{ p.streaming, "Windows\\Full\\SoundBank_SFX_0.pck" });
    try std.Io.Dir.cwd().deleteFile(io, sfx);
    try win.hardLink(a, try std.fs.path.join(a, &.{ p.live_sa, "Windows\\Full\\SoundBank_SFX_0.pck" }), sfx);
    try std.testing.expect(try sessionOpen(a, io, p));
    try std.testing.expect(!try scriptSessionAbove(a, io, p));

    // The same, with the script's folder one level up.
    try writeAt(a, io, root, "live-audio\\live\\StreamingAssets\\Windows\\Full\\SoundBank_SFX_0.pck", live_sfx);
    try std.Io.Dir.cwd().deleteFile(io, sfx);
    try win.hardLink(a, try std.fs.path.join(a, &.{ root, "live-audio\\live\\StreamingAssets\\Windows\\Full\\SoundBank_SFX_0.pck" }), sfx);
    try std.Io.Dir.cwd().deleteTree(io, p.store);
    try std.testing.expect(!try sessionOpen(a, io, p));
    try std.testing.expect(try scriptSessionAbove(a, io, p));
}

test "the end of the check is two fresh files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
    const since: i64 = 1_800_000_000;
    const persistent = try std.fs.path.join(a, &.{ p.data, "Persistent" });
    try writeAt(a, io, persistent, "KDelResource", "x");
    try setModified(a, io, persistent, "KDelResource", since + 30);
    try writeAt(a, io, persistent, "res_category_launcher", "y");
    try setModified(a, io, persistent, "res_category_launcher", since - 60);
    try std.testing.expect(!checkDone(a, p, since));
    try setModified(a, io, persistent, "res_category_launcher", since + 31);
    try std.testing.expect(checkDone(a, p, since));
}

test "the check is done with res_category_launcher missing (every voice language installed)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
    const since: i64 = 1_800_000_000;
    const persistent = try std.fs.path.join(a, &.{ p.data, "Persistent" });
    try std.testing.expect(!checkDone(a, p, since));
    try writeAt(a, io, persistent, "KDelResource", "x");
    try setModified(a, io, persistent, "KDelResource", since - 60);
    try std.testing.expect(!checkDone(a, p, since));
    try setModified(a, io, persistent, "KDelResource", since + 30);
    try std.testing.expect(checkDone(a, p, since));
}

test "the end of the check is seen while the game has its files for itself" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
    const since: i64 = 1_800_000_000;
    const persistent = try std.fs.path.join(a, &.{ p.data, "Persistent" });
    for (check_files) |name| {
        try writeAt(a, io, persistent, name, "x");
        try setModified(a, io, persistent, name, since);
    }
    for (check_files) |name| {
        const held = try testing.holdOpen(a, try std.fs.path.join(a, &.{ persistent, name }));
        defer testing.release(held);
        try std.testing.expect(checkDone(a, p, since));
        try std.testing.expect(!checkDone(a, p, since + 1));
    }
}

/// Sets the modification time of `folder\name` to `unix_seconds`.
pub fn setModified(allocator: std.mem.Allocator, io: std.Io, folder: []const u8, name: []const u8, unix_seconds: i64) !void {
    var file = try std.Io.Dir.cwd().openFile(io, try std.fs.path.join(allocator, &.{ folder, name }), .{ .mode = .read_write });
    defer file.close(io);
    try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(@as(i96, unix_seconds) * std.time.ns_per_s) } });
}

test "a Persistent file that can't be moved stays the beta's, even with the script's backup" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
    try pretendLive(a, io, p);
    try writeAt(a, io, p.store, "beta-persistent-backup\\" ++ en_bank, "OLD backup english");
    try makeStore(a, io, p);

    const held = try testing.holdUndeletable(a, try std.fs.path.join(a, &.{ p.persistent, en_bank }));
    try std.testing.expectEqual(@as(usize, 1), (try swapIn(a, io, p)).len);
    testing.release(held);
    const back = try putBack(a, io, p);
    try std.testing.expectEqual(@as(usize, 0), back.failed.len);
    try std.testing.expectEqualStrings("beta english voices", try readAt(a, io, p.persistent, en_bank));
}

test "a swap stopped part-way is put back, even with the script's backup" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
    try pretendLive(a, io, p);
    try writeAt(a, io, p.store, "beta-persistent-backup\\" ++ en_bank, "OLD backup english");
    try makeStore(a, io, p);
    // The session names the English bank, but the stop came before it was parked.
    try writeAt(a, io, p.store, "session-persistent.txt", en_bank ++ "\r\n");
    const sfx = try std.fs.path.join(a, &.{ p.streaming, "Windows\\Full\\SoundBank_SFX_0.pck" });
    try std.Io.Dir.cwd().deleteFile(io, sfx);
    try win.hardLink(a, try std.fs.path.join(a, &.{ p.live_sa, "Windows\\Full\\SoundBank_SFX_0.pck" }), sfx);

    const back = try putBack(a, io, p);
    try std.testing.expectEqual(@as(usize, 0), back.failed.len);
    try expectUntouched(a, io, p);
}

test "a parked file the session doesn't name is put back, and a newer beta file wins over it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
    try pretendLive(a, io, p);
    try makeStore(a, io, p);
    // Parked, with the live file linked in its place, and no session file.
    const at = try std.fs.path.join(a, &.{ p.persistent, en_bank });
    try writeAt(a, io, p.parked, en_bank, "beta english voices");
    try std.Io.Dir.cwd().deleteFile(io, at);
    try win.hardLink(a, try std.fs.path.join(a, &.{ p.live_pers, en_bank }), at);
    try std.testing.expect(try sessionOpen(a, io, p));
    _ = try putBack(a, io, p);
    try expectUntouched(a, io, p);

    // A leftover parked copy while the beta has its own, newer file: the beta's stays.
    try writeAt(a, io, p.parked, en_bank, "older english");
    try writeAt(a, io, p.persistent, en_bank, "newer english");
    _ = try putBack(a, io, p);
    try std.testing.expectEqualStrings("newer english", try readAt(a, io, p.persistent, en_bank));
    try std.testing.expect(!try sessionOpen(a, io, p));
}

test "a put-back that fails keeps the session" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
    try pretendLive(a, io, p);
    try makeStore(a, io, p);
    try std.testing.expectEqual(@as(usize, 0), (try swapIn(a, io, p)).len);

    const held = try testing.holdOpen(a, try std.fs.path.join(a, &.{ p.streaming, "Windows\\Min\\Minimum.pck" }));
    const back = try putBack(a, io, p);
    testing.release(held);
    try std.testing.expect(back.failed.len != 0);
    try std.testing.expect(try sessionOpen(a, io, p));
    try std.testing.expect(exists(io, p.session));
    _ = try putBack(a, io, p);
    try expectUntouched(a, io, p);
}

test "a newer beta file isn't swapped out or overwritten by an older store" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
    try pretendLive(a, io, p);
    try makeStore(a, io, p);
    try std.testing.expect(try storeCurrent(a, io, p));
    // As the game's login check does: a new download in the file's place.
    const sfx = "Windows\\Full\\SoundBank_SFX_0.pck";
    try std.Io.Dir.cwd().deleteFile(io, try std.fs.path.join(a, &.{ p.streaming, sfx }));
    try writeAt(a, io, p.streaming, sfx, "beta sfx, downloaded again");
    try std.testing.expect(!try storeCurrent(a, io, p));

    try std.testing.expectEqual(@as(usize, 1), (try swapIn(a, io, p)).len);
    try std.testing.expectEqualStrings("beta sfx, downloaded again", try readAt(a, io, p.streaming, sfx));
    _ = try putBack(a, io, p);
    try std.testing.expectEqualStrings("beta sfx, downloaded again", try readAt(a, io, p.streaming, sfx));
}

test "a store whose Min file is the game's own is never emptied, and isn't current" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
    try pretendLive(a, io, p);
    // As the script's SETUP stores it: every file a link, Min included.
    for (pretend_audio) |file| {
        const to = try std.fs.path.join(a, &.{ p.beta, file.rel });
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(to).?);
        try win.hardLink(a, try std.fs.path.join(a, &.{ p.streaming, file.rel }), to);
    }
    try std.testing.expect(!try storeCurrent(a, io, p));
    try writeAt(a, io, p.store, "session-persistent.txt", "");
    _ = try putBack(a, io, p);
    try std.testing.expectEqualStrings("beta minimum bank", try readAt(a, io, p.streaming, "Windows\\Min\\Minimum.pck"));
}

test "a Persistent Min file the game has open goes in and comes back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
    try pretendLive(a, io, p);
    try writeAt(a, io, p.persistent, min_bank, "beta minimum, newer");
    try makeStore(a, io, p);
    const persistent_min = try std.fs.path.join(a, &.{ p.persistent, min_bank });
    try win.setReadOnly(a, persistent_min, true);
    defer win.setReadOnly(a, persistent_min, false) catch {};
    const held = try testing.holdLikeGame(a, persistent_min);
    defer testing.release(held);

    try std.testing.expectEqual(@as(usize, 0), (try swapIn(a, io, p)).len);
    try std.testing.expectEqualStrings(live_min, try readAt(a, io, p.persistent, min_bank));
    try std.testing.expectEqualStrings("beta minimum, newer", try readAt(a, io, p.parked, min_bank));
    try std.testing.expect(try win.isReadOnly(a, try std.fs.path.join(a, &.{ p.parked, min_bank })));
    try std.testing.expectEqual(@as(usize, 0), (try putBack(a, io, p)).failed.len);
    try std.testing.expectEqualStrings("beta minimum, newer", try readAt(a, io, p.persistent, min_bank));
    try std.testing.expect(try win.isReadOnly(a, persistent_min));
    try std.testing.expectEqualStrings(live_min, try readAt(a, io, p.live_sa, min_bank));
    try std.testing.expect(!try sessionOpen(a, io, p));
}

test "a Min file only live keeps in Persistent is a copy, and goes again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
    try pretendLive(a, io, p);
    try writeAt(a, io, p.live_pers, min_bank, "live minimum, newer");
    try makeStore(a, io, p);

    try std.testing.expectEqual(@as(usize, 0), (try swapIn(a, io, p)).len);
    try std.testing.expectEqualStrings("live minimum, newer", try readAt(a, io, p.persistent, min_bank));
    try std.testing.expectEqual(@as(std.Io.File.NLink, 1), (try statAt(a, io, p.persistent, min_bank)).nlink);
    try std.testing.expectEqual(@as(usize, 0), (try putBack(a, io, p)).failed.len);
    try std.testing.expectError(error.FileNotFound, statAt(a, io, p.persistent, min_bank));
    try std.testing.expectEqualStrings("live minimum, newer", try readAt(a, io, p.live_pers, min_bank));
    try expectUntouched(a, io, p);
}

test "a Min file that is live's already stays out of it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
    try pretendLive(a, io, p);
    // The beta's own, with the same bytes: putting back must not take it for live's.
    try writeAt(a, io, p.persistent, min_bank, live_min);
    try makeStore(a, io, p);

    try std.testing.expectEqual(@as(usize, 0), (try swapIn(a, io, p)).len);
    try std.testing.expectError(error.FileNotFound, statAt(a, io, p.parked, min_bank));
    try std.testing.expectEqual(@as(usize, 0), (try putBack(a, io, p)).failed.len);
    try std.testing.expectEqualStrings(live_min, try readAt(a, io, p.persistent, min_bank));
    try expectUntouched(a, io, p);
}

test "a Min file that can't go in stays the beta's, with nothing left parked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
    try writeAt(a, io, p.persistent, min_bank, "beta minimum, newer");
    const at = try std.fs.path.join(a, &.{ p.persistent, min_bank });
    const park = try std.fs.path.join(a, &.{ p.parked, min_bank });
    try win.setReadOnly(a, at, true);
    defer win.setReadOnly(a, at, false) catch {};

    // The live file is gone once the beta's has been parked.
    try std.testing.expectError(error.FileNotFound, parkAndCopy(a, io, p, try std.fs.path.join(a, &.{ p.live_pers, min_bank }), at, park));
    try std.testing.expectEqualStrings("beta minimum, newer", try readAt(a, io, p.persistent, min_bank));
    try std.testing.expect(try win.isReadOnly(a, at));
    try std.testing.expectError(error.FileNotFound, statAt(a, io, p.parked, min_bank));

    // One parked before is never overwritten.
    try writeAt(a, io, p.parked, min_bank, "parked before");
    try writeAt(a, io, p.live_pers, min_bank, "live minimum, newer");
    try std.testing.expectError(error.PathAlreadyExists, parkAndCopy(a, io, p, try std.fs.path.join(a, &.{ p.live_pers, min_bank }), at, park));
    try std.testing.expectEqualStrings("beta minimum, newer", try readAt(a, io, p.persistent, min_bank));
    try std.testing.expectEqualStrings("parked before", try readAt(a, io, p.parked, min_bank));
}

test "a Min file cut short on its way in or back is put back from the parked one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
    try pretendLive(a, io, p);
    try makeStore(a, io, p);
    // As a crash leaves it: part of live's, part of the beta's, or emptied and not yet written.
    for ([_][]const u8{ live_min[0..6], "beta minimum", "" }) |part| {
        try writeAt(a, io, p.parked, min_bank, "beta minimum, newer");
        try writeAt(a, io, p.persistent, min_bank, part);
        try std.testing.expectEqual(@as(usize, 0), (try putBack(a, io, p)).failed.len);
        try std.testing.expectEqualStrings("beta minimum, newer", try readAt(a, io, p.persistent, min_bank));
        try expectUntouched(a, io, p);
    }
    // The beta's own, newer than the parked one: it stays.
    try writeAt(a, io, p.parked, min_bank, "beta minimum, newer");
    try writeAt(a, io, p.persistent, min_bank, "downloaded again");
    try std.testing.expectEqual(@as(usize, 0), (try putBack(a, io, p)).failed.len);
    try std.testing.expectEqualStrings("downloaded again", try readAt(a, io, p.persistent, min_bank));
    try expectUntouched(a, io, p);
}

test "the beta's own Min file stays, even when it's empty or the beginning of live's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    for ([_][]const u8{ "", live_min[0..6] }) |own| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
        try pretendLive(a, io, p);
        try writeAt(a, io, p.persistent, min_bank, own);
        try makeStore(a, io, p);

        // The first put-back restores it and uses up the parked one; the English bank, still
        // held, keeps the session open for the next.
        try std.testing.expectEqual(@as(usize, 0), (try swapIn(a, io, p)).len);
        {
            const held = try testing.holdLikeGame(a, try std.fs.path.join(a, &.{ p.persistent, en_bank }));
            defer testing.release(held);
            for (0..2) |_| {
                try std.testing.expectEqual(@as(usize, 1), (try putBack(a, io, p)).failed.len);
                try std.testing.expectEqualStrings(own, try readAt(a, io, p.persistent, min_bank));
                try std.testing.expectError(error.FileNotFound, statAt(a, io, p.parked, min_bank));
            }
        }
        try std.testing.expectEqual(@as(usize, 0), (try putBack(a, io, p)).failed.len);
        try std.testing.expectEqualStrings(own, try readAt(a, io, p.persistent, min_bank));
        try expectUntouched(a, io, p);

        // Named in the session, but the swap stopped before it was parked.
        try writeAt(a, io, p.store, "session-persistent.txt", min_bank ++ "\r\n");
        try std.testing.expectEqual(@as(usize, 0), (try putBack(a, io, p)).failed.len);
        try std.testing.expectEqualStrings(own, try readAt(a, io, p.persistent, min_bank));
        try expectUntouched(a, io, p);
    }
}

test "a copy that a crash cut short is made again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
    try pretendLive(a, io, p);
    try writeAt(a, io, p.live_pers, min_bank, "live minimum, newer");
    try makeStore(a, io, p);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p.part, .data = "live mini" });
    try win.setReadOnly(a, p.part, true);

    try std.testing.expectEqual(@as(usize, 0), (try swapIn(a, io, p)).len);
    try std.testing.expectEqualStrings("live minimum, newer", try readAt(a, io, p.persistent, min_bank));
    try std.testing.expect(!try win.isReadOnly(a, try std.fs.path.join(a, &.{ p.persistent, min_bank })));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, p.part, .{}));
    try std.testing.expectEqual(@as(usize, 0), (try putBack(a, io, p)).failed.len);
    try std.testing.expectError(error.FileNotFound, statAt(a, io, p.persistent, min_bank));
    try expectUntouched(a, io, p);
}

test "the session's names are never lost" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
    try pretendLive(a, io, p);
    try makeStore(a, io, p);
    const before = "Windows\\Full\\Jp\\SoundBank_Jp_0.pck\r\n";
    try writeAt(a, io, p.store, "session-persistent.txt", before);

    // A name to add: a new file takes the old one's place, and the old one, seen here by a
    // second name, is never written in.
    const old = try std.fs.path.join(a, &.{ p.store, "old session.txt" });
    try win.hardLink(a, p.session, old);
    try std.testing.expectEqual(@as(usize, 0), (try swapIn(a, io, p)).len);
    try std.testing.expectEqualStrings(before, try readAt(a, io, p.store, "old session.txt"));
    const after = before ++ en_bank ++ "\r\n";
    try std.testing.expectEqualStrings(after, try readAt(a, io, p.store, "session-persistent.txt"));

    // Nothing to add: it isn't written at all.
    const held = try testing.holdUndeletable(a, p.session);
    const again = swapIn(a, io, p);
    testing.release(held);
    try std.testing.expectEqual(@as(usize, 0), (try again).len);
    try std.testing.expectEqualStrings(after, try readAt(a, io, p.store, "session-persistent.txt"));
}

test "a Min file linked to the live copy is put back without writing in it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
    try pretendLive(a, io, p);
    try makeStore(a, io, p);
    // As the script and older versions swapped it.
    try writeAt(a, io, p.store, "session-persistent.txt", min_bank ++ "\r\n");
    try writeAt(a, io, p.parked, min_bank, "beta minimum, newer");
    const at = try std.fs.path.join(a, &.{ p.persistent, min_bank });
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(at).?);
    try win.hardLink(a, try std.fs.path.join(a, &.{ p.live_sa, min_bank }), at);

    try std.testing.expectEqual(@as(usize, 0), (try putBack(a, io, p)).failed.len);
    try std.testing.expectEqualStrings("beta minimum, newer", try readAt(a, io, p.persistent, min_bank));
    try expectUntouched(a, io, p);
}

test "putting back never adds a file, whatever the script's backup holds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
    try pretendLive(a, io, p);
    try writeAt(a, io, p.store, "beta-persistent-backup\\" ++ en_bank, "OLD backup english");
    try std.Io.Dir.cwd().deleteFile(io, try std.fs.path.join(a, &.{ p.persistent, en_bank }));
    try makeStore(a, io, p);

    try std.testing.expectEqual(@as(usize, 0), (try swapIn(a, io, p)).len);
    try std.testing.expectEqualStrings("live english voices", try readAt(a, io, p.persistent, en_bank));
    try std.testing.expectEqual(@as(usize, 0), (try putBack(a, io, p)).failed.len);
    try std.testing.expectError(error.FileNotFound, statAt(a, io, p.persistent, en_bank));
    try std.testing.expect(!try sessionOpen(a, io, p));
}

test "swapping, putting back and swapping again leaves the beta as it was" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
    try pretendLive(a, io, p);
    try writeAt(a, io, p.persistent, min_bank, "beta minimum, newer");
    try makeStore(a, io, p);

    for (0..3) |_| {
        try std.testing.expectEqual(@as(usize, 0), (try swapIn(a, io, p)).len);
        try std.testing.expectEqualStrings(live_min, try readAt(a, io, p.persistent, min_bank));
        try std.testing.expectEqual(@as(usize, 0), (try putBack(a, io, p)).failed.len);
        try std.testing.expectEqualStrings("beta minimum, newer", try readAt(a, io, p.persistent, min_bank));
        try expectUntouched(a, io, p);
    }
}

test "swapping in again after a put-back that left a file behind" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const only_live = "Windows\\Min\\OnlyLive.pck";
    const Hold = @TypeOf(testing.holdOpen);
    const cases = [_]struct { in: enum { streaming, persistent }, rel: []const u8, hold: *const Hold }{
        // One in `StreamingAssets`, one both have in `Persistent`, and one only live has there.
        // That one is held so that it can't even be looked at, which must not count as gone.
        // Zig tries such a file again for about 4 s before it gives up, so this takes that long.
        .{ .in = .streaming, .rel = "Windows\\Full\\SoundBank_SFX_0.pck", .hold = testing.holdLikeGame },
        .{ .in = .persistent, .rel = en_bank, .hold = testing.holdLikeGame },
        .{ .in = .persistent, .rel = only_live, .hold = testing.holdOpen },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
        try pretendLive(a, io, p);
        try writeAt(a, io, p.live_pers, only_live, "only live has this");
        try makeStore(a, io, p);
        try std.testing.expectEqual(@as(usize, 0), (try swapIn(a, io, p)).len);

        const folder = switch (case.in) {
            .streaming => p.streaming,
            .persistent => p.persistent,
        };
        const held = try case.hold(a, try std.fs.path.join(a, &.{ folder, case.rel }));
        const left = putBack(a, io, p);
        testing.release(held);
        try std.testing.expectEqual(@as(usize, 1), (try left).failed.len);
        try std.testing.expect(std.mem.endsWith(u8, (try left).failed[0], case.rel));

        try std.testing.expectEqual(@as(usize, 0), (try swapIn(a, io, p)).len);
        try std.testing.expectEqualStrings(live_sfx, try readAt(a, io, p.streaming, "Windows\\Full\\SoundBank_SFX_0.pck"));
        try std.testing.expectEqualStrings("live english voices", try readAt(a, io, p.persistent, en_bank));
        try std.testing.expectEqualStrings("only live has this", try readAt(a, io, p.persistent, only_live));
        // Every name once.
        const session = try std.Io.Dir.cwd().readFileAlloc(io, p.session, a, .unlimited);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, session, en_bank));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, session, only_live));

        try std.testing.expectEqual(@as(usize, 0), (try putBack(a, io, p)).failed.len);
        try std.testing.expectError(error.FileNotFound, statAt(a, io, p.persistent, only_live));
        try expectUntouched(a, io, p);
    }
}

test "the voice language whose files the game put over live's is named" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const jp_bank = "Windows\\Full\\Jp\\SoundBank_Jp_0.pck";
    const music_bank = "Windows\\Full\\SoundBank_Music_0.pck";
    // What the game did to one of the files the swap put into its Persistent. A file that can't
    // be looked at (held as nobody else may) may well be live's; Zig tries it for about 4 s.
    const Change = enum { none, gone, another, min, no_language, held, like_game_live, like_game_own };
    const cases = [_]struct { change: Change, rel: []const u8, named: ?[]const u8 }{
        .{ .change = .none, .rel = jp_bank, .named = null },
        .{ .change = .gone, .rel = jp_bank, .named = "Jp" },
        .{ .change = .another, .rel = jp_bank, .named = "Jp" },
        .{ .change = .min, .rel = min_bank, .named = null },
        .{ .change = .no_language, .rel = music_bank, .named = null },
        .{ .change = .held, .rel = jp_bank, .named = null },
        // Held with read and write sharing, as the game holds its files.
        .{ .change = .like_game_live, .rel = jp_bank, .named = null },
        .{ .change = .like_game_own, .rel = jp_bank, .named = "Jp" },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const p = try pretendBeta(a, io, try tmpPath(a, &tmp));
        try pretendLive(a, io, p);
        // Live keeps another language, a Min file and a bank of no language in Persistent too.
        try writeAt(a, io, p.live_pers, jp_bank, "live japanese voices");
        try writeAt(a, io, p.live_pers, min_bank, "live minimum, newer");
        try writeAt(a, io, p.live_pers, music_bank, "live music");
        try makeStore(a, io, p);
        try std.testing.expectEqual(@as(usize, 0), (try swapIn(a, io, p)).len);

        const at = try std.fs.path.join(a, &.{ p.persistent, case.rel });
        var held: ?std.os.windows.HANDLE = null;
        switch (case.change) {
            .none => {},
            .gone => try std.Io.Dir.cwd().deleteFile(io, at),
            // Its own: never written into live's, which the game's file may be a link to.
            .another, .min, .no_language => {
                try std.Io.Dir.cwd().deleteFile(io, at);
                try writeAt(a, io, p.persistent, case.rel, "the game's own");
            },
            .held => held = try testing.holdOpen(a, at),
            .like_game_live => held = try testing.holdLikeGame(a, at),
            .like_game_own => {
                try std.Io.Dir.cwd().deleteFile(io, at);
                try writeAt(a, io, p.persistent, case.rel, "the game's own");
                held = try testing.holdLikeGame(a, at);
            },
        }
        const found = replacedLanguage(a, io, p);
        if (held) |handle| testing.release(handle);
        const named = try found;
        if (case.named) |want| {
            try std.testing.expectEqualStrings(want, named orelse return error.NothingNamed);
        } else if (named) |got| {
            std.debug.print("{s} named for {s}\n", .{ got, @tagName(case.change) });
            return error.NamedWrongly;
        }
        // The live copy is never changed.
        try std.testing.expectEqualStrings("live japanese voices", try readAt(a, io, p.live_pers, jp_bank));
    }
}
