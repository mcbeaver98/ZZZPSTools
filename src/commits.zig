//! The hosts' commit lists, what a commit's own files say (remembered in `commits.zon`), and
//! turning an older server commit into a version entry with the patch for its game version.

const std = @import("std");
const zift = @import("zift");
const catalog = @import("catalog.zig");
const game = @import("game.zig");
const hosts = @import("hosts.zig");
const sourcetable = @import("sourcetable.zig");
const net_mod = @import("net.zig");
const words = @import("words.zig");
const clientpin = @import("clientpin.zig");
const mirror = @import("mirror.zig");
const Events = @import("events.zig").Events;
const swap = @import("swap.zig");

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
    /// `Description.cacheName` of the part: "battlestats", "remielle", "thaumiel", "analytics-patch", "kaysanrooms-server", "kaysanrooms-patch".
    repo: []const u8,
    commit: []const u8,
    /// Server: dpsv/config.zon's versions. Patch: the README's one version. Empty when the file
    /// is missing or unreadable; such facts are never saved.
    versions: []const []const u8 = &.{},
    /// minimum_zig_version: null until read, "" when missing or unreadable (saved as null).
    zig: ?[]const u8 = null,
    /// Patch only, from src/launcher.zig: null until read, "" when unusable (saved as null).
    exe_name: ?[]const u8 = null,
    /// Server only, for a server whose commits must have certain files (`installable`): whether
    /// ZZZPSTools can install the commit. Null until decided; only a definite answer is set.
    installable: ?bool = null,
};

/// Whether `facts` hold a definite "can't be installed".
fn knownNo(facts: Facts) bool {
    return if (facts.installable) |known| !known else false;
}

/// What of `facts` commits.zon keeps: nothing when it names no game version (unless it's a
/// definite "can't be installed"), and a Zig version or game program that said nothing as not read
/// yet. So a blank is read again by the next command.
fn keepable(facts: Facts) ?Facts {
    if (facts.versions.len == 0 and !knownNo(facts)) return null;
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
        try swap.replace(io, &atomic);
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
            if (facts.versions.len == 0 and !knownNo(facts) and std.mem.eql(u8, facts.repo, repo)) {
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
        .gitlab => blk: {
            const id = try hosts.projectId(allocator, repo.path);
            break :blk std.fmt.allocPrint(allocator, "https://{s}/api/v4/projects/{s}/repository/commits?ref_name={s}&per_page={d}&page={d}", .{ repo.site, id, branch, page_size, page });
        },
    };
}

pub fn lookupUrl(allocator: std.mem.Allocator, repo: hosts.Repo, id: []const u8) ![]u8 {
    return switch (repo.host) {
        .github => std.fmt.allocPrint(allocator, "https://api.github.com/repos/{s}/commits/{s}", .{ repo.path, id }),
        .forgejo => std.fmt.allocPrint(allocator, "https://{s}/api/v1/repos/{s}/git/commits/{s}?stat=false&verification=false&files=false", .{ repo.site, repo.path, id }),
        .gitlab => blk: {
            const project = try hosts.projectId(allocator, repo.path);
            break :blk std.fmt.allocPrint(allocator, "https://{s}/api/v4/projects/{s}/repository/commits/{s}", .{ repo.site, project, id });
        },
    };
}

/// A commit list in either shape `commitOf` reads: `error.UnexpectedReply` for anything else.
pub fn parseList(allocator: std.mem.Allocator, text: []const u8) ![]Commit {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, text, .{}) catch return error.UnexpectedReply;
    if (parsed != .array) return error.UnexpectedReply;
    const found = try allocator.alloc(Commit, parsed.array.items.len);
    for (parsed.array.items, found) |item, *commit| commit.* = try commitOf(allocator, item);
    return found;
}

/// One commit, as a lookup gives it, in either shape `commitOf` reads: `error.UnexpectedReply` for anything else.
pub fn parseOne(allocator: std.mem.Allocator, text: []const u8) !Commit {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, text, .{}) catch return error.UnexpectedReply;
    return commitOf(allocator, parsed);
}

/// Two shapes. GitHub and Forgejo (an item with `sha`):
/// `{"sha": …, "commit": {"message": …, "committer": {"date": …}}}`. GitLab (no `sha`):
/// `{"id": …, "message": …, "committed_date": …}`, all at the top level.
fn commitOf(allocator: std.mem.Allocator, item: std.json.Value) !Commit {
    var message: []const u8 = undefined;
    var stamp: []const u8 = undefined;
    const id = if (stringField(item, "sha")) |sha| blk: {
        const commit = objectField(item, "commit") orelse return error.UnexpectedReply;
        message = stringField(commit, "message") orelse return error.UnexpectedReply;
        const committer = objectField(commit, "committer") orelse return error.UnexpectedReply;
        stamp = stringField(committer, "date") orelse return error.UnexpectedReply;
        break :blk sha;
    } else blk: {
        message = stringField(item, "message") orelse return error.UnexpectedReply;
        stamp = stringField(item, "committed_date") orelse return error.UnexpectedReply;
        break :blk stringField(item, "id") orelse return error.UnexpectedReply;
    };
    if (id.len != 40) return error.UnexpectedReply;
    for (id) |char| if (!std.ascii.isHex(char)) return error.UnexpectedReply;
    const seconds = catalog.parseTimestamp(stamp) orelse return error.UnexpectedReply;
    return commitFrom(allocator, id, seconds, message);
}

