//! A battle's loadout: `endbattle_<n>_loadout.json`, the server's record of each agent's Mindscape,
//! W-Engine and drive discs at the end of a battle. The server writes it beside each report. This
//! file only reads it, forgivingly (every field may be missing), and holds the gear rules the
//! Battles screen shows: disc sets, main stats and substat rolls.

const std = @import("std");
const names_mod = @import("names.zig");

pub const Source = enum { fight_result, equipped_roster, other };
pub const Stat = struct { key: u32, base: u32, rolls: u32 };
pub const Disc = struct { slot: u32, id: u32, level: ?u32 = null, main: ?Stat = null, subs: []const Stat = &.{} };
pub const Weapon = struct { id: u32, level: ?u32 = null, refine: ?u32 = null, star: ?u32 = null };
pub const Avatar = struct { id: u32, mindscape: ?u32 = null, weapon: ?Weapon = null, discs: []const Disc = &.{} };
pub const Loadout = struct { source: Source, client_version: ?[]const u8 = null, avatars: []const Avatar };

const RawProperty = struct { key: ?u32 = null, base_value: ?u32 = null, add_value: ?u32 = null };
const RawDisc = struct { slot: ?u32 = null, id: ?u32 = null, level: ?u32 = null, properties: ?[]const RawProperty = null };
const RawWeapon = struct { id: ?u32 = null, level: ?u32 = null, star: ?u32 = null, refine: ?u32 = null };
const RawMindscape = struct { level: ?u32 = null };
const RawAvatar = struct { avatar_id: ?u32 = null, mindscape: ?RawMindscape = null, weapon: ?RawWeapon = null, drive_discs: ?[]const RawDisc = null };
const Raw = struct { client_version: ?[]const u8 = null, avatar_id_source: ?[]const u8 = null, avatars: []const RawAvatar };

/// `error.Unreadable` when it isn't a JSON object with an `avatars` array. An avatar without an
/// `avatar_id` is skipped; a disc without a slot or ID, too. Everything kept is in `arena`, none
/// of it in `text`.
pub fn parse(arena: std.mem.Allocator, text: []const u8) !Loadout {
    const raw = std.json.parseFromSliceLeaky(Raw, arena, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.Unreadable,
    };
    var avatars: std.ArrayList(Avatar) = .empty;
    for (raw.avatars) |a| {
        const id = a.avatar_id orelse continue;
        var discs: std.ArrayList(Disc) = .empty;
        for (a.drive_discs orelse &.{}) |d| {
            const slot = d.slot orelse continue;
            const disc_id = d.id orelse continue;
            var disc: Disc = .{ .slot = slot, .id = disc_id, .level = d.level };
            const props = d.properties orelse &.{};
            if (props.len > 0) {
                disc.main = stat(props[0]);
                var subs: std.ArrayList(Stat) = .empty;
                for (props[1..]) |p| if (stat(p)) |s| try subs.append(arena, s);
                disc.subs = try subs.toOwnedSlice(arena);
            }
            try discs.append(arena, disc);
        }
        var avatar: Avatar = .{ .id = id, .discs = try discs.toOwnedSlice(arena) };
        if (a.mindscape) |m| avatar.mindscape = m.level;
        if (a.weapon) |w| if (w.id) |wid| {
            avatar.weapon = .{ .id = wid, .level = w.level, .refine = w.refine, .star = w.star };
        };
        try avatars.append(arena, avatar);
    }
    const source: Source = if (raw.avatar_id_source) |s|
        (if (std.mem.eql(u8, s, "fight_result")) .fight_result else if (std.mem.eql(u8, s, "equipped_roster")) .equipped_roster else .other)
    else
        .other;
    return .{ .source = source, .client_version = raw.client_version, .avatars = try avatars.toOwnedSlice(arena) };
}

fn stat(p: RawProperty) ?Stat {
    const key = p.key orelse return null;
    return .{ .key = key, .base = p.base_value orelse 0, .rolls = p.add_value orelse 0 };
}

