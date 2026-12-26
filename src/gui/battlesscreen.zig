//! The Battles screen's engine side (gui-design spec 14): `battles.list` reads every battle in
//! data\logs and answers with the dates, the picked date's cards, the summary and the words, so the
//! page only draws what it's given. No window code, and nothing here writes to data\logs.

const std = @import("std");
const battlecard = @import("battlecard.zig");
const battlelist = @import("../battlelist.zig");
const battlelogs = @import("../battlelogs.zig");
const battlereport = @import("../battlereport.zig");
const battles = @import("../battles.zig");
const catalog = @import("../catalog.zig");
const sourcetable = @import("../sourcetable.zig");
const gameinfo = @import("../gameinfo.zig");
const layout_mod = @import("../layout.zig");
const log = @import("../log.zig");
const logs_mod = @import("../logs.zig");
const names_mod = @import("../names.zig");
const setup = @import("../setup.zig");
const state_mod = @import("../state.zig");
const words = @import("../words.zig");
const net = @import("../net.zig");
const menu = @import("menu.zig");
const settingsfile = @import("settingsfile.zig");
const taskstate = @import("taskstate.zig");
const worker = @import("worker.zig");

const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

const not_set_up_text = "ZZZPSTools isn't set up yet.";
const upstream_text = "Upstream remielle doesn't save battles; Battle-stats does. You can switch servers in Setup.";
const no_battles_text = "No battles yet. They appear here when a battle ends while the servers run.";
const no_match_text = "No battles match.";
const no_layout_text = "This build's battle reports can't be read, so scores and shares aren't shown.";

// ---- the dates ----

/// Days since 1970-01-01 of a proleptic Gregorian date.
fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp = @mod(month + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

const Civil = struct { year: i64, month: i64, day: i64 };

fn civilFromDays(days: i64) Civil {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const day = doy - @divFloor(153 * mp + 2, 5) + 1;
    const month = if (mp < 10) mp + 3 else mp - 9;
    return .{ .year = yoe + era * 400 + @as(i64, if (month <= 2) 1 else 0), .month = month, .day = day };
}

/// "Today, 2 Nov", "Yesterday, 1 Nov", "29 Oct", "29 Oct 2025". `day` is "YYYY-MM-DD"; anything
/// else is returned as it is.
pub fn dayLabel(allocator: std.mem.Allocator, day: []const u8, today: log.Time) ![]const u8 {
    const shape = day.len == 10 and day[4] == '-' and day[7] == '-';
    const year = if (shape) std.fmt.parseInt(u16, day[0..4], 10) catch null else null;
    const month = if (shape) std.fmt.parseInt(u8, day[5..7], 10) catch null else null;
    const of_month = if (shape) std.fmt.parseInt(u8, day[8..10], 10) catch null else null;
    if (year == null or month == null or of_month == null or month.? < 1 or month.? > 12 or of_month.? < 1 or of_month.? > 31) {
        return allocator.dupe(u8, day);
    }
    const name = months[month.? - 1];
    const picked = daysFromCivil(year.?, month.?, of_month.?);
    const now = daysFromCivil(today.year, today.month, today.day);
    if (picked == now) return std.fmt.allocPrint(allocator, "Today, {d} {s}", .{ of_month.?, name });
    if (picked == now - 1) return std.fmt.allocPrint(allocator, "Yesterday, {d} {s}", .{ of_month.?, name });
    if (year.? == today.year) return std.fmt.allocPrint(allocator, "{d} {s}", .{ of_month.?, name });
    return std.fmt.allocPrint(allocator, "{d} {s} {d}", .{ of_month.?, name, year.? });
}

/// "Session from 21:02" for "2026-11-02_21-02-11" (and "… (2)"); "Session <name>" otherwise.
pub fn sessionLabel(allocator: std.mem.Allocator, session: []const u8) ![]const u8 {
    if (battlelogs.isSessionName(session)) {
        return std.fmt.allocPrint(allocator, "Session from {s}:{s}", .{ session[11..13], session[14..16] });
    }
    return std.fmt.allocPrint(allocator, "Session {s}", .{session});
}

// ---- opening and dragging ----

fn plainName(name: []const u8) bool {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    return std.mem.indexOfAny(u8, name, "\\/:") == null;
}

/// The battle folder `<root>\data\logs\<session>\<folder>`. error.NoSuchBattle unless both names
/// are one plain folder name each (not empty, `.` or `..`; no `\`, `/` or `:`) and the folder
/// is there. Args: {"session","folder"}; other shapes error.NotUnderstood.
pub fn folderOf(allocator: std.mem.Allocator, io: std.Io, layout: layout_mod.Layout, args: std.json.Value) ![]const u8 {
    if (args != .object or args.object.count() != 2) return error.NotUnderstood;
    const session = args.object.get("session") orelse return error.NotUnderstood;
    const folder = args.object.get("folder") orelse return error.NotUnderstood;
    if (session != .string or folder != .string) return error.NotUnderstood;
    if (!plainName(session.string) or !plainName(folder.string)) return error.NoSuchBattle;
    const path = try std.fs.path.join(allocator, &.{ try logs_mod.activeRoot(allocator, io, layout), session.string, folder.string });
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
        error.Canceled => return err,
        else => return error.NoSuchBattle,
    };
    if (stat.kind != .directory) return error.NoSuchBattle;
    return path;
}

