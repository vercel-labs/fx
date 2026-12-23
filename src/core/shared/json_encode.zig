//! Drop-in compact JSON serializer matching `std.json.Stringify.value(value, .{}, writer)`.
//!
//! `std.json.Stringify.write` specializes code for every struct, slice, and
//! optional it serializes. Here each type compiles once into a flat byte
//! stream of opcodes, field offsets, and names, and one shared interpreter
//! walks that stream at run time. Only types with custom `jsonStringify`,
//! non-scalar optionals, tagged unions, floats, non-standard integers,
//! non-sequential or non-exhaustive enums, recursive references, and shapes
//! without flat byte offsets (tuples, packed structs, sentinel slices) emit a
//! small per-type helper pointer in an auxiliary table.
//!
//! For the same value, output matches `std.json.Stringify.value(value, .{}, writer)`
//! byte for byte. String escaping delegates to `std.json.Stringify.encodeJsonString`.

const std = @import("std");

const Writer = std.Io.Writer;
const Error = Writer.Error;
const json = std.json;

/// Writes `value` as minified JSON to `writer`, matching
/// `std.json.Stringify.value(value, .{}, writer)`.
pub inline fn write(writer: *Writer, value: anytype) Error!void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .null => return writer.writeAll("null"),
        .comptime_int, .comptime_float, .enum_literal => return writer.writeAll(comptime comptimeEncodeValue(value)),
        .void => @compileError("Unable to stringify type 'void'"),
        else => {},
    }
    if (comptime isAllComptimeValue(T)) {
        return writer.writeAll(comptime comptimeEncodeValue(value));
    }
    const desc = comptime describe(T);
    if (comptime @sizeOf(T) == 0) {
        return writeDesc(writer, desc, empty_ptr);
    }
    const copy: T = value;
    return writeDesc(writer, desc, @ptrCast(&copy));
}

const empty_ptr: *const anyopaque = @ptrFromInt(1);
const empty_aux = [_]*const anyopaque{};

const Desc = struct {
    code: []const u8,
    aux: [*]const *const anyopaque,
};

const CustomFn = *const fn (writer: *Writer, ptr: *const anyopaque) Error!void;
const UnwrapFn = *const fn (ptr: *const anyopaque) ?*const anyopaque;
const UnionFn = *const fn (ptr: *const anyopaque) ActiveVariant;
const TagFn = *const fn (ptr: *const anyopaque) u64;

const ActiveVariant = struct {
    index: usize,
    payload: *const anyopaque,
};

const Op = enum(u8) {
    null_val,
    zero,
    bool_val,
    u8,
    u16,
    u32,
    u64,
    i8,
    i16,
    i32,
    i64,
    bytes_slice,
    bytes_array,
    static_str,
    opt_bool,
    opt_u8,
    opt_u16,
    opt_u32,
    opt_u64,
    opt_i8,
    opt_i16,
    opt_i32,
    opt_i64,
    opt_bytes_slice,
    opt_fn,
    ptr_one,
    slice,
    array,
    object,
    enum_seq,
    union_tagged,
    custom,
    ref,
};

const EnumTagKind = enum(u8) {
    zero,
    u8,
    u16,
    u32,
    u64,
    i8,
    i16,
    i32,
    i64,
    fn_tag,
};

const AuxKind = enum(u8) {
    custom,
    std_fallback,
    opt,
    tagged_union,
    enum_tag,
    ref,
    static_bytes,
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
    @setEvalBranchQuota(100_000);
    var builder: Builder = .{};
    builder.emitType(T, &.{});
    const final_code = builder.code[0..builder.code.len].*;
    if (builder.aux.len == 0) {
        return .{ .code = &final_code, .aux = &empty_aux };
    }
    const final_aux = builder.aux[0..builder.aux.len].*;
    return .{ .code = &final_code, .aux = &final_aux };
}

fn isAllComptimeValue(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => |info| {
            if (std.meta.hasFn(T, "jsonStringify")) return false;
            if (info.layout == .@"packed") return false;
            for (info.field_types, info.field_attrs) |FieldType, attrs| {
                if (FieldType == void) continue;
                if (!attrs.@"comptime") return false;
            }
            return true;
        },
        else => false,
    };
}

fn isVisited(comptime visited: []const type, comptime T: type) bool {
    for (visited) |candidate| {
        if (candidate == T) return true;
    }
    return false;
}

fn comptimeEncodeValue(comptime val: anytype) []const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        var counting: Writer.Discarding = .init(&.{});
        json.Stringify.value(val, .{}, &counting.writer) catch unreachable;
        const len: usize = @intCast(counting.fullCount());
        var buf: [len]u8 = undefined;
        var fixed: Writer = .fixed(&buf);
        json.Stringify.value(val, .{}, &fixed) catch unreachable;
        const final = buf;
        return &final;
    }
}

