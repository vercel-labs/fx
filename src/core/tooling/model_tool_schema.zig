const std = @import("std");
const text_utils = @import("../shared/text_utils.zig");

pub const description_max_bytes: usize = 1024;
const truncation_marker = "... [truncated]";

const JsonType = enum {
    string,
    integer,
    boolean,
    object,
    array,
};

const no_u32_bound = std.math.maxInt(u32);
const no_u64_bound = std.math.maxInt(u64);
const no_index: u16 = std.math.maxInt(u16);

const PackedSpan = struct {
    off: u16 = 0,
    len: u16 = 0,

    fn slice(self: PackedSpan, blob: []const u8) []const u8 {
        if (self.len == 0) return "";
        return blob[self.off..][0..self.len];
    }
};

const PackedWordIter = struct {
    bytes: []const u8,
    offset: usize = 0,

    fn next(self: *PackedWordIter) ?[]const u8 {
        if (self.offset >= self.bytes.len) return null;
        const len = self.bytes[self.offset];
        self.offset += 1;
        const word = self.bytes[self.offset..][0..len];
        self.offset += len;
        return word;
    }
};

const PropertyShape = union(enum) {
    enum_values: []const []const u8,
    object: *const ObjectSchemaSpec,
    array_values: struct {
        json_type: JsonType,
        enum_values: []const []const u8 = &.{},
    },
    array_objects: *const ObjectSchemaSpec,
};

const PropertyBounds = struct {
    min_length: u32 = no_u32_bound,
    max_length: u32 = no_u32_bound,
    minimum: u64 = no_u64_bound,
    maximum: u64 = no_u64_bound,
    min_items: u32 = no_u32_bound,
    max_items: u32 = no_u32_bound,

    fn eql(a: PropertyBounds, b: PropertyBounds) bool {
        return a.min_length == b.min_length and
            a.max_length == b.max_length and
            a.minimum == b.minimum and
            a.maximum == b.maximum and
            a.min_items == b.min_items and
            a.max_items == b.max_items;
    }
};

const no_property_bounds = PropertyBounds{};

pub const Property = struct {
    name: []const u8,
    description: []const u8 = "",
    shape: ?*const PropertyShape = null,
    bounds: ?*const PropertyBounds = null,
    json_type: JsonType,
};

pub const ObjectSchemaSpec = struct {
    properties: []const Property = &.{},
    required: []const []const u8 = &.{},
    additional_properties: ?bool = null,
    min_properties: u32 = no_u32_bound,
    max_properties: u32 = no_u32_bound,
    one_of: []const ObjectSchemaSpec = &.{},
};

const PackedShapeKind = enum(u8) {
    none,
    enum_values,
    object,
    array_values,
    array_objects,
};

const PackedProperty = struct {
    name: PackedSpan,
    description: PackedSpan,
    shape_payload: PackedSpan = .{},
    shape_object_index: u16 = no_index,
    bounds_index: u16 = no_index,
    json_type: JsonType,
    shape_kind: PackedShapeKind = .none,
    array_item_type: JsonType = .string,

    fn eql(a: PackedProperty, b: PackedProperty) bool {
        return a.name.off == b.name.off and a.name.len == b.name.len and
            a.description.off == b.description.off and a.description.len == b.description.len and
            a.shape_payload.off == b.shape_payload.off and a.shape_payload.len == b.shape_payload.len and
            a.shape_object_index == b.shape_object_index and
            a.bounds_index == b.bounds_index and
            a.json_type == b.json_type and
            a.shape_kind == b.shape_kind and
            a.array_item_type == b.array_item_type;
    }
};

const AdditionalProps = enum(u8) {
    unset,
    false_val,
    true_val,

    fn fromOptional(v: ?bool) AdditionalProps {
        return if (v) |b| (if (b) .true_val else .false_val) else .unset;
    }

    fn toOptional(self: AdditionalProps) ?bool {
        return switch (self) {
            .unset => null,
            .false_val => false,
            .true_val => true,
        };
    }
};

const PackedObject = struct {
    props_start: u16 = 0,
    one_of_start: u16 = 0,
    required: PackedSpan = .{},
    min_properties: u32 = no_u32_bound,
    max_properties: u32 = no_u32_bound,
    props_len: u8 = 0,
    one_of_len: u8 = 0,
    additional_properties: AdditionalProps = .unset,
};

const PackedSchemaPool = struct {
    blob: []const u8 = "",
    properties: []const PackedProperty = &.{},
    objects: []const PackedObject = &.{},
    bounds: []const PropertyBounds = &.{},
};

