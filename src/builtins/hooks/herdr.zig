//! Best-effort lifecycle reporter for the herdr agent multiplexer.
//!
//! The main loop keeps one request in flight. Each pass checks for a reply
//! without waiting, so reports stay ordered without a dedicated thread.

const std = @import("std");
const io_mod = @import("../../core/shared/io.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const net_connect = @import("../../core/shared/net_connect.zig");
const poll_once = @import("../../core/shared/poll_once.zig");
const signal_storm = @import("../../core/shared/testing_signal_storm.zig");
const host_target = @import("../../core/hosts/target.zig");
const jsonrpc = @import("../../acp/jsonrpc.zig");

pub const State = enum { idle, working, blocked };

// herdr protocol limits custom status to 32 bytes.
const custom_status_max = 32;
const response_wait_ms: i64 = 250;
const close_budget_ms: i64 = 10;
const max_line_bytes = 1024;
// Four startup reports and room for a burst of state transitions.
const queue_capacity = 8;

// Third-party reporters use the `custom:` source prefix.
const source = "custom:fx";
const agent_name = "fx";

const Request = union(enum) {
    report: struct { state: State, custom_status: ?[]const u8 },
    session: []const u8,
    /// null clears the pane label.
    pane_rename: ?[]const u8,
    /// null clears the agent name.
    agent_rename: ?[]const u8,
    clear_authority,
};

/// The last state reported and its status, so a caller that reports on every
/// main-loop pass sends only changes.
pub const LastReport = struct {
    state: ?State = null,
    status_buf: [custom_status_max]u8 = undefined,
    status_len: ?usize = null,

    /// Records `state` and `status`, clamping `status` to `status_buf.len`, and
    /// returns whether they differ from the last record.
    pub fn changed(self: *LastReport, state: State, status: ?[]const u8) bool {
        const last_status: ?[]const u8 = if (self.status_len) |len| self.status_buf[0..len] else null;
        const clamped: ?[]const u8 = if (status) |value| value[0..@min(value.len, self.status_buf.len)] else null;
        const same_status = if (clamped) |value|
            last_status != null and std.mem.eql(u8, value, last_status.?)
        else
            last_status == null;
        if (self.state == state and same_status) return false;
        self.state = state;
        if (clamped) |value| {
            const n = @min(value.len, self.status_buf.len);
            @memcpy(self.status_buf[0..n], value[0..n]);
            self.status_len = n;
        } else self.status_len = null;
        return true;
    }
};

const Line = struct {
    bytes: []const u8,
    kind: std.meta.Tag(Request),
};

const Reply = struct {
    fd: std.posix.fd_t,
    deadline_ms: i64,
};

const Sender = struct {
    alloc: std.mem.Allocator,
    path: []const u8,
    storage: [queue_capacity]Line = undefined,
    queue: std.ArrayList(Line) = undefined,
    reply: ?Reply = null,

    fn start(alloc: std.mem.Allocator, path: []const u8) !*Sender {
        const self = try alloc.create(Sender);
        self.* = .{ .alloc = alloc, .path = path };
        self.queue = .initBuffer(&self.storage);
        return self;
    }

    fn enqueue(self: *Sender, line: Line) !void {
        if (self.queue.items.len == queue_capacity) return error.QueueFull;
        const bytes = try self.alloc.dupe(u8, line.bytes);
        self.queue.appendAssumeCapacity(.{ .bytes = bytes, .kind = line.kind });
    }

    fn advance(self: *Sender) void {
        if (self.reply) |reply| {
            if (io_mod.awakeMilliTimestamp() < reply.deadline_ms and !responseFinished(reply.fd)) return;
            std.Io.Threaded.closeFd(reply.fd);
            self.reply = null;
        }
        if (self.queue.items.len == 0) return;
        const line = self.queue.orderedRemove(0);
        defer self.alloc.free(line.bytes);
        const fd = self.transmit(line) orelse return;
        self.reply = .{ .fd = fd, .deadline_ms = io_mod.awakeMilliTimestamp() + response_wait_ms };
    }

    fn stop(self: *Sender, deadline_ms: i64) void {
        if (self.reply) |reply| {
            drainResponse(reply.fd, @min(deadline_ms, reply.deadline_ms));
            std.Io.Threaded.closeFd(reply.fd);
            self.reply = null;
        }
        if (self.queue.items.len > 0) {
            debug_trace.logf("herdr", "dropped {d} queued reports: closing", .{self.queue.items.len});
            for (self.queue.items) |line| self.alloc.free(line.bytes);
            self.queue.clearRetainingCapacity();
        }
    }

    /// The caller owns the socket until the reply or deadline.
    fn transmit(self: *Sender, line: Line) ?std.posix.fd_t {
        const fd = net_connect.tryConnectUnix(self.path) catch |err| {
            debug_trace.logf("herdr", "send failed kind={s} err={s}", .{ @tagName(line.kind), @errorName(err) });
            return null;
        };
        // Never retry a partial line. Closing this socket discards the incomplete request.
        const sent = std.c.send(fd, line.bytes.ptr, line.bytes.len, std.posix.MSG.NOSIGNAL);
        if (sent != line.bytes.len) {
            std.Io.Threaded.closeFd(fd);
            debug_trace.logf("herdr", "send failed kind={s} err=WriteFailed", .{@tagName(line.kind)});
            return null;
        }
        debug_trace.logf("herdr", "sent {s}", .{@tagName(line.kind)});
        return fd;
    }
};

pub const Client = struct {
    enabled: bool = false,
    alloc: ?std.mem.Allocator = null,
    socket_path: []u8 = &.{},
    pane_id: []u8 = &.{},
    sender: ?*Sender = null,
    next_id: u64 = 1,
    last_report: LastReport = .{},

    pub fn shouldEnable(
        fx_herdr: ?[]const u8,
        socket_path: ?[]const u8,
        pane_id: ?[]const u8,
    ) bool {
        if (fx_herdr) |val| {
            if (std.mem.eql(u8, val, "0") or std.ascii.eqlIgnoreCase(val, "false"))
                return false;
        }
        const path = socket_path orelse return false;
        const pane = pane_id orelse return false;
        return path.len > 0 and pane.len > 0;
    }

    pub fn initFromEnv(self: *Client, alloc: std.mem.Allocator) void {
        if (comptime host_target.is_wasm) return;
        const socket_path = io_mod.getenv("HERDR_SOCKET_PATH");
        const pane_id = io_mod.getenv("HERDR_PANE_ID");
        if (!shouldEnable(io_mod.getenv("FX_HERDR"), socket_path, pane_id)) {
            debug_trace.logf("herdr", "disabled socket={s} pane={s} fx_herdr={s}", .{
                socket_path orelse "(unset)",
                pane_id orelse "(unset)",
                io_mod.getenv("FX_HERDR") orelse "(unset)",
            });
            return;
        }

        const path_copy = alloc.dupe(u8, socket_path.?) catch return;
        const pane_copy = alloc.dupe(u8, pane_id.?) catch {
            alloc.free(path_copy);
            return;
        };
        self.sender = Sender.start(alloc, path_copy) catch |err| {
            debug_trace.logf("herdr", "disabled sender err={s}", .{@errorName(err)});
            alloc.free(path_copy);
            alloc.free(pane_copy);
            return;
        };
        self.alloc = alloc;
        self.socket_path = path_copy;
        self.pane_id = pane_copy;
        self.enabled = true;
        debug_trace.logf("herdr", "enabled socket={s} pane_id={s}", .{ path_copy, pane_copy });
    }

    pub fn deinit(self: *Client) void {
        if (comptime host_target.is_wasm) return;
        const sender = self.sender orelse return;
        const alloc = self.alloc.?;
        const deadline_ms = io_mod.awakeMilliTimestamp() + close_budget_ms;
        sender.stop(deadline_ms);
        self.release(deadline_ms);
        alloc.destroy(sender);
        alloc.free(self.socket_path);
        alloc.free(self.pane_id);
        self.* = .{};
    }

    /// Report a semantic lifecycle state. `custom_status` is a short (<=32 byte)
    /// activity label shown in herdr's UI; pass null to omit it.
    pub fn reportState(self: *Client, state: State, custom_status: ?[]const u8) void {
        self.sendReport(state, clampStatus(custom_status), false);
    }

    /// Like `reportState`, but sends nothing when `state` and `custom_status`
    /// match the last report. A report that fails to send still counts, so
    /// a caller on every main-loop pass does not retry an absent herdr.
    pub fn reportStateIfChanged(self: *Client, state: State, custom_status: ?[]const u8) void {
        self.sendReport(state, clampStatus(custom_status), true);
    }

    fn sendReport(self: *Client, state: State, status: ?[]const u8, only_changes: bool) void {
        if (comptime host_target.is_wasm) return;
        if (!self.enabled) return;
        var next = self.last_report;
        if (!next.changed(state, status) and only_changes) return;
        if (self.post(.{ .report = .{ .state = state, .custom_status = status } })) self.last_report = next;
    }

    /// Report fx's session id so herdr can associate the pane with a resumable
    /// session. Does not affect herdr's semantic state.
    pub fn reportSession(self: *Client, session_id: []const u8) void {
        if (session_id.len == 0) return;
        _ = self.post(.{ .session = session_id });
    }

    /// Name the pane/agent so herdr lists fx even while idle. Best-effort;
    /// called once at startup after the first state report.
    pub fn announce(self: *Client) void {
        _ = self.post(.{ .pane_rename = agent_name });
        _ = self.post(.{ .agent_rename = agent_name });
    }

    pub fn hasQueuedReports(self: *const Client) bool {
        const sender = self.sender orelse return false;
        return sender.queue.items.len > 0;
    }

    pub fn advance(self: *Client) void {
        if (comptime host_target.is_wasm) return;
        if (self.sender) |sender| sender.advance();
    }

    fn release(self: *Client, deadline_ms: i64) void {
        var buffer: [max_line_bytes]u8 = undefined;
        for ([_]Request{ .{ .agent_rename = null }, .clear_authority, .{ .pane_rename = null } }) |request| {
            const line = self.encode(request, &buffer) catch continue;
            const fd = self.sender.?.transmit(line) orelse continue;
            defer std.Io.Threaded.closeFd(fd);
            drainResponse(fd, deadline_ms);
        }
    }

    fn post(self: *Client, request: Request) bool {
        const sender = self.sender orelse return false;
        var buffer: [max_line_bytes]u8 = undefined;
        const line = self.encode(request, &buffer) catch return true;
        sender.enqueue(line) catch |err| {
            debug_trace.logf("herdr", "dropped {s}: {s}", .{ @tagName(request), if (err == error.QueueFull) "queue full" else @errorName(err) });
            return false;
        };
        return true;
    }

    /// The returned line borrows buffer until enqueue copies it or release writes it.
    fn encode(self: *Client, request: Request, buffer: *[max_line_bytes]u8) !Line {
        errdefer debug_trace.logf("herdr", "dropped {s}: line too long", .{@tagName(request)});
        var writer: std.Io.Writer = .fixed(buffer);
        const w = &writer;
        const id = self.next_id;
        self.next_id += 1;
        switch (request) {
            .report => |r| try writeReportAgent(w, id, self.pane_id, r.state, r.custom_status),
            .session => |session_id| try writeReportAgentSession(w, id, self.pane_id, session_id),
            .pane_rename => |label| try writeRename(w, id, "pane.rename", "pane_id", self.pane_id, "label", label),
            .agent_rename => |name| try writeRename(w, id, "agent.rename", "target", self.pane_id, "name", name),
            .clear_authority => try writeClearAuthority(w, id, self.pane_id),
        }
        return .{ .bytes = w.buffered(), .kind = request };
    }
};

fn clampStatus(custom_status: ?[]const u8) ?[]const u8 {
    const status = custom_status orelse return null;
    if (status.len == 0) return null;
    return status[0..@min(status.len, custom_status_max)];
}

/// Read at most one chunk per pass, even when the peer streams without a newline.
fn responseFinished(fd: std.posix.fd_t) bool {
    var buffer: [512]u8 = undefined;
    const count = std.c.recv(fd, &buffer, buffer.len, std.posix.MSG.DONTWAIT);
    if (count < 0) return switch (std.posix.errno(count)) {
        .INTR, .AGAIN => false,
        else => true,
    };
    return count == 0 or std.mem.findScalar(u8, buffer[0..@intCast(count)], '\n') != null;
}

/// Only shutdown waits. The in-flight report and all three cleanup requests share one deadline.
fn drainResponse(socket: std.posix.socket_t, deadline_ms: i64) void {
    while (true) {
        const remaining = deadline_ms - io_mod.awakeMilliTimestamp();
        if (remaining <= 0) return;
        var fds = [_]std.posix.pollfd{.{ .fd = socket, .events = std.posix.POLL.IN, .revents = 0 }};
        switch (poll_once.pollOnce(&fds, remaining) catch return) {
            .interrupted => continue,
            .timed_out => return,
            .ready => if (responseFinished(socket)) return,
        }
    }
}

/// herdr's JSON-RPC requires the request id to be a string, not a number.
fn writeId(w: *std.Io.Writer, id: u64) !void {
    try w.writeAll("{\"id\":\"");
    try w.print("{d}", .{id});
    try w.writeAll("\"");
}

fn writeReportAgent(
    w: *std.Io.Writer,
    id: u64,
    pane_id: []const u8,
    state: State,
    custom_status: ?[]const u8,
) !void {
    try writeId(w, id);
    try w.writeAll(",\"method\":\"pane.report_agent\",\"params\":{\"pane_id\":");
    try jsonrpc.writeJsonStr(pane_id, w);
    try w.writeAll(",\"source\":");
    try jsonrpc.writeJsonStr(source, w);
    try w.writeAll(",\"agent\":");
    try jsonrpc.writeJsonStr(agent_name, w);
    try w.writeAll(",\"state\":");
    try jsonrpc.writeJsonStr(@tagName(state), w);
    if (custom_status) |status| {
        try w.writeAll(",\"custom_status\":");
        try jsonrpc.writeJsonStr(status, w);
    }
    try w.writeAll("}}\n");
}

fn writeReportAgentSession(
    w: *std.Io.Writer,
    id: u64,
    pane_id: []const u8,
    session_id: []const u8,
) !void {
    try writeId(w, id);
    try w.writeAll(",\"method\":\"pane.report_agent_session\",\"params\":{\"pane_id\":");
    try jsonrpc.writeJsonStr(pane_id, w);
    try w.writeAll(",\"source\":");
    try jsonrpc.writeJsonStr(source, w);
    try w.writeAll(",\"agent\":");
    try jsonrpc.writeJsonStr(agent_name, w);
    try w.writeAll(",\"agent_session_id\":");
    try jsonrpc.writeJsonStr(session_id, w);
    try w.writeAll("}}\n");
}

fn writeRename(
    w: *std.Io.Writer,
    id: u64,
    method: []const u8,
    target_key: []const u8,
    target: []const u8,
    value_key: []const u8,
    value: ?[]const u8,
) !void {
    try writeId(w, id);
    try w.writeAll(",\"method\":");
    try jsonrpc.writeJsonStr(method, w);
    try w.writeAll(",\"params\":{");
    try jsonrpc.writeJsonStr(target_key, w);
    try w.writeAll(":");
    try jsonrpc.writeJsonStr(target, w);
    try w.writeAll(",");
    try jsonrpc.writeJsonStr(value_key, w);
    try w.writeAll(":");
    if (value) |v| try jsonrpc.writeJsonStr(v, w) else try w.writeAll("null");
    try w.writeAll("}}\n");
}

fn writeClearAuthority(w: *std.Io.Writer, id: u64, pane_id: []const u8) !void {
    try writeId(w, id);
    try w.writeAll(",\"method\":\"pane.clear_agent_authority\",\"params\":{\"pane_id\":");
    try jsonrpc.writeJsonStr(pane_id, w);
    try w.writeAll(",\"source\":");
    try jsonrpc.writeJsonStr(source, w);
    try w.writeAll("}}\n");
}

test "waiting for herdr's reply ends at its line, at a close, or at the deadline" {
    if (comptime host_target.is_wasm) return;
    var handles: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &handles) != 0) return error.SocketPairFailed;
    defer _ = std.c.close(handles[0]);
    const peer: std.Io.File = .{ .handle = handles[1], .flags = .{ .nonblocking = false } };

    // A reply that has arrived ends the wait at once.
    try peer.writeStreamingAll(io_mod.getIo(), "{\"id\":\"1\",\"result\":{}}\n");
    var started = io_mod.milliTimestamp();
    drainResponse(handles[0], io_mod.awakeMilliTimestamp() + response_wait_ms);
    try std.testing.expect(io_mod.milliTimestamp() - started < response_wait_ms);

    // A herdr that never answers costs the deadline, and returns.
    started = io_mod.milliTimestamp();
    drainResponse(handles[0], io_mod.awakeMilliTimestamp() + response_wait_ms);
    try std.testing.expect(io_mod.milliTimestamp() - started >= response_wait_ms - 10);

    // A herdr that hangs up ends it too.
    _ = std.c.close(handles[1]);
    started = io_mod.milliTimestamp();
    drainResponse(handles[0], io_mod.awakeMilliTimestamp() + response_wait_ms);
    try std.testing.expect(io_mod.milliTimestamp() - started < response_wait_ms);
}

