//! The rules the Shiyu Defense / Deadly Assault screen draws from: the server's calendar, which
//! nanoka rotation a server zone is, which ID Use sends, and the same-rotation warning.
const std = @import("std");
const gameinfo = @import("gameinfo.zig");
const items = @import("items.zig");
const names = @import("names.zig");

/// Under the ZZZPSTools folder.
pub const calendar_path = "data/Persistent/LocalStorage/CALENDAR.bin";

/// The server's file: a u32 version (0), then one u32 zone per entry number (0: none). Written only at a clean stop.
pub const Calendar = union(enum) { not_saved_yet, unreadable, set: []const u32 };

/// A file under 4 bytes, of a length that isn't a multiple of 4, or of another version is unreadable; a shorter
/// file (an older server's) gives the entries it has.
pub fn readCalendar(allocator: std.mem.Allocator, bytes: []const u8) !Calendar {
    if (bytes.len < 4 or bytes.len % 4 != 0) return .unreadable;
    if (std.mem.readInt(u32, bytes[0..4], .little) != 0) return .unreadable;
    const count = (bytes.len - 4) / 4;
    const zones = try allocator.alloc(u32, count);
    for (zones, 0..) |*zone, i| zone.* = std.mem.readInt(u32, bytes[4 + i * 4 ..][0..4], .little);
    return .{ .set = zones };
}

/// `calendar_path` under `root`. Only running out of memory is an error.
pub fn loadCalendar(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir) !Calendar {
    const bytes = root.readFileAlloc(io, calendar_path, allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.FileNotFound => return .not_saved_yet,
        else => return .unreadable,
    };
    defer allocator.free(bytes);
    return readCalendar(allocator, bytes);
}

/// What a server zone is on nanoka (spec 8): the rotation itself; a copy (`zone / 10` is the rotation);
/// a hard mode (a mode id inside a kept rotation's details); a copy of a hard mode; or nothing.
pub const Match = struct { rotation: ?u32 = null, mode: ?u32 = null, copy: bool = false };

fn listed(id: u32, info: gameinfo.Info) bool {
    return byId(gameinfo.Rotation, info.rotations, id) != null;
}

fn byId(comptime T: type, map: gameinfo.Map(T), id: u32) ?T {
    var buffer: [16]u8 = undefined;
    return map.map.get(std.fmt.bufPrint(&buffer, "{d}", .{id}) catch unreachable);
}

/// The kept rotation whose details hold `id` as a mode.
fn modeIn(id: u32, info: gameinfo.Info) ?u32 {
    var it = info.details.map.iterator();
    while (it.next()) |entry| {
        const rotation = std.fmt.parseInt(u32, entry.key_ptr.*, 10) catch continue;
        if (!listed(rotation, info)) continue;
        for (entry.value_ptr.modes) |mode| if (mode.id == id) return rotation;
    }
    return null;
}

pub fn match(zone: u32, info: gameinfo.Info) Match {
    if (listed(zone, info)) return .{ .rotation = zone };
    if (listed(zone / 10, info)) return .{ .rotation = zone / 10, .copy = true };
    if (modeIn(zone, info)) |rotation| return .{ .rotation = rotation, .mode = zone };
    if (modeIn(zone / 10, info)) |rotation| return .{ .rotation = rotation, .mode = zone / 10, .copy = true };
    return .{};
}

/// What "the same rotation" compares: the mode for a hard mode, the rotation for a copy, else the zone.
pub fn rotationOf(zone: u32, info: gameinfo.Info) u32 {
    const found = match(zone, info);
    return found.mode orelse found.rotation orelse zone;
}

/// The table lists `zone` under entry `entrance`.
fn under(zone: items.Zone, entrance: u32) bool {
    return zone.entrance == entrance or std.mem.indexOfScalar(u32, zone.also, entrance) != null;
}

/// What Use sends for `target` (a rotation, a hard mode or a zone) in entry `entrance`, the first that fits:
/// `target` when the table lists it under that entry (it may list a copy there too: 69003 and 690031); the
/// entry's own copy; `target` when the table has it; a copy under another entry (the build has 690541 only as
/// 6905411); `target`. Of several copies, the lowest.
pub fn idFor(target: u32, entrance: u32, zones: []const items.Zone, info: gameinfo.Info) u32 {
    var own: ?u32 = null;
    var any: ?u32 = null;
    for (zones) |zone| {
        if (zone.id == target and under(zone, entrance)) return target;
        if (rotationOf(zone.id, info) != target) continue;
        if (under(zone, entrance)) own = @min(own orelse zone.id, zone.id);
        any = @min(any orelse zone.id, zone.id);
    }
    if (own) |copy| return copy;
    if (inTable(target, zones)) return target;
    return any orelse target;
}

