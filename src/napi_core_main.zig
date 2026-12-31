const std = @import("std");
const build_options = @import("build_options");
const acp_server = @import("acp/server.zig");
const jsonrpc = @import("acp/jsonrpc.zig");
const gateway_provider = @import("core/gateway/gateway_provider.zig");
const provider_set = @import("core/gateway/provider_set.zig");
const stream_provider = @import("core/agent/stream_provider.zig");
const agent_steps = @import("core/config/agent_steps.zig");
const context_contract = @import("core/workspace/context_contract.zig");
const host = @import("core/hosts/host.zig");
const secret = @import("core/auth/secret.zig");
const host_attachments = @import("core/hosts/host_attachments.zig");
const agent_checkpoint = @import("core/agent/runtime/checkpoint.zig");
const io_mod = @import("core/shared/io.zig");
const cond_wait = @import("core/shared/cond_wait.zig");
const fetch_state = @import("napi_fetch_state.zig");
const http_config = @import("core/mcp/http_config.zig");
const host_stream_provider = @import("gateway/host_stream_provider.zig");
const host_openai_codex = @import("gateway/host_openai_codex.zig");
const openai_codex = @import("gateway/openai_codex.zig");
const host_xai_grok = @import("gateway/host_xai_grok.zig");
const host_google_gemini = @import("gateway/host_google_gemini.zig");
const google_gemini = @import("gateway/google_gemini.zig");
const host_chat_completions = @import("gateway/host_chat_completions.zig");
const configured_provider = @import("core/config/configured_provider.zig");
const durable_model = @import("core/shared/durable_model.zig");
const provider_catalog = @import("core/auth/provider_catalog.zig");
const model_provider = @import("core/config/model_provider.zig");
const oauth_transport = @import("core/auth/oauth_transport.zig");
const builtin_gateway = @import("builtins/gateway.zig");
const builtin_modes = @import("builtins/modes.zig");

const c = @import("node_api");

const Allocator = std.mem.Allocator;

/// In coverage builds only, omit Zig's default 256 KiB thread-local alternate
/// signal stack so `libfx.node`'s TLS segment stays tiny enough for `dlopen`
/// alongside LLVM's `initialexec` `__sancov_lowest_stack` relocation (including
/// loading two copies in one process). Normal builds keep Zig's default options.
pub const std_options: std.Options = if (build_options.coverage) .{
    .signal_stack_size = null,
} else .{};
const max_drain_bytes = 1024 * 1024;
const max_input_bytes = 8 * 1024 * 1024;
// Extra FIFO headroom above max_input_bytes for single control frames (covers a
// worst-case JSON-escaped 64 KiB steer plus trailing cancel/yield frames).
const max_control_input_bytes = 512 * 1024;
const max_output_bytes = 8 * 1024 * 1024;
const max_output_outcome_bytes = 512 * 1024;
const max_output_message_bytes = 64 * 1024 * 1024;
const max_fetch_request_bytes = 8 * 1024 * 1024;
/// The largest request body a provider sends over the fetch bridge: its
/// budget less room for the request's method, URL, and headers, which hold
/// at most the URL and API key this addon accepts and the other headers.
const max_bridge_request_body_bytes = max_fetch_request_bytes - (max_url_bytes + max_api_key_bytes + 64 * 1024);

/// `provider` with its requests fit to the fetch bridge, so they leave out
/// their oldest images instead of failing.
fn bridgeBound(provider: stream_provider.Provider) stream_provider.Provider {
    var bound = provider;
    bound.max_request_bytes = max_bridge_request_body_bytes;
    return bound;
}

fn configuredBridgeBundle(raw: ?*anyopaque, definition: *const configured_provider.Definition) provider_set.Bundle {
    var bundle = host_chat_completions.bundle(raw, definition);
    if (bundle.agent_stream) |stream| bundle.agent_stream = bridgeBound(stream);
    return bundle;
}
const max_fetch_response_bytes = 8 * 1024 * 1024;
// One attachment holds one prompt image or one kernel checkpoint, the larger.
const max_attachment_bytes = agent_checkpoint.max_checkpoint_bytes;
const max_inbound_attachments = 8;
const max_inbound_attachment_bytes = 8 * 1024 * 1024;
const max_outbound_attachments = 4;
const max_outbound_attachment_bytes = 8 * 1024 * 1024;
const max_api_key_bytes = 64 * 1024;
const max_model_bytes = durable_model.max_bytes;
// Matches types.ReasoningEffort.max_name_bytes.
const max_effort_bytes = 64;
const max_path_bytes = 16 * 1024;
const max_url_bytes = 16 * 1024;
const max_active_runtimes = 64;
var runtime_handle_type_tag: c.napi_type_tag = .{ .lower = 0, .upper = 0 };

const ReadyNotifier = struct {
    reader: ?c_int,
    writer: c_int,

    fn init() error{ReadyChannelFailed}!ReadyNotifier {
        var pair: [2]c_int = undefined;
        const flags = if (@import("builtin").target.os.tag == .macos) 0 else std.c.SOCK.CLOEXEC | std.c.SOCK.NONBLOCK;
        const socket_type = std.c.SOCK.STREAM | flags;
        if (std.c.socketpair(std.c.AF.UNIX, socket_type, 0, &pair) != 0) return error.ReadyChannelFailed;
        errdefer for (pair) |fd| {
            _ = std.c.close(fd);
        };
        // Darwin does not accept close-on-exec/nonblocking bits in socketpair's type.
        if (flags == 0) for (pair) |fd| {
            if (std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC)) != 0 or
                std.c.fcntl(fd, std.c.F.SETFL, @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true }))) != 0)
                return error.ReadyChannelFailed;
        };
        return .{ .reader = pair[0], .writer = pair[1] };
    }

    fn notify(self: *ReadyNotifier) void {
        const byte: u8 = 1;
        while (true) {
            const written = std.c.send(self.writer, &byte, 1, std.c.MSG.NOSIGNAL);
            if (written == 1) return;
            switch (std.posix.errno(written)) {
                .INTR => continue,
                // A full socket already has a wake pending; queue contents are authoritative.
                .AGAIN => return,
                else => {
                    // Surface a broken notification channel as EOF instead of silently hanging.
                    _ = std.c.shutdown(self.writer, std.c.SHUT.WR);
                    return;
                },
            }
        }
    }

    fn deinit(self: *ReadyNotifier) void {
        if (self.reader) |fd| _ = std.c.close(fd);
        _ = std.c.close(self.writer);
    }
};

comptime {
    if (!build_options.libfx_kernel) {
        @compileError("the Node addon runs libfx's kernel; build it with libfx_kernel true");
    }
}

const control_input_methods = [_][]const u8{
    "session/cancel",
    "$/cancel_request",
    "libfx/steer",
    "libfx/withdraw",
    "libfx/yield",
    "libfx/handoff",
    "libfx/snapshot",
};

noinline fn isControlFrame(alloc: Allocator, data: []const u8) !bool {
    if (std.mem.findScalar(u8, data, '\n') != data.len - 1) return false;
    var msg = jsonrpc.parseMessage(alloc, data[0 .. data.len - 1]) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else false;
    };
    defer jsonrpc.freeMessage(alloc, &msg);
    for (control_input_methods) |method| if (std.mem.eql(u8, msg.method, method)) return true;
    return false;
}

const InputQueue = struct {
    mutex: std.Io.Mutex = .init,
    wake: std.Io.Condition = .init,
    bytes: std.ArrayList(u8) = .empty,
    offset: usize = 0,
    closed: bool = false,

    fn read(self: *InputQueue, alloc: Allocator, destination: []u8) usize {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.offset == self.bytes.items.len and !self.closed) {
            self.bytes.clearRetainingCapacity();
            self.offset = 0;
            self.wake.waitUncancelable(io, &self.mutex);
        }
        const available = self.bytes.items.len - self.offset;
        if (available == 0) return 0;
        const len = @min(destination.len, available);
        @memcpy(destination[0..len], self.bytes.items[self.offset..][0..len]);
        self.offset += len;
        if (self.offset == self.bytes.items.len) {
            self.bytes.clearRetainingCapacity();
            self.offset = 0;
        }
        _ = alloc;
        return len;
    }

    fn write(self: *InputQueue, alloc: Allocator, data: []const u8) !void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closed) return error.InputClosed;
        if (data.len == 0) return;
        const queued = self.bytes.items.len - self.offset;
        if (data.len > max_input_bytes or queued > max_input_bytes - data.len) {
            const limit = max_input_bytes + max_control_input_bytes;
            if (data.len > max_control_input_bytes or queued > limit - data.len or !try isControlFrame(alloc, data)) {
                return error.InputQueueFull;
            }
        }
        if (self.offset > 0) {
            @memmove(self.bytes.items[0..queued], self.bytes.items[self.offset..]);
            self.bytes.items.len = queued;
            self.offset = 0;
        }
        try self.bytes.appendSlice(alloc, data);
        self.wake.signal(io);
    }

    fn close(self: *InputQueue) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        self.closed = true;
        self.wake.broadcast(io);
        self.mutex.unlock(io);
    }

    fn deinit(self: *InputQueue, alloc: Allocator) void {
        self.bytes.deinit(alloc);
    }
};

