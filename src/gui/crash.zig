//! A crash in the window (a Zig panic). The window has no console, so without this it would
//! just vanish: the reason goes into `ZZZPSTools.log` and a plain Windows box says so. The
//! command line's panic is untouched (main.zig still ends in Zig's own handler).

const std = @import("std");
const log = @import("../log.zig");

pub const box_text = "Something unexpected went wrong, so ZZZPSTools has to close. The details are in ZZZPSTools.log, next to ZZZPSTools.exe. If it keeps happening, report it and send that file.";

/// The log section: a `window` heading, "[failure] <message>", "=== window ended: crashed ===".
pub fn report(io: std.Io, root: std.Io.Dir, clock: log.Clock, version: []const u8, windows: []const u8, folder: []const u8, message: []const u8) void {
    var buffer: [4096]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    var out: log.Log = .open(fixed.allocator(), io, root, .add, clock);
    out.heading("window", "ZZZPSTools (window)", version, windows, folder);
    out.line("failure", message);
    out.finish("window ended: crashed");
}

/// Only the first panic of a started window is reported; a panic inside the report (or a
/// later one) goes straight to Zig's own handler.
pub fn shouldReport(prepared: bool, already: bool) bool {
    return prepared and !already;
}

// What `onPanic` needs, kept when the window starts. A panic may come from running out of
// memory, so nothing here uses an allocator.
var kept_io: ?std.Io = null;
var kept_folder_buffer: [1024]u8 = undefined;
var kept_folder_len: usize = 0;
var kept_version_buffer: [64]u8 = undefined;
var kept_version_len: usize = 0;
var already_reported: std.atomic.Value(bool) = .init(false);

/// Called once the window starts: keeps what `onPanic` needs.
pub fn prepare(io: std.Io, folder: []const u8, version: []const u8) void {
    kept_folder_len = @min(folder.len, kept_folder_buffer.len);
    @memcpy(kept_folder_buffer[0..kept_folder_len], folder[0..kept_folder_len]);
    kept_version_len = @min(version.len, kept_version_buffer.len);
    @memcpy(kept_version_buffer[0..kept_version_len], version[0..kept_version_len]);
    kept_io = io;
}

/// The first panic, only after `prepare`: the report, then a plain box.
pub fn onPanic(message: []const u8) void {
    if (!shouldReport(kept_io != null, already_reported.swap(true, .acq_rel))) return;
    const io = kept_io.?;
    const folder = kept_folder_buffer[0..kept_folder_len];
    const version = kept_version_buffer[0..kept_version_len];
    var windows_buffer: [32]u8 = undefined;
    const windows = log.windowsVersion(&windows_buffer);
    if (std.Io.Dir.cwd().openDir(io, folder, .{})) |opened| {
        var root = opened;
        defer root.close(io);
        report(io, root, log.Clock.windows, version, windows, folder, message);
    } else |_| {}
    showBox();
}

const MB_OK = 0x0;
const MB_ICONERROR = 0x10;
const MB_SETFOREGROUND = 0x10000;
const MB_TOPMOST = 0x40000;

extern "user32" fn MessageBoxW(h: ?*anyopaque, text: [*:0]const u16, caption: [*:0]const u16, kind: u32) callconv(.winapi) i32;

fn showBox() void {
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    _ = MessageBoxW(null, L(box_text), L("ZZZPSTools"), MB_OK | MB_ICONERROR | MB_SETFOREGROUND | MB_TOPMOST);
}

fn fixedNow(_: ?*anyopaque) log.Clock.Now {
    return .{
        .local = .{ .year = 2026, .month = 11, .day = 12, .hour = 9, .minute = 30, .second = 5 },
        .utc = .{ .year = 2026, .month = 11, .day = 12, .hour = 14, .minute = 30, .second = 5 },
    };
}
const fixed_clock: log.Clock = .{ .nowFn = fixedNow };

test "a crash in the window leaves its reason in ZZZPSTools.log" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    report(io, tmp.dir, fixed_clock, "0.1.0", "10.0.26200", "C:\\ZZZPSTools", "index out of bounds: index 5, len 3");
    const text = try tmp.dir.readFileAlloc(io, log.file_name, std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        "=== window · 2026-11-12 09:30:05 (14:30:05 UTC) ===\n" ++
            "ZZZPSTools 0.1.0 · Windows 10.0.26200 · folder C:\\ZZZPSTools\n" ++
            "Command: ZZZPSTools (window)\n" ++
            "09:30:05 [failure]  index out of bounds: index 5, len 3\n" ++
            "=== window ended: crashed ===\n\n",
        text,
    );
}

test "the crash box says what happened and where the details are" {
    try std.testing.expect(std.mem.indexOf(u8, box_text, "Something unexpected went wrong") != null);
    try std.testing.expect(std.mem.indexOf(u8, box_text, "ZZZPSTools.log") != null);
    try std.testing.expect(std.mem.indexOf(u8, box_text, "next to ZZZPSTools.exe") != null);
}

test "only the window's first panic is reported" {
    try std.testing.expect(!shouldReport(false, false));
    try std.testing.expect(shouldReport(true, false));
    try std.testing.expect(!shouldReport(true, true));
    try std.testing.expect(!shouldReport(false, true));
}
