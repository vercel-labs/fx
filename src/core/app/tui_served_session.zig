//! The TUI session that its leader socket serves to a joiner: the session handle, its id and
//! folder, the answer's settings, the audience lock, the joiners, and the running copy.
//!
//! One owner: the leader runtime (`app_session_leader_runtime.zig`) creates it once on the heap
//! when the socket starts and frees it when the socket stops. The UI thread publishes into it
//! through its functions, and the socket threads read only it. The app keeps only a pointer to
//! it, so the app's move by value after bootstrap cannot make it dangle.
//!
//! Lock order, for every path: the `ServedSession` lock (`mutex`), then the audience lock
//! (`Entry.audience`), then the session's log lock (`Session.mutex`). The join and the TUI's
//! commit (which frees the copy in the same audience hold) both keep it.
//!
//! A session swap (`/new`, a switch, a resume, a close) retires the served session: it is marked
//! closing under the lock, so a join that starts later is refused with the join's own closing
//! answer, while a join in progress finishes on the handle it pinned. The retire never closes a
//! pinned handle: the last join to unpin closes it.
const std = @import("std");
const libfx = @import("../../libfx/lib.zig");
const session_join = @import("../../acp/session_join.zig");
const sh_fx = @import("../../protocol/fx/sh_fx.zig");
const session_adapter = libfx.session_adapter;
const model_provider = libfx.model_provider;
const types = libfx.types;
const io_mod = libfx.io_mod;
const debug_trace = libfx.debug_trace;

const Allocator = std.mem.Allocator;

pub const ServedSession = ServedSessionOf(session_adapter.Session);

/// The settings a joiner's `session/load` answer shows, as the TUI has them now. The catalog is
/// not copied here: the answer reads it through the catalog's own lock. `effort`, `fast` and
/// `ultrafast` are null where the model offers no such option, as in fx acp's answer.
pub const Settings = struct {
    provider: model_provider.ProviderId = .gateway,
    model: []const u8 = "",
    mode_id: []const u8 = "",
    effort: ?session_join.EffortConfigState = null,
    fast: ?bool = null,
    ultrafast: ?bool = null,
    /// What a joiner that lists `sh.fx/sessionState` is told the session is doing.
    state: sh_fx.SessionState = .idle,

    pub fn eql(a: Settings, b: Settings) bool {
        if (!a.provider.eql(b.provider) or a.fast != b.fast or a.ultrafast != b.ultrafast or a.state != b.state) return false;
        if (!std.mem.eql(u8, a.model, b.model) or !std.mem.eql(u8, a.mode_id, b.mode_id)) return false;
        const a_effort = a.effort orelse return b.effort == null;
        const b_effort = b.effort orelse return false;
        if (!a_effort.current.eql(b_effort.current)) return false;
        const a_options = a_effort.efforts.slice();
        const b_options = b_effort.efforts.slice();
        if (a_options.len != b_options.len) return false;
        for (a_options, b_options) |left, right| if (!left.eql(right)) return false;
        return true;
    }
};

