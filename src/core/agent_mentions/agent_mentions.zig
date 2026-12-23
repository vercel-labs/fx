//! Minimal mention-name tokenization and validation for the composer's `@`
//! picker (`src/core/input/mention_picker.zig`).
//!
//! Full immutable `session_id` binding and prompt notes (`Relation.peer`) land
//! in WT-16. This module performs no I/O, reads no clock, allocates nothing,
//! keeps no global state, and imports only `std`.

const std = @import("std");

/// The longest agent or session id a mention keeps.
pub const max_id_bytes: usize = 128;
/// The longest subagent name or peer handle (`[a-z0-9_-]`, plus interior `.`
/// for disambiguated peer handles such as `handle.<id4>`).
pub const max_name_bytes: usize = 64;
/// The text a mention inserts for the parent row: the name of the existing
/// route to it (`message{agent: "parent"}`).
pub const parent_mention_name = "parent";

fn isNameByte(byte: u8) bool {
    return (byte >= 'a' and byte <= 'z') or
        (byte >= 'A' and byte <= 'Z') or
        (byte >= '0' and byte <= '9') or
        byte == '_' or byte == '-';
}

fn isAgentNameByte(byte: u8) bool {
    return (byte >= 'a' and byte <= 'z') or
        (byte >= '0' and byte <= '9') or
        byte == '_' or byte == '-';
}

/// Whether `text[index]` continues a mention name: any `[a-zA-Z0-9_-]`, or an
/// interior `.` immediately followed by `[a-zA-Z0-9_-]` (for `handle.<id4>`).
fn continuesNameAt(text: []const u8, index: usize) bool {
    if (index >= text.len) return false;
    if (isNameByte(text[index])) return true;
    return text[index] == '.' and index + 1 < text.len and isNameByte(text[index + 1]);
}

/// Whether `text` reads `@name` starting at `at` and ending at a byte that
/// cannot continue a mention name. Trailing `.` ends the mention rather than
/// extending it; interior `.` followed by `[a-zA-Z0-9_-]` continues it.
pub fn readsIn(text: []const u8, at: usize, name: []const u8) bool {
    if (name.len == 0 or name[0] == '.' or name[name.len - 1] == '.') return false;
    const end = std.math.add(usize, at, 1 + name.len) catch return false;
    if (end > text.len) return false;
    if (text[at] != '@' or !std.mem.eql(u8, text[at + 1 .. end], name)) return false;
    return !continuesNameAt(text, end);
}

/// Whether `name` is a subagent name fx gives (`[a-z0-9_-]`, up to
/// `max_name_bytes`). Strict: never allows `.`.
pub fn isAgentName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_bytes) return false;
    for (name) |byte| {
        if (!isAgentNameByte(byte)) return false;
    }
    return true;
}

/// Whether `name` is a peer handle (`[a-z0-9_-]` with interior-only `.`
/// followed by `[a-z0-9_-]`, up to `max_name_bytes`), such as `calm-fox` or
/// `calm-fox.a1b2`. Rejects leading `.`, trailing `.`, and consecutive `..`.
pub fn isPeerHandle(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_bytes) return false;
    for (name, 0..) |byte, i| {
        if (byte == '.') {
            if (i == 0 or i + 1 == name.len or !isAgentNameByte(name[i + 1])) return false;
            continue;
        }
        if (!isAgentNameByte(byte)) return false;
    }
    return true;
}

test "agent names stay strict while peer handles allow interior dot only" {
    try std.testing.expect(isAgentName("reviewer_2-b"));
    try std.testing.expect(!isAgentName(""));
    try std.testing.expect(!isAgentName("Reviewer"));
    try std.testing.expect(!isAgentName("a b"));
    try std.testing.expect(!isAgentName("round-yak.22f7"));

    try std.testing.expect(isPeerHandle("round-yak"));
    try std.testing.expect(isPeerHandle("round-yak.22f7"));
    try std.testing.expect(isPeerHandle("a.b_1-c"));
    try std.testing.expect(!isPeerHandle(""));
    try std.testing.expect(!isPeerHandle("."));
    try std.testing.expect(!isPeerHandle(".round-yak"));
    try std.testing.expect(!isPeerHandle("round-yak."));
    try std.testing.expect(!isPeerHandle("round-yak.22f7."));
    try std.testing.expect(!isPeerHandle("round..yak"));
    try std.testing.expect(!isPeerHandle("Round-Yak"));
    try std.testing.expect(!isPeerHandle("round yak"));
    try std.testing.expect(!isPeerHandle("round/yak"));

    const longest: [max_name_bytes]u8 = @splat('a');
    const too_long: [max_name_bytes + 1]u8 = @splat('a');
    try std.testing.expect(isAgentName(&longest));
    try std.testing.expect(!isAgentName(&too_long));
    try std.testing.expect(isPeerHandle(&longest));
    try std.testing.expect(!isPeerHandle(&too_long));
}

test "readsIn accepts interior handle dot and treats trailing dot as a boundary" {
    try std.testing.expect(readsIn("ask @round-yak.22f7 now", 4, "round-yak.22f7"));
    try std.testing.expect(readsIn("ask @round-yak.22f7.", 4, "round-yak.22f7"));
    try std.testing.expect(!readsIn("ask @round-yak.22f7 now", 4, "round-yak"));
    try std.testing.expect(!readsIn("ask @round-yak.A1B2 now", 4, "round-yak"));
    try std.testing.expect(readsIn("ask @round-yak.", 4, "round-yak"));
    try std.testing.expect(readsIn("ask @round-yak. next", 4, "round-yak"));
    try std.testing.expect(readsIn("ask @round-yak..", 4, "round-yak"));
    try std.testing.expect(!readsIn("ask @round-yak.", 4, "round-yak."));
    try std.testing.expect(!readsIn("ask @.round-yak", 4, ".round-yak"));
    try std.testing.expect(!readsIn("ask @reviewer2", 4, "reviewer"));
    try std.testing.expect(!readsIn("ask @reviewer", 3, "reviewer"));
    try std.testing.expect(!readsIn("ask @reviewer", 13, "reviewer"));
    try std.testing.expect(!readsIn("ask @", 4, ""));
}
