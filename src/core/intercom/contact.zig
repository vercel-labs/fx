//! One contact record: what an fx process with Intercom on says about a chat
//! it has open, so another fx of the same profile on this computer can find
//! the chat before it holds a turn. The record names the chat by its session
//! id, which stays the same through a rename and the first save, and the
//! process launch that offers it by its pid and start time.
//!
//! A record is JSON, at most `max_record_bytes`. `decode` reads only what it
//! can check: it refuses a record of another format version as
//! `Incompatible`, and anything malformed, oversized, or holding control
//! characters as `Invalid`, so a reader skips both. It ignores fields it
//! does not know, which a later format can add without a new version.

const std = @import("std");

/// The format this fx writes and reads. A record of another version comes
/// from a newer or older fx, and readers skip it.
pub const version: u32 = 1;
pub const max_record_bytes = 16 * 1024;
/// The longest session id a record names. A session id that is longer
/// still works in fx; that chat is not offered, since its file names would
/// pass the 255-byte limit of most file systems.
pub const max_id_bytes = 128;
pub const max_title_bytes = 1024;
pub const max_folder_bytes = 4096;
pub const max_mode_bytes = 32;
/// The longest host name a record holds, as POSIX's HOST_NAME_MAX.
pub const max_host_bytes = 255;

pub const State = enum { working, idle };

/// A chat as its record describes it. Every slice is borrowed: from the
/// caller when it writes a record, from the decode's allocator when it reads.
pub const Contact = struct {
    id: []const u8,
    /// The chat's title, or empty when it has none yet.
    title: []const u8,
    /// The chat's working folder, an absolute path.
    folder: []const u8,
    /// Its permission mode, such as `ask`, `auto`, or `full-access`.
    mode: []const u8,
    state: State,
    /// When its state, title, or mode last changed, in Unix milliseconds.
    activity_ms: i64,
    /// The process that offers it, and when that process started: together
    /// they name one launch of fx, since a pid can be used again.
    pid: i32,
    started_ms: i64,
    /// The computer the process runs on. A profile folder that two
    /// computers share holds both computers' records; a reader lists only
    /// its own computer's.
    host: []const u8,

    /// Whether `other` names the same process launch.
    pub fn sameLaunch(self: Contact, other: Contact) bool {
        return self.pid == other.pid and self.started_ms == other.started_ms and std.mem.eql(u8, self.host, other.host);
    }
};

pub const DecodeError = error{ Invalid, Incompatible, OutOfMemory };

/// Whether `id` can name a contact: 1 to `max_id_bytes` of letters, digits,
/// `.`, `_`, and `-`, not starting with `.`, as session ids are.
pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_id_bytes or id[0] == '.') return false;
    for (id) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-') return false;
    }
    return true;
}

/// Whether `contact` is one a record can hold, as `decode` checks it.
pub fn valid(contact: Contact) bool {
    return validId(contact.id) and
        printable(contact.title, max_title_bytes, true) and
        printable(contact.folder, max_folder_bytes, false) and std.Io.Dir.path.isAbsolutePosix(contact.folder) and
        validMode(contact.mode) and
        printable(contact.host, max_host_bytes, false) and
        contact.activity_ms >= 0 and contact.started_ms >= 0 and contact.pid > 0;
}

/// `raw` as a record's title: each control character as a space, cut at a
/// character boundary to `max_title_bytes`, and invalid UTF-8 dropped from
/// the first bad byte. Borrows `buf` or `raw`.
pub fn recordTitle(raw: []const u8, buf: *[max_title_bytes]u8) []const u8 {
    var len: usize = 0;
    var index: usize = 0;
    while (index < raw.len) {
        const width = std.unicode.utf8ByteSequenceLength(raw[index]) catch break;
        if (index + width > raw.len) break;
        const cp = decodeOne(raw[index..][0..width]) catch break;
        if (len + width > buf.len) break;
        if (cp < 0x20 or (cp >= 0x7f and cp < 0xa0)) {
            buf[len] = ' ';
            len += 1;
        } else {
            @memcpy(buf[len..][0..width], raw[index..][0..width]);
            len += width;
        }
        index += width;
    }
    return buf[0..len];
}

