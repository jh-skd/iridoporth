//! Segment-level HTTP router with immutable compiled Trie and opt-in middleware chains.

const std = @import("std");
const defaults = @import("defaults.zig");
const handler_mod = @import("handler.zig");
const http_io = @import("http_io.zig");
const path_mod = @import("path.zig");

pub const Request = http_io.Request;
pub const Response = http_io.Response;
pub const Handler = handler_mod.Handler;
pub const Middleware = handler_mod.Middleware;
pub const Next = handler_mod.Next;
pub const Params = path_mod.Params;

pub const MethodSet = std.EnumSet(std.http.Method);

pub const RouterError = error{
    InvalidPattern,
    DuplicateRoute,
    TooManyParams,
} || std.mem.Allocator.Error;

pub const MatchResult = union(enum) {
    found: struct {
        handler: Handler,
        middlewares: []const Middleware,
        params: Params,
    },
    method_not_allowed: MethodSet,
    not_found,
};

pub const RouterOptions = struct {
    not_found: Handler = handler_mod.handler(defaults.notFound),
    method_not_allowed: Handler = handler_mod.handler(defaults.methodNotAllowed),
};

const method_count = @typeInfo(std.http.Method).@"enum".field_names.len;

/// Deterministic RFC 9110 `Allow` header order.
const allow_method_order = [_]std.http.Method{
    .GET,
    .HEAD,
    .POST,
    .PUT,
    .PATCH,
    .DELETE,
    .OPTIONS,
    .QUERY,
    .CONNECT,
    .TRACE,
};

const SegmentKind = enum {
    static,
    param,
    wildcard,
};

const Segment = struct {
    kind: SegmentKind,
    text: []const u8,
};

const RouteDef = struct {
    method: std.http.Method,
    group_id: ?u32,
    pattern: []u8,
    handler: Handler,
    segments: []Segment,
};

const GroupDef = struct {
    parent_id: ?u32,
    prefix: []u8,
    middlewares: std.ArrayList(Middleware) = .empty,
};

pub const Group = struct {
    router: *Router,
    group_id: u32,

    pub fn use(self: Group, mw: Middleware) std.mem.Allocator.Error!void {
        try self.router.groups.items[self.group_id].middlewares.append(self.router.allocator, mw);
    }

    pub fn group(self: Group, prefix: []const u8) RouterError!Group {
        return self.router.createGroup(self.group_id, prefix);
    }

    pub fn handle(self: Group, method: std.http.Method, pattern: []const u8, h: Handler) RouterError!void {
        return self.router.addRoute(self.group_id, method, pattern, h);
    }

    pub fn get(self: Group, pattern: []const u8, h: Handler) RouterError!void {
        return self.handle(.GET, pattern, h);
    }

    pub fn post(self: Group, pattern: []const u8, h: Handler) RouterError!void {
        return self.handle(.POST, pattern, h);
    }

    pub fn put(self: Group, pattern: []const u8, h: Handler) RouterError!void {
        return self.handle(.PUT, pattern, h);
    }

    pub fn delete(self: Group, pattern: []const u8, h: Handler) RouterError!void {
        return self.handle(.DELETE, pattern, h);
    }

    pub fn patch(self: Group, pattern: []const u8, h: Handler) RouterError!void {
        return self.handle(.PATCH, pattern, h);
    }

    pub fn head(self: Group, pattern: []const u8, h: Handler) RouterError!void {
        return self.handle(.HEAD, pattern, h);
    }
};

