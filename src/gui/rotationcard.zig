//! What's inside an open rotation row, in words (gui-design spec 8): Deadly Assault's bosses with their
//! numbers and buffs, the buffs to pick and the ranks, or Shiyu Defense's top floor, side by side. No
//! window code.

const std = @import("std");
const gameinfo = @import("../gameinfo.zig");
const marks = @import("../marks.zig");
const rotations = @import("../rotations.zig");
const battlecard = @import("battlecard.zig");
const changeparts = @import("changeparts.zig");
const taskstate = @import("taskstate.zig");

// ---- the words (Appendix A) ----

const unknown_boss = "Unknown boss";
const hard_title = "Hard mode";
const zone_buffs_title = "Zone buffs";
const picks_title = "Buffs you can pick";
const side_buffs_title = "Stage buff for this side";
const others_title = "Also on this side";
const shared_title = "On every side";
const between = " \u{b7} ";
const no_text: []const marks.Span = &.{.{ .text = "There's no English text for this buff yet." }};

// ---- what the page draws ----

pub const El = struct { name: []const u8, icon: ?[]const u8 };
pub const Buff = struct { title: ?[]const u8, text: []const changeparts.SpanOut };
/// "HP", "38,858,029", "at its last level".
pub const Hp = struct { label: []const u8, value: []const u8, after: ?[]const u8 };
pub const Other = struct { pic: battlecard.Pic, hp: ?[]const u8, hit: bool };
/// A boss, or a Shiyu Defense side with its first enemy (`side`: "Side 1") and the rest in `others`.
pub const Card = struct {
    side: ?[]const u8,
    pic: battlecard.Pic,
    hit: bool,
    /// "Lv. 70 · 24 HP levels"; "" when the level isn't known.
    facts: []const u8,
    weak: []const El,
    resists: []const El,
    hp: []const Hp,
    /// "DEF 953 · Stun 15,487", on Deadly Assault's bosses only.
    stats: ?[]const u8,
    buffs_title: []const u8,
    buffs: []const Buff,
    others_title: []const u8,
    others: []const Other,
};
/// Buffs that aren't one boss's; `boxed`: each in a box of its own.
pub const Block = struct { title: []const u8, boxed: bool, buffs: []const Buff };
/// A Deadly Assault mode, or Shiyu Defense's top floor.
pub const Part = struct { title: ?[]const u8, ranks: ?[]const u8, cards: []const Card, blocks: []const Block };

/// What one look draws bosses with: the pictures found once, the terms, and the search (lit names).
/// `allocator` is the look's arena: nothing here is freed.
pub const Words = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// The ZZZPSTools folder, open for the look.
    root: std.Io.Dir,
    terms: marks.Terms,
    q: []const u8,
    /// Each picture's address for the page, by its name without the ending; null when it isn't kept.
    found: std.StringHashMapUnmanaged(?[]const u8) = .empty,

    /// nanoka's English name for the boss, else for its stage (it's the boss's too), else the server's
    /// layer name with spaces, else "Unknown boss".
    pub fn bossName(self: *Words, enemy: gameinfo.Enemy, stage: ?[]const u8, layer: ?[]const u8) ![]const u8 {
        if (enemy.name orelse stage) |name| return name;
        if (layer) |name| if (try rotations.bossName(self.allocator, name)) |spaced| return spaced;
        return unknown_boss;
    }

    /// `picture` is nanoka's name for it ("Monster_Larval").
    pub fn pic(self: *Words, name: []const u8, picture: ?[]const u8) !battlecard.Pic {
        return .{
            .name = name,
            .picture = if (picture) |key| try self.address(.boss, key) else null,
            .letter = battlecard.letterOf(name),
        };
    }

    /// Whether the search is in the name, any case; an empty search lights nothing.
    pub fn hit(self: *Words, name: []const u8) !bool {
        return self.q.len != 0 and try changeparts.nameHas(self.allocator, name, self.q);
    }

    pub fn elements(self: *Words, names: []const []const u8) ![]const El {
        const out = try self.allocator.alloc(El, names.len);
        for (names, out) |name, *o| o.* = .{ .name = name, .icon = try self.address(.element, name) };
        return out;
    }

    /// "/images/boss-Monster_Larval.png"; null when it isn't kept.
    fn address(self: *Words, kind: gameinfo.Kind, key: []const u8) !?[]const u8 {
        const a = self.allocator;
        const which = try std.fmt.allocPrint(a, "{t}-{s}", .{ kind, key });
        if (self.found.get(which)) |known| return known;
        const file = try gameinfo.picture(a, self.io, self.root, kind, key);
        const out: ?[]const u8 = if (file) |name| try std.fmt.allocPrint(a, "/images/{s}", .{name}) else null;
        try self.found.put(a, which, out);
        return out;
    }
};

