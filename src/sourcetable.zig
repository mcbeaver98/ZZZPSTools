//! Everything the program knows about each server, in one place.

const std = @import("std");
const catalog = @import("catalog.zig");

/// The servers the program knows. `state.zon` stores the tag names, so they never change.
pub const Source = enum {
    battlestats,
    remielle,
    kaysanrooms,
    kaysanrooms_no_voices,

    pub fn title(self: Source) []const u8 {
        return of(self).title;
    }

    /// The server's short name, as the window and Setup's lines say it.
    pub fn name(self: Source) []const u8 {
        return of(self).name;
    }
};

/// `forgejo` is any Forgejo or Gitea site: git.xeondev.com and gitea.com answer alike.
/// `gitlab` is gitlab.com or another GitLab site; `site` holds it. Only gitlab.com's 429 is worded
/// as a rate limit (`net.statusCause`); another GitLab site needs its own rule there.
pub const Host = enum { github, forgejo, gitlab };

pub const Repo = struct {
    host: Host,
    /// A `forgejo` repo's site, e.g. `gitea.com`. GitHub repos leave it empty.
    site: []const u8 = "",
    /// `<owner>/<name>`.
    path: []const u8,
    /// Short name for folders, e.g. `battlestats`.
    name: []const u8,
    /// The repo as players are told of it, e.g. `Kaysanrooms`; set where words name it.
    title: []const u8 = "",
};

/// Battle-stats left GitHub (alliegatah/remielle-battlestats) for gitea.com on 2026-12-05,
/// keeping its history, so it keeps the name its folders and remembered commits use.
pub const battlestats: Repo = .{ .host = .forgejo, .site = "gitea.com", .path = "analytics.moe/analytics-server", .name = "battlestats" };
pub const remielle: Repo = .{ .host = .forgejo, .site = "git.xeondev.com", .path = "remielle/remielle", .name = "remielle" };
pub const thaumiel: Repo = .{ .host = .forgejo, .site = "git.xeondev.com", .path = "remielle/thaumiel", .name = "thaumiel" };
/// Battle-stats' own patch since 2026-12-05: thaumiel's `master` history, then its own commits.
pub const analytics_patch: Repo = .{ .host = .forgejo, .site = "gitea.com", .path = "analytics.moe/analytics-patch", .name = "analytics-patch" };

pub const kaysanrooms: Repo = .{ .host = .gitlab, .site = "gitlab.com", .path = "na-group9403544/kaysanrooms", .name = "kaysanrooms", .title = "Kaysanrooms" };

/// What a server does with a combat logger a player drops in the game folder.
pub const Logger = enum {
    /// The player's own `thaumiel.dll` logger can be kept, and Setup asks about it.
    player_dll,
    /// The server has no use for one: a kept logger must come out before the normal patch goes in.
    none,
    /// Its logger is part of the patch: no question, and a player's own `thaumiel.dll` is left alone.
    bundled,

    /// Whether a player's own logger can be kept. Switches on every value, so a new one must decide.
    pub fn keepsPlayerDll(self: Logger) bool {
        return switch (self) {
            .player_dll => true,
            .none, .bundled => false,
        };
    }

    /// Whether a kept player's logger must come out before the patch goes in.
    pub fn replacesPlayerDll(self: Logger) bool {
        return switch (self) {
            .none => true,
            .player_dll, .bundled => false,
        };
    }
};

/// Which of a server repo's branches are offered.
pub const Branches = union(enum) {
    /// `0.1.x`, `0.1.x-*` and `prod`.
    remielle,
    /// Just this one branch.
    only: []const u8,

    pub fn used(self: Branches, name: []const u8) bool {
        return switch (self) {
            .remielle => std.mem.eql(u8, name, "0.1.x") or std.mem.startsWith(u8, name, "0.1.x-") or std.mem.eql(u8, name, "prod"),
            .only => |branch| std.mem.eql(u8, name, branch),
        };
    }
};

/// How the patch's commit is chosen for a server commit.
pub const PatchSource = enum {
    /// The patch repo's commits are searched for the one that supports the version.
    search,
    /// The patch is the same commit as the server (one repo holds both).
    same_commit,
};

/// Where the game versions a server supports are read from.
pub const VersionsFrom = enum {
    /// `RepoFiles.config` is the config file that names them.
    config,
    /// `RepoFiles.config` names the server's `build.zig`, whose `"dispatch-config"` default names the config file.
    build_default,
};

/// A prebuilt program shipped inside the patch's repo, in `folder` (a pattern), listed by
/// `manifest`. Its file name is the version's `PatchLayout.prebuilt_file`.
pub const Prebuilt = struct {
    folder: []const u8,
    manifest: []const u8,
};

/// What a patch build keeps and what goes into the game folder, from client version `since` on.
/// Every name is a pattern (`named`).
pub const PatchLayout = struct {
    /// The first client version (e.g. `3.5.3`) this layout is for; "" for every version.
    since: []const u8 = "",
    /// The programs kept from the patch build's `zig-out/bin`.
    outputs: []const []const u8,
    /// The patch files installed into the game folder. Nothing else from the build goes there.
    game_files: []const []const u8,
    /// The supplied file the patch's `Prebuilt` folder holds, copied into the build's `patch`
    /// folder; null when the server ships none.
    prebuilt_file: ?[]const u8,
};

/// The names a commit's remembered facts are filed under, per part.
pub const CacheNames = struct {
    server: []const u8,
    patch: []const u8,
};

/// The files read from a server's repos, each relative to its part's folder.
pub const RepoFiles = struct {
    /// The server's config, which names the game versions it supports.
    config: []const u8,
    /// The server's `build.zig.zon`, which names the Zig it needs.
    server_zon: []const u8,
    /// The patch file whose text names the game version it supports.
    patch_version: []const u8,
    /// The patch file that names the game program it starts.
    patch_launcher: []const u8,
    /// The patch's `build.zig.zon`.
    patch_zon: []const u8,
    versions_from: VersionsFrom = .config,
};

/// The two things a server is built from.
pub const Part = enum { server, patch };

/// `file` inside `folder` of a repo: just `file` when the folder is empty. Forward slashes, since
/// it's used in URLs as well as paths. The result is either the borrowed `file` or a new allocation,
/// so callers must not free it (they use an arena).
pub fn inFolder(allocator: std.mem.Allocator, folder: []const u8, file: []const u8) ![]const u8 {
    if (folder.len == 0) return file;
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ folder, file });
}

/// How one part is built: `zig build <args...>`, then these programs are kept from `zig-out/bin`.
pub const Build = struct {
    args: []const []const u8,
    outputs: []const []const u8,
};

