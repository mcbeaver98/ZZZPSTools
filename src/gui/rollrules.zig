//! The TC standard: ZZZ Combat Analytics' rule for how many rolls a whole set has, and which disc a
//! roll goes on when it's added for the whole set (Loadout's design, 5). It works on the form's six
//! discs. No window code, no I/O.

const std = @import("std");
const discform = @import("discform.zig");
const discstats = @import("../discstats.zig");
const names_mod = @import("../names.zig");

/// Rolls every substat of the ten has without them counting as added.
pub const base_rolls = 2;
/// The most added rolls: what the ten have above those, together. With 2 on each, that's 48 in total.
pub const added_most = 28;
/// The most rolls on one substat.
pub const stat_most = 14;
/// What each of discs 4 to 6 with a substat as its main stat takes off that substat's most.
pub const main_takes = 2;

/// `effective` is 2 or 3 (3 or more). With 2, `plus` is the substat that gets 2 back on its most.
pub const Standard = struct { on: bool = true, effective: u32 = 3, plus: ?u32 = null };

pub const Discs = [6]discform.Disc;

/// `key`'s rolls on the whole set, Custom… lines with its ID included.
pub fn rollsOf(discs: *const Discs, key: u32) u32 {
    var sum: u32 = 0;
    for (discs) |disc| {
        for (disc.subs) |sub| if (discform.subKey(sub) == key) {
            sum += sub.rolls;
        };
    }
    return sum;
}

/// The most rolls `key` can have, or null with the standard off. Only discs 4 to 6 lower it: the first
/// three have one main stat each, which everyone has.
pub fn limitOf(names: names_mod.Names, discs: *const Discs, standard: Standard, key: u32) ?u32 {
    if (!standard.on) return null;
    var most: u32 = stat_most;
    for (discs[3..], 4..) |disc, slot| {
        if (discform.mainKey(names, @intCast(slot), disc) == key) most -= main_takes;
    }
    if (standard.effective == 2 and standard.plus == key) most = @min(stat_most, most + main_takes);
    return most;
}

/// What the ten substats have above their 2, together.
pub fn addedOf(names: names_mod.Names, discs: *const Discs) u32 {
    var sum: u32 = 0;
    for (names.roll_order) |key| sum += rollsOf(discs, key) -| base_rolls;
    return sum;
}

/// The ten substats' rolls. Any other stat, which only Custom… can give, is outside the standard.
pub fn totalOf(names: names_mod.Names, discs: *const Discs) u32 {
    var sum: u32 = 0;
    for (names.roll_order) |key| sum += rollsOf(discs, key);
    return sum;
}

/// Why one more roll of `key` can't be added for the whole set, or null.
pub fn whyNotMore(a: std.mem.Allocator, names: names_mod.Names, discs: *const Discs, standard: Standard, key: u32) !?[]const u8 {
    if (try atMost(a, names, discs, standard, key)) |why| return why;
    return if (placeFor(names, discs, key) == null) "No disc has a free line for it." else null;
}

/// Why the standard doesn't let `key` have one more roll, or null: all that holds a line that's there already,
/// but its own 6.
pub fn atMost(a: std.mem.Allocator, names: names_mod.Names, discs: *const Discs, standard: Standard, key: u32) !?[]const u8 {
    const most = limitOf(names, discs, standard, key) orelse return null;
    const have = rollsOf(discs, key);
    if (have >= most) return try std.fmt.allocPrint(a, "{s} is at its most, {d}{s}", .{
        try discform.labelOf(a, names, key),
        most,
        if (most < stat_most) ": it's also a main stat, which takes 2 off for each." else ".",
    });
    if (have >= base_rolls and addedOf(names, discs) >= added_most) return "All 28 added rolls are used. Take one off another substat first.";
    return null;
}

const Place = struct { disc: usize, sub: usize };

