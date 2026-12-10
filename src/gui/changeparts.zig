//! What every Change screen shares (gui-design spec 8): the ID box's rule, the Player UID line, the
//! filter chips, the tile type, the page's arguments, what a view reads, and marked text and hover
//! text. No window code here.

const std = @import("std");
const catalog = @import("../catalog.zig");
const gameinfo = @import("../gameinfo.zig");
const items = @import("../items.zig");
const marks = @import("../marks.zig");
const names_mod = @import("../names.zig");
const players = @import("../players.zig");
const servers = @import("../servers.zig");
const state_mod = @import("../state.zig");
const battlecard = @import("battlecard.zig");
const battlesscreen = @import("battlesscreen.zig");
const worker = @import("worker.zig");

pub const by_id_text = "Opened by ID. It isn't in this list yet.";
pub const no_uid_text = "Type the player's UID first.";

pub const Kind = enum { character, w_engine, disc_set };
pub const ById = union(enum) { listed: u32, opened: u32, refused: []const u8 };

fn what(kind: Kind) []const u8 {
    return switch (kind) {
        .character => "character",
        .w_engine => "W-Engine",
        .disc_set => "disc set",
    };
}

/// The ID box's rule (spec 8): a listed ID jumps; another in range opens by ID; else refused.
/// Ranges (`inRange`): character 1000-1999, W-Engine 10000-19999, disc set 100-654 or 10000-65499 (÷ 100).
/// `listed` and the result carry a disc set's set ID.
pub fn byId(allocator: std.mem.Allocator, kind: Kind, text: []const u8, listed: []const u32) !ById {
    const number = std.fmt.parseInt(u32, std.mem.trim(u8, text, " "), 10) catch
        return .{ .refused = try std.fmt.allocPrint(allocator, "Type the {s} ID as a number.", .{what(kind)}) };
    const id: ?u32 = if (!inRange(kind, number)) null else if (kind == .disc_set and number >= 10000) number / 100 else number;
    const found = id orelse
        return .{ .refused = try std.fmt.allocPrint(allocator, "The active build has no {s} with ID {d}.", .{ what(kind), number }) };
    for (listed) |one| if (one == found) return .{ .listed = found };
    return .{ .opened = found };
}

/// A set ID the server can hold: its disc IDs (set × 100 + 40 + slot) fit in 16 bits.
pub fn isSetId(id: u32) bool {
    return id >= 100 and id <= 654;
}

/// Whether the ID box's number is one `kind` can hold. A disc's ID is its set × 100 + 40 + its slot,
/// in 16 bits, so the server can't hold a set above 654 (`isSetId`).
pub fn inRange(kind: Kind, id: u32) bool {
    return switch (kind) {
        .character => id >= 1000 and id <= 1999,
        .w_engine => id >= 10000 and id <= 19999,
        .disc_set => isSetId(id) or (id >= 10000 and id <= 65499),
    };
}

/// The UID box: a number on this server → its username; a number not on it → "not on this server yet"; else null uid.
/// A player with no username kept: a uid, no name and no note.
pub const Uid = struct { uid: ?u32, name: ?[]const u8, note: ?[]const u8 };

pub const not_on_server_text = "not on this server yet";

/// The UID box's text as a number: spaces trimmed, then base 10; null when it isn't one.
pub fn parseUid(text: []const u8) ?u32 {
    return std.fmt.parseInt(u32, std.mem.trim(u8, text, " "), 10) catch null;
}

pub fn uidLine(allocator: std.mem.Allocator, text: []const u8, accounts: []const players.Player) !Uid {
    const number = parseUid(text) orelse return .{ .uid = null, .name = null, .note = null };
    for (accounts) |player| {
        if (player.uid == number) {
            const name = if (player.username) |n| try allocator.dupe(u8, n) else null;
            return .{ .uid = number, .name = name, .note = null };
        }
    }
    return .{ .uid = number, .name = null, .note = not_on_server_text };
}

/// A filter chip: `value` is what the game info holds for it, `label` what it shows, `icon` a
/// picture (filled per look by the screen; null in the static tables).
pub const Chip = struct { value: []const u8, label: []const u8, icon: ?[]const u8 };

const attribute_table = blk: {
    var out: [gameinfo.attributes.len]Chip = undefined;
    for (gameinfo.attributes, 0..) |name, i| out[i] = .{ .value = name, .label = name, .icon = null };
    const done = out;
    break :blk done;
};
pub const attribute_chips: []const Chip = &attribute_table;

