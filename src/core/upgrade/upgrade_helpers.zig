const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const poll_once = @import("../shared/poll_once.zig");
const self_exe = @import("../shared/self_exe.zig");
const process_group = @import("../shared/process_group.zig");
const testing_close_hold = @import("../shared/testing_close_hold.zig");
const tls_roots = @import("../shared/tls_roots.zig");
const net_proxy = @import("../shared/net_proxy.zig");
const testing_listener = @import("../shared/testing_listener.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const update_target = @import("update_target.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const recv_timeout_sec: i64 = 30;
const max_manifest_bytes: usize = 4096;
const max_archive_bytes: u64 = 64 * 1024 * 1024;
const sig_bytes: usize = 64;
const pinned_keys: [2][2][32]u8 = .{ .{ "\x88\xf8\xd7\x40\x38\x44\x1f\xaa\xeb\xaa\xb7\x13\x2a\xa3\x66\x07\x1b\x2f\x4c\x84\xd4\x5f\x54\x4f\x7a\x80\x8e\xcc\xc9\x91\x0c\x67".*, "\x79\x70\x91\xe8\xeb\x6a\xe8\xf4\x98\xb6\x7c\x6f\x6d\x4c\x28\xdd\x9b\xd3\x99\x22\x3a\x96\x7d\x4c\x2d\x18\xda\xc0\x9c\xf7\x67\x0b".* }, .{ "\x33\xf0\x2f\x54\x81\x90\xd4\x25\x24\x7f\xb9\xc3\x05\x35\x4c\x72\x46\x90\xe6\x06\x8d\xc8\xe7\x54\x74\x02\x45\x67\x8b\x72\x8f\x71".*, "\xb1\xc5\xec\x4e\x9d\x6c\x31\x56\x88\x8e\x16\x5c\xeb\x14\x50\x78\x24\x54\xde\xec\x57\x8a\x83\xf9\x8d\xf9\x07\x87\x50\x1b\xb2\x00".* } };

const Channel = update_target.Channel;
const Target = update_target.Target;

/// How long a transfer may read nothing before it is stopped.
const idle_timeout_ms: i64 = recv_timeout_sec * std.time.ms_per_s;

/// The longest a test waits for a signal before it fails.
const test_wait_seconds = 5;

/// Stops a transfer that reads nothing for its idle timeout, by shutting down
/// the socket it published in a `TransferInterrupt`. A socket receive timeout
/// used to do this, but a blocking read that times out comes back as `EAGAIN`,
/// which std reports as a programmer bug: a Debug build panics on it
/// (RULES.md S6).
const IdleWatch = struct {
    slot: ?*TransferInterrupt = null,
    /// When the transfer last read something, or started, on the monotonic
    /// clock: a wall clock that steps back would stall this wait, and one that
    /// steps forward would stop an active transfer.
    last_ms: std.atomic.Value(i64) = .init(0),
    idle_ms: i64 = idle_timeout_ms,
    stopped: std.atomic.Value(bool) = .init(false),
    /// Set once the watch shut the transfer's socket down. Its reads then end
    /// with an end of stream, which is not an answer that finished: the
    /// transfer must fail rather than keep the bytes it had.
    fired: std.atomic.Value(bool) = .init(false),
    future: ?std.Io.Future(@typeInfo(@TypeOf(run)).@"fn".return_type.?) = null,

    /// How long one wait between checks lasts, so a stop is read promptly.
    const check_ms: u32 = 200;

    fn start(w: *IdleWatch, slot: ?*TransferInterrupt, idle: i64) void {
        const held = slot orelse return;
        w.* = .{ .slot = held, .idle_ms = idle, .last_ms = .init(io_mod.awakeMilliTimestamp()) };
        w.future = io_mod.getIo().concurrent(run, .{w}) catch null;
    }

    /// Says the transfer is still reading, so a slow answer is not stopped.
    fn touch(w: *IdleWatch) void {
        if (w.slot == null) return;
        w.last_ms.store(io_mod.awakeMilliTimestamp(), .release);
    }

    fn stop(w: *IdleWatch) void {
        w.stopped.store(true, .release);
        // The transfer has its answer; a cancel that does not land fails nothing.
        if (w.future) |*f| f.cancel(io_mod.getIo()) catch {};
        w.future = null;
    }

    fn run(w: *IdleWatch) std.Io.Cancelable!void {
        const io = io_mod.getIo();
        while (!w.stopped.load(.acquire)) {
            // The wait between checks, so a stop is read within one of them.
            try io.sleep(.{ .nanoseconds = @as(i96, check_ms) * std.time.ns_per_ms }, .awake);
            if (w.stopped.load(.acquire)) return;
            if (io_mod.awakeMilliTimestamp() - w.last_ms.load(.monotonic) < w.idle_ms) continue;
            const slot = w.slot orelse return;
            // A socket that is not published yet cannot be shut down, and one
            // whose transfer just read something is no stall: keep watching.
            if (!slot.interruptMarking(&w.fired, &w.last_ms, w.idle_ms)) continue;
            return;
        }
    }
};

pub const cdn_base = "https://releases.fx.sh";

pub fn resolveCdnBase() []const u8 {
    if (io_mod.getenv("FX_TEST_UPGRADE_BASE_URL")) |url| {
        if (isLoopbackE2eUpgradeBase(url)) return url;
    }
    return cdn_base;
}

fn isLoopbackE2eUpgradeBase(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") or
        uri.user != null or
        uri.password != null or
        uri.port == null or
        !uri.path.isEmpty() or
        uri.query != null or
        uri.fragment != null)
    {
        return false;
    }

    const host_component = uri.host orelse return false;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = host_component.toRaw(&host_buf) catch return false;
    return std.mem.eql(u8, host, "127.0.0.1");
}

pub const platform = platformFromTarget() orelse
    @compileError("unsupported platform for auto-upgrade (requires macOS or Linux, x86_64 or aarch64)");

fn platformFromTarget() ?[]const u8 {
    const os: ?[]const u8 = switch (builtin.target.os.tag) {
        .macos => "macos",
        .linux => "linux",
        else => null,
    };
    const arch: ?[]const u8 = switch (builtin.target.cpu.arch) {
        .x86_64 => "x86_64",
        .aarch64 => "aarch64",
        else => null,
    };
    if (os) |o| {
        if (arch) |a| {
            return o ++ "-" ++ a;
        }
    }
    return null;
}

const check_mode_arg = "__upgrade-check";
const check_subprocess_poll_ms: i64 = 50;
const check_subprocess_reap_grace_ms: i64 = 2 * std.time.ms_per_s;
const subprocess_supported = builtin.target.os.tag == .macos or builtin.target.os.tag == .linux;

pub fn isCheckModeRaw(raw_args: []const [*:0]const u8) bool {
    if (comptime !subprocess_supported) return false;
    return raw_args.len == 3 and
        std.mem.eql(u8, std.mem.sliceTo(raw_args[1], 0), check_mode_arg) and
        Channel.parse(std.mem.sliceTo(raw_args[2], 0)) != null;
}

/// Runs one bounded release check in a short-lived child process so DNS
/// (`getaddrinfo`), TLS roots, and HTTP client pages stay out of the long-lived
/// idle parent process (`RULES.md` D7, RULES A7).
pub fn runCheckMode(raw_args: []const [*:0]const u8) u8 {
    if (comptime !subprocess_supported) return 1;
    if (!isCheckModeRaw(raw_args)) return 1;
    const channel = Channel.parse(std.mem.sliceTo(raw_args[2], 0)) orelse return 1;
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const raw = fetchTargetRaw(scratch.allocator(), channel, resolveCdnBase(), .{}) catch return 1;
    var validated = parseTargetRaw(scratch.allocator(), channel, raw) catch return 1;
    defer validated.deinit(scratch.allocator());
    std.Io.File.stdout().writeStreamingAll(io_mod.getIo(), raw) catch return 1;
    return 0;
}

pub fn fetchTarget(alloc: Allocator, channel: Channel, base_url: []const u8, control: TransferControl) !Target {
    // Run the HTTP client, TLS CA bundle, and raw response reads in a
    // request-scoped page-backed arena so temporary pages return to the OS via
    // munmap instead of staying retained in c_allocator magazines (`RULES.md` A7).
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const raw = try fetchTargetRaw(scratch.allocator(), channel, base_url, control);
    return parseTargetRaw(alloc, channel, raw);
}

/// Runs the release check in a short-lived owned subprocess of the current
/// binary through `process_group.spawn` so macOS/Linux resolver libraries,
/// TLS CA bundles, and HTTP buffers are reclaimed by the OS on exit (`RULES.md` D7).
pub fn fetchTargetInSubprocess(alloc: Allocator, channel: Channel, control: TransferControl) !Target {
    if (comptime !subprocess_supported) return fetchTarget(alloc, channel, resolveCdnBase(), control);
    const exe_path = self_exe.pathForReexec(alloc) catch return error.FetchFailed;
    defer alloc.free(exe_path);
    return fetchTargetFromExecutable(alloc, exe_path, channel, control);
}

fn fetchTargetFromExecutable(
    alloc: Allocator,
    exe_path: []const u8,
    channel: Channel,
    control: TransferControl,
) !Target {
    if (cancelRequested(control.cancel)) return error.Cancelled;
    const io = io_mod.getIo();
    const argv = [_][]const u8{ exe_path, check_mode_arg, channel.label() };
    const spawned = process_group.spawn(io, .{
        .argv = &argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        .pgid = 0,
    }, .{}) catch |err| return switch (err) {
        error.Canceled => error.Cancelled,
        else => error.FetchFailed,
    };
    var child = spawned.child;
    const slot = spawned.slot;
    defer if (child.id != null) process_group.killAndReap(&child, slot, "upgrade-check");

    var stdout_file = child.stdout;
    child.stdout = null;
    defer if (stdout_file) |file| file.close(io);

    const file = stdout_file orelse return error.FetchFailed;
    const max_bytes: usize = switch (channel) {
        .stable => update_target.max_latest_version_bytes,
        .dev => update_target.max_manifest_bytes,
    };
    var out_buf: [update_target.max_manifest_bytes + 1]u8 = undefined;
    var out_len: usize = 0;
    const deadline_ms = io_mod.awakeMilliTimestamp() + idle_timeout_ms;

    while (true) {
        if (cancelRequested(control.cancel)) return error.Cancelled;
        const now_ms = io_mod.awakeMilliTimestamp();
        if (now_ms >= deadline_ms) return error.FetchFailed;
        const wait_ms = @min(check_subprocess_poll_ms, deadline_ms - now_ms);
        var fds = [_]std.posix.pollfd{.{ .fd = file.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        const outcome = poll_once.pollOnce(&fds, wait_ms) catch return error.FetchFailed;
        switch (outcome) {
            .timed_out, .interrupted => continue,
            .ready => {},
        }
        if (cancelRequested(control.cancel)) return error.Cancelled;

        const n_raw = std.posix.system.read(file.handle, out_buf[out_len..].ptr, out_buf.len - out_len);
        const err_code = std.posix.errno(n_raw);
        if (err_code == .INTR) continue;
        if (err_code != .SUCCESS) return error.FetchFailed;
        const n: usize = @intCast(n_raw);
        if (n == 0) break;
        out_len += n;
        if (out_len > max_bytes) return error.FetchFailed;
    }

    if (stdout_file) |open_file| {
        open_file.close(io);
        stdout_file = null;
    }
    const reap_deadline = std.Io.Clock.Timestamp.now(io, .awake).addDuration(.{
        .clock = .awake,
        .raw = .fromMilliseconds(check_subprocess_reap_grace_ms),
    });
    const term = process_group.waitWithDeadline(&child, slot, reap_deadline) catch return error.FetchFailed;
    switch (term) {
        .exited => |code| if (code != 0) return error.FetchFailed,
        else => return error.FetchFailed,
    }
    return parseTargetRaw(alloc, channel, out_buf[0..out_len]);
}

fn fetchTargetRaw(alloc: Allocator, channel: Channel, base_url: []const u8, control: TransferControl) ![]u8 {
    var client = net_proxy.newClient(alloc);
    defer client.deinit();
    const path, const max_bytes = switch (channel) {
        .stable => .{ "latest.txt", update_target.max_latest_version_bytes },
        .dev => .{ "dev.json", update_target.max_manifest_bytes },
    };
    const url = try fmt_rt.allocPrint(alloc, "{s}/{s}", .{ base_url, path });
    defer alloc.free(url);
    return fetchTextBounded(&client, alloc, url, max_bytes, control);
}

fn parseTargetRaw(alloc: Allocator, channel: Channel, raw: []const u8) !Target {
    return switch (channel) {
        .stable => Target.initStable(alloc, raw) catch return error.FetchFailed,
        .dev => Target.parseDevManifest(alloc, raw) catch return error.FetchFailed,
    };
}

pub fn cancelRequested(cancel: ?*const std.atomic.Value(bool)) bool {
    return if (cancel) |flag| flag.load(.acquire) else false;
}

/// Lets one thread interrupt another thread's blocking transfer read. The
/// transfer publishes its socket before first use and clears it before the
/// socket can be closed, both under the mutex, so interrupt() always acts on
/// a live socket or none at all.
pub const TransferInterrupt = struct {
    mutex: std.Io.Mutex = .init,
    handle: ?std.Io.net.Socket.Handle = null,

    fn publish(self: *TransferInterrupt, handle: std.Io.net.Socket.Handle) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        self.handle = handle;
    }

    fn clear(self: *TransferInterrupt) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        self.handle = null;
    }

    /// Shuts the socket down, and says whether there was one to shut: a
    /// transfer that has not published its socket yet cannot be stopped.
    pub fn interrupt(self: *TransferInterrupt) bool {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        const handle = self.handle orelse return false;
        zio.vtable.netShutdown(zio.userdata, handle, .both) catch {};
        return true;
    }

    /// Shuts the socket down, and first marks `fired`: a read that the
    /// shutdown wakes must see the mark, so the transfer fails rather than
    /// reading the end of the stream as its answer.
    fn interruptMarking(self: *TransferInterrupt, fired: *std.atomic.Value(bool), last_ms: *std.atomic.Value(i64), idle_ms: i64) bool {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        const handle = self.handle orelse return false;
        // The wait is decided under this lock: a touch that lands after the
        // check above but before the socket is published is seen here.
        if (io_mod.awakeMilliTimestamp() - last_ms.load(.acquire) < idle_ms) return false;
        // Before the shutdown, so a reader it wakes cannot see the flag clear.
        fired.store(true, .release);
        zio.vtable.netShutdown(zio.userdata, handle, .both) catch {};
        return true;
    }
};

pub const TransferControl = struct {
    cancel: ?*const std.atomic.Value(bool) = null,
    interrupt: ?*TransferInterrupt = null,
};

fn controlCancelled(control: TransferControl) bool {
    return cancelRequested(control.cancel);
}

/// How a body read that a shutdown may have woken ends: the user's cancel
/// first, because a shutdown is a cancel too and a byte already in hand is
/// no answer, and the idle watch's mark second.
const Stop = enum { none, cancelled, stalled };

fn stopReason(control: TransferControl, idle_fired: bool) Stop {
    if (controlCancelled(control)) return .cancelled;
    if (idle_fired) return .stalled;
    return .none;
}

/// Registers the request socket with the interrupt slot; the matching clear
/// runs before the request (and its connection) can be torn down.
fn publishConnection(
    control: TransferControl,
    req: *std.http.Client.Request,
) void {
    const slot = control.interrupt orelse return;
    const conn = req.connection orelse return;
    slot.publish(conn.stream_writer.stream.socket.handle);
}

fn clearConnection(control: TransferControl) void {
    const slot = control.interrupt orelse return;
    slot.clear();
}

