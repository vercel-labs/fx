//! The session storage socket on a real file system: fx's host of
//! `src/libfx/session_manager/storage_socket.zig`, and the only code that
//! touches the file system for the session manager. It knows nothing about
//! sessions.
//!
//! Policy owned here:
//! - every folder is created `0700` and every file `0600`;
//! - nothing under the root is reached through a symlink: existing files and
//!   folders open with `follow_symlinks = false`, and new files are created
//!   exclusively, which fails on any existing name, a symlink included;
//! - writes and reads loop until done, so callers never see partial I/O.
//!
//! With `-Dhooks=true`, a socket from `faultySocket` first consults the fault
//! injector in `storage_fault.zig`, which models process and machine crashes
//! for tests and the driver. Without hooks that code does not exist in the
//! binary.

const std = @import("std");
const Io = std.Io;
const socket_mod = @import("session_manager").storage_socket;
const lock_wait = @import("lock_wait.zig");

pub const hooks = socket_mod.hooks;
pub const Fault = if (hooks) @import("storage_fault.zig").Fault else void;

pub const Storage = socket_mod.Storage;
pub const Error = socket_mod.Error;
pub const IoFault = socket_mod.IoFault;
pub const ioFault = socket_mod.ioFault;
pub const Dir = socket_mod.Dir;
pub const File = socket_mod.File;
pub const Access = socket_mod.Access;
pub const Kind = socket_mod.Kind;
pub const Stat = socket_mod.Stat;
pub const Entry = socket_mod.Entry;
pub const Listing = socket_mod.Listing;
pub const LockWait = socket_mod.LockWait;
pub const folder_mode = socket_mod.folder_mode;
pub const file_mode = socket_mod.file_mode;
pub const blob_mode = socket_mod.blob_mode;

/// The socket on the file system that `io` reaches.
pub fn socket(io: Io) Storage {
    return .{ .io = io, .ops = &ops };
}

/// Test and driver builds only: the socket, with every call routed through
/// `fault`, which the caller keeps alive while the socket is in use.
pub fn faultySocket(io: Io, fault: *Fault) Storage {
    if (!hooks) @compileError("a fault injector exists only with -Dhooks=true");
    return .{ .io = io, .host = fault, .ops = &ops };
}

/// The file system's operations, for a host that wraps them, such as the
/// storage socket driver's planted defects.
pub const tryLock = FileSystem.tryLock;

pub const ops: Storage.Ops = .{
    .openRoot = FileSystem.openRoot,
    .rootExists = FileSystem.rootExists,
    .ensureDir = FileSystem.ensureDir,
    .openDir = FileSystem.openDir,
    .closeDir = FileSystem.closeDir,
    .makeDir = FileSystem.makeDir,
    .createFile = FileSystem.createFile,
    .createReadOnlyFile = FileSystem.createReadOnlyFile,
    .openFile = FileSystem.openFile,
    .closeFile = FileSystem.closeFile,
    .closeDerived = FileSystem.closeDerived,
    .length = FileSystem.length,
    .statFile = FileSystem.statFile,
    .readAt = FileSystem.readAt,
    .writeAt = FileSystem.writeAt,
    .sync = FileSystem.sync,
    .syncDir = FileSystem.syncDir,
    .setLength = FileSystem.setLength,
    .tryLock = FileSystem.tryLock,
    .lock = FileSystem.lock,
    .unlock = FileSystem.unlock,
    .writeLockRecord = FileSystem.writeLockRecord,
    .clearLockRecord = FileSystem.clearLockRecord,
    .readLockRecord = FileSystem.readLockRecord,
    .rename = FileSystem.rename,
    .link = FileSystem.link,
    .deleteFile = FileSystem.deleteFile,
    .deleteTree = FileSystem.deleteTree,
    .stat = FileSystem.stat,
    .list = FileSystem.list,
    .listNext = FileSystem.listNext,
};

fn faultOf(s: Storage) ?*Fault {
    if (!hooks) return null;
    const host = s.host orelse return null;
    return @ptrCast(@alignCast(host));
}