/// A commit with id `id` (40 hex), committed `seconds` after 1970, with `message` as stored: the
/// date in UTC, the first line whole as the summary, and the message with Windows line endings
/// made plain and blank space at its end removed.
fn commitFrom(allocator: std.mem.Allocator, id: []const u8, seconds: i64, message: []const u8) !Commit {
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

/// Page `page` (from 1) of `branch`'s commits, newest first. A GitLab repo's come from its local
/// copy (said once when the copy couldn't be updated); any other host's over the web.
pub fn list(ctx: Context, repo: hosts.Repo, branch: []const u8, page: usize) ![]Commit {
    if (repo.host == .gitlab) {
        const copy = try hosts.copyOf(ctx.allocator, ctx.io, ctx.net, repo);
        const logged = try copy.log(branch, page, page_size);
        const found = try ctx.allocator.alloc(Commit, logged.len);
        for (logged, found) |commit, *each| each.* = try commitFrom(ctx.allocator, commit.id, commit.time, commit.message);
        mirror.sayStale(ctx.events, ctx.net, repo);
        return found;
    }
    return parseList(ctx.allocator, try ctx.net.text(ctx.allocator, ctx.io, try listUrl(ctx.allocator, repo, branch, page)));
}

/// The commit `id` (7 to 40 hex) names, or null when the host doesn't know it. A GitLab repo's is
/// looked up in its local copy: null as well when the id is ambiguous or names no commit.
pub fn lookup(ctx: Context, repo: hosts.Repo, id: []const u8) !?Commit {
    if (repo.host == .gitlab) {
        const copy = try hosts.copyOf(ctx.allocator, ctx.io, ctx.net, repo);
        defer mirror.sayStale(ctx.events, ctx.net, repo);
        const full = try copy.resolve(id) orelse return null;
        const commit = try copy.commit(full) orelse return null;
        return try commitFrom(ctx.allocator, commit.id, commit.time, commit.message);
    }
    const text = ctx.net.text(ctx.allocator, ctx.io, try lookupUrl(ctx.allocator, repo, id)) catch |err| switch (err) {
        error.NotFound => return null,
        else => |e| return e,
    };
    return try parseOne(ctx.allocator, text);
}

/// A server commit's game versions (remembered). A network failure is returned, not remembered.
pub fn serverVersions(ctx: Context, source: catalog.Source, commit: []const u8) ![]const []const u8 {
    return (try factsOf(ctx, source, commit, .config)).versions;
}

/// Where a commit's game versions are written: a server's config, or the patch's README.
const VersionsFile = enum { config, readme };

/// The facts remembered for `commit`, reading its game versions first when there are none.
/// The pointer is good until facts are added.
fn factsOf(ctx: Context, source: catalog.Source, commit: []const u8, file: VersionsFile) !*Facts {
    const description = sourcetable.of(source);
    const name = description.cacheName(switch (file) {
        .config => .server,
        .readme => .patch,
    });
    if (ctx.cache.find(name, commit)) |found| return found;
    var can_install: ?bool = null;
    const versions: []const []const u8 = switch (file) {
        .config => switch (try hosts.configRead(ctx.allocator, ctx.io, ctx.net, source, commit)) {
            .text => |text| catalog.configVersions(ctx.allocator, text) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => &.{},
            },
            // A config that isn't there is a definite no for a server whose commits need files.
            .missing => missing: {
                if (hasRequirements(source)) can_install = false;
                break :missing &.{};
            },
            .blank => &.{},
        },
        // One repo holds both parts: the patch is for the versions the server at its commit names.
        .readme => if (description.patch_source == .same_commit) (try factsOf(ctx, source, commit, .config)).versions else readme: {
            const text = try readFile(ctx, source, .patch, commit, description.files.patch_version) orelse break :readme &.{};
            const version = catalog.readmeVersion(text) orelse break :readme &.{};
            break :readme try ctx.allocator.dupe([]const u8, &.{version});
        },
    };
    try ctx.cache.facts.append(ctx.allocator, .{ .repo = name, .commit = try ctx.allocator.dupe(u8, commit), .versions = versions, .installable = can_install });
    ctx.cache.changed = true;
    return &ctx.cache.facts.items[ctx.cache.facts.items.len - 1];
}

/// Whether ZZZPSTools can install a commit, as far as its files tell.
pub const Verdict = enum { yes, no, unknown };

/// Said when a commit of a server whose commits need certain files doesn't have them: the
/// server's name, the commit's 12-character id, the server's name.
pub const cant_install = "{s} commit {s} can't be installed by ZZZPSTools: it doesn't have the files ZZZPSTools installs {s} from.";

/// Whether `source`'s commits must have certain files to be installed (`sourcetable.installRequires`).
pub fn hasRequirements(source: catalog.Source) bool {
    const description = sourcetable.of(source);
    return description.client_pin != null or description.prebuilt != null;
}

