//! `irid`: zero-dependency HTTP/1.1 foundation for Zig 0.17+.

pub const header = @import("header.zig");
pub const path = @import("path.zig");
pub const mime = @import("mime.zig");
pub const http_io = @import("http_io.zig");
pub const handler = @import("handler.zig");
pub const defaults = @import("defaults.zig");
pub const Router = @import("Router.zig");
pub const middleware = @import("middleware.zig");
pub const static = @import("static.zig");
pub const compat_http_write = @import("compat/http_write.zig");
pub const compat_io_deadline = @import("compat/io_deadline.zig");

test {
    _ = header;
    _ = path;
    _ = mime;
    _ = http_io;
    _ = handler;
    _ = defaults;
    _ = Router;
    _ = middleware;
    _ = static;
    _ = compat_http_write;
    _ = compat_io_deadline;
}
