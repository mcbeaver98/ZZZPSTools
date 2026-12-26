//! endgame.moe: the current English texts of the buffs in the Shiyu Defense / Deadly Assault rotations still
//! in testing, where nanoka's are often late (spec 2026-12-26). Everything else about a rotation is nanoka's.

const std = @import("std");
const gameinfo = @import("gameinfo.zig");
const marks = @import("marks.zig");

pub const site = "endgame.moe";
/// Its Shiyu Defense list, which names the newest version it has texts for.
pub const version_url = "https://" ++ site ++ "/api/shiyu";
/// Only this much of an answer is read: the list is 24 KB, a rotation's texts under 10.
pub const answer_max = 512 * 1024;
/// How long until it's asked again.
pub const ask_every_s = 24 * 60 * 60;

/// The buff texts of rotation `id` as of `version`; a rotation it has none for is a 400.
pub fn textsUrl(allocator: std.mem.Allocator, kind: gameinfo.RotationKind, id: u32, version: []const u8) ![]const u8 {
    const which: []const u8 = switch (kind) {
        .deadly_assault => "da-buffs",
        .shiyu => "shiyu-buffs",
    };
    const plain = try std.mem.replaceOwned(u8, allocator, version, "+", "%2B");
    defer allocator.free(plain);
    return std.fmt.allocPrint(allocator, "https://" ++ site ++ "/api/beta-changes?{s}={d}&version={s}", .{ which, id, plain });
}

/// The version in the list's answer; error.SiteChanged when there's none that could be one.
pub fn readVersion(arena: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    const version = try textOf(try objectOf(arena, bytes), "version");
    if (version.len == 0 or version.len > 64) return error.SiteChanged;
    // It goes into the next address.
    for (version) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '+' and c != '-') return error.SiteChanged;
    return version;
}

/// A rotation's texts, by buff. error.SiteChanged for another shape, and for another version than asked.
pub fn readTexts(arena: std.mem.Allocator, bytes: []const u8, version: []const u8, terms: marks.Terms) ![]const gameinfo.Buff {
    const root = try objectOf(arena, bytes);
    if (!std.mem.eql(u8, try textOf(root, "version"), version)) return error.SiteChanged;
    const buffs = root.get("buffs") orelse return error.SiteChanged;
    if (buffs != .object) return error.SiteChanged;
    var out: std.ArrayList(gameinfo.Buff) = .empty;
    for (buffs.object.keys(), buffs.object.values()) |key, entry| {
        const id = std.fmt.parseInt(u32, key, 10) catch continue;
        if (entry != .object) continue;
        const text = try marks.parse(arena, textOf(entry.object, "desc") catch continue, terms);
        if (text.len == 0 or marks.hiddenText(text)) continue;
        const title = textOf(entry.object, "title") catch "";
        try out.append(arena, .{ .id = id, .title = if (marks.hiddenTitle(title)) null else title, .text = text });
    }
    return out.items;
}

fn objectOf(arena: std.mem.Allocator, bytes: []const u8) !std.json.ObjectMap {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.SiteChanged,
    };
    return if (root == .object) root.object else error.SiteChanged;
}

fn textOf(object: std.json.ObjectMap, name: []const u8) error{SiteChanged}![]const u8 {
    const value = object.get(name) orelse return error.SiteChanged;
    return if (value == .string) value.string else error.SiteChanged;
}

test "its addresses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("https://endgame.moe/api/shiyu", version_url);
    try std.testing.expectEqualStrings("https://endgame.moe/api/beta-changes?da-buffs=990541&version=9.9.9%2B12", try textsUrl(a, .deadly_assault, 990541, "9.9.9+12"));
    try std.testing.expectEqualStrings("https://endgame.moe/api/beta-changes?shiyu-buffs=980661&version=9.9.9%2B12", try textsUrl(a, .shiyu, 980661, "9.9.9+12"));
}

test "its version, and what isn't one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("9.9.9+12", try readVersion(a, "{\"schema\":1,\"version\":\"9.9.9+12\",\"rows\":[]}"));
    for ([_][]const u8{
        "",
        "<html></html>",
        "[]",
        "{}",
        "{\"version\":9}",
        "{\"version\":\"\"}",
        // It goes into an address.
        "{\"version\":\"9.9.9&da-buffs=1\"}",
        "{\"version\":\"9.9.9 12\"}",
        "{\"version\":\"" ++ @as([65]u8, @splat('9')) ++ "\"}",
    }) |bytes| try std.testing.expectError(error.SiteChanged, readVersion(a, bytes));
}

test "a rotation's texts, by buff" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const answer =
        \\{"version":"9.9.9+12","buffs":{
        \\ "9101":{"title":"Wind Song","desc":"· [Stun] Agents' Daze <color=#2BAD00>increases by 15%</color>."},
        \\ "9102":{"title":"TBD","desc":"· Plain."},
        \\ "9103":{"title":"","desc":""},
        \\ "9104":{"desc":"9104_Description"},
        \\ "odd":{"title":"Not an ID","desc":"x"},
        \\ "9105":7}}
    ;
    const got = try readTexts(a, answer, "9.9.9+12", .{});
    // Those with no text say nothing.
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqual(@as(u32, 9101), got[0].id);
    try std.testing.expectEqualStrings("Wind Song", got[0].title.?);
    try std.testing.expectEqual(@as(usize, 3), got[0].text.len);
    try std.testing.expectEqualStrings("increases by 15%", got[0].text[1].text);
    try std.testing.expectEqualStrings("#2BAD00", got[0].text[1].color.?);
    try std.testing.expectEqual(@as(u32, 9102), got[1].id);
    try std.testing.expect(got[1].title == null);

    try std.testing.expectError(error.SiteChanged, readTexts(a, answer, "9.9.9+13", .{}));
    for ([_][]const u8{ "", "[]", "{\"status\":\"invalid\"}", "{\"version\":\"9.9.9+12\"}", "{\"version\":\"9.9.9+12\",\"buffs\":[]}" }) |bytes| {
        try std.testing.expectError(error.SiteChanged, readTexts(a, bytes, "9.9.9+12", .{}));
    }
}
