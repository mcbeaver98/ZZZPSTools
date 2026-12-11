//! The source repos on git.xeondev.com and gitea.com (or GitHub): their branch lists, files and archives.

const std = @import("std");
const catalog = @import("catalog.zig");
const net_mod = @import("net.zig");
const Net = net_mod.Net;

/// `forgejo` is any Forgejo or Gitea site: git.xeondev.com and gitea.com answer alike.
pub const Host = enum { github, forgejo };

pub const Repo = struct {
    host: Host,
    /// A `forgejo` repo's site, e.g. `gitea.com`. GitHub repos leave it empty.
    site: []const u8 = "",
    /// `<owner>/<name>`.
    path: []const u8,
    /// Short name for folders, e.g. `battlestats`.
    name: []const u8,
};

/// Battle-stats left GitHub (alliegatah/remielle-battlestats) for gitea.com on 2026-12-05,
/// keeping its history, so it keeps the name its folders and remembered commits use.
pub const battlestats: Repo = .{ .host = .forgejo, .site = "gitea.com", .path = "analytics.moe/analytics-server", .name = "battlestats" };
pub const remielle: Repo = .{ .host = .forgejo, .site = "git.xeondev.com", .path = "remielle/remielle", .name = "remielle" };
pub const thaumiel: Repo = .{ .host = .forgejo, .site = "git.xeondev.com", .path = "remielle/thaumiel", .name = "thaumiel" };
/// Battle-stats' own patch since 2026-12-05: thaumiel's `master` history, then its own commits.
pub const analytics_patch: Repo = .{ .host = .forgejo, .site = "gitea.com", .path = "analytics.moe/analytics-patch", .name = "analytics-patch" };

pub fn serverRepo(source: catalog.Source) Repo {
    return switch (source) {
        .battlestats => battlestats,
        .remielle => remielle,
    };
}

/// The repo `source`'s patch comes from.
pub fn patchRepo(source: catalog.Source) Repo {
    return switch (source) {
        .battlestats => analytics_patch,
        .remielle => thaumiel,
    };
}

pub fn branchesUrl(allocator: std.mem.Allocator, repo: Repo) ![]u8 {
    return switch (repo.host) {
        .github => std.fmt.allocPrint(allocator, "https://api.github.com/repos/{s}/branches?per_page=100", .{repo.path}),
        .forgejo => std.fmt.allocPrint(allocator, "https://{s}/api/v1/repos/{s}/branches?limit=50", .{ repo.site, repo.path }),
    };
}

/// `file` at `commit`. (git.xeondev.com's `/raw/commit/` links want a browser's cookies, seen
/// 2026-12-04; its API doesn't.)
pub fn fileUrl(allocator: std.mem.Allocator, repo: Repo, commit: []const u8, file: []const u8) ![]u8 {
    return switch (repo.host) {
        .github => std.fmt.allocPrint(allocator, "https://raw.githubusercontent.com/{s}/{s}/{s}", .{ repo.path, commit, file }),
        .forgejo => std.fmt.allocPrint(allocator, "https://{s}/api/v1/repos/{s}/raw/{s}?ref={s}", .{ repo.site, repo.path, file, commit }),
    };
}

/// The repo's git address, which sources are fetched from. (git.xeondev.com's archives need
/// signing in since 2026-10-31; git itself doesn't.)
pub fn gitUrl(allocator: std.mem.Allocator, repo: Repo) ![]u8 {
    return switch (repo.host) {
        .github => std.fmt.allocPrint(allocator, "https://github.com/{s}.git", .{repo.path}),
        .forgejo => std.fmt.allocPrint(allocator, "https://{s}/{s}.git", .{ repo.site, repo.path }),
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
            .forgejo => "id",
        }) orelse return error.UnexpectedReply;
        const time = if (stringField(commit, "timestamp")) |stamp| catalog.parseTimestamp(stamp) orelse 0 else 0;
        try branches.append(allocator, .{ .name = name, .commit = id, .time = time });
    }
    return branches.toOwnedSlice(allocator);
}

fn stringField(value: std.json.Value, name: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const found = value.object.get(name) orelse return null;
    return if (found == .string) found.string else null;
}

pub fn listBranches(allocator: std.mem.Allocator, io: std.Io, net: Net, repo: Repo) ![]Branch {
    return parseBranches(allocator, repo.host, try net.text(allocator, io, try branchesUrl(allocator, repo)));
}

