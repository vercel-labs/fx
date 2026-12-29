//! Builds a cached overlay of Zig 0.17.1's `lib/` directory with TLS
//! certificate chain constraint checks and DER/signature bounds checks wired
//! into `std.crypto.Certificate` and `std.crypto.tls.Client`.
//!
//! Each upstream file is checked against its exact SHA-256 before patching so
//! a Zig upgrade fails loudly instead of silently changing or skipping checks.
//! `src/core/shared/cert_chain_check.zig` is copied directly into the overlay
//! as `std/crypto/Certificate/chain_check.zig` so production handshakes and
//! unit/fuzz tests compile the same file.
const std = @import("std");

const certificate_rel = "std/crypto/Certificate.zig";
const tls_client_rel = "std/crypto/tls/Client.zig";
const http_client_rel = "std/http/Client.zig";
const chain_check_rel = "std/crypto/Certificate/chain_check.zig";

const expected_certificate_sha256 = "df5db175d5194c460bb1465817a046734b0420528c5cb9778442d8df71061918";
const expected_tls_client_sha256 = "c6fbf80138bcf5cf5e46090294e94159815e2e175df56256679ddec87cf64d2c";
const expected_http_client_sha256 = "37a0da365f6188f7d3fc0c41a020be3cb71293421a4373c8e14e4c72b6845903";

const Replacement = struct {
    old: []const u8,
    new: []const u8,
};

