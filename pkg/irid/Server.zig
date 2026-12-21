//! Bounded-concurrency HTTP/1.x server with absolute deadlines and graceful shutdown.

const std = @import("std");
const Io = std.Io;
const net = std.Io.net;
const posix = std.posix;
const http_io = @import("http_io.zig");
const Router = @import("Router.zig");
const io_deadline = @import("compat/io_deadline.zig");

const log = std.log.scoped(.irid);

const accept_poll_ms: i32 = 200;

pub const ServerConfig = struct {
    max_connections: usize = 256,
    max_header_bytes: usize = 8 * 1024,
    max_body_bytes: usize = 1024 * 1024,
    max_drain_bytes: usize = 16 * 1024,
    io_buffer_bytes: usize = 8 * 1024,
    arena_retain_limit: usize = 64 * 1024,
    read_header_timeout_ms: u64 = 5_000,
    idle_timeout_ms: u64 = 30_000,
    write_timeout_ms: u64 = 15_000,
    shutdown_grace_ms: u64 = 10_000,
    saturation_warn_interval_ms: u64 = 5_000,
};

pub const Server = struct {
    allocator: std.mem.Allocator,
    io: Io,
    router: *const Router.CompiledRouter,
    config: ServerConfig,
    sem: Io.Semaphore,
    shutdown_signal: io_deadline.ShutdownSignal,
    shutting_down: std.atomic.Value(bool) = .init(false),
    listener_mutex: Io.Mutex = .init,
    active_listener: ?net.Socket.Handle = null,

    pub fn init(
        allocator: std.mem.Allocator,
        io: Io,
        router: *const Router.CompiledRouter,
        config: ServerConfig,
    ) !Server {
        const signal = try io_deadline.ShutdownSignal.init();
        return .{
            .allocator = allocator,
            .io = io,
            .router = router,
            .config = config,
            .sem = .{ .permits = config.max_connections },
            .shutdown_signal = signal,
        };
    }

    pub fn deinit(self: *Server) void {
        self.shutdown_signal.deinit();
    }

    /// Signals graceful shutdown from any thread: stops accepting new connections,
    /// wakes all idle keep-alive readers and the accept loop immediately, and
    /// best-effort calls `netShutdown` on the active listener handle.
    pub fn shutdown(self: *Server) void {
        self.shutting_down.store(true, .release);
        self.shutdown_signal.trigger();

        self.listener_mutex.lockUncancelable(self.io);
        const maybe_handle = self.active_listener;
        self.listener_mutex.unlock(self.io);
        if (maybe_handle) |handle| {
            _ = self.io.vtable.netShutdown(self.io.userdata, handle, .both) catch {};
        }
    }

    /// Runs the accept loop until `shutdown()` is called or the task is canceled,
    /// then waits up to `shutdown_grace_ms` for in-flight connections to finish.
    pub fn serve(self: *Server, listener: *net.Server) !void {
        self.listener_mutex.lockUncancelable(self.io);
        self.active_listener = listener.socket.handle;
        self.listener_mutex.unlock(self.io);
        defer {
            self.listener_mutex.lockUncancelable(self.io);
            self.active_listener = null;
            self.listener_mutex.unlock(self.io);
        }

        var group: Io.Group = .init;
        var serve_err: ?anyerror = null;

        while (!self.shutting_down.load(.acquire)) {
            self.sem.waitTimeout(self.io, .{
                .duration = .{
                    .raw = .fromMilliseconds(msToI64(self.config.saturation_warn_interval_ms)),
                    .clock = .awake,
                },
            }) catch |err| switch (err) {
                error.Timeout => {
                    if (self.shutting_down.load(.acquire)) break;
                    log.warn("max_connections reached; backpressuring accept", .{});
                    continue;
                },
                error.Canceled => break,
            };

            if (self.shutting_down.load(.acquire)) {
                self.sem.post(self.io);
                break;
            }

            switch (self.waitForAccept(listener.socket.handle)) {
                .ready => {},
                .shutdown, .canceled => {
                    self.sem.post(self.io);
                    break;
                },
            }

            if (self.shutting_down.load(.acquire)) {
                self.sem.post(self.io);
                break;
            }

            const stream = listener.accept(self.io) catch |err| {
                self.sem.post(self.io);
                if (self.shutting_down.load(.acquire)) break;
                switch (err) {
                    error.Canceled, error.SocketNotListening => break,
                    error.ConnectionAborted, error.WouldBlock => continue,
                    else => {
                        serve_err = err;
                        break;
                    },
                }
            };

            self.spawnConnection(&group, stream);
        }

        self.awaitGroupWithGrace(&group);
        if (serve_err) |err| return err;
    }

    fn spawnConnection(self: *Server, group: *Io.Group, stream: net.Stream) void {
        group.concurrent(self.io, handleConnection, .{ self, stream }) catch |err| {
            self.sem.post(self.io);
            stream.close(self.io);
            log.warn("failed to spawn connection task: {s}", .{@errorName(err)});
        };
    }

    const AcceptWait = enum { ready, shutdown, canceled };

    /// Polls both the listening socket and `shutdown_signal.readFd()` so
    /// `shutdown()` wakes accept immediately on POSIX platforms where
    /// `shutdown(listen_fd)` returns `ENOTCONN` (macOS XNU).
    fn waitForAccept(self: *Server, listen_fd: net.Socket.Handle) AcceptWait {
        var pfds = [2]posix.pollfd{
            .{
                .fd = listen_fd,
                .events = posix.POLL.IN | posix.POLL.ERR | posix.POLL.HUP,
                .revents = 0,
            },
            .{
                .fd = self.shutdown_signal.readFd(),
                .events = posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR,
                .revents = 0,
            },
        };

        while (true) {
            if (self.shutting_down.load(.acquire)) return .shutdown;
            self.io.checkCancel() catch return .canceled;

            pfds[0].revents = 0;
            pfds[1].revents = 0;
            const rc = posix.system.poll(&pfds, pfds.len, accept_poll_ms);
            switch (posix.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) continue;
                    if (pfds[1].revents != 0) return .shutdown;
                    if (pfds[0].revents != 0) return .ready;
                },
                .INTR => continue,
                else => return .shutdown,
            }
        }
    }

    /// Waits for `group` on a dedicated waiter future so grace-period timeout
    /// cancels the group strictly on the waiter thread without cross-thread
    /// races on `Io.Group`.
    fn awaitGroupWithGrace(self: *Server, group: *Io.Group) void {
        const GroupWaiter = struct {
            group: *Io.Group,
            io: Io,
            done: Io.Event = .unset,

            fn run(ctx: *@This()) void {
                ctx.group.await(ctx.io) catch {};
                ctx.done.set(ctx.io);
            }
        };

        var waiter: GroupWaiter = .{ .group = group, .io = self.io };
        var waiter_fut = self.io.concurrent(GroupWaiter.run, .{&waiter}) catch {
            group.cancel(self.io);
            return;
        };

        waiter.done.waitTimeout(self.io, .{
            .duration = .{
                .raw = .fromMilliseconds(msToI64(self.config.shutdown_grace_ms)),
                .clock = .awake,
            },
        }) catch {
            _ = waiter_fut.cancel(self.io);
            return;
        };

        _ = waiter_fut.await(self.io);
    }

    fn handleConnection(self: *Server, stream: net.Stream) Io.Cancelable!void {
        defer self.sem.post(self.io);
        defer stream.close(self.io);

        const in_buf_len = @max(self.config.io_buffer_bytes, self.config.max_header_bytes);
        const in_buf = self.allocator.alloc(u8, in_buf_len) catch {
            log.warn("failed to allocate connection read buffer", .{});
            return;
        };
        defer self.allocator.free(in_buf);

        const out_buf = self.allocator.alloc(u8, self.config.io_buffer_bytes) catch {
            log.warn("failed to allocate connection write buffer", .{});
            return;
        };
        defer self.allocator.free(out_buf);

        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();

        var dr = io_deadline.DeadlineReader.init(stream, self.io, in_buf);
        // Zero-length buffer on DeadlineWriter because `out_buf` backs `ShutdownCloseWriter`.
        var dw = io_deadline.DeadlineWriter.init(stream, self.io, &.{});
        var http_server = std.http.Server.init(&dr.interface, &dw.interface);
        http_server.reader.max_head_len = self.config.max_header_bytes;

        var first_request = true;
        while (!self.shutting_down.load(.acquire)) {
            const header_timeout_ms = if (first_request)
                self.config.read_header_timeout_ms
            else
                self.config.idle_timeout_ms;
            dr.setDeadline(deadlineFromNowMs(self.io, header_timeout_ms));
            dr.setShutdownFd(self.shutdown_signal.readFd());
            dw.setDeadline(deadlineFromNowMs(self.io, self.config.write_timeout_ms));

            var http_req = http_server.receiveHead() catch |err| switch (err) {
                error.HttpConnectionClosing, error.HttpRequestTruncated => break,
                error.HttpHeadersOversize => {
                    sendRawError(
                        &dw,
                        self.io,
                        self.config.write_timeout_ms,
                        "431 Request Header Fields Too Large",
                        "Request Header Fields Too Large\n",
                    );
                    break;
                },
                error.HttpHeadersInvalid => {
                    sendRawError(
                        &dw,
                        self.io,
                        self.config.write_timeout_ms,
                        "400 Bad Request",
                        "Bad Request\n",
                    );
                    break;
                },
                error.ReadFailed => {
                    if (dr.err) |io_err| switch (io_err) {
                        error.Timeout => {
                            if (first_request) {
                                sendRawError(
                                    &dw,
                                    self.io,
                                    self.config.write_timeout_ms,
                                    "408 Request Timeout",
                                    "Request Timeout\n",
                                );
                            }
                        },
                        error.Canceled => return error.Canceled,
                        else => {},
                    };
                    break;
                },
            };

            // std/http.zig:405 checks `head_len >= max_head_len` only at loop top,
            // so when `in_buf.len > max_header_bytes` a single fillMore() can return
            // a finished head larger than `max_header_bytes`.
            if (http_req.head_buffer.len > self.config.max_header_bytes) {
                sendRawError(
                    &dw,
                    self.io,
                    self.config.write_timeout_ms,
                    "431 Request Header Fields Too Large",
                    "Request Header Fields Too Large\n",
                );
                break;
            }

            first_request = false;
            // Clear shutdown pipe while executing an accepted request so in-flight
            // body reads can finish gracefully instead of aborting mid-request.
            dr.setShutdownFd(null);
            dr.setDeadline(deadlineFromNowMs(self.io, self.config.read_header_timeout_ms));
            dw.setDeadline(deadlineFromNowMs(self.io, self.config.write_timeout_ms));

            var req = http_io.Request.init(&http_req, self.config.max_body_bytes);
            const allow_keep_alive = http_req.head.keep_alive and !self.shutting_down.load(.acquire);
            var sw = ShutdownCloseWriter.init(&dw.interface, &self.shutting_down, out_buf);
            var res = http_io.Response.init(&sw.interface, http_req.head.version, http_req.head.method, allow_keep_alive);

            if (req.expectStatus() == .invalid) {
                res.keep_alive = false;
                _ = res.status(.expectation_failed);
                res.text("Expectation Failed\n") catch {};
                _ = arena.reset(.{ .retain_with_limit = self.config.arena_retain_limit });
                break;
            }

            self.router.serveRequest(&req, &res, arena.allocator());
            if (!res.headers_sent) {
                res.empty(res.status_code) catch {
                    res.keep_alive = false;
                };
            }
            sw.interface.flush() catch {
                res.keep_alive = false;
            };
            dw.interface.flush() catch {
                res.keep_alive = false;
            };

            const drained = req.finishKeepAlive(self.config.max_drain_bytes);
            const can_keep_alive = res.keep_alive and
                !self.shutting_down.load(.acquire) and
                drained and
                http_server.reader.state == .ready;

            _ = arena.reset(.{ .retain_with_limit = self.config.arena_retain_limit });
            if (!can_keep_alive) break;
        }
    }
};

