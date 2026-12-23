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
const agents = @import("../agents/agents.zig");
const intercom = @import("../intercom/intercom.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

pub const supported = intercom.supported;

/// Retry interval (awake clock) after a busy lock, write error, or failed open.
const retry_after_ms = 1000;
const max_folder_backoff_ms = 30_000;
const inbox_poll_interval_ms = 250;
const max_write_backoff_ms = 60_000;
const max_chats = agents.max_instances;

/// Owned by this runtime; `App.intercom` holds it (compiled to `void` when
/// `!experiment_build.native or !supported`).
pub const State = struct {
    /// `experimental.walkie_talkie`, read once at startup.
    enabled: bool = false,
    dirs: ?intercom.ScopeDirs = null,
    folder_retry_at_ms: i64 = 0,
    folder_backoff_ms: i64 = retry_after_ms,
    /// Last workspace root rejected by `intercom.validFolder`, so invalid paths
    /// (e.g. containing control characters) are skipped until the folder changes.
    invalid_folder_hash: ?u64 = null,
    invalid_folder_len: usize = 0,
    host_buf: [intercom.max_host_bytes]u8 = undefined,
    host_len: usize = 0,
    scope_buf: [intercom.max_scope_bytes]u8 = undefined,
    scope_len: usize = 0,
    started_ms: i64 = 0,
    /// Lazily allocated on the first offered chat; freed in `withdrawAll`.
    slots: ?*[max_chats]OfferSlot = null,

    fn host(self: *const State) []const u8 {
        return self.host_buf[0..self.host_len];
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

/// A chat currently open in this process.
const Chat = struct {
    id: []const u8,
    title: []const u8,
    mode: []const u8,
    state: intercom.State,
};

pub fn Runtime(comptime App: type) type {
    return struct {
        const AgentsRuntime = app_agents_runtime.Runtime(App);
        const SessionRuntime = app_session_runtime.Runtime(App);

        /// One main-loop pass. Runs after `.first_frame` only.
        pub fn sync(app: *App) void {
            const state = &app.intercom;
            if (!state.enabled) return;
            if (isCloseLatched()) return;
            if (app.shell.render_requests.hasReason(.first_frame)) return;
            const io = io_mod.getIo();
            if (!intercom.validFolder(app.workspace_root)) {
                withdrawInvalidFolder(state, io, app.workspace_root);
                return;
            }
            if (state.invalid_folder_hash != null) {
                state.invalid_folder_hash = null;
                state.invalid_folder_len = 0;
            }
            const awake_now = io_mod.awakeMilliTimestamp();
            const dirs = openFolderIfReady(app, awake_now) orelse return;
            const dir = dirs.scope;
            const now = io_mod.milliTimestamp();

            var chats_buf: [max_chats]Chat = undefined;
            const chats = openChats(app, &chats_buf);
            var snapshot_dirty = false;

            if (state.slots) |slots| {
                for (slots) |*slot| {
                    if (!slot.active) {
                        if (slot.retry_id_len > 0 and findChat(chats, slot.retry_id_buf[0..slot.retry_id_len]) == null) {
                            slot.* = .{};
                        }
                        continue;
                    }
                    if (findChat(chats, slot.offer.chatId()) != null) continue;
                    debug_trace.logf("intercom", "event=withdrawn session={s}", .{slot.offer.chatId()});
                    slot.offer.withdraw(io, dir);
                    slot.* = .{};
                    snapshot_dirty = true;
                }
            }

            if (chats.len > 0) {
                const slots = ensureSlots(app.alloc, state, awake_now) orelse {
                    if (snapshot_dirty) _ = publishCloseSnapshot(dir, state.slots);
                    return;
                };
                for (chats) |chat| {
                    if (isCloseLatched()) break;
                    var created = false;
                    const slot = slotFor(slots, io, dir, chat.id, awake_now, &created) orelse continue;
                    if (created) {
                        // Publish immediately so a signal arriving mid-loop unlinks the new stem.
                        // If `removeFilesForClose` already latched closed, withdraw immediately.
                        if (!publishCloseSnapshot(dir, state.slots)) {
                            slot.offer.withdraw(io, dir);
                            slot.* = .{};
                            snapshot_dirty = false;
                            break;
                        }
                        snapshot_dirty = false;
                    }

                    var title_buf: [intercom.max_title_bytes]u8 = undefined;
                    const clean_title = intercom.recordTitle(chat.title, &title_buf);
                    slot.record.update(clean_title, chat.mode, chat.state, null, now);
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
                        }) catch |err| {
                            debug_trace.logf("intercom", "event=offer_failed session={s} err={s}", .{ chat.id, @errorName(err) });
                            if (isCloseLatched()) {
                                slot.offer.withdraw(io, dir);
                                slot.* = .{};
                                break;
                            }
                            switch (err) {
                                error.Invalid, error.IdMismatch, error.RecordTooLarge => {
                                    slot.offer.withdraw(io, dir);
                                    slot.setRetry(chat.id, std.math.maxInt(i64));
                                    snapshot_dirty = true;
                                },
                                error.FileNotFound => {
                                    const wait = slot.backoff_ms;
                                    slot.offer.withdraw(io, dir);
                                    slot.setRetry(chat.id, awake_now +| wait);
                                    slot.backoff_ms = @min(wait *| 2, max_write_backoff_ms);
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
                            slot.* = .{};
                            break;
                        }
                        slot.record.dirty = false;
                        slot.backoff_ms = retry_after_ms;
                    }

                    if (slot.active and !isCloseLatched() and awake_now >= slot.inbox_next_poll_ms) {
                        slot.inbox_next_poll_ms = awake_now +| inbox_poll_interval_ms;
                        const stamp = intercom.pollInboxStamp(io, dir, chat.id);
                        const changed = if (stamp) |cur| (if (slot.inbox_stamp) |prev| !prev.eql(cur) else true) else slot.inbox_stamp != null;
                        if (changed) {
                            slot.inbox_stamp = stamp;
                            debug_trace.logf("intercom", "event=inbox_changed session={s}", .{chat.id});
                        }
                    }
                }
            }

            if (snapshot_dirty) _ = publishCloseSnapshot(dir, state.slots);
        }

        /// Withdraws a single offered session synchronously before a session
        /// switch or instance tree close (`RULES.md` R3.9).
        pub fn withdrawSession(app: *App, session_id: []const u8) void {
            const state = &app.intercom;
            const dirs = state.dirs orelse return;
            const slots = state.slots orelse return;
            const io = io_mod.getIo();
            for (slots) |*slot| {
                if (!slot.active) {
                    if (slot.matchesRetryId(session_id)) slot.* = .{};
                    continue;
                }
                if (!std.mem.eql(u8, slot.offer.chatId(), session_id)) continue;
                debug_trace.logf("intercom", "event=withdrawn session={s} by=switch", .{slot.offer.chatId()});
                slot.offer.withdraw(io, dirs.scope);
                slot.* = .{};
                _ = publishCloseSnapshot(dirs.scope, slots);
                return;
            }
        }

        /// Removes every record this process wrote and releases the slab and
        /// directory descriptors. Called before sessions close on exit.
        pub fn withdrawAll(app: *App) void {
            const state = &app.intercom;
            const io = io_mod.getIo();
            const dirs_opt = state.dirs;
            // Unlink active offers while `close_snapshot` still points at the
            // open `dir` (so `removeFilesForClose` can still clean up if a close
            // signal wins a race), then clear the snapshot before closing `dir`.
            if (state.slots) |slots| {
                if (dirs_opt) |dirs| {
                    for (slots) |*slot| {
                        if (!slot.active) continue;
                        debug_trace.logf("intercom", "event=withdrawn session={s} by=exit", .{slot.offer.chatId()});
                        slot.offer.withdraw(io, dirs.scope);
                        slot.* = .{};
                    }
                }
                app.alloc.destroy(slots);
                state.slots = null;
            }
            _ = publishCloseSnapshot(null, null);
            if (dirs_opt) |dirs| {
                dirs.close(io);
                state.dirs = null;
            }
            state.enabled = false;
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

        fn addChat(app: *App, buf: *[max_chats]Chat, count: *usize, agent: anytype, child: anytype) void {
            if (count.* == buf.len) return;
            const id = SessionRuntime.activeSessionId(agent) orelse return;
            if (!intercom.validId(id)) return;
            const mode: types.PermissionMode = agent.permission_mode orelse .ask;
            buf[count.*] = .{
                .id = id,
                .title = SessionRuntime.cachedSessionTitle(agent) orelse "",
                .mode = mode.label(),
                .state = if (AgentsRuntime.instanceBusy(app, child)) .working else .idle,
            };
            count.* += 1;
        }

        fn openFolderIfReady(app: *App, awake_now: i64) ?intercom.ScopeDirs {
            const state = &app.intercom;
            if (state.dirs) |dirs| return dirs;
            if (awake_now < state.folder_retry_at_ms) return null;
            if (state.scope_len == 0) {
                const scope = intercom.scopeId(&state.scope_buf) orelse {
                    scheduleFolderRetry(state, awake_now, "NoScope");
                    return null;
                };
                state.scope_len = scope.len;
            }
            const dirs = openScopeFolder(state.scope_buf[0..state.scope_len]) catch |err| {
                scheduleFolderRetry(state, awake_now, @errorName(err));
                return null;
            };
            const host_slice = intercom.hostName(&state.host_buf);
            std.debug.assert(host_slice.ptr == &state.host_buf);
            state.host_len = host_slice.len;
            state.started_ms = io_mod.milliTimestamp();
            state.dirs = dirs;
            state.folder_backoff_ms = retry_after_ms;
            return dirs;
        }
    };
}

fn withdrawInvalidFolder(state: *State, io: std.Io, folder: []const u8) void {
    var snapshot_dirty = false;
    if (state.slots) |slots| {
        for (slots) |*slot| {
            if (slot.active) {
                if (state.dirs) |dirs| {
                    debug_trace.logf("intercom", "event=withdrawn session={s} by=invalid_folder", .{slot.offer.chatId()});
                    slot.offer.withdraw(io, dirs.scope);
                }
                slot.* = .{};
                snapshot_dirty = true;
            } else if (slot.retry_id_len > 0) {
                slot.* = .{};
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
    state.slots = slots;
    return slots;
}

fn slotFor(slots: *[max_chats]OfferSlot, io: std.Io, dir: std.Io.Dir, id: []const u8, awake_now: i64, created: *bool) ?*OfferSlot {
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
        slot.setRetry(id, awake_now +| retry_after_ms);
        slot.backoff_ms = prev_backoff;
        debug_trace.logf("intercom", "event=offer_failed session={s} err={s}", .{ id, @errorName(err) });
        return null;
    };
    slot.* = .{ .active = true, .offer = offer, .record = .{}, .retry_at_ms = 0, .backoff_ms = prev_backoff };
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

fn findChat(chats: []const Chat, id: []const u8) ?Chat {
    for (chats) |chat| if (std.mem.eql(u8, chat.id, id)) return chat;
    return null;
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
    try std.testing.expect(slotFor(&slots, io, tmp.dir, "busy-chat", 1000, &created) == null);
    try std.testing.expect(slotFor(&slots, io, tmp.dir, "free-chat", 1000, &created) != null);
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
