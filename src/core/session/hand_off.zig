//! The header that a session task embeds when its owner can end while it
//! still runs, and the count of such tasks that ended. The list that owns
//! the handed-off tasks is in `session_persistence.zig` (`HandedOffTasks`).
//! These two live apart so that the title request, which that file imports,
//! can embed the header and raise the count.

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const session_adapter = @import("session_adapter.zig");

/// A task whose owner ended while it still ran: the Ctrl+O archive read,
/// the picker's listing or open, or the pending-input restore of an agent
/// that closed, or a title request whose answer no one takes any more.
pub const HandOff = struct {
    next: ?*HandOff = null,
    /// The store the task reads through, if any.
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
        /// Whether the task reads the theme now, so a theme change waits
        /// (`tests/tla/session_picker/SessionOpen.tla` ThemeHeld). Null for
        /// a task that never reads it.
        holds_theme: ?*const fn (*HandOff) bool = null,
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

/// Raised each time a task that can be handed off ends, as its last step.
var tasks_ended: std.atomic.Value(u32) = .init(0);

pub fn noteTaskEnded() void {
    _ = tasks_ended.fetchAdd(1, .seq_cst);
    io_mod.getIo().futexWake(u32, &tasks_ended.raw, std.math.maxInt(u32));
}

pub fn tasksEnded() u32 {
    return tasks_ended.load(.seq_cst);
}

/// Returns once a task ended after `seen` was read, or after `timeout`.
pub fn waitForTaskEnd(seen: u32, timeout: std.Io.Timeout) void {
    io_mod.getIo().futexWaitTimeout(u32, &tasks_ended.raw, seen, timeout) catch |err| switch (err) {
        // The caller looks at its list again either way.
        error.Canceled => {},
    };
}
