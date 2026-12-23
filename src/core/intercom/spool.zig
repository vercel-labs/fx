//! Crash-safe filesystem spool for Intercom peer messages (`std`-only, zero
//! `std.c`).
//!
//! Layout under `<fx home>/intercom/v2/`:
//! - `inbox/<id>/{drain.lock,tmp,new,ack}` (`0o700` dirs, `0o600` files)
//! - `.gc/<id>.<rand16>/` (staged retirement; `drain.lock` is never unlinked in place)
//!
//! Queued filenames inside `new/` are fixed-width 71-byte lowercase hex:
//! `<sent_hex16>-<msg_id32>-<sender_hex16>.json`.

const std = @import("std");
const contact_mod = @import("contact.zig");
const sys = @import("sys.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const inbox_root_name = "inbox";
const gc_root_name = ".gc";
const drain_lock_name = "drain.lock";
const tmp_dir_name = "tmp";
const new_dir_name = "new";
const ack_dir_name = "ack";

const protocol_version: u32 = 1;
const max_message_bytes = 64 * 1024;
const max_body_bytes = 48 * 1024;
const max_ack_bytes = 1024;
const max_reason_bytes = 128;
const max_hop: u8 = 8;
const msg_id_bytes = 32;
const hex16_bytes = 16;
/// `<sent_hex16>-<msg_id32>-<sender_hex16>.json` (16 + 1 + 32 + 1 + 16 + 5 = 71).
const file_name_bytes = hex16_bytes + 1 + msg_id_bytes + 1 + hex16_bytes + 5;
const ack_name_bytes = msg_id_bytes + 5;

const max_total_pending: usize = 32;
const max_per_sender_pending: usize = 8;
const max_new_scan: usize = 256;
const max_ack_files: usize = 256;

const tmp_ttl_ns: i128 = 1 * std.time.ns_per_hour;
const entry_ttl_ns: i128 = 24 * std.time.ns_per_hour;
const unclaimed_ttl_ns: i128 = 7 * 24 * std.time.ns_per_hour;

const SenderMode = enum {
    ask,
    auto,
    @"full-access",

    fn label(self: SenderMode) []const u8 {
        return switch (self) {
            .ask => "ask",
            .auto => "auto",
            .@"full-access" => "full-access",
        };
    }

    fn parse(s: []const u8) ?SenderMode {
        if (std.mem.eql(u8, s, "ask")) return .ask;
        if (std.mem.eql(u8, s, "auto")) return .auto;
        if (std.mem.eql(u8, s, "full-access")) return .@"full-access";
        return null;
    }
};

const Source = enum { peer, cli, external };

const SpoolMessage = struct {
    id: []const u8,
    from_id: []const u8,
    from_mode: SenderMode,
    source: Source = .peer,
    hop: u8 = 0,
    sent_at_ms: i64,
    body: []const u8,
    reply_to: ?[]const u8 = null,
    notify_when_idle: bool = false,
};

const AckStatus = enum { delivered, denied, rejected, expired };

const AckRecord = struct {
    id: []const u8,
    status: AckStatus,
    reason: ?[]const u8 = null,
    at_ms: i64,
};

const DecodeError = error{ Invalid, Incompatible, OutOfMemory };

const WireMessageEncode = struct {
    version: u32,
    id: []const u8,
    from_id: []const u8,
    from_mode: []const u8,
    source: []const u8,
    hop: u8,
    sent_at_ms: i64,
    body: []const u8,
    reply_to: ?[]const u8 = null,
    notify_when_idle: ?bool = null,
};

const WireMessageDecode = struct {
    version: i64,
    id: []const u8,
    from_id: []const u8,
    from_mode: []const u8,
    source: []const u8 = "peer",
    hop: i64 = 0,
    sent_at_ms: i64,
    body: []const u8,
    reply_to: ?[]const u8 = null,
    notify_when_idle: bool = false,
};

const WireAckEncode = struct {
    version: u32,
    id: []const u8,
    status: []const u8,
    reason: ?[]const u8 = null,
    at_ms: i64,
};

const WireAckDecode = struct {
    version: i64,
    id: []const u8,
    status: []const u8,
    reason: ?[]const u8 = null,
    at_ms: i64,
};

fn validMsgId(id: []const u8) bool {
    return id.len == msg_id_bytes and sys.validHexLower(id);
}

fn validFromId(from_id: []const u8) bool {
    return std.mem.eql(u8, from_id, "cli") or contact_mod.validId(from_id);
}

fn validBody(text: []const u8) bool {
    if (text.len == 0 or text.len > max_body_bytes) return false;
    var it = (std.unicode.Utf8View.init(text) catch return false).iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp == '\t' or cp == '\n' or cp == '\r') continue;
        if (cp < 0x20 or (cp >= 0x7f and cp < 0xa0)) return false;
    }
    return true;
}

