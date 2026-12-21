//! Static asset index, atomic snapshot hot-swap store, and pure HTTP serving.

const std = @import("std");
const path_mod = @import("path.zig");
const mime = @import("mime.zig");
const http_io = @import("http_io.zig");
const handler_mod = @import("handler.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;
const max_norm_path_bytes = 4096;

/// Prefix-based `Cache-Control` rule matched against canonical URL paths.
pub const CacheRule = struct {
    prefix: []const u8,
    cache_control: []const u8,
};

/// Configuration for building an immutable `AssetIndex`.
///
/// Defaults are deliberately empty/neutral: no built-in MIME whitelist,
/// no extension blacklist, and no hardcoded cache prefixes or TTLs.
pub const StaticConfig = struct {
    mime_table: mime.MimeTable = .{},
    index_file: ?[]const u8 = "index.html",
    default_cache_control: ?[]const u8 = null,
    cache_rules: []const CacheRule = &.{},
    max_file_in_memory_bytes: usize = 64 * 1024,
    max_total_in_memory_bytes: usize = 16 * 1024 * 1024,
    require_html_accept: bool = true,
};

pub const AssetEntry = struct {
    /// Relative path under `AssetIndex.root_dir`; slices into the map key.
    rel_path: []const u8,
    content_type: []const u8,
    /// Strong quoted ETag (`"` + 32 lowercase hex chars from SHA-256[0..16] + `"`).
    etag: [34]u8,
    cache_control: ?[]const u8,
    size: u64,
    /// Cached file body when within both per-file and total memory budgets.
    body: ?[]u8,
};

/// Reference-counted immutable snapshot of indexed static assets.
pub const AssetIndex = struct {
    allocator: std.mem.Allocator,
    root_dir: std.Io.Dir,
    entries: std.StringHashMapUnmanaged(AssetEntry) = .empty,
    index_file: ?[]const u8 = null,
    /// Slices into a key stored in `entries` when `index_file` exists at root.
    index_url_path: ?[]const u8 = null,
    require_html_accept: bool,
    ref_count: std.atomic.Value(usize),

    /// Walks `root_path` and builds an immutable snapshot of regular files
    /// matching `config.mime_table`.
    ///
    /// Opening `root_path` itself follows symlinks (supporting symlinked release
    /// directories such as `/data/content/current -> release-xxx` and macOS `/tmp`).
    /// All child directories and files inside `root_dir` are strictly opened with
    /// `follow_symlinks = false` (and `resolve_beneath = true` for regular files).
    pub fn build(
        allocator: std.mem.Allocator,
        io: std.Io,
        root_path: []const u8,
        config: StaticConfig,
    ) !*AssetIndex {
        var root_dir = if (std.fs.path.isAbsolute(root_path))
            try std.Io.Dir.openDirAbsolute(io, root_path, .{ .iterate = true, .follow_symlinks = true })
        else
            try std.Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true, .follow_symlinks = true });
        errdefer root_dir.close(io);

        var entries: std.StringHashMapUnmanaged(AssetEntry) = .empty;
        errdefer freeEntries(allocator, &entries);

        var stack: std.ArrayList(WalkFrame) = .empty;
        defer {
            for (stack.items) |*frame| {
                if (frame.owned) {
                    frame.dir.close(io);
                    allocator.free(frame.rel_prefix);
                }
            }
            stack.deinit(allocator);
        }

        try stack.append(allocator, .{
            .dir = root_dir,
            .rel_prefix = &.{},
            .owned = false,
            .iter = root_dir.iterate(),
        });

        var total_in_memory: usize = 0;

        while (stack.items.len > 0) {
            const top_idx = stack.items.len - 1;
            const maybe_entry = try stack.items[top_idx].iter.next(io);
            const dir_entry = maybe_entry orelse {
                var finished = stack.pop().?;
                if (finished.owned) {
                    finished.dir.close(io);
                    allocator.free(finished.rel_prefix);
                }
                continue;
            };

            switch (dir_entry.kind) {
                .directory => {
                    const parent_dir = stack.items[top_idx].dir;
                    const parent_prefix = stack.items[top_idx].rel_prefix;

                    const child_prefix = try joinRelPath(allocator, parent_prefix, dir_entry.name);
                    errdefer allocator.free(child_prefix);

                    var child_dir = try parent_dir.openDir(io, dir_entry.name, .{
                        .iterate = true,
                        .follow_symlinks = false,
                    });
                    errdefer child_dir.close(io);

                    try stack.append(allocator, .{
                        .dir = child_dir,
                        .rel_prefix = child_prefix,
                        .owned = true,
                        .iter = child_dir.iterateAssumeFirstIteration(),
                    });
                },
                .file => {
                    const ct = config.mime_table.lookup(dir_entry.name) orelse continue;

                    const parent_dir = stack.items[top_idx].dir;
                    const parent_prefix = stack.items[top_idx].rel_prefix;

                    const hashed = try readAndHashFile(
                        allocator,
                        io,
                        parent_dir,
                        dir_entry.name,
                        config.max_file_in_memory_bytes,
                        config.max_total_in_memory_bytes -| total_in_memory,
                    );
                    errdefer if (hashed.body) |b| allocator.free(b);

                    const url_path = try joinUrlPath(allocator, parent_prefix, dir_entry.name);
                    errdefer allocator.free(url_path);

                    const content_type = try allocator.dupe(u8, ct);
                    errdefer allocator.free(content_type);

                    const cache_control = if (selectCacheControl(url_path, config)) |cc|
                        try allocator.dupe(u8, cc)
                    else
                        null;
                    errdefer if (cache_control) |cc| allocator.free(cc);

                    try entries.putNoClobber(allocator, url_path, .{
                        .rel_path = url_path[1..],
                        .content_type = content_type,
                        .etag = hashed.etag,
                        .cache_control = cache_control,
                        .size = hashed.size,
                        .body = hashed.body,
                    });

                    if (hashed.body) |b| {
                        total_in_memory += b.len;
                    }
                },
                // Skip symlinks and all non-regular filesystem entries.
                else => continue,
            }
        }

        var index_file: ?[]const u8 = null;
        errdefer if (index_file) |f| allocator.free(f);
        var index_url_path: ?[]const u8 = null;

        if (config.index_file) |raw_index| {
            const trimmed = std.mem.trimStart(u8, raw_index, "/");
            if (trimmed.len > 0) {
                index_file = try allocator.dupe(u8, trimmed);
                const root_candidate = try joinUrlPath(allocator, &.{}, trimmed);
                defer allocator.free(root_candidate);
                index_url_path = entries.getKey(root_candidate);
            }
        }

        const self = try allocator.create(AssetIndex);
        self.* = .{
            .allocator = allocator,
            .root_dir = root_dir,
            .entries = entries,
            .index_file = index_file,
            .index_url_path = index_url_path,
            .require_html_accept = config.require_html_accept,
            .ref_count = .init(1),
        };
        return self;
    }

    /// Increments the reference count. Must be called only while holding
    /// `AssetStore.mutex`.
    pub fn ref(self: *AssetIndex) void {
        _ = self.ref_count.fetchAdd(1, .monotonic);
    }

    /// Decrements the reference count and frees all resources when it hits zero.
    pub fn unref(self: *AssetIndex, io: std.Io) void {
        if (self.ref_count.fetchSub(1, .acq_rel) == 1) {
            const allocator = self.allocator;
            freeEntries(allocator, &self.entries);
            if (self.index_file) |f| allocator.free(f);
            self.root_dir.close(io);
            allocator.destroy(self);
        }
    }
};

