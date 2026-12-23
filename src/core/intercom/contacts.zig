//! Discovery v2 contacts folder, `<fx home>/intercom/v2/<scope>/`:
//! one `<id>.<nonce16>.json` per open chat beside `<id>.<nonce16>.lock` and a
//! `0o700` `.tmp/` staging directory (`tests/tla/intercom/IntercomDiscovery.tla`).
//!
//! Taking an offer creates the lock file inside `.tmp/` with
//! `O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC`, acquires an exclusive
//! `flock` (`LOCK_EX | LOCK_NB`), rejects the take if another launch holds an
//! active lock for the same chat id, and renames the lock into `<scope>/`.
//! Writing an offer encodes into a fixed stack buffer (zero heap allocations),
//! skips disk I/O when the SHA-256 digest matches the previous write, and
//! atomically publishes `.tmp/<id>.<nonce16>.json` via `fsync` + `renameat` +
//! `syncDir`.
//!
//! Scanning is read-only by default (`prune_stale = false`, `O_RDONLY` +
//! `LOCK_SH | LOCK_NB`). When `prune_stale = true`, scanners upgrade to
//! `O_RDWR` + `LOCK_EX | LOCK_NB`, verify `(st_dev, st_ino)` via `stillAt`
//! before unlinking a stale pair or orphan lock, and sweep `.tmp/` entries
//! older than `tmp_ttl_ms`. If `flock` is unsupported on the filesystem
//! (including Darwin errno 102), records are marked `.unreadable` and kept.

const std = @import("std");
const contact_mod = @import("contact.zig");
const sys = @import("sys.zig");

const Contact = contact_mod.Contact;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const folder_name = "intercom";
const v2_dir_name = "v2";
const tmp_dir_name = ".tmp";
const record_suffix = ".json";
const lock_suffix = ".lock";
pub const nonce_bytes = 16;
/// `<id>.<nonce16>`
pub const stem_buffer_bytes = contact_mod.max_id_bytes + 1 + nonce_bytes;
/// `<id>.<nonce16>.{json,lock}` (128 + 1 + 16 + 5 = 150)
const name_buffer_bytes = stem_buffer_bytes + lock_suffix.len;
const max_scan_files = 4096;
const tmp_ttl_ns: i128 = 60 * std.time.ns_per_s;

const OpenFolderError = error{ InvalidScope, NotOwned } || Io.Dir.CreateDirPathOpenError || Io.Dir.OpenError || sys.StatError;

/// Opens or creates `<home>/intercom/v2/<scope>/` (and its `.tmp/` child) with
/// mode `0o700`, verifying UID ownership of each directory. Caller closes it.
pub fn openScopeFolder(io: Io, home: Io.Dir, scope: []const u8) OpenFolderError!Io.Dir {
    if (!sys.validScope(scope)) return error.InvalidScope;
    var intercom_dir = try home.createDirPathOpen(io, folder_name, .{ .open_options = .{ .iterate = true }, .permissions = .fromMode(0o700) });
    defer intercom_dir.close(io);
    if (!sys.isDirOwned(try sys.statFd(intercom_dir.handle))) return error.NotOwned;

    var v2_dir = try intercom_dir.createDirPathOpen(io, v2_dir_name, .{ .open_options = .{ .iterate = true }, .permissions = .fromMode(0o700) });
    defer v2_dir.close(io);
    if (!sys.isDirOwned(try sys.statFd(v2_dir.handle))) return error.NotOwned;

    var scope_dir = try v2_dir.createDirPathOpen(io, scope, .{ .open_options = .{ .iterate = true }, .permissions = .fromMode(0o700) });
    errdefer scope_dir.close(io);
    if (!sys.isDirOwned(try sys.statFd(scope_dir.handle))) return error.NotOwned;

    var tmp_dir = try scope_dir.createDirPathOpen(io, tmp_dir_name, .{ .open_options = .{ .iterate = true }, .permissions = .fromMode(0o700) });
    defer tmp_dir.close(io);
    if (!sys.isDirOwned(try sys.statFd(tmp_dir.handle))) return error.NotOwned;

    return scope_dir;
}

