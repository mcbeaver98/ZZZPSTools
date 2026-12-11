//! The hosts' commit lists, what a commit's own files say (remembered in `commits.zon`), and
//! turning an older server commit into a version entry with the patch for its game version.

const std = @import("std");
const zift = @import("zift");
const catalog = @import("catalog.zig");
const game = @import("game.zig");
const hosts = @import("hosts.zig");
const net_mod = @import("net.zig");
const words = @import("words.zig");
const Events = @import("events.zig").Events;

pub const page_size = 20;
pub const cache_file = "commits.zon";
/// How many pages of each patch branch the patch search reads at most.
const patch_pages = 5;

pub const Commit = struct {
    /// 40 hexadecimal characters.
    id: []const u8,
    /// `YYYY-MM-DD`, the committer's date in UTC.
    date: []const u8,
    /// The message's first line, whole.
    summary: []const u8,
    /// The whole message, with Windows line endings made plain and blank space at its end
    /// removed. "" in tests that don't need it.
    message: []const u8 = "",
};

/// What a commit's own files say. Fixed for a commit, so it's remembered, except for a blank,
/// which is often a bad read and is only used by the command that read it (see `keepable`).
pub const Facts = struct {
    /// `hosts.Repo.name`: "battlestats", "remielle", "thaumiel", "analytics-patch".
    repo: []const u8,
    commit: []const u8,
    /// Server: dpsv/config.zon's versions. Patch: the README's one version. Empty when the file
    /// is missing or unreadable; such facts are never saved.
    versions: []const []const u8 = &.{},
    /// minimum_zig_version: null until read, "" when missing or unreadable (saved as null).
    zig: ?[]const u8 = null,
    /// Patch only, from src/launcher.zig: null until read, "" when unusable (saved as null).
    exe_name: ?[]const u8 = null,
};

/// What of `facts` commits.zon keeps: nothing when it names no game version, and a Zig version or
/// game program that said nothing as not read yet. So a blank is read again by the next command.
fn keepable(facts: Facts) ?Facts {
    if (facts.versions.len == 0) return null;
    var kept = facts;
    if (kept.zig) |zig| if (zig.len == 0) {
        kept.zig = null;
    };
    if (kept.exe_name) |name| if (name.len == 0) {
        kept.exe_name = null;
    };
    return kept;
}

/// commits.zon. `load` never fails except for OutOfMemory; `save` writes atomically and ignores
/// failures. Neither keeps a blank (`keepable`), though one stays in memory for this command.
pub const Cache = struct {
    facts: std.ArrayList(Facts) = .empty,
    changed: bool = false,

    /// What `commits.zon` holds.
    const Saved = struct { facts: []const Facts = &.{} };

    /// A missing, damaged or unreadable `commits.zon` in `root` gives an empty cache.
    pub fn load(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir) !Cache {
        const text = root.readFileAllocOptions(io, cache_file, allocator, .limited(16 * 1024 * 1024), .of(u8), 0) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return .{},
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
            error.ParseZon => return .{},
        };
        var cache: Cache = .{};
        for (saved.facts) |facts| if (keepable(facts)) |kept| try cache.facts.append(allocator, kept);
        return cache;
    }

    /// Writes `commits.zon` in `root` through a temporary file and a rename. A cache that can't
    /// be written is only a cache: it's left as it is, and still `changed`.
    pub fn save(self: *Cache, allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir) void {
        self.write(allocator, io, root) catch return;
        self.changed = false;
    }

    fn write(self: *Cache, allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir) !void {
        var kept: std.ArrayList(Facts) = .empty;
        defer kept.deinit(allocator);
        for (self.facts.items) |facts| if (keepable(facts)) |worth| try kept.append(allocator, worth);
        var atomic = try root.createFileAtomic(io, cache_file, .{ .replace = true });
        defer atomic.deinit(io);
        var buffer: [4096]u8 = undefined;
        var writer = atomic.file.writer(io, &buffer);
        try std.zon.stringify.serialize(Saved{ .facts = kept.items }, .{}, &writer.interface);
        try writer.interface.writeByte('\n');
        try writer.interface.flush();
        try atomic.replace(io);
    }

    /// The facts remembered for `commit` of the repo named `repo`. Adding facts moves them.
    fn find(self: *Cache, repo: []const u8, commit: []const u8) ?*Facts {
        for (self.facts.items) |*facts| {
            if (std.mem.eql(u8, facts.repo, repo) and std.mem.eql(u8, facts.commit, commit)) return facts;
        }
        return null;
    }

    /// Forgets the repo named `repo`'s facts that name no game version, so this command reads
    /// them again when they're next needed. Removing facts moves the others.
    fn dropBlanks(self: *Cache, repo: []const u8) void {
        var at: usize = 0;
        while (at < self.facts.items.len) {
            const facts = self.facts.items[at];
            if (facts.versions.len == 0 and std.mem.eql(u8, facts.repo, repo)) {
                _ = self.facts.orderedRemove(at);
            } else at += 1;
        }
    }
};

pub const Context = struct {
    /// An arena: everything returned is allocated with it.
    allocator: std.mem.Allocator,
    io: std.Io,
    net: net_mod.Net,
    events: Events,
    /// The ZZZPSTools folder, for commits.zon.
    root: std.Io.Dir,
    cache: *Cache,
};

pub fn listUrl(allocator: std.mem.Allocator, repo: hosts.Repo, branch: []const u8, page: usize) ![]u8 {
    return switch (repo.host) {
        .github => std.fmt.allocPrint(allocator, "https://api.github.com/repos/{s}/commits?sha={s}&per_page={d}&page={d}", .{ repo.path, branch, page_size, page }),
        .forgejo => std.fmt.allocPrint(allocator, "https://{s}/api/v1/repos/{s}/commits?sha={s}&limit={d}&page={d}&stat=false&verification=false&files=false", .{ repo.site, repo.path, branch, page_size, page }),
    };
}

pub fn lookupUrl(allocator: std.mem.Allocator, repo: hosts.Repo, id: []const u8) ![]u8 {
    return switch (repo.host) {
        .github => std.fmt.allocPrint(allocator, "https://api.github.com/repos/{s}/commits/{s}", .{ repo.path, id }),
        .forgejo => std.fmt.allocPrint(allocator, "https://{s}/api/v1/repos/{s}/git/commits/{s}?stat=false&verification=false&files=false", .{ repo.site, repo.path, id }),
    };
}

/// A commit list as either host sends it: `error.UnexpectedReply` for anything else.
pub fn parseList(allocator: std.mem.Allocator, text: []const u8) ![]Commit {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, text, .{}) catch return error.UnexpectedReply;
    if (parsed != .array) return error.UnexpectedReply;
    const found = try allocator.alloc(Commit, parsed.array.items.len);
    for (parsed.array.items, found) |item, *commit| commit.* = try commitOf(allocator, item);
    return found;
}

/// One commit, as a lookup gives it: `error.UnexpectedReply` for anything else.
pub fn parseOne(allocator: std.mem.Allocator, text: []const u8) !Commit {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, text, .{}) catch return error.UnexpectedReply;
    return commitOf(allocator, parsed);
}

