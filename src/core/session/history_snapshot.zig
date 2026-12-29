//! Binary replay cache for a session's conversation event log.
//!
//! Replaying `events.jsonl` costs a full JSON decode of every frame on every
//! resume. This module mirrors the log one-to-one into `history-cache.bin` —
//! the same frames in a compact binary encoding — so resume validates and
//! replays from the cache at memcpy speed instead of parsing JSON.
//!
//! Contract:
//! * The log is always the authority. The cache is a disposable derivation.
//! * Every frame is length-prefixed and CRC32-checked, so a torn or partial
//!   write degrades to a shorter *valid prefix* instead of an error.
//! * The cache binds to the log by watermark: the last frame records the log
//!   byte range and CRC of the log line it was written from. A load verifies
//!   the covered length and the final covered line against the real log; a
//!   mismatch (rewritten, truncated, or replaced log) discards the cache. An
//!   in-place, length-preserving rewrite of a middle log line is deliberately
//!   invisible to the watermark (see the middle-rewrite pin test); the log
//!   format never rewrites middle lines, so the binding targets real edits.
//! * A log that grew since the cache was written is fine: the cache covers a
//!   prefix and the caller replays the suffix from the log.
//! * The binary schema binds to `conversation_schema_version` (the log's own
//!   schema contract) plus a cache format version; a bump of either
//!   invalidates older caches instead of misparsing them. Payload edits that
//!   keep the log schema must bump the cache format version.
//! * The cache is written only by the open-time scan tee on writable session
//!   opens; nothing appends at commit time. Read-only loads use it but never
//!   create it.

const std = @import("std");
const collections = @import("../shared/collections.zig");
const io_mod = @import("../shared/io.zig");
const session_event = @import("session_event.zig");
const testing_fifo = @import("../shared/testing_fifo.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

pub const file_name = "history-cache.bin";

const magic = "fx-history-cache\x1a\n"; // 18 bytes; all offsets use magic.len
// Image source references extend the binary payload without changing the log schema.
const format_version: u16 = 3;
/// Frames carry 32-bit lengths; a single log line can be large (embedded tool
/// output), so the cap stays generous. Anything larger is a corrupt cache.
const max_frame_bytes: u32 = 1024 * 1024 * 1024;
/// Bounds the in-memory frame index built while verifying.
const max_frames: usize = 4 * 1024 * 1024;

// ---------------------------------------------------------------------------
// Generic binary codec
//
// Handles the exact shapes used by session events: integers, bools, enums,
// optionals, byte strings, slices of structs/strings, structs, and tagged
// unions. Anything else fails to compile, so the codec can never silently
// mis-encode a newly introduced field type.
// ---------------------------------------------------------------------------

const Alignment = std.mem.Alignment;
const DecodeError = error{ InvalidCache, OutOfMemory };

const ByteCursor = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn take(self: *ByteCursor, count: usize) DecodeError![]const u8 {
        if (count > self.bytes.len - self.pos) return error.InvalidCache;
        const slice = self.bytes[self.pos..][0..count];
        self.pos += count;
        return slice;
    }

    fn takeInt(self: *ByteCursor) DecodeError!u64 {
        const raw = try self.take(8);
        return std.mem.readInt(u64, raw[0..8], .little);
    }

    fn takeU32(self: *ByteCursor) DecodeError!u32 {
        return std.math.cast(u32, try self.takeInt()) orelse error.InvalidCache;
    }
};

const Desc = union(enum) {
    boolean,
    void_val,
    int: *const fn (u64, *anyopaque) DecodeError!void,
    enum_val: *const fn (u8, *anyopaque) DecodeError!void,
    optional: struct {
        child: *const Desc,
        set_null: *const fn (*anyopaque) void,
        decode_some: *const fn (Allocator, *ByteCursor, *const Desc, *anyopaque) DecodeError!void,
    },
    bytes_slice,
    slice: struct {
        child: *const Desc,
        elem_size: u32,
        alignment: Alignment,
        set: *const fn (*anyopaque, [*]u8, usize) void,
    },
    bytes_array: usize,
    array: struct { child: *const Desc, elem_size: u32, len: usize },
    @"struct": []const Field,
    @"union": struct {
        variants: []const Variant,
        init: *const fn (*anyopaque, usize) *anyopaque,
    },

    const Field = struct { desc: *const Desc, offset: u32, absent: bool = false };
    const Variant = struct { desc: ?*const Desc, tag: u64 };
};

fn describe(comptime T: type) *const Desc {
    return &Described(T).desc;
}

fn Described(comptime T: type) type {
    return struct {
        const desc: Desc = buildDesc(T);
    };
}

