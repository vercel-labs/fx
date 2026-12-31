//! Streamable HTTP I/O: each request runs as its own task on
//! `std.http.Client`, the client fx already uses, reads a JSON body or an SSE
//! stream, and posts what it finds to one queue the host reads with `next`.
//! Cancelling a request cancels its task, which closes the stream.
//! Redirects aren't followed: a 3xx is an HTTP failure the host reports.
//! 2025 sessions also use GET and DELETE, the `Mcp-Session-Id` response
//! header, and SSE event ids and `retry`; 2026 ignores them. OAuth adds
//! rejected requests, with their challenge, and `fetch` for any other URL.

const std = @import("std");
const Io = std.Io;
const lines = @import("lines.zig");
const Bell = @import("bell.zig").Bell;
const sse = @import("../protocol/sse.zig");
const http_headers = @import("../protocol/http_headers.zig");
const wire = @import("../protocol/wire.zig");
const elicitation_url = @import("../protocol/elicitation_url.zig");
const Budget = @import("budget.zig").Budget;
const Read = @import("budget.zig").Read;
const Wiping = @import("wiping.zig").Wiping;
const host_api = @import("../host.zig");
const discovery = @import("../auth/discovery.zig");

pub const Options = struct {
    url: []const u8,
    /// Headers the host configured for every request, such as an API key.
    headers: []const std.http.Header = &.{},
    /// The proxies and the send path the host gives this server.
    proxy: host_api.Proxy = .{},
    /// The largest JSON body or SSE event.
    max_message: usize = @import("limits.zig").max_message_bytes,
    max_in_flight: usize = 32,
    /// Rung after each post, for a host that reads many clients.
    bell: ?*Bell = null,
    /// Once the client has sent nothing for this long, the connections it
    /// kept are closed rather than used again: a network can drop one that
    /// sat idle without either end hearing of it, and a request sent on it
    /// would wait out its timeout.
    max_idle_ms: u32 = 60_000,
    /// Loads the client's trusted roots before a TLS request, supplied by
    /// the host. Null uses std's system store alone.
    prepare_tls: ?PrepareTls = null,
};

pub const PrepareTls = *const fn (*std.http.Client, std.Uri) anyerror!void;

pub const Method = enum { post, get, delete };

pub const Ending = enum {
    /// The body or stream was read to its end.
    complete,
    /// 202 Accepted with no body.
    accepted,
    /// A status with no JSON-RPC message in the body.
    http_failure,
    /// A 2xx JSON body that is not a JSON-RPC message fx can read: the server answered, but what
    /// it sent is not a valid message. The request failed like `http_failure`, with other words.
    unreadable,
    /// The connection or stream broke.
    broken,
    /// A message was over `max_message`, so the rest of the stream was left
    /// unread. Asking for it again would bring the same message.
    too_large,
    /// 401, or 403 with a `WWW-Authenticate` challenge: the server
    /// didn't take the request.
    rejected,
};

/// What `next` returns. Slices stay valid until the next `next`.
pub const Incoming = union(enum) {
    /// A JSON-RPC message in the answer to request `key`, with the answer's
    /// status, and the SSE event's id and `retry` when it set them.
    message: struct { key: u64, status: u16, bytes: []const u8, message: wire.Message, event_id: ?[]const u8, retry_ms: ?u32 },
    /// An SSE event on `key`'s stream whose data `wire.decode` refused with `err`, as a client
    /// would a line a stdio server wrote: it may answer the request, or be anything else. It
    /// carries the event's id and `retry` too.
    refused: struct { key: u64, err: wire.DecodeError, bytes: []const u8, event_id: ?[]const u8, retry_ms: ?u32 },
    /// An SSE event on `key`'s stream with an id or `retry` but no JSON-RPC
    /// message, such as a priming event.
    mark: struct { key: u64, event_id: ?[]const u8, retry_ms: ?u32 },
    /// The answer to `key` carried an `Mcp-Session-Id` header.
    session: struct { key: u64, id: []const u8 },
    /// The answer to `key` is an event stream: its head arrived, so the
    /// server holds the stream open.
    opened: u64,
    /// Request `key` ended. Nothing more comes for it. A rejected one carries
    /// its `WWW-Authenticate` values, joined.
    /// `bytes` is the length of the body an `unreadable` ending could not read, 0 for any other.
    ended: struct { key: u64, status: u16, how: Ending, challenge: ?[]const u8, bytes: u32 = 0 },
    /// The answer to `fetch` request `key`: status 0 when none came. `media`
    /// is its Content-Type, "" for none; `challenge` its `WWW-Authenticate`
    /// values, joined.
    fetched: struct { key: u64, status: u16, body: []const u8, location: ?[]const u8, media: []const u8, challenge: ?[]const u8, refused: ?[]const u8 = null },
    timeout,
};

pub const Error = error{ InvalidUrl, TooManyInFlight, ConcurrencyUnavailable } || std.mem.Allocator.Error || Io.Cancelable;

const Posted = union(enum) {
    event: struct { key: u64, status: u16, data: ?[]u8, event_id: ?[]u8, retry_ms: ?u32 },
    session: struct { key: u64, id: []u8 },
    opened: u64,
    ended: struct { key: u64, status: u16, how: Ending, challenge: ?[]u8 = null, bytes: u32 = 0 },
    fetched: struct { key: u64, status: u16 = 0, body: ?[]u8 = null, location: ?[]u8 = null, media: ?[]u8 = null, challenge: ?[]u8 = null, refused: ?[]u8 = null },

    fn key(p: Posted) u64 {
        return switch (p) {
            .event => |e| e.key,
            .session => |s| s.key,
            .opened => |k| k,
            .ended => |e| e.key,
            .fetched => |f| f.key,
        };
    }

    fn free(p: Posted, gpa: std.mem.Allocator) void {
        switch (p) {
            .event => |e| {
                // A server's answer can quote the credential its request
                // carried.
                if (e.data) |d| {
                    std.crypto.secureZero(u8, d);
                    gpa.free(d);
                }
                if (e.event_id) |i| gpa.free(i);
            },
            .session => |s| gpa.free(s.id),
            .ended => |e| if (e.challenge) |c| gpa.free(c),
            .fetched => |f| {
                // A fetch's answer can be the tokens themselves, or a
                // refusal that quotes the credential it refused.
                if (f.body) |b| {
                    std.crypto.secureZero(u8, b);
                    gpa.free(b);
                }
                if (f.location) |l| gpa.free(l);
                if (f.media) |m| gpa.free(m);
                if (f.challenge) |c| gpa.free(c);
                if (f.refused) |r| gpa.free(r);
            },
            .opened => {},
        }
    }
};

/// Bounded FIFO of `Posted` items from request tasks to the host. Producers
/// wait when full (cancelably); the host pops without waiting and can compact
/// out a cancelled key's items in place without reordering other keys.
const PostedQueue = struct {
    const capacity = 64;

    mutex: Io.Mutex = .init,
    not_full: Io.Condition = .init,
    buf: [capacity]Posted = undefined,
    head: usize = 0,
    len: usize = 0,

    fn put(q: *PostedQueue, io: Io, item: Posted) Io.Cancelable!void {
        try q.mutex.lock(io);
        defer q.mutex.unlock(io);
        while (q.len == capacity) try q.not_full.wait(io, &q.mutex);
        q.buf[(q.head + q.len) % capacity] = item;
        q.len += 1;
    }

    fn pop(q: *PostedQueue, io: Io) ?Posted {
        q.mutex.lockUncancelable(io);
        defer q.mutex.unlock(io);
        if (q.len == 0) return null;
        const item = q.buf[q.head];
        q.head = (q.head + 1) % capacity;
        q.len -= 1;
        q.not_full.signal(io);
        return item;
    }

    fn dropKey(q: *PostedQueue, io: Io, target_key: u64, out: *[capacity]Posted) []Posted {
        q.mutex.lockUncancelable(io);
        defer q.mutex.unlock(io);
        var kept: usize = 0;
        var dropped: usize = 0;
        for (0..q.len) |i| {
            const item = q.buf[(q.head + i) % capacity];
            if (item.key() == target_key) {
                out[dropped] = item;
                dropped += 1;
            } else {
                q.buf[(q.head + kept) % capacity] = item;
                kept += 1;
            }
        }
        q.len = kept;
        if (dropped > 0) q.not_full.broadcast(io);
        return out[0..dropped];
    }
};

/// Requests that may wait for a slot past `max_in_flight`. With 32 in
/// flight that is the server's whole request table.
const waiting_room = 32;

/// One request and its copies, from `send` or `fetch` until it ends.
const Slot = struct {
    state: enum { free, waiting, running } = .free,
    key: u64 = 0,
    /// The order requests came in: the oldest waiting one starts first.
    order: u64 = 0,
    arena: std.heap.ArenaAllocator,
    future: Io.Future(void) = undefined,
    method: Method = .post,
    body: ?[]u8 = null,
    headers: []std.http.Header = &.{},
    /// A fetch's URL and content type; null for a request to the server.
    fetch: ?struct { uri: std.Uri, content_type: []u8, same_origin: bool } = null,
};

