//! Network-free in-process HTTP test driver for compiled routers.

const std = @import("std");
const header_mod = @import("header.zig");
const http_io = @import("http_io.zig");
const Router = @import("Router.zig");

pub const RequestOptions = struct {
    method: std.http.Method = .GET,
    target: []const u8 = "/",
    version: std.http.Version = .@"HTTP/1.1",
    headers: []const std.http.Header = &.{},
    body: []const u8 = "",
    max_body_bytes: usize = 1024 * 1024,
    max_drain_bytes: usize = 16 * 1024,
    keep_alive: bool = true,
};

pub const TestResponse = struct {
    allocator: std.mem.Allocator,
    status: std.http.Status,
    /// Parsed from `raw` response bytes; slices borrow directly from `raw`.
    headers: header_mod.HeaderList,
    /// Slice into `raw` containing the response body bytes after `\r\n\r\n`.
    body: []u8,
    /// Owned full raw HTTP response bytes emitted by the router.
    raw: []u8,
    bytes_written: u64,
    keep_alive: bool,

    pub fn deinit(self: *TestResponse) void {
        self.allocator.free(self.raw);
        self.* = undefined;
    }

    pub fn header(self: *const TestResponse, name: []const u8) ?[]const u8 {
        return self.headers.get(name);
    }
};

/// Executes a single HTTP/1.x request against `router` entirely in memory
/// using `std.Io.Reader.fixed` and `std.Io.Writer.Allocating` (zero sockets).
pub fn perform(
    allocator: std.mem.Allocator,
    router: *const Router.CompiledRouter,
    opts: RequestOptions,
) !TestResponse {
    var req_aw: std.Io.Writer.Allocating = .init(allocator);
    defer req_aw.deinit();

    try req_aw.writer.print("{s} {s} {s}\r\n", .{
        @tagName(opts.method),
        opts.target,
        @tagName(opts.version),
    });

    var has_host = false;
    var has_content_length = false;
    var has_transfer_encoding = false;
    var has_connection = false;
    for (opts.headers) |h| {
        try header_mod.HeaderList.validateName(h.name);
        try header_mod.HeaderList.validateValue(h.value);
        if (std.ascii.eqlIgnoreCase(h.name, "host")) has_host = true;
        if (std.ascii.eqlIgnoreCase(h.name, "content-length")) has_content_length = true;
        if (std.ascii.eqlIgnoreCase(h.name, "transfer-encoding")) has_transfer_encoding = true;
        if (std.ascii.eqlIgnoreCase(h.name, "connection")) has_connection = true;
        try req_aw.writer.print("{s}: {s}\r\n", .{ h.name, h.value });
    }
    if (!has_host) {
        try req_aw.writer.writeAll("Host: localhost\r\n");
    }
    if (opts.body.len > 0 and !has_content_length and !has_transfer_encoding) {
        try req_aw.writer.print("Content-Length: {d}\r\n", .{opts.body.len});
    }
    if (!has_connection) {
        switch (opts.version) {
            .@"HTTP/1.1" => if (!opts.keep_alive) try req_aw.writer.writeAll("Connection: close\r\n"),
            .@"HTTP/1.0" => if (opts.keep_alive) try req_aw.writer.writeAll("Connection: keep-alive\r\n"),
        }
    }
    try req_aw.writer.writeAll("\r\n");
    if (opts.body.len > 0) {
        try req_aw.writer.writeAll(opts.body);
    }

    var in_r = std.Io.Reader.fixed(req_aw.written());
    var out_aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer out_aw.deinit();

    var http_server = std.http.Server.init(&in_r, &out_aw.writer);
    var http_req = try http_server.receiveHead();

    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();

    var req = http_io.Request.init(&http_req, opts.max_body_bytes);
    const initial_keep_alive = http_req.head.keep_alive and opts.keep_alive;
    var res = http_io.Response.init(&out_aw.writer, http_req.head.version, http_req.head.method, initial_keep_alive);

    if (req.expectStatus() == .invalid) {
        res.keep_alive = false;
        _ = res.status(.expectation_failed);
        try res.text("Expectation Failed\n");
    } else {
        router.serveRequest(&req, &res, arena.allocator());
        if (!res.headers_sent) {
            res.empty(res.status_code) catch {
                res.keep_alive = false;
            };
        }
    }

    const drained = req.finishKeepAlive(opts.max_drain_bytes);
    const final_keep_alive = res.keep_alive and drained and http_server.reader.state == .ready;

    const raw = try out_aw.toOwnedSlice();
    errdefer allocator.free(raw);

    const parsed = parseRawResponse(raw);

    return .{
        .allocator = allocator,
        .status = parsed.status,
        .headers = parsed.headers,
        .body = parsed.body,
        .raw = raw,
        .bytes_written = res.bytes_written,
        .keep_alive = final_keep_alive,
    };
}

const ParsedResponse = struct {
    status: std.http.Status,
    headers: header_mod.HeaderList,
    body: []u8,
};