/// `Handle` is the session handle type: it has `close()`. Tests give a fake one.
pub fn ServedSessionOf(comptime Handle: type) type {
    return struct {
        const Self = @This();

        /// One published session. Pinned entries outlive their retire; see `unpin`.
        pub const Entry = struct {
            id: []u8,
            folder: []u8,
            handle: *Handle,
            /// Set under `ServedSession.mutex` when the session is retired. A join reads it under
            /// the audience lock, so it is atomic.
            closing: std.atomic.Value(bool) = .init(false),
            /// Joins that hold this entry. Guarded by `ServedSession.mutex`.
            pins: usize = 0,
            /// Set when a retire left the handle to this entry: its last join closes it.
            owns_handle: bool = false,
            /// The next retired entry, while this one is in `ServedSession.retired`.
            next_retired: ?*Entry = null,
            /// The audience lock: the joiners and the running copy change only under it.
            audience: std.Io.Mutex = .init,
            running_copy: session_join.RunningCopy = .{},
        };

        alloc: Allocator,
        /// The `ServedSession` lock: guards `current`, `settings`, and each entry's `pins`.
        mutex: std.Io.Mutex = .init,
        current: ?*Entry = null,
        /// Retired entries that a join still holds, so a later join for the same id gets the
        /// closing answer. Each leaves the list when its last join unpins it.
        retired: ?*Entry = null,
        settings: Settings = .{},

        /// Caller frees it with `destroy`.
        pub fn create(alloc: Allocator) Allocator.Error!*Self {
            const self = try alloc.create(Self);
            self.* = .{ .alloc = alloc };
            return self;
        }

        /// Frees the served state. The socket is stopped first, so no join holds an entry. A
        /// session still published here is the TUI's to close, so its handle is left open.
        pub fn destroy(self: *Self) void {
            if (self.current) |entry| self.freeEntry(entry);
            while (self.retired) |entry| {
                self.retired = entry.next_retired;
                if (entry.owns_handle) entry.handle.close();
                self.freeEntry(entry);
            }
            self.freeSettings();
            self.alloc.destroy(self);
        }

        /// Publishes `handle` as the served session. The UI thread calls it when it opens a
        /// session, after it retired the one before. The handle stays the caller's.
        pub fn publishSession(self: *Self, handle: *Handle, id: []const u8, folder: []const u8) Allocator.Error!void {
            const entry = try self.alloc.create(Entry);
            errdefer self.alloc.destroy(entry);
            const owned_id = try self.alloc.dupe(u8, id);
            errdefer self.alloc.free(owned_id);
            const owned_folder = try self.alloc.dupe(u8, folder);
            entry.* = .{ .id = owned_id, .folder = owned_folder, .handle = handle };
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            // Every swap retires first (`retireSession`). One that did not keeps its handle: the
            // entry is still marked closing and freed, but nothing here closes the handle.
            if (self.current) |old| {
                debug_trace.logf("acp", "event=served_session_not_retired session={s}", .{old.id});
                if (self.retireLocked(old) == .kept) old.owns_handle = false;
            }
            self.current = entry;
        }

        /// What the caller of `retireSession` does with its handle.
        pub const Retire = enum {
            /// No join holds it: the caller closes it now.
            close_now,
            /// A join holds it: the served session closes it when the last join ends.
            kept,
        };

        /// Retires the served session before the UI thread closes `handle`, at `/new`, a switch,
        /// a resume, or a close. Returns `.kept` when a join holds the handle: the caller must not
        /// close it then, since the last join does.
        pub fn retireSession(self: *Self, handle: *Handle) Retire {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            const entry = self.current orelse return .close_now;
            if (entry.handle != handle) return .close_now;
            return self.retireLocked(entry);
        }

        fn retireLocked(self: *Self, entry: *Entry) Retire {
            self.current = null;
            entry.closing.store(true, .release);
            if (entry.pins > 0) {
                debug_trace.logf("acp", "event=served_session_retired_pinned session={s} pins={d}", .{ entry.id, entry.pins });
                entry.owns_handle = true;
                entry.next_retired = self.retired;
                self.retired = entry;
                return .kept;
            }
            self.freeEntry(entry);
            return .close_now;
        }

        /// Replaces the settings an answer shows when they differ, and says whether they did. The UI
        /// thread calls it on each tick of its loop, so every settings change is seen in one place.
        pub fn publishSettings(self: *Self, settings: Settings) Allocator.Error!bool {
            if (self.settingsEql(settings)) return false;
            const model = try self.alloc.dupe(u8, settings.model);
            errdefer self.alloc.free(model);
            const mode_id = try self.alloc.dupe(u8, settings.mode_id);
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            self.freeSettings();
            self.settings = settings;
            self.settings.model = model;
            self.settings.mode_id = mode_id;
            return true;
        }

        fn settingsEql(self: *Self, settings: Settings) bool {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            return self.settings.eql(settings);
        }

        /// Copies the current settings into `arena`, for one answer.
        pub fn copySettings(self: *Self, arena: Allocator) Allocator.Error!Settings {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            var copy = self.settings;
            copy.model = try arena.dupe(u8, self.settings.model);
            copy.mode_id = try arena.dupe(u8, self.settings.mode_id);
            return copy;
        }

        /// The session's state as the UI thread last published it.
        pub fn copyState(self: *Self) sh_fx.SessionState {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            return self.settings.state;
        }

        /// What a join asks for by session id.
        pub const Pin = union(enum) {
            /// The served session, held until `unpin`.
            pinned: *Entry,
            /// The id names the session that is being retired.
            closing,
            /// The TUI serves no session with that id.
            not_served,
        };

        /// Holds the served session `id` for one join. A pinned entry keeps its handle open until
        /// `unpin`, even when the TUI retires the session meanwhile.
        pub fn pin(self: *Self, id: []const u8) Pin {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            var retired = self.retired;
            while (retired) |entry| : (retired = entry.next_retired) {
                if (std.mem.eql(u8, entry.id, id)) return .closing;
            }
            const entry = self.current orelse return .not_served;
            if (!std.mem.eql(u8, entry.id, id)) return .not_served;
            if (entry.closing.load(.acquire)) return .closing;
            entry.pins += 1;
            return .{ .pinned = entry };
        }

        /// Ends one join's hold. The last hold of a retired entry closes its handle and frees it.
        pub fn unpin(self: *Self, entry: *Entry) void {
            const close = close: {
                self.mutex.lockUncancelable(io_mod.getIo());
                defer self.mutex.unlock(io_mod.getIo());
                entry.pins -= 1;
                if (entry.pins > 0 or self.current == entry) break :close false;
                var link = &self.retired;
                while (link.*) |retired| : (link = &retired.next_retired) {
                    if (retired != entry) continue;
                    link.* = retired.next_retired;
                    break :close true;
                }
                break :close false;
            };
            if (!close) return;
            // No lock is held: the close releases the session's lock file.
            if (entry.owns_handle) entry.handle.close();
            self.freeEntry(entry);
        }

        fn freeEntry(self: *Self, entry: *Entry) void {
            entry.running_copy.release(self.alloc, .session_released);
            self.alloc.free(entry.id);
            self.alloc.free(entry.folder);
            self.alloc.destroy(entry);
        }

        fn freeSettings(self: *Self) void {
            if (self.settings.model.len > 0) self.alloc.free(self.settings.model);
            if (self.settings.mode_id.len > 0) self.alloc.free(self.settings.mode_id);
            self.settings = .{};
        }
    };
}

