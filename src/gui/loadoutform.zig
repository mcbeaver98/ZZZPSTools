//! Loadout's form (its design, 4 and 5): the character, their W-Engine, the sets, main stats, rolls and
//! the TC standard's settings, as the player has set them. The page sends the whole form with the clicks
//! this works out (a roll for the whole set, loading what someone has on, clearing), and this also makes
//! the gear of it for the stats and for putting on. No window code, no I/O.

const std = @import("std");
const ctl = @import("../ctl.zig");
const discstats = @import("../discstats.zig");
const names_mod = @import("../names.zig");
const puton = @import("../puton.zig");
const savefile = @import("../savefile.zig");
const sheet = @import("../sheet.zig");
const changeparts = @import("changeparts.zig");
const changes = @import("changes.zig");
const characterscreen = @import("characterscreen.zig");
const discform = @import("discform.zig");
const rollrules = @import("rollrules.zig");

/// `star` is its Modification: null follows the level (`starFor`), as the game ties them.
pub const Engine = struct { id: u32 = 0, level: u32 = 60, star: ?u32 = null, phase: u32 = 1 };

pub const Form = struct {
    who: ?u32 = null,
    engine: ?Engine = null,
    /// The set for discs 1 to 4, and the one for 5 and 6.
    four: ?u32 = null,
    two: ?u32 = null,
    /// A loaded disc's own set, which counts while its box has none: someone may wear them laid out
    /// another way.
    own: [6]?u32 = @splat(null),
    level: u32 = discstats.max_level,
    discs: [6]discform.Disc = @splat(.{}),
    /// The TC standard, and its two settings (`rollrules.Standard`).
    standard: bool = true,
    effective: u32 = 3,
    plus: ?u32 = null,

    pub fn rules(self: Form) rollrules.Standard {
        return .{ .on = self.standard, .effective = self.effective, .plus = self.plus };
    }
};

/// What the page can ask this to do to the form. `none` is what a click without `do` reads as, and is refused.
pub const Do = enum { none, who, clear, more, less, engine };

/// One click, in the order made: `who` and `engine` take an `id`, `more` and `less` a substat's `key`, and
/// `clear` a `disc` from 1 to 6, or none for everything.
pub const Act = struct { do: Do = .none, id: ?u32 = null, key: ?u32 = null, disc: ?u32 = null };

/// What the clicks read: the stats, the player's save, and what this window sent since it was written.
pub const Here = struct {
    a: std.mem.Allocator,
    names: names_mod.Names,
    /// The build's stat tables, for a character's specialty. Null when they can't be read.
    tables: ?sheet.Tables,
    saved: characterscreen.Saved,
    sent: *changes.Sent,
    put_on: *changes.PutOn,
};

/// The form to start from: a new set, with nobody picked.
pub fn blank(a: std.mem.Allocator, names: names_mod.Names) !Form {
    return .{ .discs = try rollrules.start(a, names) };
}

/// What the page sent. error.NotUnderstood for any other shape; `validate` checks the values.
pub fn parse(a: std.mem.Allocator, value: std.json.Value) !Form {
    return discform.parse(Form, a, value);
}

/// The clicks the page sent along, if any.
pub fn actsOf(a: std.mem.Allocator, value: ?std.json.Value) ![]const Act {
    const list = switch (value orelse return &.{}) {
        .array => |array| array.items,
        else => return error.NotUnderstood,
    };
    const acts = try a.alloc(Act, list.len);
    for (list, acts) |one, *act| act.* = switch (one) {
        .object => try discform.parse(Act, a, one),
        else => return error.NotUnderstood,
    };
    return acts;
}

/// error.NotUnderstood for a pick, level or number the form doesn't offer.
pub fn validate(a: std.mem.Allocator, names: names_mod.Names, form: Form) !void {
    try validNumbers(form);
    if (form.plus) |key| if (std.mem.indexOfScalar(u32, names.roll_order, key) == null) return error.NotUnderstood;
    for (form.discs, 1..) |disc, slot| _ = try discform.check(a, names, @intCast(slot), disc, true);
}

/// The part of `validate` that needs no names: the levels, the sets and IDs, and Effective substats.
pub fn validNumbers(form: Form) !void {
    if (form.level > discstats.max_level) return error.NotUnderstood;
    if (form.who) |id| if (!changeparts.inRange(.character, id)) return error.NotUnderstood;
    if (form.engine) |engine| {
        if (!changeparts.inRange(.w_engine, engine.id) or engine.level < 1 or engine.level > 60 or engine.phase < 1 or engine.phase > 5) return error.NotUnderstood;
        if (engine.star) |star| if (star > 5) return error.NotUnderstood;
    }
    for (form.own ++ [2]?u32{ form.four, form.two }) |set| if (set) |id| if (!changeparts.isSetId(id)) return error.NotUnderstood;
    if (form.effective != 2 and form.effective != 3) return error.NotUnderstood;
}