pub const ObjectSchema = struct {
    pool: ?*const PackedSchemaPool = null,
    object_index: u16 = 0,

    pub fn pack(comptime spec: ObjectSchemaSpec) ObjectSchema {
        return packMany(.{ .root = spec }).root;
    }

    pub fn propertyCount(self: ObjectSchema) usize {
        const p = self.pool orelse return 0;
        return p.objects[self.object_index].props_len;
    }

    pub fn propertyName(self: ObjectSchema, index: usize) []const u8 {
        const p = self.pool.?;
        const obj = p.objects[self.object_index];
        return p.properties[obj.props_start + index].name.slice(p.blob);
    }

    pub fn propertyDescription(self: ObjectSchema, index: usize) []const u8 {
        const p = self.pool.?;
        const obj = p.objects[self.object_index];
        return p.properties[obj.props_start + index].description.slice(p.blob);
    }

    pub fn propertyBounds(self: ObjectSchema, index: usize) ?PropertyBounds {
        const p = self.pool.?;
        const obj = p.objects[self.object_index];
        const idx = p.properties[obj.props_start + index].bounds_index;
        if (idx == no_index) return null;
        return p.bounds[idx];
    }

    pub fn propertyIndex(self: ObjectSchema, name: []const u8) ?usize {
        const count = self.propertyCount();
        for (0..count) |i| {
            if (std.mem.eql(u8, self.propertyName(i), name)) return i;
        }
        return null;
    }

    pub fn hasProperty(self: ObjectSchema, name: []const u8) bool {
        return self.propertyIndex(name) != null;
    }

    pub fn propertyType(self: ObjectSchema, index: usize) JsonType {
        const p = self.pool.?;
        return p.properties[p.objects[self.object_index].props_start + index].json_type;
    }

    /// The type of an array property's items, or null when the property is no
    /// array or holds objects.
    pub fn propertyItemType(self: ObjectSchema, index: usize) ?JsonType {
        const p = self.pool.?;
        const property = p.properties[p.objects[self.object_index].props_start + index];
        return switch (property.shape_kind) {
            .array_values => property.array_item_type,
            else => null,
        };
    }

    pub fn requires(self: ObjectSchema, name: []const u8) bool {
        const p = self.pool orelse return false;
        var words: PackedWordIter = .{ .bytes = p.objects[self.object_index].required.slice(p.blob) };
        while (words.next()) |word| {
            if (std.mem.eql(u8, word, name)) return true;
        }
        return false;
    }

    pub fn additionalProperties(self: ObjectSchema) ?bool {
        const p = self.pool orelse return null;
        return p.objects[self.object_index].additional_properties.toOptional();
    }
};

fn SchemaSetType(comptime Specs: type) type {
    const names = @typeInfo(Specs).@"struct".field_names;
    const types: [names.len]type = @splat(ObjectSchema);
    return @Struct(.auto, null, names, &types, &@splat(.{}));
}

fn specCapacity(comptime spec: ObjectSchemaSpec) struct { bytes: usize, props: usize, objs: usize, bounds: usize } {
    var bytes: usize = 0;
    var props: usize = spec.properties.len;
    var objs: usize = 1;
    var bounds: usize = 0;
    for (spec.required) |r| bytes += 1 + r.len;
    for (spec.properties) |prop| {
        bytes += prop.name.len + prop.description.len;
        if (prop.bounds != null) bounds += 1;
        if (prop.shape) |shape| switch (shape.*) {
            .enum_values => |vals| {
                for (vals) |v| bytes += 1 + v.len;
            },
            .array_values => |av| {
                for (av.enum_values) |v| bytes += 1 + v.len;
            },
            .object => |nested| {
                const sub = specCapacity(nested.*);
                bytes += sub.bytes;
                props += sub.props;
                objs += sub.objs;
                bounds += sub.bounds;
            },
            .array_objects => |nested| {
                const sub = specCapacity(nested.*);
                bytes += sub.bytes;
                props += sub.props;
                objs += sub.objs;
                bounds += sub.bounds;
            },
        };
    }
    for (spec.one_of) |alt| {
        const sub = specCapacity(alt);
        bytes += sub.bytes;
        props += sub.props;
        objs += sub.objs;
        bounds += sub.bounds;
    }
    return .{ .bytes = bytes, .props = props, .objs = objs, .bounds = bounds };
}

