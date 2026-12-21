//! HTTP header list with unconditional RFC 9110 validation.

const std = @import("std");

pub const Header = std.http.Header;

pub const HeaderError = error{
    InvalidHeaderName,
    InvalidHeaderValue,
    TooManyHeaders,
};

/// Fixed-capacity list of HTTP headers.
///
/// `validateName` and `validateValue` execute in all optimize modes (including
/// ReleaseFast and ReleaseSmall), complementing `std/http/Server.zig:340`,
/// which validates only under `std.debug.runtime_safety` and only rejects
/// `"\r\n"` sequences.
pub const HeaderList = struct {
    pub const max_headers = 32;

    items: [max_headers]Header = undefined,
    len: usize = 0,

    /// Replaces the first case-insensitive match for `name` and removes any
    /// remaining duplicates, or appends if `name` is not yet present.
    pub fn set(self: *HeaderList, name: []const u8, value: []const u8) HeaderError!void {
        try validateName(name);
        try validateValue(value);

        var found: ?usize = null;
        var write_idx: usize = 0;
        for (self.items[0..self.len]) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.name, name)) {
                if (found == null) {
                    found = write_idx;
                    self.items[write_idx] = .{ .name = name, .value = value };
                    write_idx += 1;
                }
                // Drop subsequent duplicate entries with the same name.
            } else {
                self.items[write_idx] = entry;
                write_idx += 1;
            }
        }
        self.len = write_idx;

        if (found == null) {
            if (self.len >= max_headers) return error.TooManyHeaders;
            self.items[self.len] = .{ .name = name, .value = value };
            self.len += 1;
        }
    }

    /// Appends a header without removing existing entries with the same name.
    pub fn append(self: *HeaderList, name: []const u8, value: []const u8) HeaderError!void {
        try validateName(name);
        try validateValue(value);
        if (self.len >= max_headers) return error.TooManyHeaders;
        self.items[self.len] = .{ .name = name, .value = value };
        self.len += 1;
    }

    /// Returns the first header value matching `name` case-insensitively.
    pub fn get(self: *const HeaderList, name: []const u8) ?[]const u8 {
        for (self.items[0..self.len]) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.name, name)) return entry.value;
        }
        return null;
    }

    /// Removes all headers matching `name` case-insensitively, preserving order.
    pub fn remove(self: *HeaderList, name: []const u8) void {
        var write_idx: usize = 0;
        for (self.items[0..self.len]) |entry| {
            if (!std.ascii.eqlIgnoreCase(entry.name, name)) {
                self.items[write_idx] = entry;
                write_idx += 1;
            }
        }
        self.len = write_idx;
    }

    pub fn clear(self: *HeaderList) void {
        self.len = 0;
    }

    pub fn slice(self: *const HeaderList) []const Header {
        return self.items[0..self.len];
    }

    /// Validates a header field name per RFC 9110 §5.6.2 (`1*tchar`).
    /// Runs in all optimize modes.
    pub fn validateName(name: []const u8) HeaderError!void {
        if (name.len == 0) return error.InvalidHeaderName;
        for (name) |c| {
            if (!isTchar(c)) return error.InvalidHeaderName;
        }
    }

    /// Validates a header field value per RFC 9110 §5.5: allows HTAB (0x09),
    /// SP (0x20), VCHAR (0x21..0x7e), and obs-text (0x80..0xff); rejects NUL,
    /// CR, LF, other CTL bytes (< 0x20), and DEL (0x7f).
    /// Runs in all optimize modes.
    pub fn validateValue(value: []const u8) HeaderError!void {
        for (value) |c| {
            const ok = (c >= 0x20 and c != 0x7f) or c == '\t';
            if (!ok) return error.InvalidHeaderValue;
        }
    }
};

fn isTchar(c: u8) bool {
    return switch (c) {
        'a'...'z',
        'A'...'Z',
        '0'...'9',
        '!',
        '#',
        '$',
        '%',
        '&',
        '\'',
        '*',
        '+',
        '-',
        '.',
        '^',
        '_',
        '`',
        '|',
        '~',
        => true,
        else => false,
    };
}

