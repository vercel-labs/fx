const std = @import("std");
const builtin = @import("builtin");
const atomic_value = @import("../mcp/atomic_value.zig");
const debug_trace = @import("debug_trace.zig");
const io_mod = @import("io.zig");
const ipv6_loopback = @import("ipv6_loopback.zig");
const local_address = @import("local_address.zig");
const network_watch = @import("../network_watch/network_watch.zig");
const poll_once = @import("poll_once.zig");
const tls_roots = @import("tls_roots.zig");
const net_proxy = @import("net_proxy.zig");
const secret = @import("../auth/secret.zig");

/// Long-lived HTTP client wrapper that keeps std's ConnectionPool alive
/// across requests to one product origin. std already implements acquire,
/// release, and thread safety; this wrapper owns the product concerns std
/// does not: client lifetime, launch warming, idle staleness, and a current
/// certificate-validity clock.
///
/// Ownership: created once per process by the provider runtime, borrowed by
/// request paths. All methods are safe to call from concurrent request
/// threads (the underlying std pool is internally mutex-guarded).
const default_ttl_ms: i64 = 30_000;
const default_deinit_budget_ms: i64 = 500;
const deinit_poll_ms: i64 = 10;
/// `std.http.Client.ConnectionPool.free_size` defaults to 32; 64 keeps
/// per-socket idle stamps inline with headroom and zero heap allocation (RULES D8).
const max_tracked_idle: usize = 64;
const max_tls_clock_staleness_ms: i64 = 1 * 60 * 60 * 1_000;

const IdleStamp = struct {
    conn: ?*std.http.Client.Connection = null,
    since_ms: i64 = 0,
};

const ParkedIdle = struct {
    conn: *std.http.Client.Connection,
    since_ms: ?i64,
};

fn bootMilliTimestamp(io: std.Io) i64 {
    return @intCast(@divFloor(std.Io.Timestamp.now(io, .boot).nanoseconds, std.time.ns_per_ms));
}

