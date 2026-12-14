//! Compact base64 decoders without std.base64's 4 KiB per-variant lookup tables.
//! Matches std.base64.standard.Decoder, std.base64.url_safe_no_pad.Decoder,
//! and std.base64.standard.decoderWithIgnore(" \t\r\n") error and output semantics.
const std = @import("std");

const Error = std.base64.Error;

const Variant = enum {
    standard,
    url_safe_no_pad,
    standard_ignore_ws,
};

fn decodeChar(c: u8, url_safe: bool) ?u6 {
    if (c >= 'A' and c <= 'Z') return @intCast(c - 'A');
    if (c >= 'a' and c <= 'z') return @intCast(c - 'a' + 26);
    if (c >= '0' and c <= '9') return @intCast(c - '0' + 52);
    if (url_safe) {
        if (c == '-') return 62;
        if (c == '_') return 63;
    } else {
        if (c == '+') return 62;
        if (c == '/') return 63;
    }
    return null;
}

fn isIgnoredWs(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

pub const standard = struct {
    pub const calcSizeForSlice = calcSizeStandard;
    pub const decode = decodeStandard;
};

pub const url_safe_no_pad = struct {
    pub const calcSizeForSlice = calcSizeForSliceUrlSafeNoPad;
    pub const decode = decodeUrlSafeNoPad;
};

fn calcSizeStandard(source: []const u8) Error!usize {
    const base_len = source.len;
    if (base_len == 0) return 0;
    if (base_len % 4 != 0) return error.InvalidPadding;
    var result = (base_len / 4) * 3;
    if (source[base_len - 1] == '=') result -= 1;
    if (source[base_len - 2] == '=') result -= 1;
    return result;
}

pub fn calcSizeForSliceUrlSafeNoPad(source: []const u8) Error!usize {
    const rem = source.len % 4;
    if (rem == 1) return error.InvalidPadding;
    return (source.len / 4) * 3 + (rem * 3) / 4;
}

fn decodeStandard(dest: []u8, source: []const u8) Error!void {
    _ = try decodeCore(dest, source, .standard);
}

pub fn decodeUrlSafeNoPad(dest: []u8, source: []const u8) Error!void {
    _ = try decodeCore(dest, source, .url_safe_no_pad);
}

pub fn decodeIgnoringWs(dest: []u8, source: []const u8) Error!usize {
    return decodeCore(dest, source, .standard_ignore_ws);
}

pub fn calcSizeUpperBoundIgnoringWs(source_len: usize) usize {
    return (source_len / 4) * 3;
}

noinline fn decodeCore(dest: []u8, source: []const u8, variant: Variant) Error!usize {
    const url_safe = variant == .url_safe_no_pad;
    const padded = variant != .url_safe_no_pad;
    const ignore_ws = variant == .standard_ignore_ws;

    if (!ignore_ws) {
        const expected = if (padded) try calcSizeStandard(source) else try calcSizeForSliceUrlSafeNoPad(source);
        if (dest.len < expected) return error.NoSpaceLeft;
    }

    var acc: u12 = 0;
    var acc_len: u4 = 0;
    var dest_idx: usize = 0;
    var leftover_idx: ?usize = null;

    for (source, 0..) |c, src_idx| {
        if (ignore_ws and isIgnoredWs(c)) continue;
        const d = decodeChar(c, url_safe) orelse {
            // Match std.base64.Base64Decoder.decode: its 4-byte fast loop rejects '='
            // in any non-final 4-byte block as InvalidCharacter; Base64DecoderWithIgnore
            // has no fast loop and treats the first '=' anywhere as padding.
            if (!padded or c != '=' or (!ignore_ws and src_idx + 4 < source.len)) {
                return error.InvalidCharacter;
            }
            leftover_idx = src_idx;
            break;
        };
        acc = (acc << 6) + d;
        acc_len += 6;
        if (acc_len >= 8) {
            if (dest_idx == dest.len) return error.NoSpaceLeft;
            acc_len -= 8;
            dest[dest_idx] = @as(u8, @truncate(acc >> acc_len));
            dest_idx += 1;
        }
    }

    if (acc_len > 4 or (acc & ((@as(u12, 1) << acc_len) - 1)) != 0) {
        return error.InvalidPadding;
    }

    const padding_len = acc_len / 2;
    if (leftover_idx == null) {
        if (padded and padding_len != 0) return error.InvalidPadding;
        return dest_idx;
    }

    const leftover = source[leftover_idx.?..];
    var padding_chars: usize = 0;
    for (leftover) |c| {
        if (ignore_ws and isIgnoredWs(c)) continue;
        if (c != '=') {
            // Match std.base64's leftover check (`c == Base64Decoder.invalid_char`, i.e. 0xff).
            return if (c == 0xff) error.InvalidCharacter else error.InvalidPadding;
        }
        padding_chars += 1;
    }
    if (padding_chars != padding_len) return error.InvalidPadding;
    return dest_idx;
}

test "compact base64_decode matches std.base64 on standard, url_safe_no_pad, and ignore-ws" {
    const samples = [_][]const u8{
        "",
        "f",
        "fo",
        "foo",
        "foob",
        "fooba",
        "foobar",
        "\x00\xff\xfb\xfc\xfd\xfe\x7f\x80\x81",
        "The quick brown fox jumps over the lazy dog!",
    };
    var enc_buf: [256]u8 = undefined;
    var dec_buf: [256]u8 = undefined;

    for (samples) |sample| {
        const std_enc = std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').encode(&enc_buf, sample);
        const std_len = try calcSizeStandard(std_enc);
        try std.testing.expectEqual(sample.len, std_len);
        try decodeStandard(dec_buf[0..std_len], std_enc);
        try std.testing.expectEqualStrings(sample, dec_buf[0..std_len]);

        const url_enc = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).encode(&enc_buf, sample);
        const url_len = try calcSizeForSliceUrlSafeNoPad(url_enc);
        try std.testing.expectEqual(sample.len, url_len);
        try decodeUrlSafeNoPad(dec_buf[0..url_len], url_enc);
        try std.testing.expectEqualStrings(sample, dec_buf[0..url_len]);
    }

    const pem = " Zm9v \r\n YmFy \t ";
    const n = try decodeIgnoringWs(&dec_buf, pem);
    try std.testing.expectEqualStrings("foobar", dec_buf[0..n]);

    try std.testing.expectError(error.InvalidCharacter, decodeStandard(&dec_buf, "Zm9!"));
    try std.testing.expectError(error.InvalidPadding, decodeStandard(&dec_buf, "Zm9"));
    try std.testing.expectError(error.InvalidPadding, decodeStandard(&dec_buf, "Zm9="));
    try std.testing.expectError(error.InvalidPadding, decodeUrlSafeNoPad(&dec_buf, "A"));
}

