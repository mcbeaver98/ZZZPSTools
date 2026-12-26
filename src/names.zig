//! English names for what the server's data only gives as IDs (spec section 8.1): characters,
//! W-Engines, disc sets, the disc stat table, Shiyu Defense / Deadly Assault entries and zones.
//! They come from `data/names.json` in the ZZZPSTools repo. A copy is built into the program,
//! and a newer one is downloaded when possible and kept next to ZZZPSTools.exe.

const std = @import("std");
const net = @import("net.zig");
const Events = @import("events.zig").Events;
const gameinfo = @import("gameinfo.zig");
const swap = @import("swap.zig");

pub const file_name = "names.json";
pub const url = "https://raw.githubusercontent.com/mcbeaver98/ZZZPSTools/main/data/names.json";
/// The copy built into the program, from `data/names.json`.
pub const built_in = @embedFile("names.json");
/// The only `format` this version reads.
pub const format = 1;
/// How long the download may take before the copy ZZZPSTools already has is used.
pub const download_limit_ms = 5000;

/// Names by ID, e.g. `"1011": "Anby"`.
pub const Map = std.json.ArrayHashMap([]const u8);

pub const Stat = struct {
    id: u16,
    name: []const u8,
    /// The disc slots (1-6) it can be the main stat of.
    main_slots: []const u32 = &.{},
    /// The value sent for it as a main stat, or null when it can't be one.
    main_value: ?u16 = null,
    /// The value sent for it as a substat, or null when it can't be one.
    sub_value: ?u16 = null,
};

pub const HollowEntry = struct {
    /// rmctl's name for it, e.g. `boss_challenge_trial_1`.
    entrance: []const u8,
    name: []const u8,
    /// The window leaves it out (spec 8); the command line still lists it.
    hidden: bool = false,
};

/// Where a battle report keeps what a battle folder's name shows (spec section 3.7), and the
/// game versions where that was checked.
pub const BattleReport = struct {
    /// The field of `FightResult` holding the score.
    score_field: u32 = 27,
    /// The field of `FightResult` holding the result (1 and 2 finished, 3 unfinished).
    result_field: u32 = 1,
    /// The field of `FightResult` holding the results screen's time, in seconds.
    time_field: u32 = 20,
    /// Client versions where the two fields were checked, e.g. "CNBetaWin3.3.4".
    checked_versions: []const []const u8 = &.{},

    /// Whether the two fields were checked on this client version.
    pub fn checked(self: BattleReport, client_version: []const u8) bool {
        for (self.checked_versions) |known| if (std.mem.eql(u8, known, client_version)) return true;
        return false;
    }
};

/// What a character added to a save starts with, and the client versions where that was checked.
pub const NewCharacter = struct {
    level: u32 = 60,
    rank: u32 = 6,
    mindscape: u32 = 0,
    /// The levels of the skills, as the server gives them to a new player.
    skill_levels: []const u32 = &.{ 12, 12, 12, 12, 12, 7, 12 },
    show_weapon: u32 = 0,
    /// What the server writes in `awake_material_count` for a character with no Potential; with
    /// Potential, the number of its rows is written instead.
    no_potential: u32 = 255,
    /// Client versions where these values were checked, e.g. "CNBetaWin3.4.2".
    checked_versions: []const []const u8 = &.{},

    /// Whether these values were checked on this client version.
    pub fn checked(self: NewCharacter, client_version: []const u8) bool {
        for (self.checked_versions) |known| if (std.mem.eql(u8, known, client_version)) return true;
        return false;
    }
};

/// A stat that adds to another on the character's page, such as an Armorer's Crit DMG to their Crit Rate.
pub const Conversion = struct {
    /// Who has it: everyone of a specialty (the server's `weapon_type`), or one character, whose own
    /// entries are then the only ones that count for them.
    weapon_type: ?u32 = null,
    character: ?u32 = null,
    /// The first three digits of a stat's ID: 111 HP, 121 ATK, 123 Sheer Force, 131 DEF, 201 Crit Rate,
    /// 211 Crit DMG.
    from: u32,
    to: u32,
    /// How much of it, in ten-thousandths: one number, or one for each Core Skill level.
    points: []const u32,

    pub fn at(self: Conversion, core: u32) u32 {
        return self.points[@min(core -| 1, self.points.len - 1)];
    }
};