pub const Client = struct {
    io: Io,
    gpa: std.mem.Allocator,
    /// `gpa` for memory that can hold the server's credential: each
    /// request's copies, the `std.http` connections that send and read it,
    /// and a fetch's answer.
    wiping: Wiping,
    options: Options,
    uri: std.Uri,
    http: std.http.Client,
    fetch_http: std.http.Client,
    server_peer: std.atomic.Value(PeerKind) = .init(.unknown),
    queue: PostedQueue = .{},
    slots: []Slot,
    running: usize = 0,
    sent: u64 = 0,
    /// Rung after each post, as is the shared `bell` if any. `next` waits on
    /// this one, so a timed wait starts no task and never takes a ring meant
    /// for another server.
    own: Bell = undefined,
    /// What the last `next` returned, freed on the next one.
    held: ?Posted = null,
    /// Bytes of messages posted and not yet taken: at most one largest
    /// message, so a fast server waits instead of growing fx.
    budget: Budget,
    /// When a request last started or ended, in the awake clock's
    /// milliseconds; under `used_lock`.
    last_used_ms: i64 = 0,
    /// Why the last request could not load its trusted roots
    /// (`Options.prepare_tls`), or null when it loaded them; under `used_lock`.
    roots_error: ?anyerror = null,
    used_lock: Io.Mutex = .init,

    /// `options.url` must outlive the client.
    pub fn init(c: *Client, io: Io, gpa: std.mem.Allocator, options: Options) Error!void {
        const slots = try gpa.alloc(Slot, options.max_in_flight + waiting_room);
        c.* = .{
            .io = io,
            .gpa = gpa,
            .wiping = .{ .child = gpa },
            .options = options,
            .uri = parseUrl(options.url) catch {
                gpa.free(slots);
                return error.InvalidUrl;
            },
            .http = .{ .allocator = undefined, .io = io, .http_proxy = options.proxy.http, .https_proxy = options.proxy.https },
            .fetch_http = undefined,
            .server_peer = .init(initialPeer(options.url)),
            .slots = slots,
            .budget = .{ .max = options.max_message },
        };
        c.http.allocator = c.wiping.allocator();
        c.fetch_http = .{ .allocator = c.wiping.allocator(), .io = wrapPublicIo(io), .http_proxy = options.proxy.http, .https_proxy = options.proxy.https };
        for (slots) |*s| s.* = .{ .arena = .init(c.wiping.allocator()) };
        c.own.init(io);
    }

    /// `gpa`, wiping each block before it goes back, for memory that can hold
    /// the server's credential. Valid while the client is.
    pub fn wipingAllocator(c: *Client) std.mem.Allocator {
        return c.wiping.allocator();
    }

    pub fn deinit(c: *Client) void {
        for (c.slots) |*s| {
            if (s.state == .running) s.future.cancel(c.io);
            s.arena.deinit();
        }
        c.release();
        // What nobody read.
        while (c.queue.pop(c.io)) |leftover| leftover.free(c.gpa);
        c.http.deinit();
        c.fetch_http.deinit();
        c.gpa.free(c.slots);
        c.budget.deinit(c.gpa);
    }

    /// Sends a request with `body` (POST only) and `headers`, both copied.
    /// `key` names it in what `next` returns. Past `max_in_flight` it waits
    /// for one to end, in order.
    pub fn send(c: *Client, key: u64, method: Method, body: ?[]const u8, headers: []const std.http.Header) Error!void {
        const slot = try c.claim(key, method);
        errdefer freeSlot(slot);
        const a = slot.arena.allocator();
        const all = try a.alloc(std.http.Header, headers.len + c.options.headers.len);
        // check_alloc_literals: `a` is `slot.arena.allocator()`, the slot's `std.heap.ArenaAllocator`.
        for (headers, 0..) |h, i| all[i] = .{ .name = try a.dupe(u8, h.name), .value = try a.dupe(u8, h.value) };
        @memcpy(all[headers.len..], c.options.headers);
        slot.headers = all;
        slot.body = if (body) |b| try a.dupe(u8, b) else null;
        if (c.running < c.options.max_in_flight) try c.start(slot);
    }

    /// One request to any `url` (OAuth discovery, registration, tokens), with
    /// `body` and `headers` copied and none of the server's configured headers.
    /// The status, the body up to 1 MiB, and `Location` come back as
    /// `fetched`; redirects aren't followed.
    pub fn fetch(c: *Client, key: u64, method: Method, url: []const u8, body: ?[]const u8, content_type: []const u8, headers: []const std.http.Header) Error!void {
        const slot = try c.claim(key, method);
        errdefer freeSlot(slot);
        const a = slot.arena.allocator();
        const uri = try parseUrl(try a.dupe(u8, url));
        const all = try a.alloc(std.http.Header, headers.len);
        // check_alloc_literals: `a` is `slot.arena.allocator()`, the slot's `std.heap.ArenaAllocator`.
        for (headers, all) |h, *o| o.* = .{ .name = try a.dupe(u8, h.name), .value = try a.dupe(u8, h.value) };
        slot.headers = all;
        slot.body = if (body) |b| try a.dupe(u8, b) else null;
        slot.fetch = .{ .uri = uri, .content_type = try a.dupe(u8, content_type), .same_origin = if (discovery.parseUrl(url)) |u| if (discovery.parseUrl(c.options.url)) |s| discovery.sameOrigin(u, s) else false else false };
        if (c.running < c.options.max_in_flight) try c.start(slot);
    }

    /// A free slot for request `key`, waiting to start. Its arena is empty, as
    /// `freeSlot` left it.
    fn claim(c: *Client, key: u64, method: Method) Error!*Slot {
        const slot = for (c.slots) |*s| {
            if (s.state == .free) break s;
        } else return error.TooManyInFlight;
        c.sent += 1;
        slot.* = .{ .state = .waiting, .key = key, .order = c.sent, .method = method, .arena = slot.arena };
        return slot;
    }

    fn start(c: *Client, slot: *Slot) error{ConcurrencyUnavailable}!void {
        slot.future = c.io.concurrent(task, .{ c, slot }) catch return error.ConcurrencyUnavailable;
        slot.state = .running;
        c.running += 1;
    }

    fn task(c: *Client, slot: *const Slot) void {
        if (slot.fetch) |f|
            c.fetchTask(slot.key, slot.method, f.uri, slot.body, f.content_type, slot.headers, f.same_origin)
        else
            c.exchange(slot.key, slot.method, slot.body, slot.headers);
    }

    /// A request ended: the oldest waiting one takes its place. One that
    /// can't be started waits for the next.
    fn startWaiting(c: *Client) void {
        if (c.running >= c.options.max_in_flight) return;
        var oldest: ?*Slot = null;
        for (c.slots) |*s| {
            if (s.state == .waiting and (oldest == null or s.order < oldest.?.order)) oldest = s;
        }
        if (oldest) |s| c.start(s) catch {};
    }

    /// Closes request `key`'s stream, if it is still open, and wipes any
    /// queued items it already posted (`RULES.md` S3). Nothing more comes
    /// for it.
    pub fn cancel(c: *Client, key: u64) void {
        c.cancelSlots(key);
        var dropped_buf: [PostedQueue.capacity]Posted = undefined;
        for (c.queue.dropKey(c.io, key, &dropped_buf)) |posted| {
            c.giveBack(posted);
            posted.free(c.gpa);
        }
        c.startWaiting();
    }

    fn cancelSlots(c: *Client, key: u64) void {
        for (c.slots) |*s| if (s.state != .free and s.key == key) {
            // One still waiting never went out.
            if (s.state == .running) {
                s.future.cancel(c.io);
                c.running -= 1;
            }
            freeSlot(s);
        };
    }

    /// The next message, mark, or ending, waiting at most `timeout_ms` (forever when null).
    pub fn next(c: *Client, timeout_ms: ?u32) Error!Incoming {
        const deadline = if (timeout_ms) |ms| now(c.io) + ms else null;
        while (true) {
            if (c.poll()) |incoming| return incoming;
            const left: ?u32 = if (deadline) |d| @intCast(@max(0, d - now(c.io))) else null;
            if (left == 0) return .timeout;
            try c.own.wait(left);
        }
    }

    /// What is already queued, without waiting; null when nothing is.
    pub fn poll(c: *Client) ?Incoming {
        c.release();
        while (c.queue.pop(c.io)) |posted| {
            c.giveBack(posted);
            if (c.take(posted)) |incoming| return incoming;
        }
        return null;
    }

    /// What a posted item means to the host; null for one to skip, already freed.
    fn take(c: *Client, posted: Posted) ?Incoming {
        switch (posted) {
            .event => |e| {
                if (!c.inFlight(e.key)) {
                    posted.free(c.gpa);
                    return null;
                }
                c.held = posted;
                if (e.data) |data| if (wire.decode(data)) |message| return .{ .message = .{
                    .key = e.key,
                    .status = e.status,
                    .bytes = data,
                    .message = message,
                    .event_id = e.event_id,
                    .retry_ms = e.retry_ms,
                } } else |err| if (data.len > 0) return .{ .refused = .{
                    .key = e.key,
                    .err = err,
                    .bytes = data,
                    .event_id = e.event_id,
                    .retry_ms = e.retry_ms,
                } };
                if (e.event_id == null and e.retry_ms == null) {
                    c.release();
                    return null;
                }
                return .{ .mark = .{ .key = e.key, .event_id = e.event_id, .retry_ms = e.retry_ms } };
            },
            .session => |s| {
                if (!c.inFlight(s.key)) {
                    posted.free(c.gpa);
                    return null;
                }
                c.held = posted;
                return .{ .session = .{ .key = s.key, .id = s.id } };
            },
            .opened => |key| {
                if (!c.inFlight(key)) return null;
                c.held = posted;
                return .{ .opened = key };
            },
            .ended => |e| {
                // A request that was cancelled may still have said it ended.
                if (!c.inFlight(e.key)) {
                    posted.free(c.gpa);
                    return null;
                }
                c.settle(e.key);
                c.held = posted;
                return .{ .ended = .{ .key = e.key, .status = e.status, .how = e.how, .challenge = e.challenge, .bytes = e.bytes } };
            },
            .fetched => |f| {
                if (!c.inFlight(f.key)) {
                    posted.free(c.gpa);
                    return null;
                }
                c.settle(f.key);
                c.held = posted;
                return .{ .fetched = .{ .key = f.key, .status = f.status, .body = f.body orelse "", .location = f.location, .media = f.media orelse "", .challenge = f.challenge, .refused = f.refused } };
            },
        }
    }

    /// The task for `key` is done: its slot is free again.
    fn settle(c: *Client, key: u64) void {
        for (c.slots) |*s| if (s.state == .running and s.key == key) {
            s.future.await(c.io);
            freeSlot(s);
            c.running -= 1;
        };
        c.startWaiting();
    }

    /// Frees `slot` for the next request. Its arena goes back now, through
    /// `wiping`, so the copies of a request's headers and body, its
    /// credential among them, go when it ends, not at the slot's next
    /// request or the client's end (`RULES.md` S3).
    fn freeSlot(slot: *Slot) void {
        _ = slot.arena.reset(.free_all);
        slot.state = .free;
    }

    fn inFlight(c: *const Client, key: u64) bool {
        for (c.slots) |s| if (s.state == .running and s.key == key) return true;
        return false;
    }

    fn release(c: *Client) void {
        if (c.held) |held| {
            var rest = held;
            // An event's data buffer is kept for the next.
            switch (rest) {
                .event => |*e| if (e.data) |d| {
                    c.budget.recycle(c.io, c.gpa, d);
                    e.data = null;
                },
                else => {},
            }
            rest.free(c.gpa);
        }
        c.held = null;
    }

    /// The budget's share of `posted`: its message's bytes.
    fn giveBack(c: *Client, posted: Posted) void {
        switch (posted) {
            .event => |e| if (e.data) |d| c.budget.give(c.io, d.len),
            else => {},
        }
    }

    fn put(c: *Client, posted: Posted) Io.Cancelable!void {
        c.queue.put(c.io, posted) catch |err| {
            c.giveBack(posted);
            posted.free(c.gpa);
            return err;
        };
        c.own.ring();
        if (c.options.bell) |b| b.ring();
    }

    /// One request, start to end. Every way out says how it ended, except a cancel.
    fn exchange(c: *Client, key: u64, method: Method, body: ?[]u8, headers: []const std.http.Header) void {
        const ending = c.run(key, method, body, headers) catch |err| switch (err) {
            error.Canceled => return,
        };
        c.put(.{ .ended = .{ .key = key, .status = ending.status, .how = ending.how, .challenge = ending.challenge, .bytes = ending.bytes } }) catch {};
    }

    const Result = struct { status: u16 = 0, how: Ending, challenge: ?[]u8 = null, bytes: u32 = 0 };

    /// Bodies are read as sent, so only uncompressed ones are asked for
    /// (`std.http` asks for gzip and deflate by default) and accepted: a
    /// compressed answer fails as unsupported instead of being parsed as
    /// JSON. Asking for identity keeps decompression out of the binary.
    const identity_only = blk: {
        var accept: @FieldType(std.http.Client.Request, "accept_encoding") = @splat(false);
        accept[@backingInt(std.http.ContentEncoding.identity)] = true;
        break :blk accept;
    };

    fn run(c: *Client, key: u64, method: Method, body: ?[]u8, headers: []const std.http.Header) Io.Cancelable!Result {
        // One that can't go out as it is never does: nothing takes it.
        if (!http_headers.sendable(headers)) return .{ .how = .http_failure };
        defer _ = c.markUsed();
        var req = (try c.openSent(&c.http, method, c.uri, .{
            .headers = .{ .content_type = if (body != null) .{ .override = "application/json" } else .default, .accept_encoding = .{ .override = "identity" } },
            .extra_headers = headers,
            .redirect_behavior = .unhandled,
        }, body, !c.isProxied(c.uri), null)) orelse return .{ .how = .broken };
        defer endRequest(&req);
        var response = req.receiveHead(&.{}) catch |err| {
            const read_err = if (req.connection) |conn| conn.stream_reader.err else null;
            if (headEndsAsCancel(err, read_err)) return error.Canceled;
            return .{ .how = .broken };
        };
        const status: u16 = @backingInt(response.head.status);
        // The head's bytes don't outlive reading the body.
        var challenge: std.ArrayList(u8) = .empty;
        defer challenge.deinit(c.gpa);
        var it = response.head.iterateHeaders();
        var session_seen = false;
        while (it.next()) |h| {
            if (!session_seen and std.ascii.eqlIgnoreCase(h.name, "mcp-session-id")) {
                session_seen = true;
                const id = c.gpa.dupe(u8, h.value) catch return .{ .status = status, .how = .broken };
                try c.put(.{ .session = .{ .key = key, .id = id } });
            } else if (std.ascii.eqlIgnoreCase(h.name, "www-authenticate")) {
                if (challenge.items.len > 0) challenge.appendSlice(c.gpa, ", ") catch return .{ .status = status, .how = .broken };
                challenge.appendSlice(c.gpa, h.value) catch return .{ .status = status, .how = .broken };
            }
        }
        if (status == 401 or (status == 403 and challenge.items.len > 0))
            return .{ .status = status, .how = .rejected, .challenge = challenge.toOwnedSlice(c.gpa) catch return .{ .status = status, .how = .broken } };
        if (status == 202) return .{ .status = status, .how = .accepted };
        const content_type = response.head.content_type orelse "";
        // An answer can quote the credential its request carried.
        var transfer: [64]u8 = undefined;
        defer std.crypto.secureZero(u8, &transfer);
        const reader = response.reader(&transfer);
        if (std.ascii.startsWithIgnoreCase(content_type, "text/event-stream")) {
            if (status / 100 == 2) try c.put(.{ .opened = key });
            return c.readEvents(key, status, reader, req.connection);
        }
        // A JSON-RPC answer comes as application/json; any other body is an
        // HTTP failure, whatever it holds.
        if (!isJson(content_type)) return .{ .status = status, .how = .http_failure };
        // The body is counted as it is read and posted as it is.
        var read: Read = .{};
        var answer: std.ArrayList(u8) = .empty;
        defer {
            c.budget.drop(c.io, &read);
            freeWiped(c.gpa, &answer);
        }
        c.readBody(reader, &read, &answer) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.TooLong => return .{ .status = status, .how = .too_large },
            error.ReadFailed => if (req.connection != null and connectionCanceled(req.connection.?))
                return error.Canceled
            else
                return .{ .status = status, .how = .broken },
            error.OutOfMemory => return .{ .status = status, .how = .broken },
        };
        if (wire.decode(answer.items)) |message| {
            // A result says it worked, so one under an error status
            // contradicts itself. An error under one is read: a 400
            // carries a version mismatch (VER-04).
            if (status / 100 != 2 and message == .response and message.response.body == .result)
                return .{ .status = status, .how = .http_failure };
            const len = answer.items.len;
            try c.budget.post(c.io, &read, len);
            const bytes = takeWiped(c.gpa, &answer) catch {
                c.budget.give(c.io, len);
                return .{ .status = status, .how = .broken };
            };
            try c.put(.{ .event = .{ .key = key, .status = status, .data = bytes, .event_id = null, .retry_ms = null } });
            return .{ .status = status, .how = .complete };
        } else |_| {
            if (status / 100 != 2) return .{ .status = status, .how = .http_failure };
            return .{ .status = status, .how = .unreadable, .bytes = @intCast(@min(answer.items.len, std.math.maxInt(u32))) };
        }
    }

    /// Opens `method` on `uri`, on a connection kept for its server or a new
    /// one, and sends `body`. A send that fails never brought the server the
    /// whole request, so it is made once more, on a new connection; and the
    /// connection it failed on is closed, where `std.http` would keep it for
    /// the next request to fail on too. Null when it couldn't go out. A new
    /// connection opens only in the host's `proxy.request`, so fx's door
    /// (`net_proxy.open`) holds it once a close saved the turns.
    fn openSent(c: *Client, hc: *std.http.Client, method: Method, uri: std.Uri, options: std.http.Client.RequestOptions, body: ?[]u8, observe: bool, refused: ?*?[]u8) Io.Cancelable!?std.http.Client.Request {
        // Before any kept connection is taken, so a failure leaves none to release.
        if (c.options.prepare_tls) |prepare| {
            prepare(hc, uri) catch |err| {
                if (err == error.Canceled) return error.Canceled;
                c.setRootsError(err);
                return null;
            };
        }
        c.setRootsError(null);
        var fresh = false;
        while (true) {
            const refused_before = if (refused != null) connect_hook.seq.load(.acquire) else 0;
            var with = options;
            with.connection = try c.takeKept(hc, uri, fresh);
            var req = c.options.proxy.request(hc, switch (method) {
                .post => .POST,
                .get => .GET,
                .delete => .DELETE,
            }, uri, with) catch |err| {
                if (with.connection) |kept| hc.connection_pool.release(kept, c.io);
                if (err == error.Canceled) return error.Canceled;
                if (err == error.TlsCertificateKeyUsageNotAllowed) c.setRootsError(err);
                if (err == error.AccessDenied and refused != null) refused.?.* = refusedSince(c.io, c.gpa, refused_before, uri.port orelse if (std.http.Client.Protocol.fromUri(uri) == .tls) @as(u16, 443) else 80);
                return null;
            };
            if (observe and with.connection == null) if (req.connection) |conn| c.commitPeer(conn.stream_reader.stream.socket.handle);
            req.accept_encoding = identity_only;
            const sending = if (body) |b| send: {
                req.transfer_encoding = .{ .content_length = b.len };
                break :send req.sendBodyComplete(b);
            } else req.sendBodiless();
            sending catch {
                const canceled = connectionCanceled(req.connection.?);
                req.connection.?.closing = true;
                req.deinit();
                if (canceled) return error.Canceled;
                if (fresh) return null;
                fresh = true;
                continue;
            };
            return req;
        }
    }

    /// A connection kept for `uri`'s server, taken from the pool, or null for
    /// a new one. Those kept that the server closed or reset while they sat
    /// idle are closed here, before anything is sent on them, and so is
    /// every one kept when `fresh` is set or the client sat idle past
    /// `max_idle_ms`.
    ///
    /// A proxy changes none of this. The pool keeps a connection under the
    /// host it reaches: a direct one under the server, and an HTTPS tunnel
    /// under the server too, so both are found here. Plain http through
    /// `http_proxy` is kept under the proxy's host, which this never asks
    /// for, so a request that must take the proxy never gets a direct
    /// connection here; `std.http` finds those itself.
    fn takeKept(c: *Client, hc: *std.http.Client, uri: std.Uri, fresh: bool) Io.Cancelable!?*std.http.Client.Connection {
        var host: [Io.net.HostName.max_len]u8 = undefined;
        const criteria = criteriaOf(uri, &host) orelse return null;
        const stale = fresh or c.markUsed() > c.options.max_idle_ms;
        const pool = &hc.connection_pool;
        while (try pool.findConnection(c.io, criteria)) |kept| {
            if (!stale and !closedByServer(kept)) return kept;
            kept.closing = true;
            pool.release(kept, c.io);
        }
        return null;
    }

    /// Why the last request never went out because its trusted roots did not
    /// load, or null when they loaded. The host shows it as the server's reason.
    pub fn rootsError(c: *Client) ?anyerror {
        c.used_lock.lockUncancelable(c.io);
        defer c.used_lock.unlock(c.io);
        return c.roots_error;
    }

    /// Why the last delivered `fetch` for `key` was refused before connecting, if it was.
    pub fn refusedError(c: *const Client, key: u64) ?[]const u8 {
        return if (c.held) |h| if (h == .fetched and h.fetched.key == key) h.fetched.refused else null else null;
    }

    pub fn serverPeer(c: *const Client) PeerKind {
        return c.server_peer.load(.acquire);
    }

    fn isProxied(c: *const Client, uri: std.Uri) bool {
        return if (c.options.proxy.routes) |r| r(uri) else if (std.http.Client.Protocol.fromUri(uri)) |p| (if (p == .plain) c.options.proxy.http else c.options.proxy.https) != null else false;
    }

    fn commitPeer(c: *Client, fd: Io.net.Socket.Handle) void {
        if (c.server_peer.load(.acquire) != .unknown) return;
        var s: Io.Threaded.PosixAddress = undefined;
        var len: std.posix.socklen_t = @sizeOf(Io.Threaded.PosixAddress);
        const addr = (if (comptime @import("builtin").is_test) if (test_peer) |f| f(fd) else null else null) orelse if (std.posix.errno(std.posix.system.getpeername(fd, &s.any, &len)) == .SUCCESS and (s.any.family == std.posix.AF.INET or s.any.family == std.posix.AF.INET6)) Io.Threaded.addressFromPosix(&s) else return;
        _ = c.server_peer.cmpxchgStrong(.unknown, if (discovery.isPublicAddress(addr)) .public else .private, .acq_rel, .acquire);
    }

    fn setRootsError(c: *Client, err: ?anyerror) void {
        c.used_lock.lockUncancelable(c.io);
        defer c.used_lock.unlock(c.io);
        c.roots_error = err;
    }

    /// Notes that a request starts or ends now, and returns how long none
    /// had before.
    fn markUsed(c: *Client) i64 {
        const at = now(c.io);
        c.used_lock.lockUncancelable(c.io);
        defer c.used_lock.unlock(c.io);
        const idle = at - c.last_used_ms;
        c.last_used_ms = at;
        return idle;
    }

    /// Reads a JSON body into `body` a step at a time, counting each step
    /// before it is read. One past `max_message` is `TooLong`.
    fn readBody(c: *Client, reader: *Io.Reader, read: *Read, body: *std.ArrayList(u8)) (Io.Cancelable || error{ TooLong, ReadFailed, OutOfMemory })!void {
        var adopted = false;
        while (true) {
            if (body.items.len == c.options.max_message) {
                _ = reader.peekByte() catch |err| switch (err) {
                    error.EndOfStream => return,
                    error.ReadFailed => return error.ReadFailed,
                };
                return error.TooLong;
            }
            const step = @min(c.budget.allowance, c.options.max_message - body.items.len);
            try c.budget.grow(c.io, read, body.items.len + step);
            if (read.large and !adopted) {
                c.budget.adopt(c.io, c.gpa, body);
                adopted = true;
            }
            // A move wipes the block it leaves.
            try body.ensureUnusedCapacity(c.wiping.allocator(), step);
            const dest = body.unusedCapacitySlice()[0..step];
            // A read that fails, or that a cancel ends, can first copy part
            // of the answer here, past the length `freeWiped` wipes.
            const n = reader.readSliceShort(dest) catch {
                std.crypto.secureZero(u8, dest);
                return error.ReadFailed;
            };
            body.items.len += n;
            if (n < step) return;
        }
    }

    fn fetchTask(c: *Client, key: u64, method: Method, uri: std.Uri, body: ?[]u8, content_type: []const u8, headers: []const std.http.Header, same_origin: bool) void {
        const got = c.fetchRun(key, method, uri, body, content_type, headers, same_origin) catch |err| switch (err) {
            error.Canceled => return,
        };
        c.put(.{ .fetched = got }) catch {};
    }

    fn fetchRun(c: *Client, key: u64, method: Method, uri: std.Uri, body: ?[]u8, content_type: []const u8, headers: []const std.http.Header, same_origin: bool) Io.Cancelable!@FieldType(Posted, "fetched") {
        const none: @FieldType(Posted, "fetched") = .{ .key = key };
        if (!http_headers.sendable(headers)) return none;
        defer _ = c.markUsed();
        const peer: PeerKind = if (c.isProxied(uri)) .private else c.server_peer.load(.acquire);
        const restrict = peer == .public or (peer == .unknown and !same_origin);
        var refused: ?[]u8 = null;
        var req = (try c.openSent(if (restrict) &c.fetch_http else &c.http, method, uri, .{
            .headers = .{ .content_type = if (body != null) .{ .override = content_type } else .default, .accept_encoding = .{ .override = "identity" } },
            .extra_headers = headers,
            .redirect_behavior = .unhandled,
        }, body, peer == .unknown and same_origin, if (restrict) &refused else null)) orelse return .{ .key = key, .refused = refused };
        defer endRequest(&req);
        var response = req.receiveHead(&.{}) catch |err| {
            const read_err = if (req.connection) |conn| conn.stream_reader.err else null;
            if (headEndsAsCancel(err, read_err)) return error.Canceled;
            return none;
        };
        var got: @FieldType(Posted, "fetched") = .{ .key = key, .status = @backingInt(response.head.status) };
        // A body that never finishes leaves the head's copies to this request.
        errdefer (Posted{ .fetched = got }).free(c.gpa);
        var challenge: std.ArrayList(u8) = .empty;
        defer challenge.deinit(c.gpa);
        var it = response.head.iterateHeaders();
        while (it.next()) |h| {
            if (got.location == null and std.ascii.eqlIgnoreCase(h.name, "location")) {
                got.location = c.gpa.dupe(u8, h.value) catch null;
            } else if (std.ascii.eqlIgnoreCase(h.name, "www-authenticate")) {
                if (challenge.items.len > 0) challenge.appendSlice(c.gpa, ", ") catch {};
                challenge.appendSlice(c.gpa, h.value) catch {};
            }
        }
        if (challenge.items.len > 0) got.challenge = challenge.toOwnedSlice(c.gpa) catch null;
        // The head's bytes don't outlive reading the body.
        if (response.head.content_type) |media| got.media = c.gpa.dupe(u8, media) catch null;
        // A fetch's answer can be the tokens themselves.
        var transfer: [64]u8 = undefined;
        defer std.crypto.secureZero(u8, &transfer);
        got.body = response.reader(&transfer).allocRemaining(c.wiping.allocator(), .limited(1 << 20)) catch |err| {
            if (err == error.ReadFailed and req.connection != null and connectionCanceled(req.connection.?)) return error.Canceled;
            return got;
        };
        return got;
    }

    /// Counts an event's buffer as it grows, a step of the allowance at a
    /// time, and gives a large one the spare.
    const Counter = struct {
        c: *Client,
        read: *Read,
        data: *std.ArrayList(u8),
        adopted: bool = false,

        pub fn grow(n: *Counter, held: usize) Io.Cancelable!void {
            if (held <= n.read.held) return;
            const step = n.c.budget.allowance;
            try n.c.budget.grow(n.c.io, n.read, @min(@divCeil(held, step) * step, n.c.options.max_message));
            if (n.read.large and !n.adopted) {
                n.c.budget.adopt(n.c.io, n.c.gpa, n.data);
                n.adopted = true;
            }
        }
    };

    fn readEvents(c: *Client, key: u64, status: u16, reader: *Io.Reader, connection: ?*std.http.Client.Connection) Io.Cancelable!Result {
        var parser: sse.Parser = .{};
        defer parser.deinit(c.gpa);
        // Each line is read onto the end of the event's buffer, which is
        // counted as it grows and posted as it is.
        var data: std.ArrayList(u8) = .empty;
        var read: Read = .{};
        var counter: Counter = .{ .c = c, .read = &read, .data = &data };
        defer {
            c.budget.drop(c.io, &read);
            freeWiped(c.gpa, &data);
        }
        var stream: lines.SseLines = .{};
        while (true) {
            const mark = data.items.len;
            // A move wipes the block it leaves.
            const got = stream.read(reader, c.wiping.allocator(), &data, c.options.max_message, &counter) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.ReadFailed => if (connection != null and connectionCanceled(connection.?))
                    return error.Canceled
                else
                    return .{ .status = status, .how = .broken },
                error.OutOfMemory => return .{ .status = status, .how = .broken },
            };
            if (got.too_long) return .{ .status = status, .how = .too_large };
            const event = parser.line(c.gpa, &data, mark) catch return .{ .status = status, .how = .broken };
            if (event) |e| {
                const event_id: ?[]u8 = if (e.id) |i| c.gpa.dupe(u8, i) catch return .{ .status = status, .how = .broken } else null;
                var posted: ?[]u8 = null;
                if (e.data != null and data.items.len > 0) {
                    const len = data.items.len;
                    c.budget.post(c.io, &read, len) catch |err| {
                        if (event_id) |i| c.gpa.free(i);
                        return err;
                    };
                    counter.adopted = false;
                    posted = takeWiped(c.gpa, &data) catch {
                        c.budget.give(c.io, len);
                        if (event_id) |i| c.gpa.free(i);
                        return .{ .status = status, .how = .broken };
                    };
                } else data.clearRetainingCapacity();
                if (posted != null or event_id != null or e.retry_ms != null)
                    try c.put(.{ .event = .{ .key = key, .status = status, .data = posted, .event_id = event_id, .retry_ms = e.retry_ms } });
            }
            // A buffer that holds no data doesn't keep the large read, or
            // the memory it counted.
            if (read.large and data.items.len == 0) {
                c.budget.drop(c.io, &read);
                freeWiped(c.gpa, &data);
                counter.adopted = false;
            }
            if (got.at_end) return .{ .status = status, .how = .complete };
        }
    }
};

