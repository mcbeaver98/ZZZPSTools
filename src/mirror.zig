//! ZZZPSTools' local git copy of a repo, in `<root>\mirrors\<name>\`: one pack, its index and
//! `copy.zon` (the pack's name and the branch heads). Updated through git at most once per command,
//! window look or window task (`net.Copies`), and used as it is when it can't be.

const std = @import("std");
const net_mod = @import("net.zig");
const sourcetable = @import("sourcetable.zig");
const words = @import("words.zig");
const zig_git = @import("zig_git.zig");
const git_pack = @import("git.zig");
const Events = @import("events.zig").Events;
const swap = @import("swap.zig");

/// The folder of every copy, in the ZZZPSTools folder.
pub const folder_name = "mirrors";
/// The pack's name and the heads; a copy is whatever this names.
const saved_name = "copy.zon";
/// Held while a copy is updated, so a second update waits and then finds the first one's copy.
const lock_name = "update.lock";
/// The pack being fetched and its index (`new.pack`, `new.idx`), until they are checked.
const new_stem = "new";

/// The copy of `repo` in the ZZZPSTools folder `root`: `<root>\mirrors\<repo.name>`.
pub fn folderOf(allocator: std.mem.Allocator, root: []const u8, repo: sourcetable.Repo) ![]const u8 {
    return std.fs.path.join(allocator, &.{ root, folder_name, repo.name });
}

/// A branch of the copy: `name` without `refs/heads/`, its commit (40 hex) and that commit's
/// committer time (Unix seconds).
pub const Head = struct { name: []const u8, commit: []const u8, time: i64 };

/// Why this command's update of a copy failed, when the copy is used as it is.
pub const Stale = struct { err: anyerror, failure: ?net_mod.Failure };

/// A usable copy. `pack` is `pack-<40 hex>`, the `.pack` and `.idx` files' name without the
/// extension; `heads` are sorted by name. It keeps no file open: each read opens them.
pub const Copy = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    folder: []const u8,
    pack: []const u8,
    heads: []const Head,
    /// Set when this command couldn't update it, so its newest commits may be missing.
    stale: ?Stale,

    // Reads of the copy: each opens the pack and index, reads and closes them; results belong to
    // `allocator`. A pack that doesn't decode is `error.PackDamaged`, and copy.zon is deleted, so
    // the next command's update fetches the whole copy again.
    pub fn has(self: Copy, id: []const u8) anyerror!bool {
        return hasCommit(self, id) catch |err| healed(self, err);
    }
    pub fn commit(self: Copy, id: []const u8) anyerror!?Commit {
        return readCommit(self, id) catch |err| healed(self, err);
    }
    pub fn resolve(self: Copy, prefix: []const u8) anyerror!?[]const u8 {
        return resolvePrefix(self, prefix) catch |err| healed(self, err);
    }
    pub fn log(self: Copy, branch: []const u8, page: usize, page_size: usize) anyerror![]const Commit {
        return readLog(self, branch, page, page_size) catch |err| healed(self, err);
    }
    pub fn file(self: Copy, commit_id: []const u8, path: []const u8) anyerror!?[]u8 {
        return readFile(self, commit_id, path) catch |err| healed(self, err);
    }
    pub fn checkout(self: Copy, commit_id: []const u8, dest: []const u8, unwritten: ?*[]const u8) anyerror!void {
        return checkoutCommit(self, commit_id, dest, unwritten) catch |err| healed(self, err);
    }
};

/// A read of `copy` failed with `err`. When the pack didn't decode, copy.zon is deleted (while it
/// still names this pack), so no command uses the copy again and the next one's update fetches
/// it whole, and `error.PackDamaged` is returned; any other error is returned as it is.
fn healed(copy: Copy, err: anyerror) anyerror {
    if (!git_pack.damaged(err)) return err;
    forget(copy) catch {};
    return error.PackDamaged;
}

fn forget(copy: Copy) !void {
    const saved = (try load(copy.allocator, copy.io, copy.folder)) orelse return;
    // A copy taken before two updates reads the pack copy.zon names now (`openPack`).
    const read_named = std.mem.eql(u8, saved.pack, copy.pack) or packGone(copy);
    if (!read_named) return;
    try std.Io.Dir.cwd().deleteFile(copy.io, try filePath(copy.allocator, copy.folder, saved_name, ""));
}

fn packGone(copy: Copy) bool {
    const pack = filePath(copy.allocator, copy.folder, copy.pack, ".pack") catch return false;
    _ = std.Io.Dir.cwd().statFile(copy.io, pack, .{}) catch |err| return err == error.FileNotFound;
    return false;
}

/// Said once per command when a copy is used as it is (the site, then the repo's title).
pub const stale_words = "Can't reach {s} to update ZZZPSTools' copy of {s}, so its newest commits may be missing.";

/// Said instead of `stale_words` when the update failed here, not on the network (the repo's title).
pub const stale_local_words = "Can't update ZZZPSTools' copy of {s}, so its newest commits may be missing.";

/// The line for `stale`: the site is blamed only for a network failure.
pub fn staleLine(allocator: std.mem.Allocator, stale: Stale, repo: sourcetable.Repo) ![]const u8 {
    if (stale.failure != null) return std.fmt.allocPrint(allocator, stale_words, .{ repo.site, titleOf(repo) });
    return std.fmt.allocPrint(allocator, stale_local_words, .{titleOf(repo)});
}

/// Said before a command or task fetches a copy's whole history (the repo's title).
pub const fetch_words = "Downloading ZZZPSTools' copy of {s}...";

/// What `copy.zon` holds.
const Saved = struct { pack: []const u8, heads: []const Branch = &.{} };
const Branch = struct { name: []const u8, commit: []const u8 };

/// The copy of `repo`, whose git address is `url`, updated through git once per command (the
/// first call; later ones in the same command use what it gave). A branch head the copy lacks
/// fetches the whole history again into a new pack, which replaces the old one only once it is
/// whole and checked. When the update fails, an existing copy is used as it is (`Copy.stale`);
/// with none, the failure is returned. `error.NoCopyFolder` when `net` has no `copies`.
pub fn get(allocator: std.mem.Allocator, io: std.Io, net: net_mod.Net, repo: sourcetable.Repo, url: []const u8) !Copy {
    const copies = net.copies orelse return error.NoCopyFolder;
    const folder = try folderOf(allocator, copies.root, repo);
    if (copies.tried.get(repo.name)) |tried| {
        // This command already tried: nothing is asked again.
        if (!tried.has_copy) return tried.err orelse error.FileNotFound;
        // No longer usable: a read found it damaged (`healed`), or it was deleted.
        var copy = (try open(allocator, io, folder)) orelse return tried.err orelse error.PackDamaged;
        copy.stale = staleFrom(tried);
        return copy;
    }
    var update: Update = .{ .allocator = allocator, .io = io, .net = net, .copies = copies, .repo = repo, .url = url, .folder = folder };
    return update.run();
}

/// Why this command's update of `repo`'s copy failed, when the copy is used as it is; null when it
/// was updated, wasn't tried, or there was no copy to use.
pub fn staleOf(net: net_mod.Net, repo: sourcetable.Repo) ?Stale {
    const copies = net.copies orelse return null;
    return staleFrom(copies.tried.get(repo.name) orelse return null);
}

/// Once per command, when `repo`'s copy is used as it is: a warning that its newest commits may be
/// missing, then the site's reason.
pub fn sayStale(events: Events, net: net_mod.Net, repo: sourcetable.Repo) void {
    const copies = net.copies orelse return;
    const tried = copies.tried.getPtr(repo.name) orelse return;
    const stale = staleFrom(tried.*) orelse return;
    if (tried.said) return;
    tried.said = true;
    if (stale.failure != null) {
        events.say(.warning, stale_words, .{ repo.site, titleOf(repo) });
    } else {
        events.say(.warning, stale_local_words, .{titleOf(repo)});
    }
    words.reason(events, stale.err, if (stale.failure) |*failure| failure else null);
}

/// The window's one line when `repo`'s copy is used as it is: `stale_words`, then the site's
/// reason; null when it isn't.
pub fn staleText(allocator: std.mem.Allocator, net: net_mod.Net, repo: sourcetable.Repo) !?[]const u8 {
    const stale = staleOf(net, repo) orelse return null;
    const said = try staleLine(allocator, stale, repo);
    const reason = (try words.reasonText(allocator, stale.err, if (stale.failure) |*failure| failure else null)) orelse return said;
    defer allocator.free(said);
    defer allocator.free(reason);
    return try std.fmt.allocPrint(allocator, "{s} {s}", .{ said, reason });
}

pub fn titleOf(repo: sourcetable.Repo) []const u8 {
    return if (repo.title.len != 0) repo.title else repo.name;
}

fn staleFrom(tried: net_mod.Copies.Tried) ?Stale {
    if (!tried.has_copy) return null;
    return .{ .err = tried.err orelse return null, .failure = tried.failure };
}