/// Whether ZZZPSTools can install `source`'s server `commit`: `.yes` at once, with nothing read,
/// for a server whose commits need no files. Otherwise from what commits.zon keeps, or else from
/// the commit's config and each file `sourcetable.installRequires` names. Only a definite answer
/// is kept (`cache.changed`): a file that isn't there (404), a config that names no game version
/// that way, a pin script with no pin, or every file there. A blank answer or a failed download
/// is `.unknown` and kept nowhere, so it's read again later. Only error.OutOfMemory,
/// error.Canceled and error.Interrupted are returned (`readInstallable` returns every error).
pub fn installable(ctx: Context, source: catalog.Source, commit: []const u8) !Verdict {
    return readInstallable(ctx, source, commit) catch |err| {
        const failed: anyerror = err;
        if (failed == error.OutOfMemory or failed == error.Canceled or failed == error.Interrupted) return failed;
        return .unknown;
    };
}

/// `installable`, except that a read that fails returns its error (a network one such as
/// `error.RateLimited`), so a caller reading many commits can stop at the first failure
/// instead of asking a site that is already refusing. A blank answer is still `.unknown`.
pub fn readInstallable(ctx: Context, source: catalog.Source, commit: []const u8) !Verdict {
    if (!hasRequirements(source)) return .yes;
    return readVerdict(ctx, source, commit);
}

fn readVerdict(ctx: Context, source: catalog.Source, commit: []const u8) !Verdict {
    const facts = try factsOf(ctx, source, commit, .config);
    if (facts.installable) |known| return if (known) .yes else .no;
    const version = catalog.newestVersion(facts.versions) orelse return .unknown;
    const pin_file: ?[]const u8 = if (sourcetable.of(source).client_pin) |pattern| try sourcetable.named(ctx.allocator, pattern, version) else null;
    for (try sourcetable.installRequires(ctx.allocator, source, version)) |required| {
        const text = try hosts.readFile(ctx.allocator, ctx.io, ctx.net, required.repo, commit, required.path) orelse return keepVerdict(ctx, facts, false);
        if (hosts.isBlank(text)) return .unknown;
        if (pin_file) |pin| if (std.mem.eql(u8, required.path, pin) and clientpin.parse(text) == null) return keepVerdict(ctx, facts, false);
    }
    return keepVerdict(ctx, facts, true);
}

fn keepVerdict(ctx: Context, facts: *Facts, can: bool) Verdict {
    facts.installable = can;
    ctx.cache.changed = true;
    return if (can) .yes else .no;
}

/// What commits.zon keeps about whether `source`'s server `commit` can be installed, with nothing
/// read: `.yes` for a server whose commits need no files, null when nothing is kept.
pub fn knownInstallable(cache: *Cache, source: catalog.Source, commit: []const u8) ?Verdict {
    if (!hasRequirements(source)) return .yes;
    const facts = cache.find(sourcetable.of(source).cacheName(.server), commit) orelse return null;
    const known = facts.installable orelse return null;
    return if (known) .yes else .no;
}

/// `minimum_zig_version` from the commit's `build.zig.zon` (remembered): "" when it can't be read.
fn zigOf(ctx: Context, source: catalog.Source, part: sourcetable.Part, facts: *Facts) ![]const u8 {
    if (facts.zig) |zig| return zig;
    const files = sourcetable.of(source).files;
    const zon = switch (part) {
        .server => files.server_zon,
        .patch => files.patch_zon,
    };
    const zig: []const u8 = if (try readFile(ctx, source, part, facts.commit, zon)) |text| catalog.minimumZig(ctx.allocator, text) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => "",
    } else "";
    facts.zig = zig;
    ctx.cache.changed = true;
    return zig;
}

/// The game program a patch commit's `src/launcher.zig` starts (remembered): "" when unusable.
fn exeOf(ctx: Context, source: catalog.Source, facts: *Facts) ![]const u8 {
    if (facts.exe_name) |name| return name;
    const launcher = try readFile(ctx, source, .patch, facts.commit, sourcetable.of(source).files.patch_launcher);
    const name: []const u8 = if (launcher) |text| catalog.exeName(text) orelse "" else "";
    facts.exe_name = name;
    ctx.cache.changed = true;
    return name;
}

