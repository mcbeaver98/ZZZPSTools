//! A player's save, read (never written): which characters, W-Engines and discs it holds.

const std = @import("std");
const protobuf = @import("protobuf.zig");
const players = @import("players.zig");

/// What the server adds to a W-Engine's uid and a disc's uid when a character wears them.
pub const weapon_uid_offset = 0x10000;
pub const equipment_uid_offset = 0x20000;

pub const Character = struct {
    id: u32 = 0,
    level: u32 = 0,
    exp: u32 = 0,
    rank: u32 = 0,
    talents: u32 = 0,
    mindscape_tab_state: u32 = 0,
    favorite: bool = false,
    skill_levels: []const u32 = &.{},
    skin_id: u32 = 0,
    awake_available: bool = false,
    awake_enabled: bool = false,
    awake_id: u32 = 0,
    show_weapon: u32 = 0,
    /// Field 17, written by Kaysanrooms: the form the character is in; 0 when absent.
    cur_form_id: u32 = 0,
    weapon_uid: u32 = 0,
    equipment_uids: []const u32 = &.{},
    awake_material_count: u32 = 0,
};

pub const WEngine = struct {
    uid: u32 = 0,
    id: u32 = 0,
    level: u32 = 0,
    star: u32 = 0,
    refine: u32 = 0,
};

/// One stat of a disc; the first line of a disc is its main stat.
pub const Line = struct {
    key: u32 = 0,
    base: u32 = 0,
    add: u32 = 0,
};

pub const Disc = struct {
    uid: u32 = 0,
    id: u32 = 0,
    level: u32 = 0,
    star: u32 = 0,
    lines: []const Line = &.{},

    pub fn set(self: Disc) u32 {
        return self.id / 100;
    }

    pub fn slot(self: Disc) u32 {
        return self.id % 10;
    }
};

pub const Save = struct {
    has_characters: bool,
    characters: []const Character,
    w_engines: []const WEngine,
    discs: []const Disc,
    /// The first number found in the character section that isn't understood.
    unknown_character_field: ?u32,

    pub fn character(self: Save, id: u32) ?Character {
        for (self.characters) |who| if (who.id == id) return who;
        return null;
    }

    /// The W-Engine a character holds, matched on uid, not position.
    pub fn weaponOf(self: Save, who: Character) ?WEngine {
        if (who.weapon_uid < weapon_uid_offset) return null;
        const uid = who.weapon_uid - weapon_uid_offset;
        for (self.w_engines) |engine| if (engine.uid == uid) return engine;
        return null;
    }

    /// The discs a character wears, matched on uid; ones the save lacks are skipped.
    pub fn discsOf(self: Save, allocator: std.mem.Allocator, who: Character) ![]const Disc {
        var found: std.ArrayList(Disc) = .empty;
        for (who.equipment_uids) |worn| {
            if (worn < equipment_uid_offset) continue;
            const uid = worn - equipment_uid_offset;
            for (self.discs) |disc| if (disc.uid == uid) {
                try found.append(allocator, disc);
                break;
            };
        }
        return found.toOwnedSlice(allocator);
    }
};

fn small(raw: u64) error{Malformed}!u32 {
    return std.math.cast(u32, raw) orelse error.Malformed;
}

/// A packed repeated field: varints one after another.
fn readPacked(allocator: std.mem.Allocator, list: *std.ArrayList(u32), bytes: []const u8) !void {
    var reader: protobuf.Reader = .{ .bytes = bytes };
    while (reader.at < bytes.len) try list.append(allocator, try small(try reader.varint()));
}

