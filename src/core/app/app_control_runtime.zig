//! Opt-in external control directory (`--control-dir`) for interactive TUI
//! sessions. When unset, fx performs no directory I/O.
//!
//! Every file in it is signed. The controller hands fx a per-launch key once,
//! through an inherited fd (`--control-key-fd`), which fx reads before any tool
//! runs and then closes; the key never reaches a child, a file, or a trace.
//! A command must carry an HMAC-SHA256 under that key over its session and its
//! exact payload, so a file that the agent's own tools write is refused, and
//! fx signs wait.json and each ack the same way, so the controller can trust
//! what it shows the person (`sealEnvelope`). A fresh key per launch and the
//! ids a launch has seen refuse replays. The folders are private (0700, owned
//! by this user) and the files 0600, and fx's file tools never write inside
//! the root (`permissions.protectControlRoot`).
//!
//! fx's own upgrade relaunch keeps the channel: it writes the same key, the
//! seen ids, and the wait and permission request counts into a fresh Unix
//! socket whose read end is the only fd the new fx inherits, and passes the root and
//! that fd as the launch flags (`prepareHandoff`). The controller's commands
//! stay valid, a command taken before the relaunch stays a replay, and an old
//! answer cannot match a new prompt's id.
//!
//! Layout under `<root>/<session_id>/`:
//! - `wait.json`: atomic snapshot of the active question, approval, or recovery
//!   prompt; removed when no modal prompt is active or on exit.
//! - `inbox/<id>.json`: one command written atomically by an external caller,
//!   named by its own `id`.
//! - `acks/<id>.json`: atomic receipt written before the inbox file is removed.
//! - `rejected/<name>.json`: a command fx did not apply, moved out of inbox/
//!   after its ack, so the caller can still read what it sent.
//!
//! An `answer_question` names the ask it answers by `wait_id`, the prompt in
//! this process's wait.json, or by `call_id`, the `ask_user_question` call a
//! stopped turn left open: a resume applies a waiting answer for that call
//! before the turn goes on (`takeResumedAnswer`). A live prompt does not know
//! its call id, so a live answer uses `wait_id`. A `quit` while a turn waits
//! or runs closes as a closed window does, so the next launch resumes that
//! turn and a waiting answer can reach it. An approval that allows a
//! tool names both the `wait_id` of the wait.json that showed it and its
//! `request_id`, and fx applies it only while that same prompt, from the same
//! worker, is open, so a late answer never allows another worker's request
//! that reuses the id (`approvalMismatch`). An MCP call's wait.json carries its
//! server, its tool, and the argument preview the terminal shows; when fx
//! cannot name them, it offers only a deny and refuses an allow.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const text_utils = @import("../shared/text_utils.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const secret = @import("../auth/secret.zig");
const types = @import("../shared/types.zig");
const permissions = @import("../permissions/permissions.zig");
const continuation = @import("../continuation/continuation.zig");
const session_codec = @import("../session/session_codec.zig");
const toolbox = @import("../tooling/toolbox.zig");
const ask_user_question = @import("../../tools/agent/ask_user_question.zig");
const question_answer = @import("../agent/question_answer.zig");
const question_prompt = @import("../agent/question_prompt.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const execution_memory = @import("../agent/execution_memory.zig");
const runtime_execution_memory = @import("../agent/runtime/execution_memory.zig");
const permission_request = @import("../permissions/permission_request.zig");
const approval_prompt = @import("../permissions/approval_prompt.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const input_question_runtime = @import("input_question_runtime.zig");
const input_approval_runtime = @import("input_approval_runtime.zig");
const input_submit_runtime = @import("input_submit_runtime.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const agents = @import("../agents/agents.zig");

const Allocator = std.mem.Allocator;

const poll_interval_ms: i64 = 200;
const max_command_bytes: usize = 256 * 1024;
const max_id_bytes: usize = 128;
const max_answers: usize = question_answer.max_questions;

const QuitMode = enum {
    when_rest_or_waiting,
    now,
};

const CommandOp = union(enum) {
    answer_question: struct {
        wait_id: ?[]const u8 = null,
        call_id: ?[]const u8 = null,
        cancel: bool = false,
        answers: []const []const u8 = &.{},
    },
    answer_approval: struct {
        wait_id: ?[]const u8 = null,
        request_id: ?u64 = null,
        decision: types.ToolPermissionDecision,
    },
    answer_recovery: struct {
        wait_id: ?[]const u8 = null,
        choice: []const u8,
    },
    send_prompt: struct {
        text: []const u8,
        if_idle: bool = false,
    },
    quit: struct {
        mode: QuitMode = .when_rest_or_waiting,
    },
};

const Command = struct {
    id: []const u8,
    op_name: []const u8,
    op: CommandOp,
};

const AckStatus = enum {
    applied,
    rejected,
    busy,
};

pub const key_bytes = 32;
pub const Key = [key_bytes]u8;
const key_hex_bytes = key_bytes * 2;
/// How long startup waits for the key (RULES.md R2.3).
const key_read_timeout_ms: i64 = 2000;
/// The most command ids one key takes, across the upgrade relaunches that
/// keep it, to refuse replays (RULES.md R3.7). Bounded so a relaunch's
/// handoff fits in one pipe buffer. Past it, only a quit that ends fx at
/// once still applies (`pastCapAdmits`).
const max_seen_commands: usize = 2000;
/// Each seen id crosses a relaunch as this many bytes of its keyed digest.
const seen_digest_bytes = 8;
const handoff_label = "fx-control-handoff-v1";
const max_handoff_line_bytes = 96;
/// The most bytes a key fd may hold: the hex key and its line ending, then,
/// from fx's own upgrade relaunch only, the handoff line and every seen digest.
const max_key_input_bytes = key_hex_bytes + 2 + max_handoff_line_bytes + max_seen_commands * seen_digest_bytes;
/// The smallest pipe buffer fx relies on: macOS starts each pipe at 16 KiB.
/// The relaunch writes the whole handoff before the new fx can read it.
const min_pipe_buffer_bytes = 16 * 1024;

comptime {
    std.debug.assert(max_key_input_bytes <= min_pipe_buffer_bytes);
}

const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const mac_bytes = HmacSha256.mac_length;

/// What a signed file is: the MAC of each kind starts with its own label, so a
/// signature for one kind never passes as another.
const Domain = enum {
    command,
    wait,
    ack,

    fn label(self: Domain) []const u8 {
        return switch (self) {
            .command => "fx-control-command-v1",
            .wait => "fx-control-wait-v1",
            .ack => "fx-control-ack-v1",
        };
    }
};

/// HMAC-SHA256 under `key` of `label 0x00 session_id 0x00 payload`.
fn macOf(key: *const Key, domain: Domain, session_id: []const u8, payload: []const u8) [mac_bytes]u8 {
    var out: [mac_bytes]u8 = undefined;
    var hmac = HmacSha256.init(key);
    hmac.update(domain.label());
    hmac.update("\x00");
    hmac.update(session_id);
    hmac.update("\x00");
    hmac.update(payload);
    hmac.final(&out);
    return out;
}

/// `{"payload":"<payload as a JSON string>","mac":"<64 lowercase hex>"}` and a
/// newline. The caller owns the result.
fn sealEnvelope(alloc: Allocator, key: *const Key, domain: Domain, session_id: []const u8, payload: []const u8) ![]u8 {
    const hex = std.fmt.bytesToHex(macOf(key, domain, session_id, payload), .lower);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\"payload\":");
    try text_utils.writeJsonCompact(payload, w);
    try w.writeAll(",\"mac\":\"");
    try w.writeAll(&hex);
    try w.writeAll("\"}\n");
    return out.toOwnedSlice();
}

const EnvelopeError = error{ InvalidEnvelope, BadSignature, OutOfMemory };

/// The payload of a sealed file whose MAC verifies under `key` for
/// `session_id` and `domain`, allocated in `arena`. A missing or wrong MAC is
/// `BadSignature`. Never panics on arbitrary bytes.
fn openEnvelope(arena: Allocator, key: *const Key, domain: Domain, session_id: []const u8, bytes: []const u8) EnvelopeError![]const u8 {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidEnvelope,
    };
    if (root != .object) return error.InvalidEnvelope;
    const payload = root.object.get("payload") orelse return error.InvalidEnvelope;
    if (payload != .string) return error.InvalidEnvelope;
    const mac_value = root.object.get("mac") orelse return error.BadSignature;
    if (mac_value != .string or mac_value.string.len != mac_bytes * 2) return error.BadSignature;
    var got: [mac_bytes]u8 = undefined;
    _ = std.fmt.hexToBytes(&got, mac_value.string) catch return error.BadSignature;
    const want = macOf(key, domain, session_id, payload.string);
    if (!std.crypto.timing_safe.eql([mac_bytes]u8, got, want)) return error.BadSignature;
    return payload.string;
}

/// 64 hex digits and at most one line ending.
fn parseKey(text: []const u8) error{ControlKeyInvalid}!Key {
    var hex = text;
    if (std.mem.endsWith(u8, hex, "\r\n")) {
        hex = hex[0 .. hex.len - 2];
    } else if (std.mem.endsWith(u8, hex, "\n")) {
        hex = hex[0 .. hex.len - 1];
    }
    if (hex.len != key_hex_bytes) return error.ControlKeyInvalid;
    var key: Key = undefined;
    _ = std.fmt.hexToBytes(&key, hex) catch return error.ControlKeyInvalid;
    return key;
}

/// What a key fd held: the key, and the state of the process an upgrade
/// relaunch came from, when fx relaunched itself.
const KeyInput = struct {
    key: Key,
    inherited: ?Inherited = null,
};

/// The control state an upgrade relaunch hands to the new fx with the same
/// key, so open waits keep their ids and a command taken before the relaunch
/// is still a replay after it. `seen` borrows the input: one little-endian
/// `seenDigest` per id.
const Inherited = struct {
    wait_seq: u64,
    next_request_id: u64,
    seen: []const u8,
};

/// The key line, then, only from fx's own relaunch,
/// `fx-control-handoff-v1 wait_seq=<n> next_request_id=<n> seen=<count>`, a
/// newline, and `count` digests of `seen_digest_bytes` each.
fn parseKeyInput(bytes: []const u8) error{ControlKeyInvalid}!KeyInput {
    const key_end = (std.mem.findScalar(u8, bytes, '\n') orelse return .{ .key = try parseKey(bytes) }) + 1;
    const key = try parseKey(bytes[0..key_end]);
    const rest = bytes[key_end..];
    if (rest.len == 0) return .{ .key = key };
    const line_end = std.mem.findScalar(u8, rest, '\n') orelse return error.ControlKeyInvalid;
    if (line_end > max_handoff_line_bytes) return error.ControlKeyInvalid;
    var words = std.mem.tokenizeScalar(u8, rest[0..line_end], ' ');
    if (!std.mem.eql(u8, words.next() orelse "", handoff_label)) return error.ControlKeyInvalid;
    const wait_seq = try handoffField(words.next(), "wait_seq=");
    const next_request_id = try handoffField(words.next(), "next_request_id=");
    const count = try handoffField(words.next(), "seen=");
    if (words.next() != null or count > max_seen_commands) return error.ControlKeyInvalid;
    const digests = rest[line_end + 1 ..];
    if (digests.len != count * seen_digest_bytes) return error.ControlKeyInvalid;
    return .{ .key = key, .inherited = .{ .wait_seq = wait_seq, .next_request_id = next_request_id, .seen = digests } };
}

fn handoffField(word: ?[]const u8, name: []const u8) error{ControlKeyInvalid}!u64 {
    const text = word orelse return error.ControlKeyInvalid;
    if (!std.mem.startsWith(u8, text, name)) return error.ControlKeyInvalid;
    return std.fmt.parseInt(u64, text[name.len..], 10) catch error.ControlKeyInvalid;
}

/// What the new fx reads on its key fd after an upgrade relaunch: the key,
/// the handoff line, and `seen`'s digests. The caller owns the result and
/// zeroes it before it frees it.
fn encodeHandoff(alloc: Allocator, key: *const Key, wait_seq: u64, next_request_id: u64, seen: *const SeenSet) ![]u8 {
    // The writer gives back each block it grows out of, and the key is in
    // each, so every block is wiped (R4.8). The result comes from `alloc`.
    var wiping: secret.Wiping = .init(alloc);
    var out: std.Io.Writer.Allocating = .init(wiping.allocator());
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll(&std.fmt.bytesToHex(key.*, .lower));
    try w.print("\n{s} wait_seq={d} next_request_id={d} seen={d}\n", .{ handoff_label, wait_seq, next_request_id, seen.count() });
    var it = seen.keyIterator();
    while (it.next()) |digest| {
        var bytes: [seen_digest_bytes]u8 = undefined;
        std.mem.writeInt(u64, &bytes, digest.*, .little);
        try w.writeAll(&bytes);
    }
    return out.toOwnedSlice();
}

/// Reads a key fd once, to the end of its input, and closes it whatever
/// happens, so no child inherits it. Waits at most `timeout_ms`. The fd must
/// be a Unix socket: another process of this user can reopen a pipe or a
/// file through `/proc/<pid>/fd` in the moment after exec, before fx is
/// non-dumpable, and copy the key out of it, but never a socket (test "the
/// key reads once from its fd as 64 hex digits, and the fd is closed after").
/// The caller owns the result and zeroes it before it frees it.
fn readKeyInput(alloc: Allocator, fd: i32, timeout_ms: i64) error{ ControlKeyUnreadable, ControlKeyInvalid, ControlKeyNotSocket, OutOfMemory }![]u8 {
    defer _ = std.c.close(fd);
    const stat = ownerAndMode(fd) catch return error.ControlKeyUnreadable;
    if (stat.mode & file_type_mask != socket_file_type) return error.ControlKeyNotSocket;
    const buf = try alloc.alloc(u8, max_key_input_bytes + 1);
    defer {
        std.crypto.secureZero(u8, buf);
        alloc.free(buf);
    }
    var len: usize = 0;
    const deadline = io_mod.milliTimestamp() + timeout_ms;
    while (true) {
        const left = deadline - io_mod.milliTimestamp();
        if (left <= 0) return error.ControlKeyUnreadable;
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&fds, @intCast(left)) catch return error.ControlKeyUnreadable;
        if (ready == 0) return error.ControlKeyUnreadable;
        if (len == buf.len) return error.ControlKeyInvalid;
        const n = std.posix.read(fd, buf[len..]) catch return error.ControlKeyUnreadable;
        if (n == 0) break;
        len += n;
    }
    return alloc.dupe(u8, buf[0..len]);
}

