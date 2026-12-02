//! The storage socket: what the session format asks of the storage under it.
//! The host fills it, and the format reaches storage only through it
//! (`scripts/check-session-format-boundary.sh`). fx fills it with the file
//! system in `src/core/session_storage/`.
//!
//! The rules each host keeps, which `tests/tla/session_manager/StorageSocket.tla`
//! checks and `tests/tla/drivers/session_manager/storage-socket.test.ts` runs
//! the format code against:
//! - `writeAt` writes at the offset the caller names, and the bytes reach the
//!   system before it returns, so they outlive the process
//!   (`NoLossWithoutCrash`);
//! - `length` and `readAt` see every written byte, synced or not;
//! - `setLength` cuts the file (`OpenIsClean`);
//! - `sync` returns only when every byte written to the file before the call
//!   is durable (`AckedSurvive`; a plain `fsync`, D3);
//! - `rename` replaces a file whole, and `syncDir` makes the folder's created,
//!   renamed and removed names durable (`RenameWhole`);
//! - `tryLock` and `lock` are exclusive across processes, and the system
//!   releases a lock when its process dies (`LockHeldAcrossWrite`).
//!
//! Every folder is created `0700` and every file `0600`, nothing under the
//! root is reached through a symlink, and reads and writes loop until done,
//! so callers never see partial I/O.

const std = @import("std");
const Io = std.Io;
const lock_record = @import("lock_record.zig");

/// Test and driver builds compile in the fault and trace hooks.
pub const hooks = @import("build_options").hooks;

pub const folder_mode: std.posix.mode_t = 0o700;
pub const file_mode: std.posix.mode_t = 0o600;
/// A blob never changes once written, and a tool may open it by path (D49).
pub const blob_mode: std.posix.mode_t = 0o400;

pub const Error = error{
    /// No file or folder by that name.
    NotFound,
    /// An exclusive create or a folder rename hit an existing name.
    AlreadyExists,
    /// A symlink, a name of the wrong kind, or a permission denial.
    Refused,
    /// Disk full or quota exhausted.
    NoSpace,
    /// The file system is mounted read-only.
    ReadOnly,
    /// A file-size limit (RLIMIT_FSIZE) was reached.
    TooBig,
    /// Any other failure. After a failed write or sync, durability is unknown.
    Io,
    /// The calling task was canceled; the operation may be partly done.
    Canceled,
};

/// I/O failures as the API reports them (D29): the OS cause when it is
/// known, `Io` otherwise. After a failed write or sync, durability is
/// unknown whichever it is.
pub const IoFault = error{ Io, NoSpaceLeft, AccessDenied, ReadOnlyFileSystem, FileTooBig };

/// Keeps the cause of a storage failure, and of one already classified;
/// anything else is `Io`.
pub fn ioFault(err: anyerror) IoFault {
    return switch (err) {
        error.NoSpace, error.NoSpaceLeft => error.NoSpaceLeft,
        error.Refused, error.AccessDenied => error.AccessDenied,
        error.ReadOnly, error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
        error.TooBig, error.FileTooBig => error.FileTooBig,
        else => error.Io,
    };
}

/// A folder opened for listing (`openDir`, `openRoot`). Linux opens any
/// other folder with `O_PATH`, which `syncDir` cannot sync (EBADF).
pub const Dir = struct { handle: Io.Dir };
pub const File = struct { handle: Io.File };

pub const Access = enum { read_only, read_write };

pub const Kind = enum { file, directory, other };

pub const Stat = struct {
    size: u64,
    kind: Kind,
    /// Permission bits only (`0o777` mask).
    mode: std.posix.mode_t,
    /// Last modification, milliseconds since the epoch.
    mtime_ms: i64,
};

pub const Entry = struct {
    /// Borrowed; valid until the next call to `Listing.next`.
    name: []const u8,
    kind: Kind,
};

/// How long `lock` waits for a lock another process holds.
pub const LockWait = struct {
    /// How long the whole wait may last; 0 tries once.
    budget_ms: u64,
    /// How long one sleep between tries asks for. Must not be 0.
    retry_ms: u64,
};

/// A folder's entries, one at a time.
pub const Listing = struct {
    s: Storage,
    iterator: Io.Dir.Iterator,

    pub fn next(l: *Listing) Error!?Entry {
        return l.s.ops.listNext(l);
    }
};