fn readCharacter(allocator: std.mem.Allocator, bytes: []const u8, unknown: *?u32) !Character {
    var who: Character = .{};
    var skills: std.ArrayList(u32) = .empty;
    var worn: std.ArrayList(u32) = .empty;
    var reader: protobuf.Reader = .{ .bytes = bytes };
    while (try reader.next()) |item| {
        const number = item.number;
        var known = false;
        switch (item.value) {
            .varint => |raw| {
                known = true;
                switch (number) {
                    1 => who.id = try small(raw),
                    2 => who.level = try small(raw),
                    3 => who.exp = try small(raw),
                    4 => who.rank = try small(raw),
                    5 => who.talents = try small(raw),
                    6 => who.mindscape_tab_state = try small(raw),
                    7 => who.favorite = raw != 0,
                    8 => try skills.append(allocator, try small(raw)),
                    9 => who.skin_id = try small(raw),
                    10 => who.weapon_uid = try small(raw),
                    11 => try worn.append(allocator, try small(raw)),
                    12 => who.awake_available = raw != 0,
                    13 => who.awake_enabled = raw != 0,
                    14 => who.awake_id = try small(raw),
                    15 => who.awake_material_count = try small(raw),
                    16 => who.show_weapon = try small(raw),
                    17 => who.cur_form_id = try small(raw),
                    else => known = false,
                }
            },
            .bytes => |packed_bytes| switch (number) {
                8 => {
                    known = true;
                    try readPacked(allocator, &skills, packed_bytes);
                },
                11 => {
                    known = true;
                    try readPacked(allocator, &worn, packed_bytes);
                },
                else => {},
            },
            .other => {},
        }
        if (!known and unknown.* == null) unknown.* = number;
    }
    who.skill_levels = try skills.toOwnedSlice(allocator);
    who.equipment_uids = try worn.toOwnedSlice(allocator);
    return who;
}

fn readWEngine(bytes: []const u8) !WEngine {
    var engine: WEngine = .{};
    var reader: protobuf.Reader = .{ .bytes = bytes };
    while (try reader.next()) |item| {
        if (item.value != .varint) continue;
        const raw = item.value.varint;
        switch (item.number) {
            1 => engine.uid = try small(raw),
            2 => engine.id = try small(raw),
            3 => engine.level = try small(raw),
            4 => engine.star = try small(raw),
            5 => engine.refine = try small(raw),
            else => {},
        }
    }
    return engine;
}

fn readLine(bytes: []const u8) !Line {
    var line: Line = .{};
    var reader: protobuf.Reader = .{ .bytes = bytes };
    while (try reader.next()) |item| {
        if (item.value != .varint) continue;
        const raw = item.value.varint;
        switch (item.number) {
            1 => line.key = try small(raw),
            2 => line.base = try small(raw),
            3 => line.add = try small(raw),
            else => {},
        }
    }
    return line;
}

fn readDisc(allocator: std.mem.Allocator, bytes: []const u8) !Disc {
    var disc: Disc = .{};
    var lines: std.ArrayList(Line) = .empty;
    var reader: protobuf.Reader = .{ .bytes = bytes };
    while (try reader.next()) |item| {
        switch (item.value) {
            .varint => |raw| switch (item.number) {
                1 => disc.uid = try small(raw),
                2 => disc.id = try small(raw),
                3 => disc.level = try small(raw),
                4 => disc.star = try small(raw),
                else => {},
            },
            .bytes => |line| if (item.number == 5) try lines.append(allocator, try readLine(line)),
            .other => {},
        }
    }
    disc.lines = try lines.toOwnedSlice(allocator);
    return disc;
}

/// The field-1 messages of a section, each read by `readWEngine` or `readDisc`; anything else is skipped.
fn readEntries(comptime T: type, allocator: std.mem.Allocator, bytes: []const u8) ![]const T {
    var list: std.ArrayList(T) = .empty;
    var reader: protobuf.Reader = .{ .bytes = bytes };
    while (try reader.next()) |item| {
        if (item.number != 1 or item.value != .bytes) continue;
        const entry = item.value.bytes;
        try list.append(allocator, if (T == WEngine) try readWEngine(entry) else try readDisc(allocator, entry));
    }
    return list.toOwnedSlice(allocator);
}

fn readCharacters(allocator: std.mem.Allocator, bytes: []const u8, unknown: *?u32) ![]const Character {
    var list: std.ArrayList(Character) = .empty;
    var reader: protobuf.Reader = .{ .bytes = bytes };
    while (try reader.next()) |item| {
        if (item.number == 1 and item.value == .bytes) {
            try list.append(allocator, try readCharacter(allocator, item.value.bytes, unknown));
        } else if (unknown.* == null) {
            unknown.* = item.number;
        }
    }
    return list.toOwnedSlice(allocator);
}

/// The most of a save that's read; real ones are under 1 MiB.
pub const max_bytes = 64 * 1024 * 1024;

/// The bytes of a player's save in the servers' working folder `data_dir`, up to `max_bytes`.
pub fn load(allocator: std.mem.Allocator, io: std.Io, data_dir: std.Io.Dir, uid: u32) ![]u8 {
    return data_dir.readFileAlloc(io, try players.savePath(allocator, uid), allocator, .limited(max_bytes));
}

