//! A character's stats as the game's own page shows them, worked out from the installed server's tables
//! (`assets/filecfg/*.zon`), so they are always that version's and need no internet (Loadout's design, 6).
//! It adds up what the server does when a battle starts (`createMap` in gamesv's `logic/battle.zig`): the
//! character, their W-Engine, the discs and the 2-piece bonuses, each part rounded as there but the
//! W-Engine's first stat, which the page rounds another way (`engineStats`). What the game's page leaves out
//! is left out here too: W-Engine effects, 4-piece bonuses and what a Core Skill does in battle. No window
//! code; it only reads.

const std = @import("std");
const items = @import("items.zig");
const names_mod = @import("names.zig");
const Conversion = names_mod.Conversion;

/// A stat's ID and how much of it, as the tables write a bonus.
const Bonus = struct { property: u32, value: u32 };

/// `growth` is for every level after the first, in ten-thousandths.
const CharacterRow = struct {
    id: u32,
    hp_max: u32,
    health_growth: u32,
    attack: u32,
    attack_growth: u32,
    defence: u32,
    defence_growth: u32,
    crit: u32,
    crit_damage: u32,
    /// Laceration DMG. Game versions before the Armorers don't have it.
    sharp_critical_damage: u32 = 0,
    /// Impact, Anomaly Proficiency and Anomaly Mastery.
    break_stun: u32,
    element_mystery: u32,
    element_abnormal_power: u32,
    /// Energy Regen.
    sp_recover: u32 = 0,
    weapon_type: u32,
    element: []const u32 = &.{},
};
/// `id` is the rank, 1 to 6.
const RankRow = struct { avatar_id: u32, id: u32, hp_max: u32, attack: u32, defence: u32 };
/// `skill_id` is the character × 1000 + the Core Skill level − 1. Level 1 has no row.
const CoreRow = struct { skill_id: u32, propertys: []const Bonus };
/// `avatar_id` is the character it was made for, or 0.
const EngineRow = struct { item_id: u32, base_property: Bonus, rand_property: Bonus, avatar_id: u32 = 0 };
const EngineLevelRow = struct { rarity: u32, level: u32, rate: u32 };
const EngineStarRow = struct { rarity: u32, star: u32, star_rate: u32, rand_rate: u32 };
const DiscLevelRow = struct { rarity: u32, level: u32, property_rate: u32 };
/// `id` is the set × 100. The bonuses are the 2-piece ones, when they're plain stats.
const SetRow = struct { id: u32, primary_suit_propertys: []const Bonus };

pub const Tables = struct {
    characters: []const CharacterRow,
    ranks: []const RankRow,
    cores: []const CoreRow,
    w_engines: []const EngineRow,
    engine_levels: []const EngineLevelRow,
    engine_stars: []const EngineStarRow,
    disc_levels: []const DiscLevelRow,
    sets: []const SetRow,
};

/// The server's name for each of them.
const file_names = .{
    .characters = "AvatarBattleTemplateTb",
    .ranks = "AvatarLevelAdvanceTemplateTb",
    .cores = "AvatarPassiveSkillTemplateTb",
    .w_engines = "WeaponTemplateTb",
    .engine_levels = "WeaponLevelTemplateTb",
    .engine_stars = "WeaponStarTemplateTb",
    .disc_levels = "EquipmentLevelTemplateTb",
    .sets = "EquipmentSuitTemplateTb",
};

/// The tables of the server source folder `source`, or null when one is missing, empty or can't be read:
/// no stats are better than wrong ones.
pub fn load(arena: std.mem.Allocator, io: std.Io, source: []const u8) !?Tables {
    var tables: Tables = undefined;
    inline for (@typeInfo(Tables).@"struct".field_names) |field| {
        const One = std.meta.Elem(@FieldType(Tables, field));
        @field(tables, field) = try items.table(One, arena, io, source, @field(file_names, field));
        if (@field(tables, field).len == 0) return null;
    }
    return tables;
}

/// For tests: writes `tables` under `source`, as the files `load` reads.
pub fn writeTestFiles(a: std.mem.Allocator, source: []const u8, tables: Tables) !void {
    var folder = try std.Io.Dir.cwd().createDirPathOpen(testing.io, try std.fs.path.join(a, &.{ source, "assets", "filecfg" }), .{});
    defer folder.close(testing.io);
    inline for (@typeInfo(Tables).@"struct".field_names) |field| {
        var text: std.Io.Writer.Allocating = .init(a);
        try std.zon.stringify.serialize(@field(tables, field), .{}, &text.writer);
        try folder.writeFile(testing.io, .{ .sub_path = @field(file_names, field) ++ ".zon", .data = text.written() });
    }
}

/// `rank` is 1 to 6 and `core` the Core Skill's level, 1 to 7.
pub const Who = struct { id: u32, level: u32, rank: u32, core: u32 };
/// `star` is its Modification.
pub const Engine = struct { id: u32, level: u32, star: u32 };
/// A disc's stat: its ID, the value one roll or a level 0 main stat has, and a substat's rolls.
pub const Line = struct { key: u32, base: u32, rolls: u32 = 0 };
/// `id` is the set × 100 + the rarity × 10 + the slot. With `set_known` false its set isn't chosen yet,
/// and counts for no bonus.
pub const Disc = struct { id: u32, level: u32, set_known: bool = true, main: ?Line = null, subs: []const Line = &.{} };

/// A stat family is the first three digits of its IDs: 121 is ATK, made of 12101 (base), 12102 (%) and
/// 12103 (flat). Percentages are kept in hundredths of one.
const Family = struct { id: u32, label: []const u8, kind: enum { whole, percent, hundredths } };
const families = [_]Family{
    .{ .id = 111, .label = "HP", .kind = .whole },
    .{ .id = 121, .label = "ATK", .kind = .whole },
    .{ .id = 131, .label = "DEF", .kind = .whole },
    .{ .id = 122, .label = "Impact", .kind = .whole },
    .{ .id = 201, .label = "Crit Rate", .kind = .percent },
    .{ .id = 211, .label = "Crit DMG", .kind = .percent },
    .{ .id = 213, .label = "Laceration DMG", .kind = .percent },
    .{ .id = 314, .label = "Anomaly Mastery", .kind = .whole },
    .{ .id = 312, .label = "Anomaly Proficiency", .kind = .whole },
    .{ .id = 123, .label = "Sheer Force", .kind = .whole },
    .{ .id = 231, .label = "PEN Ratio", .kind = .percent },
    .{ .id = 232, .label = "Flat PEN", .kind = .whole },
    .{ .id = 315, .label = "Physical DMG Bonus", .kind = .percent },
    .{ .id = 316, .label = "Fire DMG Bonus", .kind = .percent },
    .{ .id = 317, .label = "Ice DMG Bonus", .kind = .percent },
    .{ .id = 318, .label = "Electric DMG Bonus", .kind = .percent },
    .{ .id = 323, .label = "Wind DMG Bonus", .kind = .percent },
    .{ .id = 319, .label = "Ether DMG Bonus", .kind = .percent },
    .{ .id = 305, .label = "Energy Regen", .kind = .hundredths },
};

