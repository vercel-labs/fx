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
const max_folder_bytes = 4096;
const max_mode_bytes = 32;
/// The longest host name a record holds, as POSIX's HOST_NAME_MAX.
pub const max_host_bytes = 255;
/// Maximum POSIX `AF_UNIX` `sun_path` length excluding trailing NUL.
pub const max_doorbell_bytes = 103;

pub const State = enum { working, idle };
pub const Blocked = enum { permission, question, hold };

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
    /// Why a session is currently blocked waiting on the user, if any.
    blocked: ?Blocked = null,
    /// Optional local Unix datagram doorbell socket path.
    doorbell: ?[]const u8 = null,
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

/// Whether `folder` can name a contact's working folder: a non-empty absolute
/// POSIX path of at most `max_folder_bytes` with no control characters.
pub fn validFolder(folder: []const u8) bool {
    return printable(folder, max_folder_bytes, false) and std.Io.Dir.path.isAbsolutePosix(folder);
}

/// Whether `contact` is one a record can hold, as `decode` checks it.
pub fn valid(contact: Contact) bool {
    const doorbell_ok = if (contact.doorbell) |db| validDoorbellPath(db) else true;
    return validId(contact.id) and
        printable(contact.title, max_title_bytes, true) and
        validFolder(contact.folder) and
        validMode(contact.mode) and
        printable(contact.host, max_host_bytes, false) and
        contact.activity_ms >= 0 and contact.started_ms >= 0 and contact.pid > 0 and
        doorbell_ok;
}

/// `raw` sanitized for a contact's host field, falling back to `"unknown"` when
/// empty after sanitization.
pub fn recordHost(raw: []const u8, buf: *[max_host_bytes]u8) []const u8 {
    var len: usize = 0;
    var index: usize = 0;
    while (index < raw.len) {
        const width = std.unicode.utf8ByteSequenceLength(raw[index]) catch break;
        if (index + width > raw.len) break;
        const cp = decodeOne(raw[index..][0..width]) catch break;
        if (isControl(cp)) {
            if (len + 1 > buf.len) break;
            buf[len] = ' ';
            len += 1;
        } else {
            if (len + width > buf.len) break;
            @memcpy(buf[len..][0..width], raw[index..][0..width]);
            len += width;
        }
        index += width;
    }
    const trimmed = std.mem.trim(u8, buf[0..len], " ");
    if (trimmed.len > 0) {
        if (trimmed.ptr != buf.ptr) @memmove(buf[0..trimmed.len], trimmed);
        return buf[0..trimmed.len];
    }
    const fallback = "unknown";
    @memcpy(buf[0..fallback.len], fallback);
    return buf[0..fallback.len];
}

