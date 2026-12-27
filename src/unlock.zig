//! The character unlock's rules: who is locked, the bytes of a new character, and adding
//! characters to a save. Also changing a save while the servers run (`AfterKick`), which Potential
//! and Loadout share.

const std = @import("std");
const protobuf = @import("protobuf.zig");
const savefile = @import("savefile.zig");
const items = @import("items.zig");
const names_mod = @import("names.zig");
const players = @import("players.zig");
const layout_mod = @import("layout.zig");
const catalog = @import("catalog.zig");
const servers = @import("servers.zig");
const words = @import("words.zig");
const ctl = @import("ctl.zig");
const builder = @import("builder.zig");
const Events = @import("events.zig").Events;
const swap = @import("swap.zig");
const Names = names_mod.Names;

pub const Context = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    layout: layout_mod.Layout,
    events: Events,
    /// Unix seconds, for the backup's name.
    now: i64,
    /// The installed version.
    selection: catalog.Entry,
};

/// What `look` and `add` check a save against.
pub const Facts = struct { tables: items.Lists, names: Names };

pub fn facts(ctx: Context) !Facts {
    var root = try std.Io.Dir.cwd().openDir(ctx.io, ctx.layout.root, .{});
    defer root.close(ctx.io);
    const names = try names_mod.saved(ctx.allocator, ctx.io, root);
    const source = try ctx.layout.serverCode(ctx.allocator, ctx.io, ctx.selection);
    return .{ .tables = try items.load(ctx.allocator, ctx.io, source, names), .names = names };
}

/// What a player's save needs, as plain data.
pub const Look = union(enum) {
    no_save,
    /// It has no character list: the server fills one in at the next login.
    server_fills,
    unreadable: anyerror,
    /// Someone is locked, and the save holds character data this build doesn't know (the field).
    format_changed: u32,
    ready: struct { save: savefile.Save, locked: []const u32 },
};

pub const Read = union(enum) {
    no_save,
    unreadable: anyerror,
    found: Found,
};

pub const Found = struct { bytes: []const u8, save: savefile.Save };

pub fn readSave(ctx: Context, uid: u32) !Read {
    const bytes = loadSave(ctx, uid) catch |err| switch (err) {
        error.FileNotFound => return .no_save,
        error.OutOfMemory => return err,
        else => return .{ .unreadable = err },
    };
    const save = savefile.parse(ctx.allocator, bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.Malformed => return .{ .unreadable = err },
    };
    return .{ .found = .{ .bytes = bytes, .save = save } };
}

fn loadSave(ctx: Context, uid: u32) anyerror![]u8 {
    var data = try std.Io.Dir.cwd().openDir(ctx.io, try ctx.layout.path(ctx.allocator, &.{"data"}), .{});
    defer data.close(ctx.io);
    return savefile.load(ctx.allocator, ctx.io, data, uid);
}

/// Only `OutOfMemory` is an error. An unknown field counts only when someone is locked, so a
/// save isn't warned about at every update when there's nobody to add.
pub fn look(ctx: Context, known: Facts, uid: u32) !Look {
    const found = switch (try readSave(ctx, uid)) {
        .no_save => return .no_save,
        .unreadable => |err| return .{ .unreadable = err },
        .found => |f| f,
    };
    if (!found.save.has_characters) return .server_fills;
    const locked = try lockedIn(ctx.allocator, known.tables, found.save);
    if (found.save.unknown_character_field) |field| if (locked.len > 0) return .{ .format_changed = field };
    return .{ .ready = .{ .save = found.save, .locked = locked } };
}

// Said by `add` as a failure and by the offer as a warning; the window's unlock says them too, before
// its kick.
pub const cant_read = "Can't read UID {d}'s save, so ZZZPSTools can't tell if any characters are missing from it. It's as it was.";
pub const format_changed = "UID {d}'s save holds character data this ZZZPSTools doesn't know, so the save format may have changed. Nothing was added, and the save is as it was. A newer ZZZPSTools may be able to.";
// Said by `add`, and by the window's unlock before its kick.
pub const no_save_text = "UID {d} has no save yet, so there's nothing to add to. Log in once with that account, then close the game.";
pub const server_fills_text = "UID {d}'s save has no character list, so the server fills it in at the next login. There's nothing to add.";

/// `ids` without repeats, in order, so a save never gets two entries for one character.
fn distinct(allocator: std.mem.Allocator, ids: []const u32) ![]const u32 {
    var out: std.ArrayList(u32) = .empty;
    for (ids) |id| {
        if (std.mem.indexOfScalar(u32, out.items, id) == null) try out.append(allocator, id);
    }
    return out.items;
}

/// Whether `ids` can be added to `save`: each is in this build's list, and none is in it already. The
/// first that can't is said as a failure and is error.Reported. `add` checks it, and the window's
/// unlock does before its kick.
pub fn checkIds(ctx: Context, known: Facts, uid: u32, save: savefile.Save, ids: []const u32) !void {
    for (ids) |id| {
        if (!inTable(known.tables, id)) {
            ctx.events.say(.failure, "Character {d} isn't in this build's list of characters, so it can't be added to a save.", .{id});
            return error.Reported;
        }
        if (save.character(id) != null) {
            ctx.events.say(.failure, "{s} is already in UID {d}'s save.", .{ try nameList(ctx.allocator, known.names, &.{id}), uid });
            return error.Reported;
        }
    }
}

/// Appends a new entry for each of `wanted` to the player's save, after backing it up. A repeated
/// ID counts once, and an empty list changes and says nothing. The caller holds `run.lock` with
/// the servers stopped; while they run it's `addAfterKick`. Every refusal is said, returns
/// `error.Reported`, and leaves the save and `backups\` as they were.
pub fn add(ctx: Context, known: Facts, uid: u32, wanted: []const u32) !void {
    const ids = try distinct(ctx.allocator, wanted);
    if (ids.len == 0) return;
    const list = try nameList(ctx.allocator, known.names, ids);
    const bytes = try withAdded(ctx, known, uid, try readSave(ctx, uid), ids);
    sayAdded(ctx.events, uid, ids.len, list, try replaceSave(ctx, uid, bytes));
}

/// The save `on_disk` with a new entry for each of `ids`, which has no repeats. A save that can't
/// take them is said, and is error.Reported.
fn withAdded(ctx: Context, known: Facts, uid: u32, on_disk: Read, ids: []const u32) ![]const u8 {
    const events = ctx.events;
    const found = switch (on_disk) {
        .no_save => {
            events.say(.failure, no_save_text, .{uid});
            return error.Reported;
        },
        .unreadable => |err| {
            events.note("save read: {s}", .{@errorName(err)});
            events.say(.failure, cant_read, .{uid});
            return error.Reported;
        },
        .found => |f| f,
    };
    if (!found.save.has_characters) {
        events.say(.failure, server_fills_text, .{uid});
        return error.Reported;
    }
    if (found.save.unknown_character_field != null) {
        events.say(.failure, format_changed, .{uid});
        return error.Reported;
    }
    try checkIds(ctx, known, uid, found.save, ids);

    const start = known.names.newCharacter();
    const entries = try ctx.allocator.alloc([]const u8, ids.len);
    for (ids, entries) |id, *entry| entry.* = try newEntry(ctx.allocator, id, (try known.tables.potentialOf(ctx.allocator, id)).len, start);
    const bytes = try appended(ctx.allocator, found.bytes, entries);
    const check = try savefile.parse(ctx.allocator, bytes);
    if (check.characters.len != found.save.characters.len + ids.len) return error.Malformed;
    for (found.save.characters, check.characters[0..found.save.characters.len]) |old, now| if (old.id != now.id) return error.Malformed;
    for (ids, check.characters[found.save.characters.len..]) |id, now| if (id != now.id) return error.Malformed;
    if (!start.checked(ctx.selection.client_version)) events.note("new-character start values haven't been rechecked for {s}; going ahead", .{ctx.selection.client_version});
    return bytes;
}