fn placeOf(family: u32) ?usize {
    for (families, 0..) |known, i| if (known.id == family) return i;
    return null;
}

/// A stat family's name, or null for one this doesn't know.
pub fn labelOf(family: u32) ?[]const u8 {
    return families[placeOf(family) orelse return null].label;
}

/// The server's attribute numbers, and the DMG Bonus each has.
const Attribute = struct { element: u32, name: []const u8, family: u32 };
const attributes = [_]Attribute{
    .{ .element = 200, .name = "Physical", .family = 315 },
    .{ .element = 201, .name = "Fire", .family = 316 },
    .{ .element = 202, .name = "Ice", .family = 317 },
    .{ .element = 203, .name = "Electric", .family = 318 },
    .{ .element = 204, .name = "Wind", .family = 323 },
    .{ .element = 205, .name = "Ether", .family = 319 },
};

fn attribute(element: u32) ?Attribute {
    for (attributes) |known| if (known.element == element) return known;
    return null;
}

/// "Fire" for the server's 201, or null for one without a DMG Bonus of its own.
pub fn attributeOf(element: u32) ?[]const u8 {
    return (attribute(element) orelse return null).name;
}

const rupture = 6;
const armorer = 7;

/// "Attack" for the server's `weapon_type` 1, or null for one this doesn't know.
pub fn specialtyOf(weapon_type: u32) ?[]const u8 {
    return switch (weapon_type) {
        1 => "Attack",
        2 => "Stun",
        3 => "Anomaly",
        4 => "Support",
        5 => "Defense",
        rupture => "Rupture",
        armorer => "Armorer",
        else => null,
    };
}

/// The W-Engine made for `character`, or null.
pub fn signatureOf(tables: Tables, character: u32) ?u32 {
    for (tables.w_engines) |row| if (row.avatar_id == character) return row.item_id;
    return null;
}

/// The attribute and specialty numbers of `character`, for before a UID or a save is there. Null when the
/// tables lack them.
pub fn kindOf(tables: Tables, character: u32) ?struct { weapon_type: u32, element: u32 } {
    for (tables.characters) |row| if (row.id == character) return .{ .weapon_type = row.weapon_type, .element = if (row.element.len > 0) row.element[0] else 0 };
    return null;
}

/// Every bonus added up under its own ID, so one nobody thought of still counts.
const Sums = struct {
    map: std.array_hash_map.Auto(u32, u64) = .empty,

    fn add(self: *Sums, arena: std.mem.Allocator, id: u32, value: u64) !void {
        const entry = try self.map.getOrPutValue(arena, id, 0);
        entry.value_ptr.* +|= value;
    }

    fn of(self: Sums, id: u32) u64 {
        return self.map.get(id) orelse 0;
    }

    /// The base, the percentage of it (cut to a whole number, but HP's goes up), and what's added flat.
    fn stat(self: Sums, family: u32) u32 {
        const base = self.of(family * 100 + 1);
        const scaled = base *| self.of(family * 100 + 2);
        const part = if (family == 111) (scaled +| 9999) / 10000 else scaled / 10000;
        return std.math.lossyCast(u32, base +| part +| self.of(family * 100 + 3));
    }
};

/// Both of a W-Engine's stats at its level and Modification, as the game's page has them, or null when the
/// tables lack one of them. The servers round the level's part of the first one and the Modification's each on
/// their own, so in battle nine W-Engines give 1 less.
fn engineStats(tables: Tables, engine: Engine) ?[2]Bonus {
    const row = for (tables.w_engines) |row| {
        if (row.item_id == engine.id) break row;
    } else return null;
    const rarity = engine.id / 1000 % 10;
    const rate = for (tables.engine_levels) |level| {
        if (level.rarity == rarity and level.level == engine.level) break level.rate;
    } else return null;
    const star = for (tables.engine_stars) |star| {
        if (star.rarity == rarity and star.star == engine.star) break star;
    } else return null;
    const first = row.base_property;
    const second = row.rand_property;
    return .{
        .{ .property = first.property, .value = first.value +| share(first.value, rate +| star.star_rate) },
        .{ .property = second.property, .value = second.value + share(second.value, star.rand_rate) },
    };
}

/// `rate` ten-thousandths of `value`, cut to a whole number.
fn share(value: u32, rate: u32) u32 {
    return std.math.lossyCast(u32, @as(u64, value) * rate / 10000);
}

/// What a conversion added, for the hover text.
pub const Added = struct { from: u32, to: u32, amount: u32, points: u32 };

pub const Sheet = struct {
    values: [families.len]u32,
    added: []const Added,
    weapon_type: u32,
    element: u32,

    /// Percentages in hundredths; 0 for a family this doesn't know.
    pub fn get(self: Sheet, family: u32) u32 {
        return self.values[placeOf(family) orelse return 0];
    }
};

