const std = @import("std");
const collections = @import("../shared/collections.zig");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");

const Allocator = std.mem.Allocator;

pub const OperationKind = enum {
    write,
    edit,
};

pub const FileOperation = struct {
    kind: OperationKind,
    path: []u8,
    previous_content: ?[]u8,
    timestamp_ms: i64,
};

pub const UndoResult = union(enum) {
    restored: []const u8,
    deleted: []const u8,
    /// The operation was consumed but could not be reversed, either because its
    /// preimage was never captured or because restoring it failed. Undo must not
    /// guess, and must not report this as a restore.
    unavailable: []const u8,
    empty,
};

pub const ChangeTracker = struct {
    stack: collections.List(FileOperation) = .empty,
    /// The paths of the edits a resumed session made before this run, oldest
    /// first. `/undo` cannot reverse them, but the `@` picker lists them.
    resumed_paths: collections.List([]u8) = .empty,
    /// The worker thread pushes while the main thread reads the paths for the
    /// `@` picker, so every change to `stack` or `resumed_paths` and that read
    /// hold it.
    mutex: std.Io.Mutex = .init,

    pub const max_stack_size: usize = 100;
    /// How many paths `lockPaths` can list: the resumed ones, then the stack.
    pub const max_listed_paths: usize = 2 * max_stack_size;

    pub fn deinit(self: *ChangeTracker, alloc: Allocator) void {
        for (self.stack.items) |op| freeOperation(alloc, op);
        self.stack.deinit(alloc);
        for (self.resumed_paths.items) |path| alloc.free(path);
        self.resumed_paths.deinit(alloc);
    }

    pub fn clear(self: *ChangeTracker, alloc: Allocator) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.stack.items) |op| freeOperation(alloc, op);
        self.stack.clearRetainingCapacity();
        for (self.resumed_paths.items) |path| alloc.free(path);
        self.resumed_paths.clearRetainingCapacity();
    }

    /// Keeps a copy of `path`, an edit the resumed session made before this
    /// run. Only the newest `max_stack_size` are kept.
    pub fn recordResumedEdit(self: *ChangeTracker, alloc: Allocator, path: []const u8) Allocator.Error!void {
        const owned = try alloc.dupe(u8, path);
        errdefer alloc.free(owned);
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.resumed_paths.items.len == max_stack_size) alloc.free(self.resumed_paths.orderedRemove(0));
        try self.resumed_paths.append(alloc, owned);
    }

    pub fn pushOperation(self: *ChangeTracker, alloc: Allocator, op: FileOperation) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.stack.items.len >= max_stack_size) {
            freeOperation(alloc, self.stack.items[0]);
            _ = self.stack.orderedRemove(0);
        }
        try self.stack.append(alloc, op);
    }

    /// Moves the resumed paths of `from`, which no other thread uses, to the
    /// end of this tracker's, keeping the newest `max_stack_size`.
    pub fn adoptResumedPaths(self: *ChangeTracker, alloc: Allocator, from: *ChangeTracker) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (from.resumed_paths.items) |path| {
            if (self.resumed_paths.items.len == max_stack_size) alloc.free(self.resumed_paths.orderedRemove(0));
            // A path that cannot be kept is dropped: the picker then lists
            // that file in its usual place.
            self.resumed_paths.append(alloc, path) catch alloc.free(path);
        }
        from.resumed_paths.clearRetainingCapacity();
    }

    /// Writes the paths of the resumed edits, then the absolute paths of the
    /// tracked ones, oldest first, to `out`, and keeps the tracker locked so
    /// they stay valid until `unlockPaths`.
    pub fn lockPaths(self: *ChangeTracker, out: *[max_listed_paths][]const u8) []const []const u8 {
        self.mutex.lockUncancelable(io_mod.getIo());
        const resumed_count = self.resumed_paths.items.len;
        for (self.resumed_paths.items, out[0..resumed_count]) |resumed, *path| path.* = resumed;
        for (self.stack.items, out[resumed_count..][0..self.stack.items.len]) |op, *path| path.* = op.path;
        return out[0 .. resumed_count + self.stack.items.len];
    }

    pub fn unlockPaths(self: *ChangeTracker) void {
        self.mutex.unlock(io_mod.getIo());
    }

    fn popLast(self: *ChangeTracker) ?FileOperation {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.stack.items.len == 0) return null;
        return self.stack.swapRemove(self.stack.items.len - 1);
    }

    pub fn undoLast(self: *ChangeTracker, alloc: Allocator) UndoResult {
        const op = self.popLast() orelse return .empty;

        switch (op.kind) {
            .write, .edit => {
                if (op.previous_content) |content| {
                    defer alloc.free(content);
                    restoreContent(alloc, op.path, content) catch |err| {
                        traceUnavailable(op, "restore_content", err);
                        return .{ .unavailable = op.path };
                    };
                    return .{ .restored = op.path };
                }

                std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), op.path) catch |err| {
                    // An already-absent file has reached the requested state. Every
                    // other failure leaves the file's state uncertain and must not
                    // be reported as a successful deletion.
                    if (err != error.FileNotFound) {
                        traceUnavailable(op, "delete_created", err);
                        return .{ .unavailable = op.path };
                    }
                };
                return .{ .deleted = op.path };
            },
        }
    }

    /// Restores `content` at `absolute_path` without destroying what is already there
    /// until the replacement is durable. A failed restore leaves the current file
    /// untouched and is reported to the caller rather than swallowed.
    ///
    /// There is no in-place fallback for a file whose directory denies writes. Such a
    /// file cannot be replaced atomically, and writing the preimage over it directly
    /// would leave a half-replaced file behind on any mid-write failure, which is the
    /// damage undo exists to avoid. The caller reports the refusal instead.
    fn restoreContent(alloc: Allocator, absolute_path: []const u8, content: []const u8) !void {
        try io_mod.writeFileAtomic(alloc, absolute_path, content);
    }

    fn freeOperation(alloc: Allocator, op: FileOperation) void {
        alloc.free(op.path);
        if (op.previous_content) |content| alloc.free(content);
    }
};

