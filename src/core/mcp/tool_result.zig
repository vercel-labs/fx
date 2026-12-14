const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const json_depth = @import("../shared/json_depth.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const tool_result_cut_marker = @import("../shared/tool_result_cut_marker.zig");
const tool_result_limits = @import("../tooling/tool_result_limits.zig");
const tool_mcp_runtime = @import("../tooling/tool_mcp_runtime.zig");
const server_json_depth = @import("server_json_depth.zig");
const tools_feature = @import("features/tools.zig");

const tool_content = @import("../tooling/tool_content.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const image_data = @import("../images/image_data.zig");
const types = @import("../shared/types.zig");
const Allocator = std.mem.Allocator;

pub const ExtractOptions = struct {
    server_name: []const u8,
    tool_name: []const u8,
    response: []const u8,
    max_tool_result_bytes: usize,
    protocol: tools_feature.Protocol,
    output_schema_json: ?[]const u8 = null,
    /// The model, unless a caller names `.as_sent` for every content item as the server sent it.
    view: tool_mcp_runtime.ResultView = .model,
};

/// Parses an MCP response into the bounded, sanitized model result.
/// The caller owns every allocation in the returned result.
pub fn extract(alloc: Allocator, options: ExtractOptions) !tool_mcp_runtime.CallResult {
    var outcome = tools_feature.parseCallOutcome(
        alloc,
        options.response,
        options.protocol,
        options.output_schema_json,
        @max(options.max_tool_result_bytes, image_data.max_result_frame_bytes),
        .{},
    ) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return protocolFailure(alloc, options.tool_name, err, options.max_tool_result_bytes);
    };
    defer outcome.deinit(alloc);
    return switch (outcome) {
        .complete => |complete| blk: {
            var parsed = std.json.parseFromSlice(
                std.json.Value,
                alloc,
                complete.result_json,
                .{ .parse_numbers = false },
            ) catch return error.McpInvalidJson;
            defer parsed.deinit();
            var images: []types.ToolImage = &.{};
            errdefer types.freeToolImages(alloc, images);
            if (parsed.value.object.getPtr("content")) |content| {
                if (content.* == .array) images = try image_data.parseToolImages(alloc, content.array.items);
                try tool_content.projectMediaForText(parsed.arena.allocator(), content);
            }
            // Nothing is dropped from an error result: its text is how the server says what went wrong.
            const envelope = if (options.view == .model and !complete.is_error)
                try serialize_for_model(alloc, options.server_name, options.tool_name, parsed.value, options.max_tool_result_bytes)
            else
                try serialize_capped(alloc, options.server_name, options.tool_name, parsed.value, options.max_tool_result_bytes);
            break :blk .{
                .images = images,
                .model_output = envelope,
                .status = if (complete.is_error) .tool_failure else .success,
            };
        },
        .protocol_failure => |failure| try render_owned_protocol_error(
            alloc,
            options.tool_name,
            failure,
            options.max_tool_result_bytes,
        ),
    };
}

/// Why fx refused a server's answer, as the model and a command read it.
/// The caller owns `model_output`.
fn protocolFailure(alloc: Allocator, tool_name: []const u8, err: anyerror, max_tool_result_bytes: usize) !tool_mcp_runtime.CallResult {
    const raw = if (err == error.NestingTooDeep)
        try fmt_rt.allocPrint(alloc, "MCP protocol failure: the server's reply is nested deeper than fx accepts ({d} levels)", .{server_json_depth.max_server_json_depth})
    else
        try fmt_rt.allocPrint(alloc, "MCP protocol failure: {s}", .{@errorName(err)});
    defer alloc.free(raw);
    return .{
        .model_output = try tool_result_limits.prepareModelOutput(alloc, tool_name, raw, max_tool_result_bytes),
        .status = .protocol_failure,
    };
}

/// A call's answer, as `commandData` reads it.
pub const CommandDataOptions = struct {
    tool_name: []const u8,
    /// The answer's `content` array, as the server wrote it.
    content_json: []const u8,
    /// The answer's `structuredContent`, as the server wrote it.
    structured_json: ?[]const u8,
    is_error: bool,
    max_bytes: usize,
};

/// What a command gets through `fx mcp call` from a call's answer: the
/// structured content as JSON, else each text item on its own line, else the
/// whole result. Each is what the model's envelope holds (sanitized text,
/// media without its data), with numbers as the server wrote them. It comes
/// whole or not at all: data over `max_bytes`, the one limit for an item and
/// for the call, ends `too_large` with `tooLargeText`, never cut, though a
/// structured answer too large still gives the text items the server sent
/// beside it when those fit. The answer is parsed once and only the data is
/// written, so a call costs a small multiple of its answer
/// (`src/core/mcp_host/model.zig` test "a command's data costs a small
/// multiple of its answer, not a copy for each step"). The caller owns
/// `model_output`.
pub fn commandData(alloc: Allocator, options: CommandDataOptions) !tool_mcp_runtime.CallResult {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const result = commandResult(scratch, options) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return protocolFailure(alloc, options.tool_name, err, options.max_bytes);
    };
    // A text item may be as large as the call: the data's length meets the
    // call's limit below, so no item is refused for a limit of its own.
    const is_error = tools_feature.checkCallResult(scratch, result, .{ .max_content_text_bytes = std.math.maxInt(usize) }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return protocolFailure(alloc, options.tool_name, err, options.max_bytes);
    };
    try tool_content.projectMediaForText(scratch, result.object.getPtr("content").?);
    const data = try writeCommandData(alloc, scratch, result, options.max_bytes) orelse return .{
        .model_output = try tooLargeText(alloc, options.tool_name, options.max_bytes, false),
        .status = .too_large,
    };
    return .{ .model_output = data, .status = if (is_error) .tool_failure else .success };
}

/// What a command hears when a call's answer is larger than fx takes from one
/// call, `max_bytes`: the tool ran, and fx kept none of the answer.
/// `restarted` says fx restarted the tool's stdio server, which it does for
/// an answer it stops reading (`src/core/mcp_host/runtime.zig` `onCalled`).
/// The caller owns the text.
pub fn tooLargeText(alloc: Allocator, tool_name: []const u8, max_bytes: usize, restarted: bool) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    out.writer.print("{f} ran and returned more than {f}, over the {f} fx takes from one call; nothing was saved. Ask the tool for less, such as one page.", .{
        text_utils.terminalSafe(tool_name),
        ByteSize{ .bytes = max_bytes },
        ByteSize{ .bytes = max_bytes },
    }) catch return error.OutOfMemory;
    if (restarted) out.writer.writeAll(" fx restarted the MCP server.") catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// A size as people read it: whole MiB or KiB when it is one, else bytes.
const ByteSize = struct {
    bytes: usize,

    pub fn format(self: ByteSize, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const mib = 1024 * 1024;
        if (self.bytes >= mib and self.bytes % mib == 0) return writer.print("{d} MiB", .{self.bytes / mib});
        if (self.bytes >= 1024 and self.bytes % 1024 == 0) return writer.print("{d} KiB", .{self.bytes / 1024});
        return writer.print("{d} bytes", .{self.bytes});
    }
};

/// The answer as the `result` object the model's envelope holds: its
/// content, its structured content when it has one, and its error flag.
fn commandResult(scratch: Allocator, options: CommandDataOptions) error{ OutOfMemory, InvalidEnvelope, NestingTooDeep }!std.json.Value {
    var result: std.json.ObjectMap = .empty;
    try result.put(scratch, "content", try parseAnswerJson(scratch, options.content_json));
    if (options.structured_json) |structured| try result.put(scratch, "structuredContent", try parseAnswerJson(scratch, structured));
    try result.put(scratch, "isError", .{ .bool = options.is_error });
    return .{ .object = result };
}

/// Numbers stay as the server wrote them, and a string that needs no
/// unescaping stays in `json`.
fn parseAnswerJson(scratch: Allocator, json: []const u8) error{ OutOfMemory, InvalidEnvelope, NestingTooDeep }!std.json.Value {
    // The result object wraps this value, so one level less keeps the whole result within the server limit
    // that `checkCallResult` applies after the parse.
    if (json_depth.exceedsDepth(json, server_json_depth.max_server_json_depth - 1)) {
        server_json_depth.traceRefused(.result);
        return error.NestingTooDeep;
    }
    return std.json.parseFromSliceLeaky(std.json.Value, scratch, json, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidEnvelope,
    };
}

test "fx mcp call's answer content past the server limit is refused before it parses, and content at the limit reaches the parse" {
    const limit = server_json_depth.max_server_json_depth;
    const past = text_utils.repeat("[", limit) ++ text_utils.repeat("]", limit);
    const at = text_utils.repeat("[", limit - 1) ++ text_utils.repeat("]", limit - 1);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    if (parseAnswerJson(failing.allocator(), past)) |_| return error.TestUnexpectedResult else |err| {
        try std.testing.expectEqualStrings("NestingTooDeep", @errorName(err));
    }
    try std.testing.expect(!failing.has_induced_failure);
    var reached = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, parseAnswerJson(reached.allocator(), at));
}

/// The data `commandData` gives, whole, in memory the caller owns: the form
/// `chosenForm` names, or the server's text items when the structured form
/// is over `max_bytes` and they fit. Null when no whole form fits.
fn writeCommandData(alloc: Allocator, scratch: Allocator, result: std.json.Value, max_bytes: usize) !?[]u8 {
    const chosen = chosenForm(result);
    if (try writeFormWithin(alloc, scratch, result, chosen, max_bytes)) |data| return data;
    if (chosen == .structured and hasTextItem(result)) return writeFormWithin(alloc, scratch, result, .text, max_bytes);
    return null;
}

/// The forms of a command's data: the structured content as JSON, each text
/// item on its own line, or the whole result.
const DataForm = enum { structured, text, whole };

fn chosenForm(result: std.json.Value) DataForm {
    if (result.object.get("structuredContent")) |structured| {
        if (wrappedResultText(structured) != null or structured != .null) return .structured;
    }
    if (hasTextItem(result)) return .text;
    return .whole;
}

fn hasTextItem(result: std.json.Value) bool {
    for (result.object.get("content").?.array.items) |item| {
        if (item != .object) continue;
        const text = item.object.get("text") orelse continue;
        if (text == .string) return true;
    }
    return false;
}

/// `form` of the data in memory the caller owns, or null when it is over
/// `max_bytes`. It is measured first, so a form too large is never held.
fn writeFormWithin(alloc: Allocator, scratch: Allocator, result: std.json.Value, form: DataForm, max_bytes: usize) !?[]u8 {
    var buffer: [256]u8 = undefined;
    var counter: std.Io.Writer.Discarding = .init(&buffer);
    writeForm(scratch, &counter.writer, result, form) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Discarding never fails a write.
        error.WriteFailed => unreachable,
    };
    const length = counter.fullCount();
    if (length > max_bytes) return null;
    var out: std.Io.Writer.Allocating = try .initCapacity(alloc, @intCast(length));
    errdefer out.deinit();
    writeForm(scratch, &out.writer, result, form) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    return try out.toOwnedSlice();
}

fn writeForm(scratch: Allocator, writer: *std.Io.Writer, result: std.json.Value, form: DataForm) error{ OutOfMemory, WriteFailed }!void {
    switch (form) {
        .structured => {
            const structured = result.object.get("structuredContent").?;
            if (wrappedResultText(structured)) |text| return writeTextLine(writer, try text_utils.sanitizeModelText(scratch, text));
            try writeJsonProjection(scratch, writer, structured, false);
            try writer.writeByte('\n');
        },
        .text => for (result.object.get("content").?.array.items) |item| {
            if (item != .object) continue;
            const text = item.object.get("text") orelse continue;
            if (text != .string) continue;
            try writeTextLine(writer, try text_utils.sanitizeModelText(scratch, text.string));
        },
        .whole => {
            try writeJsonProjection(scratch, writer, result, false);
            try writer.writeByte('\n');
        },
    }
}

/// The text of a structured result that holds nothing else,
/// `{"result": "..."}`: how some servers, FastMCP's among them, wrap a tool
/// that returns text. A command saving it wants the text, not the wrapper.
fn wrappedResultText(structured: std.json.Value) ?[]const u8 {
    if (structured != .object or structured.object.count() != 1) return null;
    const value = structured.object.get("result") orelse return null;
    return if (value == .string) value.string else null;
}

fn writeTextLine(writer: *std.Io.Writer, text: []const u8) !void {
    try writer.writeAll(text);
    if (!std.mem.endsWith(u8, text, "\n")) try writer.writeByte('\n');
}

/// The model's envelope. A server that sends `structuredContent` should also
/// repeat it as JSON text, so a text item that holds the same JSON goes when
/// what is left fits the cap whole: the model still gets the structured copy.
/// A result over the cap is cut to its text, which leaves `structuredContent`
/// out (`serialize_cut`), so it keeps every text item, as a command's view does.
/// Beside `serialize_capped`, this parses the text items once and writes no
/// byte of the result twice. The caller owns the returned envelope.
fn serialize_for_model(
    alloc: Allocator,
    server_name: []const u8,
    tool_name: []const u8,
    result: std.json.Value,
    max_tool_result_bytes: usize,
) ![]u8 {
    return switch (try envelope_without_copies(alloc, server_name, tool_name, result, max_tool_result_bytes)) {
        .whole => |envelope| envelope,
        .no_copies => serialize_capped(alloc, server_name, tool_name, result, max_tool_result_bytes),
        .over_cap => |original_bytes| serialize_cut(alloc, server_name, tool_name, result, original_bytes, max_tool_result_bytes),
    };
}

/// The envelope of a result without its text copies of `structuredContent`.
const EnvelopeWithoutCopies = union(enum) {
    /// It fits the cap whole. The caller owns it.
    whole: []u8,
    /// No text item is a copy.
    no_copies,
    /// It is over the cap: the length of the whole result's envelope, for the cut's marker.
    over_cap: usize,
};

/// Its scratch memory is freed before it returns, so a caller that falls
/// back to another envelope does not hold it too.
fn envelope_without_copies(
    alloc: Allocator,
    server_name: []const u8,
    tool_name: []const u8,
    result: std.json.Value,
    max_tool_result_bytes: usize,
) !EnvelopeWithoutCopies {
    var arena_impl = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(arena_impl);
    const arena = arena_impl.allocator();
    const without = try without_structured_text_copies(alloc, arena, result) orelse return .no_copies;
    var single = std.Io.Writer.Allocating.init(arena);
    try write_envelope(arena, &single.writer, server_name, tool_name, without.result);
    const single_output = single.writer.buffered();
    if (fits_whole(single_output.len, max_tool_result_bytes)) return .{ .whole = try alloc.dupe(u8, single_output) };
    return .{ .over_cap = single_output.len + try dropped_items_bytes(arena, without) };
}

/// A result without the text items of its `content` that hold the same JSON as
/// its `structuredContent`, and the items it left out.
const WithoutCopies = struct {
    result: std.json.Value,
    kept_count: usize,
    dropped: []const std.json.Value,
};

/// `result` without its text copies of `structuredContent`, or null when it has
/// none. The copy is allocated in `arena` and shares every other value with
/// `result`; each text is parsed on `alloc` and freed before the next.
fn without_structured_text_copies(alloc: Allocator, arena: Allocator, result: std.json.Value) !?WithoutCopies {
    const structured = result.object.get("structuredContent") orelse return null;
    if (structured == .null) return null;
    const content = result.object.get("content") orelse return null;
    if (content != .array) return null;
    var kept = std.json.Array.init(arena);
    var dropped = std.json.Array.init(arena);
    const structured_marks = value_structure_marks(structured);
    for (content.array.items) |item| {
        const copy = try is_structured_text_copy(alloc, item, structured, structured_marks);
        if (copy) try dropped.append(item) else try kept.append(item);
    }
    if (dropped.items.len == 0) return null;
    var single = try result.object.clone(arena);
    try single.put(arena, "content", .{ .array = kept });
    return .{ .result = .{ .object = single }, .kept_count = kept.items.len, .dropped = dropped.items };
}