pub fn find(loadout: Loadout, id: u32) ?Avatar {
    for (loadout.avatars) |a| if (a.id == id) return a;
    return null;
}

pub const Set = struct { set: u32, pieces: u32 };

/// The disc sets worn in two pieces or more (a set is the disc ID / 100), most pieces first,
/// ties in the order of their lowest slot.
pub fn sets(allocator: std.mem.Allocator, discs: []const Disc) ![]Set {
    const Entry = struct { set: u32, pieces: u32, lowest: u32 };
    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(allocator);
    for (discs) |d| {
        const set = d.id / 100;
        var found = false;
        for (entries.items) |*e| if (e.set == set) {
            e.pieces += 1;
            e.lowest = @min(e.lowest, d.slot);
            found = true;
            break;
        };
        if (!found) try entries.append(allocator, .{ .set = set, .pieces = 1, .lowest = d.slot });
    }
    std.mem.sort(Entry, entries.items, {}, struct {
        fn less(_: void, a: Entry, b: Entry) bool {
            if (a.pieces != b.pieces) return a.pieces > b.pieces;
            return a.lowest < b.lowest;
        }
    }.less);
    var out: std.ArrayList(Set) = .empty;
    errdefer out.deinit(allocator);
    for (entries.items) |e| if (e.pieces >= 2) try out.append(allocator, .{ .set = e.set, .pieces = e.pieces });
    return out.toOwnedSlice(allocator);
}

/// The main stat keys of slots 4, 5 and 6.
pub fn mainStats(discs: []const Disc) [3]?u32 {
    var out: [3]?u32 = .{ null, null, null };
    for (discs) |d| {
        if (d.slot < 4 or d.slot > 6) continue;
        if (d.main) |m| out[d.slot - 4] = m.key;
    }
    return out;
}

pub const Rolls = struct { key: u32, rolls: u32 };

/// Substat rolls summed by stat, most first. Ties follow `order` (the Discset screen's); a key not
/// in it comes after those with the same count, lowest key first. A stat with no rolls is left out.
pub fn rolls(allocator: std.mem.Allocator, discs: []const Disc, order: []const u32) ![]Rolls {
    var out: std.ArrayList(Rolls) = .empty;
    errdefer out.deinit(allocator);
    for (discs) |d| for (d.subs) |s| {
        if (s.rolls == 0) continue;
        var found = false;
        for (out.items) |*r| if (r.key == s.key) {
            r.rolls += s.rolls;
            found = true;
            break;
        };
        if (!found) try out.append(allocator, .{ .key = s.key, .rolls = s.rolls });
    };
    std.mem.sort(Rolls, out.items, order, struct {
        fn rank(o: []const u32, key: u32) usize {
            for (o, 0..) |k, i| if (k == key) return i;
            return o.len;
        }
        fn less(o: []const u32, a: Rolls, b: Rolls) bool {
            if (a.rolls != b.rolls) return a.rolls > b.rolls;
            const ra = rank(o, a.key);
            const rb = rank(o, b.key);
            if (ra != rb) return ra < rb;
            return a.key < b.key;
        }
    }.less);
    return out.toOwnedSlice(allocator);
}

