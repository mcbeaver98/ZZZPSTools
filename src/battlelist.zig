//! The Battles screen's rules over a list of `battles.Battle` values, for the screen and Play's
//! battle card (spec 7): the score shown, when a battle started, the viewer's Dummy and Completed
//! rules, sorting, Show only, search, Best, the summary, the left panel's dates and sessions and
//! the latest battle. Pure functions over plain data: no file access.

const std = @import("std");
const battles = @import("battles.zig");
const names_mod = @import("names.zig");

const Battle = battles.Battle;
const Names = names_mod.Names;

/// The viewer's dummy rule (the Combat Log Viewer): the enemy's HP is above this.
const dummy_hp_limit: f64 = 2e9;
/// The viewer's other dummy rule: damage x this / score above `dummy_hp_limit` (the damage an
/// enemy would have to have to be worth that score).
const dummy_score_factor: f64 = 90000;
/// The viewer's completed rule: the battle clock is over this many seconds.
const completed_seconds: f64 = 160;

/// An unfinished battle: the report's result is 3.
pub fn isUnfinished(battle: Battle) bool {
    return if (battle.result) |r| r == 3 else false;
}

/// The score the screens show: none for an unfinished battle (result 3).
pub fn shownScore(battle: Battle) ?u64 {
    if (isUnfinished(battle)) return null;
    return battle.score;
}

/// Unix seconds the battle started: battle.txt's start; else the report's time minus the
/// results screen's time; else the report's time.
pub fn when(battle: Battle) i64 {
    if (battle.awake_ms) |ms| return @divFloor(ms, 1000);
    if (battle.time_s) |t| return battle.reported - @as(i64, t);
    return battle.reported;
}

/// The day of its session, `2026-10-22`.
pub fn day(battle: Battle) []const u8 {
    return battle.session[0..@min(10, battle.session.len)];
}

/// The viewer's dummy rule: enemy HP over 2e9, or total damage x 90000 / score over 2e9.
pub fn isDummy(battle: Battle) bool {
    if (battle.enemy_hp) |hp| {
        if (@as(f64, @floatFromInt(hp)) > dummy_hp_limit) return true;
    }
    const score = battle.score orelse return false;
    const damage = battle.total_damage orelse return false;
    if (score == 0 or damage == 0) return false;
    const worth = @as(f64, @floatFromInt(damage)) * dummy_score_factor / @as(f64, @floatFromInt(score));
    return worth > dummy_hp_limit;
}

/// Over 160 s on the battle clock; without one, on the results screen's time, and never for an
/// unfinished battle, whose results-screen time counts its pauses (the owner, 2026-11-19).
pub fn isCompleted(battle: Battle) bool {
    if (battle.clock_s) |c| return c > completed_seconds;
    if (isUnfinished(battle)) return false;
    if (battle.time_s) |t| return @as(f64, @floatFromInt(t)) > completed_seconds;
    return false;
}

pub const Sort = enum {
    recent,
    number,
    score,
    damage,

    /// "Most recent first", "Battle number", "Score", "Total damage".
    pub fn label(self: Sort) []const u8 {
        return switch (self) {
            .recent => "Most recent first",
            .number => "Battle number",
            .score => "Score",
            .damage => "Total damage",
        };
    }
};

pub const Only = enum {
    dummy,
    completed,

    /// "Dummy runs", "Completed runs".
    pub fn label(self: Only) []const u8 {
        return switch (self) {
            .dummy => "Dummy runs",
            .completed => "Completed runs",
        };
    }
};

pub const View = struct {
    /// The date picked in the left panel; null for every date. Ignored while searching.
    day: ?[]const u8 = null,
    search: []const u8 = "",
    sort: Sort = .recent,
    dummy: bool = false,
    completed: bool = false,
};

pub const Summary = struct { shown: usize, pool: usize, best_score: ?u64, best_damage: ?u64 };
pub const Shown = struct { order: []const usize, summary: Summary };

const separators = " ,\t";

/// Whether `search` has any word at all (a blank one is no search).
fn isSearch(search: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, search, separators);
    return words.next() != null;
}

/// The battle number a search word names (`1`, `B01`, `b1`), if it is one.
fn numberWord(word: []const u8) ?u64 {
    var digits = word;
    if (digits.len > 1 and (digits[0] == 'B' or digits[0] == 'b')) digits = digits[1..];
    if (digits.len == 0) return null;
    for (digits) |c| if (c < '0' or c > '9') return null;
    // Too long for a number: still a number word, one no battle has.
    return std.fmt.parseInt(u64, digits, 10) catch std.math.maxInt(u64);
}

