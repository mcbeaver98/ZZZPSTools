//! The battles in `data\logs`, as plain data for the Battles screen and Play's latest battle. A
//! battle is one battle folder (`<session>\B07 2278 CLA-NOR-RIN\`): the server's report
//! (`endbattle_<n>.pb`: the team's shares, the score, the result and the results screen's time)
//! and loadout (`endbattle_<n>_loadout.json`: each agent's gear), or only one of them, plus, when
//! the combat logger ran, its `combat-log.json` (each member's damage, the battle clock and the
//! enemy's HP) and `battle.txt` (when the battle started).
//!
//! This file never changes a battle folder: it only opens files for reading, and never creates,
//! writes, renames or stamps anything there. The copies stay as the combat logger work left them
//! (spec 14, piece 5).

const std = @import("std");
const battlereport = @import("battlereport.zig");
const loadout = @import("loadout.zig");
const combatlog = @import("combatlog.zig");
const battlelogs = @import("battlelogs.zig");
const win = @import("win.zig");
const protobuf = @import("protobuf.zig");

/// Whether a battle's file was read: `missing` when the folder hasn't one, `unreadable` when it has
/// one that couldn't be read whole or isn't what it should be.
pub const Read = enum { read, missing, unreadable };

/// Hundredths of a percent, as the report holds them (3014 is 30.1%).
pub const Shares = struct { damage: u32, daze: u32, anomaly: u32 };

pub const Agent = struct {
    id: u32,
    /// From the report; null when the team came from the loadout.
    shares: ?Shares = null,
    /// From the combat log; null without one, or when none of its attackers was this agent.
    damage: ?u64 = null,
    /// From the loadout; null when it has no entry for this agent.
    gear: ?loadout.Avatar = null,
};

pub const Bangboo = struct { id: u32, shares: Shares, damage: ?u64 = null };

pub const Battle = struct {
    /// The session folder's name, `2026-10-22_14-51-59`.
    session: []const u8,
    /// The battle folder's name, `B07 2278 CLA-NOR-RIN`.
    folder: []const u8,
    number: u32,
    /// Unix seconds: the report's modified time (the loadout's when there's no report).
    reported: i64,
    /// Unix milliseconds the logger saw the battle start (battle.txt).
    awake_ms: ?i64 = null,
    score: ?u64 = null,
    result: ?u32 = null,
    /// The results screen's time, seconds.
    time_s: ?u32 = null,
    /// The logger's battle clock, seconds.
    clock_s: ?f64 = null,
    /// The team's damage in the combat log, the Bangboo's included.
    total_damage: ?u64 = null,
    enemy_hp: ?u64 = null,
    agents: []const Agent = &.{},
    bangboo: ?Bangboo = null,
    report: Read = .missing,
    loadout: Read = .missing,
    log: Read = .missing,
};

pub const Reading = struct {
    /// From the installed server's source; null reads every report as unreadable.
    fields: ?battlereport.Fields,
    /// The combat logs read before, for a reader that reads the same battles again and again.
    kept: ?*KeptLogs = null,
};

/// What each combat log came to, kept while the program runs. A log is a few MB of JSON, which
/// takes far longer to read than the rest of its battle, and the window reads every battle again
/// every ten seconds while the servers run.
pub const KeptLogs = struct {
    gpa: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    found: std.AutoHashMapUnmanaged(Key, Numbers) = .empty,

    /// The most agents a kept battle has; one with more is read each time.
    const most_agents = 8;

    /// The log's file as it was, and the team its damage was shared out to (0: nobody).
    const Key = struct { file: std.Io.File.INode, size: u64, modified: i96, agents: [most_agents]u32, bangboo: u32 };

    /// What the log adds to its battle; `damage` is by agent.
    const Numbers = struct {
        log: Read,
        clock_s: ?f64,
        enemy_hp: ?u64,
        total_damage: ?u64,
        damage: [most_agents]?u64,
        bangboo: ?u64,

        fn of(battle: Battle, agents: []const Agent) Numbers {
            var numbers: Numbers = .{
                .log = battle.log,
                .clock_s = battle.clock_s,
                .enemy_hp = battle.enemy_hp,
                .total_damage = battle.total_damage,
                .damage = @splat(null),
                .bangboo = if (battle.bangboo) |one| one.damage else null,
            };
            for (agents, numbers.damage[0..agents.len]) |agent, *damage| damage.* = agent.damage;
            return numbers;
        }

        fn giveTo(numbers: Numbers, battle: *Battle, agents: []Agent) void {
            battle.log = numbers.log;
            battle.clock_s = numbers.clock_s;
            battle.enemy_hp = numbers.enemy_hp;
            battle.total_damage = numbers.total_damage;
            for (agents, numbers.damage[0..agents.len]) |*agent, damage| agent.damage = damage;
            if (battle.bangboo) |*one| one.damage = numbers.bangboo;
        }
    };

    pub fn init(gpa: std.mem.Allocator) KeptLogs {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *KeptLogs) void {
        self.found.deinit(self.gpa);
    }

    /// The key of the log in `dir` for this team; null when it can't be looked at, or the team
    /// doesn't fit.
    fn keyOf(io: std.Io, dir: std.Io.Dir, agents: []const Agent, bangboo: ?Bangboo) error{Canceled}!?Key {
        if (agents.len > most_agents) return null;
        const stat = dir.statFile(io, log_name, .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return null,
        };
        var key: Key = .{ .file = stat.inode, .size = stat.size, .modified = stat.mtime.nanoseconds, .agents = @splat(0), .bangboo = if (bangboo) |one| one.id else 0 };
        for (agents, key.agents[0..agents.len]) |agent, *id| id.* = agent.id;
        return key;
    }

    fn get(self: *KeptLogs, io: std.Io, key: Key) ?Numbers {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.found.get(key);
    }

    /// With no memory for it, the log is read again next time.
    fn put(self: *KeptLogs, io: std.Io, key: Key, numbers: Numbers) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.found.put(self.gpa, key, numbers) catch {};
    }
};

/// The most of each file read; a file over its cap is unreadable.
const report_cap = 16 * 1024 * 1024;
const loadout_cap = 16 * 1024 * 1024;
const log_cap = 128 * 1024 * 1024;
const start_cap = 4 * 1024;

const log_name = "combat-log.json";
const start_name = "battle.txt";

