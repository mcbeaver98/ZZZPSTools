//! The server's admin commands (rmctl), run as `zig build ctl -- <args>` in the installed
//! server's source folder (spec section 8): building each command's arguments, running it,
//! and saying what the server's answer means.

const std = @import("std");
const builder = @import("builder.zig");
const catalog = @import("catalog.zig");
const layout_mod = @import("layout.zig");
const serve = @import("serve.zig");
const Events = @import("events.zig").Events;

pub const Context = struct {
    /// An arena.
    allocator: std.mem.Allocator,
    io: std.Io,
    layout: layout_mod.Layout,
    runner: builder.Runner,
    /// The installed version: its server source and Zig run the command.
    selection: catalog.Entry,
};

pub const Outcome = union(enum) {
    ok,
    /// The game server isn't running.
    no_server,
    /// `no_entry`: the player isn't logged in.
    not_logged_in,
    /// `invalid_parameter`, or rmctl refused a value before sending it.
    rejected,
    /// `no_space_left`: the player has as many W-Engines or discs as the server allows.
    full,
    /// This server's rmctl doesn't have the command.
    unsupported,
    /// Anything else: the end of what `zig build ctl` printed, without color codes.
    failed: []const u8,
};

/// Runs `zig build ctl -- <args>`. The first run builds rmctl, which takes a few seconds;
/// after that a command takes a fraction of a second.
pub fn run(ctx: Context, args: []const []const u8) !Outcome {
    return (try runSaying(ctx, args)).outcome;
}

/// An outcome, and what the command printed when it went through, without color codes.
pub const Said = struct { outcome: Outcome, text: []const u8 = "" };

/// `run`, for a command whose answer says more than that it went through.
pub fn runSaying(ctx: Context, args: []const []const u8) !Said {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(ctx.allocator, &.{
        try ctx.layout.zigExe(ctx.allocator, ctx.selection.server.zig),
        "build",
        "ctl",
        "--global-cache-dir",
        try ctx.layout.zigCache(ctx.allocator),
        "--",
    });
    try argv.appendSlice(ctx.allocator, args);
    const ran = try ctx.runner.runFn(ctx.runner.context, ctx.allocator, ctx.io, argv.items, try ctx.layout.serverCode(ctx.allocator, ctx.io, ctx.selection));
    if (!ran.ok) return .{ .outcome = try classify(ctx.allocator, ran.output) };
    var plain: serve.Plain = .{};
    return .{ .outcome = .ok, .text = plain.strip(ran.output, try ctx.allocator.alloc(u8, ran.output.len)) };
}

/// What went wrong, from what `zig build ctl` printed.
pub fn classify(allocator: std.mem.Allocator, output: []const u8) !Outcome {
    // rmctl sends to 127.0.0.1, and Windows answers at once when nothing listens there.
    if (std.mem.indexOf(u8, output, "PortUnreachable") != null) return .no_server;
    var plain: serve.Plain = .{};
    const text = plain.strip(output, try allocator.alloc(u8, output.len));
    const has = struct {
        fn f(haystack: []const u8, needle: []const u8) bool {
            return std.mem.indexOf(u8, haystack, needle) != null;
        }
    }.f;
    if (has(text, "no_entry")) return .not_logged_in;
    if (has(text, "invalid_parameter") or has(text, "invalid value for")) return .rejected;
    if (has(text, "no_space_left")) return .full;
    if (has(text, "invalid action provided")) return .unsupported;
    return .{ .failed = builder.lastLines(text, 10) };
}

/// Says what an outcome other than `.ok` means. `uid` is the player the command was for.
pub fn explain(events: Events, outcome: Outcome, uid: u32) void {
    switch (outcome) {
        .ok => {},
        .no_server => events.say(.warning, "The game server isn't answering, so nothing was changed. Is `ZZZPSTools run` still running?", .{}),
        .not_logged_in => events.say(.warning, "UID {d} isn't logged in, so nothing was changed. Log in to the game first.", .{uid}),
        .rejected => events.say(.warning, "The server rejected this value, so nothing was changed.", .{}),
        .full => events.say(.warning, "UID {d} already has as many as the server allows, so nothing was added.", .{uid}),
        .unsupported => events.say(.warning, "This server version doesn't have that command.", .{}),
        .failed => |text| events.say(.warning, "The command failed:\n{s}", .{text}),
    }
}