const FakeHandle = struct {
    closed: usize = 0,

    pub fn close(self: *FakeHandle) void {
        self.closed += 1;
    }
};

const TestServed = ServedSessionOf(FakeHandle);

test "served session: a join pins it by id, and an id that is not served is not pinned" {
    const served = try TestServed.create(std.testing.allocator);
    defer served.destroy();
    var handle: FakeHandle = .{};
    try std.testing.expect(served.pin("s1") == .not_served);
    try served.publishSession(&handle, "s1", "/w");
    try std.testing.expect(served.pin("other") == .not_served);
    const entry = served.pin("s1").pinned;
    try std.testing.expectEqualStrings("/w", entry.folder);
    served.unpin(entry);
    try std.testing.expectEqual(TestServed.Retire.close_now, served.retireSession(&handle));
    try std.testing.expectEqual(@as(usize, 0), handle.closed);
}

test "served session: a swap during a join refuses later joins, and the last join closes the handle it pinned" {
    const served = try TestServed.create(std.testing.allocator);
    defer served.destroy();
    var old: FakeHandle = .{};
    var new: FakeHandle = .{};
    try served.publishSession(&old, "s1", "/w");
    // The join is in the middle of its replay.
    const entry = served.pin("s1").pinned;
    // The UI thread swaps to a new session: the old one is retired and kept for the join.
    try std.testing.expectEqual(TestServed.Retire.kept, served.retireSession(&old));
    try std.testing.expect(entry.closing.load(.acquire));
    try std.testing.expect(served.pin("s1") == .closing);
    try served.publishSession(&new, "s2", "/w");
    try std.testing.expect(served.pin("s1") == .closing);
    // The join still reads the handle it took; nothing closed it.
    try std.testing.expectEqual(@as(usize, 0), old.closed);
    try std.testing.expectEqualStrings("s1", entry.id);
    served.unpin(entry);
    try std.testing.expectEqual(@as(usize, 1), old.closed);
    try std.testing.expectEqual(@as(usize, 0), new.closed);
    // The old session is gone, so its id is no longer served.
    try std.testing.expect(served.pin("s1") == .not_served);
    try std.testing.expectEqual(TestServed.Retire.close_now, served.retireSession(&new));
}

test "served session: a join that asks for a session being retired gets the closing answer" {
    const served = try TestServed.create(std.testing.allocator);
    defer served.destroy();
    var handle: FakeHandle = .{};
    try served.publishSession(&handle, "s1", "/w");
    const first = served.pin("s1").pinned;
    // Marked closing while the entry is still current, as a retire in progress leaves it.
    first.closing.store(true, .release);
    try std.testing.expect(served.pin("s1") == .closing);
    first.closing.store(false, .release);
    served.unpin(first);
}

test "served session: settings are copied whole for each answer and replaced whole at each change" {
    const served = try TestServed.create(std.testing.allocator);
    defer served.destroy();
    try std.testing.expect(try served.publishSettings(.{ .provider = .gateway, .model = "m1", .mode_id = "ask", .fast = true }));
    try std.testing.expect(!try served.publishSettings(.{ .provider = .gateway, .model = "m1", .mode_id = "ask", .fast = true }));
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const first = try served.copySettings(arena_state.allocator());
    try std.testing.expect(try served.publishSettings(.{ .provider = .gateway, .model = "m2", .mode_id = "auto" }));
    const second = try served.copySettings(arena_state.allocator());
    try std.testing.expectEqualStrings("m1", first.model);
    try std.testing.expectEqual(@as(?bool, true), first.fast);
    try std.testing.expectEqualStrings("m2", second.model);
    try std.testing.expectEqualStrings("auto", second.mode_id);
    try std.testing.expectEqual(@as(?bool, null), second.fast);
}
