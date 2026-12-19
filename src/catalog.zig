//! Which server and patch versions can be installed, worked out from what the source repos contain.

const std = @import("std");
const zon = @import("zon.zig");
const sourcetable = @import("sourcetable.zig");

pub const Source = sourcetable.Source;

/// The servers Setup offers, in the order it asks. Upstream remielle is off for now, until its
/// new zinni branch is supported (the owner, 2026-12-11): adding `.remielle` here turns it back on.
/// The window's preview keeps its own copy, `offeredServers` in src/gui/page/preview.js, which a
/// test in gui/commands.zig holds to this list.
/// An install already on Upstream keeps working; only Setup leaves it out, and the version check
/// reads a server only when it's offered or installed (`hosts.toRead`).
pub const offered = [_]Source{ .battlestats, .kaysanrooms, .kaysanrooms_no_voices };

pub const Part = struct {
    branch: []const u8,
    commit: []const u8,
    /// The Zig version its `build.zig.zon` asks for.
    zig: []const u8,
};

/// One installable version: a server branch and the patch branch for the same client version.
pub const Entry = struct {
    source: Source,
    client_version: []const u8,
    server: Part,
    patch: Part,
    /// The game program the patch starts, e.g. `ZenlessZoneZeroBeta.exe`.
    exe_name: []const u8,
};

/// What a server branch supports, read from its files.
pub const ServerBranch = struct {
    name: []const u8,
    commit: []const u8,
    zig: []const u8,
    versions: []const []const u8,
};

/// A used server branch's newest commit, with or without a patch for its game version.
pub const Head = struct { source: Source, branch: []const u8, commit: []const u8, zig: []const u8, versions: []const []const u8 };

/// The version list: installable entries, and every used server branch's head.
pub const Listing = struct { entries: []const Entry, heads: []const Head = &.{} };

/// What a patch branch supports, read from its files.
pub const PatchBranch = struct {
    name: []const u8,
    commit: []const u8,
    /// Unix seconds; the newer of two patches for one version wins.
    commit_time: i64,
    zig: []const u8,
    version: []const u8,
    exe_name: []const u8,
};

pub fn label(entry: Entry) []const u8 {
    if (std.mem.eql(u8, entry.server.branch, "prod")) return "Live (prod): emulates the current live version of ZZZ";
    if (std.mem.startsWith(u8, entry.client_version, "CNBeta")) return "CN Beta";
    return "";
}

/// The server branches offered: `0.1.x`, `0.1.x-<anything>` and `prod`.
pub fn serverBranchUsed(name: []const u8) bool {
    return sourcetable.Branches.used(.remielle, name);
}

/// A development build of Zig (e.g. `0.17.0-dev.2320+1e770dbef`) can't be downloaded by version.
pub fn isDevelopmentZig(version: []const u8) bool {
    return std.mem.indexOf(u8, version, "-dev") != null;
}

/// Every `.@"<version>"` under `.versions` in a server's `dpsv/config.zon`.
pub fn configVersions(allocator: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var doc = try zon.Document.parse(allocator, text);
    defer doc.deinit(allocator);
    const versions = doc.field(.root, "versions") orelse return error.InvalidZon;
    return doc.fieldNames(allocator, versions);
}

/// `minimum_zig_version` from a `build.zig.zon`.
pub fn minimumZig(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    var doc = try zon.Document.parse(allocator, text);
    defer doc.deinit(allocator);
    const value = doc.field(.root, "minimum_zig_version") orelse return error.InvalidZon;
    return allocator.dupe(u8, doc.string(value) orelse return error.InvalidZon);
}

/// The version in thaumiel's README line ``Currently supported client version: `<version>` ``.
pub fn readmeVersion(text: []const u8) ?[]const u8 {
    const marker = "Currently supported client version:";
    const at = std.mem.indexOf(u8, text, marker) orelse return null;
    const rest = text[at + marker.len ..];
    const line = rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len];
    const open = std.mem.indexOfScalar(u8, line, '`') orelse return null;
    const close = std.mem.indexOfScalarPos(u8, line, open + 1, '`') orelse return null;
    const version = std.mem.trim(u8, line[open + 1 .. close], " ");
    return if (version.len == 0) null else version;
}

