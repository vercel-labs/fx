const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const prompt_history_provider = @import("../session/prompt_history_provider.zig");
const prompt_history_store = @import("../session/prompt_history_store.zig");

const Allocator = std.mem.Allocator;

const InitializeOutcome = enum {
    available,
    unavailable,
};

pub const PromptHistoryRuntime = struct {
    enabled: bool = true,
    store: ?prompt_history_store.Store = null,
    provider: ?prompt_history_provider.Provider = null,
    append_warning_active: bool = false,
    writes_available: bool = false,
    last_append_error: ?anyerror = null,

    pub fn initialize(
        self: *PromptHistoryRuntime,
        alloc: Allocator,
        home_path: ?[]const u8,
        enabled: bool,
        store_allowed: bool,
    ) !InitializeOutcome {
        self.enabled = enabled;
        self.append_warning_active = false;
        self.last_append_error = null;
        self.writes_available = false;
        if (self.provider != null) {
            self.writes_available = true;
            return .available;
        }
        if (!store_allowed or home_path == null) return .unavailable;

        self.store = prompt_history_store.Store.initFromHome(
            alloc,
            home_path.?,
        ) catch |err| {
            if (err == error.OutOfMemory) return err;
            debug_trace.logf(
                "prompt_history",
                "store initialization unavailable err={t}",
                .{err},
            );
            return .unavailable;
        };
        self.writes_available = true;
        return .available;
    }

    pub fn initializeWithProvider(
        self: *PromptHistoryRuntime,
        enabled: bool,
        provider: prompt_history_provider.Provider,
    ) InitializeOutcome {
        self.enabled = enabled;
        self.append_warning_active = false;
        self.last_append_error = null;
        self.provider = provider;
        self.writes_available = true;
        return .available;
    }

    pub fn deinit(self: *PromptHistoryRuntime, alloc: Allocator) void {
        if (self.store) |*store| store.deinit(alloc);
        self.* = .{};
    }

    pub fn loadRecent(
        self: *PromptHistoryRuntime,
        alloc: Allocator,
        workspace_root: []const u8,
        limit: usize,
    ) ![]prompt_history_store.LoadedPromptHistoryEntry {
        if (!self.enabled) {
            return alloc.alloc(prompt_history_store.LoadedPromptHistoryEntry, 0);
        }
        return if (self.provider) |provider|
            try provider.loadRecent(alloc, workspace_root, limit)
        else if (self.store) |*store|
            try store.loadRecentForWorkspace(alloc, workspace_root, limit)
        else
            try alloc.alloc(prompt_history_store.LoadedPromptHistoryEntry, 0);
    }

    pub fn loadRecentForSession(
        self: *PromptHistoryRuntime,
        alloc: Allocator,
        session_id: []const u8,
        limit: usize,
    ) ![]prompt_history_store.LoadedPromptHistoryEntry {
        if (!self.enabled) {
            return alloc.alloc(prompt_history_store.LoadedPromptHistoryEntry, 0);
        }
        return if (self.store) |*store|
            try store.loadRecentForSession(alloc, session_id, limit)
        else
            try alloc.alloc(prompt_history_store.LoadedPromptHistoryEntry, 0);
    }

    /// Records an accepted prompt. Returns `true` when an append warning
    /// should be shown to the user.
    pub fn recordAccepted(
        self: *PromptHistoryRuntime,
        alloc: Allocator,
        timestamp_ms: i64,
        workspace_root: []const u8,
        session_id: ?[]const u8,
        text: []const u8,
    ) bool {
        if (!self.enabled) return false;
        if ((self.provider == null and self.store == null) or !self.writes_available) {
            // A failure that stopped writes still owes its warning until it
            // is shown.
            return self.last_append_error != null and !self.append_warning_active;
        }

        const outcome = (if (self.provider) |provider|
            provider.append(alloc, timestamp_ms, workspace_root, text)
        else
            self.store.?.append(alloc, timestamp_ms, workspace_root, session_id, text)) catch |err| {
            self.last_append_error = err;
            debug_trace.logf(
                "prompt_history",
                "append failed bytes={d} err={t}",
                .{ text.len, err },
            );
            if (err == error.PromptHistoryLockUnsupported) {
                self.writes_available = false;
            }
            return !self.append_warning_active;
        };

        self.append_warning_active = false;
        self.last_append_error = null;
        switch (outcome) {
            .appended, .duplicate, .record_too_large => {},
            .compaction_stale => debug_trace.logf(
                "prompt_history",
                "compaction stale after append",
                .{},
            ),
            .compaction_indeterminate => debug_trace.logf(
                "prompt_history",
                "compaction indeterminate after append",
                .{},
            ),
        }
        return false;
    }

    /// Call after the append warning notice is shown, so later failures in the
    /// same interval stay quiet. A notice that was not shown keeps the next
    /// failure returning `true`.
    pub fn noteAppendWarningShown(self: *PromptHistoryRuntime) void {
        self.append_warning_active = true;
    }

    pub fn clearWorkspace(
        self: *PromptHistoryRuntime,
        alloc: Allocator,
        workspace_root: []const u8,
    ) !void {
        if (self.provider == null and self.store == null) return error.PromptHistoryUnavailable;
        if (!self.writes_available) return error.PromptHistoryLockUnsupported;
        if (self.provider) |provider| {
            try provider.clearWorkspace(alloc, workspace_root);
        } else {
            try self.store.?.clearWorkspace(alloc, workspace_root);
        }
    }

    pub fn disable(self: *PromptHistoryRuntime) void {
        self.enabled = false;
    }

    pub fn enable(self: *PromptHistoryRuntime) void {
        self.enabled = true;
    }

    pub fn displayPath(self: *const PromptHistoryRuntime) ?[]const u8 {
        if (self.provider) |provider| return provider.display_name;
        return if (self.store) |*store| store.displayPath() else null;
    }

    pub fn lastAppendError(self: *const PromptHistoryRuntime) ?anyerror {
        return self.last_append_error;
    }

    pub fn setStoreLockOpsForTest(
        self: *PromptHistoryRuntime,
        ops: io_mod.LockOps,
    ) void {
        if (self.store) |*store| store.setLockOpsForTest(ops);
    }

    pub fn clearStoreTestControls(self: *PromptHistoryRuntime) void {
        if (self.store) |*store| store.clearTestControls();
        self.writes_available = self.store != null;
    }

    pub fn loadRecentIncludingDisabledForTest(
        self: *PromptHistoryRuntime,
        alloc: Allocator,
        workspace_root: []const u8,
        limit: usize,
    ) ![]prompt_history_store.LoadedPromptHistoryEntry {
        if (self.provider) |provider| {
            return provider.loadRecent(alloc, workspace_root, limit);
        }
        if (self.store) |*store| {
            return store.loadRecentForWorkspace(alloc, workspace_root, limit);
        }
        return alloc.alloc(prompt_history_store.LoadedPromptHistoryEntry, 0);
    }
};