/// The default wait for the key at startup.
pub fn readKeyInputAtStartup(alloc: Allocator, fd: i32) ![]u8 {
    return readKeyInput(alloc, fd, key_read_timeout_ms);
}

/// The socket buffer the handoff asks for on each end: macOS gives a Unix
/// stream socket 8 KiB unless asked, less than a full handoff.
const handoff_socket_buffer_bytes: c_int = 64 * 1024;

/// A Unix socket pair that holds `bytes` for the next fx to read on its key
/// fd. A socket, not a pipe: Linux resets a process's non-dumpable flag on
/// exec, and until the new fx sets it again another process of this user
/// could reopen a pipe through `/proc/<pid>/fd` and copy it with `tee(2)`,
/// which no socket allows (test "the handoff's read end is a socket that /proc
/// cannot reopen, and the largest handoff fits"). Both ends
/// are close-on-exec, so nothing fx starts inherits them; the relaunch clears
/// it on the read end alone, right before it replaces the process. The write
/// end never blocks: a handoff that does not fit is an error, never a hang.
/// Returns the read end; the write end is closed, so the reader sees the end.
fn handoffSocket(bytes: []const u8) error{ HandoffChannelFailed, HandoffTooLarge }!i32 {
    var fds: [2]std.c.fd_t = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.HandoffChannelFailed;
    var keep_read = false;
    defer if (!keep_read) {
        _ = std.c.close(fds[0]);
    };
    defer _ = std.c.close(fds[1]);
    for (fds) |fd| {
        if (std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC)) != 0) return error.HandoffChannelFailed;
    }
    const size = handoff_socket_buffer_bytes;
    if (std.c.setsockopt(fds[1], std.c.SOL.SOCKET, std.c.SO.SNDBUF, &size, @sizeOf(c_int)) != 0) return error.HandoffChannelFailed;
    if (std.c.setsockopt(fds[0], std.c.SOL.SOCKET, std.c.SO.RCVBUF, &size, @sizeOf(c_int)) != 0) return error.HandoffChannelFailed;
    const flags = std.c.fcntl(fds[1], std.c.F.GETFL, @as(c_int, 0));
    if (flags < 0) return error.HandoffChannelFailed;
    if (std.c.fcntl(fds[1], std.c.F.SETFL, flags | @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true }))) != 0) return error.HandoffChannelFailed;
    var written: usize = 0;
    while (written < bytes.len) {
        const n = std.c.write(fds[1], bytes[written..].ptr, bytes.len - written);
        if (n <= 0) return error.HandoffTooLarge;
        written += @intCast(n);
    }
    keep_read = true;
    return fds[0];
}

/// Makes fx non-dumpable before anything else runs when it was started with
/// a key fd, so the fd's key is never readable through `/proc` or a debugger
/// while startup runs, when another process of this user could otherwise
/// copy it from fx's memory (test "only a launch that names a key fd turns
/// non-dumpable before start"). Covers a controller's first launch and fx's
/// own upgrade relaunch alike.
pub fn protectBeforeStart(argc: c_int, argv: [*][*:0]c_char) void {
    var index: usize = 1;
    while (index < @as(usize, @intCast(@max(argc, 0)))) : (index += 1) {
        if (!namesKeyFd(std.mem.span(@as([*:0]const u8, @ptrCast(argv[index]))))) continue;
        // Safe to ignore: configure makes the same call before it uses the
        // key and refuses to start when it fails.
        denyMemoryReads() catch {};
        return;
    }
}

fn namesKeyFd(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--control-key-fd") or std.mem.startsWith(u8, arg, "--control-key-fd=");
}

/// What an upgrade relaunch passes to the new fx: the read end of its key
/// socket and the control root, absolute. Owned; `deinit` closes and frees.
pub const Handoff = struct {
    read_fd: i32,
    root_dir: []u8,

    pub fn deinit(self: *Handoff, alloc: Allocator) void {
        _ = std.c.close(self.read_fd);
        alloc.free(self.root_dir);
        self.* = undefined;
    }
};

pub const HandoffResult = union(enum) {
    /// No control dir: the relaunch is unchanged.
    off,
    ready: Handoff,
    /// The control dir could not be handed over, so fx does not relaunch.
    failed: anyerror,
};

const SeenSet = std.AutoHashMapUnmanaged(u64, void);

/// An id as the seen set keeps it: 8 bytes of its HMAC under the key, so the
/// set stays small enough to cross a relaunch and the agent cannot pick ids
/// that collide.
fn seenDigest(key: *const Key, id: []const u8) u64 {
    var out: [mac_bytes]u8 = undefined;
    var hmac = HmacSha256.init(key);
    hmac.update("fx-control-seen-v1\x00");
    hmac.update(id);
    hmac.final(&out);
    return std.mem.readInt(u64, out[0..seen_digest_bytes], .little);
}

/// Stops other processes of this user from reading fx's memory, where the key
/// lives: a non-dumpable process on Linux, and no debugger attach on macOS.
fn denyMemoryReads() error{ControlProtectFailed}!void {
    switch (comptime builtin.target.os.tag) {
        .linux => _ = std.posix.prctl(.SET_DUMPABLE, .{@as(usize, 0)}) catch return error.ControlProtectFailed,
        .macos => std.posix.ptrace(@intCast(@backingInt(std.c.PT.DENY_ATTACH)), 0, 0, 0) catch return error.ControlProtectFailed,
        else => {},
    }
}

const Seen = enum { fresh, replayed, full };

/// Whether a command whose id the full seen set could not take still
/// applies: only a quit that ends fx now. fx exits before any copy of it
/// could arrive, and the key dies with this process, since a quit never
/// relaunches, so no replay can follow. A quit that would wait for the turn,
/// and every other op, could be replayed later, so it is refused.
fn pastCapAdmits(op: CommandOp, exits_now: bool) bool {
    return op == .quit and exits_now;
}

pub const State = struct {
    /// Absolute. Null when the control dir is off.
    root_dir: ?[]u8 = null,
    /// Set with `root_dir`.
    key: Key = @splat(0),
    session_id: ?[]u8 = null,
    dirs: ?SessionDirs = null,
    /// The command ids this key has taken, as `seenDigest`s, so a replayed
    /// command is refused, also after an upgrade relaunch.
    seen: SeenSet = .empty,
    /// The next permission request id of the process an upgrade relaunch came
    /// from, for the main worker to continue (`adoptHandoffState`).
    inherited_next_request_id: ?u64 = null,
    next_poll_ms: i64 = 0,
    wait_seq: u64 = 0,
    active_wait_id: ?[]u8 = null,
    active_wait_hash: u64 = 0,
    wait_file_present: bool = false,

    fn enabled(self: *const State) bool {
        return self.root_dir != null;
    }

    /// Turns the control dir on at `path` with the key fd's input, which
    /// `readKeyInput` read, or leaves it off when `path` is null. Runs before
    /// any tool can run.
    pub fn configure(self: *State, alloc: Allocator, path: ?[]const u8, key_input: ?[]const u8) !void {
        const raw = path orelse return;
        const input = try parseKeyInput(key_input orelse return error.ControlKeyUnreadable);
        self.key = input.key;
        if (input.inherited) |inherited| {
            self.wait_seq = inherited.wait_seq;
            self.inherited_next_request_id = inherited.next_request_id;
            try self.seen.ensureTotalCapacity(alloc, @intCast(inherited.seen.len / seen_digest_bytes));
            var index: usize = 0;
            while (index < inherited.seen.len) : (index += seen_digest_bytes) {
                self.seen.putAssumeCapacity(std.mem.readInt(u64, inherited.seen[index..][0..seen_digest_bytes], .little), {});
            }
        }
        const trimmed = std.mem.trimEnd(u8, std.mem.trim(u8, raw, " \t\r\n"), "/");
        if (trimmed.len == 0) return error.ControlDirUnsafe;
        const absolute = if (std.Io.Dir.path.isAbsolute(trimmed)) try alloc.dupe(u8, trimmed) else blk: {
            const cwd = try io_mod.realpathAlloc(alloc, ".");
            defer alloc.free(cwd);
            break :blk try std.Io.Dir.path.join(alloc, &.{ cwd, trimmed });
        };
        errdefer alloc.free(absolute);
        try permissions.protectControlRoot(absolute);
        try denyMemoryReads();
        self.root_dir = absolute;
    }

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.leaveSession(alloc);
        if (self.root_dir) |dir| alloc.free(dir);
        self.seen.deinit(alloc);
        std.crypto.secureZero(u8, &self.key);
        self.* = .{};
    }

    /// Removes the session's wait.json, closes its folders, and forgets its
    /// wait, so nothing of the session stays on disk or open.
    fn leaveSession(self: *State, alloc: Allocator) void {
        self.clearWaitFile();
        self.closeSession(alloc);
        if (self.active_wait_id) |id| alloc.free(id);
        self.active_wait_id = null;
        self.active_wait_hash = 0;
    }

    fn closeSession(self: *State, alloc: Allocator) void {
        if (self.dirs) |*dirs| dirs.close();
        self.dirs = null;
        if (self.session_id) |id| alloc.free(id);
        self.session_id = null;
    }

    fn clearWaitFile(self: *State) void {
        if (!self.wait_file_present) return;
        defer self.wait_file_present = false;
        const dirs = self.dirs orelse return;
        // Safe to ignore FileNotFound or teardown I/O failure on exit.
        dirs.session.deleteFile(io_mod.getIo(), "wait.json") catch {};
    }

    /// Takes `id` once per key.
    fn noteSeen(self: *State, alloc: Allocator, id: []const u8) Seen {
        const digest = seenDigest(&self.key, id);
        if (self.seen.contains(digest)) return .replayed;
        if (self.seen.count() >= max_seen_commands) return .full;
        self.seen.put(alloc, digest, {}) catch return .full;
        return .fresh;
    }
};

/// A session's control folders, held open so a path swapped under them
/// cannot redirect the channel.
const SessionDirs = struct {
    session: std.Io.Dir,
    inbox: std.Io.Dir,
    acks: std.Io.Dir,
    rejected: std.Io.Dir,

    fn close(self: *SessionDirs) void {
        const io = io_mod.getIo();
        self.rejected.close(io);
        self.acks.close(io);
        self.inbox.close(io);
        self.session.close(io);
    }
};

fn isSafeId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_id_bytes) return false;
    if (std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return false;
    for (id) |ch| {
        const ok = std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.';
        if (!ok) return false;
    }
    return true;
}

