//! Intercom discovery in the terminal app: while `experimental.walkie_talkie` is
//! on, each chat this process has open, the first instance and every other
//! one, is offered in the profile's contacts folder, so another fx of the
//! same profile on this computer finds it before it holds a turn
//! (`src/core/intercom/intercom.zig`).
//!
//! `sync` runs on the main loop after the first frame, never before it
//! (`tests/tla/intercom/IntercomDiscovery.tla` PaintFirst). It brings the
//! records in line with what is open: a chat that closed, as `/new` or
//! `/resume` leave one, has its record withdrawn; a chat that opened has one
//! written; a rename, a mode change, or a turn's start or end rewrites it.
//! It touches the disk only when one of those changed. A chat another
//! process still offers, as right after it let the chat go, is tried again
//! once a second. `withdrawAll` removes every record at exit, before the
//! sessions close.
//!
//! Nothing here saves a chat, starts a turn, or reads another process's
//! record; with Intercom off, nothing here runs at all.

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

/// How long a chat waits before it tries again to take a record that
/// another process holds, or after a write failed.
const retry_after_ms = 1000;

/// Owned by this runtime; `App.intercom` holds it.
pub const State = struct {
    /// `experimental.walkie_talkie`, read once at startup.
    enabled: bool = false,
    folder: Folder = .unopened,
    host_buf: [intercom.max_host_bytes]u8 = undefined,
    host_len: usize = 0,
    started_ms: i64 = 0,
    offers: std.ArrayList(Offered) = .empty,
    /// No record is taken or written again before this time, after one was
    /// busy or failed.
    retry_at_ms: i64 = 0,

    fn host(self: *const State) []const u8 {
        return self.host_buf[0..self.host_len];
    }
};

const Folder = union(enum) {
    unopened,
    open: std.Io.Dir,
    /// The folder could not be made or opened; nothing is offered this run.
    failed,
};

/// One chat this process offers, and what its record last said.
const Offered = struct {
    offer: intercom.Offer,
    title: std.ArrayList(u8) = .empty,
    mode: []const u8,
    state: intercom.State,
    activity_ms: i64,

    fn deinit(self: *Offered, alloc: Allocator, dir: std.Io.Dir) void {
        self.offer.withdraw(alloc, io_mod.getIo(), dir);
        self.title.deinit(alloc);
    }
};