const sample =
    \\{ "seq": 4, "client_version": "CNBetaWin9.9.9", "avatar_id_source": "fight_result", "extra": [1, 2],
    \\  "avatars": [
    \\    { "avatar_id": 1641, "mindscape": { "level": 2, "tab_state": 0 },
    \\      "weapon": { "uid": 7, "id": 14164, "level": 60, "star": 5, "refine": 1 },
    \\      "drive_discs": [
    \\        { "slot": 1, "uid": 1, "id": 33041, "level": 15, "star": 5, "properties": [
    \\          { "key": 11103, "base_value": 2200, "add_value": 0 },
    \\          { "key": 21103, "base_value": 24, "add_value": 3 }, { "key": 12102, "base_value": 300, "add_value": 2 } ] },
    \\        { "slot": 2, "uid": 2, "id": 33042, "level": 15, "properties": [
    \\          { "key": 12103, "base_value": 316, "add_value": 0 },
    \\          { "key": 20103, "base_value": 24, "add_value": 3 }, { "key": 23203, "base_value": 9, "add_value": 1 } ] },
    \\        { "slot": 3, "uid": 3, "id": 33043, "level": 15, "properties": [
    \\          { "key": 13103, "base_value": 184, "add_value": 0 },
    \\          { "key": 21103, "base_value": 24, "add_value": 2 }, { "key": 20103, "base_value": 24, "add_value": 3 } ] },
    \\        { "slot": 4, "uid": 4, "id": 33044, "level": 15, "properties": [
    \\          { "key": 20103, "base_value": 480, "add_value": 0 },
    \\          { "key": 21103, "base_value": 24, "add_value": 1 }, { "key": 31203, "base_value": 9, "add_value": 0 } ] },
    \\        { "slot": 5, "uid": 5, "id": 31145, "level": 15, "properties": [ { "key": 31603, "base_value": 300, "add_value": 0 } ] },
    \\        { "slot": 6, "uid": 6, "id": 31146, "level": 15, "properties": [ { "key": 30502, "base_value": 600, "add_value": 0 } ] }
    \\      ] },
    \\    { "avatar_id": 1561, "weapon": null,
    \\      "drive_discs": [
    \\        { "slot": 1, "id": 30011, "level": 15, "properties": [ { "key": 11103, "base_value": 2200, "add_value": 0 } ] },
    \\        { "slot": 2, "id": 31021, "level": 15, "properties": [ { "key": 12103, "base_value": 316, "add_value": 0 } ] },
    \\        { "slot": 4, "id": 32041, "level": 15, "properties": [ { "key": 11102, "base_value": 750, "add_value": 0 } ] }
    \\      ] },
    \\    { "avatar_id": 1581, "drive_discs": [] }
    \\  ] }
;

fn parsed(arena: std.mem.Allocator) !Loadout {
    return parse(arena, sample);
}

test "a loadout gives each agent's Mindscape, W-Engine and discs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const l = try parsed(arena.allocator());
    try std.testing.expectEqual(Source.fight_result, l.source);
    try std.testing.expectEqualStrings("CNBetaWin9.9.9", l.client_version.?);
    try std.testing.expectEqual(@as(usize, 3), l.avatars.len);
    const a = find(l, 1641).?;
    try std.testing.expectEqual(@as(?u32, 2), a.mindscape);
    try std.testing.expectEqual(Weapon{ .id = 14164, .level = 60, .refine = 1, .star = 5 }, a.weapon.?);
    try std.testing.expectEqual(@as(usize, 6), a.discs.len);
    const d = a.discs[0];
    try std.testing.expectEqual(@as(u32, 1), d.slot);
    try std.testing.expectEqual(@as(u32, 33041), d.id);
    try std.testing.expectEqual(@as(?u32, 15), d.level);
    try std.testing.expectEqual(@as(u32, 11103), d.main.?.key);
    try std.testing.expectEqual(@as(usize, 2), d.subs.len);
    try std.testing.expectEqual(Stat{ .key = 21103, .base = 24, .rolls = 3 }, d.subs[0]);
    try std.testing.expectEqual(@as(?Weapon, null), find(l, 1561).?.weapon);
    const c = find(l, 1581).?;
    try std.testing.expectEqual(@as(?u32, null), c.mindscape);
    try std.testing.expectEqual(@as(usize, 0), c.discs.len);
    try std.testing.expect(find(l, 1561) != null);
    try std.testing.expect(find(l, 9999) == null);
}

test "a loadout keeps nothing of the text it was read from" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try a.dupe(u8, sample);
    const l = try parse(a, text);
    @memset(text, ' ');
    try std.testing.expectEqualStrings("CNBetaWin9.9.9", l.client_version.?);
    try std.testing.expectEqual(Source.fight_result, l.source);
}

