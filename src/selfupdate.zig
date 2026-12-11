//! Updating ZZZPSTools itself (tool auto-update spec): the newest published release is
//! downloaded, checked against the SHA-256 GitHub lists for it, unpacked, and its program
//! swapped in by renaming, since Windows lets a running program be renamed but not replaced.
//! Used by `ZZZPSTools update-tool` and the window's Update ZZZPSTools alike.

const std = @import("std");
const zift = @import("zift");
const setup = @import("setup.zig");
const status = @import("status.zig");
const words = @import("words.zig");
const servers = @import("servers.zig");
const lock = @import("lock.zig");
const net_mod = @import("net.zig");
const state_mod = @import("state.zig");
const win = @import("win.zig");

/// The folder under the ZZZPSTools folder where a release is downloaded and unpacked. An update
/// empties it when it starts and removes it when it ends, so its name is one only ZZZPSTools makes:
/// a player may keep their own files in a folder named `update`.
const work_folder = "ZZZPSTools-update";

/// A newer release, downloaded, checked and unpacked: `folder` holds its `ZZZPSTools.exe`, which
/// says it's `version`.
pub const Fetched = struct { version: []const u8, folder: []const u8 };

/// Reads the newest release, and when it's newer than `current_version`, downloads its zip into
/// `ZZZPSTools-update\`, checks it against the SHA-256 GitHub lists, unpacks it and checks the program's
/// version. Null when nothing is newer (said). Nothing outside `ZZZPSTools-update\` changes.
fn fetch(ctx: setup.Context, current_version: []const u8) !?Fetched {
    const newer = switch (status.readRelease(ctx.allocator, ctx.io, ctx.net, current_version)) {
        .newest, .none_published => {
            ctx.events.say(.info, "ZZZPSTools {s} is the newest release.", .{current_version});
            return null;
        },
        .unreachable_now => |problem| {
            ctx.events.say(.failure, "Can't check for a newer ZZZPSTools right now.", .{});
            words.reason(ctx.events, problem.err, if (problem.failure) |*failure| failure else null);
            return error.Reported;
        },
        .unreadable => {
            ctx.events.say(.failure, "Can't check for a newer ZZZPSTools right now.", .{});
            return error.Reported;
        },
        .newer => |found| found,
    };
    const file = newer.installable orelse {
        ctx.events.say(.failure, "ZZZPSTools {s} can't be installed from inside ZZZPSTools. Download it from {s}.", .{ newer.version, status.releases_page });
        return error.Reported;
    };
    const cwd = std.Io.Dir.cwd();
    const work = try ctx.layout.path(ctx.allocator, &.{work_folder});
    // Whatever an earlier try left (a half download, an unpacked folder) goes first.
    try cwd.deleteTree(ctx.io, work);
    try cwd.createDirPath(ctx.io, work);
    const zip = try std.fs.path.join(ctx.allocator, &.{ work, try std.fmt.allocPrint(ctx.allocator, "ZZZPSTools-v{s}.zip", .{newer.version}) });
    const label = try std.fmt.allocPrint(ctx.allocator, "ZZZPSTools {s}", .{newer.version});
    const downloaded = try ctx.net.download(ctx.io, file.url, zip, ctx.events, label, file.size);
    if (!std.mem.eql(u8, &downloaded.sha256, &file.sha256)) {
        ctx.events.note("The download's SHA-256 is {s}; GitHub lists {s}.", .{ &downloaded.sha256, &file.sha256 });
        cwd.deleteFile(ctx.io, zip) catch {};
        ctx.events.say(.failure, "The download didn't match the release GitHub lists, so nothing was changed. Try again later.", .{});
        return error.Reported;
    }
    const folder = try std.fs.path.join(ctx.allocator, &.{ work, try std.fmt.allocPrint(ctx.allocator, "v{s}", .{newer.version}) });
    zift.extractArchive(ctx.allocator, ctx.io, .{ .archive_path = zip, .destination = folder, .out = ctx.events.zift_out, .free_space = ctx.free_space }) catch |err| {
        if (err == error.OutOfMemory or err == error.Interrupted) return err;
        ctx.events.note("The download couldn't be unpacked ({s}).", .{@errorName(err)});
        return notUnpacked(ctx);
    };
    const exe = try std.fs.path.join(ctx.allocator, &.{ folder, "ZZZPSTools.exe" });
    _ = cwd.statFile(ctx.io, exe, .{}) catch |err| {
        ctx.events.note("The unpacked ZZZPSTools.exe isn't there ({s}).", .{@errorName(err)});
        return notUnpacked(ctx);
    };
    const says = ctx.system.fileVersion(ctx.allocator, exe) catch |err| {
        if (err == error.OutOfMemory) return err;
        ctx.events.note("The downloaded ZZZPSTools.exe has no version ({s}).", .{@errorName(err)});
        return notUnpacked(ctx);
    };
    if (!std.mem.eql(u8, says, newer.version)) {
        ctx.events.say(.failure, "The downloaded ZZZPSTools says it's {s}, not {s}, so nothing was changed.", .{ says, newer.version });
        return error.Reported;
    }
    return .{ .version = newer.version, .folder = folder };
}

/// The download matched GitHub's SHA-256, so a program that can't be unpacked or read is most
/// likely antivirus software's doing.
fn notUnpacked(ctx: setup.Context) error{Reported} {
    ctx.events.say(.failure, "ZZZPSTools.exe couldn't be unpacked from the download, so nothing was changed. Antivirus software may have blocked or removed it: check its quarantine or protection history, then try again.", .{});
    return error.Reported;
}

