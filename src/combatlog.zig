//! The private combat logger's files in a battle folder: `combat-log.json`, its record of every
//! hit, and `battle.txt`, when the battle started and ended. This file only reads the logger's
//! files, never its code.
//!
//! `combat-log.json` is large (a few MB: about 85 tables, `hits` among them with about 150 columns
//! by thousands of rows), so it's streamed in two passes, and only what's kept is allocated.

const std = @import("std");

pub const SkillHits = struct { skill: u64, hits: u32 };

pub const Attacker = struct {
    name: []const u8,
    damage: f64,
    /// Each numeric skill ID of at least 1,000,000 this attacker used, with how many hits, in the
    /// order they were first used.
    skills: []const SkillHits,
};

pub const Log = struct {
    /// `durationSeconds`: the battle clock, without pauses.
    clock_s: ?f64 = null,
    /// The largest `enemy_hp_after + damage` over the hits (a hit with no damage counts it as 0).
    enemy_hp: ?f64 = null,
    /// Everyone who hit something, the enemies too, in the order of their first hit.
    attackers: []const Attacker = &.{},
};

const Error = error{ Unreadable, OutOfMemory };

/// error.Unreadable when it isn't a JSON object, or `hits` can't be read: neither an array of hit
/// objects (`combat-log/1`) nor a table with `columns` and `rows` (`combat-log/2`). With no `hits`
/// at all, a log has no attackers. Everything kept is in `arena`, none of it in `bytes`.
pub fn parse(arena: std.mem.Allocator, bytes: []const u8) Error!Log {
    // The first pass checks the whole document and reads what the rows need, wherever it is; the
    // second reads the hits.
    var first: Reader = .init(arena, bytes);
    defer first.scanner.deinit();
    const shape = try readShape(&first);
    var log: Log = .{ .clock_s = shape.clock_s };
    if (shape.hits == .none) return log;

    var r: Reader = .init(arena, bytes);
    defer r.scanner.deinit();
    var tally: Tally = .{ .arena = arena };
    _ = try r.next();
    while (try r.key(Top)) |k| {
        if (k != .hits) {
            try r.skip();
            continue;
        }
        switch (shape.hits) {
            .objects => try readObjects(&r, &tally),
            .table => try readTable(&r, &shape, &tally),
            .none => unreachable,
        }
        break;
    }
    log.enemy_hp = tally.enemy_hp;
    log.attackers = try tally.result();
    return log;
}

pub const TeamMember = struct { id: u32, bangboo: bool };

/// Each member's damage (null when no attacker is theirs) and the total over the members.
pub const TeamDamage = struct { each: []?u64, total: ?u64 };

/// Each attacker is the team member its skill IDs name most often: an agent's are its ID × 1000
/// plus a number, a Bangboo's its ID × 100 plus a number. Ties go to the one first in `team`; an
/// attacker whose skills name no member (an enemy) is nobody's. Sums are rounded to whole numbers.
/// `each` belongs to the caller.
pub fn teamDamage(allocator: std.mem.Allocator, log: Log, team: []const TeamMember) !TeamDamage {
    const sums = try allocator.alloc(?f64, team.len);
    defer allocator.free(sums);
    @memset(sums, null);
    for (log.attackers) |a| {
        const m = memberOf(a, team) orelse continue;
        sums[m] = (sums[m] orelse 0) + a.damage;
    }
    const each = try allocator.alloc(?u64, team.len);
    var total: ?u64 = null;
    for (each, sums) |*e, sum| {
        e.* = if (sum) |s| whole(s) else null;
        if (e.*) |v| total = (total orelse 0) +| v;
    }
    return .{ .each = each, .total = total };
}

fn memberOf(a: Attacker, team: []const TeamMember) ?usize {
    var best: ?usize = null;
    var most: u64 = 0;
    for (team, 0..) |member, i| {
        const per: u64 = if (member.bangboo) 100 else 1000;
        var votes: u64 = 0;
        for (a.skills) |s| {
            if (s.skill / per == member.id) votes += s.hits;
        }
        if (votes > most) {
            most = votes;
            best = i;
        }
    }
    return best;
}

