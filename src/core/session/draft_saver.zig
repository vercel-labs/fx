//! Keeps the input box's unsent text in its session's draft file
//! (`draft_file.zig`) without the input path ever waiting on the disk
//! (`RULES.md` H3): the loop notes each change, and once the box has been
//! still for `quiet_ms`, a task of its own writes it. One task runs at a
//! time, and the loop takes it at its first tick after it ends, never
//! waiting for it. A move to another folder waits the same way, then one
//! task removes the draft from the old folder and opens the new one. The
//! exit writes the last text itself. A close by a signal keeps what the last
//! task wrote: the box as it was `quiet_ms` after its last change.

const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const entity_spans = @import("../shared/entity_spans.zig");
const io_mod = @import("../shared/io.zig");
const input_loop_guard = @import("../shared/input_loop_guard.zig");
const draft_file = @import("draft_file.zig");
const hand_off = @import("hand_off.zig");

/// Tests only: runs at the start of `Task.run`, before any disk I/O, so a test
/// can hold a draft task in flight while its owner closes on the input loop.
pub var test_before_run: ?*const fn () void = null;

const Allocator = std.mem.Allocator;

/// A draft read back from disk, waiting for the box to take it. Owns both
/// slices (`deinit`).
pub const Offered = struct {
    text: []u8,
    pastes: []entity_spans.ByteRange,

    pub fn deinit(self: Offered, alloc: Allocator) void {
        alloc.free(self.text);
        alloc.free(self.pastes);
    }
};

/// A borrowed view of an offered draft (`settleForExit`).
pub const OfferedView = struct {
    text: []const u8,
    pastes: []const entity_spans.ByteRange,
};

/// How long the box stays unchanged before its text is written.
pub const quiet_ms: i64 = 300;

/// Where a session's draft is kept.
pub const Place = struct {
    /// Absolute.
    folder: []const u8,
    kind: Kind,

    pub const Kind = enum {
        /// `<profile root>/drafts/<name>`, a new session's, which every
        /// window that starts a new session in one workspace names. Its
        /// first text makes it, private, with the profile folders above it,
        /// so a start that keeps nothing makes nothing. One process at a time
        /// keeps it, through its lock, which an open takes when the folder
        /// exists and the first write takes otherwise.
        new_session,
        /// A saved session's own folder, which its store made and which only
        /// the window that writes the session uses.
        saved_session,
    };
};

/// The lock that serializes draft reads and writes in a draft folder: kept for
/// the lifetime of `.new_session` (shared across windows) and scoped to active
/// disk I/O with a bounded worker-thread wait for `.saved_session` (RULES D2, RULES H3).
const lock_name = "draft.lock";
const saved_session_lock_wait_ms: u64 = 5_000;
/// Upper bound on synchronous `draft.lock` waits during process exit so exit
/// stays inside `closer.exitHandoverMs()`'s reserve (RULES P2).
const exit_lock_wait_ms: u64 = 250;

fn exitLockWaitMs(handover_ms: ?i64, now_awake_ms: i64) u64 {
    const deadline = handover_ms orelse return exit_lock_wait_ms;
    const remaining = deadline - now_awake_ms;
    if (remaining <= 0) return 0;
    return @min(@as(u64, @intCast(remaining)), exit_lock_wait_ms);
}

/// Tests only: runs right after `save` acquires `draft.lock` and before
/// `draft_file.store`, so tests can hold an active `.saved_session` write.
pub var test_before_store: ?*const fn () void = null;

pub const Task = struct {
    alloc: Allocator,
    future: ?std.Io.Future(void) = null,
    done: std.atomic.Value(bool) = .init(false),
    /// Set on shutdown or `settleForExit` so a `.saved_session` lock wait exits
    /// promptly instead of stalling exit for `saved_session_lock_wait_ms` (RULES P2).
    cancel_lock: std.atomic.Value(bool) = .init(false),
    /// Set once an ended owner handed the running task off (`handed_off`).
    hand_off: hand_off.HandOff = undefined,
    job: Job,
    /// After an open: the folder's lock, when its kind takes one.
    lock: ?io_mod.TimedAdvisoryLock = null,
    /// After an open: the draft read back. Owned.
    loaded: ?draft_file.Kept = null,
    failure: ?anyerror = null,
    max_bytes: usize,
    now_ms: i64,

    const Job = union(enum) {
        save: Write,
        open: Open,
    };

    /// Text to keep in a folder, with its paste ranges and the unsent inputs it
    /// holds; neither removes its draft. Owned.
    const Write = struct {
        place: Place,
        text: []const u8,
        pastes: []const entity_spans.ByteRange,
        inputs: []const u64,
        /// Whether the saver holds the folder's lock already.
        locked: bool,
    };

    const Open = struct {
        /// The folder the box leaves, when it had one.
        old: ?Old,
        /// Owned.
        place: Place,
    };

    const Old = struct {
        /// Owned.
        place: Place,
        /// Whether its draft goes before the new folder opens.
        remove: bool,
        /// Its lock, which the new folder keeps when it is the same one.
        lock: ?io_mod.TimedAdvisoryLock = null,
    };

    /// Copies every slice it is given, so a failed start changes nothing
    /// the caller owns.
    fn create(alloc: Allocator, job: Job, max_bytes: usize, now_ms: i64) !*Task {
        const task = try alloc.create(Task);
        errdefer alloc.destroy(task);
        task.* = .{ .alloc = alloc, .job = undefined, .max_bytes = max_bytes, .now_ms = now_ms };
        switch (job) {
            .save => |write| {
                const place = try copyPlace(alloc, write.place);
                errdefer alloc.free(place.folder);
                const text = try alloc.dupe(u8, write.text);
                errdefer alloc.free(text);
                const pastes = try alloc.dupe(entity_spans.ByteRange, write.pastes);
                errdefer alloc.free(pastes);
                task.job = .{ .save = .{ .place = place, .text = text, .pastes = pastes, .inputs = try alloc.dupe(u64, write.inputs), .locked = write.locked } };
            },
            .open => |open| {
                const place = try copyPlace(alloc, open.place);
                errdefer alloc.free(place.folder);
                const old: ?Old = if (open.old) |old| .{ .place = try copyPlace(alloc, old.place), .remove = old.remove } else null;
                task.job = .{ .open = .{ .old = old, .place = place } };
            },
        }
        return task;
    }

    pub const hand_off_ops: hand_off.HandOff.Ops = .{ .ended = handOffEnded, .free = handOffFree };

    fn handOffEnded(link: *hand_off.HandOff) bool {
        const self: *Task = @alignCast(@fieldParentPtr("hand_off", link));
        return self.done.load(.acquire);
    }

    fn handOffFree(link: *hand_off.HandOff) void {
        const self: *Task = @alignCast(@fieldParentPtr("hand_off", link));
        if (self.future) |*future| {
            const finished_wait = input_loop_guard.beginFinishedWait(self.done.load(.acquire));
            future.await(io_mod.getIo());
            finished_wait.end();
        }
        self.destroy();
    }

    fn run(self: *Task) void {
        defer {
            self.done.store(true, .release);
            hand_off.noteTaskEnded();
        }
        if (comptime builtin.is_test) if (test_before_run) |hook| hook();
        switch (self.job) {
            .save => |write| save(self.alloc, write.place, write.locked, &self.lock, .{ .text = write.text, .pastes = write.pastes, .inputs = write.inputs }, self.max_bytes, self.now_ms, saved_session_lock_wait_ms, &self.cancel_lock) catch |err| {
                self.failure = err;
            },
            .open => |*open| self.openFolder(open) catch |err| {
                self.failure = err;
            },
        }
    }

    /// Removes the draft from the folder the box leaves, then reads the new
    /// folder's draft, under its lock when its kind needs one. A new
    /// session's folder that does not exist yet holds no draft.
    fn openFolder(self: *Task, job: *Open) !void {
        if (job.old) |*old| {
            // Only a folder this process wrote, so it holds its lock, is removed from.
            if (old.remove) {
                var taken: ?io_mod.TimedAdvisoryLock = null;
                save(self.alloc, old.place, old.lock != null, &taken, .{ .text = "" }, self.max_bytes, self.now_ms, saved_session_lock_wait_ms, &self.cancel_lock) catch |err| {
                    debug_trace.logf("draft", "event=old_remove_failed err={s}", .{@errorName(err)});
                };
                if (taken) |*lock| lock.release();
            }
            if (old.lock) |*lock| {
                if (samePlace(old.place, job.place)) self.lock = lock.* else lock.release();
                old.lock = null;
            }
        }
        var dir = (try openPlace(job.place, .existing)) orelse return;
        defer dir.close();
        var io_lock: ?io_mod.TimedAdvisoryLock = null;
        defer if (io_lock) |*lock| lock.release();
        switch (job.place.kind) {
            .new_session => if (self.lock == null) {
                self.lock = try io_mod.acquireTimedAdvisoryLock(&dir, lock_name, 0);
            },
            .saved_session => {
                io_lock = try acquireSavedSessionLock(&dir, saved_session_lock_wait_ms, &self.cancel_lock);
            },
        }
        self.loaded = try load(self.alloc, &dir, self.max_bytes, self.now_ms);
    }

    fn destroy(self: *Task) void {
        switch (self.job) {
            .save => |write| {
                self.alloc.free(write.place.folder);
                self.alloc.free(write.text);
                self.alloc.free(write.pastes);
                self.alloc.free(write.inputs);
            },
            .open => |*open| {
                self.alloc.free(open.place.folder);
                if (open.old) |*old| {
                    self.alloc.free(old.place.folder);
                    if (old.lock) |*lock| lock.release();
                }
            },
        }
        if (self.lock) |*lock| lock.release();
        if (self.loaded) |kept| kept.deinit(self.alloc);
        self.alloc.destroy(self);
    }
};