const OutputQueue = struct {
    write_mutex: std.Io.Mutex = .init,
    mutex: std.Io.Mutex = .init,
    wake: std.Io.Condition = .init,
    bytes: std.ArrayList(u8) = .empty,
    offset: usize = 0,
    frames: std.ArrayList(struct { rem: usize, seq: u64 }) = .empty,
    frame_head: usize = 0,
    mid_frame: bool = false,
    ready: ?*ReadyNotifier = null,
    closed: bool = false,
    failed: bool = false,

    fn write(self: *OutputQueue, alloc: Allocator, data: []const u8, limit: usize, seq: *std.atomic.Value(u64)) !void {
        const io = io_mod.getIo();
        self.write_mutex.lockUncancelable(io);
        defer self.write_mutex.unlock(io);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.writeLocked(alloc, data, limit, seq) catch |err| {
            if (err != error.OutputClosed) {
                self.failed = true;
                self.wake.broadcast(io);
                self.ready.?.notify();
            }
            return err;
        };
    }

    fn writeLocked(self: *OutputQueue, alloc: Allocator, data: []const u8, limit: usize, seq: *std.atomic.Value(u64)) !void {
        const io = io_mod.getIo();
        if (data.len > max_output_message_bytes) return error.OutputMessageTooLarge;
        var written: usize = 0;
        while (written < data.len) {
            if (self.failed) return error.OutputFailed;
            if (self.closed) return error.OutputClosed;
            const queued = self.bytes.items.len - self.offset;
            if (queued >= limit) {
                self.wake.waitUncancelable(io, &self.mutex);
                continue;
            }
            if (self.offset > 0) {
                @memmove(self.bytes.items[0..queued], self.bytes.items[self.offset..]);
                self.bytes.items.len = queued;
                self.offset = 0;
            }
            const len = @min(data.len - written, limit - queued);
            const needed = queued + len;
            if (needed > self.bytes.capacity) {
                const capacity = @min(limit, @max(needed, self.bytes.capacity + self.bytes.capacity / 2 + 8));
                try self.bytes.ensureTotalCapacityPrecise(alloc, capacity);
            }
            if (written == 0) try self.frames.append(alloc, .{ .rem = data.len, .seq = seq.fetchAdd(1, .acq_rel) + 1 });
            self.bytes.appendSliceAssumeCapacity(data[written..][0..len]);
            written += len;
            if (queued == 0) self.ready.?.notify();
        }
    }

    fn drain(self: *OutputQueue, destination: []u8) usize {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const available_bytes = self.bytes.items.len - self.offset;
        const len = @min(destination.len, available_bytes);
        if (len == 0) return 0;
        @memcpy(destination[0..len], self.bytes.items[self.offset..][0..len]);
        self.offset += len;
        if (self.offset == self.bytes.items.len) {
            self.bytes.clearRetainingCapacity();
            self.offset = 0;
        }
        var left = len;
        while (left > 0 and left >= self.frames.items[self.frame_head].rem) : (self.frame_head += 1) left -= self.frames.items[self.frame_head].rem;
        if (left > 0) self.frames.items[self.frame_head].rem -= left;
        self.mid_frame = left > 0;
        if (self.frame_head == self.frames.items.len or (self.frame_head >= 1024 and self.frame_head * 2 >= self.frames.items.len)) {
            self.frames.replaceRangeAssumeCapacity(0, self.frame_head, &.{});
            self.frame_head = 0;
        }
        self.wake.broadcast(io);
        return len;
    }

    fn close(self: *OutputQueue) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.closed = true;
        self.wake.broadcast(io);
    }

    fn deinit(self: *OutputQueue, alloc: Allocator) void {
        self.frames.deinit(alloc);
        self.bytes.deinit(alloc);
    }
};

/// Raw payloads exchanged beside ACP frames. JavaScript writes inbound prompt
/// images and restore checkpoints; the core writes outbound checkpoints for
/// JavaScript to take. One mutex guards both maps, and every entry is owned by
/// the C allocator. The core thread never touches JavaScript values here.
const AttachmentTable = struct {
    mutex: std.Io.Mutex = .init,
    inbound: std.AutoHashMapUnmanaged(host_attachments.Id, []u8) = .empty,
    inbound_bytes: usize = 0,
    outbound: std.AutoHashMapUnmanaged(host_attachments.Id, []u8) = .empty,
    outbound_bytes: usize = 0,
    next_outbound: host_attachments.Id = 1,

    const WriteError = Allocator.Error || error{ AttachmentExists, AttachmentTooLarge, AttachmentTableFull };

    fn write(self: *AttachmentTable, id: host_attachments.Id, bytes: []const u8) WriteError!void {
        if (bytes.len > max_attachment_bytes) return error.AttachmentTooLarge;
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.inbound.contains(id)) return error.AttachmentExists;
        if (self.inbound.count() >= max_inbound_attachments or
            bytes.len > max_inbound_attachment_bytes - self.inbound_bytes) return error.AttachmentTableFull;
        const owned = try std.heap.c_allocator.dupe(u8, bytes);
        errdefer std.heap.c_allocator.free(owned);
        try self.inbound.put(std.heap.c_allocator, id, owned);
        self.inbound_bytes += owned.len;
    }

    /// Removes outbound `id` for JavaScript. The caller frees the result with
    /// the C allocator.
    fn takeOutbound(self: *AttachmentTable, id: host_attachments.Id) ?[]u8 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const entry = self.outbound.fetchRemove(id) orelse return null;
        self.outbound_bytes -= entry.value.len;
        return entry.value;
    }

    /// Drops inbound payloads left by a prompt or restore that never reached
    /// the core. JavaScript calls this before attaching new payloads.
    fn discardInbound(self: *AttachmentTable) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        freeEntries(&self.inbound);
        self.inbound.clearRetainingCapacity();
        self.inbound_bytes = 0;
    }

    fn store(self: *AttachmentTable) host_attachments.Store {
        return .{ .context = self, .take_fn = coreTake, .put_fn = corePut };
    }

    fn coreTake(
        raw: ?*anyopaque,
        alloc: Allocator,
        id: host_attachments.Id,
        max_bytes: usize,
    ) host_attachments.TakeError![]u8 {
        const self: *AttachmentTable = @ptrCast(@alignCast(raw.?));
        const bytes = taken: {
            const io = io_mod.getIo();
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            const entry = self.inbound.fetchRemove(id) orelse return error.AttachmentUnavailable;
            self.inbound_bytes -= entry.value.len;
            break :taken entry.value;
        };
        defer std.heap.c_allocator.free(bytes);
        if (bytes.len > max_bytes) return error.AttachmentTooLarge;
        return alloc.dupe(u8, bytes);
    }

    fn corePut(raw: ?*anyopaque, bytes: []const u8) host_attachments.PutError!host_attachments.Id {
        const self: *AttachmentTable = @ptrCast(@alignCast(raw.?));
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (bytes.len > max_attachment_bytes or
            self.outbound.count() >= max_outbound_attachments or
            bytes.len > max_outbound_attachment_bytes - self.outbound_bytes) return error.AttachmentStoreFull;
        // At most max_outbound_attachments ids are in use, so this ends quickly.
        var id = self.next_outbound;
        while (self.outbound.contains(id)) id = nextAttachmentId(id);
        self.next_outbound = nextAttachmentId(id);
        const owned = try std.heap.c_allocator.dupe(u8, bytes);
        errdefer std.heap.c_allocator.free(owned);
        try self.outbound.put(std.heap.c_allocator, id, owned);
        self.outbound_bytes += owned.len;
        return id;
    }

    fn nextAttachmentId(id: host_attachments.Id) host_attachments.Id {
        return if (id == std.math.maxInt(host_attachments.Id)) 1 else id + 1;
    }

    fn freeEntries(map: *std.AutoHashMapUnmanaged(host_attachments.Id, []u8)) void {
        var values = map.valueIterator();
        while (values.next()) |bytes| std.heap.c_allocator.free(bytes.*);
    }

    fn deinit(self: *AttachmentTable) void {
        freeEntries(&self.inbound);
        freeEntries(&self.outbound);
        self.inbound.deinit(std.heap.c_allocator);
        self.outbound.deinit(std.heap.c_allocator);
    }
};

/// How long `FetchBridge.next` waits for response bytes before it returns
/// `-3`, the cooperative pulse of the core's stream reader.
const next_idle_wait: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } };

