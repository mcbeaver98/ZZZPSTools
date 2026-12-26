//! The private combat logger: a custom `thaumiel.dll` that records every hit of a battle and
//! writes its own files into `<game folder>\Combat Logs\` (combat-logger spec). ZZZPSTools
//! keeps one the player chose to keep, tells it where the battle logs are, and keeps the loose
//! battle logs until it's done with them.

const std = @import("std");
const battlelogs = @import("battlelogs.zig");
const game_mod = @import("game.zig");
const node_mod = @import("node.zig");
const layout_mod = @import("layout.zig");
const sourcetable = @import("sourcetable.zig");
const state_mod = @import("state.zig");
const system_mod = @import("system.zig");
const win = @import("win.zig");
const words = @import("words.zig");
const Events = @import("events.zig").Events;
const swap = @import("swap.zig");

/// The exports that make a `thaumiel.dll` a combat logger: a battle's start and end.
const logger_exports = [_][]const u8{ "capture_battle_awake", "capture_battle_destroy" };

/// Whether `bytes` is a Windows DLL whose export table names every one of `logger_exports`.
/// Anything that can't be read as one is no logger.
pub fn exportsLogger(bytes: []const u8) bool {
    const pe = Pe.read(bytes) catch return false;
    var found: [logger_exports.len]bool = @splat(false);
    var i: u32 = 0;
    while (i < pe.name_count) : (i += 1) {
        const name = pe.exportName(i) catch return false;
        for (logger_exports, &found) |wanted, *seen| {
            if (std.mem.eql(u8, name, wanted)) seen.* = true;
        }
    }
    return std.mem.allEqual(bool, &found, true);
}

/// Just enough of a Windows PE file to list its export names. Every offset is checked, so a
/// file that isn't one is `error.NotPe`, never a panic.
const Pe = struct {
    bytes: []const u8,
    sections: usize,
    section_count: u16,
    name_count: u32,
    /// The file offset of the export table's list of name addresses.
    names: usize,

    fn read(bytes: []const u8) !Pe {
        if (bytes.len < 0x40 or !std.mem.eql(u8, bytes[0..2], "MZ")) return error.NotPe;
        const pe: usize = try u32At(bytes, 0x3C);
        if (!std.mem.eql(u8, try slice(bytes, pe, 4), "PE\x00\x00")) return error.NotPe;
        const section_count = try u16At(bytes, pe + 6);
        const opt = pe + 24;
        const opt_size = try u16At(bytes, opt - 4);
        const directories: usize, const count_at: usize = switch (try u16At(bytes, opt)) {
            0x10B => .{ opt + 96, opt + 92 },
            0x20B => .{ opt + 112, opt + 108 },
            else => return error.NotPe,
        };
        if (try u32At(bytes, count_at) < 1) return error.NotPe;
        const export_rva = try u32At(bytes, directories);
        if (export_rva == 0) return error.NotPe;
        var self: Pe = .{ .bytes = bytes, .sections = opt + opt_size, .section_count = section_count, .name_count = 0, .names = 0 };
        const table = try self.offset(export_rva);
        self.name_count = try u32At(bytes, table + 24);
        self.names = try self.offset(try u32At(bytes, table + 32));
        return self;
    }

    /// The file offset of the address `rva`, from the section that holds it.
    fn offset(self: Pe, rva: u32) !usize {
        var i: usize = 0;
        while (i < self.section_count) : (i += 1) {
            const header = self.sections + 40 * i;
            const size = @max(try u32At(self.bytes, header + 8), try u32At(self.bytes, header + 16));
            const start = try u32At(self.bytes, header + 12);
            if (rva >= start and rva - start < size) {
                return @as(usize, try u32At(self.bytes, header + 20)) + (rva - start);
            }
        }
        return error.NotPe;
    }

    /// Export name `i`, up to its NUL.
    fn exportName(self: Pe, i: u32) ![]const u8 {
        const at = try self.offset(try u32At(self.bytes, self.names + 4 * @as(usize, i)));
        if (at >= self.bytes.len) return error.NotPe;
        const end = std.mem.indexOfScalarPos(u8, self.bytes, at, 0) orelse return error.NotPe;
        return self.bytes[at..end];
    }

    fn slice(bytes: []const u8, at: usize, len: usize) ![]const u8 {
        if (at > bytes.len or bytes.len - at < len) return error.NotPe;
        return bytes[at..][0..len];
    }

    fn u16At(bytes: []const u8, at: usize) !u16 {
        return std.mem.readInt(u16, (try slice(bytes, at, 2))[0..2], .little);
    }

    fn u32At(bytes: []const u8, at: usize) !u32 {
        return std.mem.readInt(u32, (try slice(bytes, at, 4))[0..4], .little);
    }
};

/// Whether the file at `path` is a combat logger. A file that can't be read is no logger.
pub fn isLogger(allocator: std.mem.Allocator, io: std.Io, path: []const u8) bool {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024)) catch return false;
    defer allocator.free(bytes);
    return exportsLogger(bytes);
}

/// The game version a logger names in `bytes`: the text after `Validated `, once (complete-logger
/// spec 3.3). It names older versions elsewhere, for re-exporting old battles, and those don't
/// count. Null when it names none, or more than one.
pub fn namedVersion(bytes: []const u8) ?[]const u8 {
    const marker = "Validated ";
    var found: ?[]const u8 = null;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, bytes, at, marker)) |start| {
        const from = start + marker.len;
        var end = from;
        while (end < bytes.len and (std.ascii.isAlphanumeric(bytes[end]) or bytes[end] == '.')) end += 1;
        at = end;
        if (end == from) continue;
        const named = bytes[from..end];
        if (found) |known| {
            if (!std.mem.eql(u8, known, named)) return null;
        } else found = named;
    }
    return found;
}

/// The game version named by the logger file at `path`. Null when it can't be read or names none.
pub fn versionOf(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ?[]const u8 {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024)) catch return null;
    defer allocator.free(bytes);
    const named = namedVersion(bytes) orelse return null;
    return allocator.dupe(u8, named) catch null;
}

/// Whether a logger naming `named` should work with the game `game_version`, which may be ""
/// when it can't be told. `refused` is the game version the logger's status file said it wasn't
/// made for (complete-logger spec 3.3).
pub fn fits(named: ?[]const u8, game_version: []const u8, refused: []const u8) bool {
    if (game_version.len == 0) return true;
    if (std.mem.eql(u8, refused, game_version)) return false;
    return if (named) |version| std.mem.eql(u8, version, game_version) else true;
}

/// What the logger says about itself in `logger status.txt`.
pub const Status = struct {
    on: bool,
    off_reason: OffReason = .none,
    summaries_on: bool = true,

    pub const OffReason = enum { none, wrong_version, disable_file, other };
};

