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
const cli_surface = @import("../cli/cli_surface.zig");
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
const max_chats = cli_surface.max_instances;

/// Owned by this runtime; `App.intercom` holds it (compiled to `void` when
/// `!experiment_build.native or !supported`).
pub const State = struct {
    /// `experimental.walkie_talkie`, read once at startup.
    enabled: bool = false,
    folder: ?std.Io.Dir = null,
    /// Parent `<fx_home>/intercom/v2` directory used for zero-alloc inbox polling.
    v2_dir: ?std.Io.Dir = null,
    folder_retry_at_ms: i64 = 0,
    folder_backoff_ms: i64 = retry_after_ms,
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
            if (app.shell.render_requests.hasReason(.first_frame)) return;
            const awake_now = io_mod.awakeMilliTimestamp();
            const dir = openFolderIfReady(app, awake_now) orelse return;
            const now = io_mod.milliTimestamp();
            const io = io_mod.getIo();

            var chats_buf: [max_chats]Chat = undefined;
            const chats = openChats(app, &chats_buf);
            var snapshot_dirty = false;

            if (state.slots) |slots| {
                for (slots) |*slot| {
                    if (!slot.active) continue;
                    if (findChat(chats, slot.offer.chatId()) != null) continue;
                    debug_trace.logf("intercom", "event=withdrawn session={s}", .{slot.offer.chatId()});
                    slot.offer.withdraw(io, dir);
                    slot.active = false;
                    snapshot_dirty = true;
                }
            }

            if (chats.len > 0) {
                const slots = ensureSlots(app.alloc, state, awake_now) orelse {
                    if (snapshot_dirty) publishCloseSnapshot(dir, state.slots);
                    return;
                };
                for (chats) |chat| {
                    var created = false;
                    const slot = slotFor(slots, io, dir, chat.id, awake_now, &created) orelse continue;
                    if (created) snapshot_dirty = true;

                    var title_buf: [intercom.max_title_bytes]u8 = undefined;
                    const clean_title = intercom.recordTitle(chat.title, &title_buf);
                    slot.record.update(clean_title, chat.mode, chat.state, null, now);
                    if (slot.record.dirty and awake_now >= slot.retry_at_ms) {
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
                            slot.retry_at_ms = awake_now + retry_after_ms;
                            debug_trace.logf("intercom", "event=offer_failed session={s} err={s}", .{ chat.id, @errorName(err) });
                            continue;
                        };
                        slot.record.dirty = false;
                    }

                    if (state.v2_dir) |v2_dir| {
                        if (awake_now >= slot.inbox_next_poll_ms) {
                            slot.inbox_next_poll_ms = awake_now + inbox_poll_interval_ms;
                            const stamp = intercom.pollInboxStamp(io, v2_dir, chat.id);
                            const stamp_changed = if (stamp) |cur|
                                if (slot.inbox_stamp) |prev| !cur.eql(prev) else true
                            else
                                slot.inbox_stamp != null;
                            if (stamp_changed) {
                                slot.inbox_stamp = stamp;
                                if (stamp != null) {
                                    debug_trace.logf("intercom", "event=inbox_changed session={s}", .{chat.id});
                                }
                            }
                        }
                    }
                }
            }

            if (snapshot_dirty) publishCloseSnapshot(dir, state.slots);
        }

        /// Withdraws a single offered session synchronously before a session
        /// switch or instance tree close (`RULES.md` R3.9).
        pub fn withdrawSession(app: *App, session_id: []const u8) void {
            const state = &app.intercom;
            const dir = state.folder orelse return;
            const slots = state.slots orelse return;
            const io = io_mod.getIo();
            for (slots) |*slot| {
                if (!slot.active) continue;
                if (!std.mem.eql(u8, slot.offer.chatId(), session_id)) continue;
                debug_trace.logf("intercom", "event=withdrawn session={s} by=switch", .{slot.offer.chatId()});
                slot.offer.withdraw(io, dir);
                slot.active = false;
                publishCloseSnapshot(dir, slots);
                return;
            }
        }

        /// Removes every record this process wrote and releases the slab and
        /// directory descriptor. Called before sessions close on exit.
        pub fn withdrawAll(app: *App) void {
            const state = &app.intercom;
            const io = io_mod.getIo();
            const dir_opt = state.folder;
            // Clear the close snapshot before closing `dir` so `removeFilesForClose`
            // on another thread never accesses a closed directory descriptor.
            publishCloseSnapshot(null, null);
            if (state.slots) |slots| {
                if (dir_opt) |dir| {
                    for (slots) |*slot| {
                        if (!slot.active) continue;
                        debug_trace.logf("intercom", "event=withdrawn session={s} by=exit", .{slot.offer.chatId()});
                        slot.offer.withdraw(io, dir);
                        slot.active = false;
                    }
                }
                app.alloc.destroy(slots);
                state.slots = null;
            }
            if (state.v2_dir) |v2_dir| {
                v2_dir.close(io);
                state.v2_dir = null;
            }
            if (dir_opt) |dir| {
                dir.close(io);
                state.folder = null;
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

        fn openFolderIfReady(app: *App, awake_now: i64) ?std.Io.Dir {
            const state = &app.intercom;
            if (state.folder) |dir| return dir;
            if (awake_now < state.folder_retry_at_ms) return null;
            if (state.scope_len == 0) {
                const scope = intercom.scopeId(&state.scope_buf) orelse {
                    scheduleFolderRetry(state, awake_now, "NoScope");
                    return null;
                };
                state.scope_len = scope.len;
            }
            const opened = openScopeFolder(app.alloc, state.scope_buf[0..state.scope_len]) catch |err| {
                scheduleFolderRetry(state, awake_now, @errorName(err));
                return null;
            };
            state.host_len = intercom.hostName(&state.host_buf).len;
            state.started_ms = io_mod.milliTimestamp();
            state.folder = opened.scope_dir;
            state.v2_dir = opened.v2_dir;
            state.folder_backoff_ms = retry_after_ms;
            return opened.scope_dir;
        }
    };
}

