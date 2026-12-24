//! Intercom discovery in the terminal app: while `experimental.walkie_talkie` is
//! on, each open instance chat (never a subagent) is offered under
//! `<fx home>/intercom/v2/<scope>/<id>.<nonce16>.{lock,json}` after the first
//! frame (`tests/tla/intercom/IntercomDiscovery.tla`).
//!
//! Steady-state `sync` ticks perform zero heap allocations: active offers live
//! in a lazily allocated `*[max_chats]OfferSlot` slab, each slot tracks a
//! `RecordState` dirty bit and per-chat retry timestamp on `awakeMilliTimestamp`,
//! and `Offer.write` encodes into a fixed stack buffer. `CloseSnapshot` keeps
//! the `<id>.<nonce16>` stems behind a leaf mutex so `removeFilesForClose`
//! unlinks only this launch's files on signal/hang-up without allocating.

const std = @import("std");
const builtin = @import("builtin");
const agents = @import("../agents/agents.zig");
const agent_mentions = @import("../agent_mentions/agent_mentions.zig");
const loop_wake = @import("../agent/loop_wake.zig");
const experiment_build = @import("../config/experiment_build.zig");
const experiments = @import("../config/experiments.zig");
const host_target = @import("../hosts/target.zig");
const intercom = @import("../intercom/intercom.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const app_mcp_runtime = @import("app_mcp_runtime.zig");
const app_session_message_tool = @import("app_session_message_tool.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const hooks_trust = @import("../hooks_host/hooks_host.zig").trust;
const approval_prompt = @import("../permissions/approval_prompt.zig");
const submission_state = @import("../session/submission_state.zig");
const agent_frame = @import("../shared/agent_frame.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

pub const supported = intercom.supported;

/// Retry interval (awake clock) after a busy lock, write error, or failed open.
const retry_after_ms = 1000;
const max_folder_backoff_ms = 30_000;
const inbox_poll_interval_ms = 2_000;
const inbox_sweep_interval_ms = 60_000;
const peer_probe_interval_ms = 1_000;
const max_write_backoff_ms = 60_000;
const max_chats = agents.max_instances;
const invalid_fd: std.posix.fd_t = if (@typeInfo(std.posix.fd_t) == .int) -1 else @ptrFromInt(std.math.maxInt(usize));

/// One live peer chat captured by an asynchronous read-only Intercom scan.
/// Every slice borrows `State.peer_snapshot`'s arena until the next snapshot
/// replaces it or `withdrawAll` runs on the main loop.
const PeerEntry = struct {
    id: []const u8,
    handle: []const u8,
    folder: []const u8,
    host: []const u8,
    mode: []const u8,
    state_label: []const u8,
    title: []const u8,
    activity_ms: i64,
};

const PeerSnapshot = struct {
    arena: std.heap.ArenaAllocator,
    entries: []const PeerEntry = &.{},

    fn deinit(self: *PeerSnapshot) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

const PeerScanJob = struct {
    alloc: Allocator,
    scope_dir: std.Io.Dir,
    host_buf: [intercom.max_host_bytes]u8 = undefined,
    host_len: usize = 0,
    self_id_buf: [intercom.max_id_bytes]u8 = undefined,
    self_id_len: usize = 0,
    generation: u64,
    snapshot: ?PeerSnapshot = null,
    done: std.atomic.Value(bool) = .init(false),
    future: ?std.Io.Future(void) = null,

    fn create(alloc: Allocator, scope_dir: std.Io.Dir, host: []const u8, self_id: ?[]const u8, generation: u64) Allocator.Error!*PeerScanJob {
        const job = try alloc.create(PeerScanJob);
        job.* = .{
            .alloc = alloc,
            .scope_dir = scope_dir,
            .generation = generation,
        };
        const h_len = @min(host.len, job.host_buf.len);
        @memcpy(job.host_buf[0..h_len], host[0..h_len]);
        job.host_len = h_len;
        if (self_id) |own| {
            if (own.len <= job.self_id_buf.len) {
                @memcpy(job.self_id_buf[0..own.len], own);
                job.self_id_len = own.len;
            }
        }
        return job;
    }

    fn run(self: *PeerScanJob) void {
        defer {
            self.done.store(true, .seq_cst);
            loop_wake.notify();
        }
        if (isCloseLatched()) return;
        const io = io_mod.getIo();
        // Open an independent directory descriptor so this scan never shares
        // `State.dirs.scope`'s iteration offset with main-loop inbox scans.
        var scan_dir = self.scope_dir.openDir(io, ".", .{ .iterate = true }) catch |err| {
            debug_trace.logf("intercom", "event=peer_scan_open_failed gen={d} err={s}", .{ self.generation, @errorName(err) });
            return;
        };
        defer scan_dir.close(io);
        const self_id: ?[]const u8 = if (self.self_id_len > 0) self.self_id_buf[0..self.self_id_len] else null;
        const host = self.host_buf[0..self.host_len];
        var scanned = intercom.scan(self.alloc, io, scan_dir, .{
            .self_id = self_id,
            .host = host,
            .prune_stale = false,
        }) catch |err| {
            debug_trace.logf("intercom", "event=peer_scan_failed gen={d} err={s}", .{ self.generation, @errorName(err) });
            return;
        };
        defer scanned.deinit();
        self.snapshot = buildPeerSnapshot(self.alloc, scanned.found, self_id) catch |err| {
            debug_trace.logf("intercom", "event=peer_scan_copy_failed gen={d} err={s}", .{ self.generation, @errorName(err) });
            return;
        };
    }

    fn destroy(self: *PeerScanJob) void {
        const alloc = self.alloc;
        if (self.snapshot) |*snap| snap.deinit();
        alloc.destroy(self);
    }
};

const max_held_entries = intercom.max_total_pending;
const max_preview_bytes: usize = 256;

/// Whether `agent` may use `session_message`: only open top-level TUI
/// instances with intercom enabled; never subagents or a closed first instance.
pub fn agentRunsSessionMessage(intercom_enabled: bool, role: agents.Role, is_first_instance: bool, first_open: bool) bool {
    return intercom_enabled and role == .instance and (!is_first_instance or first_open);
}

/// Owned by this runtime; `App.intercom` holds it (compiled to `void` when
/// `!experiment_build.native or !supported`).
pub const State = struct {
    /// Strict leaf mutex guarding cross-thread reads/writes from
    /// `session_message` worker calls (`enabled`, `slots`, `scope_buf`,
    /// `host_buf`, `OfferSlot.guards`, `OfferSlot.receipts`). Never held across
    /// syscalls, `App` callbacks, or `WorkerRuntime` locks.
    guard_mutex: std.Io.Mutex = .init,
    /// Allocator recorded by the owning `App` so lazy `guards`/`receipts`
    /// allocated from a worker thread share `resetSlot`'s allocator.
    alloc: ?Allocator = null,
    /// `experimental.walkie_talkie`, read once at startup.
    enabled: bool = false,
    /// Leaf lock guarding cross-thread reads of `enabled`, `dirs`, and `host_*`
    /// by worker-thread context-entry peer probes (`probePeerMentions`).
    probe_mutex: std.Io.Mutex = .init,
    dirs: ?intercom.ScopeDirs = null,
    doorbell: ?intercom.Doorbell = null,
    doorbell_attempted: bool = false,
    /// Forces the next `sync` pass to scan every active inbox regardless of
    /// poll interval or cached stamp (set at startup and on `Ctrl+Z` resume).
    force_drain_all: bool = true,
    scope_path_buf: [intercom.max_doorbell_bytes + 1]u8 = undefined,
    scope_path_len: u8 = 0,
    scope_path_overflow: bool = false,
    folder_retry_at_ms: i64 = 0,
    folder_backoff_ms: i64 = retry_after_ms,
    scope_stamp: ?intercom.DirStamp = null,
    peer_probe_next_ms: i64 = 0,
    /// Last workspace root rejected by `intercom.validFolder`, so invalid paths
    /// (e.g. containing control characters) are skipped until the folder changes.
    invalid_folder_hash: ?u64 = null,
    invalid_folder_len: usize = 0,
    host_buf: [intercom.max_host_bytes]u8 = undefined,
    host_len: usize = 0,
    scope_buf: [intercom.max_scope_bytes]u8 = undefined,
    scope_len: usize = 0,
    started_ms: i64 = 0,
    /// Monotonic sequence for host-owned `peer_message` `ApprovalPrompt` IDs.
    peer_prompt_seq: u64 = 0,
    /// Lazily allocated on the first offered chat; freed in `withdrawAll`.
    slots: ?*[max_chats]OfferSlot = null,
    /// Generation-tagged async read-only peer scan for the `@` mention picker.
    peer_scan_generation: u64 = 0,
    peer_scan_started_count: usize = 0,
    peer_scan_at_offset: ?usize = null,
    peer_scan_pending: bool = false,
    peer_scan_pending_self_id_buf: [intercom.max_id_bytes]u8 = undefined,
    peer_scan_pending_self_id_len: u8 = 0,
    peer_scan_job: ?*PeerScanJob = null,
    peer_snapshot: ?PeerSnapshot = null,
    peer_snapshot_generation: u64 = 0,

    pub fn isEnabled(self: *State) bool {
        const io = io_mod.getIo();
        self.guard_mutex.lockUncancelable(io);
        defer self.guard_mutex.unlock(io);
        return self.enabled;
    }

    fn host(self: *const State) []const u8 {
        return self.host_buf[0..self.host_len];
    }

    /// Whether an in-flight async peer scan finished and awaits collection.
    /// Read after `loop_wake.arm` so a completion right before arming never
    /// waits for an idle poll timeout.
    pub fn peerScanReady(self: *const State) bool {
        const job = self.peer_scan_job orelse return false;
        return job.done.load(.seq_cst);
    }

    fn pendingSelfId(self: *const State) ?[]const u8 {
        return if (self.peer_scan_pending_self_id_len > 0)
            self.peer_scan_pending_self_id_buf[0..self.peer_scan_pending_self_id_len]
        else
            null;
    }

    fn setPendingSelfId(self: *State, self_id: ?[]const u8) void {
        if (self_id) |own| {
            if (own.len > 0 and own.len <= self.peer_scan_pending_self_id_buf.len) {
                @memcpy(self.peer_scan_pending_self_id_buf[0..own.len], own);
                self.peer_scan_pending_self_id_len = @intCast(own.len);
                return;
            }
        }
        self.peer_scan_pending_self_id_len = 0;
    }

    fn deinitPeerScan(self: *State) void {
        self.peer_scan_at_offset = null;
        self.peer_scan_pending = false;
        self.peer_scan_generation +%= 1;
        if (self.peer_scan_job) |job| {
            if (job.future) |*future| future.await(io_mod.getIo());
            job.destroy();
            self.peer_scan_job = null;
        }
        if (self.peer_snapshot) |*snap| {
            snap.deinit();
            self.peer_snapshot = null;
        }
    }
};

const HeldItem = struct {
    entry: intercom.PendingEntry,
    reason: intercom.HoldReason,
    sender_started_ms: ?i64 = null,
    sender_class: ?intercom.PeerClass = null,
    recipient_class: ?intercom.PeerClass = null,
    from_mode_buf: [16]u8 = undefined,
    from_mode_len: u8 = 0,
    is_cli: bool = false,

    fn msgId(self: *const HeldItem) []const u8 {
        return &self.entry.parsed.msg_id;
    }

    fn fromMode(self: *const HeldItem) []const u8 {
        return self.from_mode_buf[0..@min(@as(usize, self.from_mode_len), self.from_mode_buf.len)];
    }
};

const PresentedHold = struct {
    item: HeldItem,
    request_id: u64,
};

const HoldQueue = struct {
    items: [max_held_entries]HeldItem = undefined,
    len: u8 = 0,
    presented: ?PresentedHold = null,

    fn queuedCount(self: *const HoldQueue) usize {
        return @min(@as(usize, self.len), max_held_entries);
    }

    fn totalCount(self: *const HoldQueue) usize {
        return self.queuedCount() + @intFromBool(self.presented != null);
    }

    fn isEmpty(self: *const HoldQueue) bool {
        return self.totalCount() == 0;
    }

    fn containsMsgId(self: *const HoldQueue, msg_id: []const u8) bool {
        if (self.presented) |*p| {
            if (std.mem.eql(u8, p.item.msgId(), msg_id)) return true;
        }
        for (self.items[0..self.queuedCount()]) |*item| {
            if (std.mem.eql(u8, item.msgId(), msg_id)) return true;
        }
        return false;
    }

    fn pushBack(self: *HoldQueue, item: HeldItem) bool {
        if (self.containsMsgId(item.msgId())) return true;
        const n = self.queuedCount();
        if (n >= max_held_entries) return false;
        self.items[n] = item;
        self.len = @intCast(n + 1);
        return true;
    }

    fn pushFront(self: *HoldQueue, item: HeldItem) bool {
        if (self.containsMsgId(item.msgId())) return true;
        const n = self.queuedCount();
        if (n >= max_held_entries) return false;
        if (n > 0) @memmove(self.items[1 .. n + 1], self.items[0..n]);
        self.items[0] = item;
        self.len = @intCast(n + 1);
        return true;
    }

    fn popFront(self: *HoldQueue) ?HeldItem {
        const n = self.queuedCount();
        if (n == 0) return null;
        const first = self.items[0];
        if (n > 1) @memmove(self.items[0 .. n - 1], self.items[1..n]);
        self.len = @intCast(n - 1);
        return first;
    }

    fn releaseMatchingGrant(
        self: *HoldQueue,
        sender_hex: [16]u8,
        sender_started_ms: i64,
        sender_class: intercom.PeerClass,
        recipient_class: intercom.PeerClass,
    ) void {
        const n = self.queuedCount();
        var write: usize = 0;
        for (0..n) |read| {
            const item = &self.items[read];
            const matches = !item.is_cli and
                std.mem.eql(u8, &item.entry.parsed.sender_hex, &sender_hex) and
                item.sender_started_ms == sender_started_ms and
                item.sender_class == sender_class and
                item.recipient_class == recipient_class;
            if (matches) continue;
            if (write != read) self.items[write] = self.items[read];
            write += 1;
        }
        self.len = @intCast(write);
    }
};

const OfferSlot = struct {
    active: bool = false,
    offer: intercom.Offer = undefined,
    record: intercom.RecordState = .{},
    retry_at_ms: i64 = 0,
    inbox_next_poll_ms: i64 = 0,
    inbox_stamp: ?intercom.DirStamp = null,
    backoff_ms: i64 = retry_after_ms,
    /// Keyed retry identity when `active == false` after a failed `Offer.take`,
    /// so one busy/failing session never starves sibling sessions 2..64.
    retry_id_buf: [intercom.max_id_bytes]u8 = undefined,
    retry_id_len: u8 = 0,
    /// Lazily allocated on the first drain, `noteUserStop`, or outbound send;
    /// freed by `resetSlot`.
    guards: ?*intercom.PeerGuardState = null,
    /// Lazily allocated 256-entry LRU of recent outbound `session_message`
    /// receipts; freed by `resetSlot`.
    receipts: ?*intercom.SentReceiptCache = null,
    drain_retry_needed: bool = false,
    debounce: intercom.IdleDebounce = .{},
    /// Lazily allocated on the first armed or reloaded `notify_when_idle` watch;
    /// freed by `resetSlot` or when emptied.
    watches: ?*intercom.WatchSet = null,
    watches_loaded: bool = false,
    watches_next_probe_ms: i64 = 0,
    last_watch_state: ?intercom.WatchState = null,
    last_mode: intercom.SenderMode = .ask,
    /// Lazily allocated on the first held cross-class or untrusted-folder
    /// message; freed by `resetSlot` or when emptied. Held messages stay on
    /// disk in `new/` until explicitly allowed or denied.
    holds: ?*HoldQueue = null,
    /// Lazily allocated on the first `Allow this session` grant; freed by
    /// `resetSlot`, class flip, `resetNow`, or session transition.
    grants: ?*intercom.PeerGrantSet = null,

    fn matchesRetryId(self: *const OfferSlot, id: []const u8) bool {
        return self.retry_id_len == id.len and std.mem.eql(u8, self.retry_id_buf[0..self.retry_id_len], id);
    }

    fn setRetry(self: *OfferSlot, id: []const u8, until_ms: i64) void {
        self.active = false;
        self.retry_at_ms = until_ms;
        if (id.len <= self.retry_id_buf.len) {
            @memcpy(self.retry_id_buf[0..id.len], id);
            self.retry_id_len = @intCast(id.len);
        } else {
            self.retry_id_len = 0;
        }
    }
};

pub fn Runtime(comptime App: type) type {
    return struct {
        const AppAgent = @FieldType(App, "main_agent");
        const AgentsRuntime = app_agents_runtime.Runtime(App);
        const SessionRuntime = app_session_runtime.Runtime(App);

        /// A chat currently open in this process.
        const Chat = struct {
            id: []const u8,
            title: []const u8,
            mode: []const u8,
            state: intercom.State,
            agent: *AppAgent,
        };

        /// One main-loop pass. Runs after `.first_frame` only.
        pub fn sync(app: *App) void {
            const state = &app.intercom;
            if (!state.enabled) return;
            collectPeerScan(app);
            if (isCloseLatched()) return;
            if (app.shell.render_requests.hasReason(.first_frame)) return;
            const io = io_mod.getIo();
            if (!intercom.validFolder(app.workspace_root)) {
                withdrawInvalidFolder(app.alloc, state, io, app.workspace_root);
                return;
            }
            if (state.invalid_folder_hash != null) {
                state.invalid_folder_hash = null;
                state.invalid_folder_len = 0;
            }
            const awake_now = io_mod.awakeMilliTimestamp();
            const dirs = openFolderIfReady(app, awake_now) orelse return;
            tryStartPendingPeerScan(app);
            const dir = dirs.scope;
            ensureDoorbell(app, io, dir);
            if (isCloseLatched()) {
                detachDoorbell(app);
                return;
            }
            // Drain the doorbell before scanning `new/` so any ring arriving
            // while we scan stays queued for the next poll.
            const doorbell_rang = if (state.doorbell) |*db| db.drain() else false;
            const force_all = doorbell_rang or state.force_drain_all;
            const now = io_mod.milliTimestamp();

            var chats_buf: [max_chats]Chat = undefined;
            const chats = openChats(app, &chats_buf);
            var snapshot_dirty = false;

            if (state.slots) |slots| {
                for (slots) |*slot| {
                    if (!slot.active) {
                        if (slot.retry_id_len > 0 and findChat(chats, slot.retry_id_buf[0..slot.retry_id_len]) == null) {
                            lockAndResetSlot(state, io, app.alloc, slot);
                        }
                        continue;
                    }
                    if (findChat(chats, slot.offer.chatId()) != null) continue;
                    debug_trace.logf("intercom", "event=withdrawn session={s}", .{slot.offer.chatId()});
                    fireClosedWatches(app.alloc, state, slot, io, dir, now);
                    slot.offer.withdraw(io, dir);
                    lockAndResetSlot(state, io, app.alloc, slot);
                    snapshot_dirty = true;
                }
            }

            if (chats.len > 0) {
                const slots = ensureSlots(app.alloc, state, awake_now) orelse {
                    if (snapshot_dirty) _ = publishCloseSnapshot(dir, state.slots);
                    return;
                };
                state.force_drain_all = false;
                const doorbell_path: ?[]const u8 = if (state.doorbell) |*db| db.path() else null;
                for (chats) |chat| {
                    if (isCloseLatched()) break;
                    var created = false;
                    const slot = slotForGuarded(&state.guard_mutex, app.alloc, slots, io, dir, chat.id, awake_now, &created) orelse continue;
                    if (created) {
                        // Publish immediately so a signal arriving mid-loop unlinks the new stem.
                        // If `removeFilesForClose` already latched closed, withdraw immediately.
                        if (!publishCloseSnapshot(dir, state.slots)) {
                            slot.offer.withdraw(io, dir);
                            lockAndResetSlot(state, io, app.alloc, slot);
                            snapshot_dirty = false;
                            break;
                        }
                        snapshot_dirty = false;
                    }

                    var title_buf: [intercom.max_title_bytes]u8 = undefined;
                    const clean_title = intercom.recordTitle(chat.title, &title_buf);
                    const blocked = blockedState(chat.agent);
                    slot.record.update(clean_title, chat.mode, chat.state, blocked, doorbell_path, now);
                    if (slot.record.dirty and awake_now >= slot.retry_at_ms) {
                        if (isCloseLatched()) break;
                        slot.offer.write(io, dir, .{
                            .id = chat.id,
                            .title = clean_title,
                            .folder = app.workspace_root,
                            .mode = chat.mode,
                            .state = chat.state,
                            .activity_ms = slot.record.activity_ms,
                            .pid = intercom.processId(),
                            .started_ms = state.started_ms,
                            .host = state.host(),
                            .doorbell = doorbell_path,
                            .blocked = blocked,
                        }) catch |err| {
                            debug_trace.logf("intercom", "event=offer_failed session={s} err={s}", .{ chat.id, @errorName(err) });
                            if (isCloseLatched()) {
                                slot.offer.withdraw(io, dir);
                                lockAndResetSlot(state, io, app.alloc, slot);
                                break;
                            }
                            switch (err) {
                                error.Invalid, error.IdMismatch, error.RecordTooLarge => {
                                    slot.offer.withdraw(io, dir);
                                    state.guard_mutex.lockUncancelable(io);
                                    slot.setRetry(chat.id, std.math.maxInt(i64));
                                    state.guard_mutex.unlock(io);
                                    snapshot_dirty = true;
                                },
                                error.FileNotFound => {
                                    const wait = slot.backoff_ms;
                                    slot.offer.withdraw(io, dir);
                                    state.guard_mutex.lockUncancelable(io);
                                    slot.setRetry(chat.id, awake_now +| wait);
                                    slot.backoff_ms = @min(wait *| 2, max_write_backoff_ms);
                                    state.guard_mutex.unlock(io);
                                    snapshot_dirty = true;
                                },
                                else => {
                                    const wait = slot.backoff_ms;
                                    slot.retry_at_ms = awake_now +| wait;
                                    slot.backoff_ms = @min(wait *| 2, max_write_backoff_ms);
                                },
                            }
                            continue;
                        };
                        if (isCloseLatched()) {
                            slot.offer.withdraw(io, dir);
                            lockAndResetSlot(state, io, app.alloc, slot);
                            break;
                        }
                        slot.record.dirty = false;
                        slot.backoff_ms = retry_after_ms;
                    }

                    slot.last_mode = intercom.SenderMode.parse(chat.mode) orelse .ask;
                    pollAndDrainSlot(app, slot, chat, dir, awake_now, now, force_all or created);
                    syncPresentedHold(app, slot, chat, dir);
                    syncWatches(app, slot, chat, dir, awake_now, now);
                }
                probePeersForLatch(app.alloc, state, io, dir, chats, awake_now);
            } else {
                state.force_drain_all = false;
            }

            if (snapshot_dirty) _ = publishCloseSnapshot(dir, state.slots);
        }

        /// Starts at most one generation-tagged async read-only peer scan
        /// (`prune_stale = false`) whenever `at_offset` changes while Intercom
        /// is enabled. Closing the picker (`at_offset == null`) advances the
        /// generation so any late completion is discarded without repainting.
        pub fn requestPeerScan(app: *App, at_offset: ?usize, self_id: ?[]const u8) void {
            collectPeerScan(app);
            const state = &app.intercom;
            if (!state.enabled or !experiments.on(.walkie_talkie)) return;
            const offset = at_offset orelse {
                if (state.peer_scan_at_offset != null) {
                    state.peer_scan_at_offset = null;
                    state.peer_scan_pending = false;
                    state.peer_scan_generation +%= 1;
                }
                return;
            };
            if (state.peer_scan_at_offset != null and state.peer_scan_at_offset.? == offset) return;
            state.peer_scan_at_offset = offset;
            state.peer_scan_generation +%= 1;
            state.setPendingSelfId(self_id);
            state.peer_scan_pending = true;
            tryStartPendingPeerScan(app);
        }

        /// Reaps a completed async peer scan on the main loop, installing its
        /// snapshot and requesting `.footer` repaint only when its generation
        /// still matches the latest request, then launches any queued rescan.
        pub fn collectPeerScan(app: *App) void {
            const state = &app.intercom;
            if (state.peer_scan_job) |job| {
                if (!job.done.load(.acquire)) return;
                if (job.future) |*future| future.await(io_mod.getIo());
                state.peer_scan_job = null;
                defer job.destroy();
                if (state.enabled and job.generation == state.peer_scan_generation) {
                    if (job.snapshot) |snap| {
                        if (state.peer_snapshot) |*old| old.deinit();
                        state.peer_snapshot = snap;
                        job.snapshot = null;
                        state.peer_snapshot_generation = job.generation;
                        if (comptime @hasField(App, "shell")) {
                            app.shell.render_requests.request(.footer);
                        }
                        debug_trace.logf("intercom", "event=peer_scan_applied gen={d} count={d}", .{ job.generation, state.peer_snapshot.?.entries.len });
                    }
                } else {
                    debug_trace.logf("intercom", "event=peer_scan_discarded gen={d} current={d}", .{ job.generation, state.peer_scan_generation });
                }
            }
            tryStartPendingPeerScan(app);
        }

        /// Returns the latest collected live peers (empty when disabled or
        /// before the first scan finishes). Slices borrow `State.peer_snapshot`.
        pub fn cachedPeers(app: *const App) []const PeerEntry {
            if (!app.intercom.enabled) return &.{};
            const snap = app.intercom.peer_snapshot orelse return &.{};
            return snap.entries;
        }

        /// Returns this process's sanitized hostname, or empty before `dirs` opens.
        pub fn currentHost(app: *const App) []const u8 {
            return app.intercom.host();
        }

        /// Probes current liveness for each valid `.peer` ref in `refs` by
        /// immutable `session_id` using a read-only `intercom.scan`
        /// (`prune_stale = false`). Live local-host `flock`-held peers map to
        /// `.working` or `.idle`; absent, unlocked, or foreign-host peers map
        /// to `.exited`. Safe to call from a worker thread with no caller lock
        /// held. Returns `0` with zero I/O when gated off or disabled. Output
        /// slices borrow `refs`.
        pub fn probePeerMentions(
            app: *App,
            refs: []const agent_mentions.Ref,
            out: []agent_mentions.ResolvedPeer,
        ) usize {
            if (comptime !supported or !experiment_build.native or host_target.is_wasm) return 0;
            if (!experiments.on(.walkie_talkie)) return 0;
            if (refs.len == 0 or out.len == 0 or isCloseLatched()) return 0;
            var has_valid_peer = false;
            for (refs) |ref| {
                if (ref.relation == .peer and agent_mentions.validId(ref.id) and agent_mentions.isPeerHandle(ref.label)) {
                    has_valid_peer = true;
                    break;
                }
            }
            if (!has_valid_peer) return 0;

            const io = io_mod.getIo();
            const state = &app.intercom;
            var host_buf: [intercom.max_host_bytes]u8 = undefined;
            var host_len: usize = 0;
            var enabled = false;
            var scan_dir_opt: ?std.Io.Dir = null;
            {
                state.probe_mutex.lockUncancelable(io);
                defer state.probe_mutex.unlock(io);
                enabled = state.enabled;
                if (enabled) {
                    if (state.dirs) |dirs| {
                        scan_dir_opt = dirs.scope.openDir(io, ".", .{ .iterate = true }) catch |err| blk: {
                            debug_trace.logf("intercom", "event=mention_probe_open_failed err={s}", .{@errorName(err)});
                            break :blk null;
                        };
                    }
                    host_len = @min(state.host_len, host_buf.len);
                    @memcpy(host_buf[0..host_len], state.host_buf[0..host_len]);
                }
            }
            if (!enabled) {
                if (scan_dir_opt) |*d| d.close(io);
                return 0;
            }
            defer if (scan_dir_opt) |*d| d.close(io);
            const host = if (host_len > 0) host_buf[0..host_len] else intercom.hostName(&host_buf);

            var scanned_opt = if (scan_dir_opt) |scan_dir|
                intercom.scan(app.alloc, io, scan_dir, .{
                    .self_id = null,
                    .host = host,
                    .prune_stale = false,
                }) catch |err| blk: {
                    debug_trace.logf("intercom", "event=mention_probe_scan_failed err={s}", .{@errorName(err)});
                    break :blk null;
                }
            else
                null;
            defer if (scanned_opt) |*scanned| scanned.deinit();
            const found: []const intercom.Contact = if (scanned_opt) |scanned| scanned.found else &.{};

            var count: usize = 0;
            for (refs) |ref| {
                if (count == out.len) break;
                if (ref.relation != .peer or !agent_mentions.validId(ref.id) or !agent_mentions.isPeerHandle(ref.label)) continue;
                var peer_state: agent_mentions.PeerState = .exited;
                for (found) |contact| {
                    if (std.mem.eql(u8, contact.id, ref.id) and std.mem.eql(u8, contact.host, host)) {
                        peer_state = switch (contact.state) {
                            .working => .working,
                            .idle => .idle,
                        };
                        break;
                    }
                }
                out[count] = .{
                    .session_id = ref.id,
                    .handle = ref.label,
                    .state = peer_state,
                };
                count += 1;
            }
            return count;
        }

        fn tryStartPendingPeerScan(app: *App) void {
            const state = &app.intercom;
            if (!state.peer_scan_pending or !state.enabled or !experiments.on(.walkie_talkie) or isCloseLatched()) return;
            if (state.peer_scan_job != null) return;
            const dirs = state.dirs orelse return;
            if (comptime builtin.single_threaded) {
                state.peer_scan_pending = false;
                return;
            }
            if (state.host_len == 0) {
                var tmp_host: [intercom.max_host_bytes]u8 = undefined;
                const host_slice = intercom.hostName(&tmp_host);
                const io = io_mod.getIo();
                state.probe_mutex.lockUncancelable(io);
                defer state.probe_mutex.unlock(io);
                @memcpy(state.host_buf[0..host_slice.len], host_slice);
                state.host_len = host_slice.len;
            }
            const job = PeerScanJob.create(app.alloc, dirs.scope, state.host(), state.pendingSelfId(), state.peer_scan_generation) catch |err| {
                state.peer_scan_pending = false;
                debug_trace.logf("intercom", "event=peer_scan_alloc_failed err={s}", .{@errorName(err)});
                return;
            };
            job.future = io_mod.getIo().concurrent(PeerScanJob.run, .{job}) catch |err| {
                state.peer_scan_pending = false;
                job.destroy();
                debug_trace.logf("intercom", "event=peer_scan_spawn_failed err={s}", .{@errorName(err)});
                return;
            };
            state.peer_scan_job = job;
            state.peer_scan_pending = false;
            state.peer_scan_started_count += 1;
            debug_trace.logf("intercom", "event=peer_scan_started gen={d}", .{job.generation});
        }

        /// Withdraws a single offered session synchronously before a session
        /// switch or instance tree close (`RULES.md` R3.9).
        pub fn withdrawSession(app: *App, session_id: []const u8) void {
            clearPresentedPeerMessageForSession(app, session_id);
            const state = &app.intercom;
            const slots = state.slots orelse return;
            const io = io_mod.getIo();
            for (slots) |*slot| {
                if (!slot.active) {
                    if (slot.matchesRetryId(session_id)) lockAndResetSlot(state, io, app.alloc, slot);
                    continue;
                }
                if (!std.mem.eql(u8, slot.offer.chatId(), session_id)) continue;
                debug_trace.logf("intercom", "event=withdrawn session={s} by=switch", .{slot.offer.chatId()});
                if (state.dirs) |dirs| {
                    if (slot.watches != null) {
                        fireClosedWatches(app.alloc, state, slot, io, dirs.scope, io_mod.milliTimestamp());
                    }
                    slot.offer.withdraw(io, dirs.scope);
                    lockAndResetSlot(state, io, app.alloc, slot);
                    _ = publishCloseSnapshot(dirs.scope, slots);
                } else {
                    lockAndResetSlot(state, io, app.alloc, slot);
                }
                return;
            }
        }

        /// Removes every record this process wrote and releases the slab,
        /// peer-scan task/snapshot, and directory descriptors. Called before
        /// sessions close on exit.
        pub fn withdrawAll(app: *App) void {
            clearAllPeerMessagePrompts(app);
            const state = &app.intercom;
            const io = io_mod.getIo();
            // Await any in-flight scan before closing `dirs.scope` (R3.9).
            state.deinitPeerScan();
            // Detach `enabled`, `slots`, and `dirs` under `guard_mutex` before
            // freeing them so concurrent worker `session_message` calls observe
            // disabled state without touching freed slots (`RULES.md` R3.9).
            state.guard_mutex.lockUncancelable(io);
            state.enabled = false;
            const slots_opt = state.slots;
            state.slots = null;
            const dirs_opt = state.dirs;
            state.dirs = null;
            const slot_alloc = state.alloc orelse app.alloc;
            state.guard_mutex.unlock(io);
            // Unlink active offers while `close_snapshot` still points at the
            // open `dir` (so `removeFilesForClose` can still clean up if a close
            // signal wins a race), then clear the snapshot before closing `dir`.
            if (slots_opt) |slots| {
                for (slots) |*slot| {
                    if (slot.active) {
                        if (dirs_opt) |dirs| {
                            if (slot.watches != null) {
                                fireClosedWatches(app.alloc, state, slot, io, dirs.scope, io_mod.milliTimestamp());
                            }
                            debug_trace.logf("intercom", "event=withdrawn session={s} by=exit", .{slot.offer.chatId()});
                            slot.offer.withdraw(io, dirs.scope);
                        }
                    }
                    resetSlot(slot_alloc, slot);
                }
                slot_alloc.destroy(slots);
            }
            detachDoorbell(app);
            _ = publishCloseSnapshot(null, null);
            {
                state.probe_mutex.lockUncancelable(io);
                defer state.probe_mutex.unlock(io);
                state.dirs = null;
                state.enabled = false;
            }
            if (dirs_opt) |dirs| {
                dirs.close(io);
            }
            state.scope_path_len = 0;
            state.scope_path_overflow = false;
            state.doorbell_attempted = false;
            state.force_drain_all = true;
        }

        /// Returns the process-wide doorbell socket descriptor, or `-1` when
        /// Intercom is disabled or no doorbell is bound.
        pub fn doorbellFd(app: *const App) std.posix.fd_t {
            const state = &app.intercom;
            if (!state.enabled) return invalid_fd;
            return if (state.doorbell) |*db| db.fd() else invalid_fd;
        }

        /// Closes and unlinks the process-wide doorbell socket (before a Ctrl+G
        /// restart/exec and during `withdrawAll`).
        pub fn detachDoorbell(app: *App) void {
            const state = &app.intercom;
            state.doorbell_attempted = true;
            if (state.doorbell) |*db| {
                db.close(io_mod.getIo());
                state.doorbell = null;
            }
        }

        /// Forces the next `sync` pass to scan every active inbox regardless of
        /// poll interval or cached stamp (called after `Ctrl+Z` / `SIGCONT`).
        pub fn noteResume(app: *App) void {
            if (!app.intercom.enabled) return;
            app.intercom.force_drain_all = true;
        }

        /// Engages the per-session peer kill switch when the user stops work on
        /// an instance with peer activity, sent peer mail, or pending inbox mail.
        /// Returns `true` if it latched mute or dropped peer messages.
        pub fn noteUserStop(app: *App, agent: *AppAgent) bool {
            if (!app.intercom.enabled) return false;
            if (comptime agents.hasAgentField(App, "role")) {
                if (agent.role != .instance) return false;
            }
            const id = SessionRuntime.activeSessionId(agent) orelse return dropWithoutSlot(agent);
            const slot = findActiveSlot(&app.intercom, id) orelse return dropWithoutSlot(agent);

            const io = io_mod.getIo();
            const worker_peer = agent.worker.hasPeerActivity();
            app.intercom.guard_mutex.lockUncancelable(io);
            const active_or_sent = worker_peer or (slot.guards != null and (slot.guards.?.sent_peer_mail or slot.guards.?.muted));
            app.intercom.guard_mutex.unlock(io);
            const pending_on_disk = if (!active_or_sent) blk: {
                const dirs = app.intercom.dirs orelse break :blk false;
                break :blk intercom.hasPendingMail(io, dirs.scope, id);
            } else false;
            if (!active_or_sent and !pending_on_disk) return false;

            app.intercom.guard_mutex.lockUncancelable(io);
            app.intercom.alloc = app.alloc;
            const guards = ensureGuards(app.alloc, slot);
            const was_muted = if (guards) |g| g.muted else false;
            if (guards) |g| g.muted = true;
            app.intercom.guard_mutex.unlock(io);
            slot.debounce.clear();
            const dropped = agent.worker.dropPeerMessages(std.heap.c_allocator);
            if (app.intercom.dirs) |dirs| {
                drainMutedSlot(slot, guards, id, dirs.scope, io_mod.milliTimestamp());
            }
            clearSlotHolds(app.alloc, slot);
            clearAgentPeerMessagePrompt(app, agent);
            debug_trace.logf("intercom", "event=peer_muted session={s} dropped={d}", .{ id, dropped });
            if (!was_muted or dropped > 0) {
                if (comptime @hasDecl(App, "showStatusNote")) {
                    app.showStatusNote(.{
                        .topic = "intercom",
                        .tone = .neutral,
                        .body = "Peer messages muted. Send a message to unmute.",
                    });
                }
                if (comptime @hasField(App, "shell")) {
                    app.shell.render_requests.request(.footer);
                }
            }
            return true;
        }

        fn dropWithoutSlot(agent: *AppAgent) bool {
            if (!agent.worker.hasPeerActivity()) return false;
            const dropped = agent.worker.dropPeerMessages(std.heap.c_allocator);
            debug_trace.logf("intercom", "event=peer_muted session=none dropped={d}", .{dropped});
            return true;
        }

        /// Clears mute, hop watermark, and pair counts after a local `.user`
        /// prompt is admitted for `agent`.
        pub fn noteLocalUserTurn(app: *App, agent: *AppAgent) void {
            if (!app.intercom.enabled) return;
            const id = SessionRuntime.activeSessionId(agent) orelse return;
            const slot = findActiveSlot(&app.intercom, id) orelse return;
            const io = io_mod.getIo();
            app.intercom.guard_mutex.lockUncancelable(io);
            const guards = slot.guards orelse {
                app.intercom.guard_mutex.unlock(io);
                return;
            };
            const was_muted = guards.resetForLocalUserTurn();
            app.intercom.guard_mutex.unlock(io);
            if (was_muted) {
                debug_trace.logf("intercom", "event=peer_unmuted session={s}", .{id});
                if (comptime @hasField(App, "shell")) {
                    app.shell.render_requests.request(.footer);
                }
            }
        }

        pub fn isPeerMuted(app: *const App, session_id: []const u8) bool {
            if (!app.intercom.enabled) return false;
            const slot = findActiveSlot(&app.intercom, session_id) orelse return false;
            const guards = slot.guards orelse return false;
            return guards.muted;
        }

        /// Whether any offered session currently holds at least one peer message
        /// (queued or presented on screen). Used by `Ctrl+G` to block restart release.
        pub fn hasHeldPeerMessage(app: *const App) bool {
            if (!app.intercom.enabled) return false;
            const slots = app.intercom.slots orelse return false;
            for (slots) |*slot| {
                if (!slot.active) continue;
                if (slot.holds) |holds| if (!holds.isEmpty()) return true;
            }
            return false;
        }

        /// Number of held peer messages currently deferred (not yet presented on
        /// `ApprovalPrompt`) for `session_id`, for the on-screen footer badge.
        pub fn deferredHeldPeerCount(app: *const App, session_id: []const u8) usize {
            if (!app.intercom.enabled) return 0;
            const slot = findActiveSlot(&app.intercom, session_id) orelse return 0;
            const holds = slot.holds orelse return 0;
            if (holds.presented != null) return 0;
            return holds.queuedCount();
        }

        /// Clears ephemeral sender grants for `agent`'s active session without
        /// releasing held messages or touching `new/`.
        pub fn clearGrants(app: *App, agent: *AppAgent) void {
            if (!app.intercom.enabled) return;
            if (comptime agents.hasAgentField(App, "role")) {
                if (agent.role != .instance) return;
            }
            const id = SessionRuntime.activeSessionId(agent) orelse return;
            const slot = findActiveSlot(&app.intercom, id) orelse return;
            clearSlotGrants(app.alloc, slot);
        }

        /// Post-hook handler for a non-subagent permission-mode change. Ephemeral
        /// grants survive `ask <-> auto` (both `.prompting`) and clear on any
        /// class flip. Never auto-releases held messages.
        pub fn notePermissionModeChanged(
            app: *App,
            agent: *AppAgent,
            old_mode: types.PermissionMode,
            new_mode: types.PermissionMode,
        ) void {
            if (!app.intercom.enabled) return;
            if (comptime agents.hasAgentField(App, "role")) {
                if (agent.role != .instance) return;
            }
            const old_class = intercom.PeerClass.classifyMode(old_mode.label());
            const new_class = intercom.PeerClass.classifyMode(new_mode.label());
            if (old_class != null and old_class == new_class) return;
            clearGrants(app, agent);
        }

        /// Preempts an active `peer_message` `ApprovalPrompt` when a tool approval
        /// or `rule_management` prompt takes the slot, returning the held message
        /// to the front of the FIFO queue without writing `ack/` or unlinking `new/`.
        pub fn preemptPeerMessageApproval(app: *App, agent: *AppAgent) void {
            if (!app.intercom.enabled) return;
            if (comptime !hasPeerMessagePrompt()) return;
            if (!agent.approval_prompt.isPeerMessage()) return;
            const request_id: ?u64 = if (agent.approval_prompt.request) |r| r.id else null;
            if (SessionRuntime.activeSessionId(agent)) |id| {
                if (findActiveSlot(&app.intercom, id)) |slot| {
                    if (slot.holds) |holds| {
                        if (holds.presented) |presented| {
                            if (request_id == null or presented.request_id == request_id.?) {
                                holds.presented = null;
                                _ = holds.pushFront(presented.item);
                            }
                        }
                    }
                }
            }
            agent.approval_prompt.clearWithReason(app.alloc, "peer_message_preempted");
            if (comptime @hasField(App, "approval_screen")) app.approval_screen.clear();
            if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
        }

        /// Applies an explicit user decision (`.once`, `.always`, or `.deny`) to
        /// the currently presented `peer_message` `ApprovalPrompt` on `agent`.
        pub fn answerPeerMessageApproval(
            app: *App,
            agent: *AppAgent,
            decision: types.ToolPermissionDecision,
        ) void {
            if (!app.intercom.enabled) return;
            if (comptime !hasPeerMessagePrompt()) return;
            if (!agent.approval_prompt.isPeerMessage()) return;
            const req = agent.approval_prompt.request orelse return;
            const request_id = req.id;
            const pm = if (agent.approval_prompt.peer_message) |*v| v else return;
            var from_label_buf: [intercom.max_id_bytes + 2]u8 = undefined;
            const copy_len = @min(pm.from_label.len, from_label_buf.len);
            @memcpy(from_label_buf[0..copy_len], pm.from_label[0..copy_len]);
            const from_label = from_label_buf[0..copy_len];

            agent.approval_prompt.clearAfterAcceptedSubmission(app.alloc);
            if (comptime @hasField(App, "approval_screen")) app.approval_screen.clear();

            const id = SessionRuntime.activeSessionId(agent) orelse return;
            const slot = findActiveSlot(&app.intercom, id) orelse return;
            const holds = slot.holds orelse return;
            const presented = holds.presented orelse return;
            if (presented.request_id != request_id) return;
            holds.presented = null;

            const dirs = app.intercom.dirs orelse {
                _ = holds.pushFront(presented.item);
                return;
            };
            const io = io_mod.getIo();
            var drain = intercom.DrainSession.open(io, dirs.scope, id) orelse {
                _ = holds.pushFront(presented.item);
                slot.drain_retry_needed = true;
                return;
            };
            defer drain.close(io);

            const guards = ensureGuards(app.alloc, slot);
            const id16 = intercom.DedupRing.parseHex16(presented.item.msgId()) orelse {
                releaseHoldsIfEmpty(app.alloc, slot);
                return;
            };
            const now = io_mod.milliTimestamp();
            const awake_now = io_mod.awakeMilliTimestamp();

            if (drain.hasAck(presented.item.msgId()) or (guards != null and guards.?.dedup.contains(id16))) {
                if (guards) |g| g.dedup.insert(id16);
                drain.unlinkDuplicate(presented.item.entry.name());
                releaseHoldsIfEmpty(app.alloc, slot);
                if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
                return;
            }

            if (decision == .once or decision == .always) {
                const g = guards orelse {
                    _ = holds.pushFront(presented.item);
                    slot.drain_retry_needed = true;
                    return;
                };
                var arena = std.heap.ArenaAllocator.init(app.alloc);
                defer arena.deinit();
                const msg = switch (drain.readMessage(arena.allocator(), io, &presented.item.entry)) {
                    .read_error => {
                        _ = drain.new_dir.statFile(io, presented.item.entry.name(), .{}) catch |err| {
                            if (err == error.FileNotFound) {
                                releaseHoldsIfEmpty(app.alloc, slot);
                                if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
                                return;
                            }
                            _ = holds.pushFront(presented.item);
                            slot.drain_retry_needed = true;
                            return;
                        };
                        _ = holds.pushFront(presented.item);
                        slot.drain_retry_needed = true;
                        return;
                    },
                    .invalid => {
                        _ = rejectEntry(&drain, io, g, id16, presented.item.entry.name(), presented.item.msgId(), .invalid, null, id, now);
                        releaseHoldsIfEmpty(app.alloc, slot);
                        if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
                        return;
                    },
                    .hop_limit => {
                        _ = rejectEntry(&drain, io, g, id16, presented.item.entry.name(), presented.item.msgId(), .hop_limit, null, id, now);
                        releaseHoldsIfEmpty(app.alloc, slot);
                        if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
                        return;
                    },
                    .ok => |m| m,
                };
                switch (deliverPeerMessage(app, arena.allocator(), io, dirs.scope, &drain, slot, g, id, agent, &presented.item.entry, id16, msg, awake_now, now)) {
                    .delivered => {
                        const is_cli = presented.item.is_cli or std.mem.eql(u8, msg.from_id, "cli");
                        if (decision == .always and !is_cli) {
                            if (presented.item.sender_started_ms) |started_ms| {
                                if (presented.item.sender_class) |sc| {
                                    if (presented.item.recipient_class) |rc| {
                                        if (ensureGrants(app.alloc, slot)) |grants| {
                                            if (grants.insert(msg.from_id, started_ms, sc, rc)) {
                                                holds.releaseMatchingGrant(presented.item.entry.parsed.sender_hex, started_ms, sc, rc);
                                                slot.drain_retry_needed = true;
                                                slot.inbox_next_poll_ms = 0;
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    },
                    .deferred_stop => _ = holds.pushFront(presented.item),
                    .rejected_continue => {},
                }
                releaseHoldsIfEmpty(app.alloc, slot);
                if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
                return;
            }

            // Explicit deny (or Esc): write ack/ with status=denied, reason="denied",
            // unlink new/, emit an unpinned .cancelled transcript row, never touch log.jsonl.
            _ = drain.ackAndUnlink(io, presented.item.entry.name(), .{
                .msg_id = presented.item.msgId(),
                .status = .denied,
                .reason = "denied",
                .at_ms = now,
            }) catch |err| {
                debug_trace.logf("intercom", "event=deny_ack_failed session={s} err={s}", .{ id, @errorName(err) });
                _ = holds.pushFront(presented.item);
                slot.drain_retry_needed = true;
                return;
            };
            if (guards) |g| g.dedup.insert(id16);
            emitDeniedNotice(app, agent, from_label);
            releaseHoldsIfEmpty(app.alloc, slot);
            if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
            debug_trace.logf("intercom", "event=denied session={s}", .{id});
        }

        fn hasPeerMessagePrompt() bool {
            return comptime agents.hasAgentField(App, "approval_prompt") and
                @hasField(@FieldType(AppAgent, "approval_prompt"), "peer_message") and
                @hasDecl(@FieldType(AppAgent, "approval_prompt"), "syncPeerMessage") and
                @hasDecl(@FieldType(AppAgent, "approval_prompt"), "isPeerMessage");
        }

        fn clearAgentPeerMessagePrompt(app: *App, agent: *AppAgent) void {
            if (comptime hasPeerMessagePrompt()) {
                if (agent.approval_prompt.isPeerMessage()) {
                    agent.approval_prompt.clearWithReason(app.alloc, "intercom_session_cleared");
                    if (comptime @hasField(App, "approval_screen")) app.approval_screen.clear();
                }
            }
        }

        fn clearPresentedPeerMessageForSession(app: *App, session_id: []const u8) void {
            if (comptime !hasPeerMessagePrompt()) return;
            if (SessionRuntime.activeSessionId(&app.main_agent)) |id| {
                if (std.mem.eql(u8, id, session_id)) clearAgentPeerMessagePrompt(app, &app.main_agent);
            }
            if (comptime @hasField(App, "child_agents")) {
                for (app.child_agents.items) |child| {
                    if (SessionRuntime.activeSessionId(&child.agent)) |id| {
                        if (std.mem.eql(u8, id, session_id)) clearAgentPeerMessagePrompt(app, &child.agent);
                    }
                }
            }
        }

        fn clearAllPeerMessagePrompts(app: *App) void {
            if (comptime !hasPeerMessagePrompt()) return;
            clearAgentPeerMessagePrompt(app, &app.main_agent);
            if (comptime @hasField(App, "child_agents")) {
                for (app.child_agents.items) |child| clearAgentPeerMessagePrompt(app, &child.agent);
            }
        }

        fn emitDeniedNotice(app: *App, agent: *AppAgent, from_label: []const u8) void {
            if (comptime !@hasDecl(App, "writeDomainNotice")) return;
            var body_buf: [intercom.max_id_bytes + 32]u8 = undefined;
            const body = std.mem.print(&body_buf, "Message denied from {f}", .{text_utils.terminalSafe(from_label)}) catch "Message denied from peer";
            AgentsRuntime.writeNoticeForAgent(app, agent, .{
                .topic = "",
                .tone = .cancelled,
                .body = body,
            }, true) catch |err| {
                debug_trace.logf("intercom", "event=denied_notice_failed err={s}", .{@errorName(err)});
            };
        }

        fn isOnScreen(app: *const App, agent: *const AppAgent) bool {
            if (comptime @hasField(App, "agent_on_screen")) {
                return if (app.agent_on_screen) |child| &child.agent == agent else agent == &app.main_agent;
            }
            return true;
        }

        /// True while any of the 6 deferral conditions prevents surfacing a held
        /// `peer_message` on `ApprovalPrompt` (it stays queued behind the badge).
        fn holdPresentationDeferred(app: *const App, agent: *const AppAgent) bool {
            if (comptime @hasField(App, "input_runtime")) {
                const Input = @FieldType(App, "input_runtime");
                if (comptime @hasDecl(Input, "composerHoldsInput")) {
                    if (app.input_runtime.composerHoldsInput()) return true;
                }
                if (comptime @hasField(Input, "paste")) {
                    if (app.input_runtime.paste.active()) return true;
                }
                if (comptime @hasField(Input, "late_paste")) {
                    if (app.input_runtime.late_paste.active()) return true;
                }
            }
            if (comptime agents.hasAgentField(App, "pending_images")) {
                if (agent.pending_images.items.len > 0) return true;
            }
            if (comptime @hasDecl(App, "anyMenuOrPickerActive")) {
                if (app.anyMenuOrPickerActive(agent)) return true;
            }
            if (comptime @hasField(App, "instances") and @hasField(@FieldType(App, "instances"), "agents_menu")) {
                if (app.instances.agents_menu.open) return true;
            }
            if (comptime @hasField(App, "terminal")) {
                const Term = @FieldType(App, "terminal");
                if (comptime @hasField(Term, "alternate_screen_owner")) {
                    if (app.terminal.alternate_screen_owner != .none) return true;
                } else if (comptime @hasDecl(Term, "fullTranscriptScreenActive")) {
                    if (app.terminal.fullTranscriptScreenActive()) return true;
                }
            }
            if (comptime agents.hasAgentField(App, "approval_prompt")) {
                if (agent.approval_prompt.isActive()) return true;
            }
            if (comptime agents.hasAgentField(App, "question_prompt")) {
                if (agent.question_prompt.isActive()) return true;
            }
            if (comptime agents.hasAgentField(App, "wait_card_prompt")) {
                if (agent.wait_card_prompt.isActive()) return true;
            }
            return false;
        }

        fn enqueueHeldEntry(
            app: *App,
            slot: *OfferSlot,
            chat: Chat,
            entry: intercom.PendingEntry,
            reason: intercom.HoldReason,
            sender_started_ms: ?i64,
            sender_class: ?intercom.PeerClass,
            recipient_class: ?intercom.PeerClass,
            from_mode: []const u8,
            is_cli: bool,
        ) bool {
            const was_empty = (slot.holds == null) or slot.holds.?.isEmpty();
            const holds = ensureHolds(app.alloc, slot) orelse return false;
            var item: HeldItem = .{
                .entry = entry,
                .reason = reason,
                .sender_started_ms = sender_started_ms,
                .sender_class = sender_class,
                .recipient_class = recipient_class,
                .is_cli = is_cli,
            };
            const mode_len = @min(from_mode.len, item.from_mode_buf.len);
            @memcpy(item.from_mode_buf[0..mode_len], from_mode[0..mode_len]);
            item.from_mode_len = @intCast(mode_len);
            if (!holds.pushBack(item)) return false;
            if (was_empty) {
                if (comptime @hasDecl(App, "dispatchAttentionRequired")) {
                    const turn_id = if (comptime @hasDecl(@TypeOf(chat.agent.worker), "activeTurnId"))
                        chat.agent.worker.activeTurnId()
                    else
                        0;
                    app.dispatchAttentionRequired(chat.agent, turn_id, .permission);
                }
            }
            if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
            debug_trace.logf("intercom", "event=held session={s} reason={s} queued={d}", .{ chat.id, @tagName(reason), holds.totalCount() });
            return true;
        }

        fn syncPresentedHold(app: *App, slot: *OfferSlot, chat: Chat, scope_dir: std.Io.Dir) void {
            if (comptime !hasPeerMessagePrompt()) return;
            const holds = slot.holds orelse return;
            if (holds.presented) |presented| {
                if (chat.agent.approval_prompt.isPeerMessage()) {
                    if (chat.agent.approval_prompt.peer_message) |*pm| {
                        const extra = holds.queuedCount();
                        if (pm.queued_extra != extra) {
                            pm.queued_extra = extra;
                            if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.modal);
                        }
                    }
                    return;
                }
                holds.presented = null;
                _ = holds.pushFront(presented.item);
            }
            if (holds.queuedCount() == 0) {
                releaseHoldsIfEmpty(app.alloc, slot);
                return;
            }
            if (!isOnScreen(app, chat.agent)) return;
            if (holdPresentationDeferred(app, chat.agent)) return;

            const io = io_mod.getIo();
            var drain = intercom.DrainSession.open(io, scope_dir, chat.id) orelse return;
            defer drain.close(io);
            var arena = std.heap.ArenaAllocator.init(app.alloc);
            defer arena.deinit();

            while (holds.popFront()) |item| {
                _ = arena.reset(.retain_capacity);
                const a = arena.allocator();
                if (drain.hasAck(item.msgId())) {
                    drain.unlinkDuplicate(item.entry.name());
                    continue;
                }
                if (slot.guards) |g| {
                    if (intercom.DedupRing.parseHex16(item.msgId())) |id16| {
                        if (g.dedup.contains(id16)) {
                            drain.unlinkDuplicate(item.entry.name());
                            continue;
                        }
                    }
                }
                const msg = switch (drain.readMessage(a, io, &item.entry)) {
                    .read_error => {
                        _ = drain.new_dir.statFile(io, item.entry.name(), .{}) catch |err| {
                            if (err == error.FileNotFound) continue;
                            _ = holds.pushFront(item);
                            return;
                        };
                        _ = holds.pushFront(item);
                        return;
                    },
                    .invalid => {
                        if (intercom.DedupRing.parseHex16(item.msgId())) |id16| {
                            _ = rejectEntry(&drain, io, slot.guards, id16, item.entry.name(), item.msgId(), .invalid, null, chat.id, io_mod.milliTimestamp());
                        }
                        continue;
                    },
                    .hop_limit => {
                        if (intercom.DedupRing.parseHex16(item.msgId())) |id16| {
                            _ = rejectEntry(&drain, io, slot.guards, id16, item.entry.name(), item.msgId(), .hop_limit, null, chat.id, io_mod.milliTimestamp());
                        }
                        continue;
                    },
                    .ok => |m| m,
                };
                var from_buf: [intercom.max_handle_bytes + 1]u8 = undefined;
                var to_buf: [intercom.max_handle_bytes + 1]u8 = undefined;
                const from_label = formatPeerLabel(msg.from_id, item.is_cli, &from_buf);
                const to_label = formatPeerLabel(chat.id, false, &to_buf);
                var label_buf: [intercom.max_handle_bytes * 2 + 24]u8 = undefined;
                const label = std.mem.print(&label_buf, "peer_message {s} -> {s}", .{ from_label, to_label }) catch "peer_message";
                const preview_end = text_utils.utf8BackwardBoundary(msg.body, @min(msg.body.len, max_preview_bytes));
                const allow_session = !item.is_cli and
                    !std.mem.eql(u8, msg.from_id, "cli") and
                    item.sender_started_ms != null and
                    item.sender_class != null and
                    item.recipient_class != null;
                app.intercom.peer_prompt_seq +%= 1;
                if (app.intercom.peer_prompt_seq == 0 or app.intercom.peer_prompt_seq >= (@as(u64, 1) << 63)) {
                    app.intercom.peer_prompt_seq = 1;
                }
                const seq = app.intercom.peer_prompt_seq;
                chat.agent.approval_prompt.syncPeerMessage(app.alloc, seq, label, .{
                    .from_label = from_label,
                    .to_label = to_label,
                    .from_mode = intercom.PeerClass.modeUiLabel(item.fromMode()),
                    .to_mode = intercom.PeerClass.modeUiLabel(chat.mode),
                    .preview = msg.body[0..preview_end],
                    .reason = holdReasonToPrompt(item.reason),
                    .queued_extra = holds.queuedCount(),
                    .allow_session = allow_session,
                }) catch {
                    _ = holds.pushFront(item);
                    return;
                };
                holds.presented = .{
                    .item = item,
                    .request_id = chat.agent.approval_prompt.request.?.id,
                };
                if (comptime @hasField(App, "approval_screen")) app.approval_screen.clear();
                if (comptime @hasField(App, "shell")) {
                    app.shell.render_requests.request(.modal);
                    app.shell.render_requests.request(.footer);
                }
                return;
            }
            releaseHoldsIfEmpty(app.alloc, slot);
            if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.footer);
        }

        pub fn hasPendingPeerActivity(app: *App, agent: *AppAgent) bool {
            if (!app.intercom.enabled) return false;
            if (comptime agents.hasAgentField(App, "role")) {
                if (agent.role != .instance) return false;
            }
            const id = SessionRuntime.activeSessionId(agent) orelse return agent.worker.hasPeerActivity();
            if (isPeerMuted(app, id)) return false;
            if (agent.worker.hasPeerActivity()) return true;
            if (findActiveSlot(&app.intercom, id)) |slot| {
                if (slot.guards) |g| if (g.sent_peer_mail) return true;
            }
            if (app.intercom.dirs) |dirs| {
                return intercom.hasPendingMail(io_mod.getIo(), dirs.scope, id);
            }
            return false;
        }

        /// Earliest `awake_now`-based deadline (ms) across active idle-debounce
        /// timers and non-empty watch-probe schedules, or `null` when neither is
        /// active (`+0 Hz` idle).
        pub fn nextWakeMs(app: *const App) ?i64 {
            const state = &app.intercom;
            if (!state.enabled) return null;
            const slots = state.slots orelse return null;
            var earliest: ?i64 = null;
            for (slots) |*slot| {
                if (!slot.active) continue;
                if (slot.debounce.deadlineMs()) |d| {
                    earliest = if (earliest) |cur| @min(cur, d) else d;
                }
                if (slot.watches) |w| {
                    if (!w.isEmpty()) {
                        const d = slot.watches_next_probe_ms;
                        earliest = if (earliest) |cur| @min(cur, d) else d;
                    }
                }
            }
            if (earliest != null and isCloseLatched()) return null;
            return earliest;
        }

        fn turnInFlight(agent: *AppAgent) bool {
            if (comptime agents.hasAgentField(App, "stream")) {
                if (agent.stream.active) return true;
            }
            if (comptime @hasDecl(@TypeOf(agent.worker), "isProcessing")) {
                if (agent.worker.isProcessing()) return true;
            }
            if (comptime @hasDecl(@TypeOf(agent.worker), "queuedPromptCount")) {
                if (agent.worker.queuedPromptCount() > 0) return true;
            }
            return false;
        }

        fn blockedState(agent: *AppAgent) ?intercom.Blocked {
            if (comptime agents.hasAgentField(App, "approval_prompt")) {
                const is_rule_mgmt = if (comptime @hasField(@FieldType(AppAgent, "approval_prompt"), "rule_management"))
                    agent.approval_prompt.rule_management != null
                else
                    false;
                const is_peer_msg = if (comptime @hasDecl(@FieldType(AppAgent, "approval_prompt"), "isPeerMessage"))
                    agent.approval_prompt.isPeerMessage()
                else
                    false;
                if (agent.approval_prompt.isActive() and !is_rule_mgmt and !is_peer_msg) return .permission;
            }
            if (comptime @hasDecl(@TypeOf(agent.worker), "awaitedPermissionRequestId")) {
                if (agent.worker.awaitedPermissionRequestId() != null) return .permission;
            }
            if (comptime agents.hasAgentField(App, "question_prompt")) {
                if (agent.question_prompt.isActive()) {
                    const is_recovery = if (comptime @hasDecl(@TypeOf(agent.worker), "pendingQuestionBatchSource"))
                        agent.worker.pendingQuestionBatchSource() == .route_recovery
                    else
                        false;
                    if (!is_recovery) return .question;
                }
            }
            if (comptime @hasDecl(@TypeOf(agent.worker), "hasPendingQuestionBatch")) {
                if (agent.worker.hasPendingQuestionBatch()) {
                    const is_recovery = if (comptime @hasDecl(@TypeOf(agent.worker), "pendingQuestionBatchSource"))
                        agent.worker.pendingQuestionBatchSource() == .route_recovery
                    else
                        false;
                    if (!is_recovery) return .question;
                }
            }
            if (comptime agents.hasAgentField(App, "approval_prompt") and @hasDecl(@FieldType(AppAgent, "approval_prompt"), "isPeerMessage")) {
                if (agent.approval_prompt.isActive() and agent.approval_prompt.isPeerMessage()) return .hold;
            }
            if (comptime agents.hasAgentField(App, "wait_card_prompt")) {
                if (agent.wait_card_prompt.isActive()) return .hold;
            }
            return null;
        }

        fn hasActivePermissionOrQuestion(_: *const App, agent: *AppAgent) bool {
            const blocked = blockedState(agent) orelse return false;
            return blocked == .permission or blocked == .question;
        }

        fn isChatBusyOrWaiting(app: *App, agent: *AppAgent) bool {
            if (turnInFlight(agent)) return true;
            if (hasActivePermissionOrQuestion(app, agent)) return true;
            if (comptime agents.hasAgentField(App, "wait_card_prompt")) {
                if (agent.wait_card_prompt.isActive()) return true;
            }
            if (comptime agents.hasAgentField(App, "submission")) {
                if (agent.submission.pending != null) return true;
                if (comptime @hasField(@FieldType(AppAgent, "submission"), "compaction_pending")) {
                    if (agent.submission.compaction_pending) return true;
                }
            }
            return false;
        }

        fn isChatMonitoring(app: *const App, agent: *AppAgent) bool {
            if (comptime !agents.hasAgentField(App, "monitors")) return false;
            if (comptime @FieldType(AppAgent, "monitors") == void) return false;
            if (comptime @hasField(App, "monitor_enabled")) {
                if (!app.monitor_enabled) return false;
            }
            return agent.monitors.activity().count > 0;
        }

        fn hasHandoffMail(app: *App, agent: *AppAgent) bool {
            if (comptime @hasField(App, "child_handoffs") and @hasField(App, "permission_state")) {
                return AgentsRuntime.handoffMailWaiting(app, agent);
            }
            if (comptime @hasDecl(App, "handoffMailWaiting")) {
                return app.handoffMailWaiting(agent);
            }
            return false;
        }

        fn isCompacting(agent: *AppAgent) bool {
            if (comptime agents.hasAgentField(App, "submission")) {
                if (comptime @hasField(@FieldType(AppAgent, "submission"), "compaction_pending")) {
                    if (agent.submission.compaction_pending) return true;
                }
            }
            if (comptime @hasDecl(@TypeOf(agent.worker), "contextCompactionStatus")) {
                if (agent.worker.contextCompactionStatus() != .idle) return true;
            }
            return false;
        }

        fn evaluateWatchState(app: *App, slot: *const OfferSlot, agent: *AppAgent) ?intercom.WatchState {
            if (hasActivePermissionOrQuestion(app, agent)) return .blocked;
            if (comptime agents.hasAgentField(App, "wait_card_prompt")) {
                if (agent.wait_card_prompt.isActive()) return null;
            }
            if (comptime agents.hasAgentField(App, "submission")) {
                if (agent.submission.pending != null) return null;
            }
            if (turnInFlight(agent)) return null;
            if (isChatMonitoring(app, agent)) return null;
            if (hasHandoffMail(app, agent)) return null;
            if (isCompacting(agent)) return null;
            if (slot.debounce.active() or slot.drain_retry_needed) return null;
            return .idle;
        }

        fn pollAndDrainSlot(app: *App, slot: *OfferSlot, chat: Chat, scope_dir: std.Io.Dir, awake_now: i64, now: i64, force_scan: bool) void {
            if (!slot.active or isCloseLatched()) return;
            const debounce_due = slot.debounce.ready(awake_now);
            if (awake_now < slot.inbox_next_poll_ms and !debounce_due and !force_scan) return;
            const io = io_mod.getIo();
            slot.inbox_next_poll_ms = awake_now +| inbox_poll_interval_ms;
            const prev_stamp = slot.inbox_stamp;
            const stamp = intercom.pollInboxStamp(io, scope_dir, chat.id);
            const stamp_changed = if (stamp) |cur| (if (prev_stamp) |prev| !prev.eql(cur) else true) else prev_stamp != null;
            const same_second_change = if (stamp_changed) blk: {
                const cur = stamp orelse break :blk false;
                const prev = prev_stamp orelse break :blk false;
                break :blk @divTrunc(cur.mtime_ns, std.time.ns_per_s) == @divTrunc(prev.mtime_ns, std.time.ns_per_s);
            } else false;
            if (stamp_changed) {
                slot.inbox_stamp = stamp;
                debug_trace.logf("intercom", "event=inbox_changed session={s}", .{chat.id});
            }
            if (stamp == null) {
                slot.drain_retry_needed = false;
                slot.debounce.clear();
                return;
            }
            const should_check = stamp_changed or force_scan;
            if (isChatBusyOrWaiting(app, chat.agent) or slot.drain_retry_needed) {
                if (should_check or slot.drain_retry_needed or slot.debounce.active()) {
                    slot.debounce.clear();
                    drainSlot(app, slot, chat, scope_dir, awake_now, now);
                }
                if (same_second_change) slot.drain_retry_needed = true;
                return;
            }
            if (should_check) {
                if (intercom.hasPendingMail(io, scope_dir, chat.id)) {
                    slot.debounce.armOrBump(awake_now);
                } else {
                    slot.debounce.clear();
                    if (same_second_change) slot.drain_retry_needed = true;
                    return;
                }
            }
            if (slot.debounce.ready(awake_now)) {
                slot.debounce.clear();
                drainSlot(app, slot, chat, scope_dir, awake_now, now);
                if (same_second_change) slot.drain_retry_needed = true;
            }
        }

        fn syncWatches(app: *App, slot: *OfferSlot, chat: Chat, scope_dir: std.Io.Dir, awake_now: i64, now: i64) void {
            if (!slot.active or isCloseLatched()) return;
            const io = io_mod.getIo();
            loadWatchesIfNeeded(app.alloc, slot, io, scope_dir, chat.id, awake_now, now);
            const watches = slot.watches orelse return;
            if (watches.isEmpty()) {
                releaseWatchesIfEmpty(app.alloc, slot);
                return;
            }
            if (awake_now >= slot.watches_next_probe_ms) {
                slot.watches_next_probe_ms = awake_now +| intercom.watch_probe_interval_ms;
                var changed = watches.pruneExpired(now);
                if (!watches.isEmpty()) {
                    var snapshot: [intercom.max_idle_watches]intercom.IdleWatch = undefined;
                    const n = watches.count();
                    @memcpy(snapshot[0..n], watches.slice());
                    for (snapshot[0..n]) |*entry| {
                        if (!intercom.watcherAlive(io, scope_dir, entry.watcherId())) {
                            if (watches.remove(entry.watcherId())) changed = true;
                        }
                    }
                }
                if (changed) persistWatches(watches.slice(), io, scope_dir, chat.id);
                if (watches.isEmpty()) {
                    slot.last_watch_state = null;
                    releaseWatchesIfEmpty(app.alloc, slot);
                    return;
                }
            }
            const watch_state = evaluateWatchState(app, slot, chat.agent) orelse {
                slot.last_watch_state = null;
                return;
            };
            if (watches.pruneExpired(now)) {
                persistWatches(watches.slice(), io, scope_dir, chat.id);
                if (watches.isEmpty()) {
                    slot.last_watch_state = null;
                    releaseWatchesIfEmpty(app.alloc, slot);
                    return;
                }
            }
            const from_mode = intercom.SenderMode.parse(chat.mode) orelse slot.last_mode;
            fireWatches(app.alloc, &app.intercom, slot, io, scope_dir, chat.id, from_mode, watch_state, now);
        }

        fn isRestartingOrExiting(app: *const App) bool {
            if (comptime @hasField(App, "should_exit")) {
                if (app.should_exit) return true;
            }
            if (comptime @hasDecl(App, "restartReleasing")) {
                if (app.restartReleasing()) return true;
            }
            return false;
        }

        fn ensureDoorbell(app: *App, io: std.Io, scope_dir: std.Io.Dir) void {
            const state = &app.intercom;
            if (state.doorbell != null or state.doorbell_attempted) return;
            if (isRestartingOrExiting(app)) return;
            state.doorbell_attempted = true;
            const scope_path = resolveScopePath(app.alloc, state, scope_dir);
            state.doorbell = intercom.Doorbell.bind(io, scope_dir, scope_path, io_mod.getenv("TMPDIR")) catch |err| {
                debug_trace.logf("intercom", "event=doorbell_failed err={s}", .{@errorName(err)});
                return;
            };
        }

        fn drainDeferred(app: *App, agent: *AppAgent) bool {
            if (isRestartingOrExiting(app)) return true;
            if (comptime agents.hasAgentField(App, "submission")) {
                if (agent.submission.pending != null) return true;
            }
            if (comptime @hasField(App, "shell") and @hasDecl(@FieldType(App, "shell"), "sessionScrollbackHandoffPending")) {
                if (app.shell.sessionScrollbackHandoffPending()) return true;
            }
            if (comptime @hasField(App, "provider_selection") and @hasField(@FieldType(App, "provider_selection"), "model_requests_blocked")) {
                if (app.provider_selection.model_requests_blocked) return true;
            }
            if (comptime @hasDecl(App, "waitingPromptCredentialHolds")) {
                const on_screen = if (comptime @hasField(App, "agent_on_screen"))
                    if (app.agent_on_screen) |child| &child.agent == agent else agent == &app.main_agent
                else
                    true;
                const view: submission_state.PromptView = if (on_screen) .on_screen else .off_screen;
                if (!app.waitingPromptCredentialHolds(agent, view)) return true;
            }
            return false;
        }

        fn drainSlot(app: *App, slot: *OfferSlot, chat: Chat, scope_dir: std.Io.Dir, awake_now: i64, now: i64) void {
            slot.debounce.clear();
            slot.last_mode = intercom.SenderMode.parse(chat.mode) orelse slot.last_mode;
            if (drainDeferred(app, chat.agent)) {
                slot.drain_retry_needed = true;
                return;
            }
            const io = io_mod.getIo();
            var drain = intercom.DrainSession.open(io, scope_dir, chat.id) orelse {
                slot.drain_retry_needed = true;
                return;
            };
            defer drain.close(io);

            app.intercom.guard_mutex.lockUncancelable(io);
            app.intercom.alloc = app.alloc;
            const guards_opt = ensureGuards(app.alloc, slot);
            app.intercom.guard_mutex.unlock(io);
            const guards = guards_opt orelse {
                slot.drain_retry_needed = true;
                return;
            };
            if (!guards.dedup_seeded) {
                drain.seedDedup(io, &guards.dedup);
                guards.dedup_seeded = true;
            }
            if (awake_now -| guards.last_sweep_ms >= inbox_sweep_interval_ms) {
                drain.sweepExpired(io, scope_dir, now);
                guards.last_sweep_ms = awake_now;
            }

            var pending_buf: [intercom.max_scan_entries]intercom.PendingEntry = undefined;
            const pending = pending_buf[0..drain.listPending(io, &pending_buf)];
            slot.drain_retry_needed = false;
            if (pending.len == 0) return;

            const limit = @min(pending.len, intercom.max_total_pending);
            if (pending.len > intercom.max_total_pending) slot.drain_retry_needed = true;

            var arena = std.heap.ArenaAllocator.init(app.alloc);
            defer arena.deinit();

            const has_batch = comptime @hasDecl(@TypeOf(chat.agent.worker), "beginBatch") and @hasDecl(@TypeOf(chat.agent.worker), "endBatch");
            if (has_batch) chat.agent.worker.beginBatch();
            defer if (has_batch) chat.agent.worker.endBatch();

            var delivered_count: usize = 0;
            var delivered_bytes: usize = 0;

            for (pending[0..limit]) |*entry| {
                _ = arena.reset(.retain_capacity);
                const a = arena.allocator();
                const id16 = intercom.DedupRing.parseHex16(&entry.parsed.msg_id) orelse continue;
                if (guards.dedup.contains(id16) or drain.hasAck(&entry.parsed.msg_id)) {
                    guards.dedup.insert(id16);
                    drain.unlinkDuplicate(entry.name());
                    continue;
                }
                app.intercom.guard_mutex.lockUncancelable(io);
                const is_muted = guards.muted;
                app.intercom.guard_mutex.unlock(io);
                if (is_muted) {
                    if (!rejectEntry(&drain, io, guards, id16, entry.name(), &entry.parsed.msg_id, .peer_muted, null, chat.id, now)) {
                        slot.drain_retry_needed = true;
                    }
                    continue;
                }
                if (slot.holds) |holds| {
                    if (holds.containsMsgId(&entry.parsed.msg_id)) continue;
                }
                const msg = switch (drain.readMessage(a, io, entry)) {
                    .read_error => {
                        slot.drain_retry_needed = true;
                        continue;
                    },
                    .invalid => {
                        if (!rejectEntry(&drain, io, guards, id16, entry.name(), &entry.parsed.msg_id, .invalid, null, chat.id, now)) {
                            slot.drain_retry_needed = true;
                        }
                        continue;
                    },
                    .hop_limit => {
                        if (!rejectEntry(&drain, io, guards, id16, entry.name(), &entry.parsed.msg_id, .hop_limit, null, chat.id, now)) {
                            slot.drain_retry_needed = true;
                        }
                        continue;
                    },
                    .ok => |m| m,
                };

                const is_cli = msg.source == .cli or std.mem.eql(u8, msg.from_id, "cli");
                const valid_envelope = std.mem.eql(u8, msg.to_id, chat.id) and
                    !std.mem.eql(u8, msg.from_id, chat.id) and
                    std.mem.eql(u8, msg.host, app.intercom.host());

                const recipient_class = intercom.PeerClass.classifyMode(chat.mode);
                var sender_info: SenderTrust = .{};
                var effective_sender_class: ?intercom.PeerClass = null;
                var hold_reason: ?intercom.HoldReason = null;
                if (valid_envelope) {
                    sender_info = resolveSenderTrust(app.alloc, io, scope_dir, chat.id, app.intercom.host(), msg, app.workspace_root);
                    const claimed_class = intercom.PeerClass.classifyMode(msg.from_mode.label());
                    effective_sender_class = if (is_cli)
                        .prompting
                    else
                        intercom.PeerClass.effectiveSender(claimed_class, sender_info.class);
                    const cross_class = recipient_class == null or effective_sender_class == null or effective_sender_class != recipient_class;
                    const untrusted_folder = !cross_class and sender_info.cross_folder and workspaceUntrustedForPeer(app, a);
                    if (cross_class) {
                        hold_reason = .cross_class;
                    } else if (untrusted_folder) {
                        hold_reason = .untrusted_folder;
                    }
                    if (hold_reason != null and !is_cli) {
                        if (sender_info.started_ms) |started_ms| {
                            if (effective_sender_class) |sc| {
                                if (recipient_class) |rc| {
                                    if (slot.grants) |grants| {
                                        if (grants.contains(msg.from_id, started_ms, sc, rc)) {
                                            hold_reason = null;
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                const counts = chat.agent.worker.queuedPeerMessageCounts(msg.from_id);
                const queue_full = counts.total >= intercom.max_total_pending or counts.sender >= intercom.max_sender_pending;

                app.intercom.guard_mutex.lockUncancelable(io);
                const guard_rejection = guards.checkInboundGuards(.{
                    .valid_envelope = valid_envelope,
                    .hop = msg.hop,
                    .cross_class = hold_reason == .cross_class,
                    .untrusted_folder = hold_reason == .untrusted_folder,
                    .sender_id = msg.from_id,
                    .now_ms = awake_now,
                    .queue_full = queue_full,
                });
                app.intercom.guard_mutex.unlock(io);
                if (guard_rejection) |rej| {
                    if (rej.reason == .cross_class or rej.reason == .untrusted_folder) {
                        const reason: intercom.HoldReason = if (rej.reason == .cross_class) .cross_class else .untrusted_folder;
                        if (!enqueueHeldEntry(app, slot, chat, entry.*, reason, sender_info.started_ms, effective_sender_class, recipient_class, msg.from_mode.label(), is_cli)) {
                            slot.drain_retry_needed = true;
                        }
                        continue;
                    }
                    if (!rejectEntry(&drain, io, guards, id16, entry.name(), &entry.parsed.msg_id, rej.reason, rej.retry_after_ms, chat.id, now)) {
                        slot.drain_retry_needed = true;
                    }
                    continue;
                }

                if (delivered_count > 0 and delivered_bytes +| msg.body.len > intercom.max_drain_batch_bytes) {
                    slot.drain_retry_needed = true;
                    break;
                }

                switch (deliverPeerMessage(app, a, io, scope_dir, &drain, slot, guards, chat.id, chat.agent, entry, id16, msg, awake_now, now)) {
                    .delivered => {
                        delivered_count += 1;
                        delivered_bytes +|= msg.body.len;
                    },
                    .rejected_continue => continue,
                    .deferred_stop => break,
                }
            }
        }

        const DeliverOutcome = enum { delivered, rejected_continue, deferred_stop };

        fn deliverPeerMessage(
            app: *App,
            a: Allocator,
            io: std.Io,
            scope_dir: std.Io.Dir,
            drain: *const intercom.DrainSession,
            slot: *OfferSlot,
            guards: *intercom.PeerGuardState,
            chat_id: []const u8,
            agent: *AppAgent,
            entry: *const intercom.PendingEntry,
            id16: [16]u8,
            msg: intercom.SpoolMessage,
            awake_now: i64,
            now: i64,
        ) DeliverOutcome {
            switch (agent.worker.tryReservePeerMessage()) {
                .deferred => {
                    slot.drain_retry_needed = true;
                    return .deferred_stop;
                },
                .queue_full => {
                    if (!rejectEntry(drain, io, guards, id16, entry.name(), &entry.parsed.msg_id, .queue_full, null, chat_id, now)) {
                        slot.drain_retry_needed = true;
                    }
                    return .rejected_continue;
                },
                .reserved => {},
            }

            const framed = agent_frame.peerMessage(a, .{
                .name = msg.from_name,
                .peer_id = msg.from_id,
                .message_id = msg.msg_id,
                .text = msg.body,
            }) catch |err| {
                agent.worker.releasePeerMessage();
                switch (err) {
                    error.InvalidPeerMessage => {
                        if (!rejectEntry(drain, io, guards, id16, entry.name(), &entry.parsed.msg_id, .invalid, null, chat_id, now)) {
                            slot.drain_retry_needed = true;
                        }
                        return .rejected_continue;
                    },
                    error.OutOfMemory => {
                        slot.drain_retry_needed = true;
                        return .deferred_stop;
                    },
                }
            };

            app.postAgentMessageWithTaint(agent, framed, .peer, .message, true) catch |err| {
                debug_trace.logf("intercom", "event=post_failed session={s} err={s}", .{ chat_id, @errorName(err) });
                slot.drain_retry_needed = true;
                return .deferred_stop;
            };

            if (comptime agents.hasAgentField(App, "session_persistence") and @hasField(@FieldType(AppAgent, "session_persistence"), "v2")) {
                if (agent.session_persistence.v2) |v2| {
                    const V2 = @TypeOf(v2);
                    const V2Base = if (@typeInfo(V2) == .pointer) std.meta.Child(V2) else V2;
                    if (comptime @hasDecl(V2Base, "syncWritten")) {
                        v2.syncWritten() catch |err| {
                            debug_trace.logf("intercom", "event=sync_failed session={s} err={s}", .{ chat_id, @errorName(err) });
                            slot.drain_retry_needed = true;
                            return .deferred_stop;
                        };
                    }
                }
            }

            const ack_res = drain.ackAndUnlink(io, entry.name(), .{
                .msg_id = msg.msg_id,
                .status = .delivered,
                .at_ms = now,
            }) catch |err| {
                debug_trace.logf("intercom", "event=ack_failed session={s} err={s}", .{ chat_id, @errorName(err) });
                slot.drain_retry_needed = true;
                return .deferred_stop;
            };
            app.intercom.guard_mutex.lockUncancelable(io);
            guards.noteDelivered(id16, msg.from_id, msg.hop, awake_now);
            app.intercom.guard_mutex.unlock(io);
            latchPeerSeen(agent);
            if (msg.notify_when_idle and msg.source == .intercom and blockedState(agent) != .hold) {
                loadWatchesIfNeeded(app.alloc, slot, io, scope_dir, chat_id, awake_now, now);
                if (ensureWatches(app.alloc, slot, awake_now)) |watches| {
                    if (watches.arm(msg.from_id, now)) {
                        slot.last_watch_state = null;
                        persistWatches(watches.slice(), io, scope_dir, chat_id);
                    } else {
                        releaseWatchesIfEmpty(app.alloc, slot);
                    }
                }
            }
            debug_trace.logf("intercom", "event=delivered session={s} bytes={d} hop={d} ack={s}", .{ chat_id, msg.body.len, msg.hop, @tagName(ack_res) });
            return .delivered;
        }

        fn workspaceUntrustedForPeer(app: *App, a: Allocator) bool {
            if (comptime @hasDecl(App, "workspaceUntrustedForPeer")) {
                return app.workspaceUntrustedForPeer();
            }
            if ((hooks_trust.resolvedFolderRefusal(a, app.workspace_root) catch return true) != null) {
                return true;
            }
            if (comptime @hasField(App, "user_hooks") and @FieldType(App, "user_hooks") != void) {
                if (app.user_hooks) |*hooks_rt| {
                    if (hooks_rt.enabled) {
                        const io = io_mod.getIo();
                        hooks_rt.mutex.lockUncancelable(io);
                        defer hooks_rt.mutex.unlock(io);
                        if (hooks_rt.current) |shared| {
                            const snap = &shared.snapshot;
                            if (folderRequiresPeerHold(false, snap.trust_refused, snap.countInState(.waits_for_trust), snap.countInState(.changed), false)) {
                                return true;
                            }
                        }
                    }
                }
            }
            if (comptime @hasField(App, "mcp") and @hasDecl(@FieldType(App, "mcp"), "leaseHost")) {
                if (app.mcp.leaseHost()) |lease| {
                    defer lease.deinit();
                    if (folderRequiresPeerHold(false, false, 0, 0, app_mcp_runtime.needsTrustLine(lease.host.runtime.servers()))) return true;
                }
            }
            return false;
        }

        fn openChats(app: *App, buf: *[max_chats]Chat) []const Chat {
            var count: usize = 0;
            if (AgentsRuntime.firstOpen(app)) addChat(app, buf, &count, &app.main_agent, null);
            for (app.child_agents.items) |child| {
                if (child.agent.role != .instance) continue;
                addChat(app, buf, &count, &child.agent, child);
            }
            return buf[0..count];
        }

        fn addChat(app: *App, buf: *[max_chats]Chat, count: *usize, agent: *AppAgent, child: anytype) void {
            if (count.* == buf.len) return;
            const id = SessionRuntime.activeSessionId(agent) orelse return;
            if (!intercom.validId(id)) return;
            const mode: types.PermissionMode = agent.permission_mode orelse .ask;
            buf[count.*] = .{
                .id = id,
                .title = SessionRuntime.cachedSessionTitle(agent) orelse "",
                .mode = mode.label(),
                .state = if (AgentsRuntime.instanceBusy(app, child)) .working else .idle,
                .agent = agent,
            };
            count.* += 1;
        }

        fn findChat(chats: []const Chat, id: []const u8) ?Chat {
            for (chats) |chat| if (std.mem.eql(u8, chat.id, id)) return chat;
            return null;
        }

        fn openFolderIfReady(app: *App, awake_now: i64) ?intercom.ScopeDirs {
            const state = &app.intercom;
            if (state.dirs) |dirs| return dirs;
            if (awake_now < state.folder_retry_at_ms) return null;
            if (state.scope_len == 0) {
                var tmp_scope: [intercom.max_scope_bytes]u8 = undefined;
                const scope = intercom.scopeId(&tmp_scope) orelse {
                    scheduleFolderRetry(state, awake_now, "NoScope");
                    return null;
                };
                const io = io_mod.getIo();
                state.guard_mutex.lockUncancelable(io);
                @memcpy(state.scope_buf[0..scope.len], scope);
                state.scope_len = scope.len;
                state.guard_mutex.unlock(io);
            }
            const dirs = openScopeFolder(state.scope_buf[0..state.scope_len]) catch |err| {
                scheduleFolderRetry(state, awake_now, @errorName(err));
                return null;
            };
            var tmp_host: [intercom.max_host_bytes]u8 = undefined;
            const host_slice = intercom.hostName(&tmp_host);
            const now_ms = io_mod.milliTimestamp();
            const io = io_mod.getIo();
            {
                state.guard_mutex.lockUncancelable(io);
                defer state.guard_mutex.unlock(io);
                @memcpy(state.host_buf[0..host_slice.len], host_slice);
                state.host_len = host_slice.len;
                state.started_ms = now_ms;
                state.dirs = dirs;
                state.alloc = app.alloc;
            }
            {
                state.probe_mutex.lockUncancelable(io);
                defer state.probe_mutex.unlock(io);
            }
            _ = resolveScopePath(app.alloc, state, dirs.scope);
            state.folder_backoff_ms = retry_after_ms;
            return dirs;
        }

        fn hasPeerSeenField() bool {
            if (!agents.hasAgentField(App, "session")) return false;
            const Sess = @FieldType(AppAgent, "session");
            if (!@hasField(Sess, "agent")) return false;
            return @hasField(@FieldType(Sess, "agent"), "peer_seen");
        }

        fn isPeerSeen(agent: *const AppAgent) bool {
            if (comptime !hasPeerSeenField()) return true;
            return agent.session.agent.peer_seen.load(.acquire);
        }

        fn latchPeerSeen(agent: *AppAgent) void {
            if (comptime !hasPeerSeenField()) return;
            agent.session.agent.peer_seen.store(true, .release);
        }

        fn probePeersForLatch(
            alloc: Allocator,
            state: *State,
            io: std.Io,
            dir: std.Io.Dir,
            chats: []const Chat,
            awake_now: i64,
        ) void {
            if (comptime !hasPeerSeenField()) return;
            var any_unseen = false;
            for (chats) |chat| {
                if (!isPeerSeen(chat.agent)) {
                    any_unseen = true;
                    break;
                }
            }
            if (!any_unseen) return;
            if (chats.len >= 2) {
                for (chats) |chat| latchPeerSeen(chat.agent);
                return;
            }
            if (awake_now < state.peer_probe_next_ms) return;
            state.peer_probe_next_ms = awake_now +| peer_probe_interval_ms;
            const stamp = intercom.dirStamp(dir) orelse return;
            if (state.scope_stamp) |prev| {
                if (prev.eql(stamp)) return;
            }
            state.scope_stamp = stamp;
            var scanned = intercom.scan(alloc, io, dir, .{
                .self_id = chats[0].id,
                .host = state.host(),
                .prune_stale = false,
            }) catch return;
            defer scanned.deinit();
            if (scanned.found.len > 0) latchPeerSeen(chats[0].agent);
        }

        /// Builds a per-instance `session_message` capability handle, or `null`
        /// for subagents or sessions without a valid active session id.
        pub fn sessionMessageHandle(app: *App, agent: *AppAgent) if (tool_dispatch.session_message_supported) ?tool_dispatch.SessionMessageHandle else void {
            if (comptime !tool_dispatch.session_message_supported) return;
            if (comptime agents.hasAgentField(App, "role")) {
                if (agent.role != .instance) return null;
            }
            const self_id = SessionRuntime.activeSessionId(agent) orelse return null;
            if (!intercom.validId(self_id) or std.mem.eql(u8, self_id, "cli")) return null;
            return .{
                .ctx = &app.intercom,
                .self_id = self_id,
                .peer_seen = if (comptime hasPeerSeenField()) &agent.session.agent.peer_seen else null,
                .execute_fn = toolExecuteFn,
            };
        }
    };
}

fn peerStateLabel(entry: intercom.Contact) []const u8 {
    if (entry.blocked) |reason| return switch (reason) {
        .permission => "needs approval",
        .question => "has a question",
        .hold => "waiting",
    };
    return switch (entry.state) {
        .working => "working",
        .idle => "idle",
    };
}

fn buildPeerSnapshot(alloc: Allocator, found: []const intercom.Contact, self_id: ?[]const u8) Allocator.Error!PeerSnapshot {
    var snap: PeerSnapshot = .{ .arena = .init(alloc) };
    errdefer snap.arena.deinit();
    const arena = snap.arena.allocator();
    if (found.len == 0) return snap;
    var list: std.ArrayList(PeerEntry) = .empty;
    try list.ensureTotalCapacity(arena, found.len);
    var handle_buf: [intercom.max_handle_bytes]u8 = undefined;
    for (found, 0..) |entry, idx| {
        var collides = if (self_id) |own| intercom.sameBaseHandle(entry.id, own) else false;
        if (!collides) {
            for (found, 0..) |other, other_idx| {
                if (idx == other_idx) continue;
                if (!std.mem.eql(u8, entry.id, other.id) and intercom.sameBaseHandle(entry.id, other.id)) {
                    collides = true;
                    break;
                }
            }
        }
        const formatted = intercom.formatHandle(entry.id, collides, &handle_buf) orelse continue;
        // check_alloc_literals: all duplicated slices live in `snap.arena`, freed on `errdefer` or `PeerSnapshot.deinit`.
        list.appendAssumeCapacity(.{
            .id = try arena.dupe(u8, entry.id),
            .handle = try arena.dupe(u8, formatted),
            .folder = try arena.dupe(u8, entry.folder),
            .host = try arena.dupe(u8, entry.host),
            .mode = try arena.dupe(u8, entry.mode),
            .state_label = peerStateLabel(entry),
            .title = try arena.dupe(u8, entry.title),
            .activity_ms = entry.activity_ms,
        });
    }
    snap.entries = list.items;
    return snap;
}

fn resolveScopePath(alloc: Allocator, state: *State, scope_dir: std.Io.Dir) []const u8 {
    if (state.scope_path_len > 0) return state.scope_path_buf[0..state.scope_path_len];
    if (state.scope_path_overflow) return "";
    const resolved = io_mod.dirRealpathAlloc(alloc, scope_dir, ".") catch return "";
    defer alloc.free(resolved);
    if (resolved.len <= state.scope_path_buf.len) {
        @memcpy(state.scope_path_buf[0..resolved.len], resolved);
        state.scope_path_len = @intCast(resolved.len);
        return state.scope_path_buf[0..state.scope_path_len];
    }
    state.scope_path_overflow = true;
    return "";
}

fn resetSlot(alloc: Allocator, slot: *OfferSlot) void {
    if (slot.guards) |g| alloc.destroy(g);
    if (slot.receipts) |r| alloc.destroy(r);
    if (slot.watches) |w| alloc.destroy(w);
    if (slot.holds) |h| alloc.destroy(h);
    if (slot.grants) |g| alloc.destroy(g);
    slot.* = .{};
}

fn ensureHolds(alloc: Allocator, slot: *OfferSlot) ?*HoldQueue {
    if (slot.holds) |h| return h;
    const h = alloc.create(HoldQueue) catch return null;
    h.* = .{};
    slot.holds = h;
    return h;
}

fn releaseHoldsIfEmpty(alloc: Allocator, slot: *OfferSlot) void {
    const h = slot.holds orelse return;
    if (!h.isEmpty()) return;
    alloc.destroy(h);
    slot.holds = null;
}

fn clearSlotHolds(alloc: Allocator, slot: *OfferSlot) void {
    const h = slot.holds orelse return;
    alloc.destroy(h);
    slot.holds = null;
}

fn ensureGrants(alloc: Allocator, slot: *OfferSlot) ?*intercom.PeerGrantSet {
    if (slot.grants) |g| return g;
    const g = alloc.create(intercom.PeerGrantSet) catch return null;
    g.* = .{};
    slot.grants = g;
    return g;
}

fn clearSlotGrants(alloc: Allocator, slot: *OfferSlot) void {
    const g = slot.grants orelse return;
    alloc.destroy(g);
    slot.grants = null;
}

fn formatPeerLabel(from_id: []const u8, is_cli: bool, buf: *[intercom.max_handle_bytes + 1]u8) []const u8 {
    if (is_cli or std.mem.eql(u8, from_id, "cli")) return "cli";
    var handle_buf: [intercom.max_handle_bytes]u8 = undefined;
    const handle = intercom.formatHandle(from_id, false, &handle_buf) orelse from_id;
    return std.mem.print(buf, "@{s}", .{handle}) catch "peer";
}

fn holdReasonToPrompt(reason: intercom.HoldReason) approval_prompt.PeerMessageReason {
    return switch (reason) {
        .cross_class => .cross_class,
        .untrusted_folder => .untrusted_folder,
    };
}

fn folderRequiresPeerHold(
    folder_refused: bool,
    hooks_trust_refused: bool,
    hooks_waits_for_trust: usize,
    hooks_changed: usize,
    mcp_waiting_approval: bool,
) bool {
    return folder_refused or hooks_trust_refused or hooks_waits_for_trust > 0 or hooks_changed > 0 or mcp_waiting_approval;
}

fn lockAndResetSlot(state: *State, io: std.Io, fallback_alloc: Allocator, slot: *OfferSlot) void {
    state.guard_mutex.lockUncancelable(io);
    defer state.guard_mutex.unlock(io);
    resetSlot(state.alloc orelse fallback_alloc, slot);
}

fn ensureGuards(alloc: Allocator, slot: *OfferSlot) ?*intercom.PeerGuardState {
    if (slot.guards) |g| return g;
    const g = alloc.create(intercom.PeerGuardState) catch return null;
    g.* = .{};
    slot.guards = g;
    return g;
}

fn ensureReceipts(alloc: Allocator, slot: *OfferSlot) ?*intercom.SentReceiptCache {
    if (slot.receipts) |r| return r;
    const r = alloc.create(intercom.SentReceiptCache) catch return null;
    r.len = 0;
    r.next_seq = 1;
    slot.receipts = r;
    return r;
}

fn ensureWatches(alloc: Allocator, slot: *OfferSlot, awake_now: i64) ?*intercom.WatchSet {
    if (slot.watches) |w| return w;
    const w = alloc.create(intercom.WatchSet) catch return null;
    w.* = .{};
    slot.watches = w;
    slot.watches_next_probe_ms = awake_now +| intercom.watch_probe_interval_ms;
    return w;
}

fn releaseWatchesIfEmpty(alloc: Allocator, slot: *OfferSlot) void {
    const w = slot.watches orelse return;
    if (!w.isEmpty()) return;
    alloc.destroy(w);
    slot.watches = null;
}

fn loadWatchesIfNeeded(
    alloc: Allocator,
    slot: *OfferSlot,
    io: std.Io,
    scope_dir: std.Io.Dir,
    session_id: []const u8,
    awake_now: i64,
    now: i64,
) void {
    if (slot.watches_loaded) return;
    slot.watches_loaded = true;
    var loaded_buf: [intercom.max_idle_watches]intercom.IdleWatch = undefined;
    const count = intercom.loadWatches(io, scope_dir, session_id, &loaded_buf, now);
    if (count == 0) return;
    const watches = alloc.create(intercom.WatchSet) catch return;
    watches.* = .{};
    for (loaded_buf[0..count]) |entry| watches.insertLoaded(entry);
    slot.watches = watches;
    slot.watches_next_probe_ms = awake_now;
}

fn persistWatches(watches: []const intercom.IdleWatch, io: std.Io, scope_dir: std.Io.Dir, session_id: []const u8) void {
    intercom.saveWatches(io, scope_dir, session_id, watches) catch |err| {
        debug_trace.logf("intercom", "event=watch_save_failed session={s} err={s}", .{ session_id, @errorName(err) });
    };
}

fn watchStateBody(state: intercom.WatchState) []const u8 {
    return switch (state) {
        .blocked => "Session is now blocked.",
        .idle => "Session is now idle.",
        .closed => "Session is now closed.",
    };
}

fn fireWatches(
    alloc: Allocator,
    state: *const State,
    slot: *OfferSlot,
    io: std.Io,
    scope_dir: std.Io.Dir,
    session_id: []const u8,
    from_mode: intercom.SenderMode,
    watch_state: intercom.WatchState,
    now: i64,
) void {
    const watches = slot.watches orelse return;
    if (watches.isEmpty()) {
        releaseWatchesIfEmpty(alloc, slot);
        return;
    }
    var pending: [intercom.max_idle_watches]intercom.IdleWatch = undefined;
    const count = watches.takeAll(&pending);
    slot.last_watch_state = watch_state;
    releaseWatchesIfEmpty(alloc, slot);
    persistWatches(&.{}, io, scope_dir, session_id);
    const sent_ms = @max(now, 0);
    var handle_buf: [intercom.max_handle_bytes]u8 = undefined;
    const from_name = intercom.formatHandle(session_id, false, &handle_buf) orelse session_id;
    const host = if (state.host().len > 0) state.host() else "unknown";
    for (pending[0..count]) |*entry| {
        if (entry.isExpired(now)) continue;
        const event: intercom.WatchEvent = .{
            .watcher_id = entry.watcherId(),
            .state = watch_state,
        };
        var msg_id_buf: [intercom.msg_id_bytes]u8 = undefined;
        intercom.randomHex32(io, &msg_id_buf);
        const enq = intercom.spoolEnqueue(io, scope_dir, .{
            .msg_id = &msg_id_buf,
            .source = .intercom,
            .from_id = session_id,
            .from_name = from_name,
            .from_mode = from_mode,
            .to_id = event.watcher_id,
            .sent_ms = sent_ms,
            .hop = 0,
            .host = host,
            .body = watchStateBody(event.state),
            .notify_when_idle = false,
        }, sent_ms) catch {
            // Best-effort one-shot watch notice: ignore Busy, queue_full, or I/O errors so callers never block or loop.
            debug_trace.logf("intercom", "event=watch_fired session={s} state={s}", .{ session_id, @tagName(event.state) });
            continue;
        };
        if (enq == .queued) {
            ringWatcherDoorbell(alloc, io, scope_dir, session_id, host, event.watcher_id);
        }
        debug_trace.logf("intercom", "event=watch_fired session={s} state={s}", .{ session_id, @tagName(event.state) });
    }
}

fn ringWatcherDoorbell(
    alloc: Allocator,
    io: std.Io,
    scope_dir: std.Io.Dir,
    self_id: []const u8,
    host: []const u8,
    watcher_id: []const u8,
) void {
    var scanned = intercom.scan(alloc, io, scope_dir, .{
        .self_id = self_id,
        .host = host,
        .prune_stale = false,
    }) catch return;
    defer scanned.deinit();
    for (scanned.found) |entry| {
        if (!std.mem.eql(u8, entry.id, watcher_id)) continue;
        if (entry.doorbell) |db_path| intercom.ringDoorbell(db_path);
        return;
    }
}

fn fireClosedWatches(alloc: Allocator, state: *const State, slot: *OfferSlot, io: std.Io, scope_dir: std.Io.Dir, now: i64) void {
    fireWatches(alloc, state, slot, io, scope_dir, slot.offer.chatId(), slot.last_mode, .closed, now);
}

fn findActiveSlot(state: *const State, session_id: []const u8) ?*OfferSlot {
    const slots = state.slots orelse return null;
    for (slots) |*slot| {
        if (slot.active and std.mem.eql(u8, slot.offer.chatId(), session_id)) return slot;
    }
    return null;
}

const SenderTrust = struct {
    class: ?intercom.PeerClass = null,
    started_ms: ?i64 = null,
    cross_folder: bool = true,
};

fn resolveSenderTrust(
    alloc: Allocator,
    io: std.Io,
    scope_dir: std.Io.Dir,
    self_id: []const u8,
    host: []const u8,
    msg: intercom.SpoolMessage,
    workspace_root: []const u8,
) SenderTrust {
    if (msg.source == .cli) return .{ .class = .prompting, .started_ms = null, .cross_folder = true };
    var scanned = intercom.scan(alloc, io, scope_dir, .{
        .self_id = self_id,
        .host = host,
        .prune_stale = false,
    }) catch return .{};
    defer scanned.deinit();
    for (scanned.found) |entry| {
        if (!std.mem.eql(u8, entry.id, msg.from_id)) continue;
        if (!std.mem.eql(u8, entry.host, host)) return .{};
        return .{
            .class = intercom.PeerClass.classifyMode(entry.mode),
            .started_ms = entry.started_ms,
            .cross_folder = !std.mem.eql(u8, entry.folder, workspace_root),
        };
    }
    return .{};
}

fn rejectEntry(
    drain: *const intercom.DrainSession,
    io: std.Io,
    guards: ?*intercom.PeerGuardState,
    id16: [16]u8,
    file_name: []const u8,
    msg_id: []const u8,
    reason: intercom.RejectReason,
    retry_delay_ms: ?u32,
    session_id: []const u8,
    now: i64,
) bool {
    const status: intercom.AckStatus = switch (reason.ackStatus()) {
        .denied => .denied,
        .rejected => .rejected,
    };
    _ = drain.ackAndUnlink(io, file_name, .{
        .msg_id = msg_id,
        .status = status,
        .reason = reason.label(),
        .at_ms = now,
    }) catch |err| {
        debug_trace.logf("intercom", "event=reject_ack_failed session={s} reason={s} err={s}", .{ session_id, reason.label(), @errorName(err) });
        return false;
    };
    if (guards) |g| g.dedup.insert(id16);
    debug_trace.logf("intercom", "event=rejected session={s} reason={s} retry_after_ms={d}", .{ session_id, reason.label(), retry_delay_ms orelse 0 });
    return true;
}

fn drainMutedSlot(
    slot: *OfferSlot,
    guards: ?*intercom.PeerGuardState,
    session_id: []const u8,
    scope_dir: std.Io.Dir,
    now: i64,
) void {
    const io = io_mod.getIo();
    var drain = intercom.DrainSession.open(io, scope_dir, session_id) orelse {
        slot.drain_retry_needed = true;
        return;
    };
    defer drain.close(io);
    if (guards) |g| {
        if (!g.dedup_seeded) {
            drain.seedDedup(io, &g.dedup);
            g.dedup_seeded = true;
        }
    }
    var pending_buf: [intercom.max_scan_entries]intercom.PendingEntry = undefined;
    const pending = pending_buf[0..drain.listPending(io, &pending_buf)];
    slot.drain_retry_needed = pending.len > intercom.max_total_pending;
    const limit = @min(pending.len, intercom.max_total_pending);
    for (pending[0..limit]) |*entry| {
        const id16 = intercom.DedupRing.parseHex16(&entry.parsed.msg_id) orelse continue;
        const seen = (if (guards) |g| g.dedup.contains(id16) else false) or drain.hasAck(&entry.parsed.msg_id);
        if (seen) {
            if (guards) |g| g.dedup.insert(id16);
            drain.unlinkDuplicate(entry.name());
            continue;
        }
        if (!rejectEntry(&drain, io, guards, id16, entry.name(), &entry.parsed.msg_id, .peer_muted, null, session_id, now)) {
            slot.drain_retry_needed = true;
        }
    }
}

fn withdrawInvalidFolder(alloc: Allocator, state: *State, io: std.Io, folder: []const u8) void {
    var snapshot_dirty = false;
    if (state.slots) |slots| {
        for (slots) |*slot| {
            if (slot.active) {
                if (state.dirs) |dirs| {
                    debug_trace.logf("intercom", "event=withdrawn session={s} by=invalid_folder", .{slot.offer.chatId()});
                    slot.offer.withdraw(io, dirs.scope);
                }
                lockAndResetSlot(state, io, alloc, slot);
                snapshot_dirty = true;
            } else if (slot.retry_id_len > 0 or slot.guards != null or slot.receipts != null or slot.watches != null or slot.holds != null or slot.grants != null) {
                lockAndResetSlot(state, io, alloc, slot);
            }
        }
    }
    if (snapshot_dirty) {
        if (state.dirs) |dirs| _ = publishCloseSnapshot(dirs.scope, state.slots);
    }
    const hash = std.hash.Wyhash.hash(0, folder);
    if (state.invalid_folder_hash != hash or state.invalid_folder_len != folder.len) {
        state.invalid_folder_hash = hash;
        state.invalid_folder_len = folder.len;
        debug_trace.logf("intercom", "event=folder_invalid", .{});
    }
}

fn scheduleFolderRetry(state: *State, awake_now: i64, err_name: []const u8) void {
    state.folder_retry_at_ms = awake_now +| state.folder_backoff_ms;
    state.folder_backoff_ms = @min(state.folder_backoff_ms *| 2, max_folder_backoff_ms);
    debug_trace.logf("intercom", "event=folder_failed err={s}", .{err_name});
}

fn ensureSlots(alloc: Allocator, state: *State, awake_now: i64) ?*[max_chats]OfferSlot {
    if (state.slots) |slots| return slots;
    if (awake_now < state.folder_retry_at_ms) return null;
    const slots = alloc.create([max_chats]OfferSlot) catch |err| {
        scheduleFolderRetry(state, awake_now, @errorName(err));
        return null;
    };
    // Loop initialization avoids emitting a ~21 KiB `.rodata` blob from `@splat`.
    for (slots) |*slot| slot.* = .{};
    const io = io_mod.getIo();
    state.guard_mutex.lockUncancelable(io);
    state.alloc = alloc;
    state.slots = slots;
    state.guard_mutex.unlock(io);
    return slots;
}

fn slotFor(alloc: Allocator, slots: *[max_chats]OfferSlot, io: std.Io, dir: std.Io.Dir, id: []const u8, awake_now: i64, created: *bool) ?*OfferSlot {
    return slotForGuarded(null, alloc, slots, io, dir, id, awake_now, created);
}

fn slotForGuarded(guard_mutex: ?*std.Io.Mutex, alloc: Allocator, slots: *[max_chats]OfferSlot, io: std.Io, dir: std.Io.Dir, id: []const u8, awake_now: i64, created: *bool) ?*OfferSlot {
    var retry_slot: ?*OfferSlot = null;
    var empty_slot: ?*OfferSlot = null;
    var oldest_retry_slot: ?*OfferSlot = null;
    for (slots) |*slot| {
        if (slot.active) {
            if (std.mem.eql(u8, slot.offer.chatId(), id)) return slot;
        } else if (slot.matchesRetryId(id)) {
            retry_slot = slot;
        } else if (slot.retry_id_len == 0) {
            if (empty_slot == null) empty_slot = slot;
        } else if (awake_now >= slot.retry_at_ms) {
            if (oldest_retry_slot == null or slot.retry_at_ms < oldest_retry_slot.?.retry_at_ms) {
                oldest_retry_slot = slot;
            }
        }
    }
    if (retry_slot) |slot| {
        if (awake_now < slot.retry_at_ms) return null;
    }
    const slot = retry_slot orelse empty_slot orelse oldest_retry_slot orelse return null;
    const prev_backoff = if (retry_slot != null) slot.backoff_ms else retry_after_ms;
    const offer = intercom.Offer.take(io, dir, id) catch |err| {
        if (guard_mutex) |m| m.lockUncancelable(io);
        if (retry_slot == null) {
            if (slot.guards) |g| {
                alloc.destroy(g);
                slot.guards = null;
            }
            if (slot.receipts) |r| {
                alloc.destroy(r);
                slot.receipts = null;
            }
            if (slot.watches) |w| {
                alloc.destroy(w);
                slot.watches = null;
            }
            if (slot.holds) |h| {
                alloc.destroy(h);
                slot.holds = null;
            }
            if (slot.grants) |g| {
                alloc.destroy(g);
                slot.grants = null;
            }
            slot.watches_loaded = false;
            slot.watches_next_probe_ms = 0;
            slot.last_watch_state = null;
            slot.debounce.clear();
            slot.drain_retry_needed = false;
        }
        slot.setRetry(id, awake_now +| retry_after_ms);
        slot.backoff_ms = prev_backoff;
        if (guard_mutex) |m| m.unlock(io);
        debug_trace.logf("intercom", "event=offer_failed session={s} err={s}", .{ id, @errorName(err) });
        return null;
    };
    if (guard_mutex) |m| m.lockUncancelable(io);
    const prev_guards = if (retry_slot != null) slot.guards else null;
    const prev_receipts = if (retry_slot != null) slot.receipts else null;
    const prev_watches = if (retry_slot != null) slot.watches else null;
    const prev_holds = if (retry_slot != null) slot.holds else null;
    const prev_grants = if (retry_slot != null) slot.grants else null;
    const prev_watches_loaded = if (retry_slot != null) slot.watches_loaded else false;
    const prev_watches_next_probe_ms = if (retry_slot != null) slot.watches_next_probe_ms else 0;
    const prev_last_watch_state = if (retry_slot != null) slot.last_watch_state else null;
    const prev_last_mode = if (retry_slot != null) slot.last_mode else .ask;
    if (retry_slot == null) {
        if (slot.guards) |g| alloc.destroy(g);
        if (slot.receipts) |r| alloc.destroy(r);
        if (slot.watches) |w| alloc.destroy(w);
        if (slot.holds) |h| alloc.destroy(h);
        if (slot.grants) |g| alloc.destroy(g);
    }
    slot.* = .{
        .active = true,
        .offer = offer,
        .record = .{},
        .retry_at_ms = 0,
        .backoff_ms = prev_backoff,
        .guards = prev_guards,
        .receipts = prev_receipts,
        .watches = prev_watches,
        .watches_loaded = prev_watches_loaded,
        .watches_next_probe_ms = prev_watches_next_probe_ms,
        .last_watch_state = prev_last_watch_state,
        .last_mode = prev_last_mode,
        .holds = prev_holds,
        .grants = prev_grants,
    };
    if (guard_mutex) |m| m.unlock(io);
    created.* = true;
    debug_trace.logf("intercom", "event=offered session={s}", .{id});
    return slot;
}

/// Leaf-locked snapshot of the currently offered `<id>.<nonce16>` stems so
/// `closer.setRemoveFiles` can unlink only this launch's files without
/// allocating or touching `App` state (`RULES.md` R2.5, R3.9).
const CloseSnapshot = struct {
    closed: bool = false,
    dir: ?std.Io.Dir = null,
    count: usize = 0,
    stems: [max_chats][intercom.stem_buffer_bytes]u8 = undefined,
    stem_lens: [max_chats]u8 = @splat(0),
};

var close_mutex: std.Io.Mutex = .init;
var close_snapshot: CloseSnapshot = .{};

fn isCloseLatched() bool {
    const io = io_mod.getIo();
    close_mutex.lockUncancelable(io);
    defer close_mutex.unlock(io);
    return close_snapshot.closed;
}

fn publishCloseSnapshot(dir: ?std.Io.Dir, slots_opt: ?*const [max_chats]OfferSlot) bool {
    const io = io_mod.getIo();
    close_mutex.lockUncancelable(io);
    defer close_mutex.unlock(io);
    if (dir == null) {
        close_snapshot.dir = null;
        close_snapshot.count = 0;
        return !close_snapshot.closed;
    }
    if (close_snapshot.closed) {
        close_snapshot.count = 0;
        return false;
    }
    close_snapshot.dir = dir;
    var count: usize = 0;
    if (slots_opt) |slots| {
        for (slots) |*slot| {
            if (!slot.active or count == max_chats) continue;
            const stem = slot.offer.stem(&close_snapshot.stems[count]);
            close_snapshot.stem_lens[count] = @intCast(stem.len);
            count += 1;
        }
    }
    close_snapshot.count = count;
    return true;
}

/// Removes every snapshotted `<id>.<nonce16>.{json,lock}` pair on exit, close
/// signal, or hang-up (`closer.setRemoveFiles`). Allocation-free and safe from
/// any thread.
pub fn removeFilesForClose() void {
    const io = io_mod.getIo();
    close_mutex.lockUncancelable(io);
    defer close_mutex.unlock(io);
    close_snapshot.closed = true;
    const dir = close_snapshot.dir orelse return;
    for (0..close_snapshot.count) |i| {
        const stem = close_snapshot.stems[i][0..close_snapshot.stem_lens[i]];
        intercom.unlinkOfferStem(dir, stem);
    }
    close_snapshot.count = 0;
}

fn openScopeFolder(scope: []const u8) !intercom.ScopeDirs {
    // Prefer `fxHomeParent()` so `$FX_HOME` works even when `HOME` is unset.
    const parent = profile_paths.fxHomeParent() orelse io_mod.homeDir() orelse return error.NoHome;
    return openScopeFolderIn(profile_paths.rootParent(parent), profile_paths.rootName(), scope);
}

fn openScopeFolderIn(parent_path: []const u8, root_name: []const u8, scope: []const u8) !intercom.ScopeDirs {
    if (!std.Io.Dir.path.isAbsolute(parent_path)) return error.InvalidPath;
    const io = io_mod.getIo();
    // Follow symlinks on the parent (e.g. macOS `/tmp` -> `/private/tmp`), then
    // open/create fx's own root component with `O_NOFOLLOW`, UID, and `0o077 == 0`.
    var parent_dir = try std.Io.Dir.openDirAbsolute(io, parent_path, .{ .iterate = true });
    defer parent_dir.close(io);
    var root = try intercom.openOrCreatePrivateDirAt(parent_dir, root_name);
    defer root.close(io);
    return intercom.openScopeFolder(io, root, scope);
}

fn openScopeFolderReadOnly(io: std.Io, scope: []const u8) intercom.OpenScopeResult {
    const parent = profile_paths.fxHomeParent() orelse io_mod.homeDir() orelse return .missing;
    const parent_path = profile_paths.rootParent(parent);
    if (!std.Io.Dir.path.isAbsolute(parent_path)) return .failed;
    const parent_dir = std.Io.Dir.openDirAbsolute(io, parent_path, .{ .iterate = true }) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => .missing,
        else => .failed,
    };
    defer parent_dir.close(io);
    const root = intercom.openPrivateDirAt(parent_dir, profile_paths.rootName()) catch |err| return switch (err) {
        error.FileNotFound => .missing,
        else => .failed,
    };
    defer root.close(io);
    const dir_opt = intercom.openScopeFolderReadOnly(io, root, scope) catch return .failed;
    return if (dir_opt) |d| .{ .dir = d } else .missing;
}

fn toolExecuteFn(
    raw: *anyopaque,
    self_id: []const u8,
    peer_seen: ?*std.atomic.Value(bool),
    ctx: tool_dispatch.DispatchContext,
    erased: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    return app_session_message_tool.callWithHost(.{
        .ctx = raw,
        .self_id = self_id,
        .peer_seen = peer_seen,
        .info_fn = toolInfoFn,
        .open_scope_fn = toolOpenScopeFn,
        .prepare_send_fn = toolPrepareSendFn,
        .record_send_fn = toolRecordSendFn,
        .find_receipt_fn = toolFindReceiptFn,
        .recent_receipts_fn = toolRecentReceiptsFn,
    }, ctx, erased);
}

fn toolInfoFn(raw: *anyopaque, io: std.Io, out: *intercom.ToolInfo) bool {
    const state: *State = @ptrCast(@alignCast(raw));
    state.guard_mutex.lockUncancelable(io);
    defer state.guard_mutex.unlock(io);
    if (!state.enabled) return false;
    var scope_buf: [intercom.max_scope_bytes]u8 = undefined;
    const scope = if (state.scope_len > 0)
        state.scope_buf[0..state.scope_len]
    else
        intercom.scopeId(&scope_buf) orelse return false;
    var host_buf: [intercom.max_host_bytes]u8 = undefined;
    const host = if (state.host_len > 0)
        state.host_buf[0..state.host_len]
    else
        intercom.hostName(&host_buf);
    out.* = intercom.ToolInfo.init(scope, host);
    return true;
}

fn toolOpenScopeFn(_: *anyopaque, io: std.Io, scope: []const u8) intercom.OpenScopeResult {
    return openScopeFolderReadOnly(io, scope);
}

fn toolPrepareSendFn(
    raw: *anyopaque,
    io: std.Io,
    self_id: []const u8,
    to_id: []const u8,
    message_id: []const u8,
    payload_hash: [32]u8,
    is_peer_turn: bool,
) intercom.SendPreflight {
    const state: *State = @ptrCast(@alignCast(raw));
    state.guard_mutex.lockUncancelable(io);
    defer state.guard_mutex.unlock(io);
    if (!state.enabled) return .unavailable;
    const slot = findActiveSlot(state, self_id) orelse return .unavailable;
    return intercom.evalSendPreflight(slot.guards, slot.receipts, to_id, message_id, payload_hash, is_peer_turn);
}

fn toolRecordSendFn(
    raw: *anyopaque,
    io: std.Io,
    self_id: []const u8,
    receipt: intercom.SentReceipt,
    count_outbound: bool,
) void {
    const state: *State = @ptrCast(@alignCast(raw));
    state.guard_mutex.lockUncancelable(io);
    defer state.guard_mutex.unlock(io);
    if (!state.enabled) return;
    const alloc = state.alloc orelse return;
    const slot = findActiveSlot(state, self_id) orelse return;
    if (ensureReceipts(alloc, slot)) |cache| cache.put(receipt);
    if (count_outbound) {
        if (ensureGuards(alloc, slot)) |guards| _ = intercom.recordOutbound(guards, receipt.toId());
    }
}

fn toolFindReceiptFn(raw: *anyopaque, io: std.Io, self_id: []const u8, message_id: []const u8) ?intercom.SentReceipt {
    const state: *State = @ptrCast(@alignCast(raw));
    state.guard_mutex.lockUncancelable(io);
    defer state.guard_mutex.unlock(io);
    if (!state.enabled) return null;
    const slot = findActiveSlot(state, self_id) orelse return null;
    const cache = slot.receipts orelse return null;
    return cache.peek(message_id);
}

fn toolRecentReceiptsFn(raw: *anyopaque, io: std.Io, self_id: []const u8, out: []intercom.SentReceipt) usize {
    const state: *State = @ptrCast(@alignCast(raw));
    state.guard_mutex.lockUncancelable(io);
    defer state.guard_mutex.unlock(io);
    if (!state.enabled) return 0;
    const slot = findActiveSlot(state, self_id) orelse return 0;
    const cache = slot.receipts orelse return 0;
    return cache.recent(out);
}

test "removeFilesForClose unlinks snapshotted nonced offers and latches closed" {
    if (comptime !supported) return error.SkipZigTest;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const stem = "sess-a.0123456789abcdef";
    try tmp.dir.writeFile(io, .{ .sub_path = stem ++ ".json", .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = stem ++ ".lock", .data = "" });
    defer {
        close_mutex.lockUncancelable(io);
        close_snapshot = .{};
        close_mutex.unlock(io);
    }
    {
        close_mutex.lockUncancelable(io);
        defer close_mutex.unlock(io);
        close_snapshot.closed = false;
        close_snapshot.dir = tmp.dir;
        close_snapshot.count = 1;
        @memcpy(close_snapshot.stems[0][0..stem.len], stem);
        close_snapshot.stem_lens[0] = stem.len;
    }
    removeFilesForClose();
    try std.testing.expect(isCloseLatched());
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, stem ++ ".json", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, stem ++ ".lock", .{}));
}

test "slotFor retry backoff on one chat does not starve sibling chats" {
    if (comptime !supported) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var held = try intercom.Offer.take(io, tmp.dir, "busy-chat");
    defer held.withdraw(io, tmp.dir);
    var slots: [max_chats]OfferSlot = undefined;
    for (&slots) |*s| s.* = .{};
    defer for (&slots) |*s| if (s.active) s.offer.withdraw(io, tmp.dir);
    var created = false;
    try std.testing.expect(slotFor(std.testing.allocator, &slots, io, tmp.dir, "busy-chat", 1000, &created) == null);
    try std.testing.expect(slotFor(std.testing.allocator, &slots, io, tmp.dir, "free-chat", 1000, &created) != null);
    try std.testing.expect(created);
}

test "publishCloseSnapshot refuses to repopulate after close latch and still clears null dir" {
    if (comptime !supported) return error.SkipZigTest;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    defer {
        close_mutex.lockUncancelable(io);
        close_snapshot = .{};
        close_mutex.unlock(io);
    }
    var slots: [max_chats]OfferSlot = undefined;
    for (&slots) |*s| s.* = .{};
    slots[0].active = true;
    slots[0].offer = try intercom.Offer.take(io, tmp.dir, "latched-chat");
    defer slots[0].offer.withdraw(io, tmp.dir);

    removeFilesForClose();
    try std.testing.expect(!publishCloseSnapshot(tmp.dir, &slots));
    close_mutex.lockUncancelable(io);
    const count_after = close_snapshot.count;
    close_mutex.unlock(io);
    try std.testing.expectEqual(@as(usize, 0), count_after);

    _ = publishCloseSnapshot(null, null);
    close_mutex.lockUncancelable(io);
    const dir_after = close_snapshot.dir;
    close_mutex.unlock(io);
    try std.testing.expect(dir_after == null);
}

test "openScopeFolderIn creates private root and rejects symlinks and wide modes" {
    if (comptime !supported) return error.SkipZigTest;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base_path = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(base_path);

    const fresh = try openScopeFolderIn(base_path, "fresh-fx", "scope1");
    fresh.close(io);
    const fresh_stat = try tmp.dir.statFile(io, "fresh-fx", .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), @backingInt(fresh_stat.permissions) & 0o777);

    try tmp.dir.createDir(io, "victim", .fromMode(0o700));
    try tmp.dir.symLink(io, "victim", "sym-fx", .{});
    const sym_res = openScopeFolderIn(base_path, "sym-fx", "scope1");
    try std.testing.expect(sym_res == error.SymLinkLoop or sym_res == error.NotDir);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "victim/intercom", .{}));

    try tmp.dir.createDir(io, "wide-fx", .fromMode(0o700));
    var wide = try tmp.dir.openDir(io, "wide-fx", .{ .iterate = true });
    defer wide.close(io);
    try wide.setPermissions(io, .fromMode(0o777));
    try std.testing.expectError(error.NotOwned, openScopeFolderIn(base_path, "wide-fx", "scope1"));
    try std.testing.expectError(error.FileNotFound, wide.statFile(io, "intercom", .{}));
}

const FakeV2 = struct {
    session_id: []const u8,
    sync_calls: usize = 0,
    fail_sync: bool = false,

    pub fn id(self: *const @This()) []const u8 {
        return self.session_id;
    }

    pub fn syncWritten(self: *@This()) !void {
        self.sync_calls += 1;
        if (self.fail_sync) return error.InputOutput;
    }
};

const FakeWorker = struct {
    const ReserveResult = enum { reserved, queue_full, deferred };
    const CompactionStatus = enum { idle, queued, running };
    const Counts = struct { total: usize, sender: usize };
    const QueuedItem = struct {
        author: types.MessageAuthor,
        sender_buf: [64]u8 = undefined,
        sender_len: usize = 0,

        fn sender(self: *const @This()) []const u8 {
            return self.sender_buf[0..self.sender_len];
        }
    };

    reserved: usize = 0,
    reserve_override: ?ReserveResult = null,
    active_peer_turn: bool = false,
    processing: bool = false,
    queued_prompts: usize = 0,
    compaction_status: CompactionStatus = .idle,
    batch_depth: usize = 0,
    batch_count: usize = 0,
    queued: [64]QueuedItem = undefined,
    queued_len: usize = 0,

    pub fn beginBatch(self: *@This()) void {
        self.batch_depth += 1;
        self.batch_count += 1;
    }

    pub fn endBatch(self: *@This()) void {
        self.batch_depth -= 1;
    }

    pub fn isProcessing(self: *const @This()) bool {
        return self.processing;
    }

    pub fn queuedPromptCount(self: *const @This()) usize {
        return self.queued_prompts;
    }

    pub fn contextCompactionStatus(self: *const @This()) CompactionStatus {
        return self.compaction_status;
    }

    fn pushQueued(self: *@This(), author: types.MessageAuthor, sender_id: []const u8) void {
        if (self.queued_len == self.queued.len) return;
        var item: QueuedItem = .{ .author = author };
        const n = @min(sender_id.len, item.sender_buf.len);
        @memcpy(item.sender_buf[0..n], sender_id[0..n]);
        item.sender_len = n;
        self.queued[self.queued_len] = item;
        self.queued_len += 1;
    }

    pub fn tryReservePeerMessage(self: *@This()) ReserveResult {
        if (self.reserve_override) |res| return res;
        self.reserved += 1;
        return .reserved;
    }

    pub fn releasePeerMessage(self: *@This()) void {
        if (self.reserved > 0) self.reserved -= 1;
    }

    pub fn queuedPeerMessageCounts(self: *const @This(), sender_peer_id: []const u8) Counts {
        var counts: Counts = .{ .total = self.reserved, .sender = 0 };
        for (self.queued[0..self.queued_len]) |*item| {
            if (item.author != .peer) continue;
            counts.total += 1;
            if (std.mem.eql(u8, item.sender(), sender_peer_id)) counts.sender += 1;
        }
        return counts;
    }

    pub fn dropPeerMessages(self: *@This(), _: Allocator) usize {
        var dropped: usize = 0;
        var write: usize = 0;
        for (0..self.queued_len) |read| {
            if (self.queued[read].author == .peer) {
                dropped += 1;
                continue;
            }
            self.queued[write] = self.queued[read];
            write += 1;
        }
        self.queued_len = write;
        return dropped;
    }

    pub fn hasPeerActivity(self: *const @This()) bool {
        if (self.active_peer_turn or self.reserved > 0) return true;
        for (self.queued[0..self.queued_len]) |*item| {
            if (item.author == .peer) return true;
        }
        return false;
    }
};

const FakeDrainApp = struct {
    const Posted = struct {
        text: []u8,
        author: types.MessageAuthor,
        mail: agent_frame.MailKind,
        peer_tainted: bool,
    };

    const FakeAgent = struct {
        role: agents.Role = .instance,
        worker: FakeWorker = .{},
        stream: struct { active: bool = false } = .{},
        submission: struct { pending: ?u8 = null, compaction_pending: bool = false } = .{},
        approval_prompt: struct {
            active: bool = false,
            pub fn isActive(self: @This()) bool {
                return self.active;
            }
        } = .{},
        question_prompt: struct {
            active: bool = false,
            pub fn isActive(self: @This()) bool {
                return self.active;
            }
        } = .{},
        wait_card_prompt: struct {
            active: bool = false,
            pub fn isActive(self: @This()) bool {
                return self.active;
            }
        } = .{},
        monitors: struct {
            active_count: usize = 0,
            pub fn activity(self: *const @This()) struct { count: usize } {
                return .{ .count = self.active_count };
            }
        } = .{},
        session_persistence: struct {
            v2: ?*FakeV2 = null,
            js_host_session: ?struct { state: struct { id: []const u8 } } = null,
        } = .{},
    };

    const FakeRenderRequests = struct {
        footer_count: usize = 0,

        pub fn request(self: *@This(), reason: anytype) void {
            if (reason == .footer) self.footer_count += 1;
        }
    };

    const FakeShell = struct {
        render_requests: FakeRenderRequests = .{},
        scrollback_pending: bool = false,

        pub fn sessionScrollbackHandoffPending(self: *const @This()) bool {
            return self.scrollback_pending;
        }
    };

    alloc: Allocator,
    workspace_root: []const u8 = "/Users/example/repo",
    intercom: State = .{},
    main_agent: FakeAgent = .{},
    shell: FakeShell = .{},
    should_exit: bool = false,
    untrusted_workspace: bool = false,
    handoff_mail_waiting: bool = false,
    fail_post: bool = false,
    posted: std.ArrayList(Posted) = .empty,
    status_notes: usize = 0,
    last_status_body: []const u8 = "",

    fn deinit(self: *@This()) void {
        for (self.posted.items) |item| self.alloc.free(item.text);
        self.posted.deinit(self.alloc);
    }

    pub fn workspaceUntrustedForPeer(self: *const @This()) bool {
        return self.untrusted_workspace;
    }

    pub fn handoffMailWaiting(self: *const @This(), _: *FakeAgent) bool {
        return self.handoff_mail_waiting;
    }

    pub fn showStatusNote(self: *@This(), notice: types.SemanticNotice) void {
        self.status_notes += 1;
        self.last_status_body = notice.body;
    }

    pub fn postAgentMessageWithTaint(
        self: *@This(),
        agent: *FakeAgent,
        text: []const u8,
        author: types.MessageAuthor,
        mail: agent_frame.MailKind,
        peer_tainted: bool,
    ) !void {
        if (mail == .message and author == .peer) agent.worker.releasePeerMessage();
        if (self.fail_post) return error.WorkerStopped;
        const copy = try self.alloc.dupe(u8, text);
        errdefer self.alloc.free(copy);
        try self.posted.append(self.alloc, .{
            .text = copy,
            .author = author,
            .mail = mail,
            .peer_tainted = peer_tainted,
        });
    }
};

const FakeDrainRuntime = Runtime(FakeDrainApp);

fn makeTestMsgId(buf: *[intercom.msg_id_bytes]u8, n: usize) []const u8 {
    return std.mem.print(buf, "{x:0>32}", .{n}) catch unreachable;
}

fn publishTestContact(io: std.Io, scope_dir: std.Io.Dir, id: []const u8, mode: []const u8, folder: []const u8, host: []const u8) !intercom.Offer {
    var offer = try intercom.Offer.take(io, scope_dir, id);
    errdefer offer.withdraw(io, scope_dir);
    try offer.write(io, scope_dir, .{
        .id = id,
        .title = id,
        .folder = folder,
        .mode = mode,
        .state = .idle,
        .activity_ms = 1_000,
        .pid = intercom.processId(),
        .started_ms = 1_000,
        .host = host,
    });
    return offer;
}

fn writeRawSpoolEntry(io: std.Io, scope_dir: std.Io.Dir, session_id: []const u8, sent_ms: i64, msg_id: []const u8, from_id: []const u8, json: []const u8) !void {
    var ds = intercom.DrainSession.open(io, scope_dir, session_id) orelse return error.TestUnexpectedResult;
    defer ds.close(io);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(from_id, &digest, .{});
    const sender_hex = std.fmt.bytesToHex(digest[0..8].*, .lower);
    var name_buf: [intercom.file_name_bytes]u8 = undefined;
    const name = std.mem.print(&name_buf, "{x:0>16}-{s}-{s}.json", .{ @as(u64, @intCast(sent_ms)), msg_id, &sender_hex }) catch unreachable;
    try ds.new_dir.writeFile(io, .{ .sub_path = name, .data = json });
}

fn readAckAlloc(alloc: Allocator, io: std.Io, scope_dir: std.Io.Dir, session_id: []const u8, msg_id: []const u8) ![]u8 {
    var ds = intercom.DrainSession.open(io, scope_dir, session_id) orelse return error.TestUnexpectedResult;
    defer ds.close(io);
    var name_buf: [intercom.msg_id_bytes + 5]u8 = undefined;
    const name = std.mem.print(&name_buf, "{s}.json", .{msg_id}) catch unreachable;
    var file = try ds.ack_dir.openFile(io, name, .{});
    defer file.close(io);
    return io_mod.readFileToEnd(alloc, &file, 2048);
}

fn expectAckContains(alloc: Allocator, io: std.Io, scope_dir: std.Io.Dir, session_id: []const u8, msg_id: []const u8, needle: []const u8) !void {
    const raw = try readAckAlloc(alloc, io, scope_dir, session_id, msg_id);
    defer alloc.free(raw);
    try std.testing.expect(std.mem.find(u8, raw, needle) != null);
}

fn initFakeDrainApp(alloc: Allocator, io: std.Io, tmp: *std.testing.TmpDir, v2: *FakeV2, app: *FakeDrainApp) !*OfferSlot {
    const base_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base_path);
    const dirs = try openScopeFolderIn(base_path, "fx-home", "scope1");
    app.* = .{ .alloc = alloc };
    app.intercom.enabled = true;
    app.intercom.dirs = dirs;
    const host = "studio";
    @memcpy(app.intercom.host_buf[0..host.len], host);
    app.intercom.host_len = host.len;
    app.main_agent.session_persistence.v2 = v2;
    const slots = ensureSlots(alloc, &app.intercom, 0) orelse return error.OutOfMemory;
    var created = false;
    return slotFor(alloc, slots, io, dirs.scope, v2.session_id, 0, &created) orelse return error.TestUnexpectedResult;
}

fn resetCloseSnapshotForTest(io: std.Io) void {
    close_mutex.lockUncancelable(io);
    close_snapshot = .{};
    close_mutex.unlock(io);
}

test "drainSlot delivers same-class peer mail, deduplicates, and seeds dedup from ack" {
    if (comptime !supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    defer resetCloseSnapshotForTest(io);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var v2: FakeV2 = .{ .session_id = "recv-1" };
    var app: FakeDrainApp = undefined;
    const slot = try initFakeDrainApp(alloc, io, &tmp, &v2, &app);
    defer FakeDrainRuntime.withdrawAll(&app);
    defer app.deinit();
    const scope = app.intercom.dirs.?.scope;

    // Guards stay unallocated until the first drain or stop.
    try std.testing.expect(slot.guards == null);

    var sender = try publishTestContact(io, scope, "sender-a", "ask", "/Users/example/repo", "studio");
    defer sender.withdraw(io, scope);

    const m1 = "00000000000000000000000000000001";
    try std.testing.expectEqual(intercom.EnqueueResult.queued, try intercom.spoolEnqueue(io, scope, .{
        .msg_id = m1,
        .source = .intercom,
        .from_id = "sender-a",
        .from_name = "round-yak",
        .from_mode = .ask,
        .to_id = "recv-1",
        .sent_ms = 1_000,
        .hop = 1,
        .host = "studio",
        .body = "hello peer",
    }, 1_000));

    const chat: FakeDrainRuntime.Chat = .{
        .id = "recv-1",
        .title = "recv",
        .mode = "auto",
        .state = .idle,
        .agent = &app.main_agent,
    };
    FakeDrainRuntime.drainSlot(&app, slot, chat, scope, 1_000, 1_000);

    try std.testing.expect(slot.guards != null);
    try std.testing.expectEqual(@as(usize, 1), app.posted.items.len);
    try std.testing.expectEqual(types.MessageAuthor.peer, app.posted.items[0].author);
    try std.testing.expectEqual(agent_frame.MailKind.message, app.posted.items[0].mail);
    try std.testing.expect(app.posted.items[0].peer_tainted);
    try std.testing.expect(std.mem.find(u8, app.posted.items[0].text, "\"source\":\"intercom\"") != null);
    try std.testing.expect(std.mem.find(u8, app.posted.items[0].text, "hello peer") != null);
    try std.testing.expectEqual(@as(usize, 1), v2.sync_calls);
    try std.testing.expectEqual(@as(usize, 0), app.main_agent.worker.reserved);
    try std.testing.expect(!intercom.hasPendingMail(io, scope, "recv-1"));
    try expectAckContains(alloc, io, scope, "recv-1", m1, "\"status\":\"delivered\"");

    // Re-planting the same msg_id in new/ is unlinked without posting again (ring dedup).
    const dup_json = "{\"version\":1,\"msg_id\":\"" ++ m1 ++ "\",\"source\":\"intercom\",\"from_id\":\"sender-a\",\"from_name\":\"round-yak\",\"from_mode\":\"ask\",\"to_id\":\"recv-1\",\"sent_ms\":2000,\"hop\":1,\"host\":\"studio\",\"body\":\"dup\"}";
    try writeRawSpoolEntry(io, scope, "recv-1", 2_000, m1, "sender-a", dup_json);
    FakeDrainRuntime.drainSlot(&app, slot, chat, scope, 2_000, 2_000);
    try std.testing.expectEqual(@as(usize, 1), app.posted.items.len);
    try std.testing.expect(!intercom.hasPendingMail(io, scope, "recv-1"));

    // Resetting guards simulates restart: seedDedup loads ack/ and skips the duplicate.
    alloc.destroy(slot.guards.?);
    slot.guards = null;
    try writeRawSpoolEntry(io, scope, "recv-1", 3_000, m1, "sender-a", dup_json);
    FakeDrainRuntime.drainSlot(&app, slot, chat, scope, 3_000, 3_000);
    try std.testing.expectEqual(@as(usize, 1), app.posted.items.len);
    try std.testing.expect(!intercom.hasPendingMail(io, scope, "recv-1"));
    const id16 = intercom.DedupRing.parseHex16(m1).?;
    try std.testing.expect(slot.guards.?.dedup.contains(id16));
}

test "drainSlot fails closed on cross-class, missing contact, spoofed mode, and untrusted cross-folder" {
    if (comptime !supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    defer resetCloseSnapshotForTest(io);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var v2: FakeV2 = .{ .session_id = "recv-trust" };
    var app: FakeDrainApp = undefined;
    const slot = try initFakeDrainApp(alloc, io, &tmp, &v2, &app);
    defer FakeDrainRuntime.withdrawAll(&app);
    defer app.deinit();
    const scope = app.intercom.dirs.?.scope;

    var full_sender = try publishTestContact(io, scope, "sender-full", "full-access", "/Users/example/repo", "studio");
    defer full_sender.withdraw(io, scope);
    var other_dir_sender = try publishTestContact(io, scope, "sender-other", "auto", "/Users/example/other", "studio");
    defer other_dir_sender.withdraw(io, scope);
    var same_dir_sender = try publishTestContact(io, scope, "sender-same", "auto", "/Users/example/repo", "studio");
    defer same_dir_sender.withdraw(io, scope);

    const chat: FakeDrainRuntime.Chat = .{
        .id = "recv-trust",
        .title = "recv",
        .mode = "auto",
        .state = .idle,
        .agent = &app.main_agent,
    };

    const m_cross = "00000000000000000000000000000010";
    const m_spoof = "00000000000000000000000000000011";
    const m_ghost = "00000000000000000000000000000012";
    const m_untrusted = "00000000000000000000000000000013";
    const m_same_ok = "00000000000000000000000000000014";
    const m_cli_full = "00000000000000000000000000000015";
    const m_cli_untrusted = "00000000000000000000000000000016";

    app.untrusted_workspace = true;
    try std.testing.expectEqual(intercom.EnqueueResult.queued, try intercom.spoolEnqueue(io, scope, .{
        .msg_id = m_cross,
        .source = .intercom,
        .from_id = "sender-full",
        .from_name = "full",
        .from_mode = .full_access,
        .to_id = "recv-trust",
        .sent_ms = 1_000,
        .hop = 0,
        .host = "studio",
        .body = "nope",
    }, 1_000));
    try std.testing.expectEqual(intercom.EnqueueResult.queued, try intercom.spoolEnqueue(io, scope, .{
        .msg_id = m_spoof,
        .source = .intercom,
        .from_id = "sender-full",
        .from_name = "full",
        .from_mode = .auto,
        .to_id = "recv-trust",
        .sent_ms = 1_001,
        .hop = 0,
        .host = "studio",
        .body = "spoof",
    }, 1_001));
    try std.testing.expectEqual(intercom.EnqueueResult.queued, try intercom.spoolEnqueue(io, scope, .{
        .msg_id = m_ghost,
        .source = .intercom,
        .from_id = "sender-ghost",
        .from_name = "ghost",
        .from_mode = .auto,
        .to_id = "recv-trust",
        .sent_ms = 1_002,
        .hop = 0,
        .host = "studio",
        .body = "missing",
    }, 1_002));
    try std.testing.expectEqual(intercom.EnqueueResult.queued, try intercom.spoolEnqueue(io, scope, .{
        .msg_id = m_untrusted,
        .source = .intercom,
        .from_id = "sender-other",
        .from_name = "other",
        .from_mode = .auto,
        .to_id = "recv-trust",
        .sent_ms = 1_003,
        .hop = 0,
        .host = "studio",
        .body = "cross folder",
    }, 1_003));
    try std.testing.expectEqual(intercom.EnqueueResult.queued, try intercom.spoolEnqueue(io, scope, .{
        .msg_id = m_same_ok,
        .source = .intercom,
        .from_id = "sender-same",
        .from_name = "same",
        .from_mode = .auto,
        .to_id = "recv-trust",
        .sent_ms = 1_004,
        .hop = 0,
        .host = "studio",
        .body = "same folder",
    }, 1_004));
    try std.testing.expectEqual(intercom.EnqueueResult.queued, try intercom.spoolEnqueue(io, scope, .{
        .msg_id = m_cli_untrusted,
        .source = .cli,
        .from_id = "cli",
        .from_name = "cli",
        .from_mode = .ask,
        .to_id = "recv-trust",
        .sent_ms = 1_005,
        .hop = 0,
        .host = "studio",
        .body = "cli msg",
    }, 1_005));

    FakeDrainRuntime.drainSlot(&app, slot, chat, scope, 2_000, 2_000);

    try expectAckContains(alloc, io, scope, "recv-trust", m_same_ok, "\"status\":\"delivered\"");
    try std.testing.expectEqual(@as(usize, 1), app.posted.items.len);
    // Cross-class, spoofed, missing-contact, and untrusted cross-folder entries
    // stay held in FIFO order on disk in new/ with zero ack files written.
    const holds = slot.holds.?;
    try std.testing.expectEqual(@as(usize, 5), holds.queuedCount());
    try std.testing.expectEqualStrings(m_cross, holds.items[0].msgId());
    try std.testing.expectEqual(intercom.HoldReason.cross_class, holds.items[0].reason);
    try std.testing.expectEqualStrings(m_spoof, holds.items[1].msgId());
    try std.testing.expectEqual(intercom.HoldReason.cross_class, holds.items[1].reason);
    try std.testing.expectEqual(@as(?intercom.PeerClass, null), holds.items[1].sender_class);
    try std.testing.expectEqualStrings(m_ghost, holds.items[2].msgId());
    try std.testing.expectEqual(intercom.HoldReason.cross_class, holds.items[2].reason);
    try std.testing.expectEqualStrings(m_untrusted, holds.items[3].msgId());
    try std.testing.expectEqual(intercom.HoldReason.untrusted_folder, holds.items[3].reason);
    try std.testing.expectEqualStrings(m_cli_untrusted, holds.items[4].msgId());
    try std.testing.expectEqual(intercom.HoldReason.untrusted_folder, holds.items[4].reason);
    try std.testing.expect(holds.items[4].is_cli);
    for ([_][]const u8{ m_cross, m_spoof, m_ghost, m_untrusted, m_cli_untrusted }) |mid| {
        try std.testing.expectError(error.FileNotFound, readAckAlloc(alloc, io, scope, "recv-trust", mid));
    }

    // Re-draining skips already-held msg_ids and does not duplicate or auto-release on mode flip.
    FakeDrainRuntime.drainSlot(&app, slot, chat, scope, 2_500, 2_500);
    try std.testing.expectEqual(@as(usize, 5), holds.queuedCount());
    var full_chat = chat;
    full_chat.mode = "full-access";
    app.untrusted_workspace = false;
    FakeDrainRuntime.drainSlot(&app, slot, full_chat, scope, 2_800, 2_800);
    try std.testing.expectEqual(@as(usize, 5), holds.queuedCount());
    try std.testing.expectEqual(@as(usize, 1), app.posted.items.len);

    // CLI source is classified as .prompting and held against a full-access receiver.
    try std.testing.expectEqual(intercom.EnqueueResult.queued, try intercom.spoolEnqueue(io, scope, .{
        .msg_id = m_cli_full,
        .source = .cli,
        .from_id = "cli",
        .from_name = "cli",
        .from_mode = .ask,
        .to_id = "recv-trust",
        .sent_ms = 2_900,
        .hop = 0,
        .host = "studio",
        .body = "cli to full",
    }, 2_900));
    FakeDrainRuntime.drainSlot(&app, slot, full_chat, scope, 3_000, 3_000);
    try std.testing.expectEqual(@as(usize, 6), holds.queuedCount());
    try std.testing.expectEqualStrings(m_cli_full, holds.items[5].msgId());
    try std.testing.expectEqual(intercom.HoldReason.cross_class, holds.items[5].reason);
    try std.testing.expectError(error.FileNotFound, readAckAlloc(alloc, io, scope, "recv-trust", m_cli_full));
}

test "drainSlot enforces hop_limit, rate_limited, pair_cap, queue_full, and defers without consuming budgets" {
    if (comptime !supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    defer resetCloseSnapshotForTest(io);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var v2: FakeV2 = .{ .session_id = "recv-guard" };
    var app: FakeDrainApp = undefined;
    const slot = try initFakeDrainApp(alloc, io, &tmp, &v2, &app);
    defer FakeDrainRuntime.withdrawAll(&app);
    defer app.deinit();
    const scope = app.intercom.dirs.?.scope;

    var sender_rate = try publishTestContact(io, scope, "sender-rate", "auto", "/Users/example/repo", "studio");
    defer sender_rate.withdraw(io, scope);
    var sender_pair = try publishTestContact(io, scope, "sender-pair", "auto", "/Users/example/repo", "studio");
    defer sender_pair.withdraw(io, scope);
    var sender_defer = try publishTestContact(io, scope, "sender-defer", "auto", "/Users/example/repo", "studio");
    defer sender_defer.withdraw(io, scope);

    const chat: FakeDrainRuntime.Chat = .{
        .id = "recv-guard",
        .title = "recv",
        .mode = "auto",
        .state = .idle,
        .agent = &app.main_agent,
    };

    // Defer via should_exit leaves new/ unacked without allocating guards.
    const m_def = "00000000000000000000000000000020";
    try std.testing.expectEqual(intercom.EnqueueResult.queued, try intercom.spoolEnqueue(io, scope, .{
        .msg_id = m_def,
        .source = .intercom,
        .from_id = "sender-defer",
        .from_name = "def",
        .from_mode = .auto,
        .to_id = "recv-guard",
        .sent_ms = 1_000,
        .hop = 0,
        .host = "studio",
        .body = "hold me",
    }, 1_000));
    app.should_exit = true;
    FakeDrainRuntime.drainSlot(&app, slot, chat, scope, 1_000, 1_000);
    try std.testing.expect(slot.drain_retry_needed);
    try std.testing.expect(slot.guards == null);
    try std.testing.expect(intercom.hasPendingMail(io, scope, "recv-guard"));

    // Defer via tryReservePeerMessage() == .deferred leaves new/ unacked and budgets untouched.
    app.should_exit = false;
    app.main_agent.worker.reserve_override = .deferred;
    FakeDrainRuntime.drainSlot(&app, slot, chat, scope, 1_000, 1_000);
    try std.testing.expect(slot.drain_retry_needed);
    try std.testing.expectEqual(@as(usize, 0), app.posted.items.len);
    try std.testing.expectEqual(@as(u16, 0), slot.guards.?.pairs.len);
    try std.testing.expectEqual(@as(u16, 0), slot.guards.?.rate.len);

    // Clearing deferral lets pollAndDrainSlot retry and deliver.
    app.main_agent.worker.reserve_override = null;
    FakeDrainRuntime.pollAndDrainSlot(&app, slot, chat, scope, 1_300, 1_300, false);
    try std.testing.expect(!slot.drain_retry_needed);
    try std.testing.expectEqual(@as(usize, 1), app.posted.items.len);

    // Post failure releases the reservation and retries without acking.
    const m_post_fail = "00000000000000000000000000000021";
    try std.testing.expectEqual(intercom.EnqueueResult.queued, try intercom.spoolEnqueue(io, scope, .{
        .msg_id = m_post_fail,
        .source = .intercom,
        .from_id = "sender-defer",
        .from_name = "def",
        .from_mode = .auto,
        .to_id = "recv-guard",
        .sent_ms = 2_000,
        .hop = 0,
        .host = "studio",
        .body = "retry post",
    }, 2_000));
    app.fail_post = true;
    FakeDrainRuntime.drainSlot(&app, slot, chat, scope, 2_000, 2_000);
    try std.testing.expect(slot.drain_retry_needed);
    try std.testing.expectEqual(@as(usize, 0), app.main_agent.worker.reserved);
    try std.testing.expect(intercom.hasPendingMail(io, scope, "recv-guard"));
    app.fail_post = false;
    FakeDrainRuntime.drainSlot(&app, slot, chat, scope, 2_000, 2_000);
    try expectAckContains(alloc, io, scope, "recv-guard", m_post_fail, "\"status\":\"delivered\"");

    // hop = max_hop + 1 (17) -> rejected with hop_limit.
    try std.testing.expectEqual(@as(u8, 16), intercom.max_hop);
    const m_hop = "00000000000000000000000000000022";
    const hop_json = "{\"version\":1,\"msg_id\":\"" ++ m_hop ++ "\",\"source\":\"intercom\",\"from_id\":\"sender-defer\",\"from_name\":\"def\",\"from_mode\":\"auto\",\"to_id\":\"recv-guard\",\"sent_ms\":3000,\"hop\":17,\"host\":\"studio\",\"body\":\"too far\"}";
    try writeRawSpoolEntry(io, scope, "recv-guard", 3_000, m_hop, "sender-defer", hop_json);
    FakeDrainRuntime.drainSlot(&app, slot, chat, scope, 3_000, 3_000);
    try expectAckContains(alloc, io, scope, "recv-guard", m_hop, "\"status\":\"rejected\"");
    try expectAckContains(alloc, io, scope, "recv-guard", m_hop, "\"reason\":\"hop_limit\"");

    // Rate limit: burst 4 delivered at same awake_now, 5th rejected with rate_limited.
    var id_buf: [intercom.msg_id_bytes]u8 = undefined;
    for (0..5) |i| {
        const id = makeTestMsgId(&id_buf, 0x100 + i);
        try std.testing.expectEqual(intercom.EnqueueResult.queued, try intercom.spoolEnqueue(io, scope, .{
            .msg_id = id,
            .source = .intercom,
            .from_id = "sender-rate",
            .from_name = "rate",
            .from_mode = .auto,
            .to_id = "recv-guard",
            .sent_ms = 4_000 + @as(i64, @intCast(i)),
            .hop = 0,
            .host = "studio",
            .body = "burst",
        }, 4_000 + @as(i64, @intCast(i))));
    }
    FakeDrainRuntime.drainSlot(&app, slot, chat, scope, 4_000, 4_000);
    for (0..4) |i| {
        try expectAckContains(alloc, io, scope, "recv-guard", makeTestMsgId(&id_buf, 0x100 + i), "\"status\":\"delivered\"");
    }
    try expectAckContains(alloc, io, scope, "recv-guard", makeTestMsgId(&id_buf, 0x104), "\"reason\":\"rate_limited\"");

    // Pair cap: 12 delivered across refilled timestamps, 13th rejected with pair_cap.
    var now_ms: i64 = 10_000;
    for (0..intercom.max_pair_messages) |i| {
        const id = makeTestMsgId(&id_buf, 0x200 + i);
        try std.testing.expectEqual(intercom.EnqueueResult.queued, try intercom.spoolEnqueue(io, scope, .{
            .msg_id = id,
            .source = .intercom,
            .from_id = "sender-pair",
            .from_name = "pair",
            .from_mode = .auto,
            .to_id = "recv-guard",
            .sent_ms = now_ms,
            .hop = 0,
            .host = "studio",
            .body = "ping",
        }, now_ms));
        FakeDrainRuntime.drainSlot(&app, slot, chat, scope, now_ms, now_ms);
        try expectAckContains(alloc, io, scope, "recv-guard", id, "\"status\":\"delivered\"");
        now_ms += intercom.rate_refill_ms;
    }
    const m_over_pair = makeTestMsgId(&id_buf, 0x2ff);
    try std.testing.expectEqual(intercom.EnqueueResult.queued, try intercom.spoolEnqueue(io, scope, .{
        .msg_id = m_over_pair,
        .source = .intercom,
        .from_id = "sender-pair",
        .from_name = "pair",
        .from_mode = .auto,
        .to_id = "recv-guard",
        .sent_ms = now_ms,
        .hop = 0,
        .host = "studio",
        .body = "over",
    }, now_ms));
    FakeDrainRuntime.drainSlot(&app, slot, chat, scope, now_ms, now_ms);
    try expectAckContains(alloc, io, scope, "recv-guard", m_over_pair, "\"reason\":\"pair_cap\"");

    // Worker .queue_full reservation returns rejected queue_full.
    now_ms += intercom.rate_refill_ms;
    const m_qfull = "00000000000000000000000000000030";
    try std.testing.expectEqual(intercom.EnqueueResult.queued, try intercom.spoolEnqueue(io, scope, .{
        .msg_id = m_qfull,
        .source = .intercom,
        .from_id = "sender-rate",
        .from_name = "rate",
        .from_mode = .auto,
        .to_id = "recv-guard",
        .sent_ms = now_ms,
        .hop = 0,
        .host = "studio",
        .body = "full",
    }, now_ms));
    app.main_agent.worker.reserve_override = .queue_full;
    FakeDrainRuntime.drainSlot(&app, slot, chat, scope, now_ms, now_ms);
    app.main_agent.worker.reserve_override = null;
    try expectAckContains(alloc, io, scope, "recv-guard", m_qfull, "\"status\":\"rejected\"");
    try expectAckContains(alloc, io, scope, "recv-guard", m_qfull, "\"reason\":\"queue_full\"");
}

test "noteUserStop mutes active peer sessions, preserves child prompts, rejects pending mail, and noteLocalUserTurn resets" {
    if (comptime !supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    defer resetCloseSnapshotForTest(io);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var v2: FakeV2 = .{ .session_id = "recv-mute" };
    var app: FakeDrainApp = undefined;
    const slot = try initFakeDrainApp(alloc, io, &tmp, &v2, &app);
    defer FakeDrainRuntime.withdrawAll(&app);
    defer app.deinit();
    const scope = app.intercom.dirs.?.scope;

    var sender = try publishTestContact(io, scope, "sender-a", "auto", "/Users/example/repo", "studio");
    defer sender.withdraw(io, scope);

    // Stopping an unrelated session with no peer activity does not mute it or allocate guards.
    try std.testing.expect(!FakeDrainRuntime.hasPendingPeerActivity(&app, &app.main_agent));
    try std.testing.expect(!FakeDrainRuntime.noteUserStop(&app, &app.main_agent));
    try std.testing.expect(!FakeDrainRuntime.isPeerMuted(&app, "recv-mute"));
    try std.testing.expect(slot.guards == null);

    // Queue one peer prompt, one child prompt, and one pending spool message.
    app.main_agent.worker.pushQueued(.peer, "sender-a");
    app.main_agent.worker.pushQueued(.child, "sub-1");
    const m_pending = "00000000000000000000000000000040";
    try std.testing.expectEqual(intercom.EnqueueResult.queued, try intercom.spoolEnqueue(io, scope, .{
        .msg_id = m_pending,
        .source = .intercom,
        .from_id = "sender-a",
        .from_name = "a",
        .from_mode = .auto,
        .to_id = "recv-mute",
        .sent_ms = 1_000,
        .hop = 0,
        .host = "studio",
        .body = "pending",
    }, 1_000));
    try std.testing.expect(FakeDrainRuntime.hasPendingPeerActivity(&app, &app.main_agent));

    // Engage kill switch.
    try std.testing.expect(FakeDrainRuntime.noteUserStop(&app, &app.main_agent));
    try std.testing.expect(FakeDrainRuntime.isPeerMuted(&app, "recv-mute"));
    try std.testing.expect(!FakeDrainRuntime.hasPendingPeerActivity(&app, &app.main_agent));
    try std.testing.expectEqual(@as(usize, 1), app.main_agent.worker.queued_len);
    try std.testing.expectEqual(types.MessageAuthor.child, app.main_agent.worker.queued[0].author);
    try std.testing.expect(!intercom.hasPendingMail(io, scope, "recv-mute"));
    try expectAckContains(alloc, io, scope, "recv-mute", m_pending, "\"reason\":\"peer_muted\"");
    try std.testing.expectEqual(@as(usize, 1), app.status_notes);
    try std.testing.expectEqualStrings("Peer messages muted. Send a message to unmute.", app.last_status_body);
    try std.testing.expectEqual(@as(usize, 1), app.shell.render_requests.footer_count);

    // Exhaust pair_cap while muted, then verify noteLocalUserTurn clears both mute and pair_cap.
    const id_dummy = intercom.DedupRing.parseHex16("00000000000000000000000000000099").?;
    for (0..intercom.max_pair_messages) |i| {
        slot.guards.?.noteDelivered(id_dummy, "sender-a", 1, @as(i64, @intCast(i + 1)) * intercom.rate_refill_ms);
    }
    try std.testing.expectEqual(@as(u16, 1), slot.guards.?.pairs.len);

    FakeDrainRuntime.noteLocalUserTurn(&app, &app.main_agent);
    try std.testing.expect(!FakeDrainRuntime.isPeerMuted(&app, "recv-mute"));
    try std.testing.expectEqual(@as(u16, 0), slot.guards.?.pairs.len);
    try std.testing.expectEqual(@as(usize, 2), app.shell.render_requests.footer_count);

    // A second slot's guards are freed cleanly by withdrawSession (zero leaks).
    var created = false;
    const slot2 = slotFor(alloc, app.intercom.slots.?, io, scope, "recv-second", 0, &created) orelse return error.TestUnexpectedResult;
    try std.testing.expect(ensureGuards(alloc, slot2) != null);
    FakeDrainRuntime.withdrawSession(&app, "recv-second");
    try std.testing.expect(!slot2.active);
    try std.testing.expect(slot2.guards == null);
}

fn enqueueTestPeerMsg(
    io: std.Io,
    scope: std.Io.Dir,
    id_num: usize,
    from_id: []const u8,
    to_id: []const u8,
    body: []const u8,
    now_ms: i64,
    notify_when_idle: bool,
) !void {
    var id_buf: [intercom.msg_id_bytes]u8 = undefined;
    const msg_id = makeTestMsgId(&id_buf, id_num);
    try std.testing.expectEqual(intercom.EnqueueResult.queued, try intercom.spoolEnqueue(io, scope, .{
        .msg_id = msg_id,
        .source = .intercom,
        .from_id = from_id,
        .from_name = from_id,
        .from_mode = .auto,
        .to_id = to_id,
        .sent_ms = now_ms,
        .hop = 0,
        .host = "studio",
        .body = body,
        .notify_when_idle = notify_when_idle,
    }, now_ms));
}

fn popAllInboxBodies(alloc: Allocator, io: std.Io, scope: std.Io.Dir, session_id: []const u8, out: *std.ArrayList([]u8)) !void {
    var ds = intercom.DrainSession.open(io, scope, session_id) orelse return;
    defer ds.close(io);
    var buf: [intercom.max_scan_entries]intercom.PendingEntry = undefined;
    const n = ds.listPending(io, &buf);
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    for (buf[0..n]) |*entry| {
        _ = arena_state.reset(.retain_capacity);
        switch (ds.readMessage(arena_state.allocator(), io, entry)) {
            .ok => |msg| {
                try std.testing.expectEqual(@as(u8, 0), msg.hop);
                const copy = try alloc.dupe(u8, msg.body);
                errdefer alloc.free(copy);
                try out.append(alloc, copy);
            },
            else => return error.TestUnexpectedResult,
        }
        ds.unlinkDuplicate(entry.name());
    }
}

test "pollAndDrainSlot debounces idle mail 500 ms quiet / 2 s max and drains busy immediately" {
    if (comptime !supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    defer resetCloseSnapshotForTest(io);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var v2: FakeV2 = .{ .session_id = "recv-deb" };
    var app: FakeDrainApp = undefined;
    const slot = try initFakeDrainApp(alloc, io, &tmp, &v2, &app);
    defer FakeDrainRuntime.withdrawAll(&app);
    defer app.deinit();
    const scope = app.intercom.dirs.?.scope;

    var s1 = try publishTestContact(io, scope, "sender-1", "auto", "/Users/example/repo", "studio");
    defer s1.withdraw(io, scope);
    var s2 = try publishTestContact(io, scope, "sender-2", "auto", "/Users/example/repo", "studio");
    defer s2.withdraw(io, scope);

    const chat: FakeDrainRuntime.Chat = .{
        .id = "recv-deb",
        .title = "recv",
        .mode = "auto",
        .state = .idle,
        .agent = &app.main_agent,
    };

    try std.testing.expectEqual(@as(?i64, null), FakeDrainRuntime.nextWakeMs(&app));

    // Arrival at 1_000 arms 500 ms quiet window and leaves mail in new/.
    try enqueueTestPeerMsg(io, scope, 0x301, "sender-1", "recv-deb", "first", 1_000, false);
    FakeDrainRuntime.pollAndDrainSlot(&app, slot, chat, scope, 1_000, 1_000, false);
    try std.testing.expectEqual(@as(usize, 0), app.posted.items.len);
    try std.testing.expect(intercom.hasPendingMail(io, scope, "recv-deb"));
    try std.testing.expectEqual(@as(?i64, 1_000 + intercom.debounce_quiet_ms), FakeDrainRuntime.nextWakeMs(&app));

    // Still deferred before deadline; another arrival bumps deadline to 2_000.
    FakeDrainRuntime.pollAndDrainSlot(&app, slot, chat, scope, 1_250, 1_250, false);
    try std.testing.expectEqual(@as(usize, 0), app.posted.items.len);
    try enqueueTestPeerMsg(io, scope, 0x302, "sender-1", "recv-deb", "second", 1_400, false);
    slot.inbox_stamp.?.mtime_ns -|= 1;
    FakeDrainRuntime.pollAndDrainSlot(&app, slot, chat, scope, 1_500, 1_500, false);
    try std.testing.expectEqual(@as(usize, 0), app.posted.items.len);
    try std.testing.expectEqual(@as(?i64, 1_500 + intercom.debounce_quiet_ms), FakeDrainRuntime.nextWakeMs(&app));

    // At 2_000 quiet deadline, both drain together in a single batch even before inbox_next_poll_ms.
    slot.inbox_next_poll_ms = 2_200;
    FakeDrainRuntime.pollAndDrainSlot(&app, slot, chat, scope, 2_000, 2_000, false);
    try std.testing.expectEqual(@as(usize, 2), app.posted.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.main_agent.worker.batch_count);
    try std.testing.expectEqual(@as(usize, 0), app.main_agent.worker.batch_depth);
    try std.testing.expectEqual(@as(?i64, null), FakeDrainRuntime.nextWakeMs(&app));

    // Continuous burst (woken by doorbell before the 2 s fallback sweep) is capped at 2 s from first arrival.
    try enqueueTestPeerMsg(io, scope, 0x310, "sender-2", "recv-deb", "b0", 5_000, false);
    slot.inbox_stamp.?.mtime_ns -|= 1;
    FakeDrainRuntime.pollAndDrainSlot(&app, slot, chat, scope, 5_000, 5_000, true);
    try std.testing.expectEqual(@as(?i64, 5_500), FakeDrainRuntime.nextWakeMs(&app));
    var t: i64 = 5_400;
    var seq: usize = 0x311;
    while (t < 5_000 + intercom.debounce_max_ms) : ({
        t += 400;
        seq += 1;
    }) {
        try enqueueTestPeerMsg(io, scope, seq, "sender-2", "recv-deb", "burst", t, false);
        slot.inbox_stamp.?.mtime_ns -|= 1;
        FakeDrainRuntime.pollAndDrainSlot(&app, slot, chat, scope, t, t, true);
        try std.testing.expectEqual(@as(usize, 2), app.posted.items.len);
    }
    try std.testing.expectEqual(@as(?i64, 5_000 + intercom.debounce_max_ms), FakeDrainRuntime.nextWakeMs(&app));
    slot.inbox_stamp.?.mtime_ns -|= 1;
    FakeDrainRuntime.pollAndDrainSlot(&app, slot, chat, scope, 7_000, 7_000, false);
    try std.testing.expect(app.posted.items.len > 2);
    try std.testing.expectEqual(@as(?i64, null), FakeDrainRuntime.nextWakeMs(&app));

    // Busy chat drains immediately with no debounce.
    const before_busy = app.posted.items.len;
    app.main_agent.worker.processing = true;
    try enqueueTestPeerMsg(io, scope, 0x320, "sender-1", "recv-deb", "urgent", 10_000, false);
    slot.inbox_stamp.?.mtime_ns -|= 1;
    FakeDrainRuntime.pollAndDrainSlot(&app, slot, chat, scope, 10_000, 10_000, false);
    try std.testing.expectEqual(before_busy + 1, app.posted.items.len);
    try std.testing.expect(!slot.debounce.active());
    try std.testing.expectEqual(@as(?i64, null), FakeDrainRuntime.nextWakeMs(&app));
}

test "drainSlot enforces 256 KiB batch cap while delivering at least one message" {
    if (comptime !supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    defer resetCloseSnapshotForTest(io);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var v2: FakeV2 = .{ .session_id = "recv-big" };
    var app: FakeDrainApp = undefined;
    const slot = try initFakeDrainApp(alloc, io, &tmp, &v2, &app);
    defer FakeDrainRuntime.withdrawAll(&app);
    defer app.deinit();
    const scope = app.intercom.dirs.?.scope;

    var s1 = try publishTestContact(io, scope, "sender-big-1", "auto", "/Users/example/repo", "studio");
    defer s1.withdraw(io, scope);
    var s2 = try publishTestContact(io, scope, "sender-big-2", "auto", "/Users/example/repo", "studio");
    defer s2.withdraw(io, scope);

    const chat: FakeDrainRuntime.Chat = .{
        .id = "recv-big",
        .title = "recv",
        .mode = "auto",
        .state = .idle,
        .agent = &app.main_agent,
    };

    const big_body: [60_000]u8 = @splat('x');
    for (0..5) |i| {
        const sender = if (i < 3) "sender-big-1" else "sender-big-2";
        try enqueueTestPeerMsg(io, scope, 0x400 + i, sender, "recv-big", &big_body, 1_000 + @as(i64, @intCast(i)), false);
    }

    FakeDrainRuntime.drainSlot(&app, slot, chat, scope, 2_000, 2_000);
    try std.testing.expectEqual(@as(usize, 4), app.posted.items.len);
    try std.testing.expect(slot.drain_retry_needed);
    try std.testing.expect(intercom.hasPendingMail(io, scope, "recv-big"));

    FakeDrainRuntime.drainSlot(&app, slot, chat, scope, 2_250, 2_250);
    try std.testing.expectEqual(@as(usize, 5), app.posted.items.len);
    try std.testing.expect(!slot.drain_retry_needed);
    try std.testing.expect(!intercom.hasPendingMail(io, scope, "recv-big"));
}

test "notify_when_idle arms only on delivery, fires once on blocked/idle/closed, ignores hold, and prunes dead watchers" {
    if (comptime !supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    defer resetCloseSnapshotForTest(io);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var v2: FakeV2 = .{ .session_id = "recv-watch" };
    var app: FakeDrainApp = undefined;
    const slot = try initFakeDrainApp(alloc, io, &tmp, &v2, &app);
    defer FakeDrainRuntime.withdrawAll(&app);
    defer app.deinit();
    const scope = try tmp.dir.openDir(io, "fx-home/intercom/v2/scope1", .{ .iterate = true });
    defer scope.close(io);

    var watcher = try publishTestContact(io, scope, "watcher-a", "auto", "/Users/example/repo", "studio");
    defer watcher.withdraw(io, scope);
    var watcher_dead = try publishTestContact(io, scope, "watcher-dead", "auto", "/Users/example/repo", "studio");
    var dead_open = true;
    defer if (dead_open) watcher_dead.withdraw(io, scope);
    var full_sender = try publishTestContact(io, scope, "watcher-full", "full-access", "/Users/example/repo", "studio");
    defer full_sender.withdraw(io, scope);

    const chat: FakeDrainRuntime.Chat = .{
        .id = "recv-watch",
        .title = "recv",
        .mode = "auto",
        .state = .idle,
        .agent = &app.main_agent,
    };

    var notices: std.ArrayList([]u8) = .empty;
    defer {
        for (notices.items) |item| alloc.free(item);
        notices.deinit(alloc);
    }

    // Rejected/denied message never arms a watch.
    try std.testing.expectEqual(intercom.EnqueueResult.queued, try intercom.spoolEnqueue(io, scope, .{
        .msg_id = "00000000000000000000000000000501",
        .source = .intercom,
        .from_id = "watcher-full",
        .from_name = "full",
        .from_mode = .full_access,
        .to_id = "recv-watch",
        .sent_ms = 1_000,
        .hop = 0,
        .host = "studio",
        .body = "denied",
        .notify_when_idle = true,
    }, 1_000));
    FakeDrainRuntime.drainSlot(&app, slot, chat, scope, 1_000, 1_000);
    try std.testing.expect(slot.watches == null);
    try std.testing.expectEqual(@as(?i64, null), FakeDrainRuntime.nextWakeMs(&app));

    // Delivered message arms watch and persists to watches.json.
    app.main_agent.worker.processing = true;
    try enqueueTestPeerMsg(io, scope, 0x502, "watcher-a", "recv-watch", "ping", 1_000, true);
    FakeDrainRuntime.drainSlot(&app, slot, chat, scope, 1_000, 1_000);
    try std.testing.expect(slot.watches != null);
    try std.testing.expectEqual(@as(usize, 1), slot.watches.?.count());
    try std.testing.expectEqual(@as(?i64, 1_000 + intercom.watch_probe_interval_ms), FakeDrainRuntime.nextWakeMs(&app));
    var loaded: [intercom.max_idle_watches]intercom.IdleWatch = undefined;
    try std.testing.expectEqual(@as(usize, 1), intercom.loadWatches(io, scope, "recv-watch", &loaded, 1_000));
    try std.testing.expectEqual(@as(i64, 1_000 + intercom.idle_watch_ttl_ms), loaded[0].expires_ms);

    // Busy, hold, monitoring, handoff mail, compaction, and active debounce suppress idle/blocked firing.
    FakeDrainRuntime.syncWatches(&app, slot, chat, scope, 1_100, 1_100);
    app.main_agent.worker.processing = false;
    app.main_agent.wait_card_prompt.active = true;
    FakeDrainRuntime.syncWatches(&app, slot, chat, scope, 1_200, 1_200);
    app.main_agent.wait_card_prompt.active = false;
    app.main_agent.monitors.active_count = 1;
    FakeDrainRuntime.syncWatches(&app, slot, chat, scope, 1_300, 1_300);
    app.main_agent.monitors.active_count = 0;
    app.handoff_mail_waiting = true;
    FakeDrainRuntime.syncWatches(&app, slot, chat, scope, 1_400, 1_400);
    app.handoff_mail_waiting = false;
    app.main_agent.submission.compaction_pending = true;
    FakeDrainRuntime.syncWatches(&app, slot, chat, scope, 1_500, 1_500);
    app.main_agent.submission.compaction_pending = false;
    app.main_agent.worker.compaction_status = .running;
    FakeDrainRuntime.syncWatches(&app, slot, chat, scope, 1_600, 1_600);
    app.main_agent.worker.compaction_status = .idle;
    slot.debounce.armOrBump(1_600);
    FakeDrainRuntime.syncWatches(&app, slot, chat, scope, 1_700, 1_700);
    slot.debounce.clear();
    try popAllInboxBodies(alloc, io, scope, "watcher-a", &notices);
    try std.testing.expectEqual(@as(usize, 0), notices.items.len);

    // Permission approval fires `blocked` once and unlinks watches.json.
    app.main_agent.approval_prompt.active = true;
    FakeDrainRuntime.syncWatches(&app, slot, chat, scope, 1_800, 1_800);
    FakeDrainRuntime.syncWatches(&app, slot, chat, scope, 1_900, 1_900);
    app.main_agent.approval_prompt.active = false;
    try popAllInboxBodies(alloc, io, scope, "watcher-a", &notices);
    try std.testing.expectEqual(@as(usize, 1), notices.items.len);
    try std.testing.expectEqualStrings("Session is now blocked.", notices.items[0]);
    try std.testing.expect(slot.watches == null);
    try std.testing.expectEqual(@as(usize, 0), intercom.loadWatches(io, scope, "recv-watch", &loaded, 2_000));
    try std.testing.expectEqual(@as(?i64, null), FakeDrainRuntime.nextWakeMs(&app));

    // Question prompt also fires `blocked` once.
    const ws_q = ensureWatches(alloc, slot, 2_000) orelse return error.OutOfMemory;
    try std.testing.expect(ws_q.arm("watcher-a", 2_000));
    app.main_agent.question_prompt.active = true;
    FakeDrainRuntime.syncWatches(&app, slot, chat, scope, 2_100, 2_100);
    app.main_agent.question_prompt.active = false;
    try popAllInboxBodies(alloc, io, scope, "watcher-a", &notices);
    try std.testing.expectEqual(@as(usize, 2), notices.items.len);
    try std.testing.expectEqualStrings("Session is now blocked.", notices.items[1]);
    try std.testing.expect(slot.watches == null);

    // Re-arm and clear all blockers -> fires `idle` once.
    try enqueueTestPeerMsg(io, scope, 0x503, "watcher-a", "recv-watch", "again", 20_000, true);
    FakeDrainRuntime.drainSlot(&app, slot, chat, scope, 20_000, 20_000);
    FakeDrainRuntime.syncWatches(&app, slot, chat, scope, 20_000, 20_000);
    FakeDrainRuntime.syncWatches(&app, slot, chat, scope, 20_100, 20_100);
    try popAllInboxBodies(alloc, io, scope, "watcher-a", &notices);
    try std.testing.expectEqual(@as(usize, 3), notices.items.len);
    try std.testing.expectEqualStrings("Session is now idle.", notices.items[2]);
    try std.testing.expect(slot.watches == null);

    // Dead watcher is pruned at the 30 s probe without firing.
    app.main_agent.worker.processing = true;
    try enqueueTestPeerMsg(io, scope, 0x504, "watcher-dead", "recv-watch", "watch me", 30_000, true);
    FakeDrainRuntime.drainSlot(&app, slot, chat, scope, 30_000, 30_000);
    watcher_dead.lock.close(io);
    dead_open = false;
    FakeDrainRuntime.syncWatches(&app, slot, chat, scope, 30_000 + intercom.watch_probe_interval_ms, 30_000 + intercom.watch_probe_interval_ms);
    try std.testing.expect(slot.watches == null);
    try std.testing.expect(!intercom.hasPendingMail(io, scope, "watcher-dead"));
    try std.testing.expectEqual(@as(usize, 0), intercom.loadWatches(io, scope, "recv-watch", &loaded, 70_000));

    // withdrawSession fires `closed` once, unlinks watches.json, and frees watches.
    var created = false;
    const slot2 = slotFor(alloc, app.intercom.slots.?, io, scope, "recv-close", 0, &created) orelse return error.TestUnexpectedResult;
    slot2.last_mode = .auto;
    const ws2 = ensureWatches(alloc, slot2, 40_000) orelse return error.OutOfMemory;
    try std.testing.expect(ws2.arm("watcher-a", io_mod.milliTimestamp()));
    persistWatches(ws2.slice(), io, scope, "recv-close");
    FakeDrainRuntime.withdrawSession(&app, "recv-close");
    try std.testing.expect(!slot2.active);
    try std.testing.expect(slot2.watches == null);
    try std.testing.expectEqual(@as(usize, 0), intercom.loadWatches(io, scope, "recv-close", &loaded, 0));
    try popAllInboxBodies(alloc, io, scope, "watcher-a", &notices);
    try std.testing.expectEqual(@as(usize, 4), notices.items.len);
    try std.testing.expectEqualStrings("Session is now closed.", notices.items[3]);

    // withdrawAll also fires `closed` and frees watches cleanly (verified by testing.allocator).
    const ws1 = ensureWatches(alloc, slot, 50_000) orelse return error.OutOfMemory;
    try std.testing.expect(ws1.arm("watcher-a", io_mod.milliTimestamp()));
    persistWatches(ws1.slice(), io, scope, "recv-watch");
    FakeDrainRuntime.withdrawAll(&app);
    try std.testing.expectEqual(@as(usize, 0), intercom.loadWatches(io, scope, "recv-watch", &loaded, 0));
    try popAllInboxBodies(alloc, io, scope, "watcher-a", &notices);
    try std.testing.expectEqual(@as(usize, 5), notices.items.len);
    try std.testing.expectEqualStrings("Session is now closed.", notices.items[4]);
}

var peer_scan_test_wake_event: std.Io.Event = .unset;
var peer_scan_test_wake_count: std.atomic.Value(usize) = .init(0);

fn onPeerScanTestWake() void {
    _ = peer_scan_test_wake_count.fetchAdd(1, .acq_rel);
    peer_scan_test_wake_event.set(io_mod.getIo());
}

fn waitForPeerScanForTest(state: *const State) !void {
    const testing_event = @import("../shared/testing_event.zig");
    if (state.peer_scan_job == null) {
        loop_wake.disarm();
        return;
    }
    try std.testing.expect(testing_event.setInTime(&peer_scan_test_wake_event));
    loop_wake.disarm();
}

test "async peer scan runs once per at_offset, keeps stale files, filters self and foreign host, disambiguates handles, and wakes loop_wake" {
    if (comptime !supported or builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base_path);
    const dirs = try openScopeFolderIn(base_path, "fx-home", "scope-scan");

    var app: FakeDrainApp = .{ .alloc = alloc };
    defer app.deinit();
    defer FakeDrainRuntime.withdrawAll(&app);
    defer loop_wake.disarm();
    peer_scan_test_wake_count.store(0, .release);

    app.intercom.enabled = true;
    app.intercom.dirs = dirs;
    const local_host = "local-host";
    @memcpy(app.intercom.host_buf[0..local_host.len], local_host);
    app.intercom.host_len = local_host.len;

    // Live self, two colliding local peers, one foreign-host peer, and one stale unlocked pair.
    var offer_self = try intercom.Offer.take(io, dirs.scope, "self-sess");
    defer offer_self.withdraw(io, dirs.scope);
    try offer_self.write(io, dirs.scope, .{ .id = "self-sess", .title = "me", .folder = "/Users/example/repo", .mode = "auto", .state = .idle, .activity_ms = 100, .pid = 1, .started_ms = 1, .host = local_host });

    var offer_a = try intercom.Offer.take(io, dirs.scope, "sess-example-1");
    defer offer_a.withdraw(io, dirs.scope);
    try offer_a.write(io, dirs.scope, .{ .id = "sess-example-1", .title = "api", .folder = "/Users/example/repo", .mode = "full-access", .state = .working, .activity_ms = 300, .pid = 2, .started_ms = 1, .host = local_host, .blocked = .permission });

    var offer_b = try intercom.Offer.take(io, dirs.scope, "cand-251046");
    defer offer_b.withdraw(io, dirs.scope);
    try offer_b.write(io, dirs.scope, .{ .id = "cand-251046", .title = "web", .folder = "/Users/example/other", .mode = "ask", .state = .idle, .activity_ms = 200, .pid = 3, .started_ms = 1, .host = local_host });

    var offer_foreign = try intercom.Offer.take(io, dirs.scope, "foreign-sess");
    defer offer_foreign.withdraw(io, dirs.scope);
    try offer_foreign.write(io, dirs.scope, .{ .id = "foreign-sess", .title = "remote", .folder = "/Users/example/repo", .mode = "auto", .state = .idle, .activity_ms = 400, .pid = 4, .started_ms = 1, .host = "other-host" });

    const stale_json = "stale-sess.0123456789abcdef.json";
    const stale_lock = "stale-sess.0123456789abcdef.lock";
    const orphan_lock = "orphan-sess.fedcba9876543210.lock";
    try dirs.scope.writeFile(io, .{ .sub_path = stale_json, .data = "{\"version\":1,\"id\":\"stale-sess\",\"title\":\"\",\"folder\":\"/Users/example/repo\",\"mode\":\"ask\",\"state\":\"idle\",\"activity_ms\":1,\"pid\":9,\"started_ms\":1,\"host\":\"local-host\"}" });
    try dirs.scope.writeFile(io, .{ .sub_path = stale_lock, .data = "" });
    try dirs.scope.writeFile(io, .{ .sub_path = orphan_lock, .data = "" });

    peer_scan_test_wake_event = .unset;
    loop_wake.arm(onPeerScanTestWake);
    FakeDrainRuntime.requestPeerScan(&app, 5, "self-sess");
    FakeDrainRuntime.requestPeerScan(&app, 5, "self-sess");
    try std.testing.expectEqual(@as(usize, 1), app.intercom.peer_scan_started_count);

    try waitForPeerScanForTest(&app.intercom);
    FakeDrainRuntime.collectPeerScan(&app);
    try std.testing.expect(peer_scan_test_wake_count.load(.acquire) >= 1);
    try std.testing.expectEqual(@as(usize, 1), app.shell.render_requests.footer_count);

    // Same `at_offset` does not launch a second scan even after completion.
    FakeDrainRuntime.requestPeerScan(&app, 5, "self-sess");
    try std.testing.expectEqual(@as(usize, 1), app.intercom.peer_scan_started_count);

    // Stale files and orphan lock remain untouched (`prune_stale = false`).
    _ = try dirs.scope.statFile(io, stale_json, .{});
    _ = try dirs.scope.statFile(io, stale_lock, .{});
    _ = try dirs.scope.statFile(io, orphan_lock, .{});

    const peers = FakeDrainRuntime.cachedPeers(&app);
    try std.testing.expectEqual(@as(usize, 2), peers.len);
    var saw_a = false;
    var saw_b = false;
    for (peers) |peer| {
        try std.testing.expect(!std.mem.eql(u8, peer.id, "self-sess"));
        try std.testing.expect(!std.mem.eql(u8, peer.id, "foreign-sess"));
        if (std.mem.eql(u8, peer.id, "sess-example-1")) {
            saw_a = true;
            try std.testing.expectEqualStrings("round-yak.22f7", peer.handle);
            try std.testing.expectEqualStrings("needs approval", peer.state_label);
        } else if (std.mem.eql(u8, peer.id, "cand-251046")) {
            saw_b = true;
            try std.testing.expect(std.mem.startsWith(u8, peer.handle, "round-yak."));
        }
    }
    try std.testing.expect(saw_a and saw_b);

    // Changing `at_offset` launches a second generation-tagged scan.
    const gen_before = app.intercom.peer_scan_generation;
    peer_scan_test_wake_event = .unset;
    loop_wake.arm(onPeerScanTestWake);
    FakeDrainRuntime.requestPeerScan(&app, 12, "self-sess");
    try std.testing.expectEqual(@as(usize, 2), app.intercom.peer_scan_started_count);
    try std.testing.expectEqual(gen_before + 1, app.intercom.peer_scan_generation);
    // Closing before collection advances generation so the stale scan does not repaint `.footer`.
    try waitForPeerScanForTest(&app.intercom);
    app.intercom.peer_scan_generation +%= 1;
    FakeDrainRuntime.collectPeerScan(&app);
    try std.testing.expectEqual(@as(usize, 1), app.shell.render_requests.footer_count);
}

test "doorbell wake drains before 2_000 ms sweep, detachDoorbell resets fd, and noteResume arms force scan" {
    if (comptime !supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    defer resetCloseSnapshotForTest(io);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var v2: FakeV2 = .{ .session_id = "recv-db" };
    var app: FakeDrainApp = undefined;
    const slot = try initFakeDrainApp(alloc, io, &tmp, &v2, &app);
    defer FakeDrainRuntime.withdrawAll(&app);
    defer app.deinit();
    const scope = app.intercom.dirs.?.scope;

    try std.testing.expectEqual(@as(i64, 2_000), inbox_poll_interval_ms);
    try std.testing.expectEqual(invalid_fd, FakeDrainRuntime.doorbellFd(&app));

    var sender = try publishTestContact(io, scope, "sender-db", "auto", "/Users/example/repo", "studio");
    defer sender.withdraw(io, scope);

    app.main_agent.worker.processing = true;
    const chat: FakeDrainRuntime.Chat = .{
        .id = "recv-db",
        .title = "recv",
        .mode = "auto",
        .state = .working,
        .agent = &app.main_agent,
    };

    // Initial poll schedules the next fallback sweep at +2_000 ms.
    try enqueueTestPeerMsg(io, scope, 0x601, "sender-db", "recv-db", "m1", 1_000, false);
    FakeDrainRuntime.pollAndDrainSlot(&app, slot, chat, scope, 1_000, 1_000, false);
    try std.testing.expectEqual(@as(usize, 1), app.posted.items.len);
    try std.testing.expectEqual(@as(i64, 3_000), slot.inbox_next_poll_ms);

    // Without a doorbell wake, a message at 1_500 waits for the 2_000 ms sweep.
    try enqueueTestPeerMsg(io, scope, 0x602, "sender-db", "recv-db", "m2", 1_500, false);
    FakeDrainRuntime.pollAndDrainSlot(&app, slot, chat, scope, 1_500, 1_500, false);
    try std.testing.expectEqual(@as(usize, 1), app.posted.items.len);

    // At 3_000 ms the fallback sweep delivers it (shift cached mtime by 1 s for coarse-mtime FS determinism).
    slot.inbox_stamp.?.mtime_ns -|= std.time.ns_per_s;
    FakeDrainRuntime.pollAndDrainSlot(&app, slot, chat, scope, 3_000, 3_000, false);
    try std.testing.expectEqual(@as(usize, 2), app.posted.items.len);
    try std.testing.expectEqual(@as(i64, 5_000), slot.inbox_next_poll_ms);

    // Bind a doorbell via `/tmp` fallback so path length is independent of checkout location.
    var long_scope: [90]u8 = @splat('s');
    long_scope[0] = '/';
    app.intercom.doorbell = try intercom.Doorbell.bind(io, scope, &long_scope, null);
    const db_fd = FakeDrainRuntime.doorbellFd(&app);
    try std.testing.expect(db_fd >= 0);

    // Ringing the doorbell wakes a busy slot immediately at 3_200 ms (< 5_000 ms),
    // even when the cached stamp matches the current directory stamp.
    try enqueueTestPeerMsg(io, scope, 0x603, "sender-db", "recv-db", "m3", 3_200, false);
    slot.inbox_stamp = intercom.pollInboxStamp(io, scope, "recv-db");
    intercom.ringDoorbell(app.intercom.doorbell.?.path());
    try std.testing.expect(app.intercom.doorbell.?.drain());
    try std.testing.expect(!app.intercom.doorbell.?.drain());
    FakeDrainRuntime.pollAndDrainSlot(&app, slot, chat, scope, 3_200, 3_200, true);
    try std.testing.expectEqual(@as(usize, 3), app.posted.items.len);

    // Disabled state hides doorbellFd; detachDoorbell closes it and resets fd to -1.
    app.intercom.enabled = false;
    try std.testing.expectEqual(invalid_fd, FakeDrainRuntime.doorbellFd(&app));
    app.intercom.force_drain_all = false;
    FakeDrainRuntime.noteResume(&app);
    try std.testing.expect(!app.intercom.force_drain_all);

    app.intercom.enabled = true;
    try std.testing.expectEqual(db_fd, FakeDrainRuntime.doorbellFd(&app));
    FakeDrainRuntime.noteResume(&app);
    try std.testing.expect(app.intercom.force_drain_all);

    FakeDrainRuntime.detachDoorbell(&app);
    try std.testing.expectEqual(invalid_fd, FakeDrainRuntime.doorbellFd(&app));
    try std.testing.expect(app.intercom.doorbell == null);
}

test "pollAndDrainSlot retries once on same-second mtime change and fireWatches rings watcher doorbell" {
    if (comptime !supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    defer resetCloseSnapshotForTest(io);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var v2: FakeV2 = .{ .session_id = "recv-sec" };
    var app: FakeDrainApp = undefined;
    const slot = try initFakeDrainApp(alloc, io, &tmp, &v2, &app);
    defer FakeDrainRuntime.withdrawAll(&app);
    defer app.deinit();
    const scope = app.intercom.dirs.?.scope;

    var long_scope: [90]u8 = @splat('s');
    long_scope[0] = '/';
    var watcher_db = try intercom.Doorbell.bind(io, scope, &long_scope, null);
    defer watcher_db.close(io);

    var watcher = try intercom.Offer.take(io, scope, "watcher-db");
    defer watcher.withdraw(io, scope);
    try watcher.write(io, scope, .{
        .id = "watcher-db",
        .title = "watcher-db",
        .folder = "/Users/example/repo",
        .mode = "auto",
        .state = .idle,
        .activity_ms = 1_000,
        .pid = intercom.processId(),
        .started_ms = 1_000,
        .host = "studio",
        .doorbell = watcher_db.path(),
    });

    app.main_agent.worker.processing = true;
    const chat: FakeDrainRuntime.Chat = .{
        .id = "recv-sec",
        .title = "recv",
        .mode = "auto",
        .state = .working,
        .agent = &app.main_agent,
    };

    try enqueueTestPeerMsg(io, scope, 0x701, "watcher-db", "recv-sec", "s1", 1_000, false);
    FakeDrainRuntime.pollAndDrainSlot(&app, slot, chat, scope, 1_000, 1_000, false);
    try std.testing.expectEqual(@as(usize, 1), app.posted.items.len);
    try std.testing.expect(!slot.drain_retry_needed);

    // Same-second mtime change sets drain_retry_needed once.
    try enqueueTestPeerMsg(io, scope, 0x702, "watcher-db", "recv-sec", "s2", 3_000, false);
    const cur_stamp = intercom.pollInboxStamp(io, scope, "recv-sec") orelse return error.TestUnexpectedResult;
    var same_sec_prev = cur_stamp;
    same_sec_prev.mtime_ns = if (@rem(cur_stamp.mtime_ns, std.time.ns_per_s) > 0) cur_stamp.mtime_ns - 1 else cur_stamp.mtime_ns + 1;
    slot.inbox_stamp = same_sec_prev;
    FakeDrainRuntime.pollAndDrainSlot(&app, slot, chat, scope, 3_000, 3_000, false);
    try std.testing.expectEqual(@as(usize, 2), app.posted.items.len);
    try std.testing.expect(slot.drain_retry_needed);

    // Next poll drains even with an unchanged stamp (coarse-mtime update) and clears retry.
    try enqueueTestPeerMsg(io, scope, 0x703, "watcher-db", "recv-sec", "s3", 5_000, true);
    slot.inbox_stamp = intercom.pollInboxStamp(io, scope, "recv-sec");
    FakeDrainRuntime.pollAndDrainSlot(&app, slot, chat, scope, 5_000, 5_000, false);
    try std.testing.expectEqual(@as(usize, 3), app.posted.items.len);
    try std.testing.expect(!slot.drain_retry_needed);

    // Transitioning to idle fires the watch notice and rings watcher-db's doorbell.
    app.main_agent.worker.processing = false;
    FakeDrainRuntime.syncWatches(&app, slot, chat, scope, 5_100, 5_100);
    try std.testing.expect(watcher_db.drain());
}

const FakeHoldApp = struct {
    const FakeHoldAgent = struct {
        role: agents.Role = .instance,
        worker: FakeWorker = .{},
        stream: struct { active: bool = false } = .{},
        submission: struct { pending: ?u8 = null, compaction_pending: bool = false } = .{},
        approval_prompt: approval_prompt.ApprovalPrompt = .{},
        question_prompt: struct {
            active: bool = false,
            pub fn isActive(self: @This()) bool {
                return self.active;
            }
        } = .{},
        wait_card_prompt: struct {
            active: bool = false,
            pub fn isActive(self: @This()) bool {
                return self.active;
            }
        } = .{},
        pending_images: std.ArrayList(u8) = .empty,
        session_persistence: struct {
            v2: ?*FakeV2 = null,
            js_host_session: ?struct { state: struct { id: []const u8 } } = null,
        } = .{},
    };

    const FakeRenderRequests = struct {
        footer_count: usize = 0,
        modal_count: usize = 0,

        pub fn request(self: *@This(), reason: anytype) void {
            if (reason == .footer) self.footer_count += 1;
            if (reason == .modal) self.modal_count += 1;
        }
    };

    alloc: Allocator,
    workspace_root: []const u8 = "/Users/example/repo",
    intercom: State = .{},
    main_agent: FakeHoldAgent = .{},
    approval_screen: struct {
        clears: usize = 0,
        pub fn clear(self: *@This()) void {
            self.clears += 1;
        }
    } = .{},
    shell: struct { render_requests: FakeRenderRequests = .{} } = .{},
    input_runtime: struct {
        holds_input: bool = false,
        paste: struct {
            is_active: bool = false,
            pub fn active(self: @This()) bool {
                return self.is_active;
            }
        } = .{},
        late_paste: struct {
            is_active: bool = false,
            pub fn active(self: @This()) bool {
                return self.is_active;
            }
        } = .{},

        pub fn composerHoldsInput(self: *const @This()) bool {
            return self.holds_input;
        }
    } = .{},
    menu_active: bool = false,
    instances: struct { agents_menu: struct { open: bool = false } = .{} } = .{},
    terminal: struct { alternate_screen_owner: enum { none, full_transcript } = .none } = .{},
    untrusted_workspace: bool = false,
    attention_count: usize = 0,
    notice_count: usize = 0,
    last_notice_tone: ?types.NoticeTone = null,
    last_notice_body: std.ArrayList(u8) = .empty,
    posted: std.ArrayList(struct {
        text: []u8,
        author: types.MessageAuthor,
        mail: agent_frame.MailKind,
        peer_tainted: bool,
    }) = .empty,

    fn deinit(self: *@This()) void {
        self.main_agent.approval_prompt.deinit(self.alloc);
        self.main_agent.pending_images.deinit(self.alloc);
        self.last_notice_body.deinit(self.alloc);
        for (self.posted.items) |item| self.alloc.free(item.text);
        self.posted.deinit(self.alloc);
    }

    pub fn workspaceUntrustedForPeer(self: *const @This()) bool {
        return self.untrusted_workspace;
    }

    pub fn anyMenuOrPickerActive(self: *const @This(), _: *const FakeHoldAgent) bool {
        return self.menu_active;
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }

    pub fn dispatchAttentionRequired(self: *@This(), _: *FakeHoldAgent, _: u64, _: anytype) void {
        self.attention_count += 1;
    }

    pub fn writeDomainNotice(self: *@This(), notice: types.SemanticNotice, _: bool) !void {
        self.notice_count += 1;
        self.last_notice_tone = notice.tone;
        self.last_notice_body.clearRetainingCapacity();
        try self.last_notice_body.appendSlice(self.alloc, notice.body);
    }

    pub fn postAgentMessageWithTaint(
        self: *@This(),
        target: *FakeHoldAgent,
        text: []const u8,
        author: types.MessageAuthor,
        mail: agent_frame.MailKind,
        peer_tainted: bool,
    ) !void {
        if (mail == .message and author == .peer) target.worker.releasePeerMessage();
        const copy = try self.alloc.dupe(u8, text);
        errdefer self.alloc.free(copy);
        try self.posted.append(self.alloc, .{
            .text = copy,
            .author = author,
            .mail = mail,
            .peer_tainted = peer_tainted,
        });
    }
};

const FakeHoldRuntime = Runtime(FakeHoldApp);

fn initFakeHoldApp(alloc: Allocator, io: std.Io, tmp: *std.testing.TmpDir, v2: *FakeV2, app: *FakeHoldApp) !*OfferSlot {
    const base_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base_path);
    const dirs = try openScopeFolderIn(base_path, "fx-home", "scope1");
    app.* = .{ .alloc = alloc };
    app.intercom.enabled = true;
    app.intercom.dirs = dirs;
    const host = "studio";
    @memcpy(app.intercom.host_buf[0..host.len], host);
    app.intercom.host_len = host.len;
    app.main_agent.session_persistence.v2 = v2;
    const slots = ensureSlots(alloc, &app.intercom, 0) orelse return error.OutOfMemory;
    var created = false;
    return slotFor(alloc, slots, io, dirs.scope, v2.session_id, 0, &created) orelse return error.TestUnexpectedResult;
}

test "folderRequiresPeerHold matches the 4 untrusted-folder triggers and passes plain repos" {
    try std.testing.expect(!folderRequiresPeerHold(false, false, 0, 0, false));
    try std.testing.expect(folderRequiresPeerHold(true, false, 0, 0, false));
    try std.testing.expect(folderRequiresPeerHold(false, true, 0, 0, false));
    try std.testing.expect(folderRequiresPeerHold(false, false, 1, 0, false));
    try std.testing.expect(folderRequiresPeerHold(false, false, 0, 2, false));
    try std.testing.expect(folderRequiresPeerHold(false, false, 0, 0, true));
}

test "hold queue coalesces attention, enforces 6 deferrals, preempts safely, and handles deny/allow/grants/withdraw" {
    if (comptime !supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    defer resetCloseSnapshotForTest(io);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var v2: FakeV2 = .{ .session_id = "recv-hold" };
    var app: FakeHoldApp = undefined;
    const slot = try initFakeHoldApp(alloc, io, &tmp, &v2, &app);
    defer app.deinit();
    defer FakeHoldRuntime.withdrawAll(&app);
    const scope = app.intercom.dirs.?.scope;

    var full_sender = try publishTestContact(io, scope, "peer-full", "full-access", "/Users/example/repo", "studio");
    defer full_sender.withdraw(io, scope);
    var other_plain = try publishTestContact(io, scope, "peer-plain", "ask", "/Users/example/other", "studio");
    defer other_plain.withdraw(io, scope);

    const chat: FakeHoldRuntime.Chat = .{
        .id = "recv-hold",
        .title = "recv",
        .mode = "auto",
        .state = .idle,
        .agent = &app.main_agent,
    };

    // Plain repo cross-folder same-class (ask -> auto) delivers immediately without hold.
    const m_plain = "00000000000000000000000000000700";
    try std.testing.expectEqual(intercom.EnqueueResult.queued, try intercom.spoolEnqueue(io, scope, .{
        .msg_id = m_plain,
        .source = .intercom,
        .from_id = "peer-plain",
        .from_name = "plain",
        .from_mode = .ask,
        .to_id = "recv-hold",
        .sent_ms = 1_000,
        .hop = 0,
        .host = "studio",
        .body = "same class plain repo",
    }, 1_000));
    FakeHoldRuntime.drainSlot(&app, slot, chat, scope, 1_000, 1_000);
    try std.testing.expectEqual(@as(usize, 1), app.posted.items.len);
    try std.testing.expect(!FakeHoldRuntime.hasHeldPeerMessage(&app));
    try std.testing.expectEqual(@as(usize, 0), app.attention_count);

    // Enqueue 3 cross-class messages from peer-full + 1 unknown-mode recipient test later.
    const m1 = "00000000000000000000000000000701";
    const m2 = "00000000000000000000000000000702";
    const m3 = "00000000000000000000000000000703";
    for ([_][]const u8{ m1, m2, m3 }, 0..) |mid, idx| {
        try std.testing.expectEqual(intercom.EnqueueResult.queued, try intercom.spoolEnqueue(io, scope, .{
            .msg_id = mid,
            .source = .intercom,
            .from_id = "peer-full",
            .from_name = "full",
            .from_mode = .full_access,
            .to_id = "recv-hold",
            .sent_ms = 2_000 + @as(i64, @intCast(idx)),
            .hop = 0,
            .host = "studio",
            .body = "cross",
            .notify_when_idle = idx == 1,
        }, 2_000 + @as(i64, @intCast(idx))));
    }
    FakeHoldRuntime.drainSlot(&app, slot, chat, scope, 2_100, 2_100);
    try std.testing.expectEqual(@as(usize, 1), app.attention_count);
    try std.testing.expect(FakeHoldRuntime.hasHeldPeerMessage(&app));
    try std.testing.expectEqual(@as(usize, 3), FakeHoldRuntime.deferredHeldPeerCount(&app, "recv-hold"));
    try std.testing.expect(slot.watches == null);

    // All 6 deferral conditions keep the card off ApprovalPrompt.
    app.input_runtime.holds_input = true;
    FakeHoldRuntime.syncPresentedHold(&app, slot, chat, scope);
    try std.testing.expect(!app.main_agent.approval_prompt.isActive());
    app.input_runtime.holds_input = false;

    try app.main_agent.pending_images.append(alloc, 1);
    FakeHoldRuntime.syncPresentedHold(&app, slot, chat, scope);
    try std.testing.expect(!app.main_agent.approval_prompt.isActive());
    app.main_agent.pending_images.clearRetainingCapacity();

    app.input_runtime.paste.is_active = true;
    FakeHoldRuntime.syncPresentedHold(&app, slot, chat, scope);
    try std.testing.expect(!app.main_agent.approval_prompt.isActive());
    app.input_runtime.paste.is_active = false;

    app.menu_active = true;
    FakeHoldRuntime.syncPresentedHold(&app, slot, chat, scope);
    try std.testing.expect(!app.main_agent.approval_prompt.isActive());
    app.menu_active = false;

    app.instances.agents_menu.open = true;
    FakeHoldRuntime.syncPresentedHold(&app, slot, chat, scope);
    try std.testing.expect(!app.main_agent.approval_prompt.isActive());
    app.instances.agents_menu.open = false;

    app.terminal.alternate_screen_owner = .full_transcript;
    FakeHoldRuntime.syncPresentedHold(&app, slot, chat, scope);
    try std.testing.expect(!app.main_agent.approval_prompt.isActive());
    app.terminal.alternate_screen_owner = .none;

    app.main_agent.question_prompt.active = true;
    FakeHoldRuntime.syncPresentedHold(&app, slot, chat, scope);
    try std.testing.expect(!app.main_agent.approval_prompt.isActive());
    app.main_agent.question_prompt.active = false;

    _ = try app.main_agent.approval_prompt.syncRequest(alloc, .{ .id = 9, .label = "shell.run ls" });
    FakeHoldRuntime.syncPresentedHold(&app, slot, chat, scope);
    try std.testing.expect(!app.main_agent.approval_prompt.isPeerMessage());
    app.main_agent.approval_prompt.clear(alloc);

    // Clear all deferrals -> m1 presents with default choice_index = 2 (Deny) and queued_extra = 2.
    FakeHoldRuntime.syncPresentedHold(&app, slot, chat, scope);
    try std.testing.expect(app.main_agent.approval_prompt.isPeerMessage());
    try std.testing.expectEqual(@as(u8, 2), app.main_agent.approval_prompt.decision.choice_index);
    try std.testing.expectEqual(@as(usize, 2), app.main_agent.approval_prompt.peer_message.?.queued_extra);
    try std.testing.expectEqual(@as(usize, 0), FakeHoldRuntime.deferredHeldPeerCount(&app, "recv-hold"));
    try std.testing.expect(!FakeHoldRuntime.hasActivePermissionOrQuestion(&app, &app.main_agent));

    // Preemption puts m1 back at FIFO front without writing ack/ or unlinking new/.
    FakeHoldRuntime.preemptPeerMessageApproval(&app, &app.main_agent);
    try std.testing.expect(!app.main_agent.approval_prompt.isActive());
    try std.testing.expectEqual(@as(usize, 3), FakeHoldRuntime.deferredHeldPeerCount(&app, "recv-hold"));
    try std.testing.expectEqualStrings(m1, slot.holds.?.items[0].msgId());
    try std.testing.expectError(error.FileNotFound, readAckAlloc(alloc, io, scope, "recv-hold", m1));

    // Re-present m1 and Deny -> ack status=denied reason=denied, unpinned .cancelled row, v2 untouched.
    const syncs_before_deny = v2.sync_calls;
    const posted_before_deny = app.posted.items.len;
    FakeHoldRuntime.syncPresentedHold(&app, slot, chat, scope);
    FakeHoldRuntime.answerPeerMessageApproval(&app, &app.main_agent, .deny);
    try std.testing.expectEqual(syncs_before_deny, v2.sync_calls);
    try std.testing.expectEqual(posted_before_deny, app.posted.items.len);
    try expectAckContains(alloc, io, scope, "recv-hold", m1, "\"status\":\"denied\"");
    try expectAckContains(alloc, io, scope, "recv-hold", m1, "\"reason\":\"denied\"");
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    try std.testing.expectEqual(@as(?types.NoticeTone, .cancelled), app.last_notice_tone);
    try std.testing.expect(std.mem.startsWith(u8, app.last_notice_body.items, "Message denied from @"));
    try std.testing.expectEqual(@as(usize, 1), app.attention_count);

    // Present m2 and Allow once -> delivers m2, arms notify_when_idle, leaves m3 held without grant.
    FakeHoldRuntime.syncPresentedHold(&app, slot, chat, scope);
    FakeHoldRuntime.answerPeerMessageApproval(&app, &app.main_agent, .once);
    try std.testing.expectEqual(posted_before_deny + 1, app.posted.items.len);
    try expectAckContains(alloc, io, scope, "recv-hold", m2, "\"status\":\"delivered\"");
    try std.testing.expect(slot.watches != null);
    try std.testing.expect(slot.grants == null);
    try std.testing.expectEqual(@as(usize, 1), FakeHoldRuntime.deferredHeldPeerCount(&app, "recv-hold"));

    // Enqueue m4 from peer-full, then Allow this session on m3 -> grants and releases m4.
    const m4 = "00000000000000000000000000000704";
    try std.testing.expectEqual(intercom.EnqueueResult.queued, try intercom.spoolEnqueue(io, scope, .{
        .msg_id = m4,
        .source = .intercom,
        .from_id = "peer-full",
        .from_name = "full",
        .from_mode = .full_access,
        .to_id = "recv-hold",
        .sent_ms = 2_500,
        .hop = 0,
        .host = "studio",
        .body = "follow",
    }, 2_500));
    FakeHoldRuntime.drainSlot(&app, slot, chat, scope, 2_500, 2_500);
    FakeHoldRuntime.syncPresentedHold(&app, slot, chat, scope);
    FakeHoldRuntime.answerPeerMessageApproval(&app, &app.main_agent, .always);
    try expectAckContains(alloc, io, scope, "recv-hold", m3, "\"status\":\"delivered\"");
    try std.testing.expect(slot.grants != null);
    try std.testing.expect(slot.drain_retry_needed);
    try std.testing.expect(!FakeHoldRuntime.hasHeldPeerMessage(&app));
    FakeHoldRuntime.drainSlot(&app, slot, chat, scope, 2_600, 2_600);
    try expectAckContains(alloc, io, scope, "recv-hold", m4, "\"status\":\"delivered\"");

    // Grant survives auto <-> ask, clears on class flip to yolo, and never auto-releases holds.
    FakeHoldRuntime.notePermissionModeChanged(&app, &app.main_agent, .auto, .ask);
    try std.testing.expect(slot.grants != null);
    FakeHoldRuntime.notePermissionModeChanged(&app, &app.main_agent, .ask, .yolo);
    try std.testing.expect(slot.grants == null);

    // Clear grants explicitly (`resetNow`).
    const g = ensureGrants(alloc, slot) orelse return error.OutOfMemory;
    try std.testing.expect(g.insert("peer-full", 1_000, .full_access, .prompting));
    FakeHoldRuntime.clearGrants(&app, &app.main_agent);
    try std.testing.expect(slot.grants == null);

    // CLI message in full-access holds (0 -> 1 fires attention again), defaults to choice_index = 1,
    // never records a grant even if `.always` is passed, and withdraw leaves new/ unacked.
    var full_chat = chat;
    full_chat.mode = "full-access";
    const m_cli = "00000000000000000000000000000705";
    const m_cli2 = "00000000000000000000000000000706";
    try std.testing.expectEqual(intercom.EnqueueResult.queued, try intercom.spoolEnqueue(io, scope, .{
        .msg_id = m_cli,
        .source = .cli,
        .from_id = "cli",
        .from_name = "cli",
        .from_mode = .ask,
        .to_id = "recv-hold",
        .sent_ms = 3_000,
        .hop = 0,
        .host = "studio",
        .body = "cli 1",
    }, 3_000));
    try std.testing.expectEqual(intercom.EnqueueResult.queued, try intercom.spoolEnqueue(io, scope, .{
        .msg_id = m_cli2,
        .source = .cli,
        .from_id = "cli",
        .from_name = "cli",
        .from_mode = .ask,
        .to_id = "recv-hold",
        .sent_ms = 3_001,
        .hop = 0,
        .host = "studio",
        .body = "cli 2",
    }, 3_001));
    FakeHoldRuntime.drainSlot(&app, slot, full_chat, scope, 3_100, 3_100);
    try std.testing.expectEqual(@as(usize, 2), app.attention_count);
    FakeHoldRuntime.syncPresentedHold(&app, slot, full_chat, scope);
    try std.testing.expectEqual(@as(u8, 1), app.main_agent.approval_prompt.decision.choice_index);
    try std.testing.expect(!app.main_agent.approval_prompt.peer_message.?.allow_session);
    FakeHoldRuntime.answerPeerMessageApproval(&app, &app.main_agent, .always);
    try std.testing.expect(slot.grants == null);
    try std.testing.expect(FakeHoldRuntime.hasHeldPeerMessage(&app));

    // Unknown recipient mode holds fail-closed; withdrawAll clears holds & grants leaving new/ unacked.
    var bad_chat = chat;
    bad_chat.mode = "mystery";
    const m_unk = "00000000000000000000000000000707";
    try std.testing.expectEqual(intercom.EnqueueResult.queued, try intercom.spoolEnqueue(io, scope, .{
        .msg_id = m_unk,
        .source = .intercom,
        .from_id = "peer-plain",
        .from_name = "plain",
        .from_mode = .ask,
        .to_id = "recv-hold",
        .sent_ms = 3_200,
        .hop = 0,
        .host = "studio",
        .body = "unknown mode",
    }, 3_200));
    FakeHoldRuntime.drainSlot(&app, slot, bad_chat, scope, 3_200, 3_200);
    try std.testing.expectEqual(@as(usize, 2), FakeHoldRuntime.deferredHeldPeerCount(&app, "recv-hold"));
    FakeHoldRuntime.syncPresentedHold(&app, slot, bad_chat, scope);
    try std.testing.expect(app.main_agent.approval_prompt.isPeerMessage());

    FakeHoldRuntime.withdrawSession(&app, "recv-hold");
    try std.testing.expect(!app.main_agent.approval_prompt.isActive());
    try std.testing.expect(slot.holds == null);
    try std.testing.expect(slot.grants == null);
    try std.testing.expectError(error.FileNotFound, readAckAlloc(alloc, io, scope, "recv-hold", m_cli2));
    try std.testing.expectError(error.FileNotFound, readAckAlloc(alloc, io, scope, "recv-hold", m_unk));
}

test "probePeerMentions refreshes live idle/working vs exited/stale/foreign read-only, gates on walkie_talkie, and reuses agent_mentions envelope tag" {
    if (comptime !supported or !experiment_build.native or host_target.is_wasm) return error.SkipZigTest;
    const model_context_encoding = @import("../shared/model_context_encoding.zig");
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base_path);
    const dirs = try openScopeFolderIn(base_path, "fx-home", "scope-probe");

    var app: FakeDrainApp = .{ .alloc = alloc };
    defer app.deinit();
    defer FakeDrainRuntime.withdrawAll(&app);
    const local_host = "local-host";
    app.intercom.enabled = true;
    app.intercom.dirs = dirs;
    @memcpy(app.intercom.host_buf[0..local_host.len], local_host);
    app.intercom.host_len = local_host.len;

    var offer_live = try intercom.Offer.take(io, dirs.scope, "sess-live");
    var live_open = true;
    defer if (live_open) offer_live.withdraw(io, dirs.scope);
    try offer_live.write(io, dirs.scope, .{ .id = "sess-live", .title = "secret title", .folder = "/Users/example/repo", .mode = "auto", .state = .idle, .activity_ms = 100, .pid = 2, .started_ms = 1, .host = local_host });

    var offer_foreign = try intercom.Offer.take(io, dirs.scope, "sess-foreign");
    defer offer_foreign.withdraw(io, dirs.scope);
    try offer_foreign.write(io, dirs.scope, .{ .id = "sess-foreign", .title = "remote", .folder = "/Users/example/repo", .mode = "auto", .state = .working, .activity_ms = 200, .pid = 3, .started_ms = 1, .host = "other-host" });

    const stale_json = "sess-stale.0123456789abcdef.json";
    const stale_lock = "sess-stale.0123456789abcdef.lock";
    try dirs.scope.writeFile(io, .{ .sub_path = stale_json, .data = "{\"version\":1,\"id\":\"sess-stale\",\"title\":\"\",\"folder\":\"/Users/example/repo\",\"mode\":\"ask\",\"state\":\"idle\",\"activity_ms\":1,\"pid\":9,\"started_ms\":1,\"host\":\"local-host\"}" });
    try dirs.scope.writeFile(io, .{ .sub_path = stale_lock, .data = "" });

    const refs = [_]agent_mentions.Ref{
        .{ .start = 0, .len = "@calm-fox".len, .relation = .peer, .id = "sess-live", .label = "calm-fox" },
        .{ .start = 10, .len = "@swift-owl".len, .relation = .peer, .id = "sess-foreign", .label = "swift-owl" },
        .{ .start = 21, .len = "@bold-elk".len, .relation = .peer, .id = "sess-stale", .label = "bold-elk" },
        .{ .start = 31, .len = "@warm-bee".len, .relation = .peer, .id = "sess-absent", .label = "warm-bee" },
    };
    var out: [agent_mentions.max_refs_per_prompt]agent_mentions.ResolvedPeer = undefined;

    const prev_flag = experiments.on(.walkie_talkie);
    defer experiments.forceForTest(.walkie_talkie, prev_flag);

    // Flag off: returns 0 without emitting anything.
    experiments.forceForTest(.walkie_talkie, false);
    try std.testing.expectEqual(@as(usize, 0), FakeDrainRuntime.probePeerMentions(&app, &refs, &out));

    // Flag on: live `.idle`, foreign/stale/absent `.exited`; stale files stay on disk (`prune_stale = false`).
    experiments.forceForTest(.walkie_talkie, true);
    const n1 = FakeDrainRuntime.probePeerMentions(&app, &refs, &out);
    try std.testing.expectEqual(@as(usize, 4), n1);
    try std.testing.expectEqual(agent_mentions.PeerState.idle, out[0].state);
    try std.testing.expectEqual(agent_mentions.PeerState.exited, out[1].state);
    try std.testing.expectEqual(agent_mentions.PeerState.exited, out[2].state);
    try std.testing.expectEqual(agent_mentions.PeerState.exited, out[3].state);
    _ = try dirs.scope.statFile(io, stale_json, .{});
    _ = try dirs.scope.statFile(io, stale_lock, .{});

    // State refresh: `.idle` -> `.working` then withdrawn -> `.exited`.
    try offer_live.write(io, dirs.scope, .{ .id = "sess-live", .title = "secret title", .folder = "/Users/example/repo", .mode = "auto", .state = .working, .activity_ms = 200, .pid = 2, .started_ms = 1, .host = local_host });
    try std.testing.expectEqual(@as(usize, 4), FakeDrainRuntime.probePeerMentions(&app, &refs, &out));
    try std.testing.expectEqual(agent_mentions.PeerState.working, out[0].state);

    const block = (try agent_mentions.formatContextBlock(alloc, out[0..1])).?;
    defer alloc.free(block);
    try std.testing.expect(model_context_encoding.hasCarriedTag(block));
    try std.testing.expect(std.mem.find(u8, block, "secret title") == null);
    var esc_arena = std.heap.ArenaAllocator.init(alloc);
    defer esc_arena.deinit();
    const escaped = try model_context_encoding.escapeCarried(esc_arena.allocator(), block);
    try std.testing.expect(!model_context_encoding.hasCarriedTag(escaped));

    offer_live.withdraw(io, dirs.scope);
    live_open = false;
    try std.testing.expectEqual(@as(usize, 4), FakeDrainRuntime.probePeerMentions(&app, &refs, &out));
    try std.testing.expectEqual(agent_mentions.PeerState.exited, out[0].state);
}

test "agentRunsSessionMessage blocks subagents and closed first instances; blockedState orders permission > question > hold" {
    try std.testing.expect(agentRunsSessionMessage(true, .instance, true, true));
    try std.testing.expect(agentRunsSessionMessage(true, .instance, false, false));
    try std.testing.expect(!agentRunsSessionMessage(true, .instance, true, false));
    try std.testing.expect(!agentRunsSessionMessage(true, .subagent, false, true));
    try std.testing.expect(!agentRunsSessionMessage(false, .instance, true, true));

    var agent: FakeDrainApp.FakeAgent = .{};
    try std.testing.expectEqual(@as(?intercom.Blocked, null), FakeDrainRuntime.blockedState(&agent));
    agent.wait_card_prompt.active = true;
    try std.testing.expectEqual(@as(?intercom.Blocked, .hold), FakeDrainRuntime.blockedState(&agent));
    agent.question_prompt.active = true;
    try std.testing.expectEqual(@as(?intercom.Blocked, .question), FakeDrainRuntime.blockedState(&agent));
    agent.approval_prompt.active = true;
    try std.testing.expectEqual(@as(?intercom.Blocked, .permission), FakeDrainRuntime.blockedState(&agent));
}