/// `raw` as a record's title: each control character as a space, cut at a
/// character boundary to `max_title_bytes`, and invalid UTF-8 dropped from
/// the first bad byte. Borrows `buf`.
pub fn recordTitle(raw: []const u8, buf: *[max_title_bytes]u8) []const u8 {
    var len: usize = 0;
    var index: usize = 0;
    while (index < raw.len) {
        const width = std.unicode.utf8ByteSequenceLength(raw[index]) catch break;
        if (index + width > raw.len) break;
        const cp = decodeOne(raw[index..][0..width]) catch break;
        if (isControl(cp)) {
            if (len + 1 > buf.len) break;
            buf[len] = ' ';
            len += 1;
        } else {
            if (len + width > buf.len) break;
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
    try std.json.Stringify.value(WireEncode{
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
        .blocked = if (contact.blocked) |b| @tagName(b) else null,
        .doorbell = contact.doorbell,
    }, .{ .emit_null_optional_fields = false }, writer);
}

/// Reads one record. Strings are always allocated in `arena` (never aliasing
/// `bytes`), which the caller frees; on an error it may hold partial work.
pub fn decode(arena: std.mem.Allocator, bytes: []const u8) DecodeError!Contact {
    if (bytes.len > max_record_bytes) return error.Invalid;
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.Invalid;
    const options: std.json.ParseOptions = .{
        .ignore_unknown_fields = true,
        .max_value_len = max_record_bytes,
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
    };
    // The version first, so a later format can change any other field.
    const Versioned = struct { version: ?StrictInt(i64) = null };
    const head = std.json.parseFromSliceLeaky(Versioned, arena, bytes, .{
        .ignore_unknown_fields = true,
        .max_value_len = max_record_bytes,
        .duplicate_field_behavior = .@"error",
    }) catch |err| return parseError(err);
    const found = (head.version orelse return error.Invalid).value;
    if (found != version) return error.Incompatible;
    const wire = std.json.parseFromSliceLeaky(WireDecode, arena, bytes, options) catch |err| return parseError(err);
    const state = std.meta.stringToEnum(State, wire.state.value) orelse return error.Invalid;
    // Lenient optional decoding via streaming `LenientString` (skips non-string
    // values without building `std.json.Value` DOM trees in `arena`).
    const blocked: ?Blocked = if (wire.blocked.value) |s| std.meta.stringToEnum(Blocked, s) else null;
    const doorbell: ?[]const u8 = if (wire.doorbell.value) |s| if (validDoorbellPath(s)) s else null else null;
    const contact: Contact = .{
        .id = wire.id.value,
        .title = wire.title.value,
        .folder = wire.folder.value,
        .mode = wire.mode.value,
        .state = state,
        .activity_ms = wire.activity_ms.value,
        .pid = wire.pid.value,
        .started_ms = wire.started_ms.value,
        .host = wire.host.value,
        .blocked = blocked,
        .doorbell = doorbell,
    };
    if (!valid(contact)) return error.Invalid;
    return contact;
}

const WireEncode = struct {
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
    blocked: ?[]const u8 = null,
    doorbell: ?[]const u8 = null,
};

fn LenientString(comptime max_len: usize) type {
    return struct {
        value: ?[]const u8 = null,

        pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!@This() {
            _ = options;
            const peek = try source.peekNextTokenType();
            if (peek != .string) {
                try source.skipValue();
                return .{ .value = null };
            }
            var buf: [max_len]u8 = undefined;
            var len: usize = 0;
            var overflow = false;
            while (true) {
                const tok = try source.next();
                const chunk: []const u8 = switch (tok) {
                    .string => |s| s,
                    .partial_string => |s| s,
                    .partial_string_escaped_1 => |*a| a[0..],
                    .partial_string_escaped_2 => |*a| a[0..],
                    .partial_string_escaped_3 => |*a| a[0..],
                    .partial_string_escaped_4 => |*a| a[0..],
                    else => return error.UnexpectedToken,
                };
                if (!overflow) {
                    if (len + chunk.len <= max_len) {
                        @memcpy(buf[len..][0..chunk.len], chunk);
                        len += chunk.len;
                    } else {
                        overflow = true;
                    }
                }
                if (tok == .string) break;
            }
            if (overflow) return .{ .value = null };
            return .{ .value = try allocator.dupe(u8, buf[0..len]) };
        }
    };
}

/// JSON string only (rejects `std.json`'s byte-array coercion for `[]const u8`,
/// keeping `core/intercom/` `std`-only).
pub const StrictString = struct {
    value: []const u8,

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) std.json.ParseError(@TypeOf(source.*))!StrictString {
        if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
        return switch (try source.nextAllocMax(allocator, options.allocate.?, options.max_value_len.?)) {
            inline .string, .allocated_string => |s| .{ .value = s },
            else => error.UnexpectedToken,
        };
    }
};

/// JSON integer number only (rejects quoted strings, `-0`, floats, scientific
/// notation, and `f128` rounding).
pub fn StrictInt(comptime T: type) type {
    return struct {
        value: T,

        pub fn jsonParse(
            allocator: std.mem.Allocator,
            source: anytype,
            options: std.json.ParseOptions,
        ) std.json.ParseError(@TypeOf(source.*))!@This() {
            if (try source.peekNextTokenType() != .number) return error.UnexpectedToken;
            const token = try source.nextAllocMax(allocator, .alloc_if_needed, options.max_value_len.?);
            defer switch (token) {
                .allocated_number => |s| allocator.free(s),
                else => {},
            };
            const slice = switch (token) {
                inline .number, .allocated_number => |s| s,
                else => return error.UnexpectedToken,
            };
            if (!std.json.isNumberFormattedLikeAnInteger(slice)) return error.InvalidNumber;
            return .{ .value = try std.fmt.parseInt(T, slice, 10) };
        }
    };
}

const WireDecode = struct {
    version: StrictInt(i64),
    id: StrictString,
    title: StrictString,
    folder: StrictString,
    mode: StrictString,
    state: StrictString,
    activity_ms: StrictInt(i64),
    pid: StrictInt(i32),
    started_ms: StrictInt(i64),
    host: StrictString,
    blocked: LenientString(32) = .{},
    doorbell: LenientString(max_doorbell_bytes) = .{},
};

/// Whether `path` is a non-root, printable, NUL-free absolute POSIX path of at
/// most `max_doorbell_bytes` with no trailing `/`, `//`, `.`, or `..` segments.
pub fn validAbsDirPrefix(path: []const u8) bool {
    if (!printable(path, max_doorbell_bytes, false)) return false;
    if (!std.Io.Dir.path.isAbsolutePosix(path)) return false;
    if (path.len <= 1 or path[path.len - 1] == '/') return false;
    var it = std.mem.splitScalar(u8, path[1..], '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

/// Whether `path` matches one of Intercom's two doorbell socket layouts:
/// `<prefix>/d/<16 lowercase hex>` or `<prefix>/fx-ic-<16 lowercase hex>/d`,
/// where `<prefix>` is a valid non-root absolute POSIX directory path.
pub fn validDoorbellPath(path: []const u8) bool {
    if (!validAbsDirPrefix(path)) return false;
    const last_slash = std.mem.findScalarLast(u8, path, '/') orelse return false;
    const parent = path[0..last_slash];
    const leaf = path[last_slash + 1 ..];
    if (isLowerHex16(leaf) and std.mem.endsWith(u8, parent, "/d")) {
        return parent.len >= 4;
    }
    if (std.mem.eql(u8, leaf, "d")) {
        const fb_slash = std.mem.findScalarLast(u8, parent, '/') orelse return false;
        const fb_dir = parent[fb_slash + 1 ..];
        const prefix = "fx-ic-";
        return fb_slash >= 2 and
            fb_dir.len == prefix.len + 16 and
            std.mem.startsWith(u8, fb_dir, prefix) and
            isLowerHex16(fb_dir[prefix.len..]);
    }
    return false;
}

fn isLowerHex16(slice: []const u8) bool {
    if (slice.len != 16) return false;
    for (slice) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    }
    return true;
}

fn parseError(err: anyerror) DecodeError {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
}

fn isControl(cp: u21) bool {
    return cp < 0x20 or (cp >= 0x7f and cp < 0xa0);
}

/// Whether `text` is valid UTF-8 of at most `max` bytes with no control
/// character: C0, DEL, or C1. A reader still makes it terminal-safe before
/// it draws it, as it does all outside text.
fn printable(text: []const u8, max: usize, allow_empty: bool) bool {
    if (text.len > max or (text.len == 0 and !allow_empty)) return false;
    var it = (std.unicode.Utf8View.init(text) catch return false).iterator();
    while (it.nextCodepoint()) |cp| {
        if (isControl(cp)) return false;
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
    var untitled = sample();
    untitled.title = "";
    var unicode_working = sample();
    unicode_working.state = .working;
    unicode_working.title = "ünïcode 名前 \u{1F600}";
    unicode_working.blocked = .hold;
    unicode_working.doorbell = "/tmp/fx-ic-0123456789abcdef/d";
    for ([_]Contact{ sample(), untitled, unicode_working }) |contact| {
        const bytes = try encoded(a, contact);
        const mutable = try a.dupe(u8, bytes);
        const back = try decode(a, mutable);
        // Verify `.alloc_always`: clobbering the input buffer does not corrupt `back`.
        @memset(mutable, ' ');
        try std.testing.expectEqualDeep(contact, back);
    }
    // Optional null fields are omitted from JSON output.
    const plain = try encoded(a, sample());
    try std.testing.expect(std.mem.find(u8, plain, "\"blocked\"") == null);
    try std.testing.expect(std.mem.find(u8, plain, "\"doorbell\"") == null);
}

test "a record of another version is incompatible, whatever else it holds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.Incompatible, decode(arena.allocator(), "{\"version\":2,\"id\":7}"));
    try std.testing.expectError(error.Incompatible, decode(arena.allocator(), "{\"version\":0}"));
    try std.testing.expectError(error.Invalid, decode(arena.allocator(), "{\"id\":\"x\"}"));
    try std.testing.expectError(error.Invalid, decode(arena.allocator(), "{\"version\":\"1\"}"));
    try std.testing.expectError(error.Invalid, decode(arena.allocator(), "{\"version\":\"2\"}"));
    try std.testing.expectError(error.Invalid, decode(arena.allocator(), "{\"version\":2.0}"));
    try std.testing.expectError(error.Invalid, decode(arena.allocator(), "{\"version\":2e0}"));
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
        .{ .field = "version", .value = "\"1\"" },
        .{ .field = "version", .value = "\"+1\"" },
        .{ .field = "version", .value = "\"0x1.0p0\"" },
        .{ .field = "version", .value = "1.0" },
        .{ .field = "version", .value = "1e0" },
        .{ .field = "version", .value = "1.00000000000000000000000000000000000000001" },
        .{ .field = "pid", .value = "\"1\"" },
        .{ .field = "pid", .value = "\"4_2\"" },
        .{ .field = "pid", .value = "\"0x1e0\"" },
        .{ .field = "pid", .value = "1.0" },
        .{ .field = "activity_ms", .value = "-0" },
        .{ .field = "activity_ms", .value = "1e18" },
        .{ .field = "activity_ms", .value = "1e-5000" },
        .{ .field = "started_ms", .value = "\"0\"" },
        .{ .field = "id", .value = "[97]" },
        .{ .field = "id", .value = "[\"97\"]" },
        .{ .field = "title", .value = "[]" },
        .{ .field = "folder", .value = "[47]" },
        .{ .field = "mode", .value = "[97,115,107]" },
        .{ .field = "state", .value = "[105,100,108,101]" },
        .{ .field = "host", .value = "[104]" },
    };
    // Duplicate keys and individual bad fields are both rejected.
    for (cases) |case| {
        var dup_record: std.Io.Writer.Allocating = .init(a);
        const s = sample();
        try dup_record.writer.print(
            "{{\"version\":1,\"id\":\"{s}\",\"title\":\"{s}\",\"folder\":\"{s}\",\"mode\":\"{s}\",\"state\":\"idle\",\"activity_ms\":1,\"pid\":2,\"started_ms\":3,\"host\":\"{s}\",\"{s}\":{s}}}",
            .{ s.id, s.title, s.folder, s.mode, s.host, case.field, case.value },
        );
        try std.testing.expectError(error.Invalid, decode(a, dup_record.written()));

        var single: std.Io.Writer.Allocating = .init(a);
        try single.writer.writeAll("{");
        const fields = [_]struct { k: []const u8, v: []const u8 }{
            .{ .k = "version", .v = "1" },
            .{ .k = "id", .v = "\"x7Qm2Kd9Bt4R\"" },
            .{ .k = "title", .v = "\"backend\"" },
            .{ .k = "folder", .v = "\"/Users/example/shop/api\"" },
            .{ .k = "mode", .v = "\"auto\"" },
            .{ .k = "state", .v = "\"idle\"" },
            .{ .k = "activity_ms", .v = "1" },
            .{ .k = "pid", .v = "2" },
            .{ .k = "started_ms", .v = "3" },
            .{ .k = "host", .v = "\"studio\"" },
        };
        for (fields, 0..) |f, idx| {
            if (idx > 0) try single.writer.writeByte(',');
            const val = if (std.mem.eql(u8, f.k, case.field)) case.value else f.v;
            try single.writer.print("\"{s}\":{s}", .{ f.k, val });
        }
        try single.writer.writeByte('}');
        try std.testing.expectError(error.Invalid, decode(a, single.written()));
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
    // A 2-byte C1 control char at the last slot expands to a 1-byte space and fits.
    var trailing_c1: [max_title_bytes + 1]u8 = undefined;
    @memset(trailing_c1[0 .. max_title_bytes - 1], 'a');
    trailing_c1[max_title_bytes - 1] = 0xc2;
    trailing_c1[max_title_bytes] = 0x9b;
    const fitted = recordTitle(&trailing_c1, &buf);
    try std.testing.expectEqual(@as(usize, max_title_bytes), fitted.len);
    try std.testing.expectEqual(@as(u8, ' '), fitted[max_title_bytes - 1]);
    // recordHost always copies the result into host_buf (including "unknown" fallback and trimmed input).
    var host_buf: [max_host_bytes]u8 = @splat(0xaa);
    const h_empty = recordHost("", &host_buf);
    try std.testing.expectEqualStrings("unknown", h_empty);
    try std.testing.expectEqual(@intFromPtr(&host_buf), @intFromPtr(h_empty.ptr));
    const h_ctrl = recordHost("\x07\x1b", &host_buf);
    try std.testing.expectEqualStrings("unknown", h_ctrl);
    try std.testing.expectEqual(@intFromPtr(&host_buf), @intFromPtr(h_ctrl.ptr));
    const h_pad = recordHost("  studio  ", &host_buf);
    try std.testing.expectEqualStrings("studio", h_pad);
    try std.testing.expectEqual(@intFromPtr(&host_buf), @intFromPtr(h_pad.ptr));
    // Unknown blocked value and nested arrays decode leniently to null without allocating a Value DOM.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const unknown_blocked = try decode(arena.allocator(), "{\"version\":1,\"id\":\"a\",\"title\":\"\",\"folder\":\"/\",\"mode\":\"ask\",\"state\":\"idle\",\"activity_ms\":0,\"pid\":1,\"started_ms\":0,\"host\":\"h\",\"blocked\":\"future_reason\",\"launch_id\":[[1,2]],\"doorbell\":\"/tmp/../x\"}");
    try std.testing.expect(unknown_blocked.blocked == null);
    try std.testing.expect(unknown_blocked.doorbell == null);
    try std.testing.expect(!validDoorbellPath("/"));
    try std.testing.expect(!validDoorbellPath("/tmp/"));
    try std.testing.expect(!validDoorbellPath("/tmp//a"));
    try std.testing.expect(!validDoorbellPath("/tmp/../a"));
    try std.testing.expect(!validDoorbellPath("/tmp/fx.sock"));
    try std.testing.expect(!validDoorbellPath("/dev/log"));
    try std.testing.expect(!validDoorbellPath("/d/0123456789abcdef"));
    try std.testing.expect(!validDoorbellPath("/fx-ic-0123456789abcdef/d"));
    try std.testing.expect(!validDoorbellPath("/tmp/d/0123456789ABCDEF"));
    try std.testing.expect(!validDoorbellPath("/tmp/fx-ic-0123456789ABCDEF/d"));
    try std.testing.expect(!validDoorbellPath("/tmp/d/0123456789abcde"));
    try std.testing.expect(!validDoorbellPath("/tmp/../tmp/d/0123456789abcdef"));
    try std.testing.expect(validDoorbellPath("/tmp/fx-ic-0123456789abcdef/d"));
    try std.testing.expect(validDoorbellPath("/Users/example/s/d/0123456789abcdef"));
    try std.testing.expect(validAbsDirPrefix("/tmp"));
    try std.testing.expect(!validAbsDirPrefix("/"));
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
    try std.testing.expect(validFolder("/Users/example/shop"));
    try std.testing.expect(!validFolder("relative"));
    try std.testing.expect(!validFolder("/tmp/dir\nline2"));
    try std.testing.expect(!validFolder("/tmp/dir\x1b[31m"));
}

test "worst-case valid contact fits in max_record_bytes and exact boundary records decode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const max_contact: Contact = .{
        .id = fuzzRepeatedSeed("", 'a', max_id_bytes, ""),
        .title = fuzzRepeatedSeed("", '"', max_title_bytes, ""),
        .folder = fuzzRepeatedSeed("/", '\\', max_folder_bytes - 1, ""),
        .mode = fuzzRepeatedSeed("", 'a', max_mode_bytes, ""),
        .state = .working,
        .activity_ms = std.math.maxInt(i64),
        .pid = std.math.maxInt(i32),
        .started_ms = std.math.maxInt(i64),
        .host = fuzzRepeatedSeed("", '"', max_host_bytes, ""),
        .blocked = .permission,
        .doorbell = fuzzRepeatedSeed("/", '"', max_doorbell_bytes - 20, "/d/0123456789abcdef"),
    };
    try std.testing.expect(valid(max_contact));
    var fixed_buf: [max_record_bytes]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&fixed_buf);
    try encode(max_contact, &writer);
    try std.testing.expectEqual(@as(usize, 11_298), writer.buffered().len);
    try std.testing.expectEqualDeep(max_contact, try decode(a, writer.buffered()));

    const exact = fuzzRepeatedSeed(fuzz_valid_prefix, ' ', max_record_bytes - fuzz_valid_prefix.len - 1, "}");
    try std.testing.expectEqual(@as(usize, max_record_bytes), exact.len);
    _ = try decode(a, exact);
    const over = fuzzRepeatedSeed(fuzz_valid_prefix, ' ', max_record_bytes - fuzz_valid_prefix.len, "}");
    try std.testing.expectEqual(@as(usize, max_record_bytes + 1), over.len);
    try std.testing.expectError(error.Invalid, decode(a, over));
}

