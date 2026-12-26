//! zzz.nanoka.cc's manifest and lists read into what the names-and-pictures check keeps.

const std = @import("std");
const gameinfo = @import("gameinfo.zig");
const marks = @import("marks.zig");

pub const site = "zzz.nanoka.cc";
pub const manifest_url = "https://static.nanoka.cc/manifest.json";
pub const List = enum { noun, character, weapon, equipment, bangboo, boss, shiyu };

/// https://static.nanoka.cc/zzz/<version>/<list>.json ("en/noun.json" for noun).
pub fn listUrl(allocator: std.mem.Allocator, version: []const u8, list: List) ![]const u8 {
    const folder: []const u8 = if (list == .noun) "en/" else "";
    return std.fmt.allocPrint(allocator, "https://static.nanoka.cc/zzz/{s}/{s}{t}.json", .{ version, folder, list });
}

/// https://static.nanoka.cc/assets/zzz/<name>.webp
pub fn pictureUrl(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "https://static.nanoka.cc/assets/zzz/{s}.webp", .{name});
}

/// The attribute icon's picture name: "Icon" ++ name ("IconFire").
pub fn attributePicture(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "Icon{s}", .{name});
}

fn field(value: std.json.Value, name: []const u8) ?std.json.Value {
    if (value != .object) return null;
    return value.object.get(name);
}

fn string(value: ?std.json.Value) ?[]const u8 {
    const v = value orelse return null;
    return if (v == .string) v.string else null;
}

fn number(value: ?std.json.Value) ?i64 {
    const v = value orelse return null;
    return switch (v) {
        .integer => |n| n,
        .float => |f| if (f == @trunc(f) and @abs(f) < 1e15) @as(i64, @intFromFloat(f)) else null,
        else => null,
    };
}

/// `zzz.latest`; error.SiteChanged without it.
pub fn latest(allocator: std.mem.Allocator, manifest: []const u8) ![]const u8 {
    const root = std.json.parseFromSliceLeaky(std.json.Value, allocator, manifest, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.SiteChanged,
    };
    const version = string(field(field(root, "zzz") orelse return error.SiteChanged, "latest")) orelse return error.SiteChanged;
    if (version.len == 0) return error.SiteChanged;
    return version;
}

fn attribute(code: ?i64) ?[]const u8 {
    return switch (code orelse return null) {
        200 => "Physical",
        201 => "Fire",
        202 => "Ice",
        203 => "Electric",
        204 => "Wind",
        205 => "Ether",
        else => null,
    };
}

fn specialty(code: ?i64) ?[]const u8 {
    return switch (code orelse return null) {
        1 => "Attack",
        2 => "Stun",
        3 => "Anomaly",
        4 => "Support",
        5 => "Defense",
        6 => "Rupture",
        7 => "Armorer",
        else => null,
    };
}

fn rarity(code: ?i64) ?[]const u8 {
    return switch (code orelse return null) {
        4 => "S",
        3 => "A",
        2 => "B",
        else => null,
    };
}

/// The last part of an icon path, without its extension; null when nothing is left.
fn pictureOf(icon: ?[]const u8) ?[]const u8 {
    var name = icon orelse return null;
    if (std.mem.lastIndexOfScalar(u8, name, '/')) |i| name = name[i + 1 ..];
    if (std.mem.lastIndexOfScalar(u8, name, '.')) |i| name = name[0..i];
    return if (name.len == 0) null else name;
}

fn finalName(name: []const u8) ?[]const u8 {
    return if (gameinfo.final(name)) name else null;
}

fn objectOf(bytes: []const u8, arena: std.mem.Allocator) !std.json.ObjectMap {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.SiteChanged,
    };
    if (root != .object) return error.SiteChanged;
    for (root.object.values()) |entry| if (entry != .object) return error.SiteChanged;
    return root.object;
}

/// "2026-11-25 04:00:00"; null in any other shape.
fn dateOf(value: ?std.json.Value) ?[]const u8 {
    const shape = "dddd-dd-dd dd:dd:dd";
    const date = string(value) orelse return null;
    if (date.len != shape.len) return null;
    for (date, shape) |c, s| if (if (s == 'd') !std.ascii.isDigit(c) else c != s) return null;
    return date;
}

const Dates = struct { begin: []const u8, end: []const u8 };

/// Both of a rotation's dates, or null.
fn datesOf(entry: std.json.Value, begin: []const u8, end: []const u8) ?Dates {
    return .{
        .begin = dateOf(field(entry, begin)) orelse return null,
        .end = dateOf(field(entry, end)) orelse return null,
    };
}

