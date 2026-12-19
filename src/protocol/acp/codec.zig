//! The one JSON walker for every ACP v1 type: it reads and writes a value as the type's `shape.Type` table says.

const std = @import("std");
const shape = @import("shape.zig");
const jsonrpc_codec = @import("../jsonrpc_codec.zig");

const Allocator = std.mem.Allocator;
const Type = shape.Type;
const Field = shape.Field;
const Object = shape.Object;
const Choice = shape.Choice;
const RequestId = jsonrpc_codec.RequestId;

comptime {
    // An `opt_enumeration` field is written through `?u8` (shape.zig).
    const Probe = enum(u8) { a, b };
    std.debug.assert(@sizeOf(?Probe) == @sizeOf(?u8));
    std.debug.assert(@alignOf(?Probe) == @alignOf(?u8));
}

pub const DecodeError = error{
    /// A required member is missing.
    MissingField,
    /// A member holds a JSON value of another type.
    WrongType,
    /// A string names no member of an enum, or a tag names no variant.
    UnknownTag,
    /// No variant of a choice without a discriminator decodes.
    NoVariant,
    /// A number does not fit its field.
    OutOfRange,
    /// A JSON value nests past `jsonrpc_codec.max_value_depth`, which
    /// std.json cannot write back.
    TooDeep,
    OutOfMemory,
};

pub const EncodeError = std.Io.Writer.Error || error{
    /// A NaN or infinite number, which JSON cannot hold.
    InvalidNumber,
    /// A JSON value nests past `jsonrpc_codec.max_value_depth`.
    TooDeep,
};

/// Fills `out`, a value of the Zig type that `t` describes, from `value`.
/// Strings and JSON values in `out` borrow from `value`; lists, pointers and
/// the members an `other` variant keeps are allocated in `arena`. Use the
/// arena that owns `value`, and free both together.
pub fn decode(arena: Allocator, t: *const Type, out: *anyopaque, value: std.json.Value) DecodeError!void {
    const dest: [*]u8 = @ptrCast(out);
    @memcpy(dest[0..t.size], zeroBytes(t));
    try decodeValue(arena, t, dest, value, false);
}

/// Writes `in`, a value of the Zig type that `t` describes, as compact JSON.
pub fn encode(t: *const Type, in: *const anyopaque, w: *std.Io.Writer) EncodeError!void {
    try encodeValue(t, @ptrCast(in), w);
}

fn zeroBytes(t: *const Type) []const u8 {
    const bytes: [*]const u8 = @ptrCast(t.zero);
    return bytes[0..t.size];
}

/// Room for `count` values of `t`, each set to `t`'s zero value.
fn allocValues(arena: Allocator, t: *const Type, count: usize) DecodeError![*]u8 {
    const total = std.math.mul(usize, t.size, count) catch return error.OutOfMemory;
    // A type without bytes, such as shape.Empty, needs no room: its zero
    // value's address serves, and nothing is ever written there.
    if (total == 0) return @ptrCast(@constCast(t.zero));
    const bytes = arena.rawAlloc(total, .fromByteUnits(t.alignment), @returnAddress()) orelse return error.OutOfMemory;
    for (0..count) |index| @memcpy(bytes[index * t.size ..][0..t.size], zeroBytes(t));
    return bytes;
}

