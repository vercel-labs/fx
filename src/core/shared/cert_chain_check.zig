//! Bounds-checked X.509 extension constraints for TLS certificate chains.
//!
//! `build_std_tls.zig` copies this file into the patched Zig standard library
//! as `std/crypto/Certificate/chain_check.zig`, so production TLS handshakes
//! and unit/fuzz tests compile the same source.
//!
//! Checks `basicConstraints`, `keyUsage`, `extKeyUsage`, `pathLenConstraint`,
//! DNS/IP `nameConstraints`, and unrecognized critical extensions (on leaf and
//! intermediate certificates; trust anchors exempt) per RFC 5280 for server
//! authentication.
const std = @import("std");

/// Upper bound on server-sent certificates inspected before reaching a trust
/// anchor. Prevents unbounded loops over self-issued intermediates.
pub const max_chain_certs: usize = 16;
/// Upper bound on name-constraint scan and comparison steps per chain.
pub const max_name_constraint_checks: usize = 250_000;
/// Maximum DNS name length accepted by `nameConstraints` (RFC 1035).
const max_dns_name_len: usize = 255;

pub const Error = error{
    InvalidCertificate,
    NotCertificateAuthority,
    KeyUsageNotAllowed,
    PathLengthExceeded,
    ExtendedKeyUsageNotAllowed,
    NameConstraintNotAllowed,
    NameConstraintLimitExceeded,
    UnsupportedCriticalExtension,
};

const tag_boolean: u8 = 0x01;
const tag_integer: u8 = 0x02;
const tag_bit_string: u8 = 0x03;
const tag_octet_string: u8 = 0x04;
const tag_oid: u8 = 0x06;
const tag_sequence: u8 = 0x30;
const tag_set: u8 = 0x31;
const tag_ctx_min: u8 = 0x80;
const tag_issuer_unique_id: u8 = 0x81;
const tag_subject_unique_id: u8 = 0x82;
const tag_ctx_dns: u8 = 0x82;
const tag_ctx_ip: u8 = 0x87;
const tag_version_explicit: u8 = 0xa0;
const tag_ctx_permitted: u8 = 0xa0;
const tag_ctx_excluded: u8 = 0xa1;
const tag_extensions_explicit: u8 = 0xa3;

const oid_common_name = [_]u8{ 0x55, 0x04, 0x03 };
const oid_san_obsolete = [_]u8{ 0x55, 0x1d, 0x07 };
const oid_key_usage = [_]u8{ 0x55, 0x1d, 0x0f };
const oid_san = [_]u8{ 0x55, 0x1d, 0x11 };
const oid_basic_constraints = [_]u8{ 0x55, 0x1d, 0x13 };
const oid_name_constraints = [_]u8{ 0x55, 0x1d, 0x1e };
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
    has_unique_id: bool = false,
    has_unknown_critical: bool = false,
    subject: []const u8 = "",
    san: ?[]const u8 = null,
    name_constraints: ?[]const u8 = null,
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
    if (c.has_unknown_critical) return error.UnsupportedCriticalExtension;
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
    if (c.has_unknown_critical) return error.UnsupportedCriticalExtension;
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

    var out: Constraints = .{ .subject = der[subject.start..subject.end] };
    var pos = spki.end;
    if (version == 0) {
        if (pos != tbs.end) return error.InvalidCertificate;
        return out;
    }

    if (pos < tbs.end and der[pos] == tag_issuer_unique_id) {
        const uid = try readElement(der, pos, tbs.end);
        out.has_unique_id = true;
        pos = uid.end;
    }
    if (pos < tbs.end and der[pos] == tag_subject_unique_id) {
        const uid = try readElement(der, pos, tbs.end);
        out.has_unique_id = true;
        pos = uid.end;
    }
    if (pos == tbs.end) return out;

    if (version < 2) return error.InvalidCertificate;
    const outer_ext = try readTagged(der, pos, tbs.end, tag_extensions_explicit);
    if (outer_ext.end != tbs.end) return error.InvalidCertificate;

    const extensions = try readTagged(der, outer_ext.start, outer_ext.end, tag_sequence);
    if (extensions.end != outer_ext.end) return error.InvalidCertificate;

    var ext_pos = extensions.start;
    while (ext_pos < extensions.end) {
        const ext = try readTagged(der, ext_pos, extensions.end, tag_sequence);
        ext_pos = ext.end;

        const oid_elem = try readTagged(der, ext.start, ext.end, tag_oid);
        const oid = der[oid_elem.start..oid_elem.end];

        var val_pos = oid_elem.end;
        var critical = false;
        const next_elem = try readElement(der, val_pos, ext.end);
        const value_elem = if (next_elem.tag == tag_boolean) blk: {
            if (next_elem.end - next_elem.start != 1) return error.InvalidCertificate;
            critical = der[next_elem.start] != 0;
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
        } else if (std.mem.eql(u8, oid, &oid_san_obsolete)) {
            return error.InvalidCertificate;
        } else if (std.mem.eql(u8, oid, &oid_san)) {
            if (out.san != null) return error.InvalidCertificate;
            out.san = try parseSan(value);
        } else if (std.mem.eql(u8, oid, &oid_name_constraints)) {
            if (out.name_constraints != null) return error.InvalidCertificate;
            out.name_constraints = value;
        } else if (critical) {
            out.has_unknown_critical = true;
        }
    }
    return out;
}

