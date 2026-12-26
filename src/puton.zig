//! Putting a W-Engine and six discs on a character (Loadout's design, 7): what each of the seven needs
//! (it's on already, an identical spare one is in the inventory, or a new one), the file the server's
//! `rmctl loadout` reads, what the server says it did, and the same change made in a save's bytes. No
//! window code, no I/O.

const std = @import("std");
const ctl = @import("ctl.zig");
const names_mod = @import("names.zig");
const protobuf = @import("protobuf.zig");
const savefile = @import("savefile.zig");

const Line = savefile.Line;

/// `star` is its Modification and `refine` its Phase.
pub const Engine = struct { id: u32, level: u32, star: u32, refine: u32 };

/// `id` is the set × 100 + the rarity × 10 + the slot. The main stat's line comes first, then the substats;
/// the empty lines a save has for substats not there are left out.
pub const Disc = struct { id: u32, level: u32, star: u32 = ctl.disc_star, lines: []const Line };

/// What a character has on, or should. Null is nothing there, or leave it as it is.
pub const Gear = struct { engine: ?Engine = null, discs: [6]?Disc = @splat(null) };

/// What `who` has on in the save.
pub fn wornBy(a: std.mem.Allocator, save: savefile.Save, who: savefile.Character) !Gear {
    var gear: Gear = .{};
    if (save.weaponOf(who)) |engine| gear.engine = asEngine(engine);
    for (try save.discsOf(a, who)) |disc| {
        const slot = disc.slot();
        if (slot < 1 or slot > 6) continue;
        gear.discs[slot - 1] = try asDisc(a, disc);
    }
    return gear;
}

fn asEngine(engine: savefile.WEngine) Engine {
    return .{ .id = engine.id, .level = engine.level, .star = engine.star, .refine = engine.refine };
}

fn asDisc(a: std.mem.Allocator, disc: savefile.Disc) !Disc {
    var lines: std.ArrayList(Line) = .empty;
    for (disc.lines, 0..) |line, i| if (i == 0 or line.key != 0) try lines.append(a, line);
    return .{ .id = disc.id, .level = disc.level, .star = disc.star, .lines = lines.items };
}

/// Two discs are the same when the server would find one for the other, the order of the substats aside,
/// and lines with 0 rolls, which add nothing.
fn sameDisc(one: Disc, other: Disc) bool {
    if (one.id != other.id or one.level != other.level or one.star != other.star) return false;
    if (one.lines.len == 0 or other.lines.len == 0) return one.lines.len == other.lines.len;
    if (one.lines[0].key != other.lines[0].key or one.lines[0].base != other.lines[0].base) return false;
    const subs = one.lines[1..];
    const others = other.lines[1..];
    for (subs) |line| if (line.add > 0 and countOf(subs, line) != countOf(others, line)) return false;
    for (others) |line| if (line.add > 0 and countOf(subs, line) != countOf(others, line)) return false;
    return true;
}

fn countOf(lines: []const Line, wanted: Line) usize {
    var count: usize = 0;
    for (lines) |line| if (std.meta.eql(line, wanted)) {
        count += 1;
    };
    return count;
}

/// On already; an identical spare one, by its number in the save; or a new one.
pub const Need = union(enum) { on, spare: u32, new };

pub const Needs = struct {
    engine: ?Need = null,
    discs: [6]?Need = @splat(null),

    pub const Count = struct { new: u32 = 0, spare: u32 = 0, on: u32 = 0 };

    pub fn count(self: Needs) Count {
        var out: Count = .{};
        for (self.discs ++ [1]?Need{self.engine}) |need| switch (need orelse continue) {
            .on => out.on += 1,
            .spare => out.spare += 1,
            .new => out.new += 1,
        };
        return out;
    }
};

/// The servers number each player's items in 16 bits.
const last_number = std.math.maxInt(u16);

/// What each item `character` should have on needs. `on` is what they have on: `wornBy`, or what was put on
/// since the save was written. A spare one is worn by no one else in the save, and the lowest number wins.
pub fn needsOf(save: savefile.Save, character: u32, on: Gear, want: Gear) Needs {
    var needs: Needs = .{};
    if (want.engine) |engine| needs.engine = blk: {
        if (on.engine) |worn| if (std.meta.eql(worn, engine)) break :blk .on;
        var spare: ?u32 = null;
        for (save.w_engines) |one| {
            if (one.uid > last_number or (spare != null and one.uid >= spare.?)) continue;
            if (std.meta.eql(asEngine(one), engine) and !engineWornElse(save, character, one.uid)) spare = one.uid;
        }
        break :blk if (spare) |uid| .{ .spare = uid } else .new;
    };
    for (want.discs, on.discs, &needs.discs) |wanted, worn, *need| {
        const disc = wanted orelse continue;
        need.* = blk: {
            if (worn) |current| if (sameDisc(current, disc)) break :blk .on;
            var spare: ?u32 = null;
            for (save.discs) |one| {
                if (one.id != disc.id or one.uid > last_number or (spare != null and one.uid >= spare.?)) continue;
                // Its empty lines have 0 rolls, so they don't count.
                const kept: Disc = .{ .id = one.id, .level = one.level, .star = one.star, .lines = one.lines };
                if (sameDisc(kept, disc) and !discWornElse(save, character, one.uid)) spare = one.uid;
            }
            break :blk if (spare) |uid| .{ .spare = uid } else .new;
        };
    }
    return needs;
}

fn engineWornElse(save: savefile.Save, character: u32, uid: u32) bool {
    for (save.characters) |who| if (who.id != character and who.weapon_uid == savefile.weapon_uid_offset + uid) return true;
    return false;
}

fn discWornElse(save: savefile.Save, character: u32, uid: u32) bool {
    for (save.characters) |who| {
        if (who.id != character and std.mem.indexOfScalar(u32, who.equipment_uids, savefile.equipment_uid_offset + uid) != null) return true;
    }
    return false;
}

/// What the character has on once `want` is, each item exactly as the server keeps it: an unchanged or
/// spare one with its own lines, those with 0 rolls included, since the server looks for exactly that one.
/// What isn't wanted stays as `on` has it.
pub fn afterwards(a: std.mem.Allocator, save: savefile.Save, on: Gear, want: Gear, needs: Needs) !Gear {
    var gear = on;
    if (want.engine) |engine| gear.engine = engine;
    for (&gear.discs, want.discs, needs.discs) |*disc, wanted, need| switch (need orelse continue) {
        .on => {},
        .spare => |uid| for (save.discs) |one| if (one.uid == uid) {
            disc.* = try asDisc(a, one);
            break;
        },
        .new => disc.* = wanted,
    };
    return gear;
}

// ---- the server's own command ----