pub const Names = struct {
    format: u32,
    characters: Map = .{},
    w_engines: Map = .{},
    disc_sets: Map = .{},
    bangboos: Map = .{},
    stats: []const Stat = &.{},
    /// The ten substats in the Loadout screen's order, by stat key; ties in a battle's rolls follow it.
    roll_order: []const u32 = &.{},
    hollow_entries: []const HollowEntry = &.{},
    zones: Map = .{},
    /// Three-character codes by ID, e.g. `"1641": "PHX"`, for battle folder names.
    character_codes: Map = .{},
    battle_report: ?BattleReport = null,
    new_character: ?NewCharacter = null,
    /// `parse` gives every copy some (the built-in copy's when the text has none, or a list that can't be right).
    conversions: []const Conversion = &.{},

    pub fn character(self: Names, id: u32) ?[]const u8 {
        return byId(self.characters, id);
    }

    /// The three-character code for agent `id` in a battle folder's name (spec section 3.2):
    /// its entry in `character_codes` when that is three of A-Z and 0-9, or else the first three
    /// letters of its English name in upper case when there are three and they aren't any
    /// character's code, or else the ID. The answer is in `buffer` or in the names.
    pub fn code(self: Names, buffer: *[10]u8, id: u32) []const u8 {
        if (byId(self.character_codes, id)) |own| if (validCode(own)) return own;
        if (self.character(id)) |name| {
            var letters: usize = 0;
            for (name) |c| {
                if (!std.ascii.isAlphabetic(c)) continue;
                buffer[letters] = std.ascii.toUpper(c);
                letters += 1;
                if (letters == 3) break;
            }
            if (letters == 3 and !self.hasCode(buffer[0..3])) return buffer[0..3];
        }
        return std.fmt.bufPrint(buffer, "{d}", .{id}) catch unreachable;
    }

    fn hasCode(self: Names, text: []const u8) bool {
        for (self.character_codes.map.values()) |known| if (std.mem.eql(u8, known, text)) return true;
        return false;
    }

    /// `battle_report`. `parse` gives every copy one (the built-in copy's when the text has none),
    /// so the default fields, with no version checked, are only for a `Names` made another way.
    pub fn report(self: Names) BattleReport {
        return self.battle_report orelse .{};
    }

    /// `new_character`. `parse` gives every copy one (the built-in copy's when the text has none),
    /// so the default values, with no version checked, are only for a `Names` made another way.
    pub fn newCharacter(self: Names) NewCharacter {
        return self.new_character orelse .{};
    }

    pub fn wEngine(self: Names, id: u32) ?[]const u8 {
        return byId(self.w_engines, id);
    }

    pub fn discSet(self: Names, id: u32) ?[]const u8 {
        return byId(self.disc_sets, id);
    }

    pub fn bangboo(self: Names, id: u32) ?[]const u8 {
        return byId(self.bangboos, id);
    }

    pub fn zone(self: Names, id: u32) ?[]const u8 {
        return byId(self.zones, id);
    }

    /// The name of the Shiyu Defense / Deadly Assault entry rmctl calls `entrance`.
    pub fn entry(self: Names, entrance: []const u8) ?[]const u8 {
        for (self.hollow_entries) |known| if (std.mem.eql(u8, known.entrance, entrance)) return known.name;
        return null;
    }

    fn byId(map: Map, id: u32) ?[]const u8 {
        var buffer: [16]u8 = undefined;
        return map.map.get(std.fmt.bufPrint(&buffer, "{d}", .{id}) catch unreachable);
    }
};

