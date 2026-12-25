//! Drop-in replacements for `std.json.parseFromSlice`, `parseFromSliceLeaky`,
//! and `innerParse` with a `*std.json.Scanner` source.
//!
//! `std.json` generates a whole parser for every type it parses into, so each
//! struct, slice, and optional carries its own copy of the parsing logic.
//! Here each type is described once at compile time, as a table of fields,
//! offsets, defaults, and child types, and one shared function walks that
//! table at run time. Scalars, optionals, slices, and unions keep a small
//! per-type helper, so number parsing, enum names, and memory layout follow
//! `std.json` exactly.
//!
//! For the same input and options, every document `std.json` accepts parses
//! to the same value, and every document it rejects fails with the same
//! error. The tests below check that against `std.json` itself. Types with a
//! `jsonParse` method still parse through that method, and the few shapes
//! without byte-addressable fields (tuples, packed structs with non-bool
//! fields, sentinel arrays and slices) parse through `std.json`.
//!
//! `text_only` holds the same three functions with one difference: a byte
//! slice or array reads only from a JSON string, never from an array of
//! numbers, at any depth this parser reaches. A type with its own
//! `jsonParse`, and a shape that parses through `std.json`, reads its own
//! text, so use `Text` in it.

const builtin = @import("builtin");
const std = @import("std");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const json = std.json;
const Scanner = json.Scanner;
const Token = json.Token;

const Error = json.ParseError(Scanner);

/// Same contract as `std.json.parseFromSlice`.
pub fn parseFromSlice(
    comptime T: type,
    allocator: Allocator,
    s: []const u8,
    options: json.ParseOptions,
) Error!json.Parsed(T) {
    return parseSliceWith(T, allocator, s, .{ .std_options = options });
}

/// Same contract as `std.json.parseFromSliceLeaky`.
pub fn parseFromSliceLeaky(
    comptime T: type,
    allocator: Allocator,
    s: []const u8,
    options: json.ParseOptions,
) Error!T {
    return parseSliceLeakyWith(T, allocator, s, .{ .std_options = options });
}

/// Same contract as `std.json.innerParse` with a `*std.json.Scanner` source:
/// `options` must have no null fields, as in a `jsonParse` method.
pub fn innerParse(
    comptime T: type,
    allocator: Allocator,
    source: *Scanner,
    options: json.ParseOptions,
) Error!T {
    return innerParseWith(T, allocator, source, &.{ .std_options = options });
}

/// Same contract as `std.json.parseFromValue`, without invoking `f128`
/// software floating point for integer fields.
pub fn parseFromValue(
    comptime T: type,
    allocator: Allocator,
    source: json.Value,
    options: json.ParseOptions,
) json.ParseFromValueError!json.Parsed(T) {
    var parsed: json.Parsed(T) = .{
        .arena = try allocator.create(std.heap.ArenaAllocator),
        .value = undefined,
    };
    errdefer allocator.destroy(parsed.arena);
    parsed.arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer parsed.arena.deinit();

    parsed.value = try parseFromValueLeaky(T, parsed.arena.allocator(), source, options);
    return parsed;
}

/// Same contract as `std.json.parseFromValueLeaky`, without invoking `f128`
/// software floating point for integer fields.
pub fn parseFromValueLeaky(
    comptime T: type,
    allocator: Allocator,
    source: json.Value,
    options: json.ParseOptions,
) json.ParseFromValueError!T {
    var resolved = options;
    if (resolved.allocate == null) resolved.allocate = .alloc_if_needed;
    return innerParseFromValue(T, allocator, source, resolved);
}

fn innerParseFromValue(
    comptime T: type,
    allocator: Allocator,
    source: json.Value,
    options: json.ParseOptions,
) json.ParseFromValueError!T {
    switch (@typeInfo(T)) {
        .bool => return switch (source) {
            .bool => |b| b,
            else => error.UnexpectedToken,
        },
        .float, .comptime_float => return switch (source) {
            .float => |f| @as(T, @floatCast(f)),
            .integer => |i| @as(T, @floatFromInt(i)),
            .number_string, .string => |s| std.fmt.parseFloat(T, s),
            else => error.UnexpectedToken,
        },
        .int, .comptime_int => return switch (source) {
            .float => |f| floatToInt(T, f),
            .integer => |i| {
                if (i > std.math.maxInt(T)) return error.Overflow;
                if (i < std.math.minInt(T)) return error.Overflow;
                return @intCast(i);
            },
            .number_string, .string => |s| sliceToInt(T, s),
            else => error.UnexpectedToken,
        },
        .optional => |optional_info| return switch (source) {
            .null => null,
            else => try innerParseFromValue(optional_info.child, allocator, source, options),
        },
        .@"enum" => {
            if (std.meta.hasFn(T, "jsonParseFromValue")) {
                return T.jsonParseFromValue(allocator, source, options);
            }
            return switch (source) {
                .float => error.InvalidEnumTag,
                .integer => |i| std.enums.fromInt(T, i) orelse error.InvalidEnumTag,
                .number_string, .string => |s| sliceToEnum(T, s),
                else => error.UnexpectedToken,
            };
        },
        .@"struct" => |struct_info| {
            if (struct_info.is_tuple) {
                return json.innerParseFromValue(T, allocator, source, options);
            }
            if (std.meta.hasFn(T, "jsonParseFromValue")) {
                return T.jsonParseFromValue(allocator, source, options);
            }
            if (source != .object) return error.UnexpectedToken;
            var r: T = undefined;
            var fields_seen: [struct_info.field_names.len]bool = @splat(false);
            var it = source.object.iterator();
            while (it.next()) |kv| {
                const field_name = kv.key_ptr.*;
                var found = false;
                inline for (struct_info.field_names, struct_info.field_types, 0..) |name, FieldType, i| {
                    if (std.mem.eql(u8, name, field_name)) {
                        if (fields_seen[i]) {
                            switch (options.duplicate_field_behavior) {
                                .use_first => {
                                    found = true;
                                    break;
                                },
                                .@"error" => return error.DuplicateField,
                                .use_last => {},
                            }
                        }
                        @field(r, name) = try innerParseFromValue(FieldType, allocator, kv.value_ptr.*, options);
                        fields_seen[i] = true;
                        found = true;
                        break;
                    }
                }
                if (!found and !options.ignore_unknown_fields) return error.UnknownField;
            }
            inline for (struct_info.field_names, struct_info.field_types, struct_info.field_attrs, 0..) |name, FieldType, attrs, i| {
                if (!fields_seen[i]) {
                    if (attrs.defaultValue(FieldType)) |default| {
                        @field(r, name) = default;
                    } else {
                        return error.MissingField;
                    }
                }
            }
            return r;
        },
        .pointer => |ptr_info| switch (ptr_info.size) {
            .one => {
                const ptr = try allocator.create(ptr_info.child);
                ptr.* = try innerParseFromValue(ptr_info.child, allocator, source, options);
                return ptr;
            },
            .slice => {
                switch (source) {
                    .string => |s| {
                        if (ptr_info.child != u8) return error.UnexpectedToken;
                        if (ptr_info.sentinel_ptr != null) {
                            return json.innerParseFromValue(T, allocator, source, options);
                        }
                        if (options.allocate.? == .alloc_always or !ptr_info.attrs.@"const") {
                            return try allocator.dupe(u8, s);
                        }
                        return s;
                    },
                    .array => |arr| {
                        if (ptr_info.sentinel_ptr != null) {
                            return json.innerParseFromValue(T, allocator, source, options);
                        }
                        const items = try allocator.alloc(ptr_info.child, arr.items.len);
                        for (arr.items, 0..) |item, i| {
                            items[i] = try innerParseFromValue(ptr_info.child, allocator, item, options);
                        }
                        return items;
                    },
                    else => return error.UnexpectedToken,
                }
            },
            else => return json.innerParseFromValue(T, allocator, source, options),
        },
        else => return json.innerParseFromValue(T, allocator, source, options),
    }
}

/// The functions above for text that fx wrote as JSON strings and reads
/// back from a file or a host another writer can reach: a byte slice or
/// array reads only from a JSON string, and an array of numbers there fails
/// with `error.UnexpectedToken`. A typed parse of text otherwise takes such
/// an array as its bytes, which can be invalid UTF-8 or a terminal's escape
/// sequence. Everything else parses as the functions above parse it.
pub const text_only = struct {
    pub fn parseFromSlice(
        comptime T: type,
        allocator: Allocator,
        s: []const u8,
        options: json.ParseOptions,
    ) Error!json.Parsed(T) {
        return parseSliceWith(T, allocator, s, .{ .std_options = options, .text_only = true });
    }

    pub fn parseFromSliceLeaky(
        comptime T: type,
        allocator: Allocator,
        s: []const u8,
        options: json.ParseOptions,
    ) Error!T {
        return parseSliceLeakyWith(T, allocator, s, .{ .std_options = options, .text_only = true });
    }

    pub fn innerParse(
        comptime T: type,
        allocator: Allocator,
        source: *Scanner,
        options: json.ParseOptions,
    ) Error!T {
        return innerParseWith(T, allocator, source, &.{ .std_options = options, .text_only = true });
    }
};

/// What one parse follows: `std.json`'s options, and whether a byte slice
/// or array reads only from a JSON string (`text_only`).
const Options = struct {
    std_options: json.ParseOptions,
    text_only: bool = false,
};

fn parseSliceWith(
    comptime T: type,
    allocator: Allocator,
    s: []const u8,
    options: Options,
) Error!json.Parsed(T) {
    var scanner = Scanner.initCompleteInput(allocator, s);
    defer scanner.deinit();

    var parsed: json.Parsed(T) = .{
        .arena = try allocator.create(std.heap.ArenaAllocator),
        .value = undefined,
    };
    errdefer allocator.destroy(parsed.arena);
    parsed.arena.* = .init(allocator);
    errdefer parsed.arena.deinit();

    parsed.value = try parseFromScannerLeaky(T, parsed.arena.allocator(), &scanner, options);
    return parsed;
}

fn parseSliceLeakyWith(
    comptime T: type,
    allocator: Allocator,
    s: []const u8,
    options: Options,
) Error!T {
    var scanner = Scanner.initCompleteInput(allocator, s);
    defer scanner.deinit();

    return parseFromScannerLeaky(T, allocator, &scanner, options);
}