/// Does what was clicked. error.NotUnderstood, with the form as it was, for one the page doesn't offer.
pub fn apply(here: Here, form: *Form, act: Act) !void {
    switch (act.do) {
        .none => return error.NotUnderstood,
        .who => {
            const id = act.id orelse return error.NotUnderstood;
            if (!changeparts.inRange(.character, id)) return error.NotUnderstood;
            const on = try onNow(here, id) orelse return;
            form.who = id;
            form.effective = if (startsWithTwo(here, id)) 2 else 3;
            form.plus = null;
            // Whatever was set up before, theirs takes its place (the owner, 2026-12-25).
            try load(here, form, on);
        },
        .clear => if (act.disc) |disc| {
            if (disc < 1 or disc > 6) return error.NotUnderstood;
            form.discs[disc - 1] = .{};
        } else {
            try newSet(here, form);
            const on: puton.Gear = if (form.who) |id| try onNow(here, id) orelse .{} else .{};
            form.engine = engineIn(on);
        },
        .more, .less => {
            const key = act.key orelse return error.NotUnderstood;
            if (std.mem.indexOfScalar(u32, here.names.roll_order, key) == null) return error.NotUnderstood;
            if (act.do == .less) {
                _ = rollrules.less(&form.discs, key);
            } else if (try rollrules.whyNotMore(here.a, here.names, &form.discs, form.rules(), key) == null) {
                _ = try rollrules.more(here.a, here.names, &form.discs, key);
            }
        },
        .engine => {
            const id = act.id orelse return error.NotUnderstood;
            if (!changeparts.inRange(.w_engine, id)) return error.NotUnderstood;
            if (form.who != null) form.engine = .{ .id = id };
        },
    }
}

/// The site counts these as having two effective substats, and Loadout starts there; the player can change
/// it. Armorers aren't among them (the owner, 2026-12-24).
fn startsWithTwo(here: Here, id: u32) bool {
    if (id == nangong_yu) return true;
    const kind = sheet.kindOf(here.tables orelse return false, id) orelse return false;
    return switch (kind.weapon_type) {
        anomaly, support, defense => true,
        else => false,
    };
}
const nangong_yu = 1511;
const anomaly = 3;
const support = 4;
const defense = 5;

/// Nothing chosen but the rolls: 2 on each substat with the TC standard, none without.
fn newSet(here: Here, form: *Form) !void {
    form.discs = if (form.standard) try rollrules.start(here.a, here.names) else @splat(.{});
    form.four = null;
    form.two = null;
    form.own = @splat(null);
    form.level = discstats.max_level;
}

/// What someone has on: their W-Engine, main stats, substats, sets and level. With no discs on it's a new set.
fn load(here: Here, form: *Form, on: puton.Gear) !void {
    try newSet(here, form);
    form.engine = engineIn(on);
    var level: ?u32 = null;
    var mixed = false;
    var any = false;
    for (on.discs) |disc| if (disc) |worn| {
        if (level) |known| {
            if (known != worn.level) mixed = true;
        } else level = worn.level;
        any = true;
    };
    if (!any) return;
    if (!mixed and level.? <= discstats.max_level) form.level = level.?;
    for (on.discs, &form.discs, &form.own, 1..) |worn, *disc, *own, slot| {
        disc.* = if (worn) |one| try discIn(here, @intCast(slot), one) else .{};
        const set = if (worn) |one| one.id / 100 else 0;
        own.* = if (changeparts.isSetId(set)) set else null;
    }
    form.four = oneSet(form.own[0..4]);
    if (form.four != null) @memset(form.own[0..4], null);
    form.two = oneSet(form.own[4..6]);
    if (form.two != null) @memset(form.own[4..6], null);

    if (form.effective != 2 or try rollrules.over(here.a, here.names, &form.discs, form.rules()) == null) return;
    const before = form.plus;
    for (here.names.roll_order) |key| {
        form.plus = key;
        if (try rollrules.over(here.a, here.names, &form.discs, form.rules()) == null) return;
    }
    form.plus = before;
}

/// The set all of them are, or null.
pub fn oneSet(own: []const ?u32) ?u32 {
    for (own) |set| if (set == null or set != own[0]) return null;
    return own[0];
}

/// Numbers no W-Engine has, from a damaged save, become the nearest the form offers.
fn engineIn(on: puton.Gear) ?Engine {
    const engine = on.engine orelse return null;
    if (!changeparts.inRange(.w_engine, engine.id)) return null;
    return .{ .id = engine.id, .level = std.math.clamp(engine.level, 1, 60), .star = @min(engine.star, 5), .phase = std.math.clamp(engine.refine, 1, 5) };
}

/// A worn disc as the form has it: a listed stat by its ID, and as Custom… one whose ID or value names.json
/// doesn't have for that place. A line with 0 rolls isn't there, and more than 6 is 6: the game shows 0 for both.
fn discIn(here: Here, slot: u32, worn: puton.Disc) !discform.Disc {
    var disc: discform.Disc = .{};
    if (worn.lines.len == 0) return disc;
    const main = worn.lines[0];
    const listed_main = for (try discstats.mains(here.a, here.names, slot)) |stat| {
        if (stat.id == main.key and stat.main_value.? == main.base) break true;
    } else false;
    if (main.key == 0 or (listed_main and discstats.fixedMain(here.names, slot) != null)) {
        // None, or the one that discs 1 to 3 always have: nothing is picked for either.
    } else if (listed_main) {
        disc.main = .{ .pick = try number(here.a, main.key) };
    } else {
        disc.main = .{ .pick = discform.custom, .id = try number(here.a, main.key), .value = try number(here.a, main.base) };
    }
    var at: usize = 0;
    for (worn.lines[1..]) |line| {
        if (line.key == 0 or line.add == 0 or at == disc.subs.len) continue;
        const listed = for (try discstats.subs(here.a, here.names)) |stat| {
            if (stat.id == line.key and stat.sub_value.? == line.base) break true;
        } else false;
        disc.subs[at] = if (listed) .{ .pick = try number(here.a, line.key) } else .{ .pick = discform.custom, .id = try number(here.a, line.key), .value = try number(here.a, line.base) };
        disc.subs[at].rolls = @min(line.add, discstats.max_rolls);
        at += 1;
    }
    return disc;
}

fn number(a: std.mem.Allocator, n: u32) ![]const u8 {
    return std.fmt.allocPrint(a, "{d}", .{n});
}