fn decodeValue(arena: Allocator, t: *const Type, dest: [*]u8, value: std.json.Value, skip_bad_items: bool) DecodeError!void {
    switch (t.kind) {
        .string => @as(*[]const u8, @ptrCast(@alignCast(dest))).* = try readString(value),
        .opt_string => @as(*?[]const u8, @ptrCast(@alignCast(dest))).* = if (value == .null) null else try readString(value),
        .boolean => @as(*bool, @ptrCast(@alignCast(dest))).* = try readBool(value),
        .opt_boolean => @as(*?bool, @ptrCast(@alignCast(dest))).* = if (value == .null) null else try readBool(value),
        .uint16 => @as(*u16, @ptrCast(@alignCast(dest))).* = std.math.cast(u16, try readInteger(value)) orelse return error.OutOfRange,
        .uint32 => @as(*u32, @ptrCast(@alignCast(dest))).* = std.math.cast(u32, try readInteger(value)) orelse return error.OutOfRange,
        .opt_uint32 => @as(*?u32, @ptrCast(@alignCast(dest))).* = if (value == .null) null else std.math.cast(u32, try readInteger(value)) orelse return error.OutOfRange,
        .uint64 => @as(*u64, @ptrCast(@alignCast(dest))).* = std.math.cast(u64, try readInteger(value)) orelse return error.OutOfRange,
        .opt_uint64 => @as(*?u64, @ptrCast(@alignCast(dest))).* = if (value == .null) null else std.math.cast(u64, try readInteger(value)) orelse return error.OutOfRange,
        .opt_int64 => @as(*?i64, @ptrCast(@alignCast(dest))).* = if (value == .null) null else std.math.cast(i64, try readInteger(value)) orelse return error.OutOfRange,
        .float64 => @as(*f64, @ptrCast(@alignCast(dest))).* = try readFloat(value),
        .opt_float64 => @as(*?f64, @ptrCast(@alignCast(dest))).* = if (value == .null) null else try readFloat(value),
        .json => {
            if (jsonrpc_codec.exceedsValueDepth(value)) return error.TooDeep;
            @as(*?std.json.Value, @ptrCast(@alignCast(dest))).* = value;
        },
        .request_id => @as(*RequestId, @ptrCast(@alignCast(dest))).* = RequestId.fromJson(value) orelse return error.WrongType,
        .enumeration => @as(*u8, @ptrCast(@alignCast(dest))).* = try readName(t.names, value),
        .opt_enumeration => @as(*?u8, @ptrCast(@alignCast(dest))).* = if (value == .null) null else try readName(t.names, value),
        .object => {
            if (value != .object) return error.WrongType;
            try decodeObject(arena, t.object.?, dest, value.object);
        },
        .optional => {
            if (value == .null) {
                @as(*?*const anyopaque, @ptrCast(@alignCast(dest))).* = null;
                return;
            }
            const item = t.item.?;
            const bytes = try allocValues(arena, item, 1);
            try decodeValue(arena, item, bytes, value, false);
            @as(*?*const anyopaque, @ptrCast(@alignCast(dest))).* = bytes;
        },
        .list, .opt_list => {
            if (t.kind == .opt_list and value == .null) {
                @as(*?[]const u8, @ptrCast(@alignCast(dest))).* = null;
                return;
            }
            if (value != .array) return error.WrongType;
            const item = t.item.?;
            const items = value.array.items;
            const bytes = try allocValues(arena, item, items.len);
            var count: usize = 0;
            for (items) |element| {
                decodeValue(arena, item, bytes + count * item.size, element, false) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        if (!skip_bad_items) return err;
                        @memcpy((bytes + count * item.size)[0..item.size], zeroBytes(item));
                        continue;
                    },
                };
                count += 1;
            }
            storeSlice(t.kind == .opt_list, dest, bytes, count);
        },
        .map, .opt_map => {
            if (t.kind == .opt_map and value == .null) {
                @as(*?[]const u8, @ptrCast(@alignCast(dest))).* = null;
                return;
            }
            if (value != .object) return error.WrongType;
            const entry = t.item.?;
            const key_field = entry.object.?.fields[0];
            const value_field = entry.object.?.fields[1];
            const bytes = try allocValues(arena, entry, value.object.count());
            for (value.object.keys(), value.object.values(), 0..) |key, member, index| {
                const slot = bytes + index * entry.size;
                @as(*[]const u8, @ptrCast(@alignCast(slot + key_field.offset))).* = key;
                try decodeValue(arena, value_field.type, slot + value_field.offset, member, false);
            }
            storeSlice(t.kind == .opt_map, dest, bytes, value.object.count());
        },
        .choice => try decodeChoice(arena, t.choice.?, dest, value, &.{}),
    }
}

