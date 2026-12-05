//! JSON-RPC 2.0 as ACP uses it: one JSON object per line, its error codes,
//! and the parsing and writing of each frame. It imports only std, so clients
//! in other repositories can build it without fx (`scripts/check-protocol-boundary.sh`).
const std = @import("std");

const Allocator = std.mem.Allocator;

/// Writes `s` as a JSON string. Every string a frame carries goes through
/// here, so a frame is always valid UTF-8, as JSON requires: each byte that is
/// not part of a valid UTF-8 sequence, such as a 0xFF in a file name, becomes
/// the text `\xNN`, as the terminal shows it. A valid UTF-8 string keeps its
/// bytes. `text_utils.writeByteEscape` keeps the same `\xNN` rule, since this
/// file imports only std; the test "a frame string shows each byte that is not
/// UTF-8 as the terminal does" in `src/acp/transport.zig` pins the two together.
pub fn writeJsonStr(s: []const u8, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeByte('"');
    var index: usize = 0;
    while (index < s.len) {
        const c = s[index];
        if (c >= 0x80) {
            const len = utf8SequenceLen(s[index..]);
            if (len == 0) {
                try w.print("\\\\x{x:0>2}", .{c});
                index += 1;
            } else {
                try w.writeAll(s[index .. index + len]);
                index += len;
            }
            continue;
        }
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
        index += 1;
    }
    try w.writeByte('"');
}

/// The length of the valid UTF-8 sequence that starts `bytes`, or 0 when its
/// first byte starts none: a lone continuation byte, a sequence cut short, an
/// overlong form, a surrogate half, or a code point above U+10FFFF.
fn utf8SequenceLen(bytes: []const u8) usize {
    const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return 0;
    if (len > bytes.len or !std.unicode.utf8ValidateSlice(bytes[0..len])) return 0;
    return len;
}

/// A string that `std.json.Stringify` writes with `writeJsonStr`, for a frame
/// built with Stringify. Stringify alone writes a string that is not UTF-8 as
/// an array of numbers, or copies its bytes into the frame.
pub const FrameString = struct {
    bytes: []const u8,

    pub fn jsonStringify(self: FrameString, jw: *std.json.Stringify) std.json.Stringify.Error!void {
        try jw.beginWriteRaw();
        try writeJsonStr(self.bytes, jw.writer);
        jw.endWriteRaw();
    }
};

/// A `std.json.Value` that `std.json.Stringify` writes with every string and
/// field name through `writeJsonStr`.
pub const FrameValue = struct {
    value: std.json.Value,

    pub fn jsonStringify(self: FrameValue, jw: *std.json.Stringify) std.json.Stringify.Error!void {
        switch (self.value) {
            .string => |text| try jw.write(FrameString{ .bytes = text }),
            .array => |array| {
                try jw.beginArray();
                for (array.items) |item| try jw.write(FrameValue{ .value = item });
                try jw.endArray();
            },
            .object => |object| {
                try jw.beginObject();
                var fields = object.iterator();
                while (fields.next()) |entry| {
                    try jw.beginObjectFieldRaw();
                    try writeJsonStr(entry.key_ptr.*, jw.writer);
                    jw.endObjectFieldRaw();
                    try jw.write(FrameValue{ .value = entry.value_ptr.* });
                }
                try jw.endObject();
            },
            else => try jw.write(self.value),
        }
    }
};

/// Writes `value` as JSON for a frame, every string through `writeJsonStr`.
pub fn writeJsonValue(value: std.json.Value, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try std.json.Stringify.value(FrameValue{ .value = value }, .{}, w);
}

/// The length of the longest start of `text` whose JSON, as `writeJsonStr` writes it, takes at
/// most `budget` bytes inside the quotes, so a sender can cut a text where its JSON reaches a
/// budget. The cut falls between whole UTF-8 sequences or bytes that are not UTF-8, and each
/// piece is measured by `writeJsonStr` itself, so the count follows its rules.
pub fn jsonStrPrefixWithin(text: []const u8, budget: usize) usize {
    var used: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        const len = if (text[index] < 0x80) 1 else @max(utf8SequenceLen(text[index..]), 1);
        var counter: std.Io.Writer.Discarding = .init(&.{});
        writeJsonStr(text[index..][0..len], &counter.writer) catch unreachable;
        used += @intCast(counter.fullCount() - 2);
        if (used > budget) return index;
        index += len;
    }
    return text.len;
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

