//! Checks that std's certificate parser can read a DER certificate without a
//! panic. It follows `Certificate.parse` in Zig 0.17.1
//! (lib/std/crypto/Certificate.zig): the same reads, in the same order, under
//! the same conditions. The check walks the certificate inside its outer
//! element, the range that `tls_roots.addRoots` copies, so a read past that
//! range refuses the certificate. Each element header, long-form length and
//! content is checked against the bytes before it is read. The std helpers it calls
//! (parseVersion, parseTime, parseBitString, parseAlgorithm, parseAlgorithmCategory,
//! parseNamedCurve, parseAttribute, parseExtensionId) read only inside the element
//! they are given, so they run after that check. Where std returns an error on
//! content, this check stops there and says the bytes fit, so std gives that
//! error. Only a read past the end refuses a certificate.
const std = @import("std");

const Certificate = std.crypto.Certificate;
const Element = Certificate.der.Element;
const Identifier = Certificate.der.Identifier;

const Walk = error{
    /// A read would pass the end of the bytes, which would panic in std.
    Overrun,
    /// std's parse returns an error here, so it reads nothing further.
    StdStops,
};

/// True when std's `Certificate.parse` makes no read past `der`. std's element
/// offsets are u32, so a longer input does not fit.
pub fn certificateFits(der: []const u8) bool {
    if (der.len > std.math.maxInt(u32)) return false;
    walk(der) catch |err| return switch (err) {
        error.Overrun => false,
        error.StdStops => true,
    };
    return true;
}

fn walk(full: []const u8) Walk!void {
    const outer = try element(full, 0);
    const bytes = full[0..outer.slice.end];
    const cert: Certificate = .{ .buffer = bytes, .index = 0 };
    const certificate = try element(bytes, 0);
    const tbs_certificate = try element(bytes, certificate.slice.start);
    const version_elem = try element(bytes, tbs_certificate.slice.start);
    const version = Certificate.parseVersion(bytes, version_elem) catch return error.StdStops;
    const serial_number = if (@as(u8, @bitCast(version_elem.identifier)) == 0xa0)
        try element(bytes, version_elem.slice.end)
    else
        version_elem;
    const tbs_signature = try element(bytes, serial_number.slice.end);
    const issuer = try element(bytes, tbs_signature.slice.end);
    const validity = try element(bytes, issuer.slice.end);
    const not_before = try element(bytes, validity.slice.start);
    _ = cert.parseTime(not_before) catch return error.StdStops;
    const not_after = try element(bytes, not_before.slice.end);
    _ = cert.parseTime(not_after) catch return error.StdStops;
    const subject = try element(bytes, validity.slice.end);

    const pub_key_info = try element(bytes, subject.slice.end);
    const pub_key_signature_algorithm = try element(bytes, pub_key_info.slice.start);
    const pub_key_algo_elem = try element(bytes, pub_key_signature_algorithm.slice.start);
    const category = Certificate.parseAlgorithmCategory(bytes, pub_key_algo_elem) catch return error.StdStops;
    if (category == .X9_62_id_ecPublicKey) {
        const params_elem = try element(bytes, pub_key_algo_elem.slice.end);
        _ = Certificate.parseNamedCurve(bytes, params_elem) catch return error.StdStops;
    }
    const pub_key_elem = try element(bytes, pub_key_signature_algorithm.slice.end);
    try bitString(cert, pub_key_elem);
    if (category == .rsaEncryption) {
        try rsaKeyFits(bytes[pub_key_elem.slice.start + 1 .. pub_key_elem.slice.end]);
    }

    // std reads each name attribute and its value. An attribute whose OID std
    // does not know is skipped, and the loop goes on.
    var name_i = subject.slice.start;
    while (name_i < subject.slice.end) {
        const rdn = try element(bytes, name_i);
        var rdn_i = rdn.slice.start;
        while (rdn_i < rdn.slice.end) {
            const atav = try element(bytes, rdn_i);
            var atav_i = atav.slice.start;
            while (atav_i < atav.slice.end) {
                const ty_elem = try element(bytes, atav_i);
                const val = try element(bytes, ty_elem.slice.end);
                atav_i = val.slice.end;
                _ = Certificate.parseAttribute(bytes, ty_elem) catch |err| switch (err) {
                    error.CertificateHasUnrecognizedObjectId => continue,
                    else => return error.StdStops,
                };
            }
            rdn_i = atav.slice.end;
        }
        name_i = rdn.slice.end;
    }

    const sig_algo = try element(bytes, tbs_certificate.slice.end);
    const algo_elem = try element(bytes, sig_algo.slice.start);
    _ = Certificate.parseAlgorithm(bytes, algo_elem) catch return error.StdStops;
    const sig_elem = try element(bytes, sig_algo.slice.end);
    try bitString(cert, sig_elem);

    // std reads extensions only for a version 2 or 3 certificate that has them.
    if (version == .v1) return;
    if (pub_key_info.slice.end >= tbs_certificate.slice.end) return;
    const outer_extensions = try element(bytes, pub_key_info.slice.end);
    if (outer_extensions.identifier.tag != .bitstring) return;
    const extensions = try element(bytes, outer_extensions.slice.start);

    var ext_i = extensions.slice.start;
    while (ext_i < extensions.slice.end) {
        const extension = try element(bytes, ext_i);
        ext_i = extension.slice.end;
        const oid_elem = try element(bytes, extension.slice.start);
        _ = Certificate.parseExtensionId(bytes, oid_elem) catch |err| switch (err) {
            error.CertificateHasUnrecognizedObjectId => continue,
            else => return error.StdStops,
        };
        const critical_elem = try element(bytes, oid_elem.slice.end);
        if (critical_elem.identifier.tag == .boolean) _ = try element(bytes, critical_elem.slice.end);
    }
}

/// std's `Element.parse`, with each read checked. `Overrun` when the two
/// header bytes, the long-form length, or the content would pass the end.
fn element(bytes: []const u8, index: u32) Walk!Element {
    var i: usize = index;
    if (i + 2 > bytes.len) return error.Overrun;
    const identifier: Identifier = @bitCast(bytes[i]);
    const size_byte = bytes[i + 1];
    i += 2;
    if (size_byte >> 7 == 0) return sized(bytes, identifier, i, size_byte);

    const len_size: u7 = @truncate(size_byte);
    if (len_size > @sizeOf(u32)) return error.StdStops;
    if (len_size > bytes.len - i) return error.Overrun;
    var length: u64 = 0;
    for (bytes[i..][0..len_size]) |byte| length = (length << 8) | byte;
    i += len_size;
    return sized(bytes, identifier, i, length);
}

/// An element whose `length` content bytes start at `start`, or `Overrun`
/// when they pass the end of `bytes`.
fn sized(bytes: []const u8, identifier: Identifier, start: usize, length: u64) Walk!Element {
    if (length > bytes.len - start) return error.Overrun;
    const end = start + @as(usize, @intCast(length));
    return .{
        .identifier = identifier,
        .slice = .{ .start = @intCast(start), .end = @intCast(end) },
    };
}

/// std's `parseBitString` reads the byte at the start of a bit string, and
/// only after it sees the bit string tag. An empty bit string gives std a
/// slice that starts past its end, which panics when a key or signature is
/// read, so it is refused here.
fn bitString(cert: Certificate, elem: Element) Walk!void {
    if (elem.identifier.tag == .bitstring) {
        if (elem.slice.start >= cert.buffer.len or elem.slice.end == elem.slice.start) return error.Overrun;
    }
    _ = Certificate.parseBitString(cert, elem) catch return error.StdStops;
}

