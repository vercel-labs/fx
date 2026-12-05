//! The start of a process's leader socket for its session store: the takeover
//! hook, the socket, and the record in each session lock the store's manager
//! holds. fx acp starts it today, and any other process that opens sessions in
//! the store can start it the same way.
const std = @import("std");
const debug_trace = @import("../core/shared/debug_trace.zig");
const session_adapter = @import("../core/session/session_adapter.zig");
const acp_types = @import("../protocol/acp/types.zig");
const leader_mod = @import("leader.zig");
const takeover_mod = @import("takeover.zig");

const Allocator = std.mem.Allocator;

/// What a socket connection answers `initialize` with beyond the stdio answer:
/// this process's pid and the sessions it leads.
pub const LeaderInfo = struct {
    pid: i64,
    sessions: leader_mod.SessionList,
};

/// The `sh.fx/leader` entry of a socket's `initialize` answer: this process's pid and
/// the sessions it leads, with the ids allocated in `arena`. Null when the sessions
/// cannot be listed, so the caller answers with an error.
pub fn leaderMeta(arena: Allocator, leader_info: LeaderInfo) error{OutOfMemory}!?acp_types.LeaderMeta {
    const ids = leader_info.sessions.copy_ids(leader_info.sessions.context, arena) catch return null;
    const view = try arena.alloc([]const u8, ids.len);
    for (ids, view) |listed, *slot| slot.* = listed;
    return .{ .pid = leader_info.pid, .sessions = view };
}

/// This process's leader info for `store`. The caller makes it readable before
/// `start`, since a client may connect as soon as the socket listens.
pub fn info(store: *session_adapter.Store) LeaderInfo {
    return .{
        .pid = @intCast(std.c.getpid()),
        .sessions = .{ .context = store, .copy_ids = copyLeadingIds },
    };
}

/// Starts the leader socket for `store`, with `runner` serving each connection,
/// and records it in every session lock the store's manager holds. Null, with
/// the reason traced, when the leader cannot start or cannot record itself; the
/// process then runs without one. The caller ends the leader with `stop`.
pub fn start(
    alloc: Allocator,
    io: std.Io,
    tmpdir: ?[]const u8,
    store: *session_adapter.Store,
    runner: leader_mod.ConnectionRunner,
) ?*leader_mod.Leader {
    // Set before the leader accepts, so a session that a client opens at once
    // has its takeover hook. The manager reads the hook without a lock.
    store.manager.setLockWon(takeover_mod.takeOverDeadLeader, takeover_mod.max_record_bytes);
    const leader = leader_mod.Leader.start(alloc, io, tmpdir, runner) catch |err| {
        debug_trace.logf("acp", "event=leader_not_started err={s}", .{@errorName(err)});
        return null;
    };
    store.manager.setLeaderRecord(leader.record) catch |err| {
        debug_trace.logf("acp", "event=leader_not_started err={s}", .{@errorName(err)});
        leader.stop(io);
        return null;
    };
    return leader;
}

/// The leader's session list: the ids the store's manager leads, copied under
/// the manager's own short lock. The caller frees each id and the slice.
fn copyLeadingIds(context: ?*anyopaque, alloc: Allocator) error{OutOfMemory}![][]u8 {
    const store: *session_adapter.Store = @ptrCast(@alignCast(context.?));
    return store.manager.leadingIds(alloc);
}