/// The operations of the socket on the file system. Each one first
/// consults the socket's fault injector, if it has one.
const FileSystem = struct {
    /// Opens the sessions root, creating missing parents with default
    /// permissions and the root itself `0700`. The root may not be a symlink;
    /// its parents may.
    fn openRoot(s: Storage, path: []const u8) Error!Dir {
        try alive(s);
        const parent_path = std.Io.Dir.path.dirname(path) orelse ".";
        const name = std.Io.Dir.path.basename(path);
        const cwd = Io.Dir.cwd();
        // Missing parents are the manager's own folders, so private too, for
        // example `~/.fx/sessions` on a machine that never ran v1 (D19).
        // Existing ones are left as they are.
        _ = cwd.createDirPathStatus(s.io, parent_path, .fromMode(folder_mode)) catch |err| return translate(err);
        var parent = cwd.openDir(s.io, parent_path, .{}) catch |err| return translate(err);
        defer parent.close(s.io);
        return s.ensureDir(.{ .handle = parent }, name);
    }

    /// Whether the sessions root exists, creating neither it nor its parents.
    fn rootExists(s: Storage, path: []const u8) Error!bool {
        try alive(s);
        const parent_path = std.Io.Dir.path.dirname(path) orelse ".";
        var parent = Io.Dir.cwd().openDir(s.io, parent_path, .{}) catch |err| return switch (translate(err)) {
            error.NotFound => false,
            else => |e| e,
        };
        defer parent.close(s.io);
        _ = s.stat(.{ .handle = parent }, std.Io.Dir.path.basename(path)) catch |err| return switch (err) {
            error.NotFound => false,
            else => err,
        };
        return true;
    }

    /// Opens `name` inside `parent`, creating it `0700` if it is missing.
    fn ensureDir(s: Storage, parent: Dir, name: []const u8) Error!Dir {
        s.makeDir(parent, name) catch |err| switch (err) {
            error.AlreadyExists => {},
            else => return err,
        };
        return s.openDir(parent, name);
    }

    fn openDir(s: Storage, parent: Dir, name: []const u8) Error!Dir {
        try alive(s);
        assertComponent(name);
        const handle = parent.handle.openDir(s.io, name, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch |err| return translate(err);
        return .{ .handle = handle };
    }

    fn closeDir(s: Storage, dir: Dir) void {
        dir.handle.close(s.io);
    }

    /// Creates a folder `0700`. Fails with AlreadyExists if the name exists.
    fn makeDir(s: Storage, parent: Dir, name: []const u8) Error!void {
        try alive(s);
        try mutate(s);
        assertComponent(name);
        parent.handle.createDir(s.io, name, .fromMode(folder_mode)) catch |err|
            return translate(err);
        if (hooks) if (faultOf(s)) |f| try f.noteCreate(s, parent, name);
    }

    /// Creates a new file `0600`, opened for reading and writing. Fails with
    /// AlreadyExists if the name exists, including as a symlink.
    fn createFile(s: Storage, dir: Dir, name: []const u8) Error!File {
        return createFileMode(s, dir, name, file_mode);
    }

    /// As `createFile`, but `0400`: the returned handle still writes the new
    /// file, and nothing can open it for writing afterwards (D49).
    fn createReadOnlyFile(s: Storage, dir: Dir, name: []const u8) Error!File {
        return createFileMode(s, dir, name, blob_mode);
    }

    fn createFileMode(s: Storage, dir: Dir, name: []const u8, mode: std.posix.mode_t) Error!File {
        try alive(s);
        try mutate(s);
        assertComponent(name);
        const handle = dir.handle.createFile(s.io, name, .{
            .read = true,
            .truncate = false,
            .exclusive = true,
            .permissions = .fromMode(mode),
            .resolve_beneath = true,
        }) catch |err| return translate(err);
        if (hooks) if (faultOf(s)) |f| {
            f.noteCreate(s, dir, name) catch |err| {
                handle.close(s.io);
                return err;
            };
        };
        return .{ .handle = handle };
    }

    /// Opens an existing regular file. A symlink or a folder is Refused.
    fn openFile(s: Storage, dir: Dir, name: []const u8, access: Access) Error!File {
        try alive(s);
        assertComponent(name);
        const handle = dir.handle.openFile(s.io, name, .{
            .mode = switch (access) {
                .read_only => .read_only,
                .read_write => .read_write,
            },
            .allow_directory = false,
            .follow_symlinks = false,
            .resolve_beneath = true,
        }) catch |err| return translate(err);
        return .{ .handle = handle };
    }

    fn closeFile(s: Storage, file: File) void {
        if (hooks) if (faultOf(s)) |f| f.noteClose(s, file);
        file.handle.close(s.io);
    }

    /// Closes a derived file that is written without a sync on purpose (the
    /// index): a crash may lose its tail, and rebuild re-derives it.
    fn closeDerived(s: Storage, file: File) void {
        if (hooks) if (faultOf(s)) |f| f.forgetWriter(file);
        file.handle.close(s.io);
    }

    fn length(s: Storage, file: File) Error!u64 {
        try alive(s);
        return file.handle.length(s.io) catch |err| translate(err);
    }

    /// Stats an open file's own handle, so a name that another process
    /// appends to cannot be swapped under the read. Size and modification
    /// time together are what a reader uses to tell whether what it cached
    /// from this file is still current.
    fn statFile(s: Storage, file: File) Error!Stat {
        try alive(s);
        const st = file.handle.stat(s.io) catch |err| return translate(err);
        return .{
            .size = st.size,
            .kind = switch (st.kind) {
                .file => .file,
                .directory => .directory,
                else => .other,
            },
            .mode = st.permissions.toMode() & 0o777,
            .mtime_ms = st.mtime.toMilliseconds(),
        };
    }

    /// Reads into `buffer` from `offset` until it is full or the file ends.
    /// Returns the number of bytes read.
    fn readAt(s: Storage, file: File, buffer: []u8, offset: u64) Error!usize {
        try alive(s);
        if (hooks) if (faultOf(s)) |f| if (f.takeReadFailure()) return f.fail_error;
        var done: usize = 0;
        while (done < buffer.len) {
            const n = file.handle.readPositional(s.io, &.{buffer[done..]}, offset + done) catch |err|
                return translate(err);
            if (n == 0) break;
            done += n;
        }
        return done;
    }

    /// Writes all of `bytes` at `offset`.
    fn writeAt(s: Storage, file: File, bytes: []const u8, offset: u64) Error!void {
        try alive(s);
        try mutate(s);
        var allowed = bytes.len;
        var outcome: WriteOutcome = .complete;
        if (hooks) if (faultOf(s)) |f| {
            try f.noteBeforeWrite(s, file);
            const plan = f.planWrite(bytes.len);
            allowed = plan.allowed;
            outcome = plan.outcome;
        };
        file.handle.writePositionalAll(s.io, bytes[0..allowed], offset) catch |err|
            return translate(err);
        switch (outcome) {
            .complete => {},
            .fail => {
                if (hooks) if (faultOf(s)) |f| return f.fail_error;
                return error.Io;
            },
            .die => {
                if (hooks) if (faultOf(s)) |f| f.kill();
                return error.Io;
            },
        }
    }

    /// Durability point for one file: a plain `fsync` (D3).
    fn sync(s: Storage, file: File) Error!void {
        try alive(s);
        try mutate(s);
        if (hooks) if (faultOf(s)) |f| if (f.takeSyncFailure()) return f.fail_error;
        file.handle.sync(s.io) catch |err| return translate(err);
        if (hooks) if (faultOf(s)) |f| try f.noteSync(s, file);
    }

    /// Makes created, renamed and removed names inside `dir` durable.
    fn syncDir(s: Storage, dir: Dir) Error!void {
        try alive(s);
        try mutate(s);
        const as_file: Io.File = .{ .handle = dir.handle.handle, .flags = .{ .nonblocking = false } };
        as_file.sync(s.io) catch |err| return translate(err);
        if (hooks) if (faultOf(s)) |f| try f.noteDirSync(s, dir);
    }

    /// Cuts the file to `new_length` bytes.
    fn setLength(s: Storage, file: File, new_length: u64) Error!void {
        try alive(s);
        try mutate(s);
        file.handle.setLength(s.io, new_length) catch |err| return translate(err);
        if (hooks) if (faultOf(s)) |f| f.noteSetLength(file, new_length);
    }

    /// Takes an exclusive `flock` without waiting. Returns false if another
    /// open file description holds it. The kernel releases it on process exit.
    pub fn tryLock(s: Storage, file: File) Error!bool {
        try alive(s);
        return file.handle.tryLock(s.io, .exclusive) catch |err| translate(err);
    }

    /// `tryLock` until it succeeds or the wait's budget has passed on the
    /// monotonic clock (`lock_wait.zig`, D38). A canceled sleep ends the wait.
    fn lock(s: Storage, file: File, wait: LockWait) Error!bool {
        const policy: lock_wait.Wait = .{ .budget_ms = wait.budget_ms, .retry_ms = wait.retry_ms };
        const started = std.Io.Timestamp.now(s.io, .awake);
        var sleeps: u64 = 0;
        // flock has no timed wait, so the wait polls a non-blocking try between short sleeps.
        while (true) : (sleeps += 1) {
            if (try FileSystem.tryLock(s, file)) return true;
            const elapsed_ms = lock_wait.elapsedMs(started, std.Io.Timestamp.now(s.io, .awake));
            switch (lock_wait.afterFailedTry(policy, elapsed_ms, sleeps)) {
                .give_up => return false,
                .sleep_ms => |ms| s.io.sleep(.fromMilliseconds(@intCast(ms)), .awake) catch return false,
            }
        }
    }

    fn unlock(s: Storage, file: File) void {
        file.handle.unlock(s.io);
    }

    /// Replaces the lock file's record. Best effort: a failed write leaves
    /// the file as it was. It skips `mutate`, so fault schedules see only the
    /// session's own writes.
    fn writeLockRecord(s: Storage, file: File, bytes: []const u8) void {
        file.handle.writePositionalAll(s.io, bytes, 0) catch return;
        file.handle.setLength(s.io, bytes.len) catch return;
    }

    /// Empties the lock file's record. Best effort, like `writeLockRecord`.
    fn clearLockRecord(s: Storage, file: File) void {
        file.handle.setLength(s.io, 0) catch return;
    }

    /// Reads the lock file's record into `buffer`, or null when it cannot.
    fn readLockRecord(s: Storage, file: File, buffer: []u8) ?usize {
        var done: usize = 0;
        while (done < buffer.len) {
            const n = file.handle.readPositional(s.io, &.{buffer[done..]}, done) catch return null;
            if (n == 0) break;
            done += n;
        }
        return done;
    }

    /// Renames within the root. A file rename replaces an existing file; a
    /// folder rename never replaces a non-empty folder (AlreadyExists).
    fn rename(s: Storage, old_dir: Dir, old_name: []const u8, new_dir: Dir, new_name: []const u8) Error!void {
        try alive(s);
        try mutate(s);
        assertComponent(old_name);
        assertComponent(new_name);
        Io.Dir.rename(old_dir.handle, old_name, new_dir.handle, new_name, s.io) catch |err|
            return translate(err);
        if (hooks) if (faultOf(s)) |f| try f.noteRename(s, old_dir, old_name, new_dir, new_name);
    }

    /// Hard link (fork blobs). Fails if the new name exists.
    fn link(s: Storage, old_dir: Dir, old_name: []const u8, new_dir: Dir, new_name: []const u8) Error!void {
        try alive(s);
        try mutate(s);
        assertComponent(old_name);
        assertComponent(new_name);
        Io.Dir.hardLink(old_dir.handle, old_name, new_dir.handle, new_name, s.io, .{
            .follow_symlinks = false,
        }) catch |err| return translate(err);
        if (hooks) if (faultOf(s)) |f| try f.noteCreate(s, new_dir, new_name);
    }

    fn deleteFile(s: Storage, dir: Dir, name: []const u8) Error!void {
        try alive(s);
        try mutate(s);
        assertComponent(name);
        dir.handle.deleteFile(s.io, name) catch |err| return translate(err);
    }

    /// Removes a folder and everything in it. A missing name is not an error.
    fn deleteTree(s: Storage, dir: Dir, name: []const u8) Error!void {
        try alive(s);
        try mutate(s);
        assertComponent(name);
        dir.handle.deleteTree(s.io, name) catch |err| return translate(err);
    }

    /// Stats a name without following a symlink.
    fn stat(s: Storage, dir: Dir, name: []const u8) Error!Stat {
        try alive(s);
        assertComponent(name);
        const st = dir.handle.statFile(s.io, name, .{ .follow_symlinks = false }) catch |err|
            return translate(err);
        return .{
            .size = st.size,
            .kind = switch (st.kind) {
                .file => .file,
                .directory => .directory,
                else => .other,
            },
            .mode = st.permissions.toMode() & 0o777,
            .mtime_ms = st.mtime.toMilliseconds(),
        };
    }

    /// Lists a folder opened by this Storage.
    fn list(s: Storage, dir: Dir) Listing {
        return .{ .s = s, .iterator = dir.handle.iterate() };
    }

    fn listNext(l: *Listing) Error!?Entry {
        const entry = (l.iterator.next(l.s.io) catch |err| return translate(err)) orelse return null;
        return .{
            .name = entry.name,
            .kind = switch (entry.kind) {
                .file => .file,
                .directory => .directory,
                else => .other,
            },
        };
    }

    fn mutate(s: Storage) Error!void {
        if (hooks) if (faultOf(s)) |f| if (f.mutate()) return error.Io;
    }

    fn alive(s: Storage) Error!void {
        if (hooks) if (faultOf(s)) |f| if (f.dead) return error.Io;
    }
};

pub const WriteOutcome = enum { complete, fail, die };

/// A name must be one path component: the manager builds every path from
/// validated ids and fixed names, so anything else is a programming error.
fn assertComponent(name: []const u8) void {
    std.debug.assert(name.len > 0);
    std.debug.assert(std.mem.findScalar(u8, name, '/') == null);
    std.debug.assert(!std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, ".."));
}