fn traceUnavailable(
    op: FileOperation,
    stage: []const u8,
    err: anyerror,
) void {
    if (!debug_trace.isScopeEnabled("undo")) return;
    var path_buf: [256]u8 = undefined;
    const path = debug_trace.terminalPreview(path_buf[0..], op.path);
    debug_trace.eventf(
        "undo",
        "undo_unavailable",
        .{},
        "kind={s} path={s} stage={s} error={s}",
        .{ @tagName(op.kind), path, stage, @errorName(err) },
    );
}

fn tmpPath(alloc: Allocator, dir: std.Io.Dir, name: []const u8) ![]u8 {
    const root = try io_mod.dirRealpathAlloc(alloc, dir, "");
    defer alloc.free(root);
    return std.Io.Dir.path.join(alloc, &.{ root, name });
}

fn writeAbsolute(path: []const u8, content: []const u8) !void {
    var file = try std.Io.Dir.createFileAbsolute(io_mod.getIo(), path, .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), content);
}

fn readAbsolute(alloc: Allocator, path: []const u8) ![]u8 {
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, 1024 * 1024);
}

fn expectMissing(path: []const u8) !void {
    if (std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{})) |file| {
        file.close(io_mod.getIo());
        return error.FileStillExists;
    } else |_| {}
}

const FileSizeLimitGuard = struct {
    saved_limit: std.posix.rlimit,
    saved_action: std.posix.Sigaction,

    fn restore(self: FileSizeLimitGuard) void {
        std.posix.setrlimit(.FSIZE, self.saved_limit) catch {};
        std.posix.sigaction(std.posix.SIG.XFSZ, &self.saved_action, null);
    }
};

fn limitFileSizeForTest(bytes: u64, fail_after_signal: bool) !FileSizeLimitGuard {
    var saved_action: std.posix.Sigaction = std.mem.zeroes(std.posix.Sigaction);
    std.posix.sigaction(std.posix.SIG.XFSZ, &.{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    }, &saved_action);
    errdefer std.posix.sigaction(std.posix.SIG.XFSZ, &saved_action, null);
    if (fail_after_signal) return error.InjectedSetupFailure;

    const saved_limit = try std.posix.getrlimit(.FSIZE);
    try std.posix.setrlimit(.FSIZE, .{ .cur = bytes, .max = saved_limit.max });
    return .{ .saved_limit = saved_limit, .saved_action = saved_action };
}

