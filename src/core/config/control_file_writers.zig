//! The owners' writers the control-file guard uses to put a file back: the trust file's writer lock
//! (`hooks_host/trust.zig` `lockWriters`) and the settings store's put-back. Each surface that runs agents passes
//! them to `control_files.start`, so the guard itself imports neither (`RULES.md` R1.7, R1.8).

const std = @import("std");
const control_files = @import("../control_files/control_files.zig");
const hooks_host = @import("../hooks_host/hooks_host.zig");
const io_mod = @import("../shared/io.zig");
const settings_store = @import("settings_store.zig");

pub fn writers() control_files.Writers {
    return .{ .lock_fn = lockWriter, .put_back_settings_fn = putBackSettings };
}

/// The lock lives past this call until the guard releases it, so it is kept on the page allocator, not the caller's.
const lock_allocator = std.heap.page_allocator;

fn lockWriter(_: ?*anyopaque, alloc: std.mem.Allocator, item: control_files.Item, path: []const u8) anyerror!?control_files.Lock {
    if (item != .hooks_trust) return null;
    const held = try lock_allocator.create(hooks_host.trust.WriteLock);
    errdefer lock_allocator.destroy(held);
    held.* = try hooks_host.trust.lockWriters(alloc, path, hooks_host.folder_trust.trust_lock_wait_ms);
    return .{ .context = held, .release_fn = releaseWriter };
}

fn releaseWriter(context: ?*anyopaque) void {
    const held: *hooks_host.trust.WriteLock = @ptrCast(@alignCast(context.?));
    held.release();
    lock_allocator.destroy(held);
}

fn putBackSettings(_: ?*anyopaque, alloc: std.mem.Allocator, values: []const control_files.KeyValue) anyerror!void {
    const home = io_mod.homeDir() orelse return error.HomeNotSet;
    var store = try settings_store.Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    try store.putBackGuardedKeys(alloc, values);
}
