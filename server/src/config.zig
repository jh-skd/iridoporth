//! Runtime configuration loaded from environment variables with defaults.
//! Precedence: environment variable > default value (no CLI flags in v0.1.0).

const std = @import("std");
const net = std.Io.net;

pub const default_addr = "127.0.0.1:8080";
pub const default_static_dir = "./web/dist";
pub const default_max_conns: usize = 64;
pub const default_log_level: std.log.Level = .info;

pub const min_max_conns: usize = 1;
pub const max_max_conns: usize = 4096;

pub const env_addr = "IRIDOPORTH_ADDR";
pub const env_static_dir = "IRIDOPORTH_STATIC_DIR";
pub const env_max_conns = "IRIDOPORTH_MAX_CONNS";
pub const env_log_level = "IRIDOPORTH_LOG_LEVEL";

pub const ConfigError = error{
    InvalidAddr,
    InvalidMaxConns,
    InvalidLogLevel,
};

pub const Config = struct {
    addr: net.IpAddress,
    /// `null` when `IRIDOPORTH_STATIC_DIR=""` explicitly disables static serving.
    static_dir: ?[]const u8,
    max_conns: usize,
    log_level: std.log.Level,
};

pub fn load(environ: std.process.Environ) ConfigError!Config {
    return fromLookup(environ, struct {
        fn get(env: std.process.Environ, key: []const u8) ?[]const u8 {
            return env.getPosix(key);
        }
    }.get);
}

pub fn fromLookup(
    ctx: anytype,
    comptime lookup: fn (@TypeOf(ctx), []const u8) ?[]const u8,
) ConfigError!Config {
    const raw_addr = lookup(ctx, env_addr) orelse default_addr;
    const addr = try parseAddr(raw_addr);

    const static_dir: ?[]const u8 = if (lookup(ctx, env_static_dir)) |raw_dir|
        (if (raw_dir.len == 0) null else raw_dir)
    else
        default_static_dir;

    const max_conns = if (lookup(ctx, env_max_conns)) |raw_conns|
        try parseMaxConns(raw_conns)
    else
        default_max_conns;

    const log_level = if (lookup(ctx, env_log_level)) |raw_level|
        try parseLogLevel(raw_level)
    else
        default_log_level;

    return .{
        .addr = addr,
        .static_dir = static_dir,
        .max_conns = max_conns,
        .log_level = log_level,
    };
}

/// Parses an explicit `host:port` literal (IPv4 or bracketed IPv6).
/// Rejects addresses that omit `:port` or have an empty port suffix.
pub fn parseAddr(raw: []const u8) ConfigError!net.IpAddress {
    if (raw.len == 0) return error.InvalidAddr;
    if (raw[0] == '[') {
        const bracket_end = std.mem.findScalar(u8, raw, ']') orelse return error.InvalidAddr;
        if (bracket_end + 2 >= raw.len or raw[bracket_end + 1] != ':') {
            return error.InvalidAddr;
        }
    } else {
        const colon = std.mem.findScalar(u8, raw, ':') orelse return error.InvalidAddr;
        if (colon == 0 or colon + 1 >= raw.len) return error.InvalidAddr;
    }
    return net.IpAddress.parseLiteral(raw) catch return error.InvalidAddr;
}

pub fn parseMaxConns(raw: []const u8) ConfigError!usize {
    if (raw.len == 0) return error.InvalidMaxConns;
    const value = std.fmt.parseInt(usize, raw, 10) catch return error.InvalidMaxConns;
    if (value < min_max_conns or value > max_max_conns) return error.InvalidMaxConns;
    return value;
}

pub fn parseLogLevel(raw: []const u8) ConfigError!std.log.Level {
    if (std.mem.eql(u8, raw, "debug")) return .debug;
    if (std.mem.eql(u8, raw, "info")) return .info;
    if (std.mem.eql(u8, raw, "warn")) return .warn;
    if (std.mem.eql(u8, raw, "err")) return .err;
    return error.InvalidLogLevel;
}