/// Three characters, each of A-Z and 0-9.
fn validCode(text: []const u8) bool {
    if (text.len != 3) return false;
    for (text) |c| if (!std.ascii.isUpper(c) and !std.ascii.isDigit(c)) return false;
    return true;
}

/// Reads `names.json` text. `error.NamesDamaged` when it can't be read, or is a format this
/// version doesn't know. A text without the character codes or the battle report's fields
/// (one kept from an earlier download) takes the built-in copy's. So do start values for a new
/// character that are missing or don't hold exactly seven skill levels, which `newEntry` writes
/// as they are, and stat conversions that are missing or have a list that's neither one number nor
/// one for each of the seven Core Skill levels.
pub fn parse(arena: std.mem.Allocator, text: []const u8) !Names {
    var names = try read(arena, text);
    if (names.new_character) |start| if (start.skill_levels.len != 7) {
        names.new_character = null;
    };
    for (names.conversions) |conversion| {
        if (conversion.points.len != 1 and conversion.points.len != 7) names.conversions = &.{};
    }
    if (names.bangboos.map.count() == 0 or names.roll_order.len == 0 or names.character_codes.map.count() == 0 or names.battle_report == null or names.new_character == null or names.conversions.len == 0) {
        const built = try read(arena, built_in);
        if (names.bangboos.map.count() == 0) names.bangboos = built.bangboos;
        if (names.roll_order.len == 0) names.roll_order = built.roll_order;
        if (names.character_codes.map.count() == 0) names.character_codes = built.character_codes;
        if (names.battle_report == null) names.battle_report = built.battle_report;
        if (names.new_character == null) names.new_character = built.new_character;
        if (names.conversions.len == 0) names.conversions = built.conversions;
    }
    return names;
}

fn read(arena: std.mem.Allocator, text: []const u8) !Names {
    const names = std.json.parseFromSliceLeaky(Names, arena, text, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.NamesDamaged,
    };
    if (names.format != format) return error.NamesDamaged;
    return names;
}

/// The names to use. The newest copy is downloaded (one try, given up after 5 seconds, so
/// being offline or a stalled connection costs little time) and kept as `names.json` in
/// `root`. If that fails, the copy kept from an earlier download is used, or else the
/// built-in one.
pub fn get(arena: std.mem.Allocator, io: std.Io, network: net.Net, root: std.Io.Dir, events: Events) !Names {
    const failed: anyerror = if (network.textWithin(arena, io, url, download_limit_ms)) |text| blk: {
        if (parse(arena, text)) |names| {
            keep(io, root, text) catch {};
            var fresher = names;
            try freshen(arena, &fresher, try gameinfo.load(arena, io, root));
            return fresher;
        } else |err| {
            if (err == error.OutOfMemory) return err;
            break :blk err;
        }
    } else |err| blk: {
        if (err == error.OutOfMemory) return err;
        break :blk err;
    };
    events.say(.info, "Couldn't download the newest item names, so the ones ZZZPSTools already has are used.", .{});
    events.note("item names: {s}", .{@errorName(failed)});
    return saved(arena, io, root);
}

/// The copy kept in `root` by an earlier download when it can be read, or else the built-in one.
pub fn saved(arena: std.mem.Allocator, io: std.Io, root: std.Io.Dir) !Names {
    if (root.readFileAlloc(io, file_name, arena, .limited(4 * 1024 * 1024))) |text| {
        if (parse(arena, text)) |names| {
            var fresher = names;
            try freshen(arena, &fresher, try gameinfo.load(arena, io, root));
            return fresher;
        } else |err| if (err == error.OutOfMemory) return err;
    } else |_| {}
    var built = parse(arena, built_in) catch |err| switch (err) {
        error.OutOfMemory => return err,
        // A test reads the built-in copy, so it always parses.
        else => unreachable,
    };
    try freshen(arena, &built, try gameinfo.load(arena, io, root));
    return built;
}

