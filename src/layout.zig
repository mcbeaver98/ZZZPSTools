//! Where everything lives: folders next to ZZZPSTools.exe (spec section 4.3).

const std = @import("std");
const catalog = @import("catalog.zig");
const hosts = @import("hosts.zig");
const sourcetable = @import("sourcetable.zig");

/// Longest ZZZPSTools folder path allowed. Builds create paths up to about 115 characters
/// inside it, and Windows can't start a program whose path is over 260 characters.
pub const max_root_length = 120;

pub const Layout = struct {
    /// The folder holding ZZZPSTools.exe, as an absolute path.
    root: []const u8,

    pub fn path(self: Layout, allocator: std.mem.Allocator, parts: []const []const u8) ![]u8 {
        var all: std.ArrayList([]const u8) = .empty;
        defer all.deinit(allocator);
        try all.append(allocator, self.root);
        try all.appendSlice(allocator, parts);
        return std.fs.path.join(allocator, all.items);
    }

    /// Where `selection`'s server writes its battle files: `<root>\data\<battle_folder>`
    /// (`data\logs` for Battle-stats and Upstream, `data\battlestats` for Kaysanrooms).
    pub fn battleRoot(self: Layout, allocator: std.mem.Allocator, selection: catalog.Entry) ![]u8 {
        return self.path(allocator, &.{ "data", sourcetable.of(selection.source).battle_folder });
    }

    /// `battleRoot` under the ZZZPSTools folder, for `Dir.openDir` on it.
    pub fn battleRelative(allocator: std.mem.Allocator, selection: catalog.Entry) ![]u8 {
        return std.fs.path.join(allocator, &.{ "data", sourcetable.of(selection.source).battle_folder });
    }

    pub fn zigFolder(self: Layout, allocator: std.mem.Allocator, version: []const u8) ![]u8 {
        const name = try std.fmt.allocPrint(allocator, "zig-{s}", .{version});
        defer allocator.free(name);
        return self.path(allocator, &.{ "toolchain", name });
    }

    pub fn zigExe(self: Layout, allocator: std.mem.Allocator, version: []const u8) ![]u8 {
        const name = try std.fmt.allocPrint(allocator, "zig-{s}", .{version});
        defer allocator.free(name);
        return self.path(allocator, &.{ "toolchain", name, "zig.exe" });
    }

    /// The folder of Node.js `version`, such as `v26.15.1`.
    pub fn nodeFolder(self: Layout, allocator: std.mem.Allocator, version: []const u8) ![]u8 {
        return self.path(allocator, &.{ "toolchain", "node", version });
    }

    /// Zig's shared build cache, kept inside the ZZZPSTools folder.
    pub fn zigCache(self: Layout, allocator: std.mem.Allocator) ![]u8 {
        return self.path(allocator, &.{ "toolchain", "zig-cache" });
    }

    /// The `sources/` folder of `selection`'s server, found by its commit (`foundSource`); when
    /// there's none, the one named with its branch, e.g. `sources/battlestats-0.1.x-99b9293b9595`.
    pub fn serverSource(self: Layout, allocator: std.mem.Allocator, io: std.Io, selection: catalog.Entry) ![]u8 {
        const name = hosts.serverRepo(selection.source).name;
        if (try self.foundSource(allocator, io, name, sourcetable.of(selection.source).server_folder, selection.server.branch, selection.server.commit)) |found| return found;
        const folder = try sourceFolder(allocator, name, selection.server.branch, selection.server.commit);
        defer allocator.free(folder);
        return self.path(allocator, &.{ "sources", folder });
    }

    /// The folder of `selection`'s server that holds its own files (`assets/filecfg`, `rmctl`,
    /// `gamesv`, `build.zig`): `serverSource` joined with the server's folder in its repo.
    pub fn serverCode(self: Layout, allocator: std.mem.Allocator, io: std.Io, selection: catalog.Entry) ![]u8 {
        const source = try self.serverSource(allocator, io, selection);
        const folder = sourcetable.of(selection.source).server_folder;
        if (folder.len == 0) return source;
        defer allocator.free(source);
        return std.fs.path.join(allocator, &.{ source, folder });
    }

    /// The `sources/` folder holding `name` at `commit`, whatever branch its name has, since a
    /// commit can move to another branch: one with `build.zig` and no `.git` (what's left of a
    /// checkout cut short), the one named with `branch` first. Null when there's none. `folder` is
    /// where the part's `build.zig` is inside the checkout ("" for its root).
    pub fn foundSource(self: Layout, allocator: std.mem.Allocator, io: std.Io, name: []const u8, folder: []const u8, branch: []const u8, commit: []const u8) !?[]u8 {
        const own = try sourceFolder(allocator, name, branch, commit);
        defer allocator.free(own);
        const sources_path = try self.path(allocator, &.{"sources"});
        defer allocator.free(sources_path);
        var sources = std.Io.Dir.cwd().openDir(io, sources_path, .{ .iterate = true }) catch return null;
        defer sources.close(io);
        if (usableSource(io, sources, own, folder)) return try self.path(allocator, &.{ "sources", own });
        var it = sources.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .directory or !isSourceFolder(entry.name, name, commit)) continue;
            if (usableSource(io, sources, entry.name, folder)) return try self.path(allocator, &.{ "sources", entry.name });
        }
        return null;
    }
};