fn validReason(text: []const u8) bool {
    if (text.len == 0 or text.len > max_reason_bytes) return false;
    var it = (std.unicode.Utf8View.init(text) catch return false).iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x20 or (cp >= 0x7f and cp < 0xa0)) return false;
    }
    return true;
}

fn validMessage(msg: SpoolMessage) bool {
    const reply_ok = if (msg.reply_to) |r| validMsgId(r) else true;
    return validMsgId(msg.id) and
        validFromId(msg.from_id) and
        msg.hop <= max_hop and
        msg.sent_at_ms >= 0 and
        validBody(msg.body) and
        reply_ok;
}

fn validAck(ack: AckRecord) bool {
    const reason_ok = if (ack.reason) |r| validReason(r) else true;
    return validMsgId(ack.id) and ack.at_ms >= 0 and reason_ok;
}

fn encodeMessage(msg: SpoolMessage, writer: *Io.Writer) (Io.Writer.Error || error{Invalid})!void {
    if (!validMessage(msg)) return error.Invalid;
    try std.json.Stringify.value(WireMessageEncode{
        .version = protocol_version,
        .id = msg.id,
        .from_id = msg.from_id,
        .from_mode = msg.from_mode.label(),
        .source = @tagName(msg.source),
        .hop = msg.hop,
        .sent_at_ms = msg.sent_at_ms,
        .body = msg.body,
        .reply_to = msg.reply_to,
        .notify_when_idle = if (msg.notify_when_idle) true else null,
    }, .{ .emit_null_optional_fields = false }, writer);
}

fn decodeMessage(arena: Allocator, bytes: []const u8) DecodeError!SpoolMessage {
    if (bytes.len > max_message_bytes) return error.Invalid;
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.Invalid;
    const Versioned = struct { version: ?i64 = null };
    const head = std.json.parseFromSliceLeaky(Versioned, arena, bytes, .{
        .ignore_unknown_fields = true,
        .max_value_len = max_message_bytes,
        .duplicate_field_behavior = .@"error",
    }) catch |err| return parseError(err);
    const found = head.version orelse return error.Invalid;
    if (found != protocol_version) return error.Incompatible;
    const wire = std.json.parseFromSliceLeaky(WireMessageDecode, arena, bytes, .{
        .ignore_unknown_fields = true,
        .max_value_len = max_message_bytes,
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
    }) catch |err| return parseError(err);
    const mode = SenderMode.parse(wire.from_mode) orelse return error.Invalid;
    const source = std.meta.stringToEnum(Source, wire.source) orelse return error.Invalid;
    if (wire.hop < 0 or wire.hop > max_hop) return error.Invalid;
    const msg: SpoolMessage = .{
        .id = wire.id,
        .from_id = wire.from_id,
        .from_mode = mode,
        .source = source,
        .hop = @intCast(wire.hop),
        .sent_at_ms = wire.sent_at_ms,
        .body = wire.body,
        .reply_to = wire.reply_to,
        .notify_when_idle = wire.notify_when_idle,
    };
    if (!validMessage(msg)) return error.Invalid;
    return msg;
}