/// `x` rounded to a whole number: 0 when that isn't above 0 (or `x` isn't a number), and the
/// largest `u64` when it's more than a `u64` holds.
pub fn whole(x: f64) u64 {
    const rounded = @round(x);
    if (!(rounded > 0)) return 0;
    if (rounded >= 0x1p64) return std.math.maxInt(u64);
    return @intFromFloat(rounded);
}

pub const Times = struct { awake_ms: ?i64 = null, destroy_ms: ?i64 = null };

/// `battle.txt`'s `awake_unix_ms` and `destroy_unix_ms` lines (`key=value`); one that's missing or
/// isn't a whole number is null.
pub fn times(text: []const u8) Times {
    var out: Times = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const name = std.mem.trim(u8, line[0..eq], " \t");
        const value = std.fmt.parseInt(i64, std.mem.trim(u8, line[eq + 1 ..], " \t\r"), 10) catch null;
        if (std.mem.eql(u8, name, "awake_unix_ms")) out.awake_ms = value;
        if (std.mem.eql(u8, name, "destroy_unix_ms")) out.destroy_ms = value;
    }
    return out;
}

// Reading combat-log.json.

/// The top-level keys read.
const Top = enum { durationSeconds, hits, other };
/// The `combat-log/2` hits table's keys read.
const TableKey = enum { columns, values, rows, other };
/// The columns of a hit read: the first `read_columns`, then `other` for the rest.
const Column = enum { attacker, skill_id, damage, enemy_hp_after, other };
const read_columns = 4;

/// Where a name's text is: in the input (copied when kept), copied into the arena for a `values`
/// list (kept for the whole read), or copied into the arena for one row (freed unless kept).
const Origin = enum { input, list, row };
const Name = struct { text: []const u8, origin: Origin };
/// One value read: a number, a name (only the attacker's are kept), or anything else.
const Cell = union(enum) { none, number: f64, name: Name };
/// A hit's cells, by `Column`.
const Hit = [read_columns]Cell;

const Shape = struct {
    clock_s: ?f64 = null,
    hits: enum { none, objects, table } = .none,
    /// Where each column is in a row, when `columns` names it.
    at: [read_columns]?usize = @splat(null),
    /// Each column's `values` list, when it has one: its rows' cells are indexes into it.
    lists: [read_columns]?[]const Cell = @splat(null),

    fn columnAt(shape: *const Shape, i: usize) ?usize {
        for (shape.at, 0..) |at, c| if (at == i) return c;
        return null;
    }
};

/// The first pass: the whole document is checked, and only the battle clock, which column is
/// which and the `values` lists of the columns read are kept. Only the first `hits` is read.
fn readShape(r: *Reader) Error!Shape {
    var shape: Shape = .{};
    if (try r.peek() != .object_begin) return error.Unreadable;
    _ = try r.next();
    while (try r.key(Top)) |k| switch (k) {
        .durationSeconds => shape.clock_s = try r.number(),
        .hits => if (shape.hits != .none) try r.skip() else switch (try r.peek()) {
            .array_begin => {
                try r.skip();
                shape.hits = .objects;
            },
            .object_begin => {
                try readTableShape(r, &shape);
                shape.hits = .table;
            },
            else => return error.Unreadable,
        },
        .other => try r.skip(),
    };
    if (try r.next() != .end_of_document) return error.Unreadable;
    return shape;
}

fn readTableShape(r: *Reader, shape: *Shape) Error!void {
    _ = try r.next();
    var columns = false;
    var rows = false;
    while (try r.key(TableKey)) |k| switch (k) {
        .columns => {
            try readColumns(r, &shape.at);
            columns = true;
        },
        .values => try readValues(r, &shape.lists),
        .rows => {
            if (try r.peek() != .array_begin) return error.Unreadable;
            try r.skip();
            rows = true;
        },
        .other => try r.skip(),
    };
    if (!columns or !rows) return error.Unreadable;
}

