//! Keeps the input box's unsent text in its session's draft file
//! (`draft_file.zig`) without the input path ever waiting on the disk
//! (`RULES.md` R2.1): the loop notes each change, and once the box has been
//! still for `quiet_ms`, a task of its own writes it. One task runs at a
//! time; the loop takes a finished one at its next tick. The exit writes the
//! last text itself, within its budget.
//!
//! Nothing here waits for a task on the input loop. A new binding, such as
//! the one a session switch makes, retires the task that still runs, and
//! `poll` frees it once it ended; no new task starts on a folder while a
//! retired one still runs there, so an older write never lands after a newer
//! one. The saver's end (`end`) returns the tasks that still run, which the
//! session's end hands off (`session_persistence.zig` `handed_off`).

const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const input_loop_guard = @import("../shared/input_loop_guard.zig");
const draft_file = @import("draft_file.zig");
const hand_off = @import("hand_off.zig");

const alloc = std.heap.c_allocator;

/// How long the box stays unchanged before its text is written.
pub const quiet_ms: i64 = 300;

pub const Task = struct {
    future: ?std.Io.Future(void) = null,
    done: std.atomic.Value(bool) = .init(false),
    op: Op,
    /// Owned: the folder that holds the draft.
    folder: []u8,
    /// Owned: the text to keep, empty to remove the draft (`save`); after
    /// `open`, the draft read back, or empty.
    text: []u8,
    max_bytes: usize,
    now_ms: i64,
    /// After an `open` that asked for it: the folder's lock, held while
    /// this process keeps the folder's draft.
    lock: ?io_mod.TimedAdvisoryLock = null,
    failure: ?anyerror = null,
    /// The next task on the saver's retired list.
    next: ?*Task = null,
    /// Set once the saver's end handed the running task off.
    hand_off: hand_off.HandOff = undefined,

    const Op = enum { save, open, open_exclusive };

    pub const hand_off_ops: hand_off.HandOff.Ops = .{ .ended = handOffEnded, .free = handOffFree };

    fn handOffEnded(link: *hand_off.HandOff) bool {
        const self: *Task = @alignCast(@fieldParentPtr("hand_off", link));
        return self.done.load(.acquire);
    }

    fn handOffFree(link: *hand_off.HandOff) void {
        const self: *Task = @alignCast(@fieldParentPtr("hand_off", link));
        self.awaitEnded();
        self.destroy();
    }

    fn ended(self: *const Task) bool {
        return self.done.load(.acquire);
    }

    /// Every await of the task goes through here: a finished wait on the
    /// input loop once the task set `done`, and one the guard reports while
    /// it runs, which only an end off the loop makes.
    fn awaitEnded(self: *Task) void {
        if (self.future) |*future| {
            const finished_wait = input_loop_guard.beginFinishedWait(self.ended());
            future.await(io_mod.getIo());
            finished_wait.end();
        }
        self.future = null;
    }

    fn run(self: *Task) void {
        // After `done`: wakes a wait for tasks that ended.
        defer hand_off.noteTaskEnded();
        defer self.done.store(true, .release);
        if (comptime builtin.is_test) DraftHold.pause();
        switch (self.op) {
            .save => save(self.folder, self.text, self.max_bytes, self.now_ms) catch |err| {
                self.failure = err;
            },
            .open, .open_exclusive => self.open() catch |err| {
                self.failure = err;
            },
        }
    }

    /// Takes the folder's lock when asked, then reads its draft.
    fn open(self: *Task) !void {
        if (self.op == .open_exclusive) {
            var dir: io_mod.VerifiedDir = .{ .dir = try openFolder(self.folder) };
            defer dir.close();
            self.lock = try io_mod.acquireTimedAdvisoryLock(&dir, lock_name, 0);
        }
        if (load(self.folder, self.max_bytes, self.now_ms)) |text| {
            if (self.text.len > 0) alloc.free(self.text);
            self.text = text;
        }
    }

    fn destroy(self: *Task) void {
        if (self.lock) |*lock| lock.release();
        alloc.free(self.folder);
        if (self.text.len > 0) alloc.free(self.text);
        alloc.destroy(self);
    }
};

/// One process at a time keeps a new session's draft folder: two windows
/// that each start a new session in one workspace share it.
const lock_name = "draft.lock";