/// Buffers the start of a single HTTP response and injects `connection: close`
/// (or strips `connection: keep-alive` on HTTP/1.0) if `shutting_down` flips
/// true while an in-flight handler is running before response headers flush.
const ShutdownCloseWriter = struct {
    inner: *Io.Writer,
    shutting_down: *const std.atomic.Value(bool),
    state: enum { check_head, passthrough } = .check_head,
    interface: Io.Writer,

    fn init(
        inner: *Io.Writer,
        shutting_down: *const std.atomic.Value(bool),
        buffer: []u8,
    ) ShutdownCloseWriter {
        return .{
            .inner = inner,
            .shutting_down = shutting_down,
            .interface = .{
                .vtable = &.{
                    .drain = drain,
                },
                .buffer = buffer,
            },
        };
    }

    fn drain(io_w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *ShutdownCloseWriter = @alignCast(@fieldParentPtr("interface", io_w));
        const buffered = io_w.buffered();

        if (buffered.len > 0) {
            if (self.state == .check_head) {
                try self.writeHeadChecked(buffered);
                self.state = .passthrough;
            } else {
                try self.inner.writeAll(buffered);
            }
            return io_w.consume(buffered.len);
        }

        if (self.state == .check_head) {
            for (data[0 .. data.len - 1]) |chunk| {
                if (chunk.len == 0) continue;
                try self.writeHeadChecked(chunk);
                self.state = .passthrough;
                return chunk.len;
            }
            self.state = .passthrough;
        }

        for (data[0 .. data.len - 1]) |chunk| {
            if (chunk.len == 0) continue;
            try self.inner.writeAll(chunk);
            return chunk.len;
        }
        const pattern = data[data.len - 1];
        if (splat == 0 or pattern.len == 0) return 0;
        try self.inner.writeAll(pattern);
        return pattern.len;
    }

    fn writeHeadChecked(self: *ShutdownCloseWriter, bytes: []const u8) Io.Writer.Error!void {
        if (!self.shutting_down.load(.acquire)) {
            return self.inner.writeAll(bytes);
        }

        if (std.mem.startsWith(u8, bytes, "HTTP/1.1 ")) {
            const line_end = std.mem.find(u8, bytes, "\r\n") orelse {
                return self.inner.writeAll(bytes);
            };
            const head_end = std.mem.find(u8, bytes, "\r\n\r\n") orelse bytes.len;
            const header_region = bytes[line_end..head_end];
            if (!hasConnectionClose(header_region)) {
                try self.inner.writeAll(bytes[0 .. line_end + 2]);
                try self.inner.writeAll("connection: close\r\n");
                try self.inner.writeAll(bytes[line_end + 2 ..]);
                return;
            }
            return self.inner.writeAll(bytes);
        }

        if (std.mem.startsWith(u8, bytes, "HTTP/1.0 ")) {
            const line_end = std.mem.find(u8, bytes, "\r\n") orelse {
                return self.inner.writeAll(bytes);
            };
            const after_status = bytes[line_end + 2 ..];
            const ka_hdr = "connection: keep-alive\r\n";
            if (after_status.len >= ka_hdr.len and
                std.ascii.eqlIgnoreCase(after_status[0..ka_hdr.len], ka_hdr))
            {
                try self.inner.writeAll(bytes[0 .. line_end + 2]);
                try self.inner.writeAll(after_status[ka_hdr.len..]);
                return;
            }
            return self.inner.writeAll(bytes);
        }

        return self.inner.writeAll(bytes);
    }
};

