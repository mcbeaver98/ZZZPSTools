//! The battle summary (spec section 9.6). When a battle ends, battle-stats saves the game's
//! end-of-battle report (`EndBattleCsReq`) as `data/logs/endbattle_<n>.pb`. During `run`,
//! each new report's contribution shares are shown as a small table:
//! damage, daze (`stun`) and anomaly (`element_abnormal_accumulation`) per team member.

const std = @import("std");
const names_mod = @import("names.zig");
const Names = names_mod.Names;
const BattleReport = names_mod.BattleReport;
const Reader = @import("protobuf.zig").Reader;

/// A protobuf field: its number, and the key its value is XORed with (0 for none).
pub const Field = struct {
    number: u32,
    xor: u32,
};

/// Where the summary's numbers sit in a report. They're read from the installed server's
/// `rmpb/src/pb.main.desc.zig`, never hard-coded, because they change between game versions.
pub const Fields = struct {
    fight_result: Field,
    battle_data_record: Field,
    avatar_member_list: Field,
    buddy_member_data: Field,
    avatar_id: Field,
    buddy_id: Field,
    damage: Field,
    stun: Field,
    element_abnormal_accumulation: Field,
    /// The battle's score and result in `FightResult`. Null when the installed `FightResult`
    /// has no field with the number `names.json` gives, which only costs a battle folder its score.
    score: ?Field = null,
    result: ?Field = null,
    /// The results screen's time in seconds in `FightResult`; null like the two above.
    time: ?Field = null,
};

/// The fields, from the server source folder `source`. Null when the file or a field is missing.
/// `rel` is the field list's path under `source`; `report` says which numbers of `FightResult`
/// hold the score and the result.
pub fn loadFields(allocator: std.mem.Allocator, io: std.Io, source: []const u8, rel: []const u8, report: BattleReport) ?Fields {
    const path = std.fs.path.join(allocator, &.{ source, rel }) catch return null;
    const desc = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024)) catch return null;
    // Only the main list is read as it always was; a client's list may leave the score, result or
    // time field undeclared, and the numbers `report` gives are used as they are.
    if (std.mem.eql(u8, rel, main_fields_path)) return readFields(desc, report);
    return readClientFields(desc, report);
}

/// Battle-stats' field list under the server code folder.
const main_fields_path = "rmpb/src/pb.main.desc.zig";

/// `selection`'s field list path for `loadFields`. Empty (so nothing is found) when the client
/// version has no number to fill a per-client name with.
pub fn fieldsPathFor(allocator: std.mem.Allocator, selection: @import("catalog.zig").Entry) []const u8 {
    const sourcetable = @import("sourcetable.zig");
    return sourcetable.reportFieldsPath(allocator, sourcetable.of(selection.source), selection.client_version) catch "";
}

/// The fields, from the text of the report's field list (`pb.main.desc.zig` or a client's). Null when one is missing, except the
/// score and the result, which are looked for by the numbers `report` gives.
pub fn readFields(desc: []const u8, report: BattleReport) ?Fields {
    return readWith(desc, report, false);
}

/// Like `readFields`, for a client's own field list (`pb.client<digits>.desc.zig`), which can
/// leave the result field of `FightResult` undeclared although real reports carry it: the number
/// `report` gives is then read as it is, with no XOR key. A missing score or time stays null.
pub fn readClientFields(desc: []const u8, report: BattleReport) ?Fields {
    return readWith(desc, report, true);
}

fn readWith(desc: []const u8, report: BattleReport, fallback: bool) ?Fields {
    return .{
        .fight_result = find(desc, "EndBattleCsReq", "fight_result") orelse return null,
        .battle_data_record = find(desc, "FightResult", "battle_data_record") orelse return null,
        .avatar_member_list = find(desc, "BattleDataRecord", "avatar_member_list") orelse return null,
        .buddy_member_data = find(desc, "BattleDataRecord", "buddy_member_data") orelse return null,
        .avatar_id = find(desc, "BattleRecordMemberData", "avatar_id") orelse return null,
        .buddy_id = find(desc, "BattleRecordMemberData", "buddy_id") orelse return null,
        .damage = find(desc, "BattleRecordMemberData", "damage") orelse return null,
        .stun = find(desc, "BattleRecordMemberData", "stun") orelse return null,
        .element_abnormal_accumulation = find(desc, "BattleRecordMemberData", "element_abnormal_accumulation") orelse return null,
        .score = findNumber(desc, "FightResult", report.score_field),
        .result = findNumber(desc, "FightResult", report.result_field) orelse if (fallback) Field{ .number = report.result_field, .xor = 0 } else null,
        .time = findNumber(desc, "FightResult", report.time_field),
    };
}

/// The text inside `pub const <message> = struct { … };`.
fn messageBody(desc: []const u8, message: []const u8) ?[]const u8 {
    var header_buffer: [128]u8 = undefined;
    const header = std.fmt.bufPrint(&header_buffer, "pub const {s} = struct {{", .{message}) catch return null;
    const start = (std.mem.indexOf(u8, desc, header) orelse return null) + header.len;
    const end = std.mem.indexOfPos(u8, desc, start, "\n};") orelse desc.len;
    return desc[start..end];
}

/// Finds `pub const <field>_field_desc: FieldDesc = .{ .number = N, .xor = X };` inside
/// `pub const <message> = struct { … };`.
fn find(desc: []const u8, message: []const u8, field: []const u8) ?Field {
    const body = messageBody(desc, message) orelse return null;
    var line_buffer: [128]u8 = undefined;
    const prefix = std.fmt.bufPrint(&line_buffer, "pub const {s}_field_desc: FieldDesc = ", .{field}) catch return null;
    const at = (std.mem.indexOf(u8, body, prefix) orelse return null) + prefix.len;
    return fieldOn(body[at .. std.mem.indexOfScalarPos(u8, body, at, '\n') orelse body.len]);
}