const ParsedNc = struct {
    permitted: ?[]const u8 = null,
    excluded: ?[]const u8 = null,
    has_perm_dns: bool = false,
    has_perm_ip: bool = false,
};

/// Enforces `issuer_der`'s DNS/IP `nameConstraints` against `subjects` (index 0
/// is the leaf; rest are non-self-issued intermediates) and optional `host`.
pub fn checkNameConstraints(issuer_der: []const u8, subjects: []const []const u8, host: ?[]const u8, budget: *usize) Error!void {
    const nc_bytes = (try parseConstraints(issuer_der)).name_constraints orelse return;
    const nc = try parseNameConstraints(nc_bytes, budget);
    for (subjects, 0..) |sub_der, idx| {
        const sub = try parseConstraints(sub_der);
        if (sub.san) |san| {
            var pos: usize = 0;
            while (pos < san.len) {
                try spendBudget(budget);
                const g = try readElement(san, pos, san.len);
                pos = g.end;
                const body = san[g.start..g.end];
                if (g.tag == tag_ctx_dns) try checkDnsEntry(nc, body, budget) else if (g.tag == tag_ctx_ip) {
                    if (body.len != 4 and body.len != 16) return error.InvalidCertificate;
                    try checkConstraint(nc, true, body, budget);
                }
            }
        }
        if (idx == 0 and (sub.san == null or sub.has_unique_id)) try checkSubjectCns(nc, sub.subject, budget);
    }
    if (host) |h| {
        var ip_buf: [16]u8 = undefined;
        if (parseIpLiteral(h, &ip_buf)) |ip| try checkConstraint(nc, true, ip, budget) else try checkConstraint(nc, false, try normalizeDnsName(h), budget);
    }
}

fn spendBudget(budget: *usize) Error!void {
    if (budget.* == 0) return error.NameConstraintLimitExceeded;
    budget.* -= 1;
}

fn isBadDnsIpTag(tag: u8) bool {
    return (tag & 0x1f) == 2 or (tag & 0x1f) == 7;
}

fn hasBadDots(s: []const u8) bool {
    return s.len == 0 or s[0] == '.' or s[s.len - 1] == '.' or std.mem.find(u8, s, "..") != null;
}

fn parseSan(bytes: []const u8) Error![]const u8 {
    const seq = try readTagged(bytes, 0, bytes.len, tag_sequence);
    if (seq.end != bytes.len or seq.start == seq.end) return error.InvalidCertificate;
    var pos = seq.start;
    while (pos < seq.end) {
        const g = try readElement(bytes, pos, seq.end);
        pos = g.end;
        if (g.tag != tag_ctx_dns and g.tag != tag_ctx_ip and isBadDnsIpTag(g.tag)) return error.InvalidCertificate;
    }
    return bytes[seq.start..seq.end];
}

fn parseNameConstraints(bytes: []const u8, budget: *usize) Error!ParsedNc {
    const seq = try readTagged(bytes, 0, bytes.len, tag_sequence);
    if (seq.end != bytes.len) return error.InvalidCertificate;
    var nc: ParsedNc = .{};
    var pos = seq.start;
    for ([_]struct { u8, bool, *?[]const u8 }{ .{ tag_ctx_permitted, true, &nc.permitted }, .{ tag_ctx_excluded, false, &nc.excluded } }) |slot| {
        if (pos < seq.end and bytes[pos] == slot[0]) {
            const e = try readElement(bytes, pos, seq.end);
            slot[2].* = bytes[e.start..e.end];
            try validateSubtrees(bytes[e.start..e.end], slot[1], &nc, budget);
            pos = e.end;
        }
    }
    if (pos != seq.end or (nc.permitted == null and nc.excluded == null)) return error.InvalidCertificate;
    return nc;
}