/// Reads the text of `logger status.txt`. Null when it has no `Combat logger:` verdict yet.
pub fn parseStatus(text: []const u8) ?Status {
    const has = struct {
        fn in(haystack: []const u8, needle: []const u8) bool {
            return std.mem.indexOf(u8, haystack, needle) != null;
        }
    }.in;
    if (has(text, "Combat logger: OFF")) return .{
        .on = false,
        .off_reason = if (has(text, "is not the one this logger was made for"))
            .wrong_version
        else if (has(text, "logger-disable.txt"))
            .disable_file
        else
            .other,
    };
    if (!has(text, "Combat logger: ON")) return null;
    var status: Status = .{ .on = true };
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        const label = "Summaries:";
        if (!std.mem.startsWith(u8, line, label)) continue;
        status.summaries_on = std.mem.startsWith(u8, std.mem.trimStart(u8, line[label.len..], " "), "ON");
    }
    return status;
}

/// What the logger in `game_folder` says about itself, from a `logger status.txt` written at or
/// after `since_unix`. Null when there's none, or it can't be read or has no verdict yet.
pub fn readStatus(allocator: std.mem.Allocator, io: std.Io, game_folder: []const u8, since_unix: i64) ?Status {
    const path = std.fs.path.join(allocator, &.{ game_folder, "Combat Logs", "logger status.txt" }) catch return null;
    defer allocator.free(path);
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    if (stat.mtime.toSeconds() < since_unix) return null;
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024)) catch return null;
    defer allocator.free(text);
    return parseStatus(text);
}

/// Where ZZZPSTools keeps its own copy of the logger, so it can be swapped back in
/// (complete-logger spec 3.1).
pub fn copyPath(allocator: std.mem.Allocator, layout: layout_mod.Layout) ![]const u8 {
    return layout.path(allocator, &.{ "logger", "thaumiel.dll" });
}

/// Replaces ZZZPSTools' copy of the logger with `bytes`, all at once.
pub fn writeCopy(allocator: std.mem.Allocator, io: std.Io, layout: layout_mod.Layout, bytes: []const u8) !void {
    const path = try copyPath(allocator, layout);
    defer allocator.free(path);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    var atomic = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer atomic.deinit(io);
    var buffer: [4096]u8 = undefined;
    var writer = atomic.file.writer(io, &buffer);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
    try swap.replace(io, &atomic);
}

/// ZZZPSTools' copy of the logger. Null when it's missing, can't be read or is no logger.
pub fn readCopy(allocator: std.mem.Allocator, io: std.Io, layout: layout_mod.Layout) ?[]const u8 {
    const path = copyPath(allocator, layout) catch return null;
    defer allocator.free(path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024)) catch return null;
    if (exportsLogger(bytes)) return bytes;
    allocator.free(bytes);
    return null;
}

/// `patch_files` with `sha` as `thaumiel.dll`'s hash, added when it isn't there.
pub fn recorded(allocator: std.mem.Allocator, patch_files: []const state_mod.FileHash, sha: []const u8) ![]state_mod.FileHash {
    var files: std.ArrayList(state_mod.FileHash) = try .initCapacity(allocator, patch_files.len + 1);
    const hash = try allocator.dupe(u8, sha);
    var found = false;
    for (patch_files) |file| {
        const is_dll = std.mem.eql(u8, file.name, "thaumiel.dll");
        found = found or is_dll;
        files.appendAssumeCapacity(if (is_dll) .{ .name = file.name, .sha256 = hash } else file);
    }
    if (!found) files.appendAssumeCapacity(.{ .name = "thaumiel.dll", .sha256 = hash });
    return files.toOwnedSlice(allocator);
}

/// Where the logger looks for its own Node.js first.
pub fn nodeFolder(allocator: std.mem.Allocator, game_folder: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ game_folder, "Combat Logs", ".tools", "node" });
}

/// Whether the logger in `game_folder` can find Node.js, the way it looks: its own tools folder,
/// then PATH. Node.js is only looked for, never run.
pub fn nodeFound(allocator: std.mem.Allocator, io: std.Io, system: system_mod.System, game_folder: []const u8) bool {
    const folder = nodeFolder(allocator, game_folder) catch return false;
    defer allocator.free(folder);
    const own = std.fs.path.join(allocator, &.{ folder, "node.exe" }) catch return false;
    defer allocator.free(own);
    if (std.Io.Dir.cwd().statFile(io, own, .{})) |_| return true else |_| {}
    return system.onPath(allocator, "node.exe");
}

/// Whether the logger in `game_folder` will have Node.js once it's started: it finds it, or a kept
/// one goes back in.
pub fn nodeThere(allocator: std.mem.Allocator, io: std.Io, system: system_mod.System, layout: layout_mod.Layout, game_folder: []const u8) !bool {
    return nodeFound(allocator, io, system, game_folder) or try node_mod.kept(allocator, io, layout) != null;
}

/// The logger's whole state as data, for `status`, `verify` and the GUI (complete-logger spec 3.11).
pub const Report = struct {
    kind: Kind,
    /// The version the logger names: the one in the game folder, else the copy.
    named: ?[]const u8 = null,
    /// Whether it should work with the game.
    fits: bool = true,
    /// Whether it can find Node.js, or has one kept that the next start puts back. Looked for only
    /// when it's on, or part of the patch.
    node: bool = true,
    /// Whether ZZZPSTools has a usable copy.
    has_copy: bool = false,

    pub const Kind = enum {
        /// No logger here, kept or copied.
        none,
        /// Kept, and in the game folder.
        on,
        /// Not kept, with a copy to bring back.
        off,
        /// One in the game folder that nobody has been asked about.
        unasked,
        /// Kept, and missing from the game folder.
        gone,
        /// In the game folder while the server is Upstream remielle, which never uses one
        /// (gui-design spec 10): `run` puts the normal `thaumiel.dll` back. On Upstream every
        /// other state is `none`.
        upstream,
        /// Part of the server's own patch (Kaysanrooms): nothing for the player to keep or switch.
        bundled,
    };
};