pub const HttpPool = struct {
    /// What `client` allocates through. A connection block holds a request's
    /// head, with its `Authorization` key, until `endPooledRequest` wipes it
    /// before releasing the connection back to `pool.free`; one closed sooner
    /// still holds it, so every block is wiped before it goes back to the
    /// allocator `init` was given (RULES.md S3,
    /// `tests/tla/secret/SecretWipe.tla` NoSecretReleased). It only reads its
    /// child after `init`, so the threads that share the pool share it safely.
    wiping: secret.Wiping,
    client: std.http.Client,
    /// std checks server certificates against `client.now` and reads it
    /// without a lock during TLS setup. Every fresh TLS connection setup on
    /// `client` holds this shared; advancing the clock holds it exclusively.
    setup_lock: std.Io.RwLock = .init,
    /// Pooled connections idle longer than this are closed instead of reused.
    /// std's pool has no liveness tracking; a gracefully-idle-closed
    /// connection fails only when the next request writes to it or reads its
    /// head. `openRequest` reports reuse so the gateway client can resend that
    /// request once on a fresh connection. Idle age is tracked per socket on
    /// the monotonic boot clock so sleep counts, one expired socket is evicted
    /// without discarding fresher siblings, and wall-clock jumps do not skew it.
    ttl_ms: i64 = default_ttl_ms,
    last_route_gen: atomic_value.Value(u64) = .init(0),
    last_tls_clock_refresh_ms: atomic_value.Value(i64) = .init(0),
    tls_clock_refresh_blocked: std.atomic.Value(bool) = .init(false),
    /// Guards `idle_stamps`. When nested with `client.connection_pool.mutex`,
    /// always acquire `client.connection_pool.mutex` before `idle_mutex`.
    idle_mutex: std.Io.Mutex = .init,
    idle_stamps: [max_tracked_idle]IdleStamp = @splat(.{}),
    /// Tests only: skips `peerReadableOrClosed` in `takeIdleConnection` so
    /// stale-retry tests can deterministically exercise the in-flight FIN path.
    skip_idle_probe_for_test: bool = false,
    warm_started: std.atomic.Value(bool) = .init(false),
    warm_done: std.atomic.Value(bool) = .init(false),
    /// Connection opens running on their own threads (src/gateway/client.zig
    /// OpenJob). One a request walked away from may still be inside a
    /// DNS lookup that never returns.
    open_jobs: std.atomic.Value(u32) = .init(0),
    deinitialized: bool = false,

    pub const DestroyDisposition = enum {
        /// Pool resources released; caller may free the HttpPool itself.
        destroyed,
        /// A warm flight is still inside connect and owns the client. The
        /// pool is intentionally leaked; only reachable while a process is
        /// exiting or abandoning state, so the memory dies with the process.
        abandoned_warm_flight,
        /// A connection open a request walked away from still owns the
        /// client; the pool is leaked the same way.
        abandoned_open_job,
    };

    /// Sets the pool up in place. Its client allocates through `wiping`, a
    /// field of the pool, so the pool must not move after this, as its
    /// client must not either.
    pub fn init(self: *HttpPool, alloc: std.mem.Allocator) void {
        self.* = .{ .wiping = .init(alloc), .client = undefined };
        self.client = net_proxy.newClient(self.wiping.allocator());
    }

    /// Tears the pool down, sharing one `default_deinit_budget_ms` awake-clock
    /// deadline across `warm_done` and `open_jobs`. When a flight is still
    /// running past the deadline, abandons rather than freeing memory the
    /// thread is using (only reachable on process-abandon paths, RULES.md P2).
    pub fn deinit(self: *HttpPool) DestroyDisposition {
        return self.deinitByDeadline(io_mod.awakeMilliTimestamp() +| default_deinit_budget_ms);
    }

    /// Tears the pool down, waiting at most until `deadline_ms` on the awake
    /// clock across both `warm_done` and `open_jobs`.
    fn deinitByDeadline(self: *HttpPool, deadline_ms: i64) DestroyDisposition {
        if (self.deinitialized) return .destroyed;
        self.deinitialized = true;
        if (self.warm_started.load(.acquire) and !waitUntil(self, deadline_ms, warmFlightDone)) {
            debug_trace.logf("gateway", "pool_deinit result=abandoned_warm_flight", .{});
            return .abandoned_warm_flight;
        }
        if (!waitUntil(self, deadline_ms, openJobsDone)) {
            debug_trace.logf("gateway", "pool_deinit result=abandoned_open_job jobs={d}", .{self.open_jobs.load(.acquire)});
            return .abandoned_open_job;
        }
        self.client.deinit();
        return .destroyed;
    }

    /// Waits until `done` returns true or the awake clock reaches `deadline_ms`.
    fn waitUntil(self: *const HttpPool, deadline_ms: i64, comptime done: fn (*const HttpPool) bool) bool {
        while (!done(self)) {
            const remaining_ms = deadline_ms - io_mod.awakeMilliTimestamp();
            if (remaining_ms <= 0) return done(self);
            const step_ms = @min(remaining_ms, deinit_poll_ms);
            io_mod.getIo().sleep(.fromMilliseconds(step_ms), .awake) catch |err| switch (err) {
                error.Canceled => {
                    // Deinit cannot fail; stop waiting promptly and preserve cancellation.
                    io_mod.getIo().recancel();
                    return done(self);
                },
            };
        }
        return true;
    }

    fn warmFlightDone(self: *const HttpPool) bool {
        return self.warm_done.load(.acquire);
    }

    fn openJobsDone(self: *const HttpPool) bool {
        return self.open_jobs.load(.acquire) == 0;
    }

    pub fn beginOpenJob(self: *HttpPool) void {
        _ = self.open_jobs.fetchAdd(1, .acq_rel);
    }

    /// A job's last touch of the pool.
    pub fn endOpenJob(self: *HttpPool) void {
        _ = self.open_jobs.fetchSub(1, .acq_rel);
    }

    fn recordIdle(self: *HttpPool, connection: *std.http.Client.Connection, now_ms: i64) void {
        const io = self.client.io;
        self.idle_mutex.lockUncancelable(io);
        defer self.idle_mutex.unlock(io);
        var free_slot: ?usize = null;
        var oldest_slot: usize = 0;
        var oldest_ms: i64 = std.math.maxInt(i64);
        for (&self.idle_stamps, 0..) |*slot, idx| {
            if (slot.conn == connection) {
                slot.since_ms = now_ms;
                return;
            }
            if (slot.conn == null) {
                if (free_slot == null) free_slot = idx;
            } else if (slot.since_ms < oldest_ms) {
                oldest_ms = slot.since_ms;
                oldest_slot = idx;
            }
        }
        self.idle_stamps[free_slot orelse oldest_slot] = .{ .conn = connection, .since_ms = now_ms };
    }

    fn takeIdleStamp(self: *HttpPool, connection: *std.http.Client.Connection) ?i64 {
        const io = self.client.io;
        self.idle_mutex.lockUncancelable(io);
        defer self.idle_mutex.unlock(io);
        return self.takeIdleStampLocked(connection);
    }

    fn takeIdleStampLocked(self: *HttpPool, connection: *std.http.Client.Connection) ?i64 {
        for (&self.idle_stamps) |*slot| {
            if (slot.conn == connection) {
                const since_ms = slot.since_ms;
                slot.* = .{};
                return since_ms;
            }
        }
        return null;
    }

    fn peekIdleStampLocked(self: *const HttpPool, connection: *const std.http.Client.Connection) ?i64 {
        for (&self.idle_stamps) |*slot| {
            if (slot.conn == connection) return slot.since_ms;
        }
        return null;
    }

    fn clearIdleStamp(self: *HttpPool, connection: *std.http.Client.Connection) void {
        _ = self.takeIdleStamp(connection);
    }

    fn isIdleExpired(self: *const HttpPool, since_ms: i64, now_ms: i64) bool {
        return @as(i128, now_ms) - since_ms > self.ttl_ms;
    }

    /// Free-connection count for observability; owns the std-pool locking so
    /// callers never touch connection_pool internals.
    pub fn freeConnectionCount(self: *HttpPool) usize {
        const io = io_mod.getIo();
        self.client.connection_pool.mutex.lockUncancelable(io);
        defer self.client.connection_pool.mutex.unlock(io);
        return self.client.connection_pool.free_len;
    }

    /// Establishes one connection to the URL's origin and parks it in the
    /// pool. Best-effort: failures are traced, never propagated.
    fn warm(self: *HttpPool, url: []const u8) void {
        const io = io_mod.getIo();
        const uri = std.Uri.parse(url) catch return;
        // Client.connect skips the TLS preamble that Client.request performs;
        // Tls.create requires the roots loaded and now set.
        tls_roots.prepareClient(&self.client, uri) catch |err| {
            debug_trace.logf("gateway", "pool_warm result=error stage=tls_init err={t}", .{err});
            return;
        };
        self.seedTlsClockStampIfLoaded();
        var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
        const to = ipv6_loopback.poolCriteria(uri, &host_buf) orelse return;
        const started = bootMilliTimestamp(io);
        const conn = conn: {
            const needs_tls_lock = to.protocol == .tls;
            if (needs_tls_lock) self.setup_lock.lockSharedUncancelable(io);
            defer if (needs_tls_lock) self.setup_lock.unlockShared(io);
            break :conn net_proxy.connect(&self.client, to.host, to.port, to.protocol) catch |err| {
                debug_trace.logf("gateway", "pool_warm result=error err={t}", .{err});
                return;
            };
        };
        self.recordIdle(conn, bootMilliTimestamp(io));
        self.client.connection_pool.release(conn, io);
        debug_trace.logf("gateway", "pool_warm result=ok elapsed_ms={d}", .{bootMilliTimestamp(io) - started});
    }

    /// Spawns the warmer on a detached thread, at most once per pool.
    /// `url` must remain valid for the process lifetime (string literals and
    /// environment-variable storage both qualify). Test builds never spawn;
    /// call warm() synchronously to exercise the logic.
    pub fn warmAsync(self: *HttpPool, url: []const u8) void {
        if (comptime builtin.is_test) return;
        if (self.warm_started.swap(true, .acq_rel)) return;
        const thread = std.Thread.spawn(.{}, warmThreadMain, .{ self, url }) catch {
            self.warm_started.store(false, .release);
            return;
        };
        thread.detach();
    }

    fn warmThreadMain(self: *HttpPool, url: []const u8) void {
        defer self.warm_done.store(true, .release);
        self.warm(url);
    }

    /// Returns the shared client after applying the idle-staleness policy for
    /// this origin. Call once per request, before opening.
    pub fn clientFor(self: *HttpPool, url: []const u8) *std.http.Client {
        self.drainIfStale(url);
        return &self.client;
    }

    /// Opens a request on the shared client with a current certificate
    /// clock, and reports whether it reuses an idle pooled connection, which
    /// the server may have closed while it sat idle. When none is idle, std
    /// may still reuse one that another request released in between; that
    /// counts as fresh, so its failures are reported. The setup lock is held
    /// shared through connection setup; the exclusive holder only stores a
    /// timestamp, so the wait is bounded.
    pub fn openRequest(
        self: *HttpPool,
        method: std.http.Method,
        uri: std.Uri,
        options: std.http.Client.RequestOptions,
    ) (net_proxy.OpenError || tls_roots.PrepareError)!PooledRequest {
        return self.openRequestWith(method, uri, options, false);
    }

    /// Like `openRequest`, but bypasses idle connections currently parked for
    /// `uri`'s origin so a stale-connection retry dials fresh without closing
    /// healthy sibling sockets.
    pub fn openRequestFresh(
        self: *HttpPool,
        method: std.http.Method,
        uri: std.Uri,
        options: std.http.Client.RequestOptions,
    ) (net_proxy.OpenError || tls_roots.PrepareError)!PooledRequest {
        return self.openRequestWith(method, uri, options, true);
    }

    fn openRequestWith(
        self: *HttpPool,
        method: std.http.Method,
        uri: std.Uri,
        options: std.http.Client.RequestOptions,
        force_fresh: bool,
    ) (net_proxy.OpenError || tls_roots.PrepareError)!PooledRequest {
        try tls_roots.prepareClient(&self.client, uri);
        self.refreshTlsClock();
        self.seedTlsClockStampIfLoaded();
        const io = self.client.io;
        var pooled_options = options;
        var parked_buf: [max_tracked_idle]ParkedIdle = undefined;
        // Both `std.http.Client.connect` and `net_proxy` call `findConnection`
        // when `options.connection == null`, so temporarily move matching idle
        // sockets onto `used` while dialing fresh and restore them afterwards.
        const parked_len = if (force_fresh and options.connection == null) self.parkMatchingIdle(uri, &parked_buf) else 0;
        defer if (parked_len > 0) self.restoreParkedIdle(parked_buf[0..parked_len]);
        const idle = if (!force_fresh and options.connection == null) self.takeIdleConnection(uri) else null;
        if (idle) |entry| pooled_options.connection = entry.conn;
        // Zig 0.17.1 Tls.create reads `client.now.?` without `ca_bundle_lock`,
        // so fresh TLS dials keep `setup_lock` shared; reused connections and
        // plain HTTP skip it.
        const needs_tls_dial = idle == null and options.connection == null and !std.ascii.eqlIgnoreCase(uri.scheme, "http");
        if (needs_tls_dial) self.setup_lock.lockSharedUncancelable(io);
        defer if (needs_tls_dial) self.setup_lock.unlockShared(io);
        const request = net_proxy.open(&self.client, method, uri, pooled_options) catch |err| {
            if (idle) |entry| {
                if (entry.since_ms) |since_ms| self.recordIdle(entry.conn, since_ms);
                self.client.connection_pool.release(entry.conn, io);
            }
            return err;
        };
        return .{ .request = request, .reused = idle != null };
    }

    fn matchesCriteria(connection: *std.http.Client.Connection, criteria: std.http.Client.ConnectionPool.Criteria) bool {
        if (connection.protocol != criteria.protocol) return false;
        if (connection.port != criteria.port) return false;
        return connection.host().eql(criteria.host);
    }

    fn parkMatchingIdle(self: *HttpPool, uri: std.Uri, out: *[max_tracked_idle]ParkedIdle) usize {
        var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
        const criteria = ipv6_loopback.poolCriteria(uri, &host_buf) orelse return 0;
        const proxy_criteria: ?std.http.Client.ConnectionPool.Criteria = if (criteria.protocol == .plain)
            if (self.client.http_proxy) |proxy| .{
                .host = proxy.host,
                .port = proxy.port,
                .protocol = proxy.protocol,
            } else null
        else
            null;
        const io = self.client.io;
        const pool = &self.client.connection_pool;
        pool.mutex.lockUncancelable(io);
        defer pool.mutex.unlock(io);
        self.idle_mutex.lockUncancelable(io);
        defer self.idle_mutex.unlock(io);
        var len: usize = 0;
        var next = pool.free.first;
        while (next) |node| {
            next = node.next;
            if (len == out.len) break;
            const connection: *std.http.Client.Connection = @alignCast(@fieldParentPtr("pool_node", node));
            const matches_origin = matchesCriteria(connection, criteria);
            const matches_proxy = if (proxy_criteria) |pc| matchesCriteria(connection, pc) else false;
            if (!matches_origin and !matches_proxy) continue;
            pool.acquireUnsafe(connection);
            out[len] = .{
                .conn = connection,
                .since_ms = self.takeIdleStampLocked(connection),
            };
            len += 1;
        }
        return len;
    }

    fn restoreParkedIdle(self: *HttpPool, parked: []const ParkedIdle) void {
        const io = self.client.io;
        const now_ms = bootMilliTimestamp(io);
        for (parked) |entry| {
            if (entry.since_ms) |since_ms| {
                if (self.isIdleExpired(since_ms, now_ms)) {
                    self.destroyTaken(io, entry.conn);
                    continue;
                }
                self.recordIdle(entry.conn, since_ms);
            }
            self.client.connection_pool.release(entry.conn, io);
        }
    }

    /// Takes an idle pooled connection to the URI's origin. Returns null when
    /// none is free or a proxy carries the request, in which case std connects
    /// as usual. Drains matching idle sockets on route changes, and drops
    /// connections past their own idle TTL, whose local address left the
    /// machine, or that are already readable/closed.
    fn takeIdleConnection(self: *HttpPool, uri: std.Uri) ?ParkedIdle {
        var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
        const criteria = ipv6_loopback.poolCriteria(uri, &host_buf) orelse return null;
        const proxy = switch (criteria.protocol) {
            .plain => self.client.http_proxy,
            .tls => self.client.https_proxy,
        };
        if (proxy != null) return null;
        const io = self.client.io;
        const current_route_gen = network_watch.poll().route_gen;
        if (self.updateRouteGen(current_route_gen)) {
            const drained = self.closeIdleMatching(io, criteria);
            if (drained > 0) {
                debug_trace.logf("gateway", "pool_drain_route_change count={d} route_gen={d}", .{ drained, current_route_gen });
            }
            return null;
        }
        const now_boot = bootMilliTimestamp(io);
        while (true) {
            const connection = (self.client.connection_pool.findConnection(io, criteria) catch |err| switch (err) {
                error.Canceled => {
                    io.recancel();
                    return null;
                },
            }) orelse return null;
            const since_ms = self.takeIdleStamp(connection);
            if (since_ms) |stamp| {
                if (self.isIdleExpired(stamp, now_boot)) {
                    self.destroyTaken(io, connection);
                    debug_trace.logf("gateway", "event=pool_drop_idle_ttl idle_ms={d} ttl_ms={d}", .{ @as(i128, now_boot) - stamp, self.ttl_ms });
                    continue;
                }
            }
            if (addressGone(connection)) {
                self.destroyTaken(io, connection);
                debug_trace.logf("gateway", "event=pool_drop_address_gone dropped=idle connection reason=its local address left the machine", .{});
                continue;
            }
            if (!(builtin.is_test and self.skip_idle_probe_for_test) and peerReadableOrClosed(connection)) {
                self.destroyTaken(io, connection);
                debug_trace.logf("gateway", "event=pool_drop_peer_closed dropped=idle connection reason=socket readable or closed while idle", .{});
                continue;
            }
            return .{ .conn = connection, .since_ms = since_ms };
        }
    }

    fn peerReadableOrClosed(connection: *std.http.Client.Connection) bool {
        return socketReadableOrClosed(
            connection.protocol,
            connection.stream_writer.stream.socket.handle,
            connection.stream_reader.interface.buffered().len,
        );
    }

    fn socketReadableOrClosed(protocol: std.http.Client.Protocol, fd: anytype, buffered_len: usize) bool {
        if (protocol == .plain and buffered_len > 0) return true;
        if (comptime builtin.target.os.tag == .macos or builtin.target.os.tag == .linux) {
            const error_mask = std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL;
            const poll_mask = std.posix.POLL.IN | error_mask;
            var fds = [_]std.posix.pollfd{.{
                .fd = fd,
                .events = poll_mask,
                .revents = 0,
            }};
            while (true) {
                const rc = poll_once.pollRaw(&fds, 1, 0);
                switch (std.posix.errno(rc)) {
                    .SUCCESS => {
                        if (rc == 0) return false;
                        const revents = fds[0].revents;
                        if ((revents & error_mask) != 0) return true;
                        if ((revents & std.posix.POLL.IN) == 0) return false;
                        switch (protocol) {
                            .plain => return true,
                            .tls => {
                                // TLS 1.3 servers can send post-handshake
                                // NewSessionTicket records (0x17) on an idle
                                // socket, and TLS 1.2 may send handshake/CCS
                                // records (0x16/0x14). Evict on EOF, error,
                                // plaintext alerts (0x15), or non-TLS bytes
                                // such as trailing plaintext garbage.
                                var byte: [1]u8 = undefined;
                                const peek_flags: u32 = std.posix.MSG.PEEK | std.posix.MSG.DONTWAIT;
                                while (true) {
                                    const peek_rc = std.posix.system.recvfrom(fd, &byte, 1, peek_flags, null, null);
                                    return switch (std.posix.errno(peek_rc)) {
                                        .SUCCESS => peek_rc == 0 or (byte[0] != 0x17 and byte[0] != 0x16 and byte[0] != 0x14),
                                        .INTR => continue,
                                        .AGAIN => false,
                                        else => true,
                                    };
                                }
                            },
                        }
                    },
                    .INTR => continue,
                    else => return false,
                }
            }
        }
        return false;
    }

    fn addressGone(connection: *std.http.Client.Connection) bool {
        const address = local_address.of(connection.stream_writer.stream.socket.handle) orelse return false;
        return local_address.missing(address);
    }

    /// Destroys a connection `findConnection` returned, which sits on the
    /// used list; destroy does not touch the lists.
    fn destroyTaken(self: *HttpPool, io: std.Io, connection: *std.http.Client.Connection) void {
        self.clearIdleStamp(connection);
        self.client.connection_pool.mutex.lockUncancelable(io);
        self.client.connection_pool.used.remove(&connection.pool_node);
        self.client.connection_pool.mutex.unlock(io);
        connection.destroy(io);
    }

    /// std sets `client.now` once, when the CA bundle first loads, so a
    /// long-lived process would reject every certificate issued after that
    /// moment as not yet valid. Skips while another connection setup is
    /// reading the clock; the next open advances it instead.
    fn refreshTlsClock(self: *HttpPool) void {
        const client = &self.client;
        const io = client.io;
        if (!self.setup_lock.tryLock(io)) {
            self.tls_clock_refresh_blocked.store(true, .release);
            return;
        }
        defer self.setup_lock.unlock(io);
        self.tls_clock_refresh_blocked.store(false, .release);
        client.ca_bundle_lock.lockUncancelable(io);
        defer client.ca_bundle_lock.unlock(io);
        // Unloaded: std's request preamble sets the clock with the bundle.
        if (client.now == null) return;
        const now = std.Io.Clock.real.now(io);
        client.now = now;
        self.last_tls_clock_refresh_ms.store(@intCast(@divFloor(now.nanoseconds, std.time.ns_per_ms)), .release);
    }

    fn seedTlsClockStampIfLoaded(self: *HttpPool) void {
        if (self.last_tls_clock_refresh_ms.load(.acquire) != 0) return;
        const io = self.client.io;
        self.client.ca_bundle_lock.lockSharedUncancelable(io);
        const loaded_now = self.client.now;
        self.client.ca_bundle_lock.unlockShared(io);
        const ts = loaded_now orelse return;
        const ts_ms: i64 = @intCast(@divFloor(ts.nanoseconds, std.time.ns_per_ms));
        // Reserve 0 as the unseeded sentinel so even a very old timestamp counts as seeded.
        _ = self.last_tls_clock_refresh_ms.cmpxchgStrong(0, @max(ts_ms, 1), .acq_rel, .acquire);
    }

    /// Returns true when `refreshTlsClock` could not acquire `setup_lock`
    /// exclusively and `now_real_ms` is past `max_tls_clock_staleness_ms` since
    /// the last refresh.
    pub fn tlsClockStale(self: *HttpPool, now_real_ms: i64) bool {
        var last = self.last_tls_clock_refresh_ms.load(.acquire);
        if (last == 0) {
            self.seedTlsClockStampIfLoaded();
            last = self.last_tls_clock_refresh_ms.load(.acquire);
        }
        if (last == 0 or now_real_ms - last <= max_tls_clock_staleness_ms) return false;
        self.refreshTlsClock();
        return self.tls_clock_refresh_blocked.load(.acquire) and
            now_real_ms - self.last_tls_clock_refresh_ms.load(.acquire) > max_tls_clock_staleness_ms;
    }

    fn updateRouteGen(self: *HttpPool, current: u64) bool {
        var prev = self.last_route_gen.load(.acquire);
        while (prev != current) {
            if (self.last_route_gen.cmpxchgWeak(prev, current, .acq_rel, .acquire)) |observed| {
                prev = observed;
                continue;
            }
            return true;
        }
        return false;
    }

    fn drainIfStale(self: *HttpPool, url: []const u8) void {
        const uri = std.Uri.parse(url) catch return;
        var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
        const criteria = ipv6_loopback.poolCriteria(uri, &host_buf) orelse return;
        const io = self.client.io;
        const current_route_gen = network_watch.poll().route_gen;
        if (self.updateRouteGen(current_route_gen)) {
            const drained = self.closeIdleMatching(io, criteria);
            if (drained > 0) {
                debug_trace.logf("gateway", "pool_drain_route_change count={d} route_gen={d}", .{ drained, current_route_gen });
            }
            return;
        }
        const now_ms = bootMilliTimestamp(io);
        const pool = &self.client.connection_pool;
        var drained: usize = 0;
        while (true) {
            var expired: [max_tracked_idle]*std.http.Client.Connection = undefined;
            var expired_len: usize = 0;
            {
                pool.mutex.lockUncancelable(io);
                defer pool.mutex.unlock(io);
                self.idle_mutex.lockUncancelable(io);
                defer self.idle_mutex.unlock(io);
                var next = pool.free.first;
                while (next) |node| {
                    next = node.next;
                    const connection: *std.http.Client.Connection = @alignCast(@fieldParentPtr("pool_node", node));
                    if (!matchesCriteria(connection, criteria)) continue;
                    const since_ms = self.peekIdleStampLocked(connection) orelse continue;
                    if (!self.isIdleExpired(since_ms, now_ms)) continue;
                    pool.free.remove(node);
                    pool.free_len -= 1;
                    _ = self.takeIdleStampLocked(connection);
                    expired[expired_len] = connection;
                    expired_len += 1;
                    if (expired_len == expired.len) break;
                }
            }
            if (expired_len == 0) break;
            for (expired[0..expired_len]) |connection| {
                connection.destroy(io);
            }
            drained += expired_len;
        }
        if (drained > 0) {
            debug_trace.logf("gateway", "pool_drain_stale count={d} ttl_ms={d}", .{ drained, self.ttl_ms });
        }
    }

    /// Closes every idle pooled connection to the URL's origin and returns
    /// how many it closed.
    pub fn closeIdleConnections(self: *HttpPool, url: []const u8) usize {
        const io = io_mod.getIo();
        const uri = std.Uri.parse(url) catch return 0;
        var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
        const criteria = ipv6_loopback.poolCriteria(uri, &host_buf) orelse return 0;
        return self.closeIdleMatching(io, criteria);
    }

    fn closeIdleMatching(self: *HttpPool, io: std.Io, criteria: std.http.Client.ConnectionPool.Criteria) usize {
        var closed: usize = 0;
        while (true) {
            // A cancelled drain stops early and leaves the cancellation pending.
            const conn = (self.client.connection_pool.findConnection(io, criteria) catch |err| switch (err) {
                error.Canceled => {
                    io.recancel();
                    break;
                },
            }) orelse break;
            self.destroyTaken(io, conn);
            closed += 1;
        }
        return closed;
    }
};