fn encodeAck(ack: AckRecord, writer: *Io.Writer) (Io.Writer.Error || error{Invalid})!void {
    if (!validAck(ack)) return error.Invalid;
    try std.json.Stringify.value(WireAckEncode{
        .version = protocol_version,
        .id = ack.id,
        .status = @tagName(ack.status),
        .reason = ack.reason,
        .at_ms = ack.at_ms,
    }, .{ .emit_null_optional_fields = false }, writer);
}

fn decodeAck(arena: Allocator, bytes: []const u8) DecodeError!AckRecord {
    if (bytes.len > max_ack_bytes) return error.Invalid;
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.Invalid;
    const Versioned = struct { version: ?i64 = null };
    const head = std.json.parseFromSliceLeaky(Versioned, arena, bytes, .{
        .ignore_unknown_fields = true,
        .max_value_len = max_ack_bytes,
        .duplicate_field_behavior = .@"error",
    }) catch |err| return parseError(err);
    const found = head.version orelse return error.Invalid;
    if (found != protocol_version) return error.Incompatible;
    const wire = std.json.parseFromSliceLeaky(WireAckDecode, arena, bytes, .{
        .ignore_unknown_fields = true,
        .max_value_len = max_ack_bytes,
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
    }) catch |err| return parseError(err);
    const status = std.meta.stringToEnum(AckStatus, wire.status) orelse return error.Invalid;
    const ack: AckRecord = .{
        .id = wire.id,
        .status = status,
        .reason = wire.reason,
        .at_ms = wire.at_ms,
    };
    if (!validAck(ack)) return error.Invalid;
    return ack;
}

fn parseError(err: anyerror) DecodeError {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
}

fn senderHex16(from_id: []const u8) [hex16_bytes]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(from_id, &digest, .{});
    return std.fmt.bytesToHex(digest[0..8].*, .lower);
}

fn formatFileName(sent_at_ms: i64, msg_id: []const u8, sender_hex: [hex16_bytes]u8, buf: *[file_name_bytes]u8) ?[]const u8 {
    if (sent_at_ms < 0 or !validMsgId(msg_id)) return null;
    const sent_u64: u64 = @intCast(sent_at_ms);
    var be: [8]u8 = undefined;
    std.mem.writeInt(u64, &be, sent_u64, .big);
    const sent_hex = std.fmt.bytesToHex(be, .lower);
    @memcpy(buf[0..16], &sent_hex);
    buf[16] = '-';
    @memcpy(buf[17..49], msg_id);
    buf[49] = '-';
    @memcpy(buf[50..66], &sender_hex);
    @memcpy(buf[66..71], ".json");
    return buf[0..file_name_bytes];
}

const ParsedFileName = struct {
    sent_hex: [hex16_bytes]u8,
    msg_id: [msg_id_bytes]u8,
    sender_hex: [hex16_bytes]u8,
};

fn parseFileName(name: []const u8) ?ParsedFileName {
    if (name.len != file_name_bytes) return null;
    if (name[16] != '-' or name[49] != '-') return null;
    if (!std.mem.eql(u8, name[66..71], ".json")) return null;
    const sent = name[0..16];
    const id = name[17..49];
    const sender = name[50..66];
    if (!sys.validHexLower(sent) or !sys.validHexLower(id) or !sys.validHexLower(sender)) return null;
    return .{
        .sent_hex = sent[0..16].*,
        .msg_id = id[0..32].*,
        .sender_hex = sender[0..16].*,
    };
}