fn copyPlace(alloc: Allocator, place: Place) !Place {
    return .{ .folder = try alloc.dupe(u8, place.folder), .kind = place.kind };
}

fn samePlace(a: Place, b: Place) bool {
    return a.kind == b.kind and std.mem.eql(u8, a.folder, b.folder);
}

fn acquireSavedSessionLock(
    dir: *io_mod.VerifiedDir,
    wait_ms: u64,
    cancel_lock: ?*const std.atomic.Value(bool),
) !io_mod.TimedAdvisoryLock {
    // Try once non-blockingly first: an uncontended open/save that races with
    // exit cancellation still completes without waiting, while a contended
    // lock respects `cancel_lock` and `wait_ms` (RULES P2).
    return io_mod.acquireTimedAdvisoryLock(dir, lock_name, 0) catch |err| switch (err) {
        error.LockBusy => if (wait_ms == 0)
            return error.LockBusy
        else if (cancel_lock) |flag|
            return io_mod.acquireTimedAdvisoryLockCancellable(dir, lock_name, wait_ms, flag)
        else
            return io_mod.acquireTimedAdvisoryLock(dir, lock_name, wait_ms),
        else => return err,
    };
}

/// Writes `draft` in `place`, or removes the draft there when it holds no
/// text and names no input. A new session's folder is written only under
/// its lock: when not `locked`, this takes it into `taken`, and fails with
/// `error.LockBusy` while another process keeps the folder.
fn save(
    alloc: Allocator,
    place: Place,
    locked: bool,
    taken: *?io_mod.TimedAdvisoryLock,
    draft: draft_file.Draft,
    max_bytes: usize,
    now_ms: i64,
    saved_session_wait_ms: u64,
    cancel_lock: ?*const std.atomic.Value(bool),
) !void {
    const mode: OpenMode = if (draft.text.len == 0 and draft.inputs.len == 0) .existing else .create;
    // A folder that does not exist holds no draft to remove.
    var dir = (try openPlace(place, mode)) orelse return;
    defer dir.close();
    var io_lock: ?io_mod.TimedAdvisoryLock = null;
    defer if (io_lock) |*lock| lock.release();
    switch (place.kind) {
        .new_session => if (!locked) {
            taken.* = try io_mod.acquireTimedAdvisoryLock(&dir, lock_name, 0);
        },
        .saved_session => if (!locked) {
            io_lock = try acquireSavedSessionLock(&dir, saved_session_wait_ms, cancel_lock);
        },
    }
    if (comptime builtin.is_test) if (test_before_store) |hook| hook();
    try draft_file.store(alloc, io_mod.getIo(), &dir, draft, max_bytes, now_ms);
}

/// The draft in `dir`, read on an open task. Caller owns it. A read that
/// fails is an error, so the open fails and this process neither shows nor
/// writes the folder's draft, which can be a good one.
fn load(alloc: Allocator, dir: *io_mod.VerifiedDir, max_bytes: usize, now_ms: i64) !?draft_file.Kept {
    const loaded = draft_file.load(alloc, io_mod.getIo(), dir, max_bytes, now_ms) catch |err| {
        debug_trace.logf("draft", "event=load_failed err={s}", .{@errorName(err)});
        return err;
    };
    switch (loaded) {
        .draft => |kept| {
            debug_trace.logf("draft", "event=loaded bytes={d} inputs={d}", .{ kept.text.len, kept.inputs.len });
            return kept;
        },
        .none => return null,
        .expired, .refused => {
            debug_trace.logf("draft", "event=load_dropped reason={s}", .{@tagName(loaded)});
            return null;
        },
    }
}

/// Whether opening a new session's folder makes it when it is missing.
const OpenMode = enum { existing, create };

/// Opens `place`'s folder: a real folder only its owner can enter, never one
/// reached through a symlink. A new session's folder that is missing is
/// null, or with `.create` is made private, with the profile folders above
/// it, as every profile folder is. A saved session's folder is its store's
/// to make.
fn openPlace(place: Place, mode: OpenMode) !?io_mod.VerifiedDir {
    const parent_path = std.Io.Dir.path.dirname(place.folder) orelse return error.DraftFolderUnsafe;
    const name = std.Io.Dir.path.basename(place.folder);
    var parent = switch (place.kind) {
        .saved_session => io_mod.VerifiedDir{ .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), parent_path, .{ .iterate = true }) },
        .new_session => (try openDraftsDir(parent_path, mode)) orelse return null,
    };
    defer parent.close();
    if (try io_mod.openVerifiedPrivateDirIfPresent(&parent, name)) |dir| return dir;
    return switch (place.kind) {
        .saved_session => error.FileNotFound,
        .new_session => switch (mode) {
            .existing => null,
            .create => try io_mod.openOrCreateVerifiedPrivateDir(&parent, name),
        },
    };
}

/// `<profile root>/drafts`. With `.create`, it is made, with the profile
/// root first on a profile that has none yet.
fn openDraftsDir(drafts_path: []const u8, mode: OpenMode) !?io_mod.VerifiedDir {
    const root_path = std.Io.Dir.path.dirname(drafts_path) orelse return error.DraftFolderUnsafe;
    const home_path = std.Io.Dir.path.dirname(root_path) orelse return error.DraftFolderUnsafe;
    var home = io_mod.VerifiedDir{ .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), home_path, .{ .iterate = true }) };
    defer home.close();
    switch (mode) {
        .create => {
            var root = try io_mod.openOrCreateVerifiedPrivateDir(&home, std.Io.Dir.path.basename(root_path));
            defer root.close();
            return try io_mod.openOrCreateVerifiedPrivateDir(&root, std.Io.Dir.path.basename(drafts_path));
        },
        .existing => {
            var root = (try io_mod.openRealDirIfPresent(&home, std.Io.Dir.path.basename(root_path))) orelse return null;
            defer root.close();
            return io_mod.openRealDirIfPresent(&root, std.Io.Dir.path.basename(drafts_path));
        },
    }
}

/// The unsent inputs of a session log whose prompts fx gave back to the box
/// (or a reopen put there), and whose log records wait until the draft file
/// names them (`DraftSaver.keptInputs`). The log withdraws each only then,
/// so a crash before it keeps the prompt in the log, and one after it in the
/// draft, which a reopen shows in its place: never lost, never twice
/// (`tests/tla/session/GiveBack.tla` NoLoss, OnceAfterReopen).
pub const HeldInputs = struct {
    /// Which session's log keeps them (`sessionKey`).
    session: u64 = 0,
    ids: std.ArrayList(u64) = .empty,

    /// The most it holds: as many as one draft names.
    pub const capacity = draft_file.max_inputs;

    pub fn sessionKey(session_id: []const u8) u64 {
        return std.hash.Wyhash.hash(0, session_id);
    }

    /// Holds `id` of `session`'s log. The inputs another session's log
    /// keeps are let go: they stay unsent there, and that session's next
    /// open restores them. Fails with `error.TooManyHeld` once a draft could
    /// not name one more (`capacity`).
    pub fn hold(self: *HeldInputs, alloc: Allocator, session: u64, id: u64) !void {
        if (self.session != session) self.letGo("session_changed");
        self.session = session;
        if (std.mem.findScalar(u64, self.ids.items, id) != null) return;
        if (self.ids.items.len >= capacity) return error.TooManyHeld;
        try self.ids.append(alloc, id);
    }

    /// The inputs `session`'s log keeps for the box. Borrowed until the
    /// next change.
    pub fn of(self: *const HeldInputs, session: u64) []const u64 {
        if (self.session != session) return &.{};
        return self.ids.items;
    }

    /// Takes the held inputs of `session` that `named` names, for the log
    /// to withdraw, into `out`. A withdrawal that fails puts them back
    /// (`putBack`) before any other change.
    pub fn takeNamed(self: *HeldInputs, session: u64, named: []const u64, out: *[capacity]u64) []const u64 {
        if (self.session != session) return out[0..0];
        var taken: usize = 0;
        var kept: usize = 0;
        for (self.ids.items) |id| {
            if (std.mem.findScalar(u64, named, id) != null) {
                out[taken] = id;
                taken += 1;
            } else {
                self.ids.items[kept] = id;
                kept += 1;
            }
        }
        self.ids.shrinkRetainingCapacity(kept);
        return out[0..taken];
    }

    /// Holds again what the last `takeNamed` took, which its capacity
    /// still fits.
    pub fn putBack(self: *HeldInputs, ids: []const u64) void {
        self.ids.appendSliceAssumeCapacity(ids);
    }

    /// Holds none: they stay unsent in their log, so the session's next open
    /// restores them.
    pub fn letGo(self: *HeldInputs, reason: []const u8) void {
        if (self.ids.items.len > 0) debug_trace.logf("draft", "event=held_inputs_left_in_log count={d} reason={s}", .{ self.ids.items.len, reason });
        self.ids.clearRetainingCapacity();
    }

    pub fn deinit(self: *HeldInputs, alloc: Allocator) void {
        self.ids.deinit(alloc);
        self.* = .{};
    }
};

