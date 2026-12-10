//! Battle-stats' battle logs. Its game server writes `logs/endbattle_<n>.pb` and
//! `logs/endbattle_<n>_loadout.json` in `data/` when a battle ends, and numbers them from 1
//! again each time it starts. So each battle is filed into a folder of its own inside its
//! session's folder (`data/logs/<session>/B01 53028 PHX-VEL-REM/`) as it ends, and `run` files
//! anything left loose before the servers start, so the new session can't overwrite it.

const std = @import("std");
const log = @import("log.zig");
const names_mod = @import("names.zig");
const battlereport = @import("battlereport.zig");
const win = @import("win.zig");

/// The name of the newest battle log directly in `logs`, or null when there's none.
pub fn newest(allocator: std.mem.Allocator, io: std.Io, logs: std.Io.Dir) !?[]const u8 {
    var best: ?[]const u8 = null;
    var best_time: i64 = 0;
    var it = logs.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".pb")) continue;
        const time = (try logs.statFile(io, entry.name, .{})).mtime.toSeconds();
        if (best == null or time > best_time) {
            best = try allocator.dupe(u8, entry.name);
            best_time = time;
        }
    }
    return best;
}

/// A battle folder (`battle`) and the session folder (`session`) it is in, both names in `logs`.
pub const Newest = struct { session: []const u8, battle: []const u8 };

/// The battle folder whose `endbattle_<n>.pb` has the newest modified time, across every
/// session folder in `logs`, or null when there's none. A folder that can't be read is passed
/// over. The caller frees both names. `logs` is opened for iteration.
pub fn newestBattle(allocator: std.mem.Allocator, io: std.Io, logs: std.Io.Dir) !?Newest {
    var best: ?Newest = null;
    errdefer if (best) |found| freeNewest(allocator, found);
    var best_time: i64 = 0;
    var sessions = logs.iterate();
    while (try sessions.next(io)) |session| {
        if (session.kind != .directory or !isSessionName(session.name)) continue;
        var dir = logs.openDir(io, session.name, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var battles = dir.iterate();
        while (battles.next(io) catch null) |battle| {
            if (battle.kind != .directory) continue;
            const time = reportTime(io, dir, battle.name) orelse continue;
            if (best != null and time <= best_time) continue;
            const session_name = try allocator.dupe(u8, session.name);
            errdefer allocator.free(session_name);
            const battle_name = try allocator.dupe(u8, battle.name);
            if (best) |previous| freeNewest(allocator, previous);
            best = .{ .session = session_name, .battle = battle_name };
            best_time = time;
        }
    }
    return best;
}

fn freeNewest(allocator: std.mem.Allocator, found: Newest) void {
    allocator.free(found.session);
    allocator.free(found.battle);
}

/// When the battle folder `name` in `session` last got a report: the newest modified time of its
/// `endbattle_<n>.pb` files. Null when it holds none, or can't be read.
fn reportTime(io: std.Io, session: std.Io.Dir, name: []const u8) ?i64 {
    var folder = session.openDir(io, name, .{ .iterate = true }) catch return null;
    defer folder.close(io);
    return reportTimeIn(io, folder);
}

/// The newest modified time of the `endbattle_<n>.pb` files directly in `folder`, or null when
/// there's none or it can't be read. `folder` is opened for iteration.
fn reportTimeIn(io: std.Io, folder: std.Io.Dir) ?i64 {
    var latest: ?i64 = null;
    var files = folder.iterate();
    while (files.next(io) catch null) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".pb") or looseNumber(entry.name) == null) continue;
        const time = (folder.statFile(io, entry.name, .{}) catch continue).mtime.toSeconds();
        if (latest == null or time > latest.?) latest = time;
    }
    return latest;
}

/// When the session folder `session` last got a report: the newest modified time of the
/// `endbattle_<n>.pb` files loose in it and in its battle folders. Null when it holds none, or
/// can't be read. `session` is opened for iteration.
fn newestReport(io: std.Io, session: std.Io.Dir) ?i64 {
    var latest = reportTimeIn(io, session);
    var it = session.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        const time = reportTime(io, session, entry.name) orelse continue;
        if (latest == null or time > latest.?) latest = time;
    }
    return latest;
}

/// The result a battle report gives for a battle that wasn't finished.
const unfinished_result = 3;

/// A session folder's name: `2026-10-22_14-45-10` for the local time `t`, which is a real date
/// and time.
pub fn sessionName(buffer: *[19]u8, t: log.Time) []const u8 {
    return std.fmt.bufPrint(buffer, "{d:0>4}-{d:0>2}-{d:0>2}_{d:0>2}-{d:0>2}-{d:0>2}", .{
        t.year, t.month, t.day, t.hour, t.minute, t.second,
    }) catch unreachable;
}

/// Whether `name` is `YYYY-MM-DD_HH-MM-SS`, optionally followed by ` (<k>)`: what
/// `sessionName` and `freeName` make.
pub fn isSessionName(name: []const u8) bool {
    const stamp_len = 19;
    if (name.len < stamp_len) return false;
    for (name[0..stamp_len], 0..) |c, at| {
        const fits = switch (at) {
            4, 7, 13, 16 => c == '-',
            10 => c == '_',
            else => std.ascii.isDigit(c),
        };
        if (!fits) return false;
    }
    const rest = name[stamp_len..];
    if (rest.len == 0) return true;
    if (rest.len < 4 or !std.mem.startsWith(u8, rest, " (") or rest[rest.len - 1] != ')') return false;
    for (rest[2 .. rest.len - 1]) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// `name`, or else `name (2)`, `name (3)` ...: the first that isn't in `dir`. With no `dir` (no
/// `data/logs` yet), `name`. The caller frees the answer.
pub fn freeName(allocator: std.mem.Allocator, io: std.Io, dir: ?std.Io.Dir, name: []const u8) ![]const u8 {
    const logs = dir orelse return allocator.dupe(u8, name);
    var number: u32 = 1;
    while (true) : (number += 1) {
        const candidate = if (number == 1)
            try allocator.dupe(u8, name)
        else
            try std.fmt.allocPrint(allocator, "{s} ({d})", .{ name, number });
        errdefer allocator.free(candidate);
        if (logs.statFile(io, candidate, .{})) |_| {} else |err| switch (err) {
            error.FileNotFound => return candidate,
            else => return err,
        }
        allocator.free(candidate);
    }
}

/// A battle folder's name (spec section 3.2): `B01 53028 PHX-VEL-REM`, with ` (unfinished)`
/// after the team for a battle whose result is 3, `----` for a score that isn't known, and
/// no team for an empty one. An agent ID of 0 (an empty slot) has no code. `battle` null (the
/// report couldn't be read) gives `B07 ----`. The caller frees the answer.
pub fn battleName(allocator: std.mem.Allocator, number: u32, battle: ?battlereport.Battle, names: names_mod.Names) ![]const u8 {
    const found: battlereport.Battle = battle orelse .{ .team = &.{}, .score = null, .result = null };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "B{d:0>2} ", .{number});
    if (found.score) |score| try out.print(allocator, "{d}", .{score}) else try out.appendSlice(allocator, "----");
    var coded = false;
    for (found.team) |id| {
        if (id == 0) continue;
        var buffer: [10]u8 = undefined;
        try out.append(allocator, if (coded) '-' else ' ');
        try out.appendSlice(allocator, names.code(&buffer, id));
        coded = true;
    }
    if (found.result == unfinished_result) try out.appendSlice(allocator, " (unfinished)");
    return out.toOwnedSlice(allocator);
}

/// An open folder and its path (the path is only for setting folder times).
pub const Place = struct { dir: std.Io.Dir, path: []const u8 };

/// The battle a gate is asked about: its number, the folder its loose originals are in
/// (data\logs), and the battle folder its copies are in. `allocator` is the filer's arena.
pub const Pair = struct { allocator: std.mem.Allocator, number: u32, logs: std.Io.Dir, battle: std.Io.Dir };

/// "May this pair's loose originals go yet?" (spec section 3.4). Yes, unless a kept combat
/// logger still needs them (`logger.Logger`).
pub const Gate = struct {
    context: ?*anyopaque = null,
    allowsFn: *const fn (context: ?*anyopaque, pair: Pair) bool = always,

    pub const open: Gate = .{};

    pub fn allows(self: Gate, pair: Pair) bool {
        return self.allowsFn(self.context, pair);
    }

    fn always(_: ?*anyopaque, _: Pair) bool {
        return true;
    }
};

pub const Outcome = union(enum) {
    /// Copies in place and identical; the originals deleted, or kept because the gate said not
    /// yet or one couldn't be deleted (another program has it open): they go at a later try.
    filed,
    /// A copy made just now differs from its original (it may still be being written): try
    /// again later.
    differs,
    /// A different file of that name is already in the battle folder. It's never replaced, so
    /// the loose one stays. Tried again later, it may still match (the loose one was being
    /// written), or never (the server rewrote a loadout after it was filed).
    clash: Clash,
    /// No loose file of that battle.
    nothing,
};

/// Which of a battle's loose files a filing may take.
pub const Take = struct {
    report: bool = true,
    loadout: bool = true,

    /// Every loose file of the battle: the servers have stopped, so they're final.
    pub const all: Take = .{};
};

/// Where a filing met a different file of the same name.
pub const Clash = struct {
    /// The battle folder, in the session folder filed into.
    folder: []const u8,
    /// The file's name (`endbattle_<n>_loadout.json`, say).
    file: []const u8,
};

/// The most a battle file may hold to be compared.
const max_file_bytes = 64 * 1024 * 1024;

fn reportName(buffer: *[48]u8, number: u32) []const u8 {
    return std.fmt.bufPrint(buffer, "endbattle_{d}.pb", .{number}) catch unreachable;
}