/// Reads a save. Never writes, and a bad file is `error.Malformed`, never a crash.
pub fn parse(allocator: std.mem.Allocator, bytes: []const u8) error{ Malformed, OutOfMemory }!Save {
    var save: Save = .{
        .has_characters = false,
        .characters = &.{},
        .w_engines = &.{},
        .discs = &.{},
        .unknown_character_field = null,
    };
    var seen_w_engines = false;
    var seen_discs = false;
    var reader: protobuf.Reader = .{ .bytes = bytes };
    while (try reader.next()) |item| {
        switch (item.number) {
            2, 3, 4 => {},
            else => continue,
        }
        if (item.value != .bytes) return error.Malformed;
        const section = item.value.bytes;
        switch (item.number) {
            2 => {
                if (save.has_characters) return error.Malformed;
                save.has_characters = true;
                save.characters = try readCharacters(allocator, section, &save.unknown_character_field);
            },
            3 => {
                if (seen_w_engines) return error.Malformed;
                seen_w_engines = true;
                save.w_engines = try readEntries(WEngine, allocator, section);
            },
            else => {
                if (seen_discs) return error.Malformed;
                seen_discs = true;
                save.discs = try readEntries(Disc, allocator, section);
            },
        }
    }
    return save;
}

/// Character `id`'s entry in the character section `payload`: `payload[start..end]` is the whole
/// field, its tag and length included, and `fields` what it holds. The first, if there are two.
pub fn entryIn(payload: []const u8, id: u32) !?struct { start: usize, end: usize, fields: []const u8 } {
    var reader: protobuf.Reader = .{ .bytes = payload };
    while (true) {
        const start = reader.at;
        const item = (try reader.next()) orelse return null;
        if (item.number != 1 or item.value != .bytes) continue;
        var fields: protobuf.Reader = .{ .bytes = item.value.bytes };
        while (try fields.next()) |field| {
            if (field.number == 1 and field.value == .varint) {
                if (field.value.varint == id) return .{ .start = start, .end = reader.at, .fields = item.value.bytes };
                break;
            }
        }
    }
}

/// Whether `bytes` can be read as a player's save: they parse, and hold one of a save's first four
/// sections. The servers' other files (CALENDAR.bin, GENERAL_DATA.bin, passwd) don't.
pub fn isSave(allocator: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!bool {
    _ = parse(allocator, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Malformed => return false,
    };
    const sections = topFields(bytes) catch return false;
    return sections & 0b11110 != 0;
}

/// A bit per top-level field number below 64 that `bytes` holds (bit 2 = the character section).
pub fn topFields(bytes: []const u8) error{Malformed}!u64 {
    var fields: u64 = 0;
    var reader: protobuf.Reader = .{ .bytes = bytes };
    while (try reader.next()) |item| {
        if (item.number < 64) fields |= @as(u64, 1) << @intCast(item.number);
    }
    return fields;
}

test "a save is told from the servers' other files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(try isSave(a, try sample(a, .{})));
    // A player's first save, before the server has filled the characters in.
    try std.testing.expect(try isSave(a, try sample(a, .{ .characters = null })));
    try std.testing.expect(!try isSave(a, ""));
    try std.testing.expect(!try isSave(a, "a text file"));
    // CALENDAR.bin: a version of 0, then a zone for each entry (here all empty: it still reads as
    // numbered fields, but none of a save's).
    try std.testing.expect(!try isSave(a, &(@as([24]u8, @splat(0)))));
    // GENERAL_DATA.bin: the account IDs.
    try std.testing.expect(!try isSave(a, &.{ 1, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0 }));
    // Cut short.
    const whole = try sample(a, .{});
    try std.testing.expect(!try isSave(a, whole[0 .. whole.len - 1]));
}

pub const Sample = struct {
    characters: ?[]const u32 = &.{ 1011, 1121 },
    /// Raw bytes added to the end of every character entry.
    extra_in_character: []const u8 = "",
    /// Whether the W-Engine section (field 3) and the disc section (field 4) are written.
    w_engines: bool = true,
    discs: bool = true,
    /// Raw bytes added after the last top-level section.
    extra_top: []const u8 = "",
};

