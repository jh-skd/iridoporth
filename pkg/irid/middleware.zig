//! Opt-in HTTP middleware extensions (recovery, structured request logging, security headers).
//!
//! Recommended mount order: `logger` -> `recovery` -> `securityHeaders`.
//! `recovery` calls `res.resetDraft()` when turning pre-header errors into `500`,
//! which intentionally clears draft headers (including those written by
//! `securityHeaders`) so half-built business headers cannot leak into `500` responses.
//! Mount `logger` outside `recovery` so converted `500` responses are logged as `500`.

const std = @import("std");
const handler_mod = @import("handler.zig");
const http_io = @import("http_io.zig");

pub const Request = http_io.Request;
pub const Response = http_io.Response;
pub const Middleware = handler_mod.Middleware;
pub const Next = handler_mod.Next;

const log = std.log.scoped(.irid);

pub const max_logged_path_len = 256;

/// Configuration for `recoveryWith`.
pub const RecoveryConfig = struct {
    /// Invoked on non-disconnect errors caught by the middleware.
    /// When `null`, logs a warning via `std.log.scoped(.irid).warn`.
    on_error: ?*const fn (
        ctx: ?*anyopaque,
        err: anyerror,
        method: std.http.Method,
        path_snapshot: []const u8,
    ) void = null,
    ctx: ?*anyopaque = null,
};

const default_recovery_config: RecoveryConfig = .{};

/// Stateless recovery middleware with default warning logging.
pub fn recovery() Middleware {
    return recoveryWith(&default_recovery_config);
}

/// Recovery middleware that catches downstream errors without exposing internal
/// error names to clients.
///
/// - Transport and cancellation errors (`Canceled`, `BrokenPipe`,
///   `ConnectionResetByPeer`, `WriteFailed`) are re-thrown verbatim so callers
///   (`Server` / `testing.perform`) handle abort/disconnect semantics and honor
///   `std.Io` cancellation contracts.
/// - Errors before headers are sent reset the draft response and emit a generic
///   `500 Internal Server Error`.
/// - Errors after headers are sent preserve already-emitted bytes and set
///   `res.keep_alive = false` per RFC 9112 §9.6.
///
/// LIFETIME: `config` must outlive any `CompiledRouter` and `Server` using this
/// middleware. Do not pass the address of a local variable from a builder function.
pub fn recoveryWith(config: *const RecoveryConfig) Middleware {
    return handler_mod.bindMiddleware(config, struct {
        fn call(cfg: *const RecoveryConfig, req: *Request, res: *Response, next: *Next) anyerror!void {
            // Snapshot method and sanitized path before `next.call` in case the
            // handler consumes the body and invalidates `req.path`.
            const method = req.method;
            var path_buf: [max_logged_path_len]u8 = undefined;
            const path_snapshot = sanitizePath(req.path, &path_buf);

            next.call(req, res) catch |err| {
                if (isTransportOrCancel(err)) {
                    res.keep_alive = false;
                    return err;
                }

                if (cfg.on_error) |cb| {
                    cb(cfg.ctx, err, method, path_snapshot);
                } else {
                    log.warn("unhandled error: {s} {s}: {s}", .{
                        @tagName(method),
                        path_snapshot,
                        @errorName(err),
                    });
                }

                if (res.headers_sent) {
                    res.keep_alive = false;
                    return;
                }

                res.resetDraft();
                _ = res.status(.internal_server_error);
                res.text("Internal Server Error\n") catch {
                    res.keep_alive = false;
                };
            };
        }
    }.call);
}

pub const LogEntry = struct {
    method: std.http.Method,
    path: []const u8,
    status: std.http.Status,
    bytes_written: u64,
    duration_ns: i96,
    err: ?anyerror = null,
};

pub const LoggerConfig = struct {
    io: std.Io,
    log_fn: ?*const fn (ctx: ?*anyopaque, entry: LogEntry) void = null,
    ctx: ?*anyopaque = null,
};