/// Writes `text` as the draft in `folder`, creating the folder private to the
/// owner when it is missing. Empty text removes the draft.
pub fn save(folder: []const u8, text: []const u8, max_bytes: usize, now_ms: i64) !void {
    const io = io_mod.getIo();
    var dir = try openFolder(folder);
    defer dir.close(io);
    try draft_file.store(alloc, io, dir, text, max_bytes, now_ms);
}

/// The draft in `folder`, read on a folder's open task. Caller owns the text.
fn load(folder: []const u8, max_bytes: usize, now_ms: i64) ?[]u8 {
    const io = io_mod.getIo();
    var dir = std.Io.Dir.openDirAbsolute(io, folder, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    const loaded = draft_file.load(alloc, io, dir, max_bytes, now_ms) catch |err| {
        debug_trace.logf("draft", "event=load_failed err={s}", .{@errorName(err)});
        return null;
    };
    switch (loaded) {
        .text => |text| {
            debug_trace.logf("draft", "event=loaded bytes={d}", .{text.len});
            return text;
        },
        .none => return null,
        .expired, .refused => {
            debug_trace.logf("draft", "event=load_dropped reason={s}", .{@tagName(loaded)});
            return null;
        },
    }
}

/// Folders this module may create above a draft: `drafts` and its child,
/// never the profile's own root, which fx makes elsewhere.
const created_levels: u8 = 2;

fn openFolder(folder: []const u8) !std.Io.Dir {
    return openFolderCreating(folder, created_levels);
}

fn openFolderCreating(folder: []const u8, levels: u8) !std.Io.Dir {
    const io = io_mod.getIo();
    return std.Io.Dir.openDirAbsolute(io, folder, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => {
            if (levels == 0) return err;
            // `~/.fx/drafts/<hash>` for a new session: `drafts` may be missing
            // too, and each folder made here is the owner's alone.
            const parent_path = std.Io.Dir.path.dirname(folder) orelse return err;
            var parent = try openFolderCreating(parent_path, levels - 1);
            defer parent.close(io);
            const verified = try io_mod.openOrCreateVerifiedPrivateDirFromDir(parent, std.Io.Dir.path.basename(folder));
            return verified.dir;
        },
        else => err,
    };
}

pub const DraftSaver = struct {
    task: ?*Task = null,
    /// Tasks a new binding retired while they still ran, linked by `next`.
    /// `poll` frees each once it ended.
    retired: ?*Task = null,
    /// The bound folder's open, which waits for a retired task that still
    /// runs there: whether it takes the folder's lock.
    open_pending: ?bool = null,
    /// Owned: the folder of the session the box belongs to, once known.
    folder: ?[]u8 = null,
    /// Which session and state `folder` is for (`bind`).
    bound_key: u64 = 0,
    /// Whether the folder's open task finished, so this process may write.
    ready: bool = false,
    /// Owned: the draft read back, until the box takes it (`takeOffered`).
    offered: ?[]u8 = null,
    /// The folder's lock, for a folder that needs one.
    lock: ?io_mod.TimedAdvisoryLock = null,
    /// What the box held at its last change, and when it changed.
    seen_hash: u64 = empty_hash,
    changed_ms: i64 = 0,
    /// What the draft file holds, as far as this process knows.
    kept_hash: u64 = empty_hash,
    /// The text whose write failed, so it is tried again only after the next
    /// change or at the exit, not on every tick.
    failed_hash: ?u64 = null,

    const empty_hash: u64 = 0;
    /// How often the loop looks at a write that runs.
    const task_check_ms: i32 = 8;

    fn hashOf(text: []const u8) u64 {
        if (text.len == 0) return empty_hash;
        return std.hash.Wyhash.hash(1, text) | 1;
    }

    /// Notes what the box holds now. Cheap: the input path calls it.
    pub fn note(self: *DraftSaver, text: []const u8, now_ms: i64) void {
        const hash = hashOf(text);
        if (hash == self.seen_hash) return;
        self.seen_hash = hash;
        // A sent or cleared box removes the draft at once, so a crash right
        // after a send never brings the sent text back into the box.
        self.changed_ms = if (hash == empty_hash) now_ms - quiet_ms else now_ms;
    }

    /// Milliseconds until `poll` has work, or null when it has none, so an
    /// idle loop wakes to write the draft soon after the last key.
    pub fn wakeMs(self: *const DraftSaver, now_ms: i64) ?i32 {
        if (self.task != null or self.retired != null or self.open_pending != null) return task_check_ms;
        if (!self.ready or self.seen_hash == self.kept_hash) return null;
        if (self.failed_hash == self.seen_hash) return null;
        const left = quiet_ms - (now_ms - self.changed_ms);
        return @intCast(std.math.clamp(left, 0, quiet_ms));
    }

    /// Takes a finished write, and starts the next once the box has been
    /// still for `quiet_ms`. `text` is borrowed and copied. Never waits on
    /// the disk.
    pub fn poll(self: *DraftSaver, folder: []const u8, text: []const u8, max_bytes: usize, now_ms: i64) void {
        self.reapRetired();
        if (self.task) |task| {
            if (!task.ended()) return;
            self.finish(task);
        }
        if (self.open_pending) |exclusive| {
            if (self.folderBusy(folder)) return;
            self.open_pending = null;
            self.startTask(if (exclusive) .open_exclusive else .open, folder, "", max_bytes, now_ms) catch |err| {
                debug_trace.logf("draft", "event=open_not_started err={s}", .{@errorName(err)});
            };
            return;
        }
        if (!self.ready) return;
        if (self.seen_hash == self.kept_hash or now_ms - self.changed_ms < quiet_ms) return;
        if (self.failed_hash == self.seen_hash) return;
        if (hashOf(text) != self.seen_hash) return;
        // An older write to this folder still runs: this one waits for it.
        if (self.folderBusy(folder)) return;
        self.start(folder, text, max_bytes, now_ms) catch |err| {
            debug_trace.logf("draft", "event=save_not_started bytes={d} err={s}", .{ text.len, @errorName(err) });
        };
    }

    /// The exit's own write: waits for the writes that run until
    /// `deadline_ms` on the awake clock, or with no limit when null, then
    /// keeps `text` on this thread, so the last words typed survive the
    /// exit. A write that still runs at the deadline keeps the file, and the
    /// exit leaves it to the process's end. Never on the input loop.
    pub fn flushForExit(self: *DraftSaver, folder: []const u8, text: []const u8, max_bytes: usize, now_ms: i64, deadline_ms: ?i64) void {
        if (!self.waitTasksUntil(deadline_ms)) {
            debug_trace.logf("draft", "event=exit_save_skipped reason=write_running bytes={d}", .{text.len});
            return;
        }
        if (self.task) |task| self.finish(task);
        self.reapRetired();
        if (!self.ready or hashOf(text) == self.kept_hash) return;
        save(folder, text, max_bytes, now_ms) catch |err| {
            debug_trace.logf("draft", "event=exit_save_failed bytes={d} err={s}", .{ text.len, @errorName(err) });
            return;
        };
        self.kept_hash = hashOf(text);
    }

    /// Whether the box now belongs to another session, or the same session
    /// moved to its own folder, so the caller binds the new folder.
    pub fn bindsAnother(self: *const DraftSaver, key: u64) bool {
        return self.folder == null or self.bound_key != key;
    }

    /// Serves `folder` from now on, after the write that runs for the old
    /// one, and starts its open task: the lock when `exclusive`, then the
    /// draft it holds. Nothing is written until that task is done.
    /// `folder` is copied. On an error the saver serves no folder, so the
    /// caller's next look binds again (`bindsAnother`).
    pub fn bind(self: *DraftSaver, key: u64, folder: []const u8, exclusive: bool, max_bytes: usize, now_ms: i64) !void {
        const owned = try alloc.dupe(u8, folder);
        errdefer alloc.free(owned);
        self.endBinding();
        self.folder = owned;
        self.bound_key = key;
        // A retired task still runs in this folder: the open waits for it (`poll`).
        if (self.folderBusy(owned)) {
            self.open_pending = exclusive;
            return;
        }
        self.startTask(if (exclusive) .open_exclusive else .open, owned, "", max_bytes, now_ms) catch |err| {
            // The errdefer frees `owned`: the saver must not name it.
            self.folder = null;
            return err;
        };
    }

    /// The draft read back for the box, once. Caller owns it.
    pub fn takeOffered(self: *DraftSaver) ?[]u8 {
        const text = self.offered orelse return null;
        self.offered = null;
        return text;
    }

    /// The saver's end, such as an agent's close on the input loop, which
    /// never waits (R2.1): frees the tasks that ended, lets the folder's
    /// lock go unless a write that still runs keeps it, and returns the
    /// tasks that still run, linked by `next`, for the caller to hand off.
    pub fn end(self: *DraftSaver) ?*Task {
        self.endBinding();
        self.reapRetired();
        const left = self.retired;
        self.* = .{};
        return left;
    }

    /// `end`, then awaits every task left. Off the input loop only, such as
    /// a test's end.
    pub fn deinit(self: *DraftSaver) void {
        var left = self.end();
        while (left) |task| {
            left = task.next;
            task.awaitEnded();
            task.destroy();
        }
    }

    /// Ends the current binding without waiting: the task that still runs
    /// goes on `retired`, and a save keeps the folder's lock until it ended,
    /// so another window cannot take the folder while this one's write
    /// still lands. `retired` stays.
    fn endBinding(self: *DraftSaver) void {
        var lock = self.lock;
        self.lock = null;
        if (self.task) |task| {
            self.task = null;
            if (task.ended()) {
                task.awaitEnded();
                task.destroy();
            } else {
                if (task.op == .save and task.lock == null) {
                    task.lock = lock;
                    lock = null;
                }
                debug_trace.logf("draft", "event=task_retired op={t}", .{task.op});
                task.next = self.retired;
                self.retired = task;
            }
        }
        if (lock) |*held| held.release();
        if (self.folder) |folder| alloc.free(folder);
        if (self.offered) |text| alloc.free(text);
        const retired = self.retired;
        self.* = .{ .retired = retired };
    }

    /// Frees each retired task that ended. Each await finds its task done.
    fn reapRetired(self: *DraftSaver) void {
        var link = &self.retired;
        while (link.*) |task| {
            if (!task.ended()) {
                link = &task.next;
                continue;
            }
            link.* = task.next;
            task.awaitEnded();
            task.destroy();
        }
    }

    /// Whether a retired task still runs in `folder`.
    fn folderBusy(self: *const DraftSaver, folder: []const u8) bool {
        var curr = self.retired;
        while (curr) |task| : (curr = task.next) {
            if (!task.ended() and std.mem.eql(u8, task.folder, folder)) return true;
        }
        return false;
    }

    /// Whether every task, the current one and the retired ones, ended
    /// before `deadline_ms` on the awake clock, or with no limit when null.
    fn waitTasksUntil(self: *const DraftSaver, deadline_ms: ?i64) bool {
        const io = io_mod.getIo();
        while (true) {
            const seen = hand_off.tasks_ended.load(.seq_cst);
            if (self.allEnded()) return true;
            const timeout: std.Io.Timeout = if (deadline_ms) |deadline| timeout: {
                const left_ms = deadline - io_mod.awakeMilliTimestamp();
                if (left_ms <= 0) return false;
                break :timeout .{ .duration = .{ .raw = .fromMilliseconds(left_ms), .clock = .awake } };
            } else .none;
            io.futexWaitTimeout(u32, &hand_off.tasks_ended.raw, seen, timeout) catch |err| switch (err) {
                // The loop looks at the tasks again either way.
                error.Canceled => {},
            };
        }
    }

    fn allEnded(self: *const DraftSaver) bool {
        if (self.task) |task| if (!task.ended()) return false;
        var curr = self.retired;
        while (curr) |task| : (curr = task.next) {
            if (!task.ended()) return false;
        }
        return true;
    }

    fn start(self: *DraftSaver, folder: []const u8, text: []const u8, max_bytes: usize, now_ms: i64) !void {
        try self.startTask(.save, folder, text, max_bytes, now_ms);
        self.kept_hash = self.seen_hash;
        debug_trace.logf("draft", "event=save_started bytes={d}", .{text.len});
    }

    fn startTask(self: *DraftSaver, op: Task.Op, folder: []const u8, text: []const u8, max_bytes: usize, now_ms: i64) !void {
        if (comptime builtin.is_test) if (fail_next_start_for_test) {
            fail_next_start_for_test = false;
            return error.TestStartFailed;
        };
        const task = try alloc.create(Task);
        errdefer alloc.destroy(task);
        const owned_folder = try alloc.dupe(u8, folder);
        errdefer alloc.free(owned_folder);
        const owned_text = try alloc.dupe(u8, text);
        errdefer alloc.free(owned_text);
        task.* = .{ .op = op, .folder = owned_folder, .text = owned_text, .max_bytes = max_bytes, .now_ms = now_ms };
        task.future = try io_mod.getIo().concurrent(Task.run, .{task});
        self.task = task;
    }

    /// Takes the current task's result once it ended (`poll`), or after the
    /// exit's wait for it (`flushForExit`).
    fn finish(self: *DraftSaver, task: *Task) void {
        task.awaitEnded();
        switch (task.op) {
            .save => if (task.failure) |err| {
                debug_trace.logf("draft", "event=save_failed bytes={d} err={s}", .{ task.text.len, @errorName(err) });
                // The next change, or the exit, writes again.
                self.kept_hash = 1;
                self.failed_hash = hashOf(task.text);
            } else {
                self.failed_hash = null;
            },
            .open, .open_exclusive => if (task.failure) |err| {
                // Another window keeps this folder's draft, or it cannot be
                // opened: this one neither shows nor writes it.
                debug_trace.logf("draft", "event=open_failed err={s}", .{@errorName(err)});
            } else {
                self.ready = true;
                self.lock = task.lock;
                task.lock = null;
                if (task.text.len > 0) {
                    self.offered = task.text;
                    self.kept_hash = hashOf(task.text);
                    task.text = &.{};
                }
            },
        }
        task.destroy();
        self.task = null;
    }
};

test "a change is written only after the box is still, and a send removes the draft" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(root);
    const folder = try std.Io.Dir.path.join(std.testing.allocator, &.{ root, "session" });
    defer std.testing.allocator.free(folder);

    var saver: DraftSaver = .{};
    defer saver.deinit();
    try saver.bind(1, folder, true, 1024, 900);
    // A second process may not keep the same new-session folder.
    var other: DraftSaver = .{};
    defer other.deinit();
    try other.bind(1, folder, true, 1024, 900);
    if (saver.task) |task| saver.finish(task);
    if (other.task) |task| other.finish(task);
    try std.testing.expect(saver.ready != other.ready);
    if (other.ready) std.mem.swap(DraftSaver, &saver, &other);
    other.note("not mine", 950);
    other.poll(folder, "not mine", 1024, 950 + quiet_ms);
    try std.testing.expect(other.task == null);
    saver.note("hel", 1_000);
    saver.poll(folder, "hel", 1024, 1_100);
    try std.testing.expect(saver.task == null);
    saver.poll(folder, "hel", 1024, 1_000 + quiet_ms);
    try std.testing.expect(saver.task != null);
    saver.flushForExit(folder, "hello", 1024, 2_000, null);
    const kept = load(folder, 1024, 2_100).?;
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("hello", kept);

    saver.note("", 3_000);
    saver.poll(folder, "", 1024, 3_000);
    if (saver.task) |task| saver.finish(task);
    try std.testing.expect(load(folder, 1024, 3_100) == null);
}

