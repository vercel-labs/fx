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

const builtin = @import("builtin");
const std = @import("std");
const collections = @import("../shared/collections.zig");
const io_mod = @import("../shared/io.zig");
const session_event = @import("session_event.zig");
const testing_fifo = @import("../shared/testing_fifo.zig");
const types = @import("../shared/types.zig");

const Alignment = std.mem.Alignment;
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

    fn takeByte(self: *ByteCursor) DecodeError!u8 {
        return (try self.take(1))[0];
    }

    fn takeInt(self: *ByteCursor) DecodeError!u64 {
        const raw = try self.take(8);
        return std.mem.readInt(u64, raw[0..8], .little);
    }

    fn takeLen(self: *ByteCursor) DecodeError!usize {
        const len = std.math.cast(u32, try self.takeInt()) orelse return error.InvalidCache;
        return std.math.cast(usize, len) orelse return error.InvalidCache;
    }
};

// Descriptor tables generated once per root type and interpreted by `decodeDesc`
// and `freeDesc`, avoiding recursive per-type monomorphization across the event
// tree. Only non-slice optionals and tagged unions emit small per-type accessors
// so optional and union memory layouts stay delegated to the compiler.

const Kind = enum(u4) {
    void,
    bool,
    int,
    enum_range,
    enum_set,
    bytes,
    opt_bytes,
    slice,
    opt_slice,
    array_bytes,
    array,
    @"struct",
    optional,
    opt_niche,
    @"union",
};

const Flags = packed struct(u8) {
    needs_free: bool = false,
    signed: bool = false,
    min_wire_nz: bool = false,
    needs_align: bool = false,
    _pad: u4 = 0,
};

const Desc = struct {
    kind: Kind,
    flags: Flags = .{},
    /// `int`: bit width; `enum_*`: byte size; `slice`/`opt_slice`: `Alignment` log2.
    a: u8 = 0,
    /// `int`: byte size; `enum_range`: max tag (0..=255); `union`: `union_ops` index.
    b: u8 = 0,
    /// `struct`/`union`/`enum_set`: slice start; `array`: `arrays` index;
    /// `array_bytes`: low 16 bits of len; child-bearing kinds: child desc index.
    x: u16 = 0,
    /// `struct`/`union`/`enum_set`: slice len; `slice`/`opt_slice`: element size;
    /// `array_bytes`: high 16 bits of len; `optional`/`opt_niche`: ops index.
    y: u16 = 0,

    fn eql(lhs: Desc, rhs: Desc) bool {
        return lhs.kind == rhs.kind and
            @as(u8, @bitCast(lhs.flags)) == @as(u8, @bitCast(rhs.flags)) and
            lhs.a == rhs.a and lhs.b == rhs.b and lhs.x == rhs.x and lhs.y == rhs.y;
    }
};

const Field = struct {
    const absent_bit: u16 = 1 << 15;
    offset_and_absent: u16,
    desc: u16,

    fn init(off: u16, absent: bool, desc: u16) Field {
        return .{
            .offset_and_absent = off | (if (absent) absent_bit else 0),
            .desc = desc,
        };
    }

    fn offset(self: Field) usize {
        return self.offset_and_absent & ~absent_bit;
    }

    fn isAbsent(self: Field) bool {
        return (self.offset_and_absent & absent_bit) != 0;
    }
};

const Variant = struct {
    tag: u8,
    valid_wire: bool,
    desc: u16,
};

const ArrayInfo = struct {
    child: u16,
    len: u32,
    elem_size: u32,
};

const OptOp = enum(u2) { set_null, get_some, init_some };
const OptFn = *const fn (out: *anyopaque, op: OptOp) ?*anyopaque;
const OptDecodeFn = *const fn (schema: *const Schema, cur: *ByteCursor, alloc: Allocator, out: *anyopaque, child: u16) DecodeError!void;
const OptNiche = struct { op: OptFn, decode: OptDecodeFn };

const union_read_tag: u16 = std.math.maxInt(u16);
const UnionFn = *const fn (out: *anyopaque, set_index: u16, out_index: ?*u16) *anyopaque;

const Schema = struct {
    root: u16,
    descs: []const Desc,
    fields: []const Field,
    variants: []const Variant,
    enum_tags: []const u8,
    arrays: []const ArrayInfo,
    opt_ops: []const OptFn,
    opt_niches: []const OptNiche,
    union_ops: []const UnionFn,
};