/// The logger's state. `game_version` may be "" when it can't be told. A file that can't be read
/// isn't a logger.
pub fn describe(allocator: std.mem.Allocator, io: std.Io, system: system_mod.System, layout: layout_mod.Layout, current: state_mod.State, game_version: []const u8) !Report {
    const game = current.game orelse return .{ .kind = .none };
    const path = try std.fs.path.join(allocator, &.{ game.folder, "thaumiel.dll" });
    const copy = readCopy(allocator, io, layout);
    const has_copy = copy != null;
    if (current.active) |active| if (sourcetable.of(active.selection.source).logger == .bundled) return .{ .kind = .bundled, .node = try nodeThere(allocator, io, system, layout, game.folder) };
    if (current.active) |active| if (sourcetable.of(active.selection.source).logger.replacesPlayerDll()) {
        if (isLogger(allocator, io, path)) return .{ .kind = .upstream, .named = versionOf(allocator, io, path), .has_copy = has_copy };
        return .{ .kind = .none, .has_copy = has_copy };
    };
    const problem = game_mod.checkFile(allocator, io, game.folder, current.patch_files, "thaumiel.dll") catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => game_mod.PatchProblem{ .name = "thaumiel.dll", .missing = false },
    };
    if (problem) |dll| {
        if (dll.missing) {
            if (current.combat_logger) return .{ .kind = .gone, .has_copy = has_copy };
        } else if (isLogger(allocator, io, path)) {
            return .{ .kind = .unasked, .named = versionOf(allocator, io, path), .has_copy = has_copy };
        }
    } else if (current.combat_logger) {
        const named = versionOf(allocator, io, path);
        return .{
            .kind = .on,
            .named = named,
            .fits = fits(named, game_version, current.logger_refused),
            .node = try nodeThere(allocator, io, system, layout, game.folder),
            .has_copy = has_copy,
        };
    }
    if (copy) |bytes| return .{ .kind = .off, .named = namedVersion(bytes), .has_copy = true };
    return .{ .kind = .none };
}

/// Tells the logger in `game_folder` where the server's battle logs are: `logs`, made absolute,
/// in `Combat Logs\.tools\server-logs.txt` (combat-logger spec 3.5). It finds the server's
/// logs folder no other way, since ZZZPSTools' servers run from their own folder.
pub fn tellServer(allocator: std.mem.Allocator, io: std.Io, game_folder: []const u8, logs: []const u8) !void {
    const absolute = if (std.fs.path.isAbsolute(logs)) try allocator.dupe(u8, logs) else blk: {
        const cwd = try std.process.currentPathAlloc(io, allocator);
        defer allocator.free(cwd);
        break :blk try std.fs.path.resolveAlloc(allocator, &.{ cwd, logs });
    };
    defer allocator.free(absolute);
    var game = try std.Io.Dir.cwd().openDir(io, game_folder, .{});
    defer game.close(io);
    var tools = try game.createDirPathOpen(io, "Combat Logs/.tools", .{});
    defer tools.close(io);
    try tools.writeFile(io, .{ .sub_path = "server-logs.txt", .data = absolute });
}

/// The gate for a kept combat logger (combat-logger spec 3.6, complete-logger spec 3.10): a
/// battle's loose originals in data\\logs stay until the logger has its copy, or until nothing
/// it's still working on could claim them. When it has its copy, everything it made for that
/// battle is copied into ZZZPSTools' battle folder first.
pub const Logger = struct {
    io: std.Io,
    /// The game folder; the logger's files are in its `Combat Logs`.
    game_folder: []const u8,
    /// For the time now, to tell a lock left by a logger that died.
    system: system_mod.System,
    /// Whether run sees the game running. Only then can a battle still being recorded finish.
    game_running: bool = false,
    /// Where to say that a battle's files couldn't be copied, once.
    events: ?Events = null,
    warned: bool = false,
    /// The server's battle folder under `data`, for the words that name it.
    battle_name: []const u8 = "logs",

    pub fn gate(self: *Logger) battlelogs.Gate {
        return .{ .context = self, .allowsFn = allowsFn };
    }

    /// A lock younger than this is the logger at work; an older one was left by a logger that
    /// died, as the logger's own script judges it.
    const lock_ms = 15 * 60 * 1000;
    /// A battle's settlement may be written from 2 s before it starts until 20 s after it ends.
    const before_ms = 2000;
    const after_ms = 20_000;

    fn allowsFn(context: ?*anyopaque, pair: battlelogs.Pair) bool {
        const self: *Logger = @ptrCast(@alignCast(context.?));
        // Anything that can't be read is "not yet": the copies are safe, and it's asked again.
        return self.allows(pair) catch false;
    }

    fn allows(self: *Logger, pair: battlelogs.Pair) !bool {
        const io = self.io;
        var buffer: [48]u8 = undefined;
        const name = try std.fmt.bufPrint(&buffer, "endbattle_{d}.pb", .{pair.number});
        // Only a loadout is loose: the report went once the logger was done with it.
        const stat = pair.logs.statFile(io, name, .{}) catch |err| return if (err == error.FileNotFound) true else err;
        const report = try pair.logs.readFileAlloc(io, name, pair.allocator, .limited(16 * 1024 * 1024));
        defer pair.allocator.free(report);

        const folder = try std.fs.path.join(pair.allocator, &.{ self.game_folder, "Combat Logs" });
        defer pair.allocator.free(folder);
        var logs = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch |err| return if (err == error.FileNotFound) true else err;
        defer logs.close(io);

        if (logs.statFile(io, ".tools/summarize.lock", .{})) |lock| {
            if (self.system.unixNow() * 1000 - lock.mtime.toMilliseconds() < lock_ms) return false;
        } else |err| if (err != error.FileNotFound) return err;

        if (try self.copyOf(pair, logs, name, report)) |found| {
            var copy = found;
            defer copy.close(io);
            bringAll(io, copy, pair.battle) catch |err| {
                if (err == error.OutOfMemory) return err;
                self.warnOnce(err);
                return false;
            };
            return true;
        }
        return !try self.claimable(pair.allocator, logs, stat.mtime.toMilliseconds());
    }

    /// Says the first time in a run that a battle's files couldn't be copied (a full disk, say).
    /// It's tried again at each look, so later failures say nothing.
    fn warnOnce(self: *Logger, err: anyerror) void {
        if (self.warned) return;
        self.warned = true;
        const events = self.events orelse return;
        events.say(.warning, "A battle's combat-log files couldn't be copied into its battle folder, so its loose files stay in data\\{s} for now. It's tried again at the next look.", .{self.battle_name});
        words.report(events, err);
    }

    /// The logger's `<date>\Battle <n>[ (<k>)]` folder holding a byte-identical copy of the
    /// loose report `name`, opened; the caller closes it. Null when there's none.
    fn copyOf(self: *Logger, pair: battlelogs.Pair, logs: std.Io.Dir, name: []const u8, report: []const u8) !?std.Io.Dir {
        const io = self.io;
        var days = logs.iterate();
        while (try days.next(io)) |day| {
            if (day.kind != .directory or std.mem.startsWith(u8, day.name, ".")) continue;
            var dir = try logs.openDir(io, day.name, .{ .iterate = true });
            defer dir.close(io);
            var battles = dir.iterate();
            while (try battles.next(io)) |battle| {
                if (battle.kind != .directory or publishedNumber(battle.name) != pair.number) continue;
                var published = try dir.openDir(io, battle.name, .{ .iterate = true });
                if (holds(io, pair.allocator, published, name, report) catch |err| {
                    published.close(io);
                    return err;
                }) return published;
                published.close(io);
            }
        }
        return null;
    }

    /// Whether anything the logger may still be working on could claim a report written at
    /// `report_ms` (spec 3.6 rule 5).
    fn claimable(self: *Logger, allocator: std.mem.Allocator, logs: std.Io.Dir, report_ms: i64) !bool {
        const io = self.io;
        var diagnostics = logs.openDir(io, ".diagnostics", .{ .iterate = true }) catch |err| return if (err == error.FileNotFound) false else err;
        defer diagnostics.close(io);
        // Launch folders are named after when the game started, so the greatest is the newest.
        var newest: ?[]const u8 = null;
        defer if (newest) |launch| allocator.free(launch);
        var launches = diagnostics.iterate();
        while (try launches.next(io)) |launch| {
            if (launch.kind != .directory) continue;
            if (newest) |known| if (std.mem.order(u8, launch.name, known) != .gt) continue;
            if (newest) |known| allocator.free(known);
            newest = try allocator.dupe(u8, launch.name);
        }

        launches = diagnostics.iterate();
        while (try launches.next(io)) |launch| {
            if (launch.kind != .directory) continue;
            // A launch folder made since the first listing isn't the newest one seen.
            const latest = if (newest) |known| std.mem.eql(u8, launch.name, known) else false;
            var dir = try diagnostics.openDir(io, launch.name, .{ .iterate = true });
            defer dir.close(io);
            var battles = dir.iterate();
            while (try battles.next(io)) |battle| {
                if (battle.kind != .directory or !std.mem.startsWith(u8, battle.name, "battle ")) continue;
                _ = std.fmt.parseInt(u32, battle.name["battle ".len..], 10) catch continue;
                var raw = try dir.openDir(io, battle.name, .{});
                defer raw.close(io);
                const times = readTimes(io, allocator, raw) orelse {
                    // Still being recorded, while the game that records it runs.
                    if (latest and self.game_running) return true;
                    continue;
                };
                const judged = exists(io, raw, "no-settlement.txt");
                const failed = exists(io, raw, "publish-failed.txt");
                if (judged and !failed) continue;
                // Saturating: battle.txt's numbers can be anything.
                if (times.awake -| before_ms <= report_ms and report_ms <= times.destroy +| after_ms) return true;
            }
        }
        return false;
    }
};

