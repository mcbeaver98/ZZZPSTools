//! The Drive disc and Discset menus (spec sections 8.4 and 8.5). The stat table (which stats
//! each slot's main stat can be, and the values sent) comes from `names.json`.

const std = @import("std");
const ctl = @import("ctl.zig");
const names_mod = @import("names.zig");
const discstats = @import("discstats.zig");
const pick = @import("pick.zig");
const session_mod = @import("session.zig");
const Session = session_mod.Session;

/// A disc's stats, ready to send, and the main stat's name for menus.
const Disc = struct {
    main: ctl.Property,
    main_name: []const u8,
    substats: []const ctl.Property,
};

/// One disc: set, slot, level, main stat and substats.
pub fn single(session: *Session) !void {
    const ctx = session.ctx;
    const set = try pick.item(ctx.events, ctx.allocator, "Disc set", session.lists.disc_sets, false) orelse return;
    const uid = try session.player() orelse return;
    const slot = try pick.number(ctx.events, ctx.allocator, "Slot", 1, 1, 6);
    const level = try pick.number(ctx.events, ctx.allocator, "Level", 15, 0, discstats.max_level);
    const main = try mainStat(session, slot, null);
    const substats = try askSubstats(session, null);
    _ = try session.send(try ctl.createEquip(ctx.allocator, uid, ctl.discId(set, slot), level, main.property, substats), uid);
}

/// Six discs: a 4-piece and a 2-piece set, one level, main stats for discs 4-6 (1-3 are
/// fixed), and each disc's substats. Then they're created one at a time, or all six.
pub fn discset(session: *Session) !void {
    const ctx = session.ctx;
    const four = try pick.item(ctx.events, ctx.allocator, "4-piece set (discs 1-4)", session.lists.disc_sets, false) orelse return;
    const two = try pick.item(ctx.events, ctx.allocator, "2-piece set (discs 5-6)", session.lists.disc_sets, false) orelse return;
    const sets = [2]u32{ four, two };
    const uid = try session.player() orelse return;
    const level = try pick.number(ctx.events, ctx.allocator, "Level for all six discs", 15, 0, discstats.max_level);

    var gear: [6]Disc = undefined;
    for (&gear, 1..) |*disc, slot_number| {
        const slot: u32 = @intCast(slot_number);
        const main = (if (slot <= 3) fixed(ctx.names, slot) else null) orelse try mainStat(session, slot, slot);
        const substats = if (slot > 1 and try ctx.events.prompter.yesNo(
            try std.fmt.allocPrint(ctx.allocator, "Disc {d}: same substats as disc {d}?", .{ slot, slot - 1 }),
            true,
        )) gear[slot - 2].substats else try askSubstats(session, slot);
        disc.* = .{ .main = main.property, .main_name = main.name, .substats = substats };
    }

    var labels: [8][]const u8 = undefined;
    labels[0] = "All six discs";
    for (gear, 1..) |disc, slot| {
        const set = discstats.setFor(sets, @intCast(slot));
        labels[slot] = try std.fmt.allocPrint(ctx.allocator, "Disc {d}: {s}, {s}", .{ slot, try session_mod.labelOf(ctx.allocator, session.lists.disc_sets, set), disc.main_name });
    }
    labels[7] = "Done";
    while (true) {
        const picked = try ctx.events.prompter.choose("Create which?", &labels, 0);
        if (picked == 7) return;
        for (gear, 1..) |disc, slot| {
            if (picked != 0 and picked != slot) continue;
            const id = ctl.discId(discstats.setFor(sets, @intCast(slot)), @intCast(slot));
            _ = try session.send(try ctl.createEquip(ctx.allocator, uid, id, level, disc.main, disc.substats), uid);
        }
        if (picked == 0) return;
    }
}

const Main = struct { property: ctl.Property, name: []const u8 };