test "waiting for herdr's reply keeps its deadline while signals interrupt it" {
    if (comptime host_target.is_wasm) return;
    var handles: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &handles) != 0) return error.SocketPairFailed;
    defer for (handles) |fd| {
        _ = std.c.close(fd);
    };

    var storm: signal_storm.Storm = .{};
    try storm.start();
    defer storm.stop();
    const started_ms = io_mod.milliTimestamp();
    drainResponse(handles[0], io_mod.awakeMilliTimestamp() + response_wait_ms);
    const elapsed_ms = io_mod.milliTimestamp() - started_ms;
    std.testing.expect(elapsed_ms < 1_000) catch |err| {
        std.debug.print("the reply wait took {d} ms against its {d} ms deadline\n", .{ elapsed_ms, response_wait_ms });
        return err;
    };
}

test "Herdr keeps the socket across loop passes until the reply ends or expires" {
    if (comptime host_target.is_wasm) return;
    const sender = try Sender.start(std.testing.allocator, "unused");
    defer std.testing.allocator.destroy(sender);
    defer sender.stop(0);
    for ([_]bool{ false, true }) |expire| {
        var handles: [2]std.posix.fd_t = undefined;
        if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &handles) != 0) return error.SocketPairFailed;
        defer _ = std.c.close(handles[1]);
        sender.reply = .{ .fd = handles[0], .deadline_ms = std.math.maxInt(i64) };
        sender.advance();
        try std.testing.expect(sender.reply != null);
        const peer: std.Io.File = .{ .handle = handles[1], .flags = .{ .nonblocking = false } };
        try peer.writeStreamingAll(io_mod.getIo(), "{}");
        sender.advance();
        try std.testing.expect(sender.reply != null);
        if (expire) {
            sender.reply.?.deadline_ms = 0;
        } else {
            try peer.writeStreamingAll(io_mod.getIo(), "\n");
        }
        sender.advance();
        try std.testing.expect(sender.reply == null);
    }
}

