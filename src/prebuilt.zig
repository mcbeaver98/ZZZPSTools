//! A prebuilt program shipped inside a patch's repo (Kaysanrooms' logger DLL), checked against
//! the manifest next to it before anything is built.

const std = @import("std");
const net = @import("net.zig");
const sourcetable = @import("sourcetable.zig");

/// Why a prebuilt program isn't the one its own list describes.
pub const Mismatch = enum { no_manifest, bad_manifest, other_client, other_name, other_size, other_hash, no_file };

pub const Checked = union(enum) {
    /// The program's path.
    ok: []const u8,
    mismatch: Mismatch,
};

/// Checks the program `spec` names in `patch_source` (the patch's folder) for `version`.
/// A repo's own list (its manifest.json) must say the same client, name, size and SHA-256.
pub fn check(allocator: std.mem.Allocator, io: std.Io, patch_source: []const u8, spec: sourcetable.Prebuilt, version: []const u8) !Checked {
    const cwd = std.Io.Dir.cwd();
    const folder = try std.fs.path.join(allocator, &.{ patch_source, try sourcetable.named(allocator, spec.folder, version) });
    const text = cwd.readFileAlloc(io, try std.fs.path.join(allocator, &.{ folder, spec.manifest }), allocator, .limited(1024 * 1024)) catch return .{ .mismatch = .no_manifest };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, text, .{}) catch return .{ .mismatch = .bad_manifest };
    if (parsed != .object) return .{ .mismatch = .bad_manifest };
    const client = stringField(parsed.object, "client") orelse return .{ .mismatch = .bad_manifest };
    const name = stringField(parsed.object, "name") orelse return .{ .mismatch = .bad_manifest };
    const sha256 = stringField(parsed.object, "sha256") orelse return .{ .mismatch = .bad_manifest };
    const bytes: u64 = switch (parsed.object.get("bytes") orelse return .{ .mismatch = .bad_manifest }) {
        .integer => |n| std.math.cast(u64, n) orelse return .{ .mismatch = .bad_manifest },
        else => return .{ .mismatch = .bad_manifest },
    };
    if (sha256.len != 64) return .{ .mismatch = .bad_manifest };
    if (!std.mem.eql(u8, client, version)) return .{ .mismatch = .other_client };
    const file = try sourcetable.named(allocator, spec.file, version);
    if (!std.mem.eql(u8, name, file)) return .{ .mismatch = .other_name };
    const path = try std.fs.path.join(allocator, &.{ folder, file });
    const stat = cwd.statFile(io, path, .{}) catch return .{ .mismatch = .no_file };
    if (stat.size != bytes) return .{ .mismatch = .other_size };
    const actual = net.sha256File(io, path) catch return .{ .mismatch = .no_file };
    if (!std.ascii.eqlIgnoreCase(&actual, sha256)) return .{ .mismatch = .other_hash };
    return .{ .ok = path };
}

fn stringField(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    return switch (object.get(key) orelse return null) {
        .string => |text| text,
        else => null,
    };
}

/// The words for `m`, to follow "doesn't match its own list (".
pub fn reason(m: Mismatch) []const u8 {
    return switch (m) {
        .no_manifest => "its manifest.json is missing",
        .bad_manifest => "its manifest.json can't be read",
        .other_client => "it's for another game version",
        .other_name => "it names another file",
        .other_size => "its size differs",
        .other_hash => "its SHA-256 differs",
        .no_file => "the DLL itself is missing",
    };
}

const kaysan_spec: sourcetable.Prebuilt = .{ .folder = "prebuilt-logger{digits}", .manifest = "manifest.json", .file = "kaysan_ui_{digits}.dll" };

const dll_352 = "pretend logger 352";

fn writeFixture(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir, version_digits: []const u8, manifest: ?[]const u8, dll: ?[]const u8) !void {
    const io = std.testing.io;
    const folder = try std.fmt.allocPrint(allocator, "prebuilt-logger{s}", .{version_digits});
    try tmp.dir.createDirPath(io, folder);
    if (manifest) |text| try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(allocator, "{s}/manifest.json", .{folder}), .data = text });
    if (dll) |bytes| try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(allocator, "{s}/kaysan_ui_{s}.dll", .{ folder, version_digits }), .data = bytes });
}