fn translate(err: anyerror) Error {
    return switch (err) {
        error.FileNotFound => error.NotFound,
        error.PathAlreadyExists, error.DirNotEmpty => error.AlreadyExists,
        error.SymLinkLoop,
        error.NotDir,
        error.IsDir,
        error.AccessDenied,
        error.PermissionDenied,
        error.BadPathName,
        => error.Refused,
        error.NoSpaceLeft, error.DiskQuota => error.NoSpace,
        error.ReadOnlyFileSystem => error.ReadOnly,
        error.FileTooBig => error.TooBig,
        error.Canceled => error.Canceled,
        else => error.Io,
    };
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

fn testRoot(tmp: *testing.TmpDir) Dir {
    return .{ .handle = tmp.dir };
}

test "an I/O failure keeps its OS cause, and only unknown ones become Io (D29)" {
    try testing.expectEqual(error.NoSpaceLeft, ioFault(translate(error.NoSpaceLeft)));
    try testing.expectEqual(error.NoSpaceLeft, ioFault(translate(error.DiskQuota)));
    try testing.expectEqual(error.AccessDenied, ioFault(translate(error.AccessDenied)));
    try testing.expectEqual(error.AccessDenied, ioFault(translate(error.PermissionDenied)));
    try testing.expectEqual(error.ReadOnlyFileSystem, ioFault(translate(error.ReadOnlyFileSystem)));
    try testing.expectEqual(error.FileTooBig, ioFault(translate(error.FileTooBig)));
    try testing.expectEqual(error.Io, ioFault(translate(error.InputOutput)));
    // Classified once, it stays classified through every layer above.
    inline for (.{ error.NoSpaceLeft, error.AccessDenied, error.ReadOnlyFileSystem, error.FileTooBig, error.Io }) |kind| {
        try testing.expectEqual(kind, ioFault(ioFault(kind)));
    }
}

test "folders are 0700 and files are 0600" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const s = socket(testing.io);
    const root = testRoot(&tmp);
    const sub = try s.ensureDir(root, "session");
    defer s.closeDir(sub);
    const file = try s.createFile(sub, "log.jsonl");
    s.closeFile(file);
    try testing.expectEqual(@as(std.posix.mode_t, folder_mode), (try s.stat(root, "session")).mode);
    try testing.expectEqual(@as(std.posix.mode_t, file_mode), (try s.stat(sub, "log.jsonl")).mode);
    try testing.expectEqual(Kind.directory, (try s.stat(root, "session")).kind);
}