fn buildDesc(comptime T: type) Desc {
    return switch (@typeInfo(T)) {
        .bool => .boolean,
        .void => .void_val,
        .int => |info| {
            if (info.bits > 64) @compileError("snapshot codec: integer too wide: " ++ @typeName(T));
            return .{ .int = DecodeHelpers(T).decodeInt };
        },
        .@"enum" => .{ .enum_val = DecodeHelpers(T).decodeEnum },
        .optional => |info| .{ .optional = .{
            .child = describe(info.child),
            .set_null = DecodeHelpers(T).setNull,
            .decode_some = DecodeHelpers(T).decodeSome,
        } },
        .pointer => |info| switch (info.size) {
            .slice => {
                if (info.sentinel_ptr != null) @compileError("snapshot codec: unsupported sentinel slice: " ++ @typeName(T));
                if (info.child == u8) return .bytes_slice;
                return .{ .slice = .{
                    .child = describe(info.child),
                    .elem_size = @sizeOf(info.child),
                    .alignment = Alignment.of(info.child),
                    .set = DecodeHelpers(T).setSlice,
                } };
            },
            else => @compileError("snapshot codec: unsupported pointer: " ++ @typeName(T)),
        },
        .array => |info| {
            if (info.sentinel_ptr != null) @compileError("snapshot codec: unsupported sentinel array: " ++ @typeName(T));
            if (info.child == u8) return .{ .bytes_array = info.len };
            return .{ .array = .{ .child = describe(info.child), .elem_size = @sizeOf(info.child), .len = info.len } };
        },
        .@"struct" => |info| {
            if (info.layout == .@"packed") @compileError("snapshot codec: unsupported packed struct: " ++ @typeName(T));
            const fields = comptime blk: {
                var list: [info.field_names.len]Desc.Field = undefined;
                for (info.field_names, info.field_types, info.field_attrs, 0..) |name, FieldType, attrs, i| {
                    if (attrs.@"comptime") @compileError("snapshot codec: unsupported comptime field: " ++ @typeName(T) ++ "." ++ name);
                    const absent = absentFromCaches(T, name);
                    if (absent and @typeInfo(FieldType) != .optional) @compileError("snapshot codec: absent field must be optional: " ++ @typeName(T) ++ "." ++ name);
                    list[i] = .{ .desc = describe(FieldType), .offset = @offsetOf(T, name), .absent = absent };
                }
                const final = list;
                break :blk &final;
            };
            return .{ .@"struct" = fields };
        },
        .@"union" => |info| {
            if (info.tag_type == null) @compileError("snapshot codec: untagged union: " ++ @typeName(T));
            const variants = comptime blk: {
                var list: [info.field_names.len]Desc.Variant = undefined;
                for (info.field_names, info.field_types, 0..) |name, FieldType, i| {
                    list[i] = .{
                        .desc = if (FieldType == void) null else describe(FieldType),
                        .tag = @as(u64, @backingInt(@field(std.meta.Tag(T), name))),
                    };
                }
                const final = list;
                break :blk &final;
            };
            return .{ .@"union" = .{ .variants = variants, .init = DecodeHelpers(T).initVariant } };
        },
        else => @compileError("snapshot codec: unsupported type: " ++ @typeName(T)),
    };
}