/// This command's one update of a copy.
const Update = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    net: net_mod.Net,
    copies: *net_mod.Copies,
    repo: sourcetable.Repo,
    url: []const u8,
    folder: []const u8,
    /// The copy as last found, before the lock and again after it.
    existing: ?Copy = null,
    looked: bool = false,
    /// `update.lock` is held: only then are `new.*` this update's own, and copy.zon its to write.
    locked: bool = false,

    fn run(self: *Update) !Copy {
        const refs = self.net.listRefs(self.allocator, self.io, self.url) catch |err| return self.giveUp(err);
        const heads = try branchesOf(self.allocator, refs);
        if (try self.followed(heads)) |copy| return copy;
        const cwd = std.Io.Dir.cwd();
        cwd.createDirPath(self.io, self.folder) catch |err| return self.giveUp(err);
        const lock_path = try self.path(lock_name, "");
        // Waits while another update holds it.
        var lock = cwd.createFile(self.io, lock_path, .{ .lock = .exclusive }) catch |err| return self.giveUp(err);
        defer lock.close(self.io);
        self.locked = true;
        // A stop asked while it waited.
        if (self.net.stopped) |asked| if (asked()) return self.giveUp(error.Interrupted);
        // Another update may have finished while this one waited.
        if (try self.followed(heads)) |copy| return copy;
        return self.fetch(heads) catch |err| return self.giveUp(err);
    }

    /// The copy with `heads`, when it has every one of their commits: copy.zon is rewritten
    /// when they differ from its own (a branch moved back, was deleted or is new), only under the
    /// lock, so it never names a pack a locked update has just replaced. Null otherwise.
    fn followed(self: *Update, heads: []const Branch) !?Copy {
        self.looked = true;
        self.existing = try open(self.allocator, self.io, self.folder);
        var copy = self.existing orelse return null;
        const found = (try readHeads(self.allocator, self.io, self.folder, copy.pack, heads)) orelse return null;
        if (!sameHeads(copy.heads, heads) and !self.locked) return null;
        if (!sameHeads(copy.heads, heads)) writeSaved(self.io, self.folder, copy.pack, heads) catch |err|
            self.note("copy of {s}: copy.zon couldn't be rewritten ({s})", .{ self.repo.name, @errorName(err) });
        copy.heads = found;
        try self.record(.{});
        self.note("copy of {s}: up to date ({d} branches)", .{ self.repo.name, found.len });
        return copy;
    }

    /// Fetches the whole history of `heads` into `new.pack`, indexes and checks it, then puts it
    /// in place of the old pack: renamed to its own name, named in copy.zon, the old one deleted.
    fn fetch(self: *Update, heads: []const Branch) !Copy {
        // A repo with no branches has nothing to fetch.
        if (heads.len == 0) return error.NotFound;
        const wants = try self.allocator.alloc([]const u8, heads.len);
        for (heads, wants) |head, *want| want.* = head.commit;
        const new_pack = try self.path(new_stem, ".pack");
        // A command or task says it and shows the download; a look or background check doesn't.
        const events = self.copies.events;
        if (events) |said| said.say(.info, fetch_words, .{titleOf(self.repo)});
        _ = try self.net.fetchPack(self.allocator, self.io, .{ .repo_url = self.url, .wants = wants, .path = new_pack, .events = events, .label = self.repo.name });
        const trailer = try indexNew(self.allocator, self.io, self.folder);
        const found = (try readHeads(self.allocator, self.io, self.folder, new_stem, heads)) orelse return error.PackDamaged;
        const pack = try std.fmt.allocPrint(self.allocator, "pack-{s}", .{&std.fmt.bytesToHex(trailer, .lower)});
        const cwd = std.Io.Dir.cwd();
        try cwd.rename(new_pack, cwd, try self.path(pack, ".pack"), self.io);
        try cwd.rename(try self.path(new_stem, ".idx"), cwd, try self.path(pack, ".idx"), self.io);
        // The one step that switches the copy over.
        try writeSaved(self.io, self.folder, pack, heads);
        // The pack it replaced stays until the next switch, for copies other commands still hold.
        removeOtherPacks(self.allocator, self.io, self.folder, pack, if (self.existing) |old| old.pack else pack);
        try self.record(.{});
        self.note("copy of {s}: {d} branches, fetched again", .{ self.repo.name, found.len });
        return .{ .allocator = self.allocator, .io = self.io, .folder = self.folder, .pack = pack, .heads = found, .stale = null };
    }

    /// The update failed with `err`: what was fetched goes, and the copy as it is is returned
    /// with `err`; with no copy, `err` is. A stop (or no memory) is returned as it is.
    fn giveUp(self: *Update, err: anyerror) !Copy {
        const cwd = std.Io.Dir.cwd();
        // Without the lock, new.* may be another update's, still arriving.
        if (self.locked) for ([_][]const u8{ ".pack", ".idx" }) |extension| {
            const file = self.path(new_stem, extension) catch continue;
            cwd.deleteFile(self.io, file) catch {};
        };
        switch (err) {
            error.OutOfMemory, error.Interrupted, error.Canceled => return err,
            else => {},
        }
        if (!self.looked) {
            self.looked = true;
            self.existing = try open(self.allocator, self.io, self.folder);
        }
        const failure: ?net_mod.Failure = if (self.net.lastFailure()) |seen| seen.* else null;
        try self.record(.{ .err = err, .failure = failure, .has_copy = self.existing != null });
        var copy = self.existing orelse {
            self.note("no copy of {s}, and it couldn't be made ({s})", .{ self.repo.name, @errorName(err) });
            return err;
        };
        self.note("copy of {s} couldn't be updated ({s}), so it's used as it is", .{ self.repo.name, @errorName(err) });
        copy.stale = .{ .err = err, .failure = failure };
        return copy;
    }

    fn record(self: *Update, tried: net_mod.Copies.Tried) !void {
        const copies = self.copies;
        const slot = try copies.tried.getOrPut(copies.allocator, self.repo.name);
        if (!slot.found_existing) slot.key_ptr.* = try copies.allocator.dupe(u8, self.repo.name);
        slot.value_ptr.* = tried;
    }

    /// `<folder>\<stem><extension>`.
    fn path(self: *Update, stem: []const u8, extension: []const u8) ![]const u8 {
        return filePath(self.allocator, self.folder, stem, extension);
    }

    fn note(self: *Update, comptime format: []const u8, args: anytype) void {
        if (self.net.notes) |events| events.note(format, args);
    }
};

fn filePath(allocator: std.mem.Allocator, folder: []const u8, stem: []const u8, extension: []const u8) ![]const u8 {
    const name = try std.mem.concat(allocator, u8, &.{ stem, extension });
    defer allocator.free(name);
    return std.fs.path.join(allocator, &.{ folder, name });
}

/// The branches among `refs` (`refs/heads/…`, without that), sorted by name; merge requests and
/// anything else left out.
fn branchesOf(allocator: std.mem.Allocator, refs: []const net_mod.GitRef) ![]Branch {
    var branches: std.ArrayList(Branch) = .empty;
    for (refs) |ref| {
        if (!std.mem.startsWith(u8, ref.name, "refs/heads/") or ref.name.len == "refs/heads/".len) continue;
        if (!isCommitId(ref.commit)) continue;
        try branches.append(allocator, .{ .name = ref.name["refs/heads/".len..], .commit = ref.commit });
    }
    std.mem.sort(Branch, branches.items, {}, byName);
    return branches.toOwnedSlice(allocator);
}

fn byName(_: void, x: Branch, y: Branch) bool {
    return std.mem.lessThan(u8, x.name, y.name);
}

fn sameHeads(heads: []const Head, branches: []const Branch) bool {
    if (heads.len != branches.len) return false;
    for (heads, branches) |head, branch| {
        if (!std.mem.eql(u8, head.name, branch.name) or !std.mem.eql(u8, head.commit, branch.commit)) return false;
    }
    return true;
}

fn isCommitId(text: []const u8) bool {
    if (text.len != 40) return false;
    for (text) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

/// The copy in `folder`, when copy.zon reads, its pack and index open, and every head in it is a
/// commit there; null otherwise (missing or damaged: no copy).
fn open(allocator: std.mem.Allocator, io: std.Io, folder: []const u8) !?Copy {
    const saved = (try load(allocator, io, folder)) orelse return null;
    const heads = (try readHeads(allocator, io, folder, saved.pack, saved.heads)) orelse return null;
    return .{ .allocator = allocator, .io = io, .folder = folder, .pack = saved.pack, .heads = heads, .stale = null };
}

/// copy.zon, with a pack name of the right form and heads sorted by name; null when it's missing,
/// doesn't read, or holds anything else.
fn load(allocator: std.mem.Allocator, io: std.Io, folder: []const u8) !?Saved {
    const file = try filePath(allocator, folder, saved_name, "");
    const text = std.Io.Dir.cwd().readFileAllocOptions(io, file, allocator, .limited(1024 * 1024), .of(u8), 0) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        else => return null,
    };
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const saved = std.zon.parse.fromSlice(Saved, .{
        .gpa = allocator,
        .arena = allocator,
        .source = text,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.ParseZon => return null,
    };
    if (saved.pack.len != "pack-".len + 40 or !std.mem.startsWith(u8, saved.pack, "pack-") or !isCommitId(saved.pack["pack-".len..])) return null;
    const heads = try allocator.dupe(Branch, saved.heads);
    for (heads) |head| if (head.name.len == 0 or !isCommitId(head.commit)) return null;
    std.mem.sort(Branch, heads, {}, byName);
    return .{ .pack = saved.pack, .heads = heads };
}

/// Each of `branches` with its commit's time, read from `<stem>.pack` and `<stem>.idx` in
/// `folder`; null when a file doesn't open or read, or a branch's commit isn't a commit there.
fn readHeads(allocator: std.mem.Allocator, io: std.Io, folder: []const u8, stem: []const u8, branches: []const Branch) !?[]Head {
    return readHeadsOf(allocator, io, folder, stem, branches) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => err,
        else => null,
    };
}

fn readHeadsOf(allocator: std.mem.Allocator, io: std.Io, folder: []const u8, stem: []const u8, branches: []const Branch) ![]Head {
    const cwd = std.Io.Dir.cwd();
    var pack_file = try cwd.openFile(io, try filePath(allocator, folder, stem, ".pack"), .{});
    defer pack_file.close(io);
    var index_file = try cwd.openFile(io, try filePath(allocator, folder, stem, ".idx"), .{});
    defer index_file.close(io);
    var pack_buffer: [4096]u8 = undefined;
    var pack_reader = pack_file.reader(io, &pack_buffer);
    var index_buffer: [4096]u8 = undefined;
    var index_reader = index_file.reader(io, &index_buffer);
    var repository: zig_git.Repository = undefined;
    try repository.init(allocator, .sha1, &pack_reader, &index_reader);
    defer repository.deinit();
    const heads = try allocator.alloc(Head, branches.len);
    for (branches, heads) |branch, *head| {
        try repository.odb.seekOid(try zig_git.Oid.parse(.sha1, branch.commit));
        // The object cache owns the data, until the next read: the time is read from it first.
        const object = try repository.odb.readObject();
        if (object.type != .commit) return error.NotACommit;
        const time = try committerTime(object.data);
        head.* = .{ .name = try allocator.dupe(u8, branch.name), .commit = try allocator.dupe(u8, branch.commit), .time = time };
    }
    return heads;
}