test "runtime loads enabled history and tracks loaded count" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var seed = try prompt_history_store.Store.initFromHome(alloc, home);
    defer seed.deinit(alloc);
    _ = try seed.append(alloc, 1, "/tmp/workspace", "sess-1", "one");
    _ = try seed.append(alloc, 2, "/tmp/workspace", "sess-2", "two");

    var runtime = PromptHistoryRuntime{};
    defer runtime.deinit(alloc);
    try std.testing.expectEqual(
        InitializeOutcome.available,
        try runtime.initialize(alloc, home, true, true),
    );
    const entries = try runtime.loadRecent(alloc, "/tmp/workspace", 100);
    defer prompt_history_store.freeLoadedEntries(alloc, entries);
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("one", entries[0].text);
    try std.testing.expectEqualStrings("two", entries[1].text);

    const session_entries = try runtime.loadRecentForSession(alloc, "sess-1", 100);
    defer prompt_history_store.freeLoadedEntries(alloc, session_entries);
    try std.testing.expectEqual(@as(usize, 1), session_entries.len);
    try std.testing.expectEqualStrings("one", session_entries[0].text);
}

test "runtime disabled or unavailable history performs no disk load or append" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var runtime = PromptHistoryRuntime{};
    defer runtime.deinit(alloc);
    try std.testing.expectEqual(
        InitializeOutcome.unavailable,
        try runtime.initialize(alloc, home, true, false),
    );
    try std.testing.expect(!runtime.recordAccepted(alloc, 1, "/tmp/workspace", null, "prompt"));
    try std.testing.expectEqual(@as(?anyerror, null), runtime.lastAppendError());

    runtime.enabled = false;
    try std.testing.expect(!runtime.recordAccepted(alloc, 2, "/tmp/workspace", null, "prompt"));
    try std.testing.expectEqual(@as(?anyerror, null), runtime.lastAppendError());
}