/// `exe_name` from thaumiel's `src/launcher.zig`, if it's a plain `.exe` name.
pub fn exeName(text: []const u8) ?[]const u8 {
    const marker = "const exe_name = \"";
    const at = std.mem.indexOf(u8, text, marker) orelse return null;
    const rest = text[at + marker.len ..];
    const name = rest[0 .. std.mem.indexOfScalar(u8, rest, '"') orelse return null];
    if (!std.ascii.endsWithIgnoreCase(name, ".exe") or name.len == ".exe".len) return null;
    if (std.mem.indexOfAny(u8, name, "/\\:") != null) return null;
    return name;
}

/// Pairs server and patch branches by exact client version, newest version first.
/// When two patches claim one version the newer commit wins; a version with no patch
/// isn't offered, and neither is anything that needs a development build of Zig.
pub fn pair(allocator: std.mem.Allocator, source: Source, servers: []const ServerBranch, patches: []const PatchBranch) ![]Entry {
    var entries: std.ArrayList(Entry) = .empty;
    for (servers) |server| {
        if (isDevelopmentZig(server.zig)) continue;
        for (server.versions) |version| {
            var best: ?PatchBranch = null;
            for (patches) |patch| {
                if (isDevelopmentZig(patch.zig) or !std.mem.eql(u8, patch.version, version)) continue;
                if (best == null or patch.commit_time > best.?.commit_time) best = patch;
            }
            const patch = best orelse continue;
            try entries.append(allocator, .{
                .source = source,
                .client_version = version,
                .server = .{ .branch = server.name, .commit = server.commit, .zig = server.zig },
                .patch = .{ .branch = patch.name, .commit = patch.commit, .zig = patch.zig },
                .exe_name = patch.exe_name,
            });
        }
    }
    std.mem.sort(Entry, entries.items, {}, newerFirst);
    return entries.toOwnedSlice(allocator);
}

/// Pairs each server branch with the patch branch of the same name at the same commit (one repo
/// holds both), one entry per version, newest version first. Nothing that needs a development
/// build of Zig is offered. The patch's `version` isn't used: the server's config names them.
pub fn pairOwn(allocator: std.mem.Allocator, source: Source, servers: []const ServerBranch, patches: []const PatchBranch) ![]Entry {
    var entries: std.ArrayList(Entry) = .empty;
    for (servers) |server| {
        if (isDevelopmentZig(server.zig)) continue;
        const patch = for (patches) |patch| {
            if (std.mem.eql(u8, patch.name, server.name) and std.mem.eql(u8, patch.commit, server.commit)) break patch;
        } else continue;
        if (isDevelopmentZig(patch.zig)) continue;
        for (server.versions) |version| try entries.append(allocator, .{
            .source = source,
            .client_version = version,
            .server = .{ .branch = server.name, .commit = server.commit, .zig = server.zig },
            .patch = .{ .branch = patch.name, .commit = patch.commit, .zig = patch.zig },
            .exe_name = patch.exe_name,
        });
    }
    std.mem.sort(Entry, entries.items, {}, newerFirst);
    return entries.toOwnedSlice(allocator);
}