fn parseRawResponse(raw: []u8) ParsedResponse {
    var cursor: usize = 0;
    while (std.mem.startsWith(u8, raw[cursor..], "HTTP/1.1 100 ")) {
        const sep = std.mem.find(u8, raw[cursor..], "\r\n\r\n") orelse break;
        cursor += sep + 4;
    }

    const head_end = std.mem.find(u8, raw[cursor..], "\r\n\r\n") orelse {
        return .{ .status = .ok, .headers = .{}, .body = raw[raw.len..] };
    };
    const head = raw[cursor .. cursor + head_end];
    const body = raw[cursor + head_end + 4 ..];

    var headers: header_mod.HeaderList = .{};
    var lines = std.mem.splitSequence(u8, head, "\r\n");

    const status_line = lines.next() orelse "";
    const status = parseStatusLine(status_line);

    while (lines.next()) |line| {
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        const name = line[0..colon];
        const value = std.mem.trimStart(u8, line[colon + 1 ..], " \t");
        headers.append(name, value) catch break;
    }

    return .{
        .status = status,
        .headers = headers,
        .body = body,
    };
}

fn parseStatusLine(line: []const u8) std.http.Status {
    const sp1 = std.mem.findScalar(u8, line, ' ') orelse return .ok;
    const rest = line[sp1 + 1 ..];
    const code_str = if (std.mem.findScalar(u8, rest, ' ')) |sp2| rest[0..sp2] else rest;
    const code = std.fmt.parseInt(u10, code_str, 10) catch return .ok;
    return @fromBackingInt(@intCast(code));
}

test "testing.perform round-trips GET/POST with headers, body, arena values, and keep-alive" {
    const testing = std.testing;
    const handler_mod = @import("handler.zig");

    var router = Router.Router.init(testing.allocator, .{});
    defer router.deinit();

    try router.get("/items/{id}", handler_mod.handler(struct {
        fn run(req: *http_io.Request, res: *http_io.Response, arena: std.mem.Allocator) !void {
            const id = req.param("id").?;
            const x = req.header("X-Trace") orelse "none";
            const hdr = try std.fmt.allocPrint(arena, "item-{s}", .{id});
            _ = try res.setHeader("X-Item", hdr);
            const body = try std.fmt.allocPrint(arena, "{s}:{s}", .{ id, x });
            try res.text(body);
        }
    }.run));

    try router.post("/echo", handler_mod.handler(struct {
        fn run(req: *http_io.Request, res: *http_io.Response, arena: std.mem.Allocator) !void {
            const body = try req.readBodyAlloc(arena);
            _ = res.status(.created);
            try res.bytes("application/octet-stream", body);
        }
    }.run));

    try router.post("/unread", handler_mod.handler(struct {
        fn run(_: *http_io.Request, res: *http_io.Response) !void {
            try res.text("ignored");
        }
    }.run));

    var compiled = try router.compile();
    defer compiled.deinit();

    // 1. GET with custom header and arena-allocated response header/body.
    {
        var resp = try perform(testing.allocator, &compiled, .{
            .method = .GET,
            .target = "/items/42?verbose=1",
            .headers = &.{.{ .name = "X-Trace", .value = "abc" }},
        });
        defer resp.deinit();

        try testing.expectEqual(std.http.Status.ok, resp.status);
        try testing.expectEqualStrings("item-42", resp.header("x-item").?);
        try testing.expectEqualStrings("42:abc", resp.body);
        try testing.expect(resp.keep_alive);
        try testing.expectEqual(@as(u64, 6), resp.bytes_written);
    }

    // 2. POST with body auto-sets Content-Length and echoes bytes cleanly.
    {
        var resp = try perform(testing.allocator, &compiled, .{
            .method = .POST,
            .target = "/echo",
            .body = "hello-testkit",
        });
        defer resp.deinit();

        try testing.expectEqual(std.http.Status.created, resp.status);
        try testing.expectEqualStrings("application/octet-stream", resp.header("content-type").?);
        try testing.expectEqualStrings("hello-testkit", resp.body);
        try testing.expect(resp.keep_alive);
        try testing.expectEqual(@as(u64, 13), resp.bytes_written);
    }

    // 3. Oversized unread POST body refuses keep-alive via finishKeepAlive.
    {
        var resp = try perform(testing.allocator, &compiled, .{
            .method = .POST,
            .target = "/unread",
            .body = "0123456789",
            .max_drain_bytes = 4,
        });
        defer resp.deinit();

        try testing.expectEqual(std.http.Status.ok, resp.status);
        try testing.expectEqualStrings("ignored", resp.body);
        try testing.expect(!resp.keep_alive);
    }

    // 4. keep_alive = false emits connection: close.
    {
        var resp = try perform(testing.allocator, &compiled, .{
            .method = .GET,
            .target = "/items/7",
            .keep_alive = false,
        });
        defer resp.deinit();

        try testing.expectEqual(std.http.Status.ok, resp.status);
        try testing.expectEqualStrings("close", resp.header("connection").?);
        try testing.expect(!resp.keep_alive);
    }

    // 5. Invalid Expect header returns 417 and closes connection.
    {
        var resp = try perform(testing.allocator, &compiled, .{
            .method = .POST,
            .target = "/echo",
            .headers = &.{.{ .name = "Expect", .value = "bogus" }},
            .body = "hi",
        });
        defer resp.deinit();

        try testing.expectEqual(std.http.Status.expectation_failed, resp.status);
        try testing.expect(!resp.keep_alive);
    }

    // 6. 404 from compiled router.
    {
        var resp = try perform(testing.allocator, &compiled, .{
            .method = .GET,
            .target = "/missing",
        });
        defer resp.deinit();

        try testing.expectEqual(std.http.Status.not_found, resp.status);
        try testing.expect(resp.keep_alive);
    }
}