/// The committer time of a commit object's data: the number before the time zone on its
/// `committer` line.
fn committerTime(data: []const u8) !i64 {
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        // The headers end at the first empty line.
        if (line.len == 0) break;
        if (!std.mem.startsWith(u8, line, "committer ")) continue;
        const close = std.mem.lastIndexOfScalar(u8, line, '>') orelse return error.InvalidCommit;
        var fields = std.mem.tokenizeScalar(u8, line[close + 1 ..], ' ');
        return std.fmt.parseInt(i64, fields.next() orelse return error.InvalidCommit, 10) catch error.InvalidCommit;
    }
    return error.InvalidCommit;
}

/// Checks `new.pack` in `folder` against its own SHA-1 trailer, indexes it into `new.idx`, and
/// returns the trailer. A pack cut short or changed is `error.PackDamaged`.
fn indexNew(allocator: std.mem.Allocator, io: std.Io, folder: []const u8) ![20]u8 {
    const cwd = std.Io.Dir.cwd();
    var pack_file = try cwd.openFile(io, try filePath(allocator, folder, new_stem, ".pack"), .{});
    defer pack_file.close(io);
    const trailer = try checkedTrailer(io, pack_file);
    var index_file = try cwd.createFile(io, try filePath(allocator, folder, new_stem, ".idx"), .{ .read = true });
    defer index_file.close(io);
    var pack_buffer: [4096]u8 = undefined;
    var pack_reader = pack_file.reader(io, &pack_buffer);
    var index_buffer: [4096]u8 = undefined;
    var index_writer = index_file.writer(io, &index_buffer);
    zig_git.indexPack(allocator, .sha1, &pack_reader, &index_writer) catch |err| return damage(err, pack_reader.err, index_writer.err);
    return trailer;
}

/// The pack's last 20 bytes, once they are the SHA-1 of everything before them. (Zig's indexing
/// doesn't check it: the checksum it computes covers what it read ahead too.)
fn checkedTrailer(io: std.Io, file: std.Io.File) ![20]u8 {
    const Sha1 = std.crypto.hash.Sha1;
    const length = try file.length(io);
    // A header (12 bytes) and the trailer at least.
    if (length < 12 + Sha1.digest_length) return error.PackDamaged;
    const body = length - Sha1.digest_length;
    var sha: Sha1 = .init(.{});
    var buffer: [32 * 1024]u8 = undefined;
    var at: u64 = 0;
    while (at < body) {
        const want: usize = @intCast(@min(buffer.len, body - at));
        if (try file.readPositionalAll(io, buffer[0..want], at) != want) return error.PackDamaged;
        sha.update(buffer[0..want]);
        at += want;
    }
    var trailer: [Sha1.digest_length]u8 = undefined;
    if (try file.readPositionalAll(io, &trailer, body) != trailer.len) return error.PackDamaged;
    if (!std.mem.eql(u8, &sha.finalResult(), &trailer)) return error.PackDamaged;
    return trailer;
}

/// Zig's git code reports a failed read or write as `ReadFailed` or `WriteFailed`: the file's own
/// error when it has one. Data that doesn't decode, or ends early, is a damaged pack.
fn damage(err: anyerror, read: ?anyerror, written: ?anyerror) anyerror {
    return switch (err) {
        error.ReadFailed => read orelse error.PackDamaged,
        error.WriteFailed => written orelse err,
        error.EndOfStream => error.PackDamaged,
        else => if (git_pack.damaged(err)) error.PackDamaged else err,
    };
}

/// Writes copy.zon in `folder` at once (a new file put in place of the old one).
fn writeSaved(io: std.Io, folder: []const u8, pack: []const u8, heads: []const Branch) !void {
    var dir = try std.Io.Dir.cwd().openDir(io, folder, .{});
    defer dir.close(io);
    var atomic = try dir.createFileAtomic(io, saved_name, .{ .replace = true });
    defer atomic.deinit(io);
    var buffer: [4096]u8 = undefined;
    var writer = atomic.file.writer(io, &buffer);
    try std.zon.stringify.serialize(Saved{ .pack = pack, .heads = heads }, .{}, &writer.interface);
    try writer.interface.writeByte('\n');
    try writer.interface.flush();
    try swap.replace(io, &atomic);
}

/// Deletes every `pack-*.pack` and `pack-*.idx` in `folder` but `keep`'s and `previous`'s;
/// failures are left be.
fn removeOtherPacks(allocator: std.mem.Allocator, io: std.Io, folder: []const u8, keep: []const u8, previous: []const u8) void {
    var dir = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return;
    defer dir.close(io);
    // The names first: deleting while listing can skip some.
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file or !std.mem.startsWith(u8, entry.name, "pack-")) continue;
        const stem = if (std.mem.endsWith(u8, entry.name, ".pack")) entry.name[0 .. entry.name.len - ".pack".len] else if (std.mem.endsWith(u8, entry.name, ".idx")) entry.name[0 .. entry.name.len - ".idx".len] else continue;
        if (std.mem.eql(u8, stem, keep) or std.mem.eql(u8, stem, previous)) continue;
        const name = allocator.dupe(u8, entry.name) catch return;
        names.append(allocator, name) catch {
            allocator.free(name);
            return;
        };
    }
    for (names.items) |name| dir.deleteFile(io, name) catch {};
}

// ---------------------------------------------------------------------------------------------
// Reading the copy

/// A commit read from the copy. `time` is the committer's (Unix seconds); `message` is everything
/// after the headers, as stored.
pub const Commit = struct { id: []const u8, parents: []const []const u8, time: i64, message: []const u8 };

/// The copy's pack and index open for reading, for one read or a few in a row.
const Reading = struct {
    pack_file: std.Io.File,
    index_file: std.Io.File,
    pack_buffer: [4096]u8,
    index_buffer: [4096]u8,
    pack_reader: std.Io.File.Reader,
    index_reader: std.Io.File.Reader,
    repository: zig_git.Repository,
    io: std.Io,

    const Kind = enum { commit, tree, blob, other };
    /// An object's data belongs to the repository's cache until the next read.
    const Read = struct { kind: Kind, data: []const u8 };

    fn open(self: *Reading, copy: Copy) !void {
        self.io = copy.io;
        const files = try openPack(copy);
        self.pack_file = files.pack;
        errdefer self.pack_file.close(copy.io);
        self.index_file = files.index;
        errdefer self.index_file.close(copy.io);
        self.pack_reader = self.pack_file.reader(copy.io, &self.pack_buffer);
        self.index_reader = self.index_file.reader(copy.io, &self.index_buffer);
        self.repository.init(copy.allocator, .sha1, &self.pack_reader, &self.index_reader) catch |err|
            return damage(err, self.pack_reader.err orelse self.index_reader.err, null);
    }

    fn close(self: *Reading) void {
        self.repository.deinit();
        self.index_file.close(self.io);
        self.pack_file.close(self.io);
    }

    /// The object `hex` (40 hex characters); null when it isn't in the copy or isn't an id.
    fn read(self: *Reading, hex: []const u8) !?Read {
        if (!isCommitId(hex)) return null;
        const oid = try zig_git.Oid.parse(.sha1, hex);
        self.repository.odb.seekOid(oid) catch |err| switch (err) {
            error.ObjectNotFound => return null,
            else => return damage(err, self.pack_reader.err orelse self.index_reader.err, null),
        };
        const object = self.repository.odb.readObject() catch |err|
            return damage(err, self.pack_reader.err orelse self.index_reader.err, null);
        const kind: Kind = switch (object.type) {
            .commit => .commit,
            .tree => .tree,
            .blob => .blob,
            else => .other,
        };
        return .{ .kind = kind, .data = object.data };
    }

    /// A commit's whole data, copied; null when `hex` isn't a commit in the copy.
    fn commitData(self: *Reading, allocator: std.mem.Allocator, hex: []const u8) !?[]const u8 {
        const found = (try self.read(hex)) orelse return null;
        if (found.kind != .commit) return null;
        return try allocator.dupe(u8, found.data);
    }

    fn commit(self: *Reading, allocator: std.mem.Allocator, hex: []const u8) !?Commit {
        const data = (try self.commitData(allocator, hex)) orelse return null;
        return try parseCommit(allocator, hex, data);
    }
};

const PackFiles = struct { pack: std.Io.File, index: std.Io.File };

/// The copy's pack and index, open. When they are gone (two updates since this `Copy` was taken),
/// the pack copy.zon names now, once.
fn openPack(copy: Copy) !PackFiles {
    return openPackNamed(copy, copy.pack) catch |err| {
        if (err != error.FileNotFound) return err;
        const saved = (try load(copy.allocator, copy.io, copy.folder)) orelse return err;
        if (std.mem.eql(u8, saved.pack, copy.pack)) return err;
        return openPackNamed(copy, saved.pack);
    };
}

fn openPackNamed(copy: Copy, pack: []const u8) !PackFiles {
    const cwd = std.Io.Dir.cwd();
    const pack_file = try cwd.openFile(copy.io, try filePath(copy.allocator, copy.folder, pack, ".pack"), .{});
    errdefer pack_file.close(copy.io);
    const index_file = try cwd.openFile(copy.io, try filePath(copy.allocator, copy.folder, pack, ".idx"), .{});
    return .{ .pack = pack_file, .index = index_file };
}

fn parseCommit(allocator: std.mem.Allocator, id: []const u8, data: []const u8) !Commit {
    var parents: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) break;
        if (!std.mem.startsWith(u8, line, "parent ")) continue;
        if (!isCommitId(line["parent ".len..])) return error.InvalidCommit;
        try parents.append(allocator, try allocator.dupe(u8, line["parent ".len..]));
    }
    const gap = std.mem.indexOf(u8, data, "\n\n");
    return .{
        .id = try allocator.dupe(u8, id),
        .parents = try parents.toOwnedSlice(allocator),
        .time = try committerTime(data),
        .message = if (gap) |at| try allocator.dupe(u8, data[at + 2 ..]) else "",
    };
}

