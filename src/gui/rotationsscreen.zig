//! The Shiyu Defense / Deadly Assault screen's engine side (gui-design spec 8): `rotations.view` gives
//! a tab's rotations with their search and Show, what each entry holds now, and what's inside the rows
//! that are open, and Use sends one `mod-hadal-entrance` through the Change lane. No window code, and
//! the view writes nothing.

const std = @import("std");
const ctl = @import("../ctl.zig");
const gameinfo = @import("../gameinfo.zig");
const items = @import("../items.zig");
const log_mod = @import("../log.zig");
const rotations = @import("../rotations.zig");
const servers = @import("../servers.zig");
const sourcetable = @import("../sourcetable.zig");
const system_mod = @import("../system.zig");
const win = @import("../win.zig");
const battlecard = @import("battlecard.zig");
const changeparts = @import("changeparts.zig");
const changes = @import("changes.zig");
const rotationcard = @import("rotationcard.zig");
const worker = @import("worker.zig");

// ---- the words (Appendix A) ----

const Tab = struct { kind: gameinfo.RotationKind, label: []const u8, search: Search, none_found: []const u8 };
const tabs = [_]Tab{
    .{ .kind = .deadly_assault, .label = "Deadly Assault", .search = .{ .label = "Search for a boss", .hint = "Boss name" }, .none_found = "No rotation here has that boss." },
    .{ .kind = .shiyu, .label = "Shiyu Defense", .search = .{ .label = "Search for an enemy", .hint = "Enemy name" }, .none_found = "No rotation here has that enemy." },
};
const status_chips = [_]changeparts.Chip{
    .{ .value = "all", .label = "All", .icon = null },
    .{ .value = "active", .label = "Active", .icon = null },
    .{ .value = "soon", .label = "Upcoming", .icon = null },
    .{ .value = "done", .label = "Ended", .icon = null },
};
const no_match_text = "No rotation here matches.";
const no_table_text = "This build's rotations couldn't be read. You can still use one by its ID.";

const none_set = "\u{2014}";
const saved_note = "What the server has saved, with what you've changed here since it started.";
const not_saved_note = "The server saves these when it stops cleanly, so they show after the first clean stop.";
const unreadable_note = "The server's saved rotations couldn't be read, so only what you change here shows.";
const left_over_text = "This build doesn't have this ID. It's left over from an older build, so the game may show nothing for this entry. Use another rotation for it.";
const copy_text = "The server's own ID for it is {d}.";
const by_id_note = "For one that isn't listed. The server says if it won't take it.";

const server_names_note = "No details for this one yet, so these names come from the server.";
const no_details_note = "No details for this one yet.";
const absent_text = "Not in this game version";
const absent_note = "The server doesn't have this rotation, so you can look at it but not use it.";
const use_note_later = "This is for everyone on the server. It isn't in the game until you log out and in again, and Kick does the logging out. The server keeps it when it stops cleanly: with Stop servers, or when you close the game or this window. It's lost if the servers crash.";
const use_note_live = "This is for everyone on the server. It shows in the game straight away. The server keeps it when it stops cleanly: with Stop servers, or when you close the game or this window. It's lost if the servers crash.";

/// The note under Use: when the game shows it depends on the server.
fn useNote(source: sourcetable.Source) []const u8 {
    return if (sourcetable.of(source).rotations_live) use_note_live else use_note_later;
}

const used_text = "{s} now uses {d}. The game shows it {s}, and the server keeps it when it stops cleanly.";

/// When the game shows a rotation that was sent: straight away on a server that shows it live.
fn shownWhen(source: sourcetable.Source) []const u8 {
    return if (sourcetable.of(source).rotations_live) "straight away" else "after logging in again";
}

/// The line said after a rotation was sent.
fn usedLine(allocator: std.mem.Allocator, source: sourcetable.Source, name: []const u8, rotation: u32) ![]const u8 {
    return std.fmt.allocPrint(allocator, used_text, .{ name, rotation, shownWhen(source) });
}

fn statusText(status: rotations.Status) []const u8 {
    return switch (status) {
        .live => "Active (live)",
        .testing => "Active (test)",
        .soon => "Upcoming",
        .done => "Ended",
    };
}

// ---- what the entries hold now ----

/// The servers running now, by their helper's process (else the `run`'s), 0 with none. What was sent counts
/// only while the same ones run: a crash loses it, and a clean stop saves it to CALENDAR.bin.
pub fn life(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir, system: system_mod.System) !u32 {
    const held = try servers.runningFromLock(allocator, io, root, system) orelse return 0;
    const helper = held.helper orelse return held.pid;
    // After a crash the `run` keeps its lock until the game closes.
    return if (win.isRunning(try system.processes(allocator), helper, held.program)) helper else 0;
}

/// What was sent for an entry is kept as `Sent.put(life, entry.number, sent_key, zone, at)`.
pub const sent_key = "zone";

pub const Now = struct { calendar: std.meta.Tag(rotations.Calendar), holds: []const rotations.Holds };

/// What each of `all` holds: the server's file, under what this window sent to the servers running now.
pub fn holdsNow(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir, system: system_mod.System, sent: *changes.Sent, all: []const rotations.Entry, zones: []const items.Zone) !Now {
    const calendar = try rotations.loadCalendar(allocator, io, root);
    const running = try life(allocator, io, root, system);
    const over = try allocator.alloc(?u32, all.len);
    // They only write the file as they stop, so whatever was sent to them is newer than it.
    for (all, over) |entry, *zone| zone.* = if (running == 0) null else sent.after(running, entry.number, sent_key, 0);
    return .{ .calendar = calendar, .holds = try rotations.holds(allocator, all, calendar, over, zones) };
}

// ---- what the page sends ----

const Show = enum {
    all,
    active,
    soon,
    done,

    /// One with no dates is only under All.
    fn takes(self: Show, status: ?rotations.Status) bool {
        if (self == .all) return true;
        return switch (status orelse return false) {
            .live, .testing => self == .active,
            .soon => self == .soon,
            .done => self == .done,
        };
    }
};

const Want = struct { uid: []const u8 = "", tab: gameinfo.RotationKind = .deadly_assault, q: []const u8 = "", status: Show = .all, open: []const u32 = &.{} };

fn wantOf(a: std.mem.Allocator, args: std.json.Value) !Want {
    var out: Want = .{};
    const object = switch (args) {
        .null => return out,
        .object => |o| o,
        else => return error.NotUnderstood,
    };
    for (object.keys(), object.values()) |key, value| {
        if (std.mem.eql(u8, key, "uid")) {
            out.uid = try changeparts.stringOf(value);
        } else if (std.mem.eql(u8, key, "tab")) {
            out.tab = std.meta.stringToEnum(gameinfo.RotationKind, try changeparts.stringOf(value)) orelse return error.NotUnderstood;
        } else if (std.mem.eql(u8, key, "q")) {
            out.q = try changeparts.stringOf(value);
        } else if (std.mem.eql(u8, key, "status")) {
            out.status = std.meta.stringToEnum(Show, try changeparts.stringOf(value)) orelse return error.NotUnderstood;
        } else if (std.mem.eql(u8, key, "open")) {
            if (value != .array) return error.NotUnderstood;
            const ids = try a.alloc(u32, value.array.items.len);
            for (value.array.items, ids) |one, *id| id.* = try changeparts.numberArg(one);
            out.open = ids;
        } else return error.NotUnderstood;
    }
    return out;
}

// ---- the reply ----

const TabOut = struct { value: gameinfo.RotationKind, label: []const u8, on: bool };
const Search = struct { label: []const u8, hint: []const u8 };
const SetRow = struct { entrance: []const u8, name: []const u8, id: []const u8, old: bool = false, hover: ?[]const u8 = null };
const Option = struct { value: []const u8, label: []const u8 };
const StatusOut = struct { kind: rotations.Status, text: []const u8 };
const Boss = struct { pic: battlecard.Pic, hit: bool, weak: []const rotationcard.El };
const Hard = struct { pic: battlecard.Pic, hit: bool };
const UseEntry = struct { value: []const u8, label: []const u8, here: bool, warning: ?[]const u8 };
/// `already`: what the button says, off, for an entry that has it (`here`).
const Use = struct { target: u32, label: []const u8, button: []const u8, already: []const u8 = rotations.already_here, entries: []const UseEntry };
const Open = struct { uses: []const Use, note: []const u8, parts: []const rotationcard.Part };
const RowOut = struct {
    id: u32,
    name: []const u8,
    latest: bool,
    status: ?StatusOut,
    dates: ?[]const u8,
    in_use: ?[]const u8,
    /// Said where `in_use` would be, for a rotation the build lacks.
    absent: ?[]const u8,
    bosses: []const Boss,
    hard: ?Hard,
    note: ?[]const u8,
    open: ?Open,
};
const Reply = struct {
    uid: changeparts.UidOut,
    tab: gameinfo.RotationKind,
    title: []const u8,
    tabs: []const TabOut,
    search: Search,
    statuses: []const changeparts.ChipOut,
    set: struct { rows: []const SetRow, note: []const u8 },
    by_id: struct { entries: []const Option, note: []const u8 },
    rows: []const RowOut,
    empty: ?[]const u8,
};

/// What one look draws its rows from.
const Facts = struct {
    words: *rotationcard.Words,
    info: gameinfo.Info,
    tab: Tab,
    want: Want,
    /// The local time as nanoka writes it, "2026-12-03 09:00:00".
    now: []const u8,
    /// The tab's.
    entries: []const rotations.Entry,
    /// Both tabs'.
    held: []const rotations.Held,
    /// The active build's server.
    source: sourcetable.Source,
};