/// `list` names the `count` that were added. It's made before the save is written, so nothing can
/// fail after that.
fn sayAdded(events: Events, uid: u32, count: usize, list: []const u8, backup: []const u8) void {
    events.say(.success, "Added {s} to UID {d}'s save. {s} show the next time UID {d} logs in. The save before this is in backups\\{s}.", .{ list, uid, if (count == 1) "It'll" else "They'll", uid, backup });
}

/// Backs the player's save up (`players.backupSave`), writes `bytes` to a new file, swaps it in and
/// reads it back. Returns the backup's name. A save that doesn't read back as written is said here,
/// since only this knows the backup's name, and is error.Reported.
pub fn replaceSave(ctx: Context, uid: u32, bytes: []const u8) ![]const u8 {
    const events = ctx.events;
    var data = try std.Io.Dir.cwd().openDir(ctx.io, try ctx.layout.path(ctx.allocator, &.{"data"}), .{});
    defer data.close(ctx.io);
    var root = try std.Io.Dir.cwd().openDir(ctx.io, ctx.layout.root, .{});
    defer root.close(ctx.io);
    var backups = try root.createDirPathOpen(ctx.io, "backups", .{});
    defer backups.close(ctx.io);
    const backup = try players.backupSave(ctx.allocator, ctx.io, data, backups, uid, ctx.now);

    const path = try players.savePath(ctx.allocator, uid);
    var atomic = try data.createFileAtomic(ctx.io, path, .{ .replace = true });
    defer atomic.deinit(ctx.io);
    try atomic.file.writeStreamingAll(ctx.io, bytes);
    try atomic.file.sync(ctx.io);
    try swap.replace(ctx.io, &atomic);

    // The swap has happened, so a file that can't be read back is said, not just failed.
    const back = savefile.load(ctx.allocator, ctx.io, data, uid) catch |err| blk: {
        events.note("save read-back: {s}", .{@errorName(err)});
        break :blk "";
    };
    if (!std.mem.eql(u8, back, bytes)) {
        events.say(.failure, "UID {d}'s save didn't read back as written. The save before this is in backups\\{s}, and ZZZPSTools import-save puts it back.", .{ uid, backup });
        return error.Reported;
    }
    return backup;
}

/// `add` for a player on running servers, until the save has them for good (`AfterKick`). Every
/// refusal is said and returns `error.Reported`.
pub fn addAfterKick(ctx: Context, known: Facts, runner: builder.Runner, uid: u32, wanted: []const u32) !void {
    const ids = try distinct(ctx.allocator, wanted);
    if (ids.len == 0) return;
    const list = try nameList(ctx.allocator, known.names, ids);
    var saves: AfterKick = .{ .ctx = ctx, .runner = runner, .uid = uid };
    addEach(&saves, known, ids) catch |err| switch (err) {
        error.NeverSettled => {
            ctx.events.say(.warning, "UID {d}'s save is still being written, so nothing was added. Try again in a moment.", .{uid});
            return error.Reported;
        },
        else => return err,
    };
    sayAdded(ctx.events, uid, ids.len, list, saves.backup.?);
}

/// One that's in the save before anything was written is refused, as `add` does; after that, being
/// in it is what's asked for.
fn addEach(saves: *AfterKick, known: Facts, ids: []const u32) !void {
    while (true) {
        const on_disk = try saves.next();
        const missing = if (saves.backup == null) ids else try notIn(saves.ctx.allocator, on_disk, ids);
        if (missing.len == 0) return;
        try saves.write(try withAdded(saves.ctx, known, saves.uid, on_disk, missing));
    }
}

/// Those of `ids` the save `on_disk` doesn't have.
fn notIn(allocator: std.mem.Allocator, on_disk: Read, ids: []const u32) ![]const u32 {
    if (on_disk != .found) return ids;
    var out: std.ArrayList(u32) = .empty;
    for (ids) |id| if (on_disk.found.save.character(id) == null) try out.append(allocator, id);
    return out.items;
}

/// A UID no player has: the servers number them from 666 (`base_player_uid`).
const nobody: u32 = 1;

/// How often a change is made before it's given up. Each time, a login got in before it.
const most_writes = 3;

/// Changing a player's save while the servers run. They keep it in memory while the player is in the
/// game and write it over the file when they leave, so a change goes in after a kick. Someone who is
/// back in before it's written has the save from before it, and the server writes that back later: the
/// change is only in for good once a save that `next` gives has it. So a caller asks `next`, stops
/// when its change is there, or else writes it with `write` and asks `next` again.
pub const AfterKick = struct {
    ctx: Context,
    runner: builder.Runner,
    uid: u32,
    /// The last `write`'s backup: the save from right before it.
    backup: ?[]const u8 = null,
    writes: usize = 0,
    /// The server has taken a command, so it was there.
    answered: bool = false,

    /// Kicks the player and gives the save the server then wrote. It answers a kick before it writes,
    /// but does one thing at a time, so its answer to a second one, for nobody, means the save is
    /// whole. That there's nobody to kick is an answer too, though today's servers take any UID. A
    /// refused kick is explained (`ctl.explain`) and is error.Reported. A save that can't be
    /// read by then, or lacks the character list every online player's has, is error.NeverSettled,
    /// unsaid: each caller says what it didn't do.
    pub fn next(self: *AfterKick) !Read {
        const ctx = self.ctx;
        for ([_]u32{ self.uid, nobody }) |who| switch (try ctl.kick(kickContext(ctx, self.runner), who)) {
            .ok, .not_logged_in => self.answered = true,
            else => |outcome| {
                // It was there a moment ago, so it has stopped, and it writes every save before it does.
                if (outcome == .no_server and self.answered) break;
                ctl.explain(ctx.events, outcome, self.uid);
                return error.Reported;
            },
        };
        const on_disk = try readSave(ctx, self.uid);
        switch (on_disk) {
            .no_save => {},
            .unreadable => |err| {
                ctx.events.note("save read after the kick: {s}", .{@errorName(err)});
                return error.NeverSettled;
            },
            .found => |found| if (!found.save.has_characters) {
                ctx.events.note("save read after the kick: no character list", .{});
                return error.NeverSettled;
            },
        }
        return on_disk;
    }

    /// `replaceSave` on the save `next` gave, keeping the backup's name. error.NeverSettled, with
    /// nothing written, once it has done that `most_writes` times.
    pub fn write(self: *AfterKick, bytes: []const u8) !void {
        if (self.writes == most_writes) return error.NeverSettled;
        if (self.writes > 0) self.ctx.events.note("UID {d} was back in the game before the change was written, so it's made again", .{self.uid});
        self.backup = try replaceSave(self.ctx, self.uid, bytes);
        self.writes += 1;
    }
};

fn kickContext(ctx: Context, runner: builder.Runner) ctl.Context {
    return .{ .allocator = ctx.allocator, .io = ctx.io, .layout = ctx.layout, .runner = runner, .selection = ctx.selection };
}

/// Asks each player with a save and someone locked. A problem here is said and the next player
/// goes on: it never fails the command it follows. Only `OutOfMemory` and a question's own
/// errors (Ctrl+C, the input ending) are returned.
pub fn offerAll(ctx: Context) !void {
    const known = (try knownFacts(ctx)) orelse return;
    const list = servers.accounts(ctx.allocator, ctx.io, ctx.layout, ctx.selection) catch |err| {
        if (err == error.OutOfMemory) return err;
        ctx.events.say(.warning, "Can't read the list of accounts, so saves weren't checked for new characters.", .{});
        words.reason(ctx.events, err, null);
        return;
    };
    for (list) |player| {
        if (player.save == null) continue;
        try offerPlayer(ctx, known, player.uid);
    }
}

/// `offerAll` for one player.
pub fn offerOne(ctx: Context, uid: u32) !void {
    const known = (try knownFacts(ctx)) orelse return;
    try offerPlayer(ctx, known, uid);
}