/// Whether `battle` fits every word of `search`: words are split on spaces and commas, and
/// `battle` is skipped. `B01` or `b1` must be the battle's number; a number of digits alone (`1`,
/// `11`) must be the battle's number or a whole word of some agent's name ("Soldier 11"); any
/// other word must be inside some agent's name. Case is ignored. A name `names.json` lacks is
/// never found.
pub fn matches(battle: Battle, search: []const u8, names: Names) bool {
    var words = std.mem.tokenizeAny(u8, search, separators);
    while (words.next()) |word| {
        if (std.ascii.eqlIgnoreCase(word, "battle")) continue;
        if (numberWord(word)) |n| {
            if (n == battle.number) continue;
            if (std.ascii.isDigit(word[0]) and anyName(battle, names, word, .whole_word)) continue;
            return false;
        }
        if (!anyName(battle, names, word, .inside)) return false;
    }
    return true;
}

const Within = enum { inside, whole_word };

/// Whether some agent's name holds `word`, ignoring case: anywhere in it, or as a whole word.
fn anyName(battle: Battle, names: Names, word: []const u8, within: Within) bool {
    for (battle.agents) |agent| {
        const name = names.character(agent.id) orelse continue;
        const found = switch (within) {
            .inside => std.ascii.findIgnoreCase(name, word) != null,
            .whole_word => hasWord(name, word),
        };
        if (found) return true;
    }
    return false;
}

/// Whether `word` is one of `name`'s words (runs of ASCII letters and digits), ignoring case.
fn hasWord(name: []const u8, word: []const u8) bool {
    var i: usize = 0;
    while (i < name.len) {
        if (!std.ascii.isAlphanumeric(name[i])) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < name.len and std.ascii.isAlphanumeric(name[i])) i += 1;
        if (std.ascii.eqlIgnoreCase(name[start..i], word)) return true;
    }
    return false;
}

const Ctx = struct { list: []const Battle };

/// Most recent first; ties by session name (newest first), then number (highest first).
fn recentFirst(ctx: Ctx, i: usize, j: usize) bool {
    const a = ctx.list[i];
    const b = ctx.list[j];
    const wa = when(a);
    const wb = when(b);
    if (wa != wb) return wa > wb;
    if (battles.newerSession({}, a.session, b.session)) return true;
    if (battles.newerSession({}, b.session, a.session)) return false;
    return a.number > b.number;
}

fn byRecent(ctx: Ctx, i: usize, j: usize) bool {
    return recentFirst(ctx, i, j);
}

/// Lowest number first; the same number, the earlier battle first.
fn byNumber(ctx: Ctx, i: usize, j: usize) bool {
    const a = ctx.list[i];
    const b = ctx.list[j];
    if (a.number != b.number) return a.number < b.number;
    return recentFirst(ctx, j, i);
}

fn byScore(ctx: Ctx, i: usize, j: usize) bool {
    const a = shownScore(ctx.list[i]);
    const b = shownScore(ctx.list[j]);
    if (a != null and b != null) {
        if (a.? != b.?) return a.? > b.?;
        return recentFirst(ctx, i, j);
    }
    if (a != null) return true;
    if (b != null) return false;
    return recentFirst(ctx, i, j);
}

fn byDamage(ctx: Ctx, i: usize, j: usize) bool {
    const a = ctx.list[i].total_damage;
    const b = ctx.list[j].total_damage;
    if (a != null and b != null) {
        if (a.? != b.?) return a.? > b.?;
        return recentFirst(ctx, i, j);
    }
    if (a != null) return true;
    if (b != null) return false;
    return recentFirst(ctx, i, j);
}