/// Like `find`, for the field of `<message>` with the number `number`, whatever its name
/// (the game's own names are scrambled and change between versions).
fn findNumber(desc: []const u8, message: []const u8, number: u32) ?Field {
    const body = messageBody(desc, message) orelse return null;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        const at = std.mem.indexOf(u8, line, "_field_desc: FieldDesc = ") orelse continue;
        const field = fieldOn(line[at..]) orelse continue;
        if (field.number == number) return field;
    }
    return null;
}

/// The number and XOR key on a line's `.{ .number = N, .xor = X }`.
fn fieldOn(line: []const u8) ?Field {
    return .{ .number = numberAfter(line, ".number = ") orelse return null, .xor = numberAfter(line, ".xor = ") orelse return null };
}

fn numberAfter(line: []const u8, key: []const u8) ?u32 {
    const start = (std.mem.indexOf(u8, line, key) orelse return null) + key.len;
    var end = start;
    while (end < line.len and std.ascii.isDigit(line[end])) end += 1;
    return std.fmt.parseInt(u32, line[start..end], 10) catch null;
}

/// One team member's shares, each in hundredths of a percent (`3014` is 30.1%).
pub const Member = struct {
    /// The agent's ID, or the Bangboo's.
    id: u32,
    bangboo: bool,
    damage: u32,
    daze: u32,
    anomaly: u32,
};

/// The team in the report `bytes`, in the report's order: the agents, then the Bangboo if
/// the battle had one. `error.Malformed` when it isn't a report this can read.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8, fields: Fields) ![]Member {
    return teamIn(allocator, (try locate(bytes, fields)).record, fields);
}

/// The members in a `battle_data_record`.
fn teamIn(allocator: std.mem.Allocator, record: []const u8, fields: Fields) ![]Member {
    var members: std.ArrayList(Member) = .empty;
    var reader: Reader = .{ .bytes = record };
    while (try reader.next()) |item| {
        const data = switch (item.value) {
            .bytes => |data| data,
            else => continue,
        };
        if (item.number == fields.avatar_member_list.number) {
            try members.append(allocator, try member(data, fields, false));
        } else if (item.number == fields.buddy_member_data.number) {
            const buddy = try member(data, fields, true);
            if (buddy.id != 0) try members.append(allocator, buddy);
        }
    }
    return members.toOwnedSlice(allocator);
}

/// What a battle folder's name is made from.
pub const Battle = struct {
    /// The agents' IDs in the report's order; the Bangboo is left out.
    team: []const u32,
    score: ?u64,
    /// 1, 2 or 3; null when missing or anything else.
    result: ?u32,
};

/// The team, score and result in the report `bytes`. A score or result that is missing or
/// can't be read is null; `error.Malformed` when no `fight_result` can be found or read.
pub fn readBattle(allocator: std.mem.Allocator, bytes: []const u8, fields: Fields) !Battle {
    const found = try locate(bytes, fields);
    const members = try teamIn(allocator, found.record, fields);
    defer allocator.free(members);
    var team: std.ArrayList(u32) = .empty;
    for (members) |one| if (!one.bangboo) try team.append(allocator, one.id);
    return .{
        .team = try team.toOwnedSlice(allocator),
        .score = numberIn(found.fight, fields.score),
        .result = switch (numberIn(found.fight, fields.result) orelse 0) { // 0: none
            1, 2, 3 => |known| @as(u32, @intCast(known)),
            else => null,
        },
    };
}

/// A whole report: what the Battles screen shows.
pub const Report = struct {
    /// The report's order: the agents, then the Bangboo if there was one.
    members: []Member,
    score: ?u64,
    /// 1, 2 or 3; null when missing or anything else.
    result: ?u32,
    /// The results screen's time in seconds; null when missing or not a number.
    time_s: ?u32,
};

/// Like `readBattle`'s reading, and also a `FightResult` with no `battle_data_record` (a battle
/// quit early: no members), found at the described number or else as the report's only
/// top-level message. `error.Malformed` when there's no `FightResult` either way.
pub fn readReport(allocator: std.mem.Allocator, bytes: []const u8, fields: Fields) !Report {
    var members: []Member = &.{};
    const fight = if (locate(bytes, fields)) |found| blk: {
        members = try teamIn(allocator, found.record, fields);
        break :blk found.fight;
    } else |_| try bareFight(bytes, fields);
    return .{
        .members = members,
        .score = numberIn(fight, fields.score),
        .result = switch (numberIn(fight, fields.result) orelse 0) { // 0: none
            1, 2, 3 => |known| @as(u32, @intCast(known)),
            else => null,
        },
        .time_s = if (numberIn(fight, fields.time)) |seconds| std.math.cast(u32, seconds) else null,
    };
}

/// A `FightResult` with no battle record: the message at the described number if it reads,
/// else the report's only top-level message that reads.
fn bareFight(bytes: []const u8, fields: Fields) ![]const u8 {
    if (firstBytes(bytes, fields.fight_result.number) catch null) |fight| {
        if (reads(fight)) return fight;
    }
    var only: ?[]const u8 = null;
    var reader: Reader = .{ .bytes = bytes };
    while (try reader.next()) |item| {
        const data = switch (item.value) {
            .bytes => |data| data,
            else => continue,
        };
        if (!reads(data)) continue;
        if (only != null) return error.Malformed;
        only = data;
    }
    return only orelse error.Malformed;
}

/// Whether `message` reads as protobuf all the way through.
fn reads(message: []const u8) bool {
    var reader: Reader = .{ .bytes = message };
    while (reader.next() catch return false) |_| {}
    return true;
}

