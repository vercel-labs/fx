//! Bounds-checked X.509 extension constraints for TLS certificate chains.
//!
//! `build_std_tls.zig` copies this file into the patched Zig standard library
//! as `std/crypto/Certificate/chain_check.zig`, so production TLS handshakes
//! and unit/fuzz tests compile the same source.
//!
//! Checks `basicConstraints`, `keyUsage`, `extKeyUsage`, and `pathLenConstraint`
//! per RFC 5280 for server authentication. Other extensions (including
//! `nameConstraints` and unrecognized critical extensions) are left untouched
//! here and handled in a separate change.
const std = @import("std");

/// Upper bound on server-sent certificates inspected before reaching a trust
/// anchor. Prevents unbounded loops over self-issued intermediates.
pub const max_chain_certs: usize = 16;

pub const Error = error{
    InvalidCertificate,
    NotCertificateAuthority,
    KeyUsageNotAllowed,
    PathLengthExceeded,
    ExtendedKeyUsageNotAllowed,
};

const tag_boolean: u8 = 0x01;
const tag_integer: u8 = 0x02;
const tag_bit_string: u8 = 0x03;
const tag_octet_string: u8 = 0x04;
const tag_oid: u8 = 0x06;
const tag_sequence: u8 = 0x30;
const tag_version_explicit: u8 = 0xa0;
const tag_issuer_unique_id: u8 = 0x81;
const tag_subject_unique_id: u8 = 0x82;
const tag_extensions_explicit: u8 = 0xa3;

const oid_key_usage = [_]u8{ 0x55, 0x1d, 0x0f };
const oid_basic_constraints = [_]u8{ 0x55, 0x1d, 0x13 };
const oid_ext_key_usage = [_]u8{ 0x55, 0x1d, 0x25 };
const oid_eku_server_auth = [_]u8{ 0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01 };
const oid_eku_any = [_]u8{ 0x55, 0x1d, 0x25, 0x00 };

const ku_digital_signature: u8 = 0x80;
const ku_key_encipherment: u8 = 0x20;
const ku_key_cert_sign: u8 = 0x04;

const BasicConstraints = struct {
    is_ca: bool = false,
    path_len: ?u64 = null,
};

const Constraints = struct {
    basic_constraints: ?BasicConstraints = null,
    key_usage_bits: ?u8 = null,
    has_eku: bool = false,
    eku_allows_server_auth: bool = false,
};

const Element = struct {
    tag: u8,
    start: usize,
    end: usize,
};

/// Returns the outer DER element starting at `index` inside `bytes`, or null
/// when the header, length, or content does not fit within `bytes`.
pub fn outerSlice(bytes: []const u8, index: u32) ?[]const u8 {
    const start: usize = index;
    const elem = readElement(bytes, start, bytes.len) catch return null;
    return bytes[start..elem.end];
}

/// Checks a TLS server leaf certificate. `allow_key_encipherment` permits RSA
/// `keyEncipherment` alongside `digitalSignature` when `keyUsage` is present.
pub fn checkLeaf(der: []const u8, allow_key_encipherment: bool) Error!void {
    const c = try parseConstraints(der);
    if (c.key_usage_bits) |bits| {
        const allowed = ku_digital_signature | if (allow_key_encipherment) ku_key_encipherment else @as(u8, 0);
        if ((bits & allowed) == 0) return error.KeyUsageNotAllowed;
    }
    if (c.has_eku and !c.eku_allows_server_auth) return error.ExtendedKeyUsageNotAllowed;
}

/// Checks an intermediate CA certificate that has `subordinate_intermediates`
/// non-self-issued intermediate CAs strictly below it in the path.
pub fn checkIntermediate(der: []const u8, subordinate_intermediates: usize) Error!void {
    const c = try parseConstraints(der);
    const bc = c.basic_constraints orelse return error.NotCertificateAuthority;
    if (!bc.is_ca) return error.NotCertificateAuthority;
    if (bc.path_len) |limit| {
        if (subordinate_intermediates > limit) return error.PathLengthExceeded;
    }
    if (c.key_usage_bits) |bits| {
        if ((bits & ku_key_cert_sign) == 0) return error.KeyUsageNotAllowed;
    }
    if (c.has_eku and !c.eku_allows_server_auth) return error.ExtendedKeyUsageNotAllowed;
}

/// Checks a trust anchor issuing a distinct certificate, with
/// `subordinate_intermediates` non-self-issued intermediate CAs below it.
/// Absent `basicConstraints` or `keyUsage` is permitted for legacy roots, while
/// present constraints are still enforced.
pub fn checkTrustAnchor(der: []const u8, subordinate_intermediates: usize) Error!void {
    const c = try parseConstraints(der);
    if (c.basic_constraints) |bc| {
        if (!bc.is_ca) return error.NotCertificateAuthority;
        if (bc.path_len) |limit| {
            if (subordinate_intermediates > limit) return error.PathLengthExceeded;
        }
    }
    if (c.key_usage_bits) |bits| {
        if ((bits & ku_key_cert_sign) == 0) return error.KeyUsageNotAllowed;
    }
    if (c.has_eku and !c.eku_allows_server_auth) return error.ExtendedKeyUsageNotAllowed;
}

