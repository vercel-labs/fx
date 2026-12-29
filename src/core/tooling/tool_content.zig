const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const image_data = @import("../images/image_data.zig");
const types = @import("../shared/types.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const tool_result_limits = @import("tool_result_limits.zig");
const Allocator = std.mem.Allocator;

pub fn parseRichResult(alloc: Allocator, bytes: []const u8, text_limit: usize, is_error: bool) Allocator.Error!tool_dispatch.ToolResult {
    if (bytes.len > image_data.max_result_frame_bytes) return .{ .failure = try alloc.dupe(u8, "Host image result exceeded its bounded frame limit") };
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = try alloc.dupe(u8, "Host tool returned invalid image content") },
    };
    defer parsed.deinit();
    if (parsed.value != .object) return .{ .failure = try alloc.dupe(u8, "Host tool returned invalid image content") };
    const text = parsed.value.object.get("text") orelse return .{ .failure = try alloc.dupe(u8, "Host image result requires text") };
    const values = parsed.value.object.get("images") orelse return .{ .failure = try alloc.dupe(u8, "Host image result requires images") };
    if (text != .string or values != .array) return .{ .failure = try alloc.dupe(u8, "Host tool returned invalid image content") };
    const images = image_data.parseToolImages(alloc, values.array.items) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = try fmt_rt.allocPrint(alloc, "Host tool image could not be used: {s}", .{@errorName(err)}) },
    };
    errdefer types.freeToolImages(alloc, images);
    try nameStoredImages(alloc, images, values.array.items);
    const omitted = images.len != values.array.items.len;
    const source = if (omitted) try fmt_rt.allocPrint(alloc, "[Unsupported tool images were omitted.]\n{s}", .{text.string}) else text.string;
    defer if (omitted) alloc.free(source);
    const body = @constCast(try tool_result_limits.prepareModelOutput(alloc, "host_tool", source, text_limit));
    return .{ .rich = .{ .text = body, .images = images, .is_error = is_error } };
}

/// Sanitizes and bounds a plain-text host tool result to `text_limit` bytes,
/// matching `parseRichResult`. Caller frees the returned result with `deinit(alloc)`.
pub fn plainResult(alloc: Allocator, text: []const u8, text_limit: usize, is_error: bool) Allocator.Error!tool_dispatch.ToolResult {
    const body = @constCast(try tool_result_limits.prepareModelOutput(alloc, "host_tool", text, text_limit));
    return if (is_error) .{ .failure = body } else .{ .success = body };
}

/// Names each image a libfx host stored before it sent the result: one whose
/// decoded bytes hash to a `stored` mark the result carries. A mark that
/// matches no image leaves the images inline.
fn nameStoredImages(alloc: Allocator, images: []types.ToolImage, values: []const std.json.Value) Allocator.Error!void {
    var marks: usize = 0;
    for (values) |item| {
        if (item == .object and item.object.get("stored") != null) marks += 1;
    }
    if (marks == 0) return;
    var named: usize = 0;
    for (images) |*image| {
        if (image.data.len == 0) continue;
        const decoder = @import("../shared/base64_decode.zig").standard;
        const size = decoder.calcSizeForSlice(image.data) catch continue;
        const bytes = try alloc.alloc(u8, size);
        defer alloc.free(bytes);
        decoder.decode(bytes, image.data) catch continue;
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        const name = std.fmt.bytesToHex(digest, .lower);
        for (values) |item| {
            if (item != .object) continue;
            const mark = item.object.get("stored") orelse continue;
            if (mark == .string and std.mem.eql(u8, mark.string, &name)) {
                image.name = name;
                named += 1;
                break;
            }
        }
    }
    if (named < marks) debug_trace.logf("tools", "event=host_tool_images_not_stored marks={d} named={d} reason=name_mismatch", .{ marks, named });
}

/// Replaces binary fields in a caller-owned parsed MCP block with delivery notes.
/// Images themselves travel through the typed result, never JSON text.
pub fn projectMediaForText(alloc: std.mem.Allocator, content: *std.json.Value) std.mem.Allocator.Error!void {
    if (content.* == .array) {
        for (content.array.items) |*item| try projectMediaBlock(alloc, item);
    } else try projectMediaBlock(alloc, content);
}