fn validateSubtrees(bytes: []const u8, is_perm: bool, nc: *ParsedNc, budget: *usize) Error!void {
    if (bytes.len == 0) return error.InvalidCertificate;
    var pos: usize = 0;
    while (pos < bytes.len) {
        try spendBudget(budget);
        const st = try readTagged(bytes, pos, bytes.len, tag_sequence);
        pos = st.end;
        const base = try readElement(bytes, st.start, st.end);
        var sp = base.end;
        if (sp < st.end and bytes[sp] == tag_ctx_min) {
            const min_e = try readElement(bytes, sp, st.end);
            if (try parseNonNegativeInteger(bytes[min_e.start..min_e.end]) != 0) return error.InvalidCertificate;
            sp = min_e.end;
        }
        if (sp != st.end) return error.InvalidCertificate;
        const body = bytes[base.start..base.end];
        if (base.tag == tag_ctx_dns) {
            try validateDnsConstraint(body);
            if (is_perm) nc.has_perm_dns = true;
        } else if (base.tag == tag_ctx_ip) {
            if ((body.len != 8 and body.len != 32) or !isContiguousMask(body[body.len / 2 ..])) return error.InvalidCertificate;
            if (is_perm) nc.has_perm_ip = true;
        } else if (isBadDnsIpTag(base.tag)) return error.InvalidCertificate;
    }
}

fn checkSubjectCns(nc: ParsedNc, subject: []const u8, budget: *usize) Error!void {
    var pos: usize = 0;
    while (pos < subject.len) {
        const rdn = try readTagged(subject, pos, subject.len, tag_set);
        pos = rdn.end;
        var rpos = rdn.start;
        while (rpos < rdn.end) {
            try spendBudget(budget);
            const atav = try readTagged(subject, rpos, rdn.end, tag_sequence);
            rpos = atav.end;
            const oid = try readTagged(subject, atav.start, atav.end, tag_oid);
            const val = try readElement(subject, oid.end, atav.end);
            if (val.end != atav.end) return error.InvalidCertificate;
            if (std.mem.eql(u8, subject[oid.start..oid.end], &oid_common_name) and val.start < val.end) {
                try checkDnsEntry(nc, subject[val.start..val.end], budget);
            }
        }
    }
}

fn parseIpLiteral(raw: []const u8, buf: *[16]u8) ?[]const u8 {
    if (std.Io.net.Ip4Address.parse(raw, 0)) |v4| {
        buf[0..4].* = v4.bytes;
        return buf[0..4];
    } else |_| if (std.Io.net.Ip6Address.parse(raw, 0)) |v6| {
        buf.* = v6.bytes;
        return buf;
    } else |_| return null;
}

fn checkDnsEntry(nc: ParsedNc, raw: []const u8, budget: *usize) Error!void {
    var ip_buf: [16]u8 = undefined;
    if (parseIpLiteral(raw, &ip_buf)) |ip| try checkConstraint(nc, true, ip, budget);
    try checkConstraint(nc, false, try normalizeDnsName(raw), budget);
}

fn checkConstraint(nc: ParsedNc, is_ip: bool, needle: []const u8, budget: *usize) Error!void {
    if (nc.excluded) |ex| if (try anySubtreeMatches(ex, is_ip, needle, true, budget)) return error.NameConstraintNotAllowed;
    const has_perm = if (is_ip) nc.has_perm_ip else nc.has_perm_dns;
    if (has_perm and !try anySubtreeMatches(nc.permitted.?, is_ip, needle, false, budget)) return error.NameConstraintNotAllowed;
}

fn anySubtreeMatches(list: []const u8, is_ip: bool, needle: []const u8, is_excluded: bool, budget: *usize) Error!bool {
    var pos: usize = 0;
    while (pos < list.len) {
        try spendBudget(budget);
        const st = try readTagged(list, pos, list.len, tag_sequence);
        pos = st.end;
        const base = try readElement(list, st.start, st.end);
        const body = list[base.start..base.end];
        if (is_ip and base.tag == tag_ctx_ip and ipMatches(needle, body)) return true;
        if (!is_ip and base.tag == tag_ctx_dns and dnsMatches(needle, body, is_excluded)) return true;
    }
    return false;
}

fn validateDnsConstraint(raw: []const u8) Error!void {
    if (raw.len > max_dns_name_len) return error.InvalidCertificate;
    if (raw.len == 0) return;
    for (raw) |c| if (c <= 0x20 or c >= 0x7f or c == '*') return error.InvalidCertificate;
    if (hasBadDots(if (raw[0] == '.') raw[1..] else raw)) return error.InvalidCertificate;
}

