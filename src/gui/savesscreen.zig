//! The Saves screen's engine side (gui-design spec 10): the players and their last saves, read by
//! a look, and Import a save as the window's task. The page only draws what `facts` gives it.

const std = @import("std");
const importsave = @import("../importsave.zig");
const log = @import("../log.zig");
const players_mod = @import("../players.zig");
const servers = @import("../servers.zig");
const setup = @import("../setup.zig");
const state_mod = @import("../state.zig");
const words = @import("../words.zig");
const net = @import("../net.zig");
const menu = @import("menu.zig");
const worker = @import("worker.zig");

/// The import task's title, for the command table and its log heading.
pub const import_title = "Importing a save";

const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

/// "5 Nov, 00:26"; "5 Nov 2025, 00:26" when `when.year` isn't `this_year`.
pub fn savedText(allocator: std.mem.Allocator, when: log.Time, this_year: u16) ![]const u8 {
    const month = months[(@max(when.month, 1) - 1) % months.len];
    if (when.year == this_year) {
        return std.fmt.allocPrint(allocator, "{d} {s}, {d:0>2}:{d:0>2}", .{ when.day, month, when.hour, when.minute });
    }
    return std.fmt.allocPrint(allocator, "{d} {s} {d}, {d:0>2}:{d:0>2}", .{ when.day, month, when.year, when.hour, when.minute });
}

const Row = struct {
    uid: u32,
    title: []const u8,
    note: []const u8,
    saved: bool,
};

const Problem = struct {
    text: []const u8,
    reason: []const u8,
};

const Import = struct {
    off: ?[]const u8,
    note: ?[]const u8,
};

const nobody_text = "Nobody has logged in to this server yet.";
const not_set_up_text = "ZZZPSTools isn't set up yet.";
const cant_read_text = "Can't read the list of players.";
const note_with_players = "The save it replaces is kept in the backups folder first.";
const note_with_nobody = "There's no player to import it for yet. Log in once with the account you want it for, close the game, then import it.";

/// The `saves.facts` look's reply: the players of the active server, why Import is off (or
/// null) and where the servers run. A damaged state.zon reads as not set up, as the menu reads it.
pub fn facts(look: worker.Look, _: std.json.Value) ![]const u8 {
    const a = look.allocator;
    var root = try std.Io.Dir.cwd().openDir(look.io, look.layout.root, .{});
    defer root.close(look.io);
    const current = state_mod.load(a, look.io, root) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => state_mod.State{},
    };
    const busy = try menu.busyReason(a, look.servers, look.task_label);

    var rows: []const Row = &.{};
    var empty: ?[]const u8 = null;
    var problem: ?Problem = null;
    if (current.active) |active| {
        if (servers.accounts(a, look.io, look.layout, active.selection)) |found| {
            rows = try rowsFor(look, found);
            if (rows.len == 0) empty = nobody_text;
        } else |err| switch (err) {
            error.OutOfMemory => return err,
            else => problem = try problemOf(a, err, look.net.lastFailure()),
        }
    } else empty = not_set_up_text;

    const off: ?[]const u8 = if (busy) |why| why else if (current.active == null) not_set_up_text else if (problem) |p| p.text else if (rows.len == 0) nobody_text else null;
    // Only what's proven: the nobody note needs a server set up whose list was read.
    const note: ?[]const u8 = if (rows.len > 0) note_with_players else if (empty != null and current.active != null) note_with_nobody else null;
    return std.json.Stringify.valueAlloc(a, .{
        .set_up = current.active != null,
        .servers = @tagName(look.servers),
        .busy = busy,
        .players = rows,
        .empty = empty,
        .problem = problem,
        .@"import" = Import{ .off = off, .note = note },
    }, .{});
}

/// The list can't be read: the words, and the reason (the command line's own words for an error
/// with no wording, naming it).
fn problemOf(a: std.mem.Allocator, err: anyerror, failure: ?*const net.Failure) !Problem {
    const reason = try words.reasonText(a, err, failure) orelse try std.fmt.allocPrint(a, "Something unexpected went wrong. If it keeps happening, report it with this code: {s}", .{@errorName(err)});
    return .{ .text = cant_read_text, .reason = reason };
}