test "a read-only file is written through its own handle and opens read-only only" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const s = socket(testing.io);
    const root = testRoot(&tmp);
    const file = try s.createReadOnlyFile(root, "blob");
    try s.writeAt(file, "body", 0);
    try s.sync(file);
    s.closeFile(file);
    try testing.expectEqual(@as(std.posix.mode_t, blob_mode), (try s.stat(root, "blob")).mode);
    try testing.expectError(error.Refused, s.openFile(root, "blob", .read_write));
    const again = try s.openFile(root, "blob", .read_only);
    defer s.closeFile(again);
    var buffer: [4]u8 = undefined;
    try testing.expectEqual(@as(usize, 4), try s.readAt(again, &buffer, 0));
    try testing.expectEqualStrings("body", &buffer);
}

test "openRoot creates the root 0700 and refuses a symlinked root" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const s = socket(io);
    const base = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(base);
    // Like `~/.fx/sessions/v2` where neither parent exists yet: all three
    // folders are created private.
    const root_path = try std.Io.Dir.path.join(testing.allocator, &.{ base, "a", "sessions", "v2" });
    defer testing.allocator.free(root_path);
    const root = try s.openRoot(root_path);
    s.closeDir(root);
    const top: Dir = .{ .handle = tmp.dir };
    try testing.expectEqual(@as(std.posix.mode_t, folder_mode), (try s.stat(top, "a")).mode);
    var a = try tmp.dir.openDir(io, "a", .{});
    defer a.close(io);
    try testing.expectEqual(@as(std.posix.mode_t, folder_mode), (try s.stat(.{ .handle = a }, "sessions")).mode);
    var parent = try a.openDir(io, "sessions", .{});
    defer parent.close(io);
    try testing.expectEqual(@as(std.posix.mode_t, folder_mode), (try s.stat(.{ .handle = parent }, "v2")).mode);

    try tmp.dir.createDir(io, "real", .default_dir);
    try tmp.dir.symLink(io, "real", "linked", .{ .is_directory = true });
    const linked_path = try std.Io.Dir.path.join(testing.allocator, &.{ base, "linked" });
    defer testing.allocator.free(linked_path);
    try testing.expectError(error.Refused, s.openRoot(linked_path));
}