/// How much longer the envelope of the whole result is than that of
/// `without.result`: each dropped item as `write_envelope` writes it, and a
/// comma for each, except that `content` has one comma fewer than items, so
/// when no item is kept the dropped items bring one comma fewer.
fn dropped_items_bytes(arena: Allocator, without: WithoutCopies) !usize {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    for (without.dropped) |item| try writeJsonProjection(arena, &counter.writer, item, false);
    const commas = if (without.kept_count == 0) without.dropped.len - 1 else without.dropped.len;
    return @as(usize, @intCast(counter.fullCount())) + commas;
}

/// Whether `item` is a plain text item whose text is the same JSON as
/// `structured`, which has `structured_marks`. Its parse is freed before this returns.
fn is_structured_text_copy(alloc: Allocator, item: std.json.Value, structured: std.json.Value, structured_marks: StructureMarks) !bool {
    const text = plain_text(item) orelse return false;
    // A parse costs many times the text, so only a text that can be the copy is
    // parsed: one with the structure marks of `structured`, and no deeper than
    // the result `server_json_depth.require` let `structured` through in.
    if (!std.meta.eql(text_structure_marks(text), structured_marks)) return false;
    if (json_depth.exceedsDepth(text, server_json_depth.max_server_json_depth)) return false;
    var parse_arena = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(parse_arena);
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, parse_arena.allocator(), text, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return false,
    };
    return json_values_equal(parsed, structured);
}

/// The text of an item that holds only `type` and `text`. An item with more,
/// such as `annotations` or `_meta`, says something `structuredContent` does not.
fn plain_text(item: std.json.Value) ?[]const u8 {
    const plain_text_fields = 2;
    if (item != .object or item.object.count() != plain_text_fields) return null;
    const kind = item.object.get("type") orelse return null;
    if (kind != .string or !std.mem.eql(u8, kind.string, "text")) return null;
    const text = item.object.get("text") orelse return null;
    return if (text == .string) text.string else null;
}

/// How many `{`, `[`, `,` and `:`, strings, and other values (numbers, `true`,
/// `false`, and `null`) a JSON text has outside its strings. Every text of one
/// JSON value has the same counts, whatever its spacing, key order, or escapes.
/// With all of them equal, a parse of the text holds as many values, items, and
/// entries as the value's did. Each is counted apart because a parse costs
/// more for some than for others: one sum lets a text trade the commas of a
/// flat array for as many nested arrays, and without the values, `[[0],[0]]`
/// has the marks of `[[],[]]`.
const StructureMarks = struct {
    objects: usize = 0,
    arrays: usize = 0,
    commas: usize = 0,
    colons: usize = 0,
    strings: usize = 0,
    scalars: usize = 0,
};

fn text_structure_marks(text: []const u8) StructureMarks {
    var marks: StructureMarks = .{};
    var quoted = false;
    var escaped = false;
    var in_scalar = false;
    for (text) |byte| {
        if (quoted) {
            if (escaped) {
                escaped = false;
            } else if (byte == '\\') {
                escaped = true;
            } else if (byte == '"') quoted = false;
            continue;
        }
        const scalar_byte = is_scalar_byte(byte);
        if (scalar_byte and !in_scalar) marks.scalars += 1;
        in_scalar = scalar_byte;
        switch (byte) {
            '"' => {
                quoted = true;
                marks.strings += 1;
            },
            '{' => marks.objects += 1,
            '[' => marks.arrays += 1,
            ',' => marks.commas += 1,
            ':' => marks.colons += 1,
            else => {},
        }
    }
    return marks;
}

/// Whether `byte`, outside a string, is part of a number, `true`, `false`, or
/// `null`: anything but JSON's whitespace, punctuation, and quote. In valid
/// JSON, each run of such bytes is one value.
fn is_scalar_byte(byte: u8) bool {
    return switch (byte) {
        ' ', '\t', '\n', '\r', '{', '}', '[', ']', ',', ':', '"' => false,
        else => true,
    };
}

/// `text_structure_marks` of any text of `value`.
fn value_structure_marks(value: std.json.Value) StructureMarks {
    var marks: StructureMarks = .{};
    add_value_structure_marks(&marks, value);
    return marks;
}

/// One mark for each array and object, a colon and a string for each entry's
/// key, a comma between items and between entries, and one for each string or
/// other value. It recurses as deep as `value`, which `server_json_depth.require` bounds.
fn add_value_structure_marks(marks: *StructureMarks, value: std.json.Value) void {
    switch (value) {
        .array => |array| {
            marks.arrays += 1;
            marks.commas += array.items.len -| 1;
            for (array.items) |item| add_value_structure_marks(marks, item);
        },
        .object => |object| {
            marks.objects += 1;
            marks.colons += object.count();
            marks.strings += object.count();
            marks.commas += object.count() -| 1;
            var it = object.iterator();
            while (it.next()) |entry| add_value_structure_marks(marks, entry.value_ptr.*);
        },
        .string => marks.strings += 1,
        .null, .bool, .integer, .float, .number_string => marks.scalars += 1,
    }
}

/// Equal as JSON values: object key order and whitespace do not matter.
fn json_values_equal(a: std.json.Value, b: std.json.Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .bool => |x| x == b.bool,
        .integer => |x| x == b.integer,
        .float => |x| x == b.float,
        .number_string => |x| std.mem.eql(u8, x, b.number_string),
        .string => |x| std.mem.eql(u8, x, b.string),
        .array => |x| blk: {
            if (x.items.len != b.array.items.len) break :blk false;
            for (x.items, b.array.items) |p, q| {
                if (!json_values_equal(p, q)) break :blk false;
            }
            break :blk true;
        },
        .object => |x| blk: {
            if (x.count() != b.object.count()) break :blk false;
            var it = x.iterator();
            while (it.next()) |entry| {
                const other = b.object.get(entry.key_ptr.*) orelse break :blk false;
                if (!json_values_equal(entry.value_ptr.*, other)) break :blk false;
            }
            break :blk true;
        },
    };
}

fn render_owned_protocol_error(
    alloc: Allocator,
    tool_name: []const u8,
    failure: tools_feature.ProtocolError,
    max_tool_result_bytes: usize,
) !tool_mcp_runtime.CallResult {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();
    var raw: std.Io.Writer.Allocating = .init(scratch);
    try write_protocol_diagnostic(
        scratch,
        &raw.writer,
        failure.code,
        failure.message,
        failure.data_json,
    );
    const full = raw.writer.buffered();
    const prepared = try tool_result_limits.prepareModelOutputHeadTailWithTruncation(
        alloc,
        tool_name,
        full,
        max_tool_result_bytes,
    );
    const model_output = prepared.model_output;
    errdefer alloc.free(model_output);
    // When the model view cuts the error text (such as --no-save with a cap
    // below the reply), extract the cause from the full uncut server reply now.
    const status_detail: ?[]const u8 = if (full.len > max_tool_result_bytes) blk: {
        const detail = try invalidParamsCause(scratch, full) orelse
            try protocolErrorWithoutData(full);
        const masked = try text_utils.maskSecretsCutShort(scratch, detail);
        const encoded = try text_utils.encodeTerminalSafeInline(scratch, masked, 256);
        break :blk if (encoded.bytes.len == 0) null else try alloc.dupe(u8, encoded.bytes);
    } else null;
    return .{
        .model_output = model_output,
        .status = .protocol_failure,
        .status_detail = status_detail,
    };
}

/// The words every protocol error text starts with, before its code: this file writes them in
/// `write_protocol_diagnostic`, and reads them in `invalid_params_prefix` and `protocolErrorWithoutData`.
const protocol_error_words = "MCP protocol error ";

/// The label between a protocol error's message and its data: this file writes it in
/// `write_protocol_diagnostic`, and reads it in `withoutDataIn` and the tests of the readers.
const data_label = "; data=";

fn write_protocol_diagnostic(
    scratch: Allocator,
    writer: *std.Io.Writer,
    code: i64,
    message: []const u8,
    data_json: ?[]const u8,
) !void {
    try writer.print(protocol_error_words ++ "{d}: ", .{code});
    const safe_message = try text_utils.sanitizeModelText(scratch, message);
    try writer.writeAll(safe_message);
    if (data_json) |data| {
        const safe_data = try text_utils.sanitizeModelText(scratch, data);
        try writer.writeAll(data_label);
        try writer.writeAll(safe_data);
    }
}

const invalid_params_prefix = protocol_error_words ++ "-32602: ";
const max_cause_fields = 3;
const max_cause_bytes = 240;

/// Why an MCP server refused a call's parameters, as one short line, read from
/// the text `write_protocol_diagnostic` wrote for a JSON-RPC -32602 error. It
/// names each field and type the server's validator reported, in the Go SDK's
/// words or as the TypeScript SDK's zod issues, and otherwise says the server
/// refused the parameters, which is also how servers answer an unknown tool.
/// Null for any other text, so callers keep showing what they showed before.
/// The line has no control bytes or line breaks and is at most
/// `max_cause_bytes` long; it is allocated in `arena`.
/// (`tests/e2e/mcp-stdio.test.ts` "the TUI and the trace name the rejected
/// arguments when an MCP server refuses a call's parameters")
pub fn invalidParamsCause(arena: Allocator, text: []const u8) Allocator.Error!?[]const u8 {
    return invalidParamsCauseIn(tool_dispatch.presentation_scratch_allocator, arena, text);
}

/// `invalidParamsCause` with its parses in `scratch`, so a test can meter or fail them.
fn invalidParamsCauseIn(scratch: Allocator, arena: Allocator, text: []const u8) Allocator.Error!?[]const u8 {
    if (!std.mem.startsWith(u8, text, invalid_params_prefix)) return null;
    const message = (try protocolErrorWithoutDataIn(scratch, text))[invalid_params_prefix.len..];
    var line: std.Io.Writer.Allocating = .init(arena);
    const named = (writeGoRejections(&line.writer, message) catch return error.OutOfMemory) or
        try writeZodRejectionsIn(scratch, &line.writer, message);
    if (!named) line.writer.writeAll("the server rejected the call's parameters (-32602)") catch return error.OutOfMemory;
    // Mask before the length cut, which could leave a token too short to match.
    const masked = text_utils.maskSecretsCutShort(arena, line.written()) catch return error.OutOfMemory;
    const encoded = try text_utils.encodeTerminalSafeInline(arena, masked, max_cause_bytes);
    return encoded.bytes;
}

/// `text` without the data of a protocol error: the words of `write_protocol_diagnostic`, `protocol_error_words`
/// and `<code>: `, and the server's message, for any code, and none of the `; data=` and the data after it (see
/// `withoutDataIn`). Text that does not start with those words comes back as it is. A line that shows what the
/// server said, and not what it sent for the model, reads this.
/// (`tests/e2e/mcp-stdio.test.ts` "an error's data never reaches a trace, a log line, the trace report or the cause line")
pub fn protocolErrorWithoutData(text: []const u8) Allocator.Error![]const u8 {
    return protocolErrorWithoutDataIn(tool_dispatch.presentation_scratch_allocator, text);
}

/// `protocolErrorWithoutData` with the parse of its data in `scratch`.
fn protocolErrorWithoutDataIn(scratch: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (!std.mem.startsWith(u8, text, protocol_error_words)) return text;
    const code_start = protocol_error_words.len;
    var at = code_start;
    if (at < text.len and text[at] == '-') at += 1;
    const digits_start = at;
    while (at < text.len and std.ascii.isDigit(text[at])) at += 1;
    if (at == digits_start or !std.mem.startsWith(u8, text[at..], ": ")) return text;
    const message_start = at + ": ".len;
    const message = try withoutDataIn(scratch, text[message_start..]);
    return text[0 .. message_start + message.len];
}

/// The message of the text `write_protocol_diagnostic` wrote, without the `; data=` and the data it
/// adds when the server gave some. The data is JSON to the end of the text, or the start of JSON when
/// the text was cut, so the first `; data=` whose rest is one JSON value, or a prefix of one, is the
/// one it wrote. The data can never put a label before the real one: the message comes first. A
/// message that says `; data=` itself stays whole while no JSON follows it. When the server's own
/// message has a `; data=` that the start of JSON follows, such as `; data="`, the data can decide
/// whether fx cuts there, so the cause can lose the fields after it. The cause still never holds a
/// word of the data, because every cut is inside the message. The marker that ends a text the result
/// cap cut is not part of the data.
fn withoutDataIn(scratch: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const body = withoutCutMarker(text);
    var from: usize = 0;
    while (std.mem.find(u8, body[from..], data_label)) |found| {
        const at = from + found;
        if (try isJsonOrPrefixIn(scratch, body[at + data_label.len ..])) return text[0..at];
        from = at + 1;
    }
    return text;
}

/// `text` without the one-line marker `truncateText` ends a cut text with.
fn withoutCutMarker(text: []const u8) []const u8 {
    const start = std.mem.findLast(u8, text, tool_result_cut_marker.cut_marker_start) orelse return text;
    const marker = text[start..];
    if (!std.mem.endsWith(u8, marker, tool_result_cut_marker.cut_marker_end)) return text;
    if (std.mem.findScalar(u8, marker[1 .. marker.len - 1], '\n') != null) return text;
    return text[0..start];
}

/// Whether `rest` is one JSON value, or the start of one that was cut (it ends inside the value).
/// The scanner's own memory is freed here, so it stays out of the caller's allocator.
fn isJsonOrPrefixIn(scratch: Allocator, rest: []const u8) Allocator.Error!bool {
    var scanner: std.json.Scanner = .initCompleteInput(scratch, rest);
    defer scanner.deinit();
    while (true) {
        const token = scanner.next() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnexpectedEndOfInput => return true,
            error.SyntaxError, error.BufferUnderrun => return false,
        };
        if (token == .end_of_document) return true;
    }
}

/// The Go SDK's validator names one field a line:
/// `validating /properties/limit: type: "40" has type "string", want "number"`.
fn writeGoRejections(writer: *std.Io.Writer, message: []const u8) std.Io.Writer.Error!bool {
    const marker = "validating /properties/";
    var count: usize = 0;
    var rest = message;
    while (std.mem.find(u8, rest, marker)) |at| {
        rest = rest[at + marker.len ..];
        const entry = rest[0 .. std.mem.findScalar(u8, rest, '\n') orelse rest.len];
        const field_end = std.mem.find(u8, entry, ": ") orelse continue;
        const actual = quotedAfter(entry[field_end..], "has type \"") orelse continue;
        const want_at = std.mem.find(u8, entry[field_end..], ", want ") orelse continue;
        const want = wantedType(entry[field_end + want_at + ", want ".len ..]) orelse continue;
        if (count == max_cause_fields) {
            try writer.writeAll("; and more");
            break;
        }
        try writer.writeAll(if (count == 0) "arguments rejected: " else "; ");
        try writeFieldPath(writer, entry[0..field_end]);
        try writer.print(" is {s}, the schema wants {s}", .{ typeWithArticle(actual), typeWithArticle(want) });
        count += 1;
    }
    return count > 0;
}

/// The type after `want `: a quoted name, a bracketed list, or one bare word.
/// Whatever the server wrote after it stays out of the cause.
fn wantedType(after_want: []const u8) ?[]const u8 {
    const text = std.mem.trimStart(u8, after_want, " \t");
    if (text.len == 0) return null;
    const want = switch (text[0]) {
        '"' => text[1 .. 1 + (std.mem.findScalar(u8, text[1..], '"') orelse return null)],
        '[' => text[0 .. 1 + (std.mem.findScalar(u8, text, ']') orelse return null)],
        else => text[0 .. std.mem.findAny(u8, text, " \t\r,;") orelse text.len],
    };
    return if (want.len == 0) null else want;
}

