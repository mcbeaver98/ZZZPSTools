//! What the names-and-pictures check keeps: `gameinfo.json` (names, rotation data, picture names) and
//! the picture files in `images\`. Reading is forgiving, writing is whole-or-nothing.

const std = @import("std");
const marks = @import("marks.zig");
const swap = @import("swap.zig");

pub const file_name = "gameinfo.json";
pub const images = "images";
/// A kept file of another format is fetched again (spec 3.11).
pub const format = 1;
pub const Agent = struct { name: ?[]const u8 = null, attribute: ?[]const u8 = null, specialty: ?[]const u8 = null, rarity: ?[]const u8 = null, picture: ?[]const u8 = null };
pub const WEngine = struct { name: ?[]const u8 = null, specialty: ?[]const u8 = null, rarity: ?[]const u8 = null, picture: ?[]const u8 = null };
pub const DiscSet = struct { name: ?[]const u8 = null, two: []const marks.Span = &.{}, four: []const marks.Span = &.{}, picture: ?[]const u8 = null };
pub const Bangboo = struct { name: ?[]const u8 = null, rarity: ?[]const u8 = null, picture: ?[]const u8 = null };
pub const RotationKind = enum { deadly_assault, shiyu };
pub const Rotation = struct {
    kind: RotationKind,
    name: ?[]const u8 = null,
    sort: u32 = 0,
    /// "2026-11-25 04:00:00", from nanoka's list; both or neither. `live`: the game's own dates, else a test's.
    begin: ?[]const u8 = null,
    end: ?[]const u8 = null,
    live: bool = false,

    /// Only a test has dates for it so far, so its numbers and texts still change.
    pub fn testing(self: Rotation) bool {
        return self.begin != null and !self.live;
    }
};
/// `id`: the game's own; 0 in details kept before it was.
pub const Buff = struct { id: u32 = 0, title: ?[]const u8 = null, text: []const marks.Span = &.{} };
pub const Enemy = struct {
    name: ?[]const u8 = null,
    /// nanoka's picture name, e.g. "Monster_Larval".
    picture: ?[]const u8 = null,
    level: u32 = 0,
    /// Attribute names, in `attributes`' order.
    weak: []const []const u8 = &.{},
    resists: []const []const u8 = &.{},
    /// HP at its last level; with no levels (`hp_levels` 0, all of Shiyu Defense), its HP.
    hp: u64 = 0,
    hp_total: u64 = 0,
    hp_levels: u32 = 0,
    /// Rounded to the nearest; 0 when nanoka has none.
    def: u32 = 0,
    stun: u32 = 0,
};
pub const Stage = struct { title: ?[]const u8 = null, boss: Enemy, buffs: []const Buff = &.{} };
/// A Deadly Assault rotation's normal mode or its hard one; neither needs to have the rotation's id.
pub const Mode = struct { id: u32, hard: bool, stages: []const Stage = &.{}, picks: []const Buff = &.{}, ranks: [3]u32 = .{ 0, 0, 0 } };
pub const Side = struct { name: ?[]const u8 = null, buffs: []const Buff = &.{}, enemies: []const Enemy = &.{} };
pub const Floor = struct { number: u32, shared: []const Buff = &.{}, sides: []const Side = &.{} };
/// Details read an older way are let go when the file is read, so the check gets them again.
pub const details_format = 2;
pub const Details = struct {
    format: u32 = 1,
    /// nanoka's data version they were read from; "" when that wasn't kept.
    version: []const u8 = "",
    /// It had ended by then, so a newer version has nothing new.
    settled: bool = false,
    modes: []const Mode = &.{},
    floor: ?Floor = null,
};
/// endgame.moe's texts for one rotation as of `version`, by buff; none when it has none.
pub const RotationTexts = struct { version: []const u8 = "", buffs: []const Buff = &.{} };
/// endgame.moe's texts for the rotations in testing.
pub const Texts = struct {
    /// Unix seconds when it was last asked, and the version of nanoka's lists then.
    asked_at: i64 = 0,
    nanoka: []const u8 = "",
    rotations: Map(RotationTexts) = .{},
};
pub fn Map(comptime T: type) type {
    return std.json.ArrayHashMap(T);
}
pub const Info = struct {
    format: u32 = format,
    /// nanoka's data version the lists came from; "" when none were ever read.
    version: []const u8 = "",
    /// Unix seconds when the lists were read.
    read_at: i64 = 0,
    /// The lists were read with the rotations' dates. A file from before has none, so the window reads them again.
    dated: bool = false,
    /// The lists were read since details keep their version. A file from before may be of a version nanoka has
    /// since taken away, where no rotation can be read again, so the window reads the lists again.
    versioned: bool = false,
    agents: Map(Agent) = .{},
    w_engines: Map(WEngine) = .{},
    /// By set id (343, not 34300).
    disc_sets: Map(DiscSet) = .{},
    bangboos: Map(Bangboo) = .{},
    skins: Map([]const u8) = .{},
    terms: marks.Terms = .{},
    rotations: Map(Rotation) = .{},
    /// Each rotation's details, fetched once (Claude's call).
    details: Map(Details) = .{},
    texts: Texts = .{},
};
pub const attributes = [_][]const u8{ "Physical", "Fire", "Ice", "Electric", "Ether", "Wind" };