test {
    // Behavior is tested against real servers by the Bun driver and the
    // conformance suite; this makes sure every declaration compiles.
    std.testing.refAllDecls(Client);
}

/// Frees an answer's buffer, wiping its items. Nothing past them ever held a
/// byte: `readBody` and `SseLines.read` only append, `readBody` wipes what a
/// failed read copied past the items, the SSE parser wipes
/// what it cuts, and the budget wipes its spare when it keeps it. So only the
/// bytes used are wiped, never the room `readBody` reserves past them.
fn freeWiped(gpa: std.mem.Allocator, list: *std.ArrayList(u8)) void {
    std.crypto.secureZero(u8, list.items);
    list.deinit(gpa);
    list.* = .empty;
}

/// An answer's items in a block of their own length, which the caller owns,
/// and `list` left empty. Shrinking in place gives back only room that held
/// nothing (see `freeWiped`); a move wipes the items it leaves.
fn takeWiped(gpa: std.mem.Allocator, list: *std.ArrayList(u8)) std.mem.Allocator.Error![]u8 {
    const block = list.allocatedSlice();
    const len = list.items.len;
    if (gpa.resize(block, len)) {
        list.* = .empty;
        return block[0..len];
    }
    const out = try gpa.alloc(u8, len);
    @memcpy(out, list.items);
    freeWiped(gpa, list);
    return out;
}

/// Ends `req`, closing its connection when it sent a body and its answer was
/// never read. `std.http` reads such an answer to its end to keep the
/// connection, and one without a length runs until the server closes it, so
/// that read could wait forever; Zig 0.17.0 closed the connection instead.
/// A connection kept for the next request is wiped of what it holds of `req`.
fn endRequest(req: *std.http.Client.Request) void {
    if (req.method.requestHasBody() and req.reader.state == .received_head) {
        if (req.connection) |connection| connection.closing = true;
    }
    const client = req.client;
    const kept_node: ?*std.DoublyLinkedList.Node = if (req.connection) |connection| &connection.pool_node else null;
    req.deinit();
    if (kept_node) |node| wipeIfIdle(client, node);
}

/// A connection kept for the next request holds the last request's head and
/// body, with their credentials, and the last answer, such as a token
/// endpoint's, so those bytes are wiped while it waits (`RULES.md` S3).
/// `std.http` reads the rest of the answer and puts the connection back in
/// the pool inside `deinit`, and another request can take it from there at
/// once, so the wipe runs after `deinit`, under the pool's lock, and only on
/// a connection still waiting there. The node is only compared: a connection
/// closed instead of kept is freed, and is never read. The engine imports
/// only `std`, so it keeps this copy of `src/core/shared/http_pool.zig`'s.
fn wipeIfIdle(client: *std.http.Client, kept_node: *std.DoublyLinkedList.Node) void {
    const pool = &client.connection_pool;
    pool.mutex.lockUncancelable(client.io);
    defer pool.mutex.unlock(client.io);
    var next = pool.free.first;
    while (next) |node| : (next = node.next) {
        if (node != kept_node) continue;
        wipeSpent(@alignCast(@fieldParentPtr("pool_node", node)));
        return;
    }
}

/// Zeroes what an idle connection's plaintext buffers hold that no read or
/// write needs again: all that its writer sent, and all that its reader
/// handed out or holds past what it read. Bytes read but not yet handed out
/// stay for the next read, where `closedByServer` looks, and the buffer
/// positions do not change. Under TLS these are the buffers before
/// encryption and after decryption.
fn wipeSpent(connection: *std.http.Client.Connection) void {
    const writer = connection.writer();
    std.crypto.secureZero(u8, writer.buffer[writer.end..]);
    const reader = connection.reader();
    std.crypto.secureZero(u8, reader.buffer[0..reader.seek]);
    std.crypto.secureZero(u8, reader.buffer[reader.end..]);
}

fn now(io: Io) i64 {
    return Io.Clock.awake.now(io).toMilliseconds();
}

/// Whether the server closed or reset a kept connection while it sat idle.
/// Nothing is due on one between requests, so anything to read, its end
/// included, means it can't carry another.
fn closedByServer(kept: *std.http.Client.Connection) bool {
    if (kept.reader().bufferedLen() > 0 or kept.stream_reader.interface.bufferedLen() > 0) return true;
    var ready = [_]std.posix.pollfd{.{ .fd = kept.stream_reader.stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    return (std.posix.poll(&ready, 0) catch return true) > 0;
}

/// `url` as `std.Uri.parse` reads it, but with no host when it starts with
/// `[` and anything but a port follows the `]` (`elicitation_url`'s rule):
/// `std.Uri.parse` drops that part, so it reads `http://[::1].evil.example/`
/// as `[::1]`. A request to a URL with no host fails before it connects.
/// A space or control character is refused: the request line holds the
/// path as written, so a CR or LF in it would add a header.
fn parseUrl(url: []const u8) error{InvalidUrl}!std.Uri {
    if (elicitation_url.hasSpaceOrControl(url)) return error.InvalidUrl;
    var uri = std.Uri.parse(url) catch return error.InvalidUrl;
    if (elicitation_url.bracketedAuthorityIsBad(url) or elicitation_url.authorityPortIsBad(url)) uri.host = null;
    return uri;
}

/// `std.http` reads a host name only as letters, digits, dots and hyphens,
/// so it refuses `[::1]`, the IPv6 loopback address as a URL writes it. Its
/// lookup takes an address as a name, so a connection to `::1` opens, and
/// is kept, under this one. The host's direct request opens it there
/// (`host.zig` directRequest).
pub const ipv6_loopback: Io.net.HostName = .{ .bytes = "::1" };

/// Whether `uri` is plain http to `[::1]` with no user name or password, its
/// host as written, never percent-decoded. That is the only IPv6 literal
/// the client connects to: https to one, or any other, fails as it did.
/// The scheme is std's own spelling, since `client.request` speaks no
/// other: a connection opened for `HTTP://[::1]` would carry no request.
pub fn isIpv6Loopback(uri: std.Uri) bool {
    if (!std.mem.eql(u8, uri.scheme, "http")) return false;
    if (uri.user != null or uri.password != null) return false;
    const written = switch (uri.host orelse return false) {
        .raw, .percent_encoded => |bytes| bytes,
    };
    return std.mem.eql(u8, written, "[::1]");
}

/// Where a connection to `uri`'s server goes, as `std.http`'s pool keeps
/// it, or null when `std.http` can't connect to it. The host's bytes are
/// `buffer`'s or static.
fn criteriaOf(uri: std.Uri, buffer: *[Io.net.HostName.max_len]u8) ?std.http.Client.ConnectionPool.Criteria {
    const protocol = std.http.Client.Protocol.fromUri(uri) orelse return null;
    const host = if (isIpv6Loopback(uri)) ipv6_loopback else Io.net.HostName.fromUri(uri, buffer) catch return null;
    return .{
        .host = host,
        .port = uri.port orelse switch (protocol) {
            .plain => 80,
            .tls => 443,
        },
        .protocol = protocol,
    };
}

/// A Content-Type naming JSON, with any parameters such as `charset`.
pub fn isJson(media: []const u8) bool {
    const end = std.mem.findScalar(u8, media, ';') orelse media.len;
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, media[0..end], " \t"), "application/json");
}

/// Whether a failed reply head is a cancel. `receiveHead` reports a read the
/// cancel interrupted as `ReadFailed`, and the connection's reader keeps the
/// cancel it saw; a connect it makes itself returns the cancel as it is. A
/// cancel ends the request with no word (RULES.md D6), not as a broken
/// connection.
fn headEndsAsCancel(err: anyerror, read_err: ?Io.net.Stream.Reader.Error) bool {
    if (err != error.ReadFailed) return err == error.Canceled;
    const seen = read_err orelse return false;
    return seen == error.Canceled;
}
/// Whether a failed read or send on `connection` was a cancel: the socket's
/// reader and writer each keep the cancel they saw behind `ReadFailed` or
/// `WriteFailed`.
fn connectionCanceled(connection: *const std.http.Client.Connection) bool {
    if (connection.stream_reader.err) |err| if (err == error.Canceled) return true;
    if (connection.stream_writer.err) |err| if (err == error.Canceled) return true;
    return false;
}

pub const PeerKind = enum(u8) { unknown, public, private };
var test_peer: if (@import("builtin").is_test) ?*const fn (Io.net.Socket.Handle) ?Io.net.IpAddress else void = if (@import("builtin").is_test) null else {};
var connect_hook: struct {
    lock: Io.Mutex = .init,
    slots: [if (@import("builtin").is_test) 8 else 2]struct { inner: std.atomic.Value(?*const Io.VTable) = .init(null), vt: Io.VTable = undefined } = @splat(.{}),
    seq: std.atomic.Value(u64) = .init(0),
    refused: [8]struct { seq: u64 = 0, addr: Io.net.IpAddress = .{ .ip4 = .unspecified(0) } } = @splat(.{}),
} = .{};

fn wrapPublicIo(io: Io) Io {
    connect_hook.lock.lockUncancelable(io);
    defer connect_hook.lock.unlock(io);
    inline for (&connect_hook.slots, 0..) |*s, i| if (s.inner.load(.monotonic)) |v| {
        if (io.vtable == &s.vt) return io else if (v == io.vtable) return .{ .userdata = io.userdata, .vtable = &s.vt };
    } else {
        s.vt = io.vtable.*;
        s.vt.netConnectIp = struct {
            fn call(u: ?*anyopaque, a: *const Io.net.IpAddress, o: Io.net.IpAddress.ConnectOptions) Io.net.IpAddress.ConnectError!Io.net.Socket {
                return publicConnect(i, u, a, o);
            }
        }.call;
        s.inner.store(io.vtable, .release);
        return .{ .userdata = io.userdata, .vtable = &s.vt };
    };
    unreachable;
}

fn publicConnect(slot: usize, u: ?*anyopaque, a: *const Io.net.IpAddress, o: Io.net.IpAddress.ConnectOptions) Io.net.IpAddress.ConnectError!Io.net.Socket {
    const inner = connect_hook.slots[slot].inner.load(.acquire).?;
    if (discovery.isPublicAddress(a.*)) return inner.netConnectIp(u, a, o);
    connect_hook.lock.lockUncancelable(.{ .userdata = u, .vtable = inner });
    const seq = connect_hook.seq.fetchAdd(1, .acq_rel) + 1;
    connect_hook.refused[@as(u3, @truncate(seq))] = .{ .seq = seq, .addr = a.* };
    connect_hook.lock.unlock(.{ .userdata = u, .vtable = inner });
    return error.AccessDenied;
}

fn refusedSince(io: Io, gpa: std.mem.Allocator, before: u64, port: u16) ?[]u8 {
    var addr: ?Io.net.IpAddress = null;
    connect_hook.lock.lockUncancelable(io);
    for (0..connect_hook.refused.len) |k| {
        const r = connect_hook.refused[@as(u3, @truncate(connect_hook.seq.load(.monotonic) -% k))];
        if (r.seq <= before) break;
        if (addr == null or (addr.?.getPort() != port and r.addr.getPort() == port)) addr = r.addr;
    }
    connect_hook.lock.unlock(io);
    var buf: [96]u8 = undefined;
    return gpa.dupe(u8, std.mem.print(&buf, "refused private address {f}", .{addr orelse return null}) catch return null) catch null;
}

fn initialPeer(url: []const u8) PeerKind {
    const u = discovery.parseUrl(url) orelse return .unknown;
    if (Io.net.IpAddress.parse(u.host, 0)) |a| return if (discovery.isPublicAddress(a)) .public else .private else |_| {}
    return if (std.ascii.eqlIgnoreCase(u.host, "localhost") or std.ascii.endsWithIgnoreCase(u.host, ".localhost")) .private else .unknown;
}

const testing = std.testing;
/// The longest a test waits for a signal before it fails.
const test_wait_seconds = 5;
/// The same wait in milliseconds, for the calls that take one.
const test_wait_ms = test_wait_seconds * std.time.ms_per_s;
/// The wait for a request that a fake server answers only after several
/// other things have happened.
const long_wait_ms = 10_000;
/// The wait where the test expects a timeout, so no event arrives within it.
const quick_wait_ms = 20;
/// The quiet window after a cancel, long enough for a stray event to show.
const quiet_wait_ms = 200;
/// How long the test waits for the readers to fill the budget before it asks
/// for the next answer.
const server_wait_ms = 500;
/// The wait between the two requests that let an idle budget expire.
const poll_step_ms = 20;

/// Blocks until the enclosing test cancels this server task, keeping a
/// connection open without a fixed-duration sleep (RULES.md V6).
fn waitUntilCanceled() Io.Cancelable!void {
    var never: std.Io.Event = .unset;
    return never.wait(testing.io);
}

/// How long one poll waits while a test watches a socket, and how much of the
/// test's wait each one takes.
const drop_poll_step_ms = 20;

/// Waits for `event`, which a test server sets, and fails the test when it
/// does not come (RULES.md V6).
fn waitFor(event: *std.Io.Event) !void {
    event.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(test_wait_seconds), .clock = .awake } }) catch return error.TestSignalNeverCame;
}

test "only application/json, with or without parameters, is JSON" {
    for ([_][]const u8{ "application/json", "Application/JSON", "application/json; charset=utf-8", "application/json;charset=UTF-8" }) |m| try testing.expect(isJson(m));
    for ([_][]const u8{ "", "text/plain", "text/json", "application/json-rpc", "application/jsonx", "text/event-stream" }) |m| try testing.expect(!isJson(m));
}

test "a header that can't go out as it is never does, and the request ends refused" {
    // Nothing listens on port 1, so a request that does go out breaks.
    var c: Client = undefined;
    try c.init(testing.io, testing.allocator, .{ .url = "http://127.0.0.1:1/mcp" });
    defer c.deinit();
    for ([_][]const u8{ "a\r\nb", "a\nInjected: yes" }, 1..) |value, key| {
        try c.send(key, .post, "{}", &.{.{ .name = "X-Team", .value = value }});
        try testing.expectEqual(Ending.http_failure, (try c.next(long_wait_ms)).ended.how);
    }
    try c.send(3, .post, "{}", &.{.{ .name = "X-Team", .value = "a b\tc" }});
    try testing.expectEqual(Ending.broken, (try c.next(long_wait_ms)).ended.how);
    // A sign-in request is refused too: there, CR LF would abort in `std.http`.
    try c.fetch(4, .post, "http://127.0.0.1:1/token", "x", "text/plain", &.{.{ .name = "X-Team", .value = "a\r\nb" }});
    try testing.expectEqual(@as(u16, 0), (try c.next(long_wait_ms)).fetched.status);
}

test "a request whose trusted roots don't load never goes out, and the client says why until they load" {
    const Roots = struct {
        var fail = true;
        fn prepare(_: *std.http.Client, _: std.Uri) anyerror!void {
            if (fail) return error.SslCertFileUnusable;
        }
    };
    // Nothing listens on port 1, so a request that does go out breaks.
    var c: Client = undefined;
    try c.init(testing.io, testing.allocator, .{ .url = "http://127.0.0.1:1/mcp", .prepare_tls = &Roots.prepare });
    defer c.deinit();
    try testing.expectEqual(@as(?anyerror, null), c.rootsError());
    try c.send(1, .post, "{}", &.{});
    try testing.expectEqual(Ending.broken, (try c.next(long_wait_ms)).ended.how);
    try testing.expectEqual(@as(?anyerror, error.SslCertFileUnusable), c.rootsError());
    Roots.fail = false;
    try c.send(2, .post, "{}", &.{});
    try testing.expectEqual(Ending.broken, (try c.next(long_wait_ms)).ended.how);
    try testing.expectEqual(@as(?anyerror, null), c.rootsError());
}