/// The number in a folder the logger published, `Battle <n>` or `Battle <n> (<k>)`, or null.
fn publishedNumber(name: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, name, "Battle ")) return null;
    const rest = name["Battle ".len..];
    const end = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
    const number = std.fmt.parseInt(u32, rest[0..end], 10) catch return null;
    if (end == rest.len) return number;
    const copy = rest[end..];
    if (copy.len < 4 or !std.mem.startsWith(u8, copy, " (") or copy[copy.len - 1] != ')') return null;
    _ = std.fmt.parseInt(u32, copy[2 .. copy.len - 1], 10) catch return null;
    return number;
}

/// Whether `dir` holds a file `name` with exactly the bytes `data`.
fn holds(io: std.Io, allocator: std.mem.Allocator, dir: std.Io.Dir, name: []const u8, data: []const u8) !bool {
    const stat = dir.statFile(io, name, .{}) catch |err| return if (err == error.FileNotFound) false else err;
    if (stat.size != data.len) return false;
    const copy = try dir.readFileAlloc(io, name, allocator, .limited(data.len + 1));
    defer allocator.free(copy);
    return std.mem.eql(u8, copy, data);
}

/// Copies everything in the logger's folder `published`, which stays as it is, into ZZZPSTools'
/// battle folder `battle` (complete-logger spec 3.10). A name already there is never replaced.
fn bringAll(io: std.Io, published: std.Io.Dir, battle: std.Io.Dir) anyerror!void {
    var entries = published.iterate();
    while (try entries.next(io)) |entry| switch (entry.kind) {
        .directory => {
            var from = try published.openDir(io, entry.name, .{ .iterate = true });
            defer from.close(io);
            var into = try battle.createDirPathOpen(io, entry.name, .{});
            defer into.close(io);
            try bringAll(io, from, into);
        },
        .file => if (!exists(io, battle, entry.name)) try copyKeeping(io, published, battle, entry.name),
        else => {},
    };
}

/// Copies `name` all at once, keeping its modified time and its hidden mark: the logger hides
/// its raw files because they can hold account details.
fn copyKeeping(io: std.Io, from: std.Io.Dir, into: std.Io.Dir, name: []const u8) !void {
    var original = try from.openFile(io, name, .{});
    defer original.close(io);
    const modified = (try original.stat(io)).mtime;
    const hidden = win.isHidden(original);
    try from.copyFile(name, into, name, io, .{ .replace = false });
    // A retry skips what's there, so nothing stays without its mark and time.
    errdefer into.deleteFile(io, name) catch {};
    var copy = try into.openFile(io, name, .{ .mode = .read_write });
    defer copy.close(io);
    try copy.setTimestamps(io, .{ .modify_timestamp = .{ .new = modified } });
    if (hidden) try win.hide(io, copy);
}

fn exists(io: std.Io, dir: std.Io.Dir, name: []const u8) bool {
    _ = dir.statFile(io, name, .{}) catch return false;
    return true;
}

/// When a raw battle started and ended, from its `battle.txt`; null when it has none yet, or
/// lacks either time.
fn readTimes(io: std.Io, allocator: std.mem.Allocator, raw: std.Io.Dir) ?struct { awake: i64, destroy: i64 } {
    const text = raw.readFileAlloc(io, "battle.txt", allocator, .limited(4096)) catch return null;
    defer allocator.free(text);
    var awake: ?i64 = null;
    var destroy: ?i64 = null;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        const equals = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const value = std.fmt.parseInt(i64, line[equals + 1 ..], 10) catch continue;
        const key = line[0..equals];
        if (std.mem.eql(u8, key, "awake_unix_ms")) awake = value;
        if (std.mem.eql(u8, key, "destroy_unix_ms")) destroy = value;
    }
    return .{ .awake = awake orelse return null, .destroy = destroy orelse return null };
}

const testing = @import("testing.zig");
const Recorder = @import("events.zig").Recorder;