fn hasConnectionClose(header_region: []const u8) bool {
    var it = std.mem.splitSequence(u8, header_region, "\r\n");
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (std.ascii.startsWithIgnoreCase(line, "connection:")) {
            const val = std.mem.trim(u8, line["connection:".len..], " \t");
            if (std.ascii.eqlIgnoreCase(val, "close")) return true;
        }
    }
    return false;
}

fn sendRawError(
    dw: *io_deadline.DeadlineWriter,
    io: Io,
    timeout_ms: u64,
    comptime status_line: []const u8,
    comptime body: []const u8,
) void {
    const raw = comptime std.fmt.comptimePrint(
        "HTTP/1.1 {s}\r\nconnection: close\r\ncontent-type: text/plain; charset=utf-8\r\ncontent-length: {d}\r\n\r\n{s}",
        .{ status_line, body.len, body },
    );
    dw.setDeadline(deadlineFromNowMs(io, timeout_ms));
    dw.interface.writeAll(raw) catch return;
    dw.interface.flush() catch return;
}

fn msToI64(ms: u64) i64 {
    return @intCast(@min(ms, @as(u64, std.math.maxInt(i64))));
}

fn deadlineFromNowMs(io: Io, ms: u64) Io.Timeout {
    return .{ .deadline = .fromNow(io, .{ .raw = .fromMilliseconds(msToI64(ms)), .clock = .awake }) };
}

