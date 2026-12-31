//! The JSON-RPC 2.0 codec for ACP: frames to bytes and back, one JSON value per line.
const std = @import("std");

const Allocator = std.mem.Allocator;

pub fn writeJsonStr(s: []const u8, w: *std.Io.Writer) !void {
    try std.json.Stringify.encodeJsonString(s, .{}, w);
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
const Frame = union(enum) {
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

/// Parses one line after verifying its nesting depth stays within
/// `max_value_depth` beneath the root object. A deeper line is classified from
/// its top-level fields without building a JSON DOM.
pub fn parseFrame(alloc: Allocator, line: []const u8) !Frame {
    if (scanDepth(line, 0, max_value_depth + 1, false) == null) return .{ .too_deep = try classifyTooDeep(alloc, line) };
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, line, .{}) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.ParseError;
    defer parsed.deinit();

    const root = parsed.value;
    if (root != .object) return error.InvalidRequest;

    return .{ .message = try buildMessage(alloc, root) };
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

fn parseJson(alloc: Allocator, slice: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, alloc, slice, .{}) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else error.ParseError;
}

fn stringEnd(s: []const u8, start: usize) usize {
    var i = start;
    while (std.mem.findScalarPos(u8, s, i, '"')) |q| : (i = q + 1) if ((q - start - std.mem.trimEnd(u8, s[start..q], "\\").len) % 2 == 0) return q;
    return s.len;
}

/// Scans brackets outside strings in O(1) memory. Returns `null` past `max`
/// (or on an unclosed container when `stop` is true), else the index right
/// after the matching closer when `stop` is true, or `s.len`.
fn scanDepth(s: []const u8, start: usize, max: usize, stop: bool) ?usize {
    var d: usize = 0;
    var i = start;
    while (i < s.len) : (i += 1) switch (s[i]) {
        '"' => i = stringEnd(s, i + 1),
        '{', '[' => d = if (d == max) return null else d + 1,
        '}', ']' => d = if (d == 0) 0 else if (d == 1 and stop) return i + 1 else d - 1,
        else => {},
    };
    return if (stop and d != 0) null else s.len;
}

fn skipWs(s: []const u8, i: usize) usize {
    return std.mem.findNonePos(u8, s, i, " \t\r\n") orelse s.len;
}

fn skipValue(s: []const u8, i: usize) !usize {
    if (i >= s.len) return error.ParseError;
    const end = switch (s[i]) {
        '"' => stringEnd(s, i + 1) +| 1,
        '{', '[' => scanDepth(s, i, std.math.maxInt(usize), true) orelse return error.ParseError,
        else => std.mem.findAnyPos(u8, s, i, " \t\r\n,}{[]:\"") orelse s.len,
    };
    return if (end == i or end > s.len) error.ParseError else end;
}

/// Classifies a line that `scanDepth` refused without building a DOM. It is a
/// notification only when it names a method, has no id, and has neither a
/// result nor an error. Any other object keeps its id only when it names a
/// method. Last duplicate key wins; escaped keys up to 6 `\uXXXX` escapes (36
/// bytes) are decoded on a stack buffer.
noinline fn classifyTooDeep(alloc: Allocator, line: []const u8) !TooDeep {
    var i = skipWs(line, 0);
    if (i < line.len and line[i] == '[') return if (skipWs(line, try skipValue(line, i)) == line.len) error.InvalidRequest else error.ParseError;
    if (i >= line.len or line[i] != '{') return error.ParseError;
    var method_raw: ?[]const u8 = null;
    var id_raw: ?[]const u8 = null;
    var has_resp = false;
    var scratch: [512]u8 = undefined;
    while (true) {
        const ks = skipWs(line, i + 1);
        if (ks >= line.len or line[ks] != '"') return error.ParseError;
        const ke = try skipValue(line, ks);
        i = skipWs(line, ke);
        if (i >= line.len or line[i] != ':') return error.ParseError;
        const vs = skipWs(line, i + 1);
        const ve = try skipValue(line, vs);
        var kf: std.heap.FixedBufferAllocator = .init(&scratch);
        const key = if (ke - ks <= 38 and std.mem.findScalar(u8, line[ks + 1 .. ke - 1], '\\') != null) (try parseJson(kf.allocator(), line[ks..ke])).string else line[ks + 1 .. ke - 1];
        if (std.mem.eql(u8, key, "method")) method_raw = line[vs..ve] else if (std.mem.eql(u8, key, "id")) id_raw = line[vs..ve] else if (std.mem.eql(u8, key, "result") or std.mem.eql(u8, key, "error")) has_resp = true;
        i = skipWs(line, ve);
        if (i < line.len and line[i] == '}') break;
        if (i >= line.len or line[i] != ',') return error.ParseError;
    }
    if (skipWs(line, i + 1) != line.len) return error.ParseError;
    if (method_raw == null or method_raw.?[0] != '"') return .{ .answer = null };
    var fb: std.heap.BufferFirstAllocator = .init(&scratch, alloc);
    var arena: std.heap.ArenaAllocator = .init(fb.allocator());
    defer arena.deinit();
    const method = (try parseJson(arena.allocator(), method_raw.?)).string;
    if (method.len == 0) return .{ .answer = null };
    if (id_raw == null and !has_resp) return .{ .notification = try alloc.dupe(u8, method) };
    if (id_raw == null or id_raw.?[0] == '[' or id_raw.?[0] == '{') return .{ .answer = null };
    const answer_id: ?RequestId = switch (try parseJson(arena.allocator(), id_raw.?)) {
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

test "parseFrame keeps allocations O(1) on deeply nested frames and propagates OutOfMemory" {
    const alloc = std.testing.allocator;
    const deep = try nestedArraysText(alloc, 50_000);
    defer alloc.free(deep);

    const int_frame = try alloc.print("{{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"session/prompt\",\"params\":{s}}}", .{deep});
    defer alloc.free(int_frame);
    const int_res = try parseTooDeepFrame(std.testing.failing_allocator, int_frame);
    try expectAnswerId(int_res, RequestId{ .integer = 7 });

    try std.testing.expectError(error.OutOfMemory, parseFrame(std.testing.failing_allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"x\"}"));

    const str_frame = try alloc.print("{{\"jsonrpc\":\"2.0\",\"id\":\"req-7\",\"method\":\"session/prompt\",\"params\":{s}}}", .{deep});
    defer alloc.free(str_frame);
    try std.testing.expectError(error.OutOfMemory, parseFrame(std.testing.failing_allocator, str_frame));

    const CountingAllocator = struct {
        child: Allocator,
        bytes: usize = 0,
        fn allocator(self: *@This()) Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = a, .resize = r, .remap = m, .free = f } };
        }
        fn a(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.bytes += len;
            return self.child.rawAlloc(len, alignment, ra);
        }
        fn r(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (new_len > buf.len) self.bytes += new_len - buf.len;
            return self.child.rawResize(buf, alignment, new_len, ra);
        }
        fn m(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (new_len > buf.len) self.bytes += new_len - buf.len;
            return self.child.rawRemap(buf, alignment, new_len, ra);
        }
        fn f(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ra: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.child.rawFree(buf, alignment, ra);
        }
    };
    var counting = CountingAllocator{ .child = alloc };
    const str_res = try parseTooDeepFrame(counting.allocator(), str_frame);
    defer freeTooDeep(alloc, str_res);
    try expectAnswerId(str_res, RequestId{ .string = "req-7" });
    try std.testing.expectEqual(@as(usize, "req-7".len), counting.bytes);

    // Long method and id spill past the 512-byte stack buffer without leaking.
    const long_method = try alloc.alloc(u8, 700);
    defer alloc.free(long_method);
    @memset(long_method, 'm');
    const long_id = try alloc.alloc(u8, 700);
    defer alloc.free(long_id);
    @memset(long_id, 'i');
    const shallow_deep = try nestedArraysText(alloc, 300);
    defer alloc.free(shallow_deep);
    const long_frame = try alloc.print("{{\"method\":\"{s}\",\"id\":\"{s}\",\"params\":{s}}}", .{ long_method, long_id, shallow_deep });
    defer alloc.free(long_frame);
    const long_res = try parseTooDeepFrame(alloc, long_frame);
    defer freeTooDeep(alloc, long_res);
    try expectAnswerId(long_res, RequestId{ .string = long_id });
}