/// The normal mode, then each hard one. `layers`: the server's layer names, stage by stage, of the
/// normal mode; of the hard one when the details have no normal mode.
pub fn deadlyAssault(words: *Words, details: gameinfo.Details, layers: []const []const u8) ![]const Part {
    var out: std.ArrayList(Part) = .empty;
    var normal: ?gameinfo.Mode = null;
    for (details.modes) |mode| if (!mode.hard) {
        if (normal == null) normal = mode;
        try out.append(words.allocator, try modePart(words, mode, layers, true));
    };
    for (details.modes) |mode| if (mode.hard) {
        const picks = if (normal) |n| !sameBuffs(n.picks, mode.picks) else true;
        try out.append(words.allocator, try modePart(words, mode, if (normal == null) layers else &.{}, picks));
    };
    return out.items;
}

fn modePart(words: *Words, mode: gameinfo.Mode, layers: []const []const u8, with_picks: bool) !Part {
    const a = words.allocator;
    const cards = try a.alloc(Card, mode.stages.len);
    for (mode.stages, cards, 0..) |stage, *card, i| {
        const name = try words.bossName(stage.boss, stage.title, if (i < layers.len) layers[i] else null);
        card.* = try enemyCard(words, stage.boss, name);
        card.stats = try statsText(a, stage.boss);
        card.buffs_title = zone_buffs_title;
        card.buffs = try buffsOut(words, stage.buffs);
    }
    return .{
        .title = if (mode.hard) hard_title else null,
        .ranks = try ranksText(a, mode.ranks),
        .cards = cards,
        .blocks = if (with_picks) try blockOf(words, picks_title, true, mode.picks) else &.{},
    };
}

/// The top floor: a card per side that has enemies, then the buffs every side has.
pub fn shiyu(words: *Words, floor: gameinfo.Floor) ![]const Part {
    const a = words.allocator;
    var cards: std.ArrayList(Card) = .empty;
    for (floor.sides, 1..) |side, number| {
        if (side.enemies.len == 0) continue;
        const first = side.enemies[0];
        var card = try enemyCard(words, first, try words.bossName(first, null, null));
        card.side = try std.fmt.allocPrint(a, "Side {d}", .{number});
        card.buffs_title = side_buffs_title;
        card.buffs = try buffsOut(words, side.buffs);
        card.others_title = others_title;
        const others = try a.alloc(Other, side.enemies.len - 1);
        for (side.enemies[1..], others) |enemy, *o| {
            const name = try words.bossName(enemy, null, null);
            o.* = .{
                .pic = try words.pic(name, enemy.picture),
                .hp = if (enemy.hp == 0) null else try commas(a, enemy.hp),
                .hit = try words.hit(name),
            };
        }
        card.others = others;
        try cards.append(a, card);
    }
    return a.dupe(Part, &.{.{
        .title = try std.fmt.allocPrint(a, "Floor {d}", .{floor.number}),
        .ranks = null,
        .cards = cards.items,
        .blocks = try blockOf(words, shared_title, false, floor.shared),
    }});
}

/// What every enemy's card has; the rest is the caller's.
fn enemyCard(words: *Words, enemy: gameinfo.Enemy, name: []const u8) !Card {
    return .{
        .side = null,
        .pic = try words.pic(name, enemy.picture),
        .hit = try words.hit(name),
        .facts = try factsText(words.allocator, enemy),
        .weak = try words.elements(enemy.weak),
        .resists = try words.elements(enemy.resists),
        .hp = try hpLines(words.allocator, enemy),
        .stats = null,
        .buffs_title = "",
        .buffs = &.{},
        .others_title = "",
        .others = &.{},
    };
}