/// The battles to show, as indexes into `list` in the view's order, and the summary over them.
/// The pool is every match while searching (the picked date ignored), else the picked date's
/// battles (every date when none is picked); Show only then narrows it, and both choices on show
/// the battles that are both. The caller owns `order`.
pub fn show(allocator: std.mem.Allocator, list: []const Battle, view: View, names: Names) !Shown {
    const searching = isSearch(view.search);
    var order: std.ArrayList(usize) = .empty;
    errdefer order.deinit(allocator);
    var pool: usize = 0;
    var best_score: ?u64 = null;
    var best_damage: ?u64 = null;
    for (list, 0..) |battle, i| {
        if (searching) {
            if (!matches(battle, view.search, names)) continue;
        } else if (view.day) |d| {
            if (!std.mem.eql(u8, day(battle), d)) continue;
        }
        pool += 1;
        if (view.dummy and !isDummy(battle)) continue;
        if (view.completed and !isCompleted(battle)) continue;
        try order.append(allocator, i);
        if (shownScore(battle)) |s| best_score = @max(best_score orelse 0, s);
        if (battle.total_damage) |d| best_damage = @max(best_damage orelse 0, d);
    }
    const ctx: Ctx = .{ .list = list };
    switch (view.sort) {
        .recent => std.mem.sort(usize, order.items, ctx, byRecent),
        .number => std.mem.sort(usize, order.items, ctx, byNumber),
        .score => std.mem.sort(usize, order.items, ctx, byScore),
        .damage => std.mem.sort(usize, order.items, ctx, byDamage),
    }
    const shown = order.items.len;
    return .{
        .order = try order.toOwnedSlice(allocator),
        .summary = .{ .shown = shown, .pool = pool, .best_score = best_score, .best_damage = best_damage },
    };
}

/// Whether each battle has its day's highest shown score (ties all do), whatever is shown. Only a
/// score above 0 can be Best: a day whose highest is 0 has none.
pub fn bests(allocator: std.mem.Allocator, list: []const Battle) ![]bool {
    var top: std.StringHashMapUnmanaged(u64) = .empty;
    defer top.deinit(allocator);
    for (list) |battle| {
        const s = bestScore(battle) orelse continue;
        const entry = try top.getOrPut(allocator, day(battle));
        if (!entry.found_existing or s > entry.value_ptr.*) entry.value_ptr.* = s;
    }
    const out = try allocator.alloc(bool, list.len);
    for (list, out) |battle, *flag| {
        const s = bestScore(battle) orelse {
            flag.* = false;
            continue;
        };
        flag.* = top.get(day(battle)).? == s;
    }
    return out;
}

/// The shown score when it's above 0, the only kind that can be Best.
fn bestScore(battle: Battle) ?u64 {
    const s = shownScore(battle) orelse return null;
    return if (s > 0) s else null;
}

/// The battle that started last, for Play; null when there's none.
pub fn latest(list: []const Battle) ?usize {
    if (list.len == 0) return null;
    const ctx: Ctx = .{ .list = list };
    var best: usize = 0;
    for (1..list.len) |i| {
        if (recentFirst(ctx, i, best)) best = i;
    }
    return best;
}

pub const Session = struct { name: []const u8, battles: []const usize };
pub const Day = struct { day: []const u8, sessions: []const Session };

fn newestSession(ctx: Ctx, i: usize, j: usize) bool {
    const a = ctx.list[i];
    const b = ctx.list[j];
    if (battles.newerSession({}, a.session, b.session)) return true;
    if (battles.newerSession({}, b.session, a.session)) return false;
    if (a.number != b.number) return a.number > b.number;
    return std.mem.order(u8, a.folder, b.folder) == .gt;
}

/// Dates newest first; in each, sessions newest first; in each, battles highest number first.
/// Everything is allocated from `allocator` (an arena: nothing is freed one by one).
pub fn tree(allocator: std.mem.Allocator, list: []const Battle) ![]Day {
    const idx = try allocator.alloc(usize, list.len);
    for (idx, 0..) |*p, i| p.* = i;
    std.mem.sort(usize, idx, Ctx{ .list = list }, newestSession);
    var days: std.ArrayList(Day) = .empty;
    var sessions: std.ArrayList(Session) = .empty;
    var k: usize = 0;
    while (k < idx.len) {
        const name = list[idx[k]].session;
        var end = k;
        while (end < idx.len and std.mem.eql(u8, list[idx[end]].session, name)) end += 1;
        const the_day = day(list[idx[k]]);
        // A new date starts when this session's day differs from the open one's.
        if (days.items.len > 0 and !std.mem.eql(u8, days.items[days.items.len - 1].day, the_day)) {
            days.items[days.items.len - 1].sessions = try sessions.toOwnedSlice(allocator);
        }
        if (days.items.len == 0 or !std.mem.eql(u8, days.items[days.items.len - 1].day, the_day)) {
            try days.append(allocator, .{ .day = the_day, .sessions = &.{} });
        }
        try sessions.append(allocator, .{ .name = name, .battles = idx[k..end] });
        k = end;
    }
    if (days.items.len > 0) days.items[days.items.len - 1].sessions = try sessions.toOwnedSlice(allocator);
    return days.toOwnedSlice(allocator);
}