pub fn packMany(comptime specs: anytype) SchemaSetType(@TypeOf(specs)) {
    const Specs = @TypeOf(specs);
    const Result = SchemaSetType(Specs);
    const names = @typeInfo(Specs).@"struct".field_names;

    const Storage = comptime blk: {
        @setEvalBranchQuota(10_000_000);
        var cap_bytes: usize = 1;
        var cap_props: usize = 1;
        var cap_objs: usize = 1;
        var cap_bounds: usize = 1;
        for (names) |field_name| {
            const c = specCapacity(@field(specs, field_name));
            cap_bytes += c.bytes;
            cap_props += c.props;
            cap_objs += c.objs;
            cap_bounds += c.bounds;
        }

        var blob_buf: [cap_bytes]u8 = undefined;
        var blob_len: usize = 0;
        var prop_buf: [cap_props]PackedProperty = undefined;
        var prop_len: usize = 0;
        var obj_buf: [cap_objs]PackedObject = undefined;
        var obj_len: usize = 0;
        var bounds_buf: [cap_bounds]PropertyBounds = undefined;
        var bounds_len: usize = 0;

        const helper = struct {
            fn internBytes(b: []u8, bl: *usize, bytes: []const u8) PackedSpan {
                if (bytes.len == 0) return .{ .off = 0, .len = 0 };
                if (bytes.len > std.math.maxInt(u16)) @compileError("tool schema string exceeds u16");
                if (std.mem.find(u8, b[0..bl.*], bytes)) |existing| {
                    return .{ .off = @intCast(existing), .len = @intCast(bytes.len) };
                }
                const off = bl.*;
                if (off + bytes.len >= std.math.maxInt(u16)) @compileError("tool schema blob exceeds u16");
                @memcpy(b[off..][0..bytes.len], bytes);
                bl.* = off + bytes.len;
                return .{ .off = @intCast(off), .len = @intCast(bytes.len) };
            }

            fn internWords(b: []u8, bl: *usize, words: []const []const u8) PackedSpan {
                if (words.len == 0) return .{ .off = 0, .len = 0 };
                var tmp: [2048]u8 = undefined;
                var pos: usize = 0;
                for (words) |w| {
                    if (w.len > std.math.maxInt(u8)) @compileError("tool schema word exceeds u8");
                    tmp[pos] = @intCast(w.len);
                    pos += 1;
                    @memcpy(tmp[pos..][0..w.len], w);
                    pos += w.len;
                }
                return internBytes(b, bl, tmp[0..pos]);
            }

            fn internBounds(bb: []PropertyBounds, bbl: *usize, value: PropertyBounds) u16 {
                for (bb[0..bbl.*], 0..) |existing, i| {
                    if (existing.eql(value)) return @intCast(i);
                }
                const idx = bbl.*;
                bb[idx] = value;
                bbl.* = idx + 1;
                return @intCast(idx);
            }

            fn internObject(
                b: []u8,
                bl: *usize,
                p: []PackedProperty,
                pl: *usize,
                o: []PackedObject,
                ol: *usize,
                bb: []PropertyBounds,
                bbl: *usize,
                spec: ObjectSchemaSpec,
                slot: usize,
            ) void {
                var tmp_props: [64]PackedProperty = undefined;
                if (spec.properties.len > tmp_props.len) @compileError("tool schema property count exceeds staging buffer");
                for (spec.properties, 0..) |prop, i| {
                    var packed_prop: PackedProperty = .{
                        .name = internBytes(b, bl, prop.name),
                        .description = internBytes(b, bl, prop.description),
                        .json_type = prop.json_type,
                        .bounds_index = if (prop.bounds) |bnd| internBounds(bb, bbl, bnd.*) else no_index,
                    };
                    if (prop.shape) |shape| switch (shape.*) {
                        .enum_values => |vals| {
                            packed_prop.shape_kind = .enum_values;
                            packed_prop.shape_payload = internWords(b, bl, vals);
                        },
                        .array_values => |av| {
                            packed_prop.shape_kind = .array_values;
                            packed_prop.array_item_type = av.json_type;
                            packed_prop.shape_payload = internWords(b, bl, av.enum_values);
                        },
                        .object => |nested| {
                            const nested_idx = ol.*;
                            ol.* += 1;
                            internObject(b, bl, p, pl, o, ol, bb, bbl, nested.*, nested_idx);
                            packed_prop.shape_kind = .object;
                            packed_prop.shape_object_index = @intCast(nested_idx);
                        },
                        .array_objects => |nested| {
                            const nested_idx = ol.*;
                            ol.* += 1;
                            internObject(b, bl, p, pl, o, ol, bb, bbl, nested.*, nested_idx);
                            packed_prop.shape_kind = .array_objects;
                            packed_prop.shape_object_index = @intCast(nested_idx);
                        },
                    };
                    tmp_props[i] = packed_prop;
                }

                // Deduplicate contiguous property runs (such as shell vs shell_runner).
                var props_start: usize = 0;
                if (spec.properties.len > 0) {
                    var found: ?usize = null;
                    if (pl.* >= spec.properties.len) {
                        var start: usize = 0;
                        while (start + spec.properties.len <= pl.*) : (start += 1) {
                            var all_eq = true;
                            for (0..spec.properties.len) |j| {
                                if (!p[start + j].eql(tmp_props[j])) {
                                    all_eq = false;
                                    break;
                                }
                            }
                            if (all_eq) {
                                found = start;
                                break;
                            }
                        }
                    }
                    if (found) |start| {
                        props_start = start;
                    } else {
                        props_start = pl.*;
                        for (0..spec.properties.len) |j| p[props_start + j] = tmp_props[j];
                        pl.* = props_start + spec.properties.len;
                    }
                }

                var one_of_start: usize = 0;
                if (spec.one_of.len > 0) {
                    one_of_start = ol.*;
                    ol.* += spec.one_of.len;
                    for (spec.one_of, 0..) |alt, i| {
                        internObject(b, bl, p, pl, o, ol, bb, bbl, alt, one_of_start + i);
                    }
                }

                o[slot] = .{
                    .props_start = @intCast(props_start),
                    .props_len = @intCast(spec.properties.len),
                    .one_of_start = @intCast(one_of_start),
                    .one_of_len = @intCast(spec.one_of.len),
                    .required = internWords(b, bl, spec.required),
                    .min_properties = spec.min_properties,
                    .max_properties = spec.max_properties,
                    .additional_properties = AdditionalProps.fromOptional(spec.additional_properties),
                };
            }
        };

        var root_indices: [names.len]u16 = undefined;
        for (names, 0..) |field_name, i| {
            const idx = obj_len;
            obj_len += 1;
            helper.internObject(
                &blob_buf,
                &blob_len,
                &prop_buf,
                &prop_len,
                &obj_buf,
                &obj_len,
                &bounds_buf,
                &bounds_len,
                @field(specs, field_name),
                idx,
            );
            root_indices[i] = @intCast(idx);
        }

        const final_blob = blob_buf[0..blob_len].*;
        const final_props = prop_buf[0..prop_len].*;
        const final_objs = obj_buf[0..obj_len].*;
        const final_bounds = bounds_buf[0..bounds_len].*;
        const final_roots = root_indices;
        break :blk struct {
            const blob = final_blob;
            const properties = final_props;
            const objects = final_objs;
            const bounds = final_bounds;
            const pool: PackedSchemaPool = .{
                .blob = &blob,
                .properties = &properties,
                .objects = &objects,
                .bounds = &bounds,
            };
            const roots = final_roots;
        };
    };

    var result: Result = undefined;
    inline for (names, 0..) |field_name, i| {
        @field(result, field_name) = .{ .pool = &Storage.pool, .object_index = Storage.roots[i] };
    }
    return result;
}

