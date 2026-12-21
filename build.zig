const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const regex_dep = b.dependency("regex", .{ .target = target, .optimize = optimize });

    const exe = b.addExecutable(.{
        .name = "extra-hands",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            // std.posix.system.getpid() is only available when libc is linked on some targets.
            .link_libc = true,
        }),
    });
    exe.root_module.addImport("regex", regex_dep.module("regex"));
    _ = &exe;

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());

    const run_step = b.step("run", "Run extra-hands");
    run_step.dependOn(&run_cmd.step);

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    const codemode_test_mod = b.createModule(.{
        .root_source_file = b.path("src/codemode/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    codemode_test_mod.addImport("regex", regex_dep.module("regex"));
    const codemode_tests = b.addTest(.{ .root_module = codemode_test_mod });
    const run_codemode_tests = b.addRunArtifact(codemode_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&run_codemode_tests.step);
}