/// Reads one list into `info`, replacing that part, with names that aren't `final` left null.
/// error.SiteChanged when it isn't in the shape this version knows: `info` is unchanged then.
pub fn readList(arena: std.mem.Allocator, info: *gameinfo.Info, list: List, bytes: []const u8) !void {
    const object = try objectOf(bytes, arena);
    const keys = object.keys();
    const entries = object.values();
    switch (list) {
        .noun => {
            var terms: marks.Terms = .{};
            for (keys, entries) |key, entry| {
                const name = string(field(entry, "name")) orelse return error.SiteChanged;
                const desc = try marks.plain(arena, string(field(entry, "desc")) orelse "", terms);
                try terms.map.put(arena, key, .{ .name = name, .desc = desc });
            }
            info.terms = terms;
        },
        .character => {
            var agents: gameinfo.Map(gameinfo.Agent) = .{};
            var skins: gameinfo.Map([]const u8) = .{};
            for (keys, entries) |key, entry| {
                const name = string(field(entry, "en")) orelse return error.SiteChanged;
                var picture = pictureOf(string(field(entry, "icon")));
                // The select picture (`IconRoleSelect01`) stands for the agent; one named so already stays.
                if (picture) |p| {
                    if (std.mem.startsWith(u8, p, "IconRole") and !std.mem.startsWith(u8, p, "IconRoleSelect"))
                        picture = try std.fmt.allocPrint(arena, "IconRoleSelect{s}", .{p["IconRole".len..]});
                }
                try agents.map.put(arena, key, .{
                    .name = finalName(name),
                    .attribute = attribute(number(field(entry, "element"))),
                    .specialty = specialty(number(field(entry, "type"))),
                    .rarity = rarity(number(field(entry, "rank"))),
                    .picture = picture,
                });
                const skin = field(entry, "skin") orelse continue;
                if (skin != .object) continue;
                for (skin.object.keys(), skin.object.values()) |id, s| {
                    const skin_name = string(field(s, "name")) orelse continue;
                    if (gameinfo.final(skin_name)) try skins.map.put(arena, id, skin_name);
                }
            }
            info.agents = agents;
            info.skins = skins;
        },
        .weapon => {
            var found: gameinfo.Map(gameinfo.WEngine) = .{};
            for (keys, entries) |key, entry| {
                const name = string(field(entry, "en")) orelse return error.SiteChanged;
                try found.map.put(arena, key, .{
                    .name = finalName(name),
                    .specialty = specialty(number(field(entry, "type"))),
                    .rarity = rarity(number(field(entry, "rank"))),
                    .picture = pictureOf(string(field(entry, "icon"))),
                });
            }
            info.w_engines = found;
        },
        .equipment => {
            var found: gameinfo.Map(gameinfo.DiscSet) = .{};
            for (keys, entries) |key, entry| {
                const en = field(entry, "en") orelse return error.SiteChanged;
                const name = string(field(en, "name")) orelse return error.SiteChanged;
                const id = std.fmt.parseInt(u64, key, 10) catch return error.SiteChanged;
                try found.map.put(arena, try std.fmt.allocPrint(arena, "{d}", .{id / 100}), .{
                    .name = finalName(name),
                    .two = try marks.parse(arena, string(field(en, "desc2")) orelse "", info.terms),
                    .four = try marks.parse(arena, string(field(en, "desc4")) orelse "", info.terms),
                    .picture = pictureOf(string(field(entry, "icon"))),
                });
            }
            info.disc_sets = found;
        },
        .bangboo => {
            var found: gameinfo.Map(gameinfo.Bangboo) = .{};
            for (keys, entries) |key, entry| {
                const name = string(field(entry, "en")) orelse return error.SiteChanged;
                try found.map.put(arena, key, .{
                    .name = finalName(name),
                    .rarity = rarity(number(field(entry, "rank"))),
                    .picture = pictureOf(string(field(entry, "icon"))),
                });
            }
            info.bangboos = found;
        },
        .boss, .shiyu => {
            const kind: gameinfo.RotationKind = if (list == .boss) .deadly_assault else .shiyu;
            var found: gameinfo.Map(gameinfo.Rotation) = .{};
            // The other kind's rotations stay as they are.
            for (info.rotations.map.keys(), info.rotations.map.values()) |key, r| {
                if (r.kind != kind) try found.map.put(arena, key, r);
            }
            for (keys, entries) |key, entry| {
                const name = string(field(entry, "en")) orelse return error.SiteChanged;
                const sort = number(field(entry, "sort")) orelse 0;
                const live = datesOf(entry, "live_begin", "live_end");
                const dates = live orelse datesOf(entry, "begin", "end");
                try found.map.put(arena, key, .{
                    .kind = kind,
                    .name = finalName(name),
                    .sort = if (sort < 0 or sort > std.math.maxInt(u32)) 0 else @intCast(sort),
                    .begin = if (dates) |d| d.begin else null,
                    .end = if (dates) |d| d.end else null,
                    .live = live != null,
                });
            }
            info.rotations = found;
        },
    }
}

/// https://static.nanoka.cc/zzz/<version>/en/boss/<id>.json, or en/shiyu/<id>.json.
pub fn detailsUrl(allocator: std.mem.Allocator, version: []const u8, kind: gameinfo.RotationKind, id: u32) ![]const u8 {
    const folder: []const u8 = if (kind == .deadly_assault) "boss" else "shiyu";
    return std.fmt.allocPrint(allocator, "https://static.nanoka.cc/zzz/{s}/en/{s}/{d}.json", .{ version, folder, id });
}

fn decimal(value: ?std.json.Value) f64 {
    const v = value orelse return 0;
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => 0,
    };
}

fn whole(value: f64) u64 {
    return if (value >= 1 and value < 1e18) @intFromFloat(@floor(value)) else 0;
}

/// Rounded to the nearest; 0 when it's missing, negative or too large.
fn rounded(value: ?std.json.Value) u32 {
    const n = @round(decimal(value));
    return if (n >= 1 and n <= std.math.maxInt(u32)) @intFromFloat(n) else 0;
}

fn small(value: ?std.json.Value) u32 {
    const n = number(value) orelse return 0;
    return if (n < 0 or n > std.math.maxInt(u32)) 0 else @intCast(n);
}