fn DecodeHelpers(comptime T: type) type {
    return struct {
        fn decodeInt(wide: u64, out: *anyopaque) DecodeError!void {
            const info = @typeInfo(T).int;
            const value = if (info.signedness == .signed)
                std.math.cast(T, @as(i64, @bitCast(wide)))
            else
                std.math.cast(T, wide);
            if (info.bits == 0) {
                if (value == null) return error.InvalidCache;
                return;
            }
            const dst: *T = @ptrCast(@alignCast(out));
            dst.* = value orelse return error.InvalidCache;
        }

        fn decodeEnum(tag: u8, out: *anyopaque) DecodeError!void {
            const info = @typeInfo(T).@"enum";
            const raw = std.math.cast(info.tag_type, tag) orelse return error.InvalidCache;
            inline for (info.field_values) |field_value| {
                if (field_value == raw) {
                    if (@sizeOf(T) != 0) {
                        const dst: *T = @ptrCast(@alignCast(out));
                        dst.* = @fromBackingInt(@intCast(raw));
                    }
                    return;
                }
            }
            return error.InvalidCache;
        }

        fn setNull(out: *anyopaque) void {
            const value: *T = @ptrCast(@alignCast(out));
            value.* = null;
        }

        fn decodeSome(alloc: Allocator, cur: *ByteCursor, child: *const Desc, out: *anyopaque) DecodeError!void {
            const Child = @typeInfo(T).optional.child;
            const value: *T = @ptrCast(@alignCast(out));
            if (@sizeOf(Child) == 0) {
                var dummy: u8 = 0;
                try decodeInto(alloc, cur, child, &dummy);
                value.* = @as(Child, undefined);
                return;
            }
            var payload: Child = undefined;
            try decodeInto(alloc, cur, child, @ptrCast(&payload));
            value.* = payload;
        }

        fn setSlice(out: *anyopaque, ptr: [*]u8, len: usize) void {
            const Elem = @typeInfo(T).pointer.child;
            const value: *T = @ptrCast(@alignCast(out));
            if (@sizeOf(Elem) == 0) {
                value.* = @as([*]Elem, undefined)[0..len];
                return;
            }
            const items: [*]Elem = @ptrCast(@alignCast(ptr));
            value.* = items[0..len];
        }

        fn initVariant(out: *anyopaque, index: usize) *anyopaque {
            const info = @typeInfo(T).@"union";
            if (info.field_names.len == 0) unreachable;
            if (@sizeOf(T) == 0) return out;
            const value: *T = @ptrCast(@alignCast(out));
            switch (index) {
                inline 0...info.field_names.len - 1 => |i| {
                    const name = info.field_names[i];
                    const Payload = info.field_types[i];
                    if (Payload == void) {
                        value.* = @unionInit(T, name, {});
                        return out;
                    }
                    value.* = @unionInit(T, name, undefined);
                    if (@sizeOf(Payload) == 0) return out;
                    return @ptrCast(&@field(value.*, name));
                },
                else => unreachable,
            }
        }
    };
}

/// Decodes one value described by `desc` into `out`; slice allocations are
/// owned by `alloc` (an arena) and released together by the caller.
noinline fn decodeInto(alloc: Allocator, cur: *ByteCursor, desc: *const Desc, out: *anyopaque) DecodeError!void {
    switch (desc.*) {
        .boolean => {
            const dst: *bool = @ptrCast(out);
            dst.* = switch ((try cur.take(1))[0]) {
                0 => false,
                1 => true,
                else => return error.InvalidCache,
            };
        },
        .void_val => {},
        .int => |decode| try decode(try cur.takeInt(), out),
        .enum_val => |decode| try decode((try cur.take(1))[0], out),
        .optional => |opt| switch ((try cur.take(1))[0]) {
            0 => opt.set_null(out),
            1 => try opt.decode_some(alloc, cur, opt.child, out),
            else => return error.InvalidCache,
        },
        .bytes_slice => {
            const len = try cur.takeU32();
            const bytes = try alloc.alloc(u8, len);
            errdefer alloc.free(bytes);
            @memcpy(bytes, try cur.take(len));
            // `[]u8` and `[]const u8` share one layout.
            const dst: *[]const u8 = @ptrCast(@alignCast(out));
            dst.* = bytes;
        },
        .slice => |s| {
            const len = try cur.takeU32();
            if (len == 0) {
                s.set(out, @ptrFromInt(s.alignment.toByteUnits()), 0);
                return;
            }
            const total = std.math.mul(usize, len, s.elem_size) catch return error.OutOfMemory;
            const raw: [*]u8 = if (total == 0)
                @ptrFromInt(s.alignment.toByteUnits())
            else
                alloc.rawAlloc(total, s.alignment, @returnAddress()) orelse return error.OutOfMemory;
            errdefer if (total != 0) alloc.rawFree(raw[0..total], s.alignment, @returnAddress());
            for (0..len) |i| try decodeInto(alloc, cur, s.child, raw + i * s.elem_size);
            s.set(out, raw, len);
        },
        .bytes_array => |len| @memcpy(@as([*]u8, @ptrCast(out))[0..len], try cur.take(len)),
        .array => |a| {
            const base: [*]u8 = @ptrCast(out);
            for (0..a.len) |i| try decodeInto(alloc, cur, a.child, base + i * a.elem_size);
        },
        .@"struct" => |fields| {
            const base: [*]u8 = @ptrCast(out);
            for (fields) |field| {
                const slot = base + field.offset;
                if (field.absent) field.desc.optional.set_null(slot) else try decodeInto(alloc, cur, field.desc, slot);
            }
        },
        .@"union" => |u| {
            const raw = (try cur.take(1))[0];
            for (u.variants, 0..) |variant, i| {
                if (variant.tag != raw) continue;
                const payload = u.init(out, i);
                if (variant.desc) |d| try decodeInto(alloc, cur, d, payload);
                return;
            }
            return error.InvalidCache;
        },
    }
}

