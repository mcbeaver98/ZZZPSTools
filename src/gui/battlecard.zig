//! One battle's card, in words (gui-design spec 14): the title, score, time, damage, each member's
//! gear and shares and the Bangboo, made from a `battles.Battle` and the names, so the page only
//! draws what it's given. No window code.

const std = @import("std");
const battlelist = @import("../battlelist.zig");
const battles = @import("../battles.zig");
const gameinfo = @import("../gameinfo.zig");
const loadout = @import("../loadout.zig");
const log = @import("../log.zig");
const names_mod = @import("../names.zig");
const system_mod = @import("../system.zig");
const taskstate = @import("taskstate.zig");

/// A picture's address for the page ("/images/agent-1041.png"), or null for a letter tile.
pub const Pictures = struct {
    context: *anyopaque,
    find: *const fn (context: *anyopaque, kind: gameinfo.Kind, id: u32) ?[]const u8,
};

/// What a card's words come from. Times are `system.localTime` of Unix seconds.
pub const Words = struct {
    names: names_mod.Names,
    info: gameinfo.Info,
    pictures: Pictures,
    system: system_mod.System,
};

pub const Pic = struct { name: []const u8, picture: ?[]const u8, letter: []const u8 };
pub const Set = struct { pic: Pic, pc: []const u8, bonus: ?[]const u8 };
pub const Gear = struct {
    weapon: ?struct { pic: Pic, line: []const u8 } = null,
    sets: []const Set = &.{},
    mains: []const []const u8 = &.{},
    subs: []const []const u8 = &.{},
};
pub const Member = struct { pic: Pic, invest: ?[]const u8, line1: ?[]const u8, line2: ?[]const u8, gear: Gear };
pub const Boo = struct { pic: Pic, line: []const u8 };
pub const Card = struct {
    /// "<session>/<folder>".
    key: []const u8,
    session: []const u8,
    folder: []const u8,
    /// "Battle 3".
    title: []const u8,
    /// "21:48", local.
    at: []const u8,
    best: bool,
    /// "2,151"; null when unfinished or unknown.
    score: ?[]const u8,
    unfinished: bool,
    /// "3:03".
    time: ?[]const u8,
    /// "92,511,231".
    damage: ?[]const u8,
    /// "92.5M".
    damage_short: ?[]const u8,
    /// "01 Sunbringer, 00 Norma, 21 Robin".
    team_line: []const u8,
    members: []const Member,
    bangboo: ?Boo,
    notes: []const []const u8,
};

const report_note = "This battle's report couldn't be read, so its score and shares aren't shown.";
const loadout_note = "This battle's loadout couldn't be read, so its gear isn't shown.";
const log_note = "This battle's combat log couldn't be read, so its damage isn't shown.";
const no_team_note = "No team was recorded for this battle.";

/// Hundredths of a percent as the page shows them: 5800 "58%", 3014 "30.1%", 350 "3.5%", 4 "0%".
pub fn share(buffer: []u8, hundredths: u32) []const u8 {
    const tenths = (@as(u64, hundredths) + 5) / 10;
    const text = if (tenths % 10 == 0)
        std.fmt.bufPrint(buffer, "{d}%", .{tenths / 10})
    else
        std.fmt.bufPrint(buffer, "{d}.{d}%", .{ tenths / 10, tenths % 10 });
    return text catch buffer[0..0];
}

/// Seconds as "3:03"; 3725 as "62:05".
pub fn clock(buffer: []u8, total: u32) []const u8 {
    return std.fmt.bufPrint(buffer, "{d}:{d:0>2}", .{ total / 60, total % 60 }) catch buffer[0..0];
}

/// "92.5M", "0.4M".
pub fn millions(buffer: []u8, n: u64) []const u8 {
    // Rounded to the nearest tenth without adding, so a saturated damage can't overflow.
    const tenths = n / 100_000 + @intFromBool(n % 100_000 >= 50_000);
    return std.fmt.bufPrint(buffer, "{d}.{d}M", .{ tenths / 10, tenths % 10 }) catch buffer[0..0];
}

