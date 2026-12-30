//! The `fx mcp call` wire format between the client a shell command runs
//! and the session's bridge (`bridge.zig`), over one Unix socket
//! connection per call.
//!
//! The client sends one request line, a call, a lookup, or a question about
//! its own session:
//!
//!   {"v":1,"token":"<64 hex digits>","op":"call","tool":"mcp_linear_list_issues","arguments":{...}}
//!   {"v":1,"token":"<64 hex digits>","op":"list","server":"linear"}
//!   {"v":1,"token":"<64 hex digits>","op":"search","query":"open issues"}
//!   {"v":1,"token":"<64 hex digits>","op":"help","tool":"mcp_linear_list_issues"}
//!   {"v":1,"token":"<64 hex digits>","op":"hello"}
//!   {"v":1,"token":"<64 hex digits>","op":"info"}
//!   {"v":1,"token":"<64 hex digits>","op":"status","text":"linking 3/7"}
//!
//! and the bridge answers with one header line and the bytes it announces:
//!
//!   {"v":1,"status":"ok","bytes":1234}\n<1234 bytes>
//!
//! `status` is `ok` (the bytes are the tool's data), `tool_error` (the
//! tool's error), `failed` or `denied` (what went wrong), or `refused`, with
//! `reason` naming the refusal. The format is pure, with no I/O, so it is
//! tested on bytes. One function here does I/O: `openLiveFile`, the open of
//! the bridge's live file that the socket sweep and the client share.
const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const capability_mod = @import("capability.zig");
const mcp_call = @import("core.zig");
const json_depth = @import("../shared/json_depth.zig");
const server_json_depth = @import("../mcp/server_json_depth.zig");
const text_utils = @import("../shared/text_utils.zig");
const child_env = @import("../child_env/child_env.zig");
const io_mod = @import("../shared/io.zig");

const Allocator = std.mem.Allocator;

/// Where a client reaches the bridge as the command it runs in: the socket's
/// path and that command's token, as text, valid until the command ends.
pub const Access = struct {
    socket_path: []const u8,
    token_text: []const u8,
    /// The variable the token came from, so a message names it.
    token_name: []const u8,
};

/// The access of the command a client runs in, from fx's environment: the
/// first pair of the names fx gives under `tell` (`child_env.givenBridgeNames`)
/// whose socket is set, so `FX_SOCKET` and `FX_TOKEN` win over the older
/// names while the experiment is on, and are not read while it is off, when
/// they are a person's own. The two pairs are never mixed. `child_env` owns
/// the names, and removes them from every program the bridge did not
/// register. Null when no pair is set.
pub fn commandAccess(tell: child_env.Tell) ?Access {
    // One read of each name, in the order of `child_env.bridge_variable_names`.
    const values = [child_env.bridge_variable_names.len]?[]const u8{
        io_mod.getenv(child_env.socket_name),
        io_mod.getenv(child_env.token_name),
        io_mod.getenv(child_env.mcp_call_socket_name),
        io_mod.getenv(child_env.mcp_call_token_name),
    };
    return firstAccess(&values, tell);
}

/// The first pair of `values`, each socket before its token, among the pairs
/// `tell` gives, whose socket is set and names something.
fn firstAccess(values: *const [child_env.bridge_variable_names.len]?[]const u8, tell: child_env.Tell) ?Access {
    var pair = child_env.bridge_names.len - child_env.givenBridgeNames(tell).len;
    while (pair < child_env.bridge_names.len) : (pair += 1) {
        const socket_path = values[2 * pair] orelse continue;
        // An empty value names nothing.
        if (socket_path.len == 0) continue;
        return .{
            .socket_path = socket_path,
            .token_text = values[2 * pair + 1] orelse "",
            .token_name = child_env.bridge_names[pair].token,
        };
    }
    return null;
}

/// The file beside the socket that the bridge holds an exclusive lock on while
/// it runs. The system lets the lock go when fx ends, even when it is killed,
/// so a client that is refused can tell a dead fx from a full listen queue.
pub const live_file = "live";

/// The path of the live file beside the socket at `socket_path`, written in
/// `buffer`, or null when the socket path has no directory or does not fit.
pub fn livePath(buffer: []u8, socket_path: []const u8) ?[]const u8 {
    const dir = std.Io.Dir.path.dirname(socket_path) orelse return null;
    var writer: std.Io.Writer = .fixed(buffer);
    fmt_rt.print(&writer, "{s}/{s}", .{ dir, live_file }) catch return null;
    return writer.buffered();
}

