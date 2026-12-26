//! The game's marked-up text (`<color=#..>`, `<Term:id>`, `<IconMap:..>`) turned into plain spans
//! the window can draw: disc set bonuses and Shiyu Defense / Deadly Assault buffs use it.

const std = @import("std");

pub const Span = struct {
    text: []const u8,
    /// "#RRGGBB" or "#RRGGBBAA" as the game wrote it; null for plain text.
    color: ?[]const u8 = null,
    /// A term with hover text (noun.json's id).
    term: ?u32 = null,
};
pub const Term = struct { name: []const u8, desc: []const u8 };
pub const Terms = std.json.ArrayHashMap(Term);

const Piece = struct { start: usize, end: usize, color: ?[]const u8, term: ?u32 };

fn sameColor(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

const Builder = struct {
    allocator: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,
    pieces: std.ArrayList(Piece) = .empty,

    fn add(self: *Builder, text: []const u8, color: ?[]const u8, term: ?u32) !void {
        if (text.len == 0) return;
        const start = self.buf.items.len;
        try self.buf.appendSlice(self.allocator, text);
        if (self.pieces.items.len > 0) {
            const last = &self.pieces.items[self.pieces.items.len - 1];
            if (sameColor(last.color, color) and last.term == term) {
                last.end = self.buf.items.len;
                return;
            }
        }
        try self.pieces.append(self.allocator, .{ .start = start, .end = self.buf.items.len, .color = color, .term = term });
    }
};

/// A colour as the game writes it: `#` and 6 or 8 hex digits.
fn validColor(c: []const u8) bool {
    if (c.len != 7 and c.len != 9) return false;
    if (c[0] != '#') return false;
    for (c[1..]) |ch| if (!std.ascii.isHex(ch)) return false;
    return true;
}

/// The game's text as spans: `<color=#..>…</color>` colours, `<Term:id>…</Term>` a term (its text the
/// term's name when the game left it empty), `<IconMap:…>` dropped. Anything else stays as text.
pub fn parse(allocator: std.mem.Allocator, text: []const u8, terms: Terms) ![]const Span {
    var b: Builder = .{ .allocator = allocator };
    var stack: std.ArrayList(?[]const u8) = .empty;
    var i: usize = 0;
    var run_start: usize = 0;
    while (i < text.len) {
        if (text[i] != '<') {
            i += 1;
            continue;
        }
        const rest = text[i..];
        const cur: ?[]const u8 = if (stack.items.len > 0) stack.items[stack.items.len - 1] else null;
        if (std.mem.startsWith(u8, rest, "<color=")) {
            if (std.mem.indexOfScalar(u8, rest, '>')) |close| {
                try b.add(text[run_start..i], cur, null);
                const value = rest["<color=".len..close];
                try stack.append(allocator, if (validColor(value)) value else null);
                i += close + 1;
                run_start = i;
                continue;
            }
        } else if (std.mem.startsWith(u8, rest, "</color>")) {
            try b.add(text[run_start..i], cur, null);
            if (stack.items.len > 0) _ = stack.pop();
            i += "</color>".len;
            run_start = i;
            continue;
        } else if (std.mem.startsWith(u8, rest, "</Term>")) {
            try b.add(text[run_start..i], cur, null);
            i += "</Term>".len;
            run_start = i;
            continue;
        } else if (std.mem.startsWith(u8, rest, "<IconMap:")) {
            if (std.mem.indexOfScalar(u8, rest, '>')) |close| {
                try b.add(text[run_start..i], cur, null);
                i += close + 1;
                run_start = i;
                continue;
            }
        } else if (std.mem.startsWith(u8, rest, "<Term:")) {
            if (std.mem.indexOfScalar(u8, rest, '>')) |close| {
                const id_text = rest["<Term:".len..close];
                if (std.fmt.parseInt(u32, id_text, 10)) |id| {
                    try b.add(text[run_start..i], cur, null);
                    i += close + 1;
                    var inner: []const u8 = "";
                    if (std.mem.indexOf(u8, text[i..], "</Term>")) |end| {
                        inner = text[i .. i + end];
                        i += end + "</Term>".len;
                    }
                    if (inner.len == 0) {
                        if (terms.map.get(id_text)) |t| inner = t.name;
                    }
                    if (inner.len > 0) try b.add(inner, cur, id);
                    run_start = i;
                    continue;
                } else |_| {}
            }
        }
        i += 1;
    }
    const cur: ?[]const u8 = if (stack.items.len > 0) stack.items[stack.items.len - 1] else null;
    try b.add(text[run_start..], cur, null);

    const spans = try allocator.alloc(Span, b.pieces.items.len);
    for (b.pieces.items, 0..) |p, n| {
        spans[n] = .{ .text = b.buf.items[p.start..p.end], .color = p.color, .term = p.term };
    }
    return spans;
}

/// The same text with every mark dropped (a term's name kept).
pub fn plain(allocator: std.mem.Allocator, text: []const u8, terms: Terms) ![]const u8 {
    const spans = try parse(allocator, text, terms);
    var out: std.ArrayList(u8) = .empty;
    for (spans) |s| try out.appendSlice(allocator, s.text);
    return out.items;
}

/// A buff title the game hasn't filled in: "", "TBD", or ending "_Title".
pub fn hiddenTitle(title: []const u8) bool {
    return title.len == 0 or std.mem.eql(u8, title, "TBD") or std.mem.endsWith(u8, title, "_Title");
}

/// A buff text that isn't one yet: the game's own key for it ("69015407_Description"), or "TBD".
pub fn hiddenText(text: []const Span) bool {
    if (text.len != 1) return false;
    const only = std.mem.trim(u8, text[0].text, " \r\n");
    if (std.mem.eql(u8, only, "TBD")) return true;
    const id = std.mem.cutSuffix(u8, only, "_Description") orelse return false;
    for (id) |c| if (!std.ascii.isDigit(c)) return false;
    return id.len != 0;
}

test "a buff text that's only the game's key for it" {
    for ([_][]const u8{ "69015407_Description", "TBD", " 9_Description\n" }) |text| try std.testing.expect(hiddenText(&.{.{ .text = text }}));
    for ([_][]const u8{ "", "_Description", "x9_Description", "Read 69015407_Description.", "Description", "TBD later", "· Fire DMG +15%" }) |text| {
        try std.testing.expect(!hiddenText(&.{.{ .text = text }}));
    }
    try std.testing.expect(!hiddenText(&.{}));
    try std.testing.expect(!hiddenText(&.{ .{ .text = "9_Description" }, .{ .text = " and more" } }));
}

fn expectSpans(want: []const Span, got: []const Span) !void {
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try std.testing.expectEqualStrings(w.text, g.text);
        try std.testing.expectEqual(w.term, g.term);
        try std.testing.expectEqual(w.color == null, g.color == null);
        if (w.color) |c| try std.testing.expectEqualStrings(c, g.color.?);
    }
}