test "the loop wakes when the box has been still long enough, and a failed write waits for the next change" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(root);
    const folder = try std.Io.Dir.path.join(std.testing.allocator, &.{ root, "session" });
    defer std.testing.allocator.free(folder);

    var saver: DraftSaver = .{};
    defer saver.deinit();
    try std.testing.expectEqual(@as(?i32, null), saver.wakeMs(0));
    try saver.bind(1, folder, false, 1024, 0);
    try std.testing.expectEqual(@as(?i32, DraftSaver.task_check_ms), saver.wakeMs(0));
    if (saver.task) |task| saver.finish(task);
    try std.testing.expectEqual(@as(?i32, null), saver.wakeMs(10));

    saver.note("draft", 1_000);
    try std.testing.expectEqual(@as(?i32, quiet_ms), saver.wakeMs(1_000));
    try std.testing.expectEqual(@as(?i32, quiet_ms - 100), saver.wakeMs(1_100));
    try std.testing.expectEqual(@as(?i32, 0), saver.wakeMs(1_000 + quiet_ms + 50));
    // A clock that went back still wakes no later than one quiet wait.
    try std.testing.expectEqual(@as(?i32, quiet_ms), saver.wakeMs(500));

    // The draft folder cannot be written: the write fails once, and the loop
    // does not try it again until the box changes.
    try std.Io.Dir.cwd().deleteTree(io_mod.getIo(), folder);
    try std.Io.Dir.cwd().writeFile(io_mod.getIo(), .{ .sub_path = folder, .data = "not a folder" });
    saver.poll(folder, "draft", 1024, 1_000 + quiet_ms);
    try std.testing.expect(saver.task != null);
    if (saver.task) |task| saver.finish(task);
    try std.testing.expectEqual(@as(?i32, null), saver.wakeMs(5_000));
    saver.poll(folder, "draft", 1024, 5_000);
    try std.testing.expect(saver.task == null);
    saver.note("draft 2", 6_000);
    try std.testing.expectEqual(@as(?i32, quiet_ms), saver.wakeMs(6_000));
}