fn buffOf(arena: std.mem.Allocator, key: []const u8, entry: std.json.Value, terms: marks.Terms) !gameinfo.Buff {
    const title = string(field(entry, "title")) orelse "";
    return .{
        .id = std.fmt.parseInt(u32, key, 10) catch 0,
        .title = if (marks.hiddenTitle(title)) null else title,
        .text = try marks.parse(arena, string(field(entry, "desc")) orelse "", terms),
    };
}

/// The buffs of an id-keyed object, leaving out the ids `skip` holds.
fn buffsOf(arena: std.mem.Allocator, buffs: ?std.json.Value, terms: marks.Terms, skip: *const std.StringArrayHashMapUnmanaged(void)) ![]const gameinfo.Buff {
    const object = buffs orelse return &.{};
    if (object != .object) return &.{};
    var out: std.ArrayList(gameinfo.Buff) = .empty;
    for (object.object.keys(), object.object.values()) |key, entry| {
        if (skip.contains(key)) continue;
        try out.append(arena, try buffOf(arena, key, entry, terms));
    }
    return out.items;
}

/// A monster as an enemy; `percents` are the `boss_adjust` HP values of its group (none: no levels).
fn enemyOf(arena: std.mem.Allocator, monster: std.json.Value, level: u32, percents: []const f64) !gameinfo.Enemy {
    const name = string(field(monster, "name")) orelse "";
    const stats = field(monster, "stats") orelse .null;
    const hp = decimal(field(stats, "hp"));
    var weak: std.ArrayList([]const u8) = .empty;
    var resists: std.ArrayList([]const u8) = .empty;
    if (field(monster, "element")) |element| {
        for (gameinfo.attributes) |attr| {
            const key = try std.ascii.allocLowerString(arena, attr);
            const code = number(field(element, key)) orelse continue;
            if (code == 1) try weak.append(arena, attr) else if (code == -1) try resists.append(arena, attr);
        }
    }
    var sum: f64 = 0;
    for (percents) |p| sum += p;
    return .{
        .name = finalName(name),
        .picture = pictureOf(string(field(monster, "image"))),
        .level = level,
        .weak = weak.items,
        .resists = resists.items,
        .hp = if (percents.len == 0) whole(hp) else whole(hp * percents[percents.len - 1] / 10000),
        .hp_total = if (percents.len == 0) whole(hp) else whole(hp * sum / 10000),
        .hp_levels = @intCast(percents.len),
        .def = rounded(field(stats, "defence")),
        .stun = rounded(field(stats, "stun")),
    };
}

/// One room's monsters, appended to `out`.
fn roomMonsters(arena: std.mem.Allocator, out: *std.ArrayList(gameinfo.Enemy), room: std.json.Value, level: u32) !void {
    const list = field(room, "monster_list") orelse return;
    if (list != .object) return;
    for (list.object.values()) |monster| try out.append(arena, try enemyOf(arena, monster, level, &.{}));
}

/// The `boss_adjust` HP values of one group ("10" normal, "13" hard), by key.
fn adjustments(arena: std.mem.Allocator, adjust: ?std.json.Value, group: []const u8) ![]const f64 {
    const object = adjust orelse return &.{};
    if (object != .object) return &.{};
    const Found = struct { key: u32, hp: f64 };
    var found: std.ArrayList(Found) = .empty;
    for (object.object.keys(), object.object.values()) |key, entry| {
        if (key.len != 4 or !std.mem.startsWith(u8, key, group)) continue;
        const n = std.fmt.parseInt(u32, key, 10) catch continue;
        try found.append(arena, .{ .key = n, .hp = decimal(field(entry, "hp")) });
    }
    std.mem.sort(Found, found.items, {}, struct {
        fn less(_: void, x: Found, y: Found) bool {
            return x.key < y.key;
        }
    }.less);
    const out = try arena.alloc(f64, found.items.len);
    for (found.items, out) |f, *o| o.* = f.hp;
    return out;
}

fn modeOf(arena: std.mem.Allocator, id: u32, hard: bool, mode: std.json.Value, adjust: ?std.json.Value, terms: marks.Terms) !gameinfo.Mode {
    const zones = field(mode, "zone") orelse return error.SiteChanged;
    if (zones != .object) return error.SiteChanged;
    const percents = try adjustments(arena, adjust, if (hard) "13" else "10");
    const nothing: std.StringArrayHashMapUnmanaged(void) = .empty;
    var stages: std.ArrayList(gameinfo.Stage) = .empty;
    var picks: std.ArrayList(gameinfo.Buff) = .empty;
    var seen: std.StringArrayHashMapUnmanaged(void) = .empty;
    var ranks: [3]u32 = .{ 0, 0, 0 };
    for (zones.object.values(), 0..) |zone, index| {
        const level = small(field(zone, "monster_level"));
        var boss: gameinfo.Enemy = .{};
        if (field(zone, "layer_room")) |rooms| if (rooms == .object and rooms.object.count() > 0) {
            if (field(rooms.object.values()[0], "monster_list")) |list| if (list == .object and list.object.count() > 0) {
                boss = try enemyOf(arena, list.object.values()[0], level, percents);
            };
        };
        const name = string(field(zone, "name")) orelse "";
        try stages.append(arena, .{
            .title = finalName(name),
            .boss = boss,
            .buffs = try buffsOf(arena, field(zone, "layer_buff"), terms, &nothing),
        });
        if (field(zone, "selectable_buff")) |selectable| if (selectable == .object) {
            for (selectable.object.keys(), selectable.object.values()) |key, entry| {
                if ((try seen.getOrPut(arena, key)).found_existing) continue;
                try picks.append(arena, try buffOf(arena, key, entry, terms));
            }
        };
        if (index == 0) ranks = .{ small(field(zone, "s_rank_goal")), small(field(zone, "a_rank_goal")), small(field(zone, "b_rank_goal")) };
    }
    return .{ .id = id, .hard = hard, .stages = stages.items, .picks = picks.items, .ranks = ranks };
}

