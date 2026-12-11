//! The questions that pick an older server commit: which branch, then which commit of it, with
//! its game version beside each. Setup and update call `pick`; `update --commit` calls `typed`.

const std = @import("std");
const zift = @import("zift");
const catalog = @import("catalog.zig");
const commits = @import("commits.zig");
const hosts = @import("hosts.zig");
const words = @import("words.zig");

/// A commit message's first line longer than this is cut to `summary_kept` characters and "...".
const summary_width = 45;
const summary_kept = summary_width - 3;
const version_width = 14;
const show_older = std.fmt.comptimePrint("Show {d} older commits...", .{commits.page_size});
const type_id = "Type a commit id...";

/// Asks for a commit of `source` and returns its version entry (spec 3.1, 3.2). With `branch` null,
/// asks "Branch" when the source has more than one head. A commit that can't be installed is
/// explained and the list asked again. A list that can't be downloaded is explained: error.Reported.
pub fn pick(ctx: commits.Context, listing: catalog.Listing, source: catalog.Source, branch: ?[]const u8) !catalog.Entry {
    const on_branch = branch orelse try askBranch(ctx, listing, source);
    var shown: Shown = .{};
    try shown.readNext(ctx, source, on_branch);
    while (true) {
        const index = try ctx.events.prompter.choose("Commit", try shown.choices(ctx.allocator), 0);
        if (index < shown.lines.items.len) {
            const commit = shown.found.items[index];
            if (try check(ctx, listing, source, on_branch, commit.id)) |entry| return entry;
            ctx.events.say(.info, "Pick another commit.", .{});
        } else if (shown.older and index == shown.lines.items.len) {
            try shown.readNext(ctx, source, on_branch);
        } else {
            const text = try ctx.events.prompter.text("Commit id (7 or more characters)", null);
            const id = try fullId(ctx, source, text) orelse continue;
            if (try check(ctx, listing, source, on_branch, id)) |entry| return entry;
            ctx.events.say(.info, "Pick another commit.", .{});
        }
    }
}

/// `update --commit`: the entry for the typed `id` on `branch`; explained and null when unusable.
pub fn typed(ctx: commits.Context, listing: catalog.Listing, source: catalog.Source, branch: []const u8, id: []const u8) !?catalog.Entry {
    const full = try fullId(ctx, source, id) orelse return null;
    return check(ctx, listing, source, branch, full);
}

/// One line of the Commit list: "{date}  {version: <14}  {summary: <45}  {id12}". `version` "?" when unknown.
pub fn line(allocator: std.mem.Allocator, commit: commits.Commit, version: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    const writer = &out.writer;
    try writer.print("{s}  ", .{commit.date});
    try writePadded(writer, version, version_width);
    try writer.writeAll("  ");
    const summary = if (characters(commit.summary) > summary_width)
        try std.fmt.allocPrint(allocator, "{s}...", .{firstCharacters(commit.summary, summary_kept)})
    else
        commit.summary;
    try writePadded(writer, summary, summary_width);
    try writer.print("  {s}", .{commit.id[0..@min(commit.id.len, 12)]});
    return out.toOwnedSlice();
}

/// One line of the Branch list (spec 3.1).
pub fn branchLabel(allocator: std.mem.Allocator, listing: catalog.Listing, head: catalog.Head) ![]u8 {
    const version = catalog.newestVersion(head.versions) orelse return std.fmt.allocPrint(allocator, "{s} (game version unknown)", .{head.branch});
    for (listing.entries) |entry| {
        if (entry.source != head.source or !std.mem.eql(u8, entry.server.branch, head.branch)) continue;
        if (!std.mem.eql(u8, entry.server.commit, head.commit) or !std.mem.eql(u8, entry.client_version, version)) continue;
        const name = catalog.label(entry);
        if (name.len == 0) return std.fmt.allocPrint(allocator, "{s} ({s})", .{ head.branch, version });
        return std.fmt.allocPrint(allocator, "{s} ({s} - {s})", .{ head.branch, version, name });
    }
    return std.fmt.allocPrint(allocator, "{s} ({s}, no patch for its newest commit yet)", .{ head.branch, version });
}