fn parseConstraints(der: []const u8) Error!Constraints {
    const certificate = try readTagged(der, 0, der.len, tag_sequence);
    if (certificate.end != der.len) return error.InvalidCertificate;

    const tbs = try readTagged(der, certificate.start, certificate.end, tag_sequence);
    const first = try readElement(der, tbs.start, tbs.end);

    var version: u8 = 0;
    const serial = if (first.tag == tag_version_explicit) blk: {
        const ver_bytes = der[first.start..first.end];
        if (ver_bytes.len != 3 or ver_bytes[0] != tag_integer or ver_bytes[1] != 1 or ver_bytes[2] > 2) {
            return error.InvalidCertificate;
        }
        version = ver_bytes[2];
        break :blk try readTagged(der, first.end, tbs.end, tag_integer);
    } else blk: {
        if (first.tag != tag_integer) return error.InvalidCertificate;
        break :blk first;
    };

    const signature = try readTagged(der, serial.end, tbs.end, tag_sequence);
    const issuer = try readTagged(der, signature.end, tbs.end, tag_sequence);
    const validity = try readTagged(der, issuer.end, tbs.end, tag_sequence);
    const subject = try readTagged(der, validity.end, tbs.end, tag_sequence);
    const spki = try readTagged(der, subject.end, tbs.end, tag_sequence);

    var pos = spki.end;
    if (version == 0) {
        if (pos != tbs.end) return error.InvalidCertificate;
        return .{};
    }

    if (pos < tbs.end and der[pos] == tag_issuer_unique_id) {
        const uid = try readElement(der, pos, tbs.end);
        pos = uid.end;
    }
    if (pos < tbs.end and der[pos] == tag_subject_unique_id) {
        const uid = try readElement(der, pos, tbs.end);
        pos = uid.end;
    }
    if (pos == tbs.end) return .{};

    if (version < 2) return error.InvalidCertificate;
    const outer_ext = try readTagged(der, pos, tbs.end, tag_extensions_explicit);
    if (outer_ext.end != tbs.end) return error.InvalidCertificate;

    const extensions = try readTagged(der, outer_ext.start, outer_ext.end, tag_sequence);
    if (extensions.end != outer_ext.end) return error.InvalidCertificate;

    var out: Constraints = .{};
    var ext_pos = extensions.start;
    while (ext_pos < extensions.end) {
        const ext = try readTagged(der, ext_pos, extensions.end, tag_sequence);
        ext_pos = ext.end;

        const oid_elem = try readTagged(der, ext.start, ext.end, tag_oid);
        const oid = der[oid_elem.start..oid_elem.end];

        var val_pos = oid_elem.end;
        const next_elem = try readElement(der, val_pos, ext.end);
        const value_elem = if (next_elem.tag == tag_boolean) blk: {
            if (next_elem.end - next_elem.start != 1) return error.InvalidCertificate;
            val_pos = next_elem.end;
            break :blk try readTagged(der, val_pos, ext.end, tag_octet_string);
        } else blk: {
            if (next_elem.tag != tag_octet_string) return error.InvalidCertificate;
            break :blk next_elem;
        };
        if (value_elem.end != ext.end) return error.InvalidCertificate;
        const value = der[value_elem.start..value_elem.end];

        if (std.mem.eql(u8, oid, &oid_basic_constraints)) {
            if (out.basic_constraints != null) return error.InvalidCertificate;
            out.basic_constraints = try parseBasicConstraints(value);
        } else if (std.mem.eql(u8, oid, &oid_key_usage)) {
            if (out.key_usage_bits != null) return error.InvalidCertificate;
            out.key_usage_bits = try parseKeyUsage(value);
        } else if (std.mem.eql(u8, oid, &oid_ext_key_usage)) {
            if (out.has_eku) return error.InvalidCertificate;
            out.has_eku = true;
            out.eku_allows_server_auth = try parseExtKeyUsage(value);
        }
    }
    return out;
}

fn parseBasicConstraints(bytes: []const u8) Error!BasicConstraints {
    const seq = try readTagged(bytes, 0, bytes.len, tag_sequence);
    if (seq.end != bytes.len) return error.InvalidCertificate;

    var bc: BasicConstraints = .{};
    var pos = seq.start;
    if (pos < seq.end and bytes[pos] == tag_boolean) {
        const ca_elem = try readElement(bytes, pos, seq.end);
        if (ca_elem.end - ca_elem.start != 1) return error.InvalidCertificate;
        bc.is_ca = bytes[ca_elem.start] != 0;
        pos = ca_elem.end;
    }
    if (pos < seq.end) {
        const path_elem = try readTagged(bytes, pos, seq.end, tag_integer);
        bc.path_len = try parseNonNegativeInteger(bytes[path_elem.start..path_elem.end]);
        pos = path_elem.end;
    }
    if (pos != seq.end) return error.InvalidCertificate;
    return bc;
}