/// What the installed server takes in a loadout file. Any server refuses the whole file for one item it doesn't
/// have.
pub const Server = struct {
    /// It refuses the whole file for one odd stat or Modification too (Kaysanrooms).
    strict: bool,
    /// The W-Engines and disc sets it has. Empty when they couldn't be read: every one counts as known then.
    w_engines: []const u32 = &.{},
    disc_sets: []const u32 = &.{},

    pub fn hasEngine(self: Server, id: u32) bool {
        return self.w_engines.len == 0 or std.mem.indexOfScalar(u32, self.w_engines, id) != null;
    }

    pub fn hasSet(self: Server, id: u32) bool {
        return self.disc_sets.len == 0 or std.mem.indexOfScalar(u32, self.disc_sets, id) != null;
    }
};

const PropertyOut = struct { key: u32, base_value: u32, add_value: u32 };
const DiscOut = struct { slot: usize, id: u32, level: u32, star: u32, properties: []const PropertyOut };
const AvatarOut = struct { avatar_id: u32, weapon: ?Engine, drive_discs: []const DiscOut };

/// The file `rmctl loadout` reads, with only keys both servers know: every disc and the W-Engine wanted, those
/// that are on too, since the save can be behind the game. A disc that's on or spare is written exactly as the
/// save has it, lines with 0 rolls included, because the server looks for that one. What's on and would have the
/// whole file refused is left out, and stays on as it is: an item the server doesn't have, or an odd one.
pub fn file(a: std.mem.Allocator, names: names_mod.Names, save: savefile.Save, character: u32, on: Gear, want: Gear, needs: Needs, server: Server) ![]const u8 {
    var discs: std.ArrayList(DiscOut) = .empty;
    const gear = try afterwards(a, save, on, want, needs);
    for (gear.discs, needs.discs, 1..) |exact, need, slot| {
        if (need == null) continue;
        const disc = exact.?;
        if (need.? == .on and (!server.hasSet(disc.id / 100) or (server.strict and oddDisc(names, disc)))) continue;
        const properties = try a.alloc(PropertyOut, disc.lines.len);
        for (disc.lines, properties) |line, *out| out.* = .{ .key = line.key, .base_value = line.base, .add_value = line.add };
        try discs.append(a, .{ .slot = slot, .id = disc.id, .level = disc.level, .star = disc.star, .properties = properties });
    }
    var weapon = want.engine;
    if (weapon) |engine| if (needs.engine.? == .on and (!server.hasEngine(engine.id) or oddEngine(engine, server.strict))) {
        weapon = null;
    };
    const team = [1]AvatarOut{.{ .avatar_id = character, .weapon = weapon, .drive_discs = discs.items }};
    return std.json.Stringify.valueAlloc(a, .{ .avatars = &team }, .{ .emit_null_optional_fields = false });
}

/// The Modification a W-Engine of `level` has: 5 for 51 to 60 down to 1 for 1 to 20.
pub fn starFor(level: u32) u32 {
    return @max(1, (level -| 1) / 10);
}

/// Whether a server refuses a W-Engine: no server takes a Modification of 0, and a strict one takes only its
/// level's, or the next one where that goes up.
fn oddEngine(engine: Engine, strict: bool) bool {
    if (engine.star == 0) return true;
    return strict and engine.star != starFor(engine.level) and engine.level != engine.star * 10;
}

/// Whether a strict server refuses a disc: a stat or a value names.json doesn't have for that place, the same
/// substat twice, or more rolls than it takes: 1 on the main stat (which counts for nothing) and 15 on a substat.
pub fn oddDisc(names: names_mod.Names, disc: Disc) bool {
    if (disc.lines.len == 0) return true;
    const main = statOf(names, disc.lines[0].key) orelse return true;
    if ((main.main_value orelse return true) != disc.lines[0].base or std.mem.indexOfScalar(u32, main.main_slots, disc.id % 10) == null) return true;
    if (disc.lines[0].add > 1) return true;
    for (disc.lines[1..], 1..) |line, i| {
        const stat = statOf(names, line.key) orelse return true;
        if ((stat.sub_value orelse return true) != line.base or line.add > 15) return true;
        for (disc.lines[i + 1 ..]) |other| if (other.key == line.key) return true;
    }
    return false;
}

fn statOf(names: names_mod.Names, key: u32) ?names_mod.Stat {
    for (names.stats) |stat| if (stat.id == key) return stat;
    return null;
}

/// What the server said it made and what it took from the inventory. `reconnect`: it's done, but the game
/// couldn't be told, so it shows at the next login.
pub const Answer = struct { new: u32, spare: u32, reconnect: bool };

/// What `rmctl loadout apply` printed, as either server writes it: Kaysanrooms a line for each item,
/// Battle-stats a count of each. Null when it's neither's words.
pub fn answerOf(text: []const u8) ?Answer {
    var answer: ?Answer = null;
    var counted = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (answer == null) {
            const reconnect = std.mem.startsWith(u8, line, "Applied but client sync failed.");
            if (std.mem.startsWith(u8, line, "Applied: ")) counted = true;
            if (counted or reconnect or std.mem.startsWith(u8, line, "Applied for player ")) answer = .{ .new = 0, .spare = 0, .reconnect = reconnect };
            continue;
        }
        const so_far = &answer.?;
        if (counted) {
            for ([_][]const u8{ "Drive Discs: ", "W-Engines: " }) |kind| {
                if (!std.mem.startsWith(u8, line, kind)) continue;
                so_far.spare += numberBefore(line, " reused from the inventory") orelse return null;
                so_far.new += numberBefore(line, " new.") orelse return null;
            }
        } else if (std.mem.startsWith(u8, line, "  W-Engine ") or std.mem.startsWith(u8, line, "  Disc ")) {
            if (std.mem.endsWith(u8, line, " created")) so_far.new += 1;
            if (std.mem.endsWith(u8, line, " inventory")) so_far.spare += 1;
        }
    }
    return answer;
}

/// The number that ends where `words` begin in `line`.
fn numberBefore(line: []const u8, words: []const u8) ?u32 {
    const end = std.mem.indexOf(u8, line, words) orelse return null;
    var start = end;
    while (start > 0 and std.ascii.isDigit(line[start - 1])) start -= 1;
    return std.fmt.parseInt(u32, line[start..end], 10) catch null;
}

// ---- the same change, in a save ----

/// The most the servers keep for one player.
pub const most_w_engines = 2000;
pub const most_discs = 3000;

pub const Edited = struct { bytes: []const u8, needs: Needs };