test "base64_decode matches std.base64 exact error on 0xff after padding and mid-input padding" {
    var dec_buf: [64]u8 = undefined;
    var std_buf: [64]u8 = undefined;
    const ws_decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");

    // 0xff after '=' returns InvalidCharacter in std.base64 (strict and ignore-ws);
    // other non-'=' bytes after '=' return InvalidPadding.
    const pad_0xff = "AA=\xff";
    try std.testing.expectError(error.InvalidCharacter, std.base64.standard.Decoder.decode(&std_buf, pad_0xff));
    try std.testing.expectError(error.InvalidCharacter, decodeStandard(&dec_buf, pad_0xff));
    try std.testing.expectError(error.InvalidCharacter, ws_decoder.decode(&std_buf, " AA= \xff "));
    try std.testing.expectError(error.InvalidCharacter, decodeIgnoringWs(&dec_buf, " AA= \xff "));

    const pad_bang = "AA=!";
    try std.testing.expectError(error.InvalidPadding, std.base64.standard.Decoder.decode(&std_buf, pad_bang));
    try std.testing.expectError(error.InvalidPadding, decodeStandard(&dec_buf, pad_bang));
    try std.testing.expectError(error.InvalidPadding, ws_decoder.decode(&std_buf, " AA= ! "));
    try std.testing.expectError(error.InvalidPadding, decodeIgnoringWs(&dec_buf, " AA= ! "));

    // Strict Base64Decoder rejects '=' in any non-final 4-byte block as InvalidCharacter,
    // while Base64DecoderWithIgnore enters its leftover loop and returns InvalidPadding.
    const mid_pad = "AA==AAAA";
    try std.testing.expectError(error.InvalidCharacter, std.base64.standard.Decoder.decode(&std_buf, mid_pad));
    try std.testing.expectError(error.InvalidCharacter, decodeStandard(&dec_buf, mid_pad));
    try std.testing.expectError(error.InvalidPadding, ws_decoder.decode(&std_buf, mid_pad));
    try std.testing.expectError(error.InvalidPadding, decodeIgnoringWs(&dec_buf, mid_pad));
}

test "saved-session image blob encoded by std.base64.standard.Encoder round-trips through base64_decode" {
    const alloc = std.testing.allocator;
    // Realistic saved-session image payload: PNG signature, IHDR chunk, and non-ASCII bytes.
    const png_blob = "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89\x00\x00\x00\x0aIDATx\x9cc\x00\x01\x00\x00\x05\x00\x01\r\n-\xb4\x00\x00\x00\x00IEND\xaeB`\x82";
    const encoded = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(png_blob.len));
    defer alloc.free(encoded);
    _ = std.base64.standard.Encoder.encode(encoded, png_blob);

    const decoded_len = try standard.calcSizeForSlice(encoded);
    try std.testing.expectEqual(png_blob.len, decoded_len);
    const decoded = try alloc.alloc(u8, decoded_len);
    defer alloc.free(decoded);
    try standard.decode(decoded, encoded);
    try std.testing.expectEqualSlices(u8, png_blob, decoded);
}