/// A loopback test server whose thread accepts one connection, publishes it
/// to `slot`, and reads from it until the slot's interrupt shuts it down.
const InterruptedReadServer = struct {
    server: std.Io.net.Server = undefined,
    slot: TransferInterrupt = .{},
    serving: testing_listener.ServerThread = .{},
    /// Set once the thread has published its connection to `slot`, just
    /// before it reads.
    published: std.atomic.Value(bool) = .init(false),
    woke_ms: std.atomic.Value(i64) = .init(0),
    /// Set once the read woke, so a test waits on it instead of a clock.
    woke: std.Io.Event = .unset,

    /// Listens on a free loopback port and starts the thread. The server
    /// must not move until `deinit` returns.
    fn start(self: *InterruptedReadServer) !void {
        const zio = io_mod.getIo();
        const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        self.server = try addr.listen(zio, .{});
        errdefer self.server.deinit(zio);
        self.serving.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn stop(self: *InterruptedReadServer, limit_ms: u32) !void {
        try self.serving.stop(&self.server, limit_ms);
    }

    /// Stops the thread if the test has not, then closes the listener.
    fn deinit(self: *InterruptedReadServer) void {
        self.stop(5_000) catch {};
        self.server.deinit(io_mod.getIo());
    }

    fn connect(self: *InterruptedReadServer) !std.Io.net.Stream {
        return self.server.socket.address.connect(io_mod.getIo(), .{ .mode = .stream });
    }

    fn run(self: *InterruptedReadServer) void {
        defer self.serving.done.store(true, .seq_cst);
        const z = io_mod.getIo();
        // A listener closed by `deinit` accepts nothing; the test has its
        // result by then.
        const conn = (self.serving.accept(&self.server, z) catch return) orelse return;
        defer self.serving.close(z, conn);
        self.slot.publish(conn.socket.handle);
        defer self.slot.clear();
        self.published.store(true, .seq_cst);
        var buf: [16]u8 = undefined;
        var stream_reader = conn.reader(z, &buf);
        // Blocks until the interrupt shuts the socket down.
        _ = stream_reader.interface.takeByte() catch {};
        self.woke_ms.store(io_mod.milliTimestamp(), .release);
        self.woke.set(z);
    }
};

test "transfer interrupt wakes a blocked socket read" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    var reader: InterruptedReadServer = .{};
    try reader.start();
    defer reader.deinit();
    const client = try reader.connect();
    defer client.close(io_mod.getIo());

    // Interrupt only once the thread holds the connection, so that the
    // interrupt reaches its read.
    if (!testing_listener.waitFor(&reader.published, 5_000)) return error.TestConnectionNotPublished;
    const started_ms = io_mod.milliTimestamp();
    _ = reader.slot.interrupt();
    try reader.stop(5_000);
    const woke_ms = reader.woke_ms.load(.acquire);
    try std.testing.expect(woke_ms != 0);
    try std.testing.expect(woke_ms - started_ms < 2000);

    // Interrupting an idle slot is a no-op.
    _ = reader.slot.interrupt();
}

test "the interrupted read server stops when no client connects" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    var reader: InterruptedReadServer = .{};
    try reader.start();
    defer reader.deinit();
    // Stop it once its thread is waiting for the client that never comes.
    io_mod.sleep(50 * std.time.ns_per_ms);
    try reader.stop(5_000);
    try std.testing.expectEqual(@as(i64, 0), reader.woke_ms.load(.acquire));
}

test "the interrupted read server's stop fails within its limit when no interrupt comes" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const limit_ms = 300;
    var reader: InterruptedReadServer = .{};
    try reader.start();
    defer reader.deinit();
    const client = try reader.connect();
    defer client.close(io_mod.getIo());
    if (!testing_listener.waitFor(&reader.published, 5_000)) return error.TestConnectionNotPublished;

    // Nothing interrupts the read, so only the stop can end it.
    const io = io_mod.getIo();
    const started = std.Io.Clock.Timestamp.now(io, .awake);
    try std.testing.expectError(error.TestThreadStillWaiting, reader.stop(limit_ms));
    const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.toMilliseconds();
    try std.testing.expect(elapsed_ms >= limit_ms);
    try std.testing.expect(elapsed_ms < limit_ms + 1_000);
    try std.testing.expect(reader.woke_ms.load(.acquire) != 0);
}

/// A body that ends before its Content-Length is cut short. A chunked body has
/// no such length, and std already fails a chunked body that ends early.
fn bodyCutShort(content_length: ?u64, chunked: bool, received: u64) bool {
    if (chunked) return false;
    const expected = content_length orelse return false;
    return received < expected;
}

/// Every encoding accepted while a head is read. A redirect head's body is
/// never read, and the final answer's encoding is checked at the end of the
/// redirect loop, so std must not refuse a redirect that names one.
const any_encoding: @FieldType(std.http.Client.Request, "accept_encoding") = @splat(true);

fn fetchTextBounded(
    client: *std.http.Client,
    alloc: Allocator,
    url: []const u8,
    max_bytes: usize,
    control: TransferControl,
) ![]u8 {
    return fetchTextWithin(client, alloc, url, max_bytes, control, idle_timeout_ms) catch |e| if (e == error.NotFound or e == error.TooLarge) error.FetchFailed else e;
}

/// `fetchTextBounded`, waiting at most `idle_ms` for the next bytes.
fn fetchTextWithin(
    client: *std.http.Client,
    alloc: Allocator,
    url: []const u8,
    max_bytes: usize,
    control: TransferControl,
    idle_ms: i64,
) ![]u8 {
    // A caller that gives no slot still needs one to be stopped: this transfer
    // has its own for as long as it runs.
    var local_interrupt: TransferInterrupt = .{};
    const active: TransferControl = .{
        .cancel = control.cancel,
        .interrupt = control.interrupt orelse &local_interrupt,
    };
    var watch: IdleWatch = .{};
    watch.start(active.interrupt, idle_ms);
    defer watch.stop();
    var location_buf: [redirect_location_bytes]u8 = undefined;
    var req: std.http.Client.Request = undefined;
    var response = getFollowingRedirects(client, url, &location_buf, active, &watch, &req) catch |err| return switch (err) {
        error.Failed => error.FetchFailed,
        else => |e| e,
    };
    defer req.deinit();
    defer clearConnection(active);
    if (response.head.status == .not_found or response.head.status == .gone) return error.NotFound;
    if (response.head.status != .ok) return error.FetchFailed;
    if (response.head.content_length) |content_length| {
        if (content_length > max_bytes) return error.TooLarge;
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    var transfer_buf: [4096]u8 = undefined;
    const body_reader = response.reader(&transfer_buf);
    var chunk: [1024]u8 = undefined;
    while (true) {
        if (controlCancelled(active)) return error.Cancelled;
        // One read per arrival: a slow answer still touches the watch, where
        // a read that waited for a whole buffer of it would not.
        var bufs = [_][]u8{&chunk};
        const n = body_reader.readVec(&bufs) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => {
                if (controlCancelled(active)) return error.Cancelled;
                return error.FetchFailed;
            },
        };
        // The cancel is read first here too: a shutdown that woke this read
        // may have been the user's, and a byte already in hand does not make
        // the stall the answer.
        switch (stopReason(active, watch.fired.load(.acquire))) {
            .none => {},
            .cancelled => return error.Cancelled,
            .stalled => return error.FetchFailed,
        }
        if (n == 0) continue;
        watch.touch();
        if (n > max_bytes -| out.writer.buffered().len) return error.TooLarge;
        out.writer.writeAll(chunk[0..n]) catch return error.FetchFailed;
    }
    // A cancel shuts the socket down too, and its read ends the same way, so
    // it is a cancel before the mark is read as a stall.
    switch (stopReason(active, watch.fired.load(.acquire))) {
        .none => {},
        .cancelled => return error.Cancelled,
        .stalled => return error.FetchFailed,
    }
    const chunked = response.head.transfer_encoding != .none;
    if (bodyCutShort(response.head.content_length, chunked, out.writer.buffered().len)) return error.FetchFailed;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

const DownloadProgress = struct {
    ctx: *anyopaque,
    start: *const fn (*anyopaque, ?u64) void,
    update: *const fn (*anyopaque, u64, ?u64) void,
};

/// Request options for every upgrade transfer. Without keep-alive, a refused
/// answer (a wrong status or a body over its limit) closes the connection;
/// with it, `Request.deinit` would read the rest of the body first, up to the
/// receive timeout when the server stalls.
const upgrade_request_options: std.http.Client.RequestOptions = .{
    .headers = .{ .accept_encoding = .{ .override = "identity" } },
    .keep_alive = false,
    // `getFollowingRedirects` follows them. std's own redirect reconnects
    // with `client.connect`, which skips the HTTPS tunnel and the NO_PROXY
    // and loopback rules of `net_proxy`.
    .redirect_behavior = .unhandled,
};

/// The most redirects one upgrade transfer follows, as many as std follows
/// by default.
const max_upgrade_redirects = 3;

/// Room for the redirect locations of one transfer and the URLs resolved
/// from them.
const redirect_location_bytes = 8192;

/// Default port for HTTPS origins when omitted in a URL (RFC 9110 section 4.2.2).
const https_default_port: u16 = 443;

const GetError = error{ Failed, Cancelled, SslCertFileUnusable, UnsafeRedirect };

/// How a request that never opened ends an upgrade transfer. A cancel the
/// person made stays a cancel, so it stops the transfer at once instead of
/// reading as a failed fetch (RULES.md D6).
fn openFailure(err: anyerror) GetError {
    return if (err == error.Canceled) error.Cancelled else error.Failed;
}

/// The statuses fx follows, as std follows them. A 304 is not one, even with a
/// `Location`: it says the answer did not change (RFC 9110 section 15.4.5).
fn isRedirect(status: std.http.Status) bool {
    return switch (status) {
        .moved_permanently, .found, .see_other, .temporary_redirect, .permanent_redirect => true,
        else => false,
    };
}

/// Whether `next` stays on `origin`'s HTTPS scheme, host, and port without URL
/// credentials (RULES S2, RULES S6).
fn sameHttpsOrigin(origin: std.Uri, next: std.Uri) bool {
    if (!std.ascii.eqlIgnoreCase(next.scheme, "https")) return false;
    if (next.user != null or next.password != null) return false;
    if ((origin.port orelse https_default_port) != (next.port orelse https_default_port)) return false;
    var origin_buf: [Io.net.HostName.max_len]u8 = undefined;
    var next_buf: [Io.net.HostName.max_len]u8 = undefined;
    const origin_host = Io.net.HostName.fromUri(origin, &origin_buf) catch return false;
    const next_host = Io.net.HostName.fromUri(next, &next_buf) catch return false;
    return origin_host.eql(next_host);
}

/// Resolves one `Location` header against `current` inside `unused` and stops
/// redirects that leave an HTTPS `origin`'s scheme, host, or port. The returned
/// URI borrows from `current` and the consumed prefix of `unused`.
fn resolveRedirect(origin: std.Uri, current: std.Uri, location: []const u8, unused: *[]u8) GetError!std.Uri {
    if (location.len > unused.len) return error.Failed;
    @memcpy(unused.*[0..location.len], location);
    const next = current.resolveInPlace(location.len, unused) catch return error.Failed;
    if (std.ascii.eqlIgnoreCase(origin.scheme, "https") and !sameHttpsOrigin(origin, next)) {
        return error.UnsafeRedirect;
    }
    return next;
}

/// Sends a GET for `url` in `req` and reads the answer's head, following up
/// to `max_upgrade_redirects` redirects. Each hop is a new request opened with
/// `net_proxy.open`, so it takes the proxy route of its own host, with the
/// receive timeout set and its socket published to `control`. On success the
/// caller owns `req.*`: it clears the published connection, then deinits the
/// request. On error nothing is left open. `location_buf` holds the locations
/// and must outlive `req`, whose URI points into it.
fn getFollowingRedirects(
    client: *std.http.Client,
    url: []const u8,
    location_buf: []u8,
    control: TransferControl,
    watch: *IdleWatch,
    req: *std.http.Client.Request,
) GetError!std.http.Client.Response {
    var uri = std.Uri.parse(url) catch return error.Failed;
    const origin = uri;
    var unused = location_buf;
    var redirects: usize = 0;
    while (true) {
        if (controlCancelled(control)) return error.Cancelled;
        tls_roots.prepareClient(client, uri) catch |err| return switch (err) {
            error.Canceled => error.Cancelled,
            error.SslCertFileUnusable => error.SslCertFileUnusable,
            else => error.Failed,
        };
        req.* = net_proxy.open(client, .GET, uri, upgrade_request_options) catch |err| {
            // The socket is published only after the open returns, so a cancel
            // during the connect shows only as a failed open. An open that
            // fails for a reason other than a cancel is the user's cancel
            // while the user is canceling.
            if (controlCancelled(control)) return error.Cancelled;
            return openFailure(err);
        };
        req.accept_encoding = any_encoding;
        // Before the publish: a slow connect is not a stall, and a socket the
        // watch could kill the moment it appears is no progress at all.
        watch.touch();
        publishConnection(control, req);
        // A cancel that arrived before the head is read sends nothing.
        if (controlCancelled(control)) {
            abandon(control, req);
            return error.Cancelled;
        }
        const response = sendAndReceiveHead(req) catch {
            abandon(control, req);
            // A cancel shuts the socket down, and its head read ends as a
            // failure; it is still the user's cancel.
            if (controlCancelled(control)) return error.Cancelled;
            return error.Failed;
        };
        if (!isRedirect(response.head.status) or redirects == max_upgrade_redirects) {
            // The callers read the bytes as sent, so an answer in another
            // encoding is refused here rather than given to them.
            if (response.head.status == .ok and response.head.content_encoding != .identity) {
                abandon(control, req);
                return error.Failed;
            }
            return response;
        }
        const location = response.head.location orelse return response;
        // The head lives in the connection's buffer, so resolve into `unused`
        // before ending the request.
        const next = resolveRedirect(origin, uri, location, &unused);
        abandon(control, req);
        uri = try next;
        redirects += 1;
    }
}

/// Ends a request whose answer is refused, and the cancel slot that names it,
/// so the client's pool holds nothing of it.
fn abandon(control: TransferControl, req: *std.http.Client.Request) void {
    clearConnection(control);
    req.deinit();
}

fn sendAndReceiveHead(req: *std.http.Client.Request) !std.http.Client.Response {
    try req.sendBodiless();
    return req.receiveHead(&.{});
}

pub fn downloadFileStreaming(client: *std.http.Client, url: []const u8, dest_path: []const u8, control: TransferControl) !void {
    return downloadFileStreamingWithProgress(client, url, dest_path, null, control);
}

pub fn downloadFileStreamingWithProgress(client: *std.http.Client, url: []const u8, dest_path: []const u8, progress: ?DownloadProgress, control: TransferControl) !void {
    return downloadFileWithin(client, url, dest_path, progress, control, idle_timeout_ms);
}

pub noinline fn traceVerify(ev: []const u8, detail: []const u8) void {
    debug_trace.logf("upgrade", "schema=upgrade.verify.v1 event={s} detail={s}", .{ ev, detail });
}

/// `downloadFileStreamingWithProgress`, waiting at most `idle_ms` for the next
/// bytes.
fn downloadFileWithin(client: *std.http.Client, url: []const u8, dest_path: []const u8, progress: ?DownloadProgress, control: TransferControl, idle_ms: i64) !void {
    if (controlCancelled(control)) return error.Cancelled;
    // A caller that gives no slot still needs one to be stopped: this transfer
    // has its own for as long as it runs.
    var local_interrupt: TransferInterrupt = .{};
    const active: TransferControl = .{
        .cancel = control.cancel,
        .interrupt = control.interrupt orelse &local_interrupt,
    };
    var watch: IdleWatch = .{};
    watch.start(active.interrupt, idle_ms);
    defer watch.stop();
    var file = std.Io.Dir.createFileAbsolute(io_mod.getIo(), dest_path, .{}) catch return error.DownloadFailed;
    defer file.close(io_mod.getIo());

    var write_buf: [64 * 1024]u8 = undefined;
    var file_writer: std.Io.File.Writer = .initStreaming(file, io_mod.getIo(), &write_buf);

    traceVerify("upgrade.download.start", "archive");
    var dl_fail: ?[]const u8 = "transfer";
    errdefer emitDlFail(dl_fail, active);
    var location_buf: [redirect_location_bytes]u8 = undefined;
    var req: std.http.Client.Request = undefined;
    var response = getFollowingRedirects(client, url, &location_buf, active, &watch, &req) catch |err| return setDlFail(&dl_fail, if (err == error.Cancelled) null else if (err == error.UnsafeRedirect) "unsafe_redirect" else "transfer", if (err == error.Failed) error.DownloadFailed else err);
    defer req.deinit();
    defer clearConnection(active);
    if (response.head.status != .ok) return error.DownloadFailed;

    const total = response.head.content_length;
    if (total) |t| if (t > max_archive_bytes) return setDlFail(&dl_fail, "too_large", error.DownloadFailed);
    const chunked = response.head.transfer_encoding != .none;
    if (progress) |p| p.start(p.ctx, total);

    var transfer_buf: [4096]u8 = undefined;
    const body_reader = response.reader(&transfer_buf);
    var copy_buf: [64 * 1024]u8 = undefined;
    var downloaded: u64 = 0;
    while (true) {
        if (controlCancelled(active)) return error.Cancelled;
        // One read per arrival: a slow archive still touches the watch, where
        // a read that waited for 64 KiB of it would not.
        var bufs = [_][]u8{&copy_buf};
        const n = body_reader.readVec(&bufs) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => {
                if (controlCancelled(active)) return error.Cancelled;
                return error.DownloadFailed;
            },
        };
        // The cancel is read first here too: a shutdown that woke this read
        // may have been the user's, and a byte already in hand does not make
        // the stall the answer.
        switch (stopReason(active, watch.fired.load(.acquire))) {
            .none => {},
            .cancelled => return error.Cancelled,
            .stalled => return error.DownloadFailed,
        }
        if (n == 0) continue;
        watch.touch();
        if (n > max_archive_bytes -| downloaded) return setDlFail(&dl_fail, "too_large", error.DownloadFailed);
        file_writer.interface.writeAll(copy_buf[0..n]) catch return error.DownloadFailed;
        downloaded += n;
        if (progress) |p| p.update(p.ctx, downloaded, total);
    }

    // A cancel shuts the socket down too, and its read ends the same way, so
    // it is a cancel before the mark is read as a stall.
    switch (stopReason(active, watch.fired.load(.acquire))) {
        .none => {},
        .cancelled => return error.Cancelled,
        .stalled => return error.DownloadFailed,
    }
    if (bodyCutShort(total, chunked, downloaded)) return error.DownloadFailed;
    file_writer.interface.flush() catch return error.DownloadFailed;
}

