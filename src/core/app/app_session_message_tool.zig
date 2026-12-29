//! Native Intercom execution backend for the `session_message` built-in tool
//! (`list`, `send`, `status`).
//!
//! Kept under `src/core/app/` and invoked through the opaque
//! `DispatchContext.session_message` handle so `tool_dispatch.zig` and
//! `src/tools/session/session_message.zig` stay free of `src/core/intercom/`
//! imports in `libfx`'s import closure.

const std = @import("std");
const closer = @import("../agent/runtime/closer.zig");
const intercom = @import("../intercom/intercom.zig");
const close_latch = @import("../shared/close_latch.zig");
const fmt_rt = @import("../shared/fmt_rt.zig");
const io_mod = @import("../shared/io.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const session_message = @import("../../tools/session/session_message.zig");

const Allocator = std.mem.Allocator;

fn unavailableResult(alloc: Allocator) error{OutOfMemory}!tool_dispatch.ToolResult {
    return .{ .failure = try alloc.dupe(u8, tool_dispatch.session_message_unavailable_message) };
}

/// Intercom callbacks supplied by `app_intercom_runtime` (or tests) for one call.
pub const Host = struct {
    ctx: *anyopaque,
    /// Calling session's validated id (borrowed for the duration of the call).
    self_id: []const u8,
    /// Copies scope/host metadata under the host's leaf lock. Returns `false`
    /// if intercom is disabled, closed, or unavailable.
    info_fn: *const fn (ctx: *anyopaque, io: std.Io, out: *intercom.ToolInfo) bool,
    /// Optional hook returning a newly allocated copy of the calling session's
    /// validated workspace path (caller frees with `alloc`), or `null` when unavailable.
    copy_workspace_fn: ?*const fn (ctx: *anyopaque, io: std.Io, alloc: Allocator) error{OutOfMemory}!?[]u8 = null,
    /// Opens an independent descriptor for `scope`; caller closes `.dir`.
    open_scope_fn: *const fn (ctx: *anyopaque, io: std.Io, scope: []const u8) intercom.OpenScopeResult,
    /// Evaluates idempotency, mute, hop limit, and pair cap atomically.
    prepare_send_fn: *const fn (
        ctx: *anyopaque,
        io: std.Io,
        self_id: []const u8,
        to_id: []const u8,
        message_id: []const u8,
        payload_hash: [32]u8,
        is_peer_turn: bool,
    ) intercom.SendPreflight,
    /// Stores `receipt` in the per-session 256-entry LRU and, when
    /// `count_outbound` is true, records the outbound message in `PeerGuardState`.
    record_send_fn: *const fn (
        ctx: *anyopaque,
        io: std.Io,
        self_id: []const u8,
        receipt: intercom.SentReceipt,
        count_outbound: bool,
    ) void,
    /// Looks up one tracked sent receipt by caller `message_id`.
    find_receipt_fn: *const fn (
        ctx: *anyopaque,
        io: std.Io,
        self_id: []const u8,
        message_id: []const u8,
    ) ?intercom.SentReceipt,
    /// Copies up to `out.len` most recent sent receipts, newest first.
    recent_receipts_fn: *const fn (
        ctx: *anyopaque,
        io: std.Io,
        self_id: []const u8,
        out: []intercom.SentReceipt,
    ) usize,
    /// Optional hook recording a verified outbound `notify_when_idle` watch so
    /// the watcher can accept a subsequent `.closed` notice after the target
    /// withdraws its live contact offer.
    record_outbound_watch_fn: ?*const fn (
        ctx: *anyopaque,
        io: std.Io,
        self_id: []const u8,
        target_id: []const u8,
        target_class: intercom.PeerClass,
        target_started_ms: i64,
        target_folder: []const u8,
    ) void = null,
    /// Optional rollback hook removing a recorded outbound watch if `spoolEnqueue` does not enqueue.
    remove_outbound_watch_fn: ?*const fn (
        ctx: *anyopaque,
        io: std.Io,
        self_id: []const u8,
        target_id: []const u8,
    ) void = null,

    fn info(self: Host, io: std.Io, out: *intercom.ToolInfo) bool {
        return self.info_fn(self.ctx, io, out);
    }

    pub fn copyWorkspace(self: Host, io: std.Io, alloc: Allocator) error{OutOfMemory}!?[]u8 {
        const func = self.copy_workspace_fn orelse return null;
        return func(self.ctx, io, alloc);
    }

    fn openScope(self: Host, io: std.Io, scope: []const u8) intercom.OpenScopeResult {
        return self.open_scope_fn(self.ctx, io, scope);
    }

    fn prepareSend(
        self: Host,
        io: std.Io,
        to_id: []const u8,
        message_id: []const u8,
        payload_hash: [32]u8,
        is_peer_turn: bool,
    ) intercom.SendPreflight {
        return self.prepare_send_fn(self.ctx, io, self.self_id, to_id, message_id, payload_hash, is_peer_turn);
    }

    fn recordSend(self: Host, io: std.Io, receipt: intercom.SentReceipt, count_outbound: bool) void {
        self.record_send_fn(self.ctx, io, self.self_id, receipt, count_outbound);
    }

    fn findReceipt(self: Host, io: std.Io, message_id: []const u8) ?intercom.SentReceipt {
        return self.find_receipt_fn(self.ctx, io, self.self_id, message_id);
    }

    fn recentReceipts(self: Host, io: std.Io, out: []intercom.SentReceipt) usize {
        return self.recent_receipts_fn(self.ctx, io, self.self_id, out);
    }

    fn recordOutboundWatch(
        self: Host,
        io: std.Io,
        target_id: []const u8,
        target_class: intercom.PeerClass,
        target_started_ms: i64,
        target_folder: []const u8,
    ) void {
        if (self.record_outbound_watch_fn) |func| {
            func(self.ctx, io, self.self_id, target_id, target_class, target_started_ms, target_folder);
        }
    }

    fn removeOutboundWatch(self: Host, io: std.Io, target_id: []const u8) void {
        if (self.remove_outbound_watch_fn) |func| {
            func(self.ctx, io, self.self_id, target_id);
        }
    }
};

pub fn callWithHost(
    host: Host,
    ctx: tool_dispatch.DispatchContext,
    erased: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    if (!intercom.validId(host.self_id) or std.mem.eql(u8, host.self_id, "cli")) {
        return unavailableResult(ctx.allocator);
    }
    const input = erased.as(session_message.Input);
    return switch (input.action) {
        .list => callList(ctx, host),
        .send => callSend(ctx, host, input),
        .status => callStatus(ctx, host, input),
    };
}

const Status = enum {
    queued,
    delivered,
    held,
    denied,
    not_found,
    ambiguous,
    failed,
};

const Reason = enum {
    queue_full,
    rate_limited,
    too_large,
    expired,
    idempotency_conflict,
    io_error,
    hop_limit,
    pair_cap,
    peer_muted,
    invalid,
};

const max_ambiguous_candidates = 16;
const max_status_items = 20;
const wire_msg_id_domain = "fx-session-msg-wire-v1\x00";
const tool_call_id_domain = "fx-session-tool-call-v1\x00";
const payload_hash_domain = "fx-session-msg-payload-v1\x00";

const PeerSummary = struct {
    handle: []const u8,
    title: ?[]const u8 = null,
    state: []const u8,
    blocked: ?[]const u8 = null,
    folder: []const u8,
    mode: []const u8,

    fn lessThan(_: void, lhs: PeerSummary, rhs: PeerSummary) bool {
        const ord = std.mem.order(u8, lhs.title orelse lhs.handle, rhs.title orelse rhs.handle);
        if (ord != .eq) return ord == .lt;
        return std.mem.lessThan(u8, lhs.handle, rhs.handle);
    }
};

const StatusItem = struct {
    message_id: []const u8,
    status: []const u8,
    detail: []const u8,
    reason: ?[]const u8 = null,
    retryable: ?bool = null,
};

const Envelope = struct {
    ok: bool,
    status: []const u8,
    message_id: []const u8,
    detail: []const u8,
    peer_state: ?[]const u8 = null,
    blocked: ?[]const u8 = null,
    candidates: ?[]const []const u8 = null,
    reason: ?[]const u8 = null,
    retryable: ?bool = null,
    deduplicated: ?bool = null,
    sessions: ?[]const PeerSummary = null,
    messages: ?[]const StatusItem = null,
};

fn encodeResult(alloc: Allocator, envelope: Envelope) error{OutOfMemory}!tool_dispatch.ToolResult {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinit_writer_allocating(&out);
    std.json.Stringify.value(envelope, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
    const body = try out.toOwnedSlice();
    return if (envelope.ok) .{ .success = body } else .{ .failure = body };
}

fn failEnvelope(
    alloc: Allocator,
    status: Status,
    message_id: []const u8,
    detail: []const u8,
    reason: ?Reason,
    retryable: bool,
) error{OutOfMemory}!tool_dispatch.ToolResult {
    return encodeResult(alloc, .{
        .ok = false,
        .status = @tagName(status),
        .message_id = message_id,
        .detail = detail,
        .reason = if (reason) |r| @tagName(r) else null,
        .retryable = retryable,
    });
}

fn isCloseLatched() bool {
    return close_latch.isClosing() or closer.closeTaken();
}

fn folderBasename(folder: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, folder, "/");
    if (trimmed.len == 0) return "/";
    return std.Io.Dir.path.basenamePosix(trimmed);
}

fn callList(
    ctx: tool_dispatch.DispatchContext,
    handle: Host,
) error{OutOfMemory}!tool_dispatch.ToolResult {
    const io = io_mod.getIo();
    var info: intercom.ToolInfo = .{};
    if (!handle.info(io, &info)) return unavailableResult(ctx.allocator);

    const scope_dir = switch (handle.openScope(io, info.scope())) {
        .dir => |d| d,
        .missing => return encodeResult(ctx.allocator, .{
            .ok = true,
            .status = @tagName(Status.delivered),
            .message_id = "",
            .detail = "No other live sessions.",
            .sessions = &.{},
        }),
        .failed => return failEnvelope(ctx.allocator, .failed, "", "Could not open intercom scope directory.", .io_error, true),
    };
    defer scope_dir.close(io);

    var scratch_state: std.heap.ArenaAllocator = .init(ctx.scratch_allocator);
    defer mem_utils.deinit_arena_ref(&scratch_state);
    const scratch = scratch_state.allocator();

    var scanned = intercom.scan(scratch, io, scope_dir, .{
        .self_id = handle.self_id,
        .host = info.host(),
        .prune_stale = false,
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => failEnvelope(ctx.allocator, .failed, "", "Could not scan live sessions.", .io_error, true),
    };
    defer scanned.deinit();

    var peers: std.ArrayList(*const intercom.Contact) = .empty;
    for (scanned.found) |*entry| {
        if (std.mem.eql(u8, entry.id, handle.self_id)) continue;
        if (!std.mem.eql(u8, entry.host, info.host())) continue;
        try peers.append(scratch, entry);
    }

    const summaries = try scratch.alloc(PeerSummary, peers.items.len);
    var written: usize = 0;
    for (peers.items, 0..) |entry, i| {
        var collides = false;
        for (peers.items, 0..) |other, j| {
            if (i != j and intercom.sameBaseHandle(entry.id, other.id)) {
                collides = true;
                break;
            }
        }
        var handle_buf: [intercom.max_handle_bytes]u8 = undefined;
        const label = intercom.formatHandle(entry.id, collides, &handle_buf) orelse continue;
        var title_buf: [64]u8 = undefined;
        const title: ?[]const u8 = if (intercom.formatTitleExcerpt(entry.title, title_buf.len, &title_buf)) |excerpt|
            try scratch.dupe(u8, excerpt)
        else
            null;
        summaries[written] = .{
            .handle = try scratch.dupe(u8, label),
            .title = title,
            .state = @tagName(entry.state),
            .blocked = if (entry.blocked) |b| @tagName(b) else null,
            .folder = folderBasename(entry.folder),
            .mode = intercom.PeerClass.modeUiLabel(entry.mode),
        };
        written += 1;
    }
    const list_items = summaries[0..written];
    sort_utils.sort(PeerSummary, list_items, {}, PeerSummary.lessThan);

    const detail = if (list_items.len == 0)
        "No other live sessions."
    else if (list_items.len == 1)
        "1 live session."
    else
        try fmt_rt.allocPrint(scratch, "{d} live sessions.", .{list_items.len});

    return encodeResult(ctx.allocator, .{
        .ok = true,
        .status = @tagName(Status.delivered),
        .message_id = "",
        .detail = detail,
        .sessions = list_items,
    });
}

fn resolveMessageId(
    io: std.Io,
    explicit: ?[]const u8,
    tool_call_id: []const u8,
    buf: *[intercom.msg_id_bytes]u8,
) ?[]const u8 {
    if (explicit) |id| {
        if (id.len > 0) return if (intercom.validId(id)) id else null;
    }
    if (tool_call_id.len > 0) {
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update(tool_call_id_domain);
        hasher.update(tool_call_id);
        var digest: [32]u8 = undefined;
        hasher.final(&digest);
        buf.* = std.fmt.bytesToHex(digest[0..16].*, .lower);
        return buf[0..];
    }
    intercom.randomHex32(io, buf);
    return buf[0..];
}

fn toSpoolMsgId(self_id: []const u8, to_id: []const u8, message_id: []const u8, buf: *[intercom.msg_id_bytes]u8) []const u8 {
    // Always domain-hash with sender and recipient IDs (including for 32-hex
    // inputs) so distinct senders or CLI sends can never collide in the spool.
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(wire_msg_id_domain);
    updateLenPrefixed(&hasher, self_id);
    updateLenPrefixed(&hasher, to_id);
    updateLenPrefixed(&hasher, message_id);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    buf.* = std.fmt.bytesToHex(digest[0..16].*, .lower);
    return buf[0..];
}

fn updateLenPrefixed(hasher: *std.crypto.hash.sha2.Sha256, bytes: []const u8) void {
    var len_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_buf, bytes.len, .little);
    hasher.update(&len_buf);
    hasher.update(bytes);
}

fn hashSendPayload(
    to_id: []const u8,
    message: []const u8,
    reply_to: ?[]const u8,
    wake: bool,
    notify_when_idle: bool,
) [32]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(payload_hash_domain);
    updateLenPrefixed(&hasher, to_id);
    updateLenPrefixed(&hasher, message);
    hasher.update(&.{@intFromBool(reply_to != null)});
    if (reply_to) |rt| updateLenPrefixed(&hasher, rt);
    hasher.update(&.{ @intFromBool(wake), @intFromBool(notify_when_idle) });
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return digest;
}

