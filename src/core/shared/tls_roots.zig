//! SSL_CERT_FILE adds to the system roots, or stands in for an unavailable
//! system store. Without it, Termux uses its own CA file only if the system
//! store is unavailable or empty.
//! Every client that verifies a server takes its roots from here, so model
//! requests, MCP, web_fetch, sign-in, and upgrades follow one rule.
const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("io.zig");
const termux = @import("termux.zig");

const Bundle = std.crypto.Certificate.Bundle;
const base64_decode = @import("base64_decode.zig");
const cert_der_check = @import("cert_der_check.zig");

/// Names a PEM file of extra trusted certificates.
pub const cert_file_env = "SSL_CERT_FILE";

pub const LoadError = Bundle.RescanError || error{ CertificateBundleLoadFailure, SslCertFileUnusable };

/// What `prepareClient` returns, matching std's own TLS preamble errors.
pub const PrepareError = error{ Canceled, CertificateBundleLoadFailure, SslCertFileUnusable };

/// The words every surface shows for `error.SslCertFileUnusable`.
pub const unusable_file_text = "SSL_CERT_FILE is set but could not be read or has no certificate";

/// The words every surface shows for `error.CertificateBundleLoadFailure`.
pub const load_failed_text = "couldn't load trusted certificates";

/// The system-store scan that `load` runs. `Bundle.rescan` in production.
pub const Scan = *const fn (*Bundle, std.mem.Allocator, std.Io, std.Io.Timestamp) Bundle.RescanError!void;

const cache_ttl_ms: i64 = 6 * std.time.ms_per_hour;
/// Process-long allocator for the cached immutable root bundle so clients
/// backed by `std.testing.allocator` or `secret.Wiping` keep independent
/// ownership, while single-threaded and WASM targets avoid `smp_allocator`.
const cache_allocator: std.mem.Allocator = if (builtin.single_threaded or builtin.target.cpu.arch.isWasm())
    std.heap.page_allocator
else
    std.heap.smp_allocator;

const CertFileStat = struct {
    inode: std.Io.File.INode,
    mtime_ns: i96,
    size: u64,

    fn eql(a: CertFileStat, b: CertFileStat) bool {
        return a.inode == b.inode and a.mtime_ns == b.mtime_ns and a.size == b.size;
    }
};

const CachedRoots = struct {
    is_termux: bool,
    cert_file_path: ?[]u8,
    cert_file_stat: ?CertFileStat,
    loaded_at_ms: i64,
    bundle: Bundle,

    fn matches(self: *const CachedRoots, is_termux: bool, cert_file_path: ?[]const u8, cert_file_stat: ?CertFileStat) bool {
        if (self.is_termux != is_termux) return false;
        const cached_path = self.cert_file_path orelse return cert_file_path == null;
        const live_path = cert_file_path orelse return false;
        if (!std.mem.eql(u8, cached_path, live_path)) return false;
        const cached_stat = self.cert_file_stat orelse return false;
        const live_stat = cert_file_stat orelse return false;
        return cached_stat.eql(live_stat);
    }

    fn deinit(self: *CachedRoots, alloc: std.mem.Allocator) void {
        self.bundle.deinit(alloc);
        if (self.cert_file_path) |path| alloc.free(path);
        self.* = undefined;
    }
};

/// Guards `cached`. Never held across filesystem scans or `client.ca_bundle_lock`.
var cache_mutex: std.Io.Mutex = .init;
var cached: ?CachedRoots = null;

/// Fills `bundle`, which the caller owns and frees, with the roots for one
/// connection.
pub fn load(gpa: std.mem.Allocator, io: std.Io, now: std.Io.Timestamp, bundle: *Bundle) LoadError!void {
    _ = try loadWith(gpa, io, now, bundle, termux.active(), io_mod.getenv(cert_file_env), Bundle.rescan);
}

/// Returns whether the system roots (or Termux's full CA bundle) loaded; false
/// when `SSL_CERT_FILE` stood in alone after a failed system scan.
fn loadWith(
    gpa: std.mem.Allocator,
    io: std.Io,
    now: std.Io.Timestamp,
    bundle: *Bundle,
    is_termux: bool,
    cert_file: ?[]const u8,
    scan: Scan,
) LoadError!bool {
    if (is_termux) {
        return loadOnTermux(gpa, io, now, bundle, cert_file, scan, termux.prefix ++ "/etc/tls/cert.pem");
    }
    return loadFromStatus(gpa, io, now, bundle, cert_file, scan);
}

fn loadOnTermux(
    gpa: std.mem.Allocator,
    io: std.Io,
    now: std.Io.Timestamp,
    bundle: *Bundle,
    cert_file: ?[]const u8,
    scan: Scan,
    fallback: []const u8,
) LoadError!bool {
    if (nonEmpty(cert_file) != null) return loadFromStatus(gpa, io, now, bundle, cert_file, scan);
    if (scan(bundle, gpa, io, now)) {
        if (bundle.map.count() != 0) return true;
    } else |err| switch (err) {
        error.FileNotFound, error.AccessDenied, error.PermissionDenied => {},
        else => return err,
    }

    // Neither a partial system scan nor a malformed file may contribute roots.
    var roots: Bundle = .empty;
    defer roots.deinit(gpa);
    addFile(gpa, io, now, &roots, fallback) catch |err| return switch (err) {
        error.SslCertFileUnusable => error.CertificateBundleLoadFailure,
        else => err,
    };
    if (roots.map.count() == 0) return error.CertificateBundleLoadFailure;
    std.mem.swap(Bundle, bundle, &roots);
    return true;
}