/// A save's `bytes` with `want` on character `id`, as the server's own command would leave it: spare items
/// are put on, the rest are added at the end of their sections, and that character's numbers are set.
/// Nothing else changes, not even what nobody here understands, and nothing is taken away. error.NotInSave
/// when they aren't in it, error.InventoryFull when it can't hold the new ones, error.Malformed when the
/// save can't be read.
pub fn inSave(a: std.mem.Allocator, bytes: []const u8, id: u32, want: Gear) !Edited {
    const save = try savefile.parse(a, bytes);
    const who = save.character(id) orelse return error.NotInSave;
    const needs = needsOf(save, id, try wornBy(a, save, who), want);

    var engines: std.ArrayList(u8) = .empty;
    var weapon: ?u32 = null;
    if (needs.engine) |need| switch (need) {
        .on => {},
        .spare => |uid| weapon = savefile.weapon_uid_offset + uid,
        .new => {
            if (save.w_engines.len >= most_w_engines) return error.InventoryFull;
            const used = try a.alloc(u32, save.w_engines.len);
            for (save.w_engines, used) |engine, *uid| uid.* = engine.uid;
            const number = (try nextNumbers(a, used, 1))[0];
            try appendEngine(a, &engines, number, want.engine.?);
            weapon = savefile.weapon_uid_offset + number;
        },
    };

    var discs: std.ArrayList(u8) = .empty;
    var worn: [6]?u32 = @splat(null);
    var count: usize = 0;
    for (needs.discs) |need| if (need) |one| {
        if (one == .new) count += 1;
    };
    if (count > 0 and save.discs.len + count > most_discs) return error.InventoryFull;
    const used = try a.alloc(u32, save.discs.len);
    for (save.discs, used) |disc, *uid| uid.* = disc.uid;
    var numbers = try nextNumbers(a, used, count);
    for (needs.discs, want.discs, &worn) |need, disc, *number| switch (need orelse continue) {
        .on => {},
        .spare => |uid| number.* = savefile.equipment_uid_offset + uid,
        .new => {
            try appendDisc(a, &discs, numbers[0], disc.?);
            number.* = savefile.equipment_uid_offset + numbers[0];
            numbers = numbers[1..];
        },
    };

    var out: std.ArrayList(u8) = .empty;
    var had_engines = false;
    var had_discs = false;
    var reader: protobuf.Reader = .{ .bytes = bytes };
    while (true) {
        const start = reader.at;
        const item = (try reader.next()) orelse break;
        const all = bytes[start..reader.at];
        const holds = if (item.value == .bytes) item.value.bytes else "";
        switch (item.number) {
            2 => try appendSection(a, &out, all, holds, try withWorn(a, holds, id, who.equipment_uids, weapon, worn)),
            3 => {
                had_engines = true;
                try appendSection(a, &out, all, holds, try std.mem.concat(a, u8, &.{ holds, engines.items }));
            },
            4 => {
                had_discs = true;
                try appendSection(a, &out, all, holds, try std.mem.concat(a, u8, &.{ holds, discs.items }));
            },
            else => try out.appendSlice(a, all),
        }
    }
    if (!had_engines and engines.items.len > 0) try protobuf.appendMessage(&out, a, 3, engines.items);
    if (!had_discs and discs.items.len > 0) try protobuf.appendMessage(&out, a, 4, discs.items);
    return .{ .bytes = out.items, .needs = needs };
}

/// A section as it was when it holds the same, else its tag as it was with the new length and content.
fn appendSection(a: std.mem.Allocator, out: *std.ArrayList(u8), all: []const u8, was: []const u8, holds: []const u8) !void {
    if (std.mem.eql(u8, was, holds)) return out.appendSlice(a, all);
    var tag: protobuf.Reader = .{ .bytes = all };
    _ = try tag.varint();
    try out.appendSlice(a, all[0..tag.at]);
    try protobuf.appendVarint(out, a, holds.len);
    try out.appendSlice(a, holds);
}

/// The character section `payload` with character `id`'s W-Engine number (field 10) and disc numbers (field
/// 11, one for each slot) replaced where they are, packed or one by one as they were, or added at the
/// entry's end. Null keeps a number as it is; `current` is what field 11 holds.
fn withWorn(a: std.mem.Allocator, payload: []const u8, id: u32, current: []const u32, weapon: ?u32, worn: [6]?u32) ![]const u8 {
    var numbers: std.ArrayList(u32) = .empty;
    try numbers.appendSlice(a, current);
    while (numbers.items.len < worn.len) try numbers.append(a, 0);
    var changed = false;
    for (worn, numbers.items[0..worn.len]) |wanted, *number| if (wanted) |new| {
        number.* = new;
        changed = true;
    };
    if (!changed and weapon == null) return payload;

    const found = (try savefile.entryIn(payload, id)) orelse return error.NotInSave;
    var entry: std.ArrayList(u8) = .empty;
    var weapon_left = weapon != null;
    var discs_left = changed;
    var reader: protobuf.Reader = .{ .bytes = found.fields };
    while (true) {
        const start = reader.at;
        const item = (try reader.next()) orelse break;
        if (item.number == 10 and weapon != null) {
            try protobuf.appendNumber(&entry, a, 10, weapon.?);
            weapon_left = false;
        } else if (item.number == 11 and changed) {
            // All of them at the first one's place.
            if (!discs_left) continue;
            discs_left = false;
            if (item.value == .bytes) {
                var together: std.ArrayList(u8) = .empty;
                for (numbers.items) |number| try protobuf.appendVarint(&together, a, number);
                try protobuf.appendMessage(&entry, a, 11, together.items);
            } else for (numbers.items) |number| try protobuf.appendNumber(&entry, a, 11, number);
        } else try entry.appendSlice(a, found.fields[start..reader.at]);
    }
    if (weapon_left) try protobuf.appendNumber(&entry, a, 10, weapon.?);
    if (discs_left) for (numbers.items) |number| try protobuf.appendNumber(&entry, a, 11, number);

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, payload[0..found.start]);
    try protobuf.appendMessage(&out, a, 1, entry.items);
    try out.appendSlice(a, payload[found.end..]);
    return out.items;
}

fn appendEngine(a: std.mem.Allocator, section: *std.ArrayList(u8), number: u32, engine: Engine) !void {
    var entry: std.ArrayList(u8) = .empty;
    for ([_]u64{ number, engine.id, engine.level, engine.star, engine.refine }, 1..) |value, field| try protobuf.appendNumber(&entry, a, @intCast(field), value);
    try protobuf.appendMessage(section, a, 1, entry.items);
}

/// Always five stat lines, the ones it doesn't have as zeros, as both servers write them.
fn appendDisc(a: std.mem.Allocator, section: *std.ArrayList(u8), number: u32, disc: Disc) !void {
    var entry: std.ArrayList(u8) = .empty;
    for ([_]u64{ number, disc.id, disc.level, disc.star }, 1..) |value, field| try protobuf.appendNumber(&entry, a, @intCast(field), value);
    for (0..5) |i| {
        const stat: Line = if (i < disc.lines.len) disc.lines[i] else .{};
        var line: std.ArrayList(u8) = .empty;
        for ([_]u64{ stat.key, stat.base, stat.add }, 1..) |value, field| try protobuf.appendNumber(&line, a, @intCast(field), value);
        try protobuf.appendMessage(&entry, a, 5, line.items);
    }
    try protobuf.appendMessage(section, a, 1, entry.items);
}

/// The next `count` numbers for new items, as the servers give them: one above the highest, and past the
/// last one from 0 again, leaving out those in use.
pub fn nextNumbers(a: std.mem.Allocator, used: []const u32, count: usize) ![]const u32 {
    var next: u32 = 0;
    for (used) |number| next = @max(next, number +| 1);
    const out = try a.alloc(u32, count);
    for (out, 0..) |*number, i| {
        if (next > last_number) next = 0;
        while (std.mem.indexOfScalar(u32, used, next) != null or std.mem.indexOfScalar(u32, out[0..i], next) != null) next = if (next == last_number) 0 else next + 1;
        number.* = next;
        next += 1;
    }
    return out;
}