fn scalarIntOp(comptime T: type) ?Op {
    const info = @typeInfo(T).int;
    if (info.bits == 0) return .zero;
    return switch (info.signedness) {
        .unsigned => switch (info.bits) {
            8 => .u8,
            16 => .u16,
            32 => .u32,
            64 => .u64,
            else => null,
        },
        .signed => switch (info.bits) {
            8 => .i8,
            16 => .i16,
            32 => .i32,
            64 => .i64,
            else => null,
        },
    };
}

fn scalarOptOp(comptime Child: type) ?Op {
    if (Child == bool) return .opt_bool;
    if (Child == []const u8 or Child == []u8) return .opt_bytes_slice;
    return switch (@typeInfo(Child)) {
        .int => |info| switch (info.signedness) {
            .unsigned => switch (info.bits) {
                8 => .opt_u8,
                16 => .opt_u16,
                32 => .opt_u32,
                64 => .opt_u64,
                else => null,
            },
            .signed => switch (info.bits) {
                8 => .opt_i8,
                16 => .opt_i16,
                32 => .opt_i32,
                64 => .opt_i64,
                else => null,
            },
        },
        else => null,
    };
}

fn enumTagKind(comptime Tag: type) EnumTagKind {
    const info = @typeInfo(Tag).int;
    if (info.bits == 0) return .zero;
    return switch (info.signedness) {
        .unsigned => switch (info.bits) {
            8 => .u8,
            16 => .u16,
            32 => .u32,
            64 => .u64,
            else => .fn_tag,
        },
        .signed => switch (info.bits) {
            8 => .i8,
            16 => .i16,
            32 => .i32,
            64 => .i64,
            else => .fn_tag,
        },
    };
}

fn isSequentialEnum(comptime T: type) bool {
    const info = @typeInfo(T).@"enum";
    if (info.mode == .nonexhaustive) return false;
    if (info.field_names.len > std.math.maxInt(u16)) return false;
    if (@typeInfo(info.tag_type).int.bits > 64) return false;
    for (info.field_names, 0..) |name, i| {
        if (name.len > std.math.maxInt(u8)) return false;
        if (@backingInt(@field(T, name)) != i) return false;
    }
    return true;
}