fn manifestFor(allocator: std.mem.Allocator, client: []const u8, name: []const u8, bytes: usize, hash: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator,
        \\{{"client":"{s}","name":"{s}","bytes":{d},"sha256":"{s}","configuration":"ReleaseFast, baseline x64"}}
    , .{ client, name, bytes, hash });
}

fn upperHash(allocator: std.mem.Allocator, data: []const u8) ![]const u8 {
    var digest: [net.Sha256.digest_length]u8 = undefined;
    net.Sha256.hash(data, &digest, .{});
    return std.ascii.allocUpperString(allocator, &std.fmt.bytesToHex(digest, .lower));
}

test "the prebuilt logger is used only when it matches its own list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const good_hash = try upperHash(allocator, dll_352);
    const good = try manifestFor(allocator, "CNBetaWin3.5.2", "kaysan_ui_352.dll", dll_352.len, good_hash);
    const Case = struct { manifest: ?[]const u8, dll: ?[]const u8, expected: ?Mismatch };
    const cases = [_]Case{
        .{ .manifest = good, .dll = dll_352, .expected = null },
        .{ .manifest = null, .dll = dll_352, .expected = .no_manifest },
        .{ .manifest = "{}", .dll = dll_352, .expected = .bad_manifest },
        .{ .manifest = "not json", .dll = dll_352, .expected = .bad_manifest },
        .{ .manifest = try manifestFor(allocator, "CNBetaWin3.5.1", "kaysan_ui_352.dll", dll_352.len, good_hash), .dll = dll_352, .expected = .other_client },
        .{ .manifest = try manifestFor(allocator, "CNBetaWin3.5.2", "kaysan_ui_351.dll", dll_352.len, good_hash), .dll = dll_352, .expected = .other_name },
        .{ .manifest = try manifestFor(allocator, "CNBetaWin3.5.2", "kaysan_ui_352.dll", dll_352.len + 1, good_hash), .dll = dll_352, .expected = .other_size },
        .{ .manifest = try manifestFor(allocator, "CNBetaWin3.5.2", "kaysan_ui_352.dll", dll_352.len, try upperHash(allocator, "another")), .dll = dll_352, .expected = .other_hash },
        .{ .manifest = good, .dll = null, .expected = .no_file },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writeFixture(allocator, &tmp, "352", case.manifest, case.dll);
        const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
        const checked = try check(allocator, io, root, kaysan_spec, "CNBetaWin3.5.2");
        if (case.expected) |expected| {
            try std.testing.expectEqual(expected, checked.mismatch);
        } else {
            try std.testing.expectEqualStrings(try std.fs.path.join(allocator, &.{ root, "prebuilt-logger352", "kaysan_ui_352.dll" }), checked.ok);
        }
    }
    // A 3.5.1 version reads its own folder.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dll_351 = "pretend logger 351";
    try writeFixture(allocator, &tmp, "351", try manifestFor(allocator, "CNBetaWin3.5.1", "kaysan_ui_351.dll", dll_351.len, try upperHash(allocator, dll_351)), dll_351);
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try std.testing.expect((try check(allocator, io, root, kaysan_spec, "CNBetaWin3.5.1")) == .ok);
    try std.testing.expectEqual(Mismatch.no_manifest, (try check(allocator, io, root, kaysan_spec, "CNBetaWin3.5.2")).mismatch);
}

test "each mismatch has its words" {
    try std.testing.expectEqualStrings("its manifest.json is missing", reason(.no_manifest));
    try std.testing.expectEqualStrings("its manifest.json can't be read", reason(.bad_manifest));
    try std.testing.expectEqualStrings("it's for another game version", reason(.other_client));
    try std.testing.expectEqualStrings("it names another file", reason(.other_name));
    try std.testing.expectEqualStrings("its size differs", reason(.other_size));
    try std.testing.expectEqualStrings("its SHA-256 differs", reason(.other_hash));
    try std.testing.expectEqualStrings("the DLL itself is missing", reason(.no_file));
}
