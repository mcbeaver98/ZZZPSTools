//! The game folder: which client it is, whether a `.ziff` fits it, and the patch files.

const std = @import("std");
const zift = @import("zift");
const catalog = @import("catalog.zig");
const sourcetable = @import("sourcetable.zig");
const net = @import("net.zig");
const state = @import("state.zig");
const words = @import("words.zig");
const win = @import("win.zig");
const Events = @import("events.zig").Events;
const Level = @import("events.zig").Level;

/// Whether a version recorded in a `.ziff` names the client version `actual`.
/// The full names must match. A `.ziff` made without full names records only the
/// number (e.g. `3.3.4`); then the numbers are compared. A different name, such as
/// `OSPRODWin3.3.4` for a `CNBetaWin3.3.4` client, is a different client and never matches.
pub fn sameVersion(recorded: []const u8, actual: []const u8) bool {
    if (std.mem.eql(u8, recorded, actual)) return true;
    const number = catalog.numberPart(recorded);
    if (number.len == 0 or number.len != recorded.len) return false;
    return std.mem.eql(u8, number, catalog.numberPart(actual));
}

/// Whether two versions name the same one, either side possibly without its full name.
pub fn sameStep(a: []const u8, b: []const u8) bool {
    return sameVersion(a, b) or sameVersion(b, a);
}

/// The update in steps `current` records as stopped with the game whole at `version`, or null: the
/// game has to differ from the active build and be at the record's step (stepped-updates spec 3.8).
/// A game the official launcher took anywhere else isn't this update.
pub fn stoppedUpdate(current: state.State, version: []const u8) ?state.SteppedUpdate {
    const record = current.stepped orelse return null;
    const active = current.active orelse return null;
    if (version.len == 0 or std.mem.eql(u8, version, active.selection.client_version)) return null;
    return if (sameStep(version, record.from) or sameStep(version, record.to)) record else null;
}

/// Says that an update in steps stopped with the game at `version`, and how to carry on.
pub fn sayStoppedUpdate(events: Events, level: Level, record: state.SteppedUpdate, version: []const u8) void {
    events.say(level, "An update to {s} stopped at {s}. Run `ZZZPSTools update` to carry on.", .{ record.selection.client_version, version });
}

/// The client a version belongs to, in words: `CNBetaWin3.3.4` is the CN Beta client and
/// `OSPRODWin3.2.0` the official global client. A `.ziff` never turns one into the other.
pub fn clientKind(version: []const u8) []const u8 {
    const prefix = version[0 .. version.len - catalog.numberPart(version).len];
    if (std.mem.startsWith(u8, prefix, "CNBeta")) return "CN Beta client";
    if (std.mem.startsWith(u8, prefix, "OSPROD")) return "official global client";
    return "other client";
}

/// Whether client versions `a` and `b` are the same client, so a `.ziff` can update one to the other.
pub fn sameClient(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a[0 .. a.len - catalog.numberPart(a).len], b[0 .. b.len - catalog.numberPart(b).len]);
}

/// Which kind of update of the game in `folder` was stopped part-way, or null when none was
/// (`zift.unfinishedUpdateKind`). A record of a package update in progress that can't be read
/// is explained, and it's `error.Reported`: nobody can tell how far that update got.
pub fn unfinishedKind(io: std.Io, events: Events, folder: []const u8) !?zift.UnfinishedKind {
    return zift.unfinishedUpdateKind(io, folder) catch |err| {
        if (err != error.InvalidPackageMarker) return err;
        words.report(events, err);
        return error.Reported;
    };
}

/// What to do when a package swap that was cut short can't be finished (Zift then says to
/// install the game again). Reinstalling over the folder, or unpacking a backup into it, leaves
/// the record and the work folders behind, and they keep refusing until they're deleted.
pub const repair_hint = "If it can't be finished, install the game into a new folder with `ZZZPSTools setup` (pick \"A full-client archive (.zip or .tar.zst) to unpack\"), or, after reinstalling it over this folder or unpacking the backup, delete .zift-package-update and the .zift-work folders in the game folder.";

