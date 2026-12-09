const std = @import("std");
const collections = @import("../../shared/collections.zig");
const testing_allocator = @import("../../shared/testing_allocator.zig");
const json_depth = @import("../../shared/json_depth.zig");
const text_utils = @import("../../shared/text_utils.zig");
const json_number = @import("../json_number.zig");
const mcp_contract = @import("../mcp_contract.zig");
const server_json_depth = @import("../server_json_depth.zig");
const mem_utils = @import("../../shared/mem_utils.zig");

const Allocator = std.mem.Allocator;

pub const Protocol = enum { legacy, modern };

pub const Limits = struct {
    max_pages: usize = 64,
    max_tools: usize = 2048,
    max_cursor_bytes: usize = 4096,
    max_name_bytes: usize = 256,
    max_title_bytes: usize = 4096,
    max_description_bytes: usize = 64 * 1024,
    max_icons: usize = 16,
    max_icon_sizes: usize = 16,
    max_metadata_bytes: usize = 128 * 1024,
    max_content_items: usize = 256,
    max_content_field_bytes: usize = 1024 * 1024,
    /// A text item, or a resource's text, may be as large as the whole
    /// result: fx stores or cuts a big result itself.
    max_content_text_bytes: usize = @import("../../images/image_data.zig").max_result_frame_bytes,
    max_image_bytes: usize = @import("../../images/image_data.zig").max_encoded_image_bytes,
    max_schema_bytes: usize = 256 * 1024,
    max_argument_bytes: usize = 1024 * 1024,
};

pub const Error = error{
    InvalidEnvelope,
    ProtocolFailure,
    InvalidListResult,
    InvalidTool,
    DuplicateTool,
    DuplicateCursor,
    InconsistentCacheScope,
    PaginationLimitExceeded,
    ToolLimitExceeded,
    InvalidCallResult,
    UnsupportedResultType,
    InvalidContent,
    InvalidSchema,
    UnsupportedDialect,
    SchemaLimitExceeded,
    InstanceLimitExceeded,
    InvalidJson,
    InvalidInputRequired,
    MetadataLimitExceeded,
    NestingTooDeep,
} || Allocator.Error || std.Io.Writer.Error;

pub const Tool = struct {
    name: []u8,
    title: ?[]u8 = null,
    description: []u8,
    input_schema_json: []u8,
    output_schema_json: ?[]u8 = null,
    icons_json: ?[]u8 = null,
    annotations_json: ?[]u8 = null,
    metadata_json: ?[]u8 = null,

    pub fn deinit(self: *Tool, alloc: Allocator) void {
        alloc.free(self.name);
        if (self.title) |value| alloc.free(value);
        alloc.free(self.description);
        alloc.free(self.input_schema_json);
        if (self.output_schema_json) |value| alloc.free(value);
        if (self.icons_json) |value| alloc.free(value);
        if (self.annotations_json) |value| alloc.free(value);
        if (self.metadata_json) |value| alloc.free(value);
        self.* = undefined;
    }
};

pub const ProtocolError = struct {
    code: i64,
    message: []u8,
    data_json: ?[]u8 = null,

    pub fn deinit(self: *ProtocolError, alloc: Allocator) void {
        alloc.free(self.message);
        if (self.data_json) |value| alloc.free(value);
        self.* = undefined;
    }
};

pub const CompleteResult = struct {
    result_json: []u8,
    is_error: bool,

    pub fn deinit(self: *CompleteResult, alloc: Allocator) void {
        alloc.free(self.result_json);
        self.* = undefined;
    }
};

pub const CallOutcome = union(enum) {
    complete: CompleteResult,
    protocol_failure: ProtocolError,

    pub fn deinit(self: *CallOutcome, alloc: Allocator) void {
        switch (self.*) {
            .complete => |*value| value.deinit(alloc),
            .protocol_failure => |*value| value.deinit(alloc),
        }
        self.* = undefined;
    }
};

/// The deepest response `parseCallOutcome` parses. An error's `data` deeper than the server limit is still
/// dropped, as the tests pin, so this is not that limit: it only stops a response nested past any real
/// server's depth before the parse costs its memory.
const max_call_outcome_parse_depth: usize = 4096;

pub fn parseCallOutcome(
    alloc: Allocator,
    response: []const u8,
    protocol: Protocol,
    output_schema_json: ?[]const u8,
    max_result_bytes: usize,
    limits: Limits,
) Error!CallOutcome {
    // The protocol once decided whether an input_required result was read; the engine reads every round now.
    _ = protocol;
    if (json_depth.exceedsDepth(response, max_call_outcome_parse_depth)) return error.InvalidEnvelope;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, response, .{
        .parse_numbers = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidEnvelope,
    };
    defer parsed.deinit();
    mcp_contract.validateJsonRpcResponseEnvelope(parsed.value) catch
        return error.InvalidEnvelope;
    if (parsed.value.object.get("error")) |protocol_error| {
        return .{ .protocol_failure = try parseProtocolError(alloc, protocol_error, limits) };
    }
    const result = parsed.value.object.get("result") orelse return error.InvalidCallResult;
    const is_error = try checkCallResult(alloc, result, limits);
    _ = output_schema_json; // Tool semantics, including output assertions, belong to the server.
    const serialization_limit = std.math.add(usize, max_result_bytes, 16 * 1024) catch
        return error.MetadataLimitExceeded;
    const result_json = try stringifyValueAlloc(alloc, result, serialization_limit);
    return .{ .complete = .{
        .result_json = result_json,
        .is_error = is_error,
    } };
}

/// Checks a call's `result` object at the wire boundary: its depth, its
/// type, its content items, and its `isError` flag, which it returns.
pub fn checkCallResult(alloc: Allocator, result: std.json.Value, limits: Limits) Error!bool {
    if (result != .object) return error.InvalidCallResult;
    try server_json_depth.require(result, .result);
    const result_type = result.object.get("resultType");
    if (result_type) |value| {
        if (value != .string) return error.InvalidCallResult;
        if (!std.mem.eql(u8, value.string, "complete")) return error.UnsupportedResultType;
    }

    const content = result.object.get("content") orelse return error.InvalidCallResult;
    if (content != .array or content.array.items.len > limits.max_content_items) {
        return error.InvalidContent;
    }
    for (content.array.items) |item| try validateContentItem(alloc, item, limits);

    if (result.object.get("isError")) |value| {
        if (value != .bool) return error.InvalidCallResult;
        return value.bool;
    }
    return false;
}

/// Check the wire boundary only. The server owns its tool's semantic assertions.
pub fn validateArguments(alloc: Allocator, arguments_json: []const u8, limits: Limits) Error!void {
    if (arguments_json.len > limits.max_argument_bytes) return error.InstanceLimitExceeded;
    // A deep parse costs many times its bytes, and `checkValueBounds` refuses past 64 levels anyway.
    if (json_depth.exceedsDepth(arguments_json, server_json_depth.max_server_json_depth)) return error.InstanceLimitExceeded;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, arguments_json, .{ .parse_numbers = false }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return error.InvalidJson;
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidJson;
    var remaining: usize = 4096;
    checkValueBounds(parsed.value, 0, &remaining) catch return error.InstanceLimitExceeded;
}

fn checkValueBounds(value: std.json.Value, depth: usize, remaining: *usize) error{SchemaLimitExceeded}!void {
    if (depth > 64 or remaining.* == 0) return error.SchemaLimitExceeded;
    remaining.* -= 1;
    switch (value) {
        .array => |array| for (array.items) |item| {
            try checkValueBounds(item, depth + 1, remaining);
        },
        .object => |object| {
            var iterator = object.iterator();
            while (iterator.next()) |entry| try checkValueBounds(entry.value_ptr.*, depth + 1, remaining);
        },
        else => {},
    }
}

/// The types an argument written as text can be sent as.
const RepairType = enum { number, integer, boolean, array, object };

const RepairedField = struct {
    name: []const u8,
    json_type: RepairType,
};

const RepairedArguments = struct {
    arguments_json: []const u8,
    /// The top-level fields sent as their schema's type, in argument order.
    fields: []const RepairedField,
};