/// `load` with its environment value and system scan passed in, so tests can
/// pick each case.
pub fn loadFrom(
    gpa: std.mem.Allocator,
    io: std.Io,
    now: std.Io.Timestamp,
    bundle: *Bundle,
    cert_file: ?[]const u8,
    scan: Scan,
) LoadError!void {
    _ = try loadFromStatus(gpa, io, now, bundle, cert_file, scan);
}

fn loadFromStatus(
    gpa: std.mem.Allocator,
    io: std.Io,
    now: std.Io.Timestamp,
    bundle: *Bundle,
    cert_file: ?[]const u8,
    scan: Scan,
) LoadError!bool {
    const path = nonEmpty(cert_file) orelse {
        try scan(bundle, gpa, io, now);
        return true;
    };
    // Read the file once, before the system store, so an unusable file fails
    // closed even when the system store loads.
    var file_roots: Bundle = .empty;
    defer file_roots.deinit(gpa);
    try addFile(gpa, io, now, &file_roots, path);
    if (file_roots.bytes.items.len == 0) return error.SslCertFileUnusable;
    scan(bundle, gpa, io, now) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => {
            // The system store did not load, so the file's roots stand alone
            // for this call without poisoning the process-wide cache.
            bundle.deinit(gpa);
            bundle.* = .empty;
            std.mem.swap(Bundle, bundle, &file_roots);
            return false;
        },
    };
    try addRoots(gpa, bundle, &file_roots, now.toSeconds());
    return true;
}

/// Adds the certificates `from` holds to `into` without reading their file
/// again. As in `Bundle.addCertsFromFile`, one whose subject `into` already
/// has, or that has expired, is left out.
fn addRoots(gpa: std.mem.Allocator, into: *Bundle, from: *const Bundle, now_sec: i64) LoadError!void {
    var starts = from.map.valueIterator();
    while (starts.next()) |start| {
        const cert = std.crypto.Certificate.der.Element.parse(from.bytes.items, start.*) catch
            return error.SslCertFileUnusable;
        if (cert.slice.end > from.bytes.items.len) return error.SslCertFileUnusable;
        const decoded_start = std.math.cast(u32, into.bytes.items.len) orelse return error.SslCertFileUnusable;
        try into.bytes.appendSlice(gpa, from.bytes.items[start.*..cert.slice.end]);
        // Defense in depth: addPemCertificates checks each certificate first, and
        // std's parser panics on a short copy, so this copy is checked too.
        if (!cert_der_check.certificateFits(into.bytes.items[decoded_start..])) {
            into.bytes.items.len = decoded_start;
            return error.SslCertFileUnusable;
        }
        into.parseCert(gpa, decoded_start, now_sec) catch |err| return fileError(err);
    }
}

/// Gives `client` its roots before a request to `uri`. std loads the system
/// store by itself on a TLS request when none is loaded, so every client that
/// may reach a TLS server calls this first. A plain-HTTP URI needs no roots.
/// Parsed bundles are cached process-wide and cloned into `client.allocator` so
/// `client.deinit()` keeps standard ownership; errors are never cached.
pub fn prepareClient(client: *std.http.Client, uri: std.Uri) PrepareError!void {
    if (std.http.Client.Protocol.fromUri(uri) != .tls) return;
    return prepareClientWith(
        client,
        termux.active(),
        io_mod.getenv(cert_file_env),
        Bundle.rescan,
        io_mod.awakeMilliTimestamp(),
    );
}

fn prepareClientWith(
    client: *std.http.Client,
    is_termux: bool,
    cert_file: ?[]const u8,
    scan: Scan,
    now_awake_ms: i64,
) PrepareError!void {
    const io = client.io;
    {
        try client.ca_bundle_lock.lockShared(io);
        defer client.ca_bundle_lock.unlockShared(io);
        if (client.now != null) return;
    }
    const cert_file_path = nonEmpty(cert_file);
    const cert_file_stat = if (cert_file_path) |path| try statCertFile(io, path) else null;
    const cacheable = cert_file_path == null or cert_file_stat != null;

    var bundle: Bundle = .empty;
    defer bundle.deinit(client.allocator);
    const now = std.Io.Clock.real.now(io);
    var hit = false;
    if (cacheable) {
        cache_mutex.lockUncancelable(io);
        defer cache_mutex.unlock(io);
        if (cached) |*entry| {
            const age_ms: i128 = @as(i128, now_awake_ms) - entry.loaded_at_ms;
            if (entry.matches(is_termux, cert_file_path, cert_file_stat) and age_ms >= 0 and age_ms <= cache_ttl_ms) {
                bundle = cloneBundle(client.allocator, &entry.bundle) catch return error.CertificateBundleLoadFailure;
                hit = true;
            }
        }
    }
    if (!hit) {
        const system_roots_loaded = loadWith(client.allocator, io, now, &bundle, is_termux, cert_file, scan) catch |err| return switch (err) {
            error.Canceled => error.Canceled,
            error.SslCertFileUnusable => error.SslCertFileUnusable,
            else => error.CertificateBundleLoadFailure,
        };
        if (cacheable and system_roots_loaded) {
            const unchanged = if (cert_file_path) |path| blk: {
                const after_stat = try statCertFile(io, path);
                break :blk cert_file_stat != null and after_stat != null and cert_file_stat.?.eql(after_stat.?);
            } else true;
            if (unchanged) {
                storeCached(io, is_termux, cert_file_path, cert_file_stat, now_awake_ms, &bundle);
            }
        }
    }
    try client.ca_bundle_lock.lock(io);
    defer client.ca_bundle_lock.unlock(io);
    if (client.now != null) return; // a concurrent request loaded it first
    client.now = now;
    std.mem.swap(Bundle, &client.ca_bundle, &bundle);
}