pub const FunctionSchema = struct {
    name: []const u8,
    description: []const u8,
    input_schema: ObjectSchema = .{},
};

fn typeContainsPointer(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => true,
        .optional => |opt| typeContainsPointer(opt.child),
        .array => |arr| typeContainsPointer(arr.child),
        .@"struct" => |s| {
            inline for (s.field_types) |ft| {
                if (typeContainsPointer(ft)) return true;
            }
            return false;
        },
        .@"union" => |u| {
            inline for (u.field_types) |ft| {
                if (typeContainsPointer(ft)) return true;
            }
            return false;
        },
        else => false,
    };
}

test "static property representation stays within the measured size budget" {
    try std.testing.expect(@sizeOf(PackedProperty) <= 24);
    try std.testing.expect(@sizeOf(PackedObject) <= 24);
    try std.testing.expect(@sizeOf(ObjectSchema) <= 16);
    try std.testing.expect(!typeContainsPointer(PackedProperty));
    try std.testing.expect(!typeContainsPointer(PackedObject));
    try std.testing.expect(!typeContainsPointer(PropertyBounds));
}

fn cappedDescriptionAlloc(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    if (text.len <= description_max_bytes) return alloc.dupe(u8, text);

    const prefix = text_utils.utf8PrefixByBytes(text, description_max_bytes - truncation_marker.len);
    return std.mem.concat(alloc, u8, &.{ prefix, truncation_marker });
}

pub fn writeCappedDescriptionJsonString(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    text: []const u8,
) !void {
    const capped_description = try cappedDescriptionAlloc(alloc, text);
    defer alloc.free(capped_description);
    try text_utils.writeJsonCompact(capped_description, writer);
}

/// Opens the gateway's flattened function-tool envelope, up to the
/// "inputSchema" value. The caller writes the schema and the closing brace.
fn writeFunctionSchemaOpen(
    writer: *std.Io.Writer,
    name: []const u8,
    description: []const u8,
) !void {
    try writer.writeAll("{\"type\":\"function\",\"name\":");
    try text_utils.writeJsonCompact(name, writer);
    try writer.writeAll(",\"description\":");
    try text_utils.writeJsonCompact(description, writer);
    try writer.writeAll(",\"inputSchema\":");
}