// ---- the look ----

const Option = struct { value: []const u8, label: []const u8 };
const ViewOut = struct { day: ?[]const u8, search: []const u8, sort: []const u8, dummy: bool, completed: bool };
const Row = struct { key: []const u8, number: []const u8, best: bool, score: ?[]const u8, unfinished: bool, shown: bool, line: []const u8 };
const SessionOut = struct { label: []const u8, battles: []const Row };
const DayOut = struct { day: []const u8, label: []const u8, count: usize, sessions: []const SessionOut };
const Problem = struct { text: []const u8, reason: []const u8 };

const Reply = struct {
    set_up: bool = false,
    upstream: bool = false,
    view: ViewOut,
    sorts: []const Option,
    only: []const Option,
    days: []const DayOut = &.{},
    cards: []const battlecard.Card = &.{},
    summary: []const []const u8 = &.{},
    empty: ?[]const u8 = null,
    note: ?[]const u8 = null,
    problem: ?Problem = null,
};

const Args = struct {
    day: ?[]const u8 = null,
    search: []const u8 = "",
    sort: battlelist.Sort = .recent,
    dummy: bool = false,
    completed: bool = false,
};

fn parseArgs(args: std.json.Value) !Args {
    var out: Args = .{};
    const object = switch (args) {
        .null => return out,
        .object => |o| o,
        else => return error.NotUnderstood,
    };
    var it = object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "day")) {
            out.day = switch (value) {
                .null => null,
                .string => |s| s,
                else => return error.NotUnderstood,
            };
        } else if (std.mem.eql(u8, key, "search")) {
            if (value != .string) return error.NotUnderstood;
            out.search = value.string;
        } else if (std.mem.eql(u8, key, "sort")) {
            if (value != .string) return error.NotUnderstood;
            out.sort = std.meta.stringToEnum(battlelist.Sort, value.string) orelse return error.NotUnderstood;
        } else if (std.mem.eql(u8, key, "dummy")) {
            if (value != .bool) return error.NotUnderstood;
            out.dummy = value.bool;
        } else if (std.mem.eql(u8, key, "completed")) {
            if (value != .bool) return error.NotUnderstood;
            out.completed = value.bool;
        } else return error.NotUnderstood;
    }
    return out;
}

/// Each picture is looked up once per look.
pub const PictureCache = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    root: std.Io.Dir,
    found: std.AutoHashMapUnmanaged(Key, ?[]const u8) = .empty,

    const Key = struct { kind: gameinfo.Kind, id: u32 };

    pub fn pictures(self: *PictureCache) battlecard.Pictures {
        return .{ .context = self, .find = find };
    }

    fn find(context: *anyopaque, kind: gameinfo.Kind, id: u32) ?[]const u8 {
        const self: *PictureCache = @ptrCast(@alignCast(context));
        const entry = self.found.getOrPut(self.allocator, .{ .kind = kind, .id = id }) catch return null;
        if (!entry.found_existing) entry.value_ptr.* = self.lookup(kind, id);
        return entry.value_ptr.*;
    }

    fn lookup(self: *PictureCache, kind: gameinfo.Kind, id: u32) ?[]const u8 {
        const key = std.fmt.allocPrint(self.allocator, "{d}", .{id}) catch return null;
        const name = (gameinfo.picture(self.allocator, self.io, self.root, kind, key) catch return null) orelse return null;
        return std.fmt.allocPrint(self.allocator, "/images/{s}", .{name}) catch null;
    }
};

/// Every battle in data\logs, read as Battles reads them, and what their cards' words come from.
pub const Found = struct {
    all: []battles.Battle,
    /// The build's report layout couldn't be read, so every report reads as missing.
    no_layout: bool,
    /// The names, the game's facts, the pictures (each looked up once) and the system's local time.
    words: battlecard.Words,
};

