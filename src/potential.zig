//! Switching a character's Potential on in a save, for saves made on a build where that
//! character had none: setting the level through ctl only changes what the game shows.

const std = @import("std");
const protobuf = @import("protobuf.zig");
const savefile = @import("savefile.zig");
const unlock = @import("unlock.zig");
const builder = @import("builder.zig");

/// Whether the save has the character's Potential on: both flags, whatever its level.
pub fn isOn(who: savefile.Character) bool {
    return who.awake_available and who.awake_enabled;
}

/// True when character `id` is in the save with its Potential off.
pub fn needsFix(save: savefile.Save, id: u32) bool {
    return !isOn(save.character(id) orelse return false);
}

/// The save with character `id`'s fields 12 and 13 set to 1, 14 to `awake_id` and 15 to `left`;
/// a field the entry lacks is added at its end. Only that entry, its length and the character
/// section's length change. error.NotInSave when the save has no such character.
pub fn switchedOn(allocator: std.mem.Allocator, bytes: []const u8, id: u32, awake_id: u32, left: u32) ![]u8 {
    const section = try unlock.characterSection(bytes);
    const payload = section.payload;
    const found = (try savefile.entryIn(payload, id)) orelse return error.NotInSave;

    // The entry rebuilt: 12 to 15 replaced where they are, every other field copied as it was.
    const values = [4]u64{ 1, 1, awake_id, left };
    var seen = [4]bool{ false, false, false, false };
    var entry: std.ArrayList(u8) = .empty;
    var reader: protobuf.Reader = .{ .bytes = found.fields };
    while (true) {
        const start = reader.at;
        const item = (try reader.next()) orelse break;
        if (item.number >= 12 and item.number <= 15) {
            const index = item.number - 12;
            seen[index] = true;
            try protobuf.appendNumber(&entry, allocator, item.number, values[index]);
        } else {
            try entry.appendSlice(allocator, found.fields[start..reader.at]);
        }
    }
    for (seen, values, 12..) |was, value, number| {
        if (!was) try protobuf.appendNumber(&entry, allocator, @intCast(number), value);
    }

    var rebuilt: std.ArrayList(u8) = .empty;
    try rebuilt.appendSlice(allocator, payload[0..found.start]);
    try protobuf.appendMessage(&rebuilt, allocator, 1, entry.items);
    try rebuilt.appendSlice(allocator, payload[found.end..]);

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(allocator, bytes[0..section.tag_end]);
    try protobuf.appendVarint(&out, allocator, rebuilt.items.len);
    try out.appendSlice(allocator, rebuilt.items);
    try out.appendSlice(allocator, bytes[section.end..]);
    return out.items;
}

/// Called after ctl set character `id`'s Potential to `level` (1 to `rows`, its row ID `awake_id`):
/// nothing when level is 0 or the save already has it on; else it says so, kicks the player, backs
/// the save up and switches it on in the server's newest save until it stays on
/// (`unlock.AfterKick`), with no question. Every refusal is said and returns error.Reported; the
/// level from ctl stays. Character data this build doesn't know (`unknown_character_field`) is no
/// refusal, unlike the unlock's: unknown fields are copied untouched, and refusing would stop
/// Potential working on every new build until ZZZPSTools is updated.
pub fn turnOn(ctx: unlock.Context, runner: builder.Runner, uid: u32, id: u32, name: []const u8, awake_id: u32, level: u32, rows: u32) !void {
    if (level == 0) return;
    const events = ctx.events;
    const first = try holding(ctx, try unlock.readSave(ctx, uid), uid, id, name);
    if (!needsFix(first.save, id)) return;
    events.say(.info, "Turning on {s}'s Potential in the save. That kicks you from the game.", .{name});
    var saves: unlock.AfterKick = .{ .ctx = ctx, .runner = runner, .uid = uid };
    switchOn(&saves, id, name, awake_id, rows -| level) catch |err| switch (err) {
        error.NeverSettled => {
            events.say(.warning, "UID {d}'s save is still being written, so Potential wasn't switched on in it. Try again in a moment.", .{uid});
            return error.Reported;
        },
        else => return err,
    };
    events.say(.success, "{s}'s Potential is on. Log in again.", .{name});
}