fn readColumns(r: *Reader, at: *[read_columns]?usize) Error!void {
    if (try r.peek() != .array_begin) return error.Unreadable;
    _ = try r.next();
    at.* = @splat(null);
    var i: usize = 0;
    while (try r.peek() != .array_end) : (i += 1) {
        if (try r.peek() != .string) {
            try r.skip();
            continue;
        }
        const name = stringOf(try r.nextAlloc()) orelse return error.Unreadable;
        defer if (name.owned) r.arena.free(name.text);
        const c = std.meta.stringToEnum(Column, name.text) orelse continue;
        if (c != .other and at[@intFromEnum(c)] == null) at[@intFromEnum(c)] = i;
    }
    _ = try r.next();
}

fn readValues(r: *Reader, lists: *[read_columns]?[]const Cell) Error!void {
    if (try r.peek() != .object_begin) return error.Unreadable;
    _ = try r.next();
    while (try r.key(Column)) |c| {
        if (c == .other) {
            try r.skip();
            continue;
        }
        if (try r.peek() != .array_begin) return error.Unreadable;
        _ = try r.next();
        var list: std.ArrayList(Cell) = .empty;
        while (try r.peek() != .array_end) try list.append(r.arena, try r.cell(c == .attacker, .list));
        _ = try r.next();
        lists[@intFromEnum(c)] = list.items;
    }
}

/// The second pass, `combat-log/2`: each row's cells in the columns read, the rest skipped.
fn readTable(r: *Reader, shape: *const Shape, tally: *Tally) Error!void {
    _ = try r.next();
    while (try r.key(TableKey)) |k| {
        if (k != .rows) {
            try r.skip();
            continue;
        }
        _ = try r.next();
        while (try r.peek() != .array_end) {
            if (try r.peek() != .array_begin) {
                try r.skip();
                continue;
            }
            _ = try r.next();
            var hit: Hit = @splat(.none);
            var i: usize = 0;
            while (try r.peek() != .array_end) : (i += 1) {
                const c = shape.columnAt(i) orelse {
                    try r.skip();
                    continue;
                };
                hit[c] = if (shape.lists[c]) |list|
                    lookup(list, try r.number())
                else
                    try r.cell(c == @intFromEnum(Column.attacker), .row);
            }
            _ = try r.next();
            try tally.add(hit);
        }
        _ = try r.next();
    }
}

/// The second pass, `combat-log/1`: each hit object's fields read, the rest skipped.
fn readObjects(r: *Reader, tally: *Tally) Error!void {
    _ = try r.next();
    while (try r.peek() != .array_end) {
        if (try r.peek() != .object_begin) {
            try r.skip();
            continue;
        }
        _ = try r.next();
        var hit: Hit = @splat(.none);
        while (try r.key(Column)) |c| {
            if (c == .other) {
                try r.skip();
                continue;
            }
            hit[@intFromEnum(c)] = try r.cell(c == .attacker, .row);
        }
        try tally.add(hit);
    }
    _ = try r.next();
}

/// A row's index into a `values` list; null, or an index that isn't one of the list's, reads as
/// nothing.
fn lookup(list: []const Cell, index: ?f64) Cell {
    const i = index orelse return .none;
    if (!(i >= 0) or i >= @as(f64, @floatFromInt(list.len)) or @floor(i) != i) return .none;
    return list[@intFromFloat(i)];
}

/// A skill ID kept for its attacker: a whole number of at least 1,000,000.
fn skillId(cell: Cell) ?u64 {
    const x = switch (cell) {
        .number => |n| n,
        else => return null,
    };
    if (!(x >= 1_000_000) or x >= 0x1p64 or @floor(x) != x) return null;
    return @intFromFloat(x);
}

fn numberIn(cell: Cell) ?f64 {
    return switch (cell) {
        .number => |n| n,
        else => null,
    };
}

