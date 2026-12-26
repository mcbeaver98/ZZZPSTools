//! What ctl's menus offer, read from the installed server source's data files
//! (`assets/filecfg/*.zon`) and `rmctl/src/cli.zig`, so the lists always match its version
//! (spec section 8.1). English names come from `names.json`; an ID without one is shown as
//! `<internal name> (ID <n>)`, or `ID <n>`, so new content can be used straight away.

const std = @import("std");
const names_mod = @import("names.zig");
const Names = names_mod.Names;
const layout_mod = @import("layout.zig");
const catalog = @import("catalog.zig");
const testing_mod = @import("testing.zig");

pub const Item = struct {
    id: u32,
    /// What a menu shows, e.g. `Anby (1011)`.
    label: []const u8,
};

/// A skin or a Potential level, and the character it belongs to.
pub const Owned = struct {
    id: u32,
    character: u32,
};

pub const Zone = struct {
    id: u32,
    /// The Shiyu Defense / Deadly Assault entry it belongs to (`entrance_id`).
    entrance: u32,
    /// Any other entries the table lists it under; the command line's menus don't show it there.
    also: []const u32 = &.{},
    layers: u32,
    label: []const u8,
    /// Each of its layers' own names, in the table's order (a Deadly Assault layer's is its boss's).
    names: []const []const u8 = &.{},
};

pub const Entrance = struct {
    /// rmctl's name for it, e.g. `boss_challenge_trial_1`.
    name: []const u8,
    /// The same number ZoneInfoTemplateTb's `entrance_id` uses.
    number: u32,
    label: []const u8,
};

pub const Lists = struct {
    characters: []const Item = &.{},
    w_engines: []const Item = &.{},
    disc_sets: []const Item = &.{},
    /// The Bangboos' IDs (`BuddyBaseTemplateTb`), for their pictures.
    bangboos: []const u32 = &.{},
    skins: []const Owned = &.{},
    potential: []const Owned = &.{},
    zones: []const Zone = &.{},
    entrances: []const Entrance = &.{},

    /// The skins `character` can wear, lowest ID first.
    pub fn skinsOf(self: Lists, allocator: std.mem.Allocator, character: u32) ![]const u32 {
        return owned(allocator, self.skins, character);
    }

    /// The `AvatarSpecialAwakenTemplateTb` IDs of `character`'s Potential levels, level 1
    /// first. Empty for a character without Potential.
    pub fn potentialOf(self: Lists, allocator: std.mem.Allocator, character: u32) ![]const u32 {
        return owned(allocator, self.potential, character);
    }

    /// The zones of the entry numbered `entrance`, lowest ID first.
    pub fn zonesOf(self: Lists, allocator: std.mem.Allocator, entrance: u32) ![]const Zone {
        var list: std.ArrayList(Zone) = .empty;
        for (self.zones) |zone| if (zone.entrance == entrance) try list.append(allocator, zone);
        return list.items;
    }
};

fn owned(allocator: std.mem.Allocator, all: []const Owned, character: u32) ![]const u32 {
    var list: std.ArrayList(u32) = .empty;
    for (all) |one| if (one.character == character) try list.append(allocator, one.id);
    std.mem.sort(u32, list.items, {}, std.sort.asc(u32));
    return list.items;
}

const AvatarRow = struct { id: u32, camp: u32 = 0, audio_event_replace_param: []const u8 = "" };
const WeaponRow = struct { item_id: u32, weapon_name: []const u8 = "" };
const IdRow = struct { id: u32 };
const OwnedRow = struct { id: u32, avatar_id: u32 };
const ZoneRow = struct { zone_id: u32, name: []const u8 = "", layer_index: u32 = 0, entrance_id: u32 = 0 };