/// Stores `count` values at `bytes` in the slice field at `dest`. A slice of
/// any element type is a pointer and a length, so it is written as `[]u8`
/// with the length counted in elements.
fn storeSlice(optional: bool, dest: [*]u8, bytes: [*]u8, count: usize) void {
    if (optional) {
        @as(*?[]u8, @ptrCast(@alignCast(dest))).* = bytes[0..count];
    } else {
        @as(*[]u8, @ptrCast(@alignCast(dest))).* = bytes[0..count];
    }
}

fn decodeObject(arena: Allocator, object: *const Object, dest: [*]u8, members: std.json.ObjectMap) DecodeError!void {
    for (object.fields) |*field| {
        const member = members.get(field.name) orelse {
            if (field.required) return error.MissingField;
            continue;
        };
        if (member == .null and field.null_is_zero) continue;
        const slot = dest + field.offset;
        decodeValue(arena, field.type, slot, member, field.skip_bad_items) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                if (!field.lenient) return err;
                @memcpy(slot[0..field.type.size], zeroBytes(field.type));
            },
        };
    }
    if (object.flatten) |flatten| {
        try decodeChoice(arena, flatten.choice, dest + flatten.offset, .{ .object = members }, object.fields);
    }
}

/// Decodes the choice at `dest` from `value`. `own_fields` are the fields of
/// the object the choice is flattened into, which an `other` variant does not
/// keep again.
fn decodeChoice(arena: Allocator, choice: *const Choice, dest: [*]u8, value: std.json.Value, own_fields: []const Field) DecodeError!void {
    const index = if (choice.discriminator) |name| index: {
        if (value != .object) return error.WrongType;
        const picked = try pickVariant(choice, value.object.get(name));
        if (picked == choice.variants.len) {
            try storeOther(arena, choice, dest, value.object, own_fields);
            return;
        }
        break :index picked;
    } else {
        for (choice.variants, 0..) |variant, index| {
            const bytes = try allocValues(arena, variant.type, 1);
            decodeValue(arena, variant.type, bytes, value, false) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            storeVariant(choice, dest, index, bytes);
            return;
        }
        return error.NoVariant;
    };
    const variant = choice.variants[index];
    const bytes = try allocValues(arena, variant.type, 1);
    try decodeValue(arena, variant.type, bytes, value, false);
    storeVariant(choice, dest, index, bytes);
}

/// The index of the variant that `tag` names; `choice.variants.len` stands
/// for `other`. An unknown or missing tag falls to `other` when the choice has
/// it, else to the variant without a tag.
fn pickVariant(choice: *const Choice, tag: ?std.json.Value) DecodeError!usize {
    if (tag) |found| {
        if (found != .string) return error.WrongType;
        for (choice.variants, 0..) |variant, index| {
            const name = variant.tag orelse continue;
            if (std.mem.eql(u8, name, found.string)) return index;
        }
        if (choice.has_other) return choice.variants.len;
    }
    for (choice.variants, 0..) |variant, index| {
        if (variant.tag == null) return index;
    }
    return if (tag == null) error.MissingField else error.UnknownTag;
}

fn storeVariant(choice: *const Choice, dest: [*]u8, index: usize, bytes: [*]u8) void {
    @as(*u8, @ptrCast(@alignCast(dest + choice.kind_offset))).* = @intCast(index);
    @as(**const anyopaque, @ptrCast(@alignCast(dest + choice.value_offset))).* = bytes;
}

fn storeOther(arena: Allocator, choice: *const Choice, dest: [*]u8, members: std.json.ObjectMap, own_fields: []const Field) DecodeError!void {
    var kept: std.json.ObjectMap = .empty;
    for (members.keys(), members.values()) |key, member| {
        if (isOwnField(own_fields, key)) continue;
        try kept.put(arena, key, member);
    }
    const bytes = try arena.create(std.json.Value);
    bytes.* = .{ .object = kept };
    if (jsonrpc_codec.exceedsValueDepth(bytes.*)) return error.TooDeep;
    storeVariant(choice, dest, choice.variants.len, @ptrCast(bytes));
}