test "symlinks under the root are refused" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const s = socket(io);
    const root = testRoot(&tmp);
    try tmp.dir.createDir(io, "elsewhere", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "secret", .data = "keep" });
    try tmp.dir.symLink(io, "elsewhere", "dir_link", .{ .is_directory = true });
    try tmp.dir.symLink(io, "secret", "file_link", .{});

    try testing.expectError(error.Refused, s.openDir(root, "dir_link"));
    try testing.expectError(error.Refused, s.openFile(root, "file_link", .read_write));
    // Exclusive create never writes through a symlink.
    try testing.expectError(error.AlreadyExists, s.createFile(root, "file_link"));
    const kept = try tmp.dir.readFileAlloc(io, "secret", testing.allocator, .limited(16));
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("keep", kept);
    // A folder where a file is expected is refused too.
    try testing.expectError(error.Refused, s.openFile(root, "elsewhere", .read_only));
}

test "a second exclusive lock on the same file is refused" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const s = socket(testing.io);
    const root = testRoot(&tmp);
    const first = try s.createFile(root, "lock");
    defer s.closeFile(first);
    const second = try s.openFile(root, "lock", .read_only);
    defer s.closeFile(second);
    try testing.expect(try FileSystem.tryLock(s, first));
    try testing.expect(!try FileSystem.tryLock(s, second));
    s.unlock(first);
    try testing.expect(try FileSystem.tryLock(s, second));
}

