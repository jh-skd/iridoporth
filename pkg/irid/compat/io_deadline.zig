// UPSTREAM(zig 0.17.1):
// - std/Io/net.zig: `Stream.Reader` / `Stream.Writer` have no timeout parameter.
// - std/Io.zig:562: `io.operateTimeout` omits `defer batch.cancel(io)` on timeout/error,
//   which can leak backend batch resources on error paths.
// - std/Io/Uring.zig & std/Io/Dispatch.zig: `Io.Batch` `.net_read` / `.net_write` are still
//   `TODO` panics (`Uring.zig:2121,2419,2423,2531,2532`, `Dispatch.zig:1715,1716,2140,2141,2203,2204`);
//   `Io.Threaded` on POSIX polls and then executes blocking `recvmsg`/`sendmsg`.
// - std/Io/Threaded.zig:13530: `netWritePosix` omits `MSG.DONTWAIT` and treats `EAGAIN` as
//   `errnoBug` (line 13548), so `Io.Batch` `.net_write` after `poll(POLLOUT)` can block
//   indefinitely in `sendmsg` when `SO_SNDLOWAT <= free_sndbuf < chunk_len`. Moreover, on
//   macOS XNU, `MSG_DONTWAIT` alone on a blocking TCP socket still blocks in `sendmsg`/`send`
//   once partially full; `DeadlineWriter.drain` therefore temporarily enables `O_NONBLOCK`
//   around `sendmsg` and restores the original fd flags via `defer` so `DeadlineReader`
//   (`Io.Batch` `.net_read`) never observes unexpected `EAGAIN`.
// - std/Io/Writer.zig: `sendFile` is not part of `Io.Operation`, so it has no timeout control.
//
// RETIREMENT:
// Retire this compat module back to `std.Io.net.Stream.Reader` / `std.Io.net.Stream.Writer`
// once Zig's stdlib adds timeout support to stream readers/writers, adds `defer batch.cancel(io)`
// to `Io.operateTimeout`, fixes `netWritePosix` to avoid blocking after `POLLOUT` (e.g., via
// `MSG.DONTWAIT`), implements `.net_read` / `.net_write` in `Evented` backends
// (`Io.Uring` / `Io.Dispatch`), and integrates `sendFile` with timeouts.
//
// PLATFORM NOTE:
// In Zig 0.17.1, this timeout driver supports POSIX `Io.Threaded` (`poll` + `recvmsg`/`sendmsg`).
// `ShutdownSignal` uses POSIX `pipe` + `fcntl` (`FD_CLOEXEC`, `O_NONBLOCK`) for macOS/Linux
// portability without relying on `pipe2`.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const net = std.Io.net;
const posix = std.posix;

pub const DeadlineError = error{ Timeout, Canceled, Shutdown };

const invalid_fd: posix.fd_t = -1;
const max_iovecs_len = 8;

/// Process-local shutdown wakeup pipe for interrupting blocked `DeadlineReader` calls.
/// Closing the write end wakes all concurrent readers polling `readFd()` with `POLLHUP`/`POLLIN`.
pub const ShutdownSignal = struct {
    pub const State = enum(u8) { running = 0, triggered = 1 };

    read_fd: posix.fd_t,
    write_fd: posix.fd_t,
    state: std.atomic.Value(State) = .init(.running),

    pub const InitError = error{
        ProcessFdQuotaExceeded,
        SystemFdQuotaExceeded,
    } || Io.UnexpectedError;

    pub fn init() InitError!ShutdownSignal {
        var fds: [2]posix.fd_t = undefined;
        switch (posix.errno(posix.system.pipe(&fds))) {
            .SUCCESS => {},
            .NFILE => return error.SystemFdQuotaExceeded,
            .MFILE => return error.ProcessFdQuotaExceeded,
            else => |err| return posix.unexpectedErrno(err),
        }
        errdefer {
            closeFd(fds[0]);
            closeFd(fds[1]);
        }
        for (fds) |fd| {
            try setCloexec(fd);
            try setNonblock(fd);
        }
        return .{
            .read_fd = fds[0],
            .write_fd = fds[1],
        };
    }

    /// Closes whichever pipe descriptors remain open.
    /// Call only after all readers polling `readFd()` have exited.
    pub fn deinit(self: *ShutdownSignal) void {
        self.closeWrite();
        if (self.read_fd != invalid_fd) {
            closeFd(self.read_fd);
            self.read_fd = invalid_fd;
        }
    }

    pub fn readFd(self: *const ShutdownSignal) posix.fd_t {
        return self.read_fd;
    }

    /// Marks shutdown as triggered and closes the write end once to wake all polling readers.
    /// Safe to call concurrently with other `trigger()` or `deinit()` calls.
    pub fn trigger(self: *ShutdownSignal) void {
        self.closeWrite();
    }

    pub fn isTriggered(self: *const ShutdownSignal) bool {
        return self.state.load(.seq_cst) == .triggered;
    }

    fn closeWrite(self: *ShutdownSignal) void {
        if (self.state.swap(.triggered, .seq_cst) == .running and self.write_fd != invalid_fd) {
            closeFd(self.write_fd);
            self.write_fd = invalid_fd;
        }
    }
};