const Builder = struct {
    code: []const u8 = &.{},
    aux: []const *const anyopaque = &.{},
    aux_kinds: []const AuxKind = &.{},
    aux_types: []const type = &.{},

    fn emitByte(comptime self: *Builder, comptime byte: u8) void {
        self.code = self.code ++ &[1]u8{byte};
    }

    fn emitOp(comptime self: *Builder, comptime op: Op) void {
        self.emitByte(@backingInt(op));
    }

    fn emitU16(comptime self: *Builder, comptime value: u16) void {
        self.code = self.code ++ &[2]u8{ @truncate(value), @truncate(value >> 8) };
    }

    fn emitSlice(comptime self: *Builder, comptime bytes: []const u8) void {
        self.code = self.code ++ bytes;
    }

    fn emitName(comptime self: *Builder, comptime name: []const u8) void {
        self.emitByte(@intCast(name.len));
        self.emitSlice(name);
    }

    fn addAux(comptime self: *Builder, comptime kind: AuxKind, comptime Key: type, comptime ptr: *const anyopaque) u16 {
        if (kind != .static_bytes) {
            for (self.aux_kinds, self.aux_types, 0..) |existing_kind, existing_type, i| {
                if (existing_kind == kind and existing_type == Key) return @intCast(i);
            }
        }
        const idx = self.aux.len;
        if (idx > std.math.maxInt(u16)) @compileError("json_encode: aux table overflow");
        self.aux = self.aux ++ &[1]*const anyopaque{ptr};
        self.aux_kinds = self.aux_kinds ++ &[1]AuxKind{kind};
        self.aux_types = self.aux_types ++ &[1]type{Key};
        return @intCast(idx);
    }

    fn emitCustom(comptime self: *Builder, comptime kind: AuxKind, comptime Key: type, comptime func: CustomFn) void {
        const idx = self.addAux(kind, Key, @ptrCast(func));
        self.emitOp(.custom);
        self.emitU16(idx);
    }

    fn emitStaticBytes(comptime self: *Builder, comptime encoded: []const u8) void {
        if (encoded.len <= std.math.maxInt(u16)) {
            self.emitOp(.static_str);
            self.emitU16(@intCast(encoded.len));
            self.emitSlice(encoded);
        } else {
            self.emitCustom(.static_bytes, void, StaticBytesHelper(encoded).write);
        }
    }

    fn emitChildWithLen(comptime self: *Builder, comptime Child: type, comptime visited: []const type) void {
        const start = self.code.len;
        self.emitU16(0);
        self.emitType(Child, visited);
        const child_len = self.code.len - (start + 2);
        if (child_len > std.math.maxInt(u16)) {
            const ref_idx = self.addAux(.ref, Child, @ptrCast(describe(Child)));
            self.code = self.code[0..start] ++ &[5]u8{
                3,
                0,
                @backingInt(Op.ref),
                @truncate(ref_idx),
                @truncate(ref_idx >> 8),
            };
        } else {
            self.code = self.code[0..start] ++
                &[2]u8{ @truncate(child_len), @truncate(child_len >> 8) } ++
                self.code[start + 2 ..];
        }
    }

    fn emitType(comptime self: *Builder, comptime T: type, comptime visited: []const type) void {
        if (isVisited(visited, T)) {
            const idx = self.addAux(.ref, T, @ptrCast(describe(T)));
            self.emitOp(.ref);
            self.emitU16(idx);
            return;
        }
        switch (@typeInfo(T)) {
            .null => self.emitOp(.null_val),
            .bool => self.emitOp(.bool_val),
            .int => {
                if (scalarIntOp(T)) |op| {
                    self.emitOp(op);
                } else {
                    self.emitCustom(.custom, T, IntHelper(T).write);
                }
            },
            .float => self.emitCustom(.custom, T, FloatHelper(T).write),
            .error_set => self.emitCustom(.custom, T, ErrorHelper(T).write),
            .optional => |info| {
                if (scalarOptOp(info.child)) |op| {
                    self.emitOp(op);
                    return;
                }
                const idx = self.addAux(.opt, T, @ptrCast(&OptHelper(T).unwrap));
                self.emitOp(.opt_fn);
                self.emitU16(idx);
                self.emitChildWithLen(info.child, visited);
            },
            .@"enum" => |info| {
                if (std.meta.hasFn(T, "jsonStringify")) {
                    self.emitCustom(.custom, T, MethodHelper(T).write);
                    return;
                }
                if (isSequentialEnum(T)) {
                    const kind = enumTagKind(info.tag_type);
                    self.emitOp(.enum_seq);
                    self.emitByte(@backingInt(kind));
                    if (kind == .fn_tag) {
                        const idx = self.addAux(.enum_tag, info.tag_type, @ptrCast(&TagHelper(info.tag_type).read));
                        self.emitU16(idx);
                    }
                    self.emitU16(@intCast(info.field_names.len));
                    for (info.field_names) |name| {
                        self.emitName(name);
                    }
                    return;
                }
                self.emitCustom(.custom, T, EnumHelper(T).write);
            },
            .@"union" => |info| {
                if (std.meta.hasFn(T, "jsonStringify")) {
                    self.emitCustom(.custom, T, MethodHelper(T).write);
                    return;
                }
                if (info.tag_type == null) {
                    @compileError("Unable to stringify untagged union '" ++ @typeName(T) ++ "'");
                }
                if (!fitsUnionLayout(T)) {
                    self.emitCustom(.std_fallback, T, StdHelper(T).write);
                    return;
                }
                const idx = self.addAux(.tagged_union, T, @ptrCast(&UnionHelper(T).active));
                self.emitOp(.union_tagged);
                self.emitU16(idx);
                self.emitU16(@intCast(info.field_names.len));
                const next_visited = visited ++ &[1]type{T};
                for (info.field_names, info.field_types) |name, FieldType| {
                    self.emitName(name);
                    if (FieldType == void) {
                        self.emitU16(0);
                    } else {
                        self.emitChildWithLen(FieldType, next_visited);
                    }
                }
            },
            .@"struct" => |info| {
                if (std.meta.hasFn(T, "jsonStringify")) {
                    self.emitCustom(.custom, T, MethodHelper(T).write);
                    return;
                }
                if (info.is_tuple or info.layout == .@"packed" or !fitsObjectLayout(T)) {
                    self.emitCustom(.std_fallback, T, StdHelper(T).write);
                    return;
                }
                var emitted_count: usize = 0;
                for (info.field_types) |FieldType| {
                    if (FieldType != void) emitted_count += 1;
                }
                self.emitOp(.object);
                self.emitU16(@intCast(emitted_count));
                const next_visited = visited ++ &[1]type{T};
                for (info.field_names, info.field_types, info.field_attrs) |name, FieldType, attrs| {
                    if (FieldType == void) continue;
                    if (attrs.@"comptime") {
                        self.emitU16(0);
                        self.emitName(name);
                        self.emitStaticBytes(comptimeEncodeValue(attrs.defaultValue(FieldType).?));
                        continue;
                    }
                    self.emitU16(@intCast(@offsetOf(T, name)));
                    self.emitName(name);
                    self.emitType(FieldType, next_visited);
                }
            },
            .pointer => |info| switch (info.size) {
                .one => {
                    self.emitOp(.ptr_one);
                    self.emitType(info.child, visited);
                },
                .slice => {
                    if (info.sentinel_ptr != null or @sizeOf(info.child) > std.math.maxInt(u16)) {
                        self.emitCustom(.std_fallback, T, StdHelper(T).write);
                        return;
                    }
                    if (info.child == u8) {
                        self.emitOp(.bytes_slice);
                        return;
                    }
                    self.emitOp(.slice);
                    self.emitU16(@intCast(@sizeOf(info.child)));
                    self.emitChildWithLen(info.child, visited);
                },
                .many => {
                    if (info.sentinel() == null) {
                        @compileError("unable to stringify type '" ++ @typeName(T) ++ "' without sentinel");
                    }
                    self.emitCustom(.std_fallback, T, StdHelper(T).write);
                },
                else => @compileError("Unable to stringify type '" ++ @typeName(T) ++ "'"),
            },
            .array => |info| {
                if (info.len > std.math.maxInt(u16) or @sizeOf(info.child) > std.math.maxInt(u16)) {
                    self.emitCustom(.std_fallback, T, StdHelper(T).write);
                    return;
                }
                if (info.child == u8) {
                    self.emitOp(.bytes_array);
                    self.emitU16(@intCast(info.len));
                    return;
                }
                self.emitOp(.array);
                self.emitU16(@intCast(info.len));
                self.emitU16(@intCast(@sizeOf(info.child)));
                self.emitChildWithLen(info.child, visited);
            },
            .vector => self.emitCustom(.std_fallback, T, StdHelper(T).write),
            else => @compileError("Unable to stringify type '" ++ @typeName(T) ++ "'"),
        }
    }
};

