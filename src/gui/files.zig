//! What the page may load: the page's own files, served from inside the exe, pictures from
//! the `images` folder next to it, and nothing else. Also where links may go.

const std = @import("std");
const menu = @import("menu.zig");

/// The one address the page lives at. The engine maps it to our own handler; nothing
/// else is ever answered.
pub const origin = "https://zzzpstools.localhost";

pub const PageFile = struct { path: []const u8, mime: []const u8, bytes: []const u8 };

const html = "text/html; charset=utf-8";
const css = "text/css; charset=utf-8";
const js = "text/javascript; charset=utf-8";

/// index.html, tokens.css, parts.css, parts.js, app.js, an empty preview.js, gear.js (what the
/// Change screens that add gear share), the first launch's screens/welcome.js (no menu row's), then
/// one file per screen row with a script. The preview's fake engine only exists when the page is
/// opened in a browser; in the exe the file is empty.
pub const page_files: []const PageFile = &built;

const built = blk: {
    var count: usize = 8;
    for (menu.screens) |screen| {
        if (screen.script != null) count += 1;
    }
    var list: [count]PageFile = undefined;
    list[0] = .{ .path = "/", .mime = html, .bytes = @embedFile("page/index.html") };
    list[1] = .{ .path = "/tokens.css", .mime = css, .bytes = @embedFile("page/tokens.css") };
    list[2] = .{ .path = "/parts.css", .mime = css, .bytes = @embedFile("page/parts.css") };
    list[3] = .{ .path = "/parts.js", .mime = js, .bytes = @embedFile("page/parts.js") };
    list[4] = .{ .path = "/app.js", .mime = js, .bytes = @embedFile("page/app.js") };
    list[5] = .{ .path = "/preview.js", .mime = js, .bytes = "" };
    list[6] = .{ .path = "/gear.js", .mime = js, .bytes = @embedFile("page/gear.js") };
    list[7] = .{ .path = "/screens/welcome.js", .mime = js, .bytes = @embedFile("page/screens/welcome.js") };
    var next: usize = 8;
    for (menu.screens) |screen| {
        if (screen.script) |script| {
            list[next] = .{ .path = "/" ++ script, .mime = js, .bytes = @embedFile("page/" ++ script) };
            next += 1;
        }
    }
    break :blk list;
};

pub const Route = union(enum) {
    page: PageFile,
    /// The file's name inside `images\`.
    picture: []const u8,
    refused,
};

/// What a request for `uri` gets. Anything but our own origin is refused.
pub fn route(uri: []const u8) Route {
    if (!std.mem.startsWith(u8, uri, origin ++ "/")) return .refused;
    var path = uri[origin.len..];
    if (std.mem.findAny(u8, path, "?#")) |i| path = path[0..i];
    for (page_files) |file| {
        if (std.mem.eql(u8, path, file.path)) return .{ .page = file };
    }
    const images = "/images/";
    if (!std.mem.startsWith(u8, path, images)) return .refused;
    const name = path[images.len..];
    if (isPictureName(name)) return .{ .picture = name };
    return .refused;
}

fn isPictureName(name: []const u8) bool {
    if (name.len == 0 or name[0] == '.') return false;
    for (name) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '_', '.', '-' => {},
        else => return false,
    };
    const stem = name[0..(std.mem.findScalar(u8, name, '.') orelse name.len)];
    if (isDeviceName(stem)) return false;
    return !std.mem.eql(u8, mimeFor(name), "application/octet-stream");
}

/// Windows opens these names as devices, whatever the extension.
fn isDeviceName(stem: []const u8) bool {
    for ([_][]const u8{ "CON", "PRN", "AUX", "NUL" }) |d| {
        if (std.ascii.eqlIgnoreCase(stem, d)) return true;
    }
    if (stem.len == 4 and stem[3] >= '1' and stem[3] <= '9') {
        return std.ascii.eqlIgnoreCase(stem[0..3], "COM") or std.ascii.eqlIgnoreCase(stem[0..3], "LPT");
    }
    return false;
}