/// Exclusive per-inbox `drain.lock` held lazily after the first frame.
const InboxLock = struct {
    file: Io.File,

    fn acquire(io: Io, inbox_dir: Io.Dir) (error{ Busy, FileLocksUnsupported } || sys.OpenError || sys.LockError)!InboxLock {
        const file = try sys.openOrCreateRegularAt(inbox_dir, drain_lock_name, 0o600);
        errdefer file.close(io);
        switch (try sys.tryLock(file, true)) {
            .acquired => {},
            .busy => return error.Busy,
            .unsupported => return error.FileLocksUnsupported,
        }
        if (!sys.stillAt(inbox_dir, file, drain_lock_name)) return error.Busy;
        return .{ .file = file };
    }

    fn release(self: *InboxLock, io: Io) void {
        self.file.close(io);
        self.* = undefined;
    }
};

/// Returns the current `DirStamp` of `v2/inbox/<id>/new` without creating any
/// directory or allocating heap memory. Returns `null` if the inbox does not
/// exist yet.
pub fn pollInboxStamp(io: Io, v2_dir: Io.Dir, session_id: []const u8) ?sys.DirStamp {
    if (!contact_mod.validId(session_id)) return null;
    var path_buf: [inbox_root_name.len + 1 + contact_mod.max_id_bytes + 1 + new_dir_name.len]u8 = undefined;
    const rel = std.mem.print(&path_buf, "{s}/{s}/{s}", .{ inbox_root_name, session_id, new_dir_name }) catch return null;
    var new_dir = v2_dir.openDir(io, rel, .{}) catch return null;
    defer new_dir.close(io);
    return sys.dirStamp(new_dir);
}

fn ensureOwnedSubdir(io: Io, parent: Io.Dir, name: []const u8) !Io.Dir {
    var dir = try parent.createDirPathOpen(io, name, .{ .open_options = .{ .iterate = true }, .permissions = .fromMode(0o700) });
    errdefer dir.close(io);
    if (!sys.isDirOwned(try sys.statFd(dir.handle))) return error.NotOwned;
    return dir;
}

const InboxHandle = struct {
    inbox: Io.Dir,
    tmp: Io.Dir,
    new: Io.Dir,
    ack: Io.Dir,

    fn open(io: Io, v2_dir: Io.Dir, session_id: []const u8) !InboxHandle {
        if (!contact_mod.validId(session_id)) return error.InvalidId;
        var root = try ensureOwnedSubdir(io, v2_dir, inbox_root_name);
        defer root.close(io);
        var inbox = try ensureOwnedSubdir(io, root, session_id);
        errdefer inbox.close(io);
        var tmp = try ensureOwnedSubdir(io, inbox, tmp_dir_name);
        errdefer tmp.close(io);
        var new = try ensureOwnedSubdir(io, inbox, new_dir_name);
        errdefer new.close(io);
        var ack = try ensureOwnedSubdir(io, inbox, ack_dir_name);
        errdefer ack.close(io);
        return .{ .inbox = inbox, .tmp = tmp, .new = new, .ack = ack };
    }

    fn close(self: *InboxHandle, io: Io) void {
        self.ack.close(io);
        self.new.close(io);
        self.tmp.close(io);
        self.inbox.close(io);
        self.* = undefined;
    }
};

const PendingCounts = struct {
    total: usize,
    sender: usize,
};

fn countPending(io: Io, new_dir: Io.Dir, sender_hex: [hex16_bytes]u8) !PendingCounts {
    var it = new_dir.iterate();
    var scanned: usize = 0;
    var counts: PendingCounts = .{ .total = 0, .sender = 0 };
    while (try it.next(io)) |entry| {
        if (scanned == max_new_scan) {
            counts.total = max_total_pending;
            return counts;
        }
        scanned += 1;
        const parsed = parseFileName(entry.name) orelse continue;
        counts.total += 1;
        if (std.mem.eql(u8, &parsed.sender_hex, &sender_hex)) counts.sender += 1;
    }
    return counts;
}

const EnqueueResult = enum { queued, queue_full };