const FetchBridge = struct {
    mutex: std.Io.Mutex = .init,
    wake: std.Io.Condition = .init,
    /// JSON metadata for the pending request. Its body stays raw beside it.
    request: std.ArrayList(u8) = .empty,
    request_body: std.ArrayList(u8) = .empty,
    response: std.ArrayList(u8) = .empty,
    response_offset: usize = 0,
    phase: fetch_state.Phase = .idle,
    // Logical consumption survives HTTP EOF, close, and normal runtime shutdown.
    last_consumed_handle: ?fetch_state.Handle = null,
    next_handle: fetch_state.Handle = 1,
    status: u16 = 0,
    /// The response's Retry-After in whole seconds, or -1 when it has none.
    retry_after_seconds: i32 = -1,
    ready: ?*ReadyNotifier = null,

    fn clearPendingRequest(self: *FetchBridge) void {
        self.request.clearRetainingCapacity();
        self.request_body.clearRetainingCapacity();
    }

    fn advance_handle(self: *FetchBridge) void {
        self.next_handle = if (self.next_handle == std.math.maxInt(fetch_state.Handle))
            0
        else
            self.next_handle + 1;
    }

    fn open(raw: ?*anyopaque, method: []const u8, url: []const u8, headers: []const u8, body: []const u8) !i32 {
        const self: *FetchBridge = @ptrCast(@alignCast(raw.?));
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.next_handle == 0) return error.HostStreamUnavailable;
        const handle = self.next_handle;
        const decision = fetch_state.decide(self.phase, .{ .open = handle });
        switch (decision.action) {
            .unavailable, .shutting_down => return error.HostStreamUnavailable,
            .applied => {},
            else => unreachable,
        }
        if (body.len > max_fetch_request_bytes or method.len > max_fetch_request_bytes or
            url.len > max_fetch_request_bytes or headers.len > max_fetch_request_bytes)
            return error.HostStreamBackpressure;
        const request: struct {
            handle: fetch_state.Handle,
            method: []const u8,
            url: []const u8,
            headers: []const u8,
        } = .{
            .handle = handle,
            .method = method,
            .url = url,
            .headers = headers,
        };
        var writer: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
        defer writer.deinit();
        try std.json.Stringify.value(request, .{}, &writer.writer);
        const metadata = writer.writer.buffered();
        // The body travels raw beside its metadata, and both share one budget.
        if (metadata.len > max_fetch_request_bytes - body.len) return error.HostStreamBackpressure;
        self.clearPendingRequest();
        try self.request.appendSlice(std.heap.c_allocator, metadata);
        try self.request_body.appendSlice(std.heap.c_allocator, body);
        self.response_offset = 0;
        self.response.clearRetainingCapacity();
        self.phase = decision.phase;
        self.advance_handle();
        self.wake.broadcast(io);
        self.ready.?.notify();
        return handle;
    }

    fn statusFn(raw: ?*anyopaque, handle: i32, status_out: *u16) i32 {
        const self: *FetchBridge = @ptrCast(@alignCast(raw.?));
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (true) switch (fetch_state.statusStep(self.phase, handle)) {
            .wait => self.wake.waitUncancelable(io, &self.mutex),
            .status => {
                status_out.* = self.status;
                return 1;
            },
            .failed => return -1,
            .stale => return -2,
        };
    }

    /// Read only after `statusFn` reports the response, so the value the host
    /// published with the status is already in place.
    fn retryAfterFn(raw: ?*anyopaque, handle: i32) i32 {
        const self: *FetchBridge = @ptrCast(@alignCast(raw.?));
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return if (fetch_state.statusStep(self.phase, handle) == .status) self.retry_after_seconds else -1;
    }

    fn next(raw: ?*anyopaque, handle: i32, out: []u8) i32 {
        const self: *FetchBridge = @ptrCast(@alignCast(raw.?));
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (true) {
            const unread = self.response.items.len - self.response_offset;
            switch (fetch_state.readStep(self.phase, handle, unread)) {
                .stale => return -2,
                .failed => return -1,
                .end => {
                    self.response.clearRetainingCapacity();
                    self.response_offset = 0;
                    return 0;
                },
                .bytes => {
                    const len = @min(out.len, unread);
                    @memcpy(out[0..len], self.response.items[self.response_offset..][0..len]);
                    self.response_offset += len;
                    self.wake.broadcast(io);
                    return @intCast(len);
                },
                .wait => {
                    self.response.clearRetainingCapacity();
                    self.response_offset = 0;
                },
            }
            // While no bytes arrive, the reader checks its request's cancel
            // flag and deadline every pulse, so a cancel the core sets, such
            // as a libfx steer cutting a reply short, does not wait for the
            // model's next byte. `wake` is broadcast for other changes too,
            // such as a status with no bytes yet, so the pulse counts from
            // this wait, not from each wake.
            const ForReader = struct {
                bridge: *const FetchBridge,
                handle: i32,
                pub fn done(ready: @This()) bool {
                    const bridge = ready.bridge;
                    const streaming = switch (bridge.phase) {
                        .streaming => |active| active == ready.handle,
                        else => false,
                    };
                    return !streaming or bridge.response.items.len > bridge.response_offset;
                }
            };
            const woke = cond_wait.waitUntil(io, &self.wake, &self.mutex, next_idle_wait, ForReader{ .bridge = self, .handle = handle }) catch return -2;
            if (!woke) return -3;
        }
    }

    fn close(raw: ?*anyopaque, handle: i32) void {
        const self: *FetchBridge = @ptrCast(@alignCast(raw.?));
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const decision = fetch_state.decide(self.phase, .{ .close = handle });
        if (decision.action == .stale) return;
        self.clearPendingRequest();
        self.phase = decision.phase;
        self.status = 0;
        self.retry_after_seconds = -1;
        self.response.clearRetainingCapacity();
        self.response_offset = 0;
        self.wake.broadcast(io);
        self.ready.?.notify();
    }

    fn markConsumed(raw: ?*anyopaque, handle: i32) void {
        const self: *FetchBridge = @ptrCast(@alignCast(raw.?));
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const consumed = fetch_state.consumed_after(self.phase, self.last_consumed_handle, .{ .consumed = handle });
        if (consumed == self.last_consumed_handle) return;
        self.last_consumed_handle = consumed;
        self.ready.?.notify();
    }

    fn disposition(self: *FetchBridge, handle: fetch_state.Handle) fetch_state.Disposition {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return fetch_state.disposition(self.phase, self.last_consumed_handle, handle);
    }

    fn startResponse(self: *FetchBridge, handle: fetch_state.Handle, status: u16, retry_after_seconds: i32) FetchOperationResult {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const decision = fetch_state.decide(self.phase, .{ .start = handle });
        if (decision.action == .stale) return .stale;
        self.status = status;
        self.retry_after_seconds = retry_after_seconds;
        self.phase = decision.phase;
        self.wake.broadcast(io);
        return .applied;
    }

    fn pushResponse(self: *FetchBridge, handle: fetch_state.Handle, data: []const u8) !FetchOperationResult {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const decision = fetch_state.decide(self.phase, .{ .push = handle });
        if (decision.action == .stale) return .stale;
        const queued = self.response.items.len - self.response_offset;
        if (data.len > max_fetch_response_bytes or queued > max_fetch_response_bytes - data.len) return .backpressure;
        if (self.response_offset > 0) {
            @memmove(self.response.items[0..queued], self.response.items[self.response_offset..]);
            self.response.items.len = queued;
            self.response_offset = 0;
        }
        try self.response.appendSlice(std.heap.c_allocator, data);
        self.wake.broadcast(io);
        return .applied;
    }

    fn completeResponse(self: *FetchBridge, event: fetch_state.Event) FetchOperationResult {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const decision = fetch_state.decide(self.phase, event);
        if (decision.action == .stale) return .stale;
        self.phase = decision.phase;
        self.wake.broadcast(io);
        return .applied;
    }

    fn is_active(self: *FetchBridge, handle: fetch_state.Handle) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return fetch_state.is_active(self.phase, handle);
    }

    fn abort(self: *FetchBridge) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const decision = fetch_state.decide(self.phase, .cancel);
        self.last_consumed_handle = fetch_state.consumed_after(self.phase, self.last_consumed_handle, .cancel);
        self.clearPendingRequest();
        self.phase = decision.phase;
        self.wake.broadcast(io);
        self.ready.?.notify();
    }

    /// fx aborts the open request itself once it takes the host's cancel
    /// (`acp_runner.Config.host_fetch_abort`); `sdk/engine.js` `cancel()`
    /// leaves it open for that.
    fn abortForCore(raw: *anyopaque) void {
        const self: *FetchBridge = @ptrCast(@alignCast(raw));
        self.abort();
    }

    fn shutdown(self: *FetchBridge) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const decision = fetch_state.decide(self.phase, .shutdown);
        self.clearPendingRequest();
        self.phase = decision.phase;
        self.wake.broadcast(io);
    }

    fn deinit(self: *FetchBridge) void {
        self.request.deinit(std.heap.c_allocator);
        self.request_body.deinit(std.heap.c_allocator);
        self.response.deinit(std.heap.c_allocator);
    }
};

const FetchOperationResult = enum(u8) {
    stale = 0,
    applied = 1,
    backpressure = 2,
};