const VerifyError = error{ SignatureInvalid, SignatureFetchFailed, Cancelled, UnsafeRedirect, OutOfMemory };

fn setDlFail(slot: *?[]const u8, d: ?[]const u8, err: anytype) @TypeOf(err) {
    slot.* = d;
    return err;
}

noinline fn emitDlFail(d: ?[]const u8, active: TransferControl) void {
    if (d) |msg| if (!controlCancelled(active)) traceVerify("upgrade.download.fail", msg);
}

noinline fn failVerify(d: []const u8, err: VerifyError) VerifyError {
    traceVerify(if (err == error.SignatureInvalid) "upgrade.sig.fail" else "upgrade.verify.net_err", d);
    return err;
}

fn keysForChannel(ch: Channel) []const [32]u8 {
    return &(comptime if (@import("build_options").upgrade_test_pubkey) |spec| blk: {
        var out, var it, var i = .{ @as([2][2][32]u8, @splat(@splat(@splat(0)))), std.mem.splitScalar(u8, spec, ','), @as(usize, 0) };
        while (it.next()) |hex| : (i += 1) {
            if (i >= 2 or hex.len != 64) @compileError("invalid -Dupgrade-test-pubkey");
            _ = std.fmt.hexToBytes(&out[i][0], hex) catch @compileError("invalid -Dupgrade-test-pubkey");
        }
        break :blk out;
    } else pinned_keys)[@intFromBool(ch == .dev)];
}

noinline fn verifyManifestSignature(manifest: []const u8, sig_raw: []const u8, keys: []const [32]u8) i8 {
    if (manifest.len == 0 or sig_raw.len != sig_bytes) return -1;
    const sig = std.crypto.sign.Ed25519.Signature.fromBytes(sig_raw[0..sig_bytes].*);
    for (keys, 0..) |*k, i| if (!std.mem.allEqual(u8, k, 0)) {
        const pk = @call(.never_inline, std.crypto.sign.Ed25519.PublicKey.fromBytes, .{k.*}) catch continue;
        if (@call(.never_inline, std.crypto.sign.Ed25519.Signature.verify, .{ sig, manifest, pk })) |_| return @intCast(i) else |_| {}
    };
    return -1;
}

noinline fn extractVerifiedDigest(manifest: []const u8, target: *const Target, plat: []const u8, out: *[64]u8) ?[]const u8 {
    if (target.channel() == .dev and target.build() == 0) return "bad_build";
    var buf: [192]u8 = undefined;
    const hdr = fmt_rt.bufPrint(&buf, "# fx-checksums-v1 channel={s} ref={s} version={s} build={d}", .{ target.channel().label(), target.artifactRef(), target.version(), target.build() }) catch return "bad_header";
    var lines, var hits = .{ std.mem.splitScalar(u8, manifest, '\n'), @as(usize, 0) };
    if (!std.mem.eql(u8, lines.next() orelse "", hdr)) return "bad_header";
    const sfx = fmt_rt.bufPrint(&buf, "  {s}/fx-{s}.tar.gz", .{ target.artifactRef(), plat }) catch return "bad_header";
    while (lines.next()) |line| if (line.len == 64 + sfx.len and std.mem.endsWith(u8, line, sfx)) {
        for (line[0..64]) |c| if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return "bad_header";
        out.* = line[0..64].*;
        hits += 1;
    };
    return if (hits == 1) null else if (hits == 0) "missing_entry" else "duplicate_entry";
}

noinline fn fetchSignedPart(client: *std.http.Client, base: []const u8, ref: []const u8, is_sig: bool, ctrl: TransferControl) VerifyError![]u8 {
    const url = fmt_rt.allocPrint(client.allocator, "{s}/{s}/{s}", .{ base, ref, @as([]const u8, if (is_sig) "SHA256SUMS.sig" else "SHA256SUMS") }) catch return error.OutOfMemory;
    defer client.allocator.free(url);
    return fetchTextWithin(client, client.allocator, url, if (is_sig) sig_bytes else max_manifest_bytes, ctrl, idle_timeout_ms) catch |e| if (e == error.Cancelled) error.Cancelled else if (e == error.OutOfMemory) error.OutOfMemory else if (e == error.NotFound) failVerify(if (is_sig) "missing_sig" else "missing_manifest", error.SignatureInvalid) else if (e == error.TooLarge) failVerify("oversize", error.SignatureInvalid) else if (e == error.UnsafeRedirect) failVerify("unsafe_redirect", error.UnsafeRedirect) else failVerify(if (is_sig) "sig" else "manifest", error.SignatureFetchFailed);
}

pub noinline fn fetchVerifiedDigest(client: *std.http.Client, base: []const u8, target: *const Target, control: TransferControl, out: *[64]u8) VerifyError!void {
    traceVerify("upgrade.sig.start", target.channel().label());
    const manifest = try fetchSignedPart(client, base, target.artifactRef(), false, control);
    defer client.allocator.free(manifest);
    const sig_raw = try fetchSignedPart(client, base, target.artifactRef(), true, control);
    defer client.allocator.free(sig_raw);
    const slot: i8 = if (sig_raw.len == sig_bytes) verifyManifestSignature(manifest, sig_raw, keysForChannel(target.channel())) else -2;
    if (slot >= 0) traceVerify("upgrade.sig.ok", if (slot == 0) "slot0" else "slot1");
    if (if (slot == -2) @as(?[]const u8, "bad_len") else if (slot < 0) "bad_sig" else extractVerifiedDigest(manifest, target, platform, out)) |r| return failVerify(r, error.SignatureInvalid);
}

pub noinline fn verifyFileSha256(file_path: []const u8, expected_hex: *const [64]u8) error{ChecksumMismatch}!void {
    errdefer traceVerify("upgrade.checksum.fail", "mismatch");

    var file = std.Io.Dir.openFileAbsolute(io_mod.getIo(), file_path, .{}) catch return error.ChecksumMismatch;
    defer file.close(io_mod.getIo());

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var r = file.readerStreaming(io_mod.getIo(), &.{});
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const n = r.interface.readSliceShort(&buf) catch return error.ChecksumMismatch;
        hasher.update(buf[0..n]);
        if (n < buf.len) break;
    }
    const digest = hasher.finalResult();
    const actual_hex = bytesToHex(&digest);

    if (!std.crypto.timing_safe.eql([64]u8, actual_hex, expected_hex.*)) return error.ChecksumMismatch;
    traceVerify("upgrade.checksum.ok", "sha256");
}

fn bytesToHex(bytes: *const [32]u8) [64]u8 {
    const charset = "0123456789abcdef";
    var out: [64]u8 = undefined;
    for (bytes, 0..) |b, i| {
        out[i * 2] = charset[b >> 4];
        out[i * 2 + 1] = charset[b & 0x0f];
    }
    return out;
}

pub fn extractTarGz(alloc: Allocator, archive_path: []const u8, dest_dir: []const u8) !void {
    traceVerify("upgrade.extract.start", "tar");
    const result = process_group.runChild(alloc, io_mod.getIo(), .{
        .argv = &.{ "tar", "-xzf", archive_path, "-C", dest_dir },
    }) catch return error.ExtractionFailed;
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);

    switch (result.term) {
        .exited => |code| if (code != 0) return error.ExtractionFailed,
        else => return error.ExtractionFailed,
    }
}

pub fn replaceBinary(alloc: Allocator, new_path: []const u8, target_path: []const u8) !void {
    traceVerify("upgrade.install.start", "replace");
    std.Io.Dir.renameAbsolute(new_path, target_path, io_mod.getIo()) catch {
        io_mod.copyFileAtomic(alloc, new_path, target_path) catch return error.ReplaceFailed;
    };
    traceVerify("upgrade.install.ok", "replace");
}

pub const ExecutablePathError = error{
    SelfExeNotFound,
    PathTooLong,
};

/// The fx installed where this one started (`self_exe.installedPath`), which
/// the update replaces and the restart starts.
pub fn currentExecutablePath(out: []u8) ExecutablePathError![]const u8 {
    return self_exe.installedPath(out) catch |err| switch (err) {
        error.NameTooLong => return error.PathTooLong,
        else => return error.SelfExeNotFound,
    };
}

fn writeTempFile(dir: std.Io.Dir, name: []const u8, content: []const u8) !void {
    var file = try dir.createFile(io_mod.getIo(), name, .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), content);
}

fn readAbsoluteFile(alloc: Allocator, path: []const u8) ![]u8 {
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, 1024 * 1024);
}

test "platform string is valid" {
    try std.testing.expect(platform.len > 0);
    try std.testing.expect(std.mem.find(u8, platform, "-") != null);
}

test "E2E upgrade base accepts only explicit IPv4 loopback origins" {
    try std.testing.expect(isLoopbackE2eUpgradeBase("http://127.0.0.1:1234"));
    try std.testing.expect(!isLoopbackE2eUpgradeBase("https://127.0.0.1:1234"));
    try std.testing.expect(!isLoopbackE2eUpgradeBase("http://127.0.0.1"));
    try std.testing.expect(!isLoopbackE2eUpgradeBase("http://127.0.0.1:80@example.com"));
    try std.testing.expect(!isLoopbackE2eUpgradeBase("http://localhost:1234"));
}

test "production upgrade base uses the fx release domain" {
    try std.testing.expectEqualStrings("https://releases.fx.sh", resolveCdnBase());
}

test "bytesToHex renders lowercase sha256 digest" {
    const bytes: [32]u8 = @splat(0x0f);
    const hex = bytesToHex(&bytes);
    try std.testing.expectEqualStrings(text_utils.repeat("0f", 32), &hex);
}

test "replaceBinary moves replacement over target path" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTempFile(tmp.dir, "fx-old", "old");
    try writeTempFile(tmp.dir, "fx-new", "new");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const new_path = try std.Io.Dir.path.join(alloc, &.{ root, "fx-new" });
    defer alloc.free(new_path);
    const target_path = try std.Io.Dir.path.join(alloc, &.{ root, "fx-old" });
    defer alloc.free(target_path);

    try replaceBinary(alloc, new_path, target_path);

    const replaced = try readAbsoluteFile(alloc, target_path);
    defer alloc.free(replaced);
    try std.testing.expectEqualStrings("new", replaced);
}

test "replaceBinary keeps the target when the copy fallback fails" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTempFile(tmp.dir, "fx-old", "old");
    try tmp.dir.createDirPath(io_mod.getIo(), "fx-new");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const new_path = try std.Io.Dir.path.join(alloc, &.{ root, "fx-new" });
    defer alloc.free(new_path);
    const target_path = try std.Io.Dir.path.join(alloc, &.{ root, "fx-old" });
    defer alloc.free(target_path);

    try std.testing.expectError(error.ReplaceFailed, replaceBinary(alloc, new_path, target_path));

    const kept = try readAbsoluteFile(alloc, target_path);
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("old", kept);
}

test "replaceBinary fallback copy keeps the new binary executable" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTempFile(tmp.dir, "fx-old", "old");
    try tmp.dir.createDirPath(io_mod.getIo(), "fx-src");
    var src_dir = try tmp.dir.openDir(io_mod.getIo(), "fx-src", .{});
    defer src_dir.close(io_mod.getIo());
    try writeTempFile(src_dir, "fx-new", "new");
    try tmp.dir.setFilePermissions(io_mod.getIo(), "fx-src/fx-new", std.Io.File.Permissions.fromMode(0o755), .{});
    const testing_permissions = @import("testing_permissions");
    try testing_permissions.skipIfWritePermissionsBypassed();
    try tmp.dir.setFilePermissions(io_mod.getIo(), "fx-src", std.Io.File.Permissions.fromMode(0o555), .{});
    // Cleanup needs fx-src writable again; if this fails, only the temp dir is left, and cleanup ignores that.
    defer tmp.dir.setFilePermissions(io_mod.getIo(), "fx-src", std.Io.File.Permissions.fromMode(0o755), .{}) catch {};
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const new_path = try std.Io.Dir.path.join(alloc, &.{ root, "fx-src", "fx-new" });
    defer alloc.free(new_path);
    const target_path = try std.Io.Dir.path.join(alloc, &.{ root, "fx-old" });
    defer alloc.free(target_path);

    try replaceBinary(alloc, new_path, target_path);

    // The copy leaves the source in place; a rename would have moved it.
    _ = try src_dir.statFile(io_mod.getIo(), "fx-new", .{});
    const replaced = try tmp.dir.statFile(io_mod.getIo(), "fx-old", .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o755), replaced.permissions.toMode() & 0o777);
}

test "replaceBinary keeps the target when the source is missing" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTempFile(tmp.dir, "fx-old", "old");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const new_path = try std.Io.Dir.path.join(alloc, &.{ root, "fx-new" });
    defer alloc.free(new_path);
    const target_path = try std.Io.Dir.path.join(alloc, &.{ root, "fx-old" });
    defer alloc.free(target_path);

    try std.testing.expectError(error.ReplaceFailed, replaceBinary(alloc, new_path, target_path));

    const kept = try readAbsoluteFile(alloc, target_path);
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("old", kept);
}