fn isOwnField(fields: []const Field, name: []const u8) bool {
    for (fields) |field| {
        if (std.mem.eql(u8, field.name, name)) return true;
    }
    return false;
}

fn readString(value: std.json.Value) DecodeError![]const u8 {
    return if (value == .string) value.string else error.WrongType;
}

fn readBool(value: std.json.Value) DecodeError!bool {
    return if (value == .bool) value.bool else error.WrongType;
}

/// Reads a JSON integer. std.json keeps one past i64 as a number string.
fn readInteger(value: std.json.Value) DecodeError!i128 {
    return switch (value) {
        .integer => |number| number,
        .number_string => |text| std.fmt.parseInt(i128, text, 10) catch |err| switch (err) {
            error.Overflow => error.OutOfRange,
            error.InvalidCharacter => error.WrongType,
        },
        else => error.WrongType,
    };
}

/// Reads a JSON number. std.json keeps one past f64, such as 1e999, as a
/// number string, which reads as infinite and `encode` cannot write back.
fn readFloat(value: std.json.Value) DecodeError!f64 {
    if (value == .number_string) {
        const number = std.fmt.parseFloat(f64, value.number_string) catch return error.WrongType;
        if (!std.math.isFinite(number)) return error.OutOfRange;
    }
    return switch (value) {
        .float => |number| number,
        .integer => |number| @floatFromInt(number),
        .number_string => |text| std.fmt.parseFloat(f64, text) catch error.WrongType,
        else => error.WrongType,
    };
}

fn readName(names: []const []const u8, value: std.json.Value) DecodeError!u8 {
    const text = try readString(value);
    for (names, 0..) |name, index| {
        if (std.mem.eql(u8, name, text)) return @intCast(index);
    }
    return error.UnknownTag;
}