const Runtime = struct {
    alloc: Allocator,
    fetch: FetchBridge = .{},
    attachments: AttachmentTable = .{},
    stream_context: host_stream_provider.ProviderContext = undefined,
    codex_context: host_openai_codex.Context = undefined,
    grok_context: host_xai_grok.Context = undefined,
    google_context: host_google_gemini.Context = undefined,
    /// The app's configured provider, when `provider` names one.
    custom_context: ?host_chat_completions.Context = null,
    input: InputQueue = .{},
    output: OutputQueue = .{},
    /// The Gateway API key; null for an agent that only uses a subscription.
    credential: ?[]u8,
    provider: ?model_provider.ProviderId,
    /// The settings-style providers object behind `custom_context`.
    configured_providers: ?[]u8,
    model: ?[]u8,
    effort: ?[]u8,
    fast: ?bool,
    ultrafast: ?bool,
    home: []u8,
    workspace_root: []u8,
    gateway_chat_url: []u8,
    ready: ReadyNotifier,
    control: OutputQueue = .{},
    thread: std.Thread,
    reader_thread: std.Thread.Id = undefined,
    next_output_seq: std.atomic.Value(u64) = .init(0),
    exited: std.atomic.Value(bool) = .init(false),
    exit_code: std.atomic.Value(u8) = .init(0),

    fn readInput(context: ?*anyopaque, destination: []u8) usize {
        const self: *Runtime = @ptrCast(@alignCast(context.?));
        return self.input.read(self.alloc, destination);
    }

    fn writeOutput(context: ?*anyopaque, bytes: []const u8) !void {
        const self: *Runtime = @ptrCast(@alignCast(context.?));
        const p = "{\"jsonrpc\":\"2.0\",";
        var ctrl = std.Thread.getCurrentId() == self.reader_thread;
        inline for (.{ "libfx/journal_append", "libfx/hook", "$/cancel_request" }) |m| ctrl = ctrl or std.mem.startsWith(u8, bytes, p ++ "\"method\":\"" ++ m ++ "\",");
        var limit: usize = max_output_bytes;
        if (!ctrl and bytes.len <= max_output_outcome_bytes and std.mem.startsWith(u8, bytes, p ++ "\"id\":")) if (jsonrpc.parseMessage(self.alloc, std.mem.trimEnd(u8, bytes, "\n")) catch null) |parsed| {
            var m = parsed;
            defer jsonrpc.freeMessage(self.alloc, &m);
            if (std.mem.eql(u8, m.method, "libfx/journal_flush")) ctrl = true else if (m.isResponse()) limit += max_output_outcome_bytes;
        };
        (if (ctrl and !std.mem.startsWith(u8, bytes, p ++ "\"method\":\"session/update\",")) &self.control else &self.output).write(self.alloc, bytes, limit, &self.next_output_seq) catch |err| {
            if (err != error.OutputClosed) {
                self.exit_code.store(1, .seq_cst);
                self.input.close();
                self.fetch.shutdown();
                self.ready.notify();
            }
            return err;
        };
    }

    fn run(self: *Runtime) void {
        self.reader_thread = std.Thread.getCurrentId();
        const provider = gateway_provider.Provider{
            .oauth_transport = oauth_transport.unavailable_provider,
            .chat_url = builtin_gateway.provider.chat_url,
        };
        var providers = provider_set.gateway_only(.{
            .capabilities = .{ .gateway_prompt_caching = true, .authoritative_model_catalog = true },
            .presentation = builtin_gateway.provider_bundle.presentation,
            .fallback_model_capabilities_fn = builtin_gateway.provider_bundle.fallback_model_capabilities_fn,
            .agent_stream = bridgeBound(host_stream_provider.provider(&self.stream_context)),
            .model_catalog = @import("gateway/host_model_catalog.zig").provider(&self.stream_context.transport),
        });
        providers.codex = .{
            .capabilities = openai_codex.bundle_capabilities,
            .presentation = provider_catalog.find(.codex),
            .agent_stream = bridgeBound(host_openai_codex.provider(&self.codex_context)),
            .model_catalog = host_openai_codex.modelCatalogProvider(&self.codex_context),
        };
        providers.grok = .{
            .presentation = provider_catalog.find(.grok),
            .agent_stream = bridgeBound(host_xai_grok.provider(&self.grok_context)),
            .model_catalog = host_xai_grok.modelCatalogProvider(&self.grok_context),
        };
        providers.google = .{
            .capabilities = google_gemini.bundle_capabilities,
            .presentation = provider_catalog.find(.google),
            .agent_stream = bridgeBound(host_google_gemini.provider(&self.google_context)),
            .model_catalog = host_google_gemini.model_catalog_provider,
        };
        if (self.custom_context) |*context| {
            providers.configured_fn = configuredBridgeBundle;
            providers.configured_context = context;
        }
        var writer = jsonrpc.Writer.initCallback(self, Runtime.writeOutput);
        writer.serialized = false;
        acp_server.runWithTransport(
            self.alloc,
            .{
                .default_model = builtin_gateway.default_model,
                .default_agent_step_limit = agent_steps.default_max_agent_steps,
                .gateway_retry_count = 0,
                .gateway_chat_url = self.gateway_chat_url,
                .gateway_models_path = builtin_gateway.models_path,
                .gateway_provider = provider,
                .provider_set = providers,
                .secret_store = host.unavailable_secret_store,
                .prompt_policy = .{ .system_prompt = "" },
                .ignored_list_entries = &.{},
                .max_list_entries = 0,
                .max_read_file_lines = 0,
                .max_read_file_line_len = 0,
                .max_command_output_bytes = 0,
                .max_tool_result_bytes = 64 * 1024,
                .max_history_turns = 100,
                .context_registry = .{ .default_provider = context_contract.empty_provider },
                .mode_registry = builtin_modes.registry,
                .credential_override = self.credential,
                .provider_override = self.provider,
                // The JS host adds provider credentials at its fetch edge.
                .provider_auth_mode = .host_managed,
                .configured_providers_json = self.configured_providers,
                .model_override = self.model,
                .effort_override = self.effort,
                .fast_override = self.fast,
                .ultrafast_override = self.ultrafast,
                .home_override = self.home,
                .workspace_root_override = self.workspace_root,
                .host_attachments = self.attachments.store(),
                .host_fetch_abort = .{ .context = &self.fetch, .abort_fn = FetchBridge.abortForCore },
            },
            jsonrpc.Reader.initCallback(self, Runtime.readInput),
            writer,
        ) catch {
            self.exit_code.store(1, .seq_cst);
        };
        self.fetch.shutdown();
        self.exited.store(true, .seq_cst);
        self.ready.notify();
    }

    fn closeInput(self: *Runtime) void {
        self.control.close();
        self.output.close();
        self.input.close();
    }

    fn pickDrain(self: *Runtime, control_only: bool) !struct { *OutputQueue, usize } {
        const io = io_mod.getIo();
        self.control.mutex.lockUncancelable(io);
        defer self.control.mutex.unlock(io);
        if (self.control.failed) return error.OutputFailed;
        const ctrl = self.control.bytes.items.len - self.control.offset;
        if (control_only or self.control.mid_frame) return .{ &self.control, @min(ctrl, max_drain_bytes, if (self.control.mid_frame) self.control.frames.items[self.control.frame_head].rem else max_drain_bytes) };
        self.output.mutex.lockUncancelable(io);
        defer self.output.mutex.unlock(io);
        if (self.output.failed) return error.OutputFailed;
        const out = self.output.bytes.items.len - self.output.offset;
        if (self.output.mid_frame or ctrl == 0) return .{ &self.output, @min(out, max_drain_bytes, if (self.output.mid_frame) self.output.frames.items[self.output.frame_head].rem else max_drain_bytes) };
        if (out == 0) return .{ &self.control, @min(ctrl, max_drain_bytes) };
        const pick = if (self.control.frames.items[self.control.frame_head].seq < self.output.frames.items[self.output.frame_head].seq) &self.control else &self.output;
        return .{ pick, @min(pick.bytes.items.len - pick.offset, max_drain_bytes, pick.frames.items[pick.frame_head].rem) };
    }

    fn abortHostEffects(self: *Runtime) void {
        self.fetch.abort();
    }

    fn deinit(self: *Runtime) void {
        self.closeInput();
        self.fetch.shutdown();
        self.thread.join();
        self.ready.deinit();
        self.fetch.deinit();
        self.attachments.deinit();
        self.input.deinit(self.alloc);
        self.control.deinit(self.alloc);
        self.output.deinit(self.alloc);
        if (self.credential) |value| secret.zeroAndFree(self.alloc, value);
        if (self.custom_context) |*context| context.deinit(self.alloc);
        if (self.configured_providers) |json| self.alloc.free(json);
        if (self.model) |model| self.alloc.free(model);
        if (self.effort) |effort| self.alloc.free(effort);
        self.alloc.free(self.home);
        self.alloc.free(self.workspace_root);
        self.alloc.free(self.gateway_chat_url);
        self.alloc.destroy(self);
        releaseRuntimeSlot();
    }
};

const RuntimeHandle = struct {
    mutex: std.Io.Mutex = .init,
    runtime: ?*Runtime,
    cleanup_hook_registered: bool,

    fn unregisterCleanup(self: *RuntimeHandle, env: c.napi_env) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        const registered = self.cleanup_hook_registered;
        self.cleanup_hook_registered = false;
        self.mutex.unlock(io);
        if (registered) _ = c.napi_remove_env_cleanup_hook(env, cleanupRuntimeHandle, self);
    }

    fn destroy(self: *RuntimeHandle) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        const runtime = self.runtime;
        self.runtime = null;
        self.mutex.unlock(io);
        if (runtime) |value| value.deinit();
    }
};

fn cleanupRuntimeHandle(data: ?*anyopaque) callconv(.c) void {
    const handle: *RuntimeHandle = @ptrCast(@alignCast(data orelse return));
    const io = io_mod.getIo();
    handle.mutex.lockUncancelable(io);
    handle.cleanup_hook_registered = false;
    handle.mutex.unlock(io);
    handle.destroy();
}

var threaded_io: ?std.Io.Threaded = null;
var threaded_io_state: std.atomic.Value(u8) = .init(0);
var active_runtime_count: std.atomic.Value(usize) = .init(0);

fn claimRuntimeSlot() bool {
    var current = active_runtime_count.load(.acquire);
    while (current < max_active_runtimes) {
        if (active_runtime_count.cmpxchgWeak(current, current + 1, .acq_rel, .acquire)) |observed| {
            current = observed;
        } else return true;
    }
    return false;
}

fn releaseRuntimeSlot() void {
    _ = active_runtime_count.fetchSub(1, .acq_rel);
}

fn ensureThreadedIo() void {
    if (threaded_io_state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
        threaded_io = std.Io.Threaded.init(std.heap.c_allocator, .{ .async_limit = io_mod.process_async_limit });
        const io = threaded_io.?.io();
        var tag_bytes: [16]u8 = undefined;
        io.random(&tag_bytes);
        runtime_handle_type_tag = .{
            .lower = std.mem.readInt(u64, tag_bytes[0..8], .little) ^ @as(u64, @intFromPtr(&runtime_handle_type_tag)),
            .upper = std.mem.readInt(u64, tag_bytes[8..16], .little),
        };
        io_mod.setIo(io);
        // Leave the environment unset: Node.js owns and mutates libc's
        // environment concurrently, and every addon option crosses `createCore`.
        threaded_io_state.store(2, .release);
        return;
    }
    while (threaded_io_state.load(.acquire) != 2) std.atomic.spinLoopHint();
}

fn throw(env: c.napi_env, code: [*:0]const u8, message: [*:0]const u8) c.napi_value {
    _ = c.napi_throw_error(env, code, message);
    return null;
}