/// The content type of a picture, by its extension in any case.
pub fn mimeFor(name: []const u8) []const u8 {
    const exts = [_]struct { ext: []const u8, mime: []const u8 }{
        .{ .ext = ".png", .mime = "image/png" },
        .{ .ext = ".webp", .mime = "image/webp" },
        .{ .ext = ".jpg", .mime = "image/jpeg" },
        .{ .ext = ".jpeg", .mime = "image/jpeg" },
    };
    for (exts) |e| {
        if (std.ascii.endsWithIgnoreCase(name, e.ext)) return e.mime;
    }
    return "application/octet-stream";
}

/// `<root>\images\<name>`, where `root` is the folder holding ZZZPSTools.exe.
pub fn picturePath(allocator: std.mem.Allocator, root: []const u8, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}\\images\\{s}", .{ root, name });
}

/// One line of Browse's "files of type" list: what the list shows and what it matches.
pub const Filter = struct { name: []const u8, pattern: []const u8 };

/// Browse's filter for a file question that takes `types` (".ziff", ".tar.zst"): the name is
/// "*.ziff, *.zip", the pattern "*.ziff;*.zip". No types: any file. Both are owned by `allocator`.
pub fn browseFilter(allocator: std.mem.Allocator, types: []const []const u8) !Filter {
    if (types.len == 0) {
        const name = try allocator.dupe(u8, "All files");
        errdefer allocator.free(name);
        return .{ .name = name, .pattern = try allocator.dupe(u8, "*.*") };
    }
    const name = try listed(allocator, types, ", ");
    errdefer allocator.free(name);
    return .{ .name = name, .pattern = try listed(allocator, types, ";") };
}

/// `types` each with "*" in front, with `between` between them.
fn listed(allocator: std.mem.Allocator, types: []const []const u8, between: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (types, 0..) |ending, n| {
        if (n != 0) try out.appendSlice(allocator, between);
        try out.append(allocator, '*');
        try out.appendSlice(allocator, ending);
    }
    return out.toOwnedSlice(allocator);
}

pub const Navigation = enum { allow, browser, refuse };

/// Where the page may go: our own address stays in the window, web links go to the
/// usual browser, anything else (file:, data:, javascript:, about:) is refused.
pub fn navigation(uri: []const u8) Navigation {
    if (std.mem.startsWith(u8, uri, origin)) {
        const rest = uri[origin.len..];
        if (rest.len == 0 or rest[0] == '/' or rest[0] == '?' or rest[0] == '#') return .allow;
    }
    if (std.ascii.startsWithIgnoreCase(uri, "https://") or std.ascii.startsWithIgnoreCase(uri, "http://")) return .browser;
    return .refuse;
}

test "the page and pictures come from inside ZZZPSTools, and nothing else loads" {
    try std.testing.expectEqualStrings("text/html; charset=utf-8", route("https://zzzpstools.localhost/").page.mime);
    try std.testing.expectEqualStrings("/", route("https://zzzpstools.localhost/?from=start#top").page.path);
    try std.testing.expectEqualStrings("test.png", route("https://zzzpstools.localhost/images/test.png").picture);
    try std.testing.expectEqualStrings("a_1-b.WEBP", route("https://zzzpstools.localhost/images/a_1-b.WEBP?v=2").picture);
    try std.testing.expectEqualStrings("console.png", route("https://zzzpstools.localhost/images/console.png").picture);
    try std.testing.expectEqualStrings("com10.png", route("https://zzzpstools.localhost/images/com10.png").picture);
    for ([_][]const u8{
        "https://example.com/",
        "http://zzzpstools.localhost/",
        "https://zzzpstools.localhost.example.com/",
        "https://zzzpstools.localhost/favicon.ico",
        "https://zzzpstools.localhost/images/",
        "https://zzzpstools.localhost/images/../ZZZPSTools.exe",
        "https://zzzpstools.localhost/images/%2e%2e/state.zon",
        "https://zzzpstools.localhost/images/sub/test.png",
        "https://zzzpstools.localhost/images/a\\b.png",
        "https://zzzpstools.localhost/images/.png",
        "https://zzzpstools.localhost/images/test.exe",
        "https://zzzpstools.localhost/images/con.png",
        "https://zzzpstools.localhost/images/NUL.webp",
        "https://zzzpstools.localhost/images/com1.jpg",
        "https://zzzpstools.localhost/images/Lpt9.png",
        "file:///C:/Windows/win.ini",
    }) |uri| try std.testing.expect(route(uri) == .refused);
}