fn fitsObjectLayout(comptime T: type) bool {
    const info = @typeInfo(T).@"struct";
    var count: usize = 0;
    for (info.field_names, info.field_types, info.field_attrs) |name, FieldType, attrs| {
        if (FieldType == void) continue;
        count += 1;
        if (name.len > std.math.maxInt(u8)) return false;
        if (!attrs.@"comptime" and @offsetOf(T, name) > std.math.maxInt(u16)) return false;
    }
    return count <= std.math.maxInt(u16);
}

fn fitsUnionLayout(comptime T: type) bool {
    const info = @typeInfo(T).@"union";
    if (info.field_names.len > std.math.maxInt(u16)) return false;
    for (info.field_names) |name| {
        if (name.len > std.math.maxInt(u8)) return false;
    }
    return true;
}

fn StaticBytesHelper(comptime encoded: []const u8) type {
    return struct {
        fn write(writer: *Writer, _: *const anyopaque) Error!void {
            return writer.writeAll(encoded);
        }
    };
}

fn MethodHelper(comptime T: type) type {
    return struct {
        fn write(writer: *Writer, ptr: *const anyopaque) Error!void {
            const val = @as(*align(1) const T, @ptrCast(ptr)).*;
            var jw: json.Stringify = .{ .writer = writer };
            return val.jsonStringify(&jw);
        }
    };
}

fn StdHelper(comptime T: type) type {
    return struct {
        fn write(writer: *Writer, ptr: *const anyopaque) Error!void {
            const val = @as(*align(1) const T, @ptrCast(ptr)).*;
            return json.Stringify.value(val, .{}, writer);
        }
    };
}

fn IntHelper(comptime T: type) type {
    return struct {
        fn write(writer: *Writer, ptr: *const anyopaque) Error!void {
            const val = @as(*align(1) const T, @ptrCast(ptr)).*;
            const info = @typeInfo(T).int;
            if (info.bits <= 64) {
                if (info.signedness == .unsigned) return writeUint(writer, @as(u64, val));
                return writeInt(writer, @as(i64, val));
            }
            return writer.print("{}", .{val});
        }
    };
}

fn FloatHelper(comptime T: type) type {
    return struct {
        fn write(writer: *Writer, ptr: *const anyopaque) Error!void {
            const val = @as(*align(1) const T, @ptrCast(ptr)).*;
            if (@as(f64, @floatCast(val)) == val) {
                return writer.print("{}", .{@as(f64, @floatCast(val))});
            }
            return writer.print("\"{}\"", .{val});
        }
    };
}

fn ErrorHelper(comptime T: type) type {
    return struct {
        fn write(writer: *Writer, ptr: *const anyopaque) Error!void {
            const val = @as(*align(1) const T, @ptrCast(ptr)).*;
            return writeJsonString(writer, @errorName(val));
        }
    };
}

fn EnumHelper(comptime T: type) type {
    return struct {
        fn write(writer: *Writer, ptr: *const anyopaque) Error!void {
            const val = @as(*align(1) const T, @ptrCast(ptr)).*;
            const info = @typeInfo(T).@"enum";
            if (info.mode == .nonexhaustive) {
                inline for (info.field_names) |field_name| {
                    if (val == @field(T, field_name)) {
                        return writeJsonString(writer, field_name);
                    }
                }
                const tag = @backingInt(val);
                const tag_info = @typeInfo(info.tag_type).int;
                if (tag_info.bits <= 64) {
                    if (tag_info.signedness == .unsigned) return writeUint(writer, @as(u64, tag));
                    return writeInt(writer, @as(i64, tag));
                }
                return writer.print("{}", .{tag});
            }
            return writeJsonString(writer, @tagName(val));
        }
    };
}

fn OptHelper(comptime T: type) type {
    return struct {
        fn unwrap(ptr: *const anyopaque) ?*const anyopaque {
            const val: *align(1) const T = @ptrCast(ptr);
            const Child = @typeInfo(T).optional.child;
            if (val.*) |*payload| {
                return if (@sizeOf(Child) == 0) empty_ptr else @ptrCast(payload);
            }
            return null;
        }
    };
}

