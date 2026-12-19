//! The source repos on git.xeondev.com and gitea.com (or GitHub): their branch lists, files and archives.

const std = @import("std");
const catalog = @import("catalog.zig");
const sourcetable = @import("sourcetable.zig");
const net_mod = @import("net.zig");
const mirror = @import("mirror.zig");
const Net = net_mod.Net;

pub const Host = sourcetable.Host;
pub const Repo = sourcetable.Repo;

pub const battlestats = sourcetable.battlestats;
pub const remielle = sourcetable.remielle;
pub const thaumiel = sourcetable.thaumiel;
pub const analytics_patch = sourcetable.analytics_patch;
pub const kaysanrooms = sourcetable.kaysanrooms;

pub fn serverRepo(source: catalog.Source) Repo {
    return sourcetable.of(source).server_repo;
}

/// The repo `source`'s patch comes from.
pub fn patchRepo(source: catalog.Source) Repo {
    return sourcetable.of(source).patch_repo;
}

pub fn branchesUrl(allocator: std.mem.Allocator, repo: Repo) ![]u8 {
    return switch (repo.host) {
        .github => std.fmt.allocPrint(allocator, "https://api.github.com/repos/{s}/branches?per_page=100", .{repo.path}),
        .forgejo => std.fmt.allocPrint(allocator, "https://{s}/api/v1/repos/{s}/branches?limit=50", .{ repo.site, repo.path }),
        .gitlab => blk: {
            const id = try projectId(allocator, repo.path);
            break :blk std.fmt.allocPrint(allocator, "https://{s}/api/v4/projects/{s}/repository/branches?per_page=100", .{ repo.site, id });
        },
    };
}

/// A GitLab project's path as its API wants it in an address: each `/` becomes `%2F`.
pub fn projectId(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.mem.replaceOwned(u8, allocator, path, "/", "%2F");
}

/// `file` at `commit`. (git.xeondev.com's `/raw/commit/` links want a browser's cookies, seen
/// 2026-12-04; its API doesn't.)
pub fn fileUrl(allocator: std.mem.Allocator, repo: Repo, commit: []const u8, file: []const u8) ![]u8 {
    return switch (repo.host) {
        .github => std.fmt.allocPrint(allocator, "https://raw.githubusercontent.com/{s}/{s}/{s}", .{ repo.path, commit, file }),
        .forgejo => std.fmt.allocPrint(allocator, "https://{s}/api/v1/repos/{s}/raw/{s}?ref={s}", .{ repo.site, repo.path, file, commit }),
        .gitlab => std.fmt.allocPrint(allocator, "https://{s}/{s}/-/raw/{s}/{s}", .{ repo.site, repo.path, commit, file }),
    };
}

/// The repo's git address, which sources are fetched from. (git.xeondev.com's archives need
/// signing in since 2026-10-31; git itself doesn't.)
pub fn gitUrl(allocator: std.mem.Allocator, repo: Repo) ![]u8 {
    return switch (repo.host) {
        .github => std.fmt.allocPrint(allocator, "https://github.com/{s}.git", .{repo.path}),
        .forgejo => std.fmt.allocPrint(allocator, "https://{s}/{s}.git", .{ repo.site, repo.path }),
        .gitlab => std.fmt.allocPrint(allocator, "https://{s}/{s}.git", .{ repo.site, repo.path }),
    };
}

pub const Branch = struct {
    name: []const u8,
    commit: []const u8,
    /// Unix seconds of the latest commit, or 0 when the host doesn't say (GitHub).
    time: i64,
};

/// Reads a branch list as either host's API returns it.
pub fn parseBranches(allocator: std.mem.Allocator, host: Host, text: []const u8) ![]Branch {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, text, .{}) catch return error.UnexpectedReply;
    if (parsed != .array) return error.UnexpectedReply;
    var branches: std.ArrayList(Branch) = .empty;
    for (parsed.array.items) |item| {
        if (item != .object) return error.UnexpectedReply;
        const name = stringField(item, "name") orelse return error.UnexpectedReply;
        const commit = item.object.get("commit") orelse return error.UnexpectedReply;
        const id = stringField(commit, switch (host) {
            .github => "sha",
            .forgejo, .gitlab => "id",
        }) orelse return error.UnexpectedReply;
        const stamp = stringField(commit, "timestamp") orelse stringField(commit, "committed_date");
        const time = if (stamp) |text_stamp| catalog.parseTimestamp(text_stamp) orelse 0 else 0;
        try branches.append(allocator, .{ .name = name, .commit = id, .time = time });
    }
    return branches.toOwnedSlice(allocator);
}

fn stringField(value: std.json.Value, name: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const found = value.object.get(name) orelse return null;
    return if (found == .string) found.string else null;
}

/// The repo's branches: for a GitLab repo the heads of ZZZPSTools' local copy (`copyOf`), with
/// no web request; for any other host its API's branch list.
pub fn listBranches(allocator: std.mem.Allocator, io: std.Io, net: Net, repo: Repo) ![]Branch {
    if (repo.host == .gitlab) {
        const copy = try copyOf(allocator, io, net, repo);
        const branches = try allocator.alloc(Branch, copy.heads.len);
        for (copy.heads, branches) |head, *branch| branch.* = .{ .name = head.name, .commit = head.commit, .time = head.time };
        return branches;
    }
    return parseBranches(allocator, repo.host, try net.text(allocator, io, try branchesUrl(allocator, repo)));
}

/// ZZZPSTools' local git copy of `repo` (`mirror.get` with its git address), updated at most once
/// per command.
pub fn copyOf(allocator: std.mem.Allocator, io: std.Io, net: Net, repo: Repo) !mirror.Copy {
    return mirror.get(allocator, io, net, repo, try gitUrl(allocator, repo));
}

/// `path` (from the repo's root) at `commit`, or null when the commit doesn't have it. A GitLab
/// repo is read from its local copy (`error.NotInCopy` for a commit the copy lacks); any other
/// host over the web, a 404 being null.
pub fn readFile(allocator: std.mem.Allocator, io: std.Io, net: Net, repo: Repo, commit: []const u8, path: []const u8) !?[]u8 {
    if (repo.host == .gitlab) return (try copyOf(allocator, io, net, repo)).file(commit, path);
    return net.text(allocator, io, try fileUrl(allocator, repo, commit, path)) catch |err| switch (err) {
        error.NotFound => null,
        else => |e| e,
    };
}