/// Outcome returned by `AssetStore.tryServePath`.
pub const ServeOutcome = enum {
    served,
    method_not_allowed,
    not_found,
};

/// Thread-safe holder for hot-swappable immutable `AssetIndex` snapshots.
///
/// Directory index lookup requires a trailing slash (e.g., `/sub/` resolves
/// `/sub/index.html`, whereas `/sub` returns `404`).
pub const AssetStore = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    current: ?*AssetIndex,

    /// Takes ownership of `initial`'s initial reference count.
    pub fn init(io: std.Io, initial: *AssetIndex) AssetStore {
        return .{
            .io = io,
            .current = initial,
        };
    }

    /// Releases the currently held snapshot outside the lock.
    pub fn deinit(self: *AssetStore) void {
        self.mutex.lockUncancelable(self.io);
        const old = self.current;
        self.current = null;
        self.mutex.unlock(self.io);

        if (old) |idx| idx.unref(self.io);
    }

    /// Atomically replaces the active snapshot with `next` (taking ownership of
    /// `next`'s initial reference) and releases the previous snapshot outside
    /// the lock.
    pub fn swap(self: *AssetStore, next: *AssetIndex) void {
        self.mutex.lockUncancelable(self.io);
        const old = self.current;
        self.current = next;
        self.mutex.unlock(self.io);

        if (old) |idx| idx.unref(self.io);
    }

    /// Acquires a retained reference to the current snapshot.
    /// Caller must release it with `defer idx.unref(self.io)`.
    pub fn acquire(self: *AssetStore) *AssetIndex {
        self.mutex.lockUncancelable(self.io);
        const idx = self.current.?;
        idx.ref();
        self.mutex.unlock(self.io);
        return idx;
    }

    /// Attempts to serve `raw_path` without writing anything on `.not_found` or
    /// `.method_not_allowed`. Callers can compose this with fallback handlers.
    pub fn tryServePath(
        self: *AssetStore,
        raw_path: []const u8,
        req: *http_io.Request,
        res: *http_io.Response,
    ) anyerror!ServeOutcome {
        var norm_buf: [max_norm_path_bytes]u8 = undefined;
        const norm_path = path_mod.normalizeStaticPath(raw_path, &norm_buf) catch return .not_found;

        const idx = self.acquire();
        defer idx.unref(self.io);

        const entry = lookupEntry(idx, norm_path) orelse return .not_found;
        if (req.method != .GET and req.method != .HEAD) return .method_not_allowed;

        try serveEntry(idx, self.io, entry, req, res);
        return .served;
    }

    /// Serves a static asset by `req.path`. Returns `405` + `Allow: GET, HEAD`
    /// only when the asset exists and the method is unsupported; otherwise `404`.
    pub fn serve(self: *AssetStore, req: *http_io.Request, res: *http_io.Response) anyerror!void {
        switch (try self.tryServePath(req.path, req, res)) {
            .served => {},
            .method_not_allowed => try writeMethodNotAllowed(res),
            .not_found => try writeNotFound(res),
        }
    }

    /// Serves a static asset relative to the matched trailing wildcard parameter
    /// (for prefix-mounted routes such as `r.get("/blog/*", irid.bind(&store, AssetStore.serveWildcard))`).
    pub fn serveWildcard(self: *AssetStore, req: *http_io.Request, res: *http_io.Response) anyerror!void {
        const tail = req.params.wildcard() orelse "";
        var rel_buf: [max_norm_path_bytes]u8 = undefined;
        if (tail.len + 1 > rel_buf.len) return writeNotFound(res);
        rel_buf[0] = '/';
        @memcpy(rel_buf[1 .. 1 + tail.len], tail);
        switch (try self.tryServePath(rel_buf[0 .. 1 + tail.len], req, res)) {
            .served => {},
            .method_not_allowed => try writeMethodNotAllowed(res),
            .not_found => try writeNotFound(res),
        }
    }

    /// Fallback middleware for `Router.useFallback`: serves matching static files
    /// (or `405` when the file exists with a non-`GET`/`HEAD` method), and delegates
    /// misses to `next.call`.
    ///
    /// LIFETIME: `self` must outlive any `CompiledRouter` and `Server` using this middleware.
    pub fn serveMiddleware(self: *AssetStore) handler_mod.Middleware {
        return handler_mod.bindMiddleware(self, struct {
            fn call(store: *AssetStore, req: *http_io.Request, res: *http_io.Response, next: *handler_mod.Next) anyerror!void {
                switch (try store.tryServePath(req.path, req, res)) {
                    .served => return,
                    .method_not_allowed => return writeMethodNotAllowed(res),
                    .not_found => return next.call(req, res),
                }
            }
        }.call);
    }

    /// Fallback middleware for `Router.useFallback`: serves the root `index_file`
    /// only for `GET`/`HEAD` requests (and `Accept` containing exact media-range
    /// token `text/html` when `require_html_accept` is enabled); otherwise delegates
    /// to `next.call`.
    ///
    /// LIFETIME: `self` must outlive any `CompiledRouter` and `Server` using this middleware.
    pub fn spaFallbackMiddleware(self: *AssetStore) handler_mod.Middleware {
        return handler_mod.bindMiddleware(self, struct {
            fn call(store: *AssetStore, req: *http_io.Request, res: *http_io.Response, next: *handler_mod.Next) anyerror!void {
                if (try store.tryServeSpaFallback(req, res)) return;
                return next.call(req, res);
            }
        }.call);
    }

    /// Pure HTTP SPA fallback handler: serves the root `index_file` only for
    /// `GET`/`HEAD` requests (and, when `require_html_accept` is enabled, only
    /// when `Accept` contains the exact media-range token `text/html`).
    pub fn serveSpaFallback(self: *AssetStore, req: *http_io.Request, res: *http_io.Response) anyerror!void {
        if (try self.tryServeSpaFallback(req, res)) return;
        return writeNotFound(res);
    }

    /// Attempts to serve the root `index_file` for `GET`/`HEAD` requests (and,
    /// when `require_html_accept` is enabled, only when `Accept` contains the
    /// exact media-range token `text/html`). Returns `false` without writing
    /// anything when conditions are not met, symmetric with `tryServePath`.
    pub fn tryServeSpaFallback(self: *AssetStore, req: *http_io.Request, res: *http_io.Response) anyerror!bool {
        if (req.method != .GET and req.method != .HEAD) return false;

        const idx = self.acquire();
        defer idx.unref(self.io);

        if (idx.require_html_accept) {
            const accept = req.header("accept") orelse return false;
            if (!acceptsTextHtml(accept)) return false;
        }

        const index_url = idx.index_url_path orelse return false;
        const entry = idx.entries.getPtr(index_url) orelse return false;
        try serveEntry(idx, self.io, entry, req, res);
        return true;
    }
};

