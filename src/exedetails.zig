//! The exe's details from `res/`: its version, publisher, copyright and icon.
//! Tests only, reading the test program's own resources, which come from the same files as the exe's.

const std = @import("std");
const build_options = @import("build_options");
const expectEqual = std.testing.expectEqual;

const W = std.os.windows;

extern "kernel32" fn GetModuleFileNameW(module: ?*anyopaque, name: [*]u16, size: u32) callconv(.winapi) u32;
extern "kernel32" fn FindResourceW(module: ?*anyopaque, name: usize, kind: usize) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn LoadResource(module: ?*anyopaque, info: *anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn LockResource(data: *anyopaque) callconv(.winapi) ?[*]const u8;
extern "kernel32" fn SizeofResource(module: ?*anyopaque, info: *anyopaque) callconv(.winapi) u32;
extern "version" fn GetFileVersionInfoSizeW(name: [*:0]const u16, handle: ?*u32) callconv(.winapi) u32;
extern "version" fn GetFileVersionInfoW(name: [*:0]const u16, handle: u32, len: u32, data: [*]u8) callconv(.winapi) W.BOOL;
extern "user32" fn GetThreadDpiAwarenessContext() callconv(.winapi) isize;
extern "user32" fn AreDpiAwarenessContextsEqual(a: isize, b: isize) callconv(.winapi) W.BOOL;
/// OSVERSIONINFOW.
const OsVersion = extern struct { size: u32 = @sizeOf(OsVersion), major: u32 = 0, minor: u32 = 0, build: u32 = 0, platform: u32 = 0, csd: [128]u16 = @splat(0) };
extern "kernel32" fn GetVersionExW(info: *OsVersion) callconv(.winapi) W.BOOL;
extern "version" fn VerQueryValueW(block: [*]const u8, sub: [*:0]const u16, buffer: *?*anyopaque, len: *u32) callconv(.winapi) W.BOOL;

/// VS_FIXEDFILEINFO.
const FixedInfo = extern struct {
    signature: u32,
    struc_version: u32,
    file_ms: u32,
    file_ls: u32,
    product_ms: u32,
    product_ls: u32,
    flags_mask: u32,
    flags: u32,
    os: u32,
    kind: u32,
    subtype: u32,
    date_ms: u32,
    date_ls: u32,
};

/// The test program's own resource of this kind and ID, or "".
pub fn resource(kind: usize, id: usize) []const u8 {
    const info = FindResourceW(null, id, kind) orelse return "";
    const data = LoadResource(null, info) orelse return "";
    return (LockResource(data) orelse return "")[0..SizeofResource(null, info)];
}

const InfoBlock = struct {
    bytes: []align(4) u8,

    fn deinit(self: InfoBlock) void {
        std.testing.allocator.free(self.bytes);
    }

    /// The value's pointer and the length VerQueryValueW reports: characters for a text, bytes for the fixed info.
    fn query(self: InfoBlock, comptime path: []const u8) !struct { ptr: *anyopaque, len: u32 } {
        var value: ?*anyopaque = null;
        var len: u32 = 0;
        if (!VerQueryValueW(self.bytes.ptr, std.unicode.utf8ToUtf16LeStringLiteral(path), &value, &len).toBool()) return error.NoSuchValue;
        return .{ .ptr = value.?, .len = len };
    }
};

fn loadInfo() !InfoBlock {
    var path: [1024]u16 = undefined;
    const n = GetModuleFileNameW(null, &path, path.len);
    if (n == 0 or n >= path.len) return error.NoOwnPath;
    path[n] = 0;
    const p: [*:0]const u16 = @ptrCast(&path);
    const size = GetFileVersionInfoSizeW(p, null);
    if (size == 0) return error.NoVersionResource;
    const bytes = try std.testing.allocator.alignedAlloc(u8, .@"4", size);
    errdefer std.testing.allocator.free(bytes);
    if (!GetFileVersionInfoW(p, 0, size, bytes.ptr).toBool()) return error.NoVersionResource;
    return .{ .bytes = bytes };
}

fn expectText(comptime name: []const u8, want: []const u8) !void {
    const block = try loadInfo();
    defer block.deinit();
    const raw = try block.query("\\StringFileInfo\\040904B0\\" ++ name);
    const text: []const u16 = @as([*]const u16, @ptrCast(@alignCast(raw.ptr)))[0..raw.len];
    var buf: [200]u8 = undefined;
    const got = buf[0..try std.unicode.utf16LeToUtf8(&buf, std.mem.sliceTo(text, 0))]; // cut at the first 0, so an empty value fails the comparison
    try std.testing.expectEqualStrings(want, got);
}

fn fixedInfo() !FixedInfo {
    const block = try loadInfo();
    defer block.deinit();
    const raw = try block.query("\\");
    if (raw.len < @sizeOf(FixedInfo)) return error.NoFixedInfo;
    return @as(*const FixedInfo, @ptrCast(@alignCast(raw.ptr))).*;
}

test "the exe's details name ZZZPSTools, its publisher and its copyright" {
    try expectText("CompanyName", "ZZZPSTools");
    try expectText("FileDescription", "ZZZPSTools");
    try expectText("ProductName", "ZZZPSTools");
    try expectText("InternalName", "ZZZPSTools");
    try expectText("OriginalFilename", "ZZZPSTools.exe");
    try expectText("LegalCopyright", "Copyright (C) 2026 ZZZPSTools contributors. AGPL-3.0.");
}

test "the exe's version is build.zig.zon's, in words and in numbers" {
    try expectText("FileVersion", build_options.version);
    try expectText("ProductVersion", build_options.version);
    const v = try std.SemanticVersion.parse(build_options.version);
    const fixed = try fixedInfo();
    try expectEqual(@as(u32, 0xFEEF04BD), fixed.signature);
    try expectEqual(@as(u32, @intCast(v.major << 16 | v.minor)), fixed.file_ms);
    try expectEqual(@as(u32, @intCast(v.patch << 16)), fixed.file_ls);
    try expectEqual(fixed.file_ms, fixed.product_ms);
    try expectEqual(fixed.file_ls, fixed.product_ls);
    try expectEqual(@as(u32, 0x40004), fixed.os); // VOS_NT_WINDOWS32
    try expectEqual(@as(u32, 1), fixed.kind); // VFT_APP
}

test "the exe's icon has every size from 16 to 256 pixels, in full colour" {
    const group = resource(14, 1); // RT_GROUP_ICON, ID 1
    // GRPICONDIR: reserved, type 1, count; then 14-byte entries (width 0 means 256, bit count at offset 6).
    try expectEqual(@as(usize, 6 + 7 * 14), group.len);
    try expectEqual(@as(u16, 7), std.mem.readInt(u16, group[4..6], .little));
    const widths = [_]u8{ 16, 24, 32, 48, 64, 128, 0 };
    for (widths, 0..) |width, i| {
        const entry = group[6 + i * 14 ..][0..14];
        try expectEqual(width, entry[0]);
        try expectEqual(@as(u16, 32), std.mem.readInt(u16, entry[6..8], .little));
    }
}

fn expectHas(text: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, text, needle) == null) {
        std.debug.print("the manifest lacks: {s}\n", .{needle});
        return error.TestExpectedEqual;
    }
}