fn statCertFile(io: std.Io, path: []const u8) error{Canceled}!?CertFileStat {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        // Missing or unreadable files skip the cache so `load` fails closed.
        else => return null,
    };
    if (stat.kind != .file) return null;
    return .{ .inode = stat.inode, .mtime_ns = stat.mtime.nanoseconds, .size = stat.size };
}

fn cloneBundle(alloc: std.mem.Allocator, src: *const Bundle) std.mem.Allocator.Error!Bundle {
    var out: Bundle = .empty;
    errdefer out.deinit(alloc);
    try out.bytes.appendSlice(alloc, src.bytes.items);
    const count = src.map.count();
    if (count > 0) {
        try out.map.ensureTotalCapacityContext(alloc, count, .{ .cb = &out });
        var it = src.map.iterator();
        while (it.next()) |entry| {
            out.map.putAssumeCapacityNoClobberContext(entry.key_ptr.*, entry.value_ptr.*, .{ .cb = &out });
        }
    }
    return out;
}

fn storeCached(
    io: std.Io,
    is_termux: bool,
    cert_file_path: ?[]const u8,
    cert_file_stat: ?CertFileStat,
    loaded_at_ms: i64,
    bundle: *const Bundle,
) void {
    // Callers already own the loaded bundle; skipping cache updates on OOM only
    // causes a subsequent caller to rescan.
    var cloned = cloneBundle(cache_allocator, bundle) catch return;
    const owned_path: ?[]u8 = if (cert_file_path) |path|
        cache_allocator.dupe(u8, path) catch {
            cloned.deinit(cache_allocator);
            return;
        }
    else
        null;
    const next: CachedRoots = .{
        .is_termux = is_termux,
        .cert_file_path = owned_path,
        .cert_file_stat = cert_file_stat,
        .loaded_at_ms = loaded_at_ms,
        .bundle = cloned,
    };
    var previous: ?CachedRoots = null;
    {
        cache_mutex.lockUncancelable(io);
        defer cache_mutex.unlock(io);
        previous = cached;
        cached = next;
    }
    if (previous) |*old| old.deinit(cache_allocator);
}

/// Test-only: drops any cached process-wide root bundle.
pub fn resetCacheForTest() void {
    if (comptime !builtin.is_test) @compileError("resetCacheForTest is test-only");
    const io = io_mod.getIo();
    var previous: ?CachedRoots = null;
    {
        cache_mutex.lockUncancelable(io);
        defer cache_mutex.unlock(io);
        previous = cached;
        cached = null;
    }
    if (previous) |*old| old.deinit(cache_allocator);
}

/// `prepareClient` as a function pointer, for a host that gives the MCP
/// engine its hook without importing core.
pub fn prepareAnyClient(client: *std.http.Client, uri: std.Uri) anyerror!void {
    return prepareClient(client, uri);
}

fn addFile(gpa: std.mem.Allocator, io: std.Io, now: std.Io.Timestamp, bundle: *Bundle, path: []const u8) LoadError!void {
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| return fileError(err);
    defer file.close(io);
    var file_reader = file.reader(io, &.{});
    addPemCertificates(gpa, bundle, &file_reader, now.toSeconds()) catch |err| return fileError(err);
}

/// std's `Bundle.addCertsFromFile`, read once the same way. Std's parser can
/// panic on a short certificate, so each certificate is checked first, and
/// one that does not fit refuses the whole file.
fn addPemCertificates(gpa: std.mem.Allocator, bundle: *Bundle, file_reader: *std.Io.File.Reader, now_sec: i64) !void {
    const size = try file_reader.getSize();

    // The base64 text is read into the spare capacity, after room for the
    // decoded bytes, as std does. The read stops at `size`: the capacity can be
    // larger, and a file that grew after `getSize` would otherwise give more
    // text than the room reserved for its decoded bytes.
    const size_u32 = std.math.cast(u32, size) orelse
        return error.CertificateAuthorityBundleTooBig;
    const decoded_size_upper_bound: u64 = base64_decode.calcSizeUpperBoundIgnoringWs(size_u32);
    const needed_capacity = std.math.cast(u32, decoded_size_upper_bound + size) orelse
        return error.CertificateAuthorityBundleTooBig;
    try bundle.bytes.ensureUnusedCapacity(gpa, needed_capacity);
    const end_reserved: u32 = @intCast(bundle.bytes.items.len + decoded_size_upper_bound);
    const buffer = bundle.bytes.allocatedSlice()[end_reserved..][0..@intCast(size)];
    const end_index = file_reader.interface.readSliceShort(buffer) catch |err| switch (err) {
        error.ReadFailed => return file_reader.err.?,
    };
    const encoded_bytes = buffer[0..end_index];

    const begin_marker = "-----BEGIN CERTIFICATE-----";
    const end_marker = "-----END CERTIFICATE-----";

    var start_index: usize = 0;
    while (std.mem.findPos(u8, encoded_bytes, start_index, begin_marker)) |begin_marker_start| {
        const cert_start = begin_marker_start + begin_marker.len;
        const cert_end = std.mem.findPos(u8, encoded_bytes, cert_start, end_marker) orelse
            return error.MissingEndCertificateMarker;
        start_index = cert_end + end_marker.len;
        const encoded_cert = std.mem.trim(u8, encoded_bytes[cert_start..cert_end], " \t\r\n");
        const decoded_start: u32 = @intCast(bundle.bytes.items.len);
        const dest_buf = bundle.bytes.allocatedSlice()[decoded_start..];
        bundle.bytes.items.len += try base64_decode.decodeIgnoringWs(dest_buf, encoded_cert);
        if (!cert_der_check.certificateFits(bundle.bytes.items[decoded_start..])) return error.SslCertFileUnusable;
        try bundle.parseCert(gpa, decoded_start, now_sec);
    }
}