/// `{"sha": …, "commit": {"message": …, "committer": {"date": …}}}`, the same on both hosts.
fn commitOf(allocator: std.mem.Allocator, item: std.json.Value) !Commit {
    const id = stringField(item, "sha") orelse return error.UnexpectedReply;
    if (id.len != 40) return error.UnexpectedReply;
    for (id) |char| if (!std.ascii.isHex(char)) return error.UnexpectedReply;
    const commit = objectField(item, "commit") orelse return error.UnexpectedReply;
    const message = stringField(commit, "message") orelse return error.UnexpectedReply;
    const committer = objectField(commit, "committer") orelse return error.UnexpectedReply;
    const seconds = catalog.parseTimestamp(stringField(committer, "date") orelse return error.UnexpectedReply) orelse return error.UnexpectedReply;
    const line = message[0 .. std.mem.indexOfScalar(u8, message, '\n') orelse message.len];
    const plain = try std.mem.replaceOwned(u8, allocator, message, "\r\n", "\n");
    return .{
        .id = id,
        .date = try utcDate(allocator, seconds),
        .summary = std.mem.trimEnd(u8, line, "\r"),
        .message = std.mem.trimEnd(u8, plain, " \t\r\n"),
    };
}

/// A commit message as the window shows it (gui-design spec 9).
pub const Shown = struct {
    title: []const u8,
    /// What Show details shows: "" when there's nothing more.
    details: []const u8,
};

/// `Co-Authored-By:` lines are dropped (any case, leading spaces allowed). A pull request's
/// merge ("Merge pull request #8 from …") takes its next non-blank line as the title, since
/// its own says nothing; with no next line it keeps its own. The details are the lines after
/// the title, without blank lines at either end.
pub fn shown(allocator: std.mem.Allocator, message: []const u8) !Shown {
    var kept: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, message, '\n');
    while (lines.next()) |raw| {
        const text = std.mem.trimEnd(u8, raw, "\r");
        if (std.ascii.startsWithIgnoreCase(std.mem.trimStart(u8, text, " \t"), "co-authored-by:")) continue;
        try kept.append(allocator, text);
    }
    var at: usize = 0;
    while (at < kept.items.len and isBlank(kept.items[at])) at += 1;
    if (at == kept.items.len) return .{ .title = "", .details = "" };
    var title = kept.items[at];
    at += 1;
    if (std.mem.startsWith(u8, title, "Merge pull request #")) {
        var next = at;
        while (next < kept.items.len and isBlank(kept.items[next])) next += 1;
        if (next < kept.items.len) {
            title = kept.items[next];
            at = next + 1;
        }
    }
    while (at < kept.items.len and isBlank(kept.items[at])) at += 1;
    var end = kept.items.len;
    while (end > at and isBlank(kept.items[end - 1])) end -= 1;
    return .{ .title = title, .details = try std.mem.join(allocator, "\n", kept.items[at..end]) };
}

fn isBlank(text: []const u8) bool {
    return std.mem.trim(u8, text, " \t\r").len == 0;
}

/// Whether `message` merges one branch into another ("Merge branch 'a' into b",
/// "Merge remote-tracking branch 'origin/a'"), which the window's commit list leaves out.
pub fn mergesBranches(message: []const u8) bool {
    return std.mem.startsWith(u8, message, "Merge branch ") or
        std.mem.startsWith(u8, message, "Merge remote-tracking branch ");
}

fn objectField(value: std.json.Value, name: []const u8) ?std.json.Value {
    if (value != .object) return null;
    const found = value.object.get(name) orelse return null;
    return if (found == .object) found else null;
}

fn stringField(value: std.json.Value, name: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const found = value.object.get(name) orelse return null;
    return if (found == .string) found.string else null;
}

/// `2026-09-25` for `seconds` since 1970, in UTC.
fn utcDate(allocator: std.mem.Allocator, seconds: i64) ![]u8 {
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(seconds, 0)) };
    const day = epoch.getEpochDay().calculateYearDay();
    const month_day = day.calculateMonthDay();
    return std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2}", .{ day.year, month_day.month.numeric(), month_day.day_index + 1 });
}

/// Page `page` (from 1) of `branch`'s commits, newest first.
pub fn list(ctx: Context, repo: hosts.Repo, branch: []const u8, page: usize) ![]Commit {
    return parseList(ctx.allocator, try ctx.net.text(ctx.allocator, ctx.io, try listUrl(ctx.allocator, repo, branch, page)));
}

/// The commit `id` (7 to 40 hex) names, or null when the host doesn't know it.
pub fn lookup(ctx: Context, repo: hosts.Repo, id: []const u8) !?Commit {
    const text = ctx.net.text(ctx.allocator, ctx.io, try lookupUrl(ctx.allocator, repo, id)) catch |err| switch (err) {
        error.NotFound => return null,
        else => |e| return e,
    };
    return try parseOne(ctx.allocator, text);
}

/// A server commit's game versions (remembered). A network failure is returned, not remembered.
pub fn serverVersions(ctx: Context, repo: hosts.Repo, commit: []const u8) ![]const []const u8 {
    return (try factsOf(ctx, repo, commit, .config)).versions;
}

/// Where a commit's game versions are written: a server's config, or the patch's README.
const VersionsFile = enum { config, readme };

/// The facts remembered for `commit`, reading its game versions first when there are none.
/// The pointer is good until facts are added.
fn factsOf(ctx: Context, repo: hosts.Repo, commit: []const u8, file: VersionsFile) !*Facts {
    if (ctx.cache.find(repo.name, commit)) |found| return found;
    const versions: []const []const u8 = switch (file) {
        .config => if (try readFile(ctx, repo, commit, "dpsv/config.zon")) |text| catalog.configVersions(ctx.allocator, text) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => &.{},
        } else &.{},
        .readme => readme: {
            const text = try readFile(ctx, repo, commit, "README.md") orelse break :readme &.{};
            const version = catalog.readmeVersion(text) orelse break :readme &.{};
            break :readme try ctx.allocator.dupe([]const u8, &.{version});
        },
    };
    try ctx.cache.facts.append(ctx.allocator, .{ .repo = repo.name, .commit = try ctx.allocator.dupe(u8, commit), .versions = versions });
    ctx.cache.changed = true;
    return &ctx.cache.facts.items[ctx.cache.facts.items.len - 1];
}

/// `minimum_zig_version` from the commit's `build.zig.zon` (remembered): "" when it can't be read.
fn zigOf(ctx: Context, repo: hosts.Repo, facts: *Facts) ![]const u8 {
    if (facts.zig) |zig| return zig;
    const zig: []const u8 = if (try readFile(ctx, repo, facts.commit, "build.zig.zon")) |text| catalog.minimumZig(ctx.allocator, text) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => "",
    } else "";
    facts.zig = zig;
    ctx.cache.changed = true;
    return zig;
}

/// The game program a patch commit's `src/launcher.zig` starts (remembered): "" when unusable.
fn exeOf(ctx: Context, repo: hosts.Repo, facts: *Facts) ![]const u8 {
    if (facts.exe_name) |name| return name;
    const launcher = try readFile(ctx, repo, facts.commit, "src/launcher.zig");
    const name: []const u8 = if (launcher) |text| catalog.exeName(text) orelse "" else "";
    facts.exe_name = name;
    ctx.cache.changed = true;
    return name;
}

/// `file` at `commit`, or null when the commit doesn't have it.
fn readFile(ctx: Context, repo: hosts.Repo, commit: []const u8, file: []const u8) !?[]u8 {
    return ctx.net.text(ctx.allocator, ctx.io, try hosts.fileUrl(ctx.allocator, repo, commit, file)) catch |err| switch (err) {
        error.NotFound => null,
        else => |e| e,
    };
}

/// A patch commit and the game program it starts.
const Patch = struct { part: catalog.Part, exe_name: []const u8 };