const testing = std.testing;
const sheet = @import("sheet.zig");

fn testNames(a: std.mem.Allocator) !names_mod.Names {
    return names_mod.parse(a, names_mod.built_in);
}

/// A disc of the stat tests as the save's: its main stat first.
fn discIn(a: std.mem.Allocator, uid: u32, disc: sheet.Disc, extra: []const [3]u32) !savefile.DiscIn {
    var lines: std.ArrayList([3]u32) = .empty;
    try lines.append(a, .{ disc.main.?.key, disc.main.?.base, 0 });
    for (disc.subs) |line| try lines.append(a, .{ line.key, line.base, line.rolls });
    try lines.appendSlice(a, extra);
    return .{ .uid = uid, .id = disc.id, .level = disc.level, .lines = lines.items };
}

/// Six discs of the stat tests as what someone should have on.
fn gearOf(a: std.mem.Allocator, engine: ?Engine, discs: [6]sheet.Disc) !Gear {
    var gear: Gear = .{ .engine = engine };
    for (discs, &gear.discs) |disc, *out| {
        var lines: std.ArrayList(savefile.Line) = .empty;
        try lines.append(a, .{ .key = disc.main.?.key, .base = disc.main.?.base });
        for (disc.subs) |line| try lines.append(a, .{ .key = line.key, .base = line.base, .add = line.rolls });
        out.* = .{ .id = disc.id, .level = disc.level, .lines = lines.items };
    }
    return gear;
}

pub const plume: Engine = .{ .id = 14164, .level = 60, .star = 5, .refine = 1 };
const spare_engine: Engine = .{ .id = 14160, .level = 60, .star = 5, .refine = 1 };

/// Soldier 11 (1041) wears W-Engine 1 and discs 1 to 6, the stat tests' `attack_gear`; disc 5 has one more
/// line, with 0 rolls. Vivian (1331) wears disc 8, a Fire DMG Bonus one. W-Engine 2 (14160) and disc 7 are
/// spare; disc 7 is disc 2's piece with Crit Rate 6 and Crit DMG 6.
pub fn gearedSave(a: std.mem.Allocator) ![]u8 {
    return savefile.made(a, try geared(a));
}

pub fn geared(a: std.mem.Allocator) !savefile.Made {
    var discs: std.ArrayList(savefile.DiscIn) = .empty;
    for (sheet.attack_gear, 1..) |disc, uid| try discs.append(a, try discIn(a, @intCast(uid), disc, if (uid == 5) &.{.{ 21103, 480, 0 }} else &.{}));
    try discs.append(a, .{ .uid = 7, .id = 34342, .lines = &.{ .{ 12103, 79, 0 }, .{ 20103, 240, 6 }, .{ 21103, 480, 6 } } });
    try discs.append(a, .{ .uid = 8, .id = 32845, .lines = &.{.{ 31603, 750, 0 }} });
    return .{
        .who = &.{
            .{ .id = 1041, .weapon_uid = 0x10001, .discs = &.{ 0x20001, 0x20002, 0x20003, 0x20004, 0x20005, 0x20006 } },
            .{ .id = 1331, .discs = &.{ 0, 0, 0, 0, 0x20008, 0 } },
        },
        .engines = &.{
            .{ .uid = 1, .id = 14164, .level = 60, .star = 5, .refine = 1 },
            .{ .uid = 2, .id = 14160, .level = 60, .star = 5, .refine = 1 },
        },
        .discs = discs.items,
    };
}

/// The six needs in order, then the W-Engine's.
fn expectNeeds(want: [7]?Need, got: Needs) !void {
    for (want[0..6], got.discs) |one, need| try testing.expectEqual(one, need);
    try testing.expectEqual(want[6], got.engine);
}

test "what a character has on, by each disc's slot" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const save = try savefile.parse(a, try gearedSave(a));
    const worn = try wornBy(a, save, save.character(1041).?);
    try testing.expectEqual(plume, worn.engine.?);
    for (sheet.attack_gear, worn.discs) |want, got| {
        try testing.expectEqual(want.id, got.?.id);
        try testing.expectEqual(@as(u32, 15), got.?.level);
        try testing.expectEqual(@as(u32, 5), got.?.star);
        try testing.expectEqual(want.main.?.key, got.?.lines[0].key);
    }
    // The line with 0 rolls is kept: the server only knows the disc with it.
    try testing.expectEqual(@as(usize, 2), worn.discs[4].?.lines.len);

    const other = try wornBy(a, save, save.character(1331).?);
    try testing.expectEqual(null, other.engine);
    for (other.discs, 0..) |disc, i| try testing.expectEqual(i == 4, disc != null);

    // A disc's empty lines aren't stats.
    const usual = try savefile.parse(a, try savefile.made(a, .{
        .who = &.{.{ .id = 1041, .discs = &.{0x20001} }},
        .discs = &.{.{ .uid = 1, .id = 34341, .lines = &.{ .{ 11103, 550, 0 }, .{ 0, 0, 0 }, .{ 21103, 480, 2 }, .{ 0, 0, 0 } } }},
    }));
    const kept = (try wornBy(a, usual, usual.characters[0])).discs[0].?.lines;
    try testing.expectEqual(@as(usize, 2), kept.len);
    try testing.expectEqual(@as(u32, 21103), kept[1].key);
}

test "what's on already" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const save = try savefile.parse(a, try gearedSave(a));
    const on = try wornBy(a, save, save.character(1041).?);
    // Disc 5's line with 0 rolls doesn't count.
    var want = try gearOf(a, plume, sheet.attack_gear);
    try expectNeeds(@splat(.on), needsOf(save, 1041, on, want));
    try testing.expectEqual(Needs.Count{ .new = 0, .spare = 0, .on = 7 }, needsOf(save, 1041, on, want).count());

    // Nor does the order of the substats.
    const lines = want.discs[0].?.lines;
    want.discs[0].?.lines = &.{ lines[0], lines[3], lines[1], lines[4], lines[2] };
    try expectNeeds(@splat(.on), needsOf(save, 1041, on, want));

    // What isn't asked for needs nothing.
    want.discs[2] = null;
    want.engine = null;
    try expectNeeds(.{ .on, .on, null, .on, .on, .on, null }, needsOf(save, 1041, on, want));
    try testing.expectEqual(Needs.Count{ .new = 0, .spare = 0, .on = 5 }, needsOf(save, 1041, on, want).count());
}

