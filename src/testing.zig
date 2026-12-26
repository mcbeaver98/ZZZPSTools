//! Test fixtures: a pretend set of source repos and downloads, and pretend game folders.
//! Only tests import this file. No real usernames or saves are used anywhere.

const items = @import("items.zig");
const std = @import("std");
const zift = @import("zift");
const catalog = @import("catalog.zig");
const commits = @import("commits.zig");
const hosts = @import("hosts.zig");
const net = @import("net.zig");
const builder = @import("builder.zig");
const sourcetable = @import("sourcetable.zig");
const win = @import("win.zig");
const liveaudio = @import("liveaudio.zig");
const log = @import("log.zig");
const nanoka_site = @import("nanoka.zig");
const gachabase_site = @import("gachabase.zig");
const gameinfo = @import("gameinfo.zig");
const System = @import("system.zig").System;
const Job = @import("system.zig").Job;

pub const battlestats_commit = "1111111111111111111111111111111111111111";
pub const remielle_commit = "2222222222222222222222222222222222222222";
pub const prod_commit = "3333333333333333333333333333333333333333";
pub const patch_commit = "4444444444444444444444444444444444444444";
pub const patch_prod_commit = "5555555555555555555555555555555555555555";

pub const build_zon = ".{ .name = .remielle, .version = \"0.1.1\", .minimum_zig_version = \"0.16.0\", .paths = .{\"\"} }";
const prod_config = ".{ .listen_address = \"127.0.0.1:12401\", .versions = .{ .@\"OSPRODWin3.2.0\" = .{ .servers = .{\"remielle\"} } } }";

fn putFile(allocator: std.mem.Allocator, fake: *net.Fake, repo: hosts.Repo, commit: []const u8, file: []const u8, body: []const u8) !void {
    try fake.put(try hosts.fileUrl(allocator, repo, commit, file), body);
}

/// Both patch repos: analytics-patch carries thaumiel's history, so the pretend patches are in
/// each, and a test for one source means the same with either.
pub const patch_repos = [_]hosts.Repo{ hosts.thaumiel, hosts.analytics_patch };

/// A patch commit's files, for client `version` and game program `exe`, in both patch repos.
fn putPatch(allocator: std.mem.Allocator, fake: *net.Fake, commit: []const u8, version: []const u8, exe: []const u8) !void {
    for (patch_repos) |repo| try putPatchIn(allocator, fake, repo, commit, version, exe);
}

fn putPatchIn(allocator: std.mem.Allocator, fake: *net.Fake, repo: hosts.Repo, commit: []const u8, version: []const u8, exe: []const u8) !void {
    try putFile(allocator, fake, repo, commit, "README.md", try std.fmt.allocPrint(allocator, "# {s}\n#### Currently supported client version: `{s}`\n", .{ repo.name, version }));
    try putFile(allocator, fake, repo, commit, "src/launcher.zig", try std.fmt.allocPrint(allocator, "const exe_name = \"{s}\";\n", .{exe}));
    try putFile(allocator, fake, repo, commit, "build.zig.zon", build_zon);
}

/// Branch lists and files for battle-stats `0.1.x`, upstream `0.1.x` and `prod`, and the
/// patch's `master` and `prod`, plus branches the catalog must leave out.
pub fn addRemote(allocator: std.mem.Allocator, fake: *net.Fake) !void {
    try fake.put(try hosts.branchesUrl(allocator, hosts.battlestats),
        \\[{"name":"0.1.x","commit":{"id":"1111111111111111111111111111111111111111"}},
        \\ {"name":"main","commit":{"id":"6666666666666666666666666666666666666666"}}]
    );
    try fake.put(try hosts.branchesUrl(allocator, hosts.remielle),
        \\[{"name":"master","commit":{"id":"7777777777777777777777777777777777777777","timestamp":"2026-09-28T22:15:17+03:00"}},
        \\ {"name":"0.1.x","commit":{"id":"2222222222222222222222222222222222222222","timestamp":"2026-09-25T18:44:16+02:00"}},
        \\ {"name":"prod","commit":{"id":"3333333333333333333333333333333333333333","timestamp":"2026-09-23T14:58:37+02:00"}}]
    );
    for (patch_repos) |repo| try fake.put(try hosts.branchesUrl(allocator, repo),
        \\[{"name":"master","commit":{"id":"4444444444444444444444444444444444444444","timestamp":"2026-09-28T22:15:17+03:00"}},
        \\ {"name":"prod","commit":{"id":"5555555555555555555555555555555555555555","timestamp":"2026-09-20T10:00:00+02:00"}}]
    );
    for ([_]struct { hosts.Repo, []const u8, []const u8 }{
        .{ hosts.battlestats, battlestats_commit, catalog.sample_config },
        .{ hosts.remielle, remielle_commit, catalog.sample_config },
        .{ hosts.remielle, prod_commit, prod_config },
    }) |server| {
        try putFile(allocator, fake, server[0], server[1], "dpsv/config.zon", server[2]);
        try putFile(allocator, fake, server[0], server[1], "build.zig.zon", build_zon);
    }
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ patch_commit, "CNBetaWin3.3.4", "ZenlessZoneZeroBeta.exe" },
        .{ patch_prod_commit, "OSPRODWin3.2.0", "ZenlessZoneZero.exe" },
    }) |patch| try putPatch(allocator, fake, patch[0], patch[1], patch[2]);
}

fn zipBytes(allocator: std.mem.Allocator, io: std.Io, folder: []const u8, name: []const u8, files: []const zift.testing.File) ![]u8 {
    const path = try std.fs.path.join(allocator, &.{ folder, name });
    try zift.testing.writeZip(allocator, io, path, files);
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024));
}

/// Zig 0.16.0's `index.json` entry and download, and a git repository of every source commit.
/// `scratch` is a folder the Zig download is built in.
pub fn addDownloads(allocator: std.mem.Allocator, io: std.Io, fake: *net.Fake, scratch: []const u8) !void {
    const zig_zip = try zipBytes(allocator, io, scratch, "zig.zip", &.{
        .{ .path = "zig-x86_64-windows-0.16.0/zig.exe", .data = "pretend zig" },
        .{ .path = "zig-x86_64-windows-0.16.0/lib/std/std.zig", .data = "// std" },
    });
    var digest: [net.Sha256.digest_length]u8 = undefined;
    net.Sha256.hash(zig_zip, &digest, .{});
    const zig_url = "https://ziglang.org/download/0.16.0/zig-x86_64-windows-0.16.0.zip";
    try fake.put(zig_url, zig_zip);
    try fake.put("https://ziglang.org/download/index.json", try std.fmt.allocPrint(allocator,
        \\{{"master":{{"version":"0.18.0-dev.4+5a23bf4b2"}},
        \\ "0.16.0":{{"version":"0.16.0","x86_64-windows":{{"tarball":"{s}","shasum":"{s}","size":"{d}"}}}}}}
    , .{ zig_url, &std.fmt.bytesToHex(digest, .lower), zig_zip.len }));

    for ([_]struct { hosts.Repo, []const u8 }{
        .{ hosts.battlestats, battlestats_commit },
        .{ hosts.remielle, remielle_commit },
        .{ hosts.remielle, prod_commit },
    }) |source| try addRepo(allocator, fake, source[0], source[1]);
    for (patch_repos) |repo| {
        try addRepo(allocator, fake, repo, patch_commit);
        try addRepo(allocator, fake, repo, patch_prod_commit);
    }
}

pub const node_version = "v26.15.1";

/// The pretend Node.js zip's usual files, under its one top folder.
pub const node_files = [_]zift.testing.File{
    .{ .path = "node-" ++ node_version ++ "-win-x64/node.exe", .data = "pretend node" },
    .{ .path = "node-" ++ node_version ++ "-win-x64/LICENSE", .data = "pretend licence" },
    .{ .path = "node-" ++ node_version ++ "-win-x64/README.md", .data = "pretend readme" },
    .{ .path = "node-" ++ node_version ++ "-win-x64/node_modules/npm/package.json", .data = "{}" },
};

/// nodejs.org: its version list, with `node_version` as the newest long-term one, and that
/// version's zip of `files` with the checksum list naming it. `scratch` is a folder the zip
/// is built in.
pub fn addNode(allocator: std.mem.Allocator, io: std.Io, fake: *net.Fake, scratch: []const u8, files: []const zift.testing.File) !void {
    const zip = try zipBytes(allocator, io, scratch, "node.zip", files);
    var digest: [net.Sha256.digest_length]u8 = undefined;
    net.Sha256.hash(zip, &digest, .{});
    const name = "node-" ++ node_version ++ "-win-x64.zip";
    const dist = "https://nodejs.org/dist/" ++ node_version ++ "/";
    try fake.put("https://nodejs.org/dist/index.json", "[{\"version\":\"v27.0.0\",\"files\":[\"win-x64-zip\"],\"lts\":false}," ++
        "{\"version\":\"" ++ node_version ++ "\",\"files\":[\"win-x64-zip\"],\"lts\":\"Lithium\"}]");
    try fake.put(dist ++ name, zip);
    // The `.7z` of the same build has a line of its own, with another digest.
    const archive = "1111111111111111111111111111111111111111111111111111111111111111  node-" ++ node_version ++ "-win-x64.7z\n";
    try fake.put(dist ++ "SHASUMS256.txt", try std.fmt.allocPrint(allocator, "{s}{s}  {s}\n", .{ archive, &std.fmt.bytesToHex(digest, .lower), name }));
}

/// What every pretend source holds.
const source_files = [_]net.RepoFile{
    .{ .path = "build.zig", .data = "// build" },
    .{ .path = "build.zig.zon", .data = build_zon },
    .{ .path = "gamesv/config.zon", .data = ".{ .base_player_uid = 666 }" },
};

/// `repo` at `commit`, as git fetches it.
pub fn addRepo(allocator: std.mem.Allocator, fake: *net.Fake, repo: hosts.Repo, commit: []const u8) !void {
    try fake.putRepo(try hosts.gitUrl(allocator, repo), commit, &source_files);
}

/// What the repos show once battle-stats `0.1.x` has moved on to commit `server_at` and the
/// patch's `master` to commit `patch_at`, both for client `version` (the same one as before,
/// or a newer one). Their files and repositories are added too.
pub fn addNewerBattlestats(allocator: std.mem.Allocator, fake: *net.Fake, server_at: []const u8, patch_at: []const u8, version: []const u8) !void {
    try fake.put(try hosts.branchesUrl(allocator, hosts.battlestats), try std.fmt.allocPrint(allocator,
        \\[{{"name":"0.1.x","commit":{{"id":"{s}"}}}}]
    , .{server_at}));
    for (patch_repos) |repo| try fake.put(try hosts.branchesUrl(allocator, repo), try std.fmt.allocPrint(allocator,
        \\[{{"name":"master","commit":{{"id":"{s}","timestamp":"2026-10-07T10:00:00+02:00"}}}},
        \\ {{"name":"prod","commit":{{"id":"{s}","timestamp":"2026-09-20T10:00:00+02:00"}}}}]
    , .{ patch_at, patch_prod_commit }));
    const config = try std.fmt.allocPrint(allocator, ".{{ .listen_address = \"127.0.0.1:12401\", .versions = .{{ .@\"{s}\" = .{{ .servers = .{{\"remielle\"}} }} }} }}", .{version});
    try putFile(allocator, fake, hosts.battlestats, server_at, "dpsv/config.zon", config);
    try putFile(allocator, fake, hosts.battlestats, server_at, "build.zig.zon", build_zon);
    try putPatch(allocator, fake, patch_at, version, "ZenlessZoneZeroBeta.exe");
    try addRepo(allocator, fake, hosts.battlestats, server_at);
    for (patch_repos) |repo| try addRepo(allocator, fake, repo, patch_at);
}

/// A git pack of one pretend commit, for checking the git code without the internet.
pub const PretendPack = struct { bytes: []u8, commit: [40]u8 };

/// A pack (git's version 2) of a commit holding `build.zig` and `src/launcher.zig`, each object
/// stored without compression.
pub fn pretendPack(allocator: std.mem.Allocator) !PretendPack {
    const build = "// build";
    const launcher = "const exe_name = \"ZenlessZoneZeroBeta.exe\";\n";
    const build_id = objectId("blob", build);
    const launcher_id = objectId("blob", launcher);
    const src_tree = try std.mem.concat(allocator, u8, &.{ "100644 launcher.zig\x00", &launcher_id });
    const src_id = objectId("tree", src_tree);
    const root_tree = try std.mem.concat(allocator, u8, &.{ "100644 build.zig\x00", &build_id, "40000 src\x00", &src_id });
    const commit = try std.fmt.allocPrint(allocator, "tree {s}\nauthor Pretend <pretend@example.test> 0 +0000\ncommitter Pretend <pretend@example.test> 0 +0000\n\nPretend commit\n", .{&std.fmt.bytesToHex(objectId("tree", root_tree), .lower)});
    var out: std.Io.Writer.Allocating = .init(allocator);
    try out.writer.writeAll("PACK");
    try out.writer.writeInt(u32, 2, .big);
    try out.writer.writeInt(u32, 5, .big);
    for ([_]struct { u3, []const u8 }{ .{ 1, commit }, .{ 2, root_tree }, .{ 2, src_tree }, .{ 3, build }, .{ 3, launcher } }) |object|
        try writePackObject(&out.writer, object[0], object[1]);
    var trailer: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
    std.crypto.hash.Sha1.hash(out.written(), &trailer, .{});
    try out.writer.writeAll(&trailer);
    return .{ .bytes = try out.toOwnedSlice(), .commit = std.fmt.bytesToHex(objectId("commit", commit), .lower) };
}