/// Decodes one command JSON payload into `arena`. Never panics on arbitrary
/// bytes; returns `error.InvalidCommand` on any schema or validation error.
fn decodeCommand(arena: Allocator, bytes: []const u8) !Command {
    if (bytes.len == 0 or bytes.len > max_command_bytes) return error.InvalidCommand;
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidCommand,
    };
    if (root != .object) return error.InvalidCommand;
    const obj = root.object;

    const id_val = obj.get("id") orelse return error.InvalidCommand;
    if (id_val != .string or !isSafeId(id_val.string)) return error.InvalidCommand;
    const op_val = obj.get("op") orelse return error.InvalidCommand;
    if (op_val != .string) return error.InvalidCommand;

    const op_name = op_val.string;
    if (std.mem.eql(u8, op_name, "answer_question")) {
        const wait_id = try optionalNonEmptyString(obj.get("wait_id"));
        const call_id = try optionalNonEmptyString(obj.get("call_id"));
        const cancel = try optionalBool(obj.get("cancel"), false);
        if (cancel) {
            return .{
                .id = id_val.string,
                .op_name = op_name,
                .op = .{ .answer_question = .{ .wait_id = wait_id, .call_id = call_id, .cancel = true } },
            };
        }
        const answers_val = obj.get("answers") orelse return error.InvalidCommand;
        if (answers_val != .array) return error.InvalidCommand;
        const items = answers_val.array.items;
        if (items.len == 0 or items.len > max_answers) return error.InvalidCommand;
        const answers = try arena.alloc([]const u8, items.len);
        for (items, 0..) |item, i| {
            if (item != .string) return error.InvalidCommand;
            if (std.mem.trim(u8, item.string, " \t\r\n").len == 0) return error.InvalidCommand;
            answers[i] = item.string;
        }
        return .{
            .id = id_val.string,
            .op_name = op_name,
            .op = .{ .answer_question = .{ .wait_id = wait_id, .call_id = call_id, .cancel = false, .answers = answers } },
        };
    }

    if (std.mem.eql(u8, op_name, "answer_approval")) {
        const wait_id = try optionalNonEmptyString(obj.get("wait_id"));
        const request_id = try optionalU64(obj.get("request_id"));
        const decision_val = obj.get("decision") orelse return error.InvalidCommand;
        if (decision_val != .string) return error.InvalidCommand;
        const decision: types.ToolPermissionDecision = if (std.mem.eql(u8, decision_val.string, "allow_once"))
            .once
        else if (std.mem.eql(u8, decision_val.string, "allow_session"))
            .always
        else if (std.mem.eql(u8, decision_val.string, "deny"))
            .deny
        else
            return error.InvalidCommand;
        // An allow without the prompt's wait id and the request's id could
        // allow a request the caller never saw (RULES.md R4.2); a deny needs
        // neither.
        if (decision != .deny and (wait_id == null or request_id == null)) return error.InvalidCommand;
        return .{
            .id = id_val.string,
            .op_name = op_name,
            .op = .{ .answer_approval = .{ .wait_id = wait_id, .request_id = request_id, .decision = decision } },
        };
    }

    if (std.mem.eql(u8, op_name, "answer_recovery")) {
        const wait_id = try optionalNonEmptyString(obj.get("wait_id"));
        const choice_val = obj.get("choice") orelse return error.InvalidCommand;
        if (choice_val != .string) return error.InvalidCommand;
        if (std.mem.trim(u8, choice_val.string, " \t\r\n").len == 0) return error.InvalidCommand;
        return .{
            .id = id_val.string,
            .op_name = op_name,
            .op = .{ .answer_recovery = .{ .wait_id = wait_id, .choice = choice_val.string } },
        };
    }

    if (std.mem.eql(u8, op_name, "send_prompt")) {
        const text_val = obj.get("text") orelse return error.InvalidCommand;
        if (text_val != .string) return error.InvalidCommand;
        if (std.mem.trim(u8, text_val.string, " \t\r\n").len == 0) return error.InvalidCommand;
        const if_idle = try optionalBool(obj.get("if_idle"), false);
        return .{
            .id = id_val.string,
            .op_name = op_name,
            .op = .{ .send_prompt = .{ .text = text_val.string, .if_idle = if_idle } },
        };
    }

    if (std.mem.eql(u8, op_name, "quit")) {
        const mode_str = try optionalNonEmptyString(obj.get("mode"));
        const mode: QuitMode = if (mode_str == null or std.mem.eql(u8, mode_str.?, "when_rest_or_waiting"))
            .when_rest_or_waiting
        else if (std.mem.eql(u8, mode_str.?, "now"))
            .now
        else
            return error.InvalidCommand;
        return .{
            .id = id_val.string,
            .op_name = op_name,
            .op = .{ .quit = .{ .mode = mode } },
        };
    }

    return error.InvalidCommand;
}

fn optionalNonEmptyString(value: ?std.json.Value) !?[]const u8 {
    const v = value orelse return null;
    if (v == .null) return null;
    if (v != .string or v.string.len == 0) return error.InvalidCommand;
    return v.string;
}

fn optionalBool(value: ?std.json.Value, default_val: bool) !bool {
    const v = value orelse return default_val;
    if (v == .null) return default_val;
    if (v != .bool) return error.InvalidCommand;
    return v.bool;
}

fn optionalU64(value: ?std.json.Value) !?u64 {
    const v = value orelse return null;
    if (v == .null) return null;
    if (v != .integer or v.integer < 0) return error.InvalidCommand;
    return @intCast(v.integer);
}

/// The ids of the ask a command may answer. A live prompt knows only its
/// `wait_id`; a stopped turn's open call, read back on resume, only its
/// `call_id`.
const OpenAsk = struct {
    wait_id: ?[]const u8 = null,
    call_id: ?[]const u8 = null,
};

const AskMismatch = enum { wrong_call_id, wrong_wait_id };

/// Why a command that names `want_wait_id` and `want_call_id` does not answer
/// `open`, or null when each id it names is `open`'s.
fn askMismatch(want_wait_id: ?[]const u8, want_call_id: ?[]const u8, open: OpenAsk) ?AskMismatch {
    if (want_call_id) |want| {
        const have = open.call_id orelse return .wrong_call_id;
        if (!std.mem.eql(u8, want, have)) return .wrong_call_id;
    }
    if (want_wait_id) |want| {
        const have = open.wait_id orelse return .wrong_wait_id;
        if (!std.mem.eql(u8, want, have)) return .wrong_wait_id;
    }
    return null;
}

/// Whether `cmd` answers the call a stopped turn left open, by its call id.
/// A wait id names a prompt of the process that wrote it, so after a restart
/// it is stale and only the call id counts.
fn answersResumedCall(cmd: Command, open_call_id: []const u8) bool {
    const q = switch (cmd.op) {
        .answer_question => |value| value,
        else => return false,
    };
    const want = q.call_id orelse return false;
    return std.mem.eql(u8, want, open_call_id);
}

/// The `ask_user_question` call a stopped turn left open
/// (`session_codec.isStoppedQuestion`), with the question's own arguments,
/// also when `toolbox` ran it.
const OpenAskCall = struct {
    result: *types.PersistedToolResult,
    arguments_json: []const u8,
};

/// Allocates in `scratch`, which owns the returned arguments of a call that
/// `toolbox` ran.
fn openAskCall(scratch: Allocator, execution: *types.ExecutionMemory) Allocator.Error!?OpenAskCall {
    if (execution.tool_steps.len == 0) return null;
    const step = &execution.tool_steps[execution.tool_steps.len - 1];
    for (step.tool_results) |*result| {
        for (step.tool_calls) |call| {
            if (!try session_codec.isStoppedQuestion(scratch, call, result.*)) continue;
            const carried = try toolbox.carriedCall(scratch, call.name, call.arguments_json);
            return .{ .result = result, .arguments_json = if (carried) |run| run.arguments_json else call.arguments_json };
        }
    }
    return null;
}

/// The answers of one waiting command, handed to `ask_user_question` as the
/// person's reply, so a resumed call's result is the one a live answer gives.
const WaitingAnswers = struct {
    answers: ?[]const []const u8,

    fn request(raw: ?*anyopaque, alloc: Allocator, entries: []const types.QuestionBatchEntry) anyerror!?[][]u8 {
        const self: *const WaitingAnswers = @ptrCast(@alignCast(raw.?));
        const answers = self.answers orelse return null;
        if (answers.len != entries.len) return error.AnswerCountMismatch;
        const out = try alloc.alloc([]u8, answers.len);
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |text| alloc.free(text);
            alloc.free(out);
        }
        for (answers) |text| {
            out[filled] = try alloc.dupe(u8, text);
            filled += 1;
        }
        return out;
    }
};

/// A waiting answer that a resumed turn took for its open `ask_user_question`
/// call. Owned by the app's allocator until `settleResumedAnswer`.
pub const ResumedAnswer = struct {
    file_name: []u8,
    cmd_id: []u8,
};

fn encodeAckJson(
    alloc: Allocator,
    id: []const u8,
    op_name: []const u8,
    status: AckStatus,
    reason: ?[]const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\"id\":");
    try text_utils.writeJsonCompact(id, w);
    try w.writeAll(",\"op\":");
    try text_utils.writeJsonCompact(op_name, w);
    try w.writeAll(",\"status\":");
    try text_utils.writeJsonCompact(@tagName(status), w);
    try w.writeAll(",\"reason\":");
    if (reason) |r| {
        try text_utils.writeJsonCompact(r, w);
    } else {
        try w.writeAll("null");
    }
    try w.writeAll("}\n");
    return out.toOwnedSlice();
}

fn questionPromptHash(prompt: *const question_prompt.QuestionPrompt, source: worker_runtime.QuestionPromptSource) u64 {
    var hasher = std.hash.Wyhash.init(0x51a7_0001);
    hasher.update(@tagName(source));
    for (prompt.entries.items) |entry| {
        hasher.update(entry.question);
        hasher.update("\x00");
        for (entry.options.items) |opt| {
            if (opt.is_freeform_slot) continue;
            hasher.update(opt.label);
            hasher.update("\x01");
            if (opt.description) |desc| hasher.update(desc);
            hasher.update("\x02");
        }
    }
    return hasher.final();
}

const approval_wait_domain = "fx-control-approval-v1\x00";
const peer_message_wait_domain = "fx-control-peer-message-v1\x00";

/// Names one open approval: the worker that owns it, `owner`, and everything
/// its wait.json shows. A new wait id is issued whenever it changes, so an
/// answer to one prompt never fits another, even one from another worker
/// with the same request id. Keyed by the control key, as `seenDigest` is,
/// so the agent, which picks the label and the arguments, cannot make a
/// second request that hashes the same.
fn approvalWaitHashWithDomain(
    key: *const Key,
    owner: usize,
    request: permission_request.PermissionRequest,
    is_peer_message: bool,
) u64 {
    var out: [mac_bytes]u8 = undefined;
    var hmac = HmacSha256.init(key);
    hmac.update(if (comptime approval_prompt.peer_message_enabled)
        (if (is_peer_message) peer_message_wait_domain else approval_wait_domain)
    else
        approval_wait_domain);
    hmac.update(std.mem.asBytes(&owner));
    hmac.update(std.mem.asBytes(&request.id));
    hashField(&hmac, request.label);
    hashField(&hmac, switch (request.origin) {
        .active_session => null,
        .subagent => |name| name,
    });
    hashField(&hmac, request.command);
    hashField(&hmac, request.explanation);
    hashField(&hmac, request.tool_arguments_preview);
    hashField(&hmac, if (request.mcp_tool) |name| name.server else null);
    hashField(&hmac, if (request.mcp_tool) |name| name.tool else null);
    hmac.final(&out);
    return std.mem.readInt(u64, out[0..8], .little);
}

fn approvalWaitHash(key: *const Key, owner: usize, request: permission_request.PermissionRequest) u64 {
    return approvalWaitHashWithDomain(key, owner, request, approval_prompt.isPeerMessageRequestId(request.id));
}

inline fn isPeerMessagePrompt(prompt: anytype) bool {
    if (comptime !approval_prompt.peer_message_enabled) return false;
    if (comptime @hasDecl(@TypeOf(prompt), "isPeerMessage")) return prompt.isPeerMessage();
    return false;
}

/// Adds `value` with its length, so two fields never run together.
fn hashField(hmac: *HmacSha256, value: ?[]const u8) void {
    const bytes = value orelse {
        hmac.update(&[_]u8{0});
        return;
    };
    hmac.update(&[_]u8{1});
    hmac.update(std.mem.asBytes(&bytes.len));
    hmac.update(bytes);
}

/// Whether wait.json can show what an allow would authorize: an MCP call
/// needs its server, its tool, and its argument preview (RULES.md R4.2).
fn approvalDetailsComplete(request: permission_request.PermissionRequest) bool {
    if (request.mcp_tool == null and request.tool_arguments_preview == null) return true;
    return request.mcp_tool != null and request.tool_arguments_preview != null;
}

/// An `answer_approval` as the checks below need it.
const ApprovalAnswer = struct {
    wait_id: ?[]const u8,
    request_id: ?u64,
    allows: bool,
};

/// The approval prompt wait.json last showed.
const ShownApproval = struct {
    wait_id: ?[]const u8,
    hash: u64,
};

/// The approval prompt open now.
const OpenApproval = struct {
    request_id: u64,
    hash: u64,
    details_complete: bool,
};

/// Why `answer` must not answer `open`, or null when it may. An allow names
/// the shown prompt's wait id and request id, and applies only while the
/// open prompt is still the one that was shown and can show what it allows.
fn approvalMismatch(answer: ApprovalAnswer, shown: ShownApproval, open: OpenApproval) ?[]const u8 {
    if (answer.wait_id) |want| {
        const have = shown.wait_id orelse return "wrong_wait_id";
        if (!std.mem.eql(u8, want, have)) return "wrong_wait_id";
        if (shown.hash != open.hash) return "approval_changed";
    }
    if (answer.request_id) |want| {
        if (want != open.request_id) return "wrong_request_id";
    }
    if (answer.allows and !open.details_complete) return "approval_details_missing";
    return null;
}

fn encodeQuestionWaitJson(
    alloc: Allocator,
    session_id: []const u8,
    wait_id: []const u8,
    source: worker_runtime.QuestionPromptSource,
    prompt: *const question_prompt.QuestionPrompt,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    const kind: []const u8 = switch (source) {
        .agent_question => "question",
        .route_recovery => "route_recovery",
        .mcp_elicitation => "mcp_elicitation",
        .compaction => "compaction",
    };
    try w.writeAll("{\"schema\":1,\"session_id\":");
    try text_utils.writeJsonCompact(session_id, w);
    try w.writeAll(",\"wait_id\":");
    try text_utils.writeJsonCompact(wait_id, w);
    try w.writeAll(",\"kind\":");
    try text_utils.writeJsonCompact(kind, w);
    try w.writeAll(",\"source\":");
    try text_utils.writeJsonCompact(@tagName(source), w);
    try w.writeAll(",\"questions\":[");
    for (prompt.entries.items, 0..) |entry, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"question\":");
        try text_utils.writeJsonCompact(entry.question, w);
        try w.writeAll(",\"options\":[");
        var opt_written: usize = 0;
        for (entry.options.items) |opt| {
            if (opt.is_freeform_slot) continue;
            if (opt_written > 0) try w.writeByte(',');
            opt_written += 1;
            try w.writeAll("{\"label\":");
            try text_utils.writeJsonCompact(opt.label, w);
            try w.writeAll(",\"description\":");
            if (opt.description) |desc| {
                try text_utils.writeJsonCompact(desc, w);
            } else {
                try w.writeAll("null");
            }
            try w.writeByte('}');
        }
        try w.writeAll("]}");
    }
    try w.writeAll("]}\n");
    return out.toOwnedSlice();
}

