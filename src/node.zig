//! Node.js, which the combat logger makes its files with: the newest long-term version on
//! nodejs.org, kept in `toolchain/node/<version>/` as `node.exe` and its licence.

const std = @import("std");
const zift = @import("zift");
const Events = @import("events.zig").Events;
const Layout = @import("layout.zig").Layout;
const net_mod = @import("net.zig");
const Net = net_mod.Net;

pub const index_url = "https://nodejs.org/dist/index.json";

/// The download's size for the player: neither of nodejs.org's lists gives it.
pub const about_size = "about 40 MB";

/// The three numbers of a version as nodejs.org names it, `v26.15.1`; null for anything else.
/// A version goes into paths and addresses, so only this shape is let through.
fn numbers(version: []const u8) ?[3]u32 {
    if (!std.mem.startsWith(u8, version, "v")) return null;
    var found: [3]u32 = undefined;
    var parts = std.mem.splitScalar(u8, version[1..], '.');
    for (&found) |*number| {
        const part = parts.next() orelse return null;
        if (part.len == 0 or part.len > 9) return null;
        for (part) |char| if (!std.ascii.isDigit(char)) return null;
        number.* = std.fmt.parseInt(u32, part, 10) catch return null;
    }
    return if (parts.next() == null) found else null;
}

fn newer(a: [3]u32, b: [3]u32) bool {
    return std.mem.order(u32, &a, &b) == .gt;
}

/// How long the look-up gets, in all. It only decides whether to ask, so it doesn't keep the
/// player waiting as a download they've said yes to may.
const find_limit_ms = 30_000;

/// The newest long-term version with a Windows zip in nodejs.org's `index.json`. The list is
/// by date, and older long-term lines still get releases, so the numbers decide.
pub fn find(allocator: std.mem.Allocator, io: std.Io, net: Net) ![]const u8 {
    return findWithin(allocator, io, net, find_limit_ms);
}

/// `find` with one try of at most `limit_ms`: `error.TimedOut` then.
fn findWithin(allocator: std.mem.Allocator, io: std.Io, net: Net, limit_ms: i64) ![]const u8 {
    const body = try net.textWithin(allocator, io, index_url, limit_ms);
    // An entry that lacks one of these is skipped, not the end of the look-up.
    const Release = struct { version: ?[]const u8 = null, files: ?[]const []const u8 = null, lts: ?std.json.Value = null };
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .duplicate_field_behavior = .use_last };
    const releases = std.json.parseFromSliceLeaky([]const Release, allocator, body, options) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.UnexpectedReply,
    };
    var best: ?[]const u8 = null;
    var best_numbers: [3]u32 = undefined;
    for (releases) |release| {
        // `lts` is the line's name, or false.
        if ((release.lts orelse continue) != .string) continue;
        const version = release.version orelse continue;
        for (release.files orelse continue) |file| {
            if (std.mem.eql(u8, file, "win-x64-zip")) break;
        } else continue;
        const found = numbers(version) orelse continue;
        if (best != null and !newer(found, best_numbers)) continue;
        best = version;
        best_numbers = found;
    }
    return best orelse error.UnexpectedReply;
}

/// `name`'s SHA-256 in a `SHASUMS256.txt`, whose lines are `<64 hex digits>  <name>`.
fn checksum(list: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.tokenizeAny(u8, list, "\r\n");
    while (lines.next()) |line| {
        var parts = std.mem.tokenizeAny(u8, line, " \t");
        const sum = parts.next() orelse continue;
        if (!std.mem.eql(u8, parts.next() orelse continue, name)) continue;
        if (sum.len != 64) return null;
        for (sum) |char| if (!std.ascii.isHex(char)) return null;
        return sum;
    }
    return null;
}

/// A version as words name it, without its `v`.
pub fn plain(version: []const u8) []const u8 {
    return std.mem.trimStart(u8, version, "v");
}

