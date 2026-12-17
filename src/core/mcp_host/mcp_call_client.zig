//! `fx mcp call TOOL [JSON | -]`: runs one of the session's MCP tools from
//! a command that fx's shell tool runs, through the session's bridge
//! (`src/core/tool_bridge/bridge.zig`). It prints just the tool's data on stdout, so
//! the command can write it to a file or pipe it into `jq`, and only what
//! the command prints reaches the model. When stdout is not a terminal, one
//! stderr line describes the data (`shapeSummary`), so the agent can filter
//! it without first inspecting it.
//!
//! The call meets the same permission rules, prompt, and review as a direct
//! call of the tool by the agent that ran the command, at the moment of the
//! call. It works while that command runs, whether or not a shell call checks
//! on it. A call that needs a person when no one can be asked waits up to 2
//! minutes for a turn of that agent.
//!
//! `fx mcp call list SERVER`, `search QUERY`, and `help TOOL` print plain
//! text about the tools that agent may use, so a command can find a tool and
//! learn its arguments the same way.
//!
//! `fx session info` asks the same bridge, with the same token, what the
//! command runs in: the chat and agent it acts for, its folder, this fx's
//! version, and the operations and limits of its token (`runSessionInfo`).
//! `fx session status TEXT` sets the command's status line, which the
//! session shows on the command's row (`runSessionStatus`). Both exit by the
//! same table (`exit`).
const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const json_depth = @import("../shared/json_depth.zig");
const server_json_depth = @import("../mcp/server_json_depth.zig");
const text_utils = @import("../shared/text_utils.zig");
const terminal_hangup = @import("../shared/terminal_hangup.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const capability_mod = @import("../tool_bridge/tool_bridge.zig").capability;
const mcp_call = @import("../tool_bridge/tool_bridge.zig").core;
const wire = @import("../tool_bridge/tool_bridge.zig").wire;
const experiments = @import("../config/experiments.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// What `fx mcp call` exits with.
pub const exit = struct {
    pub const ok: u8 = 0;
    /// The call failed, or the connection to fx was lost.
    pub const failed: u8 = 1;
    /// A usage mistake, as for every `fx mcp` verb.
    pub const usage: u8 = 2;
    /// No running fx shell command to reach: outside fx, after the command
    /// ended, no turn of its agent within 2 minutes to ask a person, or
    /// another fx version.
    pub const unavailable: u8 = 3;
    /// fx had no room for the call within its wait; nothing ran.
    pub const busy: u8 = 4;
    /// Permission was not granted; nothing ran.
    pub const denied: u8 = 5;
    /// The tool ran and returned an error.
    pub const tool_error: u8 = 6;
    /// The tool ran, and its result was larger than fx takes from one call;
    /// none of it came. A result fx takes always comes whole.
    pub const too_large: u8 = 7;
};

pub const Reply = struct {
    header: wire.Header,
    bytes: []const u8,
};

pub const CallError = error{ MalformedReply, UnsupportedReply, ConnectionLost, OutOfMemory, FxBusy };

/// What `fx mcp call` was asked: a tool to run, or a question about tools.
pub const Command = union(enum) {
    /// `arguments` is the JSON argument, `-` for stdin, or null for none.
    call: struct { tool: []const u8, arguments: ?[]const u8 },
    /// A server's name.
    list: []const u8,
    /// What to look for.
    search: []const u8,
    /// A tool's name.
    help: []const u8,
};

/// Sends one request to the bridge at `socket_path` and reads its whole reply.
pub fn call(
    arena: Allocator,
    io: std.Io,
    socket_path: []const u8,
    token: mcp_call.Token,
    operation: wire.Operation,
) (CallError || std.Io.net.UnixAddress.ConnectError || std.Io.net.UnixAddress.InitError)!Reply {
    const stream = try connect(io, socket_path, capability_mod.roomWaitMs());
    defer stream.close(io);
    var write_buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    wire.writeRequest(&writer.interface, token, operation) catch return error.ConnectionLost;
    writer.interface.flush() catch return error.ConnectionLost;
    var read_buffer: [wire.max_header_bytes]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    const line = (reader.interface.takeDelimiter('\n') catch |err| switch (err) {
        error.StreamTooLong => return error.MalformedReply,
        error.ReadFailed => return error.ConnectionLost,
    }) orelse return error.ConnectionLost;
    const header = try wire.parseHeader(arena, line);
    // A reply carries at most the bridge's result limit and a short message.
    if (header.bytes > capability_mod.max_result_bytes + 64 * 1024) return error.MalformedReply;
    const bytes = reader.interface.readAllocAll(arena, @intCast(header.bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.EndOfStream, error.ReadFailed => return error.ConnectionLost,
    };
    return .{ .header = header, .bytes = bytes };
}

/// Whether a listen queue that is full refuses a new connection, as on macOS,
/// rather than making it wait, as on Linux.
const full_queue_refuses = builtin.target.os.tag.isDarwin();

/// The first pause before a refused connection is tried again, and the
/// longest pause, which each pause doubles up to.
const connect_pause_ms: u64 = 20;
const max_connect_pause_ms: u64 = 500;

/// Connects to the bridge. A bridge with its most connections open lets new
/// clients wait in its listen queue. Where a full queue refuses a connection,
/// and the fx that made the socket still runs, the client connects again, with
/// a growing pause, for up to `wait_ms`, then fails with `error.FxBusy`. A
/// socket that a killed fx left behind is refused too, and fails at once. A
/// refused connection sent nothing, so this never sends a request twice.
fn connect(io: std.Io, socket_path: []const u8, wait_ms: u32) (std.Io.net.UnixAddress.ConnectError || std.Io.net.UnixAddress.InitError || error{FxBusy})!std.Io.net.Stream {
    const address = try std.Io.net.UnixAddress.init(socket_path);
    if (comptime !full_queue_refuses) return address.connect(io);
    const started_ms = io_mod.awakeMilliTimestamp();
    var pause_ms = connect_pause_ms;
    while (true) {
        return address.connect(io) catch |err| {
            if (err != error.ConnectionRefused) return err;
            if (!bridgeRuns(io, socket_path)) return err;
            const waited_ms = io_mod.awakeMilliTimestamp() - started_ms;
            if (waited_ms >= wait_ms) return error.FxBusy;
            // Nothing announces room in another process's listen queue, so it pauses.
            io_mod.sleep(@min(pause_ms, @as(u64, @intCast(@as(i64, wait_ms) - waited_ms))) * std.time.ns_per_ms);
            pause_ms = @min(pause_ms * 2, max_connect_pause_ms);
            continue;
        };
    }
}

/// Whether the fx that made the socket at `socket_path` still runs: its bridge
/// holds the exclusive lock on the live file beside the socket until fx ends
/// (`wire.live_file`). When that cannot be told, fx counts as running, so the
/// client waits as for a full queue, which ends.
fn bridgeRuns(io: std.Io, socket_path: []const u8) bool {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const live_path = wire.livePath(&buffer, socket_path) orelse return true;
    // Only a bridge's own live file can tell: a regular file with one name,
    // opened through no link and without waiting (`wire.openLiveFile`, which
    // the socket sweep uses too). The open of a FIFO or a device that another
    // user put beside the socket could wait forever, and the kind and the
    // links are read from the open file, so no swap of the name after a check
    // gets past them. Anything else there cannot tell, so fx counts as
    // running. Only a missing file means the fx that made the socket stopped.
    const live = wire.openLiveFile(io, std.Io.Dir.cwd(), live_path) catch |err| return err != error.FileNotFound;
    defer live.close(io);
    // A shared lock is free only when no fx holds the exclusive one. Closing the file lets it go.
    return !(live.tryLock(io, .shared) catch return true);
}

/// Reads all of `file` as the arguments text. A read that fails or ends on a
/// revoked terminal is a hang-up, not a read error or empty arguments.
fn readStdinArguments(arena: Allocator, file: std.Io.File) ![]const u8 {
    var stdin_file = file;
    var reader_err: ?anyerror = null;
    const text = io_mod.readFileToEndWithReaderErr(arena, &stdin_file, wire.max_request_bytes + 1, &reader_err) catch |e| switch (e) {
        error.StreamTooLong => return e,
        else => {
            if (terminal_hangup.lineReadGone(file.handle, e, reader_err)) return error.TerminalHungUp;
            return e;
        },
    };
    if (text.len == 0 and terminal_hangup.terminalInputGone(file.handle)) return error.TerminalHungUp;
    return text;
}

/// The arguments object of a call: the JSON argument, stdin for `-`, or `{}`
/// for none. Null after telling the user what is wrong with it.
fn readArguments(arena: Allocator, err: *Writer, arguments: ?[]const u8) !?[]const u8 {
    const arguments_json = blk: {
        const raw = arguments orelse break :blk "{}";
        if (!std.mem.eql(u8, raw, "-")) break :blk raw;
        break :blk readStdinArguments(arena, std.Io.File.stdin()) catch |e| switch (e) {
            error.StreamTooLong => {
                try fmt_rt.print(err, "fx mcp call: the arguments on stdin are larger than {d} bytes.\n", .{wire.max_request_bytes});
                return null;
            },
            else => return e,
        };
    };
    // Checked before the parse: the bridge refuses a deeper object, so the user learns why here and nothing is sent.
    if (json_depth.exceedsDepth(arguments_json, wire.max_arguments_depth)) {
        try fmt_rt.print(err, "fx mcp call: the arguments nest deeper than {d} levels.\n", .{wire.max_arguments_depth});
        return null;
    }
    if (!(try isJsonObject(arena, arguments_json))) {
        try err.writeAll("fx mcp call: the arguments must be one JSON object, such as '{\"team\":\"ENG\"}'.\n");
        return null;
    }
    return arguments_json;
}

fn readArgumentsFromPipeText(arena: Allocator, text: []const u8) ![]const u8 {
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    const reader_end: std.Io.File = .{ .handle = pipe[0], .flags = .{ .nonblocking = false } };
    defer reader_end.close(io_mod.getIo());
    const writer_end: std.Io.File = .{ .handle = pipe[1], .flags = .{ .nonblocking = false } };
    try writer_end.writeStreamingAll(io_mod.getIo(), text);
    writer_end.close(io_mod.getIo());
    return readStdinArguments(arena, reader_end);
}

test "FXC-2539: readArguments returns OutOfMemory when the JSON object check runs out of memory" {
    const alloc = testing_allocator.no_resize;
    const arguments = "{\"team\":\"ENG\",\"labels\":[\"a\",\"b\"]}";

    var saw_non_oom = false;
    var fail_index: usize = 0;
    while (fail_index < 256) : (fail_index += 1) {
        var arena: std.heap.ArenaAllocator = .init(alloc);
        defer arena.deinit();
        var err: std.Io.Writer.Allocating = .init(arena.allocator());
        var failing = std.testing.FailingAllocator.init(arena.allocator(), .{ .fail_index = fail_index });
        const result = readArguments(failing.allocator(), &err.writer, arguments);
        if (!failing.has_induced_failure) {
            try std.testing.expectEqualStrings(arguments, (try result).?);
            try std.testing.expectEqualStrings("", err.written());
            saw_non_oom = true;
            break;
        }
        try std.testing.expectError(error.OutOfMemory, result);
    }
    try std.testing.expect(saw_non_oom);
}

test "fx mcp call reads stdin from a pipe as the arguments, and an empty pipe as empty text" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("{\"text\":\"hi\"}", try readArgumentsFromPipeText(arena, "{\"text\":\"hi\"}"));
    try std.testing.expectEqualStrings("", try readArgumentsFromPipeText(arena, ""));
}

test "fx mcp call stdin on a revoked terminal is a hang-up, not a read error" {
    const test_pty = @import("../shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    const pty = try test_pty.TestPty.open();
    var master: ?std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
    defer if (master) |file| file.close(io_mod.getIo());
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());
    master.?.close(io_mod.getIo());
    master = null;

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectError(error.TerminalHungUp, readStdinArguments(arena_state.allocator(), slave));
}

test "FXC-2444: readStdinArguments reads a Linux /proc file that reports size 0" {
    if (comptime @import("builtin").target.os.tag != .linux) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/proc/self/status", .{});
    defer file.close(io_mod.getIo());
    const text = try readStdinArguments(arena_state.allocator(), file);
    try std.testing.expect(std.mem.startsWith(u8, text, "Name:"));
}

test "FXC-2444: readStdinArguments reads a piped object and keeps the exact request limit" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    var read_end: std.Io.File = .{ .handle = pipe[0], .flags = .{ .nonblocking = false } };
    defer read_end.close(io_mod.getIo());
    var write_end: std.Io.File = .{ .handle = pipe[1], .flags = .{ .nonblocking = false } };
    try write_end.writeStreamingAll(io_mod.getIo(), "{\"team\":\"ENG\"}");
    write_end.close(io_mod.getIo());
    const text = try readStdinArguments(arena, read_end);
    try std.testing.expectEqualStrings("{\"team\":\"ENG\"}", text);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const exact = try arena.alloc(u8, wire.max_request_bytes);
    @memset(exact, 'x');
    var exact_written = try tmp.dir.createFile(io_mod.getIo(), "exact.json", .{});
    try exact_written.writeStreamingAll(io_mod.getIo(), exact);
    exact_written.close(io_mod.getIo());
    var exact_file = try tmp.dir.openFile(io_mod.getIo(), "exact.json", .{});
    defer exact_file.close(io_mod.getIo());
    const accepted = try readStdinArguments(arena, exact_file);
    try std.testing.expectEqual(wire.max_request_bytes, accepted.len);

    const over = try arena.alloc(u8, wire.max_request_bytes + 1);
    @memset(over, 'x');
    var over_written = try tmp.dir.createFile(io_mod.getIo(), "over.json", .{});
    try over_written.writeStreamingAll(io_mod.getIo(), over);
    over_written.close(io_mod.getIo());
    var over_file = try tmp.dir.openFile(io_mod.getIo(), "over.json", .{});
    defer over_file.close(io_mod.getIo());
    try std.testing.expectError(error.StreamTooLong, readStdinArguments(arena, over_file));
}

/// Runs `fx mcp call` and returns the exit code.
pub fn run(arena: Allocator, io: std.Io, out: *Writer, err: *Writer, command: Command) !u8 {
    const operation: wire.Operation = switch (command) {
        .call => |value| .{ .call = .{
            .tool = value.tool,
            .arguments_json = (try readArguments(arena, err, value.arguments)) orelse return exit.usage,
        } },
        .list => |server| .{ .list = server },
        .search => |query| .{ .search = query },
        .help => |tool| .{ .help = tool },
    };
    const access = wire.commandAccess(clientTell()) orelse return unavailable(err);
    const socket_path = access.socket_path;
    const token = wire.parseToken(access.token_text) orelse return noToken(err, null, access.token_name);

    const reply = call(arena, io, socket_path, token, operation) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.UnsupportedReply => {
            try err.writeAll("fx mcp call: the running fx session is another fx version. Run the fx that started the session, or restart the session with this one.\n");
            return exit.unavailable;
        },
        error.FxBusy => {
            try err.writeAll("fx mcp call: fx did not take this call within ");
            try capability_mod.formatWait(capability_mod.roomWaitMs(), err);
            try err.print(": it already had {d} fx mcp call requests open in this process and a full queue, or it stopped answering. Nothing ran; run it again when its calls finish.\n", .{mcp_call.max_entries});
            return exit.busy;
        },
        error.ConnectionLost, error.MalformedReply => {
            try err.print("fx mcp call: the connection to fx was lost ({s}). The call may have run; check its effect before running it again.\n", .{@errorName(e)});
            return exit.failed;
        },
        else => return commandEndedOrExited(err, e),
    };
    return printReply(arena, io, out, err, operation, reply);
}