test "a spare one is used, and never someone else's" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const save = try savefile.parse(a, try gearedSave(a));
    const on = try wornBy(a, save, save.character(1041).?);
    const usual = try gearOf(a, plume, sheet.attack_gear);

    var want = usual;
    want.discs[1].?.lines = &.{ .{ .key = 12103, .base = 79 }, .{ .key = 21103, .base = 480, .add = 6 }, .{ .key = 20103, .base = 240, .add = 6 } };
    // Vivian wears one like this.
    want.discs[4].?.lines = &.{.{ .key = 31603, .base = 750 }};
    want.engine = spare_engine;
    const needs = needsOf(save, 1041, on, want);
    try expectNeeds(.{ .on, .{ .spare = 7 }, .on, .on, .new, .on, .{ .spare = 2 } }, needs);
    try testing.expectEqual(Needs.Count{ .new = 1, .spare = 2, .on = 4 }, needs.count());

    // Anything that differs makes it a new one.
    const cases = [_]Engine{
        .{ .id = 14160, .level = 60, .star = 5, .refine = 5 },
        .{ .id = 14164, .level = 50, .star = 4, .refine = 1 },
        .{ .id = 14164, .level = 60, .star = 4, .refine = 1 },
    };
    for (cases) |engine| {
        want.engine = engine;
        try testing.expectEqual(@as(?Need, .new), needsOf(save, 1041, on, want).engine);
    }
    want = usual;
    want.discs[2].?.level = 14;
    try testing.expectEqual(@as(?Need, .new), needsOf(save, 1041, on, want).discs[2]);
    want = usual;
    const moved = try a.dupe(savefile.Line, usual.discs[2].?.lines);
    moved[1].add -= 1;
    want.discs[2].?.lines = moved;
    try testing.expectEqual(@as(?Need, .new), needsOf(save, 1041, on, want).discs[2]);
    // A substat twice isn't the same as two different ones.
    want.discs[2].?.lines = &.{ usual.discs[2].?.lines[0], usual.discs[2].?.lines[1], usual.discs[2].?.lines[1], usual.discs[2].?.lines[3], usual.discs[2].?.lines[4] };
    try testing.expectEqual(@as(?Need, .new), needsOf(save, 1041, on, want).discs[2]);

    // Put on since the save was written: what it still shows on them is in the bag now.
    var later = on;
    later.discs[1] = .{ .id = 34342, .level = 15, .lines = &.{.{ .key = 12103, .base = 79 }} };
    later.engine = spare_engine;
    const back = needsOf(save, 1041, later, usual);
    try testing.expectEqual(@as(?Need, .{ .spare = 2 }), back.discs[1]);
    try testing.expectEqual(@as(?Need, .{ .spare = 1 }), back.engine);
}

test "the loadout file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try testNames(a);
    const save = try savefile.parse(a, try gearedSave(a));
    const on = try wornBy(a, save, save.character(1041).?);
    var want = try gearOf(a, plume, sheet.attack_gear);
    want.discs[1].?.lines = &.{ .{ .key = 12103, .base = 79 }, .{ .key = 21103, .base = 480, .add = 6 }, .{ .key = 20103, .base = 240, .add = 6 } };
    const text = try file(a, names, save, 1041, on, want, needsOf(save, 1041, on, want), .{ .strict = false });
    try testing.expect(std.mem.startsWith(u8, text, "{\"avatars\":[{\"avatar_id\":1041,\"weapon\":{\"id\":14164,\"level\":60,\"star\":5,\"refine\":1},\"drive_discs\":[{\"slot\":1,\"id\":34341,\"level\":15,\"star\":5,\"properties\":[{\"key\":11103,\"base_value\":550,\"add_value\":0},{\"key\":21103,\"base_value\":480,\"add_value\":6},"));
    // The spare one as the save has it, Crit Rate first, so the server finds it.
    try expectHolds(text, "{\"slot\":2,\"id\":34342,\"level\":15,\"star\":5,\"properties\":[{\"key\":12103,\"base_value\":79,\"add_value\":0},{\"key\":20103,\"base_value\":240,\"add_value\":6},{\"key\":21103,\"base_value\":480,\"add_value\":6}]}");
    // Disc 5 is on already, and is written with its line of 0 rolls.
    try expectHolds(text, "{\"slot\":5,\"id\":32845,\"level\":15,\"star\":5,\"properties\":[{\"key\":23103,\"base_value\":600,\"add_value\":0},{\"key\":21103,\"base_value\":480,\"add_value\":0}]}");
    try expectHolds(text, "\"slot\":6,");
    // The W-Engine is on already by the save, and is named all the same: Battle-stats writes that only when the
    // player leaves, so in the game another one may be on.
    try testing.expectEqualStrings(text, try file(a, names, save, 1041, on, want, needsOf(save, 1041, on, want), .{ .strict = true }));
    // One that's on and would be refused is left out: no server takes a Modification of 0, nor a strict one any
    // its level doesn't have.
    for ([_]struct { level: u32, star: u32, strict: bool, named: bool }{
        .{ .level = 60, .star = 0, .strict = false, .named = false },
        .{ .level = 60, .star = 4, .strict = false, .named = true },
        .{ .level = 60, .star = 4, .strict = true, .named = false },
        // Both sides of a level where the Modification goes up.
        .{ .level = 50, .star = 4, .strict = true, .named = true },
        .{ .level = 50, .star = 5, .strict = true, .named = true },
        .{ .level = 51, .star = 4, .strict = true, .named = false },
        .{ .level = 1, .star = 1, .strict = true, .named = true },
    }) |case| {
        var odd = on;
        odd.engine.?.level = case.level;
        odd.engine.?.star = case.star;
        const said = try file(a, names, save, 1041, odd, odd, needsOf(save, 1041, odd, odd), .{ .strict = case.strict });
        try testing.expectEqual(case.named, std.mem.indexOf(u8, said, "weapon") != null);
        try expectHolds(said, "\"slot\":6,");
    }

    want.engine = spare_engine;
    const both = try file(a, names, save, 1041, on, want, needsOf(save, 1041, on, want), .{ .strict = true });
    try testing.expect(std.mem.startsWith(u8, both, "{\"avatars\":[{\"avatar_id\":1041,\"weapon\":{\"id\":14160,\"level\":60,\"star\":5,\"refine\":1},\"drive_discs\":[{\"slot\":1,"));
    for (1..7) |slot| try expectHolds(both, try std.fmt.allocPrint(a, "\"slot\":{d},", .{slot}));
}

fn expectHolds(text: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, text, part) != null) return;
    std.debug.print("\n== not in it: {s}\n== the text: {s}\n", .{ part, text });
    return error.TestExpectedPart;
}