/// The combat logs read since the window opened, for Battles and Play.
var kept_logs: battles.KeptLogs = .init(std.heap.smp_allocator);

/// What reading data\logs gave: none there yet, a folder that couldn't be read, or the battles.
pub const Read = union(enum) { no_logs, problem: anyerror, found: Found };

/// Reads every battle under the ZZZPSTools folder `root` for `selection`'s build: its names, the
/// game's facts and pictures, and the report layout from its server source. Battles and Play both
/// read them this way. A data\logs that can't be read is `.problem`; anything else that fails is
/// returned. `root` must stay open while the words' pictures are looked up.
pub fn readEvery(look: worker.Look, root: std.Io.Dir, selection: catalog.Entry) !Read {
    const a = look.allocator;
    const names = try names_mod.saved(a, look.io, root);
    const info = try gameinfo.load(a, look.io, root);
    const fields = if (look.layout.serverCode(a, look.io, selection)) |source|
        battlereport.loadFields(a, look.io, source, battlereport.fieldsPathFor(a, selection), names.report())
    else |err| return err;

    var logs = root.openDir(look.io, try layout_mod.Layout.battleRelative(a, selection), .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return .no_logs,
        error.Canceled => return err,
        else => return .{ .problem = err },
    };
    defer logs.close(look.io);
    const all = battles.readAll(a, std.heap.smp_allocator, look.io, logs, .{ .fields = fields, .kept = &kept_logs }) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        else => return .{ .problem = err },
    };
    // Without the build's report layout every report reads as unreadable; one line says so, not
    // every card.
    if (fields == null) {
        for (all) |*battle| battle.report = .missing;
    }
    const cache = try a.create(PictureCache);
    cache.* = .{ .allocator = a, .io = look.io, .root = root };
    return .{ .found = .{
        .all = all,
        .no_layout = fields == null,
        .words = .{ .names = names, .info = info, .pictures = cache.pictures(), .system = look.system },
    } };
}

/// "Can't read the battles in data\logs." (or `data\battlestats`, by the server's battle folder).
fn cantReadText(a: std.mem.Allocator, selection: catalog.Entry) ![]const u8 {
    return std.fmt.allocPrint(a, "Can't read the battles in data\\{s}.", .{sourcetable.of(selection.source).battle_folder});
}

fn problemOf(a: std.mem.Allocator, selection: catalog.Entry, err: anyerror, failure: ?*const net.Failure) !Problem {
    const reason = try words.reasonText(a, err, failure) orelse try std.fmt.allocPrint(a, "Something unexpected went wrong. If it keeps happening, report it with this code: {s}", .{@errorName(err)});
    return .{ .text = try cantReadText(a, selection), .reason = reason };
}

fn optionsOf(a: std.mem.Allocator, comptime T: type) ![]const Option {
    const values = std.enums.values(T);
    const out = try a.alloc(Option, values.len);
    for (values, out) |v, *o| o.* = .{ .value = @tagName(v), .label = v.label() };
    return out;
}

/// `shown`: whether the view (its search and Show only) would show this battle.
fn rowOf(a: std.mem.Allocator, battle: battles.Battle, best: bool, shown: bool, names: names_mod.Names) !Row {
    var buffer: [32]u8 = undefined;
    var line: std.ArrayList(u8) = .empty;
    if (battlecard.seconds(battle)) |s| try line.appendSlice(a, battlecard.clock(&buffer, s));
    if (battle.agents.len > 0) {
        if (line.items.len > 0) try line.appendSlice(a, " · ");
        for (battle.agents, 0..) |agent, i| {
            var code_buffer: [10]u8 = undefined;
            if (i > 0) try line.append(a, '-');
            try line.appendSlice(a, names.code(&code_buffer, agent.id));
        }
    }
    return .{
        .key = try std.fmt.allocPrint(a, "{s}/{s}", .{ battle.session, battle.folder }),
        .number = try std.fmt.allocPrint(a, "B{d:0>2}", .{battle.number}),
        .best = best,
        .score = if (battlelist.shownScore(battle)) |s| try a.dupe(u8, taskstate.grouped(&buffer, s)) else null,
        .unfinished = battlelist.isUnfinished(battle),
        .shown = shown,
        .line = line.items,
    };
}

fn grouped(a: std.mem.Allocator, prefix: []const u8, n: ?u64) ![]const u8 {
    var buffer: [32]u8 = undefined;
    return std.fmt.allocPrint(a, "{s}{s}", .{ prefix, if (n) |v| taskstate.grouped(&buffer, v) else "—" });
}