/// The TypeScript SDK sends zod's issues as a JSON array:
/// `[{"code":"invalid_type","expected":"number","received":"string","path":["limit"]}]`.
fn writeZodRejectionsIn(scratch: Allocator, writer: *std.Io.Writer, message: []const u8) Allocator.Error!bool {
    const open = std.mem.findScalar(u8, message, '[') orelse return false;
    const close = std.mem.findScalarLast(u8, message, ']') orelse return false;
    if (close <= open) return false;
    const issues_json = message[open .. close + 1];
    // The list is text in the message, which `server_json_depth.require` never saw, and a deep parse costs many times its bytes.
    if (json_depth.exceedsDepth(issues_json, server_json_depth.max_server_json_depth)) return false;
    // The issues are only read here, and their text is copied into `writer`, so the parse stays in the scratch allocator.
    var parsed = std.json.parseFromSlice(std.json.Value, scratch, issues_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer parsed.deinit();
    const issues = parsed.value;
    if (issues != .array) return false;
    var count: usize = 0;
    for (issues.array.items) |issue| {
        if (issue != .object) continue;
        const expected = issue.object.get("expected") orelse continue;
        if (expected != .string or expected.string.len == 0) continue;
        if (count == max_cause_fields) {
            writer.writeAll("; and more") catch return error.OutOfMemory;
            break;
        }
        writer.writeAll(if (count == 0) "arguments rejected: " else "; ") catch return error.OutOfMemory;
        writeZodPath(writer, issue.object.get("path")) catch return error.OutOfMemory;
        const received = issue.object.get("received");
        if (received != null and received.? == .string and received.?.string.len > 0) {
            writer.print(" is {s}, the schema wants {s}", .{ typeWithArticle(received.?.string), typeWithArticle(expected.string) }) catch return error.OutOfMemory;
        } else {
            writer.print(" must be {s}", .{typeWithArticle(expected.string)}) catch return error.OutOfMemory;
        }
        count += 1;
    }
    return count > 0;
}

fn quotedAfter(text: []const u8, opening: []const u8) ?[]const u8 {
    const start = (std.mem.find(u8, text, opening) orelse return null) + opening.len;
    const len = std.mem.findScalar(u8, text[start..], '"') orelse return null;
    return if (len == 0) null else text[start..][0..len];
}

/// `filter/properties/env` as `filter.env`.
fn writeFieldPath(writer: *std.Io.Writer, path: []const u8) std.Io.Writer.Error!void {
    var rest = path;
    while (std.mem.find(u8, rest, "/properties/")) |at| {
        try writer.writeAll(rest[0..at]);
        try writer.writeByte('.');
        rest = rest[at + "/properties/".len ..];
    }
    try writer.writeAll(rest);
}

fn writeZodPath(writer: *std.Io.Writer, path: ?std.json.Value) std.Io.Writer.Error!void {
    const empty: []const std.json.Value = &.{};
    const parts: []const std.json.Value = if (path) |value| (if (value == .array) value.array.items else empty) else empty;
    var written: usize = 0;
    for (parts) |part| {
        switch (part) {
            .string => |name| {
                if (written > 0) try writer.writeByte('.');
                try writer.writeAll(name);
            },
            .integer => |index| try writer.print("[{d}]", .{index}),
            else => continue,
        }
        written += 1;
    }
    if (written == 0) try writer.writeAll("the arguments object");
}

fn typeWithArticle(json_type: []const u8) []const u8 {
    const names = [_]struct { []const u8, []const u8 }{
        .{ "string", "a string" },   .{ "number", "a number" }, .{ "integer", "an integer" },
        .{ "boolean", "a boolean" }, .{ "array", "an array" },  .{ "object", "an object" },
    };
    for (names) |name| if (std.mem.eql(u8, name[0], json_type)) return name[1];
    return json_type;
}

fn serialize_capped(
    alloc: Allocator,
    server_name: []const u8,
    tool_name: []const u8,
    result: std.json.Value,
    max_tool_result_bytes: usize,
) ![]u8 {
    var arena_impl = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(arena_impl);
    const arena = arena_impl.allocator();

    var full = std.Io.Writer.Allocating.init(arena);
    try write_envelope(arena, &full.writer, server_name, tool_name, result);
    const full_output = full.writer.buffered();
    if (fits_whole(full_output.len, max_tool_result_bytes)) {
        return try alloc.dupe(u8, full_output);
    }
    return serialize_cut(alloc, server_name, tool_name, result, full_output.len, max_tool_result_bytes);
}

/// The envelope of a result over the cap: the longest start of its text that
/// fits, then a marker that names `original_bytes`, the length of the whole
/// envelope. The caller owns the returned envelope.
fn serialize_cut(
    alloc: Allocator,
    server_name: []const u8,
    tool_name: []const u8,
    result: std.json.Value,
    original_bytes: usize,
    max_tool_result_bytes: usize,
) ![]u8 {
    var arena_impl = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(arena_impl);
    const arena = arena_impl.allocator();

    const combined = try collect_result_text(arena, result);
    const inner = try fitted_text(arena, server_name, tool_name, combined, original_bytes, max_tool_result_bytes);
    return try build_truncated_envelope(alloc, server_name, tool_name, inner, original_bytes, max_tool_result_bytes);
}

/// The longest head+tail view of `text`, with the cut marker in the middle,
/// whose truncated envelope fits `max_tool_result_bytes`, or the marker alone
/// when none does. Each try is measured from the slices it would join, so the
/// search builds and traces only the text it returns (test "the cut of an
/// answer over the model's cap writes one trace line, not one per try"). The
/// text lives in `arena`.
fn fitted_text(
    arena: Allocator,
    server_name: []const u8,
    tool_name: []const u8,
    text: []const u8,
    original_bytes: usize,
    max_tool_result_bytes: usize,
) ![]const u8 {
    const marker = try arena.print(
        "\n... [mcp tool result truncated for {s}/{s}: original {d} bytes; cap is {d} bytes]\n",
        .{ server_name, tool_name, original_bytes, max_tool_result_bytes },
    );
    const truncation_source = if (text.len == 0) marker else text;
    var low: usize = 0;
    var high: usize = @min(truncation_source.len + marker.len, max_tool_result_bytes);
    var best_bytes: ?usize = null;
    while (low <= high) {
        const mid = low + (high - low) / 2;
        var pieces_buf: [3][]const u8 = undefined;
        const pieces: []const []const u8 = if (truncation_source.len <= mid) blk: {
            pieces_buf[0] = truncation_source;
            break :blk pieces_buf[0..1];
        } else if (tool_result_limits.planHeadTailSplit(truncation_source, mid, marker.len)) |split| blk: {
            pieces_buf[0] = truncation_source[0..split.head_end];
            pieces_buf[1] = marker;
            pieces_buf[2] = truncation_source[split.tail_start..];
            break :blk pieces_buf[0..3];
        } else blk: {
            pieces_buf[0] = text_utils.utf8PrefixByBytes(marker, mid);
            break :blk pieces_buf[0..1];
        };
        if (truncated_envelope_length(server_name, tool_name, pieces, original_bytes, max_tool_result_bytes) <= max_tool_result_bytes) {
            best_bytes = mid;
            low = mid + 1;
        } else {
            if (mid == 0) break;
            high = mid - 1;
        }
    }
    const fitting_bytes = best_bytes orelse return marker;
    if (truncation_source.len <= fitting_bytes) return try arena.dupe(u8, truncation_source);
    debug_trace.logfDynamic(
        "mcp",
        "model-facing tool result truncated label={s} original_bytes={d} cap_bytes={d}",
        .{ tool_name, truncation_source.len, fitting_bytes },
    );
    if (tool_result_limits.planHeadTailSplit(truncation_source, fitting_bytes, marker.len)) |split| {
        return try std.mem.concat(arena, u8, &.{
            truncation_source[0..split.head_end],
            marker,
            truncation_source[split.tail_start..],
        });
    }
    return try arena.dupe(u8, text_utils.utf8PrefixByBytes(marker, fitting_bytes));
}

/// Whether an envelope reaches the model as it is. A longer one is cut to its text.
fn fits_whole(envelope_bytes: usize, max_tool_result_bytes: usize) bool {
    return envelope_bytes <= max_tool_result_bytes;
}

fn write_envelope(
    alloc: Allocator,
    writer: *std.Io.Writer,
    server_name: []const u8,
    tool_name: []const u8,
    result: std.json.Value,
) !void {
    try writer.writeAll("{\"server\":");
    try text_utils.writeJsonCompact(server_name, writer);
    try writer.writeAll(",\"tool\":");
    try text_utils.writeJsonCompact(tool_name, writer);
    try writer.writeAll(",\"result\":");
    try writeJsonProjection(alloc, writer, result, false);
    try writer.writeByte('}');
}

/// JSON projection for MCP result envelopes. `mask_strings` selects the
/// display projection (diagnostics); the model envelope uses the
/// sanitize-only projection.
fn writeJsonProjection(
    alloc: Allocator,
    writer: *std.Io.Writer,
    value: std.json.Value,
    comptime mask_strings: bool,
) !void {
    switch (value) {
        .null, .bool, .integer, .float, .number_string => try text_utils.writeJsonCompact(value, writer),
        .string => |text| {
            const sanitized = try text_utils.sanitizeModelText(alloc, text);
            const projected = if (mask_strings)
                try text_utils.maskSecrets(alloc, sanitized)
            else
                sanitized;
            try text_utils.writeJsonCompact(projected, writer);
        },
        .array => |array| {
            try writer.writeByte('[');
            for (array.items, 0..) |item, index| {
                if (index > 0) try writer.writeByte(',');
                try writeJsonProjection(alloc, writer, item, mask_strings);
            }
            try writer.writeByte(']');
        },
        .object => |object| {
            try writer.writeByte('{');
            var it = object.iterator();
            var index: usize = 0;
            while (it.next()) |entry| : (index += 1) {
                if (index > 0) try writer.writeByte(',');
                try text_utils.writeJsonCompact(entry.key_ptr.*, writer);
                try writer.writeByte(':');
                try writeJsonProjection(alloc, writer, entry.value_ptr.*, mask_strings);
            }
            try writer.writeByte('}');
        },
    }
}

fn collect_result_text(arena: Allocator, result: std.json.Value) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var needs_separator = false;
    try append_text_strings(arena, &out.writer, result, &needs_separator);
    return try out.toOwnedSlice();
}

fn append_text_strings(
    arena: Allocator,
    writer: *std.Io.Writer,
    value: std.json.Value,
    needs_separator: *bool,
) !void {
    switch (value) {
        .string => |text| {
            const sanitized = try text_utils.sanitizeModelText(arena, text);
            if (needs_separator.*) try writer.writeByte('\n');
            try writer.writeAll(sanitized);
            needs_separator.* = true;
        },
        .array => |array| for (array.items) |item| {
            try append_text_strings(arena, writer, item, needs_separator);
        },
        .object => |object| {
            var it = object.iterator();
            while (it.next()) |entry| {
                if (std.mem.eql(u8, entry.key_ptr.*, "text") or
                    std.mem.eql(u8, entry.key_ptr.*, "data") or
                    std.mem.eql(u8, entry.key_ptr.*, "blob") or
                    std.mem.eql(u8, entry.key_ptr.*, "content"))
                {
                    try append_text_strings(
                        arena,
                        writer,
                        entry.value_ptr.*,
                        needs_separator,
                    );
                }
            }
        },
        else => {},
    }
}

fn build_truncated_envelope(
    alloc: Allocator,
    server_name: []const u8,
    tool_name: []const u8,
    text: []const u8,
    original_bytes: usize,
    cap_bytes: usize,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try write_truncated_envelope(&out.writer, server_name, tool_name, &.{text}, original_bytes, cap_bytes);
    return try out.toOwnedSlice();
}

/// The length of `build_truncated_envelope`'s envelope of the text the
/// pieces join, counted without joining or keeping it.
fn truncated_envelope_length(server_name: []const u8, tool_name: []const u8, text_pieces: []const []const u8, original_bytes: usize, cap_bytes: usize) usize {
    var buffer: [256]u8 = undefined;
    var counter: std.Io.Writer.Discarding = .init(&buffer);
    // A discarding writer never fails.
    write_truncated_envelope(&counter.writer, server_name, tool_name, text_pieces, original_bytes, cap_bytes) catch unreachable;
    return @intCast(counter.fullCount());
}

/// Writes the envelope of the text that `text_pieces` join, as one JSON string.
fn write_truncated_envelope(
    writer: *std.Io.Writer,
    server_name: []const u8,
    tool_name: []const u8,
    text_pieces: []const []const u8,
    original_bytes: usize,
    cap_bytes: usize,
) std.Io.Writer.Error!void {
    try writer.writeAll("{\"server\":");
    try text_utils.writeJsonCompact(server_name, writer);
    try writer.writeAll(",\"tool\":");
    try text_utils.writeJsonCompact(tool_name, writer);
    try writer.writeAll(",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"");
    for (text_pieces) |piece| try std.json.Stringify.encodeJsonStringChars(piece, .{}, writer);
    try writer.writeAll("\"}],\"truncated\":true,\"original_bytes\":");
    try writer.print("{d}", .{original_bytes});
    try writer.writeAll(",\"cap_bytes\":");
    try writer.print("{d}", .{cap_bytes});
    try writer.writeAll("}}");
}

fn extract_legacy(alloc: Allocator, response: []const u8) !tool_mcp_runtime.CallResult {
    return extract(alloc, .{
        .server_name = "server",
        .tool_name = "mcp__server__tool",
        .response = response,
        .max_tool_result_bytes = tool_result_limits.default_max_tool_result_bytes,
        .protocol = .legacy,
        .view = .as_sent,
    });
}

fn extract_for_model(alloc: Allocator, response: []const u8) !tool_mcp_runtime.CallResult {
    return extract_for_model_capped(alloc, tool_result_limits.default_max_tool_result_bytes, response);
}

fn extract_for_model_capped(alloc: Allocator, max_tool_result_bytes: usize, response: []const u8) !tool_mcp_runtime.CallResult {
    return extract(alloc, .{
        .server_name = "server",
        .tool_name = "mcp__server__tool",
        .response = response,
        .max_tool_result_bytes = max_tool_result_bytes,
        .protocol = .legacy,
        .view = .model,
    });
}

test "tool result extracts all content" {
    const alloc = std.testing.allocator;
    const response =
        \\{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"hello "},{"type":"image","data":"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP0cAAAAASUVORK5CYII=","mimeType":"image/png"},{"type":"text","text":"world"}]}}
    ;
    var result = try extract_legacy(alloc, response);
    defer result.deinit(alloc);

    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        result.model_output,
        .{},
    );
    defer parsed.deinit();
    try std.testing.expectEqualStrings(
        "server",
        parsed.value.object.get("server").?.string,
    );
    const content = parsed.value.object.get("result").?.object.get("content").?.array.items;
    try std.testing.expectEqualStrings("hello ", content[0].object.get("text").?.string);
    try std.testing.expect(content[1].object.get("data") == null);
    try std.testing.expectEqual(@as(usize, 1), result.images.len);
    try std.testing.expectEqualStrings("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP0cAAAAASUVORK5CYII=", result.images[0].data);
    try std.testing.expectEqualStrings("image/png", result.images[0].mime_type);
    try std.testing.expectEqualStrings("world", content[2].object.get("text").?.string);
}