/// The one main stat names.json gives slot `slot` (1-3), or null if it doesn't give exactly one.
fn fixed(names: names_mod.Names, slot: u32) ?Main {
    const stat = discstats.fixedMain(names, slot) orelse return null;
    return .{ .property = .{ .stat = stat.id, .value = stat.main_value.? }, .name = stat.name };
}

/// Asks for slot `slot`'s main stat, from the stats names.json allows there, or Custom….
/// `disc` names the disc in the question, in a discset.
fn mainStat(session: *Session, slot: u32, disc: ?u32) !Main {
    const ctx = session.ctx;
    const options = try discstats.mains(ctx.allocator, ctx.names, slot);
    const labels = try ctx.allocator.alloc([]const u8, options.len + 1);
    for (options, labels[0..options.len]) |stat, *text| text.* = stat.name;
    labels[options.len] = "Custom…";
    const question = if (disc) |number| try std.fmt.allocPrint(ctx.allocator, "Disc {d}: main stat", .{number}) else "Main stat";
    const index = try ctx.events.prompter.choose(question, labels, 0);
    if (index < options.len) {
        const stat = options[index];
        return .{ .property = .{ .stat = stat.id, .value = stat.main_value.? }, .name = stat.name };
    }
    const custom = try customStat(session);
    return .{ .property = custom, .name = try std.fmt.allocPrint(ctx.allocator, "stat {d}", .{custom.stat}) };
}

/// Up to 4 substats, each (none), a stat names.json gives a substat value, or Custom…, with
/// an Amount of 1 to `discstats.max_rolls`. Asking stops at the first (none). A substat may repeat the main stat.
fn askSubstats(session: *Session, disc: ?u32) ![]const ctl.Property {
    const ctx = session.ctx;
    const options = try discstats.subs(ctx.allocator, ctx.names);
    const labels = try ctx.allocator.alloc([]const u8, options.len + 2);
    labels[0] = "(none)";
    for (options, labels[1 .. options.len + 1]) |stat, *text| text.* = stat.name;
    labels[options.len + 1] = "Custom…";

    var substats: std.ArrayList(ctl.Property) = .empty;
    for (1..5) |number| {
        const question = if (disc) |which|
            try std.fmt.allocPrint(ctx.allocator, "Disc {d}: substat {d}", .{ which, number })
        else
            try std.fmt.allocPrint(ctx.allocator, "Substat {d}", .{number});
        const index = try ctx.events.prompter.choose(question, labels, 0);
        if (index == 0) break;
        var property = if (index <= options.len)
            ctl.Property{ .stat = options[index - 1].id, .value = options[index - 1].sub_value.? }
        else
            try customStat(session);
        // 1-6 rolls: the game shows a substat with 0, or 7 or more, as 0 (spec section 8.4).
        property.amount = try pick.number(ctx.events, ctx.allocator, "Amount", 1, 1, discstats.max_rolls);
        try substats.append(ctx.allocator, property);
    }
    return substats.items;
}

/// A stat ID and value typed in. The command format holds values up to 4095.
fn customStat(session: *Session) !ctl.Property {
    const ctx = session.ctx;
    const stat = try pick.number(ctx.events, ctx.allocator, "Stat ID", null, 1, std.math.maxInt(u16));
    const value = try pick.number(ctx.events, ctx.allocator, "Value", null, 0, discstats.max_custom_value);
    return .{ .stat = stat, .value = value };
}

const Bench = session_mod.Bench;
const Recorder = @import("events.zig").Recorder;