/// Null, after a note, when there's nothing to check saves against.
fn knownFacts(ctx: Context) !?Facts {
    const known = facts(ctx) catch |err| {
        if (err == error.OutOfMemory) return err;
        ctx.events.note("new characters: can't read this build's server source, so saves weren't checked ({s})", .{@errorName(err)});
        return null;
    };
    if (known.tables.characters.len == 0) {
        ctx.events.note("new characters: no character list in this build's server source, so saves weren't checked", .{});
        return null;
    }
    return known;
}

fn offerPlayer(ctx: Context, known: Facts, uid: u32) !void {
    const events = ctx.events;
    switch (try look(ctx, known, uid)) {
        .no_save, .server_fills => {},
        .unreadable => |err| {
            events.say(.warning, cant_read, .{uid});
            words.reason(events, err, null);
        },
        .format_changed => events.say(.warning, format_changed, .{uid}),
        .ready => |ready| {
            if (ready.locked.len == 0) return;
            // The work that led here is done; a Cancel in the window is only a No.
            events.hint(.cancel_is_no);
            if (!try events.prompter.yesNo(try question(ctx.allocator, uid, known.names, ready.locked), true)) return;
            add(ctx, known, uid, ready.locked) catch |err| switch (err) {
                error.Reported => {},
                error.OutOfMemory => return err,
                else => {
                    events.say(.warning, "Couldn't add {s} to UID {d}'s save, so it's as it was. Another program may have it open. You'll be asked again after the next update to a new build, or the next import.", .{ try nameList(ctx.allocator, known.names, ready.locked), uid });
                    words.reason(events, err, null);
                },
            };
        },
    }
}

fn inTable(tables: items.Lists, id: u32) bool {
    for (tables.characters) |item| if (item.id == id) return true;
    return false;
}

/// The characters the server unlocks for a new player that this save doesn't hold, in table order.
pub fn lockedIn(allocator: std.mem.Allocator, tables: items.Lists, save: savefile.Save) ![]const u32 {
    var out: std.ArrayList(u32) = .empty;
    for (tables.characters) |item| {
        if (save.character(item.id) == null and std.mem.indexOfScalar(u32, out.items, item.id) == null) try out.append(allocator, item.id);
    }
    return out.items;
}

/// One character entry as the server writes it, without its own tag and length. Every value is
/// written, even a 0, so the game reads back exactly what the server would have saved.
pub fn newEntry(allocator: std.mem.Allocator, id: u32, potential_rows: usize, start: names_mod.NewCharacter) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try protobuf.appendNumber(&out, allocator, 1, id);
    try protobuf.appendNumber(&out, allocator, 2, start.level);
    try protobuf.appendNumber(&out, allocator, 3, 0);
    try protobuf.appendNumber(&out, allocator, 4, start.rank);
    try protobuf.appendNumber(&out, allocator, 5, start.mindscape);
    try protobuf.appendNumber(&out, allocator, 6, 0);
    try protobuf.appendNumber(&out, allocator, 7, 0);
    for (start.skill_levels) |level| try protobuf.appendNumber(&out, allocator, 8, level);
    try protobuf.appendNumber(&out, allocator, 9, 0);
    try protobuf.appendNumber(&out, allocator, 12, 0);
    try protobuf.appendNumber(&out, allocator, 13, 0);
    try protobuf.appendNumber(&out, allocator, 14, 0);
    try protobuf.appendNumber(&out, allocator, 16, start.show_weapon);
    try protobuf.appendNumber(&out, allocator, 10, 0);
    for (0..6) |_| try protobuf.appendNumber(&out, allocator, 11, 0);
    try protobuf.appendNumber(&out, allocator, 15, if (potential_rows == 0) start.no_potential else potential_rows);
    return out.items;
}

/// `bytes` with each entry added at the end of the character section (field 2), whose length is
/// updated. Everything else is copied as it was.
pub fn appended(allocator: std.mem.Allocator, bytes: []const u8, entries: []const []const u8) ![]u8 {
    const section = try characterSection(bytes);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(allocator, bytes[0..section.tag_end]);
    var added: usize = 0;
    for (entries) |entry| added += tagAndLength(1, entry.len) + entry.len;
    try protobuf.appendVarint(&out, allocator, section.payload.len + added);
    try out.appendSlice(allocator, section.payload);
    for (entries) |entry| try protobuf.appendMessage(&out, allocator, 1, entry);
    try out.appendSlice(allocator, bytes[section.end..]);
    return out.items;
}

/// Where a save's character section (field 2) is: `bytes[0..tag_end]` runs up to its length,
/// which is rewritten when it changes, `payload` is what it holds, and `bytes[end..]` follows it.
pub const Section = struct { tag_end: usize, payload: []const u8, end: usize };

/// error.Malformed when there's no character section, or two.
pub fn characterSection(bytes: []const u8) !Section {
    var reader: protobuf.Reader = .{ .bytes = bytes };
    var found: ?struct { start: usize, end: usize, payload: []const u8 } = null;
    while (true) {
        const start = reader.at;
        const item = (try reader.next()) orelse break;
        if (item.number != 2) continue;
        if (found != null) return error.Malformed;
        const payload = switch (item.value) {
            .bytes => |b| b,
            else => return error.Malformed,
        };
        found = .{ .start = start, .end = reader.at, .payload = payload };
    }
    const section = found orelse return error.Malformed;
    // The tag is kept as it was; only the length after it is rewritten.
    var tag: protobuf.Reader = .{ .bytes = bytes, .at = section.start };
    _ = try tag.varint();
    return .{ .tag_end = tag.at, .payload = section.payload, .end = section.end };
}

/// How many bytes a message field's tag and length take.
fn tagAndLength(number: u32, length: usize) usize {
    return varintSize(@as(u64, number) << 3 | 2) + varintSize(length);
}

fn varintSize(value: u64) usize {
    var size: usize = 1;
    var rest = value;
    while (rest >= 0x80) : (rest >>= 7) size += 1;
    return size;
}

/// `Ben`, `Ben and Seth`, `Anby, Ben and Seth`; an ID with no name is `Character <id>`.
pub fn nameList(allocator: std.mem.Allocator, names: Names, ids: []const u32) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (ids, 0..) |id, i| {
        if (i > 0) try out.appendSlice(allocator, if (i == ids.len - 1) " and " else ", ");
        if (names.character(id)) |name| {
            try out.appendSlice(allocator, name);
        } else {
            try out.print(allocator, "Character {d}", .{id});
        }
    }
    return out.items;
}

pub fn question(allocator: std.mem.Allocator, uid: u32, names: Names, ids: []const u32) ![]const u8 {
    const list = try nameList(allocator, names, ids);
    if (ids.len == 1) return std.fmt.allocPrint(allocator, "Add the new character to UID {d}'s save? ({s})", .{ uid, list });
    return std.fmt.allocPrint(allocator, "Add the {d} new characters to UID {d}'s save? ({s})", .{ ids.len, uid, list });
}

const three: items.Lists = .{ .characters = &.{ .{ .id = 1011, .label = "" }, .{ .id = 1121, .label = "" }, .{ .id = 1271, .label = "" } } };

test "who's locked is what the build would unlock minus who's in the save" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const save = try savefile.parse(a, try savefile.sample(a, .{ .characters = &.{1011} }));
    try std.testing.expectEqualSlices(u32, &.{ 1121, 1271 }, try lockedIn(a, three, save));
    const everyone = try savefile.parse(a, try savefile.sample(a, .{ .characters = &.{ 1011, 1121, 1271 } }));
    try std.testing.expectEqual(@as(usize, 0), (try lockedIn(a, three, everyone)).len);
}

test "a character repeated in the table is listed once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const twice: items.Lists = .{ .characters = &.{ .{ .id = 1011, .label = "" }, .{ .id = 1121, .label = "" }, .{ .id = 1121, .label = "" } } };
    const save = try savefile.parse(a, try savefile.sample(a, .{ .characters = &.{1011} }));
    try std.testing.expectEqualSlices(u32, &.{1121}, try lockedIn(a, twice, save));
}