/// Serves one raw HTTP answer to one connection on a loopback port, then closes it.
const OneAnswerServer = struct {
    server: std.Io.net.Server = undefined,
    serving: testing_listener.ServerThread = .{},
    answer: []const u8 = "",
    head: [4096]u8 = undefined,
    head_len: usize = 0,
    /// When set, the connection stays open after the answer for up to this long.
    hold_ms: ?u32 = null,
    /// Set when the client closed a held connection before `hold_ms` passed.
    client_closed: std.atomic.Value(bool) = .init(false),

    fn start(self: *OneAnswerServer, answer: []const u8) !void {
        const zio = io_mod.getIo();
        const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        self.server = try addr.listen(zio, .{});
        errdefer self.server.deinit(zio);
        self.answer = answer;
        self.serving.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn url(self: *const OneAnswerServer, alloc: Allocator) ![]u8 {
        return alloc.print("http://127.0.0.1:{d}", .{self.server.socket.address.getPort()});
    }

    fn deinit(self: *OneAnswerServer) void {
        // A server thread that does not stop in time fails no assertion; the test already has its result.
        self.serving.stop(&self.server, 5_000) catch {};
        self.server.deinit(io_mod.getIo());
    }

    fn run(self: *OneAnswerServer) void {
        defer self.serving.done.store(true, .seq_cst);
        const z = io_mod.getIo();
        const conn = (self.serving.accept(&self.server, z) catch return) orelse return;
        defer self.serving.close(z, conn);
        self.readRequestHead(z, conn) catch return;
        var write_buffer: [4096]u8 = undefined;
        var writer = conn.writer(z, &write_buffer);
        writer.interface.writeAll(self.answer) catch return;
        writer.interface.flush() catch return;
        if (self.hold_ms) |limit_ms| self.holdOpen(conn, limit_ms);
    }

    /// Keeps the connection open after the answer until the client closes
    /// it or `limit_ms` passes, like a keep-alive server whose body is still
    /// on its way.
    fn holdOpen(self: *OneAnswerServer, conn: std.Io.net.Stream, limit_ms: u32) void {
        const z = io_mod.getIo();
        const started = std.Io.Clock.Timestamp.now(z, .awake);
        var buf: [64]u8 = undefined;
        var reader = conn.reader(z, &buf);
        var fds = [_]std.posix.pollfd{.{ .fd = conn.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        while (true) {
            const waited_ms = started.durationTo(std.Io.Clock.Timestamp.now(z, .awake)).raw.toMilliseconds();
            if (waited_ms >= limit_ms) return;
            fds[0].revents = 0;
            const ready = std.posix.poll(&fds, @intCast(@as(i64, limit_ms) - waited_ms)) catch return;
            if (ready == 0) return;
            // Readable: a byte or the end of the stream is waiting, so this does not block.
            _ = reader.interface.takeByte() catch |err| {
                if (err == error.EndOfStream) self.client_closed.store(true, .seq_cst);
                return;
            };
        }
    }

    fn readRequestHead(self: *OneAnswerServer, zio: std.Io, conn: std.Io.net.Stream) !void {
        var read_buffer: [1024]u8 = undefined;
        var reader = conn.reader(zio, &read_buffer);
        while (self.head_len < self.head.len) {
            self.head[self.head_len] = try reader.interface.takeByte();
            self.head_len += 1;
            if (std.mem.endsWith(u8, self.head[0..self.head_len], "\r\n\r\n")) return;
        }
        return error.TestRequestTooLarge;
    }

    /// Waits for the server thread to finish, then returns the request head it read.
    fn requestHead(self: *OneAnswerServer) ![]const u8 {
        try self.serving.stop(&self.server, 5_000);
        return self.head[0..self.head_len];
    }
};

/// The `accept-encoding` line of a request head, or empty when there is none.
fn acceptEncodingLine(head: []const u8) []const u8 {
    const start = std.mem.find(u8, head, "\r\naccept-encoding: ") orelse return "";
    const line = head[start + 2 ..];
    const end = std.mem.find(u8, line, "\r\n") orelse return "";
    return line[0..end];
}

test "an upgrade transfer whose request is canceled ends as a cancel" {
    try std.testing.expectEqual(error.Cancelled, openFailure(error.Canceled));
    try std.testing.expectEqual(error.Failed, openFailure(error.ProxyConnectFailed));
    try std.testing.expectEqual(error.Failed, openFailure(error.ConnectionRefused));
}

test "upgrade check follows a redirect head that names an encoding, and refuses a final answer in one" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var version: OneAnswerServer = .{};
    try version.start("HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\n0.4.10\n");
    defer version.deinit();
    const version_base = try version.url(alloc);
    defer alloc.free(version_base);
    // A redirect whose head names gzip, as a CDN may: fx follows it, because
    // it never reads that answer's body.
    const redirect = try alloc.print(
        "HTTP/1.1 302 Found\r\nLocation: {s}/latest.txt\r\nContent-Encoding: gzip\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        .{version_base},
    );
    defer alloc.free(redirect);
    var releases: OneAnswerServer = .{};
    try releases.start(redirect);
    defer releases.deinit();
    const base = try releases.url(alloc);
    defer alloc.free(base);
    var client: std.http.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();
    var target = try fetchTarget(alloc, .stable, base, .{});
    defer target.deinit(alloc);
    try std.testing.expectEqualStrings("0.4.10", target.version());

    // The answer fx does read must be the bytes as sent.
    var encoded: OneAnswerServer = .{};
    try encoded.start("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 7\r\nConnection: close\r\n\r\n0.4.10\n");
    defer encoded.deinit();
    const encoded_base = try encoded.url(alloc);
    defer alloc.free(encoded_base);
    try std.testing.expectError(error.FetchFailed, fetchTarget(alloc, .stable, encoded_base, .{}));
}

test "upgrade check does not follow a 304 that names a location" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var target: OneAnswerServer = .{};
    try target.start("HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\n0.4.10\n");
    defer target.deinit();
    const target_base = try target.url(alloc);
    defer alloc.free(target_base);
    const not_modified = try alloc.print(
        "HTTP/1.1 304 Not Modified\r\nLocation: {s}/latest.txt\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        .{target_base},
    );
    defer alloc.free(not_modified);
    var releases: OneAnswerServer = .{};
    try releases.start(not_modified);
    defer releases.deinit();
    const base = try releases.url(alloc);
    defer alloc.free(base);

    try std.testing.expectError(error.FetchFailed, fetchTarget(alloc, .stable, base, .{}));
    // A 304 says the answer did not change, so nothing after it is asked.
    try std.testing.expectEqualStrings("", try target.requestHead());
}

test "a watch stops a transfer that reads nothing after its idle timeout" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const zio = io_mod.getIo();
    var reader: InterruptedReadServer = .{};
    try reader.start();
    defer reader.deinit();
    const client = try reader.connect();
    defer client.close(zio);
    if (!testing_listener.waitFor(&reader.published, 5_000)) return error.TestConnectionNotPublished;

    var watch: IdleWatch = .{};
    watch.start(&reader.slot, 300);
    defer watch.stop();
    const started = std.Io.Clock.Timestamp.now(zio, .awake);
    // The watch shuts the socket down after 300 ms of no reading, which ends
    // the server's read.
    reader.woke.waitTimeout(zio, .{ .duration = .{ .raw = .fromSeconds(test_wait_seconds), .clock = .awake } }) catch return error.TestWatchNeverFired;
    try std.testing.expect(started.untilNow(zio).raw.toMilliseconds() >= 300);
}

test "a watch leaves a transfer that keeps reading alone" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const zio = io_mod.getIo();
    var reader: InterruptedReadServer = .{};
    try reader.start();
    defer reader.deinit();
    const client = try reader.connect();
    defer client.close(zio);
    if (!testing_listener.waitFor(&reader.published, 5_000)) return error.TestConnectionNotPublished;

    var watch: IdleWatch = .{};
    watch.start(&reader.slot, 400);
    defer watch.stop();
    // A transfer that reads something every 200 ms is never stopped, however
    // long it takes.
    for (0..5) |_| {
        io_mod.sleep(200 * std.time.ns_per_ms);
        watch.touch();
    }
    try std.testing.expectEqual(@as(i64, 0), reader.woke_ms.load(.acquire));
    // Once it reads nothing, the watch stops it.
    reader.woke.waitTimeout(zio, .{ .duration = .{ .raw = .fromSeconds(test_wait_seconds), .clock = .awake } }) catch return error.TestWatchNeverFired;
}

test "upgrade download follows a redirect and saves the archive" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const payload = try alloc.alloc(u8, 500);
    defer alloc.free(payload);
    @memset(payload, 'x');
    const answer = try alloc.print("HTTP/1.1 200 OK\r\nContent-Length: 500\r\nConnection: close\r\n\r\n{s}", .{payload});
    defer alloc.free(answer);
    var archive: OneAnswerServer = .{};
    try archive.start(answer);
    defer archive.deinit();
    const archive_base = try archive.url(alloc);
    defer alloc.free(archive_base);
    const redirect = try alloc.print(
        "HTTP/1.1 302 Found\r\nLocation: {s}/fx.tar.gz\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        .{archive_base},
    );
    defer alloc.free(redirect);
    var releases: OneAnswerServer = .{};
    try releases.start(redirect);
    defer releases.deinit();
    const releases_base = try releases.url(alloc);
    defer alloc.free(releases_base);
    const url = try alloc.print("{s}/fx.tar.gz", .{releases_base});
    defer alloc.free(url);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const dest = try std.Io.Dir.path.join(alloc, &.{ root, "fx.tar.gz" });
    defer alloc.free(dest);
    var client: std.http.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();

    try downloadFileStreaming(&client, url, dest, .{});
    const saved = try readAbsoluteFile(alloc, dest);
    defer alloc.free(saved);
    try std.testing.expectEqual(@as(usize, 500), saved.len);
}

/// A row of loopback servers, each redirecting to the next, whose last one
/// answers the version: `redirects` hops, then the answer.
const Chain = struct {
    alloc: Allocator,
    servers: []OneAnswerServer,
    answers: []?[]u8,
    started: usize = 0,

    fn start(alloc: Allocator, redirects: usize) !Chain {
        const servers = try alloc.alloc(OneAnswerServer, redirects + 1);
        // Both slices belong to the chain from here, and only `deinit` frees
        // them, so a failure partway frees each one exactly once.
        const answers = alloc.alloc(?[]u8, redirects + 1) catch |err| {
            alloc.free(servers);
            return err;
        };
        for (servers) |*server| server.* = .{};
        for (answers) |*answer| answer.* = null;
        // From here on the chain owns both slices, and deinit frees them.
        var chain: Chain = .{ .alloc = alloc, .servers = servers, .answers = answers };
        errdefer chain.deinit();
        // From the last, so each redirect can name the next one's port.
        var index = servers.len;
        while (index > 0) {
            index -= 1;
            if (index == servers.len - 1) {
                try servers[index].start("HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\n0.4.10\n");
                chain.started += 1;
                continue;
            }
            answers[index] = try alloc.print(
                "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:{d}/latest.txt\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                .{servers[index + 1].server.socket.address.getPort()},
            );
            try servers[index].start(answers[index].?);
            chain.started += 1;
        }
        return chain;
    }

    fn url(c: *Chain, alloc: Allocator) ![]u8 {
        return alloc.print("http://127.0.0.1:{d}/latest.txt", .{c.servers[0].server.socket.address.getPort()});
    }

    fn deinit(c: *Chain) void {
        // The servers start from the last one down, so the started ones are
        // the tail. Each is stopped before the text it answers with is freed:
        // its thread reads that text.
        for (c.servers[c.servers.len - c.started ..]) |*server| server.deinit();
        for (c.answers) |answer| if (answer) |a| c.alloc.free(a);
        c.alloc.free(c.answers);
        c.alloc.free(c.servers);
        c.* = undefined;
    }
};

test "upgrade check follows three redirects and refuses a fourth" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var client: std.http.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();

    // Three redirects reach the version.
    var three = try Chain.start(alloc, max_upgrade_redirects);
    defer three.deinit();
    const three_url = try three.url(alloc);
    defer alloc.free(three_url);
    var target = try fetchTarget(alloc, .stable, three_url, .{});
    defer target.deinit(alloc);
    try std.testing.expectEqualStrings("0.4.10", target.version());

    // One more is one too many.
    var four = try Chain.start(alloc, max_upgrade_redirects + 1);
    defer four.deinit();
    const four_url = try four.url(alloc);
    defer alloc.free(four_url);
    try std.testing.expectError(error.FetchFailed, fetchTarget(alloc, .stable, four_url, .{}));
}

test "an upgrade check refuses a redirect that names no location, or one too long to keep" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    // Nothing says where the answer moved.
    var unnamed: OneAnswerServer = .{};
    try unnamed.start("HTTP/1.1 302 Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    defer unnamed.deinit();
    const unnamed_base = try unnamed.url(alloc);
    defer alloc.free(unnamed_base);
    try std.testing.expectError(error.FetchFailed, fetchTarget(alloc, .stable, unnamed_base, .{}));

    // A location longer than the room kept for a location and its URL.
    const long = try alloc.alloc(u8, redirect_location_bytes + 512);
    defer alloc.free(long);
    @memset(long, 'a');
    @memcpy(long[0.."http://127.0.0.1/".len], "http://127.0.0.1/");
    const answer = try alloc.print(
        "HTTP/1.1 302 Found\r\nLocation: {s}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        .{long},
    );
    defer alloc.free(answer);
    var oversized: OneAnswerServer = .{};
    try oversized.start(answer);
    defer oversized.deinit();
    const oversized_base = try oversized.url(alloc);
    defer alloc.free(oversized_base);
    try std.testing.expectError(error.FetchFailed, fetchTarget(alloc, .stable, oversized_base, .{}));
}

/// A server that sends `head`, then a few bytes of body, and then nothing:
/// a transfer that stalls with the socket still open.
fn serveStalledBody(server: *Io.net.Server, head: []const u8, first: []const u8, answered: *std.Io.Event, released: *std.Io.Event, published: *std.atomic.Value(bool)) !void {
    const stream = try server.accept(std.testing.io);
    defer stream.close(std.testing.io);
    var in: [2048]u8 = undefined;
    var r = stream.reader(std.testing.io, &in);
    readRequestHeadAll(&r.interface);
    var out: [4096]u8 = undefined;
    var w = stream.writer(std.testing.io, &out);
    try w.interface.writeAll(head);
    try w.interface.writeAll(first);
    try w.interface.flush();
    answered.set(std.testing.io);
    published.store(true, .release);
    // A cancel from the test's stop ends this wait; the test has its result.
    released.wait(std.testing.io) catch {};
}

fn readRequestHeadAll(r: *Io.Reader) void {
    while (true) {
        const line = r.takeDelimiterInclusive('\n') catch return;
        if (std.mem.eql(u8, line, "\r\n")) return;
    }
}

const StalledBody = struct {
    server: Io.net.Server,
    answered: std.Io.Event = .unset,
    released: std.Io.Event = .unset,
    serving: ?Io.Future(@typeInfo(@TypeOf(serveStalledBody)).@"fn".return_type.?) = null,
    head: []const u8 = "",
    first: []const u8 = "",
    url_buffer: [64]u8 = undefined,
    url: []const u8 = "",

    /// Set once the answer is on the wire.
    published: std.atomic.Value(bool) = .init(false),

    fn start(b: *StalledBody, head: []const u8, first_body: []const u8) !void {
        var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        b.* = .{ .server = try address.listen(std.testing.io, .{ .reuse_address = true }), .head = head, .first = first_body };
        b.url = try std.mem.print(&b.url_buffer, "http://{f}/latest.txt", .{b.server.socket.address});
        b.serving = try std.testing.io.concurrent(serveStalledBody, .{ &b.server, head, first_body, &b.answered, &b.released, &b.published });
    }

    fn stop(b: *StalledBody) void {
        b.released.set(std.testing.io);
        // The test has its result; a server task that does not stop in time
        // fails no assertion.
        if (b.serving) |*f| f.cancel(std.testing.io) catch {};
        b.server.deinit(std.testing.io);
    }
};

/// A server that answers a body of `chunk` bytes every `drip_ms` ms, `times`
/// times: a transfer that keeps arriving slowly.
const DripBody = struct {
    server: Io.net.Server,
    released: std.Io.Event = .unset,
    serving: ?Io.Future(@typeInfo(@TypeOf(serveDripBody)).@"fn".return_type.?) = null,
    url_buffer: [64]u8 = undefined,
    url: []const u8 = "",

    fn start(b: *DripBody, chunk: usize, drip_ms: u32, times: u32) !void {
        var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        b.* = .{ .server = try address.listen(std.testing.io, .{ .reuse_address = true }) };
        b.url = try std.mem.print(&b.url_buffer, "http://{f}/latest.txt", .{b.server.socket.address});
        b.serving = try std.testing.io.concurrent(serveDripBody, .{ &b.server, chunk, drip_ms, times, &b.released });
    }

    fn stop(b: *DripBody) void {
        b.released.set(std.testing.io);
        // The test has its result; a server task that does not stop in time
        // fails no assertion.
        if (b.serving) |*f| f.cancel(std.testing.io) catch {};
        b.server.deinit(std.testing.io);
    }
};

fn serveDripBody(server: *Io.net.Server, chunk: usize, drip_ms: u32, times: u32, released: *std.Io.Event) !void {
    const stream = try server.accept(std.testing.io);
    defer stream.close(std.testing.io);
    var in: [2048]u8 = undefined;
    var r = stream.reader(std.testing.io, &in);
    readRequestHeadAll(&r.interface);
    var out: [4096]u8 = undefined;
    var w = stream.writer(std.testing.io, &out);
    try w.interface.print("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{chunk * times});
    var body: [64]u8 = @splat('a');
    for (0..times) |_| {
        // A client that already has its answer closes; that write failing is
        // not this test's subject.
        w.interface.writeAll(body[0..@min(chunk, body.len)]) catch return;
        w.interface.flush() catch return;
        // The drip's pace is the thing under test: it is slower than the
        // idle limit, and keeps arriving faster than it.
        try std.testing.io.sleep(.fromMilliseconds(drip_ms), .awake);
        if (released.isSet()) return;
    }
}

/// A server that redirects to itself `redirects` times, waiting `delay_ms`
/// before each answer, and then answers the version.
const DelayedRedirect = struct {
    server: Io.net.Server,
    released: std.Io.Event = .unset,
    serving: ?Io.Future(@typeInfo(@TypeOf(serveDelayedRedirect)).@"fn".return_type.?) = null,
    url_buffer: [64]u8 = undefined,
    url: []const u8 = "",

    fn start(r: *DelayedRedirect, redirects: u32, delay_ms: u32) !void {
        var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        r.* = .{ .server = try address.listen(std.testing.io, .{ .reuse_address = true }) };
        r.url = try std.mem.print(&r.url_buffer, "http://{f}/latest.txt", .{r.server.socket.address});
        r.serving = try std.testing.io.concurrent(serveDelayedRedirect, .{ &r.server, redirects, delay_ms, &r.released });
    }

    fn stop(r: *DelayedRedirect) void {
        r.released.set(std.testing.io);
        // The test has its result; a server task that does not stop in time
        // fails no assertion.
        if (r.serving) |*f| f.cancel(std.testing.io) catch {};
        r.server.deinit(std.testing.io);
    }
};

fn serveDelayedRedirect(server: *Io.net.Server, redirects: u32, delay_ms: u32, released: *std.Io.Event) !void {
    for (0..redirects + 1) |hop| {
        const stream = try server.accept(std.testing.io);
        defer stream.close(std.testing.io);
        var in: [2048]u8 = undefined;
        var r = stream.reader(std.testing.io, &in);
        readRequestHeadAll(&r.interface);
        // The hop's delay is the thing under test: shorter than the idle
        // limit, so a chain of them must still finish.
        try std.testing.io.sleep(.fromMilliseconds(delay_ms), .awake);
        if (released.isSet()) return;
        var out: [1024]u8 = undefined;
        var w = stream.writer(std.testing.io, &out);
        if (hop < redirects) {
            try w.interface.writeAll("HTTP/1.1 302 Found\r\nLocation: /latest.txt\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        } else {
            try w.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\n0.4.10\n");
        }
        try w.interface.flush();
    }
}

/// Runs a fetch in its own task and waits for the stalled server's answer, so
/// the test never races the request's head.
fn fetchTextCall(client: *std.http.Client, alloc: Allocator, url: []const u8) anyerror![]u8 {
    return fetchTextWithin(client, alloc, url, 1024, .{}, 150);
}

const DownloadCall = struct {
    client: *std.http.Client,
    url: []const u8,
    dest: []const u8,
};

/// The same for a download, whose result is passed on.
fn downloadCall(args: DownloadCall) anyerror!void {
    return downloadFileWithin(args.client, args.url, args.dest, null, .{}, 150);
}

test "a slot with nothing published stops nothing and marks nothing" {
    var empty: TransferInterrupt = .{};
    var fired: std.atomic.Value(bool) = .init(false);
    var last_ms: std.atomic.Value(i64) = .init(io_mod.awakeMilliTimestamp());
    try std.testing.expect(!empty.interruptMarking(&fired, &last_ms, 100));
    try std.testing.expect(!fired.load(.acquire));
}

test "a slot whose transfer just read something is left alone" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    var reader: InterruptedReadServer = .{};
    try reader.start();
    defer reader.deinit();
    const client = try reader.connect();
    defer client.close(io_mod.getIo());
    if (!testing_listener.waitFor(&reader.published, 5_000)) return error.TestConnectionNotPublished;
    // A wait that started just now is no stall: the socket stays open and the
    // transfer is not marked.
    var fired: std.atomic.Value(bool) = .init(false);
    var last_ms: std.atomic.Value(i64) = .init(io_mod.awakeMilliTimestamp());
    try std.testing.expect(!reader.slot.interruptMarking(&fired, &last_ms, 5_000));
    try std.testing.expect(!fired.load(.acquire));
    // An empty slot stops nothing and marks nothing.
    var empty: TransferInterrupt = .{};
    try std.testing.expect(!empty.interrupt());
    try std.testing.expect(!fired.load(.acquire));
}

test "a download canceled while it reads answers as a cancel, too" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var stalled: StalledBody = undefined;
    try stalled.start("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n", "first bytes");
    defer stalled.stop();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const dest = try std.Io.Dir.path.join(alloc, &.{ root, "fx.tar.gz" });
    defer alloc.free(dest);
    var client: std.http.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();
    var stopping: std.atomic.Value(bool) = .init(false);
    var slot: TransferInterrupt = .{};
    const control: TransferControl = .{ .cancel = &stopping, .interrupt = &slot };
    var task = try io_mod.getIo().concurrent(downloadCancelable, .{ &client, stalled.url, dest, control });
    // A test that fails before the answer leaves nothing running on its stack.
    errdefer _ = task.cancel(io_mod.getIo()) catch {};
    try std.testing.expect(testing_listener.waitFor(&stalled.published, 5_000));
    stopping.store(true, .release);
    _ = slot.interrupt();
    try std.testing.expectError(error.Cancelled, task.await(io_mod.getIo()));
}