/// Test-only: the next `startTask` fails before it allocates, as an
/// allocation or `io.concurrent` can.
var fail_next_start_for_test = false;

/// Test-only: holds the next draft task at its start until the test lets it
/// go, or until 10 s passed, so a test that fails does not hang.
const DraftHold = struct {
    var armed: std.atomic.Value(bool) = .init(false);
    /// 1 while the held task is inside.
    var inside: std.atomic.Value(u32) = .init(0);
    var gate: std.atomic.Value(u32) = .init(0);

    fn arm() void {
        inside.store(0, .seq_cst);
        gate.store(0, .seq_cst);
        armed.store(true, .seq_cst);
    }

    fn pause() void {
        if (!armed.swap(false, .seq_cst)) return;
        const io = io_mod.getIo();
        inside.store(1, .seq_cst);
        io.futexWake(u32, &inside.raw, std.math.maxInt(u32));
        const until = io_mod.awakeMilliTimestamp() + 10_000;
        while (gate.load(.seq_cst) == 0) {
            const left_ms = until - io_mod.awakeMilliTimestamp();
            if (left_ms <= 0) break;
            io.futexWaitTimeout(u32, &gate.raw, 0, .{ .duration = .{ .raw = .fromMilliseconds(left_ms), .clock = .awake } }) catch |err| switch (err) {
                // The loop looks at the gate again either way.
                error.Canceled => {},
            };
        }
        inside.store(0, .seq_cst);
    }

    fn waitInside() void {
        const io = io_mod.getIo();
        while (inside.load(.seq_cst) == 0) {
            io.futexWaitTimeout(u32, &inside.raw, 0, .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } }) catch |err| switch (err) {
                // The loop looks again either way.
                error.Canceled => {},
            };
        }
    }

    fn letGo() void {
        armed.store(false, .seq_cst);
        gate.store(1, .seq_cst);
        io_mod.getIo().futexWake(u32, &gate.raw, std.math.maxInt(u32));
    }
};