/// The battle in `session`'s folder `folder`, or null when it holds no `.pb` or loadout.
/// Results go in `arena`; file contents only live in `scratch` for the call. Never writes.
///
/// The report is the lowest-numbered `endbattle_<n>.pb`, the loadout its `endbattle_<n>_loadout.json`
/// (the lowest-numbered loadout when there's no report); every other file is left alone. The team
/// is the report's agents (an empty slot, agent 0, left out) when it gives any; else a
/// `"fight_result"` loadout's avatars; else none (a roster loadout, written when the report had no
/// team, is never a team). Each agent's gear is found by ID in any loadout, and each member's
/// damage in the combat log by its skill IDs.
/// `arena` must be an arena: the loadout's reading leaves what it doesn't keep there. The combat
/// log's working data stays in `scratch` and is freed before this returns.
pub fn readFolder(arena: std.mem.Allocator, scratch: std.mem.Allocator, io: std.Io, session: std.Io.Dir, session_name: []const u8, folder: []const u8, reading: Reading) !?Battle {
    var dir = try session.openDir(io, folder, .{ .iterate = true });
    defer dir.close(io);
    const files = try list(scratch, io, dir);
    const number = files.report orelse files.loadout orelse return null;
    var battle: Battle = .{
        .session = try arena.dupe(u8, session_name),
        .folder = try arena.dupe(u8, folder),
        .number = number,
        .reported = 0,
    };
    var reported: ?i64 = null;
    var name_buffer: [48]u8 = undefined;

    var members: []const battlereport.Member = &.{};
    if (files.report) |n| {
        const file = try readCapped(scratch, io, dir, reportName(&name_buffer, n), report_cap);
        defer file.free(scratch);
        reported = file.modified;
        battle.report = .unreadable;
        if (reading.fields) |fields| if (file.bytes) |bytes| {
            if (battlereport.readReport(arena, bytes, fields)) |report| {
                battle.report = .read;
                battle.score = report.score;
                battle.result = report.result;
                battle.time_s = report.time_s;
                members = report.members;
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            }
        };
    }

    var gear: ?loadout.Loadout = null;
    if (files.loadout) |n| {
        const file = try readCapped(scratch, io, dir, loadoutName(&name_buffer, n), loadout_cap);
        defer file.free(scratch);
        if (reported == null) reported = file.modified;
        battle.loadout = .unreadable;
        if (file.bytes) |bytes| {
            // Only the avatars are kept, and they hold nothing of `bytes`.
            if (loadout.parse(arena, bytes)) |found| {
                battle.loadout = .read;
                gear = found;
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            }
        }
    }
    battle.reported = reported orelse 0;

    // `members` is empty unless the report read.
    var agents: std.ArrayList(Agent) = .empty;
    for (members) |member| {
        const shares: Shares = .{ .damage = member.damage, .daze = member.daze, .anomaly = member.anomaly };
        if (member.bangboo) {
            if (battle.bangboo == null) battle.bangboo = .{ .id = member.id, .shares = shares };
        } else if (member.id != 0) { // 0: an empty slot
            try agents.append(arena, .{ .id = member.id, .shares = shares });
        }
    }
    // A report that can't be read, or has no agents (a battle quit early): a `fight_result`
    // loadout's team, an empty slot (agent 0) left out. A roster loadout is never one.
    if (agents.items.len == 0) if (gear) |found| if (found.source == .fight_result) {
        for (found.avatars) |avatar| if (avatar.id != 0) try agents.append(arena, .{ .id = avatar.id });
    };
    if (gear) |found| for (agents.items) |*agent| {
        agent.gear = loadout.find(found, agent.id);
    };

    if (files.log) try readLog(scratch, io, dir, reading.kept, &battle, agents.items);
    battle.agents = try agents.toOwnedSlice(arena);

    if (files.start) {
        const file = try readCapped(scratch, io, dir, start_name, start_cap);
        defer file.free(scratch);
        if (file.bytes) |text| battle.awake_ms = combatlog.times(text).awake_ms;
    }
    return battle;
}

/// The combat log in `dir`: the battle clock, the enemy's HP, and the damage of `battle`'s Bangboo
/// and of `agents`. From `kept` when the same file was read for the same team before.
fn readLog(scratch: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, kept: ?*KeptLogs, battle: *Battle, agents: []Agent) !void {
    // Looked at before it's read: one written to meanwhile is kept under its older look, which
    // nobody asks for again.
    const key = if (kept != null) try KeptLogs.keyOf(io, dir, agents, battle.bangboo) else null;
    if (key) |k| if (kept.?.get(io, k)) |numbers| return numbers.giveTo(battle, agents);

    const file = try readCapped(scratch, io, dir, log_name, log_cap);
    defer file.free(scratch);
    battle.log = .unreadable;
    const bytes = file.bytes orelse return;
    // The log's working data (every attacker, their skills) lives in an arena of its own, freed
    // here: only its numbers are kept in `battle`.
    var log_arena: std.heap.ArenaAllocator = .init(scratch);
    defer log_arena.deinit();
    const working = log_arena.allocator();
    if (combatlog.parse(working, bytes)) |log| {
        battle.log = .read;
        battle.clock_s = log.clock_s;
        battle.enemy_hp = if (log.enemy_hp) |hp| combatlog.whole(hp) else null;
        battle.total_damage = try addDamage(working, log, agents, &battle.bangboo);
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unreadable => {},
    }
    if (key) |k| kept.?.put(io, k, .of(battle.*, agents));
}

/// Every battle in `logs` (data\logs): each session folder's battle folders, sessions newest
/// first, battles highest number first. A folder that can't be opened or read is passed over, and
/// a loose file is left out. Each folder's file contents use a scratch arena on `gpa`, reset after
/// each battle. Never writes.
/// `logs` must be opened with `.iterate = true`. Results go in `arena`, which must be an arena:
/// nothing in it is freed one by one.
pub fn readAll(arena: std.mem.Allocator, gpa: std.mem.Allocator, io: std.Io, logs: std.Io.Dir, reading: Reading) ![]Battle {
    var scratch_arena: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    var sessions: std.ArrayList([]const u8) = .empty;
    defer {
        for (sessions.items) |name| gpa.free(name);
        sessions.deinit(gpa);
    }
    var it = logs.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory or !battlelogs.isSessionName(entry.name)) continue;
        const name = try gpa.dupe(u8, entry.name);
        errdefer gpa.free(name);
        try sessions.append(gpa, name);
    }
    std.mem.sort([]const u8, sessions.items, {}, newerSession);

    var all: std.ArrayList(Battle) = .empty;
    for (sessions.items) |session_name| {
        var session = logs.openDir(io, session_name, .{ .iterate = true }) catch |err| switch (err) {
            error.Canceled => return err,
            else => continue,
        };
        defer session.close(io);
        var folders: std.ArrayList([]const u8) = .empty;
        defer {
            for (folders.items) |name| gpa.free(name);
            folders.deinit(gpa);
        }
        var inner = session.iterate();
        while (inner.next(io) catch |err| switch (err) {
            error.Canceled => return err,
            else => null, // the rest of this session can't be listed
        }) |entry| {
            if (entry.kind != .directory) continue;
            const name = try gpa.dupe(u8, entry.name);
            errdefer gpa.free(name);
            try folders.append(gpa, name);
        }
        const first = all.items.len;
        for (folders.items) |folder| {
            defer _ = scratch_arena.reset(.retain_capacity);
            const found = readFolder(arena, scratch, io, session, session_name, folder, reading) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => return err,
                else => continue,
            };
            if (found) |battle| try all.append(arena, battle);
        }
        std.mem.sort(Battle, all.items[first..], {}, higherNumber);
    }
    return all.toOwnedSlice(arena);
}

fn higherNumber(_: void, a: Battle, b: Battle) bool {
    return a.number > b.number;
}

/// The one order of session names, newest first, for `std.mem.sort` and the Battles rules
/// (`battlelist.zig`): whether session `a` is newer than session `b`. By the stamp
/// (`2026-10-22_14-51-59`), then by the ` (k)` that follows it as a number (none first, so
/// "… (10)" is newer than "… (2)"), then by the text, so only the same name ties. A name shorter
/// than a stamp goes by its text.
pub fn newerSession(_: void, a: []const u8, b: []const u8) bool {
    if (a.len >= stamp_len and b.len >= stamp_len) {
        const by_stamp = std.mem.order(u8, a[0..stamp_len], b[0..stamp_len]);
        if (by_stamp != .eq) return by_stamp == .gt;
        const ka = suffixNumber(a);
        const kb = suffixNumber(b);
        if (ka != kb) return ka > kb;
    }
    return std.mem.order(u8, a, b) == .gt;
}

/// `2026-10-22_14-51-59`'s length.
const stamp_len = 19;

/// The k of a session name's ` (k)`, 0 when it has none.
fn suffixNumber(name: []const u8) u32 {
    const rest = name[stamp_len..];
    if (rest.len < 4) return 0;
    return std.fmt.parseInt(u32, rest[2 .. rest.len - 1], 10) catch 0;
}