fn setCloexec(fd: posix.fd_t) Io.UnexpectedError!void {
    switch (posix.errno(posix.system.fcntl(fd, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC)))) {
        .SUCCESS => {},
        else => |err| return posix.unexpectedErrno(err),
    }
}

fn setNonblock(fd: posix.fd_t) Io.UnexpectedError!void {
    const current = posix.system.fcntl(fd, posix.F.GETFL, @as(usize, 0));
    const current_flags: usize = switch (posix.errno(current)) {
        .SUCCESS => @intCast(current),
        else => |err| return posix.unexpectedErrno(err),
    };
    const nonblock_bit: usize = 1 << @bitOffsetOf(posix.O, "NONBLOCK");
    switch (posix.errno(posix.system.fcntl(fd, posix.F.SETFL, current_flags | nonblock_bit))) {
        .SUCCESS => {},
        else => |err| return posix.unexpectedErrno(err),
    }
}

fn closeFd(fd: posix.fd_t) void {
    switch (posix.errno(posix.system.close(fd))) {
        .SUCCESS, .INTR => {},
        else => {},
    }
}

/// `std.Io.Reader` wrapper over `std.Io.net.Stream` driven by `Io.Batch` with
/// per-operation deadline and optional shutdown-pipe wakeup.
pub const DeadlineReader = struct {
    io: Io,
    stream: net.Stream,
    deadline: Io.Timeout = .none,
    shutdown_fd: ?posix.fd_t = null,
    err: ?Error = null,
    interface: Io.Reader,

    pub const Error = Io.Operation.NetRead.Error || Io.Cancelable || error{ Timeout, Shutdown };

    pub fn init(stream: net.Stream, io: Io, buffer: []u8) DeadlineReader {
        return .{
            .io = io,
            .stream = stream,
            .deadline = .none,
            .shutdown_fd = null,
            .err = null,
            .interface = .{
                .vtable = &.{
                    .stream = streamImpl,
                    .readVec = readVec,
                },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
        };
    }

    pub fn setDeadline(self: *DeadlineReader, timeout: Io.Timeout) void {
        self.deadline = timeout;
    }

    pub fn setShutdownFd(self: *DeadlineReader, fd: ?posix.fd_t) void {
        self.shutdown_fd = fd;
    }

    fn streamImpl(io_r: *Io.Reader, io_w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const dest = limit.slice(try io_w.writableSliceGreedy(1));
        var data: [1][]u8 = .{dest};
        const n = try readVec(io_r, &data);
        io_w.advance(n);
        return n;
    }

    fn readVec(io_r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
        const r: *DeadlineReader = @alignCast(@fieldParentPtr("interface", io_r));
        const io = r.io;
        var iovecs_buffer: [max_iovecs_len][]u8 = undefined;
        const dest_n, const data_size = try io_r.writableVector(&iovecs_buffer, data);
        const dest = iovecs_buffer[0..dest_n];
        assert(dest[0].len > 0);

        r.err = null;

        const net_result: Io.Operation.NetRead.Result = if (r.shutdown_fd) |shutdown_fd| blk: {
            var wake_byte: [1]u8 = undefined;
            var wake_iov: [1][]u8 = .{&wake_byte};
            var storage: [2]Io.Operation.Storage = undefined;
            var batch: Io.Batch = .init(&storage);
            defer batch.cancel(io);

            batch.addAt(0, .{ .net_read = .{
                .socket_handle = r.stream.socket.handle,
                .data = dest,
            } });
            batch.addAt(1, .{ .file_read_streaming = .{
                .file = .{
                    .handle = shutdown_fd,
                    .flags = .{ .nonblocking = true },
                },
                .data = &wake_iov,
            } });

            batch.awaitConcurrent(io, r.deadline) catch |err| {
                r.err = switch (err) {
                    error.Timeout => error.Timeout,
                    error.Canceled => error.Canceled,
                    error.ConcurrencyUnavailable => error.SystemResources,
                };
                return error.ReadFailed;
            };

            var slot0_result: ?Io.Operation.NetRead.Result = null;
            var shutdown_ready = false;
            while (batch.next()) |completion| {
                switch (completion.index) {
                    0 => slot0_result = completion.result.net_read,
                    1 => shutdown_ready = true,
                    else => unreachable,
                }
            }
            if (shutdown_ready) {
                r.err = error.Shutdown;
                return error.ReadFailed;
            }
            break :blk slot0_result orelse {
                r.err = error.SystemResources;
                return error.ReadFailed;
            };
        } else blk: {
            var storage: [1]Io.Operation.Storage = undefined;
            var batch: Io.Batch = .init(&storage);
            defer batch.cancel(io);

            batch.addAt(0, .{ .net_read = .{
                .socket_handle = r.stream.socket.handle,
                .data = dest,
            } });

            batch.awaitConcurrent(io, r.deadline) catch |err| {
                r.err = switch (err) {
                    error.Timeout => error.Timeout,
                    error.Canceled => error.Canceled,
                    error.ConcurrencyUnavailable => error.SystemResources,
                };
                return error.ReadFailed;
            };

            const completion = batch.next() orelse {
                r.err = error.SystemResources;
                return error.ReadFailed;
            };
            assert(completion.index == 0);
            break :blk completion.result.net_read;
        };

        const read_res = net_result catch |err| {
            r.err = err;
            return error.ReadFailed;
        };
        if (read_res.data_len == 0) {
            return error.EndOfStream;
        }
        if (read_res.data_len > data_size) {
            r.interface.end += read_res.data_len - data_size;
            return data_size;
        }
        return read_res.data_len;
    }
};

/// `std.Io.Writer` wrapper over `std.Io.net.Stream` with per-operation deadline and
/// bounded chunk size (`<= max_chunk_bytes`). Uses `poll(POLLOUT)` + `sendmsg` with
/// `O_NONBLOCK` temporarily enabled (and restored via `defer`) so a partially full send
/// buffer (`SO_SNDLOWAT <= free < chunk_len`) returns partial progress instead of blocking
/// indefinitely after `POLLOUT` fires, without mutating socket blocking mode for callers
/// using `Io.Threaded` `.net_read`. Leaves `.sendFile` as default `unimplementedSendFile`.
pub const DeadlineWriter = struct {
    pub const max_chunk_bytes: usize = 32 * 1024;
    const splat_buffer_size = 256;

    io: Io,
    stream: net.Stream,
    deadline: Io.Timeout = .none,
    lazy_timeout_ms: ?u64 = null,
    err: ?Error = null,
    interface: Io.Writer,

    pub const Error = Io.Operation.NetWrite.Error || Io.Cancelable || error{Timeout};

    pub fn init(stream: net.Stream, io: Io, buffer: []u8) DeadlineWriter {
        return .{
            .io = io,
            .stream = stream,
            .deadline = .none,
            .err = null,
            .interface = .{
                .vtable = &.{
                    .drain = drain,
                },
                .buffer = buffer,
            },
        };
    }

    pub fn setDeadline(self: *DeadlineWriter, timeout: Io.Timeout) void {
        self.lazy_timeout_ms = null;
        self.deadline = timeout;
    }

    /// Defers arming the write deadline until the first `drain()` call so handler
    /// compute time before sending the response does not eat into `write_timeout_ms`.
    pub fn armLazyTimeoutMs(self: *DeadlineWriter, timeout_ms: u64) void {
        self.deadline = .none;
        self.lazy_timeout_ms = timeout_ms;
    }

    fn addIovec(iovecs: *[max_iovecs_len]posix.iovec_const, iovlen: *@FieldType(posix.msghdr_const, "iovlen"), bytes: []const u8) void {
        if (bytes.len == 0 or iovlen.* >= iovecs.len) return;
        iovecs[iovlen.*] = .{ .base = bytes.ptr, .len = bytes.len };
        iovlen.* += 1;
    }

    fn drain(io_w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        assert(data.len > 0);
        const w: *DeadlineWriter = @alignCast(@fieldParentPtr("interface", io_w));
        const io = w.io;
        w.err = null;
        if (w.deadline == .none) {
            if (w.lazy_timeout_ms) |ms| {
                const clamped: i64 = @intCast(@min(ms, @as(u64, std.math.maxInt(i64))));
                w.deadline = .{
                    .deadline = Io.Clock.Timestamp.fromNow(io, .{
                        .raw = .fromMilliseconds(clamped),
                        .clock = .awake,
                    }),
                };
                w.lazy_timeout_ms = null;
            }
        }

        var iovecs: [max_iovecs_len]posix.iovec_const = undefined;
        var splat_buf: [splat_buffer_size]u8 = undefined;
        var msg: posix.msghdr_const = .{
            .name = null,
            .namelen = 0,
            .iov = &iovecs,
            .iovlen = 0,
            .control = null,
            .controllen = 0,
            .flags = 0,
        };

        const buffered = io_w.buffered();
        if (buffered.len > 0) {
            addIovec(&iovecs, &msg.iovlen, buffered[0..@min(buffered.len, max_chunk_bytes)]);
        } else {
            var chosen = false;
            for (data[0 .. data.len - 1]) |bytes| {
                if (bytes.len == 0) continue;
                addIovec(&iovecs, &msg.iovlen, bytes[0..@min(bytes.len, max_chunk_bytes)]);
                chosen = true;
                break;
            }
            if (!chosen) {
                const pattern = data[data.len - 1];
                if (splat == 0 or pattern.len == 0) return 0;
                if (pattern.len >= max_chunk_bytes) {
                    addIovec(&iovecs, &msg.iovlen, pattern[0..max_chunk_bytes]);
                } else if (pattern.len == 1) {
                    const max_bytes = @min(splat, max_chunk_bytes);
                    const fill_len = @min(splat_buf.len, max_bytes);
                    @memset(splat_buf[0..fill_len], pattern[0]);
                    var remaining = max_bytes;
                    while (remaining > 0 and msg.iovlen < iovecs.len) {
                        const seg_len = @min(remaining, fill_len);
                        addIovec(&iovecs, &msg.iovlen, splat_buf[0..seg_len]);
                        remaining -= seg_len;
                    }
                } else {
                    const max_repeats = @min(splat, max_chunk_bytes / pattern.len);
                    var i: usize = 0;
                    while (i < max_repeats and msg.iovlen < iovecs.len) : (i += 1) {
                        addIovec(&iovecs, &msg.iovlen, pattern);
                    }
                }
            }
        }
        assert(msg.iovlen > 0);

        const deadline_ts = w.deadline.toTimestamp(io);
        const send_flags: u32 =
            (if (@hasDecl(posix.MSG, "DONTWAIT")) @as(u32, posix.MSG.DONTWAIT) else 0) |
            (if (@hasDecl(posix.MSG, "NOSIGNAL")) @as(u32, posix.MSG.NOSIGNAL) else 0);

        var pfd = [1]posix.pollfd{.{
            .fd = w.stream.socket.handle,
            .events = posix.POLL.OUT | posix.POLL.ERR,
            .revents = 0,
        }};

        while (true) {
            io.checkCancel() catch |err| {
                w.err = err;
                return error.WriteFailed;
            };

            const timeout_ms: i32 = if (deadline_ts) |d| blk: {
                const dur = d.durationFromNow(io);
                break :blk @intCast(@min(@max(0, dur.raw.toMilliseconds()), std.math.maxInt(i32)));
            } else -1;

            pfd[0].revents = 0;
            const poll_rc = posix.system.poll(&pfd, 1, timeout_ms);
            switch (posix.errno(poll_rc)) {
                .SUCCESS => {
                    if (poll_rc == 0) {
                        if (deadline_ts == null) continue;
                        w.err = error.Timeout;
                        return error.WriteFailed;
                    }
                },
                .INTR => continue,
                else => {
                    w.err = error.SystemResources;
                    return error.WriteFailed;
                },
            }

            const send_rc = sendmsgNonblocking(w.stream.socket.handle, &msg, send_flags) catch |err| {
                w.err = err;
                return error.WriteFailed;
            };
            switch (posix.errno(send_rc)) {
                .SUCCESS => return io_w.consume(@intCast(send_rc)),
                .INTR => continue,
                .AGAIN => {
                    if (deadline_ts) |d| {
                        if (d.durationFromNow(io).raw.nanoseconds <= 0) {
                            w.err = error.Timeout;
                            return error.WriteFailed;
                        }
                    }
                    continue;
                },
                else => |e| {
                    w.err = mapSendErrno(e);
                    return error.WriteFailed;
                },
            }
        }
    }

    fn sendmsgNonblocking(fd: posix.fd_t, msg: *const posix.msghdr_const, flags: u32) Io.UnexpectedError!isize {
        const current = posix.system.fcntl(fd, posix.F.GETFL, @as(usize, 0));
        const current_flags: usize = switch (posix.errno(current)) {
            .SUCCESS => @intCast(current),
            else => |err| return posix.unexpectedErrno(err),
        };
        const nonblock_bit: usize = 1 << @bitOffsetOf(posix.O, "NONBLOCK");
        const already_nonblock = (current_flags & nonblock_bit) != 0;
        if (!already_nonblock) {
            switch (posix.errno(posix.system.fcntl(fd, posix.F.SETFL, current_flags | nonblock_bit))) {
                .SUCCESS => {},
                else => |err| return posix.unexpectedErrno(err),
            }
        }
        defer if (!already_nonblock) {
            _ = posix.system.fcntl(fd, posix.F.SETFL, current_flags);
        };
        return @bitCast(posix.system.sendmsg(fd, msg, flags));
    }

    fn mapSendErrno(e: posix.E) Error {
        return switch (e) {
            .ALREADY => error.FastOpenAlreadyInProgress,
            .CONNRESET => error.ConnectionResetByPeer,
            .NOBUFS, .NOMEM => error.SystemResources,
            .PIPE, .NOTCONN => error.SocketUnconnected,
            .AFNOSUPPORT => error.AddressFamilyUnsupported,
            .HOSTUNREACH => error.HostUnreachable,
            .NETUNREACH => error.NetworkUnreachable,
            .TIMEDOUT => error.ConnectionTimedOut,
            .NETDOWN => error.NetworkDown,
            else => |err| posix.unexpectedErrno(err),
        };
    }
};

// ---------------------------------------------------------------------------
// Tests (T10: deadline read/write, EOF, shutdown wakeup, chunked writes)
// ---------------------------------------------------------------------------

const testing = std.testing;

fn loopbackPair(io: Io) !struct { server: net.Server, client: net.Stream, peer: net.Stream } {
    const addr: net.IpAddress = try .parseIp4("127.0.0.1", 0);
    var server = try addr.listen(io, .{});
    errdefer server.deinit(io);
    const client = try server.socket.address.connect(io, .{ .mode = .stream, .protocol = .tcp });
    errdefer client.close(io);
    const peer = try server.accept(io);
    return .{ .server = server, .client = client, .peer = peer };
}

fn deadlineFromNowMs(io: Io, ms: i64) Io.Timeout {
    return .{ .deadline = .fromNow(io, .{ .raw = .fromMilliseconds(ms), .clock = .awake }) };
}

test "T10.1 DeadlineReader times out when peer sends nothing" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var pair = try loopbackPair(io);
    defer pair.server.deinit(io);
    defer pair.client.close(io);
    defer pair.peer.close(io);

    var rbuf: [128]u8 = undefined;
    var dr = DeadlineReader.init(pair.peer, io, &rbuf);
    dr.setDeadline(deadlineFromNowMs(io, 50));

    var out: [16]u8 = undefined;
    const start = Io.Clock.Timestamp.now(io, .awake);
    try testing.expectError(error.ReadFailed, dr.interface.readSliceAll(&out));
    const elapsed_ms = start.untilNow(io).raw.toMilliseconds();

    try testing.expectEqual(@as(?DeadlineReader.Error, error.Timeout), dr.err);
    try testing.expect(elapsed_ms >= 35 and elapsed_ms < 500);
}