test "a text copy of structured content is dropped whatever its spacing and key order" {
    const alloc = std.testing.allocator;
    var result = try extract_for_model(alloc,
        \\{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"{ \"b\": [1, 2], \"a\": \"x\" }"}],"structuredContent":{"a":"x","b":[1,2]}}}
    );
    defer result.deinit(alloc);

    try std.testing.expectEqualStrings(
        "{\"server\":\"server\",\"tool\":\"mcp__server__tool\",\"result\":{\"content\":[],\"structuredContent\":{\"a\":\"x\",\"b\":[1,2]}}}",
        result.model_output,
    );
}

test "a text item that says something else beside structured content stays" {
    const alloc = std.testing.allocator;
    var result = try extract_for_model(alloc,
        \\{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"{\"a\":\"y\"}"}],"structuredContent":{"a":"x"}}}
    );
    defer result.deinit(alloc);

    try std.testing.expectEqualStrings(
        "{\"server\":\"server\",\"tool\":\"mcp__server__tool\",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"a\\\":\\\"y\\\"}\"}],\"structuredContent\":{\"a\":\"x\"}}}",
        result.model_output,
    );
}

test "an image stays and a duplicate text goes when structured content is present" {
    const alloc = std.testing.allocator;
    var result = try extract_for_model(alloc,
        \\{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"image","data":"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP0cAAAAASUVORK5CYII=","mimeType":"image/png"},{"type":"text","text":"{\"a\":\"x\"}"}],"structuredContent":{"a":"x"}}}
    );
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), result.images.len);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, result.model_output, .{});
    defer parsed.deinit();
    const body = parsed.value.object.get("result").?.object;
    const content = body.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), content.len);
    try std.testing.expectEqualStrings("image", content[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("x", body.get("structuredContent").?.object.get("a").?.string);
}

test "an error result keeps the text that repeats its structured content" {
    const alloc = std.testing.allocator;
    var result = try extract_for_model(alloc,
        \\{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"{\"a\":\"x\"}"}],"structuredContent":{"a":"x"},"isError":true}}
    );
    defer result.deinit(alloc);

    try std.testing.expectEqual(tool_mcp_runtime.CallStatus.tool_failure, result.status);
    try std.testing.expectEqualStrings(
        "{\"server\":\"server\",\"tool\":\"mcp__server__tool\",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"a\\\":\\\"x\\\"}\"}],\"structuredContent\":{\"a\":\"x\"},\"isError\":true}}",
        result.model_output,
    );
}

test "a command's view keeps the text that repeats structured content" {
    const alloc = std.testing.allocator;
    var result = try extract_legacy(alloc,
        \\{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"{\"a\":\"x\"}"}],"structuredContent":{"a":"x"}}}
    );
    defer result.deinit(alloc);

    try std.testing.expectEqualStrings(
        "{\"server\":\"server\",\"tool\":\"mcp__server__tool\",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"a\\\":\\\"x\\\"}\"}],\"structuredContent\":{\"a\":\"x\"}}}",
        result.model_output,
    );
}

/// A result whose text repeats its `structuredContent`: over 700 bytes as fx
/// writes it, and about 400 without the text copy.
const structured_copy_response =
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"{ \\\"blob\\\": \\\"" ++
    text_utils.repeat("q", 300) ++
    "\\\" }\"}],\"structuredContent\":{\"blob\":\"" ++ text_utils.repeat("q", 300) ++ "\"}}}";

test "a text copy goes when the result without it fits the cap whole" {
    const alloc = std.testing.allocator;
    var result = try extract_for_model_capped(alloc, 512, structured_copy_response);
    defer result.deinit(alloc);

    try std.testing.expectEqualStrings(
        "{\"server\":\"server\",\"tool\":\"mcp__server__tool\",\"result\":{\"content\":[],\"structuredContent\":{\"blob\":\"" ++
            text_utils.repeat("q", 300) ++ "\"}}}",
        result.model_output,
    );
}

test "a response extracted with no view named gets the model's envelope, without the text copy of its structured content" {
    const alloc = std.testing.allocator;
    var unnamed = try extract(alloc, .{
        .server_name = "server",
        .tool_name = "mcp__server__tool",
        .response = structured_copy_response,
        .max_tool_result_bytes = tool_result_limits.default_max_tool_result_bytes,
        .protocol = .legacy,
    });
    defer unnamed.deinit(alloc);
    var for_model = try extract_for_model(alloc, structured_copy_response);
    defer for_model.deinit(alloc);
    try std.testing.expectEqualStrings(for_model.model_output, unnamed.model_output);
}

test "a structured result the cap would cut keeps its text copy, as a command's view does" {
    const alloc = std.testing.allocator;
    var as_sent = try extract(alloc, .{
        .server_name = "server",
        .tool_name = "mcp__server__tool",
        .response = structured_copy_response,
        .max_tool_result_bytes = 384,
        .protocol = .legacy,
        .view = .as_sent,
    });
    defer as_sent.deinit(alloc);
    var for_model = try extract_for_model_capped(alloc, 384, structured_copy_response);
    defer for_model.deinit(alloc);

    // The cut envelope holds only the start of the text, so the model gets the
    // start of the copy rather than the marker alone. Its marker names the
    // length of the whole envelope, as the command's view does.
    try std.testing.expect(std.mem.find(u8, for_model.model_output, "\"text\":\"{ \\\"blob\\\": \\\"qqq") != null);
    try std.testing.expect(std.mem.find(u8, for_model.model_output, "\"truncated\":true") != null);
    try std.testing.expectEqualStrings(as_sent.model_output, for_model.model_output);
}

test "a cut result names its whole length whichever items are copies" {
    const alloc = std.testing.allocator;
    const start = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[";
    const copy = "{\"type\":\"text\",\"text\":\"{ \\\"blob\\\": \\\"" ++ text_utils.repeat("q", 300) ++ "\\\" }\"}";
    const other = "{\"type\":\"text\",\"text\":\"other\"}";
    const end = "],\"structuredContent\":{\"blob\":\"" ++ text_utils.repeat("q", 300) ++ "\"}}}";
    for ([_][]const u8{
        start ++ other ++ "," ++ copy ++ end,
        start ++ copy ++ "," ++ other ++ "," ++ copy ++ end,
        start ++ copy ++ "," ++ copy ++ end,
    }) |response| {
        var as_sent = try extract(alloc, .{
            .server_name = "server",
            .tool_name = "mcp__server__tool",
            .response = response,
            .max_tool_result_bytes = 384,
            .protocol = .legacy,
            .view = .as_sent,
        });
        defer as_sent.deinit(alloc);
        var for_model = try extract_for_model_capped(alloc, 384, response);
        defer for_model.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, for_model.model_output, "\"truncated\":true") != null);
        try std.testing.expectEqualStrings(as_sent.model_output, for_model.model_output);
    }
}

test "a text item that is not JSON stays beside structured content" {
    const alloc = std.testing.allocator;
    var result = try extract_for_model(alloc,
        \\{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"not json"}],"structuredContent":{"a":"x"}}}
    );
    defer result.deinit(alloc);

    try std.testing.expectEqualStrings(
        "{\"server\":\"server\",\"tool\":\"mcp__server__tool\",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"not json\"}],\"structuredContent\":{\"a\":\"x\"}}}",
        result.model_output,
    );
}

test "without structured content the result keeps its text, absent or null" {
    const alloc = std.testing.allocator;
    var absent = try extract_for_model(alloc,
        \\{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"{\"a\":\"x\"}"}]}}
    );
    defer absent.deinit(alloc);
    try std.testing.expectEqualStrings(
        "{\"server\":\"server\",\"tool\":\"mcp__server__tool\",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"a\\\":\\\"x\\\"}\"}]}}",
        absent.model_output,
    );

    var null_structured = try extract_for_model(alloc,
        \\{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"{\"a\":\"x\"}"}],"structuredContent":null}}
    );
    defer null_structured.deinit(alloc);
    try std.testing.expectEqualStrings(
        "{\"server\":\"server\",\"tool\":\"mcp__server__tool\",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"a\\\":\\\"x\\\"}\"}],\"structuredContent\":null}}",
        null_structured.model_output,
    );
}

test "a text copy that carries annotations or _meta stays whole beside structured content" {
    const alloc = std.testing.allocator;
    var result = try extract_for_model(alloc,
        \\{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"{\"a\":\"x\"}","annotations":{"audience":["user"],"priority":1}},{"type":"text","text":"{\"a\":\"x\"}","_meta":{"source":"db"}},{"type":"text","text":"{\"a\":\"x\"}"}],"structuredContent":{"a":"x"}}}
    );
    defer result.deinit(alloc);

    try std.testing.expectEqualStrings(
        \\{"server":"server","tool":"mcp__server__tool","result":{"content":[{"type":"text","text":"{\"a\":\"x\"}","annotations":{"audience":["user"],"priority":1}},{"type":"text","text":"{\"a\":\"x\"}","_meta":{"source":"db"}}],"structuredContent":{"a":"x"}}}
    ,
        result.model_output,
    );
}

test "a text copy of structured content nested as deep as a server may send still goes" {
    const alloc = std.testing.allocator;
    // `result` is one level, so the deepest `structuredContent` it may hold is one level less.
    const levels = server_json_depth.max_server_json_depth - 1;
    const nested_json = text_utils.repeat("{\"a\":", levels - 1) ++ "{}" ++ text_utils.repeat("}", levels - 1);
    const nested_text = text_utils.repeat("{\\\"a\\\":", levels - 1) ++ "{}" ++ text_utils.repeat("}", levels - 1);
    var result = try extract_for_model(alloc, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"" ++
        nested_text ++ "\"}],\"structuredContent\":" ++ nested_json ++ "}}");
    defer result.deinit(alloc);

    try std.testing.expectEqualStrings(
        "{\"server\":\"server\",\"tool\":\"mcp__server__tool\",\"result\":{\"content\":[],\"structuredContent\":" ++ nested_json ++ "}}",
        result.model_output,
    );
}

/// The most bytes `extract` holds at once for `response` in `view`. Growth always moves on
/// `no_resize`, so the count is the same on every run.
fn extract_peak_bytes(response: []const u8, view: tool_mcp_runtime.ResultView, max_tool_result_bytes: usize) !usize {
    var live: testing_allocator.LiveBytes = .{ .child = testing_allocator.no_resize };
    const alloc = live.allocator();
    var result = try extract(alloc, .{
        .server_name = "server",
        .tool_name = "mcp__server__tool",
        .response = response,
        .max_tool_result_bytes = max_tool_result_bytes,
        .protocol = .legacy,
        .view = view,
    });
    result.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), live.live);
    return live.peak;
}

fn expect_peak_at_most(what: []const u8, peak_bytes: usize, limit_bytes: usize) !void {
    if (peak_bytes <= limit_bytes) return;
    std.debug.print("{s} held {d} bytes at most, over its limit of {d}\n", .{ what, peak_bytes, limit_bytes });
    return error.TestPeakOverLimit;
}

/// A cap small enough that the cut of a result stays small beside the result itself.
const small_cap_bytes = 1024;

/// A response with one text item `levels` arrays deep, beside structured content
/// it is not: an array of `levels / 2` empty arrays, which has as many structure
/// marks, so only the text's depth tells the two apart before a parse.
fn deep_text_response(alloc: Allocator, levels: usize) ![]u8 {
    std.debug.assert(levels % 2 == 0);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const writer = &out.writer;
    try writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"");
    try writer.splatByteAll('[', levels);
    try writer.splatByteAll(']', levels);
    try writer.writeAll("\"}],\"structuredContent\":[[]");
    for (1..levels / 2) |_| try writer.writeAll(",[]");
    try writer.writeAll("]}}");
    return out.toOwnedSlice();
}

/// A text that is not the structured copy reaches the model as a command's view
/// has it, and the model's view holds no more memory to find that out.
fn expect_kept_at_a_command_views_cost(response: []const u8) !void {
    const alloc = std.testing.allocator;
    const as_sent_peak = try extract_peak_bytes(response, .as_sent, small_cap_bytes);
    const model_peak = try extract_peak_bytes(response, .model, small_cap_bytes);
    try expect_peak_at_most("the model's view", model_peak, as_sent_peak);

    var as_sent = try extract(alloc, .{
        .server_name = "server",
        .tool_name = "mcp__server__tool",
        .response = response,
        .max_tool_result_bytes = small_cap_bytes,
        .protocol = .legacy,
        .view = .as_sent,
    });
    defer as_sent.deinit(alloc);
    var for_model = try extract_for_model_capped(alloc, small_cap_bytes, response);
    defer for_model.deinit(alloc);
    try std.testing.expectEqualStrings(as_sent.model_output, for_model.model_output);
}

test "a text nested past a server's depth limit costs the model's view no more memory than a command's" {
    const alloc = std.testing.allocator;
    // Parsed, each level of this 40 KB text takes hundreds of bytes.
    const response = try deep_text_response(alloc, 20_000);
    defer alloc.free(response);
    try expect_kept_at_a_command_views_cost(response);
}

/// A response with one text item, an array of `arrays` empty arrays, beside
/// structured content it is not.
fn wide_text_response(alloc: Allocator, arrays: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const writer = &out.writer;
    try writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"[");
    for (1..arrays) |_| try writer.writeAll("[],");
    try writer.writeAll("[]]\"}],\"structuredContent\":{\"a\":1}}}");
    return out.toOwnedSlice();
}

test "a wide text two levels deep costs the model's view no more memory than a command's" {
    const alloc = std.testing.allocator;
    // A 4 MiB text, well within the depth limit, that takes about 30 times its size parsed.
    const response = try wide_text_response(alloc, 1_398_101);
    defer alloc.free(response);
    try expect_kept_at_a_command_views_cost(response);
}

test "a text copy whose strings hold brackets, commas, colons, and escaped quotes still goes" {
    const alloc = std.testing.allocator;
    var result = try extract_for_model(alloc,
        \\{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"{ \"b\" : [ 1 , { } ] ,\n \"a\" : \"say \\\"hi, [x]: {y} \\\\\" , \"\\u0063\": [] }"}],"structuredContent":{"a":"say \"hi, [x]: {y} \\","b":[1,{}],"c":[]}}}
    );
    defer result.deinit(alloc);

    try std.testing.expectEqualStrings(
        \\{"server":"server","tool":"mcp__server__tool","result":{"content":[],"structuredContent":{"a":"say \"hi, [x]: {y} \\","b":[1,{}],"c":[]}}}
    ,
        result.model_output,
    );
}

test "a JSON text has the structure marks of its value, whatever its spacing, key order, or escapes" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        "0",
        " \"[{,:\" ",
        "[]",
        "{}",
        " [ 1 , [ ] , { } ] ",
        "{\"a\":{\"b\":[1,2,{\"c\":null}]},\"d\":\"\\\"]\\\\\"}",
        "{ \"d\" : \"\\\"]\\\\\" ,\n\t\"a\" : { \"b\" : [ 1 , 2 , { \"c\" : null } ] } }",
        "[\"\\\\\",\"\\u005b\",\"a,b:c\",\"\\\"\",true]",
        " [ -1.5e+3 , true,false , null ,\"x\" , 0 ] ",
        "{\"a\":-0,\"\":[1e5,\"\"],\"b\":\"c\"}",
        text_utils.repeat("[", 50) ++ text_utils.repeat("]", 50),
    }) |text| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, text, .{ .parse_numbers = false });
        defer parsed.deinit();
        try std.testing.expectEqual(value_structure_marks(parsed.value), text_structure_marks(text));
    }
}