/// The build's table has `zone` (else it's left over from an older build, and marked).
pub fn inTable(zone: u32, zones: []const items.Zone) bool {
    for (zones) |known| if (known.id == zone) return true;
    return false;
}

/// Zones from 700001 on, a series nobody has a name or a use for (spec 15), which the window leaves out: up
/// to 700071 at first, 700078 on 3.5.3.
pub fn leftOut(zone: u32) bool {
    return zone >= 700001 and zone <= 700999;
}

pub fn shown(entry: names.HollowEntry) bool {
    return !entry.hidden;
}

/// An entry the window offers. `name` is names.json's ("Deadly Assault Trials 1"), `short` is without
/// the tab's own name ("Trials 1"), and an entry names.json doesn't know has rmctl's name for both.
/// `hard`: it takes hard modes (Adversity; `boss_challenge_hard` on older servers).
pub const Entry = struct { entrance: []const u8, number: u32, name: []const u8, short: []const u8, kind: gameinfo.RotationKind, hard: bool };

/// By rmctl's name for an entry; null for one that's neither (free training).
fn kindOf(entrance: []const u8) ?gameinfo.RotationKind {
    if (std.mem.startsWith(u8, entrance, "boss_challenge")) return .deadly_assault;
    if (std.mem.startsWith(u8, entrance, "hadal_zone")) return .shiyu;
    return null;
}

fn takesHard(entrance: []const u8) bool {
    return std.mem.startsWith(u8, entrance, "boss_challenge_adversity") or std.mem.startsWith(u8, entrance, "boss_challenge_hard");
}

fn hidden(entrance: []const u8, known: names.Names) bool {
    for (known.hollow_entries) |entry| if (std.mem.eql(u8, entry.entrance, entrance)) return !shown(entry);
    return false;
}

/// The build's Deadly Assault ("boss_challenge…") and Shiyu Defense ("hadal_zone…") entries, in
/// `lists`' order, without the hidden ones.
pub fn entries(allocator: std.mem.Allocator, lists: items.Lists, known: names.Names) ![]const Entry {
    var out: std.ArrayList(Entry) = .empty;
    for (lists.entrances) |one| {
        const kind = kindOf(one.name) orelse continue;
        if (hidden(one.name, known)) continue;
        const name = known.entry(one.name) orelse one.name;
        const tab = switch (kind) {
            .deadly_assault => "Deadly Assault ",
            .shiyu => "Shiyu Defense: ",
        };
        try out.append(allocator, .{
            .entrance = one.name,
            .number = one.number,
            .name = name,
            .short = std.mem.cutPrefix(u8, name, tab) orelse name,
            .kind = kind,
            .hard = takesHard(one.name),
        });
    }
    return out.items;
}

/// What an entry holds. `zone` 0: none, or not known. `in_table`: the build has it, else it's left over.
pub const Holds = struct { entry: Entry, zone: u32, in_table: bool };

/// `sent`: what this window set since the servers started, one per entry (null: nothing), over the calendar.
pub fn holds(allocator: std.mem.Allocator, all: []const Entry, calendar: Calendar, sent: []const ?u32, zones: []const items.Zone) ![]const Holds {
    const saved: []const u32 = switch (calendar) {
        .set => |set| set,
        .not_saved_yet, .unreadable => &.{},
    };
    const out = try allocator.alloc(Holds, all.len);
    for (out, all, sent) |*one, entry, set| {
        const zone = set orelse if (entry.number < saved.len) saved[entry.number] else 0;
        one.* = .{ .entry = entry, .zone = zone, .in_table = inTable(zone, zones) };
    }
    return out;
}

pub const Held = struct { entrance: u32, name: []const u8, zone: u32 };
pub const Warning = union(enum) { none, here, other: []const u8 };

/// Those that count for "in use" and the same-rotation warning: the build has their zone. Named by `short`.
pub fn held(allocator: std.mem.Allocator, all: []const Holds) ![]const Held {
    var out: std.ArrayList(Held) = .empty;
    for (all) |one| {
        if (one.in_table) try out.append(allocator, .{ .entrance = one.entry.number, .name = one.entry.short, .zone = one.zone });
    }
    return out.items;
}

/// Whether another entry already holds `rotation` (copies count as it), or this one does.
pub fn sameRotation(holders: []const Held, entrance: u32, rotation: u32, info: gameinfo.Info) Warning {
    var other: ?[]const u8 = null;
    for (holders) |entry| {
        if (rotationOf(entry.zone, info) != rotation) continue;
        if (entry.entrance == entrance) return .here;
        if (other == null) other = entry.name;
    }
    if (other) |name| return .{ .other = name };
    return .none;
}

/// Appendix A's words under Use.
pub fn warningText(allocator: std.mem.Allocator, other: []const u8, this: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s} already uses this rotation. The game only shows a rotation once, so {s} may stay empty until that changes.", .{ other, this });
}