fn normalizeDnsName(raw: []const u8) Error![]const u8 {
    if (raw.len > max_dns_name_len) return error.InvalidCertificate;
    const s = if (raw.len > 0 and raw[raw.len - 1] == '.') raw[0 .. raw.len - 1] else raw;
    if (hasBadDots(s)) return error.InvalidCertificate;
    for (s) |c| if (c < 0x20 or c >= 0x7f) return error.InvalidCertificate;
    if (std.mem.findScalar(u8, s, '*')) |star| {
        if (star != 0 or s.len < 3 or s[1] != '.' or std.mem.findScalar(u8, s[2..], '*') != null) return error.InvalidCertificate;
    }
    return s;
}

fn dnsMatches(name: []const u8, raw_constraint: []const u8, is_excluded: bool) bool {
    const strict = raw_constraint.len > 0 and raw_constraint[0] == '.';
    const c = if (strict) raw_constraint[1..] else raw_constraint;
    if (c.len == 0) return true;
    if (!std.mem.startsWith(u8, name, "*.")) return dnsInSubtree(name, c, strict);
    const base = name[2..];
    if (dnsInSubtree(base, c, false)) return true;
    return is_excluded and !strict and c.len > base.len + 1 and c[c.len - base.len - 1] == '.' and
        std.ascii.eqlIgnoreCase(c[c.len - base.len ..], base) and std.mem.findScalar(u8, c[0 .. c.len - base.len - 1], '.') == null;
}

fn dnsInSubtree(name: []const u8, c: []const u8, strict: bool) bool {
    if (name.len < c.len or !std.ascii.eqlIgnoreCase(name[name.len - c.len ..], c)) return false;
    return if (name.len == c.len) !strict else name[name.len - c.len - 1] == '.';
}

fn ipMatches(ip: []const u8, constraint: []const u8) bool {
    const half = constraint.len / 2;
    if (ip.len != half) return false;
    for (ip, constraint[0..half], constraint[half..]) |b, net_b, mask_b| {
        if ((b & mask_b) != (net_b & mask_b)) return false;
    }
    return true;
}