/// Where a helper program is, and how it's started.
pub const From = enum {
    /// A program in the build's `server` folder.
    build,
    /// A script in the server repo, run by Python.
    python,
};

/// One program the server helper starts (or a check run before it does).
pub const Program = struct {
    /// With `.build`, its file name in the build's `server` folder. With `.python`, the script,
    /// relative to the server repo's root (a pattern).
    exe: []const u8,
    /// What `run` calls it, e.g. "dispatch server".
    title: []const u8,
    from: From = .build,
    /// Its arguments (patterns).
    args: []const []const u8 = &.{},
    /// Its log's name without `.log`; null: the stem of `exe`.
    log: ?[]const u8 = null,
    /// The TCP port it serves, and `{port}` in its args.
    port: ?u16 = null,
};

/// The name of `program`'s log, without `.log`.
pub fn logName(program: Program) []const u8 {
    if (program.log) |log| return log;
    return std.fs.path.stem(program.exe);
}

/// What `fill` puts in place of each placeholder.
pub const Values = struct {
    /// The client version, whose digits fill `{digits}`.
    version: []const u8,
    /// The installed server repo's root.
    source: []const u8 = "",
    /// The game folder.
    game: []const u8 = "",
    /// The servers' working folder, `data\`.
    data: []const u8 = "",
    /// The resource list the prepare step made.
    resources: []const u8 = "",
    resource_revision: []const u8 = "",
    audio_revision: []const u8 = "",
    port: ?u16 = null,
};

/// `pattern` with each `{digits}`, `{version}`, `{source}`, `{game}`, `{data}`, `{resources}`,
/// `{resource_revision}`, `{audio_revision}` and `{port}` filled from `values`. `{digits}` follows
/// `named` (`error.VersionHasNoNumber`). Any other `{…}`, or `{port}` without a port, is
/// `error.UnknownPlaceholder`. The result is borrowed or a new allocation (callers use an arena).
pub fn fill(allocator: std.mem.Allocator, pattern: []const u8, values: Values) ![]const u8 {
    if (std.mem.indexOfScalar(u8, pattern, '{') == null) return pattern;
    var out: std.ArrayList(u8) = .empty;
    var rest = pattern;
    while (std.mem.indexOfScalar(u8, rest, '{')) |open| {
        try out.appendSlice(allocator, rest[0..open]);
        const close = std.mem.indexOfScalarPos(u8, rest, open, '}') orelse return error.UnknownPlaceholder;
        const name = rest[open + 1 .. close];
        const value: []const u8 = if (std.mem.eql(u8, name, "digits"))
            try named(allocator, "{digits}", values.version)
        else if (std.mem.eql(u8, name, "version"))
            values.version
        else if (std.mem.eql(u8, name, "source"))
            values.source
        else if (std.mem.eql(u8, name, "game"))
            values.game
        else if (std.mem.eql(u8, name, "data"))
            values.data
        else if (std.mem.eql(u8, name, "resources"))
            values.resources
        else if (std.mem.eql(u8, name, "resource_revision"))
            values.resource_revision
        else if (std.mem.eql(u8, name, "audio_revision"))
            values.audio_revision
        else if (std.mem.eql(u8, name, "port"))
            try std.fmt.allocPrint(allocator, "{d}", .{values.port orelse return error.UnknownPlaceholder})
        else
            return error.UnknownPlaceholder;
        try out.appendSlice(allocator, value);
        rest = rest[close + 1 ..];
    }
    try out.appendSlice(allocator, rest);
    return out.toOwnedSlice(allocator);
}

/// A file of the server repo (a pattern, relative to its root) and a text it may hold.
pub const Contains = struct {
    file: []const u8,
    text: []const u8,
};

/// What runs before a server's helper starts. Every path is a pattern relative to the server
/// repo's root.
pub const Prepare = struct {
    /// The Python script that prepares the client's files.
    script: []const u8,
    args: []const []const u8,
    /// The files that must be there before the script runs.
    needs: []const []const u8,
    /// The save put in `data\` when there's none.
    starter_save: []const u8,
    /// Run in order from the build's `server` folder; each must exit 0. A check whose arguments
    /// need `{audio_revision}` is left out when the script gave none.
    checks: []const Program,
    /// The checks run only when this file of the commit holds this text (the commit's own start
    /// runs them); null: always. The file must be there, like `needs`.
    checks_when: ?Contains = null,
};

/// How a server gets its voices: live audio swaps the beta's audio for the live game's; `import`
/// puts the live game's voice files in (Setup) and the game downloads the rest.
pub const Voices = enum { live_audio, import };

/// What is known about one server.
pub const Description = struct {
    /// The long name Setup's question and the window's lists show.
    title: []const u8,
    /// The short name, as the window and Setup's lines say it.
    name: []const u8,
    /// What the server is, before the sentence about its versions.
    notes: []const u8,
    server_repo: Repo,
    /// The repo this server's patch comes from.
    patch_repo: Repo,
    /// Whether its game server writes battle logs, so it has Battles, summaries and `logs`.
    battle_logs: bool,
    logger: Logger,
    /// The folder inside the server's repo that holds the server's `build.zig` ("" for the repo's root).
    server_folder: []const u8,
    /// The same for the patch's repo.
    patch_folder: []const u8,
    files: RepoFiles,
    server_build: Build,
    /// The patch's `zig build` arguments; what it keeps comes from the version's layout.
    patch_args: []const []const u8,
    /// The patch layouts, oldest first: the newest whose `since` the client version reaches wins.
    /// The first has `since` "".
    layouts: []const PatchLayout,
    /// The programs the server helper starts, in order.
    helper: []const Program,
    /// What runs before the helper starts, if anything.
    prepare: ?Prepare,
    /// The folder in `data\` its game server writes battle logs to.
    battle_folder: []const u8,
    /// Where the battle report's field list is, relative to `server_folder`, as a pattern.
    /// Null means `rmpb/src/pb.main.desc.zig`.
    report_fields: ?[]const u8 = null,
    /// The game-folder program `run` starts the game with, as administrator.
    launcher: []const u8,
    /// Which of the server repo's branches are offered.
    branches: Branches,
    patch_source: PatchSource,
    cache_names: CacheNames,
    /// The file (a pattern, relative to the repo's root) that pins the client version, if any.
    client_pin: ?[]const u8,
    prebuilt: ?Prebuilt,
    needs_python: bool,
    /// How the server gets its voices.
    voices: Voices,
    /// With `.import`: the file in its source that names the live version its voices are of.
    voice_list: ?[]const u8 = null,
    /// Whether `run` can play it. Every server can today; kept for a server that is installed and
    /// built before playing it is ready.
    playable: bool,
    /// Whether a rotation sent from the window or `ctl` shows in the game straight away. On
    /// Battle-stats and Upstream it shows after logging in again.
    rotations_live: bool = false,
    /// Whether its `rmctl loadout` refuses the whole file for one stat or value it doesn't know, or the same
    /// substat twice on a disc. Battle-stats takes them.
    strict_loadout: bool = false,
    /// The word in the quotes of the message the patch shows when the game won't start; null when
    /// the patch shows none.
    patch_message: ?[]const u8 = "Thaumiel",

    pub fn cacheName(self: *const Description, part: Part) []const u8 {
        return switch (part) {
            .server => self.cache_names.server,
            .patch => self.cache_names.patch,
        };
    }

    pub fn repoOf(self: *const Description, part: Part) Repo {
        return switch (part) {
            .server => self.server_repo,
            .patch => self.patch_repo,
        };
    }

    /// A part's `zig build` arguments.
    pub fn argsOf(self: *const Description, part: Part) []const []const u8 {
        return switch (part) {
            .server => self.server_build.args,
            .patch => self.patch_args,
        };
    }

    pub fn folderOf(self: *const Description, part: Part) []const u8 {
        return switch (part) {
            .server => self.server_folder,
            .patch => self.patch_folder,
        };
    }
};

