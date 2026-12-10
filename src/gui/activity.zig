//! The Activity list: what the window shows under its header. The newest messages are kept
//! (up to `capacity`) so "Show all" and "Copy" have something to give.

const std = @import("std");
const events = @import("../events.zig");
const log = @import("../log.zig");

pub const capacity = 3000;

/// A line is cut at this many bytes.
const max_text = 4096;

const Line = struct {
    time: log.Time,
    level: events.Level,
    text: []u8,
};

pub const Activity = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    /// Oldest first. Each line's text is owned by `gpa`.
    lines: std.ArrayList(Line) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) Activity {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(self: *Activity) void {
        for (self.lines.items) |line| self.gpa.free(line.text);
        self.lines.deinit(self.gpa);
    }

    /// Thread-safe (std.Io.Mutex). Text is copied, cut at 4 KiB; the oldest line goes past `capacity`.
    /// If there is no memory for the line, it is dropped.
    pub fn add(self: *Activity, time: log.Time, level: events.Level, text: []const u8) void {
        const copy = self.gpa.dupe(u8, cut(text)) catch return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.lines.append(self.gpa, .{ .time = time, .level = level, .text = copy }) catch {
            self.gpa.free(copy);
            return;
        };
        if (self.lines.items.len > capacity) {
            self.gpa.free(self.lines.items[0].text);
            _ = self.lines.orderedRemove(0);
        }
    }

    /// The newest line as the `activity` event's data, or null.
    pub fn latest(self: *Activity, allocator: std.mem.Allocator) !?[]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.lines.items.len == 0) return null;
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        try writeLine(&out.writer, self.lines.items[self.lines.items.len - 1]);
        return try out.toOwnedSlice();
    }

    /// Every line, newest first, as a JSON array (Show all).
    pub fn json(self: *Activity, allocator: std.mem.Allocator) ![]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        try out.writer.writeByte('[');
        var i = self.lines.items.len;
        var first = true;
        while (i > 0) {
            i -= 1;
            if (!first) try out.writer.writeByte(',');
            first = false;
            try writeLine(&out.writer, self.lines.items[i]);
        }
        try out.writer.writeByte(']');
        return try out.toOwnedSlice();
    }

    /// Every line, oldest first: "14:02:11 Warning: text\n" (Copy). Labels as the CLI: Warning:, Error:, none for info and success.
    pub fn copyText(self: *Activity, allocator: std.mem.Allocator) ![]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        for (self.lines.items) |line| {
            try writeTime(&out.writer, line.time);
            try out.writer.writeByte(' ');
            switch (line.level) {
                .info, .success => {},
                .warning => try out.writer.writeAll("Warning: "),
                .failure => try out.writer.writeAll("Error: "),
            }
            try out.writer.print("{s}\n", .{line.text});
        }
        return try out.toOwnedSlice();
    }
};

fn writeTime(w: *std.Io.Writer, time: log.Time) !void {
    try w.print("{d:0>2}:{d:0>2}:{d:0>2}", .{ time.hour, time.minute, time.second });
}

fn writeLine(w: *std.Io.Writer, line: Line) !void {
    try writeParts(w, line.time, line.level, line.text);
}

fn writeParts(w: *std.Io.Writer, time: log.Time, level: events.Level, text: []const u8) !void {
    try w.writeAll("{\"time\":\"");
    try writeTime(w, time);
    try w.print("\",\"level\":\"{t}\",\"text\":", .{level});
    try std.json.Stringify.value(text, .{}, w);
    try w.writeByte('}');
}

/// One line as the `activity` event's data, as `latest` gives it once `add` has kept it
/// (text cut at 4 KiB the same way). For the worker, which sends each line as it's added.
pub fn lineJson(allocator: std.mem.Allocator, time: log.Time, level: events.Level, text: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try writeParts(&out.writer, time, level, cut(text));
    return out.toOwnedSlice();
}

/// `text` cut at 4 KiB, backed up to a character boundary so the JSON stays valid UTF-8.
fn cut(text: []const u8) []const u8 {
    if (text.len <= max_text) return text;
    var end: usize = max_text;
    // A continuation byte is 10xxxxxx; back up to the byte that starts the character.
    while (end > 0 and text[end] & 0xC0 == 0x80) end -= 1;
    return text[0..end];
}

