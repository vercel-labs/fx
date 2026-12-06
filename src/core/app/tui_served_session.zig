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
//! commit (which frees the copy in the same audience hold) both keep it. No code takes the
//! `ServedSession` lock while it holds an audience lock: a join copies what it needs from here
//! before its audience hold, and `leave` releases this lock before it takes an audience lock
//! (test "TUI leader: a connection that ends while another joins does not deadlock with the join").
//!
//! A session swap (`/new`, a switch, a resume, a close) retires the served session: it is marked
//! closing under the lock, so a join that starts later is refused with the join's own closing
//! answer, while a join in progress finishes on the handle it pinned. The retire never closes a
//! pinned handle: the last join to unpin closes it.
const std = @import("std");
const libfx = @import("../../libfx/lib.zig");
const session_join = @import("../../acp/session_join.zig");
const sh_fx = @import("../../protocol/fx/sh_fx.zig");
const connection = @import("../../protocol/libfx/connection.zig");
const frame_writer = @import("../../protocol/libfx/writer.zig");
const turn_sink = @import("../../protocol/libfx/sink.zig");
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

/// A joiner listed in a served session's audience. The audience owns it, as fx acp's audience owns
/// its members (`src/acp/server.zig` Audience): made by the join, freed when its connection leaves
/// (`ServedSession.leave`), when a write to it fails, or when the session's entry is freed, each
/// under the audience lock.
pub const Member = struct {
    connection_id: connection.ConnectionId,
    /// The connection's writer. It lives as long as the connection, which leaves every audience
    /// before its writer goes.
    writer: *frame_writer.Writer,
    extensions: sh_fx.Set,
    client_notices: bool,
    client_compaction: bool,
    /// Set while its join replays: live frames wait here until its answer is written.
    pending: ?session_join.PendingFrames = null,

    pub fn joiner(self: *Member) session_join.Joiner {
        return .{
            .connection_id = self.connection_id,
            .writer = self.writer,
            .extensions = self.extensions,
            .client_notices = self.client_notices,
            .client_compaction = self.client_compaction,
            .handle = self,
        };
    }

    /// Frees the record and the frames still pending for it.
    pub fn destroy(self: *Member, alloc: Allocator) void {
        if (self.pending) |*frames| frames.deinit();
        alloc.destroy(self);
    }
};