/// The Unix seconds shown as a date run from the second day of 1970 (so any time zone stays after
/// the epoch) to the end of year 9999.
const first_shown_second: i64 = 86_400;
const last_shown_second: i64 = 253_402_300_799;

/// Local time of a Unix second that came from a file: clamped to years 1970 to 9999 first, because
/// an odd file's time must not crash the date maths. Display only.
pub fn localAt(system: system_mod.System, unix_seconds: i64) log.Time {
    return system.localTime(std.math.clamp(unix_seconds, first_shown_second, last_shown_second));
}

/// "21:48".
pub fn hourMinute(buffer: []u8, t: log.Time) []const u8 {
    return std.fmt.bufPrint(buffer, "{d:0>2}:{d:0>2}", .{ t.hour, t.minute }) catch buffer[0..0];
}

/// The first character of `name`, a whole UTF-8 character.
pub fn letterOf(name: []const u8) []const u8 {
    if (name.len == 0) return "?";
    const n = std.unicode.utf8ByteSequenceLength(name[0]) catch 1;
    return name[0..@min(n, name.len)];
}

/// A picture tile: the name, its picture when kept, and its first letter for a letter tile.
pub fn pic(words: Words, kind: gameinfo.Kind, id: u32, name: []const u8) Pic {
    return .{ .name = name, .picture = words.pictures.find(words.pictures.context, kind, id), .letter = letterOf(name) };
}

fn named(arena: std.mem.Allocator, found: ?[]const u8, label: []const u8, id: u32) ![]const u8 {
    return found orelse try std.fmt.allocPrint(arena, "{s} {d}", .{ label, id });
}

/// A stat's name from names.json, else "Stat <key>".
pub fn statName(arena: std.mem.Allocator, names: names_mod.Names, key: u32) ![]const u8 {
    for (names.stats) |s| if (@as(u32, s.id) == key) return s.name;
    return std.fmt.allocPrint(arena, "Stat {d}", .{key});
}

/// A share, or "—" for an anomaly share of 0.
fn anomalyText(arena: std.mem.Allocator, hundredths: u32) ![]const u8 {
    if (hundredths == 0) return "—";
    var buffer: [16]u8 = undefined;
    return arena.dupe(u8, share(&buffer, hundredths));
}

/// The W-Engine line, disc sets, main stats and substat rolls of `avatar`, in the card's words.
pub fn gearOf(arena: std.mem.Allocator, avatar: loadout.Avatar, words: Words) !Gear {
    var gear: Gear = .{};
    if (avatar.weapon) |w| {
        const name = try named(arena, words.names.wEngine(w.id), "W-Engine", w.id);
        var line: std.ArrayList(u8) = .empty;
        if (w.refine) |r| try line.print(arena, "R{d}", .{r});
        if (w.level) |l| {
            if (line.items.len > 0) try line.appendSlice(arena, " · ");
            try line.print(arena, "Lv{d}", .{l});
        }
        gear.weapon = .{ .pic = pic(words, .w_engine, w.id, name), .line = line.items };
    }

    const sets = try loadout.sets(arena, avatar.discs);
    const out_sets = try arena.alloc(Set, sets.len);
    for (sets, out_sets) |s, *o| {
        const name = try named(arena, words.names.discSet(s.set), "Disc set", s.set);
        var key: [16]u8 = undefined;
        const key_text = std.fmt.bufPrint(&key, "{d}", .{s.set}) catch unreachable;
        var bonus: ?[]const u8 = null;
        if (words.info.disc_sets.map.get(key_text)) |info| if (info.two.len > 0) {
            var text: std.ArrayList(u8) = .empty;
            for (info.two) |span| try text.appendSlice(arena, span.text);
            bonus = text.items;
        };
        o.* = .{ .pic = pic(words, .disc_set, s.set, name), .pc = if (s.pieces >= 4) "4pc" else "2pc", .bonus = bonus };
    }
    gear.sets = out_sets;

    var mains: std.ArrayList([]const u8) = .empty;
    for (loadout.mainStats(avatar.discs), 4..) |key, slot| if (key) |k| {
        try mains.append(arena, try std.fmt.allocPrint(arena, "[{d}] {s}", .{ slot, try statName(arena, words.names, k) }));
    };
    gear.mains = mains.items;

    var subs: std.ArrayList([]const u8) = .empty;
    for (try loadout.rolls(arena, avatar.discs, words.names.roll_order)) |r| {
        try subs.append(arena, try std.fmt.allocPrint(arena, "{s} ×{d}", .{ try statName(arena, words.names, r.key), r.rolls }));
    }
    gear.subs = subs.items;
    return gear;
}

