//! `irid` — minimal, zero-dependency HTTP/1.x server library for Zig 0.17.1.

// ---------------------------------------------------------------------------
// Core
// ---------------------------------------------------------------------------

pub const header = @import("header.zig");
pub const path = @import("path.zig");
pub const http_io = @import("http_io.zig");
const handler_mod = @import("handler.zig");
const router_mod = @import("Router.zig");
const server_mod = @import("Server.zig");

pub const Request = http_io.Request;
pub const Response = http_io.Response;
pub const ResponseError = http_io.ResponseError;

pub const Header = header.Header;
pub const HeaderList = header.HeaderList;
pub const HeaderError = header.HeaderError;
pub const Params = path.Params;

pub const Handler = handler_mod.Handler;
pub const Middleware = handler_mod.Middleware;
pub const Next = handler_mod.Next;
pub const handler = handler_mod.handler;
pub const bind = handler_mod.bind;
pub const middleware = handler_mod.middleware;
pub const bindMiddleware = handler_mod.bindMiddleware;

pub const Router = router_mod.Router;
pub const Group = router_mod.Group;
pub const CompiledRouter = router_mod.CompiledRouter;
pub const RouterOptions = router_mod.RouterOptions;
pub const RouterError = router_mod.RouterError;
pub const MatchResult = router_mod.MatchResult;
pub const MethodSet = router_mod.MethodSet;

pub const Server = server_mod.Server;
pub const ServerConfig = server_mod.ServerConfig;
pub const ConfigError = server_mod.ConfigError;

// ---------------------------------------------------------------------------
// Defaults
// ---------------------------------------------------------------------------

pub const defaults = @import("defaults.zig");

// ---------------------------------------------------------------------------
// Extensions
// ---------------------------------------------------------------------------

pub const mime = @import("mime.zig");
pub const static = @import("static.zig");
pub const middlewares = @import("middleware.zig");
pub const testing = @import("testing.zig");

pub const MimeEntry = mime.MimeEntry;
pub const MimeTable = mime.MimeTable;

pub const StaticConfig = static.StaticConfig;
pub const CacheRule = static.CacheRule;
pub const AssetEntry = static.AssetEntry;
pub const AssetIndex = static.AssetIndex;
pub const AssetStore = static.AssetStore;
pub const ServeOutcome = static.ServeOutcome;

// ---------------------------------------------------------------------------
// Compat (temporary Zig 0.17.1 stdlib workarounds)
// ---------------------------------------------------------------------------

pub const compat = struct {
    pub const http_write = @import("compat/http_write.zig");
    pub const Framing = http_write.Framing;
    pub const io_deadline = @import("compat/io_deadline.zig");
};

test {
    _ = header;
    _ = path;
    _ = mime;
    _ = http_io;
    _ = handler_mod;
    _ = defaults;
    _ = router_mod;
    _ = middlewares;
    _ = static;
    _ = testing;
    _ = server_mod;
    _ = compat.http_write;
    _ = compat.io_deadline;
}