test "Herdr startup needs no background task" {
    if (comptime host_target.is_wasm) return;
    const io = io_mod.getIo();
    var vtable = io.vtable.*;
    vtable.concurrent = std.Io.failingConcurrent;
    const previous = io_mod.replaceIoForTest(.{ .userdata = io.userdata, .vtable = &vtable });
    defer io_mod.restoreIoForTest(previous);
    const sender = try Sender.start(std.testing.allocator, "unused");
    defer std.testing.allocator.destroy(sender);
    defer sender.stop(0);
}

test "Herdr startup fits the sender and its four reports in 2 KiB" {
    if (comptime host_target.is_wasm) return;
    var memory: [2048]u8 = undefined;
    var bounded = std.heap.FixedBufferAllocator.init(&memory);
    const alloc = bounded.allocator();
    const sender = try Sender.start(alloc, "unused");
    defer alloc.destroy(sender);
    defer sender.stop(0);
    var pane = "w1:p1".*;
    var client = Client{ .enabled = true, .alloc = alloc, .sender = sender, .pane_id = &pane };
    client.reportSession("saved-session");
    client.reportState(.idle, null);
    client.announce();
    try std.testing.expectEqual(@as(u64, 5), client.next_id);
    try std.testing.expectEqual(@as(usize, 4), sender.queue.items.len);
}