fn loadoutName(buffer: *[48]u8, number: u32) []const u8 {
    return std.fmt.bufPrint(buffer, "endbattle_{d}_loadout.json", .{number}) catch unreachable;
}

/// Whether `name` is in `dir`.
fn has(io: std.Io, dir: std.Io.Dir, name: []const u8) !bool {
    _ = dir.statFile(io, name, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

/// The battle number in a loose file's name (`endbattle_3.pb`, `endbattle_3_loadout.json`),
/// or null for any other name. Only the names the server writes count: no leading zeros.
pub fn looseNumber(name: []const u8) ?u32 {
    const prefix = "endbattle_";
    if (!std.mem.startsWith(u8, name, prefix)) return null;
    const rest = name[prefix.len..];
    const digits = std.mem.indexOfNone(u8, rest, "0123456789") orelse return null;
    if (digits > 1 and rest[0] == '0') return null;
    const number = std.fmt.parseInt(u32, rest[0..digits], 10) catch return null;
    const suffix = rest[digits..];
    if (!std.mem.eql(u8, suffix, ".pb") and !std.mem.eql(u8, suffix, "_loadout.json")) return null;
    return number;
}

/// Battle numbers with a loose `endbattle_<n>.pb` or `endbattle_<n>_loadout.json` directly in
/// `dir`, lowest first.
pub fn looseBattles(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) ![]u32 {
    var found: std.ArrayList(u32) = .empty;
    errdefer found.deinit(allocator);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const number = looseNumber(entry.name) orelse continue;
        if (std.mem.indexOfScalar(u32, found.items, number) == null) try found.append(allocator, number);
    }
    std.mem.sort(u32, found.items, {}, std.sort.asc(u32));
    return found.toOwnedSlice(allocator);
}

/// The earliest modified time (Unix seconds) of battle `numbers`' loose files in `dir`.
/// `error.FileNotFound` when none of them is there.
pub fn earliest(io: std.Io, dir: std.Io.Dir, numbers: []const u32) !i64 {
    var first: ?i64 = null;
    for (numbers) |number| {
        var report_buffer: [48]u8 = undefined;
        var loadout_buffer: [48]u8 = undefined;
        for ([_][]const u8{ reportName(&report_buffer, number), loadoutName(&loadout_buffer, number) }) |name| {
            const stat = dir.statFile(io, name, .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            const time = stat.mtime.toSeconds();
            if (first == null or time < first.?) first = time;
        }
    }
    return first orelse error.FileNotFound;
}

pub const Filer = struct {
    /// An arena for this call's work.
    allocator: std.mem.Allocator,
    io: std.Io,
    names: names_mod.Names,
    /// Null when the installed server's description can't be read: names are `B<n> ----`.
    fields: ?battlereport.Fields,
    gate: Gate = .open,

    /// A battle folder: its name, and whether `file` made it just now.
    const Folder = struct { name: []const u8, made: bool };

    /// Files battle `number`'s loose files (`endbattle_<n>.pb`, `endbattle_<n>_loadout.json`)
    /// from `from` into a battle folder in `into`. `gated`: deleting the originals goes through
    /// the gate (loose files directly in data\logs); false for the older folders. `into.dir` is
    /// opened for iteration.
    ///
    /// Nothing is overwritten, and an original is deleted only after a byte-identical copy is
    /// confirmed in place. A file of that name in the folder that isn't the original's copy
    /// (the original has changed since) is a `.clash`, and both stay. Once the copies are
    /// confirmed, the battle is `.filed` even when an original can't be deleted yet.
    pub fn file(self: Filer, from: Place, into: Place, number: u32, gated: bool) !Outcome {
        return self.fileOnly(from, into, number, gated, .all);
    }

    /// `file`, taking only the loose files in `take`; any other is neither copied nor deleted.
    /// While the servers run, those are the files a look found settled (`Tracker.taking`), so
    /// a file the server makes after the look is left alone until it settles.
    pub fn fileOnly(self: Filer, from: Place, into: Place, number: u32, gated: bool, take: Take) !Outcome {
        var report_buffer: [48]u8 = undefined;
        var loadout_buffer: [48]u8 = undefined;
        const report = reportName(&report_buffer, number);
        const loadout = loadoutName(&loadout_buffer, number);
        const loose_report = take.report and try has(self.io, from.dir, report);
        const loose_loadout = take.loadout and try has(self.io, from.dir, loadout);
        if (!loose_report and !loose_loadout) return .nothing;

        const folder = if (loose_report)
            try self.folderForReport(from.dir, into, number, report, loadout)
        else
            try self.folderForLoadout(from.dir, into, number, report, loadout);
        const copied = self.copyInto(from.dir, into, folder.name, report, loadout, loose_report, loose_loadout) catch |err| {
            self.discard(into, folder);
            return err;
        };
        if (copied != .filed) {
            self.discard(into, folder);
            return copied;
        }

        if (!gated or self.asks(from.dir, into, folder.name, number, report, loadout)) {
            // The loadout first: if deleting the report then fails, the report is still loose
            // beside its folder. The other way round, the loadout would be left loose alone.
            // The copies are in place, so an original that can't be deleted (another program
            // has it open) is only left loose, as the gate's "not yet" leaves it: it goes at
            // the next look, or the next run.
            if (loose_loadout) from.dir.deleteFile(self.io, loadout) catch return .filed;
            if (loose_report) from.dir.deleteFile(self.io, report) catch return .filed;
        }
        return .filed;
    }

    /// The gate's answer for battle `number`, loose in `logs` and filed into the battle folder
    /// `folder` in `session`. A battle folder that can't be opened is "not yet": the copies are
    /// safe, and the next look asks again.
    /// The gate may add a file to the battle folder (the logger's combat log), so the folder's
    /// time is set again afterwards: it shows when the battle ended.
    fn asks(self: Filer, logs: std.Io.Dir, session: Place, folder: []const u8, number: u32, report: []const u8, loadout: []const u8) bool {
        var battle = session.dir.openDir(self.io, folder, .{}) catch return false;
        defer battle.close(self.io);
        const allowed = self.gate.allows(.{ .allocator = self.allocator, .number = number, .logs = logs, .battle = battle });
        self.stamp(battle, session, folder, report, loadout) catch {};
        return allowed;
    }

    /// The session folder (its name) where battle `number`, loose in `logs`, is already filed
    /// (spec 3.5): one holding a battle folder with a byte-identical copy of its loose `.pb`,
    /// or with no `.pb` loose, of its loose loadout. A loose loadout beside the `.pb` may still
    /// differ from the one there. Null when there's none. When several do, the one named last.
    /// A folder that can't be opened or read is passed over, so an odd folder in `logs` never
    /// stands in the way. `logs` is opened for iteration.
    pub fn filedIn(self: Filer, logs: std.Io.Dir, number: u32) !?[]const u8 {
        var report_buffer: [48]u8 = undefined;
        var loadout_buffer: [48]u8 = undefined;
        const report = reportName(&report_buffer, number);
        const name = if (try has(self.io, logs, report)) report else loadoutName(&loadout_buffer, number);
        const loose = logs.readFileAlloc(self.io, name, self.allocator, .limited(max_file_bytes)) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer self.allocator.free(loose);

        var found: ?[]const u8 = null;
        var it = logs.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .directory) continue;
            if (found) |latest| if (std.mem.order(u8, entry.name, latest) != .gt) continue;
            const holds = self.holdsCopy(logs, entry.name, number, name, loose) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => false,
            };
            if (holds) found = try self.allocator.dupe(u8, entry.name);
        }
        return found;
    }

    /// Whether a battle folder of battle `number` in the session folder `session` of `logs`
    /// holds `name` with the bytes `bytes`. A battle folder or copy that can't be read isn't it.
    fn holdsCopy(self: Filer, logs: std.Io.Dir, session: []const u8, number: u32, name: []const u8, bytes: []const u8) !bool {
        var dir = try logs.openDir(self.io, session, .{ .iterate = true });
        defer dir.close(self.io);
        for (try self.battleFolders(dir, number)) |folder_name| {
            var folder = dir.openDir(self.io, folder_name, .{}) catch continue;
            defer folder.close(self.io);
            const copy = folder.readFileAlloc(self.io, name, self.allocator, .limited(max_file_bytes)) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            defer self.allocator.free(copy);
            if (std.mem.eql(u8, bytes, copy)) return true;
        }
        return false;
    }

    /// The folders directly in `dir` that are battle `number`'s (`B01 ...`), in name order.
    fn battleFolders(self: Filer, dir: std.Io.Dir, number: u32) ![][]const u8 {
        var buffer: [16]u8 = undefined;
        const prefix = std.fmt.bufPrint(&buffer, "B{d:0>2} ", .{number}) catch unreachable;
        var found: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .directory or !std.mem.startsWith(u8, entry.name, prefix)) continue;
            try found.append(self.allocator, try self.allocator.dupe(u8, entry.name));
        }
        std.mem.sort([]const u8, found.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);
        return found.items;
    }

    /// Whether `name` in `b` holds the bytes of `name` in `a`; false when `b` has none.
    fn sameFile(self: Filer, a: std.Io.Dir, b: std.Io.Dir, name: []const u8) !bool {
        const first = try a.readFileAlloc(self.io, name, self.allocator, .limited(max_file_bytes));
        defer self.allocator.free(first);
        const second = b.readFileAlloc(self.io, name, self.allocator, .limited(max_file_bytes)) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        defer self.allocator.free(second);
        return std.mem.eql(u8, first, second);
    }

    /// The folder of a loose report: the one in `into` holding an identical copy, else one of
    /// that number holding no report (left empty when ZZZPSTools was stopped between making it
    /// and copying into it), or else a new one named after what the report says. A folder whose
    /// loadout isn't the loose `loadout`'s copy is never used for it.
    fn folderForReport(self: Filer, from: std.Io.Dir, into: Place, number: u32, report: []const u8, loadout: []const u8) !Folder {
        const folders = try self.battleFolders(into.dir, number);
        for (folders) |name| {
            var folder = try into.dir.openDir(self.io, name, .{});
            defer folder.close(self.io);
            if (try self.sameFile(from, folder, report)) return .{ .name = name, .made = false };
        }
        for (folders) |name| {
            var folder = try into.dir.openDir(self.io, name, .{});
            defer folder.close(self.io);
            if (try has(self.io, folder, report)) continue;
            // Not where a different loadout is: two battles' files would end up in one folder.
            // The loose loadout counts here even when it isn't taken now: it joins later.
            if (try has(self.io, folder, loadout) and try has(self.io, from, loadout) and !try self.sameFile(from, folder, loadout)) continue;
            return .{ .name = name, .made = false };
        }
        const bytes = try from.readFileAlloc(self.io, report, self.allocator, .limited(max_file_bytes));
        defer self.allocator.free(bytes);
        const battle: ?battlereport.Battle = if (self.fields) |fields|
            battlereport.readBattle(self.allocator, bytes, fields) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => null,
            }
        else
            null;
        return self.newFolder(into, try battleName(self.allocator, number, battle, self.names));
    }

    /// The folder of a loose loadout with no report beside it: the one in `into` already holding
    /// an identical copy (the gate kept the original), else the one holding a report and no
    /// loadout, or else a new one with no score.
    fn folderForLoadout(self: Filer, from: std.Io.Dir, into: Place, number: u32, report: []const u8, loadout: []const u8) !Folder {
        const folders = try self.battleFolders(into.dir, number);
        for (folders) |name| {
            var folder = try into.dir.openDir(self.io, name, .{});
            defer folder.close(self.io);
            if (try self.sameFile(from, folder, loadout)) return .{ .name = name, .made = false };
        }
        for (folders) |name| {
            var folder = try into.dir.openDir(self.io, name, .{});
            defer folder.close(self.io);
            if (try has(self.io, folder, report) and !try has(self.io, folder, loadout)) return .{ .name = name, .made = false };
        }
        return self.newFolder(into, try battleName(self.allocator, number, null, self.names));
    }

    /// Makes a folder in `into` named `name`, or the first of `name (2)`, `name (3)` ... that's
    /// free. A name taken in the meantime is skipped, not reused.
    fn newFolder(self: Filer, into: Place, name: []const u8) !Folder {
        for (0..16) |_| {
            const free = try freeName(self.allocator, self.io, into.dir, name);
            into.dir.createDir(self.io, free, .default_dir) catch |err| switch (err) {
                error.PathAlreadyExists => {
                    self.allocator.free(free);
                    continue;
                },
                else => return err,
            };
            return .{ .name = free, .made = true };
        }
        return error.PathAlreadyExists;
    }

    /// Removes a folder that `file` made just now and that has stayed empty.
    fn discard(self: Filer, into: Place, folder: Folder) void {
        if (folder.made) into.dir.deleteDir(self.io, folder.name) catch {};
    }

    /// Makes sure the loose files are copied into the folder `name`, identical, and sets the
    /// folder's time: `.filed`, or else why not (`.differs`, `.clash`).
    fn copyInto(self: Filer, from: std.Io.Dir, into: Place, name: []const u8, report: []const u8, loadout: []const u8, loose_report: bool, loose_loadout: bool) !Outcome {
        var folder = try into.dir.openDir(self.io, name, .{});
        defer folder.close(self.io);
        if (loose_report) if (try self.copyFileInto(from, folder, name, report)) |not| return not;
        if (loose_loadout) if (try self.copyFileInto(from, folder, name, loadout)) |not| return not;

        try self.stamp(folder, into, name, report, loadout);
        return .filed;
    }

    /// Sets the battle folder `name` in `into` (open as `folder`) to show when the battle ended:
    /// its report's time, or its loadout's when there's no report. A failure to set it only
    /// costs the folder's time.
    fn stamp(self: Filer, folder: std.Io.Dir, into: Place, name: []const u8, report: []const u8, loadout: []const u8) !void {
        const stamped = if (try has(self.io, folder, report)) report else loadout;
        const modified = (try folder.statFile(self.io, stamped, .{})).mtime.toSeconds();
        const path = try std.fs.path.join(self.allocator, &.{ into.path, name });
        defer self.allocator.free(path);
        win.setFolderModified(self.allocator, path, modified) catch {};
    }

    /// Makes sure `name` in `folder` (the battle folder `folder_name`) is an identical copy of
    /// `name` in `from`: an existing file is compared, a missing one is copied with the
    /// original's modified time and compared. Null when it is; else `.clash` for a different
    /// file already there, or `.differs` for a copy made here that doesn't match (it's deleted).
    fn copyFileInto(self: Filer, from: std.Io.Dir, folder: std.Io.Dir, folder_name: []const u8, name: []const u8) !?Outcome {
        if (try has(self.io, folder, name)) {
            if (try self.sameFile(from, folder, name)) return null;
            return .{ .clash = .{ .folder = folder_name, .file = try self.allocator.dupe(u8, name) } };
        }
        const modified = (try from.statFile(self.io, name, .{})).mtime;
        try from.copyFile(name, folder, name, self.io, .{ .replace = false });
        errdefer folder.deleteFile(self.io, name) catch {};
        {
            var copy = try folder.openFile(self.io, name, .{ .mode = .read_write });
            defer copy.close(self.io);
            try copy.setTimestamps(self.io, .{ .modify_timestamp = .{ .new = modified } });
        }
        if (try self.sameFile(from, folder, name)) return null;
        folder.deleteFile(self.io, name) catch {};
        return .differs;
    }
};