/// A response with `items` text items, each `{"a":[1,...]}` with `numbers` ones,
/// beside structured content of the same shape with zeros: each text has the
/// structure marks of a copy, so each is parsed, and none is a copy.
fn number_arrays_response(alloc: Allocator, items: usize, numbers: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const writer = &out.writer;
    try writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[");
    for (0..items) |index| {
        if (index > 0) try writer.writeByte(',');
        try writer.writeAll("{\"type\":\"text\",\"text\":\"{\\\"a\\\":[1");
        for (1..numbers) |_| try writer.writeAll(",1");
        try writer.writeAll("]}\"}");
    }
    try writer.writeAll("],\"structuredContent\":{\"a\":[0");
    for (1..numbers) |_| try writer.writeAll(",0");
    try writer.writeAll("]}}}");
    return out.toOwnedSlice();
}

/// What the model's view holds at most beyond a command's view of `response`.
fn model_view_extra_bytes(response: []const u8) !usize {
    const model_peak = try extract_peak_bytes(response, .model, small_cap_bytes);
    const as_sent_peak = try extract_peak_bytes(response, .as_sent, small_cap_bytes);
    return model_peak -| as_sent_peak;
}

test "the model's view holds one parsed text item at a time" {
    const alloc = std.testing.allocator;
    const one = try number_arrays_response(alloc, 1, 4000);
    defer alloc.free(one);
    const four = try number_arrays_response(alloc, 4, 4000);
    defer alloc.free(four);

    // The list of kept items grows by three; nothing else may.
    const kept_items_bytes = 3 * @sizeOf(std.json.Value);
    try expect_peak_at_most("four items beyond a command's view", try model_view_extra_bytes(four), try model_view_extra_bytes(one) + kept_items_bytes);
}

/// A response with `text` as its one text item, beside `structured_json` as its structured content.
fn text_beside_structured_response(alloc: Allocator, text: []const u8, structured_json: []const u8) ![]u8 {
    return alloc.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"content\":[{{\"type\":\"text\",\"text\":{f}}}],\"structuredContent\":{s}}}}}",
        .{ std.json.fmt(text, .{}), structured_json },
    );
}

/// An array of chains of single-item arrays, each at most `chain_levels` deep, with
/// `marks` structure marks in all: its own `[`, a comma between chains, and a `[`
/// for each level of a chain. A chain of no levels is `0`.
fn nested_arrays_json(alloc: Allocator, marks: usize, chain_levels: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const writer = &out.writer;
    try writer.writeByte('[');
    var remaining = marks - 1;
    var levels = @min(chain_levels, remaining);
    while (true) {
        try writer.splatByteAll('[', levels);
        if (levels == 0) try writer.writeByte('0');
        try writer.splatByteAll(']', levels);
        remaining -= levels;
        if (remaining == 0) break;
        try writer.writeByte(',');
        remaining -= 1;
        levels = @min(chain_levels, remaining);
    }
    try writer.writeByte(']');
    return out.toOwnedSlice();
}

/// An array of `count` copies of the JSON `item`.
fn array_of_json(alloc: Allocator, item: []const u8, count: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const writer = &out.writer;
    try writer.writeByte('[');
    for (0..count) |index| {
        if (index > 0) try writer.writeByte(',');
        try writer.writeAll(item);
    }
    try writer.writeByte(']');
    return out.toOwnedSlice();
}

fn expect_text_kept_at_a_command_views_cost(text: []const u8, structured_json: []const u8) !void {
    const alloc = std.testing.allocator;
    const response = try text_beside_structured_response(alloc, text, structured_json);
    defer alloc.free(response);
    try expect_kept_at_a_command_views_cost(response);
}

/// About a million brackets, commas, and colons in all, as the shapes below trade them.
const traded_marks = 1_000_000;

test "a text of nested arrays with the count of brackets, commas, and colons of a flat structured array costs the model's view no more memory than a command's" {
    const alloc = std.testing.allocator;
    // With the outer array, the text is as deep as a server may send.
    const text = try nested_arrays_json(alloc, traded_marks, server_json_depth.max_server_json_depth - 1);
    defer alloc.free(text);
    // As many structure marks as items.
    const structured = try array_of_json(alloc, "0", traded_marks);
    defer alloc.free(structured);
    try expect_text_kept_at_a_command_views_cost(text, structured);
}

test "a flat text with the count of brackets, commas, and colons of structured nested arrays costs the model's view no more memory than a command's" {
    const alloc = std.testing.allocator;
    const text = try array_of_json(alloc, "0", traded_marks);
    defer alloc.free(text);
    // `result` is one level, so the structured content may be one level less deep than the text.
    const structured = try nested_arrays_json(alloc, traded_marks, server_json_depth.max_server_json_depth - 2);
    defer alloc.free(structured);
    try expect_text_kept_at_a_command_views_cost(text, structured);
}

test "a text of objects with the count of brackets, commas, and colons of a flat structured array costs the model's view no more memory than a command's" {
    const alloc = std.testing.allocator;
    // Three structure marks for each object.
    const objects = traded_marks / 3;
    const text = try array_of_json(alloc, "{\"\":0}", objects);
    defer alloc.free(text);
    const structured = try array_of_json(alloc, "0", 3 * objects);
    defer alloc.free(structured);
    try expect_text_kept_at_a_command_views_cost(text, structured);
}

test "a text of single-item arrays with as many arrays and commas as structured empty arrays costs the model's view no more memory than a command's" {
    const alloc = std.testing.allocator;
    const text = try array_of_json(alloc, "[0]", traded_marks);
    defer alloc.free(text);
    const structured = try array_of_json(alloc, "[]", traded_marks);
    defer alloc.free(structured);
    try expect_text_kept_at_a_command_views_cost(text, structured);
}

test "tool result retains protocol error diagnostics" {
    const alloc = std.testing.allocator;
    var result = try extract_legacy(alloc,
        \\{"jsonrpc":"2.0","id":1,"error":{"code":-1,"message":"something failed"}}
    );
    defer result.deinit(alloc);
    try std.testing.expectEqual(
        tool_mcp_runtime.CallStatus.protocol_failure,
        result.status,
    );
    try std.testing.expect(std.mem.find(
        u8,
        result.model_output,
        "something failed",
    ) != null);
}

test "modern tool results validate result type and retain typed error data" {
    const alloc = std.testing.allocator;
    var rendered = try extract(alloc, .{
        .server_name = "server",
        .tool_name = "mcp__server__tool",
        .response = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32602,\"message\":\"Invalid tool arguments\",\"data\":{\"field\":\"path\"}}}",
        .max_tool_result_bytes = tool_result_limits.default_max_tool_result_bytes,
        .protocol = .modern,
        .view = .as_sent,
    });
    defer rendered.deinit(alloc);
    try std.testing.expectEqual(
        tool_mcp_runtime.CallStatus.protocol_failure,
        rendered.status,
    );
    try std.testing.expect(std.mem.find(
        u8,
        rendered.model_output,
        "Invalid tool arguments",
    ) != null);

    var missing = try extract(alloc, .{
        .server_name = "server",
        .tool_name = "mcp__server__tool",
        .response = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[]}}",
        .max_tool_result_bytes = tool_result_limits.default_max_tool_result_bytes,
        .protocol = .modern,
        .view = .as_sent,
    });
    defer missing.deinit(alloc);
    try std.testing.expectEqual(tool_mcp_runtime.CallStatus.success, missing.status);
}

test "a -32042 answer reaches the model as a protocol error, as the host hands it over" {
    // The host holds the call for the user's answer to the URLs, and gives the model the error without its data
    // (`tests/tla/mcp_host/ErrorData.tla`, `UrlRetry.tla`).
    const alloc = std.testing.allocator;
    var result = try extract(alloc, .{
        .server_name = "server",
        .tool_name = "mcp_server_authorize",
        .response = "{\"jsonrpc\":\"2.0\",\"id\":0,\"error\":{\"code\":-32042,\"message\":\"URL elicitation required\"}}",
        .max_tool_result_bytes = 64 * 1024,
        .protocol = .modern,
        .view = .model,
    });
    defer result.deinit(alloc);
    try std.testing.expectEqual(tool_mcp_runtime.CallStatus.protocol_failure, result.status);
    try std.testing.expect(std.mem.find(u8, result.model_output, "MCP protocol error -32042") != null);
}

test "invalid tool responses retain bounded protocol failures" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        "{not json",
        "{\"jsonrpc\":\"2.0\",\"id\":1}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":[]}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":{}}}",
    }) |response| {
        var result = try extract_legacy(alloc, response);
        defer result.deinit(alloc);
        try std.testing.expectEqual(
            tool_mcp_runtime.CallStatus.protocol_failure,
            result.status,
        );
    }
}

test "large tool results stay valid, bounded, and verbatim" {
    const alloc = std.testing.allocator;
    const needle = "MY_NOTE_TOKEN=abcdefgh";
    const large_text = needle ++ text_utils.repeat("x", 1800);
    const response = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"" ++ large_text ++ "\"}]}}";
    var result = try extract(alloc, .{
        .server_name = "filesystem",
        .tool_name = "mcp__filesystem__dump",
        .response = response,
        .max_tool_result_bytes = 1024,
        .protocol = .legacy,
        .view = .as_sent,
    });
    defer result.deinit(alloc);

    try std.testing.expect(result.model_output.len <= 1024);
    try std.testing.expect(std.mem.find(u8, result.model_output, needle) != null);
    try std.testing.expect(std.mem.find(u8, result.model_output, "[redacted]") == null);
    try std.testing.expect(std.mem.find(
        u8,
        result.model_output,
        "mcp tool result truncated for filesystem/mcp__filesystem__dump",
    ) != null);

    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        result.model_output,
        .{},
    );
    defer parsed.deinit();
    try std.testing.expectEqualStrings(
        "filesystem",
        parsed.value.object.get("server").?.string,
    );
    try std.testing.expect(
        parsed.value.object.get("result").?.object.get("truncated").?.bool,
    );
}

fn expectCause(text: []const u8, expected: ?[]const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const cause = try invalidParamsCause(arena_state.allocator(), text);
    if (expected) |wanted| {
        try std.testing.expectEqualStrings(wanted, cause orelse return error.TestExpectedCause);
    } else if (cause) |got| {
        std.debug.print("unexpected cause {s}\n", .{got});
        return error.TestUnexpectedCause;
    }
}

test "a -32602 in the Go SDK's words names each rejected field and type" {
    try expectCause(
        protocol_error_words ++ "-32602: validating \"arguments\": validating root: validating /properties/limit: type: \"40\" has type \"string\", want \"number\"\n\nFull input schema for tool \"search\":\n{\"type\":\"object\"}",
        "arguments rejected: limit is a string, the schema wants a number",
    );
    try expectCause(
        protocol_error_words ++ "-32602: validating /properties/filter/properties/env: type: 1 has type \"integer\", want \"string\"",
        "arguments rejected: filter.env is an integer, the schema wants a string",
    );
    try expectCause(
        protocol_error_words ++ "-32602: validating /properties/queries: type: [\"a\"] has type \"string\", want \"array\"\nvalidating /properties/verbose: type: \"true\" has type \"string\", want \"boolean\"",
        "arguments rejected: queries is a string, the schema wants an array; verbose is a string, the schema wants a boolean",
    );
    try expectCause(
        protocol_error_words ++ "-32602: validating /properties/id: type: \"x\" has type \"string\", want [\"integer\",\"null\"]",
        "arguments rejected: id is a string, the schema wants [\"integer\",\"null\"]",
    );
    try expectCause(
        protocol_error_words ++ "-32602: validating /properties/a: type: 1 has type \"integer\", want \"string\"\nvalidating /properties/b: type: 1 has type \"integer\", want \"string\"\nvalidating /properties/c: type: 1 has type \"integer\", want \"string\"\nvalidating /properties/d: type: 1 has type \"integer\", want \"string\"",
        "arguments rejected: a is an integer, the schema wants a string; b is an integer, the schema wants a string; c is an integer, the schema wants a string; and more",
    );
}

test "a -32602 as the TypeScript SDK's zod issues names each path and type" {
    try expectCause(
        protocol_error_words ++ "-32602: MCP error -32602: Invalid arguments for tool search: [\n  {\n    \"code\": \"invalid_type\",\n    \"expected\": \"number\",\n    \"received\": \"string\",\n    \"path\": [\n      \"limit\"\n    ],\n    \"message\": \"Expected number, received string\"\n  }\n]",
        "arguments rejected: limit is a string, the schema wants a number",
    );
    try expectCause(
        protocol_error_words ++ "-32602: Invalid arguments: [{\"code\":\"invalid_type\",\"expected\":\"boolean\",\"path\":[\"options\",\"verbose\"]},{\"code\":\"invalid_type\",\"expected\":\"string\",\"received\":\"number\",\"path\":[\"queries\",0]}]",
        "arguments rejected: options.verbose must be a boolean; queries[0] is a number, the schema wants a string",
    );
    try expectCause(
        protocol_error_words ++ "-32602: Invalid arguments: [{\"code\":\"invalid_type\",\"expected\":\"object\",\"received\":\"string\",\"path\":[]}]",
        "arguments rejected: the arguments object is a string, the schema wants an object",
    );
}

test "a -32602 fx can't read says the server refused the parameters" {
    const general = "the server rejected the call's parameters (-32602)";
    try expectCause(protocol_error_words ++ "-32602: Unknown tool: nope", general);
    try expectCause(protocol_error_words ++ "-32602: ", general);
    try expectCause(protocol_error_words ++ "-32602: Invalid arguments: [not json]", general);
    try expectCause(protocol_error_words ++ "-32602: Invalid arguments: [{\"code\":\"custom\",\"path\":[\"x\"]}]", general);
    // The trace keeps the start of a long result, which can cut a line short.
    try expectCause(protocol_error_words ++ "-32602: validating /properties/limit: type: \"40\" has ty", general);
}

/// `levels` nested empty arrays.
fn nested_brackets(arena: Allocator, levels: usize) ![]u8 {
    const text = try arena.alloc(u8, 2 * levels);
    @memset(text[0..levels], '[');
    @memset(text[levels..], ']');
    return text;
}

test "a zod list as deep as a server may send names its fields, and one level deeper is not read" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const named = "arguments rejected: limit is a string, the schema wants a number";
    const general = "the server rejected the call's parameters (-32602)";
    for ([_]struct { usize, []const u8 }{
        .{ server_json_depth.max_server_json_depth, named },
        .{ server_json_depth.max_server_json_depth + 1, general },
    }) |case| {
        const depth, const expected = case;
        // The list and its issue are two of the levels.
        const extra = try nested_brackets(arena, depth - 2);
        const text = try arena.print(
            invalid_params_prefix ++ "Invalid arguments: [{{\"expected\":\"number\",\"received\":\"string\",\"path\":[\"limit\"],\"extra\":{s}}}]",
            .{extra},
        );
        try std.testing.expectEqualStrings(expected, (try invalidParamsCause(arena, text)).?);
    }
}

/// The most bytes `invalidParamsCause` holds at once for `text`, whose cause must be `expected`.
fn invalid_params_cause_peak_bytes(text: []const u8, expected: []const u8) !usize {
    // The arena and the scratch parse share one meter, so the peak holds both.
    var live: testing_allocator.LiveBytes = .{ .child = testing_allocator.no_resize };
    var arena_state: std.heap.ArenaAllocator = .init(live.allocator());
    defer arena_state.deinit();
    const cause = try invalidParamsCauseIn(live.allocator(), arena_state.allocator(), text) orelse return error.TestExpectedCause;
    try std.testing.expectEqualStrings(expected, cause);
    return live.peak;
}

