//! The JSON-RPC 2.0 codec for ACP: frames to bytes and back, one JSON value per line.
const std = @import("std");

const Allocator = std.mem.Allocator;

pub fn writeJsonStr(s: []const u8, w: *std.Io.Writer) !void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0x08 => try w.writeAll("\\b"),
            0x0c => try w.writeAll("\\f"),
            else => {
                if (c < 0x20) {
                    try w.print("\\u{x:0>4}", .{c});
                } else {
                    try w.writeByte(c);
                }
            },
        }
    }
    try w.writeByte('"');
}

/// Writes JSON a caller built into a frame. Frames are newline-delimited, and
/// valid JSON holds a raw CR or LF only as whitespace between tokens, so each
/// one is written as a space. A host tool call's input, for example, is the
/// model's own text and may be pretty-printed.
pub fn writeOneLine(w: *std.Io.Writer, json: []const u8) !void {
    if (std.mem.findScalar(u8, json, '\n') == null and std.mem.findScalar(u8, json, '\r') == null) {
        return w.writeAll(json);
    }
    var rest = json;
    while (std.mem.findAny(u8, rest, "\r\n")) |index| {
        try w.writeAll(rest[0..index]);
        try w.writeByte(' ');
        rest = rest[index + 1 ..];
    }
    try w.writeAll(rest);
}

/// The codes fx answers with. A code that ACP's schema defines keeps ACP's
/// meaning, and its name is ACP's title.
pub const ErrorCode = struct {
    pub const parse_error: i64 = -32700;
    pub const invalid_request: i64 = -32600;
    pub const method_not_found: i64 = -32601;
    pub const invalid_params: i64 = -32602;
    /// A request that needs a sign-in before it can run.
    pub const authentication_required: i64 = -32000;
    /// A turn stopped at the crash-loop guard (`recovery.crash_loop_notice`).
    pub const crash_loop: i64 = -32001;
    pub const internal_error: i64 = -32603;
    /// ACP's answer to a request that was cancelled before it did its work.
    pub const request_cancelled: i64 = -32800;
};

pub const RequestId = union(enum) {
    integer: i64,
    string: []const u8,
    null,

    /// The id a JSON value names, such as `$/cancel_request`'s `requestId`.
    pub fn fromJson(value: std.json.Value) ?RequestId {
        return switch (value) {
            .integer => |id| .{ .integer = id },
            .string => |id| .{ .string = id },
            .null => .null,
            else => null,
        };
    }

    pub fn eql(self: RequestId, other: RequestId) bool {
        return switch (self) {
            .integer => |value| other == .integer and other.integer == value,
            .string => |value| other == .string and std.mem.eql(u8, value, other.string),
            .null => other == .null,
        };
    }
};

pub const Message = struct {
    id: ?RequestId = null,
    method: []const u8 = "",
    params_raw: ?[]const u8 = null,
    result_raw: ?[]const u8 = null,
    error_raw: ?[]const u8 = null,

    pub fn isResponse(self: Message) bool {
        return self.method.len == 0 and self.id != null and
            (self.result_raw != null or self.error_raw != null);
    }
};

pub const RpcError = struct {
    code: i64,
    message: []const u8,
    /// `code` names the error; `model` and `capability` are written only when set.
    data: ?struct {
        code: []const u8,
        model: ?[]const u8 = null,
        capability: ?[]const u8 = null,
    } = null,
    /// The process that holds a busy session, written as
    /// `data._meta.fx.holderPid` beside any `data` fields.
    holder_pid: ?i64 = null,
};

/// What parseFrame makes of one line: a message to dispatch, or a frame that the
/// nesting limit refused, with what its answer needs.
pub const Frame = union(enum) {
    message: Message,
    too_deep: TooDeep,
};

/// A frame refused for nesting past max_value_depth. A notification gets no
/// answer. Any other frame gets an invalid request answer with this id, or with
/// a null id. A notification's method and a string id are allocated; free them
/// with freeTooDeep.
pub const TooDeep = union(enum) {
    notification: []u8,
    answer: ?RequestId,
};

pub fn freeTooDeep(alloc: Allocator, too_deep: TooDeep) void {
    switch (too_deep) {
        .notification => |method| alloc.free(method),
        .answer => |id| if (id) |value| freeRequestId(alloc, value),
    }
}