fn writeNotFound(res: *http_io.Response) anyerror!void {
    _ = res.status(.not_found);
    return res.text("Not Found\n");
}

fn writeMethodNotAllowed(res: *http_io.Response) anyerror!void {
    _ = res.status(.method_not_allowed);
    _ = try res.setHeader("Allow", "GET, HEAD");
    return res.text("Method Not Allowed\n");
}

const WalkFrame = struct {
    dir: std.Io.Dir,
    rel_prefix: []u8,
    owned: bool,
    iter: std.Io.Dir.Iterator,
};

const HashedFile = struct {
    etag: [34]u8,
    size: u64,
    body: ?[]u8,
};

fn readAndHashFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    name: []const u8,
    max_file_bytes: usize,
    remaining_budget: usize,
) !HashedFile {
    var file = try dir.openFile(io, name, .{
        .mode = .read_only,
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    });
    defer file.close(io);

    var read_buf: [8192]u8 = undefined;
    var file_reader = file.reader(io, &read_buf);
    var hasher = Sha256.init(.{});

    const max_keep = @min(max_file_bytes, remaining_budget);
    var body_list: std.ArrayList(u8) = .empty;
    defer body_list.deinit(allocator);
    var keep_in_memory = true;

    var chunk: [8192]u8 = undefined;
    var total_size: u64 = 0;

    while (true) {
        const n = file_reader.interface.readSliceShort(&chunk) catch |err| switch (err) {
            error.ReadFailed => return file_reader.err.?,
        };
        if (n == 0) break;

        hasher.update(chunk[0..n]);
        total_size += n;

        if (keep_in_memory) {
            if (total_size <= max_keep) {
                try body_list.appendSlice(allocator, chunk[0..n]);
            } else {
                body_list.clearAndFree(allocator);
                keep_in_memory = false;
            }
        }
    }

    const digest = hasher.finalResult();
    const hex = std.fmt.bytesToHex(digest[0..16].*, .lower);
    var etag: [34]u8 = undefined;
    etag[0] = '"';
    @memcpy(etag[1..33], &hex);
    etag[33] = '"';

    const body: ?[]u8 = if (keep_in_memory)
        try body_list.toOwnedSlice(allocator)
    else
        null;

    return .{
        .etag = etag,
        .size = total_size,
        .body = body,
    };
}

fn joinRelPath(allocator: std.mem.Allocator, prefix: []const u8, name: []const u8) ![]u8 {
    if (prefix.len == 0) return allocator.dupe(u8, name);
    const out = try allocator.alloc(u8, prefix.len + 1 + name.len);
    @memcpy(out[0..prefix.len], prefix);
    out[prefix.len] = '/';
    @memcpy(out[prefix.len + 1 ..], name);
    return out;
}

fn joinUrlPath(allocator: std.mem.Allocator, prefix: []const u8, name: []const u8) ![]u8 {
    if (prefix.len == 0) {
        const out = try allocator.alloc(u8, 1 + name.len);
        out[0] = '/';
        @memcpy(out[1..], name);
        return out;
    }
    const out = try allocator.alloc(u8, 1 + prefix.len + 1 + name.len);
    out[0] = '/';
    @memcpy(out[1 .. 1 + prefix.len], prefix);
    out[1 + prefix.len] = '/';
    @memcpy(out[1 + prefix.len + 1 ..], name);
    return out;
}

fn selectCacheControl(url_path: []const u8, config: StaticConfig) ?[]const u8 {
    var best: ?CacheRule = null;
    for (config.cache_rules) |rule| {
        if (std.mem.startsWith(u8, url_path, rule.prefix)) {
            if (best == null or rule.prefix.len > best.?.prefix.len) {
                best = rule;
            }
        }
    }
    if (best) |rule| return rule.cache_control;
    return config.default_cache_control;
}

fn freeEntries(allocator: std.mem.Allocator, entries: *std.StringHashMapUnmanaged(AssetEntry)) void {
    var it = entries.iterator();
    while (it.next()) |kv| {
        allocator.free(kv.key_ptr.*);
        allocator.free(kv.value_ptr.content_type);
        if (kv.value_ptr.cache_control) |cc| allocator.free(cc);
        if (kv.value_ptr.body) |b| allocator.free(b);
    }
    entries.deinit(allocator);
}

fn lookupEntry(idx: *const AssetIndex, norm_path: []const u8) ?*const AssetEntry {
    if (idx.entries.getPtr(norm_path)) |entry| return entry;

    if (norm_path.len > 0 and norm_path[norm_path.len - 1] == '/') {
        if (norm_path.len == 1) {
            if (idx.index_url_path) |root_url| {
                return idx.entries.getPtr(root_url);
            }
            return null;
        }
        const index_name = idx.index_file orelse return null;
        if (norm_path.len + index_name.len > max_norm_path_bytes) return null;
        var cand_buf: [max_norm_path_bytes]u8 = undefined;
        @memcpy(cand_buf[0..norm_path.len], norm_path);
        @memcpy(cand_buf[norm_path.len .. norm_path.len + index_name.len], index_name);
        return idx.entries.getPtr(cand_buf[0 .. norm_path.len + index_name.len]);
    }
    return null;
}