fn decodeOne(bytes: []const u8) !u21 {
    return switch (bytes.len) {
        1 => bytes[0],
        2 => std.unicode.utf8Decode2(bytes[0..2].*),
        3 => std.unicode.utf8Decode3(bytes[0..3].*),
        4 => std.unicode.utf8Decode4(bytes[0..4].*),
        else => error.Utf8InvalidStartByte,
    };
}

/// Writes `contact` as one record. Fails with `Invalid` when it could not
/// be read back, such as a title over `max_title_bytes`.
pub fn encode(contact: Contact, writer: *std.Io.Writer) (std.Io.Writer.Error || error{Invalid})!void {
    if (!valid(contact)) return error.Invalid;
    try std.json.Stringify.value(Wire{
        .version = version,
        .id = contact.id,
        .title = contact.title,
        .folder = contact.folder,
        .mode = contact.mode,
        .state = @tagName(contact.state),
        .activity_ms = contact.activity_ms,
        .pid = contact.pid,
        .started_ms = contact.started_ms,
        .host = contact.host,
    }, .{}, writer);
}

/// Reads one record. Strings are allocated in `arena`, which the caller
/// frees; on an error it may hold partial work.
pub fn decode(arena: std.mem.Allocator, bytes: []const u8) DecodeError!Contact {
    if (bytes.len > max_record_bytes) return error.Invalid;
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.Invalid;
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .max_value_len = max_record_bytes };
    // The version first, so a later format can change any other field.
    const Versioned = struct { version: ?i64 = null };
    const head = std.json.parseFromSliceLeaky(Versioned, arena, bytes, options) catch |err| return parseError(err);
    const found = head.version orelse return error.Invalid;
    if (found != version) return error.Incompatible;
    const wire = std.json.parseFromSliceLeaky(Wire, arena, bytes, options) catch |err| return parseError(err);
    const state = std.meta.stringToEnum(State, wire.state) orelse return error.Invalid;
    const contact: Contact = .{
        .id = wire.id,
        .title = wire.title,
        .folder = wire.folder,
        .mode = wire.mode,
        .state = state,
        .activity_ms = wire.activity_ms,
        .pid = wire.pid,
        .started_ms = wire.started_ms,
        .host = wire.host,
    };
    if (!valid(contact)) return error.Invalid;
    return contact;
}

const Wire = struct {
    version: i64,
    id: []const u8,
    title: []const u8,
    folder: []const u8,
    mode: []const u8,
    state: []const u8,
    activity_ms: i64,
    pid: i32,
    started_ms: i64,
    host: []const u8,
};

fn parseError(err: anyerror) DecodeError {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
}

/// Whether `text` is valid UTF-8 of at most `max` bytes with no control
/// character: C0, DEL, or C1. A reader still makes it terminal-safe before
/// it draws it, as it does all outside text.
fn printable(text: []const u8, max: usize, allow_empty: bool) bool {
    if (text.len > max or (text.len == 0 and !allow_empty)) return false;
    var it = (std.unicode.Utf8View.init(text) catch return false).iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x20 or (cp >= 0x7f and cp < 0xa0)) return false;
    }
    return true;
}

fn validMode(mode: []const u8) bool {
    if (mode.len == 0 or mode.len > max_mode_bytes) return false;
    for (mode) |c| if (!std.ascii.isLower(c) and c != '-') return false;
    return true;
}

fn sample() Contact {
    return .{
        .id = "x7Qm2Kd9Bt4R",
        .title = "backend",
        .folder = "/Users/example/shop/api",
        .mode = "auto",
        .state = .idle,
        .activity_ms = 1_765_770_000_000,
        .pid = 4242,
        .started_ms = 1_765_769_000_000,
        .host = "studio",
    };
}