/// The check's names laid over these: each agent, W-Engine, disc set and Bangboo `info` has a name for
/// replaces or adds that name; everything else stays.
pub fn freshen(arena: std.mem.Allocator, names: *Names, info: gameinfo.Info) !void {
    try lay(arena, &names.characters, info.agents);
    try lay(arena, &names.w_engines, info.w_engines);
    try lay(arena, &names.disc_sets, info.disc_sets);
    try lay(arena, &names.bangboos, info.bangboos);
}

fn lay(arena: std.mem.Allocator, map: *Map, entries: anytype) !void {
    for (entries.map.keys(), entries.map.values()) |key, entry| {
        if (entry.name) |name| try map.map.put(arena, key, try arena.dupe(u8, name));
    }
}

fn keep(io: std.Io, root: std.Io.Dir, text: []const u8) !void {
    var atomic = try root.createFileAtomic(io, file_name, .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, text);
    try swap.replace(io, &atomic);
}

const Recorder = @import("events.zig").Recorder;

test "the built-in names read, with everything ZzzCtl named" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const names = try parse(arena.allocator(), built_in);
    try std.testing.expectEqual(@as(usize, 66), names.characters.map.count());
    try std.testing.expectEqual(@as(usize, 106), names.w_engines.map.count());
    try std.testing.expectEqual(@as(usize, 32), names.disc_sets.map.count());
    try std.testing.expectEqual(@as(usize, 20), names.stats.len);
    try std.testing.expectEqual(@as(usize, 13), names.hollow_entries.len);
    try std.testing.expectEqual(@as(usize, 0), names.zones.map.count());
    try std.testing.expectEqualStrings("Anby", names.character(1011).?);
    try std.testing.expectEqualStrings("Sunbringer", names.character(1601).?);
    try std.testing.expectEqualStrings("Kafka", names.character(1651).?);
    try std.testing.expectEqualStrings("Robin", names.character(1661).?);
    try std.testing.expectEqualStrings("Cecilia", names.character(1671).?);
    try std.testing.expectEqualStrings("Plume of Rebirth", names.wEngine(14164).?);
    try std.testing.expectEqualStrings("Candlelit Scheme", names.wEngine(13022).?);
    try std.testing.expectEqualStrings("Dragonfire Mirage", names.wEngine(14160).?);
    try std.testing.expectEqualStrings("Kafka's Exclusive W-Engine", names.wEngine(14165).?);
    try std.testing.expectEqualStrings("Robin's Exclusive W-Engine", names.wEngine(14166).?);
    try std.testing.expectEqualStrings("Astral Voice", names.discSet(328).?);
    try std.testing.expectEqualStrings("Rank Stele", names.discSet(343).?);
    try std.testing.expectEqualStrings("Crimson Wing Nocturne", names.discSet(344).?);
    try std.testing.expectEqualStrings("Deadly Assault Trials 1", names.entry("boss_challenge_trial_1").?);
    try std.testing.expectEqualStrings("Shiyu Defense: Ambush Node", names.entry("hadal_zone_ambush").?);
    try std.testing.expect(names.character(1012) == null);
    try std.testing.expect(names.entry("free_training") == null);
    const flat_pen = names.stats[6];
    try std.testing.expectEqualStrings("Flat PEN", flat_pen.name);
    try std.testing.expect(flat_pen.main_value == null and flat_pen.main_slots.len == 0);
    try std.testing.expectEqual(@as(?u16, 9), flat_pen.sub_value);
}