pub const already_here = "Already in use here";

/// A row of the list. `id` is nanoka's rotation, or the zone's own ID when nanoka lists neither it nor
/// what it's a copy of. `normal` and `hard` are what `sameRotation` and `idFor` take for each mode, null
/// when the build has no such zone. `names`: the layer names of the zone that gave `normal`, else `hard`.
/// `in_build` false: nanoka lists it and the build has none of its zones, so there's nothing to use.
pub const Row = struct { id: u32, rotation: ?gameinfo.Rotation, normal: ?u32, hard: ?u32, names: []const []const u8, in_build: bool = true };

/// The entry `zone` is listed under, hidden ones too: the first that's Deadly Assault's or Shiyu Defense's.
fn entranceOf(zone: items.Zone, lists: items.Lists) ?[]const u8 {
    if (entranceName(zone.entrance, lists)) |name| return name;
    for (zone.also) |number| if (entranceName(number, lists)) |name| return name;
    return null;
}

fn entranceName(number: u32, lists: items.Lists) ?[]const u8 {
    for (lists.entrances) |one| if (one.number == number and kindOf(one.name) != null) return one.name;
    return null;
}

/// Whether the details of `rotation` call its mode `id` hard.
fn hardMode(rotation: u32, id: u32, info: gameinfo.Info) bool {
    const details = byId(gameinfo.Details, info.details, rotation) orelse return false;
    for (details.modes) |mode| if (mode.id == id) return mode.hard;
    return false;
}

/// One tab's rows, newest first: those of the build's table, and the rotations nanoka lists that it lacks.
/// None at all when the table couldn't be read.
pub fn rows(allocator: std.mem.Allocator, kind: gameinfo.RotationKind, lists: items.Lists, info: gameinfo.Info) ![]const Row {
    var found: std.array_hash_map.Auto(u32, Row) = .empty;
    defer found.deinit(allocator);
    for (lists.zones) |zone| {
        if (leftOut(zone.id)) continue;
        const matched = match(zone.id, info);
        const id = matched.rotation orelse zone.id;
        const rotation = byId(gameinfo.Rotation, info.rotations, id);
        const entrance = entranceOf(zone, lists);
        const its_kind = if (rotation) |r| r.kind else kindOf(entrance orelse continue).?;
        if (its_kind != kind) continue;
        const hard = if (matched.rotation) |r|
            (if (matched.mode) |mode| hardMode(r, mode, info) else false)
        else
            takesHard(entrance.?);

        const slot = try found.getOrPut(allocator, id);
        const row = slot.value_ptr;
        if (!slot.found_existing) row.* = .{ .id = id, .rotation = rotation, .normal = null, .hard = null, .names = &.{} };
        const target = rotationOf(zone.id, info);
        if (hard) {
            if (row.hard != null) continue;
            row.hard = target;
            if (row.normal == null) row.names = zone.names;
        } else {
            if (row.normal != null) continue;
            row.normal = target;
            row.names = zone.names;
        }
    }
    if (lists.zones.len != 0) for (info.rotations.map.keys(), info.rotations.map.values()) |key, rotation| {
        const id = std.fmt.parseInt(u32, key, 10) catch continue;
        if (rotation.kind != kind or leftOut(id)) continue;
        const slot = try found.getOrPut(allocator, id);
        if (!slot.found_existing) slot.value_ptr.* = .{ .id = id, .rotation = rotation, .normal = null, .hard = null, .names = &.{}, .in_build = false };
    };
    const out = try allocator.dupe(Row, found.values());
    std.mem.sort(Row, out, {}, newer);
    return out;
}

/// By the IDs' digits, left to right, so a copy stays near its rotation: 690531, 690421, 69041.
fn newer(_: void, a: Row, b: Row) bool {
    var buffers: [2][16]u8 = undefined;
    const left = std.fmt.bufPrint(&buffers[0], "{d}", .{a.id}) catch unreachable;
    const right = std.fmt.bufPrint(&buffers[1], "{d}", .{b.id}) catch unreachable;
    return std.mem.order(u8, left, right) == .gt;
}

pub const Status = enum { live, testing, soon, done };

/// By its dates and the local time, both "2026-12-03 09:00:00". Null with no dates.
pub fn statusOf(rotation: gameinfo.Rotation, now: []const u8) ?Status {
    const begin = rotation.begin orelse return null;
    const end = rotation.end orelse return null;
    if (std.mem.order(u8, now, begin) == .lt) return .soon;
    if (std.mem.order(u8, now, end) == .gt) return .done;
    return if (rotation.live) .live else .testing;
}