/// The `rotations.view` look. Args: {"uid": the box's text, "tab": "deadly_assault" or "shiyu", "q": the
/// search, "status": "all", "active", "soon" or "done", "open": the open rows' IDs, the other tab's too};
/// anything missing takes its default. Reply: `Reply`. error.NotSetUp with nothing set up; bad shapes
/// error.NotUnderstood.
pub fn view(look: worker.Look, args: std.json.Value) anyerror![]const u8 {
    const a = look.allocator;
    const want = try wantOf(a, args);
    var build = try changeparts.Build.open(look);
    defer build.close();
    const tab = for (tabs) |one| {
        if (one.kind == want.tab) break one;
    } else unreachable;

    const zones = build.tables.zones;
    const all = try rotations.entries(a, build.tables, build.names);
    const now = try holdsNow(a, look.io, build.root, look.system, &look.changes.sent, all, zones);
    var mine: std.ArrayList(rotations.Entry) = .empty;
    var options: std.ArrayList(Option) = .empty;
    var set: std.ArrayList(SetRow) = .empty;
    for (now.holds) |one| {
        if (one.entry.kind != want.tab) continue;
        try mine.append(a, one.entry);
        try options.append(a, .{ .value = one.entry.entrance, .label = one.entry.short });
        try set.append(a, try setRow(a, one, zones.len != 0, build.info));
    }

    var words: rotationcard.Words = .{
        .allocator = a,
        .io = look.io,
        .root = build.root,
        .terms = build.info.terms,
        .q = std.mem.trim(u8, want.q, " "),
    };
    const facts: Facts = .{
        .words = &words,
        .info = build.info,
        .tab = tab,
        .want = want,
        .now = try timeText(a, look.system.localTime(look.now)),
        .entries = mine.items,
        .held = try rotations.held(a, now.holds),
        .source = build.selection.source,
    };
    var rows: std.ArrayList(RowOut) = .empty;
    for (try rotations.rows(a, want.tab, build.tables, build.info)) |row| if (try rowOut(facts, row)) |out| try rows.append(a, out);
    const searching = words.q.len != 0;
    if (searching and rows.items.len != 0) rows.items[0].latest = true;

    var tabs_out: [tabs.len]TabOut = undefined;
    for (tabs, &tabs_out) |one, *out| out.* = .{ .value = one.kind, .label = one.label, .on = one.kind == want.tab };
    const reply: Reply = .{
        .uid = try changeparts.uidOut(build, want.uid),
        .tab = want.tab,
        .title = tab.label,
        .tabs = &tabs_out,
        .search = tab.search,
        .statuses = try changeparts.chipsOf(build, &status_chips, @tagName(want.status), false),
        .set = .{ .rows = set.items, .note = switch (now.calendar) {
            .set => saved_note,
            .not_saved_yet => not_saved_note,
            .unreadable => unreadable_note,
        } },
        .by_id = .{ .entries = options.items, .note = by_id_note },
        .rows = rows.items,
        .empty = if (rows.items.len != 0) null else if (zones.len == 0) no_table_text else if (searching and want.status == .all) tab.none_found else no_match_text,
    };
    return std.json.Stringify.valueAlloc(a, reply, .{});
}

fn timeText(a: std.mem.Allocator, t: log_mod.Time) ![]const u8 {
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{ t.year, t.month, t.day, t.hour, t.minute, t.second });
}

/// An entry's line in Currently set, by the ID the list has for what it holds; a left-over one by its own,
/// since the list may have its rotation. With no table (`table_read` false) nothing can be told to be left over.
fn setRow(a: std.mem.Allocator, one: rotations.Holds, table_read: bool, info: gameinfo.Info) !SetRow {
    var out: SetRow = .{ .entrance = one.entry.entrance, .name = one.entry.short, .id = none_set };
    if (one.zone == 0) return out;
    out.old = table_read and !one.in_table;
    const id = if (out.old) one.zone else rotations.rotationOf(one.zone, info);
    out.id = try std.fmt.allocPrint(a, "{d}", .{id});
    if (out.old) {
        out.hover = left_over_text;
    } else if (id != one.zone) out.hover = try std.fmt.allocPrint(a, copy_text, .{one.zone});
    return out;
}

// ---- a row ----

/// The row for the page; null when Show or the search leaves it out.
fn rowOut(facts: Facts, row: rotations.Row) !?RowOut {
    const words = facts.words;
    const a = words.allocator;
    const status = if (row.rotation) |rotation| rotations.statusOf(rotation, facts.now) else null;
    if (!facts.want.status.takes(status)) return null;

    const details = try detailsOf(a, facts.info, row);
    const server_names = if (details == null) try serverNames(a, row.names) else &.{};
    const is_open = std.mem.indexOfScalar(u32, facts.want.open, row.id) != null;
    const searching = words.q.len != 0;
    var parts: []const rotationcard.Part = &.{};
    if (details) |d| if (is_open or searching) {
        parts = if (d.floor) |floor| try rotationcard.shiyu(words, floor) else try rotationcard.deadlyAssault(words, d, layersFor(row, d));
    };
    if (searching and !try found(words, parts, server_names)) return null;

    return .{
        .id = row.id,
        .name = (if (row.rotation) |rotation| rotation.name else null) orelse facts.tab.label,
        .latest = false,
        .status = if (status) |s| .{ .kind = s, .text = statusText(s) } else null,
        .dates = if (row.rotation) |rotation| try datesText(a, rotation) else null,
        .in_use = try inUse(facts, row),
        .absent = if (row.in_build) null else absent_text,
        .bosses = if (details) |d| try leadBosses(words, d, layersFor(row, d)) else try serverBosses(words, server_names),
        .hard = if (details) |d| try hardBoss(words, d, layersFor(row, d)) else null,
        .note = if (details != null) null else if (server_names.len != 0) server_names_note else no_details_note,
        .open = if (is_open) .{ .uses = try usesOf(facts, row), .note = if (row.in_build) useNote(facts.source) else absent_note, .parts = parts } else null,
    };
}

/// nanoka's details for the row, with endgame.moe's buff texts over its own while the rotation is in testing;
/// null until they're fetched, or when they hold nothing.
fn detailsOf(a: std.mem.Allocator, info: gameinfo.Info, row: rotations.Row) !?gameinfo.Details {
    const rotation = row.rotation orelse return null;
    const key = try std.fmt.allocPrint(a, "{d}", .{row.id});
    const details = info.details.map.get(key) orelse return null;
    if (details.modes.len == 0 and details.floor == null) return null;
    if (!rotation.testing()) return details;
    const texts = info.texts.rotations.map.get(key) orelse return details;
    return try gameinfo.withTexts(a, details, texts.buffs);
}

fn modeOf(details: gameinfo.Details, hard: bool) ?gameinfo.Mode {
    for (details.modes) |mode| if (mode.hard == hard) return mode;
    return null;
}

/// The server's layer names, for the mode `rotationcard.deadlyAssault` gives them to: the normal one, or
/// the hard one when the details have no normal mode. None when they came from the other mode's zone.
fn layersFor(row: rotations.Row, details: gameinfo.Details) []const []const u8 {
    return if ((row.normal != null) == (modeOf(details, false) != null)) row.names else &.{};
}

/// The bosses the server names, for a row with no details.
fn serverNames(a: std.mem.Allocator, layers: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (layers) |layer| if (try rotations.bossName(a, layer)) |name| try out.append(a, name);
    return out.items;
}

/// Whether the search is in any boss's or enemy's name.
fn found(words: *rotationcard.Words, parts: []const rotationcard.Part, server_names: []const []const u8) !bool {
    for (parts) |part| for (part.cards) |card| {
        if (card.hit) return true;
        for (card.others) |other| if (other.hit) return true;
    };
    for (server_names) |name| if (try words.hit(name)) return true;
    return false;
}

/// A closed row has room for three.
const most_bosses = 3;

fn serverBosses(words: *rotationcard.Words, server_names: []const []const u8) ![]const Boss {
    const shown = server_names[0..@min(server_names.len, most_bosses)];
    const out = try words.allocator.alloc(Boss, shown.len);
    for (shown, out) |name, *boss| boss.* = try bossOut(words, .{}, name);
    return out;
}

/// The normal mode's bosses, or each side's first enemy.
fn leadBosses(words: *rotationcard.Words, details: gameinfo.Details, layers: []const []const u8) ![]const Boss {
    var out: std.ArrayList(Boss) = .empty;
    if (details.floor) |floor| {
        for (floor.sides) |side| if (side.enemies.len != 0) {
            const first = side.enemies[0];
            try out.append(words.allocator, try bossOut(words, first, try words.bossName(first, null, null)));
        };
    } else if (modeOf(details, false)) |mode| {
        for (mode.stages, 0..) |stage, i| {
            const name = try words.bossName(stage.boss, stage.title, if (i < layers.len) layers[i] else null);
            try out.append(words.allocator, try bossOut(words, stage.boss, name));
        }
    }
    return out.items[0..@min(out.items.len, most_bosses)];
}

fn bossOut(words: *rotationcard.Words, enemy: gameinfo.Enemy, name: []const u8) !Boss {
    return .{ .pic = try words.pic(name, enemy.picture), .hit = try words.hit(name), .weak = try words.elements(enemy.weak) };
}

/// The first hard mode's first boss, with "Hard mode: " before its name.
fn hardBoss(words: *rotationcard.Words, details: gameinfo.Details, layers: []const []const u8) !?Hard {
    const mode = modeOf(details, true) orelse return null;
    if (mode.stages.len == 0) return null;
    const stage = mode.stages[0];
    const its_own = modeOf(details, false) == null and layers.len != 0;
    const name = try words.bossName(stage.boss, stage.title, if (its_own) layers[0] else null);
    var pic = try words.pic(name, stage.boss.picture);
    pic.name = try std.fmt.allocPrint(words.allocator, "Hard mode: {s}", .{name});
    return .{ .pic = pic, .hit = try words.hit(name) };
}

/// "2026-11-25 ~ 02-03"; null without dates.
fn datesText(a: std.mem.Allocator, rotation: gameinfo.Rotation) !?[]const u8 {
    const begin = rotation.begin orelse return null;
    const end = rotation.end orelse return null;
    if (begin.len < 10 or end.len < 10) return null;
    return try std.fmt.allocPrint(a, "{s} ~ {s}", .{ begin[0..10], end[5..10] });
}

/// "In use: Trials 1, Adversity 1"; null when no entry holds the rotation or its hard mode.
fn inUse(facts: Facts, row: rotations.Row) !?[]const u8 {
    const a = facts.words.allocator;
    var names: std.ArrayList([]const u8) = .empty;
    for (facts.entries) |entry| {
        for ([_]?u32{ row.normal, row.hard }) |mode| {
            const target = mode orelse continue;
            if (rotations.sameRotation(facts.held, entry.number, target, facts.info) != .here) continue;
            try names.append(a, entry.short);
            break;
        }
    }
    if (names.items.len == 0) return null;
    return try std.mem.concat(a, u8, &.{ "In use: ", try std.mem.join(a, ", ", names.items) });
}

/// What Use offers: the rotation, then its hard mode, each for the entries that take it.
fn usesOf(facts: Facts, row: rotations.Row) ![]const Use {
    const a = facts.words.allocator;
    var out: std.ArrayList(Use) = .empty;
    if (row.normal) |target| {
        const entries = try useEntries(facts, target, false);
        if (entries.len != 0) try out.append(a, .{ .target = target, .label = "Use for", .button = "Use this rotation", .entries = entries });
    }
    if (row.hard) |target| {
        const entries = try useEntries(facts, target, true);
        if (entries.len != 0) try out.append(a, .{ .target = target, .label = "Hard mode for", .button = "Use hard mode", .entries = entries });
    }
    return out.items;
}

fn useEntries(facts: Facts, target: u32, hard: bool) ![]const UseEntry {
    const a = facts.words.allocator;
    var out: std.ArrayList(UseEntry) = .empty;
    for (facts.entries) |entry| {
        if (entry.hard != hard) continue;
        const same = rotations.sameRotation(facts.held, entry.number, target, facts.info);
        try out.append(a, .{
            .value = entry.entrance,
            .label = entry.short,
            .here = same == .here,
            .warning = switch (same) {
                .none, .here => null,
                .other => |other| try rotations.warningText(a, other, entry.short),
            },
        });
    }
    return out.items;
}

