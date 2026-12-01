const std = @import("std");
const client = @import("../../gateway/client.zig");
const io_mod = @import("../../core/shared/io.zig");
const json_depth = @import("../../core/shared/json_depth.zig");
const testing_listener = @import("../../core/shared/testing_listener.zig");

pub const Kind = enum { language, evaluation, other };
const models_prefix = "/v1/models/";

/// Fixed-capacity in-process cache of `(model_url, model) -> ?Kind` (R3.7).
/// Only definitive lookups (200 parsed model object or 404 not found) are
/// stored; transient network, 5xx, and malformed-body errors are never cached.
const max_cache_entries: usize = 8;
const max_cached_url_bytes: usize = 384;
const max_cached_model_bytes: usize = 128;

const CacheEntry = struct {
    occupied: bool = false,
    url: [max_cached_url_bytes]u8 = @splat(0),
    url_len: u16 = 0,
    model: [max_cached_model_bytes]u8 = @splat(0),
    model_len: u16 = 0,
    kind: ?Kind = null,

    fn matches(self: *const CacheEntry, url: []const u8, model: []const u8) bool {
        return self.occupied and
            self.url_len == url.len and
            self.model_len == model.len and
            std.mem.eql(u8, self.url[0..self.url_len], url) and
            std.mem.eql(u8, self.model[0..self.model_len], model);
    }
};

var cache_mutex: std.Io.Mutex = .init;
var cache_entries: [max_cache_entries]CacheEntry = @splat(.{});
var cache_next_evict: usize = 0;

const CacheHit = struct {
    kind: ?Kind,
};

fn getCached(url: []const u8, model: []const u8) ?CacheHit {
    if (url.len > max_cached_url_bytes or model.len > max_cached_model_bytes) return null;
    cache_mutex.lockUncancelable(io_mod.getIo());
    defer cache_mutex.unlock(io_mod.getIo());
    for (&cache_entries) |*entry| {
        if (entry.matches(url, model)) return .{ .kind = entry.kind };
    }
    return null;
}

fn putCached(url: []const u8, model: []const u8, kind: ?Kind) void {
    if (url.len > max_cached_url_bytes or model.len > max_cached_model_bytes) return;
    cache_mutex.lockUncancelable(io_mod.getIo());
    defer cache_mutex.unlock(io_mod.getIo());
    for (&cache_entries) |*entry| {
        if (entry.matches(url, model)) {
            entry.kind = kind;
            return;
        }
    }
    const slot = &cache_entries[cache_next_evict];
    cache_next_evict = (cache_next_evict + 1) % max_cache_entries;
    slot.* = .{
        .occupied = true,
        .url_len = @intCast(url.len),
        .model_len = @intCast(model.len),
        .kind = kind,
    };
    @memcpy(slot.url[0..url.len], url);
    @memcpy(slot.model[0..model.len], model);
}

pub fn clearCache() void {
    cache_mutex.lockUncancelable(io_mod.getIo());
    defer cache_mutex.unlock(io_mod.getIo());
    cache_entries = @splat(.{});
    cache_next_evict = 0;
}