/// A cancel and a lack of memory stay what they are, so a cancelled request
/// is not taken for a bad file. Any other failure means SSL_CERT_FILE cannot
/// give fx its roots.
fn fileError(err: anyerror) LoadError {
    return switch (err) {
        error.Canceled => error.Canceled,
        error.OutOfMemory => error.OutOfMemory,
        else => error.SslCertFileUnusable,
    };
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

const test_ca_pem =
    \\-----BEGIN CERTIFICATE-----
    \\MIIBmjCCAUGgAwIBAgIUKkG0GxvngvVvda2TSJMJ6MYpsvswCgYIKoZIzj0EAwIw
    \\GjEYMBYGA1UEAwwPZnggdW5pdCB0ZXN0IENBMCAXDTI2MTEyODIzMjExM1oYDzIx
    \\MjYxMTA0MjMyMTEzWjAaMRgwFgYDVQQDDA9meCB1bml0IHRlc3QgQ0EwWTATBgcq
    \\hkjOPQIBBggqhkjOPQMBBwNCAARZZx/cXDSxUILs/br6W1Wvrx3IbCtNb8qy3eIC
    \\Hv7L2Jgav2dX+C6Vt70L9KWFLvFeJN1UezUExktV6OFb7cruo2MwYTAdBgNVHQ4E
    \\FgQUrGm2MnbtPqb1Jys6bhAKWW0j8t4wHwYDVR0jBBgwFoAUrGm2MnbtPqb1Jys6
    \\bhAKWW0j8t4wDwYDVR0TAQH/BAUwAwEB/zAOBgNVHQ8BAf8EBAMCAQYwCgYIKoZI
    \\zj0EAwIDRwAwRAIgaK9x8JN+LF+/b1zV30Xn5mS7wjd639ezPWhUETbtfp4CIANt
    \\Mb0GhjYJ6qWS5jSZaIUmEkcM2w3ktNZiv6IReQa0
    \\-----END CERTIFICATE-----
    \\
;

fn emptyScan(_: *Bundle, _: std.mem.Allocator, _: std.Io, _: std.Io.Timestamp) Bundle.RescanError!void {}

/// A blocked keychain or unreadable store: the system store cannot load.
fn failingScan(_: *Bundle, _: std.mem.Allocator, _: std.Io, _: std.Io.Timestamp) Bundle.RescanError!void {
    return error.AccessDenied;
}

fn outOfMemoryScan(_: *Bundle, _: std.mem.Allocator, _: std.Io, _: std.Io.Timestamp) Bundle.RescanError!void {
    return error.OutOfMemory;
}

fn writeTestFile(tmp: *std.testing.TmpDir, name: []const u8, data: []const u8) ![]u8 {
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = data });
    return io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, name);
}

const test_ca2_pem =
    \\-----BEGIN CERTIFICATE-----
    \\MIIBfjCCASSgAwIBAgIUBiPOImzUziFKw3ill+78I6nSlvswCgYIKoZIzj0EAwIw
    \\HDEaMBgGA1UEAwwRZnggdW5pdCB0ZXN0IENBIDIwIBcNMjYxMTMwMDUzMDI1WhgP
    \\MjEyNjExMDYwNTMwMjVaMBwxGjAYBgNVBAMMEWZ4IHVuaXQgdGVzdCBDQSAyMFkw
    \\EwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE/WxydEpgPazjPpzdyTJMQpMnKovrXsns
    \\8fQ7GZZ8eiQ9LMZKIyA2v9bmRd3/xfCfTE3J8x4wFxRQuZKibMLlVKNCMEAwHQYD
    \\VR0OBBYEFOnta5X7cWXkGHYmfQjX9va9XyhTMA8GA1UdEwEB/wQFMAMBAf8wDgYD
    \\VR0PAQH/BAQDAgEGMAoGCCqGSM49BAMCA0gAMEUCIAFICFn1dpGN9jqzJq8jzOLM
    \\9n3SRCd7oSEvb4/KFO3MAiEA5y9a3B8/Blgx0NNyPAJN/Mze7clc08rEVfPm6BMU
    \\SeM=
    \\-----END CERTIFICATE-----
    \\
;

/// A system store that loads and holds the certificate in the file at `path`.
const OneRootScan = struct {
    var path: []const u8 = "";

    fn scan(bundle: *Bundle, gpa: std.mem.Allocator, io: std.Io, now: std.Io.Timestamp) Bundle.RescanError!void {
        bundle.bytes.clearRetainingCapacity();
        bundle.map.clearRetainingCapacity();
        try bundle.addCertsFromFilePathAbsolute(gpa, io, now, path);
    }
};

/// A system scan that replaces `ca.pem` in `dir` with text that holds no
/// certificate, so a second read of SSL_CERT_FILE would find none. With
/// `fails` set, the system store cannot load.
const RewritingScan = struct {
    var dir: std.Io.Dir = undefined;
    var fails = false;
    var rewrote = false;

    fn scan(_: *Bundle, _: std.mem.Allocator, io: std.Io, _: std.Io.Timestamp) Bundle.RescanError!void {
        // A failed write leaves `rewrote` unset, which the test checks.
        dir.writeFile(io, .{ .sub_path = "ca.pem", .data = "not a certificate\n" }) catch return;
        rewrote = true;
        if (fails) return error.AccessDenied;
    }
};

const fifo_c = struct {
    extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
};

/// A FIFO named `name` in `tmp`, which no one writes to: opening it to read
/// waits until the open is cancelled. The caller frees the path.
fn makeFifo(tmp: *std.testing.TmpDir, name: []const u8) ![:0]u8 {
    const gpa = std.testing.allocator;
    const dir = try io_mod.dirRealpathAlloc(gpa, tmp.dir, ".");
    defer gpa.free(dir);
    const path = try std.Io.Dir.path.joinZ(gpa, &.{ dir, name });
    errdefer gpa.free(path);
    if (fifo_c.mkfifo(path.ptr, 0o600) != 0) return error.TestFifoNotMade;
    return path;
}

