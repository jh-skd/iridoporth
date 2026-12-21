//! HTTP request/response wrappers built on `compat/http_write.zig`.

const std = @import("std");
const header = @import("header.zig");
const path_mod = @import("path.zig");
const http_write = @import("compat/http_write.zig");
const io_deadline = @import("compat/io_deadline.zig");

pub const BodyError = error{
    BodyTooLarge,
    BodyAlreadyStarted,
    ExpectationFailed,
    ReadFailed,
    WriteFailed,
};

pub const StreamError = error{
    ContentLengthMismatch,
};

pub const ResponseError = error{
    HeadersAlreadySent,
};

pub const Request = struct {
    pub const BodyState = union(enum) {
        head_valid,
        reading: *std.Io.Reader,
    };

    method: std.http.Method,
    version: std.http.Version,
    /// Invalidated once `bodyReader`/`readBodyAlloc` is called (`undefined` under `runtime_safety`).
    target: []const u8,
    /// Invalidated once `bodyReader`/`readBodyAlloc` is called (`undefined` under `runtime_safety`).
    path: []const u8,
    /// Invalidated once `bodyReader`/`readBodyAlloc` is called (`undefined` under `runtime_safety`).
    query: ?[]const u8,
    /// Invalidated once `bodyReader`/`readBodyAlloc` is called (`undefined` under `runtime_safety`).
    params: path_mod.Params = .{},
    http_req: *std.http.Server.Request,
    max_body_bytes: usize,
    body_state: BodyState = .head_valid,

    pub fn init(http_req: *std.http.Server.Request, max_body_bytes: usize) Request {
        const split = path_mod.splitTarget(http_req.head.target);
        return .{
            .method = http_req.head.method,
            .version = http_req.head.version,
            .target = http_req.head.target,
            .path = split.path,
            .query = split.query,
            .http_req = http_req,
            .max_body_bytes = max_body_bytes,
        };
    }

    pub fn header(self: *const Request, name: []const u8) ?[]const u8 {
        std.debug.assert(self.body_state == .head_valid);
        var it = self.http_req.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }

    pub fn param(self: *const Request, name: []const u8) ?[]const u8 {
        std.debug.assert(self.body_state == .head_valid);
        return self.params.get(name);
    }

    pub fn expectStatus(self: *const Request) http_write.ExpectStatus {
        return http_write.handleExpectHeader(self.http_req);
    }

    /// Starts streaming the request body into `buf`.
    ///
    /// Rejects known `Content-Length > max_body_bytes` and unrecognized `Expect`
    /// values before sending `100 Continue`. For `Transfer-Encoding: chunked`,
    /// callers consuming this reader directly must enforce `max_body_bytes`
    /// themselves (or use `readBodyAlloc`, which enforces it).
    ///
    /// Invalidates `target`, `path`, `query`, `params`, and `header()` lookups.
    pub fn bodyReader(self: *Request, buf: []u8) BodyError!*std.Io.Reader {
        if (self.body_state != .head_valid) return error.BodyAlreadyStarted;

        if (self.http_req.head.content_length) |len| {
            if (len > self.max_body_bytes) return error.BodyTooLarge;
        }

        switch (self.expectStatus()) {
            .none => {},
            .invalid => return error.ExpectationFailed,
            .send_continue => {
                self.http_req.server.out.writeAll("HTTP/1.1 100 Continue\r\n\r\n") catch
                    return error.WriteFailed;
                self.http_req.server.out.flush() catch
                    return error.WriteFailed;
                self.http_req.head.expect = null;
            },
        }

        const r = self.http_req.readerExpectNone(buf);
        self.body_state = .{ .reading = r };
        if (std.debug.runtime_safety) {
            self.target = undefined;
            self.path = undefined;
            self.query = undefined;
            self.params = undefined;
        }
        return r;
    }

    /// Reads the entire request body into memory, enforcing `max_body_bytes`
    /// for both fixed-length and chunked bodies.
    pub fn readBodyAlloc(
        self: *Request,
        allocator: std.mem.Allocator,
    ) (BodyError || std.mem.Allocator.Error)![]u8 {
        var buf: [2048]u8 = undefined;
        const r = try self.bodyReader(&buf);

        var aw: std.Io.Writer.Allocating = .init(allocator);
        errdefer aw.deinit();

        var total: usize = 0;
        while (true) {
            const limit: std.Io.Limit = if (self.max_body_bytes == std.math.maxInt(usize))
                .unlimited
            else
                .limited((self.max_body_bytes + 1) - total);

            const n = r.stream(&aw.writer, limit) catch |err| switch (err) {
                error.EndOfStream => break,
                error.ReadFailed => return error.ReadFailed,
                error.WriteFailed => return error.OutOfMemory,
            };
            total = std.math.add(usize, total, n) catch return error.BodyTooLarge;
            if (total > self.max_body_bytes) return error.BodyTooLarge;
            if (n == 0) break;
        }

        return aw.toOwnedSlice();
    }

    /// Ensures any unconsumed body bytes up to `max_drain_bytes` are discarded
    /// and returns `true` only when the connection is safe to keep alive.
    pub fn finishKeepAlive(self: *Request, max_drain_bytes: usize) bool {
        const existing: ?*std.Io.Reader = switch (self.body_state) {
            .head_valid => null,
            .reading => |r| r,
        };
        return http_write.drainBodyBounded(self.http_req, existing, max_drain_bytes);
    }
};

