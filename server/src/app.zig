//! Application router assembly, static hardening policy, and SPA fallback guards.

const std = @import("std");
const irid = @import("irid");
const health = @import("handlers/health.zig");
const logging = @import("logging.zig");

const max_norm_path_bytes = 4096;

/// Explicit static MIME whitelist (deliberately excludes `.map` and unlisted types).
pub const mime_entries = [_]irid.MimeEntry{
    .{ .ext = ".html", .content_type = "text/html; charset=utf-8" },
    .{ .ext = ".js", .content_type = "text/javascript; charset=utf-8" },
    .{ .ext = ".mjs", .content_type = "text/javascript; charset=utf-8" },
    .{ .ext = ".css", .content_type = "text/css; charset=utf-8" },
    .{ .ext = ".svg", .content_type = "image/svg+xml" },
    .{ .ext = ".png", .content_type = "image/png" },
    .{ .ext = ".jpg", .content_type = "image/jpeg" },
    .{ .ext = ".jpeg", .content_type = "image/jpeg" },
    .{ .ext = ".webp", .content_type = "image/webp" },
    .{ .ext = ".avif", .content_type = "image/avif" },
    .{ .ext = ".gif", .content_type = "image/gif" },
    .{ .ext = ".ico", .content_type = "image/x-icon" },
    .{ .ext = ".woff2", .content_type = "font/woff2" },
    .{ .ext = ".json", .content_type = "application/json; charset=utf-8" },
    .{ .ext = ".webmanifest", .content_type = "application/manifest+json; charset=utf-8" },
    .{ .ext = ".txt", .content_type = "text/plain; charset=utf-8" },
    .{ .ext = ".xml", .content_type = "application/xml; charset=utf-8" },
};

pub const cache_rules = [_]irid.CacheRule{
    .{ .prefix = "/assets/", .cache_control = "public, max-age=31536000, immutable" },
};

pub const default_cache_control = "no-cache";

pub const security_headers_config: irid.middlewares.SecurityHeadersConfig = .{
    .content_type_options = "nosniff",
    .referrer_policy = "strict-origin-when-cross-origin",
    .frame_options = "DENY",
    .content_security_policy = "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; font-src 'self'; connect-src 'self'; object-src 'none'; base-uri 'self'; frame-ancestors 'none'; form-action 'self'",
};

pub fn isApiPath(norm_path: []const u8) bool {
    return std.mem.eql(u8, norm_path, "/api") or std.mem.startsWith(u8, norm_path, "/api/");
}

/// Fallback middleware that shields `/api`, `/api/*`, and malformed/traversal paths
/// from falling through to `index.html`.
///
/// LIFETIME: `store` must outlive any `CompiledRouter` using this middleware.
pub fn spaFallbackGuardMiddleware(store: *irid.AssetStore) irid.Middleware {
    return irid.bindMiddleware(store, struct {
        fn call(s: *irid.AssetStore, req: *irid.Request, res: *irid.Response, next: *irid.Next) anyerror!void {
            var norm_buf: [max_norm_path_bytes]u8 = undefined;
            const norm_path = irid.path.normalizeStaticPath(req.path, &norm_buf) catch {
                return next.call(req, res);
            };
            if (isApiPath(norm_path)) {
                return next.call(req, res);
            }
            if (try s.tryServeSpaFallback(req, res)) return;
            return next.call(req, res);
        }
    }.call);
}

/// Heap-allocated application state so pointers bound into `CompiledRouter`
/// (`logger_config`, `asset_store`) remain pinned for the router's lifetime.
pub const App = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    logger_config: irid.middlewares.LoggerConfig,
    asset_store: ?irid.AssetStore = null,
    router: irid.CompiledRouter = undefined,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, static_dir: ?[]const u8) !*App {
        const self = try allocator.create(App);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
            .io = io,
            .logger_config = .{
                .io = io,
                .log_fn = logging.accessLogFn,
            },
            .asset_store = null,
        };

        if (static_dir) |dir_path| {
            const idx = try irid.AssetIndex.build(allocator, io, dir_path, .{
                .mime_table = .{ .entries = &mime_entries },
                .default_cache_control = default_cache_control,
                .cache_rules = &cache_rules,
                .require_html_accept = true,
            });
            self.asset_store = irid.AssetStore.init(io, idx);
        }
        errdefer if (self.asset_store) |*s| s.deinit();

        var builder = irid.Router.init(allocator, .{});
        defer builder.deinit();

        // Recommended order: logger -> recovery -> securityHeaders.
        try builder.use(irid.middlewares.logger(&self.logger_config));
        try builder.use(irid.middlewares.recovery());
        try builder.use(irid.middlewares.securityHeaders(&security_headers_config));

        try builder.get("/healthz", irid.handler(health.handle));

        if (self.asset_store) |*store| {
            try builder.useFallback(store.serveMiddleware());
            try builder.useFallback(spaFallbackGuardMiddleware(store));
        }

        self.router = try builder.compile();
        return self;
    }

    pub fn deinit(self: *App) void {
        self.router.deinit();
        if (self.asset_store) |*s| s.deinit();
        self.allocator.destroy(self);
    }
};