/// The config a server's `build.zig` uses when none is given: the text after `orelse "` that
/// follows `"dispatch-config"`, relative to the server's folder. Null when there's none, or it's
/// absolute, climbs out with `..`, uses `\`, or isn't a `.zon` file.
pub fn defaultConfig(build_zig: []const u8) ?[]const u8 {
    const option = "\"dispatch-config\"";
    const at = std.mem.indexOf(u8, build_zig, option) orelse return null;
    const marker = "orelse \"";
    const start = (std.mem.indexOfPos(u8, build_zig, at + option.len, marker) orelse return null) + marker.len;
    const end = std.mem.indexOfScalarPos(u8, build_zig, start, '"') orelse return null;
    const path = build_zig[start..end];
    if (path.len <= ".zon".len or !std.mem.endsWith(u8, path, ".zon")) return null;
    if (path[0] == '/' or std.mem.indexOfAny(u8, path, "\\:\n") != null) return null;
    if (std.mem.indexOf(u8, path, "..") != null) return null;
    return path;
}

fn newerFirst(_: void, a: Entry, b: Entry) bool {
    return compareVersions(a.client_version, b.client_version) == .gt;
}

/// The same version as `active` from the list, when its server or patch has newer commits.
pub fn newerCommits(entries: []const Entry, active: Entry) ?Entry {
    for (entries) |entry| {
        if (entry.source != active.source or !std.mem.eql(u8, entry.client_version, active.client_version)) continue;
        if (!std.mem.eql(u8, entry.server.branch, active.server.branch)) continue;
        if (std.mem.eql(u8, entry.server.commit, active.server.commit) and std.mem.eql(u8, entry.patch.commit, active.patch.commit)) return null;
        return entry;
    }
    return null;
}

/// The newest version of the same source and client (e.g. CN Beta) that's newer than `active`.
pub fn newerClient(entries: []const Entry, active: Entry) ?Entry {
    const prefix = active.client_version[0 .. active.client_version.len - numberPart(active.client_version).len];
    for (entries) |entry| {
        if (entry.source != active.source or !std.mem.startsWith(u8, entry.client_version, prefix)) continue;
        if (numberPart(entry.client_version).len != entry.client_version.len - prefix.len) continue;
        if (compareVersions(entry.client_version, active.client_version) == .gt) return entry;
    }
    return null;
}

/// The newest of `versions` by number (`compareVersions`); null when empty.
pub fn newestVersion(versions: []const []const u8) ?[]const u8 {
    var newest: ?[]const u8 = null;
    for (versions) |version| {
        if (newest == null or compareVersions(version, newest.?) == .gt) newest = version;
    }
    return newest;
}

pub fn headOf(heads: []const Head, source: Source, branch: []const u8) ?Head {
    for (heads) |head| {
        if (head.source == source and std.mem.eql(u8, head.branch, branch)) return head;
    }
    return null;
}

/// Whether `entry`'s server commit is its branch's head. True when that head isn't known.
pub fn isNewest(heads: []const Head, entry: Entry) bool {
    const head = headOf(heads, entry.source, entry.server.branch) orelse return true;
    return std.mem.eql(u8, head.commit, entry.server.commit);
}

/// The part from the first digit on: `3.3.4` for `CNBetaWin3.3.4`.
pub fn numberPart(version: []const u8) []const u8 {
    const start = std.mem.indexOfAny(u8, version, "0123456789") orelse return "";
    return version[start..];
}

/// Compares the number parts dot by dot, so 3.2.12 is newer than 3.2.9.
pub fn compareVersions(a: []const u8, b: []const u8) std.math.Order {
    var left = std.mem.splitScalar(u8, numberPart(a), '.');
    var right = std.mem.splitScalar(u8, numberPart(b), '.');
    while (true) {
        const l = left.next();
        const r = right.next();
        if (l == null and r == null) return .eq;
        const lv = if (l) |text| std.fmt.parseInt(u32, text, 10) catch 0 else 0;
        const rv = if (r) |text| std.fmt.parseInt(u32, text, 10) catch 0 else 0;
        if (lv != rv) return std.math.order(lv, rv);
    }
}