/// `switchedOn` on the player's save after a kick, until it stays on.
fn switchOn(saves: *unlock.AfterKick, id: u32, name: []const u8, awake_id: u32, left: u32) !void {
    const allocator = saves.ctx.allocator;
    while (true) {
        const found = try holding(saves.ctx, try saves.next(), saves.uid, id, name);
        if (!needsFix(found.save, id)) return;
        const bytes = try switchedOn(allocator, found.bytes, id, awake_id, left);
        const check = try savefile.parse(allocator, bytes);
        if (check.characters.len != found.save.characters.len) return error.Malformed;
        const now = check.character(id) orelse return error.Malformed;
        if (!isOn(now) or now.awake_id != awake_id) return error.Malformed;
        try saves.write(bytes);
    }
}

/// The save `on_disk`, which must hold character `id`; anything else is said and is error.Reported.
fn holding(ctx: unlock.Context, on_disk: unlock.Read, uid: u32, id: u32, name: []const u8) !unlock.Found {
    const events = ctx.events;
    const found = switch (on_disk) {
        .no_save => {
            events.say(.failure, "UID {d} has no save yet, so Potential can't be switched on in it. Kick to save, then set it again.", .{uid});
            return error.Reported;
        },
        .unreadable => |err| {
            events.note("save read: {s}", .{@errorName(err)});
            events.say(.failure, "Can't read UID {d}'s save, so Potential can't be switched on in it.", .{uid});
            return error.Reported;
        },
        .found => |f| f,
    };
    if (found.save.character(id) == null) {
        events.say(.failure, "{s} isn't in UID {d}'s save, so Potential can't be switched on in it.", .{ name, uid });
        return error.Reported;
    }
    return found;
}

const testing = @import("testing.zig");
const Recorder = @import("events.zig").Recorder;

/// Fields 12 and 13 at 0, as the server writes a character that never had Potential.
const off: []const u8 = &.{ 0x60, 0, 0x68, 0 };
const on: []const u8 = &.{ 0x60, 1, 0x68, 1 };

/// The bytes of the top-level field `number` of `bytes`, its tag and length included.
fn sectionOf(bytes: []const u8, number: u32) ![]const u8 {
    var reader: protobuf.Reader = .{ .bytes = bytes };
    while (true) {
        const start = reader.at;
        const item = (try reader.next()) orelse return error.NotFound;
        if (item.number == number) return bytes[start..reader.at];
    }
}

/// The bytes of character `id`'s entry, its tag and length included.
fn entryOf(bytes: []const u8, id: u32) ![]const u8 {
    var top: protobuf.Reader = .{ .bytes = bytes };
    while (try top.next()) |item| {
        if (item.number != 2) continue;
        var reader: protobuf.Reader = .{ .bytes = item.value.bytes };
        while (true) {
            const start = reader.at;
            const entry = (try reader.next()) orelse return error.NotFound;
            var fields: protobuf.Reader = .{ .bytes = entry.value.bytes };
            const first = (try fields.next()).?;
            if (first.value.varint == id) return item.value.bytes[start..reader.at];
        }
    }
    return error.NotFound;
}

test "Potential is on only with both flags" {
    try std.testing.expect(isOn(.{ .awake_available = true, .awake_enabled = true }));
    try std.testing.expect(!isOn(.{ .awake_available = true, .awake_id = 133101 }));
    try std.testing.expect(!isOn(.{ .awake_enabled = true, .awake_id = 133101 }));
    try std.testing.expect(!isOn(.{ .awake_id = 133101 }));
}