/// `file` of `source`'s `part` at `commit` (inside the part's folder), or null when the commit doesn't have it.
fn readFile(ctx: Context, source: catalog.Source, part: sourcetable.Part, commit: []const u8, file: []const u8) !?[]u8 {
    const description = sourcetable.of(source);
    const path = try sourcetable.inFolder(ctx.allocator, description.folderOf(part), file);
    return hosts.readFile(ctx.allocator, ctx.io, ctx.net, description.repoOf(part), commit, path);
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
    const id = shortId(commit);
    // A failed download there is `.unknown`; reading the config again below explains it.
    const verdict = try installable(ctx, source, commit);
    const server = try factsOf(ctx, source, commit, .config);
    if (hasRequirements(source) and (server.versions.len == 0 or verdict == .no)) {
        ctx.events.say(.failure, cant_install, .{ source.name(), id, source.name() });
        return null;
    }
    const version = catalog.newestVersion(server.versions) orelse {
        ctx.events.say(.failure, "Commit {s} doesn't say which game version it's for (its {s} is missing or can't be read), so it can't be installed.", .{ id, sourcetable.of(source).files.config });
        return null;
    };
    const zig = try zigOf(ctx, source, .server, server);
    if (!buildableZig(zig)) {
        ctx.events.say(.failure, "Commit {s} needs a test build of Zig ({s}), which ZZZPSTools can't download, so it can't be installed.", .{ id, if (zig.len == 0) "unknown" else zig });
        return null;
    }
    var blank: usize = 0;
    const patch = if (sourcetable.of(source).patch_source == .same_commit)
        try samePatch(ctx, source, branch, commit)
    else listedPatch(listing, source, branch, version) orelse try findPatch(ctx, source, version, &blank) orelse {
        // A blank is often a bad read, so the patch may be among them, and picking the commit
        // again reads them again.
        if (blank != 0) ctx.cache.dropBlanks(sourcetable.of(source).cacheName(.patch));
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
    return readSteps(ctx, source, branch, from, to) catch |err| {
        const failed: anyerror = err;
        if (failed == error.OutOfMemory or failed == error.Canceled or failed == error.Interrupted) return failed;
        ctx.events.note("no likely steps from {s} to {s}: {s}", .{ from, to, @errorName(failed) });
        return &.{};
    };
}

fn readSteps(ctx: Context, source: catalog.Source, branch: []const u8, from: []const u8, to: []const u8) ![]const []const u8 {
    const repo = hosts.patchRepo(source);
    var newest_first: std.ArrayList([]const u8) = .empty;
    for (1..patch_pages + 1) |page| {
        if (zift.stopRequested()) return error.Interrupted;
        const commits = try list(ctx, repo, branch, page);
        for (commits) |commit| {
            if (zift.stopRequested()) return error.Interrupted;
            const named = (try factsOf(ctx, source, commit.id, .readme)).versions;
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
    const commit = findServerCommit(quiet, source, branch, version) catch |err| {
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

fn findServerCommit(ctx: Context, source: catalog.Source, branch: []const u8, version: []const u8) !?[]const u8 {
    const repo = hosts.serverRepo(source);
    for (1..patch_pages + 1) |page| {
        if (zift.stopRequested()) return error.Interrupted;
        const commits = try list(ctx, repo, branch, page);
        for (commits) |commit| {
            if (zift.stopRequested()) return error.Interrupted;
            const newest = catalog.newestVersion((try factsOf(ctx, source, commit.id, .config)).versions) orelse continue;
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

pub fn shortId(commit: []const u8) []const u8 {
    return commit[0..@min(commit.len, 12)];
}

/// The patch at the server's own `commit` of `branch`, for a source whose repo holds both parts.
fn samePatch(ctx: Context, source: catalog.Source, branch: []const u8, commit: []const u8) !Patch {
    const facts = try factsOf(ctx, source, commit, .readme);
    const zig = try zigOf(ctx, source, .patch, facts);
    return .{
        .part = .{ .branch = branch, .commit = facts.commit, .zig = zig },
        .exe_name = try exeOf(ctx, source, facts),
    };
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
                const named = (try factsOf(ctx, source, commit.id, .readme)).versions;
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
    const facts = try factsOf(ctx, source, found.commit.id, .readme);
    return .{
        .part = .{ .branch = found.branch, .commit = found.commit.id, .zig = try zigOf(ctx, source, .patch, facts) },
        .exe_name = try exeOf(ctx, source, facts),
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
        // The local git copies are kept in the ZZZPSTools folder (the tmp dir).
        self.fake.copies = try testing.copiesAt(allocator, try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &self.tmp.sub_path }));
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

test "GitLab commit addresses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try std.testing.expectEqualStrings("https://gitlab.com/api/v4/projects/na-group9403544%2Fkaysanrooms/repository/commits?ref_name=kaysanroomswithparse&per_page=20&page=2", try listUrl(allocator, hosts.kaysanrooms, "kaysanroomswithparse", 2));
    try std.testing.expectEqualStrings("https://gitlab.com/api/v4/projects/na-group9403544%2Fkaysanrooms/repository/commits/78fc4e1e1c", try lookupUrl(allocator, hosts.kaysanrooms, "78fc4e1e1c"));
}

const gitlab_list_sample =
    \\[{"id":"78fc4e1e1c369e54a9ba5ed0cffc8963d435ec64","short_id":"78fc4e1e","created_at":"2026-12-14T20:00:00.000-06:00","parent_ids":["1578852a27ce099b348f8840a65689c9efb275b7"],"title":"Fix embedded 3.5.2 combat event classification and parry answers","message":"Fix embedded 3.5.2 combat event classification and parry answers\r\n\r\nParry answers now match.\n","author_name":"kaysanna","authored_date":"2026-12-14T20:00:00.000-06:00","committer_name":"kaysanna","committed_date":"2026-12-14T20:00:00.000-06:00","trailers":{},"web_url":"https://gitlab.com/x"}]
;
const gitlab_one_sample =
    \\{"id":"cd36802990a7c5e30ee3f678071ae4000d043a63","message":"Merge branch 'kaysanroomswithparse'\n","committed_date":"2026-12-13T09:00:00.000+01:00"}
;

test "GitLab commit lists and single commits parse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const listed = try parseList(allocator, gitlab_list_sample);
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expectEqualStrings("78fc4e1e1c369e54a9ba5ed0cffc8963d435ec64", listed[0].id);
    try std.testing.expectEqualStrings("2026-12-15", listed[0].date); // 20:00 at -06:00 is the 15th in UTC
    try std.testing.expectEqualStrings("Fix embedded 3.5.2 combat event classification and parry answers", listed[0].summary);
    try std.testing.expectEqualStrings("Fix embedded 3.5.2 combat event classification and parry answers\n\nParry answers now match.", listed[0].message);
    const one = try parseOne(allocator, gitlab_one_sample);
    try std.testing.expectEqualStrings("cd36802990a7c5e30ee3f678071ae4000d043a63", one.id);
    try std.testing.expectEqualStrings("2026-12-13", one.date);
    try std.testing.expectError(error.UnexpectedReply, parseOne(allocator, "{\"message\":\"404 Commit Not Found\"}"));
    try std.testing.expectError(error.UnexpectedReply, parseOne(allocator, "{\"id\":\"cd36802990a7c5e30ee3f678071ae4000d043a63\",\"message\":\"x\"}")); // no date
    try std.testing.expectError(error.UnexpectedReply, parseOne(allocator, "{\"id\":\"cd36\",\"message\":\"x\",\"committed_date\":\"2026-12-13T09:00:00.000+01:00\"}")); // short id
}

test "a GitLab commit lookup and list come from the copy, and an unknown id is null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.create(allocator);
    defer world.tmp.cleanup();
    try testing.addKaysanrooms(allocator, &world.fake);
    const ctx = world.context();
    const found = (try lookup(ctx, hosts.kaysanrooms, testing.kaysan_commit[0..7])).?;
    try std.testing.expectEqualStrings(testing.kaysan_commit, found.id);
    try std.testing.expectEqualStrings("2026-12-14", found.date); // 16:54 at -06:00 is still the 14th in UTC
    try std.testing.expectEqualStrings("Fix embedded 3.5.2 combat event classification", found.summary);
    try std.testing.expectEqualStrings("Fix embedded 3.5.2 combat event classification", found.message);
    try std.testing.expect(try lookup(ctx, hosts.kaysanrooms, "0000000") == null);
    const page = try list(ctx, hosts.kaysanrooms, "kaysanroomswithparse", 1);
    try std.testing.expectEqual(@as(usize, 5), page.len);
    try std.testing.expectEqualStrings(testing.kaysan_commit, page[0].id);
    try std.testing.expectEqualStrings(testing.kaysan_real_351_commit, page[4].id);
    try std.testing.expectEqualStrings("2026-11-20", page[4].date);
    try std.testing.expectEqual(@as(usize, 0), (try list(ctx, hosts.kaysanrooms, "kaysanroomswithparse", 2)).len);
    try std.testing.expectEqual(@as(usize, 0), world.fake.requests - world.fake.ref_lists - world.fake.pack_fetches);
}

test "an older commit becomes a version entry with the patch for its game version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.create(allocator);
    defer world.tmp.cleanup();
    const ctx = world.context();
    const listing = (try hosts.fetchCatalog(allocator, std.testing.io, world.fake.net(), .{ .entries = &.{} }, &testing.two_servers)).listing;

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
    const listing = (try hosts.fetchCatalog(allocator, std.testing.io, world.fake.net(), .{ .entries = &.{} }, &testing.two_servers)).listing;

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
    const listing = (try hosts.fetchCatalog(allocator, std.testing.io, world.fake.net(), .{ .entries = &.{} }, &testing.two_servers)).listing;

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
    const listing = (try hosts.fetchCatalog(allocator, io, world.fake.net(), .{ .entries = &.{} }, &testing.two_servers)).listing;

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

test "a repo that holds both parts keeps each part's facts apart" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.create(allocator);
    defer world.tmp.cleanup();
    const c = testing.history.v333;
    var cache: Cache = .{};
    try cache.facts.append(allocator, .{ .repo = "kaysanrooms-server", .commit = c, .versions = &.{"CNBetaWin3.5.2"}, .zig = "0.16.0" });
    try cache.facts.append(allocator, .{ .repo = "kaysanrooms-patch", .commit = c, .versions = &.{"CNBetaWin3.5.2"}, .zig = "0.16.0", .exe_name = "ZenlessZoneZeroBeta.exe" });
    cache.save(allocator, io, world.tmp.dir);
    var reloaded = try Cache.load(allocator, io, world.tmp.dir);
    try std.testing.expect(reloaded.find("kaysanrooms-server", c).?.exe_name == null);
    try std.testing.expectEqualStrings("ZenlessZoneZeroBeta.exe", reloaded.find("kaysanrooms-patch", c).?.exe_name.?);

    // Today's names for Battle-stats are read as they were saved.
    try world.tmp.dir.writeFile(io, .{ .sub_path = cache_file, .data = std.fmt.comptimePrint(
        \\.{{ .facts = .{{
        \\    .{{ .repo = "battlestats", .commit = "{s}", .versions = .{{"CNBetaWin3.3.3"}}, .zig = "0.16.0" }},
        \\    .{{ .repo = "analytics-patch", .commit = "{s}", .versions = .{{"CNBetaWin3.3.3"}}, .zig = "0.16.0" }},
        \\}} }}
        \\
    , .{ testing.history.v333, testing.history.patch333 }) });
    var old = try Cache.load(allocator, io, world.tmp.dir);
    try std.testing.expect(old.find(hosts.battlestats.name, testing.history.v333) != null);
    try std.testing.expect(old.find(hosts.analytics_patch.name, testing.history.patch333) != null);
}

test "a Kaysanrooms server commit's facts are named for the server part" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.create(allocator);
    defer world.tmp.cleanup();
    try testing.addKaysanrooms(allocator, &world.fake);
    const c = testing.kaysan_351_commit;
    _ = try serverVersions(world.context(), .kaysanrooms, c);
    var count: usize = 0;
    for (world.cache.facts.items) |facts| {
        if (!std.mem.eql(u8, facts.commit, c)) continue;
        count += 1;
        try std.testing.expectEqualStrings("kaysanrooms-server", facts.repo);
    }
    try std.testing.expectEqual(@as(usize, 1), count);
}

test "blank answers are never saved, and blanks an older ZZZPSTools saved are read again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.create(allocator);
    defer world.tmp.cleanup();
    const listing = (try hosts.fetchCatalog(allocator, io, world.fake.net(), .{ .entries = &.{} }, &testing.two_servers)).listing;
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
    const listing = (try hosts.fetchCatalog(allocator, std.testing.io, world.fake.net(), .{ .entries = &.{} }, &testing.two_servers)).listing;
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
        const listing = (try hosts.fetchCatalog(allocator, std.testing.io, world.fake.net(), .{ .entries = &.{} }, &testing.two_servers)).listing;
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

test "an older Kaysanrooms commit gets its own version and the patch at the same commit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.create(allocator);
    defer world.tmp.cleanup();
    try testing.addKaysanrooms(allocator, &world.fake);
    const ctx = world.context();
    const listing = (try hosts.fetchCatalog(allocator, std.testing.io, world.fake.net(), .{ .entries = &.{} }, &.{ .kaysanrooms, .kaysanrooms_no_voices })).listing;

    const entry = (try entryFor(ctx, listing, .kaysanrooms, "kaysanroomswithparse", testing.kaysan_351_commit)).?;
    try std.testing.expectEqual(catalog.Source.kaysanrooms, entry.source);
    try std.testing.expectEqualStrings("CNBetaWin3.5.1", entry.client_version);
    try std.testing.expectEqualStrings("kaysanroomswithparse", entry.server.branch);
    try std.testing.expectEqualStrings(testing.kaysan_351_commit, entry.server.commit);
    try std.testing.expectEqualStrings("0.16.0", entry.server.zig);
    try std.testing.expectEqualStrings("kaysanroomswithparse", entry.patch.branch);
    try std.testing.expectEqualStrings(testing.kaysan_351_commit, entry.patch.commit);
    try std.testing.expectEqualStrings("0.16.0", entry.patch.zig);
    try std.testing.expectEqualStrings("ZenlessZoneZeroBeta.exe", entry.exe_name);
    try std.testing.expect(!world.recorder.saw("Looking for the patch"));
    // Each part's facts are filed under its own name.
    try std.testing.expect(world.cache.find("kaysanrooms-server", testing.kaysan_351_commit) != null);
    try std.testing.expectEqualStrings("ZenlessZoneZeroBeta.exe", world.cache.find("kaysanrooms-patch", testing.kaysan_351_commit).?.exe_name.?);

    const steps = try likelySteps(ctx, .kaysanrooms, "kaysanroomswithparse", "CNBetaWin3.5.1", "CNBetaWin3.5.2");
    try std.testing.expectEqual(@as(usize, 2), steps.len);
    try std.testing.expectEqualStrings("CNBetaWin3.5.1", steps[0]);
    try std.testing.expectEqualStrings("CNBetaWin3.5.2", steps[1]);
}

test "a Kaysanrooms commit whose build.zig names no config can't be installed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.create(allocator);
    defer world.tmp.cleanup();
    const ids = try testing.addKaysanHistory(allocator, &world.fake, &.{ .{ .kind = .installable_352 }, .{ .kind = .odd_build } }, &.{});
    const ctx = world.context();
    const odd = ids.with_parse[1];
    try std.testing.expect(try entryFor(ctx, .{ .entries = &.{} }, .kaysanrooms, "kaysanroomswithparse", odd) == null);
    try std.testing.expect(world.recorder.saw(try std.fmt.allocPrint(allocator, "failure: Kaysanrooms commit {s} can't be installed by ZZZPSTools: it doesn't have the files ZZZPSTools installs Kaysanrooms from.\n", .{odd[0..12]})));
}

/// A world with Kaysanrooms' pretend repo beside the others.
fn kaysanWorld(allocator: std.mem.Allocator) !*World {
    const world = try World.create(allocator);
    try testing.addKaysanrooms(allocator, &world.fake);
    return world;
}

test "Kaysanrooms commits get a verdict from their files, kept in commits.zon" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try kaysanWorld(allocator);
    defer world.tmp.cleanup();
    const Case = struct { commit: []const u8, verdict: Verdict };
    const cases = [_]Case{
        .{ .commit = testing.kaysan_commit, .verdict = .yes },
        .{ .commit = testing.kaysan_old_352_commit, .verdict = .yes },
        .{ .commit = testing.kaysan_no_logger_commit, .verdict = .no },
        .{ .commit = testing.kaysan_real_351_commit, .verdict = .no },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.verdict, try installable(world.context(), .kaysanrooms, case.commit));
        try std.testing.expectEqual(@as(?Verdict, case.verdict), knownInstallable(&world.cache, .kaysanrooms, case.commit));
    }
    try std.testing.expect(world.cache.changed);
    world.cache.save(allocator, io, world.tmp.dir);

    // From disk: every answer is known, with no request made.
    world.cache = try .load(allocator, io, world.tmp.dir);
    const before = world.fake.requests;
    for (cases) |case| try std.testing.expectEqual(@as(?Verdict, case.verdict), knownInstallable(&world.cache, .kaysanrooms, case.commit));
    for (cases) |case| try std.testing.expectEqual(case.verdict, try installable(world.context(), .kaysanrooms, case.commit));
    try std.testing.expectEqual(before, world.fake.requests);
    // The 3.5.1 commit names no game version, and is kept only for its "no".
    const real_351 = world.cache.find("kaysanrooms-server", testing.kaysan_real_351_commit).?;
    try std.testing.expectEqual(@as(usize, 0), real_351.versions.len);
    try std.testing.expectEqual(@as(?bool, false), real_351.installable);
    // A commit nobody asked about isn't known.
    try std.testing.expect(knownInstallable(&world.cache, .kaysanrooms, "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee") == null);
}