test "T10.2 DeadlineReader returns EndOfStream on clean peer close" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const addr: net.IpAddress = try .parseIp4("127.0.0.1", 0);
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    const client = try server.socket.address.connect(io, .{ .mode = .stream, .protocol = .tcp });
    const peer = try server.accept(io);
    defer peer.close(io);

    client.close(io);

    var rbuf: [128]u8 = undefined;
    var dr = DeadlineReader.init(peer, io, &rbuf);
    dr.setDeadline(deadlineFromNowMs(io, 2000));

    var out: [16]u8 = undefined;
    try testing.expectError(error.EndOfStream, dr.interface.readSliceAll(&out));
    try testing.expectEqual(@as(?DeadlineReader.Error, null), dr.err);
}

test "T10.3 DeadlineReader wakes immediately on ShutdownSignal before long deadline" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var pair = try loopbackPair(io);
    defer pair.server.deinit(io);
    defer pair.client.close(io);
    defer pair.peer.close(io);

    var signal = try ShutdownSignal.init();
    defer signal.deinit();

    const TriggerCtx = struct {
        sig: *ShutdownSignal,
        io: Io,
        fn run(ctx: @This()) void {
            ctx.io.sleep(.fromMilliseconds(30), .awake) catch {};
            ctx.sig.trigger();
        }
    };
    const trigger_thread = try std.Thread.spawn(.{}, TriggerCtx.run, .{TriggerCtx{ .sig = &signal, .io = io }});
    defer trigger_thread.join();

    var rbuf: [128]u8 = undefined;
    var dr = DeadlineReader.init(pair.peer, io, &rbuf);
    dr.setDeadline(deadlineFromNowMs(io, 5000));
    dr.setShutdownFd(signal.readFd());

    var out: [16]u8 = undefined;
    const start = Io.Clock.Timestamp.now(io, .awake);
    try testing.expectError(error.ReadFailed, dr.interface.readSliceAll(&out));
    const elapsed_ms = start.untilNow(io).raw.toMilliseconds();

    try testing.expectEqual(@as(?DeadlineReader.Error, error.Shutdown), dr.err);
    try testing.expect(signal.isTriggered());
    try testing.expect(elapsed_ms < 200);
}