/// Test helper: a minimal 64-bit DLL whose export table names `exports`, with no code.
pub fn fakeDll(allocator: std.mem.Allocator, exports: []const []const u8) ![]u8 {
    const pe = 0x40;
    const opt = pe + 24;
    const opt_size = 240;
    const section = opt + opt_size;
    const raw = 0x200;
    const va = 0x1000;
    // The export directory, then the name pointers, then the names.
    const names_at = 40;
    var strings_size: usize = 0;
    for (exports) |name| strings_size += name.len + 1;
    const data_size = names_at + 4 * exports.len + strings_size;
    const bytes = try allocator.alloc(u8, raw + data_size);
    @memset(bytes, 0);
    const put16 = struct {
        fn at(b: []u8, offset: usize, value: u16) void {
            std.mem.writeInt(u16, b[offset..][0..2], value, .little);
        }
    }.at;
    const put32 = struct {
        fn at(b: []u8, offset: usize, value: u32) void {
            std.mem.writeInt(u32, b[offset..][0..4], value, .little);
        }
    }.at;
    bytes[0] = 'M';
    bytes[1] = 'Z';
    put32(bytes, 0x3C, pe);
    @memcpy(bytes[pe..][0..4], "PE\x00\x00");
    put16(bytes, pe + 4, 0x8664);
    put16(bytes, pe + 6, 1);
    put16(bytes, pe + 20, opt_size);
    put16(bytes, opt, 0x20B);
    put32(bytes, opt + 108, 16);
    put32(bytes, opt + 112, va);
    put32(bytes, opt + 116, @intCast(data_size));
    @memcpy(bytes[section..][0..6], ".edata");
    put32(bytes, section + 8, @intCast(data_size));
    put32(bytes, section + 12, va);
    put32(bytes, section + 16, @intCast(data_size));
    put32(bytes, section + 20, raw);
    put32(bytes, raw + 24, @intCast(exports.len));
    put32(bytes, raw + 32, va + names_at);
    var string = names_at + 4 * exports.len;
    for (exports, 0..) |name, i| {
        put32(bytes, raw + names_at + 4 * i, @intCast(va + string));
        @memcpy(bytes[raw + string ..][0..name.len], name);
        string += name.len + 1;
    }
    return bytes;
}

/// Test helper: a pretend combat logger made for the game version `version`. `extra` is one
/// more export, so two loggers can differ.
pub fn fakeLogger(allocator: std.mem.Allocator, version: []const u8, extra: []const u8) ![]u8 {
    const dll = try fakeDll(allocator, &.{ "DllMain", "capture_battle_awake", "capture_battle_destroy", extra });
    defer allocator.free(dll);
    return std.mem.concat(allocator, u8, &.{ dll, "Validated ", version, ": GameAssembly" });
}

test "a logger names its version once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("CNBetaWin3.4.2", namedVersion(try fakeLogger(a, "CNBetaWin3.4.2", "x")).?);
    try std.testing.expect(exportsLogger(try fakeLogger(a, "CNBetaWin3.4.2", "x")));
    try std.testing.expect(namedVersion(try fakeDll(a, &.{ "capture_battle_awake", "capture_battle_destroy" })) == null);
    // Older versions, for re-exporting old battles, are named everywhere else.
    try std.testing.expectEqualStrings("CNBetaWin3.4.2", namedVersion("x CNBetaWin3.3.0 y Validated CNBetaWin3.4.2: z CNBetaWin3.3.4").?);
    try std.testing.expectEqualStrings("CNBetaWin3.4.2", namedVersion("Validated CNBetaWin3.4.2: Validated CNBetaWin3.4.2:").?);
    try std.testing.expect(namedVersion("Validated CNBetaWin3.4.1: Validated CNBetaWin3.4.2:") == null);
    try std.testing.expect(namedVersion("Validated ") == null);
    try std.testing.expect(namedVersion("") == null);
}

test "whether a logger fits the game" {
    try std.testing.expect(fits("CNBetaWin3.4.2", "CNBetaWin3.4.2", ""));
    try std.testing.expect(!fits("CNBetaWin3.4.1", "CNBetaWin3.4.2", ""));
    // One that doesn't say fits, until its status file says otherwise.
    try std.testing.expect(fits(null, "CNBetaWin3.4.2", ""));
    try std.testing.expect(!fits(null, "CNBetaWin3.4.2", "CNBetaWin3.4.2"));
    try std.testing.expect(!fits("CNBetaWin3.4.2", "CNBetaWin3.4.2", "CNBetaWin3.4.2"));
    try std.testing.expect(fits(null, "CNBetaWin3.4.2", "CNBetaWin3.4.1"));
    // A game version that can't be told is no reason to warn.
    try std.testing.expect(fits("CNBetaWin3.4.1", "", ""));
}

test "the status file is read forgivingly" {
    const on = parseStatus("Combat logger: ON\r\nGame version: CNBetaWin3.4.2 (supported)\r\nSummaries: ON\r\nServer: found\r\n").?;
    try std.testing.expect(on.on and on.summaries_on);
    const no_node = parseStatus("Combat logger: ON\nSummaries: OFF - Node.js was not found.\n  Install it\n").?;
    try std.testing.expect(no_node.on and !no_node.summaries_on);
    try std.testing.expectEqual(Status.OffReason.wrong_version, parseStatus("Combat logger: OFF\n\nThis game version is not the one this logger was made for (CNBetaWin3.4.1),\n").?.off_reason);
    try std.testing.expectEqual(Status.OffReason.disable_file, parseStatus("Combat logger: OFF\n\nTurned off by logger-disable.txt next to remielle.exe.\n").?.off_reason);
    try std.testing.expectEqual(Status.OffReason.other, parseStatus("Combat logger: OFF\n").?.off_reason);
    try std.testing.expect(!parseStatus("Combat logger: OFF\n").?.on);
    try std.testing.expect(parseStatus("\xEF\xBB\xBFCombat logger: ON\n").?.on);
    // Half-written, or something else: no verdict yet.
    try std.testing.expect(parseStatus("") == null);
    try std.testing.expect(parseStatus("Combat log") == null);
    try std.testing.expect(parseStatus("\x00\xFF junk") == null);
}

test "a stale or missing status file isn't read" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    const a = scene.arena.allocator();
    const io = std.testing.io;
    try std.testing.expect(readStatus(a, io, scene.keeper.game_folder, 1000) == null);
    try scene.write("game/Combat Logs/logger status.txt", "Combat logger: ON\n", 1000 * 1000);
    try std.testing.expect(readStatus(a, io, scene.keeper.game_folder, 1001) == null);
    try std.testing.expect(readStatus(a, io, scene.keeper.game_folder, 1000).?.on);
}

test "a logger's version is read from its file" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    const a = scene.arena.allocator();
    const io = std.testing.io;
    try scene.tmp.dir.writeFile(io, .{ .sub_path = "game/logger.dll", .data = try fakeLogger(a, "CNBetaWin3.4.2", "x") });
    const base = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &scene.tmp.sub_path, "game" });
    try std.testing.expectEqualStrings("CNBetaWin3.4.2", versionOf(a, io, try std.fs.path.join(a, &.{ base, "logger.dll" })).?);
    try std.testing.expect(versionOf(a, io, try std.fs.path.join(a, &.{ base, "missing.dll" })) == null);
}