fn isContiguousMask(mask: []const u8) bool {
    var seen_zero = false;
    for (mask) |b| {
        if (seen_zero) {
            if (b != 0) return false;
        } else if (b != 0xff) {
            seen_zero = true;
            if ((~b & (~b +% 1)) != 0) return false;
        }
    }
    return true;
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
    subject_body: []const u8 = "",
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
    try appendTlv(&tbs, alloc, tag_sequence, opts.subject_body);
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

    // Unknown critical extensions are rejected on leaf and intermediate, allowed on anchor.
    try testing.expectError(error.UnsupportedCriticalExtension, checkLeaf(try buildSynthCert(a, .{ .extensions = &.{ eku_server, ext_unknown_crit } }), true));
    const crit_san = try buildExtension(a, &oid_san, true, "\x30\x06\x87\x04\x7f\x00\x00\x01");
    const crit_eku = try buildExtension(a, &oid_ext_key_usage, true, "\x30\x0a\x06\x08\x2b\x06\x01\x05\x05\x07\x03\x01");
    const crit_nc = try buildExtension(a, &oid_name_constraints, true, "\x30\x07\xa0\x05\x30\x03\x82\x01a");
    try checkLeaf(try buildSynthCert(a, .{ .extensions = &.{ bc_ca_false, ku_dig_sig, crit_eku, crit_san, crit_nc } }), true);
    try checkIntermediate(try buildSynthCert(a, .{ .extensions = &.{ bc_ca_true, ku_kcs, crit_eku, crit_san, crit_nc } }), 0);
    const bad_oids = [_][]const u8{
        "\x2a\x86\x48\x86\xf7\x0d\x01\x09\x10\x63", // unknown
        "\x2b\x06\x01\x04\x01\xd6\x79\x02\x04\x03", // CT precertificate poison (1.3.6.1.4.1.11129.2.4.3)
        "\x2b\x06\x01\x05\x05\x07\x01\x18", // TLS Feature (1.3.6.1.5.5.7.1.24)
        "\x55\x1d\x20", // certificatePolicies (2.5.29.32)
    };
    for (bad_oids) |oid| {
        const crit = try buildExtension(a, oid, true, "\x05\x00");
        const noncrit = try buildExtension(a, oid, false, "\x05\x00");
        try testing.expectError(error.UnsupportedCriticalExtension, checkLeaf(try buildSynthCert(a, .{ .extensions = &.{crit} }), true));
        try testing.expectError(error.UnsupportedCriticalExtension, checkIntermediate(try buildSynthCert(a, .{ .extensions = &.{ bc_ca_true, ku_kcs, crit } }), 0));
        try checkLeaf(try buildSynthCert(a, .{ .extensions = &.{noncrit} }), true);
        try checkIntermediate(try buildSynthCert(a, .{ .extensions = &.{ bc_ca_true, ku_kcs, noncrit } }), 0);
        try checkTrustAnchor(try buildSynthCert(a, .{ .extensions = &.{ bc_ca_true, ku_kcs, crit } }), 0);
    }
    for ([_]struct { u8, bool }{ .{ 0x00, true }, .{ 0x01, false }, .{ 0xff, false } }) |bc| {
        const raw = try wrapTlv(a, tag_sequence, &.{ tag_oid, 0x03, 0x55, 0x1d, 0x20, tag_boolean, 0x01, bc[0], tag_octet_string, 0x02, 0x05, 0x00 });
        try testing.expectEqual(bc[1], isOk(checkLeaf(try buildSynthCert(a, .{ .extensions = &.{raw} }), true)));
    }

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
        const has_unk = rand.boolean();
        const unk_crit = has_unk and rand.boolean();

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
        if (has_unk) {
            const unk_oid = [_]u8{ 0x2a, 0x03, 0x04, rand.int(u8) & 0x7f };
            try exts.append(a, try buildExtension(a, &unk_oid, unk_crit, "\x05\x00"));
        }
        const der = try buildSynthCert(a, .{ .include_unique_ids = include_uid, .extensions = exts.items });

        const eku_ok = !has_eku or eku_mode == 2 or eku_mode == 3;
        const leaf_ku_ok = !has_ku or (ku_bits & (ku_digital_signature | if (allow_ke) ku_key_encipherment else @as(u8, 0))) != 0;
        const ca_ku_ok = !has_ku or (ku_bits & ku_key_cert_sign) != 0;
        const path_ok = !has_path or sub_count <= path_len;

        const want_leaf = leaf_ku_ok and eku_ok and !unk_crit;
        const want_inter = has_bc and is_ca and path_ok and ca_ku_ok and eku_ok and !unk_crit;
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

const nc_oid_san = &oid_san;
const nc_oid_san_old = &oid_san_obsolete;
const nc_oid_nc = &oid_name_constraints;

const callNc = checkNameConstraints;

fn makeDnCns(a: std.mem.Allocator, cns: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (cns) |cn| {
        var atav: std.ArrayList(u8) = .empty;
        try appendTlv(&atav, a, tag_oid, "\x55\x04\x03");
        try appendTlv(&atav, a, 0x0c, cn);
        try appendTlv(&out, a, 0x31, try wrapTlv(a, tag_sequence, atav.items));
    }
    return out.toOwnedSlice(a);
}

fn makeSanExt(a: std.mem.Allocator, items: []const struct { u8, []const u8 }) ![]u8 {
    var body: std.ArrayList(u8) = .empty;
    for (items) |it| try appendTlv(&body, a, it[0], it[1]);
    return buildExtension(a, nc_oid_san, false, try wrapTlv(a, tag_sequence, body.items));
}

fn makeNcExt(a: std.mem.Allocator, crit: bool, perm: []const struct { u8, []const u8 }, excl: []const struct { u8, []const u8 }) ![]u8 {
    var body: std.ArrayList(u8) = .empty;
    for ([_]struct { u8, []const struct { u8, []const u8 } }{ .{ 0xa0, perm }, .{ 0xa1, excl } }) |grp| {
        if (grp[1].len == 0) continue;
        var list: std.ArrayList(u8) = .empty;
        for (grp[1]) |it| try appendTlv(&list, a, tag_sequence, try wrapTlv(a, it[0], it[1]));
        try appendTlv(&body, a, grp[0], list.items);
    }
    return buildExtension(a, nc_oid_nc, crit, try wrapTlv(a, tag_sequence, body.items));
}

test "cert_chain_check: nameConstraints enforces DNS, IP, CN fallback, parser differentials, and budget" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bc_ca = try buildExtension(a, &oid_basic_constraints, true, "\x30\x03\x01\x01\xff");
    const v4_10 = "\x0a\x00\x00\x00\xff\x00\x00\x00";
    const v4_127 = "\x7f\x00\x00\x00\xff\x00\x00\x00";
    const v6_ip = "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01";
    const v6_loop = v6_ip ++ "\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff";

    const dns_cases = [_]struct { []const u8, bool, []const u8, bool }{
        .{ "example.com", false, "example.com", true },
        .{ "example.com", false, "A.EXAMPLE.COM", true },
        .{ "example.com", false, "a.b.example.com", true },
        .{ "example.com", false, "notexample.com", false },
        .{ "example.com", false, "a.example.com.", true },
        .{ ".gr", false, "uni.gr", true },
        .{ ".gr", false, "gr", false },
        .{ "", false, "anything.test", true },
        .{ "", true, "anything.test", false },
        .{ "example.com", true, "example.com.", false },
        .{ ".example.com", false, "*.example.com", true },
        .{ "sub.example.com", false, "*.example.com", false },
        .{ "sub.example.com", true, "*.example.com", false },
        .{ "a.b.example.com", true, "*.example.com", true },
        .{ ".example.com", true, "*.example.com", false },
    };
    for (dns_cases) |c| {
        const nc = if (c[1]) try makeNcExt(a, true, &.{}, &.{.{ 0x82, c[0] }}) else try makeNcExt(a, true, &.{.{ 0x82, c[0] }}, &.{});
        const ca = try buildSynthCert(a, .{ .extensions = &.{ bc_ca, nc } });
        const leaf = try buildSynthCert(a, .{ .extensions = &.{try makeSanExt(a, &.{.{ 0x82, c[2] }})} });
        var b: usize = 250_000;
        try testing.expectEqual(c[3], if (callNc(ca, &.{leaf}, null, &b)) |_| true else |_| false);
    }

    // Non-critical HARICA-style constraint with rfc822Name ignored, IPv4/IPv6 CIDR & single has_permitted_ip.
    const harica = try buildSynthCert(a, .{ .extensions = &.{ bc_ca, try makeNcExt(a, false, &.{ .{ 0x82, ".gr" }, .{ 0x81, ".gr" } }, &.{}) } });
    var b: usize = 250_000;
    try callNc(harica, &.{try buildSynthCert(a, .{ .extensions = &.{try makeSanExt(a, &.{.{ 0x82, "x.gr" }})} })}, "x.gr", &b);
    try testing.expectError(error.NameConstraintNotAllowed, callNc(harica, &.{try buildSynthCert(a, .{ .extensions = &.{try makeSanExt(a, &.{.{ 0x82, "gr" }})} })}, null, &b));

    const ca_ip = try buildSynthCert(a, .{ .extensions = &.{ bc_ca, try makeNcExt(a, true, &.{.{ 0x87, v4_10 }}, &.{}) } });
    try callNc(ca_ip, &.{try buildSynthCert(a, .{ .extensions = &.{try makeSanExt(a, &.{.{ 0x87, "\x0a\x01\x02\x03" }})} })}, "10.1.2.3", &b);
    try testing.expectError(error.NameConstraintNotAllowed, callNc(ca_ip, &.{try buildSynthCert(a, .{ .extensions = &.{try makeSanExt(a, &.{.{ 0x87, "\x7f\x00\x00\x01" }})} })}, null, &b));
    try testing.expectError(error.NameConstraintNotAllowed, callNc(ca_ip, &.{try buildSynthCert(a, .{ .extensions = &.{try makeSanExt(a, &.{.{ 0x87, v6_ip }})} })}, null, &b));
    const ca_v6 = try buildSynthCert(a, .{ .extensions = &.{ bc_ca, try makeNcExt(a, true, &.{.{ 0x87, v6_loop }}, &.{}) } });
    try callNc(ca_v6, &.{try buildSynthCert(a, .{ .extensions = &.{try makeSanExt(a, &.{.{ 0x87, v6_ip }})} })}, "::1", &b);

    // IP literal in dNSName/CN/host under excluded IP; verify_host IP not checked against DNS permitted.
    const ca_no127 = try buildSynthCert(a, .{ .extensions = &.{ bc_ca, try makeNcExt(a, true, &.{.{ 0x82, "example.com" }}, &.{.{ 0x87, v4_127 }}) } });
    try callNc(ca_no127, &.{try buildSynthCert(a, .{ .extensions = &.{try makeSanExt(a, &.{.{ 0x87, "\x0a\x00\x00\x01" }})} })}, "10.0.0.1", &b);
    try testing.expectError(error.NameConstraintNotAllowed, callNc(ca_no127, &.{try buildSynthCert(a, .{ .extensions = &.{try makeSanExt(a, &.{.{ 0x82, "127.0.0.1" }})} })}, null, &b));
    try testing.expectError(error.NameConstraintNotAllowed, callNc(ca_no127, &.{try buildSynthCert(a, .{ .subject_body = try makeDnCns(a, &.{"127.0.0.1"}) })}, null, &b));
    try testing.expectError(error.NameConstraintNotAllowed, callNc(ca_no127, &.{try buildSynthCert(a, .{})}, "127.0.0.1", &b));

    // CN fallback: absent SAN checks all CNs; present SAN skips CN unless uniqueID present; intermediate skips CN, checks SAN.
    const ca_ex = try buildSynthCert(a, .{ .extensions = &.{ bc_ca, try makeNcExt(a, true, &.{.{ 0x82, "example.com" }}, &.{}) } });
    try callNc(ca_ex, &.{try buildSynthCert(a, .{ .subject_body = try makeDnCns(a, &.{"ok.example.com"}) })}, null, &b);
    try testing.expectError(error.NameConstraintNotAllowed, callNc(ca_ex, &.{try buildSynthCert(a, .{ .subject_body = try makeDnCns(a, &.{ "ok.example.com", "evil.com" }) })}, null, &b));
    const san_ok = try makeSanExt(a, &.{.{ 0x82, "ok.example.com" }});
    try callNc(ca_ex, &.{try buildSynthCert(a, .{ .subject_body = try makeDnCns(a, &.{"Evil Inc"}), .extensions = &.{san_ok} })}, null, &b);
    try testing.expectError(error.NameConstraintNotAllowed, callNc(ca_ex, &.{try buildSynthCert(a, .{ .include_unique_ids = true, .subject_body = try makeDnCns(a, &.{"evil.com"}), .extensions = &.{san_ok} })}, null, &b));
    const inter_cn = try buildSynthCert(a, .{ .subject_body = try makeDnCns(a, &.{"Corp Sub CA"}), .extensions = &.{bc_ca} });
    const inter_bad_san = try buildSynthCert(a, .{ .extensions = &.{ bc_ca, try makeSanExt(a, &.{.{ 0x82, "evil.com" }}) } });
    try callNc(ca_ex, &.{ try buildSynthCert(a, .{ .extensions = &.{san_ok} }), inter_cn }, null, &b);
    try testing.expectError(error.NameConstraintNotAllowed, callNc(ca_ex, &.{ try buildSynthCert(a, .{ .extensions = &.{san_ok} }), inter_bad_san }, null, &b));

    // Parser differentials & malformed nameConstraints.
    try testing.expectError(error.InvalidCertificate, checkLeaf(try buildSynthCert(a, .{ .extensions = &.{try buildExtension(a, nc_oid_san_old, false, "\x30\x05\x82\x03a.b")} }), true));
    try testing.expectError(error.InvalidCertificate, checkLeaf(try buildSynthCert(a, .{ .extensions = &.{ san_ok, san_ok } }), true));
    try testing.expectError(error.InvalidCertificate, checkLeaf(try buildSynthCert(a, .{ .extensions = &.{try buildExtension(a, nc_oid_san, false, "")} }), true));
    try testing.expectError(error.InvalidCertificate, checkLeaf(try buildSynthCert(a, .{ .extensions = &.{try buildExtension(a, nc_oid_san, false, "\x30\x00")} }), true));
    try testing.expectError(error.InvalidCertificate, checkLeaf(try buildSynthCert(a, .{ .extensions = &.{try makeSanExt(a, &.{.{ 0x02, "a.b" }})} }), true));
    const multi_atav = try buildSynthCert(a, .{ .subject_body = "\x31\x0f\x30\x0d\x06\x03\x55\x04\x03\x0c\x01a\x06\x01\x01\x0c\x00" });
    try testing.expectError(error.InvalidCertificate, callNc(ca_ex, &.{multi_atav}, null, &b));
    const bad_nc = [_][]const u8{
        "\x30\x00",                                         "\x30\x02\xa0\x00",                                                 "\x30\x02\xa1\x00",
        "\x30\x0a\xa0\x08\x30\x06\x87\x04\x0a\x00\x00\x01", "\x30\x0e\xa0\x0c\x30\x0a\x87\x08\x0a\x00\x00\x00\xff\x00\xff\x00", "\x30\x0a\xa0\x08\x30\x06\x82\x01\x61\x80\x01\x01",
        "\x30\x0a\xa0\x08\x30\x06\x82\x01\x61\x81\x01\x01", "\x30\x07\xa0\x05\x30\x03\x82\x01.",                                "\x30\x0a\xa0\x08\x30\x06\x82\x04a.b.",
    };
    for (bad_nc) |raw| {
        const ca_bad = try buildSynthCert(a, .{ .extensions = &.{ bc_ca, try buildExtension(a, nc_oid_nc, true, raw) } });
        try testing.expectError(error.InvalidCertificate, callNc(ca_bad, &.{try buildSynthCert(a, .{})}, null, &b));
    }
    const nc_one = try makeNcExt(a, true, &.{.{ 0x82, "a.com" }}, &.{});
    try testing.expectError(error.InvalidCertificate, callNc(try buildSynthCert(a, .{ .extensions = &.{ bc_ca, nc_one, nc_one } }), &.{}, null, &b));

    // DoS cap & max_dns_name_len.
    var tight: usize = 3;
    try testing.expectError(error.NameConstraintLimitExceeded, callNc(ca_ex, &.{try buildSynthCert(a, .{ .extensions = &.{try makeSanExt(a, &.{ .{ 0x82, "a.example.com" }, .{ 0x82, "b.example.com" }, .{ 0x82, "c.example.com" } })} })}, null, &tight));
    const long_name: [256]u8 = @splat('a');
    try testing.expectError(error.InvalidCertificate, callNc(ca_ex, &.{try buildSynthCert(a, .{ .extensions = &.{try makeSanExt(a, &.{.{ 0x82, &long_name }})} })}, null, &b));
}

