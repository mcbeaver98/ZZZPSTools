//! The rules for Drive discs, shared by the command-line menus and the window: which main
//! stats a slot can have, which stats can be substats, which set a disc uses, and the limits.
//! The stat table (the values sent) comes from `names.json`. No window code, no I/O.

const std = @import("std");
const names_mod = @import("names.zig");

/// The most rolls a substat can have and still show in game: 1 plus 5 upgrades ("+5").
/// With 7 or more ("+6") the game shows it as 0, as it does with 0 (owner, 2026-10-09).
pub const max_rolls = 6;
pub const max_level = 15;
/// The command format holds a custom value in 12 bits (create-equip).
pub const max_custom_value = 4095;

/// Whether disc `disc` (1-6) uses the 4-piece set: discs 1-4 do, 5 and 6 use the 2-piece set.
pub fn usesFour(disc: u32) bool {
    return disc <= 4;
}

/// Which set disc `disc` (1-6) uses: the 4-piece set on discs 1-4, the 2-piece set on 5-6.
pub fn setFor(sets: [2]u32, disc: u32) u32 {
    return if (usesFour(disc)) sets[0] else sets[1];
}

/// The one main stat names.json gives slot `slot` (1-3), or null if it doesn't give exactly one
/// (or that one has no main value).
pub fn fixedMain(names: names_mod.Names, slot: u32) ?names_mod.Stat {
    var found: ?names_mod.Stat = null;
    for (names.stats) |stat| {
        if (std.mem.indexOfScalar(u32, stat.main_slots, slot) == null) continue;
        if (found != null) return null;
        if (stat.main_value == null) return null;
        found = stat;
    }
    return found;
}

/// The stats names.json allows as slot `slot`'s main stat, in its order.
pub fn mains(a: std.mem.Allocator, names: names_mod.Names, slot: u32) ![]const names_mod.Stat {
    var out: std.ArrayList(names_mod.Stat) = .empty;
    for (names.stats) |stat| {
        if (stat.main_value != null and std.mem.indexOfScalar(u32, stat.main_slots, slot) != null) try out.append(a, stat);
    }
    return out.items;
}

/// The stats names.json gives a substat value, in its order.
pub fn subs(a: std.mem.Allocator, names: names_mod.Names) ![]const names_mod.Stat {
    var out: std.ArrayList(names_mod.Stat) = .empty;
    for (names.stats) |stat| if (stat.sub_value != null) try out.append(a, stat);
    return out.items;
}

fn testNames(arena: std.mem.Allocator) !names_mod.Names {
    return names_mod.parse(arena, names_mod.built_in);
}

test "which main stats a slot can have" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try testNames(a);

    const flat_hp = fixedMain(names, 1).?;
    try std.testing.expectEqualStrings("Flat HP", flat_hp.name);
    try std.testing.expectEqual(@as(u16, 11103), flat_hp.id);
    try std.testing.expect(fixedMain(names, 4) == null);

    const four = try mains(a, names, 4);
    var has_rate = false;
    var has_bonus = false;
    for (four) |stat| {
        if (std.mem.eql(u8, stat.name, "Crit Rate")) has_rate = true;
        if (std.mem.indexOf(u8, stat.name, "DMG Bonus") != null) has_bonus = true;
    }
    try std.testing.expect(has_rate and !has_bonus);

    var has_physical = false;
    for (try mains(a, names, 5)) |stat| {
        if (std.mem.eql(u8, stat.name, "Physical DMG Bonus")) has_physical = true;
    }
    try std.testing.expect(has_physical);

    const two: names_mod.Names = .{ .format = 1, .stats = &.{
        .{ .id = 1, .name = "A", .main_slots = &.{1}, .main_value = 5 },
        .{ .id = 2, .name = "B", .main_slots = &.{1}, .main_value = 6 },
    } };
    try std.testing.expect(fixedMain(two, 1) == null);
    try std.testing.expectEqual(@as(usize, 2), (try mains(a, two, 1)).len);

    const subbed = try subs(a, names);
    for (subbed) |stat| try std.testing.expect(stat.sub_value != null);
    try std.testing.expect(subbed.len > 0);
    try std.testing.expectEqual(@as(u32, 343), setFor(.{ 343, 22 }, 4));
    try std.testing.expectEqual(@as(u32, 22), setFor(.{ 11103, 22 }, 5));
    try std.testing.expect(usesFour(1) and usesFour(4));
    try std.testing.expect(!usesFour(5) and !usesFour(6));
}