/// The versions an update went from and to.
pub const Updated = struct { from: []const u8, to: []const u8 };

/// Where an update leaves the versions it went from and to, one a line, for the next window
/// to tell (`takeDone`).
const done_file = "update-done.txt";

/// The release's documents, swapped in after the program when the release has them.
const documents = [_][]const u8{ "README.md", "FAQ.md", "LICENSE" };

/// Updates ZZZPSTools to the newest release, under run.lock: fetches and checks it, then swaps
/// the program (and its documents) in, keeping the old ones beside them as `.old`. Null when
/// nothing is newer. The running program carries on as it was; the new one is used from the
/// next start.
pub fn run(ctx: setup.Context, current_version: []const u8) !?Updated {
    if (!sameFolder(std.fs.path.dirname(ctx.program.path) orelse "", ctx.layout.root)) {
        ctx.events.say(.failure, "ZZZPSTools can't update itself from here: it isn't running from its own folder.", .{});
        return error.Reported;
    }
    const cwd = std.Io.Dir.cwd();
    var root = try cwd.openDir(ctx.io, ctx.layout.root, .{});
    defer root.close(ctx.io);
    // A damaged state.zon doesn't stop an update of the program: the lock only uses it to stop
    // servers an earlier `run` left.
    const current = state_mod.load(ctx.allocator, ctx.io, root) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => state_mod.State{},
    };
    try servers.takeLock(setup.lockContext(ctx, current), root, .update_tool);
    defer lock.release(ctx.allocator, ctx.io, root, ctx.program.pid);
    const work = try ctx.layout.path(ctx.allocator, &.{work_folder});
    defer cwd.deleteTree(ctx.io, work) catch {};
    const fetched = try fetch(ctx, current_version) orelse return null;
    try swapIn(ctx, ctx.program.path, fetched.folder);
    const done = try std.fmt.allocPrint(ctx.allocator, "{s}\n{s}\n", .{ current_version, fetched.version });
    root.writeFile(ctx.io, .{ .sub_path = done_file, .data = done }) catch |err|
        ctx.events.note("{s} couldn't be written ({s}).", .{ done_file, @errorName(err) });
    ctx.events.say(.success, "ZZZPSTools was updated to {s}.", .{fetched.version});
    return .{ .from = current_version, .to = fetched.version };
}

/// Whether two folder paths name the same folder: ASCII case and trailing separators aside.
fn sameFolder(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.mem.trimEnd(u8, a, "\\/"), std.mem.trimEnd(u8, b, "\\/"));
}

/// Puts `folder`'s ZZZPSTools.exe in place of `program_path`, then the documents next to it.
/// The program is read back once in place; if it can't be moved in, or isn't there as it was
/// unpacked (antivirus software may take it), the old one is put back.
fn swapIn(ctx: setup.Context, program_path: []const u8, folder: []const u8) !void {
    const new_exe = try std.fs.path.join(ctx.allocator, &.{ folder, "ZZZPSTools.exe" });
    const expected = try net_mod.sha256File(ctx.io, new_exe);
    const aside = moveAside(ctx, program_path) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return notReplaced(ctx),
    };
    const moved = if (win.moveFile(ctx.allocator, new_exe, program_path)) |_| true else |err| moved: {
        ctx.events.note("{s} couldn't be moved to {s} ({s}).", .{ new_exe, program_path, @errorName(err) });
        break :moved false;
    };
    const in_place = moved and if (net_mod.sha256File(ctx.io, program_path)) |found| std.mem.eql(u8, &found, &expected) else |_| false;
    if (!in_place) {
        if (moved) ctx.events.note("The new {s} wasn't there as it was unpacked.", .{std.fs.path.basename(program_path)});
        putBack(ctx, program_path, aside) catch |err| {
            ctx.events.note("Putting the old one back failed ({s}).", .{@errorName(err)});
            return undoFailed(ctx, program_path, aside);
        };
        return notReplaced(ctx);
    }
    const dir = std.fs.path.dirname(program_path) orelse ".";
    for (documents) |name| {
        const new = try std.fs.path.join(ctx.allocator, &.{ folder, name });
        _ = std.Io.Dir.cwd().statFile(ctx.io, new, .{}) catch continue;
        swapFile(ctx, new, try std.fs.path.join(ctx.allocator, &.{ dir, name })) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => ctx.events.say(.warning, "{s} couldn't be replaced, so the old one was kept.", .{name}),
        };
    }
}

/// A document: moves `new_path` to `target`, the file there first renamed aside (`moveAside`).
/// If the move fails, the old file is renamed back.
fn swapFile(ctx: setup.Context, new_path: []const u8, target: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const aside = try moveAside(ctx, target);
    cwd.rename(new_path, cwd, target, ctx.io) catch |err| {
        ctx.events.note("{s} couldn't be moved to {s} ({s}).", .{ new_path, target, @errorName(err) });
        if (aside.len != 0) cwd.rename(aside, cwd, target, ctx.io) catch |undo_err|
            ctx.events.note("{s} couldn't be renamed back ({s}).", .{ aside, @errorName(undo_err) });
        return err;
    };
}