/// Opens the live file `sub_path` in `dir` in one step, without following a
/// link and without waiting, and keeps it only when it is a regular file with
/// no other name. A FIFO that no process writes would make a plain open wait
/// forever (`tests/tla/tool_bridge/SocketSweep.tla` NeverStuck), and a link or
/// a second name would lead its reader to the lock of a file outside the
/// folder (`HostileUntouched`). The kind and the links are read from the open
/// file itself, so no swap of the name between a check and the open gets past
/// them. A bridge's own live file has one name, from its create until its
/// stop removes it.
pub fn openLiveFile(io: std.Io, dir: std.Io.Dir, sub_path: []const u8) !std.Io.File {
    var flags: std.posix.O = .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOFOLLOW = true, .CLOEXEC = true };
    if (@hasField(std.posix.O, "NOCTTY")) flags.NOCTTY = true;
    const fd = try io_mod.openat(dir.handle, sub_path, flags, 0);
    const live: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    errdefer live.close(io);
    const stat = try live.stat(io);
    if (stat.kind != .file) return error.NotRegularFile;
    if (stat.nlink != 1) return error.OtherNames;
    return live;
}

/// The longest request line the bridge reads.
pub const max_request_bytes: usize = 1024 * 1024;
/// The longest reply header line the client reads.
pub const max_header_bytes: usize = 4 * 1024;
/// The deepest arguments object a call may carry: the same limit fx puts on any JSON from an MCP server,
/// so every writer on the way to the server can write it.
pub const max_arguments_depth: usize = server_json_depth.max_server_json_depth;
/// The deepest request line: the outer request object plus its arguments. The check runs before the parse
/// because std.json.Stringify aborts past 256 levels, and the arguments are written back out with it.
const max_request_depth: usize = max_arguments_depth + 1;

pub const token_hex_len = 2 * @sizeOf(mcp_call.Token);

pub fn tokenHex(token: mcp_call.Token) [token_hex_len]u8 {
    return std.fmt.bytesToHex(token, .lower);
}

/// The token a hex string names, or null when it names none.
pub fn parseToken(hex: []const u8) ?mcp_call.Token {
    if (hex.len != token_hex_len) return null;
    var token: mcp_call.Token = undefined;
    _ = std.fmt.hexToBytes(&token, hex) catch return null;
    return token;
}

/// What a request asks for.
pub const Operation = union(enum) {
    /// Run `tool` with the arguments object, as JSON text.
    call: struct { tool: []const u8, arguments_json: []const u8 },
    list: []const u8,
    search: []const u8,
    help: []const u8,
    /// The protocol, this fx's version, and the operations and limits of
    /// the token (`mcp_call.ContextOp.hello`).
    hello,
    /// `hello`'s answer and the session and agent the token's command acts
    /// for (`mcp_call.ContextOp.info`).
    info,
    /// Sets the status line of the token's command to the text, which the
    /// bridge cleans; empty clears it (`mcp_call.ContextOp.status`).
    status: []const u8,

    /// The lookup this operation is, or null for a call or a context op.
    pub fn lookup(self: Operation) ?capability_mod.Lookup {
        return switch (self) {
            .call, .hello, .info, .status => null,
            .list => |server| .{ .list = server },
            .search => |query| .{ .search = query },
            .help => |tool| .{ .help = tool },
        };
    }

    /// The context request this operation is, or null: it asks about the
    /// token's own session, and the bridge answers it at once
    /// (`tests/tla/mcp_call/spec/McpCall.tla` ContextNeverWaits).
    pub fn context(self: Operation) ?mcp_call.ContextOp {
        return switch (self) {
            .hello => .hello,
            .info => .info,
            .status => .status,
            .call, .list, .search, .help => null,
        };
    }

    /// What the request names, for logs and messages.
    pub fn subject(self: Operation) []const u8 {
        return switch (self) {
            .call => |value| value.tool,
            .list, .search, .help => |text| text,
            .hello, .info, .status => "",
        };
    }
};

pub const Request = struct {
    version: u32,
    /// Null when the client sent no well-formed token.
    token: ?mcp_call.Token,
    operation: Operation,
};

pub const RequestError = error{ MalformedRequest, OutOfMemory };

/// Parses one request line. The result borrows from `arena`.
pub fn parseRequestForBuild(arena: Allocator, line: []const u8, comptime session_commands: bool) RequestError!Request {
    if (json_depth.exceedsDepth(line, max_request_depth)) return error.MalformedRequest;
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.MalformedRequest,
    };
    if (value != .object) return error.MalformedRequest;
    const object = value.object;
    const version = object.get("v") orelse return error.MalformedRequest;
    if (version != .integer or version.integer < 0 or version.integer > std.math.maxInt(u32)) return error.MalformedRequest;
    const token = object.get("token") orelse return error.MalformedRequest;
    if (token != .string) return error.MalformedRequest;
    const op = object.get("op") orelse return error.MalformedRequest;
    if (op != .string) return error.MalformedRequest;
    const kind = std.meta.stringToEnum(std.meta.Tag(Operation), op.string) orelse return error.MalformedRequest;
    const operation: Operation = switch (kind) {
        .call => blk: {
            const arguments = object.get("arguments") orelse return error.MalformedRequest;
            if (arguments != .object) return error.MalformedRequest;
            var out: std.Io.Writer.Allocating = .init(arena);
            text_utils.writeJsonCompact(arguments, &out.writer) catch return error.OutOfMemory;
            break :blk .{ .call = .{ .tool = try nonEmptyString(object, "tool"), .arguments_json = out.written() } };
        },
        .list => .{ .list = try nonEmptyString(object, "server") },
        .search => .{ .search = try nonEmptyString(object, "query") },
        .help => .{ .help = try nonEmptyString(object, "tool") },
        .hello => if (session_commands) .hello else return error.MalformedRequest,
        .info => if (session_commands) .info else return error.MalformedRequest,
        .status => if (session_commands) .{ .status = try stringField(object, "text") } else return error.MalformedRequest,
    };
    return .{
        .version = @intCast(version.integer),
        .token = parseToken(token.string),
        .operation = operation,
    };
}

