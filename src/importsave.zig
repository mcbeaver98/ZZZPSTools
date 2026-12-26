//! `ZZZPSTools import-save <file>`: put a save file in place of a player's save (spec
//! section 9.3), keeping the save it replaces in `backups/`. The window runs the same `run`
//! with no file named and gets a file question instead.

const std = @import("std");
const zift = @import("zift");
const layout_mod = @import("layout.zig");
const lock = @import("lock.zig");
const players = @import("players.zig");
const savefile = @import("savefile.zig");
const servers = @import("servers.zig");
const livesetup = @import("livesetup.zig");
const setup = @import("setup.zig");
const state_mod = @import("state.zig");
const unlock = @import("unlock.zig");
const words = @import("words.zig");

/// The window's file question for a save (the command line always names the file).
pub const save_label = "Save file (USD_<number>.bin)";
pub const save_hint: zift.PathHint = .{ .kind = .file, .types = &.{".bin"} };

/// `file` null: asked with `setup.askPath(ctx, save_label, save_hint)` once there's a player to
/// import it for. The command line always passes one, so its order and lines don't change.
pub fn run(ctx: setup.Context, file: ?[]const u8) !void {
    const io = ctx.io;
    var root = try std.Io.Dir.cwd().openDir(io, ctx.layout.root, .{});
    defer root.close(io);
    var current = try state_mod.load(ctx.allocator, io, root);
    const active = current.active orelse {
        ctx.events.say(.failure, "ZZZPSTools isn't set up yet. Run `ZZZPSTools setup` first.", .{});
        return error.Reported;
    };
    // While the servers run, the game server would write over the import when the player
    // disconnects. The lock refuses then.
    try servers.takeLockFor(setup.lockContext(ctx, current), root, &current, .import_save);
    defer lock.release(ctx.allocator, io, root, ctx.program.pid);
    try livesetup.settle(ctx.allocator, io, ctx.events, ctx.system, current);

    var path: []const u8 = "";
    if (file) |named| {
        path = try layout_mod.cleanPath(ctx.allocator, io, named);
        try checkFile(ctx, path, false);
    }
    const accounts = try servers.accounts(ctx.allocator, io, ctx.layout, active.selection);
    if (accounts.len == 0) {
        ctx.events.say(.failure, "Nobody has logged in to this server yet, so there's no player to import the save for.", .{});
        ctx.events.say(.info, "Log in once with the account you want it for, close the game, then run import-save again.", .{});
        return error.Reported;
    }
    if (file == null) {
        path = try setup.askPath(ctx, save_label, save_hint);
        try checkFile(ctx, path, true);
    }
    const player = try pickPlayer(ctx, accounts) orelse return error.Aborted;
    if (player.save == null) {
        ctx.events.say(.failure, "UID {d} has no save yet: that account hasn't been saved on this server.", .{player.uid});
        ctx.events.say(.info, "Log in once with it, close the game, then run import-save again. Otherwise its first login would overwrite the imported save.", .{});
        return error.Reported;
    }

    var data = try root.openDir(io, "data", .{});
    defer data.close(io);
    var backups = try root.createDirPathOpen(io, "backups", .{});
    defer backups.close(io);
    const save = try players.savePath(ctx.allocator, player.uid);
    const backup = try players.backupSave(ctx.allocator, io, data, backups, player.uid, ctx.now);
    ctx.events.hint(.changing);
    try std.Io.Dir.cwd().copyFile(path, data, save, io, .{});
    ctx.events.say(.success, "Imported {s} as UID {d}'s save. The save it replaced is in backups\\{s}.", .{ std.fs.path.basename(path), player.uid, backup });
    try unlock.offerOne(setup.unlockContext(ctx, active.selection), player.uid);
}