/// Some models write a number, boolean, array, or object argument as JSON
/// text, such as `"40"` for a `number` field, and an MCP server or SDK host
/// tool that checks types rejects the call. For each top-level argument whose property schema has a
/// single `type` other than `string`, a string that is exactly a value of
/// that type is sent as that value. A schema with such a `type` never accepts
/// a string there, so no value the schema accepts changes. Every other value
/// is left as the model wrote it, and numbers keep their text.
///
/// Null when nothing changes or either input isn't a JSON object, so the
/// caller sends the model's own bytes. Otherwise the arguments to send and
/// the fields that changed, allocated in `arena`.
/// (`tests/e2e/mcp-stdio.test.ts` "typed MCP arguments the model wrote as
/// text reach the server as their schema's types", and
/// `sdk/tests/test-host-tools.mjs` for host tools)
pub fn repairArgumentTypes(arena: Allocator, input_schema_json: []const u8, arguments_json: []const u8) Allocator.Error!?RepairedArguments {
    const limits: Limits = .{};
    if (arguments_json.len > limits.max_argument_bytes or input_schema_json.len > limits.max_schema_bytes) return null;
    var arguments = try parseRepairInput(arena, arguments_json) orelse return null;
    if (arguments != .object) return null;
    const schema = try parseRepairInput(arena, input_schema_json) orelse return null;
    if (schema != .object) return null;
    const properties = schema.object.get("properties") orelse return null;
    if (properties != .object) return null;

    var fields: collections.List(RepairedField) = .empty;
    var entries = arguments.object.iterator();
    while (entries.next()) |entry| {
        if (entry.value_ptr.* != .string) continue;
        const property = properties.object.get(entry.key_ptr.*) orelse continue;
        const json_type = singleRepairType(property) orelse continue;
        entry.value_ptr.* = try decodeAs(arena, entry.value_ptr.string, json_type) orelse continue;
        try fields.append(arena, .{ .name = entry.key_ptr.*, .json_type = json_type });
    }
    if (fields.items.len == 0) return null;
    // The arguments sent stay within the bounds the model's had to meet.
    var remaining: usize = 4096;
    checkValueBounds(arguments, 0, &remaining) catch return null;
    var out: std.Io.Writer.Allocating = .init(arena);
    text_utils.writeJsonCompact(arguments, &out.writer) catch return error.OutOfMemory;
    if (out.written().len > limits.max_argument_bytes) return null;
    return .{ .arguments_json = out.written(), .fields = fields.items };
}