/// Made-up save bytes for tests, written in the server's field order.
pub fn sample(allocator: std.mem.Allocator, options: Sample) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try protobuf.appendMessage(&out, allocator, 1, &.{ 0x08, 0x01 });
    if (options.characters) |ids| {
        var section: std.ArrayList(u8) = .empty;
        for (ids, 0..) |id, i| {
            var entry: std.ArrayList(u8) = .empty;
            try protobuf.appendNumber(&entry, allocator, 1, id);
            try protobuf.appendNumber(&entry, allocator, 2, 60);
            try protobuf.appendNumber(&entry, allocator, 4, 6);
            try protobuf.appendNumber(&entry, allocator, 5, 2);
            for ([_]u64{ 12, 12, 12, 12, 12, 7, 12 }) |skill| try protobuf.appendNumber(&entry, allocator, 8, skill);
            if (i == 0) try protobuf.appendNumber(&entry, allocator, 10, 0x10001);
            for (0..6) |slot| try protobuf.appendNumber(&entry, allocator, 11, if (i == 0 and slot == 0) 0x20000 else 0);
            try protobuf.appendNumber(&entry, allocator, 15, 255);
            try entry.appendSlice(allocator, options.extra_in_character);
            try protobuf.appendMessage(&section, allocator, 1, entry.items);
        }
        try protobuf.appendMessage(&out, allocator, 2, section.items);
    }
    if (options.w_engines) {
        var section: std.ArrayList(u8) = .empty;
        // Out of order on purpose: uid 1 comes before uid 0.
        for ([_][5]u64{ .{ 1, 14102, 60, 5, 1 }, .{ 0, 12001, 50, 4, 2 } }) |fields| {
            var entry: std.ArrayList(u8) = .empty;
            for (fields, 1..) |value, number| try protobuf.appendNumber(&entry, allocator, @intCast(number), value);
            try protobuf.appendMessage(&section, allocator, 1, entry.items);
        }
        try protobuf.appendMessage(&out, allocator, 3, section.items);
    }
    if (options.discs) {
        var entry: std.ArrayList(u8) = .empty;
        for ([_]u64{ 0, 34341, 15, 5 }, 1..) |value, number| try protobuf.appendNumber(&entry, allocator, @intCast(number), value);
        const lines = [_][3]u64{ .{ 11103, 550, 0 }, .{ 12102, 300, 3 } };
        for (lines) |fields| {
            var line: std.ArrayList(u8) = .empty;
            for (fields, 1..) |value, number| try protobuf.appendNumber(&line, allocator, @intCast(number), value);
            try protobuf.appendMessage(&entry, allocator, 5, line.items);
        }
        for (0..3) |_| try protobuf.appendMessage(&entry, allocator, 5, "");
        var section: std.ArrayList(u8) = .empty;
        try protobuf.appendMessage(&section, allocator, 1, entry.items);
        try protobuf.appendMessage(&out, allocator, 4, section.items);
    }
    try protobuf.appendMessage(&out, allocator, 5, &.{ 0x0A, 0x02, 0x08, 0x01 });
    try out.appendSlice(allocator, &.{ 0x9A, 0x06, 0x01, 0x7F }); // field 99, which no reader knows
    try out.appendSlice(allocator, options.extra_top);
    return out.toOwnedSlice(allocator);
}

/// For tests: one character entry as the server writes it. `weapon_uid` and `discs` are the numbers with
/// the server's offsets, one for each slot, 0 for none.
pub const Who = struct {
    id: u32,
    level: u32 = 60,
    rank: u32 = 6,
    talents: u32 = 0,
    favorite: bool = false,
    skills: [7]u32 = .{ 12, 12, 12, 12, 12, 7, 12 },
    skin: u32 = 0,
    weapon_uid: u32 = 0,
    discs: []const u32 = &.{},
    /// Potential is on when both are; `awake_id` is its level's row.
    awake_available: bool = false,
    awake_enabled: bool = false,
    awake_id: u32 = 0,
};

/// For tests: a disc: uid, id (set × 100 + rarity × 10 + slot), then lines of key, base and add.
pub const DiscIn = struct { uid: u32, id: u32, level: u32 = 15, star: u32 = 5, lines: []const [3]u32 };

pub const Made = struct {
    who: []const Who,
    engines: []const WEngine = &.{.{ .uid = 1, .id = 14164, .level = 60, .star = 5, .refine = 1 }},
    discs: []const DiscIn = &.{},
    /// The worn discs' numbers in one packed field, instead of one field each as the servers write them.
    packed_worn: bool = false,
};