/// A layer named `OfficialName_Monster_HollowVenger` is "Hollow Venger", and `…_HollowVenger_B` is
/// "Hollow Venger B"; null for any other layer name.
pub fn bossName(allocator: std.mem.Allocator, layer: []const u8) !?[]const u8 {
    const prefix = "OfficialName_Monster_";
    if (!std.mem.startsWith(u8, layer, prefix)) return null;
    const rest = layer[prefix.len..];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    // Between two words, however many `_` and spaces are there.
    var between = false;
    for (rest, 0..) |c, i| {
        if (c == '_' or c == ' ') {
            between = true;
            continue;
        }
        if (i > 0 and std.ascii.isUpper(c) and (std.ascii.isLower(rest[i - 1]) or std.ascii.isDigit(rest[i - 1]))) between = true;
        if (between and out.items.len != 0) try out.append(allocator, ' ');
        between = false;
        try out.append(allocator, c);
    }
    if (out.items.len == 0) return null;
    return try out.toOwnedSlice(allocator);
}

fn calendarBytes(a: std.mem.Allocator, version: u32, zones: []const u32) ![]u8 {
    const bytes = try a.alloc(u8, 4 + zones.len * 4);
    std.mem.writeInt(u32, bytes[0..4], version, .little);
    for (zones, 0..) |zone, i| std.mem.writeInt(u32, bytes[4 + i * 4 ..][0..4], zone, .little);
    return bytes;
}

/// Made-up rotations, as nanoka lists them: Deadly Assault's 99001 with its hard mode 99002, 990541 and 990561
/// with theirs (990542 and 990562), 990551 whose modes are both copies, 99060 without details, and Shiyu
/// Defense's 98001.
fn testInfo(a: std.mem.Allocator) !gameinfo.Info {
    var info: gameinfo.Info = .{};
    try info.rotations.map.put(a, "99001", .{ .kind = .deadly_assault, .name = "Trial", .sort = 1 });
    const details = try @import("nanoka.zig").readDetails(a, .deadly_assault, 99001, @import("testing.zig").nanoka.details_99001, .{});
    try info.details.map.put(a, "99001", details);
    for ([_][]const u8{ "990541", "990551", "990561" }, [_][2]u32{ .{ 990541, 990542 }, .{ 9905511, 9905521 }, .{ 990561, 990562 } }) |key, modes| {
        try info.rotations.map.put(a, key, .{ .kind = .deadly_assault, .name = "Trial" });
        try info.details.map.put(a, key, .{ .modes = try a.dupe(gameinfo.Mode, &.{ .{ .id = modes[1], .hard = true }, .{ .id = modes[0], .hard = false } }) });
    }
    try info.rotations.map.put(a, "99060", .{ .kind = .deadly_assault, .name = "Trial" });
    try info.rotations.map.put(a, "98001", .{ .kind = .shiyu, .name = "Node" });
    return info;
}

/// The lists of a pretend server source whose rmctl has `cli`.
fn testLists(a: std.mem.Allocator, cli: []const u8, known: names.Names) !items.Lists {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try items.writeSampleSource(io, tmp.dir, "source");
    try tmp.dir.writeFile(io, .{ .sub_path = "source/rmctl/src/cli.zig", .data = cli });
    return items.load(a, io, try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, "source" }), known);
}

/// `items.sample_cli` with Adversity 1 and the hidden Adversity 2.
fn testCli(a: std.mem.Allocator) ![]const u8 {
    const before = "            hadal_zone_scheduled_2 = 13,\n";
    try std.testing.expect(std.mem.indexOf(u8, items.sample_cli, before) != null);
    return std.mem.replaceOwned(u8, a, items.sample_cli, before, before ++
        "            boss_challenge_adversity_1 = 16,\n" ++
        "            boss_challenge_adversity_2 = 17,\n");
}

fn expectEntry(expected: Entry, actual: Entry) !void {
    try std.testing.expectEqualStrings(expected.entrance, actual.entrance);
    try std.testing.expectEqual(expected.number, actual.number);
    try std.testing.expectEqualStrings(expected.name, actual.name);
    try std.testing.expectEqualStrings(expected.short, actual.short);
    try std.testing.expectEqual(expected.kind, actual.kind);
    try std.testing.expectEqual(expected.hard, actual.hard);
}