/// Refuses what can't be a save: a missing file, a folder, an empty file. Warns about a
/// file not named like a save. `backups_too`: the window's import also takes ZZZPSTools' own
/// backups (how a save is restored), the owner's choice of 2026-11-18; the command line keeps
/// its warning. A file that can't be read as a save is asked about: `error.Aborted` for No.
fn checkFile(ctx: setup.Context, path: []const u8, backups_too: bool) !void {
    const stat = std.Io.Dir.cwd().statFile(ctx.io, path, .{}) catch |err| {
        ctx.events.say(.failure, "Can't open {s}.", .{path});
        words.report(ctx.events, err);
        return error.Reported;
    };
    if (stat.kind != .file) {
        ctx.events.say(.failure, "{s} is a folder, not a save file.", .{path});
        return error.Reported;
    }
    if (stat.size == 0) {
        ctx.events.say(.failure, "{s} is empty, so it can't be a save.", .{path});
        return error.Reported;
    }
    const name = std.fs.path.basename(path);
    if (!looksLikeSave(name) and !(backups_too and looksLikeBackup(name)))
        ctx.events.say(.warning, "{s} isn't named like a save (USD_<number>.bin). Check it's the file you meant.", .{name});
    if (try readsAsSave(ctx, path)) return;
    ctx.events.say(.warning, "{s} can't be read as a save, so the server may not be able to use it.", .{name});
    if (!try ctx.events.prompter.yesNo("Import it anyway?", false)) return error.Aborted;
}

/// Whether the file at `path` can be read as a player's save (`savefile.isSave`). One too big to be
/// one can't.
fn readsAsSave(ctx: setup.Context, path: []const u8) !bool {
    const bytes = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.allocator, .limited(savefile.max_bytes)) catch |err| switch (err) {
        error.StreamTooLong => return false,
        error.OutOfMemory => return err,
        else => {
            ctx.events.say(.failure, "Can't open {s}.", .{path});
            words.report(ctx.events, err);
            return error.Reported;
        },
    };
    defer ctx.allocator.free(bytes);
    return savefile.isSave(ctx.allocator, bytes);
}

/// Whether `name` is named like a save: `USD_<number>.bin`.
fn looksLikeSave(name: []const u8) bool {
    if (!std.ascii.startsWithIgnoreCase(name, "USD_") or !std.ascii.endsWithIgnoreCase(name, ".bin")) return false;
    const number = name[4 .. name.len - 4];
    if (number.len == 0) return false;
    for (number) |char| if (!std.ascii.isDigit(char)) return false;
    return true;
}

/// Whether `name` is one of ZZZPSTools' own backups: `USD_<number>-<YYYY-MM-DD_HH-MM-SS>.bin`,
/// with `-<number>` before `.bin` when that name was taken.
fn looksLikeBackup(name: []const u8) bool {
    if (!std.ascii.startsWithIgnoreCase(name, "USD_") or !std.ascii.endsWithIgnoreCase(name, ".bin")) return false;
    const middle = name[4 .. name.len - 4];
    const dash = std.mem.indexOfScalar(u8, middle, '-') orelse return false;
    if (!allDigits(middle[0..dash])) return false;
    const stamp = middle[dash + 1 ..];
    // YYYY-MM-DD_HH-MM-SS
    const shape = "dddd-dd-dd_dd-dd-dd";
    if (stamp.len < shape.len) return false;
    for (shape, stamp[0..shape.len]) |want, char| {
        if (want == 'd') {
            if (!std.ascii.isDigit(char)) return false;
        } else if (want != char) return false;
    }
    const rest = stamp[shape.len..];
    if (rest.len == 0) return true;
    return rest[0] == '-' and allDigits(rest[1..]);
}

fn allDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |char| if (!std.ascii.isDigit(char)) return false;
    return true;
}