/// A report's `FightResult`, and the `battle_data_record` inside it.
const Located = struct {
    fight: []const u8,
    record: []const u8,
};

/// Takes `fight_result` at the number the description gives. When that is missing or doesn't
/// read (an older version numbers it differently), takes the first top-level field that
/// reads as a message holding a readable `battle_data_record`.
fn locate(bytes: []const u8, fields: Fields) !Located {
    if (firstBytes(bytes, fields.fight_result.number) catch null) |fight| {
        if (recordIn(fight, fields)) |record| return .{ .fight = fight, .record = record };
    }
    var reader: Reader = .{ .bytes = bytes };
    while (try reader.next()) |item| {
        const fight = switch (item.value) {
            .bytes => |data| data,
            else => continue,
        };
        if (recordIn(fight, fields)) |record| return .{ .fight = fight, .record = record };
    }
    return error.Malformed;
}

/// The `battle_data_record` in `fight`, or null when there is none or it doesn't read.
fn recordIn(fight: []const u8, fields: Fields) ?[]const u8 {
    const record = (firstBytes(fight, fields.battle_data_record.number) catch return null) orelse return null;
    var reader: Reader = .{ .bytes = record };
    while (reader.next() catch return null) |_| {}
    return record;
}

/// The number in field `field` of `message`, with the field's XOR key undone. Null when
/// there is no such field, it isn't a number, or `message` doesn't read.
fn numberIn(message: []const u8, field: ?Field) ?u64 {
    const known = field orelse return null;
    var found: ?u64 = null;
    var reader: Reader = .{ .bytes = message };
    while (reader.next() catch return null) |item| {
        if (item.number != known.number) continue;
        found = switch (item.value) {
            .varint => |raw| raw ^ known.xor,
            else => null,
        };
    }
    return found;
}

fn member(bytes: []const u8, fields: Fields, bangboo: bool) !Member {
    var found: Member = .{ .id = 0, .bangboo = bangboo, .damage = 0, .daze = 0, .anomaly = 0 };
    const id_field = if (bangboo) fields.buddy_id else fields.avatar_id;
    var reader: Reader = .{ .bytes = bytes };
    while (try reader.next()) |item| {
        const raw = switch (item.value) {
            .varint => |raw| raw,
            else => continue,
        };
        if (item.number == id_field.number) found.id = xored(raw, id_field);
        if (item.number == fields.damage.number) found.damage = xored(raw, fields.damage);
        if (item.number == fields.stun.number) found.daze = xored(raw, fields.stun);
        if (item.number == fields.element_abnormal_accumulation.number) found.anomaly = xored(raw, fields.element_abnormal_accumulation);
    }
    return found;
}

fn xored(raw: u64, field: Field) u32 {
    return @truncate(raw ^ field.xor);
}

fn firstBytes(bytes: []const u8, number: u32) !?[]const u8 {
    var reader: Reader = .{ .bytes = bytes };
    while (try reader.next()) |item| if (item.number == number) switch (item.value) {
        .bytes => |data| return data,
        else => {},
    };
    return null;
}

/// The summary table of battle `battle`. Rows are sorted by damage, highest first.
pub fn summary(allocator: std.mem.Allocator, battle: u32, members: []const Member, names: Names) ![]const u8 {
    const rows = try allocator.dupe(Member, members);
    std.sort.insertion(Member, rows, {}, struct {
        fn moreDamage(_: void, a: Member, b: Member) bool {
            return a.damage > b.damage;
        }
    }.moreDamage);
    const labels = try allocator.alloc([]const u8, rows.len);
    var width: usize = 15;
    for (rows, labels) |row, *text| {
        text.* = if (row.bangboo)
            try std.fmt.allocPrint(allocator, "Bangboo ({d})", .{row.id})
        else if (names.character(row.id)) |name|
            name
        else
            try std.fmt.allocPrint(allocator, "Agent ({d})", .{row.id});
        width = @max(width, columns(text.*));
    }

    var out: std.Io.Writer.Allocating = .init(allocator);
    const w = &out.writer;
    try w.print("Battle {d} finished — contribution\n", .{battle});
    try alignRight(w, "Damage", 2 + width + 8);
    try alignRight(w, "Daze", 8);
    try alignRight(w, "Anomaly", 10);
    for (rows, labels) |row, text| {
        var buffers: [3][16]u8 = undefined;
        try w.writeAll("\n  ");
        try w.writeAll(text);
        try w.splatByteAll(' ', width - columns(text));
        try alignRight(w, share(&buffers[0], row.damage), 8);
        try alignRight(w, share(&buffers[1], row.daze), 8);
        try alignRight(w, share(&buffers[2], row.anomaly), 10);
    }
    return out.written();
}

/// The line shown instead of the table when a report can't be read.
pub fn unreadable(allocator: std.mem.Allocator, battle: u32) ![]const u8 {
    return std.fmt.allocPrint(allocator, "Battle {d} finished (couldn't read its contribution stats)", .{battle});
}

/// `30.1%` for 3014, and `—` for nothing.
fn share(buffer: *[16]u8, hundredths: u32) []const u8 {
    if (hundredths == 0) return "—";
    const tenths = (@as(u64, hundredths) + 5) / 10;
    return std.fmt.bufPrint(buffer, "{d}.{d}%", .{ tenths / 10, tenths % 10 }) catch unreachable;
}

/// How many columns `text` takes on screen: one per character, not per byte.
fn columns(text: []const u8) usize {
    return std.unicode.utf8CountCodepoints(text) catch text.len;
}

fn alignRight(w: *std.Io.Writer, text: []const u8, width: usize) !void {
    try w.splatByteAll(' ', width -| columns(text));
    try w.writeAll(text);
}