/// A character in the save, with the level, rank and Core Skill this window sent since laid over it. Null when
/// they aren't in it.
pub fn whoOf(here: Here, id: u32) ?sheet.Who {
    const found = if (here.saved == .found) here.saved.found else return null;
    const who = found.save.character(id) orelse return null;
    var out: sheet.Who = .{ .id = id, .level = 0, .rank = 0, .core = 0 };
    for (characterscreen.rows) |row| {
        const place = if (std.mem.eql(u8, row.key, "level")) &out.level else if (std.mem.eql(u8, row.key, "rank")) &out.rank else if (std.mem.eql(u8, row.key, "core_skill")) &out.core else continue;
        place.* = here.sent.after(found.uid, id, row.key, found.modified) orelse characterscreen.startOf(row, who, &.{}, &.{}) orelse 0;
    }
    return out;
}

/// What a character has on: what this window put on since the save was written, else the save's. Null when
/// they aren't in the save.
pub fn onNow(here: Here, id: u32) !?puton.Gear {
    const found = if (here.saved == .found) here.saved.found else return null;
    const who = found.save.character(id) orelse return null;
    return try here.put_on.after(here.a, found.uid, id, found.modified) orelse try puton.wornBy(here.a, found.save, who);
}

/// Disc `i` + 1's set: its box's, else its own.
pub fn setOf(form: Form, i: usize) ?u32 {
    return (if (discstats.usesFour(@intCast(i + 1))) form.four else form.two) orelse form.own[i];
}

pub const starFor = puton.starFor;

pub fn engineOf(engine: Engine) puton.Engine {
    return .{ .id = engine.id, .level = engine.level, .star = engine.star orelse starFor(engine.level), .refine = engine.phase };
}

/// The form's discs for the stats, unfinished ones too: a set, a main stat or a Custom… stat not chosen yet
/// just isn't counted. A disc with nothing on it at all is left out, not even its one main stat counting, so
/// someone with an empty slot has the game's own numbers.
pub fn sheetGear(a: std.mem.Allocator, names: names_mod.Names, form: Form) ![]const sheet.Disc {
    var out: std.ArrayList(sheet.Disc) = .empty;
    for (form.discs, 0..) |disc, i| {
        const slot: u32 = @intCast(i + 1);
        const set = setOf(form, i);
        var subs: std.ArrayList(sheet.Line) = .empty;
        var touched = set != null or disc.main.pick.len > 0;
        for (disc.subs) |sub| {
            if (sub.pick.len > 0) touched = true;
            const property = discform.subOf(names, sub) orelse continue;
            try subs.append(a, .{ .key = property.stat, .base = property.value, .rolls = property.amount });
        }
        if (!touched) continue;
        const main: ?sheet.Line = if (discform.mainOf(names, slot, disc)) |property| .{ .key = property.stat, .base = property.value } else null;
        try out.append(a, .{ .id = ctl.discId(set orelse 0, slot), .level = form.level, .set_known = set != null, .main = main, .subs = subs.items });
    }
    return out.items;
}

/// The gear to put on, or what it waits for.
pub const Wanted = union(enum) { ready: puton.Gear, why: []const u8 };

pub fn wantedOf(a: std.mem.Allocator, names: names_mod.Names, form: Form) !Wanted {
    for (form.discs, 0..) |disc, i| {
        const main_missing = disc.main.pick.len == 0 and discstats.fixedMain(names, @intCast(i + 1)) == null;
        if (setOf(form, i) == null or main_missing) return .{ .why = "Choose both sets and the main stats for discs 4 to 6 first." };
    }
    var gear: puton.Gear = .{ .engine = if (form.engine) |engine| engineOf(engine) else null };
    for (form.discs, &gear.discs, 0..) |disc, *out, i| {
        const slot: u32 = @intCast(i + 1);
        const ready = switch (try discform.check(a, names, slot, disc, true)) {
            .ready => |ready| ready,
            .why => |why| return .{ .why = why },
        };
        const lines = try a.alloc(savefile.Line, 1 + ready.substats.len);
        lines[0] = .{ .key = ready.main.stat, .base = ready.main.value };
        for (ready.substats, lines[1..]) |sub, *line| line.* = .{ .key = sub.stat, .base = sub.value, .add = sub.amount };
        out.* = .{ .id = ctl.discId(setOf(form, i).?, slot), .level = form.level, .lines = lines };
    }
    return .{ .ready = gear };
}

const testing = std.testing;

/// The stat tests' made-up game with the test saves' IDs: Soldier 11 (1041) is its Attack character, Vivian
/// (1331) the same as an Anomaly one, Ben himself, and 1991 its Armorer. W-Engine 14164 is made for Soldier
/// 11, and 14160 has the same numbers and is made for no one.
pub fn statTables(a: std.mem.Allocator) !sheet.Tables {
    const from = sheet.test_tables;
    var tables = from;
    const characters = try a.dupe(@TypeOf(from.characters[0]), &.{ from.characters[0], from.characters[0], from.characters[3], from.characters[2] });
    for (characters, [_]u32{ 1041, 1331, 1121, 1991 }) |*row, id| row.id = id;
    characters[1].weapon_type = 3;
    tables.characters = characters;
    const ranks = try a.dupe(@TypeOf(from.ranks[0]), &.{ from.ranks[1], from.ranks[1], from.ranks[4], from.ranks[3] });
    for (ranks, [_]u32{ 1041, 1331, 1121, 1991 }) |*row, id| row.avatar_id = id;
    tables.ranks = ranks;
    const cores = try a.dupe(@TypeOf(from.cores[0]), &.{ from.cores[0], from.cores[0], from.cores[3], from.cores[2] });
    for (cores, [_]u32{ 1041006, 1331006, 1121006, 1991006 }) |*row, id| row.skill_id = id;
    tables.cores = cores;
    const engines = try a.dupe(@TypeOf(from.w_engines[0]), &.{ from.w_engines[0], from.w_engines[0] });
    engines[0].item_id = 14164;
    engines[0].avatar_id = 1041;
    engines[1].item_id = 14160;
    engines[1].avatar_id = 0;
    tables.w_engines = engines;
    return tables;
}