test "base64_decode matches std.base64 across standard, url-safe, and ignore-whitespace decoders on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzBase64Decode, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "Zm9vYmFy",
            "Zm9vYg==",
            "eyJzdWIiOiJ1c2VyXzEyMyIsImV4cCI6MTcwMDAwMDAwMH0",
            " Zm9v \r\n YmFy \t ",
            "Zm9!",
            "====",
            "Zm9=a",
            "A",
        }) ++ @import("fuzz_corpus").base64_decode.*),
    });
}

test "every saved input of the base64_decode fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").base64_decode, base64_decode_buffer_bytes);
}

/// The most bytes of an input that `fuzzBase64Decode` reads. A saved input past it
/// reads as empty.
const base64_decode_buffer_bytes = 512;

fn fuzzBase64Decode(_: void, smith: *std.testing.Smith) anyerror!void {
    var input_buf: [base64_decode_buffer_bytes]u8 = undefined;
    const input = input_buf[0..@intCast(smith.slice(&input_buf))];

    var ours_buf: [512]u8 = undefined;
    var std_buf: [512]u8 = undefined;

    // 1. Standard padded decoder + calcSizeForSlice
    const std_sz = std.base64.standard.Decoder.calcSizeForSlice(input);
    const our_sz = standard.calcSizeForSlice(input);
    if (std_sz) |expected_len| {
        const got_len = try our_sz;
        try std.testing.expectEqual(expected_len, got_len);

        const std_dec = std.base64.standard.Decoder.decode(std_buf[0..expected_len], input);
        const our_dec = standard.decode(ours_buf[0..got_len], input);
        if (std_dec) |_| {
            try our_dec;
            try std.testing.expectEqualSlices(u8, std_buf[0..expected_len], ours_buf[0..got_len]);
            if (got_len > 0) {
                try std.testing.expectError(error.NoSpaceLeft, standard.decode(ours_buf[0 .. got_len - 1], input));
            }
        } else |std_err| {
            try std.testing.expectError(std_err, our_dec);
        }
    } else |std_err| {
        try std.testing.expectError(std_err, our_sz);
        try std.testing.expectError(std_err, standard.decode(&ours_buf, input));
    }

    // 2. URL-safe unpadded decoder + calcSizeForSlice
    const std_url_sz = std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(input);
    const our_url_sz = url_safe_no_pad.calcSizeForSlice(input);
    if (std_url_sz) |expected_len| {
        const got_len = try our_url_sz;
        try std.testing.expectEqual(expected_len, got_len);

        const std_dec = std.base64.url_safe_no_pad.Decoder.decode(std_buf[0..expected_len], input);
        const our_dec = url_safe_no_pad.decode(ours_buf[0..got_len], input);
        if (std_dec) |_| {
            try our_dec;
            try std.testing.expectEqualSlices(u8, std_buf[0..expected_len], ours_buf[0..got_len]);
            if (got_len > 0) {
                try std.testing.expectError(error.NoSpaceLeft, url_safe_no_pad.decode(ours_buf[0 .. got_len - 1], input));
            }
        } else |std_err| {
            try std.testing.expectError(std_err, our_dec);
        }
    } else |std_err| {
        try std.testing.expectError(std_err, our_url_sz);
        try std.testing.expectError(std_err, url_safe_no_pad.decode(&ours_buf, input));
    }

    // 3. Standard ignore-whitespace decoder (" \t\r\n") + upper bound
    const ws_decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
    const std_ws = ws_decoder.decode(&std_buf, input);
    const our_ws = decodeIgnoringWs(&ours_buf, input);
    if (std_ws) |expected_len| {
        const got_len = try our_ws;
        try std.testing.expectEqual(expected_len, got_len);
        try std.testing.expectEqualSlices(u8, std_buf[0..expected_len], ours_buf[0..got_len]);
        try std.testing.expect(calcSizeUpperBoundIgnoringWs(input.len) >= got_len);
        if (got_len > 0) {
            try std.testing.expectError(error.NoSpaceLeft, decodeIgnoringWs(ours_buf[0 .. got_len - 1], input));
        }
    } else |std_err| {
        try std.testing.expectError(std_err, our_ws);
    }

    // 4. Round-trip arbitrary raw bytes through standard and url-safe encoders.
    if (input.len <= 380) {
        var enc_buf: [512]u8 = undefined;
        const std_enc = std.base64.standard.Encoder.encode(&enc_buf, input);
        const std_n = try standard.calcSizeForSlice(std_enc);
        try std.testing.expectEqual(input.len, std_n);
        try standard.decode(ours_buf[0..std_n], std_enc);
        try std.testing.expectEqualSlices(u8, input, ours_buf[0..std_n]);

        const url_enc = std.base64.url_safe_no_pad.Encoder.encode(&enc_buf, input);
        const url_n = try url_safe_no_pad.calcSizeForSlice(url_enc);
        try std.testing.expectEqual(input.len, url_n);
        try url_safe_no_pad.decode(ours_buf[0..url_n], url_enc);
        try std.testing.expectEqualSlices(u8, input, ours_buf[0..url_n]);
    }
}
