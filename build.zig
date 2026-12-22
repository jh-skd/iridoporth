const std = @import("std");

const zig_fmt_paths = [_][]const u8{
    "build.zig",
    "build.zig.zon",
    "pkg/irid",
    "server",
};

fn makeFmtPaths(b: *std.Build) []const std.Build.LazyPath {
    const paths = b.allocator.alloc(std.Build.LazyPath, zig_fmt_paths.len) catch @panic("OOM");
    for (zig_fmt_paths, 0..) |p, i| {
        paths[i] = b.path(p);
    }
    return paths;
}

fn addCmd(
    b: *std.Build,
    cwd: []const u8,
    argv: []const []const u8,
    inherit_stdio: bool,
) *std.Build.Step.Run {
    const cmd = b.addSystemCommand(argv);
    cmd.setCwd(b.path(cwd));
    if (inherit_stdio) {
        cmd.stdio = .inherit;
    }
    return cmd;
}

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
    // Use addInstallArtifact instead of installArtifact so build:server stays
    // decoupled from build:web and does not cycle through the default install step.
    const install_server = b.addInstallArtifact(exe, .{});

    const fmt_paths = makeFmtPaths(b);

    // Build
    const build_server_step = b.step("build:server", "Build and install the server binary");
    build_server_step.dependOn(&install_server.step);

    const build_web_cmd = addCmd(b, "web", &.{ "bun", "run", "build" }, false);
    const build_web_step = b.step("build:web", "Build the web frontend");
    build_web_step.dependOn(&build_web_cmd.step);

    const install_step = b.getInstallStep();
    install_step.dependOn(build_server_step);
    install_step.dependOn(build_web_step);

    // Setup
    const setup_web_cmd = addCmd(b, "web", &.{ "bun", "install", "--frozen-lockfile" }, false);
    const setup_web_step = b.step("setup:web", "Install web dependencies from lockfile");
    setup_web_step.dependOn(&setup_web_cmd.step);

    const setup_step = b.step("setup", "Install project dependencies");
    setup_step.dependOn(setup_web_step);

    // Format
    const fmt_server = b.addFmt(.{
        .paths = fmt_paths,
        .check = false,
    });
    const fmt_server_step = b.step("fmt:server", "Format Zig source files");
    fmt_server_step.dependOn(&fmt_server.step);

    const fmt_web_cmd = addCmd(b, "web", &.{ "bun", "run", "format" }, false);
    const fmt_web_step = b.step("fmt:web", "Format web source files");
    fmt_web_step.dependOn(&fmt_web_cmd.step);

    const fmt_step = b.step("fmt", "Format server and web source files");
    fmt_step.dependOn(fmt_server_step);
    fmt_step.dependOn(fmt_web_step);

    // Lint
    const lint_server = b.addFmt(.{
        .paths = fmt_paths,
        .check = true,
    });
    const lint_server_step = b.step("lint:server", "Check Zig formatting");
    lint_server_step.dependOn(&lint_server.step);

    const typecheck_web_cmd = addCmd(b, "web", &.{ "bun", "run", "typecheck" }, false);
    const lint_web_cmd = addCmd(b, "web", &.{ "bun", "run", "lint" }, false);
    const lint_web_step = b.step("lint:web", "Run web typecheck and linter");
    lint_web_step.dependOn(&typecheck_web_cmd.step);
    lint_web_step.dependOn(&lint_web_cmd.step);

    const lint_step = b.step("lint", "Run server and web lint checks");
    lint_step.dependOn(lint_server_step);
    lint_step.dependOn(lint_web_step);

    // Test
    const irid_tests = b.addTest(.{
        .root_module = irid_mod,
    });
    const server_tests = b.addTest(.{
        .root_module = server_mod,
    });
    const run_irid_tests = b.addRunArtifact(irid_tests);
    const run_server_tests = b.addRunArtifact(server_tests);

    const test_server_step = b.step("test:server", "Run irid and server unit tests");
    test_server_step.dependOn(&run_irid_tests.step);
    test_server_step.dependOn(&run_server_tests.step);

    const test_web_cmd = addCmd(b, "web", &.{ "bun", "run", "test" }, false);
    const test_web_step = b.step("test:web", "Run web unit tests");
    test_web_step.dependOn(&test_web_cmd.step);

    const test_scripts_cmd = addCmd(b, ".", &.{ "bun", "test", "scripts/dev.test.ts" }, false);
    const test_scripts_step = b.step("test:scripts", "Run script unit tests");
    test_scripts_step.dependOn(&test_scripts_cmd.step);

    const test_step = b.step("test", "Run server, web, and script unit tests");
    test_step.dependOn(test_server_step);
    test_step.dependOn(test_web_step);
    test_step.dependOn(test_scripts_step);

    // Check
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

    const check_server_step = b.step(
        "check:server",
        "Run server lint, Debug/ReleaseFast tests, and build",
    );
    check_server_step.dependOn(lint_server_step);
    check_server_step.dependOn(test_server_step);
    check_server_step.dependOn(&run_irid_fast_tests.step);
    check_server_step.dependOn(&run_server_fast_tests.step);
    check_server_step.dependOn(build_server_step);

    // Run web check serially via bun to avoid concurrent dist/ races.
    const check_web_cmd = addCmd(b, "web", &.{ "bun", "run", "check" }, false);
    const check_web_step = b.step("check:web", "Run web verification gate");
    check_web_step.dependOn(&check_web_cmd.step);

    const check_step = b.step("check", "Run full server, web, and script verification gates");
    check_step.dependOn(check_server_step);
    check_step.dependOn(check_web_step);
    check_step.dependOn(test_scripts_step);

    // Dev & Run
    const dev_cmd = addCmd(b, ".", &.{ "bun", "run", "--no-orphans", "scripts/dev.ts" }, true);
    dev_cmd.step.dependOn(build_server_step);
    const dev_step = b.step("dev", "Run server and Vite dev server together");
    dev_step.dependOn(&dev_cmd.step);

    const run_cmd = addCmd(
        b,
        ".",
        &.{ "bun", "run", "--no-orphans", "scripts/dev.ts", "--prod" },
        true,
    );
    run_cmd.step.dependOn(build_server_step);
    run_cmd.step.dependOn(build_web_step);
    const run_step = b.step("run", "Build server and web and run in production mode");
    run_step.dependOn(&run_cmd.step);
}