/// The joiners of one served session. Every function here needs the entry's audience lock held.
pub const Audience = struct {
    members: std.ArrayList(*Member) = .empty,

    pub fn findLocked(self: *const Audience, connection_id: connection.ConnectionId) ?*Member {
        for (self.members.items) |member| if (connection.sameConnection(member.connection_id, connection_id)) return member;
        return null;
    }

    /// Lists `member`, whose memory the audience then owns. False, and nothing listed, when its
    /// connection is listed already. The join reserved the room first.
    pub fn listLocked(self: *Audience, member: *Member) bool {
        if (self.findLocked(member.connection_id) != null) return false;
        self.members.appendAssumeCapacity(member);
        return true;
    }

    /// Takes the record of `connection_id` out and frees it. A connection that ends calls it, so no
    /// write uses its writer after that.
    pub fn removeLocked(self: *Audience, alloc: Allocator, connection_id: connection.ConnectionId) bool {
        for (self.members.items, 0..) |member, index| {
            if (!connection.sameConnection(member.connection_id, connection_id)) continue;
            _ = self.members.orderedRemove(index);
            member.destroy(alloc);
            return true;
        }
        return false;
    }

    /// Sends one notification to each member, `with` to those that `need` covers and `without` to
    /// the others (none when it is null). Nothing here waits on a client: a pending member's frame
    /// waits in its pending frames, and a live member's is offered to its connection's queue
    /// (`session_join.offerNotificationToMember`). A member past its limit, whose write fails, or
    /// whose writer has stopped because its client closed, is dropped: it loses this update and
    /// the rest go on, as in fx acp.
    pub fn writeEachLocked(self: *Audience, alloc: Allocator, session_id: []const u8, method: []const u8, need: turn_sink.Need, with: []const u8, without: ?[]const u8) void {
        var index: usize = 0;
        while (index < self.members.items.len) {
            const member = self.members.items[index];
            const params = if (session_join.memberTakes(member.joiner(), need)) with else without orelse {
                index += 1;
                continue;
            };
            const failed: ?anyerror = if (session_join.offerNotificationToMember(&member.pending, member.writer, alloc, method, params)) |_| null else |err| err;
            if (failed == null and !writerStopped(member.writer)) {
                index += 1;
                continue;
            }
            if (failed) |err| {
                if (err == error.OutboxFull) {
                    session_join.traceOutboxFull(session_id, member.connection_id, member.pending, member.writer);
                } else {
                    debug_trace.logf("acp", "event=follower_dropped session={s} method={s} reason=write_failed err={s}", .{ session_id, method, @errorName(err) });
                }
            } else {
                debug_trace.logf("acp", "event=follower_dropped session={s} method={s} reason=client_gone", .{ session_id, method });
            }
            _ = self.members.orderedRemove(index);
            member.destroy(alloc);
        }
    }

    /// Whether some member lists `extension`.
    pub fn anyListsLocked(self: *const Audience, extension: sh_fx.Extension) bool {
        for (self.members.items) |member| if (member.extensions.contains(extension)) return true;
        return false;
    }

    /// Whether some member does not take `need`'s `with` version.
    pub fn someLacksLocked(self: *const Audience, need: turn_sink.Need) bool {
        for (self.members.items) |member| if (!session_join.memberTakes(member.joiner(), need)) return true;
        return false;
    }

    /// Whether some member takes `chunk` in the version for its listing of `sh.fx/sessionClients`
    /// (`listed`) and, for a steer, its `sh.fx/steerInput` (`steer_input`), as fx acp's
    /// `hasUserChunkReceiver` asks.
    fn hasUserChunkReceiverLocked(self: *const Audience, chunk: turn_sink.UserChunk, listed: bool, steer_input: bool) bool {
        for (self.members.items) |member| {
            const joiner = member.joiner();
            if (joiner.extensions.contains(.session_clients) != listed) continue;
            if (std.meta.activeTag(chunk.content) == .steer and joiner.sendsSteerInput() != steer_input) continue;
            if (session_join.takesUserChunk(joiner, chunk)) return true;
        }
        return false;
    }

    /// Drops every member before the session's memory goes, as fx acp's `closeMembers` does.
    pub fn closeLocked(self: *Audience, alloc: Allocator, session_id: []const u8) void {
        for (self.members.items) |member| {
            debug_trace.logf("acp", "event=follower_dropped session={s} reason=session_closed", .{session_id});
            member.destroy(alloc);
        }
        self.members.deinit(alloc);
        self.members = .empty;
    }

    /// Makes a pending member live, after its answer: its pending frames move into its connection's
    /// queue. False, and the member dropped, when the queue refuses one or the client is gone.
    pub fn goLiveLocked(self: *Audience, alloc: Allocator, session_id: []const u8, connection_id: connection.ConnectionId) bool {
        const member = self.findLocked(connection_id) orelse return false;
        session_join.movePendingToQueue(&member.pending, member.writer) catch |err| {
            if (err == error.OutboxFull) {
                session_join.traceOutboxFull(session_id, connection_id, null, member.writer);
            } else {
                debug_trace.logf("acp", "event=follower_dropped session={s} reason=write_failed err={s}", .{ session_id, @errorName(err) });
            }
            _ = self.removeLocked(alloc, connection_id);
            return false;
        };
        return true;
    }

    /// A writer that stopped after a broken pipe returns no error for a notification, so this is
    /// asked after each write.
    fn writerStopped(writer: *frame_writer.Writer) bool {
        return writer.stopped();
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
            joiners: Audience = .{},
            running_copy: session_join.RunningCopy = .{},
        };

        alloc: Allocator,
        /// The `ServedSession` lock: guards `current`, `settings`, and each entry's `pins`.
        mutex: std.Io.Mutex = .init,
        current: ?*Entry = null,
        /// Retired entries that a join still holds, so a later join for the same id gets the
        /// closing answer. Each leaves the list when its last join unpins it.
        retired: ?*Entry = null,
        /// Grows at each change of `current` or `retired`, so `leave` sees a list that moved.
        entries_generation: u64 = 0,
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
            self.entries_generation += 1;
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
            self.entries_generation += 1;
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
                    self.entries_generation += 1;
                    break :close true;
                }
                break :close false;
            };
            if (!close) return;
            // No lock is held: the close releases the session's lock file.
            if (entry.owns_handle) entry.handle.close();
            self.freeEntry(entry);
        }

        /// Sends one update of the TUI's turn to `entry`'s joiners and keeps it in the running copy,
        /// in one hold of the audience lock, which a join holds for its whole replay: a joiner sees
        /// each update once, from the copy or live (G5; `tests/tla/acp/AcpTuiLeader.tla` LoadSeesAll,
        /// the planted `copy-outside-lock`).
        pub fn deliver(self: *Self, entry: *Entry, alloc: Allocator, method: []const u8, need: turn_sink.Need, with: []const u8, without: ?[]const u8) void {
            entry.audience.lockUncancelable(io_mod.getIo());
            defer entry.audience.unlock(io_mod.getIo());
            self.deliverLocked(entry, alloc, method, need, with, without);
        }

        /// The audience hold that one message of the TUI's turn is sent under (the turn's sink hold,
        /// G5): the served entry of `id` with its audience lock held, or null when the TUI serves no
        /// session with that id. The entry is found under the `ServedSession` lock, which is held
        /// until the audience lock is taken (the lock order above), so a retire, which takes that
        /// audience lock before it frees the entry, waits for `releaseSession`. The hold touches
        /// only memory (s14a3 part 4), so the UI thread never waits on a client for it.
        pub fn holdSession(self: *Self, id: []const u8) ?*Entry {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            const entry = self.current orelse return null;
            if (!std.mem.eql(u8, entry.id, id)) return null;
            entry.audience.lockUncancelable(io_mod.getIo());
            return entry;
        }

        /// Ends a hold that `holdSession` took.
        pub fn releaseSession(_: *Self, entry: *Entry) void {
            entry.audience.unlock(io_mod.getIo());
        }

        /// `deliver` for a caller that holds `entry`'s audience lock: the joiners get the version
        /// each one takes, and the copy keeps both versions for a later joiner
        /// (`tests/tla/acp/AcpTuiLeader.tla` OwnKind, the planted `copy-one-kind`).
        pub fn deliverLocked(self: *Self, entry: *Entry, alloc: Allocator, method: []const u8, need: turn_sink.Need, with: []const u8, without: ?[]const u8) void {
            entry.joiners.writeEachLocked(alloc, entry.id, method, need, with, without);
            entry.running_copy.add(self.alloc, method, need, with, without);
        }

        /// Sends one user chunk of the TUI's turn, its prompt's text or image, to the joiners that
        /// take it, each in its version, and keeps its inputs in the running copy, so a later joiner's
        /// replay builds its own version (fx acp's `deliverUserChunk`; `tests/tla/acp/AcpTuiLeader.tla`
        /// LoadSeesAll, the planted `prompt-not-in-copy`). A version is built only for each kind of
        /// joiner that is listed. Returns how many versions it built. The caller holds `entry`'s
        /// audience lock.
        pub fn deliverUserChunkLocked(self: *Self, entry: *Entry, alloc: Allocator, chunk: turn_sink.UserChunk) !usize {
            var built: usize = 0;
            for ([_]bool{ true, false }) |listed| {
                for ([_]bool{ true, false }) |steer_input| {
                    if (std.meta.activeTag(chunk.content) != .steer and steer_input) continue;
                    if (!entry.joiners.hasUserChunkReceiverLocked(chunk, listed, steer_input)) continue;
                    const params = try session_join.userChunkParams(alloc, entry.id, chunk, listed, steer_input);
                    defer alloc.free(params);
                    const need: turn_sink.Need = if (std.meta.activeTag(chunk.content) == .steer)
                        .{ .steer_chunk = .{ .listed = listed, .steer_input = steer_input } }
                    else
                        .{ .prompt_chunk = .{ .listed = listed, .sender = chunk.sender } };
                    entry.joiners.writeEachLocked(alloc, entry.id, "session/update", need, params, null);
                    built += 1;
                }
            }
            entry.running_copy.addChunk(self.alloc, chunk);
            return built;
        }

        /// Frees what an earlier turn left in the running copy, at the start of the next turn. The
        /// caller holds `entry`'s audience lock.
        pub fn releaseCopyLocked(self: *Self, entry: *Entry) void {
            entry.running_copy.release(self.alloc, .turn_ended);
        }

        /// Keeps the turn's latest progress for a later joiner. The caller holds `entry`'s audience lock.
        pub fn keepProgressLocked(self: *Self, entry: *Entry, params: []const u8) void {
            entry.running_copy.setProgress(self.alloc, params);
        }

        /// The audience hold around the TUI's save of a finished turn: the save, then the release
        /// of the running copy, in one hold of the lock a join replays under, so a join reads the
        /// turn from the log or from the copy, never both and never neither (G4;
        /// `tests/tla/acp/AcpTuiLeader.tla` CopyHoldsUntilCommit, CommitAndReleaseTogether).
        pub const CommitHold = struct {
            served: *Self,
            entry: ?*Entry,

            /// Frees the copy when the save committed the turn, then ends the hold.
            pub fn finish(self: CommitHold, saved: bool) void {
                const entry = self.entry orelse return;
                if (saved) entry.running_copy.release(self.served.alloc, .turn_saved);
                entry.audience.unlock(io_mod.getIo());
            }
        };

        /// Starts the save's hold for `handle`. The caller holds the session's write lock, under
        /// which a retire runs, so the entry stays until `finish`. A session that is not served
        /// takes no hold.
        pub fn holdForCommit(self: *Self, handle: *Handle) CommitHold {
            const entry = entry: {
                self.mutex.lockUncancelable(io_mod.getIo());
                defer self.mutex.unlock(io_mod.getIo());
                const current = self.current orelse break :entry null;
                break :entry if (current.handle == handle) current else null;
            };
            if (entry) |held| held.audience.lockUncancelable(io_mod.getIo());
            return .{ .served = self, .entry = entry };
        }

        /// A connection's end: its records leave every served entry under the audience lock, so
        /// nothing writes to its writer after this returns. Each entry is pinned under the
        /// `ServedSession` lock, which is released before any audience lock, so the entry stays
        /// alive while it is visited; an entry already freed dropped its members first.
        /// It visits the entries one at a time and starts over when the entry list changed, since a
        /// second visit of an entry takes nothing out; it allocates nothing, so it cannot fail.
        pub fn leave(self: *Self, connection_id: connection.ConnectionId) void {
            var index: usize = 0;
            var seen_generation: ?u64 = null;
            while (true) {
                const entry = entry: {
                    self.mutex.lockUncancelable(io_mod.getIo());
                    defer self.mutex.unlock(io_mod.getIo());
                    if (seen_generation != self.entries_generation) {
                        seen_generation = self.entries_generation;
                        index = 0;
                    }
                    const found = self.entryAtLocked(index) orelse return;
                    found.pins += 1;
                    break :entry found;
                };
                self.leaveEntry(entry, connection_id);
                self.unpin(entry);
                index += 1;
            }
        }

        /// The entry at `index`: the current one first, then the retired ones.
        fn entryAtLocked(self: *Self, index: usize) ?*Entry {
            var position: usize = 0;
            if (self.current) |entry| {
                if (index == 0) return entry;
                position = 1;
            }
            var retired = self.retired;
            while (retired) |entry| : (retired = entry.next_retired) {
                if (position == index) return entry;
                position += 1;
            }
            return null;
        }

        fn leaveEntry(self: *Self, entry: *Entry, connection_id: connection.ConnectionId) void {
            entry.audience.lockUncancelable(io_mod.getIo());
            defer entry.audience.unlock(io_mod.getIo());
            _ = entry.joiners.removeLocked(self.alloc, connection_id);
        }

        fn freeEntry(self: *Self, entry: *Entry) void {
            {
                entry.audience.lockUncancelable(io_mod.getIo());
                defer entry.audience.unlock(io_mod.getIo());
                entry.joiners.closeLocked(self.alloc, entry.id);
            }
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

/// A joiner's writer for the audience tests: counts what reached it, fails when told to, and
/// records a write that comes after its connection left.
const TestJoinerWriter = struct {
    frames: usize = 0,
    fail: bool = false,
    gone: std.atomic.Value(bool) = .init(false),
    written_after_leave: std.atomic.Value(bool) = .init(false),
    writer: frame_writer.Writer = undefined,

    fn init(self: *TestJoinerWriter) void {
        self.writer = frame_writer.Writer.initCallback(self, write);
    }

    fn write(raw: ?*anyopaque, _: []const u8) !void {
        const self: *TestJoinerWriter = @ptrCast(@alignCast(raw.?));
        if (self.gone.load(.acquire)) self.written_after_leave.store(true, .release);
        if (self.fail) return error.BrokenPipe;
        self.frames += 1;
    }
};

fn testMember(alloc: Allocator, target: *TestJoinerWriter) !*Member {
    const member = try alloc.create(Member);
    member.* = .{ .connection_id = connection.newConnectionId(), .writer = &target.writer, .extensions = .empty, .client_notices = false, .client_compaction = false };
    return member;
}

/// Lists `member` in the current entry, as a join does.
fn testList(served: *TestServed, member: *Member) !bool {
    const entry = served.current.?;
    entry.audience.lockUncancelable(io_mod.getIo());
    defer entry.audience.unlock(io_mod.getIo());
    try entry.joiners.members.ensureUnusedCapacity(served.alloc, 1);
    return entry.joiners.listLocked(member);
}

fn testDeliver(served: *TestServed) void {
    const entry = served.current.?;
    entry.audience.lockUncancelable(io_mod.getIo());
    defer entry.audience.unlock(io_mod.getIo());
    entry.joiners.writeEachLocked(served.alloc, entry.id, "session/update", .none, "{}", null);
}

fn testJoinerCount(served: *TestServed) usize {
    const entry = served.current.?;
    entry.audience.lockUncancelable(io_mod.getIo());
    defer entry.audience.unlock(io_mod.getIo());
    return entry.joiners.members.items.len;
}

test "served session: a write that fails drops that joiner, and the other joiner still gets the update" {
    const alloc = std.testing.allocator;
    const served = try TestServed.create(alloc);
    defer served.destroy();
    var handle: FakeHandle = .{};
    try served.publishSession(&handle, "s1", "/w");
    var failing: TestJoinerWriter = .{ .fail = true };
    failing.init();
    var healthy: TestJoinerWriter = .{};
    healthy.init();
    try std.testing.expect(try testList(served, try testMember(alloc, &failing)));
    const kept = try testMember(alloc, &healthy);
    try std.testing.expect(try testList(served, kept));
    testDeliver(served);
    try std.testing.expectEqual(@as(usize, 1), testJoinerCount(served));
    try std.testing.expectEqual(@as(usize, 1), healthy.frames);
    // The same connection is never listed twice.
    var again = kept.*;
    try std.testing.expect(!try testList(served, &again));
    _ = served.retireSession(&handle);
}

test "served session: a retire drops both listed joiners before the session's memory goes" {
    const alloc = std.testing.allocator;
    const served = try TestServed.create(alloc);
    defer served.destroy();
    var handle: FakeHandle = .{};
    var first: TestJoinerWriter = .{};
    first.init();
    var second: TestJoinerWriter = .{};
    second.init();

    // Retired while a join holds it: the joiners stay listed until the last join ends.
    try served.publishSession(&handle, "s1", "/w");
    const one = try testMember(alloc, &first);
    const two = try testMember(alloc, &second);
    try std.testing.expect(try testList(served, one));
    try std.testing.expect(try testList(served, two));
    const ids = [_]connection.ConnectionId{ one.connection_id, two.connection_id };
    const held = served.pin("s1").pinned;
    try std.testing.expectEqual(TestServed.Retire.kept, served.retireSession(&handle));
    served.unpin(held);
    try std.testing.expectEqual(@as(usize, 1), handle.closed);
    // The connections end later: nothing is left to take out, and nothing is freed twice.
    for (ids) |id| served.leave(id);

    // Retired with no join: the joiners go at once.
    try served.publishSession(&handle, "s2", "/w");
    try std.testing.expect(try testList(served, try testMember(alloc, &first)));
    try std.testing.expect(try testList(served, try testMember(alloc, &second)));
    try std.testing.expectEqual(TestServed.Retire.close_now, served.retireSession(&handle));
    // The testing allocator fails the test if a record outlived its entry.
}

test "served session: a connection that ends during a delivery leaves after it, and no write reaches its writer after it left" {
    const alloc = std.testing.allocator;
    const served = try TestServed.create(alloc);
    defer served.destroy();
    var handle: FakeHandle = .{};
    try served.publishSession(&handle, "s1", "/w");
    var staying: TestJoinerWriter = .{};
    staying.init();
    var leaving: TestJoinerWriter = .{};
    leaving.init();
    try std.testing.expect(try testList(served, try testMember(alloc, &staying)));
    const gone = try testMember(alloc, &leaving);
    const gone_id = gone.connection_id;
    try std.testing.expect(try testList(served, gone));

    const Deliverer = struct {
        fn run(target: *TestServed, stop: *std.atomic.Value(bool)) void {
            while (!stop.load(.acquire)) testDeliver(target);
        }
    };
    var stop: std.atomic.Value(bool) = .init(false);
    const thread = try std.Thread.spawn(.{}, Deliverer.run, .{ served, &stop });
    // Let some deliveries reach both joiners before the connection ends.
    while (true) {
        const entry = served.current.?;
        entry.audience.lockUncancelable(io_mod.getIo());
        const reached = leaving.frames;
        entry.audience.unlock(io_mod.getIo());
        if (reached >= 10) break;
        std.Thread.yield() catch {};
    }
    served.leave(gone_id);
    leaving.gone.store(true, .release);
    // Ten more deliveries after the leave: the joiner that stays gets each one.
    const staying_at_leave = staying_at_leave: {
        const entry = served.current.?;
        entry.audience.lockUncancelable(io_mod.getIo());
        defer entry.audience.unlock(io_mod.getIo());
        break :staying_at_leave staying.frames;
    };
    while (true) {
        const entry = served.current.?;
        entry.audience.lockUncancelable(io_mod.getIo());
        const after = staying.frames;
        entry.audience.unlock(io_mod.getIo());
        if (after >= staying_at_leave + 10) break;
        std.Thread.yield() catch {};
    }
    stop.store(true, .release);
    thread.join();
    try std.testing.expect(!leaving.written_after_leave.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), testJoinerCount(served));
    _ = served.retireSession(&handle);
}