/// Opens an existing `<home>/intercom/v2/<scope>/` read-only without creating
/// directories. Caller closes it.
fn openScopeFolderReadOnly(io: Io, home: Io.Dir, scope: []const u8) OpenFolderError!Io.Dir {
    if (!sys.validScope(scope)) return error.InvalidScope;
    var path_buf: [folder_name.len + 1 + v2_dir_name.len + 1 + sys.max_scope_bytes]u8 = undefined;
    const rel = std.mem.print(&path_buf, "{s}/{s}/{s}", .{ folder_name, v2_dir_name, scope }) catch return error.InvalidScope;
    var scope_dir = try home.openDir(io, rel, .{ .iterate = true });
    errdefer scope_dir.close(io);
    if (!sys.isDirOwned(try sys.statFd(scope_dir.handle))) return error.NotOwned;
    return scope_dir;
}

/// The sanitized hostname of this computer in `buf` (falls back to `"unknown"`).
pub fn hostName(buf: *[contact_mod.max_host_bytes]u8) []const u8 {
    var system: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const raw = std.posix.gethostname(&system) catch "";
    return contact_mod.recordHost(raw, buf);
}

pub const TakeError = error{ Busy, InvalidId, FileLocksUnsupported } ||
    sys.OpenError || sys.LockError || sys.RenameError || Io.Dir.CreateDirPathOpenError || Io.Dir.Iterator.Error;
pub const WriteError = error{ IdMismatch, Invalid, RecordTooLarge } ||
    sys.OpenError || sys.SyncError || sys.RenameError || Io.Dir.CreateDirPathOpenError || error{WriteFailed};

/// The lock and record metadata of one chat this process offers. Owned by the
/// caller; `withdraw` removes its files and closes the lock descriptor.
pub const Offer = struct {
    lock: Io.File,
    id_buf: [contact_mod.max_id_bytes]u8,
    id_len: u8,
    nonce: [nonce_bytes]u8,
    last_hash: [32]u8 = @splat(0),
    has_written: bool = false,

    pub fn chatId(self: *const Offer) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    /// Formats `<id>.<nonce16>` into `buf` (used by `removeFilesForClose`).
    pub fn stem(self: *const Offer, buf: *[stem_buffer_bytes]u8) []const u8 {
        const id = self.chatId();
        @memcpy(buf[0..id.len], id);
        buf[id.len] = '.';
        @memcpy(buf[id.len + 1 ..][0..nonce_bytes], &self.nonce);
        return buf[0 .. id.len + 1 + nonce_bytes];
    }

    /// Takes an exclusive nonced lock for `id` in `dir`. Returns `error.Busy`
    /// if another launch holds an active lock for `id`.
    pub fn take(io: Io, dir: Io.Dir, id: []const u8) TakeError!Offer {
        if (!contact_mod.validId(id)) return error.InvalidId;
        var tmp_dir = try dir.createDirPathOpen(io, tmp_dir_name, .{ .open_options = .{ .iterate = true }, .permissions = .fromMode(0o700) });
        defer tmp_dir.close(io);

        var nonce: [nonce_bytes]u8 = undefined;
        sys.randomHex16(io, &nonce);
        var name_buf: [name_buffer_bytes]u8 = undefined;
        const lock_name = formatName(&name_buf, id, &nonce, lock_suffix);

        const file = try sys.createExclusiveAt(tmp_dir, lock_name, true, 0o600);
        errdefer {
            sys.unlinkAt(tmp_dir, lock_name);
            file.close(io);
        }
        switch (try sys.tryLock(file, true)) {
            .acquired => {},
            .busy => return error.Busy,
            .unsupported => return error.FileLocksUnsupported,
        }
        if (try hasLiveLockForId(io, dir, id)) return error.Busy;
        try sys.renameAt(tmp_dir, lock_name, dir, lock_name);
        sys.syncDir(dir);

        var offer: Offer = .{
            .lock = file,
            .id_buf = undefined,
            .id_len = @intCast(id.len),
            .nonce = nonce,
        };
        @memcpy(offer.id_buf[0..id.len], id);
        return offer;
    }

    /// Encodes and writes `contact` atomically into `dir` using a stack buffer
    /// (zero heap allocations). Does nothing when the encoded bytes match the
    /// previous write's SHA-256 digest.
    pub fn write(self: *Offer, io: Io, dir: Io.Dir, contact: Contact) WriteError!void {
        if (!std.mem.eql(u8, contact.id, self.chatId())) return error.IdMismatch;
        var buf: [contact_mod.max_record_bytes]u8 = undefined;
        var writer: Io.Writer = .fixed(&buf);
        contact_mod.encode(contact, &writer) catch |err| return switch (err) {
            error.WriteFailed => error.RecordTooLarge,
            error.Invalid => error.Invalid,
        };
        const payload = writer.buffered();
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(payload, &digest, .{});
        if (self.has_written and std.mem.eql(u8, &digest, &self.last_hash)) return;

        var tmp_dir = try dir.createDirPathOpen(io, tmp_dir_name, .{ .open_options = .{ .iterate = true }, .permissions = .fromMode(0o700) });
        defer tmp_dir.close(io);
        var name_buf: [name_buffer_bytes]u8 = undefined;
        const json_name = formatName(&name_buf, self.chatId(), &self.nonce, record_suffix);
        sys.unlinkAt(tmp_dir, json_name);
        {
            const temp = try sys.createExclusiveAt(tmp_dir, json_name, false, 0o600);
            errdefer {
                temp.close(io);
                sys.unlinkAt(tmp_dir, json_name);
            }
            try sys.writeAll(temp, payload);
            try sys.syncFile(temp);
            temp.close(io);
        }
        try sys.renameAt(tmp_dir, json_name, dir, json_name);
        sys.syncDir(dir);
        self.last_hash = digest;
        self.has_written = true;
    }

    /// Unlinks this offer's `.json` and `.lock` files, then closes the lock.
    pub fn withdraw(self: *Offer, io: Io, dir: Io.Dir) void {
        var name_buf: [name_buffer_bytes]u8 = undefined;
        sys.unlinkAt(dir, formatName(&name_buf, self.chatId(), &self.nonce, record_suffix));
        sys.unlinkAt(dir, formatName(&name_buf, self.chatId(), &self.nonce, lock_suffix));
        self.lock.close(io);
        self.* = undefined;
    }
};