fn encodeValue(t: *const Type, src: [*]const u8, w: *std.Io.Writer) EncodeError!void {
    switch (t.kind) {
        .string => try jsonrpc_codec.writeJsonStr(@as(*const []const u8, @ptrCast(@alignCast(src))).*, w),
        .opt_string => try writeOrNull(@as(*const ?[]const u8, @ptrCast(@alignCast(src))).*, w),
        .boolean => try w.writeAll(if (@as(*const bool, @ptrCast(@alignCast(src))).*) "true" else "false"),
        .opt_boolean => if (@as(*const ?bool, @ptrCast(@alignCast(src))).*) |flag| try w.writeAll(if (flag) "true" else "false") else try w.writeAll("null"),
        .uint16 => try w.print("{d}", .{@as(*const u16, @ptrCast(@alignCast(src))).*}),
        .uint32 => try w.print("{d}", .{@as(*const u32, @ptrCast(@alignCast(src))).*}),
        .opt_uint32 => if (@as(*const ?u32, @ptrCast(@alignCast(src))).*) |number| try w.print("{d}", .{number}) else try w.writeAll("null"),
        .uint64 => try w.print("{d}", .{@as(*const u64, @ptrCast(@alignCast(src))).*}),
        .opt_uint64 => if (@as(*const ?u64, @ptrCast(@alignCast(src))).*) |number| try w.print("{d}", .{number}) else try w.writeAll("null"),
        .opt_int64 => if (@as(*const ?i64, @ptrCast(@alignCast(src))).*) |number| try w.print("{d}", .{number}) else try w.writeAll("null"),
        .float64 => try writeFloat(@as(*const f64, @ptrCast(@alignCast(src))).*, w),
        .opt_float64 => if (@as(*const ?f64, @ptrCast(@alignCast(src))).*) |number| try writeFloat(number, w) else try w.writeAll("null"),
        .json => if (@as(*const ?std.json.Value, @ptrCast(@alignCast(src))).*) |value| try writeJson(value, w) else try w.writeAll("null"),
        .request_id => try jsonrpc_codec.writeId(w, @as(*const RequestId, @ptrCast(@alignCast(src))).*),
        .enumeration => try jsonrpc_codec.writeJsonStr(t.names[@as(*const u8, @ptrCast(@alignCast(src))).*], w),
        .opt_enumeration => if (@as(*const ?u8, @ptrCast(@alignCast(src))).*) |index| try jsonrpc_codec.writeJsonStr(t.names[index], w) else try w.writeAll("null"),
        .object => {
            try w.writeByte('{');
            var first = true;
            try encodeMembers(t.object.?, src, w, &first);
            try w.writeByte('}');
        },
        .optional => {
            const pointer = @as(*const ?*const anyopaque, @ptrCast(@alignCast(src))).* orelse return w.writeAll("null");
            try encodeValue(t.item.?, @ptrCast(pointer), w);
        },
        .list, .opt_list => {
            const bytes = readSlice(t.kind == .opt_list, src) orelse return w.writeAll("null");
            const item = t.item.?;
            try w.writeByte('[');
            for (0..bytes.len) |index| {
                if (index > 0) try w.writeByte(',');
                try encodeValue(item, bytes.ptr + index * item.size, w);
            }
            try w.writeByte(']');
        },
        .map, .opt_map => {
            const bytes = readSlice(t.kind == .opt_map, src) orelse return w.writeAll("null");
            const entry = t.item.?;
            const key_field = entry.object.?.fields[0];
            const value_field = entry.object.?.fields[1];
            try w.writeByte('{');
            for (0..bytes.len) |index| {
                const slot = bytes.ptr + index * entry.size;
                if (index > 0) try w.writeByte(',');
                try jsonrpc_codec.writeJsonStr(@as(*const []const u8, @ptrCast(@alignCast(slot + key_field.offset))).*, w);
                try w.writeByte(':');
                try encodeValue(value_field.type, slot + value_field.offset, w);
            }
            try w.writeByte('}');
        },
        .choice => {
            const choice = t.choice.?;
            const index = @as(*const u8, @ptrCast(@alignCast(src + choice.kind_offset))).*;
            const payload: [*]const u8 = @ptrCast(@as(*const *const anyopaque, @ptrCast(@alignCast(src + choice.value_offset))).*);
            if (index == choice.variants.len) return writeJson(@as(*const std.json.Value, @ptrCast(@alignCast(payload))).*, w);
            const variant = choice.variants[index];
            if (variant.type.kind != .object) return encodeValue(variant.type, payload, w);
            try w.writeByte('{');
            var first = true;
            try encodeChoiceMembers(choice, src, w, &first);
            try w.writeByte('}');
        },
    }
}

/// The slice field at `src`, with its length in elements; null for an
/// absent optional slice.
fn readSlice(optional: bool, src: [*]const u8) ?[]const u8 {
    return if (optional) @as(*const ?[]const u8, @ptrCast(@alignCast(src))).* else @as(*const []const u8, @ptrCast(@alignCast(src))).*;
}

fn encodeMembers(object: *const Object, src: [*]const u8, w: *std.Io.Writer, first: *bool) EncodeError!void {
    for (object.fields) |field| {
        const slot = src + field.offset;
        if (isAbsent(field.type, slot)) continue;
        try writeMemberName(field.name, w, first);
        try encodeValue(field.type, slot, w);
    }
    if (object.flatten) |flatten| try encodeChoiceMembers(flatten.choice, src + flatten.offset, w, first);
}

/// Writes the members of the choice at `src` into the JSON object being
/// written: the tag, then the variant's own members.
fn encodeChoiceMembers(choice: *const Choice, src: [*]const u8, w: *std.Io.Writer, first: *bool) EncodeError!void {
    const index = @as(*const u8, @ptrCast(@alignCast(src + choice.kind_offset))).*;
    const payload: [*]const u8 = @ptrCast(@as(*const *const anyopaque, @ptrCast(@alignCast(src + choice.value_offset))).*);
    if (index == choice.variants.len) {
        const kept = @as(*const std.json.Value, @ptrCast(@alignCast(payload))).*;
        if (kept != .object) return;
        for (kept.object.keys(), kept.object.values()) |key, member| {
            try writeMemberName(key, w, first);
            try writeJson(member, w);
        }
        return;
    }
    const variant = choice.variants[index];
    if (choice.discriminator) |name| {
        if (variant.tag) |tag| {
            try writeMemberName(name, w, first);
            try jsonrpc_codec.writeJsonStr(tag, w);
        }
    }
    try encodeMembers(variant.type.object.?, payload, w, first);
}