/// The version entry for server `commit` of `source`'s `branch`, with its patch (spec 3.4).
/// Says why and returns null when it can't be installed. A download that fails on the way is
/// explained, naming its site: `error.Reported`. Ctrl+C stops the patch search:
/// `error.Interrupted`. What was read is remembered either way.
pub fn entryFor(ctx: Context, listing: catalog.Listing, source: catalog.Source, branch: []const u8, commit: []const u8) !?catalog.Entry {
    defer if (ctx.cache.changed) ctx.cache.save(ctx.allocator, ctx.io, ctx.root);
    return check(ctx, listing, source, branch, commit) catch |err| {
        const failed: anyerror = err;
        if (failed == error.OutOfMemory or failed == error.Canceled or failed == error.Interrupted) return failed;
        ctx.events.say(.failure, "Can't check commit {s} right now, because a download it needs failed.", .{shortId(commit)});
        words.explain(ctx.events, failed, ctx.net.lastFailure());
        return error.Reported;
    };
}

fn check(ctx: Context, listing: catalog.Listing, source: catalog.Source, branch: []const u8, commit: []const u8) !?catalog.Entry {
    const repo = hosts.serverRepo(source);
    const id = shortId(commit);
    const server = try factsOf(ctx, repo, commit, .config);
    const version = catalog.newestVersion(server.versions) orelse {
        ctx.events.say(.failure, "Commit {s} doesn't say which game version it's for (its dpsv/config.zon is missing or can't be read), so it can't be installed.", .{id});
        return null;
    };
    const zig = try zigOf(ctx, repo, server);
    if (!buildableZig(zig)) {
        ctx.events.say(.failure, "Commit {s} needs a test build of Zig ({s}), which ZZZPSTools can't download, so it can't be installed.", .{ id, if (zig.len == 0) "unknown" else zig });
        return null;
    }
    var blank: usize = 0;
    const patch = listedPatch(listing, source, branch, version) orelse try findPatch(ctx, source, version, &blank) orelse {
        // A blank is often a bad read, so the patch may be among them, and picking the commit
        // again reads them again.
        if (blank != 0) ctx.cache.dropBlanks(hosts.patchRepo(source).name);
        switch (blank) {
            0 => ctx.events.say(.failure, "No patch was made for {s}, so commit {s} can't be installed.", .{ version, id }),
            1 => ctx.events.say(.failure, "No patch for {s} was found, but 1 patch commit didn't say which version it's for right now, so it may be that one. Try again later.", .{version}),
            else => ctx.events.say(.failure, "No patch for {s} was found, but {d} patch commits didn't say which version they're for right now, so it may be one of them. Try again later.", .{ version, blank }),
        }
        return null;
    };
    if (!buildableZig(patch.part.zig) or patch.exe_name.len == 0) {
        ctx.events.say(.failure, "The patch for {s} (commit {s}) can't be built by ZZZPSTools, so commit {s} can't be installed.", .{ version, shortId(patch.part.commit), id });
        return null;
    }
    return .{
        .source = source,
        .client_version = version,
        .server = .{ .branch = branch, .commit = commit, .zig = zig },
        .patch = patch.part,
        .exe_name = patch.exe_name,
    };
}

/// `from`, the versions in between and `to`, oldest first, from the history of `source`'s patch
/// branch `branch`: a good guess at the steps a game takes, since each version a server supports gets a
/// patch (stepped-updates spec 3.1). Empty when there's no guess: `from` or `to` isn't there, a
/// commit's README doesn't say, or a download fails. That's a note for the log and nothing else,
/// because a guess never blocks anything. Ctrl+C is `error.Interrupted`.
pub fn likelySteps(ctx: Context, source: catalog.Source, branch: []const u8, from: []const u8, to: []const u8) ![]const []const u8 {
    defer if (ctx.cache.changed) ctx.cache.save(ctx.allocator, ctx.io, ctx.root);
    return readSteps(ctx, hosts.patchRepo(source), branch, from, to) catch |err| {
        const failed: anyerror = err;
        if (failed == error.OutOfMemory or failed == error.Canceled or failed == error.Interrupted) return failed;
        ctx.events.note("no likely steps from {s} to {s}: {s}", .{ from, to, @errorName(failed) });
        return &.{};
    };
}

fn readSteps(ctx: Context, repo: hosts.Repo, branch: []const u8, from: []const u8, to: []const u8) ![]const []const u8 {
    var newest_first: std.ArrayList([]const u8) = .empty;
    for (1..patch_pages + 1) |page| {
        if (zift.stopRequested()) return error.Interrupted;
        const commits = try list(ctx, repo, branch, page);
        for (commits) |commit| {
            if (zift.stopRequested()) return error.Interrupted;
            const named = (try factsOf(ctx, repo, commit.id, .readme)).versions;
            if (named.len == 0) return error.PatchCommitSaysNoVersion;
            const version = named[0];
            if (game.sameStep(version, from)) {
                if (newest_first.items.len == 0 or !game.sameStep(newest_first.items[0], to)) return error.TargetNotInHistory;
                try newest_first.append(ctx.allocator, from);
                std.mem.reverse([]const u8, newest_first.items);
                return newest_first.items;
            }
            if (catalog.compareVersions(version, to) == .gt or catalog.compareVersions(version, from) != .gt) continue;
            if (newest_first.getLastOrNull()) |last| if (catalog.compareVersions(version, last) != .lt) continue;
            try newest_first.append(ctx.allocator, version);
        }
        if (commits.len < page_size) break;
    }
    return error.GameVersionNotInHistory;
}

/// The newest commit on `source`'s `branch` for the game version `version`, as a version entry
/// with its patch, or null when there's none, when no patch was made for it, or when it can't be
/// told right now (spec 3.4). What it found stays in the log: finding nothing is an answer here,
/// not a failure. Ctrl+C is `error.Interrupted`.
pub fn forVersion(ctx: Context, listing: catalog.Listing, source: catalog.Source, branch: []const u8, version: []const u8) !?catalog.Entry {
    defer if (ctx.cache.changed) ctx.cache.save(ctx.allocator, ctx.io, ctx.root);
    ctx.events.say(.info, "Looking for a server for {s}...", .{version});
    var quiet = ctx;
    quiet.events = try ctx.events.quiet(ctx.allocator);
    const commit = findServerCommit(quiet, hosts.serverRepo(source), branch, version) catch |err| {
        const failed: anyerror = err;
        if (failed == error.OutOfMemory or failed == error.Canceled or failed == error.Interrupted) return failed;
        ctx.events.note("no server commit for {s}: {s}", .{ version, @errorName(failed) });
        return null;
    } orelse return null;
    return entryFor(quiet, listing, source, branch, commit) catch |err| switch (err) {
        error.Reported => null,
        else => |e| e,
    };
}

fn findServerCommit(ctx: Context, repo: hosts.Repo, branch: []const u8, version: []const u8) !?[]const u8 {
    for (1..patch_pages + 1) |page| {
        if (zift.stopRequested()) return error.Interrupted;
        const commits = try list(ctx, repo, branch, page);
        for (commits) |commit| {
            if (zift.stopRequested()) return error.Interrupted;
            const newest = catalog.newestVersion((try factsOf(ctx, repo, commit.id, .config)).versions) orelse continue;
            if (game.sameStep(newest, version)) return commit.id;
        }
        if (commits.len < page_size) break;
    }
    return null;
}

/// A Zig version ZZZPSTools can download: known, and not a development build.
fn buildableZig(zig: []const u8) bool {
    return zig.len != 0 and !catalog.isDevelopmentZig(zig);
}

fn shortId(commit: []const u8) []const u8 {
    return commit[0..@min(commit.len, 12)];
}