test "a full Herdr queue preserves earlier reports and admits the latest state once space returns" {
    const sender = try Sender.start(std.testing.allocator, "unused");
    defer std.testing.allocator.destroy(sender);
    defer sender.stop(0);
    var client = Client{ .enabled = true, .sender = sender };
    var id = "saved-session".*;
    client.reportSession(&id);
    @memset(&id, 'x');
    for (1..queue_capacity) |_| client.reportState(.working, null);
    client.reportStateIfChanged(.idle, null);
    try std.testing.expectEqual(State.working, client.last_report.state.?);
    const first = sender.queue.orderedRemove(0);
    defer std.testing.allocator.free(first.bytes);
    try std.testing.expect(std.mem.find(u8, first.bytes, "saved-session") != null);
    client.reportStateIfChanged(.idle, null);
    try std.testing.expectEqual(queue_capacity, sender.queue.items.len);
    try std.testing.expectEqual(State.idle, client.last_report.state.?);
    for (1..queue_capacity) |_| {
        const line = sender.queue.orderedRemove(0);
        defer std.testing.allocator.free(line.bytes);
        try std.testing.expect(std.mem.find(u8, line.bytes, "working") != null);
    }
    const last = sender.queue.orderedRemove(0);
    defer std.testing.allocator.free(last.bytes);
    try std.testing.expect(std.mem.find(u8, last.bytes, "idle") != null);
}