/// A file at `commit`, or null when the branch doesn't have it.
fn fetchFile(allocator: std.mem.Allocator, io: std.Io, net: Net, repo: Repo, commit: []const u8, file: []const u8) !?[]u8 {
    return net.text(allocator, io, try fileUrl(allocator, repo, commit, file)) catch |err| switch (err) {
        error.NotFound => null,
        else => |e| e,
    };
}

/// What each branch of the patch `repo` supports, read from its files.
fn patchBranches(allocator: std.mem.Allocator, io: std.Io, net: Net, repo: Repo) ![]const catalog.PatchBranch {
    var patches: std.ArrayList(catalog.PatchBranch) = .empty;
    for (try listBranches(allocator, io, net, repo)) |branch| {
        const readme = try fetchFile(allocator, io, net, repo, branch.commit, "README.md") orelse continue;
        const launcher = try fetchFile(allocator, io, net, repo, branch.commit, "src/launcher.zig") orelse continue;
        const build_zon = try fetchFile(allocator, io, net, repo, branch.commit, "build.zig.zon") orelse continue;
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
pub const sources = [_]catalog.Source{ .battlestats, .remielle };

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
    /// The sources that were to be read (`toRead`); the others have no part in `listing`.
    read: []const catalog.Source,

    /// Why `source`'s part is the saved one, or null when it's fresh (or wasn't read).
    pub fn missedFor(self: Fetched, source: catalog.Source) ?Missed {
        for (self.missed) |missed| if (missed.source == source) return missed;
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
    }
    return .{
        .listing = .{ .entries = try entries.toOwnedSlice(allocator), .heads = try heads.toOwnedSlice(allocator) },
        .missed = try missed.toOwnedSlice(allocator),
        .read = read,
    };
}

/// `source`'s part of the list: its versions, and the heads of its used server branches.
fn readSource(allocator: std.mem.Allocator, io: std.Io, net: Net, source: catalog.Source) !catalog.Listing {
    const repo = serverRepo(source);
    var servers: std.ArrayList(catalog.ServerBranch) = .empty;
    var heads: std.ArrayList(catalog.Head) = .empty;
    for (try listBranches(allocator, io, net, repo)) |branch| {
        if (!catalog.serverBranchUsed(branch.name)) continue;
        const config = try fetchFile(allocator, io, net, repo, branch.commit, "dpsv/config.zon") orelse continue;
        const build_zon = try fetchFile(allocator, io, net, repo, branch.commit, "build.zig.zon") orelse continue;
        const server: catalog.ServerBranch = .{
            .name = branch.name,
            .commit = branch.commit,
            .zig = catalog.minimumZig(allocator, build_zon) catch continue,
            .versions = catalog.configVersions(allocator, config) catch continue,
        };
        try servers.append(allocator, server);
        try heads.append(allocator, .{ .source = source, .branch = server.name, .commit = server.commit, .zig = server.zig, .versions = server.versions });
    }
    return .{ .entries = try catalog.pair(allocator, source, servers.items, try patchBranches(allocator, io, net, patchRepo(source))), .heads = heads.items };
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
    const listing = (try fetchCatalog(allocator, std.testing.io, fake.net(), .{ .entries = &.{} }, &sources)).listing;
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
    const fetched = try fetchCatalog(allocator, std.testing.io, fake.net(), .{ .entries = &.{ state_sample, kept }, .heads = &.{saved_head} }, &sources);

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
    const offline = try fetchCatalog(allocator, std.testing.io, fake.net(), .{ .entries = &.{ state_sample, kept }, .heads = &.{saved_head} }, &sources);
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

    const listing = (try fetchCatalog(allocator, std.testing.io, fake.net(), .{ .entries = &.{} }, &sources)).listing;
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

    const listing = (try fetchCatalog(allocator, std.testing.io, fake.net(), .{ .entries = &.{} }, &sources)).listing;
    for (listing.entries) |entry| try std.testing.expect(entry.source != .battlestats);
    const head = catalog.headOf(listing.heads, .battlestats, "0.1.x").?;
    try std.testing.expectEqualStrings(newest, head.commit);
    try std.testing.expectEqualStrings("0.16.0", head.zig);
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", head.versions[0]);
}