/// The `battles.list` look. Args: {"day"?: "2026-11-02" | null, "search"?: "", "sort"?: "recent",
/// "dummy"?: false, "completed"?: false}; anything missing takes its default, and a day with no
/// battles (or none given) takes the newest. Bad shapes: error.NotUnderstood.
pub fn list(look: worker.Look, args: std.json.Value) ![]const u8 {
    const a = look.allocator;
    const want = try parseArgs(args);
    var reply: Reply = .{
        .view = .{ .day = null, .search = want.search, .sort = @tagName(want.sort), .dummy = want.dummy, .completed = want.completed },
        .sorts = try optionsOf(a, battlelist.Sort),
        .only = try optionsOf(a, battlelist.Only),
    };
    const stringify = struct {
        fn json(allocator: std.mem.Allocator, r: Reply) ![]const u8 {
            return std.json.Stringify.valueAlloc(allocator, r, .{});
        }
    }.json;

    var root = try std.Io.Dir.cwd().openDir(look.io, look.layout.root, .{});
    defer root.close(look.io);
    const current = state_mod.load(a, look.io, root) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => state_mod.State{},
    };
    const active = current.active orelse {
        reply.empty = not_set_up_text;
        return stringify(a, reply);
    };
    reply.set_up = true;
    if (!sourcetable.of(active.selection.source).battle_logs) {
        reply.upstream = true;
        reply.empty = upstream_text;
        return stringify(a, reply);
    }

    const read = switch (try readEvery(look, root, active.selection)) {
        .no_logs => {
            reply.empty = no_battles_text;
            return stringify(a, reply);
        },
        .problem => |err| {
            reply.problem = try problemOf(a, active.selection, err, look.net.lastFailure());
            return stringify(a, reply);
        },
        .found => |found| found,
    };
    const all = read.all;
    const names = read.words.names;
    if (all.len == 0) {
        reply.empty = no_battles_text;
        return stringify(a, reply);
    }
    if (read.no_layout) reply.note = no_layout_text;

    const best = try battlelist.bests(a, all);
    const tree = try battlelist.tree(a, all);
    var picked = tree[0].day;
    if (want.day) |d| for (tree) |entry| {
        if (std.mem.eql(u8, entry.day, d)) picked = entry.day;
    };
    reply.view.day = picked;

    // Each date's battles as the view would show them, so the left panel can say which ones a
    // click would find: the picked date's are the cards, the others are asked the same way.
    const view_of: battlelist.View = .{ .day = picked, .search = want.search, .sort = want.sort, .dummy = want.dummy, .completed = want.completed };
    const visible = try a.alloc(bool, all.len);
    @memset(visible, false);
    var shown: battlelist.Shown = undefined;
    for (tree) |entry| {
        var one = view_of;
        one.day = entry.day;
        const of_day = try battlelist.show(a, all, one, names);
        for (of_day.order) |i| visible[i] = true;
        if (std.mem.eql(u8, entry.day, picked)) shown = of_day;
    }

    const today = look.system.localTime(look.now);
    const days = try a.alloc(DayOut, tree.len);
    for (tree, days) |entry, *out| {
        const sessions = try a.alloc(SessionOut, entry.sessions.len);
        var count: usize = 0;
        for (entry.sessions, sessions) |session, *s| {
            const rows = try a.alloc(Row, session.battles.len);
            for (session.battles, rows) |i, *row| row.* = try rowOf(a, all[i], best[i], visible[i], names);
            count += rows.len;
            s.* = .{ .label = try sessionLabel(a, session.name), .battles = rows };
        }
        out.* = .{ .day = entry.day, .label = try dayLabel(a, entry.day, today), .count = count, .sessions = sessions };
    }
    reply.days = days;

    const cards = try a.alloc(battlecard.Card, shown.order.len);
    for (shown.order, cards) |i, *c| c.* = try battlecard.card(a, all[i], best[i], read.words);
    reply.cards = cards;

    const summary = shown.summary;
    const first = if (summary.shown == summary.pool)
        try std.fmt.allocPrint(a, "{d} {s}", .{ summary.shown, if (summary.shown == 1) "battle" else "battles" })
    else
        try std.fmt.allocPrint(a, "{d} of {d} battles", .{ summary.shown, summary.pool });
    reply.summary = &.{ first, try grouped(a, "Best score: ", summary.best_score), try grouped(a, "Best damage: ", summary.best_damage) };
    if (cards.len == 0) reply.empty = no_match_text;
    return stringify(a, reply);
}