test "a Herdr report one byte past the line limit is dropped once and not retried on later passes" {
    if (comptime host_target.is_wasm) return;
    const sender = try Sender.start(std.testing.allocator, "unused");
    defer std.testing.allocator.destroy(sender);
    defer sender.stop(0);
    var empty_pane_line: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer empty_pane_line.deinit();
    try writeReportAgent(&empty_pane_line.writer, 1, "", .working, null);
    const fitting_pane_len = max_line_bytes - empty_pane_line.written().len;
    var pane: [max_line_bytes]u8 = @splat('p');

    var client = Client{ .enabled = true, .sender = sender, .pane_id = pane[0 .. fitting_pane_len + 1] };
    client.reportStateIfChanged(.working, null);
    try std.testing.expectEqual(@as(usize, 0), sender.queue.items.len);
    try std.testing.expectEqual(@as(?State, .working), client.last_report.state);
    const id_after_drop = client.next_id;
    client.reportStateIfChanged(.working, null);
    try std.testing.expectEqual(id_after_drop, client.next_id);

    client.pane_id = pane[0..fitting_pane_len];
    client.reportState(.working, null);
    try std.testing.expectEqual(@as(usize, 1), sender.queue.items.len);
    try std.testing.expectEqual(@as(usize, max_line_bytes), sender.queue.items[0].bytes.len);

    client.pane_id = pane[0..1];
    client.reportSession(&pane);
    try std.testing.expectEqual(@as(usize, 1), sender.queue.items.len);
    client.reportStateIfChanged(.idle, null);
    try std.testing.expectEqual(@as(usize, 2), sender.queue.items.len);
}

