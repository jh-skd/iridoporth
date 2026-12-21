//! Direct HTTP/1.x response serialization and bounded keep-alive body draining.
//!
//! This module bypasses `std.http.Server.Request.respond` and `respondStreaming`.
//!
//! UPSTREAM(zig 0.17.1):
//! - `std/http/Server.zig:340`: header validation runs only under
//!   `std.debug.runtime_safety` and only rejects `"\r\n"` substrings (missing
//!   standalone `\r`, `\n`, `\0`, and CTL bytes); `respondStreaming` (line 446)
//!   performs no injection check at all.
//! - `std/http/Server.zig:348,419,611`: `respond`/`respondStreaming`
//!   unconditionally call `writeExpectContinue`, and line 611 compares
//!   `"100-continue"` case-sensitively (`mem.eql`). Rejecting a request
//!   (404/413/417) would wrongly emit `100 Continue`, and re-calling `respond`
//!   without clearing `head.expect` loops `HttpExpectationFailed`.
//! - `std/http/Server.zig:350-351,366-371`: `respond` always emits
//!   `content-length: 0` for `204`/`304` when `transfer_encoding == null`
//!   (violating RFC 9110 §8.6/§15.4.5), and setting `.none` disables keep-alive.
//! - `std/http.zig:842-843`: `BodyWriter.endUnflushed` asserts `len == 0` when
//!   finishing a `HEAD` streaming response with `content_length = file_size` if
//!   body writes were skipped.
//! - `std/http/Server.zig:632-641`: `discardBody` drains unconsumed request
//!   bodies without a byte cap (DoS) and returns `true` (keep-alive) on
//!   partially consumed `.body_remaining_content_length` /
//!   `.body_remaining_chunk_len` states (request smuggling).
//!
//! RETIREMENT:
//! Delete this compat module and delegate back to
//! `std.http.Server.Request.respond`/`respondStreaming` once upstream Zig stdlib
//! validates headers unconditionally per RFC 9110, handles `Expect` lazily and
//! case-insensitively, omits `content-length`/`transfer-encoding` on
//! `1xx`/`204`/`304` without disabling keep-alive, allows eliding `HEAD`
//! streaming writes without asserting `len == 0`, and enforces bounded body
//! draining while refusing keep-alive on incomplete body states.

const std = @import("std");
const header = @import("../header.zig");

/// Returns `true` for responses that must not carry a message body (RFC 9110 §6.4.1):
/// 1xx informational, 204 No Content, and 304 Not Modified.
pub fn forbidsBody(status: std.http.Status) bool {
    return status.class() == .informational or
        status == .no_content or
        status == .not_modified;
}

/// Returns `true` for responses where `Content-Length` is strictly forbidden
/// (RFC 9110 §8.6): 1xx informational and 204 No Content.
pub fn forbidsContentLength(status: std.http.Status) bool {
    return status.class() == .informational or status == .no_content;
}

/// Returns `true` for responses where irid omits both `Content-Length` /
/// `Transfer-Encoding` and any body while preserving keep-alive: 1xx, 204, and 304.
pub fn omitsContentLengthAndBody(status: std.http.Status) bool {
    return forbidsBody(status);
}

pub const Framing = union(enum) {
    none,
    content_length: u64,
    chunked,
};

pub const HeadOptions = struct {
    version: std.http.Version,
    status: std.http.Status,
    keep_alive: bool,
    headers: []const std.http.Header,
    framing: Framing,
};

/// Serializes an HTTP/1.x status line, connection header, framing header, and
/// validated extra headers followed by `\r\n`.
///
/// Validates every header name and value unconditionally in all optimize modes
/// before writing any byte to `out`. Caller-supplied `connection`,
/// `content-length`, and `transfer-encoding` headers are skipped so `writeHead`
/// remains the single authority for connection and framing headers (guaranteeing
/// 1xx/204/304 never emit `content-length` or `transfer-encoding`).
pub fn writeHead(out: *std.Io.Writer, opts: HeadOptions) (header.HeaderError || std.Io.Writer.Error)!void {
    for (opts.headers) |h| {
        try header.HeaderList.validateName(h.name);
        try header.HeaderList.validateValue(h.value);
    }

    const phrase = opts.status.phrase() orelse "";
    try out.print("{s} {d} {s}\r\n", .{
        @tagName(opts.version),
        @backingInt(opts.status),
        phrase,
    });

    switch (opts.version) {
        .@"HTTP/1.1" => if (!opts.keep_alive) try out.writeAll("connection: close\r\n"),
        .@"HTTP/1.0" => if (opts.keep_alive) try out.writeAll("connection: keep-alive\r\n"),
    }

    if (!omitsContentLengthAndBody(opts.status)) {
        switch (opts.framing) {
            .none => {},
            .content_length => |len| try out.print("content-length: {d}\r\n", .{len}),
            .chunked => try out.writeAll("transfer-encoding: chunked\r\n"),
        }
    }

    for (opts.headers) |h| {
        if (isManagedHeader(h.name)) continue;
        var vecs: [4][]const u8 = .{ h.name, ": ", h.value, "\r\n" };
        try out.writeVecAll(&vecs);
    }

    try out.writeAll("\r\n");
}