/// std's `rsa.PublicKey.parseDer`, which a handshake runs on an RSA issuer's
/// key. It reads the key as its own buffer from index 0, so each bound is
/// checked against `key`. When std's parseDer returns an error (a wrong tag,
/// or a length that std's element read rejects), the key only has to stop
/// this read. std's parse of the certificate goes on, so the walk goes on too.
fn rsaKeyFits(key: []const u8) Walk!void {
    rsaKeyReads(key) catch |err| switch (err) {
        error.Overrun => return error.Overrun,
        error.StdStops => return,
    };
}

fn rsaKeyReads(key: []const u8) Walk!void {
    const seq = try element(key, 0);
    if (seq.identifier.tag != .sequence) return error.StdStops;
    const modulus = try element(key, seq.slice.start);
    if (modulus.identifier.tag != .integer) return error.StdStops;
    _ = try element(key, modulus.slice.end);
}

const test_ca_base64 =
    \\MIIBmjCCAUGgAwIBAgIUKkG0GxvngvVvda2TSJMJ6MYpsvswCgYIKoZIzj0EAwIw
    \\GjEYMBYGA1UEAwwPZnggdW5pdCB0ZXN0IENBMCAXDTI2MTEyODIzMjExM1oYDzIx
    \\MjYxMTA0MjMyMTEzWjAaMRgwFgYDVQQDDA9meCB1bml0IHRlc3QgQ0EwWTATBgcq
    \\hkjOPQIBBggqhkjOPQMBBwNCAARZZx/cXDSxUILs/br6W1Wvrx3IbCtNb8qy3eIC
    \\Hv7L2Jgav2dX+C6Vt70L9KWFLvFeJN1UezUExktV6OFb7cruo2MwYTAdBgNVHQ4E
    \\FgQUrGm2MnbtPqb1Jys6bhAKWW0j8t4wHwYDVR0jBBgwFoAUrGm2MnbtPqb1Jys6
    \\bhAKWW0j8t4wDwYDVR0TAQH/BAUwAwEB/zAOBgNVHQ8BAf8EBAMCAQYwCgYIKoZI
    \\zj0EAwIDRwAwRAIgaK9x8JN+LF+/b1zV30Xn5mS7wjd639ezPWhUETbtfp4CIANt
    \\Mb0GhjYJ6qWS5jSZaIUmEkcM2w3ktNZiv6IReQa0
;

const test_rsa_ca_base64 =
    \\MIIDHzCCAgegAwIBAgIUN10SDc5x6hxm7sdXM+aV09O+foYwDQYJKoZIhvcNAQEL
    \\BQAwHjEcMBoGA1UEAwwTZnggdW5pdCB0ZXN0IFJTQSBDQTAgFw0yNjExMzAyMTQw
    \\NDVaGA8yMTI2MTEwNjIxNDA0NVowHjEcMBoGA1UEAwwTZnggdW5pdCB0ZXN0IFJT
    \\QSBDQTCCASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoCggEBAKojvzT78j19/YKZ
    \\Xqw5Hm8brktesyBmhvzDNFG6tLUEaFZH/B8Gry69wGfg+QhQe8XrufC5hSPQ38c/
    \\cT+O+uo/81wSimIofDDkHT0fwVojcgDGFjtg6O53HlUjkMJfabesVweTnUJRDiVG
    \\zHWWXSd6JBh6++CLYjVWRifl/m0wsdE8LTGXTsZiGRUmyLDkO9D4t8cSw50J0Ayc
    \\1qpkooofkpJMfHMvmCVlSQQ0HOFjLuUE2dODgFIH2jZnX0p6hDrbDi/Re9D2QfGD
    \\quulRMMJk4JeOgtDdwfLnzxu8k56jugt4w3a5xxluk+v+i/44/gfSerPa2dg5S6q
    \\IjOvwj8CAwEAAaNTMFEwHQYDVR0OBBYEFMJZ5Vh/EuSCUj3CM0mIqvwr9EK0MB8G
    \\A1UdIwQYMBaAFMJZ5Vh/EuSCUj3CM0mIqvwr9EK0MA8GA1UdEwEB/wQFMAMBAf8w
    \\DQYJKoZIhvcNAQELBQADggEBACs8g+NkgmMWz+18nig/Ko70xhCyUEefQ1jB9YtH
    \\kR93clPcw0sntmImrJXbO9bjeI6LQDjQLGqaE29ulQ4qxln5iKuG4iBRXQ81/Pwb
    \\+CRqoAV5dr3dEjTyYuQxTLxgMSE9du2ulJWWCdTgRMIwlpmxlbMnCrfjo/8vFsB3
    \\zrX6UB3Slp9FXmNG5FERv14N1yRu7nTgZ2XYOVivsuuNug/42YQyUdWpyURSakGd
    \\ijwcNL+WuMs1AWjTqS+Z2PNddhri4Z36EOgJSrgBFSVDe/zSm9NhxoOeR2u+rTVm
    \\0hJ8zrIp/L9ZlsyXH0RI7DxkMnRS7itwP3oMJBqB9uFA8kM=
;

/// Decodes base64 text into a new DER buffer that the caller frees.
fn decodeBase64(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
    const buffer = try gpa.alloc(u8, decoder.calcSizeUpperBound(text.len));
    defer gpa.free(buffer);
    const len = try decoder.decode(buffer, text);
    return gpa.dupe(u8, buffer[0..len]);
}

/// The DER of the test CA, the same certificate as tls_roots' test PEM.
fn testCaDer(gpa: std.mem.Allocator) ![]u8 {
    return decodeBase64(gpa, test_ca_base64);
}

/// The DER of the RSA test CA. Its issuer key is RSA.
fn testRsaCaDer(gpa: std.mem.Allocator) ![]u8 {
    return decodeBase64(gpa, test_rsa_ca_base64);
}

/// When `certificateFits` accepts `bytes`, std's parser must return a value or
/// an error for a copy of the outer element, the copy `addRoots` parses. A
/// handshake also reads the issuer's key, so an RSA key is read the same way
/// here. Only a panic fails the test.
fn expectParsesWhenFits(bytes: []const u8) !void {
    if (!certificateFits(bytes)) return;
    // std's outer read stops at a length field over four bytes, and addRoots
    // refuses that certificate before it copies it, so there is no copy to parse.
    const outer = element(bytes, 0) catch return;
    const exact = try std.testing.allocator.dupe(u8, bytes[0..outer.slice.end]);
    defer std.testing.allocator.free(exact);
    // A value and an error from std are both correct outcomes.
    const parsed = Certificate.parse(.{ .buffer = exact, .index = 0 }) catch return;
    _ = parsed.pubKey();
    if (parsed.pub_key_algo == .rsaEncryption) {
        _ = Certificate.rsa.PublicKey.parseDer(parsed.pubKey()) catch {}; // An error is a correct outcome here; only a panic fails the test.
    }
}

test "certificateFits accepts the test CA certificate, which std parses" {
    const der = try testCaDer(std.testing.allocator);
    defer std.testing.allocator.free(der);
    try std.testing.expect(certificateFits(der));
    _ = try Certificate.parse(.{ .buffer = der, .index = 0 });
}