fn rowsFor(look: worker.Look, found: []const players_mod.Player) ![]const Row {
    const a = look.allocator;
    const this_year = look.system.localTime(look.now).year;
    const rows = try a.alloc(Row, found.len);
    for (found, rows) |player, *row| {
        const name = player.username orelse "(name unknown)";
        row.* = .{
            .uid = player.uid,
            .title = try std.fmt.allocPrint(a, "UID {d} · {s}", .{ player.uid, name }),
            .note = "No save yet",
            .saved = player.save != null,
        };
        if (player.save) |save| {
            var buffer: [32]u8 = undefined;
            const when = try savedText(a, look.system.localTime(save.modified), this_year);
            row.note = try std.fmt.allocPrint(a, "Last saved {s} · {s}", .{ when, words.size(&buffer, save.bytes) });
        }
    }
    return rows;
}

/// Import a save: `importsave.run`, asking for the file as an import with none named does.
pub fn importTask(ctx: setup.Context, args: std.json.Value) !void {
    switch (args) {
        .null => {},
        .object => |object| if (object.count() != 0) return error.NotUnderstood,
        else => return error.NotUnderstood,
    }
    return importsave.run(ctx, null);
}

const settingsfile = @import("settingsfile.zig");
const Recorder = @import("../events.zig").Recorder;
const World = setup.World;
const changes_mod = @import("changes.zig");

fn lookAt(world: *World, running: menu.Servers, task_label: ?[]const u8) worker.Look {
    return .{
        .allocator = world.allocator,
        .io = std.testing.io,
        .layout = .{ .root = world.root },
        .system = world.system.system(),
        .settings = settingsfile.Settings{},
        .servers = running,
        .task_label = task_label,
        .version = "0.1.0",
        .net = world.fake.net(),
        .now = world.now,
        .newer_release = null,
        .changes = &changes_mod.idle_for_tests,
    };
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("\n== expected to find ==\n{s}\n== in ==\n{s}\n==\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

/// Made-up accounts who have logged in, each of `saved` with a 15-byte save.
fn withPlayers(allocator: std.mem.Allocator, accounts: []const u64, saved: []const u32) !*World {
    const io = std.testing.io;
    const world = try World.init(allocator);
    _ = try world.installed();
    try world.tmp.dir.createDirPath(io, "ZZZPSTools/data");
    var data = try world.tmp.dir.openDir(io, "ZZZPSTools/data", .{});
    defer data.close(io);
    try players_mod.writeSample(io, data, accounts, &.{ "tester", "friend" });
    for (saved) |uid| {
        try data.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(allocator, "Persistent/LocalStorage/USD_{d}.bin", .{uid}), .data = try std.fmt.allocPrint(allocator, "old save of {d}", .{uid}) });
    }
    return world;
}

test "last saved reads like the mock-up, with the year only when it isn't this one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("5 Nov, 00:26", try savedText(a, .{ .year = 2026, .month = 11, .day = 5, .hour = 0, .minute = 26 }, 2026));
    try std.testing.expectEqualStrings("5 Nov 2026, 00:26", try savedText(a, .{ .year = 2026, .month = 11, .day = 5, .hour = 0, .minute = 26 }, 2027));
    try std.testing.expectEqualStrings("9 Jan, 07:05", try savedText(a, .{ .year = 2026, .month = 1, .day = 9, .hour = 7, .minute = 5 }, 2026));
}

test "Saves lists the players with their last save in local time, or says nobody has logged in" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const world = try withPlayers(a, &.{ 1, 2, 3 }, &.{666});
    defer world.deinit();

    const stat = try world.tmp.dir.statFile(io, "ZZZPSTools/data/Persistent/LocalStorage/USD_666.bin", .{});
    const when = world.system.system().localTime(stat.mtime.toSeconds());
    const this_year = world.system.system().localTime(world.now).year;
    const note = try std.fmt.allocPrint(a, "\"note\":\"Last saved {s} · 15 bytes\"", .{try savedText(a, when, this_year)});

    const got = try facts(lookAt(world, .stopped, null), .null);
    try expectContains(got, "\"title\":\"UID 666 · tester\"");
    try expectContains(got, note);
    try expectContains(got, "\"title\":\"UID 667 · friend\",\"note\":\"No save yet\",\"saved\":false");
    try expectContains(got, "\"title\":\"UID 668 · (name unknown)\"");
    try expectContains(got, "\"set_up\":true");
    try expectContains(got, "\"empty\":null");
    try expectContains(got, "\"import\":{\"off\":null,\"note\":\"The save it replaces is kept in the backups folder first.\"}");

    // Nobody has logged in.
    const bare = try World.init(a);
    defer bare.deinit();
    _ = try bare.installed();
    const none = try facts(lookAt(bare, .stopped, null), .null);
    try expectContains(none, "\"players\":[]");
    try expectContains(none, "\"empty\":\"Nobody has logged in to this server yet.\"");
    try expectContains(none, "\"import\":{\"off\":\"Nobody has logged in to this server yet.\",\"note\":\"There's no player to import it for yet. Log in once with the account you want it for, close the game, then import it.\"}");

    // Nothing set up.
    const fresh = try World.init(a);
    defer fresh.deinit();
    const unset = try facts(lookAt(fresh, .stopped, null), .null);
    try expectContains(unset, "\"set_up\":false");
    try expectContains(unset, "\"empty\":\"ZZZPSTools isn't set up yet.\"");
    try expectContains(unset, "\"import\":{\"off\":\"ZZZPSTools isn't set up yet.\",\"note\":null}");

    // A damaged state.zon reads as not set up.
    try fresh.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/state.zon", .data = "this is not a state file" });
    try expectContains(try facts(lookAt(fresh, .stopped, null), .null), "\"set_up\":false");
}