// ---- Use ----

/// Use on the Change lane, from a row or the ID box: `useArgs`'s or `typedArgs`' JSON.
pub const use_change: changes.Change = .{ .label = "Shiyu Defense / Deadly Assault", .screen = "rotations", .run = &useRun };

/// What `rotations.use` passes to the lane, from what the page sent: {"entrance", "id": a use's
/// `target`} becomes {"entrance","id","typed":false}. Any other shape is error.NotUnderstood.
pub fn useArgs(a: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    if (args != .object or args.object.count() != 2) return error.NotUnderstood;
    const entrance = try changeparts.stringOf(args.object.get("entrance") orelse return error.NotUnderstood);
    return laneArgs(a, entrance, try changeparts.numberArg(args.object.get("id")), false);
}

/// What `rotations.typed` passes to the lane: {"entrance", "text": the ID box's} becomes
/// {"entrance","id","typed":true}. Any other shape is error.NotUnderstood, then text that isn't an ID
/// error.NoRotationId.
pub fn typedArgs(a: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    if (args != .object or args.object.count() != 2) return error.NotUnderstood;
    const entrance = try changeparts.stringOf(args.object.get("entrance") orelse return error.NotUnderstood);
    const text = std.mem.trim(u8, try changeparts.stringOf(args.object.get("text") orelse return error.NotUnderstood), " ");
    // `parseInt` would take "+5" and "1_0".
    for (text) |c| if (!std.ascii.isDigit(c)) return error.NoRotationId;
    return laneArgs(a, entrance, std.fmt.parseInt(u32, text, 10) catch return error.NoRotationId, true);
}

fn laneArgs(a: std.mem.Allocator, entrance: []const u8, id: u32, typed: bool) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, .{ .entrance = entrance, .id = id, .typed = typed }, .{});
}

/// Checks the entry, and a row's ID, against what the view offers, then sends one `mod-hadal-entrance`.
/// A refusal is `ctl.explain` (the card). It's for everyone on the server, so no player is kept.
fn useRun(ctx: changes.Context, args: std.json.Value) anyerror!void {
    const a = ctx.allocator;
    const Shape = struct { entrance: []const u8, id: u32, typed: bool };
    const want = try std.json.parseFromValueLeaky(Shape, a, args, .{});
    var root = try std.Io.Dir.cwd().openDir(ctx.io, ctx.layout.root, .{});
    defer root.close(ctx.io);
    const tables = try items.load(a, ctx.io, try ctx.layout.serverCode(a, ctx.io, ctx.selection), ctx.names);
    const zones = tables.zones;
    const info = try gameinfo.load(a, ctx.io, root);

    const all = try rotations.entries(a, tables, ctx.names);
    const entry = for (all) |one| {
        if (std.mem.eql(u8, one.entrance, want.entrance)) break one;
    } else return error.NotUnderstood;
    if (!want.typed and !try offers(a, entry, want.id, tables, info)) return error.NotUnderstood;

    // A typed ID the build has goes as it is, another entry's copy too.
    const as_typed = want.typed and rotations.inTable(want.id, zones);
    const zone = if (as_typed) want.id else rotations.idFor(want.id, entry.number, zones, info);
    const before = try holdsNow(a, ctx.io, root, ctx.system, ctx.sent, all, zones);

    const outcome = try changes.send(ctx, try ctl.hadalEntrance(a, entry.entrance, zone));
    if (outcome != .ok) return ctl.explain(ctx.events, outcome, 0);

    // Named as Currently set shows it.
    const left_over = zones.len != 0 and !rotations.inTable(zone, zones);
    const rotation = if (left_over) zone else rotations.rotationOf(zone, info);
    ctx.events.say(.success, "{s}", .{try usedLine(a, ctx.selection.source, entry.name, rotation)});
    switch (rotations.sameRotation(try rotations.held(a, before.holds), entry.number, rotation, info)) {
        .none, .here => {},
        .other => |other| ctx.events.say(.info, "{s}", .{try rotations.warningText(a, other, entry.short)}),
    }
    // After it was sent: the first command builds rmctl, and the servers can change meanwhile.
    keepSent(ctx, root, entry.number, zone) catch |err| ctx.events.note("rotation sent not kept: {s}", .{@errorName(err)});
}

/// Keeps what was sent for Currently set, for the servers running now. When it fails, the change itself
/// went through.
fn keepSent(ctx: changes.Context, root: std.Io.Dir, entrance: u32, zone: u32) !void {
    const servers_now = try life(ctx.allocator, ctx.io, root, ctx.system);
    if (servers_now != 0) try ctx.sent.put(servers_now, entrance, sent_key, zone, ctx.system.unixNow());
}

/// Whether a row's Use has `id` for `entry` (`usesOf`).
fn offers(a: std.mem.Allocator, entry: rotations.Entry, id: u32, tables: items.Lists, info: gameinfo.Info) !bool {
    for (try rotations.rows(a, entry.kind, tables, info)) |row| {
        if ((if (entry.hard) row.hard else row.normal) == id) return true;
    }
    return false;
}

// ---- tests ----

const actions = @import("characteractions.zig");
const characterscreen = @import("characterscreen.zig");
const layout_mod = @import("../layout.zig");
const nanoka = @import("../nanoka.zig");
const state_mod = @import("../state.zig");
const World = @import("../setup.zig").World;
const testing = std.testing;
const parsed = characterscreen.parsed;
const get = characterscreen.get;

/// 2026-12-03 14:45:10 where the player is, 18:45:10 UTC.
const test_now: i64 = 1_796_323_510;

const test_cli =
    \\        entrance: enum(u32) {
    \\            free_training = 0,
    \\            hadal_zone_scheduled_1 = 1,
    \\            hadal_zone_stable = 2,
    \\            boss_challenge_trial_1 = 9,
    \\            boss_challenge_trial_2 = 10,
    \\            boss_challenge_trial_3 = 11,
    \\            hadal_zone_scheduled_2 = 13,
    \\            boss_challenge_adversity_1 = 16,
    \\            boss_challenge_adversity_2 = 17,
    \\            boss_challenge_adversity_3 = 18,
    \\            boss_challenge_adversity_4 = 19,
    \\        },
;

/// Made-up zones: 990541 is in the build only as its hard mode's copy, and 97001 and 96001 aren't nanoka's.
const test_zones =
    \\.{
    \\    .{ .zone_id = 99060, .name = "OfficialName_Monster_HollowVenger", .layer_index = 1, .entrance_id = 11 },
    \\    .{ .zone_id = 99060, .name = "99060_LayerName2", .layer_index = 2, .entrance_id = 11 },
    \\    .{ .zone_id = 9905511, .name = "OfficialName_Monster_ServerWarden", .layer_index = 1, .entrance_id = 9 },
    \\    .{ .zone_id = 9905521, .name = "OfficialName_Monster_HollowVenger", .layer_index = 1, .entrance_id = 16 },
    \\    .{ .zone_id = 9905421, .name = "OfficialName_Monster_HollowVenger", .layer_index = 1, .entrance_id = 16 },
    \\    .{ .zone_id = 99001, .name = "99001_LayerName1", .layer_index = 1, .entrance_id = 9 },
    \\    .{ .zone_id = 99002, .name = "99002_LayerName1", .layer_index = 1, .entrance_id = 16 },
    \\    .{ .zone_id = 97001, .name = "OfficialName_Monster_HollowVenger", .layer_index = 1, .entrance_id = 9 },
    \\    .{ .zone_id = 98002, .name = "98002_LayerName1", .layer_index = 1, .entrance_id = 1 },
    \\    .{ .zone_id = 98001, .name = "98001_LayerName1", .layer_index = 1, .entrance_id = 1 },
    \\    .{ .zone_id = 96001, .name = "96001_LayerName1", .layer_index = 1, .entrance_id = 2 },
    \\}
;

fn testInfo(a: std.mem.Allocator) !gameinfo.Info {
    var info: gameinfo.Info = .{ .dated = true };
    const Listed = struct { id: []const u8, kind: gameinfo.RotationKind = .deadly_assault, begin: ?[]const u8, end: ?[]const u8, live: bool };
    for ([_]Listed{
        // Starts between the player's time and UTC's.
        .{ .id = "99060", .begin = "2026-12-03 16:00:00", .end = "2026-12-18 03:59:59", .live = true },
        .{ .id = "990551", .begin = "2026-11-25 04:00:00", .end = "2027-02-03 03:59:59", .live = false },
        .{ .id = "990541", .begin = "2026-12-01 04:00:00", .end = "2026-12-15 03:59:59", .live = true },
        .{ .id = "99001", .begin = "2026-11-06 04:00:00", .end = "2026-11-20 03:59:59", .live = true },
        .{ .id = "98002", .kind = .shiyu, .begin = "2026-12-01 04:00:00", .end = "2026-12-15 03:59:59", .live = true },
        .{ .id = "98001", .kind = .shiyu, .begin = null, .end = null, .live = false },
    }) |one| try info.rotations.map.put(a, one.id, .{
        .kind = one.kind,
        .name = if (one.kind == .shiyu) "Node" else "Trial",
        .begin = one.begin,
        .end = one.end,
        .live = one.live,
    });
    const fixtures = @import("../testing.zig").nanoka;
    try info.details.map.put(a, "99001", try nanoka.readDetails(a, .deadly_assault, 99001, fixtures.details_99001, .{}));
    try info.details.map.put(a, "98001", try nanoka.readDetails(a, .shiyu, 98001, fixtures.details_98001, .{}));
    try info.details.map.put(a, "98002", try nanoka.readDetails(a, .shiyu, 98002, fixtures.details_98002, .{}));
    // Neither mode has the rotation's id, and a normal boss has no English name.
    const own_ids = [_]gameinfo.Mode{
        .{ .id = 9905521, .hard = true, .stages = &.{.{ .boss = .{ .name = "Test Tyrant" } }} },
        .{ .id = 9905511, .hard = false, .stages = &.{ .{ .boss = .{} }, .{ .boss = .{ .name = "Test Golem", .weak = &.{ "Fire", "Ice" } } } } },
    };
    try info.details.map.put(a, "990551", .{ .format = gameinfo.details_format, .modes = try a.dupe(gameinfo.Mode, &own_ids) });
    const copied = [_]gameinfo.Mode{
        .{ .id = 990542, .hard = true, .stages = &.{.{ .boss = .{ .name = "Test Shade" } }} },
        .{ .id = 990541, .hard = false, .stages = &.{.{ .boss = .{} }} },
    };
    try info.details.map.put(a, "990541", .{ .format = gameinfo.details_format, .modes = try a.dupe(gameinfo.Mode, &copied) });
    return info;
}

/// A path in the active build's source.
fn sourcePath(a: std.mem.Allocator, world: *World, below: []const u8) ![]const u8 {
    const selection = (try world.state()).active.?.selection;
    const source = try (layout_mod.Layout{ .root = world.root }).serverCode(a, testing.io, selection);
    return std.fs.path.join(a, &.{ source, below });
}