fn downloadCancelable(client: *std.http.Client, url: []const u8, dest: []const u8, control: TransferControl) anyerror!void {
    return downloadFileWithin(client, url, dest, null, control, 30_000);
}

/// A loopback listener that reads one byte of a TLS ClientHello, holds the
/// connection until `released`, then closes it: a handshake that fails with a
/// TLS error rather than a cancel.
const HandshakeHangup = struct {
    server: std.Io.net.Server = undefined,
    serving: testing_listener.ServerThread = .{},
    /// Set once the first byte of the hello has arrived.
    greeted: std.atomic.Value(bool) = .init(false),
    /// Set by the test to end the connection.
    released: std.Io.Event = .unset,
    port_buffer: [8]u8 = undefined,
    port: []const u8 = "",

    fn start(self: *HandshakeHangup) !void {
        const zio = io_mod.getIo();
        const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        self.server = try addr.listen(zio, .{});
        errdefer self.server.deinit(zio);
        self.port = try std.mem.print(&self.port_buffer, "{d}", .{self.server.socket.address.getPort()});
        self.serving.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn deinit(self: *HandshakeHangup) void {
        self.released.set(io_mod.getIo());
        // The test has its result; a server thread that does not stop in time
        // fails no assertion.
        self.serving.stop(&self.server, 5_000) catch {};
        self.server.deinit(io_mod.getIo());
    }

    fn run(self: *HandshakeHangup) void {
        defer self.serving.done.store(true, .seq_cst);
        const z = io_mod.getIo();
        // A listener closed by `deinit` accepts nothing; the test has its
        // result, and its own wait reports a connection that never came.
        const conn = (self.serving.accept(&self.server, z) catch return) orelse return;
        defer self.serving.close(z, conn);
        var buf: [1]u8 = undefined;
        var reader = conn.reader(z, &buf);
        // A client that hangs up before a byte is no test failure: the test
        // waits for `greeted`, and its own wait reports it.
        _ = reader.interface.takeByte() catch return;
        self.greeted.store(true, .seq_cst);
        // Holds the half-read hello until the test ends it: `deinit` sets
        // `released`, and the test has its result by then.
        self.released.wait(z) catch {};
    }
};

test "a TLS handshake that hangs up while the user is canceling is a cancel" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var server: HandshakeHangup = .{};
    try server.start();
    defer server.deinit();
    var client: std.http.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();
    var stopping: std.atomic.Value(bool) = .init(false);
    var slot: TransferInterrupt = .{};
    const control: TransferControl = .{ .cancel = &stopping, .interrupt = &slot };
    var hop: HopCall = .{ .client = &client, .port = server.port, .control = control };
    var task = try io_mod.getIo().concurrent(hopTo, .{&hop});
    // A test that fails before the answer lets the listener go and leaves
    // nothing running against this stack.
    errdefer {
        server.released.set(io_mod.getIo());
        _ = task.cancel(io_mod.getIo()) catch {};
    }
    // The hello is in; the user cancels; the handshake fails for the hang-up,
    // which is no cancel of its own.
    try std.testing.expect(testing_listener.waitFor(&server.greeted, 5_000));
    stopping.store(true, .release);
    server.released.set(io_mod.getIo());
    try std.testing.expectError(error.Cancelled, task.await(io_mod.getIo()));

    // The same hang-up for a transfer nobody is canceling is a failed fetch.
    var second_server: HandshakeHangup = .{};
    try second_server.start();
    defer second_server.deinit();
    var second_hop: HopCall = .{ .client = &client, .port = second_server.port, .control = .{} };
    var second_task = try io_mod.getIo().concurrent(hopTo, .{&second_hop});
    // The same guard as the first: a test that fails before this answer
    // leaves nothing running against this stack.
    errdefer {
        second_server.released.set(io_mod.getIo());
        _ = second_task.cancel(io_mod.getIo()) catch {};
    }
    try std.testing.expect(testing_listener.waitFor(&second_server.greeted, 5_000));
    second_server.released.set(io_mod.getIo());
    try std.testing.expectError(error.Failed, second_task.await(io_mod.getIo()));
}

const HopCall = struct {
    client: *std.http.Client,
    port: []const u8,
    control: TransferControl,
};

fn hopTo(call: *HopCall) anyerror!void {
    var url_buf: [64]u8 = undefined;
    const url = try std.mem.print(&url_buf, "https://127.0.0.1:{s}/latest.txt", .{call.port});
    var location_buf: [redirect_location_bytes]u8 = undefined;
    var watch: IdleWatch = .{};
    var req: std.http.Client.Request = undefined;
    _ = try getFollowingRedirects(call.client, url, &location_buf, call.control, &watch, &req);
    req.deinit();
}

test "a canceling transfer whose first hop fails ends as a cancel, and fails otherwise" {
    const alloc = std.testing.allocator;
    var client: std.http.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();
    var stopping: std.atomic.Value(bool) = .init(true);
    var slot: TransferInterrupt = .{};
    const control: TransferControl = .{ .cancel = &stopping, .interrupt = &slot };
    var watch: IdleWatch = .{};
    var location_buf: [redirect_location_bytes]u8 = undefined;
    var req: std.http.Client.Request = undefined;
    // Each hop checks the cancel before it opens anything, so a cancel that is
    // already set answers here, before any socket.
    try std.testing.expectError(
        error.Cancelled,
        getFollowingRedirects(&client, "ftp://example.test/latest.txt", &location_buf, control, &watch, &req),
    );
    // A scheme the proxy reader refuses, for a transfer nobody is canceling,
    // is a failed fetch.
    stopping.store(false, .release);
    try std.testing.expectError(
        error.Failed,
        getFollowingRedirects(&client, "ftp://example.test/latest.txt", &location_buf, control, &watch, &req),
    );
}

test "a cancel outranks the idle mark, whatever a read saw" {
    var stopping: std.atomic.Value(bool) = .init(false);
    const control: TransferControl = .{ .cancel = &stopping };
    try std.testing.expectEqual(Stop.none, stopReason(control, false));
    try std.testing.expectEqual(Stop.stalled, stopReason(control, true));
    stopping.store(true, .release);
    try std.testing.expectEqual(Stop.cancelled, stopReason(control, false));
    // Both at once: the shutdown was the user's, so the answer is a cancel.
    try std.testing.expectEqual(Stop.cancelled, stopReason(control, true));
    // No cancel and no mark is no stop; a mark alone is a stall.
    try std.testing.expectEqual(Stop.none, stopReason(.{}, false));
    try std.testing.expectEqual(Stop.stalled, stopReason(.{}, true));
}

test "a transfer canceled while it reads answers as a cancel, not as a short answer" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var stalled: StalledBody = undefined;
    try stalled.start("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n", "0.4");
    defer stalled.stop();
    var client: std.http.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();
    // The shape `AutoUpgrade.requestStop` produces: the flag is set and the
    // socket shut down under a blocked read.
    var stopping: std.atomic.Value(bool) = .init(false);
    var slot: TransferInterrupt = .{};
    const control: TransferControl = .{ .cancel = &stopping, .interrupt = &slot };
    var task = try io_mod.getIo().concurrent(fetchTextCancelable, .{ &client, alloc, stalled.url, control });
    // A test that fails before the answer leaves nothing running on its stack,
    // and a slice the transfer did return is freed rather than leaked.
    errdefer if (task.cancel(io_mod.getIo())) |text| alloc.free(text) else |_| {};
    try std.testing.expect(testing_listener.waitFor(&stalled.published, 5_000));
    stopping.store(true, .release);
    _ = slot.interrupt();
    try std.testing.expectError(error.Cancelled, task.await(io_mod.getIo()));
}

fn fetchTextCancelable(client: *std.http.Client, alloc: Allocator, url: []const u8, control: TransferControl) anyerror![]u8 {
    return fetchTextWithin(client, alloc, url, 1024, control, 30_000);
}

test "a chain that fails partway frees both of its slices once" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, chainPartWay, .{});
}

fn chainPartWay(alloc: Allocator) !void {
    var chain = try Chain.start(alloc, 1);
    chain.deinit();
}

test "a transfer the caller left unguarded is still stopped when it stalls" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    // A close-delimited answer (no Content-Length) that sends part of its body
    // and then nothing. `fx upgrade` passes no interrupt of its own, so this is
    // the shape that used to hang forever.
    var stalled: StalledBody = undefined;
    try stalled.start("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n", "0.4");
    defer stalled.stop();
    var client: std.http.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();
    const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    // The call waits for the answer to arrive, so nothing here races its head.
    var task = try io_mod.getIo().concurrent(fetchTextCall, .{ &client, alloc, stalled.url });
    // A test that fails before the answer leaves nothing running on its stack,
    // and a slice the transfer did return is freed rather than leaked.
    errdefer if (task.cancel(io_mod.getIo())) |text| alloc.free(text) else |_| {};
    // The answer is on the wire, so what follows is the stall, not the request.
    try std.testing.expect(testing_listener.waitFor(&stalled.published, 5_000));
    // It fails, rather than a stall being read as the answer's end.
    try std.testing.expectError(error.FetchFailed, task.await(io_mod.getIo()));
    const waited_ms = started.untilNow(io_mod.getIo()).raw.toMilliseconds();
    try std.testing.expect(waited_ms < 3_000);
}

test "a download the caller left unguarded fails on a stalled body instead of saving part of it" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var stalled: StalledBody = undefined;
    try stalled.start("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n", "first bytes");
    defer stalled.stop();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const dest = try std.Io.Dir.path.join(alloc, &.{ root, "fx.tar.gz" });
    defer alloc.free(dest);
    var client: std.http.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();
    const args: DownloadCall = .{ .client = &client, .url = stalled.url, .dest = dest };
    var task = try io_mod.getIo().concurrent(downloadCall, .{args});
    // A test that fails before the answer leaves nothing running on its stack.
    errdefer _ = task.cancel(io_mod.getIo()) catch {};
    // The answer is on the wire, so what follows is the stall, not the request.
    try std.testing.expect(testing_listener.waitFor(&stalled.published, 5_000));
    try std.testing.expectError(error.DownloadFailed, task.await(io_mod.getIo()));
}

test "a slow transfer that keeps arriving is not stopped by its idle watch" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    // 12 bytes every 300 ms under a 1 s idle limit: each arrival is a third of
    // the limit, so only a read that ignored the arrivals would stop it, and a
    // loaded runner has room to be late.
    var slow: DripBody = undefined;
    try slow.start(12, 300, 8);
    defer slow.stop();
    var client: std.http.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();
    const text = try fetchTextWithin(&client, alloc, slow.url, 4096, .{}, 1_000);
    defer alloc.free(text);
    try std.testing.expectEqual(@as(usize, 96), text.len);
}

test "a chain of slow redirects is not stopped by one idle limit" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    // Two hops, each answering after 300 ms, under a 1 s idle limit: the watch
    // must count a new hop as progress, not as a stall.
    var slow_redirect: DelayedRedirect = undefined;
    try slow_redirect.start(2, 300);
    defer slow_redirect.stop();
    var client: std.http.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();
    const text = try fetchTextWithin(&client, alloc, slow_redirect.url, 1024, .{}, 1_000);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("0.4.10\n", text);
}

test "upgrade check takes a whole latest.txt answer" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var server: OneAnswerServer = .{};
    try server.start("HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\n0.4.10\n");
    defer server.deinit();
    const base = try server.url(alloc);
    defer alloc.free(base);

    var target = try fetchTarget(alloc, .stable, base, .{});
    defer target.deinit(alloc);
    try std.testing.expectEqualStrings("0.4.10", target.version());
}

test "upgrade check refuses a latest.txt cut short inside its Content-Length" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var server: OneAnswerServer = .{};
    try server.start("HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\n0.4.1");
    defer server.deinit();
    const base = try server.url(alloc);
    defer alloc.free(base);

    var target = fetchTarget(alloc, .stable, base, .{}) catch |err| {
        try std.testing.expectEqual(error.FetchFailed, err);
        return;
    };
    defer target.deinit(alloc);
    std.debug.print("expected error.FetchFailed, found version {s}\n", .{target.version()});
    return error.TestExpectedFetchFailed;
}

test "upgrade check refuses a chunked latest.txt that ends before its last chunk" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var server: OneAnswerServer = .{};
    try server.start("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n6\r\n0.4.10\r\n");
    defer server.deinit();
    const base = try server.url(alloc);
    defer alloc.free(base);

    try std.testing.expectError(error.FetchFailed, fetchTarget(alloc, .stable, base, .{}));
}

test "upgrade check follows a redirect with the proxy rules of the redirect's own host" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    // A plain-HTTP proxy that would answer for any host it is asked for.
    var proxy_server: OneAnswerServer = .{};
    try proxy_server.start("HTTP/1.1 200 OK\r\nContent-Length: 8\r\nConnection: close\r\n\r\nproxied\n");
    defer proxy_server.deinit();
    var target: OneAnswerServer = .{};
    try target.start("HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\n0.4.10\n");
    defer target.deinit();
    const target_base = try target.url(alloc);
    defer alloc.free(target_base);
    const redirect = try alloc.print("HTTP/1.1 302 Found\r\nLocation: {s}/latest.txt\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{target_base});
    defer alloc.free(redirect);
    var releases: OneAnswerServer = .{};
    try releases.start(redirect);
    defer releases.deinit();
    const base = try releases.url(alloc);
    defer alloc.free(base);
    const url = try alloc.print("{s}/latest.txt", .{base});
    defer alloc.free(url);

    // Both hosts are loopback, so both hops go direct past the client's proxy.
    var proxy: std.http.Client.Proxy = .{
        .protocol = .plain,
        .host = .{ .bytes = "127.0.0.1" },
        .port = proxy_server.server.socket.address.getPort(),
        .authorization = null,
        .supports_connect = false,
    };
    var client: std.http.Client = .{ .allocator = alloc, .io = io_mod.getIo(), .http_proxy = &proxy };
    defer client.deinit();
    const text = try fetchTextBounded(&client, alloc, url, 64, .{});
    defer alloc.free(text);
    try std.testing.expectEqualStrings("0.4.10\n", text);
    try std.testing.expectEqualStrings("", try proxy_server.requestHead());
}