test "the server's calendar is read by entry number" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const full = try calendarBytes(a, 0, &.{ 0, 61001, 0, 0, 0, 0, 0, 0, 0, 990011 });
    const read = try readCalendar(a, full);
    try std.testing.expectEqual(@as(usize, 10), read.set.len);
    try std.testing.expectEqual(@as(u32, 61001), read.set[1]);
    try std.testing.expectEqual(@as(u32, 990011), read.set[9]);
    try std.testing.expectEqual(@as(u32, 0), read.set[0]);

    try std.testing.expect((try readCalendar(a, try calendarBytes(a, 1, &.{61001}))) == .unreadable);
    try std.testing.expect((try readCalendar(a, "123456")) == .unreadable);
    try std.testing.expect((try readCalendar(a, "")) == .unreadable);

    const older = try readCalendar(a, try calendarBytes(a, 0, &.{ 0, 61001 }));
    try std.testing.expectEqual(@as(usize, 2), older.set.len);
    try std.testing.expectEqual(@as(u32, 61001), older.set[1]);

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expect((try loadCalendar(a, io, tmp.dir)) == .not_saved_yet);
    try tmp.dir.createDirPath(io, "data/Persistent/LocalStorage");
    try tmp.dir.writeFile(io, .{ .sub_path = calendar_path, .data = full });
    const loaded = try loadCalendar(a, io, tmp.dir);
    try std.testing.expectEqual(@as(u32, 990011), loaded.set[9]);
    try tmp.dir.writeFile(io, .{ .sub_path = calendar_path, .data = "123" });
    try std.testing.expect((try loadCalendar(a, io, tmp.dir)) == .unreadable);
}

test "zones match nanoka's rotations, their copies and their hard modes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const info = try testInfo(arena_state.allocator());

    const rotation = match(99001, info);
    try std.testing.expectEqual(@as(?u32, 99001), rotation.rotation);
    try std.testing.expectEqual(@as(?u32, null), rotation.mode);
    try std.testing.expect(!rotation.copy);

    const copy = match(990011, info);
    try std.testing.expectEqual(@as(?u32, 99001), copy.rotation);
    try std.testing.expectEqual(@as(?u32, null), copy.mode);
    try std.testing.expect(copy.copy);

    const hard = match(99002, info);
    try std.testing.expectEqual(@as(?u32, 99001), hard.rotation);
    try std.testing.expectEqual(@as(?u32, 99002), hard.mode);
    try std.testing.expect(!hard.copy);

    const hard_copy = match(990021, info);
    try std.testing.expectEqual(@as(?u32, 99001), hard_copy.rotation);
    try std.testing.expectEqual(@as(?u32, 99002), hard_copy.mode);
    try std.testing.expect(hard_copy.copy);

    const none = match(12345, info);
    try std.testing.expectEqual(@as(?u32, null), none.rotation);
    try std.testing.expectEqual(@as(?u32, null), none.mode);

    try std.testing.expectEqual(@as(u32, 99001), rotationOf(99001, info));
    try std.testing.expectEqual(@as(u32, 99001), rotationOf(990011, info));
    try std.testing.expectEqual(@as(u32, 99002), rotationOf(99002, info));
    try std.testing.expectEqual(@as(u32, 99002), rotationOf(990021, info));
    try std.testing.expectEqual(@as(u32, 12345), rotationOf(12345, info));
}

test "Use sends an ID the build has" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const info = try testInfo(arena_state.allocator());
    const zones = [_]items.Zone{
        .{ .id = 990012, .entrance = 10, .layers = 1, .label = "Copy" },
        .{ .id = 990011, .entrance = 9, .layers = 1, .label = "Copy" },
        .{ .id = 99001, .entrance = 9, .layers = 1, .label = "Itself" },
        .{ .id = 9905412, .entrance = 10, .layers = 1, .label = "Copy" },
        .{ .id = 9905411, .entrance = 10, .layers = 1, .label = "Copy" },
        .{ .id = 9905421, .entrance = 16, .layers = 1, .label = "Hard mode's copy" },
        .{ .id = 99060, .entrance = 9, .also = &.{10}, .layers = 1, .label = "Under two entries" },
        .{ .id = 990601, .entrance = 10, .layers = 1, .label = "Copy" },
    };
    const cases = [_]struct { target: u32, entrance: u32, sent: u32 }{
        // The table lists it under that entry, whether or not there's a copy too.
        .{ .target = 99001, .entrance = 9, .sent = 99001 },
        .{ .target = 99060, .entrance = 10, .sent = 99060 },
        // The entry's own copy, the lowest of several.
        .{ .target = 99001, .entrance = 10, .sent = 990012 },
        .{ .target = 990541, .entrance = 10, .sent = 9905411 },
        .{ .target = 990542, .entrance = 16, .sent = 9905421 },
        // Itself, from another entry.
        .{ .target = 99001, .entrance = 11, .sent = 99001 },
        // Only a copy under another entry: the lowest one.
        .{ .target = 990541, .entrance = 9, .sent = 9905411 },
        .{ .target = 990542, .entrance = 9, .sent = 9905421 },
        // Nothing of it in the build.
        .{ .target = 12345, .entrance = 9, .sent = 12345 },
    };
    for (cases) |case| try std.testing.expectEqual(case.sent, idFor(case.target, case.entrance, &zones, info));
}