/// Decodes a `T` from `cur`; allocations are owned by `alloc` (an arena).
fn decodeAny(comptime T: type, alloc: Allocator, cur: *ByteCursor) DecodeError!T {
    var value: T = undefined;
    if (@sizeOf(T) == 0) {
        var dummy: u8 = 0;
        try decodeInto(alloc, cur, describe(T), &dummy);
        return value;
    }
    try decodeInto(alloc, cur, describe(T), @ptrCast(&value));
    return value;
}

/// Fields added to the encoded types after the last release that wrote
/// caches. No cache holds their bytes, so they decode as null and consume
/// nothing; each must be optional. Reading released caches depends on this
/// list staying exact.
fn absentFromCaches(comptime T: type, comptime field_name: []const u8) bool {
    return (T == types.CommittedFilePresentation and std.mem.eql(u8, field_name, "review_lines")) or
        (T == session_event.ConversationUser and std.mem.eql(u8, field_name, "input_id")) or
        (T == session_event.ConversationSteering and std.mem.eql(u8, field_name, "input_id"));
}

// ---------------------------------------------------------------------------
// Frame layout
//
// header: magic ++ u64 cache format version ++ u64 conversation schema
//         version ++ u64 session id length ++ session id bytes
// frame:  u32 frame_len (bytes of crc ++ payload that follow)
//         u32 crc32(payload)
//         payload: u64 log_offset ++ u32 log_bytes ++ u32 line_crc32 ++
//                  encoded ConversationEnvelope
// ---------------------------------------------------------------------------

const FrameMeta = struct {
    /// Offset of this frame inside the cache file.
    file_offset: u64,
    /// Offset of the corresponding line inside events.jsonl.
    log_offset: u64,
    /// Byte length of the corresponding log line.
    log_bytes: u32,
};

// The codec normalizes every integer to an 8-byte little-endian value, so the
// header is magic ++ u64 version ++ u64 fingerprint ++ u64 id length.
const header_len_min = magic.len + 8 + 8 + 8;
/// Byte offset of `seq` inside a frame payload: log_offset, log_bytes and
/// line_crc (8 bytes each, codec-normalized) precede the envelope, whose own
/// schema_version u64 precedes seq.
const envelope_seq_offset = 24 + 8;

// ---------------------------------------------------------------------------
// Verification
//
// verify() reads the header and every frame once, CRC-checking as it goes. A
// torn or corrupt tail ends the valid prefix instead of failing. The result
// carries the frame index used by Cursor for random access.
// ---------------------------------------------------------------------------

pub const Verified = struct {
    file: std.Io.File,
    frames: []FrameMeta,
    /// Log bytes covered by the cache prefix.
    covered_log_bytes: u64,
    last_seq: u64,

    pub fn deinit(self: *Verified, alloc: Allocator) void {
        alloc.free(self.frames);
        self.file.close(io_mod.getIo());
        self.* = undefined;
    }
};