fn parseFromScannerLeaky(
    comptime T: type,
    allocator: Allocator,
    scanner: *Scanner,
    options: Options,
) Error!T {
    std.debug.assert(scanner.is_end_of_input);
    var resolved = options;
    if (resolved.std_options.max_value_len == null) resolved.std_options.max_value_len = scanner.input.len;
    if (resolved.std_options.allocate == null) resolved.std_options.allocate = .alloc_if_needed;

    const value = try innerParseWith(T, allocator, scanner, &resolved);

    std.debug.assert(.end_of_document == try scanner.next());
    return value;
}

/// `options.std_options` must have no null fields.
fn innerParseWith(
    comptime T: type,
    allocator: Allocator,
    source: *Scanner,
    options: *const Options,
) Error!T {
    var value: T = undefined;
    try parseInto(allocator, source, options, describe(T), @ptrCast(&value));
    return value;
}

/// Field-presence bits for one object; structs with more fields are rejected
/// at compile time.
const max_fields = 256;

/// A duplicate field under `.use_first` parses into this much stack before
/// falling back to the allocator, as `std.json` parses it into a temporary.
const scratch_bytes = 256;

/// Text that parses only from a JSON string, and writes as one. A typed
/// parse of `[]const u8` also takes an array of numbers as its bytes, which
/// can be invalid UTF-8 or a terminal's escape sequence; a JSON string's text
/// is valid UTF-8. `text_only` reads every byte slice this way; use `Text`
/// where it does not reach, such as a value in a type with its own
/// `jsonParse` (`std.json.ArrayHashMap`), or for a field that must be text
/// whichever parse reads it.
pub const Text = struct {
    text: []const u8,

    pub fn jsonParse(allocator: Allocator, source: anytype, options: json.ParseOptions) !Text {
        return switch (try source.nextAllocMax(allocator, options.allocate.?, options.max_value_len.?)) {
            inline .string, .allocated_string => |text| .{ .text = text },
            else => error.UnexpectedToken,
        };
    }

    pub fn jsonStringify(self: Text, writer: anytype) !void {
        try writer.write(self.text);
    }
};

const ParseScalar = *const fn (slice: []const u8, out: *anyopaque) Error!void;
const ParseCustom = *const fn (Allocator, *Scanner, json.ParseOptions, *anyopaque) Error!void;
const SetSlice = *const fn (out: *anyopaque, ptr: [*]u8, len: usize) void;

const Desc = union(enum) {
    boolean,
    /// Integers, floats, and enums: a number or string token.
    scalar: ParseScalar,
    optional: Optional,
    object: Object,
    /// A `packed struct` whose fields are all `bool`.
    packed_bools: PackedBools,
    slice: Sequence,
    array: Sequence,
    one: Sequence,
    tagged: Tagged,
    /// A type with its own `jsonParse` method.
    custom: ParseCustom,
};

const ParseChild = *const fn (Allocator, *Scanner, *const Options, *const Desc, *anyopaque) Error!void;

const Optional = struct {
    child: *const Desc,
    set_null: *const fn (out: *anyopaque) void,
    /// Parses the payload into a temporary and stores it as present.
    /// Marking a pointer-like optional present before its payload exists
    /// would leave its null state undefined.
    parse_some: ParseChild,
};

/// The tables are read-only data that holds pointers, so they cost binary
/// size next to the code they replace: a field takes 24 bytes, and a struct's
/// field names share one string.
const Object = struct {
    fields: []const Field,
    names: [*]const u8,
};

const Field = struct {
    desc: *const Desc,
    default: ?*const anyopaque,
    layout: FieldLayout,

    fn name(field: *const Field, names: [*]const u8) []const u8 {
        return names[field.layout.name_offset..][0..field.layout.name_len];
    }

    fn alignment(field: *const Field) Alignment {
        return @fromBackingInt(field.layout.align_log2);
    }
};

const FieldLayout = packed struct(u64) {
    offset: u20,
    size: u20,
    name_offset: u12,
    name_len: u8,
    align_log2: u4,
};

const packed_bool_has_default: u8 = 1 << 0;
const packed_bool_default_true: u8 = 1 << 1;

/// Flat byte descriptor for a `packed struct` whose fields are all `bool`.
/// Each entry in `fields` is `[bit_offset: u8, flags: u8, name_len: u8, name...]`.
const PackedBools = struct {
    fields: []const u8,
    byte_size: u16,
};

fn fitsPackedBoolLayout(comptime T: type) bool {
    const info = @typeInfo(T).@"struct";
    if (info.field_names.len == 0 or info.field_names.len > max_fields) return false;
    if (@sizeOf(T) == 0 or @sizeOf(T) > std.math.maxInt(u16)) return false;
    for (info.field_names, info.field_types, info.field_attrs) |name, FieldType, attrs| {
        if (attrs.@"comptime" or FieldType != bool) return false;
        if (name.len > std.math.maxInt(u8)) return false;
        if (@bitOffsetOf(T, name) > std.math.maxInt(u8)) return false;
    }
    return true;
}

/// Whether a struct fits `FieldLayout`; one that does not parses through
/// `std.json`.
fn fitsFieldLayout(comptime T: type) bool {
    const info = @typeInfo(T).@"struct";
    var names_len: usize = 0;
    for (info.field_names, info.field_types) |name, FieldType| {
        if (@offsetOf(T, name) >= 1 << 20 or @sizeOf(FieldType) >= 1 << 20) return false;
        if (name.len >= 1 << 8 or names_len >= 1 << 12) return false;
        if (@backingInt(Alignment.of(FieldType)) >= 1 << 4) return false;
        names_len += name.len;
    }
    return info.field_names.len <= max_fields;
}

const Sequence = struct {
    child: *const Desc,
    /// Stores the slice or pointer; unused for arrays.
    set: SetSlice = undefined,
    elem_size: u32,
    shape: SequenceShape,

    fn alignment(seq: Sequence) Alignment {
        // `Alignment` is narrower than the field on 32-bit targets.
        return @fromBackingInt(@intCast(seq.shape.align_log2));
    }
};

const SequenceShape = packed struct(u32) {
    /// Element count, for arrays.
    len: u24 = 0,
    align_log2: u6,
    /// The child is `u8`, so a JSON string is also accepted.
    bytes: bool = false,
    /// A `[]u8` slice, whose string form is always copied.
    mutable: bool = false,
};

/// Whether a child type fits `Sequence`; one that does not parses through
/// `std.json`.
fn fitsSequence(comptime Child: type, comptime len: usize) bool {
    return @sizeOf(Child) < 1 << 32 and len < 1 << 24;
}

const Tagged = struct {
    variants: []const Variant,
    /// Sets the active field and returns its payload.
    init: *const fn (out: *anyopaque, index: usize) *anyopaque,
};

const Variant = struct {
    name: []const u8,
    /// Null for a `void` payload, which parses from `{}`.
    desc: ?*const Desc,
};

fn describe(comptime T: type) *const Desc {
    return &Described(T).desc;
}

fn Described(comptime T: type) type {
    return struct {
        const desc: Desc = build(T);
    };
}

fn build(comptime T: type) Desc {
    switch (@typeInfo(T)) {
        .bool => return .boolean,
        .int => return .{ .scalar = Helpers(T).parseInt },
        .float => return .{ .scalar = Helpers(T).parseFloat },
        .optional => |info| return .{ .optional = .{
            .child = describe(info.child),
            .set_null = Helpers(T).setNull,
            .parse_some = Helpers(T).parseSome,
        } },
        .@"enum" => {
            if (std.meta.hasFn(T, "jsonParse")) return .{ .custom = Helpers(T).parseCustom };
            return .{ .scalar = Helpers(T).parseEnum };
        },
        .@"union" => |info| {
            if (std.meta.hasFn(T, "jsonParse")) return .{ .custom = Helpers(T).parseCustom };
            if (info.tag_type == null) @compileError("Unable to parse into untagged union '" ++ @typeName(T) ++ "'");
            const variants = comptime variants: {
                var list: [info.field_names.len]Variant = undefined;
                for (info.field_names, info.field_types, 0..) |name, FieldType, i| {
                    list[i] = .{ .name = name, .desc = if (FieldType == void) null else describe(FieldType) };
                }
                const final = list;
                break :variants &final;
            };
            return .{ .tagged = .{ .variants = variants, .init = Helpers(T).initVariant } };
        },
        .@"struct" => |info| {
            // Tuples and packed structs with non-bool fields have no byte
            // offsets and parse through `std.json` itself.
            if (info.is_tuple) return .{ .custom = Helpers(T).parseWithStd };
            if (std.meta.hasFn(T, "jsonParse")) return .{ .custom = Helpers(T).parseCustom };
            if (info.layout == .@"packed") {
                if (!fitsPackedBoolLayout(T)) return .{ .custom = Helpers(T).parseWithStd };
                const packed_fields = comptime packed_fields: {
                    var total: usize = 0;
                    for (info.field_names) |name| total += 3 + name.len;
                    var out: [total]u8 = undefined;
                    var pos: usize = 0;
                    for (info.field_names, info.field_attrs) |name, attrs| {
                        const flags: u8 = if (attrs.defaultValue(bool)) |default|
                            packed_bool_has_default | (if (default) packed_bool_default_true else 0)
                        else
                            0;
                        out[pos] = @intCast(@bitOffsetOf(T, name));
                        out[pos + 1] = flags;
                        out[pos + 2] = @intCast(name.len);
                        @memcpy(out[pos + 3 ..][0..name.len], name);
                        pos += 3 + name.len;
                    }
                    const final = out;
                    break :packed_fields &final;
                };
                return .{ .packed_bools = .{
                    .fields = packed_fields,
                    .byte_size = @intCast(@sizeOf(T)),
                } };
            }
            if (!fitsFieldLayout(T)) return .{ .custom = Helpers(T).parseWithStd };
            const object = comptime object: {
                var list: [info.field_names.len]Field = undefined;
                var names: []const u8 = "";
                for (info.field_names, info.field_types, info.field_attrs, 0..) |name, FieldType, attrs, i| {
                    if (attrs.@"comptime") @compileError("comptime fields are not supported: " ++ @typeName(T) ++ "." ++ name);
                    list[i] = .{
                        .desc = describe(FieldType),
                        .default = attrs.default_value_ptr,
                        .layout = .{
                            .offset = @offsetOf(T, name),
                            .size = @sizeOf(FieldType),
                            .name_offset = names.len,
                            .name_len = name.len,
                            .align_log2 = @backingInt(Alignment.of(FieldType)),
                        },
                    };
                    names = names ++ name;
                }
                const final_fields = list;
                const final_names = names[0..names.len].*;
                break :object Object{ .fields = &final_fields, .names = &final_names };
            };
            return .{ .object = object };
        },
        .array => |info| {
            if (info.sentinel_ptr != null or !fitsSequence(info.child, info.len)) return .{ .custom = Helpers(T).parseWithStd };
            return .{ .array = .{
                .child = describe(info.child),
                .elem_size = @sizeOf(info.child),
                .shape = .{
                    .len = info.len,
                    .align_log2 = @backingInt(Alignment.of(info.child)),
                    .bytes = info.child == u8,
                },
            } };
        },
        .pointer => |info| {
            if (@sizeOf(info.child) == 0) @compileError("json_decode does not parse pointers to zero-size types: " ++ @typeName(T));
            if (!fitsSequence(info.child, 0)) return .{ .custom = Helpers(T).parseWithStd };
            switch (info.size) {
                .one => return .{ .one = .{
                    .child = describe(info.child),
                    .set = Helpers(T).setOne,
                    .elem_size = @sizeOf(info.child),
                    .shape = .{ .align_log2 = @backingInt(Alignment.of(info.child)) },
                } },
                .slice => {
                    if (info.sentinel_ptr != null) return .{ .custom = Helpers(T).parseWithStd };
                    return .{ .slice = .{
                        .child = describe(info.child),
                        .set = Helpers(T).setSlice,
                        .elem_size = @sizeOf(info.child),
                        .shape = .{
                            .align_log2 = @backingInt(Alignment.of(info.child)),
                            .bytes = info.child == u8,
                            .mutable = !info.attrs.@"const",
                        },
                    } };
                },
                else => @compileError("Unable to parse into type '" ++ @typeName(T) ++ "'"),
            }
        },
        else => @compileError("Unable to parse into type '" ++ @typeName(T) ++ "'"),
    }
}