test "upgrade check follows at most max_upgrade_redirects redirects" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var servers: [max_upgrade_redirects + 2]OneAnswerServer = @splat(.{});
    var answers: [servers.len]?[]u8 = @splat(null);
    defer for (answers) |answer| if (answer) |a| alloc.free(a);
    // Started from the last, so each one can name the next one's port.
    var index = servers.len;
    while (index > 0) {
        index -= 1;
        if (index == servers.len - 1) {
            try servers[index].start("HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\n0.4.10\n");
            continue;
        }
        answers[index] = try alloc.print("HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:{d}/latest.txt\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{servers[index + 1].server.socket.address.getPort()});
        try servers[index].start(answers[index].?);
    }
    defer for (&servers) |*server| server.deinit();
    const url = try alloc.print("http://127.0.0.1:{d}/latest.txt", .{servers[0].server.socket.address.getPort()});
    defer alloc.free(url);

    var client: std.http.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();
    // One redirect too many: the transfer stops on it instead of reaching the version.
    try std.testing.expectError(error.FetchFailed, fetchTextBounded(&client, alloc, url, 64, .{}));
}

/// Refused answers must close the connection at once: reading a body that is
/// still on its way would wait for the server, up to the receive timeout.
fn expectRefusedWithoutWaiting(answer: []const u8) !void {
    const alloc = std.testing.allocator;
    const hold_ms: u32 = 3_000;
    var server: OneAnswerServer = .{ .hold_ms = hold_ms };
    try server.start(answer);
    defer server.deinit();
    const base = try server.url(alloc);
    defer alloc.free(base);

    const io = io_mod.getIo();
    const started = std.Io.Clock.Timestamp.now(io, .awake);
    try std.testing.expectError(error.FetchFailed, fetchTarget(alloc, .stable, base, .{}));
    const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.toMilliseconds();
    try std.testing.expect(elapsed_ms < hold_ms / 3);
    try std.testing.expect(testing_listener.waitFor(&server.client_closed, hold_ms));
}

test "upgrade check closes a keep-alive latest.txt whose Content-Length is too large" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    try expectRefusedWithoutWaiting("HTTP/1.1 200 OK\r\nContent-Length: 999999999999\r\n\r\n");
}

test "upgrade check closes a keep-alive latest.txt error answer without reading its body" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    try expectRefusedWithoutWaiting("HTTP/1.1 500 Internal Server Error\r\nContent-Length: 4096\r\n\r\n");
}

test "upgrade text, download, and checksum reads stop at each chunk edge" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const payload = try alloc.alloc(u8, 65537);
    defer alloc.free(payload);
    @memset(payload, 'x');
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const source_path = try std.Io.Dir.path.join(alloc, &.{ root, "source.bin" });
    defer alloc.free(source_path);

    const sizes = [_]usize{ 0, 1023, 1024, 1025, 65535, 65536, 65537 };
    for (sizes) |size| {
        const body = payload[0..size];
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update(body);
        var digest: [32]u8 = undefined;
        hasher.final(&digest);
        const hex = bytesToHex(&digest);
        try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "source.bin", .data = body });

        var client: std.http.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
        defer client.deinit();

        {
            const answer = try alloc.print("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ size, body });
            defer alloc.free(answer);
            var server: OneAnswerServer = .{};
            try server.start(answer);
            defer server.deinit();
            const base = try server.url(alloc);
            defer alloc.free(base);
            const url = try alloc.print("{s}/latest.txt", .{base});
            defer alloc.free(url);
            const text = try fetchTextBounded(&client, alloc, url, 70_000, .{});
            defer alloc.free(text);
            try std.testing.expectEqualSlices(u8, body, text);
        }

        {
            const answer = try alloc.print("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ size, body });
            defer alloc.free(answer);
            var server: OneAnswerServer = .{};
            try server.start(answer);
            defer server.deinit();
            const base = try server.url(alloc);
            defer alloc.free(base);
            const url = try alloc.print("{s}/fx.tar.gz", .{base});
            defer alloc.free(url);
            const dest_name = try alloc.print("download-{d}.bin", .{size});
            defer alloc.free(dest_name);
            const dest = try std.Io.Dir.path.join(alloc, &.{ root, dest_name });
            defer alloc.free(dest);
            try downloadFileStreaming(&client, url, dest, .{});
            var file = try tmp.dir.openFile(io_mod.getIo(), dest_name, .{});
            defer file.close(io_mod.getIo());
            const downloaded = try io_mod.readFileToEnd(alloc, &file, 70_000);
            defer alloc.free(downloaded);
            try std.testing.expectEqualSlices(u8, body, downloaded);
        }

        try verifyFileSha256(source_path, &hex);
    }
}

test "upgrade download takes a whole archive answer" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const payload = try alloc.alloc(u8, 500);
    defer alloc.free(payload);
    @memset(payload, 'x');
    const answer = try alloc.print("HTTP/1.1 200 OK\r\nContent-Length: 500\r\nConnection: close\r\n\r\n{s}", .{payload});
    defer alloc.free(answer);
    var server: OneAnswerServer = .{};
    try server.start(answer);
    defer server.deinit();
    const base = try server.url(alloc);
    defer alloc.free(base);
    const url = try alloc.print("{s}/fx.tar.gz", .{base});
    defer alloc.free(url);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const dest = try std.Io.Dir.path.join(alloc, &.{ root, "fx.tar.gz" });
    defer alloc.free(dest);
    var client: std.http.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();

    try downloadFileStreaming(&client, url, dest, .{});
    const saved = try readAbsoluteFile(alloc, dest);
    defer alloc.free(saved);
    try std.testing.expectEqual(@as(usize, 500), saved.len);
}

test "upgrade download refuses an archive cut short inside its Content-Length" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const payload = try alloc.alloc(u8, 500);
    defer alloc.free(payload);
    @memset(payload, 'x');
    const answer = try alloc.print("HTTP/1.1 200 OK\r\nContent-Length: 1000\r\nConnection: close\r\n\r\n{s}", .{payload});
    defer alloc.free(answer);
    var server: OneAnswerServer = .{};
    try server.start(answer);
    defer server.deinit();
    const base = try server.url(alloc);
    defer alloc.free(base);
    const url = try alloc.print("{s}/fx.tar.gz", .{base});
    defer alloc.free(url);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const dest = try std.Io.Dir.path.join(alloc, &.{ root, "fx.tar.gz" });
    defer alloc.free(dest);
    var client: std.http.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();

    try std.testing.expectError(error.DownloadFailed, downloadFileStreaming(&client, url, dest, .{}));
}

test "upgrade download closes a keep-alive error answer without reading its body" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const hold_ms: u32 = 3_000;
    var server: OneAnswerServer = .{ .hold_ms = hold_ms };
    try server.start("HTTP/1.1 404 Not Found\r\nContent-Length: 4096\r\n\r\n");
    defer server.deinit();
    const base = try server.url(alloc);
    defer alloc.free(base);
    const url = try alloc.print("{s}/fx.tar.gz", .{base});
    defer alloc.free(url);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const dest = try std.Io.Dir.path.join(alloc, &.{ root, "fx.tar.gz" });
    defer alloc.free(dest);
    var client: std.http.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();

    const io = io_mod.getIo();
    const started = std.Io.Clock.Timestamp.now(io, .awake);
    try std.testing.expectError(error.DownloadFailed, downloadFileStreaming(&client, url, dest, .{}));
    const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.toMilliseconds();
    try std.testing.expect(elapsed_ms < hold_ms / 3);
    try std.testing.expect(testing_listener.waitFor(&server.client_closed, hold_ms));
}

test "upgrade check asks for identity encoding only" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var server: OneAnswerServer = .{};
    try server.start("HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\n0.4.10\n");
    defer server.deinit();
    const base = try server.url(alloc);
    defer alloc.free(base);

    var target = try fetchTarget(alloc, .stable, base, .{});
    defer target.deinit(alloc);
    try std.testing.expectEqualStrings("accept-encoding: identity", acceptEncodingLine(try server.requestHead()));
}

test "upgrade download asks for identity encoding only" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const payload = try alloc.alloc(u8, 500);
    defer alloc.free(payload);
    @memset(payload, 'x');
    const answer = try alloc.print("HTTP/1.1 200 OK\r\nContent-Length: 500\r\nConnection: close\r\n\r\n{s}", .{payload});
    defer alloc.free(answer);
    var server: OneAnswerServer = .{};
    try server.start(answer);
    defer server.deinit();
    const base = try server.url(alloc);
    defer alloc.free(base);
    const url = try alloc.print("{s}/fx.tar.gz", .{base});
    defer alloc.free(url);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const dest = try std.Io.Dir.path.join(alloc, &.{ root, "fx.tar.gz" });
    defer alloc.free(dest);
    var client: std.http.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();

    try downloadFileStreaming(&client, url, dest, .{});
    try std.testing.expectEqualStrings("accept-encoding: identity", acceptEncodingLine(try server.requestHead()));
}

test "upgrade check refuses a latest.txt sent with Content-Encoding gzip" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var server: OneAnswerServer = .{};
    try server.start("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 7\r\nConnection: close\r\n\r\n0.4.10\n");
    defer server.deinit();
    const base = try server.url(alloc);
    defer alloc.free(base);

    var target = fetchTarget(alloc, .stable, base, .{}) catch |err| {
        try std.testing.expectEqual(error.FetchFailed, err);
        return;
    };
    defer target.deinit(alloc);
    std.debug.print("expected error.FetchFailed, found version {s}\n", .{target.version()});
    return error.TestExpectedFetchFailed;
}

test "upgrade download refuses an archive sent with Content-Encoding gzip" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const payload = try alloc.alloc(u8, 500);
    defer alloc.free(payload);
    @memset(payload, 'x');
    const answer = try alloc.print("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 500\r\nConnection: close\r\n\r\n{s}", .{payload});
    defer alloc.free(answer);
    var server: OneAnswerServer = .{};
    try server.start(answer);
    defer server.deinit();
    const base = try server.url(alloc);
    defer alloc.free(base);
    const url = try alloc.print("{s}/fx.tar.gz", .{base});
    defer alloc.free(url);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const dest = try std.Io.Dir.path.join(alloc, &.{ root, "fx.tar.gz" });
    defer alloc.free(dest);
    var client: std.http.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();

    try std.testing.expectError(error.DownloadFailed, downloadFileStreaming(&client, url, dest, .{}));
}

test "a cancel while an upgrade loads its trusted roots is an upgrade cancel" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const fifo_c = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    // No one writes to this FIFO, so reading SSL_CERT_FILE waits until the cancel ends it.
    const cert_file = try std.Io.Dir.path.joinZ(alloc, &.{ root, "ca.pem" });
    defer alloc.free(cert_file);
    try std.testing.expectEqual(@as(c_int, 0), fifo_c.mkfifo(cert_file.ptr, 0o600));
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put(tls_roots.cert_file_env, cert_file);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    var client: std.http.Client = .{ .allocator = alloc, .io = io };
    defer client.deinit();

    // The roots load is the fetch's first wait, so the cancel always lands in it.
    var fetching = try io.concurrent(fetchTextBounded, .{ &client, alloc, "https://127.0.0.1:1/latest.txt", 64, TransferControl{} });
    try std.testing.expectError(error.Cancelled, fetching.cancel(io));
}

test "the archive extract holds at the process door once a close saved" {
    const Extract = struct {
        fn run() void {
            // Only whether the start held counts; the archive is missing.
            extractTarGz(std.testing.allocator, "/nonexistent/fx-test.tar.gz", "/nonexistent/fx-test") catch return;
        }
    };
    try std.testing.expect(try testing_close_hold.heldAfterSave(Extract.run, .{}));
}

test "fetchTarget isolates temporary HTTP and TLS scratch allocations off the caller allocator" {
    const Counting = struct {
        backing: Allocator,
        allocations: usize = 0,
        bytes: usize = 0,

        fn allocator(self: *@This()) Allocator {
            return .{
                .ptr = self,
                .vtable = &.{
                    .alloc = allocFn,
                    .resize = resizeFn,
                    .remap = remapFn,
                    .free = freeFn,
                },
            };
        }

        fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.allocations += 1;
            self.bytes += len;
            return self.backing.rawAlloc(len, alignment, ret_addr);
        }

        fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawResize(memory, alignment, new_len, ret_addr);
        }

        fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
        }

        fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.backing.rawFree(memory, alignment, ret_addr);
        }
    };

    const alloc = std.testing.allocator;
    const answer = "HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\nv0.4.10";
    var server: OneAnswerServer = .{};
    try server.start(answer);
    defer server.deinit();
    const base = try server.url(alloc);
    defer alloc.free(base);

    var counting: Counting = .{ .backing = alloc };
    var target = try fetchTarget(counting.allocator(), .stable, base, .{});
    defer target.deinit(counting.allocator());

    try std.testing.expectEqualStrings("0.4.10", target.version());
    // Caller allocator should only hold the validated Target fields (version +
    // artifact_ref), never temporary HTTP client, URL, or TLS scratch buffers.
    try std.testing.expect(counting.allocations <= 2);
    try std.testing.expect(counting.bytes <= 64);
}

test "isCheckModeRaw matches only exact internal upgrade check invocations" {
    if (comptime !subprocess_supported) return error.SkipZigTest;
    const ok_stable = [_][*:0]const u8{ "fx", check_mode_arg, "stable" };
    const ok_dev = [_][*:0]const u8{ "fx", check_mode_arg, "dev" };
    const bad_channel = [_][*:0]const u8{ "fx", check_mode_arg, "nightly" };
    const too_short = [_][*:0]const u8{ "fx", check_mode_arg };
    const too_long = [_][*:0]const u8{ "fx", check_mode_arg, "stable", "extra" };
    try std.testing.expect(isCheckModeRaw(&ok_stable));
    try std.testing.expect(isCheckModeRaw(&ok_dev));
    try std.testing.expect(!isCheckModeRaw(&bad_channel));
    try std.testing.expect(!isCheckModeRaw(&too_short));
    try std.testing.expect(!isCheckModeRaw(&too_long));
}

test "fetchTargetFromExecutable parses stable and dev stdout, rejects errors, and cancels promptly" {
    if (comptime !subprocess_supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    const writeExec = struct {
        fn call(dir: std.Io.Dir, name: []const u8, body: []const u8) !void {
            var f = try dir.createFile(std.testing.io, name, .{ .permissions = .fromMode(0o755) });
            defer f.close(std.testing.io);
            try f.writeStreamingAll(std.testing.io, body);
        }
    }.call;

    // 1. Valid stable + dev output.
    try writeExec(
        tmp.dir,
        "ok.sh",
        "#!/bin/sh\n" ++
            "if [ \"$2\" = \"dev\" ]; then\n" ++
            "  printf '{\"version\":\"0.4.10\",\"commit\":\"0123456789abcdef0123456789abcdef01234567\",\"build\":42}'\n" ++
            "else\n" ++
            "  printf 'v0.4.10\\n'\n" ++
            "fi\n",
    );
    const ok_path = try std.Io.Dir.path.join(alloc, &.{ root, "ok.sh" });
    defer alloc.free(ok_path);

    var stable = try fetchTargetFromExecutable(alloc, ok_path, .stable, .{});
    defer stable.deinit(alloc);
    try std.testing.expectEqualStrings("0.4.10", stable.version());

    var dev = try fetchTargetFromExecutable(alloc, ok_path, .dev, .{});
    defer dev.deinit(alloc);
    try std.testing.expectEqualStrings("0.4.10", dev.version());
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef01234567", dev.revision().?);

    // 2. Non-zero exit fails cleanly.
    try writeExec(tmp.dir, "fail.sh", "#!/bin/sh\nprintf 'v0.4.10\\n'\nexit 1\n");
    const fail_path = try std.Io.Dir.path.join(alloc, &.{ root, "fail.sh" });
    defer alloc.free(fail_path);
    try std.testing.expectError(error.FetchFailed, fetchTargetFromExecutable(alloc, fail_path, .stable, .{}));

    // 3. Oversized stdout fails cleanly.
    try writeExec(tmp.dir, "big.sh", "#!/bin/sh\nhead -c 256 /dev/zero | tr '\\0' 'a'\n");
    const big_path = try std.Io.Dir.path.join(alloc, &.{ root, "big.sh" });
    defer alloc.free(big_path);
    try std.testing.expectError(error.FetchFailed, fetchTargetFromExecutable(alloc, big_path, .stable, .{}));

    // 4. Cancellation stops and reaps the child promptly once it has started.
    const fifo_c = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };
    const ready_fifo = try std.Io.Dir.path.joinZ(alloc, &.{ root, "ready.fifo" });
    defer alloc.free(ready_fifo);
    try std.testing.expectEqual(@as(c_int, 0), fifo_c.mkfifo(ready_fifo.ptr, 0o600));
    const hang_script = try fmt_rt.allocPrint(
        alloc,
        "#!/bin/sh\nprintf '1' > '{s}'\nsleep 30\n",
        .{ready_fifo},
    );
    defer alloc.free(hang_script);
    try writeExec(tmp.dir, "hang.sh", hang_script);
    const hang_path = try std.Io.Dir.path.join(alloc, &.{ root, "hang.sh" });
    defer alloc.free(hang_path);
    var cancel = std.atomic.Value(bool).init(false);
    var stopper = try io.concurrent(struct {
        fn trigger(zio: Io, fifo_path: []const u8, flag: *std.atomic.Value(bool)) void {
            const file = std.Io.Dir.openFileAbsolute(zio, fifo_path, .{}) catch return;
            defer file.close(zio);
            var byte: [1]u8 = undefined;
            var r = file.reader(zio, &byte);
            _ = r.interface.readSliceShort(&byte) catch {};
            flag.store(true, .release);
        }
    }.trigger, .{ io, ready_fifo, &cancel });
    defer stopper.cancel(io);
    const started_ms = io_mod.awakeMilliTimestamp();
    try std.testing.expectError(
        error.Cancelled,
        fetchTargetFromExecutable(alloc, hang_path, .stable, .{ .cancel = &cancel }),
    );
    try std.testing.expect(io_mod.awakeMilliTimestamp() - started_ms < 2_000);
}