const t1402: log.Time = .{ .hour = 14, .minute = 2, .second = 11 };

test "the Activity keeps the newest 3,000 lines and lets the rest go" {
    const gpa = std.testing.allocator;
    var activity = Activity.init(gpa, std.testing.io);
    defer activity.deinit();
    var buffer: [32]u8 = undefined;
    for (1..3006) |n| activity.add(t1402, .info, std.fmt.bufPrint(&buffer, "line {d}", .{n}) catch unreachable);
    try std.testing.expectEqual(@as(usize, capacity), activity.lines.items.len);

    const text = try activity.json(gpa);
    defer gpa.free(text);
    const parsed = try std.json.parseFromSlice([]const struct { time: []const u8, level: []const u8, text: []const u8 }, gpa, text, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 3000), parsed.value.len);
    try std.testing.expectEqualStrings("line 3005", parsed.value[0].text);
    try std.testing.expectEqualStrings("line 6", parsed.value[2999].text);
}

test "Show all lists the lines newest first, with times and levels" {
    const gpa = std.testing.allocator;
    var activity = Activity.init(gpa, std.testing.io);
    defer activity.deinit();
    try std.testing.expect((try activity.latest(gpa)) == null);
    activity.add(t1402, .warning, "Live audio is skipped \"this\" time");
    const text = try activity.json(gpa);
    defer gpa.free(text);
    try std.testing.expectEqualStrings("[{\"time\":\"14:02:11\",\"level\":\"warning\",\"text\":\"Live audio is skipped \\\"this\\\" time\"}]", text);

    activity.add(.{ .hour = 9, .minute = 5, .second = 3 }, .success, "Done.");
    const newest = (try activity.latest(gpa)).?;
    defer gpa.free(newest);
    try std.testing.expectEqualStrings("{\"time\":\"09:05:03\",\"level\":\"success\",\"text\":\"Done.\"}", newest);
}

test "a line sent on its own is written as the Activity writes its newest line" {
    const gpa = std.testing.allocator;
    var activity = Activity.init(gpa, std.testing.io);
    defer activity.deinit();
    const long: [5000]u8 = @splat('x');
    for ([_][]const u8{ "Live audio is skipped \"this\" time", &long }) |text| {
        activity.add(t1402, .warning, text);
        const newest = (try activity.latest(gpa)).?;
        defer gpa.free(newest);
        const alone = try lineJson(gpa, t1402, .warning, text);
        defer gpa.free(alone);
        try std.testing.expectEqualStrings(newest, alone);
    }
}

test "Copy gives the lines oldest first, labelled as the command line labels them" {
    const gpa = std.testing.allocator;
    var activity = Activity.init(gpa, std.testing.io);
    defer activity.deinit();
    activity.add(t1402, .info, "Ready.");
    activity.add(.{ .hour = 14, .minute = 2, .second = 12 }, .failure, "The server didn't build.");
    const text = try activity.copyText(gpa);
    defer gpa.free(text);
    try std.testing.expectEqualStrings("14:02:11 Ready.\n14:02:12 Error: The server didn't build.\n", text);
}

test "the 4 KiB cut never splits a character" {
    const gpa = std.testing.allocator;
    const text = try std.mem.concat(gpa, u8, &.{ &@as([4095]u8, @splat('a')), "\xc3\xbc" });
    defer gpa.free(text);
    var activity = Activity.init(gpa, std.testing.io);
    defer activity.deinit();
    activity.add(t1402, .info, text);
    // The "ü" is 2 bytes and would straddle the cut, so it goes whole.
    try std.testing.expectEqual(@as(usize, 4095), activity.lines.items[0].text.len);
    const json = try lineJson(gpa, t1402, .info, text);
    defer gpa.free(json);
    try std.testing.expect(std.unicode.utf8ValidateSlice(json));
    try std.testing.expect(std.mem.indexOf(u8, json, "\xc3\xbc") == null);
}