test "parseFrame checks exact total depth boundary 257 vs 258" {
    const alloc = std.testing.allocator;
    const at_limit = try nestedArraysText(alloc, max_value_depth);
    defer alloc.free(at_limit);
    const over_limit = try nestedArraysText(alloc, max_value_depth + 1);
    defer alloc.free(over_limit);
    const root_258 = try nestedArraysText(alloc, max_value_depth + 2);
    defer alloc.free(root_258);

    const ok_frame = try alloc.print("{{\"method\":\"x\",\"params\":{s}}}", .{at_limit});
    defer alloc.free(ok_frame);
    switch (try parseFrame(alloc, ok_frame)) {
        .message => |m| {
            var copy = m;
            freeMessage(alloc, &copy);
        },
        .too_deep => return error.TestUnexpectedResult,
    }

    const bad_frame = try alloc.print("{{\"method\":\"x\",\"params\":{s}}}", .{over_limit});
    defer alloc.free(bad_frame);
    const too_deep = try parseTooDeepFrame(alloc, bad_frame);
    defer freeTooDeep(alloc, too_deep);
    try std.testing.expectEqualStrings("x", too_deep.notification);

    const bad_extra = try alloc.print("{{\"method\":\"x\",\"id\":2,\"extra\":{s}}}", .{over_limit});
    defer alloc.free(bad_extra);
    const extra_res = try parseTooDeepFrame(alloc, bad_extra);
    defer freeTooDeep(alloc, extra_res);
    try expectAnswerId(extra_res, RequestId{ .integer = 2 });

    try std.testing.expectError(error.InvalidRequest, parseFrame(alloc, over_limit));
    try std.testing.expectError(error.InvalidRequest, parseFrame(alloc, root_258));
    try std.testing.expectError(error.ParseError, parseFrame(alloc, root_258[0 .. max_value_depth + 2]));

    const trailing_arr = try alloc.print("{s} 1", .{root_258});
    defer alloc.free(trailing_arr);
    try std.testing.expectError(error.ParseError, parseFrame(alloc, trailing_arr));
}