/// Gives `agents` and `bangboo` their damage in `log`, and returns the team's.
fn addDamage(scratch: std.mem.Allocator, log: combatlog.Log, agents: []Agent, bangboo: *?Bangboo) !?u64 {
    const team = try scratch.alloc(combatlog.TeamMember, agents.len + @intFromBool(bangboo.* != null));
    defer scratch.free(team);
    for (agents, team[0..agents.len]) |agent, *member| member.* = .{ .id = agent.id, .bangboo = false };
    if (bangboo.*) |one| team[agents.len] = .{ .id = one.id, .bangboo = true };
    const damage = try combatlog.teamDamage(scratch, log, team);
    defer scratch.free(damage.each);
    for (agents, damage.each[0..agents.len]) |*agent, each| agent.damage = each;
    if (bangboo.*) |*one| one.damage = damage.each[agents.len];
    return damage.total;
}

/// A battle folder's files that are read, listed once: the numbers of the report and loadout
/// read, and whether the logger's files are there.
const Files = struct { report: ?u32 = null, loadout: ?u32 = null, log: bool = false, start: bool = false };

fn list(scratch: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !Files {
    var files: Files = .{};
    var loadouts: std.ArrayList(u32) = .empty;
    defer loadouts.deinit(scratch);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.eql(u8, entry.name, log_name)) files.log = true;
        if (std.mem.eql(u8, entry.name, start_name)) files.start = true;
        const n = battlelogs.looseNumber(entry.name) orelse continue;
        if (std.mem.endsWith(u8, entry.name, ".pb")) {
            if (files.report == null or n < files.report.?) files.report = n;
        } else {
            try loadouts.append(scratch, n);
        }
    }
    if (files.report) |n| {
        if (std.mem.indexOfScalar(u32, loadouts.items, n) != null) files.loadout = n;
    } else if (loadouts.items.len > 0) {
        files.loadout = std.mem.min(u32, loadouts.items);
    }
    return files;
}

fn reportName(buffer: *[48]u8, number: u32) []const u8 {
    return std.fmt.bufPrint(buffer, "endbattle_{d}.pb", .{number}) catch unreachable;
}

fn loadoutName(buffer: *[48]u8, number: u32) []const u8 {
    return std.fmt.bufPrint(buffer, "endbattle_{d}_loadout.json", .{number}) catch unreachable;
}

/// A file read whole into `scratch`.
const Contents = struct {
    /// Null when it couldn't be read: over its cap, or Windows wouldn't let it.
    bytes: ?[]u8 = null,
    /// Unix seconds; null when it couldn't be opened.
    modified: ?i64 = null,

    fn free(contents: Contents, scratch: std.mem.Allocator) void {
        if (contents.bytes) |bytes| scratch.free(bytes);
    }
};

/// `name` in `dir`, opened for reading only, with its modified time. Running out of memory or
/// being cancelled stops the read; any other failure only costs the file.
fn readCapped(scratch: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8, cap: usize) error{ OutOfMemory, Canceled }!Contents {
    var file = dir.openFile(io, name, .{ .mode = .read_only, .allow_directory = false }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return .{},
    };
    defer file.close(io);
    const stat = file.stat(io) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return .{},
    };
    const modified = stat.mtime.toSeconds();
    // Over its cap by its size: not read at all. The read's own limit stays, for a file that grows.
    if (stat.size > cap) return .{ .modified = modified };
    var reader = file.reader(io, &.{});
    const bytes: ?[]u8 = reader.interface.allocRemaining(scratch, .limited(cap)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => null,
        error.ReadFailed => failed: {
            if (reader.err) |cause| if (cause == error.Canceled) return error.Canceled;
            break :failed null;
        },
    };
    return .{ .bytes = bytes, .modified = modified };
}

// Tests: made-up battle folders in a temp folder, in the real files' shapes.

const test_session = "2026-10-22_14-51-59";

/// The modified times the test files get: the loadout's a second after the report's, so a test can
/// tell which one a battle's time came from.
const report_time: i64 = 1_792_000_200;
const loadout_time: i64 = report_time + 1;
const logger_time: i64 = report_time + 2;

/// (`Parts`, `battleIn`, `team_loadout`, `team_log` and `start_text` are `pub` because other files' tests use them.)
/// A made-up loadout for the sample report's team (1641, 1561 and 1581), in the server's shape.
/// Its agents are in another order than the report's, so a test can tell where a team came from.
pub const team_loadout =
    \\{ "seq": 1, "client_version": "CNBetaWin9.9.9", "data_revision": "1", "res_revision": "2", "avatar_id_source": "fight_result",
    \\  "avatars": [
    \\    { "avatar_id": 1581, "mindscape": { "level": 0, "tab_state": 0 }, "potential": 0, "weapon": null, "drive_discs": [] },
    \\    { "avatar_id": 1641, "mindscape": { "level": 2, "tab_state": 0 }, "potential": 1,
    \\      "weapon": { "uid": 7, "id": 14164, "level": 60, "star": 5, "refine": 1 },
    \\      "drive_discs": [
    \\        { "slot": 1, "uid": 1, "id": 33041, "level": 15, "star": 5, "properties": [
    \\          { "key": 11103, "base_value": 2200, "add_value": 0 }, { "key": 21103, "base_value": 24, "add_value": 3 } ] },
    \\        { "slot": 4, "uid": 4, "id": 33044, "level": 15, "star": 5, "properties": [
    \\          { "key": 20103, "base_value": 480, "add_value": 0 }, { "key": 12102, "base_value": 300, "add_value": 2 } ] }
    \\      ] },
    \\    { "avatar_id": 1561, "mindscape": { "level": 6, "tab_state": 1 }, "potential": 0,
    \\      "weapon": { "uid": 8, "id": 14156, "level": 50, "star": 4, "refine": 5 }, "drive_discs": [] }
    \\  ] }
;

/// A made-up `equipped_roster` loadout, as the server writes when the report has no team: 60
/// agents, the sample team's three among them (1641 at Mindscape 0, 1561 and 1581 at 3).
fn rosterLoadout(a: std.mem.Allocator) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.writeAll("{ \"seq\": 2, \"avatar_id_source\": \"equipped_roster\", \"avatars\": [");
    for (0..60) |i| {
        const id: usize = switch (i) {
            7 => 1641,
            31 => 1561,
            59 => 1581,
            else => 1000 + i,
        };
        if (i > 0) try w.writeAll(",");
        try w.print("\n  {{ \"avatar_id\": {d}, \"mindscape\": {{ \"level\": {d}, \"tab_state\": 0 }}, " ++
            "\"weapon\": {{ \"uid\": {d}, \"id\": 14001, \"level\": 60, \"star\": 1, \"refine\": 1 }}, \"drive_discs\": [] }}", .{ id, i % 7, i + 1 });
    }
    try w.writeAll("\n] }\n");
    return out.written();
}

/// A made-up `combat-log/2` of the sample team: Ayla (1641's skills) 2200, Brin (1561's) 800, Cass
/// (1581's) 1500 and Boxboo (Bangboo 54022's) 300, and a dummy's 999 on Boxboo, which is no
/// member's. The enemy's HP is 100,000,000 (the first hit's 99,998,800 after plus its 1200).
pub const team_log =
    \\{ "format": "combat-log/2", "durationSeconds": 176.5,
    \\  "startingStats": [ { "name": "Ayla", "atk": 3100, "crit": [0.5, 1.2] } ],
    \\  "hits": { "columns": ["time_s", "attacker", "target", "skill_id", "damage", "enemy_hp_after"],
    \\    "values": { "attacker": ["Ayla", "Brin", "Cass", "Boxboo", "Training Dummy"], "target": ["Training Dummy", "Boxboo"],
    \\      "skill_id": [1641010, 1561007, 1581003, 5402201, 112301, "anomaly"] },
    \\    "rows": [
    \\      [0.5, 0, 0, 0, 1200, 99998800],
    \\      [1.0, 1, 0, 1, 800, 99998000],
    \\      [1.5, 2, 0, 2, 1500, 99996500],
    \\      [2.0, 3, 0, 3, 300, 99996200],
    \\      [2.5, 4, 1, 4, 999, null],
    \\      [3.0, 0, 0, 0, 1000, 99995200]
    \\    ] } }
    \\