/// Renames `target` to `<target>.old`, or `.old-2` … `.old-9` when an older one there can't be
/// replaced (still in use). "" when there's no `target`. `win.moveFile`, since `target` may be
/// the running program.
fn moveAside(ctx: setup.Context, target: []const u8) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    _ = cwd.statFile(ctx.io, target, .{}) catch |err| switch (err) {
        error.FileNotFound => return "",
        else => return err,
    };
    var last: anyerror = error.AccessDenied;
    for (1..10) |n| {
        const aside = if (n == 1)
            try std.fmt.allocPrint(ctx.allocator, "{s}.old", .{target})
        else
            try std.fmt.allocPrint(ctx.allocator, "{s}.old-{d}", .{ target, n });
        // An older one there goes first; one still in use stays, and the next name is tried.
        cwd.deleteFile(ctx.io, aside) catch |err| switch (err) {
            error.FileNotFound => {},
            else => {
                ctx.events.note("{s} couldn't be deleted ({s}).", .{ aside, @errorName(err) });
                last = err;
                continue;
            },
        };
        if (win.moveFile(ctx.allocator, target, aside)) |_| return aside else |err| {
            ctx.events.note("{s} couldn't be renamed to {s} ({s}).", .{ target, aside, @errorName(err) });
            last = err;
        }
    }
    return last;
}

/// Undoes a swap whose new file isn't right: removes it, and renames the old one back.
fn putBack(ctx: setup.Context, target: []const u8, aside: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    cwd.deleteFile(ctx.io, target) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    if (aside.len != 0) try win.moveFile(ctx.allocator, aside, target);
}

fn notReplaced(ctx: setup.Context) error{Reported} {
    ctx.events.say(.failure, "ZZZPSTools couldn't replace itself, so the version you have was kept. Antivirus software may have blocked or removed the new ZZZPSTools.exe: check its quarantine or protection history, then try again.", .{});
    return error.Reported;
}

/// At every start: deletes the `.old` files an update left in the program's folder (its own
/// name's and the documents'). One still in use (the old program may still be ending) is left
/// for a later start. Never fails.
pub fn tidy(allocator: std.mem.Allocator, io: std.Io, program_path: []const u8) void {
    const dir = std.fs.path.dirname(program_path) orelse ".";
    const names = [_][]const u8{std.fs.path.basename(program_path)} ++ documents;
    for (names) |name| {
        for (1..10) |n| {
            const old = (if (n == 1)
                std.fmt.allocPrint(allocator, "{s}.old", .{name})
            else
                std.fmt.allocPrint(allocator, "{s}.old-{d}", .{ name, n })) catch return;
            const path = std.fs.path.join(allocator, &.{ dir, old }) catch return;
            std.Io.Dir.cwd().deleteFile(io, path) catch {};
        }
    }
}

/// The versions the last update went from and to, once: `update-done.txt` is deleted as it's
/// read. Null when there's none, or it can't be read as two versions.
pub fn takeDone(allocator: std.mem.Allocator, io: std.Io, root: []const u8) ?Updated {
    const path = std.fs.path.join(allocator, &.{ root, done_file }) catch return null;
    const cwd = std.Io.Dir.cwd();
    const text = cwd.readFileAlloc(io, path, allocator, .limited(4096)) catch |err| {
        if (err != error.FileNotFound) cwd.deleteFile(io, path) catch {};
        return null;
    };
    cwd.deleteFile(io, path) catch {};
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    const from = lines.next() orelse return null;
    const to = lines.next() orelse return null;
    if (lines.next() != null or !versionLike(from) or !versionLike(to)) return null;
    return .{ .from = from, .to = to };
}

fn versionLike(text: []const u8) bool {
    if (text.len == 0 or text.len > 32 or std.mem.indexOfScalar(u8, text, '.') == null) return false;
    for (text) |char| if (!std.ascii.isAlphanumeric(char) and char != '.' and char != '-') return false;
    return true;
}

/// What the window found when the new program it reopens with couldn't be started.
pub const AfterFailedStart = enum {
    /// It's there: something (antivirus software, likely) stopped it starting.
    present,
    /// It was gone, and the program the update kept as `.old` was put back in its place.
    put_back,
    /// It was gone, and there was no `.old` to put back.
    lost,
};

/// After an update, when the new program couldn't be started: if it's gone (antivirus software
/// may have taken it), the newest `.old` the update kept goes back in its place, and
/// `update-done.txt` goes too, since the program wasn't updated in the end. Never fails.
pub fn afterFailedStart(allocator: std.mem.Allocator, io: std.Io, program_path: []const u8) AfterFailedStart {
    const cwd = std.Io.Dir.cwd();
    if (cwd.statFile(io, program_path, .{})) |_| return .present else |err| if (err != error.FileNotFound) return .present;
    // `.old-2` and up are only used when an older `.old` was still in use, so the highest is
    // the newest.
    var n: usize = 9;
    while (n >= 1) : (n -= 1) {
        const old = (if (n == 1)
            std.fmt.allocPrint(allocator, "{s}.old", .{program_path})
        else
            std.fmt.allocPrint(allocator, "{s}.old-{d}", .{ program_path, n })) catch return .lost;
        if (win.moveFile(allocator, old, program_path)) |_| {
            const dir = std.fs.path.dirname(program_path) orelse ".";
            if (std.fs.path.join(allocator, &.{ dir, done_file })) |done| cwd.deleteFile(io, done) catch {} else |_| {}
            return .put_back;
        } else |_| {}
    }
    return .lost;
}