test "needsFix is true only for a character in the save with a flag off" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(needsFix(try savefile.parse(a, try savefile.sample(a, .{ .characters = &.{1331}, .extra_in_character = off })), 1331));
    try std.testing.expect(needsFix(try savefile.parse(a, try savefile.sample(a, .{ .characters = &.{1331}, .extra_in_character = &.{ 0x60, 1 } })), 1331));
    try std.testing.expect(needsFix(try savefile.parse(a, try savefile.sample(a, .{ .characters = &.{1331}, .extra_in_character = &.{ 0x68, 1 } })), 1331));
    try std.testing.expect(!needsFix(try savefile.parse(a, try savefile.sample(a, .{ .characters = &.{1331}, .extra_in_character = on })), 1331));
    try std.testing.expect(!needsFix(try savefile.parse(a, try savefile.sample(a, .{ .characters = &.{1011}, .extra_in_character = off })), 1331));
}

test "switchedOn changes only that character's entry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = try savefile.sample(a, .{ .characters = &.{ 1011, 1331, 1121 }, .extra_in_character = off });
    const after = try switchedOn(a, before, 1331, 133101, 3);
    const save = try savefile.parse(a, after);
    try std.testing.expect(save.unknown_character_field == null);
    try std.testing.expectEqual(@as(usize, 3), save.characters.len);
    const vivian = save.character(1331).?;
    try std.testing.expect(vivian.awake_available and vivian.awake_enabled);
    try std.testing.expectEqual(@as(u32, 133101), vivian.awake_id);
    try std.testing.expectEqual(@as(u32, 3), vivian.awake_material_count);
    try std.testing.expectEqual(@as(u32, 60), vivian.level);
    try std.testing.expectEqualSlices(u32, &.{ 12, 12, 12, 12, 12, 7, 12 }, vivian.skill_levels);
    // The others, and every other section, byte for byte.
    for ([_]u32{ 1011, 1121 }) |id| try std.testing.expectEqualSlices(u8, try entryOf(before, id), try entryOf(after, id));
    for ([_]u32{ 1, 3, 4, 5, 99 }) |number| try std.testing.expectEqualSlices(u8, try sectionOf(before, number), try sectionOf(after, number));
    // Fields 12, 13 and 15 change where they are; 14, missing, is added at the end.
    const old = try entryOf(before, 1331);
    const new = try entryOf(after, 1331);
    try std.testing.expectEqual(old.len + 3, new.len);
    try std.testing.expectEqualSlices(u8, &.{ 0x78, 3, 0x60, 1, 0x68, 1, 0x70, 0xED, 0x8F, 0x08 }, new[new.len - 10 ..]);
    try std.testing.expectEqualSlices(u8, old[2 .. old.len - 7], new[2 .. new.len - 10]);

    try std.testing.expectError(error.NotInSave, switchedOn(a, before, 9999, 999901, 1));
}

test "switching Potential on keeps a picked form" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = try savefile.sample(a, .{ .characters = &.{ 1011, 1501, 1121 }, .extra_in_character = &.{ 0x88, 0x01, 0xDE, 0x0B } });
    const after = try switchedOn(a, before, 1501, 150101, 2);
    const save = try savefile.parse(a, after);
    try std.testing.expect(save.unknown_character_field == null);
    try std.testing.expectEqual(@as(u32, 1502), save.character(1501).?.cur_form_id);
    try std.testing.expect(save.character(1501).?.awake_enabled);
    for ([_]u32{ 1011, 1121 }) |id| try std.testing.expectEqualSlices(u8, try entryOf(before, id), try entryOf(after, id));
}