test "the subprocess upgrade check holds at the process door once a close saved" {
    if (comptime !subprocess_supported) return error.SkipZigTest;
    const Check = struct {
        fn run() void {
            var target = fetchTargetFromExecutable(std.testing.allocator, "/nonexistent/fx-upgrade-check", .stable, .{}) catch return;
            target.deinit(std.testing.allocator);
        }
    };
    try std.testing.expect(try testing_close_hold.heldAfterSave(Check.run, .{}));
}

fn expectSameHttpsOriginParts(origin: std.Uri, next: std.Uri) !void {
    try std.testing.expect(std.ascii.eqlIgnoreCase(next.scheme, "https"));
    try std.testing.expect(next.user == null and next.password == null);
    try std.testing.expectEqual(origin.port orelse https_default_port, next.port orelse https_default_port);
    var origin_buf: [Io.net.HostName.max_len]u8 = undefined;
    var next_buf: [Io.net.HostName.max_len]u8 = undefined;
    const origin_host = try Io.net.HostName.fromUri(origin, &origin_buf);
    const next_host = try Io.net.HostName.fromUri(next, &next_buf);
    try std.testing.expect(std.ascii.eqlIgnoreCase(origin_host.bytes, next_host.bytes));
}

test "upgrade redirect stays on the same HTTPS scheme, host, and port" {
    const origin = try std.Uri.parse("https://releases.fx.sh/latest.txt");
    const custom_port_origin = try std.Uri.parse("https://releases.fx.sh:8443/latest.txt");

    const refused = [_][]const u8{
        // https to http
        "http://releases.fx.sh/latest.txt",
        "HTTP://releases.fx.sh/latest.txt",
        "http://releases.fx.sh:443/latest.txt",
        "http://other.invalid/latest.txt",
        "http://127.0.0.1:8080/latest.txt",
        // another host or non-https scheme
        "https://other.invalid/latest.txt",
        "//other.invalid/latest.txt",
        "https://releases.fx.sh.other.invalid/latest.txt",
        "https://sub.releases.fx.sh/latest.txt",
        "https://releases.fx.sh./latest.txt",
        "https://releases.fx.sh%2e/latest.txt",
        "https://releases.fx.sh@other.invalid/latest.txt",
        "https://user:pass@releases.fx.sh/latest.txt",
        "https:///latest.txt",
        "ftp://releases.fx.sh/latest.txt",
        "wss://releases.fx.sh/latest.txt",
        "file:///etc/passwd",
        // another port
        "https://releases.fx.sh:8443/latest.txt",
        "https://releases.fx.sh:80/latest.txt",
        "https://releases.fx.sh:0/latest.txt",
        "//releases.fx.sh:8443/latest.txt",
        // localhost
        "https://localhost/latest.txt",
        "https://localhost:443/latest.txt",
        "https://127.0.0.1/latest.txt",
        "https://[::1]/latest.txt",
        "//localhost/latest.txt",
    };
    for (refused) |location| {
        var buf: [redirect_location_bytes]u8 = undefined;
        var unused: []u8 = &buf;
        try std.testing.expectError(error.UnsafeRedirect, resolveRedirect(origin, origin, location, &unused));
    }

    // Scheme-relative and implicit-port redirects from a non-default port drop to 443.
    for ([_][]const u8{ "//releases.fx.sh/latest.txt", "https://releases.fx.sh/latest.txt", "https://releases.fx.sh:443/latest.txt" }) |location| {
        var buf: [redirect_location_bytes]u8 = undefined;
        var unused: []u8 = &buf;
        try std.testing.expectError(error.UnsafeRedirect, resolveRedirect(custom_port_origin, custom_port_origin, location, &unused));
    }

    // Relative and same-host redirects remain allowed.
    for ([_][]const u8{
        "/v2/latest.txt",
        "v2/latest.txt",
        "../v2/latest.txt",
        "?v=2",
        "https://releases.fx.sh/v2/latest.txt",
        "https://releases.fx.sh:443/v2/latest.txt",
        "https://RELEASES.FX.SH/v2/latest.txt",
        "//releases.fx.sh/v2/latest.txt",
        "HTTPS://releases.fx.sh/v2/latest.txt",
    }) |location| {
        var buf: [redirect_location_bytes]u8 = undefined;
        var unused: []u8 = &buf;
        const next = try resolveRedirect(origin, origin, location, &unused);
        try expectSameHttpsOriginParts(origin, next);
    }

    {
        var buf: [redirect_location_bytes]u8 = undefined;
        var unused: []u8 = &buf;
        const next = try resolveRedirect(custom_port_origin, custom_port_origin, "https://releases.fx.sh:8443/v2", &unused);
        try expectSameHttpsOriginParts(custom_port_origin, next);
    }

    // Redirect chains: valid 3-hop chain succeeds; a later hop leaving origin fails.
    {
        var buf: [redirect_location_bytes]u8 = undefined;
        var unused: []u8 = &buf;
        var cur = origin;
        for ([_][]const u8{ "/hop1", "https://releases.fx.sh:443/hop2", "final" }) |location| {
            cur = try resolveRedirect(origin, cur, location, &unused);
            try expectSameHttpsOriginParts(origin, cur);
        }
    }
    for ([_][]const u8{
        "http://releases.fx.sh/bad",
        "https://other.invalid/bad",
        "https://releases.fx.sh:8443/bad",
        "https://localhost/bad",
    }) |bad_hop| {
        var buf: [redirect_location_bytes]u8 = undefined;
        var unused: []u8 = &buf;
        const hop1 = try resolveRedirect(origin, origin, "/hop1", &unused);
        try std.testing.expectError(error.UnsafeRedirect, resolveRedirect(origin, hop1, bad_hop, &unused));
    }

    // Local HTTP origins used by tests keep following redirects across port/host/scheme.
    const http_origin = try std.Uri.parse("http://127.0.0.1:1234/latest.txt");
    for ([_][]const u8{ "http://127.0.0.1:5678/latest.txt", "https://cdn.invalid/latest.txt", "/next" }) |location| {
        var buf: [redirect_location_bytes]u8 = undefined;
        var unused: []u8 = &buf;
        _ = try resolveRedirect(http_origin, http_origin, location, &unused);
    }
}

test "upgrade redirect fixed-seed fuzz preserves HTTPS origin invariant" {
    var prng = std.Random.DefaultPrng.init(0x5eed_0443);
    const rand = prng.random();
    const origins = [_][]const u8{
        "https://releases.fx.sh/latest.txt",
        "https://releases.fx.sh:8443/latest.txt",
    };
    const schemes = [_][]const u8{ "https://", "HTTPS://", "http://", "HTTP://", "ftp://", "wss://", "//", "" };
    const users = [_][]const u8{ "", "user@", "user:pass@", "releases.fx.sh@" };
    const hosts = [_][]const u8{
        "releases.fx.sh",
        "RELEASES.FX.SH",
        "other.invalid",
        "localhost",
        "127.0.0.1",
        "[::1]",
        "releases.fx.sh.",
        "releases.fx.sh.other.invalid",
        "%72eleases.fx.sh",
        "%6fther.invalid",
        "",
    };
    const ports = [_][]const u8{ "", ":443", ":8443", ":80", ":0", ":99999" };
    const paths = [_][]const u8{ "/v2/latest.txt", "sub/latest.txt", "../latest.txt", "?v=2", "#frag", "" };

    for (0..4096) |_| {
        const origin = try std.Uri.parse(origins[rand.uintLessThan(usize, origins.len)]);
        var current = origin;
        var loc_buf: [redirect_location_bytes]u8 = undefined;
        var unused: []u8 = &loc_buf;
        const hops = 1 + rand.uintLessThan(usize, max_upgrade_redirects);
        for (0..hops) |_| {
            var built: [256]u8 = undefined;
            const scheme = schemes[rand.uintLessThan(usize, schemes.len)];
            const location = if (scheme.len == 0)
                paths[rand.uintLessThan(usize, paths.len)]
            else
                std.mem.print(&built, "{s}{s}{s}{s}{s}", .{
                    scheme,
                    users[rand.uintLessThan(usize, users.len)],
                    hosts[rand.uintLessThan(usize, hosts.len)],
                    ports[rand.uintLessThan(usize, ports.len)],
                    paths[rand.uintLessThan(usize, paths.len)],
                }) catch unreachable;
            current = resolveRedirect(origin, current, location, &unused) catch |err| switch (err) {
                error.Failed, error.UnsafeRedirect => break,
                else => return err,
            };
            try expectSameHttpsOriginParts(origin, current);
        }
    }
}

const redirect_fuzz_max_bytes: usize = 1024;

fn fuzzUpgradeRedirect(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [redirect_fuzz_max_bytes]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    for ([_][]const u8{ "https://releases.fx.sh/latest.txt", "https://releases.fx.sh:8443/latest.txt" }) |origin_url| {
        const origin = try std.Uri.parse(origin_url);
        var current = origin;
        var location_buf: [redirect_location_bytes]u8 = undefined;
        var unused: []u8 = &location_buf;
        var hops = std.mem.splitScalar(u8, bytes, '\n');
        var count: usize = 0;
        while (hops.next()) |location| : (count += 1) {
            if (count == max_upgrade_redirects) break;
            current = resolveRedirect(origin, current, location, &unused) catch |err| switch (err) {
                error.Failed, error.UnsafeRedirect => break,
                else => return err,
            };
            try expectSameHttpsOriginParts(origin, current);
        }
    }
}

test "upgrade_redirect: resolved HTTPS upgrade redirects stay on the same origin or fail on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzUpgradeRedirect, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "http://releases.fx.sh/latest.txt",
            "https://other.invalid/latest.txt",
            "//other.invalid/latest.txt",
            "https://releases.fx.sh:8443/latest.txt",
            "https://localhost/latest.txt",
            "https://127.0.0.1/latest.txt",
            "https://[::1]/latest.txt",
            "https://releases.fx.sh@other.invalid/latest.txt",
            "https://user:pass@releases.fx.sh/latest.txt",
            "https://releases.fx.sh./latest.txt",
            "/v2/latest.txt",
            "v2/latest.txt",
            "https://releases.fx.sh/v2/latest.txt",
            "https://releases.fx.sh:443/v2/latest.txt",
            "//releases.fx.sh/v2/latest.txt",
            "/hop1\nhttps://releases.fx.sh:443/hop2\nfinal",
            "/hop1\nhttp://releases.fx.sh/bad",
            "/hop1\n/hop2\nhttps://other.invalid/bad",
            "https:///empty-host",
            "https://releases.fx.sh%00.other.invalid/x",
            "\xff\x00://\xff",
        }) ++ @import("fuzz_corpus").upgrade_redirect.*),
    });
}

test "every saved input of the upgrade_redirect fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").upgrade_redirect, redirect_fuzz_max_bytes);
}