/// `file` of `source`'s `part` at `commit` (inside the part's folder), or null when the branch doesn't have it.
fn fetchFile(allocator: std.mem.Allocator, io: std.Io, net: Net, source: catalog.Source, part: sourcetable.Part, commit: []const u8, file: []const u8) !?[]u8 {
    const description = sourcetable.of(source);
    const path = try sourcetable.inFolder(allocator, description.folderOf(part), file);
    return readFile(allocator, io, net, description.repoOf(part), commit, path);
}

/// What each branch of `source`'s patch repo supports, read from its files.
fn patchBranches(allocator: std.mem.Allocator, io: std.Io, net: Net, source: catalog.Source) ![]const catalog.PatchBranch {
    const files = sourcetable.of(source).files;
    var patches: std.ArrayList(catalog.PatchBranch) = .empty;
    for (try listBranches(allocator, io, net, patchRepo(source))) |branch| {
        const readme = try fetchFile(allocator, io, net, source, .patch, branch.commit, files.patch_version) orelse continue;
        const launcher = try fetchFile(allocator, io, net, source, .patch, branch.commit, files.patch_launcher) orelse continue;
        const build_zon = try fetchFile(allocator, io, net, source, .patch, branch.commit, files.patch_zon) orelse continue;
        try patches.append(allocator, .{
            .name = branch.name,
            .commit = branch.commit,
            .commit_time = branch.time,
            .zig = catalog.minimumZig(allocator, build_zon) catch continue,
            .version = catalog.readmeVersion(readme) orelse continue,
            .exe_name = catalog.exeName(launcher) orelse continue,
        });
    }
    return patches.items;
}

/// The server sources, in the order the list is read and shown.
pub const sources = sourcetable.all;

/// The sources whose part of the list is read: those Setup offers, and the installed one (an
/// install on a server no longer offered still checks its own updates), in `sources`' order.
pub fn toRead(allocator: std.mem.Allocator, offered: []const catalog.Source, installed: ?catalog.Source) ![]const catalog.Source {
    var out: std.ArrayList(catalog.Source) = .empty;
    for (sources) |source| {
        const wanted = installed == source or std.mem.indexOfScalar(catalog.Source, offered, source) != null;
        if (wanted) try out.append(allocator, source);
    }
    return out.toOwnedSlice(allocator);
}

/// A server whose part of the list couldn't be read: why, with the network's last failure
/// copied then (the next request replaces it).
pub const Missed = struct { source: catalog.Source, err: anyerror, failure: ?net_mod.Failure };

/// `fetchCatalog`'s answer: the list, and the servers whose part of it is the saved one.
pub const Fetched = struct {
    listing: catalog.Listing,
    /// In `sources`' order; empty when every part is fresh.
    missed: []const Missed,
    /// The sources whose part was read from a local copy that couldn't be updated, so its
    /// newest commits may be missing; in `sources`' order. Their parts are in `listing`.
    stale: []const Missed = &.{},
    /// The sources that were to be read (`toRead`); the others have no part in `listing`.
    read: []const catalog.Source,

    /// Why `source`'s part is the saved one, or null when it's fresh (or wasn't read).
    pub fn missedFor(self: Fetched, source: catalog.Source) ?Missed {
        for (self.missed) |missed| if (missed.source == source) return missed;
        return null;
    }

    /// Why `source`'s part came from a copy that couldn't be updated, or null when it didn't.
    pub fn staleFor(self: Fetched, source: catalog.Source) ?Missed {
        for (self.stale) |stale| if (stale.source == source) return stale;
        return null;
    }

    /// Whether nothing that was to be read could be: the list is the saved one.
    pub fn none(self: Fetched) bool {
        return self.missed.len == self.read.len;
    }
};

/// Reads every branch of both server sources and of each one's patch, and pairs them into
/// the list of installable versions, along with each server branch's head. Each server is read
/// on its own: one whose site can't be read keeps its part of `saved` and is named in `missed`,
/// so a blocked site never holds back the other (seen 2026-12-10: a router blocking
/// git.xeondev.com stopped a Battle-stats install's update checks). Only error.OutOfMemory and
/// error.Canceled are returned. Use an arena: everything is allocated with `allocator`.
/// Only the sources in `read` are fetched (see `toRead`); another's saved part is dropped.
pub fn fetchCatalog(allocator: std.mem.Allocator, io: std.Io, net: Net, saved: catalog.Listing, read: []const catalog.Source) !Fetched {
    var entries: std.ArrayList(catalog.Entry) = .empty;
    var heads: std.ArrayList(catalog.Head) = .empty;
    var missed: std.ArrayList(Missed) = .empty;
    var stale: std.ArrayList(Missed) = .empty;
    for (sources) |source| {
        if (std.mem.indexOfScalar(catalog.Source, read, source) == null) continue;
        const part = readSource(allocator, io, net, source) catch |err| {
            if (err == error.OutOfMemory or err == error.Canceled) return err;
            try missed.append(allocator, .{ .source = source, .err = err, .failure = if (net.lastFailure()) |failure| failure.* else null });
            for (saved.entries) |entry| if (entry.source == source) try entries.append(allocator, entry);
            for (saved.heads) |head| if (head.source == source) try heads.append(allocator, head);
            continue;
        };
        try entries.appendSlice(allocator, part.entries);
        try heads.appendSlice(allocator, part.heads);
        // Read from a copy that couldn't be updated: used as fresh, and named.
        if (serverRepo(source).host == .gitlab) if (mirror.staleOf(net, serverRepo(source))) |why|
            try stale.append(allocator, .{ .source = source, .err = why.err, .failure = why.failure });
    }
    return .{
        .listing = .{ .entries = try entries.toOwnedSlice(allocator), .heads = try heads.toOwnedSlice(allocator) },
        .missed = try missed.toOwnedSlice(allocator),
        .stale = try stale.toOwnedSlice(allocator),
        .read = read,
    };
}