test "app serves healthz, hardened static assets, cache tiers, ETag 304, and shields /api and traversal" {
    const testing = std.testing;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDir(io, "assets", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "index.html", .data = "<!doctype html><h1>iridoporth</h1>" });
    try tmp.dir.writeFile(io, .{ .sub_path = "assets/app.js", .data = "console.log('ok');" });
    try tmp.dir.writeFile(io, .{ .sub_path = "assets/app.js.map", .data = "{\"version\":3}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.bin", .data = "nope" });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root_path = root_buf[0..root_len];

    const app = try App.init(testing.allocator, io, root_path);
    defer app.deinit();

    // 1. /healthz returns JSON no-store plus full security headers including CSP.
    {
        var res = try irid.testing.perform(testing.allocator, &app.router, .{
            .method = .GET,
            .target = "/healthz",
        });
        defer res.deinit();
        try testing.expectEqual(std.http.Status.ok, res.status);
        try testing.expectEqualStrings("no-store", res.header("cache-control").?);
        try testing.expectEqualStrings("nosniff", res.header("x-content-type-options").?);
        try testing.expectEqualStrings("strict-origin-when-cross-origin", res.header("referrer-policy").?);
        try testing.expectEqualStrings("DENY", res.header("x-frame-options").?);
        try testing.expectEqualStrings(security_headers_config.content_security_policy.?, res.header("content-security-policy").?);
        try testing.expectEqualStrings(health.response_body, res.body);
    }

    // 2. Root index.html uses no-cache + ETag and honors If-None-Match -> 304.
    {
        var res = try irid.testing.perform(testing.allocator, &app.router, .{
            .method = .GET,
            .target = "/",
        });
        defer res.deinit();
        try testing.expectEqual(std.http.Status.ok, res.status);
        try testing.expectEqualStrings("no-cache", res.header("cache-control").?);
        try testing.expectEqualStrings("text/html; charset=utf-8", res.header("content-type").?);
        const etag = res.header("etag").?;

        var reval = try irid.testing.perform(testing.allocator, &app.router, .{
            .method = .GET,
            .target = "/",
            .headers = &.{.{ .name = "If-None-Match", .value = etag }},
        });
        defer reval.deinit();
        try testing.expectEqual(std.http.Status.not_modified, reval.status);
        try testing.expectEqual(@as(usize, 0), reval.body.len);
    }

    // 3. /assets/ files receive immutable long cache header.
    {
        var res = try irid.testing.perform(testing.allocator, &app.router, .{
            .method = .GET,
            .target = "/assets/app.js",
        });
        defer res.deinit();
        try testing.expectEqual(std.http.Status.ok, res.status);
        try testing.expectEqualStrings("public, max-age=31536000, immutable", res.header("cache-control").?);
        try testing.expectEqualStrings("text/javascript; charset=utf-8", res.header("content-type").?);
    }

    // 4. .map and unlisted MIME extensions are excluded from index (404).
    for ([_][]const u8{ "/assets/app.js.map", "/secret.bin" }) |blocked_path| {
        var res = try irid.testing.perform(testing.allocator, &app.router, .{
            .method = .GET,
            .target = blocked_path,
        });
        defer res.deinit();
        try testing.expectEqual(std.http.Status.not_found, res.status);
    }

    // 5. SPA route with Accept: text/html falls back to index.html; non-HTML gets 404.
    {
        var res = try irid.testing.perform(testing.allocator, &app.router, .{
            .method = .GET,
            .target = "/blog/hello",
            .headers = &.{.{ .name = "Accept", .value = "text/html" }},
        });
        defer res.deinit();
        try testing.expectEqual(std.http.Status.ok, res.status);
        try testing.expectEqualStrings("<!doctype html><h1>iridoporth</h1>", res.body);

        var non_html = try irid.testing.perform(testing.allocator, &app.router, .{
            .method = .GET,
            .target = "/blog/hello",
            .headers = &.{.{ .name = "Accept", .value = "application/json" }},
        });
        defer non_html.deinit();
        try testing.expectEqual(std.http.Status.not_found, non_html.status);
    }

    // 6. /api, /api/*, normalized /foo/../api/*, and traversal paths NEVER fall back to index.html.
    for ([_][]const u8{
        "/api",
        "/api/",
        "/api/posts",
        "/foo/../api/posts",
        "/../etc/passwd",
    }) |shielded| {
        var res = try irid.testing.perform(testing.allocator, &app.router, .{
            .method = .GET,
            .target = shielded,
            .headers = &.{.{ .name = "Accept", .value = "text/html" }},
        });
        defer res.deinit();
        try testing.expectEqual(std.http.Status.not_found, res.status);
    }
}

test "app disables static serving when static_dir is null and fails fast on missing dir" {
    const testing = std.testing;
    const io = testing.io;

    // 1. Disabled static serving: /healthz works, / returns 404.
    {
        const app = try App.init(testing.allocator, io, null);
        defer app.deinit();

        var health_res = try irid.testing.perform(testing.allocator, &app.router, .{
            .method = .GET,
            .target = "/healthz",
        });
        defer health_res.deinit();
        try testing.expectEqual(std.http.Status.ok, health_res.status);

        var root_res = try irid.testing.perform(testing.allocator, &app.router, .{
            .method = .GET,
            .target = "/",
            .headers = &.{.{ .name = "Accept", .value = "text/html" }},
        });
        defer root_res.deinit();
        try testing.expectEqual(std.http.Status.not_found, root_res.status);
    }

    // 2. Non-empty missing directory fails fast.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root_len = try tmp.dir.realPath(io, &root_buf);
        const missing = try std.fs.path.join(testing.allocator, &.{ root_buf[0..root_len], "does-not-exist" });
        defer testing.allocator.free(missing);

        try testing.expectError(error.FileNotFound, App.init(testing.allocator, io, missing));
    }
}