test "upgrade signature verification and manifest extraction" {
    const Ed = std.crypto.sign.Ed25519;
    const alloc = std.testing.allocator;
    const kp0 = try Ed.KeyPair.generateDeterministic(@splat(1));
    const kp1 = try Ed.KeyPair.generateDeterministic(@splat(3));
    const kp_bad = try Ed.KeyPair.generateDeterministic(@splat(4));
    const zero_pk: [32]u8 = @splat(0);
    const keys: [2][32]u8 = .{ kp0.public_key.bytes, kp1.public_key.bytes };
    const rev = comptime text_utils.repeat("a", 40);
    const d1 = comptime text_utils.repeat("1", 64);
    const d2 = comptime text_utils.repeat("2", 64);
    const d3 = comptime text_utils.repeat("3", 64);
    const d4 = comptime text_utils.repeat("4", 64);
    const stable_m =
        "# fx-checksums-v1 channel=stable ref=v9.9.9 version=9.9.9 build=0\n" ++
        d1 ++ "  v9.9.9/fx-linux-aarch64.tar.gz\n" ++
        d2 ++ "  v9.9.9/fx-linux-x86_64.tar.gz\n" ++
        d3 ++ "  v9.9.9/fx-macos-aarch64.tar.gz\n" ++
        d4 ++ "  v9.9.9/fx-macos-x86_64.tar.gz\n";
    const dev_m =
        "# fx-checksums-v1 channel=dev ref=dev/" ++ rev ++ " version=9.9.9 build=7\n" ++
        d1 ++ "  dev/" ++ rev ++ "/fx-linux-aarch64.tar.gz\n" ++
        d2 ++ "  dev/" ++ rev ++ "/fx-linux-x86_64.tar.gz\n" ++
        d3 ++ "  dev/" ++ rev ++ "/fx-macos-aarch64.tar.gz\n" ++
        d4 ++ "  dev/" ++ rev ++ "/fx-macos-x86_64.tar.gz\n";
    const sig0 = (try kp0.sign(stable_m, null)).toBytes();
    const sig1 = (try kp1.sign(stable_m, null)).toBytes();
    const sig_bad = (try kp_bad.sign(stable_m, null)).toBytes();
    const dev_sig0 = (try kp0.sign(dev_m, null)).toBytes();
    var flipped = sig0;
    flipped[63] ^= 1;
    const sig65 = sig0 ++ [_]u8{0};

    const want_hex = [4][]const u8{
        "88f8d74038441faaebaab7132aa366071b2f4c84d45f544f7a808eccc9910c67",
        "797091e8eb6ae8f498b67c6f6d4c28dd9bd399223a967d4c2d18dac09cf7670b",
        "33f02f548190d425247fb9c305354c724690e6068dc8e754740245678b728f71",
        "b1c5ec4e9d6c3156888e165ceb1450782454deec578a83f98df90787501bb200",
    };
    const e2e_hex = [2][]const u8{
        "8a88e3dd7409f195fd52db2d3cba5d72ca6709bf1d94121bf3748801b40f6f5c",
        "8139770ea87d175f56a35466c34c7ecccb8d8a91b4ee37a25df60f5b8fc9b394",
    };
    const flat = [4][32]u8{ pinned_keys[0][0], pinned_keys[0][1], pinned_keys[1][0], pinned_keys[1][1] };
    for (flat, 0..) |k, i| {
        const hex = std.fmt.bytesToHex(k, .lower);
        try std.testing.expectEqualStrings(want_hex[i], &hex);
        try std.testing.expect(!std.mem.allEqual(u8, &k, 0));
        for (e2e_hex) |eh| try std.testing.expect(!std.mem.eql(u8, &hex, eh));
        for (flat[i + 1 ..]) |o| try std.testing.expect(!std.mem.eql(u8, &k, &o));
        _ = try Ed.PublicKey.fromBytes(k);
        const pt = try Ed.Curve.fromBytes(k);
        try pt.rejectIdentity();
        try pt.rejectLowOrder();
    }
    for ([2][]const u8{
        "MCowBQYDK2VwAyEAiPjXQDhEH6rrqrcTKqNmBxsvTITUX1RPeoCOzMmRDGc=",
        "MCowBQYDK2VwAyEAeXCR6Otq6PSYtnxvbUwo3ZvTmSI6ln1MLRjawJz3Zws=",
    }, 0..) |b64, i| {
        var der: [44]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 44), try std.base64.standard.Decoder.calcSizeForSlice(b64));
        try std.base64.standard.Decoder.decode(&der, b64);
        const pfx_hex = std.fmt.bytesToHex(der[0..12], .lower);
        try std.testing.expectEqualStrings("302a300506032b6570032100", &pfx_hex);
        try std.testing.expectEqualSlices(u8, &pinned_keys[0][i], der[12..44]);
    }
    for ([4]u8{ 1, 2, 3, 4 }) |seed| {
        const tkp = try Ed.KeyPair.generateDeterministic(@splat(seed));
        const tsig = (try tkp.sign(stable_m, null)).toBytes();
        try std.testing.expectEqual(@as(i8, -1), verifyManifestSignature(stable_m, &tsig, &pinned_keys[0]));
        try std.testing.expectEqual(@as(i8, -1), verifyManifestSignature(stable_m, &tsig, &pinned_keys[1]));
    }
    try std.testing.expectEqual(@as(i8, 0), verifyManifestSignature(stable_m, &sig0, &keys));
    try std.testing.expectEqual(@as(i8, 1), verifyManifestSignature(stable_m, &sig1, &keys));
    try std.testing.expectEqual(@as(i8, 1), verifyManifestSignature(stable_m, &sig1, &.{ zero_pk, kp1.public_key.bytes }));
    try std.testing.expectEqual(@as(i8, 0), verifyManifestSignature(dev_m, &dev_sig0, &keys));
    for ([_][]const u8{ &sig_bad, &flipped, sig0[0..63], &sig65 }) |s| {
        try std.testing.expectEqual(@as(i8, -1), verifyManifestSignature(stable_m, s, &keys));
    }
    try std.testing.expectEqual(@as(i8, -1), verifyManifestSignature("", &sig0, &keys));

    var st = try Target.initStable(alloc, "v9.9.9");
    defer st.deinit(alloc);
    var dt = try Target.parseDevManifest(alloc, "{\"version\":\"9.9.9\",\"commit\":\"" ++ rev ++ "\",\"build\":7}");
    defer dt.deinit(alloc);
    var dt0 = try Target.parseDevManifest(alloc, "{\"version\":\"9.9.9\",\"commit\":\"" ++ rev ++ "\",\"build\":0}");
    defer dt0.deinit(alloc);
    var digest: [64]u8 = undefined;
    try std.testing.expectEqual(@as(?[]const u8, null), extractVerifiedDigest(stable_m, &st, "macos-aarch64", &digest));
    try std.testing.expectEqualStrings(d3, &digest);
    try std.testing.expectEqual(@as(?[]const u8, null), extractVerifiedDigest(dev_m, &dt, "linux-x86_64", &digest));
    try std.testing.expectEqualStrings(d2, &digest);
    try std.testing.expectEqualStrings("bad_build", extractVerifiedDigest(dev_m, &dt0, "linux-x86_64", &digest).?);
    const bad_hdr = [_][]const u8{
        "# fx-checksums-v1 channel=dev ref=v9.9.9 version=9.9.9 build=0\n" ++ d1 ++ "  v9.9.9/fx-linux-aarch64.tar.gz\n",
        "# fx-checksums-v1 channel=stable ref=v9.9.8 version=9.9.9 build=0\n" ++ d1 ++ "  v9.9.9/fx-linux-aarch64.tar.gz\n",
        "# fx-checksums-v1 channel=stable ref=v9.9.9 version=9.9.8 build=0\n" ++ d1 ++ "  v9.9.9/fx-linux-aarch64.tar.gz\n",
        "# fx-checksums-v1 channel=stable ref=v9.9.9 version=9.9.9 build=1\n" ++ d1 ++ "  v9.9.9/fx-linux-aarch64.tar.gz\n",
        "# fx-checksums-v1\n" ++ d1 ++ "  v9.9.9/fx-linux-aarch64.tar.gz\n",
        "# fx-checksums-v1 channel=stable ref=v9.9.9 version=9.9.9 build=0\r\n" ++ d1 ++ "  v9.9.9/fx-linux-aarch64.tar.gz\n",
        "# fx-checksums-v1 channel=stable ref=v9.9.9 version=9.9.9 build=0\n" ++ comptime text_utils.repeat("A", 64) ++ "  v9.9.9/fx-linux-aarch64.tar.gz\n",
    };
    for (bad_hdr) |m| try std.testing.expectEqualStrings("bad_header", extractVerifiedDigest(m, &st, "linux-aarch64", &digest).?);
    const bad_miss = [_][]const u8{
        "# fx-checksums-v1 channel=stable ref=v9.9.9 version=9.9.9 build=0\n" ++ d1 ++ "  v9.9.9/fx-linux-aarch64.tar.gz\r\n",
        "# fx-checksums-v1 channel=stable ref=v9.9.9 version=9.9.9 build=0\n" ++ d1 ++ " v9.9.9/fx-linux-aarch64.tar.gz\n",
        "# fx-checksums-v1 channel=stable ref=v9.9.9 version=9.9.9 build=0\n" ++ d1 ++ " *v9.9.9/fx-linux-aarch64.tar.gz\n",
        "# fx-checksums-v1 channel=stable ref=v9.9.9 version=9.9.9 build=0\n" ++ d2 ++ "  v9.9.9/fx-linux-x86_64.tar.gz\n",
    };
    for (bad_miss) |m| try std.testing.expectEqualStrings("missing_entry", extractVerifiedDigest(m, &st, "linux-aarch64", &digest).?);
    const dup_m = "# fx-checksums-v1 channel=stable ref=v9.9.9 version=9.9.9 build=0\n" ++
        d1 ++ "  v9.9.9/fx-linux-aarch64.tar.gz\n" ++
        d2 ++ "  v9.9.9/fx-linux-aarch64.tar.gz\n";
    try std.testing.expectEqualStrings("duplicate_entry", extractVerifiedDigest(dup_m, &st, "linux-aarch64", &digest).?);

    var tf = try debug_trace.TestTraceFile.start(alloc, "sig.trace", "upgrade");
    defer tf.deinit(alloc);
    try writeTempFile(tf.tmp.dir, "a.bin", "x");
    const root = try io_mod.dirRealpathAlloc(alloc, tf.tmp.dir, ".");
    defer alloc.free(root);
    const bin_p = try std.Io.Dir.path.join(alloc, &.{ root, "a.bin" });
    defer alloc.free(bin_p);
    const ok_hex: [64]u8 = "2d711642b726b04401627ca9fbac32f5c8530fb1903cc4db02258717921a4881".*;
    const bad_hex: [64]u8 = @splat('0');
    try verifyFileSha256(bin_p, &ok_hex);
    try std.testing.expectError(error.ChecksumMismatch, verifyFileSha256(bin_p, &bad_hex));
    if (builtin.target.os.tag != .windows and builtin.target.os.tag != .wasi) {
        var client: std.http.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
        defer client.deinit();
        for ([_]struct { []const u8, VerifyError }{
            .{ "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", error.SignatureInvalid },
            .{ "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", error.SignatureFetchFailed },
            .{ "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 4\r\nConnection: close\r\n\r\nnope", error.SignatureFetchFailed },
            .{ "HTTP/1.1 404 Not Found\r\nContent-Encoding: gzip\r\nContent-Length: 4\r\nConnection: close\r\n\r\nnope", error.SignatureInvalid },
            .{ "HTTP/1.1 200 OK\r\nContent-Length: 64\r\nConnection: close\r\n\r\n0123456789", error.SignatureFetchFailed },
        }) |row| {
            var srv: OneAnswerServer = .{};
            try srv.start(row[0]);
            defer srv.deinit();
            const base = try srv.url(alloc);
            defer alloc.free(base);
            try std.testing.expectError(row[1], fetchVerifiedDigest(&client, base, &st, .{}, &digest));
        }
    }
    const log = try tf.finish(alloc, 16_384);
    defer alloc.free(log);
    try std.testing.expect(std.mem.find(u8, log, "schema=upgrade.verify.v1 event=upgrade.checksum.ok detail=sha256") != null);
    try std.testing.expect(std.mem.find(u8, log, "schema=upgrade.verify.v1 event=upgrade.checksum.fail detail=mismatch") != null);
    try std.testing.expect(std.mem.find(u8, log, "schema=upgrade.verify.v1 event=upgrade.sig.ok") == null);
    if (builtin.target.os.tag != .windows and builtin.target.os.tag != .wasi) {
        try std.testing.expect(std.mem.find(u8, log, "schema=upgrade.verify.v1 event=upgrade.sig.fail detail=missing_manifest") != null);
        try std.testing.expect(std.mem.find(u8, log, "schema=upgrade.verify.v1 event=upgrade.verify.net_err detail=manifest") != null);
    }
}

test "verifyFileSha256 checks 16 KiB buffer edges, bit flips, missing file, and invalid hex" {
    const alloc = std.testing.allocator;
    const max_len: usize = 65537;
    const payload = try alloc.alloc(u8, max_len);
    defer alloc.free(payload);
    for (payload, 0..) |*b, i| b.* = @truncate(i *% 31 +% 7);

    var tf = try debug_trace.TestTraceFile.start(alloc, "sha256.trace", "upgrade");
    defer tf.deinit(alloc);
    const root = try io_mod.dirRealpathAlloc(alloc, tf.tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.Io.Dir.path.join(alloc, &.{ root, "payload.bin" });
    defer alloc.free(path);
    const missing = try std.Io.Dir.path.join(alloc, &.{ root, "missing.bin" });
    defer alloc.free(missing);

    const sizes = [_]usize{ 0, 1, 8191, 8192, 8193, 16383, 16384, 16385, 32767, 32768, 32769, 49152, 65535, 65536, 65537 };
    var ok_count: usize = 0;
    var fail_count: usize = 0;
    for (sizes) |size| {
        const body = payload[0..size];
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(body, &digest, .{});
        const hex = bytesToHex(&digest);
        try writeTempFile(tf.tmp.dir, "payload.bin", body);
        try verifyFileSha256(path, &hex);
        ok_count += 1;

        if (size == 0) continue;
        const candidates = [_]usize{ 0, 16383, 16384, size - 1 };
        for (candidates, 0..) |off, ci| {
            if (off >= size) continue;
            var dup = false;
            for (candidates[0..ci]) |prev| {
                if (prev == off) dup = true;
            }
            if (dup) continue;
            body[off] ^= 0x01;
            defer body[off] ^= 0x01;
            try writeTempFile(tf.tmp.dir, "payload.bin", body);
            try std.testing.expectError(error.ChecksumMismatch, verifyFileSha256(path, &hex));
            fail_count += 1;
        }
    }

    const sample = payload[0..32];
    var sample_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(sample, &sample_digest, .{});
    const sample_hex = bytesToHex(&sample_digest);
    try writeTempFile(tf.tmp.dir, "payload.bin", sample);
    try std.testing.expectError(error.ChecksumMismatch, verifyFileSha256(missing, &sample_hex));
    fail_count += 1;

    var upper = sample_hex;
    for (&upper) |*c| c.* = std.ascii.toUpper(c.*);
    try std.testing.expect(!std.mem.eql(u8, &upper, &sample_hex));
    try std.testing.expectError(error.ChecksumMismatch, verifyFileSha256(path, &upper));
    fail_count += 1;

    var nul_tail = sample_hex;
    nul_tail[63] = 0;
    var space_tail = sample_hex;
    space_tail[63] = ' ';
    var non_hex = sample_hex;
    non_hex[0] = 'g';
    const all_zero: [64]u8 = @splat('0');
    var flip_first = sample_hex;
    flip_first[0] = if (flip_first[0] == '0') '1' else '0';
    var flip_last = sample_hex;
    flip_last[63] = if (flip_last[63] == '0') '1' else '0';
    for ([_][64]u8{ nul_tail, space_tail, non_hex, all_zero, flip_first, flip_last }) |bad| {
        try std.testing.expectError(error.ChecksumMismatch, verifyFileSha256(path, &bad));
        fail_count += 1;
    }

    const log = try tf.finish(alloc, 32_768);
    defer alloc.free(log);
    try std.testing.expectEqual(ok_count, std.mem.count(u8, log, "schema=upgrade.verify.v1 event=upgrade.checksum.ok detail=sha256"));
    try std.testing.expectEqual(fail_count, std.mem.count(u8, log, "schema=upgrade.verify.v1 event=upgrade.checksum.fail detail=mismatch"));
}

test "fixed-seed fuzz: verifyFileSha256 across 16 KiB boundaries" {
    const seed: u64 = 0x7c4e2a91;
    const alloc = std.testing.allocator;
    const max_len: usize = 96 * 1024;
    const data = try alloc.alloc(u8, max_len + 1);
    defer alloc.free(data);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.Io.Dir.path.join(alloc, &.{ root, "fuzz.bin" });
    defer alloc.free(path);

    const anchors = [_]usize{ 0, 8192, 16384, 32768, 49152, 65536 };
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    var iter: usize = 0;
    var len: usize = 0;
    errdefer std.debug.print("verifyFileSha256 fuzz failed: seed=0x{x} iter={d} len={d}\n", .{ seed, iter, len });

    while (iter < 256) : (iter += 1) {
        if (rng.uintLessThan(u8, 4) < 3) {
            const center = anchors[rng.uintLessThan(usize, anchors.len)];
            const delta = rng.intRangeAtMost(isize, -64, 64);
            const shifted = @as(isize, @intCast(center)) + delta;
            len = @intCast(std.math.clamp(shifted, 0, @as(isize, @intCast(max_len))));
        } else {
            len = rng.uintAtMost(usize, max_len);
        }
        const body = data[0..len];
        rng.bytes(body);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(body, &digest, .{});
        const hex = bytesToHex(&digest);

        try writeTempFile(tmp.dir, "fuzz.bin", body);
        try verifyFileSha256(path, &hex);

        if (len > 0) {
            const off = rng.uintLessThan(usize, len);
            const bit: u3 = rng.int(u3);
            body[off] ^= @as(u8, 1) << bit;
            try writeTempFile(tmp.dir, "fuzz.bin", body);
            try std.testing.expectError(error.ChecksumMismatch, verifyFileSha256(path, &hex));
            body[off] ^= @as(u8, 1) << bit;

            try writeTempFile(tmp.dir, "fuzz.bin", body[0 .. len - 1]);
            try std.testing.expectError(error.ChecksumMismatch, verifyFileSha256(path, &hex));
        } else {
            var bad_hex = hex;
            const pos = rng.uintLessThan(usize, 64);
            bad_hex[pos] = if (bad_hex[pos] == '0') '1' else '0';
            try std.testing.expectError(error.ChecksumMismatch, verifyFileSha256(path, &bad_hex));
        }

        data[len] = rng.int(u8);
        try writeTempFile(tmp.dir, "fuzz.bin", data[0 .. len + 1]);
        try std.testing.expectError(error.ChecksumMismatch, verifyFileSha256(path, &hex));
    }
}

const sig_fuzz_max_bytes: usize = max_manifest_bytes + sig_bytes;

fn fuzzUpgradeSignature(keys: [2][32]u8, smith: *std.testing.Smith) anyerror!void {
    var buf: [sig_fuzz_max_bytes]u8 = undefined;
    const bytes = buf[0..@intCast(smith.slice(&buf))];
    const split = @min(bytes.len, sig_bytes);
    const sig = bytes[0..split];
    const manifest = bytes[split..];
    try std.testing.expectEqual(@as(i8, -1), verifyManifestSignature(manifest, sig, &pinned_keys[0]));
    const got = verifyManifestSignature(manifest, sig, &keys);
    if (sig.len != sig_bytes or manifest.len == 0) try std.testing.expectEqual(@as(i8, -1), got);
    if (bytes.len > sig_bytes) try std.testing.expectEqual(@as(i8, -1), verifyManifestSignature(manifest, bytes[0 .. sig_bytes + 1], &keys));
    var ver = "9.9.9".*;
    var sref = "v9.9.9".*;
    var rev = text_utils.repeat("a", 40).*;
    var dref = ("dev/" ++ text_utils.repeat("a", 40)).*;
    for ([_]Target{
        .{ .stable = .{ .version = &ver, .artifact_ref = &sref } },
        .{ .dev = .{ .version = &ver, .revision = &rev, .artifact_ref = &dref, .build = 7 } },
    }) |t| {
        var digest: [64]u8 = undefined;
        if (extractVerifiedDigest(manifest, &t, "linux-x86_64", &digest)) |reason| {
            try std.testing.expect(std.mem.eql(u8, reason, "bad_build") or std.mem.eql(u8, reason, "bad_header") or std.mem.eql(u8, reason, "missing_entry") or std.mem.eql(u8, reason, "duplicate_entry"));
            continue;
        }
        for (digest) |c| try std.testing.expect((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'));
        try std.testing.expect(std.mem.find(u8, manifest, &digest) != null);
    }
}

test "fuzz upgrade_signature" {
    const kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(1));
    const keys: [2][32]u8 = .{ kp.public_key.bytes, @splat(0) };
    const zero_sig = text_utils.repeat("\x00", sig_bytes);
    try std.testing.fuzz(keys, fuzzUpgradeSignature, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            text_utils.repeat("\x01", 63),
            zero_sig,
            zero_sig ++ "# fx-checksums-v1 channel=stable ref=v9.9.9 version=9.9.9 build=0\n" ++ text_utils.repeat("1", 64) ++ "  v9.9.9/fx-linux-x86_64.tar.gz\n",
            zero_sig ++ "# fx-checksums-v1\n",
            zero_sig ++ "\xff\x00\r\n",
        }) ++ @import("fuzz_corpus").upgrade_signature.*),
    });
}

test "every saved input of the upgrade_signature fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").upgrade_signature, sig_fuzz_max_bytes);
}