fn projectMediaBlock(alloc: std.mem.Allocator, item: *std.json.Value) std.mem.Allocator.Error!void {
    if (item.* != .object) return;
    const kind = item.object.get("type") orelse return;
    if (kind != .string) return;
    if (std.mem.eql(u8, kind.string, "image") or std.mem.eql(u8, kind.string, "audio")) {
        _ = item.object.swapRemove("data");
        const mime = item.object.get("mimeType");
        const supported = std.mem.eql(u8, kind.string, "image") and mime != null and mime.? == .string and image_data.supportedMediaType(mime.?.string);
        try item.object.put(alloc, "delivery", .{ .string = if (supported) "image content" else "unsupported media; content was not sent to the model" });
    } else if (std.mem.eql(u8, kind.string, "resource")) {
        if (item.object.getPtr("resource")) |resource| {
            if (resource.* == .object and resource.object.swapRemove("blob")) {
                const mime = resource.object.get("mimeType");
                const supported = mime != null and mime.? == .string and image_data.supportedMediaType(mime.?.string);
                try resource.object.put(alloc, "delivery", .{ .string = if (supported) "image content" else "binary resource content was not sent to the model" });
            }
        }
    }
}

test "a host tool image is named only when its stored mark is the digest of its bytes" {
    const alloc = std.testing.allocator;
    const png = "\x89PNG\r\n\x1a\nhost-tool-shot";
    var encoded: [64]u8 = undefined;
    const data = std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').encode(&encoded, png);
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(png, &digest, .{});
    const name = std.fmt.bytesToHex(digest, .lower);
    for ([_]struct { mark: []const u8, named: bool }{
        .{ .mark = &name, .named = true },
        .{ .mark = "0000000000000000000000000000000000000000000000000000000000000000", .named = false },
    }) |case| {
        const json = try alloc.print("{{\"text\":\"shot\",\"images\":[{{\"type\":\"image\",\"data\":\"{s}\",\"mimeType\":\"image/png\",\"stored\":\"{s}\"}}]}}", .{ data, case.mark });
        defer alloc.free(json);
        const result = try parseRichResult(alloc, json, 1024, false);
        const rich = result.rich;
        defer {
            alloc.free(rich.text);
            types.freeToolImages(alloc, rich.images);
        }
        try std.testing.expectEqual(@as(usize, 1), rich.images.len);
        // A mark that does not match leaves the image inline, never lost.
        try std.testing.expectEqualStrings(data, rich.images[0].data);
        try std.testing.expectEqual(case.named, rich.images[0].name != null);
        if (case.named) try std.testing.expectEqualStrings(&name, &rich.images[0].name.?);
    }
}

test "plainResult bounds, utf8, errors, sanitization, tiny caps, and matches parseRichResult" {
    const cut = @import("../shared/tool_result_cut_marker.zig").cut_marker_format;
    const alloc = std.testing.allocator;
    const cap: usize = 65_536;
    const ones = try alloc.alloc(u8, 1024 * 1024);
    defer alloc.free(ones);
    @memset(ones, 'a');
    var mbuf: [128]u8 = undefined;
    for ([_]struct { usize, bool }{ .{ 0, false }, .{ cap - 1, false }, .{ cap, false }, .{ cap + 1, false }, .{ cap + 1, true }, .{ 100 * 1024, false }, .{ ones.len, false } }) |c| {
        const r = try plainResult(alloc, ones[0..c[0]], cap, c[1]);
        defer r.deinit(alloc);
        const out = if (c[1]) r.failure else r.success;
        if (c[0] <= cap) try std.testing.expectEqualStrings(ones[0..c[0]], out) else {
            const m = try std.mem.print(&mbuf, cut, .{ "host_tool", c[0], cap });
            try std.testing.expect(out.len == cap and std.mem.endsWith(u8, out, m) and std.mem.eql(u8, ones[0 .. out.len - m.len], out[0 .. out.len - m.len]));
        }
    }
    ones[70_000] = 0;
    for ([_][2][]const u8{ .{ "a\r\n\"b\\c\"\t", "a\r\n\"b\\c\"\t" }, .{ ones[0..70_001], "binary or non-utf8 tool output omitted (70001 bytes)" }, .{ "\xff\xfe", "binary or non-utf8 tool output omitted (2 bytes)" } }) |p| {
        const r = try plainResult(alloc, p[0], cap, false);
        defer r.deinit(alloc);
        try std.testing.expectEqualStrings(p[1], r.success);
    }
    const m65 = try std.mem.print(&mbuf, cut, .{ "host_tool", 65_600, cap });
    for ([_][]const u8{ "\xc3\xa9", "\xe4\xb8\xad", "\xf0\x9f\x98\x80" }) |ch| for ([_]usize{ cap - 1, cap - m65.len - 1 }) |pos| {
        @memset(ones[0..65_600], 'a');
        @memcpy(ones[pos .. pos + ch.len], ch);
        const r = try plainResult(alloc, ones[0..65_600], cap, false);
        defer r.deinit(alloc);
        try std.testing.expect(r.success.len == @import("../shared/text_utils.zig").utf8BackwardBoundary(ones[0..65_600], cap - m65.len) + m65.len and std.unicode.utf8ValidateSlice(r.success) and std.mem.endsWith(u8, r.success, m65));
    };
    const e_len = 65_600;
    for ([_][]const u8{ ones[0..e_len], ones[e_len .. e_len + cap + 1] }) |p| {
        ones[70_000] = 'a';
        const pr = try plainResult(alloc, p, cap, false);
        defer pr.deinit(alloc);
        const j = try alloc.print("{{\"text\":\"{s}\",\"images\":[]}}", .{p});
        defer alloc.free(j);
        const rr = try parseRichResult(alloc, j, cap, false);
        defer rr.deinit(alloc);
        try std.testing.expectEqualStrings(pr.success, rr.rich.text);
    }
    for (0..m65.len + 4) |c| {
        const r = try plainResult(alloc, ones[0..200], c, false);
        defer r.deinit(alloc);
        try std.testing.expect(r.success.len <= c and std.unicode.utf8ValidateSlice(r.success));
    }
}