/// The socket. Small and copied by value; it owns nothing. `io` is the
/// host's too: the format's mutexes, clock and ids use it.
pub const Storage = struct {
    io: Io,
    /// The host's own state, which only the host's operations read.
    host: ?*anyopaque = null,
    ops: *const Ops,

    pub const Ops = struct {
        openRoot: *const fn (s: Storage, path: []const u8) Error!Dir,
        rootExists: *const fn (s: Storage, path: []const u8) Error!bool,
        ensureDir: *const fn (s: Storage, parent: Dir, name: []const u8) Error!Dir,
        openDir: *const fn (s: Storage, parent: Dir, name: []const u8) Error!Dir,
        closeDir: *const fn (s: Storage, dir: Dir) void,
        makeDir: *const fn (s: Storage, parent: Dir, name: []const u8) Error!void,
        createFile: *const fn (s: Storage, dir: Dir, name: []const u8) Error!File,
        createReadOnlyFile: *const fn (s: Storage, dir: Dir, name: []const u8) Error!File,
        openFile: *const fn (s: Storage, dir: Dir, name: []const u8, access: Access) Error!File,
        closeFile: *const fn (s: Storage, file: File) void,
        closeDerived: *const fn (s: Storage, file: File) void,
        length: *const fn (s: Storage, file: File) Error!u64,
        statFile: *const fn (s: Storage, file: File) Error!Stat,
        readAt: *const fn (s: Storage, file: File, buffer: []u8, offset: u64) Error!usize,
        writeAt: *const fn (s: Storage, file: File, bytes: []const u8, offset: u64) Error!void,
        sync: *const fn (s: Storage, file: File) Error!void,
        syncDir: *const fn (s: Storage, dir: Dir) Error!void,
        setLength: *const fn (s: Storage, file: File, new_length: u64) Error!void,
        tryLock: *const fn (s: Storage, file: File) Error!bool,
        lock: *const fn (s: Storage, file: File, wait: LockWait) Error!bool,
        unlock: *const fn (s: Storage, file: File) void,
        writeLockRecord: *const fn (s: Storage, file: File, bytes: []const u8) void,
        clearLockRecord: *const fn (s: Storage, file: File) void,
        readLockRecord: *const fn (s: Storage, file: File, buffer: []u8) ?usize,
        rename: *const fn (s: Storage, old_dir: Dir, old_name: []const u8, new_dir: Dir, new_name: []const u8) Error!void,
        link: *const fn (s: Storage, old_dir: Dir, old_name: []const u8, new_dir: Dir, new_name: []const u8) Error!void,
        deleteFile: *const fn (s: Storage, dir: Dir, name: []const u8) Error!void,
        deleteTree: *const fn (s: Storage, dir: Dir, name: []const u8) Error!void,
        stat: *const fn (s: Storage, dir: Dir, name: []const u8) Error!Stat,
        list: *const fn (s: Storage, dir: Dir) Listing,
        listNext: *const fn (l: *Listing) Error!?Entry,
    };

    /// Opens the sessions root, creating missing parents with default
    /// permissions and the root itself `0700`. The root may not be a symlink;
    /// its parents may.
    pub fn openRoot(s: Storage, path: []const u8) Error!Dir {
        return s.ops.openRoot(s, path);
    }

    /// Whether the sessions root exists, creating neither it nor its parents.
    pub fn rootExists(s: Storage, path: []const u8) Error!bool {
        return s.ops.rootExists(s, path);
    }

    /// Opens `name` inside `parent`, creating it `0700` if it is missing.
    pub fn ensureDir(s: Storage, parent: Dir, name: []const u8) Error!Dir {
        return s.ops.ensureDir(s, parent, name);
    }

    pub fn openDir(s: Storage, parent: Dir, name: []const u8) Error!Dir {
        return s.ops.openDir(s, parent, name);
    }

    pub fn closeDir(s: Storage, dir: Dir) void {
        s.ops.closeDir(s, dir);
    }

    /// Creates a folder `0700`. Fails with AlreadyExists if the name exists.
    pub fn makeDir(s: Storage, parent: Dir, name: []const u8) Error!void {
        return s.ops.makeDir(s, parent, name);
    }

    /// Creates a new file `0600`, opened for reading and writing. Fails with
    /// AlreadyExists if the name exists, including as a symlink.
    pub fn createFile(s: Storage, dir: Dir, name: []const u8) Error!File {
        return s.ops.createFile(s, dir, name);
    }

    /// As `createFile`, but `0400`: the returned handle still writes the new
    /// file, and nothing can open it for writing afterwards (D49).
    pub fn createReadOnlyFile(s: Storage, dir: Dir, name: []const u8) Error!File {
        return s.ops.createReadOnlyFile(s, dir, name);
    }

    /// Opens an existing regular file. A symlink or a folder is Refused.
    pub fn openFile(s: Storage, dir: Dir, name: []const u8, access: Access) Error!File {
        return s.ops.openFile(s, dir, name, access);
    }

    pub fn closeFile(s: Storage, file: File) void {
        s.ops.closeFile(s, file);
    }

    /// Closes a derived file that is written without a sync on purpose (the
    /// index): a crash may lose its tail, and rebuild re-derives it.
    pub fn closeDerived(s: Storage, file: File) void {
        s.ops.closeDerived(s, file);
    }

    /// Every byte written so far, synced or not.
    pub fn length(s: Storage, file: File) Error!u64 {
        return s.ops.length(s, file);
    }

    /// Stats an open file's own handle, so a name that another process
    /// appends to cannot be swapped under the read. Size and modification
    /// time together are what a reader uses to tell whether what it cached
    /// from this file is still current.
    pub fn statFile(s: Storage, file: File) Error!Stat {
        return s.ops.statFile(s, file);
    }

    /// Reads into `buffer` from `offset` until it is full or the file ends.
    /// Returns the number of bytes read.
    pub fn readAt(s: Storage, file: File, buffer: []u8, offset: u64) Error!usize {
        return s.ops.readAt(s, file, buffer, offset);
    }

    /// Writes all of `bytes` at `offset`; they outlive the process once it
    /// returns.
    pub fn writeAt(s: Storage, file: File, bytes: []const u8, offset: u64) Error!void {
        return s.ops.writeAt(s, file, bytes, offset);
    }

    /// Durability point for one file: when it returns, every byte written to
    /// it before the call survives a machine crash.
    pub fn sync(s: Storage, file: File) Error!void {
        return s.ops.sync(s, file);
    }

    /// Makes created, renamed and removed names inside `dir` durable.
    pub fn syncDir(s: Storage, dir: Dir) Error!void {
        return s.ops.syncDir(s, dir);
    }

    /// Cuts the file to `new_length` bytes.
    pub fn setLength(s: Storage, file: File, new_length: u64) Error!void {
        return s.ops.setLength(s, file, new_length);
    }

    /// Takes the file's exclusive lock without waiting. Returns false when
    /// another process holds it. The system releases the lock when its
    /// process dies.
    pub fn tryLock(s: Storage, file: File) Error!bool {
        return s.ops.tryLock(s, file);
    }

    /// Takes the file's exclusive lock, waiting up to `wait.budget_ms` while
    /// another process holds it. Returns false when the wait ends first.
    /// The system releases the lock when its process dies.
    pub fn lock(s: Storage, file: File, wait: LockWait) Error!bool {
        return s.ops.lock(s, file, wait);
    }

    pub fn unlock(s: Storage, file: File) void {
        s.ops.unlock(s, file);
    }

    /// Records the writer's PID in the lock file the caller holds. Best
    /// effort: a failed write leaves the file as it was, and `readLockPid`
    /// then reports no PID. Fault schedules see only the session's own
    /// writes, not this one.
    pub fn writeLockPid(s: Storage, file: File, pid: i64) void {
        var buffer: [lock_record.pid_max_bytes]u8 = undefined;
        const text = lock_record.pidLine(&buffer, pid) orelse return;
        s.ops.writeLockRecord(s, file, text);
    }

    /// Empties the PID record on a clean close, so a free lock file reads as
    /// empty. Best effort, like `writeLockPid`.
    pub fn clearLockPid(s: Storage, file: File) void {
        s.ops.clearLockRecord(s, file);
    }

    /// The PID the lock file's writer recorded, or null when none is readable.
    pub fn readLockPid(s: Storage, file: File) ?i64 {
        var buffer: [lock_record.read_max_bytes]u8 = undefined;
        const read = s.ops.readLockRecord(s, file, &buffer) orelse return null;
        return lock_record.parsePid(buffer[0..read]);
    }

    /// Renames within the root. A file rename replaces an existing file
    /// whole; a folder rename never replaces a non-empty folder
    /// (AlreadyExists).
    pub fn rename(s: Storage, old_dir: Dir, old_name: []const u8, new_dir: Dir, new_name: []const u8) Error!void {
        return s.ops.rename(s, old_dir, old_name, new_dir, new_name);
    }

    /// Hard link (fork blobs). Fails if the new name exists.
    pub fn link(s: Storage, old_dir: Dir, old_name: []const u8, new_dir: Dir, new_name: []const u8) Error!void {
        return s.ops.link(s, old_dir, old_name, new_dir, new_name);
    }

    pub fn deleteFile(s: Storage, dir: Dir, name: []const u8) Error!void {
        return s.ops.deleteFile(s, dir, name);
    }

    /// Removes a folder and everything in it. A missing name is not an error.
    pub fn deleteTree(s: Storage, dir: Dir, name: []const u8) Error!void {
        return s.ops.deleteTree(s, dir, name);
    }

    /// Stats a name without following a symlink.
    pub fn stat(s: Storage, dir: Dir, name: []const u8) Error!Stat {
        return s.ops.stat(s, dir, name);
    }

    /// Lists a folder opened by this Storage.
    pub fn list(s: Storage, dir: Dir) Listing {
        return s.ops.list(s, dir);
    }
};