/// What `matchPrefix` found among the ids.
pub const Match = union(enum) { none, one: usize, many };

/// Which of `sorted_ids` start with the hex `prefix` (any length, lower case): none, one (its
/// place) or many.
pub fn matchPrefix(sorted_ids: []const [20]u8, prefix: []const u8) Match {
    const range = prefixRange(sorted_ids, prefix);
    if (range.end == range.start) return .none;
    if (range.end - range.start == 1) return .{ .one = range.start };
    return .many;
}

const Range = struct { start: usize, end: usize };

/// The places among `sorted_ids` whose hex starts with `prefix`.
fn prefixRange(sorted_ids: []const [20]u8, prefix: []const u8) Range {
    var low: usize = 0;
    var high: usize = sorted_ids.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (comparePrefix(sorted_ids[mid], prefix) == .lt) low = mid + 1 else high = mid;
    }
    const start = low;
    high = sorted_ids.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (comparePrefix(sorted_ids[mid], prefix) == .gt) high = mid else low = mid + 1;
    }
    return .{ .start = start, .end = low };
}

/// How the start of `id`'s hex (as long as `prefix`) orders against `prefix`.
fn comparePrefix(id: [20]u8, prefix: []const u8) std.math.Order {
    const hex = std.fmt.bytesToHex(id, .lower);
    return std.mem.order(u8, hex[0..@min(prefix.len, hex.len)], prefix);
}

fn isLowerHex(text: []const u8) bool {
    for (text) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

/// An entry of a tree object: its mode and the id it names.
const TreeEntry = struct { folder: bool, file: bool, id: [20]u8 };

/// `name` in the tree object's `data` (entries are `<mode> <name>\0<20-byte id>`).
fn treeEntry(data: []const u8, name: []const u8) ?TreeEntry {
    var at: usize = 0;
    while (at < data.len) {
        const space = std.mem.indexOfScalarPos(u8, data, at, ' ') orelse return null;
        const end = std.mem.indexOfScalarPos(u8, data, space + 1, 0) orelse return null;
        if (end + 1 + 20 > data.len) return null;
        if (std.mem.eql(u8, data[space + 1 .. end], name)) {
            const mode = data[at..space];
            return .{
                .folder = std.mem.eql(u8, mode, "40000"),
                .file = std.mem.eql(u8, mode, "100644") or std.mem.eql(u8, mode, "100755"),
                .id = data[end + 1 ..][0..20].*,
            };
        }
        at = end + 1 + 20;
    }
    return null;
}

/// A commit with this full id (40 hex) is in the copy.
fn hasCommit(self: Copy, id: []const u8) !bool {
    if (!isCommitId(id)) return false;
    var reading: Reading = undefined;
    try reading.open(self);
    defer reading.close();
    const found = (try reading.read(id)) orelse return false;
    return found.kind == .commit;
}

/// The commit `id` (40 hex); null when the copy has no such commit.
fn readCommit(self: Copy, id: []const u8) !?Commit {
    if (!isCommitId(id)) return null;
    var reading: Reading = undefined;
    try reading.open(self);
    defer reading.close();
    return reading.commit(self.allocator, id);
}

/// The one commit whose id starts with `prefix` (7 to 40 lower-case hex characters), as 40 hex;
/// null when there is none or more than one, or it names a tree or a file.
fn resolvePrefix(self: Copy, prefix: []const u8) !?[]const u8 {
    if (prefix.len < 7 or prefix.len > 40 or !isLowerHex(prefix)) return null;
    const ids = try sortedIds(self);
    const range = prefixRange(ids, prefix);
    if (range.end == range.start) return null;
    var reading: Reading = undefined;
    try reading.open(self);
    defer reading.close();
    var found: ?[]const u8 = null;
    for (ids[range.start..range.end]) |raw| {
        const hex = std.fmt.bytesToHex(raw, .lower);
        const object = (try reading.read(&hex)) orelse continue;
        if (object.kind != .commit) continue;
        if (found != null) return null;
        found = try self.allocator.dupe(u8, &hex);
    }
    return found;
}

/// Every object id of the copy, in the index's (sorted) order.
fn sortedIds(self: Copy) ![]const [20]u8 {
    const header_size = 8 + 256 * 4;
    const files = try openPack(self);
    files.pack.close(self.io);
    const file = files.index;
    defer file.close(self.io);
    var header: [header_size]u8 = undefined;
    if (try file.readPositionalAll(self.io, &header, 0) != header.len) return error.PackDamaged;
    // Version 2: the signature, the version, then 256 running counts.
    if (!std.mem.eql(u8, header[0..8], "\xFFtOc\x00\x00\x00\x02")) return error.PackDamaged;
    const count = std.mem.readInt(u32, header[header_size - 4 ..][0..4], .big);
    const bytes = try self.allocator.alloc(u8, @as(usize, count) * 20);
    if (try file.readPositionalAll(self.io, bytes, header_size) != bytes.len) return error.PackDamaged;
    return std.mem.bytesAsSlice([20]u8, bytes);
}

/// Page `page` (from 1) of `branch`'s commits, newest first as git log lists them: from the
/// branch's head, always the queued commit with the latest committer time (the first queued among
/// equals), each once. Empty for an unknown branch or past the end.
fn readLog(self: Copy, branch: []const u8, page: usize, page_size: usize) ![]const Commit {
    if (page == 0 or page_size == 0) return &.{};
    const head = for (self.heads) |head| {
        if (std.mem.eql(u8, head.name, branch)) break head;
    } else return &.{};
    const start = std.math.mul(usize, page - 1, page_size) catch return &.{};
    const stop = std.math.add(usize, start, page_size) catch std.math.maxInt(usize);
    var reading: Reading = undefined;
    try reading.open(self);
    defer reading.close();
    var queue: std.ArrayList(Commit) = .empty;
    defer queue.deinit(self.allocator);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(self.allocator);
    var out: std.ArrayList(Commit) = .empty;
    const first = (try reading.commit(self.allocator, head.commit)) orelse return &.{};
    try seen.put(self.allocator, first.id, {});
    try queue.append(self.allocator, first);
    // Only as far as the page needs.
    while (queue.items.len != 0 and out.items.len < stop) {
        var best: usize = 0;
        for (queue.items, 0..) |queued, i| {
            if (queued.time > queue.items[best].time) best = i;
        }
        const next = queue.orderedRemove(best);
        try out.append(self.allocator, next);
        for (next.parents) |parent| {
            if (seen.contains(parent)) continue;
            const found = (try reading.commit(self.allocator, parent)) orelse continue;
            try seen.put(self.allocator, found.id, {});
            try queue.append(self.allocator, found);
        }
    }
    if (start >= out.items.len) return &.{};
    return out.items[start..@min(stop, out.items.len)];
}

/// The file at `path` (parts split on `/` and `\`) in commit `commit_id`, copied out; null when a
/// part is missing or the last isn't a file. `error.NotInCopy` when the commit isn't in the copy.
fn readFile(self: Copy, commit_id: []const u8, path: []const u8) !?[]u8 {
    var reading: Reading = undefined;
    try reading.open(self);
    defer reading.close();
    const data = (try reading.commitData(self.allocator, commit_id)) orelse return error.NotInCopy;
    if (!std.mem.startsWith(u8, data, "tree ") or data.len < 45 or !isCommitId(data[5..45])) return error.NotInCopy;
    var current: [40]u8 = data[5..45].*;
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    while (parts.next()) |part| {
        const tree = (try reading.read(&current)) orelse return null;
        if (tree.kind != .tree) return null;
        const entry = treeEntry(tree.data, part) orelse return null;
        // The tree's data is the cache's, valid until the next read: its id is copied out already.
        current = std.fmt.bytesToHex(entry.id, .lower);
        if (parts.peek() != null) {
            if (!entry.folder) return null;
            continue;
        }
        if (!entry.file) return null;
        const blob = (try reading.read(&current)) orelse return null;
        if (blob.kind != .blob) return null;
        return try self.allocator.dupe(u8, blob.data);
    }
    return null;
}

/// Checks commit `commit_id` out into the folder `dest` (made when it isn't there), from the copy
/// itself: the copy isn't changed and `dest` gets no `.git` folder. `error.NotInCopy` when the
/// commit isn't in the copy; a file that couldn't be written is `error.SourceFileNotWritten`.
fn checkoutCommit(self: Copy, commit_id: []const u8, dest: []const u8, unwritten: ?*[]const u8) !void {
    if (!try hasCommit(self, commit_id)) return error.NotInCopy;
    try std.Io.Dir.cwd().createDirPath(self.io, dest);
    const pack_path = try filePath(self.allocator, self.folder, self.pack, ".pack");
    const index_path = try filePath(self.allocator, self.folder, self.pack, ".idx");
    try git_pack.checkoutFrom(self.allocator, self.io, pack_path, index_path, dest, commit_id, unwritten);
}

// ---------------------------------------------------------------------------------------------
// Tests

const testing = @import("testing.zig");
const Recorder = @import("events.zig").Recorder;
const zift = @import("zift");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

const test_url = "https://gitlab.com/a/b.git";
const test_repo: sourcetable.Repo = .{ .host = .gitlab, .site = "gitlab.com", .path = "a/b", .name = "b", .title = "B" };

const pretend_main_time: i64 = 1_790_000_300;

/// Three commits on `main`, one on `dev`, and a merge request's commit on neither.
const base_commits = [_]testing.PretendCommit{
    .{ .time = 1_790_000_100, .message = "First", .files = &.{.{ .path = "a.txt", .data = "one" }} },
    .{ .parents = &.{0}, .time = 1_790_000_200, .message = "Second", .files = &.{.{ .path = "a.txt", .data = "two" }} },
    .{ .parents = &.{1}, .time = pretend_main_time, .message = "Third", .files = &.{.{ .path = "a.txt", .data = "three" }} },
    .{ .parents = &.{1}, .time = 1_790_000_250, .message = "On dev", .files = &.{.{ .path = "dev.txt", .data = "dev" }} },
    .{ .parents = &.{0}, .time = 1_790_000_150, .message = "A merge request", .files = &.{.{ .path = "mr.txt", .data = "mr" }} },
};
const base_refs = [_]testing.PretendRef{
    .{ .name = "refs/heads/main", .commit = 2 },
    .{ .name = "refs/heads/dev", .commit = 3 },
    .{ .name = "refs/merge-requests/1/head", .commit = 4 },
};

/// The same repo once `main` has a fourth commit (`ids[3]`).
const moved_commits = [_]testing.PretendCommit{
    base_commits[0],
    base_commits[1],
    base_commits[2],
    .{ .parents = &.{2}, .time = 1_790_000_400, .message = "Fourth", .files = &.{.{ .path = "a.txt", .data = "four" }} },
    .{ .parents = &.{1}, .time = 1_790_000_250, .message = "On dev", .files = &.{.{ .path = "dev.txt", .data = "dev" }} },
    .{ .parents = &.{0}, .time = 1_790_000_150, .message = "A merge request", .files = &.{.{ .path = "mr.txt", .data = "mr" }} },
};
const moved_refs = [_]testing.PretendRef{
    .{ .name = "refs/heads/main", .commit = 3 },
    .{ .name = "refs/heads/dev", .commit = 4 },
    .{ .name = "refs/merge-requests/1/head", .commit = 5 },
};

/// Once more: `main` has a fifth commit (`ids[6]`).
const third_commits = moved_commits ++ [_]testing.PretendCommit{
    .{ .parents = &.{3}, .time = 1_790_000_500, .message = "Fifth", .files = &.{.{ .path = "a.txt", .data = "five" }} },
};
const third_refs = [_]testing.PretendRef{
    .{ .name = "refs/heads/main", .commit = 6 },
    .{ .name = "refs/heads/dev", .commit = 4 },
    .{ .name = "refs/merge-requests/1/head", .commit = 5 },
};

/// A ZZZPSTools folder in a temporary folder, with a fake network serving the pretend repo.
const Bench = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    root: []const u8,
    fake: net_mod.Fake,
    recorder: Recorder,

    fn init(self: *Bench) !void {
        self.arena = .init(std.testing.allocator);
        const a = self.arena.allocator();
        self.tmp = std.testing.tmpDir(.{});
        self.root = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &self.tmp.sub_path });
        self.fake = .{ .allocator = a };
        self.recorder = .init(a, &.{});
        self.fake.copies = try testing.copiesAt(a, self.root);
    }

    fn deinit(self: *Bench) void {
        self.tmp.cleanup();
        self.arena.deinit();
    }

    /// The fake network, its notes going to the recorder.
    fn net(self: *Bench) net_mod.Net {
        var network = self.fake.net();
        network.notes = self.recorder.events();
        return network;
    }

    /// As a new command starts: nothing tried yet.
    fn newCommand(self: *Bench) !void {
        self.fake.copies = try testing.copiesAt(self.arena.allocator(), self.root);
    }

    fn look(self: *Bench) !Copy {
        return get(self.arena.allocator(), std.testing.io, self.net(), test_repo, test_url);
    }

    fn serve(self: *Bench, commits: []const testing.PretendCommit, refs: []const testing.PretendRef) !testing.PretendRepo {
        const served = try testing.pretendRepo(self.arena.allocator(), commits, refs);
        try testing.putPretendRepo(&self.fake, test_url, served);
        return served;
    }

    /// How many files in `mirrors\b` start with `prefix` and end with `suffix`.
    fn countFiles(self: *Bench, prefix: []const u8, suffix: []const u8) !usize {
        const io = std.testing.io;
        var dir = try self.tmp.dir.openDir(io, "mirrors/b", .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        var n: usize = 0;
        while (try it.next(io)) |entry| {
            if (std.mem.startsWith(u8, entry.name, prefix) and std.mem.endsWith(u8, entry.name, suffix)) n += 1;
        }
        return n;
    }
};