/// Made-up save bytes for tests, with who wears what.
pub fn made(a: std.mem.Allocator, what: Made) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try protobuf.appendMessage(&out, a, 1, &.{ 0x08, 0x01 });
    var section: std.ArrayList(u8) = .empty;
    for (what.who) |w| {
        var entry: std.ArrayList(u8) = .empty;
        try protobuf.appendNumber(&entry, a, 1, w.id);
        try protobuf.appendNumber(&entry, a, 2, w.level);
        try protobuf.appendNumber(&entry, a, 4, w.rank);
        try protobuf.appendNumber(&entry, a, 5, w.talents);
        try protobuf.appendNumber(&entry, a, 7, @intFromBool(w.favorite));
        for (w.skills) |level| try protobuf.appendNumber(&entry, a, 8, level);
        try protobuf.appendNumber(&entry, a, 9, w.skin);
        try protobuf.appendNumber(&entry, a, 10, w.weapon_uid);
        if (what.packed_worn) {
            var worn: std.ArrayList(u8) = .empty;
            for (w.discs) |uid| try protobuf.appendVarint(&worn, a, uid);
            try protobuf.appendMessage(&entry, a, 11, worn.items);
        } else for (w.discs) |uid| try protobuf.appendNumber(&entry, a, 11, uid);
        try protobuf.appendNumber(&entry, a, 12, @intFromBool(w.awake_available));
        try protobuf.appendNumber(&entry, a, 13, @intFromBool(w.awake_enabled));
        try protobuf.appendNumber(&entry, a, 14, w.awake_id);
        try protobuf.appendNumber(&entry, a, 15, 255);
        try protobuf.appendMessage(&section, a, 1, entry.items);
    }
    try protobuf.appendMessage(&out, a, 2, section.items);
    var engines: std.ArrayList(u8) = .empty;
    for (what.engines) |e| {
        var engine: std.ArrayList(u8) = .empty;
        for ([_]u64{ e.uid, e.id, e.level, e.star, e.refine }, 1..) |value, number| try protobuf.appendNumber(&engine, a, @intCast(number), value);
        try protobuf.appendMessage(&engines, a, 1, engine.items);
    }
    try protobuf.appendMessage(&out, a, 3, engines.items);
    var disc_section: std.ArrayList(u8) = .empty;
    for (what.discs) |d| {
        var entry: std.ArrayList(u8) = .empty;
        for ([_]u64{ d.uid, d.id, d.level, d.star }, 1..) |value, number| try protobuf.appendNumber(&entry, a, @intCast(number), value);
        for (d.lines) |fields| {
            var line: std.ArrayList(u8) = .empty;
            for (fields, 1..) |value, number| if (value != 0) try protobuf.appendNumber(&line, a, @intCast(number), value);
            try protobuf.appendMessage(&entry, a, 5, line.items);
        }
        try protobuf.appendMessage(&disc_section, a, 1, entry.items);
    }
    try protobuf.appendMessage(&out, a, 4, disc_section.items);
    return out.items;
}

test "a save's characters, W-Engines and discs are read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const save = try parse(a, try sample(a, .{}));
    try std.testing.expect(save.has_characters and save.unknown_character_field == null);
    try std.testing.expectEqual(@as(usize, 2), save.characters.len);
    const first = save.character(1011).?;
    try std.testing.expectEqual(@as(u32, 60), first.level);
    try std.testing.expectEqual(@as(u32, 2), first.talents);
    try std.testing.expectEqual(@as(u32, 255), first.awake_material_count);
    try std.testing.expectEqualSlices(u32, &.{ 12, 12, 12, 12, 12, 7, 12 }, first.skill_levels);
    try std.testing.expectEqual(@as(usize, 6), first.equipment_uids.len);
    try std.testing.expect(save.character(1991) == null);
    try std.testing.expectEqual(@as(u32, 14102), save.w_engines[0].id);
    try std.testing.expectEqual(@as(u32, 343), save.discs[0].set());
    try std.testing.expectEqual(@as(u32, 1), save.discs[0].slot());
    try std.testing.expectEqual(@as(usize, 5), save.discs[0].lines.len);
    try std.testing.expectEqual(@as(u32, 11103), save.discs[0].lines[0].key);
    try std.testing.expectEqual(@as(u32, 3), save.discs[0].lines[1].add);
}

test "what a character has on is found by uid, not by position" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const save = try parse(a, try sample(a, .{}));
    try std.testing.expectEqual(@as(u32, 14102), save.weaponOf(save.character(1011).?).?.id);
    try std.testing.expectEqual(@as(u32, 34341), (try save.discsOf(a, save.character(1011).?))[0].id);
}

test "a character with nothing on has nothing, though uid 0 exists" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const save = try parse(a, try sample(a, .{}));
    try std.testing.expect(save.weaponOf(save.character(1121).?) == null);
    try std.testing.expectEqual(@as(usize, 0), (try save.discsOf(a, save.character(1121).?)).len);
    try std.testing.expect(save.weaponOf(.{ .weapon_uid = 0x10000 + 50 }) == null);
}

