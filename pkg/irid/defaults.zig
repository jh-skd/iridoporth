//! Minimal RFC-compliant fallback HTTP handlers.

const http_io = @import("http_io.zig");

pub const Request = http_io.Request;
pub const Response = http_io.Response;

/// Sends a fixed `404 Not Found` plain-text response without echoing the request path.
pub fn notFound(_: *Request, res: *Response) anyerror!void {
    _ = res.status(.not_found);
    try res.text("Not Found\n");
}

/// Sends a fixed `405 Method Not Allowed` plain-text response.
/// Assumes the router has already set `Allow`; enforces `.method_not_allowed` status if unset.
pub fn methodNotAllowed(_: *Request, res: *Response) anyerror!void {
    if (res.status_code != .method_not_allowed) {
        _ = res.status(.method_not_allowed);
    }
    try res.text("Method Not Allowed\n");
}