/// The summary of report `battle` in `logs`, or the single line when it can't be read.
/// `fields` is null when the server source didn't say where the numbers are.
pub fn describe(allocator: std.mem.Allocator, io: std.Io, logs: std.Io.Dir, battle: u32, fields: ?Fields, names: Names) ![]const u8 {
    const known = fields orelse return unreadable(allocator, battle);
    var buffer: [64]u8 = undefined;
    const name = std.fmt.bufPrint(&buffer, "endbattle_{d}.pb", .{battle}) catch unreachable;
    const bytes = logs.readFileAlloc(io, name, allocator, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return unreadable(allocator, battle),
    };
    const members = decode(allocator, bytes, known) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return unreadable(allocator, battle),
    };
    if (members.len == 0) return unreadable(allocator, battle);
    return summary(allocator, battle, members, names);
}

/// Field descriptions in `pb.main.desc.zig`'s layout (battle-stats 0.1.x, 2026-10-06), with
/// messages and fields around them that the summary doesn't use. `damage` gets an XOR key,
/// which the real file doesn't use, to check that keys are applied.
pub const sample_desc =
    \\pub const FieldDesc = struct {
    \\    number: u32,
    \\    xor: u32,
    \\};
    \\pub const FightResult = struct {
    \\    pub const JJALLCDGICF_field_desc: FieldDesc = .{ .number = 1, .xor = 0 };
    \\    pub const star_field_desc: FieldDesc = .{ .number = 2, .xor = 0 };
    \\    pub const total_time_field_desc: FieldDesc = .{ .number = 15, .xor = 0 };
    \\    pub const KFIKHHNAHOM_field_desc: FieldDesc = .{ .number = 20, .xor = 0 };
    \\    pub const GBCKDBJDPGO_field_desc: FieldDesc = .{ .number = 27, .xor = 0 };
    \\    pub const battle_data_record_field_desc: FieldDesc = .{ .number = 40, .xor = 0 };
    \\};
    \\
    \\pub const BattleDataRecord = struct {
    \\    pub const avatar_member_list_field_desc: FieldDesc = .{ .number = 1, .xor = 0 };
    \\    pub const buddy_member_data_field_desc: FieldDesc = .{ .number = 2, .xor = 0 };
    \\};
    \\
    \\pub const EndBattleCsReq = struct {
    \\    pub const cmd_id: u16 = 2843;
    \\    pub const IJEHPCBPFML_field_desc: FieldDesc = .{ .number = 3, .xor = 0 };
    \\    pub const fight_result_field_desc: FieldDesc = .{ .number = 9, .xor = 0 };
    \\};
    \\
    \\pub const BattleRecordMemberData = struct {
    \\    pub const avatar_id_field_desc: FieldDesc = .{ .number = 1, .xor = 0 };
    \\    pub const buddy_id_field_desc: FieldDesc = .{ .number = 2, .xor = 0 };
    \\    pub const damage_field_desc: FieldDesc = .{ .number = 3, .xor = 4321 };
    \\    pub const stun_field_desc: FieldDesc = .{ .number = 4, .xor = 0 };
    \\    pub const element_abnormal_accumulation_field_desc: FieldDesc = .{ .number = 5, .xor = 0 };
    \\    pub const recover_field_desc: FieldDesc = .{ .number = 6, .xor = 0 };
    \\    pub const shield_field_desc: FieldDesc = .{ .number = 7, .xor = 0 };
    \\};
    \\
;

/// Test helper: writes protobuf fields.
const Writer = struct {
    out: std.Io.Writer.Allocating,

    fn varint(self: *Writer, value: u64) !void {
        var rest = value;
        while (rest >= 0x80) : (rest >>= 7) try self.out.writer.writeByte(@as(u8, @truncate(rest)) | 0x80);
        try self.out.writer.writeByte(@truncate(rest));
    }

    fn number(self: *Writer, field: u32, value: u64) !void {
        try self.varint(@as(u64, field) << 3);
        try self.varint(value);
    }

    fn bytes(self: *Writer, field: u32, data: []const u8) !void {
        try self.varint(@as(u64, field) << 3 | 2);
        try self.varint(data.len);
        try self.out.writer.writeAll(data);
    }
};

/// What `sampleReportOf` writes besides the team: `FightResult`'s field 27 (the score) and
/// field 1 (the result) and field 20 (the time) when they're set, the field number the whole
/// `FightResult` sits at, and whether the team (field 40) is written.
pub const SampleOptions = struct { score: ?u32 = 2887, result: ?u32 = 2, fight_result: u32 = 9, time: ?u32 = null, team: bool = true };

/// A made-up report with the same shape as a real one: three agents (not in damage order)
/// and a Bangboo, with the shares of the spec's example, plus fields the summary skips.
/// `damage` is XORed with 4321, as `sample_desc` says.
pub fn sampleReport(allocator: std.mem.Allocator) ![]const u8 {
    return sampleReportOf(allocator, .{});
}

