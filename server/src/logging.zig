//! Runtime-filtered stderr text logger and HTTP access log classification.

const std = @import("std");
const irid = @import("irid");

const access_log = std.log.scoped(.access);

var runtime_level: std.atomic.Value(u8) = .init(@backingInt(std.log.Level.info));

pub fn setLevel(level: std.log.Level) void {
    runtime_level.store(@backingInt(level), .monotonic);
}

pub fn getLevel() std.log.Level {
    return @fromBackingInt(@as(u2, @intCast(runtime_level.load(.monotonic))));
}

pub fn isEnabled(level: std.log.Level) bool {
    return @backingInt(level) <= runtime_level.load(.monotonic);
}

pub fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    if (!isEnabled(level)) return;

    const io = std.Options.debug_io;
    const prev = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(prev);

    var buffer: [256]u8 = undefined;
    const stderr = std.debug.lockStderr(&buffer).terminal();
    defer std.debug.unlockStderr();

    stderr.writer.print(
        "level={s} scope={s} " ++ format ++ "\n",
        .{ level.asText(), @tagName(scope) } ++ args,
    ) catch {};
}

/// Maps an access log entry to a severity level.
/// Successful `/healthz` probes (2xx/3xx) are downgraded to `debug` to avoid log spam.
pub fn classifyAccessLogLevel(entry: irid.middlewares.LogEntry) std.log.Level {
    if (entry.err != null) return .warn;
    const code = @backingInt(entry.status);
    if (code >= 500) return .warn;
    if (std.mem.eql(u8, entry.path, "/healthz") and code >= 200 and code < 400) return .debug;
    return .info;
}

pub fn accessLogFn(_: ?*anyopaque, entry: irid.middlewares.LogEntry) void {
    const level = classifyAccessLogLevel(entry);
    if (!isEnabled(level)) return;

    if (entry.err) |e| {
        const fmt = "{s} {s} status={d} bytes={d} dur_ns={d} err={s}";
        const args = .{ @tagName(entry.method), entry.path, @backingInt(entry.status), entry.bytes_written, entry.duration_ns, @errorName(e) };
        switch (level) {
            .err => access_log.err(fmt, args),
            .warn => access_log.warn(fmt, args),
            .info => access_log.info(fmt, args),
            .debug => access_log.debug(fmt, args),
        }
        return;
    }

    const fmt = "{s} {s} status={d} bytes={d} dur_ns={d}";
    const args = .{ @tagName(entry.method), entry.path, @backingInt(entry.status), entry.bytes_written, entry.duration_ns };
    switch (level) {
        .err => access_log.err(fmt, args),
        .warn => access_log.warn(fmt, args),
        .info => access_log.info(fmt, args),
        .debug => access_log.debug(fmt, args),
    }
}

test "runtime log level filtering" {
    const testing = std.testing;
    const prev = getLevel();
    defer setLevel(prev);

    setLevel(.warn);
    try testing.expect(isEnabled(.err));
    try testing.expect(isEnabled(.warn));
    try testing.expect(!isEnabled(.info));
    try testing.expect(!isEnabled(.debug));

    setLevel(.debug);
    try testing.expect(isEnabled(.debug));
}

test "classifyAccessLogLevel downgrades healthy /healthz probes and elevates errors" {
    const testing = std.testing;

    const base = irid.middlewares.LogEntry{
        .method = .GET,
        .path = "/",
        .status = .ok,
        .bytes_written = 10,
        .duration_ns = 100,
    };

    try testing.expectEqual(std.log.Level.info, classifyAccessLogLevel(base));

    var health_ok = base;
    health_ok.path = "/healthz";
    try testing.expectEqual(std.log.Level.debug, classifyAccessLogLevel(health_ok));

    var health_err = health_ok;
    health_err.status = .internal_server_error;
    try testing.expectEqual(std.log.Level.warn, classifyAccessLogLevel(health_err));

    var health_not_found = health_ok;
    health_not_found.status = .not_found;
    try testing.expectEqual(std.log.Level.info, classifyAccessLogLevel(health_not_found));

    var with_err = base;
    with_err.path = "/healthz";
    with_err.err = error.BrokenPipe;
    try testing.expectEqual(std.log.Level.warn, classifyAccessLogLevel(with_err));

    var prefix_not_healthz = base;
    prefix_not_healthz.path = "/healthz/extra";
    try testing.expectEqual(std.log.Level.info, classifyAccessLogLevel(prefix_not_healthz));
}