const today_files: RepoFiles = .{
    .config = "dpsv/config.zon",
    .server_zon = "build.zig.zon",
    .patch_version = "README.md",
    .patch_launcher = "src/launcher.zig",
    .patch_zon = "build.zig.zon",
    .versions_from = .config,
};

const today_server_build: Build = .{
    .args = &.{"-Doptimize=ReleaseSafe"},
    .outputs = &.{ "remielle-dpsv.exe", "remielle-sdksv.exe", "remielle-gamesv.exe" },
};

const today_patch_args = [_][]const u8{"-Doptimize=ReleaseSmall"};

const today_helper = [_]Program{
    .{ .exe = "remielle-dpsv.exe", .title = "dispatch server" },
    .{ .exe = "remielle-sdksv.exe", .title = "login server" },
    .{ .exe = "remielle-gamesv.exe", .title = "game server" },
};

/// Battle-stats' and Upstream's one layout: the build's two programs both go into the game.
const today_layouts = [_]PatchLayout{.{
    .outputs = &.{ "remielle.exe", "thaumiel.dll" },
    .game_files = &.{ "remielle.exe", "thaumiel.dll" },
    .prebuilt_file = null,
}};

const battlestats_description: Description = .{
    .title = "Battle-stats (adds combat logs)",
    .name = "Battle-stats",
    .notes = "Remielle with battle stats added. After every battle it saves the battle's report and each agent's gear, shows a summary of damage, daze and anomaly, and fills the Battles screen. Works with a combat logger and ZZZ Combat Analytics.",
    .server_repo = battlestats,
    .patch_repo = analytics_patch,
    .battle_logs = true,
    .logger = .player_dll,
    .server_folder = "",
    .patch_folder = "",
    .files = today_files,
    .server_build = today_server_build,
    .patch_args = &today_patch_args,
    .layouts = &today_layouts,
    .helper = &today_helper,
    .prepare = null,
    .battle_folder = "logs",
    .launcher = "remielle.exe",
    .branches = .remielle,
    .patch_source = .search,
    .cache_names = .{ .server = "battlestats", .patch = "analytics-patch" },
    .client_pin = null,
    .prebuilt = null,
    .needs_python = false,
    .voices = .live_audio,
    .playable = true,
};

const remielle_description: Description = .{
    .title = "Upstream remielle",
    .name = "Upstream remielle",
    .notes = "The original Remielle server, by xeondev. It usually gets updates the soonest, but has the most limited feature set: no battle reports, summaries or Battles screen.",
    .server_repo = remielle,
    .patch_repo = thaumiel,
    .battle_logs = false,
    .logger = .none,
    .server_folder = "",
    .patch_folder = "",
    .files = today_files,
    .server_build = today_server_build,
    .patch_args = &today_patch_args,
    .layouts = &today_layouts,
    .helper = &today_helper,
    .prepare = null,
    .battle_folder = "logs",
    .launcher = "remielle.exe",
    .branches = .remielle,
    .patch_source = .search,
    .cache_names = .{ .server = "remielle", .patch = "thaumiel" },
    .client_pin = null,
    .prebuilt = null,
    .needs_python = false,
    .voices = .live_audio,
    .playable = true,
};

const kaysan_files: RepoFiles = .{
    .config = "build.zig",
    .versions_from = .build_default,
    .server_zon = "build.zig.zon",
    .patch_version = "",
    .patch_launcher = "src/launcher.zig",
    .patch_zon = "build.zig.zon",
};

const kaysan_patch_args = [_][]const u8{ "launcher", "-Doptimize=ReleaseSafe" };

/// Until 3.5.2 the patch builds the base module and the commit supplies the logger
/// `kaysan_ui_<d>.dll`. From 3.5.3 (521999c) it supplies the base module with the logger inside,
/// `zzzanalpromax.dll`, and builds `kaysan_ui_<d>.dll`; the launcher loads both
/// (`scripts/Install-ClientPatch353.ps1` installs these three).
const kaysan_layouts = [_]PatchLayout{
    .{
        .outputs = &.{ "kaysan.exe", "kaysan_base_{digits}.dll" },
        .game_files = &.{ "kaysan.exe", "kaysan_base_{digits}.dll", "kaysan_ui_{digits}.dll" },
        .prebuilt_file = "kaysan_ui_{digits}.dll",
    },
    .{
        .since = "3.5.3",
        .outputs = &.{ "kaysan.exe", "kaysan_ui_{digits}.dll" },
        .game_files = &.{ "kaysan.exe", "zzzanalpromax.dll", "kaysan_ui_{digits}.dll" },
        .prebuilt_file = "zzzanalpromax.dll",
    },
};

/// The arguments the prepare step and the file server share. Only Kaysanrooms (with voices)
/// passes `--cdn-config`: the no-voices branch's script exits on it.
const kaysan_args_voices = [_][]const u8{
    "--client",        "{game}",
    "--cdn-config",    "{source}\\scripts\\audio_cdn_{digits}.json",
    "--hotfix-config", "{source}\\scripts\\resource_hotfix_{digits}.json",
    "--output",        "{data}\\resource-hotfix-{digits}",
};

const kaysan_args_no_voices = [_][]const u8{
    "--client",        "{game}",
    "--hotfix-config", "{source}\\scripts\\resource_hotfix_{digits}.json",
    "--output",        "{data}\\resource-hotfix-{digits}",
};

