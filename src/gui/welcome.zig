//! The first launch's engine side (gui-design spec 6): the folder check behind the welcome page.
//! The page only draws what `facts` gives it.

const std = @import("std");
const setup = @import("../setup.zig");
const worker = @import("worker.zig");
const wording = @import("wording.zig");
const layout_mod = @import("../layout.zig");

/// The task's title, for the command table and its log heading.
pub const first_title = "Setting up ZZZPSTools";

/// The card over the welcome page for a folder ZZZPSTools can't work from.
const folder_heading = "ZZZPSTools can't work from here";

/// The `welcome` look's reply: `{"folder_problem":null}`, or the problem's heading, what's wrong,
/// and what to do, in the window's words. The same check setup makes, so the window shows the
/// refusal before Get started instead of after it.
pub fn facts(look: worker.Look, _: std.json.Value) ![]const u8 {
    const a = look.allocator;
    const problem = layout_mod.checkRoot(look.layout.root) orelse
        return std.json.Stringify.valueAlloc(a, .{ .folder_problem = null }, .{});
    const said = try setup.rootWords(a, problem, look.layout.root);
    const note = if (try wording.forWindow(a, wording.rows, said.note)) |found| found.text else said.note;
    return std.json.Stringify.valueAlloc(a, .{
        .folder_problem = .{ .heading = folder_heading, .text = said.text, .note = note },
    }, .{});
}

const settingsfile = @import("settingsfile.zig");
const World = setup.World;
const changes_mod = @import("changes.zig");

fn lookAt(world: *World, root: []const u8) worker.Look {
    return .{
        .allocator = world.allocator,
        .io = std.testing.io,
        .layout = .{ .root = root },
        .system = world.system.system(),
        .settings = settingsfile.Settings{},
        .servers = .stopped,
        .task_label = null,
        .version = "0.1.0",
        .net = world.fake.net(),
        .now = world.now,
        .newer_release = null,
        .changes = &changes_mod.idle_for_tests,
    };
}

test "the folder check refuses Program Files and long paths in the program's own words" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try World.init(a);
    defer world.deinit();

    const inside = try facts(lookAt(world, "C:\\Program Files\\ZZZPSTools"), .null);
    try std.testing.expectEqualStrings(
        "{\"folder_problem\":{\"heading\":\"ZZZPSTools can't work from here\"," ++
            "\"text\":\"ZZZPSTools can't work from inside Program Files, because writing there needs administrator rights.\"," ++
            "\"note\":\"Move the ZZZPSTools folder somewhere shorter that you own, for example C:\\\\ZZZPSTools, then open it again.\"}}",
        inside,
    );

    const long = try std.fmt.allocPrint(a, "C:\\{s}", .{&@as([120]u8, @splat('x'))});
    const too_long = try facts(lookAt(world, long), .null);
    try std.testing.expect(std.mem.indexOf(u8, too_long, "\"text\":\"The ZZZPSTools folder's path is too long (123 characters; the limit is 120): C:\\\\xxx") != null);
    try std.testing.expect(std.mem.indexOf(u8, too_long, ", then open it again.\"}}") != null);

    try std.testing.expectEqualStrings("{\"folder_problem\":null}", try facts(lookAt(world, "C:\\ZZZPSTools"), .null));
}