pub fn parseMessage(alloc: Allocator, line: []const u8) !Message {
    return switch (try parseFrame(alloc, line)) {
        .message => |msg| msg,
        .too_deep => |too_deep| {
            freeTooDeep(alloc, too_deep);
            return error.NestingTooDeep;
        },
    };
}

/// Parses one line once. A frame that nests too deep is classified from the
/// object it already parsed, so its answer needs no second parse.
pub fn parseFrame(alloc: Allocator, line: []const u8) !Frame {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, line, .{}) catch
        return error.ParseError;
    defer parsed.deinit();

    const root = parsed.value;
    if (root != .object) return error.InvalidRequest;

    const msg = buildMessage(alloc, root) catch |err| switch (err) {
        error.NestingTooDeep => return .{ .too_deep = try classifyTooDeep(alloc, root.object) },
        else => return err,
    };
    return .{ .message = msg };
}

fn buildMessage(alloc: Allocator, root: std.json.Value) !Message {
    var msg = Message{};
    errdefer freeMessage(alloc, &msg);

    if (root.object.get("id")) |id_val| {
        switch (id_val) {
            .integer => |n| msg.id = .{ .integer = n },
            .string => |s| msg.id = .{ .string = try alloc.dupe(u8, s) },
            .null => msg.id = .null,
            else => return error.InvalidRequest,
        }
    }

    if (root.object.get("method")) |method_val| {
        switch (method_val) {
            .string => |s| msg.method = try alloc.dupe(u8, s),
            else => return error.InvalidRequest,
        }
    }

    if (root.object.get("params")) |params_val| {
        msg.params_raw = try stringifyValueAlloc(alloc, params_val);
    }

    if (root.object.get("result")) |result_val| {
        msg.result_raw = try stringifyValueAlloc(alloc, result_val);
    }
    if (root.object.get("error")) |error_val| {
        msg.error_raw = try stringifyValueAlloc(alloc, error_val);
    }
    if (msg.result_raw != null and msg.error_raw != null) return error.InvalidRequest;
    if (msg.method.len > 0 and (msg.result_raw != null or msg.error_raw != null)) return error.InvalidRequest;
    if (msg.method.len == 0 and !msg.isResponse()) return error.InvalidRequest;

    return msg;
}

/// Classifies a frame that buildMessage refused for nesting. It is a
/// notification only when it names a method, has no id, and has neither a
/// result nor an error: a frame that carries a result is never dropped as a
/// notification. Any other frame keeps its id only when it names a method.
fn classifyTooDeep(alloc: Allocator, object: std.json.ObjectMap) !TooDeep {
    const method = object.get("method") orelse return .{ .answer = null };
    if (method != .string or method.string.len == 0) return .{ .answer = null };
    if (object.get("id") == null and object.get("result") == null and object.get("error") == null) {
        return .{ .notification = try alloc.dupe(u8, method.string) };
    }
    const id = object.get("id") orelse return .{ .answer = null };
    const answer_id: ?RequestId = switch (id) {
        .integer => |n| RequestId{ .integer = n },
        .string => |s| RequestId{ .string = try alloc.dupe(u8, s) },
        else => null,
    };
    return .{ .answer = answer_id };
}

/// The most arrays and objects one value may nest. std.json.Stringify aborts
/// past this depth, so every value that came from outside is checked with
/// `exceedsValueDepth` before it is stringified. It is the same number as
/// `stringify_max_depth` in src/core/shared/json_depth.zig, which the codec may
/// not import; src/acp/jsonrpc.zig asserts at compile time that they match.
pub const max_value_depth: usize = 256;

/// Whether `value` nests more than `max_value_depth` arrays or objects. The walk
/// stops at the limit, so a deeper value is never followed past it.
pub fn exceedsValueDepth(value: std.json.Value) bool {
    return nestsBeyond(value, max_value_depth);
}