test "shouldEnable requires both socket path and pane id" {
    try std.testing.expect(Client.shouldEnable(null, "/tmp/herdr.sock", "w1:p1"));
    try std.testing.expect(!Client.shouldEnable(null, null, "w1:p1"));
    try std.testing.expect(!Client.shouldEnable(null, "/tmp/herdr.sock", null));
    try std.testing.expect(!Client.shouldEnable(null, "", "w1:p1"));
    try std.testing.expect(!Client.shouldEnable(null, "/tmp/herdr.sock", ""));
}

test "shouldEnable honors FX_HERDR opt-out" {
    try std.testing.expect(!Client.shouldEnable("0", "/tmp/herdr.sock", "w1:p1"));
    try std.testing.expect(!Client.shouldEnable("false", "/tmp/herdr.sock", "w1:p1"));
    try std.testing.expect(!Client.shouldEnable("FALSE", "/tmp/herdr.sock", "w1:p1"));
    try std.testing.expect(Client.shouldEnable("1", "/tmp/herdr.sock", "w1:p1"));
}

test "report_agent serializes a single newline-delimited json line" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeReportAgent(&out.writer, 7, "w1:p1", .working, "editing");
    try std.testing.expectEqualStrings(
        "{\"id\":\"7\",\"method\":\"pane.report_agent\",\"params\":{\"pane_id\":\"w1:p1\"," ++
            "\"source\":\"custom:fx\",\"agent\":\"fx\",\"state\":\"working\"," ++
            "\"custom_status\":\"editing\"}}\n",
        out.written(),
    );
}