/// What one scan found. Everything lives in `arena`; `deinit` frees it.
pub const Scan = struct {
    arena: std.heap.ArenaAllocator,
    /// Live chats on this host, deduplicated per session id to the newest
    /// `(started_ms, activity_ms, nonce16)`.
    found: []const Contact = &.{},
    /// Session ids whose record or lock could not be read (or on filesystems
    /// where `flock` is unsupported). Never treated as stale.
    unreadable: []const []const u8 = &.{},
    /// Session ids whose record was stale (and unlinked when `prune_stale`).
    stale: []const []const u8 = &.{},
    /// Records skipped due to another host, incompatible version, invalid
    /// payload, missing lock, or non-record filename.
    skipped: usize = 0,
    /// Whether the folder held more than `max_scan_files` entries.
    truncated: bool = false,

    pub fn deinit(self: *Scan) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

const ScanOptions = struct {
    /// The scanner's own chat id, which is never listed.
    self_id: ?[]const u8 = null,
    /// This computer's sanitized host name; records of another host are skipped.
    host: []const u8,
    /// When false (default), scans open locks `O_RDONLY` with `LOCK_SH|LOCK_NB`
    /// and never unlink files. When true, stale records and orphan locks are
    /// locked exclusively (`O_RDWR`), verified via `stillAt`, and unlinked, and
    /// `.tmp/` entries older than 60s are swept.
    prune_stale: bool = false,
    /// Current Unix wall time in milliseconds (used to age `.tmp/` entries when
    /// `prune_stale` is true; `0` disables `.tmp/` sweeping).
    now_ms: i64 = 0,
};

pub const ParsedName = struct {
    id: []const u8,
    nonce: [nonce_bytes]u8,
    nonce_slice: []const u8,
};

/// Parses `<id>.<nonce16><suffix>` right-to-left so session ids containing dots
/// remain unambiguous.
pub fn parseName(name: []const u8, comptime suffix: []const u8) ?ParsedName {
    if (!std.mem.endsWith(u8, name, suffix)) return null;
    const stem = name[0 .. name.len - suffix.len];
    const dot = std.mem.findScalarLast(u8, stem, '.') orelse return null;
    const id = stem[0..dot];
    const nonce_slice = stem[dot + 1 ..];
    if (nonce_slice.len != nonce_bytes or !sys.validHexLower(nonce_slice)) return null;
    if (!contact_mod.validId(id)) return null;
    var nonce: [nonce_bytes]u8 = undefined;
    @memcpy(&nonce, nonce_slice);
    return .{ .id = id, .nonce = nonce, .nonce_slice = nonce_slice };
}

/// Scans `dir` once without blocking on any lock.
pub fn scan(alloc: Allocator, io: Io, dir: Io.Dir, options: ScanOptions) (Allocator.Error || Io.Dir.Iterator.Error)!Scan {
    var result: Scan = .{ .arena = .init(alloc) };
    errdefer result.arena.deinit();
    const arena = result.arena.allocator();

    var record_stems: std.ArrayList([]const u8) = .empty;
    var lock_stems: std.ArrayList([]const u8) = .empty;
    var seen_records: std.StringHashMapUnmanaged(void) = .empty;
    var it = dir.iterate();
    var files: usize = 0;
    while (try it.next(io)) |entry| {
        if (files == max_scan_files) {
            result.truncated = true;
            break;
        }
        files += 1;
        if (std.mem.eql(u8, entry.name, tmp_dir_name)) continue;
        if (parseName(entry.name, record_suffix) != null) {
            const stem = try arena.dupe(u8, entry.name[0 .. entry.name.len - record_suffix.len]);
            try record_stems.append(arena, stem);
            try seen_records.put(arena, stem, {});
        } else if (parseName(entry.name, lock_suffix) != null) {
            const stem = try arena.dupe(u8, entry.name[0 .. entry.name.len - lock_suffix.len]);
            try lock_stems.append(arena, stem);
        }
    }

    const Winner = struct {
        contact: Contact,
        nonce: [nonce_bytes]u8,
    };
    var winners: std.array_hash_map.String(Winner) = .empty;
    var unreadable: std.ArrayList([]const u8) = .empty;
    var stale: std.ArrayList([]const u8) = .empty;

    for (record_stems.items) |stem| {
        const dot = std.mem.findScalarLast(u8, stem, '.').?;
        const id = stem[0..dot];
        var nonce: [nonce_bytes]u8 = undefined;
        @memcpy(&nonce, stem[dot + 1 ..]);
        switch (try readOne(arena, io, dir, id, &nonce, options)) {
            .found => |contact| {
                const gop = try winners.getOrPut(arena, contact.id);
                if (!gop.found_existing or isNewer(contact, &nonce, gop.value_ptr.contact, &gop.value_ptr.nonce)) {
                    gop.value_ptr.* = .{ .contact = contact, .nonce = nonce };
                }
            },
            .unreadable => try unreadable.append(arena, id),
            .stale => try stale.append(arena, id),
            .skipped => result.skipped += 1,
            .gone, .own => {},
        }
    }

    if (options.prune_stale) {
        for (lock_stems.items) |stem| {
            if (seen_records.contains(stem)) continue;
            pruneOrphanLock(io, dir, stem);
        }
        if (options.now_ms > 0) sweepTmp(io, dir, @as(i128, options.now_ms) * std.time.ns_per_ms);
    }

    const found = try arena.alloc(Contact, winners.count());
    for (winners.values(), 0..) |winner, i| found[i] = winner.contact;
    result.found = found;
    result.unreadable = unreadable.items;
    result.stale = stale.items;
    return result;
}

fn isNewer(a: Contact, a_nonce: *const [nonce_bytes]u8, b: Contact, b_nonce: *const [nonce_bytes]u8) bool {
    if (a.started_ms != b.started_ms) return a.started_ms > b.started_ms;
    if (a.activity_ms != b.activity_ms) return a.activity_ms > b.activity_ms;
    return std.mem.order(u8, a_nonce, b_nonce) == .gt;
}

const Read = union(enum) { found: Contact, unreadable, stale, skipped, gone, own };

fn readOne(
    arena: Allocator,
    io: Io,
    dir: Io.Dir,
    id: []const u8,
    nonce: *const [nonce_bytes]u8,
    options: ScanOptions,
) Allocator.Error!Read {
    var lock_buf: [name_buffer_bytes]u8 = undefined;
    var json_buf: [name_buffer_bytes]u8 = undefined;
    const lock_name = formatName(&lock_buf, id, nonce, lock_suffix);
    const json_name = formatName(&json_buf, id, nonce, record_suffix);

    const lock = sys.openRegularAt(dir, lock_name, options.prune_stale) catch |err| return switch (err) {
        error.FileNotFound => .skipped,
        else => .unreadable,
    };
    defer lock.close(io);

    const lock_state = sys.tryLock(lock, options.prune_stale) catch return .unreadable;
    switch (lock_state) {
        .unsupported => return .unreadable,
        .acquired => {
            if (options.prune_stale and sys.stillAt(dir, lock, lock_name)) {
                sys.unlinkAt(dir, json_name);
                sys.unlinkAt(dir, lock_name);
            }
            return .stale;
        },
        .busy => {},
    }

    const file = sys.openRegularAt(dir, json_name, false) catch |err| return switch (err) {
        error.FileNotFound => .gone,
        else => .unreadable,
    };
    defer file.close(io);

    var raw_buf: [contact_mod.max_record_bytes + 1]u8 = undefined;
    const bytes = sys.readFileLimited(file, &raw_buf, contact_mod.max_record_bytes) catch |err| return switch (err) {
        error.StreamTooLong => .skipped,
        error.ReadFailed => .unreadable,
    };
    const contact = contact_mod.decode(arena, bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Invalid, error.Incompatible => .skipped,
    };
    if (!std.mem.eql(u8, contact.id, id)) return .skipped;
    if (!std.mem.eql(u8, contact.host, options.host)) return .skipped;
    if (options.self_id) |own| if (std.mem.eql(u8, own, id)) return .own;
    return .{ .found = contact };
}

fn hasLiveLockForId(io: Io, dir: Io.Dir, id: []const u8) Io.Dir.Iterator.Error!bool {
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const parsed = parseName(entry.name, lock_suffix) orelse continue;
        if (!std.mem.eql(u8, parsed.id, id)) continue;
        const lock = sys.openRegularAt(dir, entry.name, false) catch continue;
        defer lock.close(io);
        const state = sys.tryLock(lock, false) catch continue;
        if (state == .busy) return true;
    }
    return false;
}