/// Whether `value` nests more than `levels` further arrays or objects.
fn nestsBeyond(value: std.json.Value, levels: usize) bool {
    switch (value) {
        .array => |array| {
            if (levels == 0) return true;
            for (array.items) |item| {
                if (nestsBeyond(item, levels - 1)) return true;
            }
            return false;
        },
        .object => |object| {
            if (levels == 0) return true;
            for (object.values()) |item| {
                if (nestsBeyond(item, levels - 1)) return true;
            }
            return false;
        },
        else => return false,
    }
}

pub fn stringifyValueAlloc(alloc: Allocator, value: std.json.Value) ![]u8 {
    if (exceedsValueDepth(value)) return error.NestingTooDeep;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try std.json.Stringify.value(value, .{}, &out.writer);
    return try out.toOwnedSlice();
}

pub fn freeRequestId(alloc: Allocator, id: RequestId) void {
    switch (id) {
        .string => |s| alloc.free(s),
        else => {},
    }
}

pub fn freeMessage(alloc: Allocator, msg: *Message) void {
    if (msg.method.len > 0) alloc.free(msg.method);
    if (msg.params_raw) |p| alloc.free(p);
    if (msg.result_raw) |p| alloc.free(p);
    if (msg.error_raw) |p| alloc.free(p);
    if (msg.id) |id| freeRequestId(alloc, id);
    msg.* = .{};
}

/// One frame fx sends: a response, an error, a notification or a request.
pub const OutgoingFrame = union(enum) {
    response: struct {
        id: ?RequestId,
        result_json: []const u8,
    },
    error_response: struct {
        id: ?RequestId,
        err: RpcError,
    },
    notification: struct {
        method: []const u8,
        params_json: []const u8,
    },
    request: struct {
        id: RequestId,
        method: []const u8,
        params_json: []const u8,
    },

    pub fn write(self: OutgoingFrame, w: *std.Io.Writer) !void {
        switch (self) {
            .response => |response| {
                try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
                try writeId(w, response.id);
                try w.writeAll(",\"result\":");
                try writeOneLine(w, response.result_json);
                try w.writeAll("}\n");
            },
            .error_response => |response| {
                try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
                try writeId(w, response.id);
                try w.writeAll(",\"error\":{\"code\":");
                try w.print("{d}", .{response.err.code});
                try w.writeAll(",\"message\":");
                try writeJsonStr(response.err.message, w);
                if (response.err.data != null or response.err.holder_pid != null) {
                    try w.writeAll(",\"data\":{");
                    if (response.err.data) |data| {
                        try w.writeAll("\"code\":");
                        try writeJsonStr(data.code, w);
                        if (data.model) |model| {
                            try w.writeAll(",\"model\":");
                            try writeJsonStr(model, w);
                        }
                        if (data.capability) |capability| {
                            try w.writeAll(",\"capability\":");
                            try writeJsonStr(capability, w);
                        }
                    }
                    if (response.err.holder_pid) |pid| {
                        if (response.err.data != null) try w.writeByte(',');
                        try w.print("\"_meta\":{{\"fx\":{{\"holderPid\":{d}}}}}", .{pid});
                    }
                    try w.writeByte('}');
                }
                try w.writeAll("}}\n");
            },
            .notification => |notification| {
                try w.writeAll("{\"jsonrpc\":\"2.0\",\"method\":");
                try writeJsonStr(notification.method, w);
                try w.writeAll(",\"params\":");
                try writeOneLine(w, notification.params_json);
                try w.writeAll("}\n");
            },
            .request => |request| {
                try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
                try writeId(w, request.id);
                try w.writeAll(",\"method\":");
                try writeJsonStr(request.method, w);
                try w.writeAll(",\"params\":");
                try writeOneLine(w, request.params_json);
                try w.writeAll("}\n");
            },
        }
    }
};

pub fn writeId(w: *std.Io.Writer, id: ?RequestId) !void {
    if (id) |rid| {
        switch (rid) {
            .integer => |n| try w.print("{d}", .{n}),
            .string => |s| try writeJsonStr(s, w),
            .null => try w.writeAll("null"),
        }
    } else {
        try w.writeAll("null");
    }
}

test "the crash-loop error code is an implementation-defined server error, not invalid params" {
    try std.testing.expect(ErrorCode.crash_loop >= -32099 and ErrorCode.crash_loop <= -32000);
    try std.testing.expect(ErrorCode.crash_loop != ErrorCode.invalid_params);
}