/// The error codes fx sends. ACP v1 gives codes from -32000 to -32099 its own meanings, such as
/// -32000 for "Authentication required", so fx uses one of them only with ACP's meaning.
pub const ErrorCode = struct {
    pub const parse_error: i64 = -32700;
    pub const invalid_request: i64 = -32600;
    pub const method_not_found: i64 = -32601;
    pub const invalid_params: i64 = -32602;
    pub const internal_error: i64 = -32603;
    /// ACP's "Resource not found", such as a request that names a session that doesn't exist or
    /// isn't open on the connection.
    pub const resource_not_found: i64 = -32002;
    /// ACP's "Request cancelled", for a request that the client's own cancel
    /// ended before it ran, such as a steer still waiting when the client
    /// stops the turn.
    pub const request_cancelled: i64 = -32800;
};

pub const RequestId = union(enum) {
    integer: i64,
    string: []const u8,
    null,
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
    data: ?Data = null,

    /// The `data` object of an error. Each kind writes its own fields.
    pub const Data = union(enum) {
        /// The selected model doesn't support a capability the request asked for.
        model_capability: struct {
            code: []const u8,
            model: []const u8,
            capability: []const u8,
        },
        /// `{"sessionId": ...}`: the session a request named, for ACP's unknown-session answer.
        session: struct { session_id: []const u8 },
    };
};

/// ACP's answer to a session-scoped request that names a session that doesn't exist or isn't open
/// on the connection: `-32002` with `data.sessionId` set to the id the request named
/// (`tests/tla/acp/AcpSessionTarget.tla` UnknownSessionAnswer). The error borrows `session_id`, so
/// the caller writes it before that memory is freed.
pub fn sessionNotFound(message: []const u8, session_id: []const u8) RpcError {
    return .{
        .code = ErrorCode.resource_not_found,
        .message = message,
        .data = .{ .session = .{ .session_id = session_id } },
    };
}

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
/// past 256 levels in safe builds, so every value that came from outside is
/// checked with `exceedsValueDepth` before it is stringified.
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

fn stringifyValueAlloc(alloc: Allocator, value: std.json.Value) ![]u8 {
    if (exceedsValueDepth(value)) return error.NestingTooDeep;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeJsonValue(value, &out.writer);
    return try out.toOwnedSlice();
}

/// Copies `id`, duplicating a string id into `alloc`.
pub fn dupeRequestId(alloc: Allocator, id: RequestId) Allocator.Error!RequestId {
    return switch (id) {
        .integer => |value| .{ .integer = value },
        .string => |value| .{ .string = try alloc.dupe(u8, value) },
        .null => .null,
    };
}

/// Frees an id that `dupeRequestId` copied.
pub fn freeRequestId(alloc: Allocator, id: RequestId) void {
    switch (id) {
        .string => |value| alloc.free(value),
        .integer, .null => {},
    }
}

pub fn requestIdsEqual(lhs: RequestId, rhs: RequestId) bool {
    return switch (lhs) {
        .integer => |value| switch (rhs) {
            .integer => |other| value == other,
            else => false,
        },
        .string => |value| switch (rhs) {
            .string => |other| std.mem.eql(u8, value, other),
            else => false,
        },
        .null => rhs == .null,
    };
}

pub fn freeMessage(alloc: Allocator, msg: *Message) void {
    if (msg.method.len > 0) alloc.free(msg.method);
    if (msg.params_raw) |p| alloc.free(p);
    if (msg.result_raw) |p| alloc.free(p);
    if (msg.error_raw) |p| alloc.free(p);
    if (msg.id) |id| freeRequestId(alloc, id);
    msg.* = .{};
}

