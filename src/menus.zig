//! The ctl menus (spec section 8): what `ZZZPSTools ctl` and the c key in `run` show.

const std = @import("std");
const builder = @import("builder.zig");
const ctl = @import("ctl.zig");
const discs = @import("discs.zig");
const items = @import("items.zig");
const layout_mod = @import("layout.zig");
const lock = @import("lock.zig");
const names_mod = @import("names.zig");
const net_mod = @import("net.zig");
const potential_mod = @import("potential.zig");
const pick = @import("pick.zig");
const servers = @import("servers.zig");
const sourcetable = @import("sourcetable.zig");
const session_mod = @import("session.zig");
const state_mod = @import("state.zig");
const unlock_mod = @import("unlock.zig");
const system_mod = @import("system.zig");
const Events = @import("events.zig").Events;
const Session = session_mod.Session;

const kick_entry = "Kick player\n" ++
    "       Kicks the player. Changes are saved when a player is kicked, so this also works as a save.";

/// Shows the menus until Done is picked.
pub fn run(ctx: session_mod.Context) !void {
    var session: Session = try .init(ctx);
    const choices = [_][]const u8{
        "Character: Mindscape, level, rank, skills, Potential, skin, favorite",
        "W-Engine: add one",
        "Drive disc: add one",
        "Discset: add six discs",
        "Shiyu Defense / Deadly Assault: change an entry's zone",
        kick_entry,
        "Done",
    };
    while (true) {
        switch (try ctx.events.prompter.choose("What do you want to change?", &choices, choices.len - 1)) {
            0 => try character(&session),
            1 => try wEngine(&session),
            2 => try discs.single(&session),
            3 => try discs.discset(&session),
            4 => try hollow(&session),
            5 => try kick(&session),
            else => return,
        }
    }
}

const Skill = struct { label: []const u8, skill: ctl.Skill, max: u32 };

/// In the game's order, with Core Skill first (spec section 8.2). `unique_skill` isn't shown.
const skill_menu = [_]Skill{
    .{ .label = "Core Skill", .skill = .core_skill, .max = 7 },
    .{ .label = "Basic Attack", .skill = .common_attack, .max = 12 },
    .{ .label = "Dodge", .skill = .evade, .max = 12 },
    .{ .label = "Assist", .skill = .assist_skill, .max = 12 },
    .{ .label = "Special Attack", .skill = .special_attack, .max = 12 },
    .{ .label = "Chain Attack", .skill = .cooperate_skill, .max = 12 },
};

fn character(session: *Session) !void {
    const ctx = session.ctx;
    const id = try pick.item(ctx.events, ctx.allocator, "Character", session.lists.characters, false) orelse return;
    const uid = try session.player() orelse return;
    const name = try session_mod.labelOf(ctx.allocator, session.lists.characters, id);
    // Potential is only offered to a character that has some.
    const has_potential = (try session.lists.potentialOf(ctx.allocator, id)).len != 0;
    const with_potential = [_][]const u8{ "Mindscape", "Level", "Rank (promotion)", "Skill levels", "Potential", "Skin", "Favorite", "Back" };
    const without_potential = [_][]const u8{ "Mindscape", "Level", "Rank (promotion)", "Skill levels", "Skin", "Favorite", "Back" };
    const fields: []const []const u8 = if (has_potential) &with_potential else &without_potential;
    const question = try std.fmt.allocPrint(ctx.allocator, "{s}: what do you want to change?", .{name});
    while (true) {
        const picked = try ctx.events.prompter.choose(question, fields, fields.len - 1);
        // The numbers below are those of the full list.
        switch (if (!has_potential and picked >= 4) picked + 1 else picked) {
            0 => {
                const value = try pick.number(ctx.events, ctx.allocator, "Mindscape (4 = M1 to M4, 0 = none)", 6, 0, 6);
                _ = try session.send(try ctl.avatarMeta(ctx.allocator, .talents, uid, id, value), uid);
            },
            1 => {
                const value = try pick.number(ctx.events, ctx.allocator, "Level", 60, 1, 60);
                _ = try session.send(try ctl.avatarMeta(ctx.allocator, .level, uid, id, value), uid);
            },
            2 => {
                const value = try pick.number(ctx.events, ctx.allocator, "Rank (promotion)", 6, 1, 6);
                _ = try session.send(try ctl.avatarMeta(ctx.allocator, .rank, uid, id, value), uid);
            },
            3 => try skills(session, uid, id),
            4 => try potential(session, uid, id, name),
            5 => try skin(session, uid, id, name),
            6 => {
                const favorite = try ctx.events.prompter.yesNo("Mark as a favorite in game?", true);
                _ = try session.send(try ctl.avatarMeta(ctx.allocator, .favorite, uid, id, @intFromBool(favorite)), uid);
            },
            else => return,
        }
    }
}

