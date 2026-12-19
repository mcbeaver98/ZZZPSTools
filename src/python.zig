//! Finding a real Python 3 on this PC, for the servers whose build needs it (Kaysanrooms).

const std = @import("std");
const builder = @import("builder.zig");
const catalog = @import("catalog.zig");
const events_mod = @import("events.zig");
const system_mod = @import("system.zig");
const testing = @import("testing.zig");

const windows_apps = "\\WindowsApps\\";

/// The Microsoft Store's python.exe: a shortcut that opens the Store instead of running Python.
pub fn isStoreAlias(path: []const u8) bool {
    return std.ascii.findIgnoreCase(path, windows_apps) != null;
}

/// The real Python 3 interpreter's path, or null. PATH's `python.exe` files (not the Store's
/// shortcut) are tried, then `py.exe -3`; each is run with `runner` and counts when it prints
/// major version 3 on its first line, and its own path on the second.
pub fn find(allocator: std.mem.Allocator, io: std.Io, system: system_mod.System, runner: builder.Runner, cwd: []const u8) !?[]const u8 {
    for (try system.pathMatches(allocator, "python.exe")) |exe| {
        if (isStoreAlias(exe)) continue;
        if (try check(allocator, io, runner, cwd, &.{exe})) |path| return path;
    }
    for (try system.pathMatches(allocator, "py.exe")) |exe| {
        if (try check(allocator, io, runner, cwd, &.{ exe, "-3" })) |path| return path;
    }
    return null;
}

fn check(allocator: std.mem.Allocator, io: std.Io, runner: builder.Runner, cwd: []const u8, start: []const []const u8) !?[]const u8 {
    const argv = try std.mem.concat(allocator, []const u8, &.{ start, &.{ "-I", "-c", "import sys; print(sys.version_info[0]); print(sys.executable)" } });
    const ran = runner.runFn(runner.context, allocator, io, argv, cwd) catch return null;
    if (!ran.ok) return null;
    var lines = std.mem.splitScalar(u8, ran.output, '\n');
    if (!std.mem.eql(u8, std.mem.trim(u8, lines.next() orelse return null, " \t\r"), "3")) return null;
    const path = std.mem.trim(u8, lines.next() orelse return null, " \t\r");
    if (path.len == 0) return null;
    return path;
}

/// Says plainly that `source` can't be set up without Python 3.
pub fn refuseMissing(events: events_mod.Events, source: catalog.Source) error{Reported} {
    events.say(.failure, "{s} needs Python 3, and it isn't installed on this PC (the Microsoft Store's python shortcut doesn't count), so nothing was changed.", .{source.name()});
    events.say(.info, "Install Python 3 from https://www.python.org/downloads/ and tick \"Add python.exe to PATH\" in its installer, then run Setup again.", .{});
    return error.Reported;
}

/// Says plainly that `source` can't run without Python 3.
pub fn refuseMissingForRun(events: events_mod.Events, source: catalog.Source) error{Reported} {
    events.say(.failure, "{s} needs Python 3 to run, and it isn't installed on this PC (the Microsoft Store's python shortcut doesn't count), so nothing was started.", .{source.name()});
    events.say(.info, "Install Python 3 from https://www.python.org/downloads/ and tick \"Add python.exe to PATH\" in its installer, then run `ZZZPSTools run` again.", .{});
    return error.Reported;
}

test "Python 3 is found on PATH, the Store's shortcut doesn't count, and py -3 is the fallback" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const store = "C:\\Users\\Pat\\AppData\\Local\\Microsoft\\WindowsApps\\python.exe";
    var builds: testing.FakeBuilds = .{};
    var system: testing.FakeSystem = .{ .path_programs = &.{ store, "C:\\Python312\\python.exe" } };
    const found = try find(allocator, std.testing.io, system.system(), builds.runner(), "C:\\ZZZPSTools");
    try std.testing.expectEqualStrings("C:\\Python312\\python.exe", found.?);
    try std.testing.expectEqualStrings("C:\\Python312\\python.exe", builds.last_argv[0]);
    try std.testing.expectEqual(@as(usize, 1), builds.runs);

    var fallback: testing.FakeBuilds = .{};
    system.path_programs = &.{ store, "C:\\Windows\\py.exe" };
    const via_py = try find(allocator, std.testing.io, system.system(), fallback.runner(), "C:\\ZZZPSTools");
    try std.testing.expectEqualStrings("C:\\Python312\\python.exe", via_py.?);
    try std.testing.expectEqualStrings("C:\\Windows\\py.exe", fallback.last_argv[0]);
    try std.testing.expectEqualStrings("-3", fallback.last_argv[1]);

    system.path_programs = &.{store};
    var none: testing.FakeBuilds = .{};
    try std.testing.expect((try find(allocator, std.testing.io, system.system(), none.runner(), "C:\\ZZZPSTools")) == null);
    try std.testing.expectEqual(@as(usize, 0), none.runs);

    system.path_programs = &.{"C:\\Python27\\python.exe"};
    var old: testing.FakeBuilds = .{ .python = "2\r\nC:\\Python27\\python.exe\r\n" };
    try std.testing.expect((try find(allocator, std.testing.io, system.system(), old.runner(), "C:\\ZZZPSTools")) == null);
}

test "Python's Store shortcut is told apart from a real install" {
    try std.testing.expect(isStoreAlias("c:\\users\\pat\\appdata\\local\\microsoft\\windowsapps\\python.exe"));
    try std.testing.expect(!isStoreAlias("C:\\Python312\\python.exe"));
}