fn zeroVal(comptime T: type) T {
    if (T == void) return {};
    return std.mem.zeroes(T);
}

fn needsFree(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .optional => |info| needsFree(info.child),
        .pointer => |info| info.size == .slice and @sizeOf(info.child) > 0,
        .array => |info| info.len > 0 and needsFree(info.child),
        .@"struct" => |info| inline for (info.field_types) |FieldType| {
            if (needsFree(FieldType)) break true;
        } else false,
        .@"union" => |info| inline for (info.field_types) |Payload| {
            if (needsFree(Payload)) break true;
        } else false,
        else => false,
    };
}

fn OptOps(comptime T: type) type {
    const Child = @typeInfo(T).optional.child;
    return struct {
        fn op(out: *anyopaque, mode: OptOp) ?*anyopaque {
            const slot: *T = @ptrCast(@alignCast(out));
            return switch (mode) {
                .set_null => blk: {
                    slot.* = null;
                    break :blk null;
                },
                .get_some => blk: {
                    if (comptime !needsFree(Child)) unreachable;
                    if (slot.*) |*inner| {
                        break :blk if (comptime @sizeOf(Child) == 0) out else @ptrCast(inner);
                    }
                    break :blk null;
                },
                .init_some => blk: {
                    if (comptime @sizeOf(Child) == 0) {
                        slot.* = zeroVal(Child);
                        break :blk out;
                    }
                    slot.* = @as(Child, undefined);
                    break :blk @ptrCast(&slot.*.?);
                },
            };
        }
    };
}

fn OptNicheOps(comptime T: type) type {
    const Child = @typeInfo(T).optional.child;
    return struct {
        fn op(out: *anyopaque, mode: OptOp) ?*anyopaque {
            const slot: *T = @ptrCast(@alignCast(out));
            return switch (mode) {
                .set_null => blk: {
                    slot.* = null;
                    break :blk null;
                },
                .get_some => blk: {
                    if (comptime !needsFree(Child)) unreachable;
                    if (slot.*) |*inner| {
                        break :blk if (comptime @sizeOf(Child) == 0) out else @ptrCast(inner);
                    }
                    break :blk null;
                },
                .init_some => unreachable,
            };
        }

        fn decode(schema: *const Schema, cur: *ByteCursor, alloc: Allocator, out: *anyopaque, child: u16) DecodeError!void {
            var payload: Child = if (comptime @sizeOf(Child) == 0) zeroVal(Child) else undefined;
            var dummy: u8 = 0;
            const dst: *anyopaque = if (comptime @sizeOf(Child) == 0) @ptrCast(&dummy) else @ptrCast(&payload);
            try decodeDesc(schema, cur, alloc, dst, child);
            const slot: *T = @ptrCast(@alignCast(out));
            slot.* = payload;
        }
    };
}

fn variantIndex(comptime T: type, comptime target: std.meta.Tag(T)) u16 {
    const info = @typeInfo(T).@"union";
    inline for (info.field_names, 0..) |name, i| {
        if (@field(std.meta.Tag(T), name) == target) return @intCast(i);
    }
    unreachable;
}

fn UnionOps(comptime T: type) type {
    const info = @typeInfo(T).@"union";
    return struct {
        fn access(out: *anyopaque, set_index: u16, out_index: ?*u16) *anyopaque {
            const value: *T = @ptrCast(@alignCast(out));
            if (set_index != union_read_tag) {
                switch (set_index) {
                    inline 0...info.field_names.len - 1 => |i| {
                        const name = info.field_names[i];
                        const Payload = info.field_types[i];
                        if (comptime @sizeOf(Payload) == 0) {
                            value.* = @unionInit(T, name, zeroVal(Payload));
                            return out;
                        }
                        value.* = @unionInit(T, name, undefined);
                        return @ptrCast(&@field(value.*, name));
                    },
                    else => unreachable,
                }
            }
            if (comptime !needsFree(T)) unreachable;
            switch (std.meta.activeTag(value.*)) {
                inline else => |field_tag| {
                    const i = comptime variantIndex(T, field_tag);
                    out_index.?.* = i;
                    const name = info.field_names[i];
                    const Payload = info.field_types[i];
                    if (comptime @sizeOf(Payload) == 0) return out;
                    return @ptrCast(&@field(value.*, name));
                },
            }
        }
    };
}