/// A floor's `child`: the room itself, or the number (or text) naming it among the page's `zones`.
fn roomOf(zones: std.json.ObjectMap, child: std.json.Value) ?std.json.Value {
    var buffer: [20]u8 = undefined;
    const room = switch (child) {
        .object => child,
        .string => |key| zones.get(key) orelse return null,
        .integer => |n| zones.get(std.fmt.bufPrint(&buffer, "{d}", .{n}) catch unreachable) orelse return null,
        else => return null,
    };
    return if (room == .object) room else null;
}

fn hasChildren(zone: std.json.Value) bool {
    const list = field(zone, "child") orelse return false;
    return list == .array and list.array.items.len > 0;
}

/// The page's top floor, `zone`; its rooms may be entries of `zones` beside it.
fn floorOf(arena: std.mem.Allocator, zones: std.json.ObjectMap, zone: std.json.Value, floor_number: u32, terms: marks.Terms) !gameinfo.Floor {
    const nothing: std.StringArrayHashMapUnmanaged(void) = .empty;
    const level = small(field(zone, "monster_level"));
    var children: std.ArrayList(std.json.Value) = .empty;
    if (field(zone, "child")) |list| if (list == .array) {
        for (list.array.items) |child| if (roomOf(zones, child)) |room| try children.append(arena, room);
    };
    const items = children.items;
    if (items.len == 0) {
        var sides: std.ArrayList(gameinfo.Side) = .empty;
        if (field(zone, "layer_room")) |rooms| if (rooms == .object) {
            for (rooms.object.values()) |room| {
                var enemies: std.ArrayList(gameinfo.Enemy) = .empty;
                try roomMonsters(arena, &enemies, room, level);
                try sides.append(arena, .{ .enemies = enemies.items });
            }
        };
        return .{
            .number = floor_number,
            .shared = try buffsOf(arena, field(zone, "layer_buff"), terms, &nothing),
            .sides = sides.items,
        };
    }
    // A buff is shared when every child holds its id.
    var shared_ids: std.StringArrayHashMapUnmanaged(void) = .empty;
    var shared: std.ArrayList(gameinfo.Buff) = .empty;
    if (field(items[0], "layer_buff")) |first| if (first == .object) {
        for (first.object.keys(), first.object.values()) |key, entry| {
            var everywhere = true;
            for (items[1..]) |other| {
                const buffs = field(other, "layer_buff") orelse {
                    everywhere = false;
                    break;
                };
                if (buffs != .object or !buffs.object.contains(key)) {
                    everywhere = false;
                    break;
                }
            }
            if (!everywhere) continue;
            try shared_ids.put(arena, key, {});
            try shared.append(arena, try buffOf(arena, key, entry, terms));
        }
    };
    var sides: std.ArrayList(gameinfo.Side) = .empty;
    for (items) |child| {
        const name = string(field(child, "name")) orelse "";
        var enemies: std.ArrayList(gameinfo.Enemy) = .empty;
        if (field(child, "layer_room")) |rooms| if (rooms == .object) {
            for (rooms.object.values()) |room| try roomMonsters(arena, &enemies, room, small(field(child, "monster_level")));
        };
        try sides.append(arena, .{
            .name = finalName(name),
            .buffs = try buffsOf(arena, field(child, "layer_buff"), terms, &shared_ids),
            .enemies = enemies.items,
        });
    }
    return .{ .number = floor_number, .shared = shared.items, .sides = sides.items };
}

/// One rotation's page, as the screens need it (spec 8); error.SiteChanged when a needed part is missing.
pub fn readDetails(arena: std.mem.Allocator, kind: gameinfo.RotationKind, id: u32, bytes: []const u8, terms: marks.Terms) !gameinfo.Details {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.SiteChanged,
    };
    if (root != .object) return error.SiteChanged;
    var details: gameinfo.Details = .{ .format = gameinfo.details_format };
    switch (kind) {
        .deadly_assault => {
            const modes = field(root, "modes") orelse return error.SiteChanged;
            if (modes != .array) return error.SiteChanged;
            var out: std.ArrayList(gameinfo.Mode) = .empty;
            for (modes.array.items) |mode| {
                const mode_id = number(field(mode, "id")) orelse return error.SiteChanged;
                if (mode_id < 0 or mode_id > std.math.maxInt(u32)) return error.SiteChanged;
                const wide: u32 = @intCast(mode_id);
                // On the newest pages neither mode has the rotation's id. Any other type says nothing.
                const hard = switch (small(field(mode, "zone_type"))) {
                    1001 => false,
                    1002 => true,
                    else => wide != id,
                };
                try out.append(arena, try modeOf(arena, wide, hard, mode, field(root, "boss_adjust"), terms));
            }
            details.modes = out.items;
        },
        .shiyu => {
            const zones = field(root, "zone") orelse return error.SiteChanged;
            if (zones != .object) return error.SiteChanged;
            var top: ?std.json.Value = null;
            var top_number: i64 = -1;
            for (zones.object.values()) |zone| {
                const n = number(field(zone, "stage_num")) orelse continue;
                // Rooms named by number have their floor's: the floor is the one with children.
                const parent = n == top_number and hasChildren(zone) and if (top) |t| !hasChildren(t) else false;
                if (n > top_number or parent) {
                    top = zone;
                    top_number = n;
                }
            }
            const zone = top orelse return error.SiteChanged;
            const floor_number: u32 = if (top_number > std.math.maxInt(u32)) 0 else @intCast(@max(top_number, 0));
            details.floor = try floorOf(arena, zones.object, zone, floor_number, terms);
        },
    }
    return details;
}