fn expectSignalHandlerEqual(expected: std.posix.Sigaction, actual: std.posix.Sigaction) !void {
    try std.testing.expectEqual(expected.handler.handler, actual.handler.handler);
}

test "file size limit guard restores SIGXFSZ after normal use" {
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;

    var original: std.posix.Sigaction = std.mem.zeroes(std.posix.Sigaction);
    std.posix.sigaction(std.posix.SIG.XFSZ, &.{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    }, &original);
    defer std.posix.sigaction(std.posix.SIG.XFSZ, &original, null);

    var expected: std.posix.Sigaction = std.mem.zeroes(std.posix.Sigaction);
    std.posix.sigaction(std.posix.SIG.XFSZ, null, &expected);
    const guard = try limitFileSizeForTest(4096, false);
    guard.restore();

    var actual: std.posix.Sigaction = std.mem.zeroes(std.posix.Sigaction);
    std.posix.sigaction(std.posix.SIG.XFSZ, null, &actual);
    try expectSignalHandlerEqual(expected, actual);
}

test "file size limit setup restores SIGXFSZ on failure" {
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;

    var original: std.posix.Sigaction = std.mem.zeroes(std.posix.Sigaction);
    std.posix.sigaction(std.posix.SIG.XFSZ, &.{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    }, &original);
    defer std.posix.sigaction(std.posix.SIG.XFSZ, &original, null);

    var expected: std.posix.Sigaction = std.mem.zeroes(std.posix.Sigaction);
    std.posix.sigaction(std.posix.SIG.XFSZ, null, &expected);
    try std.testing.expectError(error.InjectedSetupFailure, limitFileSizeForTest(4096, true));

    var actual: std.posix.Sigaction = std.mem.zeroes(std.posix.Sigaction);
    std.posix.sigaction(std.posix.SIG.XFSZ, null, &actual);
    try expectSignalHandlerEqual(expected, actual);
}

test "lockPaths lists the tracked paths oldest first" {
    const alloc = std.testing.allocator;
    var tracker: ChangeTracker = .{};
    defer tracker.deinit(alloc);
    for ([_][]const u8{ "/w/a.zig", "/w/b.zig" }) |path| {
        try tracker.pushOperation(alloc, .{ .kind = .edit, .path = try alloc.dupe(u8, path), .previous_content = null, .timestamp_ms = 1 });
    }

    var storage: [ChangeTracker.max_listed_paths][]const u8 = undefined;
    const paths = tracker.lockPaths(&storage);
    defer tracker.unlockPaths();
    try std.testing.expectEqual(@as(usize, 2), paths.len);
    try std.testing.expectEqualStrings("/w/a.zig", paths[0]);
    try std.testing.expectEqualStrings("/w/b.zig", paths[1]);
}

test "lockPaths lists resumed edits before tracked ones, and clear drops both" {
    const alloc = std.testing.allocator;
    var tracker: ChangeTracker = .{};
    defer tracker.deinit(alloc);
    for (0..ChangeTracker.max_stack_size + 2) |number| {
        var buffer: [32]u8 = undefined;
        try tracker.recordResumedEdit(alloc, try std.mem.print(&buffer, "old-{d}.zig", .{number}));
    }
    try tracker.pushOperation(alloc, .{ .kind = .edit, .path = try alloc.dupe(u8, "/w/new.zig"), .previous_content = null, .timestamp_ms = 1 });

    var storage: [ChangeTracker.max_listed_paths][]const u8 = undefined;
    {
        const paths = tracker.lockPaths(&storage);
        defer tracker.unlockPaths();
        try std.testing.expectEqual(ChangeTracker.max_stack_size + 1, paths.len);
        try std.testing.expectEqualStrings("old-2.zig", paths[0]);
        try std.testing.expectEqualStrings("old-101.zig", paths[paths.len - 2]);
        try std.testing.expectEqualStrings("/w/new.zig", paths[paths.len - 1]);
    }
    tracker.clear(alloc);
    try std.testing.expectEqual(@as(usize, 0), tracker.lockPaths(&storage).len);
    tracker.unlockPaths();
}