fn headNamed(copy: Copy, name: []const u8) Head {
    for (copy.heads) |head| if (std.mem.eql(u8, head.name, name)) return head;
    std.debug.panic("no head named {s}", .{name});
}

test "a first look makes the copy with one ls-refs and one fetch, and the next only asks for the heads" {
    const io = std.testing.io;
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const served = try b.serve(&base_commits, &base_refs);
    const copy = try b.look();
    try expectEqual(@as(usize, 2), copy.heads.len);
    try expectEqualStrings("dev", copy.heads[0].name);
    try expectEqualStrings("main", copy.heads[1].name);
    try expectEqualStrings(&served.ids[2], copy.heads[1].commit);
    try expectEqual(pretend_main_time, copy.heads[1].time);
    try expectEqual(base_commits[3].time, copy.heads[0].time);
    try expectEqual(@as(usize, 1), b.fake.ref_lists);
    try expectEqual(@as(usize, 1), b.fake.pack_fetches);
    try expect(copy.stale == null);
    try expect(std.mem.startsWith(u8, copy.pack, "pack-") and copy.pack.len == 45);
    _ = try b.tmp.dir.statFile(io, "mirrors/b/copy.zon", .{});
    try expect(b.recorder.noted("copy of b: 2 branches, fetched again"));
    // Same command: nothing asked. New command, nothing moved: one ls-refs, no fetch.
    _ = try b.look();
    try expectEqual(@as(usize, 1), b.fake.ref_lists);
    try b.newCommand();
    const again = try b.look();
    try expectEqual(@as(usize, 2), b.fake.ref_lists);
    try expectEqual(@as(usize, 1), b.fake.pack_fetches);
    try expectEqualStrings(copy.pack, again.pack);
    try expect(b.recorder.noted("copy of b: up to date (2 branches)"));
}

test "merge-request refs are neither branches nor fetched" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const served = try b.serve(&base_commits, &base_refs);
    const copy = try b.look();
    for (copy.heads) |head| try expect(std.mem.indexOf(u8, head.name, "merge-requests") == null);
    try expectEqual(@as(usize, 2), b.fake.last_wants.len);
    for (b.fake.last_wants) |want| try expect(!std.mem.eql(u8, want, &served.ids[4]));
}

test "a branch that moved is fetched again whole, and the pack it replaced is kept for now" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    _ = try b.serve(&base_commits, &base_refs);
    const first = try b.look();
    const moved = try b.serve(&moved_commits, &moved_refs);
    try b.newCommand();
    const copy = try b.look();
    try expectEqual(@as(usize, 2), b.fake.pack_fetches);
    try expectEqualStrings(&moved.ids[3], headNamed(copy, "main").commit);
    try expectEqual(moved_commits[3].time, headNamed(copy, "main").time);
    try expect(copy.stale == null);
    try expect(!std.mem.eql(u8, first.pack, copy.pack));
    // Two pack-*.pack and pack-*.idx are in mirrors/b: the new one and the one it replaced.
    try expectEqual(@as(usize, 2), try b.countFiles("pack-", ".pack"));
    try expectEqual(@as(usize, 2), try b.countFiles("pack-", ".idx"));
    try expectEqual(@as(usize, 1), try b.countFiles(copy.pack, ".pack"));
    try expectEqual(@as(usize, 1), try b.countFiles(first.pack, ".pack"));
}

test "heads that moved back, were deleted or are new at a commit the copy has follow without a fetch" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const served = try b.serve(&base_commits, &base_refs);
    _ = try b.look();
    // Refs now: main at ids[1] (back), dev gone, new "fix" at ids[0].
    const refs_now = [_]net_mod.GitRef{
        .{ .name = "refs/heads/main", .commit = &served.ids[1] },
        .{ .name = "refs/heads/fix", .commit = &served.ids[0] },
    };
    try b.fake.putGitRepo(test_url, &refs_now, served.pack);
    try b.newCommand();
    const copy = try b.look();
    try expectEqual(@as(usize, 1), b.fake.pack_fetches);
    try expectEqual(@as(usize, 2), copy.heads.len);
    try expectEqualStrings("fix", copy.heads[0].name);
    try expectEqualStrings(&served.ids[0], copy.heads[0].commit);
    try expectEqualStrings("main", copy.heads[1].name);
    try expectEqualStrings(&served.ids[1], copy.heads[1].commit);
    try expectEqual(base_commits[1].time, copy.heads[1].time);
    try expect(copy.stale == null);
    // The same heads come back from copy.zon in the next command, with gitlab.com refusing.
    try b.newCommand();
    try b.fake.failWith("https://gitlab.com/", .{ .status = 429 }, 100);
    const kept = try b.look();
    try expect(kept.stale != null);
    try expectEqual(@as(usize, 2), kept.heads.len);
    try expectEqualStrings("fix", kept.heads[0].name);
    try expectEqualStrings(&served.ids[0], kept.heads[0].commit);
    try expectEqualStrings(&served.ids[1], kept.heads[1].commit);
}

test "a copy that can't be updated is used as it is, and said once" {
    const a = std.testing.allocator;
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    _ = try b.serve(&base_commits, &base_refs);
    _ = try b.look();
    try b.newCommand();
    // gitlab.com answers 429 to git.
    try b.fake.failWith("https://gitlab.com/", .{ .status = 429 }, 100);
    const copy = try b.look();
    try expectEqual(@as(usize, 2), copy.heads.len);
    try expectEqual(error.RateLimited, copy.stale.?.err);
    try expectEqual(error.RateLimited, staleOf(b.net(), test_repo).?.err);
    sayStale(b.recorder.events(), b.net(), test_repo);
    sayStale(b.recorder.events(), b.net(), test_repo);
    try expectEqual(@as(usize, 1), std.mem.count(u8, b.recorder.log.written(), "warning: Can't reach gitlab.com to update ZZZPSTools' copy of B, so its newest commits may be missing.\n"));
    try expect(b.recorder.saw("warning: gitlab.com is limiting downloads from this connection."));
    const text = (try staleText(a, b.net(), test_repo)).?;
    defer a.free(text);
    try expect(std.mem.startsWith(u8, text, "Can't reach gitlab.com to update ZZZPSTools' copy of B, so its newest commits may be missing. gitlab.com is limiting"));
    try expect(b.recorder.noted("copy of b couldn't be updated (RateLimited), so it's used as it is"));
}