test "a zod list nested past a server's depth limit costs the cause less memory than the list's own bytes" {
    const alloc = std.testing.allocator;
    // About as long as a tool's description may be; parsed, each level takes many times its two bytes.
    const levels = 30_000;
    const deep = try alloc.alloc(u8, invalid_params_prefix.len + 2 * levels);
    defer alloc.free(deep);
    @memcpy(deep[0..invalid_params_prefix.len], invalid_params_prefix);
    @memset(deep[invalid_params_prefix.len..][0..levels], '[');
    @memset(deep[invalid_params_prefix.len + levels ..], ']');

    const general = "the server rejected the call's parameters (-32602)";
    try expect_peak_at_most("the cause of a deep zod list", try invalid_params_cause_peak_bytes(deep, general), 2 * levels);
}

test "a zod issue list's parse is counted in the peak bytes of its cause" {
    const message = protocol_error_words ++ "-32602: Invalid arguments: [{\"expected\":\"number\",\"received\":\"string\",\"path\":[\"limit\"],\"pad\":[" ++ text_utils.repeat("1,", 16 * 1024) ++ "0]}]";
    const peak = try invalid_params_cause_peak_bytes(message, "arguments rejected: limit is a string, the schema wants a number");
    try std.testing.expect(peak > 16 * 1024);
}

test "only a -32602 gets a cause, so other failures keep their text" {
    try expectCause(protocol_error_words ++ "-32603: internal error", null);
    try expectCause(protocol_error_words ++ "-32000: validating /properties/limit: type: \"40\" has type \"string\", want \"number\"", null);
    try expectCause(protocol_error_words ++ "-326020: Unknown tool", null);
    try expectCause("tool said: " ++ protocol_error_words ++ "-32602: Unknown tool", null);
    try expectCause("Invalid input: labels require at least one item", null);
    try expectCause("", null);
}

test "an invalid-params cause and a long protocol error mask a key the server cut short" {
    const key = "ghp_SplitSecret123456...";
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const cause = (try invalidParamsCause(arena_state.allocator(), protocol_error_words ++ "-32602: validating /properties/" ++ key ++ ": type: 1 has type \"integer\", want \"string\"")).?;
    try std.testing.expect(std.mem.find(u8, cause, "ghp_Sp") == null);

    // A reply over the result cap takes its detail from the whole reply.
    const message = try std.testing.allocator.dupe(u8, "Key " ++ key ++ " was rejected.");
    var result = try render_owned_protocol_error(std.testing.allocator, "mcp_plain_login", .{ .code = -32000, .message = message }, 16);
    defer result.deinit(std.testing.allocator);
    std.testing.allocator.free(message);
    const detail = result.status_detail orelse return error.TestExpectedDetail;
    try std.testing.expect(std.mem.find(u8, detail, "ghp_Sp") == null);
    try std.testing.expect(std.mem.find(u8, detail, "[redacted]") != null);
}

test "an invalid-params cause leaves out what the server wrote after the type and masks secrets" {
    const token = "ghp_" ++ text_utils.repeat("a", 36);
    try expectCause(
        protocol_error_words ++ "-32602: validating /properties/limit: type: \"40\" has type \"string\", want \"number\" token=" ++ token,
        "arguments rejected: limit is a string, the schema wants a number",
    );
    try expectCause(
        protocol_error_words ++ "-32602: validating /properties/id: type: \"x\" has type \"string\", want [\"integer\",\"null\"] (see " ++ token ++ ")",
        "arguments rejected: id is a string, the schema wants [\"integer\",\"null\"]",
    );
    try expectCause(
        protocol_error_words ++ "-32602: validating /properties/limit: type: \"40\" has type \"string\", want number, see " ++ token,
        "arguments rejected: limit is a string, the schema wants a number",
    );
    try expectCause(protocol_error_words ++ "-32602: validating /properties/limit: type: \"40\" has type \"string\", want \"number", "the server rejected the call's parameters (-32602)");
    try expectCause(
        protocol_error_words ++ "-32602: validating /properties/" ++ token ++ ": type: 1 has type \"integer\", want \"string\"",
        "arguments rejected: [redacted] is an integer, the schema wants a string",
    );
    try expectCause(
        protocol_error_words ++ "-32602: [{\"code\":\"invalid_type\",\"expected\":\"number\",\"received\":\"string\",\"path\":[\"" ++ token ++ "\"]}]",
        "arguments rejected: [redacted] is a string, the schema wants a number",
    );
}

test "an invalid-params cause stays one terminal-safe line within its bound" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const long_field = try arena.alloc(u8, 1000);
    @memset(long_field, 'f');
    const hostile = [_][]const u8{
        protocol_error_words ++ "-32602: validating /properties/a\x1b[2Jb: type: 1 has type \"integer\", want \"string\"",
        protocol_error_words ++ "-32602: validating /properties/a\rb: type: 1 has type \"\x07integer\", want \"str\x00ing\"",
        try arena.print(protocol_error_words ++ "-32602: validating /properties/{s}: type: 1 has type \"integer\", want \"string\"", .{long_field}),
        protocol_error_words ++ "-32602: Invalid arguments: [{\"expected\":\"number\\u001b[31m\",\"received\":\"string\",\"path\":[\"a\\nb\"]}]",
        protocol_error_words ++ "-32602: Unknown tool \xff\xfe",
    };
    for (hostile) |text| {
        const cause = (try invalidParamsCause(arena, text)).?;
        try std.testing.expect(cause.len <= max_cause_bytes);
        for (cause) |byte| try std.testing.expect(byte >= 0x20 and byte != 0x7f);
    }
}

test "an invalid-params cause reads the server's message only, not the data written after it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const go = protocol_error_words ++ "-32602: validating \"arguments\": validating root: validating /properties/limit: type: \"40\" has type \"string\", want \"number\"";
    const zod = protocol_error_words ++ "-32602: Invalid arguments: [{\"expected\":\"number\",\"received\":\"string\",\"path\":[\"limit\"]}]";
    // The data holds its own list of issues, and text that looks like the Go validator's lines.
    const data = data_label ++ "{\"errors\":[{\"path\":[\"other\"],\"expected\":\"string\"}],\"hint\":\"validating /properties/forged: type: \\\"1\\\" has type \\\"string\\\", want \\\"number\\\"\"}";
    for ([_][]const u8{ go, zod }) |message| {
        const plain = (try invalidParamsCause(arena, message)).?;
        try std.testing.expect(std.mem.find(u8, plain, "limit") != null);
        const with_data = (try invalidParamsCause(arena, try arena.print("{s}{s}", .{ message, data }))).?;
        try std.testing.expectEqualStrings(plain, with_data);
    }
    // Data cut inside its text is data still: the cause is the message's, with nothing of the data in it.
    const plain_go = (try invalidParamsCause(arena, go)).?;
    const cut = (try invalidParamsCause(arena, try arena.print("{s}" ++ data_label ++ "{{\"errors\":[{{\"pa", .{go}))).?;
    try std.testing.expectEqualStrings(plain_go, cut);
    // A message that says `; data=` itself keeps what follows it, since nothing JSON ends the text.
    const says = (try invalidParamsCause(arena, protocol_error_words ++ "-32602: validating /properties/limit: type: \"1\" has type \"string\", want \"number\"" ++ data_label ++ "none")).?;
    try std.testing.expect(std.mem.find(u8, says, "limit") != null);
}

test "a protocol error without its data keeps the code and the message, for any code, and nothing of the data" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Data that has a zod-like list of its own and eight labels.
    const data = "{\"errors\":[{\"expected\":\"string\",\"path\":[\"forged\"]}],\"hint\":\"" ++ text_utils.repeat(data_label, 8) ++ "x\"}";
    for ([_]i32{ -32603, -32000, -32042, -32602, 7 }) |code| {
        const message = try arena.print(protocol_error_words ++ "{d}: Internal error", .{code});
        const text = try arena.print("{s}" ++ data_label ++ "{s}", .{ message, data });
        // The whole text, and every head of it from the label on (the trace report reads one, and the result cap cuts one).
        const first = message.len + data_label.len;
        for (first..text.len + 1) |end| try std.testing.expectEqualStrings(message, try protocolErrorWithoutData(text[0..end]));
        // A head that ends inside the label holds no data yet.
        for (message.len..first) |end| {
            const head = try protocolErrorWithoutData(text[0..end]);
            try std.testing.expectEqualStrings(text[0..end], head);
        }
        // A text the result cap cut, with its marker.
        const cut = try arena.print("{s}{s}mcp_srv_tool: original 3299 bytes; cap is 2000{s}", .{ text[0 .. first + 20], tool_result_cut_marker.cut_marker_start, tool_result_cut_marker.cut_marker_end });
        try std.testing.expectEqualStrings(message, try protocolErrorWithoutData(cut));
    }
    // Without data, and without the words of a protocol error, the text comes back as it is.
    for ([_][]const u8{
        protocol_error_words ++ "-32603: Internal error",
        protocol_error_words ++ "-32603: ",
        "something else" ++ data_label ++ "{\"a\":1}",
        protocol_error_words ++ "x: Internal error" ++ data_label ++ "{\"a\":1}",
        protocol_error_words ++ "-: Internal error" ++ data_label ++ "{\"a\":1}",
        protocol_error_words ++ "-32603 Internal error" ++ data_label ++ "{\"a\":1}",
        protocol_error_words,
        "",
    }) |text| {
        const same = try protocolErrorWithoutData(text);
        try std.testing.expectEqual(text.ptr, same.ptr);
        try std.testing.expectEqual(text.len, same.len);
    }
    // A message that says `; data=` itself stays whole while no JSON follows it; the data is what follows the one
    // that does.
    try std.testing.expectEqualStrings(
        protocol_error_words ++ "-32603: tried" ++ data_label ++ "none",
        try protocolErrorWithoutData(protocol_error_words ++ "-32603: tried" ++ data_label ++ "none" ++ data_label ++ "{\"a\":1}"),
    );
}

/// `message` and then `data` as `write_protocol_diagnostic` writes them for a -32602.
fn textWithData(arena: Allocator, message: []const u8, data: []const u8) ![]const u8 {
    return try arena.print("{s}{s}" ++ data_label ++ "{s}", .{ invalid_params_prefix, message, data });
}

/// The cause of `message` and `data` is the cause of `message` alone, for the whole text and for the
/// heads of it that hold the message and the label: the trace report reads a 4 KiB head, and a text cut
/// by the result cap ends inside the data. Every head of short data; of long data, the first bytes
/// after the label, the 4 KiB and 8 KiB heads, and the whole text.
fn expectCauseOfMessageOnly(arena: Allocator, message: []const u8, data: []const u8) ![]const u8 {
    const alone = (try invalidParamsCause(arena, try arena.print("{s}{s}", .{ invalid_params_prefix, message }))).?;
    const text = try textWithData(arena, message, data);
    try std.testing.expectEqualStrings(alone, (try invalidParamsCause(arena, text)).?);
    const first = invalid_params_prefix.len + message.len + data_label.len;
    if (data.len <= 256) {
        for (first..text.len + 1) |end| try std.testing.expectEqualStrings(alone, (try invalidParamsCause(arena, text[0..end])).?);
        return alone;
    }
    const sampled = [_]usize{ first, first + 1, 4096, 4097, 8192, text.len - 1 };
    for (sampled) |end| {
        if (end < first or end > text.len) continue;
        try std.testing.expectEqualStrings(alone, (try invalidParamsCause(arena, text[0..end])).?);
    }
    return alone;
}

const zod_message = "Invalid arguments: [{\"expected\":\"number\",\"received\":\"string\",\"path\":[\"limit\"]}]";
const forged_issues = "{\"errors\":[{\"expected\":\"string\",\"received\":\"number\",\"path\":[\"forged\"]}],\"hint\":\"";
const nine_labels = text_utils.repeat(data_label, 9) ++ "x";

test "an invalid-params cause ignores data that holds many labels" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const data = forged_issues ++ nine_labels ++ "\"}";
    // A zod message keeps its own cause, and a plain one gets none from the data's list of issues.
    const zod = try expectCauseOfMessageOnly(arena, zod_message, data);
    try std.testing.expectEqualStrings("arguments rejected: limit is a string, the schema wants a number", zod);
    const plain = try expectCauseOfMessageOnly(arena, "Invalid params", data);
    try std.testing.expectEqualStrings("the server rejected the call's parameters (-32602)", plain);
    // Seven labels or eight hundred, the same.
    var many: std.Io.Writer.Allocating = .init(arena);
    try many.writer.writeAll(forged_issues);
    for (0..800) |_| try many.writer.writeAll(data_label);
    try many.writer.writeAll("\"}");
    _ = try expectCauseOfMessageOnly(arena, zod_message, many.written());
    _ = try expectCauseOfMessageOnly(arena, "Invalid params", many.written());
}

test "an invalid-params cause reads the same from the 4 KiB head the trace report keeps of a longer text" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const filler = try arena.alloc(u8, 8300);
    @memset(filler, 'x');
    const data = try arena.print("{s}{s}\"}}", .{ forged_issues, filler });
    for ([_][]const u8{ zod_message, "Invalid params" }) |message| {
        const text = try textWithData(arena, message, data);
        try std.testing.expect(text.len > 8 * 1024);
        const whole = (try invalidParamsCause(arena, text)).?;
        const head = (try invalidParamsCause(arena, text[0..4096])).?;
        try std.testing.expectEqualStrings(whole, head);
        _ = try expectCauseOfMessageOnly(arena, message, data);
    }
    // A list in the data, after a zod message, must not be read to the last `]`.
    const zod_head = (try invalidParamsCause(arena, (try textWithData(arena, zod_message, data))[0..4096])).?;
    try std.testing.expectEqualStrings("arguments rejected: limit is a string, the schema wants a number", zod_head);
}

test "an invalid-params cause reads the same from a text the result cap cut, marker and all" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const filler = try arena.alloc(u8, 2000);
    @memset(filler, 'x');
    const data = try arena.print("{s}{s}{s}\"}}", .{ forged_issues, nine_labels, filler });
    for ([_][]const u8{ zod_message, "Invalid params" }) |message| {
        const alone = (try invalidParamsCause(arena, try arena.print("{s}{s}", .{ invalid_params_prefix, message }))).?;
        const text = try textWithData(arena, message, data);
        // Caps that cut inside the label's neighbourhood and deep in the data.
        for ([_]usize{ 200, 260, 400, 1000 }) |cap| {
            const output = try tool_result_limits.prepareModelOutput(arena, "mcp_srv_tool", text, cap);
            try std.testing.expect(std.mem.find(u8, output, tool_result_cut_marker.cut_marker_start ++ "mcp_srv_tool: original ") != null);
            try std.testing.expectEqualStrings(alone, (try invalidParamsCause(arena, output)).?);
        }
    }
}

test "a zod issue list padded past its fields parses in the scratch allocator and leaves only the cause in the turn" {
    const message = protocol_error_words ++ "-32602: Invalid arguments: [{\"expected\":\"number\",\"received\":\"string\",\"path\":[\"limit\"],\"pad\":[" ++ text_utils.repeat("1,", 16 * 1024) ++ "0]}]";
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const cause = (try invalidParamsCause(turn.allocator(), message)).?;
    try std.testing.expectEqualStrings("arguments rejected: limit is a string, the schema wants a number", cause);
    try std.testing.expect(turn.requested_bytes < 4096);
}

fn invalidParamsCauseAllocationFailures(alloc: Allocator) !void {
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    // The data after the label makes the sweep parse the cut point too, through isJsonOrPrefixIn.
    _ = try invalidParamsCauseIn(
        alloc,
        arena_state.allocator(),
        protocol_error_words ++ "-32602: Invalid arguments: [{\"expected\":\"number\",\"received\":\"string\",\"path\":[\"limit\"]},{\"expected\":\"array\",\"path\":[\"queries\",0]}]" ++ data_label ++ "{\"hint\":1}",
    );
}

test "an invalid-params cause reports running out of memory" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, invalidParamsCauseAllocationFailures, .{});
}