/// Reads every list from the server source folder `source`. A table that's missing or can't
/// be read gives an empty list; the menus then still take a typed ID.
pub fn load(arena: std.mem.Allocator, io: std.Io, source: []const u8, names: Names) !Lists {
    var lists: Lists = .{};

    var characters: std.ArrayList(Item) = .empty;
    for (try table(AvatarRow, arena, io, source, "AvatarBaseTemplateTb")) |row| {
        // The characters the server gives every player (`unlockAllAvatars` in gamesv).
        if (row.camp == 0 or row.id >= 2000 or row.id % 10 != 1) continue;
        try characters.append(arena, .{ .id = row.id, .label = try label(arena, names.character(row.id), row.audio_event_replace_param, row.id) });
    }
    lists.characters = characters.items;

    var w_engines: std.ArrayList(Item) = .empty;
    for (try table(WeaponRow, arena, io, source, "WeaponTemplateTb")) |row| {
        try w_engines.append(arena, .{ .id = row.item_id, .label = try label(arena, names.wEngine(row.item_id), row.weapon_name, row.item_id) });
    }
    lists.w_engines = w_engines.items;

    var disc_sets: std.ArrayList(Item) = .empty;
    for (try table(IdRow, arena, io, source, "EquipmentSuitTemplateTb")) |row| {
        const set = row.id / 100;
        try disc_sets.append(arena, .{ .id = set, .label = try label(arena, names.discSet(set), "", set) });
    }
    lists.disc_sets = disc_sets.items;

    var bangboos: std.ArrayList(u32) = .empty;
    for (try table(IdRow, arena, io, source, "BuddyBaseTemplateTb")) |row| try bangboos.append(arena, row.id);
    lists.bangboos = bangboos.items;

    var skins: std.ArrayList(Owned) = .empty;
    for (try table(OwnedRow, arena, io, source, "AvatarSkinBaseTemplateTb")) |row| try skins.append(arena, .{ .id = row.id, .character = row.avatar_id });
    lists.skins = skins.items;

    var potential: std.ArrayList(Owned) = .empty;
    for (try table(OwnedRow, arena, io, source, "AvatarSpecialAwakenTemplateTb")) |row| try potential.append(arena, .{ .id = row.id, .character = row.avatar_id });
    lists.potential = potential.items;

    lists.zones = try zones(arena, try table(ZoneRow, arena, io, source, "ZoneInfoTemplateTb"), names);

    const cli_path = try std.fs.path.join(arena, &.{ source, "rmctl", "src", "cli.zig" });
    const cli = std.Io.Dir.cwd().readFileAlloc(io, cli_path, arena, .limited(1024 * 1024)) catch "";
    lists.entrances = try entrances(arena, cli, names);
    return lists;
}

/// `Anby (1011)`, or `<internal name> (ID <n>)`, or `ID <n>`.
fn label(arena: std.mem.Allocator, name: ?[]const u8, internal: []const u8, id: u32) ![]const u8 {
    if (name) |english| return std.fmt.allocPrint(arena, "{s} ({d})", .{ english, id });
    if (internal.len != 0) return std.fmt.allocPrint(arena, "{s} (ID {d})", .{ internal, id });
    return std.fmt.allocPrint(arena, "ID {d}", .{id});
}

/// The rows of the server's table `name` (`assets/filecfg/<name>.zon`), with only `Row`'s columns. Empty
/// when it's missing or can't be read, a column without a default in `Row` included.
pub fn table(comptime Row: type, arena: std.mem.Allocator, io: std.Io, source: []const u8, name: []const u8) ![]const Row {
    const file = try std.fmt.allocPrint(arena, "{s}.zon", .{name});
    const path = try std.fs.path.join(arena, &.{ source, "assets", "filecfg", file });
    const text = std.Io.Dir.cwd().readFileAllocOptions(io, path, arena, .limited(64 * 1024 * 1024), .of(u8), 0) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return &.{},
    };
    return parseTable(Row, arena, text);
}

