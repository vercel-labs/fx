//! `fx sandbox provider serve <name>` — visible, documented JSON-RPC 2.0 stdio
//! provider server mode (Option A: "same plug for all").
//!
//! In PR 7, `serve vercel` implements the JSON-RPC 2.0 stdio framing loop,
//! `initialize`, and `auth/status`, and returns `UNSUPPORTED_FEATURE` (-32003)
//! for sandbox verbs. PR 8 moves `vercel.zig` and `link.zig` behind this server.
const std = @import("std");
const version_mod = @import("../../version.zig");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const wire = @import("protocol_wire.zig");
const resolve_mod = @import("provider_resolve.zig");

const Allocator = std.mem.Allocator;

pub const ServeIo = struct {
    ctx: ?*anyopaque = null,
    write_stdout: *const fn (?*anyopaque, []const u8) anyerror!void,
    write_stderr: *const fn (?*anyopaque, []const u8) anyerror!void,
};

/// Handles one raw JSON-RPC 2.0 line for `fx sandbox provider serve <name>`.
/// Pure except for writing the response frame to `out_writer`.
pub fn handleServeLine(
    arena: Allocator,
    provider_name: []const u8,
    initialized: *bool,
    raw_line: []const u8,
    w: *std.Io.Writer,
) Allocator.Error!void {
    const req = wire.parseRequestFrame(arena, raw_line) catch |err| {
        const code: i64 = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidJson => wire.ErrorCode.parse_error,
            error.FrameTooLarge, error.NestingTooDeep, error.InvalidProtocol => wire.ErrorCode.invalid_request,
        };
        wire.writeErrorFrame(w, null, code, @errorName(err)) catch return error.OutOfMemory;
        return;
    };

    // Notifications without an `id` produce no response.
    const id = req.id orelse return;

    if (std.mem.eql(u8, req.method, "initialize")) {
        const client_ver: i64 = switch (req.params) {
            .object => |m| if (m.get("protocolVersion")) |pv| switch (pv) {
                .integer => |n| n,
                else => -1,
            } else -1,
            else => -1,
        };
        if (client_ver != wire.protocol_version) {
            wire.writeErrorFrame(w, id, wire.ErrorCode.invalid_params, "unsupported protocolVersion (expected 1)") catch return error.OutOfMemory;
            return;
        }
        initialized.* = true;
        w.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"protocolVersion\":{d},\"name\":", .{
            id,
            wire.protocol_version,
        }) catch return error.OutOfMemory;
        text_utils.writeJsonCompact(provider_name, w) catch return error.OutOfMemory;
        w.writeAll(",\"version\":") catch return error.OutOfMemory;
        text_utils.writeJsonCompact(version_mod.version, w) catch return error.OutOfMemory;
        w.writeAll(",\"features\":[\"setup\",\"snapshot\",\"shell\",\"extend\"]}}\n") catch return error.OutOfMemory;
        return;
    }

    if (!initialized.*) {
        wire.writeErrorFrame(w, id, wire.ErrorCode.invalid_request, "initialize must be called first") catch return error.OutOfMemory;
        return;
    }

    if (std.mem.eql(u8, req.method, "auth/status")) {
        w.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"signedIn\":false,\"ready\":false,\"notes\":[\"built-in vercel serve backend lands in PR 8\"]}}}}\n",
            .{id},
        ) catch return error.OutOfMemory;
        return;
    }

    const msg = try arena.print("{s}: built-in {s} serve backend lands in PR 8", .{ req.method, provider_name });
    wire.writeErrorFrame(w, id, wire.ErrorCode.unsupported_feature, msg) catch return error.OutOfMemory;
}