fn missingScan(_: *Bundle, _: std.mem.Allocator, _: std.Io, _: std.Io.Timestamp) Bundle.RescanError!void {
    return error.FileNotFound;
}

test "Termux loads its CA file when the system store is empty" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try writeTestFile(&tmp, "cert.pem", test_ca_pem);
    defer gpa.free(path);
    var bundle: Bundle = .empty;
    defer bundle.deinit(gpa);
    try std.testing.expect(try loadOnTermux(gpa, std.testing.io, .zero, &bundle, "", emptyScan, path));
    try std.testing.expectEqual(1, bundle.map.count());
}

test "Termux loads its CA file when the system store is missing or inaccessible" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try writeTestFile(&tmp, "cert.pem", test_ca_pem);
    defer gpa.free(path);
    for ([_]Scan{ missingScan, failingScan }) |scan| {
        var bundle: Bundle = .empty;
        defer bundle.deinit(gpa);
        try std.testing.expect(try loadOnTermux(gpa, std.testing.io, .zero, &bundle, null, scan, path));
        try std.testing.expectEqual(1, bundle.map.count());
    }
}

test "Termux keeps a nonempty system store and honors SSL_CERT_FILE before fallback" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try writeTestFile(&tmp, "cert.pem", test_ca_pem);
    defer gpa.free(path);
    const system_path = try writeTestFile(&tmp, "system.pem", test_ca2_pem);
    defer gpa.free(system_path);
    OneRootScan.path = system_path;
    var bundle: Bundle = .empty;
    defer bundle.deinit(gpa);
    const missing = "/nonexistent/fx-ca.pem";
    try std.testing.expect(try loadOnTermux(gpa, std.testing.io, .zero, &bundle, null, OneRootScan.scan, missing));
    try std.testing.expectEqual(1, bundle.map.count());
    try std.testing.expect(try loadOnTermux(gpa, std.testing.io, .zero, &bundle, path, OneRootScan.scan, missing));
    try std.testing.expectEqual(2, bundle.map.count());
    try std.testing.expectError(error.SslCertFileUnusable, loadOnTermux(gpa, std.testing.io, .zero, &bundle, missing, emptyScan, path));
}

test "Termux rejects an unusable fallback without blaming SSL_CERT_FILE" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "", test_ca_pem ++ one_byte_block_pem }) |pem| {
        const path = try writeTestFile(&tmp, "cert.pem", pem);
        defer gpa.free(path);
        var bundle: Bundle = .empty;
        defer bundle.deinit(gpa);
        try std.testing.expectError(error.CertificateBundleLoadFailure, loadOnTermux(gpa, std.testing.io, .zero, &bundle, null, emptyScan, path));
        try std.testing.expectEqual(0, bundle.map.count());
    }
}

fn canceledScan(_: *Bundle, _: std.mem.Allocator, _: std.Io, _: std.Io.Timestamp) Bundle.RescanError!void {
    return error.Canceled;
}

test "Termux keeps cancellation and allocation errors and reports a missing fallback" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const missing = "/nonexistent/fx-ca.pem";
    var bundle: Bundle = .empty;
    defer bundle.deinit(gpa);
    try std.testing.expectError(error.OutOfMemory, loadOnTermux(gpa, io, .zero, &bundle, null, outOfMemoryScan, missing));
    try std.testing.expectError(error.Canceled, loadOnTermux(gpa, io, .zero, &bundle, null, canceledScan, missing));
    try std.testing.expectError(error.CertificateBundleLoadFailure, loadOnTermux(gpa, io, .zero, &bundle, null, missingScan, missing));
}

test "SSL_CERT_FILE adds its certificate to the system roots" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try writeTestFile(&tmp, "ca.pem", test_ca_pem);
    defer std.testing.allocator.free(path);

    var bundle: Bundle = .empty;
    defer bundle.deinit(std.testing.allocator);
    try loadFrom(std.testing.allocator, std.testing.io, std.Io.Timestamp.zero, &bundle, path, emptyScan);
    try std.testing.expectEqual(@as(usize, 1), bundle.map.count());
}

test "a failed system scan with a good SSL_CERT_FILE uses the file alone" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try writeTestFile(&tmp, "ca.pem", test_ca_pem);
    defer std.testing.allocator.free(path);

    var bundle: Bundle = .empty;
    defer bundle.deinit(std.testing.allocator);
    try loadFrom(std.testing.allocator, std.testing.io, std.Io.Timestamp.zero, &bundle, path, failingScan);
    try std.testing.expectEqual(@as(usize, 1), bundle.map.count());
}

test "a missing SSL_CERT_FILE is a named error, even when the system scan fails" {
    var bundle: Bundle = .empty;
    defer bundle.deinit(std.testing.allocator);
    try std.testing.expectError(
        error.SslCertFileUnusable,
        loadFrom(std.testing.allocator, std.testing.io, std.Io.Timestamp.zero, &bundle, "/nonexistent/fx-ca.pem", failingScan),
    );
}

test "an SSL_CERT_FILE with no certificate is a named error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const empty_path = try writeTestFile(&tmp, "empty.pem", "");
    defer std.testing.allocator.free(empty_path);
    const text_path = try writeTestFile(&tmp, "text.pem", "not a certificate\n");
    defer std.testing.allocator.free(text_path);

    var bundle: Bundle = .empty;
    defer bundle.deinit(std.testing.allocator);
    try std.testing.expectError(
        error.SslCertFileUnusable,
        loadFrom(std.testing.allocator, std.testing.io, std.Io.Timestamp.zero, &bundle, empty_path, emptyScan),
    );
    try std.testing.expectError(
        error.SslCertFileUnusable,
        loadFrom(std.testing.allocator, std.testing.io, std.Io.Timestamp.zero, &bundle, text_path, failingScan),
    );
}