pub const Response = struct {
    out: *std.Io.Writer,
    version: std.http.Version,
    is_head: bool,
    status_code: std.http.Status = .ok,
    headers: header.HeaderList = .{},
    headers_sent: bool = false,
    bytes_written: u64 = 0,
    keep_alive: bool = true,
    /// Optional read-only shutdown view checked immediately before emitting
    /// response headers so in-flight responses emit `connection: close` (or
    /// drop HTTP/1.0 `connection: keep-alive`) when shutdown begins mid-handler.
    shutdown_signal: ?*const io_deadline.ShutdownSignal = null,

    pub fn init(
        out: *std.Io.Writer,
        version: std.http.Version,
        method: std.http.Method,
        keep_alive: bool,
    ) Response {
        return .{
            .out = out,
            .version = version,
            .is_head = (method == .HEAD),
            .keep_alive = keep_alive,
        };
    }

    pub fn status(self: *Response, code: std.http.Status) *Response {
        self.status_code = code;
        return self;
    }

    pub fn setHeader(self: *Response, name: []const u8, value: []const u8) (header.HeaderError || ResponseError)!*Response {
        if (self.headers_sent) return error.HeadersAlreadySent;
        try self.headers.set(name, value);
        return self;
    }

    pub fn appendHeader(self: *Response, name: []const u8, value: []const u8) (header.HeaderError || ResponseError)!*Response {
        if (self.headers_sent) return error.HeadersAlreadySent;
        try self.headers.append(name, value);
        return self;
    }

    /// Clears draft headers and resets status to `200 OK` before headers are sent.
    pub fn resetDraft(self: *Response) void {
        std.debug.assert(!self.headers_sent);
        self.headers.clear();
        self.status_code = .ok;
    }

    pub fn text(self: *Response, body: []const u8) anyerror!void {
        if (self.headers.get("content-type") == null) {
            try self.headers.set("content-type", "text/plain; charset=utf-8");
        }
        return self.sendBytes(body);
    }

    pub fn bytes(self: *Response, content_type: []const u8, body: []const u8) anyerror!void {
        if (content_type.len > 0) {
            try self.headers.set("content-type", content_type);
        }
        return self.sendBytes(body);
    }

    pub fn json(self: *Response, value: anytype, allocator: std.mem.Allocator) anyerror!void {
        var aw: std.Io.Writer.Allocating = .init(allocator);
        defer aw.deinit();
        try aw.writer.print("{f}", .{std.json.fmt(value, .{})});
        try self.headers.set("content-type", "application/json; charset=utf-8");
        return self.sendBytes(aw.written());
    }

    pub fn empty(self: *Response, code: std.http.Status) anyerror!void {
        self.status_code = code;
        const framing: http_write.Framing = if (http_write.omitsContentLengthAndBody(code))
            .none
        else
            .{ .content_length = 0 };
        try self.sendHead(framing);
        try self.flushOut();
    }

    pub fn sendStream(
        self: *Response,
        content_type: []const u8,
        content_length: ?u64,
        src: *std.Io.Reader,
    ) anyerror!void {
        if (content_type.len > 0) {
            if (self.headers_sent) return error.HeadersAlreadySent;
            try self.headers.set("content-type", content_type);
        }
        if (http_write.omitsContentLengthAndBody(self.status_code)) {
            try self.sendHead(.none);
            try self.flushOut();
            return;
        }

        if (content_length) |expected_len| {
            try self.sendHead(.{ .content_length = expected_len });
            if (self.is_head) {
                try self.flushOut();
                return;
            }

            var buf: [4096]u8 = undefined;
            var written: u64 = 0;
            while (true) {
                const n = src.readSliceShort(&buf) catch |err| {
                    self.keep_alive = false;
                    return err;
                };
                if (n == 0) break;

                if (written >= expected_len or n > expected_len - written) {
                    self.keep_alive = false;
                    return error.ContentLengthMismatch;
                }

                self.out.writeAll(buf[0..n]) catch |err| {
                    self.keep_alive = false;
                    return err;
                };
                written += n;
                self.bytes_written += n;
            }
            if (written != expected_len) {
                self.keep_alive = false;
                return error.ContentLengthMismatch;
            }
            try self.flushOut();
            return;
        }

        try self.sendHead(.chunked);
        if (self.is_head) {
            // RFC 9110 §9.3.2: HEAD responses omit body and chunked terminator.
            try self.flushOut();
            return;
        }

        var buf: [4096]u8 = undefined;
        while (true) {
            const n = src.readSliceShort(&buf) catch |err| {
                self.keep_alive = false;
                return err;
            };
            if (n == 0) break;

            http_write.writeChunk(self.out, buf[0..n]) catch |err| {
                self.keep_alive = false;
                return err;
            };
            self.bytes_written += n;
        }
        http_write.finishChunked(self.out) catch |err| {
            self.keep_alive = false;
            return err;
        };
        try self.flushOut();
    }

    fn sendBytes(self: *Response, body: []const u8) (header.HeaderError || ResponseError || std.Io.Writer.Error)!void {
        if (http_write.omitsContentLengthAndBody(self.status_code)) {
            try self.sendHead(.none);
            try self.flushOut();
            return;
        }

        try self.sendHead(.{ .content_length = body.len });
        if (!self.is_head and body.len > 0) {
            self.out.writeAll(body) catch |err| {
                self.keep_alive = false;
                return err;
            };
            self.bytes_written += body.len;
        }
        try self.flushOut();
    }

    fn sendHead(
        self: *Response,
        framing: http_write.Framing,
    ) (header.HeaderError || ResponseError || std.Io.Writer.Error)!void {
        if (self.headers_sent) return error.HeadersAlreadySent;
        if (self.shutdown_signal) |sig| {
            if (sig.isTriggered()) self.keep_alive = false;
        }
        http_write.writeHead(self.out, .{
            .version = self.version,
            .status = self.status_code,
            .keep_alive = self.keep_alive,
            .headers = self.headers.slice(),
            .framing = framing,
        }) catch |err| switch (err) {
            error.InvalidHeaderName, error.InvalidHeaderValue, error.TooManyHeaders => return err,
            error.WriteFailed => {
                self.headers_sent = true;
                self.keep_alive = false;
                return err;
            },
        };
        self.headers_sent = true;
    }

    fn flushOut(self: *Response) std.Io.Writer.Error!void {
        self.out.flush() catch |err| {
            self.keep_alive = false;
            return err;
        };
    }
};