/// Refuses, saying how to finish it, when an update of the game in `folder` was stopped
/// part-way: some files are updated and some aren't, until the same `.ziff`, or the same
/// package files, finish it. For packages it also says how to get out when it can't be finished.
/// A folder that a full client was only partly unpacked into is refused too (`refuseHalfUnpacked`).
pub fn refuseUnfinished(io: std.Io, events: Events, folder: []const u8) !void {
    try refuseHalfUnpacked(io, events, folder);
    const kind = (try unfinishedKind(io, events, folder)) orelse return;
    switch (kind) {
        .ziff => {
            events.say(.failure, "The game's last update with a .ziff was stopped part-way, so some game files are updated and some aren't.", .{});
            events.say(.info, "To finish it, run `ZZZPSTools update <file.ziff>` with the same .ziff file, or `ZZZPSTools setup` again if setup was updating the game. It carries on where it stopped.", .{});
        },
        .package => {
            events.say(.failure, "The game's last update with an hdiff package was cut short while swapping files, so some game files are new and some aren't.", .{});
            events.say(.info, "To finish it, run `ZZZPSTools update <package>...` with the same package files, or `ZZZPSTools setup` again if setup was updating the game.", .{});
            events.say(.info, "{s}", .{repair_hint});
        },
    }
    return error.Reported;
}

/// Refuses a folder that a full client is only partly unpacked into: it can look like a whole game.
pub fn refuseHalfUnpacked(io: std.Io, events: Events, folder: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const left = zift.unpackStopped(arena.allocator(), io, folder) catch |err| {
        if (err != error.InvalidUnpackRecord) return err;
        words.report(events, err);
        return error.Reported;
    } orelse return;
    events.say(.failure, "{s} holds only part of a game: unpacking stopped after {d} of {d} files.", .{ folder, left.done, left.files });
    events.say(.info, "Run `ZZZPSTools setup` and pick \"Carry on unpacking\", or \"A full-client archive\" with the same archive and folder.", .{});
    return error.Reported;
}

/// The patch files installed by `installPatch`, whether the kept combat logger was left in place,
/// and whether it was missing from the game folder.
pub const Installed = struct { files: []state.FileHash, logger_kept: bool, logger_gone: bool = false };

/// Copies the patch `files` (the server's `game_files`; nothing else from the build goes into the
/// game folder) from `patch_dir` (a build's `patch/` folder) into `game_folder` and returns their
/// SHA-256. `keep_logger`: the SHA-256 of a combat logger the player kept; when the game folder's
/// `thaumiel.dll` is still that file, it's left in place (combat-logger spec 3.4).
/// `error.PatchFilesMissing` when one is gone straight after copying, which is what antivirus
/// software does when it quarantines a file.
pub fn installPatch(allocator: std.mem.Allocator, io: std.Io, patch_dir: []const u8, game_folder: []const u8, files: []const []const u8, keep_logger: ?[]const u8) !Installed {
    const cwd = std.Io.Dir.cwd();
    var source = try cwd.openDir(io, patch_dir, .{});
    defer source.close(io);
    var game = try cwd.openDir(io, game_folder, .{});
    defer game.close(io);
    const hashes = try allocator.alloc(state.FileHash, files.len);
    var logger_kept = false;
    var logger_gone = false;
    for (files, hashes) |name, *hash| {
        const installed = try std.fs.path.join(allocator, &.{ game_folder, name });
        if (keep_logger != null and std.mem.eql(u8, name, "thaumiel.dll")) {
            if (net.sha256File(io, installed)) |sha| {
                if (std.mem.eql(u8, &sha, keep_logger.?)) {
                    hash.* = .{ .name = name, .sha256 = try allocator.dupe(u8, &sha) };
                    logger_kept = true;
                    continue;
                }
            } else |err| logger_gone = err == error.FileNotFound;
        }
        source.copyFile(name, game, name, io, .{}) catch |err| return switch (err) {
            error.FileNotFound => error.PatchFilesMissing,
            else => err,
        };
        const sha = net.sha256File(io, installed) catch |err| return switch (err) {
            error.FileNotFound => error.PatchFilesMissing,
            else => err,
        };
        hash.* = .{ .name = name, .sha256 = try allocator.dupe(u8, &sha) };
    }
    return .{ .files = hashes, .logger_kept = logger_kept, .logger_gone = logger_gone };
}