/// Runs `fx session info`, `--json` when `json`, and returns the exit code.
/// The bridge answers it at once, without a check or a wait for room
/// (`src/core/tool_bridge/bridge.zig` `answerContext`).
pub fn runSessionInfo(arena: Allocator, io: std.Io, out: *Writer, err: *Writer, json: bool) !u8 {
    switch (try askSession(arena, io, err, .info)) {
        .exit => |code| return code,
        .answer => |bytes| {
            if (json) try writeLine(out, bytes) else try writeInfoText(arena, out, bytes);
            return exit.ok;
        },
    }
}

/// Runs `fx session status TEXT` and returns the exit code: the bridge shows
/// `text`, cleaned, as the command's status line, and empty clears it. It
/// prints nothing on success.
pub fn runSessionStatus(arena: Allocator, io: std.Io, err: *Writer, text: []const u8) !u8 {
    return switch (try askSession(arena, io, err, .{ .status = text })) {
        .exit => |code| code,
        .answer => exit.ok,
    };
}

/// What a question to the live session came to: the bytes of an `ok`
/// answer, or the exit code after `err` said why.
const SessionAnswer = union(enum) { answer: []const u8, exit: u8 };

/// Sends `operation`, a context request, as the command's token, for `fx
/// session <op>`. Allocates in `arena`.
fn askSession(arena: Allocator, io: std.Io, err: *Writer, operation: wire.Operation) !SessionAnswer {
    const verb = @tagName(operation);
    const access = wire.commandAccess(clientTell()) orelse return .{ .exit = try sessionUnavailable(err, verb) };
    const socket_path = access.socket_path;
    const token = wire.parseToken(access.token_text) orelse return .{ .exit = try noToken(err, verb, access.token_name) };
    const reply = call(arena, io, socket_path, token, operation) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.UnsupportedReply => return .{ .exit = try olderSession(err, verb) },
        error.FxBusy => {
            try err.print("fx session {s}: fx did not answer within ", .{verb});
            try capability_mod.formatWait(capability_mod.roomWaitMs(), err);
            try err.writeAll(": its queue of connections was full, or it stopped answering.\n");
            return .{ .exit = exit.busy };
        },
        error.ConnectionLost, error.MalformedReply => {
            try err.print("fx session {s}: the connection to fx was lost ({s}).\n", .{ verb, @errorName(e) });
            return .{ .exit = exit.failed };
        },
        else => {
            try err.print("fx session {s}: cannot reach fx ({s}). The command that asked has ended, or fx has exited.\n", .{ verb, @errorName(e) });
            return .{ .exit = exit.unavailable };
        },
    };
    switch (reply.header.status) {
        .ok => return .{ .answer = reply.bytes },
        .refused => {
            // A session that does not know the op refuses it as malformed.
            if (reply.header.reason == .malformed) return .{ .exit = try olderSession(err, verb) };
            try err.print("fx session {s}: ", .{verb});
            try writeTerminalSafeLine(arena, err, reply.bytes);
            return .{ .exit = if (reply.header.reason == .busy) exit.busy else exit.unavailable };
        },
        .failed, .denied, .tool_error => {
            try err.print("fx session {s}: ", .{verb});
            try writeTerminalSafeLine(arena, err, reply.bytes);
            return .{ .exit = exit.failed };
        },
    }
}