/// Test-only: polls `saver` until it holds no task, current or retired, each
/// look after a task's end, or until 10 s passed.
fn pollUntilIdle(saver: *DraftSaver, folder: []const u8, text: []const u8, now_ms: i64) !void {
    const io = io_mod.getIo();
    const until = io_mod.awakeMilliTimestamp() + 10_000;
    while (true) {
        const seen = hand_off.tasks_ended.load(.seq_cst);
        saver.poll(folder, text, 1024, now_ms);
        if (saver.task == null and saver.retired == null and saver.open_pending == null) return;
        const left_ms = until - io_mod.awakeMilliTimestamp();
        if (left_ms <= 0) return error.TestDraftTasksNeverEnded;
        io.futexWaitTimeout(u32, &hand_off.tasks_ended.raw, seen, .{ .duration = .{ .raw = .fromMilliseconds(left_ms), .clock = .awake } }) catch |err| switch (err) {
            // The loop looks again either way.
            error.Canceled => {},
        };
    }
}

/// Test-only: polls `saver` until it holds no current task, each look after
/// a task's end, or until 10 s passed: what is left waits for a retired
/// task, or there is nothing to do.
fn pollUntilSettled(saver: *DraftSaver, folder: []const u8, text: []const u8, now_ms: i64) !void {
    const io = io_mod.getIo();
    const until = io_mod.awakeMilliTimestamp() + 10_000;
    while (true) {
        const seen = hand_off.tasks_ended.load(.seq_cst);
        saver.poll(folder, text, 1024, now_ms);
        if (saver.task == null) return;
        const left_ms = until - io_mod.awakeMilliTimestamp();
        if (left_ms <= 0) return error.TestDraftTaskNeverEnded;
        io.futexWaitTimeout(u32, &hand_off.tasks_ended.raw, seen, .{ .duration = .{ .raw = .fromMilliseconds(left_ms), .clock = .awake } }) catch |err| switch (err) {
            // The loop looks again either way.
            error.Canceled => {},
        };
    }
}