fn serveEntry(
    idx: *const AssetIndex,
    io: std.Io,
    entry: *const AssetEntry,
    req: *http_io.Request,
    res: *http_io.Response,
) anyerror!void {
    _ = try res.setHeader("ETag", &entry.etag);
    if (entry.cache_control) |cc| {
        _ = try res.setHeader("Cache-Control", cc);
    }

    if (req.header("if-none-match")) |inm| {
        if (matchesIfNoneMatch(inm, &entry.etag)) {
            return res.empty(.not_modified);
        }
    }

    if (entry.body) |b| {
        return res.bytes(entry.content_type, b);
    }

    var file = try idx.root_dir.openFile(io, entry.rel_path, .{
        .mode = .read_only,
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    });
    defer file.close(io);

    var read_buf: [8192]u8 = undefined;
    var file_reader = file.reader(io, &read_buf);
    return res.sendStream(entry.content_type, entry.size, &file_reader.interface);
}

fn trimOws(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t");
}

/// Strict media-range token check for `text/html`.
/// Splits on `,`, strips optional parameters after `;`, trims SP/HTAB, and
/// matches `"text/html"` case-insensitively without matching `*/*` or subtypes.
pub fn acceptsTextHtml(accept: []const u8) bool {
    var it = std.mem.splitScalar(u8, accept, ',');
    while (it.next()) |part| {
        const media_range = if (std.mem.findScalar(u8, part, ';')) |semi|
            trimOws(part[0..semi])
        else
            trimOws(part);
        if (std.ascii.eqlIgnoreCase(media_range, "text/html")) return true;
    }
    return false;
}

/// RFC 9110 §13.1.2 weak comparison for `If-None-Match`.
/// Supports wildcard `*`, comma-separated lists, quoted tags containing commas,
/// and case-sensitive weak `W/` prefixes.
pub fn matchesIfNoneMatch(header_val: []const u8, target_etag: *const [34]u8) bool {
    const trimmed = trimOws(header_val);
    if (std.mem.eql(u8, trimmed, "*")) return true;

    var i: usize = 0;
    while (i < trimmed.len) {
        while (i < trimmed.len and (trimmed[i] == ' ' or trimmed[i] == '\t' or trimmed[i] == ',')) : (i += 1) {}
        if (i >= trimmed.len) break;

        // Optional case-sensitive weak indicator (RFC 9110 §8.8.3).
        if (i + 2 <= trimmed.len and trimmed[i] == 'W' and trimmed[i + 1] == '/') {
            i += 2;
        }

        if (i >= trimmed.len or trimmed[i] != '"') {
            // Skip malformed list element up to the next comma.
            while (i < trimmed.len and trimmed[i] != ',') : (i += 1) {}
            continue;
        }

        const start = i;
        i += 1;
        while (i < trimmed.len and trimmed[i] != '"') : (i += 1) {}
        if (i >= trimmed.len) break;
        i += 1; // include closing quote
        const candidate = trimmed[start..i];

        while (i < trimmed.len and (trimmed[i] == ' ' or trimmed[i] == '\t')) : (i += 1) {}
        if (i < trimmed.len and trimmed[i] != ',') {
            // Trailing non-OWS before comma; skip rest of malformed element.
            while (i < trimmed.len and trimmed[i] != ',') : (i += 1) {}
            continue;
        }

        if (std.mem.eql(u8, candidate, target_etag)) return true;
    }
    return false;
}

const TestResponse = struct {
    written: []const u8,
    status_code: std.http.Status,
    keep_alive: bool,
    bytes_written: u64,
};

fn runStoreRequest(
    store: *AssetStore,
    raw_req: []const u8,
    out_buf: []u8,
    comptime use_spa_fallback: bool,
) !TestResponse {
    var in_r = std.Io.Reader.fixed(raw_req);
    var out_w = std.Io.Writer.fixed(out_buf);
    var server: std.http.Server = .init(&in_r, &out_w);
    var http_req = try server.receiveHead();

    var req = http_io.Request.init(&http_req, 1024);
    var res = http_io.Response.init(&out_w, req.version, req.method, http_req.head.keep_alive);
    if (use_spa_fallback) {
        try store.serveSpaFallback(&req, &res);
    } else {
        try store.serve(&req, &res);
    }

    return .{
        .written = out_w.buffered(),
        .status_code = res.status_code,
        .keep_alive = res.keep_alive,
        .bytes_written = res.bytes_written,
    };
}