fn pruneOrphanLock(io: Io, dir: Io.Dir, stem: []const u8) void {
    var buf: [name_buffer_bytes]u8 = undefined;
    const name = std.mem.print(&buf, "{s}{s}", .{ stem, lock_suffix }) catch return;
    const lock = sys.openRegularAt(dir, name, true) catch return;
    defer lock.close(io);
    const state = sys.tryLock(lock, true) catch return;
    if (state != .acquired) return;
    if (!sys.stillAt(dir, lock, name)) return;
    sys.unlinkAt(dir, name);
}

fn sweepTmp(io: Io, dir: Io.Dir, now_ns: i128) void {
    var tmp_dir = dir.openDir(io, tmp_dir_name, .{ .iterate = true }) catch return;
    defer tmp_dir.close(io);
    var it = tmp_dir.iterate();
    var scanned: usize = 0;
    while (it.next(io) catch null) |entry| {
        if (scanned == max_scan_files) break;
        scanned += 1;
        const info = sys.statAtNoFollow(tmp_dir.handle, entry.name) catch continue;
        if (!sys.isRegularOwnedSingleLink(info)) continue;
        if (now_ns - info.mtime_ns < tmp_ttl_ns) continue;
        if (std.mem.endsWith(u8, entry.name, lock_suffix)) {
            const lock = sys.openRegularAt(tmp_dir, entry.name, true) catch continue;
            defer lock.close(io);
            if ((sys.tryLock(lock, true) catch .busy) != .acquired) continue;
            if (!sys.stillAt(tmp_dir, lock, entry.name)) continue;
        }
        sys.unlinkAt(tmp_dir, entry.name);
    }
}