fn parseTable(comptime Row: type, arena: std.mem.Allocator, text: [:0]const u8) ![]const Row {
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice([]const Row, .{
        .gpa = arena,
        .arena = arena,
        .source = text,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => err,
        error.ParseZon => &.{},
    };
}

/// One entry per zone: ZoneInfoTemplateTb has one row per layer. Deadly Assault layers are
/// named after their boss (`OfficialName_Monster_<boss>`), which the label lists.
fn zones(arena: std.mem.Allocator, rows: []const ZoneRow, names: Names) ![]const Zone {
    const Layer = struct { index: u32, name: []const u8 };
    const Found = struct {
        entrance: u32,
        layers: u32 = 0,
        bosses: std.ArrayList([]const u8) = .empty,
        also: std.ArrayList(u32) = .empty,
        named: std.ArrayList(Layer) = .empty,

        fn has(self: @This(), layer: Layer) bool {
            for (self.named.items) |known| if (known.index == layer.index and std.mem.eql(u8, known.name, layer.name)) return true;
            return false;
        }
    };
    var found: std.array_hash_map.Auto(u32, Found) = .empty;
    for (rows) |row| {
        const slot = try found.getOrPut(arena, row.zone_id);
        if (!slot.found_existing) slot.value_ptr.* = .{ .entrance = row.entrance_id };
        slot.value_ptr.layers = @max(slot.value_ptr.layers, row.layer_index);
        const prefix = "OfficialName_Monster_";
        if (std.mem.startsWith(u8, row.name, prefix)) try slot.value_ptr.bosses.append(arena, row.name[prefix.len..]);
        if (row.entrance_id != slot.value_ptr.entrance and std.mem.indexOfScalar(u32, slot.value_ptr.also.items, row.entrance_id) == null) {
            try slot.value_ptr.also.append(arena, row.entrance_id);
        }
        // A zone under two entries has its layers twice.
        const layer: Layer = .{ .index = row.layer_index, .name = row.name };
        if (row.name.len != 0 and !slot.value_ptr.has(layer)) try slot.value_ptr.named.append(arena, layer);
    }
    const list = try arena.alloc(Zone, found.count());
    for (list, found.keys(), found.values()) |*zone, id, value| {
        const layer_names = try arena.alloc([]const u8, value.named.items.len);
        for (layer_names, value.named.items) |*name, layer| name.* = layer.name;
        const layers = try std.fmt.allocPrint(arena, "{d} layer{s}", .{ value.layers, if (value.layers == 1) "" else "s" });
        zone.* = .{
            .id = id,
            .entrance = value.entrance,
            .also = value.also.items,
            .names = layer_names,
            .layers = value.layers,
            .label = if (names.zone(id)) |name|
                try std.fmt.allocPrint(arena, "{s} ({d}, {s})", .{ name, id, layers })
            else if (value.bosses.items.len != 0)
                try std.fmt.allocPrint(arena, "{d} ({s}: {s})", .{ id, layers, try std.mem.join(arena, ", ", value.bosses.items) })
            else
                try std.fmt.allocPrint(arena, "{d} ({s})", .{ id, layers }),
        };
    }
    std.mem.sort(Zone, list, {}, struct {
        fn lessThan(_: void, a: Zone, b: Zone) bool {
            return a.id < b.id;
        }
    }.lessThan);
    return list;
}

/// The entries `mod-hadal-entrance` takes, from the `entrance` enum in rmctl's `cli.zig`.
/// They differ between server versions. Free training isn't offered. Entries `names.json`
/// names come first, in its order.
fn entrances(arena: std.mem.Allocator, cli: []const u8, names: Names) ![]const Entrance {
    var found: std.ArrayList(Entrance) = .empty;
    const start = std.mem.indexOf(u8, cli, "entrance: enum(u32) {") orelse return &.{};
    var lines = std.mem.splitScalar(u8, cli[start..], '\n');
    _ = lines.next();
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw[0 .. std.mem.indexOf(u8, raw, "//") orelse raw.len], " \t\r");
        if (std.mem.startsWith(u8, line, "}")) break;
        const equals = std.mem.indexOf(u8, line, " = ") orelse continue;
        const name = line[0..equals];
        const number = std.fmt.parseInt(u32, std.mem.trimEnd(u8, line[equals + 3 ..], ","), 10) catch continue;
        if (std.mem.eql(u8, name, "free_training")) continue;
        try found.append(arena, .{
            .name = name,
            .number = number,
            .label = if (names.entry(name)) |english| try std.fmt.allocPrint(arena, "{s} ({s})", .{ english, name }) else name,
        });
    }
    var ordered: std.ArrayList(Entrance) = .empty;
    for (names.hollow_entries) |known| {
        for (found.items) |one| if (std.mem.eql(u8, one.name, known.entrance)) try ordered.append(arena, one);
    }
    for (found.items) |one| if (names.entry(one.name) == null) try ordered.append(arena, one);
    return ordered.items;
}