const TestFolders = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    fn init(self: *TestFolders) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.root = try io_mod.dirRealpathAlloc(std.testing.allocator, self.tmp.dir, ".");
    }

    fn path(self: *TestFolders, name: []const u8) ![]u8 {
        return std.Io.Dir.path.join(std.testing.allocator, &.{ self.root, name });
    }

    fn deinit(self: *TestFolders) void {
        std.testing.allocator.free(self.root);
        self.tmp.cleanup();
    }
};

test "a new binding while the draft's write runs retires the write without waiting, and poll frees it once it ended" {
    var folders: TestFolders = undefined;
    try folders.init();
    defer folders.deinit();
    const folder = try folders.path("session");
    defer std.testing.allocator.free(folder);
    const next_folder = try folders.path("next");
    defer std.testing.allocator.free(next_folder);

    var saver: DraftSaver = .{};
    defer saver.deinit();
    defer DraftHold.letGo();
    try saver.bind(1, folder, false, 1024, 0);
    if (saver.task) |task| saver.finish(task);
    // The box was still long enough: its write starts, and the disk holds it.
    saver.note("typed text", 1_000);
    DraftHold.arm();
    saver.poll(folder, "typed text", 1024, 1_000 + quiet_ms);
    try std.testing.expect(saver.task != null);
    DraftHold.waitInside();

    // `collectDraft` on the input loop: the session's key changed (`/new`, a
    // resume, a switch, or a new session's first save), so it binds anew.
    const reports = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    const bound = saver.bind(2, next_folder, false, 1024, 2_000);
    input_loop_guard.leave();
    try bound;
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expectEqual(@as(u32, 1), DraftHold.inside.load(.seq_cst));
    try std.testing.expect(saver.retired != null);

    // Once the write ended, the loop's poll frees it, with no wait the guard counts.
    DraftHold.letGo();
    input_loop_guard.enter();
    const idle = pollUntilIdle(&saver, next_folder, "", 2_000);
    input_loop_guard.leave();
    try idle;
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    const kept = load(folder, 1024, 3_000) orelse return error.TestOldDraftMissing;
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("typed text", kept);
}