test "adoptResumedPaths moves another tracker's resumed paths after its own" {
    const alloc = std.testing.allocator;
    var tracker: ChangeTracker = .{};
    defer tracker.deinit(alloc);
    var opening: ChangeTracker = .{};
    defer opening.deinit(alloc);
    try tracker.recordResumedEdit(alloc, "kept.zig");
    try opening.recordResumedEdit(alloc, "a.zig");
    try opening.recordResumedEdit(alloc, "b.zig");

    tracker.adoptResumedPaths(alloc, &opening);
    var storage: [ChangeTracker.max_listed_paths][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), opening.lockPaths(&storage).len);
    opening.unlockPaths();
    const paths = tracker.lockPaths(&storage);
    defer tracker.unlockPaths();
    try std.testing.expectEqual(@as(usize, 3), paths.len);
    try std.testing.expectEqualStrings("kept.zig", paths[0]);
    try std.testing.expectEqualStrings("b.zig", paths[2]);
}

test "lockPaths reads whole paths while another thread pushes past the cap" {
    const alloc = std.heap.smp_allocator;
    var tracker: ChangeTracker = .{};
    defer tracker.deinit(alloc);
    const push_count = 5 * ChangeTracker.max_stack_size;

    const Pusher = struct {
        fn run(target: *ChangeTracker) !void {
            var buffer: [32]u8 = undefined;
            for (0..push_count) |number| {
                const path = try std.mem.print(&buffer, "/w/file-{d}.zig", .{number});
                try target.pushOperation(alloc, .{ .kind = .write, .path = try alloc.dupe(u8, path), .previous_content = null, .timestamp_ms = 1 });
            }
        }
    };
    const pusher = try std.Thread.spawn(.{}, Pusher.run, .{&tracker});
    errdefer pusher.join();

    var storage: [ChangeTracker.max_listed_paths][]const u8 = undefined;
    var reads: usize = 0;
    while (reads < push_count) : (reads += 1) {
        const paths = tracker.lockPaths(&storage);
        defer tracker.unlockPaths();
        try std.testing.expect(paths.len <= ChangeTracker.max_stack_size);
        for (paths) |path| {
            try std.testing.expect(std.mem.startsWith(u8, path, "/w/file-"));
            try std.testing.expect(std.mem.endsWith(u8, path, ".zig"));
        }
    }
    pusher.join();
    try std.testing.expectEqual(ChangeTracker.max_stack_size, tracker.lockPaths(&storage).len);
    tracker.unlockPaths();
}

const PushRun = struct {
    tracker: *ChangeTracker,
    alloc: Allocator,
    op: FileOperation,
    entered: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),
    failed: bool = false,

    fn run(self: *PushRun) void {
        self.entered.store(true, .release);
        self.tracker.pushOperation(self.alloc, self.op) catch {
            self.failed = true;
        };
        self.finished.store(true, .release);
    }
};

test "a push waits while another holder has the tracker's lock" {
    const alloc = std.testing.allocator;
    var tracker: ChangeTracker = .{};
    defer tracker.deinit(alloc);
    const io = io_mod.getIo();
    var run: PushRun = .{
        .tracker = &tracker,
        .alloc = alloc,
        .op = .{
            .kind = .write,
            .path = try alloc.dupe(u8, "/tracked/held.txt"),
            .previous_content = null,
            .timestamp_ms = 1,
        },
    };

    tracker.mutex.lockUncancelable(io);
    const thread = try std.Thread.spawn(.{}, PushRun.run, .{&run});
    // Wait for the push to begin. It must then wait for the lock, so it stores nothing yet.
    while (!run.entered.load(.acquire)) std.Thread.yield() catch {};
    // A push that ignored the lock finishes within these yields; one that waits never does.
    for (0..1000) |_| std.Thread.yield() catch {};
    const finished_while_held = run.finished.load(.acquire);
    const stored_while_held = tracker.stack.items.len;
    // Release before any assertion, so a failure cannot leave the push blocked.
    tracker.mutex.unlock(io);
    thread.join();
    try std.testing.expect(!finished_while_held);
    try std.testing.expectEqual(@as(usize, 0), stored_while_held);
    try std.testing.expect(!run.failed);
    try std.testing.expectEqual(@as(usize, 1), tracker.stack.items.len);
}