fn sessionUnavailable(err: *Writer, verb: []const u8) !u8 {
    try err.print("fx session {s}: no live fx session to ask. It works only in a command that fx's shell tool runs, until that command ends.\n", .{verb});
    return exit.unavailable;
}

fn olderSession(err: *Writer, verb: []const u8) !u8 {
    try err.print("fx session {s}: the running fx session is older and cannot answer {s}. Run the fx that started the session, or restart the session with this one.\n", .{ verb, verb });
    return exit.unavailable;
}

/// `info`'s answer as one `key: value` line per field, in the bridge's order:
/// a list joined by commas, an object as `key=value` pairs, and null as
/// `none`. Text that is not a JSON object shows as it is, made safe.
fn writeInfoText(arena: Allocator, out: *Writer, bytes: []const u8) !void {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch return writeTerminalSafeLine(arena, out, bytes);
    if (value != .object) return writeTerminalSafeLine(arena, out, bytes);
    var it = value.object.iterator();
    while (it.next()) |entry| {
        try out.print("{f}: ", .{text_utils.terminalSafe(entry.key_ptr.*)});
        switch (entry.value_ptr.*) {
            .array => |items| for (items.items, 0..) |item, index| {
                if (index > 0) try out.writeAll(", ");
                try writeInfoScalar(out, item);
            },
            .object => |fields| {
                var fields_it = fields.iterator();
                var first = true;
                while (fields_it.next()) |field| : (first = false) {
                    if (!first) try out.writeAll(", ");
                    try out.print("{f}=", .{text_utils.terminalSafe(field.key_ptr.*)});
                    try writeInfoScalar(out, field.value_ptr.*);
                }
            },
            else => |scalar| try writeInfoScalar(out, scalar),
        }
        try out.writeByte('\n');
    }
}