test "T10.4 DeadlineWriter writes payload larger than max_chunk_bytes accurately" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var pair = try loopbackPair(io);
    defer pair.server.deinit(io);
    defer pair.client.close(io);
    defer pair.peer.close(io);

    const payload_len: usize = 128 * 1024;
    const expected = try testing.allocator.alloc(u8, payload_len);
    defer testing.allocator.free(expected);
    for (expected, 0..) |*b, i| b.* = @intCast((i * 31 + 17) & 0xff);

    const received = try testing.allocator.alloc(u8, payload_len);
    defer testing.allocator.free(received);

    const ReaderCtx = struct {
        stream: net.Stream,
        io: Io,
        dst: []u8,
        err: ?anyerror = null,

        fn run(ctx: *@This()) void {
            var buf: [4096]u8 = undefined;
            var dr = DeadlineReader.init(ctx.stream, ctx.io, &buf);
            dr.setDeadline(deadlineFromNowMs(ctx.io, 5000));
            dr.interface.readSliceAll(ctx.dst) catch |err| {
                ctx.err = dr.err orelse err;
            };
        }
    };
    var reader_ctx: ReaderCtx = .{ .stream = pair.peer, .io = io, .dst = received };
    const reader_thread = try std.Thread.spawn(.{}, ReaderCtx.run, .{&reader_ctx});

    var wbuf: [40 * 1024]u8 = undefined;
    var dw = DeadlineWriter.init(pair.client, io, &wbuf);
    dw.setDeadline(deadlineFromNowMs(io, 5000));
    try dw.interface.writeAll(expected);
    try dw.interface.flush();

    reader_thread.join();
    try testing.expectEqual(@as(?anyerror, null), reader_ctx.err);
    try testing.expectEqualSlices(u8, expected, received);
}