// Review Focus 4.
test "a character this build doesn't know stays in the save and counts for nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try savefile.sample(a, .{ .characters = &.{ 1011, 9991 } });
    const locked = try lockedIn(a, three, try savefile.parse(a, bytes));
    try std.testing.expectEqualSlices(u32, &.{ 1121, 1271 }, locked);
    const after = try savefile.parse(a, try appended(a, bytes, &.{try newEntry(a, 1121, 0, .{})}));
    try std.testing.expectEqual(@as(u32, 9991), after.characters[1].id);
    try std.testing.expectEqual(@as(u32, 1121), after.characters[2].id);
}

test "a new character's entry is byte for byte what the server would write" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualSlices(u8, &.{
        0x08, 0xF3, 0x07, 0x10, 0x3C, 0x18, 0, 0x20, 6, 0x28, 0, 0x30, 0, 0x38, 0,
        0x40, 12, 0x40, 12, 0x40, 12, 0x40, 12, 0x40, 12, 0x40, 7, 0x40, 12,
        0x48, 0, 0x60, 0, 0x68, 0, 0x70, 0, 0x80, 0x01, 0, 0x50, 0,
        0x58, 0, 0x58, 0, 0x58, 0, 0x58, 0, 0x58, 0, 0x58, 0,
        0x78, 0xFF, 0x01,
    }, try newEntry(a, 1011, 0, .{}));
}

test "Potential: 255 with none, otherwise one per row of the table" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const with = try newEntry(a, 1991, 6, .{});
    try std.testing.expectEqualSlices(u8, &.{ 0x78, 6 }, with[with.len - 2 ..]);
    const without = try newEntry(a, 1991, 0, .{});
    try std.testing.expectEqualSlices(u8, &.{ 0x78, 0xFF, 0x01 }, without[without.len - 3 ..]);
}

test "the start values come from the data" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entry = try newEntry(a, 1011, 0, .{ .mindscape = 6, .level = 50 });
    try std.testing.expect(std.mem.indexOf(u8, entry, &.{ 0x28, 6 }) != null);
    try std.testing.expect(std.mem.indexOf(u8, entry, &.{ 0x10, 50 }) != null);
}

test "the section's length grows a byte when it has to, and nothing else moves" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]usize{ 121, 122, 127, 128, 16376, 16377, 16383, 16384 }) |size| {
        var before: std.ArrayList(u8) = .empty;
        try before.appendSlice(a, &.{ 0x0A, 0x01, 0x07 });
        const payload = try a.alloc(u8, size);
        @memset(payload, 0x5A);
        try protobuf.appendMessage(&before, a, 2, payload);
        try before.appendSlice(a, &.{ 0x1A, 0x01, 0x09, 0x9A, 0x06, 0x01, 0x7F });

        var expected: std.ArrayList(u8) = .empty;
        try expected.appendSlice(a, &.{ 0x0A, 0x01, 0x07, 0x12 });
        try protobuf.appendVarint(&expected, a, size + 5);
        try expected.appendSlice(a, payload);
        try expected.appendSlice(a, &.{ 0x0A, 0x03, 'n', 'e', 'w' });
        try expected.appendSlice(a, &.{ 0x1A, 0x01, 0x09, 0x9A, 0x06, 0x01, 0x7F });

        try std.testing.expectEqualSlices(u8, expected.items, try appended(a, before.items, &.{"new"}));
    }
}

test "a whole save keeps everything else, and the new entries read back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = try savefile.sample(a, .{});
    const after = try savefile.parse(a, try appended(a, before, &.{ try newEntry(a, 1271, 0, .{}), try newEntry(a, 1991, 2, .{}) }));
    try std.testing.expectEqual(@as(usize, 4), after.characters.len);
    try std.testing.expect(after.unknown_character_field == null);
    try std.testing.expectEqual(@as(u32, 0), after.character(1271).?.talents);
    try std.testing.expectEqual(@as(u32, 60), after.character(1271).?.level);
    try std.testing.expectEqual(@as(u32, 2), after.character(1991).?.awake_material_count);
    try std.testing.expectEqual(@as(usize, 2), after.w_engines.len);
    try std.testing.expectEqual(@as(usize, 1), after.discs.len);
}

test "a Kaysanrooms save with a picked form and key bindings takes new characters, keeping both" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = try savefile.sample(a, .{
        .characters = &.{ 1011, 1501 },
        .extra_in_character = &.{ 0x88, 0x01, 0xDE, 0x0B },
        .extra_top = &.{ 0x62, 0x04, 0x08, 0x01, 0x12, 0x00 },
    });
    const world = try withSaves(a, &.{before});
    defer world.deinit();
    var recorder: Recorder = .init(a, &.{});
    const ctx = try context(world, &recorder);
    const known = try facts(ctx);
    try add(ctx, known, 666, &.{1991});
    const written = try saveOf(world, 666);
    const after = try savefile.parse(a, written);
    try std.testing.expect(after.unknown_character_field == null);
    try std.testing.expectEqual(@as(u32, 1502), after.character(1501).?.cur_form_id);
    try std.testing.expect(after.character(1991) != null);
    try std.testing.expect((try savefile.topFields(written)) & (@as(u64, 1) << 12) != 0);
}

test "a save with no section 2, or two, isn't appended to" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.Malformed, appended(a, try savefile.sample(a, .{ .characters = null }), &.{"new"}));
    try std.testing.expectError(error.Malformed, appended(a, &.{ 0x12, 0x00, 0x12, 0x00 }, &.{"new"}));
}

test "the question names who's missing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try names_mod.parse(a, names_mod.built_in);
    try std.testing.expectEqualStrings("Add the 2 new characters to UID 666's save? (Ben and Seth)", try question(a, 666, names, &.{ 1121, 1271 }));
    try std.testing.expectEqualStrings("Add the new character to UID 667's save? (Seth)", try question(a, 667, names, &.{1271}));
    try std.testing.expectEqualStrings("Add the 3 new characters to UID 666's save? (Anby, Ben and Seth)", try question(a, 666, names, &.{ 1011, 1121, 1271 }));
    try std.testing.expectEqualStrings("Add the new character to UID 666's save? (Character 1991)", try question(a, 666, names, &.{1991}));
}

const setup = @import("setup.zig");
const state_mod = @import("state.zig");
const testing = @import("testing.zig");
const win = @import("win.zig");
const Recorder = @import("events.zig").Recorder;
const World = setup.World;

/// An installed world whose first source holds the sample tables, and one account per entry,
/// each with that save (none for a null). It and the helpers below are shared with
/// potential.zig's tests.
pub fn withSaves(allocator: std.mem.Allocator, saves: []const ?[]const u8) !*World {
    return withSavesFrom(allocator, saves, true);
}

/// `withSaves` on `source`: a Battle-stats install as `withSaves` makes, or a Kaysanrooms one,
/// whose tables are in `server\` of its source.
pub fn withSavesOn(allocator: std.mem.Allocator, saves: []const ?[]const u8, source: catalog.Source) !*World {
    if (source == .battlestats) return withSaves(allocator, saves);
    const world = try withSavesFrom(allocator, saves, false);
    const io = std.testing.io;
    const selection = testing.kaysanEntry(source);
    const layout: layout_mod.Layout = .{ .root = world.root };
    var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
    defer root.close(io);
    var current = try world.state();
    current.active = .{ .folder = try layout_mod.buildFolder(allocator, selection), .selection = selection };
    try state_mod.save(io, root, current);
    const code = try layout.serverCode(allocator, io, selection);
    try items.writeSampleSource(io, std.Io.Dir.cwd(), code);
    var dir = try std.Io.Dir.cwd().openDir(io, code, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "rmctl/src/cli.zig", .data = items.kaysan_cli });
    return world;
}