test "T4: Expect 100-continue case-insensitive lazy sending and unknown rejection" {
    const testing = std.testing;

    // 1. Mixed-case Expect: 100-CONTINUE must NOT be emitted on rejection (404/413).
    {
        const raw = "POST /upload HTTP/1.1\r\nHost: x\r\nExpect: 100-CONTINUE\r\nContent-Length: 5\r\n\r\nhello";
        var in_r = std.Io.Reader.fixed(raw);
        var out_buf: [512]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var server: std.http.Server = .init(&in_r, &out_w);
        var http_req = try server.receiveHead();

        var req = Request.init(&http_req, 16);
        try testing.expectEqual(http_write.ExpectStatus.send_continue, req.expectStatus());

        var res = Response.init(&out_w, req.version, req.method, http_req.head.keep_alive);
        _ = res.status(.not_found);
        try res.text("nope");

        const written = out_w.buffered();
        try testing.expect(std.mem.find(u8, written, "100 Continue") == null);
        try testing.expect(std.mem.startsWith(u8, written, "HTTP/1.1 404 Not Found\r\n"));
        try testing.expect(!req.finishKeepAlive(16));
    }

    // 2. Mixed-case Expect: 100-CONTINUE IS sent when bodyReader is called.
    {
        const raw = "POST /upload HTTP/1.1\r\nHost: x\r\nExpect: 100-CONTINUE\r\nContent-Length: 5\r\n\r\nhello";
        var in_r = std.Io.Reader.fixed(raw);
        var out_buf: [512]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var server: std.http.Server = .init(&in_r, &out_w);
        var http_req = try server.receiveHead();

        var req = Request.init(&http_req, 16);
        const body = try req.readBodyAlloc(testing.allocator);
        defer testing.allocator.free(body);

        try testing.expectEqualStrings("hello", body);
        try testing.expect(http_req.head.expect == null);
        try testing.expectEqualStrings("HTTP/1.1 100 Continue\r\n\r\n", out_w.buffered());
    }

    // 3. Unknown Expect value returns error.ExpectationFailed without emitting 100 Continue.
    {
        const raw = "POST /upload HTTP/1.1\r\nHost: x\r\nExpect: foo\r\nContent-Length: 5\r\n\r\nhello";
        var in_r = std.Io.Reader.fixed(raw);
        var out_buf: [512]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var server: std.http.Server = .init(&in_r, &out_w);
        var http_req = try server.receiveHead();

        var req = Request.init(&http_req, 16);
        try testing.expectEqual(http_write.ExpectStatus.invalid, req.expectStatus());
        var buf: [64]u8 = undefined;
        try testing.expectError(error.ExpectationFailed, req.bodyReader(&buf));
        try testing.expectEqual(@as(usize, 0), out_w.buffered().len);

        var res = Response.init(&out_w, req.version, req.method, false);
        _ = res.status(.expectation_failed);
        try res.text("bad expect");
        const written = out_w.buffered();
        try testing.expect(std.mem.startsWith(u8, written, "HTTP/1.1 417 Expectation Failed\r\n"));
        try testing.expect(std.mem.find(u8, written, "connection: close\r\n") != null);
    }
}