fn factsText(a: std.mem.Allocator, enemy: gameinfo.Enemy) ![]const u8 {
    if (enemy.level == 0) return "";
    if (enemy.hp_levels == 0) return std.fmt.allocPrint(a, "Lv. {d}", .{enemy.level});
    return std.fmt.allocPrint(a, "Lv. {d}" ++ between ++ "{d} HP level{s}", .{ enemy.level, enemy.hp_levels, if (enemy.hp_levels == 1) "" else "s" });
}

fn hpLines(a: std.mem.Allocator, enemy: gameinfo.Enemy) ![]const Hp {
    const leveled = enemy.hp_levels != 0;
    var out: std.ArrayList(Hp) = .empty;
    if (enemy.hp != 0) try out.append(a, .{ .label = "HP", .value = try commas(a, enemy.hp), .after = if (leveled) "at its last level" else null });
    if (leveled and enemy.hp_total != 0) try out.append(a, .{ .label = "HP in total", .value = try commas(a, enemy.hp_total), .after = null });
    return out.items;
}

fn statsText(a: std.mem.Allocator, boss: gameinfo.Enemy) !?[]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (boss.def != 0) try out.append(a, try std.fmt.allocPrint(a, "DEF {s}", .{try commas(a, boss.def)}));
    if (boss.stun != 0) try out.append(a, try std.fmt.allocPrint(a, "Stun {s}", .{try commas(a, boss.stun)}));
    return if (out.items.len == 0) null else try std.mem.join(a, between, out.items);
}

fn ranksText(a: std.mem.Allocator, ranks: [3]u32) !?[]const u8 {
    if (std.mem.allEqual(u32, &ranks, 0)) return null;
    return try std.fmt.allocPrint(a, "Ranks: S {s}" ++ between ++ "A {s}" ++ between ++ "B {s}", .{ try commas(a, ranks[0]), try commas(a, ranks[1]), try commas(a, ranks[2]) });
}

/// 14,200.
fn commas(a: std.mem.Allocator, n: u64) ![]const u8 {
    var buffer: [32]u8 = undefined;
    return a.dupe(u8, taskstate.grouped(&buffer, n));
}

/// The buffs for the page; nanoka has some with neither a title nor a text, which are left out, and some with
/// only the game's key for their text, which is never shown.
fn buffsOut(words: *Words, buffs: []const gameinfo.Buff) ![]const Buff {
    var out: std.ArrayList(Buff) = .empty;
    for (buffs) |buff| {
        if (buff.title == null and buff.text.len == 0) continue;
        const text = if (marks.hiddenText(buff.text)) no_text else buff.text;
        try out.append(words.allocator, .{ .title = buff.title, .text = try changeparts.spansOut(words.allocator, text, words.terms) });
    }
    return out.items;
}

/// One block, or none when it would be empty.
fn blockOf(words: *Words, title: []const u8, boxed: bool, buffs: []const gameinfo.Buff) ![]const Block {
    const shown = try buffsOut(words, buffs);
    if (shown.len == 0) return &.{};
    return words.allocator.dupe(Block, &.{.{ .title = title, .boxed = boxed, .buffs = shown }});
}

/// Whether two modes' buffs read the same.
fn sameBuffs(one: []const gameinfo.Buff, other: []const gameinfo.Buff) bool {
    if (one.len != other.len) return false;
    for (one, other) |x, y| {
        if (!std.mem.eql(u8, x.title orelse "", y.title orelse "") or x.text.len != y.text.len) return false;
        for (x.text, y.text) |s, t| if (!std.mem.eql(u8, s.text, t.text)) return false;
    }
    return true;
}

const testing = std.testing;