/// A chat as it is now on this process's screen.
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

        /// One main loop pass. See the file comment.
        pub fn sync(app: *App) void {
            const state = &app.intercom;
            if (!state.enabled) return;
            if (app.shell.render_requests.hasReason(.first_frame)) return;
            const dir = folder(app) orelse return;
            const now = io_mod.milliTimestamp();
            const awake_now = io_mod.awakeMilliTimestamp();

            var chats_buf: [max_chats]Chat = undefined;
            const chats = openChats(app, &chats_buf);
            var index: usize = 0;
            var snapshot_dirty = false;
            while (index < state.offers.items.len) {
                if (findChat(chats, state.offers.items[index].offer.chatId()) != null) {
                    index += 1;
                    continue;
                }
                var gone = state.offers.orderedRemove(index);
                debug_trace.logf("intercom", "event=withdrawn session={s}", .{gone.offer.chatId()});
                gone.deinit(app.alloc, dir);
                snapshot_dirty = true;
            }
            for (chats) |chat| {
                const before_len = state.offers.items.len;
                const offered = offeredFor(app, dir, chat, now, awake_now) orelse continue;
                if (state.offers.items.len != before_len) snapshot_dirty = true;
                if (changed(offered, chat)) {
                    offered.title.clearRetainingCapacity();
                    offered.title.appendSlice(app.alloc, chat.title) catch |err| {
                        fail(state, awake_now, chat.id, err);
                        continue;
                    };
                    offered.mode = chat.mode;
                    offered.state = chat.state;
                    offered.activity_ms = now;
                }
                if (awake_now < state.retry_at_ms) continue;
                var title_buf: [intercom.max_title_bytes]u8 = undefined;
                offered.offer.write(app.alloc, io_mod.getIo(), dir, .{
                    .id = chat.id,
                    .title = intercom.recordTitle(offered.title.items, &title_buf),
                    .folder = app.workspace_root,
                    .mode = offered.mode,
                    .state = offered.state,
                    .activity_ms = offered.activity_ms,
                    .pid = processId(),
                    .started_ms = state.started_ms,
                    .host = state.host(),
                }) catch |err| fail(state, awake_now, chat.id, err);
            }
            if (snapshot_dirty) publishCloseSnapshot(dir, state.offers.items);
        }

        /// Withdraws a single offered session synchronously before a session
        /// switch or instance tree close (`RULES.md` R3.9).
        pub fn withdrawSession(app: *App, session_id: []const u8) void {
            const state = &app.intercom;
            const dir = switch (state.folder) {
                .open => |dir| dir,
                .unopened, .failed => return,
            };
            for (state.offers.items, 0..) |offered, index| {
                if (!std.mem.eql(u8, offered.offer.chatId(), session_id)) continue;
                var gone = state.offers.orderedRemove(index);
                debug_trace.logf("intercom", "event=withdrawn session={s} by=switch", .{gone.offer.chatId()});
                gone.deinit(app.alloc, dir);
                publishCloseSnapshot(dir, state.offers.items);
                return;
            }
        }

        /// Removes every record this process wrote. At exit, before the
        /// sessions close, so no record outlives its chat's writer lock.
        pub fn withdrawAll(app: *App) void {
            const state = &app.intercom;
            const dir = switch (state.folder) {
                .open => |dir| dir,
                .unopened, .failed => return,
            };
            // Clear the close snapshot before closing `dir` so `removeFilesForClose`
            // on another thread never accesses a closed directory descriptor.
            publishCloseSnapshot(null, &.{});
            for (state.offers.items) |*offered| {
                debug_trace.logf("intercom", "event=withdrawn session={s} by=exit", .{offered.offer.chatId()});
                offered.deinit(app.alloc, dir);
            }
            state.offers.clearAndFree(app.alloc);
            dir.close(io_mod.getIo());
            state.folder = .failed;
        }

        /// The open chats: the first instance while it is open, and every
        /// other instance, never a subagent. A chat whose id no record can
        /// name is left out.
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

        /// The record of `chat`, taken now if it is new; null while another
        /// process holds it, or when it could not be taken.
        fn offeredFor(app: *App, dir: std.Io.Dir, chat: Chat, now: i64, awake_now: i64) ?*Offered {
            const state = &app.intercom;
            if (findOffered(state.offers.items, chat.id)) |found| return found;
            if (awake_now < state.retry_at_ms) return null;
            const offer = intercom.Offer.take(io_mod.getIo(), dir, chat.id) catch |err| {
                fail(state, awake_now, chat.id, err);
                return null;
            };
            // Its fields differ from the chat's, so the pass fills them in.
            state.offers.append(app.alloc, .{ .offer = offer, .mode = "", .state = chat.state, .activity_ms = now }) catch |err| {
                var dropped = offer;
                dropped.withdraw(app.alloc, io_mod.getIo(), dir);
                fail(state, awake_now, chat.id, err);
                return null;
            };
            const offered = &state.offers.items[state.offers.items.len - 1];
            debug_trace.logf("intercom", "event=offered session={s}", .{chat.id});
            return offered;
        }

        fn folder(app: *App) ?std.Io.Dir {
            const state = &app.intercom;
            switch (state.folder) {
                .open => |dir| return dir,
                .failed => return null,
                .unopened => {},
            }
            state.folder = .failed;
            const dir = openFolder(app.alloc) catch |err| {
                debug_trace.logf("intercom", "event=folder_failed err={s}", .{@errorName(err)});
                return null;
            };
            state.host_len = intercom.hostName(&state.host_buf).len;
            state.started_ms = io_mod.milliTimestamp();
            state.folder = .{ .open = dir };
            return dir;
        }
    };
}

/// The most chats one process offers. A host runs a handful of instances;
/// past this, the rest are not offered.
const max_chats = cli_surface.max_instances;