test "the logger's copy is kept, replaced, and only counts when it's a logger" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    const a = scene.arena.allocator();
    const io = std.testing.io;
    const layout: layout_mod.Layout = .{ .root = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &scene.tmp.sub_path }) };
    const first = try fakeLogger(a, "CNBetaWin3.4.1", "a");
    const second = try fakeLogger(a, "CNBetaWin3.4.2", "b");
    try std.testing.expect(readCopy(a, io, layout) == null);
    try writeCopy(a, io, layout, first);
    try std.testing.expectEqualSlices(u8, first, readCopy(a, io, layout).?);
    try writeCopy(a, io, layout, second);
    try std.testing.expectEqualSlices(u8, second, readCopy(a, io, layout).?);
    try writeCopy(a, io, layout, "damaged");
    try std.testing.expect(readCopy(a, io, layout) == null);
}

test "thaumiel.dll's hash is replaced in the record, or added when it isn't there" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const replaced = try recorded(a, &.{ .{ .name = "remielle.exe", .sha256 = "r" }, .{ .name = "thaumiel.dll", .sha256 = "old" } }, "new");
    try std.testing.expectEqual(@as(usize, 2), replaced.len);
    try std.testing.expectEqualStrings("r", replaced[0].sha256);
    try std.testing.expectEqualStrings("new", replaced[1].sha256);
    const added = try recorded(a, &.{.{ .name = "remielle.exe", .sha256 = "r" }}, "new");
    try std.testing.expectEqual(@as(usize, 2), added.len);
    try std.testing.expectEqualStrings("thaumiel.dll", added[1].name);
    try std.testing.expectEqualStrings("new", added[1].sha256);
}

test "Node.js is found in the logger's tools, or on PATH" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    const a = scene.arena.allocator();
    const io = std.testing.io;
    var without: testing.FakeSystem = .{ .no_node = true };
    try std.testing.expect(!nodeFound(a, io, without.system(), scene.keeper.game_folder));
    try scene.write("game/Combat Logs/.tools/node/node.exe", "pretend", Scene.report_ms);
    try std.testing.expect(nodeFound(a, io, without.system(), scene.keeper.game_folder));
    try scene.tmp.dir.deleteFile(io, "game/Combat Logs/.tools/node/node.exe");
    var with: testing.FakeSystem = .{};
    try std.testing.expect(nodeFound(a, io, with.system(), scene.keeper.game_folder));
}

test "a DLL exporting the logger's battle hooks is a logger" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(exportsLogger(try fakeDll(a, &.{ "DllMain", "capture_battle_awake", "capture_battle_destroy", "hitlog_record" })));
}

test "the normal patch, half a logger, and files that aren't DLLs aren't loggers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(!exportsLogger(try fakeDll(a, &.{"DllMain"})));
    try std.testing.expect(!exportsLogger(try fakeDll(a, &.{ "DllMain", "capture_battle_awake" })));
    try std.testing.expect(!exportsLogger(""));
    try std.testing.expect(!exportsLogger("patch"));
    const logger = try fakeDll(a, &.{ "DllMain", "capture_battle_awake", "capture_battle_destroy" });
    try std.testing.expect(!exportsLogger(logger[0..100]));
    // Cut off inside the names, after the pointers to them.
    try std.testing.expect(!exportsLogger(logger[0 .. logger.len - 5]));
    const odd = try a.dupe(u8, logger);
    std.mem.writeInt(u32, odd[0x3C..][0..4], 0xFFFFFFF0, .little);
    try std.testing.expect(!exportsLogger(odd));
}

test "the logger is told where the battle logs are, as a full path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try tmp.dir.createDirPath(io, "game");
    const game = try std.fs.path.join(a, &.{ base, "game" });
    const told = "game/Combat Logs/.tools/server-logs.txt";

    try tellServer(a, io, game, try std.fs.path.join(a, &.{ base, "ZZZPSTools", "data", "logs" }));
    const text = try tmp.dir.readFileAlloc(io, told, a, .limited(4096));
    try std.testing.expect(std.fs.path.isAbsolute(text));
    try std.testing.expect(std.mem.endsWith(u8, text, "ZZZPSTools\\data\\logs"));
    try std.testing.expect(!std.mem.startsWith(u8, text, "\xEF\xBB\xBF"));

    try tellServer(a, io, game, try std.fs.path.join(a, &.{ base, "Other", "data", "logs" }));
    try std.testing.expect(std.mem.endsWith(u8, try tmp.dir.readFileAlloc(io, told, a, .limited(4096)), "Other\\data\\logs"));
}

/// Test helper: data\\logs with a loose `endbattle_1.pb`, ZZZPSTools' battle folder for it, and a
/// game folder with an empty `Combat Logs`, all pretend. The report was written at `report_time`
/// and the clock says a minute later.
const Scene = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    logs: std.Io.Dir,
    battle: std.Io.Dir,
    fake: testing.FakeSystem,
    keeper: Logger,

    const report_time: i64 = 1_792_694_900;
    const report_ms = report_time * 1000;

    fn init(self: *Scene) !void {
        const io = std.testing.io;
        self.arena = .init(std.testing.allocator);
        self.tmp = std.testing.tmpDir(.{ .iterate = true });
        const a = self.arena.allocator();
        self.logs = try self.tmp.dir.createDirPathOpen(io, "logs", .{ .open_options = .{ .iterate = true } });
        self.battle = try self.tmp.dir.createDirPathOpen(io, "logs/S/B01 ----", .{});
        try self.tmp.dir.createDirPath(io, "game/Combat Logs");
        try self.write("logs/endbattle_1.pb", "report", report_ms);
        try self.write("logs/S/B01 ----/endbattle_1.pb", "report", report_ms);
        self.fake = .{ .unix_now = report_time + 60 };
        const game = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &self.tmp.sub_path, "game" });
        self.keeper = .{ .io = io, .game_folder = game, .system = self.fake.system() };
    }

    fn deinit(self: *Scene) void {
        self.battle.close(std.testing.io);
        self.logs.close(std.testing.io);
        self.tmp.cleanup();
        self.arena.deinit();
    }

    /// Writes `name` (under the scene, folders made), modified at `ms` since 1970.
    fn write(self: *Scene, name: []const u8, data: []const u8, ms: i64) !void {
        const io = std.testing.io;
        if (std.fs.path.dirname(name)) |parent| try self.tmp.dir.createDirPath(io, parent);
        try self.tmp.dir.writeFile(io, .{ .sub_path = name, .data = data });
        var file = try self.tmp.dir.openFile(io, name, .{ .mode = .read_write });
        defer file.close(io);
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(@as(i96, ms) * std.time.ns_per_ms) } });
    }

    /// The logger's raw battle `battle <k>` in launch folder `launch`, with its battle.txt
    /// when `awake` is given (and `destroy_unix_ms` when `destroy` is).
    fn staged(self: *Scene, launch: []const u8, k: u32, awake: ?i64, destroy: ?i64) ![]const u8 {
        const a = self.arena.allocator();
        const dir = try std.fmt.allocPrint(a, "game/Combat Logs/.diagnostics/{s}/battle {d}", .{ launch, k });
        try self.tmp.dir.createDirPath(std.testing.io, dir);
        if (awake) |start| {
            const text = if (destroy) |end|
                try std.fmt.allocPrint(a, "awake_unix_ms={d}\r\ndestroy_unix_ms={d}\r\nhits=12\r\n", .{ start, end })
            else
                try std.fmt.allocPrint(a, "awake_unix_ms={d}\r\n", .{start});
            try self.write(try std.fs.path.join(a, &.{ dir, "battle.txt" }), text, report_ms);
        }
        return dir;
    }

    fn ask(self: *Scene) bool {
        return self.keeper.gate().allows(.{ .allocator = self.arena.allocator(), .number = 1, .logs = self.logs, .battle = self.battle });
    }

    fn has(self: *Scene, name: []const u8) bool {
        _ = self.tmp.dir.statFile(std.testing.io, name, .{}) catch return false;
        return true;
    }

    fn read(self: *Scene, name: []const u8) ![]const u8 {
        return self.tmp.dir.readFileAlloc(std.testing.io, name, self.arena.allocator(), .limited(4096));
    }
};