/// Separates foreground model streams from side calls (safety reviews, session
/// titles) so side traffic never steals foreground's pre-warmed socket, while
/// both pools share one `default_deinit_budget_ms` exit deadline (RULES.md P2).
/// Like `HttpPool`, each pool holds an internal `secret.Wiping` pointer, so a
/// `PoolPair` must stay in place after `init`.
pub const PoolPair = struct {
    foreground: HttpPool,
    side_call: HttpPool,

    pub fn init(self: *PoolPair, alloc: std.mem.Allocator) void {
        self.foreground.init(alloc);
        self.side_call.init(alloc);
    }

    /// Warms one connection on `foreground` only; `side_call` connects on demand.
    pub fn warmForegroundAsync(self: *PoolPair, url: []const u8) void {
        self.foreground.warmAsync(url);
    }

    /// Tears both pools down under one shared `default_deinit_budget_ms` budget.
    pub fn deinit(self: *PoolPair) HttpPool.DestroyDisposition {
        return self.deinitByDeadline(io_mod.awakeMilliTimestamp() +| default_deinit_budget_ms);
    }

    /// Tears both pools down by `deadline_ms` on the awake clock, returning
    /// `.destroyed` only when both freed cleanly so the caller never destroys a
    /// `PoolPair` while either pool still has an in-flight warm or open job.
    fn deinitByDeadline(self: *PoolPair, deadline_ms: i64) HttpPool.DestroyDisposition {
        const fg = self.foreground.deinitByDeadline(deadline_ms);
        const side = self.side_call.deinitByDeadline(deadline_ms);
        return if (fg != .destroyed) fg else side;
    }
};

/// A request opened on the pool, and whether it reuses an idle connection.
const PooledRequest = struct {
    request: std.http.Client.Request,
    reused: bool,
};

/// Ends `request` using Zig 0.17 `std.http.Client.Request.deinit`'s `closing`
/// and drain check, then wipes its connection's spent buffers and stamps its
/// monotonic idle time while the connection is still exclusively owned on
/// `connection_pool.used` — before `connection_pool.release` exposes it on
/// `connection_pool.free`. This closes the TOCTOU window where another thread
/// could borrow a socket before its `Authorization` header is wiped
/// (RULES.md S3, `tests/tla/secret/SecretWipe.tla` NoSecretReleased).
pub fn endPooledRequest(pool: ?*HttpPool, request: *std.http.Client.Request) void {
    const client = request.client;
    const io = client.io;
    const connection = request.connection orelse {
        request.deinit();
        return;
    };
    request.connection = null;
    connection.closing = connection.closing or switch (request.reader.state) {
        .ready => false,
        .received_head => c: {
            if (request.payload_pending) break :c true;
            if (request.method == .HEAD) break :c false;
            // Unbounded response framing (`.none` with no `Content-Length`,
            // including post-head `receiveHead` failures before framing fields
            // are populated) would block reading the raw socket until EOF and
            // still leave `reader.state == .body_none != .ready`.
            if (request.response_transfer_encoding == .none and request.response_content_length == null) break :c true;

            const reader = request.reader.bodyReader(&.{}, request.response_transfer_encoding, request.response_content_length);
            _ = reader.discardRemaining() catch |err| switch (err) {
                error.ReadFailed => break :c true,
            };
            break :c request.reader.state != .ready;
        },
        else => true,
    };
    wipeSpent(connection);
    if (!connection.closing) {
        if (pool) |shared| shared.recordIdle(connection, bootMilliTimestamp(io));
    } else {
        if (pool) |shared| shared.clearIdleStamp(connection);
    }
    client.connection_pool.release(connection, io);
    request.* = undefined;
}

/// Zeroes what an idle connection's plaintext buffers hold that no read or
/// write needs again: all that its writer sent, and all that its reader
/// handed out or holds past what it read. Bytes read but not yet handed out
/// stay for the next read, and the buffer positions do not change. Under TLS
/// these are the buffers before encryption and after decryption.
fn wipeSpent(connection: *std.http.Client.Connection) void {
    const writer = connection.writer();
    std.crypto.secureZero(u8, writer.buffer[writer.end..]);
    const reader = connection.reader();
    std.crypto.secureZero(u8, reader.buffer[0..reader.seek]);
    std.crypto.secureZero(u8, reader.buffer[reader.end..]);
}

test "warm and drain tolerate malformed urls without touching the pool" {
    var pool: HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();
    pool.warm("not a url");
    pool.warm("ftp://unsupported.example");
    _ = pool.clientFor("not a url");
    try std.testing.expectEqual(@as(usize, 0), pool.freeConnectionCount());
}

test "drainIfStale skips within-ttl and empty pools" {
    var pool: HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();
    _ = pool.clientFor("https://ai-gateway.vercel.sh/v4/ai/language-model");
    try std.testing.expectEqual(@as(usize, 0), pool.freeConnectionCount());
    pool.ttl_ms = 0; // force stale on next call; empty pool drains zero
    _ = pool.clientFor("https://ai-gateway.vercel.sh/v4/ai/language-model");
    try std.testing.expectEqual(@as(usize, 0), pool.freeConnectionCount());
}

test "warmAsync is a no-op in test builds" {
    var pool: HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();
    pool.warmAsync("https://127.0.0.1:1/unreachable");
    try std.testing.expect(!pool.warm_started.load(.acquire));
}

test "TLS clock refresh leaves an unloaded clock for std to load" {
    var pool: HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();
    pool.refreshTlsClock();
    try std.testing.expect(pool.client.now == null);
}