/// Takes out of `game_folder` each of the `old` patch files (as recorded when they went in) that
/// `new` (the file names just installed) no longer has, as when a server's next version names its
/// files differently. A file is taken out only while it's still the one recorded, so a file the
/// player changed or replaced stays; one already gone is fine. A recorded name with a folder or
/// `..` in it is never touched. Best-effort, after the install is done: it never fails, and
/// returns the names it couldn't check or remove, for a warning.
pub fn removeStale(allocator: std.mem.Allocator, io: std.Io, game_folder: []const u8, old: []const state.FileHash, new: []const []const u8) []const []const u8 {
    const cwd = std.Io.Dir.cwd();
    var left: std.ArrayList([]const u8) = .empty;
    outer: for (old) |file| {
        for (new) |name| if (std.ascii.eqlIgnoreCase(name, file.name)) continue :outer;
        if (std.mem.indexOfAny(u8, file.name, "\\/") != null or std.mem.indexOf(u8, file.name, "..") != null) continue;
        const path = std.fs.path.join(allocator, &.{ game_folder, file.name }) catch break;
        const sha = net.sha256File(io, path) catch |err| {
            if (err != error.FileNotFound) left.append(allocator, file.name) catch break;
            continue;
        };
        if (!std.ascii.eqlIgnoreCase(&sha, file.sha256)) continue;
        cwd.deleteFile(io, path) catch |err| {
            if (err != error.FileNotFound) left.append(allocator, file.name) catch break;
        };
    }
    return left.items;
}

/// Says, for each of `names` (from `removeStale`), that it stayed behind.
pub fn sayStale(events: Events, names: []const []const u8) void {
    for (names) |name| events.say(.warning, "{s} from the previous version couldn't be removed from the game folder; it does no harm, and you can delete it yourself.", .{name});
}

/// Explains that antivirus software probably removed the program `missing` (or, when it
/// isn't known, `remielle.exe`, `thaumiel.dll` or a server program) from `folder`, and how
/// to add exclusions. `root` is the ZZZPSTools folder.
pub fn explainAntivirus(events: Events, folder: []const u8, root: []const u8, missing: ?[]const u8) error{Reported} {
    events.say(.failure, "{s} disappeared from {s}. Antivirus software, such as Windows Security, usually does this.", .{ missing orelse "remielle.exe, thaumiel.dll or a server program", folder });
    antivirusAdvice(events, root);
    return error.Reported;
}

/// `explainAntivirus` for a program that isn't known: the files named are the ones `source`'s
/// patch puts in the game (a server program too), for client `version`. With no `source`, the ones
/// Battle-stats and Upstream have.
pub fn explainAntivirusFor(allocator: std.mem.Allocator, events: Events, folder: []const u8, root: []const u8, source: ?sourcetable.Source, version: []const u8) error{Reported} {
    const named: ?[]const u8 = if (source) |s| sourcetable.missingText(allocator, s, version) catch null else null;
    return explainAntivirus(events, folder, root, named);
}

/// How to stop antivirus software removing files. `root` is the ZZZPSTools folder.
pub fn antivirusAdvice(events: Events, root: []const u8) void {
    events.say(.info, "Add exclusions for the ZZZPSTools folder ({s}) and the game folder, then try again. In Windows Security: Virus & threat protection > Manage settings > Exclusions > Add an exclusion > Folder.", .{root});
}

/// Stops a command that builds or starts ZZZPSTools' programs while Smart App Control is on:
/// it blocks every one of them, and Zig's build runner first. `error.Reported`, explained.
pub fn refuseSmartAppControl(events: Events, setting: win.SmartAppControl) error{Reported}!void {
    if (setting != .on) return;
    events.say(.failure, "Smart App Control is on, and it blocks the programs ZZZPSTools builds on this PC (the server and the patch), so they can't run.", .{});
    events.say(.info, "To use ZZZPSTools, turn Smart App Control off: Windows Security > App & browser control > Smart App Control settings > Off (once it's on, Windows doesn't offer evaluation again). It guards against untrusted apps, so whether to turn it off is up to you. On older versions of Windows 11 it can't be turned back on without reinstalling Windows.", .{});
    return error.Reported;
}

pub const PatchProblem = struct {
    name: []const u8,
    missing: bool,
};