fn TagHelper(comptime Tag: type) type {
    return struct {
        fn read(ptr: *const anyopaque) u64 {
            const val = @as(*align(1) const Tag, @ptrCast(ptr)).*;
            return @intCast(val);
        }
    };
}

fn UnionHelper(comptime T: type) type {
    return struct {
        fn active(ptr: *const anyopaque) ActiveVariant {
            const val: *align(1) const T = @ptrCast(ptr);
            const info = @typeInfo(T).@"union";
            switch (val.*) {
                inline else => |*payload, tag| {
                    const idx = comptime blk: {
                        const TagType = info.tag_type.?;
                        for (info.field_names, 0..) |name, i| {
                            if (tag == @field(TagType, name)) break :blk i;
                        }
                        unreachable;
                    };
                    return .{
                        .index = idx,
                        .payload = if (@TypeOf(payload.*) == void or @sizeOf(@TypeOf(payload.*)) == 0)
                            empty_ptr
                        else
                            @ptrCast(payload),
                    };
                },
            }
        }
    };
}

noinline fn writeJsonString(writer: *Writer, bytes: []const u8) Error!void {
    return json.Stringify.encodeJsonString(bytes, .{}, writer);
}

noinline fn writeUint(writer: *Writer, value: u64) Error!void {
    return writer.printInt(value, 10, .lower, .{});
}

noinline fn writeInt(writer: *Writer, value: i64) Error!void {
    return writer.printInt(value, 10, .lower, .{});
}

noinline fn writeBytes(writer: *Writer, bytes: []const u8) Error!void {
    if (std.unicode.utf8ValidateSlice(bytes)) {
        return writeJsonString(writer, bytes);
    }
    try writer.writeByte('[');
    for (bytes, 0..) |byte, i| {
        if (i > 0) try writer.writeByte(',');
        try writeUint(writer, byte);
    }
    try writer.writeByte(']');
}

fn readByte(code: []const u8, pc: *usize) u8 {
    const value = code[pc.*];
    pc.* += 1;
    return value;
}

fn readU16(code: []const u8, pc: *usize) usize {
    const p = pc.*;
    pc.* = p + 2;
    return @as(usize, code[p]) | (@as(usize, code[p + 1]) << 8);
}

fn readName(code: []const u8, pc: *usize) []const u8 {
    const len: usize = readByte(code, pc);
    const name = code[pc.*..][0..len];
    pc.* += len;
    return name;
}

noinline fn writeDesc(writer: *Writer, desc: *const Desc, ptr: *const anyopaque) Error!void {
    var pc: usize = 0;
    try execute(writer, desc, &pc, ptr);
    std.debug.assert(pc == desc.code.len);
}