fn skills(session: *Session, uid: u32, id: u32) !void {
    const ctx = session.ctx;
    var labels: [skill_menu.len + 1][]const u8 = undefined;
    for (skill_menu, labels[0..skill_menu.len]) |one, *text| text.* = one.label;
    labels[skill_menu.len] = "Back";
    while (true) {
        const index = try ctx.events.prompter.choose("Which skill?", &labels, skill_menu.len);
        if (index == skill_menu.len) return;
        const one = skill_menu[index];
        const what = try std.fmt.allocPrint(ctx.allocator, "{s} level", .{one.label});
        const level = try pick.number(ctx.events, ctx.allocator, what, one.max, 1, one.max);
        _ = try session.send(try ctl.skillLevel(ctx.allocator, uid, id, one.skill, level), uid);
    }
}

/// Potential is stored as the `AvatarSpecialAwakenTemplateTb` ID of the level reached, as the
/// game's own unlock stores it (`avatarUnlockAwake` in gamesv), or 0 for none.
fn potential(session: *Session, uid: u32, id: u32, name: []const u8) !void {
    const ctx = session.ctx;
    const levels = try session.lists.potentialOf(ctx.allocator, id);
    const count: u32 = @intCast(levels.len);
    const level = try pick.number(ctx.events, ctx.allocator, "Potential (0 = none)", count, 0, count);
    const row = if (level == 0) 0 else levels[level - 1];
    if (!try session.send(try ctl.avatarMeta(ctx.allocator, .awakening, uid, id, row), uid)) return;
    // A save from before the character had Potential needs it switched on too. Any refusal
    // is already said, and the menu goes on.
    const plain = name[0 .. std.mem.lastIndexOf(u8, name, " (") orelse name.len];
    const unlock_ctx: unlock_mod.Context = .{ .allocator = ctx.allocator, .io = ctx.io, .layout = ctx.layout, .events = ctx.events, .now = ctx.system.unixNow(), .selection = ctx.selection };
    potential_mod.turnOn(unlock_ctx, ctx.runner, uid, id, plain, row, level, count) catch |err| switch (err) {
        error.Reported => {},
        else => return err,
    };
}

/// The server only takes skin IDs from its table, so there's no "none": each character's
/// own default skin is in the list.
fn skin(session: *Session, uid: u32, id: u32, name: []const u8) !void {
    const ctx = session.ctx;
    const skins = try session.lists.skinsOf(ctx.allocator, id);
    if (skins.len == 0) return ctx.events.say(.info, "This server's data lists no skins for {s}.", .{name});
    const labels = try ctx.allocator.alloc([]const u8, skins.len + 1);
    for (skins, labels[0..skins.len]) |one, *text| text.* = try std.fmt.allocPrint(ctx.allocator, "Skin {d}", .{one});
    labels[skins.len] = "Back";
    const index = try ctx.events.prompter.choose("Which skin?", labels, skins.len);
    if (index == skins.len) return;
    _ = try session.send(try ctl.avatarMeta(ctx.allocator, .skin, uid, id, skins[index]), uid);
}

fn wEngine(session: *Session) !void {
    const ctx = session.ctx;
    const id = try pick.item(ctx.events, ctx.allocator, "W-Engine", session.lists.w_engines, false) orelse return;
    const uid = try session.player() orelse return;
    const level = try pick.number(ctx.events, ctx.allocator, "Level", 60, 1, 60);
    const modification = try pick.number(ctx.events, ctx.allocator, "Modification", 5, 1, 5);
    const phase = try pick.number(ctx.events, ctx.allocator, "Phase", 1, 1, 5);
    _ = try session.send(try ctl.createWeapon(ctx.allocator, uid, id, level, modification, phase), uid);
}