fn encoded(alloc: std.mem.Allocator, contact: Contact) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try encode(contact, &out.writer);
    return out.toOwnedSlice();
}

test "a record reads back as the contact it was written from" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Contact{ sample(), blk: {
        var untitled = sample();
        untitled.title = "";
        untitled.state = .working;
        untitled.title = "ünïcode 名前 \u{1F600}";
        break :blk untitled;
    } }) |contact| {
        const bytes = try encoded(a, contact);
        const back = try decode(a, bytes);
        try std.testing.expectEqualDeep(contact, back);
    }
}

test "a record of another version is incompatible, whatever else it holds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.Incompatible, decode(arena.allocator(), "{\"version\":2,\"id\":7}"));
    try std.testing.expectError(error.Incompatible, decode(arena.allocator(), "{\"version\":0}"));
    try std.testing.expectError(error.Invalid, decode(arena.allocator(), "{\"id\":\"x\"}"));
    try std.testing.expectError(error.Invalid, decode(arena.allocator(), "{\"version\":\"1\"}"));
}

test "a record a later fx extended still reads, and unknown fields are ignored" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try encoded(a, sample());
    const extended = try std.mem.concat(a, u8, &.{ bytes[0 .. bytes.len - 1], ",\"mailbox\":{\"kind\":\"later\"}}" });
    try std.testing.expectEqualDeep(sample(), try decode(a, extended));
}

test "decode refuses every field it cannot check" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long_title = try a.alloc(u8, max_title_bytes + 1);
    @memset(long_title, 'x');
    const long_id = try a.alloc(u8, max_id_bytes + 1);
    @memset(long_id, 'a');
    const cases = [_]struct { field: []const u8, value: []const u8 }{
        .{ .field = "id", .value = "\"\"" },
        .{ .field = "id", .value = "\".hidden\"" },
        .{ .field = "id", .value = "\"../escape\"" },
        .{ .field = "id", .value = try a.print("\"{s}\"", .{long_id}) },
        .{ .field = "title", .value = "\"red\\u001b[31m\"" },
        .{ .field = "title", .value = "\"bell\\u0007\"" },
        .{ .field = "title", .value = "\"c1\\u009b\"" },
        .{ .field = "title", .value = "\"nul\\u0000\"" },
        .{ .field = "title", .value = try a.print("\"{s}\"", .{long_title}) },
        .{ .field = "folder", .value = "\"relative/path\"" },
        .{ .field = "folder", .value = "\"\"" },
        .{ .field = "mode", .value = "\"Ask\"" },
        .{ .field = "mode", .value = "\"\"" },
        .{ .field = "state", .value = "\"busy\"" },
        .{ .field = "pid", .value = "0" },
        .{ .field = "pid", .value = "99999999999" },
        .{ .field = "activity_ms", .value = "-1" },
        .{ .field = "started_ms", .value = "1.5" },
        .{ .field = "host", .value = "\"\"" },
        .{ .field = "title", .value = "null" },
    };
    for (cases) |case| {
        var record: std.Io.Writer.Allocating = .init(a);
        const s = sample();
        try record.writer.print(
            "{{\"version\":1,\"id\":\"{s}\",\"title\":\"{s}\",\"folder\":\"{s}\",\"mode\":\"{s}\",\"state\":\"idle\",\"activity_ms\":1,\"pid\":2,\"started_ms\":3,\"host\":\"{s}\",\"{s}\":{s}}}",
            .{ s.id, s.title, s.folder, s.mode, s.host, case.field, case.value },
        );
        // A repeated key: the later value is the one std.json keeps, or it
        // refuses the record; either way the bad value never reads as valid.
        const result = decode(a, record.written());
        if (result) |contact| {
            std.debug.print("accepted bad {s}={s}: {any}\n", .{ case.field, case.value, contact });
            return error.TestUnexpectedResult;
        } else |err| try std.testing.expectEqual(error.Invalid, err);
    }
    try std.testing.expectError(error.Invalid, decode(a, "{\"version\":1,\"id\":\"\xff\"}"));
    try std.testing.expectError(error.Invalid, decode(a, "not json"));
    try std.testing.expectError(error.Invalid, decode(a, "[1]"));
    const huge = try a.alloc(u8, max_record_bytes + 1);
    @memset(huge, ' ');
    try std.testing.expectError(error.Invalid, decode(a, huge));
}