test "T8: static indexing, symlink isolation, memory budgets, cache rules, ETag, HEAD, 405, and SPA fallback" {
    const testing = std.testing;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var ext = testing.tmpDir(.{ .iterate = true });
    defer ext.cleanup();

    var root_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_path = root_path_buf[0..try tmp.dir.realPath(io, &root_path_buf)];

    var ext_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const ext_path = ext_path_buf[0..try ext.dir.realPath(io, &ext_path_buf)];

    // Populate site fixtures.
    try tmp.dir.writeFile(io, .{ .sub_path = "index.html", .data = "<h1>home</h1>" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ABOUT.HTML", .data = "<h1>about</h1>" });
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.env", .data = "TOKEN=nope" });
    try tmp.dir.createDirPath(io, "assets/js");
    try tmp.dir.writeFile(io, .{ .sub_path = "assets/app.js", .data = "console.log(1);" });
    try tmp.dir.writeFile(io, .{ .sub_path = "assets/js/big.js", .data = "0123456789abcdef0123456789abcdef" }); // 32 bytes
    try tmp.dir.writeFile(io, .{ .sub_path = "assets/js/second.js", .data = "abcdefghij" }); // 10 bytes
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/index.html", .data = "<h1>sub</h1>" });

    // Create external targets and symlinks inside root.
    try ext.dir.writeFile(io, .{ .sub_path = "leak.html", .data = "LEAK" });
    try ext.dir.createDirPath(io, "leakdir");
    try ext.dir.writeFile(io, .{ .sub_path = "leakdir/in.html", .data = "DIRLEAK" });

    const ext_file = try std.fs.path.join(testing.allocator, &.{ ext_path, "leak.html" });
    defer testing.allocator.free(ext_file);
    const ext_dir = try std.fs.path.join(testing.allocator, &.{ ext_path, "leakdir" });
    defer testing.allocator.free(ext_dir);

    try tmp.dir.symLink(io, ext_file, "escape.html", .{});
    try tmp.dir.symLink(io, ext_dir, "escape_dir", .{ .is_directory = true });

    // 1. Empty MimeTable builds empty index (0 entries) and serves 404.
    {
        const empty_idx = try AssetIndex.build(testing.allocator, io, root_path, .{});
        var empty_store = AssetStore.init(io, empty_idx);
        defer empty_store.deinit();

        try testing.expectEqual(@as(usize, 0), empty_idx.entries.count());

        var out: [512]u8 = undefined;
        const resp = try runStoreRequest(&empty_store, "GET /index.html HTTP/1.1\r\nHost: x\r\n\r\n", &out, false);
        try testing.expectEqual(std.http.Status.not_found, resp.status_code);
    }

    const mime_table: mime.MimeTable = .{
        .entries = &.{
            .{ .ext = ".html", .content_type = "text/html; charset=utf-8" },
            .{ .ext = ".js", .content_type = "text/javascript; charset=utf-8" },
        },
    };

    // 2-7. Populated MimeTable, symlink exclusion, dual memory budgets, cache rules, ETag, HEAD, 405.
    {
        const idx = try AssetIndex.build(testing.allocator, io, root_path, .{
            .mime_table = mime_table,
            .index_file = "/index.html",
            .default_cache_control = "public, max-age=60",
            .cache_rules = &.{
                .{ .prefix = "/assets/", .cache_control = "public, max-age=300" },
                .{ .prefix = "/assets/js/", .cache_control = "public, max-age=31536000, immutable" },
            },
            // Per-file limit 20 excludes big.js (32B); total budget 38 allows
            // some small files in memory while forcing at least one over budget to stream.
            .max_file_in_memory_bytes = 20,
            .max_total_in_memory_bytes = 38,
        });
        var store = AssetStore.init(io, idx);
        defer store.deinit();

        // Unregistered extension and both symlinks must not be indexed.
        try testing.expect(idx.entries.get("/secret.env") == null);
        try testing.expect(idx.entries.get("/escape.html") == null);
        try testing.expect(idx.entries.get("/escape_dir/in.html") == null);
        try testing.expect(idx.entries.get("/ABOUT.HTML") != null);
        try testing.expectEqual(@as(usize, 6), idx.entries.count());

        // Per-file threshold: big.js (32 > 20) must stream.
        const big = idx.entries.get("/assets/js/big.js").?;
        try testing.expect(big.body == null);
        try testing.expectEqual(@as(u64, 32), big.size);

        // Total threshold: sum of all 5 small files is 13+14+15+10+12 = 64 > 38,
        // so at least one small file must have body == null and still serve exact bytes.
        var in_mem_total: usize = 0;
        var streamed_small_count: usize = 0;
        var it = idx.entries.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.body) |b| {
                in_mem_total += b.len;
            } else if (kv.value_ptr.size <= 20) {
                streamed_small_count += 1;
            }
        }
        try testing.expect(in_mem_total <= 38);
        try testing.expect(streamed_small_count >= 1);

        // Longest-prefix CacheRule + default_cache_control fallback.
        try testing.expectEqualStrings(
            "public, max-age=31536000, immutable",
            idx.entries.get("/assets/js/big.js").?.cache_control.?,
        );
        try testing.expectEqualStrings(
            "public, max-age=300",
            idx.entries.get("/assets/app.js").?.cache_control.?,
        );
        try testing.expectEqualStrings(
            "public, max-age=60",
            idx.entries.get("/index.html").?.cache_control.?,
        );

        // Serve streamed big.js returns exact bytes.
        var out: [1024]u8 = undefined;
        const big_resp = try runStoreRequest(&store, "GET /assets/js/big.js HTTP/1.1\r\nHost: x\r\n\r\n", &out, false);
        try testing.expectEqual(std.http.Status.ok, big_resp.status_code);
        try testing.expect(std.mem.endsWith(u8, big_resp.written, "\r\n\r\n0123456789abcdef0123456789abcdef"));
        try testing.expect(std.mem.find(u8, big_resp.written, "Cache-Control: public, max-age=31536000, immutable\r\n") != null);

        // Serve every small file (both in-memory and budget-evicted streamed).
        const r_root = try runStoreRequest(&store, "GET / HTTP/1.1\r\nHost: x\r\n\r\n", &out, false);
        try testing.expectEqual(std.http.Status.ok, r_root.status_code);
        try testing.expect(std.mem.endsWith(u8, r_root.written, "\r\n\r\n<h1>home</h1>"));

        const r_sub = try runStoreRequest(&store, "GET /sub/ HTTP/1.1\r\nHost: x\r\n\r\n", &out, false);
        try testing.expectEqual(std.http.Status.ok, r_sub.status_code);
        try testing.expect(std.mem.endsWith(u8, r_sub.written, "\r\n\r\n<h1>sub</h1>"));

        const r_second = try runStoreRequest(&store, "GET /assets/js/second.js HTTP/1.1\r\nHost: x\r\n\r\n", &out, false);
        try testing.expectEqual(std.http.Status.ok, r_second.status_code);
        try testing.expect(std.mem.endsWith(u8, r_second.written, "\r\n\r\nabcdefghij"));

        // Path traversal fails closed with 404.
        const r_trav = try runStoreRequest(&store, "GET /%2e%2e/secret.env HTTP/1.1\r\nHost: x\r\n\r\n", &out, false);
        try testing.expectEqual(std.http.Status.not_found, r_trav.status_code);

        // ETag + If-None-Match weak comparison per RFC 9110 §13.1.2.
        const home = idx.entries.get("/index.html").?;
        try testing.expectEqual(@as(u8, '"'), home.etag[0]);
        try testing.expectEqual(@as(u8, '"'), home.etag[33]);
        try testing.expect(matchesIfNoneMatch(&home.etag, &home.etag));
        try testing.expect(matchesIfNoneMatch("*", &home.etag));

        var list_buf: [128]u8 = undefined;
        const weak_hdr = try std.fmt.bufPrint(&list_buf, "W/{s}", .{&home.etag});
        try testing.expect(matchesIfNoneMatch(weak_hdr, &home.etag));

        const multi_hdr = try std.fmt.bufPrint(&list_buf, "\"a,b\", {s}", .{&home.etag});
        try testing.expect(matchesIfNoneMatch(multi_hdr, &home.etag));

        const lower_weak = try std.fmt.bufPrint(&list_buf, "w/{s}", .{&home.etag});
        try testing.expect(!matchesIfNoneMatch(lower_weak, &home.etag));
        try testing.expect(!matchesIfNoneMatch("\"deadbeef\"", &home.etag));

        var req_buf: [256]u8 = undefined;
        const inm_req = try std.fmt.bufPrint(
            &req_buf,
            "GET /index.html HTTP/1.1\r\nHost: x\r\nIf-None-Match: W/{s}\r\n\r\n",
            .{&home.etag},
        );
        const r_304 = try runStoreRequest(&store, inm_req, &out, false);
        try testing.expectEqual(std.http.Status.not_modified, r_304.status_code);
        try testing.expect(r_304.keep_alive);
        try testing.expectEqual(@as(u64, 0), r_304.bytes_written);
        try testing.expect(std.mem.find(u8, r_304.written, "content-length") == null);
        try testing.expect(std.mem.find(u8, r_304.written, "connection: close") == null);
        try testing.expect(std.mem.endsWith(u8, r_304.written, "\r\n\r\n"));

        const r_miss_inm = try runStoreRequest(
            &store,
            "GET /index.html HTTP/1.1\r\nHost: x\r\nIf-None-Match: \"0000\"\r\n\r\n",
            &out,
            false,
        );
        try testing.expectEqual(std.http.Status.ok, r_miss_inm.status_code);
        try testing.expect(std.mem.endsWith(u8, r_miss_inm.written, "<h1>home</h1>"));

        // Non-GET/HEAD -> 405 + Allow: GET, HEAD.
        const r_405 = try runStoreRequest(&store, "POST /index.html HTTP/1.1\r\nHost: x\r\n\r\n", &out, false);
        try testing.expectEqual(std.http.Status.method_not_allowed, r_405.status_code);
        try testing.expect(std.mem.find(u8, r_405.written, "Allow: GET, HEAD\r\n") != null);

        // HEAD on streamed file -> 200 with Content-Length and empty body.
        const r_head_big = try runStoreRequest(&store, "HEAD /assets/js/big.js HTTP/1.1\r\nHost: x\r\n\r\n", &out, false);
        try testing.expectEqual(std.http.Status.ok, r_head_big.status_code);
        try testing.expect(std.mem.find(u8, r_head_big.written, "content-length: 32\r\n") != null);
        try testing.expect(std.mem.endsWith(u8, r_head_big.written, "\r\n\r\n"));
        try testing.expectEqual(@as(u64, 0), r_head_big.bytes_written);

        // HEAD on in-memory file (pick index.html if in memory, or any in-memory entry).
        var head_target: ?[]const u8 = null;
        var head_size: u64 = 0;
        var it2 = idx.entries.iterator();
        while (it2.next()) |kv| {
            if (kv.value_ptr.body != null) {
                head_target = kv.key_ptr.*;
                head_size = kv.value_ptr.size;
                break;
            }
        }
        try testing.expect(head_target != null);
        const head_req = try std.fmt.bufPrint(&req_buf, "HEAD {s} HTTP/1.1\r\nHost: x\r\n\r\n", .{head_target.?});
        const r_head_mem = try runStoreRequest(&store, head_req, &out, false);
        try testing.expectEqual(std.http.Status.ok, r_head_mem.status_code);
        var cl_buf: [64]u8 = undefined;
        const cl_needle = try std.fmt.bufPrint(&cl_buf, "content-length: {d}\r\n", .{head_size});
        try testing.expect(std.mem.find(u8, r_head_mem.written, cl_needle) != null);
        try testing.expect(std.mem.endsWith(u8, r_head_mem.written, "\r\n\r\n"));
        try testing.expectEqual(@as(u64, 0), r_head_mem.bytes_written);

        // 8. serveSpaFallback pure HTTP semantics (require_html_accept = true).
        const spa_ok = try runStoreRequest(
            &store,
            "GET /posts/zig-0.17.1 HTTP/1.1\r\nHost: x\r\nAccept: text/html,application/xhtml+xml;q=0.9\r\n\r\n",
            &out,
            true,
        );
        try testing.expectEqual(std.http.Status.ok, spa_ok.status_code);
        try testing.expect(std.mem.endsWith(u8, spa_ok.written, "<h1>home</h1>"));

        const spa_json = try runStoreRequest(
            &store,
            "GET /posts/zig-0.17.1 HTTP/1.1\r\nHost: x\r\nAccept: application/json\r\n\r\n",
            &out,
            true,
        );
        try testing.expectEqual(std.http.Status.not_found, spa_json.status_code);

        const spa_any = try runStoreRequest(
            &store,
            "GET /posts/zig-0.17.1 HTTP/1.1\r\nHost: x\r\nAccept: */*\r\n\r\n",
            &out,
            true,
        );
        try testing.expectEqual(std.http.Status.not_found, spa_any.status_code);

        const spa_missing = try runStoreRequest(
            &store,
            "GET /posts/zig-0.17.1 HTTP/1.1\r\nHost: x\r\n\r\n",
            &out,
            true,
        );
        try testing.expectEqual(std.http.Status.not_found, spa_missing.status_code);

        const spa_post = try runStoreRequest(
            &store,
            "POST /posts/zig-0.17.1 HTTP/1.1\r\nHost: x\r\nAccept: text/html\r\n\r\n",
            &out,
            true,
        );
        try testing.expectEqual(std.http.Status.not_found, spa_post.status_code);

        const spa_prefix = try runStoreRequest(
            &store,
            "GET /posts/zig-0.17.1 HTTP/1.1\r\nHost: x\r\nAccept: text/htmlx\r\n\r\n",
            &out,
            true,
        );
        try testing.expectEqual(std.http.Status.not_found, spa_prefix.status_code);

        const spa_xhtml = try runStoreRequest(
            &store,
            "GET /posts/zig-0.17.1 HTTP/1.1\r\nHost: x\r\nAccept: application/xhtml+xml\r\n\r\n",
            &out,
            true,
        );
        try testing.expectEqual(std.http.Status.not_found, spa_xhtml.status_code);
    }

    // Default cache_control = null omits Cache-Control header, and
    // require_html_accept = false serves index.html without Accept.
    {
        const idx = try AssetIndex.build(testing.allocator, io, root_path, .{
            .mime_table = mime_table,
            .require_html_accept = false,
        });
        var store = AssetStore.init(io, idx);
        defer store.deinit();

        var out: [1024]u8 = undefined;
        const resp = try runStoreRequest(&store, "GET /posts/zig-0.17.1 HTTP/1.1\r\nHost: x\r\n\r\n", &out, true);
        try testing.expectEqual(std.http.Status.ok, resp.status_code);
        try testing.expect(std.mem.find(u8, resp.written, "Cache-Control") == null);
        try testing.expect(std.mem.endsWith(u8, resp.written, "<h1>home</h1>"));
    }
}