/// `source`'s part of the list: its versions, and the heads of its used server branches.
fn readSource(allocator: std.mem.Allocator, io: std.Io, net: Net, source: catalog.Source) !catalog.Listing {
    const description = sourcetable.of(source);
    const files = description.files;
    var servers: std.ArrayList(catalog.ServerBranch) = .empty;
    var heads: std.ArrayList(catalog.Head) = .empty;
    // `.same_commit`: each used branch's patch, read at the server's own commit.
    var own_patches: std.ArrayList(catalog.PatchBranch) = .empty;
    for (try listBranches(allocator, io, net, description.server_repo)) |branch| {
        if (!description.branches.used(branch.name)) continue;
        const config = try configText(allocator, io, net, source, branch.commit) orelse continue;
        const build_zon = try fetchFile(allocator, io, net, source, .server, branch.commit, files.server_zon) orelse continue;
        const server: catalog.ServerBranch = .{
            .name = branch.name,
            .commit = branch.commit,
            .zig = catalog.minimumZig(allocator, build_zon) catch continue,
            .versions = catalog.configVersions(allocator, config) catch continue,
        };
        try servers.append(allocator, server);
        try heads.append(allocator, .{ .source = source, .branch = server.name, .commit = server.commit, .zig = server.zig, .versions = server.versions });
        if (description.patch_source == .same_commit) {
            // A head without the files ZZZPSTools installs from is a head, not a version to install.
            if (try hasRequiredFiles(allocator, io, net, source, branch.commit, server.versions)) {
                if (try ownPatch(allocator, io, net, source, branch)) |patch| try own_patches.append(allocator, patch);
            }
        }
    }
    const entries = switch (description.patch_source) {
        .search => try catalog.pair(allocator, source, servers.items, try patchBranches(allocator, io, net, source)),
        .same_commit => try catalog.pairOwn(allocator, source, servers.items, own_patches.items),
    };
    return .{ .entries = entries, .heads = heads.items };
}

/// Whether every file `sourcetable.installRequires` names is at `commit`, for the newest of
/// `versions`: false for a 404 or a blank answer. True with no read for a source that needs no
/// files. A failed download is returned.
fn hasRequiredFiles(allocator: std.mem.Allocator, io: std.Io, net: Net, source: catalog.Source, commit: []const u8, versions: []const []const u8) !bool {
    const version = catalog.newestVersion(versions) orelse return true;
    for (try sourcetable.installRequires(allocator, source, version)) |required| {
        const text = try readFile(allocator, io, net, required.repo, commit, required.path) orelse return false;
        if (isBlank(text)) return false;
    }
    return true;
}

/// The patch at `branch`'s own commit, for a source whose repo holds both parts: null when its
/// files are missing or unusable.
fn ownPatch(allocator: std.mem.Allocator, io: std.Io, net: Net, source: catalog.Source, branch: Branch) !?catalog.PatchBranch {
    const files = sourcetable.of(source).files;
    const launcher = try fetchFile(allocator, io, net, source, .patch, branch.commit, files.patch_launcher) orelse return null;
    const build_zon = try fetchFile(allocator, io, net, source, .patch, branch.commit, files.patch_zon) orelse return null;
    return .{
        .name = branch.name,
        .commit = branch.commit,
        .commit_time = branch.time,
        .zig = catalog.minimumZig(allocator, build_zon) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        },
        .version = "",
        .exe_name = catalog.exeName(launcher) orelse return null,
    };
}

/// What reading a commit's config gave: its text, a definite no (`missing`), or an empty answer,
/// which is often a bad read (`blank`).
pub const Config = union(enum) { text: []u8, missing, blank };

/// The config that names the game versions `source`'s server supports at `commit`:
/// `files.config` itself, or for `.build_default` the config its `build.zig` names (inside the
/// server's folder). `.missing` when either file is missing (404), or a non-blank `build.zig`
/// names no usable config; `.blank` when a file read is empty or only blank space. A network
/// failure is returned.
pub fn configRead(allocator: std.mem.Allocator, io: std.Io, net: Net, source: catalog.Source, commit: []const u8) !Config {
    const files = sourcetable.of(source).files;
    const named = try fetchFile(allocator, io, net, source, .server, commit, files.config) orelse return .missing;
    if (isBlank(named)) return .blank;
    const text = switch (files.versions_from) {
        .config => named,
        .build_default => try fetchFile(allocator, io, net, source, .server, commit, catalog.defaultConfig(named) orelse return .missing) orelse return .missing,
    };
    if (isBlank(text)) return .blank;
    return .{ .text = text };
}

/// `configRead`'s text, or null when there's none.
pub fn configText(allocator: std.mem.Allocator, io: std.Io, net: Net, source: catalog.Source, commit: []const u8) !?[]u8 {
    return switch (try configRead(allocator, io, net, source, commit)) {
        .text => |text| text,
        .missing, .blank => null,
    };
}

/// Whether `text` is empty or only blank space.
pub fn isBlank(text: []const u8) bool {
    return std.mem.trim(u8, text, " \t\r\n").len == 0;
}

/// `path`, relative to the root of `source`'s server repo, at `commit`. Null when it isn't there.
pub fn rootFile(allocator: std.mem.Allocator, io: std.Io, net: Net, source: catalog.Source, commit: []const u8, path: []const u8) !?[]u8 {
    return readFile(allocator, io, net, serverRepo(source), commit, path);
}