test "a roster loadout and other sources are told apart" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(Source.equipped_roster, (try parse(a, "{ \"avatar_id_source\": \"equipped_roster\", \"avatars\": [] }")).source);
    try std.testing.expectEqual(Source.other, (try parse(a, "{ \"avatar_id_source\": \"something_new\", \"avatars\": [] }")).source);
    try std.testing.expectEqual(Source.other, (try parse(a, "{ \"avatars\": [] }")).source);
}

test "a loadout that isn't one is unreadable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "", "[]", "{", "{ \"seq\": 1 }", "{ \"avatars\": 3 }" }) |text| {
        try std.testing.expectError(error.Unreadable, parse(a, text));
    }
    const l = try parse(a, "{ \"avatars\": [ { \"mindscape\": { \"level\": 1 } }, { \"avatar_id\": 5 } ] }");
    try std.testing.expectEqual(@as(usize, 1), l.avatars.len);
    try std.testing.expectEqual(@as(u32, 5), l.avatars[0].id);
}

test "disc sets count from two pieces, most first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try parsed(a);
    const s = try sets(a, find(l, 1641).?.discs);
    try std.testing.expectEqualSlices(Set, &.{ .{ .set = 330, .pieces = 4 }, .{ .set = 311, .pieces = 2 } }, s);
    try std.testing.expectEqual(@as(usize, 0), (try sets(a, find(l, 1561).?.discs)).len);
    const five = [_]Disc{ .{ .slot = 1, .id = 10001 }, .{ .slot = 2, .id = 10002 }, .{ .slot = 3, .id = 10003 }, .{ .slot = 4, .id = 20004 }, .{ .slot = 5, .id = 10005 }, .{ .slot = 6, .id = 10006 } };
    try std.testing.expectEqualSlices(Set, &.{.{ .set = 100, .pieces = 5 }}, try sets(a, &five));
    const pairs = [_]Disc{ .{ .slot = 3, .id = 30003 }, .{ .slot = 1, .id = 10001 }, .{ .slot = 2, .id = 20002 }, .{ .slot = 4, .id = 10004 }, .{ .slot = 5, .id = 20005 }, .{ .slot = 6, .id = 30006 } };
    try std.testing.expectEqualSlices(Set, &.{ .{ .set = 100, .pieces = 2 }, .{ .set = 200, .pieces = 2 }, .{ .set = 300, .pieces = 2 } }, try sets(a, &pairs));
}

test "main stats are slots 4, 5 and 6" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const l = try parsed(arena.allocator());
    try std.testing.expectEqualSlices(?u32, &.{ 20103, 31603, 30502 }, &mainStats(find(l, 1641).?.discs));
    try std.testing.expectEqualSlices(?u32, &.{ 11102, null, null }, &mainStats(find(l, 1561).?.discs));
}

test "substats are summed as rolls, most first, ties in the Discset order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try parsed(a);
    const built = try names_mod.parse(a, names_mod.built_in);
    const r = try rolls(a, find(l, 1641).?.discs, built.roll_order);
    try std.testing.expectEqualSlices(Rolls, &.{
        .{ .key = 21103, .rolls = 6 },
        .{ .key = 20103, .rolls = 6 },
        .{ .key = 12102, .rolls = 2 },
        .{ .key = 23203, .rolls = 1 },
    }, r);
    // Keys outside the order come after the ones in it with the same count, lowest key first.
    const odd = [_]Disc{.{ .slot = 1, .id = 10001, .subs = &.{
        .{ .key = 99002, .base = 1, .rolls = 2 },
        .{ .key = 99001, .base = 1, .rolls = 2 },
        .{ .key = 12102, .base = 1, .rolls = 2 },
        .{ .key = 11102, .base = 1, .rolls = 0 },
    } }};
    try std.testing.expectEqualSlices(Rolls, &.{
        .{ .key = 12102, .rolls = 2 },
        .{ .key = 99001, .rolls = 2 },
        .{ .key = 99002, .rolls = 2 },
    }, try rolls(a, &odd, built.roll_order));
}