/// The version list's patch for `version` on `source`'s `branch`, when it has one.
fn listedPatch(listing: catalog.Listing, source: catalog.Source, branch: []const u8, version: []const u8) ?Patch {
    for (listing.entries) |entry| {
        if (entry.source != source or !std.mem.eql(u8, entry.server.branch, branch)) continue;
        if (std.mem.eql(u8, entry.client_version, version)) return .{ .part = entry.patch, .exe_name = entry.exe_name };
    }
    return null;
}

/// The newest patch commit by date whose README names `version`, from the history of every
/// branch of `source`'s patch, with its Zig version and game program. Null when no patch was made for it.
/// `blank` is set to how many of the patch commits read had no README version (each once).
/// Ctrl+C is noticed before each page and each README: `error.Interrupted`.
fn findPatch(ctx: Context, source: catalog.Source, version: []const u8, blank: *usize) !?Patch {
    ctx.events.say(.info, "Looking for the patch for {s}...", .{version});
    const repo = hosts.patchRepo(source);
    var read: std.StringHashMapUnmanaged(void) = .empty;
    var best: ?struct { branch: []const u8, commit: Commit } = null;
    for (try hosts.listBranches(ctx.allocator, ctx.io, ctx.net, repo)) |branch| {
        for (1..patch_pages + 1) |page| {
            if (zift.stopRequested()) return error.Interrupted;
            const commits = try list(ctx, repo, branch.name, page);
            for (commits) |commit| {
                if (zift.stopRequested()) return error.Interrupted;
                if ((try read.getOrPut(ctx.allocator, commit.id)).found_existing) continue;
                const named = (try factsOf(ctx, repo, commit.id, .readme)).versions;
                if (named.len == 0) blank.* += 1;
                if (named.len == 0 or !std.mem.eql(u8, named[0], version)) continue;
                // A list is newest first, so on the same day the one found first is newer.
                if (best) |found| if (std.mem.order(u8, commit.date, found.commit.date) != .gt) continue;
                best = .{ .branch = branch.name, .commit = commit };
            }
            if (commits.len < page_size) break;
        }
    }
    const found = best orelse return null;
    const facts = try factsOf(ctx, repo, found.commit.id, .readme);
    return .{
        .part = .{ .branch = found.branch, .commit = found.commit.id, .zig = try zigOf(ctx, repo, facts) },
        .exe_name = try exeOf(ctx, repo, facts),
    };
}

const testing = @import("testing.zig");
const Recorder = @import("events.zig").Recorder;

/// A ZZZPSTools folder (the tmp dir) with its commit cache, and the pretend repos with their history.
pub const World = struct {
    allocator: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    fake: net_mod.Fake,
    recorder: Recorder,
    cache: Cache = .{},

    pub fn create(allocator: std.mem.Allocator) !*World {
        const io = std.testing.io;
        const self = try allocator.create(World);
        self.* = .{ .allocator = allocator, .tmp = std.testing.tmpDir(.{}), .fake = .{ .allocator = allocator }, .recorder = .init(allocator, &.{}) };
        errdefer self.tmp.cleanup();
        try self.tmp.dir.createDirPath(io, "scratch");
        const scratch = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &self.tmp.sub_path, "scratch" });
        try testing.addRemote(allocator, &self.fake);
        try testing.addDownloads(allocator, io, &self.fake, scratch);
        try testing.addHistory(allocator, &self.fake);
        self.cache = try .load(allocator, io, self.tmp.dir);
        return self;
    }

    pub fn context(self: *World) Context {
        return .{ .allocator = self.allocator, .io = std.testing.io, .net = self.fake.net(), .events = self.recorder.events(), .root = self.tmp.dir, .cache = &self.cache };
    }
};

test "the window's title and details for a commit message" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const cases = [_]struct { message: []const u8, title: []const u8, details: []const u8 }{
        .{ .message = "fix(x): y", .title = "fix(x): y", .details = "" },
        .{ .message = "Add a\n\nLonger text.\nMore.\n\nCo-Authored-By: Someone <a@example.com>", .title = "Add a", .details = "Longer text.\nMore." },
        .{ .message = "Add b\n\n  co-authored-by: Someone <a@example.com>", .title = "Add b", .details = "" },
        .{ .message = "Merge pull request #8 from someone/branch\n\nFix the build on 3.4.2", .title = "Fix the build on 3.4.2", .details = "" },
        .{ .message = "Merge pull request #10 from a/b\n\nTitle line\n\nBody", .title = "Title line", .details = "Body" },
        .{ .message = "Merge pull request #9 from someone/branch", .title = "Merge pull request #9 from someone/branch", .details = "" },
        // Forgejo and Gitea name the pull request in their own title, so it stays.
        .{ .message = "Merge pull request 'Fix the build' (#8) from a/b into main\n\nMore", .title = "Merge pull request 'Fix the build' (#8) from a/b into main", .details = "More" },
        .{ .message = "更新到 3.4.2\n\n说明", .title = "更新到 3.4.2", .details = "说明" },
    };
    for (cases) |case| {
        const got = try shown(allocator, case.message);
        try std.testing.expectEqualStrings(case.title, got.title);
        try std.testing.expectEqualStrings(case.details, got.details);
    }
}

test "merges of one branch into another are left out of the window's list" {
    try std.testing.expect(mergesBranches("Merge branch 'main' into dev"));
    try std.testing.expect(mergesBranches("Merge remote-tracking branch 'origin/main'\n\nx"));
    try std.testing.expect(!mergesBranches("Merge pull request #8 from x/y"));
    try std.testing.expect(!mergesBranches("Merge pull request 'Fix the build' (#8) from a/b into main"));
    try std.testing.expect(!mergesBranches("Merged the fix"));
    try std.testing.expect(!mergesBranches(""));
}