/// The stats of `who` with `engine` and `discs` on. Null when the tables lack them, their rank or Core Skill
/// level, or the W-Engine or a level given.
pub fn work(arena: std.mem.Allocator, tables: Tables, conversions: []const Conversion, who: Who, engine: ?Engine, discs: []const Disc) !?Sheet {
    const row = for (tables.characters) |row| {
        if (row.id == who.id) break row;
    } else return null;
    const rank = for (tables.ranks) |rank| {
        if (rank.avatar_id == who.id and rank.id == who.rank) break rank;
    } else return null;

    var sums: Sums = .{};
    for ([_][4]u32{
        .{ 11101, row.hp_max, row.health_growth, rank.hp_max },
        .{ 12101, row.attack, row.attack_growth, rank.attack },
        .{ 13101, row.defence, row.defence_growth, rank.defence },
    }) |base| {
        try sums.add(arena, base[0], base[1]);
        try sums.add(arena, base[0], share(who.level -| 1, base[2]));
        try sums.add(arena, base[0], base[3]);
    }
    for ([_]Bonus{
        .{ .property = 12201, .value = row.break_stun },
        .{ .property = 20101, .value = row.crit },
        .{ .property = 21101, .value = row.crit_damage },
        .{ .property = 21301, .value = row.sharp_critical_damage },
        .{ .property = 30501, .value = row.sp_recover },
        .{ .property = 31201, .value = row.element_mystery },
        .{ .property = 31401, .value = row.element_abnormal_power },
    }) |given| try sums.add(arena, given.property, given.value);
    if (who.core > 1) {
        const core = for (tables.cores) |core| {
            if (core.skill_id == who.id * 1000 + who.core - 1) break core;
        } else return null;
        for (core.propertys) |bonus| try sums.add(arena, bonus.property, bonus.value);
    }
    if (engine) |worn| {
        for (engineStats(tables, worn) orelse return null) |bonus| try sums.add(arena, bonus.property, bonus.value);
    }
    for (discs) |disc| {
        const rate = for (tables.disc_levels) |level| {
            if (level.rarity == disc.id / 10 % 10 and level.level == disc.level) break level.property_rate;
        } else return null;
        if (disc.main) |main| {
            try sums.add(arena, main.key, main.base);
            try sums.add(arena, main.key, share(main.base, rate));
        }
        for (disc.subs) |line| try sums.add(arena, line.key, @as(u64, line.base) * line.rolls);
    }
    for (tables.sets) |set| {
        var worn: usize = 0;
        for (discs) |disc| {
            if (disc.set_known and disc.id / 100 * 100 == set.id) worn += 1;
        }
        if (worn < 2) continue;
        for (set.primary_suit_propertys) |bonus| try sums.add(arena, bonus.property, bonus.value);
    }

    var sheet: Sheet = .{ .values = undefined, .added = &.{}, .weapon_type = row.weapon_type, .element = if (row.element.len > 0) row.element[0] else 0 };
    for (families, &sheet.values) |family, *value| value.* = sums.stat(family.id);

    // Every conversion reads its stat before any is added.
    const own = for (conversions) |conversion| {
        if (conversion.character == who.id) break true;
    } else false;
    var added: std.ArrayList(Added) = .empty;
    for (conversions) |conversion| {
        if (if (own) conversion.character != who.id else conversion.weapon_type != row.weapon_type) continue;
        const points = conversion.at(who.core);
        try added.append(arena, .{ .from = conversion.from, .to = conversion.to, .amount = converted(sheet.get(conversion.from), points), .points = points });
    }
    for (added.items) |one| sheet.values[placeOf(one.to) orelse continue] +|= one.amount;
    sheet.added = added.items;
    return sheet;
}

/// `points` ten-thousandths of `value`, divided first and then multiplied, as the game's own page does it.
/// Now and then that's one less than the other way round.
fn converted(value: u32, points: u32) u32 {
    @setFloatMode(.strict);
    return @intFromFloat(@as(f64, @floatFromInt(value)) / 10_000.0 * @as(f64, @floatFromInt(points)));
}

pub const Row = struct { label: []const u8, value: []const u8, hover: ?[]const u8 };

/// The stats to show, in the game's order: Laceration DMG for an Armorer, Sheer Force instead of PEN for a
/// Rupture character, the DMG Bonus of the character's own attribute and then any other above 0, and Energy
/// Regen for those who have it.
pub fn rows(arena: std.mem.Allocator, sheet: Sheet) ![]const Row {
    var shown: std.ArrayList(u32) = .empty;
    try shown.appendSlice(arena, &.{ 111, 121, 131, 122, 201, 211 });
    if (sheet.weapon_type == armorer) try shown.append(arena, 213);
    try shown.appendSlice(arena, &.{ 314, 312 });
    try shown.appendSlice(arena, if (sheet.weapon_type == rupture) &.{123} else &.{ 231, 232 });
    const own: ?u32 = if (attribute(sheet.element)) |known| known.family else null;
    if (own) |family| try shown.append(arena, family);
    for (attributes) |other| if (other.family != own and sheet.get(other.family) > 0) try shown.append(arena, other.family);
    if (sheet.get(305) > 0) try shown.append(arena, 305);

    const out = try arena.alloc(Row, shown.items.len);
    for (shown.items, out) |family, *row| row.* = .{
        .label = labelOf(family).?,
        .value = try valueText(arena, family, sheet.get(family)),
        .hover = try hoverText(arena, sheet, family),
    };
    return out;
}

/// "Includes 512 from ATK: 30% of it." for each conversion into `family`, a line each.
fn hoverText(arena: std.mem.Allocator, sheet: Sheet, family: u32) !?[]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (sheet.added) |one| {
        if (one.to != family) continue;
        if (text.items.len > 0) try text.append(arena, '\n');
        const amount = try valueText(arena, family, one.amount);
        const from = labelOf(one.from) orelse continue;
        const line = if (families[placeOf(family).?].kind == .percent)
            try std.fmt.allocPrint(arena, "Includes {s} from {s}: {s} for every 1%.", .{ amount, from, try decimals(arena, one.points / 100, "%") })
        else
            try std.fmt.allocPrint(arena, "Includes {s} from {s}: {s} of it.", .{ amount, from, try percent(arena, one.points) });
        try text.appendSlice(arena, line);
    }
    return if (text.items.len > 0) text.items else null;
}

/// "ATK 713 · Crit Rate 24%": what a W-Engine gives. Null when the tables lack it.
pub fn engineText(arena: std.mem.Allocator, tables: Tables, engine: Engine) !?[]const u8 {
    const both = engineStats(tables, engine) orelse return null;
    var text: std.ArrayList(u8) = .empty;
    for (both) |bonus| {
        if (text.items.len > 0) try text.appendSlice(arena, " · ");
        const label = labelOf(bonus.property / 100) orelse return null;
        try text.print(arena, "{s} {s}", .{ label, try amountText(arena, bonus.property, bonus.value) });
    }
    return text.items;
}