test "a network error or a blank answer leaves a commit unknown, and nothing is kept" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const commit = testing.kaysan_old_352_commit;

    // No copy, and gitlab.com refuses.
    const failing = try kaysanWorld(allocator);
    defer failing.tmp.cleanup();
    try failing.fake.failWith("https://gitlab.com/", .{ .status = 500 }, std.math.maxInt(usize));
    try std.testing.expectEqual(Verdict.unknown, try installable(failing.context(), .kaysanrooms, commit));
    try std.testing.expect(knownInstallable(&failing.cache, .kaysanrooms, commit) == null);
    failing.cache.save(allocator, io, failing.tmp.dir);
    var reloaded = try Cache.load(allocator, io, failing.tmp.dir);
    try std.testing.expect(reloaded.find("kaysanrooms-server", commit) == null);

    // The pin script is blank.
    const blank = try World.create(allocator);
    defer blank.tmp.cleanup();
    const blank_pin = (try testing.addKaysanHistory(allocator, &blank.fake, &.{.{ .kind = .blank_pin }}, &.{})).with_parse[0];
    try std.testing.expectEqual(Verdict.unknown, try installable(blank.context(), .kaysanrooms, blank_pin));
    try std.testing.expect(knownInstallable(&blank.cache, .kaysanrooms, blank_pin) == null);
    blank.cache.save(allocator, io, blank.tmp.dir);
    reloaded = try Cache.load(allocator, io, blank.tmp.dir);
    try std.testing.expect(reloaded.find("kaysanrooms-server", blank_pin).?.installable == null);

    // So does its build.zig: no game version, and still no answer kept.
    const blank_config = try World.create(allocator);
    defer blank_config.tmp.cleanup();
    const blank_build = (try testing.addKaysanHistory(allocator, &blank_config.fake, &.{.{ .kind = .blank_build }}, &.{})).with_parse[0];
    try std.testing.expectEqual(Verdict.unknown, try installable(blank_config.context(), .kaysanrooms, blank_build));
    blank_config.cache.save(allocator, io, blank_config.tmp.dir);
    reloaded = try Cache.load(allocator, io, blank_config.tmp.dir);
    try std.testing.expect(reloaded.find("kaysanrooms-server", blank_build) == null);
}