test "parseFrame ignores brackets and escaped quotes inside strings" {
    const alloc = std.testing.allocator;
    const brackets = try nestedArraysText(alloc, 400);
    defer alloc.free(brackets);
    const ok = try alloc.print("{{\"method\":\"a\\\\\",\"params\":[\"x\\\"{s}\\\\\",\"\\\\\"]}}", .{brackets});
    defer alloc.free(ok);
    switch (try parseFrame(alloc, ok)) {
        .message => |m| {
            var copy = m;
            defer freeMessage(alloc, &copy);
            try std.testing.expectEqualStrings("a\\", copy.method);
        },
        .too_deep => return error.TestUnexpectedResult,
    }

    const deep = try nestedArraysText(alloc, 300);
    defer alloc.free(deep);
    const with_str = try alloc.print("{{\"pad\":\"}}}},\\\"id\\\":99\",\"params\":{s},\"id\":11,\"method\":\"ok\"}}", .{deep});
    defer alloc.free(with_str);
    const res = try parseTooDeepFrame(alloc, with_str);
    defer freeTooDeep(alloc, res);
    try expectAnswerId(res, RequestId{ .integer = 11 });

    const unterm = try alloc.print("{{\"method\":\"x\",\"params\":{s},\"tail\":\"abc", .{deep});
    defer alloc.free(unterm);
    try std.testing.expectError(error.ParseError, parseFrame(alloc, unterm));
}