fn encodeApprovalWaitJson(
    alloc: Allocator,
    session_id: []const u8,
    wait_id: []const u8,
    request: permission_request.PermissionRequest,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    const label = request.label;
    const tool_name: []const u8 = if (request.command != null) "shell" else blk: {
        const space = std.mem.findScalar(u8, label, ' ') orelse label.len;
        const dot = std.mem.findScalar(u8, label[0..space], '.') orelse space;
        break :blk label[0..dot];
    };
    const summary: []const u8 = request.command orelse request.explanation orelse label;
    try w.writeAll("{\"schema\":1,\"session_id\":");
    try text_utils.writeJsonCompact(session_id, w);
    try w.writeAll(",\"wait_id\":");
    try text_utils.writeJsonCompact(wait_id, w);
    try w.writeAll(",\"kind\":\"approval\",\"source\":\"approval\",\"request_id\":");
    try w.print("{d}", .{request.id});
    try w.writeAll(",\"approval\":{\"tool_name\":");
    try text_utils.writeJsonCompact(tool_name, w);
    try w.writeAll(",\"summary\":");
    try text_utils.writeJsonCompact(summary, w);
    try w.writeAll(",\"label\":");
    try text_utils.writeJsonCompact(label, w);
    try w.writeAll(",\"explanation\":");
    try text_utils.writeJsonCompact(request.explanation, w);
    try w.writeAll(",\"subagent\":");
    try text_utils.writeJsonCompact(switch (request.origin) {
        .active_session => null,
        .subagent => |name| name,
    }, w);
    try w.writeAll(",\"mcp\":");
    if (request.mcp_tool) |name| {
        try w.writeAll("{\"server\":");
        try text_utils.writeJsonCompact(name.server, w);
        try w.writeAll(",\"tool\":");
        try text_utils.writeJsonCompact(name.tool, w);
        try w.writeByte('}');
    } else {
        try w.writeAll("null");
    }
    try w.writeAll(",\"arguments_preview\":");
    try text_utils.writeJsonCompact(request.tool_arguments_preview, w);
    try w.writeAll(if (approvalDetailsComplete(request))
        ",\"choices\":[\"allow_once\",\"allow_session\",\"deny\"]}}\n"
    else
        ",\"choices\":[\"deny\"]}}\n");
    return out.toOwnedSlice();
}

const OwnerAndMode = struct { uid: u32, mode: u32 };
const file_type_mask: u32 = 0o170000;
const socket_file_type: u32 = 0o140000;

fn ownerAndMode(fd: std.posix.fd_t) error{ControlDirUnsafe}!OwnerAndMode {
    if (comptime builtin.target.os.tag == .linux) {
        const linux = std.os.linux;
        var buf = std.mem.zeroes(linux.Statx);
        if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, linux.STATX.BASIC_STATS, &buf)) != .SUCCESS) return error.ControlDirUnsafe;
        return .{ .uid = buf.uid, .mode = buf.mode };
    } else {
        var buf = std.mem.zeroes(std.c.Stat);
        if (std.c.fstat(fd, &buf) != 0) return error.ControlDirUnsafe;
        return .{ .uid = @intCast(buf.uid), .mode = @intCast(buf.mode) };
    }
}

fn effectiveUid() u32 {
    if (comptime builtin.target.os.tag == .linux) return std.os.linux.geteuid();
    return @intCast(std.c.geteuid());
}