/// Small pieces of the real tables, in their real layout (battle-stats 0.1.x, 2026-10-06).
const sample_avatars =
    \\.{
    \\    .{
    \\        .id = 1011,
    \\        .camp = 1,
    \\        .gender = 2,
    \\        .name = "Avatar_Female_Size02_Anbi",
    \\        .code_name = "Avatar_Female_Size02_Anbi_En",
    \\        .full_name = "Avatar_Female_Size02_Anbi_FullName",
    \\        .audio_event_replace_param = "anbi",
    \\    },
    \\    .{ .id = 1502, .camp = 0, .gender = 2, .name = "x", .code_name = "x", .full_name = "x", .audio_event_replace_param = "aria" },
    \\    .{ .id = 1582, .camp = 11, .gender = 2, .name = "x", .code_name = "x", .full_name = "x", .audio_event_replace_param = "remielle" },
    \\    .{ .id = 1991, .camp = 12, .gender = 1, .name = "x", .code_name = "x", .full_name = "x", .audio_event_replace_param = "newcomer" },
    \\    .{ .id = 2011, .camp = 0, .gender = 2, .name = "x", .code_name = "x", .full_name = "x", .audio_event_replace_param = "trial" },
    \\}
;
const sample_weapons =
    \\.{
    \\    .{
    \\        .item_id = 14164,
    \\        .weapon_name = "Weapon_S_1641",
    \\        .base_property = .{ .property = 12101, .value = 48 },
    \\        .rand_property = .{ .property = 21103, .value = 1920 },
    \\        .star_limit = 5,
    \\        .exp_recycle = 300,
    \\        .refine_initial = 1,
    \\        .refine_limit = 5,
    \\        .avatar_id = 1641,
    \\        .refine_costs = .{.{ .item_id = 10, .number = 1000 }},
    \\    },
    \\    .{ .item_id = 12016, .weapon_name = "Weapon_B_Common_16", .base_property = .{ .property = 12101, .value = 32 }, .rand_property = .{ .property = 12102, .value = 800 }, .star_limit = 4, .exp_recycle = 300, .refine_initial = 1, .refine_limit = 5, .avatar_id = 0, .refine_costs = .{} },
    \\}
;
const sample_suits =
    \\.{
    \\    .{
    \\        .id = 32800,
    \\        .primary_condition = 2,
    \\        .primary_suit_ability = 0,
    \\        .secondary_condition = 4,
    \\        .secondary_suit_ability = 124,
    \\        .primary_suit_propertys = .{.{ .property = 12102, .value = 1000 }},
    \\    },
    \\    .{ .id = 31700, .primary_condition = 2, .primary_suit_ability = 0, .secondary_condition = 4, .secondary_suit_ability = 124, .primary_suit_propertys = .{} },
    \\}
;
/// Made up: only the `id`s are read.
const sample_buddies =
    \\.{
    \\    .{ .id = 54001, .name = "x" },
    \\    .{ .id = 50001, .name = "x" },
    \\}