/// Request logging middleware.
///
/// Snapshots `req.method` and a sanitized, truncated copy of `req.path` (with
/// query string stripped and control bytes escaped) into a stack buffer BEFORE
/// invoking `next.call`, so handlers that call `readBodyAlloc` / `bodyReader`
/// and invalidate `req.path` never cause use-after-invalidation.
/// Captures any downstream error into `LogEntry.err` and re-throws it.
///
/// LIFETIME: `config` must outlive any `CompiledRouter` and `Server` using this
/// middleware. Do not pass the address of a local variable from a builder function.
pub fn logger(config: *const LoggerConfig) Middleware {
    return handler_mod.bindMiddleware(config, struct {
        fn call(cfg: *const LoggerConfig, req: *Request, res: *Response, next: *Next) anyerror!void {
            const method = req.method;
            var path_buf: [max_logged_path_len]u8 = undefined;
            const path_snapshot = sanitizePath(req.path, &path_buf);
            const start = std.Io.Clock.awake.now(cfg.io);
            var caught_err: ?anyerror = null;

            defer {
                const elapsed = start.untilNow(cfg.io, .awake).nanoseconds;
                const entry: LogEntry = .{
                    .method = method,
                    .path = path_snapshot,
                    .status = res.status_code,
                    .bytes_written = res.bytes_written,
                    .duration_ns = elapsed,
                    .err = caught_err,
                };
                if (cfg.log_fn) |cb| {
                    cb(cfg.ctx, entry);
                } else if (entry.err) |e| {
                    log.info("{s} {s} err={s} {d}B {d}ns", .{
                        @tagName(entry.method),
                        entry.path,
                        @errorName(e),
                        entry.bytes_written,
                        entry.duration_ns,
                    });
                } else {
                    log.info("{s} {s} {d} {d}B {d}ns", .{
                        @tagName(entry.method),
                        entry.path,
                        @backingInt(entry.status),
                        entry.bytes_written,
                        entry.duration_ns,
                    });
                }
            }

            next.call(req, res) catch |err| {
                caught_err = err;
                return err;
            };
        }
    }.call);
}

/// Configuration for `securityHeaders`.
/// Omits HSTS, `X-XSS-Protection`, and CSP by default.
pub const SecurityHeadersConfig = struct {
    content_type_options: ?[]const u8 = "nosniff",
    referrer_policy: ?[]const u8 = "strict-origin-when-cross-origin",
    frame_options: ?[]const u8 = "DENY",
    content_security_policy: ?[]const u8 = null,
};

const default_security_headers_config: SecurityHeadersConfig = .{};

/// Convenience wrapper applying `SecurityHeadersConfig{}`.
pub fn defaultSecurityHeaders() Middleware {
    return securityHeaders(&default_security_headers_config);
}

/// Sets configured non-null security headers before invoking `next.call`.
///
/// LIFETIME: `config` must outlive any `CompiledRouter` and `Server` using this
/// middleware. Do not pass the address of a local variable from a builder function.
pub fn securityHeaders(config: *const SecurityHeadersConfig) Middleware {
    return handler_mod.bindMiddleware(config, struct {
        fn call(cfg: *const SecurityHeadersConfig, req: *Request, res: *Response, next: *Next) anyerror!void {
            if (cfg.content_type_options) |v| {
                _ = try res.setHeader("X-Content-Type-Options", v);
            }
            if (cfg.referrer_policy) |v| {
                _ = try res.setHeader("Referrer-Policy", v);
            }
            if (cfg.frame_options) |v| {
                _ = try res.setHeader("X-Frame-Options", v);
            }
            if (cfg.content_security_policy) |v| {
                _ = try res.setHeader("Content-Security-Policy", v);
            }
            return next.call(req, res);
        }
    }.call);
}

fn isTransportOrCancel(err: anyerror) bool {
    return switch (err) {
        error.BrokenPipe,
        error.ConnectionResetByPeer,
        error.Canceled,
        error.WriteFailed,
        => true,
        else => false,
    };
}

/// Copies `raw_path` (excluding any query suffix starting at `'?'`) into `buf`,
/// escaping control bytes (`< 0x20` or `0x7f`) as `\xNN` to prevent CRLF log
/// injection and truncating cleanly with `"..."` when exceeding `buf.len`.
fn sanitizePath(raw_path: []const u8, buf: *[max_logged_path_len]u8) []const u8 {
    const hex = "0123456789abcdef";
    const path_only = if (std.mem.findScalar(u8, raw_path, '?')) |q_idx|
        raw_path[0..q_idx]
    else
        raw_path;

    var pos: usize = 0;
    var last_safe_pos: usize = 0;

    for (path_only) |c| {
        const is_ctl = (c < 0x20 or c == 0x7f);
        const need: usize = if (is_ctl) 4 else 1;
        if (pos + need > buf.len) {
            @memcpy(buf[last_safe_pos .. last_safe_pos + 3], "...");
            return buf[0 .. last_safe_pos + 3];
        }
        if (is_ctl) {
            buf[pos] = '\\';
            buf[pos + 1] = 'x';
            buf[pos + 2] = hex[c >> 4];
            buf[pos + 3] = hex[c & 0x0f];
            pos += 4;
        } else {
            buf[pos] = c;
            pos += 1;
        }
        if (pos <= buf.len - 3) {
            last_safe_pos = pos;
        }
    }

    return buf[0..pos];
}