test "branch lists from GitHub and git.xeondev.com both parse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const github = try parseBranches(allocator, .github,
        \\[{"name":"0.1.x","commit":{"sha":"99b9293b95950043ef45d7e901624c6c56791238","url":"https://api.github.com/repos/alliegatah/remielle-battlestats/commits/99b9293b95950043ef45d7e901624c6c56791238"},"protected":false},
        \\ {"name":"main","commit":{"sha":"8210ee3b9760cc326a45ac2586fc772e8976c819","url":"x"},"protected":false}]
    );
    try std.testing.expectEqual(@as(usize, 2), github.len);
    try std.testing.expectEqualStrings("99b9293b95950043ef45d7e901624c6c56791238", github[0].commit);
    try std.testing.expectEqual(@as(i64, 0), github[0].time);

    const forgejo = try parseBranches(allocator, .forgejo,
        \\[{"name":"master","commit":{"id":"5834079284e01d020830d86e6877a714cb608ac7","message":"zig: builtin.os -\u003e builtin.target.os\n","timestamp":"2026-09-28T22:15:17+03:00","added":null},"protected":true}]
    );
    try std.testing.expectEqualStrings("master", forgejo[0].name);
    try std.testing.expectEqual(@as(i64, 1790622917), forgejo[0].time);
    try std.testing.expectError(error.UnexpectedReply, parseBranches(allocator, .github, "{\"message\":\"API rate limit exceeded\"}"));
}

test "download addresses match what each host serves" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try std.testing.expectEqualStrings("https://gitea.com/api/v1/repos/analytics.moe/analytics-server/raw/dpsv/config.zon?ref=abc", try fileUrl(allocator, battlestats, "abc", "dpsv/config.zon"));
    try std.testing.expectEqualStrings("https://git.xeondev.com/api/v1/repos/remielle/thaumiel/raw/src/launcher.zig?ref=abc", try fileUrl(allocator, thaumiel, "abc", "src/launcher.zig"));
    try std.testing.expectEqualStrings("https://gitea.com/analytics.moe/analytics-server.git", try gitUrl(allocator, battlestats));
    try std.testing.expectEqualStrings("https://git.xeondev.com/remielle/thaumiel.git", try gitUrl(allocator, thaumiel));
    try std.testing.expectEqualStrings("https://gitea.com/api/v1/repos/analytics.moe/analytics-server/branches?limit=50", try branchesUrl(allocator, battlestats));
    // No source is on GitHub now, but its links still work for one that moves there.
    const on_github: Repo = .{ .host = .github, .path = "a/b", .name = "b" };
    try std.testing.expectEqualStrings("https://raw.githubusercontent.com/a/b/abc/dpsv/config.zon", try fileUrl(allocator, on_github, "abc", "dpsv/config.zon"));
    try std.testing.expectEqualStrings("https://github.com/a/b.git", try gitUrl(allocator, on_github));
    try std.testing.expectEqualStrings("https://api.github.com/repos/a/b/branches?per_page=100", try branchesUrl(allocator, on_github));
}

test "the catalog is read from every branch's files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var fake: @import("net.zig").Fake = .{ .allocator = allocator };
    try @import("testing.zig").addRemote(allocator, &fake);
    const listing = (try fetchCatalog(allocator, std.testing.io, fake.net(), .{ .entries = &.{} }, &@import("testing.zig").two_servers)).listing;
    const entries = listing.entries;
    try std.testing.expectEqual(@as(usize, 3), listing.heads.len);
    try std.testing.expectEqual(catalog.Source.battlestats, listing.heads[0].source);
    try std.testing.expectEqualStrings("0.1.x", listing.heads[0].branch);
    try std.testing.expectEqualStrings(@import("testing.zig").battlestats_commit, listing.heads[0].commit);
    try std.testing.expectEqual(@as(usize, 1), listing.heads[0].versions.len);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", listing.heads[0].versions[0]);
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    try std.testing.expectEqual(catalog.Source.battlestats, entries[0].source);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", entries[0].client_version);
    try std.testing.expectEqualStrings("ZenlessZoneZeroBeta.exe", entries[0].exe_name);
    try std.testing.expectEqual(catalog.Source.remielle, entries[1].source);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", entries[1].client_version);
    try std.testing.expectEqualStrings("OSPRODWin3.2.0", entries[2].client_version);
    try std.testing.expectEqualStrings("prod", entries[2].patch.branch);
}

test "only the offered servers and the installed one are read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualSlices(catalog.Source, &.{.battlestats}, try toRead(a, &.{.battlestats}, null));
    try std.testing.expectEqualSlices(catalog.Source, &.{.battlestats}, try toRead(a, &.{.battlestats}, .battlestats));
    try std.testing.expectEqualSlices(catalog.Source, &.{ .battlestats, .remielle }, try toRead(a, &.{.battlestats}, .remielle));
    // Always in `sources`' order.
    try std.testing.expectEqualSlices(catalog.Source, &.{ .battlestats, .remielle }, try toRead(a, &.{ .remielle, .battlestats }, null));
}

test "a server that isn't read is neither fetched nor kept" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fixtures = @import("testing.zig");
    var fake: @import("net.zig").Fake = .{ .allocator = allocator };
    try fixtures.addRemote(allocator, &fake);
    try fake.failWith("https://git.xeondev.com/", .{ .status = 403 }, 1000);
    var kept = state_sample;
    kept.source = .remielle;
    kept.client_version = "CNBetaWin3.3.5";
    const saved_head: catalog.Head = .{ .source = .remielle, .branch = "0.1.x", .commit = "cccccccccccccccccccccccccccccccccccccccc", .zig = "0.16.0", .versions = &.{"CNBetaWin3.3.5"} };
    const saved: catalog.Listing = .{ .entries = &.{kept}, .heads = &.{saved_head} };

    const fetched = try fetchCatalog(allocator, std.testing.io, fake.net(), saved, &.{.battlestats});
    try std.testing.expectEqual(@as(usize, 0), fetched.missed.len);
    try std.testing.expect(!fetched.none());
    try std.testing.expect(fetched.listing.entries.len > 0);
    for (fetched.listing.entries) |entry| try std.testing.expectEqual(catalog.Source.battlestats, entry.source);
    for (fetched.listing.heads) |head| try std.testing.expectEqual(catalog.Source.battlestats, head.source);
    // git.xeondev.com was never asked.
    try std.testing.expectEqual(@as(usize, 1000), fake.scripted.items[0].times);

    // Battle-stats' site blocked too: nothing that was read could be read.
    try fake.failWith("https://gitea.com/", .{ .status = 403 }, 1000);
    const blocked = try fetchCatalog(allocator, std.testing.io, fake.net(), saved, &.{.battlestats});
    try std.testing.expect(blocked.none());
    try std.testing.expectEqual(@as(usize, 1), blocked.missed.len);
    try std.testing.expectEqual(catalog.Source.battlestats, blocked.missed[0].source);
    try std.testing.expectEqual(@as(usize, 1000), fake.scripted.items[0].times);
}

