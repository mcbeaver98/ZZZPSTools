//! The client pin: a server whose commits pin the game's `GameAssembly.dll` (Kaysanrooms) is
//! installed only into a game whose file is that one. The pin is the SHA-256 in a script at the
//! root of the server's repo (`sourcetable.Description.client_pin`).

const std = @import("std");
const catalog = @import("catalog.zig");
const events_mod = @import("events.zig");
const net = @import("net.zig");
const sourcetable = @import("sourcetable.zig");

/// The game's file the pin names, in the game folder.
pub const game_assembly = "GameAssembly.dll";

/// Why a game isn't the one a pinned commit needs.
pub const Problem = union(enum) {
    /// The commit's pin script is missing, or names no pin.
    no_pin,
    /// The game is another client version: its version.
    other_version: []const u8,
    no_game_assembly,
    /// The game's GameAssembly.dll isn't the pinned file.
    other_file,
};

const marker = "$pin='";

/// The pin in `text`, a pin script as its author writes it: the 64 hex characters between
/// `$pin='` and `'` on any line, after an optional UTF-8 BOM, upper-cased. Null without one.
pub fn parse(text: []const u8) ?[64]u8 {
    const body = if (std.mem.startsWith(u8, text, "\xEF\xBB\xBF")) text[3..] else text;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        const at = std.mem.indexOf(u8, line, marker) orelse continue;
        const rest = line[at + marker.len ..];
        if (rest.len < 65 or rest[64] != '\'') continue;
        var pin: [64]u8 = undefined;
        for (rest[0..64], &pin) |c, *out| {
            if (!std.ascii.isHex(c)) break;
            out.* = std.ascii.toUpper(c);
        } else return pin;
    }
    return null;
}

/// What stops the game in `game_folder` (version `game_version`) from taking a commit for
/// `wanted` whose pin script reads `pin_text` (null when it's missing). Null when nothing does.
/// Another version first, then no pin, then the game's GameAssembly.dll.
pub fn problem(allocator: std.mem.Allocator, io: std.Io, game_folder: []const u8, game_version: []const u8, wanted: []const u8, pin_text: ?[]const u8) !?Problem {
    if (!std.mem.eql(u8, catalog.numberPart(game_version), catalog.numberPart(wanted))) return .{ .other_version = game_version };
    const pin = parse(pin_text orelse return .no_pin) orelse return .no_pin;
    const path = try std.fs.path.join(allocator, &.{ game_folder, game_assembly });
    defer allocator.free(path);
    const actual = net.sha256File(io, path) catch |err| switch (err) {
        error.FileNotFound => return .no_game_assembly,
        else => |e| return e,
    };
    if (!std.ascii.eqlIgnoreCase(&actual, &pin)) return .other_file;
    return null;
}

/// Checks the game in `game_folder` (version `game_version`) against the pin in the downloaded
/// source in `source_dir`, for `selection`'s server. Returns at once for a server with no pin.
/// A problem is said (`refuse`) and is `error.Reported`.
pub fn checkGame(allocator: std.mem.Allocator, io: std.Io, events: events_mod.Events, source_dir: []const u8, game_folder: []const u8, game_version: []const u8, selection: catalog.Entry) !void {
    const pattern = sourcetable.of(selection.source).client_pin orelse return;
    const pin_file = try sourcetable.named(allocator, pattern, selection.client_version);
    const path = try std.fs.path.join(allocator, &.{ source_dir, pin_file });
    const text: ?[]const u8 = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => |e| return e,
    };
    const found = try problem(allocator, io, game_folder, game_version, selection.client_version, text) orelse return;
    return refuse(events, selection.source, selection.client_version, game_folder, selection.server.commit, pin_file, found);
}

/// Says why `found` keeps `source`'s `commit` out of the game in `game_folder`. `pin_file`:
/// the commit's pin script, relative to its repo's root.
pub fn refuse(events: events_mod.Events, source: catalog.Source, wanted: []const u8, game_folder: []const u8, commit: []const u8, pin_file: []const u8, found: Problem) error{Reported} {
    const name = source.name();
    switch (found) {
        .other_file => {
            events.say(.failure, "This {s} commit works only with the {s} game whose GameAssembly.dll its author pinned, and the one in {s} is a different file, so nothing was changed.", .{ name, wanted, game_folder });
            events.say(.info, "Use the game client this commit was made for, or run Setup again and pick an older commit under Version > \"An older commit...\" that fits your game.", .{});
        },
        .no_pin => {
            events.say(.failure, "{s} commit {s} doesn't say which GameAssembly.dll it needs (its {s} is missing or has no pin), so it can't be installed.", .{ name, commit[0..@min(12, commit.len)], pin_file });
            events.say(.info, "Pick another commit.", .{});
        },
        .no_game_assembly => events.say(.failure, "The game in {s} has no GameAssembly.dll, so it can't be checked against this {s} commit.", .{ game_folder, name }),
        .other_version => |version| events.say(.failure, "This {s} commit is for {s}, but the game in {s} is {s}, so nothing was changed.", .{ name, wanted, game_folder, version }),
    }
    return error.Reported;
}