test "with no copy and gitlab.com refusing, the error is returned, and gitlab.com is asked once per command" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    _ = try b.serve(&base_commits, &base_refs);
    try b.fake.failWith("https://gitlab.com/", .{ .status = 429 }, 100);
    try expectError(error.RateLimited, b.look());
    const asked = b.fake.requests;
    try expectError(error.RateLimited, b.look());
    try expectEqual(asked, b.fake.requests);
    try expect(staleOf(b.net(), test_repo) == null); // nothing to use as it is
    try expect((try staleText(std.testing.allocator, b.net(), test_repo)) == null);
    try expect(b.recorder.noted("no copy of b, and it couldn't be made (RateLimited)"));
}

test "a damaged or cut-short pack leaves the copy as it was" {
    const io = std.testing.io;
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const a = b.arena.allocator();
    const served = try b.serve(&base_commits, &base_refs);
    const first = try b.look();
    // The repo moves on; the new pack is served cut in half, or with one byte changed.
    const moved = try testing.pretendRepo(a, &moved_commits, &moved_refs);
    const changed = try a.dupe(u8, moved.pack);
    changed[changed.len - 30] ^= 0xff;
    for ([_][]const u8{ moved.pack[0 .. moved.pack.len / 2], changed }, 2..) |bytes, fetches| {
        try b.fake.putGitRepo(test_url, moved.refs, bytes);
        try b.newCommand();
        const copy = try b.look();
        try expectEqual(fetches, b.fake.pack_fetches);
        try expectEqual(error.PackDamaged, copy.stale.?.err);
        try expectEqualStrings(&served.ids[2], headNamed(copy, "main").commit);
        try expectEqualStrings(first.pack, copy.pack);
        // mirrors/b has no new.pack or new.idx, and copy.zon names the old pack.
        try expectError(error.FileNotFound, b.tmp.dir.statFile(io, "mirrors/b/new.pack", .{}));
        try expectError(error.FileNotFound, b.tmp.dir.statFile(io, "mirrors/b/new.idx", .{}));
        const saved = try b.tmp.dir.readFileAlloc(io, "mirrors/b/copy.zon", a, .limited(64 * 1024));
        try expect(std.mem.indexOf(u8, saved, first.pack) != null);
        try expectEqual(@as(usize, 1), try b.countFiles("pack-", ".pack"));
    }
}

test "a deleted copy or a damaged copy.zon is fetched again whole" {
    const io = std.testing.io;
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    _ = try b.serve(&base_commits, &base_refs);
    _ = try b.look();
    try b.tmp.dir.writeFile(io, .{ .sub_path = "mirrors/b/copy.zon", .data = "garbage" });
    try b.newCommand();
    const copy = try b.look();
    try expectEqual(@as(usize, 2), b.fake.pack_fetches);
    try expectEqual(@as(usize, 2), copy.heads.len);
    try expect(copy.stale == null);
    try expectEqual(@as(usize, 1), try b.countFiles("pack-", ".pack"));

    // The folder deleted; a new command, offline: the error, gitlab.com asked once, no folder made.
    try b.tmp.dir.deleteTree(io, "mirrors");
    try b.newCommand();
    try b.fake.failWith("https://gitlab.com/", .{ .err = error.ConnectionRefused }, 100);
    try expectError(error.CantConnect, b.look());
    const asked = b.fake.requests;
    try expectError(error.CantConnect, b.look());
    try expectEqual(asked, b.fake.requests);
    try expectError(error.FileNotFound, b.tmp.dir.openDir(io, "mirrors/b", .{}));
}

test "an update that waits for another finds the copy ready and fetches nothing" {
    const io = std.testing.io;
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const a = b.arena.allocator();
    _ = try b.serve(&base_commits, &base_refs);
    // A ready copy, made in a second ZZZPSTools folder first.
    var other = std.testing.tmpDir(.{});
    defer other.cleanup();
    b.fake.copies = try testing.copiesAt(a, try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &other.sub_path }));
    const ready = try b.look();
    try expectEqual(@as(usize, 1), b.fake.pack_fetches);
    const ready_pack = try std.fmt.allocPrint(a, "mirrors/b/{s}.pack", .{ready.pack});
    const ready_idx = try std.fmt.allocPrint(a, "mirrors/b/{s}.idx", .{ready.pack});

    // Another update holds the lock in this folder.
    try b.newCommand();
    try b.tmp.dir.createDirPath(io, "mirrors/b");
    var lock = try b.tmp.dir.createFile(io, "mirrors/b/update.lock", .{ .lock = .exclusive });
    var locked = true;
    defer if (locked) lock.close(io);
    // The waiting update gets memory of its own: the test goes on meanwhile.
    var side = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer side.deinit();
    var waiting = try io.concurrent(get, .{ side.allocator(), io, b.fake.net(), test_repo, test_url });
    // It lists the refs, finds no copy, then waits for the lock.
    var tries: usize = 0;
    while (@atomicLoad(usize, &b.fake.ref_lists, .acquire) < 2 and tries < 500) : (tries += 1) try io.sleep(.fromMilliseconds(10), .awake);
    try io.sleep(.fromMilliseconds(200), .awake);
    // The other update finishes: its pack and index, then copy.zon, then the lock let go.
    for ([_][]const u8{ ready_pack, ready_idx, "mirrors/b/copy.zon" }) |name| try other.dir.copyFile(name, b.tmp.dir, name, io, .{});
    lock.close(io);
    locked = false;
    const copy = try waiting.await(io);
    try expectEqual(@as(usize, 1), b.fake.pack_fetches);
    try expectEqual(@as(usize, 2), b.fake.ref_lists);
    try expectEqual(@as(usize, 2), copy.heads.len);
    try expectEqualStrings(ready.pack, copy.pack);
    try expect(copy.stale == null);
}

test "an update that fails before taking the lock leaves another update's new.pack alone" {
    const io = std.testing.io;
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    _ = try b.serve(&base_commits, &base_refs);
    // Another update holds the lock and is fetching into new.pack.
    try b.tmp.dir.createDirPath(io, "mirrors/b");
    var lock = try b.tmp.dir.createFile(io, "mirrors/b/update.lock", .{ .lock = .exclusive });
    defer lock.close(io);
    try b.tmp.dir.writeFile(io, .{ .sub_path = "mirrors/b/new.pack", .data = "arriving" });
    try b.fake.failWith("https://gitlab.com/", .{ .status = 429 }, 100);
    try expectError(error.RateLimited, b.look());
    const left = try b.tmp.dir.readFileAlloc(io, "mirrors/b/new.pack", b.arena.allocator(), .limited(1024));
    try expectEqualStrings("arriving", left);
}

test "a copy taken before two updates still reads: the pack it replaced is kept, then copy.zon is followed" {
    const io = std.testing.io;
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const served = try b.serve(&base_commits, &base_refs);
    const first = try b.look();
    // Another command switches to a new pack: the first copy's pack is the one kept.
    _ = try b.serve(&moved_commits, &moved_refs);
    try b.newCommand();
    const second = try b.look();
    try expectEqual(@as(usize, 2), b.fake.pack_fetches);
    try expectEqual(@as(usize, 2), try b.countFiles("pack-", ".pack"));
    try expectEqual(@as(usize, 2), try b.countFiles("pack-", ".idx"));
    try expectEqualStrings("three", (try first.file(&served.ids[2], "a.txt")).?);
    try expectEqualStrings(&served.ids[2], (try first.log("main", 1, 20))[0].id);
    // A third: the first copy's pack goes, the second's is kept.
    _ = try b.serve(&third_commits, &third_refs);
    try b.newCommand();
    _ = try b.look();
    try expectEqual(@as(usize, 3), b.fake.pack_fetches);
    try expectEqual(@as(usize, 2), try b.countFiles("pack-", ".pack"));
    try expectEqual(@as(usize, 1), try b.countFiles(second.pack, ".pack"));
    const gone = try std.fmt.allocPrint(b.arena.allocator(), "mirrors/b/{s}.pack", .{first.pack});
    try expectError(error.FileNotFound, b.tmp.dir.statFile(io, gone, .{}));
    // The first copy's reads now open the pack copy.zon names, which has its commits too.
    try expectEqualStrings("three", (try first.file(&served.ids[2], "a.txt")).?);
    try expectEqualStrings(&served.ids[2], (try first.log("main", 1, 20))[0].id);
    try expect(try first.has(&served.ids[0]));
    try expectEqualStrings(&served.ids[2], (try first.resolve(served.ids[2][0..10])).?);
}

test "a look with no copy folder is an error, not a crash" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    _ = try b.serve(&base_commits, &base_refs);
    var network = b.fake.net();
    network.copies = null;
    try expectError(error.NoCopyFolder, get(b.arena.allocator(), std.testing.io, network, test_repo, test_url));
    try expectEqual(@as(usize, 0), b.fake.requests);
}

test "a command's fetch of the copy says so and shows its progress; a look's says nothing" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    _ = try b.serve(&base_commits, &base_refs);
    // A look or a background check: no events.
    _ = try b.look();
    try expectEqual(@as(usize, 1), b.fake.pack_fetches);
    try expect(!b.recorder.saw("Downloading"));
    try expectEqual(@as(usize, 0), b.recorder.progress_calls);
    // A command, once the repo has moved on.
    _ = try b.serve(&moved_commits, &moved_refs);
    try b.newCommand();
    b.fake.copies.?.events = b.recorder.events();
    _ = try b.look();
    try expectEqual(@as(usize, 2), b.fake.pack_fetches);
    try expect(b.recorder.saw("info: Downloading ZZZPSTools' copy of B..."));
    try expect(b.recorder.progress_calls > 0);
    // A command with nothing to fetch says nothing.
    var quiet: Recorder = .init(b.arena.allocator(), &.{});
    try b.newCommand();
    b.fake.copies.?.events = quiet.events();
    _ = try b.look();
    try expectEqual(@as(usize, 2), b.fake.pack_fetches);
    try expect(!quiet.saw("Downloading"));
}