/// The box's words when the new program couldn't be started, naming it as it's called.
pub fn failedStartText(allocator: std.mem.Allocator, program_path: []const u8, found: AfterFailedStart) ![]const u8 {
    const name = std.fs.path.basename(program_path);
    return switch (found) {
        .present => std.fmt.allocPrint(allocator, "ZZZPSTools was updated, but the new {s} couldn't start. Antivirus software may have blocked it: check its quarantine or protection history, then open {s} again.", .{ name, name }),
        .put_back => std.fmt.allocPrint(allocator, "ZZZPSTools was updated, but the new {s} couldn't start and is gone, so the version you had was put back. Antivirus software may have removed it: check its quarantine or protection history.", .{name}),
        .lost => std.fmt.allocPrint(allocator, "ZZZPSTools was updated, but the new {s} couldn't start and is gone. Antivirus software may have removed it: check its quarantine or protection history, or download ZZZPSTools again.", .{name}),
    };
}

/// `aside` is where the old program went.
fn undoFailed(ctx: setup.Context, program_path: []const u8, aside: []const u8) error{Reported} {
    ctx.events.say(.failure, "ZZZPSTools couldn't finish replacing itself. Rename {s} in {s} back to {s}, then try again.", .{ std.fs.path.basename(aside), std.fs.path.dirname(program_path) orelse ".", std.fs.path.basename(program_path) });
    return error.Reported;
}

const testing = @import("testing.zig");
const Recorder = @import("events.zig").Recorder;

/// A release's files, a normal one: the program and the documents next to it.
const release_files = [_]zift.testing.File{
    .{ .path = "ZZZPSTools.exe", .data = "new exe" },
    .{ .path = "README.md", .data = "new readme" },
    .{ .path = "FAQ.md", .data = "new faq" },
    .{ .path = "LICENSE", .data = "new license" },
};

/// A ZZZPSTools folder (`setup.World`), its program `ZZZPSTools.exe` saying "old exe", and the
/// new program in a download saying it's 0.2.1.
const Scene = struct {
    world: *setup.World,
    recorder: Recorder,

    fn open(a: std.mem.Allocator) !*Scene {
        const self = try a.create(Scene);
        self.* = .{ .world = try setup.World.init(a), .recorder = .init(a, &.{}) };
        self.world.system.file_version = "0.2.1";
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = try self.inRoot("ZZZPSTools.exe"), .data = "old exe" });
        return self;
    }

    fn close(self: *Scene) void {
        self.world.deinit();
    }

    fn context(self: *Scene) !setup.Context {
        var ctx = self.world.context(&self.recorder);
        ctx.program.path = try self.inRoot("ZZZPSTools.exe");
        return ctx;
    }

    fn inRoot(self: *Scene, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.world.allocator, &.{ self.world.root, name });
    }

    fn read(self: *Scene, path: []const u8) ![]const u8 {
        return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, self.world.allocator, .limited(1 << 20));
    }

    fn there(path: []const u8) bool {
        _ = std.Io.Dir.cwd().statFile(std.testing.io, path, .{}) catch return false;
        return true;
    }

    /// Publishes `version` with `files` zipped: the release reply naming its zip (with `digest`,
    /// or the zip's real SHA-256), and the zip at its address.
    fn publish(self: *Scene, version: []const u8, files: []const zift.testing.File, digest: ?[]const u8) !void {
        const a = self.world.allocator;
        const io = std.testing.io;
        const zip_path = try self.world.at(try std.fmt.allocPrint(a, "release-{s}.zip", .{version}));
        try zift.testing.writeZip(a, io, zip_path, files);
        const bytes = try self.read(zip_path);
        const url = try std.fmt.allocPrint(a, "https://github.com/mcbeaver98/ZZZPSTools/releases/download/v{s}/ZZZPSTools-v{s}.zip", .{ version, version });
        try self.world.fake.put(url, bytes);
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
        const real = try std.fmt.allocPrint(a, "sha256:{s}", .{std.fmt.bytesToHex(hash, .lower)});
        const reply = try std.fmt.allocPrint(a, "{{\"tag_name\":\"v{s}\",\"assets\":[{{\"name\":\"ZZZPSTools-v{s}.zip\",\"size\":{d},\"digest\":\"{s}\",\"browser_download_url\":\"{s}\"}}]}}", .{ version, version, bytes.len, digest orelse real, url });
        try self.world.fake.put(status.releases_url, reply);
    }
};

test "self-update: nothing newer is said, and nothing is downloaded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scene = try Scene.open(arena.allocator());
    defer scene.close();
    try scene.publish("0.2.0", &release_files, null);
    try std.testing.expect(try fetch(try scene.context(), "0.2.0") == null);
    try std.testing.expect(scene.recorder.saw("ZZZPSTools 0.2.0 is the newest release."));
    try std.testing.expect(!Scene.there(try scene.inRoot(work_folder)));
}

test "self-update: a newer release without its zip sends the player to the download page" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scene = try Scene.open(arena.allocator());
    defer scene.close();
    try scene.world.fake.put(status.releases_url, "{\"tag_name\":\"v0.2.1\",\"assets\":[]}");
    try std.testing.expectError(error.Reported, fetch(try scene.context(), "0.2.0"));
    try std.testing.expect(scene.recorder.saw("ZZZPSTools 0.2.1 can't be installed from inside ZZZPSTools. Download it from https://github.com/mcbeaver98/ZZZPSTools/releases/latest."));
    try std.testing.expect(!Scene.there(try scene.inRoot(work_folder)));
}