// ---- tests ----

const testing = std.testing;

fn fixture(session: []const u8, number: u32, reported: i64) Battle {
    return .{ .session = session, .folder = "B", .number = number, .reported = reported };
}

fn agentsOf(comptime ids: []const u32) []const battles.Agent {
    comptime var out: [ids.len]battles.Agent = undefined;
    inline for (ids, 0..) |id, i| out[i] = .{ .id = id };
    const final = out;
    return &final;
}

test "an unfinished battle's score is never shown, sorted or Best" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try names_mod.parse(a, names_mod.built_in);
    var unfinished = fixture("2026-10-22_14-00-00", 1, 100);
    unfinished.result = 3;
    unfinished.score = 885;
    var finished = fixture("2026-10-22_14-00-00", 2, 200);
    finished.result = 1;
    finished.score = 600;
    var none = fixture("2026-10-22_14-00-00", 3, 50);
    none.result = 1;
    const list = [_]Battle{ unfinished, finished, none };
    try testing.expectEqual(@as(?u64, null), shownScore(unfinished));
    try testing.expectEqual(@as(?u64, 600), shownScore(finished));
    const best = try bests(a, &list);
    try testing.expectEqualSlices(bool, &.{ false, true, false }, best);
    const shown = try show(a, &list, .{ .sort = .score }, names);
    try testing.expectEqualSlices(usize, &.{ 1, 0, 2 }, shown.order);
    try testing.expectEqual(@as(?u64, 600), shown.summary.best_score);
}

test "the start comes from battle.txt, else the report's time less the results time" {
    var b = fixture("s", 1, 1000);
    b.awake_ms = 1_700_000_000_500;
    try testing.expectEqual(@as(i64, 1_700_000_000), when(b));
    b = fixture("s", 1, 1000);
    b.time_s = 183;
    try testing.expectEqual(@as(i64, 817), when(b));
    b = fixture("s", 1, 1000);
    try testing.expectEqual(@as(i64, 1000), when(b));
    b = fixture("s", 1, 0);
    b.time_s = std.math.maxInt(u32);
    try testing.expectEqual(@as(i64, -4_294_967_295), when(b));
}

test "a dummy run has huge enemy HP, or damage far beyond its score" {
    var b = fixture("s", 1, 0);
    b.enemy_hp = 3_347_324_928;
    try testing.expect(isDummy(b));
    b.enemy_hp = 1_900_000_000;
    try testing.expect(!isDummy(b));
    b = fixture("s", 1, 0);
    b.total_damage = 80_883_935;
    b.score = 2175;
    try testing.expect(isDummy(b));
    b.total_damage = 92_511_231;
    b.score = 56118;
    try testing.expect(!isDummy(b));
    b.score = 0;
    try testing.expect(!isDummy(b));
    b.score = null;
    try testing.expect(!isDummy(b));
    b = fixture("s", 1, 0);
    b.score = 1000;
    try testing.expect(!isDummy(b));
    b.total_damage = 200_000_000_000_000;
    b.score = 1;
    try testing.expect(isDummy(b));
}

test "completed uses the battle clock first" {
    var b = fixture("s", 1, 0);
    b.clock_s = 176.8;
    b.time_s = 346;
    try testing.expect(isCompleted(b));
    b.clock_s = 102.6;
    try testing.expect(!isCompleted(b));
    b.clock_s = null;
    b.time_s = 182;
    try testing.expect(isCompleted(b));
    b.time_s = 160;
    try testing.expect(!isCompleted(b));
    b.time_s = null;
    try testing.expect(!isCompleted(b));
}

test "without the battle clock an unfinished battle is never completed" {
    var b = fixture("s", 1, 0);
    b.result = 3;
    // A quit run whose results-screen time is long only because of pauses (the owner, 2026-11-19).
    b.time_s = 2523;
    try testing.expect(!isCompleted(b));
    b.time_s = 168;
    try testing.expect(!isCompleted(b));
    // A finished run with the same time still counts.
    b.result = 2;
    try testing.expect(isCompleted(b));
    // With the battle clock, the clock decides, as the viewer's rule does.
    b.result = 3;
    b.clock_s = 176.8;
    try testing.expect(isCompleted(b));
}