fn statusOk(env: c.napi_env, status: c.napi_status, message: [*:0]const u8) bool {
    if (status == c.napi_ok) return true;
    if (!exceptionPending(env)) _ = c.napi_throw_error(env, "LIBFX_NAPI", message);
    return false;
}

fn callbackArgs(env: c.napi_env, info: c.napi_callback_info, argv: []c.napi_value) bool {
    var argc = argv.len;
    if (!statusOk(env, c.napi_get_cb_info(env, info, &argc, argv.ptr, null, null), "could not read arguments")) return false;
    if (argc == argv.len) return true;
    _ = c.napi_throw_type_error(env, "LIBFX_INVALID_ARGUMENT", "missing required argument");
    return false;
}

fn stringArg(env: c.napi_env, value: c.napi_value, alloc: Allocator, max_len: usize) ![]u8 {
    var len: usize = 0;
    if (c.napi_get_value_string_utf8(env, value, null, 0, &len) != c.napi_ok) return error.InvalidArgument;
    if (len > max_len) return error.ArgumentTooLong;
    if (len == 0) return &.{};
    const bytes = try alloc.alloc(u8, len + 1);
    errdefer alloc.free(bytes);
    var written: usize = 0;
    if (c.napi_get_value_string_utf8(env, value, bytes.ptr, bytes.len, &written) != c.napi_ok) return error.InvalidArgument;
    if (written == 0) {
        alloc.free(bytes);
        return &.{};
    }
    return bytes[0..written];
}

/// `text` by `io_mod.overrideText`: trimmed, or null when it is blank. Takes
/// `text`; the caller owns the result.
fn ownedOverrideText(alloc: Allocator, text: ?[]u8) error{OutOfMemory}!?[]u8 {
    const owned = text orelse return null;
    const kept = io_mod.overrideText(owned) orelse {
        alloc.free(owned);
        return null;
    };
    if (kept.len == owned.len) return owned;
    defer alloc.free(owned);
    return try alloc.dupe(u8, kept);
}

fn getNamedString(
    env: c.napi_env,
    object: c.napi_value,
    name: [*:0]const u8,
    alloc: Allocator,
    max_len: usize,
) !?[]u8 {
    var present = false;
    if (c.napi_has_named_property(env, object, name, &present) != c.napi_ok) {
        if (exceptionPending(env)) return error.JavaScriptException;
        return error.InvalidArgument;
    }
    if (!present) return null;
    var value: c.napi_value = undefined;
    if (c.napi_get_named_property(env, object, name, &value) != c.napi_ok) {
        if (exceptionPending(env)) return error.JavaScriptException;
        return error.InvalidArgument;
    }
    var value_type: c.napi_valuetype = undefined;
    if (c.napi_typeof(env, value, &value_type) != c.napi_ok or value_type != c.napi_string) return error.InvalidArgument;
    return try stringArg(env, value, alloc, max_len);
}

fn getNamedBool(
    env: c.napi_env,
    object: c.napi_value,
    name: [*:0]const u8,
) !?bool {
    var present = false;
    if (c.napi_has_named_property(env, object, name, &present) != c.napi_ok) {
        if (exceptionPending(env)) return error.JavaScriptException;
        return error.InvalidArgument;
    }
    if (!present) return null;
    var value: c.napi_value = undefined;
    if (c.napi_get_named_property(env, object, name, &value) != c.napi_ok) {
        if (exceptionPending(env)) return error.JavaScriptException;
        return error.InvalidArgument;
    }
    var value_type: c.napi_valuetype = undefined;
    if (c.napi_typeof(env, value, &value_type) != c.napi_ok or value_type != c.napi_boolean) return error.InvalidArgument;
    var result = false;
    if (c.napi_get_value_bool(env, value, &result) != c.napi_ok) return error.InvalidArgument;
    return result;
}

fn exceptionPending(env: c.napi_env) bool {
    var pending = false;
    return c.napi_is_exception_pending(env, &pending) == c.napi_ok and pending;
}

const CreateError = error{
    JavaScriptException,
    TooManyRuntimes,
    InvalidApiKey,
    InvalidProvider,
    InvalidGooglePlan,
    InvalidConfiguredProvider,
    InvalidModel,
    InvalidEffort,
    InvalidFast,
    InvalidUltrafast,
    InvalidHome,
    InvalidWorkspaceRoot,
    InvalidGatewayUrl,
    OutOfMemory,
    ThreadFailed,
    ReadyChannelFailed,
};

const max_provider_bytes = configured_provider.max_id_bytes;
const max_configured_providers_bytes = 1024 * 1024;

/// Reads the optional `provider` option: a built-in provider's name, or the name
/// of the provider that the `configuredProviders` option defines.
fn getProvider(env: c.napi_env, options: c.napi_value) CreateError!?model_provider.ProviderId {
    const alloc = std.heap.c_allocator;
    const raw = (getNamedString(env, options, "provider", alloc, max_provider_bytes) catch |err| switch (err) {
        error.JavaScriptException => return error.JavaScriptException,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidProvider,
    }) orelse return null;
    defer alloc.free(raw);
    if (std.mem.eql(u8, raw, "gateway")) return .gateway;
    if (std.mem.eql(u8, raw, "codex")) return .codex;
    if (std.mem.eql(u8, raw, "grok")) return .grok;
    if (std.mem.eql(u8, raw, "google")) return .google;
    const configured = model_provider.parse(raw) orelse return error.InvalidProvider;
    if (configured != .configured) return error.InvalidProvider;
    return configured;
}

fn isValidAbsolutePath(path: []const u8) bool {
    return path.len > 0 and std.Io.Dir.path.isAbsolute(path) and std.mem.findScalar(u8, path, 0) == null;
}

fn createRuntime(env: c.napi_env, options: c.napi_value) CreateError!*Runtime {
    if (!claimRuntimeSlot()) return error.TooManyRuntimes;
    errdefer releaseRuntimeSlot();
    const alloc = std.heap.c_allocator;
    const provider = try getProvider(env, options);
    const google_plan = getNamedBool(env, options, "googlePlan") catch |err| switch (err) {
        error.JavaScriptException => return error.JavaScriptException,
        else => return error.InvalidGooglePlan,
    };
    const is_google = if (provider) |value| value == .google else false;
    if (google_plan != null and !is_google) return error.InvalidGooglePlan;
    const configured_providers = getNamedString(env, options, "configuredProviders", alloc, max_configured_providers_bytes) catch |err| switch (err) {
        error.JavaScriptException => return error.JavaScriptException,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidConfiguredProvider,
    };
    errdefer if (configured_providers) |json| alloc.free(json);
    const configured = if (provider) |value| value == .configured else false;
    if (configured != (configured_providers != null)) return error.InvalidConfiguredProvider;
    const api_key = getNamedString(env, options, "apiKey", alloc, max_api_key_bytes) catch |err| switch (err) {
        error.JavaScriptException => return error.JavaScriptException,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidApiKey,
    };
    errdefer if (api_key) |value| secret.zeroAndFree(alloc, value);
    // The host authorizes every provider but Gateway, which needs its API key.
    const host_authorized = if (provider) |value| value != .gateway else false;
    if (api_key == null and !host_authorized) return error.InvalidApiKey;
    // Read as the WebAssembly core reads FX_MODEL: trimmed, and blank is unset.
    const model = try ownedOverrideText(alloc, getNamedString(env, options, "model", alloc, max_model_bytes) catch |err| switch (err) {
        error.JavaScriptException => return error.JavaScriptException,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidModel,
    });
    errdefer if (model) |value| alloc.free(value);
    const effort = getNamedString(env, options, "effort", alloc, max_effort_bytes) catch |err| switch (err) {
        error.JavaScriptException => return error.JavaScriptException,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidEffort,
    };
    errdefer if (effort) |value| alloc.free(value);
    const fast = getNamedBool(env, options, "fast") catch |err| switch (err) {
        error.JavaScriptException => return error.JavaScriptException,
        else => return error.InvalidFast,
    };
    const ultrafast = getNamedBool(env, options, "ultrafast") catch |err| switch (err) {
        error.JavaScriptException => return error.JavaScriptException,
        else => return error.InvalidUltrafast,
    };
    const home = (getNamedString(env, options, "home", alloc, max_path_bytes) catch |err| switch (err) {
        error.JavaScriptException => return error.JavaScriptException,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidHome,
    }) orelse return error.InvalidHome;
    errdefer alloc.free(home);
    if (!isValidAbsolutePath(home)) return error.InvalidHome;
    const workspace_root = (getNamedString(env, options, "workspaceRoot", alloc, max_path_bytes) catch |err| switch (err) {
        error.JavaScriptException => return error.JavaScriptException,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidWorkspaceRoot,
    }) orelse return error.InvalidWorkspaceRoot;
    errdefer alloc.free(workspace_root);
    if (!isValidAbsolutePath(workspace_root)) return error.InvalidWorkspaceRoot;
    const gateway_chat_url = (getNamedString(env, options, "gatewayChatUrl", alloc, max_url_bytes) catch |err| switch (err) {
        error.JavaScriptException => return error.JavaScriptException,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidGatewayUrl,
    }) orelse (alloc.dupe(u8, builtin_gateway.default_chat_url) catch return error.OutOfMemory);
    errdefer alloc.free(gateway_chat_url);
    http_config.validateEndpoint(gateway_chat_url) catch return error.InvalidGatewayUrl;
    if (!std.mem.eql(u8, gateway_chat_url, builtin_gateway.default_chat_url)) {
        const uri = std.Uri.parse(gateway_chat_url) catch return error.InvalidGatewayUrl;
        if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return error.InvalidGatewayUrl;
        // A local gateway names its port, as `sdk/engine.js` and `sdk/NAPI.md` require.
        if (uri.port == null) return error.InvalidGatewayUrl;
    }

    const runtime = alloc.create(Runtime) catch return error.OutOfMemory;
    errdefer alloc.destroy(runtime);
    var ready = try ReadyNotifier.init();
    errdefer ready.deinit();
    runtime.* = .{
        .alloc = alloc,
        .credential = api_key,
        .provider = provider,
        .configured_providers = configured_providers,
        .model = model,
        .effort = effort,
        .fast = fast,
        .ultrafast = ultrafast,
        .home = home,
        .workspace_root = workspace_root,
        .gateway_chat_url = gateway_chat_url,
        .ready = ready,
        .thread = undefined,
    };
    runtime.fetch.ready = &runtime.ready;
    runtime.control.ready = &runtime.ready;
    runtime.output.ready = &runtime.ready;
    runtime.stream_context = host_stream_provider.initContext(builtin_gateway.buildAgentRequest, .{ .fixed = runtime.gateway_chat_url }, .{
        .context = &runtime.fetch,
        .open_fn = FetchBridge.open,
        .status_fn = FetchBridge.statusFn,
        .next_fn = FetchBridge.next,
        .close_fn = FetchBridge.close,
        .consumed_fn = FetchBridge.markConsumed,
        .retry_after_fn = FetchBridge.retryAfterFn,
    });
    runtime.codex_context = .{ .transport = runtime.stream_context.transport };
    runtime.grok_context = .{ .transport = runtime.stream_context.transport };
    runtime.google_context = .{
        .transport = runtime.stream_context.transport,
        .route = if (google_plan orelse false) .plan else .api_key,
    };
    if (configured_providers) |json| {
        var context = host_chat_completions.Context.init(alloc, runtime.stream_context.transport, json) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidConfiguredProvider,
        };
        errdefer context.deinit(alloc);
        // Saved sessions record the provider together with its binding.
        runtime.provider = provider.?.bind(context.registry) catch return error.InvalidConfiguredProvider;
        runtime.custom_context = context;
    }
    errdefer if (runtime.custom_context) |*context| context.deinit(alloc);
    runtime.thread = std.Thread.spawn(.{}, Runtime.run, .{runtime}) catch return error.ThreadFailed;
    return runtime;
}