test "cert_chain_check: fixed-seed nameConstraints match reference oracle" {
    var prng = std.Random.DefaultPrng.init(0x20261229);
    const r = prng.random();
    const doms = [_][]const u8{ "a.test", "b.test", "sub.a.test", "not-a.test" };
    const cons = [_][]const u8{ "a.test", ".a.test", "b.test", "sub.a.test" };
    for (0..100) |_| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const has_p = r.boolean();
        const has_e = r.boolean() or !has_p;
        const pc = cons[r.uintLessThan(usize, cons.len)];
        const ec = cons[r.uintLessThan(usize, cons.len)];
        const d = doms[r.uintLessThan(usize, doms.len)];
        const nc = try makeNcExt(a, r.boolean(), if (has_p) &.{.{ 0x82, pc }} else &.{}, if (has_e) &.{.{ 0x82, ec }} else &.{});
        const ca = try buildSynthCert(a, .{ .extensions = &.{ try buildExtension(a, &oid_basic_constraints, true, "\x30\x03\x01\x01\xff"), nc } });
        const leaf = try buildSynthCert(a, .{ .extensions = &.{try makeSanExt(a, &.{.{ 0x82, d }})} });
        const refMatch = struct {
            fn f(name: []const u8, c: []const u8) bool {
                const strict = c[0] == '.';
                const s = if (strict) c[1..] else c;
                if (std.mem.eql(u8, name, s)) return !strict;
                return name.len > s.len and name[name.len - s.len - 1] == '.' and std.mem.eql(u8, name[name.len - s.len ..], s);
            }
        }.f;
        const want = (!has_p or refMatch(d, pc)) and (!has_e or !refMatch(d, ec));
        var b: usize = 10_000;
        try testing.expectEqual(want, if (callNc(ca, &.{leaf}, d, &b)) |_| true else |_| false);
    }
}

test "cert_name_constraints: decoders accept or refuse arbitrary bytes without crashing" {
    try std.testing.fuzz({}, fuzzNameConstraints, .{
        .corpus = &(@import("fuzz_seed").slices(.{ "", "\x00\x30\x00", "\x02\x30\x00\x30\x00" }) ++ @import("fuzz_corpus").cert_name_constraints.*),
    });
}

test "cert_name_constraints: saved fuzz inputs fit within the fuzz buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").cert_name_constraints, fuzz_buffer_bytes);
}

fn fuzzNameConstraints(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [fuzz_buffer_bytes]u8 = undefined;
    const raw = buffer[0..@intCast(smith.slice(&buffer))];
    if (raw.len < 2) return;
    const s1 = @min(@as(usize, raw[0]) * 4, raw.len - 2);
    const s2 = @min(s1 + @as(usize, raw[1]) * 4, raw.len - 2);
    var b: usize = 4096;
    _ = callNc(raw[2 .. 2 + s1], &.{raw[2 + s1 .. 2 + s2]}, raw[2 + s2 ..], &b) catch {}; // Fuzz target checks crash-freedom and bounded work; refusal is valid.
}