;
const sample_skins =
    \\.{
    \\    .{ .id = 3110311, .avatar_id = 1031 },
    \\    .{ .id = 3110310, .avatar_id = 1031 },
    \\    .{ .id = 3110110, .avatar_id = 1011 },
    \\}
;
const sample_awaken =
    \\.{
    \\    .{
    \\        .id = 199101,
    \\        .avatar_id = 1991,
    \\        .upgrade_item_ids = .{20199},
    \\    },
    \\    .{ .id = 199100, .avatar_id = 1991, .upgrade_item_ids = .{20199} },
    \\}
;
const sample_zones =
    \\.{
    \\    .{
    \\        .zone_id = 61001,
    \\        .name = "61001_LayerName1",
    \\        .layer_id = 6100101,
    \\        .layer_index = 1,
    \\        .group_id = 101,
    \\        .zone_group_id = 61001,
    \\        .entrance_id = 2,
    \\        .time_period_list = .{"Morning"},
    \\    },
    \\    .{ .zone_id = 61001, .name = "61001_LayerName2", .layer_id = 6100102, .layer_index = 2, .group_id = 101, .zone_group_id = 0, .entrance_id = 2, .time_period_list = .{"Morning"} },
    \\    .{ .zone_id = 6904911, .name = "OfficialName_Monster_HollowVenger", .layer_id = 69049101, .layer_index = 1, .group_id = 1001, .zone_group_id = 69001, .entrance_id = 10, .time_period_list = .{"Morning"} },
    \\    .{ .zone_id = 6904911, .name = "OfficialName_Monster_SymbioticEtherealSinner", .layer_id = 69049102, .layer_index = 2, .group_id = 1001, .zone_group_id = 0, .entrance_id = 10, .time_period_list = .{"Morning"} },
    \\    .{ .zone_id = 6904911, .name = "OfficialName_Monster_TyphonDestroyer", .layer_id = 69049103, .layer_index = 3, .group_id = 1001, .zone_group_id = 0, .entrance_id = 10, .time_period_list = .{"Morning"} },
    \\    .{ .zone_id = 620611, .name = "62001_LayerName1", .layer_id = 6206101, .layer_index = 1, .group_id = 301, .zone_group_id = 62014, .entrance_id = 13, .time_period_list = .{"Morning"} },
    \\    .{ .zone_id = 620611, .name = "62001_ImpactLayerName_1", .layer_id = 62061051, .layer_index = 5, .group_id = 301, .zone_group_id = 0, .entrance_id = 13, .time_period_list = .{"Morning"} },
    \\    .{ .zone_id = 620611, .name = "62001_ImpactLayerName_2", .layer_id = 62061052, .layer_index = 5, .group_id = 301, .zone_group_id = 0, .entrance_id = 13, .time_period_list = .{"Morning"} },
    \\}
;
/// rmctl's `mod-hadal-entrance` in battle-stats 0.1.x's layout, with fewer entries.
pub const sample_cli =
    \\    @"mod-hadal-entrance": struct {
    \\        entrance: enum(u32) {
    \\            free_training = 0,
    \\            hadal_zone_scheduled_1 = 1,
    \\            hadal_zone_stable = 2,
    \\            boss_challenge_trial_1 = 9,
    \\            boss_challenge_trial_2 = 10,
    \\            // 12 is an empty spacer
    \\            hadal_zone_scheduled_2 = 13,
    \\        },
    \\        zone_id: u32,
    \\    },