pub fn writeBuiltinFunctionSchema(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    schema: FunctionSchema,
) !void {
    const description = try cappedDescriptionAlloc(alloc, schema.description);
    defer alloc.free(description);
    try writeFunctionSchemaOpen(writer, schema.name, description);
    try writeObjectSchema(alloc, writer, schema.input_schema);
    try writer.writeByte('}');
}

pub fn builtinFunctionSchemaJsonAlloc(alloc: std.mem.Allocator, schema: FunctionSchema) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeBuiltinFunctionSchema(alloc, &out.writer, schema);
    return try out.toOwnedSlice();
}

/// Envelope for a dynamic (MCP) tool whose input schema is already rendered
/// JSON. Caller owns the returned slice.
pub fn dynamicFunctionSchemaJsonAlloc(
    alloc: std.mem.Allocator,
    name: []const u8,
    description: []const u8,
    input_schema_json: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeFunctionSchemaOpen(&out.writer, name, description);
    try out.writer.writeAll(input_schema_json);
    try out.writer.writeByte('}');
    return try out.toOwnedSlice();
}

pub fn writeObjectSchema(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    schema: ObjectSchema,
) anyerror!void {
    return writeDescribedObjectSchema(alloc, writer, schema, "");
}

/// Writes `schema` with `description` as a member when it is not empty, so an
/// object-valued property keeps the description it declares.
fn writeDescribedObjectSchema(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    schema: ObjectSchema,
    description: []const u8,
) anyerror!void {
    const pool = schema.pool orelse {
        try writer.writeAll("{\"type\":\"object\",\"properties\":{}");
        try writeDescriptionMember(alloc, writer, description);
        try writer.writeByte('}');
        return;
    };
    const obj = pool.objects[schema.object_index];
    if (obj.one_of_len > 0) {
        if (obj.props_len > 0 or
            obj.required.len > 0 or
            obj.additional_properties != .unset or
            obj.min_properties != no_u32_bound or
            obj.max_properties != no_u32_bound)
        {
            return error.InvalidObjectSchema;
        }
        try writer.writeAll("{\"oneOf\":[");
        for (0..obj.one_of_len) |index| {
            if (index > 0) try writer.writeByte(',');
            try writeObjectSchema(alloc, writer, .{
                .pool = pool,
                .object_index = obj.one_of_start + @as(u16, @intCast(index)),
            });
        }
        try writer.writeByte(']');
        try writeDescriptionMember(alloc, writer, description);
        try writer.writeByte('}');
        return;
    }

    try writer.writeAll("{\"type\":\"object\",\"properties\":{");
    for (0..obj.props_len) |index| {
        const property = pool.properties[obj.props_start + index];
        if (index > 0) try writer.writeByte(',');
        try text_utils.writeJsonCompact(property.name.slice(pool.blob), writer);
        try writer.writeByte(':');
        try writePropertySchema(alloc, writer, pool, property);
    }
    try writer.writeByte('}');
    if (obj.additional_properties.toOptional()) |value| {
        try writer.writeAll(",\"additionalProperties\":");
        try writer.writeAll(if (value) "true" else "false");
    }
    if (obj.min_properties != no_u32_bound) try writer.print(",\"minProperties\":{d}", .{obj.min_properties});
    if (obj.max_properties != no_u32_bound) try writer.print(",\"maxProperties\":{d}", .{obj.max_properties});
    if (obj.required.len > 0) {
        try writer.writeAll(",\"required\":[");
        var req_iter: PackedWordIter = .{ .bytes = obj.required.slice(pool.blob) };
        var index: usize = 0;
        while (req_iter.next()) |name| : (index += 1) {
            if (index > 0) try writer.writeByte(',');
            try text_utils.writeJsonCompact(name, writer);
        }
        try writer.writeByte(']');
    }
    try writeDescriptionMember(alloc, writer, description);
    try writer.writeByte('}');
}

fn writeDescriptionMember(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    description: []const u8,
) anyerror!void {
    if (description.len == 0) return;
    try writer.writeAll(",\"description\":");
    try writeCappedDescriptionJsonString(alloc, writer, description);
}

