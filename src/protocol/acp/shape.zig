//! The tables that describe each ACP v1 type to the one JSON walker in `codec.zig`.
//!
//! A table is data, so a new type adds bytes only for its table, never a new
//! copy of the decode or encode code. `types.zig` holds one table for each
//! type, written by `scripts/gen_acp_types.py` from `spec/acp/v1/schema.json`.

const std = @import("std");
const jsonrpc_codec = @import("../jsonrpc_codec.zig");

/// How a value is held in memory. Each kind has exactly one Zig field type,
/// named beside it, so the walker reads and writes a field through that type.
pub const Kind = enum(u8) {
    /// `[]const u8`
    string,
    /// `?[]const u8`
    opt_string,
    /// `bool`
    boolean,
    /// `?bool`
    opt_boolean,
    /// `u16`
    uint16,
    /// `u32`
    uint32,
    /// `?u32`
    opt_uint32,
    /// `u64`
    uint64,
    /// `?u64`
    opt_uint64,
    /// `?i64`
    opt_int64,
    /// `f64`
    float64,
    /// `?f64`
    opt_float64,
    /// `?std.json.Value`: any JSON value, kept as it came; null when absent.
    json,
    /// `jsonrpc_codec.RequestId`
    request_id,
    /// An `enum(u8)` whose members are `names`, in order.
    enumeration,
    /// `?E` for an `enum(u8)` E whose members are `names`.
    opt_enumeration,
    /// A struct held by value, described by `object`.
    object,
    /// `?*const T`, where `item` describes T.
    optional,
    /// `[]const T`, where `item` describes T.
    list,
    /// `?[]const T`, where `item` describes T.
    opt_list,
    /// `[]const E`, the members of a JSON object in order, where `item`
    /// describes the entry struct E: its first field is the key, its second
    /// the value.
    map,
    /// `?[]const E`, like `map`.
    opt_map,
    /// A struct held by value with a `kind` enum and a `value` extern union
    /// of pointers, described by `choice`.
    choice,
};

pub const Type = struct {
    kind: Kind,
    /// `@sizeOf` and `@alignOf` of the Zig type, for lists and pointers.
    size: u32,
    alignment: u16,
    /// A value of the Zig type that a new value starts from.
    zero: *const anyopaque,
    names: []const []const u8 = &.{},
    object: ?*const Object = null,
    item: ?*const Type = null,
    choice: ?*const Choice = null,
};

pub const Field = struct {
    /// The JSON member name.
    name: []const u8,
    offset: u32,
    type: *const Type,
    required: bool = false,
    /// A value of the wrong shape leaves the field at its zero value
    /// (`x-deserialize-default-on-error` in the schema).
    lenient: bool = false,
    /// A list item of the wrong shape is skipped
    /// (`x-deserialize-skip-invalid-items`).
    skip_bad_items: bool = false,
    /// A JSON null leaves the field at its zero value
    /// (`x-deserialize-default-on-null`).
    null_is_zero: bool = false,
};

pub const Object = struct {
    fields: []const Field,
    /// A choice whose members sit in this object's own JSON object, after
    /// the fields (an `anyOf` or `oneOf` beside `properties`).
    flatten: ?Flatten = null,
};

pub const Flatten = struct {
    offset: u32,
    choice: *const Choice,
};

/// One of several shapes. A tagged choice names the shape in its
/// `discriminator` member; a variant without a tag is the default when that
/// member is missing or names no variant. A choice with no discriminator
/// tries its variants in order and takes the first that decodes.
pub const Choice = struct {
    discriminator: ?[]const u8 = null,
    variants: []const Variant,
    /// A last `other` variant keeps an unknown tag's members as a JSON object.
    has_other: bool = false,
    /// Offsets of `kind` (an `enum(u8)` whose members are the variants, then
    /// `other`) and `value` (an extern union of one pointer per variant).
    kind_offset: u32,
    value_offset: u32,
};

pub const Variant = struct {
    tag: ?[]const u8 = null,
    type: *const Type,
};

/// The payload of a variant that adds no members, such as
/// `RequestPermissionOutcome`'s `cancelled`.
pub const Empty = struct {
    pub const zero: Empty = .{};
};

pub const empty_object: Object = .{ .fields = &.{} };

pub const empty: Type = .{
    .kind = .object,
    .size = @sizeOf(Empty),
    .alignment = @alignOf(Empty),
    .zero = &Empty.zero,
    .object = &empty_object,
};