fn isRetryableReason(reason: Reason) bool {
    return switch (reason) {
        .queue_full, .rate_limited, .io_error => true,
        .too_large, .expired, .idempotency_conflict, .hop_limit, .pair_cap, .peer_muted, .invalid => false,
    };
}

const ResolvedAck = struct {
    ok: bool,
    status: Status,
    detail: []const u8,
    reason: ?Reason = null,
    retryable: ?bool = null,
};

fn receiptFallbackStatus(status: intercom.ReceiptStatus) ResolvedAck {
    return switch (status) {
        .queued => .{ .ok = true, .status = .queued, .detail = "Message is queued for delivery." },
        .held => .{ .ok = true, .status = .held, .detail = "Message is held while the target session is on hold." },
    };
}

const ScanSnapshot = intercom.Scan;

const LazyPeerScan = struct {
    scratch: Allocator,
    io: std.Io,
    scope_dir: std.Io.Dir,
    self_id: []const u8,
    host: []const u8,
    attempted: bool = false,
    scan: ?ScanSnapshot = null,

    fn deinit(self: *LazyPeerScan) void {
        if (self.scan) |*s| s.deinit();
    }

    fn isHeld(self: *LazyPeerScan, target_id: []const u8) error{OutOfMemory}!bool {
        if (!self.attempted) {
            self.attempted = true;
            self.scan = intercom.scan(self.scratch, self.io, self.scope_dir, .{
                .self_id = self.self_id,
                .host = self.host,
                .prune_stale = false,
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
        }
        const scanned = if (self.scan) |*s| s else return false;
        for (scanned.found) |entry| {
            if (std.mem.eql(u8, entry.id, target_id) and std.mem.eql(u8, entry.host, self.host)) {
                return entry.blocked == .hold;
            }
        }
        return false;
    }
};

fn resolveFoundAck(scratch: Allocator, ack: anytype) error{OutOfMemory}!ResolvedAck {
    return switch (ack.status) {
        .delivered => .{ .ok = true, .status = .delivered, .detail = "Message delivered." },
        .denied => .{
            .ok = false,
            .status = .denied,
            .detail = if (ack.reason) |r|
                try fmt_rt.allocPrint(scratch, "Message denied by recipient ({s}).", .{r})
            else
                "Message denied by recipient.",
            .reason = if (ack.reason) |r| std.meta.stringToEnum(Reason, r) else null,
            .retryable = false,
        },
        .expired => .{
            .ok = false,
            .status = .failed,
            .detail = "Message expired before delivery.",
            .reason = .expired,
            .retryable = false,
        },
        .rejected => blk: {
            const reason: Reason = if (ack.reason) |r| std.meta.stringToEnum(Reason, r) orelse .invalid else .invalid;
            const detail = if (ack.reason) |r|
                try fmt_rt.allocPrint(scratch, "Message rejected by recipient ({s}).", .{r})
            else
                "Message rejected by recipient.";
            break :blk .{
                .ok = false,
                .status = .failed,
                .detail = detail,
                .reason = reason,
                .retryable = isRetryableReason(reason),
            };
        },
    };
}

fn readReceiptStatus(
    scratch: Allocator,
    io: std.Io,
    scope_dir: ?std.Io.Dir,
    from_id: []const u8,
    to_id: []const u8,
    spool_msg_id: []const u8,
    fallback: intercom.ReceiptStatus,
    lazy_scan: ?*LazyPeerScan,
) error{OutOfMemory}!ResolvedAck {
    const dir = scope_dir orelse return receiptFallbackStatus(fallback);
    return switch (try intercom.readAckForSender(scratch, io, dir, to_id, from_id, spool_msg_id)) {
        .not_found => blk: {
            if (fallback == .queued) {
                if (lazy_scan) |scan| {
                    if (try scan.isHeld(to_id)) break :blk receiptFallbackStatus(.held);
                }
            }
            break :blk receiptFallbackStatus(fallback);
        },
        .invalid => .{
            .ok = false,
            .status = .failed,
            .detail = "Recipient acknowledgment is invalid.",
            .reason = .invalid,
            .retryable = false,
        },
        .read_error => .{
            .ok = false,
            .status = .failed,
            .detail = "Could not read recipient acknowledgment.",
            .reason = .io_error,
            .retryable = true,
        },
        .found => |ack| try resolveFoundAck(scratch, ack),
    };
}

fn resolveByNameOrHandle(
    scanned: *const ScanSnapshot,
    self_id: []const u8,
    raw_target: []const u8,
    matches_buf: *[max_ambiguous_candidates]*const intercom.Contact,
) intercom.ResolveResult {
    return intercom.resolveByTitleOrHandle(scanned.found, scanned.truncated, scanned.unreadable.len, self_id, raw_target, matches_buf);
}

fn resolveSendTarget(
    scanned: *const ScanSnapshot,
    self_id: []const u8,
    raw_target: []const u8,
    matches_buf: *[max_ambiguous_candidates]*const intercom.Contact,
) intercom.ResolveResult {
    if (std.mem.startsWith(u8, raw_target, "@")) {
        return resolveByNameOrHandle(scanned, self_id, raw_target, matches_buf);
    }
    const norm = intercom.normalizeTargetQuery(raw_target);
    if (norm.len == 0) return .not_found;
    // Never allow bare (even quoted/padded) `self_id` to fall through to another
    // peer whose title or handle happens to share the caller's session id.
    if (std.mem.eql(u8, norm, self_id)) return .not_found;
    // Evaluate both title/handle and `.id` against the same normalized query so
    // a session id cannot shadow a title or handle (or vice versa).
    const by_name = resolveByNameOrHandle(scanned, self_id, raw_target, matches_buf);
    const by_id = intercom.resolveTarget(scanned.found, scanned.truncated, scanned.unreadable.len, self_id, .{ .id = norm }, &.{});
    var combined = by_name;
    switch (by_id) {
        .not_found => {},
        .incomplete => combined = .incomplete,
        .ambiguous => unreachable,
        .match => |id_contact| switch (by_name) {
            .not_found => combined = .{ .match = id_contact },
            .incomplete => combined = .incomplete,
            .match => |h_contact| {
                if (std.mem.eql(u8, id_contact.id, h_contact.id)) {
                    combined = .{ .match = id_contact };
                } else {
                    matches_buf[0] = id_contact;
                    matches_buf[1] = h_contact;
                    combined = .{ .ambiguous = 2 };
                }
            },
            .ambiguous => |count| {
                const shown = @min(count, matches_buf.len);
                var already = false;
                for (matches_buf[0..shown]) |entry| {
                    if (std.mem.eql(u8, entry.id, id_contact.id)) {
                        already = true;
                        break;
                    }
                }
                if (!already) {
                    if (shown < matches_buf.len) matches_buf[shown] = id_contact;
                    combined = .{ .ambiguous = count + 1 };
                }
            },
        },
    }
    return combined;
}

fn classifyTargetScope(
    io: std.Io,
    scratch: Allocator,
    handle: Host,
    sender_mode: []const u8,
    target: *const intercom.Contact,
) error{OutOfMemory}!tool_dispatch.SessionMessageTargetScope {
    const sender_class = intercom.PeerClass.classifyMode(sender_mode) orelse return .unknown;
    const recipient_class = intercom.PeerClass.classifyMode(target.mode) orelse return .unknown;
    if (sender_class != recipient_class) return .cross_class;
    const workspace = (try handle.copyWorkspace(io, scratch)) orelse return .unknown;
    defer scratch.free(workspace);
    if (workspace.len == 0) return .unknown;
    return if (std.mem.eql(u8, target.folder, workspace)) .same_workspace_same_class else .cross_workspace;
}

/// Resolves `target` without mutating or pruning the scope directory and
/// classifies its trust scope relative to `handle`'s workspace and `sender_mode`.
pub fn inspectTarget(
    io: std.Io,
    alloc: Allocator,
    handle: Host,
    target: []const u8,
    sender_mode: []const u8,
) tool_dispatch.SessionMessageTargetInfo {
    if (isCloseLatched()) return .{};
    if (!intercom.validId(handle.self_id) or std.mem.eql(u8, handle.self_id, "cli")) return .{};
    const norm_target = intercom.normalizeTargetQuery(target);
    if (norm_target.len == 0 or std.mem.eql(u8, norm_target, "cli") or std.mem.eql(u8, norm_target, handle.self_id)) return .{};

    var info: intercom.ToolInfo = .{};
    if (!handle.info(io, &info)) return .{};

    const scope_dir = switch (handle.openScope(io, info.scope())) {
        .dir => |d| d,
        .missing, .failed => return .{},
    };
    defer scope_dir.close(io);

    var scratch_state: std.heap.ArenaAllocator = .init(alloc);
    defer mem_utils.deinit_arena_ref(&scratch_state);
    const scratch = scratch_state.allocator();

    var scanned = intercom.scan(scratch, io, scope_dir, .{
        .self_id = handle.self_id,
        .host = info.host(),
        .prune_stale = false,
    }) catch return .{};
    defer scanned.deinit();

    var matches_buf: [max_ambiguous_candidates]*const intercom.Contact = undefined;
    const entry: *const intercom.Contact = switch (resolveSendTarget(&scanned, handle.self_id, target, &matches_buf)) {
        .match => |contact| contact,
        .not_found, .incomplete, .ambiguous => return .{},
    };
    if (std.mem.eql(u8, entry.id, handle.self_id) or
        std.mem.eql(u8, entry.id, "cli") or
        !std.mem.eql(u8, entry.host, info.host()))
    {
        return .{};
    }

    var out: tool_dispatch.SessionMessageTargetInfo = .{};
    var collides = false;
    for (scanned.found) |other| {
        if (!std.mem.eql(u8, other.id, entry.id) and
            !std.mem.eql(u8, other.id, handle.self_id) and
            std.mem.eql(u8, other.host, info.host()) and
            intercom.sameBaseHandle(entry.id, other.id))
        {
            collides = true;
            break;
        }
    }
    var hbuf: [intercom.max_handle_bytes]u8 = undefined;
    var fallback_label: []const u8 = "";
    if (intercom.formatHandle(entry.id, collides, &hbuf)) |label| {
        const n = @min(label.len, out.handle_buf.len);
        @memcpy(out.handle_buf[0..n], label[0..n]);
        out.handle_len = @intCast(n);
        fallback_label = label;
    }
    var dtmp: [64]u8 = undefined;
    const shown = if (intercom.formatTitleExcerpt(entry.title, dtmp.len, &dtmp)) |excerpt|
        excerpt
    else blk: {
        const base = folderBasename(entry.folder);
        break :blk if (base.len > 0) base else fallback_label;
    };
    if (shown.len > 0) {
        const dn = @min(shown.len, out.display_name_buf.len);
        @memcpy(out.display_name_buf[0..dn], shown[0..dn]);
        out.display_name_len = @intCast(dn);
    }

    if (entry.id.len > out.id_buf.len) return out;
    @memcpy(out.id_buf[0..entry.id.len], entry.id);
    out.id_len = @intCast(entry.id.len);
    out.started_ms = entry.started_ms;
    out.scope = classifyTargetScope(io, scratch, handle, sender_mode, entry) catch .unknown;
    return out;
}

fn callSend(
    ctx: tool_dispatch.DispatchContext,
    handle: Host,
    input: *const session_message.Input,
) error{OutOfMemory}!tool_dispatch.ToolResult {
    if (isCloseLatched()) return unavailableResult(ctx.allocator);
    const io = io_mod.getIo();
    var derived_id_buf: [intercom.msg_id_bytes]u8 = undefined;
    const message_id = resolveMessageId(io, input.message_id, ctx.tool_call_id, &derived_id_buf) orelse
        return failEnvelope(ctx.allocator, .failed, "", "message_id must be 1 to 128 bytes of letters, digits, '.', '_', or '-' and not start with '.'.", .invalid, false);

    if (input.to.len == 0) {
        return failEnvelope(ctx.allocator, .failed, message_id, "send requires a non-empty \"to\" target.", .invalid, false);
    }
    if (input.message.len == 0) {
        return failEnvelope(ctx.allocator, .failed, message_id, "send requires a non-empty \"message\".", .invalid, false);
    }
    if (input.message.len > intercom.max_message_bytes) {
        return failEnvelope(ctx.allocator, .failed, message_id, "message exceeds the 64 KiB limit.", .too_large, false);
    }
    if (input.reply_to) |rt| {
        if (rt.len == 0 or rt.len > intercom.max_reply_to_bytes) {
            return failEnvelope(ctx.allocator, .failed, message_id, "reply_to must be between 1 and 128 bytes.", .invalid, false);
        }
    }

    var info: intercom.ToolInfo = .{};
    if (!handle.info(io, &info)) return unavailableResult(ctx.allocator);

    const scope_dir = switch (handle.openScope(io, info.scope())) {
        .dir => |d| d,
        .missing => return failEnvelope(ctx.allocator, .not_found, message_id, "No matching live session found.", null, false),
        .failed => return failEnvelope(ctx.allocator, .failed, message_id, "Could not open intercom scope directory.", .io_error, true),
    };
    defer scope_dir.close(io);

    var scratch_state: std.heap.ArenaAllocator = .init(ctx.scratch_allocator);
    defer mem_utils.deinit_arena_ref(&scratch_state);
    const scratch = scratch_state.allocator();

    var scanned = intercom.scan(scratch, io, scope_dir, .{
        .self_id = handle.self_id,
        .host = info.host(),
        .prune_stale = false,
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => failEnvelope(ctx.allocator, .failed, message_id, "Could not scan live sessions.", .io_error, true),
    };
    defer scanned.deinit();

    var matches_buf: [max_ambiguous_candidates]*const intercom.Contact = undefined;
    const resolved = resolveSendTarget(&scanned, handle.self_id, input.to, &matches_buf);

    const target: *const intercom.Contact = switch (resolved) {
        .match => |contact| contact,
        .not_found => return failEnvelope(ctx.allocator, .not_found, message_id, "No matching live session found.", null, false),
        .incomplete => return failEnvelope(ctx.allocator, .failed, message_id, "Session list was incomplete; retry.", .io_error, true),
        .ambiguous => |count| {
            const shown = @min(count, matches_buf.len);
            const candidates = try scratch.alloc([]const u8, shown);
            var written: usize = 0;
            for (matches_buf[0..shown]) |entry| {
                var hbuf: [intercom.max_handle_bytes]u8 = undefined;
                const label = intercom.formatHandle(entry.id, true, &hbuf) orelse continue;
                candidates[written] = try scratch.dupe(u8, label);
                written += 1;
            }
            sort_utils.sort([]const u8, candidates[0..written], {}, sort_utils.lessThanBytes);
            return encodeResult(ctx.allocator, .{
                .ok = false,
                .status = @tagName(Status.ambiguous),
                .message_id = message_id,
                .detail = "Multiple sessions match that handle; specify one of the candidates.",
                .candidates = candidates[0..written],
                .retryable = false,
            });
        },
    };

    if (std.mem.eql(u8, target.id, handle.self_id) or
        std.mem.eql(u8, target.id, "cli") or
        !std.mem.eql(u8, target.host, info.host()))
    {
        return failEnvelope(ctx.allocator, .not_found, message_id, "No matching live session found.", null, false);
    }

    const target_scope: tool_dispatch.SessionMessageTargetScope = if (comptime tool_dispatch.session_message_supported)
        try classifyTargetScope(io, scratch, handle, ctx.permission_mode.label(), target)
    else
        .unresolved;
    if (comptime tool_dispatch.session_message_supported) {
        if (ctx.session_message_pin) |pin| {
            const id_and_start_match = std.mem.eql(u8, target.id, pin.id()) and target.started_ms == pin.started_ms;
            const scope_matches = id_and_start_match and target_scope == pin.scope;
            if (!scope_matches) {
                return failEnvelope(
                    ctx.allocator,
                    .failed,
                    message_id,
                    "Target session changed during permission review; retry.",
                    .idempotency_conflict,
                    true,
                );
            }
        }
    }

    const peer_state = @tagName(target.state);
    const blocked_label: ?[]const u8 = if (target.blocked) |b| @tagName(b) else null;
    const is_held = target.blocked == .hold;
    const payload_hash = hashSendPayload(target.id, input.message, input.reply_to, input.wake, input.notify_when_idle);

    const hop: u8 = switch (handle.prepareSend(io, target.id, message_id, payload_hash, ctx.session_message_peer_turn)) {
        .unavailable => return unavailableResult(ctx.allocator),
        .peer_muted => return failEnvelope(ctx.allocator, .failed, message_id, "Peer messages are muted in this session.", .peer_muted, false),
        .hop_limit => return failEnvelope(ctx.allocator, .failed, message_id, "Peer message hop limit reached.", .hop_limit, false),
        .pair_cap => return failEnvelope(ctx.allocator, .failed, message_id, "Per-pair message limit reached for this turn.", .pair_cap, false),
        .idempotency_conflict => return failEnvelope(ctx.allocator, .failed, message_id, "message_id was already sent with a different target or payload.", .idempotency_conflict, false),
        .duplicate => |existing| {
            const fallback: intercom.ReceiptStatus = if (is_held and existing.status == .queued) .held else existing.status;
            const ack = try readReceiptStatus(scratch, io, scope_dir, handle.self_id, existing.toId(), &existing.spool_msg_id, fallback, null);
            return encodeResult(ctx.allocator, .{
                .ok = ack.ok,
                .status = @tagName(ack.status),
                .message_id = message_id,
                .detail = ack.detail,
                .peer_state = peer_state,
                .blocked = blocked_label,
                .reason = if (ack.reason) |r| @tagName(r) else null,
                .retryable = ack.retryable,
                .deduplicated = true,
            });
        },
        .ready => |next_hop| next_hop,
    };

    var spool_id_buf: [intercom.msg_id_bytes]u8 = undefined;
    const spool_msg_id = toSpoolMsgId(handle.self_id, target.id, message_id, &spool_id_buf);
    var from_name_buf: [intercom.max_handle_bytes]u8 = undefined;
    const from_name = intercom.formatHandle(handle.self_id, false, &from_name_buf) orelse handle.self_id;
    const from_mode = intercom.SenderMode.parse(ctx.permission_mode.label()) orelse .ask;
    const now_ms: i64 = @max(io_mod.milliTimestamp(), 0);
    const arm_idle_watch = input.notify_when_idle and !is_held and target.state == .working;

    if (isCloseLatched()) return unavailableResult(ctx.allocator);

    var watch_recorded = false;
    var keep_watch = false;
    defer if (watch_recorded and !keep_watch) handle.removeOutboundWatch(io, target.id);
    if (arm_idle_watch) {
        if (intercom.PeerClass.classifyMode(target.mode)) |target_class| {
            handle.recordOutboundWatch(io, target.id, target_class, target.started_ms, target.folder);
            watch_recorded = true;
        }
    }

    const forwarded_intent: ?[]const u8 = if (comptime tool_dispatch.session_message_supported) blk: {
        if (hop != 0 or ctx.session_message_peer_turn or target_scope != .same_workspace_same_class) break :blk null;
        if (ctx.permission_mode != .auto or !std.mem.eql(u8, target.mode, "auto")) break :blk null;
        if (info.started_ms <= 0) break :blk null;
        const intent = ctx.session_message_user_intent;
        if (intent.len == 0 or intent.len > intercom.max_user_intent_bytes) break :blk null;
        break :blk intent;
    } else null;
    const base_msg: intercom.SpoolMessage = .{
        .msg_id = spool_msg_id,
        .source = .intercom,
        .from_id = handle.self_id,
        .from_name = from_name,
        .from_mode = from_mode,
        .to_id = target.id,
        .sent_ms = now_ms,
        .hop = hop,
        .reply_to = input.reply_to,
        .host = info.host(),
        .body = input.message,
        .notify_when_idle = arm_idle_watch,
        .user_intent = forwarded_intent,
        .from_started_ms = if (forwarded_intent != null) info.started_ms else null,
    };
    const enqueue_res = intercom.spoolEnqueue(io, scope_dir, base_msg, now_ms) catch |err| blk: {
        if (err == error.MessageTooLarge and forwarded_intent != null) {
            var without_intent = base_msg;
            without_intent.user_intent = null;
            without_intent.from_started_ms = null;
            break :blk intercom.spoolEnqueue(io, scope_dir, without_intent, now_ms);
        }
        break :blk err;
    };
    const enqueued = enqueue_res catch |err| return switch (err) {
        error.MessageTooLarge => failEnvelope(ctx.allocator, .failed, message_id, "Encoded message exceeds the 64 KiB limit.", .too_large, false),
        error.Invalid => failEnvelope(ctx.allocator, .failed, message_id, "Message contains invalid UTF-8 or disallowed control characters.", .invalid, false),
        else => failEnvelope(ctx.allocator, .failed, message_id, "Could not enqueue message.", .io_error, true),
    };

    const receipt_status: intercom.ReceiptStatus = if (is_held) .held else .queued;
    switch (enqueued) {
        .queued => {
            keep_watch = true;
            if (input.wake) {
                if (target.doorbell) |doorbell_path| {
                    const scope_path = io_mod.dirRealpathAlloc(scratch, scope_dir, ".") catch "";
                    intercom.ringInScope(scope_path, io_mod.getenv("TMPDIR"), doorbell_path);
                }
            }
            const receipt = intercom.SentReceipt.init(message_id, spool_id_buf, target.id, payload_hash, receipt_status);
            handle.recordSend(io, receipt, true);
            const resolved_status = receiptFallbackStatus(receipt_status);
            const send_detail: []const u8 = if (receipt_status == .queued) "Sent." else resolved_status.detail;
            return encodeResult(ctx.allocator, .{
                .ok = true,
                .status = @tagName(resolved_status.status),
                .message_id = message_id,
                .detail = send_detail,
                .peer_state = if (target.state == .idle and !is_held) null else peer_state,
                .blocked = blocked_label,
            });
        },
        .duplicate => {
            const ack: ResolvedAck = switch (try intercom.matchPendingBodyForSender(scratch, io, scope_dir, target.id, handle.self_id, spool_msg_id, .intercom, input.message)) {
                .match => blk: {
                    keep_watch = true;
                    const receipt = intercom.SentReceipt.init(message_id, spool_id_buf, target.id, payload_hash, receipt_status);
                    handle.recordSend(io, receipt, false);
                    break :blk try readReceiptStatus(scratch, io, scope_dir, handle.self_id, target.id, spool_msg_id, receipt_status, null);
                },
                .not_found => switch (try intercom.readAckForSender(scratch, io, scope_dir, target.id, handle.self_id, spool_msg_id)) {
                    .found => |found_ack| blk: {
                        if (!intercom.ackBodyHashMatches(found_ack, input.message)) {
                            return failEnvelope(ctx.allocator, .failed, message_id, "message_id was already sent with a different target or payload.", .idempotency_conflict, false);
                        }
                        const receipt = intercom.SentReceipt.init(message_id, spool_id_buf, target.id, payload_hash, receipt_status);
                        handle.recordSend(io, receipt, false);
                        break :blk try resolveFoundAck(scratch, found_ack);
                    },
                    .not_found => blk: {
                        const existing = handle.findReceipt(io, message_id) orelse {
                            return failEnvelope(ctx.allocator, .failed, message_id, "Could not verify body of existing message for message_id.", .invalid, false);
                        };
                        if (!std.mem.eql(u8, existing.toId(), target.id) or !std.mem.eql(u8, &existing.payload_hash, &payload_hash)) {
                            return failEnvelope(ctx.allocator, .failed, message_id, "message_id was already sent with a different target or payload.", .idempotency_conflict, false);
                        }
                        const fallback: intercom.ReceiptStatus = if (is_held and existing.status == .queued) .held else existing.status;
                        break :blk receiptFallbackStatus(fallback);
                    },
                    .invalid => return failEnvelope(ctx.allocator, .failed, message_id, "Recipient acknowledgment is invalid.", .invalid, false),
                    .read_error => return failEnvelope(ctx.allocator, .failed, message_id, "Could not read recipient acknowledgment.", .io_error, true),
                },
                .mismatch => return failEnvelope(ctx.allocator, .failed, message_id, "message_id was already sent with a different target or payload.", .idempotency_conflict, false),
                .invalid => return failEnvelope(ctx.allocator, .failed, message_id, "Existing pending message for message_id is invalid.", .invalid, false),
                .read_error => return failEnvelope(ctx.allocator, .failed, message_id, "Could not inspect existing pending message for message_id.", .io_error, true),
            };
            return encodeResult(ctx.allocator, .{
                .ok = ack.ok,
                .status = @tagName(ack.status),
                .message_id = message_id,
                .detail = ack.detail,
                .peer_state = peer_state,
                .blocked = blocked_label,
                .reason = if (ack.reason) |r| @tagName(r) else null,
                .retryable = ack.retryable,
                .deduplicated = true,
            });
        },
        .queue_full => return failEnvelope(ctx.allocator, .failed, message_id, "Recipient inbox queue is full.", .queue_full, true),
    }
}

fn callStatus(
    ctx: tool_dispatch.DispatchContext,
    handle: Host,
    input: *const session_message.Input,
) error{OutOfMemory}!tool_dispatch.ToolResult {
    const io = io_mod.getIo();
    var info: intercom.ToolInfo = .{};
    if (!handle.info(io, &info)) return unavailableResult(ctx.allocator);

    var scratch_state: std.heap.ArenaAllocator = .init(ctx.scratch_allocator);
    defer mem_utils.deinit_arena_ref(&scratch_state);
    const scratch = scratch_state.allocator();

    if (input.message_id) |raw_id| {
        if (raw_id.len > 0) {
            if (!intercom.validId(raw_id)) {
                return failEnvelope(ctx.allocator, .failed, "", "message_id must be 1 to 128 bytes of letters, digits, '.', '_', or '-' and not start with '.'.", .invalid, false);
            }
            const receipt = handle.findReceipt(io, raw_id) orelse
                return failEnvelope(ctx.allocator, .not_found, raw_id, "No tracked message with that message_id.", null, false);
            const scope_opt: ?std.Io.Dir = switch (handle.openScope(io, info.scope())) {
                .dir => |d| d,
                .missing => null,
                .failed => return failEnvelope(ctx.allocator, .failed, raw_id, "Could not open intercom scope directory.", .io_error, true),
            };
            defer if (scope_opt) |d| d.close(io);
            var lazy_scan: ?LazyPeerScan = if (scope_opt) |d| .{
                .scratch = scratch,
                .io = io,
                .scope_dir = d,
                .self_id = handle.self_id,
                .host = info.host(),
            } else null;
            defer if (lazy_scan) |*s| s.deinit();
            const ack = try readReceiptStatus(scratch, io, scope_opt, handle.self_id, receipt.toId(), &receipt.spool_msg_id, receipt.status, if (lazy_scan) |*s| s else null);
            return encodeResult(ctx.allocator, .{
                .ok = ack.ok,
                .status = @tagName(ack.status),
                .message_id = raw_id,
                .detail = ack.detail,
                .reason = if (ack.reason) |r| @tagName(r) else null,
                .retryable = ack.retryable,
            });
        }
    }

    var receipts_buf: [max_status_items]intercom.SentReceipt = undefined;
    const count = handle.recentReceipts(io, &receipts_buf);
    if (count == 0) {
        return encodeResult(ctx.allocator, .{
            .ok = true,
            .status = @tagName(Status.delivered),
            .message_id = "",
            .detail = "No tracked sent messages.",
            .messages = &.{},
        });
    }

    const scope_opt: ?std.Io.Dir = switch (handle.openScope(io, info.scope())) {
        .dir => |d| d,
        .missing => null,
        .failed => return failEnvelope(ctx.allocator, .failed, "", "Could not open intercom scope directory.", .io_error, true),
    };
    defer if (scope_opt) |d| d.close(io);
    var lazy_scan: ?LazyPeerScan = if (scope_opt) |d| .{
        .scratch = scratch,
        .io = io,
        .scope_dir = d,
        .self_id = handle.self_id,
        .host = info.host(),
    } else null;
    defer if (lazy_scan) |*s| s.deinit();
    const scan_ptr: ?*LazyPeerScan = if (lazy_scan) |*s| s else null;

    const items = try scratch.alloc(StatusItem, count);
    for (receipts_buf[0..count], 0..) |*receipt, i| {
        const ack = try readReceiptStatus(scratch, io, scope_opt, handle.self_id, receipt.toId(), &receipt.spool_msg_id, receipt.status, scan_ptr);
        items[i] = .{
            .message_id = try scratch.dupe(u8, receipt.messageId()),
            .status = @tagName(ack.status),
            .detail = ack.detail,
            .reason = if (ack.reason) |r| @tagName(r) else null,
            .retryable = ack.retryable,
        };
    }

    const detail = if (count == 1)
        "1 tracked message."
    else
        try fmt_rt.allocPrint(scratch, "{d} tracked messages.", .{count});

    return encodeResult(ctx.allocator, .{
        .ok = true,
        .status = @tagName(Status.delivered),
        .message_id = "",
        .detail = detail,
        .messages = items,
    });
}

const TestHarness = struct {
    tmp: std.testing.TmpDir,
    scope: std.Io.Dir,
    host: []const u8 = "studio",
    workspace: []const u8 = "/Users/example/repo",
    started_ms: i64 = 0,
    guards: intercom.PeerGuardState = .{},
    receipts: intercom.SentReceiptCache = .{},
    watch_records: usize = 0,
    watch_removes: usize = 0,

    fn init() !TestHarness {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const scope = try intercom.openOrCreatePrivateDirAt(tmp.dir, "scope");
        return .{ .tmp = tmp, .scope = scope };
    }

    fn deinit(self: *TestHarness) void {
        self.scope.close(io_mod.getIo());
        self.tmp.cleanup();
    }

    fn executeFn(
        raw: *anyopaque,
        self_id: []const u8,
        ctx: tool_dispatch.DispatchContext,
        erased: tool_dispatch.ToolInput,
    ) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
        const self: *TestHarness = @ptrCast(@alignCast(raw));
        return callWithHost(self.hostFor(self_id), ctx, erased);
    }

    fn hostFor(self: *TestHarness, self_id: []const u8) Host {
        return .{
            .ctx = self,
            .self_id = self_id,
            .info_fn = infoFn,
            .copy_workspace_fn = copyWorkspaceFn,
            .open_scope_fn = openScopeFn,
            .prepare_send_fn = prepareSendFn,
            .record_send_fn = recordSendFn,
            .find_receipt_fn = findReceiptFn,
            .recent_receipts_fn = recentReceiptsFn,
            .record_outbound_watch_fn = recordOutboundWatchFn,
            .remove_outbound_watch_fn = removeOutboundWatchFn,
        };
    }

    fn handleFor(self: *TestHarness, self_id: []const u8) tool_dispatch.SessionMessageHandle {
        return .{
            .ctx = self,
            .self_id = self_id,
            .execute_fn = executeFn,
        };
    }

    fn addPeer(
        self: *TestHarness,
        id: []const u8,
        folder: []const u8,
        mode: []const u8,
        state: intercom.State,
        blocked: ?intercom.Blocked,
    ) !intercom.Offer {
        return self.addPeerWithDoorbell(id, folder, mode, state, blocked, null);
    }

    fn addPeerWithDoorbell(
        self: *TestHarness,
        id: []const u8,
        folder: []const u8,
        mode: []const u8,
        state: intercom.State,
        blocked: ?intercom.Blocked,
        doorbell: ?[]const u8,
    ) !intercom.Offer {
        return self.addPeerFull(id, "peer", folder, mode, state, blocked, doorbell);
    }

    fn addPeerWithTitle(self: *TestHarness, id: []const u8, title: []const u8) !intercom.Offer {
        return self.addPeerFull(id, title, "/Users/example/repo", "auto", .idle, null, null);
    }

    fn addPeerFull(
        self: *TestHarness,
        id: []const u8,
        title: []const u8,
        folder: []const u8,
        mode: []const u8,
        state: intercom.State,
        blocked: ?intercom.Blocked,
        doorbell: ?[]const u8,
    ) !intercom.Offer {
        const io = io_mod.getIo();
        var offer = try intercom.Offer.take(io, self.scope, id);
        errdefer offer.withdraw(io, self.scope);
        try offer.write(io, self.scope, .{
            .id = id,
            .title = title,
            .folder = folder,
            .mode = mode,
            .state = state,
            .activity_ms = 1_000,
            .pid = 4242,
            .started_ms = 500,
            .host = self.host,
            .doorbell = doorbell,
            .blocked = blocked,
        });
        return offer;
    }

    fn infoFn(raw: *anyopaque, _: std.Io, out: *intercom.ToolInfo) bool {
        const self: *TestHarness = @ptrCast(@alignCast(raw));
        const scope = "scope";
        const sl = @min(scope.len, out.scope_buf.len);
        const hl = @min(self.host.len, out.host_buf.len);
        out.* = .{ .scope_len = sl, .host_len = hl, .started_ms = self.started_ms };
        @memcpy(out.scope_buf[0..sl], scope[0..sl]);
        @memcpy(out.host_buf[0..hl], self.host[0..hl]);
        return true;
    }

    fn copyWorkspaceFn(raw: *anyopaque, _: std.Io, alloc: Allocator) error{OutOfMemory}!?[]u8 {
        const self: *TestHarness = @ptrCast(@alignCast(raw));
        if (self.workspace.len == 0) return null;
        return try alloc.dupe(u8, self.workspace);
    }

    fn recordOutboundWatchFn(raw: *anyopaque, _: std.Io, _: []const u8, _: []const u8, _: intercom.PeerClass, _: i64, _: []const u8) void {
        const self: *TestHarness = @ptrCast(@alignCast(raw));
        self.watch_records += 1;
    }

    fn removeOutboundWatchFn(raw: *anyopaque, _: std.Io, _: []const u8, _: []const u8) void {
        const self: *TestHarness = @ptrCast(@alignCast(raw));
        self.watch_removes += 1;
    }

    fn openScopeFn(raw: *anyopaque, _: std.Io, _: []const u8) intercom.OpenScopeResult {
        const self: *TestHarness = @ptrCast(@alignCast(raw));
        const dir = intercom.openPrivateDirAt(self.tmp.dir, "scope") catch return .failed;
        return .{ .dir = dir };
    }

    fn prepareSendFn(
        raw: *anyopaque,
        _: std.Io,
        _: []const u8,
        to_id: []const u8,
        message_id: []const u8,
        payload_hash: [32]u8,
        is_peer_turn: bool,
    ) intercom.SendPreflight {
        const self: *TestHarness = @ptrCast(@alignCast(raw));
        return intercom.evalSendPreflight(&self.guards, &self.receipts, to_id, message_id, payload_hash, is_peer_turn);
    }

    fn recordSendFn(
        raw: *anyopaque,
        _: std.Io,
        _: []const u8,
        receipt: intercom.SentReceipt,
        count_outbound: bool,
    ) void {
        const self: *TestHarness = @ptrCast(@alignCast(raw));
        self.receipts.put(receipt);
        if (count_outbound) _ = intercom.recordOutbound(&self.guards, receipt.toId());
    }

    fn findReceiptFn(raw: *anyopaque, _: std.Io, _: []const u8, message_id: []const u8) ?intercom.SentReceipt {
        const self: *TestHarness = @ptrCast(@alignCast(raw));
        return self.receipts.peek(message_id);
    }

    fn recentReceiptsFn(raw: *anyopaque, _: std.Io, _: []const u8, out: []intercom.SentReceipt) usize {
        const self: *TestHarness = @ptrCast(@alignCast(raw));
        return self.receipts.recent(out);
    }
};

fn runCall(alloc: Allocator, ctx: tool_dispatch.DispatchContext, args_json: []const u8) !tool_dispatch.ToolResult {
    const decoded = try session_message.decode(ctx, args_json);
    switch (decoded) {
        .failure => |msg| return .{ .failure = msg },
        .input => |input| {
            defer input.deinit(alloc);
            return session_message.call(ctx, input);
        },
    }
}

fn resultText(res: tool_dispatch.ToolResult) []const u8 {
    return switch (res) {
        .success => |s| s,
        .failure => |s| s,
        .rich => |r| r.text,
    };
}

test "session_message list emits opaque handles without raw session IDs" {
    if (comptime !tool_dispatch.session_message_supported or !intercom.supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var h = try TestHarness.init();
    defer h.deinit();

    var peer = try h.addPeer("secret-raw-session-id-99", "/Users/example/work/api", "full-access", .working, .permission);
    defer peer.withdraw(io, h.scope);
    var own = try h.addPeer("self-session-1", "/Users/example/work/web", "auto", .idle, null);
    defer own.withdraw(io, h.scope);

    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .session_message = h.handleFor("self-session-1"),
    };
    const res = try runCall(alloc, ctx, "{\"action\":\"list\"}");
    defer res.deinit(alloc);
    try std.testing.expect(res == .success);
    const body = resultText(res);
    try std.testing.expect(std.mem.find(u8, body, "secret-raw-session-id-99") == null);
    try std.testing.expect(std.mem.find(u8, body, "self-session-1") == null);
    try std.testing.expect(std.mem.find(u8, body, "\"full access\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"folder\":\"api\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"state\":\"working\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"blocked\":\"permission\"") != null);
}

test "session_message send covers 7 statuses, dedup, idempotency_conflict, and size limit" {
    if (comptime !tool_dispatch.session_message_supported or !intercom.supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var h = try TestHarness.init();
    defer h.deinit();

    var peer = try h.addPeer("peer-alpha", "/Users/example/repo", "auto", .working, null);
    defer peer.withdraw(io, h.scope);
    var held_peer = try h.addPeer("peer-held", "/Users/example/repo", "auto", .working, .hold);
    defer held_peer.withdraw(io, h.scope);

    var hbuf: [intercom.max_handle_bytes]u8 = undefined;
    const peer_handle = intercom.formatHandle("peer-alpha", false, &hbuf).?;

    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .permission_mode = .auto,
        .tool_call_id = "tc-1",
        .session_message = h.handleFor("self-1"),
    };

    // 1. queued
    const send_args = try alloc.print("{{\"action\":\"send\",\"to\":\"{s}\",\"message\":\"hello\",\"message_id\":\"req-1\"}}", .{peer_handle});
    defer alloc.free(send_args);
    const r_queued = try runCall(alloc, ctx, send_args);
    defer r_queued.deinit(alloc);
    try std.testing.expect(r_queued == .success);
    try std.testing.expect(std.mem.find(u8, resultText(r_queued), "\"status\":\"queued\"") != null);
    try std.testing.expect(std.mem.find(u8, resultText(r_queued), "\"message_id\":\"req-1\"") != null);
    try std.testing.expect(h.guards.sent_peer_mail);

    // Dedup while queued
    const r_dup = try runCall(alloc, ctx, send_args);
    defer r_dup.deinit(alloc);
    try std.testing.expect(r_dup == .success);
    try std.testing.expect(std.mem.find(u8, resultText(r_dup), "\"deduplicated\":true") != null);
    try std.testing.expect(std.mem.find(u8, resultText(r_dup), "\"status\":\"queued\"") != null);

    // Idempotency conflict on changed payload
    const conflict_args = try alloc.print("{{\"action\":\"send\",\"to\":\"{s}\",\"message\":\"changed\",\"message_id\":\"req-1\"}}", .{peer_handle});
    defer alloc.free(conflict_args);
    const r_conflict = try runCall(alloc, ctx, conflict_args);
    defer r_conflict.deinit(alloc);
    try std.testing.expect(r_conflict == .failure);
    try std.testing.expect(std.mem.find(u8, resultText(r_conflict), "\"reason\":\"idempotency_conflict\"") != null);

    // 2. held (and notify_when_idle is never armed while held)
    const r_held = try runCall(alloc, ctx, "{\"action\":\"send\",\"to\":\"peer-held\",\"message\":\"wait\",\"message_id\":\"req-held\",\"notify_when_idle\":true}");
    defer r_held.deinit(alloc);
    try std.testing.expect(r_held == .success);
    try std.testing.expect(std.mem.find(u8, resultText(r_held), "\"status\":\"held\"") != null);
    var held_drain = intercom.DrainSession.open(io, h.scope, "peer-held").?;
    defer held_drain.close(io);
    var held_pending: [intercom.max_scan_entries]intercom.PendingEntry = undefined;
    try std.testing.expectEqual(@as(usize, 1), held_drain.listPending(io, &held_pending));
    var held_arena: std.heap.ArenaAllocator = .init(alloc);
    defer held_arena.deinit();
    const held_msg = held_drain.readMessage(held_arena.allocator(), io, &held_pending[0]);
    try std.testing.expect(!held_msg.ok.notify_when_idle);

    // 3. delivered, 4. denied, 7. failed (expired & rejected) via status + readAck
    const r_send_deny = try runCall(alloc, ctx, "{\"action\":\"send\",\"to\":\"peer-alpha\",\"message\":\"d\",\"message_id\":\"req-deny\"}");
    defer r_send_deny.deinit(alloc);
    const r_send_exp = try runCall(alloc, ctx, "{\"action\":\"send\",\"to\":\"peer-alpha\",\"message\":\"e\",\"message_id\":\"req-exp\"}");
    defer r_send_exp.deinit(alloc);

    {
        var drain = intercom.DrainSession.open(io, h.scope, "peer-alpha").?;
        defer drain.close(io);
        var pending: [intercom.max_scan_entries]intercom.PendingEntry = undefined;
        const n = drain.listPending(io, &pending);
        try std.testing.expectEqual(@as(usize, 3), n);
        var s1: [intercom.msg_id_bytes]u8 = undefined;
        var s2: [intercom.msg_id_bytes]u8 = undefined;
        var s3: [intercom.msg_id_bytes]u8 = undefined;
        const id1 = toSpoolMsgId("self-1", "peer-alpha", "req-1", &s1);
        const id2 = toSpoolMsgId("self-1", "peer-alpha", "req-deny", &s2);
        const id3 = toSpoolMsgId("self-1", "peer-alpha", "req-exp", &s3);
        for (pending[0..n]) |*entry| {
            if (std.mem.eql(u8, &entry.parsed.msg_id, id1)) {
                _ = try drain.ackAndUnlink(io, entry.name(), .{ .msg_id = id1, .status = .delivered, .at_ms = 2_000 });
            } else if (std.mem.eql(u8, &entry.parsed.msg_id, id2)) {
                _ = try drain.ackAndUnlink(io, entry.name(), .{ .msg_id = id2, .status = .denied, .reason = "cross_class", .at_ms = 2_000 });
            } else if (std.mem.eql(u8, &entry.parsed.msg_id, id3)) {
                _ = try drain.ackAndUnlink(io, entry.name(), .{ .msg_id = id3, .status = .expired, .at_ms = 2_000 });
            }
        }
    }

    const r_deliv = try runCall(alloc, ctx, "{\"action\":\"status\",\"message_id\":\"req-1\"}");
    defer r_deliv.deinit(alloc);
    try std.testing.expect(r_deliv == .success);
    try std.testing.expect(std.mem.find(u8, resultText(r_deliv), "\"status\":\"delivered\"") != null);

    // Dedup after delivery reads ack/
    const r_dup_deliv = try runCall(alloc, ctx, send_args);
    defer r_dup_deliv.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, resultText(r_dup_deliv), "\"status\":\"delivered\"") != null);
    try std.testing.expect(std.mem.find(u8, resultText(r_dup_deliv), "\"deduplicated\":true") != null);

    const r_denied = try runCall(alloc, ctx, "{\"action\":\"status\",\"message_id\":\"req-deny\"}");
    defer r_denied.deinit(alloc);
    try std.testing.expect(r_denied == .failure);
    try std.testing.expect(std.mem.find(u8, resultText(r_denied), "\"status\":\"denied\"") != null);

    const r_expired = try runCall(alloc, ctx, "{\"action\":\"status\",\"message_id\":\"req-exp\"}");
    defer r_expired.deinit(alloc);
    try std.testing.expect(r_expired == .failure);
    try std.testing.expect(std.mem.find(u8, resultText(r_expired), "\"status\":\"failed\"") != null);
    try std.testing.expect(std.mem.find(u8, resultText(r_expired), "\"reason\":\"expired\"") != null);

    // 5. not_found
    const r_nf = try runCall(alloc, ctx, "{\"action\":\"send\",\"to\":\"no-such-peer\",\"message\":\"hi\"}");
    defer r_nf.deinit(alloc);
    try std.testing.expect(r_nf == .failure);
    try std.testing.expect(std.mem.find(u8, resultText(r_nf), "\"status\":\"not_found\"") != null);

    // 6. ambiguous (opaque candidates only)
    const seen_handles = try alloc.alloc(?u32, 65_536);
    defer alloc.free(seen_handles);
    @memset(seen_handles, null);
    var col_a: u32 = 0;
    var col_b: u32 = 0;
    var id_a_buf: [32]u8 = undefined;
    var id_b_buf: [32]u8 = undefined;
    var probe: u32 = 0;
    while (probe < 100_000) : (probe += 1) {
        const s = std.mem.print(&id_b_buf, "raw-collide-secret-{d}", .{probe}) catch unreachable;
        var digest: [32]u8 = undefined;
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update("fx-session-handle-v1\x00");
        hasher.update(s);
        hasher.final(&digest);
        const key: u16 = (@as(u16, digest[0]) << 8) | digest[1];
        if (seen_handles[key]) |prev| {
            col_a = prev;
            col_b = probe;
            break;
        }
        seen_handles[key] = probe;
    }
    try std.testing.expect(col_a != col_b);
    const id_a = std.mem.print(&id_a_buf, "raw-collide-secret-{d}", .{col_a}) catch unreachable;
    const id_b = std.mem.print(&id_b_buf, "raw-collide-secret-{d}", .{col_b}) catch unreachable;
    var off_a = try h.addPeer(id_a, "/Users/example/repo", "auto", .idle, null);
    defer off_a.withdraw(io, h.scope);
    var off_b = try h.addPeer(id_b, "/Users/example/repo", "auto", .idle, null);
    defer off_b.withdraw(io, h.scope);
    var base_buf: [intercom.max_handle_bytes]u8 = undefined;
    const base_handle = intercom.formatHandle(id_a, false, &base_buf).?;
    const amb_args = try alloc.print("{{\"action\":\"send\",\"to\":\"{s}\",\"message\":\"hi\"}}", .{base_handle});
    defer alloc.free(amb_args);
    const r_amb = try runCall(alloc, ctx, amb_args);
    defer r_amb.deinit(alloc);
    try std.testing.expect(r_amb == .failure);
    try std.testing.expect(std.mem.find(u8, resultText(r_amb), "\"status\":\"ambiguous\"") != null);
    try std.testing.expect(std.mem.find(u8, resultText(r_amb), "\"candidates\":[") != null);
    try std.testing.expect(std.mem.find(u8, resultText(r_amb), id_a) == null);
    try std.testing.expect(std.mem.find(u8, resultText(r_amb), id_b) == null);

    // too_large (> 64 KiB)
    const big = try alloc.alloc(u8, intercom.max_message_bytes + 1);
    defer alloc.free(big);
    @memset(big, 'x');
    const big_args = try alloc.print("{{\"action\":\"send\",\"to\":\"peer-alpha\",\"message\":\"{s}\"}}", .{big});
    defer alloc.free(big_args);
    const r_big = try runCall(alloc, ctx, big_args);
    defer r_big.deinit(alloc);
    try std.testing.expect(r_big == .failure);
    try std.testing.expect(std.mem.find(u8, resultText(r_big), "\"reason\":\"too_large\"") != null);
}