fn writeMemberName(name: []const u8, w: *std.Io.Writer, first: *bool) EncodeError!void {
    if (!first.*) try w.writeByte(',');
    first.* = false;
    try jsonrpc_codec.writeJsonStr(name, w);
    try w.writeByte(':');
}

/// An optional field that holds nothing, which `encode` leaves out.
fn isAbsent(t: *const Type, src: [*]const u8) bool {
    return switch (t.kind) {
        .opt_string, .opt_list, .opt_map => @as(*const ?[]const u8, @ptrCast(@alignCast(src))).* == null,
        .opt_boolean => @as(*const ?bool, @ptrCast(@alignCast(src))).* == null,
        .opt_uint32 => @as(*const ?u32, @ptrCast(@alignCast(src))).* == null,
        .opt_uint64 => @as(*const ?u64, @ptrCast(@alignCast(src))).* == null,
        .opt_int64 => @as(*const ?i64, @ptrCast(@alignCast(src))).* == null,
        .opt_float64 => @as(*const ?f64, @ptrCast(@alignCast(src))).* == null,
        .json => @as(*const ?std.json.Value, @ptrCast(@alignCast(src))).* == null,
        .opt_enumeration => @as(*const ?u8, @ptrCast(@alignCast(src))).* == null,
        .optional => @as(*const ?*const anyopaque, @ptrCast(@alignCast(src))).* == null,
        .string, .boolean, .uint16, .uint32, .uint64, .float64, .request_id, .enumeration, .object, .list, .map, .choice => false,
    };
}

fn writeOrNull(text: ?[]const u8, w: *std.Io.Writer) EncodeError!void {
    if (text) |found| return jsonrpc_codec.writeJsonStr(found, w);
    try w.writeAll("null");
}

fn writeFloat(number: f64, w: *std.Io.Writer) EncodeError!void {
    if (!std.math.isFinite(number)) return error.InvalidNumber;
    try w.print("{d}", .{number});
}

/// std.json's writer holds `jsonrpc_codec.max_value_depth` levels and stops
/// the program past them, so a deeper value is refused first.
fn writeJson(value: std.json.Value, w: *std.Io.Writer) EncodeError!void {
    if (jsonrpc_codec.exceedsValueDepth(value)) return error.TooDeep;
    try std.json.Stringify.value(value, .{}, w);
}

const types = @import("types.zig");

/// Parses `text` and decodes it as `t` into `out`, in `arena`.
fn decodeText(arena: Allocator, t: *const Type, out: *anyopaque, text: []const u8) DecodeError!void {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return error.WrongType;
    try decode(arena, t, out, value);
}

fn encodeAlloc(arena: Allocator, t: *const Type, in: *const anyopaque) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try encode(t, in, &out.writer);
    return out.written();
}