/// Parses JSON with every number kept as its text. Null for text that isn't
/// JSON, and for text nested deeper than a server's JSON may be, whose parse
/// would cost many times its bytes. No arguments that deep pass `checkValueBounds`.
fn parseRepairInput(arena: Allocator, text: []const u8) Allocator.Error!?std.json.Value {
    if (json_depth.exceedsDepth(text, server_json_depth.max_server_json_depth)) return null;
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{
        .parse_numbers = false,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

/// The property's one `type`, when it names a type other than `string`. A
/// list of types, a missing `type`, and `string` or `null` give null.
fn singleRepairType(property: std.json.Value) ?RepairType {
    if (property != .object) return null;
    const kind = property.object.get("type") orelse return null;
    if (kind != .string) return null;
    return std.meta.stringToEnum(RepairType, kind.string);
}

/// `text` as a value of `json_type`, or null when it is not exactly one.
fn decodeAs(arena: Allocator, text: []const u8, json_type: RepairType) Allocator.Error!?std.json.Value {
    switch (json_type) {
        .number, .integer => {
            const number = json_number.Number.parse(arena, text, .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
            if (json_type == .integer and !number.isInteger()) return null;
            return .{ .number_string = text };
        },
        .boolean => {
            if (std.mem.eql(u8, text, "true")) return .{ .bool = true };
            if (std.mem.eql(u8, text, "false")) return .{ .bool = false };
            return null;
        },
        .array, .object => {
            const decoded = try parseRepairInput(arena, text) orelse return null;
            const wanted: std.meta.Tag(std.json.Value) = if (json_type == .array) .array else .object;
            if (std.meta.activeTag(decoded) != wanted) return null;
            return decoded;
        },
    }
}

fn prepareSchema(schema: std.json.Value, object_root: bool) Error!void {
    if (schema != .object) return error.InvalidSchema;
    if (object_root) {
        const kind = schema.object.get("type") orelse return error.InvalidSchema;
        if (kind != .string or !std.mem.eql(u8, kind.string, "object")) return error.InvalidSchema;
    }
    if (schema.object.get("$schema")) |dialect| {
        if (dialect != .string) return error.InvalidSchema;
        const uri = std.mem.trimEnd(u8, dialect.string, "#");
        if (!std.mem.eql(u8, uri, "https://json-schema.org/draft/2020-12/schema") and
            !std.mem.eql(u8, uri, "http://json-schema.org/draft-07/schema")) return error.UnsupportedDialect;
    }
    var remaining: usize = 4096;
    try checkValueBounds(schema, 0, &remaining);
}

/// Parses one tool object from a `tools/list` result, with the same checks a
/// listed page applies. The caller owns the tool.
pub fn parseToolJson(alloc: Allocator, json: []const u8, limits: Limits) Error!Tool {
    if (json_depth.exceedsDepth(json, server_json_depth.max_server_json_depth)) {
        server_json_depth.traceRefused(.tool);
        return error.NestingTooDeep;
    }
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, json, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidTool,
    };
    defer parsed.deinit();
    return parseTool(alloc, parsed.value, limits);
}

fn parseTool(alloc: Allocator, value: std.json.Value, limits: Limits) Error!Tool {
    if (value != .object) return error.InvalidTool;
    const name_value = value.object.get("name") orelse return error.InvalidTool;
    if (name_value != .string or name_value.string.len == 0 or name_value.string.len > limits.max_name_bytes) {
        return error.InvalidTool;
    }
    const description_value = value.object.get("description");
    if (description_value) |description| {
        if (description != .string or description.string.len > limits.max_description_bytes) return error.InvalidTool;
    }
    const title_value = value.object.get("title");
    if (title_value) |title| {
        if (title != .string or title.string.len > limits.max_title_bytes) return error.InvalidTool;
    }
    const input_schema = value.object.get("inputSchema") orelse return error.InvalidTool;
    try prepareSchema(input_schema, true);
    if (value.object.get("outputSchema")) |output_schema| {
        try prepareSchema(output_schema, false);
    }
    if (value.object.get("icons")) |icons| try validateIcons(icons, limits);
    if (value.object.get("annotations")) |annotations| try validateToolAnnotations(annotations, limits);
    if (value.object.get("_meta")) |metadata| if (metadata != .object) return error.InvalidTool;

    const name = try alloc.dupe(u8, name_value.string);
    errdefer mem_utils.free(alloc, name);
    const title = if (title_value) |title| try alloc.dupe(u8, title.string) else null;
    errdefer if (title) |owned| mem_utils.free(alloc, owned);
    const description = try alloc.dupe(u8, if (description_value) |description| description.string else "");
    errdefer mem_utils.free(alloc, description);
    const input_schema_json = try stringifyValueAlloc(alloc, input_schema, limits.max_schema_bytes);
    errdefer mem_utils.free(alloc, input_schema_json);
    const output_schema_json = if (value.object.get("outputSchema")) |output_schema|
        try stringifyValueAlloc(alloc, output_schema, limits.max_schema_bytes)
    else
        null;
    errdefer if (output_schema_json) |owned| mem_utils.free(alloc, owned);
    const icons_json = if (value.object.get("icons")) |icons|
        try stringifyValueAlloc(alloc, icons, limits.max_metadata_bytes)
    else
        null;
    errdefer if (icons_json) |owned| mem_utils.free(alloc, owned);
    const annotations_json = if (value.object.get("annotations")) |annotations|
        try stringifyValueAlloc(alloc, annotations, limits.max_metadata_bytes)
    else
        null;
    errdefer if (annotations_json) |owned| mem_utils.free(alloc, owned);
    const metadata_json = if (value.object.get("_meta")) |metadata|
        try stringifyValueAlloc(alloc, metadata, limits.max_metadata_bytes)
    else
        null;
    errdefer if (metadata_json) |owned| mem_utils.free(alloc, owned);
    return .{
        .name = name,
        .title = title,
        .description = description,
        .input_schema_json = input_schema_json,
        .output_schema_json = output_schema_json,
        .icons_json = icons_json,
        .annotations_json = annotations_json,
        .metadata_json = metadata_json,
    };
}

fn parseProtocolError(alloc: Allocator, value: std.json.Value, limits: Limits) Error!ProtocolError {
    if (value != .object) return error.InvalidEnvelope;
    const code = value.object.get("code") orelse return error.InvalidEnvelope;
    const message = value.object.get("message") orelse return error.InvalidEnvelope;
    const parsed_code: i64 = switch (code) {
        .integer => |number| number,
        .number_string => |number| std.fmt.parseInt(i64, number, 10) catch
            return error.InvalidEnvelope,
        else => return error.InvalidEnvelope,
    };
    if (message != .string or message.string.len > limits.max_description_bytes) {
        return error.InvalidEnvelope;
    }
    const owned_message = try alloc.dupe(u8, message.string);
    errdefer mem_utils.free(alloc, owned_message);
    const data_json = if (value.object.get("data")) |data| data_json: {
        if (server_json_depth.within(data, server_json_depth.max_server_json_depth)) break :data_json try stringifyValueAlloc(alloc, data, limits.max_metadata_bytes);
        server_json_depth.traceRefused(.data);
        break :data_json null;
    } else null;
    return .{ .code = parsed_code, .message = owned_message, .data_json = data_json };
}

fn validateContentItem(alloc: Allocator, value: std.json.Value, limits: Limits) Error!void {
    if (value != .object) return error.InvalidContent;
    const type_value = value.object.get("type") orelse return error.InvalidContent;
    if (type_value != .string) return error.InvalidContent;
    if (value.object.get("annotations")) |annotations| try validateAnnotations(annotations, limits);
    if (value.object.get("_meta")) |metadata| {
        if (metadata != .object) return error.InvalidContent;
        _ = try boundedJsonLength(metadata, limits.max_metadata_bytes);
    }
    if (std.mem.eql(u8, type_value.string, "text")) {
        _ = try requireBoundedString(value.object, "text", limits.max_content_text_bytes);
        return;
    }
    if (std.mem.eql(u8, type_value.string, "image") or std.mem.eql(u8, type_value.string, "audio")) {
        const data = try requireBoundedString(value.object, "data", if (std.mem.eql(u8, type_value.string, "image")) limits.max_image_bytes else limits.max_content_field_bytes);
        _ = try requireBoundedString(value.object, "mimeType", limits.max_title_bytes);
        if (!try validBase64(alloc, data)) return error.InvalidContent;
        return;
    }
    if (std.mem.eql(u8, type_value.string, "resource_link")) {
        try validateResourceLink(alloc, value.object, limits);
        return;
    }
    if (std.mem.eql(u8, type_value.string, "resource")) {
        const resource = value.object.get("resource") orelse return error.InvalidContent;
        try validateEmbeddedResource(alloc, resource, limits);
        return;
    }
    return error.InvalidContent;
}

fn validateResourceLink(alloc: Allocator, object: std.json.ObjectMap, limits: Limits) Error!void {
    _ = try requireBoundedString(object, "uri", limits.max_content_field_bytes);
    _ = try requireBoundedString(object, "name", limits.max_title_bytes);
    try optionalBoundedString(object, "title", limits.max_title_bytes);
    try optionalBoundedString(object, "description", limits.max_description_bytes);
    try optionalBoundedString(object, "mimeType", limits.max_title_bytes);
    if (object.get("icons")) |icons| try validateIcons(icons, limits);
    if (object.get("size")) |size| _ = nonNegativeU64(alloc, size) orelse return error.InvalidContent;
}

fn validateEmbeddedResource(alloc: Allocator, value: std.json.Value, limits: Limits) Error!void {
    if (value != .object) return error.InvalidContent;
    _ = try requireBoundedString(value.object, "uri", limits.max_content_field_bytes);
    try optionalBoundedString(value.object, "mimeType", limits.max_title_bytes);
    if (value.object.get("_meta")) |metadata| {
        if (metadata != .object) return error.InvalidContent;
        _ = try boundedJsonLength(metadata, limits.max_metadata_bytes);
    }
    const text = value.object.get("text");
    const blob = value.object.get("blob");
    if ((text == null) == (blob == null)) return error.InvalidContent;
    if (text) |content| {
        if (content != .string or content.string.len > limits.max_content_text_bytes) {
            return error.InvalidContent;
        }
    }
    if (blob) |content| {
        if (content != .string or content.string.len > limits.max_content_field_bytes or
            !try validBase64(alloc, content.string))
        {
            return error.InvalidContent;
        }
    }
}

fn validateIcons(value: std.json.Value, limits: Limits) Error!void {
    if (value != .array or value.array.items.len > limits.max_icons) return error.InvalidTool;
    for (value.array.items) |icon| {
        if (icon != .object) return error.InvalidTool;
        _ = requireBoundedString(icon.object, "src", limits.max_content_field_bytes) catch return error.InvalidTool;
        optionalBoundedString(icon.object, "mimeType", limits.max_title_bytes) catch return error.InvalidTool;
        if (icon.object.get("sizes")) |sizes| {
            if (sizes != .array or sizes.array.items.len > limits.max_icon_sizes) return error.InvalidTool;
            for (sizes.array.items) |size| {
                if (size != .string or size.string.len > limits.max_title_bytes) return error.InvalidTool;
            }
        }
        if (icon.object.get("theme")) |theme| {
            if (theme != .string or
                (!std.mem.eql(u8, theme.string, "light") and !std.mem.eql(u8, theme.string, "dark")))
            {
                return error.InvalidTool;
            }
        }
    }
}

fn validateToolAnnotations(value: std.json.Value, limits: Limits) Error!void {
    if (value != .object) return error.InvalidTool;
    optionalBoundedString(value.object, "title", limits.max_title_bytes) catch return error.InvalidTool;
    const booleans = [_][]const u8{ "readOnlyHint", "destructiveHint", "idempotentHint", "openWorldHint" };
    for (booleans) |name| if (value.object.get(name)) |hint| if (hint != .bool) return error.InvalidTool;
    _ = try boundedJsonLength(value, limits.max_metadata_bytes);
}

fn validateAnnotations(value: std.json.Value, limits: Limits) Error!void {
    if (value != .object) return error.InvalidContent;
    if (value.object.get("audience")) |audience| {
        if (audience != .array or audience.array.items.len > 2) return error.InvalidContent;
        for (audience.array.items) |role| {
            if (role != .string or
                (!std.mem.eql(u8, role.string, "user") and !std.mem.eql(u8, role.string, "assistant")))
            {
                return error.InvalidContent;
            }
        }
    }
    if (value.object.get("priority")) |priority| {
        const number = jsonNumber(priority) orelse return error.InvalidContent;
        if (number < 0 or number > 1) return error.InvalidContent;
    }
    try optionalBoundedString(value.object, "lastModified", limits.max_title_bytes);
    _ = try boundedJsonLength(value, limits.max_metadata_bytes);
}

fn requireBoundedString(object: std.json.ObjectMap, name: []const u8, max_bytes: usize) Error![]const u8 {
    const value = object.get(name) orelse return error.InvalidContent;
    if (value != .string or value.string.len > max_bytes) return error.InvalidContent;
    return value.string;
}

fn optionalBoundedString(object: std.json.ObjectMap, name: []const u8, max_bytes: usize) Error!void {
    if (object.get(name)) |value| {
        if (value != .string or value.string.len > max_bytes) return error.InvalidContent;
    }
}

fn boundedJsonLength(value: std.json.Value, max_bytes: usize) Error!usize {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    text_utils.writeJsonCompact(value, &counter.writer) catch return error.MetadataLimitExceeded;
    if (counter.fullCount() > max_bytes) return error.MetadataLimitExceeded;
    return @intCast(counter.fullCount());
}

fn stringifyValueAlloc(alloc: Allocator, value: std.json.Value, max_bytes: usize) Error![]u8 {
    var output: std.Io.Writer.Allocating = .init(alloc);
    defer output.deinit();
    text_utils.writeJsonCompact(value, &output.writer) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    if (output.writer.buffered().len > max_bytes) return error.MetadataLimitExceeded;
    return try output.toOwnedSlice();
}

fn validBase64(alloc: Allocator, value: []const u8) Error!bool {
    const decoder = @import("../../shared/base64_decode.zig").standard;
    const decoded_len = decoder.calcSizeForSlice(value) catch return false;
    const decoded = try alloc.alloc(u8, decoded_len);
    defer alloc.free(decoded);
    decoder.decode(decoded, value) catch return false;
    return true;
}

fn nonNegativeU64(alloc: Allocator, value: std.json.Value) ?u64 {
    const parsed = json_number.fromValue(alloc, value, .{}) catch return null;
    if (parsed == null) return null;
    var number = parsed.?;
    defer number.deinit(alloc);
    const result = number.toNonNegativeUsize() orelse return null;
    return std.math.cast(u64, result);
}

fn jsonNumber(value: std.json.Value) ?f64 {
    return switch (value) {
        .integer => |number| @floatFromInt(number),
        .float => |number| if (std.math.isFinite(number)) number else null,
        .number_string => |number| std.fmt.parseFloat(f64, number) catch null,
        else => null,
    };
}

fn checkToolParsingAllocationFailures(alloc: Allocator) !void {
    var tool = try parseToolJson(
        alloc,
        \\{"name":"echo","title":"Echo","description":"Echo input","icons":[{"src":"data:image/png;base64,AA=="}],"annotations":{"readOnlyHint":true},"inputSchema":{"type":"object","properties":{"text":{"type":"string"}},"required":["text"]},"outputSchema":{"type":"object"},"_meta":{"vendor":"test"}}
    ,
        .{},
    );
    defer tool.deinit(alloc);
    var outcome = try parseCallOutcome(
        alloc,
        \\{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"image","data":"AA==","mimeType":"image/png"}],"structuredContent":{}}}
    ,
        .modern,
        tool.output_schema_json,
        64 * 1024,
        .{},
    );
    defer outcome.deinit(alloc);
}

