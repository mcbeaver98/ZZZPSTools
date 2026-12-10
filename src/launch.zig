//! Starting the game through the patch's `remielle.exe`, as administrator, and watching
//! the process list for the game (spec section 7.1, steps 5 and 6).

const std = @import("std");
const game = @import("game.zig");
const state_mod = @import("state.zig");
const win = @import("win.zig");
const Events = @import("events.zig").Events;
const System = @import("system.zig").System;

/// Starts `remielle.exe` in the game folder as administrator: one UAC prompt. It starts the
/// game with the patch and exits. `error.Reported`, explained, when the prompt is declined
/// or `remielle.exe` is gone. `root` is the ZZZPSTools folder.
pub fn start(allocator: std.mem.Allocator, system: System, events: Events, root: []const u8, installed: state_mod.Game) !void {
    const exe = try std.fs.path.join(allocator, &.{ installed.folder, "remielle.exe" });
    events.say(.info, "Starting the game. Windows asks for permission first, because remielle.exe needs administrator rights.", .{});
    const result = system.runAsAdmin(allocator, exe, installed.folder) catch |err| switch (err) {
        error.FileNotFound => return game.explainAntivirus(events, installed.folder, root, "remielle.exe"),
        else => |e| return e,
    };
    if (result == .declined) {
        events.say(.failure, "The permission prompt was declined, so the game wasn't started.", .{});
        events.say(.info, "remielle.exe needs administrator rights to start the game with the patch. Run `ZZZPSTools run` again and choose Yes.", .{});
        return error.Reported;
    }
}

/// Follows the game's program in the process list: it should appear within a minute of
/// the launch, and when it closes the session is over.
pub const Watch = struct {
    exe_name: []const u8,
    launched_at: i64,
    seen: bool = false,

    pub const timeout_ms = 60_000;
    pub const Change = enum { none, started, closed, never_started };

    /// What changed, given the time and the programs running now.
    pub fn update(self: *Watch, now: i64, running: []const win.Process) Change {
        const present = win.anyNamed(running, self.exe_name);
        if (self.seen) return if (present) .none else .closed;
        if (present) {
            self.seen = true;
            return .started;
        }
        return if (now - self.launched_at >= timeout_ms) .never_started else .none;
    }
};

/// Explains a game that didn't appear within a minute, and returns `error.Reported`.
pub fn explainNeverStarted(events: Events, root: []const u8, installed: state_mod.Game) error{Reported} {
    events.say(.failure, "The game didn't start within {d} seconds.", .{Watch.timeout_ms / 1000});
    events.say(.info, "If a \"Thaumiel\" message appeared, it says what went wrong. Otherwise antivirus software may have blocked remielle.exe or thaumiel.dll: add exclusions for the ZZZPSTools folder ({s}) and the game folder ({s}). In Windows Security: Virus & threat protection > Manage settings > Exclusions > Add an exclusion > Folder.", .{ root, installed.folder });
    return error.Reported;
}

test "the game is watched until it appears, then until it closes" {
    var watch: Watch = .{ .exe_name = "ZenlessZoneZeroBeta.exe", .launched_at = 1000 };
    const none = [_]win.Process{.{ .pid = 1, .name = "explorer.exe" }};
    const playing = [_]win.Process{ .{ .pid = 1, .name = "explorer.exe" }, .{ .pid = 2, .name = "zenlesszonezerobeta.exe" } };
    try std.testing.expectEqual(Watch.Change.none, watch.update(3000, &none));
    try std.testing.expectEqual(Watch.Change.started, watch.update(5000, &playing));
    try std.testing.expectEqual(Watch.Change.none, watch.update(90_000, &playing));
    try std.testing.expectEqual(Watch.Change.closed, watch.update(92_000, &none));

    var late: Watch = .{ .exe_name = "ZenlessZoneZeroBeta.exe", .launched_at = 1000 };
    try std.testing.expectEqual(Watch.Change.none, late.update(60_999, &none));
    try std.testing.expectEqual(Watch.Change.never_started, late.update(61_000, &none));
}