/// Where the next roll of `key` goes: the first disc whose own line of it has room, else a new line on the
/// first disc that has one free and doesn't have the stat, discs whose main stat it is only after the
/// others. So discs 1 to 3 fill first. Custom… lines are never added to.
fn placeFor(names: names_mod.Names, discs: *const Discs, key: u32) ?Place {
    for (discs, 0..) |disc, d| {
        for (disc.subs, 0..) |sub, s| {
            if (discform.listedId(sub.pick) == key and sub.rolls < discstats.max_rolls) return .{ .disc = d, .sub = s };
        }
    }
    for ([_]bool{ false, true }) |as_main| {
        next: for (discs, 0..) |disc, d| {
            if ((discform.mainKey(names, @intCast(d + 1), disc) == key) != as_main) continue;
            var free: ?usize = null;
            for (disc.subs, 0..) |sub, s| {
                if (discform.subKey(sub) == key) continue :next;
                if (free == null and sub.pick.len == 0) free = s;
            }
            if (free) |s| return .{ .disc = d, .sub = s };
        }
    }
    return null;
}

/// One more roll of `key` where `placeFor` says; false when there's no place. The most it can have is the
/// caller's to check (`whyNotMore`).
pub fn more(a: std.mem.Allocator, names: names_mod.Names, discs: *Discs, key: u32) !bool {
    const place = placeFor(names, discs, key) orelse return false;
    const sub = &discs[place.disc].subs[place.sub];
    if (sub.pick.len == 0) {
        sub.* = .{ .pick = try std.fmt.allocPrint(a, "{d}", .{key}), .rolls = 1 };
    } else sub.rolls += 1;
    return true;
}

/// One roll of `key` less, from the last disc that has it; its last roll frees the line. False when only
/// Custom… lines are left, or none.
pub fn less(discs: *Discs, key: u32) bool {
    var d: usize = discs.len;
    while (d > 0) {
        d -= 1;
        var s: usize = discs[d].subs.len;
        while (s > 0) {
            s -= 1;
            const sub = &discs[d].subs[s];
            if (discform.listedId(sub.pick) != key) continue;
            if (sub.rolls > 1) sub.rolls -= 1 else sub.* = .{};
            return true;
        }
    }
    return false;
}

/// A new set: 2 rolls on each of the ten, and nothing else chosen.
pub fn start(a: std.mem.Allocator, names: names_mod.Names) !Discs {
    var discs: Discs = @splat(.{});
    for (names.roll_order) |key| {
        for (0..base_rolls) |_| _ = try more(a, names, &discs, key);
    }
    return discs;
}

/// What to take off, or null: the first substat over its most, else the added rolls. A new main stat, a
/// substat picked on a disc or a loaded set can go over; adding a roll can't.
pub fn over(a: std.mem.Allocator, names: names_mod.Names, discs: *const Discs, standard: Standard) !?[]const u8 {
    if (!standard.on) return null;
    for (names.roll_order) |key| {
        const have = rollsOf(discs, key);
        const most = limitOf(names, discs, standard, key).?;
        if (have > most) return try std.fmt.allocPrint(a, "{s} has {d} rolls and the most is {d}. Take {d} off.", .{ try discform.labelOf(a, names, key), have, most, have - most });
    }
    const added = addedOf(names, discs);
    if (added > added_most) return try std.fmt.allocPrint(a, "{d} rolls are added and the most is {d}. Take {d} off.", .{ added, added_most, added - added_most });
    return null;
}

const testing = std.testing;

fn testNames(arena: std.mem.Allocator) !names_mod.Names {
    return names_mod.parse(arena, names_mod.built_in);
}

const Line = struct { u32, u32 };

/// A disc's lines in order, the (none) ones left out.
fn expectLines(disc: discform.Disc, want: []const Line) !void {
    var at: usize = 0;
    for (disc.subs) |sub| {
        const key = discform.subKey(sub) orelse continue;
        try testing.expect(at < want.len);
        try testing.expectEqual(want[at], Line{ key, sub.rolls });
        at += 1;
    }
    try testing.expectEqual(want.len, at);
}