fn sharesLine(arena: std.mem.Allocator, s: battles.Shares, with_damage: bool) ![]const u8 {
    var a: [16]u8 = undefined;
    var b: [16]u8 = undefined;
    const daze = share(&a, s.daze);
    const anomaly = try anomalyText(arena, s.anomaly);
    if (with_damage) {
        return std.fmt.allocPrint(arena, "Damage {s} · Daze {s} · Anomaly {s}", .{ share(&b, s.damage), daze, anomaly });
    }
    return std.fmt.allocPrint(arena, "Daze {s} · Anomaly {s}", .{ daze, anomaly });
}

fn memberOf(arena: std.mem.Allocator, agent: battles.Agent, words: Words) !Member {
    const name = try named(arena, words.names.character(agent.id), "Character", agent.id);
    var invest: ?[]const u8 = null;
    var mindscape: ?u32 = null;
    var gear: Gear = .{};
    if (agent.gear) |g| {
        mindscape = g.mindscape;
        if (g.mindscape) |m| if (g.weapon) |w| if (w.refine) |r| {
            invest = try std.fmt.allocPrint(arena, "{d}{d}", .{ m, r });
        };
        gear = try gearOf(arena, g, words);
    }

    var line1: std.ArrayList(u8) = .empty;
    if (mindscape) |m| try line1.print(arena, "M{d}", .{m});
    var line2: ?[]const u8 = null;
    var buffer: [24]u8 = undefined;
    var share_buffer: [16]u8 = undefined;
    var damage_part: ?[]const u8 = null;
    if (agent.shares) |s| {
        const damage_share = share(&share_buffer, s.damage);
        damage_part = if (agent.damage) |d|
            try std.fmt.allocPrint(arena, "{s} dmg ({s})", .{ millions(&buffer, d), damage_share })
        else
            try std.fmt.allocPrint(arena, "{s} dmg", .{damage_share});
        line2 = try std.fmt.allocPrint(arena, "Daze {s} · Anomaly {s}", .{ share(&buffer, s.daze), try anomalyText(arena, s.anomaly) });
    } else if (agent.damage) |d| {
        damage_part = try std.fmt.allocPrint(arena, "{s} dmg", .{millions(&buffer, d)});
    }
    if (damage_part) |p| {
        if (line1.items.len > 0) try line1.appendSlice(arena, " · ");
        try line1.appendSlice(arena, p);
    }

    return .{
        .pic = pic(words, .agent, agent.id, name),
        .invest = invest,
        .line1 = if (line1.items.len > 0) line1.items else null,
        .line2 = line2,
        .gear = gear,
    };
}

/// The battle's time in seconds: the results screen's (`time_s`), else the logger's battle clock
/// (`clock_s`) rounded down; null when neither is known, or the clock is NaN, negative, infinite
/// or beyond u32.
pub fn seconds(battle: battles.Battle) ?u32 {
    if (battle.time_s) |t| return t;
    const c = battle.clock_s orelse return null;
    if (!(c >= 0 and c < 4294967296.0)) return null;
    return @intFromFloat(@floor(c));
}

