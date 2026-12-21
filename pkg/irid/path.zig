//! Route parameter storage, target splitting, and static path normalization.

const std = @import("std");

pub const Params = struct {
    pub const max_params = 8;

    pub const Entry = struct {
        name: []const u8,
        value: []const u8,
    };

    entries: [max_params]Entry = undefined,
    len: usize = 0,
    wildcard_value: ?[]const u8 = null,

    /// Stores a named parameter. Returns `false` if capacity is exhausted.
    pub fn put(self: *Params, name: []const u8, value: []const u8) bool {
        if (self.len >= max_params) return false;
        self.entries[self.len] = .{ .name = name, .value = value };
        self.len += 1;
        return true;
    }

    pub fn get(self: *const Params, name: []const u8) ?[]const u8 {
        for (self.entries[0..self.len]) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.value;
        }
        return null;
    }

    pub fn wildcard(self: *const Params) ?[]const u8 {
        return self.wildcard_value;
    }

    pub fn clear(self: *Params) void {
        self.len = 0;
        self.wildcard_value = null;
    }
};

pub const SplitTarget = struct {
    path: []const u8,
    query: ?[]const u8,
};

/// Splits a request target on the first `'?'`.
/// `query` excludes `'?'`; a trailing `'?'` yields `""`, no `'?'` yields `null`.
pub fn splitTarget(target: []const u8) SplitTarget {
    const idx = std.mem.findScalar(u8, target, '?') orelse return .{
        .path = target,
        .query = null,
    };
    return .{
        .path = target[0..idx],
        .query = target[idx + 1 ..],
    };
}

pub const NormalizeError = error{
    InvalidPath,
    PathTraversal,
    PathTooLong,
};

/// Normalizes a request path for safe static file lookup into `out_buf`.
///
/// Output always starts with a single `'/'` and contains no repeated `'/'`,
/// `.` segments, `..` segments, backslashes, or NUL bytes:
/// - `"/"` -> `"/"`
/// - `"//a///b"` -> `"/a/b"`
/// - `"/a/b.js"` -> `"/a/b.js"`
/// - `"/a/"` -> `"/a/"`
///
/// Percent-encoding is decoded strictly (`%XX`, hex digits only). Both raw and
/// decoded backslashes are rejected with `error.PathTraversal`; any decoded
/// segment equal to `".."` (including via `%2e`/`%2E` or `%2f`/`%2F`) is
/// rejected with `error.PathTraversal`. Raw or decoded NUL bytes return
/// `error.InvalidPath`.
pub fn normalizeStaticPath(raw_path: []const u8, out_buf: []u8) NormalizeError![]const u8 {
    if (raw_path.len == 0 or raw_path[0] != '/') return error.InvalidPath;
    if (std.mem.findScalar(u8, raw_path, '\\') != null) return error.PathTraversal;

    var out_len: usize = 0;
    var i: usize = 0;
    var seg_len: usize = 0;
    var seg_head: [2]u8 = undefined;
    var ends_with_slash = false;

    while (i < raw_path.len) {
        const ch = try decodeNextByte(raw_path, &i);
        if (ch == 0) return error.InvalidPath;
        if (ch == '\\') return error.PathTraversal;

        ends_with_slash = (ch == '/');
        if (ch == '/') {
            try flushShortSegment(out_buf, &out_len, seg_head, seg_len);
            seg_len = 0;
            continue;
        }

        if (seg_len < 2) {
            seg_head[seg_len] = ch;
            seg_len += 1;
        } else if (seg_len == 2) {
            try appendByte(out_buf, &out_len, '/');
            try appendByte(out_buf, &out_len, seg_head[0]);
            try appendByte(out_buf, &out_len, seg_head[1]);
            try appendByte(out_buf, &out_len, ch);
            seg_len += 1;
        } else {
            try appendByte(out_buf, &out_len, ch);
            seg_len += 1;
        }
    }

    try flushShortSegment(out_buf, &out_len, seg_head, seg_len);

    if (out_len == 0 or ends_with_slash) {
        try appendByte(out_buf, &out_len, '/');
    }

    return out_buf[0..out_len];
}

fn decodeNextByte(raw_path: []const u8, i: *usize) NormalizeError!u8 {
    const b = raw_path[i.*];
    if (b != '%') {
        i.* += 1;
        return b;
    }
    if (i.* + 2 >= raw_path.len) return error.InvalidPath;
    const hi = std.fmt.charToDigit(raw_path[i.* + 1], 16) catch return error.InvalidPath;
    const lo = std.fmt.charToDigit(raw_path[i.* + 2], 16) catch return error.InvalidPath;
    i.* += 3;
    return (hi << 4) | lo;
}