;

pub const start_text = "awake_unix_ms=1792000000000\r\ndestroy_unix_ms=1792000176500\r\nhits=6\r\n";

/// What a test battle folder holds: battle `number`'s report and loadout, and the logger's files,
/// each only when given.
pub const Parts = struct {
    number: u32 = 1,
    report: ?[]const u8 = null,
    loadout: ?[]const u8 = null,
    log: ?[]const u8 = null,
    start: ?[]const u8 = null,
};

/// Test helper: a temp folder holding the session folder `test_session`.
const Scratch = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    session: std.Io.Dir,

    fn start(self: *Scratch) !void {
        const io = std.testing.io;
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        try self.tmp.dir.createDir(io, test_session, .default_dir);
        self.session = try self.tmp.dir.openDir(io, test_session, .{});
        self.arena = .init(std.testing.allocator);
    }

    fn deinit(self: *Scratch) void {
        self.session.close(std.testing.io);
        self.arena.deinit();
        self.tmp.cleanup();
    }

    /// Makes the battle folder `name` in the session folder, holding `parts`.
    fn battle(self: *Scratch, name: []const u8, parts: Parts) !void {
        try battleIn(self.session, name, parts);
    }

    /// `readFolder` on the battle folder `name`. The scratch allocator is `std.testing.allocator`,
    /// so anything left in it fails the test.
    fn read(self: *Scratch, name: []const u8, reading: Reading) !?Battle {
        return readFolder(self.arena.allocator(), std.testing.allocator, std.testing.io, self.session, test_session, name, reading);
    }

    /// The sample report, with its results screen's time.
    fn report(self: *Scratch) ![]const u8 {
        return battlereport.sampleReportOf(self.arena.allocator(), .{ .time = 183 });
    }
};

/// Test helper: makes the battle folder `name` in `session`, holding `parts`.
pub fn battleIn(session: std.Io.Dir, name: []const u8, parts: Parts) !void {
    const io = std.testing.io;
    try session.createDir(io, name, .default_dir);
    var folder = try session.openDir(io, name, .{});
    defer folder.close(io);
    var buffer: [48]u8 = undefined;
    if (parts.report) |bytes| try writeAt(folder, try std.fmt.bufPrint(&buffer, "endbattle_{d}.pb", .{parts.number}), bytes, report_time);
    if (parts.loadout) |text| try writeAt(folder, try std.fmt.bufPrint(&buffer, "endbattle_{d}_loadout.json", .{parts.number}), text, loadout_time);
    if (parts.log) |text| try writeAt(folder, "combat-log.json", text, logger_time);
    if (parts.start) |text| try writeAt(folder, "battle.txt", text, logger_time);
}

/// Test helper: writes `name` in `dir`, modified at `seconds` since 1970.
fn writeAt(dir: std.Io.Dir, name: []const u8, data: []const u8, seconds: i64) !void {
    const io = std.testing.io;
    try dir.writeFile(io, .{ .sub_path = name, .data = data });
    var written = try dir.openFile(io, name, .{ .mode = .read_write });
    defer written.close(io);
    try written.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(@as(i96, seconds) * std.time.ns_per_s) } });
}

/// The sample server's field numbers.
fn sampleReading() Reading {
    return .{ .fields = battlereport.readFields(battlereport.sample_desc, .{}).? };
}

fn expectTeam(want: []const u32, agents: []const Agent) !void {
    try std.testing.expectEqual(want.len, agents.len);
    for (want, agents) |id, agent| try std.testing.expectEqual(id, agent.id);
}

test "a logger battle reads its report, loadout, combat log and start" {
    var s: Scratch = undefined;
    try s.start();
    defer s.deinit();
    try s.battle("B01 2887 PHX-VEL-REM", .{ .report = try s.report(), .loadout = team_loadout, .log = team_log, .start = start_text });
    const b = (try s.read("B01 2887 PHX-VEL-REM", sampleReading())).?;

    try std.testing.expectEqualStrings(test_session, b.session);
    try std.testing.expectEqualStrings("B01 2887 PHX-VEL-REM", b.folder);
    try std.testing.expectEqual(@as(u32, 1), b.number);
    try std.testing.expectEqual(report_time, b.reported);
    try std.testing.expectEqual(@as(?u64, 2887), b.score);
    try std.testing.expectEqual(@as(?u32, 2), b.result);
    try std.testing.expectEqual(@as(?u32, 183), b.time_s);
    try std.testing.expectEqual(@as(?f64, 176.5), b.clock_s);
    // The four members' 2200 + 800 + 1500 + 300; the dummy's 999 is left out.
    try std.testing.expectEqual(@as(?u64, 4800), b.total_damage);
    try std.testing.expectEqual(@as(?u64, 100_000_000), b.enemy_hp);
    try std.testing.expectEqual(@as(?i64, 1_792_000_000_000), b.awake_ms);
    try std.testing.expectEqual(Read.read, b.report);
    try std.testing.expectEqual(Read.read, b.loadout);
    try std.testing.expectEqual(Read.read, b.log);

    // The report's order, not the loadout's.
    try expectTeam(&.{ 1641, 1561, 1581 }, b.agents);
    try std.testing.expectEqual(Shares{ .damage = 3010, .daze = 3690, .anomaly = 7150 }, b.agents[0].shares.?);
    try std.testing.expectEqual(Shares{ .damage = 3030, .daze = 2590, .anomaly = 2310 }, b.agents[1].shares.?);
    try std.testing.expectEqual(Shares{ .damage = 3100, .daze = 3380, .anomaly = 0 }, b.agents[2].shares.?);
    try std.testing.expectEqual(@as(?u64, 2200), b.agents[0].damage);
    try std.testing.expectEqual(@as(?u64, 800), b.agents[1].damage);
    try std.testing.expectEqual(@as(?u64, 1500), b.agents[2].damage);
    try std.testing.expectEqual(@as(?u32, 2), b.agents[0].gear.?.mindscape);
    try std.testing.expectEqual(@as(u32, 14164), b.agents[0].gear.?.weapon.?.id);
    try std.testing.expectEqual(@as(usize, 2), b.agents[0].gear.?.discs.len);
    try std.testing.expectEqual(@as(u32, 21103), b.agents[0].gear.?.discs[0].subs[0].key);
    try std.testing.expectEqual(@as(?u32, 6), b.agents[1].gear.?.mindscape);
    try std.testing.expectEqual(@as(?u32, 0), b.agents[2].gear.?.mindscape);

    const bangboo = b.bangboo.?;
    try std.testing.expectEqual(@as(u32, 54022), bangboo.id);
    try std.testing.expectEqual(Shares{ .damage = 860, .daze = 350, .anomaly = 540 }, bangboo.shares);
    try std.testing.expectEqual(@as(?u64, 300), bangboo.damage);
}

test "a battle without the logger has shares and no damage" {
    var s: Scratch = undefined;
    try s.start();
    defer s.deinit();
    try s.battle("B01 2887 PHX-VEL-REM", .{ .report = try s.report(), .loadout = team_loadout });
    const b = (try s.read("B01 2887 PHX-VEL-REM", sampleReading())).?;

    try std.testing.expectEqual(Read.missing, b.log);
    try std.testing.expectEqual(@as(?u64, null), b.total_damage);
    try std.testing.expectEqual(@as(?f64, null), b.clock_s);
    try std.testing.expectEqual(@as(?u64, null), b.enemy_hp);
    try std.testing.expectEqual(@as(?i64, null), b.awake_ms);
    try expectTeam(&.{ 1641, 1561, 1581 }, b.agents);
    for (b.agents) |agent| {
        try std.testing.expectEqual(@as(?u64, null), agent.damage);
        try std.testing.expect(agent.shares != null);
        try std.testing.expectEqual(agent.id, agent.gear.?.id);
    }
    try std.testing.expectEqual(@as(?u64, null), b.bangboo.?.damage);
    try std.testing.expectEqual(@as(u32, 860), b.bangboo.?.shares.damage);
    try std.testing.expectEqual(Read.read, b.report);
    try std.testing.expectEqual(Read.read, b.loadout);
    try std.testing.expectEqual(@as(?u64, 2887), b.score);
}