/// The branch to list: the source's only one, or the one asked for.
fn askBranch(ctx: commits.Context, listing: catalog.Listing, source: catalog.Source) ![]const u8 {
    var heads: std.ArrayList(catalog.Head) = .empty;
    for (listing.heads) |head| {
        if (head.source == source) try heads.append(ctx.allocator, head);
    }
    // Only a list of versions saved by an earlier ZZZPSTools, used offline, has versions but no
    // branches: a downloaded one names a branch for each version.
    if (heads.items.len == 0) {
        ctx.events.say(.failure, "No branch of {s} can be read right now: the list of versions has to be downloaded once first. Try again when you're online.", .{source.title()});
        return error.Reported;
    }
    if (heads.items.len == 1) return heads.items[0].branch;
    const labels = try ctx.allocator.alloc([]const u8, heads.items.len);
    for (heads.items, labels) |head, *label| label.* = try branchLabel(ctx.allocator, listing, head);
    return heads.items[try ctx.events.prompter.choose("Branch", labels, 0)].branch;
}

/// The commits listed so far, each with its line.
const Shown = struct {
    found: std.ArrayList(commits.Commit) = .empty,
    lines: std.ArrayList([]const u8) = .empty,
    pages: usize = 0,
    /// Whether the last page read was a full one, so there may be older commits.
    older: bool = true,

    /// The Commit question's choices: the lines, then the extras.
    fn choices(self: Shown, allocator: std.mem.Allocator) ![]const []const u8 {
        var all: std.ArrayList([]const u8) = .empty;
        try all.appendSlice(allocator, self.lines.items);
        if (self.older) try all.append(allocator, show_older);
        try all.append(allocator, type_id);
        return all.toOwnedSlice(allocator);
    }

    /// Reads the next page of `branch`'s commits, and each one's game version.
    fn readNext(self: *Shown, ctx: commits.Context, source: catalog.Source, branch: []const u8) !void {
        if (zift.stopRequested()) return error.Interrupted;
        const repo = hosts.serverRepo(source);
        const page = commits.list(ctx, repo, branch, self.pages + 1) catch |err| {
            const failed: anyerror = err;
            if (failed == error.OutOfMemory or failed == error.Canceled) return failed;
            ctx.events.say(.failure, "Can't download the list of commits for {s}, branch {s}.", .{ source.title(), branch });
            words.explain(ctx.events, failed, ctx.net.lastFailure());
            return error.Reported;
        };
        self.pages += 1;
        self.older = page.len == commits.page_size;
        if (page.len == 0) return ctx.events.say(.info, "There are no older commits.", .{});
        // What was read is kept even when nothing is picked.
        defer if (ctx.cache.changed) ctx.cache.save(ctx.allocator, ctx.io, ctx.root);
        defer ctx.events.progressDone();
        for (page, 0..) |commit, done| {
            if (zift.stopRequested()) return error.Interrupted;
            ctx.events.count("Reading commits", done, page.len);
            const version = try gameVersion(ctx, repo, commit.id);
            try self.found.append(ctx.allocator, commit);
            try self.lines.append(ctx.allocator, try line(ctx.allocator, commit, version));
        }
        ctx.events.count("Reading commits", page.len, page.len);
    }
};

/// A server commit's newest game version, or "?" when it can't be read right now.
fn gameVersion(ctx: commits.Context, repo: hosts.Repo, id: []const u8) ![]const u8 {
    const versions = commits.serverVersions(ctx, repo, id) catch |err| {
        const failed: anyerror = err;
        if (failed == error.OutOfMemory or failed == error.Canceled) return failed;
        return "?";
    };
    return catalog.newestVersion(versions) orelse "?";
}

/// What `fullId` says for a typed id that isn't one (and the window's ID box).
pub const id_words = "A commit id is 7 to 40 of the characters 0-9 and a-f, for example 9fe4af0447.";

/// `text` trimmed and lowercased when it's 7 to 40 hex characters; null otherwise.
pub fn idShape(allocator: std.mem.Allocator, text: []const u8) !?[]const u8 {
    const id = try std.ascii.allocLowerString(allocator, std.mem.trim(u8, text, " \t\r\n"));
    for (id) |char| if (!std.ascii.isHex(char)) return null;
    if (id.len < 7 or id.len > 40) return null;
    return id;
}

/// The whole id a typed one names, or null when it's explained as unusable.
fn fullId(ctx: commits.Context, source: catalog.Source, typed_text: []const u8) !?[]const u8 {
    const id = try idShape(ctx.allocator, typed_text) orelse {
        ctx.events.say(.failure, id_words, .{});
        return null;
    };
    const found = commits.lookup(ctx, hosts.serverRepo(source), id) catch |err| {
        const failed: anyerror = err;
        if (failed == error.OutOfMemory or failed == error.Canceled) return failed;
        ctx.events.say(.failure, "Can't look up commit {s} in {s}.", .{ id, source.title() });
        words.explain(ctx.events, failed, ctx.net.lastFailure());
        return error.Reported;
    };
    const commit = found orelse {
        ctx.events.say(.failure, "No commit {s} in {s}.", .{ id, source.title() });
        return null;
    };
    return commit.id;
}