test "decode refuses a missing required member, a wrong type, an unknown name and a number out of range" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prompt: types.PromptResponse = undefined;
    try std.testing.expectError(error.MissingField, decodeText(arena, types.PromptResponse.table, &prompt, "{}"));
    try std.testing.expectError(error.WrongType, decodeText(arena, types.PromptResponse.table, &prompt, "{\"stopReason\":1}"));
    try std.testing.expectError(error.UnknownTag, decodeText(arena, types.PromptResponse.table, &prompt, "{\"stopReason\":\"later\"}"));
    try std.testing.expectError(error.WrongType, decodeText(arena, types.PromptResponse.table, &prompt, "[]"));
    var initialize: types.InitializeRequest = undefined;
    try std.testing.expectError(error.OutOfRange, decodeText(arena, types.InitializeRequest.table, &initialize, "{\"protocolVersion\":65536}"));
    try std.testing.expectError(error.OutOfRange, decodeText(arena, types.InitializeRequest.table, &initialize, "{\"protocolVersion\":-1}"));
    try decodeText(arena, types.InitializeRequest.table, &initialize, "{\"protocolVersion\":65535}");
    try std.testing.expectEqual(@as(u16, 65535), initialize.protocol_version);
    try std.testing.expect(!initialize.client_capabilities.terminal);
    // std.json keeps a number past f64 as text, which would read as infinite.
    var cost: types.Cost = undefined;
    try std.testing.expectError(error.OutOfRange, decodeText(arena, types.Cost.table, &cost, "{\"amount\":1e999,\"currency\":\"USD\"}"));
    try std.testing.expectError(error.OutOfRange, decodeText(arena, types.Cost.table, &cost, "{\"amount\":-1e999,\"currency\":\"USD\"}"));
    try decodeText(arena, types.Cost.table, &cost, "{\"amount\":18446744073709551616,\"currency\":\"USD\"}");
    try std.testing.expectEqual(@as(f64, 18446744073709551616), cost.amount);
}

test "a member the schema decodes leniently falls back to its zero value, and a bad list item is skipped" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var update: types.ToolCallUpdate = undefined;
    try decodeText(arena, types.ToolCallUpdate.table, &update,
        \\{"toolCallId":"t1","kind":5,"status":"completed","locations":[{"path":"/a"},{"line":3},{"path":"/b","line":7}]}
    );
    try std.testing.expect(update.kind == null);
    try std.testing.expectEqual(types.ToolCallStatus.completed, update.status.?);
    const locations = update.locations.?;
    try std.testing.expectEqual(@as(usize, 2), locations.len);
    try std.testing.expectEqualStrings("/a", locations[0].path);
    try std.testing.expectEqualStrings("/b", locations[1].path);
    try std.testing.expectEqual(@as(u32, 7), locations[1].line.?);
    // `loadSession` is lenient: a string there leaves it false.
    var response: types.InitializeResponse = undefined;
    try decodeText(arena, types.InitializeResponse.table, &response, "{\"protocolVersion\":1,\"agentCapabilities\":{\"loadSession\":\"yes\"}}");
    try std.testing.expect(!response.agent_capabilities.load_session);
    // `additionalDirectories` reads null as its zero value.
    var new_session: types.NewSessionRequest = undefined;
    try decodeText(arena, types.NewSessionRequest.table, &new_session, "{\"cwd\":\"/w\",\"additionalDirectories\":null,\"mcpServers\":[]}");
    try std.testing.expect(new_session.additional_directories == null);
}

test "a choice picks its variant by tag, falls back to its untagged variant, and keeps an unknown tag as other" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var server: types.McpServer = undefined;
    try decodeText(arena, types.McpServer.table, &server, "{\"type\":\"sse\",\"name\":\"n\",\"url\":\"u\",\"headers\":[]}");
    try std.testing.expectEqual(types.McpServer.Kind.sse, server.kind);
    // stdio has no tag in ACP v1, so a server without one, or with a tag no
    // variant has, is stdio.
    try decodeText(arena, types.McpServer.table, &server, "{\"type\":\"stdio\",\"name\":\"n\",\"command\":\"c\",\"args\":[],\"env\":[]}");
    try std.testing.expectEqual(types.McpServer.Kind.stdio, server.kind);
    try std.testing.expectEqualStrings("c", server.value.stdio.command);
    try std.testing.expectEqualStrings(
        "{\"name\":\"n\",\"command\":\"c\",\"args\":[],\"env\":[]}",
        try encodeAlloc(arena, types.McpServer.table, &server),
    );
    var block: types.ContentBlock = undefined;
    try std.testing.expectError(error.UnknownTag, decodeText(arena, types.ContentBlock.table, &block, "{\"type\":\"video\"}"));
    try std.testing.expectError(error.MissingField, decodeText(arena, types.ContentBlock.table, &block, "{\"text\":\"t\"}"));
    var resource: types.EmbeddedResourceResource = undefined;
    try std.testing.expectError(error.NoVariant, decodeText(arena, types.EmbeddedResourceResource.table, &resource, "{\"uri\":\"u\"}"));
    try decodeText(arena, types.EmbeddedResourceResource.table, &resource, "{\"blob\":\"AA==\",\"uri\":\"u\"}");
    try std.testing.expectEqual(types.EmbeddedResourceResource.Kind.blob_resource_contents, resource.kind);
    var answer: types.CreateElicitationResponse = undefined;
    try decodeText(arena, types.CreateElicitationResponse.table, &answer, "{\"_meta\":{\"a\":1},\"action\":\"later\",\"until\":5}");
    try std.testing.expectEqual(types.CreateElicitationResponse.Variant.Kind.other, answer.variant.kind);
    try std.testing.expectEqualStrings(
        "{\"_meta\":{\"a\":1},\"action\":\"later\",\"until\":5}",
        try encodeAlloc(arena, types.CreateElicitationResponse.table, &answer),
    );
}