test "a stop during a command's fetch of the copy ends it, and the old copy stays as it was" {
    const io = std.testing.io;
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const a = b.arena.allocator();
    const served = try b.serve(&base_commits, &base_refs);
    const first = try b.look();
    _ = try b.serve(&moved_commits, &moved_refs);
    try b.newCommand();
    b.fake.copies.?.events = b.recorder.events();
    // The pack arrives slowly; Stop is pressed once some of it has.
    b.fake.pack_ms = 30_000;
    b.recorder.stop_after_bytes = 1;
    defer zift.clearStop();
    var network = b.net();
    network.stopped = zift.stopRequested;
    const before = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    try expectError(error.Interrupted, get(a, io, network, test_repo, test_url));
    try expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() - before < 5000);
    // Not a failed update: nothing recorded, so nothing is said about a stale copy.
    try expect(staleOf(network, test_repo) == null);
    try expect(b.fake.copies.?.tried.get(test_repo.name) == null);
    try expectError(error.FileNotFound, b.tmp.dir.statFile(io, "mirrors/b/new.pack", .{}));
    try expectError(error.FileNotFound, b.tmp.dir.statFile(io, "mirrors/b/new.idx", .{}));
    zift.clearStop();
    const folder = try folderOf(a, b.root, test_repo);
    const kept = (try open(a, io, folder)).?;
    try expectEqualStrings(first.pack, kept.pack);
    try expectEqualStrings(&served.ids[2], headNamed(kept, "main").commit);
}

test "a stop ends a copy fetch even while its data keeps coming" {
    const io = std.testing.io;
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    _ = try b.serve(&base_commits, &base_refs);
    var network = b.net();
    network.packFn = Steady.pack;
    network.stopped = zift.stopRequested;
    network.stall_ms = 2000;
    defer zift.clearStop();
    var fetching = try io.concurrent(get, .{ b.arena.allocator(), io, network, test_repo, test_url });
    try io.sleep(.fromMilliseconds(200), .awake);
    const before = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    zift.requestStop();
    try expectError(error.Interrupted, fetching.await(io));
    // Within the watcher's step (500 ms at a 2 s limit), long before the data would end.
    try expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() - before < 2000);
    try expectError(error.FileNotFound, b.tmp.dir.statFile(io, "mirrors/b/new.pack", .{}));
}

/// A pack fetch whose data keeps coming for 20 s, beating its pulse every 20 ms.
const Steady = struct {
    fn pack(_: ?*anyopaque, _: std.mem.Allocator, io: std.Io, fetch: net_mod.PackFetch, _: *net_mod.Outcome) anyerror!u64 {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = fetch.path, .data = "PACK" });
        var waited: usize = 0;
        while (waited < 1000) : (waited += 1) {
            if (fetch.pulse) |pulse| pulse.beat(io);
            try io.sleep(.fromMilliseconds(20), .awake);
        }
        return 4;
    }
};

test "a copy damaged on disk is PackDamaged on a read, and the next command fetches it again whole" {
    const io = std.testing.io;
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const served = try b.serve(&base_commits, &base_refs);
    const copy = try b.look();
    try expectEqualStrings("three", (try copy.file(&served.ids[2], "a.txt")).?);
    // Bytes inside main's a.txt ("three") change on disk; the heads still read.
    try damageObject(&b, copy, "three");
    try expectError(error.PackDamaged, copy.file(&served.ids[2], "a.txt"));
    try expectError(error.FileNotFound, b.tmp.dir.statFile(io, "mirrors/b/copy.zon", .{}));
    // The same command has no copy left to use.
    try expectError(error.PackDamaged, b.look());
    try expectEqual(@as(usize, 1), b.fake.pack_fetches);
    // A new command fetches it whole again, and the read works.
    try b.newCommand();
    const again = try b.look();
    try expectEqual(@as(usize, 2), b.fake.pack_fetches);
    try expect(again.stale == null);
    try expectEqualStrings("three", (try again.file(&served.ids[2], "a.txt")).?);
}

/// Changes the bytes just after the object header of the blob holding `data` in `copy`'s pack,
/// where its compressed data starts.
fn damageObject(b: *Bench, copy: Copy, data: []const u8) !void {
    const io = std.testing.io;
    const a = b.arena.allocator();
    var sha: std.crypto.hash.Sha1 = .init(.{});
    var header_buffer: [32]u8 = undefined;
    sha.update(try std.fmt.bufPrint(&header_buffer, "blob {d}\x00", .{data.len}));
    sha.update(data);
    const id = sha.finalResult();
    const ids = try sortedIds(copy);
    const at = for (ids, 0..) |each, i| {
        if (std.mem.eql(u8, &each, &id)) break i;
    } else return error.TestUnexpectedResult;
    const index = try std.fs.path.join(a, &.{ "mirrors", "b", try std.mem.concat(a, u8, &.{ copy.pack, ".idx" }) });
    const index_bytes = try b.tmp.dir.readFileAlloc(io, index, a, .limited(1024 * 1024));
    const offsets = 8 + 256 * 4 + ids.len * 20 + ids.len * 4;
    const offset = std.mem.readInt(u32, index_bytes[offsets + at * 4 ..][0..4], .big);
    const pack = try std.fs.path.join(a, &.{ "mirrors", "b", try std.mem.concat(a, u8, &.{ copy.pack, ".pack" }) });
    const pack_bytes = try b.tmp.dir.readFileAlloc(io, pack, a, .limited(1024 * 1024));
    // A blob this small has a one-byte header.
    for (pack_bytes[offset + 1 ..][0..4]) |*byte| byte.* ^= 0xff;
    try b.tmp.dir.writeFile(io, .{ .sub_path = pack, .data = pack_bytes });
}

test "the copy's folder is mirrors and the repo's name below the ZZZPSTools folder" {
    const a = std.testing.allocator;
    const folder = try folderOf(a, "C:\\ZZZPSTools", sourcetable.kaysanrooms);
    defer a.free(folder);
    try expectEqualStrings("C:\\ZZZPSTools\\mirrors\\kaysanrooms", folder);
    try expectEqualStrings("Kaysanrooms", sourcetable.kaysanrooms.title);
}

// ---------------------------------------------------------------------------------------------
// Reading the copy

/// Branch `long`: 45 commits in a line (ids 0..44), each with its own `a.txt` and a folder three
/// deep. Branch `merge`: a merge (49) of a main line (45, 46) and a side branch (47, 48) whose
/// last commit is dated later than the main line's.
fn readingCommits(a: std.mem.Allocator) ![]const testing.PretendCommit {
    const commits = try a.alloc(testing.PretendCommit, 50);
    for (commits[0..45], 0..) |*commit, i| {
        const files = try a.alloc(net_mod.RepoFile, 2);
        files[0] = .{ .path = "a.txt", .data = try std.fmt.allocPrint(a, "a{d}", .{i}) };
        files[1] = .{ .path = "a/b/c/d.txt", .data = "deep" };
        const parents = try a.alloc(usize, if (i == 0) 0 else 1);
        if (i > 0) parents[0] = i - 1;
        commit.* = .{ .parents = parents, .time = 1_790_001_000 + @as(i64, @intCast(i)) * 10, .message = try std.fmt.allocPrint(a, "Commit {d}\n", .{i}), .files = files };
    }
    const base: i64 = 1_790_002_000;
    commits[45] = .{ .time = base, .message = "Main root\n", .files = &.{.{ .path = "m.txt", .data = "m0" }} };
    commits[46] = .{ .parents = &.{45}, .time = base + 300, .message = "Main\n", .files = &.{.{ .path = "m.txt", .data = "m1" }} };
    commits[47] = .{ .parents = &.{45}, .time = base + 150, .message = "Side\n", .files = &.{.{ .path = "s.txt", .data = "s1" }} };
    commits[48] = .{ .parents = &.{47}, .time = base + 350, .message = "Side again\n", .files = &.{.{ .path = "s.txt", .data = "s2" }} };
    commits[49] = .{ .parents = &.{ 46, 48 }, .time = base + 400, .message = "Merge branch 'side'\n", .files = &.{.{ .path = "m.txt", .data = "m1" }} };
    return commits;
}

const reading_refs = [_]testing.PretendRef{
    .{ .name = "refs/heads/long", .commit = 44 },
    .{ .name = "refs/heads/merge", .commit = 49 },
};

const Reads = struct {
    served: testing.PretendRepo,
    copy: Copy,

    fn init(b: *Bench) !Reads {
        const served = try b.serve(try readingCommits(b.arena.allocator()), &reading_refs);
        return .{ .served = served, .copy = try b.look() };
    }
};

test "a branch's commits come newest first by committer date, 20 a page" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const r = try Reads.init(&b);
    const ids = r.served.ids;
    const first = try r.copy.log("long", 1, 20);
    try expectEqual(@as(usize, 20), first.len);
    try expectEqualStrings(&ids[44], first[0].id);
    try expectEqualStrings(&ids[25], first[19].id);
    try expectEqualStrings("Commit 44\n", first[0].message);
    try expectEqualStrings(&ids[24], (try r.copy.log("long", 2, 20))[0].id);
    try expectEqual(@as(usize, 5), (try r.copy.log("long", 3, 20)).len);
    try expectEqual(@as(usize, 0), (try r.copy.log("long", 4, 20)).len);
    try expectEqual(@as(usize, 0), (try r.copy.log("nope", 1, 20)).len);
    try expectEqual(@as(usize, 0), (try r.copy.log("long", 0, 20)).len);
    // The merge's side commits come among the main line's by date, and the root, reachable
    // through both parents, once: merge, side again (latest), main, side, root.
    const merged = try r.copy.log("merge", 1, 20);
    try expectEqual(@as(usize, 5), merged.len);
    for ([_]usize{ 49, 48, 46, 47, 45 }, merged) |want, got| try expectEqualStrings(&ids[want], got.id);
}