test "nanoka's newest version comes from its manifest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("9.9.9+1", try latest(a, @import("testing.zig").nanoka.manifest));
    try std.testing.expectError(error.SiteChanged, latest(a, "{\"gi\":{}}"));
    try std.testing.expectError(error.SiteChanged, latest(a, "not json"));

    try std.testing.expectEqualStrings("https://static.nanoka.cc/zzz/9.9.9+1/weapon.json", try listUrl(a, "9.9.9+1", .weapon));
    try std.testing.expectEqualStrings("https://static.nanoka.cc/zzz/9.9.9+1/en/noun.json", try listUrl(a, "9.9.9+1", .noun));
    try std.testing.expectEqualStrings("https://static.nanoka.cc/assets/zzz/IconFire.webp", try pictureUrl(a, "IconFire"));
    try std.testing.expectEqualStrings("IconFire", try attributePicture(a, "Fire"));
}

fn expectSpans(want: []const marks.Span, got: []const marks.Span) !void {
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try std.testing.expectEqualStrings(w.text, g.text);
        if (w.color) |c| try std.testing.expectEqualStrings(c, g.color.?) else try std.testing.expect(g.color == null);
    }
}

test "the lists give names, facts, skins, set bonuses, Bangboos, terms and rotations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fx = @import("testing.zig").nanoka;
    var info: gameinfo.Info = .{};
    try readList(a, &info, .noun, fx.noun);
    try readList(a, &info, .character, fx.character);
    try readList(a, &info, .weapon, fx.weapon);
    try readList(a, &info, .equipment, fx.equipment);
    try readList(a, &info, .bangboo, fx.bangboo);
    try readList(a, &info, .boss, fx.boss);
    try readList(a, &info, .shiyu, fx.shiyu);

    const testa = info.agents.map.get("1011").?;
    try std.testing.expectEqualStrings("Testa", testa.name.?);
    try std.testing.expectEqualStrings("Electric", testa.attribute.?);
    try std.testing.expectEqualStrings("Stun", testa.specialty.?);
    try std.testing.expectEqualStrings("S", testa.rarity.?);
    try std.testing.expectEqualStrings("IconRoleSelect01", testa.picture.?);
    const other = info.agents.map.get("1021").?;
    try std.testing.expect(other.name == null and other.attribute == null and other.picture == null);
    try std.testing.expectEqualStrings("Armorer", other.specialty.?);
    try std.testing.expectEqualStrings("A", other.rarity.?);
    try std.testing.expectEqualStrings("IconRoleSelect99", info.agents.map.get("1991").?.picture.?);

    try std.testing.expectEqual(@as(usize, 1), info.skins.map.count());
    try std.testing.expectEqualStrings("Testa: Plain", info.skins.map.get("3110110").?);

    const edge = info.w_engines.map.get("14164").?;
    try std.testing.expectEqualStrings("Made Up Edge", edge.name.?);
    try std.testing.expectEqualStrings("Rupture", edge.specialty.?);
    try std.testing.expectEqualStrings("B", edge.rarity.?);
    try std.testing.expectEqualStrings("Weapon_B_Test", edge.picture.?);
    try std.testing.expect(info.w_engines.map.get("14165").?.name == null);

    const set = info.disc_sets.map.get("328").?;
    try std.testing.expectEqualStrings("Test Voice", set.name.?);
    try expectSpans(&.{.{ .text = "ATK +10%" }}, set.two);
    try expectSpans(&.{ .{ .text = "Gain " }, .{ .text = "Astral", .color = "#FFFFFF" }, .{ .text = "." } }, set.four);
    try std.testing.expectEqualStrings("SuitTestVoice", set.picture.?);

    const boo = info.bangboos.map.get("54001").?;
    try std.testing.expectEqualStrings("Testboo", boo.name.?);
    try std.testing.expectEqualStrings("S", boo.rarity.?);
    try std.testing.expectEqualStrings("BangbooGarageRole99", boo.picture.?);

    const trial = info.rotations.map.get("99001").?;
    try std.testing.expectEqual(gameinfo.RotationKind.deadly_assault, trial.kind);
    try std.testing.expectEqualStrings("Trial", trial.name.?);
    try std.testing.expectEqual(@as(u32, 9), trial.sort);
    const node = info.rotations.map.get("98001").?;
    try std.testing.expectEqual(gameinfo.RotationKind.shiyu, node.kind);
    try std.testing.expectEqualStrings("Stable Node", node.name.?);
    try std.testing.expectEqual(@as(u32, 2), node.sort);

    const term = info.terms.map.get("2000001").?;
    try std.testing.expectEqualStrings("Test Barrier", term.name);
    try std.testing.expectEqualStrings("Lowers HP.", term.desc);
}