/// `best` is battlelist.bests' flag for this battle. Everything is allocated with `arena`.
pub fn card(arena: std.mem.Allocator, battle: battles.Battle, best: bool, words: Words) !Card {
    var buffer: [32]u8 = undefined;

    const members = try arena.alloc(Member, battle.agents.len);
    for (battle.agents, members) |agent, *m| m.* = try memberOf(arena, agent, words);

    var team: std.ArrayList(u8) = .empty;
    for (members, 0..) |m, i| {
        if (i > 0) try team.appendSlice(arena, ", ");
        if (m.invest) |v| try team.print(arena, "{s} ", .{v});
        try team.appendSlice(arena, m.pic.name);
    }

    var boo: ?Boo = null;
    if (battle.bangboo) |b| {
        const name = try named(arena, words.names.bangboo(b.id), "Bangboo", b.id);
        boo = .{ .pic = pic(words, .bangboo, b.id, name), .line = try sharesLine(arena, b.shares, true) };
    }

    var notes: std.ArrayList([]const u8) = .empty;
    if (battle.report == .unreadable) try notes.append(arena, report_note);
    if (battle.loadout == .unreadable) try notes.append(arena, loadout_note);
    if (battle.log == .unreadable) try notes.append(arena, log_note);
    if (battle.agents.len == 0) try notes.append(arena, no_team_note);

    const unfinished = battlelist.isUnfinished(battle);

    return .{
        .key = try std.fmt.allocPrint(arena, "{s}/{s}", .{ battle.session, battle.folder }),
        .session = battle.session,
        .folder = battle.folder,
        .title = try std.fmt.allocPrint(arena, "Battle {d}", .{battle.number}),
        .at = try arena.dupe(u8, hourMinute(&buffer, localAt(words.system, battlelist.when(battle)))),
        .best = best,
        .score = if (battlelist.shownScore(battle)) |s| try arena.dupe(u8, taskstate.grouped(&buffer, s)) else null,
        .unfinished = unfinished,
        .time = if (seconds(battle)) |s| try arena.dupe(u8, clock(&buffer, s)) else null,
        .damage = if (battle.total_damage) |d| try arena.dupe(u8, taskstate.grouped(&buffer, d)) else null,
        .damage_short = if (battle.total_damage) |d| try arena.dupe(u8, millions(&buffer, d)) else null,
        .team_line = team.items,
        .members = members,
        .bangboo = boo,
        .notes = notes.items,
    };
}

// ---- tests ----

const testing = std.testing;
const ts = @import("../testing.zig");

const FakePictures = struct {
    fn find(_: *anyopaque, kind: gameinfo.Kind, id: u32) ?[]const u8 {
        if (kind == .agent and id == 1641) return "/images/agent-1641.png";
        return null;
    }
    var dummy: u8 = 0;
    fn pictures() Pictures {
        return .{ .context = &dummy, .find = find };
    }
};

fn wordsFor(arena: std.mem.Allocator, fake: *ts.FakeSystem) !Words {
    var info: gameinfo.Info = .{};
    const two = try arena.dupe(@import("../marks.zig").Span, &.{
        .{ .text = "ATK +" },
        .{ .text = "10%", .color = "#FFAA00" },
        .{ .text = "." },
    });
    try info.disc_sets.map.put(arena, "330", .{ .name = "Test Set", .two = two });
    return .{
        .names = try names_mod.parse(arena, names_mod.built_in),
        .info = info,
        .pictures = FakePictures.pictures(),
        .system = fake.system(),
    };
}

const subs_1: []const loadout.Stat = &.{ .{ .key = 21103, .base = 24, .rolls = 3 }, .{ .key = 12102, .base = 300, .rolls = 1 } };
const subs_4: []const loadout.Stat = &.{.{ .key = 12102, .base = 300, .rolls = 2 }};
const discs_1641: []const loadout.Disc = &.{
    .{ .slot = 1, .id = 33041, .level = 15, .subs = subs_1 },
    .{ .slot = 4, .id = 33044, .level = 15, .main = .{ .key = 20103, .base = 480, .rolls = 0 }, .subs = subs_4 },
};