/// The `provider` option's error, naming the built-in providers in catalog order.
const invalid_provider_message: [:0]const u8 = blk: {
    var text: []const u8 = "provider must be ";
    for (provider_catalog.provider_names, 0..) |name, index| {
        text = text ++ (if (index == 0) "" else ", ") ++ "\"" ++ name ++ "\"";
    }
    text = text ++ " or a configured provider's name";
    const terminated = text ++ "\x00";
    break :blk terminated[0..text.len :0];
};

fn throwCreateError(env: c.napi_env, err: CreateError) c.napi_value {
    return switch (err) {
        error.JavaScriptException => null,
        error.TooManyRuntimes => throw(env, "LIBFX_NATIVE_LIMIT", "too many active native runtimes"),
        error.InvalidApiKey => throw(env, "LIBFX_INVALID_ARGUMENT", "apiKey is required and must be a bounded string"),
        error.InvalidProvider => throw(env, "LIBFX_INVALID_ARGUMENT", invalid_provider_message.ptr),
        error.InvalidGooglePlan => throw(env, "LIBFX_INVALID_ARGUMENT", "googlePlan must be a boolean and needs provider \"google\""),
        error.InvalidConfiguredProvider => throw(env, "LIBFX_INVALID_ARGUMENT", "configuredProviders must validly define the selected provider, without credentials"),
        error.InvalidModel => throw(env, "LIBFX_INVALID_ARGUMENT", "model must be a bounded string"),
        error.InvalidEffort => throw(env, "LIBFX_INVALID_ARGUMENT", "effort must be a bounded string"),
        error.InvalidFast => throw(env, "LIBFX_INVALID_ARGUMENT", "fast must be a boolean"),
        error.InvalidUltrafast => throw(env, "LIBFX_INVALID_ARGUMENT", "ultrafast must be a boolean"),
        error.InvalidHome => throw(env, "LIBFX_INVALID_ARGUMENT", "home is required and must be a bounded absolute path"),
        error.InvalidWorkspaceRoot => throw(env, "LIBFX_INVALID_ARGUMENT", "workspaceRoot is required and must be a bounded absolute path"),
        error.InvalidGatewayUrl => throw(env, "LIBFX_INVALID_ARGUMENT", "gatewayChatUrl must be a bounded string"),
        error.OutOfMemory => throw(env, "LIBFX_NATIVE_OOM", "could not allocate native runtime"),
        error.ThreadFailed => throw(env, "LIBFX_NATIVE_THREAD", "could not start native runtime thread"),
        error.ReadyChannelFailed => throw(env, "LIBFX_NATIVE_IO", "could not create native readiness channel"),
    };
}

fn finalizeRuntimeHandle(env: c.napi_env, data: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    const handle: *RuntimeHandle = @ptrCast(@alignCast(data orelse return));
    handle.unregisterCleanup(env);
    handle.destroy();
    std.heap.c_allocator.destroy(handle);
}

fn createCore(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argv: [1]c.napi_value = undefined;
    if (!callbackArgs(env, info, &argv)) return null;
    const runtime = createRuntime(env, argv[0]) catch |err| return throwCreateError(env, err);
    var runtime_owned = true;
    defer if (runtime_owned) runtime.deinit();
    const handle = std.heap.c_allocator.create(RuntimeHandle) catch
        return throw(env, "LIBFX_NATIVE_OOM", "could not allocate runtime handle");
    var handle_owned = true;
    defer if (handle_owned) {
        handle.unregisterCleanup(env);
        std.heap.c_allocator.destroy(handle);
    };
    handle.* = .{ .runtime = runtime, .cleanup_hook_registered = false };

    if (!statusOk(
        env,
        c.napi_add_env_cleanup_hook(env, cleanupRuntimeHandle, handle),
        "could not register native runtime cleanup",
    )) return null;
    handle.cleanup_hook_registered = true;

    var result: c.napi_value = undefined;
    if (!statusOk(env, c.napi_create_object(env, &result), "could not create runtime handle")) return null;
    if (!statusOk(
        env,
        c.napi_type_tag_object(env, result, &runtime_handle_type_tag),
        "could not brand runtime handle",
    )) return null;
    if (!statusOk(
        env,
        c.napi_wrap(env, result, handle, finalizeRuntimeHandle, null, null),
        "could not attach native runtime",
    )) return null;
    runtime_owned = false;
    handle_owned = false;
    return result;
}

fn runtimeHandleArg(env: c.napi_env, info: c.napi_callback_info, argv: []c.napi_value) ?*RuntimeHandle {
    if (!callbackArgs(env, info, argv)) return null;
    var branded = false;
    if (!statusOk(
        env,
        c.napi_check_object_type_tag(env, argv[0], &runtime_handle_type_tag, &branded),
        "could not validate runtime handle",
    )) return null;
    if (!branded) {
        _ = c.napi_throw_type_error(env, "LIBFX_INVALID_ARGUMENT", "invalid runtime handle");
        return null;
    }
    var context: ?*anyopaque = null;
    if (!statusOk(env, c.napi_unwrap(env, argv[0], &context), "invalid runtime handle")) return null;
    return @ptrCast(@alignCast(context orelse return null));
}

fn lockRuntime(env: c.napi_env, handle: *RuntimeHandle) ?*Runtime {
    handle.mutex.lockUncancelable(io_mod.getIo());
    const runtime = handle.runtime orelse {
        handle.mutex.unlock(io_mod.getIo());
        _ = c.napi_throw_error(env, "LIBFX_NATIVE_CLOSED", "native runtime is closed");
        return null;
    };
    return runtime;
}

fn unlockRuntime(handle: *RuntimeHandle) void {
    handle.mutex.unlock(io_mod.getIo());
}

fn takeCoreReadyFd(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argv: [1]c.napi_value = undefined;
    const handle = runtimeHandleArg(env, info, &argv) orelse return null;
    const runtime = lockRuntime(env, handle) orelse return null;
    defer unlockRuntime(handle);
    const reader = runtime.ready.reader orelse
        return throw(env, "LIBFX_INVALID_ARGUMENT", "readiness descriptor already transferred");
    var value: c.napi_value = undefined;
    if (!statusOk(env, c.napi_create_int32(env, reader, &value), "could not transfer readiness descriptor")) return null;
    runtime.ready.reader = null;
    return value;
}

fn positiveIntArg(comptime T: type, env: c.napi_env, value: c.napi_value, message: [*:0]const u8) ?T {
    var number: f64 = 0;
    if (c.napi_get_value_double(env, value, &number) != c.napi_ok or
        !std.math.isFinite(number) or
        number < 1 or
        number > @as(f64, @floatFromInt(std.math.maxInt(T))) or
        @floor(number) != number)
    {
        _ = c.napi_throw_type_error(env, "LIBFX_INVALID_ARGUMENT", message);
        return null;
    }
    return @intFromFloat(number);
}

fn fetch_handle_arg(env: c.napi_env, value: c.napi_value) ?fetch_state.Handle {
    return positiveIntArg(fetch_state.Handle, env, value, "fetch handle must be a positive int32");
}

fn fetch_operation_value(env: c.napi_env, result: FetchOperationResult) c.napi_value {
    var value: c.napi_value = undefined;
    if (!statusOk(env, c.napi_create_uint32(env, @backingInt(result), &value), "could not create fetch operation result")) return null;
    return value;
}