// ---------------------------------------------------------------------------
// Tests (T11: backpressure, idle wakeup, graceful shutdown, grace cancel, errors)
// ---------------------------------------------------------------------------

const testing = std.testing;
const handler_mod = @import("handler.zig");

fn listenLoopback(io: Io) !net.Server {
    const addr: net.IpAddress = try .parseIp4("127.0.0.1", 0);
    return addr.listen(io, .{});
}

fn readHttpResponse(stream: net.Stream, io: Io, buf: []u8, timeout_ms: u64) ![]const u8 {
    var rbuf: [1024]u8 = undefined;
    var dr = io_deadline.DeadlineReader.init(stream, io, &rbuf);
    dr.setDeadline(deadlineFromNowMs(io, timeout_ms));

    var total: usize = 0;
    while (total < buf.len) {
        if (dr.interface.bufferedLen() == 0) {
            dr.interface.fillMore() catch |err| switch (err) {
                error.EndOfStream => break,
                error.ReadFailed => return dr.err orelse err,
            };
        }
        const avail = dr.interface.buffered();
        const take = @min(avail.len, buf.len - total);
        @memcpy(buf[total .. total + take], avail[0..take]);
        dr.interface.toss(take);
        total += take;

        if (std.mem.find(u8, buf[0..total], "\r\n\r\n")) |head_end| {
            const head = buf[0..head_end];
            const body_so_far = total - (head_end + 4);
            if (parseContentLength(head)) |cl| {
                if (body_so_far >= cl) break;
            }
        }
    }
    return buf[0..total];
}