test "the window serves every page file, and an empty file for the preview's fake engine" {
    const preview = route(origin ++ "/preview.js").page;
    try std.testing.expectEqual(@as(usize, 0), preview.bytes.len);
    try std.testing.expectEqualStrings("text/javascript; charset=utf-8", preview.mime);
    const settings = route(origin ++ "/screens/settings.js").page;
    try std.testing.expect(settings.bytes.len > 0);
    try std.testing.expectEqualStrings("text/javascript; charset=utf-8", settings.mime);
    const update = route(origin ++ "/screens/update.js").page;
    try std.testing.expect(update.bytes.len > 0);
    try std.testing.expectEqualStrings("text/javascript; charset=utf-8", update.mime);
    const saves = route(origin ++ "/screens/saves.js").page;
    try std.testing.expect(saves.bytes.len > 0);
    try std.testing.expectEqualStrings("text/javascript; charset=utf-8", saves.mime);
    const battles = route(origin ++ "/screens/battles.js").page;
    try std.testing.expect(battles.bytes.len > 0);
    try std.testing.expectEqualStrings("text/javascript; charset=utf-8", battles.mime);
    const play = route(origin ++ "/screens/play.js").page;
    try std.testing.expect(play.bytes.len > 0);
    try std.testing.expectEqualStrings("text/javascript; charset=utf-8", play.mime);
    // What the Change screens that add gear share.
    const gear = route(origin ++ "/gear.js").page;
    try std.testing.expect(gear.bytes.len > 0);
    try std.testing.expectEqualStrings("text/javascript; charset=utf-8", gear.mime);
    // The first launch's page is fixed: it is no menu row's.
    const welcome = route(origin ++ "/screens/welcome.js").page;
    try std.testing.expect(welcome.bytes.len > 0);
    try std.testing.expectEqualStrings("text/javascript; charset=utf-8", welcome.mime);
    try std.testing.expectEqualStrings("text/css; charset=utf-8", route(origin ++ "/tokens.css").page.mime);
    try std.testing.expect(std.mem.startsWith(u8, route(origin ++ "/").page.bytes, "<!doctype html>"));
    // The old test page is gone, and no path climbs out of the files.
    try std.testing.expect(route(origin ++ "/test.html") == .refused);
    try std.testing.expect(route(origin ++ "/screens/../state.zon") == .refused);
    try std.testing.expect(route(origin ++ "/screens/") == .refused);
}

test "every screen row's script is served" {
    for (menu.screens) |screen| {
        const script = screen.script orelse continue;
        var buffer: [128]u8 = undefined;
        const full = try std.fmt.bufPrint(&buffer, "{s}/{s}", .{ origin, script });
        try std.testing.expectEqualStrings("text/javascript; charset=utf-8", route(full).page.mime);
    }
}

test "the page names only files the window serves" {
    const index = route(origin ++ "/").page.bytes;
    var named: usize = 0;
    for ([_][]const u8{ "src=\"", "href=\"" }) |attribute| {
        var rest: []const u8 = index;
        while (std.mem.find(u8, rest, attribute)) |at| {
            const start = at + attribute.len;
            const end = std.mem.findScalarPos(u8, rest, start, '"') orelse return error.TestUnexpectedResult;
            var buffer: [128]u8 = undefined;
            const uri = try std.fmt.bufPrint(&buffer, "{s}/{s}", .{ origin, rest[start..end] });
            try std.testing.expect(route(uri) == .page);
            named += 1;
            rest = rest[end..];
        }
    }
    // Two style sheets and five scripts.
    try std.testing.expectEqual(@as(usize, 7), named);
}

test "a picture's file is in images next to ZZZPSTools, whatever the folder is called" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("D:\\Spiele\\ZZZ Tools ü\\images\\test.png", try picturePath(arena.allocator(), "D:\\Spiele\\ZZZ Tools ü", "test.png"));
    try std.testing.expectEqualStrings("image/png", mimeFor("test.PNG"));
    try std.testing.expectEqualStrings("image/webp", mimeFor("1011.webp"));
    try std.testing.expectEqualStrings("image/jpeg", mimeFor("boss.jpeg"));
}

/// `sheet` without its /* comments */.
fn withoutComments(allocator: std.mem.Allocator, sheet: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = sheet;
    while (std.mem.find(u8, rest, "/*")) |start| {
        try out.appendSlice(allocator, rest[0..start]);
        const length = std.mem.find(u8, rest[start + 2 ..], "*/") orelse return error.UnclosedComment;
        rest = rest[start + 2 + length + 2 ..];
    }
    try out.appendSlice(allocator, rest);
    return out.items;
}

