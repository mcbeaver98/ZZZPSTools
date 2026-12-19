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
    /// How many commits of the next page (page `pages` + 1) were already looked at, when a read stopped part-way through it.
    within: usize = 0,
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

    /// Reads the next page of `branch`'s commits, and each one's game version. A commit ZZZPSTools
    /// can't install (a definite no from `commits.installable`) is left out. Pages are read until
    /// one line was added, the branch ends, or `pages_per_read` pages were read; with nothing added,
    /// it says so. A page is also left part-way (`within` says where it goes on) when `verdict_reads`
    /// verdicts were read, `refused_in_a_row` of them refusals in a row, or a read failed (the
    /// failure is said, and the lines found stay).
    fn readNext(self: *Shown, ctx: commits.Context, source: catalog.Source, branch: []const u8) !void {
        if (zift.stopRequested()) return error.Interrupted;
        const repo = hosts.serverRepo(source);
        // What was read is kept even when nothing is picked.
        defer if (ctx.cache.changed) ctx.cache.save(ctx.allocator, ctx.io, ctx.root);
        const first_line = self.lines.items.len;
        var read_here: usize = 0;
        var pages_read: usize = 0;
        var reads: usize = 0;
        var refused_run: usize = 0;
        var failed_read = false;
        paging: while (true) {
            const page = commits.list(ctx, repo, branch, self.pages + 1) catch |err| {
                const failed: anyerror = err;
                if (failed == error.OutOfMemory or failed == error.Canceled) return failed;
                ctx.events.say(.failure, "Can't download the list of commits for {s}, branch {s}.", .{ source.title(), branch });
                words.explain(ctx.events, failed, ctx.net.lastFailure());
                return error.Reported;
            };
            pages_read += 1;
            self.older = page.len == commits.page_size;
            if (page.len == 0) {
                self.pages += 1;
                if (pages_read == 1) return ctx.events.say(.info, "There are no older commits.", .{});
                break;
            }
            defer ctx.events.progressDone();
            var at = self.within;
            while (at < page.len) : (at += 1) {
                const commit = page[at];
                if (zift.stopRequested()) return error.Interrupted;
                ctx.events.count("Reading commits", at, page.len);
                const verdict = commits.knownInstallable(ctx.cache, source, commit.id) orelse unknown: {
                    if (reads >= verdict_reads) {
                        self.older = true;
                        break :paging;
                    }
                    reads += 1;
                    // A read that fails ends this one: asking on only makes the site refuse longer.
                    const read = commits.readInstallable(ctx, source, commit.id) catch |err| {
                        const failed: anyerror = err;
                        if (failed == error.OutOfMemory or failed == error.Canceled or failed == error.Interrupted) return failed;
                        ctx.events.say(.failure, "Can't check commit {s} right now, because a download it needs failed.", .{commits.shortId(commit.id)});
                        words.explain(ctx.events, failed, ctx.net.lastFailure());
                        failed_read = true;
                        self.older = true;
                        break :paging;
                    };
                    if (read == .no) refused_run += 1 else refused_run = 0;
                    break :unknown read;
                };
                self.within = at + 1;
                read_here += 1;
                if (verdict == .no) {
                    // Refused commits come in runs: the rest are very likely older ones.
                    if (refused_run >= refused_in_a_row) {
                        self.older = true;
                        break :paging;
                    }
                    continue;
                }
                const version = try gameVersion(ctx, source, commit.id);
                try self.found.append(ctx.allocator, commit);
                try self.lines.append(ctx.allocator, try line(ctx.allocator, commit, version));
            }
            ctx.events.count("Reading commits", page.len, page.len);
            self.pages += 1;
            self.within = 0;
            if (self.lines.items.len > first_line or !self.older or pages_read >= pages_per_read) break;
        }
        if (self.lines.items.len > first_line or failed_read) return;
        if (self.older) {
            ctx.events.say(.info, "{s}", .{try noneText(ctx.allocator, self.lines.items.len > 0, read_here, source.name())});
        } else {
            ctx.events.say(.info, no_installable, .{ source.name(), branch });
        }
    }
};

/// How many commits' install verdicts one `readNext` (and one `update.commits` look) reads at most.
pub const verdict_reads = 12;
/// How many definite refusals in a row end one `readNext` (and one `update.commits` look).
pub const refused_in_a_row = 6;