fn writePropertySchema(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    pool: *const PackedSchemaPool,
    property: PackedProperty,
) anyerror!void {
    const desc = property.description.slice(pool.blob);
    if (property.shape_kind == .object) {
        try writeDescribedObjectSchema(alloc, writer, .{
            .pool = pool,
            .object_index = property.shape_object_index,
        }, desc);
        return;
    }
    try writer.writeAll("{\"type\":");
    try text_utils.writeJsonCompact(@tagName(property.json_type), writer);
    if (property.shape_kind == .enum_values) {
        try writer.writeAll(",\"enum\":[");
        var val_iter: PackedWordIter = .{ .bytes = property.shape_payload.slice(pool.blob) };
        var index: usize = 0;
        while (val_iter.next()) |value| : (index += 1) {
            if (index > 0) try writer.writeByte(',');
            try text_utils.writeJsonCompact(value, writer);
        }
        try writer.writeByte(']');
    }
    const bounds = if (property.bounds_index != no_index) &pool.bounds[property.bounds_index] else &no_property_bounds;
    if (bounds.min_length != no_u32_bound) try writer.print(",\"minLength\":{d}", .{bounds.min_length});
    if (bounds.max_length != no_u32_bound) try writer.print(",\"maxLength\":{d}", .{bounds.max_length});
    if (bounds.minimum != no_u64_bound) try writer.print(",\"minimum\":{d}", .{bounds.minimum});
    if (bounds.maximum != no_u64_bound) try writer.print(",\"maximum\":{d}", .{bounds.maximum});
    try writeDescriptionMember(alloc, writer, desc);
    if (bounds.min_items != no_u32_bound) try writer.print(",\"minItems\":{d}", .{bounds.min_items});
    if (bounds.max_items != no_u32_bound) try writer.print(",\"maxItems\":{d}", .{bounds.max_items});
    switch (property.shape_kind) {
        .array_values => {
            try writer.writeAll(",\"items\":{\"type\":");
            try text_utils.writeJsonCompact(@tagName(property.array_item_type), writer);
            if (property.shape_payload.len > 0) {
                try writer.writeAll(",\"enum\":[");
                var val_iter: PackedWordIter = .{ .bytes = property.shape_payload.slice(pool.blob) };
                var index: usize = 0;
                while (val_iter.next()) |value| : (index += 1) {
                    if (index > 0) try writer.writeByte(',');
                    try text_utils.writeJsonCompact(value, writer);
                }
                try writer.writeByte(']');
            }
            try writer.writeByte('}');
        },
        .array_objects => {
            try writer.writeAll(",\"items\":");
            try writeObjectSchema(alloc, writer, .{
                .pool = pool,
                .object_index = property.shape_object_index,
            });
        },
        else => {},
    }
    try writer.writeByte('}');
}

test "nested object schema serializes exact property bounds" {
    const alloc = std.testing.allocator;
    const nested = ObjectSchema.pack(.{
        .properties = &.{.{ .name = "create", .json_type = .object, .shape = &.{ .object = &.{
            .properties = &.{.{ .name = "name", .json_type = .string }},
            .required = &.{"name"},
            .additional_properties = false,
        } } }},
        .additional_properties = false,
        .min_properties = 1,
        .max_properties = 1,
    });
    const schema = FunctionSchema{
        .name = "nested",
        .description = "nested",
        .input_schema = nested,
    };

    const json = try builtinFunctionSchemaJsonAlloc(alloc, schema);
    defer alloc.free(json);

    try std.testing.expect(std.mem.find(u8, json, "\"minProperties\":1") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"maxProperties\":1") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"create\":{\"type\":\"object\",\"properties\":{") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"additionalProperties\":false") != null);
}

test "object-valued properties keep their description" {
    const alloc = std.testing.allocator;
    const schema = FunctionSchema{
        .name = "described",
        .description = "described",
        .input_schema = ObjectSchema.pack(.{
            .properties = &.{
                .{ .name = "shell", .json_type = .object, .description = "Only with tty=true.", .shape = &.{ .object = &.{
                    .properties = &.{.{ .name = "path", .json_type = .string }},
                } } },
                .{ .name = "request", .json_type = .object, .description = "Choose one request.", .shape = &.{ .object = &.{
                    .one_of = &.{.{ .properties = &.{.{ .name = "handle", .json_type = .string }} }},
                } } },
            },
        }),
    };

    const json = try builtinFunctionSchemaJsonAlloc(alloc, schema);
    defer alloc.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    const properties = parsed.value.object.get("inputSchema").?.object.get("properties").?.object;
    try std.testing.expectEqualStrings("Only with tty=true.", properties.get("shell").?.object.get("description").?.string);
    try std.testing.expectEqualStrings("Choose one request.", properties.get("request").?.object.get("description").?.string);
    try std.testing.expect(properties.get("request").?.object.get("oneOf") != null);
}