const SchemaBuilder = struct {
    const max_descs = 1024;
    const max_fields = 4096;
    const max_variants = 1024;
    const max_enum_tags = 2048;
    const max_arrays = 256;
    const max_opt_ops = 512;
    const max_union_ops = 256;

    seen_types: [max_descs]type = undefined,
    seen_ids: [max_descs]u16 = undefined,
    seen_len: usize = 0,

    descs: [max_descs]Desc = undefined,
    descs_len: usize = 0,
    fields: [max_fields]Field = undefined,
    fields_len: usize = 0,
    variants: [max_variants]Variant = undefined,
    variants_len: usize = 0,
    enum_tags: [max_enum_tags]u8 = undefined,
    enum_tags_len: usize = 0,
    arrays: [max_arrays]ArrayInfo = undefined,
    arrays_len: usize = 0,
    opt_ops: [max_opt_ops]OptFn = undefined,
    opt_ops_len: usize = 0,
    opt_niches: [max_opt_ops]OptNiche = undefined,
    opt_niches_len: usize = 0,
    union_ops: [max_union_ops]UnionFn = undefined,
    union_ops_len: usize = 0,

    fn internDesc(comptime self: *SchemaBuilder, desc: Desc) u16 {
        for (self.descs[0..self.descs_len], 0..) |existing, i| {
            if (existing.eql(desc)) return @intCast(i);
        }
        if (self.descs_len >= max_descs) @compileError("snapshot codec: descriptor table overflow");
        const id: u16 = @intCast(self.descs_len);
        self.descs[self.descs_len] = desc;
        self.descs_len += 1;
        return id;
    }

    fn add(comptime self: *SchemaBuilder, comptime T: type) u16 {
        for (self.seen_types[0..self.seen_len], 0..) |seen, i| {
            if (seen == T) return self.seen_ids[i];
        }
        const id = self.build(T);
        if (self.seen_len >= max_descs) @compileError("snapshot codec: type cache overflow");
        self.seen_types[self.seen_len] = T;
        self.seen_ids[self.seen_len] = id;
        self.seen_len += 1;
        return id;
    }

    fn build(comptime self: *SchemaBuilder, comptime T: type) u16 {
        switch (@typeInfo(T)) {
            .void => return self.internDesc(.{ .kind = .void }),
            .bool => return self.internDesc(.{
                .kind = .bool,
                .flags = .{ .min_wire_nz = true },
            }),
            .int => |info| {
                if (info.bits > 64) @compileError("snapshot codec: integer too wide: " ++ @typeName(T));
                const size = @sizeOf(T);
                if (size != 0 and size != 1 and size != 2 and size != 4 and size != 8) {
                    @compileError("snapshot codec: unsupported integer size: " ++ @typeName(T));
                }
                return self.internDesc(.{
                    .kind = .int,
                    .flags = .{ .signed = info.signedness == .signed, .min_wire_nz = true },
                    .a = @intCast(info.bits),
                    .b = @intCast(size),
                });
            },
            .@"enum" => |info| {
                const size = @sizeOf(T);
                if (size != 0 and size != 1 and size != 2 and size != 4 and size != 8) {
                    @compileError("snapshot codec: unsupported enum size: " ++ @typeName(T));
                }
                var valid: [256]u8 = undefined;
                var count: usize = 0;
                for (info.field_values) |v| {
                    if (v >= 0 and v <= 255) {
                        valid[count] = @intCast(v);
                        count += 1;
                    }
                }
                if (count > 0) {
                    var seen: [256]bool = @splat(false);
                    var contiguous = true;
                    for (valid[0..count]) |tag| {
                        if (tag >= count or seen[tag]) {
                            contiguous = false;
                            break;
                        }
                        seen[tag] = true;
                    }
                    if (contiguous) {
                        return self.internDesc(.{
                            .kind = .enum_range,
                            .flags = .{ .min_wire_nz = true },
                            .a = @intCast(size),
                            .b = @intCast(count - 1),
                        });
                    }
                }
                if (self.enum_tags_len + count > max_enum_tags) @compileError("snapshot codec: enum tag table overflow");
                const start: u16 = @intCast(self.enum_tags_len);
                for (valid[0..count]) |tag| {
                    self.enum_tags[self.enum_tags_len] = tag;
                    self.enum_tags_len += 1;
                }
                return self.internDesc(.{
                    .kind = .enum_set,
                    .flags = .{ .min_wire_nz = true },
                    .a = @intCast(size),
                    .x = start,
                    .y = @intCast(count),
                });
            },
            .optional => |info| {
                if (@typeInfo(info.child) == .pointer) {
                    const ptr_info = @typeInfo(info.child).pointer;
                    if (ptr_info.size == .slice and ptr_info.sentinel_ptr == null) {
                        if (ptr_info.child == u8) {
                            std.debug.assert(@sizeOf(T) == @sizeOf(?[]u8) and @alignOf(T) == @alignOf(?[]u8));
                            return self.internDesc(.{
                                .kind = .opt_bytes,
                                .flags = .{ .needs_free = true, .min_wire_nz = true, .needs_align = true },
                            });
                        }
                        const elem_size = @sizeOf(ptr_info.child);
                        if (elem_size <= std.math.maxInt(u16)) {
                            std.debug.assert(@sizeOf(T) == @sizeOf(?[]u8) and @alignOf(T) == @alignOf(?[]u8));
                            const child_id = self.add(ptr_info.child);
                            return self.internDesc(.{
                                .kind = .opt_slice,
                                .flags = .{ .needs_free = elem_size > 0, .min_wire_nz = true, .needs_align = true },
                                .a = @backingInt(Alignment.of(ptr_info.child)),
                                .x = child_id,
                                .y = @intCast(elem_size),
                            });
                        }
                    }
                }
                const child_id = self.add(info.child);
                const child_free = self.descs[child_id].flags.needs_free;
                if (@sizeOf(T) > @sizeOf(info.child)) {
                    if (self.opt_ops_len >= max_opt_ops) @compileError("snapshot codec: optional table overflow");
                    const op_idx: u16 = @intCast(self.opt_ops_len);
                    self.opt_ops[self.opt_ops_len] = OptOps(T).op;
                    self.opt_ops_len += 1;
                    return self.internDesc(.{
                        .kind = .optional,
                        .flags = .{ .needs_free = child_free, .min_wire_nz = true, .needs_align = true },
                        .x = child_id,
                        .y = op_idx,
                    });
                }
                if (self.opt_niches_len >= max_opt_ops) @compileError("snapshot codec: niche optional table overflow");
                const niche_idx: u16 = @intCast(self.opt_niches_len);
                self.opt_niches[self.opt_niches_len] = .{
                    .op = OptNicheOps(T).op,
                    .decode = OptNicheOps(T).decode,
                };
                self.opt_niches_len += 1;
                return self.internDesc(.{
                    .kind = .opt_niche,
                    .flags = .{ .needs_free = child_free, .min_wire_nz = true, .needs_align = true },
                    .x = child_id,
                    .y = niche_idx,
                });
            },
            .pointer => |info| {
                if (info.size != .slice) @compileError("snapshot codec: unsupported pointer: " ++ @typeName(T));
                if (info.sentinel_ptr != null) @compileError("snapshot codec: unsupported sentinel slice: " ++ @typeName(T));
                if (info.child == u8) {
                    return self.internDesc(.{
                        .kind = .bytes,
                        .flags = .{ .needs_free = true, .min_wire_nz = true, .needs_align = true },
                    });
                }
                const child_id = self.add(info.child);
                const elem_size = @sizeOf(info.child);
                if (elem_size > std.math.maxInt(u16)) @compileError("snapshot codec: slice element too large: " ++ @typeName(T));
                std.debug.assert(@sizeOf(T) == @sizeOf([]u8) and @alignOf(T) == @alignOf([]u8));
                return self.internDesc(.{
                    .kind = .slice,
                    .flags = .{ .needs_free = elem_size > 0, .min_wire_nz = true, .needs_align = true },
                    .a = @backingInt(Alignment.of(info.child)),
                    .x = child_id,
                    .y = @intCast(elem_size),
                });
            },
            .array => |info| {
                if (info.sentinel_ptr != null) @compileError("snapshot codec: unsupported sentinel array: " ++ @typeName(T));
                if (info.child == u8) {
                    if (info.len > std.math.maxInt(u32)) @compileError("snapshot codec: byte array too large: " ++ @typeName(T));
                    const len32: u32 = @intCast(info.len);
                    return self.internDesc(.{
                        .kind = .array_bytes,
                        .flags = .{ .min_wire_nz = info.len > 0 },
                        .x = @truncate(len32),
                        .y = @truncate(len32 >> 16),
                    });
                }
                const child_id = self.add(info.child);
                const child_flags = self.descs[child_id].flags;
                if (self.arrays_len >= max_arrays) @compileError("snapshot codec: array table overflow");
                const idx: u16 = @intCast(self.arrays_len);
                self.arrays[self.arrays_len] = .{
                    .child = child_id,
                    .len = @intCast(info.len),
                    .elem_size = @intCast(@sizeOf(info.child)),
                };
                self.arrays_len += 1;
                return self.internDesc(.{
                    .kind = .array,
                    .flags = .{
                        .needs_free = info.len > 0 and child_flags.needs_free,
                        .min_wire_nz = info.len > 0 and child_flags.min_wire_nz,
                        .needs_align = child_flags.needs_align,
                    },
                    .x = idx,
                });
            },
            .@"struct" => |info| {
                if (info.layout == .@"packed") @compileError("snapshot codec: unsupported packed struct: " ++ @typeName(T));
                var local: [info.field_names.len]Field = undefined;
                var any_free = false;
                var any_wire = false;
                var any_align = false;
                inline for (info.field_names, info.field_types, info.field_attrs, 0..) |name, FieldType, attr, i| {
                    if (attr.@"comptime") @compileError("snapshot codec: comptime field: " ++ @typeName(T) ++ "." ++ name);
                    const off = @offsetOf(T, name);
                    if (off >= Field.absent_bit) @compileError("snapshot codec: field offset overflow: " ++ @typeName(T) ++ "." ++ name);
                    const is_absent = absentFromCaches(T, name);
                    if (is_absent and @typeInfo(FieldType) != .optional) {
                        @compileError("snapshot codec: absent field must be optional: " ++ @typeName(T) ++ "." ++ name);
                    }
                    const child_id = self.add(FieldType);
                    const cf = self.descs[child_id].flags;
                    const req = @alignOf(FieldType);
                    if (cf.needs_align and req > 1 and (@alignOf(T) < req or off % req != 0)) {
                        @compileError("snapshot codec: underaligned field: " ++ @typeName(T) ++ "." ++ name);
                    }
                    if (cf.needs_free) any_free = true;
                    if (!is_absent and cf.min_wire_nz) any_wire = true;
                    if (cf.needs_align) any_align = true;
                    local[i] = Field.init(@intCast(off), is_absent, child_id);
                }
                if (self.fields_len + local.len > max_fields) @compileError("snapshot codec: field table overflow");
                const start: u16 = @intCast(self.fields_len);
                for (local) |f| {
                    self.fields[self.fields_len] = f;
                    self.fields_len += 1;
                }
                return self.internDesc(.{
                    .kind = .@"struct",
                    .flags = .{ .needs_free = any_free, .min_wire_nz = any_wire, .needs_align = any_align },
                    .x = start,
                    .y = @intCast(local.len),
                });
            },
            .@"union" => |info| {
                if (info.tag_type == null) @compileError("snapshot codec: untagged union: " ++ @typeName(T));
                if (info.field_names.len >= union_read_tag) @compileError("snapshot codec: too many union variants: " ++ @typeName(T));
                var local: [info.field_names.len]Variant = undefined;
                var any_free = false;
                inline for (info.field_names, info.field_types, 0..) |name, Payload, i| {
                    const backing = @backingInt(@field(std.meta.Tag(T), name));
                    const child_id = self.add(Payload);
                    if (self.descs[child_id].flags.needs_free) any_free = true;
                    const in_range = backing >= 0 and backing <= 255;
                    local[i] = .{
                        .tag = if (in_range) @intCast(backing) else 0,
                        .valid_wire = in_range,
                        .desc = child_id,
                    };
                }
                if (self.variants_len + local.len > max_variants) @compileError("snapshot codec: variant table overflow");
                const start: u16 = @intCast(self.variants_len);
                for (local) |v| {
                    self.variants[self.variants_len] = v;
                    self.variants_len += 1;
                }
                var op_idx: u8 = 0;
                if (local.len > 0) {
                    if (self.union_ops_len >= max_union_ops) @compileError("snapshot codec: union table overflow");
                    op_idx = @intCast(self.union_ops_len);
                    self.union_ops[self.union_ops_len] = UnionOps(T).access;
                    self.union_ops_len += 1;
                }
                return self.internDesc(.{
                    .kind = .@"union",
                    .flags = .{ .needs_free = any_free, .min_wire_nz = true, .needs_align = true },
                    .b = op_idx,
                    .x = start,
                    .y = @intCast(local.len),
                });
            },
            else => @compileError("snapshot codec: unsupported type: " ++ @typeName(T)),
        }
    }
};