test "the logger gate lets go when the logger has never run, or only a loadout is loose" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    try scene.tmp.dir.deleteDir(std.testing.io, "game/Combat Logs");
    try std.testing.expect(scene.ask());
    try scene.tmp.dir.createDirPath(std.testing.io, "game/Combat Logs");
    _ = try scene.staged("2026-10-23 11.00.00", 1, Scene.report_ms - 200_000, Scene.report_ms - 5_000);
    try std.testing.expect(!scene.ask());
    try scene.tmp.dir.deleteFile(std.testing.io, "logs/endbattle_1.pb");
    try std.testing.expect(scene.ask());
}

test "the logger gate waits while the logger works, and not for a stale lock" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    try scene.write("game/Combat Logs/.tools/summarize.lock", "4242", (Scene.report_time + 30) * 1000);
    try std.testing.expect(!scene.ask());
    try scene.write("game/Combat Logs/.tools/summarize.lock", "4242", (Scene.report_time + 60 - 16 * 60) * 1000);
    try std.testing.expect(scene.ask());
}

test "the logger's own copy lets the originals go and brings everything it made" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    // Waiting for the logger, if it weren't for its copy.
    _ = try scene.staged("2026-10-23 11.00.00", 1, Scene.report_ms - 200_000, null);
    scene.keeper.game_running = true;
    try scene.write("game/Combat Logs/2026-10-23/Battle 1 (2)/endbattle_1.pb", "report", Scene.report_ms);
    try scene.write("game/Combat Logs/2026-10-23/Battle 1 (2)/combat-log.json", "{\"hits\":1}", Scene.report_ms);
    try std.testing.expect(scene.ask());
    try std.testing.expectEqualStrings("{\"hits\":1}", try scene.read("logs/S/B01 ----/combat-log.json"));

    // One already there is never replaced.
    try scene.write("logs/S/B01 ----/combat-log.json", "mine", Scene.report_ms);
    try std.testing.expect(scene.ask());
    try std.testing.expectEqualStrings("mine", try scene.read("logs/S/B01 ----/combat-log.json"));

    // The logger finished without making one: nothing to copy.
    try scene.tmp.dir.deleteFile(std.testing.io, "logs/S/B01 ----/combat-log.json");
    try scene.tmp.dir.deleteFile(std.testing.io, "game/Combat Logs/2026-10-23/Battle 1 (2)/combat-log.json");
    try std.testing.expect(scene.ask());
    try std.testing.expect(!scene.has("logs/S/B01 ----/combat-log.json"));
}

test "everything the logger made comes along, and its folder stays as it was" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    const a = scene.arena.allocator();
    const from = "game/Combat Logs/2026-10-23/Battle 1";
    const made_ms = Scene.report_ms - 1000;
    try scene.write(from ++ "/endbattle_1.pb", "report", Scene.report_ms);
    const names = [_][]const u8{ "combat-log.json", "combat-log.xlsx", "battle.txt", "hits.tsv", "damage-result-1.tsv", "raw/inner.tsv" };
    for (names) |name| try scene.write(try std.fs.path.join(a, &.{ from, name }), name, made_ms);
    try std.testing.expect(scene.ask());
    for (names) |name| {
        const copy = try std.fs.path.join(a, &.{ "logs/S/B01 ----", name });
        try std.testing.expectEqualStrings(name, try scene.read(copy));
        try std.testing.expectEqual(made_ms, (try scene.tmp.dir.statFile(std.testing.io, copy, .{})).mtime.toMilliseconds());
        try std.testing.expectEqualStrings(name, try scene.read(try std.fs.path.join(a, &.{ from, name })));
    }
    try std.testing.expectEqualStrings("report", try scene.read(from ++ "/endbattle_1.pb"));
}

test "nothing already in the battle folder is replaced" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    const from = "game/Combat Logs/2026-10-23/Battle 1";
    try scene.write(from ++ "/endbattle_1.pb", "report", Scene.report_ms);
    try scene.write(from ++ "/endbattle_1_loadout.json", "the logger's", Scene.report_ms);
    try scene.write("logs/S/B01 ----/endbattle_1_loadout.json", "ours", Scene.report_ms);
    try std.testing.expect(scene.ask());
    try std.testing.expectEqualStrings("ours", try scene.read("logs/S/B01 ----/endbattle_1_loadout.json"));
    try std.testing.expectEqualStrings("the logger's", try scene.read(from ++ "/endbattle_1_loadout.json"));
}

test "the hidden mark stays on the copies" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    const io = std.testing.io;
    const from = "game/Combat Logs/2026-10-23/Battle 1";
    try scene.write(from ++ "/endbattle_1.pb", "report", Scene.report_ms);
    try scene.write(from ++ "/combat-log.json", "{}", Scene.report_ms);
    try scene.write(from ++ "/hits.tsv", "hits", Scene.report_ms);
    {
        var raw = try scene.tmp.dir.openFile(io, from ++ "/hits.tsv", .{ .mode = .read_write });
        defer raw.close(io);
        try win.hide(io, raw);
        try std.testing.expect(win.isHidden(raw));
    }
    try std.testing.expect(scene.ask());
    var hidden = try scene.tmp.dir.openFile(io, "logs/S/B01 ----/hits.tsv", .{});
    defer hidden.close(io);
    try std.testing.expect(win.isHidden(hidden));
    try std.testing.expectEqual(Scene.report_ms, (try hidden.stat(io)).mtime.toMilliseconds());
    var shown = try scene.tmp.dir.openFile(io, "logs/S/B01 ----/combat-log.json", .{});
    defer shown.close(io);
    try std.testing.expect(!win.isHidden(shown));
}