fn expectText(want: []const u8, got: ?[]const u8) !void {
    try testing.expectEqualStrings(want, got orelse return error.TestNoText);
}

test "a new set has 2 rolls on every substat, first discs first" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try testNames(a);
    const discs = try start(a, names);
    try expectLines(discs[0], &.{ .{ 21103, 2 }, .{ 20103, 2 }, .{ 12102, 2 }, .{ 31203, 2 } });
    try expectLines(discs[1], &.{ .{ 11102, 2 }, .{ 13102, 2 }, .{ 11103, 2 }, .{ 13103, 2 } });
    // Flat ATK is disc 2's own main stat, so it goes on disc 3.
    try expectLines(discs[2], &.{ .{ 12103, 2 }, .{ 23203, 2 } });
    for (discs[3..]) |disc| try expectLines(disc, &.{});
    try testing.expectEqual(@as(u32, 20), totalOf(names, &discs));
    try testing.expectEqual(@as(u32, 0), addedOf(names, &discs));
    for (names.roll_order) |key| try testing.expectEqual(@as(u32, 2), rollsOf(&discs, key));
}

test "a roll goes on the first disc that has room" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try testNames(a);
    var discs = try start(a, names);
    for (0..12) |_| try testing.expect(try more(a, names, &discs, 21103));
    try expectLines(discs[0], &.{ .{ 21103, 6 }, .{ 20103, 2 }, .{ 12102, 2 }, .{ 31203, 2 } });
    // Disc 2 has no free line left.
    try expectLines(discs[1], &.{ .{ 11102, 2 }, .{ 13102, 2 }, .{ 11103, 2 }, .{ 13103, 2 } });
    try expectLines(discs[2], &.{ .{ 12103, 2 }, .{ 23203, 2 }, .{ 21103, 6 } });
    try expectLines(discs[3], &.{.{ 21103, 2 }});
    try expectText("Crit DMG is at its most, 14.", try whyNotMore(a, names, &discs, .{}, 21103));
    // Taken from the last disc that has it; its last roll frees the line.
    for (0..3) |_| try testing.expect(less(&discs, 21103));
    try expectLines(discs[3], &.{});
    try expectLines(discs[2], &.{ .{ 12103, 2 }, .{ 23203, 2 }, .{ 21103, 5 } });
    // The freed line is the next new one's.
    try testing.expect(less(&discs, 12103) and less(&discs, 12103));
    try testing.expect(try more(a, names, &discs, 20103)); // disc 1 has Crit Rate with room
    try expectLines(discs[0], &.{ .{ 21103, 6 }, .{ 20103, 3 }, .{ 12102, 2 }, .{ 31203, 2 } });
    try testing.expect(try more(a, names, &discs, 12103));
    try expectLines(discs[2], &.{ .{ 12103, 1 }, .{ 23203, 2 }, .{ 21103, 5 } });
}

test "a disc whose main stat it is comes last" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try testNames(a);
    // Flat ATK is disc 2's main stat: discs 1 and 3 to 6 take it first, disc 2 only then.
    var discs: Discs = @splat(.{});
    for (0..30) |_| try testing.expect(try more(a, names, &discs, 12103));
    try expectLines(discs[1], &.{});
    for ([_]usize{ 0, 2, 3, 4, 5 }) |i| try expectLines(discs[i], &.{.{ 12103, 6 }});
    try testing.expect(try more(a, names, &discs, 12103));
    try expectLines(discs[1], &.{.{ 12103, 1 }});
    // Six lines of 6 is all there is.
    for (0..5) |_| try testing.expect(try more(a, names, &discs, 12103));
    try testing.expect(!try more(a, names, &discs, 12103));
    // Taking: the last disc first.
    try testing.expect(less(&discs, 12103));
    try expectLines(discs[5], &.{.{ 12103, 5 }});
}