/// The only code generated per type: each helper converts between the
/// type-erased pointer and `T`.
fn Helpers(comptime T: type) type {
    return struct {
        fn parseInt(slice: []const u8, out: *anyopaque) Error!void {
            const value: *T = @ptrCast(@alignCast(out));
            value.* = try sliceToInt(T, slice);
        }

        fn parseFloat(slice: []const u8, out: *anyopaque) Error!void {
            const value: *T = @ptrCast(@alignCast(out));
            value.* = try std.fmt.parseFloat(T, slice);
        }

        fn parseEnum(slice: []const u8, out: *anyopaque) Error!void {
            const value: *T = @ptrCast(@alignCast(out));
            value.* = try sliceToEnum(T, slice);
        }

        fn parseCustom(allocator: Allocator, source: *Scanner, options: json.ParseOptions, out: *anyopaque) Error!void {
            const value: *T = @ptrCast(@alignCast(out));
            value.* = try T.jsonParse(allocator, source, options);
        }

        fn parseWithStd(allocator: Allocator, source: *Scanner, options: json.ParseOptions, out: *anyopaque) Error!void {
            const value: *T = @ptrCast(@alignCast(out));
            value.* = try json.innerParse(T, allocator, source, options);
        }

        fn setNull(out: *anyopaque) void {
            const value: *T = @ptrCast(@alignCast(out));
            value.* = null;
        }

        fn parseSome(
            allocator: Allocator,
            source: *Scanner,
            options: *const Options,
            child: *const Desc,
            out: *anyopaque,
        ) Error!void {
            const Child = @typeInfo(T).optional.child;
            var payload: Child = undefined;
            // A number, enum, or string payload skips the dispatch in `parseInto`.
            if (comptime isLeaf(Child)) {
                try parseLeaf(allocator, source, options, child, @ptrCast(&payload));
            } else {
                try parseInto(allocator, source, options, child, @ptrCast(&payload));
            }
            const value: *T = @ptrCast(@alignCast(out));
            value.* = payload;
        }

        fn setSlice(out: *anyopaque, ptr: [*]u8, len: usize) void {
            const Elem = @typeInfo(T).pointer.child;
            const value: *T = @ptrCast(@alignCast(out));
            const items: [*]Elem = @ptrCast(@alignCast(ptr));
            value.* = items[0..len];
        }

        fn setOne(out: *anyopaque, ptr: [*]u8, len: usize) void {
            std.debug.assert(len == 1);
            const value: *T = @ptrCast(@alignCast(out));
            value.* = @ptrCast(@alignCast(ptr));
        }

        fn initVariant(out: *anyopaque, index: usize) *anyopaque {
            const info = @typeInfo(T).@"union";
            const value: *T = @ptrCast(@alignCast(out));
            switch (index) {
                inline 0...info.field_names.len - 1 => |i| {
                    const name = info.field_names[i];
                    if (info.field_types[i] == void) {
                        value.* = @unionInit(T, name, {});
                        return out;
                    }
                    value.* = @unionInit(T, name, undefined);
                    return @ptrCast(&@field(value.*, name));
                },
                else => unreachable,
            }
        }
    };
}

fn parseInto(
    allocator: Allocator,
    source: *Scanner,
    options: *const Options,
    desc: *const Desc,
    out: *anyopaque,
) Error!void {
    switch (desc.*) {
        .boolean => {
            const value: *bool = @ptrCast(out);
            value.* = try parseBoolToken(source);
        },
        .scalar => |parse| {
            const token = try source.nextAllocMax(allocator, .alloc_if_needed, options.std_options.max_value_len.?);
            defer freeAllocated(allocator, token);
            const slice = switch (token) {
                inline .number, .allocated_number, .string, .allocated_string => |slice| slice,
                else => return error.UnexpectedToken,
            };
            try parse(slice, out);
        },
        .optional => |optional| switch (try source.peekNextTokenType()) {
            .null => {
                _ = try source.next();
                optional.set_null(out);
            },
            else => try optional.parse_some(allocator, source, options, optional.child, out),
        },
        .object => |object| try parseObject(allocator, source, options, object, @ptrCast(out)),
        .packed_bools => |packed_bools| try parsePackedBools(allocator, source, options, packed_bools, @ptrCast(out)),
        .slice => |seq| try parseSlice(allocator, source, options, seq, out),
        .array => |seq| try parseArray(allocator, source, options, seq, @ptrCast(out)),
        .one => |seq| {
            const item = allocator.rawAlloc(seq.elem_size, seq.alignment(), @returnAddress()) orelse return error.OutOfMemory;
            try parseInto(allocator, source, options, seq.child, item);
            seq.set(out, item, 1);
        },
        .tagged => |tagged| try parseTagged(allocator, source, options, tagged, out),
        .custom => |parse| try parse(allocator, source, options.std_options, out),
    }
}

fn parseObject(
    allocator: Allocator,
    source: *Scanner,
    options: *const Options,
    object: Object,
    base: [*]u8,
) Error!void {
    const fields = object.fields;
    if (.object_begin != try source.next()) return error.UnexpectedToken;

    var seen: std.bit_set.Static(max_fields) = .empty;
    // fx writes fields in declaration order, so the next key is usually the
    // field after the last one matched; try it before scanning.
    var expected: usize = 0;
    while (true) {
        var name_token: ?Token = try source.nextAllocMax(allocator, .alloc_if_needed, options.std_options.max_value_len.?);
        const field_name = switch (name_token.?) {
            inline .string, .allocated_string => |slice| slice,
            .object_end => break,
            else => return error.UnexpectedToken,
        };

        const hit = expected < fields.len and nameEql(fields[expected].name(object.names), field_name);
        const start = if (hit) expected else 0;
        for (fields[start..], start..) |*field, i| {
            if (!(hit and i == start) and !nameEql(field.name(object.names), field_name)) continue;
            expected = i + 1;
            // Free the name before parsing the value, as `std.json` does.
            freeAllocated(allocator, name_token.?);
            name_token = null;
            if (seen.isSet(i)) switch (options.std_options.duplicate_field_behavior) {
                .use_first => {
                    // Parse and ignore the redundant value, keeping type checks.
                    var scratch: [scratch_bytes]u8 align(16) = undefined;
                    const size = field.layout.size;
                    const into: *anyopaque = if (size <= scratch.len and field.alignment().toByteUnits() <= 16)
                        &scratch
                    else
                        allocator.rawAlloc(size, field.alignment(), @returnAddress()) orelse return error.OutOfMemory;
                    try parseInto(allocator, source, options, field.desc, into);
                    break;
                },
                .@"error" => return error.DuplicateField,
                .use_last => {},
            };
            try parseLeaf(allocator, source, options, field.desc, base + field.layout.offset);
            seen.set(i);
            break;
        } else {
            freeAllocated(allocator, name_token.?);
            if (options.std_options.ignore_unknown_fields) {
                try source.skipValue();
            } else {
                return error.UnknownField;
            }
        }
    }

    for (fields, 0..) |*field, i| {
        if (seen.isSet(i)) continue;
        const default = field.default orelse return error.MissingField;
        const bytes: [*]const u8 = @ptrCast(default);
        const size = field.layout.size;
        @memcpy((base + field.layout.offset)[0..size], bytes[0..size]);
    }
}

fn parseBoolToken(source: *Scanner) Error!bool {
    return switch (try source.next()) {
        .true => true,
        .false => false,
        else => error.UnexpectedToken,
    };
}

noinline fn parsePackedBools(
    allocator: Allocator,
    source: *Scanner,
    options: *const Options,
    packed_bools: PackedBools,
    base: [*]u8,
) Error!void {
    if (.object_begin != try source.next()) return error.UnexpectedToken;

    const bytes = base[0..packed_bools.byte_size];
    @memset(bytes, 0);
    const endian = builtin.target.cpu.arch.endian();
    var seen: std.bit_set.Static(max_fields) = .empty;
    const stream = packed_bools.fields;

    while (true) {
        const name_token = try source.nextAllocMax(allocator, .alloc_if_needed, options.std_options.max_value_len.?);
        const field_name = switch (name_token) {
            inline .string, .allocated_string => |slice| slice,
            .object_end => break,
            else => return error.UnexpectedToken,
        };

        var pos: usize = 0;
        var index: usize = 0;
        var matched = false;
        while (pos < stream.len) : (index += 1) {
            const bit_offset: usize = stream[pos];
            const name_len: usize = stream[pos + 2];
            const name = stream[pos + 3 ..][0..name_len];
            pos += 3 + name_len;
            if (!nameEql(name, field_name)) continue;

            freeAllocated(allocator, name_token);
            if (seen.isSet(index)) switch (options.std_options.duplicate_field_behavior) {
                .use_first => {
                    _ = try parseBoolToken(source);
                    matched = true;
                    break;
                },
                .@"error" => return error.DuplicateField,
                .use_last => {},
            };
            const value = try parseBoolToken(source);
            std.mem.writePackedInt(u1, bytes, bit_offset, @intFromBool(value), endian);
            seen.set(index);
            matched = true;
            break;
        }
        if (!matched) {
            freeAllocated(allocator, name_token);
            if (options.std_options.ignore_unknown_fields) {
                try source.skipValue();
            } else {
                return error.UnknownField;
            }
        }
    }

    var pos: usize = 0;
    var index: usize = 0;
    while (pos < stream.len) : (index += 1) {
        const bit_offset: usize = stream[pos];
        const flags = stream[pos + 1];
        const name_len: usize = stream[pos + 2];
        pos += 3 + name_len;
        if (seen.isSet(index)) continue;
        if ((flags & packed_bool_has_default) == 0) return error.MissingField;
        if ((flags & packed_bool_default_true) != 0) {
            std.mem.writePackedInt(u1, bytes, bit_offset, 1, endian);
        }
    }
}