/// What `amount` of the stat with ID `key` is on its own: "67.2%" of Crit DMG, "33%" of ATK%, "38" Flat ATK.
pub fn amountText(arena: std.mem.Allocator, key: u32, amount: u32) ![]const u8 {
    if (key % 100 == 2) return percent(arena, amount);
    return valueText(arena, key / 100, amount);
}

fn valueText(arena: std.mem.Allocator, family: u32, value: u32) ![]const u8 {
    const kind = if (placeOf(family)) |i| families[i].kind else .whole;
    return switch (kind) {
        .whole => whole(arena, value),
        .percent => percent(arena, value),
        .hundredths => decimals(arena, value, ""),
    };
}

/// "15,091".
fn whole(arena: std.mem.Allocator, n: u32) ![]const u8 {
    if (n < 1000) return std.fmt.allocPrint(arena, "{d}", .{n});
    return std.fmt.allocPrint(arena, "{s},{d:0>3}", .{ try whole(arena, n / 1000), n % 1000 });
}

/// "74.6%" for 7,460 hundredths, one decimal at the most.
fn percent(arena: std.mem.Allocator, hundredths: u32) ![]const u8 {
    return decimals(arena, (hundredths +| 5) / 10 * 10, "%");
}

/// "1.92" for 192 and "1.2" for 120, then `unit`.
fn decimals(arena: std.mem.Allocator, hundredths: u32, unit: []const u8) ![]const u8 {
    const rest = hundredths % 100;
    if (rest == 0) return std.fmt.allocPrint(arena, "{d}{s}", .{ hundredths / 100, unit });
    if (rest % 10 == 0) return std.fmt.allocPrint(arena, "{d}.{d}{s}", .{ hundredths / 100, rest / 10, unit });
    return std.fmt.allocPrint(arena, "{d}.{d:0>2}{s}", .{ hundredths / 100, rest, unit });
}

const testing = std.testing;

/// A substat's line with the value names.json has for it.
fn sub(key: u32, rolls: u32) Line {
    const base: u32 = switch (key) {
        21103, 13102 => 480,
        12102, 11102 => 300,
        20103 => 240,
        11103 => 112,
        12103 => 19,
        13103 => 15,
        31203, 23203 => 9,
        else => unreachable,
    };
    return .{ .key = key, .base = base, .rolls = rolls };
}

/// Six discs: `four` on discs 1 to 4 and `two` on 5 and 6, discs 1 to 3 with their one main stat each.
fn six(four: u32, two: u32, level: u32, mains: [3]Line, subs: [6][]const Line) [6]Disc {
    const all = [6]Line{ .{ .key = 11103, .base = 550 }, .{ .key = 12103, .base = 79 }, .{ .key = 13103, .base = 46 }, mains[0], mains[1], mains[2] };
    var out: [6]Disc = undefined;
    for (&out, all, subs, 0..) |*disc, main, lines, i| {
        const set = if (i < 4) four else two;
        disc.* = .{ .id = set * 100 + 41 + @as(u32, @intCast(i)), .level = level, .main = main, .subs = lines };
    }
    return out;
}

const crit_rate: Line = .{ .key = 20103, .base = 600 };
const crit_dmg: Line = .{ .key = 21103, .base = 1200 };
const pen_ratio: Line = .{ .key = 23103, .base = 600 };
const atk: Line = .{ .key = 12102, .base = 750 };
const hp: Line = .{ .key = 11102, .base = 750 };
const def: Line = .{ .key = 13102, .base = 1200 };
const fire: Line = .{ .key = 31603, .base = 750 };
const ice: Line = .{ .key = 31703, .base = 750 };
const ether: Line = .{ .key = 31903, .base = 750 };

/// An Attack character's whole set: 28 added rolls and 48 in total, sets 343 and 328.
pub const attack_gear: [6]Disc = six(343, 328, 15, .{ crit_rate, pen_ratio, atk }, .{
    &.{ sub(21103, 6), sub(20103, 6), sub(12102, 6), sub(12103, 2) },
    &.{ sub(21103, 6), sub(20103, 3), sub(12102, 5), sub(11102, 2) },
    &.{ sub(21103, 2), sub(11103, 2), sub(13102, 2), sub(13103, 2) },
    &.{ sub(23203, 2), sub(31203, 2) },
    &.{},
    &.{},
});