// ---- tests ----

const World = setup.World;
const testing = std.testing;
const changes_mod = @import("changes.zig");

fn lookAt(world: *World) worker.Look {
    return .{
        .allocator = world.allocator,
        .io = testing.io,
        .layout = .{ .root = world.root },
        .system = world.system.system(),
        .settings = settingsfile.Settings{},
        .servers = menu.Servers.stopped,
        .task_label = null,
        .version = "0.1.0",
        .net = world.fake.net(),
        .now = world.now,
        .newer_release = null,
        .changes = &changes_mod.idle_for_tests,
    };
}

fn parsed(a: std.mem.Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
}

fn get(v: std.json.Value, name: []const u8) std.json.Value {
    return v.object.get(name).?;
}

/// A World set up on Battle-stats, "today" 2 Nov 2026 local, with the sample server source's
/// report layout when `with_fields`.
fn installed(a: std.mem.Allocator, with_fields: bool) !*World {
    const world = try World.init(a);
    _ = try world.installed();
    world.now = 1793620800;
    if (with_fields) {
        const current = try world.state();
        const source = try (layout_mod.Layout{ .root = world.root }).serverSource(a, testing.io, current.active.?.selection);
        const path = try std.fs.path.join(a, &.{ source, "rmpb", "src", "pb.main.desc.zig" });
        try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = battlereport.sample_desc });
    }
    return world;
}

fn sessionIn(world: *World, a: std.mem.Allocator, name: []const u8) !std.Io.Dir {
    return world.tmp.dir.createDirPathOpen(testing.io, try std.fmt.allocPrint(a, "ZZZPSTools/data/logs/{s}", .{name}), .{});
}

/// Two sessions on two dates: 2 Nov holds B01 (full, with the combat log) and B02 (unfinished);
/// 1 Nov holds one B01.
fn fixture(world: *World, a: std.mem.Allocator) !void {
    var s1 = try sessionIn(world, a, "2026-11-02_21-02-11");
    defer s1.close(testing.io);
    try battles.battleIn(s1, "B01 test", .{ .number = 1, .report = try battlereport.sampleReportOf(a, .{ .time = 183 }), .loadout = battles.team_loadout, .log = battles.team_log, .start = battles.start_text });
    try battles.battleIn(s1, "B02 test", .{ .number = 2, .report = try battlereport.sampleReportOf(a, .{ .result = 3, .score = 1000, .time = null }) });
    var s2 = try sessionIn(world, a, "2026-11-01_20-00-00");
    defer s2.close(testing.io);
    try battles.battleIn(s2, "B01 older", .{ .number = 1, .report = try battlereport.sampleReportOf(a, .{ .score = 1500, .time = 100 }) });
}

fn titles(a: std.mem.Allocator, got: std.json.Value) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (get(got, "cards").array.items) |c| {
        try out.appendSlice(a, get(c, "title").string);
        try out.append(a, ';');
    }
    return out.items;
}

test "the dates read in local time, with the year only when it isn't this one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const today: log.Time = .{ .year = 2026, .month = 11, .day = 2, .hour = 8 };
    try testing.expectEqualStrings("Today, 2 Nov", try dayLabel(a, "2026-11-02", today));
    try testing.expectEqualStrings("Yesterday, 1 Nov", try dayLabel(a, "2026-11-01", today));
    try testing.expectEqualStrings("29 Oct", try dayLabel(a, "2026-10-29", today));
    try testing.expectEqualStrings("29 Oct 2025", try dayLabel(a, "2025-10-29", today));
    try testing.expectEqualStrings("nonsense", try dayLabel(a, "nonsense", today));
    const new_year: log.Time = .{ .year = 2027, .month = 1, .day = 1 };
    try testing.expectEqualStrings("Yesterday, 31 Dec", try dayLabel(a, "2026-12-31", new_year));
    try testing.expectEqualStrings("Session from 21:02", try sessionLabel(a, "2026-11-02_21-02-11"));
    try testing.expectEqualStrings("Session from 21:02", try sessionLabel(a, "2026-11-02_21-02-11 (2)"));
    try testing.expectEqualStrings("Session odd", try sessionLabel(a, "odd"));
}