/// The player whose save is replaced: the only one, once confirmed, or the one picked from
/// several. Null when cancelled.
fn pickPlayer(ctx: setup.Context, accounts: []const players.Player) !?players.Player {
    if (accounts.len == 1) {
        ctx.events.say(.info, "This server's only player: {s}", .{try players.describe(ctx.allocator, accounts[0])});
        return if (try ctx.events.prompter.yesNo("Replace that player's save with it?", true)) accounts[0] else null;
    }
    const choices = try ctx.allocator.alloc([]const u8, accounts.len + 1);
    for (accounts, choices[0..accounts.len]) |player, *choice| choice.* = try players.describe(ctx.allocator, player);
    choices[accounts.len] = "Cancel";
    const index = try ctx.events.prompter.choose("Whose save should it replace?", choices, 0);
    return if (index == accounts.len) null else accounts[index];
}

const Recorder = @import("events.zig").Recorder;
const items_mod = @import("items.zig");
const World = setup.World;

/// The least a save can hold: its first section, and no characters.
const plain_save = "\x0a\x02\x08\x01";

/// A ZZZPSTools folder with battle-stats installed, and made-up players who have logged in,
/// each with a save saying whose it is.
fn withPlayers(allocator: std.mem.Allocator, accounts: []const u64, saved: []const u32) !*World {
    const io = std.testing.io;
    const world = try World.init(allocator);
    _ = try world.installed();
    try world.tmp.dir.createDirPath(io, "ZZZPSTools/data");
    var data = try world.tmp.dir.openDir(io, "ZZZPSTools/data", .{});
    defer data.close(io);
    try players.writeSample(io, data, accounts, &.{ "tester", "friend" });
    for (saved) |uid| {
        try data.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(allocator, "Persistent/LocalStorage/USD_{d}.bin", .{uid}), .data = try std.fmt.allocPrint(allocator, "old save of {d}", .{uid}) });
    }
    return world;
}

fn read(world: *World, name: []const u8) ![]const u8 {
    return world.tmp.dir.readFileAlloc(std.testing.io, name, world.allocator, .limited(1024));
}

test "a save is imported for the player picked, and the one it replaces is kept" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try withPlayers(allocator, &.{ 1, 2 }, &.{ 666, 667 });
    defer world.deinit();
    try world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "USD_700.bin", .data = plain_save });

    var recorder: Recorder = .init(allocator, &.{.{ .choose = 1 }});
    try run(world.context(&recorder), try world.at("USD_700.bin"));
    try std.testing.expect(recorder.finished());
    try std.testing.expectEqualStrings(plain_save, try read(world, "ZZZPSTools/data/Persistent/LocalStorage/USD_667.bin"));
    try std.testing.expectEqualStrings("old save of 667", try read(world, "ZZZPSTools/backups/USD_667-2026-09-28_19-15-17.bin"));
    try std.testing.expectEqualStrings("old save of 666", try read(world, "ZZZPSTools/data/Persistent/LocalStorage/USD_666.bin"));
    try std.testing.expect(recorder.saw("success: Imported USD_700.bin as UID 667's save. The save it replaced is in backups\\USD_667-2026-09-28_19-15-17.bin."));
    try std.testing.expect(!recorder.saw("isn't named like a save"));
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "with no file named, the save file is asked for once there's a player to import it for" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try withPlayers(allocator, &.{1}, &.{666});
    defer world.deinit();
    try world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "USD_700.bin", .data = plain_save });

    var recorder: Recorder = .init(allocator, &.{ .{ .text = try world.at("USD_700.bin") }, .{ .yes_no = true } });
    try run(world.context(&recorder), null);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Save file (USD_<number>.bin)"));
    try std.testing.expect(recorder.asked("  = file .bin"));
    try std.testing.expectEqualStrings(plain_save, try read(world, "ZZZPSTools/data/Persistent/LocalStorage/USD_666.bin"));
    try std.testing.expectEqualStrings("old save of 666", try read(world, "ZZZPSTools/backups/USD_666-2026-09-28_19-15-17.bin"));
    try std.testing.expect(recorder.hinted("changing"));
}

test "with no file named and nobody logged in, nothing is asked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(world.context(&recorder), null));
    try std.testing.expect(recorder.saw("Nobody has logged in to this server yet, so there's no player to import the save for."));
    try std.testing.expect(!recorder.asked("Save file"));
}