fn buildSchema(comptime T: type) Schema {
    comptime {
        @setEvalBranchQuota(100_000);
        var b: SchemaBuilder = .{};
        const root = b.add(T);
        const descs = b.descs[0..b.descs_len].*;
        const fields = b.fields[0..b.fields_len].*;
        const variants = b.variants[0..b.variants_len].*;
        const enum_tags = b.enum_tags[0..b.enum_tags_len].*;
        const arrays = b.arrays[0..b.arrays_len].*;
        const opt_ops = b.opt_ops[0..b.opt_ops_len].*;
        const opt_niches = b.opt_niches[0..b.opt_niches_len].*;
        const union_ops = b.union_ops[0..b.union_ops_len].*;
        return .{
            .root = root,
            .descs = &descs,
            .fields = &fields,
            .variants = &variants,
            .enum_tags = &enum_tags,
            .arrays = &arrays,
            .opt_ops = &opt_ops,
            .opt_niches = &opt_niches,
            .union_ops = &union_ops,
        };
    }
}

fn SchemaOf(comptime T: type) type {
    return struct {
        const value: Schema = buildSchema(T);
    };
}

fn alignmentFromLog2(log2: u8) Alignment {
    return @fromBackingInt(@intCast(log2));
}

fn writeIntBytes(out: [*]u8, size: u8, value: u64) void {
    const native = builtin.target.cpu.arch.endian();
    switch (size) {
        0 => {},
        1 => out[0] = @truncate(value),
        2 => std.mem.writeInt(u16, out[0..2], @truncate(value), native),
        4 => std.mem.writeInt(u32, out[0..4], @truncate(value), native),
        8 => std.mem.writeInt(u64, out[0..8], value, native),
        else => unreachable,
    }
}