/// Whether there is something at `path`. Any other trouble goes up: a file that's merely
/// held or refused mustn't pass for a missing one, which would be removed.
fn exists(io: std.Io, path: []const u8) !bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return err,
    };
    return true;
}

/// What's kept of a version. `node.exe` always goes in last: in the game folder the logger looks
/// for it alone.
const kept_files = [_][]const u8{ "LICENSE", "node.exe" };

/// Whether `folder`, a version's, is whole: it has both files, which `putIn` needs.
fn isWhole(allocator: std.mem.Allocator, io: std.Io, folder: []const u8) !bool {
    for (kept_files) |name| if (!try exists(io, try std.fs.path.join(allocator, &.{ folder, name }))) return false;
    return true;
}

/// The newest version in `toolchain/node/` that is whole.
/// What can't be read isn't kept: a look never fails over a file.
pub fn kept(allocator: std.mem.Allocator, io: std.Io, layout: Layout) !?[]const u8 {
    const root = try layout.path(allocator, &.{ "toolchain", "node" });
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var best: ?[]const u8 = null;
    var best_numbers: [3]u32 = undefined;
    var entries = dir.iterate();
    while (entries.next(io) catch null) |entry| {
        const found = numbers(entry.name) orelse continue;
        if (best != null and !newer(found, best_numbers)) continue;
        const whole = isWhole(allocator, io, try std.fs.path.join(allocator, &.{ root, entry.name })) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => false,
        };
        if (!whole) continue;
        best = try allocator.dupe(u8, entry.name);
        best_numbers = found;
    }
    return best;
}

/// Makes sure `toolchain/node/<version>/` has `node.exe` and its `LICENSE`, downloading the
/// Windows zip and checking it against nodejs.org's checksum list first if needed. Returns
/// that folder.
pub fn ensure(allocator: std.mem.Allocator, io: std.Io, net: Net, layout: Layout, version: []const u8, events: Events) ![]const u8 {
    if (numbers(version) == null) return error.UnexpectedReply;
    const folder = try layout.nodeFolder(allocator, version);
    const whole = try isWhole(allocator, io, folder);
    const cwd = std.Io.Dir.cwd();
    // Short names, so that the zip's longest paths fit under the ZZZPSTools folder.
    const zip_path = try layout.path(allocator, &.{ "toolchain", "node", "new.zip" });
    const unpacked = try layout.path(allocator, &.{ "toolchain", "node", "new" });
    // What's left of an attempt that was cut short goes first.
    if (whole) {
        cwd.deleteTree(io, unpacked) catch {};
        cwd.deleteTree(io, zip_path) catch {};
        return folder;
    }
    try cwd.deleteTree(io, folder);
    try cwd.deleteTree(io, unpacked);
    try cwd.deleteTree(io, zip_path);
    try cwd.createDirPath(io, std.fs.path.dirname(folder).?);
    defer {
        cwd.deleteTree(io, unpacked) catch {};
        cwd.deleteFile(io, zip_path) catch {};
    }

    // Before the first request: a site that doesn't answer can hold it for minutes.
    events.say(.info, "Downloading Node.js {s} ({s})...", .{ plain(version), about_size });
    const zip_name = try std.fmt.allocPrint(allocator, "node-{s}-win-x64.zip", .{version});
    const sums_url = try std.fmt.allocPrint(allocator, "https://nodejs.org/dist/{s}/SHASUMS256.txt", .{version});
    const sha256 = checksum(try net.text(allocator, io, sums_url), zip_name) orelse return error.UnexpectedReply;
    const zip_url = try std.fmt.allocPrint(allocator, "https://nodejs.org/dist/{s}/{s}", .{ version, zip_name });
    const label = try std.fmt.allocPrint(allocator, "Node.js {s}", .{plain(version)});
    const saved = try net.downloadStoppable(io, zip_url, zip_path, events, label, 0);
    if (!std.ascii.eqlIgnoreCase(&saved.sha256, sha256)) return error.DownloadDamaged;
    try zift.extractArchive(allocator, io, .{ .archive_path = zip_path, .destination = unpacked, .out = events.zift_out });

    try cwd.createDirPath(io, folder);
    errdefer cwd.deleteTree(io, folder) catch {};
    for (kept_files) |name| {
        const from = try std.fs.path.join(allocator, &.{ unpacked, name });
        cwd.rename(from, cwd, try std.fs.path.join(allocator, &.{ folder, name }), io) catch |err| {
            return if (err == error.FileNotFound and std.mem.eql(u8, name, "node.exe")) error.NodeGone else err;
        };
    }
    if (!try exists(io, try std.fs.path.join(allocator, &.{ folder, "node.exe" }))) return error.NodeGone;
    return folder;
}