/// A made-up game: 1901 (Attack), 1902 (Rupture), 1903 (Armorer) and Ben, two W-Engines and four sets,
/// with only the levels the tests use.
pub const test_tables: Tables = .{
    .characters = &.{
        .{ .id = 1901, .hp_max = 600, .health_growth = 800000, .attack = 100, .attack_growth = 60000, .defence = 50, .defence_growth = 65000, .crit = 500, .crit_damage = 5000, .break_stun = 94, .element_mystery = 90, .element_abnormal_power = 91, .sp_recover = 120, .weapon_type = 1, .element = &.{201} },
        .{ .id = 1902, .hp_max = 650, .health_growth = 820000, .attack = 90, .attack_growth = 55000, .defence = 45, .defence_growth = 60000, .crit = 500, .crit_damage = 5000, .break_stun = 93, .element_mystery = 90, .element_abnormal_power = 92, .weapon_type = 6, .element = &.{205} },
        .{ .id = 1903, .hp_max = 610, .health_growth = 790000, .attack = 95, .attack_growth = 52000, .defence = 52, .defence_growth = 70000, .crit = 500, .crit_damage = 5000, .sharp_critical_damage = 15000, .break_stun = 93, .element_mystery = 77, .element_abnormal_power = 78, .weapon_type = 7, .element = &.{201} },
        .{ .id = 1121, .hp_max = 640, .health_growth = 810000, .attack = 92, .attack_growth = 51000, .defence = 55, .defence_growth = 72000, .crit = 500, .crit_damage = 5000, .break_stun = 95, .element_mystery = 85, .element_abnormal_power = 86, .sp_recover = 120, .weapon_type = 5, .element = &.{201} },
    },
    .ranks = &.{
        .{ .avatar_id = 1901, .id = 1, .hp_max = 0, .attack = 0, .defence = 0 },
        .{ .avatar_id = 1901, .id = 6, .hp_max = 1800, .attack = 200, .defence = 170 },
        .{ .avatar_id = 1902, .id = 6, .hp_max = 2000, .attack = 150, .defence = 120 },
        .{ .avatar_id = 1903, .id = 6, .hp_max = 1750, .attack = 140, .defence = 180 },
        .{ .avatar_id = 1121, .id = 6, .hp_max = 1900, .attack = 130, .defence = 190 },
    },
    .cores = &.{
        .{ .skill_id = 1901006, .propertys = &.{ .{ .property = 21101, .value = 2880 }, .{ .property = 12101, .value = 75 } } },
        .{ .skill_id = 1902006, .propertys = &.{ .{ .property = 20101, .value = 1440 }, .{ .property = 11101, .value = 420 } } },
        .{ .skill_id = 1903006, .propertys = &.{.{ .property = 20101, .value = 2880 }} },
        .{ .skill_id = 1121006, .propertys = &.{.{ .property = 13101, .value = 90 }} },
    },
    .w_engines = &.{
        .{ .item_id = 14901, .base_property = .{ .property = 12101, .value = 48 }, .rand_property = .{ .property = 20103, .value = 960 }, .avatar_id = 1901 },
        .{ .item_id = 14902, .base_property = .{ .property = 13101, .value = 30 }, .rand_property = .{ .property = 13102, .value = 1920 }, .avatar_id = 1903 },
    },
    .engine_levels = &.{ .{ .rarity = 4, .level = 10, .rate = 15000 }, .{ .rarity = 4, .level = 60, .rate = 94090 } },
    .engine_stars = &.{ .{ .rarity = 4, .star = 1, .star_rate = 8922, .rand_rate = 3000 }, .{ .rarity = 4, .star = 5, .star_rate = 44610, .rand_rate = 15000 } },
    .disc_levels = &.{ .{ .rarity = 4, .level = 0, .property_rate = 0 }, .{ .rarity = 4, .level = 9, .property_rate = 18000 }, .{ .rarity = 4, .level = 15, .property_rate = 30000 } },
    .sets = &.{
        .{ .id = 34300, .primary_suit_propertys = &.{.{ .property = 12102, .value = 1000 }} },
        .{ .id = 32800, .primary_suit_propertys = &.{.{ .property = 23103, .value = 800 }} },
        .{ .id = 31700, .primary_suit_propertys = &.{} },
        .{ .id = 34000, .primary_suit_propertys = &.{.{ .property = 13102, .value = 1600 }} },
    },
};

const top: Engine = .{ .id = 14901, .level = 60, .star = 5 };
const armor: Engine = .{ .id = 14902, .level = 60, .star = 5 };

fn full(id: u32) Who {
    return .{ .id = id, .level = 60, .rank = 6, .core = 7 };
}

fn rowsOf(a: std.mem.Allocator, who: Who, engine: ?Engine, discs: []const Disc) ![]const Row {
    const names = try names_mod.parse(a, names_mod.built_in);
    return rows(a, (try work(a, test_tables, names.conversions, who, engine, discs)).?);
}

fn expectRows(want: []const [2][]const u8, got: []const Row) !void {
    for (0..@min(want.len, got.len)) |i| {
        try testing.expectEqualStrings(want[i][0], got[i].label);
        try testing.expectEqualStrings(want[i][1], got[i].value);
    }
    try testing.expectEqual(want.len, got.len);
}

fn find(label: []const u8, got: []const Row) !Row {
    for (got) |row| if (std.mem.eql(u8, row.label, label)) return row;
    return error.TestNoRow;
}

/// Only these of the rows, by label.
fn expectSome(want: []const [2][]const u8, got: []const Row) !void {
    for (want) |pair| try testing.expectEqualStrings(pair[1], (try find(pair[0], got)).value);
}

test "an Attack character with a whole set" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try rowsOf(arena.allocator(), full(1901), top, &attack_gear);
    try expectRows(&.{
        .{ "HP", "9,972" },
        .{ "ATK", "2,848" },
        .{ "DEF", "874" },
        .{ "Impact", "94" },
        .{ "Crit Rate", "74.6%" },
        .{ "Crit DMG", "146%" },
        .{ "Anomaly Mastery", "91" },
        .{ "Anomaly Proficiency", "108" },
        .{ "PEN Ratio", "32%" },
        .{ "Flat PEN", "18" },
        .{ "Fire DMG Bonus", "0%" },
        .{ "Energy Regen", "1.2" },
    }, got);
    for (got) |row| try testing.expectEqual(null, row.hover);
}

test "level 1 with nothing on, and a W-Engine at level 10" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bare = try rowsOf(a, .{ .id = 1901, .level = 1, .rank = 1, .core = 1 }, null, &.{});
    try expectSome(&.{ .{ "HP", "600" }, .{ "ATK", "100" }, .{ "DEF", "50" }, .{ "Crit Rate", "5%" }, .{ "Crit DMG", "50%" }, .{ "PEN Ratio", "0%" }, .{ "Flat PEN", "0" } }, bare);
    const low = try rowsOf(a, full(1901), .{ .id = 14901, .level = 10, .star = 1 }, &.{});
    try expectSome(&.{ .{ "HP", "7,120" }, .{ "ATK", "891" }, .{ "Crit Rate", "17.5%" }, .{ "Crit DMG", "78.8%" } }, low);
}

test "a Rupture character's Sheer Force" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try rowsOf(arena.allocator(), full(1902), top, &six(317, 317, 15, .{ crit_dmg, ether, hp }, .{
        &.{ sub(21103, 6), sub(20103, 6), sub(11102, 6), sub(12102, 2) },
        &.{ sub(21103, 4), sub(20103, 6), sub(11102, 5), sub(12103, 2) },
        &.{},
        &.{},
        &.{},
        &.{},
    }));
    // No PEN, which they don't use, and no Energy Regen, which they don't have.
    try expectRows(&.{
        .{ "HP", "15,091" },
        .{ "ATK", "1,707" },
        .{ "DEF", "703" },
        .{ "Impact", "93" },
        .{ "Crit Rate", "72.2%" },
        .{ "Crit DMG", "146%" },
        .{ "Anomaly Mastery", "92" },
        .{ "Anomaly Proficiency", "90" },
        .{ "Sheer Force", "2,021" },
        .{ "Ether DMG Bonus", "30%" },
    }, got);
    try testing.expectEqualStrings("Includes 512 from ATK: 30% of it.\nIncludes 1,509 from HP: 10% of it.", (try find("Sheer Force", got)).hover.?);
    try testing.expectEqual(null, (try find("ATK", got)).hover);
}