/// One frame fx sends, written as one line that ends in a newline.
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
                if (response.err.data) |data| switch (data) {
                    .model_capability => |model| {
                        try w.writeAll(",\"data\":{\"code\":");
                        try writeJsonStr(model.code, w);
                        try w.writeAll(",\"model\":");
                        try writeJsonStr(model.model, w);
                        try w.writeAll(",\"capability\":");
                        try writeJsonStr(model.capability, w);
                        try w.writeByte('}');
                    },
                    .session => |session| {
                        try w.writeAll(",\"data\":{\"sessionId\":");
                        try writeJsonStr(session.session_id, w);
                        try w.writeByte('}');
                    },
                };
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
                .data = .{ .model_capability = .{
                    .code = "MODEL_UNSUPPORTED_FAST",
                    .model = "provider/quoted\"model",
                    .capability = "fast",
                } },
            },
        } }).write(&out.writer);
        try std.testing.expectEqualStrings(
            "{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{\"code\":-32602,\"message\":\"Unsupported fast mode\",\"data\":{\"code\":\"MODEL_UNSUPPORTED_FAST\",\"model\":\"provider/quoted\\\"model\",\"capability\":\"fast\"}}}\n",
            out.writer.buffered(),
        );
    }

    {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try (OutgoingFrame{ .error_response = .{
            .id = .{ .integer = 8 },
            .err = sessionNotFound("Session not found", "sess\"quoted"),
        } }).write(&out.writer);
        try std.testing.expectEqualStrings(
            "{\"jsonrpc\":\"2.0\",\"id\":8,\"error\":{\"code\":-32002,\"message\":\"Session not found\",\"data\":{\"sessionId\":\"sess\\\"quoted\"}}}\n",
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

test "writeJsonStr writes each byte that is not part of valid UTF-8 as the text \\xNN" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { bytes: []const u8, text: []const u8 }{
        .{ .bytes = "d\xffr", .text = "d\\xffr" },
        // A multi-byte sequence cut by the end of the string, and cut by another character.
        .{ .bytes = "cut \xe2\x82", .text = "cut \\xe2\\x82" },
        .{ .bytes = "\xe2\x82A", .text = "\\xe2\\x82A" },
        .{ .bytes = "lone \x80 byte", .text = "lone \\x80 byte" },
        // An overlong form, a surrogate half, and a code point above U+10FFFF.
        .{ .bytes = "\xc0\xaf", .text = "\\xc0\\xaf" },
        .{ .bytes = "\xed\xa0\x80", .text = "\\xed\\xa0\\x80" },
        .{ .bytes = "\xf4\x90\x80\x80", .text = "\\xf4\\x90\\x80\\x80" },
        .{ .bytes = "caf\xc3\xa9 \xe2\x82\xac \xf0\x9f\x98\x80", .text = "caf\xc3\xa9 \xe2\x82\xac \xf0\x9f\x98\x80" },
    };
    for (cases) |case| {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try writeJsonStr(case.bytes, &out.writer);
        try std.testing.expect(std.unicode.utf8ValidateSlice(out.written()));
        const parsed = try std.json.parseFromSlice([]const u8, alloc, out.written(), .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(case.text, parsed.value);
    }
}

test "a frame built with std.json.Stringify writes its strings and field names through writeJsonStr" {
    const alloc = std.testing.allocator;
    var object: std.json.ObjectMap = .empty;
    defer object.deinit(alloc);
    var items: std.json.Array = .init(alloc);
    defer items.deinit();
    try items.append(.{ .string = "cut \xe2\x82" });
    try items.append(.{ .integer = 7 });
    try object.put(alloc, "name\xff", .{ .array = items });
    try object.put(alloc, "ok", .{ .string = "caf\xc3\xa9" });
    const frame = try std.json.Stringify.valueAlloc(alloc, .{
        .path = FrameString{ .bytes = "d\xffr" },
        .value = FrameValue{ .value = .{ .object = object } },
    }, .{});
    defer alloc.free(frame);
    try std.testing.expect(std.unicode.utf8ValidateSlice(frame));
    try std.testing.expectEqualStrings(
        "{\"path\":\"d\\\\xffr\",\"value\":{\"name\\\\xff\":[\"cut \\\\xe2\\\\x82\",7],\"ok\":\"caf\xc3\xa9\"}}",
        frame,
    );

    // A value that is valid UTF-8 gives the same bytes as std.json.Stringify alone.
    var valid: std.json.ObjectMap = .empty;
    defer valid.deinit(alloc);
    try valid.put(alloc, "k\"\n", .{ .string = "\xf0\x9f\x98\x80\t" });
    try valid.put(alloc, "n", .{ .float = 1.5 });
    try valid.put(alloc, "b", .{ .bool = true });
    try valid.put(alloc, "z", .null);
    var ours: std.Io.Writer.Allocating = .init(alloc);
    defer ours.deinit();
    try writeJsonValue(.{ .object = valid }, &ours.writer);
    const theirs = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .object = valid }, .{});
    defer alloc.free(theirs);
    try std.testing.expectEqualStrings(theirs, ours.written());
}