test "undoLast returns empty on an initially empty stack" {
    const alloc = std.testing.allocator;
    var tracker: ChangeTracker = .{};
    defer tracker.deinit(alloc);

    try std.testing.expect(tracker.undoLast(alloc) == .empty);
}

test "clear releases operations and leaves the tracker empty" {
    const alloc = std.testing.allocator;
    var tracker: ChangeTracker = .{};
    defer tracker.deinit(alloc);

    try tracker.pushOperation(alloc, .{
        .kind = .edit,
        .path = try alloc.dupe(u8, "/workspace/a.txt"),
        .previous_content = try alloc.dupe(u8, "before"),
        .timestamp_ms = 1,
    });

    tracker.clear(alloc);

    try std.testing.expectEqual(@as(usize, 0), tracker.stack.items.len);
    try std.testing.expect(tracker.undoLast(alloc) == .empty);

    try tracker.pushOperation(alloc, .{
        .kind = .write,
        .path = try alloc.dupe(u8, "/workspace/reused.txt"),
        .previous_content = null,
        .timestamp_ms = 2,
    });
    try std.testing.expectEqual(@as(usize, 1), tracker.stack.items.len);
    try std.testing.expectEqualStrings("/workspace/reused.txt", tracker.stack.items[0].path);
}

test "pushOperation evicts the oldest operation with stable ordering" {
    const alloc = std.testing.allocator;
    var tracker: ChangeTracker = .{};
    defer tracker.deinit(alloc);

    for (0..ChangeTracker.max_stack_size + 1) |i| {
        try tracker.pushOperation(alloc, .{
            .kind = .write,
            .path = try alloc.print("/tracked/file-{d}", .{i}),
            .previous_content = null,
            .timestamp_ms = @intCast(i),
        });
    }

    try std.testing.expectEqual(ChangeTracker.max_stack_size, tracker.stack.items.len);
    try std.testing.expectEqualStrings("/tracked/file-1", tracker.stack.items[0].path);
    try std.testing.expectEqualStrings("/tracked/file-100", tracker.stack.items[tracker.stack.items.len - 1].path);
}

test "undoLast restores previous content for write and edit operations" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(alloc, tmp.dir, "restore.txt");
    defer alloc.free(path);
    defer std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), path) catch {};

    try writeAbsolute(path, "modified");
    var tracker: ChangeTracker = .{};
    defer tracker.deinit(alloc);

    try tracker.pushOperation(alloc, .{
        .kind = .write,
        .path = try alloc.dupe(u8, path),
        .previous_content = try alloc.dupe(u8, "original"),
        .timestamp_ms = 1,
    });

    const result = tracker.undoLast(alloc);
    switch (result) {
        .restored => |restored_path| {
            defer alloc.free(restored_path);
            try std.testing.expectEqualStrings(path, restored_path);
        },
        else => return error.ExpectedRestore,
    }

    const content = try readAbsolute(alloc, path);
    defer alloc.free(content);
    try std.testing.expectEqualStrings("original", content);
}

test "undoLast deletes new write and edit operations" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(alloc, tmp.dir, "new.txt");
    defer alloc.free(path);
    defer std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), path) catch {};

    try writeAbsolute(path, "new content");
    var tracker: ChangeTracker = .{};
    defer tracker.deinit(alloc);

    try tracker.pushOperation(alloc, .{
        .kind = .edit,
        .path = try alloc.dupe(u8, path),
        .previous_content = null,
        .timestamp_ms = 1,
    });

    const result = tracker.undoLast(alloc);
    switch (result) {
        .deleted => |deleted_path| {
            defer alloc.free(deleted_path);
            try std.testing.expectEqualStrings(path, deleted_path);
        },
        else => return error.ExpectedDelete,
    }

    try expectMissing(path);
}

test "undoLast reports deleted for a new write when the file is already absent" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(alloc, tmp.dir, "already-absent.txt");
    defer alloc.free(path);

    var tracker: ChangeTracker = .{};
    defer tracker.deinit(alloc);

    try tracker.pushOperation(alloc, .{
        .kind = .write,
        .path = try alloc.dupe(u8, path),
        .previous_content = null,
        .timestamp_ms = 1,
    });

    const result = tracker.undoLast(alloc);
    switch (result) {
        .deleted => |deleted_path| {
            defer alloc.free(deleted_path);
            try std.testing.expectEqualStrings(path, deleted_path);
        },
        else => return error.ExpectedDelete,
    }

    try expectMissing(path);
}