test "an agent's picture name that's already the select one is kept as it is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var info: gameinfo.Info = .{};
    try readList(a, &info, .character,
        \\{"1011":{"en":"Testa","icon":"IconRoleSelect05"},"1021":{"en":"Testb","icon":"IconRole06"}}
    );
    try std.testing.expectEqualStrings("IconRoleSelect05", info.agents.map.get("1011").?.picture.?);
    try std.testing.expectEqualStrings("IconRoleSelect06", info.agents.map.get("1021").?.picture.?);
}

test "a list in another shape changes nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var info: gameinfo.Info = .{};
    try info.agents.map.put(a, "1011", .{ .name = "Testa" });
    try std.testing.expectError(error.SiteChanged, readList(a, &info, .character, "[]"));
    try std.testing.expectError(error.SiteChanged, readList(a, &info, .character, "{\"1011\":{\"rank\":4}}"));
    try std.testing.expectError(error.SiteChanged, readList(a, &info, .character, "{\"1011\":5}"));
    try std.testing.expectError(error.SiteChanged, readList(a, &info, .equipment, "{\"32800\":{\"en\":\"x\"}}"));
    try std.testing.expectEqual(@as(usize, 1), info.agents.map.count());
    try std.testing.expectEqualStrings("Testa", info.agents.map.get("1011").?.name.?);
}

fn expectTitle(want: ?[]const u8, got: ?[]const u8) !void {
    if (want) |w| try std.testing.expectEqualStrings(w, got.?) else try std.testing.expect(got == null);
}

test "a Deadly Assault rotation gives its modes, bosses, HP and buffs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try readDetails(a, .deadly_assault, 99001, @import("testing.zig").nanoka.details_99001, .{});
    try std.testing.expectEqual(@as(u32, gameinfo.details_format), d.format);
    try std.testing.expect(d.floor == null);
    try std.testing.expectEqual(@as(usize, 2), d.modes.len);

    const hard = d.modes[0];
    try std.testing.expectEqual(@as(u32, 99002), hard.id);
    try std.testing.expect(hard.hard);
    try std.testing.expectEqual(@as(u32, 2), hard.stages[0].boss.hp_levels);
    try std.testing.expectEqual(@as(u64, 1000000), hard.stages[0].boss.hp);
    try std.testing.expectEqual(@as(u64, 1360000), hard.stages[0].boss.hp_total);
    try std.testing.expectEqualStrings("Hard Mode", hard.stages[0].buffs[0].title.?);

    const mode = d.modes[1];
    try std.testing.expect(!mode.hard);
    try std.testing.expectEqual(@as(usize, 3), mode.stages.len);
    try std.testing.expectEqual([3]u32{ 20000, 14000, 6000 }, mode.ranks);
    try std.testing.expectEqual(@as(usize, 3), mode.picks.len);
    try std.testing.expectEqualStrings("Pick A", mode.picks[0].title.?);
    try std.testing.expectEqualStrings("Pick C", mode.picks[2].title.?);

    const first = mode.stages[0];
    try std.testing.expectEqualStrings("Zone One", first.title.?);
    try std.testing.expectEqualStrings("Test Golem", first.boss.name.?);
    try std.testing.expectEqualStrings("Monster_TestGolem", first.boss.picture.?);
    try std.testing.expectEqual(@as(u32, 70), first.boss.level);
    try std.testing.expectEqual(@as(usize, 2), first.boss.weak.len);
    try std.testing.expectEqualStrings("Fire", first.boss.weak[0]);
    try std.testing.expectEqualStrings("Electric", first.boss.weak[1]);
    try std.testing.expectEqual(@as(usize, 1), first.boss.resists.len);
    try std.testing.expectEqualStrings("Ice", first.boss.resists[0]);
    try std.testing.expectEqual(@as(u32, 2), first.boss.hp_levels);
    try std.testing.expectEqual(@as(u64, 500000), first.boss.hp);
    try std.testing.expectEqual(@as(u64, 620000), first.boss.hp_total);
    try std.testing.expectEqual(@as(usize, 2), first.buffs.len);
    try expectTitle(null, first.buffs[0].title);
    try expectTitle("Made Up Rule", first.buffs[1].title);
    try std.testing.expectEqualStrings("Hidden title.", first.buffs[0].text[0].text);
    try std.testing.expectEqual(@as(u32, 9101), first.buffs[0].id);
    for (mode.picks, [_]u32{ 701, 702, 703 }) |pick, id| try std.testing.expectEqual(id, pick.id);

    const second = mode.stages[1].boss;
    try std.testing.expectEqual(@as(usize, 0), second.weak.len + second.resists.len);
    try std.testing.expectEqual(@as(u64, 1000), second.hp);
    try std.testing.expectEqual(@as(u64, 1240), second.hp_total);
    try std.testing.expectEqual(@as(u64, 1500), mode.stages[2].boss.hp);
}