/// `withSaves`, or with no tables in the server source when `sample_source` is false.
fn withSavesFrom(allocator: std.mem.Allocator, saves: []const ?[]const u8, sample_source: bool) !*World {
    const io = std.testing.io;
    const world = try World.init(allocator);
    _ = try world.installed();
    const selection = (try world.state()).active.?.selection;
    const layout: layout_mod.Layout = .{ .root = world.root };
    if (sample_source) try items.writeSampleSource(io, std.Io.Dir.cwd(), try layout.serverSource(allocator, io, selection));
    try world.tmp.dir.createDirPath(io, "ZZZPSTools/data");
    var data = try world.tmp.dir.openDir(io, "ZZZPSTools/data", .{});
    defer data.close(io);
    const accounts = try allocator.alloc(u64, saves.len);
    for (accounts, 1..) |*account, id| account.* = id;
    // `passwd` has room for a few names; the rest of the accounts are unnamed.
    try players.writeSample(io, data, accounts, &.{"tester"});
    for (saves, 0..) |save, index| {
        if (save) |bytes| try data.writeFile(io, .{ .sub_path = try players.savePath(allocator, @intCast(666 + index)), .data = bytes });
    }
    return world;
}

pub fn context(world: *World, recorder: *Recorder) !Context {
    return .{
        .allocator = world.allocator,
        .io = std.testing.io,
        .layout = .{ .root = world.root },
        .events = recorder.events(),
        .now = world.now,
        .selection = (try world.state()).active.?.selection,
    };
}

fn savePathOf(world: *World, uid: u32) ![]const u8 {
    return world.at(try std.fmt.allocPrint(world.allocator, "ZZZPSTools/data/Persistent/LocalStorage/USD_{d}.bin", .{uid}));
}

pub fn read(world: *World, name: []const u8) ![]const u8 {
    return world.tmp.dir.readFileAlloc(std.testing.io, name, world.allocator, .limited(1024 * 1024));
}

pub fn saveOf(world: *World, uid: u32) ![]const u8 {
    return read(world, try std.fmt.allocPrint(world.allocator, "ZZZPSTools/data/Persistent/LocalStorage/USD_{d}.bin", .{uid}));
}

test "a look says what a save needs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withSaves(a, &.{ try savefile.sample(a, .{ .characters = &.{1011} }), try savefile.sample(a, .{ .characters = null }), "imported save", try savefile.sample(a, .{ .extra_in_character = &.{ 0xA0, 0x06, 0x01 } }), null });
    defer world.deinit();
    var recorder: Recorder = .init(a, &.{});
    const ctx = try context(world, &recorder);
    const known = try facts(ctx);
    try std.testing.expectEqualSlices(u32, &.{1991}, (try look(ctx, known, 666)).ready.locked);
    try std.testing.expect(try look(ctx, known, 667) == .server_fills);
    try std.testing.expect(try look(ctx, known, 668) == .unreadable);
    try std.testing.expectEqual(@as(u32, 100), (try look(ctx, known, 669)).format_changed);
    try std.testing.expect(try look(ctx, known, 670) == .no_save);
}

test "adding backs up first, appends, and says so" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = try savefile.sample(a, .{ .characters = &.{1011} });
    const world = try withSaves(a, &.{before});
    defer world.deinit();
    var recorder: Recorder = .init(a, &.{});
    const ctx = try context(world, &recorder);
    const known = try facts(ctx);
    try add(ctx, known, 666, &.{1991});
    const after = try saveOf(world, 666);
    try std.testing.expectEqualSlices(u8, try appended(a, before, &.{try newEntry(a, 1991, 2, known.names.newCharacter())}), after);
    try std.testing.expectEqualSlices(u8, before, try read(world, "ZZZPSTools/backups/USD_666-2026-09-28_19-15-17.bin"));
    const added = (try savefile.parse(a, after)).character(1991).?;
    try std.testing.expectEqual(@as(u32, 0), added.talents);
    try std.testing.expectEqual(@as(u32, 60), added.level);
    try std.testing.expectEqual(@as(u32, 6), added.rank);
    try std.testing.expectEqual(@as(u32, 2), added.awake_material_count);
    try std.testing.expectEqual(@as(u32, 0), added.weapon_uid);
    try std.testing.expect(recorder.saw("success: Added Character 1991 to UID 666's save. It'll show the next time UID 666 logs in. The save before this is in backups\\USD_666-2026-09-28_19-15-17.bin."));
}

test "adding on a build nobody has rechecked goes ahead, and notes it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withSaves(a, &.{try savefile.sample(a, .{ .characters = &.{1011} })});
    defer world.deinit();
    var recorder: Recorder = .init(a, &.{});
    const ctx = try context(world, &recorder);
    const known = try facts(ctx);
    // The test world's build is CNBetaWin3.3.4; the data was checked on CNBetaWin3.4.2.
    try add(ctx, known, 666, &.{1991});
    try std.testing.expect((try savefile.parse(a, try saveOf(world, 666))).character(1991) != null);
    try std.testing.expect(recorder.noted("haven't been rechecked for CNBetaWin3.3.4"));
}

test "the unlock on Kaysanrooms reads its list from server\\ and adds to the save in data\\" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]catalog.Source{ .kaysanrooms, .kaysanrooms_no_voices }) |source| {
        const before = try savefile.sample(a, .{ .characters = &.{1011} });
        const world = try withSavesOn(a, &.{before}, source);
        defer world.deinit();
        var recorder: Recorder = .init(a, &.{});
        const ctx = try context(world, &recorder);
        try std.testing.expectEqual(source, ctx.selection.source);
        const known = try facts(ctx);
        // The sample list without 1011, which the save has.
        const locked = (try look(ctx, known, 666)).ready.locked;
        try std.testing.expectEqualSlices(u32, &.{1991}, locked);
        try add(ctx, known, 666, locked);
        const saved = try savefile.parse(a, try saveOf(world, 666));
        try std.testing.expect(saved.character(1011) != null and saved.character(1991) != null);
        try std.testing.expect(world.exists("ZZZPSTools/backups"));
        try std.testing.expect(!world.exists("ZZZPSTools/sources/battlestats-0.1.x-99b9293b9595"));
    }
}

test "adding refuses an ID outside the table or already there, and writes nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = try savefile.sample(a, .{ .characters = &.{1011} });
    const world = try withSaves(a, &.{before});
    defer world.deinit();
    var recorder: Recorder = .init(a, &.{});
    const ctx = try context(world, &recorder);
    const known = try facts(ctx);
    for ([_]u32{ 5, 1502, 2011, 1011 }) |id| {
        try std.testing.expectError(error.Reported, add(ctx, known, 666, &.{id}));
    }
    // One bad ID among good ones refuses the lot.
    try std.testing.expectError(error.Reported, add(ctx, known, 666, &.{ 1991, 5 }));
    try std.testing.expect(recorder.saw("failure: Character 1502 isn't in this build's list of characters, so it can't be added to a save."));
    try std.testing.expect(recorder.saw("failure: Anby is already in UID 666's save."));
    try std.testing.expectEqualSlices(u8, before, try saveOf(world, 666));
    try std.testing.expect(!world.exists("ZZZPSTools/backups"));
}

test "adding refuses a save with an unknown field, no character list, or none at all, and writes nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const unknown = try savefile.sample(a, .{ .extra_in_character = &.{ 0xA0, 0x06, 0x01 } });
    const no_list = try savefile.sample(a, .{ .characters = null });
    const world = try withSaves(a, &.{ unknown, no_list, null, "imported save" });
    defer world.deinit();
    var recorder: Recorder = .init(a, &.{});
    const ctx = try context(world, &recorder);
    const known = try facts(ctx);
    for ([_]u32{ 666, 667, 668, 669 }) |uid| try std.testing.expectError(error.Reported, add(ctx, known, uid, &.{1991}));
    try std.testing.expect(recorder.saw("failure: UID 666's save holds character data this ZZZPSTools doesn't know, so the save format may have changed. Nothing was added, and the save is as it was. A newer ZZZPSTools may be able to."));
    try std.testing.expect(recorder.saw("failure: UID 667's save has no character list, so the server fills it in at the next login. There's nothing to add."));
    try std.testing.expect(recorder.saw("failure: UID 668 has no save yet, so there's nothing to add to. Log in once with that account, then close the game."));
    try std.testing.expect(recorder.saw("failure: Can't read UID 669's save, so ZZZPSTools can't tell if any characters are missing from it. It's as it was."));
    try std.testing.expectEqualSlices(u8, unknown, try saveOf(world, 666));
    try std.testing.expectEqualSlices(u8, no_list, try saveOf(world, 667));
    try std.testing.expect(!world.exists("ZZZPSTools/data/Persistent/LocalStorage/USD_668.bin"));
    try std.testing.expectEqualStrings("imported save", try saveOf(world, 669));
    try std.testing.expect(!world.exists("ZZZPSTools/backups"));
}