test "session_message enforces 8/32 queue_full, hop_limit, pair_cap, and peer_muted" {
    if (comptime !tool_dispatch.session_message_supported or !intercom.supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var h = try TestHarness.init();
    defer h.deinit();

    var peer = try h.addPeer("peer-q", "/Users/example/repo", "auto", .idle, null);
    defer peer.withdraw(io, h.scope);

    var ctx: tool_dispatch.DispatchContext = .{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .permission_mode = .auto,
        .session_message = h.handleFor("sender-a"),
    };

    // Per-sender cap (8)
    for (0..intercom.max_sender_pending) |i| {
        const args = try alloc.print("{{\"action\":\"send\",\"to\":\"peer-q\",\"message\":\"m\",\"message_id\":\"s{d}\"}}", .{i});
        defer alloc.free(args);
        const res = try runCall(alloc, ctx, args);
        defer res.deinit(alloc);
        try std.testing.expect(res == .success);
    }
    const r_s9 = try runCall(alloc, ctx, "{\"action\":\"send\",\"to\":\"peer-q\",\"message\":\"m\",\"message_id\":\"s8\"}");
    defer r_s9.deinit(alloc);
    try std.testing.expect(r_s9 == .failure);
    try std.testing.expect(std.mem.find(u8, resultText(r_s9), "\"reason\":\"queue_full\"") != null);
    try std.testing.expect(std.mem.find(u8, resultText(r_s9), "\"retryable\":true") != null);

    // Total queue cap (32 across 4 senders)
    for (1..4) |s_idx| {
        var from_buf: [16]u8 = undefined;
        const from_id = std.mem.print(&from_buf, "other-{d}", .{s_idx}) catch unreachable;
        for (0..intercom.max_sender_pending) |m_idx| {
            var mid_buf: [intercom.msg_id_bytes]u8 = undefined;
            const mid = std.mem.print(&mid_buf, "{x:0>16}{x:0>16}", .{ s_idx, m_idx }) catch unreachable;
            try std.testing.expectEqual(intercom.EnqueueResult.queued, try intercom.spoolEnqueue(io, h.scope, .{
                .msg_id = mid,
                .source = .intercom,
                .from_id = from_id,
                .from_name = from_id,
                .from_mode = .auto,
                .to_id = "peer-q",
                .sent_ms = 1_000,
                .hop = 0,
                .host = "studio",
                .body = "fill",
            }, 1_000));
        }
    }
    ctx.session_message = h.handleFor("sender-fresh");
    const r_t33 = try runCall(alloc, ctx, "{\"action\":\"send\",\"to\":\"peer-q\",\"message\":\"m\",\"message_id\":\"t33\"}");
    defer r_t33.deinit(alloc);
    try std.testing.expect(r_t33 == .failure);
    try std.testing.expect(std.mem.find(u8, resultText(r_t33), "\"reason\":\"queue_full\"") != null);

    // hop_limit (> 16 on peer turn; 0 on user turn)
    h.guards = .{};
    try std.testing.expectEqual(@as(u8, 0), intercom.nextOutboundHop(&h.guards, false));
    h.guards.max_seen_hop = intercom.max_hop;
    try std.testing.expectEqual(@as(u8, intercom.max_hop + 1), intercom.nextOutboundHop(&h.guards, true));
    ctx.session_message_peer_turn = true;
    const r_hop = try runCall(alloc, ctx, "{\"action\":\"send\",\"to\":\"peer-q\",\"message\":\"m\",\"message_id\":\"hop\"}");
    defer r_hop.deinit(alloc);
    try std.testing.expect(r_hop == .failure);
    try std.testing.expect(std.mem.find(u8, resultText(r_hop), "\"reason\":\"hop_limit\"") != null);
    ctx.session_message_peer_turn = false;

    // pair_cap (12)
    h.guards = .{};
    for (0..intercom.max_pair_messages) |_| {
        try std.testing.expect(intercom.recordOutbound(&h.guards, "peer-q"));
    }
    ctx.session_message_peer_turn = true;
    const r_cap = try runCall(alloc, ctx, "{\"action\":\"send\",\"to\":\"peer-q\",\"message\":\"m\",\"message_id\":\"cap\"}");
    defer r_cap.deinit(alloc);
    try std.testing.expect(r_cap == .failure);
    try std.testing.expect(std.mem.find(u8, resultText(r_cap), "\"reason\":\"pair_cap\"") != null);
    ctx.session_message_peer_turn = false;

    // peer_muted
    h.guards = .{ .muted = true };
    const r_mute = try runCall(alloc, ctx, "{\"action\":\"send\",\"to\":\"peer-q\",\"message\":\"m\",\"message_id\":\"mute\"}");
    defer r_mute.deinit(alloc);
    try std.testing.expect(r_mute == .failure);
    try std.testing.expect(std.mem.find(u8, resultText(r_mute), "\"reason\":\"peer_muted\"") != null);

    // status without message_id caps at 20 most recent receipts
    for (0..25) |i| {
        var id_buf: [16]u8 = undefined;
        const mid = std.mem.print(&id_buf, "hist-{d}", .{i}) catch unreachable;
        var sp: [intercom.msg_id_bytes]u8 = undefined;
        _ = toSpoolMsgId("sender-fresh", "peer-q", mid, &sp);
        h.receipts.put(intercom.SentReceipt.init(mid, sp, "peer-q", @splat(0), .queued));
    }
    const r_all = try runCall(alloc, ctx, "{\"action\":\"status\"}");
    defer r_all.deinit(alloc);
    try std.testing.expect(r_all == .success);
    try std.testing.expect(std.mem.find(u8, resultText(r_all), "\"20 tracked messages.\"") != null);
    try std.testing.expect(std.mem.find(u8, resultText(r_all), "\"hist-24\"") != null);
    try std.testing.expect(std.mem.find(u8, resultText(r_all), "\"hist-4\"") == null);
}

test "session_message rejects bare self_id and flags bare handle shadowed by another peer id" {
    if (comptime !tool_dispatch.session_message_supported or !intercom.supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var h = try TestHarness.init();
    defer h.deinit();

    var victim = try h.addPeer("victim-session-1", "/Users/example/repo", "auto", .idle, null);
    defer victim.withdraw(io, h.scope);
    var hbuf: [intercom.max_handle_bytes]u8 = undefined;
    const victim_handle = intercom.formatHandle("victim-session-1", false, &hbuf).?;

    // Bare `self_id` matching another peer's handle must return not_found.
    const self_ctx: tool_dispatch.DispatchContext = .{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .permission_mode = .auto,
        .session_message = h.handleFor(victim_handle),
    };
    const self_args = try alloc.print("{{\"action\":\"send\",\"to\":\"{s}\",\"message\":\"hi\"}}", .{victim_handle});
    defer alloc.free(self_args);
    const r_self = try runCall(alloc, self_ctx, self_args);
    defer r_self.deinit(alloc);
    try std.testing.expect(r_self == .failure);
    try std.testing.expect(std.mem.find(u8, resultText(r_self), "\"status\":\"not_found\"") != null);

    // Another peer whose raw id equals victim's bare handle makes bare lookup ambiguous.
    var shadow = try h.addPeer(victim_handle, "/Users/example/repo", "auto", .idle, null);
    defer shadow.withdraw(io, h.scope);
    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .permission_mode = .auto,
        .session_message = h.handleFor("caller-1"),
    };
    const r_amb = try runCall(alloc, ctx, self_args);
    defer r_amb.deinit(alloc);
    try std.testing.expect(r_amb == .failure);
    try std.testing.expect(std.mem.find(u8, resultText(r_amb), "\"status\":\"ambiguous\"") != null);

    // Explicit `@` prefix still resolves strictly by handle to victim.
    const at_args = try alloc.print("{{\"action\":\"send\",\"to\":\"@{s}\",\"message\":\"hi\"}}", .{victim_handle});
    defer alloc.free(at_args);
    const r_at = try runCall(alloc, ctx, at_args);
    defer r_at.deinit(alloc);
    try std.testing.expect(r_at == .success);
    try std.testing.expect(intercom.hasPendingMail(io, h.scope, "victim-session-1"));
    try std.testing.expect(!intercom.hasPendingMail(io, h.scope, victim_handle));
}

test "session_message scopes spool_msg_id by sender, checks duplicate payload, rings doorbell on wake, and gates on close_latch" {
    if (comptime !tool_dispatch.session_message_supported or !intercom.supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var h = try TestHarness.init();
    defer h.deinit();

    var long_scope: [90]u8 = @splat('s');
    long_scope[0] = '/';
    var peer_db = try intercom.Doorbell.bind(io, h.scope, &long_scope, null);
    defer peer_db.close(io);

    var peer = try h.addPeerWithDoorbell("peer-wake", "/Users/example/repo", "auto", .idle, null, peer_db.path());
    defer peer.withdraw(io, h.scope);

    var ctx: tool_dispatch.DispatchContext = .{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .permission_mode = .auto,
        .session_message = h.handleFor("sender-1"),
    };

    // wake=false skips ringing doorbell; wake=true rings doorbell.
    const r_quiet = try runCall(alloc, ctx, "{\"action\":\"send\",\"to\":\"peer-wake\",\"message\":\"quiet\",\"message_id\":\"shared-1\",\"wake\":false}");
    defer r_quiet.deinit(alloc);
    try std.testing.expect(r_quiet == .success);
    try std.testing.expect(!peer_db.drain());

    const r_loud = try runCall(alloc, ctx, "{\"action\":\"send\",\"to\":\"peer-wake\",\"message\":\"loud\",\"message_id\":\"0123456789abcdef0123456789abcdef\",\"wake\":true}");
    defer r_loud.deinit(alloc);
    try std.testing.expect(r_loud == .success);
    try std.testing.expect(peer_db.drain());

    // A second sender reusing the same explicit and 32-hex message_ids does not collide.
    ctx.session_message = h.handleFor("sender-2");
    h.receipts = .{};
    const r_s2_a = try runCall(alloc, ctx, "{\"action\":\"send\",\"to\":\"peer-wake\",\"message\":\"from-2\",\"message_id\":\"shared-1\"}");
    defer r_s2_a.deinit(alloc);
    try std.testing.expect(r_s2_a == .success);
    try std.testing.expect(std.mem.find(u8, resultText(r_s2_a), "\"deduplicated\":true") == null);

    const r_s2_b = try runCall(alloc, ctx, "{\"action\":\"send\",\"to\":\"peer-wake\",\"message\":\"from-2-hex\",\"message_id\":\"0123456789abcdef0123456789abcdef\"}");
    defer r_s2_b.deinit(alloc);
    try std.testing.expect(r_s2_b == .success);
    try std.testing.expect(std.mem.find(u8, resultText(r_s2_b), "\"deduplicated\":true") == null);

    // After receipt-cache eviction, a changed body with the same message_id returns idempotency_conflict without poisoning the cache.
    ctx.session_message = h.handleFor("sender-1");
    h.receipts = .{};
    const r_conflict = try runCall(alloc, ctx, "{\"action\":\"send\",\"to\":\"peer-wake\",\"message\":\"tampered\",\"message_id\":\"shared-1\"}");
    defer r_conflict.deinit(alloc);
    try std.testing.expect(r_conflict == .failure);
    try std.testing.expect(std.mem.find(u8, resultText(r_conflict), "\"reason\":\"idempotency_conflict\"") != null);
    try std.testing.expect(h.receipts.peek("shared-1") == null);

    const r_same = try runCall(alloc, ctx, "{\"action\":\"send\",\"to\":\"peer-wake\",\"message\":\"quiet\",\"message_id\":\"shared-1\",\"wake\":false}");
    defer r_same.deinit(alloc);
    try std.testing.expect(r_same == .success);
    try std.testing.expect(std.mem.find(u8, resultText(r_same), "\"deduplicated\":true") != null);

    // close_latch blocks new sends immediately.
    close_latch.close();
    defer close_latch.resetForTest();
    const r_closed = try runCall(alloc, ctx, "{\"action\":\"send\",\"to\":\"peer-wake\",\"message\":\"late\",\"message_id\":\"late-1\"}");
    defer r_closed.deinit(alloc);
    try std.testing.expect(r_closed == .failure);
    try std.testing.expectEqualStrings(tool_dispatch.session_message_unavailable_message, resultText(r_closed));
}

test "session_message status reports queued receipt as held while target offer is on hold" {
    if (comptime !tool_dispatch.session_message_supported or !intercom.supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var h = try TestHarness.init();
    defer h.deinit();

    var peer_hold = try h.addPeer("peer-hold", "/Users/example/repo", "auto", .working, null);
    defer peer_hold.withdraw(io, h.scope);
    var peer_free = try h.addPeer("peer-free", "/Users/example/repo", "auto", .working, null);
    defer peer_free.withdraw(io, h.scope);

    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .permission_mode = .auto,
        .session_message = h.handleFor("self-status"),
    };

    const s_hold = try runCall(alloc, ctx, "{\"action\":\"send\",\"to\":\"peer-hold\",\"message\":\"hi\",\"message_id\":\"req-hold\"}");
    defer s_hold.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, resultText(s_hold), "\"status\":\"queued\"") != null);

    const s_free = try runCall(alloc, ctx, "{\"action\":\"send\",\"to\":\"peer-free\",\"message\":\"hi\",\"message_id\":\"req-free\"}");
    defer s_free.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, resultText(s_free), "\"status\":\"queued\"") != null);

    try peer_hold.write(io, h.scope, .{
        .id = "peer-hold",
        .title = "peer",
        .folder = "/Users/example/repo",
        .mode = "auto",
        .state = .working,
        .activity_ms = 2_000,
        .pid = 4242,
        .started_ms = 500,
        .host = h.host,
        .blocked = .hold,
    });

    const st_hold = try runCall(alloc, ctx, "{\"action\":\"status\",\"message_id\":\"req-hold\"}");
    defer st_hold.deinit(alloc);
    try std.testing.expect(st_hold == .success);
    try std.testing.expect(std.mem.find(u8, resultText(st_hold), "\"status\":\"held\"") != null);
    try std.testing.expect(std.mem.find(u8, resultText(st_hold), "Message is held while the target session is on hold.") != null);

    const st_free = try runCall(alloc, ctx, "{\"action\":\"status\",\"message_id\":\"req-free\"}");
    defer st_free.deinit(alloc);
    try std.testing.expect(st_free == .success);
    try std.testing.expect(std.mem.find(u8, resultText(st_free), "\"status\":\"queued\"") != null);

    const st_list = try runCall(alloc, ctx, "{\"action\":\"status\"}");
    defer st_list.deinit(alloc);
    try std.testing.expect(st_list == .success);
    try std.testing.expect(std.mem.find(u8, resultText(st_list), "\"message_id\":\"req-hold\",\"status\":\"held\"") != null);
    try std.testing.expect(std.mem.find(u8, resultText(st_list), "\"message_id\":\"req-free\",\"status\":\"queued\"") != null);

    try peer_hold.write(io, h.scope, .{
        .id = "peer-hold",
        .title = "peer",
        .folder = "/Users/example/repo",
        .mode = "auto",
        .state = .working,
        .activity_ms = 3_000,
        .pid = 4242,
        .started_ms = 500,
        .host = h.host,
        .blocked = null,
    });

    const st_resumed = try runCall(alloc, ctx, "{\"action\":\"status\",\"message_id\":\"req-hold\"}");
    defer st_resumed.deinit(alloc);
    try std.testing.expect(st_resumed == .success);
    try std.testing.expect(std.mem.find(u8, resultText(st_resumed), "\"status\":\"queued\"") != null);
}