fn hollow(session: *Session) !void {
    const ctx = session.ctx;
    const entrances = session.lists.entrances;
    if (entrances.len == 0) return ctx.events.say(.warning, "Couldn't find this server version's Shiyu Defense / Deadly Assault entries.", .{});
    const labels = try ctx.allocator.alloc([]const u8, entrances.len + 1);
    for (entrances, labels[0..entrances.len]) |one, *text| text.* = one.label;
    labels[entrances.len] = "Back";
    const index = try ctx.events.prompter.choose("Which entry?", labels, entrances.len);
    if (index == entrances.len) return;
    const entrance = entrances[index];
    const zones = try session.lists.zonesOf(ctx.allocator, entrance.number);
    const choices = try ctx.allocator.alloc(items.Item, zones.len);
    for (zones, choices) |zone, *choice| choice.* = .{ .id = zone.id, .label = zone.label };
    if (zones.len == 0) ctx.events.say(.info, "This server's data lists no zones for this entry; type a zone ID.", .{});
    const zone = try pick.item(ctx.events, ctx.allocator, "Zone", choices, true) orelse return;
    if (try session.send(try ctl.hadalEntrance(ctx.allocator, entrance.name, zone), 0)) {
        // The server keeps it in CALENDAR.bin, which it writes when it shuts down cleanly.
        // The server sends it to everyone online at once, but the game only shows it after
        // logging in again (the owner's manual check, 2026-10-07).
        ctx.events.say(.info, "{s}", .{zoneText(ctx.selection.source)});
    }
}

/// What's said after a zone is sent: when the game shows it, and that the server keeps it.
fn zoneText(source: sourcetable.Source) []const u8 {
    return if (sourcetable.of(source).rotations_live)
        "This applies to everyone. The game shows the new zone straight away. It's kept when the servers stop with q or when the game closes."
    else
        "This applies to everyone. The game shows the new zone after logging in again (Kick player does that, and saves). It's kept when the servers stop with q or when the game closes.";
}

test "the zone line says when the game shows it, per server" {
    try std.testing.expectEqualStrings("This applies to everyone. The game shows the new zone after logging in again (Kick player does that, and saves). It's kept when the servers stop with q or when the game closes.", zoneText(.battlestats));
    try std.testing.expectEqualStrings("This applies to everyone. The game shows the new zone after logging in again (Kick player does that, and saves). It's kept when the servers stop with q or when the game closes.", zoneText(.remielle));
    try std.testing.expectEqualStrings("This applies to everyone. The game shows the new zone straight away. It's kept when the servers stop with q or when the game closes.", zoneText(.kaysanrooms));
    try std.testing.expectEqualStrings("This applies to everyone. The game shows the new zone straight away. It's kept when the servers stop with q or when the game closes.", zoneText(.kaysanrooms_no_voices));
}

fn kick(session: *Session) !void {
    const ctx = session.ctx;
    const accounts = try servers.accounts(ctx.allocator, ctx.io, ctx.layout, ctx.selection);
    if (accounts.len == 0) return ctx.events.say(.info, "Nobody has logged in yet, so there's nobody to kick.", .{});
    var root = try std.Io.Dir.cwd().openDir(ctx.io, ctx.layout.root, .{});
    defer root.close(ctx.io);
    const last = (try state_mod.load(ctx.allocator, ctx.io, root)).answers.last_uid;
    // The player changed in this visit, else the last UID used (spec section 8.7).
    const uid = try session_mod.askUid(ctx, "UID to kick", session.uid orelse last orelse accounts[0].uid);
    if (try session.send(try ctl.kickPlayer(ctx.allocator, uid), uid)) {
        ctx.events.say(.info, "Changes for UID {d} are saved; log in again to keep playing.", .{uid});
    }
    // Remembered, as run's k does.
    try state_mod.rememberUid(ctx.allocator, ctx.io, root, uid);
}