/// `<name>-<branch>-<first 12 characters of the commit>`, e.g. `battlestats-0.1.x-99b9293b9595`.
/// Characters a folder name can't hold become `_`.
pub fn sourceFolder(allocator: std.mem.Allocator, name: []const u8, branch: []const u8, commit: []const u8) ![]u8 {
    return safeName(try std.fmt.allocPrint(allocator, "{s}-{s}-{s}", .{ name, branch, commit[0..@min(12, commit.len)] }));
}

/// Whether `folder` is what `sourceFolder` names `name` at `commit`, for some branch.
pub fn isSourceFolder(folder: []const u8, name: []const u8, commit: []const u8) bool {
    const short = commit[0..@min(12, commit.len)];
    // `<name>-`, a branch of at least one character, `-<short>`.
    if (folder.len < name.len + short.len + 3) return false;
    return std.mem.startsWith(u8, folder, name) and folder[name.len] == '-' and
        std.mem.endsWith(u8, folder, short) and folder[folder.len - short.len - 1] == '-';
}

/// Whether `sources/<folder>` can be used: it has `build.zig` (inside `build_folder`, "" for
/// the checkout's root) and no `.git`.
fn usableSource(io: std.Io, sources: std.Io.Dir, folder: []const u8, build_folder: []const u8) bool {
    var dir = sources.openDir(io, folder, .{}) catch return false;
    defer dir.close(io);
    var build_dir = if (build_folder.len == 0) dir else dir.openDir(io, build_folder, .{}) catch return false;
    defer if (build_folder.len != 0) build_dir.close(io);
    _ = build_dir.statFile(io, "build.zig", .{}) catch return false;
    var git = dir.openDir(io, ".git", .{}) catch return true;
    git.close(io);
    return false;
}

/// `<source>-<client version>-<server commit>-<patch commit>`, commits cut to 8 characters.
/// Characters a folder name can't hold become `_`.
pub fn buildFolder(allocator: std.mem.Allocator, selection: catalog.Entry) ![]u8 {
    const server = selection.server.commit[0..@min(8, selection.server.commit.len)];
    const patch = selection.patch.commit[0..@min(8, selection.patch.commit.len)];
    return safeName(try std.fmt.allocPrint(allocator, "{t}-{s}-{s}-{s}", .{ selection.source, selection.client_version, server, patch }));
}

/// Names built from what the source repos say are kept to one plain folder name.
fn safeName(folder: []u8) []u8 {
    for (folder) |*char| if (!std.ascii.isAlphanumeric(char.*) and char.* != '.' and char.* != '-' and char.* != '_') {
        char.* = '_';
    };
    return folder;
}

/// A path as typed or dragged into the console: spaces and the quotes Windows adds
/// around dragged paths are removed, and it's made absolute.
pub fn cleanPath(allocator: std.mem.Allocator, io: std.Io, raw: []const u8) ![]u8 {
    var path = std.mem.trim(u8, raw, " \t");
    if (path.len >= 2 and path[0] == '"' and path[path.len - 1] == '"') path = path[1 .. path.len - 1];
    if (std.fs.path.isAbsolute(path)) return std.fs.path.resolveAlloc(allocator, &.{path});
    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);
    return std.fs.path.resolveAlloc(allocator, &.{ cwd, path });
}