test "T4: 204/304 omit content-length and body while preserving keep-alive" {
    const testing = std.testing;

    inline for ([_]std.http.Status{ .no_content, .not_modified }) |code| {
        var out_buf: [256]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var res = Response.init(&out_w, .@"HTTP/1.1", .GET, true);
        _ = try res.setHeader("Content-Length", "99");
        _ = try res.setHeader("Transfer-Encoding", "chunked");
        _ = try res.setHeader("ETag", "\"v1\"");
        try res.empty(code);

        const written = out_w.buffered();
        try testing.expect(std.mem.find(u8, written, "content-length") == null);
        try testing.expect(std.mem.find(u8, written, "Content-Length") == null);
        try testing.expect(std.mem.find(u8, written, "transfer-encoding") == null);
        try testing.expect(std.mem.find(u8, written, "Transfer-Encoding") == null);
        try testing.expect(std.mem.find(u8, written, "connection: close") == null);
        try testing.expect(std.mem.find(u8, written, "ETag: \"v1\"\r\n") != null);
        try testing.expect(std.mem.endsWith(u8, written, "\r\n\r\n"));
        try testing.expect(res.keep_alive);
        try testing.expectEqual(@as(u64, 0), res.bytes_written);
    }
}

test "T4: HEAD responses keep fixed content-length, omit body, and do not panic" {
    const testing = std.testing;

    // bytes()
    {
        var out_buf: [256]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var res = Response.init(&out_w, .@"HTTP/1.1", .HEAD, true);
        try res.bytes("text/plain", "hello");
        const written = out_w.buffered();
        try testing.expect(std.mem.find(u8, written, "content-length: 5\r\n") != null);
        try testing.expect(std.mem.endsWith(u8, written, "\r\n\r\n"));
        try testing.expectEqual(@as(u64, 0), res.bytes_written);
    }

    // sendStream() with known content_length
    {
        var src = std.Io.Reader.fixed("unused");
        var out_buf: [256]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var res = Response.init(&out_w, .@"HTTP/1.1", .HEAD, true);
        try res.sendStream("application/octet-stream", 1234, &src);
        const written = out_w.buffered();
        try testing.expect(std.mem.find(u8, written, "content-length: 1234\r\n") != null);
        try testing.expect(std.mem.endsWith(u8, written, "\r\n\r\n"));
        try testing.expectEqual(@as(u64, 0), res.bytes_written);
    }

    // sendStream() chunked (content_length == null) omits body AND terminator
    {
        var src = std.Io.Reader.fixed("chunk-data");
        var out_buf: [256]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var res = Response.init(&out_w, .@"HTTP/1.1", .HEAD, true);
        try res.sendStream("text/plain", null, &src);
        const written = out_w.buffered();
        try testing.expect(std.mem.find(u8, written, "transfer-encoding: chunked\r\n") != null);
        try testing.expect(std.mem.find(u8, written, "0\r\n\r\n") == null);
        try testing.expect(std.mem.endsWith(u8, written, "\r\n\r\n"));
        try testing.expectEqual(@as(u64, 0), res.bytes_written);
    }
}