/// The kept file, without details of another `details_format`. Missing, damaged or of another format: an
/// empty `Info`. Fails only for memory.
pub fn load(arena: std.mem.Allocator, io: std.Io, root: std.Io.Dir) !Info {
    const text = root.readFileAlloc(io, file_name, arena, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .{},
    };
    var info = std.json.parseFromSliceLeaky(Info, arena, text, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .{},
    };
    if (info.format != format) return .{};
    var details: Map(Details) = .{};
    for (info.details.map.keys(), info.details.map.values()) |key, value| {
        if (value.format == details_format) try details.map.put(arena, key, value);
    }
    info.details = details;
    return info;
}

/// Written whole or not at all.
pub fn save(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir, info: Info) !void {
    const text = try std.json.Stringify.valueAlloc(allocator, info, .{});
    defer allocator.free(text);
    var atomic = try root.createFileAtomic(io, file_name, .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, text);
    try swap.replace(io, &atomic);
}

/// `details` with `texts` over its own, buff by buff.
pub fn withTexts(arena: std.mem.Allocator, details: Details, texts: []const Buff) !Details {
    var out = details;
    const modes = try arena.dupe(Mode, details.modes);
    for (modes) |*mode| {
        mode.picks = try buffsWith(arena, mode.picks, texts);
        const stages = try arena.dupe(Stage, mode.stages);
        for (stages) |*stage| stage.buffs = try buffsWith(arena, stage.buffs, texts);
        mode.stages = stages;
    }
    out.modes = modes;
    if (details.floor) |floor| {
        const sides = try arena.dupe(Side, floor.sides);
        for (sides) |*side| side.buffs = try buffsWith(arena, side.buffs, texts);
        out.floor = .{ .number = floor.number, .shared = try buffsWith(arena, floor.shared, texts), .sides = sides };
    }
    return out;
}

fn buffsWith(arena: std.mem.Allocator, buffs: []const Buff, texts: []const Buff) ![]const Buff {
    const out = try arena.dupe(Buff, buffs);
    for (out) |*buff| {
        if (buff.id == 0) continue;
        for (texts) |text| if (text.id == buff.id) {
            buff.* = .{ .id = buff.id, .title = text.title orelse buff.title, .text = text.text };
            break;
        };
    }
    return out;
}

fn isCjk(cp: u21) bool {
    return (cp >= 0x3000 and cp <= 0x9FFF) or (cp >= 0xAC00 and cp <= 0xD7AF) or (cp >= 0xF900 and cp <= 0xFAFF);
}

/// A name fit to show: not empty, "TBD", an internal key (an `_` and no space), "…'s Exclusive W-Engine",
/// a "(Test" prefix, or holding a Chinese, Japanese or Korean character.
pub fn final(name: []const u8) bool {
    if (name.len == 0 or std.mem.eql(u8, name, "TBD")) return false;
    if (std.mem.indexOfScalar(u8, name, '_') != null and std.mem.indexOfScalar(u8, name, ' ') == null) return false;
    if (std.mem.endsWith(u8, name, "'s Exclusive W-Engine")) return false;
    if (std.mem.startsWith(u8, name, "(Test")) return false;
    const view = std.unicode.Utf8View.init(name) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| if (isCjk(cp)) return false;
    return true;
}

pub const Ext = enum { png, webp, jpg };
/// By its first bytes; null when it isn't a picture.
pub fn sniff(bytes: []const u8) ?Ext {
    if (std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return .png;
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return .webp;
    if (std.mem.startsWith(u8, bytes, "\xFF\xD8\xFF")) return .jpg;
    return null;
}

pub const Kind = enum { agent, w_engine, disc_set, bangboo, boss, element };

fn prefix(kind: Kind) []const u8 {
    return switch (kind) {
        .agent => "agent-",
        .w_engine => "w-engine-",
        .disc_set => "disc-set-",
        .bangboo => "bangboo-",
        .boss => "boss-",
        .element => "element-",
    };
}

/// "agent-1011.png" (Appendix D); null when `key` holds anything but A-Z a-z 0-9 _ -.
pub fn pictureName(allocator: std.mem.Allocator, kind: Kind, key: []const u8, ext: Ext) !?[]const u8 {
    if (key.len == 0) return null;
    for (key) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return null;
    return try std.fmt.allocPrint(allocator, "{s}{s}.{t}", .{ prefix(kind), key, ext });
}

/// The kept picture's name in `images\`, trying png, webp, jpg; null when there's none yet.
pub fn picture(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir, kind: Kind, key: []const u8) !?[]const u8 {
    for ([_]Ext{ .png, .webp, .jpg }) |ext| {
        const name = (try pictureName(allocator, kind, key, ext)) orelse return null;
        errdefer allocator.free(name);
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ images, name });
        defer allocator.free(path);
        if (root.statFile(io, path, .{})) |_| return name else |_| allocator.free(name);
    }
    return null;
}