/// Opens and verifies the cache for `session_id` against the already-open log
/// file. Returns null when the cache is absent, structurally invalid, belongs
/// to another session or schema, or its watermark does not match the log. Pure
/// read: callers on read-only paths can use this; only writable callers should
/// delete or rebuild.
pub fn openAndVerify(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
    session_id: []const u8,
    log_file: std.Io.File,
    log_len: u64,
) !?Verified {
    var file = openCacheFile(dir, .read_only) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    var keep_file = false;
    defer if (!keep_file) file.close(io_mod.getIo());

    var frames: collections.List(FrameMeta) = .empty;
    defer frames.deinit(alloc); // no-op after a successful toOwnedSlice

    var header: [header_len_min]u8 = undefined;
    const header_read = file.readPositionalAll(io_mod.getIo(), &header, 0) catch return null;
    if (header_read != header.len) return null;
    if (!std.mem.eql(u8, header[0..magic.len], magic)) return null;
    if (std.mem.readInt(u64, header[magic.len..][0..8], .little) != format_version) return null;
    if (std.mem.readInt(u64, header[magic.len + 8 ..][0..8], .little) != session_event.conversation_schema_version) return null;
    const id_len_wide = std.mem.readInt(u64, header[magic.len + 16 ..][0..8], .little);
    const id_len = std.math.cast(u32, id_len_wide) orelse return null;
    if (id_len != session_id.len) return null;
    const id_buf = alloc.alloc(u8, id_len) catch return error.OutOfMemory;
    defer alloc.free(id_buf);
    const id_read = file.readPositionalAll(io_mod.getIo(), id_buf, header_len_min) catch return null;
    if (id_read != id_len) return null;
    if (!std.mem.eql(u8, id_buf, session_id)) return null;

    var file_offset: u64 = header_len_min + @as(u64, id_len);
    var expected_seq: u64 = 1;
    var covered_log_bytes: u64 = 0;
    var tail_crc: u32 = 0;
    while (frames.items.len < max_frames) {
        var head: [8]u8 = undefined;
        const head_read = file.readPositionalAll(io_mod.getIo(), &head, file_offset) catch |err| return err;
        if (head_read != head.len) break;
        const frame_len = std.mem.readInt(u32, head[0..4], .little);
        if (frame_len < 4 or frame_len > max_frame_bytes) break;
        const want_crc = std.mem.readInt(u32, head[4..8], .little);
        const payload = alloc.alloc(u8, frame_len - 4) catch return error.OutOfMemory;
        defer alloc.free(payload);
        const read = file.readPositionalAll(io_mod.getIo(), payload, file_offset + 8) catch |err| return err;
        if (read != payload.len) break; // torn tail: valid prefix ends here
        if (std.hash.Crc32.hash(payload) != want_crc) break;
        if (payload.len < envelope_seq_offset + 8) break;
        const log_offset = std.mem.readInt(u64, payload[0..8], .little);
        const log_bytes_wide = std.mem.readInt(u64, payload[8..16], .little);
        const line_crc_wide = std.mem.readInt(u64, payload[16..24], .little);
        const log_bytes = std.math.cast(u32, log_bytes_wide) orelse break;
        const line_crc = std.math.cast(u32, line_crc_wide) orelse break;
        // The envelope prefix is schema_version (u64) then seq (u64); reading
        // seq directly avoids a full decode in the verify pass.
        const seq = std.mem.readInt(u64, payload[envelope_seq_offset..][0..8], .little);
        if (seq != expected_seq) break;
        if (log_offset != covered_log_bytes) break; // frames must mirror the log prefix exactly
        try frames.append(alloc, .{
            .file_offset = file_offset,
            .log_offset = log_offset,
            .log_bytes = log_bytes,
        });
        covered_log_bytes += log_bytes;
        tail_crc = line_crc;
        expected_seq += 1;
        file_offset += 8 + payload.len;
    }
    if (frames.items.len == 0) return null;
    if (covered_log_bytes > log_len) return null;

    // Authority check: the last covered log line must still hash to the CRC
    // recorded when the cache frame was written.
    const tail = frames.items[frames.items.len - 1];
    const tail_bytes = alloc.alloc(u8, tail.log_bytes) catch return error.OutOfMemory;
    defer alloc.free(tail_bytes);
    const tail_read = log_file.readPositionalAll(io_mod.getIo(), tail_bytes, tail.log_offset) catch return null;
    if (tail_read != tail_bytes.len) return null;
    if (std.hash.Crc32.hash(tail_bytes) != tail_crc) return null;

    const owned = try frames.toOwnedSlice(alloc);
    keep_file = true;
    return .{
        .file = file,
        .frames = owned,
        .covered_log_bytes = covered_log_bytes,
        .last_seq = expected_seq - 1,
    };
}

// ---------------------------------------------------------------------------
// Cursor
//
// Sequential and random access over a verified cache. next() decodes frames in
// order; seekLogOffset() positions the cursor at the frame whose log offset
// matches, mirroring how the replay seeks into events.jsonl.
// ---------------------------------------------------------------------------

pub const Cursor = struct {
    file: std.Io.File,
    frames: []const FrameMeta,
    index: usize = 0,

    pub fn reset(self: *Cursor) void {
        self.index = 0;
    }

    /// Positions the cursor at the frame covering `log_offset`.
    pub fn seekLogOffset(self: *Cursor, log_offset: u64) DecodeError!void {
        var lo: usize = 0;
        var hi: usize = self.frames.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.frames[mid].log_offset < log_offset) lo = mid + 1 else hi = mid;
        }
        if (lo >= self.frames.len or self.frames[lo].log_offset != log_offset) return error.InvalidCache;
        self.index = lo;
    }

    /// Decodes the next frame into memory owned by `arena`.
    pub fn next(self: *Cursor, arena: Allocator) DecodeError!?session_event.ConversationEnvelope {
        if (self.index >= self.frames.len) return null;
        const meta = self.frames[self.index];
        var head: [8]u8 = undefined;
        _ = self.file.readPositionalAll(io_mod.getIo(), &head, meta.file_offset) catch return error.InvalidCache;
        const frame_len = std.mem.readInt(u32, head[0..4], .little);
        if (frame_len < 4 or frame_len > max_frame_bytes) return error.InvalidCache;
        const payload = arena.alloc(u8, frame_len - 4) catch return error.OutOfMemory;
        const read = self.file.readPositionalAll(io_mod.getIo(), payload, meta.file_offset + 8) catch return error.InvalidCache;
        if (read != payload.len) return error.InvalidCache;
        var cursor = ByteCursor{ .bytes = payload };
        _ = cursor.takeInt() catch return error.InvalidCache; // log_offset
        _ = cursor.takeInt() catch return error.InvalidCache; // log_bytes
        _ = cursor.takeInt() catch return error.InvalidCache; // line_crc
        const envelope = try decodeAny(session_event.ConversationEnvelope, arena, &cursor);
        if (cursor.pos != cursor.bytes.len) return error.InvalidCache;
        self.index += 1;
        return envelope;
    }
};