fn execute(writer: *Writer, desc: *const Desc, pc: *usize, ptr: *const anyopaque) Error!void {
    const code = desc.code;
    const op: Op = @fromBackingInt(readByte(code, pc));
    switch (op) {
        .null_val => try writer.writeAll("null"),
        .zero => try writer.writeByte('0'),
        .bool_val => try writer.writeAll(if (@as(*align(1) const bool, @ptrCast(ptr)).*) "true" else "false"),
        .u8 => try writeUint(writer, @as(*align(1) const u8, @ptrCast(ptr)).*),
        .u16 => try writeUint(writer, @as(*align(1) const u16, @ptrCast(ptr)).*),
        .u32 => try writeUint(writer, @as(*align(1) const u32, @ptrCast(ptr)).*),
        .u64 => try writeUint(writer, @as(*align(1) const u64, @ptrCast(ptr)).*),
        .i8 => try writeInt(writer, @as(*align(1) const i8, @ptrCast(ptr)).*),
        .i16 => try writeInt(writer, @as(*align(1) const i16, @ptrCast(ptr)).*),
        .i32 => try writeInt(writer, @as(*align(1) const i32, @ptrCast(ptr)).*),
        .i64 => try writeInt(writer, @as(*align(1) const i64, @ptrCast(ptr)).*),
        .bytes_slice => try writeBytes(writer, @as(*align(1) const []const u8, @ptrCast(ptr)).*),
        .bytes_array => {
            const len = readU16(code, pc);
            const base: [*]const u8 = @ptrCast(ptr);
            try writeBytes(writer, base[0..len]);
        },
        .static_str => {
            const len = readU16(code, pc);
            const bytes = code[pc.*..][0..len];
            pc.* += len;
            try writer.writeAll(bytes);
        },
        .opt_bool => if (@as(*align(1) const ?bool, @ptrCast(ptr)).*) |v|
            try writer.writeAll(if (v) "true" else "false")
        else
            try writer.writeAll("null"),
        .opt_u8 => if (@as(*align(1) const ?u8, @ptrCast(ptr)).*) |v| try writeUint(writer, v) else try writer.writeAll("null"),
        .opt_u16 => if (@as(*align(1) const ?u16, @ptrCast(ptr)).*) |v| try writeUint(writer, v) else try writer.writeAll("null"),
        .opt_u32 => if (@as(*align(1) const ?u32, @ptrCast(ptr)).*) |v| try writeUint(writer, v) else try writer.writeAll("null"),
        .opt_u64 => if (@as(*align(1) const ?u64, @ptrCast(ptr)).*) |v| try writeUint(writer, v) else try writer.writeAll("null"),
        .opt_i8 => if (@as(*align(1) const ?i8, @ptrCast(ptr)).*) |v| try writeInt(writer, v) else try writer.writeAll("null"),
        .opt_i16 => if (@as(*align(1) const ?i16, @ptrCast(ptr)).*) |v| try writeInt(writer, v) else try writer.writeAll("null"),
        .opt_i32 => if (@as(*align(1) const ?i32, @ptrCast(ptr)).*) |v| try writeInt(writer, v) else try writer.writeAll("null"),
        .opt_i64 => if (@as(*align(1) const ?i64, @ptrCast(ptr)).*) |v| try writeInt(writer, v) else try writer.writeAll("null"),
        .opt_bytes_slice => if (@as(*align(1) const ?[]const u8, @ptrCast(ptr)).*) |v| try writeBytes(writer, v) else try writer.writeAll("null"),
        .opt_fn => {
            const idx = readU16(code, pc);
            const child_len = readU16(code, pc);
            const child_end = pc.* + child_len;
            const unwrap: UnwrapFn = @ptrCast(@alignCast(desc.aux[idx]));
            if (unwrap(ptr)) |payload| {
                var child_pc = pc.*;
                try execute(writer, desc, &child_pc, payload);
            } else {
                try writer.writeAll("null");
            }
            pc.* = child_end;
        },
        .ptr_one => {
            const target = @as(*align(1) const *const anyopaque, @ptrCast(ptr)).*;
            try execute(writer, desc, pc, target);
        },
        .slice => {
            const elem_size = readU16(code, pc);
            const child_len = readU16(code, pc);
            const elem_start = pc.*;
            const raw = @as(*align(1) const []const u8, @ptrCast(ptr)).*;
            try writer.writeByte('[');
            for (0..raw.len) |i| {
                if (i > 0) try writer.writeByte(',');
                var elem_pc = elem_start;
                try execute(writer, desc, &elem_pc, @ptrCast(raw.ptr + i * elem_size));
            }
            try writer.writeByte(']');
            pc.* = elem_start + child_len;
        },
        .array => {
            const count = readU16(code, pc);
            const elem_size = readU16(code, pc);
            const child_len = readU16(code, pc);
            const elem_start = pc.*;
            const base: [*]const u8 = @ptrCast(ptr);
            try writer.writeByte('[');
            for (0..count) |i| {
                if (i > 0) try writer.writeByte(',');
                var elem_pc = elem_start;
                try execute(writer, desc, &elem_pc, @ptrCast(base + i * elem_size));
            }
            try writer.writeByte(']');
            pc.* = elem_start + child_len;
        },
        .object => {
            const field_count = readU16(code, pc);
            const base: [*]const u8 = @ptrCast(ptr);
            try writer.writeByte('{');
            for (0..field_count) |i| {
                const offset = readU16(code, pc);
                const name = readName(code, pc);
                if (i > 0) try writer.writeByte(',');
                try writeJsonString(writer, name);
                try writer.writeByte(':');
                try execute(writer, desc, pc, @ptrCast(base + offset));
            }
            try writer.writeByte('}');
        },
        .enum_seq => {
            const kind: EnumTagKind = @fromBackingInt(readByte(code, pc));
            const tag_index: usize = switch (kind) {
                .zero => 0,
                .u8 => @as(*align(1) const u8, @ptrCast(ptr)).*,
                .u16 => @as(*align(1) const u16, @ptrCast(ptr)).*,
                .u32 => @as(*align(1) const u32, @ptrCast(ptr)).*,
                .u64 => @intCast(@as(*align(1) const u64, @ptrCast(ptr)).*),
                .i8 => @intCast(@as(*align(1) const i8, @ptrCast(ptr)).*),
                .i16 => @intCast(@as(*align(1) const i16, @ptrCast(ptr)).*),
                .i32 => @intCast(@as(*align(1) const i32, @ptrCast(ptr)).*),
                .i64 => @intCast(@as(*align(1) const i64, @ptrCast(ptr)).*),
                .fn_tag => blk: {
                    const idx = readU16(code, pc);
                    const read_fn: TagFn = @ptrCast(@alignCast(desc.aux[idx]));
                    break :blk @intCast(read_fn(ptr));
                },
            };
            const count = readU16(code, pc);
            std.debug.assert(tag_index < count);
            for (0..count) |i| {
                const name = readName(code, pc);
                if (i == tag_index) {
                    try writeJsonString(writer, name);
                }
            }
        },
        .union_tagged => {
            const idx = readU16(code, pc);
            const variant_count = readU16(code, pc);
            const active_fn: UnionFn = @ptrCast(@alignCast(desc.aux[idx]));
            const chosen = active_fn(ptr);
            std.debug.assert(chosen.index < variant_count);
            for (0..variant_count) |i| {
                const name = readName(code, pc);
                const child_len = readU16(code, pc);
                const child_start = pc.*;
                if (i == chosen.index) {
                    try writer.writeByte('{');
                    try writeJsonString(writer, name);
                    try writer.writeByte(':');
                    if (child_len == 0) {
                        try writer.writeAll("{}");
                    } else {
                        var child_pc = child_start;
                        try execute(writer, desc, &child_pc, chosen.payload);
                    }
                    try writer.writeByte('}');
                }
                pc.* = child_start + child_len;
            }
        },
        .custom => {
            const idx = readU16(code, pc);
            const func: CustomFn = @ptrCast(@alignCast(desc.aux[idx]));
            try func(writer, ptr);
        },
        .ref => {
            const idx = readU16(code, pc);
            const target: *const Desc = @ptrCast(@alignCast(desc.aux[idx]));
            try writeDesc(writer, target, ptr);
        },
    }
}