const kaysan_script = "scripts\\client{digits}_assets.py";
const kaysan_hotfix = "scripts\\resource_hotfix_{digits}.json";
const kaysan_audio = "scripts\\audio_cdn_{digits}.json";
/// The commit's own start. The 3.5.2 heads' runs both profile checks; the 3.5.1 commits' (e.g.
/// d812d44, 6ddf1ac) runs none, and their servers don't know `--check-profile`.
const kaysan_checks_when: Contains = .{ .file = "scripts\\Start-Services.ps1", .text = "--check-profile" };

const kaysan_checks = [_]Program{
    .{ .exe = "remielle-gamesv.exe", .title = "game server", .args = &.{ "--check-profile", "{version}" } },
    .{ .exe = "remielle-dpsv.exe", .title = "dispatch server", .args = &.{ "--check-profile", "{version}", "{resource_revision}", "{audio_revision}" } },
};

fn kaysanHelper(comptime shared: []const []const u8) [4]Program {
    return .{
        .{ .exe = "remielle-dpsv.exe", .title = "dispatch server", .args = &.{ "-r", "{resources}" } },
        today_helper[1],
        today_helper[2],
        .{
            .exe = kaysan_script,
            .title = "file server",
            .from = .python,
            .log = "file-server",
            .port = 18080,
            .args = shared ++ &[_][]const u8{ "--port", "{port}" },
        },
    };
}

fn kaysanDescription(comptime title_text: []const u8, comptime notes_text: []const u8, comptime branch: []const u8, comptime voices: bool) Description {
    const shared: []const []const u8 = if (voices) &kaysan_args_voices else &kaysan_args_no_voices;
    const helper = comptime kaysanHelper(shared);
    return .{
        .title = title_text,
        .name = title_text,
        .notes = notes_text,
        .server_repo = kaysanrooms,
        .patch_repo = kaysanrooms,
        .battle_logs = true,
        .logger = .bundled,
        .server_folder = "server",
        .patch_folder = "patch",
        .files = kaysan_files,
        .server_build = today_server_build,
        .patch_args = &kaysan_patch_args,
        .layouts = &kaysan_layouts,
        .helper = &helper,
        .prepare = .{
            .script = kaysan_script,
            .args = shared ++ &[_][]const u8{"--prepare"},
            .needs = if (voices) &.{ kaysan_script, kaysan_hotfix, kaysan_audio } else &.{ kaysan_script, kaysan_hotfix },
            .starter_save = "defaults\\USD_666.bin",
            .checks = &kaysan_checks,
            .checks_when = kaysan_checks_when,
        },
        .battle_folder = "battlestats",
        .report_fields = "rmpb/src/pb.client{digits}.desc.zig",
        .launcher = "kaysan.exe",
        .branches = .{ .only = branch },
        .patch_source = .same_commit,
        .cache_names = .{ .server = "kaysanrooms-server", .patch = "kaysanrooms-patch" },
        .client_pin = "scripts/Install-ClientPatch{digits}.ps1",
        .prebuilt = .{ .folder = "prebuilt-logger{digits}", .manifest = "manifest.json" },
        .needs_python = true,
        .voices = if (voices) .import else .live_audio,
        .voice_list = if (voices) "{source}\\" ++ kaysan_audio else null,
        .playable = true,
        .rotations_live = true,
        .strict_loadout = true,
        .patch_message = null,
    };
}

const kaysanrooms_description = kaysanDescription(
    "Kaysanrooms",
    "A Remielle-based server that supports the newest CN Beta clients first. It needs Python 3, and its patch installs a prebuilt combat logger.",
    "kaysanroomswithparse",
    true,
);

const kaysanrooms_no_voices_description = kaysanDescription(
    "Kaysanrooms (no voices)",
    "Kaysanrooms without voice downloads, and with different game fixes from Kaysanrooms. It needs Python 3, and its patch installs a prebuilt combat logger.",
    "main",
    false,
);

/// What is known about `source`. The switch is exhaustive, so a new server doesn't compile until
/// it has a description.
pub fn of(source: Source) *const Description {
    return switch (source) {
        .battlestats => &battlestats_description,
        .remielle => &remielle_description,
        .kaysanrooms => &kaysanrooms_description,
        .kaysanrooms_no_voices => &kaysanrooms_no_voices_description,
    };
}

/// The servers, in the order the list is read and shown.
pub const all = [_]Source{ .battlestats, .remielle, .kaysanrooms, .kaysanrooms_no_voices };

/// `pattern` with each `{digits}` replaced by the digits of `version` (`CNBetaWin3.5.2` gives `352`).
/// A pattern without one is returned as it is; a version with no digit is `error.VersionHasNoNumber`.
/// The result is borrowed or a new allocation (callers use an arena).
pub fn named(allocator: std.mem.Allocator, pattern: []const u8, version: []const u8) ![]const u8 {
    const marker = "{digits}";
    if (std.mem.indexOf(u8, pattern, marker) == null) return pattern;
    var digits: std.ArrayList(u8) = .empty;
    for (version) |c| if (std.ascii.isDigit(c)) try digits.append(allocator, c);
    if (digits.items.len == 0) return error.VersionHasNoNumber;
    return std.mem.replaceOwned(u8, allocator, pattern, marker, digits.items);
}

/// `names` joined as "a", "a or b" or "a, b or c".
pub fn joinOr(allocator: std.mem.Allocator, names: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (names, 0..) |name, i| {
        if (i > 0) try out.appendSlice(allocator, if (i + 1 == names.len) " or " else ", ");
        try out.appendSlice(allocator, name);
    }
    return out.items;
}

/// The files of `source`'s patch (its launcher included) for `version`, as "a, b or c". A
/// version with no digits gives the launcher alone.
pub fn patchFilesText(allocator: std.mem.Allocator, source: Source, version: []const u8) ![]const u8 {
    const files = gameFiles(allocator, source, version) catch |err| switch (err) {
        error.VersionHasNoNumber => return of(source).launcher,
        else => |e| return e,
    };
    return joinOr(allocator, files);
}

/// What an antivirus program may have removed, when the file isn't known: the patch's files or a
/// server program. Battle-stats and Upstream (the ones with a patch message) keep their wording.
pub fn missingText(allocator: std.mem.Allocator, source: Source, version: []const u8) ![]const u8 {
    const d = of(source);
    if (d.patch_message != null) return "remielle.exe, thaumiel.dll or a server program";
    const files = gameFiles(allocator, source, version) catch |err| switch (err) {
        error.VersionHasNoNumber => &[_][]const u8{d.launcher},
        else => |e| return e,
    };
    const all_of = try allocator.alloc([]const u8, files.len + 1);
    @memcpy(all_of[0..files.len], files);
    all_of[files.len] = "a server program";
    return joinOr(allocator, all_of);
}