test "Battle-stats commits are installable without any extra read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.create(allocator);
    defer world.tmp.cleanup();
    world.fake.record_urls = true;
    const before = world.fake.requests;
    for ([_]catalog.Source{ .battlestats, .remielle }) |source| {
        try std.testing.expectEqual(Verdict.yes, try installable(world.context(), source, testing.history.v333));
        try std.testing.expectEqual(@as(?Verdict, .yes), knownInstallable(&world.cache, source, testing.history.v333));
    }
    try std.testing.expectEqual(before, world.fake.requests);

    const listing = (try hosts.fetchCatalog(allocator, io, world.fake.net(), .{ .entries = &.{} }, &testing.two_servers)).listing;
    _ = (try entryFor(world.context(), listing, .battlestats, "0.1.x", testing.history.v333)).?;
    try std.testing.expect(world.fake.urls.items.len > 0);
    for (world.fake.urls.items) |url| {
        try std.testing.expect(std.mem.indexOf(u8, url, "Install-ClientPatch") == null);
        try std.testing.expect(std.mem.indexOf(u8, url, "manifest.json") == null);
    }
    try std.testing.expect(world.cache.find(hosts.battlestats.name, testing.history.v333).?.installable == null);
    var reloaded = try Cache.load(allocator, io, world.tmp.dir);
    try std.testing.expect(reloaded.find(hosts.battlestats.name, testing.history.v333).?.installable == null);
}

