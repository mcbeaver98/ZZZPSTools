//! The window's disc form (gui-design spec 8): reads what the page sent for a disc and says
//! whether it is ready to send or why not yet. Shared by the Drive disc and Loadout screens.
//! No window code, no I/O.

const std = @import("std");
const ctl = @import("../ctl.zig");
const discstats = @import("../discstats.zig");
const names_mod = @import("../names.zig");

/// The pick that means the player types the stat ID and value.
pub const custom = "custom";

/// A drop-down's pick: "" for (none) or not chosen, "11103" for a listed stat, or `custom` with the two boxes' text.
pub const Stat = struct { pick: []const u8 = "", id: []const u8 = "", value: []const u8 = "" };
pub const Sub = struct { pick: []const u8 = "", id: []const u8 = "", value: []const u8 = "", rolls: u32 = 1 };
pub const Disc = struct { main: Stat = .{}, subs: [4]Sub = @splat(.{}) };
pub const One = struct { slot: u32 = 1, level: u32 = 15, disc: Disc = .{} };

/// What the page sent as a form; null gives the blank one. Any other shape (a wrong type, a key
/// the form doesn't have, too many substats) is error.NotUnderstood. Missing keys take their blank.
pub fn parse(comptime T: type, a: std.mem.Allocator, value: std.json.Value) !T {
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            var out: T = .{};
            const object = switch (value) {
                .null => return out,
                .object => |o| o,
                else => return error.NotUnderstood,
            };
            var it = object.iterator();
            while (it.next()) |entry| {
                const key = entry.key_ptr.*;
                var known = false;
                inline for (info.field_names) |name| {
                    if (std.mem.eql(u8, key, name)) {
                        known = true;
                        @field(out, name) = try parse(@FieldType(T, name), a, entry.value_ptr.*);
                    }
                }
                if (!known) return error.NotUnderstood;
            }
            return out;
        },
        .array => |info| {
            var out: T = undefined;
            const list = switch (value) {
                .array => |list| list.items,
                else => return error.NotUnderstood,
            };
            if (list.len > info.len) return error.NotUnderstood;
            for (&out, 0..) |*slot, i| slot.* = try parse(info.child, a, if (i < list.len) list[i] else .null);
            return out;
        },
        .optional => |info| return if (value == .null) null else try parse(info.child, a, value),
        .int => {
            if (value != .integer) return error.NotUnderstood;
            return std.math.cast(T, value.integer) orelse error.NotUnderstood;
        },
        .bool => return if (value == .bool) value.bool else error.NotUnderstood,
        .@"enum" => {
            if (value != .string) return error.NotUnderstood;
            return std.meta.stringToEnum(T, value.string) orelse error.NotUnderstood;
        },
        .pointer => {
            if (value != .string) return error.NotUnderstood;
            return try a.dupe(u8, value.string);
        },
        else => @compileError("discform.parse can't read " ++ @typeName(T)),
    }
}

/// One entry of a drop-down: `value` is what the page sends back, `label` what it shows.
pub const Option = struct { value: []const u8, label: []const u8 };

const custom_label = "Custom…";
const none_label = "(none)";

fn statOption(a: std.mem.Allocator, stat: names_mod.Stat) !Option {
    return .{ .value = try std.fmt.allocPrint(a, "{d}", .{stat.id}), .label = stat.name };
}

/// A main stat's drop-down: `blank` (when given) as the empty pick, the slot's stats, then Custom….
pub fn mainOptions(a: std.mem.Allocator, names: names_mod.Names, slot: u32, blank: ?[]const u8) ![]const Option {
    var out: std.ArrayList(Option) = .empty;
    if (blank) |label| try out.append(a, .{ .value = "", .label = label });
    for (try discstats.mains(a, names, slot)) |stat| try out.append(a, try statOption(a, stat));
    try out.append(a, .{ .value = custom, .label = custom_label });
    return out.items;
}