test "a report with no team and a roster loadout shows no team" {
    var s: Scratch = undefined;
    try s.start();
    defer s.deinit();
    const a = s.arena.allocator();
    try s.battle("B04 ----", .{
        .number = 4,
        .report = try battlereport.sampleReportOf(a, .{ .team = false, .score = null, .result = 3 }),
        .loadout = try rosterLoadout(a),
    });
    const b = (try s.read("B04 ----", sampleReading())).?;

    try std.testing.expectEqual(Read.read, b.report);
    try std.testing.expectEqual(@as(?u32, 3), b.result);
    try std.testing.expectEqual(@as(?u64, null), b.score);
    try std.testing.expectEqual(@as(usize, 0), b.agents.len);
    try std.testing.expectEqual(@as(?Bangboo, null), b.bangboo);
    try std.testing.expectEqual(Read.read, b.loadout);
    try std.testing.expectEqual(@as(u32, 4), b.number);
}

test "a battle quit with no team takes its team from a fight_result loadout" {
    var s: Scratch = undefined;
    try s.start();
    defer s.deinit();
    const a = s.arena.allocator();
    try s.battle("B01 ----", .{
        .report = try battlereport.sampleReportOf(a, .{ .team = false, .score = null, .result = 3 }),
        .loadout = team_loadout,
    });
    const b = (try s.read("B01 ----", sampleReading())).?;

    try std.testing.expectEqual(Read.read, b.report);
    try std.testing.expectEqual(@as(?u32, 3), b.result);
    try std.testing.expectEqual(@as(?u64, null), b.score);
    // The loadout's order.
    try expectTeam(&.{ 1581, 1641, 1561 }, b.agents);
    for (b.agents) |agent| {
        try std.testing.expectEqual(@as(?Shares, null), agent.shares);
        try std.testing.expectEqual(agent.id, agent.gear.?.id);
    }
    try std.testing.expectEqual(@as(?Bangboo, null), b.bangboo);
}

test "an empty slot in a fight_result loadout isn't an agent" {
    var s: Scratch = undefined;
    try s.start();
    defer s.deinit();
    const a = s.arena.allocator();
    try s.battle("B01 ----", .{
        .report = try battlereport.sampleReportOf(a, .{ .team = false, .score = null, .result = 3 }),
        .loadout =
        \\{ "seq": 1, "avatar_id_source": "fight_result", "avatars": [
        \\  { "avatar_id": 1641, "mindscape": { "level": 2, "tab_state": 0 }, "weapon": null, "drive_discs": [] },
        \\  { "avatar_id": 0, "mindscape": { "level": 0, "tab_state": 0 }, "weapon": null, "drive_discs": [] },
        \\  { "avatar_id": 1581, "mindscape": { "level": 0, "tab_state": 0 }, "weapon": null, "drive_discs": [] }
        \\] }
        ,
    });
    const b = (try s.read("B01 ----", sampleReading())).?;

    try std.testing.expectEqual(Read.read, b.report);
    try std.testing.expectEqual(Read.read, b.loadout);
    try expectTeam(&.{ 1641, 1581 }, b.agents);
}

/// Test helper: a report in `sample_desc`'s numbering whose agents are `ids`, each with a 10%
/// damage share, then Bangboo 54022. An ID of 0 is an empty slot: a member with nothing in it.
fn reportOf(a: std.mem.Allocator, ids: []const u32) ![]const u8 {
    var record: std.ArrayList(u8) = .empty;
    for (ids) |id| {
        var member: std.ArrayList(u8) = .empty;
        if (id != 0) {
            try protobuf.appendNumber(&member, a, 1, id);
            try protobuf.appendNumber(&member, a, 3, 1000 ^ 4321); // damage, XORed as sample_desc says
        }
        try protobuf.appendMessage(&record, a, 1, member.items);
    }
    var bangboo: std.ArrayList(u8) = .empty;
    try protobuf.appendNumber(&bangboo, a, 2, 54022);
    try protobuf.appendMessage(&record, a, 2, bangboo.items);
    var fight: std.ArrayList(u8) = .empty;
    try protobuf.appendNumber(&fight, a, 1, 2);
    try protobuf.appendNumber(&fight, a, 27, 2887);
    try protobuf.appendMessage(&fight, a, 40, record.items);
    var report: std.ArrayList(u8) = .empty;
    try protobuf.appendMessage(&report, a, 9, fight.items);
    return report.items;
}

test "an empty slot in a battle's report isn't an agent" {
    var s: Scratch = undefined;
    try s.start();
    defer s.deinit();
    try s.battle("B01 2887 PHX-REM", .{ .report = try reportOf(s.arena.allocator(), &.{ 1641, 0, 1581 }), .loadout = team_loadout });
    const b = (try s.read("B01 2887 PHX-REM", sampleReading())).?;

    try std.testing.expectEqual(Read.read, b.report);
    try expectTeam(&.{ 1641, 1581 }, b.agents);
    for (b.agents) |agent| {
        try std.testing.expectEqual(@as(u32, 1000), agent.shares.?.damage);
        try std.testing.expectEqual(agent.id, agent.gear.?.id);
    }
    try std.testing.expectEqual(@as(u32, 54022), b.bangboo.?.id);
}

test "a report that can't be read takes the team from a fight_result loadout" {
    var s: Scratch = undefined;
    try s.start();
    defer s.deinit();
    try s.battle("B01 ----", .{ .report = &.{ 0x4a, 0x05, 0x01 }, .loadout = team_loadout });
    const b = (try s.read("B01 ----", sampleReading())).?;

    try std.testing.expectEqual(Read.unreadable, b.report);
    try std.testing.expectEqual(Read.read, b.loadout);
    // The loadout's order.
    try expectTeam(&.{ 1581, 1641, 1561 }, b.agents);
    for (b.agents) |agent| {
        try std.testing.expectEqual(@as(?Shares, null), agent.shares);
        try std.testing.expectEqual(agent.id, agent.gear.?.id);
    }
    try std.testing.expectEqual(@as(?u32, 2), b.agents[1].gear.?.mindscape);
    try std.testing.expectEqual(@as(?u64, null), b.score);
    try std.testing.expectEqual(@as(?u32, null), b.result);
    try std.testing.expectEqual(@as(?u32, null), b.time_s);
    try std.testing.expectEqual(@as(?Bangboo, null), b.bangboo);
    // Still the report's time.
    try std.testing.expectEqual(report_time, b.reported);
}

test "a team from the report takes gear from a roster loadout by ID" {
    var s: Scratch = undefined;
    try s.start();
    defer s.deinit();
    try s.battle("B01 2887 PHX-VEL-REM", .{ .report = try s.report(), .loadout = try rosterLoadout(s.arena.allocator()) });
    const b = (try s.read("B01 2887 PHX-VEL-REM", sampleReading())).?;

    try expectTeam(&.{ 1641, 1561, 1581 }, b.agents);
    for (b.agents) |agent| try std.testing.expectEqual(agent.id, agent.gear.?.id);
    try std.testing.expectEqual(@as(?u32, 0), b.agents[0].gear.?.mindscape);
    try std.testing.expectEqual(@as(?u32, 3), b.agents[1].gear.?.mindscape);
    try std.testing.expectEqual(@as(?u32, 3), b.agents[2].gear.?.mindscape);
    try std.testing.expectEqual(@as(u32, 14001), b.agents[0].gear.?.weapon.?.id);
}