test "the entries the window offers" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const known = try names.parse(a, names.built_in);

    const offered = try entries(a, try testLists(a, try testCli(a), known), known);
    const expected = [_]Entry{
        .{ .entrance = "boss_challenge_trial_1", .number = 9, .name = "Deadly Assault Trials 1", .short = "Trials 1", .kind = .deadly_assault, .hard = false },
        .{ .entrance = "boss_challenge_trial_2", .number = 10, .name = "Deadly Assault Trials 2", .short = "Trials 2", .kind = .deadly_assault, .hard = false },
        .{ .entrance = "boss_challenge_adversity_1", .number = 16, .name = "Deadly Assault Adversity 1", .short = "Adversity 1", .kind = .deadly_assault, .hard = true },
        .{ .entrance = "hadal_zone_scheduled_1", .number = 1, .name = "Shiyu Defense: Critical Node 1", .short = "Critical Node 1", .kind = .shiyu, .hard = false },
        .{ .entrance = "hadal_zone_scheduled_2", .number = 13, .name = "Shiyu Defense: Critical Node 2", .short = "Critical Node 2", .kind = .shiyu, .hard = false },
        .{ .entrance = "hadal_zone_stable", .number = 2, .name = "Shiyu Defense: Stable Node", .short = "Stable Node", .kind = .shiyu, .hard = false },
    };
    try std.testing.expectEqual(expected.len, offered.len);
    for (expected, offered) |want, got| try expectEntry(want, got);

    const older = try entries(a, try testLists(a, items.prod_cli, known), known);
    try std.testing.expectEqual(@as(usize, 5), older.len);
    try expectEntry(.{ .entrance = "hadal_zone_scheduled", .number = 1, .name = "hadal_zone_scheduled", .short = "hadal_zone_scheduled", .kind = .shiyu, .hard = false }, older[2]);
    try expectEntry(.{ .entrance = "boss_challenge_normal", .number = 9, .name = "boss_challenge_normal", .short = "boss_challenge_normal", .kind = .deadly_assault, .hard = false }, older[3]);
    try expectEntry(.{ .entrance = "boss_challenge_hard", .number = 16, .name = "boss_challenge_hard", .short = "boss_challenge_hard", .kind = .deadly_assault, .hard = true }, older[4]);
}

const trials_1: Entry = .{ .entrance = "boss_challenge_trial_1", .number = 9, .name = "Deadly Assault Trials 1", .short = "Trials 1", .kind = .deadly_assault, .hard = false };
const trials_2: Entry = .{ .entrance = "boss_challenge_trial_2", .number = 10, .name = "Deadly Assault Trials 2", .short = "Trials 2", .kind = .deadly_assault, .hard = false };
const node_1: Entry = .{ .entrance = "hadal_zone_scheduled_1", .number = 1, .name = "Shiyu Defense: Critical Node 1", .short = "Critical Node 1", .kind = .shiyu, .hard = false };

test "what each entry holds" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // Not in the entries' numbers' order.
    const all = [_]Entry{ trials_1, trials_2, node_1 };
    const zones = [_]items.Zone{
        .{ .id = 99001, .entrance = 9, .layers = 1, .label = "Made up" },
        .{ .id = 98001, .entrance = 1, .layers = 1, .label = "Made up" },
    };
    const cases = [_]struct { calendar: Calendar, sent: [3]?u32, zones: [3]u32, in_table: [3]bool }{
        .{ .calendar = .{ .set = &.{ 0, 98001, 0, 0, 0, 0, 0, 0, 0, 99001, 99009 } }, .sent = .{ null, null, null }, .zones = .{ 99001, 99009, 98001 }, .in_table = .{ true, false, true } },
        // What was sent is over it.
        .{ .calendar = .{ .set = &.{ 0, 98001, 0, 0, 0, 0, 0, 0, 0, 99001, 99009 } }, .sent = .{ null, 99001, null }, .zones = .{ 99001, 99001, 98001 }, .in_table = .{ true, true, true } },
        .{ .calendar = .not_saved_yet, .sent = .{ 99001, null, null }, .zones = .{ 99001, 0, 0 }, .in_table = .{ true, false, false } },
        .{ .calendar = .unreadable, .sent = .{ null, null, 98001 }, .zones = .{ 0, 0, 98001 }, .in_table = .{ false, false, true } },
        // An older server's shorter calendar.
        .{ .calendar = .{ .set = &.{ 0, 98001 } }, .sent = .{ null, null, null }, .zones = .{ 0, 0, 98001 }, .in_table = .{ false, false, true } },
    };
    for (cases) |case| {
        const held_now = try holds(a, &all, case.calendar, &case.sent, &zones);
        try std.testing.expectEqual(all.len, held_now.len);
        for (held_now, all, case.zones, case.in_table) |one, entry, zone, in_table| {
            try expectEntry(entry, one.entry);
            try std.testing.expectEqual(zone, one.zone);
            try std.testing.expectEqual(in_table, one.in_table);
        }
    }
}

