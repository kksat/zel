const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const cel_dep = b.dependency("zig_cel", .{
        .target = target,
        .optimize = optimize,
    });
    const cel_mod = cel_dep.module("cel");

    const zel_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    zel_mod.addImport("cel", cel_mod);

    const exe = b.addExecutable(.{ .name = "zel", .root_module = zel_mod });
    b.installArtifact(exe);

    // End-to-end tests: run the installed zel binary against fixture trees
    // and compare its output with checked-in expected output.
    const e2e_mod = b.createModule(.{
        .root_source_file = b.path("test/e2e.zig"),
        .target = target,
        .optimize = optimize,
    });
    const e2e_run = b.addRunArtifact(b.addTest(.{ .root_module = e2e_mod }));
    e2e_run.addArtifactArg(exe);
    const test_step = b.step("test", "Run end-to-end tests");
    test_step.dependOn(b.getInstallStep());
    test_step.dependOn(&e2e_run.step);
}