/// The attackers so far, by name.
const Tally = struct {
    arena: std.mem.Allocator,
    enemy_hp: ?f64 = null,
    attackers: std.StringArrayHashMapUnmanaged(Sums) = .empty,

    const Sums = struct { damage: f64 = 0, skills: std.ArrayList(SkillHits) = .empty };

    fn add(t: *Tally, hit: Hit) Error!void {
        const damage = numberIn(hit[@intFromEnum(Column.damage)]);
        if (numberIn(hit[@intFromEnum(Column.enemy_hp_after)])) |after| {
            const before = after + (damage orelse 0);
            if (t.enemy_hp == null or before > t.enemy_hp.?) t.enemy_hp = before;
        }
        const name = switch (hit[@intFromEnum(Column.attacker)]) {
            .name => |n| n,
            else => return,
        };
        const sums = if (t.attackers.getPtr(name.text)) |found| found: {
            // The arena's last allocation, so its room is taken back.
            if (name.origin == .row) t.arena.free(name.text);
            break :found found;
        } else new: {
            const kept = if (name.origin == .input) try t.arena.dupe(u8, name.text) else name.text;
            try t.attackers.put(t.arena, kept, .{});
            break :new t.attackers.getPtr(kept).?;
        };
        sums.damage += damage orelse 0;
        const skill = skillId(hit[@intFromEnum(Column.skill_id)]) orelse return;
        for (sums.skills.items) |*s| {
            if (s.skill == skill) {
                s.hits +|= 1;
                break;
            }
        } else try sums.skills.append(t.arena, .{ .skill = skill, .hits = 1 });
    }

    fn result(t: *Tally) Error![]const Attacker {
        const out = try t.arena.alloc(Attacker, t.attackers.count());
        for (out, t.attackers.keys(), t.attackers.values()) |*o, name, sums| {
            o.* = .{ .name = name, .damage = sums.damage, .skills = sums.skills.items };
        }
        return out;
    }
};

const Text = struct { text: []const u8, owned: bool };

/// A whole string token's text, and whether it was copied into the arena (it had escapes).
fn stringOf(token: std.json.Token) ?Text {
    return switch (token) {
        .string => |s| .{ .text = s, .owned = false },
        .allocated_string => |s| .{ .text = s, .owned = true },
        else => null,
    };
}

/// `std.json.Scanner` over the whole input, with every error but running out of memory read as
/// `error.Unreadable`.
const Reader = struct {
    scanner: std.json.Scanner,
    arena: std.mem.Allocator,

    fn init(arena: std.mem.Allocator, bytes: []const u8) Reader {
        return .{ .scanner = .initCompleteInput(arena, bytes), .arena = arena };
    }

    fn next(r: *Reader) Error!std.json.Token {
        return r.scanner.next() catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Unreadable,
        };
    }

    /// The next string or number whole: a slice of the input, or, when it has escapes, copied
    /// into the arena.
    fn nextAlloc(r: *Reader) Error!std.json.Token {
        return r.scanner.nextAlloc(r.arena, .alloc_if_needed) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Unreadable,
        };
    }

    fn peek(r: *Reader) Error!std.json.TokenType {
        return r.scanner.peekNextTokenType() catch error.Unreadable;
    }

    /// Skips the next value; there must be one.
    fn skip(r: *Reader) Error!void {
        switch (try r.peek()) {
            .object_end, .array_end, .end_of_document => return error.Unreadable,
            else => {},
        }
        r.scanner.skipValue() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unreadable,
        };
    }

    /// The next key of the object being read as one of `K`'s names (`.other` for the rest), or
    /// null at the object's end.
    fn key(r: *Reader, comptime K: type) Error!?K {
        const token = try r.nextAlloc();
        if (token == .object_end) return null;
        const name = stringOf(token) orelse return error.Unreadable;
        defer if (name.owned) r.arena.free(name.text);
        return std.meta.stringToEnum(K, name.text) orelse .other;
    }

    /// The next value as a number; anything else is skipped and reads as null.
    fn number(r: *Reader) Error!?f64 {
        if (try r.peek() != .number) {
            try r.skip();
            return null;
        }
        const token = try r.nextAlloc();
        return switch (token) {
            .number => |s| std.fmt.parseFloat(f64, s) catch null,
            .allocated_number => |s| n: {
                defer r.arena.free(s);
                break :n std.fmt.parseFloat(f64, s) catch null;
            },
            else => error.Unreadable,
        };
    }

    /// The next value: a number, a string when `names` (else skipped; a copied one gets
    /// `copied` as its origin), anything else `.none`.
    fn cell(r: *Reader, names: bool, copied: Origin) Error!Cell {
        switch (try r.peek()) {
            .number => return if (try r.number()) |n| .{ .number = n } else .none,
            .string => if (names) {
                const text = stringOf(try r.nextAlloc()) orelse return error.Unreadable;
                return .{ .name = .{ .text = text.text, .origin = if (text.owned) copied else .input } };
            },
            else => {},
        }
        try r.skip();
        return .none;
    }
};