test "T7: logger snapshots and sanitizes path before readBodyAlloc invalidates req.path" {
    const testing = std.testing;

    const Capture = struct {
        called: bool = false,
        method: std.http.Method = .GET,
        status: std.http.Status = .ok,
        bytes_written: u64 = 0,
        duration_ns: i96 = -1,
        path_buf: [max_logged_path_len]u8 = undefined,
        path_len: usize = 0,

        fn record(raw_ctx: ?*anyopaque, entry: LogEntry) void {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx.?));
            self.called = true;
            self.method = entry.method;
            self.status = entry.status;
            self.bytes_written = entry.bytes_written;
            self.duration_ns = entry.duration_ns;
            @memcpy(self.path_buf[0..entry.path.len], entry.path);
            self.path_len = entry.path.len;
        }
        fn path(self: *const @This()) []const u8 {
            return self.path_buf[0..self.path_len];
        }
    };

    // 1. POST handler calls readBodyAlloc (invalidating req.path under runtime_safety);
    //    logger still reports the exact original path with query stripped and zero UB.
    {
        var cap: Capture = .{};
        const cfg: LoggerConfig = .{
            .io = testing.io,
            .log_fn = Capture.record,
            .ctx = &cap,
        };
        const mws = [_]Middleware{logger(&cfg)};
        const h = handler_mod.handler(struct {
            fn run(req: *Request, res: *Response, arena: std.mem.Allocator) !void {
                const body = try req.readBodyAlloc(arena);
                try testing.expectEqualStrings("payload", body);
                try testing.expect(req.body_state == .reading);
                _ = res.status(.created);
                try res.text("stored");
            }
        }.run);

        const raw = "POST /items/upload?token=secret HTTP/1.1\r\nHost: x\r\nContent-Length: 7\r\n\r\npayload";
        var in_r = std.Io.Reader.fixed(raw);
        var out_buf: [512]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var server: std.http.Server = .init(&in_r, &out_w);
        var http_req = try server.receiveHead();
        var req = Request.init(&http_req, 64);
        var res = Response.init(&out_w, req.version, req.method, true);

        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();

        var next: Next = .{ .middlewares = &mws, .handler = h, .arena = arena_state.allocator() };
        try next.call(&req, &res);

        try testing.expect(cap.called);
        try testing.expectEqual(std.http.Method.POST, cap.method);
        try testing.expectEqual(std.http.Status.created, cap.status);
        try testing.expectEqual(@as(u64, 6), cap.bytes_written);
        try testing.expect(cap.duration_ns >= 0);
        try testing.expectEqualStrings("/items/upload", cap.path());
    }

    // 2. CRLF/control character escaping and truncation.
    {
        var buf: [max_logged_path_len]u8 = undefined;
        const escaped = sanitizePath("/a\r\nFAKE\t\x7f?raw=1", &buf);
        try testing.expectEqualStrings("/a\\x0d\\x0aFAKE\\x09\\x7f", escaped);
        try testing.expect(std.mem.findScalar(u8, escaped, '\r') == null);
        try testing.expect(std.mem.findScalar(u8, escaped, '\n') == null);
        try testing.expect(std.mem.find(u8, escaped, "raw=1") == null);

        var long_path: [300]u8 = undefined;
        long_path[0] = '/';
        @memset(long_path[1..], 'a');
        const truncated = sanitizePath(&long_path, &buf);
        try testing.expectEqual(max_logged_path_len, truncated.len);
        try testing.expect(std.mem.endsWith(u8, truncated, "..."));

        // Truncation must not split an escape sequence in half.
        var ctl_edge: [256]u8 = undefined;
        ctl_edge[0] = '/';
        @memset(ctl_edge[1..255], 'x');
        ctl_edge[255] = '\r';
        const edge_out = sanitizePath(&ctl_edge, &buf);
        try testing.expectEqual(@as(usize, 256), edge_out.len);
        try testing.expect(std.mem.endsWith(u8, edge_out, "xxx..."));
    }
}