fn writeInfoScalar(out: *Writer, value: std.json.Value) !void {
    switch (value) {
        .null => try out.writeAll("none"),
        .string => |text| try out.print("{f}", .{text_utils.terminalSafe(text)}),
        .integer => |n| try out.print("{d}", .{n}),
        .bool => |b| try out.writeAll(if (b) "true" else "false"),
        .float => |f| try out.print("{d}", .{f}),
        .number_string => |text| try out.print("{f}", .{text_utils.terminalSafe(text)}),
        .array, .object => try out.writeAll("..."),
    }
}

/// Shows the bridge's reply: the data on `out`, anything else on `err`.
/// Returns the exit code.
fn printReply(arena: Allocator, io: std.Io, out: *Writer, err: *Writer, operation: wire.Operation, reply: Reply) !u8 {
    const tool = operation.subject();
    switch (reply.header.status) {
        .ok => {
            try out.writeAll(reply.bytes);
            // A lookup's text is already meant to be read.
            if (operation == .call and !stdoutIsTerminal(io)) {
                try err.print("fx mcp call: {s}\n", .{try shapeSummary(arena, reply.bytes)});
            }
            return exit.ok;
        },
        .tool_error => {
            try err.print("fx mcp call: {f} returned an error:\n", .{text_utils.terminalSafe(tool)});
            try writeTerminalSafeLine(arena, err, reply.bytes);
            return exit.tool_error;
        },
        .failed => {
            try err.writeAll("fx mcp call: ");
            try writeTerminalSafeLine(arena, err, reply.bytes);
            return if (reply.header.too_large) exit.too_large else exit.failed;
        },
        .denied => {
            try err.print("fx mcp call: {f} did not run. ", .{text_utils.terminalSafe(tool)});
            try writeTerminalSafeLine(arena, err, reply.bytes);
            return exit.denied;
        },
        .refused => {
            try err.writeAll("fx mcp call: ");
            try writeTerminalSafeLine(arena, err, reply.bytes);
            return if (reply.header.reason == .busy) exit.busy else if (reply.header.reason == .malformed or reply.header.reason == .too_large) exit.usage else exit.unavailable;
        },
    }
}

/// Whether this process's stdout is a terminal, where the data is already in
/// view and needs no summary.
fn stdoutIsTerminal(io: std.Io) bool {
    return std.Io.File.stdout().isTty(io) catch false;
}

/// The most a shape summary prints.
const max_summary_chars = 1500;
/// How deep a shape summary follows nested lists and objects.
const max_shape_depth = 8;
/// A text field repeated across a list's items shows its values when it has
/// at most this many distinct ones, each no longer than `max_hint_value_bytes`.
const max_hint_values = 8;
const max_hint_value_bytes = 32;

/// One line saying how big a result is and how it is shaped: types, keys,
/// and counts. The only values it shows are those of short text fields that
/// repeat across a list's items, such as a status. Allocates in `arena`.
pub fn shapeSummary(arena: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    if (bytes.len == 0) return "wrote 0 bytes";
    // Checked before the parse: a result this deep would cost a parse of every level, and its shape is not shown past the walk's cap anyway.
    if (json_depth.exceedsDepth(bytes, server_json_depth.max_server_json_depth)) {
        return arena.print("wrote {d} bytes, nested more than {d} levels deep", .{ bytes.len, server_json_depth.max_server_json_depth });
    }
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            const lines = std.mem.countScalar(u8, bytes, '\n') + @intFromBool(bytes[bytes.len - 1] != '\n');
            return arena.print("wrote {d} bytes of text in {d} lines", .{ bytes.len, lines });
        },
    };
    // A full buffer stops the walk, so a huge result costs no more than the line.
    var buffer: [max_summary_chars]u8 = undefined;
    var shape: Writer = .fixed(&buffer);
    const whole = if (describeShape(&shape, value, 0, &.{})) |_| true else |_| false;
    var text = shape.buffered();
    while (!std.unicode.utf8ValidateSlice(text)) text = text[0 .. text.len - 1];
    return arena.print("wrote {d} bytes of JSON: {s}{s}", .{ bytes.len, text, if (whole) "" else "…" });
}

/// `siblings` holds the list `value` is the first item of, if any.
fn describeShape(w: *Writer, value: std.json.Value, depth: u8, siblings: []const std.json.Value) Writer.Error!void {
    if (depth >= max_shape_depth) return w.writeAll("…");
    switch (value) {
        .null => try w.writeAll("null"),
        .bool => try w.writeAll("boolean"),
        .integer, .float, .number_string => try w.writeAll("number"),
        .string => try w.writeAll("string"),
        .array => |items| {
            if (items.items.len == 0) return w.writeAll("[]");
            try w.print("[{d} × ", .{items.items.len});
            try describeShape(w, items.items[0], depth + 1, items.items);
            try w.writeAll("]");
        },
        .object => |object| {
            try w.writeAll("{");
            var it = object.iterator();
            var index: usize = 0;
            while (it.next()) |entry| : (index += 1) {
                if (index > 0) try w.writeAll(", ");
                try writeKey(w, entry.key_ptr.*);
                var hint_buffer: [max_hint_values][]const u8 = undefined;
                if (repeatedValues(siblings, entry.key_ptr.*, &hint_buffer)) |values| {
                    try w.writeAll(": ");
                    for (values, 0..) |hint, hint_index| {
                        if (hint_index > 0) try w.writeAll("|");
                        try text_utils.writeJsonCompact(hint, w);
                    }
                } else if (depth < 2) {
                    // Two levels of fields, then names only, keeps the line short.
                    try w.writeAll(": ");
                    try describeShape(w, entry.value_ptr.*, depth + 1, &.{});
                }
            }
            try w.writeAll("}");
        },
    }
}