fn stringField(object: std.json.ObjectMap, key: []const u8) RequestError![]const u8 {
    const value = object.get(key) orelse return error.MalformedRequest;
    if (value != .string) return error.MalformedRequest;
    return value.string;
}

fn nonEmptyString(object: std.json.ObjectMap, key: []const u8) RequestError![]const u8 {
    const value = object.get(key) orelse return error.MalformedRequest;
    if (value != .string or value.string.len == 0) return error.MalformedRequest;
    return value.string;
}

/// Writes one request line. A call's `arguments_json` must be a valid JSON object.
pub fn writeRequest(writer: *std.Io.Writer, token: mcp_call.Token, operation: Operation) std.Io.Writer.Error!void {
    const hex = tokenHex(token);
    try fmt_rt.print(writer, "{{\"v\":{d},\"token\":\"{s}\",\"op\":\"{s}\"", .{ mcp_call.protocol_version, &hex, @tagName(operation) });
    switch (operation) {
        .call => |value| {
            try writer.writeAll(",\"tool\":");
            try text_utils.writeJsonCompact(value.tool, writer);
            try writer.writeAll(",\"arguments\":");
            try writeOneLine(writer, value.arguments_json);
        },
        .list => |server| try writeField(writer, "server", server),
        .search => |query| try writeField(writer, "query", query),
        .help => |tool| try writeField(writer, "tool", tool),
        .status => |text| try writeField(writer, "text", text),
        .hello, .info => {},
    }
    try writer.writeAll("}\n");
}

/// Writes valid JSON text on one line. Frames end at LF, and valid JSON holds
/// raw CR or LF only as whitespace between tokens, so each becomes a space,
/// keeping byte length, string escapes, and numeric literals intact.
fn writeOneLine(writer: *std.Io.Writer, json: []const u8) std.Io.Writer.Error!void {
    var rest = json;
    while (std.mem.findAny(u8, rest, "\r\n")) |index| {
        try writer.writeAll(rest[0..index]);
        try writer.writeByte(' ');
        rest = rest[index + 1 ..];
    }
    try writer.writeAll(rest);
}

fn writeField(writer: *std.Io.Writer, comptime key: []const u8, text: []const u8) std.Io.Writer.Error!void {
    try writer.writeAll(",\"" ++ key ++ "\":");
    try text_utils.writeJsonCompact(text, writer);
}

pub const Status = enum { ok, tool_error, failed, denied, refused };

/// Why the bridge refused a request: the core's refusals, and the two the
/// shell decides before the core sees a request. fx v0.0.18's client knows
/// only these reasons and reads any other as a lost connection, so a request
/// whose wait for a turn ran out goes out as `unauthorized` with its own words.
pub const Reason = enum {
    closed,
    unauthorized,
    unsupported_version,
    busy,
    /// The request line was not a request.
    malformed,
    /// The request line was longer than `max_request_bytes`.
    too_large,

    pub fn fromRefusal(refusal: mcp_call.Refusal) Reason {
        return switch (refusal) {
            .closed => .closed,
            .unauthorized => .unauthorized,
            .unsupported_version => .unsupported_version,
            .busy => .busy,
        };
    }
};

pub const Header = struct {
    status: Status,
    reason: ?Reason = null,
    /// With `failed`: the tool ran, and its answer was larger than fx takes
    /// from one call, so none of it came. A client from before this key
    /// ignores it and reads a failure with the same words.
    too_large: bool = false,
    bytes: u64,
};

pub fn writeHeader(writer: *std.Io.Writer, header: Header) std.Io.Writer.Error!void {
    try fmt_rt.print(writer, "{{\"v\":{d},\"status\":\"{s}\"", .{ mcp_call.protocol_version, @tagName(header.status) });
    if (header.reason) |reason| try fmt_rt.print(writer, ",\"reason\":\"{s}\"", .{@tagName(reason)});
    if (header.too_large) try writer.writeAll(",\"too_large\":true");
    try fmt_rt.print(writer, ",\"bytes\":{d}}}\n", .{header.bytes});
}

pub const HeaderError = error{ MalformedReply, UnsupportedReply, OutOfMemory };