const certificate_replacements = [_]Replacement{
    .{
        .old =
        \\pub const Bundle = @import("Certificate/Bundle.zig");
        \\
        ,
        .new =
        \\pub const Bundle = @import("Certificate/Bundle.zig");
        \\pub const chain_check = @import("Certificate/chain_check.zig");
        \\
        ,
    },
    .{
        .old =
        \\            const mod_bits = public_key.n.bits();
        \\            const em_dec = try encrypt(modulus_len, sig, public_key);
        \\
        \\            try EMSA_PSS_VERIFY(msg, &em_dec, mod_bits - 1, Hash.digest_length, Hash);
        \\
        ,
        .new =
        \\            const mod_bits = public_key.n.bits();
        \\            if (mod_bits < 2) return error.InvalidSignature;
        \\            const em_len = (mod_bits - 2) / 8 + 1;
        \\            if (em_len > modulus_len) return error.InvalidSignature;
        \\            const em_dec = try encrypt(modulus_len, sig, public_key);
        \\            if (!std.mem.allEqual(u8, em_dec[0 .. modulus_len - em_len], 0)) return error.InvalidSignature;
        \\
        \\            try EMSA_PSS_VERIFY(msg, em_dec[modulus_len - em_len ..], mod_bits - 1, Hash.digest_length, Hash);
        \\
        ,
    },
    .{
        .old =
        \\        switch (parsed_subject.signature_algorithm) {
        \\            inline .sha1WithRSAEncryption,
        \\            .sha224WithRSAEncryption,
        \\
        ,
        .new =
        \\        switch (parsed_subject.signature_algorithm) {
        \\            inline .sha224WithRSAEncryption,
        \\
        ,
    },
    .{
        .old =
        \\            .md2WithRSAEncryption, .md5WithRSAEncryption => {
        \\                return error.CertificateSignatureAlgorithmUnsupported;
        \\            },
        \\
        ,
        .new =
        \\            .sha1WithRSAEncryption, .md2WithRSAEncryption, .md5WithRSAEncryption => {
        \\                return error.CertificateSignatureAlgorithmUnsupported;
        \\            },
        \\
        ,
    },
    .{
        .old =
        \\pub fn parseBitString(cert: Certificate, elem: der.Element) !der.Element.Slice {
        \\    if (elem.identifier.tag != .bitstring) return error.CertificateFieldHasWrongDataType;
        \\    if (cert.buffer[elem.slice.start] != 0) return error.CertificateHasInvalidBitString;
        \\    return .{ .start = elem.slice.start + 1, .end = elem.slice.end };
        \\}
        \\
        ,
        .new =
        \\pub fn parseBitString(cert: Certificate, elem: der.Element) !der.Element.Slice {
        \\    if (elem.identifier.tag != .bitstring) return error.CertificateFieldHasWrongDataType;
        \\    if (elem.slice.start >= elem.slice.end or elem.slice.end > cert.buffer.len) return error.CertificateHasInvalidBitString;
        \\    if (cert.buffer[elem.slice.start] != 0) return error.CertificateHasInvalidBitString;
        \\    return .{ .start = elem.slice.start + 1, .end = elem.slice.end };
        \\}
        \\
        ,
    },
    .{
        .old =
        \\        pub fn parse(bytes: []const u8, index: u32) Element.ParseError!Element {
        \\            var i = index;
        \\            const identifier: Identifier = @bitCast(bytes[i]);
        \\            i += 1;
        \\            const size_byte = bytes[i];
        \\            i += 1;
        \\            if ((size_byte >> 7) == 0) {
        \\                return .{
        \\                    .identifier = identifier,
        \\                    .slice = .{
        \\                        .start = i,
        \\                        .end = i + size_byte,
        \\                    },
        \\                };
        \\            }
        \\
        \\            const len_size: u7 = @truncate(size_byte);
        \\            if (len_size > @sizeOf(u32)) {
        \\                return error.CertificateFieldHasInvalidLength;
        \\            }
        \\
        \\            const end_i = i + len_size;
        \\            var long_form_size: u32 = 0;
        \\            while (i < end_i) : (i += 1) {
        \\                long_form_size = (long_form_size << 8) | bytes[i];
        \\            }
        \\
        \\            return .{
        \\                .identifier = identifier,
        \\                .slice = .{
        \\                    .start = i,
        \\                    .end = i + long_form_size,
        \\                },
        \\            };
        \\        }
        \\
        ,
        .new =
        \\        pub fn parse(bytes: []const u8, index: u32) Element.ParseError!Element {
        \\            var i: usize = index;
        \\            if (i >= bytes.len or bytes.len - i < 2) {
        \\                return error.CertificateFieldHasInvalidLength;
        \\            }
        \\            const identifier: Identifier = @bitCast(bytes[i]);
        \\            const size_byte = bytes[i + 1];
        \\            i += 2;
        \\            var length: u64 = 0;
        \\            if ((size_byte >> 7) == 0) {
        \\                length = size_byte;
        \\            } else {
        \\                const len_size: u7 = @truncate(size_byte);
        \\                if (len_size == 0 or len_size > @sizeOf(u32) or bytes.len - i < len_size) {
        \\                    return error.CertificateFieldHasInvalidLength;
        \\                }
        \\                for (bytes[i..][0..len_size]) |byte| {
        \\                    length = (length << 8) | byte;
        \\                }
        \\                i += len_size;
        \\            }
        \\            if (length > bytes.len - i) {
        \\                return error.CertificateFieldHasInvalidLength;
        \\            }
        \\            const start = std.math.cast(u32, i) orelse return error.CertificateFieldHasInvalidLength;
        \\            const end = std.math.cast(u32, i + @as(usize, @intCast(length))) orelse return error.CertificateFieldHasInvalidLength;
        \\            return .{
        \\                .identifier = identifier,
        \\                .slice = .{
        \\                    .start = start,
        \\                    .end = end,
        \\                },
        \\            };
        \\        }
        \\
        ,
    },
};

const tls_client_replacements = [_]Replacement{
    .{
        .old =
        \\    TlsCertificateNotVerified,
        \\    TlsBadSignatureScheme,
        \\
        ,
        .new =
        \\    TlsCertificateNotVerified,
        \\    TlsCertificateKeyUsageNotAllowed,
        \\    TlsBadSignatureScheme,
        \\
        ,
    },
    .{
        .old =
        \\    var cert_index: usize = 0;
        \\
        ,
        .new =
        \\    var cert_index: usize = 0;
        \\    var non_self_issued_intermediates: usize = 0;
        \\    var seen_certificate_msg: bool = false;
        \\    var nc_subjects: [Certificate.chain_check.max_chain_certs][]const u8 = undefined;
        \\    var nc_subject_count: usize = 0;
        \\    var nc_budget: usize = Certificate.chain_check.max_name_constraint_checks;
        \\
        ,
    },
    .{
        .old =
        \\                        if (cipher_state == .application) return error.TlsUnexpectedMessage;
        \\                        switch (handshake_state) {
        \\                            .certificate => {},
        \\                            .trust_chain_established => break :cert,
        \\                            else => return error.TlsUnexpectedMessage,
        \\                        }
        \\
        ,
        .new =
        \\                        if (cipher_state == .application or seen_certificate_msg) return error.TlsUnexpectedMessage;
        \\                        if (handshake_state != .certificate) return error.TlsUnexpectedMessage;
        \\                        seen_certificate_msg = true;
        \\
        ,
    },
    .{
        .old =
        \\                        while (!certs_decoder.eof()) {
        \\                            try certs_decoder.ensure(3);
        \\                            const cert_size = certs_decoder.decode(u24);
        \\                            const certd = try certs_decoder.sub(cert_size);
        \\
        ,
        .new =
        \\                        while (!certs_decoder.eof()) {
        \\                            if (options.ca == .bundle and cert_index >= Certificate.chain_check.max_chain_certs) {
        \\                                return error.TlsCertificateNotVerified;
        \\                            }
        \\                            try certs_decoder.ensure(3);
        \\                            const cert_size = certs_decoder.decode(u24);
        \\                            const certd = try certs_decoder.sub(cert_size);
        \\                            const subject_der = certd.rest();
        \\
        ,
    },
    .{
        .old =
        \\                                // Keep track of the public key for the
        \\                                // certificate_verify message later.
        \\                                try main_cert_pub_key.init(subject.pub_key_algo, subject.pubKey());
        \\                            } else {
        \\                                try prev_cert.verify(subject, now_sec);
        \\                            }
        \\
        ,
        .new =
        \\                                if (options.ca == .bundle) {
        \\                                    Certificate.chain_check.checkLeaf(subject_der) catch |err| return if (err == error.KeyUsageNotAllowed) error.TlsCertificateKeyUsageNotAllowed else error.TlsCertificateNotVerified;
        \\                                    nc_subjects[0] = subject_der;
        \\                                    nc_subject_count = 1;
        \\                                }
        \\
        \\                                // Keep track of the public key for the
        \\                                // certificate_verify message later.
        \\                                try main_cert_pub_key.init(subject.pub_key_algo, subject.pubKey());
        \\                            } else {
        \\                                try prev_cert.verify(subject, now_sec);
        \\                                if (options.ca == .bundle) {
        \\                                    const verify_host: ?[]const u8 = if (options.host == .explicit) host else null;
        \\                                    Certificate.chain_check.checkIntermediate(subject_der, non_self_issued_intermediates) catch return error.TlsCertificateNotVerified;
        \\                                    Certificate.chain_check.checkNameConstraints(subject_der, nc_subjects[0..nc_subject_count], verify_host, &nc_budget) catch return error.TlsCertificateNotVerified;
        \\                                    if (!mem.eql(u8, subject.subject(), subject.issuer())) {
        \\                                        nc_subjects[nc_subject_count] = subject_der;
        \\                                        nc_subject_count += 1;
        \\                                        non_self_issued_intermediates += 1;
        \\                                    }
        \\                                }
        \\                            }
        \\
        ,
    },
    .{
        .old =
        \\                                .bundle => |ca| if (verify: {
        \\                                    try ca.lock.lockShared(ca.io);
        \\                                    defer ca.lock.unlockShared(ca.io);
        \\                                    break :verify ca.bundle.verify(subject, now_sec);
        \\                                }) {
        \\
        ,
        .new =
        \\                                .bundle => |ca| if (verify: {
        \\                                    try ca.lock.lockShared(ca.io);
        \\                                    defer ca.lock.unlockShared(ca.io);
        \\                                    const res: (Certificate.Bundle.VerifyError || error{TlsCertificateNotVerified})!void = if (ca.bundle.verify(subject, now_sec)) |_| blk: {
        \\                                        const anchor_index = ca.bundle.find(subject.issuer()) orelse break :blk error.TlsCertificateNotVerified;
        \\                                        const anchor_der = Certificate.chain_check.outerSlice(ca.bundle.bytes.items, anchor_index) orelse break :blk error.TlsCertificateNotVerified;
        \\                                        if (!(cert_index == 0 and mem.eql(u8, subject_der, anchor_der))) {
        \\                                            const verify_host: ?[]const u8 = if (options.host == .explicit) host else null;
        \\                                            Certificate.chain_check.checkTrustAnchor(anchor_der, non_self_issued_intermediates) catch break :blk error.TlsCertificateNotVerified;
        \\                                            Certificate.chain_check.checkNameConstraints(anchor_der, nc_subjects[0..nc_subject_count], verify_host, &nc_budget) catch break :blk error.TlsCertificateNotVerified;
        \\                                        }
        \\                                    } else |err| err;
        \\                                    break :verify res;
        \\                                }) {
        \\
        ,
    },
    .{
        .old =
        \\                switch (modulus.len) {
        \\                    inline 128, 256, 384, 512 => |modulus_len| {
        \\                        const key: PublicKey = try .fromBytes(exponent, modulus);
        \\                        const sig = RsaSignature.fromBytes(modulus_len, encoded_sig);
        \\                        try RsaSignature.concatVerify(modulus_len, &sig, msg, key, Hash);
        \\                    },
        \\
        ,
        .new =
        \\                switch (modulus.len) {
        \\                    inline 128, 256, 384, 512 => |modulus_len| {
        \\                        if (encoded_sig.len != modulus_len) return error.InvalidEncoding;
        \\                        const key: PublicKey = try .fromBytes(exponent, modulus);
        \\                        const sig = RsaSignature.fromBytes(modulus_len, encoded_sig);
        \\                        try RsaSignature.concatVerify(modulus_len, &sig, msg, key, Hash);
        \\                    },
        \\
        ,
    },
};

const http_client_replacements = [_]Replacement{
    .{
        .old =
        \\pub const ConnectTcpError = error{
        \\    TlsInitializationFailed,
        \\
        ,
        .new =
        \\pub const ConnectTcpError = error{
        \\    TlsInitializationFailed,
        \\    TlsCertificateKeyUsageNotAllowed,
        \\
        ,
    },
    .{
        .old =
        \\                else => return error.TlsInitializationFailed,
        \\
        ,
        .new =
        \\                error.TlsCertificateKeyUsageNotAllowed => |e| return e,
        \\                else => return error.TlsInitializationFailed,
        \\
        ,
    },
};

/// Wires the patched `zig_lib_dir` onto every compile step reachable from any
/// top-level step except the host overlay tool itself.
pub fn attach(b: *std.Build) void {
    const tool = b.addExecutable(.{
        .name = "std-tls-overlay",
        .root_module = b.createModule(.{
            .root_source_file = b.path("build_std_tls.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });
    const run = b.addRunArtifact(tool);
    run.addDirectoryArg(.zig_lib);
    run.addFileArg(b.path("src/core/shared/cert_chain_check.zig"));
    const out_dir = run.addOutputDirectoryArg("zig-lib");

    var seen: std.ArrayList(*std.Build.Step) = .empty;
    var pending: std.ArrayList(*std.Build.Step) = .empty;
    for (b.top_level_steps.values()) |top| pending.append(b.allocator, &top.step) catch @panic("OOM");
    pending.append(b.allocator, b.default_step) catch @panic("OOM");
    pending.append(b.allocator, b.getInstallStep()) catch @panic("OOM");

    while (pending.pop()) |step| {
        if (step == &tool.step or step == &run.step) continue;
        if (std.mem.findScalar(*std.Build.Step, seen.items, step) != null) continue;
        seen.append(b.allocator, step) catch @panic("OOM");
        pending.appendSlice(b.allocator, step.dependencies.items) catch @panic("OOM");
        const compile = step.cast(std.Build.Step.Compile) orelse continue;
        if (compile.zig_lib_dir != null) continue;
        compile.zig_lib_dir = out_dir.dupe(b.graph);
        out_dir.addStepDependencies(&compile.step);
    }
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) std.process.fatal("usage: std-tls-overlay <zig-lib> <chain-check.zig> <out-dir>", .{});

    const src_lib = try std.Io.Dir.cwd().realPathFileAlloc(io, args[1], gpa);
    defer gpa.free(src_lib);
    const checker_src = args[2];
    const out_lib = args[3];

    var src = try std.Io.Dir.openDirAbsolute(io, src_lib, .{ .iterate = true });
    defer src.close(io);
    try std.Io.Dir.cwd().createDirPath(io, out_lib);
    var out = try std.Io.Dir.cwd().openDir(io, out_lib, .{});
    defer out.close(io);

    try symlinkExcept(gpa, io, src_lib, src, out, "", &.{"std"});
    try symlinkExcept(gpa, io, src_lib, src, out, "std", &.{ "crypto", "http" });
    try symlinkExcept(gpa, io, src_lib, src, out, "std/crypto", &.{ "Certificate.zig", "Certificate", "tls" });
    try symlinkExcept(gpa, io, src_lib, src, out, "std/crypto/Certificate", &.{"chain_check.zig"});
    try symlinkExcept(gpa, io, src_lib, src, out, "std/crypto/tls", &.{"Client.zig"});
    try symlinkExcept(gpa, io, src_lib, src, out, "std/http", &.{"Client.zig"});

    const checker_bytes = try std.Io.Dir.cwd().readFileAlloc(io, checker_src, gpa, .limited(2 * 1024 * 1024));
    defer gpa.free(checker_bytes);
    try writeFileIfChanged(gpa, io, out, chain_check_rel, checker_bytes);

    try patchFile(gpa, io, src, out, certificate_rel, expected_certificate_sha256, &certificate_replacements);
    try patchFile(gpa, io, src, out, tls_client_rel, expected_tls_client_sha256, &tls_client_replacements);
    try patchFile(gpa, io, src, out, http_client_rel, expected_http_client_sha256, &http_client_replacements);
}

fn symlinkExcept(
    gpa: std.mem.Allocator,
    io: std.Io,
    src_lib: []const u8,
    src_root: std.Io.Dir,
    out_root: std.Io.Dir,
    sub: []const u8,
    skip: []const []const u8,
) !void {
    if (sub.len > 0) try out_root.createDirPath(io, sub);
    var dir = if (sub.len > 0) try src_root.openDir(io, sub, .{ .iterate = true }) else src_root;
    defer if (sub.len > 0) dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (containsName(skip, entry.name)) continue;
        const target = if (sub.len > 0)
            try std.Io.Dir.path.join(gpa, &.{ src_lib, sub, entry.name })
        else
            try std.Io.Dir.path.join(gpa, &.{ src_lib, entry.name });
        defer gpa.free(target);
        const dest = if (sub.len > 0)
            try std.Io.Dir.path.join(gpa, &.{ sub, entry.name })
        else
            try gpa.dupe(u8, entry.name);
        defer gpa.free(dest);
        try ensureSymlink(io, out_root, target, dest, entry.kind == .directory);
    }
}

fn ensureSymlink(io: std.Io, out_root: std.Io.Dir, target: []const u8, dest: []const u8, is_directory: bool) !void {
    // Zig may re-run a build tool into an existing cached output directory;
    // keep matching symlinks intact so downstream compile caches stay warm.
    var link_buf: [4096]u8 = undefined;
    if (out_root.readLink(io, dest, &link_buf)) |len| {
        if (std.mem.eql(u8, link_buf[0..len], target)) return;
        try out_root.deleteFile(io, dest);
    } else |err| switch (err) {
        error.FileNotFound => {},
        error.NotLink => try out_root.deleteTree(io, dest),
        error.NameTooLong => try out_root.deleteFile(io, dest),
        else => return err,
    }
    try out_root.symLink(io, target, dest, .{ .is_directory = is_directory });
}

fn containsName(list: []const []const u8, name: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

fn patchFile(
    gpa: std.mem.Allocator,
    io: std.Io,
    src_root: std.Io.Dir,
    out_root: std.Io.Dir,
    rel: []const u8,
    expected_hex: []const u8,
    replacements: []const Replacement,
) !void {
    var current = try src_root.readFileAlloc(io, rel, gpa, .limited(4 * 1024 * 1024));
    defer gpa.free(current);

    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(current, &digest, .{});
    const actual_hex = std.fmt.bytesToHex(digest, .lower);
    if (!std.mem.eql(u8, &actual_hex, expected_hex)) {
        std.process.fatal(
            "build_std_tls: unexpected SHA-256 for {s}: got {s}, expected {s}; update or retire the patch for this Zig version",
            .{ rel, &actual_hex, expected_hex },
        );
    }

    for (replacements, 0..) |rep, idx| {
        const count = std.mem.count(u8, current, rep.old);
        if (count != 1) {
            std.process.fatal(
                "build_std_tls: replacement {d} for {s} matched {d} times (expected 1)",
                .{ idx, rel, count },
            );
        }
        const new_len = std.mem.replacementSize(u8, current, rep.old, rep.new);
        const next = try gpa.alloc(u8, new_len);
        _ = std.mem.replace(u8, current, rep.old, rep.new, next);
        gpa.free(current);
        current = next;
    }

    try writeFileIfChanged(gpa, io, out_root, rel, current);
}

fn writeFileIfChanged(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, rel: []const u8, bytes: []const u8) !void {
    if (dir.readFileAlloc(io, rel, gpa, .limited(4 * 1024 * 1024))) |existing| {
        defer gpa.free(existing);
        if (std.mem.eql(u8, existing, bytes)) return;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    var file = try dir.createFile(io, rel, .{ .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}