pub const RootProblem = enum { too_long, program_files };

/// Why ZZZPSTools can't work from `root`, or null when it can.
pub fn checkRoot(root: []const u8) ?RootProblem {
    if (root.len > max_root_length) return .too_long;
    const rest = root[std.fs.path.diskDesignator(root).len..];
    if (std.ascii.startsWithIgnoreCase(rest, "\\Program Files") or std.ascii.startsWithIgnoreCase(rest, "/Program Files")) return .program_files;
    return null;
}

test "source and build folders are short and safe" {
    const allocator = std.testing.allocator;
    const source = try sourceFolder(allocator, "battlestats", "0.1.x", "99b9293b95950043ef45d7e901624c6c56791238");
    defer allocator.free(source);
    try std.testing.expectEqualStrings("battlestats-0.1.x-99b9293b9595", source);
    const odd = try sourceFolder(allocator, "thaumiel", "feature/new thing", "abc");
    defer allocator.free(odd);
    try std.testing.expectEqualStrings("thaumiel-feature_new_thing-abc", odd);

    const build = try buildFolder(allocator, .{
        .source = .battlestats,
        .client_version = "CNBetaWin3.3.4",
        .server = .{ .branch = "0.1.x", .commit = "99b9293b95950043ef45d7e901624c6c56791238", .zig = "0.16.0" },
        .patch = .{ .branch = "master", .commit = "5834079284e01d020830d86e6877a714cb608ac7", .zig = "0.16.0" },
        .exe_name = "ZenlessZoneZeroBeta.exe",
    });
    defer allocator.free(build);
    try std.testing.expectEqualStrings("battlestats-CNBetaWin3.3.4-99b9293b-58340792", build);
}

test "a build folder stays one safe name whatever the client version says" {
    const allocator = std.testing.allocator;
    const build = try buildFolder(allocator, .{
        .source = .battlestats,
        // Read from a source's config.zon, so it could hold anything.
        .client_version = "..\\..\\data:x",
        .server = .{ .branch = "0.1.x", .commit = "99b9293b95950043ef45d7e901624c6c56791238", .zig = "0.16.0" },
        .patch = .{ .branch = "master", .commit = "5834079284e01d020830d86e6877a714cb608ac7", .zig = "0.16.0" },
        .exe_name = "ZenlessZoneZeroBeta.exe",
    });
    defer allocator.free(build);
    try std.testing.expectEqualStrings("battlestats-.._.._data_x-99b9293b-58340792", build);
}

test "a too-long folder or one in Program Files is refused" {
    try std.testing.expectEqual(@as(?RootProblem, null), checkRoot("C:\\Users\\Pat\\Downloads\\ZZZPSTools"));
    try std.testing.expectEqual(@as(?RootProblem, .program_files), checkRoot("C:\\Program Files\\ZZZPSTools"));
    try std.testing.expectEqual(@as(?RootProblem, .program_files), checkRoot("c:\\program files (x86)\\ZZZPSTools"));
    try std.testing.expectEqual(@as(?RootProblem, .too_long), checkRoot(&@as([130]u8, @splat('x'))));
}

test "dragged paths lose their quotes and typed ones become absolute" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const dragged = try cleanPath(allocator, io, " \"D:\\Games\\ZZZ 3.3.4\" ");
    defer allocator.free(dragged);
    try std.testing.expectEqualStrings("D:\\Games\\ZZZ 3.3.4", dragged);
    const typed = try cleanPath(allocator, io, "game");
    defer allocator.free(typed);
    try std.testing.expect(std.fs.path.isAbsolute(typed));
    try std.testing.expect(std.mem.endsWith(u8, typed, std.fs.path.sep_str ++ "game"));
}