const testing = @import("testing.zig");
const Recorder = events_mod.Recorder;

/// The upper-case SHA-256 of `data`, as a pin script names it.
fn pinOf(data: []const u8) [64]u8 {
    var digest: [net.Sha256.digest_length]u8 = undefined;
    net.Sha256.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .upper);
}

test "the pin is read as the author writes it" {
    const lower = "e34a0c1d2b3f4a5b6c7d8e9f00112233445566778899aabbccddeeff0011b658";
    const upper = "E34A0C1D2B3F4A5B6C7D8E9F00112233445566778899AABBCCDDEEFF0011B658";
    const parsed = parse("\xEF\xBB\xBFparam()\r\n$pin='" ++ lower ++ "'\r\n") orelse return error.NoPin;
    try std.testing.expectEqualStrings(upper, &parsed);
    const already = parse("# x\n$pin='" ++ upper ++ "'\n") orelse return error.NoPin;
    try std.testing.expectEqualStrings(upper, &already);
    try std.testing.expect(parse("$pin='abc'\r\n") == null);
    try std.testing.expect(parse("pin='" ++ upper ++ "'\r\n") == null);
    try std.testing.expect(parse("") == null);
}

test "a game is checked against the pin" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "game" });
    try testing.writeKaysanGame(allocator, io, folder, "CNBetaWin3.5.2", testing.game_assembly_352);
    const script = try std.fmt.allocPrint(allocator, "\xEF\xBB\xBFparam()\r\n$pin='{s}'\r\n", .{&pinOf(testing.game_assembly_352)});

    try std.testing.expectEqual(@as(?Problem, null), try problem(allocator, io, folder, "CNBetaWin3.5.2", "CNBetaWin3.5.2", script));
    try std.testing.expectEqual(@as(?Problem, .no_pin), try problem(allocator, io, folder, "CNBetaWin3.5.2", "CNBetaWin3.5.2", null));
    const older = (try problem(allocator, io, folder, "CNBetaWin3.5.1", "3.5.2", script)) orelse return error.NoProblem;
    try std.testing.expectEqualStrings("CNBetaWin3.5.1", older.other_version);

    try tmp.dir.writeFile(io, .{ .sub_path = "game/GameAssembly.dll", .data = testing.game_assembly_351 });
    try std.testing.expectEqual(@as(?Problem, .other_file), try problem(allocator, io, folder, "CNBetaWin3.5.2", "CNBetaWin3.5.2", script));
    try tmp.dir.deleteFile(io, "game/GameAssembly.dll");
    try std.testing.expectEqual(@as(?Problem, .no_game_assembly), try problem(allocator, io, folder, "CNBetaWin3.5.2", "CNBetaWin3.5.2", script));
}

test "each pin problem is said plainly, naming the server" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const commit = testing.kaysan_commit;
    const pin_file = "scripts/Install-ClientPatch352.ps1";
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectEqual(error.Reported, refuse(recorder.events(), .kaysanrooms, "CNBetaWin3.5.2", "D:\\Game", commit, pin_file, .other_file));
    try std.testing.expectEqual(error.Reported, refuse(recorder.events(), .kaysanrooms, "CNBetaWin3.5.2", "D:\\Game", commit, pin_file, .no_pin));
    try std.testing.expectEqual(error.Reported, refuse(recorder.events(), .kaysanrooms, "CNBetaWin3.5.2", "D:\\Game", commit, pin_file, .no_game_assembly));
    try std.testing.expectEqual(error.Reported, refuse(recorder.events(), .kaysanrooms, "CNBetaWin3.5.2", "D:\\Game", commit, pin_file, .{ .other_version = "CNBetaWin3.5.1" }));
    try std.testing.expect(recorder.saw("failure: This Kaysanrooms commit works only with the CNBetaWin3.5.2 game whose GameAssembly.dll its author pinned, and the one in D:\\Game is a different file, so nothing was changed.\n"));
    try std.testing.expect(recorder.saw("info: Use the game client this commit was made for, or run Setup again and pick an older commit under Version > \"An older commit...\" that fits your game.\n"));
    try std.testing.expect(recorder.saw("failure: Kaysanrooms commit " ++ testing.kaysan_commit[0..12] ++ " doesn't say which GameAssembly.dll it needs (its scripts/Install-ClientPatch352.ps1 is missing or has no pin), so it can't be installed.\n"));
    try std.testing.expect(recorder.saw("info: Pick another commit.\n"));
    try std.testing.expect(recorder.saw("failure: The game in D:\\Game has no GameAssembly.dll, so it can't be checked against this Kaysanrooms commit.\n"));
    try std.testing.expect(recorder.saw("failure: This Kaysanrooms commit is for CNBetaWin3.5.2, but the game in D:\\Game is CNBetaWin3.5.1, so nothing was changed.\n"));
}