test "tool protocol parsing releases every allocation failure path" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkToolParsingAllocationFailures,
        .{},
    );
}

test "MCP tool call results preserve content types errors and server output" {
    const alloc = std.testing.allocator;
    var outcome = try parseCallOutcome(
        alloc,
        \\{"jsonrpc":"2.0","id":1,"result":{"resultType":"complete","content":[{"type":"text","text":"ok"},{"type":"image","data":"AA==","mimeType":"image/png"},{"type":"audio","data":"AA==","mimeType":"audio/wav"},{"type":"resource_link","uri":"file:///a","name":"a"},{"type":"resource","resource":{"uri":"file:///b","text":"body"}},{"type":"resource","resource":{"uri":"file:///c","blob":"AA=="}}],"structuredContent":[1,2],"isError":false}}
    ,
        .modern,
        \\{"type":"array","items":{"type":"integer"}}
    ,
        64 * 1024,
        .{},
    );
    defer outcome.deinit(alloc);
    try std.testing.expect(!outcome.complete.is_error);
    try std.testing.expect(std.mem.find(u8, outcome.complete.result_json, "resource_link") != null);

    var error_outcome = try parseCallOutcome(
        alloc,
        \\{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"No active project"}],"isError":true}}
    ,
        .legacy,
        \\{"type":"object","properties":{"result":{"type":"string"}},"required":["result"]}
    ,
        64 * 1024,
        .{},
    );
    defer error_outcome.deinit(alloc);
    try std.testing.expect(error_outcome.complete.is_error);
    try std.testing.expect(std.mem.find(
        u8,
        error_outcome.complete.result_json,
        "No active project",
    ) != null);

    var different_output = try parseCallOutcome(alloc,
        \\{"jsonrpc":"2.0","id":3,"result":{"content":[],"structuredContent":"server result"}}
    , .modern, "{\"type\":\"array\"}", 64 * 1024, .{});
    defer different_output.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, different_output.complete.result_json, "server result") != null);
}

test "tool argument boundary leaves semantic validation to the server" {
    try validateArguments(std.testing.allocator, "{\"email\":42,\"optional_header\":null}", .{});
    try std.testing.expectError(error.InvalidJson, validateArguments(std.testing.allocator, "[]", .{}));
    try std.testing.expectError(error.InvalidJson, validateArguments(std.testing.allocator, "{", .{}));
    try std.testing.expectError(error.InstanceLimitExceeded, validateArguments(std.testing.allocator, "{}", .{ .max_argument_bytes = 1 }));
}

/// `{"a":` and `levels` nested arrays, closed when `closed`: arguments `levels + 1` deep.
fn nestedArguments(alloc: Allocator, levels: usize, closed: bool) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(alloc);
    try text.appendSlice(alloc, "{\"a\":");
    try text.appendNTimes(alloc, '[', levels);
    if (closed) {
        try text.appendNTimes(alloc, ']', levels);
        try text.append(alloc, '}');
    }
    return text.toOwnedSlice(alloc);
}

test "tool arguments validate as before up to a server's depth limit, and past it are too deep whether or not they parse" {
    const alloc = std.testing.allocator;
    for ([_]struct { usize, bool, ?Error }{
        // The object is one level and `checkValueBounds` takes 64 more.
        .{ 64, true, null },
        .{ 65, true, error.InstanceLimitExceeded },
        .{ server_json_depth.max_server_json_depth - 1, true, error.InstanceLimitExceeded },
        .{ server_json_depth.max_server_json_depth, true, error.InstanceLimitExceeded },
        .{ 10, false, error.InvalidJson },
        .{ server_json_depth.max_server_json_depth - 1, false, error.InvalidJson },
        .{ server_json_depth.max_server_json_depth, false, error.InstanceLimitExceeded },
    }) |case| {
        const levels, const closed, const expected = case;
        const arguments = try nestedArguments(alloc, levels, closed);
        defer alloc.free(arguments);
        if (expected) |err| {
            try std.testing.expectError(err, validateArguments(alloc, arguments, .{}));
        } else try validateArguments(alloc, arguments, .{});
    }
}

test "tool arguments nested past a server's depth limit cost their check less memory than their own bytes" {
    const alloc = std.testing.allocator;
    // Within the 1 MiB the arguments may take; parsed, each level takes many times its two bytes.
    const arguments = try nestedArguments(alloc, 500_000, true);
    defer alloc.free(arguments);
    var live: testing_allocator.LiveBytes = .{ .child = testing_allocator.no_resize };
    try std.testing.expectError(error.InstanceLimitExceeded, validateArguments(live.allocator(), arguments, .{}));
    if (live.peak > arguments.len) {
        std.debug.print("the check held {d} bytes at most, over the arguments' {d}\n", .{ live.peak, arguments.len });
        return error.TestPeakOverLimit;
    }
}

test "tool call content rejects malformed payloads and enforces item limits" {
    const alloc = std.testing.allocator;
    const malformed = [_][]const u8{
        \\{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text"}]}}
        ,
        \\{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"image","data":"A..A","mimeType":"image/png"}]}}
        ,
        \\{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"audio","data":"AA=="}]}}
        ,
        \\{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"resource_link","uri":"file:///a"}]}}
        ,
        \\{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"resource","resource":{"uri":"file:///a","text":"x","blob":"AA=="}}]}}
        ,
    };
    for (malformed) |response| {
        try std.testing.expectError(
            error.InvalidContent,
            parseCallOutcome(alloc, response, .modern, null, 64 * 1024, .{}),
        );
    }
    try std.testing.expectError(
        error.InvalidContent,
        parseCallOutcome(
            alloc,
            \\{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"a"},{"type":"text","text":"b"}]}}
        ,
            .modern,
            null,
            64 * 1024,
            .{ .max_content_items = 1 },
        ),
    );
}

test "tool call outcomes distinguish protocol and tool results, and refuse an input_required one" {
    const alloc = std.testing.allocator;
    var protocol_failure = try parseCallOutcome(
        alloc,
        \\{"jsonrpc":"2.0","id":1,"error":{"code":-32602,"message":"bad args","data":{"field":"x"}}}
    ,
        .modern,
        null,
        4096,
        .{},
    );
    defer protocol_failure.deinit(alloc);
    try std.testing.expectEqual(@as(i64, -32602), protocol_failure.protocol_failure.code);

    var tool_failure = try parseCallOutcome(
        alloc,
        \\{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"try again"}],"isError":true}}
    ,
        .modern,
        null,
        4096,
        .{},
    );
    defer tool_failure.deinit(alloc);
    try std.testing.expect(tool_failure.complete.is_error);

    // A round is read once, by the engine (`src/mcp/protocol/mrtr.zig`); this reader never takes one.
    try std.testing.expectError(error.UnsupportedResultType, parseCallOutcome(
        alloc,
        \\{"jsonrpc":"2.0","id":3,"result":{"resultType":"input_required","inputRequests":{"confirm":{"method":"elicitation/create","params":{"message":"Continue?","requestedSchema":{"type":"object","properties":{"confirmed":{"type":"boolean"}}}}}},"requestState":"opaque"}}
    ,
        .modern,
        null,
        4096,
        .{},
    ));
}

test "a text item may be as large as the whole result, and other fields keep their limit" {
    const alloc = std.testing.allocator;
    const limits: Limits = .{};
    const big = try alloc.alloc(u8, 1536 * 1024);
    defer alloc.free(big);
    @memset(big, 'a');
    const text = try alloc.print("{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"content\":[{{\"type\":\"text\",\"text\":\"{s}\"}}]}}}}", .{big});
    defer alloc.free(text);
    var outcome = try parseCallOutcome(alloc, text, .modern, null, limits.max_content_text_bytes, limits);
    outcome.deinit(alloc);
    const resource = try alloc.print("{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"content\":[{{\"type\":\"resource\",\"resource\":{{\"uri\":\"file:///big.txt\",\"text\":\"{s}\"}}}}]}}}}", .{big});
    defer alloc.free(resource);
    outcome = try parseCallOutcome(alloc, resource, .modern, null, limits.max_content_text_bytes, limits);
    outcome.deinit(alloc);
    const link = try alloc.print("{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"content\":[{{\"type\":\"resource_link\",\"uri\":\"{s}\",\"name\":\"n\"}}]}}}}", .{big});
    defer alloc.free(link);
    try std.testing.expectError(error.InvalidContent, parseCallOutcome(alloc, link, .modern, null, limits.max_content_text_bytes, limits));
    const huge = try alloc.alloc(u8, limits.max_content_text_bytes + 1);
    defer alloc.free(huge);
    @memset(huge, 'a');
    const over = try alloc.print("{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"content\":[{{\"type\":\"text\",\"text\":\"{s}\"}}]}}}}", .{huge});
    defer alloc.free(over);
    try std.testing.expectError(error.InvalidContent, parseCallOutcome(alloc, over, .modern, null, limits.max_content_text_bytes, limits));
}