/// Copies Node.js from `from`, a version's folder, into `to`, over what's there. `node.exe`
/// goes last. Each file is written to the disk as `node.zzzps-part` and then moved over the
/// old one, so a copy that's cut short never leaves part of a file under its name.
pub fn putIn(allocator: std.mem.Allocator, io: std.Io, from: []const u8, to: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const part = try std.fs.path.join(allocator, &.{ to, "node.zzzps-part" });
    defer allocator.free(part);
    try cwd.createDirPath(io, to);
    // What a killed copy left.
    cwd.deleteFile(io, part) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
    for (kept_files) |name| {
        const source = try std.fs.path.join(allocator, &.{ from, name });
        defer allocator.free(source);
        const target = try std.fs.path.join(allocator, &.{ to, name });
        defer allocator.free(target);
        errdefer cwd.deleteFile(io, part) catch {};
        copySynced(io, source, part) catch |err| {
            return if (err == error.FileNotFound and std.mem.eql(u8, name, "node.exe")) error.NodeGone else err;
        };
        // Antivirus can take the part as soon as it's closed.
        cwd.rename(part, cwd, target, io) catch |err| {
            return if (err == error.FileNotFound and std.mem.eql(u8, name, "node.exe")) error.NodeGone else err;
        };
    }
    const exe = try std.fs.path.join(allocator, &.{ to, "node.exe" });
    defer allocator.free(exe);
    if (!try exists(io, exe)) return error.NodeGone;
}

/// Copies `from` to a new file at `to` and waits until it's on the disk.
fn copySynced(io: std.Io, from: []const u8, to: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    var source = try cwd.openFile(io, from, .{});
    defer source.close(io);
    var target = try cwd.createFile(io, to, .{});
    defer target.close(io);
    var in_buffer: [64 * 1024]u8 = undefined;
    var out_buffer: [64 * 1024]u8 = undefined;
    var reader = source.reader(io, &in_buffer);
    var writer = target.writer(io, &out_buffer);
    // The file's own error, such as a full disk, says more than the stream's.
    _ = reader.interface.streamRemaining(&writer.interface) catch |err| return switch (err) {
        error.ReadFailed => reader.err orelse err,
        error.WriteFailed => writer.err orelse err,
    };
    writer.interface.flush() catch |err| return writer.err orelse err;
    try target.sync(io);
}

const testing = @import("testing.zig");

const sample_index =
    \\[{"version":"v27.0.0-alpha.0.5.0","files":["win-x64-zip"],"lts":false},
    \\ {"version":"v28.0.0","files":["linux-x64","win-x64-msi"],"lts":"Neon"},
    \\ {"version":"v24.24.0","files":["win-x64-zip"],"lts":"Krypton"},
    \\ {"version":"v26.15.1","files":["win-x64-zip"],"lts":"Lithium"},
    \\ {"version":"v26.9.0","files":["win-x64-zip"],"lts":"Lithium"},
    \\ {"version":"v99.1/../../x","files":["win-x64-zip"],"lts":"Odd"},
    \\ {"version":"v50.0.0","lts":"No files"},
    \\ {"version":"v51.0.0","files":["win-x64-zip"]},
    \\ {"files":["win-x64-zip"],"lts":"No version"},
    \\ {"version":"v52.0.0","files":["win-x64-zip"],"lts":"Twice","lts":false}]