fn decodeBytes(cur: *ByteCursor, alloc: Allocator) DecodeError![]u8 {
    const len = try cur.takeLen();
    const raw = try cur.take(len);
    return alloc.dupe(u8, raw);
}

fn decodeRawSlice(
    schema: *const Schema,
    cur: *ByteCursor,
    alloc: Allocator,
    child: u16,
    elem_size: usize,
    alignment: Alignment,
) DecodeError![]u8 {
    const count = try cur.takeLen();
    const empty: [*]u8 = @ptrFromInt(alignment.toByteUnits());
    if (count == 0) return empty[0..0];
    if (schema.descs[child].flags.min_wire_nz and count > cur.bytes.len - cur.pos) {
        return error.InvalidCache;
    }
    if (elem_size == 0) {
        if (schema.descs[child].flags.min_wire_nz) {
            var dummy: u8 = 0;
            for (0..count) |_| {
                try decodeDesc(schema, cur, alloc, @ptrCast(&dummy), child);
            }
        }
        return empty[0..count];
    }
    const total_bytes = std.math.mul(usize, count, elem_size) catch return error.OutOfMemory;
    const ptr = alloc.rawAlloc(total_bytes, alignment, @returnAddress()) orelse return error.OutOfMemory;
    var initialized: usize = 0;
    errdefer {
        freeArray(schema, alloc, ptr, initialized, child, elem_size);
        alloc.rawFree(ptr[0..total_bytes], alignment, @returnAddress());
    }
    for (0..count) |i| {
        try decodeDesc(schema, cur, alloc, @ptrCast(ptr + i * elem_size), child);
        initialized += 1;
    }
    return ptr[0..count];
}