const repair_test_schema =
    \\{"type":"object","properties":{
    \\"text":{"type":"string"},"limit":{"type":"number"},"count":{"type":"integer"},"verbose":{"type":"boolean"},
    \\"queries":{"type":"array","items":{"oneOf":[{"type":"string"},{"type":"object"}]}},"filter":{"type":"object"},
    \\"either":{"type":["string","number"]},"nullable":{"type":["integer","null"]},
    \\"branches":{"anyOf":[{"type":"number"},{"type":"boolean"}]},"untyped":{},"nothing":{"type":"null"}}}
;

/// Repairs `arguments` against `repair_test_schema` and compares the
/// arguments sent with `expected`; null expects the model's own bytes.
fn expectRepair(arguments: []const u8, expected: ?[]const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const repaired = try repairArgumentTypes(arena_state.allocator(), repair_test_schema, arguments);
    if (expected) |wanted| {
        const sent = repaired orelse {
            std.debug.print("no repair of {s}\n", .{arguments});
            return error.TestExpectedRepair;
        };
        try std.testing.expectEqualStrings(wanted, sent.arguments_json);
    } else if (repaired) |sent| {
        std.debug.print("unexpected repair of {s} to {s}\n", .{ arguments, sent.arguments_json });
        return error.TestUnexpectedRepair;
    }
}

/// `{"<field>":"<text>"}`, with the text escaped as a JSON string.
fn oneStringArgument(alloc: Allocator, field: []const u8, text: []const u8) ![]u8 {
    return alloc.print("{{\"{s}\":{f}}}", .{ field, std.json.fmt(text, .{}) });
}

test "MCP argument repair sends text as the one non-string type its schema names" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const repaired = (try repairArgumentTypes(arena_state.allocator(), repair_test_schema,
        \\{"text":"40","limit":"40","count":"7","verbose":"true","queries":"[\"sum:a{*}\"]","filter":"{\"env\":\"prod\"}"}
    )).?;
    try std.testing.expectEqualStrings(
        \\{"text":"40","limit":40,"count":7,"verbose":true,"queries":["sum:a{*}"],"filter":{"env":"prod"}}
    , repaired.arguments_json);
    const fields = [_]RepairedField{
        .{ .name = "limit", .json_type = .number },
        .{ .name = "count", .json_type = .integer },
        .{ .name = "verbose", .json_type = .boolean },
        .{ .name = "queries", .json_type = .array },
        .{ .name = "filter", .json_type = .object },
    };
    try std.testing.expectEqual(fields.len, repaired.fields.len);
    for (fields, repaired.fields) |wanted, field| {
        try std.testing.expectEqualStrings(wanted.name, field.name);
        try std.testing.expectEqual(wanted.json_type, field.json_type);
    }

    try expectRepair("{\"limit\":\"4.5\",\"count\":\"4.0\"}", "{\"limit\":4.5,\"count\":4.0}");
    try expectRepair("{\"limit\":\"-0\",\"count\":\"1e3\"}", "{\"limit\":-0,\"count\":1e3}");
    try expectRepair("{\"verbose\":\"false\"}", "{\"verbose\":false}");
    // A number keeps every digit the model wrote.
    try expectRepair(
        "{\"count\":\"123456789012345678901234567890\",\"limit\":\"1.000000000000000000001\"}",
        "{\"count\":123456789012345678901234567890,\"limit\":1.000000000000000000001}",
    );
    try expectRepair("{\"queries\":\"[]\",\"filter\":\"{}\"}", "{\"queries\":[],\"filter\":{}}");
}

test "MCP argument repair keeps text that isn't exactly a value of the field's type" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const kept = [_]struct { []const u8, []const []const u8 }{
        .{ "limit", &.{ "", " 40", "40 ", "0x10", "NaN", "Infinity", "+1", "01", "1.", ".5", "forty", "1e", "--1" } },
        .{ "count", &.{ "4.5", "1e-1", "7 ", "seven" } },
        .{ "verbose", &.{ "True", "TRUE", "yes", "1", "", " true", "null" } },
        .{ "queries", &.{ "[1", "{}", "1", "null", "\"[]\"", "" } },
        .{ "filter", &.{ "[1]", "{", "null", "\"x\"", "{\"a\":1}x", "" } },
    };
    for (kept) |case| {
        for (case[1]) |text| try expectRepair(try oneStringArgument(arena, case[0], text), null);
    }
}

test "MCP argument repair keeps every string its schema could accept" {
    // A string field, a type list, anyOf branches, no type, a null type, and
    // a field the schema doesn't name.
    try expectRepair(
        \\{"text":"40","either":"40","nullable":"40","branches":"40","untyped":"true","nothing":"null","unknown":"40"}
    , null);
    // Nested text stays as written, even where it holds a number.
    try expectRepair("{\"queries\":[\"40\",{\"count\":\"7\"}],\"filter\":{\"limit\":\"40\"}}", null);
    try expectRepair("{\"queries\":\"[\\\"40\\\"]\"}", "{\"queries\":[\"40\"]}");
}

test "MCP argument repair sends the model's bytes when nothing changes" {
    try expectRepair("{\"limit\":40,\"count\":7,\"verbose\":true,\"queries\":[],\"filter\":{}}", null);
    try expectRepair("{}", null);
    try expectRepair("[\"40\"]", null);
    try expectRepair("\"40\"", null);
    try expectRepair("{\"limit\":\"40\"", null);
    try expectRepair("", null);

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const arguments = "{\"limit\":\"40\"}";
    for ([_][]const u8{ "", "{", "[]", "{\"type\":\"object\"}", "{\"type\":\"object\",\"properties\":[]}", "{\"properties\":{\"limit\":\"number\"}}" }) |schema| {
        try std.testing.expect((try repairArgumentTypes(arena, schema, arguments)) == null);
    }
}

test "MCP argument repair keeps a decoded value past the argument bounds" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // 64 levels of arrays fit under the top-level object; 65 do not.
    for ([_]struct { usize, bool }{ .{ 64, true }, .{ 65, false } }) |case| {
        const depth, const fits = case;
        var text: std.ArrayList(u8) = .empty;
        try text.appendNTimes(arena, '[', depth);
        try text.appendNTimes(arena, ']', depth);
        const repaired = try repairArgumentTypes(arena, repair_test_schema, try oneStringArgument(arena, "queries", text.items));
        try std.testing.expectEqual(fits, repaired != null);
    }
    // 4096 values in all.
    for ([_]struct { usize, bool }{ .{ 4094, true }, .{ 4095, false } }) |case| {
        const items, const fits = case;
        var text: std.ArrayList(u8) = .empty;
        try text.append(arena, '[');
        for (0..items) |index| try text.appendSlice(arena, if (index == 0) "0" else ",0");
        try text.append(arena, ']');
        const repaired = try repairArgumentTypes(arena, repair_test_schema, try oneStringArgument(arena, "queries", text.items));
        try std.testing.expectEqual(fits, repaired != null);
    }
}

test "MCP argument repair reads text as deep as a server may send, and no deeper" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { usize, bool }{
        .{ server_json_depth.max_server_json_depth, true },
        .{ server_json_depth.max_server_json_depth + 1, false },
    }) |case| {
        const depth, const read = case;
        var text: std.ArrayList(u8) = .empty;
        try text.appendNTimes(arena, '[', depth);
        try text.appendNTimes(arena, ']', depth);
        try std.testing.expectEqual(read, (try parseRepairInput(arena, text.items)) != null);
    }
}

/// The most bytes `repairArgumentTypes` holds at once for `arguments`, which it must send as the model wrote them.
fn unrepairedPeakBytes(arguments: []const u8) !usize {
    var live: testing_allocator.LiveBytes = .{ .child = testing_allocator.no_resize };
    var arena_state: std.heap.ArenaAllocator = .init(live.allocator());
    defer arena_state.deinit();
    try std.testing.expect((try repairArgumentTypes(arena_state.allocator(), repair_test_schema, arguments)) == null);
    return live.peak;
}