/// One past the longest record, so a fuzzed input can be too long.
const contact_decode_buffer_bytes = max_record_bytes + 1;
const fuzz_valid_prefix = "{\"version\":1,\"id\":\"a\",\"title\":\"\",\"folder\":\"/\",\"mode\":\"ask\",\"state\":\"idle\",\"activity_ms\":0,\"pid\":1,\"started_ms\":0,\"host\":\"h\"";

fn fuzzRepeatedSeed(comptime prefix: []const u8, comptime byte: u8, comptime count: usize, comptime suffix: []const u8) []const u8 {
    return comptime blk: {
        const mid: [count]u8 = @splat(byte);
        const out = prefix[0..prefix.len].* ++ mid ++ suffix[0..suffix.len].*;
        break :blk &out;
    };
}

fn aliasesSlice(field: []const u8, backing: []const u8) bool {
    if (field.len == 0 or backing.len == 0) return false;
    const f_start = @intFromPtr(field.ptr);
    const b_start = @intFromPtr(backing.ptr);
    return f_start < b_start + backing.len and b_start < f_start + field.len;
}

fn expectSanitized(out: []const u8, buf: []const u8, allow_empty: bool) !void {
    try std.testing.expectEqual(@intFromPtr(buf.ptr), @intFromPtr(out.ptr));
    try std.testing.expect(out.len <= buf.len);
    if (!allow_empty) try std.testing.expect(out.len > 0);
    try std.testing.expect(std.unicode.utf8ValidateSlice(out));
    try std.testing.expect(printable(out, buf.len, allow_empty));
}