/// A git object's id: the SHA-1 of `<kind> <length>\0` and the data.
fn objectId(kind: []const u8, data: []const u8) [std.crypto.hash.Sha1.digest_length]u8 {
    var sha: std.crypto.hash.Sha1 = .init(.{});
    var header: [32]u8 = undefined;
    sha.update(std.fmt.bufPrint(&header, "{s} {d}\x00", .{ kind, data.len }) catch unreachable);
    sha.update(data);
    return sha.finalResult();
}

/// One pack entry: the type (commit 1, tree 2, blob 3) and length, then the data as zlib with
/// one stored block.
fn writePackObject(w: *std.Io.Writer, kind: u3, data: []const u8) !void {
    var rest = data.len >> 4;
    var byte: u8 = (@as(u8, kind) << 4) | @as(u8, @intCast(data.len & 0x0f));
    while (rest != 0) : (rest >>= 7) {
        try w.writeByte(byte | 0x80);
        byte = @intCast(rest & 0x7f);
    }
    try w.writeByte(byte);
    try w.writeAll(&.{ 0x78, 0x01, 0x01 });
    try w.writeInt(u16, @intCast(data.len), .little);
    try w.writeInt(u16, ~@as(u16, @intCast(data.len)), .little);
    try w.writeAll(data);
    try w.writeInt(u32, std.hash.Adler32.hash(data), .big);
}

/// A git object's id as 40 lowercase hex characters.
pub fn objectIdHex(kind: []const u8, data: []const u8) [40]u8 {
    return std.fmt.bytesToHex(objectId(kind, data), .lower);
}

/// One commit of a pretend repository: `files` is the whole snapshot, `parents` index earlier commits.
pub const PretendCommit = struct { parents: []const usize = &.{}, time: i64, message: []const u8, files: []const net.RepoFile };

pub const PretendRef = struct { name: []const u8, commit: usize };

/// A pretend repository: each commit's id, the refs (naming those ids) and one pack of everything.
pub const PretendRepo = struct { ids: []const [40]u8, refs: []const net.GitRef, pack: []u8 };

const PackObject = struct { kind: u3, data: []const u8 };

const PackBuilder = struct {
    allocator: std.mem.Allocator,
    objects: std.ArrayList(PackObject) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,

    /// Adds the object once and returns its id.
    fn add(self: *PackBuilder, kind: u3, name: []const u8, data: []const u8) ![40]u8 {
        const id = objectIdHex(name, data);
        const key = try self.allocator.dupe(u8, &id);
        const slot = try self.seen.getOrPut(self.allocator, key);
        if (!slot.found_existing) try self.objects.append(self.allocator, .{ .kind = kind, .data = data });
        return id;
    }

    /// The tree of `files` below `prefix` (which ends in `/` or is empty).
    fn tree(self: *PackBuilder, files: []const net.RepoFile, prefix: []const u8) ![40]u8 {
        const Entry = struct { name: []const u8, folder: bool, id: [20]u8 };
        var entries: std.ArrayList(Entry) = .empty;
        for (files) |file| {
            if (!std.mem.startsWith(u8, file.path, prefix)) continue;
            const rest = file.path[prefix.len..];
            if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
                const name = rest[0..slash];
                var done = false;
                for (entries.items) |entry| done = done or (entry.folder and std.mem.eql(u8, entry.name, name));
                if (done) continue;
                const sub = try std.fmt.allocPrint(self.allocator, "{s}{s}/", .{ prefix, name });
                const hex = try self.tree(files, sub);
                var raw: [20]u8 = undefined;
                _ = try std.fmt.hexToBytes(&raw, &hex);
                try entries.append(self.allocator, .{ .name = name, .folder = true, .id = raw });
            } else {
                const hex = try self.add(3, "blob", file.data);
                var raw: [20]u8 = undefined;
                _ = try std.fmt.hexToBytes(&raw, &hex);
                try entries.append(self.allocator, .{ .name = rest, .folder = false, .id = raw });
            }
        }
        // Git sorts by name, a folder as if its name ended in `/`.
        std.mem.sort(Entry, entries.items, {}, struct {
            fn less(_: void, x: Entry, y: Entry) bool {
                var xs: [256]u8 = undefined;
                var ys: [256]u8 = undefined;
                const xk = std.fmt.bufPrint(&xs, "{s}{s}", .{ x.name, if (x.folder) "/" else "" }) catch unreachable;
                const yk = std.fmt.bufPrint(&ys, "{s}{s}", .{ y.name, if (y.folder) "/" else "" }) catch unreachable;
                return std.mem.lessThan(u8, xk, yk);
            }
        }.less);
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        for (entries.items) |entry| {
            try out.writer.print("{s} {s}\x00", .{ if (entry.folder) "40000" else "100644", entry.name });
            try out.writer.writeAll(&entry.id);
        }
        return self.add(2, "tree", out.written());
    }
};

/// A pretend git repository: real commits, trees and blobs in one pack, with real ids.
pub fn pretendRepo(allocator: std.mem.Allocator, commits_in: []const PretendCommit, refs_in: []const PretendRef) !PretendRepo {
    var builder_: PackBuilder = .{ .allocator = allocator };
    const ids = try allocator.alloc([40]u8, commits_in.len);
    for (commits_in, 0..) |commit, i| {
        const root = try builder_.tree(commit.files, "");
        var out: std.Io.Writer.Allocating = .init(allocator);
        try out.writer.print("tree {s}\n", .{&root});
        for (commit.parents) |parent| try out.writer.print("parent {s}\n", .{&ids[parent]});
        try out.writer.print("author Pretend <pretend@example.test> {d} +0000\ncommitter Pretend <pretend@example.test> {d} +0000\n\n{s}", .{ commit.time, commit.time, commit.message });
        ids[i] = try builder_.add(1, "commit", out.written());
    }
    const refs = try allocator.alloc(net.GitRef, refs_in.len);
    for (refs_in, refs) |ref, *slot| slot.* = .{ .name = ref.name, .commit = &ids[ref.commit] };
    var out: std.Io.Writer.Allocating = .init(allocator);
    try out.writer.writeAll("PACK");
    try out.writer.writeInt(u32, 2, .big);
    try out.writer.writeInt(u32, @intCast(builder_.objects.items.len), .big);
    for (builder_.objects.items) |object| try writePackObject(&out.writer, object.kind, object.data);
    var trailer: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
    std.crypto.hash.Sha1.hash(out.written(), &trailer, .{});
    try out.writer.writeAll(&trailer);
    return .{ .ids = ids, .refs = refs, .pack = try out.toOwnedSlice() };
}

/// Serves the pretend repository at `url` (`net.Fake.putGitRepo`); it must outlive the fake.
pub fn putPretendRepo(fake: *net.Fake, url: []const u8, repo: PretendRepo) !void {
    try fake.putGitRepo(url, repo.refs, repo.pack);
}

/// A fresh record of the local git copies in `root`, as a new command starts with.
pub fn copiesAt(allocator: std.mem.Allocator, root: []const u8) !*net.Copies {
    const copies = try allocator.create(net.Copies);
    copies.* = .{ .root = try allocator.dupe(u8, root), .allocator = allocator };
    return copies;
}

/// A commit as a commit list or a lookup shows it. `date` is the committer's ISO 8601 time.
pub const Listed = struct { id: []const u8, date: []const u8, message: []const u8 };

/// A commit list as both hosts send it.
pub fn commitList(allocator: std.mem.Allocator, listed: []const Listed) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    try out.writer.writeByte('[');
    for (listed, 0..) |commit, i| {
        if (i != 0) try out.writer.writeByte(',');
        try writeCommit(&out.writer, commit);
    }
    try out.writer.writeByte(']');
    return out.toOwnedSlice();
}

/// One commit, as both hosts send a lookup.
pub fn commitObject(allocator: std.mem.Allocator, commit: Listed) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    try writeCommit(&out.writer, commit);
    return out.toOwnedSlice();
}

fn writeCommit(writer: *std.Io.Writer, commit: Listed) !void {
    try writer.print("{{\"sha\":\"{s}\",\"commit\":{{\"message\":{f},\"committer\":{{\"date\":\"{s}\"}}}}}}", .{ commit.id, std.json.fmt(commit.message, .{}), commit.date });
}

/// Older commits of the source repos, for picking an older commit.
pub const history = struct {
    // Battle-stats 0.1.x, after its head battlestats_commit ("fix(rmpb): correct properties typo", 2026-09-25T16:33:43Z, 3.3.4):
    pub const v334 = "a334000000000000000000000000000000000000"; // "Update to v3.3.4", 2026-09-25T16:04:43Z, 3.3.4
    pub const v333 = "a333000000000000000000000000000000000000"; // "Update to v3.3.3", 2026-09-22T17:47:34Z, 3.3.3
    pub const v332 = "a332000000000000000000000000000000000000"; // "Update to v3.3.2", 2026-09-13, 3.3.2: no patch is made for it
    pub const dev_zig = "ad00000000000000000000000000000000000000"; // "Try a newer Zig", 2026-09-12, 3.3.3, Zig 0.17.0-dev.1+abc
    pub const no_config = "ac00000000000000000000000000000000000000"; // "Move the configs", 2026-09-11, no dpsv/config.zon
    // then 14 fillers "f00…01" to "f00…14" ("Filler commit {n}", 2026-09-10 down, 3.3.2): page 1 holds 20.
    pub const v330 = "a330000000000000000000000000000000000000"; // page 2: "Update to v3.3.0", 2026-09-06, 3.3.0; then one filler
    pub const patch333 = "b333000000000000000000000000000000000000"; // thaumiel master, 3.3.3, 2026-09-22
    pub const patch330 = "b330000000000000000000000000000000000000"; // thaumiel master, 3.3.0, 2026-09-06
    pub const upstream333 = "c333000000000000000000000000000000000000"; // Upstream 0.1.x after its head, 3.3.3, 2026-09-22
};

const dev_zig_zon = ".{ .name = .remielle, .version = \"0.1.1\", .minimum_zig_version = \"0.17.0-dev.1+abc\", .paths = .{\"\"} }";

/// A server's `dpsv/config.zon` for game version `version`.
fn serverConfig(allocator: std.mem.Allocator, version: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, ".{{ .listen_address = \"127.0.0.1:12401\", .versions = .{{ .@\"{s}\" = .{{ .servers = .{{\"remielle\"}} }} }} }}", .{version});
}

fn putList(allocator: std.mem.Allocator, fake: *net.Fake, repo: hosts.Repo, branch: []const u8, page: usize, listed: []const Listed) !void {
    try fake.put(try commits.listUrl(allocator, repo, branch, page), try commitList(allocator, listed));
}

/// One commit of a pretend history, for a game version.
pub const HistoryStep = struct { id: []const u8, version: []const u8, date: []const u8 = "2026-10-01T12:00:00Z" };

fn historyList(allocator: std.mem.Allocator, steps: []const HistoryStep) ![]const Listed {
    const listed = try allocator.alloc(Listed, steps.len);
    for (steps, listed) |step, *one| one.* = .{ .id = step.id, .date = step.date, .message = try std.fmt.allocPrint(allocator, "Update to {s}", .{step.version}) };
    return listed;
}

/// The patch branch `branch`'s commits (newest first), with their files and repositories, in
/// both patch repos.
pub fn addPatchHistory(allocator: std.mem.Allocator, fake: *net.Fake, branch: []const u8, steps: []const HistoryStep) !void {
    for (patch_repos) |repo| try addPatchHistoryIn(allocator, fake, repo, branch, steps);
}

/// `addPatchHistory` in the patch repo `repo` only.
pub fn addPatchHistoryIn(allocator: std.mem.Allocator, fake: *net.Fake, repo: hosts.Repo, branch: []const u8, steps: []const HistoryStep) !void {
    try putList(allocator, fake, repo, branch, 1, try historyList(allocator, steps));
    for (steps) |step| {
        try putPatchIn(allocator, fake, repo, step.id, step.version, "ZenlessZoneZeroBeta.exe");
        try addRepo(allocator, fake, repo, step.id);
    }
}

/// The server branch `branch`'s commits (newest first), with their files and repositories.
pub fn addServerHistory(allocator: std.mem.Allocator, fake: *net.Fake, repo: hosts.Repo, branch: []const u8, steps: []const HistoryStep) !void {
    try putList(allocator, fake, repo, branch, 1, try historyList(allocator, steps));
    for (steps) |step| {
        try putFile(allocator, fake, repo, step.id, "dpsv/config.zon", try serverConfig(allocator, step.version));
        try putFile(allocator, fake, repo, step.id, "build.zig.zon", build_zon);
        try addRepo(allocator, fake, repo, step.id);
    }
}

/// Kaysanrooms' heads and an older commit: `kaysanroomswithparse` at `kaysan_commit` (3.5.2),
/// after `kaysan_351_commit` (3.5.1); `main` at `kaysan_main_commit` (3.5.2).
pub const kaysan_commit = "c97c495596716bf2b8fb78b5ee56584a34d39a4a";
pub const kaysan_main_commit = "eb9699f11d39f486c9f73298a3783636ac67329d";
pub const kaysan_351_commit = "be9c6418144f266179cce237ac69861bbfa25713";
/// An older 3.5.2 commit ZZZPSTools can install, listed right after `kaysan_commit`.
pub const kaysan_old_352_commit = "5cdc4779190058e31b36d27b97381fe542c14594";
/// A 3.5.2 commit with its pin script but no `patch/prebuilt-logger352/` (as at e4ca24e).
pub const kaysan_no_logger_commit = "863d0967a461fd8ef42c6de8fd0d261029d6fd5e";
/// A real 3.5.1 commit (as at d812d44): its `server/build.zig` picks its config with an `if`, so
/// it names none ZZZPSTools can read; no pin script, and `prebuilt-logger-351/` at the root.
pub const kaysan_real_351_commit = "b3671f37d495b7f5c0d944928c9df255a18ac735";
/// What each version's pretend `GameAssembly.dll` holds; its pin script names its SHA-256.
pub const game_assembly_352 = "pretend GameAssembly 3.5.2";
pub const game_assembly_351 = "pretend GameAssembly 3.5.1";
pub const game_assembly_353 = "pretend GameAssembly 3.5.3";