test "T9: concurrent AssetStore hot-swap under multi-threaded readers has zero corruption or leaks" {
    const testing = std.testing;

    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var root_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_path = root_path_buf[0..try tmp.dir.realPath(io, &root_path_buf)];

    const mime_table: mime.MimeTable = .{
        .entries = &.{
            .{ .ext = ".js", .content_type = "text/javascript; charset=utf-8" },
        },
    };

    try tmp.dir.writeFile(io, .{ .sub_path = "app.js", .data = "gen-000" });
    const initial = try AssetIndex.build(testing.allocator, io, root_path, .{
        .mime_table = mime_table,
        .index_file = null,
    });
    var store = AssetStore.init(io, initial);
    defer store.deinit();

    const ReaderCtx = struct {
        store: *AssetStore,
        io: std.Io,
        stop: std.atomic.Value(bool) = .init(false),
        failed: std.atomic.Value(bool) = .init(false),
        reads: std.atomic.Value(usize) = .init(0),

        fn run(ctx: *@This()) void {
            var local_reads: usize = 0;
            while (!ctx.stop.load(.acquire) or local_reads < 100) {
                const idx = ctx.store.acquire();
                defer idx.unref(ctx.io);

                if (idx.entries.count() != 1) {
                    ctx.failed.store(true, .release);
                    return;
                }
                const entry = idx.entries.get("/app.js") orelse {
                    ctx.failed.store(true, .release);
                    return;
                };
                const body = entry.body orelse {
                    ctx.failed.store(true, .release);
                    return;
                };
                if (!std.mem.startsWith(u8, body, "gen-") or body.len != 7) {
                    ctx.failed.store(true, .release);
                    return;
                }
                if (entry.etag[0] != '"' or entry.etag[33] != '"') {
                    ctx.failed.store(true, .release);
                    return;
                }
                local_reads += 1;
                if (local_reads % 32 == 0) std.Thread.yield() catch {};
            }
            _ = ctx.reads.fetchAdd(local_reads, .monotonic);
        }
    };

    var ctx: ReaderCtx = .{ .store = &store, .io = io };
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| {
        t.* = try std.Thread.spawn(.{}, ReaderCtx.run, .{&ctx});
    }

    var content_buf: [16]u8 = undefined;
    for (1..25) |gen| {
        const content = try std.fmt.bufPrint(&content_buf, "gen-{d:0>3}", .{gen});
        try tmp.dir.writeFile(io, .{ .sub_path = "app.js", .data = content });
        const next = try AssetIndex.build(testing.allocator, io, root_path, .{
            .mime_table = mime_table,
            .index_file = null,
        });
        store.swap(next);
        std.Thread.yield() catch {};
    }

    ctx.stop.store(true, .release);
    for (&threads) |t| t.join();

    try testing.expect(!ctx.failed.load(.acquire));
    try testing.expect(ctx.reads.load(.monotonic) >= 400);
}