/// Unix seconds from an ISO 8601 time such as `2026-09-28T22:15:17+03:00` or `...Z`.
pub fn parseTimestamp(text: []const u8) ?i64 {
    if (text.len < 20 or text[4] != '-' or text[7] != '-' or text[10] != 'T' or text[13] != ':' or text[16] != ':') return null;
    const year = digits(text[0..4]) orelse return null;
    const month = digits(text[5..7]) orelse return null;
    const day = digits(text[8..10]) orelse return null;
    const hour = digits(text[11..13]) orelse return null;
    const minute = digits(text[14..16]) orelse return null;
    const second = digits(text[17..19]) orelse return null;
    var zone = text[19..];
    if (zone.len != 0 and zone[0] == '.') {
        zone = zone[1..];
        while (zone.len != 0 and std.ascii.isDigit(zone[0])) zone = zone[1..];
    }
    const offset: i64 = if (zone.len == 1 and zone[0] == 'Z') 0 else blk: {
        if (zone.len != 6 or (zone[0] != '+' and zone[0] != '-') or zone[3] != ':') return null;
        const minutes = (digits(zone[1..3]) orelse return null) * 60 + (digits(zone[4..6]) orelse return null);
        break :blk if (zone[0] == '+') minutes * 60 else -minutes * 60;
    };
    return daysFromCivil(year, month, day) * std.time.s_per_day + hour * 3600 + minute * 60 + second - offset;
}

fn digits(text: []const u8) ?i64 {
    for (text) |char| if (!std.ascii.isDigit(char)) return null;
    return std.fmt.parseInt(i64, text, 10) catch null;
}

/// Days since 1970-01-01 (Howard Hinnant's algorithm).
fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const year_of_era = y - era * 400;
    const day_of_year = @divFloor(153 * @mod(month + 9, 12) + 2, 5) + day - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100) + day_of_year;
    return era * 146097 + day_of_era - 719468;
}

/// The start of `remielle/remielle` branch 0.1.x's real `dpsv/config.zon` (secret key shortened).
pub const sample_config =
    \\.{
    \\    // TCP listen address.
    \\    .listen_address = "127.0.0.1:12401",
    \\    .servers = .{
    \\        .remielle = .{
    \\            .title = "Remielle",
    \\            .gateway = .{ .ip = "127.0.0.1", .port = 20501 },
    \\            .client_secret_key = "RWMyYhAAAAAyrecUiE4x",
    \\        },
    \\    },
    \\    .versions = .{
    \\        .@"CNBetaWin3.3.4" = .{
    \\            .servers = .{"remielle"},
    \\            .cdn_conf = .{
    \\                .design_data = .{
    \\                    .data_revision = "19293654",
    \\                    .md5_files =
    \\                    \\[{"fileName":"data_version","fileSize":6383,"fileMD5":"6522503498647454947"}]
    \\                    ,
    \\                },
    \\            },
    \\        },
    \\    },
    \\}
;

test "client versions come from the versions table of config.zon" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const versions = try configVersions(allocator, sample_config);
    try std.testing.expectEqual(@as(usize, 1), versions.len);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", versions[0]);
    try std.testing.expectError(error.InvalidZon, configVersions(allocator, ".{ .listen_address = \"x\" }"));
}

test "the Zig version comes from build.zig.zon" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try std.testing.expectEqualStrings("0.16.0", try minimumZig(allocator,
        \\.{
        \\    .name = .remielle,
        \\    .version = "0.1.1",
        \\    .minimum_zig_version = "0.16.0",
        \\    .paths = .{""},
        \\    .fingerprint = 0xcb34a77719cd1337,
        \\}
    ));
    try std.testing.expect(isDevelopmentZig(try minimumZig(allocator, ".{ .minimum_zig_version = \"0.17.0-dev.2320+1e770dbef\" }")));
    try std.testing.expect(!isDevelopmentZig("0.16.0"));
}