test "repeated numbers are read one by one or packed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Section 2 with one entry: id 1011 and skill_levels packed.
    const save = try parse(a, &.{ 0x12, 0x0A, 0x0A, 0x08, 0x08, 0xF3, 0x07, 0x42, 0x03, 12, 12, 7 });
    try std.testing.expectEqualSlices(u32, &.{ 12, 12, 7 }, save.characters[0].skill_levels);
    try std.testing.expect(save.unknown_character_field == null);
}

test "a field nobody knows in a character entry is noted, and the rest is still read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const save = try parse(a, try sample(a, .{ .extra_in_character = &.{ 0xA0, 0x06, 0x01 } })); // field 100
    try std.testing.expectEqual(@as(?u32, 100), save.unknown_character_field);
    try std.testing.expectEqual(@as(u32, 60), save.character(1011).?.level);
    // A known number with the wrong wire type counts too: field 2 as bytes.
    const wrong = try parse(a, try sample(a, .{ .extra_in_character = &.{ 0x12, 0x01, 0x00 } }));
    try std.testing.expectEqual(@as(?u32, 2), wrong.unknown_character_field);
}

test "unknown fields outside character entries are no problem" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect((try parse(a, try sample(a, .{}))).unknown_character_field == null);
}

test "no character section and an empty one are different" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const none = try parse(a, try sample(a, .{ .characters = null }));
    try std.testing.expect(!none.has_characters);
    const empty = try parse(a, try sample(a, .{ .characters = &.{} }));
    try std.testing.expect(empty.has_characters and empty.characters.len == 0);
}

test "a character's picked form (field 17, Kaysanrooms) is known, not a format change" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // field 17 = 1502: tag 0x88 0x01, value 0xDE 0x0B
    const save = try parse(a, try sample(a, .{ .characters = &.{ 1011, 1501 }, .extra_in_character = &.{ 0x88, 0x01, 0xDE, 0x0B } }));
    try std.testing.expect(save.unknown_character_field == null);
    try std.testing.expectEqual(@as(u32, 1502), save.character(1501).?.cur_form_id);
    try std.testing.expectEqual(@as(u32, 0), (try parse(a, try sample(a, .{}))).character(1011).?.cur_form_id);
}

test "topFields names the sections a save holds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bit = struct {
        fn of(number: u6) u64 {
            return @as(u64, 1) << number;
        }
    }.of;
    const good = try sample(a, .{});
    const all = try topFields(good);
    for ([_]u6{ 2, 3, 4 }) |number| try std.testing.expect(all & bit(number) != 0);
    // Field 99 is past the 64 bits, and doesn't count.
    try std.testing.expectEqual(bit(1) | bit(2) | bit(3) | bit(4) | bit(5), all);
    const no_discs = try topFields(try sample(a, .{ .discs = false }));
    try std.testing.expect(no_discs & bit(4) == 0);
    try std.testing.expect(no_discs & bit(2) != 0 and no_discs & bit(3) != 0);
    try std.testing.expectError(error.Malformed, topFields(good[0..10]));
}

test "two character sections, or a value too large, are malformed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.Malformed, parse(a, &.{ 0x12, 0x00, 0x12, 0x00 }));
    // Field 2 as a number.
    try std.testing.expectError(error.Malformed, parse(a, &.{ 0x10, 0x01 }));
    // An entry whose id doesn't fit a u32.
    try std.testing.expectError(error.Malformed, parse(a, &.{ 0x12, 0x09, 0x0A, 0x07, 0x08, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01 }));
}

test "no file can make the reader crash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try sample(a, .{});
    for (0..good.len) |cut| _ = parse(a, good[0..cut]) catch {};
    // Cut inside section 2: it says so instead of passing it off as whole.
    try std.testing.expectError(error.Malformed, parse(a, good[0..10]));
    const changed = try a.dupe(u8, good);
    for (0..good.len) |at| {
        changed[at] ^= 0xFF;
        _ = parse(a, changed) catch {};
        changed[at] = good[at];
    }
    var random = std.Random.DefaultPrng.init(1);
    var noise: [256]u8 = undefined;
    for (0..2000) |_| {
        random.fill(&noise);
        _ = parse(a, noise[0 .. 1 + random.random().uintLessThan(usize, noise.len)]) catch {};
    }
}