fn parseContentLength(head: []const u8) ?usize {
    var it = std.mem.splitSequence(u8, head, "\r\n");
    while (it.next()) |line| {
        if (std.ascii.startsWithIgnoreCase(line, "content-length:")) {
            const val = std.mem.trim(u8, line["content-length:".len..], " \t");
            return std.fmt.parseInt(usize, val, 10) catch null;
        }
    }
    return null;
}

fn sendAll(stream: net.Stream, io: Io, data: []const u8, timeout_ms: u64) !void {
    var wbuf: [1024]u8 = undefined;
    var dw = io_deadline.DeadlineWriter.init(stream, io, &wbuf);
    dw.setDeadline(deadlineFromNowMs(io, timeout_ms));
    try dw.interface.writeAll(data);
    try dw.interface.flush();
}

const ServerThreadCtx = struct {
    server: *Server,
    listener: *net.Server,
    err: ?anyerror = null,

    fn run(ctx: *@This()) void {
        ctx.server.serve(ctx.listener) catch |err| {
            ctx.err = err;
        };
    }
};

test "T11.1 max_connections backpressure caps in-flight concurrency at 2" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const State = struct {
        io: Io,
        in_flight: std.atomic.Value(usize) = .init(0),
        peak: std.atomic.Value(usize) = .init(0),

        fn slow(self: *@This(), _: *http_io.Request, res: *http_io.Response) !void {
            const cur = self.in_flight.fetchAdd(1, .acq_rel) + 1;
            defer _ = self.in_flight.fetchSub(1, .acq_rel);

            var prev = self.peak.load(.acquire);
            while (cur > prev) {
                if (self.peak.cmpxchgWeak(prev, cur, .acq_rel, .acquire)) |actual| {
                    prev = actual;
                } else break;
            }

            try self.io.sleep(.fromMilliseconds(100), .awake);
            try res.text("ok");
        }
    };

    var state: State = .{ .io = io };
    var router = Router.Router.init(testing.allocator, .{});
    defer router.deinit();
    try router.get("/slow", handler_mod.bind(&state, State.slow));
    var compiled = try router.compile();
    defer compiled.deinit();

    var listener = try listenLoopback(io);
    defer listener.deinit(io);
    var srv = try Server.init(testing.allocator, io, &compiled, .{
        .max_connections = 2,
        .saturation_warn_interval_ms = 5_000,
        .shutdown_grace_ms = 2_000,
    });
    defer srv.deinit();

    var srv_ctx: ServerThreadCtx = .{ .server = &srv, .listener = &listener };
    const srv_thread = try std.Thread.spawn(.{}, ServerThreadCtx.run, .{&srv_ctx});
    var srv_joined = false;
    defer if (!srv_joined) {
        srv.shutdown();
        srv_thread.join();
    };

    const ClientCtx = struct {
        addr: net.IpAddress,
        io: Io,
        ok: bool = false,

        fn run(ctx: *@This()) void {
            const stream = ctx.addr.connect(ctx.io, .{ .mode = .stream, .protocol = .tcp }) catch return;
            defer stream.close(ctx.io);
            sendAll(stream, ctx.io, "GET /slow HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n", 5_000) catch return;
            var resp_buf: [1024]u8 = undefined;
            const resp = readHttpResponse(stream, ctx.io, &resp_buf, 5_000) catch return;
            if (std.mem.startsWith(u8, resp, "HTTP/1.1 200 OK\r\n") and std.mem.endsWith(u8, resp, "\r\n\r\nok")) {
                ctx.ok = true;
            }
        }
    };

    var clients: [3]ClientCtx = @splat(.{ .addr = listener.socket.address, .io = io });
    var threads: [3]std.Thread = undefined;
    for (&clients, &threads) |*c, *t| {
        t.* = try std.Thread.spawn(.{}, ClientCtx.run, .{c});
    }
    for (&threads) |*t| t.join();

    srv.shutdown();
    srv_thread.join();
    srv_joined = true;

    try testing.expectEqual(@as(?anyerror, null), srv_ctx.err);
    for (clients) |c| {
        try testing.expect(c.ok);
    }
    try testing.expect(state.peak.load(.acquire) <= 2);
    try testing.expectEqual(@as(usize, 0), state.in_flight.load(.acquire));
}