/// The three lines of the real `server/build.zig` that name its default config, for `digits`.
pub fn kaysanBuildZig(allocator: std.mem.Allocator, digits: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\const std = @import("std");
        \\
        \\pub fn build(b: *std.Build) void {{
        \\    const dispatch_config = b.option(
        \\        []const u8,
        \\        "dispatch-config",
        \\        "Use a dispatch configuration relative to the server source directory",
        \\    ) orelse "dpsv/config.{s}.zon";
        \\    _ = dispatch_config;
        \\}}
        \\
    , .{digits});
}

/// Kaysanrooms at 3.5.2: `kaysanroomswithparse` at `kaysan_commit`, or `main` at `kaysan_main_commit` for no voices.
pub fn kaysanEntry(source: catalog.Source) catalog.Entry {
    const commit = if (source == .kaysanrooms) kaysan_commit else kaysan_main_commit;
    const part: catalog.Part = .{ .branch = if (source == .kaysanrooms) "kaysanroomswithparse" else "main", .commit = commit, .zig = "0.16.0" };
    return .{ .source = source, .client_version = "CNBetaWin3.5.2", .server = part, .patch = part, .exe_name = "ZenlessZoneZeroBeta.exe" };
}

/// `scripts/Install-ClientPatch<digits>.ps1` as the real one is written: a UTF-8 BOM, Windows
/// line endings, and the upper-case SHA-256 of `game_assembly` on line 6.
fn kaysanPinScript(allocator: std.mem.Allocator, version: []const u8, game_assembly: []const u8) ![]u8 {
    var digest: [net.Sha256.digest_length]u8 = undefined;
    net.Sha256.hash(game_assembly, &digest, .{});
    return std.fmt.allocPrint(allocator, "\xEF\xBB\xBF# Installs the client patch for {s}.\r\nparam(\r\n    [string]$GameDir\r\n)\r\n$ErrorActionPreference='Stop'\r\n$pin='{s}'\r\nWrite-Host 'pretend'\r\n", .{ version, &std.fmt.bytesToHex(digest, .upper) });
}

/// What a pretend Kaysanrooms commit holds (see `kaysanKindFiles`).
pub const KaysanKind = enum { installable_353, installable_352, installable_351, no_logger, real_351, no_files, blank_build, odd_build, blank_config, blank_pin, logger_mismatch };

/// One commit of a pretend Kaysanrooms branch. `time` is the committer time in ISO 8601; `null`
/// is 2026-12-14T00:00:00Z minus one hour per step from the newest.
pub const KaysanStep = struct { kind: KaysanKind, message: []const u8 = "Commit\n", time: ?[]const u8 = null };

/// The ids `addKaysanHistory` made, each branch newest first, in the order the steps were given.
pub const KaysanIds = struct { with_parse: []const []const u8, main: []const []const u8 };

pub const kaysan_with_parse_steps = [_]KaysanStep{
    .{ .kind = .installable_352, .message = "Fix embedded 3.5.2 combat event classification\n", .time = "2026-12-14T16:54:11.000-06:00" },
    .{ .kind = .installable_352, .message = "Add validated loadout preview\n", .time = "2026-12-10T10:00:00.000-06:00" },
    .{ .kind = .installable_351, .message = "Support CNBetaWin3.5.1\n", .time = "2026-12-01T10:00:00.000-06:00" },
    .{ .kind = .no_logger, .message = "Port the client patch to 3.5.2\n", .time = "2026-11-28T10:00:00.000-06:00" },
    .{ .kind = .real_351, .message = "Support CNBetaWin3.5.1 with Play.ps1\n", .time = "2026-11-20T10:00:00.000-06:00" },
};
pub const kaysan_main_steps = [_]KaysanStep{
    .{ .kind = .installable_352, .message = "Fix embedded 3.5.2 combat event classification\n", .time = "2026-12-13T09:00:00.000+01:00" },
};

/// The files of a commit of `kind`, as a whole snapshot.
pub fn kaysanKindFiles(allocator: std.mem.Allocator, kind: KaysanKind) ![]const net.RepoFile {
    var files: std.ArrayList(net.RepoFile) = .empty;
    switch (kind) {
        .installable_352, .blank_pin, .logger_mismatch => try kaysanInstallableFiles(allocator, &files, "CNBetaWin3.5.2", game_assembly_352, kind),
        .installable_351 => try kaysanInstallableFiles(allocator, &files, "CNBetaWin3.5.1", game_assembly_351, kind),
        .installable_353 => try kaysanInstallableFiles(allocator, &files, "CNBetaWin3.5.3", game_assembly_353, kind),
        .no_logger => try files.appendSlice(allocator, &.{
            .{ .path = "server/build.zig", .data = try kaysanBuildZig(allocator, "352") },
            .{ .path = "server/dpsv/config.352.zon", .data = try serverConfig(allocator, "CNBetaWin3.5.2") },
            .{ .path = "server/build.zig.zon", .data = build_zon },
            .{ .path = "patch/build.zig.zon", .data = build_zon },
            .{ .path = "patch/src/launcher.zig", .data = "const exe_name = \"ZenlessZoneZeroBeta.exe\";\n" },
            .{ .path = "scripts/Install-ClientPatch352.ps1", .data = try kaysanPinScript(allocator, "CNBetaWin3.5.2", game_assembly_352) },
            .{ .path = "patch/prebuilt-logger-351/manifest.json", .data = "{\"client\":\"CNBetaWin3.5.1\"}" },
        }),
        .real_351 => try files.appendSlice(allocator, &.{
            .{ .path = "server/build.zig", .data =
            \\const std = @import("std");
            \\
            \\pub fn build(b: *std.Build) void {
            \\    const use_client_351 = b.option(bool, "client-351", "Build for the 3.5.1 client") orelse false;
            \\    const dispatch_config = b.option(
            \\        []const u8,
            \\        "dispatch-config",
            \\        "Use a dispatch configuration relative to the server source directory",
            \\    ) orelse if (use_client_351) "dpsv/config.351.zon" else "dpsv/config.zon";
            \\    _ = dispatch_config;
            \\}
            \\
            },
            .{ .path = "server/dpsv/config.351.zon", .data = try serverConfig(allocator, "CNBetaWin3.5.1") },
            .{ .path = "server/build.zig.zon", .data = build_zon },
            .{ .path = "scripts/Play.ps1", .data = "# pretend 3.5.1 start\r\n" },
            .{ .path = "prebuilt-logger-351/manifest.json", .data = "{\"client\":\"CNBetaWin3.5.1\"}" },
        }),
        .no_files => try files.append(allocator, .{ .path = "README.md", .data = "# Pretend Kaysanrooms\n" }),
        .blank_build => try files.append(allocator, .{ .path = "server/build.zig", .data = " \r\n" }),
        .odd_build => try files.appendSlice(allocator, &.{
            .{ .path = "server/build.zig", .data = "const std = @import(\"std\");\n" },
            .{ .path = "server/build.zig.zon", .data = build_zon },
        }),
        .blank_config => try files.appendSlice(allocator, &.{
            .{ .path = "server/build.zig", .data = try kaysanBuildZig(allocator, "352") },
            .{ .path = "server/dpsv/config.352.zon", .data = "" },
        }),
    }
    return files.items;
}

/// The files of `putKaysanCommit`'s installable commit for `version`; `kind` may blank its pin
/// script or change its logger. From 3.5.3 the supplied file is the base module
/// `zzzanalpromax.dll` (as at 521999c), named here as the real commit names it.
fn kaysanInstallableFiles(allocator: std.mem.Allocator, files: *std.ArrayList(net.RepoFile), version: []const u8, game_assembly: []const u8, kind: KaysanKind) !void {
    const digits = try sourcetable.named(allocator, "{digits}", version);
    const logger_name = if (kind == .installable_353) "zzzanalpromax.dll" else try std.fmt.allocPrint(allocator, "kaysan_ui_{s}.dll", .{digits});
    const logger = try std.fmt.allocPrint(allocator, "pretend logger {s}", .{digits});
    var digest: [net.Sha256.digest_length]u8 = undefined;
    net.Sha256.hash(logger, &digest, .{});
    const manifest = try std.fmt.allocPrint(allocator,
        \\{{"client":"{s}","name":"{s}","bytes":{d},"sha256":"{s}","configuration":"ReleaseFast, baseline x64"}}
    , .{ version, logger_name, logger.len, &std.fmt.bytesToHex(digest, .lower) });
    try files.appendSlice(allocator, &.{
        .{ .path = "server/build.zig", .data = try kaysanBuildZig(allocator, digits) },
        .{ .path = "server/build.zig.zon", .data = build_zon },
        .{ .path = try std.fmt.allocPrint(allocator, "server/dpsv/config.{s}.zon", .{digits}), .data = try serverConfig(allocator, version) },
        .{ .path = "patch/build.zig", .data = "// build" },
        .{ .path = "patch/build.zig.zon", .data = build_zon },
        .{ .path = "patch/src/launcher.zig", .data = "const exe_name = \"ZenlessZoneZeroBeta.exe\";\n" },
        .{ .path = try std.fmt.allocPrint(allocator, "patch/prebuilt-logger{s}/{s}", .{ digits, logger_name }), .data = if (kind == .logger_mismatch) "a different logger" else logger },
        .{ .path = try std.fmt.allocPrint(allocator, "patch/prebuilt-logger{s}/manifest.json", .{digits}), .data = manifest },
        .{ .path = try std.fmt.allocPrint(allocator, "scripts/Install-ClientPatch{s}.ps1", .{digits}), .data = if (kind == .blank_pin) " \r\n" else try kaysanPinScript(allocator, version, game_assembly) },
    });
}

/// The time of step `index` (0 is the newest) of a branch, in ISO 8601.
fn kaysanStepTime(allocator: std.mem.Allocator, step: KaysanStep, index: usize) ![]const u8 {
    if (step.time) |time| return time;
    const secs: u64 = @intCast(catalog.parseTimestamp("2026-12-14T00:00:00Z").? - @as(i64, @intCast(index)) * 3600);
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const day = epoch.getEpochDay().calculateYearDay();
    const month = day.calculateMonthDay();
    const clock = epoch.getDaySeconds();
    return std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        day.year, month.month.numeric(), month.day_index + 1, clock.getHoursIntoDay(), clock.getMinutesIntoHour(), clock.getSecondsIntoMinute(),
    });
}

/// A pretend Kaysanrooms: a real git repository with `with_parse` as `kaysanroomswithparse` and
/// `main` as `main` (each newest first, one chain each), and with `extras` a branch `experiment`
/// and `refs/merge-requests/1/head` at a commit on no branch. Git only: no web page is put.
fn kaysanRepo(allocator: std.mem.Allocator, fake: *net.Fake, with_parse: []const KaysanStep, main: []const KaysanStep, extras: bool) !KaysanIds {
    const repo = hosts.kaysanrooms;
    var pretend: std.ArrayList(PretendCommit) = .empty;
    var refs: std.ArrayList(PretendRef) = .empty;
    const branches = [_]struct { []const u8, []const KaysanStep }{ .{ "kaysanroomswithparse", with_parse }, .{ "main", main } };
    var firsts: [2]usize = undefined; // each branch's oldest commit's place in `pretend`
    for (branches, 0..) |branch, b| {
        firsts[b] = pretend.items.len;
        var i = branch[1].len;
        while (i > 0) {
            i -= 1;
            const step = branch[1][i];
            const time = try kaysanStepTime(allocator, step, i);
            const files = try kaysanKindFiles(allocator, step.kind);
            const parents: []const usize = if (i + 1 == branch[1].len) &.{} else try allocator.dupe(usize, &.{pretend.items.len - 1});
            try pretend.append(allocator, .{ .parents = parents, .time = catalog.parseTimestamp(time).?, .message = step.message, .files = files });
        }
        if (branch[1].len > 0) try refs.append(allocator, .{ .name = try std.fmt.allocPrint(allocator, "refs/heads/{s}", .{branch[0]}), .commit = pretend.items.len - 1 });
    }
    if (extras) {
        for ([_]struct { []const u8, []const u8, []const u8 }{
            .{ "refs/heads/experiment", "2026-12-01T09:00:00.000+01:00", "Commit\n" },
            .{ "refs/merge-requests/1/head", "2026-11-30T09:00:00.000+01:00", "Merge request commit\n" },
        }) |extra| {
            const files = try kaysanKindFiles(allocator, .installable_352);
            try pretend.append(allocator, .{ .time = catalog.parseTimestamp(extra[1]).?, .message = extra[2], .files = files });
            try refs.append(allocator, .{ .name = extra[0], .commit = pretend.items.len - 1 });
        }
    }
    const built = try pretendRepo(allocator, pretend.items, refs.items);
    try putPretendRepo(fake, try hosts.gitUrl(allocator, repo), built);

    const ids = [2][][]const u8{ try allocator.alloc([]const u8, with_parse.len), try allocator.alloc([]const u8, main.len) };
    for (branches, 0..) |branch, b| {
        const n = branch[1].len;
        for (0..n) |i| ids[b][i] = &built.ids[firsts[b] + (n - 1 - i)];
    }
    return .{ .with_parse = ids[0], .main = ids[1] };
}

/// A pretend Kaysanrooms with the given histories (see `kaysanRepo`); the ids, in the order given.
pub fn addKaysanHistory(allocator: std.mem.Allocator, fake: *net.Fake, with_parse: []const KaysanStep, main: []const KaysanStep) !KaysanIds {
    return kaysanRepo(allocator, fake, with_parse, main, false);
}