/// `sampleReport`, with the `options` changed.
pub fn sampleReportOf(allocator: std.mem.Allocator, options: SampleOptions) ![]const u8 {
    const team = [_]struct { id: u32, bangboo: bool, damage: u32, daze: u32, anomaly: u32 }{
        .{ .id = 1641, .bangboo = false, .damage = 3010, .daze = 3690, .anomaly = 7150 },
        .{ .id = 1561, .bangboo = false, .damage = 3030, .daze = 2590, .anomaly = 2310 },
        .{ .id = 1581, .bangboo = false, .damage = 3100, .daze = 3380, .anomaly = 0 },
        .{ .id = 54022, .bangboo = true, .damage = 860, .daze = 350, .anomaly = 540 },
    };
    var record: Writer = .{ .out = .init(allocator) };
    for (team) |one| {
        var entry: Writer = .{ .out = .init(allocator) };
        try entry.number(if (one.bangboo) 2 else 1, one.id);
        try entry.number(3, one.damage ^ 4321);
        try entry.number(4, one.daze);
        if (one.anomaly != 0) try entry.number(5, one.anomaly);
        try entry.number(6, 1234); // healing, not shown
        try record.bytes(if (one.bangboo) 2 else 1, entry.out.written());
    }
    var fight: Writer = .{ .out = .init(allocator) };
    if (options.result) |result| try fight.number(1, result);
    try fight.number(2, 3); // star
    try fight.out.writer.writeAll(&.{ 0x7d, 1, 2, 3, 4 }); // field 15 as a fixed32
    if (options.time) |time| try fight.number(20, time);
    if (options.score) |score| try fight.number(27, score);
    if (options.team) try fight.bytes(40, record.out.written());
    var report: Writer = .{ .out = .init(allocator) };
    try report.bytes(3, "something else");
    try report.bytes(options.fight_result, fight.out.written());
    return report.out.written();
}

test "the report's field numbers come from the server's pb.main.desc.zig" {
    const fields = readFields(sample_desc, .{}).?;
    try std.testing.expectEqual(Field{ .number = 9, .xor = 0 }, fields.fight_result);
    try std.testing.expectEqual(Field{ .number = 40, .xor = 0 }, fields.battle_data_record);
    try std.testing.expectEqual(Field{ .number = 3, .xor = 4321 }, fields.damage);
    try std.testing.expectEqual(Field{ .number = 5, .xor = 0 }, fields.element_abnormal_accumulation);
    // The score and result are found by number, whatever their scrambled names.
    try std.testing.expectEqual(Field{ .number = 27, .xor = 0 }, fields.score.?);
    try std.testing.expectEqual(Field{ .number = 1, .xor = 0 }, fields.result.?);
    // names.json can point them at other numbers.
    const moved = readFields(sample_desc, .{ .score_field = 15, .result_field = 2 }).?;
    try std.testing.expectEqual(@as(u32, 15), moved.score.?.number);
    try std.testing.expectEqual(@as(u32, 2), moved.result.?.number);
    // Windows line endings, as the source is checked out.
    const crlf = try std.mem.replaceOwned(u8, std.testing.allocator, sample_desc, "\n", "\r\n");
    defer std.testing.allocator.free(crlf);
    try std.testing.expectEqual(Field{ .number = 2, .xor = 0 }, readFields(crlf, .{}).?.buddy_member_data);
    try std.testing.expectEqual(Field{ .number = 27, .xor = 0 }, readFields(crlf, .{}).?.score.?);
    // A server whose report has none of these fields.
    try std.testing.expect(readFields("pub const EndBattleCsReq = struct {\n};\n", .{}) == null);
}

test "a report becomes a table of shares, sorted by damage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const names = try @import("names.zig").parse(allocator, @import("names.zig").built_in);
    const members = try decode(allocator, try sampleReport(allocator), readFields(sample_desc, .{}).?);
    try std.testing.expectEqual(@as(usize, 4), members.len);
    try std.testing.expectEqual(@as(u32, 3010), members[0].damage);
    try std.testing.expect(members[3].bangboo);
    try std.testing.expectEqualStrings(
        \\Battle 1 finished — contribution
        \\                   Damage    Daze   Anomaly
        \\  Remielle          31.0%   33.8%         —
        \\  Velina            30.3%   25.9%     23.1%
        \\  Phoenix           30.1%   36.9%     71.5%
        \\  Bangboo (54022)    8.6%    3.5%      5.4%
    , try summary(allocator, 1, members, names));

    // An agent names.json doesn't name yet, with a long name column kept aligned.
    const unnamed = try summary(allocator, 7, &.{
        .{ .id = 1991, .bangboo = false, .damage = 10000, .daze = 0, .anomaly = 0 },
        .{ .id = 1381, .bangboo = false, .damage = 0, .daze = 10000, .anomaly = 0 },
    }, names);
    try std.testing.expectEqualStrings(
        \\Battle 7 finished — contribution
        \\                    Damage    Daze   Anomaly
        \\  Agent (1991)      100.0%       —         —
        \\  Soldier 0 - Anby       —  100.0%         —
    , unnamed);
}

test "a report that can't be read gives one line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const names = try @import("names.zig").parse(allocator, @import("names.zig").built_in);
    const fields = readFields(sample_desc, .{}).?;
    try std.testing.expectError(error.Malformed, decode(allocator, &.{ 0x4a, 0xff }, fields));
    try std.testing.expectError(error.Malformed, decode(allocator, "", fields));

    try tmp.dir.writeFile(io, .{ .sub_path = "endbattle_2.pb", .data = &.{ 0x4a, 0x05, 0x01 } });
    try std.testing.expectEqualStrings("Battle 2 finished (couldn't read its contribution stats)", try describe(allocator, io, tmp.dir, 2, fields, names));
    try tmp.dir.writeFile(io, .{ .sub_path = "endbattle_3.pb", .data = try sampleReport(allocator) });
    try std.testing.expectEqualStrings("Battle 3 finished (couldn't read its contribution stats)", try describe(allocator, io, tmp.dir, 3, null, names));
    try std.testing.expect(std.mem.startsWith(u8, try describe(allocator, io, tmp.dir, 3, fields, names), "Battle 3 finished — contribution\n"));
}