test "commit lists and single commits parse from both hosts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const github = try parseList(allocator,
        \\[{"sha":"99b9293b95950043ef45d7e901624c6c56791238","node_id":"C_kwDO","commit":{"author":{"name":"a","email":"a@example.com","date":"2026-09-25T16:30:12Z"},"committer":{"name":"a","email":"a@example.com","date":"2026-09-25T16:33:43Z"},"message":"fix(rmpb): correct properties descriptor typo in 3.3.4\n\nThe descriptor was misspelled.","comment_count":0},"parents":[{"sha":"9fe4af0447"}]}]
    );
    try std.testing.expectEqual(@as(usize, 1), github.len);
    try std.testing.expectEqualStrings("99b9293b95950043ef45d7e901624c6c56791238", github[0].id);
    try std.testing.expectEqualStrings("2026-09-25", github[0].date);
    try std.testing.expectEqualStrings("fix(rmpb): correct properties descriptor typo in 3.3.4", github[0].summary);
    try std.testing.expectEqualStrings("fix(rmpb): correct properties descriptor typo in 3.3.4\n\nThe descriptor was misspelled.", github[0].message);

    // git.xeondev.com gives the committer's own time zone: 01:30 at +03:00 is still the 25th in UTC.
    const forgejo = try parseList(allocator,
        \\[{"url":"x","sha":"287bc03fc6c4b4d1a7e2f3b8c9d0e1f2a3b4c5d6","created":"2026-09-26T01:30:00+03:00","commit":{"url":"x","author":{"name":"a","email":"a@example.com","date":"2026-09-26T01:30:00+03:00"},"committer":{"name":"a","email":"a@example.com","date":"2026-09-26T01:30:00+03:00"},"message":"Update to v3.3.4 Rev. 19293654\n","tree":{"sha":"x"}},"author":null,"committer":null,"parents":[],"files":null,"stats":null}]
    );
    try std.testing.expectEqual(@as(usize, 1), forgejo.len);
    try std.testing.expectEqualStrings("287bc03fc6c4b4d1a7e2f3b8c9d0e1f2a3b4c5d6", forgejo[0].id);
    try std.testing.expectEqualStrings("2026-09-25", forgejo[0].date);
    try std.testing.expectEqualStrings("Update to v3.3.4 Rev. 19293654", forgejo[0].summary);
    try std.testing.expectEqualStrings("Update to v3.3.4 Rev. 19293654", forgejo[0].message);

    // A lookup gives one commit, not a list. A message written on Windows ends its lines with \r\n.
    const one = try parseOne(allocator,
        \\{"sha":"ca791b3cc9a1e2f3a4b5c6d7e8f9a0b1c2d3e4f5","commit":{"committer":{"date":"2026-09-22T17:47:34Z"},"message":"Update to v3.3.3 Rev. 19166057\r\n\r\nNew resources."}}
    );
    try std.testing.expectEqualStrings("ca791b3cc9a1e2f3a4b5c6d7e8f9a0b1c2d3e4f5", one.id);
    try std.testing.expectEqualStrings("2026-09-22", one.date);
    try std.testing.expectEqualStrings("Update to v3.3.3 Rev. 19166057", one.summary);
    try std.testing.expectEqualStrings("Update to v3.3.3 Rev. 19166057\n\nNew resources.", one.message);

    try std.testing.expectError(error.UnexpectedReply, parseList(allocator, "{\"message\":\"Not Found\"}"));
    try std.testing.expectError(error.UnexpectedReply, parseOne(allocator, "[]"));
    // An id too short to show 12 characters of isn't a commit.
    try std.testing.expectError(error.UnexpectedReply, parseOne(allocator,
        \\{"sha":"ca791b","commit":{"committer":{"date":"2026-09-22T17:47:34Z"},"message":"x"}}
    ));
}

test "commit list and lookup addresses match what each host serves" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.create(allocator);
    defer world.tmp.cleanup();
    try std.testing.expectEqualStrings("https://gitea.com/api/v1/repos/analytics.moe/analytics-server/commits?sha=0.1.x&limit=20&page=2&stat=false&verification=false&files=false", try listUrl(allocator, hosts.battlestats, "0.1.x", 2));
    try std.testing.expectEqualStrings("https://git.xeondev.com/api/v1/repos/remielle/remielle/commits?sha=0.1.x&limit=20&page=1&stat=false&verification=false&files=false", try listUrl(allocator, hosts.remielle, "0.1.x", 1));
    try std.testing.expectEqualStrings("https://gitea.com/api/v1/repos/analytics.moe/analytics-server/git/commits/9fe4af0447?stat=false&verification=false&files=false", try lookupUrl(allocator, hosts.battlestats, "9fe4af0447"));
    try std.testing.expectEqualStrings("https://git.xeondev.com/api/v1/repos/remielle/remielle/git/commits/287bc03fc6?stat=false&verification=false&files=false", try lookupUrl(allocator, hosts.remielle, "287bc03fc6"));

    // The pretend history is served there: battle-stats' first page holds 20, the second the rest.
    const ctx = world.context();
    const first = try list(ctx, hosts.battlestats, "0.1.x", 1);
    try std.testing.expectEqual(@as(usize, page_size), first.len);
    try std.testing.expectEqualStrings(testing.battlestats_commit, first[0].id);
    try std.testing.expectEqualStrings("fix(rmpb): correct properties typo", first[0].summary);
    try std.testing.expectEqualStrings(testing.history.v333, first[2].id);
    try std.testing.expectEqualStrings("2026-09-22", first[2].date);
    const second = try list(ctx, hosts.battlestats, "0.1.x", 2);
    try std.testing.expectEqual(@as(usize, 2), second.len);
    try std.testing.expectEqualStrings(testing.history.v330, second[0].id);
    const upstream = try list(ctx, hosts.remielle, "0.1.x", 1);
    try std.testing.expectEqualStrings(testing.history.upstream333, upstream[1].id);

    // A short id is looked up to the whole one. One the host doesn't know is null: Gitea
    // answers 404 for it, and that isn't retried.
    try std.testing.expectEqualStrings(testing.history.v333, (try lookup(ctx, hosts.battlestats, "a333000")).?.id);
    try std.testing.expectEqualStrings(testing.history.upstream333, (try lookup(ctx, hosts.remielle, "c333000")).?.id);
    try world.fake.failWith(try lookupUrl(allocator, hosts.battlestats, "0000000"), .{ .status = 404 }, std.math.maxInt(usize));
    world.fake.requests = 0;
    try std.testing.expect(try lookup(ctx, hosts.battlestats, "0000000") == null);
    try std.testing.expectEqual(@as(usize, 1), world.fake.requests);
    try std.testing.expect(try lookup(ctx, hosts.remielle, "0000000") == null);
}

test "an older commit becomes a version entry with the patch for its game version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.create(allocator);
    defer world.tmp.cleanup();
    const ctx = world.context();
    const listing = (try hosts.fetchCatalog(allocator, std.testing.io, world.fake.net(), .{ .entries = &.{} }, &hosts.sources)).listing;

    const entry = (try entryFor(ctx, listing, .battlestats, "0.1.x", testing.history.v333)).?;
    try std.testing.expectEqual(catalog.Source.battlestats, entry.source);
    try std.testing.expectEqualStrings("CNBetaWin3.3.3", entry.client_version);
    try std.testing.expectEqualStrings("0.1.x", entry.server.branch);
    try std.testing.expectEqualStrings(testing.history.v333, entry.server.commit);
    try std.testing.expectEqualStrings("0.16.0", entry.server.zig);
    try std.testing.expectEqualStrings("master", entry.patch.branch);
    try std.testing.expectEqualStrings(testing.history.patch333, entry.patch.commit);
    try std.testing.expectEqualStrings("0.16.0", entry.patch.zig);
    try std.testing.expectEqualStrings("ZenlessZoneZeroBeta.exe", entry.exe_name);
    try std.testing.expect(world.recorder.saw("info: Looking for the patch for CNBetaWin3.3.3...\n"));

    // A commit for the version list's own game version takes the list's patch, with no search.
    const newest = (try entryFor(ctx, listing, .battlestats, "0.1.x", testing.history.v334)).?;
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", newest.client_version);
    try std.testing.expectEqualStrings(testing.history.v334, newest.server.commit);
    try std.testing.expectEqualStrings(testing.patch_commit, newest.patch.commit);
    try std.testing.expectEqualStrings("master", newest.patch.branch);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, world.recorder.log.written(), "Looking for the patch"));

    // The newest patch by date wins, whichever branch is read first.
    const older_patch = "b333000000000000000000000000000000000001";
    try world.fake.put(try hosts.branchesUrl(allocator, hosts.analytics_patch),
        \\[{"name":"3.3.3-old","commit":{"id":"b333000000000000000000000000000000000001","timestamp":"2026-09-21T10:00:00+02:00"}},
        \\ {"name":"master","commit":{"id":"4444444444444444444444444444444444444444","timestamp":"2026-09-28T22:15:17+03:00"}}]
    );
    try world.fake.put(try listUrl(allocator, hosts.analytics_patch, "3.3.3-old", 1), try testing.commitList(allocator, &.{.{ .id = older_patch, .date = "2026-09-21T10:00:00+02:00", .message = "Update resources to version CNBetaWin3.3.3" }}));
    try world.fake.put(try hosts.fileUrl(allocator, hosts.analytics_patch, older_patch, "README.md"), "#### Currently supported client version: `CNBetaWin3.3.3`\n");
    const again = (try entryFor(ctx, listing, .battlestats, "0.1.x", testing.history.v333)).?;
    try std.testing.expectEqualStrings(testing.history.patch333, again.patch.commit);
    try std.testing.expectEqualStrings("master", again.patch.branch);
}