test "T11.2 idle keep-alive wakes immediately on shutdown before idle_timeout_ms" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var router = Router.Router.init(testing.allocator, .{});
    defer router.deinit();
    try router.get("/ping", handler_mod.handler(struct {
        fn run(_: *http_io.Request, res: *http_io.Response) !void {
            try res.text("pong");
        }
    }.run));
    var compiled = try router.compile();
    defer compiled.deinit();

    var listener = try listenLoopback(io);
    defer listener.deinit(io);
    var srv = try Server.init(testing.allocator, io, &compiled, .{
        .idle_timeout_ms = 5_000,
        .read_header_timeout_ms = 5_000,
        .shutdown_grace_ms = 2_000,
    });
    defer srv.deinit();

    var srv_ctx: ServerThreadCtx = .{ .server = &srv, .listener = &listener };
    const srv_thread = try std.Thread.spawn(.{}, ServerThreadCtx.run, .{&srv_ctx});
    var srv_joined = false;
    defer if (!srv_joined) {
        srv.shutdown();
        srv_thread.join();
    };

    const client = try listener.socket.address.connect(io, .{ .mode = .stream, .protocol = .tcp });
    defer client.close(io);

    try sendAll(client, io, "GET /ping HTTP/1.1\r\nHost: localhost\r\n\r\n", 2_000);
    var resp_buf: [1024]u8 = undefined;
    const resp = try readHttpResponse(client, io, &resp_buf, 2_000);
    try testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200 OK\r\n"));
    try testing.expect(std.mem.endsWith(u8, resp, "\r\n\r\npong"));

    // Keep connection open and idle, then trigger shutdown.
    const start = Io.Clock.Timestamp.now(io, .awake);
    srv.shutdown();
    srv_thread.join();
    srv_joined = true;
    const elapsed_ms = start.untilNow(io).raw.toMilliseconds();

    try testing.expectEqual(@as(?anyerror, null), srv_ctx.err);
    try testing.expect(elapsed_ms < 500);
}

test "T11.3 graceful shutdown lets in-flight request complete with connection: close" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const Gate = struct {
        io: Io,
        entered: Io.Event = .unset,
        release: Io.Event = .unset,

        fn handle(self: *@This(), _: *http_io.Request, res: *http_io.Response) !void {
            self.entered.set(self.io);
            try self.release.wait(self.io);
            try res.text("finished");
        }
    };

    var gate: Gate = .{ .io = io };
    var router = Router.Router.init(testing.allocator, .{});
    defer router.deinit();
    try router.get("/wait", handler_mod.bind(&gate, Gate.handle));
    var compiled = try router.compile();
    defer compiled.deinit();

    var listener = try listenLoopback(io);
    defer listener.deinit(io);
    var srv = try Server.init(testing.allocator, io, &compiled, .{
        .shutdown_grace_ms = 2_000,
    });
    defer srv.deinit();

    var srv_ctx: ServerThreadCtx = .{ .server = &srv, .listener = &listener };
    const srv_thread = try std.Thread.spawn(.{}, ServerThreadCtx.run, .{&srv_ctx});
    var srv_joined = false;
    defer if (!srv_joined) {
        gate.release.set(io);
        srv.shutdown();
        srv_thread.join();
    };

    const client = try listener.socket.address.connect(io, .{ .mode = .stream, .protocol = .tcp });
    defer client.close(io);

    try sendAll(client, io, "GET /wait HTTP/1.1\r\nHost: localhost\r\n\r\n", 2_000);
    try gate.entered.wait(io);

    // Initiate shutdown while the handler is blocked inside `gate.release.wait`.
    srv.shutdown();
    try io.sleep(.fromMilliseconds(20), .awake);
    gate.release.set(io);

    var resp_buf: [1024]u8 = undefined;
    const resp = try readHttpResponse(client, io, &resp_buf, 2_000);
    srv_thread.join();
    srv_joined = true;

    try testing.expectEqual(@as(?anyerror, null), srv_ctx.err);
    try testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200 OK\r\n"));
    try testing.expect(std.mem.find(u8, resp, "connection: close\r\n") != null);
    try testing.expect(std.mem.endsWith(u8, resp, "\r\n\r\nfinished"));
}