fn parseNonNegativeInteger(bytes: []const u8) Error!u64 {
    if (bytes.len == 0 or (bytes[0] & 0x80) != 0) return error.InvalidCertificate;
    var trimmed = bytes;
    if (trimmed.len > 1 and trimmed[0] == 0x00) {
        // Reject non-minimal leading zero bytes in DER integers.
        if ((trimmed[1] & 0x80) == 0) return error.InvalidCertificate;
        trimmed = trimmed[1..];
    }
    if (trimmed.len > @sizeOf(u64)) return std.math.maxInt(u64);
    var value: u64 = 0;
    for (trimmed) |b| value = (value << 8) | b;
    return value;
}

fn parseKeyUsage(bytes: []const u8) Error!u8 {
    const bs = try readTagged(bytes, 0, bytes.len, tag_bit_string);
    if (bs.end != bytes.len) return error.InvalidCertificate;
    const content = bytes[bs.start..bs.end];
    if (content.len == 0) return error.InvalidCertificate;
    const unused = content[0];
    if (unused > 7) return error.InvalidCertificate;
    if (content.len == 1) {
        if (unused != 0) return error.InvalidCertificate;
        return 0;
    }
    if (content.len == 2) {
        const mask: u8 = @as(u8, 0xff) << @intCast(unused);
        return content[1] & mask;
    }
    return content[1];
}

fn parseExtKeyUsage(bytes: []const u8) Error!bool {
    const seq = try readTagged(bytes, 0, bytes.len, tag_sequence);
    if (seq.end != bytes.len) return error.InvalidCertificate;
    var allows_server = false;
    var pos = seq.start;
    while (pos < seq.end) {
        const oid_elem = try readTagged(bytes, pos, seq.end, tag_oid);
        const oid = bytes[oid_elem.start..oid_elem.end];
        if (std.mem.eql(u8, oid, &oid_eku_server_auth) or std.mem.eql(u8, oid, &oid_eku_any)) {
            allows_server = true;
        }
        pos = oid_elem.end;
    }
    return allows_server;
}

fn readTagged(bytes: []const u8, pos: usize, limit: usize, expected_tag: u8) Error!Element {
    const elem = try readElement(bytes, pos, limit);
    if (elem.tag != expected_tag) return error.InvalidCertificate;
    return elem;
}

fn readElement(bytes: []const u8, pos: usize, limit: usize) Error!Element {
    if (pos > limit or limit - pos < 2) return error.InvalidCertificate;
    const tag = bytes[pos];
    const first_len = bytes[pos + 1];
    var cursor = pos + 2;
    var length: u64 = 0;
    if ((first_len & 0x80) == 0) {
        length = first_len;
    } else {
        const len_bytes: usize = first_len & 0x7f;
        if (len_bytes == 0 or len_bytes > 4) return error.InvalidCertificate;
        if (limit - cursor < len_bytes) return error.InvalidCertificate;
        for (bytes[cursor .. cursor + len_bytes]) |b| {
            length = (length << 8) | b;
        }
        cursor += len_bytes;
    }
    if (length > limit - cursor) return error.InvalidCertificate;
    return .{
        .tag = tag,
        .start = cursor,
        .end = cursor + @as(usize, @intCast(length)),
    };
}

const testing = std.testing;

