//! Building the server and the patch from source, and collecting the programs they make.

const std = @import("std");

pub const Kind = enum { server, patch };

pub fn optimizeFlag(kind: Kind) []const u8 {
    return switch (kind) {
        .server => "-Doptimize=ReleaseSafe",
        .patch => "-Doptimize=ReleaseSmall",
    };
}

/// The programs each build makes in `zig-out/bin`. Nothing else is kept.
pub fn outputs(kind: Kind) []const []const u8 {
    return switch (kind) {
        .server => &.{ "remielle-dpsv.exe", "remielle-sdksv.exe", "remielle-gamesv.exe" },
        .patch => &.{ "remielle.exe", "thaumiel.dll" },
    };
}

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
    kind: Kind,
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
    const argv = [_][]const u8{ request.zig_exe, "build", optimizeFlag(request.kind), "--global-cache-dir", request.zig_cache };
    try request.log.print("== Building the {t}: zig build {s} (in {s})\n", .{ request.kind, optimizeFlag(request.kind), request.source_dir });
    const ran = try runner.runFn(runner.context, allocator, io, &argv, request.source_dir);
    try request.log.writeAll(ran.output);
    try request.log.print("== {s}\n\n", .{if (ran.ok) "Finished" else "Failed"});
    try request.log.flush();
    if (!ran.ok) return error.BuildFailed;

    const cwd = std.Io.Dir.cwd();
    var bin = try cwd.openDir(io, try std.fs.path.join(allocator, &.{ request.source_dir, "zig-out", "bin" }), .{});
    defer bin.close(io);
    var out = try cwd.createDirPathOpen(io, request.out_dir, .{});
    defer out.close(io);
    for (outputs(request.kind)) |name| {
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