/// Writes a field name as it is when it reads plainly, or as a JSON string
/// when it holds control bytes or the summary's own punctuation.
fn writeKey(w: *Writer, key: []const u8) Writer.Error!void {
    const plain = key.len > 0 and for (key) |byte| {
        if (byte < 0x20 or byte == 0x7f or std.mem.findScalar(u8, "\"\\,:{}[]|", byte) != null) break false;
    } else true;
    if (plain) return w.writeAll(key);
    return text_utils.writeJsonCompact(key, w);
}

/// The distinct values of `key` across `items` when every value is short text,
/// there are few of them, and at least one repeats. Values that never repeat
/// could be identifiers or free text, so they stay hidden.
fn repeatedValues(items: []const std.json.Value, key: []const u8, out: *[max_hint_values][]const u8) ?[]const []const u8 {
    var distinct: usize = 0;
    var seen: usize = 0;
    for (items) |item| {
        if (item != .object) continue;
        const field = item.object.get(key) orelse continue;
        switch (field) {
            .null => continue,
            .string => |text| {
                if (text.len > max_hint_value_bytes) return null;
                seen += 1;
                for (out[0..distinct]) |known| {
                    if (std.mem.eql(u8, known, text)) break;
                } else {
                    if (distinct == max_hint_values) return null;
                    out[distinct] = text;
                    distinct += 1;
                }
            },
            else => return null,
        }
    }
    if (distinct == 0 or distinct >= seen) return null;
    return out[0..distinct];
}

/// The names a client reads its command's access from: `FX_SOCKET` and
/// `FX_TOKEN` too only while the `child_cooperation` experiment is on, as
/// fx gives them (`child_env.givenBridgeNames`).
fn clientTell() @import("../child_env/child_env.zig").Tell {
    return .{ .identity = experiments.on(.child_cooperation) };
}

/// The command's socket is set, but its token, `token_name`, is missing or
/// is no token fx gave: for `fx session <verb>`, or `fx mcp call` when `verb`
/// is null.
fn noToken(err: *Writer, verb: ?[]const u8, token_name: []const u8) !u8 {
    if (verb) |name| try err.print("fx session {s}: ", .{name}) else try err.writeAll("fx mcp call: ");
    try err.print("{s} is missing or is not a token fx gave this command. It works only in a command that fx's shell tool runs, until that command ends.\n", .{token_name});
    return exit.unavailable;
}

fn unavailable(err: *Writer) !u8 {
    try err.writeAll("fx mcp call: no running fx shell command to reach. It works only in a command that fx's shell tool runs, until that command ends.\n");
    return exit.unavailable;
}

fn commandEndedOrExited(err: *Writer, cause: anyerror) !u8 {
    try err.print("fx mcp call: cannot reach fx ({s}). The command that ran this call has ended, or fx has exited.\n", .{@errorName(cause)});
    return exit.unavailable;
}

fn writeLine(w: *Writer, text: []const u8) !void {
    try w.writeAll(text);
    if (!std.mem.endsWith(u8, text, "\n")) try w.writeByte('\n');
}

/// `writeLine` for the text of a reply. It can be an MCP server's own, such as
/// a JSON-RPC error's message. A person may read it on a terminal, and fx's
/// shell tool hands it to the model as it is, so a control byte in it must
/// show as text instead of acting. Line breaks and tabs stay, so the server's
/// own lines read as it wrote them (a CRLF becomes a line feed); every other
/// control byte, C1 control, and invalid UTF-8 byte becomes a visible escape.
fn writeTerminalSafeLine(arena: Allocator, w: *Writer, text: []const u8) !void {
    var safe: std.ArrayList(u8) = .empty;
    try text_utils.appendTerminalSafeText(arena, &safe, text);
    try writeLine(w, safe.items);
}

fn isJsonObject(arena: Allocator, text: []const u8) Allocator.Error!bool {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return value == .object;
}

test "fx mcp call outside a shell command reports it is unavailable" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var out: std.Io.Writer.Allocating = .init(arena_state.allocator());
    var err: std.Io.Writer.Allocating = .init(arena_state.allocator());
    if (wire.commandAccess(.{ .identity = true }) != null) return error.SkipZigTest;
    try std.testing.expectEqual(exit.unavailable, try run(arena_state.allocator(), std.testing.io, &out.writer, &err.writer, .{ .call = .{ .tool = "mcp_s_t", .arguments = null } }));
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
    try std.testing.expect(std.mem.find(u8, err.written(), "no running fx shell command") != null);
    try std.testing.expectEqual(exit.usage, try run(arena_state.allocator(), std.testing.io, &out.writer, &err.writer, .{ .call = .{ .tool = "mcp_s_t", .arguments = "[1]" } }));
    // A lookup outside a shell command is unavailable too.
    try std.testing.expectEqual(exit.unavailable, try run(arena_state.allocator(), std.testing.io, &out.writer, &err.writer, .{ .list = "linear" }));
}

test "a tool error and a denial name the tool as visible escapes, not raw bytes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The name is a word from the command line, so it can hold any byte.
    const asked: wire.Operation = .{ .call = .{ .tool = "mcp_s_\x1b]0;x\x07\x00t", .arguments_json = "{}" } };
    var out: std.Io.Writer.Allocating = .init(arena);
    var err: std.Io.Writer.Allocating = .init(arena);

    try std.testing.expectEqual(exit.denied, try printReply(arena, std.testing.io, &out.writer, &err.writer, asked, .{
        .header = .{ .status = .denied, .bytes = 4 },
        .bytes = "Nope",
    }));
    try std.testing.expectEqual(exit.tool_error, try printReply(arena, std.testing.io, &out.writer, &err.writer, asked, .{
        .header = .{ .status = .tool_error, .bytes = 4 },
        .bytes = "Boom",
    }));
    try std.testing.expectEqualStrings(
        "fx mcp call: mcp_s_\\x1b]0;x\\x07\\x00t did not run. Nope\n" ++
            "fx mcp call: mcp_s_\\x1b]0;x\\x07\\x00t returned an error:\nBoom\n",
        err.written(),
    );
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
}