/// A made-up look's words over `root`.
fn testWords(a: std.mem.Allocator, root: std.Io.Dir, q: []const u8) !Words {
    var terms: marks.Terms = .{};
    try terms.map.put(a, "7", .{ .name = "Test Barrier", .desc = "Made-up." });
    return .{ .allocator = a, .io = testing.io, .root = root, .terms = terms, .q = q };
}

fn testDetails(a: std.mem.Allocator, kind: gameinfo.RotationKind, id: u32, page: []const u8, terms: marks.Terms) !gameinfo.Details {
    return @import("../nanoka.zig").readDetails(a, kind, id, page, terms);
}

/// `text` with the first `old` in it replaced; fails when there's none.
fn swap(a: std.mem.Allocator, text: []const u8, old: []const u8, new: []const u8) ![]const u8 {
    const at = std.mem.indexOf(u8, text, old) orelse return error.NotInFixture;
    return std.mem.concat(a, u8, &.{ text[0..at], new, text[at + old.len ..] });
}

fn expectText(want: ?[]const u8, got: ?[]const u8) !void {
    try testing.expectEqual(want == null, got == null);
    if (want) |text| try testing.expectEqualStrings(text, got.?);
}

fn expectHp(want: []const Hp, got: []const Hp) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try testing.expectEqualStrings(w.label, g.label);
        try testing.expectEqualStrings(w.value, g.value);
        try expectText(w.after, g.after);
    }
}

fn expectNames(want: []const []const u8, got: []const El) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g.name);
}

fn expectTitles(want: []const ?[]const u8, got: []const Buff) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try expectText(w, g.title);
}

test "a Deadly Assault rotation's bosses, buffs and ranks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var words = try testWords(a, tmp.dir, "");

    // The made-up 99001 with DEF and stun, a buff with nothing in it, a term, and hard picks like the normal ones.
    const picks =
        \\"selectable_buff":{"701":{"title":"Pick A","desc":"First."},"702":{"title":"Pick B","desc":"Second."},"703":{"title":"Pick C","desc":"Third."}},"s_rank_goal":30000
    ;
    var page: []const u8 = @import("../testing.zig").nanoka.details_99001;
    page = try std.mem.replaceOwned(u8, a, page, "{\"hp\":1000000.4}", "{\"hp\":1000000.4,\"defence\":952.8,\"stun\":15487}");
    page = try swap(a, page, "{\"hp\":2000}", "{\"hp\":2000,\"defence\":1100}");
    page = try swap(a, page, "\"monster_level\":71,\"layer_buff\":{}", "\"monster_level\":71,\"layer_buff\":{\"9103\":{\"title\":\"TBD\",\"desc\":\"\"}}");
    page = try swap(a, page, "Plain rule.", "A <Term:7></Term> rule.");
    const other_picks = page;
    page = try swap(a, page, "\"selectable_buff\":{},\"s_rank_goal\":30000", picks);

    const parts = try deadlyAssault(&words, try testDetails(a, .deadly_assault, 99001, page, words.terms), &.{});
    try testing.expectEqual(@as(usize, 2), parts.len);

    const normal = parts[0];
    try expectText(null, normal.title);
    try expectText("Ranks: S 20,000 \u{b7} A 14,000 \u{b7} B 6,000", normal.ranks);
    try testing.expectEqual(@as(usize, 3), normal.cards.len);
    const golem = normal.cards[0];
    try expectText(null, golem.side);
    try testing.expectEqualStrings("Test Golem", golem.pic.name);
    try testing.expectEqualStrings("Lv. 70 \u{b7} 2 HP levels", golem.facts);
    try expectHp(&.{
        .{ .label = "HP", .value = "500,000", .after = "at its last level" },
        .{ .label = "HP in total", .value = "620,000", .after = null },
    }, golem.hp);
    try expectText("DEF 953 \u{b7} Stun 15,487", golem.stats);
    try expectNames(&.{ "Fire", "Electric" }, golem.weak);
    try expectNames(&.{"Ice"}, golem.resists);
    try testing.expectEqualStrings("Zone buffs", golem.buffs_title);
    try expectTitles(&.{ null, "Made Up Rule" }, golem.buffs);
    try testing.expectEqualStrings("Hidden title.", golem.buffs[0].text[0].text);
    try testing.expectEqualStrings("Test Barrier", golem.buffs[1].text[1].text);
    try expectText("Made-up.", golem.buffs[1].text[1].hover);
    try testing.expectEqual(@as(usize, 0), golem.others.len);

    const husk = normal.cards[1];
    try expectText("DEF 1,100", husk.stats);
    try expectNames(&.{}, husk.weak);
    try testing.expectEqual(@as(usize, 0), husk.buffs.len);
    try expectText(null, normal.cards[2].stats);

    try testing.expectEqual(@as(usize, 1), normal.blocks.len);
    try testing.expectEqualStrings("Buffs you can pick", normal.blocks[0].title);
    try testing.expect(normal.blocks[0].boxed);
    try expectTitles(&.{ "Pick A", "Pick B", "Pick C" }, normal.blocks[0].buffs);

    const hard = parts[1];
    try expectText("Hard mode", hard.title);
    try expectText("Ranks: S 30,000 \u{b7} A 20,000 \u{b7} B 10,000", hard.ranks);
    try testing.expectEqualStrings("Lv. 80 \u{b7} 2 HP levels", hard.cards[0].facts);
    try testing.expectEqualStrings("1,360,000", hard.cards[0].hp[1].value);
    try expectText("DEF 953 \u{b7} Stun 15,487", hard.cards[0].stats);
    try expectTitles(&.{"Hard Mode"}, hard.cards[0].buffs);
    // Its picks are the normal mode's, so they show once.
    try testing.expectEqual(@as(usize, 0), hard.blocks.len);

    // A hard mode with picks of its own shows them; one with none has no block.
    const own = try swap(a, other_picks, "\"selectable_buff\":{},\"s_rank_goal\":30000", "\"selectable_buff\":{\"704\":{\"title\":\"Pick D\",\"desc\":\"Fourth.\"}},\"s_rank_goal\":30000");
    const own_parts = try deadlyAssault(&words, try testDetails(a, .deadly_assault, 99001, own, .{}), &.{});
    try testing.expectEqual(@as(usize, 1), own_parts[1].blocks.len);
    try testing.expectEqualStrings("Buffs you can pick", own_parts[1].blocks[0].title);
    try testing.expect(own_parts[1].blocks[0].boxed);
    try expectTitles(&.{"Pick D"}, own_parts[1].blocks[0].buffs);
    const none_parts = try deadlyAssault(&words, try testDetails(a, .deadly_assault, 99001, other_picks, .{}), &.{});
    try testing.expectEqual(@as(usize, 0), none_parts[1].blocks.len);
}