;

const pretend_zip_url = "https://nodejs.org/dist/v26.15.1/node-v26.15.1-win-x64.zip";

/// A temp folder as the ZZZPSTools folder, with a pretend nodejs.org.
const World = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    root: []const u8 = "",
    fake: net_mod.Fake = undefined,
    recorder: @import("events.zig").Recorder = undefined,

    fn init(world: *World) !void {
        world.* = .{ .arena = .init(std.testing.allocator), .tmp = std.testing.tmpDir(.{}) };
        const allocator = world.arena.allocator();
        world.root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &world.tmp.sub_path });
        world.fake = .{ .allocator = allocator };
        world.recorder = .init(allocator, &.{});
    }

    fn deinit(world: *World) void {
        world.tmp.cleanup();
        world.arena.deinit();
    }

    fn serve(world: *World, files: []const zift.testing.File) !void {
        try world.tmp.dir.createDirPath(std.testing.io, "scratch");
        const allocator = world.arena.allocator();
        try testing.addNode(allocator, std.testing.io, &world.fake, try std.fs.path.join(allocator, &.{ world.root, "scratch" }), files);
    }

    fn ensureNode(world: *World, version: []const u8) ![]const u8 {
        return ensure(world.arena.allocator(), std.testing.io, world.fake.net(), .{ .root = world.root }, version, world.recorder.events());
    }

    fn write(world: *World, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |folder| try world.tmp.dir.createDirPath(std.testing.io, folder);
        try world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
    }

    fn expectFile(world: *World, path: []const u8, data: []const u8) !void {
        const found = try world.tmp.dir.readFileAlloc(std.testing.io, path, world.arena.allocator(), .limited(1024));
        try std.testing.expectEqualStrings(data, found);
    }

    /// How many files and folders are directly in `path`.
    fn count(world: *World, path: []const u8) !usize {
        var dir = try world.tmp.dir.openDir(std.testing.io, path, .{ .iterate = true });
        defer dir.close(std.testing.io);
        var entries = dir.iterate();
        var found: usize = 0;
        while (try entries.next(std.testing.io)) |_| found += 1;
        return found;
    }
};

test "a Stop ends the Node.js download at once, and leaves nothing" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    try world.serve(&testing.node_files);
    world.fake.trickle = .{ .io = std.testing.io, .pieces = 10, .gap_ms = 60 };
    var network = world.fake.net();
    network.stall_ms = 2000;
    const asked = struct {
        fn stop() bool {
            return true;
        }
    };
    network.stopped = asked.stop;
    try std.testing.expectError(error.Interrupted, ensure(world.arena.allocator(), std.testing.io, network, .{ .root = world.root }, "v26.15.1", world.recorder.events()));
    try std.testing.expectEqual(@as(usize, 0), try world.count("toolchain/node"));
}

test "the newest long-term version with a Windows zip is picked, by number and not by place" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const allocator = world.arena.allocator();
    const io = std.testing.io;

    try world.fake.put(index_url, sample_index);
    try std.testing.expectEqualStrings("v26.15.1", try find(allocator, io, world.fake.net()));
    try std.testing.expectEqualStrings("26.15.1", plain("v26.15.1"));

    for ([_][]const u8{ "[]", "{}", "not json", "[{\"version\":\"v27.0.0\",\"files\":[\"win-x64-zip\"],\"lts\":false}]" }) |index| {
        try world.fake.put(index_url, index);
        try std.testing.expectError(error.UnexpectedReply, find(allocator, io, world.fake.net()));
    }
}