test "TLS clock refresh skips while a connection setup reads the clock" {
    var pool: HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();
    const io = pool.client.io;
    // As though the bundle loaded when the process started, long ago.
    const stale = std.Io.Timestamp.fromNanoseconds(1);
    pool.client.now = stale;

    pool.setup_lock.lockSharedUncancelable(io);
    pool.refreshTlsClock();
    try std.testing.expectEqual(stale.nanoseconds, pool.client.now.?.nanoseconds);
    pool.setup_lock.unlockShared(io);

    const before = std.Io.Clock.real.now(io);
    pool.refreshTlsClock();
    try std.testing.expect(pool.client.now.?.nanoseconds >= before.nanoseconds);
}

test "openRequest advances a stale clock before connection setup" {
    const zio = io_mod.getIo();
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(zio, .{ .reuse_address = true });
    defer server.deinit(zio);
    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{server.socket.address.getPort()});
    defer std.testing.allocator.free(url);

    var pool: HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();
    pool.client.now = std.Io.Timestamp.fromNanoseconds(1);
    const before = std.Io.Clock.real.now(zio);

    // The listen backlog completes the connect without any server accept.
    var opened = try pool.openRequest(.POST, try std.Uri.parse(url), .{});
    defer opened.request.deinit();
    try std.testing.expect(pool.client.now.?.nanoseconds >= before.nanoseconds);
    try std.testing.expect(!opened.reused);
}

test "a pooled connection that held a request's key goes back wiped when the pool closes it" {
    const testing_allocator = @import("testing_allocator.zig");
    const testing_listener = @import("testing_listener.zig");
    const needle = "SECRET_MARK_bearer";
    const Server = struct {
        io_backend: std.Io.Threaded = .init_single_threaded,
        server: std.Io.net.Server,
        stopping: std.atomic.Value(bool) = .init(false),
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }

        fn serve(self: *@This()) !void {
            const zio = self.io_backend.io();
            var stream = (try testing_listener.acceptUnlessStopping(&self.server, zio, &self.stopping)) orelse return;
            defer stream.close(zio);
            var read_buf: [4096]u8 = undefined;
            var reader = stream.reader(zio, &read_buf);
            var head: [8192]u8 = undefined;
            var len: usize = 0;
            while (len < head.len) {
                head[len] = try reader.interface.takeByte();
                len += 1;
                if (std.mem.endsWith(u8, head[0..len], "\r\n\r\n")) break;
            }
            var write_buf: [256]u8 = undefined;
            var writer = stream.writer(zio, &write_buf);
            try writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
            try writer.interface.flush();
            // Keeps the connection open, as a keep-alive server does, until
            // the pool closes it.
            _ = reader.interface.discardRemaining() catch {};
        }
    };

    var server: Server = .{ .server = undefined };
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    server.server = try address.listen(server.io_backend.io(), .{ .reuse_address = true });
    defer server.server.deinit(server.io_backend.io());
    const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
    defer {
        server.stopping.store(true, .seq_cst);
        thread.join();
    }
    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/v1/chat/completions", .{server.server.socket.address.getPort()});
    defer std.testing.allocator.free(url);

    var scan: testing_allocator.ReleaseScan = .{ .needle = needle };
    var pool: HttpPool = undefined;
    pool.init(scan.allocator());
    // Runs before the join above, so the server sees the close.
    defer _ = pool.deinit();
    var opened = try pool.openRequest(.POST, try std.Uri.parse(url), .{
        .headers = .{ .authorization = .{ .override = "Bearer " ++ needle } },
    });
    try opened.request.sendBodiless();
    var response = try opened.request.receiveHead(&.{});
    _ = try response.reader(&.{}).discardRemaining();
    opened.request.deinit();
    // The connection waits in the pool with the request's head in its block.
    try std.testing.expectEqual(@as(usize, 1), pool.freeConnectionCount());

    try std.testing.expectEqual(HttpPool.DestroyDisposition.destroyed, pool.deinit());
    try scan.expectWiped();
    if (server.failure) |err| return err;
}

test "a kept connection waits in the pool holding none of its last request or answer, and carries the next request" {
    const testing_allocator = @import("testing_allocator.zig");
    const testing_listener = @import("testing_listener.zig");
    const needle = "SECRET_MARK_bearer";
    const first_body = "{\"token\":\"" ++ needle ++ "\"}";
    const first_answer = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n", .{first_body.len}) ++ first_body;
    const second_answer = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
    const Server = struct {
        io_backend: std.Io.Threaded = .init_single_threaded,
        server: std.Io.net.Server,
        stopping: std.atomic.Value(bool) = .init(false),
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }

        /// Answers the first request, then waits for the second request before
        /// sending the second answer so the idle connection holds no unsolicited
        /// bytes between requests. Keeps the connection open until the pool
        /// closes it.
        fn serve(self: *@This()) !void {
            const zio = self.io_backend.io();
            var stream = (try testing_listener.acceptUnlessStopping(&self.server, zio, &self.stopping)) orelse return;
            defer stream.close(zio);
            var read_buf: [4096]u8 = undefined;
            var reader = stream.reader(zio, &read_buf);
            while ((try reader.interface.takeDelimiterInclusive('\n')).len > 2) {}
            var write_buf: [512]u8 = undefined;
            var writer = stream.writer(zio, &write_buf);
            try writer.interface.writeAll(first_answer);
            try writer.interface.flush();
            while ((try reader.interface.takeDelimiterInclusive('\n')).len > 2) {}
            try writer.interface.writeAll(second_answer);
            try writer.interface.flush();
            // This read only holds the connection open. It ends when the pool
            // closes the connection, by the end of the stream or by an error,
            // and the test checks the pool, not how this read ends.
            _ = reader.interface.discardRemaining() catch {};
        }
    };

    var server: Server = .{ .server = undefined };
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    server.server = try address.listen(server.io_backend.io(), .{ .reuse_address = true });
    defer server.server.deinit(server.io_backend.io());
    const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
    defer {
        server.stopping.store(true, .seq_cst);
        thread.join();
    }
    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/v1/chat/completions", .{server.server.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    const uri = try std.Uri.parse(url);

    var scan: testing_allocator.HeldScan = .{ .needle = needle };
    var pool: HttpPool = undefined;
    pool.init(scan.allocator());
    // Runs before the join above, so the server sees the close.
    defer _ = pool.deinit();
    var body: [64]u8 = undefined;

    var first = try pool.openRequest(.POST, uri, .{
        .headers = .{ .authorization = .{ .override = "Bearer " ++ needle } },
    });
    try first.request.sendBodiless();
    var first_response = try first.request.receiveHead(&.{});
    var first_body_read: std.Io.Writer = .fixed(&body);
    _ = try first_response.reader(&.{}).streamRemaining(&first_body_read);
    try std.testing.expectEqualStrings(first_body, first_body_read.buffered());
    endPooledRequest(null, &first.request);

    // The connection waits cleanly with nothing of the first request or its answer.
    try std.testing.expectEqual(@as(usize, 1), pool.freeConnectionCount());
    try std.testing.expectEqual(@as(usize, 0), scan.holding());

    var second = try pool.openRequest(.POST, uri, .{});
    try std.testing.expect(second.reused);
    try second.request.sendBodiless();
    var second_response = try second.request.receiveHead(&.{});
    var second_body_read: std.Io.Writer = .fixed(&body);
    _ = try second_response.reader(&.{}).streamRemaining(&second_body_read);
    try std.testing.expectEqualStrings("ok", second_body_read.buffered());
    endPooledRequest(null, &second.request);
    try std.testing.expectEqual(@as(usize, 1), pool.freeConnectionCount());
    if (server.failure) |err| return err;
}