/// A substat's drop-down: (none), the stats that can be substats, then Custom….
pub fn subOptions(a: std.mem.Allocator, names: names_mod.Names) ![]const Option {
    var out: std.ArrayList(Option) = .empty;
    try out.append(a, .{ .value = "", .label = none_label });
    for (try discstats.subs(a, names)) |stat| try out.append(a, try statOption(a, stat));
    try out.append(a, .{ .value = custom, .label = custom_label });
    return out.items;
}

pub const Ready = struct { main: ctl.Property, substats: []const ctl.Property };

/// `ready` to send, or `why` not yet. `named`: the words name the disc (Loadout).
/// A pick no list offers, or rolls outside 1–6, is error.NotUnderstood.
pub const Checked = union(enum) { ready: Ready, why: []const u8 };

/// A Custom… stat's two boxes: digits only, spaces around allowed; ID 1-65535, value 0-4095.
fn customProperty(id: []const u8, value: []const u8) ?ctl.Property {
    const stat = number(id) orelse return null;
    const amount = number(value) orelse return null;
    if (stat < 1 or stat > std.math.maxInt(u16) or amount > discstats.max_custom_value) return null;
    return .{ .stat = stat, .value = amount };
}

fn number(text: []const u8) ?u32 {
    const trimmed = std.mem.trim(u8, text, " ");
    if (trimmed.len == 0) return null;
    for (trimmed) |c| if (c < '0' or c > '9') return null;
    return std.fmt.parseInt(u32, trimmed, 10) catch null;
}

/// A listed pick's ID: the pick is exactly digits, with no leading zero, as the lists write them.
pub fn listedId(pick: []const u8) ?u32 {
    if (pick.len == 0 or pick[0] == '0') return null;
    for (pick) |c| if (c < '0' or c > '9') return null;
    return std.fmt.parseInt(u32, pick, 10) catch null;
}

fn statById(list: []const names_mod.Stat, id: u32) ?names_mod.Stat {
    for (list) |stat| if (stat.id == id) return stat;
    return null;
}

/// What the form offers a substat: rolls from 1 to the most, and a pick that is (none), Custom…
/// or one of `listed`. Anything else is error.NotUnderstood, a (none) row's rolls included.
fn offered(listed: []const names_mod.Stat, sub: Sub) !void {
    if (sub.rolls < 1 or sub.rolls > discstats.max_rolls) return error.NotUnderstood;
    if (sub.pick.len == 0 or std.mem.eql(u8, sub.pick, custom)) return;
    _ = statById(listed, listedId(sub.pick) orelse return error.NotUnderstood) orelse return error.NotUnderstood;
}

pub fn check(a: std.mem.Allocator, names: names_mod.Names, slot: u32, disc: Disc, named: bool) !Checked {
    if (slot < 1 or slot > 6) return error.NotUnderstood;
    // Every pick is checked before any "not yet" is said, so a refusal is never hidden by one.
    var why: ?[]const u8 = null;
    const custom_why = if (named)
        try std.fmt.allocPrint(a, "Disc {d}'s Custom… needs a stat ID from 1 to {d} and a value from 0 to {d}.", .{ slot, std.math.maxInt(u16), discstats.max_custom_value })
    else
        try std.fmt.allocPrint(a, "Custom… needs a stat ID from 1 to {d} and a value from 0 to {d}.", .{ std.math.maxInt(u16), discstats.max_custom_value });

    var main: ?ctl.Property = null;
    if (disc.main.pick.len == 0) {
        if (discstats.fixedMain(names, slot)) |stat| {
            main = .{ .stat = stat.id, .value = stat.main_value.? };
        } else {
            why = try std.fmt.allocPrint(a, "Choose disc {d}'s main stat first.", .{slot});
        }
    } else if (std.mem.eql(u8, disc.main.pick, custom)) {
        main = customProperty(disc.main.id, disc.main.value);
        if (main == null) why = custom_why;
    } else {
        const stat = statById(try discstats.mains(a, names, slot), listedId(disc.main.pick) orelse return error.NotUnderstood) orelse
            return error.NotUnderstood;
        main = .{ .stat = stat.id, .value = stat.main_value.? };
    }

    const listed = try discstats.subs(a, names);
    var substats: std.ArrayList(ctl.Property) = .empty;
    for (disc.subs) |sub| {
        try offered(listed, sub);
        if (sub.pick.len == 0) continue;
        if (std.mem.eql(u8, sub.pick, custom)) {
            if (customProperty(sub.id, sub.value)) |property| {
                var one = property;
                one.amount = sub.rolls;
                try substats.append(a, one);
            } else if (why == null) why = custom_why;
        } else {
            const stat = statById(listed, listedId(sub.pick) orelse return error.NotUnderstood) orelse return error.NotUnderstood;
            try substats.append(a, .{ .stat = stat.id, .value = stat.sub_value.?, .amount = sub.rolls });
        }
    }
    if (why) |text| return .{ .why = text };
    return .{ .ready = .{ .main = main.?, .substats = substats.items } };
}