/// When the tests' save was written.
const written = 100;

/// A save for UID 666, and what the acts read.
const Bench = struct {
    arena: std.heap.ArenaAllocator,
    sent: changes.Sent,
    put_on: changes.PutOn,
    here: Here,

    /// In place, since `here` points into it.
    fn init(self: *Bench, save: ?savefile.Made) !void {
        self.arena = .init(testing.allocator);
        const a = self.arena.allocator();
        self.sent = .init(testing.allocator, testing.io);
        self.put_on = .init(testing.allocator, testing.io);
        const bytes = if (save) |what| try savefile.made(a, what) else try puton.gearedSave(a);
        self.here = .{
            .a = a,
            .names = try names_mod.parse(a, names_mod.built_in),
            .tables = try statTables(a),
            .saved = .{ .found = .{ .uid = 666, .save = try savefile.parse(a, bytes), .modified = written, .locked = &.{} } },
            .sent = &self.sent,
            .put_on = &self.put_on,
        };
    }

    fn deinit(self: *Bench) void {
        self.put_on.deinit();
        self.sent.deinit();
        self.arena.deinit();
    }

    fn new(self: *Bench) !Form {
        return blank(self.here.a, self.here.names);
    }

    fn act(self: *Bench, form: *Form, what: Act) !void {
        return apply(self.here, form, what);
    }

    fn rolls(self: *Bench, form: Form, key: u32) u32 {
        _ = self;
        return rollrules.rollsOf(&form.discs, key);
    }
};

const Want = struct { []const u8, u32 };

/// A disc's substats in order, by pick and rolls, the (none) ones left out.
fn expectSubs(want: []const Want, disc: discform.Disc) !void {
    var at: usize = 0;
    for (disc.subs) |sub| {
        if (sub.pick.len == 0) continue;
        try testing.expect(at < want.len);
        try testing.expectEqualStrings(want[at][0], sub.pick);
        try testing.expectEqual(want[at][1], sub.rolls);
        at += 1;
    }
    try testing.expectEqual(want.len, at);
}

test "picking a character loads what they have on" {
    var b: Bench = undefined;
    try b.init(null);
    defer b.deinit();
    var form = try b.new();
    try testing.expectEqual(@as(u32, 20), rollrules.totalOf(b.here.names, &form.discs));
    try b.act(&form, .{ .do = .who, .id = 1041 });
    try testing.expectEqual(@as(?u32, 1041), form.who);
    try testing.expectEqual(Engine{ .id = 14164, .level = 60, .star = 5, .phase = 1 }, form.engine.?);
    try testing.expectEqual(@as(?u32, 343), form.four);
    try testing.expectEqual(@as(?u32, 328), form.two);
    for (form.own) |own| try testing.expectEqual(null, own);
    try testing.expectEqual(@as(u32, 15), form.level);
    try testing.expectEqual(@as(u32, 3), form.effective);
    try expectSubs(&.{ .{ "21103", 6 }, .{ "20103", 6 }, .{ "12102", 6 }, .{ "12103", 2 } }, form.discs[0]);
    // Discs 1 to 3 have their one main stat, and a line with 0 rolls isn't there.
    try testing.expectEqualStrings("", form.discs[0].main.pick);
    try testing.expectEqualStrings("20103", form.discs[3].main.pick);
    try expectSubs(&.{}, form.discs[4]);

    // Whatever was changed since, another character brings their own (the owner, 2026-12-25).
    const soldiers = form;
    try b.act(&form, .{ .do = .less, .key = 21103 });
    form.engine = .{ .id = 14160 };
    form.four = 400;
    form.level = 9;
    try b.act(&form, .{ .do = .who, .id = 1331 });
    try testing.expectEqual(@as(?u32, 1331), form.who);
    try testing.expectEqual(null, form.engine);
    try testing.expectEqual(@as(u32, 2), form.effective);
    try testing.expectEqualStrings("31603", form.discs[4].main.pick);
    try testing.expectEqual(@as(u32, 0), b.rolls(form, 21103));
    try testing.expect(form.four != @as(?u32, 400));
    try testing.expectEqual(@as(u32, 15), form.level);
    // And so does the first one, picked again or for the second time in a row.
    try b.act(&form, .{ .do = .who, .id = 1041 });
    try testing.expectEqualDeep(soldiers, form);
    try b.act(&form, .{ .do = .less, .key = 21103 });
    try b.act(&form, .{ .do = .who, .id = 1041 });
    try testing.expectEqualDeep(soldiers, form);

    // Someone the save doesn't have.
    const same = form;
    try b.act(&form, .{ .do = .who, .id = 1999 });
    try testing.expectEqualDeep(same, form);
}

test "someone with nothing on starts from a new set" {
    var b: Bench = undefined;
    try b.init(.{ .who = &.{ .{ .id = 1041, .weapon_uid = 0x10001, .discs = &.{ 0, 0, 0, 0, 0, 0 } }, .{ .id = 1511 } } });
    defer b.deinit();
    var form = try b.new();
    form.four = 343;
    form.level = 9;
    try b.act(&form, .{ .do = .who, .id = 1041 });
    try testing.expectEqualDeep((try b.new()).discs, form.discs);
    try testing.expectEqual(null, form.four);
    try testing.expectEqual(@as(u32, 15), form.level);
    try testing.expectEqual(@as(u32, 14164), form.engine.?.id);
    // Without the standard, a new set has no rolls.
    form.standard = false;
    try b.act(&form, .{ .do = .who, .id = 1041 });
    for (form.discs) |disc| try expectSubs(&.{}, disc);
    // Nangong Yu starts with 2 effective substats, whatever her specialty.
    try b.act(&form, .{ .do = .who, .id = 1511 });
    try testing.expectEqual(@as(u32, 2), form.effective);
    try testing.expectEqual(null, form.engine);
}