/// Parses a reply header line, without its newline.
pub fn parseHeader(arena: Allocator, line: []const u8) HeaderError!Header {
    if (json_depth.exceeds(line)) return error.MalformedReply;
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.MalformedReply,
    };
    if (value != .object) return error.MalformedReply;
    const version = value.object.get("v") orelse return error.MalformedReply;
    if (version != .integer) return error.MalformedReply;
    if (version.integer != mcp_call.protocol_version) return error.UnsupportedReply;
    const status = value.object.get("status") orelse return error.MalformedReply;
    if (status != .string) return error.MalformedReply;
    const bytes = value.object.get("bytes") orelse return error.MalformedReply;
    if (bytes != .integer or bytes.integer < 0) return error.MalformedReply;
    const reason: ?Reason = if (value.object.get("reason")) |raw| blk: {
        if (raw != .string) return error.MalformedReply;
        break :blk std.meta.stringToEnum(Reason, raw.string) orelse return error.MalformedReply;
    } else null;
    const too_large = if (value.object.get("too_large")) |raw| blk: {
        if (raw != .bool) return error.MalformedReply;
        break :blk raw.bool;
    } else false;
    return .{
        .status = std.meta.stringToEnum(Status, status.string) orelse return error.MalformedReply,
        .reason = reason,
        .too_large = too_large,
        .bytes = @intCast(bytes.integer),
    };
}

test "a result too large is a failure that says so, which a client that knows no such key reads as a failure" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    try writeHeader(&out.writer, .{ .status = .failed, .too_large = true, .bytes = 42 });
    const line = out.written();
    try std.testing.expectEqualStrings("{\"v\":1,\"status\":\"failed\",\"too_large\":true,\"bytes\":42}\n", line);
    const parsed = try parseHeader(arena, line[0 .. line.len - 1]);
    try std.testing.expectEqual(Status.failed, parsed.status);
    try std.testing.expect(parsed.too_large);
    try std.testing.expectEqual(@as(u64, 42), parsed.bytes);
    // Every other reply leaves the key out, so its line is as before.
    out.clearRetainingCapacity();
    try writeHeader(&out.writer, .{ .status = .failed, .bytes = 3 });
    try std.testing.expectEqualStrings("{\"v\":1,\"status\":\"failed\",\"bytes\":3}\n", out.written());
    try std.testing.expect(!(try parseHeader(arena, "{\"v\":1,\"status\":\"failed\",\"bytes\":3}")).too_large);
    try std.testing.expectError(error.MalformedReply, parseHeader(arena, "{\"v\":1,\"status\":\"failed\",\"too_large\":\"yes\",\"bytes\":3}"));
}

test "a client reads FX_SOCKET and FX_TOKEN before the older names while told where it runs, never mixes two pairs, and skips an empty socket" {
    // `commandAccess` reads the names in this order.
    const order = [_][]const u8{ child_env.socket_name, child_env.token_name, child_env.mcp_call_socket_name, child_env.mcp_call_token_name };
    for (order, child_env.bridge_variable_names) |name, bridge_name| try std.testing.expectEqualStrings(bridge_name, name);
    const told: child_env.Tell = .{ .identity = true };

    try std.testing.expect(firstAccess(&.{ null, null, null, null }, told) == null);
    const old = firstAccess(&.{ null, null, "/tmp/fx-mcp-old/s", "old-token" }, told).?;
    try std.testing.expectEqualStrings("/tmp/fx-mcp-old/s", old.socket_path);
    try std.testing.expectEqualStrings("old-token", old.token_text);
    try std.testing.expectEqualStrings("FX_MCP_CALL_TOKEN", old.token_name);
    const new = firstAccess(&.{ "/tmp/fx-mcp-new/s", "new-token", "/tmp/fx-mcp-old/s", "old-token" }, told).?;
    try std.testing.expectEqualStrings("/tmp/fx-mcp-new/s", new.socket_path);
    try std.testing.expectEqualStrings("new-token", new.token_text);
    try std.testing.expectEqualStrings("FX_TOKEN", new.token_name);
    // A new socket without its token is not given the older token.
    const new_socket_only = firstAccess(&.{ "/tmp/fx-mcp-new/s", null, "/tmp/fx-mcp-old/s", "old-token" }, told).?;
    try std.testing.expectEqualStrings("/tmp/fx-mcp-new/s", new_socket_only.socket_path);
    try std.testing.expectEqualStrings("", new_socket_only.token_text);
    const after_empty = firstAccess(&.{ "", "new-token", "/tmp/fx-mcp-old/s", "old-token" }, told).?;
    try std.testing.expectEqualStrings("/tmp/fx-mcp-old/s", after_empty.socket_path);
    try std.testing.expectEqualStrings("old-token", after_empty.token_text);
}

test "a client not told where it runs reads only the older names, and passes over a person's own FX_SOCKET and FX_TOKEN" {
    const untold: child_env.Tell = .{ .identity = false };
    const old = firstAccess(&.{ "/tmp/own-tool/s", "own-token", "/tmp/fx-mcp-old/s", "old-token" }, untold).?;
    try std.testing.expectEqualStrings("/tmp/fx-mcp-old/s", old.socket_path);
    try std.testing.expectEqualStrings("old-token", old.token_text);
    try std.testing.expect(firstAccess(&.{ "/tmp/own-tool/s", "own-token", null, null }, untold) == null);
}