test "an Armorer's Crit Rate goes past 100% with their Crit DMG" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try rowsOf(arena.allocator(), full(1903), armor, &six(340, 343, 15, .{ crit_rate, fire, def }, .{
        &.{ sub(21103, 6), sub(13102, 6), sub(20103, 6), sub(12102, 2) },
        &.{ sub(21103, 6), sub(13102, 6), sub(20103, 2), sub(11102, 2) },
        &.{ sub(21103, 2), sub(12103, 2), sub(11103, 2), sub(31203, 2) },
        &.{ sub(23203, 2), sub(13103, 2) },
        &.{},
        &.{},
    }));
    try expectRows(&.{
        .{ "HP", "9,867" },
        .{ "ATK", "981" },
        .{ "DEF", "3,155" },
        .{ "Impact", "93" },
        .{ "Crit Rate", "118%" },
        .{ "Crit DMG", "117.2%" },
        .{ "Laceration DMG", "150%" },
        .{ "Anomaly Mastery", "78" },
        .{ "Anomaly Proficiency", "95" },
        .{ "PEN Ratio", "0%" },
        .{ "Flat PEN", "18" },
        .{ "Fire DMG Bonus", "30%" },
    }, got);
    try testing.expectEqualStrings("Includes 41% from Crit DMG: 0.35% for every 1%.", (try find("Crit Rate", got)).hover.?);
}

test "a conversion of one character's own, by Core Skill" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const seven = try rowsOf(a, full(1121), armor, &.{});
    try expectSome(&.{ .{ "ATK", "1,948" }, .{ "DEF", "1,783" } }, seven);
    try testing.expectEqualStrings("Includes 1,426 from DEF: 80% of it.", (try find("ATK", seven)).hover.?);
    const one = try rowsOf(a, .{ .id = 1121, .level = 60, .rank = 6, .core = 1 }, armor, &.{});
    try expectSome(&.{ .{ "ATK", "1,182" }, .{ "DEF", "1,650" } }, one);
    try testing.expectEqualStrings("Includes 660 from DEF: 40% of it.", (try find("ATK", one)).hover.?);

    // A character's own entry wins over their specialty's.
    const own = [_]names_mod.Conversion{
        .{ .weapon_type = 7, .from = 211, .to = 201, .points = &.{3500} },
        .{ .character = 1903, .from = 211, .to = 201, .points = &.{5000} },
    };
    const bare = (try work(a, test_tables, &own, full(1903), null, &.{})).?;
    // 50% Crit DMG, and 5% + 28.8% Crit Rate before half of it is added.
    try testing.expectEqual(@as(u32, 500 + 2880 + 2500), bare.get(201));
}

test "a conversion divides first, as the game does" {
    // 10,010 / 10,000 × 1,000 comes to a hair under 1,001 that way, and is cut to 1,000.
    try testing.expectEqual(@as(u32, 1000), converted(10010, 1000));
    try testing.expectEqual(@as(u32, 1000), converted(10000, 1000));
    try testing.expectEqual(@as(u32, 4102), converted(11720, 3500));
}

test "sets: two pieces count once, one piece doesn't" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const usual = try rowsOf(a, full(1901), top, &attack_gear);

    // The same two sets on other discs: the same stats.
    var mixed = attack_gear;
    for (&mixed, [6]u32{ 343, 343, 328, 343, 343, 328 }, 0..) |*disc, set, i| disc.id = set * 100 + 41 + @as(u32, @intCast(i));
    for (usual, try rowsOf(a, full(1901), top, &mixed)) |want, got| try testing.expectEqualStrings(want.value, got.value);

    // One set on all six counts once.
    var same = attack_gear;
    for (&same, 0..) |*disc, i| disc.id = 34341 + @as(u32, @intCast(i));
    try expectSome(&.{ .{ "ATK", "2,848" }, .{ "PEN Ratio", "24%" } }, try rowsOf(a, full(1901), top, &same));

    // One piece alone, and discs whose set isn't chosen yet.
    var one = attack_gear;
    for (one[1..]) |*disc| disc.set_known = false;
    const alone = try rowsOf(a, full(1901), top, &one);
    try expectSome(&.{.{ "PEN Ratio", "24%" }}, alone);
    try testing.expect(!std.mem.eql(u8, "2,848", (try find("ATK", alone)).value));
    var four_only = attack_gear;
    for (four_only[4..]) |*disc| disc.set_known = false;
    try expectSome(&.{ .{ "ATK", "2,848" }, .{ "PEN Ratio", "24%" } }, try rowsOf(a, full(1901), top, &four_only));
}

test "discs at level 9" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try rowsOf(arena.allocator(), full(1901), top, &six(343, 343, 9, .{ crit_rate, pen_ratio, atk }, @splat(&.{})));
    try expectSome(&.{ .{ "HP", "8,660" }, .{ "ATK", "2,110" }, .{ "DEF", "731" }, .{ "Crit Rate", "45.8%" }, .{ "PEN Ratio", "16.8%" } }, got);
}

test "an attribute's bonus" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var icy = attack_gear;
    icy[4].main = ice;
    const got = try rowsOf(a, full(1901), top, &icy);
    // Their own first, even at 0, then any other they have.
    try testing.expectEqualStrings("Fire DMG Bonus", got[10].label);
    try testing.expectEqualStrings("0%", got[10].value);
    try testing.expectEqualStrings("Ice DMG Bonus", got[11].label);
    try testing.expectEqualStrings("30%", got[11].value);

    // Someone whose attribute has no bonus of its own shows only the ones above 0.
    var tables = test_tables;
    var changed = test_tables.characters[0..1].*;
    changed[0].element = &.{300};
    tables.characters = &changed;
    const no_own = try rows(a, (try work(a, tables, &.{}, full(1901), top, &icy)).?);
    try testing.expectError(error.TestNoRow, find("Fire DMG Bonus", no_own));
    try testing.expectEqualStrings("30%", (try find("Ice DMG Bonus", no_own)).value);
    const none = try rows(a, (try work(a, tables, &.{}, full(1901), top, &attack_gear)).?);
    for (none) |row| try testing.expect(std.mem.indexOf(u8, row.label, "DMG Bonus") == null);
}