/// Mutable route builder. Starts with zero middlewares; call `compile()` to
/// produce an immutable `CompiledRouter` that outlives `Router.deinit()`.
pub const Router = struct {
    allocator: std.mem.Allocator,
    options: RouterOptions,
    global_middlewares: std.ArrayList(Middleware) = .empty,
    fallback_middlewares: std.ArrayList(Middleware) = .empty,
    groups: std.ArrayList(GroupDef) = .empty,
    routes: std.ArrayList(RouteDef) = .empty,

    pub fn init(allocator: std.mem.Allocator, options: RouterOptions) Router {
        return .{
            .allocator = allocator,
            .options = options,
        };
    }

    pub fn deinit(self: *Router) void {
        for (self.routes.items) |route| {
            self.allocator.free(route.segments);
            self.allocator.free(route.pattern);
        }
        self.routes.deinit(self.allocator);

        for (self.groups.items) |*g| {
            g.middlewares.deinit(self.allocator);
            self.allocator.free(g.prefix);
        }
        self.groups.deinit(self.allocator);
        self.fallback_middlewares.deinit(self.allocator);
        self.global_middlewares.deinit(self.allocator);
    }

    pub fn use(self: *Router, mw: Middleware) std.mem.Allocator.Error!void {
        try self.global_middlewares.append(self.allocator, mw);
    }

    /// Registers a top-level fallback middleware that runs ONLY on `.not_found`
    /// results, after `global_middlewares` and before `options.not_found`.
    pub fn useFallback(self: *Router, mw: Middleware) std.mem.Allocator.Error!void {
        try self.fallback_middlewares.append(self.allocator, mw);
    }

    pub fn group(self: *Router, prefix: []const u8) RouterError!Group {
        return self.createGroup(null, prefix);
    }

    pub fn handle(self: *Router, method: std.http.Method, pattern: []const u8, h: Handler) RouterError!void {
        return self.addRoute(null, method, pattern, h);
    }

    pub fn get(self: *Router, pattern: []const u8, h: Handler) RouterError!void {
        return self.handle(.GET, pattern, h);
    }

    pub fn post(self: *Router, pattern: []const u8, h: Handler) RouterError!void {
        return self.handle(.POST, pattern, h);
    }

    pub fn put(self: *Router, pattern: []const u8, h: Handler) RouterError!void {
        return self.handle(.PUT, pattern, h);
    }

    pub fn delete(self: *Router, pattern: []const u8, h: Handler) RouterError!void {
        return self.handle(.DELETE, pattern, h);
    }

    pub fn patch(self: *Router, pattern: []const u8, h: Handler) RouterError!void {
        return self.handle(.PATCH, pattern, h);
    }

    pub fn head(self: *Router, pattern: []const u8, h: Handler) RouterError!void {
        return self.handle(.HEAD, pattern, h);
    }

    pub fn compile(self: *Router) RouterError!CompiledRouter {
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();

        const global_mws = try a.dupe(Middleware, self.global_middlewares.items);

        var not_found_buf: std.ArrayList(Middleware) = .empty;
        defer not_found_buf.deinit(self.allocator);
        try not_found_buf.appendSlice(self.allocator, self.global_middlewares.items);
        try not_found_buf.appendSlice(self.allocator, self.fallback_middlewares.items);
        const not_found_mws = try a.dupe(Middleware, not_found_buf.items);

        var root_builder: NodeBuilder = .{};
        defer root_builder.deinit(self.allocator);

        var ancestor_ids: std.ArrayList(u32) = .empty;
        defer ancestor_ids.deinit(self.allocator);

        var mw_scratch: std.ArrayList(Middleware) = .empty;
        defer mw_scratch.deinit(self.allocator);

        for (self.routes.items) |route| {
            // Flatten [global..., outer_group..., ..., group...].
            ancestor_ids.clearRetainingCapacity();
            var cur_gid = route.group_id;
            while (cur_gid) |gid| {
                try ancestor_ids.append(self.allocator, gid);
                cur_gid = self.groups.items[gid].parent_id;
            }

            mw_scratch.clearRetainingCapacity();
            try mw_scratch.appendSlice(self.allocator, self.global_middlewares.items);
            var idx = ancestor_ids.items.len;
            while (idx > 0) {
                idx -= 1;
                const g = &self.groups.items[ancestor_ids.items[idx]];
                try mw_scratch.appendSlice(self.allocator, g.middlewares.items);
            }

            const route_mws = try a.dupe(Middleware, mw_scratch.items);

            var entry: RouteEntry = .{
                .handler = route.handler,
                .middlewares = route_mws,
                .param_count = 0,
            };

            var node = &root_builder;
            var is_wildcard = false;
            for (route.segments) |seg| {
                switch (seg.kind) {
                    .static => {
                        node = try node.getOrCreateStatic(self.allocator, a, seg.text);
                    },
                    .param => {
                        if (entry.param_count >= Params.max_params) return error.TooManyParams;
                        entry.param_names[entry.param_count] = try a.dupe(u8, seg.text);
                        entry.param_count += 1;
                        node = try node.getOrCreateParam(self.allocator);
                    },
                    .wildcard => {
                        is_wildcard = true;
                        break;
                    },
                }
            }

            const table = if (is_wildcard) &node.wildcard_methods else &node.methods;
            const slot = &table[@backingInt(route.method)];
            if (slot.* != null) return error.DuplicateRoute;
            slot.* = entry;
            if (is_wildcard) {
                node.wildcard_allowed.insert(route.method);
            } else {
                node.allowed.insert(route.method);
            }
        }

        const root_node = try freezeNode(&root_builder, a);

        return .{
            .arena = arena,
            .root = root_node,
            .method_not_allowed_middlewares = global_mws,
            .not_found_middlewares = not_found_mws,
            .not_found_handler = self.options.not_found,
            .method_not_allowed_handler = self.options.method_not_allowed,
        };
    }

    fn createGroup(self: *Router, parent_id: ?u32, prefix: []const u8) RouterError!Group {
        if (prefix.len == 0 or prefix[0] != '/') return error.InvalidPattern;
        const base = if (parent_id) |pid| self.groups.items[pid].prefix else "/";
        const joined = try joinPrefixes(self.allocator, base, prefix);
        errdefer self.allocator.free(joined);

        // Validate prefix segments (disallow wildcards inside group prefixes).
        const segs = try parseSegments(self.allocator, joined);
        defer self.allocator.free(segs);
        for (segs) |seg| {
            if (seg.kind == .wildcard) return error.InvalidPattern;
        }

        const id: u32 = std.math.cast(u32, self.groups.items.len) orelse return error.OutOfMemory;
        try self.groups.append(self.allocator, .{
            .parent_id = parent_id,
            .prefix = joined,
        });
        return .{
            .router = self,
            .group_id = id,
        };
    }

    fn addRoute(
        self: *Router,
        group_id: ?u32,
        method: std.http.Method,
        pattern: []const u8,
        h: Handler,
    ) RouterError!void {
        if (pattern.len == 0 or pattern[0] != '/') return error.InvalidPattern;
        const base = if (group_id) |gid| self.groups.items[gid].prefix else "/";
        const full_pattern = try joinPrefixes(self.allocator, base, pattern);
        errdefer self.allocator.free(full_pattern);

        const segs = try parseSegments(self.allocator, full_pattern);
        errdefer self.allocator.free(segs);

        // Enforce duplicate detection on normalized path shape.
        for (self.routes.items) |existing| {
            if (existing.method == method and sameNormalizedShape(existing.segments, segs)) {
                return error.DuplicateRoute;
            }
        }

        try self.routes.append(self.allocator, .{
            .method = method,
            .group_id = group_id,
            .pattern = full_pattern,
            .handler = h,
            .segments = segs,
        });
    }
};

const RouteEntry = struct {
    handler: Handler,
    middlewares: []const Middleware,
    param_names: [Params.max_params][]const u8 = undefined,
    param_count: u8 = 0,
};

const StaticChild = struct {
    segment: []const u8,
    node: *Node,
};

const Node = struct {
    static_children: []const StaticChild = &.{},
    param_child: ?*Node = null,
    methods: [method_count]?RouteEntry = @splat(null),
    allowed: MethodSet = .empty,
    wildcard_methods: [method_count]?RouteEntry = @splat(null),
    wildcard_allowed: MethodSet = .empty,
};

const StaticChildBuilder = struct {
    segment: []const u8,
    node: *NodeBuilder,
};

