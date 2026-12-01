const std = @import("std");
const client = @import("../../gateway/client.zig");
const io_mod = @import("../../core/shared/io.zig");
const json_depth = @import("../../core/shared/json_depth.zig");
const testing_listener = @import("../../core/shared/testing_listener.zig");

pub const Kind = enum { language, evaluation, other };
const models_path = "/v1/models";

/// Fixed-capacity in-process cache of `(catalog_url, model) -> ?Kind` (R3.7).
/// Only successful parsed catalog responses are stored; transient network,
/// HTTP, and malformed-body failures are never cached.
const max_cache_entries: usize = 32;
const max_cached_url_bytes: usize = 256;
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

fn catalogUrl(endpoint: []const u8, out: []u8) ?[]const u8 {
    const uri = std.Uri.parse(endpoint) catch return null;
    if (uri.query != null or uri.fragment != null or uri.user != null or uri.password != null) return null;
    for ([_][]const u8{ "/v4/ai/language-model", "/v4/ai/evaluation-model" }) |suffix| {
        if (!std.mem.endsWith(u8, endpoint, suffix)) continue;
        const origin = endpoint[0 .. endpoint.len - suffix.len];
        if (!client.isTrustedGenerationOrigin(origin)) return null;
        const parsed = std.Uri.parse(origin) catch return null;
        if (!parsed.path.isEmpty()) return null;
        return std.mem.print(out, "{s}{s}", .{ origin, models_path }) catch null;
    }
    return null;
}

pub fn lookup(alloc: std.mem.Allocator, endpoint: []const u8, model: []const u8, cancel: *std.atomic.Value(bool), deadline: std.Io.Clock.Timestamp) !?Kind {
    if (cancel.load(.seq_cst)) return error.Cancelled;
    var buf: [4096]u8 = undefined;
    const url = catalogUrl(endpoint, &buf) orelse return error.UntrustedCatalogOrigin;
    if (getCached(url, model)) |hit| return hit.kind;
    const response = try client.fetchPublicReviewCatalog(alloc, url, cancel, deadline);
    switch (response) {
        .http_status => return error.CatalogUnavailable,
        .success => |body| {
            defer alloc.free(body);
            const kind = try parseKind(alloc, body, model);
            putCached(url, model, kind);
            return kind;
        },
    }
}

fn parseKind(alloc: std.mem.Allocator, body: []const u8, model: []const u8) !?Kind {
    if (json_depth.exceeds(body)) return error.MalformedCatalog;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.MalformedCatalog;
    const rows = parsed.value.object.get("data") orelse return error.MalformedCatalog;
    if (rows != .array) return error.MalformedCatalog;
    var found: ?Kind = null;
    for (rows.array.items) |row| {
        if (row != .object) return error.MalformedCatalog;
        const id = row.object.get("id") orelse return error.MalformedCatalog;
        if (id != .string) return error.MalformedCatalog;
        if (!std.mem.eql(u8, id.string, model)) continue;
        if (found != null) return error.MalformedCatalog;
        const kind = row.object.get("type") orelse return error.MalformedCatalog;
        if (kind != .string) return error.MalformedCatalog;
        found = std.meta.stringToEnum(Kind, kind.string) orelse .other;
    }
    return found;
}

test "review catalog matches only a unique exact ID and declared model type" {
    const body = "{\"data\":[{\"id\":\"future/judge\",\"type\":\"evaluation\"},{\"id\":\"future/faux-decisions\",\"type\":\"language\"},{\"id\":\"future/image\",\"type\":\"image\"}]}";
    const alloc = std.testing.allocator;
    try std.testing.expectEqual(Kind.evaluation, (try parseKind(alloc, body, "future/judge")).?);
    try std.testing.expectEqual(Kind.language, (try parseKind(alloc, body, "future/faux-decisions")).?);
    try std.testing.expectEqual(Kind.other, (try parseKind(alloc, body, "future/image")).?);
    try std.testing.expectEqual(null, try parseKind(alloc, body, "other/unknown-decisions"));
    for ([_][]const u8{ "{}", "{\"data\":[{\"id\":\"x\"}]}", "{\"data\":[{\"id\":\"x\",\"type\":false}]}", "{\"data\":[{\"id\":\"x\",\"type\":\"language\"},{\"id\":\"x\",\"type\":\"evaluation\"}]}" }) |bad| try std.testing.expectError(error.MalformedCatalog, parseKind(alloc, bad, "x"));
}

fn fuzzCatalog(_: void, smith: *std.testing.Smith) !void {
    var buf: [4096]u8 = undefined;
    const body = buf[0..smith.slice(&buf)];
    const result = parseKind(std.testing.allocator, body, "future/judge") catch |err| {
        if (err == error.OutOfMemory) return err;
        return;
    };
    const padded = try std.testing.allocator.print(" {s}\n", .{body});
    defer std.testing.allocator.free(padded);
    try std.testing.expectEqual(result, try parseKind(std.testing.allocator, padded, "future/judge"));
}

test "review catalog parses fuzzed model metadata without inferring a type" {
    try std.testing.fuzz({}, fuzzCatalog, .{
        .corpus = &(@import("fuzz_seed").slices(.{ "{}", "{\"data\":[{\"id\":\"future/judge\",\"type\":\"evaluation\"}]}" }) ++ @import("fuzz_corpus").review_model_catalog.*),
    });
}

test "review catalog stays on the selected Gateway origin" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("https://ai-gateway.vercel.sh/v1/models", catalogUrl("https://ai-gateway.vercel.sh/v4/ai/language-model", &buf).?);
    try std.testing.expectEqualStrings("http://127.0.0.1:9000/v1/models", catalogUrl("http://127.0.0.1:9000/v4/ai/evaluation-model", &buf).?);
    for ([_][]const u8{ "https://example.org/v4/ai/evaluation-model", "https://ai-gateway.vercel.sh.example.org/v4/ai/language-model", "http://user@localhost:9000/v4/ai/language-model", "http://localhost:9000/custom/v4/ai/language-model", "http://localhost:9000/?path=/v4/ai/evaluation-model" }) |url| try std.testing.expectEqual(null, catalogUrl(url, &buf));
}

test "review catalog caches successful lookups and never caches fetch failures" {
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
        "{\"data\":[{\"id\":\"openai/gpt-6-luna-decisions\",\"type\":\"evaluation\"}]}",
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

    // HTTP failures are never cached.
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
