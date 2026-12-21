//! Liveness health check handler (`/healthz`).

const std = @import("std");
const irid = @import("irid");

pub const response_body = "{\"status\":\"ok\"}\n";

pub fn handle(_: *irid.Request, res: *irid.Response) anyerror!void {
    _ = res.status(.ok);
    _ = try res.setHeader("Cache-Control", "no-store");
    try res.bytes("application/json; charset=utf-8", response_body);
}

test "health handler serves GET/HEAD 200 JSON no-store and rejects POST with 405" {
    const testing = std.testing;

    var router = irid.Router.init(testing.allocator, .{});
    defer router.deinit();
    try router.get("/healthz", irid.handler(handle));

    var compiled = try router.compile();
    defer compiled.deinit();

    var get_res = try irid.testing.perform(testing.allocator, &compiled, .{
        .method = .GET,
        .target = "/healthz",
    });
    defer get_res.deinit();
    try testing.expectEqual(std.http.Status.ok, get_res.status);
    try testing.expectEqualStrings("application/json; charset=utf-8", get_res.header("content-type").?);
    try testing.expectEqualStrings("no-store", get_res.header("cache-control").?);
    try testing.expectEqualStrings(response_body, get_res.body);

    var head_res = try irid.testing.perform(testing.allocator, &compiled, .{
        .method = .HEAD,
        .target = "/healthz",
    });
    defer head_res.deinit();
    try testing.expectEqual(std.http.Status.ok, head_res.status);
    try testing.expectEqualStrings("application/json; charset=utf-8", head_res.header("content-type").?);
    try testing.expectEqualStrings("no-store", head_res.header("cache-control").?);
    try testing.expectEqual(@as(usize, 0), head_res.body.len);

    var post_res = try irid.testing.perform(testing.allocator, &compiled, .{
        .method = .POST,
        .target = "/healthz",
    });
    defer post_res.deinit();
    try testing.expectEqual(std.http.Status.method_not_allowed, post_res.status);
    try testing.expectEqualStrings("GET, HEAD", post_res.header("allow").?);
}