fn isManagedHeader(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "connection") or
        std.ascii.eqlIgnoreCase(name, "content-length") or
        std.ascii.eqlIgnoreCase(name, "transfer-encoding");
}

/// Writes one HTTP/1.1 chunk frame. A zero-length slice is a no-op.
pub fn writeChunk(out: *std.Io.Writer, data: []const u8) std.Io.Writer.Error!void {
    if (data.len == 0) return;
    try out.print("{x}\r\n", .{data.len});
    try out.writeAll(data);
    try out.writeAll("\r\n");
}

/// Writes the terminating zero-length HTTP/1.1 chunk frame.
pub fn finishChunked(out: *std.Io.Writer) std.Io.Writer.Error!void {
    try out.writeAll("0\r\n\r\n");
}

pub const ExpectStatus = enum {
    none,
    send_continue,
    invalid,
};

/// Inspects `Expect` case-insensitively without mutating or writing to the stream.
pub fn handleExpectHeader(http_req: *std.http.Server.Request) ExpectStatus {
    const expect = http_req.head.expect orelse return .none;
    if (std.ascii.eqlIgnoreCase(expect, "100-continue")) return .send_continue;
    return .invalid;
}

/// Attempts to leave `http_req.server.reader` in `.ready` state for keep-alive
/// reuse without draining more than `max_drain_bytes` unconsumed body bytes.
///
/// Returns `true` ONLY when `http_req.head.keep_alive` is true and
/// `http_req.server.reader.state == .ready` upon return.
pub fn drainBodyBounded(
    http_req: *std.http.Server.Request,
    existing_body_reader: ?*std.Io.Reader,
    max_drain_bytes: usize,
) bool {
    const r = &http_req.server.reader;
    if (!http_req.head.keep_alive) {
        if (r.state == .received_head) r.state = .closing;
        return false;
    }

    switch (r.state) {
        .ready => return true,
        .received_head => {
            const has_body = http_req.head.transfer_encoding != .none or
                (http_req.head.content_length orelse 0) > 0;
            if (!has_body) {
                r.state = .ready;
                return true;
            }
            // Do not send `100 Continue` solely to drain an unread body.
            if (http_req.head.expect != null) {
                r.state = .closing;
                return false;
            }
            if (existing_body_reader != null) {
                r.state = .closing;
                return false;
            }
            if (http_req.head.transfer_encoding == .none) {
                if (http_req.head.content_length) |len| {
                    if (len > max_drain_bytes) {
                        r.state = .closing;
                        return false;
                    }
                }
            }
            var discard_buf: [256]u8 = undefined;
            const body_r = http_req.readerExpectNone(&discard_buf);
            defer r.interface = undefined;
            return drainReaderToReady(r, body_r, max_drain_bytes);
        },
        .body_remaining_content_length => |remaining_len| {
            if (remaining_len > max_drain_bytes) return false;
            const body_r = existing_body_reader orelse return false;
            return drainReaderToReady(r, body_r, max_drain_bytes);
        },
        .body_remaining_chunk_len => {
            const body_r = existing_body_reader orelse return false;
            return drainReaderToReady(r, body_r, max_drain_bytes);
        },
        .closing, .body_none => return false,
    }
}

fn drainReaderToReady(
    r: *std.http.Reader,
    body_r: *std.Io.Reader,
    max_drain_bytes: usize,
) bool {
    var total: usize = 0;
    while (r.state != .ready) {
        const limit: std.Io.Limit = if (max_drain_bytes == std.math.maxInt(usize))
            .unlimited
        else
            .limited((max_drain_bytes + 1) - total);

        const n = body_r.discard(limit) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return false,
        };
        total = std.math.add(usize, total, n) catch return false;
        if (total > max_drain_bytes) return false;
        if (n == 0 and r.state != .ready) return false;
    }
    return r.state == .ready;
}
