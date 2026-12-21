const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const irid_mod = b.addModule("irid", .{
        .root_source_file = b.path("pkg/irid/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const server_mod = b.createModule(.{
        .root_source_file = b.path("server/src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "irid", .module = irid_mod },
        },
    });

    const exe = b.addExecutable(.{
        .name = "iridoporth",
        .root_module = server_mod,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    const run_step = b.step("run", "Run the iridoporth server");
    run_step.dependOn(&run_cmd.step);

    // Debug unit tests (default target / optimize).
    const irid_tests = b.addTest(.{
        .root_module = irid_mod,
    });
    const server_tests = b.addTest(.{
        .root_module = server_mod,
    });
    const run_irid_tests = b.addRunArtifact(irid_tests);
    const run_server_tests = b.addRunArtifact(server_tests);

    const test_step = b.step("test", "Run irid and server unit tests");
    test_step.dependOn(&run_irid_tests.step);
    test_step.dependOn(&run_server_tests.step);

    // Full verification gate: fmt check + Debug tests + ReleaseFast tests + install build.
    // Frontend checks will be attached here when web/ is added.
    const fmt_check = b.addFmt(.{
        .paths = &.{
            b.path("build.zig"),
            b.path("build.zig.zon"),
            b.path("pkg/irid"),
            b.path("server"),
        },
        .check = true,
    });

    const irid_fast_mod = b.createModule(.{
        .root_source_file = b.path("pkg/irid/root.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });
    const server_fast_mod = b.createModule(.{
        .root_source_file = b.path("server/src/main.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .imports = &.{
            .{ .name = "irid", .module = irid_fast_mod },
        },
    });
    const run_irid_fast_tests = b.addRunArtifact(b.addTest(.{
        .root_module = irid_fast_mod,
    }));
    const run_server_fast_tests = b.addRunArtifact(b.addTest(.{
        .root_module = server_fast_mod,
    }));

    const check_step = b.step("check", "Run formatting, Debug/ReleaseFast tests, and build");
    check_step.dependOn(&fmt_check.step);
    check_step.dependOn(&run_irid_tests.step);
    check_step.dependOn(&run_server_tests.step);
    check_step.dependOn(&run_irid_fast_tests.step);
    check_step.dependOn(&run_server_fast_tests.step);
    check_step.dependOn(b.getInstallStep());
}