test "a request line round-trips, and a bad token parses as no token" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const token: mcp_call.Token = @splat(0xab);
    var out: std.Io.Writer.Allocating = .init(arena);
    try writeRequest(&out.writer, token, .{ .call = .{ .tool = "mcp_linear_list_issues", .arguments_json = "{\"team\":\"ENG\"}" } });
    const line = out.written();
    try std.testing.expect(std.mem.endsWith(u8, line, "}\n"));
    const parsed = try parseRequestForBuild(arena, line[0 .. line.len - 1], true);
    try std.testing.expectEqual(@as(u32, 1), parsed.version);
    try std.testing.expectEqualSlices(u8, &token, &parsed.token.?);
    try std.testing.expectEqualStrings("mcp_linear_list_issues", parsed.operation.call.tool);
    try std.testing.expectEqualStrings("{\"team\":\"ENG\"}", parsed.operation.call.arguments_json);

    const forged = try parseRequestForBuild(arena, "{\"v\":1,\"token\":\"nothex\",\"op\":\"call\",\"tool\":\"t\",\"arguments\":{}}", true);
    try std.testing.expect(forged.token == null);
}

test "writeRequest frames CR/LF arguments on one line while preserving length, escapes, and numeric literals" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const token: mcp_call.Token = @splat(0xab);
    const prefix = "{\"v\":1,\"token\":\"" ++ text_utils.repeat("ab", 32) ++ "\",\"op\":\"call\",\"tool\":\"t\",\"arguments\":";
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "{\"team\":\"ENG\",\"n\":1.00}", .expected = "{\"team\":\"ENG\",\"n\":1.00}" },
        .{ .input = "{\"team\": \"ENG\", \"n\": 1}", .expected = "{\"team\": \"ENG\", \"n\": 1}" },
        .{ .input = "{\"team\":\"ENG\"}\n", .expected = "{\"team\":\"ENG\"} " },
        .{ .input = "{\"team\":\"ENG\"}\r\n", .expected = "{\"team\":\"ENG\"}  " },
        .{ .input = "\r{\"team\":\"ENG\"}\r", .expected = " {\"team\":\"ENG\"} " },
        .{
            .input = "{\r\n  \"nl\":\"a\\nb\",\n  \"lit\":\"a\\\\nb\",\n  \"q\":\"\\\"x\\\"\\\\\",\n  \"s\":\"  a\\tb  \",\n  \"u\":\"\\u0041\\/café\",\n  \"nested\":{\"n\":[1.00,0.10,-0,1e+5,9007199254740993,123456789012345678901234567890,1e309]}\r\n}\n",
            .expected = "{    \"nl\":\"a\\nb\",   \"lit\":\"a\\\\nb\",   \"q\":\"\\\"x\\\"\\\\\",   \"s\":\"  a\\tb  \",   \"u\":\"\\u0041\\/café\",   \"nested\":{\"n\":[1.00,0.10,-0,1e+5,9007199254740993,123456789012345678901234567890,1e309]}  } ",
        },
    };
    var fixed_buf: [1024]u8 = undefined;
    for (cases) |case| {
        var writer: std.Io.Writer = .fixed(&fixed_buf);
        try writeRequest(&writer, token, .{ .call = .{ .tool = "t", .arguments_json = case.input } });
        const line = writer.buffered();
        try std.testing.expect(std.mem.startsWith(u8, line, prefix));
        try std.testing.expect(std.mem.endsWith(u8, line, "}\n"));
        const raw_args = line[prefix.len .. line.len - 2];
        try std.testing.expectEqual(case.input.len, raw_args.len);
        try std.testing.expectEqualStrings(case.expected, raw_args);
        const body = line[0 .. line.len - 1];
        try std.testing.expect(std.mem.findAny(u8, body, "\r\n") == null);
        try std.testing.expect((try parseRequestForBuild(arena, body, true)).operation == .call);
    }
}