test "a newer write to a folder waits for an older one that still runs there, so the older never lands last" {
    var folders: TestFolders = undefined;
    try folders.init();
    defer folders.deinit();
    const folder = try folders.path("session");
    defer std.testing.allocator.free(folder);

    var saver: DraftSaver = .{};
    defer saver.deinit();
    defer DraftHold.letGo();
    try saver.bind(1, folder, false, 1024, 0);
    if (saver.task) |task| saver.finish(task);
    // The older write is held on the disk.
    saver.note("older", 1_000);
    DraftHold.arm();
    saver.poll(folder, "older", 1024, 1_000 + quiet_ms);
    DraftHold.waitInside();

    // The binding changes but names the same folder, and the box changes.
    // The loop polls for as long as it has work while the older write is
    // held: the open and the newer write must wait for it.
    try saver.bind(2, folder, false, 1024, 2_000);
    saver.note("newer", 2_000);
    try pollUntilSettled(&saver, folder, "newer", 2_000 + quiet_ms);
    try std.testing.expectEqual(@as(u32, 1), DraftHold.inside.load(.seq_cst));

    // Once the older write ended, the open and then the newer write run.
    DraftHold.letGo();
    try pollUntilIdle(&saver, folder, "newer", 2_000 + quiet_ms);
    const kept = load(folder, 1024, 4_000) orelse return error.TestDraftMissing;
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("newer", kept);
}