fn appendTlv(out: *std.ArrayList(u8), alloc: std.mem.Allocator, tag: u8, body: []const u8) !void {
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

fn wrapTlv(alloc: std.mem.Allocator, tag: u8, body: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try appendTlv(&out, alloc, tag, body);
    return out.toOwnedSlice(alloc);
}

const SynthOptions = struct {
    version: u8 = 2,
    include_unique_ids: bool = false,
    extensions: []const []const u8 = &.{},
    trailing_byte: bool = false,
};

fn buildExtension(alloc: std.mem.Allocator, oid: []const u8, critical: bool, value: []const u8) ![]u8 {
    var inner: std.ArrayList(u8) = .empty;
    defer inner.deinit(alloc);
    try appendTlv(&inner, alloc, tag_oid, oid);
    if (critical) try appendTlv(&inner, alloc, tag_boolean, &.{0xff});
    try appendTlv(&inner, alloc, tag_octet_string, value);
    return wrapTlv(alloc, tag_sequence, inner.items);
}

fn buildSynthCert(alloc: std.mem.Allocator, opts: SynthOptions) ![]u8 {
    var tbs: std.ArrayList(u8) = .empty;
    defer tbs.deinit(alloc);
    if (opts.version != 0) {
        try appendTlv(&tbs, alloc, tag_version_explicit, &.{ tag_integer, 0x01, opts.version });
    }
    try appendTlv(&tbs, alloc, tag_integer, &.{0x01});
    try appendTlv(&tbs, alloc, tag_sequence, &.{});
    try appendTlv(&tbs, alloc, tag_sequence, &.{});
    try appendTlv(&tbs, alloc, tag_sequence, &.{});
    try appendTlv(&tbs, alloc, tag_sequence, &.{});
    try appendTlv(&tbs, alloc, tag_sequence, &.{});
    if (opts.include_unique_ids) {
        try appendTlv(&tbs, alloc, tag_issuer_unique_id, &.{ 0x00, 0xaa });
        try appendTlv(&tbs, alloc, tag_subject_unique_id, &.{ 0x00, 0xbb });
    }
    if (opts.extensions.len > 0) {
        var list: std.ArrayList(u8) = .empty;
        defer list.deinit(alloc);
        for (opts.extensions) |ext| try list.appendSlice(alloc, ext);
        const seq = try wrapTlv(alloc, tag_sequence, list.items);
        defer alloc.free(seq);
        try appendTlv(&tbs, alloc, tag_extensions_explicit, seq);
    }
    var cert_body: std.ArrayList(u8) = .empty;
    defer cert_body.deinit(alloc);
    try appendTlv(&cert_body, alloc, tag_sequence, tbs.items);
    try appendTlv(&cert_body, alloc, tag_sequence, &.{});
    try appendTlv(&cert_body, alloc, tag_bit_string, &.{0x00});
    var cert = try wrapTlv(alloc, tag_sequence, cert_body.items);
    if (opts.trailing_byte) {
        const old = cert;
        defer alloc.free(old);
        const grown = try alloc.alloc(u8, old.len + 1);
        @memcpy(grown[0..old.len], old);
        grown[old.len] = 0x00;
        cert = grown;
    }
    return cert;
}

fn decodeBase64(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
    const buf = try alloc.alloc(u8, decoder.calcSizeUpperBound(text.len));
    defer alloc.free(buf);
    const n = try decoder.decode(buf, text);
    return alloc.dupe(u8, buf[0..n]);
}

const test_rsa_ca_b64 =
    \\MIIDCDCCAfCgAwIBAgIUIQcdm04daW9Vk+RgJtSBjeKYSNMwDQYJKoZIhvcNAQELBQAwGzEZMBcG
    \\A1UEAwwQZnggY2hhaW4gdGVzdCBDQTAgFw0yNjEyMjYxNjU0MDRaGA8yMTI2MTIwMjE2NTQwNFow
    \\GzEZMBcGA1UEAwwQZnggY2hhaW4gdGVzdCBDQTCCASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoC
    \\ggEBAI/wWdCXRVZpcRZRq/+EzXyROQQc7U50Z8fPT7cCQ6xDpyk8fQV4QIAIC56vkBoZWHXfYXJ/
    \\U4PjzATrtQhfUGtsNDTjom0WdC1Wu1oRf/ua2PJWpTs26OHLuirIDXGmLlDQZAwvnUmGF787KGAr
    \\ndWtkYNxKwkhnFkWYgh6ZEWyjs3yUUKTOiJO5tl18yFez0kgELf4QqcxfllADRQVhLAk3gsfaj9g
    \\xeXbB99QkA1vWkSQwfLBN6VS5K0tAMAdjOssXNX0yST9qkpBobIzzU21p2+425HVKpM6tueZTJt8
    \\YRT+v7cHFLbIB4T7drH0qKVxLCg/k3cIAmhqcvs8JBECAwEAAaNCMEAwHQYDVR0OBBYEFHyXlk0W
    \\M3PylEDXAe3uOBL99bGHMA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQDAgIEMA0GCSqGSIb3
    \\DQEBCwUAA4IBAQBHfzD2gRfk6qK9h+CX0m545VsSt2AwVxHpMf8A9PsdzK0hbexouE6ZmEfnD9HH
    \\R4DKA1MHu4e3xDOu4PHZapfQ4DdNGoAFlq8Gt+c6yrM459RIvI0Kzla3GEo7uQCZlFzAR3uZJc5u
    \\21NjlvyA+CIOuAPJcp6PI4DZ0wli1rOj6rBymX4x0Fg1toRkS3sutDEfAL7D7hf5Tt5emKEczFC3
    \\Ne3qq01m4UQpIN+Yy5zfvGVCD02XK3HtIyt4TaFuYrSLaNr1W6d+y17DT8Epy2KDo1A7zb++egPj
    \\KBpc7u0zKFFPQBUXcK66ghv7nWRTnSbRnmCficTSXE1bdOkBLGNl
;

const test_leaf_sha1_b64 =
    \\MIIC2zCCAcOgAwIBAgIBATANBgkqhkiG9w0BAQUFADAbMRkwFwYDVQQDDBBmeCBjaGFpbiB0ZXN0
    \\IENBMCAXDTI2MTIyNjE2NTQwNFoYDzIxMjYxMjAyMTY1NDA0WjAUMRIwEAYDVQQDDAlsZWFmLnRl
    \\c3QwggEiMA0GCSqGSIb3DQEBAQUAA4IBDwAwggEKAoIBAQDhk80xTnXdzJdUtCaBIlUoM0RMAhKK
    \\T926TN1lljBu5n79lifNcM90iBZnlfcLk1jQy6F6d4180UywZYLRhH/DWCGNIvV+2mHFvM6MCGf7
    \\qH/fXppS7NDBXWLH6ZNCH0iRwfDMVfuyR3CWG3apDic8DxvRv+NxwEUsV9PDkw47yyxmKKtWkq80
    \\Nk1TRfA+YQ1JoshLm+7mzhwheHqsZi6CPTwkIb+lgfyyXCxILGCJPyjAXyWyJPyKlG13gP0BB+oz
    \\iaBJz047wg94LYXBZJSrKZ4dhqeoJeAxXt1+Ldv172S+b1agprZsC/kbCFvVg88BddQe8JMQMTbm
    \\EvAoOas1AgMBAAGjLzAtMAkGA1UdEwQCMAAwCwYDVR0PBAQDAgeAMBMGA1UdJQQMMAoGCCsGAQUF
    \\BwMBMA0GCSqGSIb3DQEBBQUAA4IBAQA6IKrOJOGWjWKFp409zWkmbqRR+Hke/WZhw2xlWntGQBdp
    \\mcoVBOcoIRU1L/El2SzlY9Nqd6MUBGT1qvellUZTE9Ll03pDARSyUVDHPz78QDwm5zt234ePgi3a
    \\mzm14LymxfGWHJBRNJ1WrkxVCHEaWwIMj8r8p5iKA+1WhvsFZZOkhwvfyjPHK1lfVwSly5u1wBOc
    \\GeCtwVMO1AuDEuEBBYhB41NwF5+HdygbXqmA5pHVEnzogTGOmSBpc07O5w2Qswii4wM4KHHxx7XT
    \\P3f1WtTb6CUfGVPhX06fpLuMhXpQy0tAL2go2SE2BMutQ7vG1MmQdKBGmvJCKIGQrf8Z
;

const test_leaf_sha256_b64 =
    \\MIIC2zCCAcOgAwIBAgIBAjANBgkqhkiG9w0BAQsFADAbMRkwFwYDVQQDDBBmeCBjaGFpbiB0ZXN0
    \\IENBMCAXDTI2MTIyNjE2NTQwNFoYDzIxMjYxMjAyMTY1NDA0WjAUMRIwEAYDVQQDDAlsZWFmLnRl
    \\c3QwggEiMA0GCSqGSIb3DQEBAQUAA4IBDwAwggEKAoIBAQDhk80xTnXdzJdUtCaBIlUoM0RMAhKK
    \\T926TN1lljBu5n79lifNcM90iBZnlfcLk1jQy6F6d4180UywZYLRhH/DWCGNIvV+2mHFvM6MCGf7
    \\qH/fXppS7NDBXWLH6ZNCH0iRwfDMVfuyR3CWG3apDic8DxvRv+NxwEUsV9PDkw47yyxmKKtWkq80
    \\Nk1TRfA+YQ1JoshLm+7mzhwheHqsZi6CPTwkIb+lgfyyXCxILGCJPyjAXyWyJPyKlG13gP0BB+oz
    \\iaBJz047wg94LYXBZJSrKZ4dhqeoJeAxXt1+Ldv172S+b1agprZsC/kbCFvVg88BddQe8JMQMTbm
    \\EvAoOas1AgMBAAGjLzAtMAkGA1UdEwQCMAAwCwYDVR0PBAQDAgeAMBMGA1UdJQQMMAoGCCsGAQUF
    \\BwMBMA0GCSqGSIb3DQEBCwUAA4IBAQAFLdoxMxGiScCz4rxmlya0Dd84PjlVweWnIi42ibkgIykG
    \\EpC5PM6jKVVxzLkY4tZ1gnGnzhZRM/O+963Qmj5s3xIucL8xDn6HtTbQ5NDq2mN7OK2k6D7Fk8I0
    \\k3MYB+Ivjy+wwip6ldnb/fSKJ1qkyzNwjobHIjShlUiEOZ3ZUqMK0LqsEjGdiJiz12yQt5VOhZdZ
    \\ZrcZ0Eskxl60SPb5+hg0eVCUfOu4c1o6dLwst8OyAsLKOK/ZfDe87IWaQma84CQ5iF8IoDz4qdMF
    \\x4FvNrYv5ynCSdao5t23xSUZiknGF0a/Bp9+QshW59JgO+TYOEUWhI3BL5FtY+UYNe/n
;

test "cert_chain_check: std Certificate.Parsed.verify refuses SHA-1 and accepts SHA-256" {
    const alloc = testing.allocator;
    const ca_der = try decodeBase64(alloc, test_rsa_ca_b64);
    defer alloc.free(ca_der);
    const sha1_der = try decodeBase64(alloc, test_leaf_sha1_b64);
    defer alloc.free(sha1_der);
    const sha256_der = try decodeBase64(alloc, test_leaf_sha256_b64);
    defer alloc.free(sha256_der);

    const Certificate = std.crypto.Certificate;
    const ca = try Certificate.parse(.{ .buffer = ca_der, .index = 0 });
    const leaf_sha1 = try Certificate.parse(.{ .buffer = sha1_der, .index = 0 });
    const leaf_sha256 = try Certificate.parse(.{ .buffer = sha256_der, .index = 0 });
    const now_sec: i64 = @intCast(leaf_sha256.validity.not_before);

    try leaf_sha256.verify(ca, now_sec);
    try testing.expectError(error.CertificateSignatureAlgorithmUnsupported, leaf_sha1.verify(ca, now_sec));
    try testing.expect(@hasDecl(Certificate, "chain_check"));
    try checkTrustAnchor(ca_der, 0);
    try checkLeaf(sha256_der, true);
}

test "cert_chain_check: basicConstraints, pathLen, keyUsage, and extKeyUsage rules" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const bc_ca_true = try buildExtension(a, &oid_basic_constraints, true, "\x30\x03\x01\x01\xff");
    const bc_ca_false = try buildExtension(a, &oid_basic_constraints, true, "\x30\x00");
    const bc_ca_path0 = try buildExtension(a, &oid_basic_constraints, true, "\x30\x06\x01\x01\xff\x02\x01\x00");
    const bc_ca_path_neg = try buildExtension(a, &oid_basic_constraints, true, "\x30\x06\x01\x01\xff\x02\x01\xff");
    const bc_ca_path_huge = try buildExtension(a, &oid_basic_constraints, true, "\x30\x0e\x01\x01\xff\x02\x09\x01\x00\x00\x00\x00\x00\x00\x00\x00");
    const ku_kcs = try buildExtension(a, &oid_key_usage, true, "\x03\x02\x02\x04");
    const ku_kcs_in_unused = try buildExtension(a, &oid_key_usage, true, "\x03\x02\x05\x04");
    const ku_dig_sig = try buildExtension(a, &oid_key_usage, true, "\x03\x02\x07\x80");
    const ku_key_enc = try buildExtension(a, &oid_key_usage, true, "\x03\x02\x05\x20");
    const ku_empty = try buildExtension(a, &oid_key_usage, true, "\x03\x01\x00");
    const eku_server = try buildExtension(a, &oid_ext_key_usage, false, "\x30\x0a\x06\x08\x2b\x06\x01\x05\x05\x07\x03\x01");
    const eku_any = try buildExtension(a, &oid_ext_key_usage, false, "\x30\x06\x06\x04\x55\x1d\x25\x00");
    const eku_client = try buildExtension(a, &oid_ext_key_usage, false, "\x30\x0a\x06\x08\x2b\x06\x01\x05\x05\x07\x03\x02");
    const eku_empty = try buildExtension(a, &oid_ext_key_usage, false, "\x30\x00");
    const ext_unknown_crit = try buildExtension(a, "\x2a\x86\x48\x86\xf7\x0d\x01\x09\x10\x63", true, "\x0c\x02ok");

    // Unique IDs preceding extensions are skipped rather than hiding extensions.
    const leaf_uid_bad = try buildSynthCert(a, .{ .include_unique_ids = true, .extensions = &.{eku_client} });
    try testing.expectError(error.ExtendedKeyUsageNotAllowed, checkLeaf(leaf_uid_bad, true));
    const inter_uid_ok = try buildSynthCert(a, .{ .include_unique_ids = true, .extensions = &.{ bc_ca_true, ku_kcs } });
    try checkIntermediate(inter_uid_ok, 0);

    // Duplicate tracked extension OIDs are refused.
    const dup_bc = try buildSynthCert(a, .{ .extensions = &.{ bc_ca_false, bc_ca_true } });
    try testing.expectError(error.InvalidCertificate, checkIntermediate(dup_bc, 0));
    const dup_ku = try buildSynthCert(a, .{ .extensions = &.{ bc_ca_true, ku_kcs, ku_dig_sig } });
    try testing.expectError(error.InvalidCertificate, checkIntermediate(dup_ku, 0));
    const dup_eku = try buildSynthCert(a, .{ .extensions = &.{ eku_client, eku_server } });
    try testing.expectError(error.InvalidCertificate, checkLeaf(dup_eku, true));

    // Intermediate requires basicConstraints CA:TRUE; anchor allows missing extensions.
    const v1_cert = try buildSynthCert(a, .{ .version = 0 });
    try testing.expectError(error.NotCertificateAuthority, checkIntermediate(v1_cert, 0));
    try checkTrustAnchor(v1_cert, 0);
    const v3_no_bc = try buildSynthCert(a, .{ .extensions = &.{ku_kcs} });
    try testing.expectError(error.NotCertificateAuthority, checkIntermediate(v3_no_bc, 0));
    try checkTrustAnchor(v3_no_bc, 0);
    const anchor_ca_false = try buildSynthCert(a, .{ .extensions = &.{bc_ca_false} });
    try testing.expectError(error.NotCertificateAuthority, checkTrustAnchor(anchor_ca_false, 0));

    // Extensions in v2 are invalid.
    const v2_with_ext = try buildSynthCert(a, .{ .version = 1, .extensions = &.{bc_ca_true} });
    try testing.expectError(error.InvalidCertificate, checkTrustAnchor(v2_with_ext, 0));

    // Trailing bytes are invalid.
    const trailing = try buildSynthCert(a, .{ .extensions = &.{}, .trailing_byte = true });
    try testing.expectError(error.InvalidCertificate, checkLeaf(trailing, true));

    // pathLenConstraint checks.
    const inter_p0 = try buildSynthCert(a, .{ .extensions = &.{ bc_ca_path0, ku_kcs } });
    try checkIntermediate(inter_p0, 0);
    try testing.expectError(error.PathLengthExceeded, checkIntermediate(inter_p0, 1));
    try checkTrustAnchor(inter_p0, 0);
    try testing.expectError(error.PathLengthExceeded, checkTrustAnchor(inter_p0, 1));
    const inter_pneg = try buildSynthCert(a, .{ .extensions = &.{ bc_ca_path_neg, ku_kcs } });
    try testing.expectError(error.InvalidCertificate, checkIntermediate(inter_pneg, 0));
    const inter_phuge = try buildSynthCert(a, .{ .extensions = &.{ bc_ca_path_huge, ku_kcs } });
    try checkIntermediate(inter_phuge, 1000);

    // keyUsage bit masking and RSA vs EC keyEncipherment.
    const inter_unused_kcs = try buildSynthCert(a, .{ .extensions = &.{ bc_ca_true, ku_kcs_in_unused } });
    try testing.expectError(error.KeyUsageNotAllowed, checkIntermediate(inter_unused_kcs, 0));
    const leaf_ke = try buildSynthCert(a, .{ .extensions = &.{ku_key_enc} });
    try checkLeaf(leaf_ke, true);
    try testing.expectError(error.KeyUsageNotAllowed, checkLeaf(leaf_ke, false));
    const leaf_empty_ku = try buildSynthCert(a, .{ .extensions = &.{ku_empty} });
    try testing.expectError(error.KeyUsageNotAllowed, checkLeaf(leaf_empty_ku, true));

    // extKeyUsage checks.
    try testing.expectError(error.ExtendedKeyUsageNotAllowed, checkLeaf(try buildSynthCert(a, .{ .extensions = &.{eku_client} }), true));
    try testing.expectError(error.ExtendedKeyUsageNotAllowed, checkLeaf(try buildSynthCert(a, .{ .extensions = &.{eku_empty} }), true));
    try checkLeaf(try buildSynthCert(a, .{ .extensions = &.{eku_server} }), true);
    try checkLeaf(try buildSynthCert(a, .{ .extensions = &.{eku_any} }), true);
    try testing.expectError(error.ExtendedKeyUsageNotAllowed, checkIntermediate(try buildSynthCert(a, .{ .extensions = &.{ bc_ca_true, ku_kcs, eku_client } }), 0));

    // Unknown critical extensions are deferred to a follow-up change.
    try checkLeaf(try buildSynthCert(a, .{ .extensions = &.{ eku_server, ext_unknown_crit } }), true);

    // outerSlice returns exact outer element and rejects out-of-bounds.
    try testing.expectEqual(@as(?[]const u8, null), outerSlice("", 0));
    try testing.expectEqual(@as(?[]const u8, null), outerSlice("\x30\x05\x01", 0));
    try testing.expectEqual(@as(?[]const u8, null), outerSlice("\x30\x80", 0));
    try testing.expectEqual(@as(?[]const u8, null), outerSlice("\x30\x85\x00\x00\x00\x00\x01", 0));
    const padded = try buildSynthCert(a, .{ .trailing_byte = true });
    const slice = outerSlice(padded, 0) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(padded.len - 1, slice.len);
}