fn isSafeModelPath(model: []const u8) bool {
    if (model.len == 0 or model.len > max_cached_model_bytes) return false;
    var segments = std.mem.splitScalar(u8, model, '/');
    while (segments.next()) |segment| {
        if (segment.len == 0) return false;
        if (std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return false;
        for (segment) |c| {
            const allowed = std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-' or c == ':';
            if (!allowed) return false;
        }
    }
    return true;
}

pub fn trustedOrigin(endpoint: []const u8) ?[]const u8 {
    const uri = std.Uri.parse(endpoint) catch return null;
    if (uri.query != null or uri.fragment != null or uri.user != null or uri.password != null) return null;
    for ([_][]const u8{ "/v4/ai/language-model", "/v4/ai/evaluation-model" }) |suffix| {
        if (!std.mem.endsWith(u8, endpoint, suffix)) continue;
        const origin = endpoint[0 .. endpoint.len - suffix.len];
        if (!client.isTrustedGenerationOrigin(origin)) return null;
        const parsed = std.Uri.parse(origin) catch return null;
        if (!parsed.path.isEmpty()) return null;
        return origin;
    }
    return null;
}

fn modelUrl(endpoint: []const u8, model: []const u8, out: []u8) ?[]const u8 {
    if (!isSafeModelPath(model)) return null;
    const origin = trustedOrigin(endpoint) orelse return null;
    return std.mem.print(out, "{s}{s}{s}", .{ origin, models_prefix, model }) catch null;
}

pub fn lookup(alloc: std.mem.Allocator, endpoint: []const u8, model: []const u8, cancel: *std.atomic.Value(bool), deadline: std.Io.Clock.Timestamp) !?Kind {
    if (cancel.load(.seq_cst)) return error.Cancelled;
    var buf: [4096]u8 = undefined;
    const url = modelUrl(endpoint, model, &buf) orelse return error.UntrustedCatalogOrigin;
    if (getCached(url, model)) |hit| return hit.kind;
    const response = try client.fetchPublicReviewCatalog(alloc, url, cancel, deadline);
    switch (response) {
        .http_status => |status| {
            if (status == .not_found) {
                putCached(url, model, null);
                return null;
            }
            return error.CatalogUnavailable;
        },
        .success => |body| {
            defer alloc.free(body);
            const kind = try parseModelKind(alloc, body, model);
            putCached(url, model, kind);
            return kind;
        },
    }
}

fn parseModelKind(alloc: std.mem.Allocator, body: []const u8, model: []const u8) !Kind {
    if (json_depth.exceeds(body)) return error.MalformedCatalog;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.MalformedCatalog;
    const id = parsed.value.object.get("id") orelse return error.MalformedCatalog;
    if (id != .string or !std.mem.eql(u8, id.string, model)) return error.MalformedCatalog;
    const kind = parsed.value.object.get("type") orelse return error.MalformedCatalog;
    if (kind != .string) return error.MalformedCatalog;
    return std.meta.stringToEnum(Kind, kind.string) orelse .other;
}

test "review catalog parses exact single-model metadata and rejects mismatches" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqual(
        Kind.evaluation,
        try parseModelKind(alloc, "{\"id\":\"future/judge\",\"type\":\"evaluation\"}", "future/judge"),
    );
    try std.testing.expectEqual(
        Kind.language,
        try parseModelKind(alloc, "{\"id\":\"future/faux-decisions\",\"type\":\"language\"}", "future/faux-decisions"),
    );
    try std.testing.expectEqual(
        Kind.other,
        try parseModelKind(alloc, "{\"id\":\"future/image\",\"type\":\"image\"}", "future/image"),
    );
    for ([_][]const u8{
        "{}",
        "{\"id\":\"future/other\",\"type\":\"evaluation\"}",
        "{\"id\":\"x\"}",
        "{\"id\":\"x\",\"type\":false}",
        "[]",
    }) |bad| try std.testing.expectError(error.MalformedCatalog, parseModelKind(alloc, bad, "x"));
}

fn fuzzCatalog(_: void, smith: *std.testing.Smith) !void {
    var buf: [4096]u8 = undefined;
    const body = buf[0..smith.slice(&buf)];
    const result = parseModelKind(std.testing.allocator, body, "future/judge") catch |err| {
        if (err == error.OutOfMemory) return err;
        return;
    };
    const padded = try std.testing.allocator.print(" {s}\n", .{body});
    defer std.testing.allocator.free(padded);
    try std.testing.expectEqual(result, try parseModelKind(std.testing.allocator, padded, "future/judge"));
}

test "review catalog parses fuzzed model metadata without inferring a type" {
    try std.testing.fuzz({}, fuzzCatalog, .{
        .corpus = &(@import("fuzz_seed").slices(.{ "{}", "{\"id\":\"future/judge\",\"type\":\"evaluation\"}" }) ++ @import("fuzz_corpus").review_model_catalog.*),
    });
}

test "review catalog stays on the selected Gateway origin and rejects unsafe model paths" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "https://ai-gateway.vercel.sh/v1/models/openai/gpt-6-luna-decisions",
        modelUrl("https://ai-gateway.vercel.sh/v4/ai/language-model", "openai/gpt-6-luna-decisions", &buf).?,
    );
    try std.testing.expectEqualStrings(
        "http://127.0.0.1:9000/v1/models/baseten/bison-1",
        modelUrl("http://127.0.0.1:9000/v4/ai/evaluation-model", "baseten/bison-1", &buf).?,
    );
    for ([_][]const u8{
        "https://example.org/v4/ai/evaluation-model",
        "https://ai-gateway.vercel.sh.example.org/v4/ai/language-model",
        "http://user@localhost:9000/v4/ai/language-model",
        "http://localhost:9000/custom/v4/ai/language-model",
        "http://localhost:9000/?path=/v4/ai/evaluation-model",
    }) |url| try std.testing.expectEqual(null, modelUrl(url, "openai/gpt-6-luna-decisions", &buf));
    for ([_][]const u8{
        "",
        "/leading/slash",
        "trailing/slash/",
        "a//b",
        "../escape",
        "openai/gpt?x=1",
        "openai/gpt#frag",
        "openai/gpt%2f",
    }) |bad_model| try std.testing.expectEqual(null, modelUrl("https://ai-gateway.vercel.sh/v4/ai/evaluation-model", bad_model, &buf));
}