test "a copy that fails says not yet and warns once, and a retry finishes" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    const a = scene.arena.allocator();
    const from = "game/Combat Logs/2026-10-23/Battle 1";
    try scene.write(from ++ "/endbattle_1.pb", "report", Scene.report_ms);
    try scene.write(from ++ "/raw/inner.tsv", "inner", Scene.report_ms);
    // A file in the way of the logger's subfolder.
    try scene.write("logs/S/B01 ----/raw", "in the way", Scene.report_ms);
    var recorder: Recorder = .init(a, &.{});
    scene.keeper.events = recorder.events();
    try std.testing.expect(!scene.ask());
    try std.testing.expect(!scene.ask());
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, recorder.log.written(), "couldn't be copied"));
    try std.testing.expect(recorder.saw("warning: A battle's combat-log files couldn't be copied"));
    try scene.tmp.dir.deleteFile(std.testing.io, "logs/S/B01 ----/raw");
    try std.testing.expect(scene.ask());
    try std.testing.expectEqualStrings("inner", try scene.read("logs/S/B01 ----/raw/inner.tsv"));
}

test "a different copy in the logger's folder doesn't count" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    try scene.write("game/Combat Logs/2026-10-23/Battle 1/endbattle_1.pb", "other", Scene.report_ms);
    try scene.write("game/Combat Logs/2026-10-23/Battle 1/combat-log.json", "{}", Scene.report_ms);
    _ = try scene.staged("2026-10-23 10.00.00", 1, Scene.report_ms - 200_000, Scene.report_ms - 5_000);
    try std.testing.expect(!scene.ask());
    try std.testing.expect(!scene.has("logs/S/B01 ----/combat-log.json"));
}

test "a battle still being recorded holds the originals only while the game runs, and only in the newest launch" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    _ = try scene.staged("2026-10-23 10.00.00", 1, null, null);
    _ = try scene.staged("2026-10-23 11.00.00", 2, null, null);
    scene.keeper.game_running = true;
    try std.testing.expect(!scene.ask());
    scene.keeper.game_running = false;
    try std.testing.expect(scene.ask());

    // Only the older launch's battle is unfinished: it was cut off when its game closed.
    scene.keeper.game_running = true;
    _ = try scene.staged("2026-10-23 11.00.00", 2, Scene.report_ms - 400_000, Scene.report_ms - 300_000);
    try std.testing.expect(scene.ask());

    // A battle.txt without its end is still being recorded.
    _ = try scene.staged("2026-10-23 11.00.00", 3, Scene.report_ms - 10_000, null);
    try std.testing.expect(!scene.ask());
}

test "waiting battles hold the originals only when their window covers the report" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    const launch = "2026-10-23 11.00.00";
    const dir = try scene.staged(launch, 1, Scene.report_ms - 200_000, Scene.report_ms - 5_000);
    try std.testing.expect(!scene.ask());

    const a = scene.arena.allocator();
    try scene.write(try std.fs.path.join(a, &.{ dir, "no-settlement.txt" }), "looked", Scene.report_ms);
    try std.testing.expect(scene.ask());
    try scene.write(try std.fs.path.join(a, &.{ dir, "publish-failed.txt" }), "in use", Scene.report_ms);
    try std.testing.expect(!scene.ask());

    // A battle that ended long before the report, not looked at yet, has nothing to do with it.
    try scene.tmp.dir.deleteTree(std.testing.io, "game/Combat Logs/.diagnostics");
    _ = try scene.staged(launch, 1, Scene.report_ms - 400_000, Scene.report_ms - 50_000);
    try std.testing.expect(scene.ask());
}

test "junk in Combat Logs is passed over" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    scene.keeper.game_running = true;
    try scene.write("game/Combat Logs/2026-10-23/Battle 1", "a file", Scene.report_ms);
    try scene.tmp.dir.createDirPath(std.testing.io, "game/Combat Logs/2026-10-23/Battle x");
    try scene.tmp.dir.createDirPath(std.testing.io, "game/Combat Logs/2026-10-23/Battle 1 (z)");
    try scene.write("game/Combat Logs/2026-10-23/notes.txt", "hello", Scene.report_ms);
    try scene.write("game/Combat Logs/READ ME.txt", "hello", Scene.report_ms);
    try scene.write("game/Combat Logs/.diagnostics/summarize.log", "log", Scene.report_ms);
    try scene.tmp.dir.createDirPath(std.testing.io, "game/Combat Logs/.diagnostics/2026-10-22 09.00.00/battle 99999999999999999999");
    try scene.tmp.dir.createDirPath(std.testing.io, "game/Combat Logs/.diagnostics/2026-10-22 09.00.00/lobby");
    try scene.write("game/Combat Logs/.diagnostics/2026-10-22 09.00.00/battle 4/battle.txt", "awake_unix_ms=abc\nnonsense\n=\n", Scene.report_ms);
    // A battle.txt that can't be read counts as none: in the newest launch, while the game
    // runs, that's a battle still being recorded. Here a later launch is the newest.
    try scene.tmp.dir.createDirPath(std.testing.io, "game/Combat Logs/.diagnostics/2026-10-23 11.00.00");
    try std.testing.expect(scene.ask());
}

test "numbers at the ends of the range in battle.txt don't overflow" {
    var scene: Scene = undefined;
    try scene.init();
    defer scene.deinit();
    try scene.write("game/Combat Logs/.diagnostics/2026-10-23 11.00.00/battle 1/battle.txt", "awake_unix_ms=-9223372036854775808\ndestroy_unix_ms=9223372036854775807\n", Scene.report_ms);
    // A window from the start of time to its end covers the report.
    try std.testing.expect(!scene.ask());
}

test "isLogger reads the file, and a missing one isn't a logger" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try tmp.dir.writeFile(io, .{ .sub_path = "logger.dll", .data = try fakeDll(a, &.{ "capture_battle_awake", "capture_battle_destroy" }) });
    try tmp.dir.writeFile(io, .{ .sub_path = "thaumiel.dll", .data = "patch" });
    try std.testing.expect(isLogger(a, io, try std.fs.path.join(a, &.{ base, "logger.dll" })));
    try std.testing.expect(!isLogger(a, io, try std.fs.path.join(a, &.{ base, "thaumiel.dll" })));
    try std.testing.expect(!isLogger(a, io, try std.fs.path.join(a, &.{ base, "missing.dll" })));
}