test "a typed Kaysanrooms commit ZZZPSTools can't install is refused before anything is downloaded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try kaysanWorld(allocator);
    defer world.tmp.cleanup();
    const ctx = world.context();
    const branch = "kaysanroomswithparse";
    const listing = (try hosts.fetchCatalog(allocator, std.testing.io, world.fake.net(), .{ .entries = &.{} }, &.{.kaysanrooms})).listing;
    const real_351_line = "failure: Kaysanrooms commit " ++ testing.kaysan_real_351_commit[0..12] ++ " can't be installed by ZZZPSTools: it doesn't have the files ZZZPSTools installs Kaysanrooms from.\n";
    const no_logger_line = "failure: Kaysanrooms commit " ++ testing.kaysan_no_logger_commit[0..12] ++ " can't be installed by ZZZPSTools: it doesn't have the files ZZZPSTools installs Kaysanrooms from.\n";

    try std.testing.expect(try entryFor(ctx, listing, .kaysanrooms, branch, testing.kaysan_real_351_commit) == null);
    try std.testing.expect(world.recorder.saw(real_351_line));
    try std.testing.expect(!world.recorder.saw("doesn't say which game version"));
    try std.testing.expect(try entryFor(ctx, listing, .kaysanrooms, branch, testing.kaysan_no_logger_commit) == null);
    try std.testing.expect(world.recorder.saw(no_logger_line));
    // Refused before the Zig check: neither commit's build.zig.zon was read.
    try std.testing.expect(world.cache.find("kaysanrooms-server", testing.kaysan_no_logger_commit).?.zig == null);
    try std.testing.expectEqual(@as(usize, 0), world.fake.repo_fetches);

    // `update --commit` takes the same path, and says the same.
    try std.testing.expect(try older_mod.typed(ctx, listing, .kaysanrooms, branch, testing.kaysan_real_351_commit[0..7]) == null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, world.recorder.log.written(), real_351_line));
    try std.testing.expectEqual(@as(usize, 0), world.fake.repo_fetches);

    // An installable older commit still becomes an entry.
    const entry = (try entryFor(ctx, listing, .kaysanrooms, branch, testing.kaysan_old_352_commit)).?;
    try std.testing.expectEqualStrings("CNBetaWin3.5.2", entry.client_version);
}