test "object alternatives serialize as exclusive object branches" {
    const alloc = std.testing.allocator;
    const alternatives = [_]ObjectSchemaSpec{
        .{
            .properties = &.{
                .{ .name = "action", .json_type = .string, .shape = &.{ .enum_values = &.{"read"} } },
                .{ .name = "path", .json_type = .string },
            },
            .required = &.{ "action", "path" },
            .additional_properties = false,
        },
        .{
            .properties = &.{
                .{ .name = "action", .json_type = .string, .shape = &.{ .enum_values = &.{"list"} } },
            },
            .required = &.{"action"},
            .additional_properties = false,
        },
    };
    const schema = FunctionSchema{
        .name = "alternative",
        .description = "alternative",
        .input_schema = ObjectSchema.pack(.{ .one_of = &alternatives }),
    };

    const json = try builtinFunctionSchemaJsonAlloc(alloc, schema);
    defer alloc.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();

    const input_schema = parsed.value.object.get("inputSchema").?.object;
    try std.testing.expect(input_schema.get("type") == null);
    try std.testing.expect(input_schema.get("properties") == null);
    const one_of = input_schema.get("oneOf").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), one_of.len);
    try std.testing.expectEqualStrings(
        "read",
        one_of[0].object.get("properties").?.object.get("action").?.object.get("enum").?.array.items[0].string,
    );
    try std.testing.expectEqualStrings(
        "list",
        one_of[1].object.get("properties").?.object.get("action").?.object.get("enum").?.array.items[0].string,
    );
    try std.testing.expectEqual(false, one_of[0].object.get("additionalProperties").?.bool);
    try std.testing.expectEqual(false, one_of[1].object.get("additionalProperties").?.bool);
}

test "object alternatives reject contradictory ordinary object metadata" {
    const schema = FunctionSchema{
        .name = "invalid_alternative",
        .description = "invalid alternative",
        .input_schema = ObjectSchema.pack(.{
            .properties = &.{.{ .name = "value", .json_type = .string }},
            .one_of = &.{.{
                .properties = &.{.{ .name = "action", .json_type = .string }},
            }},
        }),
    };

    try std.testing.expectError(
        error.InvalidObjectSchema,
        builtinFunctionSchemaJsonAlloc(std.testing.allocator, schema),
    );
}

test "cappedDescriptionAlloc appends explicit truncation marker" {
    const alloc = std.testing.allocator;
    const oversized = text_utils.repeat("x", description_max_bytes + 20);

    const capped = try cappedDescriptionAlloc(alloc, oversized);
    defer alloc.free(capped);

    try std.testing.expectEqual(description_max_bytes, capped.len);
    try std.testing.expect(std.mem.endsWith(u8, capped, truncation_marker));
}

test "cappedDescriptionAlloc keeps only whole UTF-8 characters before the marker" {
    const alloc = std.testing.allocator;
    const prefix = text_utils.repeat("x", description_max_bytes - truncation_marker.len - 2);
    const tail = text_utils.repeat("y", truncation_marker.len + 1);

    const split = try cappedDescriptionAlloc(alloc, prefix ++ "\u{2014}" ++ tail);
    defer alloc.free(split);
    try std.testing.expectEqualStrings(prefix ++ truncation_marker, split);

    const exact = try cappedDescriptionAlloc(alloc, prefix ++ "é" ++ tail);
    defer alloc.free(exact);
    try std.testing.expectEqualStrings(prefix ++ "é" ++ truncation_marker, exact);
}

test "builtinFunctionSchemaJsonAlloc serializes strings and object schema" {
    const alloc = std.testing.allocator;
    const schema = FunctionSchema{
        .name = "read_file",
        .description = "Read \"quoted\" paths. When to use: test escaping. When NOT to use: unescaped JSON.",
        .input_schema = ObjectSchema.pack(.{
            .properties = &.{
                .{ .name = "path", .json_type = .string, .description = "File path \"with quotes\"." },
            },
            .required = &.{"path"},
        }),
    };

    const json = try builtinFunctionSchemaJsonAlloc(alloc, schema);
    defer alloc.free(json);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();

    try std.testing.expectEqualStrings("read_file", parsed.value.object.get("name").?.string);
    try std.testing.expect(std.mem.find(u8, json, "\\\"quoted\\\"") != null);
    try std.testing.expect(std.mem.find(u8, json, "\\\"with quotes\\\"") != null);
}