/// Kicks player `uid` off the game server, which saves their data as it does. The server
/// accepts this even when the player isn't logged in.
pub fn kick(ctx: Context, uid: u32) !Outcome {
    return run(ctx, try kickPlayer(ctx.allocator, uid));
}

/// `kick-player <uid>`.
pub fn kickPlayer(allocator: std.mem.Allocator, uid: u32) ![]const []const u8 {
    return command(allocator, &.{"kick-player"}, &.{uid});
}

/// The fields of a character `mod-avatar-meta` changes that ctl offers, by rmctl's names.
pub const Field = enum { level, rank, talents, skill_level, skin, awakening, favorite };

/// A character's skills, numbered as the server numbers them.
pub const Skill = enum(u32) {
    common_attack = 0,
    special_attack = 1,
    evade = 2,
    cooperate_skill = 3,
    unique_skill = 4,
    core_skill = 5,
    assist_skill = 6,
};

/// `mod-avatar-meta <field> <uid> <character> <value>`. For skill levels use `skillLevel`.
pub fn avatarMeta(allocator: std.mem.Allocator, field: Field, uid: u32, character: u32, value: u32) ![]const []const u8 {
    std.debug.assert(field != .skill_level);
    return command(allocator, &.{ "mod-avatar-meta", @tagName(field) }, &.{ uid, character, value });
}

/// `mod-avatar-meta skill_level <uid> <character> <skill> <level>`.
pub fn skillLevel(allocator: std.mem.Allocator, uid: u32, character: u32, skill: Skill, level: u32) ![]const []const u8 {
    return command(allocator, &.{ "mod-avatar-meta", "skill_level" }, &.{ uid, character, @intFromEnum(skill), level });
}

/// `create-weapon <uid> <W-Engine> <level> <star> <refine>`: Modification is the star, Phase the refine.
pub fn createWeapon(allocator: std.mem.Allocator, uid: u32, w_engine: u32, level: u32, modification: u32, phase: u32) ![]const []const u8 {
    return command(allocator, &.{"create-weapon"}, &.{ uid, w_engine, level, modification, phase });
}

/// A disc stat as rmctl sends it: `stat` (the key), `value` (the base value) and `amount`
/// (the add value: how many times a substat rolled). A main stat's amount is 0.
pub const Property = struct {
    stat: u32,
    value: u32,
    amount: u32 = 0,
};

/// Discs are made at star 5, as in upstream's example and ZzzCtl.
pub const disc_star = 5;

/// `create-equip <uid> <disc> <level> <star> <main stat> <substats...>`, each stat as
/// `<key> <base> <add>`. Up to 4 substats.
pub fn createEquip(allocator: std.mem.Allocator, uid: u32, disc: u32, level: u32, main: Property, substats: []const Property) ![]const []const u8 {
    std.debug.assert(substats.len <= 4);
    var numbers: std.ArrayList(u32) = .empty;
    try numbers.appendSlice(allocator, &.{ uid, disc, level, disc_star, main.stat, main.value, 0 });
    for (substats) |sub| try numbers.appendSlice(allocator, &.{ sub.stat, sub.value, sub.amount });
    return command(allocator, &.{"create-equip"}, numbers.items);
}

/// The ID of an S-rank disc: set ID × 100 + 40 + slot, e.g. Astral Voice (328), slot 1 → 32841.
pub fn discId(set: u32, slot: u32) u32 {
    return set * 100 + 40 + slot;
}

/// `loadout apply <uid> <file>`: puts on what the file at `path` holds (`puton.file`). The command runs in
/// the server's folder, so the path is a whole one.
pub fn applyLoadout(allocator: std.mem.Allocator, uid: u32, path: []const u8) ![]const []const u8 {
    return std.mem.concat(allocator, []const u8, &.{ try command(allocator, &.{ "loadout", "apply" }, &.{uid}), &.{path} });
}