test "what the tables lack" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(null, try work(a, test_tables, &.{}, full(1999), null, &.{}));
    try testing.expectEqual(null, try work(a, test_tables, &.{}, full(1901), .{ .id = 14999, .level = 60, .star = 5 }, &.{}));
    // A rank, a level or a Core Skill the tables don't have: better no stats than wrong ones.
    try testing.expectEqual(null, try work(a, test_tables, &.{}, .{ .id = 1901, .level = 60, .rank = 5, .core = 7 }, null, &.{}));
    try testing.expectEqual(null, try work(a, test_tables, &.{}, .{ .id = 1901, .level = 60, .rank = 6, .core = 4 }, null, &.{}));
    try testing.expectEqual(null, try work(a, test_tables, &.{}, full(1901), .{ .id = 14901, .level = 59, .star = 5 }, &.{}));
    try testing.expectEqual(null, try work(a, test_tables, &.{}, full(1901), .{ .id = 14901, .level = 60, .star = 4 }, &.{}));
    try testing.expectEqual(null, try work(a, test_tables, &.{}, full(1901), null, &.{.{ .id = 34341, .level = 14 }}));
    // A set the build doesn't have gives no bonus, as on the server.
    try testing.expect(try work(a, test_tables, &.{}, full(1901), null, &.{ .{ .id = 39941, .level = 15 }, .{ .id = 39942, .level = 15 } }) != null);
}

test "the tables are read from the server's files, or not at all" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, "source" });
    try testing.expectEqual(null, try load(a, io, source));
    try writeTestFiles(a, source, test_tables);
    const names = try names_mod.parse(a, names_mod.built_in);
    const read = (try load(a, io, source)).?;
    try expectSome(&.{ .{ "HP", "9,972" }, .{ "ATK", "2,848" }, .{ "PEN Ratio", "32%" } }, try rows(a, (try work(a, read, names.conversions, full(1901), top, &attack_gear)).?));
    try testing.expectEqual(@as(?u32, 14903 - 1), signatureOf(read, 1903));

    // One that can't be read, and one that's gone.
    try tmp.dir.writeFile(io, .{ .sub_path = "source/assets/filecfg/EquipmentSuitTemplateTb.zon", .data = ".{ .{ .id = " });
    try testing.expectEqual(null, try load(a, io, source));
    try writeTestFiles(a, source, test_tables);
    try testing.expect(try load(a, io, source) != null);
    try tmp.dir.deleteFile(io, "source/assets/filecfg/WeaponStarTemplateTb.zon");
    try testing.expectEqual(null, try load(a, io, source));
}

test "a W-Engine's stats, and what rolls add up to" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("ATK 713 · Crit Rate 24%", (try engineText(a, test_tables, top)).?);
    // An Armorer's gives DEF, and its second stat is a percentage of it.
    try testing.expectEqualStrings("DEF 446 · DEF 48%", (try engineText(a, test_tables, armor)).?);
    // Rounded once, as the game's page does it: Steel Cushion has 684 there. Its two parts rounded on their
    // own, as the servers do it, give 683.
    var tables = test_tables;
    tables.w_engines = &.{.{ .item_id = 14903, .base_property = .{ .property = 12101, .value = 46 }, .rand_property = .{ .property = 20103, .value = 960 }, .avatar_id = 1901 }};
    try testing.expectEqualStrings("ATK 684 · Crit Rate 24%", (try engineText(a, tables, .{ .id = 14903, .level = 60, .star = 5 })).?);
    try testing.expectEqual(null, try engineText(a, test_tables, .{ .id = 14999, .level = 60, .star = 5 }));

    const cases = [_]struct { u32, u32, []const u8 }{
        .{ 21103, 14 * 480, "67.2%" },
        .{ 20103, 9 * 240, "21.6%" },
        .{ 12102, 11 * 300, "33%" },
        .{ 12103, 2 * 19, "38" },
        .{ 11103, 12 * 112, "1,344" },
        .{ 31203, 2 * 9, "18" },
        .{ 23203, 0, "0" },
        .{ 11102, 0, "0%" },
    };
    for (cases) |case| try testing.expectEqualStrings(case[2], try amountText(a, case[0], case[1]));
}

test "the stats and attributes have names.json's names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try names_mod.parse(a, names_mod.built_in);
    for (names.stats) |stat| {
        const label = labelOf(stat.id / 100) orelse return error.TestNoLabel;
        // "HP%" and "Flat HP" are both HP here.
        const plain = std.mem.trimEnd(u8, if (std.mem.startsWith(u8, stat.name, "Flat ") and stat.id != 23203) stat.name[5..] else stat.name, "%");
        try testing.expectEqualStrings(plain, label);
    }
    try testing.expectEqualStrings("Attack", specialtyOf(1).?);
    try testing.expectEqualStrings("Armorer", specialtyOf(7).?);
    try testing.expectEqual(null, specialtyOf(8));
    try testing.expectEqualStrings("Physical", attributeOf(200).?);
    try testing.expectEqualStrings("Wind", attributeOf(204).?);
    try testing.expectEqual(null, attributeOf(300));
    try testing.expectEqual(@as(?u32, 14901), signatureOf(test_tables, 1901));
    try testing.expectEqual(null, signatureOf(test_tables, 1902));
    try testing.expectEqual(@as(u32, 6), kindOf(test_tables, 1902).?.weapon_type);
    try testing.expectEqual(@as(u32, 205), kindOf(test_tables, 1902).?.element);
    try testing.expect(kindOf(test_tables, 1999) == null);
}