test "T10.5 DeadlineWriter times out when send buffer stalls past deadline" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var pair = try loopbackPair(io);
    defer pair.server.deinit(io);
    defer pair.client.close(io);
    defer pair.peer.close(io);

    var chunk: [DeadlineWriter.max_chunk_bytes]u8 = undefined;
    @memset(&chunk, 0xA5);

    var wbuf: [1024]u8 = undefined;
    var dw = DeadlineWriter.init(pair.client, io, &wbuf);

    var timed_out = false;
    var i: usize = 0;
    while (i < 512) : (i += 1) {
        dw.setDeadline(deadlineFromNowMs(io, 40));
        dw.interface.writeAll(&chunk) catch |err| {
            try testing.expectEqual(error.WriteFailed, err);
            try testing.expectEqual(@as(?DeadlineWriter.Error, error.Timeout), dw.err);
            timed_out = true;
            break;
        };
    }
    try testing.expect(timed_out);
}

test "T10.6 DeadlineReader and DeadlineWriter round-trip a small message" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var pair = try loopbackPair(io);
    defer pair.server.deinit(io);
    defer pair.client.close(io);
    defer pair.peer.close(io);

    const msg = "hello, irid deadline io!";
    var wbuf: [64]u8 = undefined;
    var dw = DeadlineWriter.init(pair.client, io, &wbuf);
    dw.setDeadline(deadlineFromNowMs(io, 2000));
    try dw.interface.writeAll(msg);
    try dw.interface.flush();

    var rbuf: [64]u8 = undefined;
    var dr = DeadlineReader.init(pair.peer, io, &rbuf);
    dr.setDeadline(deadlineFromNowMs(io, 2000));
    var got: [msg.len]u8 = undefined;
    try dr.interface.readSliceAll(&got);
    try testing.expectEqualStrings(msg, &got);
}

test "T10.7 DeadlineWriter lazy timeout arms on first drain, not before" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var pair = try loopbackPair(io);
    defer pair.server.deinit(io);
    defer pair.client.close(io);
    defer pair.peer.close(io);

    var wbuf: [64]u8 = undefined;
    var dw = DeadlineWriter.init(pair.client, io, &wbuf);
    dw.armLazyTimeoutMs(60);

    // Sleep longer than the lazy timeout before writing anything.
    try io.sleep(.fromMilliseconds(100), .awake);

    // First write arms the deadline now and succeeds immediately.
    try dw.interface.writeAll("ok");
    try dw.interface.flush();
    try testing.expect(dw.lazy_timeout_ms == null);
    try testing.expect(dw.deadline != .none);

    var rbuf: [64]u8 = undefined;
    var dr = DeadlineReader.init(pair.peer, io, &rbuf);
    dr.setDeadline(deadlineFromNowMs(io, 2000));
    var got: [2]u8 = undefined;
    try dr.interface.readSliceAll(&got);
    try testing.expectEqualStrings("ok", &got);
}