/// `mod-hadal-entrance <entrance> <zone>`, with rmctl's name for the entrance.
pub fn hadalEntrance(allocator: std.mem.Allocator, entrance: []const u8, zone: u32) ![]const []const u8 {
    return command(allocator, &.{ "mod-hadal-entrance", entrance }, &.{zone});
}

/// `words`, then each of `numbers`.
fn command(allocator: std.mem.Allocator, words: []const []const u8, numbers: []const u32) ![]const []const u8 {
    const all = try allocator.alloc([]const u8, words.len + numbers.len);
    @memcpy(all[0..words.len], words);
    for (numbers, all[words.len..]) |number, *arg| arg.* = try std.fmt.allocPrint(allocator, "{d}", .{number});
    return all;
}

const testing = @import("testing.zig");

test "a kick runs rmctl through zig build in the server's source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var fake: testing.FakeCtl = .{ .allocator = allocator };
    const ctx: Context = .{ .allocator = allocator, .io = std.testing.io, .layout = .{ .root = "C:\\ZZZPSTools" }, .runner = fake.runner(), .selection = @import("state.zig").sample_entry };
    try std.testing.expectEqual(Outcome.ok, try kick(ctx, 666));
    try std.testing.expectEqualStrings("kick-player 666", fake.commands.items[0]);
    try std.testing.expect(std.mem.endsWith(u8, fake.last_cwd, "sources" ++ std.fs.path.sep_str ++ "battlestats-0.1.x-99b9293b9595"));
    try std.testing.expect(std.mem.endsWith(u8, fake.last_argv[0], "zig-0.16.0" ++ std.fs.path.sep_str ++ "zig.exe"));
}

test "on Kaysanrooms, rmctl runs through zig build in the commit's server folder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var fake: testing.FakeCtl = .{ .allocator = allocator };
    const ctx: Context = .{ .allocator = allocator, .io = std.testing.io, .layout = .{ .root = "C:\\ZZZPSTools" }, .runner = fake.runner(), .selection = testing.kaysanEntry(.kaysanrooms) };
    try std.testing.expectEqual(Outcome.ok, try kick(ctx, 666));
    try std.testing.expectEqualStrings("kick-player 666", fake.commands.items[0]);
    try std.testing.expect(std.mem.endsWith(u8, fake.last_cwd, "sources\\kaysanrooms-kaysanroomswithparse-" ++ testing.kaysan_commit[0..12] ++ "\\server"));
    try std.testing.expect(std.mem.endsWith(u8, fake.last_argv[0], "zig-0.16.0\\zig.exe"));
    try std.testing.expectEqualStrings("build", fake.last_argv[1]);
    try std.testing.expectEqualStrings("ctl", fake.last_argv[2]);
}

test "rmctl's errors are told apart: no server, or something else" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    // What `zig build ctl` printed on 2026-10-06 with no server running.
    const no_server = "\x1b[31m\x1b[1merror\x1b[0m\x1b[2m\x1b[1m: \x1b[0mreceive failed: PortUnreachable\nctl\n+- run exe rmctl failure\n";
    try std.testing.expectEqual(Outcome.no_server, try classify(allocator, no_server));
    const other = try classify(allocator, "\x1b[31merror\x1b[0m: not enough provided arguments for command kick-player\n");
    try std.testing.expectEqualStrings("error: not enough provided arguments for command kick-player", other.failed);
}