pub const OlderFiled = struct {
    battles: usize,
    sessions: usize,
    /// Folders where something couldn't be filed; tried again next time.
    problems: []const []const u8,
};

/// Files the battles loose inside each session-named subfolder of `logs` into battle folders
/// there (spec 3.6). Not gated. A folder already filed has none left, so each is filed once,
/// and one left half done is finished. A problem in one folder doesn't stop the rest. `logs`
/// is opened for iteration.
pub fn fileOlderFolders(filer: Filer, logs: Place) !OlderFiled {
    var problems: std.ArrayList([]const u8) = .empty;
    var battles: usize = 0;
    var sessions: usize = 0;
    var it = logs.dir.iterate();
    while (try it.next(filer.io)) |entry| {
        if (entry.kind != .directory or !isSessionName(entry.name)) continue;
        const done = fileOlderFolder(filer, logs, entry.name) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => OlderFolder{ .problem = true },
        };
        battles += done.filed;
        if (done.filed > 0) sessions += 1;
        if (done.problem) try problems.append(filer.allocator, try filer.allocator.dupe(u8, entry.name));
    }
    return .{ .battles = battles, .sessions = sessions, .problems = try problems.toOwnedSlice(filer.allocator) };
}

/// What filing one older folder did: how many battles were filed, and whether any couldn't be.
const OlderFolder = struct { filed: usize = 0, problem: bool = false };

/// Files the battles loose in the older session folder `name` of `logs` into battle folders
/// there. One that can't be filed is passed over, and the others are still filed.
fn fileOlderFolder(filer: Filer, logs: Place, name: []const u8) !OlderFolder {
    var dir = try logs.dir.openDir(filer.io, name, .{ .iterate = true });
    defer dir.close(filer.io);
    const folder: Place = .{ .dir = dir, .path = try std.fs.path.join(filer.allocator, &.{ logs.path, name }) };
    const numbers = try looseBattles(filer.allocator, filer.io, dir);
    var done: OlderFolder = .{};
    for (numbers) |number| {
        const outcome = filer.file(folder, folder, number, false) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                done.problem = true;
                continue;
            },
        };
        switch (outcome) {
            .filed => done.filed += 1,
            .differs, .clash => done.problem = true,
            .nothing => {},
        }
    }
    // Making battle folders in it changed the folder's "Date modified": it shows when its last
    // battle ended again. A failure here only costs the folder's time.
    if (numbers.len > 0) if (newestReport(filer.io, dir)) |time| win.setFolderModified(filer.allocator, folder.path, time) catch {};
    return done;
}