/// Runs every prefix and every one-byte change of `der` through
/// `expectParsesWhenFits`. Returns the number of cases.
fn sweepCertificate(der: []const u8) !usize {
    const values = [_]u8{ 0x00, 0x01, 0x7f, 0x80, 0x81, 0x82, 0x84, 0xff };
    var cases: usize = 0;

    var prefix_len: usize = 0;
    while (prefix_len < der.len) : (prefix_len += 1) {
        try expectParsesWhenFits(der[0..prefix_len]);
        cases += 1;
    }

    const changed = try std.testing.allocator.dupe(u8, der);
    defer std.testing.allocator.free(changed);
    for (0..der.len) |at| {
        const original = changed[at];
        for (values) |value| {
            changed[at] = value;
            try expectParsesWhenFits(changed);
            cases += 1;
        }
        changed[at] = original;
    }
    return cases;
}

test "every prefix and one-byte change of the test CA passes std without a panic when it fits" {
    const der = try testCaDer(std.testing.allocator);
    defer std.testing.allocator.free(der);
    _ = try sweepCertificate(der);
}

test "every prefix and one-byte change of the RSA test CA passes std and its key read without a panic" {
    const der = try testRsaCaDer(std.testing.allocator);
    defer std.testing.allocator.free(der);
    _ = try sweepCertificate(der);
}

test "certificateFits accepts the RSA test CA, and std reads its RSA key" {
    const der = try testRsaCaDer(std.testing.allocator);
    defer std.testing.allocator.free(der);
    try std.testing.expect(certificateFits(der));
    const parsed = try Certificate.parse(.{ .buffer = der, .index = 0 });
    try std.testing.expect(parsed.pub_key_algo == .rsaEncryption);
    _ = try Certificate.rsa.PublicKey.parseDer(parsed.pubKey());
}

test "certificateFits refuses the RSA test CA when its modulus passes the end of its key" {
    const der = try testRsaCaDer(std.testing.allocator);
    defer std.testing.allocator.free(der);
    // The modulus INTEGER has a two-byte length, 0x0101 (257 bytes: a zero
    // byte, then 2048 bits). Here the length becomes 0x0200, the same size.
    const modulus_header = "\x02\x82\x01\x01\x00";
    const at = std.mem.find(u8, der, modulus_header) orelse return error.TestUnexpectedResult;
    der[at + 2] = 0x02;
    der[at + 3] = 0x00;
    try std.testing.expect(!certificateFits(der));
}

test "certificateFits refuses a certificate whose public key bit string is empty" {
    const der = try testRsaCaDer(std.testing.allocator);
    defer std.testing.allocator.free(der);
    // The public key BIT STRING has a two-byte length, 0x010f (271 bytes: an
    // unused-bits byte, then the key). Here the length becomes 0, the same size.
    const bit_string_header = "\x03\x82\x01\x0f\x00";
    const at = std.mem.find(u8, der, bit_string_header) orelse return error.TestUnexpectedResult;
    der[at + 2] = 0x00;
    der[at + 3] = 0x00;
    try std.testing.expect(!certificateFits(der));
}

test "certificateFits refuses the test CA when its outer length is one byte short" {
    const der = try testCaDer(std.testing.allocator);
    defer std.testing.allocator.free(der);
    try std.testing.expectEqualSlices(u8, "\x30\x82\x01\x9a", der[0..4]);
    der[3] -= 1;
    try std.testing.expect(!certificateFits(der));
}

test "certificateFits refuses the test CA when its outer length is zero" {
    const der = try testCaDer(std.testing.allocator);
    defer std.testing.allocator.free(der);
    try std.testing.expectEqualSlices(u8, "\x30\x82\x01\x9a", der[0..4]);
    der[2] = 0x00;
    der[3] = 0x00;
    try std.testing.expect(!certificateFits(der));
}

test "certificateFits refuses a certificate whose signature bit string is empty" {
    const der = try testRsaCaDer(std.testing.allocator);
    defer std.testing.allocator.free(der);
    // The signature BIT STRING has a two-byte length, 0x0101 (257 bytes: an
    // unused-bits byte, then the 256-byte signature). Here the length becomes 0.
    const signature_header = "\x03\x82\x01\x01\x00";
    const at = std.mem.find(u8, der, signature_header) orelse return error.TestUnexpectedResult;
    der[at + 2] = 0x00;
    der[at + 3] = 0x00;
    try std.testing.expect(!certificateFits(der));
}

test "certificateFits refuses an RSA key whose exponent length passes the end of the key" {
    const der = try testRsaCaDer(std.testing.allocator);
    defer std.testing.allocator.free(der);
    // The public exponent INTEGER is 65537, three bytes. Its length becomes
    // 127, which passes the end of the key.
    const exponent_header = "\x02\x03\x01\x00\x01";
    const at = std.mem.find(u8, der, exponent_header) orelse return error.TestUnexpectedResult;
    der[at + 1] = 0x7f;
    try std.testing.expect(!certificateFits(der));
}

test "rsaKeyFits lets std's parseDer error on a five-byte length stop only the key read" {
    // The second element's header has five length bytes, which std's element read rejects.
    try rsaKeyFits("\x30\x05\x02\x85\x01\x00\x00\x00\x00");
}

test "certificateFits accepts only DER that std parses without a panic, for fuzzed bytes" {
    try std.testing.fuzz({}, fuzzCertificate, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "\x30",
            "\x30\x05\x30\x03\x02\x01\x01",
            "\x30\x80",
            "\x30\x84\xff\xff\xff\xff",
        }) ++ @import("fuzz_corpus").cert_der_check.*),
    });
}

test "every saved input of the cert_der_check fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").cert_der_check, cert_der_check_buffer_bytes);
}

/// The most bytes of an input that `fuzzCertificate` reads. A saved input past it
/// reads as empty.
const cert_der_check_buffer_bytes = 4096;

fn fuzzCertificate(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [cert_der_check_buffer_bytes]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    try expectParsesWhenFits(bytes);
}

fn appendTestTlv(out: *std.ArrayList(u8), alloc: std.mem.Allocator, tag: u8, body: []const u8) !void {
    try out.append(alloc, tag);
    if (body.len < 0x80) {
        try out.append(alloc, @intCast(body.len));
    } else if (body.len <= 0xff) {
        try out.appendSlice(alloc, &.{ 0x81, @intCast(body.len) });
    } else {
        try out.appendSlice(alloc, &.{ 0x82, @intCast((body.len >> 8) & 0xff), @intCast(body.len & 0xff) });
    }
    try out.appendSlice(alloc, body);
}

fn wrapTestTlv(alloc: std.mem.Allocator, tag: u8, body: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try appendTestTlv(&out, alloc, tag, body);
    return out.toOwnedSlice(alloc);
}

fn appendTls12Record(out: *std.ArrayList(u8), alloc: std.mem.Allocator, hs_type: u8, body: []const u8) !void {
    const hs_len = 4 + body.len;
    try out.appendSlice(alloc, &.{
        0x16,
        0x03,
        0x03,
        @intCast((hs_len >> 8) & 0xff),
        @intCast(hs_len & 0xff),
        hs_type,
        @intCast((body.len >> 16) & 0xff),
        @intCast((body.len >> 8) & 0xff),
        @intCast(body.len & 0xff),
    });
    try out.appendSlice(alloc, body);
}