test "the exit's flush waits for a write that still runs only until its deadline" {
    var folders: TestFolders = undefined;
    try folders.init();
    defer folders.deinit();
    const folder = try folders.path("session");
    defer std.testing.allocator.free(folder);

    var saver: DraftSaver = .{};
    defer saver.deinit();
    defer DraftHold.letGo();
    try saver.bind(1, folder, false, 1024, 0);
    if (saver.task) |task| saver.finish(task);
    saver.note("held", 1_000);
    DraftHold.arm();
    saver.poll(folder, "held", 1024, 1_000 + quiet_ms);
    DraftHold.waitInside();

    // The exit's handover is near: the flush gives up at it, with the write still held.
    const began = io_mod.awakeMilliTimestamp();
    saver.flushForExit(folder, "last words", 1024, 2_000, began + 50);
    try std.testing.expect(io_mod.awakeMilliTimestamp() - began < 5_000);
    try std.testing.expectEqual(@as(u32, 1), DraftHold.inside.load(.seq_cst));
    try std.testing.expect(saver.task != null);
}

/// Test-only, for tests in other files: holds the next draft task at its
/// start (`DraftHold`).
pub fn holdNextTaskForTest() void {
    if (comptime !builtin.is_test) @compileError("holdNextTaskForTest is test-only");
    DraftHold.arm();
}

pub fn waitHeldTaskForTest() void {
    if (comptime !builtin.is_test) @compileError("waitHeldTaskForTest is test-only");
    DraftHold.waitInside();
}

pub fn heldTaskInsideForTest() bool {
    if (comptime !builtin.is_test) @compileError("heldTaskInsideForTest is test-only");
    return DraftHold.inside.load(.seq_cst) == 1;
}

pub fn letHeldTaskGoForTest() void {
    if (comptime !builtin.is_test) @compileError("letHeldTaskGoForTest is test-only");
    DraftHold.letGo();
}

test "a retired write keeps the folder's lock until it ended, so another window cannot take the folder meanwhile" {
    var folders: TestFolders = undefined;
    try folders.init();
    defer folders.deinit();
    const folder = try folders.path("workspace");
    defer std.testing.allocator.free(folder);
    const next_folder = try folders.path("session");
    defer std.testing.allocator.free(next_folder);

    var saver: DraftSaver = .{};
    defer saver.deinit();
    defer DraftHold.letGo();
    // A new session's draft, in the workspace's folder, which one window at a time keeps.
    try saver.bind(1, folder, true, 1024, 0);
    if (saver.task) |task| saver.finish(task);
    try std.testing.expect(saver.ready);
    saver.note("typed text", 1_000);
    DraftHold.arm();
    saver.poll(folder, "typed text", 1024, 1_000 + quiet_ms);
    DraftHold.waitInside();
    // The session's first save moves its draft to the session's own folder.
    try saver.bind(2, next_folder, false, 1024, 2_000);
    try std.testing.expect(saver.retired != null);

    // Another window that starts a new session in this workspace cannot
    // take the folder while the retired write still lands in it.
    var other: DraftSaver = .{};
    defer other.deinit();
    try other.bind(1, folder, true, 1024, 0);
    if (other.task) |task| {
        task.awaitEnded();
        try std.testing.expectEqual(@as(?anyerror, error.LockBusy), task.failure);
        other.finish(task);
    }
    try std.testing.expect(!other.ready);

    // Once the write ended and the loop freed it, the folder is free.
    DraftHold.letGo();
    try pollUntilIdle(&saver, next_folder, "", 2_000);
    try other.bind(1, folder, true, 1024, 3_000);
    if (other.task) |task| other.finish(task);
    try std.testing.expect(other.ready);
}

test "a bind whose open cannot start leaves the saver serving no folder, and the next bind starts over" {
    var folders: TestFolders = undefined;
    try folders.init();
    defer folders.deinit();
    const folder = try folders.path("session");
    defer std.testing.allocator.free(folder);
    const next_folder = try folders.path("next");
    defer std.testing.allocator.free(next_folder);

    var saver: DraftSaver = .{};
    defer saver.deinit();
    try saver.bind(1, folder, false, 1024, 0);
    if (saver.task) |task| saver.finish(task);

    fail_next_start_for_test = true;
    defer fail_next_start_for_test = false;
    try std.testing.expectError(error.TestStartFailed, saver.bind(2, next_folder, false, 1024, 1_000));
    try std.testing.expect(saver.folder == null);
    try std.testing.expect(saver.bindsAnother(2));

    // The loop's next look binds again; nothing names the freed copy.
    try saver.bind(2, next_folder, false, 1024, 2_000);
    if (saver.task) |task| saver.finish(task);
    try std.testing.expect(saver.ready);
    try std.testing.expectEqualStrings(next_folder, saver.folder.?);
}