/// The programs that may still hold `source`'s ports: its helpers' programs ("python.exe" for each
/// Python one), each named once, as "a, b or c".
pub fn serverProgramsText(allocator: std.mem.Allocator, source: Source) ![]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (of(source).helper) |program| {
        const name = if (program.from == .python) "python.exe" else program.exe;
        var again = false;
        for (names.items) |seen| if (std.mem.eql(u8, seen, name)) {
            again = true;
        };
        if (!again) try names.append(allocator, name);
    }
    return joinOr(allocator, names.items);
}

/// Where `description`'s battle report field list sits under its server code folder, for client
/// `client_version`: `rmpb/src/pb.main.desc.zig`, or the per-client file on Kaysanrooms.
pub fn reportFieldsPath(allocator: std.mem.Allocator, description: *const Description, client_version: []const u8) ![]const u8 {
    return named(allocator, description.report_fields orelse "rmpb/src/pb.main.desc.zig", client_version);
}

/// A file a commit must have for ZZZPSTools to install it: `path` relative to `repo`'s root,
/// with forward slashes.
pub const Required = struct { repo: Repo, path: []const u8 };

/// The files a commit of `source` for client `version` must have to be installed: its client-pin
/// script, then its prebuilt logger's list. Empty for a server with neither. The paths are
/// borrowed or new allocations (callers use an arena).
pub fn installRequires(allocator: std.mem.Allocator, source: Source, version: []const u8) ![]const Required {
    const d = of(source);
    var out: std.ArrayList(Required) = .empty;
    if (d.client_pin) |pin| try out.append(allocator, .{ .repo = d.server_repo, .path = try named(allocator, pin, version) });
    if (d.prebuilt) |prebuilt| {
        const folder = try named(allocator, prebuilt.folder, version);
        const listed = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ folder, prebuilt.manifest });
        try out.append(allocator, .{ .repo = d.patch_repo, .path = try inFolder(allocator, d.patch_folder, listed) });
    }
    return out.toOwnedSlice(allocator);
}

/// `source`'s patch layout for client `version`: the newest whose `since` it reaches, compared
/// number by number (`catalog.compareVersions`), so 3.5.10 comes after 3.5.3.
pub fn layoutFor(source: Source, version: []const u8) *const PatchLayout {
    const layouts = of(source).layouts;
    var picked = &layouts[0];
    for (layouts[1..]) |*layout| {
        if (catalog.compareVersions(version, layout.since) != .lt) picked = layout;
    }
    return picked;
}

/// `patterns` resolved for `version` (`named`). Without a `{digits}`, the table's own slice.
fn resolved(allocator: std.mem.Allocator, patterns: []const []const u8, version: []const u8) ![]const []const u8 {
    for (patterns) |pattern| {
        if (std.mem.indexOf(u8, pattern, "{digits}") == null) continue;
        const out = try allocator.alloc([]const u8, patterns.len);
        for (patterns, out) |from, *to| to.* = try named(allocator, from, version);
        return out;
    }
    return patterns;
}

/// The patch files installed into the game folder for `version`.
pub fn gameFiles(allocator: std.mem.Allocator, source: Source, version: []const u8) ![]const []const u8 {
    return resolved(allocator, layoutFor(source, version).game_files, version);
}

/// The programs the patch build keeps for `version`.
pub fn patchOutputs(allocator: std.mem.Allocator, source: Source, version: []const u8) ![]const []const u8 {
    return resolved(allocator, layoutFor(source, version).outputs, version);
}

/// The supplied file the commit's prebuilt folder holds for `version`, copied into the build's
/// `patch` folder; null for a server that ships none.
pub fn prebuiltFile(allocator: std.mem.Allocator, source: Source, version: []const u8) !?[]const u8 {
    if (of(source).prebuilt == null) return null;
    const file = layoutFor(source, version).prebuilt_file orelse return null;
    return try named(allocator, file, version);
}

/// Whether `a` and `b` install the same patch (one repo), so one's files are the other's
/// in another version: Kaysanrooms with and without voices do, Battle-stats and Upstream don't.
pub fn sharesPatch(a: Source, b: Source) bool {
    const left = of(a).patch_repo;
    const right = of(b).patch_repo;
    return std.mem.eql(u8, left.site, right.site) and std.mem.eql(u8, left.path, right.path);
}

/// A part's build for `version`: its arguments as they are, its outputs resolved.
pub fn buildFor(allocator: std.mem.Allocator, source: Source, part: Part, version: []const u8) !Build {
    const d = of(source);
    return switch (part) {
        .server => .{ .args = d.server_build.args, .outputs = try resolved(allocator, d.server_build.outputs, version) },
        .patch => .{ .args = d.patch_args, .outputs = try patchOutputs(allocator, source, version) },
    };
}

/// The game-folder program `run` starts the game with, for `version`.
pub fn launcherFor(allocator: std.mem.Allocator, source: Source, version: []const u8) ![]const u8 {
    return named(allocator, of(source).launcher, version);
}

test "each server's names and notes are what the program has always said" {
    try std.testing.expectEqualStrings("Battle-stats (adds combat logs)", Source.battlestats.title());
    try std.testing.expectEqualStrings("Upstream remielle", Source.remielle.title());
    try std.testing.expectEqualStrings("Battle-stats", Source.battlestats.name());
    try std.testing.expectEqualStrings("Upstream remielle", Source.remielle.name());
    try std.testing.expect(std.mem.startsWith(u8, of(.battlestats).notes, "Remielle with battle stats added."));
    try std.testing.expect(std.mem.startsWith(u8, of(.remielle).notes, "The original Remielle server, by xeondev."));
}

test "each server's code comes from its own repos" {
    try std.testing.expectEqualStrings("analytics.moe/analytics-server", of(.battlestats).server_repo.path);
    try std.testing.expectEqualStrings("analytics-patch", of(.battlestats).patch_repo.name);
    try std.testing.expectEqualStrings("remielle/remielle", of(.remielle).server_repo.path);
    try std.testing.expectEqualStrings("thaumiel", of(.remielle).patch_repo.name);
}

test "only Battle-stats writes battle logs and keeps a player's logger" {
    try std.testing.expect(of(.battlestats).battle_logs);
    try std.testing.expectEqual(Logger.player_dll, of(.battlestats).logger);
    try std.testing.expect(!of(.remielle).battle_logs);
    try std.testing.expectEqual(Logger.none, of(.remielle).logger);
}