test "self-update: a release check that can't reach GitHub says why" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scene = try Scene.open(arena.allocator());
    defer scene.close();
    try scene.world.fake.failWith(status.releases_url, .{ .status = 500 }, 100);
    try std.testing.expectError(error.Reported, fetch(try scene.context(), "0.2.0"));
    try std.testing.expect(scene.recorder.saw("Can't check for a newer ZZZPSTools right now."));
}

test "self-update: a download that doesn't match GitHub's SHA-256 changes nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scene = try Scene.open(arena.allocator());
    defer scene.close();
    try scene.publish("0.2.1", &release_files, "sha256:0000000000000000000000000000000000000000000000000000000000000000");
    try std.testing.expectError(error.Reported, fetch(try scene.context(), "0.2.0"));
    try std.testing.expect(scene.recorder.saw("The download didn't match the release GitHub lists, so nothing was changed. Try again later."));
    try std.testing.expectEqualStrings("old exe", try scene.read(try scene.inRoot("ZZZPSTools.exe")));
    try std.testing.expect(!Scene.there(try scene.inRoot(work_folder ++ "\\ZZZPSTools-v0.2.1.zip")));
}

/// The words when the new program isn't there to check after unpacking: the download matched
/// GitHub's SHA-256, so antivirus software taking the new file is the likely cause.
const not_unpacked = "ZZZPSTools.exe couldn't be unpacked from the download, so nothing was changed. Antivirus software may have blocked or removed it: check its quarantine or protection history, then try again.";

test "self-update: a download whose ZZZPSTools.exe isn't there after unpacking points at antivirus" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scene = try Scene.open(arena.allocator());
    defer scene.close();
    try scene.publish("0.2.1", &.{.{ .path = "README.md", .data = "new readme" }}, null);
    try std.testing.expectError(error.Reported, fetch(try scene.context(), "0.2.0"));
    try std.testing.expect(scene.recorder.saw(not_unpacked));
    try std.testing.expectEqualStrings("old exe", try scene.read(try scene.inRoot("ZZZPSTools.exe")));
}

test "self-update: a new program whose version can't be read points at antivirus" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scene = try Scene.open(arena.allocator());
    defer scene.close();
    scene.world.system.file_version = null;
    try scene.publish("0.2.1", &release_files, null);
    try std.testing.expectError(error.Reported, fetch(try scene.context(), "0.2.0"));
    try std.testing.expect(scene.recorder.saw(not_unpacked));
    try std.testing.expect(scene.recorder.noted("has no version"));
}

test "self-update: a new program that says another version isn't installed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scene = try Scene.open(arena.allocator());
    defer scene.close();
    scene.world.system.file_version = "0.2.0";
    try scene.publish("0.2.1", &release_files, null);
    try std.testing.expectError(error.Reported, fetch(try scene.context(), "0.2.0"));
    try std.testing.expect(scene.recorder.saw("The downloaded ZZZPSTools says it's 0.2.0, not 0.2.1, so nothing was changed."));
}

test "self-update: a release zipped inside one folder is unpacked all the same" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scene = try Scene.open(arena.allocator());
    defer scene.close();
    try scene.publish("0.2.1", &.{
        .{ .path = "ZZZPSTools-v0.2.1/ZZZPSTools.exe", .data = "new exe" },
        .{ .path = "ZZZPSTools-v0.2.1/README.md", .data = "new readme" },
    }, null);
    const fetched = (try fetch(try scene.context(), "0.2.0")) orelse return error.TestExpectedFetched;
    try std.testing.expectEqualStrings("0.2.1", fetched.version);
    const exe = try std.fs.path.join(arena.allocator(), &.{ fetched.folder, "ZZZPSTools.exe" });
    try std.testing.expectEqualStrings("new exe", try scene.read(exe));
}

test "self-update: a leftover update folder from an earlier try is emptied first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scene = try Scene.open(arena.allocator());
    defer scene.close();
    const io = std.testing.io;
    try std.Io.Dir.cwd().createDirPath(io, try scene.inRoot(work_folder ++ "\\v0.2.1"));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try scene.inRoot(work_folder ++ "\\junk.txt"), .data = "junk" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try scene.inRoot(work_folder ++ "\\ZZZPSTools-v0.2.1.zip"), .data = "half" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try scene.inRoot(work_folder ++ "\\v0.2.1\\ZZZPSTools.exe"), .data = "stale" });
    try scene.publish("0.2.1", &release_files, null);
    const fetched = (try fetch(try scene.context(), "0.2.0")) orelse return error.TestExpectedFetched;
    try std.testing.expect(!Scene.there(try scene.inRoot(work_folder ++ "\\junk.txt")));
    const exe = try std.fs.path.join(arena.allocator(), &.{ fetched.folder, "ZZZPSTools.exe" });
    try std.testing.expectEqualStrings("new exe", try scene.read(exe));
}