/// The first of the patch `files` (the server's `game_files`) that's missing from `game_folder`
/// or no longer matches `recorded`.
pub fn checkPatch(allocator: std.mem.Allocator, io: std.Io, game_folder: []const u8, files: []const []const u8, recorded: []const state.FileHash) !?PatchProblem {
    for (files) |name| {
        if (try checkFile(allocator, io, game_folder, recorded, name)) |problem| return problem;
    }
    return null;
}

/// Whether patch file `name` is missing from `game_folder` or no longer matches `recorded`.
pub fn checkFile(allocator: std.mem.Allocator, io: std.Io, game_folder: []const u8, recorded: []const state.FileHash, name: []const u8) !?PatchProblem {
    const path = try std.fs.path.join(allocator, &.{ game_folder, name });
    const sha = net.sha256File(io, path) catch |err| switch (err) {
        error.FileNotFound => return .{ .name = name, .missing = true },
        else => |e| return e,
    };
    const expected = for (recorded) |file| {
        if (std.mem.eql(u8, file.name, name)) break file.sha256;
    } else return .{ .name = name, .missing = false };
    if (!std.mem.eql(u8, &sha, expected)) return .{ .name = name, .missing = false };
    return null;
}

const Recorder = @import("events.zig").Recorder;
const logger = @import("logger.zig");
const test_files = @import("sourcetable.zig").of(.battlestats).layouts[0].game_files;

test "ziff versions match by full name, or by number when only a number was recorded" {
    try std.testing.expect(sameVersion("CNBetaWin3.3.4", "CNBetaWin3.3.4"));
    try std.testing.expect(sameVersion("3.3.4", "CNBetaWin3.3.4"));
    try std.testing.expect(!sameVersion("OSPRODWin3.3.4", "CNBetaWin3.3.4"));
    try std.testing.expect(!sameVersion("CNBetaWin3.3.3", "CNBetaWin3.3.4"));
    try std.testing.expect(!sameVersion("3.3.3", "CNBetaWin3.3.4"));
    try std.testing.expect(!sameVersion("", "CNBetaWin3.3.4"));

    // Either side may be the one without its full name.
    try std.testing.expect(sameStep("CNBetaWin3.3.4", "3.3.4"));
    try std.testing.expect(sameStep("3.3.4", "CNBetaWin3.3.4"));
    try std.testing.expect(!sameStep("OSPRODWin3.3.4", "CNBetaWin3.3.4"));
}

test "CN Beta and global clients are told apart" {
    try std.testing.expect(sameClient("CNBetaWin3.3.3", "CNBetaWin3.3.4"));
    try std.testing.expect(!sameClient("CNBetaWin3.3.4", "OSPRODWin3.2.0"));
    try std.testing.expectEqualStrings("CN Beta client", clientKind("CNBetaWin3.3.4"));
    try std.testing.expectEqualStrings("official global client", clientKind("OSPRODWin3.2.0"));
    try std.testing.expectEqualStrings("other client", clientKind("3.3.4"));
}

test "patch files are installed, hashed and checked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try tmp.dir.createDirPath(io, "build/patch");
    try tmp.dir.createDirPath(io, "game");
    try tmp.dir.writeFile(io, .{ .sub_path = "build/patch/remielle.exe", .data = "launcher" });
    try tmp.dir.writeFile(io, .{ .sub_path = "build/patch/thaumiel.dll", .data = "patch" });
    try tmp.dir.writeFile(io, .{ .sub_path = "build/patch/thaumiel.pdb", .data = "not installed" });
    const game = try std.fs.path.join(allocator, &.{ root, "game" });

    const hashes = (try installPatch(allocator, io, try std.fs.path.join(allocator, &.{ root, "build", "patch" }), game, test_files, null)).files;
    try std.testing.expectEqual(@as(usize, 2), hashes.len);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "game/thaumiel.pdb", .{}));
    try std.testing.expectEqual(@as(?PatchProblem, null), try checkPatch(allocator, io, game, test_files, hashes));

    try tmp.dir.writeFile(io, .{ .sub_path = "game/thaumiel.dll", .data = "changed" });
    const changed = (try checkPatch(allocator, io, game, test_files, hashes)).?;
    try std.testing.expectEqualStrings("thaumiel.dll", changed.name);
    try std.testing.expect(!changed.missing);

    try tmp.dir.deleteFile(io, "game/remielle.exe");
    try std.testing.expect((try checkPatch(allocator, io, game, test_files, hashes)).?.missing);
}