test "each server's files are the five paths the program has always read, at the repo's root" {
    for ([_]Source{ .battlestats, .remielle }) |source| {
        const d = of(source);
        try std.testing.expectEqualStrings("", d.server_folder);
        try std.testing.expectEqualStrings("", d.patch_folder);
        try std.testing.expectEqualStrings("dpsv/config.zon", d.files.config);
        try std.testing.expectEqualStrings("build.zig.zon", d.files.server_zon);
        try std.testing.expectEqualStrings("README.md", d.files.patch_version);
        try std.testing.expectEqualStrings("src/launcher.zig", d.files.patch_launcher);
        try std.testing.expectEqualStrings("build.zig.zon", d.files.patch_zon);
    }
}

test "each server's builds are the arguments and programs the program has always used" {
    for ([_]Source{ .battlestats, .remielle }) |source| {
        const d = of(source);
        try std.testing.expectEqual(@as(usize, 1), d.server_build.args.len);
        try std.testing.expectEqualStrings("-Doptimize=ReleaseSafe", d.server_build.args[0]);
        try std.testing.expectEqual(@as(usize, 3), d.server_build.outputs.len);
        try std.testing.expectEqualStrings("remielle-dpsv.exe", d.server_build.outputs[0]);
        try std.testing.expectEqualStrings("remielle-sdksv.exe", d.server_build.outputs[1]);
        try std.testing.expectEqualStrings("remielle-gamesv.exe", d.server_build.outputs[2]);
        try std.testing.expectEqual(@as(usize, 1), d.patch_args.len);
        try std.testing.expectEqualStrings("-Doptimize=ReleaseSmall", d.patch_args[0]);
        try std.testing.expectEqual(@as(usize, 2), d.layouts[0].outputs.len);
        try std.testing.expectEqualStrings("remielle.exe", d.layouts[0].outputs[0]);
        try std.testing.expectEqualStrings("thaumiel.dll", d.layouts[0].outputs[1]);
    }
}

test "each server's helper programs, game files and launcher are what the program has always used" {
    for ([_]Source{ .battlestats, .remielle }) |source| {
        const d = of(source);
        try std.testing.expectEqual(@as(usize, 3), d.helper.len);
        try std.testing.expectEqualStrings("remielle-dpsv.exe", d.helper[0].exe);
        try std.testing.expectEqualStrings("dispatch server", d.helper[0].title);
        try std.testing.expectEqualStrings("remielle-sdksv.exe", d.helper[1].exe);
        try std.testing.expectEqualStrings("login server", d.helper[1].title);
        try std.testing.expectEqualStrings("remielle-gamesv.exe", d.helper[2].exe);
        try std.testing.expectEqualStrings("game server", d.helper[2].title);
        try std.testing.expectEqual(@as(usize, 2), d.layouts[0].game_files.len);
        try std.testing.expectEqualStrings("remielle.exe", d.layouts[0].game_files[0]);
        try std.testing.expectEqualStrings("thaumiel.dll", d.layouts[0].game_files[1]);
        try std.testing.expectEqualStrings("remielle.exe", d.launcher);
    }
}

test "a file in a folder gets the folder in front, an empty folder leaves it alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("x/y", try inFolder(arena.allocator(), "", "x/y"));
    try std.testing.expectEqualStrings("server/x/y", try inFolder(arena.allocator(), "server", "x/y"));
}

test "Kaysanrooms and Kaysanrooms (no voices) are the same repo on their own branches" {
    try std.testing.expectEqualStrings("Kaysanrooms", Source.kaysanrooms.title());
    try std.testing.expectEqualStrings("Kaysanrooms (no voices)", Source.kaysanrooms_no_voices.name());
    try std.testing.expectEqualStrings("na-group9403544/kaysanrooms", of(.kaysanrooms_no_voices).server_repo.path);
    try std.testing.expect(of(.kaysanrooms).branches.used("kaysanroomswithparse"));
    try std.testing.expect(!of(.kaysanrooms).branches.used("main"));
    try std.testing.expect(of(.kaysanrooms_no_voices).branches.used("main"));
    try std.testing.expect(!of(.kaysanrooms_no_voices).branches.used("kaysanroomswithparse"));
    try std.testing.expect(Branches.used(.remielle, "0.1.x-3.2.12") and !Branches.used(.remielle, "main"));
    try std.testing.expectEqualSlices(Source, &.{ .battlestats, .remielle, .kaysanrooms, .kaysanrooms_no_voices }, &all);
}

test "version-named files resolve from the client version, and today's names stay as they are" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("kaysan_base_352.dll", try named(a, "kaysan_base_{digits}.dll", "CNBetaWin3.5.2"));
    try std.testing.expectEqualStrings("scripts/Install-ClientPatch351.ps1", try named(a, of(.kaysanrooms).client_pin.?, "CNBetaWin3.5.1"));
    try std.testing.expectError(error.VersionHasNoNumber, named(a, "x_{digits}", "CNBetaWin"));
    const files = try gameFiles(a, .kaysanrooms, "CNBetaWin3.5.2");
    try std.testing.expectEqualStrings("kaysan_ui_352.dll", files[2]);
    try std.testing.expectEqualStrings("kaysan_base_352.dll", (try buildFor(a, .kaysanrooms_no_voices, .patch, "CNBetaWin3.5.2")).outputs[1]);
    try std.testing.expectEqualStrings("kaysan.exe", try launcherFor(a, .kaysanrooms, "CNBetaWin3.5.2"));
    const today = try gameFiles(a, .battlestats, "CNBetaWin3.3.4");
    try std.testing.expectEqual(of(.battlestats).layouts[0].game_files.ptr, today.ptr); // nothing to resolve: the table's own slice
}

fn expectNames(want: []const []const u8, got: []const []const u8) !void {
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
}

test "Kaysanrooms 3.5.3 uses the supplied base module" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Source{ .kaysanrooms, .kaysanrooms_no_voices }) |source| {
        try expectNames(&.{ "kaysan.exe", "zzzanalpromax.dll", "kaysan_ui_353.dll" }, try gameFiles(a, source, "CNBetaWin3.5.3"));
        try std.testing.expectEqualStrings("zzzanalpromax.dll", (try prebuiltFile(a, source, "CNBetaWin3.5.3")).?);
        try expectNames(&.{ "kaysan.exe", "kaysan_ui_353.dll" }, try patchOutputs(a, source, "CNBetaWin3.5.3"));
        try expectNames(&.{ "kaysan.exe", "kaysan_ui_353.dll" }, (try buildFor(a, source, .patch, "CNBetaWin3.5.3")).outputs);
        try std.testing.expectEqualStrings("kaysan.exe, zzzanalpromax.dll or kaysan_ui_353.dll", try patchFilesText(a, source, "CNBetaWin3.5.3"));
        try std.testing.expectEqualStrings("kaysan.exe, zzzanalpromax.dll, kaysan_ui_353.dll or a server program", try missingText(a, source, "CNBetaWin3.5.3"));
        // The commit's own list still sits in the version's folder.
        try std.testing.expectEqualStrings("patch/prebuilt-logger353/manifest.json", (try installRequires(a, source, "CNBetaWin3.5.3"))[1].path);
    }
}