fn buildMinimalTestCert(alloc: std.mem.Allocator, pub_key_oid: []const u8, pub_key_tlv: []const u8, san_value: ?[]const u8) ![]u8 {
    var alg_body: std.ArrayList(u8) = .empty;
    defer alg_body.deinit(alloc);
    try appendTestTlv(&alg_body, alloc, 0x06, "\x2a\x86\x48\x86\xf7\x0d\x01\x01\x0b");
    const alg = try wrapTestTlv(alloc, 0x30, alg_body.items);
    defer alloc.free(alg);

    var spki_alg_body: std.ArrayList(u8) = .empty;
    defer spki_alg_body.deinit(alloc);
    try appendTestTlv(&spki_alg_body, alloc, 0x06, pub_key_oid);
    var spki_body: std.ArrayList(u8) = .empty;
    defer spki_body.deinit(alloc);
    try appendTestTlv(&spki_body, alloc, 0x30, spki_alg_body.items);
    try spki_body.appendSlice(alloc, pub_key_tlv);
    const spki = try wrapTestTlv(alloc, 0x30, spki_body.items);
    defer alloc.free(spki);

    var validity_body: std.ArrayList(u8) = .empty;
    defer validity_body.deinit(alloc);
    try appendTestTlv(&validity_body, alloc, 0x17, "260101000000Z");
    try appendTestTlv(&validity_body, alloc, 0x17, "360101000000Z");
    const validity = try wrapTestTlv(alloc, 0x30, validity_body.items);
    defer alloc.free(validity);

    var tbs_body: std.ArrayList(u8) = .empty;
    defer tbs_body.deinit(alloc);
    try appendTestTlv(&tbs_body, alloc, 0xa0, "\x02\x01\x02");
    try appendTestTlv(&tbs_body, alloc, 0x02, "\x01");
    try tbs_body.appendSlice(alloc, alg);
    try appendTestTlv(&tbs_body, alloc, 0x30, "");
    try tbs_body.appendSlice(alloc, validity);
    try appendTestTlv(&tbs_body, alloc, 0x30, "");
    try tbs_body.appendSlice(alloc, spki);
    if (san_value) |san| {
        var ext_body: std.ArrayList(u8) = .empty;
        defer ext_body.deinit(alloc);
        try appendTestTlv(&ext_body, alloc, 0x06, "\x55\x1d\x11");
        try appendTestTlv(&ext_body, alloc, 0x04, san);
        const ext = try wrapTestTlv(alloc, 0x30, ext_body.items);
        defer alloc.free(ext);
        const seq = try wrapTestTlv(alloc, 0x30, ext);
        defer alloc.free(seq);
        try appendTestTlv(&tbs_body, alloc, 0xa3, seq);
    }

    var cert_body: std.ArrayList(u8) = .empty;
    defer cert_body.deinit(alloc);
    try appendTestTlv(&cert_body, alloc, 0x30, tbs_body.items);
    try cert_body.appendSlice(alloc, alg);
    try cert_body.appendSlice(alloc, "\x03\x02\x00\x01");
    return wrapTestTlv(alloc, 0x30, cert_body.items);
}

fn runInMemoryTls12(
    alloc: std.mem.Allocator,
    server_records: []const u8,
    bundle: *Certificate.Bundle,
    host: @FieldType(std.crypto.tls.Client.Options, "host"),
    now_sec: i64,
) anyerror!void {
    const min_len = std.crypto.tls.Client.min_buffer_len;
    const in_buf = try alloc.alloc(u8, min_len);
    defer alloc.free(in_buf);
    @memcpy(in_buf[0..server_records.len], server_records);
    var reader: std.Io.Reader = .fixed(in_buf);
    reader.end = server_records.len;

    const out_buf = try alloc.alloc(u8, min_len);
    defer alloc.free(out_buf);
    var writer: std.Io.Writer = .fixed(out_buf);

    const tls_read = try alloc.alloc(u8, min_len);
    defer alloc.free(tls_read);
    const tls_write = try alloc.alloc(u8, min_len);
    defer alloc.free(tls_write);

    var entropy: [std.crypto.tls.Client.Options.entropy_len]u8 = @splat(0x42);
    var lock: std.Io.RwLock = .init;
    _ = try std.crypto.tls.Client.init(&reader, &writer, .{
        .host = host,
        .ca = .{ .bundle = .{ .gpa = alloc, .io = std.testing.io, .lock = &lock, .bundle = bundle } },
        .read_buffer = tls_read,
        .write_buffer = tls_write,
        .entropy = &entropy,
        .realtime_now = .{ .nanoseconds = @as(i96, now_sec) * std.time.ns_per_s },
    });
}

test "std_cert_der_bounds: std DER parser, bit string, SAN, RSA key, and Bundle reject out-of-range inputs" {
    const alloc = std.testing.allocator;
    const bad_elements = [_][]const u8{
        "",
        "\x30",
        "\x30\x05\x01",
        "\x30\x80",
        "\x30\x81",
        "\x30\x82\x01\x00",
        "\x30\x84\xff\xff\xff\xff",
        "\x30\x85\x00\x00\x00\x00\x01",
    };
    for (bad_elements) |input| {
        try std.testing.expectError(error.CertificateFieldHasInvalidLength, Element.parse(input, 0));
    }
    try std.testing.expectError(error.CertificateFieldHasInvalidLength, Element.parse("\x30\x00", std.math.maxInt(u32)));
    try std.testing.expectError(error.CertificateFieldHasInvalidLength, Element.parse("\x30\x00", 2));

    const empty_bs: Certificate = .{ .buffer = "\x03\x00", .index = 0 };
    const bs_elem = try Element.parse(empty_bs.buffer, 0);
    try std.testing.expectError(error.CertificateHasInvalidBitString, Certificate.parseBitString(empty_bs, bs_elem));
    try std.testing.expectError(error.CertificateHasInvalidBitString, Certificate.parseBitString(empty_bs, .{
        .identifier = bs_elem.identifier,
        .slice = .{ .start = 1, .end = 99 },
    }));

    // Every prefix of valid EC and RSA certificates must return an error without panicking.
    for ([_][]const u8{ test_ca_base64, test_rsa_ca_base64 }) |b64| {
        const der = try decodeBase64(alloc, b64);
        defer alloc.free(der);
        for (0..der.len) |prefix_len| {
            if (Certificate.parse(.{ .buffer = der[0..prefix_len], .index = 0 })) |_| {
                return error.TestUnexpectedResult;
            } else |_| {}
        }
    }

    // Truncated RSA public key DER (used for both rsaEncryption and rsassa_pss).
    for ([_][]const u8{ "", "\x30", "\x30\x03\x02\x05", "\x30\x04\x02\x01\x01\x02" }) |key| {
        try std.testing.expectError(error.CertificateFieldHasInvalidLength, Certificate.rsa.PublicKey.parseDer(key));
    }

    // Truncated SAN DER inside a parsed certificate.
    const rsa_oid = "\x2a\x86\x48\x86\xf7\x0d\x01\x01\x01";
    const san_cert = try buildMinimalTestCert(alloc, rsa_oid, "\x03\x02\x00\x01", "\x30\x82\x00\x20");
    defer alloc.free(san_cert);
    const parsed_san = try Certificate.parse(.{ .buffer = san_cert, .index = 0 });
    try std.testing.expectError(error.CertificateFieldHasInvalidLength, parsed_san.verifyHostName("example.test"));

    // Bundle.parseCert rejects truncated DER without panicking.
    var bundle: Certificate.Bundle = .empty;
    defer bundle.deinit(alloc);
    try bundle.bytes.appendSlice(alloc, "\x30\x82\x01\x00");
    try std.testing.expectError(error.CertificateFieldHasInvalidLength, bundle.parseCert(alloc, 0, 1798300000));
}