/// Ben with one odd disc after another.
fn oddOnes(discs: []const savefile.DiscIn) savefile.Made {
    return .{ .who = &.{.{ .id = 1121, .discs = &.{ 0x20001, 0x20002, 0x20003, 0x20004, 0x20005, 0x20006 } }}, .discs = discs };
}

test "loading odd discs" {
    var b: Bench = undefined;
    // The sets laid out another way, stats names.json doesn't have, too many rolls, and a substat twice.
    try b.init(oddOnes(&.{
        .{ .uid = 1, .id = 34341, .lines = &.{ .{ 11103, 550, 0 }, .{ 777, 5, 2 }, .{ 21103, 500, 3 } } },
        .{ .uid = 2, .id = 34342, .lines = &.{ .{ 12103, 79, 0 }, .{ 20103, 240, 9 }, .{ 0, 0, 0 } } },
        .{ .uid = 3, .id = 32843, .lines = &.{ .{ 13103, 46, 0 }, .{ 12102, 300, 2 }, .{ 12102, 300, 3 } } },
        .{ .uid = 4, .id = 34344, .lines = &.{.{ 20103, 600, 0 }} },
        .{ .uid = 5, .id = 34345, .lines = &.{.{ 31603, 750, 0 }} },
        .{ .uid = 6, .id = 32846, .lines = &.{.{ 12102, 750, 0 }} },
    }));
    defer b.deinit();
    var form = try b.new();
    try b.act(&form, .{ .do = .who, .id = 1121 });
    try testing.expectEqual(null, form.four);
    try testing.expectEqual(null, form.two);
    try testing.expectEqualDeep([6]?u32{ 343, 343, 328, 343, 343, 328 }, form.own);
    for (0..6) |i| try testing.expectEqual(form.own[i], setOf(form, i));
    // A set picked for a box counts for all its discs.
    form.four = 400;
    for (0..4) |i| try testing.expectEqual(@as(?u32, 400), setOf(form, i));
    try testing.expectEqual(@as(?u32, 343), setOf(form, 4));

    try expectSubs(&.{ .{ discform.custom, 2 }, .{ discform.custom, 3 } }, form.discs[0]);
    try testing.expectEqualStrings("777", form.discs[0].subs[0].id);
    try testing.expectEqualStrings("5", form.discs[0].subs[0].value);
    try testing.expectEqualStrings("21103", form.discs[0].subs[1].id);
    try testing.expectEqualStrings("500", form.discs[0].subs[1].value);
    // The game shows 0 for more than 6 rolls.
    try expectSubs(&.{.{ "20103", 6 }}, form.discs[1]);
    try expectSubs(&.{ .{ "12102", 2 }, .{ "12102", 3 } }, form.discs[2]);
    try validate(b.here.a, b.here.names, form);

    // A main stat that can't be there, a slot with nothing on, and discs at two levels.
    var other: Bench = undefined;
    try other.init(.{
        .who = &.{.{ .id = 1121, .discs = &.{ 0x20001, 0x20002, 0, 0x20004, 0x20005, 0 } }},
        .discs = &.{
            .{ .uid = 1, .id = 34341, .lines = &.{ .{ 777, 5, 0 }, .{ 21103, 480, 2 } } },
            .{ .uid = 2, .id = 34342, .level = 12, .lines = &.{.{ 12103, 79, 0 }} },
            .{ .uid = 4, .id = 34344, .lines = &.{.{ 11102, 750, 0 }} },
            .{ .uid = 5, .id = 32845, .lines = &.{.{ 31603, 750, 0 }} },
        },
    });
    defer other.deinit();
    form = try other.new();
    try other.act(&form, .{ .do = .who, .id = 1121 });
    try testing.expectEqualStrings(discform.custom, form.discs[0].main.pick);
    try testing.expectEqualStrings("777", form.discs[0].main.id);
    try testing.expectEqualDeep([6]?u32{ 343, 343, null, 343, 328, null }, form.own);
    try testing.expectEqual(null, form.four);
    try testing.expectEqual(null, form.two);
    try testing.expectEqualDeep(discform.Disc{}, form.discs[2]);
    try testing.expectEqual(@as(u32, 15), form.level);
    try validate(other.here.a, other.here.names, form);
    // An empty slot adds nothing to the stats, not even disc 3's Flat DEF.
    const worn = try sheetGear(other.here.a, other.here.names, form);
    try testing.expectEqual(@as(usize, 4), worn.len);
    for (worn, [_]u32{ 34341, 34342, 34344, 32845 }) |disc, id| try testing.expectEqual(id, disc.id);
}