fn testTerms(a: std.mem.Allocator) !Terms {
    var t: Terms = .{};
    try t.map.put(a, "7", .{ .name = "Test Barrier", .desc = "Made-up." });
    return t;
}

const first_text = "Gain <color=#FFAF2C>15% DMG from <Term:7></Term></color>.<IconMap:Icon_X>\nDone";

test "colours, terms and icons become marks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try parse(a, first_text, try testTerms(a));
    try expectSpans(&.{
        .{ .text = "Gain " },
        .{ .text = "15% DMG from ", .color = "#FFAF2C" },
        .{ .text = "Test Barrier", .color = "#FFAF2C", .term = 7 },
        .{ .text = ".\nDone" },
    }, got);
}

test "marks the game gets wrong are read softly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const terms = try testTerms(a);
    try expectSpans(&.{.{ .text = "x" }}, try parse(a, "<color=red>x</color>", terms));
    try expectSpans(&.{.{ .text = "open", .color = "#2BAD00" }}, try parse(a, "<color=#2BAD00>open", terms));
    try expectSpans(&.{.{ .text = "ab" }}, try parse(a, "a</color>b", terms));
    try expectSpans(&.{.{ .text = "<b>bold</b>" }}, try parse(a, "<b>bold</b>", terms));
    try expectSpans(&.{.{ .text = "z" }}, try parse(a, "<Term:99></Term>z", terms));
}

test "nested colours, eight-digit and bad colours, and joining" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const terms = try testTerms(a);
    try expectSpans(&.{
        .{ .text = "a", .color = "#111111" },
        .{ .text = "b", .color = "#222222AA" },
        .{ .text = "c", .color = "#111111" },
        .{ .text = "d" },
    }, try parse(a, "<color=#111111>a<color=#222222AA>b</color>c</color>d", terms));
    // A term inside nested colours takes the innermost one.
    try expectSpans(&.{
        .{ .text = "Test Barrier", .color = "#222222", .term = 7 },
    }, try parse(a, "<color=#111111><color=#222222><Term:7></Term></color></color>", terms));
    // Wrong length or non-hex digits give no colour.
    try expectSpans(&.{.{ .text = "ab" }}, try parse(a, "<color=#12345>a</color><color=#12345G>b</color>", terms));
    try expectSpans(&.{.{ .text = "x" }}, try parse(a, "<color=#1234567>x</color>", terms));
    // Neighbours with the same colour join; a different term does not.
    try expectSpans(&.{.{ .text = "ab", .color = "#111111" }}, try parse(a, "<color=#111111>a</color><color=#111111>b</color>", terms));
    try expectSpans(&.{
        .{ .text = "a", .color = "#111111", .term = 7 },
        .{ .text = "b", .color = "#111111", .term = 8 },
    }, try parse(a, "<color=#111111><Term:7>a</Term><Term:8>b</Term></color>", terms));
}

test "stray term ends and terms with their own text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const terms = try testTerms(a);
    try expectSpans(&.{.{ .text = "ab" }}, try parse(a, "a</Term>b", terms));
    try expectSpans(&.{
        .{ .text = "see " },
        .{ .text = "own words", .term = 7 },
    }, try parse(a, "see <Term:7>own words</Term>", terms));
}

test "plain text and hidden titles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try plain(a, first_text, try testTerms(a));
    try std.testing.expectEqualStrings("Gain 15% DMG from Test Barrier.\nDone", got);
    try std.testing.expect(hiddenTitle(""));
    try std.testing.expect(hiddenTitle("TBD"));
    try std.testing.expect(hiddenTitle("69014406_Title"));
    try std.testing.expect(!hiddenTitle("Hard Mode"));
}