fn formatName(buf: *[name_buffer_bytes]u8, id: []const u8, nonce: *const [nonce_bytes]u8, comptime suffix: []const u8) []const u8 {
    @memcpy(buf[0..id.len], id);
    buf[id.len] = '.';
    @memcpy(buf[id.len + 1 ..][0..nonce_bytes], nonce);
    @memcpy(buf[id.len + 1 + nonce_bytes ..][0..suffix.len], suffix);
    return buf[0 .. id.len + 1 + nonce_bytes + suffix.len];
}

const testing = std.testing;

fn sample(id: []const u8) Contact {
    return .{
        .id = id,
        .title = "",
        .folder = "/Users/example/shop",
        .mode = "ask",
        .state = .idle,
        .activity_ms = 1,
        .pid = 4242,
        .started_ms = 7,
        .host = "studio",
    };
}

fn exists(dir: Io.Dir, name: []const u8) bool {
    _ = dir.statFile(testing.io, name, .{ .follow_symlinks = false }) catch return false;
    return true;
}

fn writeRaw(dir: Io.Dir, name: []const u8, bytes: []const u8) !void {
    const file = try dir.createFile(testing.io, name, .{ .permissions = .fromMode(0o600) });
    defer file.close(testing.io);
    try file.writeStreamingAll(testing.io, bytes);
}