test "review catalog caches 200 and 404 lookups and never caches 500 failures" {
    clearCache();
    defer clearCache();

    const FakeCatalogServer = struct {
        io_backend: std.Io.Threaded = .init_single_threaded,
        server: std.Io.net.Server,
        endpoint: []u8,
        serving: testing_listener.ServerThread = .{},
        requests: std.atomic.Value(usize) = .init(0),
        status: []const u8,
        body: []const u8,
        failure: ?anyerror = null,

        fn init(status: []const u8, body: []const u8) !@This() {
            var self = @This(){
                .server = undefined,
                .endpoint = undefined,
                .status = status,
                .body = body,
            };
            const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
            self.server = try address.listen(self.io_backend.io(), .{ .reuse_address = true });
            errdefer self.server.deinit(self.io_backend.io());
            self.endpoint = try std.testing.allocator.print(
                "http://127.0.0.1:{d}/v4/ai/evaluation-model",
                .{self.server.socket.address.getPort()},
            );
            return self;
        }

        fn start(self: *@This()) !void {
            self.serving.thread = try std.Thread.spawn(.{}, serveLoop, .{self});
        }

        fn deinit(self: *@This()) void {
            const zio = self.io_backend.io();
            self.serving.stop(&self.server, 5_000) catch |err| {
                if (self.failure == null) self.failure = err;
            };
            self.server.deinit(zio);
            std.testing.allocator.free(self.endpoint);
            if (self.failure) |err| std.debug.panic("fake catalog server failed: {s}", .{@errorName(err)});
        }

        fn serveLoop(self: *@This()) void {
            defer self.serving.done.store(true, .seq_cst);
            const zio = self.io_backend.io();
            while (!self.serving.stopping.load(.seq_cst)) {
                var stream = (self.serving.accept(&self.server, zio) catch |err| {
                    self.failure = err;
                    return;
                }) orelse return;
                defer self.serving.close(zio, stream);
                if (self.serving.stopping.load(.seq_cst)) return;
                _ = self.requests.fetchAdd(1, .seq_cst);
                var read_buf: [2048]u8 = undefined;
                var reader = stream.reader(zio, &read_buf);
                var tail: [4]u8 = .{ 0, 0, 0, 0 };
                var seen: usize = 0;
                while (seen < 16 * 1024) : (seen += 1) {
                    const byte = reader.interface.takeByte() catch break;
                    tail = .{ tail[1], tail[2], tail[3], byte };
                    if (std.mem.eql(u8, &tail, "\r\n\r\n")) break;
                }
                var resp_buf: [1024]u8 = undefined;
                const resp = std.mem.print(
                    &resp_buf,
                    "HTTP/1.1 {s}\r\ncontent-type: application/json\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n{s}",
                    .{ self.status, self.body.len, self.body },
                ) catch |err| {
                    self.failure = err;
                    return;
                };
                var write_buf: [1024]u8 = undefined;
                var writer = stream.writer(zio, &write_buf);
                writer.interface.writeAll(resp) catch |err| {
                    self.failure = err;
                    return;
                };
                writer.interface.flush() catch |err| {
                    self.failure = err;
                    return;
                };
            }
        }
    };

    var ok_server = try FakeCatalogServer.init(
        "200 OK",
        "{\"id\":\"openai/gpt-6-luna-decisions\",\"type\":\"evaluation\"}",
    );
    defer ok_server.deinit();
    try ok_server.start();

    var cancel = std.atomic.Value(bool).init(false);
    const deadline: std.Io.Clock.Timestamp = .fromNow(io_mod.getIo(), .{ .clock = .awake, .raw = .fromMilliseconds(5_000) });

    // First lookup hits the server; second lookup is served from cache.
    try std.testing.expectEqual(
        Kind.evaluation,
        (try lookup(std.testing.allocator, ok_server.endpoint, "openai/gpt-6-luna-decisions", &cancel, deadline)).?,
    );
    try std.testing.expectEqual(@as(usize, 1), ok_server.requests.load(.seq_cst));
    try std.testing.expectEqual(
        Kind.evaluation,
        (try lookup(std.testing.allocator, ok_server.endpoint, "openai/gpt-6-luna-decisions", &cancel, deadline)).?,
    );
    try std.testing.expectEqual(@as(usize, 1), ok_server.requests.load(.seq_cst));

    // 404 is definitive (absent) and cached as null.
    var not_found_server = try FakeCatalogServer.init("404 Not Found", "{\"error\":\"not found\"}");
    defer not_found_server.deinit();
    try not_found_server.start();
    try std.testing.expectEqual(
        @as(?Kind, null),
        try lookup(std.testing.allocator, not_found_server.endpoint, "openai/missing-model", &cancel, deadline),
    );
    try std.testing.expectEqual(
        @as(?Kind, null),
        try lookup(std.testing.allocator, not_found_server.endpoint, "openai/missing-model", &cancel, deadline),
    );
    try std.testing.expectEqual(@as(usize, 1), not_found_server.requests.load(.seq_cst));

    // 500 failures are never cached.
    var err_server = try FakeCatalogServer.init("500 Internal Server Error", "boom");
    defer err_server.deinit();
    try err_server.start();
    try std.testing.expectError(
        error.CatalogUnavailable,
        lookup(std.testing.allocator, err_server.endpoint, "openai/gpt-6-luna-decisions", &cancel, deadline),
    );
    try std.testing.expectError(
        error.CatalogUnavailable,
        lookup(std.testing.allocator, err_server.endpoint, "openai/gpt-6-luna-decisions", &cancel, deadline),
    );
    try std.testing.expectEqual(@as(usize, 2), err_server.requests.load(.seq_cst));
}