fn openCacheFile(dir: *io_mod.VerifiedDir, mode: std.Io.Dir.OpenFileOptions.Mode) !std.Io.File {
    var file = switch (mode) {
        .read_only => io_mod.openExistingReadOnlyRegularFile(dir.dir, file_name, .no_follow),
        .read_write, .write_only => io_mod.openExistingRegularFile(dir.dir, file_name, mode),
    } catch |err| switch (err) {
        error.DurablePathUnsafe => return error.HistoryCacheUnsafe,
        else => return err,
    };
    errdefer file.close(io_mod.getIo());
    const stat = try file.stat(io_mod.getIo());
    if (stat.nlink != 1) return error.HistoryCacheUnsafe;
    if (mode == .read_write and stat.permissions.toMode() & 0o777 != 0o600)
        return error.HistoryCachePermissionsUnsupported;
    return file;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

/// A conversation v0.0.14 saved, with the history cache that release wrote
/// beside its log (`tests/fixtures/v1-sessions/generate.ts`).
const fixture_session_id = "rtXn8_Z6_NNt";

/// Copies the fixture session's log and history cache into `dir` and returns
/// the log's bytes, owned by the caller.
fn copyFixtureSession(alloc: Allocator, dir: std.Io.Dir) ![]u8 {
    const io = std.testing.io;
    // `source_root` is relative to the build root, where tests run.
    const path = @import("test_paths").source_root ++ "/../tests/fixtures/v1-sessions/remembered/sessions/" ++ fixture_session_id;
    var source = try std.Io.Dir.cwd().openDir(io, path, .{});
    defer source.close(io);
    const cache = try source.readFileAlloc(io, file_name, alloc, .limited(1 << 20));
    defer alloc.free(cache);
    try dir.writeFile(io, .{ .sub_path = file_name, .data = cache });
    const log = try source.readFileAlloc(io, "events.jsonl", alloc, .limited(1 << 20));
    errdefer alloc.free(log);
    try dir.writeFile(io, .{ .sub_path = "events.jsonl", .data = log });
    return log;
}

test "a FIFO history cache is refused at once, and its open never waits for a writer" {
    if (comptime @import("builtin").target.os.tag == .windows or @import("builtin").target.os.tag == .wasi) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const fifo = try arena.dupeSentinel(u8, try std.Io.Dir.path.join(arena, &.{ root, file_name }), 0);
    try testing_fifo.makeFifo(fifo.ptr);

    var guard: testing_fifo.WriterGuard = .{};
    try guard.start(fifo.ptr);
    defer guard.finish();
    var dir: io_mod.VerifiedDir = .{ .dir = tmp.dir };
    const opened = openCacheFile(&dir, .read_only);
    if (guard.fired.load(.seq_cst)) return error.FifoOpenBlocked;
    try std.testing.expectError(error.HistoryCacheUnsafe, opened);
}

test "a regular history cache opens read-only through the regular-file helper" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = file_name, .data = "cache" });
    var dir: io_mod.VerifiedDir = .{ .dir = tmp.dir };
    var file = try openCacheFile(&dir, .read_only);
    defer file.close(std.testing.io);
    var buffer: [8]u8 = undefined;
    const len = try file.readPositionalAll(std.testing.io, &buffer, 0);
    try std.testing.expectEqualStrings("cache", buffer[0..len]);
}

test "history snapshot codec rejects a truncated payload" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const log = try copyFixtureSession(alloc, tmp.dir);
    defer alloc.free(log);
    var dir: io_mod.VerifiedDir = .{ .dir = tmp.dir };
    var log_file = try tmp.dir.openFile(std.testing.io, "events.jsonl", .{});
    defer log_file.close(std.testing.io);
    var verified = (try openAndVerify(alloc, &dir, fixture_session_id, log_file, log.len)).?;
    defer verified.deinit(alloc);

    // The first frame's payload: three integers, then the envelope.
    var head: [8]u8 = undefined;
    _ = try verified.file.readPositionalAll(std.testing.io, &head, verified.frames[0].file_offset);
    const payload = try alloc.alloc(u8, std.mem.readInt(u32, head[0..4], .little) - 4);
    defer alloc.free(payload);
    _ = try verified.file.readPositionalAll(std.testing.io, payload, verified.frames[0].file_offset + 8);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var cursor = ByteCursor{ .bytes = payload[0 .. payload.len - 3] };
    for (0..3) |_| _ = try cursor.takeInt();
    try std.testing.expectError(error.InvalidCache, decodeAny(session_event.ConversationEnvelope, arena.allocator(), &cursor));

    cursor = .{ .bytes = payload };
    for (0..3) |_| _ = try cursor.takeInt();
    const decoded = try decodeAny(session_event.ConversationEnvelope, arena.allocator(), &cursor);
    try std.testing.expectEqual(@as(u64, 1), decoded.seq);
}