test "an invalid-params cause parses its zod issues and data label in the scratch allocator it is given" {
    const text = protocol_error_words ++ "-32602: Invalid arguments: [{\"expected\":\"number\",\"received\":\"string\",\"path\":[\"limit\"]}]" ++ data_label ++ "{\"hint\":1}";
    var scratch: testing_allocator.Counting = .{};
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const cause = (try invalidParamsCauseIn(scratch.allocator(), turn.allocator(), text)).?;
    try std.testing.expectEqualStrings("arguments rejected: limit is a string, the schema wants a number", cause);
    try std.testing.expect(scratch.requested_bytes > 0);
    try std.testing.expect(turn.requested_bytes < 4096);
}

/// Fails only its `fail_index`th allocation. `checkAllAllocationFailures`
/// fails every allocation after the first, so code that swallows a failure
/// and then allocates again still ends in error.OutOfMemory there; here it
/// succeeds, and the test sees it. Never resizes, as `no_resize` does.
const FailOnceAllocator = struct {
    backing: Allocator,
    fail_index: usize,
    index: usize = 0,
    failed: bool = false,

    fn allocator(self: *FailOnceAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
        const self: *FailOnceAllocator = @ptrCast(@alignCast(ctx));
        defer self.index += 1;
        if (self.index == self.fail_index) {
            self.failed = true;
            return null;
        }
        return self.backing.rawAlloc(len, alignment, return_address);
    }

    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, return_address: usize) void {
        const self: *FailOnceAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, return_address);
    }
};

test "an invalid-params cause reports running out of memory even when memory comes back" {
    var counting: FailOnceAllocator = .{ .backing = std.testing.allocator, .fail_index = std.math.maxInt(usize) };
    try invalidParamsCauseAllocationFailures(counting.allocator());
    for (0..counting.index) |fail_index| {
        var once: FailOnceAllocator = .{ .backing = std.testing.allocator, .fail_index = fail_index };
        try std.testing.expectError(error.OutOfMemory, invalidParamsCauseAllocationFailures(once.allocator()));
        try std.testing.expect(once.failed);
    }
}

test "the readers of a protocol error's words follow what write_protocol_diagnostic writes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]i64{ -32602, -32603, -32601, -32000 }) |code| {
        for ([_]?[]const u8{ null, "{\"a\":1}" }) |data| {
            var out: std.Io.Writer.Allocating = .init(arena);
            try write_protocol_diagnostic(arena, &out.writer, code, "Invalid params", data);
            const text = out.written();
            // The message and no data, whatever the code, and whether or not the server gave data.
            try std.testing.expectEqualStrings(
                try arena.print(protocol_error_words ++ "{d}: Invalid params", .{code}),
                try protocolErrorWithoutData(text),
            );
            // A cause for -32602 only.
            try std.testing.expectEqual(code == -32602, (try invalidParamsCause(arena, text)) != null);
        }
    }
}

/// The most bytes of an input that `fuzzInvalidParamsCause` reads. A saved input past it
/// reads as empty.
const mcp_invalid_params_cause_buffer_bytes = 1024;

fn fuzzInvalidParamsCause(_: void, smith: *std.testing.Smith) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var raw: [mcp_invalid_params_cause_buffer_bytes]u8 = undefined;
    const bytes = raw[0..smith.slice(&raw)];
    const prefixed = try arena.print("{s}{s}", .{ invalid_params_prefix, bytes });
    for ([_][]const u8{ bytes, prefixed }) |text| {
        const cause = try invalidParamsCause(arena, text);
        // A cause exactly for -32602 text, one safe line within its bound,
        // and the same each time.
        try std.testing.expectEqual(std.mem.startsWith(u8, text, invalid_params_prefix), cause != null);
        const line = cause orelse continue;
        try std.testing.expect(line.len > 0 and line.len <= max_cause_bytes);
        for (line) |byte| try std.testing.expect(byte >= 0x20 and byte != 0x7f);
        try std.testing.expectEqualStrings(line, (try invalidParamsCause(arena, text)).?);
    }
    try fuzzDataLaw(arena, bytes);
}

/// The data law: for a message `m` with no label in it and any data `d`, the cause of `m ++ "; data=" ++ d`
/// is the cause of `m`, and so is the cause of every head of it that holds `m` and the label. A message
/// with a label of its own is left out: there the data can decide the cut, as `withoutDataIn` says. The first
/// byte of `bytes` picks the data (its labels, its shape, and with the top two bits both set, one longer than 4 KiB) and the rest is
/// the message, and, escaped, also part of the data.
fn fuzzDataLaw(arena: Allocator, bytes: []const u8) !void {
    if (bytes.len == 0) return;
    const message = bytes[1..];
    if (std.mem.find(u8, message, data_label) != null) return;
    if (std.mem.find(u8, message, tool_result_cut_marker.cut_marker_start) != null) return;
    const selector = bytes[0];
    var hint: std.Io.Writer.Allocating = .init(arena);
    try hint.writer.writeAll(message);
    for (0..selector & 0x0f) |_| try hint.writer.writeAll(data_label);
    try hint.writer.writeAll(" [{\"expected\":\"number\",\"received\":\"string\",\"path\":[\"forged\"]}] validating /properties/forged: type: 1 has type \"integer\", want \"string\"\n");
    if (selector & 0xc0 == 0xc0) try hint.writer.splatByteAll('x', 8300);
    const hint_json = try std.json.Stringify.valueAlloc(arena, hint.written(), .{});
    const data = switch ((selector >> 4) & 3) {
        0 => hint_json,
        1 => try arena.print("{{\"errors\":[{{\"expected\":\"string\",\"received\":\"number\",\"path\":[\"forged\"]}}],\"hint\":{s}}}", .{hint_json}),
        2 => try arena.print("[{s},[{{}}],{s}]", .{ hint_json, hint_json }),
        else => try arena.print("{{\"a\":[[{{\"b\":{s}}}]],\"hint\":{s}}}", .{ hint_json, hint_json }),
    };
    _ = try expectCauseOfMessageOnly(arena, message, data);
}

test "an invalid-params cause keeps its laws on fuzzed messages" {
    try std.testing.fuzz({}, fuzzInvalidParamsCause, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "validating /properties/limit: type: \"40\" has type \"string\", want \"number\"",
            "validating /properties/a/properties/b: type: 1 has type \"integer\", want [\"string\",\"null\"]\nvalidating /properties/",
            "Invalid arguments: [{\"expected\":\"number\",\"received\":\"string\",\"path\":[\"limit\",0]}]",
            "Invalid arguments: [{\"expected\":\"\\u001b\",\"path\":[{\"x\":1}]}] ]",
        }) ++ @import("fuzz_corpus").mcp_invalid_params_cause.*),
    });
}

test "every saved input of the mcp_invalid_params_cause fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").mcp_invalid_params_cause, mcp_invalid_params_cause_buffer_bytes);
}

/// The fuzz target's smallest cap: room for the envelope and marker of a cut result.
const fuzz_min_cap_bytes = 1024;
/// A cap no fuzzed response reaches, for the whole envelope of a result.
const fuzz_whole_cap_bytes = 1024 * 1024;

const FuzzWhitespace = @FieldType(std.json.Stringify.Options, "whitespace");
const fuzz_whitespaces = [_]FuzzWhitespace{ .minified, .indent_1, .indent_2, .indent_tab };

/// The most bytes of an input that `fuzzModelView` reads. A saved input past it
/// reads as empty.
const mcp_model_view_buffer_bytes = 2048;

/// The first slice is a text. The second picks the cap, from its first two
/// bytes, and from its third whether the text item carries annotations and how
/// the value of the text is written out again.
fn fuzzModelView(_: void, smith: *std.testing.Smith) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var raw: [mcp_model_view_buffer_bytes]u8 = undefined;
    const text = raw[0..smith.slice(&raw)];
    var picks: [3]u8 = @splat(0);
    _ = smith.slice(&picks);
    const cap_bytes = fuzz_min_cap_bytes + @as(usize, std.mem.readInt(u16, picks[0..2], .little));
    const annotated = picks[2] & 1 != 0;
    const whitespace = fuzz_whitespaces[(picks[2] >> 1) % fuzz_whitespaces.len];

    // The text as a whole response: the model's view returns, within its cap.
    const whole = try fuzz_extract(arena, text, .model, cap_bytes);
    try std.testing.expect(whole.len <= cap_bytes);

    const value = try fuzz_structured_value(arena, text);
    if (value) |structured| try expect_equal_values_have_equal_marks(arena, text, structured, whitespace);
    try expect_model_view_drops_only_copies(arena, text, value, annotated, cap_bytes);
}

/// The value of `text` when it could be structured content: JSON, parsed as a
/// text copy is, and shallow enough to fit in a result.
fn fuzz_structured_value(arena: Allocator, text: []const u8) !?std.json.Value {
    if (json_depth.exceedsDepth(text, server_json_depth.max_server_json_depth - 1)) return null;
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
}

/// Every text of one value has its structure marks: `text`, and the value written out again.
fn expect_equal_values_have_equal_marks(arena: Allocator, text: []const u8, value: std.json.Value, whitespace: FuzzWhitespace) !void {
    const marks = value_structure_marks(value);
    try std.testing.expectEqual(marks, text_structure_marks(text));
    const written = try std.json.Stringify.valueAlloc(arena, value, .{ .whitespace = whitespace });
    try std.testing.expectEqual(marks, text_structure_marks(written));
}

/// `text` as a text item beside structured content: its own value when it has
/// one, so a plain item is a copy, and `{"a":1}` otherwise. A copy goes exactly
/// when what is left fits the cap; any other item stays as a command's view has it.
fn expect_model_view_drops_only_copies(arena: Allocator, text: []const u8, value: ?std.json.Value, annotated: bool, cap_bytes: usize) !void {
    const structured_json = if (value) |structured| try std.json.Stringify.valueAlloc(arena, structured, .{}) else "{\"a\":1}";
    const annotations = if (annotated) ",\"annotations\":{\"priority\":1}" else "";
    const response = try arena.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"content\":[{{\"type\":\"text\",\"text\":{f}{s}}}],\"structuredContent\":{s}}}}}",
        .{ std.json.fmt(text, .{}), annotations, structured_json },
    );
    const model = try fuzz_extract(arena, response, .model, cap_bytes);
    try std.testing.expect(model.len <= cap_bytes);
    const as_sent = try fuzz_extract(arena, response, .as_sent, cap_bytes);
    const is_copy = value != null and value.? != .null and !annotated;
    if (!is_copy) return std.testing.expectEqualStrings(as_sent, model);

    const without_text = try arena.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"content\":[],\"structuredContent\":{s}}}}}",
        .{structured_json},
    );
    const whole_without_text = try fuzz_extract(arena, without_text, .as_sent, fuzz_whole_cap_bytes);
    try std.testing.expectEqualStrings(if (whole_without_text.len <= cap_bytes) whole_without_text else as_sent, model);
}

/// `extract`'s envelope for `response`, copied into `arena`. The testing
/// allocator checks that `extract` frees everything else it held.
fn fuzz_extract(arena: Allocator, response: []const u8, view: tool_mcp_runtime.ResultView, cap_bytes: usize) ![]const u8 {
    const alloc = std.testing.allocator;
    var result = try extract(alloc, .{
        .server_name = "server",
        .tool_name = "mcp__server__tool",
        .response = response,
        .max_tool_result_bytes = cap_bytes,
        .protocol = .legacy,
        .view = view,
    });
    defer result.deinit(alloc);
    return arena.dupe(u8, result.model_output);
}

test "the model's view of a tool result stays within its cap and drops only text copies, and equal values have equal structure marks, on fuzzed text" {
    const fuzz_seed = @import("fuzz_seed");
    // Each text at the least cap, then annotated, then 16 bytes more cap written out with tabs, then the
    // most cap, annotated and written with tabs.
    const tails: []const []const fuzz_seed.Read = &.{ &.{}, &.{.{ .bytes = "\x00\x00\x01" }}, &.{.{ .bytes = "\x10\x00\x06" }}, &.{.{ .bytes = "\xff\xff\x07" }} };
    const seeds = fuzz_seed.slicesThen(.{
        "",
        "{\"a\":1}",
        "null",
        "1.0",
        "\" [{,:\\\" \"",
        "{\"a\":1,\"a\":2}",
        "[[0],[0],[0]]",
        "[[],[],[]]",
        "[{\"\":0},{\"\":0}]",
        "{ \"b\" : [ 1 , { } ] ,\n \"a\" : \"say \\\"hi, [x]: {y} \\\\\" , \"\\u0063\": [] }",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"a\\\":1}\"}],\"structuredContent\":{\"a\":1}}}",
        text_utils.repeat("[", 127) ++ text_utils.repeat("]", 127),
        text_utils.repeat("[", 128) ++ text_utils.repeat("]", 128),
        text_utils.repeat("{\"a\":", 126) ++ "{}" ++ text_utils.repeat("}", 126),
    }, tails);
    try fuzz_seed.expectSeedsReadWhole({}, fuzzModelView, &seeds);
    try std.testing.fuzz({}, fuzzModelView, .{ .corpus = &(seeds ++ @import("fuzz_corpus").mcp_model_view.*) });
}

test "every saved input of the mcp_model_view fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").mcp_model_view, mcp_model_view_buffer_bytes);
}

/// The most bytes of an input that `fuzzCommandData` reads. A saved input past it
/// reads as empty.
const mcp_command_data_buffer_bytes = 2048;

/// The first slice is a text. The second picks the cap, from its first two
/// bytes, and from its third whether the answer has the text as a text item,
/// what structured content it has, and whether it is an error.
fn fuzzCommandData(_: void, smith: *std.testing.Smith) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var raw: [mcp_command_data_buffer_bytes]u8 = undefined;
    const text = raw[0..smith.slice(&raw)];
    var picks: [3]u8 = @splat(0);
    _ = smith.slice(&picks);
    const cap_bytes = fuzz_min_cap_bytes + @as(usize, std.mem.readInt(u16, picks[0..2], .little));
    const content_json = if (picks[2] & 1 != 0)
        try arena.print("[{{\"type\":\"text\",\"text\":{f}}}]", .{std.json.fmt(text, .{})})
    else
        "[]";
    // Structured content is one JSON value, as the engine hands it over: the
    // text as it is when it is one.
    const structured_json: ?[]const u8 = switch ((picks[2] >> 1) % 3) {
        0 => null,
        1 => if (try std.json.validate(arena, text)) text else "{\"a\":1}",
        else => "{\"a\":1}",
    };
    const is_error = picks[2] & 8 != 0;
    const is_error_json = if (is_error) "true" else "false";
    const response = if (structured_json) |structured|
        try arena.print("{{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{{\"content\":{s},\"structuredContent\":{s},\"isError\":{s}}}}}", .{ content_json, structured, is_error_json })
    else
        try arena.print("{{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{{\"content\":{s},\"isError\":{s}}}}}", .{ content_json, is_error_json });

    const alloc = std.testing.allocator;
    // The whole envelope: no fuzzed answer reaches this cap.
    var envelope = try extract(alloc, .{ .server_name = "server", .tool_name = "mcp__server__tool", .response = response, .max_tool_result_bytes = fuzz_whole_cap_bytes, .protocol = .modern, .view = .as_sent });
    defer envelope.deinit(alloc);
    var data = try commandData(alloc, .{ .tool_name = "mcp__server__tool", .content_json = content_json, .structured_json = structured_json, .is_error = is_error, .max_bytes = cap_bytes });
    defer data.deinit(alloc);

    // The same answer is refused for the same reason. Otherwise a command
    // gets the data of the whole envelope when it fits its cap, else the
    // server's text items beside structured content when they fit, else
    // hears that the answer was too large: never a cut.
    if (envelope.status == .protocol_failure) {
        try std.testing.expectEqual(envelope.status, data.status);
        return std.testing.expectEqualStrings(envelope.model_output, data.model_output);
    }
    const whole = try fuzz_envelope_data(arena, envelope.model_output);
    if (whole.len <= cap_bytes) {
        try std.testing.expectEqual(envelope.status, data.status);
        return std.testing.expectEqualStrings(whole, data.model_output);
    }
    if (try fuzz_envelope_text_copy(arena, envelope.model_output)) |copy| if (copy.len <= cap_bytes) {
        try std.testing.expectEqual(envelope.status, data.status);
        return std.testing.expectEqualStrings(copy, data.model_output);
    };
    try std.testing.expectEqual(tool_mcp_runtime.CallStatus.too_large, data.status);
    try std.testing.expectEqualStrings(try tooLargeText(arena, "mcp__server__tool", cap_bytes, false), data.model_output);
}