fn scheduleFolderRetry(state: *State, awake_now: i64, err_name: []const u8) void {
    state.folder_retry_at_ms = awake_now + state.folder_backoff_ms;
    state.folder_backoff_ms = @min(state.folder_backoff_ms * 2, max_folder_backoff_ms);
    debug_trace.logf("intercom", "event=folder_failed err={s}", .{err_name});
}

fn ensureSlots(alloc: Allocator, state: *State, awake_now: i64) ?*[max_chats]OfferSlot {
    if (state.slots) |slots| return slots;
    if (awake_now < state.folder_retry_at_ms) return null;
    const slots = alloc.create([max_chats]OfferSlot) catch |err| {
        scheduleFolderRetry(state, awake_now, @errorName(err));
        return null;
    };
    slots.* = @splat(.{});
    state.slots = slots;
    return slots;
}

fn slotFor(slots: *[max_chats]OfferSlot, io: std.Io, dir: std.Io.Dir, id: []const u8, awake_now: i64, created: *bool) ?*OfferSlot {
    var free_slot: ?*OfferSlot = null;
    for (slots) |*slot| {
        if (slot.active) {
            if (std.mem.eql(u8, slot.offer.chatId(), id)) return slot;
        } else if (free_slot == null) {
            free_slot = slot;
        }
    }
    const slot = free_slot orelse return null;
    if (awake_now < slot.retry_at_ms) return null;
    const offer = intercom.Offer.take(io, dir, id) catch |err| {
        slot.retry_at_ms = awake_now + retry_after_ms;
        debug_trace.logf("intercom", "event=offer_failed session={s} err={s}", .{ id, @errorName(err) });
        return null;
    };
    slot.* = .{ .active = true, .offer = offer, .record = .{}, .retry_at_ms = 0 };
    created.* = true;
    debug_trace.logf("intercom", "event=offered session={s}", .{id});
    return slot;
}

