//! Trusted roots for fx's TLS connections. The system store loads first.
//! SSL_CERT_FILE adds its certificates to it, or stands in for it when the
//! system store cannot load, such as a sandbox that blocks the macOS keychain.
//! Every client that verifies a server takes its roots from here, so model
//! requests, MCP, web_fetch, sign-in, and upgrades follow one rule.
const std = @import("std");
const io_mod = @import("io.zig");

const Bundle = std.crypto.Certificate.Bundle;

/// Names a PEM file of extra trusted certificates.
pub const cert_file_env = "SSL_CERT_FILE";

/// What `load` returns: a system-store error, or the file error.
pub const LoadError = Bundle.RescanError || error{SslCertFileUnusable};

/// What `prepareClient` returns, matching std's own TLS preamble errors.
pub const PrepareError = error{ Canceled, CertificateBundleLoadFailure, SslCertFileUnusable };

/// The words every surface shows for `error.SslCertFileUnusable`.
pub const unusable_file_text = "SSL_CERT_FILE is set but could not be read or has no certificate";

/// The words every surface shows for `error.CertificateBundleLoadFailure`.
pub const load_failed_text = "couldn't load trusted certificates";

/// The system-store scan that `load` runs. `Bundle.rescan` in production.
pub const Scan = *const fn (*Bundle, std.mem.Allocator, std.Io, std.Io.Timestamp) Bundle.RescanError!void;

/// Fills `bundle`, which the caller owns and frees, with the roots for one
/// connection.
pub fn load(gpa: std.mem.Allocator, io: std.Io, now: std.Io.Timestamp, bundle: *Bundle) LoadError!void {
    return loadFrom(gpa, io, now, bundle, io_mod.getenv(cert_file_env), Bundle.rescan);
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
    const path = nonEmpty(cert_file) orelse return scan(bundle, gpa, io, now);
    // Read the file before the system store, so an unusable file fails closed
    // even when the system store loads.
    var probe: Bundle = .empty;
    defer probe.deinit(gpa);
    try addFile(gpa, io, now, &probe, path);
    if (probe.bytes.items.len == 0) return error.SslCertFileUnusable;
    scan(bundle, gpa, io, now) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => {
            bundle.deinit(gpa);
            bundle.* = .empty;
        },
    };
    try addFile(gpa, io, now, bundle, path);
}

/// Gives `client` its roots before a request to `uri`. std loads the system
/// store by itself on a TLS request when none is loaded, so every client that
/// may reach a TLS server calls this first. A plain-HTTP URI needs no roots.
pub fn prepareClient(client: *std.http.Client, uri: std.Uri) PrepareError!void {
    if (std.http.Client.Protocol.fromUri(uri) != .tls) return;
    const io = client.io;
    {
        try client.ca_bundle_lock.lockShared(io);
        defer client.ca_bundle_lock.unlockShared(io);
        if (client.now != null) return;
    }
    var bundle: Bundle = .empty;
    defer bundle.deinit(client.allocator);
    const now = std.Io.Clock.real.now(io);
    load(client.allocator, io, now, &bundle) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        error.SslCertFileUnusable => error.SslCertFileUnusable,
        else => error.CertificateBundleLoadFailure,
    };
    try client.ca_bundle_lock.lock(io);
    defer client.ca_bundle_lock.unlock(io);
    if (client.now != null) return; // a concurrent request loaded it first
    client.now = now;
    std.mem.swap(Bundle, &client.ca_bundle, &bundle);
}

/// `prepareClient` as a function pointer, for a host that gives the MCP
/// engine its hook without importing core.
pub fn prepareAnyClient(client: *std.http.Client, uri: std.Uri) anyerror!void {
    return prepareClient(client, uri);
}

fn addFile(gpa: std.mem.Allocator, io: std.Io, now: std.Io.Timestamp, bundle: *Bundle, path: []const u8) LoadError!void {
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return error.SslCertFileUnusable;
    defer file.close(io);
    var file_reader = file.reader(io, &.{});
    bundle.addCertsFromFile(gpa, &file_reader, now.toSeconds()) catch |err| return switch (err) {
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