fn writeCore(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argv: [2]c.napi_value = undefined;
    const handle = runtimeHandleArg(env, info, &argv) orelse return null;
    const runtime = lockRuntime(env, handle) orelse return null;
    defer unlockRuntime(handle);
    var data: ?*anyopaque = null;
    var len: usize = 0;
    if (!statusOk(env, c.napi_get_buffer_info(env, argv[1], &data, &len), "write() requires a Buffer")) return null;
    const bytes = if (len == 0) &.{} else @as([*]const u8, @ptrCast(data orelse return throw(env, "LIBFX_NATIVE_IO", "Buffer data is unavailable")))[0..len];
    runtime.input.write(runtime.alloc, bytes) catch |err| return switch (err) {
        error.InputClosed => throw(env, "LIBFX_NATIVE_CLOSED", "native runtime input is closed"),
        error.InputQueueFull => throw(env, "LIBFX_NATIVE_BACKPRESSURE", "native runtime input queue is full"),
        error.OutOfMemory => throw(env, "LIBFX_NATIVE_OOM", "could not queue native input"),
    };
    var value: c.napi_value = undefined;
    _ = c.napi_get_undefined(env, &value);
    return value;
}

fn closeCore(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argv: [1]c.napi_value = undefined;
    const handle = runtimeHandleArg(env, info, &argv) orelse return null;
    const runtime = lockRuntime(env, handle) orelse return null;
    defer unlockRuntime(handle);
    runtime.closeInput();
    var value: c.napi_value = undefined;
    _ = c.napi_get_undefined(env, &value);
    return value;
}

fn drainCore(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    return drainCoreImpl(env, info, false);
}

fn drainCoreControl(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    return drainCoreImpl(env, info, true);
}

fn drainCoreImpl(env: c.napi_env, info: c.napi_callback_info, control_only: bool) c.napi_value {
    var argv: [1]c.napi_value = undefined;
    const handle = runtimeHandleArg(env, info, &argv) orelse return null;
    const runtime = lockRuntime(env, handle) orelse return null;
    defer unlockRuntime(handle);
    const queue, const len = runtime.pickDrain(control_only) catch
        return throw(env, "LIBFX_NATIVE_IO", "native output delivery failed");
    var value: c.napi_value = undefined;
    var data: ?*anyopaque = null;
    if (!statusOk(env, c.napi_create_buffer(env, len, &data, &value), "could not allocate output Buffer")) return null;
    if (len == 0) return value;
    const written = queue.drain(@as([*]u8, @ptrCast(data.?))[0..len]);
    if (written != len) return throw(env, "LIBFX_NATIVE_IO", "native output changed while draining");
    return value;
}

fn takeCoreFetch(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argv: [1]c.napi_value = undefined;
    const handle = runtimeHandleArg(env, info, &argv) orelse return null;
    const runtime = lockRuntime(env, handle) orelse return null;
    const io = io_mod.getIo();
    runtime.fetch.mutex.lockUncancelable(io);
    const decision = fetch_state.decide(runtime.fetch.phase, .take_request);
    if (decision.action != .applied) {
        runtime.fetch.mutex.unlock(io);
        unlockRuntime(handle);
        return nullValue(env);
    }
    const request_bytes = runtime.fetch.request;
    runtime.fetch.request = .empty;
    var body_bytes = runtime.fetch.request_body;
    runtime.fetch.request_body = .empty;
    runtime.fetch.phase = decision.phase;
    runtime.fetch.mutex.unlock(io);
    unlockRuntime(handle);
    defer secret.zeroAndFree(std.heap.c_allocator, request_bytes.allocatedSlice());
    defer body_bytes.deinit(std.heap.c_allocator);
    var delivered = false;
    defer if (!delivered) {
        handle.mutex.lockUncancelable(io);
        defer unlockRuntime(handle);
        if (handle.runtime) |active| _ = active.fetch.completeResponse(.{ .fail = decision.phase.awaiting_response });
    };
    // `request` is the JSON metadata record; `body` is the raw request body.
    var value: c.napi_value = undefined;
    if (!statusOk(env, c.napi_create_object(env, &value), "could not allocate fetch request")) return null;
    const request = bufferFromBytes(env, request_bytes.items, "could not allocate fetch request Buffer") orelse return null;
    const body = bufferFromBytes(env, body_bytes.items, "could not allocate fetch body Buffer") orelse return null;
    const attrs: c.napi_property_attributes = @intCast(c.napi_writable | c.napi_enumerable | c.napi_configurable);
    const props = [_]c.napi_property_descriptor{
        .{ .utf8name = "request", .value = request, .attributes = attrs },
        .{ .utf8name = "body", .value = body, .attributes = attrs },
    };
    if (!statusOk(env, c.napi_define_properties(env, value, props.len, &props), "could not publish fetch request")) return null;
    delivered = true;
    return value;
}

fn nullValue(env: c.napi_env) c.napi_value {
    var value: c.napi_value = undefined;
    _ = c.napi_get_null(env, &value);
    return value;
}

fn undefinedValue(env: c.napi_env) c.napi_value {
    var value: c.napi_value = undefined;
    _ = c.napi_get_undefined(env, &value);
    return value;
}

/// Copies `bytes` into a new Node Buffer. Returns null after throwing.
fn bufferFromBytes(env: c.napi_env, bytes: []const u8, message: [*:0]const u8) c.napi_value {
    var value: c.napi_value = undefined;
    var data: ?*anyopaque = null;
    if (!statusOk(env, c.napi_create_buffer(env, bytes.len, &data, &value), message)) return null;
    if (bytes.len > 0) @memcpy(@as([*]u8, @ptrCast(data.?))[0..bytes.len], bytes);
    return value;
}

fn attachmentIdArg(env: c.napi_env, value: c.napi_value) ?host_attachments.Id {
    return positiveIntArg(host_attachments.Id, env, value, "attachment id must be a positive uint32");
}

fn writeCoreAttachment(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argv: [3]c.napi_value = undefined;
    const handle = runtimeHandleArg(env, info, &argv) orelse return null;
    const id = attachmentIdArg(env, argv[1]) orelse return null;
    const runtime = lockRuntime(env, handle) orelse return null;
    defer unlockRuntime(handle);
    var data: ?*anyopaque = null;
    var len: usize = 0;
    if (!statusOk(env, c.napi_get_buffer_info(env, argv[2], &data, &len), "writeCoreAttachment() requires a Buffer")) return null;
    const bytes = if (len == 0) &.{} else @as([*]const u8, @ptrCast(data orelse return throw(env, "LIBFX_NATIVE_IO", "Buffer data is unavailable")))[0..len];
    runtime.attachments.write(id, bytes) catch |err| return switch (err) {
        error.AttachmentExists => throw(env, "LIBFX_INVALID_ARGUMENT", "attachment id is already pending"),
        error.AttachmentTooLarge => throw(env, "LIBFX_INVALID_ARGUMENT", "attachment exceeds the native attachment limit"),
        error.AttachmentTableFull => throw(env, "LIBFX_NATIVE_BACKPRESSURE", "native attachment table is full"),
        error.OutOfMemory => throw(env, "LIBFX_NATIVE_OOM", "could not store native attachment"),
    };
    return undefinedValue(env);
}

fn takeCoreAttachment(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argv: [2]c.napi_value = undefined;
    const handle = runtimeHandleArg(env, info, &argv) orelse return null;
    const id = attachmentIdArg(env, argv[1]) orelse return null;
    const runtime = lockRuntime(env, handle) orelse return null;
    defer unlockRuntime(handle);
    const bytes = runtime.attachments.takeOutbound(id) orelse return nullValue(env);
    defer std.heap.c_allocator.free(bytes);
    return bufferFromBytes(env, bytes, "could not allocate attachment Buffer");
}

fn discardCoreAttachments(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argv: [1]c.napi_value = undefined;
    const handle = runtimeHandleArg(env, info, &argv) orelse return null;
    const runtime = lockRuntime(env, handle) orelse return null;
    defer unlockRuntime(handle);
    runtime.attachments.discardInbound();
    return undefinedValue(env);
}

fn coreFetchActive(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argv: [2]c.napi_value = undefined;
    const runtime_handle = runtimeHandleArg(env, info, &argv) orelse return null;
    const fetch_handle = fetch_handle_arg(env, argv[1]) orelse return null;
    const runtime = lockRuntime(env, runtime_handle) orelse return null;
    defer unlockRuntime(runtime_handle);
    var value: c.napi_value = undefined;
    _ = c.napi_get_boolean(env, runtime.fetch.is_active(fetch_handle), &value);
    return value;
}

fn coreFetchDisposition(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argv: [2]c.napi_value = undefined;
    const runtime_handle = runtimeHandleArg(env, info, &argv) orelse return null;
    const fetch_handle = fetch_handle_arg(env, argv[1]) orelse return null;
    const runtime = lockRuntime(env, runtime_handle) orelse return null;
    defer unlockRuntime(runtime_handle);
    const disposition = runtime.fetch.disposition(fetch_handle);
    var value: c.napi_value = undefined;
    if (!statusOk(env, c.napi_create_int32(env, @backingInt(disposition), &value), "could not query fetch disposition")) return null;
    return value;
}

fn startCoreFetchResponse(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argv: [3]c.napi_value = undefined;
    const runtime_handle = runtimeHandleArg(env, info, &argv) orelse return null;
    const fetch_handle = fetch_handle_arg(env, argv[1]) orelse return null;
    const runtime = lockRuntime(env, runtime_handle) orelse return null;
    defer unlockRuntime(runtime_handle);
    const status = fetch_status_arg(env, argv[2]) orelse return null;
    return fetch_operation_value(env, runtime.fetch.startResponse(fetch_handle, status, -1));
}