const testing = std.testing;

fn expectSameJson(value: anytype) !void {
    var expected: Writer.Allocating = .init(testing.allocator);
    defer expected.deinit();
    try json.Stringify.value(value, .{}, &expected.writer);

    var actual: Writer.Allocating = .init(testing.allocator);
    defer actual.deinit();
    try write(&actual.writer, value);

    try testing.expectEqualStrings(expected.written(), actual.written());
}

test "scalars, strings, and byte slices match std.json.Stringify.value" {
    try expectSameJson(null);
    try expectSameJson(true);
    try expectSameJson(false);
    try expectSameJson(0);
    try expectSameJson(-42);
    try expectSameJson(1234567890123456789);
    try expectSameJson(@as(u0, 0));
    try expectSameJson(@as(u5, 19));
    try expectSameJson(@as(i12, -1000));
    try expectSameJson(@as(u8, 255));
    try expectSameJson(@as(u16, 65535));
    try expectSameJson(@as(u32, std.math.maxInt(u32)));
    try expectSameJson(@as(u64, std.math.maxInt(u64)));
    try expectSameJson(@as(usize, 999));
    try expectSameJson(@as(i8, std.math.minInt(i8)));
    try expectSameJson(@as(i16, std.math.minInt(i16)));
    try expectSameJson(@as(i32, std.math.minInt(i32)));
    try expectSameJson(@as(i64, std.math.minInt(i64)));
    try expectSameJson(@as(isize, -77));
    try expectSameJson(@as(u128, std.math.maxInt(u128)));
    try expectSameJson(@as(i128, std.math.minInt(i128)));

    try expectSameJson(@as(f32, 1.5));
    try expectSameJson(@as(f64, 0.0));
    try expectSameJson(@as(f64, -3.25));
    try expectSameJson(std.math.nan(f64));
    try expectSameJson(std.math.inf(f64));
    try expectSameJson(-std.math.inf(f64));
    try expectSameJson(3.5);

    try expectSameJson(@as([]const u8, ""));
    try expectSameJson(@as([]const u8, "plain ascii"));
    try expectSameJson(@as([]const u8, "quote:\" slash:\\ nl:\n cr:\r tab:\t bs:\x08 ff:\x0c ctl:\x00\x1f utf8:é\xe4\xb8\xad\xf0\x90\x8d\x88"));
    try expectSameJson(@as([]const u8, &.{ 0xff, 0xfe, 0x00, 'a' }));

    var mutable_utf8 = "hello".*;
    try expectSameJson(@as([]u8, &mutable_utf8));
    var mutable_raw = [_]u8{ 0xc3, 0x28 };
    try expectSameJson(@as([]u8, &mutable_raw));

    const valid_arr: [4]u8 = "abcd".*;
    const raw_hash: [4]u8 = .{ 0x80, 0x01, 0xff, 0x10 };
    try expectSameJson(valid_arr);
    try expectSameJson(raw_hash);
    try expectSameJson(&valid_arr);
    try expectSameJson(&raw_hash);

    const zstr: [:0]const u8 = "nul-term";
    try expectSameJson(zstr);
    const zraw: [:0]const u8 = "a\x00b";
    try expectSameJson(zraw);
    const many: [*:0]const u8 = "cstr";
    try expectSameJson(many);

    try expectSameJson(.some_literal);
    const Err = error{ Alpha, Beta };
    try expectSameJson(@as(Err, error.Alpha));
}