test "T8: symlinked root_path, fallback middleware chain, and serveWildcard prefix mount" {
    const testing = std.testing;
    const Router = @import("Router.zig");
    const io = testing.io;

    var outer = testing.tmpDir(.{ .iterate = true });
    defer outer.cleanup();

    // Real release directory + symlinked root ("current" -> "release-v1")
    // plus an internal symlink escaping outside release-v1 (must still be skipped).
    try outer.dir.writeFile(io, .{ .sub_path = "secret.txt", .data = "nope" });
    try outer.dir.createDir(io, "release-v1", .default_dir);
    var rel_dir = try outer.dir.openDir(io, "release-v1", .{ .iterate = true });
    defer rel_dir.close(io);
    try rel_dir.writeFile(io, .{ .sub_path = "index.html", .data = "<h1>spa</h1>" });
    try rel_dir.writeFile(io, .{ .sub_path = "app.js", .data = "console.log(1);" });
    try rel_dir.createDir(io, "sub", .default_dir);
    try rel_dir.writeFile(io, .{ .sub_path = "sub/page.html", .data = "<p>sub</p>" });
    try rel_dir.symLink(io, "../secret.txt", "leak.txt", .{});
    try outer.dir.symLink(io, "release-v1", "current", .{ .is_directory = true });

    var outer_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const outer_path = outer_buf[0..try outer.dir.realPath(io, &outer_buf)];
    const link_root = try std.fs.path.join(testing.allocator, &.{ outer_path, "current" });
    defer testing.allocator.free(link_root);

    const mime_table: mime.MimeTable = .{
        .entries = &.{
            .{ .ext = ".html", .content_type = "text/html; charset=utf-8" },
            .{ .ext = ".js", .content_type = "text/javascript; charset=utf-8" },
            .{ .ext = ".txt", .content_type = "text/plain; charset=utf-8" },
        },
    };

    const idx = try AssetIndex.build(testing.allocator, io, link_root, .{
        .mime_table = mime_table,
    });
    // Internal symlink escaping release-v1 is still skipped.
    try testing.expect(idx.entries.get("/leak.txt") == null);
    try testing.expect(idx.entries.get("/app.js") != null);

    var store = AssetStore.init(io, idx);
    defer store.deinit();

    var router = Router.Router.init(testing.allocator, .{});
    defer router.deinit();
    try router.get("/healthz", handler_mod.handler(struct {
        fn run(_: *http_io.Request, res: *http_io.Response) !void {
            try res.text("healthy");
        }
    }.run));
    try router.get("/blog/*", handler_mod.bind(&store, AssetStore.serveWildcard));
    try router.useFallback(store.serveMiddleware());
    try router.useFallback(store.spaFallbackMiddleware());

    var compiled = try router.compile();
    defer compiled.deinit();

    const runRoute = struct {
        fn call(c: *const Router.CompiledRouter, raw: []const u8, out: []u8) ![]const u8 {
            var in_r = std.Io.Reader.fixed(raw);
            var out_w = std.Io.Writer.fixed(out);
            var server: std.http.Server = .init(&in_r, &out_w);
            var http_req = try server.receiveHead();
            var req = http_io.Request.init(&http_req, 1024);
            var res = http_io.Response.init(&out_w, req.version, req.method, true);
            try c.serveRequest(&req, &res, testing.allocator);
            return out_w.buffered();
        }
    }.call;

    var out: [1024]u8 = undefined;

    // Business route wins.
    const health = try runRoute(&compiled, "GET /healthz HTTP/1.1\r\nHost: x\r\n\r\n", &out);
    try testing.expect(std.mem.endsWith(u8, health, "healthy"));

    // Static file served via fallback middleware.
    const js = try runRoute(&compiled, "GET /app.js HTTP/1.1\r\nHost: x\r\n\r\n", &out);
    try testing.expect(std.mem.startsWith(u8, js, "HTTP/1.1 200 OK\r\n"));
    try testing.expect(std.mem.endsWith(u8, js, "console.log(1);"));

    // Existing static file with wrong method -> 405 + Allow.
    const js_post = try runRoute(&compiled, "POST /app.js HTTP/1.1\r\nHost: x\r\n\r\n", &out);
    try testing.expect(std.mem.startsWith(u8, js_post, "HTTP/1.1 405 Method Not Allowed\r\n"));
    try testing.expect(std.mem.find(u8, js_post, "Allow: GET, HEAD\r\n") != null);

    // Non-existent path with POST -> 404 (not 405!).
    const api_post = try runRoute(&compiled, "POST /api/missing HTTP/1.1\r\nHost: x\r\n\r\n", &out);
    try testing.expect(std.mem.startsWith(u8, api_post, "HTTP/1.1 404 Not Found\r\n"));

    // Dotted SPA route with Accept: text/html -> index.html.
    const spa = try runRoute(&compiled, "GET /posts/zig-0.17.1 HTTP/1.1\r\nHost: x\r\nAccept: text/html\r\n\r\n", &out);
    try testing.expect(std.mem.startsWith(u8, spa, "HTTP/1.1 200 OK\r\n"));
    try testing.expect(std.mem.endsWith(u8, spa, "<h1>spa</h1>"));

    // Missing resource without text/html Accept -> 404.
    const missing_js = try runRoute(&compiled, "GET /missing.js HTTP/1.1\r\nHost: x\r\nAccept: */*\r\n\r\n", &out);
    try testing.expect(std.mem.startsWith(u8, missing_js, "HTTP/1.1 404 Not Found\r\n"));

    // Prefix-mounted wildcard static route.
    const blog_page = try runRoute(&compiled, "GET /blog/sub/page.html HTTP/1.1\r\nHost: x\r\n\r\n", &out);
    try testing.expect(std.mem.startsWith(u8, blog_page, "HTTP/1.1 200 OK\r\n"));
    try testing.expect(std.mem.endsWith(u8, blog_page, "<p>sub</p>"));

    const blog_miss = try runRoute(&compiled, "GET /blog/missing.html HTTP/1.1\r\nHost: x\r\n\r\n", &out);
    try testing.expect(std.mem.startsWith(u8, blog_miss, "HTTP/1.1 404 Not Found\r\n"));

    const blog_post = try runRoute(&compiled, "POST /blog/sub/page.html HTTP/1.1\r\nHost: x\r\n\r\n", &out);
    try testing.expect(std.mem.startsWith(u8, blog_post, "HTTP/1.1 405 Method Not Allowed\r\n"));
}