test "a server whose site can't be read keeps its saved part, and the other is read fresh" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fixtures = @import("testing.zig");
    var fake: @import("net.zig").Fake = .{ .allocator = allocator };
    try fixtures.addRemote(allocator, &fake);
    try fake.failWith(try branchesUrl(allocator, thaumiel), .{ .status = 403 }, 100);
    var kept = state_sample;
    kept.source = .remielle;
    kept.client_version = "CNBetaWin3.3.5";
    const saved_head: catalog.Head = .{ .source = .remielle, .branch = "0.1.x", .commit = "cccccccccccccccccccccccccccccccccccccccc", .zig = "0.16.0", .versions = &.{"CNBetaWin3.3.5"} };
    const fetched = try fetchCatalog(allocator, std.testing.io, fake.net(), .{ .entries = &.{ state_sample, kept }, .heads = &.{saved_head} }, &@import("testing.zig").two_servers);

    try std.testing.expectEqual(@as(usize, 1), fetched.missed.len);
    const missed = fetched.missedFor(.remielle).?;
    try std.testing.expectEqual(@as(u16, 403), missed.failure.?.status);
    try std.testing.expect(fetched.missedFor(.battlestats) == null);
    try std.testing.expect(!fetched.none());
    // Battle-stats' fresh part (not the saved entry), then Upstream's saved part and head.
    const entries = fetched.listing.entries;
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings(fixtures.battlestats_commit, entries[0].server.commit);
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", entries[1].client_version);
    const heads = fetched.listing.heads;
    try std.testing.expectEqual(@as(usize, 2), heads.len);
    try std.testing.expectEqual(catalog.Source.battlestats, heads[0].source);
    try std.testing.expectEqualStrings("cccccccccccccccccccccccccccccccccccccccc", heads[1].commit);

    // Neither site: the saved list, both named.
    try fake.failWith(try branchesUrl(allocator, battlestats), .{ .status = 403 }, 100);
    const offline = try fetchCatalog(allocator, std.testing.io, fake.net(), .{ .entries = &.{ state_sample, kept }, .heads = &.{saved_head} }, &@import("testing.zig").two_servers);
    try std.testing.expect(offline.none());
    try std.testing.expectEqual(@as(usize, 2), offline.listing.entries.len);
    try std.testing.expectEqualStrings(state_sample.server.commit, offline.listing.entries[0].server.commit);
}

/// A saved Battle-stats entry, as state.zon has one.
const state_sample = @import("state.zig").sample_entry;

test "each source pairs with its own patch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fixtures = @import("testing.zig");
    var fake: @import("net.zig").Fake = .{ .allocator = allocator };
    try fixtures.addRemote(allocator, &fake);
    try std.testing.expectEqualStrings("thaumiel", patchRepo(.remielle).name);
    try std.testing.expectEqualStrings("analytics-patch", patchRepo(.battlestats).name);
    try std.testing.expectEqualStrings("https://gitea.com/api/v1/repos/analytics.moe/analytics-patch/raw/README.md?ref=abc", try fileUrl(allocator, analytics_patch, "abc", "README.md"));
    try std.testing.expectEqualStrings("https://gitea.com/analytics.moe/analytics-patch.git", try gitUrl(allocator, analytics_patch));

    // Battle-stats moves on to 3.5.1, which only analytics-patch has a patch for; Upstream to
    // 3.5.0, which only thaumiel has.
    const server_351 = "b351000000000000000000000000000000000000";
    const patch_351 = "a351000000000000000000000000000000000000";
    const upstream_350 = "c350000000000000000000000000000000000000";
    const patch_350 = "d350000000000000000000000000000000000000";
    const config = struct {
        fn of(comptime version: []const u8) []const u8 {
            return ".{ .listen_address = \"127.0.0.1:12401\", .versions = .{ .@\"" ++ version ++ "\" = .{ .servers = .{\"remielle\"} } } }";
        }
    };
    try fake.put(try branchesUrl(allocator, battlestats), "[{\"name\":\"0.1.x\",\"commit\":{\"id\":\"" ++ server_351 ++ "\"}}]");
    try fake.put(try fileUrl(allocator, battlestats, server_351, "dpsv/config.zon"), config.of("CNBetaWin3.5.1"));
    try fake.put(try fileUrl(allocator, battlestats, server_351, "build.zig.zon"), fixtures.build_zon);
    try fake.put(try branchesUrl(allocator, remielle), "[{\"name\":\"0.1.x\",\"commit\":{\"id\":\"" ++ upstream_350 ++ "\",\"timestamp\":\"2026-12-01T10:00:00Z\"}}]");
    try fake.put(try fileUrl(allocator, remielle, upstream_350, "dpsv/config.zon"), config.of("CNBetaWin3.5.0"));
    try fake.put(try fileUrl(allocator, remielle, upstream_350, "build.zig.zon"), fixtures.build_zon);
    for ([_]struct { Repo, []const u8, []const u8 }{
        .{ analytics_patch, patch_351, "CNBetaWin3.5.1" },
        .{ thaumiel, patch_350, "CNBetaWin3.5.0" },
    }) |patch| {
        try fake.put(try branchesUrl(allocator, patch[0]), try std.fmt.allocPrint(allocator, "[{{\"name\":\"master\",\"commit\":{{\"id\":\"{s}\",\"timestamp\":\"2026-12-05T16:32:55Z\"}}}}]", .{patch[1]}));
        try fake.put(try fileUrl(allocator, patch[0], patch[1], "README.md"), try std.fmt.allocPrint(allocator, "#### Currently supported client version: `{s}`\n", .{patch[2]}));
        try fake.put(try fileUrl(allocator, patch[0], patch[1], "src/launcher.zig"), "const exe_name = \"ZenlessZoneZeroBeta.exe\";\n");
        try fake.put(try fileUrl(allocator, patch[0], patch[1], "build.zig.zon"), fixtures.build_zon);
    }

    const listing = (try fetchCatalog(allocator, std.testing.io, fake.net(), .{ .entries = &.{} }, &@import("testing.zig").two_servers)).listing;
    try std.testing.expectEqual(@as(usize, 2), listing.entries.len);
    try std.testing.expectEqual(catalog.Source.battlestats, listing.entries[0].source);
    try std.testing.expectEqualStrings("CNBetaWin3.5.1", listing.entries[0].client_version);
    try std.testing.expectEqualStrings(patch_351, listing.entries[0].patch.commit);
    try std.testing.expectEqual(catalog.Source.remielle, listing.entries[1].source);
    try std.testing.expectEqualStrings("CNBetaWin3.5.0", listing.entries[1].client_version);
    try std.testing.expectEqualStrings(patch_350, listing.entries[1].patch.commit);
}