test "T4: writeHead rejects injected headers in all modes and leaves headers_sent false" {
    const testing = std.testing;

    const bad_raw = [_]std.http.Header{
        .{ .name = "X-Bad", .value = "a\rb" },
    };
    var out_buf: [256]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    try testing.expectError(error.InvalidHeaderValue, http_write.writeHead(&out_w, .{
        .version = .@"HTTP/1.1",
        .status = .ok,
        .keep_alive = true,
        .headers = &bad_raw,
        .framing = .{ .content_length = 0 },
    }));
    try testing.expectEqual(@as(usize, 0), out_w.buffered().len);

    // Bypass HeaderList validation to confirm Response.sendHead keeps headers_sent == false.
    var res = Response.init(&out_w, .@"HTTP/1.1", .GET, true);
    res.headers.items[0] = .{ .name = "X-Bad", .value = "a\nb" };
    res.headers.len = 1;
    try testing.expectError(error.InvalidHeaderValue, res.text("ok"));
    try testing.expect(!res.headers_sent);
    try testing.expectEqual(@as(usize, 0), out_w.buffered().len);

    // Recovery can resetDraft and emit a clean 500 response.
    res.resetDraft();
    _ = res.status(.internal_server_error);
    try res.text("recovered");
    try testing.expect(res.headers_sent);
    try testing.expect(std.mem.startsWith(u8, out_w.buffered(), "HTTP/1.1 500 Internal Server Error\r\n"));
}