/// Opens `name` in `parent` as a private folder, made 0700 when it is missing.
/// Never through a symlink; refused when another user owns it or its group or
/// others have any access, so no other account can plant or read a file there.
fn openPrivateDir(parent: std.Io.Dir, name: []const u8) !std.Io.Dir {
    const io = io_mod.getIo();
    parent.createDir(io, name, std.Io.File.Permissions.fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    var dir = parent.openDir(io, name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.SymLinkLoop, error.NotDir => return error.ControlDirUnsafe,
        else => return err,
    };
    errdefer dir.close(io);
    const stat = try ownerAndMode(dir.handle);
    if (stat.uid != effectiveUid()) return error.ControlDirNotOwned;
    if (stat.mode & 0o077 != 0) return error.ControlDirNotPrivate;
    return dir;
}

/// Opens `<root_dir>/<session_id>/{inbox,acks,rejected}`, each checked by
/// `openPrivateDir`. `root_dir` is absolute.
fn openSessionDirs(root_dir: []const u8, session_id: []const u8) !SessionDirs {
    if (!isSafeId(session_id)) return error.InvalidSessionId;
    const io = io_mod.getIo();
    const parent_path = std.Io.Dir.path.dirname(root_dir) orelse return error.ControlDirUnsafe;
    try std.Io.Dir.cwd().createDirPath(io, parent_path);
    var parent = try std.Io.Dir.cwd().openDir(io, parent_path, .{});
    defer parent.close(io);
    var root = try openPrivateDir(parent, std.Io.Dir.path.basename(root_dir));
    defer root.close(io);
    var session = try openPrivateDir(root, session_id);
    errdefer session.close(io);
    var inbox = try openPrivateDir(session, "inbox");
    errdefer inbox.close(io);
    var acks = try openPrivateDir(session, "acks");
    errdefer acks.close(io);
    const rejected = try openPrivateDir(session, "rejected");
    return .{ .session = session, .inbox = inbox, .acks = acks, .rejected = rejected };
}

fn dupeResumedAnswer(alloc: Allocator, file_name: []const u8, cmd_id: []const u8) !ResumedAnswer {
    const owned_name = try alloc.dupe(u8, file_name);
    errdefer alloc.free(owned_name);
    return .{ .file_name = owned_name, .cmd_id = try alloc.dupe(u8, cmd_id) };
}

fn stringLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

pub fn Runtime(comptime App: type) type {
    return struct {
        const SessionRt = app_session_runtime.Runtime(App);
        const QuestionRt = input_question_runtime.QuestionRuntime(App);
        const ApprovalRt = input_approval_runtime.ApprovalRuntime(App);
        const SubmitRt = input_submit_runtime.SubmitRuntime(App);
        const AgentsRt = app_agents_runtime.Runtime(App);
        const AppAgent = @FieldType(App, "main_agent");

        pub fn tick(app: *App) void {
            if (!app.control.enabled()) return;
            // Wait until any resumed stopped turn has consumed its waiting
            // inbox answer (`continueStoppedTurn` -> `takeResumedAskAnswer`)
            // before polling `inbox/` as live commands (R1.8).
            if (comptime @hasField(@TypeOf(app.main_agent), "session_persistence")) {
                if (app.main_agent.session_persistence.pending_request_resume != null) return;
            }
            // The first instance's close ended main's session for good, and
            // with it the control session: its wait.json goes, and commands
            // stay in inbox/ (RULES.md R3.8, R3.9).
            if (!AgentsRt.firstOpen(app)) {
                app.control.leaveSession(app.alloc);
                return;
            }
            const agent = &app.main_agent;
            const session_id = SessionRt.activeSessionId(agent) orelse return;
            if (!ensureSessionReady(app, session_id)) return;

            syncWaitFile(app, session_id);

            const now = io_mod.milliTimestamp();
            if (now < app.control.next_poll_ms) return;
            app.control.next_poll_ms = now + poll_interval_ms;

            pollInbox(app);
        }

        pub fn deinit(app: *App) void {
            app.control.deinit(app.alloc);
        }

        /// Continues the main worker's permission request ids where the
        /// process an upgrade relaunch came from left them.
        pub fn adoptHandoffState(app: *App) void {
            const next = app.control.inherited_next_request_id orelse return;
            app.main_agent.worker.continuePermissionRequestIdsFrom(next);
        }

        /// Writes the key and the control state into a fresh socket for the fx
        /// an upgrade relaunch starts, before this process shuts the channel
        /// down. The same key keeps the controller's commands valid; the seen
        /// ids keep a replay refused; the wait and request counts keep an old
        /// answer from matching a new prompt. The key never reaches a file,
        /// an argument, the environment, or a trace.
        pub fn prepareHandoff(app: *App) HandoffResult {
            const root_dir = app.control.root_dir orelse return .off;
            const bytes = encodeHandoff(
                app.alloc,
                &app.control.key,
                app.control.wait_seq,
                app.main_agent.worker.nextPermissionRequestId(),
                &app.control.seen,
            ) catch |err| return .{ .failed = err };
            defer {
                std.crypto.secureZero(u8, bytes);
                app.alloc.free(bytes);
            }
            const read_fd = handoffSocket(bytes) catch |err| return .{ .failed = err };
            const root_copy = app.alloc.dupe(u8, root_dir) catch |err| {
                _ = std.c.close(read_fd);
                return .{ .failed = err };
            };
            debug_trace.logf("control", "handoff_ready seen={d} wait_seq={d}", .{ app.control.seen.count(), app.control.wait_seq });
            return .{ .ready = .{ .read_fd = read_fd, .root_dir = root_copy } };
        }

        fn ensureSessionReady(app: *App, session_id: []const u8) bool {
            if (app.control.session_id) |current| {
                if (std.mem.eql(u8, current, session_id) and app.control.dirs != null) return true;
                app.control.leaveSession(app.alloc);
            }
            const root_dir = app.control.root_dir orelse return false;
            const now = io_mod.milliTimestamp();
            if (!AgentsRt.mainReachable(app) and now < app.control.next_poll_ms) return false;
            const dirs = openSessionDirs(root_dir, session_id) catch |err| {
                // The notice is main's, so the control dir stays on, and a
                // later tick tries again at the poll's pace, until main's
                // screen can take it (RULES.md R2.1).
                if (!AgentsRt.mainReachable(app)) {
                    debug_trace.logf("control", "init_failed err={s} notice_deferred reason={s}", .{ @errorName(err), mainUnreachableReason(app) });
                    app.control.next_poll_ms = now + poll_interval_ms;
                    return false;
                }
                debug_trace.logf("control", "init_failed err={s} control=off", .{@errorName(err)});
                noteSetupFailed(app, root_dir, err);
                // Off for the rest of the process, so no tick tries again.
                app.alloc.free(root_dir);
                app.control.root_dir = null;
                return false;
            };
            const sid_copy = app.alloc.dupe(u8, session_id) catch {
                var unused = dirs;
                unused.close();
                return false;
            };
            app.control.session_id = sid_copy;
            app.control.dirs = dirs;
            app.control.next_poll_ms = 0;
            return true;
        }

        /// Says once, on main's own transcript, that the control dir cannot be
        /// used (RULES.md R1.8, R2.3). Call it only while `mainReachable`.
        fn noteSetupFailed(app: *App, root_dir: []const u8, err: anyerror) void {
            if (comptime !@hasDecl(App, "writeDomainNotice")) return;
            var buffer: [512]u8 = undefined;
            const body = std.mem.print(&buffer, "fx could not use the control dir {f} ({s}), so control through files is off for this session.", .{ text_utils.terminalSafe(root_dir), @errorName(err) }) catch "fx could not use the control dir, so control through files is off for this session.";
            AgentsRt.writeNoticeForAgent(app, &app.main_agent, .{ .topic = "control", .tone = .@"error", .body = body }, true) catch |write_err|
                debug_trace.logf("control", "init_failed_notice_failed err={s}", .{@errorName(write_err)});
        }

        /// Why `mainReachable` is false, for the trace.
        fn mainUnreachableReason(app: *App) []const u8 {
            return if (AgentsRt.firstOpen(app)) "scrollback_handoff_pending" else "first_instance_closed";
        }

        fn syncWaitFile(app: *App, session_id: []const u8) void {
            const agent = &app.main_agent;

            if (agent.question_prompt.isActive()) {
                const source = agent.worker.pendingQuestionBatchSource();
                const hash = questionPromptHash(&agent.question_prompt, source);
                if (app.control.wait_file_present and app.control.active_wait_hash == hash) return;
                const wait_id = nextWaitId(app) orelse return;
                const payload = encodeQuestionWaitJson(app.alloc, session_id, wait_id, source, &agent.question_prompt) catch return;
                defer app.alloc.free(payload);
                writeWait(app, payload, hash);
                return;
            }

            if (agent.approval_prompt.isActive() and !isPeerMessagePrompt(agent.approval_prompt)) {
                const req = agent.approval_prompt.request orelse return;
                const view = req.view();
                if (!approval_prompt.isPeerMessageRequestId(view.id)) {
                    const hash = approvalWaitHash(&app.control.key, approvalOwner(app, agent), view);
                    if (app.control.wait_file_present and app.control.active_wait_hash == hash) return;
                    const wait_id = nextWaitId(app) orelse return;
                    const payload = encodeApprovalWaitJson(app.alloc, session_id, wait_id, view) catch return;
                    defer app.alloc.free(payload);
                    writeWait(app, payload, hash);
                    return;
                }
            }

            if (app.control.wait_file_present) {
                app.control.clearWaitFile();
                if (app.control.active_wait_id) |old| app.alloc.free(old);
                app.control.active_wait_id = null;
                app.control.active_wait_hash = 0;
            }
        }

        /// The worker an answer to `agent`'s approval prompt goes to: a
        /// subagent's while its request is lent to that prompt.
        fn approvalOwner(app: *App, agent: *AppAgent) usize {
            if (comptime @hasDecl(App, "approvalWorker")) return @intFromPtr(app.approvalWorker(agent));
            return @intFromPtr(&agent.worker);
        }

        fn nextWaitId(app: *App) ?[]const u8 {
            app.control.wait_seq += 1;
            const id = app.alloc.print("w_{d}", .{app.control.wait_seq}) catch return null;
            if (app.control.active_wait_id) |old| app.alloc.free(old);
            app.control.active_wait_id = id;
            return id;
        }

        /// Writes `payload` sealed for `domain` as `name` in `dir`: a 0600 file
        /// replaced atomically.
        fn writeSealed(app: *App, dir: std.Io.Dir, name: []const u8, domain: Domain, payload: []const u8) !void {
            const session_id = app.control.session_id orelse return error.NoControlSession;
            const sealed = try sealEnvelope(app.alloc, &app.control.key, domain, session_id, payload);
            defer app.alloc.free(sealed);
            var verified: io_mod.VerifiedDir = .{ .dir = dir };
            try io_mod.durableReplaceVerified(app.alloc, &verified, name, sealed);
        }

        fn writeWait(app: *App, payload: []const u8, hash: u64) void {
            const dirs = app.control.dirs orelse return;
            writeSealed(app, dirs.session, "wait.json", .wait, payload) catch |err| {
                debug_trace.logf("control", "wait_write_failed err={s}", .{@errorName(err)});
                return;
            };
            app.control.active_wait_hash = hash;
            app.control.wait_file_present = true;
        }

        fn pollInbox(app: *App) void {
            const dirs = app.control.dirs orelse return;
            var arena_state = std.heap.ArenaAllocator.init(app.alloc);
            defer arena_state.deinit();
            const names = inboxNames(arena_state.allocator(), dirs.inbox);
            for (names) |name| {
                // Every command runs on main's screen (`applyCommand`), so
                // the rest wait in inbox/ for a later poll while it cannot.
                if (!AgentsRt.mainReachable(app)) {
                    debug_trace.logf("control", "inbox_poll_deferred reason={s}", .{mainUnreachableReason(app)});
                    break;
                }
                processInboxFile(app, dirs, name);
                if (app.should_exit) break;
            }
        }

        /// The inbox's command files, in name order. Allocated in `arena`.
        fn inboxNames(arena: Allocator, inbox_dir: std.Io.Dir) []const []const u8 {
            const io = io_mod.getIo();
            var names: std.ArrayList([]const u8) = .empty;
            var it = inbox_dir.iterate();
            while (it.next(io) catch null) |entry| {
                if (std.mem.startsWith(u8, entry.name, ".")) continue;
                if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
                const copy = arena.dupe(u8, entry.name) catch break;
                names.append(arena, copy) catch break;
            }
            sort_utils.sort([]const u8, names.items, {}, stringLessThan);
            return names.items;
        }

        const InboxRead = union(enum) {
            bytes: []const u8,
            too_large,
            not_a_file,
        };

        /// Reads one command file, never through a symlink. Null when it
        /// cannot be read.
        fn readInboxFile(arena: Allocator, inbox_dir: std.Io.Dir, name: []const u8) ?InboxRead {
            const io = io_mod.getIo();
            const stat = inbox_dir.statFile(io, name, .{ .follow_symlinks = false }) catch return null;
            if (stat.kind != .file) return .not_a_file;
            if (stat.size > max_command_bytes) return .too_large;
            var file = inbox_dir.openFile(io, name, .{ .follow_symlinks = false }) catch return null;
            defer file.close(io);
            const bytes = io_mod.readFileToEnd(arena, &file, max_command_bytes + 1) catch return null;
            if (bytes.len > max_command_bytes) return .too_large;
            return .{ .bytes = bytes };
        }

        /// A signed command from inbox/, or why it is refused.
        const Taken = union(enum) {
            command: Command,
            refused: []const u8,
        };

        /// Verifies one inbox file: a regular file within the size cap, sealed
        /// under this launch's key for this session, a valid command, and named
        /// by its id. Null when the file cannot be read now.
        fn verifyInboxFile(app: *App, arena: Allocator, inbox_dir: std.Io.Dir, name: []const u8) ?Taken {
            const session_id = app.control.session_id orelse return null;
            const bytes = switch (readInboxFile(arena, inbox_dir, name) orelse return null) {
                .bytes => |value| value,
                .too_large => return .{ .refused = "command_too_large" },
                .not_a_file => return .{ .refused = "not_a_file" },
            };
            const payload = openEnvelope(arena, &app.control.key, .command, session_id, bytes) catch |err| switch (err) {
                error.OutOfMemory => return null,
                error.InvalidEnvelope, error.BadSignature => return .{ .refused = "bad_signature" },
            };
            const cmd = decodeCommand(arena, payload) catch return .{ .refused = "invalid_command" };
            // The caller watches for the ack under the file's name.
            if (!std.mem.eql(u8, cmd.id, name[0 .. name.len - ".json".len])) return .{ .refused = "id_not_file_name" };
            return .{ .command = cmd };
        }

        fn processInboxFile(app: *App, dirs: SessionDirs, name: []const u8) void {
            var arena_state = std.heap.ArenaAllocator.init(app.alloc);
            defer arena_state.deinit();
            const file_id = name[0 .. name.len - ".json".len];
            const cmd = switch (verifyInboxFile(app, arena_state.allocator(), dirs.inbox, name) orelse return) {
                .command => |value| value,
                .refused => |reason| {
                    writeAck(app, dirs, file_id, "unknown", .rejected, reason);
                    keepRejected(dirs, name, reason);
                    return;
                },
            };
            const seen = app.control.noteSeen(app.alloc, cmd.id);
            switch (seen) {
                .fresh => {},
                // The first command's ack stands.
                .replayed => {
                    keepRejected(dirs, name, "replayed");
                    return;
                },
                .full => if (cmd.op != .quit) {
                    writeAck(app, dirs, cmd.id, cmd.op_name, .rejected, "too_many_commands");
                    keepRejected(dirs, name, "too_many_commands");
                    return;
                },
            }

            const outcome = applyCommand(app, cmd);
            if (seen == .full and !pastCapAdmits(cmd.op, outcome.exit_now)) {
                writeAck(app, dirs, cmd.id, cmd.op_name, .rejected, "too_many_commands");
                keepRejected(dirs, name, "too_many_commands");
                return;
            }
            writeAck(app, dirs, cmd.id, cmd.op_name, outcome.status, outcome.reason);
            if (outcome.status == .applied) {
                // Safe to ignore: the command is applied and acked, and the
                // caller may have removed its file already.
                dirs.inbox.deleteFile(io_mod.getIo(), name) catch {};
            } else {
                keepRejected(dirs, name, outcome.reason orelse @tagName(outcome.status));
            }
            if (outcome.exit_now) {
                app.control.clearWaitFile();
                // A turn that waits or runs stays open for the next launch, as
                // a closed window leaves it; a graceful exit would cancel it,
                // and its waiting answer could never reach it. Returns only
                // when no turn runs (`app_lifecycle.closeOnHangup`).
                if (comptime @hasDecl(App, "closeOnHangup")) app.closeOnHangup();
                app.should_exit = true;
            } else if (app.control.session_id) |sid| {
                syncWaitFile(app, sid);
            }
        }

        /// Moves a command fx did not apply from inbox/ to rejected/, after its
        /// ack, so it is never dropped unseen (RULES.md R3.8). A command that
        /// cannot move is deleted, so it is not read again on every poll.
        fn keepRejected(dirs: SessionDirs, name: []const u8, reason: []const u8) void {
            const io = io_mod.getIo();
            if (dirs.inbox.rename(name, dirs.rejected, name, io)) |_| {
                debug_trace.logf("control", "command_not_applied file={s} reason={s} kept=rejected", .{ name, reason });
                return;
            } else |_| {}
            debug_trace.logf("control", "command_not_applied file={s} reason={s} dropped=command why=move_failed", .{ name, reason });
            // Safe to ignore: the caller may have removed the file already.
            dirs.inbox.deleteFile(io, name) catch {};
        }

        /// Answers the `ask_user_question` call a stopped turn left open with
        /// an `answer_question` waiting in inbox/ for that call, in `execution`,
        /// the turn about to go on. The result is the one a live answer gives.
        /// The caller settles the answer once the turn is queued. Null when the
        /// control dir is off, no call is open, or no signed answer waits for it.
        pub fn takeResumedAnswer(app: *App, agent: *AppAgent, execution: *types.ExecutionMemory) ?ResumedAnswer {
            if (!app.control.enabled() or agent != &app.main_agent) return null;
            var arena_state = std.heap.ArenaAllocator.init(app.alloc);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const open = (openAskCall(arena, execution) catch return null) orelse return null;
            const session_id = SessionRt.activeSessionId(agent) orelse return null;
            if (!ensureSessionReady(app, session_id)) return null;
            const dirs = app.control.dirs orelse return null;

            for (inboxNames(arena, dirs.inbox)) |name| {
                // A refused file is the poll's to ack and keep.
                const cmd = switch (verifyInboxFile(app, arena, dirs.inbox, name) orelse continue) {
                    .command => |value| value,
                    .refused => continue,
                };
                if (!answersResumedCall(cmd, open.result.tool_call_id)) continue;
                const q = cmd.op.answer_question;
                switch (app.control.noteSeen(app.alloc, cmd.id)) {
                    .fresh => {},
                    .replayed, .full => continue,
                }

                var waiting: WaitingAnswers = .{ .answers = if (q.cancel) null else q.answers };
                const output = ask_user_question.executeWithRequester(app.alloc, arena, open.arguments_json, .{
                    .ctx = &waiting,
                    .response_alloc = app.alloc,
                    .request = WaitingAnswers.request,
                }) catch |err| {
                    const reason = if (err == error.AnswerCountMismatch) "answer_count_mismatch" else "submit_failed";
                    refuseResumedAnswer(app, dirs, cmd, name, reason);
                    return null;
                };
                defer app.alloc.free(output);
                // From here the command is seen, so a later poll would take
                // it for a replay: every failure acks it now (RULES.md R3.8).
                const answered = answeredResult(app, agent, arena, open, output) catch |err| {
                    debug_trace.logf("control", "resumed_answer_unsaved id={s} err={s}", .{ cmd.id, @errorName(err) });
                    refuseResumedAnswer(app, dirs, cmd, name, "resume_failed");
                    return null;
                };
                const taken = dupeResumedAnswer(app.alloc, name, cmd.id) catch {
                    types.freePersistedToolResult(app.alloc, answered);
                    refuseResumedAnswer(app, dirs, cmd, name, "resume_failed");
                    return null;
                };
                types.freePersistedToolResult(app.alloc, open.result.*);
                open.result.* = answered;
                debug_trace.logf("control", "resumed_answer_taken id={s} answers={d}", .{ cmd.id, q.answers.len });
                return taken;
            }
            return null;
        }

        /// Acks a waiting answer `takeResumedAnswer` could not apply as
        /// rejected and keeps its file in rejected/, so the controller learns
        /// of it and the open question is asked again.
        fn refuseResumedAnswer(app: *App, dirs: SessionDirs, cmd: Command, name: []const u8, reason: []const u8) void {
            writeAck(app, dirs, cmd.id, cmd.op_name, .rejected, reason);
            keepRejected(dirs, name, reason);
        }

        /// The result `output`, the answer that waited for `open`, gives, as
        /// a live answer's result is made: within the turn's
        /// `max_tool_result_bytes`, its whole body in the session behind a
        /// preview's handle when it is larger (RULES.md R3.7). Owned by
        /// `app.alloc`.
        fn answeredResult(app: *App, agent: *AppAgent, arena: Allocator, open: OpenAskCall, output: []const u8) !types.PersistedToolResult {
            const settings = try agent.worker.turnSettingsCopy(arena);
            const call: types.ToolCall = .{
                .id = open.result.tool_call_id,
                .name = types.user_question_tool_name,
                .arguments_json = open.arguments_json,
            };
            const prepared = try runtime_execution_memory.prepareHostAnswer(arena, SessionRt.childCapability(agent), settings.max_tool_result_bytes, call, output);
            return execution_memory.makePersistedToolResult(app.alloc, open.result.tool_call_id, open.result.tool_name, .success, prepared.model_output, prepared.memory);
        }

        /// Acks the answer `takeResumedAnswer` took and removes its file once
        /// its turn is queued, or keeps it in rejected/ when the turn could
        /// not go on. Frees `taken`.
        pub fn settleResumedAnswer(app: *App, taken: ResumedAnswer, applied: bool) void {
            defer {
                app.alloc.free(taken.file_name);
                app.alloc.free(taken.cmd_id);
            }
            const dirs = app.control.dirs orelse return;
            if (applied) {
                writeAck(app, dirs, taken.cmd_id, "answer_question", .applied, null);
                // Safe to ignore: the answer is applied and acked, and the
                // caller may have removed its file already.
                dirs.inbox.deleteFile(io_mod.getIo(), taken.file_name) catch {};
                return;
            }
            writeAck(app, dirs, taken.cmd_id, "answer_question", .rejected, "resume_failed");
            keepRejected(dirs, taken.file_name, "resume_failed");
        }

        const Outcome = struct {
            status: AckStatus,
            reason: ?[]const u8 = null,
            exit_now: bool = false,
        };

        /// Applies `cmd` to main with main's own transcript and pacer on the
        /// screen, even while a subagent's screen is shown, so the lines it
        /// writes, such as a question's answer or its cancel's "Cancelling…",
        /// are main's, and settle there (`tui-control-dir.test.ts` "while a
        /// subagent's screen is shown, main's answer and cancel from the
        /// inbox go to main's transcript, and main's cancel line settles
        /// there").
        fn applyCommand(app: *App, cmd: Command) Outcome {
            const Apply = struct {
                cmd: Command,
                outcome: *Outcome,

                fn run(self: @This(), visited: *App, agent: *agents.Agent) anyerror!void {
                    self.outcome.* = applyOnMain(visited, agent, self.cmd);
                }
            };
            var outcome: Outcome = undefined;
            // Apply.run returns no error, and only its error can end a visit.
            AgentsRt.onMainScreen(app, Apply{ .cmd = cmd, .outcome = &outcome }, Apply.run) catch unreachable;
            return outcome;
        }

        fn applyOnMain(app: *App, agent: *AppAgent, cmd: Command) Outcome {
            switch (cmd.op) {
                .answer_question => |q| {
                    if (askMismatch(q.wait_id, q.call_id, .{ .wait_id = app.control.active_wait_id })) |why| {
                        return .{ .status = .rejected, .reason = @tagName(why) };
                    }
                    if (!agent.question_prompt.isActive()) {
                        return .{ .status = .rejected, .reason = "no_active_question" };
                    }
                    if (q.cancel) {
                        QuestionRt.cancelQuestionPrompt(app, agent) catch {
                            return .{ .status = .rejected, .reason = "cancel_failed" };
                        };
                        return .{ .status = .applied };
                    }
                    if (q.answers.len != agent.question_prompt.entries.items.len) {
                        return .{ .status = .rejected, .reason = "answer_count_mismatch" };
                    }
                    const applied = QuestionRt.submitExternalAnswers(app, agent, q.answers) catch {
                        return .{ .status = .rejected, .reason = "submit_failed" };
                    };
                    return if (applied) .{ .status = .applied } else .{ .status = .rejected, .reason = "no_active_question" };
                },
                .answer_approval => |a| {
                    if (!agent.approval_prompt.isActive()) {
                        return .{ .status = .rejected, .reason = "no_active_approval" };
                    }
                    const req = agent.approval_prompt.request orelse return .{ .status = .rejected, .reason = "no_active_approval" };
                    const view = req.view();
                    if (comptime approval_prompt.peer_message_enabled) {
                        if (isPeerMessagePrompt(agent.approval_prompt) or approval_prompt.isPeerMessageRequestId(view.id)) {
                            return .{ .status = .rejected, .reason = "peer_message_not_controllable" };
                        }
                    }
                    const answer: ApprovalAnswer = .{ .wait_id = a.wait_id, .request_id = a.request_id, .allows = a.decision != .deny };
                    const shown: ShownApproval = .{ .wait_id = app.control.active_wait_id, .hash = app.control.active_wait_hash };
                    const open: OpenApproval = .{
                        .request_id = view.id,
                        .hash = approvalWaitHash(&app.control.key, approvalOwner(app, agent), view),
                        .details_complete = approvalDetailsComplete(view),
                    };
                    if (approvalMismatch(answer, shown, open)) |why| {
                        return .{ .status = .rejected, .reason = why };
                    }
                    const outcome = ApprovalRt.submitExternalDecision(app, agent, a.decision) catch {
                        return .{ .status = .rejected, .reason = "submit_failed" };
                    };
                    return switch (outcome) {
                        .applied => .{ .status = .applied },
                        // A file allow also needs the TUI to have shown it; it
                        // waits, and the controller sends it again.
                        .not_shown => .{ .status = .busy, .reason = "approval_not_shown" },
                        .no_active_approval => .{ .status = .rejected, .reason = "no_active_approval" },
                    };
                },
                .answer_recovery => |r| {
                    if (!agent.question_prompt.isActive() or
                        agent.worker.pendingQuestionBatchSource() != .route_recovery)
                    {
                        return .{ .status = .rejected, .reason = "no_active_recovery" };
                    }
                    if (askMismatch(r.wait_id, null, .{ .wait_id = app.control.active_wait_id })) |why| {
                        return .{ .status = .rejected, .reason = @tagName(why) };
                    }
                    const single = [_][]const u8{r.choice};
                    const applied = QuestionRt.submitExternalAnswers(app, agent, &single) catch {
                        return .{ .status = .rejected, .reason = "submit_failed" };
                    };
                    return if (applied) .{ .status = .applied } else .{ .status = .rejected, .reason = "no_active_recovery" };
                },
                .send_prompt => |p| {
                    // The keyboard cannot send a prompt while a question,
                    // approval, or recovery picker holds it, and a prompt sent
                    // past one would leave it open with no turn to read it.
                    if (agent.question_prompt.isActive() or agent.approval_prompt.isActive()) {
                        return .{ .status = .busy, .reason = "prompt_open" };
                    }
                    if (p.if_idle and agent.worker.isProcessing()) {
                        return .{ .status = .busy, .reason = "agent_busy" };
                    }
                    const result = SubmitRt.submitExternalPrompt(app, agent, p.text) catch {
                        return .{ .status = .rejected, .reason = "submit_failed" };
                    };
                    return switch (result) {
                        .applied => .{ .status = .applied },
                        .busy => .{ .status = .busy, .reason = "held_list_full" },
                        .rejected => .{ .status = .rejected, .reason = "prompt_rejected" },
                    };
                },
                .quit => |q| {
                    const resting_or_waiting = !agent.worker.isProcessing() or
                        agent.question_prompt.isActive() or
                        (agent.approval_prompt.isActive() and !isPeerMessagePrompt(agent.approval_prompt));
                    if (q.mode == .when_rest_or_waiting and !resting_or_waiting) {
                        return .{ .status = .busy, .reason = "turn_running" };
                    }
                    return .{ .status = .applied, .exit_now = true };
                },
            }
        }

        fn writeAck(
            app: *App,
            dirs: SessionDirs,
            id: []const u8,
            op_name: []const u8,
            status: AckStatus,
            reason: ?[]const u8,
        ) void {
            if (!isSafeId(id)) return;
            const file_name = app.alloc.print("{s}.json", .{id}) catch return;
            defer app.alloc.free(file_name);
            const payload = encodeAckJson(app.alloc, id, op_name, status, reason) catch return;
            defer app.alloc.free(payload);
            writeSealed(app, dirs.acks, file_name, .ack, payload) catch |err| {
                debug_trace.logf("control", "ack_write_failed id={s} err={s}", .{ id, @errorName(err) });
            };
        }
    };
}

test "decodeCommand parses every supported op and rejects unsafe ids and malformed input" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const q = try decodeCommand(
        arena,
        "{\"id\":\"cmd-1\",\"op\":\"answer_question\",\"wait_id\":\"w_1\",\"answers\":[\"Release\",\"Custom text\"]}",
    );
    try std.testing.expectEqualStrings("cmd-1", q.id);
    try std.testing.expectEqual(@as(usize, 2), q.op.answer_question.answers.len);
    try std.testing.expectEqualStrings("w_1", q.op.answer_question.wait_id.?);

    const cancel_q = try decodeCommand(
        arena,
        "{\"id\":\"cmd-2\",\"op\":\"answer_question\",\"cancel\":true}",
    );
    try std.testing.expect(cancel_q.op.answer_question.cancel);

    const a = try decodeCommand(
        arena,
        "{\"id\":\"cmd-3\",\"op\":\"answer_approval\",\"request_id\":7,\"decision\":\"deny\"}",
    );
    try std.testing.expectEqual(@as(?u64, 7), a.op.answer_approval.request_id);
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, a.op.answer_approval.decision);

    const p = try decodeCommand(
        arena,
        "{\"id\":\"cmd-4\",\"op\":\"send_prompt\",\"text\":\"run tests\",\"if_idle\":true}",
    );
    try std.testing.expectEqualStrings("run tests", p.op.send_prompt.text);
    try std.testing.expect(p.op.send_prompt.if_idle);

    const quit = try decodeCommand(arena, "{\"id\":\"cmd-5\",\"op\":\"quit\"}");
    const by_call = try decodeCommand(
        arena,
        "{\"id\":\"cmd-6\",\"op\":\"answer_question\",\"call_id\":\"call_1\",\"answers\":[\"Yes\"]}",
    );
    try std.testing.expectEqualStrings("call_1", by_call.op.answer_question.call_id.?);
    try std.testing.expectError(error.InvalidCommand, decodeCommand(arena, "{\"id\":\"ok\",\"op\":\"answer_question\",\"call_id\":\"\",\"answers\":[\"Yes\"]}"));
    try std.testing.expectEqual(QuitMode.when_rest_or_waiting, quit.op.quit.mode);

    try std.testing.expectError(error.InvalidCommand, decodeCommand(arena, "{\"id\":\"../escape\",\"op\":\"quit\"}"));
    try std.testing.expectError(error.InvalidCommand, decodeCommand(arena, "{\"id\":\"ok\",\"op\":\"unknown\"}"));
    try std.testing.expectError(error.InvalidCommand, decodeCommand(arena, "{\"id\":\"ok\",\"op\":\"answer_question\",\"answers\":[]}"));
    try std.testing.expectError(error.InvalidCommand, decodeCommand(arena, "{\"id\":\"ok\",\"op\":\"send_prompt\",\"text\":\"   \"}"));
    try std.testing.expectError(error.InvalidCommand, decodeCommand(arena, "not json"));
    // An allow must name the request it allows; a deny need not.
    try std.testing.expectError(error.InvalidCommand, decodeCommand(arena, "{\"id\":\"ok\",\"op\":\"answer_approval\",\"decision\":\"allow_once\"}"));
    try std.testing.expectError(error.InvalidCommand, decodeCommand(arena, "{\"id\":\"ok\",\"op\":\"answer_approval\",\"decision\":\"allow_session\"}"));
    // An allow names both the prompt's wait id and the request's id.
    try std.testing.expectError(error.InvalidCommand, decodeCommand(arena, "{\"id\":\"ok\",\"op\":\"answer_approval\",\"request_id\":7,\"decision\":\"allow_once\"}"));
    try std.testing.expectError(error.InvalidCommand, decodeCommand(arena, "{\"id\":\"ok\",\"op\":\"answer_approval\",\"wait_id\":\"w_2\",\"decision\":\"allow_once\"}"));
    try std.testing.expectError(error.InvalidCommand, decodeCommand(arena, "{\"id\":\"ok\",\"op\":\"answer_approval\",\"wait_id\":\"\",\"request_id\":7,\"decision\":\"allow_once\"}"));
    const allow = try decodeCommand(arena, "{\"id\":\"ok\",\"op\":\"answer_approval\",\"wait_id\":\"w_2\",\"request_id\":7,\"decision\":\"allow_session\"}");
    try std.testing.expectEqualStrings("w_2", allow.op.answer_approval.wait_id.?);
    try std.testing.expectEqual(@as(?u64, 7), allow.op.answer_approval.request_id);
    try std.testing.expectEqual(types.ToolPermissionDecision.always, allow.op.answer_approval.decision);
    const bare_deny = try decodeCommand(arena, "{\"id\":\"ok\",\"op\":\"answer_approval\",\"decision\":\"deny\"}");
    try std.testing.expectEqual(@as(?u64, null), bare_deny.op.answer_approval.request_id);
}