test "the patch's version and game program come from its README and launcher" {
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", readmeVersion(
        "# thaumiel\n\n#### Currently supported client version: `CNBetaWin3.3.4`, it can be found in our [discord server](https://discord.xeondev.com/)\n",
    ).?);
    try std.testing.expectEqualStrings("CNBetaWin3.2.12", readmeVersion("#### Currently supported client version: `CNBetaWin3.2.12`\n").?);
    try std.testing.expect(readmeVersion("no version here") == null);
    try std.testing.expect(readmeVersion("Currently supported client version:\n`CNBetaWin3.3.4`") == null);

    try std.testing.expectEqualStrings("ZenlessZoneZeroBeta.exe", exeName(
        "const std = @import(\"std\");\nconst exe_name = \"ZenlessZoneZeroBeta.exe\";\nconst dll_name: [:0]const u8 = \"thaumiel.dll\";\n",
    ).?);
    try std.testing.expectEqualStrings("ZenlessZoneZero.exe", exeName("const exe_name = \"ZenlessZoneZero.exe\";").?);
    try std.testing.expect(exeName("const exe_name = \"..\\\\evil.exe\";") == null);
    try std.testing.expect(exeName("const exe_name = \"notes.txt\";") == null);
}

test "Setup offers Battle-stats and both Kaysanrooms entries" {
    try std.testing.expectEqualSlices(Source, &.{ .battlestats, .kaysanrooms, .kaysanrooms_no_voices }, &offered);
    try std.testing.expectEqualStrings("Battle-stats", Source.battlestats.name());
    try std.testing.expectEqualStrings("Upstream remielle", Source.remielle.name());
}

test "only 0.1.x, 0.1.x-* and prod server branches are used" {
    try std.testing.expect(serverBranchUsed("0.1.x"));
    try std.testing.expect(serverBranchUsed("0.1.x-3.2.12"));
    try std.testing.expect(serverBranchUsed("prod"));
    try std.testing.expect(!serverBranchUsed("master"));
    try std.testing.expect(!serverBranchUsed("main"));
    try std.testing.expect(!serverBranchUsed("0.1.xx"));
}

test "servers and patches pair by exact version, newest first, newer patch winning" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const servers = [_]ServerBranch{
        .{ .name = "0.1.x-3.2.12", .commit = "s2", .zig = "0.16.0", .versions = &.{"CNBetaWin3.2.12"} },
        .{ .name = "0.1.x", .commit = "s1", .zig = "0.16.0", .versions = &.{"CNBetaWin3.3.4"} },
        .{ .name = "prod", .commit = "s3", .zig = "0.16.0", .versions = &.{"OSPRODWin3.2.0"} },
        .{ .name = "0.1.x-3.1.12", .commit = "s4", .zig = "0.16.0", .versions = &.{"CNBetaWin3.1.12"} },
        .{ .name = "0.1.x-next", .commit = "s5", .zig = "0.17.0-dev.1+abc", .versions = &.{"CNBetaWin3.4.0"} },
    };
    const patches = [_]PatchBranch{
        .{ .name = "master", .commit = "p1", .commit_time = 200, .zig = "0.16.0", .version = "CNBetaWin3.3.4", .exe_name = "ZenlessZoneZeroBeta.exe" },
        .{ .name = "old-master", .commit = "p0", .commit_time = 100, .zig = "0.16.0", .version = "CNBetaWin3.3.4", .exe_name = "ZenlessZoneZeroBeta.exe" },
        .{ .name = "3.2.12", .commit = "p2", .commit_time = 50, .zig = "0.16.0", .version = "CNBetaWin3.2.12", .exe_name = "ZenlessZoneZeroBeta.exe" },
        .{ .name = "prod", .commit = "p3", .commit_time = 60, .zig = "0.16.0", .version = "OSPRODWin3.2.0", .exe_name = "ZenlessZoneZero.exe" },
        .{ .name = "next", .commit = "p5", .commit_time = 70, .zig = "0.16.0", .version = "CNBetaWin3.4.0", .exe_name = "ZenlessZoneZeroBeta.exe" },
    };
    const entries = try pair(allocator, .remielle, &servers, &patches);
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", entries[0].client_version);
    try std.testing.expectEqualStrings("p1", entries[0].patch.commit);
    try std.testing.expectEqualStrings("CNBetaWin3.2.12", entries[1].client_version);
    try std.testing.expectEqualStrings("OSPRODWin3.2.0", entries[2].client_version);
    try std.testing.expectEqualStrings("ZenlessZoneZero.exe", entries[2].exe_name);
    try std.testing.expectEqualStrings("Live (prod): emulates the current live version of ZZZ", label(entries[2]));
    try std.testing.expectEqualStrings("CN Beta", label(entries[0]));
}