test "a boss's DEF and stun, rounded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { stats: []const u8, def: u32, stun: u32 }{
        .{ .stats = "{\"hp\":1000,\"defence\":952.8,\"stun\":15486.5}", .def = 953, .stun = 15487 },
        .{ .stats = "{\"hp\":1000,\"defence\":952.4,\"stun\":15486}", .def = 952, .stun = 15486 },
        .{ .stats = "{\"hp\":1000}", .def = 0, .stun = 0 },
        .{ .stats = "{\"hp\":1000,\"defence\":-5,\"stun\":1e30}", .def = 0, .stun = 0 },
        .{ .stats = "{\"hp\":1000,\"defence\":4294967295,\"stun\":4294967295.6}", .def = 4294967295, .stun = 0 },
    };
    for (cases) |case| {
        // The adjustments are percentages of the HP, the attack and the points only.
        const page = try std.fmt.allocPrint(a,
            \\{{"boss_adjust":{{"1001":{{"hp":20000,"atk":20000,"points":20000}}}},
            \\ "modes":[{{"id":99001,"zone_type":1001,"zone":{{"1":{{"layer_room":{{"1":{{"monster_list":{{"1":{{"name":"Test Golem","stats":{s}}}}}}}}}}}}}}}]}}
        , .{case.stats});
        const boss = (try readDetails(a, .deadly_assault, 99001, page, .{})).modes[0].stages[0].boss;
        try std.testing.expectEqual(@as(u64, 2000), boss.hp);
        try std.testing.expectEqual(case.def, boss.def);
        try std.testing.expectEqual(case.stun, boss.stun);
    }
}

test "a Deadly Assault page whose modes are copies tells the hard one by its type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try readDetails(a, .deadly_assault, 99054, @import("testing.zig").nanoka.details_99054, .{});
    try std.testing.expectEqual(@as(u32, 2), d.format);
    try std.testing.expectEqual(@as(usize, 2), d.modes.len);
    try std.testing.expectEqual(@as(u32, 990542), d.modes[0].id);
    try std.testing.expect(d.modes[0].hard);
    try std.testing.expectEqual(@as(u64, 5000), d.modes[0].stages[0].boss.hp);
    try std.testing.expectEqual(@as(u32, 990541), d.modes[1].id);
    try std.testing.expect(!d.modes[1].hard);
    try std.testing.expectEqual(@as(u64, 2000), d.modes[1].stages[0].boss.hp);
}

test "a Shiyu Defense rotation keeps only its top floor, each side with its own buff" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fx = @import("testing.zig").nanoka;
    const d = try readDetails(a, .shiyu, 98001, fx.details_98001, .{});
    try std.testing.expectEqual(@as(usize, 0), d.modes.len);
    const floor = d.floor.?;
    try std.testing.expectEqual(@as(u32, 5), floor.number);
    try std.testing.expectEqual(@as(usize, 3), floor.sides.len);
    try std.testing.expectEqualStrings("Room 1", floor.sides[0].name.?);
    try std.testing.expectEqualStrings("Room 3", floor.sides[2].name.?);
    for (floor.sides) |s| try std.testing.expectEqual(@as(usize, 1), s.buffs.len);
    try std.testing.expectEqual(@as(usize, 2), floor.shared.len);
    try std.testing.expectEqualStrings("one", floor.sides[0].buffs[0].text[1].text);
    const wisp = floor.sides[0].enemies[0];
    try std.testing.expectEqualStrings("Test Wisp", wisp.name.?);
    try std.testing.expectEqual(@as(u64, 52688086), wisp.hp);
    try std.testing.expectEqual(@as(u32, 0), wisp.hp_levels);
    try std.testing.expectEqual(@as(u32, 55), wisp.level);
    try std.testing.expectEqualStrings("Monster_TestWisp", wisp.picture.?);

    const e = try readDetails(a, .shiyu, 98002, fx.details_98002, .{});
    const top = e.floor.?;
    try std.testing.expectEqual(@as(u32, 7), top.number);
    try std.testing.expectEqual(@as(usize, 2), top.sides.len);
    for (top.sides) |s| try std.testing.expectEqual(@as(usize, 0), s.buffs.len);
    try std.testing.expectEqual(@as(usize, 1), top.shared.len);
    try expectTitle(null, top.shared[0].title);
    try std.testing.expectEqual(@as(usize, 2), top.sides[0].enemies.len);
    try std.testing.expectEqual(@as(u64, 900), top.sides[0].enemies[0].hp);
    try std.testing.expectEqual(@as(u32, 60), top.sides[1].enemies[0].level);
}

test "a Shiyu Defense floor whose rooms are named by number" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try readDetails(a, .shiyu, 98005, @import("testing.zig").nanoka.details_98005, .{});
    try std.testing.expectEqual(@as(u32, 2), d.format);
    const floor = d.floor.?;
    try std.testing.expectEqual(@as(u32, 5), floor.number);
    try std.testing.expectEqual(@as(usize, 1), floor.shared.len);
    try expectTitle("Shared A", floor.shared[0].title);
    try std.testing.expectEqual(@as(u32, 801), floor.shared[0].id);
    for (floor.sides, [_]u32{ 811, 812 }) |side, id| try std.testing.expectEqual(id, side.buffs[0].id);
    // 53 names no entry, so it's left out.
    try std.testing.expectEqual(@as(usize, 2), floor.sides.len);
    const want = [_]struct { name: []const u8, buff: []const u8, enemy: []const u8, level: u32 }{
        .{ .name = "Room 1", .buff = "Own One", .enemy = "Test Wisp", .level = 55 },
        .{ .name = "Room 2", .buff = "Own Two", .enemy = "Test Mote", .level = 56 },
    };
    for (want, floor.sides) |w, side| {
        try std.testing.expectEqualStrings(w.name, side.name.?);
        try std.testing.expectEqual(@as(usize, 1), side.buffs.len);
        try expectTitle(w.buff, side.buffs[0].title);
        try std.testing.expectEqual(@as(usize, 1), side.enemies.len);
        try std.testing.expectEqualStrings(w.enemy, side.enemies[0].name.?);
        try std.testing.expectEqual(w.level, side.enemies[0].level);
    }

    // With none of its rooms there, the floor's own are used.
    const own = try readDetails(a, .shiyu, 98006,
        \\{"zone":{"5":{"stage_num":5,"child":[51],"layer_room":{"1":{"monster_list":{"1":{"name":"Test Mite","stats":{"hp":5}}}}}}}}
    , .{});
    try std.testing.expectEqual(@as(usize, 1), own.floor.?.sides.len);
    try std.testing.expectEqualStrings("Test Mite", own.floor.?.sides[0].enemies[0].name.?);
}