test "std_cert_der_bounds: TLS 1.2 handshake rejects malformed peer DER and mismatched RSA signature lengths" {
    const alloc = std.testing.allocator;
    const rsa_ca = try testRsaCaDer(alloc);
    defer alloc.free(rsa_ca);
    const parsed_ca = try Certificate.parse(.{ .buffer = rsa_ca, .index = 0 });
    const now_sec: i64 = @intCast(parsed_ca.validity.not_before);

    var bundle: Certificate.Bundle = .empty;
    defer bundle.deinit(alloc);
    try bundle.bytes.appendSlice(alloc, rsa_ca);
    try bundle.parseCert(alloc, 0, now_sec);

    const pss_oid = "\x2a\x86\x48\x86\xf7\x0d\x01\x01\x0a";
    const bad_pss_cert = try buildMinimalTestCert(alloc, pss_oid, "\x03\x05\x00\x30\x82\x00\x20", null);
    defer alloc.free(bad_pss_cert);

    const rsa_oid = "\x2a\x86\x48\x86\xf7\x0d\x01\x01\x01";
    const bad_san_cert = try buildMinimalTestCert(alloc, rsa_oid, "\x03\x02\x00\x01", "\x30\x82\x00\x20");
    defer alloc.free(bad_san_cert);

    const server_hello = [_]u8{ 0x03, 0x03 } ++ @as([32]u8, @splat(0x11)) ++ [_]u8{ 0x00, 0xc0, 0x2f, 0x00 };

    const appendCert = struct {
        fn call(out: *std.ArrayList(u8), a: std.mem.Allocator, der: []const u8) !void {
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(a);
            const total = 3 + der.len;
            try body.appendSlice(a, &.{
                @intCast((total >> 16) & 0xff),
                @intCast((total >> 8) & 0xff),
                @intCast(total & 0xff),
                @intCast((der.len >> 16) & 0xff),
                @intCast((der.len >> 8) & 0xff),
                @intCast(der.len & 0xff),
            });
            try body.appendSlice(a, der);
            try appendTls12Record(out, a, 0x0b, body.items);
        }
    }.call;

    const appendSke = struct {
        fn call(out: *std.ArrayList(u8), a: std.mem.Allocator, scheme: [2]u8, sig_len: usize) !void {
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(a);
            try body.appendSlice(a, &.{ 0x03, 0x00, 0x1d, 32 });
            try body.appendNTimes(a, 0x22, 32);
            try body.appendSlice(a, &scheme);
            try body.appendSlice(a, &.{ @intCast((sig_len >> 8) & 0xff), @intCast(sig_len & 0xff) });
            try body.appendNTimes(a, 0x41, sig_len);
            try appendTls12Record(out, a, 0x0c, body.items);
        }
    }.call;

    // 1. Truncated and empty remote peer certificates.
    for ([_][]const u8{ "", "\x30\x82\x01\x00" }) |der| {
        var wire: std.ArrayList(u8) = .empty;
        defer wire.deinit(alloc);
        try appendTls12Record(&wire, alloc, 0x02, &server_hello);
        try appendCert(&wire, alloc, der);
        try std.testing.expectError(error.CertificateFieldHasInvalidLength, runInMemoryTls12(alloc, wire.items, &bundle, .no_verification, now_sec));
    }

    // 2. Truncated SAN DER checked on explicit host.
    {
        var wire: std.ArrayList(u8) = .empty;
        defer wire.deinit(alloc);
        try appendTls12Record(&wire, alloc, 0x02, &server_hello);
        try appendCert(&wire, alloc, bad_san_cert);
        try std.testing.expectError(error.CertificateFieldHasInvalidLength, runInMemoryTls12(alloc, wire.items, &bundle, .{ .explicit = "example.test" }, now_sec));
    }

    // 3. Truncated rsassa_pss key DER during verifySignature (self-signed mode skips anchor lookup).
    {
        var wire: std.ArrayList(u8) = .empty;
        defer wire.deinit(alloc);
        try appendTls12Record(&wire, alloc, 0x02, &server_hello);
        try appendCert(&wire, alloc, bad_pss_cert);
        try appendSke(&wire, alloc, .{ 0x08, 0x09 }, 256); // rsa_pss_pss_sha256
        const min_len = std.crypto.tls.Client.min_buffer_len;
        const in_buf = try alloc.alloc(u8, min_len);
        defer alloc.free(in_buf);
        @memcpy(in_buf[0..wire.items.len], wire.items);
        var reader: std.Io.Reader = .fixed(in_buf);
        reader.end = wire.items.len;
        const out_buf = try alloc.alloc(u8, min_len);
        defer alloc.free(out_buf);
        var writer: std.Io.Writer = .fixed(out_buf);
        const tls_read = try alloc.alloc(u8, min_len);
        defer alloc.free(tls_read);
        const tls_write = try alloc.alloc(u8, min_len);
        defer alloc.free(tls_write);
        var entropy: [std.crypto.tls.Client.Options.entropy_len]u8 = @splat(0x42);
        try std.testing.expectError(error.CertificateFieldHasInvalidLength, std.crypto.tls.Client.init(&reader, &writer, .{
            .host = .no_verification,
            .ca = .no_verification,
            .read_buffer = tls_read,
            .write_buffer = tls_write,
            .entropy = &entropy,
            .realtime_now = .{ .nanoseconds = @as(i96, now_sec) * std.time.ns_per_s },
        }));
    }

    // 4. Oversized and undersized RSA signatures in ServerKeyExchange (2048-bit key expects 256 bytes).
    for ([_]usize{ 0, 100, 255, 257, 500, 4096 }) |sig_len| {
        var wire: std.ArrayList(u8) = .empty;
        defer wire.deinit(alloc);
        try appendTls12Record(&wire, alloc, 0x02, &server_hello);
        try appendCert(&wire, alloc, rsa_ca);
        try appendSke(&wire, alloc, .{ 0x04, 0x01 }, sig_len);
        try appendTls12Record(&wire, alloc, 0x0e, "");
        try std.testing.expectError(error.InvalidEncoding, runInMemoryTls12(alloc, wire.items, &bundle, .no_verification, now_sec));
    }

    // 5. Duplicate Certificate handshake messages are rejected in both .certificate and .trust_chain_established states.
    for ([_]bool{ false, true }) |send_valid_first| {
        var wire: std.ArrayList(u8) = .empty;
        defer wire.deinit(alloc);
        try appendTls12Record(&wire, alloc, 0x02, &server_hello);
        if (send_valid_first) try appendCert(&wire, alloc, rsa_ca) else try appendTls12Record(&wire, alloc, 0x0b, "\x00\x00\x00");
        try appendCert(&wire, alloc, rsa_ca);
        try std.testing.expectError(error.TlsUnexpectedMessage, runInMemoryTls12(alloc, wire.items, &bundle, .no_verification, now_sec));
    }
}

