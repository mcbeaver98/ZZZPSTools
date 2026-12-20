//! Building the server and the patch from source, and collecting the programs they make.

const std = @import("std");
const sourcetable = @import("sourcetable.zig");

pub const Kind = sourcetable.Part;

pub const Ran = struct {
    ok: bool,
    /// Everything the program printed.
    output: []const u8,
};

/// Runs programs. `Processes` really runs them; tests pretend.
pub const Runner = struct {
    context: ?*anyopaque,
    runFn: *const fn (context: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, cwd: []const u8) anyerror!Ran,
};

pub const Processes = struct {
    pub fn runner(self: *Processes) Runner {
        return .{ .context = self, .runFn = run };
    }

    fn run(_: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, cwd: []const u8) anyerror!Ran {
        const result = try std.process.run(allocator, io, .{
            .argv = argv,
            .cwd = .{ .path = cwd },
            .stdout_limit = .limited(64 * 1024 * 1024),
            .stderr_limit = .limited(64 * 1024 * 1024),
        });
        return .{ .ok = result.term.success(), .output = try std.mem.concat(allocator, u8, &.{ result.stdout, result.stderr }) };
    }
};

pub const Request = struct {
    /// Words the log and names the out folder.
    kind: Kind,
    /// The arguments to `zig build` and the programs kept, from the server's table entry.
    step: sourcetable.Build,
    zig_exe: []const u8,
    /// Zig's shared cache, `toolchain/zig-cache`.
    zig_cache: []const u8,
    source_dir: []const u8,
    /// Where the finished programs go, e.g. `builds/<folder>/server`.
    out_dir: []const u8,
    /// `build.log`; gets everything the build prints.
    log: *std.Io.Writer,
    /// Set to the name of the program that isn't there, on `error.BuildOutputMissing`.
    missing: ?*[]const u8 = null,
};

/// Builds `request.source_dir` and copies its programs to `request.out_dir`.
/// `error.BuildFailed` if the build fails; `error.BuildOutputMissing` if it worked
/// but a program isn't there (usually antivirus), named in `request.missing`.
pub fn build(allocator: std.mem.Allocator, io: std.Io, runner: Runner, request: Request) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(allocator, &.{ request.zig_exe, "build" });
    try argv.appendSlice(allocator, request.step.args);
    try argv.appendSlice(allocator, &.{ "--global-cache-dir", request.zig_cache });
    const joined = try std.mem.join(allocator, " ", request.step.args);
    try request.log.print("== Building the {t}: zig build {s} (in {s})\n", .{ request.kind, joined, request.source_dir });
    const ran = try runner.runFn(runner.context, allocator, io, argv.items, request.source_dir);
    try request.log.writeAll(ran.output);
    try request.log.print("== {s}\n\n", .{if (ran.ok) "Finished" else "Failed"});
    try request.log.flush();
    if (!ran.ok) return error.BuildFailed;

    const cwd = std.Io.Dir.cwd();
    var bin = try cwd.openDir(io, try std.fs.path.join(allocator, &.{ request.source_dir, "zig-out", "bin" }), .{});
    defer bin.close(io);
    var out = try cwd.createDirPathOpen(io, request.out_dir, .{});
    defer out.close(io);
    for (request.step.outputs) |name| {
        bin.copyFile(name, out, name, io, .{}) catch |err| {
            if (err != error.FileNotFound) return err;
            if (request.missing) |slot| slot.* = name;
            return error.BuildOutputMissing;
        };
    }
}

/// The last `count` lines of `text`, for showing what went wrong.
pub fn lastLines(text: []const u8, count: usize) []const u8 {
    const trimmed = std.mem.trimEnd(u8, text, "\r\n");
    var lines: usize = 0;
    var index = trimmed.len;
    while (index > 0) : (index -= 1) {
        if (trimmed[index - 1] != '\n') continue;
        lines += 1;
        if (lines == count) return trimmed[index..];
    }
    return trimmed;
}

test "a build runs zig with the right flags and keeps only the programs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try tmp.dir.createDirPath(io, "source");
    var builds: @import("testing.zig").FakeBuilds = .{};
    var log: std.Io.Writer.Allocating = .init(allocator);

    try build(allocator, io, builds.runner(), .{
        .kind = .patch,
        .step = try sourcetable.buildFor(allocator, .battlestats, .patch, "CNBetaWin3.3.4"),
        .zig_exe = "zig.exe",
        .zig_cache = "cache",
        .source_dir = try std.fs.path.join(allocator, &.{ root, "source" }),
        .out_dir = try std.fs.path.join(allocator, &.{ root, "build", "patch" }),
        .log = &log.writer,
    });
    _ = try tmp.dir.statFile(io, "build/patch/remielle.exe", .{});
    _ = try tmp.dir.statFile(io, "build/patch/thaumiel.dll", .{});
    try std.testing.expect(std.mem.indexOf(u8, log.written(), "zig build -Doptimize=ReleaseSmall") != null);
    try std.testing.expect(std.mem.indexOf(u8, log.written(), "pretend build output") != null);
}

test "a Kaysanrooms patch build keeps the launcher and the base DLL named for its version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try tmp.dir.createDirPath(io, "source");
    var builds: @import("testing.zig").FakeBuilds = .{};
    var log: std.Io.Writer.Allocating = .init(allocator);

    try build(allocator, io, builds.runner(), .{
        .kind = .patch,
        .step = try sourcetable.buildFor(allocator, .kaysanrooms, .patch, "CNBetaWin3.5.2"),
        .zig_exe = "zig.exe",
        .zig_cache = "cache",
        .source_dir = try std.fs.path.join(allocator, &.{ root, "source" }),
        .out_dir = try std.fs.path.join(allocator, &.{ root, "build", "patch" }),
        .log = &log.writer,
    });
    _ = try tmp.dir.statFile(io, "build/patch/kaysan.exe", .{});
    _ = try tmp.dir.statFile(io, "build/patch/kaysan_base_352.dll", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "build/patch/kaysan_ui_352.dll", .{}));
    try std.testing.expect(std.mem.indexOf(u8, log.written(), "zig build launcher -Doptimize=ReleaseSafe") != null);
}

test "a failed build says so and leaves nothing to install" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try tmp.dir.createDirPath(io, "source");
    var builds: @import("testing.zig").FakeBuilds = .{ .fail = .server };
    var log: std.Io.Writer.Allocating = .init(allocator);

    try std.testing.expectError(error.BuildFailed, build(allocator, io, builds.runner(), .{
        .kind = .server,
        .step = sourcetable.of(.battlestats).server_build,
        .zig_exe = "zig.exe",
        .zig_cache = "cache",
        .source_dir = try std.fs.path.join(allocator, &.{ root, "source" }),
        .out_dir = try std.fs.path.join(allocator, &.{ root, "build", "server" }),
        .log = &log.writer,
    }));
    try std.testing.expect(std.mem.indexOf(u8, log.written(), "pretend failure") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "build/server", .{}));
}

test "the end of a log is shown line by line" {
    try std.testing.expectEqualStrings("c\nd", lastLines("a\nb\nc\nd\n", 2));
    try std.testing.expectEqualStrings("a\nb", lastLines("a\nb", 5));
    try std.testing.expectEqualStrings("", lastLines("", 3));
}