/// Which of this session's battles to file at each look (spec 3.3), and so to summarize.
/// Battle-stats writes a battle's `.pb`, then its loadout, each by making the file and then
/// writing it, and it may do either just as a look happens. So while the servers run, a loose
/// file is only taken once it has settled: it isn't empty, and it has the same size and modified
/// time as at the previous look. A battle is finished once its `.pb` has settled, and its
/// loadout has too or isn't there.
pub const Tracker = struct {
    /// Lives for the whole run.
    allocator: std.mem.Allocator,
    /// Loose battle files there when the servers started, by name, with their modified times: ignored until rewritten.
    before: std.StringArrayHashMapUnmanaged(i96) = .empty,
    /// This session's loose battle files at the previous look, by battle.
    seen: std.AutoArrayHashMapUnmanaged(u32, Loose) = .empty,
    /// Battles filed this session.
    done: std.AutoArrayHashMapUnmanaged(u32, void) = .empty,
    /// Battles that couldn't be filed (warned once each).
    failed: std.AutoArrayHashMapUnmanaged(u32, void) = .empty,

    /// A loose file's size and modified time at a look. One that couldn't be read is left at
    /// size 0, so it doesn't settle.
    const Stamp = struct { size: u64 = 0, modified: i96 = 0 };

    /// A battle's loose files at a look that are this session's.
    const Loose = struct { report: ?Stamp = null, loadout: ?Stamp = null };

    /// Notes the loose battle files in `logs` now. `logs` null: none. `logs` is opened for
    /// iteration.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, logs: ?std.Io.Dir) !Tracker {
        var self: Tracker = .{ .allocator = allocator };
        const dir = logs orelse return self;
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file or looseNumber(entry.name) == null) continue;
            // One that can't be read now (or is gone) isn't noted. If it can't be filed either,
            // that's said at the last look.
            const stat = dir.statFile(io, entry.name, .{}) catch continue;
            try self.before.put(allocator, try allocator.dupe(u8, entry.name), stat.mtime.nanoseconds);
        }
        return self;
    }

    /// The battles to file at this look, lowest first, allocated with `allocator`:
    /// - each battle not noted at `init` whose `.pb` has settled, and whose loadout has settled
    ///   or isn't there;
    /// - each battle in `done` that still has a loose file (a late loadout, or originals the
    ///   gate kept), once its loose files have settled;
    /// - with `last` (the servers have stopped, so every loose file is final, settled or not),
    ///   every loose battle file not noted at `init`, a lone loadout included.
    /// `logs` is opened for iteration.
    pub fn due(self: *Tracker, allocator: std.mem.Allocator, io: std.Io, logs: std.Io.Dir, last: bool) ![]u32 {
        var loose: std.AutoArrayHashMapUnmanaged(u32, Loose) = .empty;
        defer loose.deinit(allocator);
        var it = logs.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file) continue;
            const number = looseNumber(entry.name) orelse continue;
            if (!self.isNew(io, logs, entry.name)) continue;
            const stamp: Stamp = if (logs.statFile(io, entry.name, .{})) |stat|
                .{ .size = stat.size, .modified = stat.mtime.nanoseconds }
            else |_|
                .{};
            const found = try loose.getOrPutValue(allocator, number, .{});
            if (std.mem.endsWith(u8, entry.name, ".pb")) found.value_ptr.report = stamp else found.value_ptr.loadout = stamp;
        }

        var numbers: std.ArrayList(u32) = .empty;
        errdefer numbers.deinit(allocator);
        for (loose.keys(), loose.values()) |number, files| {
            const previous = self.seen.get(number) orelse Loose{};
            const settled = hasSettled(files.report, previous.report) and hasSettled(files.loadout, previous.loadout);
            // A lone loadout of a battle not filed yet waits for the last look.
            const finished = settled and (files.report != null or self.done.contains(number));
            if (finished or last) try numbers.append(allocator, number);
        }
        self.seen.clearRetainingCapacity();
        for (loose.keys(), loose.values()) |number, files| try self.seen.put(self.allocator, number, files);
        std.mem.sort(u32, numbers.items, {}, std.sort.asc(u32));
        return numbers.toOwnedSlice(allocator);
    }

    /// Which of battle `number`'s loose files filing may take at this look: the ones `due`
    /// found (for a battle it listed, all settled), so a file the server has made since is left
    /// alone until it settles. With `last`, all of them.
    pub fn taking(self: *const Tracker, number: u32, last: bool) Take {
        if (last) return .all;
        const files = self.seen.get(number) orelse return .{ .report = false, .loadout = false };
        return .{ .report = files.report != null, .loadout = files.loadout != null };
    }

    /// Whether a loose file, `now` at this look and `previous` at the one before, has settled:
    /// it isn't empty, and it hasn't changed. A file that isn't there has nothing to wait for.
    fn hasSettled(now: ?Stamp, previous: ?Stamp) bool {
        const stamp = now orelse return true;
        const earlier = previous orelse return false;
        return stamp.size > 0 and stamp.size == earlier.size and stamp.modified == earlier.modified;
    }

    /// Whether battle `number`'s `.pb` is loose in `logs` and is this session's: its summary can
    /// be read from it.
    pub fn hasReport(self: *Tracker, io: std.Io, logs: std.Io.Dir, number: u32) bool {
        var buffer: [48]u8 = undefined;
        const name = reportName(&buffer, number);
        _ = logs.statFile(io, name, .{}) catch return false;
        return self.isNew(io, logs, name);
    }

    /// Whether loose file `name` is this session's: not there at `init`, or written since. One
    /// written since is this session's from then on.
    fn isNew(self: *Tracker, io: std.Io, logs: std.Io.Dir, name: []const u8) bool {
        const noted = self.before.get(name) orelse return true;
        // Gone since the folder was read, or not readable now: it's checked again at the next look.
        const stat = logs.statFile(io, name, .{}) catch return false;
        if (stat.mtime.nanoseconds == noted) return false;
        if (self.before.fetchSwapRemove(name)) |removed| self.allocator.free(removed.key);
        return true;
    }
};

test "a session folder is named after its local start time" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var buffer: [19]u8 = undefined;
    const name = sessionName(&buffer, .{ .year = 2026, .month = 10, .day = 22, .hour = 14, .minute = 45, .second = 10 });
    try std.testing.expectEqualStrings("2026-10-22_14-45-10", name);
    var padded_buffer: [19]u8 = undefined;
    try std.testing.expectEqualStrings("2026-01-02_03-04-05", sessionName(&padded_buffer, .{ .year = 2026, .month = 1, .day = 2, .hour = 3, .minute = 4, .second = 5 }));

    try std.testing.expect(isSessionName(name));
    try std.testing.expect(isSessionName("2026-10-22_14-45-10 (2)"));
    try std.testing.expect(isSessionName("2026-10-22_14-45-10 (13)"));
    try std.testing.expect(!isSessionName("2026-10-22"));
    try std.testing.expect(!isSessionName("notes"));
    try std.testing.expect(!isSessionName(""));
    try std.testing.expect(!isSessionName("2026-10-22_14-45-10x"));
    try std.testing.expect(!isSessionName("2026-10-22 14-45-10"));
    try std.testing.expect(!isSessionName("2026-10-22_14-45-10 ()"));
    try std.testing.expect(!isSessionName("2026-10-22_14-45-10 (x)"));
    try std.testing.expect(!isSessionName("2026-10-22_14-45-10 (2"));
    try std.testing.expect(!isSessionName("2026-10-22_14-45-10 (2) "));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectEqualStrings(name, try freeName(allocator, io, tmp.dir, name));
    try tmp.dir.createDirPath(io, name);
    try std.testing.expectEqualStrings("2026-10-22_14-45-10 (2)", try freeName(allocator, io, tmp.dir, name));
    try tmp.dir.createDirPath(io, "2026-10-22_14-45-10 (2)");
    try std.testing.expectEqualStrings("2026-10-22_14-45-10 (3)", try freeName(allocator, io, tmp.dir, name));
    // No data\logs yet: nothing can be taken.
    try std.testing.expectEqualStrings(name, try freeName(allocator, io, null, name));
}

const testing = @import("testing.zig");

/// Test helper: `battleName` of `battle` is `expected`.
fn expectBattleName(expected: []const u8, number: u32, battle: ?battlereport.Battle, names: names_mod.Names) !void {
    const name = try battleName(std.testing.allocator, number, battle, names);
    defer std.testing.allocator.free(name);
    try std.testing.expectEqualStrings(expected, name);
}

test "a battle folder is named after its number, score and team" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const names = try names_mod.parse(arena.allocator(), names_mod.built_in);
    const phoenix_team = [_]u32{ 1641, 1561, 1581 };
    try expectBattleName("B01 53028 PHX-VEL-REM", 1, .{ .team = &phoenix_team, .score = 53028, .result = 1 }, names);
    try expectBattleName("B01 53028 PHX-VEL-REM", 1, .{ .team = &phoenix_team, .score = 53028, .result = 2 }, names);
    // Only result 3 is unfinished; a result that couldn't be read says nothing about it.
    try expectBattleName("B06 13680 PHX-VEL-REM (unfinished)", 6, .{ .team = &phoenix_team, .score = 13680, .result = 3 }, names);
    try expectBattleName("B06 13680 PHX-VEL-REM", 6, .{ .team = &phoenix_team, .score = 13680, .result = null }, names);
    const clara_team = [_]u32{ 1611, 1571, 1211 };
    try expectBattleName("B03 ---- CLA-NOR-RIN (unfinished)", 3, .{ .team = &clara_team, .score = null, .result = 3 }, names);
    const pair = [_]u32{ 1631, 1571 };
    try expectBattleName("B02 2038 SEV-NOR", 2, .{ .team = &pair, .score = 2038, .result = 1 }, names);
    try expectBattleName("B04 2038", 4, .{ .team = &.{}, .score = 2038, .result = 1 }, names);
    // The report couldn't be read.
    try expectBattleName("B07 ----", 7, null, names);
    try expectBattleName("B100 53028 PHX-VEL-REM", 100, .{ .team = &phoenix_team, .score = 53028, .result = 1 }, names);
    // An agent with no code and no name has its ID in place of a code.
    const unknown_agent = [_]u32{ 1700, 1561, 1581 };
    try expectBattleName("B01 53028 1700-VEL-REM", 1, .{ .team = &unknown_agent, .score = 53028, .result = 1 }, names);
    // An empty slot (agent 0) is left out.
    const empty_slot = [_]u32{ 1641, 0, 1581 };
    try expectBattleName("B01 53028 PHX-REM", 1, .{ .team = &empty_slot, .score = 53028, .result = 1 }, names);
    const only_empty = [_]u32{ 0, 0, 0 };
    try expectBattleName("B01 53028", 1, .{ .team = &only_empty, .score = 53028, .result = 1 }, names);
}

