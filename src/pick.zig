//! Questions ctl's menus ask: one item from a long list, and a number in a range.

const std = @import("std");
const items = @import("items.zig");
const Events = @import("events.zig").Events;

/// Shows `choices` numbered, in columns, then asks for one: by its number in the list, its
/// ID, or part of its name. Returns its ID, or null when the answer is `back` (the default).
/// With `any_id`, or when nothing is listed (a table the server version doesn't have), a
/// number that is neither is taken as a typed ID, for the server to check; otherwise it's
/// asked again.
pub fn item(events: Events, allocator: std.mem.Allocator, what: []const u8, choices: []const items.Item, any_id: bool) !?u32 {
    if (choices.len != 0) {
        sayLines(events, try columns(allocator, choices, null));
    } else if (!any_id) {
        events.say(.info, "This server version's data has no list here, so type an ID instead.", .{});
    }
    const label = try std.fmt.allocPrint(allocator, "{s}: number, ID or part of a name", .{what});
    while (true) {
        const answer = std.mem.trim(u8, try events.prompter.text(label, "back"), " \t");
        if (answer.len == 0 or std.ascii.eqlIgnoreCase(answer, "back")) return null;
        if (std.fmt.parseInt(u32, answer, 10)) |typed| {
            if (typed >= 1 and typed <= choices.len) return choices[typed - 1].id;
            for (choices) |choice| if (choice.id == typed) return choice.id;
            if (any_id or choices.len == 0) return typed;
            events.say(.warning, "{d} isn't one of the numbers or IDs listed.", .{typed});
            continue;
        } else |_| {}
        var matches: std.ArrayList(usize) = .empty;
        var exact: std.ArrayList(usize) = .empty;
        for (choices, 0..) |choice, index| {
            if (std.ascii.findIgnoreCase(choice.label, answer) == null) continue;
            try matches.append(allocator, index);
            if (std.ascii.eqlIgnoreCase(nameOf(choice.label), answer) or std.ascii.eqlIgnoreCase(choice.label, answer)) try exact.append(allocator, index);
        }
        // A whole name wins over names it's only part of: "anby" is Anby, not "Soldier 0 - Anby".
        if (exact.items.len == 1) return choices[exact.items[0]].id;
        switch (matches.items.len) {
            0 => events.say(.warning, "Nothing listed matches \"{s}\".", .{answer}),
            1 => return choices[matches.items[0]].id,
            else => {
                events.say(.info, "Several match. Type one's number:", .{});
                sayLines(events, try columns(allocator, choices, matches.items));
            },
        }
    }
}

/// An item's name without the ID after it: `Anby` for `Anby (1011)`, `newcomer` for
/// `newcomer (ID 1991)`.
fn nameOf(label: []const u8) []const u8 {
    if (!std.mem.endsWith(u8, label, ")")) return label;
    const open = std.mem.lastIndexOf(u8, label, " (") orelse return label;
    return label[0..open];
}

/// Shows `text` a line at a time, because one message holds at most 4 KiB.
fn sayLines(events: Events, text: []const u8) void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| events.say(.info, "{s}", .{line});
}

/// `choices` (or only those at `only`), each as `<its number>. <label>`, in as many columns
/// as fit in 100 characters, reading down each column.
fn columns(allocator: std.mem.Allocator, choices: []const items.Item, only: ?[]const usize) ![]const u8 {
    var cells: std.ArrayList([]const u8) = .empty;
    var width: usize = 0;
    for (choices, 0..) |choice, index| {
        if (only) |wanted| if (std.mem.indexOfScalar(usize, wanted, index) == null) continue;
        const cell = try std.fmt.allocPrint(allocator, "{d:>4}. {s}", .{ index + 1, choice.label });
        width = @max(width, cell.len);
        try cells.append(allocator, cell);
    }
    const per_row = @max(1, 100 / (width + 2));
    const rows = (cells.items.len + per_row - 1) / per_row;
    var out: std.Io.Writer.Allocating = .init(allocator);
    for (0..rows) |row| {
        if (row != 0) try out.writer.writeByte('\n');
        var column: usize = 0;
        while (row + column * rows < cells.items.len) : (column += 1) {
            const cell = cells.items[row + column * rows];
            try out.writer.writeAll(cell);
            if (row + (column + 1) * rows < cells.items.len) try out.writer.splatByteAll(' ', width + 2 - cell.len);
        }
    }
    return out.written();
}

/// Asks for a whole number from `min` to `max`, offering `default` if there is one, until
/// one is given.
pub fn number(events: Events, allocator: std.mem.Allocator, what: []const u8, default: ?u32, min: u32, max: u32) !u32 {
    const label = try std.fmt.allocPrint(allocator, "{s}, {d}-{d}", .{ what, min, max });
    const offered = if (default) |value| try std.fmt.allocPrint(allocator, "{d}", .{value}) else null;
    while (true) {
        const answer = std.mem.trim(u8, try events.prompter.text(label, offered), " \t");
        if (std.fmt.parseInt(u32, answer, 10)) |value| {
            if (value >= min and value <= max) return value;
        } else |_| {}
        events.say(.warning, "Enter a number from {d} to {d}.", .{ min, max });
    }
}

const Recorder = @import("events.zig").Recorder;