test "the score and result come from FightResult's numbered fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fields = readFields(sample_desc, .{}).?;

    const battle = try readBattle(allocator, try sampleReport(allocator), fields);
    try std.testing.expectEqualSlices(u32, &.{ 1641, 1561, 1581 }, battle.team);
    try std.testing.expectEqual(@as(?u64, 2887), battle.score);
    try std.testing.expectEqual(@as(?u32, 2), battle.result);

    const unfinished = try readBattle(allocator, try sampleReportOf(allocator, .{ .result = 3 }), fields);
    try std.testing.expectEqual(@as(?u32, 3), unfinished.result);
    const unscored = try readBattle(allocator, try sampleReportOf(allocator, .{ .score = null }), fields);
    try std.testing.expectEqual(@as(?u64, null), unscored.score);

    // A field whose line has an XOR key: the report holds the score XORed with it.
    const keyed_desc = try std.mem.replaceOwned(u8, allocator, sample_desc, ".number = 27, .xor = 0", ".number = 27, .xor = 99");
    const keyed = readFields(keyed_desc, .{}).?;
    try std.testing.expectEqual(Field{ .number = 27, .xor = 99 }, keyed.score.?);
    const scrambled = try readBattle(allocator, try sampleReportOf(allocator, .{ .score = 2887 ^ 99 }), keyed);
    try std.testing.expectEqual(@as(?u64, 2887), scrambled.score);
}

test "fight_result is found by its shape in an older version's report" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    // sample_desc says the report's fight_result is field 9; this report has it at 12.
    const fields = readFields(sample_desc, .{}).?;
    const older = try sampleReportOf(allocator, .{ .fight_result = 12 });

    const battle = try readBattle(allocator, older, fields);
    try std.testing.expectEqualSlices(u32, &.{ 1641, 1561, 1581 }, battle.team);
    try std.testing.expectEqual(@as(?u64, 2887), battle.score);
    try std.testing.expectEqual(@as(usize, 4), (try decode(allocator, older, fields)).len);
}

test "the safety checks: no field, not a number, an unknown result" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fields = readFields(sample_desc, .{}).?;

    // An installed FightResult with no field 27.
    const no_score_desc = try std.mem.replaceOwned(u8, allocator, sample_desc, ".number = 27,", ".number = 28,");
    const without = readFields(no_score_desc, .{}).?;
    try std.testing.expect(without.score == null);
    try std.testing.expect(without.result != null);
    try std.testing.expectEqual(@as(?u64, null), (try readBattle(allocator, try sampleReport(allocator), without)).score);

    // Field 27 holding bytes, not a number.
    const plain = try sampleReportOf(allocator, .{ .score = null });
    var fight: Writer = .{ .out = .init(allocator) };
    try fight.out.writer.writeAll((try firstBytes(plain, 9)).?);
    try fight.bytes(27, "2887");
    var report: Writer = .{ .out = .init(allocator) };
    try report.bytes(9, fight.out.written());
    const not_a_number = try readBattle(allocator, report.out.written(), fields);
    try std.testing.expectEqual(@as(?u64, null), not_a_number.score);
    try std.testing.expectEqual(@as(?u32, 2), not_a_number.result);

    // A result that isn't 1, 2 or 3.
    const unknown = try readBattle(allocator, try sampleReportOf(allocator, .{ .result = 7 }), fields);
    try std.testing.expectEqual(@as(?u32, null), unknown.result);
    try std.testing.expectEqual(@as(?u64, 2887), unknown.score);

    try std.testing.expectError(error.Malformed, readBattle(allocator, &.{ 0x4a, 0x05, 0x01 }, fields));
}

test "the results screen's time comes from FightResult's field 20" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fields = readFields(sample_desc, .{}).?;

    const report = try readReport(allocator, try sampleReportOf(allocator, .{ .time = 183 }), fields);
    try std.testing.expectEqual(@as(?u32, 183), report.time_s);
    try std.testing.expectEqual(@as(?u64, 2887), report.score);
    try std.testing.expectEqual(@as(?u32, 2), report.result);
    try std.testing.expectEqual(@as(usize, 4), report.members.len);
    try std.testing.expect(report.members[3].bangboo);

    const untimed = try readReport(allocator, try sampleReportOf(allocator, .{ .time = null }), fields);
    try std.testing.expectEqual(@as(?u32, null), untimed.time_s);

    const older = try readReport(allocator, try sampleReportOf(allocator, .{ .time = 183, .fight_result = 12 }), fields);
    try std.testing.expectEqual(@as(?u32, 183), older.time_s);

    const keyed_desc = try std.mem.replaceOwned(u8, allocator, sample_desc, ".number = 20, .xor = 0", ".number = 20, .xor = 7");
    const keyed = readFields(keyed_desc, .{}).?;
    const scrambled = try readReport(allocator, try sampleReportOf(allocator, .{ .time = 183 ^ 7 }), keyed);
    try std.testing.expectEqual(@as(?u32, 183), scrambled.time_s);

    try std.testing.expectEqual(@as(u32, 15), readFields(sample_desc, .{ .time_field = 15 }).?.time.?.number);

    // Too big for a u32: not a time.
    const huge = try readReport(allocator, try sampleReportOf(allocator, .{ .time = null }), fields);
    try std.testing.expectEqual(@as(?u32, null), huge.time_s);
    var fight: Writer = .{ .out = .init(allocator) };
    try fight.out.writer.writeAll((try firstBytes(try sampleReportOf(allocator, .{}), 9)).?);
    try fight.number(20, @as(u64, std.math.maxInt(u32)) + 1);
    var big: Writer = .{ .out = .init(allocator) };
    try big.bytes(9, fight.out.written());
    try std.testing.expectEqual(@as(?u32, null), (try readReport(allocator, big.out.written(), fields)).time_s);
}

test "a report with no FightResult can't be read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fields = readFields(sample_desc, .{}).?;
    try std.testing.expectError(error.Malformed, readReport(allocator, &.{ 0x4a, 0x05, 0x01 }, fields));
    try std.testing.expectError(error.Malformed, readReport(allocator, "", fields));

    // Two top-level messages, neither with a battle record, neither at the described number.
    var two: Writer = .{ .out = .init(allocator) };
    try two.bytes(5, &.{ 0x08, 0x01 });
    try two.bytes(6, &.{ 0x08, 0x02 });
    try std.testing.expectError(error.Malformed, readReport(allocator, two.out.written(), fields));
}