test "std_cert_der_bounds: fixed-seed mutations never panic std Certificate parsers" {
    const alloc = std.testing.allocator;
    const seeds = [_][]const u8{
        try testCaDer(alloc),
        try testRsaCaDer(alloc),
    };
    defer for (seeds) |s| alloc.free(s);

    var prng = std.Random.DefaultPrng.init(0x20261226);
    const rand = prng.random();
    var scratch: [1024]u8 = undefined;

    for (0..1000) |_| {
        const base = seeds[rand.uintLessThan(usize, seeds.len)];
        const len = rand.uintAtMost(usize, @min(base.len, scratch.len));
        @memcpy(scratch[0..len], base[0..len]);
        const flips = rand.uintLessThan(usize, 6);
        for (0..flips) |_| {
            if (len > 0) scratch[rand.uintLessThan(usize, len)] = rand.int(u8);
        }
        const bytes = scratch[0..len];
        exerciseStdDerParsers(bytes);
    }
}

const std_cert_der_bounds_buffer_bytes = 4096;

test "std_cert_der_bounds: std Certificate parsers handle arbitrary bytes without crashing" {
    try std.testing.fuzz({}, fuzzStdCertDerBounds, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x30",
            "\x30\x80",
            "\x30\x82\x01\x00",
            "\x30\x84\xff\xff\xff\xff",
            "\x03\x00",
        }) ++ @import("fuzz_corpus").std_cert_der_bounds.*),
    });
}

test "std_cert_der_bounds: saved fuzz inputs fit within the fuzz buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").std_cert_der_bounds, std_cert_der_bounds_buffer_bytes);
}

fn fuzzStdCertDerBounds(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [std_cert_der_bounds_buffer_bytes]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    exerciseStdDerParsers(bytes);
}

fn exerciseStdDerParsers(bytes: []const u8) void {
    _ = Element.parse(bytes, 0) catch {}; // Fuzz target checks crash-freedom; refusal is expected on malformed DER.
    _ = Certificate.rsa.PublicKey.parseDer(bytes) catch {}; // Fuzz target checks crash-freedom; refusal is expected on malformed DER.
    if (Certificate.parse(.{ .buffer = bytes, .index = 0 })) |parsed| {
        _ = parsed.verifyHostName("example.test") catch {}; // Hostname mismatch or malformed SAN is an expected refusal.
        _ = parsed.verifyHostName("127.0.0.1") catch {}; // Hostname mismatch or malformed SAN is an expected refusal.
        if (parsed.pub_key_algo == .rsaEncryption or parsed.pub_key_algo == .rsassa_pss) {
            _ = Certificate.rsa.PublicKey.parseDer(parsed.pubKey()) catch {}; // Malformed RSA key is an expected refusal.
        }
    } else |_| {} // Malformed certificate DER is an expected refusal.
}

const PssTest = struct {
    const Pss = Certificate.rsa.PSSSignature;
    const Event = Pss.PssTraceEvent;
    const Mod = std.crypto.ff.Modulus(2048);

    // Synthetic test-only RSA-2048 parameters (e = 65537), never used outside unit tests.
    const n_hex =
        "ada4a89910636ea8b231236e901608ca98e96fb23d1aed0340d91fe90346f1da" ++
        "18b431a88bf2ca6a87d8916e1ef7d720d972e9775be9d3462206c3442ca214be" ++
        "c5b7df976b308e74a2c2f3d64e762b5bb57d9942448de3ee2431c6723b9fcd91" ++
        "00284043f1b9d3ccbcebcf2c68c97d2ab12318ea21854d42ecc6d00e1593da59" ++
        "74ba5197f476c492f75adf91d2493f2df361b4caac1707141d39821a519140a3" ++
        "21a4d271cfc4a7e491d0d02b748a0be8d8b5b21c965dcc4ff94a69e5aed86c1b" ++
        "791d59fda297871a98cfbf365e6592eb7d726ed6b6c654e2d063c32bf852576f" ++
        "ef66e7b2fb88d90801260808594a8201c51353ec952356eca62ec718261173dd";
    const d_hex =
        "5381cbf92c89fd1650f7d3b7e0c050030acdbcc345a2b4d82b30202a01c2f51d" ++
        "b362b93cfaecccceb5bcff97ab79fa7218512c9913d15c232ecafcce44febfa6" ++
        "4d54d3c930a9fde076c3f5db1b09b66958db69c096527c8ab2ca634add84c92a" ++
        "121ec96543936019e6c32af38b035758182f2e54aec13a3a54bf7a2043dd4294" ++
        "96d49e9b950db92e721823dc022f2a0dade24e67ed0dc225709dc29c39e1c7f7" ++
        "9c9f6dcc2af94fd3477c6d4a85f29eb563d1ff3ea2f995de44d230b2af925a2e" ++
        "b0651dd8d4f63008905f512bdececc39a555870e319b12747da7c710efc26ee5" ++
        "f3220f84bf08c44fd2b52555b8f4189fc154f2a9d211d14c82771aeda03c4deb";

    const TraceBuf = struct {
        items: [8]Event = undefined,
        len: usize = 0,
        prev_buf: ?*TraceBuf = null,
        prev_hook: ?*const fn (Event) void = null,
        threadlocal var active: ?*TraceBuf = null;

        fn record(ev: Event) void {
            const buf = active orelse return;
            if (buf.len < buf.items.len) buf.items[buf.len] = ev;
            buf.len += 1;
        }

        fn begin(self: *TraceBuf) void {
            self.prev_buf = active;
            active = self;
            self.prev_hook = Pss.setPssTraceHookForTest(&record);
        }

        fn end(self: *TraceBuf) void {
            _ = Pss.setPssTraceHookForTest(self.prev_hook);
            active = self.prev_buf;
        }

        fn expect(self: *const TraceBuf, ps_len: usize, want: []const Event.Kind) !void {
            try std.testing.expectEqual(want.len, self.len);
            for (want, self.items[0..self.len]) |kind, ev| {
                try std.testing.expectEqual(@as(u8, 1), ev.v);
                try std.testing.expectEqual(ps_len, ev.ps_len);
                try std.testing.expectEqual(kind, ev.kind);
            }
        }
    };

    const k_ok = [_]Event.Kind{ .pss_padding_check, .pss_padding_ok, .pss_verified };
    const k_rej = [_]Event.Kind{ .pss_padding_check, .pss_padding_rejected };
    const k_sep = [_]Event.Kind{ .pss_padding_check, .pss_padding_ok, .pss_separator_rejected };
    const k_dig = [_]Event.Kind{ .pss_padding_check, .pss_padding_ok, .pss_digest_rejected };

    fn hex256(hex: []const u8) [256]u8 {
        var out: [256]u8 = undefined;
        _ = std.fmt.hexToBytes(&out, hex) catch unreachable;
        return out;
    }

    fn encode(comptime H: type, msg: []const u8, salt: [H.digest_length]u8) [256]u8 {
        const hl = H.digest_length;
        const dl = 256 - hl - 1;
        var mp: [8 + hl * 2]u8 = @splat(0);
        H.hash(msg, mp[8..][0..hl], .{});
        @memcpy(mp[8 + hl ..], &salt);
        var em: [256]u8 = undefined;
        H.hash(&mp, em[dl..][0..hl], .{});
        var mb: [hl + 4]u8 = undefined;
        @memcpy(mb[0..hl], em[dl..][0..hl]);
        var dig: [hl]u8 = undefined;
        var ctr: u32 = 0;
        var i: usize = 0;
        while (i < dl) : (ctr += 1) {
            std.mem.writeInt(u32, mb[hl..][0..4], ctr, .big);
            H.hash(&mb, &dig, .{});
            const take = @min(hl, dl - i);
            @memcpy(em[i..][0..take], dig[0..take]);
            i += take;
        }
        em[dl - hl - 1] ^= 0x01;
        for (0..hl) |j| em[dl - hl + j] ^= salt[j];
        em[0] &= 0x7f;
        em[255] = 0xbc;
        return em;
    }

    fn check(comptime H: type, trace: *TraceBuf, mod: Mod, d: []const u8, key: Certificate.rsa.PublicKey, base: [256]u8, flip: ?struct { usize, u8 }, msg: []const u8, ps_len: usize, want: []const Event.Kind) !void {
        var em = base;
        if (flip) |f| em[f[0]] ^= f[1];
        var sig: [256]u8 = undefined;
        try (try mod.powWithEncodedPublicExponent(try Mod.Fe.fromBytes(mod, &em, .big), d, .big)).toBytes(&sig, .big);
        trace.len = 0;
        if (want.len == 3 and want[2] == .pss_verified) {
            try Pss.verify(256, &sig, msg, key, H);
        } else {
            try std.testing.expectError(error.InvalidSignature, Pss.verify(256, &sig, msg, key, H));
        }
        try trace.expect(ps_len, want);
    }
};