test "MCP argument repair holds no more memory for text nested past a server's depth limit than for text that is not JSON" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Within the 1 MiB the arguments may take; parsed, each level takes many times its two bytes.
    const levels = 250_000;
    var deep: std.ArrayList(u8) = .empty;
    try deep.appendNTimes(arena, '[', levels);
    try deep.appendNTimes(arena, ']', levels);
    const not_json = try arena.dupe(u8, deep.items);
    @memset(not_json, 'x');

    const deep_peak = try unrepairedPeakBytes(try oneStringArgument(arena, "queries", deep.items));
    const not_json_peak = try unrepairedPeakBytes(try oneStringArgument(arena, "queries", not_json));
    if (deep_peak > not_json_peak) {
        std.debug.print("a deep text held {d} bytes at most, over the {d} of a text that is not JSON\n", .{ deep_peak, not_json_peak });
        return error.TestPeakOverLimit;
    }
}

fn repairArgumentTypesAllocationFailures(alloc: Allocator) !void {
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    _ = try repairArgumentTypes(arena_state.allocator(), repair_test_schema,
        \\{"limit":"40","count":"7","verbose":"true","queries":"[\"a\",{\"b\":[1]}]","filter":"{\"env\":\"prod\"}","text":"x"}
    );
}

test "MCP argument repair reports running out of memory instead of sending the model's text" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, repairArgumentTypesAllocationFailures, .{});
}

const fuzz_repair_schema =
    \\{"type":"object","properties":{"s":{"type":"string"},"n":{"type":"number"},"i":{"type":"integer"},
    \\"b":{"type":"boolean"},"a":{"type":"array"},"o":{"type":"object"},"l":{"type":["string","number"]},"u":{}}}
;
const fuzz_repair_fields = [_][]const u8{ "s", "n", "i", "b", "a", "o", "l", "u", "x" };
const fuzz_repair_pieces = [_][]const u8{
    "40", "-0",        "4.5", "4.0",       "1e3", "1e-1", "01",   " 40",   "0x10", "true",                           "false",     "True",
    "[]", "[1,\"a\"]", "{}",  "{\"a\":1}", "[",   "{",    "null", "\"x\"", "NaN",  "123456789012345678901234567890", "[[[[1]]]]", "",
};

/// The most bytes of an input that `fuzzArgumentRepair` reads. A saved input past it
/// reads as empty.
const mcp_argument_repair_buffer_bytes = 512;

fn fuzzArgumentRepair(_: void, smith: *std.testing.Smith) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var raw: [mcp_argument_repair_buffer_bytes]u8 = undefined;
    const text = raw[0..smith.slice(&raw)];
    // The bytes as the arguments, and as a schema.
    try expectRepairLaws(arena, fuzz_repair_schema, text);
    try expectRepairLaws(arena, text, "{\"n\":\"40\",\"a\":\"[]\"}");

    // Each field gets nothing, the bytes or a piece as a string, or a piece as
    // JSON when it is JSON.
    var arguments: std.Io.Writer.Allocating = .init(arena);
    try arguments.writer.writeByte('{');
    var first = true;
    for (fuzz_repair_fields) |field| {
        const choice = smith.valueRangeAtMost(u8, 0, 3);
        if (choice == 0) continue;
        const piece = fuzz_repair_pieces[smith.index(fuzz_repair_pieces.len)];
        const value = switch (choice) {
            1 => try jsonStringAlloc(arena, text),
            2 => try jsonStringAlloc(arena, piece),
            else => if ((try parseRepairInput(arena, piece)) != null) piece else try jsonStringAlloc(arena, piece),
        };
        if (!first) try arguments.writer.writeByte(',');
        first = false;
        try arguments.writer.print("\"{s}\":{s}", .{ field, value });
    }
    try arguments.writer.writeByte('}');
    try expectRepairLaws(arena, fuzz_repair_schema, arguments.written());
}

fn jsonStringAlloc(arena: Allocator, text: []const u8) ![]u8 {
    return arena.print("{f}", .{std.json.fmt(text, .{})});
}

/// What holds for every repair: an object goes out with the same fields in
/// the same order; only the fields it names change, each from text to a
/// value of the one non-string type its schema names; the rest are as the
/// model wrote them; and repairing the result changes nothing more.
fn expectRepairLaws(arena: Allocator, schema_json: []const u8, arguments_json: []const u8) !void {
    const repaired = try repairArgumentTypes(arena, schema_json, arguments_json) orelse return;
    try std.testing.expect(repaired.fields.len > 0);
    const before = (try parseRepairInput(arena, arguments_json)).?;
    const after = (try parseRepairInput(arena, repaired.arguments_json)) orelse return error.TestRepairNotJson;
    try std.testing.expect(before == .object and after == .object);
    try std.testing.expectEqual(before.object.count(), after.object.count());
    const properties = (try parseRepairInput(arena, schema_json)).?.object.get("properties").?.object;
    var changed: usize = 0;
    for (before.object.keys(), before.object.values(), after.object.keys(), after.object.values()) |name, old, new_name, new| {
        try std.testing.expectEqualStrings(name, new_name);
        const field = for (repaired.fields) |candidate| {
            if (std.mem.eql(u8, candidate.name, name)) break candidate;
        } else null;
        if (field) |repair| {
            changed += 1;
            try std.testing.expect(old == .string);
            try std.testing.expectEqual(singleRepairType(properties.get(name).?).?, repair.json_type);
            try std.testing.expect(switch (repair.json_type) {
                .number, .integer => new == .number_string and std.mem.eql(u8, new.number_string, old.string),
                .boolean => new == .bool,
                .array => new == .array,
                .object => new == .object,
            });
        } else {
            var old_text: std.Io.Writer.Allocating = .init(arena);
            var new_text: std.Io.Writer.Allocating = .init(arena);
            try text_utils.writeJsonCompact(old, &old_text.writer);
            try text_utils.writeJsonCompact(new, &new_text.writer);
            try std.testing.expectEqualStrings(old_text.written(), new_text.written());
        }
    }
    try std.testing.expectEqual(repaired.fields.len, changed);
    try std.testing.expect((try repairArgumentTypes(arena, schema_json, repaired.arguments_json)) == null);
}

test "MCP argument repair keeps its laws on fuzzed schemas and arguments" {
    // Each field's choice (0 none, 1 the bytes, 2 a piece as a string, 3 a piece as JSON) and piece, in the
    // order of `fuzz_repair_fields`: s n i b a o l u x. First values of the wrong type for every field
    // ("40" as JSON for s, "4.5", "4.0", "true", "[1,\"a\"]" and "{}" as strings, "40" and null as JSON,
    // the bytes), then strings that are not quite numbers, booleans or arrays ("0x10", "01", "True", "[").
    const tails: []const []const @import("fuzz_seed").Read = &.{
        &.{},
        &.{ .{ .int = 3 }, .{ .int = 0 }, .{ .int = 2 }, .{ .int = 2 }, .{ .int = 2 }, .{ .int = 3 }, .{ .int = 2 }, .{ .int = 9 }, .{ .int = 2 }, .{ .int = 13 }, .{ .int = 2 }, .{ .int = 14 }, .{ .int = 3 }, .{ .int = 0 }, .{ .int = 3 }, .{ .int = 18 }, .{ .int = 1 }, .{ .int = 0 } },
        &.{ .{ .int = 0 }, .{ .int = 2 }, .{ .int = 8 }, .{ .int = 2 }, .{ .int = 6 }, .{ .int = 2 }, .{ .int = 11 }, .{ .int = 2 }, .{ .int = 16 } },
    };
    const seeds = @import("fuzz_seed").slicesThen(.{
        "",
        "40",
        "{\"n\":\"40\",\"i\":\"4.5\",\"b\":\"true\",\"a\":\"[1]\",\"o\":\"{}\",\"s\":\"40\",\"l\":\"40\"}",
        "{\"type\":\"object\",\"properties\":{\"n\":{\"type\":\"number\"},\"a\":{\"type\":\"array\"}}}",
        "[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[1]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]",
    }, tails);
    try @import("fuzz_seed").expectSeedsReadWhole({}, fuzzArgumentRepair, &seeds);
    try std.testing.fuzz({}, fuzzArgumentRepair, .{ .corpus = &(seeds ++ @import("fuzz_corpus").mcp_argument_repair.*) });
}

test "every saved input of the mcp_argument_repair fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").mcp_argument_repair, mcp_argument_repair_buffer_bytes);
}

// A server's JSON is written again by `std.json.Stringify`, which holds 256 levels in a safe build, so a
// result or a listed tool nested past 128 levels is refused (`src/core/mcp/server_json_depth.zig`).