const zones_file = "assets/filecfg/ZoneInfoTemplateTb.zon";

/// A world with the made-up entries, zones and game info, the servers running with helper 901, and
/// no rotations saved yet.
fn withRotations(a: std.mem.Allocator) !*World {
    const world = try characterscreen.withCharacters(a, &.{try characterscreen.usualSave(a)});
    try addRotations(a, world);
    return world;
}

const servers_running = [_]win.Process{.{ .pid = 901, .name = "ZZZPSTools.exe" }};

fn addRotations(a: std.mem.Allocator, world: *World) !void {
    const io = testing.io;
    world.now = test_now;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try sourcePath(a, world, zones_file), .data = test_zones });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try sourcePath(a, world, "rmctl/src/cli.zig"), .data = test_cli });
    var root = try world.tmp.dir.openDir(io, "ZZZPSTools", .{});
    defer root.close(io);
    try gameinfo.save(a, io, root, try testInfo(a));
    world.system.others = &servers_running;
    try servedBy(a, world, "901");
}

/// `run.lock` as a `run` (process 900) keeps it; `helper` "null" before its helper starts.
fn servedBy(a: std.mem.Allocator, world: *World, helper: []const u8) !void {
    const data = try std.fmt.allocPrint(a, ".{{ .command = .run, .pid = 900, .program = \"ZZZPSTools.exe\", .helper = {s} }}", .{helper});
    try world.tmp.dir.writeFile(testing.io, .{ .sub_path = "ZZZPSTools/run.lock", .data = data });
}

const calendar_file = "ZZZPSTools/" ++ rotations.calendar_path;

/// The server's file, holding entry numbers' zones.
fn saved(a: std.mem.Allocator, world: *World, held: []const [2]u32) !void {
    const bytes = try a.alloc(u8, 4 + 4 * 22);
    @memset(bytes, 0);
    for (held) |one| std.mem.writeInt(u32, bytes[4 + one[0] * 4 ..][0..4], one[1], .little);
    try world.tmp.dir.writeFile(testing.io, .{ .sub_path = calendar_file, .data = bytes });
}

fn viewOf(world: *World, args: []const u8) !std.json.Value {
    return viewFrom(world, &changes.idle_for_tests, args);
}

fn viewFrom(world: *World, lane: *changes.Changes, args: []const u8) !std.json.Value {
    const a = world.allocator;
    return parsed(a, try view(characterscreen.lookAt(world, lane), try parsed(a, args)));
}

fn rowsOf(got: std.json.Value) []const std.json.Value {
    return get(got, "rows").array.items;
}

fn rowIds(a: std.mem.Allocator, got: std.json.Value) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (rowsOf(got)) |row| try out.print(a, "{d} ", .{get(row, "id").integer});
    return out.items;
}

fn rowOf(got: std.json.Value, id: i64) !std.json.Value {
    for (rowsOf(got)) |row| if (get(row, "id").integer == id) return row;
    return error.NoSuchRow;
}

/// A row's bosses, by name.
fn bossNames(a: std.mem.Allocator, row: std.json.Value) ![]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (get(row, "bosses").array.items) |boss| try out.append(a, get(get(boss, "pic"), "name").string);
    return std.mem.join(a, ", ", out.items);
}

fn expectText(want: ?[]const u8, got: std.json.Value) !void {
    if (want) |text| try testing.expectEqualStrings(text, got.string) else try testing.expect(got == .null);
}

/// The page reads these, no more and no less.
fn expectKeys(want: []const []const u8, got: std.json.Value) !void {
    try testing.expectEqual(want.len, got.object.count());
    for (want, got.object.keys()) |key, name| try testing.expectEqualStrings(key, name);
}

test "the list: newest first, with status, dates and in use" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withRotations(a);
    defer world.deinit();
    try saved(a, world, &.{ .{ 9, 99001 }, .{ 16, 99002 }, .{ 10, 9905511 }, .{ 1, 98002 }, .{ 13, 98002 } });

    const got = try viewOf(world, "{\"uid\":\"666\"}");
    try expectKeys(&.{ "uid", "tab", "title", "tabs", "search", "statuses", "set", "by_id", "rows", "empty" }, got);
    try testing.expectEqualStrings("tester", get(get(got, "uid"), "name").string);
    try testing.expectEqualStrings("deadly_assault", get(got, "tab").string);
    try testing.expectEqualStrings("Deadly Assault", get(got, "title").string);
    const shown_tabs = get(got, "tabs").array.items;
    try testing.expectEqual(@as(usize, 2), shown_tabs.len);
    for (shown_tabs, [_][]const u8{ "deadly_assault", "shiyu" }, [_][]const u8{ "Deadly Assault", "Shiyu Defense" }, [_]bool{ true, false }) |tab, value, label, on| {
        try expectKeys(&.{ "value", "label", "on" }, tab);
        try testing.expectEqualStrings(value, get(tab, "value").string);
        try testing.expectEqualStrings(label, get(tab, "label").string);
        try testing.expectEqual(on, get(tab, "on").bool);
    }
    try testing.expectEqualStrings("Search for a boss", get(get(got, "search"), "label").string);
    try testing.expectEqualStrings("Boss name", get(get(got, "search"), "hint").string);
    const by_id = get(got, "by_id");
    const offered = get(by_id, "entries").array.items;
    try testing.expectEqual(@as(usize, 4), offered.len);
    try expectKeys(&.{ "value", "label" }, offered[0]);
    try testing.expectEqualStrings("boss_challenge_trial_1", get(offered[0], "value").string);
    try testing.expectEqualStrings("Trials 1", get(offered[0], "label").string);
    try testing.expectEqualStrings("For one that isn't listed. The server says if it won't take it.", get(by_id, "note").string);

    const other = try viewOf(world, "{\"tab\":\"shiyu\"}");
    try testing.expectEqualStrings("shiyu", get(other, "tab").string);
    try testing.expectEqualStrings("Shiyu Defense", get(other, "title").string);
    try testing.expect(get(get(other, "tabs").array.items[1], "on").bool);
    try testing.expectEqualStrings("Search for an enemy", get(get(other, "search"), "label").string);
    try testing.expectEqualStrings("Enemy name", get(get(other, "search"), "hint").string);
    try testing.expectEqual(@as(usize, 3), get(get(other, "by_id"), "entries").array.items.len);

    const Expected = struct { id: i64, name: []const u8, kind: ?[]const u8 = null, text: []const u8 = "", dates: ?[]const u8 = null, in_use: ?[]const u8 = null, bosses: []const u8, hard: ?[]const u8 = null };
    const deadly = [_]Expected{
        // By the player's own clock it starts in an hour; UTC is past it.
        .{ .id = 99060, .name = "Trial", .kind = "soon", .text = "Upcoming", .dates = "2026-12-03 ~ 12-18", .bosses = "Hollow Venger" },
        .{ .id = 990551, .name = "Trial", .kind = "testing", .text = "Active (test)", .dates = "2026-11-25 ~ 02-03", .in_use = "In use: Trials 2", .bosses = "Server Warden, Test Golem", .hard = "Hard mode: Test Tyrant" },
        // The server's name there is its hard mode's, not this boss's.
        .{ .id = 990541, .name = "Trial", .kind = "live", .text = "Active (live)", .dates = "2026-12-01 ~ 12-15", .bosses = "Unknown boss", .hard = "Hard mode: Test Shade" },
        .{ .id = 99001, .name = "Trial", .kind = "done", .text = "Ended", .dates = "2026-11-06 ~ 11-20", .in_use = "In use: Trials 1, Adversity 1", .bosses = "Test Golem, Test Husk, Test Shade", .hard = "Hard mode: Test Golem" },
        .{ .id = 97001, .name = "Deadly Assault", .bosses = "Hollow Venger" },
    };
    const shiyu = [_]Expected{
        .{ .id = 98002, .name = "Node", .kind = "live", .text = "Active (live)", .dates = "2026-12-01 ~ 12-15", .in_use = "In use: Critical Node 1, Critical Node 2", .bosses = "Test Mote, Test Wisp" },
        .{ .id = 98001, .name = "Node", .bosses = "Test Wisp, Test Wisp, Test Wisp" },
        .{ .id = 96001, .name = "Shiyu Defense", .bosses = "" },
    };
    for ([_]std.json.Value{ got, other }, [_][]const Expected{ &deadly, &shiyu }) |tab, expected| {
        try testing.expectEqual(expected.len, rowsOf(tab).len);
        try testing.expect(get(tab, "empty") == .null);
        for (expected, rowsOf(tab)) |want, row| {
            try expectKeys(&.{ "id", "name", "latest", "status", "dates", "in_use", "absent", "bosses", "hard", "note", "open" }, row);
            try testing.expectEqual(want.id, get(row, "id").integer);
            try testing.expectEqualStrings(want.name, get(row, "name").string);
            try testing.expect(!get(row, "latest").bool);
            const status = get(row, "status");
            if (want.kind) |kind| {
                try testing.expectEqualStrings(kind, get(status, "kind").string);
                try testing.expectEqualStrings(want.text, get(status, "text").string);
            } else try testing.expect(status == .null);
            try expectText(want.dates, get(row, "dates"));
            try expectText(want.in_use, get(row, "in_use"));
            try testing.expect(get(row, "absent") == .null);
            try testing.expectEqualStrings(want.bosses, try bossNames(a, row));
            const hard = get(row, "hard");
            try expectText(want.hard, if (hard == .null) .null else get(get(hard, "pic"), "name"));
            try testing.expect(get(row, "open") == .null);
        }
    }

    const row = try rowOf(got, 990551);
    try testing.expect(get(row, "note") == .null);
    // The picture's letter is the boss's, not "Hard mode"'s.
    try expectKeys(&.{ "pic", "hit" }, get(row, "hard"));
    try testing.expectEqualStrings("T", get(get(get(row, "hard"), "pic"), "letter").string);
    const golem = get(row, "bosses").array.items[1];
    try expectKeys(&.{ "pic", "hit", "weak" }, golem);
    const weak = get(golem, "weak").array.items;
    try testing.expectEqual(@as(usize, 2), weak.len);
    try testing.expectEqualStrings("/images/element-Fire.png", get(weak[0], "icon").string);
    try testing.expect(get(weak[1], "icon") == .null);
}