test "a left-over ID is nobody's rotation" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const info = try testInfo(a);
    const zones = [_]items.Zone{
        .{ .id = 99001, .entrance = 9, .layers = 1, .label = "Made up" },
        .{ .id = 98001, .entrance = 1, .layers = 1, .label = "Made up" },
    };
    const calendar: Calendar = .{ .set = &.{ 0, 98001, 0, 0, 0, 0, 0, 0, 0, 0, 990011 } };
    const all = try holds(a, &.{ trials_1, trials_2, node_1 }, calendar, &.{ null, null, null }, &zones);
    try std.testing.expectEqual(@as(u32, 990011), all[1].zone);
    try std.testing.expect(!all[1].in_table);

    // Trials 1 holds nothing.
    const counted = try held(a, all);
    try std.testing.expectEqual(@as(usize, 1), counted.len);
    try std.testing.expectEqual(@as(u32, 1), counted[0].entrance);
    try std.testing.expectEqualStrings("Critical Node 1", counted[0].name);
    try std.testing.expectEqual(@as(u32, 98001), counted[0].zone);
    try std.testing.expect(sameRotation(counted, 10, 99001, info) == .none);
}

test "the rows, newest first" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const known = try names.parse(a, names.built_in);
    var lists = try testLists(a, try testCli(a), known);
    lists.zones = &.{
        .{ .id = 96001, .entrance = 2, .layers = 1, .label = "", .names = &.{"Quiet"} },
        .{ .id = 97001, .entrance = 9, .layers = 1, .label = "", .names = &.{"Unlisted"} },
        .{ .id = 98001, .entrance = 1, .layers = 1, .label = "", .names = &.{"Node"} },
        .{ .id = 99001, .entrance = 9, .layers = 1, .label = "", .names = &.{"Itself"} },
        .{ .id = 99002, .entrance = 16, .layers = 1, .label = "", .names = &.{"Hard"} },
        // Left out.
        .{ .id = 700001, .entrance = 9, .layers = 1, .label = "" },
        .{ .id = 700078, .entrance = 1, .layers = 1, .label = "" },
        // Free training's.
        .{ .id = 890011, .entrance = 901, .layers = 1, .label = "" },
        .{ .id = 970011, .entrance = 10, .layers = 1, .label = "" },
        // A hidden entry's, listed under free training first.
        .{ .id = 970021, .entrance = 901, .also = &.{17}, .layers = 1, .label = "", .names = &.{"Unlisted hard"} },
        .{ .id = 990011, .entrance = 10, .layers = 1, .label = "", .names = &.{"Copy"} },
        .{ .id = 990562, .entrance = 16, .layers = 1, .label = "", .names = &.{"Only hard"} },
        .{ .id = 9905411, .entrance = 10, .layers = 1, .label = "", .names = &.{"Normal's copy"} },
        .{ .id = 9905421, .entrance = 16, .layers = 1, .label = "", .names = &.{"Hard's copy"} },
        .{ .id = 9905511, .entrance = 9, .layers = 1, .label = "", .names = &.{"Its own ID"} },
        .{ .id = 9905521, .entrance = 16, .layers = 1, .label = "", .names = &.{"Its own hard ID"} },
    };
    var info = try testInfo(a);
    // nanoka's, left out like its zone.
    try info.rotations.map.put(a, "700011", .{ .kind = .deadly_assault, .name = "Trial" });

    const Expected = struct { id: u32, listed: bool, normal: ?u32, hard: ?u32, name: ?[]const u8, in_build: bool = true };
    const deadly = [_]Expected{
        // Only nanoka has it.
        .{ .id = 99060, .listed = true, .normal = null, .hard = null, .name = null, .in_build = false },
        .{ .id = 990561, .listed = true, .normal = null, .hard = 990562, .name = "Only hard" },
        .{ .id = 990551, .listed = true, .normal = 990551, .hard = 9905521, .name = "Its own ID" },
        .{ .id = 990541, .listed = true, .normal = 990541, .hard = 990542, .name = "Normal's copy" },
        .{ .id = 99001, .listed = true, .normal = 99001, .hard = 99002, .name = "Itself" },
        .{ .id = 970021, .listed = false, .normal = null, .hard = 970021, .name = "Unlisted hard" },
        .{ .id = 970011, .listed = false, .normal = 970011, .hard = null, .name = null },
        .{ .id = 97001, .listed = false, .normal = 97001, .hard = null, .name = "Unlisted" },
    };
    const shiyu = [_]Expected{
        .{ .id = 98001, .listed = true, .normal = 98001, .hard = null, .name = "Node" },
        .{ .id = 96001, .listed = false, .normal = 96001, .hard = null, .name = "Quiet" },
    };
    for ([_]gameinfo.RotationKind{ .deadly_assault, .shiyu }, [_][]const Expected{ &deadly, &shiyu }) |kind, expected| {
        const found = try rows(a, kind, lists, info);
        try std.testing.expectEqual(expected.len, found.len);
        for (expected, found) |want, row| {
            try std.testing.expectEqual(want.id, row.id);
            try std.testing.expectEqual(want.listed, row.rotation != null);
            try std.testing.expectEqual(want.normal, row.normal);
            try std.testing.expectEqual(want.hard, row.hard);
            try std.testing.expectEqual(want.in_build, row.in_build);
            try std.testing.expectEqual(@as(usize, if (want.name == null) 0 else 1), row.names.len);
            if (want.name) |name| try std.testing.expectEqualStrings(name, row.names[0]);
        }
    }

    // A table that couldn't be read says nothing about what the build has.
    lists.zones = &.{};
    try std.testing.expectEqual(@as(usize, 0), (try rows(a, .deadly_assault, lists, info)).len);
}