test "T11.4 graceful shutdown grace timeout cancels stuck handler" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const Stuck = struct {
        io: Io,
        entered: Io.Event = .unset,

        fn handle(self: *@This(), _: *http_io.Request, res: *http_io.Response) !void {
            self.entered.set(self.io);
            try self.io.sleep(.fromMilliseconds(10_000), .awake);
            try res.text("too-late");
        }
    };

    var stuck: Stuck = .{ .io = io };
    var router = Router.Router.init(testing.allocator, .{});
    defer router.deinit();
    try router.get("/stuck", handler_mod.bind(&stuck, Stuck.handle));
    var compiled = try router.compile();
    defer compiled.deinit();

    var listener = try listenLoopback(io);
    defer listener.deinit(io);
    var srv = try Server.init(testing.allocator, io, &compiled, .{
        .shutdown_grace_ms = 80,
    });
    defer srv.deinit();

    var srv_ctx: ServerThreadCtx = .{ .server = &srv, .listener = &listener };
    const srv_thread = try std.Thread.spawn(.{}, ServerThreadCtx.run, .{&srv_ctx});
    var srv_joined = false;
    defer if (!srv_joined) {
        srv.shutdown();
        srv_thread.join();
    };

    const client = try listener.socket.address.connect(io, .{ .mode = .stream, .protocol = .tcp });
    defer client.close(io);

    try sendAll(client, io, "GET /stuck HTTP/1.1\r\nHost: localhost\r\n\r\n", 2_000);
    try stuck.entered.wait(io);

    const start = Io.Clock.Timestamp.now(io, .awake);
    srv.shutdown();
    srv_thread.join();
    srv_joined = true;
    const elapsed_ms = start.untilNow(io).raw.toMilliseconds();

    try testing.expectEqual(@as(?anyerror, null), srv_ctx.err);
    try testing.expect(elapsed_ms >= 50 and elapsed_ms < 500);
}