/// Kaysanrooms on gitlab.com as a pretend git repository: the standard history, an unused branch
/// `experiment` and a merge request's head. Not part of `addRemote`, so the fixtures that use it
/// keep their counts.
pub fn addKaysanrooms(allocator: std.mem.Allocator, fake: *net.Fake) !void {
    _ = try kaysanRepo(allocator, fake, &kaysan_with_parse_steps, &kaysan_main_steps, true);
}

/// The lines of a 3.5.2 head's `scripts/Start-Services.ps1` that run the profile checks.
pub const kaysan_start_services =
    "& $gamePath --check-profile $version\r\n" ++
    "& $dispatchPath --check-profile $version $effective.resource_revision $effective.audio_revision\r\n";

/// A pretend installed Kaysanrooms source at `folder` for client `version`: the server's
/// `build.zig` and configs, the pin script, the scripts the run needs (the voice list only with
/// `voices`), a `Start-Services.ps1` that runs the profile checks as the 3.5.2 heads do, and the
/// starter save.
pub fn writeKaysanSource(allocator: std.mem.Allocator, io: std.Io, folder: []const u8, version: []const u8, game_assembly: []const u8, voices: bool) !void {
    const digits = try sourcetable.named(allocator, "{digits}", version);
    var dir = try std.Io.Dir.cwd().createDirPathOpen(io, folder, .{});
    defer dir.close(io);
    for ([_][]const u8{ "server/dpsv", "server/sdksv", "server/gamesv", "scripts", "defaults" }) |sub| try dir.createDirPath(io, sub);
    const Written = struct { []const u8, []const u8 };
    var files: std.ArrayList(Written) = .empty;
    try files.appendSlice(allocator, &.{
        .{ "server/build.zig", try kaysanBuildZig(allocator, digits) },
        .{ try std.fmt.allocPrint(allocator, "server/dpsv/config.{s}.zon", .{digits}), try serverConfig(allocator, version) },
        .{ "server/sdksv/config.zon", ".{ .listen_address = \"127.0.0.1:20100\" }" },
        .{ "server/gamesv/config.zon", ".{ .game_bind_address = \"127.0.0.1:20501\", .ctl_bind_address = \"127.0.0.1:15810\", .base_player_uid = 666 }" },
        .{ try std.fmt.allocPrint(allocator, "scripts/Install-ClientPatch{s}.ps1", .{digits}), try kaysanPinScript(allocator, version, game_assembly) },
        .{ try std.fmt.allocPrint(allocator, "scripts/client{s}_assets.py", .{digits}), "# pretend script\n" },
        .{ try std.fmt.allocPrint(allocator, "scripts/resource_hotfix_{s}.json", .{digits}), "{}" },
        .{ "scripts/Start-Services.ps1", kaysan_start_services },
        .{ "defaults/USD_666.bin", "pretend starter save" },
    });
    if (voices) try files.append(allocator, .{ try std.fmt.allocPrint(allocator, "scripts/audio_cdn_{s}.json", .{digits}), "{}" });
    for (files.items) |file| try dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    // The server's tables and rmctl's commands, where `layout.serverCode` finds them.
    try items.writeSampleSource(io, dir, "server");
    try dir.writeFile(io, .{ .sub_path = "server/rmctl/src/cli.zig", .data = items.kaysan_cli });
}

/// Commit lists, files, repositories and lookups for the history above. Call after addRemote and addDownloads.
pub fn addHistory(allocator: std.mem.Allocator, fake: *net.Fake) !void {
    const h = history;
    // Fillers 1-14 end battle-stats' first page; filler 15 ends its second.
    var fillers: [15]Listed = undefined;
    for (&fillers, 1..) |*filler, n| filler.* = .{
        .id = try std.fmt.allocPrint(allocator, "f{d:0>39}", .{n}),
        .date = if (n <= 14) try std.fmt.allocPrint(allocator, "2026-09-10T{d:0>2}:00:00Z", .{24 - n}) else "2026-09-05T12:00:00Z",
        .message = try std.fmt.allocPrint(allocator, "Filler commit {d}", .{n}),
    };
    const newer = [_]Listed{
        .{ .id = battlestats_commit, .date = "2026-09-25T16:33:43Z", .message = "fix(rmpb): correct properties typo\n\nThe descriptor's name was misspelled." },
        .{ .id = h.v334, .date = "2026-09-25T16:04:43Z", .message = "Update to v3.3.4" },
        .{ .id = h.v333, .date = "2026-09-22T17:47:34Z", .message = "Update to v3.3.3" },
        .{ .id = h.v332, .date = "2026-09-13T12:00:00Z", .message = "Update to v3.3.2" },
        .{ .id = h.dev_zig, .date = "2026-09-12T12:00:00Z", .message = "Try a newer Zig" },
        .{ .id = h.no_config, .date = "2026-09-11T12:00:00Z", .message = "Move the configs" },
    };
    const v330: Listed = .{ .id = h.v330, .date = "2026-09-06T12:00:00Z", .message = "Update to v3.3.0" };
    const upstream333: Listed = .{ .id = h.upstream333, .date = "2026-09-22T12:00:00+02:00", .message = "Update to v3.3.3" };
    try putList(allocator, fake, hosts.battlestats, "0.1.x", 1, try std.mem.concat(allocator, Listed, &.{ &newer, fillers[0..14] }));
    try putList(allocator, fake, hosts.battlestats, "0.1.x", 2, &.{ v330, fillers[14] });
    try putList(allocator, fake, hosts.remielle, "0.1.x", 1, &.{
        .{ .id = remielle_commit, .date = "2026-09-25T18:44:16+02:00", .message = "Update to v3.3.4" },
        upstream333,
    });
    try putList(allocator, fake, hosts.remielle, "prod", 1, &.{.{ .id = prod_commit, .date = "2026-09-23T14:58:37+02:00", .message = "Update to OSPRODWin3.2.0" }});
    for (patch_repos) |repo| try putList(allocator, fake, repo, "master", 1, &.{
        .{ .id = patch_commit, .date = "2026-09-25T12:00:00+02:00", .message = "Update resources to version CNBetaWin3.3.4" },
        .{ .id = h.patch333, .date = "2026-09-22T12:00:00+02:00", .message = "Update resources to version CNBetaWin3.3.3" },
        .{ .id = h.patch330, .date = "2026-09-06T12:00:00+02:00", .message = "Update resources to version CNBetaWin3.3.0" },
    });
    for (patch_repos) |repo| try putList(allocator, fake, repo, "prod", 1, &.{.{ .id = patch_prod_commit, .date = "2026-09-20T10:00:00+02:00", .message = "Update resources to version OSPRODWin3.2.0" }});

    // Each server commit's files. The head commits already have theirs (`addRemote`).
    var servers: std.ArrayList(struct { repo: hosts.Repo, id: []const u8, version: ?[]const u8, build: []const u8 = build_zon }) = .empty;
    try servers.appendSlice(allocator, &.{
        .{ .repo = hosts.battlestats, .id = h.v334, .version = "CNBetaWin3.3.4" },
        .{ .repo = hosts.battlestats, .id = h.v333, .version = "CNBetaWin3.3.3" },
        .{ .repo = hosts.battlestats, .id = h.v332, .version = "CNBetaWin3.3.2" },
        .{ .repo = hosts.battlestats, .id = h.dev_zig, .version = "CNBetaWin3.3.3", .build = dev_zig_zon },
        .{ .repo = hosts.battlestats, .id = h.no_config, .version = null },
        .{ .repo = hosts.battlestats, .id = h.v330, .version = "CNBetaWin3.3.0" },
        .{ .repo = hosts.remielle, .id = h.upstream333, .version = "CNBetaWin3.3.3" },
    });
    for (fillers) |filler| try servers.append(allocator, .{ .repo = hosts.battlestats, .id = filler.id, .version = "CNBetaWin3.3.2" });
    for (servers.items) |server| {
        if (server.version) |version| try putFile(allocator, fake, server.repo, server.id, "dpsv/config.zon", try serverConfig(allocator, version));
        try putFile(allocator, fake, server.repo, server.id, "build.zig.zon", server.build);
    }
    for ([_]struct { []const u8, []const u8 }{ .{ h.patch333, "CNBetaWin3.3.3" }, .{ h.patch330, "CNBetaWin3.3.0" } }) |patch| try putPatch(allocator, fake, patch[0], patch[1], "ZenlessZoneZeroBeta.exe");

    for ([_]struct { hosts.Repo, []const u8 }{
        .{ hosts.battlestats, h.v334 },
        .{ hosts.battlestats, h.v333 },
        .{ hosts.battlestats, h.v330 },
        .{ hosts.remielle, h.upstream333 },
    }) |source| try addRepo(allocator, fake, source[0], source[1]);
    for (patch_repos) |repo| {
        try addRepo(allocator, fake, repo, h.patch333);
        try addRepo(allocator, fake, repo, h.patch330);
    }

    // Lookups by a typed 7-character id.
    for ([_]struct { hosts.Repo, Listed }{
        .{ hosts.battlestats, newer[1] },
        .{ hosts.battlestats, newer[2] },
        .{ hosts.battlestats, newer[3] },
        .{ hosts.remielle, upstream333 },
    }) |known| try fake.put(try commits.lookupUrl(allocator, known[0], known[1].id[0..7]), try commitObject(allocator, known[1]));
}