test "active, upcoming and ended" {
    var rotation: gameinfo.Rotation = .{ .kind = .deadly_assault, .begin = "2030-01-01 04:00:00", .end = "2030-01-15 03:59:59", .live = true };
    const cases = [_]struct { now: []const u8, status: Status }{
        .{ .now = "2030-01-01 03:59:59", .status = .soon },
        .{ .now = "2030-01-01 04:00:00", .status = .live },
        .{ .now = "2030-01-09 12:00:00", .status = .live },
        .{ .now = "2030-01-15 03:59:59", .status = .live },
        .{ .now = "2030-01-15 04:00:00", .status = .done },
    };
    for (cases) |case| try std.testing.expectEqual(@as(?Status, case.status), statusOf(rotation, case.now));
    // Only a test's dates.
    rotation.live = false;
    for (cases) |case| try std.testing.expectEqual(@as(?Status, if (case.status == .live) .testing else case.status), statusOf(rotation, case.now));
    try std.testing.expectEqual(@as(?Status, null), statusOf(.{ .kind = .shiyu }, "2030-01-09 12:00:00"));
}

test "the same rotation in two entries is warned about, in the spec's words" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const info = try testInfo(a);

    const holders = [_]Held{.{ .entrance = 9, .name = "Deadly Assault Trials 1", .zone = 990011 }};
    const other = sameRotation(&holders, 10, 99001, info);
    try std.testing.expectEqualStrings("Deadly Assault Trials 1", other.other);
    try std.testing.expectEqualStrings(
        "Deadly Assault Trials 1 already uses this rotation. The game only shows a rotation once, so Deadly Assault Trials 2 may stay empty until that changes.",
        try warningText(a, other.other, "Deadly Assault Trials 2"),
    );
    try std.testing.expect(sameRotation(&holders, 9, 99001, info) == .here);
    try std.testing.expect(sameRotation(&holders, 10, 99002, info) == .none);
    try std.testing.expectEqualStrings("Already in use here", already_here);
}

test "left over, left out and hidden" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const zones = [_]items.Zone{.{ .id = 61001, .entrance = 9, .layers = 1, .label = "Made up" }};
    try std.testing.expect(inTable(61001, &zones));
    try std.testing.expect(!inTable(61002, &zones));

    try std.testing.expect(leftOut(700001));
    // 3.5.3 has them up to 700078.
    try std.testing.expect(leftOut(700078));
    try std.testing.expect(!leftOut(700000));
    try std.testing.expect(!leftOut(701000));
    try std.testing.expect(!leftOut(61001));

    const built = try names.parse(a, names.built_in);
    for (built.hollow_entries) |entry| {
        if (std.mem.eql(u8, entry.entrance, "boss_challenge_adversity_2")) try std.testing.expect(!shown(entry));
        if (std.mem.eql(u8, entry.entrance, "boss_challenge_trial_1")) try std.testing.expect(shown(entry));
    }

    const boss = (try bossName(a, "OfficialName_Monster_SymbioticEtherealSinner")).?;
    try std.testing.expectEqualStrings("Symbiotic Ethereal Sinner", boss);
    try std.testing.expect((try bossName(a, "61001_LayerName1")) == null);
    try std.testing.expect((try bossName(a, "OfficialName_Monster_")) == null);
    for ([_][2][]const u8{
        .{ "KilnWarden_EX", "Kiln Warden EX" },
        .{ "Kiln_Warden", "Kiln Warden" },
        .{ "Kiln__Warden2_B", "Kiln Warden2 B" },
        .{ "_Kiln _Warden_", "Kiln Warden" },
    }) |case| {
        const layer = try std.mem.concat(a, u8, &.{ "OfficialName_Monster_", case[0] });
        try std.testing.expectEqualStrings(case[1], (try bossName(a, layer)).?);
    }
    try std.testing.expect((try bossName(a, "OfficialName_Monster__")) == null);
}