pub const CommandContext = struct {
    /// An arena.
    allocator: std.mem.Allocator,
    io: std.Io,
    layout: layout_mod.Layout,
    runner: builder.Runner,
    net: net_mod.Net,
    events: Events,
    system: system_mod.System,
};

/// `ZZZPSTools ctl`: the menus, from another window while `run` has the servers running.
pub fn command(ctx: CommandContext) !void {
    var root = try std.Io.Dir.cwd().openDir(ctx.io, ctx.layout.root, .{});
    defer root.close(ctx.io);
    const current = try state_mod.load(ctx.allocator, ctx.io, root);
    const active = current.active orelse {
        ctx.events.say(.failure, "ZZZPSTools isn't set up yet. Run `ZZZPSTools setup` first.", .{});
        return error.Reported;
    };
    if ((try servers.runningFromLock(ctx.allocator, ctx.io, root, ctx.system)) == null) {
        ctx.events.say(.failure, "The servers aren't running. Start them with `ZZZPSTools run`, then use ctl from here or press c in that window.", .{});
        return error.Reported;
    }
    try run(.{
        .allocator = ctx.allocator,
        .io = ctx.io,
        .layout = ctx.layout,
        .runner = ctx.runner,
        .events = ctx.events,
        .selection = active.selection,
        .names = try names_mod.get(ctx.allocator, ctx.io, ctx.net, root, ctx.events),
        .system = ctx.system,
    });
}

const testing = @import("testing.zig");
const Bench = session_mod.Bench;
const Recorder = @import("events.zig").Recorder;
const savefile = @import("savefile.zig");

test "the character menu sends each change" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const bench = try Bench.init(allocator, &.{1});
    defer bench.deinit();
    var recorder: Recorder = .init(allocator, &.{
        .{ .choose = 0 }, // Character
        .{ .text = "newcomer" }, // part of the name of the sample character with Potential
        .{ .choose = 0 }, .{ .text = "0" }, // Mindscape: none
        .{ .choose = 1 }, .{ .text = "45" }, // Level
        .{ .choose = 2 }, .{ .text = "3" }, // Rank
        .{ .choose = 3 }, // Skill levels
        .{ .choose = 0 }, .{ .text = "7" }, // Core Skill
        .{ .choose = 5 }, .{ .text = "12" }, // Chain Attack
        .{ .choose = 6 }, // Back
        .{ .choose = 4 }, .{ .text = "2" }, // Potential 2
        .{ .choose = 5 }, // Skin: none listed for this character
        .{ .choose = 6 }, .{ .yes_no = false }, // Favorite: no
        .{ .choose = 7 }, // Back
        .{ .choose = 6 }, // Done
    });
    try run(try bench.context(&recorder));
    try std.testing.expect(recorder.finished());
    try std.testing.expectEqualStrings(
        \\mod-avatar-meta talents 666 1991 0
        \\mod-avatar-meta level 666 1991 45
        \\mod-avatar-meta rank 666 1991 3
        \\mod-avatar-meta skill_level 666 1991 5 7
        \\mod-avatar-meta skill_level 666 1991 3 12
        \\mod-avatar-meta awakening 666 1991 199101
        \\mod-avatar-meta favorite 666 1991 0
    , try bench.commands());
    try std.testing.expect(recorder.saw("info: This server's data lists no skins for newcomer (ID 1991)."));
}

test "skins, W-Engines, and a character without Potential" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const bench = try Bench.init(allocator, &.{1});
    defer bench.deinit();
    var recorder: Recorder = .init(allocator, &.{
        .{ .choose = 0 }, .{ .text = "1011" }, // Character, by ID
        .{ .choose = 4 }, .{ .choose = 0 }, // Skin 3110110 (Potential isn't listed for this character)
        .{ .choose = 6 },
        .{ .choose = 1 }, .{ .text = "rebirth" }, .{ .text = "50" }, .{ .text = "3" }, .{ .text = "2" }, // W-Engine
        .{ .choose = 6 },
    });
    try run(try bench.context(&recorder));
    try std.testing.expect(recorder.finished());
    try std.testing.expectEqualStrings(
        \\mod-avatar-meta skin 666 1011 3110110
        \\create-weapon 666 14164 50 3 2
    , try bench.commands());
}