test "Import is off while the servers or a task run, with the reason" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withPlayers(a, &.{1}, &.{666});
    defer world.deinit();

    const here = try facts(lookAt(world, .here, null), .null);
    try expectContains(here, "\"busy\":\"The servers are running. Stop them on Play first.\"");
    try expectContains(here, "\"import\":{\"off\":\"The servers are running. Stop them on Play first.\"");
    const terminal = try facts(lookAt(world, .terminal, null), .null);
    try expectContains(terminal, "\"servers\":\"terminal\"");
    try expectContains(terminal, "\"import\":{\"off\":\"The servers are running. Stop them in the command-line window they were started from first.\"");
    const running = try facts(lookAt(world, .stopped, "Update"), .null);
    try expectContains(running, "\"busy\":\"Update is running. Wait for it to finish first.\"");
    try expectContains(running, "\"import\":{\"off\":\"Update is running. Wait for it to finish first.\"");
}

test "a damaged account list says why, and Import is off" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withPlayers(a, &.{1}, &.{666});
    defer world.deinit();
    try world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ZZZPSTools/data/Persistent/LocalStorage/GENERAL_DATA.bin", .data = "short" });

    const got = try facts(lookAt(world, .stopped, null), .null);
    try expectContains(got, "\"problem\":{\"text\":\"Can't read the list of players.\",\"reason\":\"The server's account list (data\\\\Persistent\\\\LocalStorage\\\\GENERAL_DATA.bin) is damaged.\"}");
    try expectContains(got, "\"players\":[]");
    try expectContains(got, "\"empty\":null");
    try expectContains(got, "\"import\":{\"off\":\"Can't read the list of players.\",\"note\":null}");
}

test "the import task asks for its file, as an import with none named" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withPlayers(a, &.{1}, &.{666});
    defer world.deinit();
    // The least a save can hold: its first section.
    const imported = "\x0a\x02\x08\x01";
    try world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "USD_700.bin", .data = imported });

    var recorder: Recorder = .init(a, &.{ .{ .text = try world.at("USD_700.bin") }, .{ .yes_no = true } });
    try importTask(world.context(&recorder), .null);
    try std.testing.expect(recorder.asked("Save file (USD_<number>.bin)"));
    const got = try world.tmp.dir.readFileAlloc(std.testing.io, "ZZZPSTools/data/Persistent/LocalStorage/USD_666.bin", a, .limited(1024));
    try std.testing.expectEqualStrings(imported, got);

    var named: std.json.ObjectMap = .empty;
    try named.put(a, "file", .{ .string = "x" });
    var untouched: Recorder = .init(a, &.{});
    try std.testing.expectError(error.NotUnderstood, importTask(world.context(&untouched), .{ .object = named }));
    try importTaskEmptyObject(world, a);
}

fn importTaskEmptyObject(world: *World, a: std.mem.Allocator) !void {
    var recorder: Recorder = .init(a, &.{ .{ .text = try world.at("USD_700.bin") }, .{ .yes_no = true } });
    try importTask(world.context(&recorder), .{ .object = .empty });
}

test "a list that can't be read for no worded reason gives the error's code" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try problemOf(a, error.SomethingOdd, null);
    try std.testing.expectEqualStrings("Can't read the list of players.", got.text);
    try std.testing.expectEqualStrings("Something unexpected went wrong. If it keeps happening, report it with this code: SomethingOdd", got.reason);
}