test "undoLast reports unavailable when a new file cannot be deleted" {
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "locked");
    const path = try tmpPath(alloc, tmp.dir, "locked/new.txt");
    defer alloc.free(path);
    try writeAbsolute(path, "new content");

    const dir_path = try tmpPath(alloc, tmp.dir, "locked");
    defer alloc.free(dir_path);
    const dir_path_z = try alloc.dupeSentinel(u8, dir_path, 0);
    defer alloc.free(dir_path_z);
    if (std.c.chmod(dir_path_z.ptr, 0o500) != 0) return error.SkipZigTest;
    defer _ = std.c.chmod(dir_path_z.ptr, 0o700);

    var tracker: ChangeTracker = .{};
    defer tracker.deinit(alloc);
    try tracker.pushOperation(alloc, .{
        .kind = .write,
        .path = try alloc.dupe(u8, path),
        .previous_content = null,
        .timestamp_ms = 1,
    });

    switch (tracker.undoLast(alloc)) {
        .unavailable => |reported_path| {
            defer alloc.free(reported_path);
            try std.testing.expectEqualStrings(path, reported_path);
        },
        else => return error.ExpectedUnavailable,
    }
    try std.testing.expectEqual(@as(usize, 0), tracker.stack.items.len);

    const survived = try readAbsolute(alloc, path);
    defer alloc.free(survived);
    try std.testing.expectEqualStrings("new content", survived);
}

test "undoLast pops before filesystem restore failures, reports them, and does not create parents" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(alloc, tmp.dir, "missing-parent/file.txt");
    defer alloc.free(path);

    var tracker: ChangeTracker = .{};
    defer tracker.deinit(alloc);
    try tracker.pushOperation(alloc, .{
        .kind = .write,
        .path = try alloc.dupe(u8, path),
        .previous_content = try alloc.dupe(u8, "content"),
        .timestamp_ms = 1,
    });

    switch (tracker.undoLast(alloc)) {
        .unavailable => |reported| alloc.free(reported),
        else => return error.ExpectedUnavailable,
    }
    try std.testing.expectEqual(@as(usize, 0), tracker.stack.items.len);
    try expectMissing(path);
    // The stack is empty now, which is a different answer from a failed restore.
    try std.testing.expect(tracker.undoLast(alloc) == .empty);
}

test "undoLast leaves the original file intact when the restore write fails" {
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpPath(alloc, tmp.dir, "restore-target.txt");
    defer alloc.free(path);
    defer std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), path) catch {};

    const current = "bytes the user still has on disk";
    try writeAbsolute(path, current);

    const preimage = try alloc.alloc(u8, 64 * 1024);
    defer alloc.free(preimage);
    @memset(preimage, 'R');

    var tracker: ChangeTracker = .{};
    defer tracker.deinit(alloc);
    try tracker.pushOperation(alloc, .{
        .kind = .write,
        .path = try alloc.dupe(u8, path),
        .previous_content = try alloc.dupe(u8, preimage),
        .timestamp_ms = 1,
    });

    // Fail every write past 4 KiB, without the file-size signal killing the test process.
    const file_size_guard = try limitFileSizeForTest(4096, false);
    defer file_size_guard.restore();

    switch (tracker.undoLast(alloc)) {
        .unavailable => |reported| alloc.free(reported),
        else => return error.ExpectedUnavailable,
    }

    const survived = try readAbsolute(alloc, path);
    defer alloc.free(survived);
    try std.testing.expectEqualStrings(current, survived);
}