test "self-update: the program and its documents are swapped, the old ones kept beside them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scene = try Scene.open(arena.allocator());
    defer scene.close();
    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();
    try cwd.writeFile(io, .{ .sub_path = try scene.inRoot("README.md"), .data = "old readme" });
    var root = try cwd.openDir(io, scene.world.root, .{});
    defer root.close(io);
    try state_mod.save(io, root, .{});
    const state_before = try scene.read(try scene.inRoot("state.zon"));
    try cwd.createDirPath(io, try scene.inRoot("data\\Persistent\\SDK"));
    try cwd.writeFile(io, .{ .sub_path = try scene.inRoot("data\\Persistent\\SDK\\passwd"), .data = "players" });
    try scene.publish("0.2.1", &release_files, null);

    const updated = (try run(try scene.context(), "0.2.0")) orelse return error.TestExpectedUpdated;
    try std.testing.expectEqualStrings("0.2.0", updated.from);
    try std.testing.expectEqualStrings("0.2.1", updated.to);
    try std.testing.expectEqualStrings("new exe", try scene.read(try scene.inRoot("ZZZPSTools.exe")));
    try std.testing.expectEqualStrings("old exe", try scene.read(try scene.inRoot("ZZZPSTools.exe.old")));
    try std.testing.expectEqualStrings("new readme", try scene.read(try scene.inRoot("README.md")));
    try std.testing.expectEqualStrings("old readme", try scene.read(try scene.inRoot("README.md.old")));
    try std.testing.expectEqualStrings("new faq", try scene.read(try scene.inRoot("FAQ.md")));
    try std.testing.expectEqualStrings("new license", try scene.read(try scene.inRoot("LICENSE")));
    try std.testing.expect(!Scene.there(try scene.inRoot("FAQ.md.old")));
    try std.testing.expect(!Scene.there(try scene.inRoot("LICENSE.old")));
    try std.testing.expect(!Scene.there(try scene.inRoot(work_folder)));
    try std.testing.expect(!Scene.there(try scene.inRoot("run.lock")));
    try std.testing.expectEqualStrings("0.2.0\n0.2.1\n", try scene.read(try scene.inRoot("update-done.txt")));
    try std.testing.expectEqualStrings(state_before, try scene.read(try scene.inRoot("state.zon")));
    try std.testing.expectEqualStrings("players", try scene.read(try scene.inRoot("data\\Persistent\\SDK\\passwd")));
    try std.testing.expect(scene.recorder.saw("ZZZPSTools was updated to 0.2.1."));
}

test "self-update: a renamed program is replaced under its own name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scene = try Scene.open(arena.allocator());
    defer scene.close();
    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();
    try cwd.deleteFile(io, try scene.inRoot("ZZZPSTools.exe"));
    const renamed = try scene.inRoot("ZZZPSTools (1).exe");
    try cwd.writeFile(io, .{ .sub_path = renamed, .data = "old exe" });
    try scene.publish("0.2.1", &release_files, null);
    var ctx = try scene.context();
    ctx.program.path = renamed;

    _ = (try run(ctx, "0.2.0")) orelse return error.TestExpectedUpdated;
    try std.testing.expectEqualStrings("new exe", try scene.read(renamed));
    try std.testing.expectEqualStrings("old exe", try scene.read(try scene.inRoot("ZZZPSTools (1).exe.old")));
    try std.testing.expect(!Scene.there(try scene.inRoot("ZZZPSTools.exe")));
}

test "self-update: a program that can't be moved aside is left as it was" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scene = try Scene.open(a);
    defer scene.close();
    try scene.publish("0.2.1", &release_files, null);
    const exe = try scene.inRoot("ZZZPSTools.exe");
    const held = try testing.holdLikeGame(a, exe);
    const result = run(try scene.context(), "0.2.0");
    testing.release(held);

    try std.testing.expectError(error.Reported, result);
    try std.testing.expect(scene.recorder.saw("ZZZPSTools couldn't replace itself, so the version you have was kept. Antivirus software may have blocked or removed the new ZZZPSTools.exe: check its quarantine or protection history, then try again."));
    try std.testing.expectEqualStrings("old exe", try scene.read(exe));
    try std.testing.expect(!Scene.there(try scene.inRoot("ZZZPSTools.exe.old")));
    try std.testing.expect(!Scene.there(try scene.inRoot("update-done.txt")));
}

test "self-update: a new program that can't be put in place puts the old one back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scene = try Scene.open(a);
    defer scene.close();
    const io = std.testing.io;
    const folder = try scene.world.at("new");
    try std.Io.Dir.cwd().createDirPath(io, folder);
    const new_exe = try std.fs.path.join(a, &.{ folder, "ZZZPSTools.exe" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = new_exe, .data = "new exe" });
    const exe = try scene.inRoot("ZZZPSTools.exe");
    const held = try testing.holdLikeGame(a, new_exe);
    const result = swapIn(try scene.context(), exe, folder);
    testing.release(held);

    try std.testing.expectError(error.Reported, result);
    try std.testing.expectEqualStrings("old exe", try scene.read(exe));
    try std.testing.expect(!Scene.there(try scene.inRoot("ZZZPSTools.exe.old")));
    try std.testing.expect(scene.recorder.saw("ZZZPSTools couldn't replace itself, so the version you have was kept."));
}

test "self-update: an .old another program holds stays, and the program goes beside it as .old-2" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scene = try Scene.open(a);
    defer scene.close();
    const old = try scene.inRoot("ZZZPSTools.exe.old");
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = old, .data = "older" });
    try scene.publish("0.2.1", &release_files, null);
    const held = try testing.holdOpen(a, old);
    const result = run(try scene.context(), "0.2.0");
    testing.release(held);

    _ = (try result) orelse return error.TestExpectedUpdated;
    try std.testing.expectEqualStrings("older", try scene.read(old));
    try std.testing.expectEqualStrings("old exe", try scene.read(try scene.inRoot("ZZZPSTools.exe.old-2")));
    try std.testing.expectEqualStrings("new exe", try scene.read(try scene.inRoot("ZZZPSTools.exe")));
}