test "std_rsa_pss: PSSSignature verifies valid encodings and rejects non-zero padding bytes" {
    const n = PssTest.hex256(PssTest.n_hex);
    const d = PssTest.hex256(PssTest.d_hex);
    const mod = try PssTest.Mod.fromBytes(&n, .big);
    const key = try Certificate.rsa.PublicKey.fromBytes(&.{ 1, 0, 1 }, &n);
    var trace: PssTest.TraceBuf = .{};
    trace.begin();
    defer trace.end();

    const Sha256 = std.crypto.hash.sha2.Sha256;
    const msg = "fx-pss-padding-check";
    const base_em = PssTest.encode(Sha256, msg, @splat(0x5a));
    try PssTest.check(Sha256, &trace, mod, &d, key, base_em, null, msg, 190, &PssTest.k_ok);
    for (0..190) |pos| {
        try PssTest.check(Sha256, &trace, mod, &d, key, base_em, .{ pos, 0x01 }, msg, 190, &PssTest.k_rej);
    }
    const extra = [_]struct { usize, u8, []const PssTest.Event.Kind }{
        .{ 0, 0x40, &PssTest.k_rej },
        .{ 188, 0x80, &PssTest.k_rej },
        .{ 255, 0x01, &.{} },
        .{ 190, 0x01, &PssTest.k_sep },
    };
    for (extra) |c| try PssTest.check(Sha256, &trace, mod, &d, key, base_em, .{ c[0], c[1] }, msg, 190, c[2]);
    try PssTest.check(Sha256, &trace, mod, &d, key, base_em, null, "other-msg", 190, &PssTest.k_dig);

    inline for (.{ .{ std.crypto.hash.sha2.Sha384, 158 }, .{ std.crypto.hash.sha2.Sha512, 126 } }) |spec| {
        const em0 = PssTest.encode(spec[0], msg, @splat(0x33));
        try PssTest.check(spec[0], &trace, mod, &d, key, em0, null, msg, spec[1], &PssTest.k_ok);
        for ([_]usize{ 0, spec[1] - 2, spec[1] - 1 }) |pos| {
            try PssTest.check(spec[0], &trace, mod, &d, key, em0, .{ pos, 0x01 }, msg, spec[1], &PssTest.k_rej);
        }
    }
}

test "std_rsa_pss: fixed-seed randomized non-zero padding bytes are rejected" {
    const n = PssTest.hex256(PssTest.n_hex);
    const d = PssTest.hex256(PssTest.d_hex);
    const mod = try PssTest.Mod.fromBytes(&n, .big);
    const key = try Certificate.rsa.PublicKey.fromBytes(&.{ 1, 0, 1 }, &n);
    var trace: PssTest.TraceBuf = .{};
    trace.begin();
    defer trace.end();

    const Sha256 = std.crypto.hash.sha2.Sha256;
    const msg = "fx-pss-padding-check";
    const base_em = PssTest.encode(Sha256, msg, @splat(0x5a));
    var prng = std.Random.DefaultPrng.init(0x20261228);
    const rand = prng.random();
    for (0..32) |_| {
        var em = base_em;
        for (0..rand.intRangeAtMost(usize, 1, 4)) |_| {
            const pos = rand.uintLessThan(usize, 190);
            em[pos] ^= rand.intRangeAtMost(u8, 1, if (pos == 0) 0x7f else 0xff);
        }
        if (std.mem.eql(u8, &em, &base_em)) em[1] ^= 0x01;
        try PssTest.check(Sha256, &trace, mod, &d, key, em, null, msg, 190, &PssTest.k_rej);
    }
}

const RsaMinBitsTest = struct {
    const Event = Certificate.rsa.KeySizeTraceEvent;
    const Want = struct { Event.Stage, Event.Kind, usize };

    // Synthetic test-only self-signed RSA-1024 public certificate (no private key).
    const rsa1024_cert_b64 =
        \\MIICCzCCAXSgAwIBAgIUKAy8akKbzZvb9IpAzuUUwliRsOswDQYJKoZIhvcNAQELBQAwHzEdMBsG
        \\A1UEAwwUZnggcnNhMTAyNCB1bml0IHRlc3QwIBcNMjYxMjI4MjExNDQxWhgPMjEyNjEyMDQyMTE0
        \\NDFaMB8xHTAbBgNVBAMMFGZ4IHJzYTEwMjQgdW5pdCB0ZXN0MIGfMA0GCSqGSIb3DQEBAQUAA4GN
        \\ADCBiQKBgQDQgoqfy34rP50+/i6ibZxbVZpavzD5L2k7lhSo0adB9LkS24q+aJ73F43jCm5SebL0
        \\V/YHuMQAjSqWWdZ9/qEhO8g2pOwJlQSzk2oG2AosQCcuYWViXhEca4b04k7w4ee1Zn5YZoadOzrX
        \\ERdsUR1U8Cf6JOP0tnfMoc1QfiOVmQIDAQABo0IwQDAdBgNVHQ4EFgQUNHgT1UkMJxjJ9rPwuxeO
        \\xMhmodMwDwYDVR0TAQH/BAUwAwEB/zAOBgNVHQ8BAf8EBAMCAoQwDQYJKoZIhvcNAQELBQADgYEA
        \\mlN0UsgZOEAl6zyCtNAXoH+DamLYYcgUddKYEDv8TwN1qsvtRActt7KqcUklVdHX93U1XGmLT39q
        \\NXjuVtDk1XCd7WL2XZT6lvgzfY8JUTaxLm6hvyIHO4DQKOrRnM7wJbtQ0v/ZYC/vAWaYc1bjt01Y
        \\1ghOeG2dHfArzfVxcx4=
    ;

    const TraceBuf = struct {
        items: [8]Event = undefined,
        len: usize = 0,
        prev_buf: ?*TraceBuf = null,
        prev_hook: ?*const fn (Event) void = null,
        threadlocal var active: ?*TraceBuf = null;

        fn record(ev: Event) void {
            const buf = active orelse return;
            if (buf.len < buf.items.len) buf.items[buf.len] = ev;
            buf.len += 1;
        }

        fn begin(self: *TraceBuf) void {
            self.prev_buf = active;
            active = self;
            self.prev_hook = Certificate.rsa.setKeySizeTraceHookForTest(&record);
        }

        fn end(self: *TraceBuf) void {
            _ = Certificate.rsa.setKeySizeTraceHookForTest(self.prev_hook);
            active = self.prev_buf;
        }

        fn expect(self: *const TraceBuf, want: []const Want) !void {
            try std.testing.expectEqual(want.len, self.len);
            for (want, self.items[0..self.len]) |w, ev| {
                try std.testing.expectEqual(@as(u8, 1), ev.v);
                try std.testing.expectEqual(w[0], ev.stage);
                try std.testing.expectEqual(w[1], ev.kind);
                try std.testing.expectEqual(w[2], ev.bits);
            }
        }
    };

    fn makeOddModulus(buf: []u8, bit_len: usize) []u8 {
        const n = (bit_len + 7) / 8;
        const top: u8 = @as(u8, 1) << @intCast((bit_len - 1) % 8);
        buf[0] = (buf[0] & (top - 1)) | top;
        buf[n - 1] |= 1;
        return buf[0..n];
    }

    fn checkModulus(trace: *TraceBuf, modulus: []const u8, bits: usize) !void {
        const e = [_]u8{ 1, 0, 1 };
        trace.len = 0;
        if (bits < 2048) {
            try std.testing.expectError(error.CertificatePublicKeyInvalid, Certificate.rsa.PublicKey.fromBytes(&e, modulus));
            try trace.expect(&.{ .{ .public_key, .rsa_key_size_check, bits }, .{ .public_key, .rsa_key_size_rejected, bits } });
        } else {
            _ = try Certificate.rsa.PublicKey.fromBytes(&e, modulus);
            try trace.expect(&.{ .{ .public_key, .rsa_key_size_check, bits }, .{ .public_key, .rsa_key_size_ok, bits } });
        }
    }
};