test "installPatch says when a kept logger is missing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try tmp.dir.createDirPath(io, "patch");
    try tmp.dir.createDirPath(io, "game");
    try tmp.dir.writeFile(io, .{ .sub_path = "patch/remielle.exe", .data = "launcher" });
    try tmp.dir.writeFile(io, .{ .sub_path = "patch/thaumiel.dll", .data = "patch" });
    const patch = try std.fs.path.join(allocator, &.{ base, "patch" });
    const folder = try std.fs.path.join(allocator, &.{ base, "game" });

    const gone = try installPatch(allocator, io, patch, folder, test_files, "hash");
    try std.testing.expect(gone.logger_gone);
    try std.testing.expect(!gone.logger_kept);
    try std.testing.expectEqualStrings("patch", try tmp.dir.readFileAlloc(io, "game/thaumiel.dll", allocator, .limited(16)));

    try tmp.dir.writeFile(io, .{ .sub_path = "game/thaumiel.dll", .data = "something else" });
    try std.testing.expect(!(try installPatch(allocator, io, patch, folder, test_files, "hash")).logger_gone);

    try tmp.dir.deleteFile(io, "game/thaumiel.dll");
    try std.testing.expect(!(try installPatch(allocator, io, patch, folder, test_files, null)).logger_gone);
}

test "a kept logger is left in the game folder, and anything else is replaced" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try tmp.dir.createDirPath(io, "build/patch");
    try tmp.dir.createDirPath(io, "game");
    try tmp.dir.writeFile(io, .{ .sub_path = "build/patch/remielle.exe", .data = "launcher" });
    try tmp.dir.writeFile(io, .{ .sub_path = "build/patch/thaumiel.dll", .data = "patch" });
    const patch = try std.fs.path.join(allocator, &.{ root, "build", "patch" });
    const game = try std.fs.path.join(allocator, &.{ root, "game" });
    const dll = try logger.fakeDll(allocator, &.{ "capture_battle_awake", "capture_battle_destroy" });
    try tmp.dir.writeFile(io, .{ .sub_path = "game/thaumiel.dll", .data = dll });
    const sha = try net.sha256File(io, try std.fs.path.join(allocator, &.{ game, "thaumiel.dll" }));

    const kept = try installPatch(allocator, io, patch, game, test_files, &sha);
    try std.testing.expect(kept.logger_kept);
    try std.testing.expectEqualSlices(u8, dll, try tmp.dir.readFileAlloc(io, "game/thaumiel.dll", allocator, .limited(1 << 20)));
    try std.testing.expectEqualStrings("launcher", try tmp.dir.readFileAlloc(io, "game/remielle.exe", allocator, .limited(64)));
    for (kept.files) |file| {
        if (std.mem.eql(u8, file.name, "thaumiel.dll")) try std.testing.expectEqualStrings(&sha, file.sha256);
    }

    try tmp.dir.writeFile(io, .{ .sub_path = "game/thaumiel.dll", .data = "other" });
    const replaced = try installPatch(allocator, io, patch, game, test_files, &sha);
    try std.testing.expect(!replaced.logger_kept);
    try std.testing.expectEqualStrings("patch", try tmp.dir.readFileAlloc(io, "game/thaumiel.dll", allocator, .limited(64)));

    try tmp.dir.writeFile(io, .{ .sub_path = "game/thaumiel.dll", .data = dll });
    const normal = try installPatch(allocator, io, patch, game, test_files, null);
    try std.testing.expect(!normal.logger_kept);
    try std.testing.expectEqualStrings("patch", try tmp.dir.readFileAlloc(io, "game/thaumiel.dll", allocator, .limited(64)));
}