test "cert_chain_check: fixed-seed synthetic certificates satisfy role invariants" {
    var prng = std.Random.DefaultPrng.init(0x20261226);
    const rand = prng.random();

    for (0..500) |_| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();

        const has_bc = rand.boolean();
        const is_ca = rand.boolean();
        const has_path = is_ca and rand.boolean();
        const path_len: u8 = rand.uintLessThan(u8, 5);
        const has_ku = rand.boolean();
        const ku_bits: u8 = rand.int(u8);
        const has_eku = rand.boolean();
        const eku_mode: u2 = rand.int(u2); // 0=empty, 1=client, 2=server, 3=any
        const allow_ke = rand.boolean();
        const sub_count: usize = rand.uintLessThan(usize, 6);
        const include_uid = rand.boolean();

        var exts: std.ArrayList([]const u8) = .empty;
        if (has_bc) {
            var body: std.ArrayList(u8) = .empty;
            if (is_ca) try body.appendSlice(a, "\x01\x01\xff");
            if (has_path) try body.appendSlice(a, &.{ tag_integer, 0x01, path_len });
            const bc_seq = try wrapTlv(a, tag_sequence, body.items);
            try exts.append(a, try buildExtension(a, &oid_basic_constraints, rand.boolean(), bc_seq));
        }
        if (has_ku) {
            const ku_bs = try wrapTlv(a, tag_bit_string, &.{ 0x00, ku_bits });
            try exts.append(a, try buildExtension(a, &oid_key_usage, rand.boolean(), ku_bs));
        }
        if (has_eku) {
            const eku_body: []const u8 = switch (eku_mode) {
                0 => "",
                1 => "\x06\x08\x2b\x06\x01\x05\x05\x07\x03\x02",
                2 => "\x06\x08\x2b\x06\x01\x05\x05\x07\x03\x01",
                3 => "\x06\x04\x55\x1d\x25\x00",
            };
            const eku_seq = try wrapTlv(a, tag_sequence, eku_body);
            try exts.append(a, try buildExtension(a, &oid_ext_key_usage, rand.boolean(), eku_seq));
        }
        const der = try buildSynthCert(a, .{ .include_unique_ids = include_uid, .extensions = exts.items });

        const eku_ok = !has_eku or eku_mode == 2 or eku_mode == 3;
        const leaf_ku_ok = !has_ku or (ku_bits & (ku_digital_signature | if (allow_ke) ku_key_encipherment else @as(u8, 0))) != 0;
        const ca_ku_ok = !has_ku or (ku_bits & ku_key_cert_sign) != 0;
        const path_ok = !has_path or sub_count <= path_len;

        const want_leaf = leaf_ku_ok and eku_ok;
        const want_inter = has_bc and is_ca and path_ok and ca_ku_ok and eku_ok;
        const want_anchor = (!has_bc or (is_ca and path_ok)) and ca_ku_ok and eku_ok;

        try testing.expectEqual(want_leaf, isOk(checkLeaf(der, allow_ke)));
        try testing.expectEqual(want_inter, isOk(checkIntermediate(der, sub_count)));
        try testing.expectEqual(want_anchor, isOk(checkTrustAnchor(der, sub_count)));
    }
}