test "history snapshot verify, cursor, and watermark authority" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const log = try copyFixtureSession(alloc, tmp.dir);
    defer alloc.free(log);
    var dir: io_mod.VerifiedDir = .{ .dir = tmp.dir };
    var log_file = try tmp.dir.openFile(std.testing.io, "events.jsonl", .{});
    defer log_file.close(std.testing.io);

    var verified = (try openAndVerify(alloc, &dir, fixture_session_id, log_file, log.len)).?;
    defer verified.deinit(alloc);
    try std.testing.expectEqual(@as(u64, log.len), verified.covered_log_bytes);

    // Every frame decodes to its log line's event, in order.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var cursor = Cursor{ .file = verified.file, .frames = verified.frames };
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, log, "\n"), '\n');
    var count: usize = 0;
    var second_offset: ?u64 = null;
    while (lines.next()) |line| : (count += 1) {
        if (count == 1) second_offset = lines.index.? - line.len - 1;
        const saved = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), line, .{});
        const decoded = (try cursor.next(arena.allocator())).?;
        try std.testing.expectEqual(@as(u64, @intCast(saved.object.get("seq").?.integer)), decoded.seq);
        try std.testing.expectEqualStrings(saved.object.get("event").?.object.keys()[0], @tagName(decoded.event));
    }
    try std.testing.expect(count >= 2);
    try std.testing.expect((try cursor.next(arena.allocator())) == null);
    try std.testing.expectEqual(count, verified.frames.len);
    try std.testing.expectEqual(@as(u64, count), verified.last_seq);
    try cursor.seekLogOffset(second_offset.?);
    try std.testing.expectEqual(@as(u64, 2), (try cursor.next(arena.allocator())).?.seq);

    // Wrong session id, a shrunk log, and a rewritten tail all invalidate.
    try std.testing.expect((try openAndVerify(alloc, &dir, "another-id12", log_file, log.len)) == null);
    try std.testing.expect((try openAndVerify(alloc, &dir, fixture_session_id, log_file, log.len - 1)) == null);
    {
        var mutable = try tmp.dir.openFile(std.testing.io, "events.jsonl", .{ .mode = .read_write });
        defer mutable.close(std.testing.io);
        try mutable.writePositionalAll(std.testing.io, "X", log.len - 2);
    }
    try std.testing.expect((try openAndVerify(alloc, &dir, fixture_session_id, log_file, log.len)) == null);
}

test "history snapshot rejects version two caches before decoding" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const log = try copyFixtureSession(alloc, tmp.dir);
    defer alloc.free(log);
    var dir: io_mod.VerifiedDir = .{ .dir = tmp.dir };
    var log_file = try tmp.dir.openFile(std.testing.io, "events.jsonl", .{});
    defer log_file.close(std.testing.io);
    {
        // Version two encoded images without their source tag, so its frames
        // would misdecode; the header check refuses the file first.
        var cache = try tmp.dir.openFile(std.testing.io, file_name, .{ .mode = .read_write });
        defer cache.close(std.testing.io);
        var version: [8]u8 = undefined;
        std.mem.writeInt(u64, &version, 2, .little);
        try cache.writePositionalAll(std.testing.io, &version, magic.len);
    }
    var verified = try openAndVerify(alloc, &dir, fixture_session_id, log_file, log.len);
    defer if (verified) |*cache| cache.deinit(alloc);
    try std.testing.expect(verified == null);
}

test "history snapshot verification tolerates a torn tail as a shorter prefix" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const log = try copyFixtureSession(alloc, tmp.dir);
    defer alloc.free(log);
    var dir: io_mod.VerifiedDir = .{ .dir = tmp.dir };
    var log_file = try tmp.dir.openFile(std.testing.io, "events.jsonl", .{});
    defer log_file.close(std.testing.io);
    const frames = blk: {
        var whole = (try openAndVerify(alloc, &dir, fixture_session_id, log_file, log.len)).?;
        defer whole.deinit(alloc);
        break :blk whole.frames.len;
    };
    {
        // A plausible frame header with no payload after the last frame.
        var cache = try tmp.dir.openFile(std.testing.io, file_name, .{ .mode = .read_write });
        defer cache.close(std.testing.io);
        const fake: [8]u8 = .{ 0, 64, 0, 0, 1, 2, 3, 4 };
        try cache.writePositionalAll(std.testing.io, &fake, try cache.length(std.testing.io));
    }
    var verified = (try openAndVerify(alloc, &dir, fixture_session_id, log_file, log.len)).?;
    defer verified.deinit(alloc);
    try std.testing.expectEqual(frames, verified.frames.len);
    try std.testing.expectEqual(@as(u64, frames), verified.last_seq);
}