test "parseMessage parses request with integer id" {
    const alloc = std.testing.allocator;
    var msg = try parseMessage(alloc, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1}}");
    defer freeMessage(alloc, &msg);

    try std.testing.expectEqualStrings("initialize", msg.method);
    try std.testing.expect(msg.id != null);
    switch (msg.id.?) {
        .integer => |n| try std.testing.expectEqual(@as(i64, 1), n),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(msg.params_raw != null);
}

test "parseMessage parses notification without id" {
    const alloc = std.testing.allocator;
    var msg = try parseMessage(alloc, "{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{\"sessionId\":\"abc\"}}");
    defer freeMessage(alloc, &msg);

    try std.testing.expectEqualStrings("session/cancel", msg.method);
    try std.testing.expect(msg.id == null);
}

test "parseMessage rejects messages without a method or response payload" {
    const alloc = std.testing.allocator;
    const result = parseMessage(alloc, "{\"jsonrpc\":\"2.0\",\"id\":1}");
    try std.testing.expectError(error.InvalidRequest, result);
}

test "parseMessage accepts correlated client responses" {
    const alloc = std.testing.allocator;
    var msg = try parseMessage(alloc, "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow_once\"}}}");
    defer freeMessage(alloc, &msg);
    try std.testing.expect(msg.isResponse());
    try std.testing.expect(msg.result_raw != null);
    try std.testing.expectEqual(@as(i64, 7), msg.id.?.integer);
}

test "parseMessage accepts client error responses" {
    const alloc = std.testing.allocator;
    var msg = try parseMessage(alloc, "{\"jsonrpc\":\"2.0\",\"id\":8,\"error\":{\"code\":-32601,\"message\":\"nope\"}}");
    defer freeMessage(alloc, &msg);
    try std.testing.expect(msg.isResponse());
    try std.testing.expect(msg.result_raw == null);
    try std.testing.expect(msg.error_raw != null);
}

test "parseMessage rejects responses with both result and error" {
    const alloc = std.testing.allocator;
    const result = parseMessage(alloc, "{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{},\"error\":{\"code\":-32603,\"message\":\"nope\"}}");
    try std.testing.expectError(error.InvalidRequest, result);
}

test "parseMessage rejects invalid json" {
    const alloc = std.testing.allocator;
    const result = parseMessage(alloc, "not json");
    try std.testing.expectError(error.ParseError, result);
}

test "parseMessage parses string id" {
    const alloc = std.testing.allocator;
    var msg = try parseMessage(alloc, "{\"jsonrpc\":\"2.0\",\"id\":\"req-1\",\"method\":\"test\"}");
    defer freeMessage(alloc, &msg);

    switch (msg.id.?) {
        .string => |s| try std.testing.expectEqualStrings("req-1", s),
        else => return error.TestUnexpectedResult,
    }
}