test "optionals, slices, arrays, enums, unions, and nested structs match std.json" {
    const SeqEnum = enum { alpha, beta, gamma };
    const SingleEnum = enum { only };
    const ByteEnum = enum(u8) { zero, one, two };
    const SignedEnum = enum(i16) { a = 0, b = 1 };
    const GapEnum = enum(u8) { red = 0, green = 2, blue = 9 };
    const OpenEnum = enum(i32) {
        known = 1,
        _,
    };
    const Leaf = struct {
        count: u64 = 0,
        delta: ?i32 = null,
        flag: bool = false,
        opt_flag: ?bool = null,
        tag: SeqEnum = .alpha,
        single: SingleEnum = .only,
        byte_tag: ByteEnum = .one,
        signed_tag: SignedEnum = .b,
        gap_tag: GapEnum = .blue,
        open_tag: OpenEnum = .known,
        note: ?[]const u8 = null,
        ignored: void = {},
    };
    const InnerUnion = union(enum) {
        empty,
        code: i32,
        leaf: Leaf,
    };
    const OuterUnion = union(enum) {
        returned: InnerUnion,
        failed: SeqEnum,
    };
    const CustomWire = struct {
        keep: []const u8,
        skip: []const u8 = "hidden",
        maybe: ?u32 = null,

        pub fn jsonStringify(self: @This(), jw: *json.Stringify) !void {
            try jw.beginObject();
            try jw.objectField("keep");
            try jw.write(self.keep);
            if (self.maybe) |m| {
                try jw.objectField("maybe");
                try jw.write(m);
            }
            try jw.endObject();
        }
    };
    const Packed = packed struct {
        read: bool = false,
        write: bool = true,
    };
    const Record = struct {
        @"error": ?[]const u8 = null,
        @"weird\"key": u8 = 7,
        digest_utf8: ?[4]u8 = null,
        digest_raw: ?[4]u8 = null,
        opt_u8: ?u8 = null,
        opt_u16: ?u16 = 500,
        opt_u32: ?u32 = null,
        opt_u64: ?u64 = 123456789012,
        opt_i8: ?i8 = -9,
        opt_i16: ?i16 = null,
        opt_i64: ?i64 = -99,
        opt_f64: ?f64 = 2.5,
        opt_enum: ?SeqEnum = .gamma,
        opt_leaf: ?Leaf = null,
        boxed: ?*const Leaf = null,
        numbers: []const u16 = &.{},
        fixed: [3]i32 = .{ -1, 0, 2 },
        strings: []const []const u8 = &.{},
        leaves: []const Leaf = &.{},
        choice: ?OuterUnion = null,
        custom: ?CustomWire = null,
        flags: Packed = .{},
        pair: struct { []const u8, usize } = .{ "ok", 2 },
        vec: @Vector(2, u32) = .{ 3, 4 },
        empty_obj: struct {} = .{},
    };

    const leaf_val = Leaf{
        .count = 42,
        .delta = -7,
        .flag = true,
        .opt_flag = false,
        .open_tag = @fromBackingInt(99),
        .note = "hi",
    };
    const leaves = [_]Leaf{ .{}, leaf_val };

    try expectSameJson(Record{});
    try expectSameJson(Record{
        .@"error" = "boom",
        .digest_utf8 = "wxyz".*,
        .digest_raw = .{ 0xff, 0x00, 0xfe, 0x01 },
        .opt_u8 = 3,
        .opt_u32 = 1000,
        .opt_i16 = -300,
        .opt_f64 = null,
        .opt_enum = null,
        .opt_leaf = leaf_val,
        .boxed = &leaf_val,
        .numbers = &.{ 1, 2, 3 },
        .strings = &.{ "a", "b\nc" },
        .leaves = &leaves,
        .choice = .{ .returned = .empty },
        .custom = .{ .keep = "shown", .skip = "never", .maybe = 11 },
        .flags = .{ .read = true, .write = false },
    });
    try expectSameJson(OuterUnion{ .returned = .{ .code = -5 } });
    try expectSameJson(OuterUnion{ .returned = .{ .leaf = leaf_val } });
    try expectSameJson(OuterUnion{ .failed = .beta });
    try expectSameJson(CustomWire{ .keep = "only" });

    // Anonymous structs with comptime and mixed runtime fields.
    var dyn: u32 = 17;
    _ = &dyn;
    try expectSameJson(.{});
    try expectSameJson(.{ .a = 1, .b = "hello", .c = true, .d = null, .e = .ok });
    try expectSameJson(.{ .a = 1, .b = dyn, .c = "mix" });

    // Slice of zero-sized structs.
    const empty_slice: []const struct {} = &.{ .{}, .{} };
    try expectSameJson(empty_slice);
}

test "recursive struct and std.json.Value match std.json" {
    const Node = struct {
        value: i32,
        next: ?*const @This() = null,
    };
    const tail: Node = .{ .value = 2 };
    const head: Node = .{ .value = 1, .next = &tail };
    try expectSameJson(head);

    const parsed = try json.parseFromSlice(json.Value, testing.allocator, "{\"a\":[1,true,null,\"x\"]}", .{});
    defer parsed.deinit();
    try expectSameJson(parsed.value);
}

test "plain structs have no auxiliary pointers in their descriptor" {
    const Plain = struct {
        id: u64,
        name: []const u8,
        active: bool,
        count: ?u32 = null,
        kind: enum(u8) { a, b },
    };
    const desc = comptime describe(Plain);
    try testing.expectEqual(@as(usize, @intFromPtr(&empty_aux)), @as(usize, @intFromPtr(desc.aux)));
}