const NodeBuilder = struct {
    static_children: std.ArrayList(StaticChildBuilder) = .empty,
    param_child: ?*NodeBuilder = null,
    methods: [method_count]?RouteEntry = @splat(null),
    allowed: MethodSet = .empty,
    wildcard_methods: [method_count]?RouteEntry = @splat(null),
    wildcard_allowed: MethodSet = .empty,

    fn deinit(self: *NodeBuilder, gpa: std.mem.Allocator) void {
        for (self.static_children.items) |child| {
            child.node.deinit(gpa);
            gpa.destroy(child.node);
        }
        self.static_children.deinit(gpa);
        if (self.param_child) |p| {
            p.deinit(gpa);
            gpa.destroy(p);
        }
    }

    fn getOrCreateStatic(
        self: *NodeBuilder,
        scratch_gpa: std.mem.Allocator,
        arena_gpa: std.mem.Allocator,
        segment: []const u8,
    ) std.mem.Allocator.Error!*NodeBuilder {
        for (self.static_children.items) |child| {
            if (std.mem.eql(u8, child.segment, segment)) return child.node;
        }
        const dup_seg = try arena_gpa.dupe(u8, segment);
        const child = try scratch_gpa.create(NodeBuilder);
        child.* = .{};
        errdefer scratch_gpa.destroy(child);
        try self.static_children.append(scratch_gpa, .{
            .segment = dup_seg,
            .node = child,
        });
        return child;
    }

    fn getOrCreateParam(self: *NodeBuilder, scratch_gpa: std.mem.Allocator) std.mem.Allocator.Error!*NodeBuilder {
        if (self.param_child) |p| return p;
        const child = try scratch_gpa.create(NodeBuilder);
        child.* = .{};
        self.param_child = child;
        return child;
    }
};

fn freezeNode(builder: *const NodeBuilder, arena_gpa: std.mem.Allocator) std.mem.Allocator.Error!*Node {
    const node = try arena_gpa.create(Node);
    const statics = try arena_gpa.alloc(StaticChild, builder.static_children.items.len);
    for (builder.static_children.items, 0..) |child, i| {
        statics[i] = .{
            .segment = child.segment,
            .node = try freezeNode(child.node, arena_gpa),
        };
    }
    const param_node: ?*Node = if (builder.param_child) |p|
        try freezeNode(p, arena_gpa)
    else
        null;

    node.* = .{
        .static_children = statics,
        .param_child = param_node,
        .methods = builder.methods,
        .allowed = builder.allowed,
        .wildcard_methods = builder.wildcard_methods,
        .wildcard_allowed = builder.wildcard_allowed,
    };
    return node;
}

/// Immutable compiled segment-level Trie. Safe to share across threads for
/// read-only `match()` and `serveRequest()` calls, and independent of the
/// originating `Router`'s lifetime.
pub const CompiledRouter = struct {
    arena: std.heap.ArenaAllocator,
    root: *const Node,
    method_not_allowed_middlewares: []const Middleware,
    not_found_middlewares: []const Middleware,
    not_found_handler: Handler,
    method_not_allowed_handler: Handler,

    pub fn deinit(self: *CompiledRouter) void {
        self.arena.deinit();
    }

    /// Pure read-only route lookup (`static > param {name} > trailing wildcard *`).
    /// Auto-dispatches `HEAD` to `GET` when no explicit `HEAD` route exists, and
    /// includes `HEAD` in `.method_not_allowed` whenever `GET` is allowed.
    pub fn match(self: *const CompiledRouter, method: std.http.Method, req_path: []const u8) MatchResult {
        if (req_path.len == 0 or req_path[0] != '/') return .not_found;
        var param_values: [Params.max_params][]const u8 = undefined;
        return matchNode(self.root, method, req_path, 0, &param_values, 0);
    }

    /// Dispatches `req` through the matched route (or `404`/`405` fallback) and
    /// middleware chain, propagating uncaught errors to the caller (e.g., `Server`
    /// connection boundary or `testing.perform`).
    pub fn serveRequest(
        self: *const CompiledRouter,
        req: *Request,
        res: *Response,
        arena: std.mem.Allocator,
    ) anyerror!void {
        switch (self.match(req.method, req.path)) {
            .found => |f| {
                req.params = f.params;
                var next: Next = .{
                    .middlewares = f.middlewares,
                    .handler = f.handler,
                    .arena = arena,
                };
                return next.call(req, res);
            },
            .method_not_allowed => |allowed| {
                // `allow_buf` stays live for the synchronous duration of `next.call`.
                var allow_buf: [128]u8 = undefined;
                const allow_value = formatAllowHeader(allowed, &allow_buf);
                res.status_code = .method_not_allowed;
                _ = try res.setHeader("Allow", allow_value);
                var next: Next = .{
                    .middlewares = self.method_not_allowed_middlewares,
                    .handler = self.method_not_allowed_handler,
                    .arena = arena,
                };
                return next.call(req, res);
            },
            .not_found => {
                var next: Next = .{
                    .middlewares = self.not_found_middlewares,
                    .handler = self.not_found_handler,
                    .arena = arena,
                };
                return next.call(req, res);
            },
        }
    }
};

fn matchNode(
    node: *const Node,
    method: std.http.Method,
    req_path: []const u8,
    pos: usize,
    param_values: *[Params.max_params][]const u8,
    param_len: usize,
) MatchResult {
    var seg_start = pos;
    while (seg_start < req_path.len and req_path[seg_start] == '/') {
        seg_start += 1;
    }

    if (seg_start == req_path.len) {
        if (lookupRoute(&node.methods, node.allowed, method, param_values, param_len, null)) |res| {
            return res;
        }
        // Trailing slash after a wildcard parent (e.g. `/posts/` or `/` for `/*`) matches empty wildcard.
        if (pos < req_path.len and req_path[pos] == '/') {
            if (lookupRoute(&node.wildcard_methods, node.wildcard_allowed, method, param_values, param_len, "")) |res| {
                return res;
            }
        }
        return .not_found;
    }

    const seg_end = findSlash(req_path, seg_start);
    const segment = req_path[seg_start..seg_end];

    // 1. Static children take highest priority.
    for (node.static_children) |child| {
        if (std.mem.eql(u8, child.segment, segment)) {
            const sub = matchNode(child.node, method, req_path, seg_end, param_values, param_len);
            if (sub != .not_found) return sub;
            break;
        }
    }

    // 2. Parameter child `{name}` takes second priority.
    if (node.param_child) |param_node| {
        if (param_len < Params.max_params) {
            param_values[param_len] = segment;
            const sub = matchNode(param_node, method, req_path, seg_end, param_values, param_len + 1);
            if (sub != .not_found) return sub;
        }
    }

    // 3. Trailing wildcard `*` takes lowest priority.
    if (lookupRoute(&node.wildcard_methods, node.wildcard_allowed, method, param_values, param_len, req_path[seg_start..])) |res| {
        return res;
    }

    return .not_found;
}