/// The most pages one `readNext` reads while it finds no commit to list.
const pages_per_read = 5;

/// Said when a branch has no commit ZZZPSTools can install: the server's name, the branch.
pub const no_installable = "No older commit of {s} on branch {s} can be installed by ZZZPSTools, so none is listed.";
/// Said when the pages read held none: how many commits were read, the server's name.
pub const none_in_next = "None of the next {d} commits of {s} can be installed by ZZZPSTools.";

/// Said when the commits read after the listed rows held none: how many commits were read, the server's name.
pub const none_after = "The next {d} commits of {s} after these can't be installed by ZZZPSTools, so they aren't listed.";

/// `none_after` when rows are listed above the note, else `none_in_next`.
pub fn noneText(allocator: std.mem.Allocator, rows_above: bool, read: usize, name: []const u8) ![]const u8 {
    return if (rows_above) std.fmt.allocPrint(allocator, none_after, .{ read, name }) else std.fmt.allocPrint(allocator, none_in_next, .{ read, name });
}

/// A server commit's newest game version, or "?" when it can't be read right now.
fn gameVersion(ctx: commits.Context, source: catalog.Source, id: []const u8) ![]const u8 {
    const versions = commits.serverVersions(ctx, source, id) catch |err| {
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
    const listing = (try hosts.fetchCatalog(allocator, std.testing.io, world.fake.net(), .{ .entries = &.{} }, &testing.two_servers)).listing;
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
    const listing = (try hosts.fetchCatalog(allocator, std.testing.io, world.fake.net(), .{ .entries = &.{} }, &testing.two_servers)).listing;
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
    const listing = (try hosts.fetchCatalog(allocator, std.testing.io, world.fake.net(), .{ .entries = &.{} }, &testing.two_servers)).listing;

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
    const listing = (try hosts.fetchCatalog(allocator, std.testing.io, world.fake.net(), .{ .entries = &.{} }, &testing.two_servers)).listing;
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
    const listing = (try hosts.fetchCatalog(allocator, std.testing.io, world.fake.net(), .{ .entries = &.{} }, &testing.two_servers)).listing;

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
    const listing = (try hosts.fetchCatalog(allocator, std.testing.io, world.fake.net(), .{ .entries = &.{} }, &testing.two_servers)).listing;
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

test "the Kaysanrooms commit list leaves out commits ZZZPSTools can't install" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.create(allocator);
    defer world.tmp.cleanup();
    try testing.addKaysanrooms(allocator, &world.fake);

    var shown: Shown = .{};
    try shown.readNext(world.context(), .kaysanrooms, "kaysanroomswithparse");
    try std.testing.expectEqual(@as(usize, 3), shown.found.items.len);
    try std.testing.expectEqualStrings(testing.kaysan_commit, shown.found.items[0].id);
    try std.testing.expectEqualStrings(testing.kaysan_old_352_commit, shown.found.items[1].id);
    try std.testing.expectEqualStrings(testing.kaysan_351_commit, shown.found.items[2].id);
    for (shown.lines.items) |each| {
        try std.testing.expect(std.mem.indexOf(u8, each, testing.kaysan_real_351_commit[0..12]) == null);
        try std.testing.expect(std.mem.indexOf(u8, each, testing.kaysan_no_logger_commit[0..12]) == null);
    }
    const asked = try shown.choices(allocator);
    try std.testing.expectEqual(@as(usize, 4), asked.len);
    try std.testing.expectEqualStrings(type_id, asked[3]);
    // What was read is kept: the two refusals are known without another read.
    try std.testing.expectEqual(@as(?commits.Verdict, .no), commits.knownInstallable(&world.cache, .kaysanrooms, testing.kaysan_real_351_commit));
    try std.testing.expectEqual(@as(?commits.Verdict, .no), commits.knownInstallable(&world.cache, .kaysanrooms, testing.kaysan_no_logger_commit));
}

test "when no listed commit can be installed, the list says so" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.create(allocator);
    defer world.tmp.cleanup();
    _ = try kaysanBranch(allocator, world, &.{ .no_logger, .real_351 });

    var shown: Shown = .{};
    try shown.readNext(world.context(), .kaysanrooms, "kaysanroomswithparse");
    try std.testing.expectEqual(@as(usize, 0), shown.lines.items.len);
    try std.testing.expect(world.recorder.saw("info: No older commit of Kaysanrooms on branch kaysanroomswithparse can be installed by ZZZPSTools, so none is listed.\n"));
}