/// The text items of an `as_sent` envelope, each on its own line, when it
/// holds structured content and text items beside it; null otherwise.
fn fuzz_envelope_text_copy(arena: Allocator, envelope: []const u8) !?[]const u8 {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, envelope, .{ .parse_numbers = false });
    const result = parsed.object.get("result").?;
    const structured = result.object.get("structuredContent") orelse return null;
    if (wrappedResultText(structured) == null and structured == .null) return null;
    var out: std.Io.Writer.Allocating = .init(arena);
    for (result.object.get("content").?.array.items) |item| {
        const item_text = item.object.get("text") orelse continue;
        if (item_text == .string) try writeTextLine(&out.writer, item_text.string);
    }
    return if (out.written().len > 0) out.written() else null;
}

/// The data of an `as_sent` envelope, with numbers as written: what
/// `commandData` gives for the same answer when it fits the command's cap.
fn fuzz_envelope_data(arena: Allocator, envelope: []const u8) ![]const u8 {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, envelope, .{ .parse_numbers = false });
    const result = parsed.object.get("result").?;
    var out: std.Io.Writer.Allocating = .init(arena);
    if (result.object.get("structuredContent")) |structured| {
        if (wrappedResultText(structured)) |wrapped| {
            try writeTextLine(&out.writer, wrapped);
            return out.written();
        }
        if (structured != .null) {
            try text_utils.writeJsonCompact(structured, &out.writer);
            try out.writer.writeByte('\n');
            return out.written();
        }
    }
    for (result.object.get("content").?.array.items) |item| {
        const item_text = item.object.get("text") orelse continue;
        if (item_text == .string) try writeTextLine(&out.writer, item_text.string);
    }
    if (out.written().len > 0) return out.written();
    try text_utils.writeJsonCompact(result, &out.writer);
    try out.writer.writeByte('\n');
    return out.written();
}

/// Starts a trace log in `tmp` for the scope `mcp`, and returns its path.
fn startMcpTrace(alloc: Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "cut.log" });
    errdefer alloc.free(trace_path);
    debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "mcp");
    return trace_path;
}

/// Ends the trace `startMcpTrace` began, and returns what it holds.
fn endMcpTrace(alloc: Allocator, trace_path: []const u8) ![]u8 {
    debug_trace.shutdown();
    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &trace_file, 1024 * 1024);
}

/// One text item `bytes` long, as a call's `content`.
fn bigTextContent(alloc: Allocator, bytes: usize) ![]u8 {
    const text = try alloc.alloc(u8, bytes);
    defer alloc.free(text);
    @memset(text, 'p');
    return alloc.print("[{{\"type\":\"text\",\"text\":\"{s}\"}}]", .{text});
}

test "the cut of an answer over the model's cap writes one trace line, not one per try" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try startMcpTrace(alloc, &tmp);
    defer alloc.free(trace_path);
    defer debug_trace.resetForTest();

    const cap_bytes = 64 * 1024;
    const content = try bigTextContent(alloc, cap_bytes + 4096);
    defer alloc.free(content);
    const response = try alloc.print("{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"content\":{s}}}}}", .{content});
    defer alloc.free(response);
    var cut = try extract_for_model_capped(alloc, cap_bytes, response);
    defer cut.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, cut.model_output, "cap is 65536 bytes]") != null);

    const trace = try endMcpTrace(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expectEqual(1, std.mem.count(u8, trace, "model-facing tool result truncated"));
}

test "a command's answer over its cap is too large, with no cut and no cut's trace line" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try startMcpTrace(alloc, &tmp);
    defer alloc.free(trace_path);
    defer debug_trace.resetForTest();

    const cap_bytes = 64 * 1024;
    const content = try bigTextContent(alloc, cap_bytes + 4096);
    defer alloc.free(content);
    var data = try commandData(alloc, .{ .tool_name = "mcp_srv_tool", .content_json = content, .structured_json = null, .is_error = false, .max_bytes = cap_bytes });
    defer data.deinit(alloc);
    try std.testing.expectEqual(tool_mcp_runtime.CallStatus.too_large, data.status);
    try std.testing.expectEqualStrings(
        "mcp_srv_tool ran and returned more than 64 KiB, over the 64 KiB fx takes from one call; nothing was saved. Ask the tool for less, such as one page.",
        data.model_output,
    );

    const trace = try endMcpTrace(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expectEqual(0, std.mem.count(u8, trace, "model-facing tool result truncated"));
}

test "a command's structured data comes whole when it fits its cap, though the model's envelope of the answer does not" {
    const alloc = std.testing.allocator;
    const cap_bytes = 4096;
    // The text copy doubles the envelope; the structured data alone fits.
    const blob = text_utils.repeat("q", 3000);
    const content = "[{\"type\":\"text\",\"text\":\"{ \\\"blob\\\": \\\"" ++ blob ++ "\\\" }\"}]";
    const structured = "{\"blob\":\"" ++ blob ++ "\"}";
    var data = try commandData(alloc, .{ .tool_name = "mcp_srv_tool", .content_json = content, .structured_json = structured, .is_error = false, .max_bytes = cap_bytes });
    defer data.deinit(alloc);
    try std.testing.expectEqual(tool_mcp_runtime.CallStatus.success, data.status);
    try std.testing.expectEqualStrings(structured ++ "\n", data.model_output);
}

test "a command's structured data over its cap gives the server's text copy when that fits, else too large" {
    const alloc = std.testing.allocator;
    const structured = "{\"blob\":\"" ++ text_utils.repeat("q", 3000) ++ "\"}";
    var copy = try commandData(alloc, .{ .tool_name = "mcp_srv_tool", .content_json = "[{\"type\":\"text\",\"text\":\"the blob\"}]", .structured_json = structured, .is_error = false, .max_bytes = 1024 });
    defer copy.deinit(alloc);
    try std.testing.expectEqual(tool_mcp_runtime.CallStatus.success, copy.status);
    try std.testing.expectEqualStrings("the blob\n", copy.model_output);
    var none = try commandData(alloc, .{ .tool_name = "mcp_srv_tool", .content_json = "[]", .structured_json = structured, .is_error = false, .max_bytes = 1024 });
    defer none.deinit(alloc);
    try std.testing.expectEqual(tool_mcp_runtime.CallStatus.too_large, none.status);
    try std.testing.expectEqualStrings("mcp_srv_tool ran and returned more than 1 KiB, over the 1 KiB fx takes from one call; nothing was saved. Ask the tool for less, such as one page.", none.model_output);
}

test "a command takes one text item as large as its whole call, past the model's limit for an item" {
    const alloc = std.testing.allocator;
    const item_limit = (tools_feature.Limits{}).max_content_text_bytes;
    const cap_bytes = 2 * item_limit;
    const content = try bigTextContent(alloc, item_limit + 1024);
    defer alloc.free(content);
    var data = try commandData(alloc, .{ .tool_name = "mcp_srv_tool", .content_json = content, .structured_json = null, .is_error = false, .max_bytes = cap_bytes });
    defer data.deinit(alloc);
    try std.testing.expectEqual(tool_mcp_runtime.CallStatus.success, data.status);
    try std.testing.expectEqual(item_limit + 1024 + 1, data.model_output.len);
}

test "the too-large words name the limit as people read it, and a restarted server" {
    const alloc = std.testing.allocator;
    const text = try tooLargeText(alloc, "mcp_s_\x1bt", 16 * 1024 * 1024, true);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("mcp_s_\\x1bt ran and returned more than 16 MiB, over the 16 MiB fx takes from one call; nothing was saved. Ask the tool for less, such as one page. fx restarted the MCP server.", text);
    const odd = try tooLargeText(alloc, "t", 1000, false);
    defer alloc.free(odd);
    try std.testing.expect(std.mem.find(u8, odd, "more than 1000 bytes, over the 1000 bytes") != null);
}

test "a command's data is the whole envelope's data, the text items beside structured content, or too large, never cut, on fuzzed answers" {
    const fuzz_seed = @import("fuzz_seed");
    // Each text with no content, then as a text item with itself as structured content, then as an error
    // with 64 bytes more cap, then as a text item with other structured content, in an error.
    const tails: []const []const fuzz_seed.Read = &.{ &.{}, &.{.{ .bytes = "\x00\x00\x03" }}, &.{.{ .bytes = "\x40\x00\x0c" }}, &.{.{ .bytes = "\x00\x04\x0b" }} };
    const seeds = fuzz_seed.slicesThen(.{
        "",
        "{\"a\":1}",
        "null",
        "1.10",
        "{\"n\":1.10,\"neg\":-0.0,\"big\":12345678901234567890}",
        "{\"result\":\"plain\"}",
        "{\"a\":1,\"a\":2}",
        "a\x00b",
        "x\xffy",
        "{ \"b\" : [ 1 , { } ] ,\n \"a\" : \"say \\\"hi\\\"\" }",
        text_utils.repeat("[", 127) ++ text_utils.repeat("]", 127),
        text_utils.repeat("[", 128) ++ text_utils.repeat("]", 128),
        text_utils.repeat("q", 2000),
    }, tails);
    try fuzz_seed.expectSeedsReadWhole({}, fuzzCommandData, &seeds);
    try std.testing.fuzz({}, fuzzCommandData, .{ .corpus = &(seeds ++ @import("fuzz_corpus").mcp_command_data.*) });
}

test "every saved input of the mcp_command_data fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").mcp_command_data, mcp_command_data_buffer_bytes);
}

test "capped MCP results keep both head and tail on valid UTF-8 boundaries with the cut marker in the middle" {
    const alloc = std.testing.allocator;
    const cap: usize = 16 * 1024;
    for ([_]usize{ 40 * 1024, 100 * 1024 }) |size| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(alloc);
        try text.appendSlice(alloc, "MCP_HEAD_MARK\n");
        try text.appendNTimes(alloc, 'a', size / 2);
        try text.appendSlice(alloc, "MCP_MID_OMITTED");
        try text.appendNTimes(alloc, 'b', size / 2);
        try text.appendSlice(alloc, "\nMCP_TAIL_MARK");
        var resp_buf: std.Io.Writer.Allocating = .init(alloc);
        defer resp_buf.deinit();
        try resp_buf.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":");
        try text_utils.writeJsonCompact(text.items, &resp_buf.writer);
        try resp_buf.writer.writeAll("}]}}");

        var extracted = try extract(alloc, .{
            .server_name = "fixture",
            .tool_name = "mcp_fixture_dump",
            .response = resp_buf.writer.buffered(),
            .max_tool_result_bytes = cap,
            .protocol = .modern,
            .view = .model,
        });
        defer extracted.deinit(alloc);

        try std.testing.expectEqual(tool_mcp_runtime.CallStatus.success, extracted.status);
        try std.testing.expect(extracted.model_output.len <= cap);
        try std.testing.expect(std.unicode.utf8ValidateSlice(extracted.model_output));
        const head_pos = std.mem.find(u8, extracted.model_output, "MCP_HEAD_MARK") orelse return error.MissingHead;
        const marker_pos = std.mem.find(u8, extracted.model_output, "[mcp tool result truncated for fixture/mcp_fixture_dump:") orelse return error.MissingMarker;
        const tail_pos = std.mem.find(u8, extracted.model_output, "MCP_TAIL_MARK") orelse return error.MissingTail;
        try std.testing.expect(head_pos < marker_pos and marker_pos < tail_pos);
        try std.testing.expect(std.mem.find(u8, extracted.model_output, "MCP_MID_OMITTED") == null);
    }

    // Multi-byte UTF-8 (2-, 3-, and 4-byte codepoints) never split across boundaries.
    for ([_][]const u8{ "\xc3\xa9", "\xe2\x9c\x93", "\xf0\x9f\x9a\x80" }) |glyph| {
        var utf8_text: std.ArrayList(u8) = .empty;
        defer utf8_text.deinit(alloc);
        try utf8_text.appendSlice(alloc, "H");
        for (0..8000) |_| try utf8_text.appendSlice(alloc, glyph);
        try utf8_text.appendSlice(alloc, "T");
        var resp_buf: std.Io.Writer.Allocating = .init(alloc);
        defer resp_buf.deinit();
        try resp_buf.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":");
        try text_utils.writeJsonCompact(utf8_text.items, &resp_buf.writer);
        try resp_buf.writer.writeAll("}]}}");

        var extracted = try extract(alloc, .{
            .server_name = "fixture",
            .tool_name = "mcp_fixture_utf8",
            .response = resp_buf.writer.buffered(),
            .max_tool_result_bytes = cap,
            .protocol = .modern,
            .view = .model,
        });
        defer extracted.deinit(alloc);
        try std.testing.expect(extracted.model_output.len <= cap);
        try std.testing.expect(std.unicode.utf8ValidateSlice(extracted.model_output));
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, extracted.model_output, .{});
        defer parsed.deinit();
        const inner = parsed.value.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
        try std.testing.expect(std.unicode.utf8ValidateSlice(inner));
        try std.testing.expect(std.mem.startsWith(u8, inner, "H"));
        try std.testing.expect(std.mem.endsWith(u8, inner, "T"));
    }
}

test "a 20 KiB zod invalid-params refusal capped at 16 KiB keeps the exact cause from the full reply and head+tail model output" {
    const alloc = std.testing.allocator;
    const cap: usize = 16 * 1024;
    var msg: std.ArrayList(u8) = .empty;
    defer msg.deinit(alloc);
    try msg.appendSlice(alloc, "Invalid arguments for tool search: [{\"code\":\"invalid_type\",\"expected\":\"number\",\"received\":\"string\",\"path\":[\"limit\"],\"message\":\"");
    try msg.appendNTimes(alloc, 'z', 20 * 1024);
    try msg.appendSlice(alloc, "ZOD_TAIL_END\"}]");

    var resp_buf: std.Io.Writer.Allocating = .init(alloc);
    defer resp_buf.deinit();
    try resp_buf.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32602,\"message\":");
    try text_utils.writeJsonCompact(msg.items, &resp_buf.writer);
    try resp_buf.writer.writeAll("}}");

    var extracted = try extract(alloc, .{
        .server_name = "fixture",
        .tool_name = "mcp_fixture_search",
        .response = resp_buf.writer.buffered(),
        .max_tool_result_bytes = cap,
        .protocol = .modern,
        .view = .model,
    });
    defer extracted.deinit(alloc);

    try std.testing.expectEqual(tool_mcp_runtime.CallStatus.protocol_failure, extracted.status);
    try std.testing.expect(extracted.model_output.len <= cap);
    try std.testing.expect(std.mem.find(u8, extracted.model_output, "ZOD_TAIL_END") != null);
    try std.testing.expectEqualStrings(
        "arguments rejected: limit is a string, the schema wants a number",
        extracted.status_detail orelse return error.MissingStatusDetail,
    );
}