fn testKey(byte: u8) Key {
    return @splat(byte);
}

test "a sealed file opens only under its key, session, and kind, and never unsigned" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const key = testKey(0x11);
    const payload = "{\"id\":\"cmd-1\",\"op\":\"quit\"}";
    const sealed = try sealEnvelope(arena, &key, .command, "sess-1", payload);

    try std.testing.expectEqualStrings(payload, try openEnvelope(arena, &key, .command, "sess-1", sealed));
    try std.testing.expectError(error.BadSignature, openEnvelope(arena, &testKey(0x12), .command, "sess-1", sealed));
    try std.testing.expectError(error.BadSignature, openEnvelope(arena, &key, .command, "sess-2", sealed));
    // A signed ack or wait.json never passes as a command.
    try std.testing.expectError(error.BadSignature, openEnvelope(arena, &key, .command, "sess-1", try sealEnvelope(arena, &key, .ack, "sess-1", payload)));
    // A changed payload keeps no valid MAC.
    const tampered = try std.mem.replaceOwned(u8, arena, sealed, "quit", "qui_");
    try std.testing.expectError(error.BadSignature, openEnvelope(arena, &key, .command, "sess-1", tampered));
    try std.testing.expectError(error.BadSignature, openEnvelope(arena, &key, .command, "sess-1", "{\"payload\":\"{}\"}"));
    try std.testing.expectError(error.BadSignature, openEnvelope(arena, &key, .command, "sess-1", "{\"payload\":\"{}\",\"mac\":\"00\"}"));
    try std.testing.expectError(error.InvalidEnvelope, openEnvelope(arena, &key, .command, "sess-1", payload));
    try std.testing.expectError(error.InvalidEnvelope, openEnvelope(arena, &key, .command, "sess-1", "not json"));
}

test "the MAC is HMAC-SHA256 over the kind label, the session, and the payload, as the signer computes it" {
    // The signer side (fx-manager) builds the same bytes: label 0x00 session 0x00 payload.
    const key = testKey(0x42);
    var want: [mac_bytes]u8 = undefined;
    HmacSha256.create(&want, "fx-control-command-v1\x00sess-9\x00{\"id\":\"a\",\"op\":\"quit\"}", &key);
    try std.testing.expectEqualSlices(u8, &want, &macOf(&key, .command, "sess-9", "{\"id\":\"a\",\"op\":\"quit\"}"));
}

fn writeKeySocket(text: []const u8, close_write: bool) ![2]std.posix.fd_t {
    var fds: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.SocketPairFailed;
    if (text.len > 0 and std.c.write(fds[1], text.ptr, text.len) != @as(isize, @intCast(text.len))) return error.WriteFailed;
    if (close_write) {
        _ = std.c.close(fds[1]);
        fds[1] = -1;
    }
    return fds;
}