fn enqueue(
    io: Io,
    v2_dir: Io.Dir,
    target_id: []const u8,
    msg: SpoolMessage,
    extra_total_pending: usize,
    extra_sender_pending: usize,
) !EnqueueResult {
    if (!validMessage(msg)) return error.Invalid;
    var handle = try InboxHandle.open(io, v2_dir, target_id);
    defer handle.close(io);

    const shex = senderHex16(msg.from_id);
    const counts = try countPending(io, handle.new, shex);
    if (counts.total +| extra_total_pending >= max_total_pending or
        counts.sender +| extra_sender_pending >= max_per_sender_pending)
    {
        _ = writeAckOnce(io, handle.tmp, handle.ack, .{
            .id = msg.id,
            .status = .rejected,
            .reason = "queue_full",
            .at_ms = msg.sent_at_ms,
        }) catch {};
        return .queue_full;
    }

    var buf: [max_message_bytes]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    encodeMessage(msg, &writer) catch |err| return switch (err) {
        error.WriteFailed => error.MessageTooLarge,
        error.Invalid => error.Invalid,
    };

    var name_buf: [file_name_bytes]u8 = undefined;
    const name = formatFileName(msg.sent_at_ms, msg.id, shex, &name_buf) orelse return error.Invalid;
    {
        const temp = try sys.createExclusiveAt(handle.tmp, name, false, 0o600);
        errdefer {
            temp.close(io);
            sys.unlinkAt(handle.tmp, name);
        }
        try sys.writeAll(temp, writer.buffered());
        try sys.syncFile(temp);
        temp.close(io);
    }
    try sys.renameAt(handle.tmp, name, handle.new, name);
    sys.syncDir(handle.new);
    return .queued;
}

const AckWriteResult = enum { written, already_exists };

fn writeAckOnce(io: Io, tmp_dir: Io.Dir, ack_dir: Io.Dir, ack: AckRecord) !AckWriteResult {
    if (!validAck(ack)) return error.Invalid;
    var buf: [max_ack_bytes]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    encodeAck(ack, &writer) catch |err| return switch (err) {
        error.WriteFailed => error.AckTooLarge,
        error.Invalid => error.Invalid,
    };
    const payload = writer.buffered();

    var ack_name_buf: [ack_name_bytes]u8 = undefined;
    const ack_name = std.mem.print(&ack_name_buf, "{s}.json", .{ack.id}) catch return error.Invalid;

    var rand16: [16]u8 = undefined;
    sys.randomHex16(io, &rand16);
    var tmp_name_buf: [msg_id_bytes + 5 + 16]u8 = undefined;
    const tmp_name = std.mem.print(&tmp_name_buf, "{s}.ack.{s}", .{ ack.id, rand16 }) catch return error.Invalid;

    {
        const temp = try sys.createExclusiveAt(tmp_dir, tmp_name, false, 0o600);
        errdefer {
            temp.close(io);
            sys.unlinkAt(tmp_dir, tmp_name);
        }
        try sys.writeAll(temp, payload);
        try sys.syncFile(temp);
        temp.close(io);
    }
    defer sys.unlinkAt(tmp_dir, tmp_name);

    tmp_dir.hardLink(tmp_name, ack_dir, ack_name, io, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.PathAlreadyExists => return .already_exists,
        error.AccessDenied, error.OperationUnsupported => {
            const direct = sys.createExclusiveAt(ack_dir, ack_name, false, 0o600) catch |cerr| return switch (cerr) {
                error.PathAlreadyExists => .already_exists,
                else => cerr,
            };
            errdefer {
                direct.close(io);
                sys.unlinkAt(ack_dir, ack_name);
            }
            try sys.writeAll(direct, payload);
            try sys.syncFile(direct);
            direct.close(io);
            sys.syncDir(ack_dir);
            return .written;
        },
        else => return err,
    };
    sys.syncDir(ack_dir);
    return .written;
}