test "a FightResult with no battle record still gives its result" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fields = readFields(sample_desc, .{}).?;

    const quit = try sampleReportOf(allocator, .{ .team = false, .score = null, .result = 3 });
    const report = try readReport(allocator, quit, fields);
    try std.testing.expectEqual(@as(usize, 0), report.members.len);
    try std.testing.expectEqual(@as(?u32, 3), report.result);
    try std.testing.expectEqual(@as(?u64, null), report.score);
    try std.testing.expectEqual(@as(?u32, null), report.time_s);

    // At a number other than the described 9: the only top-level message.
    const moved = try sampleReportOf(allocator, .{ .team = false, .score = null, .result = 3, .fight_result = 12 });
    const found = try readReport(allocator, moved, fields);
    try std.testing.expectEqual(@as(usize, 0), found.members.len);
    try std.testing.expectEqual(@as(?u32, 3), found.result);

    // readBattle names battle folders and keeps refusing both.
    try std.testing.expectError(error.Malformed, readBattle(allocator, quit, fields));
    try std.testing.expectError(error.Malformed, readBattle(allocator, moved, fields));
}

test "3.5.2 report decodes with the client field list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const desc =
        \\pub const EndBattleCsReq = struct {
        \\    pub const fight_result_field_desc: FieldDesc = .{ .number = 7, .xor = 0 };
        \\};
        \\pub const FightResult = struct {
        \\    pub const star_field_desc: FieldDesc = .{ .number = 2, .xor = 0 };
        \\    pub const result_elapsed_seconds_field_desc: FieldDesc = .{ .number = 20, .xor = 0 };
        \\    pub const result_score_field_desc: FieldDesc = .{ .number = 27, .xor = 0 };
        \\    pub const battle_data_record_field_desc: FieldDesc = .{ .number = 40, .xor = 0 };
        \\};
        \\pub const BattleDataRecord = struct {
        \\    pub const avatar_member_list_field_desc: FieldDesc = .{ .number = 1, .xor = 0 };
        \\    pub const buddy_member_data_field_desc: FieldDesc = .{ .number = 2, .xor = 0 };
        \\};
        \\pub const BattleRecordMemberData = struct {
        \\    pub const avatar_id_field_desc: FieldDesc = .{ .number = 1, .xor = 0 };
        \\    pub const buddy_id_field_desc: FieldDesc = .{ .number = 2, .xor = 0 };
        \\    pub const damage_field_desc: FieldDesc = .{ .number = 3, .xor = 0 };
        \\    pub const stun_field_desc: FieldDesc = .{ .number = 4, .xor = 0 };
        \\    pub const element_abnormal_accumulation_field_desc: FieldDesc = .{ .number = 5, .xor = 0 };
        \\};
        \\
    ;
    const fields = readFields(desc, .{}).?;
    try std.testing.expectEqual(@as(u32, 7), fields.fight_result.number);

    // A made-up 3.5.2 report: field 7 holds the FightResult; three members with known shares.
    var record: Writer = .{ .out = .init(allocator) };
    const team = [_][4]u32{ .{ 1001, 5000, 2000, 0 }, .{ 1002, 3000, 6000, 10000 }, .{ 1003, 2000, 2000, 0 } };
    for (team) |one| {
        var entry: Writer = .{ .out = .init(allocator) };
        try entry.number(1, one[0]);
        try entry.number(3, one[1]);
        try entry.number(4, one[2]);
        if (one[3] != 0) try entry.number(5, one[3]);
        try record.bytes(1, entry.out.written());
    }
    var fight: Writer = .{ .out = .init(allocator) };
    try fight.number(2, 3);
    try fight.number(20, 61);
    try fight.number(27, 9999);
    try fight.bytes(40, record.out.written());
    var report: Writer = .{ .out = .init(allocator) };
    try report.bytes(7, fight.out.written());

    const read = try readReport(allocator, report.out.written(), fields);
    try std.testing.expectEqual(@as(?u64, 9999), read.score);
    try std.testing.expectEqual(@as(?u32, 61), read.time_s);
    try std.testing.expectEqual(@as(usize, 3), read.members.len);
    try std.testing.expectEqual(@as(u32, 1002), read.members[1].id);
    try std.testing.expectEqual(@as(u32, 5000), read.members[0].damage);
    try std.testing.expectEqual(@as(u32, 6000), read.members[1].daze);
    try std.testing.expectEqual(@as(u32, 10000), read.members[1].anomaly);
    const members = try decode(allocator, report.out.written(), fields);
    try std.testing.expectEqual(@as(usize, 3), members.len);
    // The old fixed list's XOR key on damage would give wrong shares: the client list is what counts.
    const old = try decode(allocator, report.out.written(), readFields(sample_desc, .{}).?);
    try std.testing.expect(old[0].damage != 5000);
}