fn teamBattle() battles.Battle {
    const agents = [_]battles.Agent{
        .{ .id = 1641, .shares = .{ .damage = 3014, .daze = 3690, .anomaly = 7150 }, .damage = 28_000_000, .gear = .{
            .id = 1641,
            .mindscape = 2,
            .weapon = .{ .id = 14164, .level = 60, .refine = 1, .star = 5 },
            .discs = discs_1641,
        } },
        .{ .id = 1561, .shares = .{ .damage = 3030, .daze = 2590, .anomaly = 2310 }, .damage = 800 },
        .{ .id = 1581, .shares = .{ .damage = 3100, .daze = 3380, .anomaly = 0 }, .damage = 1500 },
    };
    return .{
        .session = "2026-10-22_14-51-59",
        .folder = "B03 2151 PHX-VEL-REM",
        .number = 3,
        .reported = 1_792_000_200,
        .score = 2151,
        .result = 2,
        .time_s = 183,
        .total_damage = 92_511_231,
        .agents = &agents,
        .bangboo = .{ .id = 54022, .shares = .{ .damage = 860, .daze = 350, .anomaly = 540 } },
        .report = .read,
        .loadout = .read,
        .log = .read,
    };
}

test "shares, clocks and damage read as the mock-up's" {
    var b: [32]u8 = undefined;
    try testing.expectEqualStrings("58%", share(&b, 5800));
    try testing.expectEqualStrings("30.1%", share(&b, 3014));
    try testing.expectEqualStrings("30.2%", share(&b, 3015));
    try testing.expectEqualStrings("3.5%", share(&b, 350));
    try testing.expectEqualStrings("0.1%", share(&b, 5));
    try testing.expectEqualStrings("0%", share(&b, 4));
    try testing.expectEqualStrings("0%", share(&b, 0));
    try testing.expectEqualStrings("3:03", clock(&b, 183));
    try testing.expectEqualStrings("0:59", clock(&b, 59));
    try testing.expectEqualStrings("62:05", clock(&b, 3725));
    try testing.expectEqualStrings("92.5M", millions(&b, 92_511_231));
    try testing.expectEqualStrings("0.4M", millions(&b, 412_000));
    try testing.expectEqualStrings("07:05", hourMinute(&b, .{ .hour = 7, .minute = 5 }));
}

test "a logger battle's card has its damage, shares, gear and Bangboo" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: ts.FakeSystem = .{};
    const c = try card(arena, teamBattle(), true, try wordsFor(arena, &fake));

    try testing.expectEqualStrings("Battle 3", c.title);
    try testing.expectEqualStrings("2026-10-22_14-51-59/B03 2151 PHX-VEL-REM", c.key);
    try testing.expect(c.best);
    try testing.expect(!c.unfinished);
    try testing.expectEqualStrings("2,151", c.score.?);
    try testing.expectEqualStrings("3:03", c.time.?);
    try testing.expectEqualStrings("92,511,231", c.damage.?);
    try testing.expectEqualStrings("92.5M", c.damage_short.?);
    try testing.expectEqual(@as(usize, 3), c.members.len);

    const m = c.members[0];
    try testing.expectEqualStrings("21", m.invest.?);
    try testing.expectEqualStrings("M2 · 28.0M dmg (30.1%)", m.line1.?);
    try testing.expectEqualStrings("Daze 36.9% · Anomaly 71.5%", m.line2.?);
    try testing.expectEqualStrings("/images/agent-1641.png", m.pic.picture.?);
    try testing.expectEqualStrings("R1 · Lv60", m.gear.weapon.?.line);
    try testing.expectEqual(@as(usize, 1), m.gear.sets.len);
    try testing.expectEqualStrings("2pc", m.gear.sets[0].pc);
    try testing.expectEqualStrings("ATK +10%.", m.gear.sets[0].bonus.?);
    try testing.expectEqual(@as(usize, 1), m.gear.mains.len);
    try testing.expectEqualStrings("[4] Crit Rate", m.gear.mains[0]);
    try testing.expectEqual(@as(usize, 2), m.gear.subs.len);
    try testing.expectEqualStrings("Crit DMG ×3", m.gear.subs[0]);
    try testing.expectEqualStrings("ATK% ×3", m.gear.subs[1]);

    try testing.expect(c.members[1].pic.picture == null);
    try testing.expect(c.members[2].pic.picture == null);
    try testing.expectEqualStrings(c.members[1].pic.name[0..1], c.members[1].pic.letter);
    try testing.expectEqualStrings("Anomaly —", c.members[2].line2.?["Daze 33.8% · ".len..]);
    try testing.expect(c.members[1].invest == null);

    const boo = c.bangboo.?;
    try testing.expectEqualStrings("Damage 8.6% · Daze 3.5% · Anomaly 5.4%", boo.line);
    try testing.expectEqual(@as(usize, 0), c.notes.len);
}