test "an odd disc that's on is left out for a strict server" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try testNames(a);
    // A stat names.json doesn't have, a value it doesn't, and a substat twice.
    for ([_][]const [3]u32{
        &.{ .{ 12102, 750, 0 }, .{ 777, 5, 2 } },
        &.{ .{ 12102, 750, 0 }, .{ 21103, 500, 2 } },
        &.{ .{ 12102, 700, 0 }, .{ 21103, 480, 2 } },
        &.{ .{ 12102, 750, 0 }, .{ 21103, 480, 2 }, .{ 21103, 480, 3 } },
        // Rolls on the main stat, and more on a substat than it can hold.
        &.{ .{ 12102, 750, 2 }, .{ 21103, 480, 2 } },
        &.{ .{ 12102, 750, 0 }, .{ 21103, 480, 16 } },
        // Crit Rate can't be disc 6's main stat.
        &.{ .{ 20103, 600, 0 }, .{ 21103, 480, 2 } },
    }) |lines| {
        var what = try geared(a);
        const discs = try a.dupe(savefile.DiscIn, what.discs);
        discs[5].lines = lines;
        what.discs = discs;
        const save = try savefile.parse(a, try savefile.made(a, what));
        const on = try wornBy(a, save, save.character(1041).?);
        try testing.expect(oddDisc(names, on.discs[5].?));
        for (on.discs[0..5]) |disc| try testing.expect(!oddDisc(names, disc.?));
        // Everything else changes, that one stays.
        var want = on;
        want.engine = spare_engine;
        const needs = needsOf(save, 1041, on, want);
        try expectNeeds(.{ .on, .on, .on, .on, .on, .on, .{ .spare = 2 } }, needs);
        const strict = try file(a, names, save, 1041, on, want, needs, .{ .strict = true });
        try testing.expect(std.mem.indexOf(u8, strict, "\"slot\":6") == null);
        try expectHolds(strict, "\"slot\":5");
        try expectHolds(try file(a, names, save, 1041, on, want, needs, .{ .strict = false }), "\"slot\":6");
    }
    // One roll on the main stat is how some servers write it.
    try testing.expect(!oddDisc(names, .{ .id = 34346, .level = 15, .lines = &.{ .{ .key = 12102, .base = 750, .add = 1 }, .{ .key = 21103, .base = 480, .add = 15 } } }));
    // A substat like the main stat is fine, though the game never makes one: disc 3 has Flat DEF twice.
    try testing.expectEqual(@as(u32, 13103), sheet.attack_gear[2].subs[3].key);
}

test "what's on that the server doesn't have is left out" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try testNames(a);
    // Disc 6 is of a set from a newer version, and so is the W-Engine: any server refuses the whole file for one.
    var what = try geared(a);
    const discs = try a.dupe(savefile.DiscIn, what.discs);
    discs[5].id = 65046;
    what.discs = discs;
    const save = try savefile.parse(a, try savefile.made(a, what));
    const on = try wornBy(a, save, save.character(1041).?);
    var want = on;
    want.discs[0].?.lines = &.{ .{ .key = 11103, .base = 550 }, .{ .key = 21103, .base = 480, .add = 1 } };
    const needs = needsOf(save, 1041, on, want);
    for ([_]bool{ false, true }) |strict| {
        const text = try file(a, names, save, 1041, on, want, needs, .{ .strict = strict, .w_engines = &.{14160}, .disc_sets = &.{ 328, 343 } });
        try testing.expect(std.mem.indexOf(u8, text, "\"slot\":6") == null);
        try testing.expect(std.mem.indexOf(u8, text, "weapon") == null);
        for (1..6) |slot| try expectHolds(text, try std.fmt.allocPrint(a, "\"slot\":{d},", .{slot}));
    }
    // Lists that couldn't be read say nothing about it.
    const unread = try file(a, names, save, 1041, on, want, needs, .{ .strict = false });
    try expectHolds(unread, "\"slot\":6,");
    try expectHolds(unread, "\"weapon\":{\"id\":14164,");
}

test "what each server answers" {
    const cases = [_]struct { []const u8, Answer }{
        .{ "Applied for player 666\nAgent 1041\n  W-Engine 14164 L60 R1 unchanged\n  Disc 1 (34341) unchanged\n  Disc 2 (34342) inventory\n  Disc 3 (34343) created\n", .{ .new = 1, .spare = 1, .reconnect = false } },
        .{ "Applied but client sync failed. Reconnect to refresh equipment for player 666\nAgent 1041\n  Disc 3 (34343) created\n", .{ .new = 1, .spare = 0, .reconnect = true } },
        // With what the first command of the day prints while rmctl is built, and Windows' line ends.
        .{ "compiling rmctl\r\nApplied for player 666\r\nAgent 1041\r\n  W-Engine 14160 L60 R1 created\r\n  Disc 1 (34341) unchanged\r\n", .{ .new = 1, .spare = 0, .reconnect = false } },
        .{ "Applied: 1 Agent(s).\nDrive Discs: 3 kept, 1 reused from the inventory, 2 new.\nW-Engines: 0 kept, 0 reused from the inventory, 1 new.\nWhat they stop wearing stays in the inventory. Mindscape, Potential and other Agents are not touched.\n", .{ .new = 3, .spare = 1, .reconnect = false } },
    };
    for (cases) |case| try testing.expectEqual(case[1], answerOf(case[0]).?);
    for ([_][]const u8{
        "",
        "Preview (no changes) for player 666\nAgent 1041\n  Disc 3 (34343) created\n",
        "Preview, nothing changed: 1 Agent(s).\nDrive Discs: 3 kept, 1 reused from the inventory, 2 new.\n",
        "Applied something else\n",
        "Applied: 1 Agent(s).\nDrive Discs: some kept.\n",
    }) |text| try testing.expectEqual(null, answerOf(text));
}

// ---- the save edit's tests ----

/// One field of a message: its number, all its bytes, and what it holds when it's a message.
const Raw = struct { number: u32, all: []const u8, payload: []const u8 };

fn rawFields(a: std.mem.Allocator, bytes: []const u8) ![]const Raw {
    var out: std.ArrayList(Raw) = .empty;
    var reader: protobuf.Reader = .{ .bytes = bytes };
    while (true) {
        const start = reader.at;
        const item = (try reader.next()) orelse break;
        try out.append(a, .{ .number = item.number, .all = bytes[start..reader.at], .payload = if (item.value == .bytes) item.value.bytes else "" });
    }
    return out.items;
}

fn rawField(fields: []const Raw, number: u32, nth: usize) ![]const u8 {
    var left = nth;
    for (fields) |field| {
        if (field.number != number) continue;
        if (left == 0) return field.all;
        left -= 1;
    }
    return error.TestNoField;
}

/// The fields of character `id`'s entry in a save.
fn entryOf(a: std.mem.Allocator, bytes: []const u8, id: u32) ![]const Raw {
    for (try rawFields(a, bytes)) |section| {
        if (section.number != 2) continue;
        for (try rawFields(a, section.payload)) |entry| {
            const fields = try rawFields(a, entry.payload);
            var first: protobuf.Reader = .{ .bytes = fields[0].all };
            if ((try first.next()).?.value.varint == id) return fields;
        }
    }
    return error.TestNoEntry;
}

fn sectionOf(a: std.mem.Allocator, bytes: []const u8, number: u32) ![]const u8 {
    for (try rawFields(a, bytes)) |section| if (section.number == number) return section.payload;
    return error.TestNoSection;
}