test "updates are newer commits for the same version, or a newer client of the same kind" {
    const active: Entry = .{
        .source = .remielle,
        .client_version = "CNBetaWin3.2.12",
        .server = .{ .branch = "0.1.x-3.2.12", .commit = "s1", .zig = "0.16.0" },
        .patch = .{ .branch = "3.2.12", .commit = "p1", .zig = "0.16.0" },
        .exe_name = "ZenlessZoneZeroBeta.exe",
    };
    var same = active;
    var newer_commit = active;
    newer_commit.patch.commit = "p2";
    var newer_client = active;
    newer_client.client_version = "CNBetaWin3.3.4";
    newer_client.server.branch = "0.1.x";
    var other_client = active;
    other_client.client_version = "OSPRODWin3.9.0";
    other_client.server.branch = "prod";
    var other_source = newer_client;
    other_source.source = .battlestats;

    try std.testing.expect(newerCommits(&.{same}, active) == null);
    try std.testing.expectEqualStrings("p2", newerCommits(&.{ other_client, newer_commit }, active).?.patch.commit);
    try std.testing.expect(newerClient(&.{ other_client, other_source, same }, active) == null);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", newerClient(&.{ other_client, newer_client, same }, active).?.client_version);
    same.client_version = "CNBetaWin3.1.12";
    try std.testing.expect(newerClient(&.{same}, active) == null);
}

test "versions order by their numbers, and commit times parse with time zones" {
    try std.testing.expectEqual(std.math.Order.gt, compareVersions("CNBetaWin3.2.12", "CNBetaWin3.2.9"));
    try std.testing.expectEqual(std.math.Order.gt, compareVersions("CNBetaWin3.3.4", "OSPRODWin3.2.0"));
    try std.testing.expectEqual(std.math.Order.eq, compareVersions("CNBetaWin3.3.4", "3.3.4"));
    try std.testing.expectEqualStrings("3.3.4", numberPart("CNBetaWin3.3.4"));
    try std.testing.expectEqual(@as(?i64, 0), parseTimestamp("1970-01-01T00:00:00Z"));
    try std.testing.expectEqual(@as(?i64, 1790622917), parseTimestamp("2026-09-28T22:15:17+03:00"));
    try std.testing.expectEqual(@as(?i64, 1788210742), parseTimestamp("2026-08-31T23:12:22.123+02:00"));
    try std.testing.expect(parseTimestamp("yesterday") == null);
}

test "a branch's head tells whether a build is the newest" {
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", newestVersion(&.{ "CNBetaWin3.3.3", "CNBetaWin3.3.4" }).?);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", newestVersion(&.{ "CNBetaWin3.3.4", "CNBetaWin3.3.3" }).?);
    try std.testing.expect(newestVersion(&.{}) == null);

    const heads: []const Head = &.{.{ .source = .battlestats, .branch = "0.1.x", .commit = "c1", .zig = "0.16.0", .versions = &.{"CNBetaWin3.3.4"} }};
    try std.testing.expectEqualStrings("c1", headOf(heads, .battlestats, "0.1.x").?.commit);
    try std.testing.expect(headOf(heads, .remielle, "0.1.x") == null);
    try std.testing.expect(headOf(heads, .battlestats, "prod") == null);

    var entry: Entry = .{
        .source = .battlestats,
        .client_version = "CNBetaWin3.3.4",
        .server = .{ .branch = "0.1.x", .commit = "c1", .zig = "0.16.0" },
        .patch = .{ .branch = "master", .commit = "p1", .zig = "0.16.0" },
        .exe_name = "ZenlessZoneZeroBeta.exe",
    };
    try std.testing.expect(isNewest(heads, entry));
    entry.server.commit = "c0";
    try std.testing.expect(!isNewest(heads, entry));
    entry.source = .remielle;
    try std.testing.expect(isNewest(heads, entry));
    entry.server.commit = "c1";
    try std.testing.expect(isNewest(&.{}, entry));
}