/// `kaysanroomswithparse` as commits of `kinds` (newest first), and no `main`.
fn kaysanBranch(allocator: std.mem.Allocator, world: *World, kinds: []const testing.KaysanKind) !testing.KaysanIds {
    const steps = try allocator.alloc(testing.KaysanStep, kinds.len);
    for (kinds, steps) |kind, *step| step.* = .{ .kind = kind };
    return testing.addKaysanHistory(allocator, &world.fake, steps, &.{});
}

test "the note after the commits read says whether rows are listed above it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("None of the next 6 commits of Kaysanrooms can be installed by ZZZPSTools.", try noneText(a, false, 6, "Kaysanrooms"));
    try std.testing.expectEqualStrings("The next 6 commits of Kaysanrooms after these can't be installed by ZZZPSTools, so they aren't listed.", try noneText(a, true, 6, "Kaysanrooms"));
}

test "a list with no installable commit reads 6 refused commits at a time, then offers more" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.create(allocator);
    defer world.tmp.cleanup();
    // Six full pages: five of commits with no files at all, then one that holds an installable commit.
    var kinds: [6 * commits.page_size]testing.KaysanKind = @splat(.no_files);
    kinds[5 * commits.page_size + 2] = .installable_352;
    const ids = try kaysanBranch(allocator, world, &kinds);
    var shown: Shown = .{};
    try shown.readNext(world.context(), .kaysanrooms, "kaysanroomswithparse");
    try std.testing.expectEqual(@as(usize, 0), shown.lines.items.len);
    try std.testing.expectEqual(@as(usize, 0), shown.pages);
    try std.testing.expectEqual(@as(usize, 6), shown.within);
    try std.testing.expect(shown.older);
    try std.testing.expect(world.recorder.saw("info: None of the next 6 commits of Kaysanrooms can be installed by ZZZPSTools.\n"));
    try std.testing.expect(!world.recorder.saw("can't be installed by ZZZPSTools, so none is listed"));

    // Each press goes on where the last stopped; what was refused is known without another read.
    var presses: usize = 1;
    while (shown.lines.items.len == 0 and presses < 40) : (presses += 1) try shown.readNext(world.context(), .kaysanrooms, "kaysanroomswithparse");
    try std.testing.expectEqual(@as(usize, 1), shown.lines.items.len);
    try std.testing.expectEqualStrings(ids.with_parse[5 * commits.page_size + 2], shown.found.items[0].id);
    try std.testing.expectEqual(@as(usize, 18), presses);
}

test "each press of Show older commits goes on where the last one stopped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.create(allocator);
    defer world.tmp.cleanup();
    // 15 commits with no files, then an installable one: a press reads 6, 6 more, then the last 3 and the installable one.
    var kinds: [commits.page_size]testing.KaysanKind = @splat(.no_files);
    kinds[15] = .installable_352;
    _ = try kaysanBranch(allocator, world, &kinds);
    var shown: Shown = .{};
    for (0..2) |_| try shown.readNext(world.context(), .kaysanrooms, "kaysanroomswithparse");
    try std.testing.expectEqual(@as(usize, 0), shown.lines.items.len);
    try shown.readNext(world.context(), .kaysanrooms, "kaysanroomswithparse");
    try std.testing.expectEqual(@as(usize, 1), shown.lines.items.len);
    try std.testing.expectEqual(@as(usize, 1), shown.pages);
}