pub const Count = struct { label: []const u8, count: u32 };

const Tally = struct { key: u32, count: u32 };

/// Disc `slot`'s main stat with its value, or null while none is chosen or a Custom… one isn't finished.
pub fn mainOf(names: names_mod.Names, slot: u32, disc: Disc) ?ctl.Property {
    if (std.mem.eql(u8, disc.main.pick, custom)) return customProperty(disc.main.id, disc.main.value);
    const stat = if (disc.main.pick.len == 0) discstats.fixedMain(names, slot) else statById(names.stats, listedId(disc.main.pick) orelse return null);
    const found = stat orelse return null;
    return .{ .stat = found.id, .value = found.main_value orelse return null };
}

/// A substat with its value and rolls, or null for (none) or a Custom… one that isn't finished.
pub fn subOf(names: names_mod.Names, sub: Sub) ?ctl.Property {
    var property = if (std.mem.eql(u8, sub.pick, custom)) customProperty(sub.id, sub.value) orelse return null else blk: {
        const stat = statById(names.stats, listedId(sub.pick) orelse return null) orelse return null;
        break :blk ctl.Property{ .stat = stat.id, .value = stat.sub_value orelse return null };
    };
    property.amount = sub.rolls;
    return property;
}

/// The stat a substat counts under, or null when it has none yet. A custom one counts by the ID alone.
pub fn subKey(sub: Sub) ?u32 {
    return pickKey(sub.pick, sub.id);
}

/// The stat slot `slot`'s main stat is: the one picked, a custom one's by the ID alone, or the one a
/// slot of 1 to 3 always has. Null when none is chosen yet.
pub fn mainKey(names: names_mod.Names, slot: u32, disc: Disc) ?u32 {
    if (disc.main.pick.len == 0) return if (discstats.fixedMain(names, slot)) |stat| stat.id else null;
    return pickKey(disc.main.pick, disc.main.id);
}

fn pickKey(pick: []const u8, custom_id: []const u8) ?u32 {
    if (!std.mem.eql(u8, pick, custom)) return listedId(pick);
    const id = number(custom_id) orelse return null;
    return if (id >= 1 and id <= std.math.maxInt(u16)) id else null;
}

fn tally(a: std.mem.Allocator, names: names_mod.Names, discs: []const Disc) ![]Tally {
    const listed = try discstats.subs(a, names);
    var out: std.ArrayList(Tally) = .empty;
    for (discs) |disc| {
        for (disc.subs) |sub| {
            try offered(listed, sub);
            const key = subKey(sub) orelse continue;
            for (out.items) |*entry| {
                if (entry.key == key) {
                    entry.count += sub.rolls;
                    break;
                }
            } else try out.append(a, .{ .key = key, .count = sub.rolls });
        }
    }
    return out.items;
}

/// A stat's name, or "Stat 777".
pub fn labelOf(a: std.mem.Allocator, names: names_mod.Names, key: u32) ![]const u8 {
    for (names.stats) |stat| if (stat.id == key) return stat.name;
    return std.fmt.allocPrint(a, "Stat {d}", .{key});
}

