//! Extension-driven MIME lookup table with zero built-in defaults or blacklists.

const std = @import("std");

pub const MimeEntry = struct {
    /// Extension including leading dot (for example, `".html"`).
    ext: []const u8,
    content_type: []const u8,
};

pub const MimeTable = struct {
    entries: []const MimeEntry = &.{},

    /// Looks up the content type for `path_or_name` by matching the basename's
    /// last dot-prefixed extension case-insensitively. Returns `null` when
    /// there is no extension, for dotfiles (leading dot only), or for names
    /// ending with `'.'`.
    pub fn lookup(self: MimeTable, path_or_name: []const u8) ?[]const u8 {
        const basename = if (std.mem.findScalarLast(u8, path_or_name, '/')) |slash|
            path_or_name[slash + 1 ..]
        else
            path_or_name;

        const dot = std.mem.findScalarLast(u8, basename, '.') orelse return null;
        if (dot == 0 or dot + 1 == basename.len) return null;

        const ext = basename[dot..];
        for (self.entries) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.ext, ext)) return entry.content_type;
        }
        return null;
    }
};

test "T2: MimeTable lookup semantics with empty and populated tables" {
    const testing = std.testing;

    const empty: MimeTable = .{};
    try testing.expect(empty.lookup("index.html") == null);
    try testing.expect(empty.lookup("/a/b/app.js") == null);

    const table: MimeTable = .{
        .entries = &.{
            .{ .ext = ".html", .content_type = "text/html; charset=utf-8" },
            .{ .ext = ".js", .content_type = "text/javascript; charset=utf-8" },
            .{ .ext = ".css", .content_type = "text/css; charset=utf-8" },
        },
    };

    try testing.expectEqualStrings("text/html; charset=utf-8", table.lookup("index.html").?);
    try testing.expectEqualStrings("text/html; charset=utf-8", table.lookup("/site/INDEX.HTML").?);
    try testing.expectEqualStrings("text/javascript; charset=utf-8", table.lookup("/assets/app.min.Js").?);

    // Unregistered extension returns null.
    try testing.expect(table.lookup("/assets/data.bin") == null);

    // Dotfiles, extensionless files, directories with dots, and trailing dots return null.
    try testing.expect(table.lookup(".gitignore") == null);
    try testing.expect(table.lookup("/repo/.env") == null);
    try testing.expect(table.lookup("README") == null);
    try testing.expect(table.lookup("/dir.html/file") == null);
    try testing.expect(table.lookup("file.") == null);
    try testing.expect(table.lookup("") == null);
    try testing.expect(table.lookup("/") == null);
}