fn freeArray(schema: *const Schema, alloc: Allocator, base: [*]u8, count: usize, child: u16, elem_size: usize) void {
    if (!schema.descs[child].flags.needs_free) return;
    for (0..count) |i| {
        freeDesc(schema, alloc, @ptrCast(base + i * elem_size), child);
    }
}

fn freeRawSlice(schema: *const Schema, alloc: Allocator, slice: []u8, child: u16, elem_size: usize, alignment: Alignment) void {
    if (slice.len == 0 or elem_size == 0) return;
    freeArray(schema, alloc, slice.ptr, slice.len, child, elem_size);
    alloc.rawFree(slice.ptr[0 .. slice.len * elem_size], alignment, @returnAddress());
}

fn setOptionalNull(schema: *const Schema, out: *anyopaque, desc_id: u16) void {
    const d = schema.descs[desc_id];
    switch (d.kind) {
        .opt_bytes, .opt_slice => {
            const slot: *?[]u8 = @ptrCast(@alignCast(out));
            slot.* = null;
        },
        .optional => _ = schema.opt_ops[d.y](out, .set_null),
        .opt_niche => _ = schema.opt_niches[d.y].op(out, .set_null),
        else => unreachable,
    }
}

noinline fn decodeDesc(
    schema: *const Schema,
    cur: *ByteCursor,
    alloc: Allocator,
    out: *anyopaque,
    desc_id: u16,
) DecodeError!void {
    const d = schema.descs[desc_id];
    const base: [*]u8 = @ptrCast(out);
    switch (d.kind) {
        .void => {},
        .bool => {
            const raw = try cur.takeByte();
            if (raw > 1) return error.InvalidCache;
            base[0] = raw;
        },
        .int => {
            const wide = try cur.takeInt();
            if (d.a == 0) {
                if (wide != 0) return error.InvalidCache;
                return;
            }
            if (d.a < 64) {
                if (d.flags.signed) {
                    const half = @as(u64, 1) << @intCast(d.a - 1);
                    if (wide +% half >= (half << 1)) return error.InvalidCache;
                } else {
                    if ((wide >> @intCast(d.a)) != 0) return error.InvalidCache;
                }
            }
            writeIntBytes(base, d.b, wide);
        },
        .enum_range => {
            const tag = try cur.takeByte();
            if (tag > d.b) return error.InvalidCache;
            writeIntBytes(base, d.a, tag);
        },
        .enum_set => {
            const tag = try cur.takeByte();
            const tags = schema.enum_tags[d.x .. d.x + d.y];
            if (std.mem.findScalar(u8, tags, tag) == null) return error.InvalidCache;
            writeIntBytes(base, d.a, tag);
        },
        .bytes => {
            const slot: *[]u8 = @ptrCast(@alignCast(out));
            slot.* = try decodeBytes(cur, alloc);
        },
        .opt_bytes => {
            const slot: *?[]u8 = @ptrCast(@alignCast(out));
            slot.* = switch (try cur.takeByte()) {
                0 => null,
                1 => try decodeBytes(cur, alloc),
                else => return error.InvalidCache,
            };
        },
        .slice => {
            const slot: *[]u8 = @ptrCast(@alignCast(out));
            slot.* = try decodeRawSlice(schema, cur, alloc, d.x, d.y, alignmentFromLog2(d.a));
        },
        .opt_slice => {
            const slot: *?[]u8 = @ptrCast(@alignCast(out));
            slot.* = switch (try cur.takeByte()) {
                0 => null,
                1 => try decodeRawSlice(schema, cur, alloc, d.x, d.y, alignmentFromLog2(d.a)),
                else => return error.InvalidCache,
            };
        },
        .array_bytes => {
            const len: usize = @as(u32, d.x) | (@as(u32, d.y) << 16);
            const raw = try cur.take(len);
            if (len != 0) @memcpy(base[0..len], raw);
        },
        .array => {
            const info = schema.arrays[d.x];
            var initialized: usize = 0;
            errdefer freeArray(schema, alloc, base, initialized, info.child, info.elem_size);
            for (0..info.len) |i| {
                try decodeDesc(schema, cur, alloc, @ptrCast(base + i * info.elem_size), info.child);
                initialized += 1;
            }
        },
        .@"struct" => {
            const fields = schema.fields[d.x .. d.x + d.y];
            var initialized: usize = 0;
            errdefer {
                for (fields[0..initialized]) |field| {
                    if (!field.isAbsent()) {
                        freeDesc(schema, alloc, @ptrCast(base + field.offset()), field.desc);
                    }
                }
            }
            for (fields) |field| {
                const dst: *anyopaque = @ptrCast(base + field.offset());
                if (field.isAbsent()) {
                    setOptionalNull(schema, dst, field.desc);
                } else {
                    try decodeDesc(schema, cur, alloc, dst, field.desc);
                }
                initialized += 1;
            }
        },
        .optional => {
            const opt_fn = schema.opt_ops[d.y];
            switch (try cur.takeByte()) {
                0 => _ = opt_fn(out, .set_null),
                1 => {
                    const inner = opt_fn(out, .init_some).?;
                    errdefer _ = opt_fn(out, .set_null);
                    try decodeDesc(schema, cur, alloc, inner, d.x);
                },
                else => return error.InvalidCache,
            }
        },
        .opt_niche => {
            const niche = schema.opt_niches[d.y];
            switch (try cur.takeByte()) {
                0 => _ = niche.op(out, .set_null),
                1 => try niche.decode(schema, cur, alloc, out, d.x),
                else => return error.InvalidCache,
            }
        },
        .@"union" => {
            const raw = try cur.takeByte();
            const variants = schema.variants[d.x .. d.x + d.y];
            for (variants, 0..) |variant, i| {
                if (variant.valid_wire and variant.tag == raw) {
                    const payload = schema.union_ops[d.b](out, @intCast(i), null);
                    try decodeDesc(schema, cur, alloc, payload, variant.desc);
                    return;
                }
            }
            return error.InvalidCache;
        },
    }
}