const empty_block_pem =
    \\-----BEGIN CERTIFICATE-----
    \\
    \\-----END CERTIFICATE-----
    \\
;

const one_byte_block_pem =
    \\-----BEGIN CERTIFICATE-----
    \\MA==
    \\-----END CERTIFICATE-----
    \\
;

/// A SEQUENCE that holds a SEQUENCE that holds one short INTEGER. Its outer
/// length is right, but the version field reads past its end.
const short_der_pem =
    \\-----BEGIN CERTIFICATE-----
    \\MAUwAwIBAQ==
    \\-----END CERTIFICATE-----
    \\
;

/// Loads `pem` as SSL_CERT_FILE and expects a refused file that adds nothing.
fn expectUnusableFile(pem: []const u8) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try writeTestFile(&tmp, "ca.pem", pem);
    defer std.testing.allocator.free(path);

    var bundle: Bundle = .empty;
    defer bundle.deinit(std.testing.allocator);
    try std.testing.expectError(
        error.SslCertFileUnusable,
        loadFrom(std.testing.allocator, std.testing.io, std.Io.Timestamp.zero, &bundle, path, emptyScan),
    );
    try std.testing.expectEqual(@as(usize, 0), bundle.map.count());
}

test "an SSL_CERT_FILE with an empty certificate block is a named error" {
    try expectUnusableFile(empty_block_pem);
}

test "an SSL_CERT_FILE whose certificate decodes to one byte is a named error" {
    try expectUnusableFile(one_byte_block_pem);
}

test "an SSL_CERT_FILE with a good certificate and a one-byte block is a named error" {
    try expectUnusableFile(test_ca_pem ++ one_byte_block_pem);
}

test "an SSL_CERT_FILE with a well-formed but short DER certificate is a named error" {
    try expectUnusableFile(short_der_pem);
}

/// The test CA with the high byte of its outer SEQUENCE length set to zero,
/// so the length is 154 and the certificate is 414 bytes. Every inner element
/// still fits the whole block.
const short_outer_pem =
    \\-----BEGIN CERTIFICATE-----
    \\MIIAmjCCAUGgAwIBAgIUKkG0GxvngvVvda2TSJMJ6MYpsvswCgYIKoZIzj0EAwIw
    \\GjEYMBYGA1UEAwwPZnggdW5pdCB0ZXN0IENBMCAXDTI2MTEyODIzMjExM1oYDzIx
    \\MjYxMTA0MjMyMTEzWjAaMRgwFgYDVQQDDA9meCB1bml0IHRlc3QgQ0EwWTATBgcq
    \\hkjOPQIBBggqhkjOPQMBBwNCAARZZx/cXDSxUILs/br6W1Wvrx3IbCtNb8qy3eIC
    \\Hv7L2Jgav2dX+C6Vt70L9KWFLvFeJN1UezUExktV6OFb7cruo2MwYTAdBgNVHQ4E
    \\FgQUrGm2MnbtPqb1Jys6bhAKWW0j8t4wHwYDVR0jBBgwFoAUrGm2MnbtPqb1Jys6
    \\bhAKWW0j8t4wDwYDVR0TAQH/BAUwAwEB/zAOBgNVHQ8BAf8EBAMCAQYwCgYIKoZI
    \\zj0EAwIDRwAwRAIgaK9x8JN+LF+/b1zV30Xn5mS7wjd639ezPWhUETbtfp4CIANt
    \\Mb0GhjYJ6qWS5jSZaIUmEkcM2w3ktNZiv6IReQa0
    \\-----END CERTIFICATE-----
    \\
;

test "an SSL_CERT_FILE whose certificate has a short outer length is a named error" {
    try expectUnusableFile(short_outer_pem);
}

test "addRoots refuses a root whose outer length is short, even after the file check" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try writeTestFile(&tmp, "ca.pem", test_ca_pem);
    defer gpa.free(path);

    var from: Bundle = .empty;
    defer from.deinit(gpa);
    try from.addCertsFromFilePathAbsolute(gpa, std.testing.io, std.Io.Timestamp.zero, path);
    from.bytes.items[2] = 0x00;

    var into: Bundle = .empty;
    defer into.deinit(gpa);
    try std.testing.expectError(error.SslCertFileUnusable, addRoots(gpa, &into, &from, 0));
    try std.testing.expectEqual(@as(usize, 0), into.bytes.items.len);
    try std.testing.expectEqual(@as(usize, 0), into.map.count());
}

test "a system scan that runs out of memory fails the load even with a good SSL_CERT_FILE" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try writeTestFile(&tmp, "ca.pem", test_ca_pem);
    defer std.testing.allocator.free(path);

    var bundle: Bundle = .empty;
    defer bundle.deinit(std.testing.allocator);
    try std.testing.expectError(
        error.OutOfMemory,
        loadFrom(std.testing.allocator, std.testing.io, std.Io.Timestamp.zero, &bundle, path, outOfMemoryScan),
    );
}

test "no SSL_CERT_FILE, or an empty one, keeps the system store's result" {
    var bundle: Bundle = .empty;
    defer bundle.deinit(std.testing.allocator);
    try std.testing.expectError(
        error.OutOfMemory,
        loadFrom(std.testing.allocator, std.testing.io, std.Io.Timestamp.zero, &bundle, null, outOfMemoryScan),
    );
    try std.testing.expectError(
        error.OutOfMemory,
        loadFrom(std.testing.allocator, std.testing.io, std.Io.Timestamp.zero, &bundle, "", outOfMemoryScan),
    );
    try std.testing.expectError(
        error.AccessDenied,
        loadFrom(std.testing.allocator, std.testing.io, std.Io.Timestamp.zero, &bundle, null, failingScan),
    );
    try loadFrom(std.testing.allocator, std.testing.io, std.Io.Timestamp.zero, &bundle, null, emptyScan);
    try std.testing.expectEqual(@as(usize, 0), bundle.map.count());
}