test "tryServeSpaFallback returns bool without writing on miss" {
    const testing = std.testing;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root_path = root_buf[0..root_len];

    const mime_table: mime.MimeTable = .{
        .entries = &.{
            .{ .ext = ".html", .content_type = "text/html; charset=utf-8" },
        },
    };

    const callFallback = struct {
        fn call(store: *AssetStore, raw: []const u8, out: []u8) !struct { served: bool, headers_sent: bool, bytes: []const u8 } {
            var in_r = std.Io.Reader.fixed(raw);
            var out_w = std.Io.Writer.fixed(out);
            var server: std.http.Server = .init(&in_r, &out_w);
            var http_req = try server.receiveHead();
            var req = http_io.Request.init(&http_req, 1024);
            var res = http_io.Response.init(&out_w, req.version, req.method, true);
            const served = try store.tryServeSpaFallback(&req, &res);
            return .{
                .served = served,
                .headers_sent = res.headers_sent,
                .bytes = out_w.buffered(),
            };
        }
    }.call;

    // 1. Missing index.html returns false without writing anything.
    {
        const empty_idx = try AssetIndex.build(testing.allocator, io, root_path, .{
            .mime_table = mime_table,
        });
        var empty_store = AssetStore.init(io, empty_idx);
        defer empty_store.deinit();

        var out: [512]u8 = undefined;
        const r = try callFallback(&empty_store, "GET /blog/post HTTP/1.1\r\nHost: x\r\nAccept: text/html\r\n\r\n", &out);
        try testing.expect(!r.served);
        try testing.expect(!r.headers_sent);
        try testing.expectEqual(@as(usize, 0), r.bytes.len);
    }

    // 2. With index.html present: GET/HEAD + text/html serves; non-HTML Accept and POST return false untouched.
    try tmp.dir.writeFile(io, .{ .sub_path = "index.html", .data = "<h1>home</h1>" });
    const idx = try AssetIndex.build(testing.allocator, io, root_path, .{
        .mime_table = mime_table,
    });
    var store = AssetStore.init(io, idx);
    defer store.deinit();

    var out: [512]u8 = undefined;

    const get_html = try callFallback(&store, "GET /blog/post HTTP/1.1\r\nHost: x\r\nAccept: text/html\r\n\r\n", &out);
    try testing.expect(get_html.served);
    try testing.expect(get_html.headers_sent);
    try testing.expect(std.mem.startsWith(u8, get_html.bytes, "HTTP/1.1 200 OK\r\n"));
    try testing.expect(std.mem.endsWith(u8, get_html.bytes, "<h1>home</h1>"));

    const head_html = try callFallback(&store, "HEAD /blog/post HTTP/1.1\r\nHost: x\r\nAccept: text/html\r\n\r\n", &out);
    try testing.expect(head_html.served);
    try testing.expect(head_html.headers_sent);
    try testing.expect(std.mem.startsWith(u8, head_html.bytes, "HTTP/1.1 200 OK\r\n"));
    try testing.expect(std.mem.endsWith(u8, head_html.bytes, "\r\n\r\n"));

    const get_json = try callFallback(&store, "GET /blog/post HTTP/1.1\r\nHost: x\r\nAccept: application/json\r\n\r\n", &out);
    try testing.expect(!get_json.served);
    try testing.expect(!get_json.headers_sent);
    try testing.expectEqual(@as(usize, 0), get_json.bytes.len);

    const post_html = try callFallback(&store, "POST /blog/post HTTP/1.1\r\nHost: x\r\nAccept: text/html\r\n\r\n", &out);
    try testing.expect(!post_html.served);
    try testing.expect(!post_html.headers_sent);
    try testing.expectEqual(@as(usize, 0), post_html.bytes.len);
}