test "seeded fuzz writeRequest frames arbitrary whitespace around valid JSON objects" {
    var prng = std.Random.DefaultPrng.init(0x7759_f022);
    const rng = prng.random();
    const token: mcp_call.Token = @splat(0x5a);
    const ws_alphabet = " \t\r\n";
    const key_alphabet = "abcXYZ019_-";
    const val_alphabet = "ab \"\\\n\r\t\x00{}[]09";

    for (0..500) |_| {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var compact: std.ArrayList(u8) = .empty;
        var spaced: std.ArrayList(u8) = .empty;
        const appendWs = struct {
            fn push(r: std.Random, a: Allocator, out: *std.ArrayList(u8)) !void {
                const n = r.intRangeAtMost(usize, 0, 5);
                for (0..n) |_| try out.append(a, ws_alphabet[r.uintLessThan(usize, ws_alphabet.len)]);
            }
        }.push;
        try appendWs(rng, arena, &spaced);
        try compact.append(arena, '{');
        try spaced.append(arena, '{');
        const fields = rng.intRangeAtMost(usize, 0, 6);
        for (0..fields) |f| {
            if (f > 0) {
                try appendWs(rng, arena, &spaced);
                try compact.append(arena, ',');
                try spaced.append(arena, ',');
            }
            try appendWs(rng, arena, &spaced);
            var key_buf: [12]u8 = undefined;
            const klen = rng.intRangeAtMost(usize, 1, 8);
            for (0..klen) |i| key_buf[i] = key_alphabet[rng.uintLessThan(usize, key_alphabet.len)];
            var key_with_idx: [20]u8 = undefined;
            const key = std.fmt.bufPrint(&key_with_idx, "{s}{d}", .{ key_buf[0..klen], f }) catch unreachable;
            try compact.appendSlice(arena, "\"");
            try compact.appendSlice(arena, key);
            try compact.appendSlice(arena, "\":");
            try spaced.appendSlice(arena, "\"");
            try spaced.appendSlice(arena, key);
            try spaced.appendSlice(arena, "\"");
            try appendWs(rng, arena, &spaced);
            try spaced.append(arena, ':');
            try appendWs(rng, arena, &spaced);

            var raw_val: [16]u8 = undefined;
            const vlen = rng.intRangeAtMost(usize, 0, 12);
            for (0..vlen) |i| raw_val[i] = val_alphabet[rng.uintLessThan(usize, val_alphabet.len)];
            var enc: std.Io.Writer.Allocating = .init(arena);
            try text_utils.writeJsonString(&enc.writer, raw_val[0..vlen]);
            try compact.appendSlice(arena, enc.written());
            try spaced.appendSlice(arena, enc.written());
        }
        try appendWs(rng, arena, &spaced);
        try compact.append(arena, '}');
        try spaced.append(arena, '}');
        try appendWs(rng, arena, &spaced);
        // Ensure at least one newline/CR on half the cases.
        if (rng.boolean()) try spaced.append(arena, if (rng.boolean()) '\n' else '\r');

        var out: std.Io.Writer.Allocating = .init(arena);
        try writeRequest(&out.writer, token, .{ .call = .{ .tool = "t", .arguments_json = spaced.items } });
        const line = out.written();
        try std.testing.expect(std.mem.endsWith(u8, line, "}\n"));
        const body = line[0 .. line.len - 1];
        try std.testing.expect(std.mem.findAny(u8, body, "\r\n") == null);
        const parsed = try parseRequestForBuild(arena, body, true);
        const args_marker = "\"arguments\":";
        const args_start = std.mem.find(u8, body, args_marker).? + args_marker.len;
        const raw_args = body[args_start .. body.len - 1];
        try std.testing.expectEqual(spaced.items.len, raw_args.len);
        const want = try std.json.parseFromSliceLeaky(std.json.Value, arena, compact.items, .{});
        const got = try std.json.parseFromSliceLeaky(std.json.Value, arena, parsed.operation.call.arguments_json, .{});
        var w_sorted: std.Io.Writer.Allocating = .init(arena);
        var g_sorted: std.Io.Writer.Allocating = .init(arena);
        try text_utils.writeSortedJson(arena, &w_sorted.writer, want);
        try text_utils.writeSortedJson(arena, &g_sorted.writer, got);
        try std.testing.expectEqualStrings(w_sorted.written(), g_sorted.written());
    }
}

test "stable bridge accepts MCP requests but not session commands" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const operations = [_]Operation{ .hello, .info, .{ .status = "working" }, .{ .list = "server" }, .{ .call = .{ .tool = "t", .arguments_json = "{}" } } };
    for (operations) |operation| {
        var out: std.Io.Writer.Allocating = .init(arena);
        try writeRequest(&out.writer, @splat(0x02), operation);
        const line = out.written();
        const request = parseRequestForBuild(arena, line[0 .. line.len - 1], false);
        if (operation.context() != null) {
            try std.testing.expectError(error.MalformedRequest, request);
        } else {
            try std.testing.expectEqual(std.meta.activeTag(operation), std.meta.activeTag((try request).operation));
        }
    }
}

test "hello and info round-trip with no fields, and are context requests, not lookups" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const token: mcp_call.Token = @splat(0x02);
    for ([_]Operation{ .hello, .info }, [_]mcp_call.ContextOp{ .hello, .info }) |operation, op| {
        var out: std.Io.Writer.Allocating = .init(arena);
        try writeRequest(&out.writer, token, operation);
        const line = out.written();
        try std.testing.expectEqualStrings(try std.mem.concat(arena, u8, &.{ "{\"v\":1,\"token\":\"", &tokenHex(token), "\",\"op\":\"", @tagName(op), "\"}\n" }), line);
        const parsed = try parseRequestForBuild(arena, line[0 .. line.len - 1], true);
        try std.testing.expectEqual(op, parsed.operation.context().?);
        try std.testing.expect(parsed.operation.lookup() == null);
    }
    // Calls and lookups are not context requests.
    for ([_]Operation{ .{ .list = "linear" }, .{ .call = .{ .tool = "t", .arguments_json = "{}" } } }) |operation| {
        try std.testing.expect(operation.context() == null);
    }
    // A field a context request does not take is not read.
    const extra = try parseRequestForBuild(arena, "{\"v\":1,\"token\":\"nothex\",\"op\":\"info\",\"tool\":\"x\"}", true);
    try std.testing.expectEqual(mcp_call.ContextOp.info, extra.operation.context().?);
}