test "the built-in names carry a unique code for every character" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const names = try parse(arena.allocator(), built_in);
    try std.testing.expectEqual(@as(usize, 66), names.character_codes.map.count());
    for (names.characters.map.keys()) |key| try std.testing.expect(names.character_codes.map.contains(key));
    const codes = names.character_codes.map.values();
    for (codes, 0..) |first, index| {
        try std.testing.expect(validCode(first));
        for (codes[index + 1 ..]) |second| try std.testing.expect(!std.mem.eql(u8, first, second));
    }
    var buffer: [10]u8 = undefined;
    try std.testing.expectEqualStrings("PHX", names.code(&buffer, 1641));
    try std.testing.expectEqualStrings("LCY", names.code(&buffer, 1151));
    try std.testing.expectEqualStrings("LCA", names.code(&buffer, 1451));
    // SUN is Sunna's.
    try std.testing.expectEqualStrings("SBR", names.code(&buffer, 1601));
    try std.testing.expectEqualStrings("KAF", names.code(&buffer, 1651));
    try std.testing.expectEqualStrings("ROB", names.code(&buffer, 1661));
    try std.testing.expectEqualStrings("CEC", names.code(&buffer, 1671));
    try std.testing.expectEqual(@as(u32, 27), names.report().score_field);
    try std.testing.expectEqual(@as(u32, 1), names.report().result_field);
    try std.testing.expectEqual(@as(u32, 20), names.report().time_field);
    try std.testing.expect(names.report().checked("CNBetaWin3.3.4"));
    try std.testing.expect(names.report().checked("CNBetaWin3.4.1"));
    try std.testing.expect(names.report().checked("CNBetaWin3.4.2"));
    try std.testing.expect(names.report().checked("CNBetaWin3.4.3"));
    try std.testing.expect(names.report().checked("CNBetaWin3.5.3"));
    try std.testing.expect(!names.report().checked("CNBetaWin3.4.0"));
}

test "a character without a code gets its name's letters, or its ID" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const names = try parse(arena.allocator(),
        \\{ "format": 1,
        \\  "characters": { "1011": "Anby", "1651": "Marigold", "1652": "Anbyx", "1653": "Q 7",
        \\                  "1654": "Orphie & Magus", "1655": "Lux" },
        \\  "character_codes": { "1011": "ANB", "1654": "A/B", "1655": "PH" } }
    );
    var buffer: [10]u8 = undefined;
    try std.testing.expectEqualStrings("ANB", names.code(&buffer, 1011));
    try std.testing.expectEqualStrings("MAR", names.code(&buffer, 1651));
    // ANB is Anby's code.
    try std.testing.expectEqualStrings("1652", names.code(&buffer, 1652));
    // Only one letter.
    try std.testing.expectEqualStrings("1653", names.code(&buffer, 1653));
    // A code that isn't three of A-Z and 0-9 is ignored, and so is a short one.
    try std.testing.expectEqualStrings("ORP", names.code(&buffer, 1654));
    try std.testing.expectEqualStrings("LUX", names.code(&buffer, 1655));
    // No name either.
    try std.testing.expectEqualStrings("1700", names.code(&buffer, 1700));
    try std.testing.expectEqualStrings("4294967295", names.code(&buffer, std.math.maxInt(u32)));
}

test "a names.json without the battle-log lists takes the built-in ones" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const names = try parse(arena.allocator(), "{\"format\": 1, \"characters\": {\"1641\": \"Phoenix\"}}");
    var buffer: [10]u8 = undefined;
    try std.testing.expectEqualStrings("PHX", names.code(&buffer, 1641));
    try std.testing.expect(names.report().checked("CNBetaWin3.3.4"));
    try std.testing.expectEqual(@as(u32, 27), names.report().score_field);

    // Lists of its own are kept, each on its own.
    const own = try parse(arena.allocator(),
        \\{ "format": 1, "characters": { "1641": "Phoenix" },
        \\  "battle_report": { "score_field": 30, "result_field": 2, "checked_versions": ["CNBetaWin3.4.0"] } }
    );
    try std.testing.expectEqualStrings("PHX", own.code(&buffer, 1641));
    try std.testing.expectEqual(@as(u32, 30), own.report().score_field);
    try std.testing.expectEqual(@as(u32, 2), own.report().result_field);
    try std.testing.expectEqual(@as(u32, 20), own.report().time_field);
    try std.testing.expect(own.report().checked("CNBetaWin3.4.0"));
    try std.testing.expect(!own.report().checked("CNBetaWin3.3.4"));
}

