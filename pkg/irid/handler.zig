//! Type-erased HTTP handlers, middleware, and comptime binding adapters.

const std = @import("std");
const http_io = @import("http_io.zig");

pub const Request = http_io.Request;
pub const Response = http_io.Response;

pub const Handler = struct {
    /// Type-erased context pointer. Stored as `?*anyopaque` (not `?*const anyopaque`)
    /// because Zig 0.17.1 optimizes away mutations made through `@constCast` of a
    /// `*const anyopaque` parameter in `ReleaseFast`/`ReleaseSmall`.
    /// Callers remain strictly const-safe via `bind` compile-time checks:
    /// a `*const T` pointer is only ever cast back to `*const T`.
    ctx: ?*anyopaque = null,
    call: *const fn (
        ctx: ?*anyopaque,
        req: *Request,
        res: *Response,
        arena: std.mem.Allocator,
    ) anyerror!void,
};

pub const Middleware = struct {
    /// See `Handler.ctx` for why this is `?*anyopaque`.
    ctx: ?*anyopaque = null,
    call: *const fn (
        ctx: ?*anyopaque,
        req: *Request,
        res: *Response,
        next: *Next,
    ) anyerror!void,
};

pub const Next = struct {
    /// Internal pipeline state; do not mutate directly.
    middlewares: []const Middleware,
    /// Internal pipeline state; do not mutate directly.
    handler: Handler,
    /// Internal pipeline state; do not mutate directly.
    index: usize = 0,
    /// Internal per-request arena storage; read via `allocator()`.
    arena: std.mem.Allocator,

    pub fn allocator(self: *const Next) std.mem.Allocator {
        return self.arena;
    }

    pub fn call(self: *Next, req: *Request, res: *Response) anyerror!void {
        if (self.index < self.middlewares.len) {
            const mw = self.middlewares[self.index];
            self.index += 1;
            return mw.call(mw.ctx, req, res, self);
        }
        return self.handler.call(self.handler.ctx, req, res, self.arena);
    }
};

/// Wraps a stateless handler function.
///
/// Accepted signatures:
/// - `fn (*Request, *Response) void` / `E!void`
/// - `fn (*Request, *Response, std.mem.Allocator) void` / `E!void`
pub fn handler(comptime func: anytype) Handler {
    const fn_info = validateFn(@TypeOf(func), "handler");
    _ = validateReturnVoid(fn_info.return_type, "handler");

    if (fn_info.param_types.len != 2 and fn_info.param_types.len != 3) {
        @compileError("handler expects 2 or 3 parameters: (*Request, *Response[, std.mem.Allocator])");
    }
    if (fn_info.param_types[0] != *Request) {
        @compileError("handler parameter 0 must be *Request");
    }
    if (fn_info.param_types[1] != *Response) {
        @compileError("handler parameter 1 must be *Response");
    }
    const use_arena = (fn_info.param_types.len == 3);
    if (use_arena and fn_info.param_types[2] != std.mem.Allocator) {
        @compileError("handler parameter 2 must be std.mem.Allocator");
    }

    const Wrapper = struct {
        fn call(
            _: ?*anyopaque,
            req: *Request,
            res: *Response,
            arena: std.mem.Allocator,
        ) anyerror!void {
            const info = comptime validateFn(@TypeOf(func), "handler");
            const returns_err = comptime validateReturnVoid(info.return_type, "handler");
            const wants_arena = comptime (info.param_types.len == 3);
            if (wants_arena) {
                if (returns_err) return func(req, res, arena);
                func(req, res, arena);
            } else {
                if (returns_err) return func(req, res);
                func(req, res);
            }
        }
    };

    return .{ .ctx = null, .call = Wrapper.call };
}