fn appendCacheInt(out: *std.ArrayList(u8), alloc: Allocator, value: u64) !void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, value, .little);
    try out.appendSlice(alloc, &buf);
}

fn appendCacheBytes(out: *std.ArrayList(u8), alloc: Allocator, bytes: []const u8) !void {
    try appendCacheInt(out, alloc, bytes.len);
    try out.appendSlice(alloc, bytes);
}

fn appendCacheFrame(
    out: *std.ArrayList(u8),
    alloc: Allocator,
    log_offset: u64,
    line_bytes: []const u8,
    seq: u64,
    ts_ms: i64,
    event_tag: std.meta.Tag(session_event.ConversationEvent),
    text: []const u8,
) !void {
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(alloc);
    try appendCacheInt(&payload, alloc, log_offset);
    try appendCacheInt(&payload, alloc, line_bytes.len);
    try appendCacheInt(&payload, alloc, std.hash.Crc32.hash(line_bytes));
    try appendCacheInt(&payload, alloc, 3); // schema_version
    try appendCacheInt(&payload, alloc, seq);
    try appendCacheInt(&payload, alloc, @bitCast(ts_ms));
    try payload.append(alloc, @backingInt(event_tag));
    switch (event_tag) {
        .user => {
            try appendCacheBytes(&payload, alloc, text);
            try appendCacheInt(&payload, alloc, 0); // images.len
            try payload.append(alloc, 0); // work_id == null; released v3 caches omit input_id
        },
        .steering => {
            try appendCacheBytes(&payload, alloc, text); // released v3 caches omit input_id
        },
        else => unreachable,
    }
    var head: [8]u8 = undefined;
    std.mem.writeInt(u32, head[0..4], @intCast(payload.items.len + 4), .little);
    std.mem.writeInt(u32, head[4..8], std.hash.Crc32.hash(payload.items), .little);
    try out.appendSlice(alloc, &head);
    try out.appendSlice(alloc, payload.items);
}

test "history snapshot decodes released cache user and steering frames with null input_id" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const line1 = "{\"schema_version\":3,\"seq\":1,\"timestamp_ms\":1792257548000,\"event\":{\"user\":{\"text\":\"released prompt\",\"images\":[],\"work_id\":null}}}\n";
    const line2 = "{\"schema_version\":3,\"seq\":2,\"timestamp_ms\":1792257548010,\"event\":{\"steering\":{\"text\":\"released steer\"}}}\n";
    const log = line1 ++ line2;
    try tmp.dir.writeFile(io, .{ .sub_path = "events.jsonl", .data = log });

    var cache: std.ArrayList(u8) = .empty;
    defer cache.deinit(alloc);
    try cache.appendSlice(alloc, magic);
    try appendCacheInt(&cache, alloc, format_version);
    try appendCacheInt(&cache, alloc, session_event.conversation_schema_version);
    try appendCacheBytes(&cache, alloc, fixture_session_id);
    try appendCacheFrame(&cache, alloc, 0, line1, 1, 1792257548000, .user, "released prompt");
    try appendCacheFrame(&cache, alloc, line1.len, line2, 2, 1792257548010, .steering, "released steer");
    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = cache.items });

    var dir: io_mod.VerifiedDir = .{ .dir = tmp.dir };
    var log_file = try tmp.dir.openFile(io, "events.jsonl", .{});
    defer log_file.close(io);

    var verified = (try openAndVerify(alloc, &dir, fixture_session_id, log_file, log.len)).?;
    defer verified.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), verified.frames.len);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var cursor = Cursor{ .file = verified.file, .frames = verified.frames };

    const first = (try cursor.next(arena.allocator())).?;
    try std.testing.expectEqualStrings("released prompt", first.event.user.text);
    try std.testing.expectEqual(@as(?u64, null), first.event.user.input_id);

    const second = (try cursor.next(arena.allocator())).?;
    try std.testing.expectEqualStrings("released steer", second.event.steering.text);
    try std.testing.expectEqual(@as(?u64, null), second.event.steering.input_id);

    try std.testing.expect((try cursor.next(arena.allocator())) == null);
}
