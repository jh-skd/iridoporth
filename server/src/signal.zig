//! Portable POSIX self-pipe signal watcher for graceful `SIGINT`/`SIGTERM` shutdown.
//! Async-signal-safety: the signal handler only writes a single byte to a
//! non-blocking pipe; the watcher thread invokes the shutdown callback.

const std = @import("std");
const posix = std.posix;

const invalid_fd: posix.fd_t = -1;
const byte_shutdown: u8 = 'S';
const byte_stop: u8 = 'Q';
const watcher_stack_size: usize = 256 * 1024;

var active_write_fd: std.atomic.Value(posix.fd_t) = .init(invalid_fd);

pub const Callback = *const fn (ctx: *anyopaque) void;

pub const SignalWatcher = struct {
    read_fd: posix.fd_t,
    write_fd: posix.fd_t,
    callback: Callback,
    ctx: *anyopaque,
    install_handlers: bool,
    prev_int: posix.Sigaction = undefined,
    prev_term: posix.Sigaction = undefined,
    prev_pipe: posix.Sigaction = undefined,
    thread: std.Thread = undefined,
    started: bool = false,

    /// Allocates the watcher on the heap so its address stays pinned for the
    /// background watcher thread's lifetime.
    pub fn start(
        allocator: std.mem.Allocator,
        callback: Callback,
        ctx: *anyopaque,
    ) !*SignalWatcher {
        return startWithOptions(allocator, callback, ctx, true);
    }

    fn startWithOptions(
        allocator: std.mem.Allocator,
        callback: Callback,
        ctx: *anyopaque,
        install_handlers: bool,
    ) !*SignalWatcher {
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

        const self = try allocator.create(SignalWatcher);
        errdefer allocator.destroy(self);

        self.* = .{
            .read_fd = fds[0],
            .write_fd = fds[1],
            .callback = callback,
            .ctx = ctx,
            .install_handlers = install_handlers,
        };

        if (install_handlers) {
            if (active_write_fd.cmpxchgStrong(invalid_fd, self.write_fd, .seq_cst, .seq_cst) != null) {
                return error.WatcherAlreadyActive;
            }
            errdefer active_write_fd.store(invalid_fd, .seq_cst);

            const ignore_act: posix.Sigaction = .{
                .handler = .{ .handler = posix.SIG.IGN },
                .mask = posix.sigemptyset(),
                .flags = 0,
            };
            posix.sigaction(.PIPE, &ignore_act, &self.prev_pipe);
            errdefer posix.sigaction(.PIPE, &self.prev_pipe, null);

            const handle_act: posix.Sigaction = .{
                .handler = .{ .handler = handleSignal },
                .mask = posix.sigemptyset(),
                .flags = 0,
            };
            posix.sigaction(.INT, &handle_act, &self.prev_int);
            errdefer posix.sigaction(.INT, &self.prev_int, null);

            posix.sigaction(.TERM, &handle_act, &self.prev_term);
            errdefer posix.sigaction(.TERM, &self.prev_term, null);

            self.thread = try std.Thread.spawn(.{ .stack_size = watcher_stack_size }, watchLoop, .{self});
            self.started = true;
            return self;
        }

        self.thread = try std.Thread.spawn(.{ .stack_size = watcher_stack_size }, watchLoop, .{self});
        self.started = true;
        return self;
    }

    /// Triggers the shutdown callback through the self-pipe (same path as SIGINT/SIGTERM).
    pub fn trigger(self: *const SignalWatcher) void {
        writeSignalByte(self.write_fd, byte_shutdown);
    }

    /// Restores signal handlers, stops and joins the watcher thread, and closes the pipe.
    pub fn deinit(self: *SignalWatcher, allocator: std.mem.Allocator) void {
        if (self.install_handlers) {
            posix.sigaction(.TERM, &self.prev_term, null);
            posix.sigaction(.INT, &self.prev_int, null);
            posix.sigaction(.PIPE, &self.prev_pipe, null);
            _ = active_write_fd.cmpxchgStrong(self.write_fd, invalid_fd, .seq_cst, .seq_cst);
        }

        if (self.started) {
            writeSignalByte(self.write_fd, byte_stop);
            self.thread.join();
            self.started = false;
        }

        closeFd(self.write_fd);
        closeFd(self.read_fd);
        allocator.destroy(self);
    }

    fn watchLoop(self: *SignalWatcher) void {
        var pfd = [1]posix.pollfd{.{
            .fd = self.read_fd,
            .events = posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR,
            .revents = 0,
        }};

        while (true) {
            pfd[0].revents = 0;
            const rc = posix.system.poll(&pfd, pfd.len, -1);
            switch (posix.errno(rc)) {
                .INTR => continue,
                .SUCCESS => {
                    if (rc == 0) continue;
                    var buf: [32]u8 = undefined;
                    var should_stop = false;
                    while (true) {
                        const n = posix.system.read(self.read_fd, &buf, buf.len);
                        switch (posix.errno(n)) {
                            .SUCCESS => {
                                if (n == 0) return;
                                const slice = buf[0..@intCast(n)];
                                for (slice) |b| {
                                    if (b == byte_shutdown) {
                                        self.callback(self.ctx);
                                    } else if (b == byte_stop) {
                                        should_stop = true;
                                    }
                                }
                            },
                            .INTR => continue,
                            .AGAIN => break,
                            else => return,
                        }
                    }
                    if (should_stop) return;
                    if ((pfd[0].revents & (posix.POLL.HUP | posix.POLL.ERR)) != 0 and
                        (pfd[0].revents & posix.POLL.IN) == 0)
                    {
                        return;
                    }
                },
                else => return,
            }
        }
    }
};

fn handleSignal(_: posix.SIG) callconv(.c) void {
    const fd = active_write_fd.load(.monotonic);
    if (fd != invalid_fd) {
        writeSignalByte(fd, byte_shutdown);
    }
}

fn writeSignalByte(fd: posix.fd_t, byte: u8) void {
    var b = [1]u8{byte};
    _ = posix.system.write(fd, &b, 1);
}

fn setCloexec(fd: posix.fd_t) !void {
    switch (posix.errno(posix.system.fcntl(fd, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC)))) {
        .SUCCESS => {},
        else => |err| return posix.unexpectedErrno(err),
    }
}

fn setNonblock(fd: posix.fd_t) !void {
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

test "SignalWatcher starts, shuts down cleanly without firing, and handles pipe trigger" {
    const testing = std.testing;

    const State = struct {
        count: std.atomic.Value(usize) = .init(0),
        fired: std.atomic.Value(bool) = .init(false),

        fn onShutdown(raw: *anyopaque) void {
            const s: *@This() = @ptrCast(@alignCast(raw));
            _ = s.count.fetchAdd(1, .seq_cst);
            s.fired.store(true, .seq_cst);
        }
    };

    // 1. Clean start/deinit without trigger must not invoke callback or hang.
    {
        var state: State = .{};
        const w = try SignalWatcher.startWithOptions(testing.allocator, State.onShutdown, &state, false);
        w.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 0), state.count.load(.seq_cst));
    }

    // 2. Pipe trigger invokes callback on watcher thread, then deinit joins cleanly.
    {
        var state: State = .{};
        const w = try SignalWatcher.startWithOptions(testing.allocator, State.onShutdown, &state, false);
        w.trigger();
        w.deinit(testing.allocator);
        try testing.expect(state.fired.load(.seq_cst));
        try testing.expectEqual(@as(usize, 1), state.count.load(.seq_cst));
    }
}