test "switchedOn adds the fields an entry lacks, and its lengths grow when they have to" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // One entry of 123 bytes: id 1331 and sixty skill levels, with no Potential fields at all.
    var entry: std.ArrayList(u8) = .empty;
    try protobuf.appendNumber(&entry, a, 1, 1331);
    for (0..60) |_| try protobuf.appendNumber(&entry, a, 8, 12);
    try std.testing.expectEqual(@as(usize, 123), entry.items.len);
    var section: std.ArrayList(u8) = .empty;
    try protobuf.appendMessage(&section, a, 1, entry.items);
    var before: std.ArrayList(u8) = .empty;
    try before.appendSlice(a, &.{ 0x0A, 0x02, 0x08, 0x01 });
    try protobuf.appendMessage(&before, a, 2, section.items);
    try before.appendSlice(a, &.{ 0x9A, 0x06, 0x01, 0x7F });

    var grown: std.ArrayList(u8) = .empty;
    try grown.appendSlice(a, entry.items);
    try grown.appendSlice(a, &.{ 0x60, 1, 0x68, 1, 0x70, 0xED, 0x8F, 0x08, 0x78, 2 });
    var grown_section: std.ArrayList(u8) = .empty;
    try protobuf.appendMessage(&grown_section, a, 1, grown.items);
    var expected: std.ArrayList(u8) = .empty;
    try expected.appendSlice(a, &.{ 0x0A, 0x02, 0x08, 0x01 });
    try protobuf.appendMessage(&expected, a, 2, grown_section.items);
    try expected.appendSlice(a, &.{ 0x9A, 0x06, 0x01, 0x7F });

    const after = try switchedOn(a, before.items, 1331, 133101, 2);
    try std.testing.expectEqualSlices(u8, expected.items, after);
    const vivian = (try savefile.parse(a, after)).character(1331).?;
    try std.testing.expect(vivian.awake_available and vivian.awake_enabled);
    try std.testing.expectEqual(@as(usize, 60), vivian.skill_levels.len);
}

test "turnOn kicks, backs up and switches Potential on, with no question" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = try savefile.sample(a, .{ .characters = &.{ 1011, 1331 }, .extra_in_character = off });
    // The server's save on the kick: one more character, as if the player had been playing.
    const saved = try savefile.sample(a, .{ .characters = &.{ 1011, 1331, 1121 }, .extra_in_character = off });
    const world = try unlock.withSaves(a, &.{before});
    defer world.deinit();
    var recorder: Recorder = .init(a, &.{});
    const ctx = try unlock.context(world, &recorder);
    var ctl_fake: testing.FakeCtl = .{ .allocator = a };
    var server: unlock.GameServer = .{ .world = world, .ctl = &ctl_fake, .playing = saved };
    ctl_fake.on_command = server.hook();
    try turnOn(ctx, ctl_fake.runner(), 666, 1331, "Vivian", 133101, 1, 4);
    try server.leave();
    try std.testing.expectEqualSlices(u8, try switchedOn(a, saved, 1331, 133101, 3), try unlock.saveOf(world, 666));
    try std.testing.expectEqualStrings("kick-player 666", ctl_fake.commands.items[0]);
    try std.testing.expectEqualStrings("kick-player 1", ctl_fake.commands.items[1]);
    try std.testing.expect(recorder.saw("info: Turning on Vivian's Potential in the save. That kicks you from the game."));
    try std.testing.expect(recorder.saw("success: Vivian's Potential is on. Log in again."));
    try std.testing.expectEqual(@as(usize, 0), recorder.questions.written().len);
    // One backup, of the server's newest save.
    try std.testing.expectEqual(@as(usize, 1), try unlock.backupsOf(world));
    try std.testing.expectEqualSlices(u8, saved, try unlock.read(world, "ZZZPSTools/backups/USD_666-2026-09-28_19-15-17.bin"));
}

