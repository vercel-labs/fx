//! The header a task embeds once its owner ended while it still ran, and
//! the store such a task can read through. `session_persistence.zig` keeps
//! the process's one list of these tasks (`handed_off`); this file holds
//! only the types, so a task's own file can embed the header without
//! importing the list's owner.

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const session_adapter = @import("session_adapter.zig");

/// A task whose owner ended while it still ran: the Ctrl+O archive read,
/// the picker's open, the pending-input restore, or the draft's write of an
/// agent that closed. Each such task embeds one.
pub const HandOff = struct {
    next: ?*HandOff = null,
    /// The store the task reads through, or null for a task that reads
    /// through none, such as the draft's write.
    store: ?*session_adapter.Store,
    /// That store, once its owner ended too: it goes with the last listed
    /// task that reads through it.
    store_to_free: ?OwnedStore = null,
    ops: *const Ops,

    pub const Ops = struct {
        /// Whether the task ended: its `done`, with acquire.
        ended: *const fn (*HandOff) bool,
        /// Awaits the ended task, a finished wait, and frees it.
        free: *const fn (*HandOff) void,
    };
};

/// A session store and the allocator that frees it.
pub const OwnedStore = struct {
    store: *session_adapter.Store,
    alloc: std.mem.Allocator,

    pub fn free(owned: OwnedStore) void {
        owned.store.deinit(owned.alloc);
        owned.alloc.destroy(owned.store);
    }
};

/// Raised each time a task that can be handed off ends, after its `done`.
/// A wait for such tasks, such as the exit's (`awaitHandedOffTasks`),
/// sleeps on it.
pub var tasks_ended: std.atomic.Value(u32) = .init(0);

pub fn noteTaskEnded() void {
    _ = tasks_ended.fetchAdd(1, .seq_cst);
    io_mod.getIo().futexWake(u32, &tasks_ended.raw, std.math.maxInt(u32));
}