test "a request past the slots waits for one, oldest first, and one cancelled while it waits never goes out" {
    // Nothing listens on port 1, so each request ends as soon as it goes out.
    var c: Client = undefined;
    try c.init(testing.io, testing.allocator, .{ .url = "http://127.0.0.1:1/mcp", .max_in_flight = 1 });
    defer c.deinit();
    for (1..5) |key| try c.send(key, .post, "{}", &.{});
    c.cancel(3);
    for ([_]u64{ 1, 2, 4 }) |key| try testing.expectEqual(key, (try c.next(long_wait_ms)).ended.key);
    try testing.expect((try c.next(quiet_wait_ms)) == .timeout);
    // Cancelling the one in flight lets the next one in.
    try c.send(5, .post, "{}", &.{});
    try c.send(6, .post, "{}", &.{});
    c.cancel(5);
    try testing.expectEqual(@as(u64, 6), (try c.next(long_wait_ms)).ended.key);
}

test "a request's end wakes a timed wait at once, with or without a shared bell" {
    // With one, as when the engine closes a server, the shared bell rings too.
    var shared: Bell = undefined;
    shared.init(testing.io);
    for ([_]?*Bell{ null, &shared }) |bell| {
        var c: Client = undefined;
        try c.init(testing.io, testing.allocator, .{ .url = "http://127.0.0.1:1/mcp", .bell = bell });
        defer c.deinit();
        const started = now(testing.io);
        try c.send(1, .post, "{}", &.{});
        try testing.expectEqual(Ending.broken, (try c.next(long_wait_ms)).ended.how);
        try testing.expect(now(testing.io) - started < 3_000);
    }
    try testing.expect(shared.rung);
}

/// Answers one request on `server` with `count` SSE notifications of 45
/// bytes, then the response, and closes.
fn serveEvents(server: *Io.net.Server, count: usize) !void {
    const stream = try server.accept(testing.io);
    defer stream.close(testing.io);
    var in: [4096]u8 = undefined;
    var r = stream.reader(testing.io, &in);
    while ((try r.interface.takeDelimiterInclusive('\n')).len > 2) {}
    var out: [1024]u8 = undefined;
    var w = stream.writer(testing.io, &out);
    try w.interface.writeAll("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\n\r\n");
    for (0..count) |_| try w.interface.writeAll("data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/n\"}\n\n");
    try w.interface.writeAll("data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n");
    try w.interface.flush();
}

/// Answers one request on `server` with `body` as `content_type`, and closes.
fn serveBody(server: *Io.net.Server, content_type: []const u8, body: []const u8) !void {
    return serveStatusBody(server, "200 OK", content_type, body);
}

fn serveStatusBody(server: *Io.net.Server, status: []const u8, content_type: []const u8, body: []const u8) !void {
    const stream = try server.accept(testing.io);
    defer stream.close(testing.io);
    var in: [4096]u8 = undefined;
    var r = stream.reader(testing.io, &in);
    while ((try r.interface.takeDelimiterInclusive('\n')).len > 2) {}
    var out: [1024]u8 = undefined;
    var w = stream.writer(testing.io, &out);
    try w.interface.print("HTTP/1.1 {s}\r\ncontent-type: {s}\r\nconnection: close\r\n\r\n", .{ status, content_type });
    try w.interface.writeAll(body);
    try w.interface.flush();
}

test "an answer over max_message ends too_large, not broken, in a JSON body and in an SSE event" {
    const pad: [200]u8 = @splat('x');
    const json = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"t\":\"" ++ pad ++ "\"}}";
    const Case = struct { content_type: []const u8, body: []const u8 };
    for ([_]Case{
        .{ .content_type = "application/json", .body = json },
        .{ .content_type = "text/event-stream", .body = "id: e1\ndata: " ++ json ++ "\n\n" },
    }) |case| {
        var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var server = try address.listen(testing.io, .{ .reuse_address = true });
        defer server.deinit(testing.io);
        var serving = try testing.io.concurrent(serveBody, .{ &server, case.content_type, case.body });
        defer serving.cancel(testing.io) catch {};
        var url: [64]u8 = undefined;
        var c: Client = undefined;
        try c.init(testing.io, testing.allocator, .{ .url = try std.mem.print(&url, "http://127.0.0.1:{d}/mcp", .{server.socket.address.getPort()}), .max_message = 64 });
        defer c.deinit();
        try c.send(1, .post, "{}", &.{});
        while (true) switch (try c.next(test_wait_ms)) {
            .ended => |e| {
                try testing.expectEqual(Ending.too_large, e.how);
                break;
            },
            .timeout => return error.TestTimeout,
            else => {},
        };
    }
}

test "a 200 body that is no JSON-RPC message ends unreadable, and an SSE event that is none comes as refused" {
    const Case = struct { content_type: []const u8, body: []const u8 };
    for ([_]Case{
        .{ .content_type = "application/json", .body = "not json at all" },
        .{ .content_type = "application/json", .body = "{\"jsonrpc\":\"1.0\",\"id\":1,\"result\":{}}" },
        .{ .content_type = "text/event-stream", .body = "id: e1\nretry: 50\ndata: not json at all\n\n" },
    }, 0..) |case, n| {
        var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var server = try address.listen(testing.io, .{ .reuse_address = true });
        defer server.deinit(testing.io);
        var serving = try testing.io.concurrent(serveBody, .{ &server, case.content_type, case.body });
        defer serving.cancel(testing.io) catch {};
        var url: [64]u8 = undefined;
        var c: Client = undefined;
        try c.init(testing.io, testing.allocator, .{ .url = try std.mem.print(&url, "http://127.0.0.1:{d}/mcp", .{server.socket.address.getPort()}) });
        defer c.deinit();
        try c.send(1, .post, "{}", &.{});
        var refused = false;
        while (true) switch (try c.next(test_wait_ms)) {
            .refused => |r| {
                // The event's own bytes and ids, not an ending: the engine decides what it was.
                try testing.expectEqual(@as(usize, 2), n);
                try testing.expectEqualStrings("not json at all", r.bytes);
                try testing.expectEqualStrings("e1", r.event_id.?);
                try testing.expectEqual(@as(?u32, 50), r.retry_ms);
                refused = true;
            },
            .ended => |e| {
                try testing.expectEqual(if (n == 2) Ending.complete else Ending.unreadable, e.how);
                try testing.expectEqual(n == 2, refused);
                break;
            },
            .timeout => return error.TestTimeout,
            else => {},
        };
    }
}

test "an error status whose JSON body is no JSON-RPC message stays an http_failure: the server did not answer the request" {
    var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(testing.io, .{ .reuse_address = true });
    defer server.deinit(testing.io);
    var serving = try testing.io.concurrent(serveStatusBody, .{ &server, "500 Internal Server Error", "application/json", "{\"error\":\"boom\"}" });
    defer serving.cancel(testing.io) catch {};
    var url: [64]u8 = undefined;
    var c: Client = undefined;
    try c.init(testing.io, testing.allocator, .{ .url = try std.mem.print(&url, "http://127.0.0.1:{d}/mcp", .{server.socket.address.getPort()}) });
    defer c.deinit();
    try c.send(1, .post, "{}", &.{});
    while (true) switch (try c.next(test_wait_ms)) {
        .ended => |e| {
            try testing.expectEqual(@as(u16, 500), e.status);
            try testing.expectEqual(Ending.http_failure, e.how);
            break;
        },
        .timeout => return error.TestTimeout,
        else => {},
    };
}

/// `testing.allocator` that looks at each block as it is given back and
/// counts the ones that still hold `needle`. It never resizes or remaps, so
/// every growth gives back a block for it to look at, as a realloc that
/// moves does. For the engine's tests only.
pub const ReleaseScan = struct {
    needle: []const u8,
    released: std.atomic.Value(usize) = .init(0),
    holding: std.atomic.Value(usize) = .init(0),

    pub fn allocator(s: *ReleaseScan) std.mem.Allocator {
        return .{ .ptr = s, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }

    fn alloc(_: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        return testing.allocator.rawAlloc(len, a, ra);
    }

    fn free(ctx: *anyopaque, memory: []u8, a: std.mem.Alignment, ra: usize) void {
        const s: *ReleaseScan = @ptrCast(@alignCast(ctx));
        _ = s.released.fetchAdd(1, .monotonic);
        if (std.mem.find(u8, memory, s.needle) != null) _ = s.holding.fetchAdd(1, .monotonic);
        testing.allocator.rawFree(memory, a, ra);
    }

    pub fn expectWiped(s: *const ReleaseScan) !void {
        try testing.expect(s.released.load(.monotonic) > 0);
        try testing.expectEqual(@as(usize, 0), s.holding.load(.monotonic));
    }
};

/// Reads one request on `server`, head and body, answers it with `status`
/// and `body` as JSON, and closes.
fn serveRead(server: *Io.net.Server, status: []const u8, body: []const u8) !void {
    const stream = try server.accept(testing.io);
    defer stream.close(testing.io);
    var in: [4096]u8 = undefined;
    var r = stream.reader(testing.io, &in);
    try readRequest(&r.interface);
    var out: [1024]u8 = undefined;
    var w = stream.writer(testing.io, &out);
    try w.interface.print("HTTP/1.1 {s}\r\ncontent-type: application/json\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n", .{ status, body.len });
    try w.interface.writeAll(body);
    try w.interface.flush();
}

test "a fetch that sends a credential gives back wiped every block that held it, its answer that quotes it too" {
    // Safe build modes overwrite every block `free` gives back, so this test
    // tells a wipe from that overwrite only in ReleaseFast and ReleaseSmall builds.
    const token = "SECRET_MARK-mcp-token";
    // Long enough that the answer grows through several blocks as it is read.
    const pad: [6000]u8 = @splat('x');
    const answer = "{\"error\":\"invalid_grant\",\"error_description\":\"" ++ token ++ " was refused\",\"pad\":\"" ++ pad ++ "\"}";
    var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(testing.io, .{ .reuse_address = true });
    defer server.deinit(testing.io);
    var serving = try testing.io.concurrent(serveRead, .{ &server, "400 Bad Request", answer });
    // The test checks the answer the client read; an error the server task
    // returns once it is cancelled after that changes nothing it checks.
    defer serving.cancel(testing.io) catch {};
    var url: [64]u8 = undefined;
    const token_url = try std.mem.print(&url, "http://127.0.0.1:{d}/token", .{server.socket.address.getPort()});
    var scan: ReleaseScan = .{ .needle = token };
    {
        var c: Client = undefined;
        try c.init(testing.io, scan.allocator(), .{ .url = token_url });
        defer c.deinit();
        try c.fetch(1, .post, token_url, "grant_type=refresh_token&refresh_token=" ++ token, "application/x-www-form-urlencoded", &.{
            .{ .name = "authorization", .value = "Bearer " ++ token },
        });
        while (true) switch (try c.next(test_wait_ms)) {
            .fetched => |f| {
                try testing.expectEqual(@as(u16, 400), f.status);
                try testing.expectEqualStrings(answer, f.body);
                break;
            },
            .timeout => return error.TestTimeout,
            else => {},
        };
    }
    try scan.expectWiped();
}

/// `testing.allocator` that keeps a list of the blocks it handed out and has
/// not got back, so a test can ask whether a block still held holds `needle`.
/// Safe to use from the client's tasks. For the engine's tests only.
pub const HeldScan = struct {
    needle: []const u8,
    lock: std.atomic.Value(bool) = .init(false),
    blocks: [max_blocks][]u8 = undefined,
    owners: [max_blocks]std.Thread.Id = undefined,
    len: usize = 0,

    const max_blocks = 256;

    pub fn allocator(s: *HeldScan) std.mem.Allocator {
        return .{ .ptr = s, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }

    fn take(s: *HeldScan) void {
        while (s.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
    }

    fn give(s: *HeldScan) void {
        s.lock.store(false, .release);
    }

    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const s: *HeldScan = @ptrCast(@alignCast(ctx));
        const p = testing.allocator.rawAlloc(len, a, ra) orelse return null;
        s.take();
        defer s.give();
        // A block the list can't name would go unchecked, so it fails instead.
        if (s.len == max_blocks) {
            testing.allocator.rawFree(p[0..len], a, ra);
            return null;
        }
        s.blocks[s.len] = p[0..len];
        s.owners[s.len] = std.Thread.getCurrentId();
        s.len += 1;
        return p;
    }

    fn free(ctx: *anyopaque, memory: []u8, a: std.mem.Alignment, ra: usize) void {
        const s: *HeldScan = @ptrCast(@alignCast(ctx));
        s.take();
        for (s.blocks[0..s.len], 0..) |b, i| if (b.ptr == memory.ptr) {
            s.blocks[i] = s.blocks[s.len - 1];
            s.owners[i] = s.owners[s.len - 1];
            s.len -= 1;
            break;
        };
        s.give();
        testing.allocator.rawFree(memory, a, ra);
    }

    /// How many blocks allocated on the calling thread and still held hold
    /// `needle`. Safe while worker tasks mutate their own HTTP connection
    /// buffers, because main-thread allocations (slot arenas and client-level
    /// buffers) are not written by workers.
    fn holdingFromCurrentThread(s: *HeldScan) usize {
        const me = std.Thread.getCurrentId();
        s.take();
        defer s.give();
        var count: usize = 0;
        for (s.blocks[0..s.len], s.owners[0..s.len]) |b, owner| {
            if (owner == me and std.mem.find(u8, b, s.needle) != null) count += 1;
        }
        return count;
    }

    /// How many blocks still held hold `needle`. Callers must only invoke this
    /// when no background task is mutating allocated blocks (otherwise scanning
    /// every live block's bytes races with active writes).
    pub fn holding(s: *HeldScan) usize {
        s.take();
        defer s.give();
        var count: usize = 0;
        for (s.blocks[0..s.len]) |b| {
            if (std.mem.find(u8, b, s.needle) != null) count += 1;
        }
        return count;
    }
};

/// Answers `count` requests on `server`, one connection each, with `body`.
fn serveReads(server: *Io.net.Server, count: usize, body: []const u8) !void {
    for (0..count) |_| try serveRead(server, "200 OK", body);
}

test "a request's copies of its credential go once it ends, not kept for its slot's next request" {
    const token = "SECRET_MARK-mcp-token";
    var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(testing.io, .{ .reuse_address = true });
    defer server.deinit(testing.io);
    // Each answer closes its connection, so no kept connection holds the request.
    var serving = try testing.io.concurrent(serveReads, .{ &server, 2, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}" });
    // The test checks what the client holds; an error the server task returns
    // once it is cancelled after that changes nothing it checks.
    defer serving.cancel(testing.io) catch {};
    var url: [64]u8 = undefined;
    const mcp_url = try std.mem.print(&url, "http://127.0.0.1:{d}/mcp", .{server.socket.address.getPort()});
    var scan: HeldScan = .{ .needle = token };
    var c: Client = undefined;
    try c.init(testing.io, scan.allocator(), .{ .url = mcp_url });
    defer c.deinit();

    try c.send(1, .post, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"note\":\"" ++ token ++ "\"}}", &.{
        .{ .name = "authorization", .value = "Bearer " ++ token },
    });
    while (true) switch (try c.next(test_wait_ms)) {
        .ended => |e| {
            try testing.expectEqual(Ending.complete, e.how);
            break;
        },
        .timeout => return error.TestTimeout,
        else => {},
    };
    try testing.expectEqual(@as(usize, 0), scan.holding());

    try c.fetch(2, .post, mcp_url, "grant_type=refresh_token&refresh_token=" ++ token, "application/x-www-form-urlencoded", &.{
        .{ .name = "authorization", .value = "Basic " ++ token },
    });
    while (true) switch (try c.next(test_wait_ms)) {
        .fetched => |f| {
            try testing.expectEqual(@as(u16, 200), f.status);
            break;
        },
        .timeout => return error.TestTimeout,
        else => {},
    };
    try testing.expectEqual(@as(usize, 0), scan.holding());
}

/// Sends one running request carrying `token` to a server that never answers
/// and cancels it with no peer in flight: `cancel` joins the sole worker task,
/// so full `scan.holding()` scans every live block across all threads (slot
/// arenas, client buffers, and worker-allocated HTTP buffers) immediately.
fn expectSingleRunningCancelGivesBack() !void {
    const token = "SECRET_MARK-mcp-token";
    var silent: Silent = undefined;
    try silent.start();
    defer silent.stop();
    var scan: HeldScan = .{ .needle = token };
    var c: Client = undefined;
    try c.init(testing.io, scan.allocator(), .{ .url = silent.url, .max_in_flight = 1 });
    defer c.deinit();
    const with_token: []const std.http.Header = &.{.{ .name = "authorization", .value = "Bearer " ++ token }};
    const body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}";
    try c.send(1, .post, body, with_token);
    try silent.reading.wait(testing.io);
    try testing.expect(scan.holdingFromCurrentThread() > 0);
    c.cancel(1);
    try testing.expectEqual(@as(usize, 0), scan.holding());
}

/// Sends two requests, one slot apart, to a server that never answers, and
/// cancels the one `which` names, the only one whose header holds the
/// credential: every main-thread block (target and peer slot arenas plus
/// client-level buffers) is scanned immediately after `cancel(target_key)`
/// while the peer is still live, and all live blocks are scanned again once
/// the peer stops.
fn expectCancelGivesBack(which: enum { running, waiting }) !void {
    const token = "SECRET_MARK-mcp-token";
    var silent: Silent = undefined;
    try silent.start();
    defer silent.stop();
    var scan: HeldScan = .{ .needle = token };
    var c: Client = undefined;
    try c.init(testing.io, scan.allocator(), .{ .url = silent.url, .max_in_flight = 1 });
    defer c.deinit();
    const with_token: []const std.http.Header = &.{.{ .name = "authorization", .value = "Bearer " ++ token }};
    const without: []const std.http.Header = &.{};
    const body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}";
    try c.send(1, .post, body, if (which == .running) with_token else without);
    try silent.reading.wait(testing.io);
    try c.send(2, .post, body, if (which == .waiting) with_token else without);
    const target_key: u64 = if (which == .running) 1 else 2;
    const other_key: u64 = if (which == .running) 2 else 1;
    try testing.expect(scan.holdingFromCurrentThread() > 0);
    c.cancel(target_key);
    try testing.expectEqual(@as(usize, 0), scan.holdingFromCurrentThread());
    c.cancel(other_key);
    try testing.expectEqual(@as(usize, 0), scan.holding());
}

test "a request cancelled while it runs gives back its copies of its credential at once" {
    try expectSingleRunningCancelGivesBack();
    try expectCancelGivesBack(.running);
}

test "a request cancelled while it waits for a slot gives back its copies of its credential at once" {
    try expectCancelGivesBack(.waiting);
}

test "a fetch whose URL cannot be sent gives back its copy of that URL at once" {
    const token = "SECRET_MARK-mcp-token";
    var scan: HeldScan = .{ .needle = token };
    var c: Client = undefined;
    try c.init(testing.io, scan.allocator(), .{ .url = "http://127.0.0.1:9/mcp" });
    defer c.deinit();
    try testing.expectError(error.InvalidUrl, c.fetch(1, .post, "http://127.0.0.1:9/token?code=" ++ token ++ " x", "{}", "application/json", &.{
        .{ .name = "authorization", .value = "Bearer " ++ token },
    }));
    try testing.expectEqual(@as(usize, 0), scan.holding());
}

test "cancel drops and wipes a queued JSON answer quoting the credential at once" {
    const token = "SECRET_MARK-mcp-queued-answer";
    const answer = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"echo\":\"Bearer " ++ token ++ "\"}}";
    var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(testing.io, .{ .reuse_address = true });
    defer server.deinit(testing.io);
    var serving = try testing.io.concurrent(serveRead, .{ &server, "200 OK", answer });
    // The test checks what the client holds; an error the server task returns
    // once cancelled after that changes nothing it checks.
    defer serving.cancel(testing.io) catch {};
    var url: [64]u8 = undefined;
    const mcp_url = try std.mem.print(&url, "http://127.0.0.1:{d}/mcp", .{server.socket.address.getPort()});
    var scan: HeldScan = .{ .needle = token };
    var c: Client = undefined;
    try c.init(testing.io, scan.allocator(), .{ .url = mcp_url });
    defer c.deinit();

    try c.send(1, .post, "{}", &.{.{ .name = "authorization", .value = "Bearer " ++ token }});
    // Wait for the worker to post the answer to `c.queue` without polling it.
    try c.own.wait(test_wait_ms);
    c.cancel(1);
    try testing.expectEqual(@as(usize, 0), scan.holding());
    try testing.expectEqual(@as(usize, 0), c.budget.used);
}

test "cancel drops and wipes a queued fetch token answer at once" {
    const token = "SECRET_MARK-mcp-queued-fetch";
    const answer = "{\"access_token\":\"" ++ token ++ "\",\"token_type\":\"Bearer\"}";
    var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(testing.io, .{ .reuse_address = true });
    defer server.deinit(testing.io);
    var serving = try testing.io.concurrent(serveRead, .{ &server, "200 OK", answer });
    // The test checks what the client holds; an error the server task returns
    // once cancelled after that changes nothing it checks.
    defer serving.cancel(testing.io) catch {};
    var url: [64]u8 = undefined;
    const token_url = try std.mem.print(&url, "http://127.0.0.1:{d}/token", .{server.socket.address.getPort()});
    var scan: HeldScan = .{ .needle = token };
    var c: Client = undefined;
    try c.init(testing.io, scan.allocator(), .{ .url = token_url });
    defer c.deinit();

    try c.fetch(1, .post, token_url, "grant_type=refresh_token&refresh_token=" ++ token, "application/x-www-form-urlencoded", &.{});
    try c.own.wait(test_wait_ms);
    c.cancel(1);
    try testing.expectEqual(@as(usize, 0), scan.holding());
}

test "cancel drops only the cancelled key from the queue and preserves peer items in order" {
    const token = "SECRET_MARK-mcp-queued-peer";
    const bodies = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"echo\":\"" ++ token ++ "\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"peer\":true}}",
    };
    var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(testing.io, .{ .reuse_address = true });
    defer server.deinit(testing.io);
    var serving = try testing.io.concurrent(serveEach, .{ &server, "application/json", &bodies });
    // The test checks what the client holds; an error the server task returns
    // once cancelled after that changes nothing it checks.
    defer serving.cancel(testing.io) catch {};
    var url: [64]u8 = undefined;
    const mcp_url = try std.mem.print(&url, "http://127.0.0.1:{d}/mcp", .{server.socket.address.getPort()});
    var scan: HeldScan = .{ .needle = token };
    var c: Client = undefined;
    try c.init(testing.io, scan.allocator(), .{ .url = mcp_url, .max_in_flight = 2 });
    defer c.deinit();

    try c.send(1, .post, "{}", &.{.{ .name = "authorization", .value = "Bearer " ++ token }});
    try c.own.wait(test_wait_ms);
    try c.send(2, .post, "{}", &.{});
    try c.own.wait(test_wait_ms);
    c.cancel(1);

    var saw_message = false;
    while (true) switch (try c.next(test_wait_ms)) {
        .message => |m| {
            try testing.expectEqual(@as(u64, 2), m.key);
            try testing.expect(std.mem.find(u8, m.bytes, "\"peer\":true") != null);
            saw_message = true;
        },
        .ended => |e| {
            try testing.expectEqual(@as(u64, 2), e.key);
            try testing.expectEqual(Ending.complete, e.how);
            break;
        },
        .timeout => return error.TestTimeout,
        else => {},
    };
    try testing.expect(saw_message);
    try testing.expectEqual(@as(usize, 0), scan.holding());
    try testing.expectEqual(@as(usize, 0), c.budget.used);
}