pub const specialty_chips: []const Chip = &.{
    .{ .value = "Attack", .label = "Attack", .icon = null },
    .{ .value = "Stun", .label = "Stun", .icon = null },
    .{ .value = "Anomaly", .label = "Anomaly", .icon = null },
    .{ .value = "Support", .label = "Support", .icon = null },
    .{ .value = "Defense", .label = "Defense", .icon = null },
    .{ .value = "Rupture", .label = "Rupture", .icon = null },
    .{ .value = "Armorer", .label = "Armorer", .icon = null },
};

/// S and A, for characters.
pub const rarity_chips: []const Chip = &.{
    .{ .value = "S", .label = "S", .icon = null },
    .{ .value = "A", .label = "A", .icon = null },
};

/// S, A and B, for W-Engines.
pub const w_engine_rarity_chips: []const Chip = &.{
    .{ .value = "S", .label = "S", .icon = null },
    .{ .value = "A", .label = "A", .icon = null },
    .{ .value = "B", .label = "B", .icon = null },
};

/// A grid tile. `hover` is the text the page shows on hover; null means the name, as on Character.
pub const Tile = struct { id: u32, pic: battlecard.Pic, sub: ?[]const u8, locked: bool, hover: ?[]const u8 = null };

/// A row of an add form: the page draws it with parts.changeRow and starts it at `start`.
pub const FormRow = struct { key: []const u8, label: []const u8, kind: enum { seg, step }, min: u32, max: u32, start: u32 };

// ---- what the page sends ----

/// What a Change screen's view is asked for: the UID box, the search, the chips, the tile picked
/// and the ID box. Anything missing takes its default.
pub const Want = struct {
    uid: []const u8 = "",
    q: []const u8 = "",
    attribute: ?[]const u8 = null,
    specialty: ?[]const u8 = null,
    rarity: ?[]const u8 = null,
    selected: ?u32 = null,
    by_id: ?[]const u8 = null,
};

pub fn wantOf(args: std.json.Value) !Want {
    var out: Want = .{};
    const object = switch (args) {
        .null => return out,
        .object => |o| o,
        else => return error.NotUnderstood,
    };
    var it = object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "uid")) {
            out.uid = try stringOf(value);
        } else if (std.mem.eql(u8, key, "q")) {
            out.q = try stringOf(value);
        } else if (std.mem.eql(u8, key, "attribute")) {
            out.attribute = try maybeString(value);
        } else if (std.mem.eql(u8, key, "specialty")) {
            out.specialty = try maybeString(value);
        } else if (std.mem.eql(u8, key, "rarity")) {
            out.rarity = try maybeString(value);
        } else if (std.mem.eql(u8, key, "by_id")) {
            out.by_id = try maybeString(value);
        } else if (std.mem.eql(u8, key, "selected")) {
            out.selected = switch (value) {
                .null => null,
                .integer => |n| std.math.cast(u32, n) orelse return error.NotUnderstood,
                else => return error.NotUnderstood,
            };
        } else return error.NotUnderstood;
    }
    return out;
}

pub fn stringOf(value: std.json.Value) ![]const u8 {
    if (value != .string) return error.NotUnderstood;
    return value.string;
}

fn maybeString(value: std.json.Value) !?[]const u8 {
    return switch (value) {
        .null => null,
        .string => |s| s,
        else => error.NotUnderstood,
    };
}

/// The UID box's text as a UID. Anything but text is error.NotUnderstood; text that isn't a UID is error.NoUid.
pub fn uidArg(value: ?std.json.Value) !u32 {
    const text = value orelse return error.NotUnderstood;
    if (text != .string) return error.NotUnderstood;
    return parseUid(text.string) orelse error.NoUid;
}

pub fn numberArg(value: ?std.json.Value) !u32 {
    const number = value orelse return error.NotUnderstood;
    if (number != .integer) return error.NotUnderstood;
    return std.math.cast(u32, number.integer) orelse error.NotUnderstood;
}

// ---- what the look reads ----