test "each sort puts the battles in order" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try names_mod.parse(a, names_mod.built_in);
    var A = fixture("2026-10-22_10-00-00", 1, 1000);
    A.score = 2000;
    A.total_damage = 50_000_000;
    var B = fixture("2026-10-22_10-00-00", 2, 2000);
    B.result = 3;
    B.score = 900;
    var C = fixture("2026-10-22_12-00-00", 1, 3000);
    C.score = 2500;
    var D = fixture("2026-10-22_12-00-00", 3, 4000);
    D.total_damage = 70_000_000;
    // Deliberately not in order, so the sorts can't pass by keeping the input order.
    const list = [_]Battle{ C, A, D, B };
    const iA: usize = 1;
    const iB: usize = 3;
    const iC: usize = 0;
    const iD: usize = 2;
    const recent = try show(a, &list, .{ .sort = .recent }, names);
    try testing.expectEqualSlices(usize, &.{ iD, iC, iB, iA }, recent.order);
    const number = try show(a, &list, .{ .sort = .number }, names);
    try testing.expectEqualSlices(usize, &.{ iA, iC, iB, iD }, number.order);
    const score = try show(a, &list, .{ .sort = .score }, names);
    try testing.expectEqualSlices(usize, &.{ iC, iA, iD, iB }, score.order);
    const damage = try show(a, &list, .{ .sort = .damage }, names);
    try testing.expectEqualSlices(usize, &.{ iD, iA, iC, iB }, damage.order);
    // Equal times fall back to the session, then the number, whatever the input order.
    const x = fixture("2026-10-22_10-00-00", 1, 500);
    const y = fixture("2026-10-22_10-00-00", 2, 500);
    const fwd = try show(a, &.{ x, y }, .{}, names);
    const rev = try show(a, &.{ y, x }, .{}, names);
    try testing.expectEqualSlices(usize, &.{ 1, 0 }, fwd.order);
    try testing.expectEqualSlices(usize, &.{ 0, 1 }, rev.order);
}

test "Show only keeps dummy or completed runs, and the summary counts what's shown" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try names_mod.parse(a, names_mod.built_in);
    const s = "2026-10-22_10-00-00";
    var b1 = fixture(s, 1, 100); // dummy, completed
    b1.enemy_hp = 3_000_000_000;
    b1.clock_s = 170;
    b1.score = 5000;
    b1.total_damage = 10_000_000;
    var b2 = fixture(s, 2, 200); // dummy, not completed
    b2.enemy_hp = 3_000_000_000;
    b2.clock_s = 50;
    b2.score = 100;
    b2.total_damage = 20_000_000;
    var b3 = fixture(s, 3, 300); // completed only
    b3.clock_s = 170;
    b3.score = 9000;
    b3.total_damage = 5_000_000;
    const b4 = fixture(s, 4, 400);
    const list = [_]Battle{ b1, b2, b3, b4 };

    const d = try show(a, &list, .{ .dummy = true }, names);
    try testing.expectEqual(@as(usize, 2), d.order.len);
    try testing.expectEqual(@as(usize, 2), d.summary.shown);
    try testing.expectEqual(@as(usize, 4), d.summary.pool);
    try testing.expectEqual(@as(?u64, 5000), d.summary.best_score);
    try testing.expectEqual(@as(?u64, 20_000_000), d.summary.best_damage);

    const both = try show(a, &list, .{ .dummy = true, .completed = true }, names);
    try testing.expectEqualSlices(usize, &.{0}, both.order);
    try testing.expectEqual(@as(?u64, 5000), both.summary.best_score);

    // Nothing shown has a score or damage.
    const only4 = [_]Battle{ b4, b2 };
    const none = try show(a, &only4, .{ .completed = true }, names);
    try testing.expectEqual(@as(usize, 0), none.summary.shown);
    try testing.expectEqual(@as(?u64, null), none.summary.best_score);
    try testing.expectEqual(@as(?u64, null), none.summary.best_damage);

    // Best ignores Show only.
    const best = try bests(a, &list);
    try testing.expect(best[2]);
}