test "served session: a delivery reaches the listed joiners and stays in the copy a later join replays" {
    const alloc = std.testing.allocator;
    const served = try TestServed.create(alloc);
    defer served.destroy();
    var handle: FakeHandle = .{};
    try served.publishSession(&handle, "s1", "/w");
    var listed: TestJoinerWriter = .{};
    listed.init();
    try std.testing.expect(try testList(served, try testMember(alloc, &listed)));
    const entry = served.current.?;
    served.deliver(entry, alloc, "session/update", .none, "{\"n\":1}", null);
    try std.testing.expectEqual(@as(usize, 1), listed.frames);
    var late: TestJoinerWriter = .{};
    late.init();
    const joiner: session_join.Joiner = .{ .connection_id = connection.newConnectionId(), .writer = &late.writer, .extensions = .empty, .client_notices = false, .client_compaction = false };
    {
        entry.audience.lockUncancelable(io_mod.getIo());
        defer entry.audience.unlock(io_mod.getIo());
        try session_join.replayRunningCopy(joiner, alloc, entry.id, &entry.running_copy);
    }
    try std.testing.expectEqual(@as(usize, if (connection.follow_supported) 1 else 0), late.frames);
    _ = served.retireSession(&handle);
}

test "served session: a save frees the copy in the hold a join replays under, and only when it committed" {
    const alloc = std.testing.allocator;
    const served = try TestServed.create(alloc);
    defer served.destroy();
    var handle: FakeHandle = .{};
    try served.publishSession(&handle, "s1", "/w");
    const entry = served.current.?;
    const per_update: usize = @intFromBool(connection.follow_supported);
    var kept: usize = 0;
    for ([_]bool{ false, true }) |saved| {
        served.deliver(entry, alloc, "session/update", .none, "{}", null);
        kept += per_update;
        const hold = served.holdForCommit(&handle);
        var finished = false;
        errdefer if (!finished) hold.finish(false);
        // The save runs in the hold: a join cannot start its replay, and the turn is still in the copy.
        try std.testing.expect(!entry.audience.tryLock());
        try std.testing.expectEqual(kept, entry.running_copy.entries.items.len);
        hold.finish(saved);
        finished = true;
        // A failed save keeps the copy: the log does not have the turn.
        if (saved) kept = 0;
        try std.testing.expect(entry.audience.tryLock());
        defer entry.audience.unlock(io_mod.getIo());
        try std.testing.expectEqual(kept, entry.running_copy.entries.items.len);
    }
    // A session that is not served takes no hold.
    var other: FakeHandle = .{};
    served.holdForCommit(&other).finish(true);
    _ = served.retireSession(&handle);
}