/// Test helper: a temp `logs` folder with an empty session folder `S` in it.
const Scratch = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    logs: Place,
    session: Place,

    fn start(self: *Scratch) !void {
        self.tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer self.tmp.cleanup();
        self.arena = .init(std.testing.allocator);
        errdefer self.arena.deinit();
        const root = try std.fs.path.join(self.arena.allocator(), &.{ ".zig-cache", "tmp", &self.tmp.sub_path });
        self.logs = .{ .dir = self.tmp.dir, .path = root };
        self.session = try self.sessionFolder("S");
    }

    /// Makes and opens the session folder `name` in `logs`; the caller closes it.
    fn sessionFolder(self: *Scratch, name: []const u8) !Place {
        try self.tmp.dir.createDir(std.testing.io, name, .default_dir);
        return .{
            .dir = try self.tmp.dir.openDir(std.testing.io, name, .{ .iterate = true }),
            .path = try std.fs.path.join(self.arena.allocator(), &.{ self.logs.path, name }),
        };
    }

    fn deinit(self: *Scratch) void {
        self.session.dir.close(std.testing.io);
        self.arena.deinit();
        self.tmp.cleanup();
    }

    /// A filer with the built-in names and the sample server's field numbers.
    fn filer(self: *Scratch, gate: Gate) !Filer {
        const allocator = self.arena.allocator();
        return .{
            .allocator = allocator,
            .io = std.testing.io,
            .names = try names_mod.parse(allocator, names_mod.built_in),
            .fields = battlereport.readFields(battlereport.sample_desc, .{}),
            .gate = gate,
        };
    }
};

/// Test helper: writes (or replaces) `name` in `dir`, modified at `seconds` since 1970.
fn writeAt(dir: std.Io.Dir, name: []const u8, data: []const u8, seconds: i64) !void {
    const io = std.testing.io;
    try dir.writeFile(io, .{ .sub_path = name, .data = data });
    var written = try dir.openFile(io, name, .{ .mode = .read_write });
    defer written.close(io);
    try written.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(@as(i96, seconds) * std.time.ns_per_s) } });
}

/// Test helper: the modified time of `name` in `dir`, in seconds since 1970.
fn modifiedAt(dir: std.Io.Dir, name: []const u8) !i64 {
    return (try dir.statFile(std.testing.io, name, .{})).mtime.toSeconds();
}

/// Test helper: how many entries `dir` has.
fn countEntries(dir: std.Io.Dir) !usize {
    var total: usize = 0;
    var it = dir.iterate();
    while (try it.next(std.testing.io)) |_| total += 1;
    return total;
}

/// Test helper: `gate` says not yet.
fn never(_: ?*anyopaque, _: Pair) bool {
    return false;
}

const closed: Gate = .{ .allowsFn = never };

const loadout_text = "{\"agents\":[1641,1561,1581]}";

test "the gate is asked with the pair's folders" {
    const io = std.testing.io;
    var scratch: Scratch = undefined;
    try scratch.start();
    defer scratch.deinit();
    const allocator = scratch.arena.allocator();
    const report = try battlereport.sampleReportOf(allocator, .{ .score = 53028, .result = 1 });
    try writeAt(scratch.logs.dir, "endbattle_1.pb", report, 1_700_000_000);
    const Asked = struct {
        number: u32 = 0,
        copy: bool = false,
        loose: bool = false,
        fn allows(context: ?*anyopaque, pair: Pair) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.number = pair.number;
            self.copy = if (pair.battle.statFile(std.testing.io, "endbattle_1.pb", .{})) |_| true else |_| false;
            self.loose = if (pair.logs.statFile(std.testing.io, "endbattle_1.pb", .{})) |_| true else |_| false;
            return false;
        }
    };
    var asked: Asked = .{};
    const filer = try scratch.filer(.{ .context = &asked, .allowsFn = Asked.allows });
    try std.testing.expectEqual(Outcome.filed, try filer.file(scratch.logs, scratch.session, 1, true));
    try std.testing.expectEqual(@as(u32, 1), asked.number);
    try std.testing.expect(asked.copy and asked.loose);
    try std.testing.expect(if (scratch.logs.dir.statFile(io, "endbattle_1.pb", .{})) |_| true else |_| false);
}

test "a file the gate adds to the battle folder doesn't change when the folder says the battle ended" {
    const io = std.testing.io;
    var scratch: Scratch = undefined;
    try scratch.start();
    defer scratch.deinit();
    const allocator = scratch.arena.allocator();
    const report = try battlereport.sampleReportOf(allocator, .{ .score = 53028, .result = 1 });
    try writeAt(scratch.logs.dir, "endbattle_1.pb", report, 1_700_000_000);
    const Bringing = struct {
        fn allows(_: ?*anyopaque, pair: Pair) bool {
            pair.battle.writeFile(std.testing.io, .{ .sub_path = "combat-log.json", .data = "{}" }) catch return false;
            return true;
        }
    };
    const filer = try scratch.filer(.{ .allowsFn = Bringing.allows });
    try std.testing.expectEqual(Outcome.filed, try filer.file(scratch.logs, scratch.session, 1, true));
    var folder = try scratch.session.dir.openDir(io, "B01 53028 PHX-VEL-REM", .{});
    defer folder.close(io);
    try std.testing.expectEqualStrings("{}", try folder.readFileAlloc(io, "combat-log.json", allocator, .unlimited));
    try std.testing.expectEqual(@as(i64, 1_700_000_000), (try folder.stat(io)).mtime.toSeconds());
}

test "a battle is copied into its folder, compared, timed, and its originals removed" {
    const io = std.testing.io;
    var scratch: Scratch = undefined;
    try scratch.start();
    defer scratch.deinit();
    const allocator = scratch.arena.allocator();
    const report = try battlereport.sampleReportOf(allocator, .{ .score = 53028, .result = 1 });
    try writeAt(scratch.logs.dir, "endbattle_1.pb", report, 1_700_000_000);
    try writeAt(scratch.logs.dir, "endbattle_1_loadout.json", loadout_text, 1_700_000_000);
    const filer = try scratch.filer(.open);
    try std.testing.expectEqualSlices(u32, &.{1}, try looseBattles(allocator, io, scratch.logs.dir));

    try std.testing.expectEqual(Outcome.filed, try filer.file(scratch.logs, scratch.session, 1, true));

    var folder = try scratch.session.dir.openDir(io, "B01 53028 PHX-VEL-REM", .{});
    defer folder.close(io);
    try std.testing.expectEqualStrings(report, try folder.readFileAlloc(io, "endbattle_1.pb", allocator, .unlimited));
    try std.testing.expectEqualStrings(loadout_text, try folder.readFileAlloc(io, "endbattle_1_loadout.json", allocator, .unlimited));
    try std.testing.expectEqual(@as(i64, 1_700_000_000), try modifiedAt(folder, "endbattle_1.pb"));
    try std.testing.expectEqual(@as(i64, 1_700_000_000), try modifiedAt(folder, "endbattle_1_loadout.json"));
    try std.testing.expectEqual(@as(i64, 1_700_000_000), (try folder.stat(io)).mtime.toSeconds());
    // The originals are gone, and nothing else was made.
    try std.testing.expectError(error.FileNotFound, scratch.logs.dir.statFile(io, "endbattle_1.pb", .{}));
    try std.testing.expectError(error.FileNotFound, scratch.logs.dir.statFile(io, "endbattle_1_loadout.json", .{}));
    try std.testing.expectEqual(@as(usize, 1), try countEntries(scratch.session.dir));

    try std.testing.expectEqual(Outcome.nothing, try filer.file(scratch.logs, scratch.session, 1, true));
    try std.testing.expectEqual(@as(usize, 0), (try looseBattles(allocator, io, scratch.logs.dir)).len);
}

test "a gate that says not yet keeps the originals but files the copies" {
    const io = std.testing.io;
    var scratch: Scratch = undefined;
    try scratch.start();
    defer scratch.deinit();
    const allocator = scratch.arena.allocator();
    const report = try battlereport.sampleReportOf(allocator, .{ .score = 53028, .result = 1 });
    try writeAt(scratch.logs.dir, "endbattle_1.pb", report, 1_700_000_000);
    try writeAt(scratch.logs.dir, "endbattle_1_loadout.json", loadout_text, 1_700_000_000);
    const waiting = try scratch.filer(closed);
    const filer = try scratch.filer(.open);

    try std.testing.expectEqual(Outcome.filed, try waiting.file(scratch.logs, scratch.session, 1, true));
    var folder = try scratch.session.dir.openDir(io, "B01 53028 PHX-VEL-REM", .{});
    defer folder.close(io);
    _ = try folder.statFile(io, "endbattle_1.pb", .{});
    _ = try folder.statFile(io, "endbattle_1_loadout.json", .{});
    _ = try scratch.logs.dir.statFile(io, "endbattle_1.pb", .{});
    _ = try scratch.logs.dir.statFile(io, "endbattle_1_loadout.json", .{});
    try std.testing.expectEqualStrings("S", (try waiting.filedIn(scratch.logs.dir, 1)).?);

    // A loadout that has changed since isn't the copy any more. Nothing is replaced, nothing
    // deleted, and the folder holding the other one is named.
    try writeAt(scratch.logs.dir, "endbattle_1_loadout.json", "{\"agents\":[]}", 1_700_000_100);
    try std.testing.expectEqualDeep(Outcome{ .clash = .{ .folder = "B01 53028 PHX-VEL-REM", .file = "endbattle_1_loadout.json" } }, try filer.file(scratch.logs, scratch.session, 1, true));
    try std.testing.expectEqualStrings(loadout_text, try folder.readFileAlloc(io, "endbattle_1_loadout.json", allocator, .unlimited));
    try std.testing.expectEqualStrings("{\"agents\":[]}", try scratch.logs.dir.readFileAlloc(io, "endbattle_1_loadout.json", allocator, .unlimited));
    _ = try scratch.logs.dir.statFile(io, "endbattle_1.pb", .{});
    // The battle is still filed there: its report's copy is.
    try std.testing.expectEqualStrings("S", (try filer.filedIn(scratch.logs.dir, 1)).?);

    // Back to the copied one, the open gate lets the originals go, in the same folder.
    try writeAt(scratch.logs.dir, "endbattle_1_loadout.json", loadout_text, 1_700_000_000);
    try std.testing.expectEqual(Outcome.filed, try filer.file(scratch.logs, scratch.session, 1, true));
    try std.testing.expectError(error.FileNotFound, scratch.logs.dir.statFile(io, "endbattle_1.pb", .{}));
    try std.testing.expectError(error.FileNotFound, scratch.logs.dir.statFile(io, "endbattle_1_loadout.json", .{}));
    try std.testing.expectEqual(@as(usize, 1), try countEntries(scratch.session.dir));

    // The gate is only for the loose files directly in data\logs, not for older folders.
    try writeAt(scratch.logs.dir, "endbattle_2.pb", try battlereport.sampleReportOf(allocator, .{ .score = 2038, .result = 2 }), 1_700_000_000);
    try std.testing.expectEqual(Outcome.filed, try waiting.file(scratch.logs, scratch.session, 2, false));
    try std.testing.expectError(error.FileNotFound, scratch.logs.dir.statFile(io, "endbattle_2.pb", .{}));
}