test "config defaults when environment is empty" {
    const testing = std.testing;
    const cfg = try fromLookup({}, struct {
        fn get(_: void, _: []const u8) ?[]const u8 {
            return null;
        }
    }.get);

    try testing.expectEqual(@as(u16, 8080), cfg.addr.ip4.port);
    try testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &cfg.addr.ip4.bytes);
    try testing.expectEqualStrings(default_static_dir, cfg.static_dir.?);
    try testing.expectEqual(default_max_conns, cfg.max_conns);
    try testing.expectEqual(std.log.Level.info, cfg.log_level);
}

test "config overrides and empty static dir disables static serving" {
    const testing = std.testing;
    const Env = struct {
        addr: ?[]const u8 = null,
        static_dir: ?[]const u8 = null,
        max_conns: ?[]const u8 = null,
        log_level: ?[]const u8 = null,

        fn get(self: @This(), key: []const u8) ?[]const u8 {
            if (std.mem.eql(u8, key, env_addr)) return self.addr;
            if (std.mem.eql(u8, key, env_static_dir)) return self.static_dir;
            if (std.mem.eql(u8, key, env_max_conns)) return self.max_conns;
            if (std.mem.eql(u8, key, env_log_level)) return self.log_level;
            return null;
        }
    };

    const cfg = try fromLookup(Env{
        .addr = "[::1]:9090",
        .static_dir = "",
        .max_conns = "128",
        .log_level = "debug",
    }, Env.get);

    try testing.expectEqual(@as(u16, 9090), cfg.addr.ip6.port);
    try testing.expect(cfg.static_dir == null);
    try testing.expectEqual(@as(usize, 128), cfg.max_conns);
    try testing.expectEqual(std.log.Level.debug, cfg.log_level);

    const cfg_dir = try fromLookup(Env{
        .addr = "127.0.0.1:0",
        .static_dir = "/srv/www",
        .max_conns = "4096",
        .log_level = "err",
    }, Env.get);
    try testing.expectEqual(@as(u16, 0), cfg_dir.addr.ip4.port);
    try testing.expectEqualStrings("/srv/www", cfg_dir.static_dir.?);
    try testing.expectEqual(@as(usize, 4096), cfg_dir.max_conns);
    try testing.expectEqual(std.log.Level.err, cfg_dir.log_level);
}

test "config rejects invalid addr, max_conns, and log_level" {
    const testing = std.testing;

    try testing.expectError(error.InvalidAddr, parseAddr(""));
    try testing.expectError(error.InvalidAddr, parseAddr("127.0.0.1"));
    try testing.expectError(error.InvalidAddr, parseAddr("127.0.0.1:"));
    try testing.expectError(error.InvalidAddr, parseAddr(":8080"));
    try testing.expectError(error.InvalidAddr, parseAddr("[::1]"));
    try testing.expectError(error.InvalidAddr, parseAddr("[::1]:"));
    try testing.expectError(error.InvalidAddr, parseAddr("not-an-ip:8080"));
    try testing.expectError(error.InvalidAddr, parseAddr("127.0.0.1:99999"));

    try testing.expectError(error.InvalidMaxConns, parseMaxConns(""));
    try testing.expectError(error.InvalidMaxConns, parseMaxConns("0"));
    try testing.expectError(error.InvalidMaxConns, parseMaxConns("-1"));
    try testing.expectError(error.InvalidMaxConns, parseMaxConns("4097"));
    try testing.expectError(error.InvalidMaxConns, parseMaxConns("abc"));

    try testing.expectError(error.InvalidLogLevel, parseLogLevel(""));
    try testing.expectError(error.InvalidLogLevel, parseLogLevel("trace"));
    try testing.expectError(error.InvalidLogLevel, parseLogLevel("error"));
    try testing.expectError(error.InvalidLogLevel, parseLogLevel("INFO"));
}