;
/// rmctl's `Command` at Kaysanrooms `78fc4e1`, cut down to the commands the tests read.
pub const kaysan_cli =
    \\pub const Command = union(enum) {
    \\    loadout: struct { mode: enum { preview, apply }, uid: u32, path: []const u8 },
    \\    @"kick-player": struct {
    \\        uid: u32,
    \\        reason: u31 = 3,
    \\    },
    \\    @"set-avatar-potential": struct {
    \\        uid: u32,
    \\        id: avatar_base.Id,
    \\        level: u32,
    \\    },
    \\    @"unlock-avatar": struct {
    \\        uid: u32,
    \\        id: avatar_base.Id,
    \\    },
    \\    @"mod-avatar-meta": struct {
    \\        field: rmnet.Operation.ModAvatarMeta.Field,
    \\        uid: u32,
    \\        id: avatar_base.Id,
    \\        value: u32,
    \\        value_extra: u32 = 0,
    \\    },
    \\    @"create-weapon": struct {
    \\        player_uid: u32,
    \\        item_id: u16,
    \\        level: u6,
    \\        star: u3,
    \\        refine: u3,
    \\    },
    \\    @"create-equip": struct {
    \\        player_uid: u32,
    \\        item_id: u16,
    \\        level: u4,
    \\        star: u3,
    \\        property_key_0: u16,
    \\        property_base_value_0: u12,
    \\        property_add_value_0: u4,
    \\    },
    \\    @"random-equip": struct {
    \\        player_uid: u32,
    \\        amount: u12,
    \\    },
    \\    @"mod-hadal-entrance": struct {
    \\        entrance: enum(u32) {
    \\            free_training = 0,
    \\            hadal_zone_scheduled_1 = 1,
    \\            hadal_zone_stable = 2,
    \\            hadal_zone_defensive = 3,
    \\            hadal_zone_ambush = 4,
    \\            boss_challenge_trial_1 = 9,
    \\            boss_challenge_trial_2 = 10,
    \\            boss_challenge_trial_3 = 11,
    \\            // 12 is an empty spacer
    \\            hadal_zone_scheduled_2 = 13,
    \\            hadal_zone_scheduled_3 = 14,
    \\            // 15 is an empty spacer
    \\            boss_challenge_adversity_1 = 16,
    \\            boss_challenge_adversity_2 = 17,
    \\            boss_challenge_adversity_3 = 18,
    \\            boss_challenge_adversity_4 = 19,
    \\        },
    \\        zone_id: u32,
    \\    },
    \\};
;
/// The same on upstream `prod` and `0.1.x-3.1.12` (2026-10-06).
pub const prod_cli =
    \\    @"mod-hadal-entrance": struct {
    \\        entrance: enum(u32) {
    \\            hadal_zone_scheduled = 1,
    \\            hadal_zone_stable = 2,
    \\            hadal_zone_defensive = 3,
    \\            boss_challenge_normal = 9,
    \\            boss_challenge_hard = 16,
    \\        },
    \\        zone_id: u32,
    \\    },
;

/// Writes a pretend server source at `path`: the tables above and rmctl's `cli.zig`.
pub fn writeSampleSource(io: std.Io, dir: std.Io.Dir, path: []const u8) !void {
    var source = try dir.createDirPathOpen(io, path, .{});
    defer source.close(io);
    try source.createDirPath(io, "assets/filecfg");
    try source.createDirPath(io, "rmctl/src");
    for ([_][2][]const u8{
        .{ "AvatarBaseTemplateTb", sample_avatars },
        .{ "WeaponTemplateTb", sample_weapons },
        .{ "EquipmentSuitTemplateTb", sample_suits },
        .{ "BuddyBaseTemplateTb", sample_buddies },
        .{ "AvatarSkinBaseTemplateTb", sample_skins },
        .{ "AvatarSpecialAwakenTemplateTb", sample_awaken },
        .{ "ZoneInfoTemplateTb", sample_zones },
    }) |file| {
        var buffer: [64]u8 = undefined;
        try source.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&buffer, "assets/filecfg/{s}.zon", .{file[0]}), .data = file[1] });
    }
    try source.writeFile(io, .{ .sub_path = "rmctl/src/cli.zig", .data = sample_cli });
}

