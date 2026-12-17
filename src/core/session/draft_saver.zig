//! Keeps the input box's unsent text in its session's draft file
//! (`draft_file.zig`) without the input path ever waiting on the disk
//! (`RULES.md` R2.1): the loop notes each change, and once the box has been
//! still for `quiet_ms`, a task of its own writes it. One task runs at a
//! time, and the loop takes it at its first tick after it ends, never
//! waiting for it. A move to another folder waits the same way, then one
//! task removes the draft from the old folder and opens the new one. The
//! exit writes the last text itself. A close by a signal keeps what the last
//! task wrote: the box as it was `quiet_ms` after its last change.

const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const input_loop_guard = @import("../shared/input_loop_guard.zig");
const draft_file = @import("draft_file.zig");
const agent_mentions = @import("../agent_mentions/agent_mentions.zig");

const Allocator = std.mem.Allocator;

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

/// The lock a new session's draft folder is kept by.
const lock_name = "draft.lock";

const Task = struct {
    alloc: Allocator,
    future: ?std.Io.Future(void) = null,
    done: std.atomic.Value(bool) = .init(false),
    job: Job,
    /// After an open: the folder's lock, when its kind takes one.
    lock: ?io_mod.TimedAdvisoryLock = null,
    /// After an open: the draft read back, with its mentions. Owned.
    loaded: ?draft_file.OwnedDraft = null,
    failure: ?anyerror = null,
    max_bytes: usize,
    now_ms: i64,

    const Job = union(enum) {
        save: Write,
        open: Open,
    };

    /// Text to keep in a folder, empty to remove its draft, and the
    /// subagent mentions picked in it. Owned.
    const Write = struct {
        place: Place,
        text: []const u8,
        mentions: []const agent_mentions.AgentRef = &.{},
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
                const mentions = try agent_mentions.dupeRefs(alloc, write.mentions);
                task.job = .{ .save = .{ .place = place, .text = text, .mentions = mentions, .locked = write.locked } };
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

    fn run(self: *Task) void {
        defer self.done.store(true, .release);
        switch (self.job) {
            .save => |write| save(self.alloc, write.place, write.locked, &self.lock, .{ .text = write.text, .mentions = write.mentions }, self.max_bytes, self.now_ms) catch |err| {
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
                save(self.alloc, old.place, old.lock != null, &taken, .{ .text = "" }, self.max_bytes, self.now_ms) catch |err| {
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
        if (job.place.kind == .new_session and self.lock == null) {
            self.lock = try io_mod.acquireTimedAdvisoryLock(&dir, lock_name, 0);
        }
        self.loaded = load(self.alloc, &dir, self.max_bytes, self.now_ms);
    }

    fn destroy(self: *Task) void {
        switch (self.job) {
            .save => |write| {
                self.alloc.free(write.place.folder);
                self.alloc.free(write.text);
                agent_mentions.freeRefs(self.alloc, write.mentions);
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
        if (self.loaded) |draft| draft.deinit(self.alloc);
        self.alloc.destroy(self);
    }
};

fn copyPlace(alloc: Allocator, place: Place) !Place {
    return .{ .folder = try alloc.dupe(u8, place.folder), .kind = place.kind };
}

fn samePlace(a: Place, b: Place) bool {
    return a.kind == b.kind and std.mem.eql(u8, a.folder, b.folder);
}

/// Writes `draft` as the draft in `place`, or removes the draft when its
/// text is empty. A new session's folder is written only under its lock:
/// when not `locked`, this takes it into `taken`, and fails with
/// `error.LockBusy` while another process keeps the folder.
fn save(alloc: Allocator, place: Place, locked: bool, taken: *?io_mod.TimedAdvisoryLock, draft: draft_file.Draft, max_bytes: usize, now_ms: i64) !void {
    const mode: OpenMode = if (draft.text.len == 0) .existing else .create;
    // A folder that does not exist holds no draft to remove.
    var dir = (try openPlace(place, mode)) orelse return;
    defer dir.close();
    if (place.kind == .new_session and !locked) taken.* = try io_mod.acquireTimedAdvisoryLock(&dir, lock_name, 0);
    try draft_file.storeDraft(alloc, io_mod.getIo(), &dir, draft, max_bytes, now_ms);
}

/// The draft in `dir`, with its mentions, read on an open task. Caller owns
/// it.
fn load(alloc: Allocator, dir: *io_mod.VerifiedDir, max_bytes: usize, now_ms: i64) ?draft_file.OwnedDraft {
    const loaded = draft_file.loadDraft(alloc, io_mod.getIo(), dir, max_bytes, now_ms) catch |err| {
        debug_trace.logf("draft", "event=load_failed err={s}", .{@errorName(err)});
        return null;
    };
    switch (loaded) {
        .draft => |draft| {
            debug_trace.logf("draft", "event=loaded bytes={d} mentions={d}", .{ draft.text.len, draft.mentions.len });
            return draft;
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
    /// Owned: the draft read back, with its mentions, until the box takes it
    /// (`takeOffered`, `takeOfferedDraft`).
    offered: ?draft_file.OwnedDraft = null,
    /// The folder's lock, for a kind that takes one.
    lock: ?io_mod.TimedAdvisoryLock = null,
    /// The box's revision at the last `note` (`own_draft.revision`).
    noted_revision: ?u64 = null,
    /// What the box held at its last change, and when it changed.
    seen_hash: u64 = empty_hash,
    changed_ms: i64 = 0,
    /// What the draft file holds, as far as this process knows.
    kept_hash: u64 = empty_hash,
    /// The text whose write failed or could not start, so it is tried again
    /// only after the next change or at the exit, not on every tick.
    failed_hash: ?u64 = null,

    const empty_hash: u64 = 0;
    /// What `kept_hash` holds after a failed write: the file's text is not known.
    const unknown_hash: u64 = 1;
    /// How often the loop looks at a task that runs.
    const task_check_ms: i32 = 8;

    fn hashOf(text: []const u8) u64 {
        return hashOfDraft(.{ .text = text });
    }

    /// The draft's text and mentions, so a mention picked or dropped is a
    /// change to write as a typed key is.
    fn hashOfDraft(draft: draft_file.Draft) u64 {
        if (draft.text.len == 0) return empty_hash;
        if (draft.mentions.len == 0) return std.hash.Wyhash.hash(1, draft.text) | 2;
        var hasher = std.hash.Wyhash.init(1);
        hasher.update(draft.text);
        for (draft.mentions) |mention| {
            hasher.update(mention.child_id);
            hasher.update(mention.name);
            hasher.update(std.mem.asBytes(&mention.at));
            hasher.update(@tagName(mention.relation));
        }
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

    /// Notes what the box holds now: `text` at `box_revision`.
    pub fn note(self: *DraftSaver, box_revision: u64, text: []const u8, now_ms: i64) void {
        self.noteDraft(box_revision, .{ .text = text }, now_ms);
    }

    /// As `note`, with the subagent mentions picked in the box.
    pub fn noteDraft(self: *DraftSaver, box_revision: u64, draft: draft_file.Draft, now_ms: i64) void {
        self.noted_revision = box_revision;
        const hash = hashOfDraft(draft);
        if (hash == self.seen_hash) return;
        self.seen_hash = hash;
        // A sent or cleared box removes the draft at once, so a crash right
        // after a send never brings the sent text back into the box.
        self.changed_ms = if (hash == empty_hash) now_ms - quiet_ms else now_ms;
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

    /// Starts writing `text`, the box's text at its last note, on a task.
    /// `text` is copied. A write that cannot start waits for the next change.
    pub fn startSave(self: *DraftSaver, text: []const u8, max_bytes: usize, now_ms: i64) void {
        self.startSaveDraft(.{ .text = text }, max_bytes, now_ms);
    }

    /// As `startSave`, with the subagent mentions picked in the box.
    pub fn startSaveDraft(self: *DraftSaver, draft: draft_file.Draft, max_bytes: usize, now_ms: i64) void {
        if (!self.writeWaits() or hashOfDraft(draft) != self.seen_hash) return;
        const place = self.place orelse return;
        self.startTask(.{ .save = .{ .place = place, .text = draft.text, .mentions = draft.mentions, .locked = self.lock != null } }, max_bytes, now_ms) catch |err| {
            debug_trace.logf("draft", "event=save_not_started bytes={d} err={s}", .{ draft.text.len, @errorName(err) });
            self.failed_hash = self.seen_hash;
            return;
        };
        self.kept_hash = self.seen_hash;
        debug_trace.logf("draft", "event=save_started bytes={d} mentions={d}", .{ draft.text.len, draft.mentions.len });
    }

    /// The exit's own write: waits for a task that runs, then keeps `text`
    /// on this thread, so the last words typed survive the exit. Null
    /// `text` leaves the file as it is.
    pub fn flushForExit(self: *DraftSaver, text: ?[]const u8, max_bytes: usize, now_ms: i64) void {
        self.flushDraftForExit(if (text) |last| .{ .text = last } else null, max_bytes, now_ms);
    }

    /// As `flushForExit`, with the subagent mentions picked in the box.
    pub fn flushDraftForExit(self: *DraftSaver, draft: ?draft_file.Draft, max_bytes: usize, now_ms: i64) void {
        if (self.task) |task| self.finish(task);
        const last = draft orelse return;
        const place = self.place orelse return;
        if (!self.ready or hashOfDraft(last) == self.kept_hash) return;
        save(self.alloc, place, self.lock != null, &self.lock, last, max_bytes, now_ms) catch |err| {
            debug_trace.logf("draft", "event=exit_save_failed bytes={d} err={s}", .{ last.text.len, @errorName(err) });
            return;
        };
        self.kept_hash = hashOfDraft(last);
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
    /// nothing, while a task runs; any failure leaves the saver as it was.
    /// `place` is copied.
    pub fn rebind(self: *DraftSaver, key: u64, place: Place, max_bytes: usize, now_ms: i64) !void {
        if (self.task != null) return error.TaskRunning;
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

    /// The draft read back for the box, once. Caller owns it, from `alloc`.
    pub fn takeOffered(self: *DraftSaver) ?[]u8 {
        const draft = self.takeOfferedDraft() orelse return null;
        agent_mentions.freeRefs(self.alloc, draft.mentions);
        return draft.text;
    }

    /// The draft read back for the box, with its mentions, once. Caller owns
    /// it; free with `OwnedDraft.deinit` and `alloc`.
    pub fn takeOfferedDraft(self: *DraftSaver) ?draft_file.OwnedDraft {
        const draft = self.offered orelse return null;
        self.offered = null;
        return draft;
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
        if (self.offered) |draft| draft.deinit(self.alloc);
        if (self.lock) |*lock| lock.release();
        self.place = null;
        self.offered = null;
        self.lock = null;
    }

    fn startTask(self: *DraftSaver, job: Task.Job, max_bytes: usize, now_ms: i64) !void {
        const task = try Task.create(self.alloc, job, max_bytes, now_ms);
        errdefer task.destroy();
        task.future = try io_mod.getIo().concurrent(Task.run, .{task});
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
                    debug_trace.logf("draft", "event=save_failed bytes={d} err={s}", .{ write.text.len, @errorName(err) });
                    // Another window made this new session's folder first and
                    // keeps it: this one neither shows nor writes it.
                    if (err == error.LockBusy) self.ready = false;
                    // The next change, or the exit, writes again.
                    self.kept_hash = unknown_hash;
                    self.failed_hash = hashOfDraft(.{ .text = write.text, .mentions = write.mentions });
                } else {
                    self.failed_hash = null;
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
                if (task.loaded) |draft| {
                    self.offered = draft;
                    self.kept_hash = hashOfDraft(.{ .text = draft.text, .mentions = draft.mentions });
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
fn readDraft(place: Place) !?[]u8 {
    var dir = (try openPlace(place, .existing)) orelse return null;
    defer dir.close();
    const draft = load(testing.allocator, &dir, test_max_bytes, 0) orelse return null;
    agent_mentions.freeRefs(testing.allocator, draft.mentions);
    return draft.text;
}

/// Writes a draft into a saved session's folder, as an earlier run did.
fn saveForTest(place: Place, text: []const u8) !void {
    var taken: ?io_mod.TimedAdvisoryLock = null;
    try save(testing.allocator, place, true, &taken, .{ .text = text }, test_max_bytes, 0);
}

fn expectDraft(expected: ?[]const u8, place: Place) !void {
    const kept = try readDraft(place);
    defer if (kept) |text| testing.allocator.free(text);
    if (expected) |text| try testing.expectEqualStrings(text, kept orelse return error.TestExpectedDraft) else try testing.expect(kept == null);
}

/// Types `text` and lets the box be still until its write ends.
fn typeAndKeep(saver: *DraftSaver, revision: u64, text: []const u8, now_ms: i64) !void {
    saver.note(revision, text, now_ms);
    try testing.expect(saver.saveDue(now_ms + quiet_ms));
    saver.startSave(text, test_max_bytes, now_ms + quiet_ms);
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

    saver.note(1, "hel", 1_000);
    try testing.expect(!saver.saveDue(1_100));
    try testing.expect(saver.saveDue(1_000 + quiet_ms));
    saver.startSave("hel", test_max_bytes, 1_000 + quiet_ms);
    try testing.expect(saver.task != null);
    saver.flushForExit("hello", test_max_bytes, 2_000);
    try expectDraft("hello", place);

    // The other window's first write finds the folder kept, and it stops.
    other.note(1, "not mine", 2_100);
    other.startSave("not mine", test_max_bytes, 2_100 + quiet_ms);
    settle(&other);
    try testing.expect(!other.ready);
    try expectDraft("hello", place);
    // A window that opens the folder now is refused at once.
    var third: DraftSaver = .{ .alloc = testing.allocator };
    defer third.deinit();
    try third.rebind(1, place, test_max_bytes, 2_200);
    settle(&third);
    try testing.expect(!third.ready and third.offered == null);

    saver.note(2, "", 3_000);
    try testing.expect(saver.saveDue(3_000));
    saver.startSave("", test_max_bytes, 3_000);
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

    saver.note(1, "draft", 1_000);
    try testing.expectEqual(@as(?i32, quiet_ms), saver.wakeMs(1_000));
    try testing.expectEqual(@as(?i32, quiet_ms - 100), saver.wakeMs(1_100));
    try testing.expectEqual(@as(?i32, 0), saver.wakeMs(1_000 + quiet_ms + 50));
    // A clock that went back still wakes no later than one quiet wait.
    try testing.expectEqual(@as(?i32, quiet_ms), saver.wakeMs(500));

    // The draft folder is gone: the write fails once, and the loop does not
    // try it again until the box changes.
    try std.Io.Dir.cwd().deleteTree(io_mod.getIo(), folder);
    saver.startSave("draft", test_max_bytes, 1_000 + quiet_ms);
    try testing.expect(saver.task != null);
    settle(&saver);
    try testing.expectEqual(@as(?i32, null), saver.wakeMs(5_000));
    try testing.expect(!saver.saveDue(5_000));
    saver.note(2, "draft 2", 6_000);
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
    saver.note(1, "draft", 1_000);
    once.fail_index = once.index;
    saver.startSave("draft", test_max_bytes, 1_000 + quiet_ms);
    try testing.expect(once.induced);
    try testing.expect(saver.task == null);
    try testing.expectEqual(@as(?i32, null), saver.wakeMs(1_000 + quiet_ms));
    try testing.expect(!saver.saveDue(9_000));
    saver.note(2, "draft 2", 9_000);
    try testing.expectEqual(@as(?i32, quiet_ms), saver.wakeMs(9_000));
}

test "a kept draft is neither removed nor overwritten before the box takes it" {
    var root = try TestRoot.init();
    defer root.deinit();
    const folder = try root.sessionFolder("session");
    defer testing.allocator.free(folder);
    const place: Place = .{ .folder = folder, .kind = .saved_session };
    try saveForTest(place, "kept words");

    var saver: DraftSaver = .{ .alloc = testing.allocator };
    defer saver.deinit();
    try saver.rebind(1, place, test_max_bytes, 100);
    settle(&saver);
    try testing.expect(saver.offered != null);
    // The box is still empty: nothing is written while the draft waits for it.
    saver.note(1, "", 200);
    try testing.expectEqual(@as(?i32, null), saver.wakeMs(10_000));
    try testing.expect(!saver.saveDue(10_000));
    saver.startSave("", test_max_bytes, 10_000);
    try testing.expect(saver.task == null);
    try expectDraft("kept words", place);

    // The box takes it: it then holds what the file holds.
    const offered = saver.takeOffered().?;
    defer testing.allocator.free(offered);
    saver.note(2, offered, 10_100);
    try testing.expect(!saver.saveDue(20_000));
    saver.flushForExit(offered, test_max_bytes, 20_000);
    try expectDraft("kept words", place);
}

test "subagent mention picked in the box is a change to write, and comes back with the draft" {
    var root = try TestRoot.init();
    defer root.deinit();
    const folder = try root.sessionFolder("session");
    defer testing.allocator.free(folder);
    const place: Place = .{ .folder = folder, .kind = .saved_session };
    const refs = [_]agent_mentions.AgentRef{.{ .child_id = "child-1", .name = "reviewer", .relation = .child, .at = 4 }};

    var saver: DraftSaver = .{ .alloc = testing.allocator };
    defer saver.deinit();
    try saver.rebind(1, place, test_max_bytes, 0);
    settle(&saver);
    // The same text, first typed, then with the mention picked, is two
    // drafts: the pick alone is written.
    saver.note(1, "ask @reviewer", 1_000);
    saver.startSave("ask @reviewer", test_max_bytes, 1_000 + quiet_ms);
    settle(&saver);
    saver.noteDraft(2, .{ .text = "ask @reviewer", .mentions = &refs }, 2_000);
    try testing.expect(saver.saveDue(2_000 + quiet_ms));
    saver.startSaveDraft(.{ .text = "ask @reviewer", .mentions = &refs }, test_max_bytes, 2_000 + quiet_ms);
    settle(&saver);

    // The next window offers it back with its mention.
    var next: DraftSaver = .{ .alloc = testing.allocator };
    defer next.deinit();
    try next.rebind(1, place, test_max_bytes, 3_000);
    settle(&next);
    const kept = next.takeOfferedDraft().?;
    defer kept.deinit(testing.allocator);
    try testing.expectEqualStrings("ask @reviewer", kept.text);
    try testing.expectEqual(@as(usize, 1), kept.mentions.len);
    try testing.expectEqualStrings("child-1", kept.mentions[0].child_id);
    try testing.expectEqual(@as(usize, 4), kept.mentions[0].at);

    // The exit keeps a mention too, and a text-only reader reads the text.
    next.noteDraft(2, .{ .text = kept.text, .mentions = kept.mentions }, 3_100);
    next.flushDraftForExit(.{ .text = "ask @reviewer now", .mentions = &refs }, test_max_bytes, 4_000);
    try expectDraft("ask @reviewer now", place);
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
    const task = try Task.create(testing.allocator, .{ .save = .{ .place = place, .text = "draft", .locked = false } }, test_max_bytes, 0);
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
    try saveForTest(real_place, "secret plan");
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
    try saveForTest(first_place, "never shown");

    var saver: DraftSaver = .{ .alloc = testing.allocator };
    defer saver.deinit();
    try saver.rebind(1, first_place, test_max_bytes, 0);
    settle(&saver);
    try testing.expect(saver.offered != null);
    try saver.rebind(2, .{ .folder = second, .kind = .saved_session }, test_max_bytes, 0);
    settle(&saver);
    try expectDraft("never shown", first_place);
}