test "std_rsa_min_bits: rejects RSA moduli below 2048 bits and accepts 2048 to 4096" {
    const alloc = std.testing.allocator;
    var trace: RsaMinBitsTest.TraceBuf = .{};
    trace.begin();
    defer trace.end();

    var buf: [512]u8 = undefined;
    for ([_]usize{ 512, 1024, 1536, 2040, 2041, 2047, 2048, 3072, 4096 }) |bits| {
        @memset(&buf, 0);
        try RsaMinBitsTest.checkModulus(&trace, RsaMinBitsTest.makeOddModulus(&buf, bits), bits);
    }

    // Left-zero-padded slices must be judged by bit length, not byte length.
    var padded: [1024]u8 = @splat(0);
    padded[1024 - 128] = 0x80;
    padded[1023] = 0x01;
    try RsaMinBitsTest.checkModulus(&trace, &padded, 1024);
    try std.testing.expectEqual(@as(usize, 1024), trace.items[0].modulus_len);
    padded[1024 - 256] = 0x80;
    try RsaMinBitsTest.checkModulus(&trace, &padded, 2048);

    // Unused legacy RSA-1024 roots still load into a bundle, but verifying them fails.
    const der = try decodeBase64(alloc, RsaMinBitsTest.rsa1024_cert_b64);
    defer alloc.free(der);
    const parsed = try Certificate.parse(.{ .buffer = der, .index = 0 });
    const now_sec: i64 = @intCast(parsed.validity.not_before);
    var bundle: Certificate.Bundle = .empty;
    defer bundle.deinit(alloc);
    try bundle.bytes.appendSlice(alloc, der);
    trace.len = 0;
    try bundle.parseCert(alloc, 0, now_sec);
    try trace.expect(&.{});
    try std.testing.expectError(error.CertificateSignatureUnsupportedBitCount, parsed.verify(parsed, now_sec));
    try trace.expect(&.{ .{ .cert_sig, .rsa_key_size_check, 1024 }, .{ .cert_sig, .rsa_key_size_rejected, 1024 } });
}

test "std_rsa_min_bits: fixed-seed modulus bit lengths obey the 2048-bit floor" {
    var trace: RsaMinBitsTest.TraceBuf = .{};
    trace.begin();
    defer trace.end();

    var prng = std.Random.DefaultPrng.init(0x20261228);
    const rand = prng.random();
    var buf: [512]u8 = undefined;
    for (0..500) |_| {
        const bits = rand.intRangeAtMost(usize, 2, 4096);
        rand.bytes(buf[0 .. (bits + 7) / 8]);
        try RsaMinBitsTest.checkModulus(&trace, RsaMinBitsTest.makeOddModulus(&buf, bits), bits);
    }
}

fn checkPssModBitsCase(comptime len: usize, mod: [len]u8, sig: [len]u8, allow_invalid_key: bool) !void {
    const rsa = Certificate.rsa;
    const key = rsa.PublicKey.fromBytes(&.{ 0x01, 0x00, 0x01 }, &mod) catch |err| {
        if (allow_invalid_key and err == error.CertificatePublicKeyInvalid) return;
        return err;
    };
    inline for (.{ std.crypto.hash.sha2.Sha256, std.crypto.hash.sha2.Sha384, std.crypto.hash.sha2.Sha512 }) |Hash| {
        try std.testing.expectError(
            error.InvalidSignature,
            rsa.PSSSignature.concatVerify(len, &sig, &.{"tls-pss"}, key, Hash),
        );
    }
}

test "std_cert_der_bounds: RSA-PSS rejects mod_bits % 8 == 1 keys without panicking" {
    inline for (.{ .{ 384, false }, .{ 512, false }, .{ 256, true } }) |entry| {
        const len = entry[0];
        var mod: [len]u8 = @splat(0);
        mod[0] = 0x01;
        mod[len - 1] = 0x01;
        // sig = 1 decrypts to 1 (em_dec[0] == 0); sig = n - 1 decrypts to n - 1 (em_dec[0] == 1).
        var sig_one: [len]u8 = @splat(0);
        sig_one[len - 1] = 1;
        var sig_neg_one = mod;
        sig_neg_one[len - 1] -= 1;
        try checkPssModBitsCase(len, mod, sig_one, entry[1]);
        try checkPssModBitsCase(len, mod, sig_neg_one, entry[1]);
    }
    var mod_3065: [384]u8 = @splat(0x55);
    mod_3065[0] = 0x01;
    const key_3065 = try Certificate.rsa.PublicKey.fromBytes(&.{ 0x01, 0x00, 0x01 }, &mod_3065);
    const short_sig: [256]u8 = @splat(0);
    try std.testing.expectError(
        error.InvalidSignature,
        Certificate.rsa.PSSSignature.concatVerify(256, &short_sig, &.{"x"}, key_3065, std.crypto.hash.sha2.Sha256),
    );
}

test "std_cert_der_bounds: fixed-seed RSA-PSS signatures across modulus widths never panic" {
    var prng = std.Random.DefaultPrng.init(0x20261229);
    const rand = prng.random();
    inline for (.{ .{ 256, true }, .{ 384, false }, .{ 512, false } }) |entry| {
        const len = entry[0];
        for ([_]u8{ 0x01, 0x02, 0x80, 0xff }) |first| {
            for (0..4) |_| {
                var mod: [len]u8 = undefined;
                var sig: [len]u8 = undefined;
                rand.bytes(&mod);
                rand.bytes(&sig);
                mod[0] = first;
                mod[len - 1] |= 1;
                sig[0] = if (first == 0x01) 0x00 else rand.uintLessThan(u8, first);
                try checkPssModBitsCase(len, mod, sig, entry[1]);
            }
        }
    }
}