test "commits that can't be installed are explained" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.create(allocator);
    defer world.tmp.cleanup();
    const ctx = world.context();
    const listing = (try hosts.fetchCatalog(allocator, std.testing.io, world.fake.net(), .{ .entries = &.{} }, &hosts.sources)).listing;

    try std.testing.expect(try entryFor(ctx, listing, .battlestats, "0.1.x", testing.history.v332) == null);
    try std.testing.expect(world.recorder.saw("failure: No patch was made for CNBetaWin3.3.2, so commit a33200000000 can't be installed.\n"));
    try std.testing.expect(try entryFor(ctx, listing, .battlestats, "0.1.x", testing.history.dev_zig) == null);
    try std.testing.expect(world.recorder.saw("failure: Commit ad0000000000 needs a test build of Zig (0.17.0-dev.1+abc), which ZZZPSTools can't download, so it can't be installed.\n"));
    try std.testing.expect(try entryFor(ctx, listing, .battlestats, "0.1.x", testing.history.no_config) == null);
    try std.testing.expect(world.recorder.saw("failure: Commit ac0000000000 doesn't say which game version it's for (its dpsv/config.zon is missing or can't be read), so it can't be installed.\n"));

    // A file that can't be downloaded right now is explained with its site, and isn't remembered.
    try world.fake.failWith(try hosts.fileUrl(allocator, hosts.battlestats, testing.history.v330, "dpsv/config.zon"), .{ .status = 503 }, std.math.maxInt(usize));
    try std.testing.expectError(error.Reported, entryFor(ctx, listing, .battlestats, "0.1.x", testing.history.v330));
    try std.testing.expect(world.recorder.saw("failure: Can't check commit a33000000000 right now, because a download it needs failed.\n"));
    try std.testing.expect(world.recorder.saw("failure: gitea.com is having problems. Try again later.\n"));
    try std.testing.expect(world.cache.find(hosts.battlestats.name, testing.history.v330) == null);
}

test "Ctrl+C stops the patch search" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.create(allocator);
    defer world.tmp.cleanup();
    const listing = (try hosts.fetchCatalog(allocator, std.testing.io, world.fake.net(), .{ .entries = &.{} }, &hosts.sources)).listing;

    // A fresh cache: the search would read every patch commit's README.
    zift.requestStop();
    defer zift.clearStop();
    try std.testing.expectError(error.Interrupted, entryFor(world.context(), listing, .battlestats, "0.1.x", testing.history.v333));
    try std.testing.expect(!world.recorder.saw("Can't check commit"));
    try std.testing.expect(world.cache.find(hosts.analytics_patch.name, testing.history.patch333) == null);
}

test "what a commit's files say is remembered in commits.zon" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.create(allocator);
    defer world.tmp.cleanup();
    const listing = (try hosts.fetchCatalog(allocator, io, world.fake.net(), .{ .entries = &.{} }, &hosts.sources)).listing;

    _ = (try entryFor(world.context(), listing, .battlestats, "0.1.x", testing.history.v333)).?;
    _ = try world.tmp.dir.statFile(io, cache_file, .{});

    // The files are gone, but what they said is remembered.
    for ([_]struct { hosts.Repo, []const u8, []const u8 }{
        .{ hosts.battlestats, testing.history.v333, "dpsv/config.zon" },
        .{ hosts.battlestats, testing.history.v333, "build.zig.zon" },
        .{ hosts.analytics_patch, testing.history.patch333, "README.md" },
    }) |gone| try std.testing.expect(world.fake.pages.remove(try hosts.fileUrl(allocator, gone[0], gone[1], gone[2])));
    world.cache = try .load(allocator, io, world.tmp.dir);
    const remembered = (try entryFor(world.context(), listing, .battlestats, "0.1.x", testing.history.v333)).?;
    try std.testing.expectEqualStrings(testing.history.patch333, remembered.patch.commit);
    try std.testing.expectEqualStrings("0.16.0", remembered.server.zig);

    // A damaged cache is ignored, and written again.
    try world.tmp.dir.writeFile(io, .{ .sub_path = cache_file, .data = "not a cache" });
    world.cache = try .load(allocator, io, world.tmp.dir);
    try std.testing.expectEqual(@as(usize, 0), world.cache.facts.items.len);
    _ = (try entryFor(world.context(), listing, .battlestats, "0.1.x", testing.history.v334)).?;
    var reloaded = try Cache.load(allocator, io, world.tmp.dir);
    try std.testing.expectEqualStrings("0.16.0", reloaded.find(hosts.battlestats.name, testing.history.v334).?.zig.?);
}