test "the +2 that makes loaded discs fit" {
    const cases = [_]struct { stat: [3]u32, main: [3]u32, plus: ?u32 }{
        // 14 Anomaly Proficiency and one on a main stat: only with the +2 on it.
        .{ .stat = .{ 31203, 9, 14 }, .main = .{ 31203, 23, 0 }, .plus = 31203 },
        // It fits without.
        .{ .stat = .{ 31203, 9, 12 }, .main = .{ 31203, 23, 0 }, .plus = null },
        // 15 ATK% is too many whatever gets it.
        .{ .stat = .{ 12102, 300, 15 }, .main = .{ 20103, 600, 0 }, .plus = null },
    };
    for (cases) |case| {
        const n = case.stat[2];
        const line = [3][3]u32{ .{ case.stat[0], case.stat[1], 6 }, .{ case.stat[0], case.stat[1], 6 }, .{ case.stat[0], case.stat[1], n - 12 } };
        var b: Bench = undefined;
        try b.init(.{ .who = &.{.{ .id = 1331, .discs = &.{ 0x20001, 0x20002, 0x20003, 0x20004, 0x20005, 0x20006 } }}, .discs = &.{
            .{ .uid = 1, .id = 34341, .lines = &.{ .{ 11103, 550, 0 }, line[0] } },
            .{ .uid = 2, .id = 34342, .lines = &.{ .{ 12103, 79, 0 }, line[1] } },
            .{ .uid = 3, .id = 34343, .lines = &.{ .{ 13103, 46, 0 }, line[2] } },
            .{ .uid = 4, .id = 34344, .lines = &.{case.main} },
            .{ .uid = 5, .id = 32845, .lines = &.{.{ 31603, 750, 0 }} },
            .{ .uid = 6, .id = 32846, .lines = &.{.{ 31402, 750, 0 }} },
        } });
        defer b.deinit();
        var form = try b.new();
        try b.act(&form, .{ .do = .who, .id = 1331 });
        try testing.expectEqual(@as(u32, 2), form.effective);
        try testing.expectEqual(case.plus, form.plus);
    }
}

test "clicks are taken in order" {
    var b: Bench = undefined;
    try b.init(null);
    defer b.deinit();
    var form = try b.new();
    try b.act(&form, .{ .do = .who, .id = 1041 });
    // All 28 are used, so one has to come off first.
    try b.act(&form, .{ .do = .more, .key = 11102 });
    try testing.expectEqual(@as(u32, 2), b.rolls(form, 11102));
    for ([_]Act{ .{ .do = .less, .key = 21103 }, .{ .do = .more, .key = 11102 } }) |what| try b.act(&form, what);
    try expectSubs(&.{ .{ "21103", 1 }, .{ "11103", 2 }, .{ "13102", 2 }, .{ "13103", 2 } }, form.discs[2]);
    try expectSubs(&.{ .{ "21103", 6 }, .{ "20103", 3 }, .{ "12102", 5 }, .{ "11102", 3 } }, form.discs[1]);

    var fresh = try b.new();
    for (0..20) |_| try b.act(&fresh, .{ .do = .more, .key = 21103 });
    try testing.expectEqual(@as(u32, 14), b.rolls(fresh, 21103));
    try b.act(&fresh, .{ .do = .less, .key = 21103 });
    try testing.expectEqual(@as(u32, 13), b.rolls(fresh, 21103));
    for (0..20) |_| try b.act(&fresh, .{ .do = .less, .key = 21103 });
    try testing.expectEqual(@as(u32, 0), b.rolls(fresh, 21103));
}

test "clearing" {
    var b: Bench = undefined;
    try b.init(null);
    defer b.deinit();
    var form = try b.new();
    try b.act(&form, .{ .do = .who, .id = 1041 });
    const loaded = form;
    try b.act(&form, .{ .do = .clear, .disc = 4 });
    try testing.expectEqualDeep(discform.Disc{}, form.discs[3]);
    try testing.expectEqualDeep(loaded.discs[0], form.discs[0]);
    try testing.expectEqual(@as(?u32, 343), form.four);

    form.engine = .{ .id = 14160 };
    form.effective = 2;
    form.plus = 21103;
    form.level = 9;
    try b.act(&form, .{ .do = .clear });
    try testing.expectEqualDeep((try b.new()).discs, form.discs);
    try testing.expectEqual(null, form.four);
    try testing.expectEqual(null, form.two);
    try testing.expectEqual(@as(u32, 15), form.level);
    // Their W-Engine is back, and the character and the standard's settings stay.
    try testing.expectEqual(@as(u32, 14164), form.engine.?.id);
    try testing.expectEqual(@as(?u32, 1041), form.who);
    try testing.expectEqual(@as(u32, 2), form.effective);
    try testing.expectEqual(@as(?u32, 21103), form.plus);

    form.standard = false;
    try b.act(&form, .{ .do = .clear });
    for (form.discs) |disc| try testing.expectEqualDeep(discform.Disc{}, disc);
}

test "the W-Engine's Modification follows its level" {
    for ([_][2]u32{ .{ 60, 5 }, .{ 51, 5 }, .{ 50, 4 }, .{ 41, 4 }, .{ 31, 3 }, .{ 21, 2 }, .{ 20, 1 }, .{ 11, 1 }, .{ 10, 1 }, .{ 1, 1 } }) |pair| {
        try testing.expectEqual(pair[1], starFor(pair[0]));
        try testing.expectEqual(pair[1], (engineOf(.{ .id = 14160, .level = pair[0] })).star);
    }
    // A loaded one keeps its own until the page lets it go.
    try testing.expectEqual(puton.Engine{ .id = 14160, .level = 60, .star = 3, .refine = 2 }, engineOf(.{ .id = 14160, .level = 60, .star = 3, .phase = 2 }));

    var b: Bench = undefined;
    try b.init(null);
    defer b.deinit();
    var form = try b.new();
    // Without a character there's nobody to give it to.
    try b.act(&form, .{ .do = .engine, .id = 14160 });
    try testing.expectEqual(null, form.engine);
    try b.act(&form, .{ .do = .who, .id = 1041 });
    try b.act(&form, .{ .do = .engine, .id = 14160 });
    try testing.expectEqual(Engine{ .id = 14160, .level = 60, .star = null, .phase = 1 }, form.engine.?);
}