/// The saved gear with another set's disc 5, which has a Fire DMG Bonus.
fn wantFire(a: std.mem.Allocator) !Gear {
    var want = try gearOf(a, plume, sheet.attack_gear);
    want.discs[4] = .{ .id = 34345, .level = 15, .lines = &.{.{ .key = 31603, .base = 750 }} };
    return want;
}

test "a disc in a save is written as the servers write it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = try gearedSave(a);
    const disc = try inSave(a, old, 1041, try wantFire(a));
    try expectNeeds(.{ .on, .on, .on, .on, .new, .on, .on }, disc.needs);
    // Number 9, 34345, level 15, 5 stars, then five lines, the four empty ones as zeros.
    const empty = [_]u8{ 0x2a, 0x06, 0x08, 0x00, 0x10, 0x00, 0x18, 0x00 };
    const wanted = [_]u8{ 0x0a, 0x35, 0x08, 0x09, 0x10, 0xa9, 0x8c, 0x02, 0x18, 0x0f, 0x20, 0x05, 0x2a, 0x09, 0x08, 0xf3, 0xf6, 0x01, 0x10, 0xee, 0x05, 0x18, 0x00 } ++ empty ++ empty ++ empty ++ empty;
    const section = try sectionOf(a, disc.bytes, 4);
    try testing.expectEqualSlices(u8, &wanted, section[section.len - wanted.len ..]);
    try testing.expectEqualSlices(u8, &.{ 0x58, 0x89, 0x80, 0x08 }, try rawField(try entryOf(a, disc.bytes, 1041), 11, 4));

    var phase = try gearOf(a, spare_engine, sheet.attack_gear);
    phase.engine.?.refine = 2;
    const engine = try inSave(a, old, 1041, phase);
    try expectNeeds(.{ .on, .on, .on, .on, .on, .on, .new }, engine.needs);
    const engines = try sectionOf(a, engine.bytes, 3);
    const made = [_]u8{ 0x0a, 0x0b, 0x08, 0x03, 0x10, 0xd0, 0x6e, 0x18, 0x3c, 0x20, 0x05, 0x28, 0x02 };
    try testing.expectEqualSlices(u8, &made, engines[engines.len - made.len ..]);
    try testing.expectEqualSlices(u8, &.{ 0x50, 0x83, 0x80, 0x04 }, try rawField(try entryOf(a, engine.bytes, 1041), 10, 0));
}

/// Whether only what a gear change may touch differs between two saves: the W-Engine and disc sections hold
/// what they held and maybe more after it, and character `id`'s fields 10 and 11 are new.
fn expectOnlyGear(a: std.mem.Allocator, old: []const u8, new: []const u8, id: u32) !void {
    const before = try rawFields(a, old);
    const after = try rawFields(a, new);
    try testing.expectEqual(before.len, after.len);
    for (before, after) |was, is| {
        try testing.expectEqual(was.number, is.number);
        switch (was.number) {
            3, 4 => try testing.expect(std.mem.startsWith(u8, is.payload, was.payload)),
            2 => {
                const entries = try rawFields(a, was.payload);
                const now = try rawFields(a, is.payload);
                try testing.expectEqual(entries.len, now.len);
                var changed: usize = 0;
                for (entries, now) |one, other| {
                    if (std.mem.eql(u8, one.all, other.all)) continue;
                    changed += 1;
                    const fields = try rawFields(a, one.payload);
                    const new_fields = try rawFields(a, other.payload);
                    try testing.expectEqualSlices(u8, fields[0].all, new_fields[0].all);
                    try testing.expectEqual(fields.len, new_fields.len);
                    for (fields, new_fields) |field, new_field| {
                        try testing.expectEqual(field.number, new_field.number);
                        if (field.number != 10 and field.number != 11) try testing.expectEqualSlices(u8, field.all, new_field.all);
                    }
                }
                try testing.expect(changed <= 1);
            },
            else => try testing.expectEqualSlices(u8, was.all, is.all),
        }
    }
    _ = try entryOf(a, new, id);
}

test "nothing else in the save changes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A field nobody knows after each section, and the server's own field 5.
    var bytes: std.ArrayList(u8) = .empty;
    for (try rawFields(a, try gearedSave(a)), 0..) |section, i| {
        try bytes.appendSlice(a, section.all);
        try protobuf.appendNumber(&bytes, a, 99, 127 + i);
    }
    try protobuf.appendMessage(&bytes, a, 5, &.{ 0x0A, 0x02, 0x08, 0x01 });
    const old = bytes.items;
    var want = try wantFire(a);
    want.engine = spare_engine;
    want.discs[1].?.lines = &.{ .{ .key = 12103, .base = 79 }, .{ .key = 20103, .base = 240, .add = 6 }, .{ .key = 21103, .base = 480, .add = 6 } };
    want.discs[0] = null;
    const edited = try inSave(a, old, 1041, want);
    try expectNeeds(.{ null, .{ .spare = 7 }, .on, .on, .new, .on, .{ .spare = 2 } }, edited.needs);
    try expectOnlyGear(a, old, edited.bytes, 1041);

    // It reads back as what was asked for, and what wasn't is as it was.
    const save = try savefile.parse(a, edited.bytes);
    const was = try savefile.parse(a, old);
    try testing.expectEqual(was.characters.len, save.characters.len);
    const on = try wornBy(a, save, save.character(1041).?);
    try expectNeeds(.{ null, .on, .on, .on, .on, .on, .on }, needsOf(save, 1041, on, want));
    try testing.expectEqual(@as(u32, 34341), on.discs[0].?.id);
    try testing.expectEqual(@as(u32, 0x20001), save.character(1041).?.equipment_uids[0]);
    try testing.expectEqualDeep(was.character(1331).?, save.character(1331).?);
    // Nothing was taken away: what came off is in the bag.
    try testing.expectEqual(was.discs.len + 1, save.discs.len);
    try testing.expectEqual(was.w_engines.len, save.w_engines.len);

    // Asked for again, there's nothing to do, and not a byte changes.
    const again = try inSave(a, edited.bytes, 1041, want);
    try testing.expectEqualSlices(u8, edited.bytes, again.bytes);
}

test "a spare one is worn, not copied" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = try gearedSave(a);
    var want = try gearOf(a, spare_engine, sheet.attack_gear);
    want.discs[1].?.lines = &.{ .{ .key = 12103, .base = 79 }, .{ .key = 20103, .base = 240, .add = 6 }, .{ .key = 21103, .base = 480, .add = 6 } };
    const edited = try inSave(a, old, 1041, want);
    try testing.expectEqualSlices(u8, try sectionOf(a, old, 3), try sectionOf(a, edited.bytes, 3));
    try testing.expectEqualSlices(u8, try sectionOf(a, old, 4), try sectionOf(a, edited.bytes, 4));
    const who = (try savefile.parse(a, edited.bytes)).character(1041).?;
    try testing.expectEqual(@as(u32, 0x10002), who.weapon_uid);
    try testing.expectEqualSlices(u32, &.{ 0x20001, 0x20007, 0x20003, 0x20004, 0x20005, 0x20006 }, who.equipment_uids);
}