test "Battles lists every date and shows the picked date's battles" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try installed(a, true);
    defer world.deinit();
    try fixture(world, a);

    const got = try parsed(a, try list(lookAt(world), .null));
    try testing.expect(get(got, "set_up").bool);
    try testing.expect(!get(got, "upstream").bool);
    try testing.expectEqualStrings("2026-11-02", get(get(got, "view"), "day").string);
    try testing.expectEqualStrings("recent", get(get(got, "view"), "sort").string);
    const days = get(got, "days").array.items;
    try testing.expectEqual(@as(usize, 2), days.len);
    try testing.expectEqualStrings("Today, 2 Nov", get(days[0], "label").string);
    try testing.expectEqual(@as(i64, 2), get(days[0], "count").integer);
    try testing.expectEqualStrings("Yesterday, 1 Nov", get(days[1], "label").string);
    const sessions = get(days[0], "sessions").array.items;
    try testing.expectEqualStrings("Session from 21:02", get(sessions[0], "label").string);
    const rows = get(sessions[0], "battles").array.items;
    try testing.expectEqualStrings("B02", get(rows[0], "number").string);
    try testing.expect(get(rows[0], "unfinished").bool);
    try testing.expect(get(rows[0], "shown").bool);
    try testing.expect(get(rows[0], "score") == .null);
    try testing.expect(!get(rows[0], "best").bool);
    try testing.expectEqualStrings("B01", get(rows[1], "number").string);
    try testing.expect(get(rows[1], "best").bool);
    try testing.expectEqualStrings("2,887", get(rows[1], "score").string);
    try testing.expect(std.mem.startsWith(u8, get(rows[1], "line").string, "3:03 · "));
    try testing.expect(std.mem.indexOfScalar(u8, get(rows[1], "line").string, '-') != null);

    try testing.expectEqualStrings("Battle 2;Battle 1;", try titles(a, got));
    try testing.expect(get(get(got, "cards").array.items[1], "best").bool);
    const summary = get(got, "summary").array.items;
    try testing.expectEqualStrings("2 battles", summary[0].string);
    try testing.expectEqualStrings("Best score: 2,887", summary[1].string);
    try testing.expect(std.mem.startsWith(u8, summary[2].string, "Best damage: "));
    try testing.expect(get(got, "empty") == .null);
    try testing.expect(get(got, "note") == .null);

    const older = try parsed(a, try list(lookAt(world), try parsed(a, "{\"day\":\"2026-11-01\"}")));
    try testing.expectEqualStrings("2026-11-01", get(get(older, "view"), "day").string);
    try testing.expectEqualStrings("1 battle", get(older, "summary").array.items[0].string);
    // A day with no battles takes the newest.
    const none = try parsed(a, try list(lookAt(world), try parsed(a, "{\"day\":\"2020-01-01\"}")));
    try testing.expectEqualStrings("2026-11-02", get(get(none, "view"), "day").string);
}

test "Battles lists the active server's battles" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try installed(a, true);
    defer world.deinit();
    try fixture(world, a);
    // A Kaysanrooms battle in data\battlestats, on its own date.
    var kays = try world.tmp.dir.createDirPathOpen(testing.io, "ZZZPSTools/data/battlestats/2026-10-30_10-00-00", .{});
    defer kays.close(testing.io);
    try battles.battleIn(kays, "B01 kays", .{ .number = 1, .report = try battlereport.sampleReportOf(a, .{ .score = 2000, .time = 90 }) });

    // Battle-stats: the first two dates only.
    const own = try parsed(a, try list(lookAt(world), .null));
    try testing.expectEqualStrings("2026-11-02", get(get(own, "view"), "day").string);
    try testing.expectEqual(@as(usize, 2), get(own, "days").array.items.len);

    // Kaysanrooms: only the second.
    var current = try world.state();
    current.active.?.selection = @import("../testing.zig").kaysanEntry(.kaysanrooms);
    var root = try std.Io.Dir.cwd().openDir(testing.io, world.root, .{});
    defer root.close(testing.io);
    try state_mod.save(testing.io, root, current);
    const got = try parsed(a, try list(lookAt(world), .null));
    try testing.expect(!get(got, "upstream").bool);
    try testing.expectEqualStrings("2026-10-30", get(get(got, "view"), "day").string);
    try testing.expectEqual(@as(usize, 1), get(got, "days").array.items.len);
    try testing.expectEqualStrings("Battle 1;", try titles(a, got));
}

