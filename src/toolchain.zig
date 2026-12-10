//! The Zig compiler each server and patch version asks for, kept in `toolchain/`.

const std = @import("std");
const zift = @import("zift");
const Events = @import("events.zig").Events;
const Layout = @import("layout.zig").Layout;
const Net = @import("net.zig").Net;
const words = @import("words.zig");

pub const index_url = "https://ziglang.org/download/index.json";

pub const Download = struct {
    url: []const u8,
    /// Lowercase hex SHA-256.
    sha256: []const u8,
    size: u64,
};

/// The `x86_64-windows` download of `version` in ziglang.org's `index.json`.
pub fn findDownload(allocator: std.mem.Allocator, index_text: []const u8, version: []const u8) !Download {
    const index = std.json.parseFromSliceLeaky(std.json.Value, allocator, index_text, .{}) catch return error.UnexpectedReply;
    const release = field(index, version) orelse return error.ZigVersionNotFound;
    const windows = field(release, "x86_64-windows") orelse return error.ZigVersionNotFound;
    const url = string(windows, "tarball") orelse return error.UnexpectedReply;
    const sha256 = string(windows, "shasum") orelse return error.UnexpectedReply;
    const size = std.fmt.parseInt(u64, string(windows, "size") orelse return error.UnexpectedReply, 10) catch return error.UnexpectedReply;
    return .{ .url = url, .sha256 = sha256, .size = size };
}

fn field(value: std.json.Value, name: []const u8) ?std.json.Value {
    if (value != .object) return null;
    return value.object.get(name);
}

fn string(value: std.json.Value, name: []const u8) ?[]const u8 {
    const found = field(value, name) orelse return null;
    return if (found == .string) found.string else null;
}

/// A release number such as `0.16.0`. The version comes from a source's `build.zig.zon`,
/// so anything else is refused before it's used in a path.
fn isRelease(version: []const u8) bool {
    var parts: usize = 0;
    var it = std.mem.splitScalar(u8, version, '.');
    while (it.next()) |part| : (parts += 1) {
        if (part.len == 0) return false;
        for (part) |char| if (!std.ascii.isDigit(char)) return false;
    }
    return parts == 3;
}

fn exists(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

/// Makes sure `toolchain/zig-<version>/zig.exe` is there, downloading it and checking
/// its SHA-256 against `index.json` first if needed. Returns the path to `zig.exe`.
pub fn ensure(allocator: std.mem.Allocator, io: std.Io, net: Net, layout: Layout, version: []const u8, events: Events) ![]const u8 {
    if (!isRelease(version)) return error.ZigVersionNotFound;
    const exe = try layout.zigExe(allocator, version);
    if (exists(io, exe)) return exe;
    const folder = try layout.zigFolder(allocator, version);
    const cwd = std.Io.Dir.cwd();
    // A folder without zig.exe is what's left of an attempt that was cut short.
    try cwd.deleteTree(io, folder);
    try cwd.createDirPath(io, std.fs.path.dirname(folder).?);

    const download = try findDownload(allocator, try net.text(allocator, io, index_url), version);
    var size_buffer: [32]u8 = undefined;
    events.say(.info, "Downloading Zig {s} ({s})...", .{ version, words.size(&size_buffer, download.size) });
    const zip_path = try std.fmt.allocPrint(allocator, "{s}.zip", .{folder});
    const label = try std.fmt.allocPrint(allocator, "Zig {s}", .{version});
    const saved = try net.download(io, download.url, zip_path, events, label, download.size);
    defer cwd.deleteFile(io, zip_path) catch {};
    if (!std.ascii.eqlIgnoreCase(&saved.sha256, download.sha256)) return error.DownloadDamaged;
    try zift.extractArchive(allocator, io, .{ .archive_path = zip_path, .destination = folder, .out = events.zift_out });
    if (!exists(io, exe)) return error.ToolchainIncomplete;
    return exe;
}

const sample_index =
    \\{"master":{"version":"0.18.0-dev.4+5a23bf4b2","date":"2026-10-04"},
    \\ "0.16.0":{"version":"0.16.0","x86_64-windows":{"tarball":"https://ziglang.org/download/0.16.0/zig-x86_64-windows-0.16.0.zip","shasum":"68659eb5f1e4eb1437a722f1dd889c5a322c9954607f5edcf337bc3684a75a7e","size":"97217739"}}}
;

test "the Windows download of a Zig version is found in index.json" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const found = try findDownload(allocator, sample_index, "0.16.0");
    try std.testing.expectEqualStrings("https://ziglang.org/download/0.16.0/zig-x86_64-windows-0.16.0.zip", found.url);
    try std.testing.expectEqualStrings("68659eb5f1e4eb1437a722f1dd889c5a322c9954607f5edcf337bc3684a75a7e", found.sha256);
    try std.testing.expectEqual(@as(u64, 97217739), found.size);
    try std.testing.expectError(error.ZigVersionNotFound, findDownload(allocator, sample_index, "0.15.9"));
    try std.testing.expectError(error.ZigVersionNotFound, findDownload(allocator, sample_index, "master"));
}