const older_mod = @import("older.zig");

test "real Kaysanrooms commits: only installable ones are offered (only with ZZZPSTOOLS_KAYSAN_NET)" {
    // Reads gitlab.com through git only (the local copy of the repo). Nothing is run.
    if (!(std.testing.environ.containsUnempty(std.testing.allocator, "ZZZPSTOOLS_KAYSAN_NET") catch false)) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var http: net_mod.Http = .init(std.testing.allocator, io);
    defer http.deinit();
    var environ = try std.testing.environ.createMap(a);
    http.client.initDefaultProxies(a, &environ) catch {};
    var recorder = Recorder.init(a, &.{});
    var cache: Cache = .{};
    var network = http.net();
    network.copies = try testing.copiesAt(a, try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path }));
    const ctx: Context = .{ .allocator = a, .io = io, .net = network, .events = recorder.events(), .root = tmp.dir, .cache = &cache };

    const Case = struct { source: catalog.Source, id: []const u8, verdict: Verdict, head: bool };
    const cases = [_]Case{
        .{ .source = .kaysanrooms, .id = "78fc4e1e1c369e54a9ba5ed0cffc8963d435ec64", .verdict = .yes, .head = true },
        .{ .source = .kaysanrooms, .id = "1578852a27ce099b348f8840a65689c9efb275b7", .verdict = .yes, .head = false },
        .{ .source = .kaysanrooms, .id = "d812d44ac8ec00cdf5c91954eab7f364e758f1a7", .verdict = .no, .head = false },
        .{ .source = .kaysanrooms, .id = "e4ca24e", .verdict = .no, .head = false },
        .{ .source = .kaysanrooms, .id = "b78077e", .verdict = .no, .head = false },
        .{ .source = .kaysanrooms_no_voices, .id = "cd36802", .verdict = .yes, .head = true },
        .{ .source = .kaysanrooms_no_voices, .id = "6ddf1ac", .verdict = .no, .head = false },
    };
    const heads = try hosts.listBranches(a, io, ctx.net, hosts.kaysanrooms);
    for (cases) |case| {
        // A head that has moved is not asserted; only the older commits are.
        if (case.head) {
            var at_head = false;
            for (heads) |head| if (std.mem.startsWith(u8, head.commit, case.id[0..7])) {
                at_head = true;
            };
            if (!at_head) continue;
        }
        const commit = (try lookup(ctx, hosts.kaysanrooms, case.id)) orelse return error.TestUnexpectedResult;
        const got = try installable(ctx, case.source, commit.id);
        std.testing.expectEqual(case.verdict, got) catch |err| {
            std.debug.print("{s}: expected {s}, got {s}\n", .{ case.id, @tagName(case.verdict), @tagName(got) });
            return err;
        };
    }
}