test "what was put on wins over an older save" {
    var b: Bench = undefined;
    try b.init(null);
    defer b.deinit();
    const a = b.here.a;
    var gear = (try onNow(b.here, 1041)).?;
    try testing.expectEqual(@as(u32, 14164), gear.engine.?.id);
    gear.engine = .{ .id = 14160, .level = 60, .star = 5, .refine = 2 };
    gear.discs[4] = .{ .id = 34345, .level = 15, .lines = &.{.{ .key = 31603, .base = 750 }} };
    try b.put_on.put(666, 1041, gear, written + 10);
    try testing.expectEqual(@as(u32, 34345), (try onNow(b.here, 1041)).?.discs[4].?.id);
    var form = try blank(a, b.here.names);
    try b.act(&form, .{ .do = .who, .id = 1041 });
    try testing.expectEqual(@as(u32, 14160), form.engine.?.id);
    try testing.expectEqual(@as(u32, 2), form.engine.?.phase);
    try testing.expectEqualStrings("31603", form.discs[4].main.pick);
    try testing.expectEqual(null, form.two);
    try testing.expectEqualDeep([6]?u32{ null, null, null, null, 343, 328 }, form.own);
    // A save from after it is right again.
    b.here.saved.found.modified = written + 10;
    try testing.expectEqual(@as(u32, 14164), (try onNow(b.here, 1041)).?.engine.?.id);
    try testing.expectEqual(null, try onNow(b.here, 1999));
}

test "the level, rank and Core Skill are the save's, with what was sent since" {
    var b: Bench = undefined;
    try b.init(null);
    defer b.deinit();
    try testing.expectEqual(sheet.Who{ .id = 1041, .level = 60, .rank = 6, .core = 7 }, whoOf(b.here, 1041).?);
    try b.sent.put(666, 1041, "level", 50, written + 1);
    try b.sent.put(666, 1041, "core_skill", 3, written + 1);
    try b.sent.put(666, 1041, "rank", 5, written);
    try testing.expectEqual(sheet.Who{ .id = 1041, .level = 50, .rank = 6, .core = 3 }, whoOf(b.here, 1041).?);
    try testing.expectEqual(null, whoOf(b.here, 1999));
    b.here.saved = .no_uid;
    try testing.expectEqual(null, whoOf(b.here, 1041));
    try testing.expectEqual(null, try onNow(b.here, 1041));
}

test "the gear to put on, and what it waits for" {
    var b: Bench = undefined;
    try b.init(null);
    defer b.deinit();
    const a = b.here.a;
    const names = b.here.names;
    var form = try b.new();
    const choose = "Choose both sets and the main stats for discs 4 to 6 first.";
    try testing.expectEqualStrings(choose, (try wantedOf(a, names, form)).why);
    try b.act(&form, .{ .do = .who, .id = 1041 });
    const gear = (try wantedOf(a, names, form)).ready;
    try testing.expectEqual(puton.plume, gear.engine.?);
    // Every disc is on already: only the line with 0 rolls went.
    const save = b.here.saved.found.save;
    try testing.expectEqual(@as(u32, 7), puton.needsOf(save, 1041, (try onNow(b.here, 1041)).?, gear).count().on);
    try testing.expectEqual(savefile.Line{ .key = 13103, .base = 46 }, gear.discs[2].?.lines[0]);
    try testing.expectEqual(savefile.Line{ .key = 21103, .base = 480, .add = 2 }, gear.discs[2].?.lines[1]);

    form.level = 9;
    form.engine = null;
    form.two = 400;
    const other = (try wantedOf(a, names, form)).ready;
    try testing.expectEqual(null, other.engine);
    try testing.expectEqual(@as(u32, 40045), other.discs[4].?.id);
    try testing.expectEqual(@as(u32, 9), other.discs[0].?.level);

    var missing = form;
    missing.discs[5].main = .{};
    try testing.expectEqualStrings(choose, (try wantedOf(a, names, missing)).why);
    missing = form;
    missing.four = null;
    try testing.expectEqualStrings(choose, (try wantedOf(a, names, missing)).why);
    missing = form;
    missing.discs[1].subs[3] = .{ .pick = discform.custom, .id = "777", .value = "" };
    try testing.expectEqualStrings("Disc 2's Custom… needs a stat ID from 1 to 65535 and a value from 0 to 4095.", (try wantedOf(a, names, missing)).why);
}

test "the discs for the stats, finished or not" {
    var b: Bench = undefined;
    try b.init(null);
    defer b.deinit();
    const a = b.here.a;
    var form = try b.new();
    // A new set: three discs with rolls and no set yet, and three with nothing.
    var discs = try sheetGear(a, b.here.names, form);
    try testing.expectEqual(@as(usize, 3), discs.len);
    for (discs, 1..) |disc, slot| {
        try testing.expect(!disc.set_known);
        try testing.expectEqual(@as(u32, @intCast(40 + slot)), disc.id);
    }
    try testing.expectEqualDeep(sheet.Line{ .key = 11103, .base = 550 }, discs[0].main.?);
    try testing.expectEqualDeep(sheet.Line{ .key = 21103, .base = 480, .rolls = 2 }, discs[0].subs[0]);

    // A set alone, a main stat not picked yet, and a Custom… one half typed.
    form.two = 328;
    form.discs[4].subs[0] = .{ .pick = discform.custom, .id = "777", .value = "x" };
    form.discs[4].subs[1] = .{ .pick = discform.custom, .id = "20103", .value = "100", .rolls = 3 };
    discs = try sheetGear(a, b.here.names, form);
    try testing.expectEqual(@as(usize, 5), discs.len);
    try testing.expect(discs[3].set_known);
    try testing.expectEqual(@as(u32, 32845), discs[3].id);
    try testing.expectEqual(null, discs[3].main);
    try testing.expectEqualDeep(@as([]const sheet.Line, &.{.{ .key = 20103, .base = 100, .rolls = 3 }}), discs[3].subs);
}

