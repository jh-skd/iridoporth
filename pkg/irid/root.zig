//! `irid`: zero-dependency HTTP/1.1 foundation for Zig 0.17+.

pub const header = @import("header.zig");
pub const path = @import("path.zig");
pub const mime = @import("mime.zig");
pub const io_deadline = @import("compat/io_deadline.zig");

test {
    _ = header;
    _ = path;
    _ = mime;
    _ = io_deadline;
}