// Made-up logs in the real shapes: extra keys and tables before `hits` that are skipped, and the
// same hits written four ways.

const extras =
    \\  "about": "A made-up battle for the tests: \"quoted\", café and \\ a backslash.",
    \\  "durationSeconds": 176.5,
    \\  "fields": { "time_s": "seconds", "damage": { "unit": "hp", "list": [1, [2, {}], null, true] } },
    \\  "startingStats": [ { "name": "Ayla", "atk": 3100, "crit": [0.5, 1.2e0], "ok": true, "gone": null } ],
    \\  "positions": { "columns": ["time_s", "attacker", "damage"], "rows": [[0.0, "Ayla", 5], [0.1, null, -1e3]] },
;

// JSON texts with one letter written as an escape (a backslash, then `u` and four hex digits), so
// the escaped-string paths are read: the attacker name "Brin" (in the `values` list, in `/2` row
// cells and in `/1` objects, beside plain "Brin" rows that must add up with it), the column name
// `enemy_hp_after`, and the keys `skill_id` (in `values`) and `damage` (in a `/1` object). These
// are ordinary string literals, where Zig's `\\` is the one backslash the JSON gets.
const esc_brin = "\"Br\\u0069n\"";
const esc_enemy_hp_after = "\"enemy_hp_\\u0061fter\"";
const esc_skill_id = "\"skill\\u005fid\"";
const esc_damage = "\"d\\u0061mage\"";

const hits_columns = "\"columns\": [\"time_s\", \"attacker\", \"target\", \"skill_id\", \"ability\", \"damage\", " ++
    esc_enemy_hp_after ++ "]";

const hits_values = "\"values\": { \"attacker\": [\"Ayla\", " ++ esc_brin ++ ", \"Boxboo\", \"Training Dummy\"], " ++
    "\"target\": [\"Training Dummy\", \"Boxboo\"],\n  " ++ esc_skill_id ++ ": [1641010, 1561007, 5400801, 112301, \"anomaly\"], " ++
    "\"ability\": [\"Basic\", \"Special\", \"Assist\", \"Attack\", \"Anomaly\"] }";

const hits_rows =
    \\"rows": [
    \\  [0.5, 0, 0, 0, 0, 200, 2999999800],
    \\  [1.0, 1, 0, 1, 1, 150, 2999999900],
    \\  [1.5, 0, 0, 0, 0, 100, 2999999750],
    \\  [2.0, 2, 0, 2, 2, 50, 2999999700],
    \\  [2.5, 3, 1, 3, 3, 999, null],
    \\  [3.0, 0, 0, 0, 0, 200, 2999999500],
    \\  [3.5, 0, 0, 4, 4, 100, 2999999400],
    \\  [4.0, 1, 0, 1, 1, 150, 2999999250],
    \\  [4.5, null, 0, null, null, 77, 2999999173],
    \\  [5.0, 1, 0, null, null, null, 2999999173]
    \\]
;