test "Kaysanrooms names its config in build.zig" {
    const text =
        \\    const dispatch_config = b.option(
        \\        []const u8,
        \\        "dispatch-config",
        \\        "Use a dispatch configuration relative to the server source directory",
        \\    ) orelse "dpsv/config.352.zon";
    ;
    try std.testing.expectEqualStrings("dpsv/config.352.zon", defaultConfig(text).?);
    try std.testing.expect(defaultConfig("const x = 1;") == null);
    try std.testing.expect(defaultConfig("\"dispatch-config\", \"\") orelse \"../config.zon\";") == null);
    try std.testing.expect(defaultConfig("\"dispatch-config\", \"\") orelse \"dpsv/config.352.json\";") == null);
    try std.testing.expect(defaultConfig("\"dispatch-config\", \"\") orelse \"dpsv\\\\config.352.zon\";") == null);
    try std.testing.expect(defaultConfig("\"dispatch-config\", \"\") orelse \"/dpsv/config.352.zon\";") == null);
    try std.testing.expect(defaultConfig("\"dispatch-config\", \"\") orelse \"C:/dpsv/config.352.zon\";") == null);
}

test "a server and its patch at the same commit pair by branch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const servers = [_]ServerBranch{
        .{ .name = "kaysanroomswithparse", .commit = "k1", .zig = "0.16.0", .versions = &.{"CNBetaWin3.5.2"} },
        .{ .name = "next", .commit = "k2", .zig = "0.17.0-dev.1+abc", .versions = &.{"CNBetaWin3.6.0"} },
    };
    const patches = [_]PatchBranch{
        .{ .name = "kaysanroomswithparse", .commit = "k1", .commit_time = 0, .zig = "0.16.0", .version = "", .exe_name = "ZenlessZoneZeroBeta.exe" },
        .{ .name = "next", .commit = "k2", .commit_time = 0, .zig = "0.16.0", .version = "", .exe_name = "ZenlessZoneZeroBeta.exe" },
        // Another branch's commit is never this server's patch.
        .{ .name = "other", .commit = "k1", .commit_time = 0, .zig = "0.16.0", .version = "", .exe_name = "Other.exe" },
    };
    const entries = try pairOwn(allocator, .kaysanrooms, &servers, &patches);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqual(Source.kaysanrooms, entries[0].source);
    try std.testing.expectEqualStrings("CNBetaWin3.5.2", entries[0].client_version);
    try std.testing.expectEqualStrings("k1", entries[0].server.commit);
    try std.testing.expectEqualStrings(entries[0].server.commit, entries[0].patch.commit);
    try std.testing.expectEqualStrings("kaysanroomswithparse", entries[0].patch.branch);
    try std.testing.expectEqualStrings("0.16.0", entries[0].patch.zig);
    try std.testing.expectEqualStrings("ZenlessZoneZeroBeta.exe", entries[0].exe_name);

    // A patch at another commit of the same branch isn't paired.
    const moved = [_]PatchBranch{.{ .name = "kaysanroomswithparse", .commit = "k9", .commit_time = 0, .zig = "0.16.0", .version = "", .exe_name = "ZenlessZoneZeroBeta.exe" }};
    try std.testing.expectEqual(@as(usize, 0), (try pairOwn(allocator, .kaysanrooms, servers[0..1], &moved)).len);
}