fn fuzzDecode(_: void, smith: *std.testing.Smith) anyerror!void {
    const fuzz_seed = @import("fuzz_seed");
    var buffer: [contact_decode_buffer_bytes]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];

    // Exercise sanitizers and validators on every fuzzed slice.
    var host_buf: [max_host_bytes]u8 = undefined;
    const host = recordHost(bytes, &host_buf);
    try expectSanitized(host, &host_buf, false);
    try std.testing.expect(host[0] != ' ' and host[host.len - 1] != ' ');
    var host_buf2: [max_host_bytes]u8 = undefined;
    try fuzz_seed.expectEqualEscaped(host, recordHost(host, &host_buf2));

    var title_buf: [max_title_bytes]u8 = undefined;
    const title = recordTitle(bytes, &title_buf);
    try expectSanitized(title, &title_buf, true);
    var title_buf2: [max_title_bytes]u8 = undefined;
    try fuzz_seed.expectEqualEscaped(title, recordTitle(title, &title_buf2));

    var probe = sample();
    probe.host = host;
    probe.title = title;
    try std.testing.expect(valid(probe));

    if (validDoorbellPath(bytes)) {
        try std.testing.expect(validAbsDirPrefix(bytes));
        try std.testing.expect(bytes.len >= 21 and bytes.len <= max_doorbell_bytes);
        try std.testing.expect(bytes[0] == '/' and bytes[bytes.len - 1] != '/');
        try std.testing.expect(std.mem.find(u8, bytes, "//") == null);
        try std.testing.expect(std.mem.find(u8, bytes, "/./") == null);
        try std.testing.expect(std.mem.find(u8, bytes, "/../") == null);
        try std.testing.expect(!std.mem.endsWith(u8, bytes, "/."));
        try std.testing.expect(!std.mem.endsWith(u8, bytes, "/.."));
        try std.testing.expect(printable(bytes, max_doorbell_bytes, false));
    }
    if (validMode(bytes)) {
        try std.testing.expect(bytes.len >= 1 and bytes.len <= max_mode_bytes);
    }

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const input_utf8 = std.unicode.utf8ValidateSlice(bytes);
    const contact = decode(arena.allocator(), bytes) catch |err| {
        if (bytes.len > max_record_bytes or !input_utf8) {
            try std.testing.expectEqual(error.Invalid, err);
        }
        return;
    };
    // What decodes is within limits, owned by `arena`, fits `max_record_bytes`
    // when encoded (matching `Offer.write`), omits null/derived fields, and is canonical.
    try std.testing.expect(bytes.len <= max_record_bytes and input_utf8);
    try std.testing.expect(valid(contact));
    for ([_][]const u8{
        contact.id,
        contact.title,
        contact.folder,
        contact.mode,
        contact.host,
        contact.doorbell orelse "",
    }) |field| try std.testing.expect(!aliasesSlice(field, bytes));
    var out_buf: [max_record_bytes]u8 = undefined;
    var out_writer: std.Io.Writer = .fixed(&out_buf);
    try encode(contact, &out_writer);
    const again = out_writer.buffered();
    if (contact.blocked == null) try std.testing.expect(std.mem.find(u8, again, ",\"blocked\":") == null);
    try std.testing.expect(std.mem.find(u8, again, ",\"launch_id\":") == null);
    if (contact.doorbell == null) try std.testing.expect(std.mem.find(u8, again, ",\"doorbell\":") == null);
    try std.testing.expect(std.mem.find(u8, again, ",\"handle\":") == null);
    @memset(bytes, '!');
    const back = try decode(arena.allocator(), again);
    try std.testing.expectEqualDeep(contact, back);
    var canonical_buf: [max_record_bytes]u8 = undefined;
    var canonical_writer: std.Io.Writer = .fixed(&canonical_buf);
    try encode(back, &canonical_writer);
    try fuzz_seed.expectEqualEscaped(again, canonical_writer.buffered());
}