test "Kaysanrooms 3.5.2 keeps its layout" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Source{ .kaysanrooms, .kaysanrooms_no_voices }) |source| {
        for ([_][]const u8{ "CNBetaWin3.5.2", "CNBetaWin3.5.1" }) |version| {
            const d = try named(a, "{digits}", version);
            try expectNames(&.{ "kaysan.exe", try std.fmt.allocPrint(a, "kaysan_base_{s}.dll", .{d}), try std.fmt.allocPrint(a, "kaysan_ui_{s}.dll", .{d}) }, try gameFiles(a, source, version));
            try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "kaysan_ui_{s}.dll", .{d}), (try prebuiltFile(a, source, version)).?);
            try expectNames(&.{ "kaysan.exe", try std.fmt.allocPrint(a, "kaysan_base_{s}.dll", .{d}) }, try patchOutputs(a, source, version));
        }
    }
}

test "Battle-stats and Upstream have one layout and no prebuilt file, whatever the version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Source{ .battlestats, .remielle }) |source| {
        for ([_][]const u8{ "CNBetaWin3.3.4", "CNBetaWin3.5.3", "CNBetaWin4.0.0", "" }) |version| {
            try expectNames(&.{ "remielle.exe", "thaumiel.dll" }, try gameFiles(a, source, version));
            try expectNames(&.{ "remielle.exe", "thaumiel.dll" }, try patchOutputs(a, source, version));
            try std.testing.expect((try prebuiltFile(a, source, version)) == null);
        }
    }
}

test "commit facts have a name per part, and today's servers keep their repo names" {
    try std.testing.expectEqualStrings("battlestats", of(.battlestats).cacheName(.server));
    try std.testing.expectEqualStrings("analytics-patch", of(.battlestats).cacheName(.patch));
    try std.testing.expectEqualStrings("thaumiel", of(.remielle).cacheName(.patch));
    try std.testing.expectEqualStrings("kaysanrooms-server", of(.kaysanrooms).cacheName(.server));
    try std.testing.expectEqualStrings("kaysanrooms-patch", of(.kaysanrooms_no_voices).cacheName(.patch));
}

test "only Upstream replaces a player's logger; Kaysanrooms brings its own and asks nothing" {
    try std.testing.expect(Logger.none.replacesPlayerDll());
    try std.testing.expect(!Logger.bundled.replacesPlayerDll() and !Logger.bundled.keepsPlayerDll());
    try std.testing.expect(!Logger.player_dll.replacesPlayerDll());
}

fn has(list: []const []const u8, item: []const u8) bool {
    for (list) |one| if (std.mem.eql(u8, one, item)) return true;
    return false;
}

test "Kaysanrooms' helper starts the file server with Python, after the three servers" {
    for ([_]Source{ .kaysanrooms, .kaysanrooms_no_voices }) |source| {
        const h = of(source).helper;
        try std.testing.expectEqual(@as(usize, 4), h.len);
        try std.testing.expectEqualStrings("-r", h[0].args[0]);
        try std.testing.expectEqualStrings("{resources}", h[0].args[1]);
        try std.testing.expectEqual(From.python, h[3].from);
        try std.testing.expectEqualStrings("file server", h[3].title);
        try std.testing.expectEqual(@as(?u16, 18080), h[3].port);
        try std.testing.expectEqualStrings("file-server", logName(h[3]));
        try std.testing.expectEqualStrings("remielle-sdksv", logName(h[1]));
        try std.testing.expectEqualStrings("remielle-gamesv.exe", of(source).prepare.?.checks[0].exe);
        try std.testing.expectEqualStrings("defaults\\USD_666.bin", of(source).prepare.?.starter_save);
        try std.testing.expectEqualStrings("scripts\\Start-Services.ps1", of(source).prepare.?.checks_when.?.file);
        try std.testing.expectEqualStrings("--check-profile", of(source).prepare.?.checks_when.?.text);
        try std.testing.expectEqualStrings("battlestats", of(source).battle_folder);
    }
}

test "only Kaysanrooms with voices asks for voice downloads" {
    try std.testing.expect(has(of(.kaysanrooms).helper[3].args, "--cdn-config"));
    try std.testing.expect(has(of(.kaysanrooms).prepare.?.args, "--cdn-config"));
    try std.testing.expect(has(of(.kaysanrooms).prepare.?.needs, "scripts\\audio_cdn_{digits}.json"));
    try std.testing.expect(!has(of(.kaysanrooms_no_voices).helper[3].args, "--cdn-config"));
    try std.testing.expect(!has(of(.kaysanrooms_no_voices).prepare.?.args, "--cdn-config"));
    try std.testing.expect(!has(of(.kaysanrooms_no_voices).prepare.?.needs, "scripts\\audio_cdn_{digits}.json"));
    try std.testing.expect(has(of(.kaysanrooms).prepare.?.args, "--prepare") and !has(of(.kaysanrooms).helper[3].args, "--prepare"));
    try std.testing.expect(has(of(.kaysanrooms_no_voices).prepare.?.args, "--prepare") and !has(of(.kaysanrooms_no_voices).helper[3].args, "--prepare"));
}

test "placeholders are filled from the run's values, an older client's digits included" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v: Values = .{ .version = "CNBetaWin3.5.1", .source = "C:\\Z\\sources\\k", .data = "C:\\Z\\data", .port = 18080 };
    try std.testing.expectEqualStrings("C:\\Z\\sources\\k\\scripts\\client351_assets.py", try fill(a, "{source}\\scripts\\client{digits}_assets.py", v));
    try std.testing.expectEqualStrings("C:\\Z\\data\\resource-hotfix-351", try fill(a, "{data}\\resource-hotfix-{digits}", v));
    try std.testing.expectEqualStrings("18080", try fill(a, "{port}", v));
    try std.testing.expectEqualStrings("-r", try fill(a, "-r", v));
    try std.testing.expectError(error.UnknownPlaceholder, fill(a, "{nope}", v));
    try std.testing.expectError(error.VersionHasNoNumber, fill(a, "x_{digits}", .{ .version = "CNBetaWin" }));
}