test "packed numbers stay packed, and missing ones are added" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var what = try geared(a);
    what.packed_worn = true;
    const old = try savefile.made(a, what);
    const edited = try inSave(a, old, 1041, try wantFire(a));
    try expectOnlyGear(a, old, edited.bytes, 1041);
    try testing.expectEqualSlices(u32, &.{ 0x20001, 0x20002, 0x20003, 0x20004, 0x20009, 0x20006 }, (try savefile.parse(a, edited.bytes)).character(1041).?.equipment_uids);

    // An entry with no worn numbers at all, in a save with no W-Engine section.
    var bare: std.ArrayList(u8) = .empty;
    var entry: std.ArrayList(u8) = .empty;
    try protobuf.appendNumber(&entry, a, 1, 1041);
    try protobuf.appendNumber(&entry, a, 2, 60);
    var section: std.ArrayList(u8) = .empty;
    try protobuf.appendMessage(&section, a, 1, entry.items);
    try protobuf.appendMessage(&bare, a, 1, &.{ 0x08, 0x01 });
    try protobuf.appendMessage(&bare, a, 2, section.items);
    var one: Gear = .{ .engine = plume };
    one.discs[5] = .{ .id = 34346, .level = 0, .lines = &.{.{ .key = 12102, .base = 750 }} };
    const first = try inSave(a, bare.items, 1041, one);
    const save = try savefile.parse(a, first.bytes);
    try testing.expectEqual(@as(u32, 0x10000), save.character(1041).?.weapon_uid);
    try testing.expectEqualSlices(u32, &.{ 0, 0, 0, 0, 0, 0x20000 }, save.character(1041).?.equipment_uids);
    try testing.expectEqual(@as(u32, 14164), save.w_engines[0].id);
    try testing.expectEqual(@as(u32, 34346), save.discs[0].id);
    try testing.expectEqual(@as(usize, 5), save.discs[0].lines.len);
}

test "the next free number" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualSlices(u32, &.{ 9, 10 }, try nextNumbers(a, &.{ 1, 8, 3 }, 2));
    // Past the last one it starts over, at the first one nobody has.
    try testing.expectEqualSlices(u32, &.{2}, try nextNumbers(a, &.{ 65535, 0, 1 }, 1));
    try testing.expectEqualSlices(u32, &.{ 65535, 0, 2 }, try nextNumbers(a, &.{ 65534, 1 }, 3));
    try testing.expectEqualSlices(u32, &.{0}, try nextNumbers(a, &.{}, 1));
    try testing.expectEqualSlices(u32, &.{}, try nextNumbers(a, &.{4}, 0));
}

test "a full inventory, a character not in the save, a broken save" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var what = try geared(a);
    var many: std.ArrayList(savefile.DiscIn) = .empty;
    try many.appendSlice(a, what.discs);
    while (many.items.len < most_discs) try many.append(a, .{ .uid = @intCast(many.items.len + 1), .id = 34341, .lines = &.{.{ 11103, 550, 0 }} });
    what.discs = many.items;
    const full = try savefile.made(a, what);
    try testing.expectError(error.InventoryFull, inSave(a, full, 1041, try wantFire(a)));
    // A spare one takes no room.
    var spare = try gearOf(a, plume, sheet.attack_gear);
    spare.discs[0].?.lines = &.{.{ .key = 11103, .base = 550 }};
    try testing.expectEqual(@as(?Need, .{ .spare = 9 }), (try inSave(a, full, 1041, spare)).needs.discs[0]);
    // One less leaves room for exactly one.
    what.discs = many.items[0 .. most_discs - 1];
    _ = try inSave(a, try savefile.made(a, what), 1041, try wantFire(a));

    var engines: std.ArrayList(savefile.WEngine) = .empty;
    while (engines.items.len < most_w_engines) try engines.append(a, .{ .uid = @intCast(engines.items.len + 1), .id = 14001, .level = 1, .star = 1, .refine = 1 });
    var crowded = try geared(a);
    crowded.engines = engines.items;
    try testing.expectError(error.InventoryFull, inSave(a, try savefile.made(a, crowded), 1041, .{ .engine = plume }));

    const old = try gearedSave(a);
    try testing.expectError(error.NotInSave, inSave(a, old, 1999, .{ .engine = plume }));
    try testing.expectError(error.Malformed, inSave(a, old[0 .. old.len - 1], 1041, .{ .engine = plume }));
    try testing.expectError(error.NotInSave, inSave(a, "", 1041, .{ .engine = plume }));
}

test "a number no server gives is never used" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The servers keep numbers in 16 bits, so these can only come from a damaged save.
    var what = try geared(a);
    const discs = try a.dupe(savefile.DiscIn, what.discs);
    discs[6].uid = std.math.maxInt(u32);
    what.discs = discs;
    what.engines = &.{ .{ .uid = 1, .id = 14164, .level = 60, .star = 5, .refine = 1 }, .{ .uid = 70000, .id = 14160, .level = 60, .star = 5, .refine = 1 } };
    var want = try gearOf(a, spare_engine, sheet.attack_gear);
    want.discs[1].?.lines = &.{ .{ .key = 12103, .base = 79 }, .{ .key = 20103, .base = 240, .add = 6 }, .{ .key = 21103, .base = 480, .add = 6 } };
    const edited = try inSave(a, try savefile.made(a, what), 1041, want);
    try expectNeeds(.{ .on, .new, .on, .on, .on, .on, .new }, edited.needs);
    const who = (try savefile.parse(a, edited.bytes)).character(1041).?;
    try testing.expectEqual(@as(u32, 0x10000), who.weapon_uid);
    try testing.expectEqual(@as(u32, 0x20000), who.equipment_uids[1]);
}

test "what they have on afterwards, as the server keeps it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const save = try savefile.parse(a, try gearedSave(a));
    const on = try wornBy(a, save, save.character(1041).?);
    var want = try gearOf(a, spare_engine, sheet.attack_gear);
    want.discs[1].?.lines = &.{ .{ .key = 12103, .base = 79 }, .{ .key = 21103, .base = 480, .add = 6 }, .{ .key = 20103, .base = 240, .add = 6 } };
    want.discs[2] = null;
    want.discs[5].?.level = 9;
    const needs = needsOf(save, 1041, on, want);
    const after = try afterwards(a, save, on, want, needs);
    try testing.expectEqual(spare_engine, after.engine.?);
    // The spare one has its own order, and disc 5 its line with 0 rolls: the server looks for exactly these.
    try testing.expectEqual(@as(u32, 20103), after.discs[1].?.lines[1].key);
    try testing.expectEqual(@as(usize, 2), after.discs[4].?.lines.len);
    // What wasn't asked for stays, and a new one is what was asked for.
    try testing.expectEqual(on.discs[2].?.id, after.discs[2].?.id);
    try testing.expectEqual(@as(u32, 9), after.discs[5].?.level);
    // With that on, there's nothing left to do.
    try testing.expectEqual(Needs.Count{ .new = 0, .spare = 0, .on = 6 }, needsOf(save, 1041, after, want).count());
}