test "openRequest reports a reused idle connection and returns it to the pool" {
    const zio = io_mod.getIo();
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(zio, .{ .reuse_address = true });
    defer server.deinit(zio);
    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{server.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    const uri = try std.Uri.parse(url);

    var pool: HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();

    // The listen backlog completes the connect without any server accept.
    pool.warm(url);
    try std.testing.expectEqual(@as(usize, 1), pool.freeConnectionCount());

    var opened = try pool.openRequest(.POST, uri, .{});
    try std.testing.expect(opened.reused);
    try std.testing.expectEqual(@as(usize, 0), pool.freeConnectionCount());
    opened.request.deinit();
    try std.testing.expectEqual(@as(usize, 1), pool.freeConnectionCount());

    try std.testing.expectEqual(@as(usize, 1), pool.closeIdleConnections(url));
    try std.testing.expectEqual(@as(usize, 0), pool.freeConnectionCount());
    try std.testing.expectEqual(@as(usize, 0), pool.closeIdleConnections("not a url"));
}

test "plain http to [::1] opens on the IPv6 loopback, and its idle connection is warmed, reused and drained like any other" {
    const zio = io_mod.getIo();
    var server = try @import("testing_listener.zig").listenIpv6Loopback(zio);
    defer server.deinit(zio);
    const url = try std.testing.allocator.print("http://[::1]:{d}/v1/chat/completions", .{server.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    const uri = try std.Uri.parse(url);

    var pool: HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();

    // The listen backlog completes the connect without any server accept.
    var first = try pool.openRequest(.POST, uri, .{});
    try std.testing.expect(!first.reused);
    first.request.deinit();
    try std.testing.expectEqual(@as(usize, 1), pool.freeConnectionCount());

    var second = try pool.openRequest(.POST, uri, .{});
    try std.testing.expect(second.reused);
    second.request.deinit();
    try std.testing.expectEqual(@as(usize, 1), pool.closeIdleConnections(url));
    try std.testing.expectEqual(@as(usize, 0), pool.freeConnectionCount());

    pool.warm(url);
    try std.testing.expectEqual(@as(usize, 1), pool.freeConnectionCount());
}

test "drain evicts a real parked connection past the TTL" {
    const zio = io_mod.getIo();
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(zio, .{ .reuse_address = true });
    defer server.deinit(zio);
    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{server.socket.address.getPort()});
    defer std.testing.allocator.free(url);

    var pool: HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();

    // The listen backlog completes the connect without any server accept.
    pool.warm(url);
    try std.testing.expectEqual(@as(usize, 1), pool.freeConnectionCount());

    pool.ttl_ms = 0; // every parked connection past its stamp is stale
    const parked: *std.http.Client.Connection = @alignCast(@fieldParentPtr("pool_node", pool.client.connection_pool.free.first.?));
    pool.recordIdle(parked, bootMilliTimestamp(zio) - 1000);
    _ = pool.clientFor(url);
    try std.testing.expectEqual(@as(usize, 0), pool.freeConnectionCount());
}

test "openRequest closes an idle connection whose local address left the machine" {
    if (comptime !local_address.supported) return error.SkipZigTest;
    const zio = io_mod.getIo();
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(zio, .{ .reuse_address = true });
    defer server.deinit(zio);
    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{server.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    const uri = try std.Uri.parse(url);

    var pool: HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();
    // The listen backlog completes the connect without any server accept.
    pool.warm(url);
    try std.testing.expectEqual(@as(usize, 1), pool.freeConnectionCount());

    local_address.test_missing = true;
    var opened = pool.openRequest(.POST, uri, .{}) catch |err| {
        local_address.test_missing = false;
        return err;
    };
    local_address.test_missing = false;
    // The idle connection was closed, and the request dialed a fresh one.
    try std.testing.expect(!opened.reused);
    try std.testing.expectEqual(@as(usize, 0), pool.freeConnectionCount());
    opened.request.deinit();
    try std.testing.expectEqual(@as(usize, 1), pool.freeConnectionCount());
}

test "per-socket idle TTL evicts only expired sockets and leaves fresh siblings" {
    const zio = io_mod.getIo();
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(zio, .{ .reuse_address = true });
    defer server.deinit(zio);
    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{server.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    const uri = try std.Uri.parse(url);

    var pool: HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();

    var first = try pool.openRequest(.POST, uri, .{});
    const first_conn = first.request.connection.?;
    var second = try pool.openRequest(.POST, uri, .{});
    const second_conn = second.request.connection.?;
    try std.testing.expect(first_conn != second_conn);

    endPooledRequest(&pool, &first.request);
    endPooledRequest(&pool, &second.request);
    try std.testing.expectEqual(@as(usize, 2), pool.freeConnectionCount());

    const now_ms = bootMilliTimestamp(zio);
    pool.ttl_ms = 1_000;
    pool.recordIdle(first_conn, now_ms - 5_000);
    pool.recordIdle(second_conn, now_ms);

    _ = pool.clientFor(url);
    try std.testing.expectEqual(@as(usize, 1), pool.freeConnectionCount());

    var reused = try pool.openRequest(.POST, uri, .{});
    try std.testing.expect(reused.reused);
    try std.testing.expectEqual(second_conn, reused.request.connection.?);
    endPooledRequest(&pool, &reused.request);

    // `takeIdleConnection` also rejects a socket whose stamp expired directly.
    pool.recordIdle(second_conn, now_ms - 5_000);
    var fresh = try pool.openRequest(.POST, uri, .{});
    try std.testing.expect(!fresh.reused);
    try std.testing.expectEqual(@as(usize, 0), pool.freeConnectionCount());
    endPooledRequest(&pool, &fresh.request);
}

test "openRequestFresh bypasses idle sibling sockets without closing them" {
    const zio = io_mod.getIo();
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(zio, .{ .reuse_address = true });
    defer server.deinit(zio);
    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{server.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    const uri = try std.Uri.parse(url);

    var pool: HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();

    pool.warm(url);
    try std.testing.expectEqual(@as(usize, 1), pool.freeConnectionCount());
    const sibling: *std.http.Client.Connection = @alignCast(@fieldParentPtr("pool_node", pool.client.connection_pool.free.first.?));

    var fresh = try pool.openRequestFresh(.POST, uri, .{});
    try std.testing.expect(!fresh.reused);
    try std.testing.expect(fresh.request.connection.? != sibling);
    try std.testing.expectEqual(@as(usize, 1), pool.freeConnectionCount());
    endPooledRequest(&pool, &fresh.request);
    try std.testing.expectEqual(@as(usize, 2), pool.freeConnectionCount());

    // A rejected fresh open restores every parked idle socket.
    try std.testing.expectError(error.InvalidHttpHeader, pool.openRequestFresh(.POST, uri, .{
        .headers = .{ .authorization = .{ .override = "Bearer bad\r\n" } },
    }));
    try std.testing.expectEqual(@as(usize, 2), pool.freeConnectionCount());
}

test "endPooledRequest wipes spent authorization before release and wipes closing sockets on destroy" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    const testing_allocator = @import("testing_allocator.zig");
    const testing_listener = @import("testing_listener.zig");
    const needle = "SECRET_MARK_before_release";
    const Server = struct {
        io_backend: std.Io.Threaded = .init_single_threaded,
        server: std.Io.net.Server,
        stopping: std.atomic.Value(bool) = .init(false),
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }

        fn serve(self: *@This()) !void {
            const zio = self.io_backend.io();
            var stream = (try testing_listener.acceptUnlessStopping(&self.server, zio, &self.stopping)) orelse return;
            defer stream.close(zio);
            var read_buf: [4096]u8 = undefined;
            var reader = stream.reader(zio, &read_buf);
            var write_buf: [256]u8 = undefined;
            var writer = stream.writer(zio, &write_buf);
            while (true) {
                while (true) {
                    const line = reader.interface.takeDelimiterInclusive('\n') catch return;
                    if (line.len <= 2) break;
                }
                try writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
                try writer.interface.flush();
            }
        }
    };

    var server: Server = .{ .server = undefined };
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    server.server = try address.listen(server.io_backend.io(), .{ .reuse_address = true });
    defer server.server.deinit(server.io_backend.io());
    const server_thread = try std.Thread.spawn(.{}, Server.run, .{&server});
    var server_joined = false;
    defer if (!server_joined) {
        server.stopping.store(true, .seq_cst);
        server_thread.join();
    };
    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{server.server.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    const uri = try std.Uri.parse(url);

    var held_scan: testing_allocator.HeldScan = .{ .needle = needle };
    var pool: HttpPool = undefined;
    pool.init(held_scan.allocator());
    defer _ = pool.deinit();

    var first = try pool.openRequest(.POST, uri, .{
        .headers = .{ .authorization = .{ .override = "Bearer " ++ needle } },
    });
    const conn = first.request.connection.?;
    try first.request.sendBodiless();
    var first_response = try first.request.receiveHead(&.{});
    _ = try first_response.reader(&.{}).discardRemaining();
    try std.testing.expect(held_scan.holding() > 0);

    // Hold `connection_pool.mutex` while another thread calls `endPooledRequest`
    // so the socket cannot enter `pool.free` until we inspect it.
    const Releaser = struct {
        pool: *HttpPool,
        request: *std.http.Client.Request,
        start: std.Io.Event = .unset,

        fn run(self: *@This()) void {
            self.start.waitUncancelable(self.pool.client.io);
            endPooledRequest(self.pool, self.request);
        }
    };
    var releaser: Releaser = .{ .pool = &pool, .request = &first.request };
    const releaser_thread = try std.Thread.spawn(.{}, Releaser.run, .{&releaser});
    var releaser_joined = false;
    defer if (!releaser_joined) releaser_thread.join();
    const io = pool.client.io;
    {
        pool.client.connection_pool.mutex.lockUncancelable(io);
        defer pool.client.connection_pool.mutex.unlock(io);
        releaser.start.set(io);
        const deadline_ms = io_mod.awakeMilliTimestamp() + 3_000;
        var stamped = false;
        while (io_mod.awakeMilliTimestamp() < deadline_ms) {
            pool.idle_mutex.lockUncancelable(io);
            stamped = pool.peekIdleStampLocked(conn) != null;
            pool.idle_mutex.unlock(io);
            if (stamped) break;
            // A failed yield only checks the stamp once more.
            std.Thread.yield() catch {};
        }
        try std.testing.expect(stamped);
        try std.testing.expectEqual(@as(usize, 0), pool.client.connection_pool.free_len);
        try std.testing.expectEqual(@as(usize, 0), held_scan.holding());
    }
    releaser_thread.join();
    releaser_joined = true;
    try std.testing.expectEqual(@as(usize, 1), pool.freeConnectionCount());
    try std.testing.expectEqual(HttpPool.DestroyDisposition.destroyed, pool.deinit());

    // A closing connection is destroyed through `secret.Wiping`, never returned.
    var release_scan: testing_allocator.ReleaseScan = .{ .needle = needle };
    var closing_pool: HttpPool = undefined;
    closing_pool.init(release_scan.allocator());
    defer _ = closing_pool.deinit();
    var second = try closing_pool.openRequest(.POST, uri, .{
        .headers = .{ .authorization = .{ .override = "Bearer " ++ needle } },
    });
    try second.request.sendBodiless();
    second.request.connection.?.closing = true;
    endPooledRequest(&closing_pool, &second.request);
    try std.testing.expectEqual(@as(usize, 0), closing_pool.freeConnectionCount());
    try release_scan.expectWiped();
    server.stopping.store(true, .seq_cst);
    server_thread.join();
    server_joined = true;
    if (server.failure) |err| return err;
}

test "PoolPair shares one 500 ms deinit deadline across both pools and only warms foreground" {
    const FakeAwakeClock = @import("awake_clock_testing.zig").FakeAwakeClock;
    var clock = FakeAwakeClock.install();
    defer clock.deinit();

    var pools: PoolPair = undefined;
    pools.init(std.testing.allocator);
    pools.warmForegroundAsync("https://127.0.0.1:1/unreachable");
    try std.testing.expect(!pools.side_call.warm_started.load(.acquire));

    // Zero heap allocations have happened on either client, so leaving both
    // pools abandoned simulates hung warm flights with no allocator leak.
    pools.foreground.warm_started.store(true, .release);
    pools.side_call.warm_started.store(true, .release);
    try std.testing.expectEqual(HttpPool.DestroyDisposition.abandoned_warm_flight, pools.deinit());
    try std.testing.expectEqual(default_deinit_budget_ms, FakeAwakeClock.elapsedMs());

    // When foreground is clean and side_call has an open job, PoolPair still
    // returns the abandoned disposition so callers keep the struct alive.
    var second_clock_pool: PoolPair = undefined;
    second_clock_pool.init(std.testing.allocator);
    second_clock_pool.side_call.beginOpenJob();
    try std.testing.expectEqual(HttpPool.DestroyDisposition.abandoned_open_job, second_clock_pool.deinit());
    try std.testing.expectEqual(default_deinit_budget_ms * 2, FakeAwakeClock.elapsedMs());
}

test "endPooledRequest closes without blocking when received_head has no framing" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    const testing_listener = @import("testing_listener.zig");
    const cases = [_]struct {
        raw: []const u8,
        expect_err: ?anyerror,
    }{
        .{ .raw = "NOT-HTTP\r\n\r\n", .expect_err = error.HttpHeadersInvalid },
        .{ .raw = "HTTP/1.1 200 OK\r\n\r\n", .expect_err = null },
    };
    for (cases) |case| {
        const Server = struct {
            io_backend: std.Io.Threaded = .init_single_threaded,
            server: std.Io.net.Server,
            stopping: std.atomic.Value(bool) = .init(false),
            response: []const u8,
            failure: ?anyerror = null,

            fn run(self: *@This()) void {
                self.serve() catch |err| {
                    self.failure = err;
                };
            }

            fn serve(self: *@This()) !void {
                const zio = self.io_backend.io();
                var stream = (try testing_listener.acceptUnlessStopping(&self.server, zio, &self.stopping)) orelse return;
                defer stream.close(zio);
                var read_buf: [4096]u8 = undefined;
                var reader = stream.reader(zio, &read_buf);
                var head: [8192]u8 = undefined;
                var len: usize = 0;
                while (len < head.len) {
                    head[len] = try reader.interface.takeByte();
                    len += 1;
                    if (std.mem.endsWith(u8, head[0..len], "\r\n\r\n")) break;
                }
                var write_buf: [256]u8 = undefined;
                var writer = stream.writer(zio, &write_buf);
                try writer.interface.writeAll(self.response);
                try writer.interface.flush();
                // Keep the socket open until `endPooledRequest` closes it.
                _ = reader.interface.discardRemaining() catch {};
            }
        };

        var server: Server = .{ .server = undefined, .response = case.raw };
        var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        server.server = try address.listen(server.io_backend.io(), .{ .reuse_address = true });
        defer server.server.deinit(server.io_backend.io());
        const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
        var joined = false;
        defer if (!joined) {
            server.stopping.store(true, .seq_cst);
            thread.join();
        };
        const url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{server.server.socket.address.getPort()});
        defer std.testing.allocator.free(url);

        var pool: HttpPool = undefined;
        pool.init(std.testing.allocator);
        defer _ = pool.deinit();
        var opened = try pool.openRequest(.POST, try std.Uri.parse(url), .{ .keep_alive = true });
        try opened.request.sendBodiless();
        if (case.expect_err) |expected| {
            try std.testing.expectError(expected, opened.request.receiveHead(&.{}));
        } else {
            _ = try opened.request.receiveHead(&.{});
        }
        try std.testing.expect(opened.request.reader.state == .received_head);
        try std.testing.expect(!opened.request.connection.?.closing);

        endPooledRequest(&pool, &opened.request);
        try std.testing.expectEqual(@as(usize, 0), pool.freeConnectionCount());
        // Wait for the server to observe EOF from the closed socket before stopping.
        thread.join();
        joined = true;
        if (server.failure) |err| return err;
    }
}

test "openRequest evicts an idle connection closed by its peer via poll" {
    if (comptime builtin.target.os.tag != .macos and builtin.target.os.tag != .linux) return error.SkipZigTest;
    const zio = io_mod.getIo();
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(zio, .{ .reuse_address = true });
    defer server.deinit(zio);
    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{server.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    const uri = try std.Uri.parse(url);

    var pool: HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();

    var first = try pool.openRequest(.POST, uri, .{ .keep_alive = true });
    var accepted = try server.accept(zio);
    endPooledRequest(&pool, &first.request);
    try std.testing.expectEqual(@as(usize, 1), pool.freeConnectionCount());

    // Close the server side so the parked client socket receives FIN/POLLIN.
    accepted.close(zio);
    // Wait until the loopback FIN is visible to poll (bounded, no fixed sleep).
    const kept: *std.http.Client.Connection = @alignCast(@fieldParentPtr("pool_node", pool.client.connection_pool.free.first.?));
    var fds = [_]std.posix.pollfd{.{
        .fd = kept.stream_writer.stream.socket.handle,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    _ = try poll_once.pollOnce(&fds, 1_000);

    var second = try pool.openRequest(.POST, uri, .{ .keep_alive = true });
    defer second.request.deinit();
    try std.testing.expect(!second.reused);
    try std.testing.expectEqual(@as(usize, 0), pool.freeConnectionCount());
}

test "openRequest evicts an idle connection with unread buffered bytes while endPooledRequest preserves them" {
    const zio = io_mod.getIo();
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(zio, .{ .reuse_address = true });
    defer server.deinit(zio);
    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/chat", .{server.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    const uri = try std.Uri.parse(url);

    var pool: HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();

    var first = try pool.openRequest(.POST, uri, .{ .keep_alive = true });
    const conn = first.request.connection.?;
    @memcpy(conn.stream_reader.interface.buffer[0..4], "HTTP");
    conn.stream_reader.interface.seek = 0;
    conn.stream_reader.interface.end = 4;
    endPooledRequest(null, &first.request);
    try std.testing.expectEqualStrings("HTTP", conn.stream_reader.interface.buffered());

    var second = try pool.openRequest(.POST, uri, .{ .keep_alive = true });
    defer second.request.deinit();
    try std.testing.expect(!second.reused);
}

test "tlsClockStale reports a blocked refresh past the staleness threshold and recovers when unlocked" {
    var pool: HttpPool = undefined;
    pool.init(std.testing.allocator);
    defer _ = pool.deinit();
    const io = pool.client.io;
    const now_ms: i64 = @intCast(@divFloor(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));

    pool.client.now = std.Io.Timestamp.fromNanoseconds(1);
    pool.last_tls_clock_refresh_ms.store(now_ms - max_tls_clock_staleness_ms - 1, .release);

    pool.setup_lock.lockSharedUncancelable(io);
    try std.testing.expect(pool.tlsClockStale(now_ms));
    pool.setup_lock.unlockShared(io);

    try std.testing.expect(!pool.tlsClockStale(now_ms));

    // When last_tls_clock_refresh_ms is 0, tlsClockStale seeds from client.now rather than real.now.
    pool.client.now = std.Io.Timestamp.fromNanoseconds((now_ms - max_tls_clock_staleness_ms - 5_000) * std.time.ns_per_ms);
    pool.last_tls_clock_refresh_ms.store(0, .release);
    pool.tls_clock_refresh_blocked.store(false, .release);
    pool.setup_lock.lockSharedUncancelable(io);
    try std.testing.expect(pool.tlsClockStale(now_ms));
    pool.setup_lock.unlockShared(io);
}

test "socketReadableOrClosed evicts plain readable bytes but preserves TLS bytes until EOF" {
    if (comptime builtin.target.os.tag != .macos and builtin.target.os.tag != .linux) return error.SkipZigTest;
    const zio = io_mod.getIo();
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(zio, .{ .reuse_address = true });
    defer server.deinit(zio);
    const peer = std.Io.net.IpAddress{ .ip4 = .loopback(server.socket.address.getPort()) };
    var client_stream = try peer.connect(zio, .{ .mode = .stream });
    defer client_stream.close(zio);
    var server_stream = try server.accept(zio);
    var server_open = true;
    defer if (server_open) server_stream.close(zio);

    const fd = client_stream.socket.handle;
    try std.testing.expect(!HttpPool.socketReadableOrClosed(.plain, fd, 0));
    try std.testing.expect(HttpPool.socketReadableOrClosed(.plain, fd, 1));
    try std.testing.expect(!HttpPool.socketReadableOrClosed(.tls, fd, 0));

    // Write one byte simulating a TLS 1.3 post-handshake NewSessionTicket.
    var write_buf: [16]u8 = undefined;
    var writer = server_stream.writer(zio, &write_buf);
    try writer.interface.writeByte(0x17);
    try writer.interface.flush();
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    _ = try poll_once.pollOnce(&fds, 1_000);

    try std.testing.expect(HttpPool.socketReadableOrClosed(.plain, fd, 0));
    try std.testing.expect(!HttpPool.socketReadableOrClosed(.tls, fd, 0));

    // Consume the byte (confirming MSG_PEEK left it intact), then close the peer for EOF.
    var read_buf: [16]u8 = undefined;
    var reader = client_stream.reader(zio, &read_buf);
    try std.testing.expectEqual(@as(u8, 0x17), try reader.interface.takeByte());

    // Plaintext TLS alert (0x15) and non-TLS garbage ('G') must evict even on .tls.
    for ([_]u8{ 0x15, 'G' }) |bad| {
        try writer.interface.writeByte(bad);
        try writer.interface.flush();
        _ = try poll_once.pollOnce(&fds, 1_000);
        try std.testing.expect(HttpPool.socketReadableOrClosed(.tls, fd, 0));
        try std.testing.expectEqual(bad, try reader.interface.takeByte());
    }

    server_stream.close(zio);
    server_open = false;
    _ = try poll_once.pollOnce(&fds, 1_000);
    try std.testing.expect(HttpPool.socketReadableOrClosed(.tls, fd, 0));
}

const BodilessHttpTestReply = struct {
    raw: []const u8,
    close_after: bool = false,
};

const BodilessHttpTestServer = struct {
    io_backend: std.Io.Threaded = .init_single_threaded,
    server: std.Io.net.Server = undefined,
    replies: []const BodilessHttpTestReply,
    idle_timeout_ms: i64 = 3_000,
    stopping: std.atomic.Value(bool) = .init(false),
    accepted: std.atomic.Value(usize) = .init(0),
    served: std.atomic.Value(usize) = .init(0),
    timed_out: std.atomic.Value(bool) = .init(false),

    const ServeFuture = std.Io.Future(anyerror!void);

    fn start(self: *@This()) !ServeFuture {
        errdefer self.io_backend.deinit();
        var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        self.server = try address.listen(self.io_backend.io(), .{ .reuse_address = true });
        errdefer self.server.deinit(self.io_backend.io());
        return try std.testing.io.concurrent(serve, .{self});
    }

    fn stop(self: *@This(), fut: *ServeFuture) anyerror!void {
        self.stopping.store(true, .seq_cst);
        const res = fut.await(std.testing.io);
        self.server.deinit(self.io_backend.io());
        self.io_backend.deinit();
        return res;
    }

    fn port(self: *const @This()) u16 {
        return self.server.socket.address.getPort();
    }

    fn waitReadable(self: *@This(), zio: std.Io, fd: std.posix.fd_t) !enum { ready, stop, timeout } {
        const start_ms = bootMilliTimestamp(zio);
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        while (!self.stopping.load(.seq_cst)) {
            fds[0].revents = 0;
            if ((try poll_once.pollOnce(&fds, 10)) == .ready) return .ready;
            if (bootMilliTimestamp(zio) - start_ms >= self.idle_timeout_ms) return .timeout;
        }
        return .stop;
    }

    fn serve(self: *@This()) anyerror!void {
        const testing_listener = @import("testing_listener.zig");
        const zio = self.io_backend.io();
        while (!self.stopping.load(.seq_cst)) {
            var stream = (try testing_listener.acceptUnlessStopping(&self.server, zio, &self.stopping)) orelse return;
            defer stream.close(zio);
            _ = self.accepted.fetchAdd(1, .seq_cst);
            var read_buf: [4096]u8 = undefined;
            var reader = stream.reader(zio, &read_buf);
            var write_buf: [512]u8 = undefined;
            var writer = stream.writer(zio, &write_buf);
            while (!self.stopping.load(.seq_cst)) {
                if (reader.interface.bufferedLen() == 0) {
                    switch (try self.waitReadable(zio, stream.socket.handle)) {
                        .ready => {},
                        .stop => return,
                        .timeout => {
                            self.timed_out.store(true, .seq_cst);
                            return;
                        },
                    }
                }
                var head: [4096]u8 = undefined;
                var len: usize = 0;
                const got_head = while (len < head.len) {
                    const byte = reader.interface.takeByte() catch break false;
                    head[len] = byte;
                    len += 1;
                    if (std.mem.endsWith(u8, head[0..len], "\r\n\r\n")) break true;
                } else return error.StreamTooLong;
                if (!got_head) break;

                const idx = self.served.fetchAdd(1, .seq_cst);
                if (idx >= self.replies.len) return error.UnexpectedExtraRequest;
                const reply = self.replies[idx];
                try writer.interface.writeAll(reply.raw);
                try writer.interface.flush();
                if (reply.close_after) break;
            }
        }
    }
};

fn testReadResponseBody(response: *std.http.Client.Response, out: []u8, decompress_body: bool) ![]const u8 {
    var writer: std.Io.Writer = .fixed(out);
    if (decompress_body) {
        var transfer_buf: [128]u8 = undefined;
        var decomp_buf: [std.compress.flate.max_window_len]u8 = undefined;
        var decomp: std.http.Decompress = undefined;
        _ = try response.readerDecompressing(&transfer_buf, &decomp, &decomp_buf).streamRemaining(&writer);
    } else {
        var transfer_buf: [128]u8 = undefined;
        _ = try response.reader(&transfer_buf).streamRemaining(&writer);
    }
    return writer.buffered();
}

test "bodiless 204 and 304 responses without framing finish immediately and reuse keep-alive connections" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    if (comptime builtin.target.os.tag != .macos and builtin.target.os.tag != .linux) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const ok_second = "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nsecond";

    // (a) Keep-alive 204 (explicit Connection: keep-alive and implicit HTTP/1.1) with DPoP-Nonce header.
    const two_zero_four_cases = [_][]const u8{
        "HTTP/1.1 204 No Content\r\nConnection: keep-alive\r\nDPoP-Nonce: tok-1\r\n\r\n",
        "HTTP/1.1 204 No Content\r\nDPoP-Nonce: tok-1\r\n\r\n",
        "HTTP/1.1 204 No Content\r\nConnection: keep-alive\r\nContent-Length: 5\r\n\r\n",
        "HTTP/1.1 204 No Content\r\nConnection: keep-alive\r\nTransfer-Encoding: chunked\r\n\r\n",
    };
    for (two_zero_four_cases, 0..) |raw, idx| {
        const replies = [_]BodilessHttpTestReply{ .{ .raw = raw }, .{ .raw = ok_second } };
        var srv: BodilessHttpTestServer = .{ .replies = &replies };
        var fut = try srv.start();
        var stopped = false;
        defer if (!stopped) srv.stop(&fut) catch {};
        const url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/revoke", .{srv.port()});
        defer alloc.free(url);
        const uri = try std.Uri.parse(url);

        var pool: HttpPool = undefined;
        pool.init(alloc);
        defer _ = pool.deinit();

        {
            var first = try pool.openRequest(.POST, uri, .{ .keep_alive = true });
            defer endPooledRequest(&pool, &first.request);
            try first.request.sendBodiless();
            var res = try first.request.receiveHead(&.{});
            try std.testing.expectEqual(std.http.Status.no_content, res.head.status);
            if (idx < 2) {
                var saw_nonce = false;
                var it = res.head.iterateHeaders();
                while (it.next()) |h| {
                    if (std.ascii.eqlIgnoreCase(h.name, "DPoP-Nonce") and std.mem.eql(u8, h.value, "tok-1")) saw_nonce = true;
                }
                try std.testing.expect(saw_nonce);
            }
            var body_buf: [64]u8 = undefined;
            try std.testing.expectEqualStrings("", try testReadResponseBody(&res, &body_buf, false));
        }
        try std.testing.expectEqual(@as(usize, 1), pool.freeConnectionCount());

        {
            var second = try pool.openRequest(.GET, uri, .{ .keep_alive = true });
            defer endPooledRequest(&pool, &second.request);
            try std.testing.expect(second.reused);
            try second.request.sendBodiless();
            var res2 = try second.request.receiveHead(&.{});
            try std.testing.expectEqual(std.http.Status.ok, res2.head.status);
            var body_buf: [64]u8 = undefined;
            try std.testing.expectEqualStrings("second", try testReadResponseBody(&res2, &body_buf, false));
        }

        try std.testing.expect(!srv.timed_out.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 1), srv.accepted.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 2), srv.served.load(.seq_cst));
        stopped = true;
        try srv.stop(&fut);
    }

    // (b) Keep-alive 304 variants: no CL, CL+gzip metadata (both reader and readerDecompressing), and TE: chunked.
    const three_zero_four_cases = [_]struct { raw: []const u8, decompress: bool }{
        .{ .raw = "HTTP/1.1 304 Not Modified\r\nConnection: keep-alive\r\n\r\n", .decompress = false },
        .{ .raw = "HTTP/1.1 304 Not Modified\r\nContent-Length: 1234\r\nContent-Encoding: gzip\r\n\r\n", .decompress = false },
        .{ .raw = "HTTP/1.1 304 Not Modified\r\nContent-Length: 1234\r\nContent-Encoding: gzip\r\n\r\n", .decompress = true },
        .{ .raw = "HTTP/1.1 304 Not Modified\r\nTransfer-Encoding: chunked\r\n\r\n", .decompress = false },
    };
    for (three_zero_four_cases, 0..) |case, idx| {
        const replies = [_]BodilessHttpTestReply{ .{ .raw = case.raw }, .{ .raw = ok_second } };
        var srv: BodilessHttpTestServer = .{ .replies = &replies };
        var fut = try srv.start();
        var stopped = false;
        defer if (!stopped) srv.stop(&fut) catch {};
        const url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/item", .{srv.port()});
        defer alloc.free(url);
        const uri = try std.Uri.parse(url);

        var pool: HttpPool = undefined;
        pool.init(alloc);
        defer _ = pool.deinit();

        {
            var first = try pool.openRequest(.GET, uri, .{ .keep_alive = true });
            defer endPooledRequest(&pool, &first.request);
            try first.request.sendBodiless();
            var res = try first.request.receiveHead(&.{});
            try std.testing.expectEqual(std.http.Status.not_modified, res.head.status);
            if (idx == 1 or idx == 2) {
                var saw_cl = false;
                var it = res.head.iterateHeaders();
                while (it.next()) |h| {
                    if (std.ascii.eqlIgnoreCase(h.name, "Content-Length") and std.mem.eql(u8, h.value, "1234")) saw_cl = true;
                }
                try std.testing.expect(saw_cl);
            }
            var body_buf: [64]u8 = undefined;
            try std.testing.expectEqualStrings("", try testReadResponseBody(&res, &body_buf, case.decompress));
        }
        try std.testing.expectEqual(@as(usize, 1), pool.freeConnectionCount());

        {
            var second = try pool.openRequest(.GET, uri, .{ .keep_alive = true });
            defer endPooledRequest(&pool, &second.request);
            try std.testing.expect(second.reused);
            try second.request.sendBodiless();
            var res2 = try second.request.receiveHead(&.{});
            var body_buf: [64]u8 = undefined;
            try std.testing.expectEqualStrings("second", try testReadResponseBody(&res2, &body_buf, false));
        }

        try std.testing.expect(!srv.timed_out.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 1), srv.accepted.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 2), srv.served.load(.seq_cst));
        stopped = true;
        try srv.stop(&fut);
    }

    // (c) 204 with Connection: close is not reused.
    {
        const replies = [_]BodilessHttpTestReply{
            .{ .raw = "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n", .close_after = true },
            .{ .raw = ok_second },
        };
        var srv: BodilessHttpTestServer = .{ .replies = &replies };
        var fut = try srv.start();
        var stopped = false;
        defer if (!stopped) srv.stop(&fut) catch {};
        const url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/close", .{srv.port()});
        defer alloc.free(url);
        const uri = try std.Uri.parse(url);

        var pool: HttpPool = undefined;
        pool.init(alloc);
        defer _ = pool.deinit();

        {
            var first = try pool.openRequest(.POST, uri, .{ .keep_alive = true });
            defer endPooledRequest(&pool, &first.request);
            try first.request.sendBodiless();
            var res = try first.request.receiveHead(&.{});
            try std.testing.expectEqual(std.http.Status.no_content, res.head.status);
            try std.testing.expect(first.request.connection.?.closing);
            var body_buf: [64]u8 = undefined;
            try std.testing.expectEqualStrings("", try testReadResponseBody(&res, &body_buf, false));
        }
        try std.testing.expectEqual(@as(usize, 0), pool.freeConnectionCount());

        {
            var second = try pool.openRequest(.GET, uri, .{ .keep_alive = true });
            defer endPooledRequest(&pool, &second.request);
            try std.testing.expect(!second.reused);
            try second.request.sendBodiless();
            var res2 = try second.request.receiveHead(&.{});
            var body_buf: [64]u8 = undefined;
            try std.testing.expectEqualStrings("second", try testReadResponseBody(&res2, &body_buf, false));
        }

        try std.testing.expect(!srv.timed_out.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 2), srv.accepted.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 2), srv.served.load(.seq_cst));
        stopped = true;
        try srv.stop(&fut);
    }

    // (d) Skipping response.reader and calling deinit or endPooledRequest on keep-alive 204/304 reuses without hanging.
    const skip_cases = [_]struct { raw: []const u8, use_deinit: bool }{
        .{ .raw = "HTTP/1.1 204 No Content\r\nConnection: keep-alive\r\n\r\n", .use_deinit = true },
        .{ .raw = "HTTP/1.1 204 No Content\r\nConnection: keep-alive\r\n\r\n", .use_deinit = false },
        .{ .raw = "HTTP/1.1 304 Not Modified\r\nContent-Length: 1234\r\n\r\n", .use_deinit = true },
        .{ .raw = "HTTP/1.1 304 Not Modified\r\nContent-Length: 1234\r\n\r\n", .use_deinit = false },
    };
    for (skip_cases) |case| {
        const replies = [_]BodilessHttpTestReply{ .{ .raw = case.raw }, .{ .raw = ok_second } };
        var srv: BodilessHttpTestServer = .{ .replies = &replies };
        var fut = try srv.start();
        var stopped = false;
        defer if (!stopped) srv.stop(&fut) catch {};
        const url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/skip", .{srv.port()});
        defer alloc.free(url);
        const uri = try std.Uri.parse(url);

        var pool: HttpPool = undefined;
        pool.init(alloc);
        defer _ = pool.deinit();

        {
            var first = try pool.openRequest(.GET, uri, .{ .keep_alive = true });
            defer if (case.use_deinit) first.request.deinit() else endPooledRequest(&pool, &first.request);
            try first.request.sendBodiless();
            _ = try first.request.receiveHead(&.{});
        }
        try std.testing.expectEqual(@as(usize, 1), pool.freeConnectionCount());

        {
            var second = try pool.openRequest(.GET, uri, .{ .keep_alive = true });
            defer endPooledRequest(&pool, &second.request);
            try std.testing.expect(second.reused);
            try second.request.sendBodiless();
            var res2 = try second.request.receiveHead(&.{});
            var body_buf: [64]u8 = undefined;
            try std.testing.expectEqualStrings("second", try testReadResponseBody(&res2, &body_buf, false));
        }

        try std.testing.expect(!srv.timed_out.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 1), srv.accepted.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 2), srv.served.load(.seq_cst));
        stopped = true;
        try srv.stop(&fut);
    }
}