test "a branch whose newest commit has no patch keeps its head" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fixtures = @import("testing.zig");
    var fake: @import("net.zig").Fake = .{ .allocator = allocator };
    try fixtures.addRemote(allocator, &fake);
    // Battle-stats' 0.1.x moves on to a game version the patch doesn't support yet.
    const newest = "e335000000000000000000000000000000000000";
    try fake.put(try branchesUrl(allocator, battlestats), "[{\"name\":\"0.1.x\",\"commit\":{\"id\":\"" ++ newest ++ "\"}}]");
    try fake.put(try fileUrl(allocator, battlestats, newest, "dpsv/config.zon"), ".{ .listen_address = \"127.0.0.1:12401\", .versions = .{ .@\"CNBetaWin3.3.5\" = .{ .servers = .{\"remielle\"} } } }");
    try fake.put(try fileUrl(allocator, battlestats, newest, "build.zig.zon"), fixtures.build_zon);

    const listing = (try fetchCatalog(allocator, std.testing.io, fake.net(), .{ .entries = &.{} }, &@import("testing.zig").two_servers)).listing;
    for (listing.entries) |entry| try std.testing.expect(entry.source != .battlestats);
    const head = catalog.headOf(listing.heads, .battlestats, "0.1.x").?;
    try std.testing.expectEqualStrings(newest, head.commit);
    try std.testing.expectEqualStrings("0.16.0", head.zig);
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", head.versions[0]);
}

test "a GitLab repo's addresses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try std.testing.expectEqualStrings("https://gitlab.com/api/v4/projects/na-group9403544%2Fkaysanrooms/repository/branches?per_page=100", try branchesUrl(allocator, kaysanrooms));
    try std.testing.expectEqualStrings("https://gitlab.com/na-group9403544/kaysanrooms/-/raw/abc/server/build.zig.zon", try fileUrl(allocator, kaysanrooms, "abc", "server/build.zig.zon"));
    try std.testing.expectEqualStrings("https://gitlab.com/na-group9403544/kaysanrooms.git", try gitUrl(allocator, kaysanrooms));
    try std.testing.expectEqualStrings("a%2Fb%2Fc", try projectId(allocator, "a/b/c"));
}

test "a GitLab branch list gives each branch's commit and time" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const branches = try parseBranches(allocator, .gitlab,
        \\[{"name":"kaysanroomswithparse","commit":{"id":"78fc4e1e1c369e54a9ba5ed0cffc8963d435ec64","short_id":"78fc4e1e","created_at":"2026-12-14T16:54:11.000-06:00","title":"Fix embedded 3.5.2 combat event classification and parry answers","message":"Fix embedded 3.5.2 combat event classification and parry answers\n","committed_date":"2026-12-14T16:54:11.000-06:00"},"merged":false,"protected":true,"default":false},
        \\ {"name":"main","commit":{"id":"cd36802990a7c5e30ee3f678071ae4000d043a63","committed_date":"2026-12-13T09:00:00.000+01:00"},"protected":true,"default":true}]
    );
    try std.testing.expectEqual(@as(usize, 2), branches.len);
    try std.testing.expectEqualStrings("kaysanroomswithparse", branches[0].name);
    try std.testing.expectEqualStrings("78fc4e1e1c369e54a9ba5ed0cffc8963d435ec64", branches[0].commit);
    try std.testing.expectEqual(@as(i64, 1797288851), branches[0].time); // 2026-12-14T22:54:11Z
    try std.testing.expectEqualStrings("cd36802990a7c5e30ee3f678071ae4000d043a63", branches[1].commit);
    try std.testing.expectError(error.UnexpectedReply, parseBranches(allocator, .gitlab, "{\"message\":\"404 Project Not Found\"}"));
}

/// A folder `name` in `tmp`, as a ZZZPSTools folder for a record of the local copies.
fn copiesIn(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir, name: []const u8) !*net_mod.Copies {
    return @import("testing.zig").copiesAt(allocator, try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, name }));
}

test "a GitLab branch list and files come from the copy, and a missing file is null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fixtures = @import("testing.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fake: net_mod.Fake = .{ .allocator = allocator, .record_urls = true };
    _ = try fixtures.addKaysanHistory(allocator, &fake, &fixtures.kaysan_with_parse_steps, &fixtures.kaysan_main_steps);
    fake.copies = try copiesIn(allocator, &tmp, "root");
    const network = fake.net();
    const branches = try listBranches(allocator, std.testing.io, network, kaysanrooms);
    try std.testing.expectEqual(@as(usize, 2), branches.len);
    try std.testing.expectEqualStrings("kaysanroomswithparse", branches[0].name);
    try std.testing.expectEqualStrings(fixtures.kaysan_commit, branches[0].commit);
    try std.testing.expectEqualStrings("main", branches[1].name);
    try std.testing.expectEqualStrings(fixtures.kaysan_main_commit, branches[1].commit);
    try std.testing.expectEqual(catalog.parseTimestamp("2026-12-13T09:00:00.000+01:00").?, branches[1].time);
    try std.testing.expect(try readFile(allocator, std.testing.io, network, kaysanrooms, fixtures.kaysan_commit, "nope.txt") == null);
    try std.testing.expect(std.mem.startsWith(u8, (try readFile(allocator, std.testing.io, network, kaysanrooms, fixtures.kaysan_commit, "server/build.zig.zon")).?, ".{"));
    for (fake.urls.items) |url| try std.testing.expect(std.mem.indexOf(u8, url, "gitlab.com") == null);
}

