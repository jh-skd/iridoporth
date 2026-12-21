const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const irid_mod = b.addModule("irid", .{
        .root_source_file = b.path("pkg/irid/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const tests = b.addTest(.{
        .root_module = irid_mod,
    });

    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run irid unit tests");
    test_step.dependOn(&run_tests.step);
}