test "OutgoingFrame formats protocol lines" {
    const alloc = std.testing.allocator;

    {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try (OutgoingFrame{ .response = .{
            .id = .{ .integer = 42 },
            .result_json = "{\"ok\":true}",
        } }).write(&out.writer);
        try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":42,\"result\":{\"ok\":true}}\n", out.writer.buffered());
    }

    {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try (OutgoingFrame{ .error_response = .{
            .id = .{ .string = "req-1" },
            .err = .{ .code = ErrorCode.invalid_params, .message = "bad \"params\"" },
        } }).write(&out.writer);
        try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":\"req-1\",\"error\":{\"code\":-32602,\"message\":\"bad \\\"params\\\"\"}}\n", out.writer.buffered());
    }

    {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try (OutgoingFrame{ .error_response = .{
            .id = .{ .integer = 7 },
            .err = .{
                .code = ErrorCode.invalid_params,
                .message = "Unsupported fast mode",
                .data = .{
                    .code = "LIBFX_MODEL_UNSUPPORTED_FAST",
                    .model = "provider/quoted\"model",
                    .capability = "fast",
                },
            },
        } }).write(&out.writer);
        try std.testing.expectEqualStrings(
            "{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{\"code\":-32602,\"message\":\"Unsupported fast mode\",\"data\":{\"code\":\"LIBFX_MODEL_UNSUPPORTED_FAST\",\"model\":\"provider/quoted\\\"model\",\"capability\":\"fast\"}}}\n",
            out.writer.buffered(),
        );
    }

    {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try (OutgoingFrame{ .error_response = .{
            .id = .{ .integer = 8 },
            .err = .{
                .code = ErrorCode.crash_loop,
                .message = "This turn crashed fx three times, so fx stopped it. Send a message to go on.",
                .data = .{ .code = "crash_loop" },
            },
        } }).write(&out.writer);
        try std.testing.expectEqualStrings(
            "{\"jsonrpc\":\"2.0\",\"id\":8,\"error\":{\"code\":-32001,\"message\":\"This turn crashed fx three times, so fx stopped it. Send a message to go on.\",\"data\":{\"code\":\"crash_loop\"}}}\n",
            out.writer.buffered(),
        );
    }

    {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try (OutgoingFrame{ .error_response = .{
            .id = .{ .integer = 9 },
            .err = .{ .code = ErrorCode.internal_error, .message = "Session is busy", .holder_pid = 4242 },
        } }).write(&out.writer);
        try std.testing.expectEqualStrings(
            "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32603,\"message\":\"Session is busy\",\"data\":{\"_meta\":{\"fx\":{\"holderPid\":4242}}}}}\n",
            out.writer.buffered(),
        );
    }

    {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try (OutgoingFrame{ .error_response = .{
            .id = .{ .integer = 10 },
            .err = .{ .code = ErrorCode.internal_error, .message = "Session is busy", .data = .{ .code = "busy" }, .holder_pid = 7 },
        } }).write(&out.writer);
        try std.testing.expectEqualStrings(
            "{\"jsonrpc\":\"2.0\",\"id\":10,\"error\":{\"code\":-32603,\"message\":\"Session is busy\",\"data\":{\"code\":\"busy\",\"_meta\":{\"fx\":{\"holderPid\":7}}}}}\n",
            out.writer.buffered(),
        );
    }

    {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try (OutgoingFrame{ .notification = .{
            .method = "session/update",
            .params_json = "{\"ok\":true}",
        } }).write(&out.writer);
        try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"ok\":true}}\n", out.writer.buffered());
    }

    {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try (OutgoingFrame{ .request = .{
            .id = .{ .integer = 3 },
            .method = "session/request_permission",
            .params_json = "{\"ok\":true}",
        } }).write(&out.writer);
        try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/request_permission\",\"params\":{\"ok\":true}}\n", out.writer.buffered());
    }
}

test "writeJsonStr escapes special characters" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeJsonStr("hello \"world\"\nnewline\\backslash", &out.writer);
    try std.testing.expectEqualStrings("\"hello \\\"world\\\"\\nnewline\\\\backslash\"", out.writer.buffered());
}

test "writeJsonStr handles empty string" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeJsonStr("", &out.writer);
    try std.testing.expectEqualStrings("\"\"", out.writer.buffered());
}

test "writeJsonStr handles tab and carriage return" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeJsonStr("a\tb\rc", &out.writer);
    try std.testing.expectEqualStrings("\"a\\tb\\rc\"", out.writer.buffered());
}

test "parseMessage extracts params as raw json" {
    const alloc = std.testing.allocator;
    var msg = try parseMessage(alloc, "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"init\",\"params\":{\"version\":1,\"caps\":{}}}");
    defer freeMessage(alloc, &msg);
    try std.testing.expect(msg.params_raw != null);
    try std.testing.expect(std.mem.find(u8, msg.params_raw.?, "version") != null);
}

fn nestedArraysText(alloc: Allocator, levels: usize) ![]u8 {
    const text = try alloc.alloc(u8, 2 * levels);
    @memset(text[0..levels], '[');
    @memset(text[levels..], ']');
    return text;
}

fn nestedObjectsText(alloc: Allocator, levels: usize) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(alloc);
    for (0..levels) |_| try text.appendSlice(alloc, "{\"a\":");
    try text.append(alloc, '1');
    for (0..levels) |_| try text.append(alloc, '}');
    return text.toOwnedSlice(alloc);
}