noinline fn freeDesc(schema: *const Schema, alloc: Allocator, out: *anyopaque, desc_id: u16) void {
    const d = schema.descs[desc_id];
    if (!d.flags.needs_free) return;
    const base: [*]u8 = @ptrCast(out);
    switch (d.kind) {
        .bytes => {
            const slot: *[]u8 = @ptrCast(@alignCast(out));
            if (slot.len != 0) alloc.free(slot.*);
        },
        .opt_bytes => {
            const slot: *?[]u8 = @ptrCast(@alignCast(out));
            if (slot.*) |slice| {
                if (slice.len != 0) alloc.free(slice);
            }
        },
        .slice => {
            const slot: *[]u8 = @ptrCast(@alignCast(out));
            freeRawSlice(schema, alloc, slot.*, d.x, d.y, alignmentFromLog2(d.a));
        },
        .opt_slice => {
            const slot: *?[]u8 = @ptrCast(@alignCast(out));
            if (slot.*) |slice| {
                freeRawSlice(schema, alloc, slice, d.x, d.y, alignmentFromLog2(d.a));
            }
        },
        .array => {
            const info = schema.arrays[d.x];
            freeArray(schema, alloc, base, info.len, info.child, info.elem_size);
        },
        .@"struct" => {
            for (schema.fields[d.x .. d.x + d.y]) |field| {
                freeDesc(schema, alloc, @ptrCast(base + field.offset()), field.desc);
            }
        },
        .optional => {
            if (schema.opt_ops[d.y](out, .get_some)) |inner| {
                freeDesc(schema, alloc, inner, d.x);
            }
        },
        .opt_niche => {
            if (schema.opt_niches[d.y].op(out, .get_some)) |inner| {
                freeDesc(schema, alloc, inner, d.x);
            }
        },
        .@"union" => {
            var active_idx: u16 = undefined;
            const payload = schema.union_ops[d.b](out, union_read_tag, &active_idx);
            freeDesc(schema, alloc, payload, schema.variants[d.x + active_idx].desc);
        },
        else => {},
    }
}

fn decodeAny(comptime T: type, alloc: Allocator, cur: *ByteCursor) DecodeError!T {
    const schema = &SchemaOf(T).value;
    var value: T = if (comptime @sizeOf(T) == 0) zeroVal(T) else undefined;
    var dummy: u8 = 0;
    const out: *anyopaque = if (comptime @sizeOf(T) == 0) @ptrCast(&dummy) else @ptrCast(&value);
    try decodeDesc(schema, cur, alloc, out, schema.root);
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
    /// CRC32 of the corresponding log line bytes.
    line_crc: u32,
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
            .line_crc = line_crc,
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