test "T7: recovery hides internal errors, handles post-headers failure, and ignores disconnects" {
    const testing = std.testing;

    const ErrCap = struct {
        count: usize = 0,
        last_err: ?anyerror = null,
        last_method: std.http.Method = .GET,
        path_buf: [max_logged_path_len]u8 = undefined,
        path_len: usize = 0,

        fn onError(raw_ctx: ?*anyopaque, err: anyerror, method: std.http.Method, path_snap: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx.?));
            self.count += 1;
            self.last_err = err;
            self.last_method = method;
            @memcpy(self.path_buf[0..path_snap.len], path_snap);
            self.path_len = path_snap.len;
        }
    };

    var cap: ErrCap = .{};
    const cfg: RecoveryConfig = .{ .on_error = ErrCap.onError, .ctx = &cap };
    const mws = [_]Middleware{recoveryWith(&cfg)};

    const raw = "GET /boom HTTP/1.1\r\nHost: x\r\n\r\n";

    // 1. Error before headers sent -> generic 500 without leaking error name.
    {
        var in_r = std.Io.Reader.fixed(raw);
        var out_buf: [512]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var server: std.http.Server = .init(&in_r, &out_w);
        var http_req = try server.receiveHead();
        var req = Request.init(&http_req, 64);
        var res = Response.init(&out_w, req.version, req.method, true);
        _ = try res.setHeader("X-Stale", "drop-me");

        const h = handler_mod.handler(struct {
            fn run(_: *Request, _: *Response) !void {
                return error.SecretDbFailure;
            }
        }.run);
        var next: Next = .{ .middlewares = &mws, .handler = h, .arena = testing.allocator };
        try next.call(&req, &res);

        const written = out_w.buffered();
        try testing.expect(std.mem.startsWith(u8, written, "HTTP/1.1 500 Internal Server Error\r\n"));
        try testing.expect(std.mem.find(u8, written, "SecretDbFailure") == null);
        try testing.expect(std.mem.find(u8, written, "X-Stale") == null);
        try testing.expect(std.mem.endsWith(u8, written, "Internal Server Error\n"));
        try testing.expectEqual(@as(usize, 1), cap.count);
        try testing.expectEqual(@as(?anyerror, error.SecretDbFailure), cap.last_err);
        try testing.expectEqualStrings("/boom", cap.path_buf[0..cap.path_len]);
    }

    // 2. Error after headers sent -> keeps emitted response intact, marks keep_alive = false.
    {
        cap.count = 0;
        var in_r = std.Io.Reader.fixed(raw);
        var out_buf: [512]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var server: std.http.Server = .init(&in_r, &out_w);
        var http_req = try server.receiveHead();
        var req = Request.init(&http_req, 64);
        var res = Response.init(&out_w, req.version, req.method, true);

        const h = handler_mod.handler(struct {
            fn run(_: *Request, r: *Response) !void {
                try r.text("partial");
                return error.SecretDbFailure;
            }
        }.run);
        var next: Next = .{ .middlewares = &mws, .handler = h, .arena = testing.allocator };
        try next.call(&req, &res);

        const written = out_w.buffered();
        try testing.expect(std.mem.startsWith(u8, written, "HTTP/1.1 200 OK\r\n"));
        try testing.expect(std.mem.find(u8, written, "500") == null);
        try testing.expect(std.mem.find(u8, written, "SecretDbFailure") == null);
        try testing.expect(!res.keep_alive);
        try testing.expectEqual(@as(usize, 1), cap.count);
    }

    // 3. Transport/cancellation errors are re-thrown verbatim without writing headers or invoking 500 callback.
    inline for ([_]anyerror{ error.BrokenPipe, error.ConnectionResetByPeer, error.Canceled, error.WriteFailed }) |disc_err| {
        cap.count = 0;
        var in_r = std.Io.Reader.fixed(raw);
        var out_buf: [512]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var server: std.http.Server = .init(&in_r, &out_w);
        var http_req = try server.receiveHead();
        var req = Request.init(&http_req, 64);
        var res = Response.init(&out_w, req.version, req.method, true);

        const h = handler_mod.handler(struct {
            fn run(_: *Request, _: *Response) !void {
                return disc_err;
            }
        }.run);
        var next: Next = .{ .middlewares = &mws, .handler = h, .arena = testing.allocator };
        try testing.expectError(disc_err, next.call(&req, &res));

        try testing.expect(!res.keep_alive);
        try testing.expect(!res.headers_sent);
        try testing.expectEqual(@as(usize, 0), out_w.buffered().len);
        try testing.expectEqual(@as(usize, 0), cap.count);
    }

    // 4. logger captures downstream error in LogEntry.err and re-throws.
    {
        var seen_err: ?anyerror = null;
        const LogCap = struct {
            err_ptr: *?anyerror,
            fn onLog(raw_ctx: ?*anyopaque, entry: LogEntry) void {
                const self: *@This() = @ptrCast(@alignCast(raw_ctx.?));
                self.err_ptr.* = entry.err;
            }
        };
        var lcap: LogCap = .{ .err_ptr = &seen_err };
        const lcfg: LoggerConfig = .{
            .io = testing.io,
            .log_fn = LogCap.onLog,
            .ctx = &lcap,
        };
        const lmws = [_]Middleware{ logger(&lcfg), recoveryWith(&cfg) };
        var in_r = std.Io.Reader.fixed(raw);
        var out_buf: [512]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var server: std.http.Server = .init(&in_r, &out_w);
        var http_req = try server.receiveHead();
        var req = Request.init(&http_req, 64);
        var res = Response.init(&out_w, req.version, req.method, true);

        const h = handler_mod.handler(struct {
            fn run(_: *Request, _: *Response) !void {
                return error.Canceled;
            }
        }.run);
        var next: Next = .{ .middlewares = &lmws, .handler = h, .arena = testing.allocator };
        try testing.expectError(error.Canceled, next.call(&req, &res));
        try testing.expectEqual(@as(?anyerror, error.Canceled), seen_err);
    }
}