test "Shiyu Defense / Deadly Assault takes a listed zone or a typed one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const bench = try Bench.init(allocator, &.{1});
    defer bench.deinit();
    var recorder: Recorder = .init(allocator, &.{
        .{ .choose = 4 }, .{ .choose = 1 }, .{ .text = "1" }, // Deadly Assault Trials 2: its first zone
        .{ .choose = 4 }, .{ .choose = 0 }, .{ .text = "6904811" }, // Trials 1: none listed, so typed
        .{ .choose = 6 },
    });
    try run(try bench.context(&recorder));
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("6904911 (3 layers: HollowVenger, SymbioticEtherealSinner, TyphonDestroyer)"));
    try std.testing.expect(recorder.saw("info: This server's data lists no zones for this entry; type a zone ID."));
    try std.testing.expect(recorder.saw("The game shows the new zone after logging in again (Kick player does that, and saves)."));
    try std.testing.expect(recorder.saw("It's kept when the servers stop with q or when the game closes."));
    try std.testing.expectEqualStrings(
        \\mod-hadal-entrance boss_challenge_trial_2 6904911
        \\mod-hadal-entrance boss_challenge_trial_1 6904811
    , try bench.commands());
}

test "kick offers the player changed so far, and takes any UID" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const bench = try Bench.init(allocator, &.{ 1, 2 });
    defer bench.deinit();
    var recorder: Recorder = .init(allocator, &.{
        .{ .choose = 1 }, .{ .text = "1" }, .{ .text = "667" }, .{ .text = "60" }, .{ .text = "5" }, .{ .text = "1" },
        .{ .choose = 5 }, .{ .text = "666" }, // Kick player: offers 667, but 666 is typed
        .{ .choose = 6 },
    });
    try run(try bench.context(&recorder));
    try std.testing.expect(recorder.finished());
    try std.testing.expectEqualStrings(
        \\create-weapon 667 14164 60 5 1
        \\kick-player 666
    , try bench.commands());
    try std.testing.expect(recorder.saw("info: Changes for UID 666 are saved; log in again to keep playing."));

    const empty = try Bench.init(allocator, &.{});
    defer empty.deinit();
    var nobody: Recorder = .init(allocator, &.{ .{ .choose = 5 }, .{ .choose = 6 } });
    try run(try empty.context(&nobody));
    try std.testing.expect(nobody.saw("info: Nobody has logged in yet, so there's nobody to kick."));
}

test "Kick player offers the last UID used, and remembers the one kicked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const bench = try Bench.init(allocator, &.{ 1, 2 });
    defer bench.deinit();
    var saved = try state_mod.load(allocator, io, bench.tmp.dir);
    saved.answers.last_uid = 667; // used last time
    try state_mod.save(io, bench.tmp.dir, saved);
    var recorder: Recorder = .init(allocator, &.{ .{ .choose = 5 }, .{ .text = "666" }, .{ .choose = 6 } });
    try run(try bench.context(&recorder));
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("UID to kick [667]"));
    try std.testing.expectEqualStrings("kick-player 666", try bench.commands());
    try std.testing.expectEqual(@as(?u32, 666), (try state_mod.load(allocator, io, bench.tmp.dir)).answers.last_uid);
}

test "Kick player keeps what run saved meanwhile" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const bench = try Bench.init(allocator, &.{ 1, 2 });
    defer bench.deinit();
    // While the kick runs, `run` in its own window turns the summaries off (its b key).
    const Run = struct {
        allocator: std.mem.Allocator,
        dir: std.Io.Dir,

        fn pressB(context: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            var current = try state_mod.load(self.allocator, std.testing.io, self.dir);
            current.answers.show_summary = false;
            try state_mod.save(std.testing.io, self.dir, current);
        }
    };
    var meanwhile: Run = .{ .allocator = allocator, .dir = bench.tmp.dir };
    bench.ctl.on_command = .{ .context = &meanwhile, .call = Run.pressB };
    var recorder: Recorder = .init(allocator, &.{ .{ .choose = 5 }, .{ .text = "667" }, .{ .choose = 6 } });
    try run(try bench.context(&recorder));
    const saved = try state_mod.load(allocator, io, bench.tmp.dir);
    try std.testing.expectEqual(@as(?u32, 667), saved.answers.last_uid);
    try std.testing.expect(!saved.answers.show_summary);
}