fn expectMissing(text: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, text, needle) != null) {
        std.debug.print("the manifest has: {s}\n", .{needle});
        return error.TestUnexpectedResult;
    }
}

test "the exe's manifest asks for no admin, names Windows 10 and 11, and brings common controls 6 and per-monitor DPI" {
    const text = resource(24, 1); // RT_MANIFEST, ID 1
    try expectHas(text, "level=\"asInvoker\"");
    try expectHas(text, "{8e0f7a12-bfb3-4fe8-b9a5-48fd50a15a9a}"); // Windows 10 and 11
    try expectHas(text, "name=\"Microsoft.Windows.Common-Controls\" version=\"6.0.0.0\"");
    try expectHas(text, ">true/pm</dpiAware>");
    try expectHas(text, ">PerMonitorV2</dpiAwareness>");
    try expectMissing(text, "longPathAware");
    try expectMissing(text, "activeCodePage");
}

test "the exe's manifest gives a double-click no console, in every build" {
    try expectHas(resource(24, 1), "<consoleAllocationPolicy xmlns=\"http://schemas.microsoft.com/SMI/2024/WindowsSettings\">detached</consoleAllocationPolicy>");
}

test "the exe's manifest is in effect: Windows says version 10 and per-monitor DPI" {
    // Without supportedOS, GetVersionExW says 6.2.
    var info: OsVersion = .{};
    try std.testing.expect(GetVersionExW(&info).toBool());
    try expectEqual(@as(u32, 10), info.major);
    // DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 is -4.
    try std.testing.expect(AreDpiAwarenessContextsEqual(GetThreadDpiAwarenessContext(), -4).toBool());
}