test "the view's sort, Show only and search come from the engine's rules" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try installed(a, true);
    defer world.deinit();
    try fixture(world, a);

    const by_score = try parsed(a, try list(lookAt(world), try parsed(a, "{\"sort\":\"score\"}")));
    try testing.expectEqualStrings("Battle 1;Battle 2;", try titles(a, by_score));
    try testing.expectEqualStrings("score", get(get(by_score, "view"), "sort").string);
    const completed = try parsed(a, try list(lookAt(world), try parsed(a, "{\"completed\":true}")));
    try testing.expectEqualStrings("1 of 2 battles", get(completed, "summary").array.items[0].string);
    try testing.expect(get(get(completed, "view"), "completed").bool);
    const searched = try parsed(a, try list(lookAt(world), try parsed(a, "{\"search\":\"B01\"}")));
    try testing.expectEqualStrings("Battle 1;Battle 1;", try titles(a, searched));
    try testing.expectEqualStrings("2 battles", get(searched, "summary").array.items[0].string);
    // The left panel lists every battle; `shown` says whether the view would show it.
    const searched_days = get(searched, "days").array.items;
    const searched_rows = get(get(searched_days[0], "sessions").array.items[0], "battles").array.items;
    try testing.expectEqualStrings("B02", get(searched_rows[0], "number").string);
    try testing.expect(!get(searched_rows[0], "shown").bool);
    try testing.expect(get(searched_rows[1], "shown").bool);
    try testing.expect(get(get(get(searched_days[1], "sessions").array.items[0], "battles").array.items[0], "shown").bool);
    const completed_rows = get(get(get(completed, "days").array.items[0], "sessions").array.items[0], "battles").array.items;
    try testing.expect(!get(completed_rows[0], "shown").bool);
    try testing.expect(get(completed_rows[1], "shown").bool);
    // The older date's battle is 100 s, so Show only Completed hides it too.
    try testing.expect(!get(get(get(get(completed, "days").array.items[1], "sessions").array.items[0], "battles").array.items[0], "shown").bool);
    try testing.expectError(error.NotUnderstood, list(lookAt(world), try parsed(a, "{\"sort\":\"loudest\"}")));
    try testing.expectError(error.NotUnderstood, list(lookAt(world), try parsed(a, "[1]")));
    try testing.expectError(error.NotUnderstood, list(lookAt(world), try parsed(a, "{\"dummy\":\"yes\"}")));
    const sorts = get(searched, "sorts").array.items;
    try testing.expectEqualStrings("recent", get(sorts[0], "value").string);
    try testing.expectEqualStrings("Most recent first", get(sorts[0], "label").string);
    try testing.expectEqualStrings("Dummy runs", get(get(searched, "only").array.items[0], "label").string);
}

test "a half-filed battle still shows" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try installed(a, true);
    defer world.deinit();
    var s = try sessionIn(world, a, "2026-11-02_21-02-11");
    defer s.close(testing.io);
    try battles.battleIn(s, "L only", .{ .number = 1, .loadout = battles.team_loadout });
    try battles.battleIn(s, "R only", .{ .number = 2, .report = try battlereport.sampleReport(a) });
    const got = try parsed(a, try list(lookAt(world), .null));
    try testing.expectEqual(@as(usize, 2), get(got, "cards").array.items.len);
    try testing.expect(get(got, "problem") == .null);
}

test "nothing to show is said in words" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const fresh = try World.init(a);
    defer fresh.deinit();
    const unset = try parsed(a, try list(lookAt(fresh), .null));
    try testing.expect(!get(unset, "set_up").bool);
    try testing.expectEqualStrings("ZZZPSTools isn't set up yet.", get(unset, "empty").string);

    const up = try installed(a, true);
    defer up.deinit();
    var current = try up.state();
    current.active.?.selection.source = .remielle;
    var root = try std.Io.Dir.cwd().openDir(testing.io, up.root, .{});
    defer root.close(testing.io);
    try state_mod.save(testing.io, root, current);
    const upstream = try parsed(a, try list(lookAt(up), .null));
    try testing.expect(get(upstream, "upstream").bool);
    try testing.expectEqualStrings("Upstream remielle doesn't save battles; Battle-stats does. You can switch servers in Setup.", get(upstream, "empty").string);

    const bare = try installed(a, true);
    defer bare.deinit();
    const none = try parsed(a, try list(lookAt(bare), .null));
    try testing.expectEqualStrings("No battles yet. They appear here when a battle ends while the servers run.", get(none, "empty").string);
    try testing.expectEqual(@as(usize, 0), get(none, "days").array.items.len);
    try testing.expect(get(get(none, "view"), "day") == .null);

    try fixture(bare, a);
    const nothing = try parsed(a, try list(lookAt(bare), try parsed(a, "{\"search\":\"zzz\"}")));
    try testing.expectEqualStrings("No battles match.", get(nothing, "empty").string);
    try testing.expectEqual(@as(usize, 0), get(nothing, "cards").array.items.len);
}