test "the form takes only what it offers" {
    var b: Bench = undefined;
    try b.init(null);
    defer b.deinit();
    const a = b.here.a;
    const names = b.here.names;
    const parsed = struct {
        fn f(allocator: std.mem.Allocator, text: []const u8) !std.json.Value {
            return std.json.parseFromSliceLeaky(std.json.Value, allocator, text, .{});
        }
    }.f;
    var form = try b.new();
    try b.act(&form, .{ .do = .who, .id = 1041 });
    try validate(a, names, form);
    // What the engine answers with is taken back.
    const text = try std.json.Stringify.valueAlloc(a, form, .{});
    try testing.expectEqualDeep(form, try parse(a, try parsed(a, text)));

    for ([_][]const u8{
        "{\"level\":16}",                                              "{\"four\":99}",                            "{\"two\":655}",                                 "{\"own\":[700]}",
        "{\"effective\":1}",                                           "{\"effective\":4}",                        "{\"plus\":777}",                                "{\"who\":2011}",
        "{\"engine\":{\"id\":9999}}",                                  "{\"engine\":{\"id\":14160,\"level\":61}}", "{\"engine\":{\"id\":14160,\"level\":0}}",       "{\"engine\":{\"id\":14160,\"phase\":6}}",
        "{\"engine\":{\"id\":14160,\"phase\":0}}",                     "{\"engine\":{\"id\":14160,\"star\":6}}",   "{\"discs\":[{\"main\":{\"pick\":\"20103\"}}]}", "{\"discs\":[{\"subs\":[{\"pick\":\"30502\"}]}]}",
        "{\"discs\":[{\"subs\":[{\"pick\":\"21103\",\"rolls\":7}]}]}",
    }) |bad| {
        const sent = try parse(a, try parsed(a, bad));
        testing.expectError(error.NotUnderstood, validate(a, names, sent)) catch |err| {
            std.debug.print("\n== taken: {s}\n", .{bad});
            return err;
        };
    }
    for ([_][]const u8{ "{\"colour\":1}", "{\"standard\":1}", "{\"own\":[1,2,3,4,5,6,7]}", "[]" }) |bad| {
        try testing.expectError(error.NotUnderstood, parse(a, try parsed(a, bad)));
    }

    // The clicks, in the order given.
    const acts = try actsOf(a, try parsed(a, "[{\"do\":\"less\",\"key\":21103},{\"do\":\"who\",\"id\":1331},{\"do\":\"clear\"}]"));
    try testing.expectEqual(@as(usize, 3), acts.len);
    try testing.expectEqual(Act{ .do = .less, .key = 21103 }, acts[0]);
    try testing.expectEqual(@as(usize, 0), (try actsOf(a, null)).len);
    try testing.expectEqual(@as(usize, 0), (try actsOf(a, try parsed(a, "[]"))).len);
    for ([_][]const u8{ "[{\"do\":\"steal\"}]", "[{\"do\":\"more\",\"disc\":\"1\"}]", "{}", "[1]", "[{\"do\":\"more\",\"by\":2}]" }) |bad| {
        try testing.expectError(error.NotUnderstood, actsOf(a, try parsed(a, bad)));
    }
    for ([_]Act{
        .{},                          .{ .do = .more },             .{ .do = .more, .key = 777 }, .{ .do = .less },   .{ .do = .less, .key = 30502 },
        .{ .do = .clear, .disc = 7 }, .{ .do = .clear, .disc = 0 }, .{ .do = .who },              .{ .do = .engine }, .{ .do = .engine, .id = 1041 },
        .{ .do = .who, .id = 14160 },
    }) |bad| {
        const before = form;
        try testing.expectError(error.NotUnderstood, b.act(&form, bad));
        try testing.expectEqualDeep(before, form);
    }
}

test "whatever a save holds, the form it gives is one it takes back" {
    const big = std.math.maxInt(u32);
    const engines = [_]savefile.WEngine{
        .{ .uid = 1, .id = 14160, .level = 0, .star = 9, .refine = 0 },
        .{ .uid = 1, .id = 14160, .level = big, .star = 0, .refine = big },
        .{ .uid = 1, .id = 5, .level = 60, .star = 5, .refine = 1 },
    };
    for (engines, [_]?Engine{ .{ .id = 14160, .level = 1, .star = 5, .phase = 1 }, .{ .id = 14160, .level = 60, .star = 0, .phase = 5 }, null }) |engine, want| {
        var b: Bench = undefined;
        try b.init(.{
            .who = &.{.{ .id = 1041, .weapon_uid = 0x10001, .discs = &.{ 0x20001, 0x20002, 0, 0, 0, 0 } }},
            .engines = &.{engine},
            .discs = &.{
                .{ .uid = 1, .id = 70041, .level = 99, .lines = &.{ .{ 70000, 5000, big }, .{ 70000, 5000, big }, .{ 21103, big, 1 }, .{ big, 480, 7 }, .{ 20103, 240, 1 }, .{ 12102, 300, 1 } } },
                .{ .uid = 2, .id = 34342, .level = 99, .lines = &.{} },
            },
        });
        defer b.deinit();
        const a = b.here.a;
        var form = try b.new();
        try b.act(&form, .{ .do = .who, .id = 1041 });
        try validate(a, b.here.names, form);
        try testing.expectEqualDeep(form, try parse(a, try std.json.parseFromSliceLeaky(std.json.Value, a, try std.json.Stringify.valueAlloc(a, form, .{}), .{})));
        try testing.expectEqual(want, form.engine);
        try testing.expectEqual(null, form.own[0]);
        try testing.expectEqual(@as(?u32, 343), form.own[1]);
        // No crash in the sums either.
        _ = try sheetGear(a, b.here.names, form);
        _ = try wantedOf(a, b.here.names, form);
    }
}
