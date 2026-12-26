//! `settings.zon`: the window's own settings (theme, update notices, where the window sits).

const std = @import("std");
const swap = @import("../swap.zig");

pub const file_name = "settings.zon";

/// A file bigger than this is not a settings file.
const max_size = 64 * 1024;

pub const Theme = enum { follow, dark, light };

/// Where the window sat when it was closed.
pub const Placement = struct { x: i32, y: i32, width: i32, height: i32, maximized: bool = false };

pub const Settings = struct {
    format: u32 = 1,
    theme: Theme = .follow,
    show_updates: bool = true,
    other_updates: bool = false,
    window: ?Placement = null,
};

pub const Loaded = struct {
    settings: Settings,
    /// A file was there but could not be read as settings, so the defaults are used.
    damaged: bool,
};

/// Reads `settings.zon` from `root`. Never fails: no file, or one that can't be used, gives
/// the defaults (`damaged` says which). Allocated with `arena`.
pub fn load(arena: std.mem.Allocator, io: std.Io, root: std.Io.Dir) Loaded {
    const text = root.readFileAllocOptions(io, file_name, arena, .limited(max_size), .of(u8), 0) catch |err| switch (err) {
        error.FileNotFound => return .{ .settings = .{}, .damaged = false },
        else => return .{ .settings = .{}, .damaged = true },
    };
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const settings = std.zon.parse.fromSlice(Settings, .{
        .gpa = arena,
        .arena = arena,
        .source = text,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch return .{ .settings = .{}, .damaged = true };
    return .{ .settings = settings, .damaged = false };
}

/// Writes `settings.zon` through a temporary file and a rename, so it's never half-written.
pub fn save(io: std.Io, root: std.Io.Dir, settings: Settings) !void {
    var atomic = try root.createFileAtomic(io, file_name, .{ .replace = true });
    defer atomic.deinit(io);
    var buffer: [1024]u8 = undefined;
    var writer = atomic.file.writer(io, &buffer);
    try std.zon.stringify.serialize(settings, .{}, &writer.interface);
    try writer.interface.writeByte('\n');
    try writer.interface.flush();
    try swap.replace(io, &atomic);
}

/// "Updates for other servers" only counts while "Show new updates" is on.
pub fn othersOn(s: Settings) bool {
    return s.other_updates and s.show_updates;
}

/// Whether the window draws dark: Dark or Light when picked, otherwise as Windows does.
pub fn dark(theme: Theme, windows_dark: bool) bool {
    return switch (theme) {
        .follow => windows_dark,
        .dark => true,
        .light => false,
    };
}

test "settings.zon: a missing file gives the defaults" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const loaded = load(arena.allocator(), std.testing.io, tmp.dir);
    try std.testing.expectEqual(Theme.follow, loaded.settings.theme);
    try std.testing.expect(loaded.settings.show_updates);
    try std.testing.expect(!loaded.settings.other_updates);
    try std.testing.expect(loaded.settings.window == null);
    try std.testing.expect(!loaded.damaged);
}

test "settings.zon: an older file takes defaults for what it lacks, and unknown fields are ignored" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = ".{ .theme = .dark }" });
    const older = load(arena.allocator(), io, tmp.dir);
    try std.testing.expectEqual(Theme.dark, older.settings.theme);
    try std.testing.expect(older.settings.show_updates);
    try std.testing.expect(!older.damaged);

    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = ".{ .theme = .light, .later_field = 3 }" });
    const newer = load(arena.allocator(), io, tmp.dir);
    try std.testing.expectEqual(Theme.light, newer.settings.theme);
    try std.testing.expect(!newer.damaged);
}

test "settings.zon: a damaged file gives the defaults and says so" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = "not zon" });
    const loaded = load(arena.allocator(), io, tmp.dir);
    try std.testing.expectEqual(Theme.follow, loaded.settings.theme);
    try std.testing.expect(loaded.settings.show_updates);
    try std.testing.expect(loaded.damaged);
}

test "settings.zon round-trips, window position included" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try save(io, tmp.dir, .{
        .theme = .light,
        .show_updates = false,
        .other_updates = true,
        .window = .{ .x = -1200, .y = 40, .width = 1280, .height = 860, .maximized = true },
    });
    const loaded = load(arena.allocator(), io, tmp.dir);
    try std.testing.expect(!loaded.damaged);
    try std.testing.expectEqual(Theme.light, loaded.settings.theme);
    try std.testing.expect(!loaded.settings.show_updates);
    try std.testing.expect(loaded.settings.other_updates);
    const window = loaded.settings.window.?;
    try std.testing.expectEqual(@as(i32, -1200), window.x);
    try std.testing.expectEqual(@as(i32, 40), window.y);
    try std.testing.expectEqual(@as(i32, 1280), window.width);
    try std.testing.expectEqual(@as(i32, 860), window.height);
    try std.testing.expect(window.maximized);

    var it = tmp.dir.iterate();
    var names: usize = 0;
    while (try it.next(io)) |entry| {
        try std.testing.expectEqualStrings(file_name, entry.name);
        names += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), names);
}

test "Updates for other servers only counts with Show new updates on" {
    try std.testing.expect(othersOn(.{ .other_updates = true }));
    try std.testing.expect(!othersOn(.{ .show_updates = false, .other_updates = true }));
}

test "the theme follows Windows unless Dark or Light is picked" {
    try std.testing.expect(dark(.follow, true));
    try std.testing.expect(!dark(.follow, false));
    try std.testing.expect(dark(.dark, false));
    try std.testing.expect(!dark(.light, true));
}