test "inspectTarget classifies same_workspace_same_class, cross_workspace, cross_class, and unknown" {
    if (comptime !tool_dispatch.session_message_supported or !intercom.supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var h = try TestHarness.init();
    defer h.deinit();

    var same_peer = try h.addPeer("same-peer", "/Users/example/repo", "ask", .idle, null);
    defer same_peer.withdraw(io, h.scope);
    var other_ws = try h.addPeer("other-ws", "/Users/example/other", "auto", .idle, null);
    defer other_ws.withdraw(io, h.scope);
    var full_peer = try h.addPeer("full-peer", "/Users/example/repo", "full-access", .idle, null);
    defer full_peer.withdraw(io, h.scope);

    const host = h.hostFor("self-1");
    const collides = intercom.sameBaseHandle("same-peer", "other-ws") or intercom.sameBaseHandle("same-peer", "full-peer");
    var hbuf: [intercom.max_handle_bytes]u8 = undefined;
    const same_handle = intercom.formatHandle("same-peer", collides, &hbuf).?;

    const r_same = inspectTarget(io, alloc, host, "same-peer", "auto");
    try std.testing.expectEqual(tool_dispatch.SessionMessageTargetScope.same_workspace_same_class, r_same.scope);
    try std.testing.expectEqualStrings(same_handle, r_same.handle());
    try std.testing.expectEqualStrings("same-peer", r_same.id());
    try std.testing.expectEqual(@as(i64, 500), r_same.started_ms);

    var at_buf: [intercom.max_handle_bytes + 1]u8 = undefined;
    const at_handle = std.mem.print(&at_buf, "@{s}", .{same_handle}) catch unreachable;
    const r_at = inspectTarget(io, alloc, host, at_handle, "auto");
    try std.testing.expectEqual(tool_dispatch.SessionMessageTargetScope.same_workspace_same_class, r_at.scope);
    try std.testing.expectEqualStrings(same_handle, r_at.handle());

    const r_ws = inspectTarget(io, alloc, host, "other-ws", "auto");
    try std.testing.expectEqual(tool_dispatch.SessionMessageTargetScope.cross_workspace, r_ws.scope);

    const r_class = inspectTarget(io, alloc, host, "full-peer", "auto");
    try std.testing.expectEqual(tool_dispatch.SessionMessageTargetScope.cross_class, r_class.scope);

    const r_full_same = inspectTarget(io, alloc, host, "full-peer", "full-access");
    try std.testing.expectEqual(tool_dispatch.SessionMessageTargetScope.same_workspace_same_class, r_full_same.scope);

    const r_full_cross = inspectTarget(io, alloc, host, "same-peer", "full-access");
    try std.testing.expectEqual(tool_dispatch.SessionMessageTargetScope.cross_class, r_full_cross.scope);

    const r_yolo = inspectTarget(io, alloc, host, "full-peer", "yolo");
    try std.testing.expectEqual(tool_dispatch.SessionMessageTargetScope.unknown, r_yolo.scope);

    const long_id: [65]u8 = @splat('a');
    var long_peer = try h.addPeer(&long_id, "/Users/example/repo", "auto", .idle, null);
    defer long_peer.withdraw(io, h.scope);
    const r_long = inspectTarget(io, alloc, host, &long_id, "auto");
    try std.testing.expectEqual(tool_dispatch.SessionMessageTargetScope.same_workspace_same_class, r_long.scope);
    try std.testing.expectEqualStrings(&long_id, r_long.id());

    const max_id: [128]u8 = @splat('b');
    var max_peer = try h.addPeer(&max_id, "/Users/example/repo", "auto", .idle, null);
    defer max_peer.withdraw(io, h.scope);
    const r_max = inspectTarget(io, alloc, host, &max_id, "auto");
    try std.testing.expectEqual(tool_dispatch.SessionMessageTargetScope.same_workspace_same_class, r_max.scope);
    try std.testing.expectEqualStrings(&max_id, r_max.id());

    for ([_][]const u8{ "", "cli", "self-1", "missing-peer" }) |bad_target| {
        const r_unk = inspectTarget(io, alloc, host, bad_target, "auto");
        try std.testing.expectEqual(tool_dispatch.SessionMessageTargetScope.unknown, r_unk.scope);
        try std.testing.expectEqualStrings("", r_unk.handle());
    }

    const r_bad_mode = inspectTarget(io, alloc, host, "same-peer", "unknown-mode");
    try std.testing.expectEqual(tool_dispatch.SessionMessageTargetScope.unknown, r_bad_mode.scope);
}

test "session_message send enforces TOCTOU pin, rejects cli target, and rolls back outbound watch on queue_full" {
    if (comptime !tool_dispatch.session_message_supported or !intercom.supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var h = try TestHarness.init();
    defer h.deinit();

    var peer = try h.addPeer("peer-pin", "/Users/example/repo", "auto", .working, null);
    defer peer.withdraw(io, h.scope);
    var cli_peer = try h.addPeer("cli", "/Users/example/repo", "auto", .idle, null);
    defer cli_peer.withdraw(io, h.scope);

    const inspected = inspectTarget(io, alloc, h.hostFor("sender-pin"), "peer-pin", "auto");
    const pin = tool_dispatch.SessionMessagePin.fromInfo(inspected);

    var ctx: tool_dispatch.DispatchContext = .{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .permission_mode = .auto,
        .session_message = h.handleFor("sender-pin"),
    };

    const r_cli = try runCall(alloc, ctx, "{\"action\":\"send\",\"to\":\"cli\",\"message\":\"hi\"}");
    defer r_cli.deinit(alloc);
    try std.testing.expect(r_cli == .failure);
    try std.testing.expect(std.mem.find(u8, resultText(r_cli), "\"status\":\"not_found\"") != null);

    var bad_start = pin;
    bad_start.started_ms = 999;
    ctx.session_message_pin = bad_start;
    const r_start = try runCall(alloc, ctx, "{\"action\":\"send\",\"to\":\"peer-pin\",\"message\":\"hi\",\"message_id\":\"p1\"}");
    defer r_start.deinit(alloc);
    try std.testing.expect(r_start == .failure);
    try std.testing.expect(std.mem.find(u8, resultText(r_start), "\"reason\":\"idempotency_conflict\"") != null);
    try std.testing.expect(std.mem.find(u8, resultText(r_start), "\"retryable\":true") != null);
    try std.testing.expect(!intercom.hasPendingMail(io, h.scope, "peer-pin"));

    try peer.write(io, h.scope, .{
        .id = "peer-pin",
        .title = "peer",
        .folder = "/Users/example/repo",
        .mode = "full-access",
        .state = .working,
        .activity_ms = 2_000,
        .pid = 4242,
        .started_ms = 500,
        .host = h.host,
    });
    ctx.session_message_pin = pin;
    const r_mode = try runCall(alloc, ctx, "{\"action\":\"send\",\"to\":\"peer-pin\",\"message\":\"hi\",\"message_id\":\"p2\"}");
    defer r_mode.deinit(alloc);
    try std.testing.expect(r_mode == .failure);
    try std.testing.expect(std.mem.find(u8, resultText(r_mode), "\"reason\":\"idempotency_conflict\"") != null);
    try std.testing.expect(!intercom.hasPendingMail(io, h.scope, "peer-pin"));

    try peer.write(io, h.scope, .{
        .id = "peer-pin",
        .title = "peer",
        .folder = "/Users/example/other",
        .mode = "auto",
        .state = .working,
        .activity_ms = 3_000,
        .pid = 4242,
        .started_ms = 500,
        .host = h.host,
    });
    const r_folder = try runCall(alloc, ctx, "{\"action\":\"send\",\"to\":\"peer-pin\",\"message\":\"hi\",\"message_id\":\"p3\"}");
    defer r_folder.deinit(alloc);
    try std.testing.expect(r_folder == .failure);
    try std.testing.expect(!intercom.hasPendingMail(io, h.scope, "peer-pin"));

    try peer.write(io, h.scope, .{
        .id = "peer-pin",
        .title = "peer",
        .folder = "/Users/example/repo",
        .mode = "auto",
        .state = .working,
        .activity_ms = 4_000,
        .pid = 4242,
        .started_ms = 500,
        .host = h.host,
    });
    const r_ok = try runCall(alloc, ctx, "{\"action\":\"send\",\"to\":\"peer-pin\",\"message\":\"hi\",\"message_id\":\"p4\",\"notify_when_idle\":true}");
    defer r_ok.deinit(alloc);
    try std.testing.expect(r_ok == .success);
    try std.testing.expectEqual(@as(usize, 1), h.watch_records);
    try std.testing.expectEqual(@as(usize, 0), h.watch_removes);

    for (1..intercom.max_sender_pending) |i| {
        var mid_buf: [intercom.msg_id_bytes]u8 = undefined;
        const mid = std.mem.print(&mid_buf, "{x:0>32}", .{i}) catch unreachable;
        try std.testing.expectEqual(intercom.EnqueueResult.queued, try intercom.spoolEnqueue(io, h.scope, .{
            .msg_id = mid,
            .source = .intercom,
            .from_id = "sender-pin",
            .from_name = "sender-pin",
            .from_mode = .auto,
            .to_id = "peer-pin",
            .sent_ms = 1_000 + @as(i64, @intCast(i)),
            .hop = 0,
            .host = "studio",
            .body = "fill",
        }, 1_000 + @as(i64, @intCast(i))));
    }
    const r_full = try runCall(alloc, ctx, "{\"action\":\"send\",\"to\":\"peer-pin\",\"message\":\"hi\",\"message_id\":\"p5\",\"notify_when_idle\":true}");
    defer r_full.deinit(alloc);
    try std.testing.expect(r_full == .failure);
    try std.testing.expect(std.mem.find(u8, resultText(r_full), "\"reason\":\"queue_full\"") != null);
    try std.testing.expectEqual(@as(usize, 2), h.watch_records);
    try std.testing.expectEqual(@as(usize, 1), h.watch_removes);
}

test "session_message send emits user_intent only for same-workspace auto hop-0 and retries without it on MessageTooLarge" {
    if (comptime !tool_dispatch.session_message_supported or !intercom.supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    const Case = struct {
        mode: @FieldType(tool_dispatch.DispatchContext, "permission_mode") = .auto,
        target_mode: []const u8 = "auto",
        target_folder: []const u8 = "/Users/example/repo",
        peer_turn: bool = false,
        started_ms: i64 = 777,
        expect_emitted: bool,
    };
    const cases = [_]Case{
        .{ .expect_emitted = true },
        .{ .mode = .ask, .expect_emitted = false },
        .{ .mode = .yolo, .target_mode = "full-access", .expect_emitted = false },
        .{ .mode = .yolo, .expect_emitted = false },
        .{ .target_mode = "ask", .expect_emitted = false },
        .{ .target_folder = "/Users/example/other", .expect_emitted = false },
        .{ .peer_turn = true, .expect_emitted = false },
        .{ .started_ms = 0, .expect_emitted = false },
    };
    const intent = "current_request: deploy landing page\n";
    for (cases, 0..) |c, i| {
        var h = try TestHarness.init();
        defer h.deinit();
        h.started_ms = c.started_ms;
        var peer = try h.addPeer("peer-target", c.target_folder, c.target_mode, .idle, null);
        defer peer.withdraw(io, h.scope);

        const ctx: tool_dispatch.DispatchContext = .{
            .allocator = alloc,
            .scratch_allocator = alloc,
            .permission_mode = c.mode,
            .session_message = h.handleFor("self-1"),
            .session_message_peer_turn = c.peer_turn,
            .session_message_user_intent = intent,
        };
        const args = try alloc.print("{{\"action\":\"send\",\"to\":\"peer-target\",\"message\":\"hi\",\"message_id\":\"i{d}\"}}", .{i});
        defer alloc.free(args);
        const res = try runCall(alloc, ctx, args);
        defer res.deinit(alloc);
        try std.testing.expect(res == .success);
        try std.testing.expect(std.mem.find(u8, resultText(res), "\"status\":\"queued\"") != null);

        var drain = intercom.DrainSession.open(io, h.scope, "peer-target") orelse return error.TestUnexpectedResult;
        defer drain.close(io);
        var pending: [intercom.max_scan_entries]intercom.PendingEntry = undefined;
        try std.testing.expectEqual(@as(usize, 1), drain.listPending(io, &pending));
        var arena: std.heap.ArenaAllocator = .init(alloc);
        defer arena.deinit();
        const msg = drain.readMessage(arena.allocator(), io, &pending[0]).ok;
        if (c.expect_emitted) {
            try std.testing.expectEqualStrings(intent, msg.user_intent orelse return error.TestUnexpectedResult);
            try std.testing.expectEqual(@as(?i64, c.started_ms), msg.from_started_ms);
        } else {
            try std.testing.expectEqual(@as(?[]const u8, null), msg.user_intent);
            try std.testing.expectEqual(@as(?i64, null), msg.from_started_ms);
        }
    }

    var h = try TestHarness.init();
    defer h.deinit();
    h.started_ms = 777;
    var peer = try h.addPeer("peer-target", "/Users/example/repo", "auto", .idle, null);
    defer peer.withdraw(io, h.scope);
    const long_intent: [2048]u8 = @splat('u');
    const body = try alloc.alloc(u8, intercom.max_message_bytes - 1024);
    defer alloc.free(body);
    @memset(body, 'x');
    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .permission_mode = .auto,
        .session_message = h.handleFor("self-1"),
        .session_message_user_intent = &long_intent,
    };
    const args = try alloc.print("{{\"action\":\"send\",\"to\":\"peer-target\",\"message\":\"{s}\",\"message_id\":\"big-1\"}}", .{body});
    defer alloc.free(args);
    const res = try runCall(alloc, ctx, args);
    defer res.deinit(alloc);
    try std.testing.expect(res == .success);
    try std.testing.expect(std.mem.find(u8, resultText(res), "\"status\":\"queued\"") != null);

    var drain = intercom.DrainSession.open(io, h.scope, "peer-target") orelse return error.TestUnexpectedResult;
    defer drain.close(io);
    var pending: [intercom.max_scan_entries]intercom.PendingEntry = undefined;
    try std.testing.expectEqual(@as(usize, 1), drain.listPending(io, &pending));
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const msg = drain.readMessage(arena.allocator(), io, &pending[0]).ok;
    try std.testing.expectEqual(body.len, msg.body.len);
    try std.testing.expectEqual(@as(?[]const u8, null), msg.user_intent);
    try std.testing.expectEqual(@as(?i64, null), msg.from_started_ms);
}

test "session_message lists usable titles and resolves sends by title before handle" {
    if (comptime !tool_dispatch.session_message_supported or !intercom.supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var h = try TestHarness.init();
    defer h.deinit();

    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = alloc,
        .scratch_allocator = alloc,
        .permission_mode = .auto,
        .session_message = h.handleFor("self-1"),
    };

    var untitled = try h.addPeerWithTitle("peer-untitled", "Untitled session");
    defer untitled.withdraw(io, h.scope);
    var empty_title = try h.addPeerWithTitle("peer-empty", "");
    defer empty_title.withdraw(io, h.scope);

    // Untitled peers omit `title` in list output and still resolve by `@<handle>`.
    {
        const res = try runCall(alloc, ctx, "{\"action\":\"list\"}");
        defer res.deinit(alloc);
        try std.testing.expect(res == .success);
        try std.testing.expect(std.mem.find(u8, resultText(res), "\"title\"") == null);

        var hbuf: [intercom.max_handle_bytes]u8 = undefined;
        const handle = intercom.formatHandle("peer-untitled", intercom.sameBaseHandle("peer-untitled", "peer-empty"), &hbuf).?;
        const args = try alloc.print("{{\"action\":\"send\",\"to\":\"@{s}\",\"message\":\"hi\",\"message_id\":\"m-untitled\"}}", .{handle});
        defer alloc.free(args);
        const send_res = try runCall(alloc, ctx, args);
        defer send_res.deinit(alloc);
        try std.testing.expect(send_res == .success);
        try std.testing.expect(intercom.hasPendingMail(io, h.scope, "peer-untitled"));
    }

    var backend = try h.addPeerWithTitle("peer-backend", "backend");
    defer backend.withdraw(io, h.scope);
    var release = try h.addPeerWithTitle("peer-release", "Release Notes");
    defer release.withdraw(io, h.scope);

    // Titled peers include `title` in list output and resolve via `@backend` and `@"Release Notes"`.
    {
        const res = try runCall(alloc, ctx, "{\"action\":\"list\"}");
        defer res.deinit(alloc);
        try std.testing.expect(res == .success);
        const body = resultText(res);
        try std.testing.expect(std.mem.find(u8, body, "\"title\":\"backend\"") != null);
        try std.testing.expect(std.mem.find(u8, body, "\"title\":\"Release Notes\"") != null);

        const r_backend = try runCall(alloc, ctx, "{\"action\":\"send\",\"to\":\"@backend\",\"message\":\"hi\",\"message_id\":\"m-backend\"}");
        defer r_backend.deinit(alloc);
        try std.testing.expect(r_backend == .success);
        try std.testing.expect(intercom.hasPendingMail(io, h.scope, "peer-backend"));

        const r_release = try runCall(alloc, ctx, "{\"action\":\"send\",\"to\":\"@\\\"Release Notes\\\"\",\"message\":\"hi\",\"message_id\":\"m-release\"}");
        defer r_release.deinit(alloc);
        try std.testing.expect(r_release == .success);
        try std.testing.expect(intercom.hasPendingMail(io, h.scope, "peer-release"));
    }

    // Two live peers sharing a title fail closed with `ambiguous`.
    var dup_backend = try h.addPeerWithTitle("peer-backend-2", "backend");
    defer dup_backend.withdraw(io, h.scope);
    {
        const r_amb = try runCall(alloc, ctx, "{\"action\":\"send\",\"to\":\"@backend\",\"message\":\"hi\",\"message_id\":\"m-amb\"}");
        defer r_amb.deinit(alloc);
        try std.testing.expect(r_amb == .failure);
        try std.testing.expect(std.mem.find(u8, resultText(r_amb), "\"status\":\"ambiguous\"") != null);
    }
}