fn isOk(res: Error!void) bool {
    if (res) |_| return true else |_| return false;
}

const fuzz_buffer_bytes = 4096;

test "cert_chain_check: decoders accept or refuse arbitrary bytes without crashing" {
    try std.testing.fuzz({}, fuzzCertChainCheck, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x30",
            "\x30\x00",
            "\x30\x80",
            "\x30\x84\xff\xff\xff\xff",
            "\x30\x85\x00\x00\x00\x00\x01",
            "\x30\x0e\x30\x0c\x02\x01\x01\x30\x00\x30\x00\x30\x00\x30\x00\x30\x00",
        }) ++ @import("fuzz_corpus").cert_chain_check.*),
    });
}

test "cert_chain_check: saved fuzz inputs fit within the fuzz buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").cert_chain_check, fuzz_buffer_bytes);
}

fn fuzzCertChainCheck(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [fuzz_buffer_bytes]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    _ = outerSlice(bytes, 0);
    _ = checkLeaf(bytes, false) catch {}; // Fuzzer checks total crash-freedom; refusal is a valid outcome.
    _ = checkLeaf(bytes, true) catch {}; // Fuzzer checks total crash-freedom; refusal is a valid outcome.
    _ = checkIntermediate(bytes, 0) catch {}; // Fuzzer checks total crash-freedom; refusal is a valid outcome.
    _ = checkIntermediate(bytes, 3) catch {}; // Fuzzer checks total crash-freedom; refusal is a valid outcome.
    _ = checkTrustAnchor(bytes, 0) catch {}; // Fuzzer checks total crash-freedom; refusal is a valid outcome.
}
