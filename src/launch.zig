//! Starting the game through the patch's `remielle.exe`, as administrator, and watching
//! the process list for the game (spec section 7.1, steps 5 and 6).

const std = @import("std");
const game = @import("game.zig");
const sourcetable = @import("sourcetable.zig");
const state_mod = @import("state.zig");
const win = @import("win.zig");
const Events = @import("events.zig").Events;
const System = @import("system.zig").System;

/// Starts `launcher` (the installed build's server's, e.g. `remielle.exe`) in the game folder as
/// administrator: one UAC prompt. It starts the game with the patch and exits. `error.Reported`,
/// explained, when the prompt is declined or the launcher is gone. `root` is the ZZZPSTools folder.
pub fn start(allocator: std.mem.Allocator, system: System, events: Events, root: []const u8, installed: state_mod.Game, launcher: []const u8) !void {
    const exe = try std.fs.path.join(allocator, &.{ installed.folder, launcher });
    events.say(.info, "Starting the game. Windows asks for permission first, because {s} needs administrator rights.", .{launcher});
    const result = system.runAsAdmin(allocator, exe, installed.folder) catch |err| switch (err) {
        error.FileNotFound => return game.explainAntivirus(events, installed.folder, root, launcher),
        else => |e| return e,
    };
    if (result == .declined) {
        events.say(.failure, "The permission prompt was declined, so the game wasn't started.", .{});
        events.say(.info, "{s} needs administrator rights to start the game with the patch. Run `ZZZPSTools run` again and choose Yes.", .{launcher});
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
/// The patch's message sentence is said only for a server whose patch shows one; the files named
/// are `source`'s own, for client `version`.
pub fn explainNeverStarted(allocator: std.mem.Allocator, events: Events, root: []const u8, installed: state_mod.Game, source: sourcetable.Source, version: []const u8) error{Reported} {
    events.say(.failure, "The game didn't start within {d} seconds.", .{Watch.timeout_ms / 1000});
    const d = sourcetable.of(source);
    const files = sourcetable.patchFilesText(allocator, source, version) catch d.launcher;
    if (d.patch_message) |message| {
        events.say(.info, "If a \"{s}\" message appeared, it says what went wrong. Otherwise antivirus software may have blocked {s}: add exclusions for the ZZZPSTools folder ({s}) and the game folder ({s}). In Windows Security: Virus & threat protection > Manage settings > Exclusions > Add an exclusion > Folder.", .{ message, files, root, installed.folder });
    } else {
        events.say(.info, "Antivirus software may have blocked {s}: add exclusions for the ZZZPSTools folder ({s}) and the game folder ({s}). In Windows Security: Virus & threat protection > Manage settings > Exclusions > Add an exclusion > Folder.", .{ files, root, installed.folder });
    }
    return error.Reported;
}

test "a game that never started: each server's own files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const installed: state_mod.Game = .{ .folder = "C:\\game", .exe_name = "ZenlessZoneZeroBeta.exe" };
    var upstream: @import("events.zig").Recorder = .init(allocator, &.{});
    try std.testing.expectEqual(error.Reported, explainNeverStarted(allocator, upstream.events(), "C:\\zzz", installed, .battlestats, "CNBetaWin3.5.2"));
    try std.testing.expect(upstream.saw("info: If a \"Thaumiel\" message appeared, it says what went wrong. Otherwise antivirus software may have blocked remielle.exe or thaumiel.dll: add exclusions for the ZZZPSTools folder (C:\\zzz) and the game folder (C:\\game)."));
    var kaysan: @import("events.zig").Recorder = .init(allocator, &.{});
    try std.testing.expectEqual(error.Reported, explainNeverStarted(allocator, kaysan.events(), "C:\\zzz", installed, .kaysanrooms, "CNBetaWin3.5.2"));
    try std.testing.expect(kaysan.saw("info: Antivirus software may have blocked kaysan.exe, kaysan_base_352.dll or kaysan_ui_352.dll: add exclusions for the ZZZPSTools folder (C:\\zzz) and the game folder (C:\\game)."));
    try std.testing.expect(!kaysan.saw("Thaumiel"));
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