fn flushShortSegment(
    out_buf: []u8,
    out_len: *usize,
    seg_head: [2]u8,
    seg_len: usize,
) NormalizeError!void {
    if (seg_len == 0) return;
    if (seg_len == 1 and seg_head[0] == '.') return;
    if (seg_len == 2 and seg_head[0] == '.' and seg_head[1] == '.') return error.PathTraversal;
    if (seg_len <= 2) {
        try appendByte(out_buf, out_len, '/');
        for (seg_head[0..seg_len]) |c| {
            try appendByte(out_buf, out_len, c);
        }
    }
}

fn appendByte(out_buf: []u8, out_len: *usize, b: u8) NormalizeError!void {
    if (out_len.* >= out_buf.len) return error.PathTooLong;
    out_buf[out_len.*] = b;
    out_len.* += 1;
}

test "T2: Params put, get, wildcard, full, and clear" {
    const testing = std.testing;
    var p: Params = .{};

    try testing.expect(p.wildcard() == null);
    p.wildcard_value = "assets/app.js";
    try testing.expectEqualStrings("assets/app.js", p.wildcard().?);

    try testing.expect(p.put("id", "42"));
    try testing.expect(p.put("slug", "hello"));
    try testing.expectEqualStrings("42", p.get("id").?);
    try testing.expectEqualStrings("hello", p.get("slug").?);
    try testing.expect(p.get("missing") == null);

    var names: [Params.max_params][4]u8 = undefined;
    var idx: usize = p.len;
    while (idx < Params.max_params) : (idx += 1) {
        const name = try std.fmt.bufPrint(&names[idx], "k{d}", .{idx});
        try testing.expect(p.put(name, "v"));
    }
    try testing.expect(!p.put("overflow", "v"));

    p.clear();
    try testing.expectEqual(@as(usize, 0), p.len);
    try testing.expect(p.get("id") == null);
    try testing.expect(p.wildcard() == null);
}

test "T2: splitTarget splits on first question mark" {
    const testing = std.testing;

    const no_query = splitTarget("/posts");
    try testing.expectEqualStrings("/posts", no_query.path);
    try testing.expect(no_query.query == null);

    const empty_query = splitTarget("/posts?");
    try testing.expectEqualStrings("/posts", empty_query.path);
    try testing.expectEqualStrings("", empty_query.query.?);

    const with_query = splitTarget("/search?q=a?b&p=1");
    try testing.expectEqualStrings("/search", with_query.path);
    try testing.expectEqualStrings("q=a?b&p=1", with_query.query.?);
}

test "T2: normalizeStaticPath handles valid paths and rejects traversal/invalid input" {
    const testing = std.testing;
    var buf: [128]u8 = undefined;

    try testing.expectEqualStrings("/", try normalizeStaticPath("/", &buf));
    try testing.expectEqualStrings("/", try normalizeStaticPath("///", &buf));
    try testing.expectEqualStrings("/", try normalizeStaticPath("/./", &buf));
    try testing.expectEqualStrings("/", try normalizeStaticPath("/.", &buf));
    try testing.expectEqualStrings("/a/b.js", try normalizeStaticPath("/a/b.js", &buf));
    try testing.expectEqualStrings("/a/b", try normalizeStaticPath("//a///b", &buf));
    try testing.expectEqualStrings("/a/b", try normalizeStaticPath("/./a/./b", &buf));
    try testing.expectEqualStrings("/a/", try normalizeStaticPath("/a/", &buf));
    try testing.expectEqualStrings("/a/", try normalizeStaticPath("/a///", &buf));
    try testing.expectEqualStrings("/posts/zig-0.17.1", try normalizeStaticPath("/posts/zig-0.17.1", &buf));

    try testing.expectError(error.InvalidPath, normalizeStaticPath("", &buf));
    try testing.expectError(error.InvalidPath, normalizeStaticPath("relative/path", &buf));
    try testing.expectError(error.PathTraversal, normalizeStaticPath("/../etc/passwd", &buf));
    try testing.expectError(error.PathTraversal, normalizeStaticPath("/%2e%2e/a", &buf));
    try testing.expectError(error.PathTraversal, normalizeStaticPath("/%2E%2E/a", &buf));
    try testing.expectError(error.PathTraversal, normalizeStaticPath("/a%2f..%2fb", &buf));
    try testing.expectError(error.PathTraversal, normalizeStaticPath("/a\\b", &buf));
    try testing.expectError(error.PathTraversal, normalizeStaticPath("/a%5cb", &buf));
    try testing.expectError(error.InvalidPath, normalizeStaticPath("/a\x00", &buf));
    try testing.expectError(error.InvalidPath, normalizeStaticPath("/a%00", &buf));
    try testing.expectError(error.InvalidPath, normalizeStaticPath("/%ZZ", &buf));
    try testing.expectError(error.InvalidPath, normalizeStaticPath("/%2", &buf));

    var tiny: [4]u8 = undefined;
    try testing.expectEqualStrings("/a/b", try normalizeStaticPath("/a/b", &tiny));
    try testing.expectError(error.PathTooLong, normalizeStaticPath("/a/bc", &tiny));
}