/// Retires an unlocked inbox by renaming it into `.gc/<id>.<rand16>`, syncing
/// `v2_dir`, and removing the `.gc/` subtree. `drain.lock` is never unlinked in
/// place.
fn retireInbox(io: Io, v2_dir: Io.Dir, session_id: []const u8) !bool {
    if (!contact_mod.validId(session_id)) return error.InvalidId;
    var root = v2_dir.openDir(io, inbox_root_name, .{ .iterate = true }) catch return false;
    defer root.close(io);
    var inbox = root.openDir(io, session_id, .{ .iterate = true }) catch return false;
    defer inbox.close(io);

    const lock = sys.openOrCreateRegularAt(inbox, drain_lock_name, 0o600) catch return false;
    defer lock.close(io);
    const lock_state = sys.tryLock(lock, true) catch return false;
    if (lock_state != .acquired) return false;
    if (!sys.stillAt(inbox, lock, drain_lock_name)) return false;

    var gc_dir = try ensureOwnedSubdir(io, v2_dir, gc_root_name);
    defer gc_dir.close(io);
    var rand16: [16]u8 = undefined;
    sys.randomHex16(io, &rand16);
    var gc_name_buf: [contact_mod.max_id_bytes + 1 + 16]u8 = undefined;
    const gc_name = std.mem.print(&gc_name_buf, "{s}.{s}", .{ session_id, rand16 }) catch return error.InvalidId;

    try sys.renameAt(root, session_id, gc_dir, gc_name);
    sys.syncDir(v2_dir);
    gc_dir.deleteTree(io, gc_name) catch {};
    return true;
}

fn sweepDirByTtl(io: Io, dir: Io.Dir, now_ns: i128, ttl_ns: i128, limit: usize) void {
    var it = dir.iterate();
    var scanned: usize = 0;
    while (it.next(io) catch null) |entry| {
        if (scanned == limit) break;
        scanned += 1;
        const info = sys.statAtNoFollow(dir.handle, entry.name) catch continue;
        if (!sys.isRegularOwnedSingleLink(info)) continue;
        if (now_ns - info.mtime_ns >= ttl_ns) sys.unlinkAt(dir, entry.name);
    }
}

fn sweepExpired(io: Io, v2_dir: Io.Dir, session_id: []const u8, now_ms: i64) void {
    if (now_ms <= 0 or !contact_mod.validId(session_id)) return;
    const now_ns: i128 = @as(i128, now_ms) * std.time.ns_per_ms;
    var root = v2_dir.openDir(io, inbox_root_name, .{ .iterate = true }) catch return;
    defer root.close(io);
    var inbox = root.openDir(io, session_id, .{ .iterate = true }) catch return;
    defer inbox.close(io);
    if (inbox.openDir(io, tmp_dir_name, .{ .iterate = true })) |d| {
        var tmp = d;
        defer tmp.close(io);
        sweepDirByTtl(io, tmp, now_ns, tmp_ttl_ns, max_new_scan);
    } else |_| {}
    if (inbox.openDir(io, new_dir_name, .{ .iterate = true })) |d| {
        var new = d;
        defer new.close(io);
        sweepDirByTtl(io, new, now_ns, entry_ttl_ns, max_new_scan);
    } else |_| {}
    if (inbox.openDir(io, ack_dir_name, .{ .iterate = true })) |d| {
        var ack = d;
        defer ack.close(io);
        sweepDirByTtl(io, ack, now_ns, entry_ttl_ns, max_ack_files);
    } else |_| {}
    if (v2_dir.openDir(io, gc_root_name, .{ .iterate = true })) |d| {
        var gc = d;
        defer gc.close(io);
        var it = gc.iterate();
        while (it.next(io) catch null) |entry| {
            const info = sys.statAtNoFollow(gc.handle, entry.name) catch continue;
            if (sys.isDirOwned(info) and now_ns - info.mtime_ns >= entry_ttl_ns) {
                gc.deleteTree(io, entry.name) catch {};
            }
        }
    } else |_| {}
    _ = unclaimed_ttl_ns;
}

const testing = std.testing;