test "the built-in names hold what an added character starts with" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const names = try parse(allocator, built_in);
    const start = names.newCharacter();
    try std.testing.expectEqual(@as(u32, 60), start.level);
    try std.testing.expectEqual(@as(u32, 6), start.rank);
    try std.testing.expectEqual(@as(u32, 0), start.mindscape);
    try std.testing.expectEqualSlices(u32, &.{ 12, 12, 12, 12, 12, 7, 12 }, start.skill_levels);
    try std.testing.expectEqual(@as(u32, 0), start.show_weapon);
    try std.testing.expectEqual(@as(u32, 255), start.no_potential);
    try std.testing.expect(start.checked("CNBetaWin3.4.2"));
    try std.testing.expect(!start.checked("CNBetaWin3.3.4"));
    // Not yet: battle-stats da55dfc changed how its server builds a new character.
    try std.testing.expect(!start.checked("CNBetaWin3.4.3"));
}

test "a names.json without the start values takes the built-in copy's, and one with them keeps its own" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const older = try parse(allocator, "{ \"format\": 1 }");
    try std.testing.expect(older.newCharacter().checked("CNBetaWin3.4.2"));
    const own = try parse(allocator, "{ \"format\": 1, \"new_character\": { \"mindscape\": 6, \"checked_versions\": [\"CNBetaWin3.5.0\"] } }");
    try std.testing.expectEqual(@as(u32, 6), own.newCharacter().mindscape);
    try std.testing.expectEqual(@as(u32, 60), own.newCharacter().level);
    try std.testing.expect(!own.newCharacter().checked("CNBetaWin3.4.2"));
}

test "start values with the wrong number of skill levels are replaced by the built-in copy's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const wrong = try parse(allocator, "{ \"format\": 1, \"new_character\": { \"skill_levels\": [12, 12], \"mindscape\": 6 } }");
    try std.testing.expectEqualSlices(u32, &.{ 12, 12, 12, 12, 12, 7, 12 }, wrong.newCharacter().skill_levels);
    try std.testing.expectEqual(@as(u32, 0), wrong.newCharacter().mindscape);
}

test "the stat conversions, and an older names.json takes the built-in ones" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const built = (try parse(allocator, built_in)).conversions;
    try std.testing.expectEqual(@as(usize, 4), built.len);
    // Rupture: Sheer Force from 30% of ATK and 10% of HP. Armorer: Crit Rate from 35% of Crit DMG.
    try std.testing.expectEqualDeep(Conversion{ .weapon_type = 6, .from = 121, .to = 123, .points = &.{3000} }, built[0]);
    try std.testing.expectEqualDeep(Conversion{ .weapon_type = 6, .from = 111, .to = 123, .points = &.{1000} }, built[1]);
    try std.testing.expectEqualDeep(Conversion{ .weapon_type = 7, .from = 211, .to = 201, .points = &.{3500} }, built[2]);
    // Ben: ATK from DEF, more with each Core Skill level.
    try std.testing.expectEqual(@as(?u32, 1121), built[3].character);
    try std.testing.expectEqual(@as(u32, 4000), built[3].at(1));
    try std.testing.expectEqual(@as(u32, 5200), built[3].at(3));
    try std.testing.expectEqual(@as(u32, 8000), built[3].at(7));
    // The same at every level, and never past the list.
    try std.testing.expectEqual(@as(u32, 3500), built[2].at(1));
    try std.testing.expectEqual(@as(u32, 3500), built[2].at(7));
    try std.testing.expectEqual(@as(u32, 4000), built[3].at(0));
    try std.testing.expectEqual(@as(u32, 8000), built[3].at(9));

    try std.testing.expectEqual(@as(usize, 4), (try parse(allocator, "{ \"format\": 1 }")).conversions.len);
    const own = try parse(allocator, "{ \"format\": 1, \"conversions\": [ { \"character\": 1901, \"from\": 131, \"to\": 121, \"points\": [500] } ] }");
    try std.testing.expectEqual(@as(usize, 1), own.conversions.len);
    try std.testing.expectEqual(@as(u32, 500), own.conversions[0].at(4));
    // A list that's neither one number nor one for each level can't be right.
    const wrong = try parse(allocator, "{ \"format\": 1, \"conversions\": [ { \"character\": 1901, \"from\": 131, \"to\": 121, \"points\": [500, 600, 700] } ] }");
    try std.testing.expectEqual(@as(usize, 4), wrong.conversions.len);
}