test "SSL_CERT_FILE's certificates join the roots of a system store that loads" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try writeTestFile(&tmp, "ca.pem", test_ca_pem);
    defer std.testing.allocator.free(path);
    const system_path = try writeTestFile(&tmp, "system.pem", test_ca2_pem);
    defer std.testing.allocator.free(system_path);
    OneRootScan.path = system_path;

    var bundle: Bundle = .empty;
    defer bundle.deinit(std.testing.allocator);
    try loadFrom(std.testing.allocator, std.testing.io, std.Io.Timestamp.zero, &bundle, path, OneRootScan.scan);
    try std.testing.expectEqual(@as(usize, 2), bundle.map.count());
}

test "SSL_CERT_FILE is read once, so a change during the system scan changes no root" {
    for ([_]bool{ false, true }) |fails| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try writeTestFile(&tmp, "ca.pem", test_ca_pem);
        defer std.testing.allocator.free(path);
        RewritingScan.dir = tmp.dir;
        RewritingScan.fails = fails;
        RewritingScan.rewrote = false;

        var bundle: Bundle = .empty;
        defer bundle.deinit(std.testing.allocator);
        try loadFrom(std.testing.allocator, std.testing.io, std.Io.Timestamp.zero, &bundle, path, RewritingScan.scan);
        try std.testing.expect(RewritingScan.rewrote);
        try std.testing.expectEqual(@as(usize, 1), bundle.map.count());
    }
}

test "an SSL_CERT_FILE that grows after fx reads its size is read only up to that size" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "ca.pem", .data = test_ca_pem });
    var file = try tmp.dir.openFile(io, "ca.pem", .{});
    defer file.close(io);
    var file_reader = file.reader(io, &.{});
    // The reader keeps the size it read first, so the file grows between the size and the read.
    try std.testing.expectEqual(@as(u64, test_ca_pem.len), try file_reader.getSize());
    try tmp.dir.writeFile(io, .{ .sub_path = "ca.pem", .data = test_ca_pem ++ test_ca2_pem });

    var bundle: Bundle = .empty;
    defer bundle.deinit(gpa);
    try addPemCertificates(gpa, &bundle, &file_reader, 0);
    try std.testing.expectEqual(@as(usize, 1), bundle.map.count());
}

test "a cancelled read of SSL_CERT_FILE ends as a cancel, not as an unusable file" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try makeFifo(&tmp, "ca.pem");
    defer std.testing.allocator.free(path);

    var bundle: Bundle = .empty;
    defer bundle.deinit(std.testing.allocator);
    const io = std.testing.io;
    var loading = try io.concurrent(loadFrom, .{ std.testing.allocator, io, std.Io.Timestamp.zero, &bundle, path, emptyScan });
    try std.testing.expectError(error.Canceled, loading.cancel(io));
}

test "an MCP request cancelled while it reads SSL_CERT_FILE leaves no roots error" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const mcp_http = @import("../../mcp/io/http.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try makeFifo(&tmp, "ca.pem");
    defer std.testing.allocator.free(path);
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put(cert_file_env, path);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    var c: mcp_http.Client = undefined;
    try c.init(std.testing.io, std.testing.allocator, .{ .url = "https://127.0.0.1:1/mcp", .prepare_tls = &prepareAnyClient });
    defer c.deinit();
    try c.send(1, .post, "{}", &.{});
    // The request waits in its roots load on the FIFO until this cancel ends it.
    c.cancel(1);
    try std.testing.expectEqual(@as(?anyerror, null), c.rootsError());
}

const CountingScan = struct {
    var calls: usize = 0;
    var inner: Scan = OneRootScan.scan;

    fn scan(bundle: *Bundle, gpa: std.mem.Allocator, io: std.Io, now: std.Io.Timestamp) Bundle.RescanError!void {
        calls += 1;
        return inner(bundle, gpa, io, now);
    }
};