/// Parses one value, handling strings and scalars directly; anything else goes
/// through `parseInto`. Marked `noinline` so `Helpers(?T).parseSome` and loop
/// bodies share one copy instead of repeating it per optional leaf type.
noinline fn parseLeaf(
    allocator: Allocator,
    source: *Scanner,
    options: *const Options,
    desc: *const Desc,
    out: *anyopaque,
) Error!void {
    switch (desc.*) {
        .scalar => |parse| {
            const token = try source.nextAllocMax(allocator, .alloc_if_needed, options.std_options.max_value_len.?);
            defer freeAllocated(allocator, token);
            const slice = switch (token) {
                inline .number, .allocated_number, .string, .allocated_string => |slice| slice,
                else => return error.UnexpectedToken,
            };
            try parse(slice, out);
        },
        .slice => |seq| {
            if (seq.shape.bytes and try source.peekNextTokenType() == .string) {
                // A mutable slice always gets its own copy.
                const when: json.AllocWhen = if (seq.shape.mutable) .alloc_always else options.std_options.allocate.?;
                const slice = switch (try source.nextAllocMax(allocator, when, options.std_options.max_value_len.?)) {
                    inline .string, .allocated_string => |slice| slice,
                    else => unreachable,
                };
                // `[]u8` and `[]const u8` share one layout.
                const value: *[]const u8 = @ptrCast(@alignCast(out));
                value.* = slice;
                return;
            }
            try parseSlice(allocator, source, options, seq, out);
        },
        .optional => |optional| switch (try source.peekNextTokenType()) {
            .null => {
                _ = try source.next();
                optional.set_null(out);
            },
            else => try optional.parse_some(allocator, source, options, optional.child, out),
        },
        else => try parseInto(allocator, source, options, desc, out),
    }
}

fn isLeaf(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .int, .float => true,
        .@"enum" => !std.meta.hasFn(T, "jsonParse"),
        .pointer => |info| info.size == .slice and info.child == u8 and info.sentinel_ptr == null,
        else => false,
    };
}

/// `std.mem.eql` for field names, which are short: up to 16 bytes compare as
/// two overlapping words instead of a byte loop.
inline fn nameEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    const len = a.len;
    if (len >= 8 and len <= 16) {
        return std.mem.readInt(u64, a[0..8], .little) == std.mem.readInt(u64, b[0..8], .little) and
            std.mem.readInt(u64, a[len - 8 ..][0..8], .little) == std.mem.readInt(u64, b[len - 8 ..][0..8], .little);
    }
    if (len >= 4 and len < 8) {
        return std.mem.readInt(u32, a[0..4], .little) == std.mem.readInt(u32, b[0..4], .little) and
            std.mem.readInt(u32, a[len - 4 ..][0..4], .little) == std.mem.readInt(u32, b[len - 4 ..][0..4], .little);
    }
    return std.mem.eql(u8, a, b);
}

fn parseSlice(
    allocator: Allocator,
    source: *Scanner,
    options: *const Options,
    seq: Sequence,
    out: *anyopaque,
) Error!void {
    switch (try source.peekNextTokenType()) {
        .array_begin => {
            // Text reads only from a JSON string (`text_only`).
            if (seq.shape.bytes and options.text_only) return error.UnexpectedToken;
            _ = try source.next();
            var list: RawList = .{ .elem_size = seq.elem_size, .alignment = seq.alignment() };
            while (true) {
                switch (try source.peekNextTokenType()) {
                    .array_end => {
                        _ = try source.next();
                        break;
                    },
                    else => {},
                }
                const item = try list.addOne(allocator);
                try parseLeaf(allocator, source, options, seq.child, item);
            }
            const items = try list.toOwnedSlice(allocator);
            seq.set(out, items.ptr, list.len);
        },
        .string => {
            if (!seq.shape.bytes) return error.UnexpectedToken;
            // A mutable slice always gets its own copy.
            const when: json.AllocWhen = if (seq.shape.mutable) .alloc_always else options.std_options.allocate.?;
            const slice = switch (try source.nextAllocMax(allocator, when, options.std_options.max_value_len.?)) {
                inline .string, .allocated_string => |slice| slice,
                else => unreachable,
            };
            seq.set(out, @constCast(slice.ptr), slice.len);
        },
        else => return error.UnexpectedToken,
    }
}

fn parseArray(
    allocator: Allocator,
    source: *Scanner,
    options: *const Options,
    seq: Sequence,
    base: [*]u8,
) Error!void {
    switch (try source.peekNextTokenType()) {
        .array_begin => {
            if (seq.shape.bytes and options.text_only) return error.UnexpectedToken;
            std.debug.assert(.array_begin == try source.next());
            for (0..seq.shape.len) |i| {
                try parseInto(allocator, source, options, seq.child, base + i * seq.elem_size);
            }
            if (.array_end != try source.next()) return error.UnexpectedToken;
        },
        .string => {
            if (!seq.shape.bytes) return error.UnexpectedToken;
            // Fixed-length string.
            const len = seq.shape.len;
            var i: usize = 0;
            while (true) {
                switch (try source.next()) {
                    .string => |slice| {
                        if (i + slice.len != len) return error.LengthMismatch;
                        @memcpy(base[i..][0..slice.len], slice);
                        break;
                    },
                    .partial_string => |slice| {
                        if (i + slice.len > len) return error.LengthMismatch;
                        @memcpy(base[i..][0..slice.len], slice);
                        i += slice.len;
                    },
                    inline .partial_string_escaped_1,
                    .partial_string_escaped_2,
                    .partial_string_escaped_3,
                    .partial_string_escaped_4,
                    => |arr| {
                        if (i + arr.len > len) return error.LengthMismatch;
                        @memcpy(base[i..][0..arr.len], arr[0..]);
                        i += arr.len;
                    },
                    else => unreachable,
                }
            }
        },
        else => return error.UnexpectedToken,
    }
}

fn parseTagged(
    allocator: Allocator,
    source: *Scanner,
    options: *const Options,
    tagged: Tagged,
    out: *anyopaque,
) Error!void {
    if (.object_begin != try source.next()) return error.UnexpectedToken;

    var name_token: ?Token = try source.nextAllocMax(allocator, .alloc_if_needed, options.std_options.max_value_len.?);
    const field_name = switch (name_token.?) {
        inline .string, .allocated_string => |slice| slice,
        else => return error.UnexpectedToken,
    };

    for (tagged.variants, 0..) |variant, i| {
        if (!std.mem.eql(u8, variant.name, field_name)) continue;
        freeAllocated(allocator, name_token.?);
        name_token = null;
        const payload = tagged.init(out, i);
        if (variant.desc) |desc| {
            try parseInto(allocator, source, options, desc, payload);
        } else {
            // A `void` payload parses from `{}`.
            if (.object_begin != try source.next()) return error.UnexpectedToken;
            if (.object_end != try source.next()) return error.UnexpectedToken;
        }
        break;
    } else {
        return error.UnknownField;
    }

    if (.object_end != try source.next()) return error.UnexpectedToken;
}

/// A growable list of `elem_size`-byte items with a run-time alignment.
const RawList = struct {
    elem_size: usize,
    alignment: Alignment,
    items: [*]u8 = undefined,
    len: usize = 0,
    capacity: usize = 0,

    fn addOne(list: *RawList, allocator: Allocator) Allocator.Error!*anyopaque {
        if (list.len == list.capacity) {
            const capacity = list.capacity +| list.capacity / 2 +| 8;
            const bytes = std.math.mul(usize, capacity, list.elem_size) catch return error.OutOfMemory;
            const grown = allocator.rawAlloc(bytes, list.alignment, @returnAddress()) orelse return error.OutOfMemory;
            if (list.capacity != 0) {
                @memcpy(grown[0 .. list.len * list.elem_size], list.items[0 .. list.len * list.elem_size]);
                allocator.rawFree(list.items[0 .. list.capacity * list.elem_size], list.alignment, @returnAddress());
            }
            list.items = grown;
            list.capacity = capacity;
        }
        const item = list.items + list.len * list.elem_size;
        list.len += 1;
        return item;
    }

    /// Returns exactly `len` items; an empty list returns an empty slice.
    fn toOwnedSlice(list: *RawList, allocator: Allocator) Allocator.Error![]u8 {
        const len = list.len * list.elem_size;
        if (list.capacity == 0) {
            const empty: [*]u8 = @ptrFromInt(list.alignment.toByteUnits());
            return empty[0..0];
        }
        const old = list.items[0 .. list.capacity * list.elem_size];
        if (allocator.rawRemap(old, list.alignment, len, @returnAddress())) |items| {
            return items[0..len];
        }
        const items = allocator.rawAlloc(len, list.alignment, @returnAddress()) orelse return error.OutOfMemory;
        @memcpy(items[0..len], list.items[0..len]);
        allocator.rawFree(old, list.alignment, @returnAddress());
        return items[0..len];
    }
};

fn freeAllocated(allocator: Allocator, token: Token) void {
    switch (token) {
        .allocated_number, .allocated_string => |slice| allocator.free(slice),
        else => {},
    }
}

// The two converters below repeat `std.json`'s private helpers so numbers and
// enum tags parse exactly as they do there.

const IntParseError = error{
    InvalidCharacter,
    InvalidNumber,
    Overflow,
};

const ParsedDecimalInt = struct {
    negative: bool,
    magnitude: u128,
};