test "each lookup round-trips with its text, quotes included" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const token: mcp_call.Token = @splat(0x01);
    for ([_]Operation{
        .{ .list = "linear" },
        .{ .search = "open \"issues\" for me" },
        .{ .help = "mcp_linear_list_issues" },
    }) |operation| {
        var out: std.Io.Writer.Allocating = .init(arena);
        try writeRequest(&out.writer, token, operation);
        const line = out.written();
        const parsed = try parseRequestForBuild(arena, line[0 .. line.len - 1], true);
        try std.testing.expectEqual(std.meta.activeTag(operation), std.meta.activeTag(parsed.operation));
        try std.testing.expectEqualStrings(operation.subject(), parsed.operation.subject());
        try std.testing.expect(parsed.operation.lookup() != null);
    }
}

test "garbage request lines are malformed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "",
        "not json",
        "[]",
        "{\"v\":1,\"token\":\"\",\"tool\":\"t\",\"arguments\":{}}",
        "{\"v\":1,\"token\":\"\",\"op\":\"run\",\"tool\":\"t\",\"arguments\":{}}",
        "{\"v\":1,\"token\":\"\",\"op\":\"call\",\"tool\":\"t\"}",
        "{\"v\":1,\"token\":\"\",\"op\":\"call\",\"tool\":\"t\",\"arguments\":[]}",
        "{\"v\":-1,\"token\":\"\",\"op\":\"call\",\"tool\":\"t\",\"arguments\":{}}",
        "{\"v\":1,\"token\":7,\"op\":\"call\",\"tool\":\"t\",\"arguments\":{}}",
        "{\"v\":1,\"token\":\"\",\"op\":\"call\",\"tool\":\"\",\"arguments\":{}}",
        "{\"v\":1,\"token\":\"\",\"op\":\"list\"}",
        "{\"v\":1,\"token\":\"\",\"op\":\"search\",\"query\":\"\"}",
        "{\"v\":1,\"token\":\"\",\"op\":\"help\",\"tool\":7}",
    }) |line| try std.testing.expectError(error.MalformedRequest, parseRequestForBuild(arena, line, true));
}

test "a reply header round-trips and rejects another version" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    try writeHeader(&out.writer, .{ .status = .refused, .reason = .busy, .bytes = 12 });
    const line = out.written();
    const header = try parseHeader(arena, line[0 .. line.len - 1]);
    try std.testing.expectEqual(Status.refused, header.status);
    try std.testing.expectEqual(Reason.busy, header.reason.?);
    try std.testing.expectEqual(@as(u64, 12), header.bytes);
    try std.testing.expectError(error.UnsupportedReply, parseHeader(arena, "{\"v\":2,\"status\":\"ok\",\"bytes\":0}"));
    try std.testing.expectError(error.MalformedReply, parseHeader(arena, "{\"v\":1,\"status\":\"maybe\",\"bytes\":0}"));
}

/// An arguments object nested `levels` deep: `{}` at the core, one `{"a":` around it per level.
fn nestedArguments(comptime levels: usize) []const u8 {
    return text_utils.repeat("{\"a\":", levels - 1) ++ "{}" ++ text_utils.repeat("}", levels - 1);
}

/// A call's request line whose arguments are `arguments`.
fn callLine(comptime arguments: []const u8) []const u8 {
    return "{\"v\":1,\"token\":\"" ++ text_utils.repeat("ab", 32) ++ "\",\"op\":\"call\",\"tool\":\"mcp_s_t\",\"arguments\":" ++ arguments ++ "}";
}

/// A reply header whose extra field nests `levels` deep, counting the header's own object.
fn headerNested(comptime levels: usize) []const u8 {
    return "{\"v\":1,\"status\":\"ok\",\"bytes\":0,\"x\":" ++ text_utils.repeat("[", levels - 1) ++ text_utils.repeat("]", levels - 1) ++ "}";
}

test "a request whose arguments nest 128 levels parses and keeps its arguments text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const arguments = comptime nestedArguments(128);
    const parsed = try parseRequestForBuild(arena, comptime callLine(arguments), true);
    try std.testing.expectEqualStrings(arguments, parsed.operation.call.arguments_json);
}

test "a request whose arguments nest 129 levels is malformed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectError(error.MalformedRequest, parseRequestForBuild(arena_state.allocator(), comptime callLine(nestedArguments(129)), true));
}

test "a request whose arguments nest 300 levels is refused before the parse" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectError(error.MalformedRequest, parseRequestForBuild(arena_state.allocator(), comptime callLine(nestedArguments(300)), true));
}

test "a reply header nested 65 levels is malformed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectError(error.MalformedReply, parseHeader(arena_state.allocator(), headerNested(65)));
}