test "one disc with a custom main stat, then a listed substat and a custom one; Amounts are 1-6" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const bench = try Bench.init(allocator, &.{1});
    defer bench.deinit();
    var recorder: Recorder = .init(allocator, &.{
        .{ .text = "astral" }, .{ .text = "4" }, .{ .text = "15" }, // set, slot, level
        .{ .choose = 6 }, .{ .text = "12345" }, .{ .text = "100" }, // main stat: Custom…
        .{ .choose = 9 }, .{ .text = "2" }, // substat 1: Crit DMG, Amount 2
        // substat 2: Custom…; Amounts 0 and 7 are refused (the game shows either as 0), 6 is taken
        .{ .choose = 11 }, .{ .text = "777" }, .{ .text = "5" }, .{ .text = "0" }, .{ .text = "7" }, .{ .text = "6" },
        .{ .choose = 0 }, // substat 3: (none) ends the substats
    });
    var session = try bench.session(&recorder);
    try single(&session);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Amount, 1-6 [1]"));
    try std.testing.expect(recorder.saw("warning: Enter a number from 1 to 6."));
    try std.testing.expectEqualStrings("create-equip 666 32844 15 5 12345 100 0 21103 480 2 777 5 6", try bench.commands());
}

test "a discset copies substats when asked, and creates all six" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const bench = try Bench.init(allocator, &.{1});
    defer bench.deinit();
    var recorder: Recorder = .init(allocator, &.{
        .{ .text = "328" }, .{ .text = "2" }, // the 4-piece set by ID, the 2-piece set by its number in the list
        .{ .text = "15" }, // level
        .{ .choose = 9 }, .{ .text = "1" }, .{ .choose = 0 }, // disc 1: Crit DMG, then (none)
        .{ .yes_no = true }, // disc 2: same substats
        .{ .yes_no = true }, // disc 3
        .{ .choose = 5 }, .{ .yes_no = true }, // disc 4: Crit Rate, same substats
        .{ .choose = 4 }, .{ .yes_no = false }, .{ .choose = 0 }, // disc 5: Physical DMG Bonus, no substats
        .{ .choose = 3 }, .{ .yes_no = true }, // disc 6: Energy Regen, same as disc 5
        .{ .choose = 0 }, // create all six
    });
    var session = try bench.session(&recorder);
    try discset(&session);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("4-piece set (discs 1-4): number, ID or part of a name"));
    try std.testing.expect(recorder.asked("2-piece set (discs 5-6): number, ID or part of a name"));
    try std.testing.expect(!recorder.asked("Set C"));
    try std.testing.expectEqualStrings(
        \\create-equip 666 32841 15 5 11103 550 0 21103 480 1
        \\create-equip 666 32842 15 5 12103 79 0 21103 480 1
        \\create-equip 666 32843 15 5 13103 46 0 21103 480 1
        \\create-equip 666 32844 15 5 20103 600 0 21103 480 1
        \\create-equip 666 31745 15 5 31503 750 0
        \\create-equip 666 31746 15 5 30502 1500 0
    , try bench.commands());
}

test "a discset can create one disc at a time" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const bench = try Bench.init(allocator, &.{1});
    defer bench.deinit();
    var recorder: Recorder = .init(allocator, &.{
        .{ .text = "2" }, .{ .text = "328" }, // the 4-piece and 2-piece sets
        .{ .text = "10" },
        .{ .choose = 0 }, // disc 1: no substats
        .{ .yes_no = true }, .{ .yes_no = true },
        .{ .choose = 0 }, .{ .yes_no = true }, // disc 4: HP%
        .{ .choose = 1 }, .{ .yes_no = true }, // disc 5: ATK%
        .{ .choose = 2 }, .{ .yes_no = true }, // disc 6: DEF%
        .{ .choose = 3 }, .{ .choose = 6 }, .{ .choose = 7 }, // disc 3, disc 6, Done
    });
    var session = try bench.session(&recorder);
    try discset(&session);
    try std.testing.expect(recorder.finished());
    try std.testing.expectEqualStrings(
        \\create-equip 666 31743 10 5 13103 46 0
        \\create-equip 666 32846 10 5 13102 1200 0
    , try bench.commands());
}

test "pressing Enter at the first set question goes back with nothing created" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const bench = try Bench.init(allocator, &.{1});
    defer bench.deinit();
    var recorder: Recorder = .init(allocator, &.{.{ .text = "" }});
    var session = try bench.session(&recorder);
    try discset(&session);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!recorder.asked("2-piece set"));
    try std.testing.expectEqualStrings("", try bench.commands());
}