test "T7: securityHeaders sets safe defaults, omits HSTS/CSP/X-XSS-Protection, and respects overrides" {
    const testing = std.testing;
    const raw = "GET /page HTTP/1.1\r\nHost: x\r\n\r\n";

    // 1. Default headers.
    {
        const mws = [_]Middleware{defaultSecurityHeaders()};
        var in_r = std.Io.Reader.fixed(raw);
        var out_buf: [512]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var server: std.http.Server = .init(&in_r, &out_w);
        var http_req = try server.receiveHead();
        var req = Request.init(&http_req, 64);
        var res = Response.init(&out_w, req.version, req.method, true);

        const h = handler_mod.handler(struct {
            fn run(_: *Request, r: *Response) !void {
                try r.text("ok");
            }
        }.run);
        var next: Next = .{ .middlewares = &mws, .handler = h, .arena = testing.allocator };
        try next.call(&req, &res);

        try testing.expectEqualStrings("nosniff", res.headers.get("X-Content-Type-Options").?);
        try testing.expectEqualStrings("strict-origin-when-cross-origin", res.headers.get("Referrer-Policy").?);
        try testing.expectEqualStrings("DENY", res.headers.get("X-Frame-Options").?);
        try testing.expect(res.headers.get("Strict-Transport-Security") == null);
        try testing.expect(res.headers.get("Content-Security-Policy") == null);
        try testing.expect(res.headers.get("X-XSS-Protection") == null);
    }

    // 2. Overrides and null disabling.
    {
        const cfg: SecurityHeadersConfig = .{
            .content_type_options = null,
            .referrer_policy = "no-referrer",
            .frame_options = null,
            .content_security_policy = "default-src 'self'",
        };
        const mws = [_]Middleware{securityHeaders(&cfg)};
        var in_r = std.Io.Reader.fixed(raw);
        var out_buf: [512]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var server: std.http.Server = .init(&in_r, &out_w);
        var http_req = try server.receiveHead();
        var req = Request.init(&http_req, 64);
        var res = Response.init(&out_w, req.version, req.method, true);

        const h = handler_mod.handler(struct {
            fn run(_: *Request, r: *Response) !void {
                try r.text("ok");
            }
        }.run);
        var next: Next = .{ .middlewares = &mws, .handler = h, .arena = testing.allocator };
        try next.call(&req, &res);

        try testing.expect(res.headers.get("X-Content-Type-Options") == null);
        try testing.expectEqualStrings("no-referrer", res.headers.get("Referrer-Policy").?);
        try testing.expect(res.headers.get("X-Frame-Options") == null);
        try testing.expectEqualStrings("default-src 'self'", res.headers.get("Content-Security-Policy").?);
    }
}