/// The entry for server commit `id`, logged as picked. Null when it can't be installed: `entryFor`
/// has said why. A download that failed is `error.Reported`, passed on as it is.
fn check(ctx: commits.Context, listing: catalog.Listing, source: catalog.Source, branch: []const u8, id: []const u8) !?catalog.Entry {
    const entry = try commits.entryFor(ctx, listing, source, branch, id) orelse return null;
    ctx.events.note("picked commit {s}: {s}, branch {s}, {s}", .{ entry.server.commit, source.title(), branch, entry.client_version });
    return entry;
}

/// How many characters `text` has: code points, not bytes.
fn characters(text: []const u8) usize {
    var count: usize = 0;
    for (text) |byte| {
        if (byte & 0xC0 != 0x80) count += 1;
    }
    return count;
}

/// `text` up to its first `count` characters, never cutting one in the middle.
fn firstCharacters(text: []const u8, count: usize) []const u8 {
    var seen: usize = 0;
    for (text, 0..) |byte, at| {
        if (byte & 0xC0 == 0x80) continue;
        if (seen == count) return text[0..at];
        seen += 1;
    }
    return text;
}

/// `text`, then spaces to fill `width` characters.
fn writePadded(writer: *std.Io.Writer, text: []const u8, width: usize) !void {
    try writer.writeAll(text);
    try writer.splatByteAll(' ', width -| characters(text));
}

const testing = @import("testing.zig");
const World = commits.World;

fn answers(world: *World, script: []const zift.ScriptedPrompter.Answer) void {
    world.recorder.script = .{ .answers = script };
}

test "a commit's line has its date, game version, a short description and id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const id = testing.history.v333;

    const plain = try line(allocator, .{ .id = id, .date = "2026-09-22", .summary = "Update to v3.3.3" }, "CNBetaWin3.3.3");
    try std.testing.expectEqualStrings(
        std.fmt.comptimePrint("2026-09-22  CNBetaWin3.3.3  Update to v3.3.3{s}  a33300000000", .{&@as([29]u8, @splat(' '))}),
        plain,
    );

    // Characters count as Unicode code points: 60 Chinese characters keep 42 of them, whole.
    const chinese = try std.mem.concat(allocator, u8, &@as([30][]const u8, @splat("更新")));
    const kept = try std.mem.concat(allocator, u8, &@as([21][]const u8, @splat("更新")));
    const cut = try line(allocator, .{ .id = id, .date = "2026-09-22", .summary = chinese }, "CNBetaWin3.3.3");
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(allocator, "2026-09-22  CNBetaWin3.3.3  {s}...  a33300000000", .{kept}), cut);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut));

    // 45 characters fit as they are; 46 are cut to 42 and "...".
    const exact: [45]u8 = @splat('a');
    const over: [46]u8 = @splat('a');
    try std.testing.expectEqualStrings("2026-09-22  CNBetaWin3.3.3  " ++ exact ++ "  a33300000000", try line(allocator, .{ .id = id, .date = "2026-09-22", .summary = &exact }, "CNBetaWin3.3.3"));
    try std.testing.expectEqualStrings("2026-09-22  CNBetaWin3.3.3  " ++ @as([42]u8, @splat('a')) ++ "...  a33300000000", try line(allocator, .{ .id = id, .date = "2026-09-22", .summary = &over }, "CNBetaWin3.3.3"));

    // An unknown game version is "?", padded like the others.
    const unknown = try line(allocator, .{ .id = id, .date = "2026-09-22", .summary = "Update to v3.3.3" }, "?");
    try std.testing.expectEqualStrings(std.fmt.comptimePrint("?{s}", .{&@as([13]u8, @splat(' '))}), unknown[12..26]);
}

test "a long message still makes the same CLI line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const summary: [60]u8 = @splat('s');
    const with = try line(allocator, .{ .id = testing.history.v333, .date = "2026-09-22", .summary = &summary, .message = &(summary ++ "\n\nA much longer explanation follows here.".*) }, "CNBetaWin3.3.3");
    const without = try line(allocator, .{ .id = testing.history.v333, .date = "2026-09-22", .summary = &summary, .message = "" }, "CNBetaWin3.3.3");
    try std.testing.expectEqualStrings(without, with);
}