const sample: []const items.Item = &.{
    .{ .id = 1011, .label = "Anby (1011)" },
    .{ .id = 1091, .label = "Miyabi (1091)" },
    .{ .id = 1381, .label = "Soldier 0 - Anby (1381)" },
};

test "an item is picked by its number, its ID or part of its name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var recorder: Recorder = .init(allocator, &.{
        .{ .text = "2" },
        .{ .text = "1381" },
        .{ .text = "miya" },
        .{ .text = "nby" }, // two match: they're listed
        .{ .text = "3" },
        .{ .text = "back" },
    });
    const events = recorder.events();
    try std.testing.expectEqual(@as(?u32, 1091), try item(events, allocator, "Character", sample, false));
    try std.testing.expect(recorder.saw("   1. Anby (1011)"));
    try std.testing.expectEqual(@as(?u32, 1381), try item(events, allocator, "Character", sample, false));
    try std.testing.expectEqual(@as(?u32, 1091), try item(events, allocator, "Character", sample, false));
    try std.testing.expectEqual(@as(?u32, 1381), try item(events, allocator, "Character", sample, false));
    try std.testing.expect(recorder.saw("info: Several match. Type one's number:\ninfo:    1. Anby (1011)"));
    try std.testing.expectEqual(@as(?u32, null), try item(events, allocator, "Character", sample, false));
    try std.testing.expect(recorder.finished());
}

test "a whole name is picked at once, even when it's part of other names too" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const choices: []const items.Item = &.{
        .{ .id = 1011, .label = "Anby (1011)" },
        .{ .id = 1381, .label = "Soldier 0 - Anby (1381)" },
        .{ .id = 1991, .label = "newcomer (ID 1991)" },
        .{ .id = 1992, .label = "newcomer two (ID 1992)" },
    };
    var recorder: Recorder = .init(allocator, &.{
        .{ .text = "anby" },
        .{ .text = " ANBY " },
        .{ .text = "Soldier 0 - Anby (1381)" },
        .{ .text = "newcomer" },
    });
    const events = recorder.events();
    try std.testing.expectEqual(@as(?u32, 1011), try item(events, allocator, "Character", choices, false));
    try std.testing.expectEqual(@as(?u32, 1011), try item(events, allocator, "Character", choices, false));
    try std.testing.expectEqual(@as(?u32, 1381), try item(events, allocator, "Character", choices, false));
    try std.testing.expectEqual(@as(?u32, 1991), try item(events, allocator, "Character", choices, false));
    try std.testing.expect(!recorder.saw("Several match"));
    try std.testing.expect(recorder.finished());
}

test "an unknown answer is asked again, unless any ID is allowed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var recorder: Recorder = .init(allocator, &.{
        .{ .text = "4242" },
        .{ .text = "zzz" },
        .{ .text = "3" },
        .{ .text = "4242" },
    });
    const events = recorder.events();
    try std.testing.expectEqual(@as(?u32, 1381), try item(events, allocator, "Character", sample, false));
    try std.testing.expect(recorder.saw("warning: 4242 isn't one of the numbers or IDs listed."));
    try std.testing.expect(recorder.saw("warning: Nothing listed matches \"zzz\"."));
    try std.testing.expectEqual(@as(?u32, 4242), try item(events, allocator, "Zone", sample, true));
}

test "with nothing listed, as when a server's table can't be read, a typed ID is taken" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var recorder: Recorder = .init(allocator, &.{.{ .text = "1011" }});
    try std.testing.expectEqual(@as(?u32, 1011), try item(recorder.events(), allocator, "Character", &.{}, false));
    try std.testing.expect(recorder.saw("info: This server version's data has no list here, so type an ID instead.\n"));
    try std.testing.expect(recorder.finished());
}

test "a list longer than one message holds is shown to its end" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    // 2 columns of 75 rows, about 7,000 bytes: more than the 4 KiB a message holds.
    var many: [150]items.Item = undefined;
    for (&many, 0..) |*one, index| one.* = .{ .id = @intCast(index), .label = try std.fmt.allocPrint(allocator, "A rather long W-Engine name, number {d}", .{index + 1}) };
    var recorder: Recorder = .init(allocator, &.{.{ .text = "back" }});
    try std.testing.expectEqual(@as(?u32, null), try item(recorder.events(), allocator, "W-Engine", &many, false));
    try std.testing.expect(recorder.saw(" 150. A rather long W-Engine name, number 150\n"));
}

test "long lists are shown in columns, reading down" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var many: [7]items.Item = undefined;
    for (&many, 0..) |*one, index| one.* = .{ .id = @intCast(index), .label = try std.fmt.allocPrint(allocator, "Item number {d}", .{index + 1}) };
    // Each cell is 19 characters, plus 2 between: 4 fit in 100, so 2 rows.
    try std.testing.expectEqualStrings(
        "   1. Item number 1     3. Item number 3     5. Item number 5     7. Item number 7\n" ++
            "   2. Item number 2     4. Item number 4     6. Item number 6",
        try columns(allocator, &many, null),
    );
}

test "numbers outside the range are asked again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var recorder: Recorder = .init(allocator, &.{ .{ .text = "7" }, .{ .text = "six" }, .{ .text = "0" } });
    try std.testing.expectEqual(@as(u32, 0), try number(recorder.events(), allocator, "Mindscape", 6, 0, 6));
    try std.testing.expect(recorder.saw("warning: Enter a number from 0 to 6."));
    try std.testing.expect(recorder.finished());
}