/// The custom properties (`--name`) declared in the one block whose selector is `selector`.
fn tokenNames(allocator: std.mem.Allocator, sheet: []const u8, selector: []const u8) ![]const []const u8 {
    const at = std.mem.find(u8, sheet, selector) orelse return error.NoSuchBlock;
    const after = at + selector.len;
    if (std.mem.find(u8, sheet[after..], selector) != null) return error.SelectorTwice;
    const open = std.mem.findScalarPos(u8, sheet, after, '{') orelse return error.NoSuchBlock;
    // The selector stands alone: nothing else shares its block.
    if (std.mem.trim(u8, sheet[after..open], " \t\r\n").len != 0) return error.SharedBlock;
    const close = std.mem.findScalarPos(u8, sheet, open, '}') orelse return error.NoSuchBlock;
    var names: std.ArrayList([]const u8) = .empty;
    var declarations = std.mem.splitScalar(u8, sheet[open + 1 .. close], ';');
    while (declarations.next()) |declaration| {
        const text = std.mem.trim(u8, declaration, " \t\r\n");
        if (!std.mem.startsWith(u8, text, "--")) continue;
        const colon = std.mem.findScalar(u8, text, ':') orelse return error.NoValue;
        try names.append(allocator, std.mem.trim(u8, text[0..colon], " \t"));
    }
    return names.items;
}

fn hasName(names: []const []const u8, name: []const u8) bool {
    for (names) |each| if (std.mem.eql(u8, each, name)) return true;
    return false;
}

test "dark and light define the same tokens" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sheet = try withoutComments(a, @embedFile("page/tokens.css"));
    const light = try tokenNames(a, sheet, ":root[data-theme=\"light\"]");
    const dark = try tokenNames(a, sheet, ":root[data-theme=\"dark\"]");
    try std.testing.expect(light.len > 0);
    const themes = [_]struct { name: []const u8, has: []const []const u8, other: []const u8, other_has: []const []const u8 }{
        .{ .name = "light", .has = light, .other = "dark", .other_has = dark },
        .{ .name = "dark", .has = dark, .other = "light", .other_has = light },
    };
    for (themes) |theme| {
        for (theme.has, 0..) |name, i| {
            if (!hasName(theme.other_has, name)) {
                std.debug.print("{s} is in {s} but not in {s}\n", .{ name, theme.name, theme.other });
                return error.TokenMissing;
            }
            if (hasName(theme.has[i + 1 ..], name)) {
                std.debug.print("{s} is set twice in {s}\n", .{ name, theme.name });
                return error.TokenTwice;
            }
        }
    }
}

test "the page stays on its own address, and links go to the browser" {
    try std.testing.expectEqual(Navigation.allow, navigation("https://zzzpstools.localhost/"));
    try std.testing.expectEqual(Navigation.browser, navigation("https://developer.microsoft.com/microsoft-edge/webview2/"));
    try std.testing.expectEqual(Navigation.browser, navigation("http://example.com/"));
    try std.testing.expectEqual(Navigation.browser, navigation("https://zzzpstools.localhost.example.com/"));
    try std.testing.expectEqual(Navigation.refuse, navigation("file:///C:/Users/Pat/Desktop/notes.txt"));
    try std.testing.expectEqual(Navigation.refuse, navigation("javascript:alert(1)"));
    try std.testing.expectEqual(Navigation.refuse, navigation("data:text/html,hi"));
}

test "Browse's filter lists the endings a question takes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const several = try browseFilter(a, &.{ ".ziff", ".zip", ".tar.zst" });
    try std.testing.expectEqualStrings("*.ziff, *.zip, *.tar.zst", several.name);
    try std.testing.expectEqualStrings("*.ziff;*.zip;*.tar.zst", several.pattern);
    const one = try browseFilter(a, &.{".dll"});
    try std.testing.expectEqualStrings("*.dll", one.name);
    try std.testing.expectEqualStrings("*.dll", one.pattern);
    const any = try browseFilter(a, &.{});
    try std.testing.expectEqualStrings("All files", any.name);
    try std.testing.expectEqualStrings("*.*", any.pattern);
}