/// Binds a stateful context pointer to a handler function.
///
/// Accepted signatures:
/// - `fn (Ptr, *Request, *Response) void` / `E!void`
/// - `fn (Ptr, *Request, *Response, std.mem.Allocator) void` / `E!void`
///
/// `ptr` must be a single-item pointer (`*T` or `*const T`). Passing `*const T`
/// to a function expecting `*T` is rejected at compile time.
///
/// LIFETIME: the pointed-to object must outlive any `CompiledRouter` and `Server`
/// that invokes the returned `Handler`. Do not pass the address of a local
/// variable from a builder function that returns `CompiledRouter`.
pub fn bind(ptr: anytype, comptime func: anytype) Handler {
    const CallerPtr = @TypeOf(ptr);
    const fn_info = validateFn(@TypeOf(func), "bind");
    _ = validateReturnVoid(fn_info.return_type, "bind");

    if (fn_info.param_types.len != 3 and fn_info.param_types.len != 4) {
        @compileError("bind expects 3 or 4 parameters: (Ptr, *Request, *Response[, std.mem.Allocator])");
    }
    const ParamPtr = fn_info.param_types[0] orelse @compileError("bind parameter 0 must be a concrete pointer type");
    const T = validateBoundPtr(CallerPtr, ParamPtr, "bind");

    if (fn_info.param_types[1] != *Request) {
        @compileError("bind parameter 1 must be *Request");
    }
    if (fn_info.param_types[2] != *Response) {
        @compileError("bind parameter 2 must be *Response");
    }
    const use_arena = (fn_info.param_types.len == 4);
    if (use_arena and fn_info.param_types[3] != std.mem.Allocator) {
        @compileError("bind parameter 3 must be std.mem.Allocator");
    }

    const Wrapper = struct {
        fn call(
            raw_ctx: ?*anyopaque,
            req: *Request,
            res: *Response,
            arena: std.mem.Allocator,
        ) anyerror!void {
            const info = comptime validateFn(@TypeOf(func), "bind");
            const returns_err = comptime validateReturnVoid(info.return_type, "bind");
            const wants_arena = comptime (info.param_types.len == 4);
            const self = castContext(ParamPtr, raw_ctx);
            if (wants_arena) {
                if (returns_err) return func(self, req, res, arena);
                func(self, req, res, arena);
            } else {
                if (returns_err) return func(self, req, res);
                func(self, req, res);
            }
        }
    };

    return .{
        .ctx = eraseContext(CallerPtr, T, ptr),
        .call = Wrapper.call,
    };
}

/// Wraps a stateless middleware function: `fn (*Request, *Response, *Next) void | E!void`.
pub fn middleware(comptime func: anytype) Middleware {
    const fn_info = validateFn(@TypeOf(func), "middleware");
    _ = validateReturnVoid(fn_info.return_type, "middleware");

    if (fn_info.param_types.len != 3) {
        @compileError("middleware expects 3 parameters: (*Request, *Response, *Next)");
    }
    if (fn_info.param_types[0] != *Request) {
        @compileError("middleware parameter 0 must be *Request");
    }
    if (fn_info.param_types[1] != *Response) {
        @compileError("middleware parameter 1 must be *Response");
    }
    if (fn_info.param_types[2] != *Next) {
        @compileError("middleware parameter 2 must be *Next");
    }

    const Wrapper = struct {
        fn call(
            _: ?*anyopaque,
            req: *Request,
            res: *Response,
            next: *Next,
        ) anyerror!void {
            const info = comptime validateFn(@TypeOf(func), "middleware");
            const returns_err = comptime validateReturnVoid(info.return_type, "middleware");
            if (returns_err) return func(req, res, next);
            func(req, res, next);
        }
    };

    return .{ .ctx = null, .call = Wrapper.call };
}

/// Binds a stateful context pointer to a middleware function:
/// `fn (Ptr, *Request, *Response, *Next) void | E!void`.
///
/// LIFETIME: the pointed-to object must outlive any `CompiledRouter` and `Server`
/// that invokes the returned `Middleware`. Do not pass the address of a local
/// variable from a builder function that returns `CompiledRouter`.
pub fn bindMiddleware(ptr: anytype, comptime func: anytype) Middleware {
    const CallerPtr = @TypeOf(ptr);
    const fn_info = validateFn(@TypeOf(func), "bindMiddleware");
    _ = validateReturnVoid(fn_info.return_type, "bindMiddleware");

    if (fn_info.param_types.len != 4) {
        @compileError("bindMiddleware expects 4 parameters: (Ptr, *Request, *Response, *Next)");
    }
    const ParamPtr = fn_info.param_types[0] orelse @compileError("bindMiddleware parameter 0 must be a concrete pointer type");
    const T = validateBoundPtr(CallerPtr, ParamPtr, "bindMiddleware");

    if (fn_info.param_types[1] != *Request) {
        @compileError("bindMiddleware parameter 1 must be *Request");
    }
    if (fn_info.param_types[2] != *Response) {
        @compileError("bindMiddleware parameter 2 must be *Response");
    }
    if (fn_info.param_types[3] != *Next) {
        @compileError("bindMiddleware parameter 3 must be *Next");
    }

    const Wrapper = struct {
        fn call(
            raw_ctx: ?*anyopaque,
            req: *Request,
            res: *Response,
            next: *Next,
        ) anyerror!void {
            const info = comptime validateFn(@TypeOf(func), "bindMiddleware");
            const returns_err = comptime validateReturnVoid(info.return_type, "bindMiddleware");
            const self = castContext(ParamPtr, raw_ctx);
            if (returns_err) return func(self, req, res, next);
            func(self, req, res, next);
        }
    };

    return .{
        .ctx = eraseContext(CallerPtr, T, ptr),
        .call = Wrapper.call,
    };
}