test "spool filename is 71-byte lowercase hex and parses cleanly" {
    const id = "0123456789abcdef0123456789abcdef";
    const shex = senderHex16("sender-a");
    var buf: [file_name_bytes]u8 = undefined;
    const name = formatFileName(0x0123_4567_89ab_cdef, id, shex, &buf).?;
    try testing.expectEqual(@as(usize, 71), name.len);
    const parsed = parseFileName(name).?;
    try testing.expectEqualStrings("0123456789abcdef", &parsed.sent_hex);
    try testing.expectEqualStrings(id, &parsed.msg_id);
    try testing.expectEqualStrings(&shex, &parsed.sender_hex);
    try testing.expect(parseFileName("too-short.json") == null);
    try testing.expect(parseFileName("0123456789ABCDEF-0123456789abcdef0123456789abcdef-0123456789abcdef.json") == null);
}

test "spool enqueue enforces 32/8 quota, writes once acks, and retires via .gc" {
    if (comptime !sys.supported) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try testing.expect(pollInboxStamp(testing.io, tmp.dir, "target") == null);

    // 8 messages from sender-a succeed; 9th returns queue_full and writes rejected ack.
    for (0..8) |i| {
        var id_buf: [32]u8 = undefined;
        _ = std.mem.print(&id_buf, "{x:0>32}", .{i + 1}) catch unreachable;
        const res = try enqueue(testing.io, tmp.dir, "target", .{
            .id = &id_buf,
            .from_id = "sender-a",
            .from_mode = .auto,
            .sent_at_ms = @intCast(1000 + i),
            .body = "hello\tworld\n",
        }, 0, 0);
        try testing.expectEqual(EnqueueResult.queued, res);
    }
    const over_id = "00000000000000000000000000000099";
    try testing.expectEqual(EnqueueResult.queue_full, try enqueue(testing.io, tmp.dir, "target", .{
        .id = over_id,
        .from_id = "sender-a",
        .from_mode = .auto,
        .sent_at_ms = 2000,
        .body = "overflow",
    }, 0, 0));

    // Write-once ack preserves the first ack record (EEXIST wins).
    var handle = try InboxHandle.open(testing.io, tmp.dir, "target");
    try testing.expectEqual(AckWriteResult.already_exists, try writeAckOnce(testing.io, handle.tmp, handle.ack, .{
        .id = over_id,
        .status = .delivered,
        .at_ms = 3000,
    }));
    const ack_bytes = try handle.ack.readFileAlloc(testing.io, over_id ++ ".json", testing.allocator, .limited(max_ack_bytes + 1));
    defer testing.allocator.free(ack_bytes);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ack = try decodeAck(arena.allocator(), ack_bytes);
    try testing.expectEqual(AckStatus.rejected, ack.status);
    try testing.expectEqualStrings("queue_full", ack.reason.?);
    handle.close(testing.io);

    // Total cap 32 enforced via extra_total_pending.
    const cap_id = "000000000000000000000000000000aa";
    try testing.expectEqual(EnqueueResult.queue_full, try enqueue(testing.io, tmp.dir, "target", .{
        .id = cap_id,
        .from_id = "sender-b",
        .from_mode = .ask,
        .sent_at_ms = 2001,
        .body = "total cap",
    }, 24, 0));

    // DirStamp is present and stable without changes.
    const s1 = pollInboxStamp(testing.io, tmp.dir, "target").?;
    const s2 = pollInboxStamp(testing.io, tmp.dir, "target").?;
    try testing.expect(s1.eql(s2));

    // Retiring fails while drain.lock is held, then succeeds via .gc once released.
    var inbox = try tmp.dir.openDir(testing.io, "inbox/target", .{ .iterate = true });
    var lock = try InboxLock.acquire(testing.io, inbox);
    try testing.expect(!(try retireInbox(testing.io, tmp.dir, "target")));
    lock.release(testing.io);
    inbox.close(testing.io);
    try testing.expect(try retireInbox(testing.io, tmp.dir, "target"));
    try testing.expect(pollInboxStamp(testing.io, tmp.dir, "target") == null);

    // sweepExpired handles missing inboxes gracefully.
    sweepExpired(testing.io, tmp.dir, "missing", 9_999_999);
}

