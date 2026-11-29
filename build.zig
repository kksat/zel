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

    // End-to-end tests: run the zel binary against fixture trees (from the
    // repository root) and compare stdout byte-for-byte with checked-in
    // .expected snapshots, plus the exit code.
    const test_step = b.step("test", "Run end-to-end tests");
    test_step.dependOn(b.getInstallStep());

    const Case = struct {
        name: []const u8,
        args: []const []const u8,
        expected: []const u8,
        exit_code: u8 = 1,
    };
    const cases = [_]Case{
        .{ .name = "builtin-rules", .args = &.{"test/fixtures/basic"}, .expected = "test/fixtures/basic.expected" },
        .{ .name = "clean-file", .args = &.{"test/fixtures/clean"}, .expected = "test/fixtures/clean.expected", .exit_code = 0 },
        .{ .name = "parse-error", .args = &.{"test/fixtures/parse_error"}, .expected = "test/fixtures/parse_error.expected" },
        .{ .name = "noqa", .args = &.{"test/fixtures/noqa"}, .expected = "test/fixtures/noqa.expected" },
        .{ .name = "custom-rules", .args = &.{"test/fixtures/custom"}, .expected = "test/fixtures/custom.expected" },
        .{ .name = "rule-disable", .args = &.{"test/fixtures/disable"}, .expected = "test/fixtures/disable.expected" },
        .{ .name = "include-exclude", .args = &.{"test/fixtures/scoped"}, .expected = "test/fixtures/scoped.expected" },
        .{ .name = "json-format", .args = &.{ "--format=json", "test/fixtures/basic/naming.zig" }, .expected = "test/fixtures/json.expected" },
        .{ .name = "example-project", .args = &.{"example"}, .expected = "example/example.expected" },
        .{ .name = "list-rules", .args = &.{"--list-rules"}, .expected = "test/fixtures/list_rules.expected", .exit_code = 0 },
    };
    for (cases) |case| {
        const run = b.addRunArtifact(exe);
        run.setName(b.fmt("e2e/{s}", .{case.name}));
        run.setCwd(b.path("."));
        for (case.args) |arg| run.addArg(arg);
        run.expectExitCode(case.exit_code);
        run.addCheck(.{ .expect_stdout_snapshot = b.path(case.expected) });
        test_step.dependOn(&run.step);
    }
}