fn sameArgs(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

/// A build runner that pretends `zig build` worked, creating the programs a real build makes.
pub const FakeBuilds = struct {
    /// Set to make builds of that kind fail.
    fail: ?builder.Kind = null,
    /// Set to a program the builds leave out, as when antivirus removes it.
    lose: ?[]const u8 = null,
    /// The client version whose patch layout and `{digits}` name the outputs.
    version: []const u8 = "CNBetaWin3.5.2",
    runs: usize = 0,
    /// What python.exe or py.exe prints for `python.find`'s check; null makes it fail.
    python: ?[]const u8 = "3\r\nC:\\Python312\\python.exe\r\n",
    /// The arguments of the last run.
    last_argv: []const []const u8 = &.{},

    pub fn runner(self: *FakeBuilds) builder.Runner {
        return .{ .context = self, .runFn = run };
    }

    fn run(context: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, cwd: []const u8) anyerror!builder.Ran {
        const self: *FakeBuilds = @ptrCast(@alignCast(context.?));
        self.runs += 1;
        self.last_argv = argv;
        const program = std.fs.path.basename(argv[0]);
        if (std.ascii.eqlIgnoreCase(program, "python.exe") or std.ascii.eqlIgnoreCase(program, "py.exe")) {
            return if (self.python) |output| .{ .ok = true, .output = output } else .{ .ok = false, .output = "" };
        }
        // A run is whichever Build in the table has these arguments: those between "build" and "--global-cache-dir".
        var args_end: usize = 2;
        while (args_end < argv.len and !std.mem.eql(u8, argv[args_end], "--global-cache-dir")) args_end += 1;
        const args = argv[2..args_end];
        var matched: [sourcetable.all.len * 2]sourcetable.Build = undefined;
        var kinds: [sourcetable.all.len * 2]builder.Kind = undefined;
        var count: usize = 0;
        for (sourcetable.all) |source| {
            for ([_]builder.Kind{ .server, .patch }) |kind| {
                if (!sameArgs(sourcetable.of(source).argsOf(kind), args)) continue;
                // The outputs of `self.version`'s layout.
                matched[count] = try sourcetable.buildFor(allocator, source, kind, self.version);
                kinds[count] = kind;
                count += 1;
            }
        }
        if (self.fail) |failing| for (kinds[0..count]) |kind| {
            if (kind == failing) return .{ .ok = false, .output = "build.zig:1:1: error: pretend failure\n" };
        };
        var bin = try std.Io.Dir.cwd().createDirPathOpen(io, try std.fs.path.join(allocator, &.{ cwd, "zig-out", "bin" }), .{});
        defer bin.close(io);
        for (matched[0..count]) |step| for (step.outputs) |pattern| {
            const name = try sourcetable.named(allocator, pattern, self.version);
            if (self.lose) |lost| if (std.mem.eql(u8, lost, name)) continue;
            try bin.writeFile(io, .{ .sub_path = name, .data = name });
        };
        return .{ .ok = true, .output = "pretend build output\n" };
    }
};

/// A runner for `zig build ctl` that records each command instead of running it.
pub const FakeCtl = struct {
    allocator: std.mem.Allocator,
    /// Each command's arguments after `--`, joined by spaces.
    commands: std.ArrayList([]const u8) = .empty,
    last_argv: []const []const u8 = &.{},
    last_cwd: []const u8 = "",
    /// Set to make running a command fail, as if Windows couldn't start it.
    broken: bool = false,
    /// How many commands run before Windows can't start one (then each fails like `broken`).
    breaks_after: usize = std.math.maxInt(usize),
    /// What a command that goes through prints.
    printed: []const u8 = "",
    /// Set to make every command fail with what rmctl printed, e.g. `error: error: no_entry (0)`.
    refusal: ?[]const u8 = null,
    /// How many commands go through before `refusal` applies.
    ok_first: usize = 0,
    /// How many it then refuses, before the rest go through.
    refusals: usize = std.math.maxInt(usize),
    /// Set to make each command take this long on that system's clock.
    slow: ?struct { system: *FakeSystem, ms: i64 } = null,
    /// Called while each command runs, e.g. to start other servers meanwhile.
    on_command: ?struct { context: *anyopaque, call: *const fn (context: *anyopaque) anyerror!void } = null,
    /// What python.exe or py.exe prints for `python.find`'s check; null makes it fail.
    python: ?[]const u8 = "3\r\nC:\\Python312\\python.exe\r\n",
    /// What the check of the game's files (a Python run with `--prepare`) answers.
    prepared: builder.Ran = .{ .ok = false, .output = "" },
    /// The file name of a server program whose `--check-profile` says the game doesn't fit.
    check_fails: ?[]const u8 = null,
    /// A server program whose `--check-profile` Windows can't start, and the error it gives.
    check_error: ?struct { exe: []const u8, err: anyerror } = null,
    /// Every Python and `--check-profile` run, in order, and the folder each ran in. They aren't
    /// ctl commands, so `commands` doesn't count them.
    others: std.ArrayList([]const []const u8) = .empty,
    others_cwd: std.ArrayList([]const u8) = .empty,

    pub fn runner(self: *FakeCtl) builder.Runner {
        return .{ .context = self, .runFn = run };
    }

    fn remember(self: *FakeCtl, argv: []const []const u8, cwd: []const u8) !void {
        try self.others.append(self.allocator, try self.allocator.dupe([]const u8, argv));
        try self.others_cwd.append(self.allocator, try self.allocator.dupe(u8, cwd));
    }

    fn run(context: ?*anyopaque, _: std.mem.Allocator, io: std.Io, argv: []const []const u8, cwd: []const u8) anyerror!builder.Ran {
        const self: *FakeCtl = @ptrCast(@alignCast(context.?));
        if (argv.len > 0) {
            const program = std.fs.path.basename(argv[0]);
            if (std.ascii.eqlIgnoreCase(program, "python.exe") or std.ascii.eqlIgnoreCase(program, "py.exe")) {
                try self.remember(argv, cwd);
                for (argv) |arg| if (std.mem.eql(u8, arg, "--prepare")) return self.prepared;
                return if (self.python) |output| .{ .ok = true, .output = output } else .{ .ok = false, .output = "" };
            }
            if (argv.len > 1 and std.mem.eql(u8, argv[1], "--check-profile")) {
                try self.remember(argv, cwd);
                _ = std.Io.Dir.cwd().statFile(io, argv[0], .{}) catch return error.FileNotFound;
                if (self.check_error) |blocked| if (std.ascii.eqlIgnoreCase(program, blocked.exe)) return blocked.err;
                if (self.check_fails) |exe| if (std.ascii.eqlIgnoreCase(program, exe)) {
                    return .{ .ok = false, .output = "pretend check\nerror: this build is for another client profile\n" };
                };
                return .{ .ok = true, .output = "" };
            }
        }
        if (self.broken or self.commands.items.len >= self.breaks_after) return error.SystemResources;
        const dashes = for (argv, 0..) |arg, index| {
            if (std.mem.eql(u8, arg, "--")) break index;
        } else return error.UnexpectedCommand;
        try self.commands.append(self.allocator, try std.mem.join(self.allocator, " ", argv[dashes + 1 ..]));
        self.last_argv = try self.allocator.dupe([]const u8, argv);
        self.last_cwd = try self.allocator.dupe(u8, cwd);
        if (self.slow) |slow| slow.system.advance(slow.ms);
        if (self.on_command) |hook| try hook.call(hook.context);
        const past = self.commands.items.len -| self.ok_first;
        if (self.refusal) |output| if (past > 0 and past <= self.refusals) return .{ .ok = false, .output = output };
        return .{ .ok = true, .output = self.printed };
    }
};

/// A pretend Windows for `run`'s tests. Time only passes when `run` sleeps or waits for a
/// key, and things happen at set times: the servers get ready, the game starts and closes,
/// keys are pressed.
pub const FakeSystem = struct {
    clock: i64 = 0,
    /// Programs running besides the helper and the game.
    others: []const win.Process = &.{},
    /// Set to make asking for the running programs fail.
    processes_fail: bool = false,
    /// Ports in use.
    ports: []const PortUse = &.{},
    /// A TCP port nothing ever accepts connections on.
    refuses: ?u16 = null,
    /// How long after the helper starts the dispatch and login servers accept connections.
    ready_after: i64 = 600,
    /// Set to make the helper end by itself this long after it starts, with this exit code.
    helper_ends: ?struct { after: i64, code: u32 } = null,
    /// A helper left running by an earlier `run`: it ends when its stop event is signalled.
    leftover_helper: ?u32 = null,
    /// Set to make the helper ignore its stop event, so it has to be closed.
    ignores_stop: bool = false,
    elevation: win.Elevation = .started,
    /// When the game starts and closes, counted from the launch. Null: never.
    game_starts_after: ?i64 = 5_000,
    game_closes_after: ?i64 = 60_000,
    /// Keys pressed, each at a time counted from the launch.
    keys: []const Key = &.{},
    /// String values in `HKEY_CURRENT_USER`: an entry answers a look under any key its `key` starts with.
    registry: []const RegValue = &.{},
    /// The drive letters Windows has.
    drive_letters: []const u8 = "",
    /// Set to pretend Node.js isn't on PATH. Anything else is found.
    no_node: bool = false,
    /// The full paths of programs in PATH folders, in PATH order, for `pathMatches`.
    path_programs: []const []const u8 = &.{},
    smart_app_control: win.SmartAppControl = .off,
    /// What `fileVersion` says of any file; null: it has none (`error.NoVersion`).
    file_version: ?[]const u8 = null,
    /// The wall clock when `clock` is 0: 2026-10-22 18:45:10 UTC.
    unix_now: i64 = 1_792_694_710,
    /// Local time is UTC plus this, so the fake's local start time is 2026-10-22 14:45:10.
    utc_offset: i64 = -4 * 3600,
    /// Called once when the game is launched, e.g. to write files the server makes while
    /// someone plays.
    on_launch: ?struct { context: *anyopaque, call: *const fn (context: *anyopaque) anyerror!void } = null,
    /// Called once, the first time the process list no longer has the game after it closed.
    on_game_close: ?struct { context: *anyopaque, call: *const fn (context: *anyopaque) anyerror!void } = null,
    /// Called on every sleep, after the clock moves, e.g. to rewrite a file the server is saving.
    on_sleep: ?struct { context: *anyopaque, call: *const fn (context: *anyopaque) void } = null,
    game_close_seen: bool = false,
    /// While the game runs and the clock is inside one of these, counted from the launch, the
    /// game has its audio files (any path with `\Full\` in it) open.
    audio_open: []const Span = &.{},
    /// Programs that always have every file open, besides the game.
    other_users: []const u32 = &.{},
    /// Set to make asking who has a file open fail.
    file_users_fail: bool = false,
    /// Called once each, in order, when the clock reaches its time counted from the launch.
    moments: []const Moment = &.{},

    // What happened.
    helper_started_at: ?i64 = null,
    helper_window: ?win.Window = null,
    helper_argv: []const []const u8 = &.{},
    helper_ended_at: ?i64 = null,
    helper_code: u32 = 0,
    leftover_ended: bool = false,
    launched_at: ?i64 = null,
    events: usize = 0,
    signals: usize = 0,
    terminated: usize = 0,
    folders_opened: usize = 0,
    /// The folder last opened, and the file selected in it.
    folder_opened: []const u8 = "",
    selected: ?[]const u8 = null,
    /// The web page last opened.
    url_opened: ?[]const u8 = null,
    next_key: usize = 0,
    /// The path `fileUsers` was last asked about.
    looked_at: []const u8 = "",
    /// Where `looked_at` points: the path is kept here, cut at its length, so it outlives the caller's allocator.
    looked_buffer: [512]u8 = undefined,
    next_moment: usize = 0,
    /// The job `repeat` was given, and the clock time of its next call.
    job: ?Job = null,
    job_ms: i64 = 0,
    job_next: i64 = 0,

    pub const helper_pid: u32 = 4000;
    pub const game_pid: u32 = 4100;
    pub const PortUse = struct { protocol: win.Protocol, port: u16, pid: u32 };
    pub const Key = struct { at: i64, key: u8 };
    pub const Span = struct { from: i64, to: i64 };
    pub const Moment = struct { at: i64, context: *anyopaque, call: *const fn (context: *anyopaque) anyerror!void };
    pub const RegValue = struct { key: []const u8, value: []const u8, data: []const u8 };

    pub fn system(self: *FakeSystem) System {
        return .{ .context = self, .vtable = &vtable };
    }

    const vtable: System.VTable = .{
        .processes = processes,
        .portUser = portUser,
        .accepts = accepts,
        .createEvent = createEvent,
        .signalEvent = signalEvent,
        .startHelper = startHelper,
        .exitCode = exitCode,
        .terminate = terminate,
        .runAsAdmin = runAsAdmin,
        .openFolder = openFolder,
        .openUrl = openUrl,
        .readKey = readKey,
        .now = now,
        .unixNow = unixNow,
        .localTime = localTime,
        .sleep = sleep,
        .registryStrings = registryStrings,
        .drives = drives,
        .onPath = onPath,
        .pathMatches = pathMatches,
        .smartAppControl = smartAppControl,
        .fileUsers = fileUsers,
        .fileVersion = fileVersion,
        .repeat = repeat,
        .stopRepeat = stopRepeat,
    };

    fn from(context: ?*anyopaque) *FakeSystem {
        return @ptrCast(@alignCast(context.?));
    }

    /// Moves the clock `ms` forward, stopping at each due moment and each multiple of the job's
    /// `ms` on the way, so a job and the moments see the clock at their own time. A moment due at
    /// the same time as the job comes first.
    pub fn advance(self: *FakeSystem, ms: i64) void {
        const target = self.clock + ms;
        while (true) {
            const moment_at: ?i64 = if (self.launched_at != null and self.next_moment < self.moments.len)
                self.launched_at.? + self.moments[self.next_moment].at
            else
                null;
            const job_at: ?i64 = if (self.job != null) self.job_next else null;
            const moment_first = moment_at != null and (job_at == null or moment_at.? <= job_at.?);
            const at = (if (moment_first) moment_at else job_at) orelse break;
            if (at > target) break;
            self.clock = @max(self.clock, at);
            if (moment_first) {
                const moment = self.moments[self.next_moment];
                self.next_moment += 1;
                moment.call(moment.context) catch |err| std.debug.panic("a moment of the fake system failed: {s}", .{@errorName(err)});
            } else {
                const job = self.job.?;
                self.job_next += self.job_ms;
                job.call(job.context);
            }
        }
        self.clock = @max(self.clock, target);
    }

    pub fn helperRunning(self: *FakeSystem) bool {
        const started = self.helper_started_at orelse return false;
        if (self.helper_ended_at == null) if (self.helper_ends) |ends| {
            self.helper_ended_at = started + ends.after;
            self.helper_code = ends.code;
        };
        return if (self.helper_ended_at) |ended| self.clock < ended else true;
    }

    pub fn gameRunning(self: *FakeSystem) bool {
        const launched = self.launched_at orelse return false;
        const starts = self.game_starts_after orelse return false;
        if (self.clock < launched + starts) return false;
        return if (self.game_closes_after) |closes| self.clock < launched + closes else true;
    }

    fn processes(context: ?*anyopaque, allocator: std.mem.Allocator) anyerror![]win.Process {
        const self = from(context);
        if (self.processes_fail) return error.SystemResources;
        var list: std.ArrayList(win.Process) = .empty;
        try list.appendSlice(allocator, self.others);
        if (self.helperRunning()) try list.append(allocator, .{ .pid = helper_pid, .name = "ZZZPSTools.exe" });
        if (self.leftover_helper) |pid| if (!self.leftover_ended) try list.append(allocator, .{ .pid = pid, .name = "ZZZPSTools.exe" });
        if (self.gameRunning()) {
            try list.append(allocator, .{ .pid = game_pid, .name = "ZenlessZoneZeroBeta.exe" });
        } else if (self.launched_at) |launched| if (self.game_closes_after) |closes| {
            if (!self.game_close_seen and self.clock >= launched + closes) {
                self.game_close_seen = true;
                if (self.on_game_close) |hook| try hook.call(hook.context);
            }
        };
        return list.items;
    }

    fn portUser(context: ?*anyopaque, _: std.mem.Allocator, protocol: win.Protocol, port: u16) anyerror!?u32 {
        for (from(context).ports) |use| if (use.protocol == protocol and use.port == port) return use.pid;
        return null;
    }

    fn accepts(context: ?*anyopaque, port: u16) bool {
        const self = from(context);
        if (self.refuses == port) return false;
        return self.helperRunning() and self.clock >= self.helper_started_at.? + self.ready_after;
    }

    fn createEvent(context: ?*anyopaque, _: std.mem.Allocator, _: []const u8) anyerror!void {
        from(context).events += 1;
    }

    fn signalEvent(context: ?*anyopaque, _: std.mem.Allocator, _: []const u8) bool {
        const self = from(context);
        self.signals += 1;
        if (self.leftover_helper != null and !self.leftover_ended) {
            self.leftover_ended = true;
            return true;
        }
        if (!self.helperRunning()) return false;
        if (self.ignores_stop) return true;
        // The servers take a moment to shut down.
        self.helper_ended_at = self.clock + 200;
        self.helper_code = 0;
        return true;
    }

    fn startHelper(context: ?*anyopaque, allocator: std.mem.Allocator, argv: []const []const u8, _: []const u8, window: win.Window) anyerror!u32 {
        const self = from(context);
        self.helper_started_at = self.clock;
        self.helper_window = window;
        self.helper_argv = try allocator.dupe([]const u8, argv);
        return helper_pid;
    }

    fn exitCode(context: ?*anyopaque, pid: u32) ?u32 {
        const self = from(context);
        if (pid == helper_pid) return if (self.helperRunning()) null else self.helper_code;
        if (pid == self.leftover_helper) return if (self.leftover_ended) 0 else null;
        return 0;
    }

    fn terminate(context: ?*anyopaque, pid: u32) void {
        const self = from(context);
        self.terminated += 1;
        if (pid == helper_pid and self.helperRunning()) {
            self.helper_ended_at = self.clock;
            self.helper_code = 1;
        }
        if (pid == self.leftover_helper) self.leftover_ended = true;
    }

    fn runAsAdmin(context: ?*anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8) anyerror!win.Elevation {
        const self = from(context);
        if (self.elevation == .started) {
            self.launched_at = self.clock;
            if (self.on_launch) |hook| try hook.call(hook.context);
        }
        return self.elevation;
    }

    fn openFolder(context: ?*anyopaque, allocator: std.mem.Allocator, folder: []const u8, select: ?[]const u8) void {
        const self = from(context);
        self.folders_opened += 1;
        self.folder_opened = allocator.dupe(u8, folder) catch "";
        self.selected = if (select) |file| allocator.dupe(u8, file) catch null else null;
    }

    fn openUrl(context: ?*anyopaque, _: std.mem.Allocator, url: []const u8) void {
        from(context).url_opened = url;
    }

    fn readKey(context: ?*anyopaque, ms: u32) ?u8 {
        const self = from(context);
        if (self.launched_at) |launched| if (self.next_key < self.keys.len) {
            const key = self.keys[self.next_key];
            if (launched + key.at <= self.clock + ms) {
                self.advance(@max(0, launched + key.at - self.clock));
                self.next_key += 1;
                return key.key;
            }
        };
        self.advance(ms);
        return null;
    }

    fn now(context: ?*anyopaque) i64 {
        return from(context).clock;
    }

    fn unixNow(context: ?*anyopaque) i64 {
        const self = from(context);
        return self.unix_now + @divFloor(self.clock, 1000);
    }

    fn localTime(context: ?*anyopaque, unix_seconds: i64) log.Time {
        return win.utcTime(unix_seconds + from(context).utc_offset);
    }

    fn sleep(context: ?*anyopaque, ms: u32) void {
        const self = from(context);
        self.advance(ms);
        if (self.on_sleep) |hook| hook.call(hook.context);
    }

    fn registryStrings(context: ?*anyopaque, allocator: std.mem.Allocator, key: []const u8, value: []const u8) anyerror![]const []const u8 {
        var found: std.ArrayList([]const u8) = .empty;
        for (from(context).registry) |entry| {
            if (std.ascii.startsWithIgnoreCase(entry.key, key) and std.ascii.eqlIgnoreCase(entry.value, value)) try found.append(allocator, entry.data);
        }
        return found.items;
    }

    fn drives(context: ?*anyopaque, _: std.mem.Allocator) anyerror![]const u8 {
        return from(context).drive_letters;
    }

    fn onPath(context: ?*anyopaque, _: std.mem.Allocator, name: []const u8) bool {
        return !(from(context).no_node and std.mem.eql(u8, name, "node.exe"));
    }

    fn pathMatches(context: ?*anyopaque, allocator: std.mem.Allocator, name: []const u8) anyerror![]const []const u8 {
        var found: std.ArrayList([]const u8) = .empty;
        for (from(context).path_programs) |path| {
            if (std.ascii.eqlIgnoreCase(std.fs.path.basename(path), name)) try found.append(allocator, path);
        }
        return found.items;
    }

    fn smartAppControl(context: ?*anyopaque) win.SmartAppControl {
        return from(context).smart_app_control;
    }

    fn fileVersion(context: ?*anyopaque, allocator: std.mem.Allocator, _: []const u8) anyerror![]const u8 {
        return allocator.dupe(u8, from(context).file_version orelse return error.NoVersion);
    }

    fn fileUsers(context: ?*anyopaque, allocator: std.mem.Allocator, path: []const u8) anyerror![]u32 {
        const self = from(context);
        const kept = @min(path.len, self.looked_buffer.len);
        @memcpy(self.looked_buffer[0..kept], path[0..kept]);
        self.looked_at = self.looked_buffer[0..kept];
        if (self.file_users_fail) return error.SystemResources;
        var list: std.ArrayList(u32) = .empty;
        try list.appendSlice(allocator, self.other_users);
        if (self.gameRunning() and std.mem.indexOf(u8, path, "\\Full\\") != null) {
            const launched = self.launched_at.?;
            for (self.audio_open) |span| {
                if (self.clock >= launched + span.from and self.clock < launched + span.to) {
                    try list.append(allocator, game_pid);
                    break;
                }
            }
        }
        return list.items;
    }

    fn repeat(context: ?*anyopaque, job: Job, ms: u32) anyerror!void {
        const self = from(context);
        if (self.job != null) return error.AlreadyRepeating;
        self.job = job;
        self.job_ms = ms;
        self.job_next = self.clock + ms;
    }

    fn stopRepeat(context: ?*anyopaque) void {
        from(context).job = null;
    }
};

/// Live audio left in the beta at `game_folder`, as a `run` that crashed leaves it: a beta
/// sound-effect file, a copy of the live one in `live-audio`, the beta's store, and the live
/// file swapped in.
pub fn leaveLiveAudioIn(allocator: std.mem.Allocator, io: std.Io, game_folder: []const u8) !liveaudio.Paths {
    const p = try liveaudio.paths(allocator, game_folder, "ZenlessZoneZeroBeta.exe");
    const rel = "Windows\\Full\\SoundBank_SFX_0.pck";
    for ([_][2][]const u8{ .{ p.streaming, "beta sfx" }, .{ p.live_sa, "live sfx" } }) |file| {
        const full = try std.fs.path.join(allocator, &.{ file[0], rel });
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(full).?);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = file[1] });
    }
    try liveaudio.makeStore(allocator, io, p);
    _ = try liveaudio.swapIn(allocator, io, p);
    return p;
}