test "a boss's numbers that aren't known are left out" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var words = try testWords(a, tmp.dir, "");
    const cases = [_]struct { boss: gameinfo.Enemy, facts: []const u8, hp: []const Hp, stats: ?[]const u8 }{
        .{ .boss = .{}, .facts = "", .hp = &.{}, .stats = null },
        .{ .boss = .{ .hp_levels = 3 }, .facts = "", .hp = &.{}, .stats = null },
        .{ .boss = .{ .level = 70, .hp = 5000, .hp_total = 5000 }, .facts = "Lv. 70", .hp = &.{.{ .label = "HP", .value = "5,000", .after = null }}, .stats = null },
        .{
            .boss = .{ .level = 70, .hp = 5000, .hp_total = 5000, .hp_levels = 1, .stun = 15487 },
            .facts = "Lv. 70 \u{b7} 1 HP level",
            .hp = &.{ .{ .label = "HP", .value = "5,000", .after = "at its last level" }, .{ .label = "HP in total", .value = "5,000", .after = null } },
            .stats = "Stun 15,487",
        },
        .{
            .boss = .{ .level = 70, .hp = 38858029, .hp_total = 613956869, .hp_levels = 24, .def = 953 },
            .facts = "Lv. 70 \u{b7} 24 HP levels",
            .hp = &.{ .{ .label = "HP", .value = "38,858,029", .after = "at its last level" }, .{ .label = "HP in total", .value = "613,956,869", .after = null } },
            .stats = "DEF 953",
        },
    };
    for (cases) |case| {
        const modes = [_]gameinfo.Mode{.{ .id = 1, .hard = false, .stages = &.{.{ .boss = case.boss }} }};
        const parts = try deadlyAssault(&words, .{ .modes = &modes }, &.{});
        try testing.expectEqualStrings(case.facts, parts[0].cards[0].facts);
        try expectHp(case.hp, parts[0].cards[0].hp);
        try expectText(case.stats, parts[0].cards[0].stats);
        try expectText(null, parts[0].ranks);
        try testing.expectEqual(@as(usize, 0), parts[0].blocks.len);
    }
}