/// Like `startCoreFetchResponse`, and also publishes the response's
/// Retry-After in whole seconds, or -1 when it has none. A separate export so
/// a loader can tell whether the addon takes it.
fn startCoreFetchResponseWithRetryAfter(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argv: [4]c.napi_value = undefined;
    const runtime_handle = runtimeHandleArg(env, info, &argv) orelse return null;
    const fetch_handle = fetch_handle_arg(env, argv[1]) orelse return null;
    const runtime = lockRuntime(env, runtime_handle) orelse return null;
    defer unlockRuntime(runtime_handle);
    const status = fetch_status_arg(env, argv[2]) orelse return null;
    var seconds: f64 = 0;
    if (c.napi_get_value_double(env, argv[3], &seconds) != c.napi_ok or
        !std.math.isFinite(seconds) or
        seconds < -1 or
        seconds > @as(f64, @floatFromInt(std.math.maxInt(i32))) or
        @floor(seconds) != seconds)
    {
        _ = c.napi_throw_type_error(env, "LIBFX_INVALID_ARGUMENT", "fetch Retry-After must be -1 or a non-negative int32");
        return null;
    }
    return fetch_operation_value(env, runtime.fetch.startResponse(fetch_handle, status, @intFromFloat(seconds)));
}

fn fetch_status_arg(env: c.napi_env, value: c.napi_value) ?u16 {
    var status: u32 = 0;
    if (c.napi_get_value_uint32(env, value, &status) != c.napi_ok or status > std.math.maxInt(u16)) {
        _ = throw(env, "LIBFX_INVALID_ARGUMENT", "fetch response status must be a uint16");
        return null;
    }
    return @intCast(status);
}

fn pushCoreFetchResponse(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argv: [3]c.napi_value = undefined;
    const runtime_handle = runtimeHandleArg(env, info, &argv) orelse return null;
    const fetch_handle = fetch_handle_arg(env, argv[1]) orelse return null;
    const runtime = lockRuntime(env, runtime_handle) orelse return null;
    defer unlockRuntime(runtime_handle);
    var data: ?*anyopaque = null;
    var len: usize = 0;
    if (!statusOk(env, c.napi_get_buffer_info(env, argv[2], &data, &len), "fetch response chunk requires a Buffer")) return null;
    const bytes = if (len == 0) &.{} else @as([*]const u8, @ptrCast(data.?))[0..len];
    const result = runtime.fetch.pushResponse(fetch_handle, bytes) catch
        return throw(env, "LIBFX_NATIVE_OOM", "could not queue fetch response");
    return fetch_operation_value(env, result);
}

fn finishCoreFetch(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argv: [2]c.napi_value = undefined;
    const runtime_handle = runtimeHandleArg(env, info, &argv) orelse return null;
    const fetch_handle = fetch_handle_arg(env, argv[1]) orelse return null;
    const runtime = lockRuntime(env, runtime_handle) orelse return null;
    defer unlockRuntime(runtime_handle);
    return fetch_operation_value(env, runtime.fetch.completeResponse(.{ .finish = fetch_handle }));
}

fn failCoreFetch(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argv: [2]c.napi_value = undefined;
    const runtime_handle = runtimeHandleArg(env, info, &argv) orelse return null;
    const fetch_handle = fetch_handle_arg(env, argv[1]) orelse return null;
    const runtime = lockRuntime(env, runtime_handle) orelse return null;
    defer unlockRuntime(runtime_handle);
    return fetch_operation_value(env, runtime.fetch.completeResponse(.{ .fail = fetch_handle }));
}

fn abortCoreFetch(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argv: [1]c.napi_value = undefined;
    const handle = runtimeHandleArg(env, info, &argv) orelse return null;
    const runtime = lockRuntime(env, handle) orelse return null;
    defer unlockRuntime(handle);
    runtime.abortHostEffects();
    var value: c.napi_value = undefined;
    _ = c.napi_get_undefined(env, &value);
    return value;
}

fn coreExited(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argv: [1]c.napi_value = undefined;
    const handle = runtimeHandleArg(env, info, &argv) orelse return null;
    const runtime = lockRuntime(env, handle) orelse return null;
    defer unlockRuntime(handle);
    var value: c.napi_value = undefined;
    _ = c.napi_get_boolean(env, runtime.exited.load(.seq_cst), &value);
    return value;
}

fn coreExitCode(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argv: [1]c.napi_value = undefined;
    const handle = runtimeHandleArg(env, info, &argv) orelse return null;
    const runtime = lockRuntime(env, handle) orelse return null;
    defer unlockRuntime(handle);
    var value: c.napi_value = undefined;
    _ = c.napi_create_uint32(env, runtime.exit_code.load(.seq_cst), &value);
    return value;
}

fn destroyCore(env: c.napi_env, info: c.napi_callback_info) callconv(.c) c.napi_value {
    var argv: [1]c.napi_value = undefined;
    const handle = runtimeHandleArg(env, info, &argv) orelse return null;
    handle.unregisterCleanup(env);
    handle.destroy();
    var value: c.napi_value = undefined;
    _ = c.napi_get_undefined(env, &value);
    return value;
}

fn exportFunction(env: c.napi_env, exports: c.napi_value, name: [*:0]const u8, callback: c.napi_callback) bool {
    var function: c.napi_value = undefined;
    if (!statusOk(env, c.napi_create_function(env, name, c.NAPI_AUTO_LENGTH, callback, null, &function), "could not create addon function")) return false;
    return statusOk(env, c.napi_set_named_property(env, exports, name, function), "could not export addon function");
}

export fn napi_register_module_v1(env: c.napi_env, exports: c.napi_value) callconv(.c) c.napi_value {
    ensureThreadedIo();
    var api_version: c.napi_value = undefined;
    if (!statusOk(env, c.napi_create_uint32(env, 4, &api_version), "could not create API version")) return null;
    if (!statusOk(env, c.napi_set_named_property(env, exports, "libfxApiVersion", api_version), "could not export API version")) return null;
    var supports_ultrafast: c.napi_value = undefined;
    if (!statusOk(env, c.napi_get_boolean(env, true, &supports_ultrafast), "could not create ultrafast capability")) return null;
    if (!statusOk(env, c.napi_set_named_property(env, exports, "supportsUltrafast", supports_ultrafast), "could not export ultrafast capability")) return null;
    var supports_codex: c.napi_value = undefined;
    if (!statusOk(env, c.napi_get_boolean(env, true, &supports_codex), "could not create Codex capability")) return null;
    if (!statusOk(env, c.napi_set_named_property(env, exports, "supportsCodex", supports_codex), "could not export Codex capability")) return null;
    var supports_grok: c.napi_value = undefined;
    if (!statusOk(env, c.napi_get_boolean(env, true, &supports_grok), "could not create Grok capability")) return null;
    if (!statusOk(env, c.napi_set_named_property(env, exports, "supportsGrok", supports_grok), "could not export Grok capability")) return null;
    var supports_google: c.napi_value = undefined;
    if (!statusOk(env, c.napi_get_boolean(env, true, &supports_google), "could not create Google capability")) return null;
    if (!statusOk(env, c.napi_set_named_property(env, exports, "supportsGoogle", supports_google), "could not export Google capability")) return null;
    var supports_google_plan: c.napi_value = undefined;
    if (!statusOk(env, c.napi_get_boolean(env, true, &supports_google_plan), "could not create Google plan capability")) return null;
    if (!statusOk(env, c.napi_set_named_property(env, exports, "supportsGooglePlan", supports_google_plan), "could not export Google plan capability")) return null;
    var supports_configured: c.napi_value = undefined;
    if (!statusOk(env, c.napi_get_boolean(env, true, &supports_configured), "could not create configured provider capability")) return null;
    if (!statusOk(env, c.napi_set_named_property(env, exports, "supportsConfiguredProvider", supports_configured), "could not export configured provider capability")) return null;
    if (!exportFunction(env, exports, "createCore", createCore)) return null;
    if (!exportFunction(env, exports, "takeCoreReadyFd", takeCoreReadyFd)) return null;
    if (!exportFunction(env, exports, "writeCore", writeCore)) return null;
    if (!exportFunction(env, exports, "closeCore", closeCore)) return null;
    if (!exportFunction(env, exports, "drainCore", drainCore)) return null;
    if (!exportFunction(env, exports, "drainCoreControl", drainCoreControl)) return null;
    if (!exportFunction(env, exports, "writeCoreAttachment", writeCoreAttachment)) return null;
    if (!exportFunction(env, exports, "takeCoreAttachment", takeCoreAttachment)) return null;
    if (!exportFunction(env, exports, "discardCoreAttachments", discardCoreAttachments)) return null;
    if (!exportFunction(env, exports, "takeCoreFetch", takeCoreFetch)) return null;
    if (!exportFunction(env, exports, "coreFetchActive", coreFetchActive)) return null;
    if (!exportFunction(env, exports, "coreFetchDisposition", coreFetchDisposition)) return null;
    if (!exportFunction(env, exports, "startCoreFetchResponse", startCoreFetchResponse)) return null;
    if (!exportFunction(env, exports, "startCoreFetchResponseWithRetryAfter", startCoreFetchResponseWithRetryAfter)) return null;
    if (!exportFunction(env, exports, "pushCoreFetchResponse", pushCoreFetchResponse)) return null;
    if (!exportFunction(env, exports, "finishCoreFetch", finishCoreFetch)) return null;
    if (!exportFunction(env, exports, "failCoreFetch", failCoreFetch)) return null;
    if (!exportFunction(env, exports, "abortCoreFetch", abortCoreFetch)) return null;
    if (!exportFunction(env, exports, "coreExited", coreExited)) return null;
    if (!exportFunction(env, exports, "coreExitCode", coreExitCode)) return null;
    if (!exportFunction(env, exports, "destroyCore", destroyCore)) return null;
    return exports;
}