test "a repeated ID in the list adds one entry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withSaves(a, &.{try savefile.sample(a, .{ .characters = &.{1011} })});
    defer world.deinit();
    var recorder: Recorder = .init(a, &.{});
    const ctx = try context(world, &recorder);
    const known = try facts(ctx);
    try add(ctx, known, 666, &.{ 1991, 1991 });
    const after = try savefile.parse(a, try saveOf(world, 666));
    try std.testing.expectEqual(@as(usize, 2), after.characters.len);
    try std.testing.expect(recorder.saw("success: Added Character 1991 to UID 666's save. It'll show the next time UID 666 logs in."));
}

test "adding no one writes nothing and says nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = try savefile.sample(a, .{ .characters = &.{1011} });
    const world = try withSaves(a, &.{before});
    defer world.deinit();
    var recorder: Recorder = .init(a, &.{});
    const ctx = try context(world, &recorder);
    const known = try facts(ctx);
    try add(ctx, known, 666, &.{});
    try add(ctx, known, 666, &.{});
    try std.testing.expectEqualSlices(u8, before, try saveOf(world, 666));
    try std.testing.expect(!world.exists("ZZZPSTools/backups"));
    try std.testing.expectEqual(@as(usize, 0), recorder.log.written().len);
}

test "a refusal to read the save notes why, for the log" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withSaves(a, &.{"imported save"});
    defer world.deinit();
    var recorder: Recorder = .init(a, &.{});
    const ctx = try context(world, &recorder);
    const known = try facts(ctx);
    try std.testing.expectError(error.Reported, add(ctx, known, 666, &.{1991}));
    try std.testing.expect(recorder.noted("save read: Malformed"));
}

test "a read-only save is added to" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withSaves(a, &.{try savefile.sample(a, .{ .characters = &.{1011} })});
    defer world.deinit();
    var recorder: Recorder = .init(a, &.{});
    const ctx = try context(world, &recorder);
    const known = try facts(ctx);
    try win.setReadOnly(a, try savePathOf(world, 666), true);
    // The backup may have kept the attribute: clear it so the temp folder can be removed.
    defer win.setReadOnly(a, world.at("ZZZPSTools/backups/USD_666-2026-09-28_19-15-17.bin") catch "", false) catch {};
    defer win.setReadOnly(a, savePathOf(world, 666) catch "", false) catch {};
    try add(ctx, known, 666, &.{1991});
    try std.testing.expect((try savefile.parse(a, try saveOf(world, 666))).character(1991) != null);
}

test "each player with someone locked gets a question, and each answer is that player's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = try savefile.sample(a, .{ .characters = &.{1011} });
    const world = try withSaves(a, &.{ old, old });
    defer world.deinit();
    var recorder: Recorder = .init(a, &.{ .{ .yes_no = true }, .{ .yes_no = false } });
    try offerAll(try context(world, &recorder));
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Add the new character to UID 666's save? (Character 1991) [yes]"));
    try std.testing.expect(recorder.asked("Add the new character to UID 667's save? (Character 1991) [yes]"));
    try std.testing.expect((try savefile.parse(a, try saveOf(world, 666))).character(1991) != null);
    try std.testing.expectEqualSlices(u8, old, try saveOf(world, 667));
}

test "the new-characters question tells the window that Cancel means No" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = try savefile.sample(a, .{ .characters = &.{1011} });
    const world = try withSaves(a, &.{old});
    defer world.deinit();
    var recorder: Recorder = .init(a, &.{.{ .yes_no = false }});
    try offerOne(try context(world, &recorder), 666);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.hinted("cancel_is_no"));

    const full = try savefile.sample(a, .{ .characters = &.{ 1011, 1991 } });
    const world2 = try withSaves(a, &.{full});
    defer world2.deinit();
    var quiet: Recorder = .init(a, &.{});
    try offerOne(try context(world2, &quiet), 666);
    try std.testing.expect(!quiet.hinted("cancel_is_no"));
}

test "nobody locked, no save yet, or a save the server fills: no question and no warning" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withSaves(a, &.{
        try savefile.sample(a, .{ .characters = &.{ 1011, 1991 } }),
        null,
        try savefile.sample(a, .{ .characters = null }),
        // An unknown field, but nobody to add.
        try savefile.sample(a, .{ .characters = &.{ 1011, 1991 }, .extra_in_character = &.{ 0xA0, 0x06, 0x01 } }),
    });
    defer world.deinit();
    var recorder: Recorder = .init(a, &.{});
    try offerAll(try context(world, &recorder));
    try std.testing.expect(!recorder.asked("Add the"));
    try std.testing.expect(!recorder.saw("warning"));
}

test "with no tables to go by, saves aren't read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withSavesFrom(a, &.{"imported save"}, false);
    defer world.deinit();
    var recorder: Recorder = .init(a, &.{});
    try offerAll(try context(world, &recorder));
    try std.testing.expect(!recorder.saw("Can't read"));
    try std.testing.expect(recorder.noted("new characters:"));
}

// Review Focus 5.
test "one player's bad save doesn't stop the next" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try savefile.sample(a, .{ .characters = &.{1011} });
    const world = try withSaves(a, &.{ "imported save", try savefile.sample(a, .{ .extra_in_character = &.{ 0xA0, 0x06, 0x01 } }), good });
    defer world.deinit();
    var recorder: Recorder = .init(a, &.{.{ .yes_no = true }});
    try offerAll(try context(world, &recorder));
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("warning: Can't read UID 666's save, so ZZZPSTools can't tell if any characters are missing from it. It's as it was."));
    try std.testing.expect(recorder.saw("warning: UID 667's save holds character data this ZZZPSTools doesn't know"));
    try std.testing.expect((try savefile.parse(a, try saveOf(world, 668))).character(1991) != null);
}

// Review Focus 3.
test "a save another program holds open stays as it was, and nothing fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = try savefile.sample(a, .{ .characters = &.{1011} });
    const world = try withSaves(a, &.{old});
    defer world.deinit();
    const held = try testing.holdUndeletable(a, try savePathOf(world, 666));
    defer testing.release(held);
    var recorder: Recorder = .init(a, &.{.{ .yes_no = true }});
    try offerOne(try context(world, &recorder), 666);
    try std.testing.expect(recorder.saw("warning: Couldn't add Character 1991 to UID 666's save, so it's as it was. Another program may have it open. You'll be asked again after the next update to a new build, or the next import."));
    try std.testing.expectEqualSlices(u8, old, try saveOf(world, 666));
}

test "offering to one player leaves the others alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = try savefile.sample(a, .{ .characters = &.{1011} });
    const world = try withSaves(a, &.{ old, old });
    defer world.deinit();
    var recorder: Recorder = .init(a, &.{.{ .yes_no = true }});
    try offerOne(try context(world, &recorder), 667);
    try std.testing.expect(recorder.finished());
    try std.testing.expectEqualSlices(u8, old, try saveOf(world, 666));
    try std.testing.expect((try savefile.parse(a, try saveOf(world, 667))).character(1991) != null);
}