test "a JSON member nested past the depth limit is refused on decode and on encode, and one at the limit round-trips" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const limit = jsonrpc_codec.max_value_depth;
    for ([_]usize{ limit, limit + 1 }) |levels| {
        const nested = try arena.alloc(u8, 2 * levels);
        @memset(nested[0..levels], '[');
        @memset(nested[levels..], ']');
        const deep = try std.json.parseFromSliceLeaky(std.json.Value, arena, nested, .{});
        // `_meta` is lenient, so a member past the limit is dropped.
        const text = try arena.print("{{\"stopReason\":\"end_turn\",\"_meta\":{s}}}", .{nested});
        var response: types.PromptResponse = undefined;
        try decodeText(arena, types.PromptResponse.table, &response, text);
        try std.testing.expectEqual(levels == limit, response.meta != null);
        if (levels == limit) try std.testing.expectEqualStrings(text, try encodeAlloc(arena, types.PromptResponse.table, &response));
        // A value built in Zig is refused, never written.
        const built: types.PromptResponse = .{ .meta = deep };
        var out: std.Io.Writer.Allocating = .init(arena);
        const written = encode(types.PromptResponse.table, &built, &out.writer);
        if (levels == limit) try written else try std.testing.expectError(error.TooDeep, written);
        // An unknown variant keeps its members in one more object.
        const other_text = try arena.print("{{\"action\":\"later\",\"x\":{s}}}", .{nested[1 .. nested.len - 1]});
        var answer: types.CreateElicitationResponse = undefined;
        const decoded = decodeText(arena, types.CreateElicitationResponse.table, &answer, other_text);
        if (levels == limit) try decoded else try std.testing.expectError(error.TooDeep, decoded);
    }
}

test "encode refuses a number JSON cannot hold" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const cost: types.Cost = .{ .amount = std.math.nan(f64), .currency = "USD" };
    try std.testing.expectError(error.InvalidNumber, encode(types.Cost.table, &cost, &out.writer));
}

test "decode returns OutOfMemory at every failing allocation and never crashes" {
    const text =
        \\{"sessionId":"s","update":{"sessionUpdate":"tool_call","toolCallId":"t","title":"x","content":[{"type":"content","content":{"type":"text","text":"a"}}],"locations":[{"path":"/p"}]}}
    ;
    var parse_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer parse_arena.deinit();
    const value = try std.json.parseFromSliceLeaky(std.json.Value, parse_arena.allocator(), text, .{});
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        var failing = std.testing.FailingAllocator.init(arena_state.allocator(), .{ .fail_index = fail_index });
        var notification: types.SessionNotification = undefined;
        decode(failing.allocator(), types.SessionNotification.table, &notification, value) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        try std.testing.expectEqualStrings("t", notification.update.value.tool_call.tool_call_id);
        break;
    }
    try std.testing.expect(fail_index > 0);
}