test "spool message rejects control chars, duplicate keys, and oversize inputs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id = "0123456789abcdef0123456789abcdef";
    try testing.expectError(error.Invalid, decodeMessage(a, "{\"version\":1,\"id\":\"" ++ id ++ "\",\"from_id\":\"a\",\"from_mode\":\"ask\",\"sent_at_ms\":1,\"body\":\"bad\\u0000\"}"));
    try testing.expectError(error.Invalid, decodeMessage(a, "{\"version\":1,\"version\":1,\"id\":\"" ++ id ++ "\",\"from_id\":\"a\",\"from_mode\":\"ask\",\"sent_at_ms\":1,\"body\":\"ok\"}"));
    try testing.expectError(error.Incompatible, decodeMessage(a, "{\"version\":2}"));
    const huge = try a.alloc(u8, max_message_bytes + 1);
    @memset(huge, ' ');
    try testing.expectError(error.Invalid, decodeMessage(a, huge));
    var r32: [32]u8 = undefined;
    sys.randomHex32(testing.io, &r32);
    try testing.expect(validMsgId(&r32));
}

const spool_fuzz_buffer_bytes = max_message_bytes + 1;
const ack_fuzz_buffer_bytes = max_ack_bytes + 1;

fn fuzzSpool(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [spool_fuzz_buffer_bytes]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const msg = decodeMessage(arena.allocator(), bytes) catch return;
    try testing.expect(validMessage(msg));
    var out: [max_message_bytes]u8 = undefined;
    var w: Io.Writer = .fixed(&out);
    encodeMessage(msg, &w) catch return;
    try testing.expectEqualDeep(msg, try decodeMessage(arena.allocator(), w.buffered()));
}

fn fuzzAck(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [ack_fuzz_buffer_bytes]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ack = decodeAck(arena.allocator(), bytes) catch return;
    try testing.expect(validAck(ack));
    var out: [max_ack_bytes]u8 = undefined;
    var w: Io.Writer = .fixed(&out);
    encodeAck(ack, &w) catch return;
    try testing.expectEqualDeep(ack, try decodeAck(arena.allocator(), w.buffered()));
}

test "an Intercom spool message decodes or is refused on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzSpool, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"version\":1,\"id\":\"0123456789abcdef0123456789abcdef\",\"from_id\":\"cli\",\"from_mode\":\"ask\",\"source\":\"cli\",\"hop\":0,\"sent_at_ms\":1,\"body\":\"hi\\n\"}",
            "{\"version\":1,\"id\":\"0123456789abcdef0123456789abcdef\",\"from_id\":\"a\",\"from_mode\":\"full-access\",\"sent_at_ms\":0,\"body\":\"ok\",\"notify_when_idle\":true}",
            "{\"version\":2}",
            "[]",
        }) ++ @import("fuzz_corpus").intercom_spool.*),
    });
}

test "an Intercom ack record decodes or is refused on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzAck, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"version\":1,\"id\":\"0123456789abcdef0123456789abcdef\",\"status\":\"delivered\",\"at_ms\":1}",
            "{\"version\":1,\"id\":\"0123456789abcdef0123456789abcdef\",\"status\":\"rejected\",\"reason\":\"queue_full\",\"at_ms\":2}",
            "{\"version\":2}",
            "[]",
        }) ++ @import("fuzz_corpus").intercom_ack.*),
    });
}

test "the intercom_spool and intercom_ack fuzz targets' saved inputs fit their buffers" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").intercom_spool, spool_fuzz_buffer_bytes);
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").intercom_ack, ack_fuzz_buffer_bytes);
}