test "the commit list shows 20 at a time, and older ones on request" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.create(allocator);
    defer world.tmp.cleanup();
    const listing = (try hosts.fetchCatalog(allocator, std.testing.io, world.fake.net(), .{ .entries = &.{} }, &hosts.sources)).listing;
    // A game version that can't be downloaded right now shows as "?".
    const filler_5 = try std.fmt.allocPrint(allocator, "f{d:0>39}", .{5});
    try world.fake.failWith(try hosts.fileUrl(allocator, hosts.battlestats, filler_5, "dpsv/config.zon"), .{ .status = 503 }, std.math.maxInt(usize));

    answers(world, &.{ .{ .choose = 20 }, .{ .choose = 20 } });
    const entry = try pick(world.context(), listing, .battlestats, null);
    try std.testing.expectEqualStrings(testing.history.v330, entry.server.commit);
    try std.testing.expectEqualStrings(testing.history.patch330, entry.patch.commit);
    try std.testing.expect(world.recorder.finished());
    try std.testing.expect(!world.recorder.asked("Branch ["));
    try std.testing.expect(world.recorder.asked("Commit [2026-09-25  CNBetaWin3.3.4  fix(rmpb): correct properties typo"));
    try std.testing.expect(world.recorder.asked("  - 2026-09-11  ?"));
    try std.testing.expect(world.recorder.asked("  - 2026-09-10  ?" ++ @as([15]u8, @splat(' ')) ++ "Filler commit 5 "));
    try std.testing.expect(world.recorder.asked("  - 2026-09-10  CNBetaWin3.3.2  Filler commit 6 "));
    try std.testing.expect(world.recorder.asked("  - Type a commit id..."));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, world.recorder.questions.written(), "Show 20 older commits..."));
}

test "blanks met while the commit list is shown aren't written to commits.zon" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.create(allocator);
    defer world.tmp.cleanup();
    const listing = (try hosts.fetchCatalog(allocator, std.testing.io, world.fake.net(), .{ .entries = &.{} }, &hosts.sources)).listing;
    // The first page holds a commit with no dpsv/config.zon; the newest is picked.
    answers(world, &.{.{ .choose = 0 }});
    _ = try pick(world.context(), listing, .battlestats, null);
    const saved = try world.tmp.dir.readFileAlloc(std.testing.io, commits.cache_file, allocator, .limited(1024 * 1024));
    try std.testing.expect(std.mem.indexOf(u8, saved, testing.history.v333) != null);
    try std.testing.expect(std.mem.indexOf(u8, saved, testing.history.no_config) == null);
}

test "a commit that can't be installed is explained and the list asked again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.create(allocator);
    defer world.tmp.cleanup();
    const listing = (try hosts.fetchCatalog(allocator, std.testing.io, world.fake.net(), .{ .entries = &.{} }, &hosts.sources)).listing;

    answers(world, &.{ .{ .choose = 3 }, .{ .choose = 2 } });
    const entry = try pick(world.context(), listing, .battlestats, null);
    try std.testing.expectEqualStrings(testing.history.v333, entry.server.commit);
    try std.testing.expectEqualStrings("CNBetaWin3.3.3", entry.client_version);
    try std.testing.expect(world.recorder.finished());
    try std.testing.expect(world.recorder.saw("No patch was made for CNBetaWin3.3.2"));
    try std.testing.expect(world.recorder.saw("info: Pick another commit.\n"));
    try std.testing.expect(world.recorder.noted("picked commit a333000000000000000000000000000000000000: Battle-stats (adds combat logs), branch 0.1.x, CNBetaWin3.3.3"));
}