// The same rows with `damage` in `values` (its cells are indexes; the last row's is past the
// list's end) and `attacker` not (its cells are the names themselves).
const damage_values =
    \\"values": { "target": ["Training Dummy", "Boxboo"],
    \\  "skill_id": [1641010, 1561007, 5400801, 112301, "anomaly"], "ability": ["Basic", "Special", "Assist", "Attack", "Anomaly"],
    \\  "damage": [150, 200, 100, 50, 999, 77] }
;

const damage_rows =
    \\"rows": [
    \\  [0.5, "Ayla", 0, 0, 0, 1, 2999999800],
    \\
++ "  [1.0, " ++ esc_brin ++ ", 0, 1, 1, 0, 2999999900],\n" ++
    \\  [1.5, "Ayla", 0, 0, 0, 2, 2999999750],
    \\  [2.0, "Boxboo", 0, 2, 2, 3, 2999999700],
    \\  [2.5, "Training Dummy", 1, 3, 3, 4, null],
    \\  [3.0, "Ayla", 0, 0, 0, 1, 2999999500],
    \\  [3.5, "Ayla", 0, 4, 4, 2, 2999999400],
    \\
++ "  [4.0, " ++ esc_brin ++ ", 0, 1, 1, 0, 2999999250],\n" ++
    \\  [4.5, null, 0, null, null, 5, 2999999173],
    \\  [5.0, "Brin", 0, null, null, 99, 2999999173]
    \\]
;

// The same hits as `/1` writes them, one object each, in the order of `hits_rows`.
const hits_objects =
    \\[
    \\  { "time_s": 0.5, "attacker": "Ayla", "target": "Training Dummy", "skill_id": 1641010, "ability": "Basic", "damage": 200, "enemy_hp_after": 2999999800 },
    \\
++ "  { \"time_s\": 1.0, \"attacker\": " ++ esc_brin ++ ", \"target\": \"Training Dummy\", \"skill_id\": 1561007, " ++
    "\"ability\": \"Special\", \"damage\": 150, \"enemy_hp_after\": 2999999900 },\n" ++
    \\  { "time_s": 1.5, "attacker": "Ayla", "target": "Training Dummy", "skill_id": 1641010, "ability": "Basic", "damage": 100, "enemy_hp_after": 2999999750 },
    \\  { "time_s": 2.0, "attacker": "Boxboo", "target": "Training Dummy", "skill_id": 5400801, "ability": "Assist", "damage": 50, "enemy_hp_after": 2999999700 },
    \\  { "time_s": 2.5, "attacker": "Training Dummy", "target": "Boxboo", "skill_id": 112301, "ability": "Attack", "damage": 999, "enemy_hp_after": null },
    \\
++ "  { \"time_s\": 3.0, \"attacker\": \"Ayla\", \"target\": \"Training Dummy\", \"skill_id\": 1641010, " ++
    "\"ability\": \"Basic\", " ++ esc_damage ++ ": 200, \"enemy_hp_after\": 2999999500 },\n" ++
    \\  { "time_s": 3.5, "attacker": "Ayla", "target": "Training Dummy", "skill_id": "anomaly", "ability": "Anomaly", "damage": 100, "enemy_hp_after": 2999999400 },
    \\
++ "  { \"time_s\": 4.0, \"attacker\": " ++ esc_brin ++ ", \"target\": \"Training Dummy\", \"skill_id\": 1561007, " ++
    "\"ability\": \"Special\", \"damage\": 150, \"enemy_hp_after\": 2999999250 },\n" ++
    \\  { "time_s": 4.5, "attacker": null, "target": "Training Dummy", "skill_id": null, "damage": 77, "enemy_hp_after": 2999999173 },
    \\  { "time_s": 5.0, "attacker": "Brin", "target": "Training Dummy", "damage": null, "enemy_hp_after": 2999999173 }
    \\]
;

fn logWith(comptime format: []const u8, comptime hits: []const u8) []const u8 {
    return "{ \"format\": \"combat-log/" ++ format ++ "\",\n" ++ extras ++ "\n  \"hits\": " ++ hits ++ "\n}\n";
}