test "what a main stat takes off the limit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try testNames(a);
    const Case = struct { mains: [3][]const u8, standard: Standard, key: u32, limit: ?u32 };
    const cases = [_]Case{
        .{ .mains = .{ "", "", "" }, .standard = .{}, .key = 21103, .limit = 14 },
        .{ .mains = .{ "21103", "", "" }, .standard = .{}, .key = 21103, .limit = 12 },
        .{ .mains = .{ "11102", "11102", "" }, .standard = .{}, .key = 11102, .limit = 10 },
        .{ .mains = .{ "11102", "11102", "11102" }, .standard = .{}, .key = 11102, .limit = 8 },
        // The +2 gives 2 back, never above 14, and only with 2 effective substats.
        .{ .mains = .{ "21103", "", "" }, .standard = .{ .effective = 2, .plus = 21103 }, .key = 21103, .limit = 14 },
        .{ .mains = .{ "21103", "", "" }, .standard = .{ .effective = 3, .plus = 21103 }, .key = 21103, .limit = 12 },
        .{ .mains = .{ "21103", "", "" }, .standard = .{ .effective = 2, .plus = 20103 }, .key = 21103, .limit = 12 },
        .{ .mains = .{ "", "", "" }, .standard = .{ .effective = 2, .plus = 21103 }, .key = 21103, .limit = 14 },
        .{ .mains = .{ "11102", "11102", "11102" }, .standard = .{ .effective = 2, .plus = 11102 }, .key = 11102, .limit = 10 },
        // PEN Ratio isn't Flat PEN.
        .{ .mains = .{ "", "23103", "" }, .standard = .{}, .key = 23203, .limit = 14 },
        // Discs 1 to 3 don't count.
        .{ .mains = .{ "", "", "" }, .standard = .{}, .key = 12103, .limit = 14 },
        .{ .mains = .{ "21103", "", "" }, .standard = .{ .on = false }, .key = 21103, .limit = null },
    };
    for (cases) |case| {
        var discs: Discs = @splat(.{});
        for (case.mains, discs[3..]) |pick, *disc| disc.main.pick = pick;
        try testing.expectEqual(case.limit, limitOf(names, &discs, case.standard, case.key));
    }
    // A Custom… main stat with that ID counts as well.
    var custom: Discs = @splat(.{});
    custom[3].main = .{ .pick = discform.custom, .id = "21103", .value = "1200" };
    try testing.expectEqual(@as(?u32, 12), limitOf(names, &custom, .{}, 21103));

    var discs = try start(a, names);
    discs[3].main.pick = "21103";
    for (0..10) |_| _ = try more(a, names, &discs, 21103);
    try expectText("Crit DMG is at its most, 12: it's also a main stat, which takes 2 off for each.", try whyNotMore(a, names, &discs, .{}, 21103));
    try testing.expectEqual(null, try whyNotMore(a, names, &discs, .{ .effective = 2, .plus = 21103 }, 21103));
}

test "28 added rolls" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try testNames(a);
    var discs = try start(a, names);
    for (0..12) |_| _ = try more(a, names, &discs, 21103);
    for (0..12) |_| _ = try more(a, names, &discs, 20103);
    for (0..4) |_| _ = try more(a, names, &discs, 12102);
    try testing.expectEqual(@as(u32, 28), addedOf(names, &discs));
    try testing.expectEqual(@as(u32, 48), totalOf(names, &discs));
    try expectText("All 28 added rolls are used. Take one off another substat first.", try whyNotMore(a, names, &discs, .{}, 31203));
    try testing.expectEqual(null, try whyNotMore(a, names, &discs, .{ .on = false }, 31203));
    try testing.expectEqual(null, try over(a, names, &discs, .{}));
    // A stat below its 2 free rolls can still go back up.
    _ = less(&discs, 23203);
    try testing.expectEqual(null, try whyNotMore(a, names, &discs, .{}, 23203));
    // Over in a roundabout way.
    for (0..2) |_| _ = try more(a, names, &discs, 31203);
    try expectText("30 rolls are added and the most is 28. Take 2 off.", try over(a, names, &discs, .{}));
    discs[3].main.pick = "21103";
    try expectText("Crit DMG has 14 rolls and the most is 12. Take 2 off.", try over(a, names, &discs, .{}));
    try testing.expectEqual(null, try over(a, names, &discs, .{ .on = false }));
}