test "a room listed before its Shiyu Defense floor changes nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const floor =
        \\"5":{"stage_num":5,"layer_room":{},"child":[51,52]}
    ;
    const rooms =
        \\"51":{"name":"Room 1","stage_num":5,"child":[],"layer_room":{"1":{"monster_list":{"1":{"name":"Test Wisp"}}}}},
        \\"52":{"name":"Room 2","stage_num":5,"child":[],"layer_room":{"1":{"monster_list":{"1":{"name":"Test Mote"}}}}}
    ;
    for ([_][]const u8{ floor ++ "," ++ rooms, rooms ++ "," ++ floor }) |zones| {
        const page = try std.fmt.allocPrint(a, "{{\"zone\":{{\"4\":{{\"stage_num\":4,\"child\":[51]}},{s}}}}}", .{zones});
        const top = (try readDetails(a, .shiyu, 98007, page, .{})).floor.?;
        try std.testing.expectEqual(@as(u32, 5), top.number);
        try std.testing.expectEqual(@as(usize, 2), top.sides.len);
        try std.testing.expectEqualStrings("Room 1", top.sides[0].name.?);
        try std.testing.expectEqualStrings("Test Mote", top.sides[1].enemies[0].name.?);
    }
}

test "a rotation's dates come from its list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { dates: []const u8, begin: ?[]const u8 = null, end: ?[]const u8 = null, live: bool = false }{
        .{
            .dates = ",\"begin\":\"2029-01-01 04:00:00\",\"end\":\"2029-02-01 03:59:59\",\"live_begin\":\"2030-01-01 04:00:00\",\"live_end\":\"2030-01-15 03:59:59\"",
            .begin = "2030-01-01 04:00:00",
            .end = "2030-01-15 03:59:59",
            .live = true,
        },
        .{
            .dates = ",\"begin\":\"2029-01-01 04:00:00\",\"end\":\"2029-02-01 03:59:59\"",
            .begin = "2029-01-01 04:00:00",
            .end = "2029-02-01 03:59:59",
        },
        .{ .dates = "" },
        .{ .dates = ",\"live_begin\":\"2030-01-01\",\"live_end\":\"2030-01-15 03:59:59\"" },
        .{ .dates = ",\"live_begin\":\"2030-01-01T04:00:00\",\"live_end\":\"2030-01-15 03:59:59\"" },
        .{ .dates = ",\"live_begin\":\"2030-01-01 04:00:00\",\"live_end\":\"soon\"" },
        .{ .dates = ",\"begin\":20290101,\"end\":20290201" },
        .{ .dates = ",\"live_begin\":\"2030-01-01 04:00:00\"" },
        .{ .dates = ",\"end\":\"2029-02-01 03:59:59\"" },
    };
    for ([_]List{ .boss, .shiyu }) |list| for (cases) |case| {
        var info: gameinfo.Info = .{};
        try readList(a, &info, list, try std.fmt.allocPrint(a, "{{\"99001\":{{\"en\":\"Trial\"{s}}}}}", .{case.dates}));
        const rotation = info.rotations.map.get("99001").?;
        try expectTitle(case.begin, rotation.begin);
        try expectTitle(case.end, rotation.end);
        try std.testing.expectEqual(case.live, rotation.live);
    };
}

test "a rotation page in another shape is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.SiteChanged, readDetails(a, .deadly_assault, 1, "{\"id\":1}", .{}));
    try std.testing.expectError(error.SiteChanged, readDetails(a, .deadly_assault, 1, "{\"modes\":[{\"id\":1}]}", .{}));
    try std.testing.expectError(error.SiteChanged, readDetails(a, .deadly_assault, 1, "not json", .{}));
    try std.testing.expectError(error.SiteChanged, readDetails(a, .shiyu, 1, "{\"zone\":[]}", .{}));
    try std.testing.expectError(error.SiteChanged, readDetails(a, .shiyu, 1, "{\"zone\":{\"1\":{\"name\":\"x\"}}}", .{}));
    try std.testing.expectError(error.SiteChanged, readDetails(a, .shiyu, 1, "{\"zone\":{\"1\":{\"stage_num\":-1,\"child\":[1]}}}", .{}));
    try std.testing.expectEqualStrings("https://static.nanoka.cc/zzz/9.9.9+1/en/boss/99001.json", try detailsUrl(a, "9.9.9+1", .deadly_assault, 99001));
    try std.testing.expectEqualStrings("https://static.nanoka.cc/zzz/9.9.9+1/en/shiyu/98001.json", try detailsUrl(a, "9.9.9+1", .shiyu, 98001));
}