test "a nodejs.org that doesn't answer the look-up is given up on after one try" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    // A failure that the usual tries would get past.
    var failing: net_mod.Fake = .{ .allocator = a };
    try failing.put(index_url, "[{\"version\":\"v26.15.1\",\"files\":[\"win-x64-zip\"],\"lts\":\"Lithium\"}]");
    try failing.failWith(index_url, .{ .status = 503 }, 1);
    try std.testing.expect(std.meta.isError(find(a, io, failing.net())));
    try std.testing.expectEqual(@as(usize, 1), failing.requests);

    var silent: net_mod.Fake = .{ .allocator = a, .stalls = io, .stalls_only = "https://nodejs.org/" };
    const before = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    try std.testing.expectError(error.TimedOut, findWithin(a, io, silent.net(), 200));
    try std.testing.expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() - before < 5000);
    try std.testing.expectEqual(@as(usize, 1), silent.requests);
    try std.testing.expectEqualStrings("nodejs.org", silent.last_failure.?.host());
}

test "a zip's checksum is its own line in SHASUMS256.txt" {
    const sum = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const name = "node-v26.15.1-win-x64.zip";
    const archive = "1111111111111111111111111111111111111111111111111111111111111111";
    const program = "2222222222222222222222222222222222222222222222222222222222222222";
    const others = archive ++ "  node-v26.15.1-win-x64.7z\n" ++ program ++ "  win-x64/node.exe\n";
    try std.testing.expectEqualStrings(sum, checksum(others ++ sum ++ "  " ++ name ++ "\n", name).?);
    try std.testing.expect(checksum(others, name) == null);
    try std.testing.expect(checksum(others ++ sum[0..63] ++ "  " ++ name ++ "\n", name) == null);
}

test "Node.js is downloaded, checked, and only node.exe and its licence are kept" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    try world.serve(&testing.node_files);

    const folder = try world.ensureNode("v26.15.1");
    const expected = try std.fs.path.join(world.arena.allocator(), &.{ world.root, "toolchain", "node", "v26.15.1" });
    try std.testing.expectEqualStrings(expected, folder);
    try world.expectFile("toolchain/node/v26.15.1/node.exe", "pretend node");
    try world.expectFile("toolchain/node/v26.15.1/LICENSE", "pretend licence");
    try std.testing.expectEqual(@as(usize, 2), try world.count("toolchain/node/v26.15.1"));
    try std.testing.expectEqual(@as(usize, 1), try world.count("toolchain/node"));
    try std.testing.expect(world.recorder.saw("info: Downloading Node.js 26.15.1 (about 40 MB)..."));

    const requests = world.fake.requests;
    try std.testing.expectEqualStrings(expected, try world.ensureNode("v26.15.1"));
    try std.testing.expectEqual(requests, world.fake.requests);
}

test "the Node.js download shows its progress" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    try world.serve(&testing.node_files);
    // Progress shows once a MiB has come, so this body, which isn't the zip, is bigger.
    const body = try world.arena.allocator().alloc(u8, 2 * 1024 * 1024);
    @memset(body, 'x');
    try world.fake.put(pretend_zip_url, body);

    try std.testing.expectError(error.DownloadDamaged, world.ensureNode("v26.15.1"));
    try std.testing.expect(world.recorder.progress_calls > 0);
}

test "a Node.js download that doesn't match its checksum is refused and leaves nothing" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    try world.serve(&testing.node_files);
    try world.fake.put(pretend_zip_url, "not what SHASUMS256.txt describes");

    try std.testing.expectError(error.DownloadDamaged, world.ensureNode("v26.15.1"));
    try std.testing.expectEqual(@as(usize, 0), try world.count("toolchain/node"));
}

test "an unpacked Node.js without node.exe is error.NodeGone and leaves nothing" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    try world.serve(&.{
        .{ .path = "node-v26.15.1-win-x64/LICENSE", .data = "pretend licence" },
        .{ .path = "node-v26.15.1-win-x64/README.md", .data = "pretend readme" },
    });

    try std.testing.expectError(error.NodeGone, world.ensureNode("v26.15.1"));
    try std.testing.expectEqual(@as(usize, 0), try world.count("toolchain/node"));
}