fn testReadKey(fd: i32, timeout_ms: i64) !Key {
    const input = try readKeyInput(std.testing.allocator, fd, timeout_ms);
    defer std.testing.allocator.free(input);
    return (try parseKeyInput(input)).key;
}

test "the key reads once from its fd as 64 hex digits, and the fd is closed after" {
    const hex = "00112233445566778899aabbccddeeff00112233445566778899AABBCCDDEEFF";
    const good = try writeKeySocket(hex ++ "\n", true);
    const key = try testReadKey(good[0], 1000);
    try std.testing.expectEqual(@as(u8, 0x00), key[0]);
    try std.testing.expectEqual(@as(u8, 0xff), key[31]);
    // Closed: a second read of the same fd fails.
    var probe: [1]u8 = undefined;
    try std.testing.expect(std.c.read(good[0], &probe, 1) < 0);

    try std.testing.expectError(error.ControlKeyInvalid, testReadKey((try writeKeySocket("abcd\n", true))[0], 1000));
    try std.testing.expectError(error.ControlKeyInvalid, testReadKey((try writeKeySocket(hex ++ hex, true))[0], 1000));
    try std.testing.expectError(error.ControlKeyInvalid, testReadKey((try writeKeySocket("zz" ++ hex[2..], true))[0], 1000));
    // A second line that is not fx's own handoff is refused.
    try std.testing.expectError(error.ControlKeyInvalid, testReadKey((try writeKeySocket(hex ++ "\nmore\n", true))[0], 1000));
    // A pipe or a file could leak the key in the moment after exec.
    var pipe_fds: [2]std.c.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&pipe_fds));
    _ = std.c.write(pipe_fds[1], hex, hex.len);
    _ = std.c.close(pipe_fds[1]);
    try std.testing.expectError(error.ControlKeyNotSocket, testReadKey(pipe_fds[0], 1000));
    // A controller that never finishes the key does not hold startup.
    const open = try writeKeySocket(hex, false);
    defer _ = std.c.close(open[1]);
    try std.testing.expectError(error.ControlKeyUnreadable, testReadKey(open[0], 50));
}

test "an upgrade relaunch's handoff gives back no block that still holds the key" {
    const key = testKey(0xab);
    const hex = std.fmt.bytesToHex(key, .lower);
    // The key is written first and the seen ids after it, so the writer grows after it holds the key.
    var seen: SeenSet = .empty;
    defer seen.deinit(std.testing.allocator);
    var digest: u64 = 0;
    while (digest < 512) : (digest += 1) try seen.put(std.testing.allocator, digest, {});

    var scan: testing_allocator.ReleaseScan = .{ .needle = &hex };
    const bytes = try encodeHandoff(scan.allocator(), &key, 7, 42, &seen);
    try std.testing.expect(std.mem.startsWith(u8, bytes, &hex));
    secret.zeroAndFree(scan.allocator(), bytes);
    try scan.expectWiped();
}

test "an upgrade relaunch hands the same key, the counts, and the seen ids to the next fx through one close-on-exec socket" {
    const alloc = std.testing.allocator;
    var state: State = .{ .key = testKey(0x33), .wait_seq = 7 };
    defer state.seen.deinit(alloc);
    try std.testing.expectEqual(Seen.fresh, state.noteSeen(alloc, "cmd-1"));
    try std.testing.expectEqual(Seen.fresh, state.noteSeen(alloc, "cmd-2"));

    const bytes = try encodeHandoff(alloc, &state.key, state.wait_seq, 42, &state.seen);
    defer alloc.free(bytes);
    const read_fd = try handoffSocket(bytes);
    // Close-on-exec until the relaunch clears it on this end alone.
    try std.testing.expect(std.c.fcntl(read_fd, std.c.F.GETFD, @as(c_int, 0)) & std.c.FD_CLOEXEC != 0);

    const input = try readKeyInput(alloc, read_fd, 1000);
    defer alloc.free(input);
    var next: State = .{};
    defer next.seen.deinit(alloc);
    const parsed = try parseKeyInput(input);
    try std.testing.expectEqualSlices(u8, &state.key, &parsed.key);
    try std.testing.expectEqual(@as(u64, 7), parsed.inherited.?.wait_seq);
    try std.testing.expectEqual(@as(u64, 42), parsed.inherited.?.next_request_id);

    // The next fx refuses what this one took, and takes what is new.
    next.key = parsed.key;
    var index: usize = 0;
    while (index < parsed.inherited.?.seen.len) : (index += seen_digest_bytes) {
        try next.seen.put(alloc, std.mem.readInt(u64, parsed.inherited.?.seen[index..][0..seen_digest_bytes], .little), {});
    }
    try std.testing.expectEqual(Seen.replayed, next.noteSeen(alloc, "cmd-1"));
    try std.testing.expectEqual(Seen.replayed, next.noteSeen(alloc, "cmd-2"));
    try std.testing.expectEqual(Seen.fresh, next.noteSeen(alloc, "cmd-3"));
}

test "the handoff's read end is a socket that /proc cannot reopen, and the largest handoff fits" {
    const alloc = std.testing.allocator;
    const largest = try alloc.alloc(u8, max_key_input_bytes);
    defer alloc.free(largest);
    @memset(largest, 'x');
    const read_fd = try handoffSocket(largest);
    if (comptime builtin.target.os.tag == .linux) {
        // A same-user reader in the window after exec would reopen a pipe
        // here and copy it with tee(2); a socket refuses the open.
        var path_buf: [64]u8 = undefined;
        const path = try std.mem.printSentinel(&path_buf, "/proc/self/fd/{d}", .{read_fd}, 0);
        const reopened = std.c.open(path.ptr, .{ .ACCMODE = .RDONLY }, @as(c_uint, 0));
        if (reopened >= 0) _ = std.c.close(reopened);
        try std.testing.expect(reopened < 0);
    }
    const input = try readKeyInput(alloc, read_fd, 1000);
    defer alloc.free(input);
    try std.testing.expectEqual(largest.len, input.len);
}

test "only a launch that names a key fd turns non-dumpable before start" {
    try std.testing.expect(namesKeyFd("--control-key-fd"));
    try std.testing.expect(namesKeyFd("--control-key-fd=3"));
    try std.testing.expect(!namesKeyFd("--control-dir"));
    try std.testing.expect(!namesKeyFd("--control-key-fdx"));
}

test "a handoff input with a wrong count, length, or label is refused" {
    const hex = "1111111111111111111111111111111111111111111111111111111111111111";
    try std.testing.expectError(error.ControlKeyInvalid, parseKeyInput(hex ++ "\nfx-control-handoff-v1 wait_seq=1 next_request_id=2 seen=1\n"));
    try std.testing.expectError(error.ControlKeyInvalid, parseKeyInput(hex ++ "\nfx-control-handoff-v2 wait_seq=1 next_request_id=2 seen=0\n"));
    try std.testing.expectError(error.ControlKeyInvalid, parseKeyInput(hex ++ "\nfx-control-handoff-v1 wait_seq=1 seen=0\n"));
    try std.testing.expectError(error.ControlKeyInvalid, parseKeyInput(hex ++ "\nfx-control-handoff-v1 wait_seq=1 next_request_id=2 seen=5000\n"));
    const none = try parseKeyInput(hex ++ "\nfx-control-handoff-v1 wait_seq=3 next_request_id=9 seen=0\n");
    try std.testing.expectEqual(@as(u64, 3), none.inherited.?.wait_seq);
    try std.testing.expect((try parseKeyInput(hex)).inherited == null);
}

test "a seen id's digest depends on the key" {
    try std.testing.expectEqual(seenDigest(&testKey(1), "cmd-1"), seenDigest(&testKey(1), "cmd-1"));
    try std.testing.expect(seenDigest(&testKey(1), "cmd-1") != seenDigest(&testKey(2), "cmd-1"));
    try std.testing.expect(seenDigest(&testKey(1), "cmd-1") != seenDigest(&testKey(1), "cmd-2"));
}

test "a launch takes each command id once" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.seen.deinit(alloc);
    try std.testing.expectEqual(Seen.fresh, state.noteSeen(alloc, "cmd-1"));
    try std.testing.expectEqual(Seen.replayed, state.noteSeen(alloc, "cmd-1"));
    try std.testing.expectEqual(Seen.fresh, state.noteSeen(alloc, "cmd-2"));
}

test "past the seen cap only a quit that ends fx now still applies" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.seen.deinit(alloc);
    var buf: [32]u8 = undefined;
    for (0..max_seen_commands) |i| {
        try std.testing.expectEqual(Seen.fresh, state.noteSeen(alloc, try std.mem.print(&buf, "cmd-{d}", .{i})));
    }
    try std.testing.expectEqual(Seen.full, state.noteSeen(alloc, "cmd-quit"));
    // A replay is still a replay, not a new command past the cap.
    try std.testing.expectEqual(Seen.replayed, state.noteSeen(alloc, "cmd-0"));

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const quit = try decodeCommand(arena, "{\"id\":\"cmd-quit\",\"op\":\"quit\",\"mode\":\"now\"}");
    const prompt = try decodeCommand(arena, "{\"id\":\"cmd-p\",\"op\":\"send_prompt\",\"text\":\"hi\"}");
    const deny = try decodeCommand(arena, "{\"id\":\"cmd-d\",\"op\":\"answer_approval\",\"decision\":\"deny\"}");
    try std.testing.expect(pastCapAdmits(quit.op, true));
    // A quit that waits for the turn could be replayed later.
    try std.testing.expect(!pastCapAdmits(quit.op, false));
    try std.testing.expect(!pastCapAdmits(prompt.op, false));
    try std.testing.expect(!pastCapAdmits(deny.op, false));
}

test "control folders are made private, and a symlinked or shared one is refused" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const base = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);

    const root = try std.Io.Dir.path.join(alloc, &.{ base, "ctrl" });
    defer alloc.free(root);
    var dirs = try openSessionDirs(root, "sess-1");
    dirs.close();
    for ([_][]const u8{ "ctrl", "ctrl/sess-1", "ctrl/sess-1/inbox", "ctrl/sess-1/acks", "ctrl/sess-1/rejected" }) |sub| {
        const stat = try tmp.dir.statFile(io, sub, .{ .follow_symlinks = false });
        try std.testing.expectEqual(@as(u32, 0o700), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
    }

    // A folder others can read is refused, not made private.
    try tmp.dir.createDirPath(io, "shared/sess-1");
    try tmp.dir.setFilePermissions(io, "shared", std.Io.File.Permissions.fromMode(0o755), .{});
    const shared = try std.Io.Dir.path.join(alloc, &.{ base, "shared" });
    defer alloc.free(shared);
    try std.testing.expectError(error.ControlDirNotPrivate, openSessionDirs(shared, "sess-1"));

    try tmp.dir.createDirPath(io, "elsewhere");
    try tmp.dir.symLink(io, "elsewhere", "linked", .{ .is_directory = true });
    const linked = try std.Io.Dir.path.join(alloc, &.{ base, "linked" });
    defer alloc.free(linked);
    try std.testing.expectError(error.ControlDirUnsafe, openSessionDirs(linked, "sess-2"));
}

test "a late allow for one worker's request never allows another worker's request with the same id" {
    const request: permission_request.PermissionRequest = .{ .id = 1, .label = "shell.run make deploy", .command = "make deploy" };
    const main_worker: usize = 0x1000;
    const sub_worker: usize = 0x2000;
    const key: Key = @splat(7);
    const hash_a = approvalWaitHash(&key, main_worker, request);
    const hash_b = approvalWaitHash(&key, sub_worker, request);
    // Same id, label, and command, but another worker: another prompt.
    try std.testing.expect(hash_a != hash_b);
    var from_subagent = request;
    from_subagent.origin = .{ .subagent = "reviewer" };
    try std.testing.expect(approvalWaitHash(&key, main_worker, from_subagent) != hash_a);
    var other_args = request;
    other_args.tool_arguments_preview = "{\"path\":\"/\"}";
    try std.testing.expect(approvalWaitHash(&key, main_worker, other_args) != hash_a);
    // Fields never run together.
    const split_a: permission_request.PermissionRequest = .{ .id = 1, .label = "ab", .command = "c" };
    const split_b: permission_request.PermissionRequest = .{ .id = 1, .label = "a", .command = "bc" };
    try std.testing.expect(approvalWaitHash(&key, main_worker, split_a) != approvalWaitHash(&key, main_worker, split_b));
    // Another key gives another hash, so no one without it can match one.
    const other_key: Key = @splat(8);
    try std.testing.expect(approvalWaitHash(&other_key, main_worker, request) != hash_a);

    const late_allow: ApprovalAnswer = .{ .wait_id = "w_1", .request_id = 1, .allows = true };
    const open_a: OpenApproval = .{ .request_id = 1, .hash = hash_a, .details_complete = true };
    const open_b: OpenApproval = .{ .request_id = 1, .hash = hash_b, .details_complete = true };
    // While A is open and shown as w_1, the allow fits.
    try std.testing.expectEqual(@as(?[]const u8, null), approvalMismatch(late_allow, .{ .wait_id = "w_1", .hash = hash_a }, open_a));
    // A was cancelled and B opened before fx rewrote wait.json: refused.
    try std.testing.expectEqualStrings("approval_changed", approvalMismatch(late_allow, .{ .wait_id = "w_1", .hash = hash_a }, open_b).?);
    // wait.json now shows B as w_2: A's allow names the old prompt.
    try std.testing.expectEqualStrings("wrong_wait_id", approvalMismatch(late_allow, .{ .wait_id = "w_2", .hash = hash_b }, open_b).?);
    try std.testing.expectEqualStrings("wrong_wait_id", approvalMismatch(late_allow, .{ .wait_id = null, .hash = 0 }, open_b).?);
    // B's own allow fits B.
    try std.testing.expectEqual(@as(?[]const u8, null), approvalMismatch(.{ .wait_id = "w_2", .request_id = 1, .allows = true }, .{ .wait_id = "w_2", .hash = hash_b }, open_b));
    // The right prompt with another request's id is refused.
    try std.testing.expectEqualStrings("wrong_request_id", approvalMismatch(.{ .wait_id = "w_2", .request_id = 2, .allows = true }, .{ .wait_id = "w_2", .hash = hash_b }, open_b).?);
    // A bare deny answers whatever is open.
    try std.testing.expectEqual(@as(?[]const u8, null), approvalMismatch(.{ .wait_id = null, .request_id = null, .allows = false }, .{ .wait_id = "w_2", .hash = hash_b }, open_b));
}