/// The substats' rolls added up per stat, in the order they first appear. A pick or rolls the
/// form doesn't offer is error.NotUnderstood, as in `check`.
pub fn rolls(a: std.mem.Allocator, names: names_mod.Names, discs: []const Disc) ![]const Count {
    var out: std.ArrayList(Count) = .empty;
    for (try tally(a, names, discs)) |entry| try out.append(a, .{ .label = try labelOf(a, names, entry.key), .count = entry.count });
    return out.items;
}

fn testNames(arena: std.mem.Allocator) !names_mod.Names {
    return names_mod.parse(arena, names_mod.built_in);
}

fn expectWhy(want: []const u8, got: Checked) !void {
    switch (got) {
        .why => |text| try std.testing.expectEqualStrings(want, text),
        .ready => return error.TestUnexpectedResult,
    }
}

/// A disc for slot 4 (Crit Rate) or slot 2 (its fixed main) with a Custom… first substat.
fn customSub(slot: u32, id: []const u8, value: []const u8) Disc {
    var disc: Disc = .{ .main = .{ .pick = if (slot == 4) "20103" else "" } };
    disc.subs[0] = .{ .pick = custom, .id = id, .value = value };
    return disc;
}

test "a disc ready to send" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try testNames(a);
    var disc: Disc = .{ .main = .{ .pick = "20103" } };
    disc.subs[1] = .{ .pick = "21103", .rolls = 2 };
    disc.subs[2] = .{ .pick = custom, .id = " 777 ", .value = " 5 ", .rolls = 6 };
    const result = try check(a, names, 4, disc, false);
    const ready = result.ready;
    try std.testing.expectEqual(ctl.Property{ .stat = 20103, .value = 600, .amount = 0 }, ready.main);
    try std.testing.expectEqual(@as(usize, 2), ready.substats.len);
    try std.testing.expectEqual(ctl.Property{ .stat = 21103, .value = 480, .amount = 2 }, ready.substats[0]);
    try std.testing.expectEqual(ctl.Property{ .stat = 777, .value = 5, .amount = 6 }, ready.substats[1]);
}

test "what a Custom… stat takes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try testNames(a);
    const plain = "Custom… needs a stat ID from 1 to 65535 and a value from 0 to 4095.";
    const bad_ids = [_][]const u8{ "", "0", "65536", "-1", "+5", "1_0", "abc" };
    for (bad_ids) |id| {
        try expectWhy(plain, try check(a, names, 4, customSub(4, id, "5"), false));
        try expectWhy("Disc 2's " ++ plain, try check(a, names, 2, customSub(2, id, "5"), true));
    }
    const bad_values = [_][]const u8{ "", "4096", "-1", "x" };
    for (bad_values) |value| try expectWhy(plain, try check(a, names, 4, customSub(4, "5", value), false));
    try std.testing.expect((try check(a, names, 4, customSub(4, "65535", "0"), false)) == .ready);
    try std.testing.expect((try check(a, names, 4, customSub(4, "1", "4095"), false)) == .ready);
    // A custom main stat is held to the same rule.
    var main_custom: Disc = .{ .main = .{ .pick = custom, .id = "0", .value = "1" } };
    try expectWhy(plain, try check(a, names, 4, main_custom, false));
    main_custom.main.id = "9";
    try std.testing.expect((try check(a, names, 4, main_custom, false)) == .ready);
}

test "a main stat not chosen yet" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try testNames(a);
    try expectWhy("Choose disc 5's main stat first.", try check(a, names, 5, .{}, false));
    const fixed = (try check(a, names, 2, .{}, false)).ready;
    try std.testing.expectEqual(ctl.Property{ .stat = 12103, .value = 79, .amount = 0 }, fixed.main);
}