test "only a whole Node.js counts as kept, and the newest does" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const allocator = world.arena.allocator();
    const io = std.testing.io;
    const layout: Layout = .{ .root = world.root };

    try std.testing.expect(try kept(allocator, io, layout) == null);
    for ([_][]const u8{ "v9.0.0", "v26.15.1", "new" }) |name| {
        for ([_][]const u8{ "LICENSE", "node.exe" }) |file| try world.write(try std.fmt.allocPrint(allocator, "toolchain/node/{s}/{s}", .{ name, file }), "pretend");
    }
    // Newer ones, each without one of the two files.
    try world.write("toolchain/node/v30.0.0/LICENSE", "pretend licence");
    try world.write("toolchain/node/v31.0.0/node.exe", "pretend node");
    try std.testing.expectEqualStrings("v26.15.1", (try kept(allocator, io, layout)).?);
}

test "a kept Node.js without its licence is downloaded again" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    try world.serve(&testing.node_files);
    try world.write("toolchain/node/v26.15.1/node.exe", "old node");

    _ = try world.ensureNode("v26.15.1");
    try world.expectFile("toolchain/node/v26.15.1/node.exe", "pretend node");
    try world.expectFile("toolchain/node/v26.15.1/LICENSE", "pretend licence");
}

test "ensure starts again over what a cut-short try left" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    try world.serve(&testing.node_files);
    try world.write("toolchain/node/new/node.exe", "half of node");
    try world.write("toolchain/node/new.zip", "half of a zip");
    try world.tmp.dir.createDirPath(std.testing.io, "toolchain/node/v26.15.1");

    _ = try world.ensureNode("v26.15.1");
    try world.expectFile("toolchain/node/v26.15.1/node.exe", "pretend node");
    try std.testing.expectEqual(@as(usize, 1), try world.count("toolchain/node"));
}

test "a whole Node.js still has what a cut-short clean-up left cleared away" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    try world.write("toolchain/node/v26.15.1/node.exe", "pretend node");
    try world.write("toolchain/node/v26.15.1/LICENSE", "pretend licence");
    try world.write("toolchain/node/new/node_modules/npm/package.json", "{}");
    try world.write("toolchain/node/new.zip", "a zip");

    _ = try world.ensureNode("v26.15.1");
    try std.testing.expectEqual(@as(usize, 1), try world.count("toolchain/node"));
    try std.testing.expectEqual(@as(usize, 0), world.fake.requests);
}

test "only a file that isn't there counts as not there" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const allocator = world.arena.allocator();
    const io = std.testing.io;
    try world.write("file", "a file, not a folder");

    try std.testing.expect(try exists(io, try std.fs.path.join(allocator, &.{ world.root, "file" })));
    try std.testing.expect(!try exists(io, try std.fs.path.join(allocator, &.{ world.root, "gone" })));
    try std.testing.expect(!try exists(io, try std.fs.path.join(allocator, &.{ world.root, "file", "node.exe" })));
    try std.testing.expectError(error.BadPathName, exists(io, try std.fs.path.join(allocator, &.{ world.root, "a<b" })));
}

test "a toolchain folder that can't be read keeps no Node.js" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    try world.write("toolchain/node", "a file where the folder belongs");

    try std.testing.expect(try kept(world.arena.allocator(), std.testing.io, .{ .root = world.root }) == null);
}

test "a version that isn't three plain numbers is refused before anything is removed or asked for" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    try world.write("data/keep.txt", "saves");

    for ([_][]const u8{ "v1.0.0\\..\\..\\..\\data", "26.15.1", "v26.15", "v26.15.1.0", "v26..1", "v1234567890.0.0" }) |version| {
        try std.testing.expectError(error.UnexpectedReply, world.ensureNode(version));
    }
    try world.expectFile("data/keep.txt", "saves");
    try std.testing.expectEqual(@as(usize, 0), world.fake.requests);
}