test "self-update: refused while the servers run" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scene = try Scene.open(arena.allocator());
    defer scene.close();
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = try scene.inRoot("run.lock"), .data = ".{ .command = .run, .pid = 900, .program = \"ZZZPSTools.exe\", .helper = 901 }" });
    scene.world.system.others = &.{ .{ .pid = 900, .name = "ZZZPSTools.exe" }, .{ .pid = 901, .name = "ZZZPSTools.exe" } };
    try scene.publish("0.2.1", &release_files, null);

    try std.testing.expectError(error.Reported, run(try scene.context(), "0.2.0"));
    try std.testing.expect(scene.recorder.saw("The servers are running. Stop them first"));
    try std.testing.expect(!Scene.there(try scene.inRoot(work_folder)));
    try std.testing.expectEqualStrings("old exe", try scene.read(try scene.inRoot("ZZZPSTools.exe")));
}

test "self-update: the program must run from its own folder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scene = try Scene.open(arena.allocator());
    defer scene.close();
    try scene.publish("0.2.1", &release_files, null);
    var ctx = try scene.context();
    ctx.program.path = try scene.world.at("elsewhere\\ZZZPSTools.exe");

    try std.testing.expectError(error.Reported, run(ctx, "0.2.0"));
    try std.testing.expect(scene.recorder.saw("ZZZPSTools can't update itself from here: it isn't running from its own folder."));
}

test "self-update: a start deletes the old files left by an update" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scene = try Scene.open(arena.allocator());
    defer scene.close();
    const io = std.testing.io;
    for ([_][]const u8{ "ZZZPSTools.exe.old", "ZZZPSTools.exe.old-2", "README.md.old", "LICENSE.old", "state.zon", "notes.old.txt" }) |name|
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try scene.inRoot(name), .data = "x" });

    tidy(arena.allocator(), io, try scene.inRoot("ZZZPSTools.exe"));
    for ([_][]const u8{ "ZZZPSTools.exe.old", "ZZZPSTools.exe.old-2", "README.md.old", "LICENSE.old" }) |name|
        try std.testing.expect(!Scene.there(try scene.inRoot(name)));
    for ([_][]const u8{ "ZZZPSTools.exe", "state.zon", "notes.old.txt" }) |name|
        try std.testing.expect(Scene.there(try scene.inRoot(name)));
}

test "self-update: an old program still running is left for a later start" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scene = try Scene.open(a);
    defer scene.close();
    const io = std.testing.io;
    const old = try scene.inRoot("ZZZPSTools.exe.old");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = old, .data = "old exe" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try scene.inRoot("README.md.old"), .data = "old readme" });
    const held = try testing.holdOpen(a, old);
    tidy(a, io, try scene.inRoot("ZZZPSTools.exe"));
    testing.release(held);

    try std.testing.expect(Scene.there(old));
    try std.testing.expect(!Scene.there(try scene.inRoot("README.md.old")));
}

test "self-update: the updated versions are told once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scene = try Scene.open(a);
    defer scene.close();
    const io = std.testing.io;
    const done = try scene.inRoot("update-done.txt");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = done, .data = "0.2.0\n0.2.1\n" });

    const told = takeDone(a, io, scene.world.root) orelse return error.TestExpectedDone;
    try std.testing.expectEqualStrings("0.2.0", told.from);
    try std.testing.expectEqualStrings("0.2.1", told.to);
    try std.testing.expect(takeDone(a, io, scene.world.root) == null);
    try std.testing.expect(!Scene.there(done));

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = done, .data = "garbage" });
    try std.testing.expect(takeDone(a, io, scene.world.root) == null);
    try std.testing.expect(!Scene.there(done));
}

test "self-update: a player's own update folder is left alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scene = try Scene.open(arena.allocator());
    defer scene.close();
    const io = std.testing.io;
    try std.Io.Dir.cwd().createDirPath(io, try scene.inRoot("update"));
    const mine = try scene.inRoot("update\\zzz-3.4.2-3.4.3.ziff");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = mine, .data = "the player's update file" });

    try scene.publish("0.2.0", &release_files, null);
    try std.testing.expect(try run(try scene.context(), "0.2.0") == null);
    try std.testing.expectEqualStrings("the player's update file", try scene.read(mine));

    try scene.publish("0.2.1", &release_files, null);
    _ = (try run(try scene.context(), "0.2.0")) orelse return error.TestExpectedUpdated;
    try std.testing.expectEqualStrings("the player's update file", try scene.read(mine));
}