test "layout paths sit under the root" {
    const allocator = std.testing.allocator;
    const layout: Layout = .{ .root = "C:\\ZZZPSTools" };
    const zig = try layout.zigExe(allocator, "0.16.0");
    defer allocator.free(zig);
    try std.testing.expectEqualStrings("C:\\ZZZPSTools" ++ std.fs.path.sep_str ++ "toolchain" ++ std.fs.path.sep_str ++ "zig-0.16.0" ++ std.fs.path.sep_str ++ "zig.exe", zig);
    // No such folder here, so the name with the build's branch.
    const source = try layout.serverSource(allocator, std.testing.io, @import("state.zig").sample_entry);
    defer allocator.free(source);
    try std.testing.expectEqualStrings("C:\\ZZZPSTools" ++ std.fs.path.sep_str ++ "sources" ++ std.fs.path.sep_str ++ "battlestats-0.1.x-99b9293b9595", source);
}

test "a source folder is found by its commit, whatever branch its name has" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const layout: Layout = .{ .root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path }) };
    const commit = "444444444444aaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    try std.testing.expect(try layout.foundSource(allocator, io, "thaumiel", "", "master", commit) == null);

    // Not the source: a kept .zip, a folder without build.zig, a checkout cut short, another commit.
    try tmp.dir.createDirPath(io, "sources/thaumiel-empty-444444444444");
    try tmp.dir.createDirPath(io, "sources/thaumiel-cut-444444444444/.git");
    for ([_][]const u8{ "sources/thaumiel-old-444444444444.zip", "sources/thaumiel-cut-444444444444/build.zig", "sources/thaumiel-master-555555555555/build.zig" }) |file| {
        if (std.fs.path.dirname(file)) |parent| try tmp.dir.createDirPath(io, parent);
        try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "// build" });
    }
    try std.testing.expect(try layout.foundSource(allocator, io, "thaumiel", "", "bricked", commit) == null);

    // Under another branch's name; then the branch's own name comes first.
    try tmp.dir.createDirPath(io, "sources/thaumiel-master-444444444444");
    try tmp.dir.writeFile(io, .{ .sub_path = "sources/thaumiel-master-444444444444/build.zig", .data = "// build" });
    try std.testing.expect(std.mem.endsWith(u8, (try layout.foundSource(allocator, io, "thaumiel", "", "bricked", commit)).?, "thaumiel-master-444444444444"));
    try tmp.dir.createDirPath(io, "sources/thaumiel-bricked-444444444444");
    try tmp.dir.writeFile(io, .{ .sub_path = "sources/thaumiel-bricked-444444444444/build.zig", .data = "// build" });
    try std.testing.expect(std.mem.endsWith(u8, (try layout.foundSource(allocator, io, "thaumiel", "", "bricked", commit)).?, "thaumiel-bricked-444444444444"));
    try std.testing.expect(try layout.foundSource(allocator, io, "remielle", "", "master", commit) == null);

    // The installed server source, as run, ctl, the menus and status read it.
    const sample = @import("state.zig").sample_entry;
    try std.testing.expect(std.mem.endsWith(u8, try layout.serverSource(allocator, io, sample), "battlestats-0.1.x-99b9293b9595"));
    try tmp.dir.createDirPath(io, "sources/battlestats-main-99b9293b9595");
    try tmp.dir.writeFile(io, .{ .sub_path = "sources/battlestats-main-99b9293b9595/build.zig", .data = "// build" });
    try std.testing.expect(std.mem.endsWith(u8, try layout.serverSource(allocator, io, sample), "battlestats-main-99b9293b9595"));

    // A part that lives in a folder of its repo has its build.zig there.
    try tmp.dir.createDirPath(io, "sources/folded-main-666666666666/server");
    try tmp.dir.writeFile(io, .{ .sub_path = "sources/folded-main-666666666666/server/build.zig", .data = "// build" });
    const folded = "666666666666aaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    try std.testing.expect(std.mem.endsWith(u8, (try layout.foundSource(allocator, io, "folded", "server", "main", folded)).?, "folded-main-666666666666"));
    try std.testing.expect(try layout.foundSource(allocator, io, "folded", "", "main", folded) == null);
    try std.testing.expect(try layout.foundSource(allocator, io, "folded", "other", "main", folded) == null);

    try std.testing.expect(isSourceFolder("thaumiel-feature_x-444444444444", "thaumiel", commit));
    try std.testing.expect(!isSourceFolder("thaumiel-444444444444", "thaumiel", commit));
    try std.testing.expect(!isSourceFolder("remielle-master-444444444444", "thaumiel", commit));
    try std.testing.expect(!isSourceFolder("thaumiel-master-555555555555", "thaumiel", commit));
}
