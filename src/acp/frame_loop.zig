//! The frame loop of one ACP connection: it reads each frame from the
//! connection, answers a frame it cannot read or parse, and hands each message
//! to the server. The server decides what a message does; this file owns only
//! the framing, so it names nothing of the server's state but the connection's
//! writer and its end.
const std = @import("std");
const jsonrpc = @import("../protocol/jsonrpc.zig");
const transport = @import("transport.zig");

const Allocator = std.mem.Allocator;
const ErrorCode = jsonrpc.ErrorCode;

/// Reads and handles frames until the connection ends or the server ends it
/// (`state.terminate_connection`). `Handlers` is the server's side, each taking
/// `state` first: `reap` before each read, `tooDeep` for a frame nested too
/// deep, `response` for a client's answer, `notification` and `request` for the
/// rest, and `requestFailed`, the answer to a request whose handler failed.
pub fn run(comptime Handlers: type, state: anytype, alloc: Allocator, reader_value: transport.Reader) void {
    var reader = reader_value;
    while (!state.terminate_connection) {
        Handlers.reap(state);
        const line_result = reader.readLine(alloc) catch break;
        if (line_result == null) break;
        const line = switch (line_result.?) {
            // `tests/tla/acp/AcpSessionTarget.tla` OversizeIs32600 and NeverAuthCode.
            .overflow => {
                state.writer.writeError(alloc, null, .{
                    .code = ErrorCode.invalid_request,
                    .message = "Request frame too large",
                }) catch break;
                continue;
            },
            .line => |value| value,
        };
        defer alloc.free(line);

        const frame = jsonrpc.parseFrame(alloc, line) catch |err| {
            const code = switch (err) {
                error.ParseError => ErrorCode.parse_error,
                else => ErrorCode.invalid_request,
            };
            state.writer.writeError(alloc, null, .{ .code = code, .message = "Parse error" }) catch break;
            continue;
        };
        var msg = switch (frame) {
            .message => |message| message,
            .too_deep => |too_deep| {
                defer jsonrpc.freeTooDeep(alloc, too_deep);
                Handlers.tooDeep(state, alloc, too_deep, line.len) catch break;
                continue;
            },
        };
        defer jsonrpc.freeMessage(alloc, &msg);

        if (msg.isResponse()) {
            Handlers.response(state, alloc, &msg);
            continue;
        }

        if (!shouldRespondToMessage(&msg)) {
            Handlers.notification(state, alloc, &msg) catch {};
            if (state.terminate_connection) break;
            continue;
        }

        Handlers.request(state, alloc, &msg) catch |err| {
            state.writer.writeError(alloc, msg.id, Handlers.requestFailed(err)) catch break;
        };
        if (state.terminate_connection) break;
    }
}

/// Whether a message is a request that gets an answer: not a client's answer,
/// and with an id, even a null one.
fn shouldRespondToMessage(msg: *const jsonrpc.Message) bool {
    return !msg.isResponse() and msg.id != null;
}

test "ACP notifications with absent id are not response targets" {
    const alloc = std.testing.allocator;
    var notification = try jsonrpc.parseMessage(
        alloc,
        "{\"jsonrpc\":\"2.0\",\"method\":\"unknown/notification\",\"params\":{}}",
    );
    defer jsonrpc.freeMessage(alloc, &notification);
    try std.testing.expect(!shouldRespondToMessage(&notification));

    var null_id_request = try jsonrpc.parseMessage(
        alloc,
        "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"unknown/request\",\"params\":{}}",
    );
    defer jsonrpc.freeMessage(alloc, &null_id_request);
    try std.testing.expect(shouldRespondToMessage(&null_id_request));
}