test "ctl from another window needs servers started by run" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const bench = try Bench.init(allocator, &.{1});
    defer bench.deinit();
    var fake: testing.FakeSystem = .{};
    var offline: net_mod.Fake = .{ .allocator = allocator };
    var refused: Recorder = .init(allocator, &.{});
    const ctx: CommandContext = .{
        .allocator = allocator,
        .io = io,
        .layout = .{ .root = bench.root },
        .runner = bench.ctl.runner(),
        .net = offline.net(),
        .events = refused.events(),
        .system = fake.system(),
    };
    try std.testing.expectError(error.Reported, command(ctx));
    try std.testing.expect(refused.saw("The servers aren't running. Start them with `ZZZPSTools run`"));

    // `run` is active in another window.
    try bench.tmp.dir.writeFile(io, .{ .sub_path = lock.file_name, .data = ".{ .command = .run, .pid = 900, .program = \"ZZZPSTools.exe\", .helper = 901 }" });
    fake.others = &.{ .{ .pid = 900, .name = "ZZZPSTools.exe" }, .{ .pid = 901, .name = "ZZZPSTools.exe" } };
    var recorder: Recorder = .init(allocator, &.{ .{ .choose = 5 }, .{ .text = "666" }, .{ .choose = 6 } });
    var with_servers = ctx;
    with_servers.events = recorder.events();
    try command(with_servers);
    try std.testing.expect(recorder.finished());
    try std.testing.expectEqualStrings("kick-player 666", try bench.commands());

    // Its window was closed, but the helper and servers are still running.
    fake.others = &.{.{ .pid = 901, .name = "ZZZPSTools.exe" }};
    var leftover: Recorder = .init(allocator, &.{.{ .choose = 6 }});
    with_servers.events = leftover.events();
    try command(with_servers);
    try std.testing.expect(leftover.finished());
}

/// Writes a made-up save for player 666 into the bench's data folder.
fn writeSave(bench: *Bench, bytes: []const u8) !void {
    const io = std.testing.io;
    try bench.tmp.dir.createDirPath(io, "data/Persistent/LocalStorage");
    try bench.tmp.dir.writeFile(io, .{ .sub_path = "data/Persistent/LocalStorage/USD_666.bin", .data = bytes });
}

test "the Character menu leaves out Potential for a character with none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const bench = try Bench.init(allocator, &.{1});
    defer bench.deinit();
    var recorder: Recorder = .init(allocator, &.{
        .{ .choose = 0 }, .{ .text = "1011" }, // no Potential rows
        .{ .choose = 4 }, // Skin (Potential isn't listed)
        .{ .choose = 0 }, // the one skin
        .{ .choose = 6 }, // Back
        .{ .choose = 0 }, .{ .text = "newcomer" }, // has Potential rows
        .{ .choose = 7 }, // Back
        .{ .choose = 6 },
    });
    try run(try bench.context(&recorder));
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!recorder.saw("has no Potential"));
    try std.testing.expectEqualStrings("mod-avatar-meta skin 666 1011 3110110", try bench.commands());
    try std.testing.expect(recorder.asked("Anby (1011): what do you want to change? [Back]\n  - Mindscape\n  - Level\n  - Rank (promotion)\n  - Skill levels\n  - Skin\n  - Favorite\n  - Back\n"));
    try std.testing.expect(recorder.asked("newcomer (ID 1991): what do you want to change? [Back]\n  - Mindscape\n  - Level\n  - Rank (promotion)\n  - Skill levels\n  - Potential\n  - Skin\n  - Favorite\n  - Back\n"));
}