test "a search finds a battle number or an agent, across every date" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try names_mod.parse(a, names_mod.built_in);
    var p1 = fixture("2026-10-22_10-00-00", 1, 100);
    p1.agents = agentsOf(&.{ 1641, 1561 });
    var p2 = fixture("2026-10-22_10-00-00", 2, 200);
    p2.agents = agentsOf(&.{1641});
    var p3 = fixture("2026-10-21_10-00-00", 1, 50);
    p3.agents = agentsOf(&.{1581});
    const list = [_]Battle{ p1, p2, p3 };
    for ([_][]const u8{ "1", "B01", "b1", "battle 1", "Battle,B1" }) |q| {
        const r = try show(a, &list, .{ .search = q, .day = "2026-10-22" }, names);
        try testing.expectEqual(@as(usize, 2), r.order.len);
        try testing.expectEqual(@as(usize, 2), r.summary.pool);
    }
    const phoe = try show(a, &list, .{ .search = "PHOE" }, names);
    try testing.expectEqual(@as(usize, 2), phoe.order.len);
    const phoe2 = try show(a, &list, .{ .search = "phoe 2" }, names);
    try testing.expectEqualSlices(usize, &.{1}, phoe2.order);
    const pv = try show(a, &list, .{ .search = "phoe vel" }, names);
    try testing.expectEqualSlices(usize, &.{0}, pv.order);
    try testing.expectEqual(@as(usize, 0), (try show(a, &list, .{ .search = "zzz" }, names)).order.len);
    try testing.expectEqual(@as(usize, 0), (try show(a, &list, .{ .search = "1 2" }, names)).order.len);
    const blank = try show(a, &list, .{ .search = "  ", .day = "2026-10-21" }, names);
    try testing.expectEqualSlices(usize, &.{2}, blank.order);
    try testing.expectEqual(@as(usize, 1), blank.summary.pool);
}

test "a number in a search can be a word of an agent's name" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try names_mod.parse(a, names_mod.built_in);
    // Battle 11 has no Soldier; 1041 is "Soldier 11", 1381 "Soldier 0 - Anby".
    var eleven = fixture("2026-10-22_10-00-00", 11, 100);
    eleven.agents = agentsOf(&.{1641});
    var soldier11 = fixture("2026-10-22_10-00-00", 3, 200);
    soldier11.agents = agentsOf(&.{ 1561, 1041 });
    var soldier0 = fixture("2026-10-21_10-00-00", 4, 300);
    soldier0.agents = agentsOf(&.{1381});
    const list = [_]Battle{ eleven, soldier11, soldier0 };
    try testing.expectEqualSlices(usize, &.{1}, (try show(a, &list, .{ .search = "soldier 11" }, names)).order);
    try testing.expectEqualSlices(usize, &.{2}, (try show(a, &list, .{ .search = "soldier 0 anby" }, names)).order);
    // A number alone: battle 11, and the battle with an agent whose name has the word 11.
    try testing.expectEqualSlices(usize, &.{ 1, 0 }, (try show(a, &list, .{ .search = "11" }, names)).order);
    // `B11` and `b11` are only battle numbers.
    try testing.expectEqualSlices(usize, &.{0}, (try show(a, &list, .{ .search = "B11" }, names)).order);
    try testing.expectEqualSlices(usize, &.{0}, (try show(a, &list, .{ .search = "b11" }, names)).order);
    // A part of a word isn't the word: "1" is in "Soldier 11" but isn't one of its words.
    try testing.expect(!matches(soldier11, "1", names));
    try testing.expectEqual(@as(usize, 0), (try show(a, &list, .{ .search = "1" }, names)).order.len);
}

test "Best is each day's highest score whatever is shown" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b0 = fixture("2026-10-22_10-00-00", 1, 1);
    b0.score = 700;
    var b1 = fixture("2026-10-22_12-00-00", 1, 2);
    b1.score = 700;
    var b2 = fixture("2026-10-22_12-00-00", 2, 3);
    b2.score = 300;
    var b3 = fixture("2026-10-21_12-00-00", 1, 4);
    b3.score = 100;
    const b4 = fixture("2026-10-20_12-00-00", 1, 5);
    const best = try bests(a, &.{ b0, b1, b2, b3, b4 });
    try testing.expectEqualSlices(bool, &.{ true, true, false, true, false }, best);
}