fn lookupRoute(
    table: *const [method_count]?RouteEntry,
    allowed_raw: MethodSet,
    method: std.http.Method,
    param_values: *const [Params.max_params][]const u8,
    param_len: usize,
    wildcard_value: ?[]const u8,
) ?MatchResult {
    if (table[@backingInt(method)]) |entry| {
        return .{ .found = buildFound(entry, param_values, param_len, wildcard_value) };
    }
    if (method == .HEAD) {
        if (table[@backingInt(std.http.Method.GET)]) |entry| {
            return .{ .found = buildFound(entry, param_values, param_len, wildcard_value) };
        }
    }
    if (allowed_raw.count() > 0) {
        var allowed = allowed_raw;
        if (allowed.contains(.GET)) {
            allowed.insert(.HEAD);
        }
        return .{ .method_not_allowed = allowed };
    }
    return null;
}

fn buildFound(
    entry: RouteEntry,
    param_values: *const [Params.max_params][]const u8,
    param_len: usize,
    wildcard_value: ?[]const u8,
) @FieldType(MatchResult, "found") {
    var params: Params = .{ .wildcard_value = wildcard_value };
    const count = @min(entry.param_count, param_len);
    for (0..count) |i| {
        _ = params.put(entry.param_names[i], param_values[i]);
    }
    return .{
        .handler = entry.handler,
        .middlewares = entry.middlewares,
        .params = params,
    };
}

fn findSlash(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len) : (i += 1) {
        if (s[i] == '/') return i;
    }
    return s.len;
}

fn formatAllowHeader(allowed: MethodSet, buf: *[128]u8) []const u8 {
    var len: usize = 0;
    for (allow_method_order) |m| {
        if (!allowed.contains(m)) continue;
        const name = @tagName(m);
        if (len > 0) {
            buf[len] = ',';
            buf[len + 1] = ' ';
            len += 2;
        }
        @memcpy(buf[len .. len + name.len], name);
        len += name.len;
    }
    return buf[0..len];
}

/// Joins a route prefix and pattern into a normalized slash-prefixed string.
///
/// Examples:
/// - `("/api", "/users/{id}")` -> `"/api/users/{id}"`
/// - `("/api", "/")` -> `"/api"`
/// - `("/", "/health")` -> `"/health"`
/// - `("/", "/")` -> `"/"`
pub fn joinPrefixes(allocator: std.mem.Allocator, prefix: []const u8, pattern: []const u8) RouterError![]u8 {
    if (prefix.len > 0 and prefix[0] != '/') return error.InvalidPattern;
    if (pattern.len > 0 and pattern[0] != '/') return error.InvalidPattern;

    const p = trimTrailingSlashes(prefix);
    const s = trimTrailingSlashes(pattern);

    if (p.len == 0 and s.len == 0) return allocator.dupe(u8, "/");
    if (p.len == 0) return allocator.dupe(u8, s);
    if (s.len == 0) return allocator.dupe(u8, p);

    const out = try allocator.alloc(u8, p.len + s.len);
    @memcpy(out[0..p.len], p);
    @memcpy(out[p.len..], s);
    return out;
}

fn trimTrailingSlashes(s: []const u8) []const u8 {
    var end = s.len;
    while (end > 0 and s[end - 1] == '/') {
        end -= 1;
    }
    return s[0..end];
}

fn parseSegments(allocator: std.mem.Allocator, pattern: []const u8) RouterError![]Segment {
    if (pattern.len == 0 or pattern[0] != '/') return error.InvalidPattern;

    var list: std.ArrayList(Segment) = .empty;
    errdefer list.deinit(allocator);

    var param_count: usize = 0;
    var saw_wildcard = false;

    var it = std.mem.splitScalar(u8, pattern, '/');
    while (it.next()) |raw| {
        if (raw.len == 0) continue;
        if (saw_wildcard) return error.InvalidPattern;

        if (std.mem.findScalar(u8, raw, '?') != null or
            std.mem.findScalar(u8, raw, '#') != null or
            std.mem.findScalar(u8, raw, 0) != null)
        {
            return error.InvalidPattern;
        }

        if (std.mem.eql(u8, raw, "*")) {
            saw_wildcard = true;
            try list.append(allocator, .{ .kind = .wildcard, .text = "*" });
            continue;
        }
        if (std.mem.findScalar(u8, raw, '*') != null) {
            return error.InvalidPattern;
        }

        const open = std.mem.findScalar(u8, raw, '{');
        const close = std.mem.findScalar(u8, raw, '}');
        if (open != null or close != null) {
            if (open != 0 or close != raw.len - 1) return error.InvalidPattern;
            const name = raw[1 .. raw.len - 1];
            if (name.len == 0) return error.InvalidPattern;
            if (std.mem.findScalar(u8, name, '{') != null or
                std.mem.findScalar(u8, name, '}') != null)
            {
                return error.InvalidPattern;
            }
            param_count += 1;
            if (param_count > Params.max_params) return error.TooManyParams;
            try list.append(allocator, .{ .kind = .param, .text = name });
            continue;
        }

        try list.append(allocator, .{ .kind = .static, .text = raw });
    }

    return list.toOwnedSlice(allocator);
}