test "a late loadout joins its battle's folder" {
    const io = std.testing.io;
    var scratch: Scratch = undefined;
    try scratch.start();
    defer scratch.deinit();
    const allocator = scratch.arena.allocator();
    const report = try battlereport.sampleReportOf(allocator, .{ .score = 53028, .result = 1 });
    try writeAt(scratch.logs.dir, "endbattle_1.pb", report, 1_700_000_000);
    const filer = try scratch.filer(.open);
    try std.testing.expectEqual(Outcome.filed, try filer.file(scratch.logs, scratch.session, 1, true));
    try std.testing.expectError(error.FileNotFound, scratch.logs.dir.statFile(io, "endbattle_1.pb", .{}));

    try writeAt(scratch.logs.dir, "endbattle_1_loadout.json", loadout_text, 1_700_000_500);
    try std.testing.expectEqualSlices(u32, &.{1}, try looseBattles(allocator, io, scratch.logs.dir));
    try std.testing.expectEqual(Outcome.filed, try filer.file(scratch.logs, scratch.session, 1, true));
    try std.testing.expectEqual(@as(usize, 1), try countEntries(scratch.session.dir));
    var folder = try scratch.session.dir.openDir(io, "B01 53028 PHX-VEL-REM", .{});
    defer folder.close(io);
    try std.testing.expectEqualStrings(loadout_text, try folder.readFileAlloc(io, "endbattle_1_loadout.json", allocator, .unlimited));
    try std.testing.expectEqual(@as(i64, 1_700_000_500), try modifiedAt(folder, "endbattle_1_loadout.json"));
    // The folder's time stays the report's.
    try std.testing.expectEqual(@as(i64, 1_700_000_000), (try folder.stat(io)).mtime.toSeconds());
    try std.testing.expectError(error.FileNotFound, scratch.logs.dir.statFile(io, "endbattle_1_loadout.json", .{}));

    // A loadout with no report of its own to join gets a folder with no score. Asked again
    // while the gate keeps it loose, it is found in that folder, not filed anew.
    try writeAt(scratch.logs.dir, "endbattle_3_loadout.json", loadout_text, 1_700_000_900);
    const waiting = try scratch.filer(closed);
    try std.testing.expectEqual(Outcome.filed, try waiting.file(scratch.logs, scratch.session, 3, true));
    try std.testing.expectEqual(Outcome.filed, try waiting.file(scratch.logs, scratch.session, 3, true));
    _ = try scratch.logs.dir.statFile(io, "endbattle_3_loadout.json", .{});
    try std.testing.expectEqual(@as(usize, 2), try countEntries(scratch.session.dir));
    try std.testing.expectEqual(Outcome.filed, try filer.file(scratch.logs, scratch.session, 3, true));
    try std.testing.expectEqual(@as(usize, 2), try countEntries(scratch.session.dir));
    var lone = try scratch.session.dir.openDir(io, "B03 ----", .{});
    defer lone.close(io);
    try std.testing.expectEqual(@as(i64, 1_700_000_900), (try lone.stat(io)).mtime.toSeconds());
    _ = try lone.statFile(io, "endbattle_3_loadout.json", .{});
    try std.testing.expectError(error.FileNotFound, scratch.logs.dir.statFile(io, "endbattle_3_loadout.json", .{}));
}

test "an original that can't be deleted yet still counts as filed, and goes at a later try" {
    const io = std.testing.io;
    var scratch: Scratch = undefined;
    try scratch.start();
    defer scratch.deinit();
    const allocator = scratch.arena.allocator();
    const report = try battlereport.sampleReportOf(allocator, .{ .score = 53028, .result = 1 });
    try writeAt(scratch.logs.dir, "endbattle_1.pb", report, 1_700_000_000);
    try writeAt(scratch.logs.dir, "endbattle_1_loadout.json", loadout_text, 1_700_000_000);
    const filer = try scratch.filer(.open);
    {
        // Another program has the report open: it lets others read it, but not delete it.
        const held = try testing.holdUndeletable(allocator, try std.fs.path.join(allocator, &.{ scratch.logs.path, "endbattle_1.pb" }));
        defer testing.release(held);
        try std.testing.expectEqual(Outcome.filed, try filer.file(scratch.logs, scratch.session, 1, true));
        // The copies are in place; the report stays loose, as when the gate says not yet.
        var folder = try scratch.session.dir.openDir(io, "B01 53028 PHX-VEL-REM", .{});
        defer folder.close(io);
        try std.testing.expectEqualStrings(report, try folder.readFileAlloc(io, "endbattle_1.pb", allocator, .unlimited));
        try std.testing.expectEqualStrings(loadout_text, try folder.readFileAlloc(io, "endbattle_1_loadout.json", allocator, .unlimited));
        _ = try scratch.logs.dir.statFile(io, "endbattle_1.pb", .{});
        try std.testing.expectError(error.FileNotFound, scratch.logs.dir.statFile(io, "endbattle_1_loadout.json", .{}));
        try std.testing.expectEqualStrings("S", (try filer.filedIn(scratch.logs.dir, 1)).?);
    }
    // Let go of, it goes at the next try, and the battle keeps its one folder.
    try std.testing.expectEqual(Outcome.filed, try filer.file(scratch.logs, scratch.session, 1, true));
    try std.testing.expectError(error.FileNotFound, scratch.logs.dir.statFile(io, "endbattle_1.pb", .{}));
    try std.testing.expectEqual(@as(usize, 1), try countEntries(scratch.session.dir));

    // A loadout that can't be deleted keeps its report loose beside it too.
    try writeAt(scratch.logs.dir, "endbattle_2.pb", report, 1_700_000_100);
    try writeAt(scratch.logs.dir, "endbattle_2_loadout.json", loadout_text, 1_700_000_100);
    {
        const held = try testing.holdUndeletable(allocator, try std.fs.path.join(allocator, &.{ scratch.logs.path, "endbattle_2_loadout.json" }));
        defer testing.release(held);
        try std.testing.expectEqual(Outcome.filed, try filer.file(scratch.logs, scratch.session, 2, true));
        _ = try scratch.logs.dir.statFile(io, "endbattle_2.pb", .{});
        _ = try scratch.logs.dir.statFile(io, "endbattle_2_loadout.json", .{});
        _ = try scratch.session.dir.statFile(io, "B02 53028 PHX-VEL-REM/endbattle_2_loadout.json", .{});
    }
    try std.testing.expectEqual(Outcome.filed, try filer.file(scratch.logs, scratch.session, 2, true));
    try std.testing.expectEqual(@as(usize, 0), (try looseBattles(allocator, io, scratch.logs.dir)).len);
    try std.testing.expectEqual(@as(usize, 2), try countEntries(scratch.session.dir));
}

test "a battle folder left empty is used again, never one holding another battle's file" {
    const io = std.testing.io;
    var scratch: Scratch = undefined;
    try scratch.start();
    defer scratch.deinit();
    const allocator = scratch.arena.allocator();
    const filer = try scratch.filer(.open);
    const report = try battlereport.sampleReportOf(allocator, .{ .score = 53028, .result = 1 });
    // ZZZPSTools was stopped between making battle 1's folder and copying into it.
    try scratch.session.dir.createDir(io, "B01 53028 PHX-VEL-REM", .default_dir);
    try writeAt(scratch.logs.dir, "endbattle_1.pb", report, 1_700_000_000);
    try writeAt(scratch.logs.dir, "endbattle_1_loadout.json", loadout_text, 1_700_000_000);
    try std.testing.expectEqual(Outcome.filed, try filer.file(scratch.logs, scratch.session, 1, true));
    try std.testing.expectEqual(@as(usize, 1), try countEntries(scratch.session.dir));
    var folder = try scratch.session.dir.openDir(io, "B01 53028 PHX-VEL-REM", .{});
    defer folder.close(io);
    try std.testing.expectEqualStrings(report, try folder.readFileAlloc(io, "endbattle_1.pb", allocator, .unlimited));
    try std.testing.expectEqualStrings(loadout_text, try folder.readFileAlloc(io, "endbattle_1_loadout.json", allocator, .unlimited));
    try std.testing.expectEqual(@as(i64, 1_700_000_000), (try folder.stat(io)).mtime.toSeconds());
    try std.testing.expectEqual(@as(usize, 0), (try looseBattles(allocator, io, scratch.logs.dir)).len);

    // A folder of that number holding another report isn't used: the battle gets its own.
    const other = try battlereport.sampleReportOf(allocator, .{ .score = 2038, .result = 2 });
    try writeAt(scratch.logs.dir, "endbattle_1.pb", other, 1_700_000_100);
    try std.testing.expectEqual(Outcome.filed, try filer.file(scratch.logs, scratch.session, 1, true));
    try std.testing.expectEqual(@as(usize, 2), try countEntries(scratch.session.dir));
    try std.testing.expectEqualStrings(report, try folder.readFileAlloc(io, "endbattle_1.pb", allocator, .unlimited));
    try std.testing.expectEqualStrings(other, try scratch.session.dir.readFileAlloc(io, "B01 2038 PHX-VEL-REM/endbattle_1.pb", allocator, .unlimited));

    // Nor is one holding only a different loadout: the two would end up in one folder.
    try scratch.session.dir.createDir(io, "B02 ----", .default_dir);
    try writeAt(scratch.session.dir, "B02 ----/endbattle_2_loadout.json", "{\"agents\":[]}", 1_700_000_000);
    try writeAt(scratch.logs.dir, "endbattle_2.pb", other, 1_700_000_200);
    try writeAt(scratch.logs.dir, "endbattle_2_loadout.json", loadout_text, 1_700_000_200);
    try std.testing.expectEqual(Outcome.filed, try filer.file(scratch.logs, scratch.session, 2, true));
    try std.testing.expectEqualStrings(loadout_text, try scratch.session.dir.readFileAlloc(io, "B02 2038 PHX-VEL-REM/endbattle_2_loadout.json", allocator, .unlimited));
    try std.testing.expectEqualStrings("{\"agents\":[]}", try scratch.session.dir.readFileAlloc(io, "B02 ----/endbattle_2_loadout.json", allocator, .unlimited));
    try std.testing.expectError(error.FileNotFound, scratch.session.dir.statFile(io, "B02 ----/endbattle_2.pb", .{}));
}