test "search and Show" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withRotations(a);
    defer world.deinit();

    const cases = [_]struct { args: []const u8, rows: []const u8 }{
        .{ .args = "{}", .rows = "99060 990551 990541 99001 97001 " },
        // Only a hard mode's boss.
        .{ .args = "{\"q\":\"tYRANT\"}", .rows = "990551 " },
        .{ .args = "{\"q\":\"  golem \"}", .rows = "990551 99001 " },
        // The server's names, for those with no details.
        .{ .args = "{\"q\":\"hollow v\"}", .rows = "99060 97001 " },
        .{ .args = "{\"q\":\"warden\"}", .rows = "990551 " },
        // The hover text's words aren't a boss's name.
        .{ .args = "{\"q\":\"hard mode\"}", .rows = "" },
        // Not the first on its side.
        .{ .args = "{\"tab\":\"shiyu\",\"q\":\"mite\"}", .rows = "98002 " },
        .{ .args = "{\"status\":\"active\"}", .rows = "990551 990541 " },
        .{ .args = "{\"status\":\"soon\"}", .rows = "99060 " },
        .{ .args = "{\"status\":\"done\"}", .rows = "99001 " },
        .{ .args = "{\"status\":\"done\",\"q\":\"golem\"}", .rows = "99001 " },
        .{ .args = "{\"status\":\"soon\",\"tab\":\"shiyu\"}", .rows = "" },
    };
    for (cases) |case| try testing.expectEqualStrings(case.rows, try rowIds(a, try viewOf(world, case.args)));

    const golem = try viewOf(world, "{\"q\":\" golem\",\"status\":\"all\"}");
    const rows = rowsOf(golem);
    try testing.expect(get(rows[0], "latest").bool);
    try testing.expect(!get(rows[1], "latest").bool);
    const bosses = get(rows[0], "bosses").array.items;
    try testing.expect(!get(bosses[0], "hit").bool);
    try testing.expect(get(bosses[1], "hit").bool);
    try testing.expect(!get(get(rows[0], "hard"), "hit").bool);
    try testing.expect(get(get(rows[1], "hard"), "hit").bool);
    try testing.expect(get(rows[0], "open") == .null);
    // Spaces aren't a search.
    const spaces = rowsOf(try viewOf(world, "{\"q\":\"  \"}"));
    try testing.expectEqual(@as(usize, 5), spaces.len);
    try testing.expect(!get(spaces[0], "latest").bool);

    const statuses = get(golem, "statuses").array.items;
    try testing.expectEqual(@as(usize, 4), statuses.len);
    for (statuses, [_][]const u8{ "all", "active", "soon", "done" }, [_][]const u8{ "All", "Active", "Upcoming", "Ended" }) |chip, value, label| {
        try expectKeys(&.{ "value", "label", "icon", "on" }, chip);
        try testing.expectEqualStrings(value, get(chip, "value").string);
        try testing.expectEqualStrings(label, get(chip, "label").string);
        try testing.expect(get(chip, "icon") == .null);
        try testing.expectEqual(std.mem.eql(u8, value, "all"), get(chip, "on").bool);
    }

    try testing.expectEqualStrings("No rotation here has that boss.", get(try viewOf(world, "{\"q\":\"nobody\"}"), "empty").string);
    try testing.expectEqualStrings("No rotation here has that enemy.", get(try viewOf(world, "{\"q\":\"nobody\",\"tab\":\"shiyu\"}"), "empty").string);
    try testing.expectEqualStrings("No rotation here matches.", get(try viewOf(world, "{\"q\":\" \",\"status\":\"soon\",\"tab\":\"shiyu\"}"), "empty").string);
    // Under All there are two with that boss.
    try testing.expectEqualStrings("No rotation here matches.", get(try viewOf(world, "{\"q\":\"golem\",\"status\":\"soon\"}"), "empty").string);
}

fn expectSet(want: []const SetRow, got: std.json.Value) !void {
    const rows = get(get(got, "set"), "rows").array.items;
    try testing.expectEqual(want.len, rows.len);
    for (want, rows) |w, row| {
        try expectKeys(&.{ "entrance", "name", "id", "old", "hover" }, row);
        try testing.expectEqualStrings(w.entrance, get(row, "entrance").string);
        try testing.expectEqualStrings(w.name, get(row, "name").string);
        try testing.expectEqualStrings(w.id, get(row, "id").string);
        try testing.expectEqual(w.old, get(row, "old").bool);
        try expectText(w.hover, get(row, "hover"));
    }
}

test "Currently set marks what the build doesn't have" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withRotations(a);
    defer world.deinit();
    const left_over = "This build doesn't have this ID. It's left over from an older build, so the game may show nothing for this entry. Use another rotation for it.";

    // 990609 is a left-over copy of 99060, which the build has. Adversity 2 isn't shown, whatever it holds.
    try saved(a, world, &.{ .{ 9, 99001 }, .{ 10, 9905511 }, .{ 11, 990609 }, .{ 16, 99002 }, .{ 17, 99002 }, .{ 13, 12345 } });
    const got = try viewOf(world, "{\"open\":[99060]}");
    try expectSet(&.{
        .{ .entrance = "boss_challenge_trial_1", .name = "Trials 1", .id = "99001" },
        .{ .entrance = "boss_challenge_trial_2", .name = "Trials 2", .id = "990551", .hover = "The server's own ID for it is 9905511." },
        .{ .entrance = "boss_challenge_trial_3", .name = "Trials 3", .id = "990609", .old = true, .hover = left_over },
        .{ .entrance = "boss_challenge_adversity_1", .name = "Adversity 1", .id = "99002" },
    }, got);
    try testing.expectEqualStrings("What the server has saved, with what you've changed here since it started.", get(get(got, "set"), "note").string);
    try expectSet(&.{
        .{ .entrance = "hadal_zone_scheduled_1", .name = "Critical Node 1", .id = "\u{2014}" },
        .{ .entrance = "hadal_zone_scheduled_2", .name = "Critical Node 2", .id = "12345", .old = true, .hover = left_over },
        .{ .entrance = "hadal_zone_stable", .name = "Stable Node", .id = "\u{2014}" },
    }, try viewOf(world, "{\"tab\":\"shiyu\"}"));

    // Its rotation is in the list by its own ID. It isn't in use, so it can be put there properly, and no warning names it.
    const row = try rowOf(got, 99060);
    try testing.expect(get(row, "in_use") == .null);
    const use = get(get(row, "open"), "uses").array.items[0];
    for (get(use, "entries").array.items) |entry| {
        try testing.expect(!get(entry, "here").bool);
        try testing.expect(get(entry, "warning") == .null);
    }
}

test "before the first clean stop" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withRotations(a);
    defer world.deinit();
    var lane: changes.Changes = .init(testing.allocator, testing.io);
    defer lane.deinit();
    const none = [_]SetRow{
        .{ .entrance = "boss_challenge_trial_1", .name = "Trials 1", .id = "\u{2014}" },
        .{ .entrance = "boss_challenge_trial_2", .name = "Trials 2", .id = "\u{2014}" },
        .{ .entrance = "boss_challenge_trial_3", .name = "Trials 3", .id = "\u{2014}" },
        .{ .entrance = "boss_challenge_adversity_1", .name = "Adversity 1", .id = "\u{2014}" },
    };

    const fresh = try viewFrom(world, &lane, "{}");
    try expectSet(&none, fresh);
    try testing.expectEqualStrings("The server saves these when it stops cleanly, so they show after the first clean stop.", get(get(fresh, "set"), "note").string);

    // What this window sent to these servers shows at once.
    try lane.sent.put(901, 9, sent_key, 99001, test_now);
    var with_sent = none;
    with_sent[0].id = "99001";
    const sent = try viewFrom(world, &lane, "{}");
    try expectSet(&with_sent, sent);
    try testing.expectEqualStrings("In use: Trials 1", get(try rowOf(sent, 99001), "in_use").string);

    try world.tmp.dir.writeFile(testing.io, .{ .sub_path = calendar_file, .data = "123" });
    const damaged = try viewFrom(world, &lane, "{}");
    try expectSet(&with_sent, damaged);
    try testing.expectEqualStrings("The server's saved rotations couldn't be read, so only what you change here shows.", get(get(damaged, "set"), "note").string);

    // The servers crash, and their `run` waits for the game to close: what was sent is lost.
    world.system.others = &.{.{ .pid = 900, .name = "ZZZPSTools.exe" }};
    const crashed = try viewFrom(world, &lane, "{}");
    try expectSet(&none, crashed);
    try testing.expect(get(try rowOf(crashed, 99001), "in_use") == .null);
}

fn lifeOf(world: *World) !u32 {
    var root = try world.tmp.dir.openDir(testing.io, "ZZZPSTools", .{});
    defer root.close(testing.io);
    return life(world.allocator, testing.io, root, world.system.system());
}

test "which servers are running" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withRotations(a);
    defer world.deinit();

    // Its `run` has ended, and its helper hasn't.
    try testing.expectEqual(@as(u32, 901), try lifeOf(world));
    // Neither is running any more.
    try servedBy(a, world, "902");
    try testing.expectEqual(@as(u32, 0), try lifeOf(world));
    // A `run` before its helper starts, then with it.
    world.system.others = &.{ .{ .pid = 900, .name = "ZZZPSTools.exe" }, .{ .pid = 902, .name = "ZZZPSTools.exe" } };
    try testing.expectEqual(@as(u32, 902), try lifeOf(world));
    // After a crash the `run` can wait on, with its helper gone.
    try servedBy(a, world, "901");
    try testing.expectEqual(@as(u32, 0), try lifeOf(world));
    try servedBy(a, world, "null");
    try testing.expectEqual(@as(u32, 900), try lifeOf(world));
    try world.tmp.dir.deleteFile(testing.io, "ZZZPSTools/run.lock");
    try testing.expectEqual(@as(u32, 0), try lifeOf(world));
}

/// The one of `use`'s entries labelled `label`.
fn entryOf(use: std.json.Value, label: []const u8) !std.json.Value {
    for (get(use, "entries").array.items) |entry| if (std.mem.eql(u8, get(entry, "label").string, label)) return entry;
    return error.NoSuchEntry;
}