test "bodiless 1xx closes connection while 100 continue HEAD and 200 or 205 remain intact" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    if (comptime builtin.target.os.tag != .macos and builtin.target.os.tag != .linux) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const ok_fresh = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nfresh";

    // (e) 102/103 on keep-alive with queued 200 stale closes connection (for GET and HEAD, reader and deinit).
    const info_cases = [_]struct {
        raw: []const u8,
        status: std.http.Status,
        method: std.http.Method,
        read_body: bool,
        use_deinit: bool,
    }{
        .{ .raw = "HTTP/1.1 102 Processing\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nstale", .status = .processing, .method = .GET, .read_body = true, .use_deinit = false },
        .{ .raw = "HTTP/1.1 103 Early Hints\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nstale", .status = .early_hints, .method = .GET, .read_body = true, .use_deinit = true },
        .{ .raw = "HTTP/1.1 103 Early Hints\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nstale", .status = .early_hints, .method = .GET, .read_body = false, .use_deinit = false },
        .{ .raw = "HTTP/1.1 102 Processing\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nstale", .status = .processing, .method = .HEAD, .read_body = false, .use_deinit = false },
    };
    for (info_cases) |case| {
        const replies = [_]BodilessHttpTestReply{ .{ .raw = case.raw }, .{ .raw = ok_fresh } };
        var srv: BodilessHttpTestServer = .{ .replies = &replies };
        var fut = try srv.start();
        var stopped = false;
        defer if (!stopped) srv.stop(&fut) catch {};
        const url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/info", .{srv.port()});
        defer alloc.free(url);
        const uri = try std.Uri.parse(url);

        var pool: HttpPool = undefined;
        pool.init(alloc);
        defer _ = pool.deinit();

        {
            var first = try pool.openRequest(case.method, uri, .{ .keep_alive = true });
            defer if (case.use_deinit) first.request.deinit() else endPooledRequest(&pool, &first.request);
            try first.request.sendBodiless();
            var res = try first.request.receiveHead(&.{});
            try std.testing.expectEqual(case.status, res.head.status);
            try std.testing.expect(first.request.connection.?.closing);
            var body_buf: [64]u8 = undefined;
            if (case.read_body) {
                try std.testing.expectEqualStrings("", try testReadResponseBody(&res, &body_buf, false));
            }
        }
        try std.testing.expectEqual(@as(usize, 0), pool.freeConnectionCount());

        {
            var second = try pool.openRequest(.GET, uri, .{ .keep_alive = true });
            defer endPooledRequest(&pool, &second.request);
            try std.testing.expect(!second.reused);
            try second.request.sendBodiless();
            var res2 = try second.request.receiveHead(&.{});
            try std.testing.expectEqual(std.http.Status.ok, res2.head.status);
            var body_buf: [64]u8 = undefined;
            try std.testing.expectEqualStrings("fresh", try testReadResponseBody(&res2, &body_buf, false));
        }

        try std.testing.expect(!srv.timed_out.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 2), srv.accepted.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 2), srv.served.load(.seq_cst));
        stopped = true;
        try srv.stop(&fut);
    }

    // (f) 100 Continue followed by 200 OK is skipped cleanly with default handle_continue = true.
    {
        const replies = [_]BodilessHttpTestReply{
            .{ .raw = "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok" },
            .{ .raw = ok_fresh },
        };
        var srv: BodilessHttpTestServer = .{ .replies = &replies };
        var fut = try srv.start();
        var stopped = false;
        defer if (!stopped) srv.stop(&fut) catch {};
        const url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/continue", .{srv.port()});
        defer alloc.free(url);
        const uri = try std.Uri.parse(url);

        var pool: HttpPool = undefined;
        pool.init(alloc);
        defer _ = pool.deinit();

        {
            var first = try pool.openRequest(.POST, uri, .{ .keep_alive = true });
            defer endPooledRequest(&pool, &first.request);
            try first.request.sendBodiless();
            var res = try first.request.receiveHead(&.{});
            try std.testing.expectEqual(std.http.Status.ok, res.head.status);
            var body_buf: [64]u8 = undefined;
            try std.testing.expectEqualStrings("ok", try testReadResponseBody(&res, &body_buf, false));
        }

        {
            var second = try pool.openRequest(.GET, uri, .{ .keep_alive = true });
            defer endPooledRequest(&pool, &second.request);
            try std.testing.expect(second.reused);
            try second.request.sendBodiless();
            var res2 = try second.request.receiveHead(&.{});
            var body_buf: [64]u8 = undefined;
            try std.testing.expectEqualStrings("fresh", try testReadResponseBody(&res2, &body_buf, false));
        }

        try std.testing.expect(!srv.timed_out.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 1), srv.accepted.load(.seq_cst));
        stopped = true;
        try srv.stop(&fut);
    }

    // (g) HEAD preserves Content-Length and Content-Encoding on 200 and 304; 205 and 200 chunked/CL:0 still parse.
    {
        const replies = [_]BodilessHttpTestReply{
            .{ .raw = "HTTP/1.1 200 OK\r\nContent-Length: 42\r\nContent-Encoding: gzip\r\n\r\n" },
            .{ .raw = "HTTP/1.1 304 Not Modified\r\nContent-Length: 42\r\nContent-Encoding: gzip\r\n\r\n" },
            .{ .raw = "HTTP/1.1 205 Reset Content\r\nContent-Length: 0\r\n\r\n" },
            .{ .raw = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n" },
        };
        var srv: BodilessHttpTestServer = .{ .replies = &replies };
        var fut = try srv.start();
        var stopped = false;
        defer if (!stopped) srv.stop(&fut) catch {};
        const url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/meta", .{srv.port()});
        defer alloc.free(url);
        const uri = try std.Uri.parse(url);

        var pool: HttpPool = undefined;
        pool.init(alloc);
        defer _ = pool.deinit();
        var body_buf: [64]u8 = undefined;

        for ([_]std.http.Status{ .ok, .not_modified }, 0..) |expected_status, idx| {
            var opened = try pool.openRequest(.HEAD, uri, .{ .keep_alive = true });
            defer endPooledRequest(&pool, &opened.request);
            try std.testing.expectEqual(idx > 0, opened.reused);
            try opened.request.sendBodiless();
            var res = try opened.request.receiveHead(&.{});
            try std.testing.expectEqual(expected_status, res.head.status);
            try std.testing.expectEqual(@as(?u64, 42), res.head.content_length);
            try std.testing.expectEqual(std.http.ContentEncoding.gzip, res.head.content_encoding);
            try std.testing.expectEqual(@as(?u64, 42), opened.request.response_content_length);
            try std.testing.expectEqualStrings("", try testReadResponseBody(&res, &body_buf, false));
        }

        {
            var r205 = try pool.openRequest(.POST, uri, .{ .keep_alive = true });
            defer endPooledRequest(&pool, &r205.request);
            try std.testing.expect(r205.reused);
            try r205.request.sendBodiless();
            var res205 = try r205.request.receiveHead(&.{});
            try std.testing.expectEqual(std.http.Status.reset_content, res205.head.status);
            try std.testing.expectEqualStrings("", try testReadResponseBody(&res205, &body_buf, false));
        }

        {
            var r200 = try pool.openRequest(.GET, uri, .{ .keep_alive = true });
            defer endPooledRequest(&pool, &r200.request);
            try std.testing.expect(r200.reused);
            try r200.request.sendBodiless();
            var res200 = try r200.request.receiveHead(&.{});
            try std.testing.expectEqual(std.http.Status.ok, res200.head.status);
            try std.testing.expectEqualStrings("hello", try testReadResponseBody(&res200, &body_buf, false));
        }

        try std.testing.expect(!srv.timed_out.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 1), srv.accepted.load(.seq_cst));
        stopped = true;
        try srv.stop(&fut);
    }
}