test "parseFrame classifies too-deep fields before and after deep value, duplicates, escapes, and syntax errors" {
    const alloc = std.testing.allocator;
    const deep = try nestedArraysText(alloc, 300);
    defer alloc.free(deep);

    const after_req = try alloc.print("{{\"params\":{s},\"id\":\"after-1\",\"method\":\"m\"}}", .{deep});
    defer alloc.free(after_req);
    const r1 = try parseTooDeepFrame(alloc, after_req);
    defer freeTooDeep(alloc, r1);
    try expectAnswerId(r1, RequestId{ .string = "after-1" });

    const after_notif = try alloc.print("{{\"params\":{s},\"method\":\"m/notify\"}}", .{deep});
    defer alloc.free(after_notif);
    const r2 = try parseTooDeepFrame(alloc, after_notif);
    defer freeTooDeep(alloc, r2);
    try std.testing.expectEqualStrings("m/notify", r2.notification);

    const dup_wins = try alloc.print("{{\"id\":1,\"method\":\"a\",\"params\":{s},\"id\":2,\"method\":\"b\"}}", .{deep});
    defer alloc.free(dup_wins);
    const r3 = try parseTooDeepFrame(alloc, dup_wins);
    defer freeTooDeep(alloc, r3);
    try expectAnswerId(r3, RequestId{ .integer = 2 });

    const dup_empty_method = try alloc.print("{{\"id\":1,\"method\":\"a\",\"params\":{s},\"method\":\"\"}}", .{deep});
    defer alloc.free(dup_empty_method);
    try expectAnswerId(try parseTooDeepFrame(alloc, dup_empty_method), null);

    const dup_deep_id = try alloc.print("{{\"id\":1,\"method\":\"a\",\"params\":{s},\"id\":{s}}}", .{ deep, deep });
    defer alloc.free(dup_deep_id);
    try expectAnswerId(try parseTooDeepFrame(std.testing.failing_allocator, dup_deep_id), null);

    const escaped = try alloc.print("{{\"\\u006d\\u0065\\u0074\\u0068\\u006f\\u0064\":\"ok\",\"\\u0069d\":8,\"params\":{s}}}", .{deep});
    defer alloc.free(escaped);
    try expectAnswerId(try parseTooDeepFrame(alloc, escaped), RequestId{ .integer = 8 });

    const escaped_resp = try alloc.print("{{\"method\":\"ok\",\"\\u0072esult\":{s}}}", .{deep});
    defer alloc.free(escaped_resp);
    try expectAnswerId(try parseTooDeepFrame(alloc, escaped_resp), null);

    const long_escaped_key = try alloc.print("{{\"\\u006d\\u0065\\u0074\\u0068\\u006f\\u0064\\u0061\":\"ok\",\"params\":{s}}}", .{deep});
    defer alloc.free(long_escaped_key);
    try expectAnswerId(try parseTooDeepFrame(alloc, long_escaped_key), null);

    const empty_id = try alloc.print("{{\"method\":\"ok\",\"id\":\"\",\"params\":{s}}}", .{deep});
    defer alloc.free(empty_id);
    const r_empty = try parseTooDeepFrame(alloc, empty_id);
    defer freeTooDeep(alloc, r_empty);
    try expectAnswerId(r_empty, RequestId{ .string = "" });

    for ([_][]const u8{ "9223372036854775808", "1.5", "true", "null", "[1]" }) |non_id| {
        const line = try alloc.print("{{\"method\":\"ok\",\"id\":{s},\"params\":{s}}}", .{ non_id, deep });
        defer alloc.free(line);
        try expectAnswerId(try parseTooDeepFrame(alloc, line), null);
    }

    const bad_cases = [_][]const u8{
        "{{\"method\":\"ok\",\"id\":123abc,\"params\":{s}}}",
        "{{\"method\":\"ok\",\"params\":{s},}}",
        "{{\"method\":\"ok\",\"params\":{s} \"id\":1}}",
        "{{\"method\":\"ok\",\"params\":{s}}} extra",
        "{{}}{s}",
        "123 {s}",
        "\x0c{{\"method\":\"ok\",\"params\":{s}}}",
        "{{\"\\q\":1,\"params\":{s}}}",
        "{{\"method\":\"ok\",\"params\":{s}",
    };
    inline for (bad_cases) |fmt| {
        const line = try alloc.print(fmt, .{deep});
        defer alloc.free(line);
        try std.testing.expectError(error.ParseError, parseFrame(alloc, line));
    }
}