test "PostedQueue.dropKey compacts wrapped ring buffer while preserving FIFO order" {
    var q: PostedQueue = .{};
    for (0..40) |i| try q.put(testing.io, .{ .opened = i + 100 });
    for (0..40) |_| _ = q.pop(testing.io);
    // `head` is now 40; pushing 50 items wraps past capacity (64).
    for (0..50) |i| try q.put(testing.io, .{ .opened = if (i % 3 == 0) 1 else i + 10 });
    var out: [PostedQueue.capacity]Posted = undefined;
    const dropped = q.dropKey(testing.io, 1, &out);
    try testing.expectEqual(@as(usize, 17), dropped.len);
    for (dropped) |item| try testing.expectEqual(@as(u64, 1), item.key());
    for (0..50) |i| {
        if (i % 3 == 0) continue;
        const item = q.pop(testing.io) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(@as(u64, i + 10), item.key());
    }
    try testing.expect(q.pop(testing.io) == null);
}

/// Answers one request after another on `server`, one connection each, with
/// `bodies` in order as `content_type`.
fn serveEach(server: *Io.net.Server, content_type: []const u8, bodies: []const []const u8) !void {
    for (bodies) |body| try serveBody(server, content_type, body);
}

/// Sends a request for each of `bodies` in turn to a server that answers it
/// as `content_type`, reads each to its end, and checks that every block the
/// client gave back on the way, the budget's spare among them, no longer
/// holds `needle`. `messages` is how many JSON-RPC messages each answer holds.
fn expectAnswersWiped(needle: []const u8, content_type: []const u8, bodies: []const []const u8, messages: usize) !void {
    // Safe build modes overwrite every block `free` gives back, so this tells
    // a wipe from that overwrite only in ReleaseFast and ReleaseSmall builds.
    var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(testing.io, .{ .reuse_address = true });
    defer server.deinit(testing.io);
    var serving = try testing.io.concurrent(serveEach, .{ &server, content_type, bodies });
    // The test checks what the client read; an error the server task returns
    // once it is cancelled after that changes nothing it checks.
    defer serving.cancel(testing.io) catch {};
    var url: [64]u8 = undefined;
    var scan: ReleaseScan = .{ .needle = needle };
    {
        var c: Client = undefined;
        try c.init(testing.io, scan.allocator(), .{ .url = try std.mem.print(&url, "http://127.0.0.1:{d}/mcp", .{server.socket.address.getPort()}), .max_message = 256 * 1024 });
        defer c.deinit();
        // A large answer then grows a step at a time, takes the large read,
        // and is kept as the spare for the next.
        c.budget.allowance = 4 * 1024;
        for (bodies, 1..) |_, key| {
            try c.send(key, .post, "{}", &.{});
            var read: usize = 0;
            while (true) switch (try c.next(test_wait_ms)) {
                .message => |m| {
                    try testing.expect(std.mem.find(u8, m.bytes, needle) != null);
                    read += 1;
                },
                .ended => |e| {
                    try testing.expectEqual(Ending.complete, e.how);
                    break;
                },
                .timeout => return error.TestTimeout,
                else => {},
            };
            try testing.expectEqual(messages, read);
        }
    }
    try scan.expectWiped();
}

const answer_pad: [70 * 1024]u8 = @splat('x');

test "JSON answers that quote the credential give back wiped every block that held them, the budget's spare too" {
    const token = "SECRET_MARK-mcp-answer";
    const large = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"echo\":\"Bearer " ++ token ++ "\",\"pad\":\"" ++ answer_pad ++ "\"}}";
    const small = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"echo\":\"Bearer " ++ token ++ "\"}}";
    try expectAnswersWiped(token, "application/json", &.{ large, large, small }, 1);
}

test "an event stream that quotes the credential gives back wiped every block that held it, what the parser cut too" {
    const token = "SECRET_MARK-mcp-event";
    const events =
        "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"echo\":\"" ++ token ++ "\"}}\n" ++
        // Cut from the buffer past the event's data, which is then posted.
        ": a comment that quotes " ++ token ++ " and runs on past the event's data, which the parser cuts off\n\n" ++
        // An event with no data: its buffer is only cleared.
        "id: 1\n: " ++ token ++ "\n\n" ++
        "data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"echo\":\"" ++ token ++ "\",\"pad\":\"" ++ answer_pad ++ "\"}}\n\n";
    try expectAnswersWiped(token, "text/event-stream", &.{events}, 2);
}

test "an event the host never takes, such as one of a cancelled request, is wiped when it is freed" {
    // Safe build modes overwrite every block `free` gives back, so this test
    // tells a wipe from that overwrite only in ReleaseFast and ReleaseSmall builds.
    const token = "SECRET_MARK-mcp-dropped";
    var scan: ReleaseScan = .{ .needle = token };
    const gpa = scan.allocator();
    const posted: Posted = .{ .event = .{ .key = 1, .status = 200, .data = try gpa.dupe(u8, "{\"echo\":\"" ++ token ++ "\"}"), .event_id = null, .retry_ms = null } };
    posted.free(gpa);
    try scan.expectWiped();
}

/// Reads one request on `server`, answers it with `answer` as it is, head and
/// body, and closes the connection.
fn serveRaw(server: *Io.net.Server, answer: []const u8) !void {
    const stream = try server.accept(testing.io);
    defer stream.close(testing.io);
    var in: [4096]u8 = undefined;
    var r = stream.reader(testing.io, &in);
    try readRequest(&r.interface);
    var out: [1024]u8 = undefined;
    var w = stream.writer(testing.io, &out);
    try w.interface.writeAll(answer);
    try w.interface.flush();
}

test "a chunked JSON answer cut off before its last chunk gives back wiped the part of it that was read" {
    // Safe build modes overwrite every block `free` gives back, so this test
    // tells a wipe from that overwrite only in ReleaseFast and ReleaseSmall builds.
    const token = "SECRET_MARK-mcp-cut";
    const chunk = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"echo\":\"Bearer " ++ token ++ "\"";
    // One whole chunk, then the connection closes where the next chunk's
    // size should come, so the read fails after it copied the first.
    const answer = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ntransfer-encoding: chunked\r\n\r\n{x}\r\n", .{chunk.len}) ++ chunk ++ "\r\n";
    var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(testing.io, .{ .reuse_address = true });
    defer server.deinit(testing.io);
    var serving = try testing.io.concurrent(serveRaw, .{ &server, answer });
    // The test checks what the client read; an error the server task returns
    // once it is cancelled after that changes nothing it checks.
    defer serving.cancel(testing.io) catch {};
    var url: [64]u8 = undefined;
    var scan: ReleaseScan = .{ .needle = token };
    {
        var c: Client = undefined;
        try c.init(testing.io, scan.allocator(), .{ .url = try std.mem.print(&url, "http://127.0.0.1:{d}/mcp", .{server.socket.address.getPort()}) });
        defer c.deinit();
        try c.send(1, .post, "{}", &.{});
        while (true) switch (try c.next(test_wait_ms)) {
            .ended => |e| {
                try testing.expectEqual(Ending.broken, e.how);
                break;
            },
            .message => return error.TestUnexpectedMessage,
            .timeout => return error.TestTimeout,
            else => {},
        };
    }
    try scan.expectWiped();
}