/// A live audio copy in the beta at `game_folder`, as turning live audio off leaves it: the live
/// game's two audio files (20 bytes in all), and the beta's store.
pub fn writeLiveCopy(allocator: std.mem.Allocator, io: std.Io, game_folder: []const u8) !liveaudio.Paths {
    const p = try liveaudio.paths(allocator, game_folder, "ZenlessZoneZeroBeta.exe");
    for ([_][3][]const u8{
        .{ p.live_sa, "Windows\\Full\\SoundBank_SFX_0.pck", "live sfx" },
        .{ p.live_pers, "Windows\\Full\\En\\SoundBank_En_0.pck", "live english" },
        .{ p.beta, "Windows\\Full\\SoundBank_SFX_0.pck", "beta sfx" },
    }) |file| {
        const full = try std.fs.path.join(allocator, &.{ file[0], file[1] });
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(full).?);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = file[2] });
    }
    return p;
}

/// The beta's sound-effect file that `leaveLiveAudioIn` swapped.
pub fn liveAudioSfx(allocator: std.mem.Allocator, io: std.Io, p: liveaudio.Paths) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(allocator, &.{ p.streaming, "Windows\\Full\\SoundBank_SFX_0.pck" }), allocator, .unlimited);
}

/// `resources.assets` text from which Zift reads `version`.
pub fn resources(allocator: std.mem.Allocator, version: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "....app_version {{\"DispatchVersion\":\"{s}\"}}....", .{version});
}

/// A pretend CN Beta game folder at `path` that Zift detects as `version`.
pub fn writeGame(allocator: std.mem.Allocator, io: std.Io, path: []const u8, version: []const u8) !void {
    var dir = try std.Io.Dir.cwd().createDirPathOpen(io, path, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "ZenlessZoneZeroBeta.exe", .data = "pretend game" });
    try dir.createDirPath(io, "ZenlessZoneZeroBeta_Data");
    try dir.writeFile(io, .{ .sub_path = "ZenlessZoneZeroBeta_Data/resources.assets", .data = try resources(allocator, version) });
}

/// A pretend CN Beta game folder at `path` (`writeGame`) whose `GameAssembly.dll` holds
/// `game_assembly`, for the servers that pin it (`clientpin`).
pub fn writeKaysanGame(allocator: std.mem.Allocator, io: std.Io, path: []const u8, version: []const u8, game_assembly: []const u8) !void {
    try writeGame(allocator, io, path, version);
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "GameAssembly.dll", .data = game_assembly });
}

/// Gives the pretend game at `path` some game data and the game's own file list,
/// `pkg_version`, naming each file with its size and MD5, as a real client has.
pub fn addFileList(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !void {
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    try dir.createDirPath(io, "ZenlessZoneZeroBeta_Data/StreamingAssets");
    try dir.writeFile(io, .{ .sub_path = "ZenlessZoneZeroBeta_Data/StreamingAssets/data.blk", .data = "pretend game data" });
    var list: std.Io.Writer.Allocating = .init(allocator);
    for ([_][]const u8{ "ZenlessZoneZeroBeta.exe", "ZenlessZoneZeroBeta_Data/resources.assets", "ZenlessZoneZeroBeta_Data/StreamingAssets/data.blk" }) |name| {
        const data = try dir.readFileAlloc(io, name, allocator, .limited(1024 * 1024));
        var digest: [std.crypto.hash.Md5.digest_length]u8 = undefined;
        std.crypto.hash.Md5.hash(data, &digest, .{});
        try list.writer.print("{{\"remoteName\":\"{s}\",\"md5\":\"{s}\",\"fileSize\":{d}}}\n", .{ name, &std.fmt.bytesToHex(digest, .lower), data.len });
    }
    try dir.writeFile(io, .{ .sub_path = "pkg_version", .data = list.written() });
}

/// A `.ziff` at `path` that changes a pretend game from `from` to `to`.
pub fn writeUpdate(allocator: std.mem.Allocator, io: std.Io, path: []const u8, from: []const u8, to: []const u8) !void {
    try zift.testing.writeZiff(allocator, io, path, .{
        .source_version = from,
        .target_version = to,
        .files = &.{.{ .path = "ZenlessZoneZeroBeta_Data/resources.assets", .data = try resources(allocator, to) }},
    });
}

/// A real `.ziff` at `path` (made as Zift's own creation does) that changes a pretend game from
/// `from` to `to`, and also changes `extra` files from their `old` to their `new` content.
pub fn writeDeltaUpdate(allocator: std.mem.Allocator, io: std.Io, path: []const u8, from: []const u8, to: []const u8, extra: []const zift.testing.Changed) !void {
    var files: std.ArrayList(zift.testing.Changed) = .empty;
    try files.append(allocator, .{ .path = "ZenlessZoneZeroBeta_Data/resources.assets", .old = try resources(allocator, from), .new = try resources(allocator, to) });
    try files.appendSlice(allocator, extra);
    try zift.testing.writeDelta(allocator, io, path, .{ .source_version = from, .target_version = to, .files = files.items });
}

/// `count` copies of `line`: content an update can patch.
pub fn repeated(allocator: std.mem.Allocator, line: []const u8, count: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    for (0..count) |_| try out.writer.writeAll(line);
    return out.toOwnedSlice();
}

/// An hdiff package at `path` that updates a pretend game (`writeGame` + `addFileList`) from
/// `from` to `to`: it patches `resources.assets`, rewrites `StreamingAssets/data.blk` whole,
/// and its `pkg_version` lists the exe, `resources.assets` and `data.blk`. A path ending in
/// `.zip` makes a ZIP, anything else a `.tar.zst`. Its `version_info` says `to`.
pub fn writePackage(allocator: std.mem.Allocator, io: std.Io, path: []const u8, from: []const u8, to: []const u8) !void {
    try zift.testing.writeHdiffPackage(allocator, io, path, try packageSpec(allocator, path, from, to));
}

/// What `writePackage` writes at `path`, for a test that changes a part of it first (no
/// `version_info`, another `pkg_version`, ...) and writes it with `zift.testing.writeHdiffPackage`.
pub fn packageSpec(allocator: std.mem.Allocator, path: []const u8, from: []const u8, to: []const u8) !zift.testing.HdiffPackage {
    const patches = try allocator.alloc(zift.testing.Patch, 1);
    patches[0] = .{
        .path = "ZenlessZoneZeroBeta_Data/resources.assets",
        .old = try resources(allocator, from),
        .new = try resources(allocator, to),
    };
    const files = try allocator.alloc(zift.testing.File, 1);
    files[0] = .{
        .path = "ZenlessZoneZeroBeta_Data/StreamingAssets/data.blk",
        .data = try std.fmt.allocPrint(allocator, "pretend game data {s}", .{to}),
    };
    return .{
        .format = if (std.ascii.endsWithIgnoreCase(path, ".zip")) .zip else .tar_zstd,
        .patches = patches,
        .files = files,
        .unchanged = &.{.{ .path = "ZenlessZoneZeroBeta.exe", .data = "pretend game" }},
        .version_info = to,
    };
}

/// Writes at `package_path` the package `writePackage` would, except that `resources.assets` grows
/// by the update, and applies it to the pretend game at `game_path` as far as a crash during its
/// swap would (`zift.testing.stopPackageSwapPartWay`). The half-swapped game then fits the package
/// neither way: `resources.assets` is the new file, or the old one made another size, as in a game
/// that isn't what the package starts from. Checking it against the package would refuse it;
/// finishing the swap doesn't need to.
pub fn cutShortSwap(allocator: std.mem.Allocator, io: std.Io, game_path: []const u8, package_path: []const u8, from: []const u8, to: []const u8) !void {
    var spec = try packageSpec(allocator, package_path, from, to);
    const patches = try allocator.alloc(zift.testing.Patch, 1);
    patches[0] = spec.patches[0];
    patches[0].new = try std.mem.concat(allocator, u8, &.{ spec.patches[0].new, " (grown by the update)" });
    spec.patches = patches;
    try zift.testing.writeHdiffPackage(allocator, io, package_path, spec);
    try zift.testing.stopPackageSwapPartWay(allocator, io, package_path, game_path);

    var game = try std.Io.Dir.cwd().openDir(io, game_path, .{});
    defer game.close(io);
    const assets = "ZenlessZoneZeroBeta_Data/resources.assets";
    const found = try game.readFileAlloc(io, assets, allocator, .limited(1024 * 1024));
    if (std.mem.eql(u8, found, patches[0].old)) {
        try game.writeFile(io, .{ .sub_path = assets, .data = try std.mem.concat(allocator, u8, &.{ found, " (not what the package starts from)" }) });
    }
}

/// One row of a file list (`pkg_version`) naming `path` as holding `data`.
pub fn manifestRow(allocator: std.mem.Allocator, path: []const u8, data: []const u8) ![]u8 {
    var digest: [std.crypto.hash.Md5.digest_length]u8 = undefined;
    std.crypto.hash.Md5.hash(data, &digest, .{});
    return std.fmt.allocPrint(allocator, "{{\"remoteName\":\"{s}\",\"md5\":\"{s}\",\"fileSize\":{d}}}\n", .{ path, &std.fmt.bytesToHex(digest, .lower), data.len });
}

/// The voice-pack file `writeVoicePackage` patches.
pub const voice_file = "ZenlessZoneZeroBeta_Data/Persistent/Audio/Voice.pck";

/// `writePackage` plus a voice-pack file, `voice_file`, patched from "old voice" to "new voice"
/// and listed in the package's `Audio_Chinese_pkg_version` instead of `pkg_version`. A game made
/// with `writeGame` + `addFileList` doesn't have it, so it's a voice misfit ("missing").
pub fn writeVoicePackage(allocator: std.mem.Allocator, io: std.Io, path: []const u8, from: []const u8, to: []const u8) !void {
    try zift.testing.writeHdiffPackage(allocator, io, path, .{
        .format = if (std.ascii.endsWithIgnoreCase(path, ".zip")) .zip else .tar_zstd,
        .patches = &.{
            .{
                .path = "ZenlessZoneZeroBeta_Data/resources.assets",
                .old = try resources(allocator, from),
                .new = try resources(allocator, to),
            },
            .{ .path = voice_file, .old = "old voice", .new = "new voice" },
        },
        .files = &.{.{
            .path = "ZenlessZoneZeroBeta_Data/StreamingAssets/data.blk",
            .data = try std.fmt.allocPrint(allocator, "pretend game data {s}", .{to}),
        }},
        .unchanged = &.{.{ .path = "ZenlessZoneZeroBeta.exe", .data = "pretend game" }},
        .voice = &.{voice_file},
        .version_info = to,
    });
}

/// A voice-pack package at `path` for the pretend game at `version`: it patches only
/// `voice_file`, from "old voice" to "new voice" (listed in its `Audio_Chinese_pkg_version`), and
/// neither states nor changes the version (no `version_info`, `resources.assets` untouched), so
/// the game stays at `version`. Its `pkg_version`, which goes into the game whole, lists the
/// game's other files as they are, with `data_blk` in `StreamingAssets/data.blk` ("pretend game
/// data" after `addFileList`, "pretend game data <to>" after `writePackage`). The game needs
/// `voice_file` holding "old voice".
pub fn voicePackageSpec(allocator: std.mem.Allocator, path: []const u8, version: []const u8, data_blk: []const u8) !zift.testing.HdiffPackage {
    const unchanged = try allocator.alloc(zift.testing.File, 3);
    unchanged[0] = .{ .path = "ZenlessZoneZeroBeta.exe", .data = "pretend game" };
    unchanged[1] = .{ .path = "ZenlessZoneZeroBeta_Data/resources.assets", .data = try resources(allocator, version) };
    unchanged[2] = .{ .path = "ZenlessZoneZeroBeta_Data/StreamingAssets/data.blk", .data = data_blk };
    return .{
        .format = if (std.ascii.endsWithIgnoreCase(path, ".zip")) .zip else .tar_zstd,
        .patches = &.{.{ .path = voice_file, .old = "old voice", .new = "new voice" }},
        .unchanged = unchanged,
        .voice = &.{voice_file},
    };
}

extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, disposition: u32, flags: u32, template: ?*anyopaque) callconv(.winapi) std.os.windows.HANDLE;
extern "kernel32" fn CloseHandle(handle: std.os.windows.HANDLE) callconv(.winapi) i32;
extern "kernel32" fn LoadLibraryExW(name: [*:0]const u16, file: ?std.os.windows.HANDLE, flags: u32) callconv(.winapi) ?std.os.windows.HMODULE;
extern "kernel32" fn FreeLibrary(module: std.os.windows.HMODULE) callconv(.winapi) i32;

