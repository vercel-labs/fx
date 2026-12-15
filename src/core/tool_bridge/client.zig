//! The socket round trip of a bridge client: connect to the session's bridge,
//! send one request line, and read the reply's header and its bytes. `fx mcp
//! call` (src/core/mcp_host/mcp_call_client.zig) and `fx tool` both use it, so
//! they share one exit-code table, one connect with a room wait, and one way to
//! write a reply's text.
const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const capability_mod = @import("capability.zig");
const mcp_call = @import("core.zig");
const wire = @import("wire.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// What `fx mcp call` exits with, and `fx tool` too.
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

/// Encodes one request line into `arena` and checks `wire.max_request_bytes`,
/// so a caller can refuse an oversized request before any socket connection.
pub fn encodeRequest(
    arena: Allocator,
    token: mcp_call.Token,
    operation: wire.Operation,
) error{ RequestTooLarge, OutOfMemory }![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    wire.writeRequest(&out.writer, token, operation) catch return error.OutOfMemory;
    const line = out.written();
    if (line.len > wire.max_request_bytes) return error.RequestTooLarge;
    return line;
}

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

/// The exit code of a refused request: busy, a request the bridge could not
/// read, or any other refusal, which means nothing can reach fx.
pub fn refusalExit(reason: ?wire.Reason) u8 {
    return if (reason == .busy) exit.busy else if (reason == .malformed or reason == .too_large) exit.usage else exit.unavailable;
}

/// Writes `text` as one line, with every control byte that is not a line break
/// or a tab shown as a visible escape. The text can be an MCP server's own, or a
/// command's, so it must not act on a terminal. A line end is added only when the
/// text lacks one.
pub fn writeSafeLine(arena: Allocator, w: *Writer, text: []const u8) !void {
    var safe: std.ArrayList(u8) = .empty;
    try text_utils.appendTerminalSafeText(arena, &safe, text);
    try w.writeAll(safe.items);
    if (!std.mem.endsWith(u8, safe.items, "\n")) try w.writeByte('\n');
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

test "encodeRequest rejects an encoded request over max_request_bytes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const token: mcp_call.Token = @splat(0x22);
    const quotes = try arena.alloc(u8, 700_000);
    @memset(quotes, '"');
    const operation: wire.Operation = .{ .write = .{ .path = "/tmp/quotes.txt", .content = quotes } };

    try std.testing.expectError(error.RequestTooLarge, encodeRequest(arena, token, operation));
}

/// A bridge's private directory for a test: its socket path and its live file path.
const TestBridgeDir = struct {
    dir: []const u8,
    socket: []const u8,
    live: []const u8,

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