test "parseMessage keeps params nested 256 levels deep, as arrays and as objects" {
    const alloc = std.testing.allocator;
    const arrays = try nestedArraysText(alloc, 256);
    defer alloc.free(arrays);
    const frame = try alloc.print("{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{s}}}", .{arrays});
    defer alloc.free(frame);
    var msg = try parseMessage(alloc, frame);
    defer freeMessage(alloc, &msg);
    try std.testing.expectEqualStrings(arrays, msg.params_raw.?);

    const objects = try nestedObjectsText(alloc, 256);
    defer alloc.free(objects);
    const object_frame = try alloc.print("{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{s}}}", .{objects});
    defer alloc.free(object_frame);
    var object_msg = try parseMessage(alloc, object_frame);
    defer freeMessage(alloc, &object_msg);
    try std.testing.expectEqualStrings(objects, object_msg.params_raw.?);
}

test "parseMessage refuses params nested 257 levels deep, as arrays and as objects" {
    const alloc = std.testing.allocator;
    const arrays = try nestedArraysText(alloc, 257);
    defer alloc.free(arrays);
    const frame = try alloc.print("{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{s}}}", .{arrays});
    defer alloc.free(frame);
    try std.testing.expectError(error.NestingTooDeep, parseMessage(alloc, frame));

    const objects = try nestedObjectsText(alloc, 257);
    defer alloc.free(objects);
    const object_frame = try alloc.print("{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{s}}}", .{objects});
    defer alloc.free(object_frame);
    try std.testing.expectError(error.NestingTooDeep, parseMessage(alloc, object_frame));
}

test "parseMessage refuses a result nested 257 levels deep" {
    const alloc = std.testing.allocator;
    const arrays = try nestedArraysText(alloc, 257);
    defer alloc.free(arrays);
    const frame = try alloc.print("{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{s}}}", .{arrays});
    defer alloc.free(frame);
    try std.testing.expectError(error.NestingTooDeep, parseMessage(alloc, frame));
}

test "parseMessage counts an error object as one level, so its data nests 255 levels deep at most" {
    const alloc = std.testing.allocator;
    const at_limit = try nestedArraysText(alloc, 255);
    defer alloc.free(at_limit);
    const kept = try alloc.print("{{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{{\"code\":-1,\"message\":\"x\",\"data\":{s}}}}}", .{at_limit});
    defer alloc.free(kept);
    var msg = try parseMessage(alloc, kept);
    defer freeMessage(alloc, &msg);
    try std.testing.expect(msg.error_raw != null);

    const above = try nestedArraysText(alloc, 256);
    defer alloc.free(above);
    const refused = try alloc.print("{{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{{\"code\":-1,\"message\":\"x\",\"data\":{s}}}}}", .{above});
    defer alloc.free(refused);
    try std.testing.expectError(error.NestingTooDeep, parseMessage(alloc, refused));
}

fn parseTooDeepFrame(alloc: Allocator, line: []const u8) !TooDeep {
    return switch (try parseFrame(alloc, line)) {
        .too_deep => |too_deep| too_deep,
        .message => |message| {
            var copy = message;
            freeMessage(alloc, &copy);
            return error.TestExpectedTooDeep;
        },
    };
}

/// Test helper, shared with the fuzz target in src/acp/jsonrpc.zig.
pub fn expectAnswerId(too_deep: TooDeep, expected: ?RequestId) !void {
    const actual = switch (too_deep) {
        .answer => |id| id,
        .notification => return error.TestUnexpectedResult,
    };
    const want = expected orelse return std.testing.expect(actual == null);
    const got = actual orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(got));
    switch (want) {
        .integer => |n| try std.testing.expectEqual(n, got.integer),
        .string => |s| try std.testing.expectEqualStrings(s, got.string),
        .null => {},
    }
}