test "undo refuses a file whose directory denies writes and leaves it intact" {
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "locked");
    const path = try tmpPath(alloc, tmp.dir, "locked/file.txt");
    defer alloc.free(path);
    try writeAbsolute(path, "current bytes");

    const dir_path = try tmpPath(alloc, tmp.dir, "locked");
    defer alloc.free(dir_path);
    const dir_path_z = try alloc.dupeSentinel(u8, dir_path, 0);
    defer alloc.free(dir_path_z);
    if (std.c.chmod(dir_path_z.ptr, 0o500) != 0) return error.SkipZigTest;
    defer _ = std.c.chmod(dir_path_z.ptr, 0o700);

    var tracker: ChangeTracker = .{};
    defer tracker.deinit(alloc);
    try tracker.pushOperation(alloc, .{
        .kind = .edit,
        .path = try alloc.dupe(u8, path),
        .previous_content = try alloc.dupe(u8, "preimage bytes"),
        .timestamp_ms = 1,
    });

    // The file cannot be replaced atomically here, and a direct overwrite could
    // leave it half replaced, so undo reports that it could not act.
    switch (tracker.undoLast(alloc)) {
        .unavailable => |reported| alloc.free(reported),
        else => return error.ExpectedUnavailable,
    }
    const survived = try readAbsolute(alloc, path);
    defer alloc.free(survived);
    try std.testing.expectEqualStrings("current bytes", survived);
}

test "undo restore cannot be redirected by a symlink introduced after capture" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const recorded_path = try tmpPath(alloc, tmp.dir, "recorded.txt");
    defer alloc.free(recorded_path);
    const redirect_target = try tmpPath(alloc, tmp.dir, "redirect-target.txt");
    defer alloc.free(redirect_target);
    try writeAbsolute(recorded_path, "current bytes");
    try writeAbsolute(redirect_target, "must stay untouched");

    var tracker: ChangeTracker = .{};
    defer tracker.deinit(alloc);
    try tracker.pushOperation(alloc, .{
        .kind = .edit,
        .path = try alloc.dupe(u8, recorded_path),
        .previous_content = try alloc.dupe(u8, "preimage bytes"),
        .timestamp_ms = 1,
    });

    try std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), recorded_path);
    tmp.dir.symLink(std.testing.io, redirect_target, "recorded.txt", .{ .is_directory = false }) catch return error.SkipZigTest;

    switch (tracker.undoLast(alloc)) {
        .restored => |restored| alloc.free(restored),
        else => return error.ExpectedRestore,
    }

    const restored_stat = try tmp.dir.statFile(io_mod.getIo(), "recorded.txt", .{ .follow_symlinks = false });
    try std.testing.expectEqual(std.Io.File.Kind.file, restored_stat.kind);
    const restored = try readAbsolute(alloc, recorded_path);
    defer alloc.free(restored);
    try std.testing.expectEqualStrings("preimage bytes", restored);
    const untouched = try readAbsolute(alloc, redirect_target);
    defer alloc.free(untouched);
    try std.testing.expectEqualStrings("must stay untouched", untouched);
}

test "a locked directory plus a failing write never leaves a half-replaced file" {
    if (builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "locked");
    const path = try tmpPath(alloc, tmp.dir, "locked/file.txt");
    defer alloc.free(path);

    const current = "the bytes the user has right now";
    try writeAbsolute(path, current);

    // Large enough that any direct overwrite would be cut short by the limit
    // below, which is what would leave a prefix of preimage bytes behind.
    const preimage = try alloc.alloc(u8, 64 * 1024);
    defer alloc.free(preimage);
    @memset(preimage, 'R');

    var tracker: ChangeTracker = .{};
    defer tracker.deinit(alloc);
    try tracker.pushOperation(alloc, .{
        .kind = .edit,
        .path = try alloc.dupe(u8, path),
        .previous_content = try alloc.dupe(u8, preimage),
        .timestamp_ms = 1,
    });

    const dir_path = try tmpPath(alloc, tmp.dir, "locked");
    defer alloc.free(dir_path);
    const dir_path_z = try alloc.dupeSentinel(u8, dir_path, 0);
    defer alloc.free(dir_path_z);
    if (std.c.chmod(dir_path_z.ptr, 0o500) != 0) return error.SkipZigTest;
    defer _ = std.c.chmod(dir_path_z.ptr, 0o700);

    const file_size_guard = try limitFileSizeForTest(4096, false);
    defer file_size_guard.restore();

    switch (tracker.undoLast(alloc)) {
        .unavailable => |reported| alloc.free(reported),
        else => return error.ExpectedUnavailable,
    }

    // Not shortened, not partly rewritten: exactly the bytes that were there.
    const survived = try readAbsolute(alloc, path);
    defer alloc.free(survived);
    try std.testing.expectEqualStrings(current, survived);
}
