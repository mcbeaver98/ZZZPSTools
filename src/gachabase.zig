//! zzz.gachabase.net's page addresses, and a picture's address read from a page's `og:image`.

const std = @import("std");
const gameinfo = @import("gameinfo.zig");

pub const site = "zzz.gachabase.net";
/// Only this much of a page is read: its `og:image` is in its head.
pub const page_max = 64 * 1024;

/// https://zzz.gachabase.net/agents/<id>, /w-engines/<id>, /drive-discs/<set id × 100>, /bangboo/<id>; null for boss and element.
pub fn pageUrl(allocator: std.mem.Allocator, kind: gameinfo.Kind, id: u32) !?[]const u8 {
    const folder: []const u8, const number: u64 = switch (kind) {
        .agent => .{ "agents", id },
        .w_engine => .{ "w-engines", id },
        .disc_set => .{ "drive-discs", @as(u64, id) * 100 },
        .bangboo => .{ "bangboo", id },
        .boss, .element => return null,
    };
    return try std.fmt.allocPrint(allocator, "https://" ++ site ++ "/{s}/{d}", .{ folder, number });
}

/// From the page's `og:image`: https://cdn.gachabase.net/<the part after /plain/>. Null when there's none
/// yet: no og:image, a bare number, or no /plain/.
pub fn pictureUrl(allocator: std.mem.Allocator, page: []const u8) !?[]const u8 {
    const content = ogImage(page) orelse return null;
    if (allDigits(content)) return null;
    const plain = "/plain/";
    const at = std.mem.indexOf(u8, content, plain) orelse return null;
    const rest = content[at + plain.len ..];
    if (rest.len == 0) return null;
    return try std.fmt.allocPrint(allocator, "https://cdn.gachabase.net/{s}", .{rest});
}

fn allDigits(text: []const u8) bool {
    for (text) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// The `content` of the first whole `<meta>` tag whose `property` is `og:image`; null without one.
fn ogImage(page: []const u8) ?[]const u8 {
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, page, at, '<')) |open| {
        at = open + 1;
        const name = "<meta";
        if (!std.ascii.startsWithIgnoreCase(page[open..], name)) continue;
        var tag: Attributes = .{ .text = page, .at = open + name.len };
        // "<metadata" is another tag.
        if (tag.at < page.len and !std.ascii.isWhitespace(page[tag.at]) and page[tag.at] != '/' and page[tag.at] != '>') continue;
        var property: ?[]const u8 = null;
        var content: ?[]const u8 = null;
        while (tag.next()) |attribute| {
            if (std.ascii.eqlIgnoreCase(attribute.name, "property")) property = attribute.value;
            if (std.ascii.eqlIgnoreCase(attribute.name, "content")) content = attribute.value;
        }
        // Cut off before its `>`: the rest of the page isn't here.
        if (!tag.closed) return null;
        if (property) |value| if (std.mem.eql(u8, value, "og:image")) return content;
        at = tag.at;
    }
    return null;
}

/// A tag's attributes, read from just after its name up to its `>`.
const Attributes = struct {
    text: []const u8,
    at: usize,
    /// The tag's `>` was reached.
    closed: bool = false,

    const Attribute = struct { name: []const u8, value: ?[]const u8 };

    fn skipSpaces(self: *Attributes) void {
        while (self.at < self.text.len and std.ascii.isWhitespace(self.text[self.at])) self.at += 1;
    }

    /// The next attribute; null at the tag's end or the text's.
    fn next(self: *Attributes) ?Attribute {
        const t = self.text;
        while (self.at < t.len and (std.ascii.isWhitespace(t[self.at]) or t[self.at] == '/')) self.at += 1;
        if (self.at >= t.len) return null;
        if (t[self.at] == '>') {
            self.at += 1;
            self.closed = true;
            return null;
        }
        const name_start = self.at;
        while (self.at < t.len and !std.ascii.isWhitespace(t[self.at]) and t[self.at] != '=' and t[self.at] != '>' and t[self.at] != '/') self.at += 1;
        const name = t[name_start..self.at];
        self.skipSpaces();
        if (self.at >= t.len or t[self.at] != '=') return .{ .name = name, .value = null };
        self.at += 1;
        self.skipSpaces();
        if (self.at >= t.len) return null;
        const quote = t[self.at];
        if (quote == '"' or quote == '\'') {
            const end = std.mem.indexOfScalarPos(u8, t, self.at + 1, quote) orelse {
                self.at = t.len;
                return null;
            };
            const value = t[self.at + 1 .. end];
            self.at = end + 1;
            return .{ .name = name, .value = value };
        }
        const value_start = self.at;
        while (self.at < t.len and !std.ascii.isWhitespace(t[self.at]) and t[self.at] != '>') self.at += 1;
        return .{ .name = name, .value = t[value_start..self.at] };
    }
};

test "gachabase's pages are found by kind and ID" {
    const a = std.testing.allocator;
    const Case = struct { kind: gameinfo.Kind, id: u32, url: []const u8 };
    for ([_]Case{
        .{ .kind = .agent, .id = 1011, .url = "https://zzz.gachabase.net/agents/1011" },
        .{ .kind = .w_engine, .id = 14164, .url = "https://zzz.gachabase.net/w-engines/14164" },
        .{ .kind = .disc_set, .id = 328, .url = "https://zzz.gachabase.net/drive-discs/32800" },
        .{ .kind = .bangboo, .id = 54001, .url = "https://zzz.gachabase.net/bangboo/54001" },
    }) |case| {
        const url = (try pageUrl(a, case.kind, case.id)) orelse return error.NoAddress;
        defer a.free(url);
        try std.testing.expectEqualStrings(case.url, url);
    }
    try std.testing.expect(try pageUrl(a, .boss, 1011) == null);
    try std.testing.expect(try pageUrl(a, .element, 1011) == null);
}

test "a page's og:image gives the picture's address, or nothing yet" {
    const a = std.testing.allocator;
    for ([_][]const u8{
        "<html><head><meta property=\"og:image\" content=\"https://i.gachabase.net/SIG/q:50/f:webp/plain/zzz/assets/abc123.png\"/></head>",
        // The attributes the other way round.
        "<head><meta content=\"https://i.gachabase.net/SIG/q:50/f:webp/plain/zzz/assets/abc123.png\" property=\"og:image\"/>",
        // Single quotes, upper case, and other tags first (og:image:alt isn't og:image).
        "<meta property='og:image:alt' content='Testa'><meta name='twitter:card' content='summary'>" ++
            "<META Property='og:image' Content='https://i.gachabase.net/SIG/q:50/f:webp/plain/zzz/assets/abc123.png'>",
    }) |page| {
        const url = (try pictureUrl(a, page)) orelse return error.NoAddress;
        defer a.free(url);
        try std.testing.expectEqualStrings("https://cdn.gachabase.net/zzz/assets/abc123.png", url);
    }
    for ([_][]const u8{
        // A bare number: no picture yet.
        "<meta property=\"og:image\" content=\"12345\"/>",
        // No og:image.
        "<head><meta property=\"og:title\" content=\"Testa\"/></head>",
        // No /plain/.
        "<meta property=\"og:image\" content=\"https://i.gachabase.net/SIG/q:50/f:webp/zzz/assets/abc123.png\"/>",
        "",
        // Cut off before the tag ends: only the text given is read.
        "<meta property=\"og:image\" content=\"https://i.gachabase.net/SIG/q:50/f:webp/plain/zzz/assets/abc",
    }) |page| {
        try std.testing.expect(try pictureUrl(a, page) == null);
    }
}