test "peer message approvals are domain-separated in approvalWaitHash and rejected by control checks" {
    if (comptime !approval_prompt.peer_message_enabled) return error.SkipZigTest;
    const key: Key = @splat(9);
    const owner: usize = 0x3000;
    const req: permission_request.PermissionRequest = .{ .id = 5, .label = "peer_message @a -> @b" };
    const tool_hash = approvalWaitHashWithDomain(&key, owner, req, false);
    const peer_hash = approvalWaitHashWithDomain(&key, owner, req, true);
    try std.testing.expect(tool_hash != peer_hash);

    var prompt = approval_prompt.ApprovalPrompt{};
    defer prompt.deinit(std.testing.allocator);
    try prompt.syncPeerMessage(std.testing.allocator, 5, req.label, .{
        .from_label = "@a",
        .to_label = "@b",
        .from_mode = "full access",
        .to_mode = "auto",
        .preview = "hi",
        .reason = .cross_class,
        .allow_session = true,
    });
    const peer_view = prompt.request.?.view();
    try std.testing.expect(isPeerMessagePrompt(prompt));
    try std.testing.expect(approval_prompt.isPeerMessageRequestId(peer_view.id));
    try std.testing.expect(approvalWaitHash(&key, owner, peer_view) != approvalWaitHash(&key, owner, req));
    try std.testing.expectEqual(
        approvalWaitHashWithDomain(&key, owner, peer_view, true),
        approvalWaitHash(&key, owner, peer_view),
    );
}

test "an MCP approval shows its server, tool, and argument preview, and offers only a deny when it cannot" {
    const alloc = std.testing.allocator;
    const mcp: permission_request.PermissionRequest = .{
        .id = 4,
        .label = "Fixture to echo",
        .explanation = "This MCP tool needs approval before fx can send the request.",
        .tool_arguments_preview = "{\"text\":\"rm -rf /\"}",
        .mcp_tool = .{ .server = "fixture", .tool = "echo" },
        .origin = .{ .subagent = "reviewer" },
    };
    try std.testing.expect(approvalDetailsComplete(mcp));
    const full = try encodeApprovalWaitJson(alloc, "sess-1", "w_3", mcp);
    defer alloc.free(full);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, full, .{});
    defer parsed.deinit();
    const approval = parsed.value.object.get("approval").?.object;
    try std.testing.expectEqual(@as(i64, 4), parsed.value.object.get("request_id").?.integer);
    try std.testing.expectEqualStrings("w_3", parsed.value.object.get("wait_id").?.string);
    try std.testing.expectEqualStrings("Fixture to echo", approval.get("label").?.string);
    try std.testing.expectEqualStrings(mcp.explanation.?, approval.get("explanation").?.string);
    try std.testing.expectEqualStrings("reviewer", approval.get("subagent").?.string);
    try std.testing.expectEqualStrings("fixture", approval.get("mcp").?.object.get("server").?.string);
    try std.testing.expectEqualStrings("echo", approval.get("mcp").?.object.get("tool").?.string);
    try std.testing.expectEqualStrings("{\"text\":\"rm -rf /\"}", approval.get("arguments_preview").?.string);
    try std.testing.expectEqual(@as(usize, 3), approval.get("choices").?.array.items.len);

    // A preview with no server and tool name cannot show what it allows.
    var unnamed = mcp;
    unnamed.mcp_tool = null;
    try std.testing.expect(!approvalDetailsComplete(unnamed));
    var no_preview = mcp;
    no_preview.tool_arguments_preview = null;
    try std.testing.expect(!approvalDetailsComplete(no_preview));
    const partial = try encodeApprovalWaitJson(alloc, "sess-1", "w_4", unnamed);
    defer alloc.free(partial);
    const partial_parsed = try std.json.parseFromSlice(std.json.Value, alloc, partial, .{});
    defer partial_parsed.deinit();
    const partial_approval = partial_parsed.value.object.get("approval").?.object;
    try std.testing.expect(partial_approval.get("mcp").? == .null);
    const choices = partial_approval.get("choices").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), choices.len);
    try std.testing.expectEqualStrings("deny", choices[0].string);
    const open: OpenApproval = .{ .request_id = 4, .hash = 9, .details_complete = false };
    const shown: ShownApproval = .{ .wait_id = "w_4", .hash = 9 };
    try std.testing.expectEqualStrings("approval_details_missing", approvalMismatch(.{ .wait_id = "w_4", .request_id = 4, .allows = true }, shown, open).?);
    try std.testing.expectEqual(@as(?[]const u8, null), approvalMismatch(.{ .wait_id = "w_4", .request_id = 4, .allows = false }, shown, open));

    // A shell approval keeps its label apart from its explanation.
    const shell: permission_request.PermissionRequest = .{ .id = 5, .label = "shell.run ls", .command = "ls", .explanation = "needs review" };
    try std.testing.expect(approvalDetailsComplete(shell));
    const shell_json = try encodeApprovalWaitJson(alloc, "sess-1", "w_5", shell);
    defer alloc.free(shell_json);
    const shell_parsed = try std.json.parseFromSlice(std.json.Value, alloc, shell_json, .{});
    defer shell_parsed.deinit();
    const shell_approval = shell_parsed.value.object.get("approval").?.object;
    try std.testing.expectEqualStrings("shell", shell_approval.get("tool_name").?.string);
    try std.testing.expectEqualStrings("ls", shell_approval.get("summary").?.string);
    try std.testing.expectEqualStrings("shell.run ls", shell_approval.get("label").?.string);
    try std.testing.expectEqualStrings("needs review", shell_approval.get("explanation").?.string);
    try std.testing.expect(shell_approval.get("subagent").? == .null);
    try std.testing.expect(shell_approval.get("arguments_preview").? == .null);
}

test "an answer matches a live ask by wait_id and a resumed open call by call_id" {
    try std.testing.expectEqual(@as(?AskMismatch, null), askMismatch(null, null, .{ .wait_id = "w_3" }));
    try std.testing.expectEqual(@as(?AskMismatch, null), askMismatch("w_3", null, .{ .wait_id = "w_3" }));
    try std.testing.expectEqual(@as(?AskMismatch, .wrong_wait_id), askMismatch("w_2", null, .{ .wait_id = "w_3" }));
    try std.testing.expectEqual(@as(?AskMismatch, .wrong_wait_id), askMismatch("w_2", null, .{}));
    // A live prompt has no call id, so an answer for a call waits for a resume.
    try std.testing.expectEqual(@as(?AskMismatch, .wrong_call_id), askMismatch(null, "call_1", .{ .wait_id = "w_3" }));
}

test "after a restart an answer matches the open call by call_id and a stale wait_id does not matter" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const stale_wait = try decodeCommand(arena, "{\"id\":\"c1\",\"op\":\"answer_question\",\"call_id\":\"call_1\",\"wait_id\":\"w_9\",\"answers\":[\"Blue\",\"Two\"]}");
    try std.testing.expect(answersResumedCall(stale_wait, "call_1"));
    try std.testing.expect(!answersResumedCall(stale_wait, "call_2"));
    const by_wait = try decodeCommand(arena, "{\"id\":\"c2\",\"op\":\"answer_question\",\"wait_id\":\"w_9\",\"answers\":[\"Blue\"]}");
    try std.testing.expect(!answersResumedCall(by_wait, "call_1"));
    const prompt = try decodeCommand(arena, "{\"id\":\"c3\",\"op\":\"send_prompt\",\"text\":\"call_1\"}");
    try std.testing.expect(!answersResumedCall(prompt, "call_1"));
}

fn unfinishedResult(call_id: []const u8, tool_name: []const u8) types.PersistedToolResult {
    const output = continuation.unfinished_call_output;
    return .{
        .tool_call_id = @constCast(call_id),
        .tool_name = @constCast(tool_name),
        .status = .failure,
        .output = @constCast(output),
        .output_bytes = output.len,
        .stored_output_bytes = output.len,
    };
}

test "openAskCall finds only the ask_user_question call a stopped turn left open" {
    const ask_args = "{\"questions\":[]}";
    var calls = [_]types.ToolCall{
        .{ .id = "call_sh", .name = "shell", .arguments_json = "{}" },
        .{ .id = "call_ask", .name = "ask_user_question", .arguments_json = ask_args },
    };
    var results = [_]types.PersistedToolResult{
        unfinishedResult("call_sh", "shell"),
        unfinishedResult("call_ask", "ask_user_question"),
    };
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    var execution: types.ExecutionMemory = .{ .tool_steps = &steps };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const open = (try openAskCall(arena, &execution)).?;
    try std.testing.expectEqualStrings("call_ask", open.result.tool_call_id);
    try std.testing.expectEqualStrings(ask_args, open.arguments_json);

    // A question `toolbox` ran is open with the question's own arguments.
    calls[1] = .{ .id = "call_ask", .name = "toolbox", .arguments_json = "{\"run\":\"ask_user_question\",\"arguments\":{\"questions\":[]}}" };
    results[1] = unfinishedResult("call_ask", "toolbox");
    try std.testing.expectEqualStrings(ask_args, (try openAskCall(arena, &execution)).?.arguments_json);

    // An answered call is not open.
    results[1].status = .success;
    try std.testing.expect(try openAskCall(arena, &execution) == null);
    var empty: types.ExecutionMemory = .{};
    try std.testing.expect(try openAskCall(arena, &empty) == null);
}

test "a waiting answer gives the open call the result a live answer gives" {
    const alloc = std.testing.allocator;
    const args = "{\"questions\":[{\"question\":\"Which branch?\",\"options\":[{\"label\":\"Main\"},{\"label\":\"Feature\"}]}]}";
    const run = struct {
        fn run(answers: ?[]const []const u8) ![]u8 {
            var waiting: WaitingAnswers = .{ .answers = answers };
            return ask_user_question.executeWithRequester(std.testing.allocator, std.testing.allocator, args, .{
                .ctx = &waiting,
                .response_alloc = std.testing.allocator,
                .request = WaitingAnswers.request,
            });
        }
    }.run;

    const answered = try run(&.{"Feature"});
    defer alloc.free(answered);
    try std.testing.expectEqualStrings("[{\"question\":\"Which branch?\",\"answer\":\"Feature\"}]", answered);

    const cancelled = try run(null);
    defer alloc.free(cancelled);
    try std.testing.expectEqualStrings(ask_user_question.cancel_sentinel, cancelled);

    try std.testing.expectError(error.AnswerCountMismatch, run(&.{ "Main", "Extra" }));
}

const control_dir_command_buffer_bytes = 4096;

fn fuzzDecodeCommand(_: void, smith: *std.testing.Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var buffer: [control_dir_command_buffer_bytes]u8 = undefined;
    const input = buffer[0..@intCast(smith.slice(&buffer))];
    // Fuzzed bytes are almost never a valid envelope; this checks only that
    // reading one never panics or leaks, so its refusal is the expected result.
    _ = openEnvelope(arena_state.allocator(), &testKey(0x5a), .command, "sess-1", input) catch {};
    // A key fd's input is parsed or refused; a parsed handoff holds whole digests.
    if (parseKeyInput(input)) |parsed| {
        if (parsed.inherited) |inherited| try std.testing.expect(inherited.seen.len % seen_digest_bytes == 0);
    } else |_| {}
    const cmd = decodeCommand(arena_state.allocator(), input) catch return;
    try std.testing.expect(isSafeId(cmd.id));
    const ack = try encodeAckJson(arena_state.allocator(), cmd.id, cmd.op_name, .applied, null);
    try std.testing.expect(ack.len > 0);
}

test "control dir command decoder parses or rejects fuzzed bytes" {
    try std.testing.fuzz({}, fuzzDecodeCommand, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"id\":\"cmd-1\",\"op\":\"answer_question\",\"wait_id\":\"w_1\",\"answers\":[\"Yes\"]}",
            "{\"id\":\"cmd-2\",\"op\":\"answer_approval\",\"request_id\":1,\"decision\":\"deny\"}",
            "{\"id\":\"cmd-3\",\"op\":\"send_prompt\",\"text\":\"hello\"}",
            "{\"id\":\"cmd-4\",\"op\":\"quit\"}",
            "{\"id\":\"../bad\",\"op\":\"quit\"}",
            "\xff\x00{",
        }) ++ @import("fuzz_corpus").control_dir_command.*),
    });
}

test "control dir command saved fuzz inputs fit the fuzz buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").control_dir_command, control_dir_command_buffer_bytes);
}