const depth_testing = @import("../server_json_depth_testing.zig");

fn expectResultRefused(response: []const u8) !void {
    const alloc = std.testing.allocator;
    var outcome = parseCallOutcome(alloc, response, .legacy, null, 4 * 1024 * 1024, .{}) catch |err| {
        try std.testing.expectEqualStrings("NestingTooDeep", @errorName(err));
        return;
    };
    outcome.deinit(alloc);
    return error.TestUnexpectedResult;
}

fn expectResultAccepted(response: []const u8) !void {
    const alloc = std.testing.allocator;
    var outcome = try parseCallOutcome(alloc, response, .legacy, null, 4 * 1024 * 1024, .{});
    defer outcome.deinit(alloc);
    try std.testing.expect(outcome == .complete);
    try std.testing.expect(std.mem.find(u8, outcome.complete.result_json, "\"text\":\"ok") != null);
}

fn expectToolRefused(json: []const u8) !void {
    const alloc = std.testing.allocator;
    var tool = parseToolJson(alloc, json, .{}) catch |err| {
        try std.testing.expectEqualStrings("NestingTooDeep", @errorName(err));
        return;
    };
    tool.deinit(alloc);
    return error.TestUnexpectedResult;
}

const depth_shapes = [_]depth_testing.Shape{ .objects, .arrays, .mixed };
const result_sites = [_]depth_testing.Site{ .structured, .content_meta, .content_annotations };
const tool_sites = [_]depth_testing.Site{ .tool_meta, .tool_annotations, .tool_icons };

test "a result nested one level past the limit is refused whatever its site and shape" {
    const alloc = std.testing.allocator;
    for (result_sites) |site| for (depth_shapes) |shape| for ([_]usize{ 129, 200, 256 }) |depth| {
        const response = try depth_testing.response(alloc, site, depth, shape);
        defer alloc.free(response);
        try expectResultRefused(response);
    };
}

test "a result nested 300 levels deep is refused and does not abort" {
    const alloc = std.testing.allocator;
    // 257 levels or more abort `std.json.Stringify` in a safe build, so without the check this test aborts there.
    for (result_sites) |site| for ([_]usize{ 257, 300, 2000 }) |depth| {
        const response = try depth_testing.response(alloc, site, depth, .objects);
        defer alloc.free(response);
        try expectResultRefused(response);
    };
}

test "a result nested 127 and 128 levels deep is accepted whole whatever its site and shape" {
    const alloc = std.testing.allocator;
    for (result_sites) |site| for (depth_shapes) |shape| for ([_]usize{ 4, 64, 127, 128 }) |depth| {
        const response = try depth_testing.response(alloc, site, depth, shape);
        defer alloc.free(response);
        try expectResultAccepted(response);
    };
}

test "a listed tool nested one level past the limit is refused whatever its site and shape" {
    const alloc = std.testing.allocator;
    for (tool_sites) |site| for (depth_shapes) |shape| for ([_]usize{ 129, 200, 256 }) |depth| {
        const json = try depth_testing.tool(alloc, site, depth, shape);
        defer alloc.free(json);
        try expectToolRefused(json);
    };
}

test "a listed tool nested 300 levels deep is refused and does not abort" {
    const alloc = std.testing.allocator;
    // 257 levels or more abort `std.json.Stringify` in a safe build, so without the check this test aborts there.
    for (tool_sites) |site| for ([_]usize{ 258, 300, 2000 }) |depth| {
        const json = try depth_testing.tool(alloc, site, depth, .objects);
        defer alloc.free(json);
        try expectToolRefused(json);
    };
}

test "a listed tool nested 127 and 128 levels deep is kept whatever its site and shape" {
    const alloc = std.testing.allocator;
    for (tool_sites) |site| for (depth_shapes) |shape| for ([_]usize{ 4, 64, 127, 128 }) |depth| {
        const json = try depth_testing.tool(alloc, site, depth, shape);
        defer alloc.free(json);
        var tool = try parseToolJson(alloc, json, .{});
        defer tool.deinit(alloc);
        try std.testing.expectEqualStrings("deep", tool.name);
    };
}

test "an input schema nested past 64 levels is refused as a schema while the tool fits the server limit, and as too deep past it" {
    const alloc = std.testing.allocator;
    {
        const schema = try depth_testing.text(alloc, 65, .objects, true);
        defer alloc.free(schema);
        const json = try alloc.print("{{\"name\":\"deep\",\"inputSchema\":{{\"type\":\"object\",\"x\":{s}}}}}", .{schema});
        defer alloc.free(json);
        try std.testing.expectError(error.SchemaLimitExceeded, parseToolJson(alloc, json, .{}));
    }
    for ([_]usize{ 129, 300 }) |depth| {
        const schema = try depth_testing.text(alloc, depth, .objects, true);
        defer alloc.free(schema);
        const json = try alloc.print("{{\"name\":\"deep\",\"inputSchema\":{{\"type\":\"object\",\"x\":{s}}}}}", .{schema});
        defer alloc.free(json);
        try std.testing.expectError(error.NestingTooDeep, parseToolJson(alloc, json, .{}));
    }
}

test "nesting inside a string is not nesting, and a wide shallow result is unchanged" {
    const alloc = std.testing.allocator;
    const brackets = try alloc.alloc(u8, 5000);
    defer alloc.free(brackets);
    @memset(brackets, '[');
    const in_string = try alloc.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"content\":[{{\"type\":\"text\",\"text\":\"ok {s}\"}}]}}}}",
        .{brackets},
    );
    defer alloc.free(in_string);
    try expectResultAccepted(in_string);

    const filler = try alloc.alloc(u8, 1024 * 1024 - 4096);
    defer alloc.free(filler);
    @memset(filler, 'w');
    const wide = try alloc.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"content\":[{{\"type\":\"text\",\"text\":\"ok {s}\"}}]}}}}",
        .{filler},
    );
    defer alloc.free(wide);
    var outcome = try parseCallOutcome(alloc, wide, .legacy, null, 4 * 1024 * 1024, .{});
    defer outcome.deinit(alloc);
    try std.testing.expect(outcome.complete.result_json.len > filler.len);
    try std.testing.expect(std.mem.endsWith(u8, outcome.complete.result_json, "\"}]}"));
}

test "a successful result at depth 3 gives the same bytes as before the limit" {
    const alloc = std.testing.allocator;
    var outcome = try parseCallOutcome(
        alloc,
        \\{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"ok","annotations":{"audience":["user"]}}],"structuredContent":{"a":[1,2]}}}
    ,
        .legacy,
        null,
        64 * 1024,
        .{},
    );
    defer outcome.deinit(alloc);
    try std.testing.expectEqualStrings(
        \\{"content":[{"type":"text","text":"ok","annotations":{"audience":["user"]}}],"structuredContent":{"a":[1,2]}}
    , outcome.complete.result_json);
}

test "many results at the limit and 1 MiB wide, and many refused ones, in a row keep memory bounded" {
    const alloc = std.testing.allocator;
    const filler = try alloc.alloc(u8, 1024 * 1024);
    defer alloc.free(filler);
    @memset(filler, 'w');
    // The wide part sits in the text, and the nesting is the structured content: the result is at the limit.
    const nested = try depth_testing.text(alloc, 127, .objects, true);
    defer alloc.free(nested);
    const wide = try alloc.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"content\":[{{\"type\":\"text\",\"text\":\"ok {s}\"}}],\"structuredContent\":{s}}}}}",
        .{ filler, nested },
    );
    defer alloc.free(wide);
    const refused = try depth_testing.response(alloc, .structured, 2000, .objects);
    defer alloc.free(refused);
    for (0..60) |round| {
        // Each call frees what it holds when it ends, accepted or refused (the testing allocator checks).
        var outcome = try parseCallOutcome(alloc, wide, .legacy, null, 4 * 1024 * 1024, .{});
        outcome.deinit(alloc);
        if (round % 2 == 0) try expectResultRefused(refused);
    }
}

const DepthScript = struct {
    bytes: []const u8,
    at: usize = 0,

    fn next(s: *DepthScript) u8 {
        if (s.at >= s.bytes.len) return 0;
        defer s.at += 1;
        return s.bytes[s.at];
    }
};

/// The most bytes of an input that `fuzzJsonDepth` reads. A saved input past it
/// reads as empty.
const mcp_json_depth_buffer_bytes = 8;