test "the item lists come from the server's tables, with names where names.json has them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeSampleSource(io, tmp.dir, "source");
    const names = try names_mod.parse(allocator, names_mod.built_in);
    const lists = try load(allocator, io, try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "source" }), names);

    // Only playable characters: not trial or story ones (camp 0, IDs from 2000, not ending in 1).
    try std.testing.expectEqual(@as(usize, 2), lists.characters.len);
    try std.testing.expectEqualStrings("Anby (1011)", lists.characters[0].label);
    try std.testing.expectEqualStrings("newcomer (ID 1991)", lists.characters[1].label);

    try std.testing.expectEqualStrings("Plume of Rebirth (14164)", lists.w_engines[0].label);
    try std.testing.expectEqualStrings("[Lunar] Semiluna (12016)", lists.w_engines[1].label);

    try std.testing.expectEqual(@as(u32, 328), lists.disc_sets[0].id);
    try std.testing.expectEqualStrings("Astral Voice (328)", lists.disc_sets[0].label);
    try std.testing.expectEqualStrings("ID 317", lists.disc_sets[1].label);

    try std.testing.expectEqualSlices(u32, &.{ 54001, 50001 }, lists.bangboos);

    try std.testing.expectEqualSlices(u32, &.{ 3110310, 3110311 }, try lists.skinsOf(allocator, 1031));
    try std.testing.expectEqualSlices(u32, &.{ 199100, 199101 }, try lists.potentialOf(allocator, 1991));
    try std.testing.expectEqual(@as(usize, 0), (try lists.potentialOf(allocator, 1011)).len);
}

test "Kaysanrooms' lists come from server\\, with all 13 Shiyu Defense / Deadly Assault entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const layout: layout_mod.Layout = .{ .root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "ZZZPSTools" }) };
    for ([_]catalog.Source{ .kaysanrooms, .kaysanrooms_no_voices }) |source| {
        const selection = testing_mod.kaysanEntry(source);
        const code = try layout.serverCode(allocator, io, selection);
        try std.testing.expect(std.mem.endsWith(u8, code, "\\server"));
        try writeSampleSource(io, std.Io.Dir.cwd(), code);
        // The Kaysanrooms rmctl, with every entry its enum has.
        var dir = try std.Io.Dir.cwd().openDir(io, code, .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = "rmctl/src/cli.zig", .data = kaysan_cli });
        const names = try names_mod.parse(allocator, names_mod.built_in);
        const lists = try load(allocator, io, code, names);
        try std.testing.expect(lists.characters.len > 0);
        try std.testing.expect(lists.w_engines.len > 0);
        try std.testing.expect(lists.disc_sets.len > 0);
        // free_training (0) is in the enum, but Free training isn't offered.
        try std.testing.expectEqual(@as(usize, 13), lists.entrances.len);
        var adversity_4: ?u32 = null;
        for (lists.entrances) |entrance| {
            try std.testing.expect(!std.mem.eql(u8, entrance.name, "free_training"));
            if (std.mem.eql(u8, entrance.name, "boss_challenge_adversity_4")) adversity_4 = entrance.number;
        }
        try std.testing.expectEqual(@as(?u32, 19), adversity_4);
        try std.testing.expect(std.mem.indexOf(u8, kaysan_cli, "free_training = 0,") != null);
    }
}