test "report_agent omits custom_status when null" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeReportAgent(&out.writer, 1, "w1:p1", .idle, null);
    try std.testing.expectEqualStrings(
        "{\"id\":\"1\",\"method\":\"pane.report_agent\",\"params\":{\"pane_id\":\"w1:p1\"," ++
            "\"source\":\"custom:fx\",\"agent\":\"fx\",\"state\":\"idle\"}}\n",
        out.written(),
    );
}

test "report_agent escapes pane id" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeReportAgent(&out.writer, 2, "pane\"x", .blocked, null);
    try std.testing.expectEqualStrings(
        "{\"id\":\"2\",\"method\":\"pane.report_agent\",\"params\":{\"pane_id\":\"pane\\\"x\"," ++
            "\"source\":\"custom:fx\",\"agent\":\"fx\",\"state\":\"blocked\"}}\n",
        out.written(),
    );
}

test "pane.rename labels the pane" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeRename(&out.writer, 4, "pane.rename", "pane_id", "w1:p1", "label", "fx");
    try std.testing.expectEqualStrings(
        "{\"id\":\"4\",\"method\":\"pane.rename\",\"params\":{\"pane_id\":\"w1:p1\",\"label\":\"fx\"}}\n",
        out.written(),
    );
}

test "agent.rename names the agent" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeRename(&out.writer, 5, "agent.rename", "target", "w1:p1", "name", "fx");
    try std.testing.expectEqualStrings(
        "{\"id\":\"5\",\"method\":\"agent.rename\",\"params\":{\"target\":\"w1:p1\",\"name\":\"fx\"}}\n",
        out.written(),
    );
}

test "rename with null value clears the label" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeRename(&out.writer, 6, "pane.rename", "pane_id", "w1:p1", "label", null);
    try std.testing.expectEqualStrings(
        "{\"id\":\"6\",\"method\":\"pane.rename\",\"params\":{\"pane_id\":\"w1:p1\",\"label\":null}}\n",
        out.written(),
    );
}

test "clear_agent_authority removes fx from the pane" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeClearAuthority(&out.writer, 7, "w1:p1");
    try std.testing.expectEqualStrings(
        "{\"id\":\"7\",\"method\":\"pane.clear_agent_authority\",\"params\":{\"pane_id\":\"w1:p1\",\"source\":\"custom:fx\"}}\n",
        out.written(),
    );
}

test "report_agent_session serializes session identity" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeReportAgentSession(&out.writer, 3, "w1:p1", "session-42");
    try std.testing.expectEqualStrings(
        "{\"id\":\"3\",\"method\":\"pane.report_agent_session\",\"params\":{\"pane_id\":\"w1:p1\"," ++
            "\"source\":\"custom:fx\",\"agent\":\"fx\",\"agent_session_id\":\"session-42\"}}\n",
        out.written(),
    );
}

test "a last report counts only a change of state or status" {
    var last: LastReport = .{};
    try std.testing.expect(last.changed(.idle, null));
    try std.testing.expect(!last.changed(.idle, null));
    try std.testing.expect(last.changed(.working, null));
    try std.testing.expect(last.changed(.blocked, "permission"));
    try std.testing.expect(!last.changed(.blocked, "permission"));
    try std.testing.expect(last.changed(.blocked, "question"));
    try std.testing.expect(last.changed(.blocked, null));
    try std.testing.expect(last.changed(.blocked, "question"));
    try std.testing.expect(last.changed(.idle, null));
}

test "clampStatus caps to 32 bytes and normalizes empty" {
    try std.testing.expect(clampStatus(null) == null);
    try std.testing.expect(clampStatus("") == null);
    const long = "0123456789012345678901234567890123456789";
    const clamped = clampStatus(long).?;
    try std.testing.expectEqual(@as(usize, custom_status_max), clamped.len);
}

test "LastReport.changed clamps statuses longer than 32 bytes" {
    var last: LastReport = .{};
    const long = "0123456789012345678901234567890123456789";
    try std.testing.expect(last.changed(.working, long));
    try std.testing.expectEqual(@as(?usize, custom_status_max), last.status_len);
    try std.testing.expect(!last.changed(.working, long));
}