test "builtinFunctionSchemaJsonAlloc serializes every supported property shape" {
    const alloc = std.testing.allocator;
    const object_value_schema = ObjectSchemaSpec{
        .properties = &.{.{ .name = "name", .json_type = .string }},
        .required = &.{"name"},
        .additional_properties = false,
    };
    const array_item_schema = ObjectSchemaSpec{
        .properties = &.{.{ .name = "id", .json_type = .integer }},
        .required = &.{"id"},
        .additional_properties = false,
    };
    const schema = FunctionSchema{
        .name = "schema_matrix",
        .description = "schema matrix",
        .input_schema = ObjectSchema.pack(.{
            .properties = &.{
                .{
                    .name = "text",
                    .json_type = .string,
                    .description = "bounded choice",
                    .shape = &.{ .enum_values = &.{ "alpha", "beta" } },
                    .bounds = &.{ .min_length = 1, .max_length = 8 },
                },
                .{ .name = "count", .json_type = .integer, .bounds = &.{ .minimum = 2, .maximum = 9 } },
                .{ .name = "enabled", .json_type = .boolean },
                .{ .name = "config", .json_type = .object, .shape = &.{ .object = &object_value_schema } },
                .{
                    .name = "tags",
                    .json_type = .array,
                    .bounds = &.{ .min_items = 1, .max_items = 3 },
                    .shape = &.{ .array_values = .{ .json_type = .string, .enum_values = &.{ "red", "blue" } } },
                },
                .{ .name = "records", .json_type = .array, .shape = &.{ .array_objects = &array_item_schema } },
            },
            .required = &.{ "text", "count", "enabled", "config", "tags", "records" },
            .additional_properties = false,
            .min_properties = 6,
            .max_properties = 6,
        }),
    };

    const json = try builtinFunctionSchemaJsonAlloc(alloc, schema);
    defer alloc.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();

    const input_schema = parsed.value.object.get("inputSchema").?.object;
    try std.testing.expectEqualStrings("object", input_schema.get("type").?.string);
    try std.testing.expectEqual(false, input_schema.get("additionalProperties").?.bool);
    try std.testing.expectEqual(@as(i64, 6), input_schema.get("minProperties").?.integer);
    try std.testing.expectEqual(@as(i64, 6), input_schema.get("maxProperties").?.integer);
    try std.testing.expectEqual(@as(usize, 6), input_schema.get("required").?.array.items.len);

    const properties = input_schema.get("properties").?.object;
    const text_property = properties.get("text").?.object;
    try std.testing.expectEqualStrings("string", text_property.get("type").?.string);
    try std.testing.expectEqualStrings("bounded choice", text_property.get("description").?.string);
    try std.testing.expectEqual(@as(usize, 2), text_property.get("enum").?.array.items.len);
    try std.testing.expectEqual(@as(i64, 1), text_property.get("minLength").?.integer);
    try std.testing.expectEqual(@as(i64, 8), text_property.get("maxLength").?.integer);

    const count_property = properties.get("count").?.object;
    try std.testing.expectEqualStrings("integer", count_property.get("type").?.string);
    try std.testing.expectEqual(@as(i64, 2), count_property.get("minimum").?.integer);
    try std.testing.expectEqual(@as(i64, 9), count_property.get("maximum").?.integer);
    try std.testing.expectEqualStrings("boolean", properties.get("enabled").?.object.get("type").?.string);

    const config_property = properties.get("config").?.object;
    try std.testing.expectEqualStrings("object", config_property.get("type").?.string);
    try std.testing.expectEqual(false, config_property.get("additionalProperties").?.bool);
    try std.testing.expectEqualStrings(
        "string",
        config_property.get("properties").?.object.get("name").?.object.get("type").?.string,
    );

    const tags_property = properties.get("tags").?.object;
    try std.testing.expectEqualStrings("array", tags_property.get("type").?.string);
    try std.testing.expectEqual(@as(i64, 1), tags_property.get("minItems").?.integer);
    try std.testing.expectEqual(@as(i64, 3), tags_property.get("maxItems").?.integer);
    try std.testing.expectEqualStrings("string", tags_property.get("items").?.object.get("type").?.string);
    try std.testing.expectEqual(@as(usize, 2), tags_property.get("items").?.object.get("enum").?.array.items.len);

    const record_items = properties.get("records").?.object.get("items").?.object;
    try std.testing.expectEqualStrings("object", record_items.get("type").?.string);
    try std.testing.expectEqualStrings(
        "integer",
        record_items.get("properties").?.object.get("id").?.object.get("type").?.string,
    );
}

test "dynamicFunctionSchemaJsonAlloc wraps rendered input schema in the flattened envelope" {
    const alloc = std.testing.allocator;
    const description = text_utils.repeat("d", description_max_bytes + 1) ++ "tail";
    const json = try dynamicFunctionSchemaJsonAlloc(alloc, "mcp_fs_read", description, "{\"type\":\"object\",\"properties\":{}}");
    defer alloc.free(json);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();

    try std.testing.expectEqualStrings("function", parsed.value.object.get("type").?.string);
    try std.testing.expectEqualStrings("mcp_fs_read", parsed.value.object.get("name").?.string);
    try std.testing.expectEqualStrings(description, parsed.value.object.get("description").?.string);
    try std.testing.expect(parsed.value.object.get("inputSchema").?.object.get("properties") != null);
    try std.testing.expect(parsed.value.object.get("function") == null);
}