test "without the build's report layout the battles still show, and one line says why" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try installed(a, false);
    defer world.deinit();
    try fixture(world, a);
    const got = try parsed(a, try list(lookAt(world), .null));
    try testing.expectEqualStrings("This build's battle reports can't be read, so scores and shares aren't shown.", get(got, "note").string);
    try testing.expectEqual(@as(usize, 2), get(got, "cards").array.items.len);
    for (get(got, "cards").array.items) |c| {
        try testing.expect(get(c, "score") == .null);
        for (get(c, "notes").array.items) |n| try testing.expect(std.mem.indexOf(u8, n.string, "report couldn't") == null);
    }
}

test "only a battle folder in data logs can be opened or dragged" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try installed(a, true);
    defer world.deinit();
    try fixture(world, a);
    const layout: layout_mod.Layout = .{ .root = world.root };
    const io = testing.io;

    const path = try folderOf(a, io, layout, try parsed(a, "{\"session\":\"2026-11-02_21-02-11\",\"folder\":\"B01 test\"}"));
    try testing.expect(std.mem.startsWith(u8, path, world.root));
    try testing.expect(std.mem.endsWith(u8, path, "B01 test"));
    try testing.expect(std.mem.indexOf(u8, path, "2026-11-02_21-02-11") != null);
    const bad = [_][]const u8{
        "{\"session\":\"..\",\"folder\":\"B01 test\"}",
        "{\"session\":\"2026-11-02_21-02-11\",\"folder\":\"..\"}",
        "{\"session\":\"2026-11-02_21-02-11\",\"folder\":\".\"}",
        "{\"session\":\"a\\\\b\",\"folder\":\"c\"}",
        "{\"session\":\"a/b\",\"folder\":\"c\"}",
        "{\"session\":\"C:x\",\"folder\":\"c\"}",
        "{\"session\":\"\",\"folder\":\"B01 test\"}",
        "{\"session\":\"2026-11-02_21-02-11\",\"folder\":\"\"}",
        "{\"session\":\"2026-11-02_21-02-11\",\"folder\":\"B09 gone\"}",
    };
    for (bad) |text| try testing.expectError(error.NoSuchBattle, folderOf(a, io, layout, try parsed(a, text)));
    try testing.expectError(error.NotUnderstood, folderOf(a, io, layout, try parsed(a, "{\"session\":1,\"folder\":\"x\"}")));
    try testing.expectError(error.NotUnderstood, folderOf(a, io, layout, .null));
}

test "a battle just after midnight UTC is still today's by local time" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try installed(a, true);
    defer world.deinit();
    try fixture(world, a);
    // 2026-11-03 02:00 UTC is 2 Nov 22:00 local (the fake system is 4 hours behind UTC).
    world.now = 1793671200;
    const got = try parsed(a, try list(lookAt(world), .null));
    const days = get(got, "days").array.items;
    try testing.expectEqualStrings("Today, 2 Nov", get(days[0], "label").string);
    try testing.expectEqualStrings("Yesterday, 1 Nov", get(days[1], "label").string);
}

test "the can't-read words name the server's battle folder" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var plain = @import("../testing.zig").kaysanEntry(.kaysanrooms);
    plain.source = .battlestats;
    try testing.expectEqualStrings("Can't read the battles in data\\logs.", try cantReadText(a, plain));
    try testing.expectEqualStrings("Can't read the battles in data\\battlestats.", try cantReadText(a, @import("../testing.zig").kaysanEntry(.kaysanrooms)));
    try testing.expectEqualStrings("Can't read the battles in data\\battlestats.", try cantReadText(a, @import("../testing.zig").kaysanEntry(.kaysanrooms_no_voices)));
}

test "a data logs that can't be read as a folder is a problem, not a failure" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try installed(a, true);
    defer world.deinit();
    try world.tmp.dir.createDirPath(testing.io, "ZZZPSTools/data");
    try world.tmp.dir.writeFile(testing.io, .{ .sub_path = "ZZZPSTools/data/logs", .data = "not a folder" });
    const got = try parsed(a, try list(lookAt(world), .null));
    const problem = get(got, "problem");
    try testing.expectEqualStrings("Can't read the battles in data\\logs.", get(problem, "text").string);
    try testing.expect(get(problem, "reason").string.len > 0);
    try testing.expectEqual(@as(usize, 0), get(got, "cards").array.items.len);
}