/// What a Change screen's look reads: the active build, its names, game info, item tables and pictures.
pub const Build = struct {
    look: worker.Look,
    /// The ZZZPSTools folder, open for the look. `close` closes it.
    root: std.Io.Dir,
    selection: catalog.Entry,
    names: names_mod.Names,
    info: gameinfo.Info,
    tables: items.Lists,
    words: battlecard.Words,

    /// error.NotSetUp with nothing set up.
    pub fn open(look: worker.Look) !Build {
        const a = look.allocator;
        var root = try std.Io.Dir.cwd().openDir(look.io, look.layout.root, .{});
        errdefer root.close(look.io);
        const current = state_mod.load(a, look.io, root) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => state_mod.State{},
        };
        const active = current.active orelse return error.NotSetUp;
        const names = try names_mod.saved(a, look.io, root);
        const info = try gameinfo.load(a, look.io, root);
        const tables = try items.load(a, look.io, try look.layout.serverSource(a, look.io, active.selection), names);
        const cache = try a.create(battlesscreen.PictureCache);
        cache.* = .{ .allocator = a, .io = look.io, .root = root };
        return .{
            .look = look,
            .root = root,
            .selection = active.selection,
            .names = names,
            .info = info,
            .tables = tables,
            .words = .{ .names = names, .info = info, .pictures = cache.pictures(), .system = look.system },
        };
    }

    pub fn close(self: *Build) void {
        self.root.close(self.look.io);
    }
};

pub const UidOut = struct { name: ?[]const u8, note: ?[]const u8 };

/// The UID line, read as Play reads the box; a list of accounts that can't be read says nothing.
pub fn uidOut(build: Build, text: []const u8) !UidOut {
    const look = build.look;
    if (parseUid(text) == null) return .{ .name = null, .note = null };
    const accounts = servers.accounts(look.allocator, look.io, look.layout, build.selection) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .{ .name = null, .note = null },
    };
    const line = try uidLine(look.allocator, text, accounts);
    return .{ .name = line.name, .note = line.note };
}

pub const ChipOut = struct { value: []const u8, label: []const u8, icon: ?[]const u8, on: bool };

/// A chip table with the one picked on, and the attributes' pictures where kept.
pub fn chipsOf(build: Build, table: []const Chip, picked: ?[]const u8, with_icons: bool) ![]const ChipOut {
    const look = build.look;
    const a = look.allocator;
    const out = try a.alloc(ChipOut, table.len);
    for (table, out) |chip, *o| {
        var icon: ?[]const u8 = null;
        if (with_icons) if (try gameinfo.picture(a, look.io, build.root, .element, chip.value)) |name| {
            icon = try std.fmt.allocPrint(a, "/images/{s}", .{name});
        };
        o.* = .{ .value = chip.value, .label = chip.label, .icon = icon, .on = if (picked) |p| std.mem.eql(u8, p, chip.value) else false };
    }
    return out;
}

/// The search: `q` inside the name, any case. An empty `q` matches all.
pub fn nameHas(a: std.mem.Allocator, name: []const u8, q: []const u8) !bool {
    const lower = try std.ascii.allocLowerString(a, name);
    const wanted = try std.ascii.allocLowerString(a, q);
    return std.mem.indexOf(u8, lower, wanted) != null;
}

/// Whether a chip picked (null: none) fits a fact; a chip needs the game info's fact.
pub fn same(picked: ?[]const u8, fact: ?[]const u8) bool {
    const chip = picked orelse return true;
    const known = fact orelse return false;
    return std.mem.eql(u8, chip, known);
}

/// "Attack · S-rank", from what the game info knows: the facts it has, then the rarity.
pub fn factsLine(a: std.mem.Allocator, facts: []const ?[]const u8, rarity: ?[]const u8) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    for (facts) |fact| if (fact) |v| try parts.append(a, v);
    if (rarity) |v| try parts.append(a, try std.fmt.allocPrint(a, "{s}-rank", .{v}));
    return std.mem.join(a, " \u{b7} ", parts.items);
}

// ---- the game's marked text ----

/// The game's marked text for the page: `strong` for the game's white, any colour and terms;
/// `color` "#RRGGBB" for a colour other than white; `hover` a term's text.
pub const SpanOut = struct { text: []const u8, color: ?[]const u8, strong: bool, hover: ?[]const u8 };

pub fn spansOut(a: std.mem.Allocator, spans: []const marks.Span, terms: marks.Terms) ![]const SpanOut {
    const out = try a.alloc(SpanOut, spans.len);
    for (spans, out) |span, *o| {
        var color: ?[]const u8 = null;
        if (span.color) |c| {
            const rgb = if (c.len >= 7) c[0..7] else c;
            if (!std.ascii.eqlIgnoreCase(rgb, "#FFFFFF")) color = try std.ascii.allocUpperString(a, rgb);
        }
        var hover: ?[]const u8 = null;
        if (span.term) |id| {
            const key = try std.fmt.allocPrint(a, "{d}", .{id});
            if (terms.map.get(key)) |term| hover = term.desc;
        }
        o.* = .{ .text = span.text, .color = color, .strong = span.color != null or span.term != null, .hover = hover };
    }
    return out;
}