test "a result too large exits 7 with its words on stderr and nothing on stdout" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const asked: wire.Operation = .{ .call = .{ .tool = "mcp_s_t", .arguments_json = "{}" } };
    var out: std.Io.Writer.Allocating = .init(arena);
    var err: std.Io.Writer.Allocating = .init(arena);
    const words = "mcp_s_t ran and returned more than 16 MiB, over the 16 MiB fx takes from one call; nothing was saved. Ask the tool for less, such as one page.";
    try std.testing.expectEqual(exit.too_large, try printReply(arena, std.testing.io, &out.writer, &err.writer, asked, .{
        .header = .{ .status = .failed, .too_large = true, .bytes = words.len },
        .bytes = words,
    }));
    try std.testing.expectEqualStrings("fx mcp call: " ++ words ++ "\n", err.written());
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
}

/// The replies whose text `printReply` writes to stderr.
const text_statuses = [_]wire.Status{ .tool_error, .failed, .denied, .refused };

/// What `printReply` writes to stderr for a reply of `status` whose text is
/// `text`, after the words that status starts with. Allocates in `arena`.
fn replyLines(arena: Allocator, status: wire.Status, text: []const u8) ![]const u8 {
    const asked: wire.Operation = .{ .call = .{ .tool = "mcp_s_t", .arguments_json = "{}" } };
    var out: std.Io.Writer.Allocating = .init(arena);
    var err: std.Io.Writer.Allocating = .init(arena);
    const code = try printReply(arena, std.testing.io, &out.writer, &err.writer, asked, .{
        .header = .{ .status = status, .bytes = text.len },
        .bytes = text,
    });
    try std.testing.expectEqual(switch (status) {
        .tool_error => exit.tool_error,
        .failed => exit.failed,
        .denied => exit.denied,
        .refused => exit.unavailable,
        .ok => unreachable,
    }, code);
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
    const first_words = switch (status) {
        .tool_error => "fx mcp call: mcp_s_t returned an error:\n",
        .failed, .refused => "fx mcp call: ",
        .denied => "fx mcp call: mcp_s_t did not run. ",
        .ok => unreachable,
    };
    try std.testing.expect(std.mem.startsWith(u8, err.written(), first_words));
    return err.written()[first_words.len..];
}

test "a reply's text keeps its lines and shows every other control byte as a visible escape" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The text can be the MCP server's own, so it can hold any byte. The
    // same table holds for every reply that carries text.
    const cases = [_]struct { name: []const u8, text: []const u8, shown: []const u8 }{
        .{ .name = "a plain line", .text = "Boom", .shown = "Boom\n" },
        .{
            .name = "plain lines and a tab stay as they are",
            .text = "Invalid input: labels require at least one item\n\tretry rejected\n",
            .shown = "Invalid input: labels require at least one item\n\tretry rejected\n",
        },
        .{ .name = "a blank line stays", .text = "one\n\ntwo", .shown = "one\n\ntwo\n" },
        .{ .name = "JSON stays", .text = "{\"issues\":[1,2]}\n", .shown = "{\"issues\":[1,2]}\n" },
        .{
            .name = "valid UTF-8 stays",
            .text = "caf\xc3\xa9 \xe6\x97\xa5\xe6\x9c\xac \xf0\x9f\x91\x8d",
            .shown = "caf\xc3\xa9 \xe6\x97\xa5\xe6\x9c\xac \xf0\x9f\x91\x8d\n",
        },
        .{ .name = "empty text", .text = "", .shown = "\n" },
        .{ .name = "a window title", .text = "x\x1b]0;owned\x07y", .shown = "x\\x1b]0;owned\\x07y\n" },
        .{ .name = "clear screen", .text = "\x1b[2J\x1b[H", .shown = "\\x1b[2J\\x1b[H\n" },
        .{ .name = "bell", .text = "a\x07b", .shown = "a\\x07b\n" },
        .{ .name = "NUL", .text = "a\x00b\x00", .shown = "a\\x00b\\x00\n" },
        .{ .name = "delete", .text = "a\x7fb", .shown = "a\\x7fb\n" },
        .{ .name = "a C1 control sequence introducer", .text = "a\xc2\x9b2Jb", .shown = "a\\u{009b}2Jb\n" },
        .{ .name = "a C1 next line", .text = "a\xc2\x85b", .shown = "a\\u{0085}b\n" },
        .{ .name = "CRLF line ends become line feeds", .text = "one\r\ntwo\r\n", .shown = "one\ntwo\n" },
        .{ .name = "a lone carriage return would overwrite the line", .text = "good\rbad", .shown = "good\\x0dbad\n" },
        .{ .name = "a trailing carriage return", .text = "a\r", .shown = "a\\x0d\n" },
        .{ .name = "a carriage return before a CRLF", .text = "a\r\r\nb", .shown = "a\\x0d\nb\n" },
        .{ .name = "a stray byte", .text = "a\xffb", .shown = "a\\xffb\n" },
        .{ .name = "a cut sequence at the end", .text = "ok\xe2\x82", .shown = "ok\\xe2\\x82\n" },
        .{ .name = "an overlong sequence", .text = "\xc0\xaf", .shown = "\\xc0\\xaf\n" },
        .{ .name = "an encoded surrogate", .text = "\xed\xa0\x80", .shown = "\\xed\\xa0\\x80\n" },
        // fx writes a name it escaped itself with a backslash, which stays.
        .{
            .name = "a name fx escaped stays",
            .text = "No MCP tool named mcp_s_\\x1b]0;x\\x07t is available.",
            .shown = "No MCP tool named mcp_s_\\x1b]0;x\\x07t is available.\n",
        },
    };
    for (text_statuses) |status| for (cases) |case| {
        const shown = try replyLines(arena, status, case.text);
        std.testing.expectEqualStrings(case.shown, shown) catch |failure| {
            std.debug.print("status: {s}, case: {s}\n", .{ @tagName(status), case.name });
            return failure;
        };
        try std.testing.expect(text_utils.isTerminalSafeText(shown));
    };
}

test "a JSON-RPC error's message in a failed reply shows as visible escapes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    // What the bridge sends for a server that answers tools/call with an
    // error whose message holds a window title, a bell, and a clear screen.
    const shown = try replyLines(
        arena_state.allocator(),
        .failed,
        "MCP protocol error -32000: bad\x1b]0;owned\x07\x1b[2Jafter\xc2\x9b31m\x7f\rend",
    );
    try std.testing.expectEqualStrings(
        "MCP protocol error -32000: bad\\x1b]0;owned\\x07\\x1b[2Jafter\\u{009b}31m\\x7f\\x0dend\n",
        shown,
    );
}