test "an Intercom contact record decodes or is refused on fuzzed bytes, and what decodes writes back the same" {
    @setEvalBranchQuota(100_000);
    const p = fuzz_valid_prefix;
    try std.testing.fuzz({}, fuzzDecode, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"version\":1,\"id\":\"x7Qm2Kd9Bt4R\",\"title\":\"backend\",\"folder\":\"/Users/example/shop\",\"mode\":\"auto\",\"state\":\"idle\",\"activity_ms\":1,\"pid\":2,\"started_ms\":3,\"host\":\"studio\"}",
            "{\"version\":1,\"id\":\"a\",\"title\":\"\",\"folder\":\"/\",\"mode\":\"ask\",\"state\":\"working\",\"activity_ms\":0,\"pid\":1,\"started_ms\":0,\"host\":\"h\",\"later\":[1,{}]}",
            "{\"version\":2,\"id\":{}}",
            "{\"version\":1,\"id\":\"a\",\"title\":\"\\u001b]0;x\\u0007\",\"folder\":\"/\",\"mode\":\"ask\",\"state\":\"idle\",\"activity_ms\":0,\"pid\":1,\"started_ms\":0,\"host\":\"h\"}",
            "{\"version\":1,\"id\":\"../a\"}",
            "\xff\x00{",
            "[]",
            // v2 optional fields: valid enum variants, launch_id, doorbell, and derived-only handle.
            p ++ ",\"blocked\":\"permission\",\"launch_id\":\"launch-1_a.2\",\"doorbell\":\"/tmp/fx.sock\"}",
            p ++ ",\"blocked\":\"question\",\"doorbell\":\"/tmp/.sock\"}",
            p ++ ",\"blocked\":\"h\\u006fld\",\"launch_id\":\"l\\u0031\",\"doorbell\":\"/tmp/\\u0061\"}",
            p ++ ",\"handle\":\"round-yak\",\"blocked\":\"future_reason\"}",
            p ++ ",\"handle\":{\"nested\":[1,2]},\"doorbell\":\"/tmp/\\\"q\\\\s\"}",
            // LenientString wrong JSON types, escapes, and length boundaries.
            p ++ ",\"blocked\":null,\"launch_id\":true,\"doorbell\":false}",
            p ++ ",\"blocked\":0,\"launch_id\":1.5,\"doorbell\":[]}",
            p ++ ",\"blocked\":{},\"launch_id\":[[1,2]],\"doorbell\":{\"a\":1,\"a\":2}}",
            p ++ ",\"blocked\":\"\",\"launch_id\":\"\",\"doorbell\":\"\"}",
            p ++ ",\"blocked\":\"\\uD800\"}",
            fuzzRepeatedSeed(p ++ ",\"blocked\":", '[', 256, fuzzRepeatedSeed("", ']', 256, "}")),
            fuzzRepeatedSeed(p ++ ",\"blocked\":\"", 'a', 33, "\"}"),
            fuzzRepeatedSeed(p ++ ",\"launch_id\":\"", 'a', 64, "\"}"),
            fuzzRepeatedSeed(p ++ ",\"launch_id\":\"", 'a', 65, "\"}"),
            fuzzRepeatedSeed(p ++ ",\"doorbell\":\"/", 'a', max_doorbell_bytes - 1, "\"}"),
            fuzzRepeatedSeed(p ++ ",\"doorbell\":\"/", 'a', max_doorbell_bytes, "\"}"),
            // Path traversal, empty segments, NUL, DEL, and C1 controls in doorbell/launch_id/title.
            p ++ ",\"launch_id\":\".\",\"doorbell\":\"/\"}",
            p ++ ",\"launch_id\":\"..\",\"doorbell\":\"/tmp/\"}",
            p ++ ",\"launch_id\":\".hidden\",\"doorbell\":\"//tmp/a\"}",
            p ++ ",\"launch_id\":\"a/b\",\"doorbell\":\"/tmp//a\"}",
            p ++ ",\"doorbell\":\"/tmp/./a\"}",
            p ++ ",\"doorbell\":\"/tmp/../a\"}",
            p ++ ",\"doorbell\":\"/tmp/\\u002e\\u002e/a\"}",
            p ++ ",\"doorbell\":\"/tmp/\\u002f\\u002fa\"}",
            p ++ ",\"doorbell\":\"/tmp/a\\u0000\"}",
            p ++ ",\"doorbell\":\"/tmp/a\\u007f\"}",
            p ++ ",\"doorbell\":\"/tmp/a\\u0085\"}",
            p ++ ",\"doorbell\":\"/tmp/a\\u009b\"}",
            p ++ ",\"blocked\":\"hold\\u0000\",\"launch_id\":\"a\\u0085b\"}",
            "{\"version\":1,\"id\":\"a\",\"title\":\"\\u0085\",\"folder\":\"/\",\"mode\":\"ask\",\"state\":\"idle\",\"activity_ms\":0,\"pid\":1,\"started_ms\":0,\"host\":\"h\"}",
            "{\"version\":1,\"id\":\"a\",\"title\":\"\\u009b\",\"folder\":\"/\",\"mode\":\"ask\",\"state\":\"idle\",\"activity_ms\":0,\"pid\":1,\"started_ms\":0,\"host\":\"h\"}",
            "{\"version\":1,\"id\":\"a\",\"title\":\"\xc2\x85\xc2\x9b\x7f\",\"folder\":\"/\",\"mode\":\"ask\",\"state\":\"idle\",\"activity_ms\":0,\"pid\":1,\"started_ms\":0,\"host\":\"h\"}",
            "{\"version\":1,\"id\":\"a\",\"title\":\"\\uD83D\\uDE00\\u00a0\",\"folder\":\"/\",\"mode\":\"ask\",\"state\":\"idle\",\"activity_ms\":0,\"pid\":1,\"started_ms\":0,\"host\":\"h\"}",
            // Duplicate keys (known, escaped, optional, unknown, nested).
            p ++ ",\"version\":1}",
            p ++ ",\"version\":2}",
            p ++ ",\"\\u0069d\":\"b\"}",
            p ++ ",\"blocked\":1,\"blocked\":\"hold\"}",
            p ++ ",\"blocked\":\"hold\",\"\\u0062locked\":\"hold\"}",
            p ++ ",\"extra\":1,\"extra\":2}",
            p ++ ",\"extra\":{\"k\":1,\"k\":2}}",
            // Exact max_record_bytes boundary and +1 overflow.
            fuzzRepeatedSeed(p, ' ', max_record_bytes - p.len - 1, "}"),
            fuzzRepeatedSeed(p, ' ', max_record_bytes - p.len, "}"),
            // Type confusion, integer limits, version edge cases, and raw sanitizer/UTF-8 inputs.
            "{\"version\":\"1\",\"id\":\"a\",\"title\":\"\",\"folder\":\"/\",\"mode\":\"ask\",\"state\":\"idle\",\"activity_ms\":0,\"pid\":1,\"started_ms\":0,\"host\":\"h\"}",
            "{\"version\":1,\"id\":[97],\"title\":[],\"folder\":[47],\"mode\":[97,115,107],\"state\":[105,100,108,101],\"activity_ms\":1e18,\"pid\":2147483647,\"started_ms\":9223372036854775807,\"host\":[104]}",
            "{\"version\":\"2\"}",
            "{\"version\":-1}",
            "{\"version\":null}",
            "{\"version\":99999999999999999999}",
            p ++ "} trailing",
            "\xef\xbb\xbf" ++ p ++ "}",
            "",
            "\xc0\x80",
            "\xed\xa0\x80",
            "\xf4\x90\x80\x80",
            "/tmp/../a",
            "/tmp//a",
            fuzzRepeatedSeed("", ' ', max_host_bytes, "studio"),
            fuzzRepeatedSeed("", 'a', max_host_bytes - 1, "\xc2\x9b"),
            fuzzRepeatedSeed("", 'a', max_title_bytes - 1, "\xc2\x9b"),
        }) ++ @import("fuzz_corpus").intercom_contact.*),
    });
}

test "the intercom_contact fuzz target's saved inputs fit its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").intercom_contact, contact_decode_buffer_bytes);
}