/// Leaf-locked snapshot of the currently offered session IDs so the close-hook
/// path (`closer.setRemoveFiles`) can unlink `<id>.json` and `<id>.lock`
/// without allocating or touching `App` state (`RULES.md` R2.5, R3.9).
const CloseSnapshot = struct {
    dir: ?std.Io.Dir = null,
    count: usize = 0,
    ids: [max_chats][intercom.max_id_bytes]u8 = undefined,
    id_lens: [max_chats]u8 = @splat(0),
};

var close_mutex: std.Io.Mutex = .init;
var close_snapshot: CloseSnapshot = .{};

fn publishCloseSnapshot(dir: ?std.Io.Dir, offers: []const Offered) void {
    const io = io_mod.getIo();
    close_mutex.lockUncancelable(io);
    defer close_mutex.unlock(io);
    close_snapshot.dir = dir;
    var count: usize = 0;
    if (dir != null) {
        for (offers) |offered| {
            if (count == max_chats) break;
            const id = offered.offer.chatId();
            if (id.len == 0 or id.len > intercom.max_id_bytes) continue;
            @memcpy(close_snapshot.ids[count][0..id.len], id);
            close_snapshot.id_lens[count] = @intCast(id.len);
            count += 1;
        }
    }
    close_snapshot.count = count;
}

/// Removes every offered `<id>.json` and `<id>.lock` snapshot on exit, close
/// signal, or hang-up (`closer.setRemoveFiles`). Allocation-free and safe from
/// any thread.
pub fn removeFilesForClose() void {
    const io = io_mod.getIo();
    close_mutex.lockUncancelable(io);
    defer close_mutex.unlock(io);
    const dir = close_snapshot.dir orelse return;
    var name_buf: [intercom.max_id_bytes + 5]u8 = undefined;
    for (0..close_snapshot.count) |i| {
        const id = close_snapshot.ids[i][0..close_snapshot.id_lens[i]];
        for ([_][]const u8{ ".json", ".lock" }) |ext| {
            const name = std.mem.print(&name_buf, "{s}{s}", .{ id, ext }) catch continue;
            // Best-effort exit cleanup; the OS releases flock on process exit.
            dir.deleteFile(io, name) catch {};
        }
    }
    close_snapshot.count = 0;
}

fn openFolder(alloc: Allocator) !std.Io.Dir {
    const home = io_mod.homeDir() orelse return error.NoHome;
    const root_path = try profile_paths.rootDir(alloc, home);
    defer alloc.free(root_path);
    const io = io_mod.getIo();
    var root = try std.Io.Dir.cwd().createDirPathOpen(io, root_path, .{ .permissions = .fromMode(0o700) });
    defer root.close(io);
    return intercom.openFolder(io, root);
}

fn fail(state: *State, now: i64, id: []const u8, err: anyerror) void {
    state.retry_at_ms = now + retry_after_ms;
    debug_trace.logf("intercom", "event=offer_failed session={s} err={s}", .{ id, @errorName(err) });
}

fn changed(offered: *const Offered, chat: Chat) bool {
    return offered.state != chat.state or
        !std.mem.eql(u8, offered.mode, chat.mode) or
        !std.mem.eql(u8, offered.title.items, chat.title);
}

fn processId() i32 {
    return @intCast(std.c.getpid());
}

fn findOffered(items: []Offered, id: []const u8) ?*Offered {
    for (items) |*item| if (std.mem.eql(u8, item.offer.chatId(), id)) return item;
    return null;
}

fn findChat(chats: []const Chat, id: []const u8) ?Chat {
    for (chats) |chat| if (std.mem.eql(u8, chat.id, id)) return chat;
    return null;
}

test "removeFilesForClose unlinks snapshotted offers without allocating" {
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "sess-a.json", .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sess-a.lock", .data = "" });
    defer publishCloseSnapshot(null, &.{});
    {
        close_mutex.lockUncancelable(io);
        defer close_mutex.unlock(io);
        close_snapshot.dir = tmp.dir;
        close_snapshot.count = 1;
        @memcpy(close_snapshot.ids[0][0.."sess-a".len], "sess-a");
        close_snapshot.id_lens[0] = "sess-a".len;
    }
    removeFilesForClose();
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "sess-a.json", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "sess-a.lock", .{}));
}