test "fuzz bodiless and framed http responses keep connection framing invariants" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    if (comptime builtin.target.os.tag != .macos and builtin.target.os.tag != .linux) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x2040_3040_0103);
    const rng = prng.random();

    const step_count = 200;
    const Step = struct {
        status: std.http.Status,
        read_body: bool,
        decompress: bool,
        use_deinit: bool,
        expect_len: usize,
        expect_reuse_next: bool,
        raw: []u8,
        close_after: bool,
    };
    const statuses = [_]std.http.Status{ .processing, .early_hints, .ok, .no_content, .reset_content, .not_modified };
    const status_lines = [_][]const u8{
        "102 Processing",
        "103 Early Hints",
        "200 OK",
        "204 No Content",
        "205 Reset Content",
        "304 Not Modified",
    };

    var steps: [step_count + 1]Step = undefined;
    var replies: [step_count + 1]BodilessHttpTestReply = undefined;
    var built: usize = 0;
    defer for (steps[0..built]) |s| alloc.free(s.raw);

    var buf: [512]u8 = undefined;
    const body99: [99]u8 = @splat('x');
    for (0..step_count) |i| {
        const s_idx = rng.uintLessThan(usize, statuses.len);
        const status = statuses[s_idx];
        const bodiless = status.class() == .informational or status == .no_content or status == .not_modified;
        const cl_kind = rng.uintLessThan(u8, 3); // 0=none, 1=0, 2=99
        const chunked = rng.boolean();
        const gzip = bodiless and rng.boolean();
        const conn_kind = rng.uintLessThan(u8, 3); // 0=keep-alive, 1=close, 2=omitted
        const read_body = rng.boolean();
        const decompress = read_body and gzip and rng.boolean();
        const use_deinit = rng.boolean();
        const queue_stale = status.class() == .informational and conn_kind != 1 and rng.boolean();

        // For 200/205 with chunked, send a real zero-length chunk terminator and omit CL.
        const send_cl = if (!bodiless and chunked) @as(u8, 0) else cl_kind;
        const unbounded_framed = !bodiless and !chunked and send_cl == 0;
        const close_after = conn_kind == 1 or unbounded_framed;

        var w: std.Io.Writer = .fixed(&buf);
        try w.print("HTTP/1.1 {s}\r\n", .{status_lines[s_idx]});
        if (send_cl == 1) try w.writeAll("Content-Length: 0\r\n");
        if (send_cl == 2) try w.writeAll("Content-Length: 99\r\n");
        if (chunked) try w.writeAll("Transfer-Encoding: chunked\r\n");
        if (gzip) try w.writeAll("Content-Encoding: gzip\r\n");
        if (conn_kind == 0) try w.writeAll("Connection: keep-alive\r\n");
        if (conn_kind == 1) try w.writeAll("Connection: close\r\n");
        try w.writeAll("\r\n");
        var expect_len: usize = 0;
        if (!bodiless) {
            if (chunked) {
                try w.writeAll("0\r\n\r\n");
            } else if (send_cl == 2) {
                try w.writeAll(&body99);
                expect_len = 99;
            }
        } else if (queue_stale) {
            try w.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nstale");
        }
        const raw = try alloc.dupe(u8, w.buffered());
        const expect_reuse_next = (status.class() != .informational) and !close_after;
        steps[i] = .{
            .status = status,
            .read_body = read_body,
            .decompress = decompress,
            .use_deinit = use_deinit,
            .expect_len = expect_len,
            .expect_reuse_next = expect_reuse_next,
            .raw = raw,
            .close_after = close_after,
        };
        replies[i] = .{ .raw = raw, .close_after = close_after };
        built += 1;
    }
    const tail_raw = try alloc.dupe(u8, "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\ndone");
    steps[step_count] = .{
        .status = .ok,
        .read_body = true,
        .decompress = false,
        .use_deinit = false,
        .expect_len = 4,
        .expect_reuse_next = true,
        .raw = tail_raw,
        .close_after = false,
    };
    replies[step_count] = .{ .raw = tail_raw, .close_after = false };
    built += 1;

    var srv: BodilessHttpTestServer = .{ .replies = &replies };
    var fut = try srv.start();
    var stopped = false;
    defer if (!stopped) srv.stop(&fut) catch {};
    const url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/fuzz", .{srv.port()});
    defer alloc.free(url);
    const uri = try std.Uri.parse(url);

    var pool: HttpPool = undefined;
    pool.init(alloc);
    defer _ = pool.deinit();

    var body_buf: [256]u8 = undefined;
    var expect_reused = false;
    var expected_accepted: usize = 0;
    for (steps, 0..) |step, i| {
        {
            var opened = try pool.openRequest(.GET, uri, .{ .keep_alive = true });
            defer if (step.use_deinit) opened.request.deinit() else endPooledRequest(&pool, &opened.request);
            if (expect_reused != opened.reused) {
                std.debug.print("fuzz step {d}: expected reused={} got={}\n", .{ i, expect_reused, opened.reused });
                return error.TestUnexpectedResult;
            }
            if (!opened.reused) expected_accepted += 1;
            try opened.request.sendBodiless();
            var res = try opened.request.receiveHead(&.{});
            try std.testing.expectEqual(step.status, res.head.status);
            if (step.status.class() == .informational) {
                try std.testing.expect(opened.request.connection.?.closing);
            }
            if (step.read_body) {
                const got = try testReadResponseBody(&res, &body_buf, step.decompress);
                try std.testing.expectEqual(step.expect_len, got.len);
                if (i == step_count) try std.testing.expectEqualStrings("done", got);
            }
        }
        try std.testing.expectEqual(@as(usize, if (step.expect_reuse_next) 1 else 0), pool.freeConnectionCount());
        expect_reused = step.expect_reuse_next;
    }

    try std.testing.expect(!srv.timed_out.load(.seq_cst));
    try std.testing.expectEqual(expected_accepted, srv.accepted.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, step_count + 1), srv.served.load(.seq_cst));
    stopped = true;
    try srv.stop(&fut);
}
