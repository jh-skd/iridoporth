//! `iridoporth` HTTP server entry point.
//! Uses `std.process.Init.Minimal` with a bounded POSIX `std.Io.Threaded` runtime.

const std = @import("std");
const builtin = @import("builtin");
const irid = @import("irid");
const config = @import("config.zig");
const logging = @import("logging.zig");
const app_mod = @import("app.zig");
const signal = @import("signal.zig");
const health = @import("handlers/health.zig");

pub const std_options: std.Options = .{
    // Compile-time ceiling allows runtime filtering via IRIDOPORTH_LOG_LEVEL.
    .log_level = .debug,
    .logFn = logging.logFn,
};

const log = std.log.scoped(.server);
const threaded_stack_size: usize = 512 * 1024;
const threaded_async_limit: usize = 2;

fn shutdownServer(raw: *anyopaque) void {
    const srv: *irid.Server = @ptrCast(@alignCast(raw));
    srv.shutdown();
}

pub fn main(init: std.process.Init.Minimal) !void {
    var debug_allocator: if (builtin.mode == .debug) std.heap.DebugAllocator(.{}) else void =
        if (builtin.mode == .debug) .init else {};
    defer if (builtin.mode == .debug) {
        _ = debug_allocator.deinit();
    };
    const allocator = if (builtin.mode == .debug)
        debug_allocator.allocator()
    else
        std.heap.smp_allocator;

    const cfg = config.load(init.environ) catch |err| {
        log.err("invalid configuration: {s}", .{@errorName(err)});
        return err;
    };
    logging.setLevel(cfg.log_level);

    // Zig 0.17.1 constraint: Evented backends panic on net write, and default Init.io
    // uses unbounded concurrency with 16 MiB thread stacks.
    var threaded: std.Io.Threaded = .init(allocator, .{
        .stack_size = threaded_stack_size,
        .concurrent_limit = .limited(cfg.max_conns),
        .async_limit = .limited(threaded_async_limit),
        .environ = init.environ,
    });
    defer threaded.deinit();
    const io = threaded.io();

    const app = app_mod.App.init(allocator, io, cfg.static_dir) catch |err| {
        log.err("failed to initialize application (static_dir={s}): {s}", .{
            cfg.static_dir orelse "<disabled>",
            @errorName(err),
        });
        return err;
    };
    defer app.deinit();

    var server = try irid.Server.init(allocator, io, &app.router, .{
        .max_connections = cfg.max_conns,
    });
    defer server.deinit();

    var listener = try cfg.addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    const watcher = try signal.SignalWatcher.start(allocator, shutdownServer, &server);
    defer watcher.deinit(allocator);

    log.info("listening on {f} static_dir={s} max_conns={d} log_level={s}", .{
        listener.socket.address,
        cfg.static_dir orelse "<disabled>",
        cfg.max_conns,
        @tagName(cfg.log_level),
    });

    try server.serve(&listener);
    log.info("shutdown complete", .{});
}

test {
    _ = config;
    _ = logging;
    _ = health;
    _ = app_mod;
    _ = signal;
}