test "status carries its text, an empty one too, and is a context request; a status with no text or a text that is no string is malformed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const token: mcp_call.Token = @splat(0x03);
    for ([_][]const u8{ "linking 3/7", "", "quote \" and \u{1b}[31m" }) |text| {
        var out: std.Io.Writer.Allocating = .init(arena);
        try writeRequest(&out.writer, token, .{ .status = text });
        const line = out.written();
        const parsed = try parseRequestForBuild(arena, line[0 .. line.len - 1], true);
        try std.testing.expectEqualStrings(text, parsed.operation.status);
        try std.testing.expectEqual(mcp_call.ContextOp.status, parsed.operation.context().?);
        try std.testing.expect(parsed.operation.lookup() == null);
    }
    const prefix = "{\"v\":1,\"token\":\"" ++ text_utils.repeat("03", 32) ++ "\",\"op\":\"status\"";
    try std.testing.expectError(error.MalformedRequest, parseRequestForBuild(arena, prefix ++ "}", true));
    try std.testing.expectError(error.MalformedRequest, parseRequestForBuild(arena, prefix ++ ",\"text\":7}", true));
    try std.testing.expectError(error.MalformedRequest, parseRequestForBuild(arena, prefix ++ ",\"text\":null}", true));
}

test "a reply header nested 64 levels still parses" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const header = try parseHeader(arena_state.allocator(), headerNested(64));
    try std.testing.expectEqual(Status.ok, header.status);
}

test "fx mcp call's request and reply lines parse or are refused on fuzzed bytes, and what parses keeps its laws" {
    try std.testing.fuzz({}, fuzzWireLines, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            callLine("{\"team\":\"ENG\"}"),
            "{\"v\":1,\"token\":\"" ++ text_utils.repeat("ab", 32) ++ "\",\"op\":\"list\",\"server\":\"linear\"}",
            "{\"v\":1,\"token\":\"" ++ text_utils.repeat("ab", 32) ++ "\",\"op\":\"search\",\"query\":\"open issues\"}",
            "{\"v\":1,\"token\":\"" ++ text_utils.repeat("ab", 32) ++ "\",\"op\":\"help\",\"tool\":\"mcp_s_t\"}",
            "{\"v\":1,\"token\":\"" ++ text_utils.repeat("ab", 32) ++ "\",\"op\":\"hello\"}",
            "{\"v\":1,\"token\":\"" ++ text_utils.repeat("ab", 32) ++ "\",\"op\":\"info\"}",
            "{\"v\":1,\"token\":\"" ++ text_utils.repeat("ab", 32) ++ "\",\"op\":\"status\",\"text\":\"linking 3/7\"}",
            "{\"v\":1,\"token\":\"" ++ text_utils.repeat("ab", 32) ++ "\",\"op\":\"status\",\"text\":\"\"}",
            callLine(nestedArguments(128)),
            callLine(nestedArguments(300)),
            callLine(nestedArguments(129)),
            "{\"v\":1,\"status\":\"ok\",\"bytes\":1234}",
            "{\"v\":1,\"status\":\"failed\",\"too_large\":true,\"bytes\":42}",
            headerNested(65),
        }) ++ @import("fuzz_corpus").mcp_call_wire_lines.*),
    });
}

test "every saved input of the mcp_call_wire_lines fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").mcp_call_wire_lines, fuzz_wire_line_bytes);
}

/// The most bytes of a line the `mcp_call_wire_lines` fuzz target reads.
const fuzz_wire_line_bytes = 4096;

/// Whatever the bytes, `parseRequestForBuild` and `parseHeader` each return a value or refuse, and never panic.
/// A call that parses keeps arguments that are a JSON object within the limit. A status that parses
/// writes back to the same text. A header that parses writes back to the same status, reason, byte
/// count, and too-large mark.
fn fuzzWireLines(_: void, smith: *std.testing.Smith) !void {
    var buffer: [fuzz_wire_line_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const line = buffer[0..len];
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    if (parseRequestForBuild(arena, line, true)) |request| {
        switch (request.operation) {
            .call => |call| {
                const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, call.arguments_json, .{});
                try std.testing.expect(arguments == .object);
                try std.testing.expect(!json_depth.exceedsDepth(call.arguments_json, max_arguments_depth));
            },
            .status => |text| {
                var out: std.Io.Writer.Allocating = .init(arena);
                try writeRequest(&out.writer, request.token orelse @splat(0), .{ .status = text });
                const again = try parseRequestForBuild(arena, out.written()[0 .. out.written().len - 1], true);
                try std.testing.expectEqualStrings(text, again.operation.status);
            },
            else => {},
        }
    } else |err| switch (err) {
        error.MalformedRequest => {},
        error.OutOfMemory => return err,
    }

    if (parseHeader(arena, line)) |header| {
        var out: std.Io.Writer.Allocating = .init(arena);
        try writeHeader(&out.writer, header);
        const written = out.written();
        const again = try parseHeader(arena, written[0 .. written.len - 1]);
        try std.testing.expectEqual(header.status, again.status);
        try std.testing.expectEqual(header.reason, again.reason);
        try std.testing.expectEqual(header.bytes, again.bytes);
        try std.testing.expectEqual(header.too_large, again.too_large);
    } else |err| switch (err) {
        error.MalformedReply, error.UnsupportedReply => {},
        error.OutOfMemory => return err,
    }
}