/// Parses a decimal number with optional sign, fraction, and exponent into an
/// exact integer magnitude without invoking `f128` software floating point.
fn parseDecimalInt(slice: []const u8, max_pos: u128, max_neg: u128) IntParseError!ParsedDecimalInt {
    if (slice.len == 0) return error.InvalidCharacter;
    var i: usize = 0;
    var negative = false;
    if (slice[0] == '-') {
        negative = true;
        i = 1;
    } else if (slice[0] == '+') {
        i = 1;
    }
    if (i >= slice.len) return error.InvalidCharacter;

    var saw_digit = false;
    var saw_dot = false;
    var just_saw_dot = false;
    var prev_underscore = false;
    var seen_nonzero = false;
    var mag: u128 = 0;
    var mag_overflow = false;
    var frac_digits: i64 = 0;
    var trailing_zeros: i64 = 0;

    while (i < slice.len) : (i += 1) {
        const b = slice[i];
        if (b == 'e' or b == 'E') break;
        if (b == '.') {
            if (saw_dot or prev_underscore) return error.InvalidCharacter;
            saw_dot = true;
            just_saw_dot = true;
            continue;
        }
        if (b == '_') {
            if (!saw_digit or prev_underscore or just_saw_dot) return error.InvalidCharacter;
            prev_underscore = true;
            continue;
        }
        if (b < '0' or b > '9') return error.InvalidCharacter;
        prev_underscore = false;
        just_saw_dot = false;
        saw_digit = true;
        if (saw_dot and frac_digits < 1_000_000_000) {
            frac_digits += 1;
        }
        if (b == '0') {
            if (seen_nonzero and trailing_zeros < 1_000_000_000) {
                trailing_zeros += 1;
            }
        } else {
            if (seen_nonzero and trailing_zeros > 0) {
                if (!mag_overflow) {
                    if (trailing_zeros > 39) {
                        mag_overflow = true;
                    } else {
                        var z: i64 = 0;
                        while (z < trailing_zeros) : (z += 1) {
                            mag = std.math.mul(u128, mag, 10) catch {
                                mag_overflow = true;
                                break;
                            };
                        }
                    }
                }
                trailing_zeros = 0;
            }
            seen_nonzero = true;
            if (!mag_overflow) {
                const shifted = std.math.mul(u128, mag, 10) catch {
                    mag_overflow = true;
                    continue;
                };
                mag = std.math.add(u128, shifted, b - '0') catch {
                    mag_overflow = true;
                    continue;
                };
            }
        }
    }
    if (!saw_digit or prev_underscore) return error.InvalidCharacter;

    var exp: i64 = 0;
    if (i < slice.len) {
        // Consume 'e' or 'E'.
        i += 1;
        if (i >= slice.len) return error.InvalidCharacter;
        var exp_neg = false;
        if (slice[i] == '-') {
            exp_neg = true;
            i += 1;
        } else if (slice[i] == '+') {
            i += 1;
        }
        if (i >= slice.len) return error.InvalidCharacter;
        var exp_digits = false;
        var exp_prev_underscore = false;
        var exp_mag: i64 = 0;
        const exp_cap: i64 = 1_000_000_000;
        while (i < slice.len) : (i += 1) {
            const b = slice[i];
            if (b == '_') {
                if (!exp_digits or exp_prev_underscore) return error.InvalidCharacter;
                exp_prev_underscore = true;
                continue;
            }
            if (b < '0' or b > '9') return error.InvalidCharacter;
            exp_prev_underscore = false;
            exp_digits = true;
            if (exp_mag < exp_cap) {
                exp_mag = @min(exp_cap, exp_mag * 10 + (b - '0'));
            }
        }
        if (!exp_digits or exp_prev_underscore) return error.InvalidCharacter;
        exp = if (exp_neg) -exp_mag else exp_mag;
    }

    if (!seen_nonzero) return .{ .negative = false, .magnitude = 0 };

    const scale: i128 = @as(i128, trailing_zeros) - @as(i128, frac_digits) + @as(i128, exp);
    if (scale < 0) return error.InvalidNumber;
    if (negative and max_neg == 0) return error.Overflow;
    if (mag_overflow) return error.Overflow;

    const limit: u128 = if (negative) max_neg else max_pos;
    if (mag > limit) return error.Overflow;
    if (scale > 39) return error.Overflow;
    var s: i128 = 0;
    while (s < scale) : (s += 1) {
        mag = std.math.mul(u128, mag, 10) catch return error.Overflow;
        if (mag > limit) return error.Overflow;
    }
    return .{ .negative = negative, .magnitude = mag };
}

fn floatToInt(comptime T: type, f: f64) error{ InvalidNumber, Overflow }!T {
    if (std.math.isNan(f)) return error.InvalidNumber;
    if (std.math.isInf(f)) return error.Overflow;
    if (@round(f) != f) return error.InvalidNumber;
    const info = @typeInfo(T).int;
    if (info.bits == 0) {
        return if (f == 0) 0 else error.Overflow;
    }
    const max_exclusive: f64 = comptime if (info.signedness == .unsigned)
        std.math.ldexp(@as(f64, 1.0), info.bits)
    else
        std.math.ldexp(@as(f64, 1.0), info.bits - 1);
    const min_inclusive: f64 = comptime if (info.signedness == .unsigned)
        0.0
    else
        -std.math.ldexp(@as(f64, 1.0), info.bits - 1);
    if (f < min_inclusive or f >= max_exclusive) return error.Overflow;
    return @intFromFloat(f);
}

fn sliceToInt(comptime T: type, slice: []const u8) IntParseError!T {
    if (json.isNumberFormattedLikeAnInteger(slice))
        return std.fmt.parseInt(T, slice, 10);
    const info = @typeInfo(T).int;
    const max_pos: u128 = @intCast(std.math.maxInt(T));
    const max_neg: u128 = if (info.signedness == .unsigned or info.bits == 0)
        0
    else
        @as(u128, 1) << @intCast(info.bits - 1);
    const parsed = parseDecimalInt(slice, max_pos, max_neg) catch |err| switch (err) {
        error.InvalidCharacter => {
            const float = std.fmt.parseFloat(f64, slice) catch return error.InvalidCharacter;
            return floatToInt(T, float);
        },
        else => return err,
    };
    if (info.bits == 0) {
        if (parsed.magnitude != 0) return error.Overflow;
        return 0;
    }
    if (info.signedness == .unsigned) return @intCast(parsed.magnitude);
    if (!parsed.negative) return @intCast(parsed.magnitude);
    if (parsed.magnitude == max_neg) return std.math.minInt(T);
    return -@as(T, @intCast(parsed.magnitude));
}

fn sliceToEnum(comptime T: type, slice: []const u8) !T {
    // Check for a named value.
    if (std.meta.stringToEnum(T, slice)) |value| return value;
    // Check for a numeric value.
    if (!json.isNumberFormattedLikeAnInteger(slice)) return error.InvalidEnumTag;
    const n = std.fmt.parseInt(@typeInfo(T).@"enum".tag_type, slice, 10) catch return error.InvalidEnumTag;
    return std.enums.fromInt(T, n) orelse return error.InvalidEnumTag;
}

// Tests: every case runs through both `std.json` and this module, which must
// agree on the value or on the error.

const testing = std.testing;

const TestColor = enum(u8) { red, green, blue = 7 };

const TestInner = struct {
    a: i32,
    b: ?f64 = null,
    color: TestColor = .red,
};

const TestChoice = union(enum) {
    none: void,
    num: u16,
    text: []const u8,
    inner: TestInner,
};

/// Parses through its own method, which calls back into `std.json`.
const TestCustom = struct {
    doubled: i64,

    pub fn jsonParse(allocator: Allocator, source: anytype, options: json.ParseOptions) !TestCustom {
        const raw = try json.innerParse(i64, allocator, source, options);
        return .{ .doubled = raw * 2 };
    }
};

const TestDoc = struct {
    id: u64,
    name: []const u8,
    flag: bool = false,
    ratio: f32 = 1.5,
    small: i8 = -1,
    wide: i128 = 0,
    items: []const TestInner = &.{},
    tags: []const []const u8 = &.{},
    fixed: [3]u8 = .{ 1, 2, 3 },
    code: [4]u8 = "abcd".*,
    maybe: ?TestInner = null,
    boxed: ?*const TestInner = null,
    choice: TestChoice = .none,
    bytes: []u8 = &.{},
    nested: []const []const i64 = &.{},
    custom: ?TestCustom = null,
    pair: [2]TestColor = .{ .red, .blue },
    note: ?[]const u8 = null,
    inner_note: ?TestNoted = null,
    flags: TestFlags = .{},
    point: struct { i32, ?bool } = .{ 0, null },
    zstr: [:0]const u8 = "",
};

const TestFlags = packed struct(u8) {
    read: bool = false,
    write: bool = false,
    rest: u6 = 0,
};

/// An optional slice, whose null state lives in its pointer, at a nonzero
/// offset inside an optional struct.
const TestNoted = struct {
    first: bool = false,
    second: bool = false,
    text: ?[]const u8 = null,
};