test "only final names are shown" {
    for ([_][]const u8{ "", "TBD", "Item_Weapon_S_9991_Name", "AvatarSkin_Testa_Name_000", "EquipmentSuit_99900_name", "OfficialName_Monster_Test", "Testa's Exclusive W-Engine", "(Test1)Testa", "测试" }) |name| {
        try std.testing.expect(!final(name));
    }
    for ([_][]const u8{ "Testa", "Wren & Pip", "Testa 0 - Wren", "Élan Edge" }) |name| {
        try std.testing.expect(final(name));
    }
}

test "the kept file reads back, and one that can't be read is empty" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try std.testing.expectEqualStrings("", (try load(a, io, tmp.dir)).version);
    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = "{ not json" });
    try std.testing.expectEqualStrings("", (try load(a, io, tmp.dir)).version);
    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = "{\"format\":2,\"version\":\"x\"}" });
    try std.testing.expectEqualStrings("", (try load(a, io, tmp.dir)).version);

    var info: Info = .{ .version = "9.9", .read_at = 1234 };
    try info.agents.map.put(a, "1011", .{ .name = "Testa" });
    const spans = [_]marks.Span{ .{ .text = "Up " }, .{ .text = "5%", .color = "#FF0000" } };
    try info.disc_sets.map.put(a, "343", .{ .name = "Test Set", .two = &spans });
    try info.rotations.map.put(a, "99001", .{ .kind = .deadly_assault, .name = "Trial", .sort = 3 });
    const stages = [_]Stage{.{ .title = "Stage 1", .boss = .{ .name = "Pip", .hp_total = 620000 } }};
    const modes = [_]Mode{.{ .id = 99001, .hard = false, .stages = &stages }};
    try info.details.map.put(a, "99001", .{ .format = details_format, .modes = &modes });
    try save(std.testing.allocator, io, tmp.dir, info);

    const back = try load(a, io, tmp.dir);
    try std.testing.expectEqualStrings("9.9", back.version);
    try std.testing.expectEqual(@as(i64, 1234), back.read_at);
    try std.testing.expectEqualStrings("Testa", back.agents.map.get("1011").?.name.?);
    const set = back.disc_sets.map.get("343").?;
    try std.testing.expectEqual(@as(usize, 2), set.two.len);
    try std.testing.expectEqualStrings("#FF0000", set.two[1].color.?);
    try std.testing.expect(set.two[0].color == null);
    try std.testing.expectEqual(RotationKind.deadly_assault, back.rotations.map.get("99001").?.kind);
    const mode = back.details.map.get("99001").?.modes[0];
    try std.testing.expectEqual(@as(u32, 99001), mode.id);
    try std.testing.expectEqual(@as(u64, 620000), mode.stages[0].boss.hp_total);
}

test "details read an older way are let go" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const start =
        \\{"format":1,"version":"9.9","agents":{"1011":{"name":"Testa"}},
        \\ "rotations":{"99001":{"kind":"deadly_assault","name":"Trial","sort":3}},
        \\ "details":{"99001":{
    ;
    const end =
        \\"begin":"2030-01-01 04:00:00","modes":[{"id":99001,"hard":false}]}}}
    ;
    for ([_][]const u8{ start ++ end, start ++ "\"format\":2," ++ end }, [_]usize{ 0, 1 }) |text, details| {
        try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = text });
        const info = try load(a, io, tmp.dir);
        try std.testing.expectEqual(details, info.details.map.count());
        try std.testing.expectEqualStrings("9.9", info.version);
        try std.testing.expectEqualStrings("Testa", info.agents.map.get("1011").?.name.?);
        try std.testing.expectEqualStrings("Trial", info.rotations.map.get("99001").?.name.?);
        // Kept before the dates were: neither the lists nor the rotation has any.
        try std.testing.expect(!info.dated);
        try std.testing.expect(info.rotations.map.get("99001").?.begin == null);
    }
}