test "a catalog check reads Kaysanrooms with at most two git requests and no web request" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const fixtures = @import("testing.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fake: net_mod.Fake = .{ .allocator = a };
    try fixtures.addKaysanrooms(a, &fake);
    fake.copies = try copiesIn(a, &tmp, "root");
    fake.record_urls = true;
    const fetched = try fetchCatalog(a, io, fake.net(), .{ .entries = &.{} }, &.{ .kaysanrooms, .kaysanrooms_no_voices });
    try std.testing.expectEqual(@as(usize, 2), fetched.listing.entries.len);
    try std.testing.expect(fake.ref_lists + fake.pack_fetches <= 2);
    for (fake.urls.items) |url| try std.testing.expect(std.mem.indexOf(u8, url, "gitlab.com") == null);
    // Next command, nothing moved: one ls-refs, no fetch, still no web request.
    fake.copies = try copiesIn(a, &tmp, "root");
    _ = try fetchCatalog(a, io, fake.net(), .{ .entries = &.{} }, &.{ .kaysanrooms, .kaysanrooms_no_voices });
    try std.testing.expectEqual(@as(usize, 2), fake.ref_lists);
    try std.testing.expectEqual(@as(usize, 1), fake.pack_fetches);
    for (fake.urls.items) |url| try std.testing.expect(std.mem.indexOf(u8, url, "gitlab.com") == null);
}

test "a Kaysanrooms list from a copy that couldn't be updated is the copy's, and named stale" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const fixtures = @import("testing.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fake: net_mod.Fake = .{ .allocator = a };
    try fixtures.addKaysanrooms(a, &fake);
    // Copy made; new command; gitlab.com answers 429.
    fake.copies = try copiesIn(a, &tmp, "root");
    const first = try fetchCatalog(a, io, fake.net(), .{ .entries = &.{} }, &.{ .kaysanrooms, .kaysanrooms_no_voices });
    try std.testing.expectEqual(@as(usize, 0), first.stale.len);
    fake.copies = try copiesIn(a, &tmp, "root");
    try fake.failWith("https://gitlab.com/", .{ .status = 429 }, std.math.maxInt(usize));
    const fetched = try fetchCatalog(a, io, fake.net(), .{ .entries = &.{} }, &.{ .kaysanrooms, .kaysanrooms_no_voices });
    try std.testing.expectEqual(@as(usize, 0), fetched.missed.len);
    try std.testing.expectEqual(@as(usize, 2), fetched.stale.len);
    try std.testing.expectEqual(error.RateLimited, fetched.staleFor(.kaysanrooms).?.err);
    try std.testing.expectEqual(error.RateLimited, fetched.staleFor(.kaysanrooms_no_voices).?.err);
    try std.testing.expectEqual(@as(usize, 2), fetched.listing.entries.len);
    try std.testing.expectEqualStrings(fixtures.kaysan_commit, fetched.listing.entries[0].server.commit);
    try std.testing.expect(!fetched.none());
    // No copy and gitlab.com refusing: both Kaysanrooms parts missed (saved parts kept), as today.
    fake.copies = try copiesIn(a, &tmp, "empty");
    const saved: catalog.Listing = .{ .entries = &.{fixtures.kaysanEntry(.kaysanrooms)} };
    const offline = try fetchCatalog(a, io, fake.net(), saved, &.{ .kaysanrooms, .kaysanrooms_no_voices });
    try std.testing.expectEqual(@as(usize, 2), offline.missed.len);
    try std.testing.expectEqual(@as(usize, 0), offline.stale.len);
    try std.testing.expect(offline.none());
    try std.testing.expectEqual(@as(usize, 1), offline.listing.entries.len);
    try std.testing.expectEqualStrings(fixtures.kaysan_commit, offline.listing.entries[0].server.commit);
}

test "Kaysanrooms' list comes from its two branches, each with its own server" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fixtures = @import("testing.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fake: net_mod.Fake = .{ .allocator = allocator };
    try fixtures.addKaysanrooms(allocator, &fake);
    fake.copies = try copiesIn(allocator, &tmp, "root");
    // A request for today's `dpsv/config.zon` would use one of these up (and fail the read).
    const never = 1000;
    for ([_][]const u8{ fixtures.kaysan_commit, fixtures.kaysan_main_commit }) |commit| {
        try fake.failWith(try fileUrl(allocator, kaysanrooms, commit, "server/dpsv/config.zon"), .{ .status = 404 }, never);
    }

    const fetched = try fetchCatalog(allocator, std.testing.io, fake.net(), .{ .entries = &.{} }, &.{ .kaysanrooms, .kaysanrooms_no_voices });
    try std.testing.expectEqual(@as(usize, 0), fetched.missed.len);
    const listing = fetched.listing;
    try std.testing.expectEqual(@as(usize, 2), listing.entries.len);
    try std.testing.expectEqual(@as(usize, 2), listing.heads.len);

    const with_voices = listing.entries[0];
    try std.testing.expectEqual(catalog.Source.kaysanrooms, with_voices.source);
    try std.testing.expectEqualStrings("kaysanroomswithparse", with_voices.server.branch);
    try std.testing.expectEqualStrings(fixtures.kaysan_commit, with_voices.server.commit);
    try std.testing.expectEqualStrings("CNBetaWin3.5.2", with_voices.client_version);
    try std.testing.expectEqualStrings(with_voices.server.commit, with_voices.patch.commit);
    try std.testing.expectEqualStrings("kaysanroomswithparse", with_voices.patch.branch);
    try std.testing.expectEqualStrings("0.16.0", with_voices.server.zig);
    try std.testing.expectEqualStrings("0.16.0", with_voices.patch.zig);
    try std.testing.expectEqualStrings("ZenlessZoneZeroBeta.exe", with_voices.exe_name);

    const no_voices = listing.entries[1];
    try std.testing.expectEqual(catalog.Source.kaysanrooms_no_voices, no_voices.source);
    try std.testing.expectEqualStrings("main", no_voices.server.branch);
    try std.testing.expectEqualStrings(fixtures.kaysan_main_commit, no_voices.server.commit);
    try std.testing.expectEqualStrings(fixtures.kaysan_main_commit, no_voices.patch.commit);
    try std.testing.expectEqualStrings("main", no_voices.patch.branch);
    try std.testing.expectEqualStrings("CNBetaWin3.5.2", no_voices.client_version);

    try std.testing.expectEqual(catalog.Source.kaysanrooms, listing.heads[0].source);
    try std.testing.expectEqualStrings("kaysanroomswithparse", listing.heads[0].branch);
    try std.testing.expectEqual(catalog.Source.kaysanrooms_no_voices, listing.heads[1].source);
    try std.testing.expectEqualStrings("main", listing.heads[1].branch);

    // No `dpsv/config.zon` was asked for.
    for (fake.scripted.items) |scripted| try std.testing.expectEqual(@as(usize, never), scripted.times);
}