pub const DraftSaver = struct {
    /// Every allocation of the saver and its tasks.
    alloc: Allocator = std.heap.c_allocator,
    task: ?*Task = null,
    /// Where the box's draft is kept, once known. Owns `folder`.
    place: ?Place = null,
    /// Which session and state `place` is for (`rebind`).
    bound_key: u64 = 0,
    /// Whether the folder's open task finished, so this process may write.
    ready: bool = false,
    /// Owned: the draft read back, until the box takes it (`takeOffered`).
    offered: ?Offered = null,
    /// Owned: the unsent inputs the folder's draft named when it opened,
    /// until the caller takes them (`takeOpenedInputs`).
    opened_inputs: ?[]u64 = null,
    /// The folder's lock, for a kind that takes one.
    lock: ?io_mod.TimedAdvisoryLock = null,
    /// The box's revision at the last `note` (`own_draft.revision`).
    noted_revision: ?u64 = null,
    /// What the box held at its last change, with its paste ranges and the
    /// unsent inputs it held, and when it changed.
    seen_hash: u64 = empty_hash,
    changed_ms: i64 = 0,
    /// What the draft file holds, as far as this process knows.
    kept_hash: u64 = empty_hash,
    /// The unsent inputs the draft file names as of the last write or open
    /// that landed (`keptInputs`). Owned.
    kept_inputs: std.ArrayList(u64) = .empty,
    /// The text whose write failed or could not start, so it is tried again
    /// only after the next change or at the exit, not on every tick.
    failed_hash: ?u64 = null,
    /// The key the last move to failed, so nothing waits for its open
    /// (`opensLater`). The loop tries the move again.
    bind_failed_key: ?u64 = null,

    const empty_hash: u64 = 0;
    /// What `kept_hash` holds after a failed write: the file's text is not known.
    const unknown_hash: u64 = 1;
    /// How often the loop looks at a task that runs.
    const task_check_ms: i32 = 8;

    fn hashOf(text: []const u8, pastes: []const entity_spans.ByteRange, inputs: []const u64) u64 {
        if (text.len == 0 and inputs.len == 0) return empty_hash;
        const kept_pastes = pastes[0..@min(pastes.len, draft_file.max_pastes)];
        var hasher = std.hash.Wyhash.init(1);
        const lengths = [_]usize{ text.len, kept_pastes.len, inputs.len };
        hasher.update(std.mem.sliceAsBytes(&lengths));
        hasher.update(text);
        for (kept_pastes) |range| {
            const pair = [_]usize{ range.start, range.end };
            hasher.update(std.mem.sliceAsBytes(&pair));
        }
        hasher.update(std.mem.sliceAsBytes(inputs));
        return hasher.final() | 2;
    }

    /// Takes a task that ended. Never waits for one that runs.
    pub fn collect(self: *DraftSaver) void {
        const task = self.task orelse return;
        if (!task.done.load(.acquire)) return;
        self.finish(task);
    }

    /// Whether a task runs, which the box waits for before it moves or
    /// writes again.
    pub fn busy(self: *const DraftSaver) bool {
        return self.task != null;
    }

    /// Whether the box changed since the last `note`, by its revision.
    pub fn needsNote(self: *const DraftSaver, box_revision: u64) bool {
        return self.noted_revision != box_revision;
    }

    /// Makes the next `needsNote` true, for a change the box's revision does
    /// not show, such as the unsent inputs it holds.
    pub fn forgetNote(self: *DraftSaver) void {
        self.noted_revision = null;
    }

    /// Notes what the box holds now: `text` and `pastes` at `box_revision`,
    /// which holds the text of the unsent inputs `inputs`.
    pub fn note(self: *DraftSaver, box_revision: u64, text: []const u8, pastes: []const entity_spans.ByteRange, inputs: []const u64, now_ms: i64) void {
        self.noted_revision = box_revision;
        const hash = hashOf(text, pastes, inputs);
        if (hash == self.seen_hash) return;
        self.seen_hash = hash;
        // A sent or cleared box removes the draft at once, so a crash right
        // after a send never brings the sent text back into the box.
        self.changed_ms = if (text.len == 0) now_ms - quiet_ms else now_ms;
    }

    /// Milliseconds until the saver has work, or null when it has none, so
    /// an idle loop wakes to write the draft soon after the last key.
    pub fn wakeMs(self: *const DraftSaver, now_ms: i64) ?i32 {
        if (self.task != null) return task_check_ms;
        if (!self.writeWaits()) return null;
        const left = quiet_ms - (now_ms - self.changed_ms);
        return @intCast(std.math.clamp(left, 0, quiet_ms));
    }

    /// Whether the box's text waits to be written: the folder is open, no
    /// kept draft waits for the box to take it, the file holds other text,
    /// and this text's write has not failed already.
    fn writeWaits(self: *const DraftSaver) bool {
        return self.task == null and self.ready and self.offered == null and
            self.seen_hash != self.kept_hash and self.failed_hash != self.seen_hash;
    }

    /// Whether the box has been still long enough to write its text.
    pub fn saveDue(self: *const DraftSaver, now_ms: i64) bool {
        return self.writeWaits() and now_ms - self.changed_ms >= quiet_ms;
    }

    /// Notes that the current text could not be read for a save, so the loop
    /// waits for the next change instead of trying again on every tick.
    pub fn noteReadFailed(self: *DraftSaver) void {
        self.failed_hash = self.seen_hash;
    }

    /// Starts writing `text` and `pastes`, the box's draft at its last note,
    /// with the unsent inputs it holds, on a task. All slices are copied. A
    /// write that cannot start waits for the next change.
    pub fn startSave(self: *DraftSaver, text: []const u8, pastes: []const entity_spans.ByteRange, inputs: []const u64, max_bytes: usize, now_ms: i64) void {
        if (!self.writeWaits()) return;
        if (hashOf(text, pastes, inputs) != self.seen_hash) {
            self.forgetNote();
            return;
        }
        const place = self.place orelse return;
        self.startTask(.{ .save = .{ .place = place, .text = text, .pastes = pastes, .inputs = inputs, .locked = self.lock != null } }, max_bytes, now_ms) catch |err| {
            debug_trace.logf("draft", "event=save_not_started bytes={d} inputs={d} err={s}", .{ text.len, inputs.len, @errorName(err) });
            self.failed_hash = self.seen_hash;
            return;
        };
        self.kept_hash = self.seen_hash;
        debug_trace.logf("draft", "event=save_started bytes={d} inputs={d}", .{ text.len, inputs.len });
    }

    /// The unsent inputs the draft file names, as of the last write or open
    /// that landed. Valid while no task runs. Borrowed until the next write.
    pub fn keptInputs(self: *const DraftSaver) []const u64 {
        if (self.task != null) return &.{};
        return self.kept_inputs.items;
    }

    /// Cancels any in-flight `.saved_session` lock wait so shutdown never stalls
    /// on a contended `draft.lock` (RULES P2).
    pub fn requestStop(self: *DraftSaver) void {
        if (self.task) |task| task.cancel_lock.store(true, .release);
    }

    /// For the exit: cancels any pending lock wait, takes a task that runs,
    /// waiting for it, and returns the kept draft the box has not taken yet,
    /// which an open that ends only now can have read. The exit keeps it after
    /// the person's own text, as the box shows both (`flushForExit`). Borrowed
    /// from the saver until `flushForExit` or `deinit`.
    pub fn settleForExit(self: *DraftSaver) ?OfferedView {
        self.requestStop();
        if (self.task) |task| self.finish(task);
        const offered = self.offered orelse return null;
        return .{ .text = offered.text, .pastes = offered.pastes };
    }

    /// The exit's own write: waits for a task that runs, then keeps `text` and
    /// `pastes`, with the unsent inputs it holds, on this thread, so the last
    /// words typed survive the exit. Null `text` leaves the file as it is. A
    /// kept draft the box has not taken belongs in `text` (`settleForExit`):
    /// what this keeps replaces it.
    pub fn flushForExit(self: *DraftSaver, text: ?[]const u8, pastes: []const entity_spans.ByteRange, inputs: []const u64, max_bytes: usize, now_ms: i64) void {
        self.flushForExitBefore(text, pastes, inputs, max_bytes, now_ms, null);
    }

    /// Same as `flushForExit`, additionally clamping any `.saved_session` lock
    /// wait to the remaining time before `handover_ms` on the awake clock (and
    /// never more than `exit_lock_wait_ms`, RULES P2).
    pub fn flushForExitBefore(
        self: *DraftSaver,
        text: ?[]const u8,
        pastes: []const entity_spans.ByteRange,
        inputs: []const u64,
        max_bytes: usize,
        now_ms: i64,
        handover_ms: ?i64,
    ) void {
        self.requestStop();
        if (self.task) |task| self.finish(task);
        const last = text orelse return;
        const place = self.place orelse return;
        if (!self.ready or hashOf(last, pastes, inputs) == self.kept_hash) return;
        const wait_ms = exitLockWaitMs(handover_ms, io_mod.awakeMilliTimestamp());
        save(self.alloc, place, self.lock != null, &self.lock, .{ .text = last, .pastes = pastes, .inputs = inputs }, max_bytes, now_ms, wait_ms, null) catch |err| {
            debug_trace.logf("draft", "event=exit_save_failed bytes={d} inputs={d} err={s}", .{ last.len, inputs.len, @errorName(err) });
            self.kept_inputs.clearRetainingCapacity();
            return;
        };
        self.kept_hash = hashOf(last, pastes, inputs);
        self.keepInputs(inputs);
    }

    /// Whether the box now belongs to another session, or the same session
    /// moved to its own folder, so the caller moves it (`rebind`).
    pub fn bindsAnother(self: *const DraftSaver, key: u64) bool {
        return self.place == null or self.bound_key != key;
    }

    /// Serves `place` from now on, under `key`: one task removes the draft
    /// from the folder the box leaves, then opens `place`. That draft holds
    /// text the box no longer shows, which a send, a clear, or a switch,
    /// such as `/new`, took out of it, or which moved with its session to
    /// the session's own folder, so it never comes back into another box. A
    /// kept draft the box has not taken stays. Nothing is written to `place`
    /// until the task ends. Fails with `error.TaskRunning`, and waits for
    /// nothing, while a task runs; any other failure leaves the saver as it
    /// was, and notes the key (`opensLater`). `place` is copied.
    pub fn rebind(self: *DraftSaver, key: u64, place: Place, max_bytes: usize, now_ms: i64) !void {
        if (self.task != null) return error.TaskRunning;
        errdefer self.bind_failed_key = key;
        const folder = try self.alloc.dupe(u8, place.folder);
        errdefer self.alloc.free(folder);
        const old: ?Task.Old = if (self.place) |old_place| .{
            .place = old_place,
            .remove = self.ready and self.offered == null and self.kept_hash != empty_hash,
        } else null;
        const task = try Task.create(self.alloc, .{ .open = .{ .old = old, .place = place } }, max_bytes, now_ms);
        // The task keeps the old folder's lock from its start.
        if (task.job.open.old) |*task_old| task_old.lock = self.lock;
        task.future = io_mod.getIo().concurrent(Task.run, .{task}) catch |err| {
            if (task.job.open.old) |*task_old| task_old.lock = null;
            task.destroy();
            return err;
        };
        self.lock = null;
        self.release();
        self.* = .{ .alloc = self.alloc, .task = task, .place = .{ .folder = folder, .kind = place.kind }, .bound_key = key };
    }

    /// The draft read back for the box, once. Caller owns it (`deinit`).
    pub fn takeOffered(self: *DraftSaver) ?Offered {
        const offered = self.offered orelse return null;
        self.offered = null;
        return offered;
    }

    /// The unsent inputs the folder's draft named when it opened, once.
    /// Caller owns them, from `alloc`.
    pub fn takeOpenedInputs(self: *DraftSaver) ?[]u64 {
        const inputs = self.opened_inputs orelse return null;
        self.opened_inputs = null;
        return inputs;
    }

    /// Whether this window writes the draft of `key`: the box is bound to
    /// it, and its open ended with the folder this window's to write.
    pub fn writesFor(self: *const DraftSaver, key: u64) bool {
        return !self.bindsAnother(key) and self.ready;
    }

    /// Whether what the draft of `key` holds is not known yet, as its
    /// open has not ended: the box, which the loop moved to a draft folder
    /// before, moves to it soon, unless its last move failed, or its open
    /// runs. An open that failed ended too, and its draft is neither shown
    /// nor written.
    pub fn opensLater(self: *const DraftSaver, key: u64) bool {
        if (self.place == null) return false;
        if (self.bindsAnother(key)) return self.bind_failed_key != key;
        const task = self.task orelse return false;
        return task.job == .open;
    }

    /// For an owner that ends on the input loop (`closeFirstInstance`):
    /// finishes an ended task without waiting, or detaches a still-running
    /// task so the caller can hand it to `HandedOffTasks` and `deinit` never
    /// awaits on the input loop (RULES H3, RULES D7).
    pub fn takeRunningTaskForHandOff(self: *DraftSaver) ?*Task {
        const task = self.task orelse return null;
        if (task.done.load(.acquire)) {
            self.finish(task);
            return null;
        }
        self.task = null;
        debug_trace.logf("draft", "event=task_handed_off job={s}", .{@tagName(task.job)});
        return task;
    }

    /// Waits for a task that runs. For the session's close.
    pub fn deinit(self: *DraftSaver) void {
        if (self.task) |task| self.finish(task);
        self.release();
        self.* = .{ .alloc = self.alloc };
    }

    /// Frees what the saver owns besides a task.
    fn release(self: *DraftSaver) void {
        if (self.place) |place| self.alloc.free(place.folder);
        if (self.offered) |offered| offered.deinit(self.alloc);
        if (self.opened_inputs) |inputs| self.alloc.free(inputs);
        self.kept_inputs.deinit(self.alloc);
        if (self.lock) |*lock| lock.release();
        self.place = null;
        self.offered = null;
        self.opened_inputs = null;
        self.kept_inputs = .empty;
        self.lock = null;
    }

    /// The file now names `inputs`. One that cannot be noted is left out, so
    /// the log keeps it unsent and a reopen restores it.
    fn keepInputs(self: *DraftSaver, inputs: []const u64) void {
        self.kept_inputs.clearRetainingCapacity();
        self.kept_inputs.appendSlice(self.alloc, inputs) catch |err| {
            debug_trace.logf("draft", "event=kept_inputs_unknown count={d} err={s}", .{ inputs.len, @errorName(err) });
            self.kept_inputs.clearRetainingCapacity();
        };
    }

    fn startTask(self: *DraftSaver, job: Task.Job, max_bytes: usize, now_ms: i64) !void {
        const task = try Task.create(self.alloc, job, max_bytes, now_ms);
        // Move the folder lock into the save task before spawning so handing it
        // off on close keeps `draft.lock` held until the write finishes and
        // `Task.destroy` releases it (RULES D2); `finish` returns it on normal completion.
        if (job == .save) task.lock = self.lock;
        task.future = io_mod.getIo().concurrent(Task.run, .{task}) catch |err| {
            if (job == .save) task.lock = null;
            task.destroy();
            return err;
        };
        if (job == .save) self.lock = null;
        self.task = task;
    }

    /// Takes `task`'s result. Waits for it when it still runs, which only
    /// the exit and the session's close may do.
    fn finish(self: *DraftSaver, task: *Task) void {
        if (task.future) |*future| {
            const finished_wait = input_loop_guard.beginFinishedWait(task.done.load(.acquire));
            future.await(io_mod.getIo());
            finished_wait.end();
        }
        switch (task.job) {
            .save => |write| {
                if (task.lock) |lock| self.lock = lock;
                task.lock = null;
                if (task.failure) |err| {
                    debug_trace.logf("draft", "event=save_failed bytes={d} inputs={d} err={s}", .{ write.text.len, write.inputs.len, @errorName(err) });
                    // Another window made this new session's folder first and
                    // keeps it: this one neither shows nor writes it.
                    if (err == error.LockBusy) self.ready = false;
                    // The next change, or the exit, writes again.
                    self.kept_hash = unknown_hash;
                    self.kept_inputs.clearRetainingCapacity();
                    self.failed_hash = hashOf(write.text, write.pastes, write.inputs);
                } else {
                    self.failed_hash = null;
                    self.keepInputs(write.inputs);
                }
            },
            .open => if (task.failure) |err| {
                // Another window keeps this folder's draft, or it cannot be
                // opened: this one neither shows nor writes it.
                debug_trace.logf("draft", "event=open_failed err={s}", .{@errorName(err)});
            } else {
                self.ready = true;
                self.lock = task.lock;
                task.lock = null;
                if (task.loaded) |kept| {
                    self.kept_hash = hashOf(kept.text, kept.pastes, kept.inputs);
                    self.keepInputs(kept.inputs);
                    // A draft that names inputs but holds no text, as one the
                    // person cleared, offers no text to the box.
                    if (kept.text.len > 0) {
                        self.offered = .{ .text = kept.text, .pastes = kept.pastes };
                    } else {
                        self.alloc.free(kept.text);
                        self.alloc.free(kept.pastes);
                    }
                    self.opened_inputs = kept.inputs;
                    task.loaded = null;
                }
            },
        }
        task.destroy();
        self.task = null;
    }
};