/// The game server behind a `FakeCtl`, as far as one player's save goes. It answers a kick before it
/// has written their save: half of it is in the file by then, and the rest before the next command is
/// taken. Someone who logs in gets the save as it is at that moment, and what they have in the game
/// is written over it when they leave. Shared with potential.zig's and the window's tests.
pub const GameServer = struct {
    world: *World,
    ctl: *testing.FakeCtl,
    uid: u32 = 666,
    /// The save of the player in the game; null while they aren't.
    playing: ?[]const u8 = null,
    /// After which commands they log in, counted from 1.
    logins: []const usize = &.{},
    /// How many commands it takes before the servers stop, with everyone's save written.
    stops_after: usize = std.math.maxInt(usize),
    /// A kicked player's save, only half in the file yet.
    writing: ?[]const u8 = null,

    /// What rmctl prints when no server is there.
    pub const gone = "error: receive failed: PortUnreachable\n";

    /// For `FakeCtl.on_command`.
    pub fn hook(self: *GameServer) @TypeOf(@as(testing.FakeCtl, .{ .allocator = undefined }).on_command) {
        return .{ .context = self, .call = call };
    }

    /// The player closes the game, if they're in it. What a test looks at after this is what stays.
    pub fn leave(self: *GameServer) !void {
        try self.finish();
        if (self.playing) |bytes| try writeSave(self.world, self.uid, bytes);
        self.playing = null;
    }

    fn finish(self: *GameServer) !void {
        if (self.writing) |bytes| try writeSave(self.world, self.uid, bytes);
        self.writing = null;
    }

    fn call(owner: *anyopaque) anyerror!void {
        const self: *GameServer = @ptrCast(@alignCast(owner));
        const sent = self.ctl.commands.items;
        if (sent.len > self.stops_after) {
            self.ctl.refusal = gone;
            return self.leave();
        }
        try self.finish();
        if (self.playing) |bytes| if (std.mem.eql(u8, sent[sent.len - 1], try std.fmt.allocPrint(self.ctl.allocator, "kick-player {d}", .{self.uid}))) {
            try writeSave(self.world, self.uid, bytes[0 .. bytes.len / 2]);
            self.writing = bytes;
            self.playing = null;
        };
        if (std.mem.indexOfScalar(usize, self.logins, sent.len) != null) {
            try self.finish();
            self.playing = try saveOf(self.world, self.uid);
        }
    }
};

fn writeSave(world: *World, uid: u32, bytes: []const u8) !void {
    const path = try std.fmt.allocPrint(world.allocator, "ZZZPSTools/data/Persistent/LocalStorage/USD_{d}.bin", .{uid});
    try world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
}

/// UID 666's save with 1991 added, as `add` makes it.
fn with1991(a: std.mem.Allocator, known: Facts, save: []const u8) ![]const u8 {
    return appended(a, save, &.{try newEntry(a, 1991, 2, known.names.newCharacter())});
}

const still_written = "warning: UID 666's save is still being written, so nothing was added. Try again in a moment.";

test "after a kick, the save the server wrote is the one added to" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A newer save than the file: one more character, as if the player had been playing.
    const newer = try savefile.sample(a, .{ .characters = &.{ 1011, 1121 } });
    const world = try withSaves(a, &.{try savefile.sample(a, .{ .characters = &.{1011} })});
    defer world.deinit();
    var recorder: Recorder = .init(a, &.{});
    const ctx = try context(world, &recorder);
    const known = try facts(ctx);
    var fake: testing.FakeCtl = .{ .allocator = a };
    var server: GameServer = .{ .world = world, .ctl = &fake, .playing = newer };
    fake.on_command = server.hook();
    try addAfterKick(ctx, known, fake.runner(), 666, &.{1991});
    try server.leave();
    try std.testing.expectEqualSlices(u8, try with1991(a, known, newer), try saveOf(world, 666));
    // The second command is for nobody: its answer means the save is whole.
    try std.testing.expectEqualStrings("kick-player 666", fake.commands.items[0]);
    try std.testing.expectEqualStrings("kick-player 1", fake.commands.items[1]);
    try std.testing.expectEqualSlices(u8, newer, try read(world, "ZZZPSTools/backups/USD_666-2026-09-28_19-15-17.bin"));
    try std.testing.expect(recorder.saw("success: Added Character 1991 to UID 666's save. It'll show the next time UID 666 logs in. The save before this is in backups\\USD_666-2026-09-28_19-15-17.bin."));
}

test "someone who isn't in the game is added to as well" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = try savefile.sample(a, .{ .characters = &.{1011} });
    const world = try withSaves(a, &.{before});
    defer world.deinit();
    var recorder: Recorder = .init(a, &.{});
    const ctx = try context(world, &recorder);
    const known = try facts(ctx);
    // The kick changes nothing.
    var fake: testing.FakeCtl = .{ .allocator = a };
    try addAfterKick(ctx, known, fake.runner(), 666, &.{1991});
    try std.testing.expectEqualSlices(u8, try with1991(a, known, before), try saveOf(world, 666));
    try std.testing.expect(!recorder.saw("warning"));
}

test "the first change after a move from Kaysanrooms works" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Kaysanrooms keeps the key bindings in the save (field 12), and Battle-stats leaves them out of
    // what it writes.
    const world = try withSaves(a, &.{try savefile.sample(a, .{ .characters = &.{1011}, .extra_top = &.{ 0x62, 0x04, 0x08, 0x01, 0x12, 0x00 } })});
    defer world.deinit();
    const written = try savefile.sample(a, .{ .characters = &.{1011} });
    var recorder: Recorder = .init(a, &.{});
    const ctx = try context(world, &recorder);
    const known = try facts(ctx);
    var fake: testing.FakeCtl = .{ .allocator = a };
    var server: GameServer = .{ .world = world, .ctl = &fake, .playing = written };
    fake.on_command = server.hook();
    try addAfterKick(ctx, known, fake.runner(), 666, &.{1991});
    try server.leave();
    try std.testing.expectEqualSlices(u8, try with1991(a, known, written), try saveOf(world, 666));
}

test "a save the kick leaves cut off, empty or without characters is refused, and nothing is added" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const whole = try savefile.sample(a, .{ .characters = &.{ 1011, 1121 } });
    const cases = [_]struct { []const u8, []const u8 }{
        .{ whole[0 .. whole.len / 2], "save read after the kick: Malformed" },
        .{ "", "save read after the kick: no character list" },
        .{ try savefile.sample(a, .{ .characters = null }), "save read after the kick: no character list" },
    };
    for (cases) |case| {
        const world = try withSaves(a, &.{try savefile.sample(a, .{ .characters = &.{1011} })});
        defer world.deinit();
        var recorder: Recorder = .init(a, &.{});
        const ctx = try context(world, &recorder);
        const known = try facts(ctx);
        var fake: testing.FakeCtl = .{ .allocator = a };
        var server: GameServer = .{ .world = world, .ctl = &fake, .playing = case[0] };
        fake.on_command = server.hook();
        try std.testing.expectError(error.Reported, addAfterKick(ctx, known, fake.runner(), 666, &.{1991}));
        try std.testing.expect(recorder.saw(still_written));
        try std.testing.expect(recorder.noted(case[1]));
        try std.testing.expectEqualSlices(u8, case[0], try saveOf(world, 666));
        try std.testing.expect(!world.exists("ZZZPSTools/backups"));
    }
}

test "a kick the server won't take changes nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = try savefile.sample(a, .{ .characters = &.{1011} });
    const world = try withSaves(a, &.{before});
    defer world.deinit();
    var recorder: Recorder = .init(a, &.{});
    const ctx = try context(world, &recorder);
    const known = try facts(ctx);
    var fake: testing.FakeCtl = .{ .allocator = a, .refusal = GameServer.gone };
    try std.testing.expectError(error.Reported, addAfterKick(ctx, known, fake.runner(), 666, &.{1991}));
    try std.testing.expect(recorder.saw("The game server isn't answering, so nothing was changed."));
    try std.testing.expectEqual(@as(usize, 1), fake.commands.items.len);
    try std.testing.expectEqualSlices(u8, before, try saveOf(world, 666));
    try std.testing.expect(!world.exists("ZZZPSTools/backups"));
}