test "a Kaysanrooms config is the one its build.zig names, and a root file is read from the repo's root" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fixtures = @import("testing.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fake: net_mod.Fake = .{ .allocator = allocator };
    const ids = try fixtures.addKaysanHistory(allocator, &fake, &.{
        .{ .kind = .installable_352 },
        .{ .kind = .installable_351 },
        .{ .kind = .no_files },
        .{ .kind = .odd_build },
        .{ .kind = .blank_build },
        .{ .kind = .blank_config },
        .{ .kind = .real_351 },
    }, &fixtures.kaysan_main_steps);
    fake.copies = try copiesIn(allocator, &tmp, "root");
    const head, const v351, const no_files, const odd_build, const blank_build, const blank_config, const real_351 = ids.with_parse[0..7].*;
    const io = std.testing.io;
    const config = (try configText(allocator, io, fake.net(), .kaysanrooms, v351)).?;
    try std.testing.expectEqualStrings("CNBetaWin3.5.1", (try catalog.configVersions(allocator, config))[0]);
    const pin = (try rootFile(allocator, io, fake.net(), .kaysanrooms, head, "scripts/Install-ClientPatch352.ps1")).?;
    try std.testing.expect(std.mem.startsWith(u8, pin, "\xEF\xBB\xBF"));
    try std.testing.expect(try rootFile(allocator, io, fake.net(), .kaysanrooms, head, "nope.txt") == null);
    // A commit without a build.zig, or with one that names no config, has no config.
    try std.testing.expect(try configText(allocator, io, fake.net(), .kaysanrooms, no_files) == null);
    try std.testing.expect(try configText(allocator, io, fake.net(), .kaysanrooms, odd_build) == null);
    // Both are a definite no; an empty answer isn't.
    try std.testing.expect(try configRead(allocator, io, fake.net(), .kaysanrooms, no_files) == .missing);
    try std.testing.expect(try configRead(allocator, io, fake.net(), .kaysanrooms, odd_build) == .missing);
    try std.testing.expect(try configRead(allocator, io, fake.net(), .kaysanrooms, real_351) == .missing);
    try std.testing.expect(try configRead(allocator, io, fake.net(), .kaysanrooms, blank_build) == .blank);
    try std.testing.expect(try configRead(allocator, io, fake.net(), .kaysanrooms, blank_config) == .blank);
    try std.testing.expect(try configRead(allocator, io, fake.net(), .kaysanrooms, head) == .text);
    // A commit the copy doesn't have isn't read anywhere else (it was a 404 on the web).
    try std.testing.expectError(error.NotInCopy, configRead(allocator, io, fake.net(), .kaysanrooms, "0000000000000000000000000000000000000000"));
}

test "a Kaysanrooms head without its pin script is a head, not a version to install" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fixtures = @import("testing.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // `kaysanroomswithparse` is at a commit that has its pin script but no logger.
    var fake: net_mod.Fake = .{ .allocator = allocator };
    const ids = try fixtures.addKaysanHistory(allocator, &fake, &.{.{ .kind = .no_logger }}, &fixtures.kaysan_main_steps);
    fake.copies = try copiesIn(allocator, &tmp, "a");
    const fetched = try fetchCatalog(allocator, std.testing.io, fake.net(), .{ .entries = &.{} }, &.{ .kaysanrooms, .kaysanrooms_no_voices });
    try std.testing.expectEqual(@as(usize, 0), fetched.missed.len);
    const listing = fetched.listing;
    try std.testing.expectEqual(@as(usize, 2), listing.heads.len);
    try std.testing.expectEqual(catalog.Source.kaysanrooms, listing.heads[0].source);
    try std.testing.expectEqualStrings(ids.with_parse[0], listing.heads[0].commit);
    for (listing.entries) |entry| try std.testing.expect(entry.source != .kaysanrooms);
    try std.testing.expectEqual(@as(usize, 1), listing.entries.len);
    try std.testing.expectEqual(catalog.Source.kaysanrooms_no_voices, listing.entries[0].source);

    // A blank pin script is no entry either.
    var blank_fake: net_mod.Fake = .{ .allocator = allocator };
    _ = try fixtures.addKaysanHistory(allocator, &blank_fake, &.{.{ .kind = .blank_pin }}, &.{});
    blank_fake.copies = try copiesIn(allocator, &tmp, "b");
    const blank = try fetchCatalog(allocator, std.testing.io, blank_fake.net(), .{ .entries = &.{} }, &.{.kaysanrooms});
    try std.testing.expectEqual(@as(usize, 1), blank.listing.heads.len);
    try std.testing.expectEqual(@as(usize, 0), blank.listing.entries.len);

    // With no copy and gitlab.com failing, the Kaysanrooms part is missed.
    var failing: net_mod.Fake = .{ .allocator = allocator };
    try fixtures.addKaysanrooms(allocator, &failing);
    failing.copies = try copiesIn(allocator, &tmp, "c");
    try failing.failWith("https://gitlab.com/", .{ .status = 503 }, std.math.maxInt(usize));
    const failed = try fetchCatalog(allocator, std.testing.io, failing.net(), .{ .entries = &.{} }, &.{.kaysanrooms});
    try std.testing.expectEqual(@as(usize, 1), failed.missed.len);
}