test "a boss with no English name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var words = try testWords(a, tmp.dir, "");
    const layer = "OfficialName_Monster_HollowVenger";
    try testing.expectEqualStrings("Test Golem", try words.bossName(.{ .name = "Test Golem" }, "Golem Stage", layer));
    try testing.expectEqualStrings("Golem Stage", try words.bossName(.{}, "Golem Stage", layer));
    try testing.expectEqualStrings("Hollow Venger", try words.bossName(.{}, null, layer));
    try testing.expectEqualStrings("Unknown boss", try words.bossName(.{}, null, "61001_LayerName1"));
    try testing.expectEqualStrings("Unknown boss", try words.bossName(.{}, null, null));

    // The layers are the normal mode's, stage by stage; there may be fewer of them.
    const stages = [_]gameinfo.Stage{ .{ .title = "Golem Stage", .boss = .{} }, .{ .boss = .{} }, .{ .boss = .{} } };
    const modes = [_]gameinfo.Mode{ .{ .id = 2, .hard = true, .stages = stages[1..2] }, .{ .id = 1, .hard = false, .stages = &stages } };
    const layers = [_][]const u8{ layer, layer };
    const parts = try deadlyAssault(&words, .{ .modes = &modes }, &layers);
    const wanted = [_][]const u8{ "Golem Stage", "Hollow Venger", "Unknown boss" };
    for (wanted, parts[0].cards) |name, card| try testing.expectEqualStrings(name, card.pic.name);
    try testing.expectEqualStrings("Unknown boss", parts[1].cards[0].pic.name);

    // With only a hard mode, they're its own.
    const alone = try deadlyAssault(&words, .{ .modes = modes[0..1] }, &layers);
    try testing.expectEqual(@as(usize, 1), alone.len);
    try expectText("Hard mode", alone[0].title);
    try testing.expectEqualStrings("Hollow Venger", alone[0].cards[0].pic.name);
}