/// Opens the file at `path` the way a program that shares it with no one does, so Windows
/// refuses to delete it (or its folder) until `release`.
pub fn holdOpen(allocator: std.mem.Allocator, path: []const u8) !std.os.windows.HANDLE {
    return hold(allocator, path, 0);
}

/// Opens the file at `path` the way a program that lets others read it, but not delete it,
/// does: it can be read and copied, but Windows refuses to delete it until `release`.
pub fn holdUndeletable(allocator: std.mem.Allocator, path: []const u8) !std.os.windows.HANDLE {
    const file_share_read = 0x1;
    return hold(allocator, path, file_share_read);
}

/// Opens the file at `path` the way the game has its `Minimum.pck` open: others can read it and
/// write in it, but Windows refuses to delete or move it until `release`.
pub fn holdLikeGame(allocator: std.mem.Allocator, path: []const u8) !std.os.windows.HANDLE {
    const file_share_read_write = 0x3;
    return hold(allocator, path, file_share_read_write);
}

fn hold(allocator: std.mem.Allocator, path: []const u8, share: u32) !std.os.windows.HANDLE {
    const generic_read = 0x80000000;
    const open_existing = 3;
    const handle = CreateFileW(try std.unicode.utf8ToUtf16LeAllocZ(allocator, path), generic_read, share, null, open_existing, 0, null);
    if (handle == std.os.windows.INVALID_HANDLE_VALUE) return error.CantHoldOpen;
    return handle;
}

pub fn release(handle: std.os.windows.HANDLE) void {
    _ = CloseHandle(handle);
}

/// Maps the program file at `path` the way Windows maps a running program's file: it can be
/// read and renamed, but Windows refuses to open it for writing or delete it until
/// `releaseProgram`.
pub fn holdLikeRunningProgram(allocator: std.mem.Allocator, path: []const u8) !std.os.windows.HMODULE {
    const load_library_as_image_resource = 0x20;
    return LoadLibraryExW(try std.unicode.utf8ToUtf16LeAllocZ(allocator, path), null, load_library_as_image_resource) orelse error.CantHoldOpen;
}

pub fn releaseProgram(module: std.os.windows.HMODULE) void {
    _ = FreeLibrary(module);
}

/// Puts `nanoka`'s manifest and seven lists at their addresses, the details of the sample server's two
/// rotations (690491 and 61001), and nanoka's pictures for agent 1991, the boss and the six attributes
/// only. The addresses are made with the fake's allocator, which must outlive it.
pub fn addNanoka(fake: *net.Fake) !void {
    try fake.put(nanoka_site.manifest_url, nanoka.manifest);
    const version = try nanoka_site.latest(fake.allocator, nanoka.manifest);
    inline for (.{
        .{ nanoka_site.List.noun, nanoka.noun },
        .{ nanoka_site.List.character, nanoka.character },
        .{ nanoka_site.List.weapon, nanoka.weapon },
        .{ nanoka_site.List.equipment, nanoka.equipment },
        .{ nanoka_site.List.bangboo, nanoka.bangboo },
        .{ nanoka_site.List.boss, nanoka.boss },
        .{ nanoka_site.List.shiyu, nanoka.shiyu },
    }) |entry| try fake.put(try nanoka_site.listUrl(fake.allocator, version, entry[0]), entry[1]);
    try fake.put(try nanoka_site.detailsUrl(fake.allocator, version, .deadly_assault, 690491), nanoka.details_690491);
    try fake.put(try nanoka_site.detailsUrl(fake.allocator, version, .shiyu, 61001), nanoka.details_61001);
    for ([_][]const u8{ "IconRoleSelect99", "Monster_TestGolem" }) |name| try fake.put(try nanoka_site.pictureUrl(fake.allocator, name), nanoka.webp);
    for (gameinfo.attributes) |name| {
        try fake.put(try nanoka_site.pictureUrl(fake.allocator, try nanoka_site.attributePicture(fake.allocator, name)), nanoka.webp);
    }
}

/// nanoka's lists of rotations with only the sample build's two, for tests that aren't about the others.
pub fn onlyBuildRotations(fake: *net.Fake) !void {
    const version = try nanoka_site.latest(fake.allocator, nanoka.manifest);
    try fake.put(try nanoka_site.listUrl(fake.allocator, version, .boss), nanoka.build_boss);
    try fake.put(try nanoka_site.listUrl(fake.allocator, version, .shiyu), nanoka.build_shiyu);
}

/// Puts `gachabase`'s pages for agent 1011, W-Engine 14164, disc set 328 and Bangboo 54001, each with its
/// picture, and agent 1991's page with no picture yet. Every other page is a 404.
pub fn addGachabase(fake: *net.Fake) !void {
    inline for (.{
        .{ "agents/1011", "madeup1011.png" },
        .{ "w-engines/14164", "madeup14164.png" },
        .{ "drive-discs/32800", "madeup32800.png" },
        .{ "bangboo/54001", "madeup54001.png" },
    }) |entry| {
        try fake.put(gachabase.page_address ++ entry[0], gachabase.page(entry[1]));
        try fake.put(gachabase.picture(entry[1]), gachabase.png);
    }
    try fake.put(gachabase.page_address ++ "agents/1991", gachabase.no_picture_page);
}

/// Made-up copies of zzz.gachabase.net's page heads, and pictures (a PNG's first bytes, then anything).
pub const gachabase = struct {
    pub const page_address = "https://" ++ gachabase_site.site ++ "/";
    pub const png = "\x89PNG\r\n\x1a\nmade up picture";
    pub const no_picture_page =
        \\<!DOCTYPE html><html><head><meta property="og:title" content="Zed Made"/></head><body></body></html>
    ;

    /// A page whose `og:image` leads to `picture(asset)`.
    pub fn page(comptime asset: []const u8) []const u8 {
        return "<!DOCTYPE html><html><head><meta property=\"og:title\" content=\"Made Up\"/>" ++
            "<meta property=\"og:image\" content=\"https://i.gachabase.net/MADEUPSIGNATURE/q:50/f:webp/plain/zzz/assets/" ++ asset ++ "\"/>" ++
            "</head><body></body></html>";
    }

    /// Where a page's picture is downloaded from.
    pub fn picture(comptime asset: []const u8) []const u8 {
        return "https://cdn.gachabase.net/zzz/assets/" ++ asset;
    }
};