test "a client's field list falls back to names.json's numbers; the main list doesn't" {
    // 3.5.2's list declares no FightResult field 1.
    const desc =
        \\pub const EndBattleCsReq = struct {
        \\    pub const fight_result_field_desc: FieldDesc = .{ .number = 7, .xor = 0 };
        \\};
        \\pub const FightResult = struct {
        \\    pub const star_field_desc: FieldDesc = .{ .number = 2, .xor = 0 };
        \\    pub const battle_data_record_field_desc: FieldDesc = .{ .number = 40, .xor = 0 };
        \\};
        \\pub const BattleDataRecord = struct {
        \\    pub const avatar_member_list_field_desc: FieldDesc = .{ .number = 1, .xor = 0 };
        \\    pub const buddy_member_data_field_desc: FieldDesc = .{ .number = 2, .xor = 0 };
        \\};
        \\pub const BattleRecordMemberData = struct {
        \\    pub const avatar_id_field_desc: FieldDesc = .{ .number = 1, .xor = 0 };
        \\    pub const buddy_id_field_desc: FieldDesc = .{ .number = 2, .xor = 0 };
        \\    pub const damage_field_desc: FieldDesc = .{ .number = 3, .xor = 0 };
        \\    pub const stun_field_desc: FieldDesc = .{ .number = 4, .xor = 0 };
        \\    pub const element_abnormal_accumulation_field_desc: FieldDesc = .{ .number = 5, .xor = 0 };
        \\};
        \\
    ;
    const client = readClientFields(desc, .{}).?;
    try std.testing.expectEqual(Field{ .number = 1, .xor = 0 }, client.result.?);
    // Only the result falls back: a missing score or time stays missing, never a guessed number.
    try std.testing.expect(client.score == null and client.time == null);
    const main = readFields(desc, .{}).?;
    try std.testing.expect(main.result == null and main.score == null and main.time == null);
}

test "a client's field list: only a missing result falls back; a missing score or time stays null" {
    const head =
        \\pub const EndBattleCsReq = struct {
        \\    pub const fight_result_field_desc: FieldDesc = .{ .number = 7, .xor = 0 };
        \\};
        \\pub const FightResult = struct {
        \\    pub const battle_data_record_field_desc: FieldDesc = .{ .number = 40, .xor = 0 };
    ;
    const tail =
        \\};
        \\pub const BattleDataRecord = struct {
        \\    pub const avatar_member_list_field_desc: FieldDesc = .{ .number = 1, .xor = 0 };
        \\    pub const buddy_member_data_field_desc: FieldDesc = .{ .number = 2, .xor = 0 };
        \\};
        \\pub const BattleRecordMemberData = struct {
        \\    pub const avatar_id_field_desc: FieldDesc = .{ .number = 1, .xor = 0 };
        \\    pub const buddy_id_field_desc: FieldDesc = .{ .number = 2, .xor = 0 };
        \\    pub const damage_field_desc: FieldDesc = .{ .number = 3, .xor = 0 };
        \\    pub const stun_field_desc: FieldDesc = .{ .number = 4, .xor = 0 };
        \\    pub const element_abnormal_accumulation_field_desc: FieldDesc = .{ .number = 5, .xor = 0 };
        \\};
        \\
    ;
    const score = "\n    pub const a_field_desc: FieldDesc = .{ .number = 27, .xor = 5 };";
    const result = "\n    pub const b_field_desc: FieldDesc = .{ .number = 1, .xor = 7 };";
    const time = "\n    pub const c_field_desc: FieldDesc = .{ .number = 20, .xor = 9 };";
    var buffer: [2048]u8 = undefined;
    // No field 27: the score stays missing; the declared result and time are used as declared.
    const no_score = readClientFields(try std.fmt.bufPrint(&buffer, "{s}{s}{s}\n{s}", .{ head, result, time, tail }), .{}).?;
    try std.testing.expect(no_score.score == null);
    try std.testing.expectEqual(Field{ .number = 1, .xor = 7 }, no_score.result.?);
    try std.testing.expectEqual(Field{ .number = 20, .xor = 9 }, no_score.time.?);
    // No field 1: the result falls back to names.json's number with no XOR key.
    const no_result = readClientFields(try std.fmt.bufPrint(&buffer, "{s}{s}{s}\n{s}", .{ head, score, time, tail }), .{}).?;
    try std.testing.expectEqual(Field{ .number = 1, .xor = 0 }, no_result.result.?);
    try std.testing.expectEqual(Field{ .number = 27, .xor = 5 }, no_result.score.?);
    // No field 20: the time stays missing.
    const no_time = readClientFields(try std.fmt.bufPrint(&buffer, "{s}{s}{s}\n{s}", .{ head, score, result, tail }), .{}).?;
    try std.testing.expect(no_time.time == null);
}

test "real Kaysanrooms battles decode (only with ZZZPSTOOLS_KAYSAN_BATTLES=<folder of copies>)" {
    // The owner's two battle files and pb.client352.desc.zig, copied into a scratch folder. Nothing
    // is written or committed; the numbers are printed for the owner to compare with the game.
    const folder = std.testing.environ.getAlloc(std.testing.allocator, "ZZZPSTOOLS_KAYSAN_BATTLES") catch return error.SkipZigTest;
    defer std.testing.allocator.free(folder);
    if (folder.len == 0) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();
    const desc = try cwd.readFileAlloc(io, try std.fs.path.join(allocator, &.{ folder, "pb.client352.desc.zig" }), allocator, .limited(64 * 1024 * 1024));
    const fields = readClientFields(desc, .{}).?;
    var n: u32 = 1;
    while (n < 100) : (n += 1) {
        const name = try std.fmt.allocPrint(allocator, "endbattle_{d}.pb", .{n});
        const bytes = cwd.readFileAlloc(io, try std.fs.path.join(allocator, &.{ folder, name }), allocator, .limited(64 * 1024 * 1024)) catch break;
        const report = try readReport(allocator, bytes, fields);
        std.debug.print("\n{s}: score={?d} result={?d} time={?d}s\n", .{ name, report.score, report.result, report.time_s });
        for (report.members) |one| {
            std.debug.print("  id={d} bangboo={} damage={d} daze={d} anomaly={d}\n", .{ one.id, one.bangboo, one.damage, one.daze, one.anomaly });
        }
        try std.testing.expect(report.members.len > 0);
    }
    try std.testing.expect(n > 1);
}