test "parseFrame fixed-seed fuzz keeps too-deep classification consistent and leak-free" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x1a2b_3c4d_5e6f_7788);
    const rand = prng.random();
    const deep = try nestedArraysText(alloc, 260);
    defer alloc.free(deep);

    const methods = [_][]const u8{ "", "a", "session/cancel", "m\\\"[]{}", "a\nb" };
    const ids = [_]?RequestId{ null, .{ .integer = 0 }, .{ .integer = -42 }, .{ .string = "" }, .{ .string = "id-1" }, .{ .string = "a\"b\\c" }, .null };
    for (0..300) |_| {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;
        try w.writeByte('{');
        const fields = rand.intRangeAtMost(usize, 1, 6);
        const deep_pos = rand.uintLessThan(usize, fields);
        var exp_method: ?[]const u8 = null;
        var exp_id: ?RequestId = null;
        var has_id = false;
        var has_resp = false;
        for (0..fields) |idx| {
            if (idx > 0) try w.writeByte(',');
            if (idx == deep_pos) {
                const k = rand.uintLessThan(u8, 3);
                try w.writeAll(switch (k) {
                    0 => "\"params\":",
                    1 => if (rand.boolean()) "\"result\":" else "\"\\u0072esult\":",
                    else => "\"error\":",
                });
                if (k != 0) has_resp = true;
                try w.writeAll(deep);
                continue;
            }
            switch (rand.uintLessThan(u8, 4)) {
                0 => {
                    const m = methods[rand.uintLessThan(usize, methods.len)];
                    try w.writeAll(if (rand.boolean()) "\"method\":" else "\"m\\u0065thod\":");
                    try writeJsonStr(m, w);
                    exp_method = m;
                },
                1 => {
                    const picked = ids[rand.uintLessThan(usize, ids.len)];
                    try w.writeAll(if (rand.boolean()) "\"id\":" else "\"\\u0069d\":");
                    if (picked) |id| {
                        try writeId(w, id);
                        exp_id = if (id == .null) null else id;
                    } else {
                        try w.writeAll("[1,2]");
                        exp_id = null;
                    }
                    has_id = true;
                },
                2 => {
                    try w.writeAll("\"pad\":");
                    try writeJsonStr("}],\"id\":999,\\\"method\\\":", w);
                },
                else => {
                    try w.writeAll("\"extra\":{\"nested\":[1,true,null]}");
                },
            }
        }
        try w.writeByte('}');
        const res = try parseTooDeepFrame(alloc, out.written());
        defer freeTooDeep(alloc, res);
        const method_ok = exp_method != null and exp_method.?.len > 0;
        if (method_ok and !has_id and !has_resp) {
            try std.testing.expectEqualStrings(exp_method.?, res.notification);
        } else {
            try expectAnswerId(res, if (method_ok) exp_id else null);
        }
    }

    const alphabet = "[]{}\"\\:, \t\r\nabc012";
    var buf: [400]u8 = undefined;
    for (0..400) |_| {
        const len = rand.intRangeAtMost(usize, 0, buf.len);
        for (buf[0..len]) |*b| b.* = alphabet[rand.uintLessThan(usize, alphabet.len)];
        if (parseFrame(alloc, buf[0..len])) |frame| switch (frame) {
            .message => |m| {
                var copy = m;
                freeMessage(alloc, &copy);
            },
            .too_deep => |td| freeTooDeep(alloc, td),
        } else |_| {}
    }
}