const log2 = logWith("2", "{ " ++ hits_columns ++ ",\n" ++ hits_values ++ ",\n" ++ hits_rows ++ " }");
const log2_damage_values = logWith("2", "{ " ++ hits_columns ++ ",\n" ++ damage_values ++ ",\n" ++ damage_rows ++ " }");
const log2_rows_first = logWith("2", "{ " ++ hits_rows ++ ",\n" ++ hits_values ++ ",\n" ++ hits_columns ++ " }");
const log1 = logWith("1", hits_objects);

const Want = struct { name: []const u8, damage: f64, skills: []const SkillHits };

fn expectSample(log: Log) !void {
    try std.testing.expectEqual(@as(?f64, 176.5), log.clock_s);
    try std.testing.expectEqual(@as(?f64, 3000000050), log.enemy_hp);
    // One "Brin", whether written with an escape or not.
    const want = [_]Want{
        .{ .name = "Ayla", .damage = 600, .skills = &.{.{ .skill = 1641010, .hits = 3 }} },
        .{ .name = "Brin", .damage = 300, .skills = &.{.{ .skill = 1561007, .hits = 2 }} },
        .{ .name = "Boxboo", .damage = 50, .skills = &.{.{ .skill = 5400801, .hits = 1 }} },
        .{ .name = "Training Dummy", .damage = 999, .skills = &.{} },
    };
    try std.testing.expectEqual(want.len, log.attackers.len);
    for (want, log.attackers) |w, a| {
        try std.testing.expectEqualStrings(w.name, a.name);
        try std.testing.expectEqual(w.damage, a.damage);
        try std.testing.expectEqualSlices(SkillHits, w.skills, a.skills);
    }
}

test "a combat-log/2 gives the battle clock, enemy HP and each attacker's damage and skills" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // Ayla 600 (the "anomaly" row's 100 in her damage, not her skills), Brin 300, Boxboo 50, and
    // the dummy's 999 on Boxboo with no skills (112301 is under 1,000,000); the row with no
    // attacker (77) is in nobody's damage.
    try expectSample(try parse(arena.allocator(), log2));
}

test "a column stored in values may be any column" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // `damage` holds indexes into its list (the last row's 99 is past the list's end, so null), and
    // `attacker`, not in `values`, holds the names themselves.
    try expectSample(try parse(arena.allocator(), log2_damage_values));
}

test "the combat-log fixtures hold real JSON escapes" {
    // Each fixture really holds the escapes, so the tests above read escaped names and keys.
    for ([_][]const u8{ log2, log2_damage_values, log2_rows_first, log1 }) |text| {
        try std.testing.expect(std.mem.indexOf(u8, text, "\"Br\\u0069n\"") != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, log2, "\"enemy_hp_\\u0061fter\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, log2, "\"skill\\u005fid\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, log1, "\"d\\u0061mage\"") != null);
}

test "the hits' keys can come in any order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try expectSample(try parse(arena.allocator(), log2_rows_first));
}

test "a combat-log/1 has one object per hit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try expectSample(try parse(arena.allocator(), log1));
}

test "only the team's attackers count, the Bangboo's included" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const log = try parse(arena.allocator(), log2);
    const team = [_]TeamMember{
        .{ .id = 1641, .bangboo = false },
        .{ .id = 1561, .bangboo = false },
        .{ .id = 1581, .bangboo = false },
        .{ .id = 54008, .bangboo = true },
    };
    const d = try teamDamage(std.testing.allocator, log, &team);
    defer std.testing.allocator.free(d.each);
    // The dummy's 999 on Boxboo is left out.
    try std.testing.expectEqualSlices(?u64, &.{ 600, 300, null, 50 }, d.each);
    try std.testing.expectEqual(@as(?u64, 950), d.total);

    const nobody = try teamDamage(std.testing.allocator, log, &.{.{ .id = 1581, .bangboo = false }});
    defer std.testing.allocator.free(nobody.each);
    try std.testing.expectEqualSlices(?u64, &.{null}, nobody.each);
    try std.testing.expectEqual(@as(?u64, null), nobody.total);
}