test "T1: HeaderList valid operations, case-insensitive lookup, duplicate collapse, capacity" {
    const testing = std.testing;
    var headers: HeaderList = .{};

    try headers.append("X-Custom", "one");
    try headers.append("Content-Type", "text/plain");
    try headers.append("x-custom", "two");
    try headers.append("Accept", "application/json");
    try testing.expectEqual(@as(usize, 4), headers.slice().len);
    try testing.expectEqualStrings("one", headers.get("x-CUSTOM").?);
    try testing.expectEqualStrings("text/plain", headers.get("content-type").?);
    try testing.expect(headers.get("X-Missing") == null);

    // `set` replaces the first match in place and collapses later duplicates.
    try headers.set("X-CUSTOM", "merged");
    try testing.expectEqual(@as(usize, 3), headers.slice().len);
    try testing.expectEqualStrings("X-CUSTOM", headers.slice()[0].name);
    try testing.expectEqualStrings("merged", headers.slice()[0].value);
    try testing.expectEqualStrings("Content-Type", headers.slice()[1].name);
    try testing.expectEqualStrings("Accept", headers.slice()[2].name);

    // `remove` removes all case-insensitive matches preserving order.
    try headers.append("accept", "text/html");
    headers.remove("ACCEPT");
    try testing.expectEqual(@as(usize, 2), headers.slice().len);
    try testing.expectEqualStrings("X-CUSTOM", headers.slice()[0].name);
    try testing.expectEqualStrings("Content-Type", headers.slice()[1].name);

    // `clear` empties list.
    headers.clear();
    try testing.expectEqual(@as(usize, 0), headers.slice().len);

    // Allow all RFC 9110 tchar symbols in names, plus SP, HTAB, and obs-text in values.
    try headers.set("!#$%&'*+-.^_`|~Az09", "a b\tc\x80\xff");
    try testing.expectEqualStrings("a b\tc\x80\xff", headers.get("!#$%&'*+-.^_`|~az09").?);

    // Empty value is permitted.
    try headers.set("X-Empty", "");
    try testing.expectEqualStrings("", headers.get("x-empty").?);

    // Fill to max_headers and verify TooManyHeaders; replacing existing key still succeeds.
    headers.clear();
    var name_buf: [HeaderList.max_headers][8]u8 = undefined;
    for (0..HeaderList.max_headers) |i| {
        const name = try std.fmt.bufPrint(&name_buf[i], "X-H-{d}", .{i});
        try headers.append(name, "v");
    }
    try testing.expectError(error.TooManyHeaders, headers.append("X-Overflow", "v"));
    try testing.expectError(error.TooManyHeaders, headers.set("X-Overflow", "v"));
    try headers.set("x-h-0", "updated");
    try testing.expectEqual(@as(usize, HeaderList.max_headers), headers.slice().len);
    try testing.expectEqualStrings("updated", headers.get("X-H-0").?);
}

test "T1: HeaderList rejects invalid header names and values" {
    const testing = std.testing;
    var headers: HeaderList = .{};

    // Invalid names: empty, colon, space, CTL, DEL, non-tchar delimiters.
    const bad_names = [_][]const u8{
        "",
        "Bad:Name",
        "Bad Name",
        "Bad\tName",
        "Bad\rName",
        "Bad\nName",
        "Bad\x00Name",
        "Bad\x01Name",
        "Bad\x7fName",
        "Bad/Name",
    };
    for (bad_names) |bad| {
        try testing.expectError(error.InvalidHeaderName, HeaderList.validateName(bad));
        try testing.expectError(error.InvalidHeaderName, headers.set(bad, "ok"));
        try testing.expectError(error.InvalidHeaderName, headers.append(bad, "ok"));
    }

    // Invalid values: CR, LF, NUL, CTL 0x01, DEL 0x7f.
    const bad_values = [_][]const u8{
        "a\rb",
        "a\nb",
        "a\r\nb",
        "a\x00b",
        "a\x01b",
        "a\x7fb",
    };
    for (bad_values) |bad| {
        try testing.expectError(error.InvalidHeaderValue, HeaderList.validateValue(bad));
        try testing.expectError(error.InvalidHeaderValue, headers.set("X-Ok", bad));
        try testing.expectError(error.InvalidHeaderValue, headers.append("X-Ok", bad));
    }

    try testing.expectEqual(@as(usize, 0), headers.slice().len);
}
