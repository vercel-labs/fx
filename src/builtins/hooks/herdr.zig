//! Best-effort lifecycle reporter for the herdr agent multiplexer.
//!
//! The main loop posts complete lines. One sender waits for replies so a
//! later connection cannot overtake an earlier one on a healthy server.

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
const close_check_ms: i64 = 10;
const max_line_bytes = 1024;
// Four startup reports and room for a burst of state transitions.
const queue_capacity = 8;
const Deadline = std.atomic.Value(i64);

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

    /// Records `state` and `status`, already clamped, and returns whether
    /// they differ from the last record.
    pub fn changed(self: *LastReport, state: State, status: ?[]const u8) bool {
        const last_status: ?[]const u8 = if (self.status_len) |len| self.status_buf[0..len] else null;
        const same_status = if (status) |value|
            last_status != null and std.mem.eql(u8, value, last_status.?)
        else
            last_status == null;
        if (self.state == state and same_status) return false;
        self.state = state;
        if (status) |value| {
            @memcpy(self.status_buf[0..value.len], value);
            self.status_len = value.len;
        } else self.status_len = null;
        return true;
    }
};

const Line = struct {
    bytes: [max_line_bytes]u8 = undefined,
    len: usize = 0,
    kind: std.meta.Tag(Request),
};