fn validateFn(comptime Fn: type, comptime label: []const u8) std.lang.Type.Fn {
    return switch (@typeInfo(Fn)) {
        .@"fn" => |info| info,
        else => @compileError(label ++ " expects a function"),
    };
}

fn validateReturnVoid(comptime ret: ?type, comptime label: []const u8) bool {
    const R = ret orelse @compileError(label ++ " function must return void or !void");
    if (R == void) return false;
    return switch (@typeInfo(R)) {
        .error_union => |eu| if (eu.payload == void)
            true
        else
            @compileError(label ++ " error union payload must be void"),
        else => @compileError(label ++ " function must return void or !void"),
    };
}

fn validateBoundPtr(
    comptime CallerPtr: type,
    comptime ParamPtr: type,
    comptime label: []const u8,
) type {
    const caller_info = switch (@typeInfo(CallerPtr)) {
        .pointer => |p| if (p.size == .one) p else @compileError(label ++ " ptr must be a single-item pointer (*T or *const T)"),
        else => @compileError(label ++ " ptr must be a single-item pointer (*T or *const T)"),
    };
    const param_info = switch (@typeInfo(ParamPtr)) {
        .pointer => |p| if (p.size == .one) p else @compileError(label ++ " parameter 0 must be a single-item pointer (*T or *const T)"),
        else => @compileError(label ++ " parameter 0 must be a single-item pointer (*T or *const T)"),
    };
    if (caller_info.child != param_info.child) {
        @compileError(label ++ " pointer type mismatch between ptr and function parameter 0");
    }
    if (caller_info.attrs.@"const" and !param_info.attrs.@"const") {
        @compileError(label ++ " cannot bind *const T to a function expecting mutable *T");
    }
    return caller_info.child;
}

fn eraseContext(comptime CallerPtr: type, comptime T: type, ptr: CallerPtr) ?*anyopaque {
    if (@sizeOf(T) == 0) return null;
    const info = @typeInfo(CallerPtr).pointer;
    if (info.attrs.@"const") {
        // Safe: `validateBoundPtr` guarantees this pointer is only cast back to `*const T`.
        return @ptrCast(@constCast(ptr));
    }
    return @ptrCast(ptr);
}

fn castContext(comptime ParamPtr: type, raw: ?*anyopaque) ParamPtr {
    const info = @typeInfo(ParamPtr).pointer;
    const T = info.child;
    if (@sizeOf(T) == 0) {
        const align_bytes = comptime if (@alignOf(T) == 0) 1 else @alignOf(T);
        return @ptrFromInt(align_bytes);
    }
    const non_null = raw.?;
    return @ptrCast(@alignCast(non_null));
}

