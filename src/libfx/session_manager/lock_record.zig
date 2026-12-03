//! The record a session's writer keeps in its lock file: its PID as one
//! line, or the leader record an `fx acp` leader writes in its place
//! (`src/acp/takeover.zig`). Another process reads it to name the holder
//! of a busy session (D38).

const std = @import("std");

/// Bytes of a PID line a lock writer writes. A signed 64-bit number has at
/// most 19 digits, so this leaves room for the newline.
pub const pid_max_bytes: usize = 32;
/// Bytes read from a lock file to find its writer's PID. They hold a PID line
/// or the leader record, whose socket path takes at most 1,024 bytes of the
/// lock line.
pub const read_max_bytes: usize = 2048;
/// Bytes the decoder of a leader record may allocate.
const record_decode_bytes: usize = 4096;

/// The PID line for `pid`, in `buffer`; null for a PID that names no process.
pub fn pidLine(buffer: *[pid_max_bytes]u8, pid: i64) ?[]const u8 {
    if (pid <= 0) return null;
    return std.mem.print(buffer, "{d}\n", .{pid}) catch null;
}

/// The PID a lock file's writer recorded, naming a positive process: digits
/// only, with surrounding whitespace allowed, or the `pid` of a leader record
/// (`{"socket":...,"pid":N}`). Anything else is null.
pub fn parsePid(bytes: []const u8) ?i64 {
    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (trimmed[0] == '{') return parseLeaderRecordPid(trimmed);
    for (trimmed) |byte| if (!std.ascii.isDigit(byte)) return null;
    const pid = std.fmt.parseInt(i64, trimmed, 10) catch return null;
    if (pid <= 0) return null;
    return pid;
}

fn parseLeaderRecordPid(text: []const u8) ?i64 {
    var buffer: [record_decode_bytes]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    const Record = struct { pid: i64 };
    const record = std.json.parseFromSliceLeaky(Record, fixed.allocator(), text, .{ .ignore_unknown_fields = true }) catch return null;
    if (record.pid <= 0) return null;
    return record.pid;
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

test "parsePid reads a positive PID and refuses every other shape" {
    try testing.expectEqual(@as(?i64, 12345), parsePid("12345\n"));
    try testing.expectEqual(@as(?i64, 42), parsePid("42"));
    try testing.expectEqual(@as(?i64, 7), parsePid(" \t7\r\n"));
    try testing.expectEqual(@as(?i64, null), parsePid(""));
    try testing.expectEqual(@as(?i64, null), parsePid(" \r\n"));
    try testing.expectEqual(@as(?i64, null), parsePid("0\n"));
    try testing.expectEqual(@as(?i64, null), parsePid("-1\n"));
    try testing.expectEqual(@as(?i64, null), parsePid("+12\n"));
    try testing.expectEqual(@as(?i64, null), parsePid("12abc\n"));
    try testing.expectEqual(@as(?i64, null), parsePid("1_2\n"));
    try testing.expectEqual(@as(?i64, null), parsePid("99999999999999999999999\n"));
}

test "parsePid reads the PID of an fx acp leader record and refuses a record without a positive one" {
    try testing.expectEqual(@as(?i64, 3), parsePid("{\"socket\":\"/tmp/fx-leader/t/s\",\"pid\":3}\n"));
    try testing.expectEqual(@as(?i64, null), parsePid("{\"socket\":\"/tmp/fx-leader/t/s\"}\n"));
    try testing.expectEqual(@as(?i64, null), parsePid("{\"socket\":\"/tmp/fx-leader/t/s\",\"pid\":0}\n"));
    try testing.expectEqual(@as(?i64, null), parsePid("{\"socket\":\"/tmp/fx-leader/t/s\",\"pid\":-3}\n"));
    try testing.expectEqual(@as(?i64, null), parsePid("{\"pid\":3"));
}

test "a PID line is the PID and a newline, and a PID that names no process has none" {
    var buffer: [pid_max_bytes]u8 = undefined;
    try testing.expectEqualStrings("1234567\n", pidLine(&buffer, 1234567).?);
    try testing.expectEqualStrings("9223372036854775807\n", pidLine(&buffer, std.math.maxInt(i64)).?);
    try testing.expectEqual(@as(?[]const u8, null), pidLine(&buffer, 0));
    try testing.expectEqual(@as(?[]const u8, null), pidLine(&buffer, -5));
}

test "lock pid parsing never panics on arbitrary bytes" {
    try testing.fuzz({}, fuzzLockPid, .{ .corpus = &(.{""} ++ @import("build_options").fuzz_corpus_session_lock_pid.*) });
}

test "every saved input of the session_lock_pid fuzz target starts with the length of the bytes it holds" {
    // The session manager imports nothing from fx, so this is `fuzz_seed.expectSavedSlices` in its own form.
    for (@import("build_options").fuzz_corpus_session_lock_pid) |input| {
        try testing.expect(input.len >= 4 and std.mem.readInt(u32, input[0..4], .little) <= input.len - 4);
    }
}

fn fuzzLockPid(_: void, smith: *testing.Smith) anyerror!void {
    var buffer: [64]u8 = undefined;
    const len = smith.slice(&buffer);
    if (parsePid(buffer[0..len])) |pid| {
        try testing.expect(pid > 0);
    }
}