/// Leaf-locked snapshot of the currently offered `<id>.<nonce16>` stems so
/// `closer.setRemoveFiles` can unlink only this launch's files without
/// allocating or touching `App` state (`RULES.md` R2.5, R3.9).
const CloseSnapshot = struct {
    dir: ?std.Io.Dir = null,
    count: usize = 0,
    stems: [max_chats][intercom.stem_buffer_bytes]u8 = undefined,
    stem_lens: [max_chats]u8 = @splat(0),
};

var close_mutex: std.Io.Mutex = .init;
var close_snapshot: CloseSnapshot = .{};

fn publishCloseSnapshot(dir: ?std.Io.Dir, slots_opt: ?*const [max_chats]OfferSlot) void {
    const io = io_mod.getIo();
    close_mutex.lockUncancelable(io);
    defer close_mutex.unlock(io);
    close_snapshot.dir = dir;
    var count: usize = 0;
    if (dir != null) {
        if (slots_opt) |slots| {
            for (slots) |*slot| {
                if (!slot.active or count == max_chats) continue;
                const stem = slot.offer.stem(&close_snapshot.stems[count]);
                close_snapshot.stem_lens[count] = @intCast(stem.len);
                count += 1;
            }
        }
    }
    close_snapshot.count = count;
}

/// Removes every snapshotted `<id>.<nonce16>.{json,lock}` pair on exit, close
/// signal, or hang-up (`closer.setRemoveFiles`). Allocation-free and safe from
/// any thread.
pub fn removeFilesForClose() void {
    const io = io_mod.getIo();
    close_mutex.lockUncancelable(io);
    defer close_mutex.unlock(io);
    const dir = close_snapshot.dir orelse return;
    var name_buf: [intercom.stem_buffer_bytes + 5]u8 = undefined;
    for (0..close_snapshot.count) |i| {
        const stem = close_snapshot.stems[i][0..close_snapshot.stem_lens[i]];
        for ([_][]const u8{ ".json", ".lock" }) |ext| {
            const name = std.mem.print(&name_buf, "{s}{s}", .{ stem, ext }) catch continue;
            // Best-effort exit cleanup; the OS releases flock on process exit.
            dir.deleteFile(io, name) catch {};
        }
    }
    close_snapshot.count = 0;
}

const OpenedFolders = struct {
    scope_dir: std.Io.Dir,
    v2_dir: std.Io.Dir,
};

fn openScopeFolder(alloc: Allocator, scope: []const u8) !OpenedFolders {
    // Prefer `fxHomeParent()` so `$FX_HOME` works even when `HOME` is unset.
    const parent = profile_paths.fxHomeParent() orelse io_mod.homeDir() orelse return error.NoHome;
    const root_path = try profile_paths.rootDir(alloc, parent);
    defer alloc.free(root_path);
    const io = io_mod.getIo();
    var root = try std.Io.Dir.cwd().createDirPathOpen(io, root_path, .{ .permissions = .fromMode(0o700) });
    defer root.close(io);
    const scope_dir = try intercom.openScopeFolder(io, root, scope);
    errdefer scope_dir.close(io);
    const v2_dir = try root.openDir(io, "intercom/v2", .{ .iterate = true });
    return .{ .scope_dir = scope_dir, .v2_dir = v2_dir };
}

fn findChat(chats: []const Chat, id: []const u8) ?Chat {
    for (chats) |chat| if (std.mem.eql(u8, chat.id, id)) return chat;
    return null;
}

test "removeFilesForClose unlinks snapshotted nonced offers without allocating" {
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const stem = "sess-a.0123456789abcdef";
    try tmp.dir.writeFile(io, .{ .sub_path = stem ++ ".json", .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = stem ++ ".lock", .data = "" });
    defer publishCloseSnapshot(null, null);
    {
        close_mutex.lockUncancelable(io);
        defer close_mutex.unlock(io);
        close_snapshot.dir = tmp.dir;
        close_snapshot.count = 1;
        @memcpy(close_snapshot.stems[0][0..stem.len], stem);
        close_snapshot.stem_lens[0] = stem.len;
    }
    removeFilesForClose();
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, stem ++ ".json", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, stem ++ ".lock", .{}));
}