test "downloaded names are used and kept; without them, the kept copy or the built-in one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var online: net.Fake = .{ .allocator = allocator };
    try online.put(url, "{ \"format\": 1, \"characters\": { \"1011\": \"Newer Name\" } }");
    var recorder: Recorder = .init(allocator, &.{});
    const fresh = try get(allocator, io, online.net(), tmp.dir, recorder.events());
    try std.testing.expectEqualStrings("Newer Name", fresh.character(1011).?);
    try std.testing.expect(!recorder.saw("Couldn't download"));
    _ = try tmp.dir.statFile(io, file_name, .{});

    // Offline: one try only, then the kept copy.
    var offline: net.Fake = .{ .allocator = allocator, .failures = 100 };
    const kept = try get(allocator, io, offline.net(), tmp.dir, recorder.events());
    try std.testing.expectEqualStrings("Newer Name", kept.character(1011).?);
    try std.testing.expectEqual(@as(usize, 1), offline.requests);
    try std.testing.expect(recorder.saw("info: Couldn't download the newest item names, so the ones ZZZPSTools already has are used."));
    try std.testing.expect(recorder.noted("item names: ConnectionDropped"));

    // Not on the server (the repo is private), and nothing kept: the built-in copy.
    try tmp.dir.deleteFile(io, file_name);
    var missing: net.Fake = .{ .allocator = allocator };
    const built = try get(allocator, io, missing.net(), tmp.dir, recorder.events());
    try std.testing.expectEqualStrings("Anby", built.character(1011).?);
}

test "a stalled download of names.json is given up on, and the kept copy used" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = "{ \"format\": 1, \"characters\": { \"1011\": \"Kept Name\" } }" });
    var stalled: net.Fake = .{ .allocator = allocator, .stalls = io };
    try stalled.put(url, "{ \"format\": 1 }");
    var recorder: Recorder = .init(allocator, &.{});
    const before = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    const names = try get(allocator, io, stalled.net(), tmp.dir, recorder.events());
    const took = std.Io.Timestamp.now(io, .awake).toMilliseconds() - before;
    try std.testing.expectEqualStrings("Kept Name", names.character(1011).?);
    try std.testing.expect(took >= download_limit_ms - 100 and took < download_limit_ms + 5000);
    try std.testing.expect(recorder.saw("info: Couldn't download the newest item names, so the ones ZZZPSTools already has are used."));
    try std.testing.expect(recorder.noted("item names: TimedOut"));
}

test "a damaged names.json, or one of a newer format, is never used or kept" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectError(error.NamesDamaged, parse(allocator, "{ \"format\": 2 }"));
    try std.testing.expectError(error.NamesDamaged, parse(allocator, "{ \"format\": 1, \"characters\": [ "));

    var newer: net.Fake = .{ .allocator = allocator };
    try newer.put(url, "{ \"format\": 2, \"characters\": { \"1011\": \"From The Future\" } }");
    var recorder: Recorder = .init(allocator, &.{});
    const names = try get(allocator, io, newer.net(), tmp.dir, recorder.events());
    try std.testing.expectEqualStrings("Anby", names.character(1011).?);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, file_name, .{}));

    // A damaged kept copy is passed over for the built-in one.
    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = "{ not json" });
    try std.testing.expectEqualStrings("Anby", (try saved(allocator, io, tmp.dir)).character(1011).?);
}