test "turnOn leaves a fine character, level 0 and an offline player's save as they are" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fine = try savefile.sample(a, .{ .characters = &.{ 1011, 1331 }, .extra_in_character = on });
    const old = try savefile.sample(a, .{ .characters = &.{ 1011, 1331 }, .extra_in_character = off });
    {
        const world = try unlock.withSaves(a, &.{ fine, old });
        defer world.deinit();
        var recorder: Recorder = .init(a, &.{});
        const ctx = try unlock.context(world, &recorder);
        var ctl_fake: testing.FakeCtl = .{ .allocator = a };
        try turnOn(ctx, ctl_fake.runner(), 666, 1331, "Vivian", 133102, 2, 4);
        try turnOn(ctx, ctl_fake.runner(), 667, 1331, "Vivian", 0, 0, 4);
        try std.testing.expectEqual(@as(usize, 0), ctl_fake.commands.items.len);
        try std.testing.expectEqual(@as(usize, 0), recorder.log.written().len);
        try std.testing.expectEqualSlices(u8, fine, try unlock.saveOf(world, 666));
        try std.testing.expectEqualSlices(u8, old, try unlock.saveOf(world, 667));
        try std.testing.expect(!world.exists("ZZZPSTools/backups"));
    }
    {
        // Not in the game: the kick moves nothing, and the save is used as it is.
        const world = try unlock.withSaves(a, &.{old});
        defer world.deinit();
        var recorder: Recorder = .init(a, &.{});
        const ctx = try unlock.context(world, &recorder);
        var ctl_fake: testing.FakeCtl = .{ .allocator = a };
        try turnOn(ctx, ctl_fake.runner(), 666, 1331, "Vivian", 133104, 4, 4);
        try std.testing.expectEqualStrings("kick-player 666", ctl_fake.commands.items[0]);
        try std.testing.expectEqualSlices(u8, try switchedOn(a, old, 1331, 133104, 0), try unlock.saveOf(world, 666));
        try std.testing.expect(!recorder.saw("warning"));
        try std.testing.expect(recorder.saw("success: Vivian's Potential is on. Log in again."));
    }
}

test "turnOn's refusals leave the save" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const without = try savefile.sample(a, .{ .characters = &.{1011}, .extra_in_character = off });
    const old = try savefile.sample(a, .{ .characters = &.{ 1011, 1331 }, .extra_in_character = off });
    {
        const world = try unlock.withSaves(a, &.{ null, without, "imported save" });
        defer world.deinit();
        var recorder: Recorder = .init(a, &.{});
        const ctx = try unlock.context(world, &recorder);
        var ctl_fake: testing.FakeCtl = .{ .allocator = a };
        for ([_]u32{ 666, 667, 668 }) |uid| try std.testing.expectError(error.Reported, turnOn(ctx, ctl_fake.runner(), uid, 1331, "Vivian", 133101, 1, 4));
        try std.testing.expect(recorder.saw("failure: UID 666 has no save yet, so Potential can't be switched on in it. Kick to save, then set it again."));
        try std.testing.expect(recorder.saw("failure: Vivian isn't in UID 667's save, so Potential can't be switched on in it."));
        try std.testing.expect(recorder.saw("failure: Can't read UID 668's save, so Potential can't be switched on in it."));
        try std.testing.expectEqual(@as(usize, 0), ctl_fake.commands.items.len);
        try std.testing.expect(!world.exists("ZZZPSTools/data/Persistent/LocalStorage/USD_666.bin"));
        try std.testing.expectEqualSlices(u8, without, try unlock.saveOf(world, 667));
        try std.testing.expectEqualStrings("imported save", try unlock.saveOf(world, 668));
        try std.testing.expect(!world.exists("ZZZPSTools/backups"));
    }
    {
        // The kick leaves a save that's cut off: nothing is switched on, and the file is left alone.
        const world = try unlock.withSaves(a, &.{old});
        defer world.deinit();
        var recorder: Recorder = .init(a, &.{});
        const ctx = try unlock.context(world, &recorder);
        var ctl_fake: testing.FakeCtl = .{ .allocator = a };
        const cut = old[0 .. old.len / 2];
        var server: unlock.GameServer = .{ .world = world, .ctl = &ctl_fake, .playing = cut };
        ctl_fake.on_command = server.hook();
        try std.testing.expectError(error.Reported, turnOn(ctx, ctl_fake.runner(), 666, 1331, "Vivian", 133101, 1, 4));
        try std.testing.expect(recorder.saw("warning: UID 666's save is still being written, so Potential wasn't switched on in it. Try again in a moment."));
        try std.testing.expectEqualSlices(u8, cut, try unlock.saveOf(world, 666));
        try std.testing.expect(!world.exists("ZZZPSTools/backups"));
    }
    {
        // A refused kick is explained, and the save stays.
        const world = try unlock.withSaves(a, &.{old});
        defer world.deinit();
        var recorder: Recorder = .init(a, &.{});
        const ctx = try unlock.context(world, &recorder);
        var ctl_fake: testing.FakeCtl = .{ .allocator = a, .refusal = unlock.GameServer.gone };
        try std.testing.expectError(error.Reported, turnOn(ctx, ctl_fake.runner(), 666, 1331, "Vivian", 133101, 1, 4));
        try std.testing.expect(recorder.saw("The game server isn't answering, so nothing was changed."));
        try std.testing.expectEqualSlices(u8, old, try unlock.saveOf(world, 666));
        try std.testing.expect(!world.exists("ZZZPSTools/backups"));
    }
}