test "recordTitle makes any title one a record holds" {
    var buf: [max_title_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("backend", recordTitle("backend", &buf));
    try std.testing.expectEqualStrings(" [31mred bell ", recordTitle("\x1b[31mred bell\x07", &buf));
    try std.testing.expectEqualStrings("c1  x", recordTitle("c1 \u{9b}x", &buf));
    try std.testing.expectEqualStrings("ok", recordTitle("ok\xffrest", &buf));
    try std.testing.expectEqualStrings("名前", recordTitle("名前", &buf));
    // "é" is two bytes: a title of them fills the record's limit exactly.
    var long: [max_title_bytes + 2]u8 = undefined;
    for (0..long.len / 2) |index| @memcpy(long[index * 2 ..][0..2], "é");
    try std.testing.expectEqual(@as(usize, max_title_bytes), recordTitle(&long, &buf).len);
    // One byte before them, and the cut falls between two characters.
    var odd: [max_title_bytes + 1]u8 = undefined;
    odd[0] = 'x';
    for (0..max_title_bytes / 2) |index| @memcpy(odd[1 + index * 2 ..][0..2], "é");
    try std.testing.expectEqual(@as(usize, max_title_bytes - 1), recordTitle(&odd, &buf).len);
    var contact = sample();
    contact.title = recordTitle(&odd, &buf);
    try std.testing.expect(valid(contact));
}

test "encode refuses a contact decode would refuse" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var bad = sample();
    bad.title = "tab\there";
    try std.testing.expectError(error.Invalid, encode(bad, &out.writer));
    bad = sample();
    bad.folder = "shop";
    try std.testing.expectError(error.Invalid, encode(bad, &out.writer));
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
}

/// One past the longest record, so a fuzzed input can be too long.
const contact_decode_buffer_bytes = max_record_bytes + 1;

fn fuzzDecode(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [contact_decode_buffer_bytes]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const contact = decode(arena.allocator(), bytes) catch return;
    // What decodes is a contact fx would write, and it writes back the same.
    try std.testing.expect(valid(contact));
    const again = try encoded(arena.allocator(), contact);
    try std.testing.expectEqualDeep(contact, try decode(arena.allocator(), again));
}

test "an Intercom contact record decodes or is refused on fuzzed bytes, and what decodes writes back the same" {
    try std.testing.fuzz({}, fuzzDecode, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"version\":1,\"id\":\"x7Qm2Kd9Bt4R\",\"title\":\"backend\",\"folder\":\"/Users/example/shop\",\"mode\":\"auto\",\"state\":\"idle\",\"activity_ms\":1,\"pid\":2,\"started_ms\":3,\"host\":\"studio\"}",
            "{\"version\":1,\"id\":\"a\",\"title\":\"\",\"folder\":\"/\",\"mode\":\"ask\",\"state\":\"working\",\"activity_ms\":0,\"pid\":1,\"started_ms\":0,\"host\":\"h\",\"later\":[1,{}]}",
            "{\"version\":2,\"id\":{}}",
            "{\"version\":1,\"id\":\"a\",\"title\":\"\\u001b]0;x\\u0007\",\"folder\":\"/\",\"mode\":\"ask\",\"state\":\"idle\",\"activity_ms\":0,\"pid\":1,\"started_ms\":0,\"host\":\"h\"}",
            "{\"version\":1,\"id\":\"../a\"}",
            "\xff\x00{",
            "[]",
        }) ++ @import("fuzz_corpus").intercom_contact.*),
    });
}

test "the intercom_contact fuzz target's saved inputs fit its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").intercom_contact, contact_decode_buffer_bytes);
}