test "Best needs a score above 0" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 2026-10-22: two finished battles scoring 0 and nothing higher. 2026-10-21: 0 and 500.
    var zero1 = fixture("2026-10-22_10-00-00", 1, 1);
    zero1.result = 1;
    zero1.score = 0;
    var zero2 = fixture("2026-10-22_12-00-00", 1, 2);
    zero2.result = 2;
    zero2.score = 0;
    var zero3 = fixture("2026-10-21_10-00-00", 1, 3);
    zero3.result = 1;
    zero3.score = 0;
    var five = fixture("2026-10-21_10-00-00", 2, 4);
    five.result = 1;
    five.score = 500;
    const best = try bests(a, &.{ zero1, zero2, zero3, five });
    try testing.expectEqualSlices(bool, &.{ false, false, false, true }, best);
}

test "a session's (10) is newer than its (2)" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try names_mod.parse(a, names_mod.built_in);
    // Each started at the same time, so only the session tells them apart.
    const list = [_]Battle{
        fixture("2026-10-22_10-00-00 (2)", 1, 500),
        fixture("2026-10-22_10-00-00 (10)", 1, 500),
        fixture("2026-10-22_10-00-00", 1, 500),
    };
    try testing.expectEqualSlices(usize, &.{ 1, 0, 2 }, (try show(a, &list, .{}, names)).order);
    try testing.expectEqual(@as(?usize, 1), latest(&list));
    const t = try tree(a, &list);
    try testing.expectEqual(@as(usize, 1), t.len);
    try testing.expectEqual(@as(usize, 3), t[0].sessions.len);
    try testing.expectEqualStrings("2026-10-22_10-00-00 (10)", t[0].sessions[0].name);
    try testing.expectEqualStrings("2026-10-22_10-00-00 (2)", t[0].sessions[1].name);
    try testing.expectEqualStrings("2026-10-22_10-00-00", t[0].sessions[2].name);
}

test "the left panel's dates, sessions and battles are newest first" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const list = [_]Battle{
        fixture("2026-10-21_17-30-52", 1, 1),
        fixture("2026-10-22_14-51-59", 1, 2),
        fixture("2026-10-22_19-00-00", 2, 3),
        fixture("2026-10-22_14-51-59", 3, 4),
        fixture("2026-10-22_19-00-00", 1, 5),
    };
    const t = try tree(a, &list);
    try testing.expectEqual(@as(usize, 2), t.len);
    try testing.expectEqualStrings("2026-10-22", t[0].day);
    try testing.expectEqualStrings("2026-10-21", t[1].day);
    try testing.expectEqual(@as(usize, 2), t[0].sessions.len);
    try testing.expectEqualStrings("2026-10-22_19-00-00", t[0].sessions[0].name);
    try testing.expectEqualSlices(usize, &.{ 2, 4 }, t[0].sessions[0].battles);
    try testing.expectEqualStrings("2026-10-22_14-51-59", t[0].sessions[1].name);
    try testing.expectEqualSlices(usize, &.{ 3, 1 }, t[0].sessions[1].battles);
    try testing.expectEqualSlices(usize, &.{0}, t[1].sessions[0].battles);
    try testing.expectEqual(@as(usize, 0), (try tree(a, &.{})).len);
}

test "the latest battle is the one that started last" {
    const list = [_]Battle{ fixture("a", 1, 100), fixture("b", 1, 300), fixture("c", 1, 200) };
    try testing.expectEqual(@as(?usize, 1), latest(&list));
    try testing.expectEqual(@as(?usize, null), latest(&.{}));
}

test "the sort and Show only labels" {
    try testing.expectEqualStrings("Most recent first", Sort.recent.label());
    try testing.expectEqualStrings("Battle number", Sort.number.label());
    try testing.expectEqualStrings("Score", Sort.score.label());
    try testing.expectEqualStrings("Total damage", Sort.damage.label());
    try testing.expectEqualStrings("Dummy runs", Only.dummy.label());
    try testing.expectEqualStrings("Completed runs", Only.completed.label());
}

test "a name names.json doesn't have still finds by number" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try names_mod.parse(a, names_mod.built_in);
    var b = fixture("2026-10-22_10-00-00", 1, 1);
    b.agents = agentsOf(&.{1999});
    try testing.expect(matches(b, "1", names));
    try testing.expect(!matches(b, "phoe", names));
    try testing.expect(!matches(b, "1999", names));
}