test "a pick no list offers is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try testNames(a);
    try std.testing.expectError(error.NotUnderstood, check(a, names, 1, .{ .main = .{ .pick = "21103" } }, false));
    try std.testing.expectError(error.NotUnderstood, check(a, names, 4, .{ .main = .{ .pick = "11103x" } }, false));
    // The lists write no leading zero, so "020103" is no pick either.
    try std.testing.expectError(error.NotUnderstood, check(a, names, 4, .{ .main = .{ .pick = "020103" } }, false));
    try std.testing.expectEqual(@as(?u32, null), listedId("011103"));
    try std.testing.expectEqual(@as(?u32, 11103), listedId("11103"));
    var disc: Disc = .{ .main = .{ .pick = "20103" } };
    disc.subs[0] = .{ .pick = "30502" };
    try std.testing.expectError(error.NotUnderstood, check(a, names, 4, disc, false));
    disc.subs[0] = .{ .pick = "21103", .rolls = 0 };
    try std.testing.expectError(error.NotUnderstood, check(a, names, 4, disc, false));
    disc.subs[0].rolls = 7;
    try std.testing.expectError(error.NotUnderstood, check(a, names, 4, disc, false));
    // A refusal wins over a "not yet".
    var mixed: Disc = .{};
    mixed.subs[0] = .{ .pick = "30502" };
    try std.testing.expectError(error.NotUnderstood, check(a, names, 5, mixed, false));

    const extra = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"main\":{\"pick\":\"\"},\"colour\":1}", .{});
    try std.testing.expectError(error.NotUnderstood, parse(Disc, a, extra));
    const five = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"subs\":[{},{},{},{},{}]}", .{});
    try std.testing.expectError(error.NotUnderstood, parse(Disc, a, five));
    const wrong = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"slot\":\"4\"}", .{});
    try std.testing.expectError(error.NotUnderstood, parse(One, a, wrong));
    try std.testing.expectError(error.NotUnderstood, parse(One, a, .{ .integer = 3 }));
}

test "the form parses from what the page sent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const blank = try parse(One, a, .null);
    try std.testing.expectEqual(@as(u32, 1), blank.slot);
    try std.testing.expectEqual(@as(u32, 15), blank.level);
    const sent = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"slot":4,"level":10,"disc":{"main":{"pick":"20103"},"subs":[{"pick":"custom","id":"7","value":"8","rolls":3}]}}
    , .{});
    const one = try parse(One, a, sent);
    try std.testing.expectEqual(@as(u32, 4), one.slot);
    try std.testing.expectEqual(@as(u32, 10), one.level);
    try std.testing.expectEqualStrings("20103", one.disc.main.pick);
    try std.testing.expectEqualStrings(custom, one.disc.subs[0].pick);
    try std.testing.expectEqual(@as(u32, 3), one.disc.subs[0].rolls);
    try std.testing.expectEqualStrings("", one.disc.subs[1].pick);
}

test "the drop-down options" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try testNames(a);
    const main = try mainOptions(a, names, 4, "(choose a main stat)");
    try std.testing.expectEqualStrings("", main[0].value);
    try std.testing.expectEqualStrings("(choose a main stat)", main[0].label);
    try std.testing.expectEqualStrings(custom, main[main.len - 1].value);
    try std.testing.expectEqualStrings("Custom…", main[main.len - 1].label);
    try std.testing.expectEqual(@as(usize, 1 + 6 + 1), main.len);
    const no_blank = try mainOptions(a, names, 1, null);
    try std.testing.expectEqualStrings("11103", no_blank[0].value);
    try std.testing.expectEqualStrings("Flat HP", no_blank[0].label);
    const sub = try subOptions(a, names);
    try std.testing.expectEqualStrings("(none)", sub[0].label);
    try std.testing.expectEqualStrings("", sub[0].value);
    try std.testing.expectEqualStrings(custom, sub[sub.len - 1].value);
}

test "rolls per substat" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try testNames(a);

    var one: Disc = .{ .main = .{ .pick = "21103" } };
    one.subs[0] = .{ .pick = "21103", .rolls = 3 };
    one.subs[1] = .{ .pick = "12102", .rolls = 1 };
    one.subs[2] = .{ .pick = "21103", .rolls = 2 };
    const per = try rolls(a, names, &.{one});
    try std.testing.expectEqual(@as(usize, 2), per.len);
    try std.testing.expectEqualStrings("Crit DMG", per[0].label);
    try std.testing.expectEqual(@as(u32, 5), per[0].count);
    try std.testing.expectEqualStrings("ATK%", per[1].label);
    try std.testing.expectEqual(@as(u32, 1), per[1].count);

    // A Custom… one counts by its ID, and one without an ID yet not at all.
    var typed: Disc = .{};
    typed.subs[0] = .{ .pick = custom, .id = "777", .value = "1", .rolls = 4 };
    typed.subs[1] = .{ .pick = custom, .id = "abc", .value = "1", .rolls = 6 };
    typed.subs[2] = .{ .pick = custom, .id = "21103", .value = "1", .rolls = 1 };
    const own = try rolls(a, names, &.{ one, typed });
    try std.testing.expectEqual(@as(usize, 3), own.len);
    try std.testing.expectEqual(@as(u32, 6), own[0].count);
    try std.testing.expectEqualStrings("Stat 777", own[2].label);
    try std.testing.expectEqual(@as(u32, 4), own[2].count);
}