test "blank answers are never saved, and blanks an older ZZZPSTools saved are read again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.create(allocator);
    defer world.tmp.cleanup();
    const listing = (try hosts.fetchCatalog(allocator, io, world.fake.net(), .{ .entries = &.{} }, &hosts.sources)).listing;
    const h = testing.history;

    // What an older ZZZPSTools saved after a bad moment at the sites (the test install had 18 such patch commits).
    try world.tmp.dir.writeFile(io, .{ .sub_path = cache_file, .data = std.fmt.comptimePrint(
        \\.{{ .facts = .{{
        \\    .{{ .repo = "battlestats", .commit = "{s}", .versions = .{{"CNBetaWin3.3.3"}}, .zig = "" }},
        \\    .{{ .repo = "analytics-patch", .commit = "{s}", .versions = .{{}} }},
        \\    .{{ .repo = "analytics-patch", .commit = "{s}", .versions = .{{"CNBetaWin3.3.0"}}, .zig = "", .exe_name = "" }},
        \\}} }}
        \\
    , .{ h.v333, h.patch333, h.patch330 }) });
    world.cache = try .load(allocator, io, world.tmp.dir);
    const healed = (try entryFor(world.context(), listing, .battlestats, "0.1.x", h.v333)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(h.patch333, healed.patch.commit);
    try std.testing.expectEqualStrings("0.16.0", healed.server.zig);
    const older = (try entryFor(world.context(), listing, .battlestats, "0.1.x", h.v330)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("ZenlessZoneZeroBeta.exe", older.exe_name);

    // A README missing right now, and a Zig version that can't be read: nothing blank is written.
    world.cache = .{};
    try world.tmp.dir.deleteFile(io, cache_file);
    const readme_url = try hosts.fileUrl(allocator, hosts.analytics_patch, h.patch333, "README.md");
    const readme = world.fake.pages.fetchRemove(readme_url).?.value;
    try std.testing.expect(try entryFor(world.context(), listing, .battlestats, "0.1.x", h.v333) == null);
    const zon_url = try hosts.fileUrl(allocator, hosts.battlestats, h.v334, "build.zig.zon");
    const zon = world.fake.pages.fetchRemove(zon_url).?.value;
    try std.testing.expect(try entryFor(world.context(), listing, .battlestats, "0.1.x", h.v334) == null);
    var saved = try Cache.load(allocator, io, world.tmp.dir);
    try std.testing.expect(saved.find(hosts.analytics_patch.name, h.patch333) == null);
    try std.testing.expect(saved.find(hosts.battlestats.name, h.v334).?.zig == null);

    // A blank met while the commit list is shown (saved after each page) isn't written either.
    try world.cache.facts.append(allocator, .{ .repo = hosts.battlestats.name, .commit = h.no_config });
    world.cache.save(allocator, io, world.tmp.dir);
    saved = try Cache.load(allocator, io, world.tmp.dir);
    try std.testing.expect(saved.find(hosts.battlestats.name, h.no_config) == null);

    // Once the files read again, the next command finds what they say.
    try world.fake.put(readme_url, readme);
    try world.fake.put(zon_url, zon);
    world.cache = try .load(allocator, io, world.tmp.dir);
    try std.testing.expectEqualStrings(h.patch333, ((try entryFor(world.context(), listing, .battlestats, "0.1.x", h.v333)) orelse return error.TestUnexpectedResult).patch.commit);
    try std.testing.expectEqualStrings("0.16.0", ((try entryFor(world.context(), listing, .battlestats, "0.1.x", h.v334)) orelse return error.TestUnexpectedResult).server.zig);
}

test "picking the commit again after 'Try again later' reads the blank notes again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.create(allocator);
    defer world.tmp.cleanup();
    const listing = (try hosts.fetchCatalog(allocator, std.testing.io, world.fake.net(), .{ .entries = &.{} }, &hosts.sources)).listing;
    const h = testing.history;
    const readme_url = try hosts.fileUrl(allocator, hosts.analytics_patch, h.patch333, "README.md");
    const readme = world.fake.pages.fetchRemove(readme_url).?.value;
    try std.testing.expect(try entryFor(world.context(), listing, .battlestats, "0.1.x", h.v333) == null);
    try std.testing.expect(world.recorder.saw("Try again later."));

    // The site answers again before the commit is picked again, in the same command.
    try world.fake.put(readme_url, readme);
    const entry = (try entryFor(world.context(), listing, .battlestats, "0.1.x", h.v333)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(h.patch333, entry.patch.commit);
}

test "a patch search that met blank notes says so instead of 'No patch was made'" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const h = testing.history;
    const Case = struct { missing: []const []const u8, says: []const u8 };
    for ([_]Case{
        .{ .missing = &.{ h.patch333, h.patch330 }, .says = "failure: No patch for CNBetaWin3.3.3 was found, but 2 patch commits didn't say which version they're for right now, so it may be one of them. Try again later.\n" },
        // patch333 is also the head of a second branch: still one commit.
        .{ .missing = &.{h.patch333}, .says = "failure: No patch for CNBetaWin3.3.3 was found, but 1 patch commit didn't say which version it's for right now, so it may be that one. Try again later.\n" },
    }) |case| {
        const world = try World.create(allocator);
        defer world.tmp.cleanup();
        const listing = (try hosts.fetchCatalog(allocator, std.testing.io, world.fake.net(), .{ .entries = &.{} }, &hosts.sources)).listing;
        try world.fake.put(try hosts.branchesUrl(allocator, hosts.analytics_patch),
            \\[{"name":"master","commit":{"id":"4444444444444444444444444444444444444444","timestamp":"2026-09-28T22:15:17+03:00"}},
            \\ {"name":"bricked","commit":{"id":"b333000000000000000000000000000000000000","timestamp":"2026-09-22T12:00:00+02:00"}},
            \\ {"name":"prod","commit":{"id":"5555555555555555555555555555555555555555","timestamp":"2026-09-20T10:00:00+02:00"}}]
        );
        try world.fake.put(try listUrl(allocator, hosts.analytics_patch, "bricked", 1), try testing.commitList(allocator, &.{.{ .id = h.patch333, .date = "2026-09-22T12:00:00+02:00", .message = "Update resources to version CNBetaWin3.3.3" }}));
        for (case.missing) |commit| _ = world.fake.pages.remove(try hosts.fileUrl(allocator, hosts.analytics_patch, commit, "README.md"));
        try std.testing.expect(try entryFor(world.context(), listing, .battlestats, "0.1.x", h.v333) == null);
        try std.testing.expect(world.recorder.saw(case.says));
        try std.testing.expect(!world.recorder.saw("No patch was made"));
    }
}

const patch_342 = "d342000000000000000000000000000000000000";
const patch_341 = "d341000000000000000000000000000000000000";
const patch_334 = "d334000000000000000000000000000000000000";
const patch_333 = "d333000000000000000000000000000000000000";

/// A world whose patch history is shaped like the real one, with a side version on its own branch.
fn worldWithPatchHistory(allocator: std.mem.Allocator) !*World {
    const world = try World.create(allocator);
    try testing.addPatchHistory(allocator, &world.fake, "master", &.{
        .{ .id = patch_342, .version = "CNBetaWin3.4.2" },
        .{ .id = patch_341, .version = "CNBetaWin3.4.1" },
        .{ .id = patch_334, .version = "CNBetaWin3.3.4" },
        .{ .id = patch_333, .version = "CNBetaWin3.3.3" },
    });
    try testing.addPatchHistory(allocator, &world.fake, "3.3.12", &.{.{ .id = "d33c000000000000000000000000000000000000", .version = "CNBetaWin3.3.12" }});
    return world;
}

fn expectVersions(expected: []const []const u8, found: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, found.len);
    for (expected, found) |one, other| try std.testing.expectEqualStrings(one, other);
}

test "likelySteps follows the patch's history" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const world = try worldWithPatchHistory(arena.allocator());
    defer world.tmp.cleanup();
    try expectVersions(&.{ "CNBetaWin3.3.4", "CNBetaWin3.4.1", "CNBetaWin3.4.2" }, try likelySteps(world.context(), .battlestats, "master", "CNBetaWin3.3.4", "CNBetaWin3.4.2"));
    // A side version sorts between these by number, but isn't on the branch, so it's no step.
    try expectVersions(&.{ "CNBetaWin3.3.3", "CNBetaWin3.3.4", "CNBetaWin3.4.1", "CNBetaWin3.4.2" }, try likelySteps(world.context(), .battlestats, "master", "CNBetaWin3.3.3", "CNBetaWin3.4.2"));
}

test "likelySteps skips versions past the target" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const world = try worldWithPatchHistory(arena.allocator());
    defer world.tmp.cleanup();
    try expectVersions(&.{ "CNBetaWin3.3.4", "CNBetaWin3.4.1" }, try likelySteps(world.context(), .battlestats, "master", "CNBetaWin3.3.4", "CNBetaWin3.4.1"));
}

test "likelySteps has no guess when it can't tell" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // The game's version or the target isn't on the branch.
    const unknown = try worldWithPatchHistory(allocator);
    defer unknown.tmp.cleanup();
    try std.testing.expectEqual(@as(usize, 0), (try likelySteps(unknown.context(), .battlestats, "master", "CNBetaWin3.3.12", "CNBetaWin3.4.2")).len);
    try std.testing.expect(unknown.recorder.noted("no likely steps from CNBetaWin3.3.12 to CNBetaWin3.4.2"));
    try std.testing.expectEqual(@as(usize, 0), (try likelySteps(unknown.context(), .battlestats, "master", "CNBetaWin3.3.4", "CNBetaWin3.4.9")).len);

    // A README that doesn't say.
    const blank = try worldWithPatchHistory(allocator);
    defer blank.tmp.cleanup();
    try blank.fake.put(try hosts.fileUrl(allocator, hosts.analytics_patch, patch_341, "README.md"), "# thaumiel\n");
    try std.testing.expectEqual(@as(usize, 0), (try likelySteps(blank.context(), .battlestats, "master", "CNBetaWin3.3.4", "CNBetaWin3.4.2")).len);

    // The list can't be read: not said as a failure, and nothing is blocked.
    const offline = try worldWithPatchHistory(allocator);
    defer offline.tmp.cleanup();
    try offline.fake.failWith(try listUrl(allocator, hosts.analytics_patch, "master", 1), .{ .err = error.ConnectionTimedOut }, 100);
    try std.testing.expectEqual(@as(usize, 0), (try likelySteps(offline.context(), .battlestats, "master", "CNBetaWin3.3.4", "CNBetaWin3.4.2")).len);
    try std.testing.expect(!offline.recorder.saw("failure:"));
    try std.testing.expect(offline.recorder.noted("no likely steps"));
}