test "Zig is downloaded, checked and unpacked once, then reused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try tmp.dir.createDir(io, "scratch", .default_dir);
    var fake: @import("net.zig").Fake = .{ .allocator = allocator };
    try @import("testing.zig").addDownloads(allocator, io, &fake, try std.fs.path.join(allocator, &.{ root, "scratch" }));
    var recorder: @import("events.zig").Recorder = .init(allocator, &.{});
    const layout: Layout = .{ .root = root };

    const exe = try ensure(allocator, io, fake.net(), layout, "0.16.0", recorder.events());
    try std.testing.expect(std.mem.endsWith(u8, exe, "zig.exe"));
    try std.testing.expect(recorder.saw("Downloading Zig 0.16.0 ("));
    const zig = try tmp.dir.readFileAlloc(io, "toolchain/zig-0.16.0/zig.exe", allocator, .limited(64));
    try std.testing.expectEqualStrings("pretend zig", zig);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "toolchain/zig-0.16.0.zip", .{}));

    const requests = fake.requests;
    _ = try ensure(allocator, io, fake.net(), layout, "0.16.0", recorder.events());
    try std.testing.expectEqual(requests, fake.requests);
}

test "a Zig version that isn't a plain release number is refused before anything is removed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try tmp.dir.createDirPath(io, "data");
    try tmp.dir.writeFile(io, .{ .sub_path = "data/keep.txt", .data = "saves" });
    var fake: @import("net.zig").Fake = .{ .allocator = allocator };
    var recorder: @import("events.zig").Recorder = .init(allocator, &.{});

    // The version comes from a source's build.zig.zon, so it's checked before it's used in a path.
    try std.testing.expectError(error.ZigVersionNotFound, ensure(allocator, io, fake.net(), .{ .root = root }, "0.16.0\\..\\..\\data", recorder.events()));
    _ = try tmp.dir.statFile(io, "data/keep.txt", .{});
    try std.testing.expectEqual(@as(usize, 0), fake.requests);
}

test "a Zig download with the wrong SHA-256 is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    var fake: @import("net.zig").Fake = .{ .allocator = allocator };
    try fake.put(index_url, sample_index);
    try fake.put("https://ziglang.org/download/0.16.0/zig-x86_64-windows-0.16.0.zip", "not what index.json describes");
    var recorder: @import("events.zig").Recorder = .init(allocator, &.{});

    try std.testing.expectError(error.DownloadDamaged, ensure(allocator, io, fake.net(), .{ .root = root }, "0.16.0", recorder.events()));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "toolchain/zig-0.16.0/zig.exe", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "toolchain/zig-0.16.0.zip", .{}));
}