test "a report that can't be read is still filed, as B01 ----" {
    const io = std.testing.io;
    var scratch: Scratch = undefined;
    try scratch.start();
    defer scratch.deinit();
    const allocator = scratch.arena.allocator();
    const filer = try scratch.filer(.open);

    const broken = [_]u8{ 0x4a, 0x05, 0x01 };
    try writeAt(scratch.logs.dir, "endbattle_1.pb", &broken, 1_700_000_000);
    try std.testing.expectEqual(Outcome.filed, try filer.file(scratch.logs, scratch.session, 1, true));
    var folder = try scratch.session.dir.openDir(io, "B01 ----", .{});
    defer folder.close(io);
    try std.testing.expectEqualSlices(u8, &broken, try folder.readFileAlloc(io, "endbattle_1.pb", allocator, .unlimited));
    try std.testing.expectError(error.FileNotFound, scratch.logs.dir.statFile(io, "endbattle_1.pb", .{}));

    // A different report of the same name gets the next free name, and the first is left alone.
    const other = [_]u8{ 0x4a, 0x05, 0x02 };
    try writeAt(scratch.logs.dir, "endbattle_1.pb", &other, 1_700_000_000);
    try std.testing.expectEqual(Outcome.filed, try filer.file(scratch.logs, scratch.session, 1, true));
    var second = try scratch.session.dir.openDir(io, "B01 ---- (2)", .{});
    defer second.close(io);
    try std.testing.expectEqualSlices(u8, &other, try second.readFileAlloc(io, "endbattle_1.pb", allocator, .unlimited));
    try std.testing.expectEqualSlices(u8, &broken, try folder.readFileAlloc(io, "endbattle_1.pb", allocator, .unlimited));

    // Without the server's field numbers every report is unreadable.
    var unknown = try scratch.filer(.open);
    unknown.fields = null;
    var other_session = try scratch.sessionFolder("U");
    defer other_session.dir.close(io);
    try writeAt(scratch.logs.dir, "endbattle_1.pb", try battlereport.sampleReportOf(allocator, .{ .score = 53028, .result = 1 }), 1_700_000_000);
    try std.testing.expectEqual(Outcome.filed, try unknown.file(scratch.logs, other_session, 1, true));
    _ = try other_session.dir.statFile(io, "B01 ----/endbattle_1.pb", .{});
    try std.testing.expectError(error.FileNotFound, scratch.logs.dir.statFile(io, "endbattle_1.pb", .{}));
}

test "an identical copy is found in any session folder" {
    const io = std.testing.io;
    var scratch: Scratch = undefined;
    try scratch.start();
    defer scratch.deinit();
    const allocator = scratch.arena.allocator();
    const filer = try scratch.filer(.open);
    const report = try battlereport.sampleReportOf(allocator, .{ .score = 53028, .result = 1 });
    try writeAt(scratch.logs.dir, "endbattle_1.pb", report, 1_700_000_000);
    try writeAt(scratch.logs.dir, "endbattle_1_loadout.json", loadout_text, 1_700_000_000);
    try std.testing.expect(try filer.filedIn(scratch.logs.dir, 1) == null);
    try std.testing.expect(try filer.filedIn(scratch.logs.dir, 2) == null);

    var other = try scratch.sessionFolder("T");
    defer other.dir.close(io);
    try other.dir.createDir(io, "B01 53028 PHX-VEL-REM", .default_dir);
    try other.dir.writeFile(io, .{ .sub_path = "B01 53028 PHX-VEL-REM/endbattle_1.pb", .data = report });
    // Only the report is there: the report's copy is what counts. Its loadout joins it when
    // it's filed.
    try std.testing.expectEqualStrings("T", (try filer.filedIn(scratch.logs.dir, 1)).?);
    try other.dir.writeFile(io, .{ .sub_path = "B01 53028 PHX-VEL-REM/endbattle_1_loadout.json", .data = loadout_text });
    try std.testing.expectEqualStrings("T", (try filer.filedIn(scratch.logs.dir, 1)).?);

    // A copy of another report isn't it.
    try other.dir.writeFile(io, .{ .sub_path = "B01 53028 PHX-VEL-REM/endbattle_1.pb", .data = "another" });
    try std.testing.expect(try filer.filedIn(scratch.logs.dir, 1) == null);
    try other.dir.writeFile(io, .{ .sub_path = "B01 53028 PHX-VEL-REM/endbattle_1.pb", .data = report });
    try std.testing.expectEqualStrings("T", (try filer.filedIn(scratch.logs.dir, 1)).?);

    // With only a loose report, the report's copy is enough. Another battle's folder isn't a copy.
    try scratch.logs.dir.deleteFile(io, "endbattle_1_loadout.json");
    try other.dir.deleteFile(io, "B01 53028 PHX-VEL-REM/endbattle_1_loadout.json");
    try std.testing.expectEqualStrings("T", (try filer.filedIn(scratch.logs.dir, 1)).?);
    try writeAt(scratch.logs.dir, "endbattle_10.pb", report, 1_700_000_000);
    try std.testing.expect(try filer.filedIn(scratch.logs.dir, 10) == null);

    // Held in two session folders, the later name is answered.
    try scratch.session.dir.createDir(io, "B01 53028 PHX-VEL-REM", .default_dir);
    try scratch.session.dir.writeFile(io, .{ .sub_path = "B01 53028 PHX-VEL-REM/endbattle_1.pb", .data = report });
    try std.testing.expectEqualStrings("T", (try filer.filedIn(scratch.logs.dir, 1)).?);
    // A copy that can't be read is passed over, not a failure.
    {
        var held = try other.dir.openFile(io, "B01 53028 PHX-VEL-REM/endbattle_1.pb", .{ .lock = .exclusive });
        defer held.close(io);
        try std.testing.expectEqualStrings("S", (try filer.filedIn(scratch.logs.dir, 1)).?);
    }

    // With no report loose, a lone loadout's copy is what counts.
    try scratch.logs.dir.deleteFile(io, "endbattle_1.pb");
    try writeAt(scratch.logs.dir, "endbattle_1_loadout.json", loadout_text, 1_700_000_000);
    try std.testing.expect(try filer.filedIn(scratch.logs.dir, 1) == null);
    try other.dir.writeFile(io, .{ .sub_path = "B01 53028 PHX-VEL-REM/endbattle_1_loadout.json", .data = loadout_text });
    try std.testing.expectEqualStrings("T", (try filer.filedIn(scratch.logs.dir, 1)).?);
}

