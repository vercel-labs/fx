//! The model a custom connection's reply names, checked against the model
//! the request asked for. Many OpenAI-compatible servers answer with the
//! model they run, so fx tells the person once per session when that is not
//! the model they asked for. The name comes from the server, so it is bounded
//! and made terminal-safe before any record, notice, or JSON field keeps it.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const types = @import("../shared/types.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

/// The topic that labels the served-model notice where a host shows it.
/// `model` is the topic of the model-switch notice, and `effort` the effort
/// one, so the served name gets its own label.
pub const notice_topic = "served model";

/// The name a reply carries when it is not the requested model (`differs`),
/// as a copy fx may save and show: terminal-safe and at most
/// `types.model_call_text_max_bytes` long. A longer name is cut and ends with
/// `...`. The whole name is compared before the cut, so a long requested ID
/// that the server echoes is not a different model. Null when the reply
/// names no model or the requested one. Caller owns the copy.
pub fn fromReply(alloc: Allocator, requested: []const u8, reply: ?[]const u8) Allocator.Error!?[]u8 {
    const raw = reply orelse return null;
    if (!differs(requested, raw)) return null;
    const encoded = try text_utils.encodeTerminalSafe(alloc, raw, types.model_call_text_max_bytes);
    return encoded.bytes;
}

/// Whether `served` names a different model than `requested`. Not a different
/// model: an empty name, the same ID (ASCII case-insensitive), and the
/// requested ID followed by `-` and then digits and `-` with at least one
/// digit, such as a dated snapshot (`gpt-4o-2024-08-06`,
/// `claude-sonnet-4-5-20250929`). Any other suffix, such as `gpt-4o-mini` or
/// `gpt-4o--`, is a different model.
pub fn differs(requested: []const u8, served: []const u8) bool {
    if (served.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(requested, served)) return false;
    const prefix_len = requested.len + 1;
    if (served.len > prefix_len and served[requested.len] == '-' and
        std.ascii.eqlIgnoreCase(requested, served[0..requested.len]) and
        isSnapshotSuffix(served[prefix_len..])) return false;
    return true;
}

fn isSnapshotSuffix(text: []const u8) bool {
    var digits: usize = 0;
    for (text) |byte| {
        if (std.ascii.isDigit(byte)) {
            digits += 1;
        } else if (byte != '-') return false;
    }
    return digits > 0;
}

/// The notice that a reply named another model. The requested name comes
/// from the person's own settings or command line, so it is made
/// terminal-safe too. Caller owns the text.
pub fn notice(alloc: Allocator, requested: []const u8, served: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try fmt_rt.print(&out.writer, "requested model \"{f}\", but the server answered with \"{s}\"", .{ text_utils.terminalSafe(requested), served });
    return try out.toOwnedSlice();
}

test "a reply names a different model only when the name is not the requested one" {
    const requested = "gpt-4o";
    try std.testing.expect(!differs(requested, "gpt-4o"));
    try std.testing.expect(!differs(requested, "GPT-4O"));
    try std.testing.expect(!differs(requested, "gpt-4o-2024-08-06"));
    try std.testing.expect(!differs(requested, ""));
    try std.testing.expect(differs(requested, "llama3"));
    try std.testing.expect(differs(requested, "gpt-4"));
    try std.testing.expect(differs(requested, "gpt-4o."));
    try std.testing.expect(differs(requested, "gpt-4o2024"));
    try std.testing.expect(differs("gpt-4", "gpt-4o"));
}

test "a suffix that is not a dated snapshot is a different model" {
    try std.testing.expect(differs("gpt-4o", "gpt-4o-mini"));
    try std.testing.expect(differs("gpt-4o", "gpt-4o-2024a"));
    try std.testing.expect(differs("gpt-4o", "gpt-4o-"));
    try std.testing.expect(!differs("gpt-4o", "gpt-4o-20240806"));
    try std.testing.expect(!differs("claude-sonnet-4-5", "claude-sonnet-4-5-20250929"));
    try std.testing.expect(!differs("claude-sonnet-4-5", "CLAUDE-SONNET-4-5-20250929"));
    try std.testing.expect(differs("claude-sonnet-4-5", "claude-sonnet-4-5-thinking"));
}

test "a suffix with no digit is a different model" {
    try std.testing.expect(differs("local-model", "local-model--"));
    try std.testing.expect(differs("gpt-4o", "gpt-4o---"));
    try std.testing.expect(!differs("local-model", "local-model-1"));
    try std.testing.expect(!differs("local-model", "local-model--2024"));
}

test "the served model name is bounded and made terminal-safe" {
    const alloc = std.testing.allocator;
    const requested = "gpt-4o";
    try std.testing.expectEqual(@as(?[]u8, null), try fromReply(alloc, requested, null));
    try std.testing.expectEqual(@as(?[]u8, null), try fromReply(alloc, requested, ""));
    try std.testing.expectEqual(@as(?[]u8, null), try fromReply(alloc, requested, "GPT-4O-2024-08-06"));

    const exact = text_utils.repeat("m", types.model_call_text_max_bytes);
    const kept = (try fromReply(alloc, requested, exact)).?;
    defer alloc.free(kept);
    try std.testing.expectEqualStrings(exact, kept);

    const long = text_utils.repeat("m", types.model_call_text_max_bytes + 1);
    const cut = (try fromReply(alloc, requested, long)).?;
    defer alloc.free(cut);
    try std.testing.expectEqual(types.model_call_text_max_bytes, cut.len);
    try std.testing.expect(std.mem.endsWith(u8, cut, "..."));
    try std.testing.expect(types.validModelCallText(cut));

    const escaped = (try fromReply(alloc, requested, "\x1b[2Jevil\nname")).?;
    defer alloc.free(escaped);
    try std.testing.expect(std.mem.findScalar(u8, escaped, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, escaped, '\n') == null);
    try std.testing.expect(types.validModelCallText(escaped));

    const invalid = (try fromReply(alloc, requested, "bad\xff")).?;
    defer alloc.free(invalid);
    try std.testing.expect(types.validModelCallText(invalid));
}

test "a reply that echoes a requested ID longer than the bound names no other model" {
    const alloc = std.testing.allocator;
    const requested = text_utils.repeat("m", 300);
    try std.testing.expectEqual(@as(?[]u8, null), try fromReply(alloc, requested, requested));
    try std.testing.expectEqual(@as(?[]u8, null), try fromReply(alloc, requested, requested ++ "-20250929"));

    const other = (try fromReply(alloc, requested, requested ++ "-mini")).?;
    defer alloc.free(other);
    try std.testing.expectEqual(types.model_call_text_max_bytes, other.len);
    try std.testing.expect(std.mem.endsWith(u8, other, "..."));
    try std.testing.expect(differs(requested, other));
}

test "the notice names both models in plain quotes" {
    const alloc = std.testing.allocator;
    const text = try notice(alloc, "gpt-4o", "llama3");
    defer alloc.free(text);
    try std.testing.expectEqualStrings("requested model \"gpt-4o\", but the server answered with \"llama3\"", text);
}