const zero_string: []const u8 = "";
const zero_opt_string: ?[]const u8 = null;
const zero_boolean: bool = false;
const zero_opt_boolean: ?bool = null;
const zero_uint16: u16 = 0;
const zero_uint32: u32 = 0;
const zero_opt_uint32: ?u32 = null;
const zero_uint64: u64 = 0;
const zero_opt_uint64: ?u64 = null;
const zero_opt_int64: ?i64 = null;
const zero_float64: f64 = 0;
const zero_opt_float64: ?f64 = null;
const zero_json: ?std.json.Value = null;
const zero_request_id: jsonrpc_codec.RequestId = .null;
const zero_opt_enumeration_value: ?u8 = null;
const zero_optional_value: ?*const anyopaque = null;
const zero_opt_slice_value: ?[]const u8 = null;
const zero_slice_value: []const u8 = &.{};

/// The zero of every `opt_enumeration` field: `?E` for an `enum(u8)` E has
/// the layout of `?u8` (`codec.zig` checks this at comptime).
pub const zero_opt_enumeration: *const anyopaque = @ptrCast(&zero_opt_enumeration_value);
/// The zero of every `optional` field.
pub const zero_optional: *const anyopaque = @ptrCast(&zero_optional_value);
/// The zero of every `opt_list` and `opt_map` field.
pub const zero_opt_slice: *const anyopaque = @ptrCast(&zero_opt_slice_value);
/// The zero of every `list` and `map` field.
pub const zero_slice: *const anyopaque = @ptrCast(&zero_slice_value);

pub const string: Type = .{ .kind = .string, .size = @sizeOf([]const u8), .alignment = @alignOf([]const u8), .zero = @ptrCast(&zero_string) };
pub const opt_string: Type = .{ .kind = .opt_string, .size = @sizeOf(?[]const u8), .alignment = @alignOf(?[]const u8), .zero = @ptrCast(&zero_opt_string) };
pub const boolean: Type = .{ .kind = .boolean, .size = @sizeOf(bool), .alignment = @alignOf(bool), .zero = @ptrCast(&zero_boolean) };
pub const opt_boolean: Type = .{ .kind = .opt_boolean, .size = @sizeOf(?bool), .alignment = @alignOf(?bool), .zero = @ptrCast(&zero_opt_boolean) };
pub const uint16: Type = .{ .kind = .uint16, .size = @sizeOf(u16), .alignment = @alignOf(u16), .zero = @ptrCast(&zero_uint16) };
pub const uint32: Type = .{ .kind = .uint32, .size = @sizeOf(u32), .alignment = @alignOf(u32), .zero = @ptrCast(&zero_uint32) };
pub const opt_uint32: Type = .{ .kind = .opt_uint32, .size = @sizeOf(?u32), .alignment = @alignOf(?u32), .zero = @ptrCast(&zero_opt_uint32) };
pub const uint64: Type = .{ .kind = .uint64, .size = @sizeOf(u64), .alignment = @alignOf(u64), .zero = @ptrCast(&zero_uint64) };
pub const opt_uint64: Type = .{ .kind = .opt_uint64, .size = @sizeOf(?u64), .alignment = @alignOf(?u64), .zero = @ptrCast(&zero_opt_uint64) };
pub const opt_int64: Type = .{ .kind = .opt_int64, .size = @sizeOf(?i64), .alignment = @alignOf(?i64), .zero = @ptrCast(&zero_opt_int64) };
pub const float64: Type = .{ .kind = .float64, .size = @sizeOf(f64), .alignment = @alignOf(f64), .zero = @ptrCast(&zero_float64) };
pub const opt_float64: Type = .{ .kind = .opt_float64, .size = @sizeOf(?f64), .alignment = @alignOf(?f64), .zero = @ptrCast(&zero_opt_float64) };
pub const json: Type = .{ .kind = .json, .size = @sizeOf(?std.json.Value), .alignment = @alignOf(?std.json.Value), .zero = @ptrCast(&zero_json) };
pub const request_id: Type = .{ .kind = .request_id, .size = @sizeOf(jsonrpc_codec.RequestId), .alignment = @alignOf(jsonrpc_codec.RequestId), .zero = @ptrCast(&zero_request_id) };

/// Which side of ACP handles a method (`x-side` in the schema).
pub const Side = enum { agent, client, protocol };

pub const Direction = enum { request, response, notification };

/// One message of the schema: a type with `x-method`.
pub const Message = struct {
    /// The schema's name for the type, such as `InitializeRequest`.
    name: []const u8,
    method: []const u8,
    side: Side,
    direction: Direction,
    type: *const Type,
};