const BusyLockState = struct {
    now_ms: i64 = 0,

    fn busy(_: ?*anyopaque, _: std.Io.File) anyerror!bool {
        return false;
    }

    fn now(ctx: ?*anyopaque) i64 {
        const self: *BusyLockState = @ptrCast(@alignCast(ctx.?));
        return self.now_ms;
    }

    fn sleep(ctx: ?*anyopaque, millis: u64) void {
        const self: *BusyLockState = @ptrCast(@alignCast(ctx.?));
        self.now_ms += @intCast(millis);
    }
};

test "runtime emits one append warning per failure interval and resets after success" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var runtime = PromptHistoryRuntime{};
    defer runtime.deinit(alloc);
    _ = try runtime.initialize(alloc, home, true, true);
    var state = BusyLockState{};
    runtime.setStoreLockOpsForTest(.{
        .ctx = &state,
        .try_lock = BusyLockState.busy,
        .now_ms = BusyLockState.now,
        .sleep_ms = BusyLockState.sleep,
    });

    try std.testing.expect(runtime.recordAccepted(alloc, 1, "/tmp/workspace", null, "one"));
    try std.testing.expect(runtime.recordAccepted(alloc, 2, "/tmp/workspace", null, "one again"));
    runtime.noteAppendWarningShown();
    try std.testing.expect(!runtime.recordAccepted(alloc, 2, "/tmp/workspace", null, "two"));
    try std.testing.expect(runtime.lastAppendError() != null);

    runtime.clearStoreTestControls();
    try std.testing.expect(!runtime.recordAccepted(alloc, 3, "/tmp/workspace", null, "three"));
    try std.testing.expectEqual(@as(?anyerror, null), runtime.lastAppendError());
    runtime.setStoreLockOpsForTest(.{
        .ctx = &state,
        .try_lock = BusyLockState.busy,
        .now_ms = BusyLockState.now,
        .sleep_ms = BusyLockState.sleep,
    });
    try std.testing.expect(runtime.recordAccepted(alloc, 4, "/tmp/workspace", null, "four"));
}

fn lockUnsupported(_: ?*anyopaque, _: std.Io.File) anyerror!bool {
    return error.LockUnsupported;
}

test "runtime keeps the unsupported-lock warning until it is shown, then stops writing" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var runtime = PromptHistoryRuntime{};
    defer runtime.deinit(alloc);
    _ = try runtime.initialize(alloc, home, true, true);
    runtime.setStoreLockOpsForTest(.{ .try_lock = lockUnsupported });

    try std.testing.expect(runtime.recordAccepted(alloc, 1, "/tmp/workspace", null, "one"));
    try std.testing.expect(runtime.recordAccepted(alloc, 2, "/tmp/workspace", null, "two"));
    try std.testing.expectEqual(
        @as(?anyerror, error.PromptHistoryLockUnsupported),
        runtime.lastAppendError(),
    );
    try std.testing.expect(!runtime.writes_available);
    runtime.noteAppendWarningShown();
    try std.testing.expect(!runtime.recordAccepted(alloc, 3, "/tmp/workspace", null, "three"));
}

test "runtime clear remains available while recording is disabled" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    var runtime = PromptHistoryRuntime{};
    defer runtime.deinit(alloc);
    _ = try runtime.initialize(alloc, home, true, true);
    try std.testing.expect(!runtime.recordAccepted(alloc, 1, "/tmp/workspace", null, "saved"));
    runtime.enabled = false;
    try runtime.clearWorkspace(alloc, "/tmp/workspace");
    const entries = try runtime.loadRecentIncludingDisabledForTest(
        alloc,
        "/tmp/workspace",
        100,
    );
    defer prompt_history_store.freeLoadedEntries(alloc, entries);
    try std.testing.expectEqual(@as(usize, 0), entries.len);
}