test "a save file picked in the window is checked as a named one is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try withPlayers(allocator, &.{1}, &.{666});
    defer world.deinit();
    try world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "USD_701.bin", .data = "" });

    var recorder: Recorder = .init(allocator, &.{.{ .text = try world.at("USD_701.bin") }});
    try std.testing.expectError(error.Reported, run(world.context(&recorder), null));
    try std.testing.expect(recorder.saw("is empty, so it can't be a save."));
    try std.testing.expectEqualStrings("old save of 666", try read(world, "ZZZPSTools/data/Persistent/LocalStorage/USD_666.bin"));
    try std.testing.expect(!recorder.hinted("changing"));
    try std.testing.expect(!world.exists("ZZZPSTools/backups"));
}

test "the save isn't touched when its backup can't be made" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try withPlayers(allocator, &.{1}, &.{666});
    defer world.deinit();
    try world.tmp.dir.writeFile(io, .{ .sub_path = "USD_700.bin", .data = plain_save });
    // A file where the backups folder should be.
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/backups", .data = "in the way" });

    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    if (run(world.context(&recorder), try world.at("USD_700.bin"))) |_| return error.TestExpectedError else |_| {}
    try std.testing.expectEqualStrings("old save of 666", try read(world, "ZZZPSTools/data/Persistent/LocalStorage/USD_666.bin"));
    try std.testing.expect(!recorder.hinted("changing"));
}

test "the only player is confirmed first, and answering no changes nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try withPlayers(allocator, &.{1}, &.{666});
    defer world.deinit();
    try world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "my save.dat", .data = plain_save });
    const file = try std.fmt.allocPrint(allocator, "\"{s}\"", .{try world.at("my save.dat")});

    var declined: Recorder = .init(allocator, &.{.{ .yes_no = false }});
    try std.testing.expectError(error.Aborted, run(world.context(&declined), file));
    try std.testing.expect(declined.saw("warning: my save.dat isn't named like a save (USD_<number>.bin). Check it's the file you meant."));
    try std.testing.expect(declined.saw("This server's only player: UID 666  tester  save 15 bytes, "));
    try std.testing.expectEqualStrings("old save of 666", try read(world, "ZZZPSTools/data/Persistent/LocalStorage/USD_666.bin"));

    var confirmed: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try run(world.context(&confirmed), file);
    try std.testing.expectEqualStrings(plain_save, try read(world, "ZZZPSTools/data/Persistent/LocalStorage/USD_666.bin"));
}

test "import-save refuses what can't work: servers running, no save yet, nothing to import" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    // UID 667 has logged in but has never been saved.
    const world = try withPlayers(allocator, &.{ 1, 2 }, &.{666});
    defer world.deinit();
    try world.tmp.dir.writeFile(io, .{ .sub_path = "USD_700.bin", .data = plain_save });
    try world.tmp.dir.writeFile(io, .{ .sub_path = "USD_701.bin", .data = "" });
    const save = try world.at("USD_700.bin");

    world.system.others = &.{.{ .pid = 900, .name = "ZZZPSTools.exe" }};
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/run.lock", .data = ".{ .command = .run, .pid = 900, .program = \"ZZZPSTools.exe\" }" });
    var running: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(world.context(&running), save));
    try std.testing.expect(running.saw("The servers are running. Stop them first"));
    world.system.others = &.{};

    var never: Recorder = .init(allocator, &.{.{ .choose = 1 }});
    try std.testing.expectError(error.Reported, run(world.context(&never), save));
    try std.testing.expect(never.saw("UID 667 has no save yet: that account hasn't been saved on this server."));
    try std.testing.expect(!world.exists("ZZZPSTools/data/Persistent/LocalStorage/USD_667.bin"));

    var empty: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(world.context(&empty), try world.at("USD_701.bin")));
    try std.testing.expect(empty.saw("is empty, so it can't be a save."));

    var folder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(world.context(&folder), try world.at("scratch")));
    try std.testing.expect(folder.saw("is a folder, not a save file."));

    var missing: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(world.context(&missing), try world.at("USD_999.bin")));
    try std.testing.expect(missing.saw("Can't open "));
    try std.testing.expect(missing.saw("A file or folder it needs is missing."));

    try std.testing.expectEqualStrings("old save of 666", try read(world, "ZZZPSTools/data/Persistent/LocalStorage/USD_666.bin"));
    try std.testing.expect(!world.exists("ZZZPSTools/backups"));
}