test "a commit with a blank answer stays listed, and a list with no copy and gitlab.com refusing says why" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    // The standard history with its fourth commit's build.zig blank.
    var steps = testing.kaysan_with_parse_steps;
    steps[3].kind = .blank_build;

    // A blank answer tells nothing: the fourth commit stays listed (with "?").
    const blank = try World.create(allocator);
    defer blank.tmp.cleanup();
    const ids = try testing.addKaysanHistory(allocator, &blank.fake, &steps, &testing.kaysan_main_steps);
    var shown: Shown = .{};
    try shown.readNext(blank.context(), .kaysanrooms, "kaysanroomswithparse");
    try std.testing.expectEqual(@as(usize, 4), shown.found.items.len);
    try std.testing.expectEqualStrings(ids.with_parse[3], shown.found.items[3].id);

    // With no copy and gitlab.com refusing, the list says why with gitlab.com's words, after one ls-refs.
    const failing = try World.create(allocator);
    defer failing.tmp.cleanup();
    try testing.addKaysanrooms(allocator, &failing.fake);
    try failing.fake.failWith("https://gitlab.com/", .{ .status = 429 }, std.math.maxInt(usize));
    var stopped: Shown = .{};
    try std.testing.expectError(error.Reported, stopped.readNext(failing.context(), .kaysanrooms, "kaysanroomswithparse"));
    try std.testing.expectEqual(@as(usize, 0), stopped.found.items.len);
    try std.testing.expect(failing.recorder.saw("failure: Can't download the list of commits for Kaysanrooms, branch kaysanroomswithparse.\n"));
    try std.testing.expect(failing.recorder.saw("gitlab.com is limiting downloads from this connection."));
    try std.testing.expectEqual(@as(usize, 1), failing.fake.ref_lists);
    try std.testing.expectEqual(@as(usize, 0), failing.fake.pack_fetches);
}

test "a typed short Kaysanrooms id is looked up in the copy, and a 3.5.1 one is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.create(allocator);
    defer world.tmp.cleanup();
    try testing.addKaysanrooms(allocator, &world.fake);
    world.fake.record_urls = true;
    const ctx = world.context();
    const listing = (try hosts.fetchCatalog(allocator, std.testing.io, world.fake.net(), .{ .entries = &.{} }, &.{.kaysanrooms})).listing;

    try std.testing.expect(try typed(ctx, listing, .kaysanrooms, "kaysanroomswithparse", testing.kaysan_real_351_commit[0..7]) == null);
    try std.testing.expect(world.recorder.saw("failure: Kaysanrooms commit " ++ testing.kaysan_real_351_commit[0..12] ++ " can't be installed by ZZZPSTools: it doesn't have the files ZZZPSTools installs Kaysanrooms from.\n"));
    try std.testing.expect(try typed(ctx, listing, .kaysanrooms, "kaysanroomswithparse", "0000000") == null);
    try std.testing.expect(world.recorder.saw("failure: No commit 0000000 in Kaysanrooms."));
    try std.testing.expectEqual(@as(usize, 0), world.fake.repo_fetches);
    for (world.fake.urls.items) |url| try std.testing.expect(std.mem.indexOf(u8, url, "gitlab.com") == null);
    // A typed installable one becomes an entry.
    try std.testing.expectEqualStrings(testing.kaysan_old_352_commit, (try typed(ctx, listing, .kaysanrooms, "kaysanroomswithparse", testing.kaysan_old_352_commit[0..9])).?.server.commit);
}

test "the Kaysanrooms list says once that the newest commits may be missing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.create(allocator);
    defer world.tmp.cleanup();
    // 20 installable commits: a press reads 12 verdicts at most, so the second press reads the rest.
    _ = try kaysanBranch(allocator, world, &@as([commits.page_size]testing.KaysanKind, @splat(.installable_352)));
    // The copy is made; a new command finds gitlab.com refusing.
    _ = try hosts.copyOf(allocator, std.testing.io, world.fake.net(), hosts.kaysanrooms);
    world.fake.copies = try testing.copiesAt(allocator, try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &world.tmp.sub_path }));
    try world.fake.failWith("https://gitlab.com/", .{ .status = 429 }, std.math.maxInt(usize));
    var shown: Shown = .{};
    try shown.readNext(world.context(), .kaysanrooms, "kaysanroomswithparse");
    try shown.readNext(world.context(), .kaysanrooms, "kaysanroomswithparse");
    try std.testing.expectEqual(@as(usize, commits.page_size), shown.lines.items.len);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, world.recorder.log.written(), "warning: Can't reach gitlab.com to update ZZZPSTools' copy of Kaysanrooms, so its newest commits may be missing.\n"));
    try std.testing.expect(world.recorder.saw("warning: gitlab.com is limiting downloads from this connection."));
    try std.testing.expect(!world.recorder.saw("Can't download the list of commits"));
}