test "without the logger an agent's damage is its share" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: ts.FakeSystem = .{};
    var battle = teamBattle();
    battle.total_damage = null;
    battle.log = .missing;
    var agents = [_]battles.Agent{battle.agents[0]};
    agents[0].damage = null;
    battle.agents = &agents;
    const c = try card(arena, battle, false, try wordsFor(arena, &fake));
    try testing.expect(c.damage == null);
    try testing.expect(c.damage_short == null);
    try testing.expectEqualStrings("M2 · 30.1% dmg", c.members[0].line1.?);
}

test "an unfinished battle shows no score" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: ts.FakeSystem = .{};
    var battle = teamBattle();
    battle.result = 3;
    battle.score = 1500;
    const c = try card(arena, battle, false, try wordsFor(arena, &fake));
    try testing.expect(c.score == null);
    try testing.expect(c.unfinished);
}

test "what names.json lacks gets a plain name and a letter" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: ts.FakeSystem = .{};
    const subs: []const loadout.Stat = &.{.{ .key = 99999, .base = 1, .rolls = 1 }};
    const discs: []const loadout.Disc = &.{
        .{ .slot = 1, .id = 39901, .subs = subs },
        .{ .slot = 2, .id = 39902 },
    };
    const agents = [_]battles.Agent{.{ .id = 1999, .gear = .{ .id = 1999, .weapon = .{ .id = 14199 }, .discs = discs } }};
    var battle = teamBattle();
    battle.agents = &agents;
    battle.bangboo = .{ .id = 54099, .shares = .{ .damage = 0, .daze = 0, .anomaly = 0 } };
    const c = try card(arena, battle, false, try wordsFor(arena, &fake));
    const m = c.members[0];
    try testing.expectEqualStrings("Character 1999", m.pic.name);
    try testing.expectEqualStrings("C", m.pic.letter);
    try testing.expectEqualStrings("W-Engine 14199", m.gear.weapon.?.pic.name);
    try testing.expectEqualStrings("Disc set 399", m.gear.sets[0].pic.name);
    try testing.expect(m.gear.sets[0].bonus == null);
    try testing.expectEqualStrings("Stat 99999 ×1", m.gear.subs[0]);
    try testing.expectEqualStrings("Bangboo 54099", c.bangboo.?.pic.name);
    try testing.expectEqualStrings("Damage 0% · Daze 0% · Anomaly —", c.bangboo.?.line);
}