/// A fuzzed server JSON of a chosen site, shape and depth reaches its entry point. Whatever depth it has, the
/// entry returns, never aborts, refuses it past 128 levels as nested too deep, and keeps it up to 128.
fn fuzzJsonDepth(_: void, smith: *std.testing.Smith) !void {
    var buffer: [mcp_json_depth_buffer_bytes]u8 = undefined;
    const len = smith.slice(&buffer);
    var script: DepthScript = .{ .bytes = buffer[0..len] };
    const alloc = std.testing.allocator;
    const site_number = script.next() % 7;
    const shape: depth_testing.Shape = @fromBackingInt(@intCast(script.next() % 3));
    const low: usize = script.next();
    const high: usize = script.next();
    const depth = 4 + (low | high << 8) % 3000;
    const expected_refused = depth > 128;

    switch (site_number) {
        0...2 => {
            const response = try depth_testing.response(alloc, @fromBackingInt(@intCast(site_number)), depth, shape);
            defer alloc.free(response);
            if (expected_refused) try expectResultRefused(response) else try expectResultAccepted(response);
        },
        3...5 => {
            const json = try depth_testing.tool(alloc, @fromBackingInt(@intCast(site_number)), depth, shape);
            defer alloc.free(json);
            if (expected_refused) try expectToolRefused(json) else {
                var tool = try parseToolJson(alloc, json, .{});
                tool.deinit(alloc);
            }
        },
        else => {
            const elicitation = @import("../elicitation.zig");
            const params = try depth_testing.elicitationMeta(alloc, depth, shape);
            defer alloc.free(params);
            var request = elicitation.parseRequest(alloc, .modern_mcp, params, .{}) catch |err| {
                try std.testing.expect(expected_refused);
                try std.testing.expectEqualStrings("LimitExceeded", @errorName(err));
                return;
            };
            defer request.deinit(alloc);
            try std.testing.expect(!expected_refused);
        },
    }
}

test "a server's JSON is refused past 128 levels and kept up to it, whatever its site, shape and depth, on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzJsonDepth, .{
        .corpus = &(.{""} ++ @import("fuzz_corpus").mcp_json_depth.*),
    });
}

test "every saved input of the mcp_json_depth fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").mcp_json_depth, mcp_json_depth_buffer_bytes);
}

test "an error's data nested past the limit is left out and the error is kept, whatever its shape" {
    const alloc = std.testing.allocator;
    for (depth_shapes) |shape| for ([_]usize{ 129, 200, 256 }) |depth| {
        const response = try depth_testing.errorResponse(alloc, depth, shape);
        defer alloc.free(response);
        var outcome = try parseCallOutcome(alloc, response, .legacy, null, 4 * 1024 * 1024, .{});
        defer outcome.deinit(alloc);
        try std.testing.expectEqual(@as(i64, -32602), outcome.protocol_failure.code);
        try std.testing.expectEqualStrings("bad", outcome.protocol_failure.message);
        try std.testing.expect(outcome.protocol_failure.data_json == null);
    };
}

test "an error's data nested 300 levels deep is left out and does not abort" {
    const alloc = std.testing.allocator;
    // 257 levels or more abort `std.json.Stringify` in a safe build, so without the check this test aborts there.
    for ([_]usize{ 2000, 300, 257 }) |depth| {
        const response = try depth_testing.errorResponse(alloc, depth, .objects);
        defer alloc.free(response);
        var outcome = try parseCallOutcome(alloc, response, .legacy, null, 4 * 1024 * 1024, .{});
        defer outcome.deinit(alloc);
        try std.testing.expect(outcome.protocol_failure.data_json == null);
    }
}

test "an error's data nested 127 and 128 levels deep is kept whole whatever its shape" {
    const alloc = std.testing.allocator;
    for (depth_shapes) |shape| for ([_]usize{ 1, 64, 127, 128 }) |depth| {
        const response = try depth_testing.errorResponse(alloc, depth, shape);
        defer alloc.free(response);
        var outcome = try parseCallOutcome(alloc, response, .legacy, null, 4 * 1024 * 1024, .{});
        defer outcome.deinit(alloc);
        const data = outcome.protocol_failure.data_json orelse return error.TestUnexpectedResult;
        const nested = try depth_testing.text(alloc, depth, shape, false);
        defer alloc.free(nested);
        try std.testing.expectEqualStrings(nested, data);
    };
}

test "a refused result, tool and error data each leave one trace line with the code, the limit and the place, and no server text" {
    const alloc = std.testing.allocator;
    var capture = try depth_testing.TraceCapture.start(alloc);
    defer capture.stop();
    // Server text in the places a careless line could copy it from.
    const marker = "SERVER_TEXT_MARKER";
    const nested = try depth_testing.text(alloc, 200, .objects, true);
    defer alloc.free(nested);
    const result = try alloc.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"content\":[{{\"type\":\"text\",\"text\":\"{s}\"}}],\"structuredContent\":{s}}}}}",
        .{ marker, nested },
    );
    defer alloc.free(result);
    try expectResultRefused(result);
    const tool = try alloc.print(
        "{{\"name\":\"{s}\",\"description\":\"{s}\",\"inputSchema\":{{\"type\":\"object\"}},\"_meta\":{s}}}",
        .{ marker, marker, nested },
    );
    defer alloc.free(tool);
    try expectToolRefused(tool);
    const failure = try alloc.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{{\"code\":-32602,\"message\":\"{s}\",\"data\":{s}}}}}",
        .{ marker, nested },
    );
    defer alloc.free(failure);
    var outcome = try parseCallOutcome(alloc, failure, .legacy, null, 4 * 1024 * 1024, .{});
    outcome.deinit(alloc);

    var lines = try capture.lines("JSON refused");
    defer {
        for (lines.items) |line| alloc.free(line);
        lines.deinit(alloc);
    }
    try std.testing.expectEqual(@as(usize, 3), lines.items.len);
    try std.testing.expectEqualStrings("MCP server JSON refused code=NestingTooDeep limit=128 at=result", lines.items[0]);
    try std.testing.expectEqualStrings("MCP server JSON refused code=NestingTooDeep limit=128 at=tool", lines.items[1]);
    try std.testing.expectEqualStrings("MCP server JSON refused code=NestingTooDeep limit=128 at=data", lines.items[2]);
    const trace = try capture.read();
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, marker) == null);
}

test "a listed tool past the server depth limit is refused before it parses, and one at the limit reaches the parse" {
    const limit = server_json_depth.max_server_json_depth;
    const past = text_utils.repeat("[", limit + 1) ++ text_utils.repeat("]", limit + 1);
    const at = text_utils.repeat("[", limit) ++ text_utils.repeat("]", limit);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.NestingTooDeep, parseToolJson(failing.allocator(), past, .{}));
    var reached = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, parseToolJson(reached.allocator(), at, .{}));
}

test "a response at the call parse cap is parsed with its deep data dropped, and one level past it is refused" {
    const alloc = std.testing.allocator;
    const head = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32602,\"message\":\"bad\",\"data\":";
    const tail = "}}";
    // The response object and its error object add two levels to the data's own depth.
    for ([_]struct { data_levels: usize, refused: bool }{
        .{ .data_levels = max_call_outcome_parse_depth - 2, .refused = false },
        .{ .data_levels = max_call_outcome_parse_depth - 1, .refused = true },
    }) |case| {
        const text = try alloc.alloc(u8, head.len + 2 * case.data_levels + tail.len);
        defer alloc.free(text);
        @memcpy(text[0..head.len], head);
        @memset(text[head.len..][0..case.data_levels], '[');
        @memset(text[head.len + case.data_levels ..][0..case.data_levels], ']');
        @memcpy(text[head.len + 2 * case.data_levels ..], tail);
        if (case.refused) {
            try std.testing.expectError(error.InvalidEnvelope, parseCallOutcome(alloc, text, .legacy, null, 4 * 1024 * 1024, .{}));
        } else {
            var outcome = try parseCallOutcome(alloc, text, .legacy, null, 4 * 1024 * 1024, .{});
            defer outcome.deinit(alloc);
            try std.testing.expectEqual(@as(i64, -32602), outcome.protocol_failure.code);
            try std.testing.expect(outcome.protocol_failure.data_json == null);
        }
    }
}

test "a response nested 100,000 levels is refused before the parse allocates" {
    const alloc = std.testing.allocator;
    const levels: usize = 100_000;
    const head = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32602,\"message\":\"bad\",\"data\":";
    const tail = "}}";
    const text = try alloc.alloc(u8, head.len + 2 * levels + tail.len);
    defer alloc.free(text);
    @memcpy(text[0..head.len], head);
    @memset(text[head.len..][0..levels], '[');
    @memset(text[head.len + levels ..][0..levels], ']');
    @memcpy(text[head.len + 2 * levels ..], tail);
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(error.InvalidEnvelope, parseCallOutcome(failing.allocator(), text, .legacy, null, 4 * 1024 * 1024, .{}));
}