/// The text a frame string carries for `bytes`: each valid UTF-8 sequence as
/// it is, and each other byte as `\xNN`.
fn expectedFrameText(alloc: Allocator, bytes: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var index: usize = 0;
    next: while (index < bytes.len) {
        // A valid sequence has no valid shorter prefix, so the first valid
        // length is the sequence.
        for (1..5) |len| {
            if (index + len > bytes.len) break;
            const piece = bytes[index .. index + len];
            if ((len == 1) == (piece[0] < 0x80) and std.unicode.utf8ValidateSlice(piece)) {
                try out.writer.writeAll(piece);
                index += len;
                continue :next;
            }
        }
        try out.writer.print("\\x{x:0>2}", .{bytes[index]});
        index += 1;
    }
    return out.toOwnedSlice();
}

/// How `writeJsonStr` wrote every string before it checked UTF-8: valid
/// UTF-8 must still give exactly these bytes.
fn writeJsonStrBytesAsIs(s: []const u8, w: *std.Io.Writer) !void {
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
            else => if (c < 0x20) try w.print("\\u{x:0>4}", .{c}) else try w.writeByte(c),
        }
    }
    try w.writeByte('"');
}

test "writeJsonStr gives valid UTF-8 JSON for any bytes, and the same bytes as before for valid UTF-8" {
    const alloc = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(std.testing.random_seed);
    const random = prng.random();
    const valid_pieces = [_][]const u8{ "a", " ", "\"", "\\", "\n", "\x00", "\x08", "\x1f", "\x7f", "\xc3\xa9", "\xe2\x82\xac", "\xef\xbf\xbd", "\xf0\x9f\x98\x80", "\xf4\x8f\xbf\xbf" };
    const invalid_pieces = [_][]const u8{ "\xff", "\x80", "\xbf", "\xc3", "\xe2\x82", "\xf0\x9f\x98", "\xc0\xaf", "\xed\xa0\x80", "\xf4\x90\x80\x80", "\xf8\x88\x80\x80\x80" };
    var input: std.Io.Writer.Allocating = .init(alloc);
    defer input.deinit();
    for (0..6000) |round| {
        input.clearRetainingCapacity();
        const count = random.uintAtMost(usize, 24);
        for (0..count) |_| {
            switch (round % 3) {
                // Any bytes at all.
                0 => try input.writer.writeByte(random.int(u8)),
                // Valid characters only.
                1 => try input.writer.writeAll(valid_pieces[random.uintLessThan(usize, valid_pieces.len)]),
                // Valid characters mixed with broken ones.
                else => try input.writer.writeAll(if (random.boolean())
                    valid_pieces[random.uintLessThan(usize, valid_pieces.len)]
                else
                    invalid_pieces[random.uintLessThan(usize, invalid_pieces.len)]),
            }
        }
        const bytes = input.written();

        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try writeJsonStr(bytes, &out.writer);
        try std.testing.expect(std.unicode.utf8ValidateSlice(out.written()));
        const parsed = try std.json.parseFromSlice([]const u8, alloc, out.written(), .{});
        defer parsed.deinit();
        const expected = try expectedFrameText(alloc, bytes);
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, parsed.value);

        if (std.unicode.utf8ValidateSlice(bytes)) {
            var before: std.Io.Writer.Allocating = .init(alloc);
            defer before.deinit();
            try writeJsonStrBytesAsIs(bytes, &before.writer);
            try std.testing.expectEqualStrings(before.written(), out.written());
        }
    }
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

fn expectAnswerId(too_deep: TooDeep, expected: ?RequestId) !void {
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