test "prepareClient caches parsed roots across clients and clones for testing and wiping allocators" {
    const secret = @import("../auth/secret.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    resetCacheForTest();
    defer resetCacheForTest();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const system_path = try writeTestFile(&tmp, "system.pem", test_ca_pem);
    defer gpa.free(system_path);
    OneRootScan.path = system_path;
    CountingScan.inner = OneRootScan.scan;
    CountingScan.calls = 0;

    var first: std.http.Client = .{ .allocator = gpa, .io = io };
    defer first.deinit();
    try prepareClientWith(&first, false, null, CountingScan.scan, 1_000);
    try std.testing.expectEqual(@as(usize, 1), CountingScan.calls);
    try std.testing.expectEqual(@as(usize, 1), first.ca_bundle.map.count());
    try std.testing.expect(first.now != null);

    var wiping: secret.Wiping = .init(gpa);
    var second: std.http.Client = .{ .allocator = wiping.allocator(), .io = io };
    defer second.deinit();
    try prepareClientWith(&second, false, null, CountingScan.scan, 1_000);
    try std.testing.expectEqual(@as(usize, 1), CountingScan.calls);
    try std.testing.expectEqual(@as(usize, 1), second.ca_bundle.map.count());
    try std.testing.expectEqualSlices(u8, first.ca_bundle.bytes.items, second.ca_bundle.bytes.items);
    try std.testing.expect(second.now != null);
}

test "prepareClient invalidates cached roots on TTL expiry, Termux flag, and SSL_CERT_FILE changes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    resetCacheForTest();
    defer resetCacheForTest();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cert_path = try writeTestFile(&tmp, "ca.pem", test_ca_pem);
    defer gpa.free(cert_path);
    CountingScan.inner = emptyScan;
    CountingScan.calls = 0;

    const base_ms: i64 = 1_000;
    {
        var c: std.http.Client = .{ .allocator = gpa, .io = io };
        defer c.deinit();
        try prepareClientWith(&c, false, cert_path, CountingScan.scan, base_ms);
        try std.testing.expectEqual(@as(usize, 1), CountingScan.calls);
        try std.testing.expectEqual(@as(usize, 1), c.ca_bundle.map.count());
    }
    {
        var c: std.http.Client = .{ .allocator = gpa, .io = io };
        defer c.deinit();
        try prepareClientWith(&c, false, cert_path, CountingScan.scan, base_ms + cache_ttl_ms);
        try std.testing.expectEqual(@as(usize, 1), CountingScan.calls);
    }
    {
        var c: std.http.Client = .{ .allocator = gpa, .io = io };
        defer c.deinit();
        try prepareClientWith(&c, false, cert_path, CountingScan.scan, base_ms + cache_ttl_ms + 1);
        try std.testing.expectEqual(@as(usize, 2), CountingScan.calls);
    }
    {
        var c: std.http.Client = .{ .allocator = gpa, .io = io };
        defer c.deinit();
        try prepareClientWith(&c, true, cert_path, CountingScan.scan, base_ms + cache_ttl_ms + 1);
        try std.testing.expectEqual(@as(usize, 3), CountingScan.calls);
    }
    {
        var c: std.http.Client = .{ .allocator = gpa, .io = io };
        defer c.deinit();
        try prepareClientWith(&c, true, cert_path, CountingScan.scan, base_ms + cache_ttl_ms + 2);
        try std.testing.expectEqual(@as(usize, 3), CountingScan.calls);
    }

    try tmp.dir.writeFile(io, .{ .sub_path = "ca.pem", .data = test_ca_pem ++ test_ca2_pem });
    {
        var c: std.http.Client = .{ .allocator = gpa, .io = io };
        defer c.deinit();
        try prepareClientWith(&c, true, cert_path, CountingScan.scan, base_ms + cache_ttl_ms + 3);
        try std.testing.expectEqual(@as(usize, 4), CountingScan.calls);
        try std.testing.expectEqual(@as(usize, 2), c.ca_bundle.map.count());
    }

    try tmp.dir.deleteFile(io, "ca.pem");
    {
        var c: std.http.Client = .{ .allocator = gpa, .io = io };
        defer c.deinit();
        try std.testing.expectError(
            error.SslCertFileUnusable,
            prepareClientWith(&c, true, cert_path, CountingScan.scan, base_ms + cache_ttl_ms + 4),
        );
    }
}

test "prepareClient never caches load errors" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    resetCacheForTest();
    defer resetCacheForTest();

    CountingScan.inner = failingScan;
    CountingScan.calls = 0;
    for (0..2) |_| {
        var c: std.http.Client = .{ .allocator = gpa, .io = io };
        defer c.deinit();
        try std.testing.expectError(
            error.CertificateBundleLoadFailure,
            prepareClientWith(&c, false, null, CountingScan.scan, 1_000),
        );
    }
    try std.testing.expectEqual(@as(usize, 2), CountingScan.calls);

    CountingScan.inner = canceledScan;
    CountingScan.calls = 0;
    for (0..2) |_| {
        var c: std.http.Client = .{ .allocator = gpa, .io = io };
        defer c.deinit();
        try std.testing.expectError(
            error.Canceled,
            prepareClientWith(&c, false, null, CountingScan.scan, 1_000),
        );
    }
    try std.testing.expectEqual(@as(usize, 2), CountingScan.calls);

    var c: std.http.Client = .{ .allocator = gpa, .io = io };
    defer c.deinit();
    try std.testing.expectError(
        error.SslCertFileUnusable,
        prepareClientWith(&c, false, "/nonexistent/fx-ca.pem", emptyScan, 1_000),
    );
}

test "prepareClient does not cache SSL_CERT_FILE bundle when system scan fails" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    resetCacheForTest();
    defer resetCacheForTest();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cert_path = try writeTestFile(&tmp, "extra.pem", test_ca_pem);
    defer gpa.free(cert_path);
    const system_path = try writeTestFile(&tmp, "system.pem", test_ca2_pem);
    defer gpa.free(system_path);
    OneRootScan.path = system_path;
    CountingScan.inner = failingScan;
    CountingScan.calls = 0;

    // While the system scan fails, callers still get `SSL_CERT_FILE` alone,
    // without caching the partial bundle for 6 h.
    for (1..3) |expected_calls| {
        var client: std.http.Client = .{ .allocator = gpa, .io = io };
        defer client.deinit();
        try prepareClientWith(&client, false, cert_path, CountingScan.scan, 1_000);
        try std.testing.expectEqual(expected_calls, CountingScan.calls);
        try std.testing.expectEqual(@as(usize, 1), client.ca_bundle.map.count());
    }

    // Once the system scan succeeds, the merged bundle is cached and reused.
    CountingScan.inner = OneRootScan.scan;
    for (0..2) |_| {
        var client: std.http.Client = .{ .allocator = gpa, .io = io };
        defer client.deinit();
        try prepareClientWith(&client, false, cert_path, CountingScan.scan, 1_000);
        try std.testing.expectEqual(@as(usize, 3), CountingScan.calls);
        try std.testing.expectEqual(@as(usize, 2), client.ca_bundle.map.count());
    }
}