/// A joiner's writer that keeps every frame's bytes, to compare what two joiners were sent.
const CaptureJoinerWriter = struct {
    bytes: std.ArrayList(u8) = .empty,
    writer: frame_writer.Writer = undefined,

    fn init(self: *CaptureJoinerWriter) void {
        self.writer = frame_writer.Writer.initCallback(self, write);
    }

    fn deinit(self: *CaptureJoinerWriter) void {
        self.bytes.deinit(std.testing.allocator);
    }

    fn write(raw: ?*anyopaque, frame: []const u8) !void {
        const self: *CaptureJoinerWriter = @ptrCast(@alignCast(raw.?));
        try self.bytes.appendSlice(std.testing.allocator, frame);
    }
};

test "served session: two joiners with different extensions get different replays of one copy" {
    const alloc = std.testing.allocator;
    const served = try TestServed.create(alloc);
    defer served.destroy();
    var handle: FakeHandle = .{};
    try served.publishSession(&handle, "s1", "/w");
    const entry = served.current.?;
    served.deliver(entry, alloc, "session/update", .{ .extension = .tool_call }, "{\"v\":\"with\"}", "{\"v\":\"without\"}");

    var listing_out: CaptureJoinerWriter = .{};
    listing_out.init();
    defer listing_out.deinit();
    var plain_out: CaptureJoinerWriter = .{};
    plain_out.init();
    defer plain_out.deinit();
    // Each member's version comes from its own connection's initialize (`tests/tla/acp/AcpJoin.tla`
    // OwnVersion, the planted joiner-shared-filter).
    var listing: Member = .{ .connection_id = connection.newConnectionId(), .writer = &listing_out.writer, .extensions = sh_fx.Set.initOne(.tool_call), .client_notices = false, .client_compaction = false };
    var plain: Member = .{ .connection_id = connection.newConnectionId(), .writer = &plain_out.writer, .extensions = .empty, .client_notices = false, .client_compaction = false };
    {
        entry.audience.lockUncancelable(io_mod.getIo());
        defer entry.audience.unlock(io_mod.getIo());
        try session_join.replayRunningCopy(listing.joiner(), alloc, entry.id, &entry.running_copy);
        try session_join.replayRunningCopy(plain.joiner(), alloc, entry.id, &entry.running_copy);
    }
    if (connection.follow_supported) {
        try std.testing.expect(std.mem.find(u8, listing_out.bytes.items, "\"with\"") != null);
        try std.testing.expect(std.mem.find(u8, listing_out.bytes.items, "\"without\"") == null);
        try std.testing.expect(std.mem.find(u8, plain_out.bytes.items, "\"without\"") != null);
        try std.testing.expect(std.mem.find(u8, plain_out.bytes.items, "\"with\"") == null);
    } else {
        try std.testing.expectEqual(@as(usize, 0), listing_out.bytes.items.len + plain_out.bytes.items.len);
    }
    _ = served.retireSession(&handle);
}