test "a lone loadout, or a lone report, is still a battle" {
    var s: Scratch = undefined;
    try s.start();
    defer s.deinit();
    try s.battle("B03 ----", .{ .number = 3, .loadout = team_loadout });
    const lone_loadout = (try s.read("B03 ----", sampleReading())).?;
    try std.testing.expectEqual(@as(u32, 3), lone_loadout.number);
    try std.testing.expectEqual(Read.missing, lone_loadout.report);
    try std.testing.expectEqual(Read.read, lone_loadout.loadout);
    try std.testing.expectEqual(loadout_time, lone_loadout.reported);
    try expectTeam(&.{ 1581, 1641, 1561 }, lone_loadout.agents);

    try s.battle("B05 2887 PHX-VEL-REM", .{ .number = 5, .report = try s.report() });
    const lone_report = (try s.read("B05 2887 PHX-VEL-REM", sampleReading())).?;
    try std.testing.expectEqual(@as(u32, 5), lone_report.number);
    try std.testing.expectEqual(Read.read, lone_report.report);
    try std.testing.expectEqual(Read.missing, lone_report.loadout);
    try std.testing.expectEqual(report_time, lone_report.reported);
    try expectTeam(&.{ 1641, 1561, 1581 }, lone_report.agents);
    for (lone_report.agents) |agent| try std.testing.expectEqual(@as(?loadout.Avatar, null), agent.gear);
}

test "the lowest-numbered report in a battle folder is read, with its own loadout" {
    var s: Scratch = undefined;
    try s.start();
    defer s.deinit();
    const io = std.testing.io;
    // Battle 12's report comes before battle 2's by name, battle 1's loadout is the lowest
    // loadout, and `endbattle_02.pb` isn't a name the server writes.
    try s.battle("B02 2887 PHX-VEL-REM", .{ .number = 2, .report = try s.report(), .loadout = team_loadout });
    var folder = try s.session.openDir(io, "B02 2887 PHX-VEL-REM", .{});
    defer folder.close(io);
    try writeAt(folder, "endbattle_12.pb", &.{ 0x4a, 0x05, 0x01 }, report_time);
    try writeAt(folder, "endbattle_1_loadout.json", try rosterLoadout(s.arena.allocator()), loadout_time);
    try writeAt(folder, "endbattle_02.pb", &.{ 0x4a, 0x05, 0x01 }, report_time);

    const b = (try s.read("B02 2887 PHX-VEL-REM", sampleReading())).?;
    try std.testing.expectEqual(@as(u32, 2), b.number);
    try std.testing.expectEqual(Read.read, b.report);
    try std.testing.expectEqual(Read.read, b.loadout);
    // Battle 2's own loadout's gear (Mindscape 2), not the roster's (0).
    try std.testing.expectEqual(@as(?u32, 2), b.agents[0].gear.?.mindscape);
}

test "a combat log that can't be read leaves the rest of the battle" {
    var s: Scratch = undefined;
    try s.start();
    defer s.deinit();
    try s.battle("B01 2887 PHX-VEL-REM", .{ .report = try s.report(), .loadout = team_loadout, .log = "{\"hits\": [", .start = start_text });
    const b = (try s.read("B01 2887 PHX-VEL-REM", sampleReading())).?;

    try std.testing.expectEqual(Read.unreadable, b.log);
    try std.testing.expectEqual(@as(?u64, null), b.total_damage);
    try std.testing.expectEqual(@as(?f64, null), b.clock_s);
    try std.testing.expectEqual(@as(?u64, null), b.enemy_hp);
    try std.testing.expectEqual(@as(?i64, 1_792_000_000_000), b.awake_ms);
    try std.testing.expectEqual(Read.read, b.report);
    try std.testing.expectEqual(Read.read, b.loadout);
    try std.testing.expectEqual(@as(?u64, 2887), b.score);
    try std.testing.expectEqual(@as(?u32, 183), b.time_s);
    try expectTeam(&.{ 1641, 1561, 1581 }, b.agents);
    for (b.agents) |agent| {
        try std.testing.expectEqual(@as(?u64, null), agent.damage);
        try std.testing.expect(agent.shares != null);
        try std.testing.expect(agent.gear != null);
    }
    try std.testing.expectEqual(@as(u32, 54022), b.bangboo.?.id);
    try std.testing.expectEqual(@as(?u64, null), b.bangboo.?.damage);
}

test "a combat log's working data isn't kept with the results" {
    var s: Scratch = undefined;
    try s.start();
    defer s.deinit();
    const io = std.testing.io;
    // Two battles alike but for the combat log, in folders with names of the same length.
    const report = try s.report();
    try s.battle("B01 2887 PHX-VEL-REM", .{ .report = report, .loadout = team_loadout, .log = team_log });
    try s.battle("B02 2887 PHX-VEL-REM", .{ .number = 2, .report = report, .loadout = team_loadout });

    // Each battle's results in a buffer of their own, to measure what they take.
    var with_buffer: [64 * 1024]u8 = undefined;
    var with: std.heap.FixedBufferAllocator = .init(&with_buffer);
    const logged = (try readFolder(with.allocator(), std.testing.allocator, io, s.session, test_session, "B01 2887 PHX-VEL-REM", sampleReading())).?;
    var without_buffer: [64 * 1024]u8 = undefined;
    var without: std.heap.FixedBufferAllocator = .init(&without_buffer);
    const plain = (try readFolder(without.allocator(), std.testing.allocator, io, s.session, test_session, "B02 2887 PHX-VEL-REM", sampleReading())).?;

    try std.testing.expectEqual(Read.read, logged.log);
    try std.testing.expectEqual(@as(?u64, 4800), logged.total_damage);
    try std.testing.expectEqual(Read.missing, plain.log);
    // The combat log adds only numbers to a `Battle`, so its results take no more room.
    try std.testing.expectEqual(without.end_index, with.end_index);
}

test "a combat log read before isn't read again until it changes, or its team does" {
    var s: Scratch = undefined;
    try s.start();
    defer s.deinit();
    const io = std.testing.io;
    var kept: KeptLogs = .init(std.testing.allocator);
    defer kept.deinit();
    var reading = sampleReading();
    reading.kept = &kept;
    const name = "B01 2887 PHX-VEL-REM";
    try s.battle(name, .{ .report = try s.report(), .loadout = team_loadout, .log = team_log });
    const first = (try s.read(name, reading)).?;
    try std.testing.expectEqual(@as(?u64, 4800), first.total_damage);
    try std.testing.expectEqual(@as(?u64, 300), first.bangboo.?.damage);

    // The same file, as long and from the same time: it's not opened, so nobody sees it's spoilt.
    var folder = try s.session.openDir(io, name, .{});
    defer folder.close(io);
    const spoilt = try s.arena.allocator().alloc(u8, team_log.len);
    @memset(spoilt, 'x');
    try writeAt(folder, "combat-log.json", spoilt, logger_time);
    try std.testing.expectEqualDeep(first, (try s.read(name, reading)).?);
    // Without the ones kept, it's read as it is.
    try std.testing.expectEqual(Read.unreadable, (try s.read(name, sampleReading())).?.log);
    // Another team (the loadout's, in its own order and without the Bangboo): its damage isn't kept.
    try std.testing.expectEqual(Read.unreadable, (try s.read(name, .{ .fields = null, .kept = &kept })).?.log);

    // From another time, it's read again: spoilt, then mended.
    try writeAt(folder, "combat-log.json", spoilt, logger_time + 1);
    for (0..2) |_| {
        const b = (try s.read(name, reading)).?;
        try std.testing.expectEqual(Read.unreadable, b.log);
        try std.testing.expectEqual(@as(?u64, null), b.total_damage);
        try std.testing.expectEqual(@as(?u64, null), b.agents[0].damage);
    }
    try writeAt(folder, "combat-log.json", team_log, logger_time + 2);
    try std.testing.expectEqualDeep(first, (try s.read(name, reading)).?);
}