test "a server that says there's nobody to kick has answered" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const newer = try savefile.sample(a, .{ .characters = &.{ 1011, 1121 } });
    // Today's servers take a kick for anyone. One that refuses it for someone who isn't in the game has still done
    // what came before: for the second command only, and for both.
    for ([_]usize{ 1, 0 }) |taken| {
        const world = try withSaves(a, &.{newer});
        defer world.deinit();
        var recorder: Recorder = .init(a, &.{});
        const ctx = try context(world, &recorder);
        const known = try facts(ctx);
        var fake: testing.FakeCtl = .{ .allocator = a, .refusal = "\x1b[31merror\x1b[0m: error: no_entry (0)\n", .ok_first = taken };
        var server: GameServer = .{ .world = world, .ctl = &fake, .playing = if (taken == 1) newer else null };
        fake.on_command = server.hook();
        try addAfterKick(ctx, known, fake.runner(), 666, &.{1991});
        try server.leave();
        try std.testing.expectEqualSlices(u8, try with1991(a, known, newer), try saveOf(world, 666));
        try std.testing.expect(!recorder.saw("warning"));
    }
}

test "servers that stop after the kick have written the save" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const newer = try savefile.sample(a, .{ .characters = &.{ 1011, 1121 } });
    const world = try withSaves(a, &.{try savefile.sample(a, .{ .characters = &.{1011} })});
    defer world.deinit();
    var recorder: Recorder = .init(a, &.{});
    const ctx = try context(world, &recorder);
    const known = try facts(ctx);
    var fake: testing.FakeCtl = .{ .allocator = a };
    var server: GameServer = .{ .world = world, .ctl = &fake, .playing = newer, .stops_after = 1 };
    fake.on_command = server.hook();
    try addAfterKick(ctx, known, fake.runner(), 666, &.{1991});
    try std.testing.expectEqualSlices(u8, try with1991(a, known, newer), try saveOf(world, 666));
    try std.testing.expect(recorder.saw("success: Added Character 1991 to UID 666's save."));
    try std.testing.expect(!recorder.saw("warning"));
}

test "a second command that fails some other way is said, and nothing is added" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const newer = try savefile.sample(a, .{ .characters = &.{ 1011, 1121 } });
    const world = try withSaves(a, &.{try savefile.sample(a, .{ .characters = &.{1011} })});
    defer world.deinit();
    var recorder: Recorder = .init(a, &.{});
    const ctx = try context(world, &recorder);
    const known = try facts(ctx);
    var fake: testing.FakeCtl = .{ .allocator = a, .refusal = "something odd happened\n", .ok_first = 1 };
    var server: GameServer = .{ .world = world, .ctl = &fake, .playing = newer };
    fake.on_command = server.hook();
    try std.testing.expectError(error.Reported, addAfterKick(ctx, known, fake.runner(), 666, &.{1991}));
    try std.testing.expect(recorder.saw("warning: The command failed:\nsomething odd happened"));
    try std.testing.expectEqualSlices(u8, newer, try saveOf(world, 666));
    try std.testing.expect(!world.exists("ZZZPSTools/backups"));
}

/// Adds 1991 to UID 666's save while the player logs in after each of `logins`' commands, then has
/// them leave: what's in the save by then is what stays.
const Gap = struct {
    world: *World,
    recorder: Recorder,
    commands: usize,
    backups: usize,
    said: anyerror!void,
    known: Facts,

    fn run(self: *Gap, a: std.mem.Allocator, before: []const u8, logins: []const usize, stops_after: usize) !void {
        self.world = try withSaves(a, &.{before});
        errdefer self.world.deinit();
        self.recorder = .init(a, &.{});
        const ctx = try context(self.world, &self.recorder);
        self.known = try facts(ctx);
        var fake: testing.FakeCtl = .{ .allocator = a };
        var server: GameServer = .{ .world = self.world, .ctl = &fake, .logins = logins, .stops_after = stops_after };
        fake.on_command = server.hook();
        self.said = addAfterKick(ctx, self.known, fake.runner(), 666, &.{1991});
        try server.leave();
        self.commands = fake.commands.items.len;
        self.backups = try backupsOf(self.world);
    }

    fn deinit(self: *Gap) void {
        self.world.deinit();
    }
};

/// How many files are in `backups\`. Shared with potential.zig's tests.
pub fn backupsOf(world: *World) !usize {
    var dir = world.tmp.dir.openDir(std.testing.io, "ZZZPSTools/backups", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer dir.close(std.testing.io);
    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(std.testing.io)) |_| count += 1;
    return count;
}

test "someone who logs in before their save is changed keeps the new character" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = try savefile.sample(a, .{ .characters = &.{1011} });
    // In right after the second command: the server has the save from before the change, and writes it
    // back when they're kicked again.
    var once: Gap = undefined;
    try once.run(a, before, &.{2}, std.math.maxInt(usize));
    defer once.deinit();
    try once.said;
    try std.testing.expectEqualSlices(u8, try with1991(a, once.known, before), try saveOf(once.world, 666));
    try std.testing.expectEqual(@as(usize, 6), once.commands);
    // Each save it was made on is in backups\, and it's said once, with the last of them.
    try std.testing.expectEqual(@as(usize, 2), once.backups);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, once.recorder.log.written(), "Added Character 1991"));
    try std.testing.expect(once.recorder.saw("The save before this is in backups\\USD_666-2026-09-28_19-15-17-2.bin."));

    // Twice in a row.
    var twice: Gap = undefined;
    try twice.run(a, before, &.{ 2, 4 }, std.math.maxInt(usize));
    defer twice.deinit();
    try twice.said;
    try std.testing.expectEqualSlices(u8, try with1991(a, twice.known, before), try saveOf(twice.world, 666));
    try std.testing.expectEqual(@as(usize, 3), twice.backups);
}

test "someone who logs in once their save is changed has the new character" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = try savefile.sample(a, .{ .characters = &.{1011} });
    // Before the second look's kick is over, and after it.
    for ([_]usize{ 3, 4 }) |login| {
        var gap: Gap = undefined;
        try gap.run(a, before, &.{login}, std.math.maxInt(usize));
        defer gap.deinit();
        try gap.said;
        try std.testing.expectEqualSlices(u8, try with1991(a, gap.known, before), try saveOf(gap.world, 666));
        try std.testing.expectEqual(@as(usize, 4), gap.commands);
        try std.testing.expectEqual(@as(usize, 1), gap.backups);
    }
}

test "someone who logs in every time is told nothing was added" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = try savefile.sample(a, .{ .characters = &.{1011} });
    var gap: Gap = undefined;
    try gap.run(a, before, &.{ 2, 4, 6 }, std.math.maxInt(usize));
    defer gap.deinit();
    try std.testing.expectError(error.Reported, gap.said);
    try std.testing.expect(gap.recorder.saw(still_written));
    try std.testing.expect(!gap.recorder.saw("success"));
    try std.testing.expectEqualSlices(u8, before, try saveOf(gap.world, 666));
    // Three tries, each with a last look.
    try std.testing.expectEqual(@as(usize, 8), gap.commands);
    try std.testing.expectEqual(@as(usize, 3), gap.backups);
}

test "servers that stop once the save is changed leave it changed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = try savefile.sample(a, .{ .characters = &.{1011} });
    var gap: Gap = undefined;
    try gap.run(a, before, &.{}, 2);
    defer gap.deinit();
    try gap.said;
    try std.testing.expectEqualSlices(u8, try with1991(a, gap.known, before), try saveOf(gap.world, 666));
    try std.testing.expectEqual(@as(usize, 1), gap.backups);
    try std.testing.expect(!gap.recorder.saw("warning"));

    // Someone was in with the save from before it, and stopping wrote that back.
    var lost: Gap = undefined;
    try lost.run(a, before, &.{2}, 2);
    defer lost.deinit();
    try lost.said;
    try std.testing.expectEqualSlices(u8, try with1991(a, lost.known, before), try saveOf(lost.world, 666));
    try std.testing.expect(!lost.recorder.saw("warning"));
}