/// A set tile's hover: the name, then its bonus lines.
pub fn bonusHover(a: std.mem.Allocator, name: []const u8, set: gameinfo.DiscSet) ![]const u8 {
    return std.mem.concat(a, u8, &.{ name, try bonusLines(a, set) });
}

/// "2-piece: …" and "4-piece: …", a blank line before each; one with no text is left out, and a set
/// with neither gives "".
pub fn bonusLines(a: std.mem.Allocator, set: gameinfo.DiscSet) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const bonuses = [_]struct { label: []const u8, spans: []const marks.Span }{
        .{ .label = "2-piece: ", .spans = set.two },
        .{ .label = "4-piece: ", .spans = set.four },
    };
    for (bonuses) |bonus| {
        var text: std.ArrayList(u8) = .empty;
        for (bonus.spans) |span| try text.appendSlice(a, span.text);
        if (text.items.len == 0) continue;
        try out.appendSlice(a, "\n\n");
        try out.appendSlice(a, bonus.label);
        try out.appendSlice(a, text.items);
    }
    return out.items;
}

test "the ID box jumps, opens by ID or refuses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const listed = [_]u32{ 1331, 1100 };
    try std.testing.expectEqual(@as(u32, 1331), (try byId(a, .character, "1331", &listed)).listed);
    try std.testing.expectEqual(@as(u32, 1331), (try byId(a, .character, " 1331 ", &listed)).listed);
    try std.testing.expectEqual(@as(u32, 1999), (try byId(a, .character, "1999", &listed)).opened);
    try std.testing.expectEqualStrings("The active build has no character with ID 2011.", (try byId(a, .character, "2011", &listed)).refused);
    try std.testing.expectEqualStrings("Type the character ID as a number.", (try byId(a, .character, "Seth", &listed)).refused);
    try std.testing.expectEqualStrings("Type the W-Engine ID as a number.", (try byId(a, .w_engine, "", &.{})).refused);
    try std.testing.expectEqual(@as(u32, 14100), (try byId(a, .w_engine, "14100", &.{})).opened);
    try std.testing.expectEqualStrings("The active build has no W-Engine with ID 1331.", (try byId(a, .w_engine, "1331", &.{})).refused);
    const sets = [_]u32{343};
    try std.testing.expectEqual(@as(u32, 343), (try byId(a, .disc_set, "34300", &sets)).listed);
    try std.testing.expectEqual(@as(u32, 343), (try byId(a, .disc_set, "343", &sets)).listed);
    try std.testing.expectEqual(@as(u32, 344), (try byId(a, .disc_set, "34400", &sets)).opened);
    try std.testing.expectEqualStrings("The active build has no disc set with ID 50.", (try byId(a, .disc_set, "50", &sets)).refused);
}

test "the UID line names the player or says they aren't here" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const accounts = [_]players.Player{
        .{ .uid = 666, .username = "tester", .save = null },
        .{ .uid = 668, .username = null, .save = null },
    };
    const named = try uidLine(a, " 666 ", &accounts);
    try std.testing.expectEqual(@as(?u32, 666), named.uid);
    try std.testing.expectEqualStrings("tester", named.name.?);
    try std.testing.expect(named.note == null);
    const away = try uidLine(a, "667", &accounts);
    try std.testing.expectEqual(@as(?u32, 667), away.uid);
    try std.testing.expect(away.name == null);
    try std.testing.expectEqualStrings("not on this server yet", away.note.?);
    const bare = try uidLine(a, "668", &accounts);
    try std.testing.expect(bare.name == null and bare.note == null and bare.uid.? == 668);
    for ([_][]const u8{ "", "abc" }) |text| {
        const none = try uidLine(a, text, &accounts);
        try std.testing.expect(none.uid == null and none.name == null and none.note == null);
    }
}

test "the chip tables hold what the game info holds" {
    try std.testing.expectEqual(gameinfo.attributes.len, attribute_chips.len);
    try std.testing.expectEqualStrings("Ether", attribute_chips[4].value);
    try std.testing.expectEqual(@as(usize, 7), specialty_chips.len);
    try std.testing.expectEqualStrings("S", rarity_chips[0].value);
    for (attribute_chips) |chip| try std.testing.expect(chip.icon == null);
}