test "a battle.txt over its 4 KiB cap gives no start" {
    var s: Scratch = undefined;
    try s.start();
    defer s.deinit();
    const a = s.arena.allocator();
    const at_cap = try a.alloc(u8, 4 * 1024);
    @memset(at_cap, '\n');
    @memcpy(at_cap[0..start_text.len], start_text);
    try s.battle("B01 2887 PHX-VEL-REM", .{ .report = try s.report(), .start = at_cap });
    try std.testing.expectEqual(@as(?i64, 1_792_000_000_000), (try s.read("B01 2887 PHX-VEL-REM", sampleReading())).?.awake_ms);

    const over = try std.mem.concat(a, u8, &.{ at_cap, "\n" });
    try s.battle("B02 2887 PHX-VEL-REM", .{ .number = 2, .report = try s.report(), .start = over });
    const b = (try s.read("B02 2887 PHX-VEL-REM", sampleReading())).?;
    try std.testing.expectEqual(@as(?i64, null), b.awake_ms);
    try std.testing.expectEqual(Read.read, b.report);
}

test "a folder with no battle in it is passed over" {
    var s: Scratch = undefined;
    try s.start();
    defer s.deinit();
    const io = std.testing.io;
    try s.battle("B01 ----", .{});
    try std.testing.expect(try s.read("B01 ----", sampleReading()) == null);

    try s.battle("B02 ----", .{ .log = team_log });
    var folder = try s.session.openDir(io, "B02 ----", .{});
    defer folder.close(io);
    try writeAt(folder, "notes.txt", "a note", logger_time);
    try std.testing.expect(try s.read("B02 ----", sampleReading()) == null);
}

test "without the report's fields every report is unreadable" {
    var s: Scratch = undefined;
    try s.start();
    defer s.deinit();
    try s.battle("B01 2887 PHX-VEL-REM", .{ .report = try s.report(), .loadout = team_loadout });
    const b = (try s.read("B01 2887 PHX-VEL-REM", .{ .fields = null })).?;

    try std.testing.expectEqual(Read.unreadable, b.report);
    try std.testing.expectEqual(Read.read, b.loadout);
    try expectTeam(&.{ 1581, 1641, 1561 }, b.agents);
    for (b.agents) |agent| try std.testing.expectEqual(@as(?Shares, null), agent.shares);
    try std.testing.expectEqual(@as(?u64, null), b.score);
    try std.testing.expectEqual(report_time, b.reported);
}

/// Test helper: one file in a folder, as it is.
const FileState = struct { name: []const u8, bytes: []const u8, size: u64, modified: i96 };

/// Test helper: every entry of `folder`, sorted by name.
fn folderState(a: std.mem.Allocator, folder: std.Io.Dir) ![]const FileState {
    const io = std.testing.io;
    var out: std.ArrayList(FileState) = .empty;
    var it = folder.iterate();
    while (try it.next(io)) |entry| {
        const stat = try folder.statFile(io, entry.name, .{});
        try out.append(a, .{
            .name = try a.dupe(u8, entry.name),
            .bytes = try folder.readFileAlloc(io, entry.name, a, .unlimited),
            .size = stat.size,
            .modified = stat.mtime.nanoseconds,
        });
    }
    std.mem.sort(FileState, out.items, {}, struct {
        fn less(_: void, x: FileState, y: FileState) bool {
            return std.mem.lessThan(u8, x.name, y.name);
        }
    }.less);
    return out.items;
}

test "reading a battle folder changes nothing in it" {
    var s: Scratch = undefined;
    try s.start();
    defer s.deinit();
    const io = std.testing.io;
    const a = s.arena.allocator();
    const name = "B01 2887 PHX-VEL-REM";
    try s.battle(name, .{ .report = try s.report(), .loadout = team_loadout, .log = team_log, .start = start_text });
    var folder = try s.session.openDir(io, name, .{ .iterate = true });
    defer folder.close(io);
    // The rest of what the logger leaves in a battle folder.
    try writeAt(folder, "combat-log.xlsx", "PK\x03\x04 made-up workbook", logger_time);
    try writeAt(folder, "hits.tsv", "time_s\tattacker\tdamage\n0.5\tAyla\t1200\n", logger_time);
    // Fixed past times, so a change would show.
    const session_path = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &s.tmp.sub_path, test_session });
    try win.setFolderModified(a, try std.fs.path.join(a, &.{ session_path, name }), 1_700_000_000);
    try win.setFolderModified(a, session_path, 1_700_000_100);

    const before = try folderState(a, folder);
    try std.testing.expectEqual(@as(usize, 6), before.len);
    _ = (try s.read(name, sampleReading())).?;
    const after = try folderState(a, folder);

    try std.testing.expectEqual(before.len, after.len);
    for (before, after) |was, now| {
        try std.testing.expectEqualStrings(was.name, now.name);
        try std.testing.expectEqualSlices(u8, was.bytes, now.bytes);
        try std.testing.expectEqual(was.size, now.size);
        try std.testing.expectEqual(was.modified, now.modified);
    }
    try std.testing.expectEqual(@as(i64, 1_700_000_000), (try folder.stat(io)).mtime.toSeconds());
    try std.testing.expectEqual(@as(i64, 1_700_000_100), (try s.session.stat(io)).mtime.toSeconds());
}

test "every battle folder in every session is read, newest session first" {
    var s: Scratch = undefined;
    try s.start();
    defer s.deinit();
    const io = std.testing.io;
    var logs = try s.tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer logs.close(io);
    const a = s.arena.allocator();
    const report = try s.report();

    // 2026-10-22_14-51-59 is the Scratch's session.
    try s.battle("B01 2175 CLA-NOR-RIN", .{ .report = report, .loadout = team_loadout });
    try logs.createDir(io, "2026-10-21_17-30-52", .default_dir);
    var older = try logs.openDir(io, "2026-10-21_17-30-52", .{});
    defer older.close(io);
    try battleIn(older, "B01 52681 PHX-VEL-REM (unfinished)", .{ .report = report, .loadout = team_loadout });
    try battleIn(older, "B02 ----", .{ .number = 2, .loadout = team_loadout });
    try logs.createDir(io, "2026-10-22_19-00-00 (2)", .default_dir);
    var again = try logs.openDir(io, "2026-10-22_19-00-00 (2)", .{});
    defer again.close(io);
    try battleIn(again, "B01 100 PHX-VEL-REM", .{ .report = report, .loadout = team_loadout });
    try battleIn(again, "B03 200 PHX-VEL-REM", .{ .number = 3, .report = report, .loadout = team_loadout });

    // Things to pass over.
    try writeAt(logs, "endbattle_9.pb", "loose", report_time);
    try logs.createDir(io, "notes", .default_dir);
    try writeAt(logs, "2026-10-23_10-00-00", "a file", report_time);
    try again.createDir(io, "B02 ----", .default_dir);
    try writeAt(again, "endbattle_7.pb", "loose in a session", report_time);

    const all = try readAll(a, std.testing.allocator, io, logs, sampleReading());
    try std.testing.expectEqual(@as(usize, 5), all.len);
    const want = [_]struct { []const u8, u32 }{
        .{ "2026-10-22_19-00-00 (2)", 3 },
        .{ "2026-10-22_19-00-00 (2)", 1 },
        .{ "2026-10-22_14-51-59", 1 },
        .{ "2026-10-21_17-30-52", 2 },
        .{ "2026-10-21_17-30-52", 1 },
    };
    for (want, all) |one, battle| {
        try std.testing.expectEqualStrings(one[0], battle.session);
        try std.testing.expectEqual(one[1], battle.number);
    }
    try std.testing.expectEqualStrings("B01 52681 PHX-VEL-REM (unfinished)", all[4].folder);

    var empty = std.testing.tmpDir(.{ .iterate = true });
    defer empty.cleanup();
    try std.testing.expectEqual(@as(usize, 0), (try readAll(a, std.testing.allocator, io, empty.dir, sampleReading())).len);
}