test "every pattern in the table fills with nothing left over" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v: Values = .{
        .version = "CNBetaWin3.5.2",
        .source = "S",
        .game = "G",
        .data = "D",
        .resources = "R",
        .resource_revision = "1",
        .audio_revision = "2",
        .port = 18080,
    };
    var patterns: std.ArrayList([]const u8) = .empty;
    for (all) |source| {
        const d = of(source);
        try std.testing.expectEqualStrings("", d.layouts[0].since);
        for (d.layouts) |layout| {
            try patterns.appendSlice(a, layout.outputs);
            try patterns.appendSlice(a, layout.game_files);
            if (layout.prebuilt_file) |file| try patterns.append(a, file);
        }
        for (d.helper) |program| {
            try patterns.append(a, program.exe);
            try patterns.appendSlice(a, program.args);
        }
        if (d.prepare) |prepare| {
            try patterns.append(a, prepare.script);
            try patterns.appendSlice(a, prepare.args);
            try patterns.appendSlice(a, prepare.needs);
            try patterns.append(a, prepare.starter_save);
            for (prepare.checks) |check| {
                try patterns.append(a, check.exe);
                try patterns.appendSlice(a, check.args);
            }
            if (prepare.checks_when) |when| try patterns.append(a, when.file);
        }
    }
    for (patterns.items) |pattern| {
        const filled = try fill(a, pattern, v);
        try std.testing.expect(std.mem.indexOfScalar(u8, filled, '{') == null);
    }
}

test "Battle-stats and Upstream have no prepare step and keep data\\logs" {
    for ([_]Source{ .battlestats, .remielle }) |source| {
        try std.testing.expect(of(source).prepare == null);
        try std.testing.expectEqualStrings("logs", of(source).battle_folder);
        for (of(source).helper) |program| try std.testing.expect(program.from == .build and program.args.len == 0 and program.port == null);
        for (of(source).helper) |program| try std.testing.expectEqualStrings(program.exe[0 .. program.exe.len - ".exe".len], logName(program));
    }
}

test "a Kaysanrooms commit needs its pin script and logger list; Battle-stats and Upstream need nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Source{ .kaysanrooms, .kaysanrooms_no_voices }) |source| {
        const required = try installRequires(a, source, "CNBetaWin3.5.2");
        try std.testing.expectEqual(@as(usize, 2), required.len);
        try std.testing.expectEqualStrings("scripts/Install-ClientPatch352.ps1", required[0].path);
        try std.testing.expectEqualStrings(kaysanrooms.path, required[0].repo.path);
        try std.testing.expectEqualStrings("patch/prebuilt-logger352/manifest.json", required[1].path);
        try std.testing.expectEqualStrings(kaysanrooms.path, required[1].repo.path);
    }
    for ([_]Source{ .battlestats, .remielle }) |source| {
        try std.testing.expectEqual(@as(usize, 0), (try installRequires(a, source, "CNBetaWin3.3.4")).len);
        try std.testing.expectEqual(@as(usize, 0), (try installRequires(a, source, "CNBetaWin3.5.2")).len);
    }
}

test "only Kaysanrooms refuses a whole loadout for one stat it doesn't know" {
    for (all) |source| try std.testing.expectEqual(source == .kaysanrooms or source == .kaysanrooms_no_voices, of(source).strict_loadout);
}

test "every server can be played" {
    for (all) |source| try std.testing.expect(of(source).playable);
}

test "voices: only Kaysanrooms imports" {
    try std.testing.expectEqual(Voices.import, of(.kaysanrooms).voices);
    try std.testing.expectEqual(Voices.live_audio, of(.battlestats).voices);
    try std.testing.expectEqual(Voices.live_audio, of(.remielle).voices);
    try std.testing.expectEqual(Voices.live_audio, of(.kaysanrooms_no_voices).voices);
}

test "report fields: per client on Kaysanrooms" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("rmpb/src/pb.client352.desc.zig", try reportFieldsPath(a, of(.kaysanrooms), "CNBetaWin3.5.2"));
    try std.testing.expectEqualStrings("rmpb/src/pb.client352.desc.zig", try reportFieldsPath(a, of(.kaysanrooms_no_voices), "CNBetaWin3.5.2"));
    try std.testing.expectEqualStrings("rmpb/src/pb.main.desc.zig", try reportFieldsPath(a, of(.battlestats), "CNBetaWin3.5.2"));
    try std.testing.expectEqualStrings("rmpb/src/pb.main.desc.zig", try reportFieldsPath(a, of(.remielle), "CNBetaWin3.5.2"));
}

test "words that differ per server: the table's rotations, patch message and file lists" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(!of(.battlestats).rotations_live);
    try std.testing.expect(!of(.remielle).rotations_live);
    try std.testing.expect(of(.kaysanrooms).rotations_live);
    try std.testing.expect(of(.kaysanrooms_no_voices).rotations_live);
    try std.testing.expectEqualStrings("Thaumiel", of(.battlestats).patch_message.?);
    try std.testing.expectEqualStrings("Thaumiel", of(.remielle).patch_message.?);
    try std.testing.expect(of(.kaysanrooms).patch_message == null);
    try std.testing.expect(of(.kaysanrooms_no_voices).patch_message == null);

    try std.testing.expectEqualStrings("remielle.exe or thaumiel.dll", try patchFilesText(a, .battlestats, "CNBetaWin3.5.2"));
    try std.testing.expectEqualStrings("kaysan.exe, kaysan_base_352.dll or kaysan_ui_352.dll", try patchFilesText(a, .kaysanrooms, "CNBetaWin3.5.2"));
    // A version with no digits: the launcher alone, never `{digits}`.
    try std.testing.expectEqualStrings("kaysan.exe", try patchFilesText(a, .kaysanrooms_no_voices, "CNBetaWin"));

    try std.testing.expectEqualStrings("remielle.exe, thaumiel.dll or a server program", try missingText(a, .battlestats, "CNBetaWin3.5.2"));
    try std.testing.expectEqualStrings("remielle.exe, thaumiel.dll or a server program", try missingText(a, .remielle, ""));
    try std.testing.expectEqualStrings("kaysan.exe, kaysan_base_352.dll, kaysan_ui_352.dll or a server program", try missingText(a, .kaysanrooms, "CNBetaWin3.5.2"));
    try std.testing.expectEqualStrings("kaysan.exe or a server program", try missingText(a, .kaysanrooms, "CNBetaWin"));

    try std.testing.expectEqualStrings("remielle-dpsv.exe, remielle-sdksv.exe or remielle-gamesv.exe", try serverProgramsText(a, .battlestats));
    try std.testing.expectEqualStrings("remielle-dpsv.exe, remielle-sdksv.exe, remielle-gamesv.exe or python.exe", try serverProgramsText(a, .kaysanrooms));
}