test "setting Potential above 0 switches it on in an older save" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const bench = try Bench.init(allocator, &.{1});
    defer bench.deinit();
    const old = try savefile.sample(allocator, .{ .characters = &.{ 1011, 1991 }, .extra_in_character = &.{ 0x60, 0, 0x68, 0 } });
    try writeSave(bench, old);
    var recorder: Recorder = .init(allocator, &.{
        .{ .choose = 0 }, .{ .text = "newcomer" },
        .{ .choose = 4 }, .{ .text = "1" }, // Potential 1
        .{ .choose = 7 }, .{ .choose = 6 },
    });
    try run(try bench.context(&recorder));
    try std.testing.expect(recorder.finished());
    const kicks = "\nkick-player 666\nkick-player 1";
    try std.testing.expectEqualStrings("mod-avatar-meta awakening 666 1991 199100" ++ kicks ++ kicks, try bench.commands());
    try std.testing.expect(recorder.saw("info: Turning on newcomer's Potential in the save. That kicks you from the game."));
    try std.testing.expect(recorder.saw("success: newcomer's Potential is on. Log in again."));
    const written = try bench.tmp.dir.readFileAlloc(std.testing.io, "data/Persistent/LocalStorage/USD_666.bin", allocator, .limited(1 << 20));
    try std.testing.expect(!std.mem.eql(u8, old, written));
    try std.testing.expect((try savefile.parse(allocator, written)).character(1991).?.awake_enabled);
}

test "a name with a bracket in it is kept whole, without its ID" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const bench = try Bench.init(allocator, &.{1});
    defer bench.deinit();
    const ctx_layout: layout_mod.Layout = .{ .root = bench.root };
    const source = try ctx_layout.serverSource(allocator, std.testing.io, state_mod.sample_entry);
    const table = try std.fs.path.join(allocator, &.{ source, "assets", "filecfg", "AvatarBaseTemplateTb.zon" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = table, .data = ".{ .{ .id = 1991, .camp = 12, .audio_event_replace_param = \"newcomer (winter)\" } }" });
    try writeSave(bench, try savefile.sample(allocator, .{ .characters = &.{ 1011, 1991 }, .extra_in_character = &.{ 0x60, 0, 0x68, 0 } }));
    var recorder: Recorder = .init(allocator, &.{
        .{ .choose = 0 }, .{ .text = "newcomer" },
        .{ .choose = 4 }, .{ .text = "1" }, // Potential 1
        .{ .choose = 7 }, .{ .choose = 6 },
    });
    try run(try bench.context(&recorder));
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("newcomer (winter) (ID 1991): what do you want to change?"));
    try std.testing.expect(recorder.saw("success: newcomer (winter)'s Potential is on. Log in again."));
}

test "Potential 0, or a save that already has it on, changes only the level" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const old = try savefile.sample(allocator, .{ .characters = &.{ 1011, 1991 }, .extra_in_character = &.{ 0x60, 0, 0x68, 0 } });
    const fine = try savefile.sample(allocator, .{ .characters = &.{ 1011, 1991 }, .extra_in_character = &.{ 0x60, 1, 0x68, 1 } });
    for ([_]struct { save: []const u8, level: []const u8, command: []const u8 }{
        .{ .save = old, .level = "0", .command = "mod-avatar-meta awakening 666 1991 0" },
        .{ .save = fine, .level = "2", .command = "mod-avatar-meta awakening 666 1991 199101" },
    }) |case| {
        const bench = try Bench.init(allocator, &.{1});
        defer bench.deinit();
        try writeSave(bench, case.save);
        var recorder: Recorder = .init(allocator, &.{
            .{ .choose = 0 }, .{ .text = "newcomer" },
            .{ .choose = 4 }, .{ .text = case.level },
            .{ .choose = 7 }, .{ .choose = 6 },
        });
        try run(try bench.context(&recorder));
        try std.testing.expect(recorder.finished());
        try std.testing.expectEqualStrings(case.command, try bench.commands());
        try std.testing.expect(!recorder.saw("Turning on"));
        const written = try bench.tmp.dir.readFileAlloc(io, "data/Persistent/LocalStorage/USD_666.bin", allocator, .limited(1 << 20));
        try std.testing.expectEqualSlices(u8, case.save, written);
        try std.testing.expectError(error.FileNotFound, bench.tmp.dir.openDir(io, "backups", .{}));
    }
}