/// Executes `fx sandbox provider serve <name>`, reading newline-delimited
/// JSON-RPC 2.0 requests from stdin and writing responses to stdout.
pub fn executeServe(
    alloc: Allocator,
    provider_name: []const u8,
    io_cb: ServeIo,
) !u8 {
    if (!std.mem.eql(u8, provider_name, resolve_mod.builtin_vercel_name)) {
        var buf: [256]u8 = undefined;
        const msg = std.mem.print(
            &buf,
            "fx sandbox provider serve: unknown built-in provider '{s}' (available: vercel)\n",
            .{provider_name},
        ) catch "fx sandbox provider serve: unknown built-in provider\n";
        // Diagnostic stderr write is best-effort; exit code 2 still reports usage failure.
        io_cb.write_stderr(io_cb.ctx, msg) catch {};
        return 2;
    }

    const stdin = std.Io.File.stdin();
    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(alloc);
    var initialized = false;

    var frame_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer frame_arena_state.deinit();

    var read_buf: [8192]u8 = undefined;
    while (true) {
        const n = std.c.read(stdin.handle, &read_buf, read_buf.len);
        if (n < 0) {
            const e = std.c.errno(n);
            if (e == .INTR) continue;
            return 1;
        }
        if (n == 0) break;
        const chunk = read_buf[0..@intCast(n)];
        var pos: usize = 0;
        while (pos < chunk.len) {
            if (std.mem.findScalarPos(u8, chunk, pos, '\n')) |nl| {
                const seg = chunk[pos..nl];
                if (line_buf.items.len + seg.len > wire.max_frame_bytes) {
                    line_buf.clearRetainingCapacity();
                    _ = frame_arena_state.reset(.retain_capacity);
                    var out: std.Io.Writer.Allocating = .init(frame_arena_state.allocator());
                    wire.writeErrorFrame(&out.writer, null, wire.ErrorCode.invalid_request, "frame exceeded 1048576 bytes") catch return error.OutOfMemory;
                    try io_cb.write_stdout(io_cb.ctx, out.written());
                    pos = nl + 1;
                    continue;
                }
                try line_buf.appendSlice(alloc, seg);
                const trimmed = std.mem.trim(u8, line_buf.items, " \t\r");
                if (trimmed.len > 0) {
                    _ = frame_arena_state.reset(.retain_capacity);
                    var out: std.Io.Writer.Allocating = .init(frame_arena_state.allocator());
                    try handleServeLine(frame_arena_state.allocator(), provider_name, &initialized, line_buf.items, &out.writer);
                    if (out.written().len > 0) {
                        try io_cb.write_stdout(io_cb.ctx, out.written());
                    }
                }
                line_buf.clearRetainingCapacity();
                pos = nl + 1;
            } else {
                const rem = chunk[pos..];
                if (line_buf.items.len + rem.len > wire.max_frame_bytes) {
                    line_buf.clearRetainingCapacity();
                    _ = frame_arena_state.reset(.retain_capacity);
                    var out: std.Io.Writer.Allocating = .init(frame_arena_state.allocator());
                    wire.writeErrorFrame(&out.writer, null, wire.ErrorCode.invalid_request, "frame exceeded 1048576 bytes") catch return error.OutOfMemory;
                    try io_cb.write_stdout(io_cb.ctx, out.written());
                    return 0;
                }
                try line_buf.appendSlice(alloc, rem);
                break;
            }
        }
    }
    return 0;
}

test "handleServeLine enforces initialize first, answers protocolVersion 1, and rejects unknown version" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var initialized = false;

    // Pre-initialize call fails with invalid_request.
    {
        var out: std.Io.Writer.Allocating = .init(arena);
        try handleServeLine(arena, "vercel", &initialized, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"auth/status\",\"params\":{}}", &out.writer);
        const frame = try wire.parseProviderFrame(arena, std.mem.trimEnd(u8, out.written(), "\n"));
        try std.testing.expect(frame == .response_err);
        try std.testing.expectEqual(wire.ErrorCode.invalid_request, frame.response_err.err.code);
    }

    // Wrong version rejected.
    {
        var out: std.Io.Writer.Allocating = .init(arena);
        try handleServeLine(arena, "vercel", &initialized, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{\"protocolVersion\":99}}", &out.writer);
        const frame = try wire.parseProviderFrame(arena, std.mem.trimEnd(u8, out.written(), "\n"));
        try std.testing.expect(frame == .response_err);
        try std.testing.expectEqual(wire.ErrorCode.invalid_params, frame.response_err.err.code);
        try std.testing.expect(!initialized);
    }

    // Version 1 succeeds.
    {
        var out: std.Io.Writer.Allocating = .init(arena);
        try handleServeLine(arena, "vercel", &initialized, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1}}", &out.writer);
        const frame = try wire.parseProviderFrame(arena, std.mem.trimEnd(u8, out.written(), "\n"));
        try std.testing.expect(frame == .response_ok);
        const info = try wire.decodeInitializeResult(frame.response_ok.result);
        try std.testing.expectEqual(@as(u32, 1), info.protocol_version);
        try std.testing.expectEqualStrings("vercel", info.name);
        try std.testing.expect(initialized);
    }
}