test "a Shiyu Defense floor, side by side" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var words = try testWords(a, tmp.dir, "");
    const fixtures = @import("../testing.zig").nanoka;

    // DEF and stun are only for Deadly Assault's bosses.
    const five_page = try std.mem.replaceOwned(u8, a, fixtures.details_98001, "{\"hp\":52688086}", "{\"hp\":52688086,\"defence\":953,\"stun\":15487}");
    const five = try shiyu(&words, (try testDetails(a, .shiyu, 98001, five_page, .{})).floor.?);
    try testing.expectEqual(@as(usize, 1), five.len);
    try expectText("Floor 5", five[0].title);
    try expectText(null, five[0].ranks);
    try testing.expectEqual(@as(usize, 3), five[0].cards.len);
    for (five[0].cards, [_][]const u8{ "Side 1", "Side 2", "Side 3" }, [_][]const u8{ "Own One", "Own Two", "Own Three" }) |card, side, buff| {
        try expectText(side, card.side);
        try testing.expectEqualStrings("Stage buff for this side", card.buffs_title);
        try expectTitles(&.{buff}, card.buffs);
        try expectText(null, card.stats);
        try testing.expectEqual(@as(usize, 0), card.others.len);
    }
    const wisp = five[0].cards[0];
    try testing.expectEqualStrings("Test Wisp", wisp.pic.name);
    try testing.expectEqualStrings("Lv. 55", wisp.facts);
    try expectHp(&.{.{ .label = "HP", .value = "52,688,086", .after = null }}, wisp.hp);
    try expectNames(&.{"Fire"}, wisp.weak);
    try expectNames(&.{"Ice"}, wisp.resists);
    try testing.expectEqual(@as(usize, 1), five[0].blocks.len);
    try testing.expectEqualStrings("On every side", five[0].blocks[0].title);
    try testing.expect(!five[0].blocks[0].boxed);
    try expectTitles(&.{ "Shared A", "Shared B" }, five[0].blocks[0].buffs);

    const seven = try shiyu(&words, (try testDetails(a, .shiyu, 98002, fixtures.details_98002, .{})).floor.?);
    try expectText("Floor 7", seven[0].title);
    try testing.expectEqual(@as(usize, 2), seven[0].cards.len);
    for (seven[0].cards) |card| try testing.expectEqual(@as(usize, 0), card.buffs.len);
    try testing.expectEqualStrings("Also on this side", seven[0].cards[0].others_title);
    try testing.expectEqual(@as(usize, 1), seven[0].cards[0].others.len);
    try testing.expectEqualStrings("Test Mite", seven[0].cards[0].others[0].pic.name);
    try expectText("800", seven[0].cards[0].others[0].hp);
    try testing.expectEqual(@as(usize, 0), seven[0].cards[1].others.len);
    try expectTitles(&.{null}, seven[0].blocks[0].buffs);

    // A side with no enemies is left out, and the others keep their numbers. No shared buff, no block.
    const sides = [_]gameinfo.Side{
        .{ .enemies = &.{ .{ .name = "Test Mote" }, .{} } },
        .{ .buffs = &.{.{ .title = "Own" }} },
        .{ .enemies = &.{.{ .name = "Test Wisp" }} },
    };
    const gap = try shiyu(&words, .{ .number = 5, .shared = &.{.{}}, .sides = &sides });
    try testing.expectEqual(@as(usize, 2), gap[0].cards.len);
    try expectText("Side 1", gap[0].cards[0].side);
    try expectText("Side 3", gap[0].cards[1].side);
    try testing.expectEqualStrings("Unknown boss", gap[0].cards[0].others[0].pic.name);
    try expectText(null, gap[0].cards[0].others[0].hp);
    try testing.expectEqual(@as(usize, 0), gap[0].blocks.len);
}

test "pictures and lit names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, gameinfo.images);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "images/boss-Monster_TestGolem.png", .data = "x" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "images/element-Fire.png", .data = "x" });

    var words = try testWords(a, tmp.dir, "gOL");
    const golem = try words.pic("Test Golem", "Monster_TestGolem");
    try testing.expectEqualStrings("Test Golem", golem.name);
    try expectText("/images/boss-Monster_TestGolem.png", golem.picture);
    try testing.expectEqualStrings("T", golem.letter);
    try expectText(null, (try words.pic("Husk", "Monster_TestHusk")).picture);
    try testing.expectEqualStrings("H", (try words.pic("Husk", null)).letter);
    try expectText(null, (try words.pic("Husk", null)).picture);

    const elements = try words.elements(&.{ "Fire", "Ice" });
    try expectNames(&.{ "Fire", "Ice" }, elements);
    try expectText("/images/element-Fire.png", elements[0].icon);
    try expectText(null, elements[1].icon);

    // Each is looked for once in a look, found or not.
    try tmp.dir.deleteFile(testing.io, "images/boss-Monster_TestGolem.png");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "images/element-Ice.png", .data = "x" });
    try expectText("/images/boss-Monster_TestGolem.png", (try words.pic("Test Golem", "Monster_TestGolem")).picture);
    try expectText(null, (try words.elements(&.{"Ice"}))[0].icon);

    try testing.expect(try words.hit("Test Golem"));
    try testing.expect(!try words.hit("Test Husk"));
    const sides = [_]gameinfo.Side{.{ .enemies = &.{ .{ .name = "Test Husk" }, .{ .name = "Test Golem" } } }};
    const card = (try shiyu(&words, .{ .number = 5, .sides = &sides }))[0].cards[0];
    try testing.expect(!card.hit);
    try testing.expect(card.others[0].hit);
    words.q = "";
    try testing.expect(!try words.hit("Test Golem"));
}