/// Delivers frames of `frame_bytes` to `entry` until `member` is no longer listed, at most
/// `max_frames`, and returns how many went out.
fn deliverUntilDropped(served: *TestServed, connection_id: connection.ConnectionId, frame_bytes: usize, max_frames: usize) !usize {
    const alloc = std.testing.allocator;
    const params = try alloc.alloc(u8, frame_bytes);
    defer alloc.free(params);
    @memset(params, ' ');
    params[0] = '{';
    params[params.len - 1] = '}';
    const entry = served.current.?;
    for (0..max_frames) |sent| {
        served.deliver(entry, alloc, "session/update", .none, params, null);
        entry.audience.lockUncancelable(io_mod.getIo());
        const listed = entry.joiners.findLocked(connection_id) != null;
        entry.audience.unlock(io_mod.getIo());
        if (!listed) return sent + 1;
    }
    return error.TestMemberNotDropped;
}

test "served session: a pending joiner and a live joiner past the outbox limit are each dropped, and the other joiner goes on" {
    const alloc = std.testing.allocator;
    const served = try TestServed.create(alloc);
    defer served.destroy();
    var handle: FakeHandle = .{};
    try served.publishSession(&handle, "s1", "/w");
    const frame_bytes = 64 * 1024;
    const limit_frames = session_join.RunningCopy.outbox_limit_bytes / frame_bytes;

    // A healthy joiner whose writer takes every frame at once.
    var healthy: TestJoinerWriter = .{};
    healthy.init();
    try std.testing.expect(try testList(served, try testMember(alloc, &healthy)));

    // A joiner whose join is still replaying: its frames wait in its pending frames.
    var pending_out: TestJoinerWriter = .{};
    pending_out.init();
    const pending = try testMember(alloc, &pending_out);
    pending.pending = .{ .alloc = alloc };
    const pending_id = pending.connection_id;
    try std.testing.expect(try testList(served, pending));
    const to_pending = try deliverUntilDropped(served, pending_id, frame_bytes, 2 * limit_frames);
    try std.testing.expect(to_pending > limit_frames - 1);
    try std.testing.expectEqual(@as(usize, 0), pending_out.frames);

    // A live joiner whose connection's queue is never drained: its client stopped reading.
    var outbox = frame_writer.Outbox.init(alloc, session_join.RunningCopy.outbox_limit_bytes);
    defer outbox.deinit();
    var queued = frame_writer.Writer.initQueued(&outbox);
    const live = try alloc.create(Member);
    live.* = .{ .connection_id = connection.newConnectionId(), .writer = &queued, .extensions = .empty, .client_notices = false, .client_compaction = false };
    const live_id = live.connection_id;
    try std.testing.expect(try testList(served, live));
    const to_live = try deliverUntilDropped(served, live_id, frame_bytes, 2 * limit_frames);
    try std.testing.expect(to_live > limit_frames - 1);
    try std.testing.expect(queued.stopped());

    // The healthy joiner got every frame, and only it is still listed.
    try std.testing.expectEqual(to_pending + to_live, healthy.frames);
    try std.testing.expectEqual(@as(usize, 1), testJoinerCount(served));
    _ = served.retireSession(&handle);
}