test "a file that couldn't be read is said on its card" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: ts.FakeSystem = .{};
    const words = try wordsFor(arena, &fake);

    var battle = teamBattle();
    battle.report = .unreadable;
    battle.loadout = .unreadable;
    battle.log = .unreadable;
    var c = try card(arena, battle, false, words);
    try testing.expectEqual(@as(usize, 3), c.notes.len);
    try testing.expectEqualStrings("This battle's report couldn't be read, so its score and shares aren't shown.", c.notes[0]);
    try testing.expectEqualStrings("This battle's loadout couldn't be read, so its gear isn't shown.", c.notes[1]);
    try testing.expectEqualStrings("This battle's combat log couldn't be read, so its damage isn't shown.", c.notes[2]);

    battle = teamBattle();
    battle.agents = &.{};
    battle.bangboo = null;
    c = try card(arena, battle, false, words);
    try testing.expectEqual(@as(usize, 1), c.notes.len);
    try testing.expectEqualStrings("No team was recorded for this battle.", c.notes[0]);

    battle.report = .missing;
    battle.loadout = .missing;
    battle.log = .missing;
    battle.agents = teamBattle().agents;
    c = try card(arena, battle, false, words);
    try testing.expectEqual(@as(usize, 0), c.notes.len);
}

test "the start time is local" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: ts.FakeSystem = .{};
    var battle = teamBattle();
    // 2026-11-02 21:48:00 UTC.
    battle.awake_ms = 1_793_656_080_000;
    const c = try card(arena, battle, false, try wordsFor(arena, &fake));
    try testing.expectEqualStrings("17:48", c.at);
}

test "a battle's time is the results screen's, else the battle clock" {
    var b = teamBattle();
    b.time_s = 183;
    b.clock_s = 190.7;
    try testing.expectEqual(@as(?u32, 183), seconds(b));
    b.time_s = null;
    try testing.expectEqual(@as(?u32, 190), seconds(b));
    for ([_]f64{ std.math.nan(f64), -1, std.math.inf(f64), 5e9 }) |odd| {
        b.clock_s = odd;
        try testing.expectEqual(@as(?u32, null), seconds(b));
    }
    b.clock_s = null;
    try testing.expectEqual(@as(?u32, null), seconds(b));
}

test "a saturated damage rounds without overflowing" {
    var b: [32]u8 = undefined;
    try testing.expectEqualStrings("18446744073709.6M", millions(&b, std.math.maxInt(u64)));
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: ts.FakeSystem = .{};
    var agents = [_]battles.Agent{.{ .id = 1641, .damage = std.math.maxInt(u64) }};
    var battle = teamBattle();
    battle.total_damage = std.math.maxInt(u64);
    battle.agents = &agents;
    const c = try card(arena, battle, false, try wordsFor(arena, &fake));
    try testing.expectEqualStrings("18446744073709.6M", c.damage_short.?);
    try testing.expectEqualStrings("18446744073709.6M dmg", c.members[0].line1.?);
}

test "an absurd start time still gives a valid clock time" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: ts.FakeSystem = .{};
    const words = try wordsFor(arena, &fake);
    for ([_]i64{ 9_999_999_999_999_999, -9_999_999_999_999_999, std.math.maxInt(i64), std.math.minInt(i64) }) |odd| {
        var battle = teamBattle();
        battle.awake_ms = odd;
        const c = try card(arena, battle, false, words);
        try testing.expectEqual(@as(usize, 5), c.at.len);
        try testing.expectEqual(@as(u8, ':'), c.at[2]);
        try testing.expect(std.ascii.isDigit(c.at[0]) and std.ascii.isDigit(c.at[1]) and std.ascii.isDigit(c.at[3]) and std.ascii.isDigit(c.at[4]));
    }
}

test "damage without shares reads as its millions alone, or after the Mindscape" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: ts.FakeSystem = .{};
    const words = try wordsFor(arena, &fake);
    var agents = [_]battles.Agent{
        .{ .id = 1641, .damage = 28_000_000, .gear = .{ .id = 1641, .mindscape = 2 } },
        .{ .id = 1561, .damage = 800_000 },
    };
    var battle = teamBattle();
    battle.agents = &agents;
    const c = try card(arena, battle, false, words);
    try testing.expectEqualStrings("M2 · 28.0M dmg", c.members[0].line1.?);
    try testing.expectEqualStrings("0.8M dmg", c.members[1].line1.?);
    try testing.expect(c.members[0].line2 == null);
}
