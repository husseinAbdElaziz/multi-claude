//! Build script for mcc: one binary, the tests, and the end-to-end test.
const std = @import("std");

/// The package version from `build.zig.zon`. Bump it there for a release.
const package_version: []const u8 = @import("build.zig.zon").version;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // All of `src/` is one module.
    // libc gives us the system's DNS lookup and allocator.
    const src_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    // What `mcc --version` prints. Release builds pass `-Dversion=<tag>`.
    const version = b.option([]const u8, "version", "Version string reported by `mcc --version`") orelse package_version;
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", version);
    src_module.addImport("build_options", build_options.createModule());

    const exe = b.addExecutable(.{
        .name = "mcc",
        .root_module = src_module,
    });

    b.installArtifact(exe);

    const run_step = b.step("run", "Run the mcc tool");
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    run_step.dependOn(&run_cmd.step);

    const test_step = b.step("test", "Run all tests");
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/all_tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    // The tests in `tests/` reach the code with `@import("src")`.
    tests.root_module.addImport("src", src_module);

    const test_run = b.addRunArtifact(tests);
    test_step.dependOn(&test_run.step);

    // Tests that live next to the code in `src/`.
    // They cover private helpers that `tests/` cannot reach.
    const unit_tests = b.addTest(.{ .root_module = src_module });
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);

    // End-to-end test: the real binary, a fake claude and a fake provider.
    // It is offline. It needs python3.
    const smoke_step = b.step("smoke", "Run the end-to-end test (needs python3)");
    const smoke_run = b.addSystemCommand(&.{"python3"});
    smoke_run.addFileArg(b.path("tests/smoke/smoke.py"));
    smoke_run.addArtifactArg(exe);
    smoke_run.addPassthruArgs();
    smoke_step.dependOn(&smoke_run.step);
}