test "T5: body size limits, bounded draining, head invalidation, and keep-alive reuse" {
    const testing = std.testing;

    // 1. Content-Length > max_body_bytes returns BodyTooLarge without sending 100 Continue.
    {
        const raw = "POST /big HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: 10\r\n\r\n0123456789";
        var in_r = std.Io.Reader.fixed(raw);
        var out_buf: [256]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var server: std.http.Server = .init(&in_r, &out_w);
        var http_req = try server.receiveHead();

        var req = Request.init(&http_req, 5);
        var buf: [64]u8 = undefined;
        try testing.expectError(error.BodyTooLarge, req.bodyReader(&buf));
        try testing.expectEqual(@as(usize, 0), out_w.buffered().len);
        try testing.expect(req.body_state == .head_valid);
    }

    // 2. Chunked body exceeding max_body_bytes returns BodyTooLarge in readBodyAlloc.
    {
        const raw = "POST /chunked HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nabcd\r\n4\r\nefgh\r\n0\r\n\r\n";
        var in_r = std.Io.Reader.fixed(raw);
        var out_buf: [256]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var server: std.http.Server = .init(&in_r, &out_w);
        var http_req = try server.receiveHead();

        var req = Request.init(&http_req, 6);
        try testing.expectError(error.BodyTooLarge, req.readBodyAlloc(testing.allocator));
        try testing.expect(req.body_state == .reading);
    }

    // 3. Unconsumed body <= limit drains cleanly to .ready; next keep-alive request parses.
    {
        const raw = "POST /a HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\nhello" ++
            "GET /b HTTP/1.1\r\nHost: x\r\n\r\n";
        var in_r = std.Io.Reader.fixed(raw);
        var out_buf: [256]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var server: std.http.Server = .init(&in_r, &out_w);

        var http_req1 = try server.receiveHead();
        var req1 = Request.init(&http_req1, 16);
        try testing.expect(req1.finishKeepAlive(5));
        try testing.expectEqual(std.http.Reader.State.ready, server.reader.state);

        var http_req2 = try server.receiveHead();
        var req2 = Request.init(&http_req2, 16);
        try testing.expectEqualStrings("/b", req2.path);
        try testing.expect(req2.finishKeepAlive(5));
    }

    // 4. Unconsumed body > limit refuses drain.
    {
        const raw = "POST /a HTTP/1.1\r\nHost: x\r\nContent-Length: 6\r\n\r\n123456";
        var in_r = std.Io.Reader.fixed(raw);
        var out_buf: [256]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var server: std.http.Server = .init(&in_r, &out_w);
        var http_req = try server.receiveHead();
        var req = Request.init(&http_req, 16);
        try testing.expect(!req.finishKeepAlive(5));
        try testing.expect(server.reader.state != .ready);
    }

    // 5. Half-read body exceeding remaining limit returns false.
    {
        const raw = "POST /a HTTP/1.1\r\nHost: x\r\nContent-Length: 8\r\n\r\n12345678";
        var in_r = std.Io.Reader.fixed(raw);
        var out_buf: [256]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var server: std.http.Server = .init(&in_r, &out_w);
        var http_req = try server.receiveHead();
        var req = Request.init(&http_req, 16);
        var buf: [2]u8 = undefined;
        const r = try req.bodyReader(&buf);
        try testing.expect(req.body_state == .reading);

        var tmp: [2]u8 = undefined;
        try r.readSliceAll(&tmp);
        try testing.expectEqualStrings("12", &tmp);
        try testing.expect(!req.finishKeepAlive(5));
    }

    // 6. Half-read body within remaining limit drains to .ready; next request parses.
    {
        const raw = "POST /a HTTP/1.1\r\nHost: x\r\nContent-Length: 8\r\n\r\n12345678" ++
            "GET /c HTTP/1.1\r\nHost: x\r\n\r\n";
        var in_r = std.Io.Reader.fixed(raw);
        var out_buf: [256]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var server: std.http.Server = .init(&in_r, &out_w);

        var http_req1 = try server.receiveHead();
        var req1 = Request.init(&http_req1, 16);
        var buf: [4]u8 = undefined;
        const r = try req1.bodyReader(&buf);
        var tmp: [3]u8 = undefined;
        try r.readSliceAll(&tmp);
        try testing.expectEqualStrings("123", &tmp);
        try testing.expect(req1.finishKeepAlive(5));
        try testing.expectEqual(std.http.Reader.State.ready, server.reader.state);

        var http_req2 = try server.receiveHead();
        const req2 = Request.init(&http_req2, 16);
        try testing.expectEqualStrings("/c", req2.path);
    }

    // 7. Unconsumed body with Expect: 100-continue refuses drain and never sends 100 Continue.
    {
        const raw = "POST /a HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: 3\r\n\r\nabc";
        var in_r = std.Io.Reader.fixed(raw);
        var out_buf: [256]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var server: std.http.Server = .init(&in_r, &out_w);
        var http_req = try server.receiveHead();
        var req = Request.init(&http_req, 16);
        try testing.expect(!req.finishKeepAlive(16));
        try testing.expectEqual(@as(usize, 0), out_w.buffered().len);
    }

    // 8. Half-read chunked body drains cleanly within limit and reuses keep-alive.
    {
        const raw = "POST /c1 HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n" ++
            "GET /c2 HTTP/1.1\r\nHost: x\r\n\r\n";
        var in_r = std.Io.Reader.fixed(raw);
        var out_buf: [256]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var server: std.http.Server = .init(&in_r, &out_w);

        var http_req1 = try server.receiveHead();
        var req1 = Request.init(&http_req1, 16);
        var buf: [4]u8 = undefined;
        const r = try req1.bodyReader(&buf);
        var tmp: [3]u8 = undefined;
        try r.readSliceAll(&tmp);
        try testing.expectEqualStrings("abc", &tmp);
        try testing.expect(req1.finishKeepAlive(2));
        try testing.expectEqual(std.http.Reader.State.ready, server.reader.state);

        var http_req2 = try server.receiveHead();
        const req2 = Request.init(&http_req2, 16);
        try testing.expectEqualStrings("/c2", req2.path);
    }
}