test "parseName splits id and nonce right-to-left" {
    const parsed = parseName("a.b.c.0123456789abcdef.json", ".json").?;
    try testing.expectEqualStrings("a.b.c", parsed.id);
    try testing.expectEqualStrings("0123456789abcdef", &parsed.nonce);
    try testing.expect(parseName("a.0123456789ABCDEF.json", ".json") == null);
    try testing.expect(parseName("a.short.json", ".json") == null);
    try testing.expect(parseName(".hidden.0123456789abcdef.json", ".json") == null);
}

test "Offer.take and write publish nonced records with zero heap allocations" {
    if (comptime !sys.supported) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var scope_dir = try openScopeFolder(testing.io, tmp.dir, "0123456789abcdef0123456789abcdef");
    defer scope_dir.close(testing.io);

    var offer = try Offer.take(testing.io, scope_dir, "fresh.1");
    defer offer.withdraw(testing.io, scope_dir);
    try offer.write(testing.io, scope_dir, sample("fresh.1"));

    var name_buf: [name_buffer_bytes]u8 = undefined;
    const json_name = formatName(&name_buf, "fresh.1", &offer.nonce, record_suffix);
    const first_ino = (try scope_dir.statFile(testing.io, json_name, .{})).inode;
    // Unchanged write does not touch disk.
    try offer.write(testing.io, scope_dir, sample("fresh.1"));
    try testing.expectEqual(first_ino, (try scope_dir.statFile(testing.io, json_name, .{})).inode);
    // Second launch for the same id is rejected as Busy.
    try testing.expectError(error.Busy, Offer.take(testing.io, scope_dir, "fresh.1"));
    // Changed write replaces via atomic rename.
    var renamed = sample("fresh.1");
    renamed.title = "backend";
    renamed.state = .working;
    try offer.write(testing.io, scope_dir, renamed);
    try testing.expect(first_ino != (try scope_dir.statFile(testing.io, json_name, .{})).inode);

    var result = try scan(testing.allocator, testing.io, scope_dir, .{ .self_id = "reader", .host = "studio" });
    defer result.deinit();
    try testing.expectEqual(@as(usize, 1), result.found.len);
    try testing.expectEqualDeep(renamed, result.found[0]);
}

test "scan is read-only by default and prunes stale records and old tmp files when requested" {
    if (comptime !sys.supported) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var scope_dir = try openScopeFolder(testing.io, tmp.dir, "scope1");
    defer scope_dir.close(testing.io);

    var offer = try Offer.take(testing.io, scope_dir, "crashed");
    const nonce = offer.nonce;
    try offer.write(testing.io, scope_dir, sample("crashed"));
    offer.lock.close(testing.io); // simulate kill -9

    var jbuf: [name_buffer_bytes]u8 = undefined;
    var lbuf: [name_buffer_bytes]u8 = undefined;
    const jname = formatName(&jbuf, "crashed", &nonce, record_suffix);
    const lname = formatName(&lbuf, "crashed", &nonce, lock_suffix);

    // Default read-only scan leaves stale files intact.
    {
        var ro = try scan(testing.allocator, testing.io, scope_dir, .{ .host = "studio" });
        defer ro.deinit();
        try testing.expectEqual(@as(usize, 0), ro.found.len);
        try testing.expectEqual(@as(usize, 1), ro.stale.len);
        try testing.expect(exists(scope_dir, jname));
        try testing.expect(exists(scope_dir, lname));
    }

    // Create a stale orphan lock and a .tmp file far in the past.
    try writeRaw(scope_dir, "orphan.0000000000000001.lock", "");
    var tmp_dir = try scope_dir.openDir(testing.io, tmp_dir_name, .{ .iterate = true });
    defer tmp_dir.close(testing.io);
    try writeRaw(tmp_dir, "leftover.json", "x");

    var rw = try scan(testing.allocator, testing.io, scope_dir, .{
        .host = "studio",
        .prune_stale = true,
        .now_ms = 4_000_000_000_000,
    });
    defer rw.deinit();
    try testing.expectEqual(@as(usize, 1), rw.stale.len);
    try testing.expect(!exists(scope_dir, jname));
    try testing.expect(!exists(scope_dir, lname));
    try testing.expect(!exists(scope_dir, "orphan.0000000000000001.lock"));
    try testing.expect(!exists(tmp_dir, "leftover.json"));
}