test "write, read, cut, rename and link round trip" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const s = socket(testing.io);
    const root = testRoot(&tmp);
    const file = try s.createFile(root, "a");
    try s.writeAt(file, "hello\n", 0);
    try s.writeAt(file, "world\n", 6);
    try s.sync(file);
    try testing.expectEqual(@as(u64, 12), try s.length(file));
    var buffer: [32]u8 = undefined;
    const n = try s.readAt(file, &buffer, 6);
    try testing.expectEqualStrings("world\n", buffer[0..n]);
    try s.setLength(file, 6);
    try testing.expectEqual(@as(u64, 6), try s.length(file));
    s.closeFile(file);

    try s.rename(root, "a", root, "b");
    try testing.expectError(error.NotFound, s.stat(root, "a"));
    try s.link(root, "b", root, "c");
    try testing.expectError(error.AlreadyExists, s.link(root, "b", root, "c"));
    const linked = try s.openFile(root, "c", .read_only);
    defer s.closeFile(linked);
    try testing.expectEqual(@as(u64, 6), try s.length(linked));
    try s.syncDir(root);
}

test "a folder rename never replaces a non-empty folder" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const s = socket(testing.io);
    const root = testRoot(&tmp);
    const staged = try s.ensureDir(root, "staged");
    s.closeFile(try s.createFile(staged, "log.jsonl"));
    s.closeDir(staged);
    const taken = try s.ensureDir(root, "taken");
    s.closeFile(try s.createFile(taken, "log.jsonl"));
    s.closeDir(taken);
    try testing.expectError(error.AlreadyExists, s.rename(root, "staged", root, "taken"));
    try s.rename(root, "staged", root, "fresh");
}

