const std = @import("std");
const zon = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const zift = b.dependency("zift", .{ .target = target, .optimize = optimize });

    const root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zift", .module = zift.module("zift") }},
    });
    // The names built into the program (`@embedFile("names.json")` in src/names.zig).
    root_module.addAnonymousImport("names.json", .{ .root_source_file = b.path("data/names.json") });
    const options = b.addOptions();
    // The one place the version is written is build.zig.zon.
    options.addOption([]const u8, "version", zon.version);
    // On the root module, so the tests see it too.
    root_module.addOptions("build_options", options);
    // The exe's icon and version details (res/ZZZPSTools.rc). On the root module, so the tests get them too.
    // Each part of the version must fit 16 bits: Windows keeps them that way.
    const version = std.SemanticVersion.parse(zon.version) catch @panic("build.zig.zon's version isn't a version like 1.2.3");
    if (version.major > 65535 or version.minor > 65535 or version.patch > 65535)
        @panic("build.zig.zon's version: each part must be 65535 or less, since Windows keeps them in 16 bits");
    // addWin32ResourceFile is marked deprecated in Zig 0.17 (the compiler moves to the ziglang/rc package); it still works.
    root_module.addWin32ResourceFile(.{
        .file = b.path("res/ZZZPSTools.rc"),
        .flags = &.{
            b.fmt("/dZZZPS_VERSION_NUMBERS={d},{d},{d},0", .{ version.major, version.minor, version.patch }),
            b.fmt("/dZZZPS_VERSION_TEXT=\"{s}\"", .{zon.version}),
        },
    });
    // The manifest, the same in every build. It gives a double-click no console, so the window opens alone.
    const manifest = b.path("res/ZZZPSTools.manifest");
    const exe = b.addExecutable(.{
        .name = "ZZZPSTools",
        .root_module = root_module,
        .win32_manifest = manifest,
    });
    exe.rc_includes = .none; // the .rc includes nothing, so no Windows SDK search
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run ZZZPSTools").dependOn(&run.step);

    const test_filter = b.option([]const u8, "test-filter", "Run only tests whose names contain this text");
    const tests = b.addTest(.{
        .root_module = root_module,
        .filters = if (test_filter) |filter| &.{filter} else &.{},
    });
    tests.rc_includes = .none;
    // addTest has no manifest option, so it is set here: the tests run under the exe's own manifest.
    tests.win32_manifest = manifest;
    manifest.addStepDependencies(&tests.step);
    b.step("test", "Run tests").dependOn(&b.addRunArtifact(tests).step);
}