test "the server's answers become plain outcomes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try std.testing.expectEqual(Outcome.not_logged_in, try classify(allocator, "\x1b[31merror\x1b[0m: error: no_entry (0)\n"));
    try std.testing.expectEqual(Outcome.rejected, try classify(allocator, "error: error: invalid_parameter (0)\n"));
    try std.testing.expectEqual(Outcome.rejected, try classify(allocator, "error: invalid value for id\n"));
    try std.testing.expectEqual(Outcome.full, try classify(allocator, "error: error: no_space_left (12)\n"));
    try std.testing.expectEqual(Outcome.unsupported, try classify(allocator, "error: invalid action provided; consider reading the source to find out what's accepted.\n"));

    var recorder: @import("events.zig").Recorder = .init(allocator, &.{});
    explain(recorder.events(), .not_logged_in, 667);
    try std.testing.expect(recorder.saw("warning: UID 667 isn't logged in, so nothing was changed. Log in to the game first."));
    explain(recorder.events(), .rejected, 667);
    try std.testing.expect(recorder.saw("warning: The server rejected this value, so nothing was changed."));
}

test "a command's answer, without colours" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var fake: testing.FakeCtl = .{ .allocator = allocator, .printed = "\x1b[32mApplied\x1b[0m for player 666\n" };
    const ctx: Context = .{ .allocator = allocator, .io = std.testing.io, .layout = .{ .root = "C:\\ZZZPSTools" }, .runner = fake.runner(), .selection = @import("state.zig").sample_entry };
    const apply = try applyLoadout(allocator, 666, "C:\\ZZZPSTools\\loadout-put.json");
    const said = try runSaying(ctx, apply);
    try std.testing.expectEqual(Outcome.ok, said.outcome);
    try std.testing.expectEqualStrings("Applied for player 666\n", said.text);
    // The path is one argument, spaces and all.
    try std.testing.expectEqualStrings("C:\\ZZZPSTools\\loadout-put.json", fake.last_argv[fake.last_argv.len - 1]);
    try std.testing.expectEqualStrings("loadout apply 666 C:\\ZZZPSTools\\loadout-put.json", fake.commands.items[0]);
    try std.testing.expectEqual(Outcome.ok, try run(ctx, apply));

    // A server without the command, and one that answers it with a refusal.
    fake.refusal = "\x1b[31merror\x1b[0m: invalid action provided: 'loadout'\n";
    const older = try runSaying(ctx, apply);
    try std.testing.expectEqual(Outcome.unsupported, older.outcome);
    try std.testing.expectEqualStrings("", older.text);
    fake.refusal = "\x1b[31merror\x1b[0m: error: no_entry (0)\n";
    try std.testing.expectEqual(Outcome.not_logged_in, (try runSaying(ctx, apply)).outcome);
}

test "every action's arguments are built as rmctl expects them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const joined = struct {
        fn f(a: std.mem.Allocator, args: []const []const u8) ![]const u8 {
            return std.mem.join(a, " ", args);
        }
    }.f;
    try std.testing.expectEqualStrings("mod-avatar-meta talents 666 1091 0", try joined(allocator, try avatarMeta(allocator, .talents, 666, 1091, 0)));
    try std.testing.expectEqualStrings("mod-avatar-meta awakening 666 1021 102102", try joined(allocator, try avatarMeta(allocator, .awakening, 666, 1021, 102102)));
    try std.testing.expectEqualStrings("mod-avatar-meta skill_level 666 1091 5 7", try joined(allocator, try skillLevel(allocator, 666, 1091, .core_skill, 7)));
    try std.testing.expectEqualStrings("create-weapon 666 14164 60 5 1", try joined(allocator, try createWeapon(allocator, 666, 14164, 60, 5, 1)));
    try std.testing.expectEqualStrings("mod-hadal-entrance boss_challenge_trial_1 6904811", try joined(allocator, try hadalEntrance(allocator, "boss_challenge_trial_1", 6904811)));
    try std.testing.expectEqualStrings("kick-player 667", try joined(allocator, try kickPlayer(allocator, 667)));

    try std.testing.expectEqual(@as(u32, 32841), discId(328, 1));
    // A disc with no substats, and one whose substats include a custom stat and one
    // repeating the main stat.
    try std.testing.expectEqualStrings("create-equip 666 32841 15 5 11103 550 0", try joined(allocator, try createEquip(allocator, 666, 32841, 15, .{ .stat = 11103, .value = 550 }, &.{})));
    try std.testing.expectEqualStrings(
        "create-equip 666 32844 15 5 21103 1200 0 21103 480 1 12345 100 3",
        try joined(allocator, try createEquip(allocator, 666, 32844, 15, .{ .stat = 21103, .value = 1200 }, &.{
            .{ .stat = 21103, .value = 480, .amount = 1 },
            .{ .stat = 12345, .value = 100, .amount = 3 },
        })),
    );
}