test "Potential stays on for someone who logs in before their save is changed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The level is in already, as ctl set it; only the switch is missing.
    const older = try savefile.sample(a, .{ .characters = &.{ 1011, 1331 }, .extra_in_character = &.{ 0x60, 0, 0x68, 0, 0x70, 0xED, 0x8F, 0x08 } });
    const cases = [_]struct { logins: []const usize, stays: bool }{
        .{ .logins = &.{2}, .stays = true },
        .{ .logins = &.{ 2, 4 }, .stays = true },
        .{ .logins = &.{3}, .stays = true },
        .{ .logins = &.{ 2, 4, 6 }, .stays = false },
    };
    for (cases) |case| {
        const world = try unlock.withSaves(a, &.{older});
        defer world.deinit();
        var recorder: Recorder = .init(a, &.{});
        const ctx = try unlock.context(world, &recorder);
        var ctl_fake: testing.FakeCtl = .{ .allocator = a };
        var server: unlock.GameServer = .{ .world = world, .ctl = &ctl_fake, .playing = older, .logins = case.logins };
        ctl_fake.on_command = server.hook();
        const done = turnOn(ctx, ctl_fake.runner(), 666, 1331, "Vivian", 133101, 1, 4);
        try server.leave();
        if (case.stays) try done else try std.testing.expectError(error.Reported, done);
        try std.testing.expectEqualSlices(u8, if (case.stays) try switchedOn(a, older, 1331, 133101, 3) else older, try unlock.saveOf(world, 666));
        try std.testing.expectEqual(case.stays, recorder.saw("success: Vivian's Potential is on. Log in again."));
        try std.testing.expectEqual(!case.stays, recorder.saw("warning: UID 666's save is still being written, so Potential wasn't switched on in it. Try again in a moment."));
    }
}

test "Potential the game already has on is left as it is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const older = try savefile.sample(a, .{ .characters = &.{ 1011, 1331 }, .extra_in_character = off });
    // Battle-stats writes the save only when they leave, so the file is behind the game: it's on there.
    const newer = try switchedOn(a, older, 1331, 133101, 3);
    const world = try unlock.withSaves(a, &.{older});
    defer world.deinit();
    var recorder: Recorder = .init(a, &.{});
    const ctx = try unlock.context(world, &recorder);
    var ctl_fake: testing.FakeCtl = .{ .allocator = a };
    var server: unlock.GameServer = .{ .world = world, .ctl = &ctl_fake, .playing = newer };
    ctl_fake.on_command = server.hook();
    try turnOn(ctx, ctl_fake.runner(), 666, 1331, "Vivian", 133101, 1, 4);
    try std.testing.expectEqualSlices(u8, newer, try unlock.saveOf(world, 666));
    try std.testing.expect(!world.exists("ZZZPSTools/backups"));
    try std.testing.expect(recorder.saw("success: Vivian's Potential is on. Log in again."));
}
