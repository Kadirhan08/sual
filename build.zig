const std = @import("std");

/// The version lives in build.zig.zon only.
const version = @import("build.zig.zon").version;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // Like b.standardOptimizeOption, but defaults to `safe` instead of `debug`.
    // Use -Doptimize=debug for development builds.
    const optimize: std.builtin.Optimize = b.option(
        std.builtin.Optimize,
        "optimize",
        "Prioritize performance, safety, or binary size (default: safe)",
    ) orelse switch (b.graph.release_mode) {
        .off, .any, .safe => .safe,
        .fast => .fast,
        .small => .small,
    };

    // Coverage tools such as kcov read the debug info that LLVM writes.
    // Zig's own x86 backend, which debug builds use by default, writes debug
    // info they do not read.
    const use_llvm = b.option(bool, "llvm", "Build with the LLVM backend, for coverage tools");

    // Packages ship a stripped binary. Debug info makes it about four times larger.
    const strip = b.option(bool, "strip", "Leave out debug info");

    const options = b.addOptions();
    options.addOption([]const u8, "version", version);

    const root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });
    root_module.addOptions("build_options", options);

    const exe = b.addExecutable(.{
        .name = "sual",
        .root_module = root_module,
        .use_llvm = use_llvm,
    });
    b.installArtifact(exe);

    const run_step = b.step("run", "Run sual");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const tests = b.addTest(.{ .name = "sual-test", .root_module = root_module, .use_llvm = use_llvm });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);

    // The unit tests as a program, for tools that run it, such as kcov.
    const test_exe_step = b.step("test-exe", "Install the unit test binary to zig-out/bin/sual-test");
    test_exe_step.dependOn(&b.addInstallArtifact(tests, .{}).step);
}
