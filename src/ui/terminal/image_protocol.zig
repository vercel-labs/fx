//! The Kitty graphics query that asks a terminal whether it draws images,
//! and the reply it gives (`inline_images.zig`).
//!
//! A terminal that takes the protocol answers the query with
//! `ESC _ G i=31;OK ESC \`; every other terminal drops the query and sends
//! nothing. So only an answer turns images on, and a terminal that only
//! inherited kitty's or Ghostty's variables never draws rows it cannot show.

const std = @import("std");

/// The id the query names, which its answer repeats.
const query_id = "31";

/// One 1x1 RGB image, given directly and only checked (`a=q`): the terminal
/// keeps nothing.
pub const query = "\x1b_Gi=" ++ query_id ++ ",s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\";

const reply_prefix = "\x1b_G";
const reply_end = "\x1b\\";

pub const Reply = enum {
    /// The bytes are no graphics reply.
    none,
    /// The bytes are the start of one.
    pending,
    /// The terminal answered the query: it draws images.
    supported,
    /// The terminal answered the query with an error.
    unsupported,
    /// A whole graphics reply to something else, which fx drops.
    other,
};

/// What `candidate`, the bytes of one terminal reply so far, is.
pub fn classifyReply(candidate: []const u8) Reply {
    if (candidate.len < reply_prefix.len) {
        return if (std.mem.startsWith(u8, reply_prefix, candidate)) .pending else .none;
    }
    if (!std.mem.startsWith(u8, candidate, reply_prefix)) return .none;
    // The first ESC after the prefix must start the reply's end, and the
    // end must close the bytes: any other ESC means these are not a reply.
    const rest = candidate[reply_prefix.len..];
    const escape = std.mem.findScalar(u8, rest, 0x1b) orelse return .pending;
    if (escape == rest.len - 1) return .pending;
    if (rest[escape + 1] != reply_end[1] or escape + reply_end.len != rest.len) return .none;
    const body = rest[0..escape];
    const split = std.mem.findScalar(u8, body, ';') orelse return .other;
    if (!namesQuery(body[0..split])) return .other;
    return if (std.mem.eql(u8, body[split + 1 ..], "OK")) .supported else .unsupported;
}

/// Whether the reply's keys, such as `i=31,p=1`, name the query's id.
fn namesQuery(keys: []const u8) bool {
    var it = std.mem.splitScalar(u8, keys, ',');
    while (it.next()) |key| {
        if (std.mem.eql(u8, key, "i=" ++ query_id)) return true;
    }
    return false;
}

test "a graphics reply is told apart by its bytes, also one byte at a time" {
    try std.testing.expectEqual(Reply.supported, classifyReply("\x1b_Gi=31;OK\x1b\\"));
    try std.testing.expectEqual(Reply.unsupported, classifyReply("\x1b_Gi=31;EINVAL:bad\x1b\\"));
    try std.testing.expectEqual(Reply.other, classifyReply("\x1b_Gi=7;OK\x1b\\"));
    try std.testing.expectEqual(Reply.other, classifyReply("\x1b_Gi=310;OK\x1b\\"));
    try std.testing.expectEqual(Reply.other, classifyReply("\x1b_Gnothing\x1b\\"));
    try std.testing.expectEqual(Reply.supported, classifyReply("\x1b_Gp=1,i=31;OK\x1b\\"));

    const whole = "\x1b_Gi=31;OK\x1b\\";
    for (1..whole.len) |len| try std.testing.expectEqual(Reply.pending, classifyReply(whole[0..len]));

    try std.testing.expectEqual(Reply.none, classifyReply("a"));
    try std.testing.expectEqual(Reply.none, classifyReply("\x1b["));
    try std.testing.expectEqual(Reply.none, classifyReply("\x1b_X"));
    try std.testing.expectEqual(Reply.none, classifyReply("\x1b]11;"));
    // An ESC inside is no part of a reply.
    try std.testing.expectEqual(Reply.none, classifyReply("\x1b_Gi=31;OK\x1b\x1b"));
    try std.testing.expectEqual(Reply.none, classifyReply("\x1b_Gi=31;OK\x1b["));
}

test "the query is one a kitty or Ghostty answers with its id" {
    try std.testing.expect(std.mem.startsWith(u8, query, reply_prefix));
    try std.testing.expect(std.mem.endsWith(u8, query, reply_end));
    try std.testing.expect(std.mem.find(u8, query, "a=q") != null);
}