test "nobody to import for until someone has logged in" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    try world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "USD_700.bin", .data = plain_save });
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(world.context(&recorder), try world.at("USD_700.bin")));
    try std.testing.expect(recorder.saw("Nobody has logged in to this server yet, so there's no player to import the save for."));
    try std.testing.expect(looksLikeSave("USD_666.bin") and looksLikeSave("usd_12.BIN"));
    try std.testing.expect(!looksLikeSave("USD_.bin") and !looksLikeSave("USD_66a.bin") and !looksLikeSave("save.bin"));
}

test "ZZZPSTools' own backup names are told from other names" {
    try std.testing.expect(looksLikeBackup("USD_666-2026-11-14_21-14-03.bin"));
    try std.testing.expect(looksLikeBackup("USD_666-2026-11-14_21-14-03-2.bin"));
    try std.testing.expect(looksLikeBackup("usd_12-2026-01-02_03-04-05.BIN"));
    try std.testing.expect(!looksLikeBackup("USD_666-2026-11-14.bin"));
    try std.testing.expect(!looksLikeBackup("USD_666-2026-11-14_21-14-03-.bin"));
    try std.testing.expect(!looksLikeBackup("USD_-2026-11-14_21-14-03.bin"));
    try std.testing.expect(!looksLikeBackup("USD_666-2026-11-14_21-14-03-x.bin"));
}

test "a backup picked in the window imports without the naming warning, a named one still warns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try withPlayers(allocator, &.{1}, &.{666});
    defer world.deinit();
    const name = "USD_666-2026-11-14_21-14-03.bin";
    try world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = plain_save });

    var asked: Recorder = .init(allocator, &.{ .{ .text = try world.at(name) }, .{ .yes_no = true } });
    try run(world.context(&asked), null);
    try std.testing.expect(asked.finished());
    try std.testing.expect(!asked.saw("isn't named like a save"));
    try std.testing.expectEqualStrings(plain_save, try read(world, "ZZZPSTools/data/Persistent/LocalStorage/USD_666.bin"));

    var named: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try run(world.context(&named), try world.at(name));
    try std.testing.expect(named.saw("warning: USD_666-2026-11-14_21-14-03.bin isn't named like a save (USD_<number>.bin). Check it's the file you meant."));
}

test "import-save refuses a script session when live audio isn't set up" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try withPlayers(allocator, &.{ 1, 2 }, &.{ 666, 667 });
    defer world.deinit();
    const game_path = (try world.state()).game.?.folder;
    const p = try @import("testing.zig").leaveLiveAudioIn(allocator, io, game_path);
    try world.tmp.dir.writeFile(io, .{ .sub_path = "USD_700.bin", .data = plain_save });

    var recorder: Recorder = .init(allocator, &.{.{ .choose = 1 }});
    try std.testing.expectError(error.Reported, run(world.context(&recorder), try world.at("USD_700.bin")));
    try std.testing.expect(recorder.saw("failure: The LiveAudio script's live audio is still in the game folder. Run its RESTORE beta audio.cmd first (or turn on live audio in ZZZPSTools with `ZZZPSTools live-audio on`)."));
    try std.testing.expectEqualStrings("old save of 667", try read(world, "ZZZPSTools/data/Persistent/LocalStorage/USD_667.bin"));
    try std.testing.expectEqualStrings("live sfx", try @import("testing.zig").liveAudioSfx(allocator, io, p));
}