const test_documents = [_][]const u8{
    // Valid documents.
    \\{"id":1,"name":"a"}
    ,
    \\{"id":18446744073709551615,"name":"max","flag":true,"ratio":0.25,"small":-128,"wide":-170141183460469231731687303715884105728}
    ,
    \\{"name":"order","id":2,"items":[{"a":1},{"a":-2,"b":3.5,"color":"green"},{"a":3,"color":7}]}
    ,
    \\{"id":3,"name":"tags","tags":["x","","y\n\u00e9\ud83d\ude00"],"nested":[[],[1,2],[-3]]}
    ,
    \\{"id":4,"name":"fixed","fixed":[9,8,7],"code":"wxyz","pair":["blue",0]}
    ,
    \\{"id":5,"name":"escaped code","code":"\u00e9\u00e9"}
    ,
    \\{"id":6,"name":"opt","maybe":{"a":5},"boxed":{"a":6,"b":null},"choice":{"inner":{"a":7}}}
    ,
    \\{"id":7,"name":"choices","choice":{"none":{}}}
    ,
    \\{"id":8,"name":"choice num","choice":{"num":"65535"}}
    ,
    \\{"id":9,"name":"choice text","choice":{"text":"hi"},"bytes":"mutable\tcopy"}
    ,
    \\{"id":10,"name":"bytes as array","bytes":[104,105],"custom":21}
    ,
    \\{"id":"11","name":"numbers as strings","small":"12","ratio":"2.5"}
    ,
    \\{"id":1.2e1,"name":"float ints","small":-1.0e2,"wide":3.0}
    ,
    \\{"id":13,"name":"maybe null","maybe":null,"boxed":null,"custom":null}
    ,
    \\  {"id":14,"name":"whitespace"}  
    ,
    \\{"id":15,"name":"enum numbers","items":[{"a":0,"color":"7"},{"a":0,"color":1}]}
    ,
    \\{"id":16,"name":"notes","note":"n","inner_note":{"first":true,"text":"t"}}
    ,
    \\{"id":17,"name":"std shapes","flags":{"write":true,"rest":3},"point":[-4,true],"zstr":"z"}
    ,
    // Invalid documents.
    "",
    "null",
    "[]",
    "{}",
    \\{"name":"missing id"}
    ,
    \\{"id":1}
    ,
    \\{"id":1,"name":"a","extra":{"deep":[1,{"x":null}]}}
    ,
    \\{"id":1,"name":"a","id":2}
    ,
    \\{"id":1,"name":"a","maybe":{"a":1},"maybe":{"a":2}}
    ,
    \\{"id":1,"name":"a","maybe":{"a":1},"maybe":{"a":"bad"}}
    ,
    \\{"id":-1,"name":"negative unsigned"}
    ,
    \\{"id":18446744073709551616,"name":"overflow"}
    ,
    \\{"id":1,"name":"a","small":128}
    ,
    \\{"id":1,"name":"a","small":-129.0}
    ,
    \\{"id":1.5,"name":"fraction"}
    ,
    \\{"id":1e400,"name":"huge"}
    ,
    \\{"id":"x","name":"word"}
    ,
    \\{"id":"1_000","name":"underscore"}
    ,
    \\{"id":"+5","name":"plus"}
    ,
    \\{"id":"0x10","name":"hex"}
    ,
    \\{"id":1,"name":"a","ratio":"nan?"}
    ,
    \\{"id":1,"name":"a","ratio":true}
    ,
    \\{"id":1,"name":"a","flag":1}
    ,
    \\{"id":1,"name":"a","flag":"true"}
    ,
    \\{"id":1,"name":7}
    ,
    \\{"id":1,"name":null}
    ,
    \\{"id":1,"name":"a","items":[{"a":1,"color":"purple"}]}
    ,
    \\{"id":1,"name":"a","items":[{"a":1,"color":3}]}
    ,
    \\{"id":1,"name":"a","items":[{"a":1,"color":"07"}]}
    ,
    \\{"id":1,"name":"a","items":{"a":1}}
    ,
    \\{"id":1,"name":"a","fixed":[1,2]}
    ,
    \\{"id":1,"name":"a","fixed":[1,2,3,4]}
    ,
    \\{"id":1,"name":"a","fixed":"abc"}
    ,
    \\{"id":1,"name":"a","code":"abc"}
    ,
    \\{"id":1,"name":"a","code":"abcde"}
    ,
    \\{"id":1,"name":"a","code":"\u00e9\u00e9\u00e9"}
    ,
    \\{"id":1,"name":"a","code":[1,2,3,4]}
    ,
    \\{"id":1,"name":"a","tags":"x"}
    ,
    \\{"id":1,"name":"a","nested":[[1],["x"]]}
    ,
    \\{"id":1,"name":"a","choice":{}}
    ,
    \\{"id":1,"name":"a","choice":{"none":null}}
    ,
    \\{"id":1,"name":"a","choice":{"none":{"x":1}}}
    ,
    \\{"id":1,"name":"a","choice":{"num":1,"text":"x"}}
    ,
    \\{"id":1,"name":"a","choice":{"other":1}}
    ,
    \\{"id":1,"name":"a","choice":"none"}
    ,
    \\{"id":1,"name":"a","custom":"x"}
    ,
    \\{"id":1,"name":"a","pair":["red"]}
    ,
    \\{"id":1,"name":"a"} trailing
    ,
    \\{"id":1,"name":"a"}{}
    ,
    \\{"id":1,"name":"a",}
    ,
    \\{"id":1,"name":"a"
    ,
    \\{"id":1 "name":"a"}
    ,
    \\{"id":01,"name":"a"}
    ,
    \\{id:1}
    ,
    \\{"id":1,"name":"\x"}
    ,
    \\{"id":1,"name":"\ud800"}
};

const test_options = [_]json.ParseOptions{
    .{},
    .{ .ignore_unknown_fields = true },
    .{ .duplicate_field_behavior = .use_first },
    .{ .duplicate_field_behavior = .use_last, .ignore_unknown_fields = true },
    .{ .allocate = .alloc_always },
    .{ .max_value_len = 3 },
};

fn expectSameParse(comptime T: type, input: []const u8, options: json.ParseOptions) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const expected = json.parseFromSliceLeaky(T, arena, input, options);
    const actual = parseFromSliceLeaky(T, arena, input, options);
    // On a mismatch, `std.testing` reports both outcomes.
    if (expected) |expected_value| {
        const actual_value = actual catch |err| {
            // `std.json` uses `f128` (~34 decimal digits) for float-to-int
            // coercion and silently drops fractional digits beyond that width
            // (for example `-1701411834604692317316873037158841.05728`).
            if (err == error.InvalidNumber and hasLongFractionalNumber(input)) return;
            return testing.expectEqual(@as(anyerror!void, {}), @as(anyerror!void, err));
        };
        try testing.expectEqualDeep(expected_value, actual_value);
    } else |expected_err| {
        if (actual) |_| {
            return testing.expectEqual(@as(anyerror!void, expected_err), @as(anyerror!void, {}));
        } else |actual_err| {
            try testing.expectEqual(@as(anyerror, expected_err), @as(anyerror, actual_err));
        }
    }
}

fn hasLongFractionalNumber(input: []const u8) bool {
    var i: usize = 0;
    while (i < input.len) : (i += 1) {
        if (input[i] < '0' or input[i] > '9') continue;
        var int_digits: usize = 0;
        while (i < input.len and input[i] >= '0' and input[i] <= '9') : (i += 1) int_digits += 1;
        if (i < input.len and input[i] == '.') {
            i += 1;
            var has_nonzero_frac = false;
            while (i < input.len and input[i] >= '0' and input[i] <= '9') : (i += 1) {
                if (input[i] != '0') has_nonzero_frac = true;
            }
            if (int_digits >= 34 and has_nonzero_frac) return true;
        }
    }
    return false;
}

test "text_only reads text only from a JSON string, at any depth, and parses the rest as the drop-ins do" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Inner = struct { name: []const u8, code: [2]u8 = "ab".*, counts: []const u16 = &.{} };
    const Wire = struct { id: []const u8, note: ?[]const u8 = null, tags: []const []const u8 = &.{}, inner: ?Inner = null, mutable: []u8 = &.{} };
    // Text as JSON strings, and numbers where the type holds numbers.
    const good = "{\"id\":\"x\",\"note\":\"n\",\"tags\":[\"t\"],\"inner\":{\"name\":\"y\",\"code\":\"cd\",\"counts\":[1,2]},\"mutable\":\"m\"}";
    const read = try text_only.parseFromSliceLeaky(Wire, a, good, .{});
    const plain = try parseFromSliceLeaky(Wire, a, good, .{});
    try std.testing.expectEqualStrings(plain.inner.?.name, read.inner.?.name);
    try std.testing.expectEqualSlices(u16, &.{ 1, 2 }, read.inner.?.counts);
    try std.testing.expectEqualStrings("cd", &read.inner.?.code);
    // An array of numbers in each byte slice or array, even of bytes that
    // are UTF-8: the drop-ins take it as bytes, and `text_only` refuses it.
    for ([_][]const u8{
        "{\"id\":[27,91,50,74]}",
        "{\"id\":\"x\",\"note\":[110]}",
        "{\"id\":\"x\",\"tags\":[[116]]}",
        "{\"id\":\"x\",\"inner\":{\"name\":[121]}}",
        "{\"id\":\"x\",\"inner\":{\"name\":\"y\",\"code\":[99,100]}}",
        "{\"id\":\"x\",\"mutable\":[109]}",
    }) |raw| {
        _ = try parseFromSliceLeaky(Wire, a, raw, .{});
        try std.testing.expectError(error.UnexpectedToken, text_only.parseFromSliceLeaky(Wire, a, raw, .{}));
        try expectParseError(error.UnexpectedToken, text_only.parseFromSlice(Wire, std.testing.allocator, raw, .{}));
    }
}

test "text_only reaches an inner parse, a duplicate field it skips, and a union's payload" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const resolved: json.ParseOptions = .{ .allocate = .alloc_always, .max_value_len = 1024 };
    // `innerParse`, as a type's own `jsonParse` calls it.
    const Inner = struct { name: []const u8 };
    var good = Scanner.initCompleteInput(a, "{\"name\":\"x\"}");
    try std.testing.expectEqualStrings("x", (try text_only.innerParse(Inner, a, &good, resolved)).name);
    var bytes = Scanner.initCompleteInput(a, "{\"name\":[120]}");
    try std.testing.expectError(error.UnexpectedToken, text_only.innerParse(Inner, a, &bytes, resolved));
    // A repeated field under `.use_first` is still parsed and type checked,
    // so its text reads only from a JSON string too.
    const first: json.ParseOptions = .{ .duplicate_field_behavior = .use_first };
    try std.testing.expectEqualStrings("x", (try parseFromSliceLeaky(Inner, a, "{\"name\":\"x\",\"name\":[121]}", first)).name);
    try std.testing.expectError(error.UnexpectedToken, text_only.parseFromSliceLeaky(Inner, a, "{\"name\":\"x\",\"name\":[121]}", first));
    try std.testing.expectEqualStrings("x", (try text_only.parseFromSliceLeaky(Inner, a, "{\"name\":\"x\",\"name\":\"y\"}", first)).name);
    // A tagged union's payload.
    const Choice = union(enum) { name: []const u8, count: u32 };
    try std.testing.expectEqualStrings("x", (try text_only.parseFromSliceLeaky(Choice, a, "{\"name\":\"x\"}", .{})).name);
    try std.testing.expectEqual(@as(u32, 3), (try text_only.parseFromSliceLeaky(Choice, a, "{\"count\":3}", .{})).count);
    _ = try parseFromSliceLeaky(Choice, a, "{\"name\":[120]}", .{});
    try std.testing.expectError(error.UnexpectedToken, text_only.parseFromSliceLeaky(Choice, a, "{\"name\":[120]}", .{}));
}