test "likelySteps remembers what it read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const world = try worldWithPatchHistory(arena.allocator());
    defer world.tmp.cleanup();
    _ = try likelySteps(world.context(), .battlestats, "master", "CNBetaWin3.3.4", "CNBetaWin3.4.2");
    try std.testing.expect(world.cache.find(hosts.analytics_patch.name, patch_341) != null);
    // Reading stops at the game's version.
    try std.testing.expect(world.cache.find(hosts.analytics_patch.name, patch_333) == null);
    const reads = world.fake.requests;
    _ = try likelySteps(world.context(), .battlestats, "master", "CNBetaWin3.3.4", "CNBetaWin3.4.2");
    // Only the list is read again.
    try std.testing.expectEqual(reads + 1, world.fake.requests);
}

test "likely steps and the patch search read the source's own patch repo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.create(allocator);
    defer world.tmp.cleanup();
    const ctx = world.context();
    // Only analytics-patch has patches for 3.4.1 and 3.4.2.
    const own_342 = "e0a3420000000000000000000000000000000000";
    const own_341 = "e0a3410000000000000000000000000000000000";
    const own_334 = "e0a3340000000000000000000000000000000000";
    try testing.addPatchHistoryIn(allocator, &world.fake, hosts.analytics_patch, "master", &.{
        .{ .id = own_342, .version = "CNBetaWin3.4.2" },
        .{ .id = own_341, .version = "CNBetaWin3.4.1" },
        .{ .id = own_334, .version = "CNBetaWin3.3.4" },
    });
    try expectVersions(&.{ "CNBetaWin3.3.4", "CNBetaWin3.4.1", "CNBetaWin3.4.2" }, try likelySteps(ctx, .battlestats, "master", "CNBetaWin3.3.4", "CNBetaWin3.4.2"));
    try std.testing.expectEqual(@as(usize, 0), (try likelySteps(ctx, .remielle, "master", "CNBetaWin3.3.4", "CNBetaWin3.4.2")).len);
    // What was read is remembered under the repo it came from.
    try std.testing.expect(world.cache.find(hosts.analytics_patch.name, own_341) != null);
    try std.testing.expect(world.cache.find(hosts.thaumiel.name, own_341) == null);

    // A Battle-stats commit for 3.4.1 finds analytics-patch's patch; an Upstream one finds none.
    const server_341 = "e534100000000000000000000000000000000000";
    const upstream_341 = "e634100000000000000000000000000000000000";
    try testing.addServerHistory(allocator, &world.fake, hosts.battlestats, "side", &.{.{ .id = server_341, .version = "CNBetaWin3.4.1" }});
    try testing.addServerHistory(allocator, &world.fake, hosts.remielle, "side", &.{.{ .id = upstream_341, .version = "CNBetaWin3.4.1" }});
    const entry = (try entryFor(ctx, .{ .entries = &.{} }, .battlestats, "0.1.x", server_341)).?;
    try std.testing.expectEqualStrings(own_341, entry.patch.commit);
    try std.testing.expectEqualStrings("master", entry.patch.branch);
    try std.testing.expect(try entryFor(ctx, .{ .entries = &.{} }, .remielle, "0.1.x", upstream_341) == null);
    try std.testing.expect(world.recorder.saw("failure: No patch was made for CNBetaWin3.4.1, so commit e63410000000 can't be installed.\n"));
}

test "Ctrl+C while reading the history stops it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const world = try worldWithPatchHistory(arena.allocator());
    defer world.tmp.cleanup();
    zift.requestStop();
    defer zift.clearStop();
    try std.testing.expectError(error.Interrupted, likelySteps(world.context(), .battlestats, "master", "CNBetaWin3.3.4", "CNBetaWin3.4.2"));
    try std.testing.expect(!world.recorder.noted("no likely steps"));
}

test "forVersion finds the newest commit for a version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try worldWithPatchHistory(allocator);
    defer world.tmp.cleanup();
    try testing.addServerHistory(allocator, &world.fake, hosts.battlestats, "0.1.x", &.{
        .{ .id = "e342000000000000000000000000000000000000", .version = "CNBetaWin3.4.2" },
        .{ .id = "e341000000000000000000000000000000000001", .version = "CNBetaWin3.4.1" },
        .{ .id = "e341000000000000000000000000000000000002", .version = "CNBetaWin3.4.1" },
    });
    const entry = (try forVersion(world.context(), .{ .entries = &.{} }, .battlestats, "0.1.x", "CNBetaWin3.4.1")).?;
    try std.testing.expectEqualStrings("e341000000000000000000000000000000000001", entry.server.commit);
    try std.testing.expectEqualStrings("0.1.x", entry.server.branch);
    try std.testing.expectEqualStrings("CNBetaWin3.4.1", entry.client_version);
    try std.testing.expectEqualStrings(patch_341, entry.patch.commit);
}

test "a version without its full name still finds its steps and its commit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try worldWithPatchHistory(allocator);
    defer world.tmp.cleanup();
    try testing.addServerHistory(allocator, &world.fake, hosts.battlestats, "0.1.x", &.{
        .{ .id = "e342000000000000000000000000000000000000", .version = "CNBetaWin3.4.2" },
        .{ .id = "e341000000000000000000000000000000000000", .version = "CNBetaWin3.4.1" },
    });
    const entry = (try forVersion(world.context(), .{ .entries = &.{} }, .battlestats, "0.1.x", "3.4.1")).?;
    try std.testing.expectEqualStrings("CNBetaWin3.4.1", entry.client_version);
    try std.testing.expectEqualStrings(patch_341, entry.patch.commit);
    const likely = try likelySteps(world.context(), .battlestats, "master", "3.3.4", "CNBetaWin3.4.2");
    try std.testing.expectEqual(@as(usize, 3), likely.len);
    try std.testing.expectEqualStrings("CNBetaWin3.4.1", likely[1]);
}

test "forVersion says null when no commit has it, or when no patch was made" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try worldWithPatchHistory(allocator);
    defer world.tmp.cleanup();
    try testing.addServerHistory(allocator, &world.fake, hosts.battlestats, "0.1.x", &.{
        .{ .id = "e342000000000000000000000000000000000000", .version = "CNBetaWin3.4.2" },
        .{ .id = "e340000000000000000000000000000000000000", .version = "CNBetaWin3.4.0" },
    });
    try std.testing.expect(try forVersion(world.context(), .{ .entries = &.{} }, .battlestats, "0.1.x", "CNBetaWin3.4.1") == null);
    // A server commit for 3.4.0, but no patch was ever made for it: said to the log, not as a failure.
    try std.testing.expect(try forVersion(world.context(), .{ .entries = &.{} }, .battlestats, "0.1.x", "CNBetaWin3.4.0") == null);
    try std.testing.expect(!world.recorder.saw("failure:"));
    try std.testing.expect(world.recorder.noted("No patch was made for CNBetaWin3.4.0"));
}