test "T3: stateless handlers, bound contexts, ZST, arena, and middleware chain" {
    const testing = std.testing;

    const raw = "GET /ping HTTP/1.1\r\nHost: x\r\n\r\n";
    var in_r = std.Io.Reader.fixed(raw);
    var out_buf: [512]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    var server: std.http.Server = .init(&in_r, &out_w);
    var http_req = try server.receiveHead();

    var req = Request.init(&http_req, 64);

    // 1. Stateless 2-arg void handler
    const h_void = handler(struct {
        fn run(_: *Request, res: *Response) void {
            _ = res.status(.created);
        }
    }.run);
    {
        var res = Response.init(&out_w, req.version, req.method, true);
        try h_void.call(h_void.ctx, &req, &res, testing.allocator);
        try testing.expectEqual(std.http.Status.created, res.status_code);
    }

    // 2. Stateless 2-arg !void handler
    const h_err = handler(struct {
        fn run(_: *Request, res: *Response) !void {
            _ = try res.setHeader("X-Err", "no");
        }
    }.run);
    {
        var res = Response.init(&out_w, req.version, req.method, true);
        try h_err.call(h_err.ctx, &req, &res, testing.allocator);
        try testing.expectEqualStrings("no", res.headers.get("X-Err").?);
    }

    // 3. Stateless 3-arg handler using explicit arena
    const h_arena = handler(struct {
        fn run(_: *Request, res: *Response, arena: std.mem.Allocator) !void {
            const msg = try std.fmt.allocPrint(arena, "hi-{s}", .{"arena"});
            try res.text(msg);
        }
    }.run);
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        var res = Response.init(&out_w, req.version, req.method, true);
        try h_arena.call(h_arena.ctx, &req, &res, arena_state.allocator());
        try testing.expect(std.mem.endsWith(u8, out_w.buffered(), "hi-arena"));
    }

    // 4. bind with *Svc (mutable), *const Svc (read-only), and *Svc -> fn (*const Svc, ...)
    const Svc = struct {
        count: usize = 0,
        fn inc(self: *@This(), _: *Request, res: *Response) !void {
            self.count += 1;
            _ = try res.setHeader("X-Count", "inc");
        }
        fn read(self: *const @This(), _: *Request, res: *Response, arena: std.mem.Allocator) !void {
            const s = try std.fmt.allocPrint(arena, "{d}", .{self.count});
            _ = try res.setHeader("X-Read", s);
        }
    };
    var svc: Svc = .{};
    const h_mut = bind(&svc, Svc.inc);
    const h_mut_as_const = bind(&svc, Svc.read);
    const const_svc: Svc = .{ .count = 7 };
    const h_const = bind(&const_svc, Svc.read);
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();

        var res = Response.init(&out_w, req.version, req.method, true);
        try h_mut.call(h_mut.ctx, &req, &res, arena_state.allocator());
        try testing.expectEqual(@as(usize, 1), svc.count);

        try h_mut_as_const.call(h_mut_as_const.ctx, &req, &res, arena_state.allocator());
        try testing.expectEqualStrings("1", res.headers.get("X-Read").?);

        try h_const.call(h_const.ctx, &req, &res, arena_state.allocator());
        try testing.expectEqualStrings("7", res.headers.get("X-Read").?);
    }

    // 5. ZST context binding
    const Zst = struct {
        fn call(_: *@This(), _: *Request, res: *Response) void {
            _ = res.status(.accepted);
        }
        fn callConst(_: *const @This(), _: *Request, res: *Response) void {
            _ = res.status(.ok);
        }
    };
    var zst: Zst = .{};
    const h_zst = bind(&zst, Zst.call);
    const h_zst_const = bind(@as(*const Zst, &zst), Zst.callConst);
    {
        var res = Response.init(&out_w, req.version, req.method, true);
        try h_zst.call(h_zst.ctx, &req, &res, testing.allocator);
        try testing.expectEqual(std.http.Status.accepted, res.status_code);
        try h_zst_const.call(h_zst_const.ctx, &req, &res, testing.allocator);
        try testing.expectEqual(std.http.Status.ok, res.status_code);
    }

    // 6. Middleware + bindMiddleware ordering (before -> next -> after)
    const Trace = struct {
        events: [5]u8 = undefined,
        len: usize = 0,
        fn push(self: *@This(), tag: u8) void {
            self.events[self.len] = tag;
            self.len += 1;
        }
        fn mw(self: *@This(), r: *Request, res: *Response, next: *Next) !void {
            self.push('B');
            try next.call(r, res);
            self.push('D');
        }
        fn leaf(self: *@This(), _: *Request, _: *Response) void {
            self.push('C');
        }
    };
    var trace: Trace = .{};
    const mws = [_]Middleware{
        middleware(struct {
            fn call(r: *Request, res: *Response, next: *Next) !void {
                _ = try res.setHeader("X-MW1", "before");
                try next.call(r, res);
                _ = try res.setHeader("X-MW1-After", "after");
            }
        }.call),
        bindMiddleware(&trace, Trace.mw),
    };
    {
        var res = Response.init(&out_w, req.version, req.method, true);
        var next: Next = .{
            .middlewares = &mws,
            .handler = bind(&trace, Trace.leaf),
            .arena = testing.allocator,
        };
        try next.call(&req, &res);
        try testing.expectEqualStrings("BCD", trace.events[0..trace.len]);
        try testing.expectEqualStrings("before", res.headers.get("X-MW1").?);
        try testing.expectEqualStrings("after", res.headers.get("X-MW1-After").?);
    }

    // 7. Short-circuit middleware stops chain before leaf handler runs
    var hit_leaf = false;
    const stop_mws = [_]Middleware{
        middleware(struct {
            fn call(_: *Request, res: *Response, _: *Next) !void {
                _ = res.status(.unauthorized);
            }
        }.call),
    };
    const leaf_flag = bind(&hit_leaf, struct {
        fn call(flag: *bool, _: *Request, _: *Response) void {
            flag.* = true;
        }
    }.call);
    {
        var res = Response.init(&out_w, req.version, req.method, true);
        var next: Next = .{
            .middlewares = &stop_mws,
            .handler = leaf_flag,
            .arena = testing.allocator,
        };
        try next.call(&req, &res);
        try testing.expect(!hit_leaf);
        try testing.expectEqual(std.http.Status.unauthorized, res.status_code);
    }
}