test "plainResult fuzz" {
    const tu = @import("../shared/text_utils.zig");
    const cut = @import("../shared/tool_result_cut_marker.zig").cut_marker_format;
    const alloc = std.testing.allocator;
    const buf = try alloc.alloc(u8, 256 * 1024);
    defer alloc.free(buf);
    var nbuf: [128]u8 = undefined;
    var mbuf: [128]u8 = undefined;
    const parts = [_][]const u8{ "a", "\xc3\xa9", "\xe4\xb8\xad", "\xf0\x9f\x98\x80", "\r\n", "\x01" };
    for ([_]u64{ 0x1111_2222, 0x3333_4444, 0x5555_6666, 0x7777_8888 }) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const rand = prng.random();
        for (0..16) |i| {
            const c: usize = if (i < 4) rand.intRangeAtMost(usize, 0, 100) else 65_536;
            const n = ([4]usize{ 0, (c -| 101) + rand.uintLessThan(usize, 33), (c -| 16) + rand.uintLessThan(usize, 33), rand.intRangeAtMost(usize, 0, buf.len) })[i % 4];
            var k: usize = 0;
            while (k < n) {
                const ch = parts[rand.uintLessThan(usize, parts.len)];
                const s = if (k + ch.len <= n) ch else "x";
                @memcpy(buf[k .. k + s.len], s);
                k += s.len;
            }
            if (n > 0 and rand.uintLessThan(u8, 4) == 0) buf[rand.uintLessThan(usize, n)] = if (rand.boolean()) 0 else 0xff;
            const is_err = rand.boolean();
            const res = try plainResult(alloc, buf[0..n], c, is_err);
            defer res.deinit(alloc);
            const out = if (is_err) res.failure else res.success;
            try std.testing.expect(out.len <= c and std.unicode.utf8ValidateSlice(out));
            const src = if (tu.isModelSafeText(buf[0..n])) buf[0..n] else try std.mem.print(&nbuf, "binary or non-utf8 tool output omitted ({d} bytes)", .{n});
            if (src.len <= c) try std.testing.expectEqualStrings(src, out) else {
                const m = try std.mem.print(&mbuf, cut, .{ "host_tool", src.len, c });
                if (c >= m.len) try std.testing.expect(out.len == tu.utf8BackwardBoundary(src, c - m.len) + m.len and std.mem.endsWith(u8, out, m) and std.mem.eql(u8, src[0 .. out.len - m.len], out[0 .. out.len - m.len])) else try std.testing.expectEqualStrings(tu.utf8PrefixByBytes(m, c), out);
            }
        }
    }
}