test "T4: json and sendStream (fixed, chunked, mismatch)" {
    const testing = std.testing;

    // json()
    {
        var out_buf: [256]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var res = Response.init(&out_w, .@"HTTP/1.1", .GET, true);
        try res.json(.{ .ok = true, .n = 42 }, testing.allocator);
        const written = out_w.buffered();
        try testing.expect(std.mem.find(u8, written, "content-type: application/json; charset=utf-8\r\n") != null);
        try testing.expect(std.mem.endsWith(u8, written, "{\"ok\":true,\"n\":42}"));
    }

    // sendStream() fixed-length exact match
    {
        var src = std.Io.Reader.fixed("stream!");
        var out_buf: [256]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var res = Response.init(&out_w, .@"HTTP/1.1", .GET, true);
        try res.sendStream("text/plain", 7, &src);
        try testing.expect(res.keep_alive);
        try testing.expectEqual(@as(u64, 7), res.bytes_written);
        try testing.expect(std.mem.endsWith(u8, out_w.buffered(), "\r\n\r\nstream!"));
    }

    // sendStream() fixed-length short stream marks keep_alive = false
    {
        var src = std.Io.Reader.fixed("short");
        var out_buf: [256]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var res = Response.init(&out_w, .@"HTTP/1.1", .GET, true);
        try testing.expectError(error.ContentLengthMismatch, res.sendStream("text/plain", 10, &src));
        try testing.expect(!res.keep_alive);
    }

    // sendStream() chunked framing
    {
        var src = std.Io.Reader.fixed("hello");
        var out_buf: [256]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var res = Response.init(&out_w, .@"HTTP/1.1", .GET, true);
        try res.sendStream("text/plain", null, &src);
        try testing.expect(res.keep_alive);
        try testing.expectEqual(@as(u64, 5), res.bytes_written);
        try testing.expect(std.mem.endsWith(u8, out_w.buffered(), "\r\n\r\n5\r\nhello\r\n0\r\n\r\n"));
    }
}

test "Response appendHeader, HeadersAlreadySent guard, and shutdown_signal connection close" {
    const testing = std.testing;

    // appendHeader emits multiple values and post-send mutations return HeadersAlreadySent.
    {
        var out_buf: [512]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var res = Response.init(&out_w, .@"HTTP/1.1", .GET, true);
        _ = try res.appendHeader("Link", "<a>; rel=preload");
        _ = try res.appendHeader("Link", "<b>; rel=preload");
        try res.text("hi");

        const written = out_w.buffered();
        try testing.expect(std.mem.find(u8, written, "Link: <a>; rel=preload\r\n") != null);
        try testing.expect(std.mem.find(u8, written, "Link: <b>; rel=preload\r\n") != null);

        try testing.expectError(error.HeadersAlreadySent, res.setHeader("X-Late", "1"));
        try testing.expectError(error.HeadersAlreadySent, res.appendHeader("X-Late", "2"));
        try testing.expectError(error.HeadersAlreadySent, res.text("dup"));
    }

    // shutdown_signal triggered before sendHead forces connection: close.
    {
        var sig = try io_deadline.ShutdownSignal.init();
        defer sig.deinit();
        sig.trigger();

        var out_buf: [256]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var res = Response.init(&out_w, .@"HTTP/1.1", .GET, true);
        res.shutdown_signal = &sig;
        try res.text("bye");

        try testing.expect(!res.keep_alive);
        try testing.expect(std.mem.find(u8, out_w.buffered(), "connection: close\r\n") != null);
    }

    // HTTP/1.0 drops connection: keep-alive when shutdown_signal is triggered.
    {
        var sig = try io_deadline.ShutdownSignal.init();
        defer sig.deinit();
        sig.trigger();

        var out_buf: [256]u8 = undefined;
        var out_w = std.Io.Writer.fixed(&out_buf);
        var res = Response.init(&out_w, .@"HTTP/1.0", .GET, true);
        res.shutdown_signal = &sig;
        try res.text("bye");

        try testing.expect(!res.keep_alive);
        try testing.expect(std.mem.find(u8, out_w.buffered(), "connection: keep-alive\r\n") == null);
    }
}