// The opt-in check on a real ZZZPSTools folder. It prints what it read, one line each, as
// `key=value` pairs: lists comma-separated, `-` for none, names (which can hold spaces) in double
// quotes. A battle is `"<session>/<folder>"`.

/// Test helper: ` <prefix><key>=<value>`, or `-` when `value` is null.
fn put(w: *std.Io.Writer, prefix: []const u8, key: []const u8, value: anytype) !void {
    try w.print(" {s}{s}=", .{ prefix, key });
    if (value) |v| try w.print("{d}", .{v}) else try w.writeAll("-");
}

/// Test helper: ` <prefix>shares=<damage>/<daze>/<anomaly>`, or `-`.
fn putShares(w: *std.Io.Writer, prefix: []const u8, shares: ?Shares) !void {
    try w.print(" {s}shares=", .{prefix});
    if (shares) |s| try w.print("{d}/{d}/{d}", .{ s.damage, s.daze, s.anomaly }) else try w.writeAll("-");
}

/// Test helper: one battle's line, every key always there.
fn writeBattle(a: std.mem.Allocator, w: *std.Io.Writer, battle: Battle, roll_order: []const u32) !void {
    const battlelist = @import("battlelist.zig");
    try w.print("battle session=\"{s}\" folder=\"{s}\" number={d}", .{ battle.session, battle.folder, battle.number });
    try put(w, "", "score", battle.score);
    try put(w, "", "result", battle.result);
    try put(w, "", "time_s", battle.time_s);
    try put(w, "", "clock_s", battle.clock_s);
    try put(w, "", "total_damage", battle.total_damage);
    try put(w, "", "enemy_hp", battle.enemy_hp);
    try w.print(" dummy={} completed={} when={d}", .{ battlelist.isDummy(battle), battlelist.isCompleted(battle), battlelist.when(battle) });
    try w.print(" report={t} loadout={t} log={t} agents={d}", .{ battle.report, battle.loadout, battle.log, battle.agents.len });
    for (battle.agents, 1..) |agent, i| {
        var buffer: [16]u8 = undefined;
        const p = try std.fmt.bufPrint(&buffer, "a{d}.", .{i});
        try w.print(" {s}id={d}", .{ p, agent.id });
        try putShares(w, p, agent.shares);
        try put(w, p, "damage", agent.damage);
        const gear = agent.gear;
        const weapon = if (gear) |g| g.weapon else null;
        try put(w, p, "mindscape", if (gear) |g| g.mindscape else null);
        try put(w, p, "weapon", if (weapon) |x| x.id else null);
        try put(w, p, "weapon_level", if (weapon) |x| x.level else null);
        try put(w, p, "refine", if (weapon) |x| x.refine else null);
        const discs: []const loadout.Disc = if (gear) |g| g.discs else &.{};

        try w.print(" {s}sets=", .{p});
        const sets = try loadout.sets(a, discs);
        if (sets.len == 0) try w.writeAll("-");
        for (sets, 0..) |set, k| try w.print("{s}{d}:{d}", .{ if (k > 0) "," else "", set.set, set.pieces });

        try w.print(" {s}mains=", .{p});
        for (loadout.mainStats(discs), 0..) |main, k| {
            if (k > 0) try w.writeAll(",");
            if (main) |key| try w.print("{d}", .{key}) else try w.writeAll("-");
        }

        try w.print(" {s}rolls=", .{p});
        const rolls = try loadout.rolls(a, discs, roll_order);
        if (rolls.len == 0) try w.writeAll("-");
        for (rolls, 0..) |r, k| try w.print("{s}{d}:{d}", .{ if (k > 0) "," else "", r.key, r.rolls });
    }
    try put(w, "", "bangboo", if (battle.bangboo) |b| b.id else null);
    try putShares(w, "bangboo.", if (battle.bangboo) |b| b.shares else null);
    try put(w, "", "bangboo.damage", if (battle.bangboo) |b| b.damage else null);
}

test "the battles in a real ZZZPSTools folder read (only with ZZZPSTOOLS_BATTLES_ROOT)" {
    if (!(std.testing.environ.containsUnempty(std.testing.allocator, "ZZZPSTOOLS_BATTLES_ROOT") catch false)) return error.SkipZigTest;
    const battlelist = @import("battlelist.zig");
    const layout_mod = @import("layout.zig");
    const names_mod = @import("names.zig");
    const state_mod = @import("state.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const root_path = try std.testing.environ.getAlloc(a, "ZZZPSTOOLS_BATTLES_ROOT");

    // Everything is opened for reading only; nothing is written, made or stamped anywhere. Item
    // names are the kept copy or the built-in one (`names.get` could download and keep one).
    var root = try std.Io.Dir.cwd().openDir(io, root_path, .{});
    defer root.close(io);
    const current = try state_mod.load(a, io, root);
    const active = (current.active orelse return error.NotSetUp).selection;
    const names = try names_mod.saved(a, io, root);
    const layout: layout_mod.Layout = .{ .root = root_path };
    const fields = battlereport.loadFields(a, io, try layout.serverCode(a, io, active), battlereport.fieldsPathFor(a, active), names.report());
    var logs = try root.openDir(io, try layout_mod.Layout.battleRelative(a, active), .{ .iterate = true });
    defer logs.close(io);

    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.print("check client_version={s} scores_checked={} fields={s}", .{
        active.client_version, names.report().checked(active.client_version), if (fields == null) "missing" else "found",
    });
    std.debug.print("{s}\n", .{out.written()});

    const started = std.Io.Timestamp.now(io, .awake);
    const all = try readAll(a, std.testing.allocator, io, logs, .{ .fields = fields });
    const took = started.untilNow(io, .awake);

    for (all) |battle| {
        out.clearRetainingCapacity();
        try writeBattle(a, w, battle, names.roll_order);
        std.debug.print("{s}\n", .{out.written()});
    }

    // Each date, newest first: its Best battles and the summary with nothing picked.
    const best = try battlelist.bests(a, all);
    const days = try battlelist.tree(a, all);
    for (days) |d| {
        out.clearRetainingCapacity();
        var count: usize = 0;
        for (d.sessions) |session| count += session.battles.len;
        try w.print("day date={s} sessions={d} battles={d} bests=", .{ d.day, d.sessions.len, count });
        var any = false;
        for (d.sessions) |session| for (session.battles) |i| {
            if (!best[i]) continue;
            try w.print("{s}{s}/{s}", .{ if (any) "," else "\"", all[i].session, all[i].folder });
            any = true;
        };
        try w.writeAll(if (any) "\"" else "-");
        const summary = (try battlelist.show(a, all, .{ .day = d.day }, names)).summary;
        try w.print(" shown={d} pool={d}", .{ summary.shown, summary.pool });
        try put(w, "", "best_score", summary.best_score);
        try put(w, "", "best_damage", summary.best_damage);
        std.debug.print("{s}\n", .{out.written()});
    }

    out.clearRetainingCapacity();
    try w.print("read battles={d} days={d} ms={d} latest=", .{ all.len, days.len, took.toMilliseconds() });
    if (battlelist.latest(all)) |i| try w.print("\"{s}/{s}\"", .{ all[i].session, all[i].folder }) else try w.writeAll("-");
    std.debug.print("{s}\n", .{out.written()});
}