test "Text reads only a JSON string, at any depth, and writes one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("a\"b", (try parseFromSliceLeaky(Text, a, " \"a\\\"b\" ", .{})).text);
    // Bytes that are not UTF-8, a terminal's escape sequence, and values
    // that are no text at all.
    for ([_][]const u8{ "[255]", "[27,91,50,74]", "7", "null", "{}" }) |raw| {
        try std.testing.expectError(error.UnexpectedToken, parseFromSliceLeaky(Text, a, raw, .{}));
        try std.testing.expectError(error.UnexpectedToken, json.parseFromSliceLeaky(Text, a, raw, .{}));
    }
    // In a list, an object's field, and a map's value.
    const Wire = struct { names: []const Text, map: json.ArrayHashMap(Text) };
    try std.testing.expectError(error.UnexpectedToken, parseFromSliceLeaky(Wire, a, "{\"names\":[[72,105]],\"map\":{}}", .{}));
    try std.testing.expectError(error.UnexpectedToken, parseFromSliceLeaky(Wire, a, "{\"names\":[],\"map\":{\"k\":[72,105]}}", .{}));
    const wire = try parseFromSliceLeaky(Wire, a, "{\"names\":[\"x\"],\"map\":{\"k\":\"v\"}}", .{});
    try std.testing.expectEqualStrings("v", wire.map.map.get("k").?.text);
    var out: std.Io.Writer.Allocating = .init(a);
    try json.Stringify.value(wire, .{}, &out.writer);
    try std.testing.expectEqualStrings("{\"names\":[\"x\"],\"map\":{\"k\":\"v\"}}", out.written());
}

test "every document parses to the same value or error as std.json" {
    for (test_options) |options| {
        for (test_documents) |input| try expectSameParse(TestDoc, input, options);
    }
}

const TestNames = struct {
    a: u8 = 0,
    ab: u8 = 0,
    abc: u8 = 0,
    abcd: u8 = 0,
    abcde: u8 = 0,
    abcdXfg: u8 = 0,
    abcdYfg: u8 = 0,
    abcdefgh: u8 = 0,
    abcdefghXjklmno: u8 = 0,
    abcdefghYjklmno: u8 = 0,
    abcdefghijklmnopq: u8 = 0,
    abcdefghijklmnopr: u8 = 0,
};

test "keys in any order, repeated, or unknown match std.json" {
    // Names of every length class, pairs that differ in one middle byte, and
    // keys out of declaration order, which the parser tries first.
    const inputs = [_][]const u8{
        \\{"a":1,"ab":2,"abc":3,"abcd":4,"abcde":5,"abcdXfg":6,"abcdYfg":7,"abcdefgh":8,"abcdefghXjklmno":9,"abcdefghYjklmno":10,"abcdefghijklmnopq":11,"abcdefghijklmnopr":12}
        ,
        \\{"abcdefghijklmnopr":12,"abcdefghijklmnopq":11,"abcdefghYjklmno":10,"abcdefghXjklmno":9,"abcdefgh":8,"abcdYfg":7,"abcdXfg":6,"abcde":5,"abcd":4,"abc":3,"ab":2,"a":1}
        ,
        \\{"abcdYfg":7,"a":1,"abcdefghYjklmno":10,"ab":2,"abcdXfg":6,"abcdefghijklmnopr":12}
        ,
        \\{"a":1,"a":2,"ab":3,"a":4}
        ,
        \\{"abcdXfg":1,"abcdYfg":2,"abcdXfg":3}
        ,
        \\{"a":1,"abcdZfg":2,"ab":3}
        ,
        \\{"abcdefghZjklmno":1,"abcdefghXjklmno":2}
        ,
        \\{"abcdefghijklmnops":1,"abcdefghijklmnopq":2}
        ,
        \\{"Abcd":1,"abcd":2,"abcdf":3,"b":4}
        ,
        \\{"abcdefghijklmnopr":1}
        ,
        \\{}
        ,
        \\{"ab\u0063":1,"abc":2}
        ,
    };
    for (test_options) |options| {
        for (inputs) |input| try expectSameParse(TestNames, input, options);
    }
}

const TestLeaves = struct {
    count: ?u64 = null,
    ratio: ?f64 = null,
    label: ?[]const u8 = null,
    owned: []u8 = &.{},
    color: ?TestColor = null,
    list: []const []const u8 = &.{},
};

test "strings, numbers, and optionals parsed inline match std.json" {
    const inputs = [_][]const u8{
        \\{"count":7,"ratio":0.5,"label":"x","owned":"mutable","color":"blue","list":["a","b"]}
        ,
        \\{"count":null,"ratio":null,"label":null,"color":null}
        ,
        \\{"count":"7","ratio":"1e3","label":"esc\"aped\u00e9","owned":"\n"}
        ,
        \\{"count":-1}
        ,
        \\{"count":1.5}
        ,
        \\{"count":18446744073709551616}
        ,
        \\{"label":5}
        ,
        \\{"owned":[104,105]}
        ,
        \\{"color":7,"list":[]}
        ,
        \\{"list":["a",null]}
        ,
    };
    for (test_options) |options| {
        for (inputs) |input| try expectSameParse(TestLeaves, input, options);
    }
}

test "scalars, slices, and unions at the top level match std.json" {
    const inputs = [_][]const u8{ "5", "-5", "5.0", "\"5\"", "true", "null", "[1,2]", "\"text\"", "{\"num\":3}", "[]", "\"red\"", "2" };
    for (inputs) |input| {
        try expectSameParse(u8, input, .{});
        try expectSameParse(?i64, input, .{});
        try expectSameParse(f64, input, .{});
        try expectSameParse(bool, input, .{});
        try expectSameParse([]const u8, input, .{});
        try expectSameParse([]const ?u16, input, .{});
        try expectSameParse(TestChoice, input, .{});
        try expectSameParse(TestColor, input, .{});
        try expectSameParse([2]i8, input, .{});
        try expectSameParse(*const u32, input, .{});
    }
}

test "mutated documents parse to the same value or error as std.json" {
    var prng: std.Random.DefaultPrng = .init(0x6a736f6e);
    const random = prng.random();
    const alphabet = "{}[]\",:-.0123456789eEabnrtlu\\ ";
    var buf: [512]u8 = undefined;
    for (0..4000) |_| {
        const seed = test_documents[random.uintLessThan(usize, 18)];
        var len = @min(seed.len, buf.len - 8);
        @memcpy(buf[0..len], seed[0..len]);
        for (0..random.uintLessThan(usize, 3) + 1) |_| {
            const at = random.uintLessThan(usize, len + 1);
            switch (random.uintLessThan(u8, 3)) {
                0 => if (at < len) {
                    @memmove(buf[at .. len - 1], buf[at + 1 .. len]);
                    len -= 1;
                },
                1 => {
                    @memmove(buf[at + 1 .. len + 1], buf[at..len]);
                    buf[at] = alphabet[random.uintLessThan(usize, alphabet.len)];
                    len += 1;
                },
                else => if (at < len) {
                    buf[at] = alphabet[random.uintLessThan(usize, alphabet.len)];
                },
            }
        }
        const options = test_options[random.uintLessThan(usize, test_options.len)];
        try expectSameParse(TestDoc, buf[0..len], options);
    }
}

/// Fails unless `result`, a parse, is the error `expected`. A parse that
/// succeeds is freed before the test fails, so the failure is not hidden in
/// a leak report.
fn expectParseError(expected: anyerror, result: anytype) !void {
    if (result) |parsed| {
        parsed.deinit();
        return error.TestExpectedError;
    } else |err| try std.testing.expectEqual(expected, err);
}

test "parseFromSlice frees everything on success and on failure" {
    const ok = try parseFromSlice(TestDoc, testing.allocator, test_documents[2], .{});
    defer ok.deinit();
    try testing.expectEqual(@as(usize, 3), ok.value.items.len);
    try testing.expectEqual(TestColor.green, ok.value.items[1].color);

    try expectParseError(error.MissingField, parseFromSlice(TestDoc, testing.allocator, "{\"id\":1}", .{}));
    // A parse that succeeds where an error should be fails, and is freed.
    try testing.expectError(error.TestExpectedError, expectParseError(error.MissingField, parseFromSlice(TestDoc, testing.allocator, test_documents[2], .{})));
    try expectParseError(error.UnexpectedToken, parseFromSlice(TestDoc, testing.allocator, "{\"id\":1,\"name\":\"a\",\"items\":[{\"a\":1},7]}", .{}));
}

test "table entries stay small" {
    // Each field and type costs read-only data in the binary.
    try testing.expectEqual(@as(usize, 24), @sizeOf(Field));
    try testing.expect(@sizeOf(Desc) <= 32);
}

test "json integer parsing handles boundary, exponent, negative zero, and huge inputs without f128 rounding" {
    // Exact parity with std.json across boundary and scientific-notation inputs.
    const parity_cases = [_][]const u8{
        "0",
        "-0",
        "0.0",
        "-0.0",
        "0e0",
        "-0e0",
        "0e999999",
        "-0.0e-999999",
        "0.000000e+50000",
        "1e0",
        "1e2",
        "1e5",
        "1.5e1",
        "1.500e1",
        "1.5",
        "-1.5",
        "0.001e3",
        "0.001e2",
        "1000e-3",
        "1000e-4",
        "1e-5",
        "1e999999",
        "-1e999999",
        "-1.0",
        "255.0",
        "256.0",
        "-128.0",
        "-129.0",
        "127.0",
        "128.0",
        "65535.0",
        "65536.0",
        "-32768.0",
        "-32769.0",
        "4294967295.0",
        "4294967296.0",
        "-2147483648.0",
        "-2147483649.0",
        "18446744073709551615.0",
        "18446744073709551616.0",
        "-9223372036854775808.0",
        "-9223372036854775809.0",
        "9223372036854775807.0",
        "9223372036854775808.0",
        "1.8446744073709551615e19",
        "1.8446744073709551616e19",
        "-9.223372036854775808e18",
        "-9.223372036854775809e18",
        "\"1e2\"",
        "\"-0.0\"",
        "\"+1\"",
        "\"+1.0\"",
        "\"1.\"",
        "\".0\"",
        "\"1_000.0\"",
        "\"inf\"",
        "\"nan\"",
        "\"0x1p4\"",
        "\" 1.0\"",
        "\"\"",
        "\"-\"",
        "\"+\"",
        "\".\"",
        "\"1e\"",
        "\"1e+\"",
        "\"1e-\"",
        "\"1..0\"",
        "\"_1.0\"",
        "\"1_.0\"",
        "\"1._0\"",
        "\"1.0_\"",
        "\"1e_1\"",
        "\"1e1_\"",
        "\"0x10\"",
        "\"0X1p4\"",
        "\"0x1.0p4\"",
        "\"0x1.8p1\"",
        "\"0x1e0\"",
        "\"inf\"",
        "\"-inf\"",
        "\"nan\"",
        "\"infinity\"",
        "\"+5\"",
        "\"1_000\"",
        "\"1_000.0\"",
    };
    inline for (.{ u8, i8, u16, i16, u32, i32, u64, i64 }) |T| {
        for (parity_cases) |input| {
            try expectSameParse(T, input, .{});
        }
    }

    // Exact decimal cases where f128 previously rounded/underflowed silently.
    try expectParseError(error.InvalidNumber, parseFromSlice(u8, testing.allocator, "1e-5000", .{}));
    try expectParseError(error.InvalidNumber, parseFromSlice(i64, testing.allocator, "1.00000000000000000000000000000000000001", .{}));
    const max_i128 = try parseFromSlice(i128, testing.allocator, "170141183460469231731687303715884105727.0", .{});
    defer max_i128.deinit();
    try testing.expectEqual(std.math.maxInt(i128), max_i128.value);
    const min_i128 = try parseFromSlice(i128, testing.allocator, "-170141183460469231731687303715884105728.0", .{});
    defer min_i128.deinit();
    try testing.expectEqual(std.math.minInt(i128), min_i128.value);
    const max_u128 = try parseFromSlice(u128, testing.allocator, "340282366920938463463374607431768211455.0", .{});
    defer max_u128.deinit();
    try testing.expectEqual(std.math.maxInt(u128), max_u128.value);
    try expectParseError(error.Overflow, parseFromSlice(u128, testing.allocator, "340282366920938463463374607431768211456.0", .{}));
}