test "an open row: the entries, already here and the warning" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withRotations(a);
    defer world.deinit();
    try saved(a, world, &.{ .{ 9, 99001 }, .{ 11, 12345 }, .{ 16, 9905521 } });

    // The page sends the other tab's open rows too.
    const got = try viewOf(world, "{\"open\":[99001,98001,99060,990541]}");
    const open = get(try rowOf(got, 99001), "open");
    try expectKeys(&.{ "uses", "note", "parts" }, open);
    try testing.expectEqualStrings("This is for everyone on the server. It isn't in the game until you log out and in again, and Kick does the logging out. The server keeps it when it stops cleanly: with Stop servers, or when you close the game or this window. It's lost if the servers crash.", get(open, "note").string);
    const uses = get(open, "uses").array.items;
    try testing.expectEqual(@as(usize, 2), uses.len);
    for (uses) |use| try testing.expectEqualStrings("Already in use here", get(use, "already").string);

    const normal = uses[0];
    try expectKeys(&.{ "target", "label", "button", "already", "entries" }, normal);
    try testing.expectEqual(@as(i64, 99001), get(normal, "target").integer);
    try testing.expectEqualStrings("Use for", get(normal, "label").string);
    try testing.expectEqualStrings("Use this rotation", get(normal, "button").string);
    try testing.expectEqual(@as(usize, 3), get(normal, "entries").array.items.len);
    const first = try entryOf(normal, "Trials 1");
    try expectKeys(&.{ "value", "label", "here", "warning" }, first);
    try testing.expectEqualStrings("boss_challenge_trial_1", get(first, "value").string);
    try testing.expect(get(first, "here").bool);
    try testing.expect(get(first, "warning") == .null);
    const second = try entryOf(normal, "Trials 2");
    try testing.expect(!get(second, "here").bool);
    try testing.expectEqualStrings("Trials 1 already uses this rotation. The game only shows a rotation once, so Trials 2 may stay empty until that changes.", get(second, "warning").string);

    // Nobody has the hard mode, and only Adversity 1 takes it.
    const hard = uses[1];
    try testing.expectEqual(@as(i64, 99002), get(hard, "target").integer);
    try testing.expectEqualStrings("Hard mode for", get(hard, "label").string);
    try testing.expectEqualStrings("Use hard mode", get(hard, "button").string);
    try testing.expectEqual(@as(usize, 1), get(hard, "entries").array.items.len);
    const adversity = try entryOf(hard, "Adversity 1");
    try testing.expectEqualStrings("boss_challenge_adversity_1", get(adversity, "value").string);
    try testing.expect(!get(adversity, "here").bool);
    try testing.expect(get(adversity, "warning") == .null);

    // What's inside is only for the rows asked for.
    const parts = get(open, "parts").array.items;
    try testing.expectEqual(@as(usize, 2), parts.len);
    try testing.expectEqualStrings("Hard mode", get(parts[1], "title").string);
    try testing.expectEqual(@as(usize, 0), get(get(try rowOf(got, 99060), "open"), "parts").array.items.len);
    try testing.expect(get(try rowOf(got, 990551), "open") == .null);
    try testing.expect(get(try rowOf(got, 97001), "open") == .null);

    // The build has only 990541's hard mode: that's all there is to use, and its server name isn't the normal boss's.
    const only_hard = get(try rowOf(got, 990541), "open");
    try testing.expectEqual(@as(usize, 1), get(only_hard, "uses").array.items.len);
    try testing.expectEqual(@as(i64, 990542), get(get(only_hard, "uses").array.items[0], "target").integer);
    const card = get(get(only_hard, "parts").array.items[0], "cards").array.items[0];
    try testing.expectEqualStrings("Unknown boss", get(get(card, "pic"), "name").string);

    const shiyu = get(try rowOf(try viewOf(world, "{\"tab\":\"shiyu\",\"open\":[98001]}"), 98001), "open");
    try testing.expectEqual(@as(usize, 1), get(shiyu, "uses").array.items.len);
    try testing.expectEqual(@as(usize, 3), get(get(shiyu, "uses").array.items[0], "entries").array.items.len);
    try testing.expectEqualStrings("Floor 5", get(get(shiyu, "parts").array.items[0], "title").string);
}

/// `info` as the world's game info.
fn keepInfo(a: std.mem.Allocator, world: *World, info: gameinfo.Info) !void {
    var root = try world.tmp.dir.openDir(testing.io, "ZZZPSTools", .{});
    defer root.close(testing.io);
    try gameinfo.save(a, testing.io, root, info);
}

/// 98003 is nanoka's, live now, and in no table.
fn withAbsent(a: std.mem.Allocator, world: *World) !void {
    var info = try testInfo(a);
    try info.rotations.map.put(a, "98003", .{ .kind = .shiyu, .name = "Node", .begin = "2026-12-02 04:00:00", .end = "2026-12-16 03:59:59", .live = true });
    try info.details.map.put(a, "98003", try nanoka.readDetails(a, .shiyu, 98003, @import("../testing.zig").nanoka.details_98002, .{}));
    try keepInfo(a, world, info);
}

test "a rotation the build lacks is listed and marked, with nothing to use" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withRotations(a);
    defer world.deinit();
    try withAbsent(a, world);
    // A left-over ID for it is still left over.
    try saved(a, world, &.{.{ 1, 98003 }});

    const got = try viewOf(world, "{\"tab\":\"shiyu\",\"open\":[98003,98002]}");
    try testing.expectEqualStrings("98003 98002 98001 96001 ", try rowIds(a, got));
    const row = try rowOf(got, 98003);
    try expectText("Not in this game version", get(row, "absent"));
    try testing.expect(get(row, "in_use") == .null);
    try testing.expectEqualStrings("Active (live)", get(get(row, "status"), "text").string);
    try testing.expectEqualStrings("Test Mote, Test Wisp", try bossNames(a, row));
    const open = get(row, "open");
    try testing.expectEqual(@as(usize, 0), get(open, "uses").array.items.len);
    try testing.expectEqualStrings("The server doesn't have this rotation, so you can look at it but not use it.", get(open, "note").string);
    try testing.expectEqual(@as(usize, 1), get(open, "parts").array.items.len);
    const theirs = try rowOf(got, 98002);
    try testing.expect(get(theirs, "absent") == .null);
    try testing.expectEqual(@as(usize, 1), get(get(theirs, "open"), "uses").array.items.len);

    // Found like the rest.
    try testing.expectEqualStrings("98003 98002 ", try rowIds(a, try viewOf(world, "{\"tab\":\"shiyu\",\"q\":\"mite\"}")));
    try testing.expectEqualStrings("98003 98002 ", try rowIds(a, try viewOf(world, "{\"tab\":\"shiyu\",\"status\":\"active\"}")));
    // The other tab has none of it.
    try testing.expectEqualStrings("99060 990551 990541 99001 97001 ", try rowIds(a, try viewOf(world, "{}")));
}

test "a rotation the build lacks can't be sent from its row" {
    var b: actions.Bench = undefined;
    try startBench(&b);
    defer b.deinit();
    try withAbsent(b.arena.allocator(), b.world);
    try useRow(&b, "hadal_zone_scheduled_1", 98003);
    try testing.expectEqualStrings(failed_changed, try b.changed());
    try testing.expectEqualStrings("", try b.commands());
}

/// The words of the buffs to pick in the first part of an open row, joined by "|".
fn pickTexts(a: std.mem.Allocator, got: std.json.Value, id: i64) ![]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const block = get(get(get(try rowOf(got, id), "open"), "parts").array.items[0], "blocks").array.items[0];
    for (get(block, "buffs").array.items) |buff| {
        const title = get(buff, "title");
        const text = get(buff, "text").array.items;
        try out.append(a, try std.mem.concat(a, u8, &.{ if (title == .null) "" else title.string, ":", if (text.len == 0) "" else get(text[0], "text").string }));
    }
    return std.mem.join(a, "|", out.items);
}

test "a buff's text is endgame.moe's while its rotation is in testing, and never a code" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withRotations(a);
    defer world.deinit();
    var info = try testInfo(a);
    const picks = [_]gameinfo.Buff{
        .{ .id = 11, .title = "Old Name", .text = &.{.{ .text = "Old text." }} },
        .{ .id = 12, .text = &.{.{ .text = "12_Description" }} },
        .{ .id = 13, .title = "Named", .text = &.{.{ .text = "13_Description" }} },
        // Blank everywhere, so it's left out.
        .{ .id = 14 },
        // Kept before buffs had their IDs.
        .{ .text = &.{.{ .text = "15_Description" }} },
    };
    const mode = [_]gameinfo.Mode{.{ .id = 1, .hard = false, .stages = &.{.{ .boss = .{ .name = "Test Golem" } }}, .picks = &picks }};
    const texts: gameinfo.RotationTexts = .{ .version = "9.9.9+7", .buffs = &.{ .{ .id = 11, .title = "New Name", .text = &.{.{ .text = "New text." }} }, .{ .id = 12, .text = &.{.{ .text = "Its text." }} } } };
    // 990551's dates are a test's, 990541's the game's own.
    for ([_][]const u8{ "990551", "990541" }) |id| {
        try info.details.map.put(a, id, .{ .format = gameinfo.details_format, .modes = &mode });
        try info.texts.rotations.map.put(a, id, texts);
    }
    try keepInfo(a, world, info);

    const got = try viewOf(world, "{\"open\":[990551,990541]}");
    const none = "There's no English text for this buff yet.";
    try testing.expectEqualStrings("New Name:New text.|:Its text.|Named:" ++ none ++ "|:" ++ none, try pickTexts(a, got, 990551));
    try testing.expectEqualStrings("Old Name:Old text.|:" ++ none ++ "|Named:" ++ none ++ "|:" ++ none, try pickTexts(a, got, 990541));
}

test "the server's names are only for the mode they came from" {
    const normal = [_]gameinfo.Mode{.{ .id = 1, .hard = false }};
    const hard = [_]gameinfo.Mode{.{ .id = 2, .hard = true }};
    const from_normal: rotations.Row = .{ .id = 1, .rotation = null, .normal = 1, .hard = 2, .names = &.{"OfficialName_Monster_HollowVenger"} };
    var from_hard = from_normal;
    from_hard.normal = null;
    try testing.expectEqual(@as(usize, 1), layersFor(from_normal, .{ .modes = &(hard ++ normal) }).len);
    try testing.expectEqual(@as(usize, 0), layersFor(from_normal, .{ .modes = &hard }).len);
    try testing.expectEqual(@as(usize, 1), layersFor(from_hard, .{ .modes = &hard }).len);
    try testing.expectEqual(@as(usize, 0), layersFor(from_hard, .{ .modes = &(hard ++ normal) }).len);
}

test "no game info" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withRotations(a);
    defer world.deinit();
    try world.tmp.dir.deleteFile(testing.io, "ZZZPSTools/gameinfo.json");
    try saved(a, world, &.{.{ 9, 99001 }});

    const got = try viewOf(world, "{\"open\":[99060,9905521]}");
    try testing.expectEqualStrings("99060 9905521 9905511 9905421 99002 99001 97001 ", try rowIds(a, got));
    for (rowsOf(got)) |row| {
        try testing.expectEqualStrings("Deadly Assault", get(row, "name").string);
        try testing.expect(get(row, "status") == .null);
        try testing.expect(get(row, "dates") == .null);
        try testing.expect(get(row, "hard") == .null);
    }
    const row = try rowOf(got, 99060);
    try testing.expectEqualStrings("Hollow Venger", try bossNames(a, row));
    const boss = get(row, "bosses").array.items[0];
    try testing.expectEqualStrings("H", get(get(boss, "pic"), "letter").string);
    try testing.expect(get(get(boss, "pic"), "picture") == .null);
    try testing.expectEqual(@as(usize, 0), get(boss, "weak").array.items.len);
    try testing.expectEqualStrings("No details for this one yet, so these names come from the server.", get(row, "note").string);
    const uses = get(get(row, "open"), "uses").array.items;
    try testing.expectEqual(@as(usize, 1), uses.len);
    try testing.expectEqual(@as(i64, 99060), get(uses[0], "target").integer);
    try testing.expectEqual(@as(usize, 3), get(uses[0], "entries").array.items.len);
    try testing.expectEqual(@as(usize, 0), get(get(row, "open"), "parts").array.items.len);
    // Until its rotation's details are here, a hard mode is a row of its own.
    const hard = get(get(try rowOf(got, 9905521), "open"), "uses").array.items;
    try testing.expectEqual(@as(usize, 1), hard.len);
    try testing.expectEqualStrings("Use hard mode", get(hard[0], "button").string);
    try testing.expectEqualStrings("In use: Trials 1", get(try rowOf(got, 99001), "in_use").string);
    try testing.expectEqualStrings("99060 9905521 9905421 97001 ", try rowIds(a, try viewOf(world, "{\"q\":\"venger\"}")));

    // The server has no name for this one's boss either.
    const nameless = try rowOf(got, 99001);
    try testing.expectEqual(@as(usize, 0), get(nameless, "bosses").array.items.len);
    try testing.expectEqualStrings("No details for this one yet.", get(nameless, "note").string);

    const shiyu = try viewOf(world, "{\"tab\":\"shiyu\"}");
    try testing.expectEqualStrings("98002 98001 96001 ", try rowIds(a, shiyu));
    for (rowsOf(shiyu)) |one| {
        try testing.expectEqualStrings("No details for this one yet.", get(one, "note").string);
        try testing.expectEqual(@as(usize, 0), get(one, "bosses").array.items.len);
    }
}