test "the rolls refuse what the form doesn't offer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try testNames(a);
    for ([_]u32{ 0, 7, 4294967295 }) |bad| {
        var disc: Disc = .{};
        disc.subs[0] = .{ .pick = "21103", .rolls = bad };
        try std.testing.expectError(error.NotUnderstood, rolls(a, names, &.{disc}));
        // On a (none) row too.
        var none: Disc = .{};
        none.subs[1].rolls = bad;
        try std.testing.expectError(error.NotUnderstood, rolls(a, names, &.{none}));
    }
    var unlisted: Disc = .{};
    unlisted.subs[0] = .{ .pick = "30502" };
    try std.testing.expectError(error.NotUnderstood, rolls(a, names, &.{unlisted}));
    unlisted.subs[0].pick = "21103x";
    try std.testing.expectError(error.NotUnderstood, rolls(a, names, &.{unlisted}));
    unlisted.subs[0].pick = "021103";
    try std.testing.expectError(error.NotUnderstood, rolls(a, names, &.{unlisted}));
}

test "the stat a disc's main stat is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const names = try testNames(arena.allocator());
    const cases = [_]struct { u32, Stat, ?u32 }{
        // Discs 1 to 3 have one each; 4 to 6 have none until it's picked.
        .{ 1, .{}, 11103 },
        .{ 2, .{}, 12103 },
        .{ 3, .{}, 13103 },
        .{ 4, .{}, null },
        .{ 4, .{ .pick = "20103" }, 20103 },
        .{ 1, .{ .pick = custom, .id = " 777 ", .value = "5" }, 777 },
        .{ 6, .{ .pick = custom, .id = "21103" }, 21103 },
        .{ 6, .{ .pick = custom, .id = "65536" }, null },
        .{ 6, .{ .pick = custom, .id = "abc" }, null },
    };
    for (cases) |case| try std.testing.expectEqual(case[2], mainKey(names, case[0], .{ .main = case[1] }));
}

test "a slot outside 1 to 6 is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try testNames(a);
    try std.testing.expectError(error.NotUnderstood, check(a, names, 0, .{}, false));
    try std.testing.expectError(error.NotUnderstood, check(a, names, 7, .{}, true));
}

test "a form's switches, words and lists of numbers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Small = struct { on: bool = true, kind: enum { one, other } = .one, own: [3]?u32 = @splat(null) };
    const of = struct {
        fn f(allocator: std.mem.Allocator, text: []const u8) !Small {
            return parse(Small, allocator, try std.json.parseFromSliceLeaky(std.json.Value, allocator, text, .{}));
        }
    }.f;
    try std.testing.expectEqual(Small{ .on = false, .kind = .other, .own = .{ 343, null, null } }, try of(a, "{\"on\":false,\"kind\":\"other\",\"own\":[343]}"));
    try std.testing.expectEqual(Small{ .own = .{ null, null, 328 } }, try of(a, "{\"own\":[null,null,328]}"));
    try std.testing.expectEqual(Small{}, try of(a, "{}"));
    for ([_][]const u8{ "{\"on\":1}", "{\"on\":\"true\"}", "{\"kind\":\"third\"}", "{\"kind\":0}", "{\"own\":[1,2,3,4]}", "{\"own\":{}}" }) |text| {
        try std.testing.expectError(error.NotUnderstood, of(a, text));
    }
}