test "a typed commit id is looked up, and a bad one asked again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.create(allocator);
    defer world.tmp.cleanup();
    const listing = (try hosts.fetchCatalog(allocator, std.testing.io, world.fake.net(), .{ .entries = &.{} }, &hosts.sources)).listing;
    try world.fake.failWith(try commits.lookupUrl(allocator, hosts.battlestats, "0000000"), .{ .status = 404 }, 1);

    answers(world, &.{
        .{ .choose = 21 }, .{ .text = "xyz" },
        .{ .choose = 21 }, .{ .text = "0000000" },
        .{ .choose = 21 }, .{ .text = " A333000 " },
    });
    const entry = try pick(world.context(), listing, .battlestats, null);
    try std.testing.expectEqualStrings(testing.history.v333, entry.server.commit);
    try std.testing.expect(world.recorder.finished());
    try std.testing.expect(world.recorder.saw("failure: A commit id is 7 to 40 of the characters 0-9 and a-f, for example 9fe4af0447.\n"));
    try std.testing.expect(world.recorder.saw("failure: No commit 0000000 in Battle-stats (adds combat logs).\n"));
    try std.testing.expect(world.recorder.asked("Commit id (7 or more characters) []"));

    // `update --commit` asks no list: the same checks, then null.
    try std.testing.expectEqualStrings(testing.history.v334, (try typed(world.context(), listing, .battlestats, "0.1.x", "A334000")).?.server.commit);
    try std.testing.expect(try typed(world.context(), listing, .battlestats, "0.1.x", "not hex") == null);
    try std.testing.expect(try typed(world.context(), listing, .battlestats, "0.1.x", "a332000") == null);
    try std.testing.expect(world.recorder.saw("failure: No patch was made for CNBetaWin3.3.2, so commit a33200000000 can't be installed.\n"));
}

test "Upstream asks which branch first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.create(allocator);
    defer world.tmp.cleanup();
    const listing = (try hosts.fetchCatalog(allocator, std.testing.io, world.fake.net(), .{ .entries = &.{} }, &hosts.sources)).listing;

    answers(world, &.{ .{ .choose = 0 }, .{ .choose = 1 } });
    const entry = try pick(world.context(), listing, .remielle, null);
    try std.testing.expectEqualStrings(testing.history.upstream333, entry.server.commit);
    try std.testing.expectEqualStrings(testing.history.patch333, entry.patch.commit);
    try std.testing.expect(world.recorder.finished());
    try std.testing.expect(world.recorder.asked("Branch [0.1.x (CNBetaWin3.3.4 - CN Beta)]"));
    try std.testing.expect(world.recorder.asked("  - prod (OSPRODWin3.2.0 - Live (prod): emulates the current live version of ZZZ)"));

    // A source with no branch to list can't be asked about.
    try std.testing.expectError(error.Reported, pick(world.context(), .{ .entries = &.{} }, .battlestats, null));
    try std.testing.expect(world.recorder.saw("failure: No branch of Battle-stats (adds combat logs) can be read right now: the list of versions has to be downloaded once first. Try again when you're online.\n"));
}

test "a branch whose newest commit has no patch is marked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const head: catalog.Head = .{ .source = .battlestats, .branch = "0.1.x", .commit = "e335000000000000000000000000000000000000", .zig = "0.16.0", .versions = &.{"CNBetaWin3.3.5"} };
    try std.testing.expectEqualStrings("0.1.x (CNBetaWin3.3.5, no patch for its newest commit yet)", try branchLabel(allocator, .{ .entries = &.{}, .heads = &.{head} }, head));
}

test "a commit list that can't be downloaded is explained, with nothing changed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.create(allocator);
    defer world.tmp.cleanup();
    const listing = (try hosts.fetchCatalog(allocator, std.testing.io, world.fake.net(), .{ .entries = &.{} }, &hosts.sources)).listing;
    try world.fake.failWith("https://gitea.com/api/v1/repos/analytics.moe/analytics-server/commits", .{ .status = 403 }, 1);

    try std.testing.expectError(error.Reported, pick(world.context(), listing, .battlestats, null));
    try std.testing.expect(world.recorder.saw("failure: Can't download the list of commits for Battle-stats (adds combat logs), branch 0.1.x.\n"));
    try std.testing.expect(world.recorder.saw("gitea.com refused the download."));
    try std.testing.expectError(error.FileNotFound, world.tmp.dir.statFile(std.testing.io, commits.cache_file, .{}));

    // Ctrl+C is noticed before anything is read.
    zift.requestStop();
    defer zift.clearStop();
    try std.testing.expectError(error.Interrupted, pick(world.context(), listing, .battlestats, null));
}

test "a typed commit id is 7 to 40 hex characters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const forty = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    try std.testing.expectEqualStrings("9fe4af0", (try idShape(allocator, " 9FE4AF0 ")).?);
    try std.testing.expect(try idShape(allocator, "9fe4af") == null);
    try std.testing.expect(try idShape(allocator, "xyz1234") == null);
    try std.testing.expect(try idShape(allocator, forty ++ "a") == null);
    try std.testing.expectEqualStrings(forty, (try idShape(allocator, forty)).?);
}