/// Made-up copies of zzz.nanoka.cc's shapes (names, IDs and values invented).
pub const nanoka = struct {
    pub const manifest =
        \\{"gi":{"latest":"1"},"zzz":{"latest":"9.9.9+1"}}
    ;
    pub const noun =
        \\{"2000001":{"name":"Test Barrier","title":"","desc":"Lowers <color=#FFFFFF>HP</color>.","skill":""}}
    ;
    pub const character =
        \\{"1011":{"en":"Testa","rank":4,"type":2,"element":203,"icon":"IconRole01","skin":{"3110110":{"name":"Testa: Plain"},"3110111":{"name":"AvatarSkin_Testa_Name_000"}}},
        \\ "1021":{"en":"Agent_1021_Name","rank":3,"type":7,"element":999,"skin":{}},
        \\ "1991":{"en":"Zed Made","rank":2,"type":1,"element":201,"icon":"IconRole99","skin":{}}}
    ;
    pub const weapon =
        \\{"14164":{"en":"Made Up Edge","rank":2,"type":6,"icon":"UI/Test/Weapon_B_Test.png"},
        \\ "14165":{"en":"TBD","rank":4,"type":1,"icon":"UI/Test/Weapon_S_Test.png"}}
    ;
    pub const equipment =
        \\{"32800":{"icon":"UI/Test/SuitTestVoice.png","en":{"name":"Test Voice","desc2":"ATK +10%","desc4":"Gain <color=#FFFFFF>Astral</color>."}}}
    ;
    pub const bangboo =
        \\{"54001":{"en":"Testboo","rank":4,"icon":"UI/Test/BangbooGarageRole99.png"}}
    ;
    pub const boss =
        \\{"99001":{"sort":9,"zone_type":1,"en":"Trial","live_begin":"2026-01-01 04:00:00","live_end":"2026-01-15 03:59:59"},
        \\ "690491":{"sort":1,"zone_type":1,"en":"Made Up Assault","live_begin":"2026-02-01 04:00:00","live_end":"2026-02-15 03:59:59"}}
    ;
    pub const shiyu =
        \\{"98001":{"sort":2,"en":"Stable Node"},
        \\ "98002":{"sort":1,"en":"Quiet Node"},
        \\ "61001":{"sort":3,"en":"Made Up Defense"}}
    ;
    /// `boss` and `shiyu` with only the sample build's rotations: 690491, long over, and 61001, always there.
    pub const build_boss =
        \\{"690491":{"sort":1,"zone_type":1,"en":"Made Up Assault","live_begin":"2026-02-01 04:00:00","live_end":"2026-02-15 03:59:59"}}
    ;
    pub const build_shiyu =
        \\{"61001":{"sort":3,"en":"Made Up Defense"}}
    ;
    /// A Deadly Assault rotation with a normal mode (its own id) and a hard one.
    pub const details_99001 =
        \\{"id":99001,"name":"Trial","begin_time":"2030-01-01 04:00:00","end_time":"2030-01-15 03:59:59",
        \\ "boss_adjust":{"1001":{"hp":1200,"atk":1,"points":1},"1002":{"hp":5000,"atk":1,"points":1},
        \\  "1301":{"hp":3600,"atk":1,"points":1},"1302":{"hp":10000,"atk":1,"points":1},"400101":{"hp":1,"atk":1,"points":1}},
        \\ "modes":[
        \\  {"id":99002,"zone_type":2,"zone":{"990021":{"name":"Hard Zone","monster_level":80,
        \\    "layer_buff":{"9201":{"title":"Hard Mode","desc":"Enemies are <color=#FFFFFF>stronger</color>."}},
        \\    "selectable_buff":{},"s_rank_goal":30000,"a_rank_goal":20000,"b_rank_goal":10000,
        \\    "layer_room":{"1":{"monster_list":{"1":{"id":1,"name":"Test Golem","image":"UI/Test/Monster_TestGolem.png",
        \\      "element":{"ice":-1,"fire":1,"electric":1,"ether":0,"physical":0,"wind":0},"stats":{"hp":1000000.4}}}}}}}},
        \\  {"id":99001,"zone_type":1,"zone":{
        \\   "990011":{"name":"Zone One","monster_level":70,
        \\    "layer_buff":{"9101":{"title":"TBD","desc":"Hidden title."},"9102":{"title":"Made Up Rule","desc":"Plain rule."}},
        \\    "selectable_buff":{"701":{"title":"Pick A","desc":"First."},"702":{"title":"Pick B","desc":"Second."}},
        \\    "s_rank_goal":20000,"a_rank_goal":14000,"b_rank_goal":6000,
        \\    "layer_room":{"1":{"monster_list":{"1":{"id":1,"name":"Test Golem","image":"UI/Test/Monster_TestGolem.png","monster_level":70,
        \\      "element":{"ice":-1,"fire":1,"electric":1,"ether":0,"physical":0,"wind":0},"stats":{"hp":1000000.4}}}}}},
        \\   "990012":{"name":"Zone Two","monster_level":71,"layer_buff":{},
        \\    "selectable_buff":{"702":{"title":"Pick B","desc":"Second."},"703":{"title":"Pick C","desc":"Third."}},
        \\    "s_rank_goal":1,"a_rank_goal":1,"b_rank_goal":1,
        \\    "layer_room":{"1":{"monster_list":{"1":{"id":2,"name":"Test Husk","image":"UI/Test/Monster_TestHusk.png",
        \\      "element":{},"stats":{"hp":2000}}}}}},
        \\   "990013":{"name":"Zone Three","monster_level":72,"layer_buff":{},"selectable_buff":{},
        \\    "layer_room":{"1":{"monster_list":{"1":{"id":3,"name":"Test Shade","image":"UI/Test/Monster_TestShade.png",
        \\      "stats":{"hp":3000}}}}}}}}]}
    ;
    /// A Deadly Assault rotation whose modes are both copies (neither has its id), told apart by `zone_type`.
    pub const details_99054 =
        \\{"id":99054,"name":"Copied Trial","zone_type":1002,
        \\ "boss_adjust":{"1001":{"hp":20000,"atk":1,"points":1},"1301":{"hp":50000,"atk":1,"points":1}},
        \\ "modes":[
        \\  {"id":990542,"zone_type":1002,"zone":{"9905420":{"name":"Hard Zone","layer_room":{"1":{"monster_list":{"1":{"name":"Test Golem","stats":{"hp":1000}}}}}}}},
        \\  {"id":990541,"zone_type":1001,"zone":{"9905410":{"name":"Zone One","layer_room":{"1":{"monster_list":{"1":{"name":"Test Golem","stats":{"hp":1000}}}}}}}}]}
    ;
    /// A Shiyu Defense rotation of 5 floors; the top one splits into three rooms with their own buffs.
    pub const details_98001 =
        \\{"id":98001,"name":"Stable Node","begin_time":"2030-02-01 04:00:00","end_time":"2030-02-15 03:59:59","zone":{
        \\ "1":{"name":"Floor 1","stage_num":1,"monster_level":10,"layer_buff":{"1":{"title":"One","desc":"a"}},"layer_room":{"1":{"monster_list":{"1":{"name":"Test Mote","image":"UI/Test/Monster_TestMote.png","stats":{"hp":100}}}}}},
        \\ "2":{"name":"Floor 2","stage_num":2,"monster_level":20,"layer_buff":{},"layer_room":{}},
        \\ "3":{"name":"Floor 3","stage_num":3,"monster_level":30,"layer_buff":{},"layer_room":{}},
        \\ "4":{"name":"Floor 4","stage_num":4,"monster_level":40,"layer_buff":{},"layer_room":{}},
        \\ "5":{"name":"Floor 5","stage_num":5,"monster_level":50,"layer_buff":{},"layer_room":{},"child":[
        \\  {"name":"Room 1","monster_level":55,"layer_buff":{"801":{"title":"Shared A","desc":"Shared one."},"802":{"title":"Shared B","desc":"Shared two."},"811":{"title":"Own One","desc":"Own <color=#FFFFFF>one</color>."}},
        \\   "layer_room":{"1":{"monster_list":{"1":{"name":"Test Wisp","image":"UI/Test/Monster_TestWisp.png","element":{"fire":1,"ice":-1},"stats":{"hp":52688086}}}}}},
        \\  {"name":"Room 2","monster_level":56,"layer_buff":{"801":{"title":"Shared A","desc":"Shared one."},"802":{"title":"Shared B","desc":"Shared two."},"812":{"title":"Own Two","desc":"Own two."}},
        \\   "layer_room":{"1":{"monster_list":{"1":{"name":"Test Wisp","image":"UI/Test/Monster_TestWisp.png","stats":{"hp":52688086}}}}}},
        \\  {"name":"Room 3","monster_level":57,"layer_buff":{"801":{"title":"Shared A","desc":"Shared one."},"802":{"title":"Shared B","desc":"Shared two."},"813":{"title":"Own Three","desc":"Own three."}},
        \\   "layer_room":{"1":{"monster_list":{"1":{"name":"Test Wisp","image":"UI/Test/Monster_TestWisp.png","stats":{"hp":52688086}}}}}}]}}}
    ;
    /// A Shiyu Defense rotation whose top floor names its rooms by number (one as text, one that isn't
    /// there): they're entries beside it, with its floor's number.
    pub const details_98005 =
        \\{"id":98005,"name":"Numbered Node","zone":{
        \\ "4":{"name":"Floor 4","stage_num":4,"monster_level":40,"layer_buff":{},"layer_room":{},"child":[]},
        \\ "5":{"name":"Floor 5","stage_num":5,"monster_level":50,"layer_buff":{"811":{"title":"Own One","desc":"Own one."}},"layer_room":{},"child":[51,"52",53]},
        \\ "51":{"name":"Room 1","stage_num":5,"monster_level":55,"child":[],
        \\  "layer_buff":{"811":{"title":"Own One","desc":"Own one."},"801":{"title":"Shared A","desc":"Shared one."}},
        \\  "layer_room":{"1":{"monster_list":{"1":{"name":"Test Wisp","stats":{"hp":700}}}}}},
        \\ "52":{"name":"Room 2","stage_num":5,"monster_level":56,"child":[],
        \\  "layer_buff":{"812":{"title":"Own Two","desc":"Own two."},"801":{"title":"Shared A","desc":"Shared one."}},
        \\  "layer_room":{"1":{"monster_list":{"1":{"name":"Test Mote","stats":{"hp":800}}}}}}}}
    ;
    /// A Shiyu Defense rotation of 7 floors; the top one has two rooms and one shared buff.
    pub const details_98002 =
        \\{"id":98002,"name":"Quiet Node","begin_time":"2030-03-01 04:00:00","end_time":"2030-03-15 03:59:59","zone":{
        \\ "1":{"name":"Floor 1","stage_num":1,"layer_buff":{},"layer_room":{}},
        \\ "2":{"name":"Floor 2","stage_num":2,"layer_buff":{},"layer_room":{}},
        \\ "3":{"name":"Floor 3","stage_num":3,"layer_buff":{},"layer_room":{}},
        \\ "4":{"name":"Floor 4","stage_num":4,"layer_buff":{},"layer_room":{}},
        \\ "5":{"name":"Floor 5","stage_num":5,"layer_buff":{},"layer_room":{}},
        \\ "6":{"name":"Floor 6","stage_num":6,"layer_buff":{},"layer_room":{}},
        \\ "7":{"name":"Floor 7","stage_num":7,"monster_level":60,"layer_buff":{"901":{"title":"TBD","desc":"Floor rule."}},"layer_room":{
        \\  "1":{"monster_list":{"1":{"name":"Test Mote","image":"UI/Test/Monster_TestMote.png","stats":{"hp":900.7}},"2":{"name":"Test Mite","image":"UI/Test/Monster_TestMite.png","stats":{"hp":800}}}},
        \\  "2":{"monster_list":{"1":{"name":"Test Wisp","image":"UI/Test/Monster_TestWisp.png","stats":{"hp":700}}}}}}}}
    ;
    /// The sample server's Deadly Assault zone 6904911: one mode, one stage, its boss the Test Golem.
    pub const details_690491 =
        \\{"id":690491,"name":"Made Up Assault","begin_time":"2030-04-01 04:00:00","end_time":"2030-04-15 03:59:59",
        \\ "boss_adjust":{"1001":{"hp":10000,"atk":1,"points":1}},
        \\ "modes":[{"id":690491,"zone_type":1,"zone":{"6904911":{"name":"Golem Stage","monster_level":70,"layer_buff":{},"selectable_buff":{},
        \\  "s_rank_goal":20000,"a_rank_goal":14000,"b_rank_goal":6000,
        \\  "layer_room":{"1":{"monster_list":{"1":{"id":1,"name":"Test Golem","image":"UI/Test/Monster_TestGolem.png","element":{"fire":1},"stats":{"hp":5000}}}}}}}}]}
    ;
    /// The sample server's Shiyu Defense zone 61001: one floor, two rooms, the Test Golem in both.
    pub const details_61001 =
        \\{"id":61001,"name":"Made Up Defense","begin_time":"2030-05-01 04:00:00","end_time":"2030-05-15 03:59:59","zone":{
        \\ "1":{"name":"Floor 1","stage_num":1,"monster_level":40,"layer_buff":{},"layer_room":{
        \\  "1":{"monster_list":{"1":{"name":"Test Golem","image":"UI/Test/Monster_TestGolem.png","stats":{"hp":500}}}},
        \\  "2":{"monster_list":{"1":{"name":"Test Golem","image":"UI/Test/Monster_TestGolem.png","stats":{"hp":600}}}}}}}}
    ;
    /// A WebP's first bytes, then anything.
    pub const webp = "RIFF\x00\x00\x00\x00WEBPmade up picture";
};

/// The servers the tests written before Kaysanrooms are about.
pub const two_servers = [_]catalog.Source{ .battlestats, .remielle };

const git = @import("git.zig");

test "a pretend repo's commits check out with their own files, and its ids are git's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    try std.testing.expectEqualStrings("ce013625030ba8dba906f756967f9e9ca394464a", &objectIdHex("blob", "hello\n"));
    const same_commits = [_]PretendCommit{
        .{ .time = 1_797_000_000, .message = "First\n", .files = &.{ .{ .path = "a.txt", .data = "one" }, .{ .path = "server/dpsv/config.zon", .data = ".{}" } } },
        .{ .parents = &.{0}, .time = 1_797_100_000, .message = "Second\n", .files = &.{ .{ .path = "a.txt", .data = "two" }, .{ .path = "server/build.zig", .data = "// b" } } },
    };
    const same_refs = [_]PretendRef{.{ .name = "refs/heads/main", .commit = 1 }};
    const repo = try pretendRepo(a, &same_commits, &same_refs);
    try std.testing.expectEqualStrings("refs/heads/main", repo.refs[0].name);
    try std.testing.expectEqualStrings(&repo.ids[1], repo.refs[0].commit);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (0..2) |i| {
        const name = try std.fmt.allocPrint(a, "c{d}", .{i});
        const dest = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, name });
        var dir = try std.Io.Dir.cwd().createDirPathOpen(io, try std.fs.path.join(a, &.{ dest, git.pack_folder }), .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = git.pack_name, .data = repo.pack });
        try git.checkout(a, io, dest, &repo.ids[i], null);
    }
    const a0 = try tmp.dir.readFileAlloc(io, "c0/a.txt", a, .limited(100));
    try std.testing.expectEqualStrings("one", a0);
    _ = try tmp.dir.readFileAlloc(io, "c0/server/dpsv/config.zon", a, .limited(100));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "c0/server/build.zig", .{}));
    const a1 = try tmp.dir.readFileAlloc(io, "c1/a.txt", a, .limited(100));
    try std.testing.expectEqualStrings("two", a1);
    _ = try tmp.dir.readFileAlloc(io, "c1/server/build.zig", a, .limited(100));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "c1/server/dpsv", .{}));
    // The same input gives the same ids.
    const again = try pretendRepo(a, &same_commits, &same_refs);
    try std.testing.expectEqualSlices(u8, &repo.ids[1], &again.ids[1]);
    try std.testing.expectEqualSlices(u8, repo.pack, again.pack);
}

test "the standard pretend Kaysanrooms repo's ids are the fixture's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fake: net.Fake = .{ .allocator = a };
    const ids = try addKaysanHistory(a, &fake, &kaysan_with_parse_steps, &kaysan_main_steps);
    try std.testing.expectEqualStrings(kaysan_commit, ids.with_parse[0]);
    try std.testing.expectEqualStrings(kaysan_old_352_commit, ids.with_parse[1]);
    try std.testing.expectEqualStrings(kaysan_351_commit, ids.with_parse[2]);
    try std.testing.expectEqualStrings(kaysan_no_logger_commit, ids.with_parse[3]);
    try std.testing.expectEqualStrings(kaysan_real_351_commit, ids.with_parse[4]);
    try std.testing.expectEqualStrings(kaysan_main_commit, ids.main[0]);
}

test "the Kaysanrooms fixture serves git only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fake: net.Fake = .{ .allocator = a };
    try addKaysanrooms(a, &fake);
    _ = try addKaysanHistory(a, &fake, &.{ .{ .kind = .no_files }, .{ .kind = .blank_build } }, &kaysan_main_steps);
    var keys = fake.pages.keyIterator();
    while (keys.next()) |key| try std.testing.expect(std.mem.indexOf(u8, key.*, "gitlab.com") == null);
    try std.testing.expectEqual(@as(u32, 0), fake.repos.count());
    try std.testing.expect(fake.git_repos.count() > 0);
}