test "self-update: a new program gone after the update is put back from the newest .old" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scene = try Scene.open(a);
    defer scene.close();
    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();
    const exe = try scene.inRoot("ZZZPSTools.exe");
    try cwd.deleteFile(io, exe);
    try cwd.writeFile(io, .{ .sub_path = try scene.inRoot("ZZZPSTools.exe.old"), .data = "older" });
    try cwd.writeFile(io, .{ .sub_path = try scene.inRoot("ZZZPSTools.exe.old-2"), .data = "old exe" });
    try cwd.writeFile(io, .{ .sub_path = try scene.inRoot("update-done.txt"), .data = "0.2.0\n0.2.1\n" });

    try std.testing.expectEqual(AfterFailedStart.put_back, afterFailedStart(a, io, exe));
    try std.testing.expectEqualStrings("old exe", try scene.read(exe));
    try std.testing.expectEqualStrings("older", try scene.read(try scene.inRoot("ZZZPSTools.exe.old")));
    try std.testing.expect(!Scene.there(try scene.inRoot("ZZZPSTools.exe.old-2")));
    // The next window doesn't say it was updated: it wasn't, in the end.
    try std.testing.expect(!Scene.there(try scene.inRoot("update-done.txt")));
}

test "self-update: a new program still there, or nothing to put back, is said as it is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scene = try Scene.open(a);
    defer scene.close();
    const io = std.testing.io;
    const exe = try scene.inRoot("ZZZPSTools.exe");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try scene.inRoot("ZZZPSTools.exe.old"), .data = "old exe" });
    try std.testing.expectEqual(AfterFailedStart.present, afterFailedStart(a, io, exe));
    try std.testing.expectEqualStrings("old exe", try scene.read(try scene.inRoot("ZZZPSTools.exe.old")));

    const renamed = try scene.inRoot("ZZZPSTools (1).exe");
    try std.testing.expectEqual(AfterFailedStart.lost, afterFailedStart(a, io, renamed));
}

test "self-update: the words after a failed start name the program and point at antivirus" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const program = "C:\\Games\\ZZZPSTools\\ZZZPSTools (1).exe";
    try std.testing.expectEqualStrings("ZZZPSTools was updated, but the new ZZZPSTools (1).exe couldn't start. Antivirus software may have blocked it: check its quarantine or protection history, then open ZZZPSTools (1).exe again.", try failedStartText(a, program, .present));
    try std.testing.expectEqualStrings("ZZZPSTools was updated, but the new ZZZPSTools (1).exe couldn't start and is gone, so the version you had was put back. Antivirus software may have removed it: check its quarantine or protection history.", try failedStartText(a, program, .put_back));
    try std.testing.expectEqualStrings("ZZZPSTools was updated, but the new ZZZPSTools (1).exe couldn't start and is gone. Antivirus software may have removed it: check its quarantine or protection history, or download ZZZPSTools again.", try failedStartText(a, program, .lost));
}

/// Puts a real program file (a copy of this test program) at the scene's ZZZPSTools.exe, so
/// Windows can map it as a running program's file.
fn realProgram(scene: *Scene) ![]const u8 {
    const a = scene.world.allocator;
    const own = try std.process.executablePathAlloc(std.testing.io, a);
    const exe = try scene.inRoot("ZZZPSTools.exe");
    try std.Io.Dir.cwd().copyFile(own, std.Io.Dir.cwd(), exe, std.testing.io, .{});
    return exe;
}

test "self-update: the running program's file is moved aside and replaced" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scene = try Scene.open(a);
    defer scene.close();
    const exe = try realProgram(scene);
    const original = try net_mod.sha256File(std.testing.io, exe);
    const running = try testing.holdLikeRunningProgram(a, exe);
    defer testing.releaseProgram(running);

    try scene.publish("0.2.1", &release_files, null);
    _ = (try run(try scene.context(), "0.2.0")) orelse return error.TestExpectedUpdated;
    try std.testing.expectEqualStrings("new exe", try scene.read(exe));
    try std.testing.expectEqual(original, try net_mod.sha256File(std.testing.io, try scene.inRoot("ZZZPSTools.exe.old")));
}

test "self-update: the running program is put back when the new one can't be moved in" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scene = try Scene.open(a);
    defer scene.close();
    const exe = try realProgram(scene);
    const original = try net_mod.sha256File(std.testing.io, exe);
    const running = try testing.holdLikeRunningProgram(a, exe);
    defer testing.releaseProgram(running);
    const folder = try scene.inRoot("unpacked");
    try std.Io.Dir.cwd().createDirPath(std.testing.io, folder);
    const new_exe = try std.fs.path.join(a, &.{ folder, "ZZZPSTools.exe" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = new_exe, .data = "new exe" });
    const held = try testing.holdLikeGame(a, new_exe);
    defer testing.release(held);

    try std.testing.expectError(error.Reported, swapIn(try scene.context(), exe, folder));
    // The old program was moved aside, then back: the new one is what couldn't move.
    try std.testing.expect(scene.recorder.noted("couldn't be moved to"));
    try std.testing.expect(!scene.recorder.noted("couldn't be renamed to"));
    try std.testing.expectEqual(original, try net_mod.sha256File(std.testing.io, exe));
    try std.testing.expect(!Scene.there(try scene.inRoot("ZZZPSTools.exe.old")));
}

test "self-update: a gone new program is replaced by the old one while it still runs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scene = try Scene.open(a);
    defer scene.close();
    const exe = try realProgram(scene);
    const old = try scene.inRoot("ZZZPSTools.exe.old");
    try std.Io.Dir.cwd().rename(exe, std.Io.Dir.cwd(), old, std.testing.io);
    const running = try testing.holdLikeRunningProgram(a, old);
    defer testing.releaseProgram(running);

    try std.testing.expectEqual(AfterFailedStart.put_back, afterFailedStart(a, std.testing.io, exe));
    try std.testing.expect(Scene.there(exe));
    try std.testing.expect(!Scene.there(old));
}
