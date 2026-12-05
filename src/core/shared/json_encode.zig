//! Table-driven drop-in replacements for `std.json.Stringify.value` and
//! `std.json.Stringify.valueAlloc`.
//!
//! `std.json.Stringify.write` generates a full serializer for every struct,
//! slice, optional, and tagged union type. Here each type is described once at
//! compile time as compact read-only metadata, and one shared runtime walker
//! drives `std.json.Stringify`'s primitive methods (`beginObject`,
//! `objectField`, `endObject`, `beginArray`, `endArray`, and scalar `write`),
//! producing byte-for-byte identical output across all `Stringify.Options`.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const Writer = std.Io.Writer;
const Stringify = std.json.Stringify;
const Options = Stringify.Options;

/// Same contract and byte-for-byte output as `std.json.Stringify.value`.
pub fn value(v: anytype, options: Options, writer: *Writer) Writer.Error!void {
    var jw: Stringify = .{ .writer = writer, .options = options };
    try write(&jw, v);
}

/// Same contract and byte-for-byte output as `std.json.Stringify.valueAlloc`.
pub fn valueAlloc(allocator: Allocator, v: anytype, options: Options) Allocator.Error![]u8 {
    var out: Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    value(v, options, &out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Same contract and byte-for-byte output as `jw.write(v)`.
pub fn write(jw: *Stringify, v: anytype) Writer.Error!void {
    const T = @TypeOf(v);
    if (T == comptime_int or T == comptime_float or @typeInfo(T) == .enum_literal) return jw.write(v);
    const local: T = v;
    try writeDesc(jw, describe(T), @ptrCast(&local));
}

const WriteCustom = *const fn (jw: *Stringify, ptr: *const anyopaque) Writer.Error!void;

const IntKind = packed struct(u16) {
    bits: u8,
    signed: bool,
    size_bytes: u7,
};

const FloatKind = enum(u8) { f16, f32, f64 };

const OptionalDesc = struct {
    child: *const Desc,
    /// Returns a pointer to the inner payload, or null when the optional is null.
    unwrap: *const fn (ptr: *const anyopaque) ?*const anyopaque,
};

const FieldLayout = packed struct(u64) {
    offset: u20,
    size: u20,
    name_offset: u12,
    name_len: u8,
    is_optional: bool,
    _pad: u3 = 0,
};

const Field = struct {
    desc: *const Desc,
    layout: FieldLayout,

    fn name(field: *const Field, names: [*]const u8) []const u8 {
        return names[field.layout.name_offset..][0..field.layout.name_len];
    }
};

const ObjectDesc = struct {
    fields: []const Field,
    names: [*]const u8,
};

const SliceDesc = struct {
    child: *const Desc,
    elem_size: u32,
    is_bytes: bool,
};

const ArrayDesc = struct {
    child: *const Desc,
    elem_size: u32,
    len: u32,
    is_bytes: bool,
};

const PointerDesc = struct {
    child: *const Desc,
};

const Variant = struct {
    name: []const u8,
    /// Null for `void` payloads, which serialize as `{}`.
    desc: ?*const Desc,
};

const TaggedDesc = struct {
    variants: []const Variant,
    /// Returns the active variant index and a pointer to its payload.
    inspect: *const fn (ptr: *const anyopaque) ActiveVariant,
};

const ActiveVariant = struct {
    index: usize,
    payload: *const anyopaque,
};

const EnumDesc = struct {
    /// Returns `@tagName(value)` for the runtime enum value.
    tag_name: *const fn (ptr: *const anyopaque) []const u8,
};

const Desc = union(enum) {
    null_val,
    void_val,
    bool_val,
    int_val: IntKind,
    float_val: FloatKind,
    enum_val: EnumDesc,
    optional: OptionalDesc,
    object: ObjectDesc,
    slice: SliceDesc,
    array: ArrayDesc,
    pointer: PointerDesc,
    tagged: TaggedDesc,
    custom: WriteCustom,
};

fn describe(comptime T: type) *const Desc {
    return &Described(T).desc;
}

fn Described(comptime T: type) type {
    return struct {
        const desc: Desc = build(T);
    };
}

fn fitsObject(comptime T: type) bool {
    const info = @typeInfo(T).@"struct";
    if (info.is_tuple or info.layout == .@"packed") return false;
    var names_len: usize = 0;
    for (info.field_names, info.field_types, info.field_attrs) |name, FieldType, attrs| {
        if (attrs.@"comptime") return false;
        if (FieldType == void) continue;
        if (@alignOf(FieldType) > 1 and (@offsetOf(T, name) % @alignOf(FieldType) != 0 or @alignOf(T) < @alignOf(FieldType))) {
            return false;
        }
        if (@offsetOf(T, name) >= 1 << 20 or @sizeOf(FieldType) >= 1 << 20) return false;
        if (name.len >= 1 << 8 or names_len >= 1 << 12) return false;
        names_len += name.len;
    }
    return true;
}

fn build(comptime T: type) Desc {
    if (T == std.json.Value) return .{ .custom = Helpers(T).writeStd };
    switch (@typeInfo(T)) {
        .null => return .null_val,
        .void => return .void_val,
        .bool => return .bool_val,
        .int => |info| {
            if (info.bits <= 64 and (@sizeOf(T) == 1 or @sizeOf(T) == 2 or @sizeOf(T) == 4 or @sizeOf(T) == 8)) {
                return .{ .int_val = .{
                    .bits = @intCast(info.bits),
                    .signed = info.signedness == .signed,
                    .size_bytes = @intCast(@sizeOf(T)),
                } };
            }
            return .{ .custom = Helpers(T).writeStd };
        },
        .float => |info| switch (info.bits) {
            16 => return .{ .float_val = .f16 },
            32 => return .{ .float_val = .f32 },
            64 => return .{ .float_val = .f64 },
            else => return .{ .custom = Helpers(T).writeStd },
        },
        .@"enum" => |info| {
            if (info.mode != .exhaustive or std.meta.hasFn(T, "jsonStringify")) return .{ .custom = Helpers(T).writeStd };
            return .{ .enum_val = .{ .tag_name = Helpers(T).enumTagName } };
        },
        .optional => |info| return .{ .optional = .{
            .child = describe(info.child),
            .unwrap = Helpers(T).unwrapOptional,
        } },
        .@"struct" => |info| {
            if (std.meta.hasFn(T, "jsonStringify")) return .{ .custom = Helpers(T).writeStd };
            if (!fitsObject(T)) return .{ .custom = Helpers(T).writeStd };
            const object = comptime object: {
                var count: usize = 0;
                for (info.field_types) |FieldType| {
                    if (FieldType != void) count += 1;
                }
                var list: [count]Field = undefined;
                var names: []const u8 = "";
                var out_i: usize = 0;
                for (info.field_names, info.field_types) |name, FieldType| {
                    if (FieldType == void) continue;
                    list[out_i] = .{
                        .desc = describe(FieldType),
                        .layout = .{
                            .offset = @offsetOf(T, name),
                            .size = @sizeOf(FieldType),
                            .name_offset = names.len,
                            .name_len = name.len,
                            .is_optional = @typeInfo(FieldType) == .optional,
                        },
                    };
                    names = names ++ name;
                    out_i += 1;
                }
                const final_fields = list;
                const final_names = names[0..names.len].*;
                break :object ObjectDesc{ .fields = &final_fields, .names = &final_names };
            };
            return .{ .object = object };
        },
        .@"union" => |info| {
            if (std.meta.hasFn(T, "jsonStringify")) return .{ .custom = Helpers(T).writeStd };
            if (info.tag_type == null) return .{ .custom = Helpers(T).writeStd };
            const variants = comptime variants: {
                var list: [info.field_names.len]Variant = undefined;
                for (info.field_names, info.field_types, 0..) |name, FieldType, i| {
                    list[i] = .{ .name = name, .desc = if (FieldType == void) null else describe(FieldType) };
                }
                const final = list;
                break :variants &final;
            };
            return .{ .tagged = .{ .variants = variants, .inspect = Helpers(T).inspectUnion } };
        },
        .array => |info| {
            if (info.len > std.math.maxInt(u32) or @sizeOf(info.child) > std.math.maxInt(u32)) {
                return .{ .custom = Helpers(T).writeStd };
            }
            return .{ .array = .{
                .child = describe(info.child),
                .elem_size = @intCast(@sizeOf(info.child)),
                .len = @intCast(info.len),
                .is_bytes = info.child == u8,
            } };
        },
        .pointer => |info| switch (info.size) {
            .one => {
                if (@typeInfo(info.child) == .array and @typeInfo(info.child).array.child == u8) {
                    return .{ .custom = Helpers(T).writeStd };
                }
                return .{ .pointer = .{ .child = describe(info.child) } };
            },
            .slice => {
                if (@sizeOf(info.child) > std.math.maxInt(u32)) {
                    return .{ .custom = Helpers(T).writeStd };
                }
                return .{ .slice = .{
                    .child = describe(info.child),
                    .elem_size = @intCast(@sizeOf(info.child)),
                    .is_bytes = info.child == u8,
                } };
            },
            else => return .{ .custom = Helpers(T).writeStd },
        },
        else => return .{ .custom = Helpers(T).writeStd },
    }
}

fn Helpers(comptime T: type) type {
    return struct {
        fn writeStd(jw: *Stringify, ptr: *const anyopaque) Writer.Error!void {
            const v: *const T = @ptrCast(@alignCast(ptr));
            try jw.write(v.*);
        }

        fn enumTagName(ptr: *const anyopaque) []const u8 {
            const v: *const T = @ptrCast(@alignCast(ptr));
            return @tagName(v.*);
        }

        fn unwrapOptional(ptr: *const anyopaque) ?*const anyopaque {
            const v: *const T = @ptrCast(@alignCast(ptr));
            if (v.*) |*inner| return @ptrCast(inner);
            return null;
        }

        fn inspectUnion(ptr: *const anyopaque) ActiveVariant {
            const v: *const T = @ptrCast(@alignCast(ptr));
            const info = @typeInfo(T).@"union";
            switch (v.*) {
                inline else => |*payload, tag| {
                    const idx = comptime idx: {
                        for (info.field_names, 0..) |name, i| {
                            if (std.mem.eql(u8, name, @tagName(tag))) break :idx i;
                        }
                        unreachable;
                    };
                    return .{ .index = idx, .payload = @ptrCast(payload) };
                },
            }
        }
    };
}

fn readIntBytes(ptr: *const anyopaque, kind: IntKind) union(enum) { signed: i64, unsigned: u64 } {
    const bytes: [*]const u8 = @ptrCast(ptr);
    if (kind.signed) {
        const raw: i64 = switch (kind.size_bytes) {
            1 => @as(i8, @bitCast(bytes[0])),
            2 => std.mem.readInt(i16, bytes[0..2], .little),
            4 => std.mem.readInt(i32, bytes[0..4], .little),
            8 => std.mem.readInt(i64, bytes[0..8], .little),
            else => unreachable,
        };
        if (kind.bits < kind.size_bytes * 8) {
            const shift: u6 = @intCast(64 - kind.bits);
            return .{ .signed = (raw << shift) >> shift };
        }
        return .{ .signed = raw };
    } else {
        const raw: u64 = switch (kind.size_bytes) {
            1 => bytes[0],
            2 => std.mem.readInt(u16, bytes[0..2], .little),
            4 => std.mem.readInt(u32, bytes[0..4], .little),
            8 => std.mem.readInt(u64, bytes[0..8], .little),
            else => unreachable,
        };
        if (kind.bits < 64) {
            const mask: u64 = (@as(u64, 1) << @intCast(kind.bits)) - 1;
            return .{ .unsigned = raw & mask };
        }
        return .{ .unsigned = raw };
    }
}

fn writeDesc(jw: *Stringify, desc: *const Desc, ptr: *const anyopaque) Writer.Error!void {
    switch (desc.*) {
        .null_val => try jw.write(null),
        .void_val => {
            try jw.beginObject();
            try jw.endObject();
        },
        .bool_val => {
            const b: *const bool = @ptrCast(ptr);
            try jw.write(b.*);
        },
        .int_val => |kind| switch (readIntBytes(ptr, kind)) {
            .signed => |s| try jw.write(s),
            .unsigned => |u| try jw.write(u),
        },
        .float_val => |kind| {
            const bytes: [*]const u8 = @ptrCast(ptr);
            const f: f64 = switch (kind) {
                .f16 => @floatCast(@as(f16, @bitCast(std.mem.readInt(u16, bytes[0..2], .little)))),
                .f32 => @floatCast(@as(f32, @bitCast(std.mem.readInt(u32, bytes[0..4], .little)))),
                .f64 => @bitCast(std.mem.readInt(u64, bytes[0..8], .little)),
            };
            try jw.write(f);
        },
        .enum_val => |e| {
            const saved = jw.options.emit_strings_as_arrays;
            jw.options.emit_strings_as_arrays = false;
            defer jw.options.emit_strings_as_arrays = saved;
            try jw.write(e.tag_name(ptr));
        },
        .optional => |opt| {
            if (opt.unwrap(ptr)) |inner| {
                try writeDesc(jw, opt.child, inner);
            } else {
                try jw.write(null);
            }
        },
        .object => |obj| {
            const base: [*]const u8 = @ptrCast(ptr);
            try jw.beginObject();
            for (obj.fields) |*field| {
                const field_ptr: *const anyopaque = @ptrCast(base + field.layout.offset);
                if (!jw.options.emit_null_optional_fields and field.layout.is_optional) {
                    if (field.desc.optional.unwrap(field_ptr) == null) continue;
                }
                try jw.objectField(field.name(obj.names));
                try writeDesc(jw, field.desc, field_ptr);
            }
            try jw.endObject();
        },
        .slice => |sl| {
            const raw: *const []const u8 = @ptrCast(@alignCast(ptr));
            if (sl.is_bytes and !jw.options.emit_strings_as_arrays) {
                try jw.write(raw.*);
                return;
            }
            try jw.beginArray();
            const base = raw.ptr;
            for (0..raw.len) |i| {
                try writeDesc(jw, sl.child, @ptrCast(base + i * sl.elem_size));
            }
            try jw.endArray();
        },
        .array => |arr| {
            const base: [*]const u8 = @ptrCast(ptr);
            if (arr.is_bytes and !jw.options.emit_strings_as_arrays) {
                try jw.write(base[0..arr.len]);
                return;
            }
            try jw.beginArray();
            for (0..arr.len) |i| {
                try writeDesc(jw, arr.child, @ptrCast(base + i * arr.elem_size));
            }
            try jw.endArray();
        },
        .pointer => |p| {
            const target: *const *const anyopaque = @ptrCast(@alignCast(ptr));
            try writeDesc(jw, p.child, target.*);
        },
        .tagged => |tg| {
            const active = tg.inspect(ptr);
            const variant = tg.variants[active.index];
            try jw.beginObject();
            try jw.objectField(variant.name);
            if (variant.desc) |child| {
                try writeDesc(jw, child, active.payload);
            } else {
                try jw.beginObject();
                try jw.endObject();
            }
            try jw.endObject();
        },
        .custom => |f| try f(jw, ptr),
    }
}

const testing = std.testing;

fn expectSameEncode(v: anytype, options: Options) !void {
    const alloc = testing.allocator;
    const expected = try Stringify.valueAlloc(alloc, v, options);
    defer alloc.free(expected);
    const actual = try valueAlloc(alloc, v, options);
    defer alloc.free(actual);
    try testing.expectEqualStrings(expected, actual);
}

test "json_encode matches std.json.Stringify byte-for-byte across shapes and options" {
    const Kind = enum { alpha, beta, gamma };
    const Inner = struct {
        a: i32,
        b: ?[]const u8 = null,
        flag: bool = false,
    };
    const Choice = union(enum) {
        none: void,
        count: u16,
        detail: Inner,
    };
    const Doc = struct {
        id: u64,
        signed: i64,
        small: i8,
        byte: u8,
        narrow: u5,
        ratio: f64,
        name: []const u8,
        opt_present: ?[]const u8,
        opt_null: ?u32,
        kind: Kind,
        items: []const Inner,
        fixed: [3]u8,
        nums: [2]i16,
        choice_void: Choice,
        choice_val: Choice,
        choice_struct: Choice,
        ptr: *const Inner,
    };
    const inner_item: Inner = .{ .a = -7, .b = "line\n\"quote\"\\slash\t\x01", .flag = true };
    const doc: Doc = .{
        .id = std.math.maxInt(u64),
        .signed = std.math.minInt(i64),
        .small = -128,
        .byte = 255,
        .narrow = 19,
        .ratio = 1.25,
        .name = "hello\nworld",
        .opt_present = "yes",
        .opt_null = null,
        .kind = .beta,
        .items = &.{ inner_item, .{ .a = 0, .b = null, .flag = false } },
        .fixed = "xyz".*,
        .nums = .{ -10, 20 },
        .choice_void = .none,
        .choice_val = .{ .count = 42 },
        .choice_struct = .{ .detail = inner_item },
        .ptr = &inner_item,
    };

    const opt_cases = [_]Options{
        .{},
        .{ .whitespace = .indent_2 },
        .{ .emit_null_optional_fields = false },
        .{ .whitespace = .indent_2, .emit_null_optional_fields = false },
        .{ .emit_strings_as_arrays = true },
    };
    for (opt_cases) |opts| {
        try expectSameEncode(doc, opts);
        try expectSameEncode(@as(?u32, null), opts);
        try expectSameEncode(@as(?u32, 99), opts);
        try expectSameEncode(@as([]const u8, "plain \"escaped\"\n"), opts);
    }

    // Round-trip through std.json.parseFromSlice confirms valid JSON and exact values.
    const encoded = try valueAlloc(testing.allocator, doc, .{});
    defer testing.allocator.free(encoded);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, encoded, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(i64, -128), parsed.value.object.get("small").?.integer);
    try testing.expectEqualStrings("beta", parsed.value.object.get("kind").?.string);

    // Void fields, non-exhaustive enums, align(1) fields, and comptime scalars.
    const WithVoid = struct { a: u32, v: void, b: []const u8 };
    const OnlyVoid = struct { v: void };
    const NonEx = enum(u8) { known = 1, _ };
    const Unaligned = struct { pad: u8, n: u64 align(1), s: []const u8 align(1), opt: ?u64 align(1) };
    try expectSameEncode(WithVoid{ .a = 1, .v = {}, .b = "ok" }, .{});
    try expectSameEncode(OnlyVoid{ .v = {} }, .{});
    try expectSameEncode(@as(NonEx, @fromBackingInt(@intCast(42))), .{});
    try expectSameEncode(Unaligned{ .pad = 1, .n = 99, .s = "hi", .opt = 7 }, .{});
    try expectSameEncode(12345, .{});
    try expectSameEncode(3.14159, .{});
    try expectSameEncode(.some_literal, .{});
}