const Sender = struct {
    path: []const u8,
    storage: [queue_capacity]Line = undefined,
    queue: std.Io.Queue(Line) = undefined,
    task: std.Io.Future(void) = undefined,
    close_deadline: Deadline = .init(std.math.maxInt(i64)),

    fn start(alloc: std.mem.Allocator, path: []const u8) !*Sender {
        const self = try alloc.create(Sender);
        errdefer alloc.destroy(self);
        self.* = .{ .path = path };
        self.queue = .init(&self.storage);
        self.task = try io_mod.getIo().concurrent(run, .{self});
        return self;
    }

    fn run(self: *Sender) void {
        const io = io_mod.getIo();
        while (true) {
            const line = self.queue.getOne(io) catch return;
            if (self.closing()) return;
            self.transmit(&line);
        }
    }

    fn closing(self: *Sender) bool {
        return self.close_deadline.load(.acquire) != std.math.maxInt(i64);
    }

    fn stop(self: *Sender) void {
        const io = io_mod.getIo();
        // One shared budget for the last reply and all pane cleanup, not one per report.
        self.close_deadline.store(io_mod.awakeMilliTimestamp() + close_check_ms, .release);
        self.queue.close(io);
        self.task.await(io);
    }

    fn transmit(self: *Sender, line: *const Line) void {
        self.writeLine(line.bytes[0..line.len]) catch |err| {
            debug_trace.logf("herdr", "send failed kind={s} err={s}", .{ @tagName(line.kind), @errorName(err) });
            return;
        };
        debug_trace.logf("herdr", "sent {s}", .{@tagName(line.kind)});
    }

    fn writeLine(self: *Sender, bytes: []const u8) !void {
        const fd = try net_connect.tryConnectUnix(self.path);
        defer std.Io.Threaded.closeFd(fd);
        // Never retry a partial line. Closing this socket discards the incomplete request.
        const sent = std.c.send(fd, bytes.ptr, bytes.len, std.posix.MSG.NOSIGNAL);
        if (sent < 0 or sent != bytes.len) return error.WriteFailed;
        drainResponse(fd, &self.close_deadline);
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
        sender.stop();
        self.release();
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

    fn release(self: *Client) void {
        for ([_]Request{ .{ .agent_rename = null }, .clear_authority, .{ .pane_rename = null } }) |request| {
            const line = self.encode(request) catch continue;
            self.sender.?.transmit(&line);
        }
    }

    fn post(self: *Client, request: Request) bool {
        if (comptime host_target.is_wasm) return false;
        const sender = self.sender orelse return false;
        const line = self.encode(request) catch return true;
        if ((sender.queue.put(io_mod.getIo(), &.{line}, 0) catch 0) == 1) return true;
        debug_trace.logf("herdr", "dropped {s}: queue full or closed", .{@tagName(request)});
        return false;
    }

    fn encode(self: *Client, request: Request) !Line {
        errdefer debug_trace.logf("herdr", "dropped {s}: line too long", .{@tagName(request)});
        var line = Line{ .kind = request };
        var writer: std.Io.Writer = .fixed(&line.bytes);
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
        line.len = w.buffered().len;
        return line;
    }
};

fn clampStatus(custom_status: ?[]const u8) ?[]const u8 {
    const status = custom_status orelse return null;
    if (status.len == 0) return null;
    return status[0..@min(status.len, custom_status_max)];
}

fn drainResponse(socket: std.posix.socket_t, close_deadline: *const Deadline) void {
    const deadline = io_mod.awakeMilliTimestamp() + response_wait_ms;
    var buffer: [512]u8 = undefined;
    while (true) {
        const remaining = @min(deadline, close_deadline.load(.acquire)) - io_mod.awakeMilliTimestamp();
        if (remaining <= 0) return;
        var fds = [_]std.posix.pollfd{.{ .fd = socket, .events = std.posix.POLL.IN, .revents = 0 }};
        switch (poll_once.pollOnce(&fds, @min(remaining, close_check_ms)) catch return) {
            .interrupted => continue,
            .timed_out => continue,
            .ready => {},
        }
        const count = std.posix.read(socket, &buffer) catch return;
        if (count == 0) return;
        if (std.mem.findScalar(u8, buffer[0..count], '\n') != null) return;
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
    drainResponse(handles[0], &Deadline.init(std.math.maxInt(i64)));
    try std.testing.expect(io_mod.milliTimestamp() - started < response_wait_ms);

    // A herdr that never answers costs the deadline, and returns.
    started = io_mod.milliTimestamp();
    drainResponse(handles[0], &Deadline.init(std.math.maxInt(i64)));
    try std.testing.expect(io_mod.milliTimestamp() - started >= response_wait_ms - 10);

    // A herdr that hangs up ends it too.
    _ = std.c.close(handles[1]);
    started = io_mod.milliTimestamp();
    drainResponse(handles[0], &Deadline.init(std.math.maxInt(i64)));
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
    drainResponse(handles[0], &Deadline.init(std.math.maxInt(i64)));
    const elapsed_ms = io_mod.milliTimestamp() - started_ms;
    std.testing.expect(elapsed_ms < 1_000) catch |err| {
        std.debug.print("the reply wait took {d} ms against its {d} ms deadline\n", .{ elapsed_ms, response_wait_ms });
        return err;
    };
}

test "a full Herdr queue preserves earlier reports and admits the latest state once space returns" {
    var sender = Sender{ .path = "unused" };
    sender.queue = .init(&sender.storage);
    var client = Client{ .enabled = true, .sender = &sender };
    var id = "saved-session".*;
    client.reportSession(&id);
    @memset(&id, 'x');
    for (1..queue_capacity) |_| client.reportState(.working, null);
    client.reportStateIfChanged(.idle, null);
    try std.testing.expectEqual(State.working, client.last_report.state.?);
    const first = try sender.queue.getOne(std.testing.io);
    try std.testing.expect(std.mem.find(u8, first.bytes[0..first.len], "saved-session") != null);
    client.reportStateIfChanged(.idle, null);
    sender.queue.close(std.testing.io);
    try std.testing.expectEqual(State.idle, client.last_report.state.?);
    for (1..queue_capacity) |_| {
        const line = try sender.queue.getOne(std.testing.io);
        try std.testing.expect(std.mem.find(u8, line.bytes[0..line.len], "working") != null);
    }
    const last = try sender.queue.getOne(std.testing.io);
    try std.testing.expect(std.mem.find(u8, last.bytes[0..last.len], "idle") != null);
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