test "pictures are known by their first bytes and kept under plain names" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    try std.testing.expectEqual(Ext.png, sniff("\x89PNG\r\n\x1a\nabc").?);
    try std.testing.expectEqual(Ext.webp, sniff("RIFF\x00\x00\x00\x00WEBPVP8 ").?);
    try std.testing.expectEqual(Ext.jpg, sniff("\xFF\xD8\xFF").?);
    try std.testing.expect(sniff("<html>") == null);
    try std.testing.expect(sniff("") == null);

    const n1 = (try pictureName(a, .agent, "1011", .png)).?;
    defer a.free(n1);
    try std.testing.expectEqualStrings("agent-1011.png", n1);
    const n2 = (try pictureName(a, .w_engine, "14164", .webp)).?;
    defer a.free(n2);
    try std.testing.expectEqualStrings("w-engine-14164.webp", n2);
    const n3 = (try pictureName(a, .disc_set, "343", .jpg)).?;
    defer a.free(n3);
    try std.testing.expectEqualStrings("disc-set-343.jpg", n3);
    const n4 = (try pictureName(a, .boss, "Monster_Larval", .png)).?;
    defer a.free(n4);
    try std.testing.expectEqualStrings("boss-Monster_Larval.png", n4);
    try std.testing.expect(try pictureName(a, .boss, "../x", .png) == null);
    try std.testing.expect(try pictureName(a, .boss, "", .png) == null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, images);
    try tmp.dir.writeFile(io, .{ .sub_path = "images/agent-1011.webp", .data = "x" });
    const found = (try picture(a, io, tmp.dir, .agent, "1011")).?;
    defer a.free(found);
    try std.testing.expectEqualStrings("agent-1011.webp", found);
    try std.testing.expect(try picture(a, io, tmp.dir, .agent, "1021") == null);
}

test "a rotation is in testing while only a test has dates for it" {
    try std.testing.expect((Rotation{ .kind = .shiyu, .begin = "2026-11-25 04:00:00", .end = "2027-02-03 03:59:59" }).testing());
    try std.testing.expect(!(Rotation{ .kind = .shiyu, .begin = "2026-11-25 04:00:00", .end = "2027-02-03 03:59:59", .live = true }).testing());
    try std.testing.expect(!(Rotation{ .kind = .shiyu }).testing());
}

test "endgame.moe's texts go over nanoka's, buff by buff" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const own: []const marks.Span = &.{.{ .text = "nanoka's" }};
    const details: Details = .{
        .format = details_format,
        .version = "9.9.9+1",
        .modes = &.{.{ .id = 1, .hard = false, .ranks = .{ 3, 2, 1 }, .stages = &.{.{ .title = "Zone", .boss = .{ .name = "Test Golem" }, .buffs = &.{ .{ .id = 11, .title = "Old", .text = own }, .{ .id = 12, .title = "Kept", .text = own } } }}, .picks = &.{.{ .id = 13, .text = own }} }},
        .floor = .{ .number = 5, .shared = &.{.{ .id = 14, .text = own }}, .sides = &.{.{ .name = "Room", .buffs = &.{ .{ .id = 15, .text = own }, .{ .text = own } }, .enemies = &.{.{ .name = "Test Wisp" }} }} },
    };
    const new: []const marks.Span = &.{.{ .text = "endgame.moe's" }};
    const got = try withTexts(a, details, &.{ .{ .id = 11, .title = "New", .text = new }, .{ .id = 12, .text = new }, .{ .id = 13, .text = new }, .{ .id = 14, .text = new }, .{ .id = 15, .text = new }, .{ .text = new } });

    const stage = got.modes[0].stages[0];
    try std.testing.expectEqualStrings("New", stage.buffs[0].title.?);
    // A title only nanoka has stays.
    try std.testing.expectEqualStrings("Kept", stage.buffs[1].title.?);
    for ([_]Buff{ stage.buffs[0], stage.buffs[1], got.modes[0].picks[0], got.floor.?.shared[0], got.floor.?.sides[0].buffs[0] }) |buff| {
        try std.testing.expectEqualStrings("endgame.moe's", buff.text[0].text);
    }
    // One kept without its ID is nobody's.
    try std.testing.expectEqualStrings("nanoka's", got.floor.?.sides[0].buffs[1].text[0].text);
    // The rest is as it was.
    try std.testing.expectEqualStrings("9.9.9+1", got.version);
    try std.testing.expectEqualStrings("Test Golem", stage.boss.name.?);
    try std.testing.expectEqualSlices(u32, &.{ 3, 2, 1 }, &got.modes[0].ranks);
    try std.testing.expectEqual(@as(u32, 5), got.floor.?.number);
    try std.testing.expectEqualStrings("Test Wisp", got.floor.?.sides[0].enemies[0].name.?);
    try std.testing.expectEqualStrings("nanoka's", details.modes[0].stages[0].buffs[0].text[0].text);
}