test "the stats a real ZZZPSTools folder's battles recorded (only with ZZZPSTOOLS_SHEET_ROOT)" {
    if (!(testing.environ.containsUnempty(testing.allocator, "ZZZPSTOOLS_SHEET_ROOT") catch false)) return error.SkipZigTest;
    const layout_mod = @import("layout.zig");
    const state_mod = @import("state.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const root_path = try testing.environ.getAlloc(a, "ZZZPSTOOLS_SHEET_ROOT");

    // Everything is opened for reading only. A combat log's `startingStats` are the server's own numbers at
    // the start of the battle, and the loadout beside it is what they wore.
    var root = try std.Io.Dir.cwd().openDir(io, root_path, .{});
    defer root.close(io);
    const active = ((try state_mod.load(a, io, root)).active orelse return error.NotSetUp).selection;
    const tables = (try load(a, io, try (layout_mod.Layout{ .root = root_path }).serverCode(a, io, active))).?;
    const conversions = (try names_mod.saved(a, io, root)).conversions;
    var data = try root.openDir(io, "data", .{ .iterate = true });
    defer data.close(io);
    var walker = try data.walk(a);
    var compared: usize = 0;
    var matched: usize = 0;
    var seen: std.array_hash_map.Auto(u32, void) = .empty;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, "_loadout.json")) continue;
        const folder = std.fs.path.dirname(entry.path) orelse continue;
        const log_path = try std.fs.path.join(a, &.{ folder, "combat-log.json" });
        const log_text = data.readFileAlloc(io, log_path, a, .limited(256 * 1024 * 1024)) catch continue;
        const log = try std.json.parseFromSliceLeaky(std.json.Value, a, log_text, .{});
        const starting = log.object.get("startingStats") orelse continue;
        if (starting != .array) continue;
        const worn = try std.json.parseFromSliceLeaky(std.json.Value, a, try data.readFileAlloc(io, entry.path, a, .limited(1024 * 1024)), .{});
        for (worn.object.get("avatars").?.array.items, 0..) |avatar, i| {
            const id: u32 = @intCast(avatar.object.get("avatar_id").?.integer);
            if (i >= 3 or kindOf(tables, id) == null) continue;
            const engine = try recordedEngine(avatar);
            const mine = (try work(a, try asServersRound(a, tables, engine), conversions, full(id), engine, try recordedDiscs(a, avatar))) orelse continue;
            // The row that's theirs is the one that fits best: the log names them, and the loadout doesn't.
            var fewest: usize = std.math.maxInt(usize);
            for (starting.array.items) |row| fewest = @min(fewest, misses(mine, row));
            compared += 1;
            try seen.put(a, id, {});
            if (fewest == 0) matched += 1 else std.debug.print("  {d} in {s}: {d} stats differ\n", .{ id, entry.path, fewest });
        }
    }
    std.debug.print("sheets compared={d} match={d} characters={d}\n", .{ compared, matched, seen.count() });
    try testing.expect(compared > 0);
}

/// `tables` with the first stat of `engine` as the servers add it up in battle, already at its level and
/// Modification: they round the two parts on their own, where the game's page rounds once.
fn asServersRound(a: std.mem.Allocator, tables: Tables, engine: ?Engine) !Tables {
    const worn = engine orelse return tables;
    const rarity = worn.id / 1000 % 10;
    const levels = try a.dupe(EngineLevelRow, tables.engine_levels);
    const stars = try a.dupe(EngineStarRow, tables.engine_stars);
    const engines = try a.dupe(EngineRow, tables.w_engines);
    const level = for (levels) |*level| {
        if (level.rarity == rarity and level.level == worn.level) break level;
    } else return tables;
    const star = for (stars) |*star| {
        if (star.rarity == rarity and star.star == worn.star) break star;
    } else return tables;
    for (engines) |*row| if (row.item_id == worn.id) {
        const base = row.base_property.value;
        row.base_property.value = base + share(base, level.rate) + share(base, star.star_rate);
    };
    level.rate = 0;
    star.star_rate = 0;
    var out = tables;
    out.engine_levels = levels;
    out.engine_stars = stars;
    out.w_engines = engines;
    return out;
}

fn recordedNumber(value: std.json.Value, key: []const u8) !u32 {
    return @intCast((value.object.get(key) orelse return error.TestNoField).integer);
}

fn recordedEngine(avatar: std.json.Value) !?Engine {
    const worn = avatar.object.get("weapon") orelse return null;
    if (worn != .object) return null;
    return .{ .id = try recordedNumber(worn, "id"), .level = try recordedNumber(worn, "level"), .star = try recordedNumber(worn, "star") };
}

fn recordedDiscs(a: std.mem.Allocator, avatar: std.json.Value) ![]const Disc {
    var out: std.ArrayList(Disc) = .empty;
    for (avatar.object.get("drive_discs").?.array.items) |disc| {
        var lines: std.ArrayList(Line) = .empty;
        for (disc.object.get("properties").?.array.items) |line| {
            try lines.append(a, .{ .key = try recordedNumber(line, "key"), .base = try recordedNumber(line, "base_value"), .rolls = try recordedNumber(line, "add_value") });
        }
        const has_main = lines.items.len > 0;
        try out.append(a, .{ .id = try recordedNumber(disc, "id"), .level = try recordedNumber(disc, "level"), .main = if (has_main) lines.items[0] else null, .subs = if (has_main) lines.items[1..] else &.{} });
    }
    return out.items;
}

/// How many of a recorded row's stats aren't `mine`. It writes percentages with one decimal at the most.
fn misses(mine: Sheet, row: std.json.Value) usize {
    const fields = [_]struct { []const u8, u32 }{
        .{ "hp", 111 },              .{ "atk", 121 },           .{ "def", 131 },                 .{ "impact", 122 },      .{ "crit_rate_pct", 201 },
        .{ "crit_dmg_pct", 211 },    .{ "pen_ratio_pct", 231 }, .{ "pen", 232 },                 .{ "sheer_force", 123 }, .{ "laceration_dmg_pct", 213 },
        .{ "anomaly_mastery", 314 }, .{ "energy_regen", 305 },  .{ "anomaly_proficiency", 312 },
    };
    var count: usize = 0;
    for (fields) |field| {
        const recorded: f64 = switch (row.object.get(field[0]) orelse continue) {
            .integer => |n| @floatFromInt(n),
            .float => |n| n,
            else => continue,
        };
        const kind = families[placeOf(field[1]).?].kind;
        const own: f64 = @as(f64, @floatFromInt(mine.get(field[1]))) / @as(f64, if (kind == .whole) 1 else 100);
        if (@abs(recorded - own) > 0.051) count += 1;
    }
    return count;
}