test "parseFrame reads a too-deep notification as a notification and no other frame" {
    const alloc = std.testing.allocator;
    const params = try nestedArraysText(alloc, 300);
    defer alloc.free(params);
    const notification = try alloc.print("{{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{s}}}", .{params});
    defer alloc.free(notification);
    const too_deep = try parseTooDeepFrame(alloc, notification);
    defer freeTooDeep(alloc, too_deep);
    switch (too_deep) {
        .notification => |method| try std.testing.expectEqualStrings("session/cancel", method),
        .answer => return error.TestUnexpectedResult,
    }

    const request = try alloc.print("{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/cancel\",\"params\":{s}}}", .{params});
    defer alloc.free(request);
    const answer = try parseTooDeepFrame(alloc, request);
    defer freeTooDeep(alloc, answer);
    try expectAnswerId(answer, RequestId{ .integer = 3 });

    const null_id = try alloc.print("{{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"x\",\"params\":{s}}}", .{params});
    defer alloc.free(null_id);
    const null_answer = try parseTooDeepFrame(alloc, null_id);
    defer freeTooDeep(alloc, null_answer);
    try expectAnswerId(null_answer, null);
    try std.testing.expectError(error.ParseError, parseFrame(alloc, "not json"));
}

test "parseFrame answers a too-deep request with its string or integer id" {
    const alloc = std.testing.allocator;
    const params = try nestedArraysText(alloc, 300);
    defer alloc.free(params);
    const string_id = try alloc.print("{{\"jsonrpc\":\"2.0\",\"id\":\"req-7\",\"method\":\"initialize\",\"params\":{s}}}", .{params});
    defer alloc.free(string_id);
    const answer = try parseTooDeepFrame(alloc, string_id);
    defer freeTooDeep(alloc, answer);
    try expectAnswerId(answer, RequestId{ .string = "req-7" });
}

test "parseFrame gives a too-deep frame with no method a null answer id" {
    const alloc = std.testing.allocator;
    const result = try nestedArraysText(alloc, 300);
    defer alloc.free(result);
    const response = try alloc.print("{{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{s}}}", .{result});
    defer alloc.free(response);
    const answer = try parseTooDeepFrame(alloc, response);
    defer freeTooDeep(alloc, answer);
    try expectAnswerId(answer, null);
}

test "parseFrame refuses a too-deep mixed frame with a method as an answer, never a notification" {
    const alloc = std.testing.allocator;
    const result = try nestedArraysText(alloc, 300);
    defer alloc.free(result);
    const no_id = try alloc.print("{{\"jsonrpc\":\"2.0\",\"method\":\"foo\",\"result\":{s}}}", .{result});
    defer alloc.free(no_id);
    const no_id_answer = try parseTooDeepFrame(alloc, no_id);
    defer freeTooDeep(alloc, no_id_answer);
    try expectAnswerId(no_id_answer, null);

    const with_id = try alloc.print("{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"foo\",\"result\":{s}}}", .{result});
    defer alloc.free(with_id);
    const with_id_answer = try parseTooDeepFrame(alloc, with_id);
    defer freeTooDeep(alloc, with_id_answer);
    try expectAnswerId(with_id_answer, RequestId{ .integer = 4 });

    const error_member = try alloc.print("{{\"jsonrpc\":\"2.0\",\"method\":\"foo\",\"error\":{s}}}", .{result});
    defer alloc.free(error_member);
    const error_answer = try parseTooDeepFrame(alloc, error_member);
    defer freeTooDeep(alloc, error_answer);
    try expectAnswerId(error_answer, null);
}

test "parseFrame returns a frame that fits as a message" {
    const alloc = std.testing.allocator;
    const frame = try parseFrame(alloc, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\"}");
    switch (frame) {
        .message => |message| {
            var copy = message;
            defer freeMessage(alloc, &copy);
            try std.testing.expectEqualStrings("initialize", copy.method);
        },
        .too_deep => return error.TestUnexpectedResult,
    }
}

test "parseMessage handles null id" {
    const alloc = std.testing.allocator;
    var msg = try parseMessage(alloc, "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"test\"}");
    defer freeMessage(alloc, &msg);
    try std.testing.expect(msg.id != null);
    switch (msg.id.?) {
        .null => {},
        else => return error.TestUnexpectedResult,
    }
}

test "writeId handles all id types" {
    const alloc = std.testing.allocator;

    {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try writeId(&out.writer, .{ .integer = 99 });
        try std.testing.expectEqualStrings("99", out.writer.buffered());
    }
    {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try writeId(&out.writer, .null);
        try std.testing.expectEqualStrings("null", out.writer.buffered());
    }
    {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try writeId(&out.writer, null);
        try std.testing.expectEqualStrings("null", out.writer.buffered());
    }
}