/// `ReleaseScan` that sets `reached` once a block of at least `threshold`
/// bytes is asked for, such as the first read step of a JSON answer.
const StepScan = struct {
    scan: ReleaseScan,
    threshold: std.atomic.Value(usize) = .init(std.math.maxInt(usize)),
    reached: std.Io.Event = .unset,

    fn allocator(s: *StepScan) std.mem.Allocator {
        return .{ .ptr = s, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const s: *StepScan = @ptrCast(@alignCast(ctx));
        if (len >= s.threshold.load(.acquire)) s.reached.set(testing.io);
        return s.scan.allocator().rawAlloc(len, a, ra);
    }

    fn free(ctx: *anyopaque, memory: []u8, a: std.mem.Alignment, ra: usize) void {
        const s: *StepScan = @ptrCast(@alignCast(ctx));
        s.scan.allocator().rawFree(memory, a, ra);
    }
};

test "a JSON answer that a cancel ends inside its body gives back wiped the part of it that was read" {
    // Safe build modes overwrite every block `free` gives back, so this test
    // tells a wipe from that overwrite only in ReleaseFast and ReleaseSmall builds.
    const token = "SECRET_MARK-mcp-cancel";
    var partial: PartialBody = undefined;
    // The length says more is to come than is sent, so the read waits inside the body.
    try partial.start("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 4096\r\n\r\n{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"echo\":\"Bearer " ++ token ++ "\"");
    defer partial.stop();
    var scan: StepScan = .{ .scan = .{ .needle = token } };
    {
        var c: Client = undefined;
        try c.init(testing.io, scan.allocator(), .{ .url = partial.url });
        defer c.deinit();
        scan.threshold.store(c.budget.allowance, .release);
        try c.send(6, .post, "{}", &.{});
        // The body's first step is allocated right before its read, which
        // copies the bytes that came with the head before it can see a
        // cancel, so the cancel lands after they are in the buffer.
        try waitFor(&scan.reached);
        try expectCancelNoWord(&c, 6);
    }
    try scan.scan.expectWiped();
}

/// Answers one request on `server` with a 202 that has no length, then holds
/// the connection open until the client closes it.
fn holdAfterAccepted(server: *Io.net.Server) !void {
    const stream = try server.accept(testing.io);
    defer stream.close(testing.io);
    var in: [4096]u8 = undefined;
    var r = stream.reader(testing.io, &in);
    while ((try r.interface.takeDelimiterInclusive('\n')).len > 2) {}
    var out: [256]u8 = undefined;
    var w = stream.writer(testing.io, &out);
    try w.interface.writeAll("HTTP/1.1 202 Accepted\r\n\r\n");
    try w.interface.flush();
    _ = r.interface.discardRemaining() catch {};
}

test "a request that leaves its answer unread ends at once while the server holds the connection open" {
    // Without a length, the 202's body runs until the connection closes, so
    // reading it to the end to keep the connection would wait on the server.
    var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(testing.io, .{ .reuse_address = true });
    defer server.deinit(testing.io);
    var serving = try testing.io.concurrent(holdAfterAccepted, .{&server});
    defer serving.cancel(testing.io) catch {};
    var url: [64]u8 = undefined;
    var c: Client = undefined;
    try c.init(testing.io, testing.allocator, .{ .url = try std.mem.print(&url, "http://127.0.0.1:{d}/mcp", .{server.socket.address.getPort()}) });
    defer c.deinit();
    try c.send(1, .post, "{}", &.{});
    while (true) switch (try c.next(test_wait_ms)) {
        .ended => |e| {
            try testing.expectEqual(Ending.accepted, e.how);
            break;
        },
        .timeout => return error.TestTimeout,
        else => {},
    };
}

test "events past the budget all arrive, each once the one before it is taken" {
    var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(testing.io, .{ .reuse_address = true });
    defer server.deinit(testing.io);
    var serving = try testing.io.concurrent(serveEvents, .{ &server, 6 });
    defer serving.cancel(testing.io) catch {};
    var url: [64]u8 = undefined;
    var c: Client = undefined;
    // Six events of 45 bytes against a 64-byte budget: each waits for room.
    try c.init(testing.io, testing.allocator, .{ .url = try std.mem.print(&url, "http://127.0.0.1:{d}/mcp", .{server.socket.address.getPort()}), .max_message = 64 });
    defer c.deinit();
    try c.send(1, .post, "{}", &.{});
    var notes: usize = 0;
    while (true) switch (try c.next(test_wait_ms)) {
        .message => |m| if (m.message == .notification) {
            notes += 1;
        },
        .ended => |e| {
            try testing.expectEqual(Ending.complete, e.how);
            break;
        },
        .timeout => return error.TestTimeout,
        else => {},
    };
    try testing.expectEqual(@as(usize, 6), notes);
    try testing.expect(c.budget.used <= 64);
}

/// Counts the bytes an allocator has live, and the most it had at once.
const Peak = struct {
    child: std.mem.Allocator,
    live: std.atomic.Value(usize) = .init(0),
    peak: std.atomic.Value(usize) = .init(0),

    fn allocator(p: *Peak) std.mem.Allocator {
        return .{ .ptr = p, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn grew(p: *Peak, old: usize, new: usize) void {
        if (new >= old) {
            const total = p.live.fetchAdd(new - old, .monotonic) + new - old;
            _ = p.peak.fetchMax(total, .monotonic);
        } else _ = p.live.fetchSub(old - new, .monotonic);
    }

    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const p: *Peak = @ptrCast(@alignCast(ctx));
        const out = p.child.rawAlloc(len, a, ra) orelse return null;
        p.grew(0, len);
        return out;
    }

    fn resize(ctx: *anyopaque, memory: []u8, a: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const p: *Peak = @ptrCast(@alignCast(ctx));
        if (!p.child.rawResize(memory, a, new_len, ra)) return false;
        p.grew(memory.len, new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, a: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const p: *Peak = @ptrCast(@alignCast(ctx));
        const out = p.child.rawRemap(memory, a, new_len, ra) orelse return null;
        p.grew(memory.len, new_len);
        return out;
    }

    fn free(ctx: *anyopaque, memory: []u8, a: std.mem.Alignment, ra: usize) void {
        const p: *Peak = @ptrCast(@alignCast(ctx));
        p.child.rawFree(memory, a, ra);
        p.grew(memory.len, 0);
    }
};

fn answerOne(stream: Io.net.Stream, size: usize, events: bool) !void {
    defer stream.close(testing.io);
    var in: [4096]u8 = undefined;
    var r = stream.reader(testing.io, &in);
    while ((try r.interface.takeDelimiterInclusive('\n')).len > 2) {}
    var out: [4096]u8 = undefined;
    var w = stream.writer(testing.io, &out);
    const head = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"x\":\"";
    const tail = "\"}}";
    if (events) {
        try w.interface.writeAll("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\n\r\n: one large event\ndata: ");
    } else {
        try w.interface.print("HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n", .{size});
    }
    try w.interface.writeAll(head);
    try w.interface.splatByteAll('a', size - head.len - tail.len);
    try w.interface.writeAll(tail);
    if (events) try w.interface.writeAll("\n\n");
    try w.interface.flush();
}

/// Answers `count` requests at once, each with a JSON body of `size` bytes,
/// or one event that carries it.
fn serveAnswers(server: *Io.net.Server, count: usize, size: usize, events: bool) !void {
    var answering: [16]?Io.Future(@typeInfo(@TypeOf(answerOne)).@"fn".return_type.?) = @splat(null);
    defer for (&answering) |*a| if (a.*) |*f| f.cancel(testing.io) catch {};
    for (answering[0..count]) |*a| a.* = try testing.io.concurrent(answerOne, .{ try server.accept(testing.io), size, events });
    for (answering[0..count]) |*a| {
        try a.*.?.await(testing.io);
        a.* = null;
    }
}

fn manyLargeAnswers(events: bool) !void {
    const count = 16;
    const size = 200 * 1024;
    const max = 256 * 1024;
    var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(testing.io, .{ .reuse_address = true });
    defer server.deinit(testing.io);
    var serving = try testing.io.concurrent(serveAnswers, .{ &server, count, size, events });
    defer serving.cancel(testing.io) catch {};
    var peak: Peak = .{ .child = testing.allocator };
    var url: [64]u8 = undefined;
    var c: Client = undefined;
    try c.init(testing.io, peak.allocator(), .{ .url = try std.mem.print(&url, "http://127.0.0.1:{d}/mcp", .{server.socket.address.getPort()}), .max_message = max });
    defer c.deinit();
    c.budget.allowance = 4 * 1024;
    for (1..count + 1) |key| try c.send(key, .post, "{}", &.{});
    // Nothing is taken for a while: every reader reads what it may.
    try Io.sleep(testing.io, .fromMilliseconds(server_wait_ms), .awake);
    var answers: usize = 0;
    var ended: usize = 0;
    while (ended < count) switch (try c.next(long_wait_ms)) {
        .message => |m| if (m.message == .response) {
            answers += 1;
        },
        .ended => |e| {
            try testing.expectEqual(Ending.complete, e.how);
            ended += 1;
        },
        .timeout => return error.TestTimeout,
        else => {},
    };
    try testing.expectEqual(@as(usize, count), answers);
    // What the budget counts, the spare, each reader's allowance, growth
    // slack, and the client's own buffers: set by `max`, not by how many
    // answers come at once.
    try testing.expect(peak.peak.load(.monotonic) < count * size / 2);
}

test "many large answers at once are read within the budget, one large read at a time" {
    // About 0.9 MiB here, and 3.5 MiB before D178.
    try manyLargeAnswers(false);
}

test "many large events at once are read into one buffer each, within the budget" {
    try manyLargeAnswers(true);
}

/// Set once the server below has flushed its whole comment.
var comment_flushed: std.Io.Event = .unset;

fn hangAfterComment(stream: Io.net.Stream) !void {
    defer stream.close(testing.io);
    var in: [4096]u8 = undefined;
    var r = stream.reader(testing.io, &in);
    while ((try r.interface.takeDelimiterInclusive('\n')).len > 2) {}
    var out: [4096]u8 = undefined;
    var w = stream.writer(testing.io, &out);
    try w.interface.writeAll("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n\r\n: ");
    try w.interface.splatByteAll('c', 20 * 1024);
    try w.interface.writeAll("\n");
    try w.interface.flush();
    comment_flushed.set(testing.io);
    try waitUntilCanceled();
}

/// One stream sends a large comment and stays open; the next, one large event.
fn serveCommentThenEvent(server: *Io.net.Server) !void {
    comment_flushed.reset();
    var hanging = try testing.io.concurrent(hangAfterComment, .{try server.accept(testing.io)});
    defer hanging.cancel(testing.io) catch {};
    try answerOne(try server.accept(testing.io), 200 * 1024, true);
    // The comment's stream stays open until the test ends.
    try waitUntilCanceled();
}

test "a large comment doesn't keep the large read from the next large event" {
    var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(testing.io, .{ .reuse_address = true });
    defer server.deinit(testing.io);
    var serving = try testing.io.concurrent(serveCommentThenEvent, .{&server});
    defer serving.cancel(testing.io) catch {};
    var url: [64]u8 = undefined;
    var c: Client = undefined;
    try c.init(testing.io, testing.allocator, .{ .url = try std.mem.print(&url, "http://127.0.0.1:{d}/mcp", .{server.socket.address.getPort()}), .max_message = 256 * 1024 });
    defer c.deinit();
    c.budget.allowance = 4 * 1024;
    try c.send(1, .post, "{}", &.{});
    // Request 2 sends only once request 1 has its answer's head and the
    // server has flushed the whole comment, so the comment is being read
    // before the next request starts (RULES.md V6).
    while (true) switch (try c.next(test_wait_ms)) {
        .opened => |key| if (key == 1) break,
        .timeout => return error.TestTimeout,
        else => {},
    };
    try waitFor(&comment_flushed);
    try c.send(2, .post, "{}", &.{});
    while (true) switch (try c.next(test_wait_ms)) {
        .message => |m| if (m.message == .response) break,
        .timeout => return error.TestTimeout,
        else => {},
    };
}

test "a timed wait starts no task, so it works where none can run" {
    var threaded: Io.Threaded = .init(testing.allocator, .{ .concurrent_limit = .nothing });
    defer threaded.deinit();
    var c: Client = undefined;
    try c.init(threaded.io(), testing.allocator, .{ .url = "http://127.0.0.1:1/mcp" });
    defer c.deinit();
    try testing.expect((try c.next(quick_wait_ms)) == .timeout);
}

/// What a test server does to each connection once it has answered on it.
const Drop = enum { keep, reset, close };

/// Reads one request on `r`, head and body, so none is left unread when the
/// connection closes: a close with unread bytes is a reset.
fn readRequest(r: *Io.Reader) !void {
    const name = "content-length:";
    var length: usize = 0;
    while (true) {
        const line = try r.takeDelimiterInclusive('\n');
        if (line.len <= 2) break;
        if (std.ascii.startsWithIgnoreCase(line, name)) length = try std.fmt.parseInt(usize, std.mem.trim(u8, line[name.len..], " \r\n"), 10);
    }
    try r.discardAll(length);
}

/// Answers each request on `stream` with a result, keeping the connection
/// for the next, until `drop` ends it after the first answer. One the client
/// ends is held open, unanswered, until the test does. `dropped` is set once
/// the connection is closed, so a test waits for that instead of a sleep.
fn answerKept(stream: Io.net.Stream, drop: Drop, requests: *std.atomic.Value(u32), dropped: *std.Io.Event, answered: *std.Io.Event, stopping: *std.Io.Event) !void {
    var closed = false;
    defer if (!closed) stream.close(testing.io);
    var in: [4096]u8 = undefined;
    var r = stream.reader(testing.io, &in);
    var out: [1024]u8 = undefined;
    var w = stream.writer(testing.io, &out);
    const answer = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}";
    while (true) {
        readRequest(&r.interface) catch {
            // If cancellation interrupted the read, `std.Io.Threaded` already
            // consumed the task's cancel state; never wait for a second cancel.
            if (r.err) |err| if (err == error.Canceled) return error.Canceled;
            return stopping.wait(testing.io);
        };
        _ = requests.fetchAdd(1, .monotonic);
        try w.interface.print("HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {d}\r\n\r\n", .{answer.len});
        try w.interface.writeAll(answer);
        try w.interface.flush();
        switch (drop) {
            .keep => {},
            .close => {
                closed = true;
                stream.close(testing.io);
                dropped.set(testing.io);
                return;
            },
            .reset => {
                // Once the client has read the answer: a reset, not an end.
                // The test sets `answered` once it has, so nothing waits on a
                // clock (RULES.md V6).
                answered.wait(testing.io) catch {};
                try std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.LINGER, std.mem.asBytes(&std.posix.linger{ .onoff = 1, .linger = 0 }));
                closed = true;
                stream.close(testing.io);
                dropped.set(testing.io);
                return;
            },
        }
    }
}

fn serveKept(server: *Io.net.Server, drop: Drop, connections: *std.atomic.Value(u32), requests: *std.atomic.Value(u32), dropped: *std.Io.Event, answered: *std.Io.Event, stopping: *std.Io.Event) !void {
    var answering: [4]?Io.Future(@typeInfo(@TypeOf(answerKept)).@"fn".return_type.?) = @splat(null);
    defer for (&answering) |*a| if (a.*) |*f| f.cancel(testing.io) catch {};
    for (&answering) |*a| {
        const stream = try server.accept(testing.io);
        _ = connections.fetchAdd(1, .monotonic);
        a.* = try testing.io.concurrent(answerKept, .{ stream, drop, requests, dropped, answered, stopping });
    }
    try stopping.wait(testing.io);
}

/// A server that keeps connections alive, counting them and the requests on
/// them. It must not move once started.
const Kept = struct {
    server: Io.net.Server,
    connections: std.atomic.Value(u32) = .init(0),
    requests: std.atomic.Value(u32) = .init(0),
    /// Set each time the server closed the connection it answered on.
    dropped: std.Io.Event = .unset,
    /// Set by the test once it has read an answer, so a reset follows it.
    answered: std.Io.Event = .unset,
    /// Set by `stop` before cancelling so tasks waiting for teardown return
    /// even if a socket read already consumed cancellation.
    stopping: std.Io.Event = .unset,
    serving: ?Io.Future(@typeInfo(@TypeOf(serveKept)).@"fn".return_type.?) = null,
    url_buffer: [64]u8 = undefined,
    url: []const u8 = "",

    fn start(k: *Kept, drop: Drop) !void {
        var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        try k.serve(try address.listen(testing.io, .{ .reuse_address = true }), drop);
    }

    /// Serves on `server`, whose address the URL names as written, such as
    /// `127.0.0.1:4321` or `[::1]:4321`.
    fn serve(k: *Kept, server: Io.net.Server, drop: Drop) !void {
        k.* = .{ .server = server };
        k.url = try std.mem.print(&k.url_buffer, "http://{f}/mcp", .{k.server.socket.address});
        k.serving = try testing.io.concurrent(serveKept, .{ &k.server, drop, &k.connections, &k.requests, &k.dropped, &k.answered, &k.stopping });
    }

    /// Says the answer is read, so a server that resets after it may.
    fn answerRead(k: *Kept) void {
        k.answered.set(testing.io);
    }

    /// Waits until the server dropped the connection it answered on and the
    /// client's kept connection can see that, so no test guesses with a
    /// sleep (RULES.md V6). The connection is the one the client keeps for
    /// its next request.
    fn waitForDrop(k: *Kept, c: *Client) !void {
        try waitFor(&k.dropped);
        k.dropped.reset();
        k.answered.reset();
        const node = c.http.connection_pool.free.last orelse return error.TestConnectionNotKept;
        const connection: *std.http.Client.Connection = @alignCast(@fieldParentPtr("pool_node", node));
        var fds = [_]std.posix.pollfd{.{
            .fd = connection.stream_reader.stream.socket.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        var waited_ms: u32 = 0;
        while (waited_ms < test_wait_ms) : (waited_ms += drop_poll_step_ms) {
            if (try std.posix.poll(&fds, drop_poll_step_ms) > 0) return;
        }
        return error.TestConnectionNotDropped;
    }

    fn stop(k: *Kept) void {
        k.stopping.set(testing.io);
        if (k.serving) |*f| f.cancel(testing.io) catch {};
        k.server.deinit(testing.io);
    }
};

/// How the request `c` sent last ended, past its messages.
fn endingOf(c: *Client) !Ending {
    while (true) switch (try c.next(test_wait_ms)) {
        .ended => |e| return e.how,
        .timeout => return error.TestTimeout,
        else => {},
    };
}

fn fetchedStatus(c: *Client) !u16 {
    while (true) switch (try c.next(test_wait_ms)) {
        .fetched => |f| return f.status,
        .timeout => return error.TestTimeout,
        else => {},
    };
}

test "a kept connection the server reset or closed while idle isn't sent on again: each request goes out once, on a new one" {
    for ([_]Drop{ .reset, .close }) |drop| {
        var kept: Kept = undefined;
        try kept.start(drop);
        defer kept.stop();
        var c: Client = undefined;
        try c.init(testing.io, testing.allocator, .{ .url = kept.url });
        defer c.deinit();
        try c.send(1, .post, "{}", &.{});
        try testing.expectEqual(Ending.complete, try endingOf(&c));
        // The server drops each connection after one answer, so the next
        // request and the sign-in request after it find theirs gone.
        kept.answerRead();
        try kept.waitForDrop(&c);
        try c.send(2, .post, "{}", &.{});
        try testing.expectEqual(Ending.complete, try endingOf(&c));
        kept.answerRead();
        try kept.waitForDrop(&c);
        try c.fetch(3, .post, kept.url, "{}", "application/json", &.{});
        try testing.expectEqual(@as(u16, 200), try fetchedStatus(&c));
        try testing.expectEqual(@as(u32, 3), kept.connections.load(.monotonic));
        try testing.expectEqual(@as(u32, 3), kept.requests.load(.monotonic));
    }
}

/// Sends a request straight to its server, past the client's `http_proxy`,
/// as fx's host does for a loopback server.
fn bypassingRequest(client: *std.http.Client, method: std.http.Method, uri: std.Uri, options: std.http.Client.RequestOptions) host_api.RequestError!std.http.Client.Request {
    var direct = options;
    if (direct.connection == null) {
        var host: [Io.net.HostName.max_len]u8 = undefined;
        const to = criteriaOf(uri, &host) orelse return error.UriMissingHost;
        direct.connection = try client.connectTcp(to.host, to.port, to.protocol);
    }
    return client.request(method, uri, direct);
}

test "with a proxy set, a kept connection to a server that goes direct is still checked before it is sent on" {
    var unused_proxy: std.http.Client.Proxy = .{ .protocol = .plain, .host = .{ .bytes = "127.0.0.1" }, .port = 9, .authorization = null, .supports_connect = false };
    for ([_]Drop{ .reset, .close }) |drop| {
        var kept: Kept = undefined;
        try kept.start(drop);
        defer kept.stop();
        var c: Client = undefined;
        try c.init(testing.io, testing.allocator, .{ .url = kept.url, .proxy = .{ .http = &unused_proxy, .request = bypassingRequest } });
        defer c.deinit();
        try c.send(1, .post, "{}", &.{});
        try testing.expectEqual(Ending.complete, try endingOf(&c));
        // The server drops the connection after one answer.
        kept.answerRead();
        try kept.waitForDrop(&c);
        try c.send(2, .post, "{}", &.{});
        try testing.expectEqual(Ending.complete, try endingOf(&c));
        try testing.expectEqual(@as(u32, 2), kept.connections.load(.monotonic));
        try testing.expectEqual(@as(u32, 2), kept.requests.load(.monotonic));
    }
}

/// Set once the send path below has run, so its test waits for the request
/// task instead of guessing.
var canceled_request_ran: std.Io.Event = .unset;

fn canceledRequest(_: *std.http.Client, _: std.http.Method, _: std.Uri, _: std.http.Client.RequestOptions) host_api.RequestError!std.http.Client.Request {
    canceled_request_ran.set(testing.io);
    return error.Canceled;
}

/// Asserts that `key` ended with no word, as a canceled request does: its task
/// posted no `ended` and no `fetched`. The queue is read as it is, because
/// `poll` drops what a slot that already settled posted.
fn expectNoWord(c: *Client, key: u64) !void {
    c.release();
    var found: ?anyerror = null;
    while (c.queue.pop(c.io)) |posted| {
        switch (posted) {
            .ended => |e| if (e.key == key) {
                found = error.TestUnexpectedEnding;
            },
            .fetched => |f| if (f.key == key) {
                found = error.TestUnexpectedFetch;
            },
            else => {},
        }
        c.giveBack(posted);
        posted.free(c.gpa);
    }
    if (found) |err| return err;
}

/// Cancels `key` and asserts its task posted no `ended` and no `fetched`
/// before `cancel` drained `key`'s queued items.
fn expectCancelNoWord(c: *Client, key: u64) !void {
    c.cancelSlots(key);
    defer c.startWaiting();
    try expectNoWord(c, key);
}

test "a request whose send path is canceled ends as a cancel, with no ending" {
    var kept: Kept = undefined;
    try kept.start(.keep);
    defer kept.stop();
    var c: Client = undefined;
    try c.init(testing.io, testing.allocator, .{ .url = kept.url, .proxy = .{ .request = canceledRequest } });
    defer c.deinit();
    canceled_request_ran.reset();
    try c.send(1, .post, "{}", &.{});
    // The send path runs in the request's own task: wait for it to run, and
    // for its task to end, so no word it posted could still arrive.
    try waitFor(&canceled_request_ran);
    c.settle(1);
    try expectNoWord(&c, 1);
    try testing.expectEqual(@as(u32, 0), kept.requests.load(.monotonic));
}

test "a reply head that a cancel interrupts frees the copies it took" {
    // The head carries a `Location`, a `Content-Type`, and a challenge, so the
    // request copies all three before it reads the body that never comes.
    var partial: PartialBody = undefined;
    try partial.start("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nLocation: http://elsewhere.test/next\r\nWWW-Authenticate: Basic realm=\"mcp\"\r\nContent-Length: 4096\r\n\r\nfirst bytes");
    defer partial.stop();
    var c: Client = undefined;
    try c.init(testing.io, testing.allocator, .{ .url = partial.url });
    defer c.deinit();
    try c.fetch(4, .post, partial.url, "{}", "application/json", &.{});
    try waitFor(&partial.answered);
    try expectCancelNoWord(&c, 4);
}

test "a stream that a cancel interrupts ends the request as a cancel, with no word" {
    var partial: PartialBody = undefined;
    try partial.start("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\nbuffered");
    defer partial.stop();
    var c: Client = undefined;
    try c.init(testing.io, testing.allocator, .{ .url = partial.url });
    defer c.deinit();
    try c.send(5, .post, "{}", &.{});
    try waitFor(&partial.answered);
    // The head is read before the stream is: wait for `.opened`, so the
    // cancel lands in the stream read and not in `receiveHead`.
    while (true) switch (try c.next(test_wait_ms)) {
        .opened => |key| if (key == 5) break,
        .timeout => return error.TestTimeout,
        else => {},
    };
    try expectCancelNoWord(&c, 5);
}

test "a JSON body that a cancel interrupts ends the request as a cancel, with no word" {
    var partial: PartialBody = undefined;
    try partial.start("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 4096\r\n\r\n{\"jsonrpc\"");
    defer partial.stop();
    var c: Client = undefined;
    try c.init(testing.io, testing.allocator, .{ .url = partial.url });
    defer c.deinit();
    try c.send(6, .post, "{}", &.{});
    try waitFor(&partial.answered);
    try expectCancelNoWord(&c, 6);
}

test "only a connection whose reader or writer saw a cancel counts as canceled" {
    // A connection that has read and written nothing is not canceled, and
    // neither is one whose failure was something else.
    var unread: std.http.Client.Connection = undefined;
    unread.stream_reader.err = null;
    unread.stream_writer.err = null;
    try testing.expect(!connectionCanceled(&unread));
    unread.stream_reader.err = error.ConnectionResetByPeer;
    try testing.expect(!connectionCanceled(&unread));
    unread.stream_reader.err = error.Canceled;
    try testing.expect(connectionCanceled(&unread));
    unread.stream_reader.err = null;
    unread.stream_writer.err = error.Canceled;
    try testing.expect(connectionCanceled(&unread));
}

/// Accepts one connection, reads its request head, and answers nothing until
/// the test lets it go: a server whose reply never comes.
fn serveSilent(server: *Io.net.Server, reading: *std.Io.Event, released: *std.Io.Event) !void {
    const stream = try server.accept(testing.io);
    defer stream.close(testing.io);
    var in: [4096]u8 = undefined;
    var r = stream.reader(testing.io, &in);
    readRequest(&r.interface) catch return;
    reading.set(testing.io);
    // A cancel from `Silent.stop` ends the wait, which is how the server
    // closes once the test has its result.
    released.wait(testing.io) catch {};
}

/// A server that takes the request and never answers it. It must not move
/// once started.
const Silent = struct {
    server: Io.net.Server,
    /// Set once the server has read a request head.
    reading: std.Io.Event = .unset,
    /// Set by the test to let the server close.
    released: std.Io.Event = .unset,
    serving: ?Io.Future(@typeInfo(@TypeOf(serveSilent)).@"fn".return_type.?) = null,
    url_buffer: [64]u8 = undefined,
    url: []const u8 = "",

    fn start(s: *Silent) !void {
        var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        s.* = .{ .server = try address.listen(testing.io, .{ .reuse_address = true }) };
        s.url = try std.mem.print(&s.url_buffer, "http://{f}/mcp", .{s.server.socket.address});
        s.serving = try testing.io.concurrent(serveSilent, .{ &s.server, &s.reading, &s.released });
    }

    fn stop(s: *Silent) void {
        s.released.set(testing.io);
        // The test has its result; a server thread that does not stop in time
        // fails no assertion.
        if (s.serving) |*f| f.cancel(testing.io) catch {};
        s.server.deinit(testing.io);
    }
};

/// Accepts one connection, answers its request with `head` and whatever body
/// that head announces but does not send, and holds the connection open: a
/// body that never finishes. It must not move once started.
const PartialBody = struct {
    server: Io.net.Server,
    /// Set once the head is on its way.
    answered: std.Io.Event = .unset,
    /// Set by the test to let the server close.
    released: std.Io.Event = .unset,
    serving: ?Io.Future(@typeInfo(@TypeOf(servePartialBody)).@"fn".return_type.?) = null,
    url_buffer: [64]u8 = undefined,
    url: []const u8 = "",

    fn start(b: *PartialBody, head: []const u8) !void {
        var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        b.* = .{ .server = try address.listen(testing.io, .{ .reuse_address = true }) };
        b.url = try std.mem.print(&b.url_buffer, "http://{f}/mcp", .{b.server.socket.address});
        b.serving = try testing.io.concurrent(servePartialBody, .{ &b.server, head, &b.answered, &b.released });
    }

    fn stop(b: *PartialBody) void {
        b.released.set(testing.io);
        // The test has its result; a server task that does not stop in time
        // fails no assertion.
        if (b.serving) |*f| f.cancel(testing.io) catch {};
        b.server.deinit(testing.io);
    }
};

fn servePartialBody(server: *Io.net.Server, head: []const u8, answered: *std.Io.Event, released: *std.Io.Event) !void {
    const stream = try server.accept(testing.io);
    defer stream.close(testing.io);
    var in: [4096]u8 = undefined;
    var r = stream.reader(testing.io, &in);
    readRequest(&r.interface) catch return;
    var out: [1024]u8 = undefined;
    var w = stream.writer(testing.io, &out);
    try w.interface.writeAll(head);
    try w.interface.flush();
    answered.set(testing.io);
    // The body's rest never comes: the client waits for it until it is canceled.
    released.wait(testing.io) catch {};
}

test "a reply head that fails on a canceled read ends the request as a cancel" {
    // A connect inside `receiveHead` returns the cancel as it is.
    try testing.expect(headEndsAsCancel(error.Canceled, null));
    // A read the cancel interrupted comes back as ReadFailed, with the cancel
    // kept on the connection's reader.
    try testing.expect(headEndsAsCancel(error.ReadFailed, error.Canceled));
    // Every other failed head is a broken connection.
    try testing.expect(!headEndsAsCancel(error.ReadFailed, error.ConnectionResetByPeer));
    try testing.expect(!headEndsAsCancel(error.ReadFailed, null));
    try testing.expect(!headEndsAsCancel(error.HttpHeadersInvalid, error.Canceled));
}

test "a request canceled while it waits for the server's reply head ends as a cancel, with no ending" {
    var silent: Silent = undefined;
    try silent.start();
    defer silent.stop();
    var c: Client = undefined;
    try c.init(testing.io, testing.allocator, .{ .url = silent.url });
    defer c.deinit();
    try c.send(1, .post, "{}", &.{});
    // The server has the whole request and says nothing, so the request waits
    // for its reply head until the cancel reaches it.
    try waitFor(&silent.reading);
    try expectCancelNoWord(&c, 1);
}

test "a fetch canceled while it waits for the server's reply head posts no result" {
    var silent: Silent = undefined;
    try silent.start();
    defer silent.stop();
    var c: Client = undefined;
    try c.init(testing.io, testing.allocator, .{ .url = silent.url });
    defer c.deinit();
    try c.fetch(2, .post, silent.url, "{}", "application/json", &.{});
    try waitFor(&silent.reading);
    try expectCancelNoWord(&c, 2);
}

test "a request whose send fails goes out once more, on a new connection, and reaches the server once" {
    var kept: Kept = undefined;
    try kept.start(.keep);
    defer kept.stop();
    var c: Client = undefined;
    try c.init(testing.io, testing.allocator, .{ .url = kept.url });
    defer c.deinit();
    try c.send(1, .post, "{}", &.{});
    try testing.expectEqual(Ending.complete, try endingOf(&c));
    // The connection kept for the next request can't send any more, and
    // nothing says so until a send on it fails.
    const node = c.http.connection_pool.free.last orelse return error.TestUnexpectedResult;
    const connection: *std.http.Client.Connection = @alignCast(@fieldParentPtr("pool_node", node));
    try connection.stream_reader.stream.shutdown(testing.io, .send);
    try c.send(2, .post, "{}", &.{});
    try testing.expectEqual(Ending.complete, try endingOf(&c));
    try testing.expectEqual(@as(u32, 2), kept.connections.load(.monotonic));
    try testing.expectEqual(@as(u32, 2), kept.requests.load(.monotonic));
}

test "a kept connection is used again, unless the client sat idle past max_idle_ms" {
    for ([_]u32{ 60_000, 0 }, [_]u32{ 1, 2 }) |max_idle_ms, connections| {
        var kept: Kept = undefined;
        try kept.start(.keep);
        defer kept.stop();
        var c: Client = undefined;
        try c.init(testing.io, testing.allocator, .{ .url = kept.url, .max_idle_ms = max_idle_ms });
        defer c.deinit();
        for (1..3) |key| {
            try c.send(key, .post, "{}", &.{});
            try testing.expectEqual(Ending.complete, try endingOf(&c));
            // Kept sleep: lets the awake clock advance past `max_idle_ms = 0`.
            try Io.sleep(testing.io, .fromMilliseconds(poll_step_ms), .awake);
        }
        try testing.expectEqual(connections, kept.connections.load(.monotonic));
        try testing.expectEqual(@as(u32, 2), kept.requests.load(.monotonic));
    }
}

/// Answers one request after another on one kept connection, with `bodies`
/// in order as JSON, then holds the connection open, unanswered, until the
/// client closes it or the test ends.
fn serveKeptBodies(server: *Io.net.Server, bodies: []const []const u8) !void {
    const stream = try server.accept(testing.io);
    defer stream.close(testing.io);
    var in: [4096]u8 = undefined;
    var r = stream.reader(testing.io, &in);
    var out: [1024]u8 = undefined;
    var w = stream.writer(testing.io, &out);
    for (bodies) |body| {
        try readRequest(&r.interface);
        try w.interface.print("HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {d}\r\n\r\n", .{body.len});
        try w.interface.writeAll(body);
        try w.interface.flush();
    }
    // This read only holds the connection open, unanswered. It ends with an
    // error when the client closes the connection or the test ends, and the
    // test checks the client, not how this read ends.
    readRequest(&r.interface) catch {};
}

test "a kept connection waits idle holding none of a token request, its credentials or its answer, and carries the next request" {
    const token = "SECRET_MARK-mcp-token";
    const token_answer = "{\"access_token\":\"" ++ token ++ "\",\"token_type\":\"Bearer\"}";
    const rpc_answer = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}";
    var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(testing.io, .{ .reuse_address = true });
    defer server.deinit(testing.io);
    // One connection only: a request sent on another would get no answer.
    var serving = try testing.io.concurrent(serveKeptBodies, .{ &server, &[_][]const u8{ token_answer, rpc_answer } });
    // The test checks what the client got and holds; an error the server task
    // returns once it is cancelled after that changes nothing it checks.
    defer serving.cancel(testing.io) catch {};
    const port = server.socket.address.getPort();
    var mcp_url_buffer: [64]u8 = undefined;
    const mcp_url = try std.mem.print(&mcp_url_buffer, "http://127.0.0.1:{d}/mcp", .{port});
    var token_url_buffer: [64]u8 = undefined;
    const token_url = try std.mem.print(&token_url_buffer, "http://127.0.0.1:{d}/token", .{port});
    var scan: HeldScan = .{ .needle = token };
    var c: Client = undefined;
    try c.init(testing.io, scan.allocator(), .{ .url = mcp_url });
    defer c.deinit();

    // A token request: its refresh token and client secret go in the body and
    // the head, and its answer is an access token.
    try c.fetch(1, .post, token_url, "grant_type=refresh_token&refresh_token=" ++ token, "application/x-www-form-urlencoded", &.{
        .{ .name = "authorization", .value = "Basic " ++ token },
    });
    while (true) switch (try c.next(test_wait_ms)) {
        .fetched => |f| {
            try testing.expectEqual(@as(u16, 200), f.status);
            try testing.expectEqualStrings(token_answer, f.body);
            break;
        },
        .timeout => return error.TestTimeout,
        else => {},
    };
    // The host is done with the answer it read, so only the kept connection
    // could still hold the token.
    c.release();
    try testing.expectEqual(@as(usize, 1), c.http.connection_pool.free_len);
    try testing.expectEqual(@as(usize, 0), scan.holding());

    try c.send(2, .post, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"note\":\"" ++ token ++ "\"}}", &.{
        .{ .name = "authorization", .value = "Bearer " ++ token },
    });
    try testing.expectEqual(Ending.complete, try endingOf(&c));
    try testing.expectEqual(@as(usize, 1), c.http.connection_pool.free_len);
    try testing.expectEqual(@as(usize, 0), scan.holding());
}

test "a URL with a space or control character is refused before it connects, as the server's URL and in a fetch" {
    var kept: Kept = undefined;
    try kept.start(.keep);
    defer kept.stop();
    var bytes: [0x22]u8 = undefined;
    for (bytes[0..0x21], 0..) |*byte, b| byte.* = @intCast(b);
    bytes[0x21] = 0x7f;
    var c: Client = undefined;
    try c.init(testing.io, testing.allocator, .{ .url = kept.url });
    defer c.deinit();
    for (bytes) |byte| {
        var url_buffer: [96]u8 = undefined;
        const url = try std.mem.print(&url_buffer, "{s}{c}X-Injected:1", .{ kept.url, byte });
        var refused: Client = undefined;
        try testing.expectError(error.InvalidUrl, refused.init(testing.io, testing.allocator, .{ .url = url }));
        try testing.expectError(error.InvalidUrl, c.fetch(byte, .post, url, "{}", "application/json", &.{}));
    }
    // The server accepts connections in order, so had any of those reached
    // it, this one would not be its first.
    try c.send(1, .post, "{}", &.{});
    try testing.expectEqual(Ending.complete, try endingOf(&c));
    try testing.expectEqual(@as(u32, 1), kept.connections.load(.monotonic));
    try testing.expectEqual(@as(u32, 1), kept.requests.load(.monotonic));
}

test "Kept.stop returns promptly when a keep-alive connection is still open" {
    var c: Client = undefined;
    var kept: Kept = undefined;
    try kept.start(.keep);
    errdefer kept.stop();
    try c.init(testing.io, testing.allocator, .{ .url = kept.url });
    defer c.deinit();
    try c.send(1, .post, "{}", &.{});
    try testing.expectEqual(Ending.complete, try endingOf(&c));
    // Stop the server while the client still holds its idle keep-alive socket,
    // so cancellation interrupts `answerKept`'s `readRequest` directly.
    kept.stop();
}

/// A server on the IPv6 loopback address, or `error.SkipZigTest` on a host
/// without IPv6.
fn listenIpv6Loopback() !Io.net.Server {
    var address: Io.net.IpAddress = .{ .ip6 = .loopback(0) };
    return address.listen(testing.io, .{ .reuse_address = true }) catch |err| switch (err) {
        error.AddressFamilyUnsupported, error.AddressUnavailable => error.SkipZigTest,
        else => err,
    };
}

/// Answers one request on `server` with a result that holds the request's
/// Host header, and closes.
fn serveHostEcho(server: *Io.net.Server) !void {
    const stream = try server.accept(testing.io);
    defer stream.close(testing.io);
    var in: [4096]u8 = undefined;
    var r = stream.reader(testing.io, &in);
    var host_buffer: [64]u8 = undefined;
    var host: []const u8 = "";
    var length: usize = 0;
    while (true) {
        const line = try r.interface.takeDelimiterInclusive('\n');
        if (line.len <= 2) break;
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        const value = std.mem.trim(u8, line[colon + 1 ..], " \r\n");
        if (std.ascii.eqlIgnoreCase(line[0..colon], "host")) host = try std.mem.print(&host_buffer, "{s}", .{value});
        if (std.ascii.eqlIgnoreCase(line[0..colon], "content-length")) length = try std.fmt.parseInt(usize, value, 10);
    }
    try r.interface.discardAll(length);
    var answer_buffer: [128]u8 = undefined;
    const answer = try std.mem.print(&answer_buffer, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"host\":\"{s}\"}}}}", .{host});
    var out: [1024]u8 = undefined;
    var w = stream.writer(testing.io, &out);
    try w.interface.print("HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n", .{answer.len});
    try w.interface.writeAll(answer);
    try w.interface.flush();
}

test "plain http to [::1] reaches a server on the IPv6 loopback, and keeps the connection for the next request and a fetch" {
    var kept: Kept = undefined;
    try kept.serve(try listenIpv6Loopback(), .keep);
    defer kept.stop();
    try testing.expect(std.mem.startsWith(u8, kept.url, "http://[::1]:"));
    var c: Client = undefined;
    try c.init(testing.io, testing.allocator, .{ .url = kept.url });
    defer c.deinit();
    for (1..3) |key| {
        try c.send(key, .post, "{}", &.{});
        try testing.expectEqual(Ending.complete, try endingOf(&c));
    }
    try c.fetch(3, .post, kept.url, "{}", "application/json", &.{});
    try testing.expectEqual(@as(u16, 200), try fetchedStatus(&c));
    try testing.expectEqual(@as(u32, 1), kept.connections.load(.monotonic));
    try testing.expectEqual(@as(u32, 3), kept.requests.load(.monotonic));
}

test "a request to [::1] names the host in its Host header as the URL writes it, brackets and port included" {
    var server = try listenIpv6Loopback();
    defer server.deinit(testing.io);
    var serving = try testing.io.concurrent(serveHostEcho, .{&server});
    // A server that failed shows in what the client got, which the test checks.
    defer serving.cancel(testing.io) catch {};
    const port = server.socket.address.getPort();
    var url: [64]u8 = undefined;
    var c: Client = undefined;
    try c.init(testing.io, testing.allocator, .{ .url = try std.mem.print(&url, "http://[::1]:{d}/mcp", .{port}) });
    defer c.deinit();
    try c.send(1, .post, "{}", &.{});
    var want: [128]u8 = undefined;
    const answer = try std.mem.print(&want, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"host\":\"[::1]:{d}\"}}}}", .{port});
    var answered = false;
    while (true) switch (try c.next(test_wait_ms)) {
        .message => |m| {
            try testing.expectEqualStrings(answer, m.bytes);
            answered = true;
        },
        .ended => |e| {
            try testing.expectEqual(Ending.complete, e.how);
            break;
        },
        .timeout => return error.TestTimeout,
        else => {},
    };
    try testing.expect(answered);
}

test "a URL that std.Uri reads as [::1] but that names more, or that writes the host another way, makes no connection" {
    var kept: Kept = undefined;
    try kept.serve(try listenIpv6Loopback(), .keep);
    defer kept.stop();
    const port = kept.server.socket.address.getPort();
    // `std.Uri.parse` drops what follows `]` up to the port, so it reads the
    // first three as host `[::1]` and the server's port.
    const written = [_]struct { before: []const u8, after: []const u8 }{
        .{ .before = "http://[::1].evil.example:", .after = "/mcp" },
        .{ .before = "http://[::1]x:", .after = "/mcp" },
        .{ .before = "http://[::1]:80:", .after = "/mcp" },
        .{ .before = "http://user@[::1]:", .after = "/mcp" },
        .{ .before = "http://%5B::1%5D:", .after = "/mcp" },
        // `std.http` speaks only its own lowercase scheme, so a connection
        // opened for this one would carry no request.
        .{ .before = "HTTP://[::1]:", .after = "/mcp" },
    };
    for (written) |w| {
        var url_buffer: [96]u8 = undefined;
        const url = try std.mem.print(&url_buffer, "{s}{d}{s}", .{ w.before, port, w.after });
        var c: Client = undefined;
        try c.init(testing.io, testing.allocator, .{ .url = url });
        defer c.deinit();
        try c.send(1, .post, "{}", &.{});
        try testing.expectEqual(Ending.broken, try endingOf(&c));
        try c.fetch(2, .post, url, "{}", "application/json", &.{});
        try testing.expectEqual(@as(u16, 0), try fetchedStatus(&c));
    }
    // The server accepts connections in order, so had any of those reached
    // it, this one would not be its first.
    var c: Client = undefined;
    try c.init(testing.io, testing.allocator, .{ .url = kept.url });
    defer c.deinit();
    try c.send(1, .post, "{}", &.{});
    try testing.expectEqual(Ending.complete, try endingOf(&c));
    try testing.expectEqual(@as(u32, 1), kept.connections.load(.monotonic));
    try testing.expectEqual(@as(u32, 1), kept.requests.load(.monotonic));
}

const FakeConnectIo = struct {
    var base: Io = undefined;
    var vtable: Io.VTable = undefined;
    var auth_ip: []const u8 = "93.184.216.35";
    var mcp_ips: []const []const u8 = &.{"93.184.216.34"};
    var connect_ip: ?[]const u8 = null;
    var redirect: ?Io.net.IpAddress = null;
    var calls: std.atomic.Value(u32) = .init(0);
    var peer_lock: Io.Mutex = .init;
    var peer_map: [8]struct { fd: ?Io.net.Socket.Handle = null, addr: Io.net.IpAddress = .{ .ip4 = .unspecified(0) } } = @splat(.{});
    var peer_i: u3 = 0;
    var fail_next_tls: bool = false;
    var last_failed_fd: ?Io.net.Socket.Handle = null;
    var last_ok_fd: ?Io.net.Socket.Handle = null;

    fn init(auth: []const u8, mcp: []const []const u8, allow_ip: ?[]const u8, target: ?Io.net.IpAddress) Io {
        base = testing.io;
        vtable = base.vtable.*;
        vtable.netLookup = lookup;
        vtable.netConnectIp = connect;
        auth_ip = auth;
        mcp_ips = mcp;
        connect_ip = allow_ip;
        redirect = target;
        calls.store(0, .release);
        peer_map = @splat(.{});
        peer_i = 0;
        fail_next_tls = false;
        last_failed_fd = null;
        last_ok_fd = null;
        test_peer = if (allow_ip != null) peerOf else null;
        return .{ .userdata = base.userdata, .vtable = &vtable };
    }

    fn reset() void {
        test_peer = null;
    }

    fn peerOf(fd: Io.net.Socket.Handle) ?Io.net.IpAddress {
        peer_lock.lockUncancelable(base);
        defer peer_lock.unlock(base);
        for (peer_map) |p| if (p.fd == fd) return p.addr;
        return null;
    }

    fn prepareTls(hc: *std.http.Client, _: std.Uri) anyerror!void {
        hc.now = .zero;
    }

    fn failFirstTlsRequest(hc: *std.http.Client, method: std.http.Method, uri: std.Uri, options: std.http.Client.RequestOptions) host_api.RequestError!std.http.Client.Request {
        var req = try (host_api.Proxy{}).request(hc, method, uri, options);
        if (fail_next_tls) {
            fail_next_tls = false;
            last_failed_fd = req.connection.?.stream_reader.stream.socket.handle;
            req.connection.?.closing = true;
            req.deinit();
            return error.TlsInitializationFailed;
        }
        last_ok_fd = req.connection.?.stream_reader.stream.socket.handle;
        return req;
    }

    fn lookup(u: ?*anyopaque, host: Io.net.HostName, queue: *Io.Queue(Io.net.HostName.LookupResult), options: Io.net.HostName.LookupOptions) Io.net.HostName.LookupError!void {
        _ = u;
        defer queue.close(base);
        const list: []const []const u8 = if (std.mem.eql(u8, host.bytes, "auth.example"))
            &.{auth_ip}
        else if (std.mem.eql(u8, host.bytes, "mcp.example"))
            mcp_ips
        else
            &.{host.bytes};
        for (list) |text| {
            const addr = Io.net.IpAddress.parse(text, options.port) catch return error.UnknownHostName;
            queue.putOne(base, .{ .address = addr }) catch return;
        }
    }

    fn connect(u: ?*anyopaque, address: *const Io.net.IpAddress, options: Io.net.IpAddress.ConnectOptions) Io.net.IpAddress.ConnectError!Io.net.Socket {
        _ = calls.fetchAdd(1, .acq_rel);
        if (connect_ip) |expected| if (redirect) |target| {
            const parsed = Io.net.IpAddress.parse(expected, address.getPort()) catch return error.ConnectionRefused;
            if (parsed.eql(address)) {
                var t = target;
                const sock = try base.vtable.netConnectIp(u, &t, options);
                peer_lock.lockUncancelable(base);
                for (&peer_map) |*p| if (p.fd == sock.handle) {
                    p.addr = address.*;
                    peer_lock.unlock(base);
                    return sock;
                };
                peer_map[peer_i] = .{ .fd = sock.handle, .addr = address.* };
                peer_i +%= 1;
                peer_lock.unlock(base);
                return sock;
            }
        };
        return error.ConnectionRefused;
    }
};

test "sign-in fetch from a public MCP server refuses private resolved addresses without connecting" {
    const cases = [_]struct { ip: []const u8, expected: []const u8 }{
        .{ .ip = "10.0.0.5", .expected = "refused private address 10.0.0.5:80" },
        .{ .ip = "192.168.1.1", .expected = "refused private address 192.168.1.1:80" },
        .{ .ip = "127.0.0.1", .expected = "refused private address 127.0.0.1:80" },
        .{ .ip = "169.254.169.254", .expected = "refused private address 169.254.169.254:80" },
        .{ .ip = "::1", .expected = "refused private address [::1]:80" },
        .{ .ip = "fc00::1", .expected = "refused private address [fc00::1]:80" },
    };
    for (cases) |case| {
        const fake_io = FakeConnectIo.init(case.ip, &.{"93.184.216.34"}, null, null);
        var c: Client = undefined;
        try c.init(fake_io, testing.allocator, .{ .url = "http://93.184.216.34/mcp" });
        defer c.deinit();
        try c.fetch(1, .get, "http://auth.example/token", null, "", &.{});
        const got = (try c.next(test_wait_ms)).fetched;
        try testing.expectEqual(@as(u16, 0), got.status);
        try testing.expectEqual(@as(u32, 0), FakeConnectIo.calls.load(.acquire));
        try testing.expectEqualStrings(case.expected, got.refused.?);
        try testing.expectEqualStrings(case.expected, c.refusedError(1).?);
        try testing.expectEqual(@as(?[]const u8, null), c.refusedError(2));
    }
}

test "sign-in fetch from a public MCP server allows a public resolved address" {
    const fake_io = FakeConnectIo.init("93.184.216.35", &.{"93.184.216.34"}, null, null);
    var c: Client = undefined;
    try c.init(fake_io, testing.allocator, .{ .url = "http://93.184.216.34/mcp" });
    defer c.deinit();
    try c.fetch(1, .get, "http://auth.example/token", null, "", &.{});
    const got = (try c.next(test_wait_ms)).fetched;
    try testing.expectEqual(@as(u16, 0), got.status);
    try testing.expectEqual(@as(?[]const u8, null), got.refused);
    try testing.expectEqual(@as(u32, 1), FakeConnectIo.calls.load(.acquire));
}

test "sign-in fetch from a private MCP server allows private resolved addresses" {
    for ([_][2][]const u8{
        .{ "http://10.0.0.1/mcp", "10.0.0.2" },
        .{ "http://192.168.1.10/mcp", "192.168.1.20" },
        .{ "http://127.0.0.1/mcp", "127.0.0.1" },
    }) |pair| {
        const fake_io = FakeConnectIo.init(pair[1], &.{}, null, null);
        var c: Client = undefined;
        try c.init(fake_io, testing.allocator, .{ .url = pair[0] });
        defer c.deinit();
        try c.fetch(1, .get, "http://auth.example/token", null, "", &.{});
        const got = (try c.next(test_wait_ms)).fetched;
        try testing.expectEqual(@as(?[]const u8, null), got.refused);
        try testing.expectEqual(@as(u32, 1), FakeConnectIo.calls.load(.acquire));
    }
    var kept: Kept = undefined;
    try kept.start(.close);
    defer kept.stop();
    // Private hostname learned from c.send using real getpeername (no test_peer override).
    const send_io = FakeConnectIo.init("10.0.0.2", &.{"10.0.0.1"}, "10.0.0.1", kept.server.socket.address);
    defer FakeConnectIo.reset();
    test_peer = null;
    var c1: Client = undefined;
    try c1.init(send_io, testing.allocator, .{ .url = "http://mcp.example/mcp" });
    defer c1.deinit();
    try c1.send(1, .post, "{}", &.{});
    try testing.expectEqual(Ending.complete, try endingOf(&c1));
    try testing.expectEqual(PeerKind.private, c1.serverPeer());
    FakeConnectIo.calls.store(0, .release);
    try c1.fetch(2, .get, "http://auth.example/token", null, "", &.{});
    try testing.expectEqual(@as(?[]const u8, null), (try c1.next(test_wait_ms)).fetched.refused);
    try testing.expectEqual(@as(u32, 1), FakeConnectIo.calls.load(.acquire));
    // Private hostname learned from initial same-origin probe fetch before c.send.
    const probe_io = FakeConnectIo.init("10.0.0.2", &.{"10.0.0.1"}, "10.0.0.1", kept.server.socket.address);
    var c2: Client = undefined;
    try c2.init(probe_io, testing.allocator, .{ .url = "http://mcp.example/mcp" });
    defer c2.deinit();
    try c2.fetch(1, .post, "http://mcp.example/mcp", "{}", "application/json", &.{});
    try testing.expectEqual(@as(u16, 200), (try c2.next(test_wait_ms)).fetched.status);
    FakeConnectIo.calls.store(0, .release);
    try c2.fetch(2, .get, "http://auth.example/token", null, "", &.{});
    try testing.expectEqual(@as(?[]const u8, null), (try c2.next(test_wait_ms)).fetched.refused);
    try testing.expectEqual(@as(u32, 1), FakeConnectIo.calls.load(.acquire));
}

test "sign-in fetch respects proxy configuration and bypass routes" {
    const Routes = struct {
        fn allow(_: std.Uri) bool {
            return true;
        }
        fn bypass(_: std.Uri) bool {
            return false;
        }
    };
    var local_proxy: std.http.Client.Proxy = .{
        .protocol = .plain,
        .host = .{ .bytes = "127.0.0.1" },
        .port = 8080,
        .authorization = null,
        .supports_connect = false,
    };
    // Explicit HTTP proxy is not blocked even when the MCP server is public.
    {
        const fake_io = FakeConnectIo.init("10.0.0.5", &.{"93.184.216.34"}, null, null);
        var c: Client = undefined;
        try c.init(fake_io, testing.allocator, .{ .url = "http://93.184.216.34/mcp", .proxy = .{ .http = &local_proxy } });
        defer c.deinit();
        try c.fetch(1, .get, "http://auth.example/token", null, "", &.{});
        try testing.expectEqual(@as(?[]const u8, null), (try c.next(test_wait_ms)).fetched.refused);
        try testing.expectEqual(@as(u32, 1), FakeConnectIo.calls.load(.acquire));
    }
    // Explicit HTTPS proxy is not blocked.
    {
        const fake_io = FakeConnectIo.init("10.0.0.5", &.{"93.184.216.34"}, null, null);
        var c: Client = undefined;
        try c.init(fake_io, testing.allocator, .{ .url = "https://93.184.216.34/mcp", .proxy = .{ .https = &local_proxy }, .prepare_tls = FakeConnectIo.prepareTls });
        defer c.deinit();
        try c.fetch(1, .get, "https://auth.example/token", null, "", &.{});
        try testing.expectEqual(@as(?[]const u8, null), (try c.next(test_wait_ms)).fetched.refused);
        try testing.expectEqual(@as(u32, 1), FakeConnectIo.calls.load(.acquire));
    }
    // Host-reported tunnel route (proxy.https null, as net_proxy provides) allows the connect.
    {
        const fake_io = FakeConnectIo.init("10.0.0.5", &.{"93.184.216.34"}, null, null);
        var c: Client = undefined;
        try c.init(fake_io, testing.allocator, .{ .url = "https://93.184.216.34/mcp", .proxy = .{ .routes = Routes.allow }, .prepare_tls = FakeConnectIo.prepareTls });
        defer c.deinit();
        try c.fetch(1, .get, "https://auth.example/token", null, "", &.{});
        try testing.expectEqual(@as(?[]const u8, null), (try c.next(test_wait_ms)).fetched.refused);
        try testing.expectEqual(@as(u32, 1), FakeConnectIo.calls.load(.acquire));
    }
    // Host-reported NO_PROXY bypass still enforces the public-address check.
    {
        const fake_io = FakeConnectIo.init("10.0.0.5", &.{"93.184.216.34"}, null, null);
        var c: Client = undefined;
        try c.init(fake_io, testing.allocator, .{ .url = "https://93.184.216.34/mcp", .proxy = .{ .routes = Routes.bypass }, .prepare_tls = FakeConnectIo.prepareTls });
        defer c.deinit();
        try c.fetch(1, .get, "https://auth.example/token", null, "", &.{});
        const got = (try c.next(test_wait_ms)).fetched;
        try testing.expectEqualStrings("refused private address 10.0.0.5:443", got.refused.?);
        try testing.expectEqual(@as(u32, 0), FakeConnectIo.calls.load(.acquire));
    }
}

test "sign-in fetch from a public MCP server refuses same-origin address change to a private address" {
    for ([_]Drop{ .keep, .close }) |drop| {
        var kept: Kept = undefined;
        try kept.start(drop);
        defer kept.stop();
        const fake_io = FakeConnectIo.init("10.0.0.5", &.{"93.184.216.34"}, "93.184.216.34", kept.server.socket.address);
        defer FakeConnectIo.reset();
        var c: Client = undefined;
        try c.init(fake_io, testing.allocator, .{ .url = "http://mcp.example/mcp" });
        defer c.deinit();
        try c.send(1, .post, "{}", &.{});
        try testing.expectEqual(Ending.complete, try endingOf(&c));
        FakeConnectIo.mcp_ips = &.{"10.0.0.5"};
        FakeConnectIo.calls.store(0, .release);
        try c.fetch(2, .get, "http://mcp.example/.well-known/oauth-protected-resource", null, "", &.{});
        const got = (try c.next(test_wait_ms)).fetched;
        try testing.expectEqual(@as(u16, 0), got.status);
        try testing.expectEqual(@as(u32, 0), FakeConnectIo.calls.load(.acquire));
        try testing.expectEqualStrings("refused private address 10.0.0.5:80", got.refused.?);
    }
}

test "sign-in fetch keeps refusing private addresses when a public server also advertises a private record" {
    var kept: Kept = undefined;
    try kept.start(.close);
    defer kept.stop();
    const fake_io = FakeConnectIo.init("10.0.0.5", &.{ "10.0.0.1", "93.184.216.34" }, "93.184.216.34", kept.server.socket.address);
    defer FakeConnectIo.reset();
    var c: Client = undefined;
    try c.init(fake_io, testing.allocator, .{ .url = "http://mcp.example/mcp" });
    defer c.deinit();
    try c.send(1, .post, "{}", &.{});
    try testing.expectEqual(Ending.complete, try endingOf(&c));
    FakeConnectIo.calls.store(0, .release);
    try c.fetch(2, .get, "http://auth.example/token", null, "", &.{});
    const got = (try c.next(test_wait_ms)).fetched;
    try testing.expectEqual(@as(u16, 0), got.status);
    try testing.expectEqual(@as(u32, 0), FakeConnectIo.calls.load(.acquire));
    try testing.expectEqualStrings("refused private address 10.0.0.5:80", got.refused.?);
}

test "sign-in fetch does not flip a public server to private after a failed private connect reuses its descriptor" {
    var kept: Kept = undefined;
    try kept.start(.close);
    defer kept.stop();
    const fake_io = FakeConnectIo.init("10.0.0.5", &.{"127.0.0.1"}, "127.0.0.1", kept.server.socket.address);
    defer FakeConnectIo.reset();
    FakeConnectIo.fail_next_tls = true;
    var c: Client = undefined;
    try c.init(fake_io, testing.allocator, .{ .url = "http://mcp.example/mcp", .proxy = .{ .request = FakeConnectIo.failFirstTlsRequest } });
    defer c.deinit();
    // Attempt 1 connects to 127.0.0.1 and fails TLS before commitPeer runs.
    try c.send(1, .post, "{}", &.{});
    try testing.expectEqual(Ending.broken, try endingOf(&c));
    try testing.expect(FakeConnectIo.last_failed_fd != null);
    try testing.expectEqual(PeerKind.unknown, c.serverPeer());
    // Attempt 2 connects to 93.184.216.34 (reusing the closed FD on POSIX) and succeeds.
    FakeConnectIo.mcp_ips = &.{"93.184.216.34"};
    FakeConnectIo.connect_ip = "93.184.216.34";
    try c.send(2, .post, "{}", &.{});
    try testing.expectEqual(Ending.complete, try endingOf(&c));
    try testing.expect(FakeConnectIo.last_ok_fd != null);
    try testing.expectEqual(PeerKind.public, c.serverPeer());
    FakeConnectIo.calls.store(0, .release);
    try c.fetch(3, .get, "http://auth.example/token", null, "", &.{});
    const got = (try c.next(test_wait_ms)).fetched;
    try testing.expectEqual(@as(u16, 0), got.status);
    try testing.expectEqual(@as(u32, 0), FakeConnectIo.calls.load(.acquire));
    try testing.expectEqualStrings("refused private address 10.0.0.5:80", got.refused.?);
}

test "sign-in fetch wrapper is idempotent and attributes concurrent refusals by port" {
    const w1 = wrapPublicIo(testing.io);
    const w2 = wrapPublicIo(w1);
    const w3 = wrapPublicIo(testing.io);
    try testing.expectEqual(w1.vtable, w2.vtable);
    try testing.expectEqual(w1.vtable, w3.vtable);
    const before = connect_hook.seq.load(.acquire);
    const a1 = try Io.net.IpAddress.parse("10.0.0.1", 8443);
    const a2 = try Io.net.IpAddress.parse("10.0.0.2", 9443);
    try testing.expectError(error.AccessDenied, w1.vtable.netConnectIp(w1.userdata, &a1, .{ .mode = .stream }));
    try testing.expectError(error.AccessDenied, w1.vtable.netConnectIp(w1.userdata, &a2, .{ .mode = .stream }));
    const m1 = refusedSince(testing.io, testing.allocator, before, 8443).?;
    defer testing.allocator.free(m1);
    const m2 = refusedSince(testing.io, testing.allocator, before, 9443).?;
    defer testing.allocator.free(m2);
    try testing.expectEqualStrings("refused private address 10.0.0.1:8443", m1);
    try testing.expectEqualStrings("refused private address 10.0.0.2:9443", m2);
}
