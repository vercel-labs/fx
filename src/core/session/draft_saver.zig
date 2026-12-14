//! Keeps the input box's unsent text in its session's draft file
//! (`draft_file.zig`) without the input path ever waiting on the disk
//! (`RULES.md` R2.1): the loop notes each change, and once the box has been
//! still for `quiet_ms`, a task of its own writes it. One task runs at a
//! time; the loop takes a finished one at its next tick. The exit writes the
//! last text itself, within its budget.

const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const input_loop_guard = @import("../shared/input_loop_guard.zig");
const draft_file = @import("draft_file.zig");

const alloc = std.heap.c_allocator;

/// How long the box stays unchanged before its text is written.
pub const quiet_ms: i64 = 300;

const Task = struct {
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

    const Op = enum { save, open, open_exclusive };

    fn run(self: *Task) void {
        defer self.done.store(true, .release);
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
        if (self.task != null) return task_check_ms;
        if (!self.ready or self.seen_hash == self.kept_hash) return null;
        if (self.failed_hash == self.seen_hash) return null;
        const left = quiet_ms - (now_ms - self.changed_ms);
        return @intCast(std.math.clamp(left, 0, quiet_ms));
    }

    /// Takes a finished write, and starts the next once the box has been
    /// still for `quiet_ms`. `text` is borrowed and copied. Never waits on
    /// the disk.
    pub fn poll(self: *DraftSaver, folder: []const u8, text: []const u8, max_bytes: usize, now_ms: i64) void {
        if (self.task) |task| {
            if (!task.done.load(.acquire)) return;
            self.finish(task);
        }
        if (!self.ready) return;
        if (self.seen_hash == self.kept_hash or now_ms - self.changed_ms < quiet_ms) return;
        if (self.failed_hash == self.seen_hash) return;
        if (hashOf(text) != self.seen_hash) return;
        self.start(folder, text, max_bytes, now_ms) catch |err| {
            debug_trace.logf("draft", "event=save_not_started bytes={d} err={s}", .{ text.len, @errorName(err) });
        };
    }

    /// The exit's own write: waits for a write that runs, then keeps `text`
    /// on this thread, so the last words typed survive the exit.
    pub fn flushForExit(self: *DraftSaver, folder: []const u8, text: []const u8, max_bytes: usize, now_ms: i64) void {
        if (self.task) |task| self.finish(task);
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
    /// `folder` is copied.
    pub fn bind(self: *DraftSaver, key: u64, folder: []const u8, exclusive: bool, max_bytes: usize, now_ms: i64) !void {
        const owned = try alloc.dupe(u8, folder);
        errdefer alloc.free(owned);
        self.deinit();
        self.* = .{ .folder = owned, .bound_key = key };
        try self.startTask(if (exclusive) .open_exclusive else .open, owned, "", max_bytes, now_ms);
    }

    /// The draft read back for the box, once. Caller owns it.
    pub fn takeOffered(self: *DraftSaver) ?[]u8 {
        const text = self.offered orelse return null;
        self.offered = null;
        return text;
    }

    /// Waits for a write that runs. For the session's close.
    pub fn deinit(self: *DraftSaver) void {
        if (self.task) |task| self.finish(task);
        if (self.folder) |folder| alloc.free(folder);
        if (self.offered) |text| alloc.free(text);
        if (self.lock) |*lock| lock.release();
        self.* = .{};
    }

    fn start(self: *DraftSaver, folder: []const u8, text: []const u8, max_bytes: usize, now_ms: i64) !void {
        try self.startTask(.save, folder, text, max_bytes, now_ms);
        self.kept_hash = self.seen_hash;
        debug_trace.logf("draft", "event=save_started bytes={d}", .{text.len});
    }

    fn startTask(self: *DraftSaver, op: Task.Op, folder: []const u8, text: []const u8, max_bytes: usize, now_ms: i64) !void {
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

    fn finish(self: *DraftSaver, task: *Task) void {
        if (task.future) |*future| {
            const finished_wait = input_loop_guard.beginFinishedWait(task.done.load(.acquire));
            future.await(io_mod.getIo());
            finished_wait.end();
        }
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
    saver.flushForExit(folder, "hello", 1024, 2_000);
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