fn sameNormalizedShape(a: []const Segment, b: []const Segment) bool {
    if (a.len != b.len) return false;
    for (a, b) |sa, sb| {
        if (sa.kind != sb.kind) return false;
        if (sa.kind == .static and !std.mem.eql(u8, sa.text, sb.text)) return false;
    }
    return true;
}

fn makeTestRequest(
    raw: []const u8,
    server: *std.http.Server,
    http_req: *std.http.Server.Request,
    out_w: *std.Io.Writer,
    in_r: *std.Io.Reader,
) !Request {
    in_r.* = std.Io.Reader.fixed(raw);
    server.* = .init(in_r, out_w);
    http_req.* = try server.receiveHead();
    return Request.init(http_req, 1024);
}

test "T6: empty default middleware chain, Trie priority, nested group order, and match purity" {
    const testing = std.testing;
    const gpa = testing.allocator;

    var router = Router.init(gpa, .{});
    defer router.deinit();

    // 1. Router starts with zero global middlewares.
    try testing.expectEqual(@as(usize, 0), router.global_middlewares.items.len);

    const Recorder = struct {
        log: std.ArrayList(u8) = .empty,
        gpa: std.mem.Allocator,
        fn push(self: *@This(), s: []const u8) !void {
            if (self.log.items.len > 0) try self.log.append(self.gpa, ',');
            try self.log.appendSlice(self.gpa, s);
        }
        fn mwGlobal(self: *@This(), r: *Request, res: *Response, next: *Next) !void {
            try self.push("global");
            try next.call(r, res);
        }
        fn mwOuter(self: *@This(), r: *Request, res: *Response, next: *Next) !void {
            try self.push("outer");
            try next.call(r, res);
        }
        fn mwInner(self: *@This(), r: *Request, res: *Response, next: *Next) !void {
            try self.push("inner");
            try next.call(r, res);
        }
        fn handlerNamed(comptime label: []const u8) fn (*@This(), *Request, *Response) anyerror!void {
            const Self = @This();
            return struct {
                fn run(self: *Self, r: *Request, res: *Response) anyerror!void {
                    try self.push(label);
                    if (r.param("slug")) |slug| {
                        _ = try res.setHeader("X-Slug", slug);
                    }
                    if (r.params.wildcard()) |wc| {
                        _ = try res.setHeader("X-Wildcard", wc);
                    }
                    try res.text(label);
                }
            }.run;
        }
    };

    var rec: Recorder = .{ .gpa = gpa };
    defer rec.log.deinit(gpa);

    // Register wildcard first, then param, then static to verify priority is structural.
    try router.get("/posts/*", handler_mod.bind(&rec, Recorder.handlerNamed("wildcard")));
    try router.get("/posts/{slug}", handler_mod.bind(&rec, Recorder.handlerNamed("param")));
    try router.get("/posts/new", handler_mod.bind(&rec, Recorder.handlerNamed("static")));
    try router.get("/posts/{slug}/edit", handler_mod.bind(&rec, Recorder.handlerNamed("param-edit")));
    try router.get("/posts/new/preview", handler_mod.bind(&rec, Recorder.handlerNamed("static-preview")));

    // First compile without any middleware to verify routes get 0 middlewares by default.
    {
        var bare = try router.compile();
        defer bare.deinit();
        try testing.expectEqual(@as(usize, 0), bare.method_not_allowed_middlewares.len);
        try testing.expectEqual(@as(usize, 0), bare.not_found_middlewares.len);
        switch (bare.match(.GET, "/posts/new")) {
            .found => |f| try testing.expectEqual(@as(usize, 0), f.middlewares.len),
            else => return error.TestUnexpectedResult,
        }
    }

    // Add global + nested groups; verify joinPrefixes and [global, outer, inner] order.
    try router.use(handler_mod.bindMiddleware(&rec, Recorder.mwGlobal));
    const api = try router.group("/api");
    try api.use(handler_mod.bindMiddleware(&rec, Recorder.mwOuter));
    const v1 = try api.group("/v1");
    try v1.use(handler_mod.bindMiddleware(&rec, Recorder.mwInner));
    try v1.get("/", handler_mod.bind(&rec, Recorder.handlerNamed("api-v1-root")));
    try v1.get("/items/{slug}", handler_mod.bind(&rec, Recorder.handlerNamed("api-v1-item")));

    var compiled = try router.compile();
    defer compiled.deinit();

    // Pure match checks.
    switch (compiled.match(.GET, "/posts/new")) {
        .found => |f| {
            try testing.expectEqual(@as(usize, 0), f.params.len);
            try testing.expect(f.params.wildcard() == null);
            try testing.expectEqual(@as(usize, 1), f.middlewares.len);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (compiled.match(.GET, "/posts/hello")) {
        .found => |f| {
            try testing.expectEqualStrings("hello", f.params.get("slug").?);
        },
        else => return error.TestUnexpectedResult,
    }
    // Backtracking: static "new" exists for /posts/new and /posts/new/preview,
    // while /posts/new/edit must backtrack to /posts/{slug}/edit.
    switch (compiled.match(.GET, "/posts/new/edit")) {
        .found => |f| {
            try testing.expectEqualStrings("new", f.params.get("slug").?);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (compiled.match(.GET, "/posts/a/b/c.txt")) {
        .found => |f| {
            try testing.expectEqualStrings("a/b/c.txt", f.params.wildcard().?);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (compiled.match(.GET, "/api/v1")) {
        .found => |f| try testing.expectEqual(@as(usize, 3), f.middlewares.len),
        else => return error.TestUnexpectedResult,
    }
    switch (compiled.match(.DELETE, "/posts/new")) {
        .method_not_allowed => |ms| {
            try testing.expect(ms.contains(.GET));
            try testing.expect(ms.contains(.HEAD));
            try testing.expect(!ms.contains(.DELETE));
        },
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(MatchResult.not_found, compiled.match(.GET, "/does/not/exist"));
    try testing.expectEqual(MatchResult.not_found, compiled.match(.GET, "no-leading-slash"));

    // Dispatch nested group route and assert middleware ordering [global, outer, inner, handler].
    var in_r: std.Io.Reader = undefined;
    var out_buf: [512]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var server: std.http.Server = undefined;
    var http_req: std.http.Server.Request = undefined;
    var req = try makeTestRequest("GET /api/v1/items/zig HTTP/1.1\r\nHost: x\r\n\r\n", &server, &http_req, &out_w, &in_r);
    var res = Response.init(&out_w, req.version, req.method, true);

    try compiled.serveRequest(&req, &res, gpa);
    try testing.expectEqualStrings("global,outer,inner,api-v1-item", rec.log.items);
    try testing.expectEqualStrings("zig", res.headers.get("X-Slug").?);
    try testing.expect(std.mem.endsWith(u8, out_w.buffered(), "\r\n\r\napi-v1-item"));
}

test "T6: HEAD auto-dispatch, explicit HEAD override, and deterministic 405 Allow header" {
    const testing = std.testing;
    const gpa = testing.allocator;

    var router = Router.init(gpa, .{});
    defer router.deinit();

    const get_h = handler_mod.handler(struct {
        fn run(_: *Request, res: *Response) !void {
            _ = try res.setHeader("X-Source", "get");
            try res.text("hello");
        }
    }.run);
    const post_h = handler_mod.handler(struct {
        fn run(_: *Request, res: *Response) !void {
            try res.text("created");
        }
    }.run);
    const head_h = handler_mod.handler(struct {
        fn run(_: *Request, res: *Response) !void {
            _ = try res.setHeader("X-Source", "explicit-head");
            try res.text("hello");
        }
    }.run);

    // Register in reverse order to prove Allow header ordering is deterministic.
    try router.delete("/auto", post_h);
    try router.post("/auto", post_h);
    try router.get("/auto", get_h);

    try router.get("/explicit", get_h);
    try router.head("/explicit", head_h);

    var compiled = try router.compile();
    defer compiled.deinit();

    var in_r: std.Io.Reader = undefined;
    var out_buf: [512]u8 = undefined;
    var server: std.http.Server = undefined;
    var http_req: std.http.Server.Request = undefined;

    // 1. HEAD /auto reuses GET handler and omits body while keeping Content-Length: 5.
    {
        var out_w = std.Io.Writer.fixed(&out_buf);
        var req = try makeTestRequest("HEAD /auto HTTP/1.1\r\nHost: x\r\n\r\n", &server, &http_req, &out_w, &in_r);
        var res = Response.init(&out_w, req.version, req.method, true);
        try compiled.serveRequest(&req, &res, gpa);
        const written = out_w.buffered();
        try testing.expect(std.mem.find(u8, written, "X-Source: get\r\n") != null);
        try testing.expect(std.mem.find(u8, written, "content-length: 5\r\n") != null);
        try testing.expect(std.mem.endsWith(u8, written, "\r\n\r\n"));
        try testing.expectEqual(@as(u64, 0), res.bytes_written);
    }

    // 2. Explicit HEAD /explicit overrides auto-dispatch.
    {
        var out_w = std.Io.Writer.fixed(&out_buf);
        var req = try makeTestRequest("HEAD /explicit HTTP/1.1\r\nHost: x\r\n\r\n", &server, &http_req, &out_w, &in_r);
        var res = Response.init(&out_w, req.version, req.method, true);
        try compiled.serveRequest(&req, &res, gpa);
        try testing.expect(std.mem.find(u8, out_w.buffered(), "X-Source: explicit-head\r\n") != null);
    }

    // 3. 405 on /auto includes HEAD and uses deterministic order.
    {
        var out_w = std.Io.Writer.fixed(&out_buf);
        var req = try makeTestRequest("PUT /auto HTTP/1.1\r\nHost: x\r\n\r\n", &server, &http_req, &out_w, &in_r);
        var res = Response.init(&out_w, req.version, req.method, true);
        try compiled.serveRequest(&req, &res, gpa);
        const written = out_w.buffered();
        try testing.expect(std.mem.startsWith(u8, written, "HTTP/1.1 405 Method Not Allowed\r\n"));
        try testing.expect(std.mem.find(u8, written, "Allow: GET, HEAD, POST, DELETE\r\n") != null);
        try testing.expect(std.mem.endsWith(u8, written, "Method Not Allowed\n"));
    }
}

test "T6: 404/405 run through global middleware and respect custom fallback handlers" {
    const testing = std.testing;
    const gpa = testing.allocator;

    var mw_hits: usize = 0;
    const count_mw = handler_mod.bindMiddleware(&mw_hits, struct {
        fn run(hits: *usize, r: *Request, res: *Response, next: *Next) !void {
            hits.* += 1;
            _ = try res.setHeader("X-Global", "yes");
            try next.call(r, res);
        }
    }.run);

    var observed_allow_buf: [64]u8 = undefined;
    var observed_allow_len: usize = 0;
    const Ctx = struct {
        allow_buf: *[64]u8,
        allow_len: *usize,
        saw_405_status: bool = false,
        fn notFound(_: *@This(), _: *Request, res: *Response) !void {
            _ = res.status(.not_found);
            try res.text("custom-404");
        }
        fn methodNotAllowed(self: *@This(), _: *Request, res: *Response) !void {
            self.saw_405_status = (res.status_code == .method_not_allowed);
            if (res.headers.get("Allow")) |allow| {
                @memcpy(self.allow_buf[0..allow.len], allow);
                self.allow_len.* = allow.len;
            }
            try res.text("custom-405");
        }
    };
    var ctx: Ctx = .{ .allow_buf = &observed_allow_buf, .allow_len = &observed_allow_len };

    var router = Router.init(gpa, .{
        .not_found = handler_mod.bind(&ctx, Ctx.notFound),
        .method_not_allowed = handler_mod.bind(&ctx, Ctx.methodNotAllowed),
    });
    defer router.deinit();

    try router.use(count_mw);
    try router.get("/only-get", handler_mod.handler(struct {
        fn run(_: *Request, res: *Response) !void {
            try res.text("ok");
        }
    }.run));

    var compiled = try router.compile();
    defer compiled.deinit();

    var in_r: std.Io.Reader = undefined;
    var out_buf: [512]u8 = undefined;
    var server: std.http.Server = undefined;
    var http_req: std.http.Server.Request = undefined;

    // Custom 404 passes through global middleware.
    {
        var out_w = std.Io.Writer.fixed(&out_buf);
        var req = try makeTestRequest("GET /secret-path HTTP/1.1\r\nHost: x\r\n\r\n", &server, &http_req, &out_w, &in_r);
        var res = Response.init(&out_w, req.version, req.method, true);
        try compiled.serveRequest(&req, &res, gpa);
        const written = out_w.buffered();
        try testing.expect(std.mem.startsWith(u8, written, "HTTP/1.1 404 Not Found\r\n"));
        try testing.expect(std.mem.find(u8, written, "X-Global: yes\r\n") != null);
        try testing.expect(std.mem.endsWith(u8, written, "custom-404"));
        try testing.expect(std.mem.find(u8, written, "secret-path") == null);
    }

    // Custom 405 observes pre-populated status and Allow header, and passes through global middleware.
    {
        var out_w = std.Io.Writer.fixed(&out_buf);
        var req = try makeTestRequest("POST /only-get HTTP/1.1\r\nHost: x\r\n\r\n", &server, &http_req, &out_w, &in_r);
        var res = Response.init(&out_w, req.version, req.method, true);
        try compiled.serveRequest(&req, &res, gpa);
        const written = out_w.buffered();
        try testing.expect(ctx.saw_405_status);
        try testing.expectEqualStrings("GET, HEAD", observed_allow_buf[0..observed_allow_len]);
        try testing.expect(std.mem.find(u8, written, "X-Global: yes\r\n") != null);
        try testing.expect(std.mem.endsWith(u8, written, "custom-405"));
    }

    try testing.expectEqual(@as(usize, 2), mw_hits);

    // Default 404 never echoes raw path.
    var def_router = Router.init(gpa, .{});
    defer def_router.deinit();
    var def_compiled = try def_router.compile();
    defer def_compiled.deinit();
    {
        var out_w = std.Io.Writer.fixed(&out_buf);
        var req = try makeTestRequest("GET /do-not-echo-me HTTP/1.1\r\nHost: x\r\n\r\n", &server, &http_req, &out_w, &in_r);
        var res = Response.init(&out_w, req.version, req.method, true);
        try def_compiled.serveRequest(&req, &res, gpa);
        const written = out_w.buffered();
        try testing.expect(std.mem.startsWith(u8, written, "HTTP/1.1 404 Not Found\r\n"));
        try testing.expect(std.mem.endsWith(u8, written, "Not Found\n"));
        try testing.expect(std.mem.find(u8, written, "do-not-echo-me") == null);
    }
}

test "T6: duplicate routes, malformed patterns, prefix joining, and Router.deinit safety" {
    const testing = std.testing;
    const gpa = testing.allocator;

    const ok_h = handler_mod.handler(struct {
        fn run(_: *Request, res: *Response) !void {
            try res.text("alive");
        }
    }.run);

    // Prefix joining cases.
    {
        const j1 = try joinPrefixes(gpa, "/api", "/users/{id}");
        defer gpa.free(j1);
        try testing.expectEqualStrings("/api/users/{id}", j1);

        const j2 = try joinPrefixes(gpa, "/api", "/");
        defer gpa.free(j2);
        try testing.expectEqualStrings("/api", j2);

        const j3 = try joinPrefixes(gpa, "/", "/health");
        defer gpa.free(j3);
        try testing.expectEqualStrings("/health", j3);

        const j4 = try joinPrefixes(gpa, "/", "/");
        defer gpa.free(j4);
        try testing.expectEqualStrings("/", j4);
    }

    var router = Router.init(gpa, .{});
    var router_alive = true;
    errdefer if (router_alive) router.deinit();

    // Malformed patterns.
    try testing.expectError(error.InvalidPattern, router.get("", ok_h));
    try testing.expectError(error.InvalidPattern, router.get("no-slash", ok_h));
    try testing.expectError(error.InvalidPattern, router.get("/users/{}", ok_h));
    try testing.expectError(error.InvalidPattern, router.get("/users/{unclosed", ok_h));
    try testing.expectError(error.InvalidPattern, router.get("/users/unopened}", ok_h));
    try testing.expectError(error.InvalidPattern, router.get("/users/pre{id}", ok_h));
    try testing.expectError(error.InvalidPattern, router.get("/files/*/extra", ok_h));
    try testing.expectError(error.InvalidPattern, router.get("/files/*.js", ok_h));
    try testing.expectError(error.InvalidPattern, router.get("/a?b=1", ok_h));
    try testing.expectError(error.TooManyParams, router.get("/{a}/{b}/{c}/{d}/{e}/{f}/{g}/{h}/{i}", ok_h));

    // Duplicate routes (exact, trailing slash normalized, conflicting param name).
    try router.get("/dup", ok_h);
    try testing.expectError(error.DuplicateRoute, router.get("/dup", ok_h));
    try testing.expectError(error.DuplicateRoute, router.get("/dup/", ok_h));
    try router.get("/items/{id}", ok_h);
    try testing.expectError(error.DuplicateRoute, router.get("/items/{slug}", ok_h));
    // Different method with a different param name at same normalized node is allowed.
    try router.post("/items/{slug}", ok_h);

    // Compile, destroy originating Router, and confirm CompiledRouter still works cleanly.
    const path_buf = try gpa.dupe(u8, "/dynamic/{name}");
    defer gpa.free(path_buf);
    try router.get(path_buf, ok_h);
    // Clobber source buffer after registration to ensure Router copied pattern strings.
    @memset(path_buf, 'X');

    var compiled = try router.compile();
    defer compiled.deinit();
    router.deinit();
    router_alive = false;

    var in_r: std.Io.Reader = undefined;
    var out_buf: [512]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var server: std.http.Server = undefined;
    var http_req: std.http.Server.Request = undefined;
    var req = try makeTestRequest("GET /dynamic/ok HTTP/1.1\r\nHost: x\r\n\r\n", &server, &http_req, &out_w, &in_r);
    var res = Response.init(&out_w, req.version, req.method, true);
    try compiled.serveRequest(&req, &res, gpa);

    try testing.expectEqualStrings("ok", req.params.get("name").?);
    try testing.expect(std.mem.endsWith(u8, out_w.buffered(), "\r\n\r\nalive"));

    // Uncaught error propagates out of serveRequest to the caller boundary.
    var err_router = Router.init(gpa, .{});
    defer err_router.deinit();
    try err_router.get("/boom", handler_mod.handler(struct {
        fn run(_: *Request, _: *Response) !void {
            return error.TopSecretDbError;
        }
    }.run));
    var err_compiled = try err_router.compile();
    defer err_compiled.deinit();
    {
        var out_w2 = std.Io.Writer.fixed(&out_buf);
        var req2 = try makeTestRequest("GET /boom HTTP/1.1\r\nHost: x\r\n\r\n", &server, &http_req, &out_w2, &in_r);
        var res2 = Response.init(&out_w2, req2.version, req2.method, true);
        try testing.expectError(error.TopSecretDbError, err_compiled.serveRequest(&req2, &res2, gpa));
        try testing.expect(!res2.headers_sent);
        try testing.expectEqual(@as(usize, 0), out_w2.buffered().len);
    }
}

test "T6: useFallback runs only on not_found after global middleware and supports short-circuit" {
    const testing = std.testing;
    const gpa = testing.allocator;

    const Rec = struct {
        buf: [128]u8 = undefined,
        len: usize = 0,
        fn push(self: *@This(), s: []const u8) void {
            if (self.len > 0) {
                self.buf[self.len] = ',';
                self.len += 1;
            }
            @memcpy(self.buf[self.len .. self.len + s.len], s);
            self.len += s.len;
        }
        fn text(self: *const @This()) []const u8 {
            return self.buf[0..self.len];
        }
        fn reset(self: *@This()) void {
            self.len = 0;
        }
    };
    var rec: Rec = .{};

    var router = Router.init(gpa, .{
        .not_found = handler_mod.bind(&rec, struct {
            fn run(r: *Rec, _: *Request, res: *Response) !void {
                r.push("404");
                _ = res.status(.not_found);
                try res.text("leaf-404");
            }
        }.run),
    });
    defer router.deinit();

    try router.use(handler_mod.bindMiddleware(&rec, struct {
        fn run(r: *Rec, req: *Request, res: *Response, next: *Next) !void {
            r.push("global");
            return next.call(req, res);
        }
    }.run));
    try router.useFallback(handler_mod.bindMiddleware(&rec, struct {
        fn run(r: *Rec, req: *Request, res: *Response, next: *Next) !void {
            r.push("fb1");
            if (std.mem.eql(u8, req.path, "/intercepted")) {
                return res.text("from-fb1");
            }
            return next.call(req, res);
        }
    }.run));
    try router.useFallback(handler_mod.bindMiddleware(&rec, struct {
        fn run(r: *Rec, req: *Request, res: *Response, next: *Next) !void {
            r.push("fb2");
            return next.call(req, res);
        }
    }.run));
    try router.get("/hit", handler_mod.bind(&rec, struct {
        fn run(r: *Rec, _: *Request, res: *Response) !void {
            r.push("hit");
            try res.text("ok");
        }
    }.run));

    var compiled = try router.compile();
    defer compiled.deinit();

    var in_r: std.Io.Reader = undefined;
    var out_buf: [512]u8 = undefined;
    var server: std.http.Server = undefined;
    var http_req: std.http.Server.Request = undefined;

    // Matched route skips fallback chain.
    {
        rec.reset();
        var out_w = std.Io.Writer.fixed(&out_buf);
        var req = try makeTestRequest("GET /hit HTTP/1.1\r\nHost: x\r\n\r\n", &server, &http_req, &out_w, &in_r);
        var res = Response.init(&out_w, req.version, req.method, true);
        try compiled.serveRequest(&req, &res, gpa);
        try testing.expectEqualStrings("global,hit", rec.text());
    }

    // 405 skips fallback chain.
    {
        rec.reset();
        var out_w = std.Io.Writer.fixed(&out_buf);
        var req = try makeTestRequest("POST /hit HTTP/1.1\r\nHost: x\r\n\r\n", &server, &http_req, &out_w, &in_r);
        var res = Response.init(&out_w, req.version, req.method, true);
        try compiled.serveRequest(&req, &res, gpa);
        try testing.expectEqualStrings("global", rec.text());
        try testing.expectEqual(std.http.Status.method_not_allowed, res.status_code);
    }

    // Miss runs [global, fb1, fb2, 404].
    {
        rec.reset();
        var out_w = std.Io.Writer.fixed(&out_buf);
        var req = try makeTestRequest("GET /miss HTTP/1.1\r\nHost: x\r\n\r\n", &server, &http_req, &out_w, &in_r);
        var res = Response.init(&out_w, req.version, req.method, true);
        try compiled.serveRequest(&req, &res, gpa);
        try testing.expectEqualStrings("global,fb1,fb2,404", rec.text());
    }

    // Short-circuit in fb1 skips fb2 and 404.
    {
        rec.reset();
        var out_w = std.Io.Writer.fixed(&out_buf);
        var req = try makeTestRequest("GET /intercepted HTTP/1.1\r\nHost: x\r\n\r\n", &server, &http_req, &out_w, &in_r);
        var res = Response.init(&out_w, req.version, req.method, true);
        try compiled.serveRequest(&req, &res, gpa);
        try testing.expectEqualStrings("global,fb1", rec.text());
        try testing.expect(std.mem.endsWith(u8, out_w.buffered(), "from-fb1"));
    }
}