test "the ID box's ranges, at their edges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect((try byId(a, .character, "999", &.{})) == .refused);
    try std.testing.expectEqual(@as(u32, 1000), (try byId(a, .character, "1000", &.{})).opened);
    try std.testing.expectEqual(@as(u32, 1999), (try byId(a, .character, "1999", &.{})).opened);
    try std.testing.expect((try byId(a, .character, "2000", &.{})) == .refused);
    try std.testing.expect((try byId(a, .w_engine, "9999", &.{})) == .refused);
    try std.testing.expectEqual(@as(u32, 10000), (try byId(a, .w_engine, "10000", &.{})).opened);
    try std.testing.expectEqual(@as(u32, 19999), (try byId(a, .w_engine, "19999", &.{})).opened);
    try std.testing.expect((try byId(a, .w_engine, "20000", &.{})) == .refused);
    for ([_][]const u8{ "99", "655", "999", "1000", "9999", "65500", "99999" }) |text| {
        try std.testing.expect((try byId(a, .disc_set, text, &.{})) == .refused);
    }
    try std.testing.expectEqual(@as(u32, 100), (try byId(a, .disc_set, "100", &.{})).opened);
    try std.testing.expectEqual(@as(u32, 654), (try byId(a, .disc_set, "654", &.{})).opened);
    try std.testing.expectEqual(@as(u32, 100), (try byId(a, .disc_set, "10000", &.{})).opened);
    try std.testing.expectEqual(@as(u32, 654), (try byId(a, .disc_set, "65499", &.{})).opened);
    const sets = [_]u32{343};
    try std.testing.expectEqual(@as(u32, 343), (try byId(a, .disc_set, "34344", &sets)).listed);
    try std.testing.expectEqualStrings("Type the disc set ID as a number.", (try byId(a, .disc_set, "-5", &.{})).refused);
}

test "the game's marked text for the page" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var terms: marks.Terms = .{};
    try terms.map.put(a, "5", .{ .name = "Test Term", .desc = "Made-up." });
    const out = try spansOut(a, &.{
        .{ .text = "ATK +10%", .color = "#FFFFFF" },
        .{ .text = "pink", .color = "#FE437EFF" },
        .{ .text = "low", .color = "#ffffff" },
        .{ .text = "plain" },
        .{ .text = "Test Term", .term = 5 },
        .{ .text = "Other", .term = 6 },
    }, terms);
    try std.testing.expect(out[0].strong and out[0].color == null and out[0].hover == null);
    try std.testing.expect(out[1].strong);
    try std.testing.expectEqualStrings("#FE437E", out[1].color.?);
    try std.testing.expect(out[2].strong and out[2].color == null);
    try std.testing.expect(!out[3].strong and out[3].color == null and out[3].hover == null);
    try std.testing.expect(out[4].strong);
    try std.testing.expectEqualStrings("Made-up.", out[4].hover.?);
    try std.testing.expect(out[5].hover == null);
}

test "a set tile's hover" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const both: gameinfo.DiscSet = .{
        .two = &.{.{ .text = "ATK +10%." }},
        .four = &.{ .{ .text = "CRIT Rate " }, .{ .text = "+8%.", .color = "#FFFFFF" } },
    };
    try std.testing.expectEqualStrings("Velvet Arc\n\n2-piece: ATK +10%.\n\n4-piece: CRIT Rate +8%.", try bonusHover(a, "Velvet Arc", both));
    try std.testing.expectEqualStrings("Velvet Arc", try bonusHover(a, "Velvet Arc", .{}));
    try std.testing.expectEqualStrings("\n\n2-piece: ATK +10%.\n\n4-piece: CRIT Rate +8%.", try bonusLines(a, both));
    try std.testing.expectEqualStrings("", try bonusLines(a, .{}));
}

test "the W-Engine chips have B" {
    try std.testing.expectEqual(@as(usize, 3), w_engine_rarity_chips.len);
    try std.testing.expectEqualStrings("S", w_engine_rarity_chips[0].value);
    try std.testing.expectEqualStrings("A", w_engine_rarity_chips[1].value);
    try std.testing.expectEqualStrings("B", w_engine_rarity_chips[2].value);
    try std.testing.expectEqual(@as(usize, 2), rarity_chips.len);
}