test "the built-in names hold the Bangboos and hide Adversity 2 to 4" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const names = try parse(arena.allocator(), built_in);
    try std.testing.expectEqual(@as(usize, 44), names.bangboos.map.count());
    try std.testing.expect(names.bangboo(54001) != null);
    try std.testing.expectEqual(@as(usize, 13), names.hollow_entries.len);
    for (names.hollow_entries) |known| {
        const should = std.mem.eql(u8, known.entrance, "boss_challenge_adversity_2") or
            std.mem.eql(u8, known.entrance, "boss_challenge_adversity_3") or
            std.mem.eql(u8, known.entrance, "boss_challenge_adversity_4");
        try std.testing.expectEqual(should, known.hidden);
    }
    // A names.json without Bangboos takes the built-in copy's.
    const older = try parse(arena.allocator(), "{ \"format\": 1 }");
    try std.testing.expectEqual(@as(usize, 44), older.bangboos.map.count());
}

test "the check's final names are laid over names.json, in the command line too" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const info_text =
        \\{ "format": 1,
        \\  "agents": { "1011": { "name": "Testa" }, "9991": { "name": "Newcomer" }, "1021": {} },
        \\  "w_engines": { "14165": { "name": "Made Up Elegy" } },
        \\  "disc_sets": { "328": { "name": "Made Up Set" } },
        \\  "bangboos": { "54001": { "name": "Madeupboo" }, "59999": { "name": "Newboo" } } }
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "gameinfo.json", .data = info_text });
    const names = try saved(allocator, io, tmp.dir);
    try std.testing.expectEqualStrings("Testa", names.character(1011).?);
    try std.testing.expectEqualStrings("Newcomer", names.character(9991).?);
    const original = try parse(allocator, built_in);
    try std.testing.expectEqualStrings(original.character(1021).?, names.character(1021).?);
    try std.testing.expectEqualStrings("Made Up Elegy", names.wEngine(14165).?);
    try std.testing.expectEqualStrings("Made Up Set", names.discSet(328).?);
    try std.testing.expectEqualStrings("Madeupboo", names.bangboo(54001).?);
    try std.testing.expectEqualStrings("Newboo", names.bangboo(59999).?);
    try std.testing.expectEqual(@as(usize, 44 + 1), names.bangboos.map.count());
    var buffer: [10]u8 = undefined;
    var other: [10]u8 = undefined;
    try std.testing.expectEqualStrings(original.code(&other, 1641), names.code(&buffer, 1641));
    try std.testing.expectEqual(original.report().score_field, names.report().score_field);
    try std.testing.expectEqual(original.hollow_entries.len, names.hollow_entries.len);

    // A download is laid over too.
    var online: net.Fake = .{ .allocator = allocator };
    try online.put(url, "{ \"format\": 1, \"characters\": { \"1011\": \"Newer Name\" } }");
    var recorder: Recorder = .init(allocator, &.{});
    const fresh = try get(allocator, io, online.net(), tmp.dir, recorder.events());
    try std.testing.expectEqualStrings("Testa", fresh.character(1011).?);

    // A damaged gameinfo.json lays nothing over (the download kept names.json, so remove it for the built-in copy).
    try tmp.dir.deleteFile(io, file_name);
    try tmp.dir.writeFile(io, .{ .sub_path = "gameinfo.json", .data = "{ not json" });
    const plain = try saved(allocator, io, tmp.dir);
    try std.testing.expectEqualStrings("Anby", plain.character(1011).?);
    try std.testing.expect(plain.character(9991) == null);
}

test "the roll order is the Loadout screen's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const want = [_]u32{ 21103, 20103, 12102, 31203, 11102, 13102, 12103, 11103, 13103, 23203 };
    const names = try parse(arena.allocator(), built_in);
    try std.testing.expectEqualSlices(u32, &want, names.roll_order);
    const kept = try parse(arena.allocator(), "{ \"format\": 1 }");
    try std.testing.expectEqualSlices(u32, &want, kept.roll_order);
    // A stat key above 65535 in a downloaded copy still reads.
    const big = try parse(arena.allocator(), "{ \"format\": 1, \"roll_order\": [70000, 21103] }");
    try std.testing.expectEqualSlices(u32, &.{ 70000, 21103 }, big.roll_order);
}