test "a very long reply text prints whole, and a long run of escapes expands whole" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plain = try arena.alloc(u8, 1024 * 1024);
    @memset(plain, 'a');
    const run_len = 100_000;
    const escapes = try arena.alloc(u8, run_len);
    @memset(escapes, 0x1b);
    for (text_statuses) |status| {
        const plain_shown = try replyLines(arena, status, plain);
        try std.testing.expectEqual(plain.len + 1, plain_shown.len);
        try std.testing.expectEqualStrings(plain, plain_shown[0..plain.len]);
        try std.testing.expectEqual(@as(u8, '\n'), plain_shown[plain.len]);

        const escapes_shown = try replyLines(arena, status, escapes);
        try std.testing.expectEqual(run_len * 4 + 1, escapes_shown.len);
        for (0..run_len) |index| {
            try std.testing.expectEqualStrings("\\x1b", escapes_shown[index * 4 ..][0..4]);
        }
        try std.testing.expectEqual(@as(u8, '\n'), escapes_shown[run_len * 4]);
    }
}

test "a reply's text reaches stderr terminal-safe whatever bytes the server sends" {
    try std.testing.fuzz({}, fuzzReplyText, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "Invalid input: labels require at least one item\n\tretry rejected\n",
            "x\x1b]0;owned\x07y \xc2\x9b2J \xff \xe2\x82",
            "a\r\r\nb\rc\x00d\x7fe",
        }) ++ @import("fuzz_corpus").mcp_call_error_text.*),
    });
}

test "every saved input of the mcp_call_error_text fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").mcp_call_error_text, mcp_call_error_text_buffer_bytes);
}

/// The most bytes of an input that `fuzzReplyText` reads. A saved input past it
/// reads as empty.
const mcp_call_error_text_buffer_bytes = 4096;

/// Whatever the bytes, the reply's text on stderr holds no control but line
/// breaks and tabs, is valid UTF-8 with no C1 control, ends with one line
/// break, and costs at most four bytes for each byte of the text. Text that
/// is already safe prints as it is. The text's length picks the reply.
fn fuzzReplyText(_: void, smith: *std.testing.Smith) !void {
    var buffer: [mcp_call_error_text_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const text = buffer[0..len];
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const shown = try replyLines(arena_state.allocator(), text_statuses[len % text_statuses.len], text);
    try std.testing.expect(std.mem.endsWith(u8, shown, "\n"));
    try std.testing.expect(text_utils.isTerminalSafeText(shown));
    try std.testing.expect(shown.len <= text.len * 4 + 1);
    if (text_utils.isTerminalSafeText(text)) {
        const ends_with_line = std.mem.endsWith(u8, text, "\n");
        try std.testing.expectEqual(text.len + @intFromBool(!ends_with_line), shown.len);
        try std.testing.expectEqualStrings(text, shown[0..text.len]);
    }
}

test "a shape summary of one item names sizes, keys, and types, not values" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const summary = try shapeSummary(arena,
        \\{"issues":[{"id":"LABS-1202","title":"ZQX secret","labels":["bug"],"priority":{"value":1,"name":"Urgent"}}],"hasNextPage":false}
    );
    try std.testing.expectEqualStrings("wrote 128 bytes of JSON: {issues: [1 × {id, title, labels, priority}], hasNextPage: boolean}", summary);
    for ([_][]const u8{ "LABS-1202", "ZQX", "bug", "Urgent" }) |value| try std.testing.expect(std.mem.find(u8, summary, value) == null);
    try std.testing.expectEqualStrings("wrote 12 bytes of text in 2 lines", try shapeSummary(arena, "first\nsecond"));
    try std.testing.expectEqualStrings("wrote 0 bytes", try shapeSummary(arena, ""));
}

test "a shape summary shows the values of repeated short text fields only" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const summary = try shapeSummary(arena,
        \\[{"id":"A-1","state":"open","title":"ZQX one","tag":"\u001b[31m"},{"id":"A-2","state":"done","title":"ZQX two","tag":"\u001b[31m"},{"id":"A-3","state":"open","title":"ZQX three","tag":null}]
    );
    try std.testing.expectEqualStrings(
        \\wrote 190 bytes of JSON: [3 × {id: string, state: "open"|"done", title: string, tag: "\u001b[31m"}]
    , summary);
    try std.testing.expect(std.mem.findScalar(u8, summary, 0x1b) == null);
    for ([_][]const u8{ "A-1", "ZQX" }) |value| try std.testing.expect(std.mem.find(u8, summary, value) == null);
}

test "a shape summary stays bounded on deep, wide, and odd input" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Within the 128-level limit, so the walk itself caps the summary at a few levels.
    const depth = 100;
    const deep = try arena.alloc(u8, depth * 2);
    @memset(deep[0..depth], '[');
    @memset(deep[depth..], ']');
    const deep_summary = try shapeSummary(arena, deep);
    try std.testing.expect(std.mem.endsWith(u8, deep_summary, "[1 × …]]]]]]]]"));

    var wide: std.Io.Writer.Allocating = .init(arena);
    try wide.writer.writeAll("{");
    for (0..400) |index| try wide.writer.print("{s}\"field_é_{d}\":{d}", .{ if (index > 0) "," else "", index, index });
    try wide.writer.writeAll("}");
    const wide_summary = try shapeSummary(arena, wide.written());
    try std.testing.expect(std.mem.endsWith(u8, wide_summary, "…"));
    try std.testing.expect(wide_summary.len < max_summary_chars + 64);
    try std.testing.expect(std.unicode.utf8ValidateSlice(wide_summary));

    const odd_summary = try shapeSummary(arena,
        \\[{"a\u001bb":"x","c,d":"y"},{"a\u001bb":"x","c,d":"y"}]
    );
    try std.testing.expectEqualStrings(
        \\wrote 55 bytes of JSON: [2 × {"a\u001bb": "x", "c,d": "y"}]
    , odd_summary);
    try std.testing.expect(std.mem.findScalar(u8, odd_summary, 0x1b) == null);
}

/// Arguments nested `levels` deep, as the user types them.
fn nestedArguments(comptime levels: usize) []const u8 {
    return text_utils.repeat("{\"a\":", levels - 1) ++ "{}" ++ text_utils.repeat("}", levels - 1);
}

test "fx mcp call refuses arguments nested 129 levels, says why, and runs nothing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    var err: std.Io.Writer.Allocating = .init(arena);
    try std.testing.expectEqual(exit.usage, try run(arena, std.testing.io, &out.writer, &err.writer, .{ .call = .{
        .tool = "mcp_s_t",
        .arguments = nestedArguments(129),
    } }));
    try std.testing.expectEqualStrings("fx mcp call: the arguments nest deeper than 128 levels.\n", err.written());
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
}