test "scan deduplicates duplicate live nonces by newest (started_ms, activity_ms, nonce16)" {
    if (comptime !sys.supported) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const n1 = "0000000000000001";
    const n2 = "0000000000000002";
    const l1 = try sys.createExclusiveAt(tmp.dir, "dup." ++ n1 ++ ".lock", true, 0o600);
    defer l1.close(testing.io);
    _ = try sys.tryLock(l1, true);
    const l2 = try sys.createExclusiveAt(tmp.dir, "dup." ++ n2 ++ ".lock", true, 0o600);
    defer l2.close(testing.io);
    _ = try sys.tryLock(l2, true);

    var c1 = sample("dup");
    c1.title = "old";
    c1.started_ms = 10;
    var c2 = sample("dup");
    c2.title = "new";
    c2.started_ms = 20;
    var b1: [1024]u8 = undefined;
    var w1: Io.Writer = .fixed(&b1);
    try contact_mod.encode(c1, &w1);
    try writeRaw(tmp.dir, "dup." ++ n1 ++ ".json", w1.buffered());
    var b2: [1024]u8 = undefined;
    var w2: Io.Writer = .fixed(&b2);
    try contact_mod.encode(c2, &w2);
    try writeRaw(tmp.dir, "dup." ++ n2 ++ ".json", w2.buffered());

    var res = try scan(testing.allocator, testing.io, tmp.dir, .{ .host = "studio" });
    defer res.deinit();
    try testing.expectEqual(@as(usize, 1), res.found.len);
    try testing.expectEqualStrings("new", res.found[0].title);
}

test "scan marks unreadable records and skips foreign hosts and symlinks" {
    if (comptime !sys.supported) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const n = "0123456789abcdef";
    try writeRaw(tmp.dir, "dirlock." ++ n ++ ".json", "{}");
    try tmp.dir.createDir(testing.io, "dirlock." ++ n ++ ".lock", .default_dir);

    const fl = try sys.createExclusiveAt(tmp.dir, "foreign." ++ n ++ ".lock", true, 0o600);
    defer fl.close(testing.io);
    _ = try sys.tryLock(fl, true);
    var fc = sample("foreign");
    fc.host = "other-host";
    var fb: [1024]u8 = undefined;
    var fw: Io.Writer = .fixed(&fb);
    try contact_mod.encode(fc, &fw);
    try writeRaw(tmp.dir, "foreign." ++ n ++ ".json", fw.buffered());

    var res = try scan(testing.allocator, testing.io, tmp.dir, .{ .host = "studio" });
    defer res.deinit();
    try testing.expectEqual(@as(usize, 0), res.found.len);
    try testing.expectEqual(@as(usize, 1), res.unreadable.len);
    try testing.expectEqual(@as(usize, 1), res.skipped);
    try testing.expect(exists(tmp.dir, "dirlock." ++ n ++ ".json"));
}

test "openScopeFolderReadOnly does not create missing folders" {
    if (comptime !sys.supported) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try testing.expectError(error.FileNotFound, openScopeFolderReadOnly(testing.io, tmp.dir, "missing"));
    try testing.expect(!exists(tmp.dir, folder_name));
}

test "openScopeFolder creates 0700 directories" {
    if (comptime !sys.supported) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dir = try openScopeFolder(testing.io, tmp.dir, "abcd1234");
    defer dir.close(testing.io);
    const stat = try tmp.dir.statFile(testing.io, folder_name, .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o700), @backingInt(stat.permissions) & 0o777);
}