test "differential fuzzed corpus matches std.json on integer numbers and stringified numbers" {
    var prng: std.Random.DefaultPrng = .init(0x696e74313238);
    const random = prng.random();
    var buf: [128]u8 = undefined;
    for (0..3000) |_| {
        var len: usize = 0;
        const as_string = random.boolean();
        if (as_string) {
            buf[len] = '"';
            len += 1;
        }
        if (random.uintLessThan(u8, 3) == 0) {
            buf[len] = '-';
            len += 1;
        } else if (as_string and random.uintLessThan(u8, 6) == 0) {
            buf[len] = '+';
            len += 1;
        }
        const int_digits = random.uintLessThan(usize, 22) + 1;
        for (0..int_digits) |idx| {
            const d: u8 = if (idx == 0 and int_digits > 1 and !as_string)
                '1' + random.uintLessThan(u8, 9)
            else
                '0' + random.uintLessThan(u8, 10);
            buf[len] = d;
            len += 1;
        }
        if (random.boolean()) {
            buf[len] = '.';
            len += 1;
            const frac_digits = random.uintLessThan(usize, 8) + 1;
            for (0..frac_digits) |_| {
                buf[len] = if (random.uintLessThan(u8, 3) == 0)
                    '0'
                else
                    '0' + random.uintLessThan(u8, 10);
                len += 1;
            }
        }
        if (random.boolean()) {
            buf[len] = if (random.boolean()) 'e' else 'E';
            len += 1;
            switch (random.uintLessThan(u8, 3)) {
                0 => {
                    buf[len] = '+';
                    len += 1;
                },
                1 => {
                    buf[len] = '-';
                    len += 1;
                },
                else => {},
            }
            const exp_val = random.uintLessThan(u32, 40);
            var exp_w: std.Io.Writer = .fixed(buf[len..]);
            exp_w.print("{d}", .{exp_val}) catch unreachable;
            len += exp_w.end;
        }
        if (as_string) {
            buf[len] = '"';
            len += 1;
        }
        const slice = buf[0..len];
        inline for (.{ u8, i8, u16, i16, u32, i32, u64, i64 }) |T| {
            try expectSameParse(T, slice, .{});
        }
    }
}

test "parseFromValueLeaky matches std.json on scalars, structs, optionals, and slices" {
    const Sample = struct {
        count: u64 = 0,
        delta: ?i32 = null,
        flag: bool = false,
        color: TestColor = .red,
        name: []const u8,
        tags: []const u16 = &.{},
    };
    const docs = [_][]const u8{
        "{\"name\":\"ok\"}",
        "{\"name\":\"ok\",\"count\":18446744073709551615,\"delta\":-42,\"flag\":true,\"color\":\"blue\",\"tags\":[1,2,3]}",
        "{\"name\":\"exp\",\"count\":1.5e2,\"delta\":\"-0.0\",\"tags\":[\"1e1\",2.0]}",
        "{\"name\":\"bad-int\",\"count\":1.5}",
        "{\"name\":\"overflow\",\"count\":-1}",
        "{\"name\":\"unknown\",\"extra\":1}",
        "{}",
    };
    for (docs) |doc| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const tree = try json.parseFromSliceLeaky(json.Value, arena, doc, .{});
        for ([_]json.ParseOptions{ .{}, .{ .ignore_unknown_fields = true } }) |opts| {
            const expected = json.parseFromValueLeaky(Sample, arena, tree, opts);
            const actual = parseFromValueLeaky(Sample, arena, tree, opts);
            if (expected) |ev| {
                const av = try actual;
                try testing.expectEqualDeep(ev, av);
            } else |ee| {
                try testing.expectError(ee, actual);
            }
        }
    }

    // Values at 2^64 (u64) and 2^63 (i64) round up in f64 and must return
    // error.Overflow rather than panicking in @intFromFloat.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectError(error.Overflow, parseFromValueLeaky(u64, arena, .{ .float = 18446744073709551616.0 }, .{}));
    try testing.expectError(error.Overflow, parseFromValueLeaky(u64, arena, .{ .float = 18446744073709551615.0 }, .{}));
    try testing.expectError(error.Overflow, parseFromValueLeaky(i64, arena, .{ .float = 9223372036854775808.0 }, .{}));
    try testing.expectError(error.Overflow, parseFromValueLeaky(i64, arena, .{ .float = 9223372036854775807.0 }, .{}));
    try testing.expectEqual(std.math.minInt(i64), try parseFromValueLeaky(i64, arena, .{ .float = -9223372036854775808.0 }, .{}));
    try testing.expectEqual(@as(u64, 0), try parseFromValueLeaky(u64, arena, .{ .float = -0.0 }, .{}));
    try testing.expectError(error.InvalidNumber, parseFromValueLeaky(u64, arena, .{ .float = std.math.nan(f64) }, .{}));
    try testing.expectError(error.Overflow, parseFromValueLeaky(u64, arena, .{ .float = std.math.inf(f64) }, .{}));
    try testing.expectError(error.Overflow, parseFromValueLeaky(i64, arena, .{ .float = -std.math.inf(f64) }, .{}));
}

test "packed struct of bools matches std.json without parseWithStd" {
    const Controls = packed struct {
        read: bool = false,
        screen: bool = false,
        write: bool = false,
        wait: bool = false,
        monitor: bool = false,
        inspect: bool = false,
        list: bool = false,
        resize: bool = false,
        signal: bool = false,
        close: bool = false,
    };
    const Mixed = packed struct {
        req: bool,
        def_true: bool = true,
        def_false: bool = false,
    };
    const Single = packed struct {
        only: bool = true,
    };
    const Wide = packed struct {
        b0: bool = false,
        b1: bool = true,
        b2: bool = false,
        b3: bool = false,
        b4: bool = false,
        b5: bool = false,
        b6: bool = false,
        b7: bool = true,
        b8: bool = true,
        b9: bool = false,
        b10: bool = false,
        b11: bool = false,
        b12: bool = false,
        b13: bool = false,
        b14: bool = false,
        b15: bool = true,
        b16: bool = true,
    };
    const Holder = struct {
        controls: Controls = .{},
        maybe: ?Controls = null,
        list: []const Controls = &.{},
    };
    const CustomPacked = packed struct {
        flag: bool = false,

        pub fn jsonParse(alloc: Allocator, source: anytype, options: json.ParseOptions) !@This() {
            const raw = try json.innerParse(bool, alloc, source, options);
            return .{ .flag = !raw };
        }
    };

    try testing.expect(describe(Controls).* == .packed_bools);
    try testing.expect(describe(Mixed).* == .packed_bools);
    try testing.expect(describe(Single).* == .packed_bools);
    try testing.expect(describe(Wide).* == .packed_bools);
    try testing.expect(describe(CustomPacked).* == .custom);
    try testing.expect(describe(TestFlags).* == .custom);

    const control_docs = [_][]const u8{
        "{}",
        "{\"read\":true,\"close\":true}",
        "{\"read\":true,\"screen\":true,\"write\":true,\"wait\":true,\"monitor\":true,\"inspect\":true,\"list\":true,\"resize\":true,\"signal\":true,\"close\":true}",
        "{\"\\u0072ead\":true,\"signal\":false}",
        "{\"read\":true,\"extra\":123}",
        "{\"read\":true,\"\\u0065xtra\":{\"nested\":[1,2]}}",
        "{\"read\":true,\"read\":false}",
        "{\"read\":false,\"\\u0072ead\":true}",
        "{\"read\":true,\"read\":1}",
        "{\"read\":1}",
        "{\"read\":0}",
        "{\"read\":\"true\"}",
        "{\"read\":null}",
        "[]",
        "true",
    };
    for (control_docs) |doc| {
        for (test_options) |opts| {
            try expectSameParse(Controls, doc, opts);
        }
    }

    const mixed_docs = [_][]const u8{
        "{}",
        "{\"req\":false}",
        "{\"req\":true,\"def_true\":false,\"def_false\":true}",
        "{\"def_true\":false}",
        "{\"req\":true,\"req\":false}",
        "{\"req\":true,\"req\":\"bad\"}",
        "{\"req\":true,\"unknown\":true}",
        "{\"unknown\":true}",
    };
    for (mixed_docs) |doc| {
        for (test_options) |opts| {
            try expectSameParse(Mixed, doc, opts);
        }
    }

    for ([_][]const u8{ "{}", "{\"only\":false}", "{\"only\":true}" }) |doc| {
        try expectSameParse(Single, doc, .{});
    }

    for ([_][]const u8{
        "{}",
        "{\"b0\":true,\"b7\":false,\"b8\":false,\"b15\":false,\"b16\":false}",
        "{\"b16\":true,\"b1\":false,\"b10\":true}",
    }) |doc| {
        try expectSameParse(Wide, doc, .{});
    }

    for ([_][]const u8{
        "{}",
        "{\"controls\":{\"read\":true,\"close\":true},\"maybe\":{\"write\":true},\"list\":[{},{\"resize\":true}]}",
        "{\"maybe\":null}",
        "{\"maybe\":{\"bad\":true}}",
    }) |doc| {
        try expectSameParse(Holder, doc, .{});
        try expectSameParse(Holder, doc, .{ .ignore_unknown_fields = true });
    }

    const custom_parsed = try parseFromSlice(CustomPacked, testing.allocator, "false", .{});
    defer custom_parsed.deinit();
    try testing.expect(custom_parsed.value.flag);
}