test "zones are grouped by entry, with their layers and bosses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeSampleSource(io, tmp.dir, "source");
    const names = try names_mod.parse(allocator, names_mod.built_in);
    const lists = try load(allocator, io, try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "source" }), names);

    try std.testing.expectEqual(@as(usize, 3), lists.zones.len);
    const stable = try lists.zonesOf(allocator, 2);
    try std.testing.expectEqualStrings("61001 (2 layers)", stable[0].label);
    const trial = try lists.zonesOf(allocator, 10);
    try std.testing.expectEqualStrings("6904911 (3 layers: HollowVenger, SymbioticEtherealSinner, TyphonDestroyer)", trial[0].label);
    const layers = [_][]const u8{ "OfficialName_Monster_HollowVenger", "OfficialName_Monster_SymbioticEtherealSinner", "OfficialName_Monster_TyphonDestroyer" };
    try std.testing.expectEqual(layers.len, trial[0].names.len);
    for (layers, trial[0].names) |expected, name| try std.testing.expectEqualStrings(expected, name);
    // Extra rows for the same layer don't count as layers.
    try std.testing.expectEqual(@as(u32, 5), (try lists.zonesOf(allocator, 13))[0].layers);

    // Free training isn't offered; named entries come in names.json's order.
    try std.testing.expectEqual(@as(usize, 5), lists.entrances.len);
    try std.testing.expectEqualStrings("Deadly Assault Trials 1 (boss_challenge_trial_1)", lists.entrances[0].label);
    try std.testing.expectEqual(@as(u32, 9), lists.entrances[0].number);
    try std.testing.expectEqualStrings("Shiyu Defense: Critical Node 1 (hadal_zone_scheduled_1)", lists.entrances[2].label);
}

test "a zone under two entries is in the menus under the first, and its layers are named once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const rows = [_]ZoneRow{
        .{ .zone_id = 99001, .name = "99001_LayerName1", .layer_index = 1, .entrance_id = 9 },
        .{ .zone_id = 99001, .name = "99001_LayerName2", .layer_index = 2, .entrance_id = 9 },
        .{ .zone_id = 99001, .name = "99001_LayerName1", .layer_index = 1, .entrance_id = 10 },
        .{ .zone_id = 99001, .name = "99001_LayerName2", .layer_index = 2, .entrance_id = 10 },
        .{ .zone_id = 99002, .layer_index = 1, .entrance_id = 10 },
    };
    const lists: Lists = .{ .zones = try zones(allocator, &rows, try names_mod.parse(allocator, names_mod.built_in)) };
    const first = try lists.zonesOf(allocator, 9);
    try std.testing.expectEqual(@as(usize, 1), first.len);
    try std.testing.expectEqualStrings("99001 (2 layers)", first[0].label);
    try std.testing.expectEqualSlices(u32, &.{10}, first[0].also);
    try std.testing.expectEqual(@as(usize, 2), first[0].names.len);
    try std.testing.expectEqualStrings("99001_LayerName1", first[0].names[0]);
    try std.testing.expectEqualStrings("99001_LayerName2", first[0].names[1]);

    const second = try lists.zonesOf(allocator, 10);
    try std.testing.expectEqual(@as(usize, 1), second.len);
    try std.testing.expectEqual(@as(u32, 99002), second[0].id);
    try std.testing.expectEqual(@as(usize, 0), second[0].also.len + second[0].names.len);
}

test "older servers' unnamed entries show by their internal names, and missing tables give empty lists" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const names = try names_mod.parse(allocator, names_mod.built_in);
    const older = try entrances(allocator, prod_cli, names);
    try std.testing.expectEqual(@as(usize, 5), older.len);
    try std.testing.expectEqualStrings("Shiyu Defense: Stable Node (hadal_zone_stable)", older[0].label);
    try std.testing.expectEqualStrings("Shiyu Defense: Disputed Node (hadal_zone_defensive)", older[1].label);
    try std.testing.expectEqualStrings("hadal_zone_scheduled", older[2].label);
    try std.testing.expectEqualStrings("boss_challenge_hard", older[4].label);
    try std.testing.expectEqual(@as(u32, 16), older[4].number);
    try std.testing.expectEqual(@as(usize, 0), (try entrances(allocator, "no enum here", names)).len);

    const nothing = try load(allocator, io, "Z:\\no\\such\\source", names);
    try std.testing.expectEqual(@as(usize, 0), nothing.characters.len + nothing.zones.len + nothing.entrances.len);
}