test "no table, nothing set up, and odd args" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withRotations(a);
    defer world.deinit();
    const lane = &changes.idle_for_tests;

    for ([_][]const u8{
        "[]",
        "{\"loudest\":true}",
        "{\"uid\":666}",
        "{\"q\":1}",
        "{\"tab\":\"training\"}",
        "{\"tab\":null}",
        "{\"status\":\"live\"}",
        "{\"status\":1}",
        "{\"open\":99001}",
        "{\"open\":[\"99001\"]}",
        "{\"open\":[99001.5]}",
        "{\"open\":[-1]}",
        "{\"open\":[99999999999]}",
    }) |args| try testing.expectError(error.NotUnderstood, view(characterscreen.lookAt(world, lane), try parsed(a, args)));
    // Nothing sent is everything at its default.
    try testing.expectEqualStrings("99060 990551 990541 99001 97001 ", try rowIds(a, try viewOf(world, "null")));

    // Without the table nothing can be told to be left over, so nothing is marked.
    try saved(a, world, &.{ .{ 9, 99001 }, .{ 10, 12345 }, .{ 11, 990011 } });
    try std.Io.Dir.cwd().deleteFile(testing.io, try sourcePath(a, world, zones_file));
    const got = try viewOf(world, "{\"q\":\"golem\"}");
    try testing.expectEqual(@as(usize, 0), rowsOf(got).len);
    try testing.expectEqualStrings("This build's rotations couldn't be read. You can still use one by its ID.", get(got, "empty").string);
    try testing.expectEqual(@as(usize, 4), get(get(got, "by_id"), "entries").array.items.len);
    try expectSet(&.{
        .{ .entrance = "boss_challenge_trial_1", .name = "Trials 1", .id = "99001" },
        .{ .entrance = "boss_challenge_trial_2", .name = "Trials 2", .id = "12345" },
        .{ .entrance = "boss_challenge_trial_3", .name = "Trials 3", .id = "99001", .hover = "The server's own ID for it is 990011." },
        .{ .entrance = "boss_challenge_adversity_1", .name = "Adversity 1", .id = "\u{2014}" },
    }, got);

    const bare = try World.init(a);
    defer bare.deinit();
    try testing.expectError(error.NotSetUp, view(characterscreen.lookAt(bare, lane), .null));
}

/// `test_zones` with Trials 2's own copy of 99001.
const zones_with_copy = test_zones[0 .. test_zones.len - 1] ++
    "    .{ .zone_id = 990011, .name = \"990011_LayerName1\", .layer_index = 1, .entrance_id = 10 },\n}";

/// The lane on `withRotations`' world and `zones_with_copy`.
fn startBench(b: *actions.Bench) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try b.init(&.{try characterscreen.usualSave(arena.allocator())});
    errdefer b.deinit();
    const a = b.arena.allocator();
    try addRotations(a, b.world);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try sourcePath(a, b.world, zones_file), .data = zones_with_copy });
    runs(b, &servers_running);
}

/// What runs, for the change and for the view.
fn runs(b: *actions.Bench, processes: []const win.Process) void {
    b.system.others = processes;
    b.world.system.others = processes;
}

/// A row's Use, the way the window sends it: through `useArgs`, then the lane.
fn useRow(b: *actions.Bench, entrance: []const u8, id: u32) !void {
    const a = b.arena.allocator();
    const page = try std.fmt.allocPrint(a, "{{\"entrance\":\"{s}\",\"id\":{d}}}", .{ entrance, id });
    try b.send(use_change, try useArgs(a, try parsed(a, page)));
}

/// The ID box's Use.
fn useTyped(b: *actions.Bench, entrance: []const u8, text: []const u8) !void {
    const a = b.arena.allocator();
    const page = try std.fmt.allocPrint(a, "{{\"entrance\":\"{s}\",\"text\":\"{s}\"}}", .{ entrance, text });
    try b.send(use_change, try typedArgs(a, try parsed(a, page)));
}

/// The last command the server got.
fn lastCommand(b: *actions.Bench) []const u8 {
    const all = b.ctl.commands.items;
    return if (all.len == 0) "" else all[all.len - 1];
}

/// What Currently set shows for the entry labelled `label`.
fn setFor(b: *actions.Bench, label: []const u8) ![]const u8 {
    for (get(get(try viewFrom(b.world, &b.lane, "{}"), "set"), "rows").array.items) |row| {
        if (std.mem.eql(u8, get(row, "name").string, label)) return get(row, "id").string;
    }
    return error.NoSuchEntry;
}

const ok_changed = "{\"screen\":\"rotations\",\"ok\":true}";
const failed_changed = "{\"screen\":\"rotations\",\"ok\":false}";

test "the note under Use says when the game shows it, per server" {
    try testing.expectEqualStrings("This is for everyone on the server. It isn't in the game until you log out and in again, and Kick does the logging out. The server keeps it when it stops cleanly: with Stop servers, or when you close the game or this window. It's lost if the servers crash.", useNote(.battlestats));
    try testing.expectEqualStrings(useNote(.battlestats), useNote(.remielle));
    const live = "This is for everyone on the server. It shows in the game straight away. The server keeps it when it stops cleanly: with Stop servers, or when you close the game or this window. It's lost if the servers crash.";
    try testing.expectEqualStrings(live, useNote(.kaysanrooms));
    try testing.expectEqualStrings(live, useNote(.kaysanrooms_no_voices));
}

test "the line after Use says when the game shows it, per server" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("Shiyu Defense: Critical Node 2 now uses 98002. The game shows it after logging in again, and the server keeps it when it stops cleanly.", try usedLine(a, .battlestats, "Shiyu Defense: Critical Node 2", 98002));
    try testing.expectEqualStrings("Shiyu Defense: Critical Node 2 now uses 98002. The game shows it after logging in again, and the server keeps it when it stops cleanly.", try usedLine(a, .remielle, "Shiyu Defense: Critical Node 2", 98002));
    try testing.expectEqualStrings("Shiyu Defense: Critical Node 2 now uses 98002. The game shows it straight away, and the server keeps it when it stops cleanly.", try usedLine(a, .kaysanrooms, "Shiyu Defense: Critical Node 2", 98002));
    try testing.expectEqualStrings("Shiyu Defense: Critical Node 2 now uses 98002. The game shows it straight away, and the server keeps it when it stops cleanly.", try usedLine(a, .kaysanrooms_no_voices, "Shiyu Defense: Critical Node 2", 98002));
}

test "Use sends the rotation, and says when it shows" {
    var b: actions.Bench = undefined;
    try startBench(&b);
    defer b.deinit();
    const a = b.arena.allocator();
    {
        var root = try b.world.tmp.dir.openDir(testing.io, "ZZZPSTools", .{});
        defer root.close(testing.io);
        try state_mod.rememberUid(a, testing.io, root, 777);
    }

    try useRow(&b, "boss_challenge_trial_1", 99001);
    try testing.expectEqualStrings("mod-hadal-entrance boss_challenge_trial_1 99001", try b.commands());
    try actions.expectShown(try b.shown(), " Deadly Assault Trials 1 now uses 99001. The game shows it after logging in again, and the server keeps it when it stops cleanly.\n");
    try testing.expectEqualStrings(ok_changed, try b.changed());
    try testing.expectEqual(@as(usize, 0), b.page.count("{\"event\":\"error\","));
    // It's for everyone, so no player is kept.
    try testing.expectEqual(@as(?u32, 777), (try b.world.state()).answers.last_uid);

    const got = try viewFrom(b.world, &b.lane, "{}");
    try testing.expectEqualStrings("99001", try setFor(&b, "Trials 1"));
    try testing.expectEqualStrings("In use: Trials 1", get(try rowOf(got, 99001), "in_use").string);

    // Its hard mode, for the entry that takes it, and the other tab's.
    try useRow(&b, "boss_challenge_adversity_1", 99002);
    try testing.expectEqualStrings("mod-hadal-entrance boss_challenge_adversity_1 99002", lastCommand(&b));
    try useRow(&b, "hadal_zone_scheduled_2", 98002);
    try testing.expectEqualStrings("mod-hadal-entrance hadal_zone_scheduled_2 98002", lastCommand(&b));
    try actions.expectShown(try b.shown(), " Shiyu Defense: Critical Node 2 now uses 98002.");

    // With no game info the rows are the build's own zones.
    try b.world.tmp.dir.deleteFile(testing.io, "ZZZPSTools/gameinfo.json");
    try useRow(&b, "boss_challenge_trial_3", 9905511);
    try testing.expectEqualStrings("mod-hadal-entrance boss_challenge_trial_3 9905511", lastCommand(&b));
    try actions.expectShown(try b.shown(), " Deadly Assault Trials 3 now uses 9905511.");
}

test "the entry's own copy is sent, and the rotation is named" {
    var b: actions.Bench = undefined;
    try startBench(&b);
    defer b.deinit();

    try useRow(&b, "boss_challenge_trial_2", 99001);
    try testing.expectEqualStrings("mod-hadal-entrance boss_challenge_trial_2 990011", try b.commands());
    try actions.expectShown(try b.shown(), " Deadly Assault Trials 2 now uses 99001.");
    try testing.expectEqualStrings("99001", try setFor(&b, "Trials 2"));

    // The build has no 990551, only another entry's copy of it.
    try useRow(&b, "boss_challenge_trial_2", 990551);
    try testing.expectEqualStrings("mod-hadal-entrance boss_challenge_trial_2 9905511", lastCommand(&b));
    try actions.expectShown(try b.shown(), " Deadly Assault Trials 2 now uses 990551.");
}