test "Custom… lines count, and are left alone" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try testNames(a);
    var discs: Discs = @splat(.{});
    discs[0].subs[0] = .{ .pick = discform.custom, .id = "21103", .value = "480", .rolls = 3 };
    discs[0].subs[1] = .{ .pick = discform.custom, .id = "777", .value = "5", .rolls = 4 };
    try testing.expectEqual(@as(u32, 3), rollsOf(&discs, 21103));
    try testing.expectEqual(@as(u32, 1), addedOf(names, &discs));
    // A stat outside the ten isn't in the total.
    try testing.expectEqual(@as(u32, 3), totalOf(names, &discs));
    // Disc 1 has the stat already.
    try testing.expect(try more(a, names, &discs, 21103));
    try expectLines(discs[1], &.{.{ 21103, 1 }});
    try testing.expect(less(&discs, 21103));
    // Only the Custom… line is left.
    try testing.expect(!less(&discs, 21103));
    try testing.expectEqual(@as(u32, 3), rollsOf(&discs, 21103));
}

test "a line of its own is only held by the limits" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try testNames(a);
    // Every line is taken, so the whole set has no room for one more, but a line that's there has.
    const full: discform.Disc = .{ .subs = .{ .{ .pick = "20103" }, .{ .pick = discform.custom, .id = "21103", .value = "480" }, .{ .pick = "31203" }, .{ .pick = "11102" } } };
    var discs: Discs = @splat(full);
    try expectText("No disc has a free line for it.", try whyNotMore(a, names, &discs, .{}, 21103));
    try testing.expectEqual(null, try atMost(a, names, &discs, .{}, 21103));
    for (&discs) |*disc| disc.subs[1].rolls = 3;
    try expectText("Crit DMG is at its most, 14.", try atMost(a, names, &discs, .{}, 21103));
    try testing.expectEqual(null, try atMost(a, names, &discs, .{ .on = false }, 21103));
}

test "no free line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try testNames(a);
    const full: discform.Disc = .{ .subs = .{ .{ .pick = "20103" }, .{ .pick = "12102" }, .{ .pick = "31203" }, .{ .pick = "11102" } } };
    var discs: Discs = @splat(full);
    try expectText("No disc has a free line for it.", try whyNotMore(a, names, &discs, .{ .on = false }, 21103));
    try expectText("No disc has a free line for it.", try whyNotMore(a, names, &discs, .{}, 21103));
    try testing.expect(!try more(a, names, &discs, 21103));
}

test "any set can be filled to 48" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try testNames(a);
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    var round = std.heap.ArenaAllocator.init(testing.allocator);
    defer round.deinit();
    for (0..400) |_| {
        _ = round.reset(.retain_capacity);
        const r = round.allocator();
        var discs = try start(r, names);
        for (discs[3..], 4..) |*disc, slot| {
            const mains = try discstats.mains(r, names, @intCast(slot));
            disc.main.pick = try std.fmt.allocPrint(r, "{d}", .{mains[random.uintLessThan(usize, mains.len)].id});
        }
        while (true) {
            var open: std.ArrayList(u32) = .empty;
            for (names.roll_order) |key| if (try whyNotMore(r, names, &discs, .{}, key) == null) try open.append(r, key);
            if (open.items.len == 0) break;
            try testing.expect(try more(r, names, &discs, open.items[random.uintLessThan(usize, open.items.len)]));
        }
        try testing.expectEqual(@as(u32, 28), addedOf(names, &discs));
        try testing.expectEqual(@as(u32, 48), totalOf(names, &discs));
        try testing.expectEqual(null, try over(r, names, &discs, .{}));
    }
}