test "T11.5 protocol errors (431, 400, 417) and per-connection arena reuse" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var router = Router.Router.init(testing.allocator, .{});
    defer router.deinit();
    try router.get("/alloc", handler_mod.handler(struct {
        fn run(_: *http_io.Request, res: *http_io.Response, arena: std.mem.Allocator) !void {
            const buf = try arena.alloc(u8, 4096);
            @memset(buf, 'a');
            try res.text(buf[0..4]);
        }
    }.run));
    try router.post("/expect", handler_mod.handler(struct {
        fn run(_: *http_io.Request, res: *http_io.Response) !void {
            try res.text("should-not-run");
        }
    }.run));
    var compiled = try router.compile();
    defer compiled.deinit();

    var listener = try listenLoopback(io);
    defer listener.deinit(io);
    var srv = try Server.init(testing.allocator, io, &compiled, .{
        .max_header_bytes = 256,
        .io_buffer_bytes = 512,
        .arena_retain_limit = 8 * 1024,
        .shutdown_grace_ms = 2_000,
    });
    defer srv.deinit();

    var srv_ctx: ServerThreadCtx = .{ .server = &srv, .listener = &listener };
    const srv_thread = try std.Thread.spawn(.{}, ServerThreadCtx.run, .{&srv_ctx});
    defer {
        srv.shutdown();
        srv_thread.join();
    }

    // 1. Oversize headers -> 431 (even though io_buffer_bytes > max_header_bytes).
    {
        const c = try listener.socket.address.connect(io, .{ .mode = .stream, .protocol = .tcp });
        defer c.close(io);
        var big_hdr: [320]u8 = undefined;
        @memset(&big_hdr, 'x');
        var req_buf: [512]u8 = undefined;
        const req = try std.fmt.bufPrint(&req_buf, "GET /alloc HTTP/1.1\r\nHost: localhost\r\nX-Big: {s}\r\n\r\n", .{&big_hdr});
        try sendAll(c, io, req, 2_000);
        var resp_buf: [1024]u8 = undefined;
        const resp = try readHttpResponse(c, io, &resp_buf, 2_000);
        try testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 431 "));
        try testing.expect(std.mem.find(u8, resp, "connection: close\r\n") != null);
    }

    // 2. Invalid HTTP headers -> 400.
    {
        const c = try listener.socket.address.connect(io, .{ .mode = .stream, .protocol = .tcp });
        defer c.close(io);
        try sendAll(c, io, "BADLINE\r\n\r\n", 2_000);
        var resp_buf: [1024]u8 = undefined;
        const resp = try readHttpResponse(c, io, &resp_buf, 2_000);
        try testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 400 "));
        try testing.expect(std.mem.find(u8, resp, "connection: close\r\n") != null);
    }

    // 3. Invalid Expect header -> 417.
    {
        const c = try listener.socket.address.connect(io, .{ .mode = .stream, .protocol = .tcp });
        defer c.close(io);
        try sendAll(c, io, "POST /expect HTTP/1.1\r\nHost: localhost\r\nExpect: nope\r\nContent-Length: 2\r\n\r\nhi", 2_000);
        var resp_buf: [1024]u8 = undefined;
        const resp = try readHttpResponse(c, io, &resp_buf, 2_000);
        try testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 417 "));
        try testing.expect(std.mem.find(u8, resp, "connection: close\r\n") != null);
    }

    // 4. Multiple keep-alive requests reuse per-connection arena without leaks.
    {
        const c = try listener.socket.address.connect(io, .{ .mode = .stream, .protocol = .tcp });
        defer c.close(io);
        for (0..3) |i| {
            const conn_hdr = if (i == 2) "Connection: close\r\n" else "";
            var req_buf: [128]u8 = undefined;
            const req = try std.fmt.bufPrint(&req_buf, "GET /alloc HTTP/1.1\r\nHost: localhost\r\n{s}\r\n", .{conn_hdr});
            try sendAll(c, io, req, 2_000);
            var resp_buf: [1024]u8 = undefined;
            const resp = try readHttpResponse(c, io, &resp_buf, 2_000);
            try testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200 OK\r\n"));
            try testing.expect(std.mem.endsWith(u8, resp, "\r\n\r\naaaa"));
        }
    }
}

test "T11.6 spawnConnection releases semaphore permit when group.concurrent fails" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const base_io = threaded.io();

    var failing_vtable = base_io.vtable.*;
    failing_vtable.groupConcurrent = struct {
        fn fail(
            _: ?*anyopaque,
            _: *Io.Group,
            _: []const u8,
            _: std.mem.Alignment,
            _: *const fn (*const anyopaque) void,
        ) Io.ConcurrentError!void {
            return error.ConcurrencyUnavailable;
        }
    }.fail;
    const failing_io: Io = .{ .userdata = base_io.userdata, .vtable = &failing_vtable };

    var router = Router.Router.init(testing.allocator, .{});
    defer router.deinit();
    var compiled = try router.compile();
    defer compiled.deinit();

    var listener = try listenLoopback(base_io);
    defer listener.deinit(base_io);
    const client = try listener.socket.address.connect(base_io, .{ .mode = .stream, .protocol = .tcp });
    defer client.close(base_io);
    const peer = try listener.accept(base_io);

    var srv = try Server.init(testing.allocator, failing_io, &compiled, .{
        .max_connections = 1,
    });
    defer srv.deinit();

    // Simulate accept loop consuming the sole permit before calling spawnConnection.
    try srv.sem.wait(base_io);
    try testing.expectEqual(@as(usize, 0), srv.sem.permits);

    var group: Io.Group = .init;
    srv.spawnConnection(&group, peer);

    // Permit must have been released back to 1 and peer closed cleanly.
    try testing.expectEqual(@as(usize, 1), srv.sem.permits);
}