test "listing names every entry" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const s = socket(testing.io);
    const root = testRoot(&tmp);
    s.closeFile(try s.createFile(root, "one"));
    s.closeDir(try s.ensureDir(root, "two"));
    var listing = s.list(root);
    var files: usize = 0;
    var dirs: usize = 0;
    while (try listing.next()) |entry| switch (entry.kind) {
        .file => files += 1,
        .directory => dirs += 1,
        .other => {},
    };
    try testing.expectEqual(@as(usize, 1), files);
    try testing.expectEqual(@as(usize, 1), dirs);
}

test "a lock file records its writer's PID, a shorter one replaces it, and a clear empties it" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const s = socket(testing.io);
    const root = testRoot(&tmp);
    const lock_file = try s.createFile(root, "lock");
    defer s.closeFile(lock_file);
    try testing.expect(try FileSystem.tryLock(s, lock_file));
    try testing.expectEqual(@as(?i64, null), s.readLockPid(lock_file));

    s.writeLockPid(lock_file, 1234567);
    try testing.expectEqual(@as(?i64, 1234567), s.readLockPid(lock_file));
    s.writeLockPid(lock_file, 42);
    try testing.expectEqual(@as(u64, 3), try s.length(lock_file));
    try testing.expectEqual(@as(?i64, 42), s.readLockPid(lock_file));

    s.writeLockPid(lock_file, 0);
    try testing.expectEqual(@as(?i64, 42), s.readLockPid(lock_file));
    s.clearLockPid(lock_file);
    try testing.expectEqual(@as(u64, 0), try s.length(lock_file));
    try testing.expectEqual(@as(?i64, null), s.readLockPid(lock_file));
    s.unlock(lock_file);
}

test "a lock file with bytes that are not a PID reads as no PID" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const s = socket(testing.io);
    const root = testRoot(&tmp);
    const lock_file = try s.createFile(root, "lock");
    defer s.closeFile(lock_file);
    try s.writeAt(lock_file, "not-a-pid\n", 0);
    try s.sync(lock_file);
    try testing.expectEqual(@as(?i64, null), s.readLockPid(lock_file));
}
