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
    /// Owned: the folder that holds the draft.
    folder: []u8,
    /// Owned: the text to keep, empty to remove the draft.
    text: []u8,
    max_bytes: usize,
    now_ms: i64,
    failure: ?anyerror = null,

    fn run(self: *Task) void {
        defer self.done.store(true, .release);
        save(self.folder, self.text, self.max_bytes, self.now_ms) catch |err| {
            self.failure = err;
        };
    }

    fn destroy(self: *Task) void {
        alloc.free(self.folder);
        alloc.free(self.text);
        alloc.destroy(self);
    }
};

/// Writes `text` as the draft in `folder`, creating the folder private to the
/// owner when it is missing. Empty text removes the draft.
pub fn save(folder: []const u8, text: []const u8, max_bytes: usize, now_ms: i64) !void {
    const io = io_mod.getIo();
    var dir = try openFolder(folder);
    defer dir.close(io);
    try draft_file.store(alloc, io, dir, text, max_bytes, now_ms);
}

/// The draft in `folder`, read on the caller's thread: at launch, before the
/// first frame draws the box. Caller owns the text.
pub fn load(folder: []const u8, max_bytes: usize, now_ms: i64) ?[]u8 {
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

fn openFolder(folder: []const u8) !std.Io.Dir {
    const io = io_mod.getIo();
    return std.Io.Dir.openDirAbsolute(io, folder, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => {
            // `~/.fx/drafts/<hash>` for a new session: `drafts` may be missing
            // too, and each folder made here is the owner's alone.
            const parent_path = std.Io.Dir.path.dirname(folder) orelse return err;
            var parent = try openFolder(parent_path);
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
    /// Whether the draft of `folder` was offered to the box yet.
    restored: bool = false,
    /// What the box held at its last change, and when it changed.
    seen_hash: u64 = empty_hash,
    changed_ms: i64 = 0,
    /// What the draft file holds, as far as this process knows.
    kept_hash: u64 = empty_hash,

    const empty_hash: u64 = 0;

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

    /// Whether a change waits to be written, or a write still runs, so the
    /// loop keeps ticking until it is done.
    pub fn busy(self: *const DraftSaver) bool {
        return self.task != null or self.seen_hash != self.kept_hash;
    }

    /// Takes a finished write, and starts the next once the box has been
    /// still for `quiet_ms`. `text` is borrowed and copied. Never waits on
    /// the disk.
    pub fn poll(self: *DraftSaver, folder: []const u8, text: []const u8, max_bytes: usize, now_ms: i64) void {
        if (self.task) |task| {
            if (!task.done.load(.acquire)) return;
            self.finish(task);
        }
        if (self.seen_hash == self.kept_hash or now_ms - self.changed_ms < quiet_ms) return;
        if (hashOf(text) != self.seen_hash) return;
        self.start(folder, text, max_bytes, now_ms) catch |err| {
            debug_trace.logf("draft", "event=save_not_started bytes={d} err={s}", .{ text.len, @errorName(err) });
        };
    }

    /// The exit's own write: waits for a write that runs, then keeps `text`
    /// on this thread, so the last words typed survive the exit.
    pub fn flushForExit(self: *DraftSaver, folder: []const u8, text: []const u8, max_bytes: usize, now_ms: i64) void {
        if (self.task) |task| self.finish(task);
        if (hashOf(text) == self.kept_hash) return;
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
    /// one. `folder` is copied.
    pub fn bind(self: *DraftSaver, key: u64, folder: []const u8) !void {
        const owned = try alloc.dupe(u8, folder);
        if (self.task) |task| self.finish(task);
        if (self.folder) |old| alloc.free(old);
        self.* = .{ .folder = owned, .bound_key = key };
    }

    /// The box's text is what the draft holds, as after a restore.
    pub fn adopt(self: *DraftSaver, text: []const u8) void {
        self.seen_hash = hashOf(text);
        self.kept_hash = self.seen_hash;
    }

    /// Waits for a write that runs. For the session's close.
    pub fn deinit(self: *DraftSaver) void {
        if (self.task) |task| self.finish(task);
        if (self.folder) |folder| alloc.free(folder);
        self.* = .{};
    }

    fn start(self: *DraftSaver, folder: []const u8, text: []const u8, max_bytes: usize, now_ms: i64) !void {
        const task = try alloc.create(Task);
        errdefer alloc.destroy(task);
        const owned_folder = try alloc.dupe(u8, folder);
        errdefer alloc.free(owned_folder);
        const owned_text = try alloc.dupe(u8, text);
        errdefer alloc.free(owned_text);
        task.* = .{ .folder = owned_folder, .text = owned_text, .max_bytes = max_bytes, .now_ms = now_ms };
        task.future = try io_mod.getIo().concurrent(Task.run, .{task});
        self.task = task;
        self.kept_hash = self.seen_hash;
        debug_trace.logf("draft", "event=save_started bytes={d}", .{text.len});
    }

    fn finish(self: *DraftSaver, task: *Task) void {
        if (task.future) |*future| {
            const finished_wait = input_loop_guard.beginFinishedWait(task.done.load(.acquire));
            future.await(io_mod.getIo());
            finished_wait.end();
        }
        if (task.failure) |err| {
            debug_trace.logf("draft", "event=save_failed bytes={d} err={s}", .{ task.text.len, @errorName(err) });
            // The next change writes again.
            self.kept_hash = 1;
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