/// `withPlayers` with the sample tables in the active source: they unlock 1011 and 1991.
fn withTables(allocator: std.mem.Allocator, accounts: []const u64, saved: []const u32) !*World {
    const io = std.testing.io;
    const world = try withPlayers(allocator, accounts, saved);
    const selection = (try world.state()).active.?.selection;
    try items_mod.writeSampleSource(io, std.Io.Dir.cwd(), try (layout_mod.Layout{ .root = world.root }).serverSource(allocator, io, selection));
    return world;
}

// Review Focus 1.
test "an imported save is offered who it's missing, and both backups stay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const imported = try savefile.sample(allocator, .{ .characters = &.{} });
    const world = try withTables(allocator, &.{1}, &.{666});
    defer world.deinit();
    try world.tmp.dir.writeFile(io, .{ .sub_path = "USD_700.bin", .data = imported });
    var recorder: Recorder = .init(allocator, &.{ .{ .yes_no = true }, .{ .yes_no = true } });
    try run(world.context(&recorder), try world.at("USD_700.bin"));
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Add the 2 new characters to UID 666's save? (Anby and Character 1991) [yes]"));
    try std.testing.expectEqualStrings("old save of 666", try read(world, "ZZZPSTools/backups/USD_666-2026-09-28_19-15-17.bin"));
    try std.testing.expectEqualSlices(u8, imported, try world.tmp.dir.readFileAlloc(io, "ZZZPSTools/backups/USD_666-2026-09-28_19-15-17-2.bin", allocator, .limited(64 * 1024)));
    try std.testing.expect(recorder.saw("The save before this is in backups\\USD_666-2026-09-28_19-15-17-2.bin."));
}

test "an imported save missing nobody asks nothing more" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const imported = try savefile.sample(allocator, .{ .characters = &.{ 1011, 1991 } });
    const world = try withTables(allocator, &.{1}, &.{666});
    defer world.deinit();
    try world.tmp.dir.writeFile(io, .{ .sub_path = "USD_700.bin", .data = imported });
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try run(world.context(&recorder), try world.at("USD_700.bin"));
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!recorder.asked("Add the"));
    try std.testing.expectEqualSlices(u8, imported, try world.tmp.dir.readFileAlloc(io, "ZZZPSTools/data/Persistent/LocalStorage/USD_666.bin", allocator, .limited(64 * 1024)));
}

// Review Focus 2.
test "a file that isn't a save is asked about first, and No changes nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try withTables(allocator, &.{1}, &.{666});
    defer world.deinit();
    try world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "USD_700.bin", .data = "imported save" });

    var declined: Recorder = .init(allocator, &.{.{ .yes_no = false }});
    try std.testing.expectError(error.Aborted, run(world.context(&declined), try world.at("USD_700.bin")));
    try std.testing.expect(declined.saw("warning: USD_700.bin can't be read as a save, so the server may not be able to use it."));
    try std.testing.expect(declined.asked("Import it anyway? [no]"));
    try std.testing.expect(!declined.hinted("changing"));
    try std.testing.expect(!world.exists("ZZZPSTools/backups"));
    try std.testing.expectEqualStrings("old save of 666", try read(world, "ZZZPSTools/data/Persistent/LocalStorage/USD_666.bin"));

    // The window asks for the file, then the same.
    var picked: Recorder = .init(allocator, &.{ .{ .text = try world.at("USD_700.bin") }, .{ .yes_no = false } });
    try std.testing.expectError(error.Aborted, run(world.context(&picked), null));
    try std.testing.expect(picked.asked("Import it anyway? [no]"));

    // Yes still imports it, and it's said that it can't be read.
    var recorder: Recorder = .init(allocator, &.{ .{ .yes_no = true }, .{ .yes_no = true } });
    try run(world.context(&recorder), try world.at("USD_700.bin"));
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("success: Imported USD_700.bin as UID 666's save."));
    try std.testing.expect(recorder.saw("warning: Can't read UID 666's save"));
    try std.testing.expectEqualStrings("imported save", try read(world, "ZZZPSTools/data/Persistent/LocalStorage/USD_666.bin"));
}