test "the older flat folders are filed once, keeping their names" {
    const io = std.testing.io;
    var scratch: Scratch = undefined;
    try scratch.start();
    defer scratch.deinit();
    const allocator = scratch.arena.allocator();
    // Not gated: a gate that says not yet changes nothing here.
    const filer = try scratch.filer(closed);
    const first = try battlereport.sampleReportOf(allocator, .{ .score = 42055, .result = 1 });
    const second = try battlereport.sampleReportOf(allocator, .{ .score = 13680, .result = 3 });
    // As earlier versions of ZZZPSTools left a session: its battle logs directly in its folder,
    // here with battle 1's copy already made by a run that stopped part-way.
    var older = try scratch.sessionFolder("2026-10-17_21-52-33");
    defer older.dir.close(io);
    try writeAt(older.dir, "endbattle_1.pb", first, 1_792_000_000);
    try writeAt(older.dir, "endbattle_1_loadout.json", loadout_text, 1_792_000_000);
    try writeAt(older.dir, "endbattle_2.pb", second, 1_792_000_300);
    try writeAt(older.dir, "endbattle_2_loadout.json", loadout_text, 1_792_000_300);
    try writeAt(older.dir, "notes.txt", "mine", 1_792_000_000);
    try older.dir.createDir(io, "B01 42055 PHX-VEL-REM", .default_dir);
    try writeAt(older.dir, "B01 42055 PHX-VEL-REM/endbattle_1.pb", first, 1_792_000_000);
    // Already filed.
    var filed = try scratch.sessionFolder("2026-10-21_17-30-52");
    defer filed.dir.close(io);
    try filed.dir.createDir(io, "B01 53028 PHX-VEL-REM", .default_dir);
    try writeAt(filed.dir, "B01 53028 PHX-VEL-REM/endbattle_1.pb", first, 1_792_100_000);
    // A folder that isn't named like a session is left alone.
    try writeAt(scratch.session.dir, "endbattle_1.pb", first, 1_792_000_000);

    const once = try fileOlderFolders(filer, scratch.logs);
    try std.testing.expectEqual(@as(usize, 2), once.battles);
    try std.testing.expectEqual(@as(usize, 1), once.sessions);
    try std.testing.expectEqual(@as(usize, 0), once.problems.len);
    try std.testing.expectEqual(@as(usize, 0), (try looseBattles(allocator, io, older.dir)).len);
    _ = try older.dir.statFile(io, "notes.txt", .{});
    try std.testing.expectEqual(@as(usize, 3), try countEntries(older.dir));
    try std.testing.expectEqualStrings(loadout_text, try older.dir.readFileAlloc(io, "B01 42055 PHX-VEL-REM/endbattle_1_loadout.json", allocator, .unlimited));
    var unfinished = try older.dir.openDir(io, "B02 13680 PHX-VEL-REM (unfinished)", .{});
    defer unfinished.close(io);
    try std.testing.expectEqualStrings(second, try unfinished.readFileAlloc(io, "endbattle_2.pb", allocator, .unlimited));
    try std.testing.expectEqual(@as(i64, 1_792_000_300), (try unfinished.stat(io)).mtime.toSeconds());
    // The session folder still shows when its last battle ended, not when it was filed.
    try std.testing.expectEqual(@as(i64, 1_792_000_300), (try older.dir.stat(io)).mtime.toSeconds());
    try std.testing.expectEqual(@as(usize, 1), try countEntries(filed.dir));
    _ = try scratch.session.dir.statFile(io, "endbattle_1.pb", .{});

    const twice = try fileOlderFolders(filer, scratch.logs);
    try std.testing.expectEqual(@as(usize, 0), twice.battles);
    try std.testing.expectEqual(@as(usize, 0), twice.sessions);

    // A report from an older game version, its fight_result at another field, is named all the same.
    try writeAt(older.dir, "endbattle_3.pb", try battlereport.sampleReportOf(allocator, .{ .score = 2038, .result = 2, .fight_result = 12 }), 1_792_000_600);
    const later = try fileOlderFolders(filer, scratch.logs);
    try std.testing.expectEqual(@as(usize, 1), later.battles);
    _ = try older.dir.statFile(io, "B03 2038 PHX-VEL-REM/endbattle_3.pb", .{});
    try std.testing.expectEqual(@as(i64, 1_792_000_600), (try older.dir.stat(io)).mtime.toSeconds());

    // A folder whose battle can't be read is noted, the others are still filed, and it's done
    // the next time.
    var busy = try scratch.sessionFolder("2026-10-18_10-00-00");
    defer busy.dir.close(io);
    try writeAt(busy.dir, "endbattle_1.pb", first, 1_792_050_000);
    try writeAt(older.dir, "endbattle_4.pb", first, 1_792_000_900);
    {
        var held = try busy.dir.openFile(io, "endbattle_1.pb", .{ .lock = .exclusive });
        defer held.close(io);
        const blocked = try fileOlderFolders(filer, scratch.logs);
        try std.testing.expectEqual(@as(usize, 1), blocked.battles);
        try std.testing.expectEqual(@as(usize, 1), blocked.problems.len);
        try std.testing.expectEqualStrings("2026-10-18_10-00-00", blocked.problems[0]);
    }
    _ = try busy.dir.statFile(io, "endbattle_1.pb", .{});
    const freed = try fileOlderFolders(filer, scratch.logs);
    try std.testing.expectEqual(@as(usize, 1), freed.battles);
    try std.testing.expectEqual(@as(usize, 0), freed.problems.len);
    _ = try busy.dir.statFile(io, "B01 42055 PHX-VEL-REM/endbattle_1.pb", .{});
    try std.testing.expectEqual(@as(i64, 1_792_050_000), (try busy.dir.stat(io)).mtime.toSeconds());
    try std.testing.expectEqual(@as(i64, 1_792_000_900), (try older.dir.stat(io)).mtime.toSeconds());
}

/// Test helper: what filing battle `number` leaves behind: its loose files gone, and it done.
fn markFiled(tracker: *Tracker, dir: std.Io.Dir, number: u32) !void {
    var report_buffer: [48]u8 = undefined;
    var loadout_buffer: [48]u8 = undefined;
    for ([_][]const u8{ reportName(&report_buffer, number), loadoutName(&loadout_buffer, number) }) |name| {
        dir.deleteFile(std.testing.io, name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }
    try tracker.done.put(tracker.allocator, number, {});
}

test "the tracker files settled battles, ignores what was there before, and takes everything at the last look" {
    const io = std.testing.io;
    var scratch: Scratch = undefined;
    try scratch.start();
    defer scratch.deinit();
    const allocator = scratch.arena.allocator();
    const logs = scratch.logs.dir;
    // Left loose by an earlier session (the gate kept it): not this session's.
    try writeAt(logs, "endbattle_9.pb", "earlier", 1_700_000_000);
    var tracker = try Tracker.init(allocator, io, logs);
    try std.testing.expectEqual(@as(usize, 0), (try tracker.due(allocator, io, logs, false)).len);
    try std.testing.expectEqual(@as(usize, 0), (try tracker.due(allocator, io, logs, true)).len);
    try std.testing.expect(!tracker.hasReport(io, logs, 9));

    // A battle with its loadout is due once both have settled: the same size and modified time
    // at two looks in a row.
    try writeAt(logs, "endbattle_1.pb", "one", 1_700_000_100);
    try writeAt(logs, "endbattle_1_loadout.json", loadout_text, 1_700_000_100);
    try std.testing.expectEqual(@as(usize, 0), (try tracker.due(allocator, io, logs, false)).len);
    try std.testing.expectEqualSlices(u32, &.{1}, try tracker.due(allocator, io, logs, false));
    try std.testing.expect(tracker.hasReport(io, logs, 1));
    try markFiled(&tracker, logs, 1);

    // One isn't kept waiting for a battle before it that isn't there.
    try writeAt(logs, "endbattle_3.pb", "three", 1_700_000_300);
    try writeAt(logs, "endbattle_3_loadout.json", loadout_text, 1_700_000_300);
    try std.testing.expectEqual(@as(usize, 0), (try tracker.due(allocator, io, logs, false)).len);
    try std.testing.expectEqualSlices(u32, &.{3}, try tracker.due(allocator, io, logs, false));
    try markFiled(&tracker, logs, 3);

    // A report alone is due once it has settled with no loadout beside it.
    try writeAt(logs, "endbattle_2.pb", "two", 1_700_000_200);
    try std.testing.expectEqual(@as(usize, 0), (try tracker.due(allocator, io, logs, false)).len);
    try std.testing.expectEqualSlices(u32, &.{2}, try tracker.due(allocator, io, logs, false));
    try markFiled(&tracker, logs, 2);

    // A loadout that arrives after its battle was filed is due again once it has settled. One
    // the server has made but not written yet (empty) never settles while the servers run.
    try writeAt(logs, "endbattle_1_loadout.json", "", 1_700_000_400);
    try std.testing.expectEqual(@as(usize, 0), (try tracker.due(allocator, io, logs, false)).len);
    try std.testing.expectEqual(@as(usize, 0), (try tracker.due(allocator, io, logs, false)).len);
    try writeAt(logs, "endbattle_1_loadout.json", loadout_text, 1_700_000_400);
    try std.testing.expectEqual(@as(usize, 0), (try tracker.due(allocator, io, logs, false)).len);
    try std.testing.expectEqualSlices(u32, &.{1}, try tracker.due(allocator, io, logs, false));
    try std.testing.expect(!tracker.hasReport(io, logs, 1));
    try markFiled(&tracker, logs, 1);

    // A report still being written, its size or its time changing between looks, isn't due
    // until it stops changing.
    try writeAt(logs, "endbattle_6.pb", "si", 1_700_000_600);
    try std.testing.expectEqual(@as(usize, 0), (try tracker.due(allocator, io, logs, false)).len);
    try writeAt(logs, "endbattle_6.pb", "six", 1_700_000_600);
    try std.testing.expectEqual(@as(usize, 0), (try tracker.due(allocator, io, logs, false)).len);
    try writeAt(logs, "endbattle_6.pb", "six", 1_700_000_601);
    try std.testing.expectEqual(@as(usize, 0), (try tracker.due(allocator, io, logs, false)).len);
    try std.testing.expectEqualSlices(u32, &.{6}, try tracker.due(allocator, io, logs, false));
    try markFiled(&tracker, logs, 6);

    // A lone loadout of a battle not filed waits for the last look; so does nothing else. The
    // servers have stopped by then, so every loose file is final, settled or not, empty or not.
    try writeAt(logs, "endbattle_5_loadout.json", loadout_text, 1_700_000_500);
    try std.testing.expectEqual(@as(usize, 0), (try tracker.due(allocator, io, logs, false)).len);
    try std.testing.expectEqual(@as(usize, 0), (try tracker.due(allocator, io, logs, false)).len);
    try writeAt(logs, "endbattle_4.pb", "four", 1_700_000_600);
    try writeAt(logs, "endbattle_4_loadout.json", "", 1_700_000_600);
    try std.testing.expectEqualSlices(u32, &.{ 4, 5 }, try tracker.due(allocator, io, logs, true));

    // Written again, the earlier session's report is this session's.
    try writeAt(logs, "endbattle_9.pb", "nine", 1_700_000_900);
    try std.testing.expect(tracker.hasReport(io, logs, 9));
    try std.testing.expectEqualSlices(u32, &.{ 4, 5, 9 }, try tracker.due(allocator, io, logs, true));
}