test "an attacker goes to the member its skills name most" {
    const most = [_]SkillHits{ .{ .skill = 1641010, .hits = 5 }, .{ .skill = 1561001, .hits = 2 } };
    const tied = [_]SkillHits{ .{ .skill = 1641010, .hits = 2 }, .{ .skill = 1561001, .hits = 2 } };
    const agents = [_]TeamMember{ .{ .id = 1561, .bangboo = false }, .{ .id = 1641, .bangboo = false } };
    const swapped = [_]TeamMember{ agents[1], agents[0] };

    const a = try teamDamage(std.testing.allocator, .{ .attackers = &.{.{ .name = "Ayla", .damage = 1000, .skills = &most }} }, &agents);
    defer std.testing.allocator.free(a.each);
    try std.testing.expectEqualSlices(?u64, &.{ null, 1000 }, a.each);

    // A tie goes to the one first in the team.
    const b = try teamDamage(std.testing.allocator, .{ .attackers = &.{.{ .name = "Ayla", .damage = 1000, .skills = &tied }} }, &agents);
    defer std.testing.allocator.free(b.each);
    try std.testing.expectEqualSlices(?u64, &.{ 1000, null }, b.each);
    const c = try teamDamage(std.testing.allocator, .{ .attackers = &.{.{ .name = "Ayla", .damage = 1000, .skills = &tied }} }, &swapped);
    defer std.testing.allocator.free(c.each);
    try std.testing.expectEqualSlices(?u64, &.{ 1000, null }, c.each);

    // Two attackers of one member add up, rounded to a whole number at the end.
    const both = [_]Attacker{
        .{ .name = "Ayla", .damage = 10.3, .skills = &most },
        .{ .name = "Ayla's echo", .damage = 10.3, .skills = &.{.{ .skill = 1641099, .hits = 1 }} },
    };
    const d = try teamDamage(std.testing.allocator, .{ .attackers = &both }, &agents);
    defer std.testing.allocator.free(d.each);
    try std.testing.expectEqualSlices(?u64, &.{ null, 21 }, d.each);
    try std.testing.expectEqual(@as(?u64, 21), d.total);
}

test "a log that isn't JSON, or has no hits, says so" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cut = log2[0 .. std.mem.indexOf(u8, log2, "[3.0").? + 6];
    for ([_][]const u8{ "", "{", "[]", "12", cut, "{} {}" }) |text| {
        try std.testing.expectError(error.Unreadable, parse(a, text));
    }
    const no_hits = try parse(a, "{\"durationSeconds\": 12.5}");
    try std.testing.expectEqual(@as(?f64, 12.5), no_hits.clock_s);
    try std.testing.expectEqual(@as(?f64, null), no_hits.enemy_hp);
    try std.testing.expectEqual(@as(usize, 0), no_hits.attackers.len);
    // A `hits` of another shape can't be read: a string, or a table without its columns or rows.
    for ([_][]const u8{
        "{\"durationSeconds\": 12.5, \"hits\": \"none\"}",
        "{\"hits\": {\"rows\": []}}",
        "{\"hits\": {\"columns\": [\"attacker\"]}}",
        "{\"hits\": {\"columns\": [\"attacker\"], \"rows\": {}}}",
    }) |text| {
        try std.testing.expectError(error.Unreadable, parse(a, text));
    }
}

test "battle.txt gives the start and end" {
    try std.testing.expectEqual(
        Times{ .awake_ms = 1700000000000, .destroy_ms = 1700000176500 },
        times("awake_unix_ms=1700000000000\ndestroy_unix_ms=1700000176500\nhits=2618\nlogger=abc\n"),
    );
    try std.testing.expectEqual(
        Times{ .awake_ms = 1700000000000, .destroy_ms = 1700000176500 },
        times("awake_unix_ms=1700000000000\r\ndestroy_unix_ms=1700000176500\r\nhits=2618\r\n"),
    );
    try std.testing.expectEqual(Times{}, times("awake_unix_ms=soon\n"));
    try std.testing.expectEqual(Times{}, times(""));
}