test "a record of an update in progress that can't be read is explained, not hidden" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });

    // Nothing was stopped: nothing is said.
    var quiet: Recorder = .init(allocator, &.{});
    try refuseUnfinished(io, quiet.events(), folder);
    try std.testing.expectEqual(@as(?zift.UnfinishedKind, null), try unfinishedKind(io, quiet.events(), folder));
    try std.testing.expectEqual(@as(usize, 0), quiet.log.written().len);

    try tmp.dir.writeFile(io, .{ .sub_path = ".zift-package-update", .data = "not a record" });
    const plain = "failure: The record of a game update in progress (.zift-package-update in the game folder) is damaged. Install the game again, or delete that file if you're sure the last update finished.";
    var refused: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, refuseUnfinished(io, refused.events(), folder));
    try std.testing.expect(refused.saw(plain));
    try std.testing.expect(refused.noted("error behind that message: InvalidPackageMarker"));
    var asked: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, unfinishedKind(io, asked.events(), folder));
    try std.testing.expect(asked.saw(plain));
}

test "the antivirus explanation names each server's own files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var upstream: Recorder = .init(allocator, &.{});
    try std.testing.expectEqual(error.Reported, explainAntivirusFor(allocator, upstream.events(), "C:\\games", "C:\\zzz", .battlestats, "CNBetaWin3.5.2"));
    try std.testing.expect(upstream.saw("failure: remielle.exe, thaumiel.dll or a server program disappeared from C:\\games."));
    var kaysan: Recorder = .init(allocator, &.{});
    try std.testing.expectEqual(error.Reported, explainAntivirusFor(allocator, kaysan.events(), "C:\\games", "C:\\zzz", .kaysanrooms, "CNBetaWin3.5.2"));
    try std.testing.expect(kaysan.saw("failure: kaysan.exe, kaysan_base_352.dll, kaysan_ui_352.dll or a server program disappeared from C:\\games."));
    try std.testing.expect(!kaysan.saw("remielle.exe"));
    // No digits in the version: the launcher alone, never `{digits}`.
    var bare: Recorder = .init(allocator, &.{});
    try std.testing.expectEqual(error.Reported, explainAntivirusFor(allocator, bare.events(), "C:\\games", "C:\\zzz", .kaysanrooms_no_voices, "CNBetaWin"));
    try std.testing.expect(bare.saw("failure: kaysan.exe or a server program disappeared from C:\\games."));
    try std.testing.expect(!bare.saw("{digits}"));
    var unknown: Recorder = .init(allocator, &.{});
    try std.testing.expectEqual(error.Reported, explainAntivirusFor(allocator, unknown.events(), "C:\\games", "C:\\zzz", null, ""));
    try std.testing.expect(unknown.saw("failure: remielle.exe, thaumiel.dll or a server program disappeared from C:\\games."));
}

test "a build without its patch files can't be installed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try tmp.dir.createDirPath(io, "build/patch");
    try tmp.dir.createDirPath(io, "game");
    try tmp.dir.writeFile(io, .{ .sub_path = "build/patch/remielle.exe", .data = "launcher" });
    try std.testing.expectError(error.PatchFilesMissing, installPatch(allocator, io, try std.fs.path.join(allocator, &.{ root, "build", "patch" }), try std.fs.path.join(allocator, &.{ root, "game" }), test_files, null));
}

test "removeStale leaves any recorded name with a folder or .. in it, and says what it couldn't remove" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try tmp.dir.createDirPath(io, "game/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.dll", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "game/sub/inside.dll", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "game/old.dll", .data = "x" });
    try tmp.dir.createDirPath(io, "game/held.dll"); // can't be hashed or deleted as a file
    const sha = try net.sha256File(io, try std.fs.path.join(allocator, &.{ root, "outside.dll" }));
    const old = [_]state.FileHash{
        .{ .name = "..\\outside.dll", .sha256 = &sha },
        .{ .name = "../outside.dll", .sha256 = &sha },
        .{ .name = "sub\\inside.dll", .sha256 = &sha },
        .{ .name = "sub/inside.dll", .sha256 = &sha },
        .{ .name = "old.dll", .sha256 = &sha },
        .{ .name = "held.dll", .sha256 = &sha },
        .{ .name = "kept.exe", .sha256 = &sha },
    };
    const game_folder = try std.fs.path.join(allocator, &.{ root, "game" });
    const left = removeStale(allocator, io, game_folder, &old, &.{"kept.exe"});
    try std.testing.expectEqual(@as(usize, 1), left.len);
    try std.testing.expectEqualStrings("held.dll", left[0]);
    _ = try tmp.dir.statFile(io, "outside.dll", .{});
    _ = try tmp.dir.statFile(io, "game/sub/inside.dll", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "game/old.dll", .{}));
}