test "fx mcp call reads arguments nested 128 levels" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var err: std.Io.Writer.Allocating = .init(arena);
    const arguments = nestedArguments(128);
    try std.testing.expectEqualStrings(arguments, (try readArguments(arena, &err.writer, arguments)).?);
    try std.testing.expectEqualStrings("", err.written());
}

test "a shape summary of a million nested arrays says so, parses nothing, and allocates under 64 KiB" {
    const levels = 1_000_000;
    const bytes = try std.testing.allocator.alloc(u8, levels * 2);
    defer std.testing.allocator.free(bytes);
    @memset(bytes[0..levels], '[');
    @memset(bytes[levels..], ']');
    var counting: testing_allocator.Counting = .{};
    var arena_state = std.heap.ArenaAllocator.init(counting.allocator());
    defer arena_state.deinit();
    const summary = try shapeSummary(arena_state.allocator(), bytes);
    try std.testing.expectEqualStrings("wrote 2000000 bytes, nested more than 128 levels deep", summary);
    try std.testing.expect(counting.requested_bytes < 64 * 1024);
}

/// A bridge's private directory for a test: its socket path and its live file path.
const TestBridgeDir = struct {
    dir: []u8,
    socket: []u8,
    live: []u8,

    fn make(io: std.Io) !TestBridgeDir {
        // A short path: a socket path has at most 104 bytes on macOS.
        var suffix: [8]u8 = undefined;
        io.random(&suffix);
        const dir = try std.testing.allocator.print("/tmp/fxmc-{s}", .{std.fmt.bytesToHex(suffix, .lower)});
        errdefer std.testing.allocator.free(dir);
        try std.Io.Dir.cwd().createDir(io, dir, .fromMode(0o700));
        const socket = try std.testing.allocator.print("{s}/s", .{dir});
        errdefer std.testing.allocator.free(socket);
        const live = try std.testing.allocator.print("{s}/{s}", .{ dir, wire.live_file });
        return .{ .dir = dir, .socket = socket, .live = live };
    }

    fn remove(self: TestBridgeDir, io: std.Io) void {
        // Ignored: a directory left in /tmp does no harm.
        std.Io.Dir.cwd().deleteTree(io, self.dir) catch {};
        std.testing.allocator.free(self.live);
        std.testing.allocator.free(self.socket);
        std.testing.allocator.free(self.dir);
    }
};

test "a socket that a killed fx left behind fails at once as unavailable, not busy after the wait" {
    const io = std.testing.io;
    const paths = try TestBridgeDir.make(io);
    defer paths.remove(io);
    // What a killed fx leaves: its socket file with no listener, and its live file with no lock on it.
    {
        const address = try std.Io.net.UnixAddress.init(paths.socket);
        var listener = try address.listen(io, .{});
        listener.deinit(io);
    }
    (try std.Io.Dir.cwd().createFile(io, paths.live, .{})).close(io);

    const started_ms = io_mod.awakeMilliTimestamp();
    try std.testing.expectError(error.ConnectionRefused, connect(io, paths.socket, 5_000));
    try std.testing.expect(io_mod.awakeMilliTimestamp() - started_ms < 1_000);
}

test "the live file counts only as a regular file read through no link, so a link or a FIFO in its place counts as running, at once" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;
    const fifo_c = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };
    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();
    const paths = try TestBridgeDir.make(io);
    defer paths.remove(io);
    // No live file: the fx that made the socket stopped cleanly.
    try std.testing.expect(!bridgeRuns(io, paths.socket));
    // A live file no one locks: that fx was killed.
    (try cwd.createFile(io, paths.live, .{})).close(io);
    try std.testing.expect(!bridgeRuns(io, paths.socket));
    // Locked: that fx runs.
    {
        const held = try cwd.openFile(io, paths.live, .{ .lock = .exclusive });
        defer held.close(io);
        try std.testing.expect(bridgeRuns(io, paths.socket));
    }
    try cwd.deleteFile(io, paths.live);

    // No fx makes a link there, so it cannot tell, though the file it names has no lock.
    const target = try std.testing.allocator.print("{s}/target", .{paths.dir});
    defer std.testing.allocator.free(target);
    (try cwd.createFile(io, target, .{})).close(io);
    try cwd.symLink(io, target, paths.live, .{});
    try std.testing.expect(bridgeRuns(io, paths.socket));
    try cwd.deleteFile(io, paths.live);

    // A bridge's own live file has one name, so a second name of a file that
    // no fx locks cannot tell either, as the socket sweep counts it.
    try cwd.hardLink(target, cwd, paths.live, io, .{});
    try std.testing.expect(bridgeRuns(io, paths.socket));
    try cwd.deleteFile(io, paths.live);

    // No process writes the FIFO, so an open that reads it would never return.
    const fifo = try std.testing.allocator.dupeSentinel(u8, paths.live, 0);
    defer std.testing.allocator.free(fifo);
    try std.testing.expectEqual(@as(c_int, 0), fifo_c.mkfifo(fifo, 0o600));
    try std.testing.expect(bridgeRuns(io, paths.socket));
}

test "where a full listen queue refuses a connection, the client connects again until there is room, or fails busy" {
    if (comptime !full_queue_refuses) return error.SkipZigTest;
    const io = std.testing.io;
    const paths = try TestBridgeDir.make(io);
    defer paths.remove(io);
    // The fx that listens runs: it holds the lock on its live file.
    const live = try std.Io.Dir.cwd().createFile(io, paths.live, .{ .lock = .exclusive });
    defer live.close(io);
    const address = try std.Io.net.UnixAddress.init(paths.socket);
    var listener = try address.listen(io, .{ .kernel_backlog = 1 });
    defer listener.deinit(io);
    // Fill the queue with connections the listener never accepts.
    var queued: [8]?std.Io.net.Stream = @splat(null);
    defer for (queued) |stream| if (stream) |value| value.close(io);
    for (&queued) |*slot| slot.* = address.connect(io) catch break;
    try std.testing.expectError(error.ConnectionRefused, address.connect(io));

    // Full for the whole wait: busy.
    try std.testing.expectError(error.FxBusy, connect(io, paths.socket, 100));

    // Room comes while it waits: it connects.
    const Accepter = struct {
        fn run(server: *std.Io.net.Server) void {
            // Room comes only after the client was refused: the delay is the scenario,
            // since nothing announces a refused connect.
            io_mod.sleep(150 * std.time.ns_per_ms);
            const stream = server.accept(std.testing.io) catch return;
            stream.close(std.testing.io);
        }
    };
    const accepter = try std.Thread.spawn(.{}, Accepter.run, .{&listener});
    defer accepter.join();
    const stream = try connect(io, paths.socket, 5_000);
    stream.close(io);
}