test "a short id of 7 or more characters names one commit; an ambiguous one, a tree's or a file's names none" { // Review Focus 5
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const r = try Reads.init(&b);
    const ids = r.served.ids;
    try expectEqualStrings(&ids[3], (try r.copy.resolve(ids[3][0..7])).?);
    try expectEqualStrings(&ids[3], (try r.copy.resolve(&ids[3])).?);
    const tree_id = try treeIdOf(r.copy, &ids[1]);
    const blob_id = testing.objectIdHex("blob", "deep");
    try expect(try r.copy.resolve(tree_id[0..10]) == null);
    try expect(try r.copy.resolve(&tree_id) == null);
    try expect(try r.copy.resolve(blob_id[0..10]) == null);
    try expect(try r.copy.resolve("0000000") == null);
    try expect(try r.copy.resolve("abc123") == null); // under 7 characters
    try expect(try r.copy.resolve("") == null);
    // Upper case and non-hex are no id.
    var upper: [10]u8 = undefined;
    _ = std.ascii.upperString(&upper, ids[3][0..10]);
    if (!std.mem.eql(u8, &upper, ids[3][0..10])) try expect(try r.copy.resolve(&upper) == null);
    try expect(try r.copy.resolve("zzzzzzzz") == null);

    // Ambiguity, on a made-up sorted table: ids starting ab cd ef 01 and ab cd ef 02.
    var table: [3][20]u8 = undefined;
    for (&table, [_]u8{ 0x00, 0x01, 0x02 }) |*id, last| {
        @memset(id, 0);
        id[0] = 0xab;
        id[1] = 0xcd;
        id[2] = 0xef;
        id[3] = last;
    }
    table[0][0] = 0xaa;
    try expect(matchPrefix(&table, "abcdef0") == .many);
    try expectEqual(Match{ .one = 2 }, matchPrefix(&table, "abcdef02"));
    try expectEqual(Match{ .one = 0 }, matchPrefix(&table, "aa"));
    try expect(matchPrefix(&table, "abcdef03") == .none);
    try expect(matchPrefix(&table, "ab") == .many);
    try expect(matchPrefix(&table, "abcde") == .many); // odd length: half a byte
    try expectEqual(Match{ .one = 2 }, matchPrefix(&table, "abcdef020"));
    try expect(matchPrefix(&table, "ABCDEF02") == .none);
    try expect(matchPrefix(&.{}, "abcdef0") == .none);
}

test "a file at a commit is read through its folders; a missing one is null; an unknown commit is NotInCopy" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const r = try Reads.init(&b);
    const ids = r.served.ids;
    try expectEqualStrings("deep", (try r.copy.file(&ids[1], "a/b/c/d.txt")).?);
    try expectEqualStrings("deep", (try r.copy.file(&ids[1], "a\\b\\c\\d.txt")).?);
    try expectEqualStrings("a1", (try r.copy.file(&ids[1], "a.txt")).?);
    try expect(try r.copy.file(&ids[1], "a/b/nope.txt") == null);
    try expect(try r.copy.file(&ids[1], "a/x/c/d.txt") == null);
    try expect(try r.copy.file(&ids[1], "a.txt/more") == null);
    try expect(try r.copy.file(&ids[1], "a/b") == null); // a folder isn't a file
    try expect(try r.copy.file(&ids[1], "") == null);
    try expectError(error.NotInCopy, r.copy.file("1111111111111111111111111111111111111111", "a.txt"));
    try expectError(error.NotInCopy, r.copy.file("not an id", "a.txt"));
    try expect(try r.copy.has(&ids[1]));
    try expect(!(try r.copy.has("1111111111111111111111111111111111111111")));
    const tree_id = try treeIdOf(r.copy, &ids[1]);
    try expect(!(try r.copy.has(&tree_id)));
    try expectError(error.NotInCopy, r.copy.file(&tree_id, "a.txt"));
}

test "a commit is checked out from the copy with all its files" {
    const io = std.testing.io;
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const a = b.arena.allocator();
    const r = try Reads.init(&b);
    const ids = r.served.ids;
    const dest = try std.fs.path.join(a, &.{ b.root, "out" });
    try r.copy.checkout(&ids[1], dest, null);
    try expectEqualStrings("a1", try b.tmp.dir.readFileAlloc(io, "out/a.txt", a, .limited(64)));
    try expectEqualStrings("deep", try b.tmp.dir.readFileAlloc(io, "out/a/b/c/d.txt", a, .limited(64)));
    // Exactly commit 1's files, and no .git folder.
    var dir = try b.tmp.dir.openDir(io, "out", .{ .iterate = true });
    defer dir.close(io);
    var names: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        try expect(std.mem.eql(u8, entry.name, "a.txt") or std.mem.eql(u8, entry.name, "a"));
        names += 1;
    }
    try expectEqual(@as(usize, 2), names);
    // The copy is unchanged: still readable, and no new files in it.
    try expect(try r.copy.has(&ids[1]));
    try expectEqual(@as(usize, 1), try b.countFiles("pack-", ".pack"));
    try expectEqual(@as(usize, 1), try b.countFiles("pack-", ".idx"));
    // A commit the copy lacks is not checked out.
    try expectError(error.NotInCopy, r.copy.checkout("1111111111111111111111111111111111111111", try std.fs.path.join(a, &.{ b.root, "none" }), null));
}

test "a commit's message, parents and time are read from the copy" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const r = try Reads.init(&b);
    const ids = r.served.ids;
    const merge = (try r.copy.commit(&ids[49])).?;
    try expectEqualStrings(&ids[49], merge.id);
    try expectEqual(@as(usize, 2), merge.parents.len);
    try expectEqualStrings(&ids[46], merge.parents[0]);
    try expectEqualStrings(&ids[48], merge.parents[1]);
    try expectEqual(@as(i64, 1_790_002_400), merge.time);
    try expectEqualStrings("Merge branch 'side'\n", merge.message);
    const root = (try r.copy.commit(&ids[0])).?;
    try expectEqual(@as(usize, 0), root.parents.len);
    try expect(try r.copy.commit("1111111111111111111111111111111111111111") == null);
    try expect(try r.copy.commit("short") == null);
}

/// The root tree's id (40 hex) of commit `id`.
fn treeIdOf(copy: Copy, id: []const u8) ![40]u8 {
    var reading: Reading = undefined;
    try reading.open(copy);
    defer reading.close();
    const commit_data = (try reading.commitData(copy.allocator, id)) orelse return error.NotInCopy;
    return commit_data[5..45].*;
}

test "a real Kaysanrooms copy is made from gitlab.com and lists both branches (only with ZZZPSTOOLS_KAYSAN_NET)" {
    // Git only: one ls-refs and one whole-history fetch of gitlab.com's repo, into a temporary folder.
    // Nothing is downloaded from gitlab.com's web pages, and nothing that's read is run.
    if (!(std.testing.environ.containsUnempty(std.testing.allocator, "ZZZPSTOOLS_KAYSAN_NET") catch false)) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    var http: net_mod.Http = .init(std.testing.allocator, io);
    defer http.deinit();
    var environ = try std.testing.environ.createMap(a);
    http.client.initDefaultProxies(a, &environ) catch {};
    var network = http.net();
    network.copies = try @import("testing.zig").copiesAt(a, root);

    const copy = try get(a, io, network, sourcetable.kaysanrooms, "https://gitlab.com/na-group9403544/kaysanrooms.git");
    try expect(copy.stale == null);
    // Heads include kaysanroomswithparse and main; none names merge-requests.
    _ = headNamed(copy, "kaysanroomswithparse");
    const main = headNamed(copy, "main");
    for (copy.heads) |head| try expect(std.mem.indexOf(u8, head.name, "merge-requests") == null);
    // The log, read page by page, holds at least 100 commits.
    var seen: usize = 0;
    var page: usize = 1;
    while (seen < 100) : (page += 1) {
        const got = try copy.log("kaysanroomswithparse", page, 20);
        if (got.len == 0) break;
        seen += got.len;
    }
    try expect(seen >= 100);
    // A head that has moved is fine: only older commits are asserted.
    try expectEqualStrings("d812d44ac8ec00cdf5c91954eab7f364e758f1a7", (try copy.resolve("d812d44")).?);
    try expect(std.mem.indexOf(u8, (try copy.file(main.commit, "server/build.zig")).?, "dispatch-config") != null);
    // The pack is between 1 MiB and 100 MiB.
    var folder = try std.Io.Dir.cwd().openDir(io, copy.folder, .{});
    defer folder.close(io);
    const pack_file = try std.fmt.allocPrint(a, "{s}.pack", .{copy.pack});
    const size = (try folder.statFile(io, pack_file, .{})).size;
    std.debug.print("real copy: {d} heads, {d} bytes of pack, {d} commits read\n", .{ copy.heads.len, size, seen });
    try expect(size > 1024 * 1024 and size < 100 * 1024 * 1024);
}

test "a local failure doesn't blame the site" {
    const a = std.testing.allocator;
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    _ = try b.serve(&base_commits, &base_refs);
    _ = try b.look();
    try b.newCommand();
    try b.fake.failWith("https://gitlab.com/", .{ .status = 429 }, 100);
    _ = try b.look();
    // The same update failing here, not on the network.
    const tried = b.net().copies.?.tried.getPtr(test_repo.name).?;
    tried.err = error.AccessDenied;
    tried.failure = null;
    sayStale(b.recorder.events(), b.net(), test_repo);
    sayStale(b.recorder.events(), b.net(), test_repo);
    try expectEqual(@as(usize, 1), std.mem.count(u8, b.recorder.log.written(), "warning: Can't update ZZZPSTools' copy of B, so its newest commits may be missing.\n"));
    try expect(std.mem.indexOf(u8, b.recorder.log.written(), "Can't reach") == null);
    const text = (try staleText(a, b.net(), test_repo)).?;
    defer a.free(text);
    try expect(std.mem.startsWith(u8, text, "Can't update ZZZPSTools' copy of B, so its newest commits may be missing."));
    try expect(std.mem.indexOf(u8, text, "Can't reach") == null);
}