const testing = std.testing;
const testing_allocator = @import("../shared/testing_allocator.zig");
const test_max_bytes: usize = 1024;

/// A test's own folder, by its real path, for the profile and session
/// folders a test lays out in it.
const TestRoot = struct {
    tmp: testing.TmpDir,
    path: []u8,

    fn init() !TestRoot {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        return .{ .tmp = tmp, .path = try io_mod.dirRealpathAlloc(testing.allocator, tmp.dir, ".") };
    }

    fn deinit(self: *TestRoot) void {
        testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    /// `parts` under the root. Caller frees it with the testing allocator.
    fn join(self: *const TestRoot, parts: []const []const u8) ![]u8 {
        var all: std.ArrayList([]const u8) = .empty;
        defer all.deinit(testing.allocator);
        try all.append(testing.allocator, self.path);
        try all.appendSlice(testing.allocator, parts);
        return std.Io.Dir.path.join(testing.allocator, all.items);
    }

    /// A saved session's folder, private as its store makes it.
    fn sessionFolder(self: *const TestRoot, name: []const u8) ![]u8 {
        try self.tmp.dir.createDir(testing.io, name, std.Io.File.Permissions.fromMode(0o700));
        return self.join(&.{name});
    }
};

/// Takes the task that runs, waiting for it, as the loop does once it ended.
fn settle(saver: *DraftSaver) void {
    if (saver.task) |task| saver.finish(task);
}

/// The draft in `place`, or null. Caller frees it with the testing allocator.
fn readDraft(place: Place) !?draft_file.Kept {
    var dir = (try openPlace(place, .existing)) orelse return null;
    defer dir.close();
    return load(testing.allocator, &dir, test_max_bytes, 0);
}

/// Writes a draft into a saved session's folder, as an earlier run did.
fn saveForTest(place: Place, draft: draft_file.Draft) !void {
    var taken: ?io_mod.TimedAdvisoryLock = null;
    try save(testing.allocator, place, true, &taken, draft, test_max_bytes, 0, 0, null);
}

fn expectDraft(expected: ?[]const u8, place: Place) !void {
    const kept = try readDraft(place);
    defer if (kept) |draft| draft.deinit(testing.allocator);
    if (expected) |text| try testing.expectEqualStrings(text, (kept orelse return error.TestExpectedDraft).text) else try testing.expect(kept == null);
}

/// Types `text` and lets the box be still until its write ends.
fn typeAndKeep(saver: *DraftSaver, revision: u64, text: []const u8, now_ms: i64) !void {
    saver.note(revision, text, &.{}, &.{}, now_ms);
    try testing.expect(saver.saveDue(now_ms + quiet_ms));
    saver.startSave(text, &.{}, &.{}, test_max_bytes, now_ms + quiet_ms);
    try testing.expect(saver.task != null);
    settle(saver);
}

test "a change is written only after the box is still, a send removes the draft, and one window keeps a new session's folder" {
    var root = try TestRoot.init();
    defer root.deinit();
    const folder = try root.join(&.{ "home", ".fx", "drafts", "workspace" });
    defer testing.allocator.free(folder);
    try root.tmp.dir.createDir(testing.io, "home", .default_dir);
    const place: Place = .{ .folder = folder, .kind = .new_session };

    var saver: DraftSaver = .{ .alloc = testing.allocator };
    defer saver.deinit();
    try saver.rebind(1, place, test_max_bytes, 900);
    settle(&saver);
    try testing.expect(saver.ready);
    // Two windows start new sessions in one workspace before either types.
    var other: DraftSaver = .{ .alloc = testing.allocator };
    defer other.deinit();
    try other.rebind(1, place, test_max_bytes, 900);
    settle(&other);
    try testing.expect(other.ready);
    // A start that keeps nothing makes nothing.
    try testing.expectError(error.FileNotFound, root.tmp.dir.statFile(testing.io, "home/.fx", .{}));

    saver.note(1, "hel", &.{}, &.{}, 1_000);
    try testing.expect(!saver.saveDue(1_100));
    try testing.expect(saver.saveDue(1_000 + quiet_ms));
    saver.startSave("hel", &.{}, &.{}, test_max_bytes, 1_000 + quiet_ms);
    try testing.expect(saver.task != null);
    saver.flushForExit("hello", &.{}, &.{}, test_max_bytes, 2_000);
    try expectDraft("hello", place);

    // The other window's first write finds the folder kept, and it stops.
    other.note(1, "not mine", &.{}, &.{}, 2_100);
    other.startSave("not mine", &.{}, &.{}, test_max_bytes, 2_100 + quiet_ms);
    settle(&other);
    try testing.expect(!other.ready);
    try expectDraft("hello", place);
    // A window that opens the folder now is refused at once.
    var third: DraftSaver = .{ .alloc = testing.allocator };
    defer third.deinit();
    try third.rebind(1, place, test_max_bytes, 2_200);
    settle(&third);
    try testing.expect(!third.ready and third.offered == null);

    saver.note(2, "", &.{}, &.{}, 3_000);
    try testing.expect(saver.saveDue(3_000));
    saver.startSave("", &.{}, &.{}, test_max_bytes, 3_000);
    settle(&saver);
    try expectDraft(null, place);
}

test "the loop wakes when the box has been still long enough, and a failed write waits for the next change" {
    var root = try TestRoot.init();
    defer root.deinit();
    const folder = try root.sessionFolder("session");
    defer testing.allocator.free(folder);

    var saver: DraftSaver = .{ .alloc = testing.allocator };
    defer saver.deinit();
    try testing.expectEqual(@as(?i32, null), saver.wakeMs(0));
    try saver.rebind(1, .{ .folder = folder, .kind = .saved_session }, test_max_bytes, 0);
    try testing.expectEqual(@as(?i32, DraftSaver.task_check_ms), saver.wakeMs(0));
    settle(&saver);
    try testing.expectEqual(@as(?i32, null), saver.wakeMs(10));

    saver.note(1, "draft", &.{}, &.{}, 1_000);
    try testing.expectEqual(@as(?i32, quiet_ms), saver.wakeMs(1_000));
    try testing.expectEqual(@as(?i32, quiet_ms - 100), saver.wakeMs(1_100));
    try testing.expectEqual(@as(?i32, 0), saver.wakeMs(1_000 + quiet_ms + 50));
    // A clock that went back still wakes no later than one quiet wait.
    try testing.expectEqual(@as(?i32, quiet_ms), saver.wakeMs(500));

    // The draft folder is gone: the write fails once, and the loop does not
    // try it again until the box changes.
    try std.Io.Dir.cwd().deleteTree(io_mod.getIo(), folder);
    saver.startSave("draft", &.{}, &.{}, test_max_bytes, 1_000 + quiet_ms);
    try testing.expect(saver.task != null);
    settle(&saver);
    try testing.expectEqual(@as(?i32, null), saver.wakeMs(5_000));
    try testing.expect(!saver.saveDue(5_000));
    saver.note(2, "draft 2", &.{}, &.{}, 6_000);
    try testing.expectEqual(@as(?i32, quiet_ms), saver.wakeMs(6_000));
}

test "a write that cannot start waits for the next change instead of trying on every tick" {
    var root = try TestRoot.init();
    defer root.deinit();
    const folder = try root.sessionFolder("session");
    defer testing.allocator.free(folder);

    var once: testing_allocator.OneShotFailure = .{ .child = testing.allocator, .fail_index = std.math.maxInt(usize) };
    var saver: DraftSaver = .{ .alloc = once.allocator() };
    defer saver.deinit();
    try saver.rebind(1, .{ .folder = folder, .kind = .saved_session }, test_max_bytes, 0);
    settle(&saver);
    saver.note(1, "draft", &.{}, &.{}, 1_000);
    once.fail_index = once.index;
    saver.startSave("draft", &.{}, &.{}, test_max_bytes, 1_000 + quiet_ms);
    try testing.expect(once.induced);
    try testing.expect(saver.task == null);
    try testing.expectEqual(@as(?i32, null), saver.wakeMs(1_000 + quiet_ms));
    try testing.expect(!saver.saveDue(9_000));
    saver.note(2, "draft 2", &.{}, &.{}, 9_000);
    try testing.expectEqual(@as(?i32, quiet_ms), saver.wakeMs(9_000));
}

test "a draft whose read fails waits for the next change, and a stale save hash re-notes" {
    var root = try TestRoot.init();
    defer root.deinit();
    const folder = try root.sessionFolder("session");
    defer testing.allocator.free(folder);

    var saver: DraftSaver = .{ .alloc = testing.allocator };
    defer saver.deinit();
    try saver.rebind(1, .{ .folder = folder, .kind = .saved_session }, test_max_bytes, 0);
    settle(&saver);
    saver.note(1, "draft", &.{}, &.{}, 1_000);
    try testing.expectEqual(@as(?i32, 0), saver.wakeMs(1_000 + quiet_ms));
    saver.noteReadFailed();
    try testing.expectEqual(@as(?i32, null), saver.wakeMs(1_000 + quiet_ms));
    try testing.expect(!saver.saveDue(1_000 + quiet_ms));

    saver.note(2, "draft 2", &.{}, &.{}, 2_000);
    try testing.expect(!saver.needsNote(2));
    saver.startSave("other text", &.{}, &.{}, test_max_bytes, 2_000 + quiet_ms);
    try testing.expect(!saver.busy());
    try testing.expect(saver.needsNote(2));
}

test "a kept draft is neither removed nor overwritten before the box takes it" {
    var root = try TestRoot.init();
    defer root.deinit();
    const folder = try root.sessionFolder("session");
    defer testing.allocator.free(folder);
    const place: Place = .{ .folder = folder, .kind = .saved_session };
    try saveForTest(place, .{ .text = "kept words" });

    var saver: DraftSaver = .{ .alloc = testing.allocator };
    defer saver.deinit();
    try saver.rebind(1, place, test_max_bytes, 100);
    settle(&saver);
    try testing.expect(saver.offered != null);
    // The box is still empty: nothing is written while the draft waits for it.
    saver.note(1, "", &.{}, &.{}, 200);
    try testing.expectEqual(@as(?i32, null), saver.wakeMs(10_000));
    try testing.expect(!saver.saveDue(10_000));
    saver.startSave("", &.{}, &.{}, test_max_bytes, 10_000);
    try testing.expect(saver.task == null);
    try expectDraft("kept words", place);

    // The box takes it: it then holds what the file holds.
    const offered = saver.takeOffered().?;
    defer offered.deinit(testing.allocator);
    saver.note(2, offered.text, offered.pastes, &.{}, 10_100);
    try testing.expect(!saver.saveDue(20_000));
    saver.flushForExit(offered.text, offered.pastes, &.{}, test_max_bytes, 20_000);
    try expectDraft("kept words", place);
}

test "the exit waits for an open that still reads, and gets the kept draft it read" {
    var root = try TestRoot.init();
    defer root.deinit();
    const folder = try root.sessionFolder("session");
    defer testing.allocator.free(folder);
    const place: Place = .{ .folder = folder, .kind = .saved_session };
    try saveForTest(place, .{ .text = "kept words" });

    var saver: DraftSaver = .{ .alloc = testing.allocator };
    defer saver.deinit();
    try saver.rebind(1, place, test_max_bytes, 100);
    try testing.expect(saver.busy());
    try testing.expectEqualStrings("kept words", saver.settleForExit().?.text);
    try testing.expect(!saver.busy());
    saver.flushForExit("kept words", &.{}, &.{}, test_max_bytes, 200);
    try expectDraft("kept words", place);
}

test "a kept draft that cannot be read is neither shown nor written over" {
    var root = try TestRoot.init();
    defer root.deinit();
    const folder = try root.sessionFolder("session");
    defer testing.allocator.free(folder);
    const place: Place = .{ .folder = folder, .kind = .saved_session };
    try saveForTest(place, .{ .text = "kept words" });

    var once: testing_allocator.OneShotFailure = .{ .child = testing.allocator, .fail_index = std.math.maxInt(usize) };
    var saver: DraftSaver = .{ .alloc = once.allocator() };
    defer saver.deinit();
    // The move copies the folder twice and makes its task on this thread;
    // the next allocation is the open's read of the draft.
    const move_allocations = 3;
    once.fail_index = once.index + move_allocations;
    try saver.rebind(1, place, test_max_bytes, 100);
    settle(&saver);
    try testing.expect(once.induced);
    try testing.expect(!saver.ready and saver.offered == null);

    saver.note(1, "typed", &.{}, &.{}, 200);
    try testing.expect(!saver.saveDue(10_000));
    saver.flushForExit("typed", &.{}, &.{}, test_max_bytes, 10_000);
    try expectDraft("kept words", place);
}

test "a move keeps the box's last text in the folder it leaves before it opens the next one" {
    var root = try TestRoot.init();
    defer root.deinit();
    try root.tmp.dir.createDir(testing.io, "home", .default_dir);
    const drafts = try root.join(&.{ "home", ".fx", "drafts", "workspace" });
    defer testing.allocator.free(drafts);
    const session = try root.sessionFolder("session");
    defer testing.allocator.free(session);
    const new_place: Place = .{ .folder = drafts, .kind = .new_session };
    const saved_place: Place = .{ .folder = session, .kind = .saved_session };

    var saver: DraftSaver = .{ .alloc = testing.allocator };
    defer saver.deinit();
    try saver.rebind(1, new_place, test_max_bytes, 0);
    settle(&saver);
    try typeAndKeep(&saver, 1, "/new", 1_000);
    try expectDraft("/new", new_place);

    // `/new` sent the box: the next new session opens the same folder, and
    // finds no draft there, while this window still keeps it.
    try saver.rebind(2, new_place, test_max_bytes, 2_000);
    settle(&saver);
    try testing.expect(saver.ready and saver.offered == null);
    try expectDraft(null, new_place);
    var other: DraftSaver = .{ .alloc = testing.allocator };
    defer other.deinit();
    try other.rebind(9, new_place, test_max_bytes, 2_000);
    settle(&other);
    try testing.expect(!other.ready);

    // The first prompt saved the session: the new session's draft goes,
    // and the session's own folder opens.
    try typeAndKeep(&saver, 3, "half typed", 3_000);
    try saver.rebind(4, saved_place, test_max_bytes, 4_000);
    settle(&saver);
    try testing.expect(saver.ready);
    try expectDraft(null, new_place);
    // The new-session folder is free for another window now.
    try other.rebind(10, new_place, test_max_bytes, 4_000);
    settle(&other);
    try testing.expect(other.ready);
}

test "a move waits for a task that runs, and never waits on it" {
    var root = try TestRoot.init();
    defer root.deinit();
    const folder = try root.sessionFolder("session");
    defer testing.allocator.free(folder);
    const place: Place = .{ .folder = folder, .kind = .saved_session };

    var saver: DraftSaver = .{ .alloc = testing.allocator };
    defer saver.deinit();
    // A task that has not ended, and that nothing would wake.
    const task = try Task.create(testing.allocator, .{ .save = .{ .place = place, .text = "draft", .pastes = &.{}, .inputs = &.{}, .locked = false } }, test_max_bytes, 0);
    saver.task = task;
    try testing.expectError(error.TaskRunning, saver.rebind(1, place, test_max_bytes, 0));
    saver.collect();
    try testing.expect(saver.busy());
    try testing.expectEqual(@as(?i32, DraftSaver.task_check_ms), saver.wakeMs(0));
    task.done.store(true, .release);
    saver.collect();
    try testing.expect(!saver.busy());
    try saver.rebind(1, place, test_max_bytes, 0);
}

fn rebindAndClose(alloc: Allocator, folder: []const u8) !void {
    var saver: DraftSaver = .{ .alloc = alloc };
    defer saver.deinit();
    // A saved session's folder that is gone: its open allocates nothing.
    try saver.rebind(1, .{ .folder = folder, .kind = .saved_session }, test_max_bytes, 0);
    settle(&saver);
}

test "a move that cannot allocate frees what it took and leaves the saver as it was" {
    var root = try TestRoot.init();
    defer root.deinit();
    const missing = try root.join(&.{"missing"});
    defer testing.allocator.free(missing);
    try testing_allocator.expectEachAllocationFailureReturned(rebindAndClose, .{missing});

    const first = try root.sessionFolder("first");
    defer testing.allocator.free(first);
    var once: testing_allocator.OneShotFailure = .{ .child = testing.allocator, .fail_index = std.math.maxInt(usize) };
    var saver: DraftSaver = .{ .alloc = once.allocator() };
    defer saver.deinit();
    try saver.rebind(1, .{ .folder = first, .kind = .saved_session }, test_max_bytes, 0);
    settle(&saver);
    for (0..4) |extra| {
        once.fail_index = once.index + extra;
        try testing.expectError(error.OutOfMemory, saver.rebind(2, .{ .folder = missing, .kind = .saved_session }, test_max_bytes, 0));
        try testing.expectEqualStrings(first, saver.place.?.folder);
        try testing.expect(saver.ready and !saver.busy() and !saver.bindsAnother(1));
        // Nothing waits for the open of a move that failed.
        try testing.expect(!saver.opensLater(2));
    }
    try typeAndKeep(&saver, 1, "still mine", 1_000);
    try expectDraft("still mine", .{ .folder = first, .kind = .saved_session });
}

test "a draft folder others can enter, or one reached through a symlink, is never read" {
    var root = try TestRoot.init();
    defer root.deinit();
    const real = try root.sessionFolder("real");
    defer testing.allocator.free(real);
    const real_place: Place = .{ .folder = real, .kind = .saved_session };
    try saveForTest(real_place, .{ .text = "secret plan" });
    try root.tmp.dir.symLink(testing.io, "real", "linked", .{ .is_directory = true });
    const linked = try root.join(&.{"linked"});
    defer testing.allocator.free(linked);

    var saver: DraftSaver = .{ .alloc = testing.allocator };
    defer saver.deinit();
    try saver.rebind(1, .{ .folder = linked, .kind = .saved_session }, test_max_bytes, 0);
    settle(&saver);
    try testing.expect(!saver.ready and saver.offered == null);

    var real_dir = try root.tmp.dir.openDir(testing.io, "real", .{ .iterate = true });
    try real_dir.setPermissions(testing.io, std.Io.File.Permissions.fromMode(0o755));
    real_dir.close(testing.io);
    for ([_]Place.Kind{ .saved_session, .new_session }) |kind| {
        if (kind == .new_session) {
            try root.tmp.dir.createDirPath(testing.io, "home/.fx/drafts");
            try root.tmp.dir.rename("real", root.tmp.dir, "home/.fx/drafts/real", testing.io);
        }
        const folder = if (kind == .new_session) try root.join(&.{ "home", ".fx", "drafts", "real" }) else try testing.allocator.dupe(u8, real);
        defer testing.allocator.free(folder);
        try saver.rebind(2 + @as(u64, @backingInt(kind)), .{ .folder = folder, .kind = kind }, test_max_bytes, 0);
        settle(&saver);
        try testing.expect(!saver.ready and saver.offered == null);
    }
}

test "a new session's draft is kept on a profile that has no profile folder yet" {
    var root = try TestRoot.init();
    defer root.deinit();
    try root.tmp.dir.createDir(testing.io, "home", .default_dir);
    const folder = try root.join(&.{ "home", ".fx", "drafts", "workspace" });
    defer testing.allocator.free(folder);
    const place: Place = .{ .folder = folder, .kind = .new_session };

    var saver: DraftSaver = .{ .alloc = testing.allocator };
    defer saver.deinit();
    try saver.rebind(1, place, test_max_bytes, 0);
    settle(&saver);
    try testing.expect(saver.ready);
    try testing.expectError(error.FileNotFound, root.tmp.dir.statFile(testing.io, "home/.fx", .{}));
    try typeAndKeep(&saver, 1, "first words", 1_000);
    try expectDraft("first words", place);
    for ([_][]const u8{ "home/.fx", "home/.fx/drafts", "home/.fx/drafts/workspace" }) |sub_path| {
        const stat = try root.tmp.dir.statFile(testing.io, sub_path, .{});
        try testing.expectEqual(@as(u32, 0o700), stat.permissions.toMode() & 0o777);
    }
}

test "a move leaves a kept draft that the box has not taken" {
    var root = try TestRoot.init();
    defer root.deinit();
    const first = try root.sessionFolder("first");
    defer testing.allocator.free(first);
    const second = try root.sessionFolder("second");
    defer testing.allocator.free(second);
    const first_place: Place = .{ .folder = first, .kind = .saved_session };
    try saveForTest(first_place, .{ .text = "never shown" });

    var saver: DraftSaver = .{ .alloc = testing.allocator };
    defer saver.deinit();
    try saver.rebind(1, first_place, test_max_bytes, 0);
    settle(&saver);
    try testing.expect(saver.offered != null);
    try saver.rebind(2, .{ .folder = second, .kind = .saved_session }, test_max_bytes, 0);
    settle(&saver);
    try expectDraft("never shown", first_place);
}

test "a write that names given-back inputs reports them only once it lands, and a reopen gets them back once" {
    var root = try TestRoot.init();
    defer root.deinit();
    const folder = try root.sessionFolder("session");
    defer testing.allocator.free(folder);
    const place: Place = .{ .folder = folder, .kind = .saved_session };

    var saver: DraftSaver = .{ .alloc = testing.allocator };
    defer saver.deinit();
    try saver.rebind(1, place, test_max_bytes, 0);
    try testing.expect(saver.opensLater(1));
    settle(&saver);
    try testing.expect(!saver.opensLater(1));
    try testing.expectEqual(@as(?[]u64, null), saver.takeOpenedInputs());

    // The box took a prompt back: the same text, now with its input.
    saver.note(1, "fix the login", &.{}, &.{}, 1_000);
    saver.forgetNote();
    try testing.expect(saver.needsNote(1));
    saver.note(1, "fix the login", &.{}, &.{7}, 1_010);
    try testing.expect(saver.saveDue(1_010 + quiet_ms));
    saver.startSave("fix the login", &.{}, &.{7}, test_max_bytes, 1_010 + quiet_ms);
    try testing.expect(saver.busy());
    try testing.expectEqual(@as(usize, 0), saver.keptInputs().len);
    settle(&saver);
    try testing.expectEqualSlices(u64, &.{7}, saver.keptInputs());

    var reopened: DraftSaver = .{ .alloc = testing.allocator };
    defer reopened.deinit();
    try reopened.rebind(2, place, test_max_bytes, 2_000);
    try testing.expect(reopened.opensLater(2));
    settle(&reopened);
    try testing.expect(!reopened.opensLater(2));
    const inputs = reopened.takeOpenedInputs().?;
    defer testing.allocator.free(inputs);
    try testing.expectEqualSlices(u64, &.{7}, inputs);
    try testing.expectEqual(@as(?[]u64, null), reopened.takeOpenedInputs());
    const offered = reopened.takeOffered().?;
    defer offered.deinit(testing.allocator);
    try testing.expectEqualStrings("fix the login", offered.text);
}

test "a given-back prompt the person cleared is kept as a draft with no text until the log withdraws it" {
    var root = try TestRoot.init();
    defer root.deinit();
    const folder = try root.sessionFolder("session");
    defer testing.allocator.free(folder);
    const place: Place = .{ .folder = folder, .kind = .saved_session };

    var saver: DraftSaver = .{ .alloc = testing.allocator };
    defer saver.deinit();
    try saver.rebind(1, place, test_max_bytes, 0);
    settle(&saver);
    // A cleared box with an input it held is written at once.
    saver.note(1, "", &.{}, &.{9}, 1_000);
    try testing.expect(saver.saveDue(1_000));
    saver.startSave("", &.{}, &.{9}, test_max_bytes, 1_000);
    settle(&saver);
    try testing.expectEqualSlices(u64, &.{9}, saver.keptInputs());
    const kept = (try readDraft(place)).?;
    defer kept.deinit(testing.allocator);
    try testing.expectEqualStrings("", kept.text);
    try testing.expectEqualSlices(u64, &.{9}, kept.inputs);

    // A reopen now offers no text, and names the input.
    var reopened: DraftSaver = .{ .alloc = testing.allocator };
    defer reopened.deinit();
    try reopened.rebind(2, place, test_max_bytes, 1_500);
    settle(&reopened);
    try testing.expect(reopened.offered == null);
    const inputs = reopened.takeOpenedInputs().?;
    defer testing.allocator.free(inputs);
    try testing.expectEqualSlices(u64, &.{9}, inputs);

    // The log withdrew it: the next write removes the draft.
    saver.forgetNote();
    saver.note(1, "", &.{}, &.{}, 2_000);
    try testing.expect(saver.saveDue(2_000));
    saver.startSave("", &.{}, &.{}, test_max_bytes, 2_000);
    settle(&saver);
    try testing.expectEqual(@as(usize, 0), saver.keptInputs().len);
    try expectDraft(null, place);
}

test "the exit's write names the inputs the box holds" {
    var root = try TestRoot.init();
    defer root.deinit();
    const folder = try root.sessionFolder("session");
    defer testing.allocator.free(folder);
    const place: Place = .{ .folder = folder, .kind = .saved_session };

    var saver: DraftSaver = .{ .alloc = testing.allocator };
    defer saver.deinit();
    try saver.rebind(1, place, test_max_bytes, 0);
    settle(&saver);
    saver.note(1, "given back", &.{}, &.{3}, 100);
    saver.flushForExit("given back", &.{}, &.{3}, test_max_bytes, 150);
    try testing.expectEqualSlices(u64, &.{3}, saver.keptInputs());
    const kept = (try readDraft(place)).?;
    defer kept.deinit(testing.allocator);
    try testing.expectEqualStrings("given back", kept.text);
    try testing.expectEqualSlices(u64, &.{3}, kept.inputs);
}

test "paste ranges are hashed, saved, and restored through reopen and exit" {
    var root = try TestRoot.init();
    defer root.deinit();
    const folder = try root.sessionFolder("session");
    defer testing.allocator.free(folder);
    const place: Place = .{ .folder = folder, .kind = .saved_session };
    const ranges = [_]entity_spans.ByteRange{.{ .start = 4, .end = 15 }};

    var saver: DraftSaver = .{ .alloc = testing.allocator };
    defer saver.deinit();
    try saver.rebind(1, place, test_max_bytes, 0);
    settle(&saver);
    // Same text without vs with paste ranges produces a distinct hash and triggers a save.
    saver.note(1, "see pasted text", &.{}, &.{}, 1_000);
    saver.startSave("see pasted text", &.{}, &.{}, test_max_bytes, 1_000 + quiet_ms);
    settle(&saver);
    saver.note(2, "see pasted text", &ranges, &.{}, 2_000);
    try testing.expect(saver.saveDue(2_000 + quiet_ms));
    saver.startSave("see pasted text", &ranges, &.{}, test_max_bytes, 2_000 + quiet_ms);
    settle(&saver);

    var reopened: DraftSaver = .{ .alloc = testing.allocator };
    defer reopened.deinit();
    try reopened.rebind(2, place, test_max_bytes, 3_000);
    const settled = reopened.settleForExit().?;
    try testing.expectEqualStrings("see pasted text", settled.text);
    try testing.expectEqualSlices(entity_spans.ByteRange, &ranges, settled.pastes);
    const offered = reopened.takeOffered().?;
    defer offered.deinit(testing.allocator);
    try testing.expectEqualSlices(entity_spans.ByteRange, &ranges, offered.pastes);
    // Noting the exact restored text and paste ranges does not trigger a rewrite.
    reopened.note(3, offered.text, offered.pastes, &.{}, 3_100);
    try testing.expect(!reopened.saveDue(9_000));
}

test "held inputs belong to one session's log, and only those a draft names leave" {
    var held: HeldInputs = .{};
    defer held.deinit(testing.allocator);
    const first = HeldInputs.sessionKey("first");
    try held.hold(testing.allocator, first, 7);
    try held.hold(testing.allocator, first, 7);
    try held.hold(testing.allocator, first, 9);
    try testing.expectEqualSlices(u64, &.{ 7, 9 }, held.of(first));
    try testing.expectEqual(@as(usize, 0), held.of(HeldInputs.sessionKey("second")).len);

    var buf: [HeldInputs.capacity]u64 = undefined;
    const taken = held.takeNamed(first, &.{ 9, 11 }, &buf);
    try testing.expectEqualSlices(u64, &.{9}, taken);
    try testing.expectEqualSlices(u64, &.{7}, held.of(first));
    // A withdrawal that failed holds them again.
    held.putBack(taken);
    try testing.expectEqualSlices(u64, &.{ 7, 9 }, held.of(first));

    // Another session's input lets the first session's go: they stay in its log.
    try held.hold(testing.allocator, HeldInputs.sessionKey("second"), 3);
    try testing.expectEqual(@as(usize, 0), held.of(first).len);
    for (0..HeldInputs.capacity - 1) |i| try held.hold(testing.allocator, HeldInputs.sessionKey("second"), 100 + i);
    try testing.expectError(error.TooManyHeld, held.hold(testing.allocator, HeldInputs.sessionKey("second"), 999));
}

test "takeRunningTaskForHandOff finishes an already-ended task without waiting and returns null when idle" {
    var root = try TestRoot.init();
    defer root.deinit();
    try root.tmp.dir.createDir(testing.io, "home", .default_dir);
    const folder = try root.join(&.{ "home", ".fx", "drafts", "workspace" });
    defer testing.allocator.free(folder);
    const place: Place = .{ .folder = folder, .kind = .new_session };
    try saveForTest(place, .{ .text = "already written" });

    var saver: DraftSaver = .{ .alloc = testing.allocator };
    defer saver.deinit();

    // Idle saver (no task): returns null.
    try testing.expectEqual(@as(?*Task, null), saver.takeRunningTaskForHandOff());

    // Already-finished .open task: finishes inline on the input loop without blocking or handing off.
    try saver.rebind(1, place, test_max_bytes, 1_000);
    const open_task = saver.task orelse return error.TestUnexpectedResult;
    while (!open_task.done.load(.acquire)) std.atomic.spinLoopHint();
    const reports_open = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    const open_handoff = saver.takeRunningTaskForHandOff();
    input_loop_guard.leave();
    try testing.expectEqual(@as(?*Task, null), open_handoff);
    try testing.expectEqual(reports_open, input_loop_guard.reportCountForTest());
    try testing.expect(saver.task == null);
    try testing.expect(saver.ready);
    try testing.expect(saver.lock != null);
    const offered = saver.takeOffered() orelse return error.TestUnexpectedResult;
    defer offered.deinit(testing.allocator);
    try testing.expectEqualStrings("already written", offered.text);

    // Already-finished .save task: finishes inline and returns draft.lock to saver.
    saver.note(2, "updated draft", &.{}, &.{}, 2_000);
    saver.startSave("updated draft", &.{}, &.{}, test_max_bytes, 2_000 + quiet_ms);
    try testing.expect(saver.lock == null);
    const save_task = saver.task orelse return error.TestUnexpectedResult;
    while (!save_task.done.load(.acquire)) std.atomic.spinLoopHint();
    const reports_save = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    const save_handoff = saver.takeRunningTaskForHandOff();
    input_loop_guard.leave();
    try testing.expectEqual(@as(?*Task, null), save_handoff);
    try testing.expectEqual(reports_save, input_loop_guard.reportCountForTest());
    try testing.expect(saver.task == null);
    try testing.expect(saver.lock != null);
    saver.deinit();
    try expectDraft("updated draft", place);
}

test "flushForExit finishes within the exit handover budget when saved-session draft.lock is held (RULES P2, RULES D9)" {
    var root = try TestRoot.init();
    defer root.deinit();
    const folder = try root.sessionFolder("session");
    defer testing.allocator.free(folder);
    const place: Place = .{ .folder = folder, .kind = .saved_session };

    const trace_path = try root.join(&.{"draft-exit.trace"});
    defer testing.allocator.free(trace_path);
    try debug_trace.configureForTestWithScopes(testing.allocator, trace_path, "draft");
    defer debug_trace.resetForTest();

    var saver: DraftSaver = .{ .alloc = testing.allocator };
    defer saver.deinit();
    try saver.rebind(1, place, test_max_bytes, 1_000);
    settle(&saver);
    try testing.expect(saver.ready);

    // Hold draft.lock from outside so the exit save cannot take it.
    var dir = (try openPlace(place, .existing)).?;
    defer dir.close();
    var held_lock = try io_mod.acquireTimedAdvisoryLock(&dir, lock_name, 0);
    defer held_lock.release();

    const started_ms = io_mod.awakeMilliTimestamp();
    saver.flushForExit("last typed words", &.{}, &.{}, test_max_bytes, 2_000);
    const elapsed_ms = io_mod.awakeMilliTimestamp() - started_ms;

    // Must return well within the 500 ms exit handover reserve (never 5,000 ms).
    try testing.expect(elapsed_ms < 500);

    // When handover_ms is already reached, flushForExitBefore does not wait at all.
    const past_started_ms = io_mod.awakeMilliTimestamp();
    saver.flushForExitBefore("past deadline", &.{}, &.{}, test_max_bytes, 2_100, past_started_ms);
    const past_elapsed_ms = io_mod.awakeMilliTimestamp() - past_started_ms;
    try testing.expect(past_elapsed_ms < 100);
    try testing.expectEqual(@as(u64, 0), exitLockWaitMs(1_000, 1_000));
    try testing.expectEqual(@as(u64, 80), exitLockWaitMs(1_080, 1_000));
    try testing.expectEqual(exit_lock_wait_ms, exitLockWaitMs(5_000, 1_000));
    try testing.expectEqual(exit_lock_wait_ms, exitLockWaitMs(null, 1_000));

    // Dropping the exit draft must log a content-free trace naming bytes and reason (RULES D9).
    debug_trace.shutdown();
    const trace = try root.tmp.dir.readFileAlloc(testing.io, "draft-exit.trace", testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(trace);
    try testing.expect(std.mem.find(u8, trace, "event=exit_save_failed bytes=16 inputs=0 err=LockBusy") != null);
    try testing.expect(std.mem.find(u8, trace, "last typed words") == null);
}

test "settleForExit cancels an in-flight saved-session lock wait promptly on exit (RULES P2)" {
    if (comptime builtin.single_threaded or builtin.target.cpu.arch.isWasm()) return error.SkipZigTest;
    var root = try TestRoot.init();
    defer root.deinit();
    const folder = try root.sessionFolder("session");
    defer testing.allocator.free(folder);
    const place: Place = .{ .folder = folder, .kind = .saved_session };

    // Hold draft.lock before rebind so Task.openFolder enters its lock wait.
    var dir = (try openPlace(place, .existing)).?;
    defer dir.close();
    var held_lock = try io_mod.acquireTimedAdvisoryLock(&dir, lock_name, 0);
    defer held_lock.release();

    const Entered = struct {
        var entered: std.atomic.Value(bool) = .init(false);
        fn mark() void {
            entered.store(true, .release);
        }
    };
    Entered.entered.store(false, .release);
    test_before_run = Entered.mark;
    defer test_before_run = null;

    var saver: DraftSaver = .{ .alloc = testing.allocator };
    defer saver.deinit();
    try saver.rebind(1, place, test_max_bytes, 1_000);
    while (!Entered.entered.load(.acquire)) std.atomic.spinLoopHint();

    const started_ms = io_mod.awakeMilliTimestamp();
    _ = saver.settleForExit();
    const elapsed_ms = io_mod.awakeMilliTimestamp() - started_ms;

    // Must cancel the lock wait promptly (never block for 5,000 ms).
    try testing.expect(elapsed_ms < 500);
    try testing.expect(saver.task == null);
}