test "putIn copies the licence and node.exe over what's there" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const allocator = world.arena.allocator();
    try world.write("kept/node.exe", "new node");
    try world.write("kept/LICENSE", "new licence");
    try world.write("game/node/node.exe", "old node");

    const from = try std.fs.path.join(allocator, &.{ world.root, "kept" });
    const to = try std.fs.path.join(allocator, &.{ world.root, "game", "node" });
    try putIn(allocator, std.testing.io, from, to);
    try world.expectFile("game/node/node.exe", "new node");
    try world.expectFile("game/node/LICENSE", "new licence");
    try world.expectFile("kept/node.exe", "new node");
}

test "putIn clears away what a killed copy left" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const allocator = world.arena.allocator();
    try world.write("kept/node.exe", "new node");
    try world.write("kept/LICENSE", "new licence");
    try world.write("game/node/node.zzzps-part", "half of node");

    try putIn(allocator, std.testing.io, try std.fs.path.join(allocator, &.{ world.root, "kept" }), try std.fs.path.join(allocator, &.{ world.root, "game", "node" }));
    try world.expectFile("game/node/node.exe", "new node");
    try world.expectFile("game/node/LICENSE", "new licence");
    try std.testing.expectEqual(@as(usize, 2), try world.count("game/node"));
}

test "putIn puts node.exe in last, and says when it's gone" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const allocator = world.arena.allocator();
    const io = std.testing.io;
    try world.write("no-licence/node.exe", "new node");
    try world.write("no-node/LICENSE", "new licence");
    const to = try std.fs.path.join(allocator, &.{ world.root, "game", "node" });

    try std.testing.expectError(error.FileNotFound, putIn(allocator, io, try std.fs.path.join(allocator, &.{ world.root, "no-licence" }), to));
    try std.testing.expectError(error.FileNotFound, world.tmp.dir.statFile(io, "game/node/node.exe", .{}));
    try std.testing.expectError(error.NodeGone, putIn(allocator, io, try std.fs.path.join(allocator, &.{ world.root, "no-node" }), to));
    try std.testing.expectEqual(@as(usize, 1), try world.count("game/node"));
}

test "the real Node.js is downloaded, checked, kept and runs (only with ZZZPSTOOLS_NETWORK_TESTS)" {
    if (!(std.testing.environ.containsUnempty(std.testing.allocator, "ZZZPSTOOLS_NETWORK_TESTS") catch false)) return error.SkipZigTest;
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const allocator = world.arena.allocator();
    const io = std.testing.io;
    var http: net_mod.Http = .init(std.testing.allocator, io);
    defer http.deinit();
    var environ = try std.testing.environ.createMap(allocator);
    http.client.initDefaultProxies(allocator, &environ) catch {};

    const version = try find(allocator, io, http.net());
    const folder = try ensure(allocator, io, http.net(), .{ .root = world.root }, version, world.recorder.events());

    const exe = try std.fs.path.join(allocator, &.{ folder, "node.exe" });
    const cwd = std.Io.Dir.cwd();
    var start: [2]u8 = undefined;
    try std.testing.expectEqualStrings("MZ", try cwd.readFile(io, exe, &start));
    try std.testing.expect((try cwd.statFile(io, exe, .{})).size > 50 * 1000 * 1000);
    const licence = try cwd.readFileAlloc(io, try std.fs.path.join(allocator, &.{ folder, "LICENSE" }), allocator, .limited(1024 * 1024));
    try std.testing.expect(std.mem.indexOf(u8, licence, "Node.js is licensed for use as follows") != null);
    const ran = try std.process.run(allocator, io, .{ .argv = &.{ exe, "--version" } });
    try std.testing.expect(ran.term.success());
    try std.testing.expectEqualStrings(version, std.mem.trim(u8, ran.stdout, " \r\n"));
}