test "a rotation another entry has is sent, with the warning" {
    var b: actions.Bench = undefined;
    try startBench(&b);
    defer b.deinit();
    // Trials 3 holds a left-over copy of 99060, which the build has.
    try saved(b.arena.allocator(), b.world, &.{ .{ 9, 99001 }, .{ 11, 990609 } });
    const warning = " already uses this rotation.";

    try useRow(&b, "boss_challenge_trial_2", 99001);
    try testing.expectEqualStrings("mod-hadal-entrance boss_challenge_trial_2 990011", try b.commands());
    try actions.expectShown(try b.shown(), " and the server keeps it when it stops cleanly.\n15:15:17 Trials 1 already uses this rotation. The game only shows a rotation once, so Trials 2 may stay empty until that changes.\n");
    // Only a line: no card, and it went through.
    try testing.expectEqualStrings(ok_changed, try b.changed());
    try testing.expectEqual(@as(usize, 0), b.page.count("{\"event\":\"error\","));

    // Trials 1 had it itself, and a left-over ID is nobody's rotation.
    try useRow(&b, "boss_challenge_trial_1", 99001);
    try useRow(&b, "boss_challenge_trial_1", 99060);
    try testing.expectEqualStrings("mod-hadal-entrance boss_challenge_trial_1 99060", lastCommand(&b));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, try b.shown(), warning));

    // Only Trials 2 has 99001 now, by its copy.
    try useTyped(&b, "boss_challenge_trial_3", "99001");
    try actions.expectShown(try b.shown(), " Trials 2 already uses this rotation. The game only shows a rotation once, so Trials 3 may stay empty until that changes.\n");
}

test "what the ID box takes" {
    var b: actions.Bench = undefined;
    try startBench(&b);
    defer b.deinit();
    const a = b.arena.allocator();

    const cases = [_]struct { entrance: []const u8 = "boss_challenge_trial_1", text: []const u8, sent: []const u8, named: []const u8 }{
        .{ .text = " 99001 ", .sent = "99001", .named = "99001" },
        // Trials 2's copy, as typed, though Trials 1 has the rotation itself.
        .{ .text = "990011", .sent = "990011", .named = "99001" },
        // The build has it only as a copy.
        .{ .entrance = "boss_challenge_trial_2", .text = "990551", .sent = "9905511", .named = "990551" },
        // Left over: as typed, though the build has its rotation.
        .{ .text = "990609", .sent = "990609", .named = "990609" },
    };
    for (cases) |case| {
        try useTyped(&b, case.entrance, case.text);
        try testing.expectEqualStrings(try std.fmt.allocPrint(a, "mod-hadal-entrance {s} {s}", .{ case.entrance, case.sent }), lastCommand(&b));
        const lines = try b.shown();
        const last = lines[if (std.mem.lastIndexOfScalar(u8, lines[0 .. lines.len - 1], '\n')) |at| at + 1 else 0..];
        try actions.expectShown(last, try std.fmt.allocPrint(a, " now uses {s}. ", .{case.named}));
    }

    // One the build doesn't know is the server's to refuse.
    const before = b.lane.sent.values.items.len;
    b.ctl.refusal = "\x1b[31merror\x1b[0m: error: invalid_parameter (0)\n";
    try useTyped(&b, "boss_challenge_trial_3", "12345");
    try testing.expectEqualStrings("mod-hadal-entrance boss_challenge_trial_3 12345", lastCommand(&b));
    try testing.expectEqualStrings("The server rejected this value, so nothing was changed.", try b.card());
    try testing.expectEqualStrings(failed_changed, try b.changed());
    try testing.expectEqual(before, b.lane.sent.values.items.len);
    try testing.expect(std.mem.indexOf(u8, try b.shown(), "12345") == null);
    b.ctl.refusal = null;

    // With the build's table unreadable, the box still works.
    try std.Io.Dir.cwd().deleteFile(testing.io, try sourcePath(a, b.world, zones_file));
    try useTyped(&b, "boss_challenge_trial_3", "990011");
    try testing.expectEqualStrings("mod-hadal-entrance boss_challenge_trial_3 990011", lastCommand(&b));
    try testing.expectEqualStrings("99001", try setFor(&b, "Trials 3"));

    const sent = b.ctl.commands.items.len;
    for ([_][]const u8{ "", "  ", "+5", "1_0", "99001x", "-1", "99999999999", "9 9", "0x10" }) |text| {
        try testing.expectError(error.NoRotationId, useTyped(&b, "boss_challenge_trial_1", text));
    }
    try testing.expectEqual(sent, b.ctl.commands.items.len);
}

test "what was sent counts while the same servers run" {
    var b: actions.Bench = undefined;
    try startBench(&b);
    defer b.deinit();
    const a = b.arena.allocator();
    try saved(a, b.world, &.{.{ 9, 97001 }});

    try useRow(&b, "boss_challenge_trial_1", 99001);
    try testing.expectEqualStrings("99001", try setFor(&b, "Trials 1"));

    // They crash, and are started again with another helper.
    try servedBy(a, b.world, "902");
    runs(&b, &.{.{ .pid = 902, .name = "ZZZPSTools.exe" }});
    try testing.expectEqualStrings("97001", try setFor(&b, "Trials 1"));
    try useRow(&b, "boss_challenge_trial_1", 99060);
    try testing.expectEqualStrings("99060", try setFor(&b, "Trials 1"));

    // Those end while their `run` waits for the game: nothing is kept for them.
    const kept = b.lane.sent.values.items.len;
    runs(&b, &.{.{ .pid = 900, .name = "ZZZPSTools.exe" }});
    try testing.expectEqualStrings("97001", try setFor(&b, "Trials 1"));
    try useRow(&b, "boss_challenge_trial_2", 99001);
    try testing.expectEqual(kept, b.lane.sent.values.items.len);

    runs(&b, &.{});
    try testing.expectEqualStrings("97001", try setFor(&b, "Trials 1"));
}

/// Helper 901's servers end while the command is being sent, and helper 902's are started.
fn restarted(context: *anyopaque) anyerror!void {
    const b: *actions.Bench = @ptrCast(@alignCast(context));
    try servedBy(b.arena.allocator(), b.world, "902");
    runs(b, &.{.{ .pid = 902, .name = "ZZZPSTools.exe" }});
}

test "what was sent is for the servers running once it was sent" {
    var b: actions.Bench = undefined;
    try startBench(&b);
    defer b.deinit();
    try saved(b.arena.allocator(), b.world, &.{.{ 9, 97001 }});

    b.ctl.on_command = .{ .context = &b, .call = &restarted };
    try useRow(&b, "boss_challenge_trial_1", 99001);
    try testing.expectEqualStrings("99001", try setFor(&b, "Trials 1"));
}

fn cannotAsk(context: *anyopaque) anyerror!void {
    const b: *actions.Bench = @ptrCast(@alignCast(context));
    b.system.processes_fail = true;
}

test "what was sent can't be kept: only the log says so" {
    var b: actions.Bench = undefined;
    try startBench(&b);
    defer b.deinit();
    const a = b.arena.allocator();

    // There's no memory for it.
    b.lane.sent.gpa = testing.failing_allocator;
    try useRow(&b, "boss_challenge_trial_1", 99001);
    b.lane.sent.gpa = testing.allocator;
    try testing.expectEqualStrings(ok_changed, try b.changed());

    // Windows doesn't say which servers run.
    b.ctl.on_command = .{ .context = &b, .call = &cannotAsk };
    try useRow(&b, "boss_challenge_trial_1", 99060);
    try testing.expectEqualStrings(ok_changed, try b.changed());

    try testing.expectEqual(@as(usize, 2), b.ctl.commands.items.len);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, try b.shown(), " now uses "));
    try testing.expect(std.mem.indexOf(u8, try b.shown(), "not kept") == null);
    try testing.expectEqual(@as(usize, 0), b.page.count("{\"event\":\"error\","));
    const log = try b.world.tmp.dir.readFileAlloc(testing.io, "ZZZPSTools/ZZZPSTools.log", a, .unlimited);
    for ([_][]const u8{ "rotation sent not kept: OutOfMemory", "rotation sent not kept: SystemResources" }) |line| {
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, line));
    }
}

test "Use takes only what the view offers" {
    var b: actions.Bench = undefined;
    try startBench(&b);
    defer b.deinit();
    const a = b.arena.allocator();

    for ([_][]const u8{
        "null",
        "[]",
        "{}",
        "{\"entrance\":\"boss_challenge_trial_1\"}",
        "{\"id\":99001}",
        "{\"entrance\":9,\"id\":99001}",
        "{\"entrance\":\"boss_challenge_trial_1\",\"id\":\"99001\"}",
        "{\"entrance\":\"boss_challenge_trial_1\",\"id\":-1}",
        "{\"entrance\":\"boss_challenge_trial_1\",\"id\":99001,\"uid\":\"666\"}",
        "{\"entrance\":\"boss_challenge_trial_1\",\"text\":\"99001\"}",
    }) |text| try testing.expectError(error.NotUnderstood, useArgs(a, try parsed(a, text)));
    for ([_][]const u8{
        "null",
        "{\"entrance\":\"boss_challenge_trial_1\"}",
        "{\"text\":\"99001\"}",
        "{\"entrance\":\"boss_challenge_trial_1\",\"text\":99001}",
        "{\"entrance\":null,\"text\":\"99001\"}",
        // Before the ID is looked at.
        "{\"entrance\":\"boss_challenge_trial_1\",\"text\":\"\",\"uid\":\"666\"}",
    }) |text| try testing.expectError(error.NotUnderstood, typedArgs(a, try parsed(a, text)));

    // Every other value is checked against the build.
    const not_offered = [_]struct { []const u8, u32 }{
        .{ "boss_challenge_adversity_2", 99002 },
        .{ "free_training", 99001 },
        .{ "boss_challenge_trial_9", 99001 },
        .{ "boss_challenge_trial_1", 12345 },
        // A copy isn't a row, nor is a mode the other entries take or the other tab's rotation.
        .{ "boss_challenge_trial_2", 990011 },
        .{ "boss_challenge_trial_1", 99002 },
        .{ "boss_challenge_adversity_1", 99001 },
        .{ "boss_challenge_trial_1", 98002 },
    };
    const understood_not = "Something unexpected went wrong. If it keeps happening, report it with this code: NotUnderstood";
    for (not_offered) |one| {
        try useRow(&b, one[0], one[1]);
        try testing.expectEqualStrings(understood_not, try b.card());
        try testing.expectEqualStrings(failed_changed, try b.changed());
    }
    for ([_][]const u8{ "boss_challenge_adversity_2", "free_training", "boss_challenge_trial_9" }) |entrance| {
        try useTyped(&b, entrance, "99001");
        try testing.expectEqualStrings(understood_not, try b.card());
    }
    try testing.expectEqualStrings("", try b.commands());
    try testing.expectEqual(@as(usize, 0), b.lane.sent.values.items.len);
}
