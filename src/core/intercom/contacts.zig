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
//! atomically publishes `.tmp/<id>.<nonce16>.json` via `renameat` (no `fsync`;
//! offers are only live while their `flock` is held, which power loss releases).
//!
//! Scanning is read-only by default (`prune_stale = false`, `O_RDONLY` +
//! `LOCK_SH | LOCK_NB`). When `prune_stale = true`, scanners serialize behind
//! `.tmp/.prune.lock`, prove each candidate is dead under `O_RDONLY` +
//! `LOCK_SH | LOCK_NB` (never taking `LOCK_EX` on a contact lock, so probes do
//! not mistake a stale record for live), verify `(st_dev, st_ino)` via `stillAt`
//! before unlinking a stale pair or orphan lock, and sweep `.tmp/` entries
//! older than `tmp_ttl_ms`. If `flock` is unsupported on the filesystem
//! (including Darwin errno 102), records are marked `.unreadable` and kept.

const std = @import("std");
const contact_mod = @import("contact.zig");
const doorbell = @import("doorbell.zig");
const spool = @import("spool.zig");
const sys = @import("sys.zig");

const Contact = contact_mod.Contact;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const folder_name = "intercom";
const v2_dir_name = "v2";
const tmp_dir_name = ".tmp";
const take_lock_name = ".take.lock";
const prune_lock_name = ".prune.lock";
const record_suffix = ".json";
const lock_suffix = ".lock";
const tmp_suffix = ".tmp";
const nonce_bytes = 16;
/// `<id>.<nonce16>`
pub const stem_buffer_bytes = contact_mod.max_id_bytes + 1 + nonce_bytes;
/// `<id>.<nonce16>.{json,lock}` (128 + 1 + 16 + 5 = 150)
const name_buffer_bytes = stem_buffer_bytes + lock_suffix.len;
/// `<id>.<nonce16>.<rand16>.json.tmp`
const tmp_name_buffer_bytes = stem_buffer_bytes + 1 + 16 + record_suffix.len + tmp_suffix.len;
const max_scan_files = 4096;
const tmp_ttl_ns: i128 = 60 * std.time.ns_per_s;

const OpenFolderError = error{InvalidScope} || sys.PrivateDirError;

/// Both `<home>/intercom/v2/` and `<home>/intercom/v2/<scope>/`, opened with
/// `O_NOFOLLOW`, effective-UID ownership, and `mode & 0o077 == 0`. Caller
/// closes both descriptors.
pub const ScopeDirs = struct {
    v2: Io.Dir,
    scope: Io.Dir,

    pub fn close(self: ScopeDirs, io: Io) void {
        self.scope.close(io);
        self.v2.close(io);
    }
};

/// Result of opening an independent descriptor for the intercom scope folder.
pub const OpenScopeResult = union(enum) {
    dir: Io.Dir,
    missing,
    failed,
};

/// Opens or creates `<home>/intercom/v2/<scope>/` (and its `.tmp/` child) with
/// mode `0o700`, verifying `O_NOFOLLOW`, effective-UID ownership, and `0o077 == 0`
/// on each component.
pub fn openScopeFolder(io: Io, home: Io.Dir, scope: []const u8) OpenFolderError!ScopeDirs {
    if (!sys.validScope(scope)) return error.InvalidScope;
    var intercom_dir = try sys.openOrCreatePrivateDirAt(home, folder_name);
    defer intercom_dir.close(io);

    var v2_dir = try sys.openOrCreatePrivateDirAt(intercom_dir, v2_dir_name);
    errdefer v2_dir.close(io);

    var scope_dir = try sys.openOrCreatePrivateDirAt(v2_dir, scope);
    errdefer scope_dir.close(io);

    var tmp_dir = try sys.openOrCreatePrivateDirAt(scope_dir, tmp_dir_name);
    defer tmp_dir.close(io);

    return .{ .v2 = v2_dir, .scope = scope_dir };
}

/// Opens an existing `<home>/intercom/v2/<scope>/` read-only without creating
/// directories, returning `null` if any component does not exist.
pub fn openScopeFolderReadOnly(io: Io, home: Io.Dir, scope: []const u8) OpenFolderError!?Io.Dir {
    if (!sys.validScope(scope)) return error.InvalidScope;
    var intercom_dir = sys.openPrivateDirAt(home, folder_name) catch |err| return if (err == error.FileNotFound) null else err;
    defer intercom_dir.close(io);
    var v2_dir = sys.openPrivateDirAt(intercom_dir, v2_dir_name) catch |err| return if (err == error.FileNotFound) null else err;
    defer v2_dir.close(io);
    return sys.openPrivateDirAt(v2_dir, scope) catch |err| return if (err == error.FileNotFound) null else err;
}

/// The sanitized hostname of this computer, guaranteed to be stored in `buf`
/// (falls back to `"unknown"` copied into `buf`).
pub fn hostName(buf: *[contact_mod.max_host_bytes]u8) []const u8 {
    if (comptime !sys.supported) {
        const fallback = "unknown";
        @memcpy(buf[0..fallback.len], fallback);
        return buf[0..fallback.len];
    }
    var raw_buf: [contact_mod.max_host_bytes]u8 = undefined;
    const raw = sys.hostName(&raw_buf);
    return contact_mod.recordHost(raw, buf);
}

/// Unlinks `<stem>.json` and `<stem>.lock` inside `dir` (allocation-free, for
/// exit/close-hook cleanup).
pub fn unlinkOfferStem(dir: Io.Dir, stem: []const u8) void {
    var name_buf: [name_buffer_bytes]u8 = undefined;
    for ([_][]const u8{ record_suffix, lock_suffix }) |ext| {
        const name = std.mem.print(&name_buf, "{s}{s}", .{ stem, ext }) catch continue;
        sys.unlinkAt(dir, name);
    }
}

const TakeError = error{ Busy, InvalidId, FileLocksUnsupported } ||
    sys.PrivateDirError || sys.LockError || sys.RenameError || Io.Dir.Iterator.Error;
const WriteError = error{ IdMismatch, Invalid, RecordTooLarge } ||
    sys.PrivateDirError || sys.RenameError || error{WriteFailed};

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

    /// Takes an exclusive nonced lock for `id` in `dir`, serialized behind a
    /// non-unlinked `.take.lock` to prevent concurrent dual-owner TOCTOU.
    /// Returns `error.Busy` if another launch holds an active lock for `id` or
    /// is mid-take.
    pub fn take(io: Io, dir: Io.Dir, id: []const u8) TakeError!Offer {
        if (!contact_mod.validId(id)) return error.InvalidId;
        var tmp_dir = try sys.openOrCreatePrivateDirAt(dir, tmp_dir_name);
        defer tmp_dir.close(io);

        // Non-unlinked scope-level mutex file serializing hasLiveLockForId -> renameAt.
        const take_lock = try sys.openOrCreateRegularAt(tmp_dir, take_lock_name, 0o600);
        defer take_lock.close(io);
        switch (try sys.tryLock(take_lock, true)) {
            .acquired => {},
            .busy => return error.Busy,
            .unsupported => return error.FileLocksUnsupported,
        }
        if (!sys.stillAt(tmp_dir, take_lock, take_lock_name) or !sys.dirStillAt(dir, tmp_dir, tmp_dir_name)) return error.Busy;

        var nonce: [nonce_bytes]u8 = undefined;
        sys.randomHex16(io, &nonce);
        var name_buf: [name_buffer_bytes]u8 = undefined;
        const lock_name = formatName(&name_buf, id, &nonce, lock_suffix);

        const file = try sys.createExclusiveAt(tmp_dir, lock_name, true, 0o600);
        errdefer {
            if (sys.stillAt(tmp_dir, file, lock_name)) sys.unlinkAt(tmp_dir, lock_name);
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

        var tmp_dir = try sys.openOrCreatePrivateDirAt(dir, tmp_dir_name);
        defer tmp_dir.close(io);
        var name_buf: [name_buffer_bytes]u8 = undefined;
        const json_name = formatName(&name_buf, self.chatId(), &self.nonce, record_suffix);
        var rand16: [16]u8 = undefined;
        sys.randomHex16(io, &rand16);
        var tmp_buf: [tmp_name_buffer_bytes]u8 = undefined;
        const tmp_name = std.mem.print(&tmp_buf, "{s}.{s}.{s}{s}{s}", .{ self.chatId(), &self.nonce, &rand16, record_suffix, tmp_suffix }) catch return error.Invalid;
        var created_tmp = false;
        errdefer if (created_tmp) sys.unlinkAt(tmp_dir, tmp_name);
        {
            const temp = try sys.createExclusiveAt(tmp_dir, tmp_name, false, 0o600);
            created_tmp = true;
            defer temp.close(io);
            try sys.writeAll(temp, payload);
        }
        var lock_buf: [name_buffer_bytes]u8 = undefined;
        const lock_name = formatName(&lock_buf, self.chatId(), &self.nonce, lock_suffix);
        if (!sys.stillAt(dir, self.lock, lock_name)) return error.FileNotFound;
        // No fsync needed: offers are only live while their flock is held, and power loss releases all locks.
        try sys.renameAt(tmp_dir, tmp_name, dir, json_name);
        created_tmp = false;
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
    /// payload, or missing lock. Non-record entries are ignored without counting.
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
    /// serialized behind `.tmp/.prune.lock`, verified under `LOCK_SH|LOCK_NB`
    /// and `stillAt`, and unlinked, and `.tmp/` entries older than 60s are swept.
    prune_stale: bool = false,
    /// Current Unix wall time in milliseconds (used to age `.tmp/` entries when
    /// `prune_stale` is true; `0` disables `.tmp/` sweeping).
    now_ms: i64 = 0,
};

const ParsedName = struct {
    id: []const u8,
    nonce: [nonce_bytes]u8,
};

/// Parses `<id>.<nonce16><suffix>` right-to-left so session ids containing dots
/// remain unambiguous.
fn parseName(name: []const u8, comptime suffix: []const u8) ?ParsedName {
    if (!std.mem.endsWith(u8, name, suffix)) return null;
    const stem = name[0 .. name.len - suffix.len];
    const dot = std.mem.findScalarLast(u8, stem, '.') orelse return null;
    const id = stem[0..dot];
    const nonce_slice = stem[dot + 1 ..];
    if (nonce_slice.len != nonce_bytes or !sys.validHexLower(nonce_slice)) return null;
    if (!contact_mod.validId(id)) return null;
    var nonce: [nonce_bytes]u8 = undefined;
    @memcpy(&nonce, nonce_slice);
    return .{ .id = id, .nonce = nonce };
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
            const raw_stem = entry.name[0 .. entry.name.len - record_suffix.len];
            if (!seen_records.contains(raw_stem)) {
                const stem = try arena.dupe(u8, raw_stem);
                try record_stems.append(arena, stem);
                try seen_records.put(arena, stem, {});
            }
        } else if (options.prune_stale and parseName(entry.name, lock_suffix) != null) {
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
    var prune_lock: PruneLock = .{};
    defer prune_lock.release(io);

    var scratch_state: std.heap.ArenaAllocator = .init(alloc);
    defer scratch_state.deinit();
    for (record_stems.items) |stem| {
        _ = scratch_state.reset(.retain_capacity);
        const dot = std.mem.findScalarLast(u8, stem, '.').?;
        const id = stem[0..dot];
        var nonce: [nonce_bytes]u8 = undefined;
        @memcpy(&nonce, stem[dot + 1 ..]);
        switch (try readOne(scratch_state.allocator(), io, dir, id, &nonce, options, &prune_lock)) {
            .found => |contact| {
                const gop = try winners.getOrPut(arena, id);
                if (!gop.found_existing or isNewer(contact, &nonce, gop.value_ptr.contact, &gop.value_ptr.nonce)) {
                    const cloned = try cloneContact(arena, contact);
                    gop.key_ptr.* = cloned.id;
                    gop.value_ptr.* = .{ .contact = cloned, .nonce = nonce };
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
            if (!prune_lock.ensure(io, dir, true)) break;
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

fn cloneContact(arena: Allocator, c: Contact) Allocator.Error!Contact {
    return .{
        .id = try arena.dupe(u8, c.id),
        .title = try arena.dupe(u8, c.title),
        .folder = try arena.dupe(u8, c.folder),
        .mode = try arena.dupe(u8, c.mode),
        .state = c.state,
        .activity_ms = c.activity_ms,
        .pid = c.pid,
        .started_ms = c.started_ms,
        .host = try arena.dupe(u8, c.host),
        .blocked = c.blocked,
        .doorbell = if (c.doorbell) |s| try arena.dupe(u8, s) else null,
    };
}

/// Lazily acquired exclusive scope-wide lock at `.tmp/.prune.lock` that
/// serializes mutating pruners so they never take `LOCK_EX` on contact locks.
const PruneLock = struct {
    file: ?Io.File = null,
    attempted: bool = false,

    fn ensure(self: *PruneLock, io: Io, dir: Io.Dir, create_tmp_dir: bool) bool {
        if (self.file != null) return true;
        if (self.attempted) return false;
        self.attempted = true;
        const tmp_dir = if (create_tmp_dir)
            sys.openOrCreatePrivateDirAt(dir, tmp_dir_name) catch return false
        else
            sys.openPrivateDirAt(dir, tmp_dir_name) catch return false;
        defer tmp_dir.close(io);
        const f = sys.openOrCreateRegularAt(tmp_dir, prune_lock_name, 0o600) catch return false;
        const state = sys.tryLock(f, true) catch {
            f.close(io);
            return false;
        };
        if (state != .acquired or !sys.stillAt(tmp_dir, f, prune_lock_name) or !sys.dirStillAt(dir, tmp_dir, tmp_dir_name)) {
            f.close(io);
            return false;
        }
        self.file = f;
        return true;
    }

    fn release(self: *PruneLock, io: Io) void {
        if (self.file) |f| {
            f.close(io);
            self.file = null;
        }
    }
};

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
    prune_lock: *PruneLock,
) Allocator.Error!Read {
    var lock_buf: [name_buffer_bytes]u8 = undefined;
    var json_buf: [name_buffer_bytes]u8 = undefined;
    var raw_buf: [contact_mod.max_record_bytes + 1]u8 = undefined;
    const lock_name = formatName(&lock_buf, id, nonce, lock_suffix);
    const json_name = formatName(&json_buf, id, nonce, record_suffix);

    // Open O_RDONLY + LOCK_SH (never take LOCK_EX on an existing contact lock,
    // which is reserved for `Offer.take` so concurrent probes never observe a
    // stale record as live).
    const lock = sys.openRegularAt(dir, lock_name, false) catch |err| return switch (err) {
        error.FileNotFound => if (options.prune_stale and options.now_ms > 0)
            try pruneOrphanRecord(arena, io, dir, json_name, lock_name, options.host, @as(i128, options.now_ms) * std.time.ns_per_ms, prune_lock, &raw_buf)
        else
            .skipped,
        else => .unreadable,
    };
    defer lock.close(io);

    const lock_state = sys.tryLock(lock, false) catch return .unreadable;
    switch (lock_state) {
        .unsupported => return .unreadable,
        .acquired => {
            const json_file = sys.openRegularAt(dir, json_name, false) catch |err| return switch (err) {
                error.FileNotFound => blk: {
                    if (options.prune_stale and prune_lock.ensure(io, dir, true) and sys.stillAt(dir, lock, lock_name)) {
                        if (sys.statAtNoFollow(dir.handle, json_name)) |_| {} else |stat_err| {
                            if (stat_err == error.FileNotFound) sys.unlinkAt(dir, lock_name);
                        }
                    }
                    break :blk .gone;
                },
                else => .unreadable,
            };
            defer json_file.close(io);

            switch (try classifyOpenRecord(arena, json_file, options.host, &raw_buf)) {
                .local => {},
                .missing => return .gone,
                .foreign, .incompatible, .invalid => return .skipped,
                .unreadable => return .unreadable,
            }
            if (!options.prune_stale) return .stale;
            if (!prune_lock.ensure(io, dir, true)) return .stale;
            if (!sys.stillAt(dir, lock, lock_name) or !sys.stillAt(dir, json_file, json_name)) return .skipped;
            if (sys.unlinkAtStatus(dir, json_name) == .failed) return .unreadable;
            if (sys.stillAt(dir, lock, lock_name)) sys.unlinkAt(dir, lock_name);
            return .stale;
        },
        .busy => {},
    }

    const file = sys.openRegularAt(dir, json_name, false) catch |err| return switch (err) {
        error.FileNotFound => .gone,
        else => .unreadable,
    };
    defer file.close(io);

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

const RecordHostKind = enum { local, foreign, incompatible, invalid, missing, unreadable };

fn classifyOpenRecord(
    arena: Allocator,
    file: Io.File,
    local_host: []const u8,
    raw_buf: *[contact_mod.max_record_bytes + 1]u8,
) Allocator.Error!RecordHostKind {
    const bytes = sys.readFileLimited(file, raw_buf, contact_mod.max_record_bytes) catch |err| return switch (err) {
        error.StreamTooLong => .invalid,
        error.ReadFailed => .unreadable,
    };
    const contact = contact_mod.decode(arena, bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Incompatible => .incompatible,
        error.Invalid => .invalid,
    };
    return if (std.mem.eql(u8, contact.host, local_host)) .local else .foreign;
}

/// Unlinks a lockless orphan `.json` only after it has aged past `tmp_ttl_ns`,
/// decoded as a local-host v1 record, and been re-verified to have no paired
/// `.lock` and remain at the same `(dev, ino)`.
fn pruneOrphanRecord(
    arena: Allocator,
    io: Io,
    dir: Io.Dir,
    json_name: []const u8,
    lock_name: []const u8,
    local_host: []const u8,
    now_ns: i128,
    prune_lock: *PruneLock,
    raw_buf: *[contact_mod.max_record_bytes + 1]u8,
) Allocator.Error!Read {
    const file = sys.openRegularAt(dir, json_name, false) catch |err| return switch (err) {
        error.FileNotFound => .gone,
        else => .skipped,
    };
    defer file.close(io);
    const info = sys.statFd(file.handle) catch return .skipped;
    if (now_ns -| @max(info.mtime_ns, info.ctime_ns) < tmp_ttl_ns) return .skipped;
    if (try classifyOpenRecord(arena, file, local_host, raw_buf) != .local) return .skipped;
    if (!prune_lock.ensure(io, dir, true)) return .skipped;
    if (sys.statAtNoFollow(dir.handle, lock_name)) |_| {
        return .skipped;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return .skipped,
    }
    if (!sys.stillAt(dir, file, json_name)) return .skipped;
    sys.unlinkAt(dir, json_name);
    return .stale;
}

fn hasLiveLockForId(io: Io, dir: Io.Dir, id: []const u8) Io.Dir.Iterator.Error!bool {
    var it = dir.iterate();
    var scanned: usize = 0;
    while (try it.next(io)) |entry| {
        if (scanned == max_scan_files) return true;
        scanned += 1;
        const parsed = parseName(entry.name, lock_suffix) orelse continue;
        if (!std.mem.eql(u8, parsed.id, id)) continue;
        const lock = sys.openRegularAt(dir, entry.name, false) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return true,
        };
        defer lock.close(io);
        const state = sys.tryLock(lock, false) catch return true;
        if (state == .busy or state == .unsupported) return true;
    }
    return false;
}

/// Returns `true` only when some `<id>.<nonce16>.lock` in `dir` is held
/// exclusively (`.busy` on `LOCK_SH | LOCK_NB`). Returns `false` otherwise so
/// crashed (`kill -9`) watchers are pruned.
pub fn hasBusyLockForId(io: Io, dir: Io.Dir, id: []const u8) bool {
    if (comptime !sys.supported) return false;
    if (!contact_mod.validId(id)) return false;
    var it = dir.iterate();
    var scanned: usize = 0;
    while (it.next(io) catch return false) |entry| {
        if (scanned == max_scan_files) break;
        scanned += 1;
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
    var lock_buf: [name_buffer_bytes]u8 = undefined;
    var json_buf: [name_buffer_bytes]u8 = undefined;
    const lock_name = std.mem.print(&lock_buf, "{s}{s}", .{ stem, lock_suffix }) catch return;
    const json_name = std.mem.print(&json_buf, "{s}{s}", .{ stem, record_suffix }) catch return;
    // Probe with O_RDONLY + LOCK_SH (callers hold `.tmp/.prune.lock` exclusively)
    // so concurrent liveness probes never mistake an orphan lock for live.
    const lock = sys.openRegularAt(dir, lock_name, false) catch return;
    defer lock.close(io);
    const state = sys.tryLock(lock, false) catch return;
    if (state != .acquired) return;
    if (sys.statAtNoFollow(dir.handle, json_name)) |_| {
        return;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return,
    }
    if (!sys.stillAt(dir, lock, lock_name)) return;
    sys.unlinkAt(dir, lock_name);
}

fn sweepTmp(io: Io, dir: Io.Dir, now_ns: i128) void {
    var tmp_dir = sys.openPrivateDirAt(dir, tmp_dir_name) catch return;
    defer tmp_dir.close(io);
    var it = tmp_dir.iterate();
    var scanned: usize = 0;
    while (it.next(io) catch null) |entry| {
        if (scanned == max_scan_files) break;
        scanned += 1;
        if (std.mem.eql(u8, entry.name, take_lock_name) or std.mem.eql(u8, entry.name, prune_lock_name)) continue;
        const is_lock = std.mem.endsWith(u8, entry.name, lock_suffix);
        const is_json = std.mem.endsWith(u8, entry.name, record_suffix);
        const is_tmp = std.mem.endsWith(u8, entry.name, tmp_suffix);
        if (!is_lock and !is_json and !is_tmp) continue;
        const info = sys.statAtNoFollow(tmp_dir.handle, entry.name) catch continue;
        if (!sys.isRegularOwnedSingleLink(info)) continue;
        if (now_ns -| @max(info.mtime_ns, info.ctime_ns) < tmp_ttl_ns) continue;
        if (is_lock) {
            const lock = sys.openRegularAt(tmp_dir, entry.name, false) catch continue;
            defer lock.close(io);
            if ((sys.tryLock(lock, false) catch .busy) != .acquired) continue;
            if (!sys.stillAt(tmp_dir, lock, entry.name)) continue;
            sys.unlinkAt(tmp_dir, entry.name);
        } else {
            sys.unlinkAt(tmp_dir, entry.name);
        }
    }
}

fn formatName(buf: *[name_buffer_bytes]u8, id: []const u8, nonce: *const [nonce_bytes]u8, comptime suffix: []const u8) []const u8 {
    @memcpy(buf[0..id.len], id);
    buf[id.len] = '.';
    @memcpy(buf[id.len + 1 ..][0..nonce_bytes], nonce);
    @memcpy(buf[id.len + 1 + nonce_bytes ..][0..suffix.len], suffix);
    return buf[0 .. id.len + 1 + nonce_bytes + suffix.len];
}

/// Fixed byte overhead around `fx_home` and `local_scope` in a doorbell socket path.
const doorbell_path_overhead = ("/" ++ folder_name ++ "/" ++ v2_dir_name ++ "/").len + doorbell.primary_suffix_len;

/// Findings and repair counts returned by `auditOrRepair`.
pub const DoctorReport = struct {
    bad_permissions: usize = 0,
    oversized_socket_path: bool = false,
    stale_contacts: usize = 0,
    orphan_spool_files: usize = 0,
    removed_contacts: usize = 0,
    removed_orphans: usize = 0,
};

fn isOversizedSocketPath(fx_home: []const u8, local_scope: []const u8) bool {
    return fx_home.len +| doorbell_path_overhead +| local_scope.len > contact_mod.max_doorbell_bytes;
}

/// Inspects `<fx_home>`, `<fx_home>/intercom/`, `<fx_home>/intercom/v2/`, and
/// `<fx_home>/intercom/v2/<local_scope>/` (including `.tmp/`, `d/`, and spool
/// subdirectories) without creating directories or following symlinks on the
/// inspected leaves. When `repair` is true and no inspected directory has unsafe
/// permissions (`0o077 != 0`), wrong ownership, symlinks, or non-directory
/// collisions, removes only stale unlocked `local_host` contact pairs and aged,
/// owned, lock-guarded orphan spool entries under `local_scope`. Never runs
/// `chmod`, never touches live `flock`-locked contacts or foreign scopes, never
/// removes unread `new/` mail, and never unlinks `drain.lock` or `.retire.lock`
/// in place.
pub fn auditOrRepair(io: Io, fx_home: []const u8, local_scope: []const u8, local_host: []const u8, repair: bool) DoctorReport {
    return auditOrRepairAt(io, fx_home, local_scope, local_host, repair, Io.Clock.real.now(io).toNanoseconds());
}

fn auditOrRepairAt(io: Io, fx_home: []const u8, local_scope: []const u8, local_host: []const u8, repair: bool, now_ns: i128) DoctorReport {
    var report: DoctorReport = .{};
    if (comptime !sys.supported) return report;
    if (!Io.Dir.path.isAbsolute(fx_home) or !sys.validScope(local_scope)) return report;

    const trimmed_home = std.mem.trimEnd(u8, fx_home, "/");
    if (trimmed_home.len == 0) {
        report.bad_permissions += 1;
        return report;
    }
    const parent_path = Io.Dir.path.dirname(trimmed_home) orelse "/";
    const root_name = Io.Dir.path.basename(trimmed_home);
    if (root_name.len == 0) {
        report.bad_permissions += 1;
        return report;
    }

    const parent_dir = Io.Dir.openDirAbsolute(io, parent_path, .{ .iterate = true }) catch return report;
    defer parent_dir.close(io);
    const home_entry = sys.openInspectedDirAt(parent_dir, root_name, &report.bad_permissions) orelse return report;
    const home_dir = home_entry.dir;
    defer home_dir.close(io);

    const intercom_entry = sys.openInspectedDirAt(home_dir, folder_name, &report.bad_permissions) orelse return report;
    const intercom_dir = intercom_entry.dir;
    defer intercom_dir.close(io);

    const v2_entry = sys.openInspectedDirAt(intercom_dir, v2_dir_name, &report.bad_permissions) orelse return report;
    const v2_dir = v2_entry.dir;
    defer v2_dir.close(io);

    report.oversized_socket_path = isOversizedSocketPath(fx_home, local_scope);

    const scope_entry = sys.openInspectedDirAt(v2_dir, local_scope, &report.bad_permissions) orelse return report;
    const scope_dir = scope_entry.dir;
    defer scope_dir.close(io);

    if (sys.openInspectedDirAt(scope_dir, tmp_dir_name, &report.bad_permissions)) |d| d.dir.close(io);
    if (sys.openInspectedDirAt(scope_dir, doorbell.dir_name, &report.bad_permissions)) |d| d.dir.close(io);

    // Fail closed (RULES S1): never mutate under a group/other-accessible or unsafe ancestor.
    const can_repair = repair and report.bad_permissions == 0;
    auditContacts(io, scope_dir, local_host, can_repair, &report);

    const spool_report = spool.auditOrRepairScope(io, scope_dir, can_repair, now_ns);
    report.bad_permissions += spool_report.bad_permissions;
    report.orphan_spool_files += spool_report.orphans;
    report.removed_orphans += spool_report.removed;
    return report;
}

const ContactAuditOutcome = enum { none, stale, removed };

fn auditContacts(io: Io, scope_dir: Io.Dir, local_host: []const u8, can_repair: bool, report: *DoctorReport) void {
    var raw_buf: [contact_mod.max_record_bytes + 1]u8 = undefined;
    var decode_buf: [contact_mod.max_record_bytes * 4]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&decode_buf);
    var prune_lock: PruneLock = .{};
    defer prune_lock.release(io);

    var it = scope_dir.iterate();
    var scanned: usize = 0;
    while (it.next(io) catch null) |entry| {
        if (scanned == max_scan_files) break;
        scanned += 1;
        const parsed = parseName(entry.name, record_suffix) orelse continue;
        switch (auditOneContact(io, scope_dir, entry.name, parsed.id, &parsed.nonce, local_host, can_repair, &prune_lock, &fba, &raw_buf)) {
            .none => {},
            .stale => report.stale_contacts += 1,
            .removed => {
                report.stale_contacts += 1;
                report.removed_contacts += 1;
            },
        }
    }
}

fn auditOneContact(
    io: Io,
    scope_dir: Io.Dir,
    json_name: []const u8,
    id: []const u8,
    nonce: *const [nonce_bytes]u8,
    local_host: []const u8,
    can_repair: bool,
    prune_lock: *PruneLock,
    fba: *std.heap.FixedBufferAllocator,
    raw_buf: *[contact_mod.max_record_bytes + 1]u8,
) ContactAuditOutcome {
    var lock_buf: [name_buffer_bytes]u8 = undefined;
    const lock_name = formatName(&lock_buf, id, nonce, lock_suffix);

    const lock = sys.openRegularAt(scope_dir, lock_name, false) catch return .none;
    defer lock.close(io);

    const lock_state = sys.tryLock(lock, false) catch return .none;
    if (lock_state != .acquired) return .none;

    const json_file = sys.openRegularAt(scope_dir, json_name, false) catch return .none;
    defer json_file.close(io);

    fba.reset();
    const kind = classifyOpenRecord(fba.allocator(), json_file, local_host, raw_buf) catch return .none;
    if (kind != .local) return .none;
    if (!can_repair) return .stale;
    if (!prune_lock.ensure(io, scope_dir, false)) return .stale;
    if (!sys.stillAt(scope_dir, lock, lock_name) or !sys.stillAt(scope_dir, json_file, json_name)) return .none;

    const json_status = sys.unlinkAtStatus(scope_dir, json_name);
    if (json_status == .failed) return .stale;
    const lock_removed = if (sys.stillAt(scope_dir, lock, lock_name)) sys.tryUnlinkAt(scope_dir, lock_name) else false;
    return if (json_status == .removed or lock_removed) .removed else .none;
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
    const scope_dirs = try openScopeFolder(testing.io, tmp.dir, "0123456789abcdef0123456789abcdef");
    defer scope_dirs.close(testing.io);
    const scope_dir = scope_dirs.scope;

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
    const scope_dirs = try openScopeFolder(testing.io, tmp.dir, "scope1");
    defer scope_dirs.close(testing.io);
    const scope_dir = scope_dirs.scope;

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

    try writeRaw(tmp.dir, "target.json", "{}");
    try tmp.dir.symLink(testing.io, "target.json", "symlink." ++ n ++ ".lock", .{});
    try writeRaw(tmp.dir, "symlink." ++ n ++ ".json", "{}");

    var res = try scan(testing.allocator, testing.io, tmp.dir, .{ .host = "studio" });
    defer res.deinit();
    try testing.expectEqual(@as(usize, 0), res.found.len);
    try testing.expectEqual(@as(usize, 2), res.unreadable.len);
    try testing.expectEqual(@as(usize, 1), res.skipped);
    try testing.expect(exists(tmp.dir, "dirlock." ++ n ++ ".json"));
}

test "openScopeFolderReadOnly does not create missing folders" {
    if (comptime !sys.supported) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try testing.expect((try openScopeFolderReadOnly(testing.io, tmp.dir, "missing")) == null);
    try testing.expect(!exists(tmp.dir, folder_name));
}

test "openScopeFolder creates 0700 directories" {
    if (comptime !sys.supported) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dirs = try openScopeFolder(testing.io, tmp.dir, "abcd1234");
    defer dirs.close(testing.io);
    const stat = try tmp.dir.statFile(testing.io, folder_name, .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o700), @backingInt(stat.permissions) & 0o777);
}

test "scan pruning fails closed on unreadable, foreign, future, oversized, and prune-locked records and preserves paired locks" {
    if (comptime !sys.supported) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const n = "0123456789abcdef";

    // Unlocked foreign-host record is skipped (not stale) regardless of prune_stale.
    var fc = sample("foreign");
    fc.host = "other-host";
    var fb: [1024]u8 = undefined;
    var fw: Io.Writer = .fixed(&fb);
    try contact_mod.encode(fc, &fw);
    try writeRaw(tmp.dir, "foreign." ++ n ++ ".lock", "");
    try writeRaw(tmp.dir, "foreign." ++ n ++ ".json", fw.buffered());

    // Unlocked future-version record is skipped and kept.
    try writeRaw(tmp.dir, "future." ++ n ++ ".lock", "");
    try writeRaw(tmp.dir, "future." ++ n ++ ".json", "{\"version\":2,\"id\":\"future\",\"host\":\"other-host\"}");

    // Unlocked unreadable record (directory at .json path) is unreadable and kept.
    try writeRaw(tmp.dir, "dirjson." ++ n ++ ".lock", "");
    try tmp.dir.createDir(testing.io, "dirjson." ++ n ++ ".json", .fromMode(0o700));

    // Unlocked oversized record maps StreamTooLong to .invalid -> .skipped (not .unreadable) and stays.
    var huge_buf: [contact_mod.max_record_bytes + 1]u8 = @splat(' ');
    huge_buf[0] = '{';
    try writeRaw(tmp.dir, "oversized." ++ n ++ ".lock", "");
    try writeRaw(tmp.dir, "oversized." ++ n ++ ".json", &huge_buf);

    // Unlocked local record held only under LOCK_SH is still stale and pruned
    // (LOCK_EX is reserved for Offer.take so probes never mistake stale locks for live).
    var lc = sample("shared");
    var lb: [1024]u8 = undefined;
    var lw: Io.Writer = .fixed(&lb);
    try contact_mod.encode(lc, &lw);
    const sh_lock = try sys.createExclusiveAt(tmp.dir, "shared." ++ n ++ ".lock", true, 0o600);
    defer sh_lock.close(testing.io);
    try testing.expect((try sys.tryLock(sh_lock, false)) == .acquired);
    try writeRaw(tmp.dir, "shared." ++ n ++ ".json", lw.buffered());

    // pruneOrphanLock does not delete a .lock whose paired .json exists on disk.
    pruneOrphanLock(testing.io, tmp.dir, "foreign." ++ n);
    try testing.expect(exists(tmp.dir, "foreign." ++ n ++ ".lock"));

    // Lockless aged local orphan .json is pruned, while lockless foreign orphan .json stays.
    lc.id = "orphanloc";
    var ob: [1024]u8 = undefined;
    var ow: Io.Writer = .fixed(&ob);
    try contact_mod.encode(lc, &ow);
    try writeRaw(tmp.dir, "orphanloc." ++ n ++ ".json", ow.buffered());
    try writeRaw(tmp.dir, "orphanfor." ++ n ++ ".json", fw.buffered());

    {
        var ro = try scan(testing.allocator, testing.io, tmp.dir, .{ .host = "studio" });
        defer ro.deinit();
        // Only `shared` is local-host unlocked; foreign/future/oversized/orphan* are skipped, dirjson is unreadable.
        try testing.expectEqual(@as(usize, 1), ro.stale.len);
        try testing.expectEqual(@as(usize, 1), ro.unreadable.len);
        try testing.expectEqual(@as(usize, 5), ro.skipped);
    }

    // Holding `.tmp/.prune.lock` exclusively prevents mutating prune without marking dead contacts live.
    {
        const tmp_sub = try sys.openOrCreatePrivateDirAt(tmp.dir, tmp_dir_name);
        defer tmp_sub.close(testing.io);
        const held_prune = try sys.openOrCreateRegularAt(tmp_sub, prune_lock_name, 0o600);
        defer held_prune.close(testing.io);
        try testing.expect((try sys.tryLock(held_prune, true)) == .acquired);

        var busy = try scan(testing.allocator, testing.io, tmp.dir, .{
            .host = "studio",
            .prune_stale = true,
            .now_ms = 4_000_000_000_000,
        });
        defer busy.deinit();
        try testing.expectEqual(@as(usize, 0), busy.found.len);
        try testing.expectEqual(@as(usize, 1), busy.stale.len);
        try testing.expect(exists(tmp.dir, "shared." ++ n ++ ".json"));
        try testing.expect(exists(tmp.dir, "shared." ++ n ++ ".lock"));
        try testing.expect(exists(tmp.dir, "orphanloc." ++ n ++ ".json"));
    }

    {
        var rw = try scan(testing.allocator, testing.io, tmp.dir, .{
            .host = "studio",
            .prune_stale = true,
            .now_ms = 4_000_000_000_000,
        });
        defer rw.deinit();
        try testing.expect(exists(tmp.dir, "foreign." ++ n ++ ".json"));
        try testing.expect(exists(tmp.dir, "foreign." ++ n ++ ".lock"));
        try testing.expect(exists(tmp.dir, "future." ++ n ++ ".json"));
        try testing.expect(exists(tmp.dir, "future." ++ n ++ ".lock"));
        try testing.expect(exists(tmp.dir, "dirjson." ++ n ++ ".json"));
        try testing.expect(exists(tmp.dir, "dirjson." ++ n ++ ".lock"));
        try testing.expect(exists(tmp.dir, "oversized." ++ n ++ ".json"));
        try testing.expect(exists(tmp.dir, "oversized." ++ n ++ ".lock"));
        try testing.expect(!exists(tmp.dir, "shared." ++ n ++ ".json"));
        try testing.expect(!exists(tmp.dir, "shared." ++ n ++ ".lock"));
        try testing.expect(!exists(tmp.dir, "orphanloc." ++ n ++ ".json"));
        try testing.expect(exists(tmp.dir, "orphanfor." ++ n ++ ".json"));
    }

    // Offer.write refuses to publish a .json after its .lock was unlinked.
    const scope_dirs = try openScopeFolder(testing.io, tmp.dir, "sc");
    defer scope_dirs.close(testing.io);
    var offer = try Offer.take(testing.io, scope_dirs.scope, "unlinked");
    defer offer.withdraw(testing.io, scope_dirs.scope);
    var stem_buf: [stem_buffer_bytes]u8 = undefined;
    unlinkOfferStem(scope_dirs.scope, offer.stem(&stem_buf));
    try testing.expectError(error.FileNotFound, offer.write(testing.io, scope_dirs.scope, sample("unlinked")));
    var jbuf: [name_buffer_bytes]u8 = undefined;
    try testing.expect(!exists(scope_dirs.scope, formatName(&jbuf, "unlinked", &offer.nonce, record_suffix)));
}

const contact_name_fuzz_buffer_bytes = 256;

fn fuzzRepeatedA(comptime count: usize, comptime suffix: []const u8) []const u8 {
    return comptime blk: {
        const prefix: [count]u8 = @splat('a');
        const out = prefix ++ suffix[0..suffix.len].*;
        break :blk &out;
    };
}

fn hexNonceFromU64(value: u64) [nonce_bytes]u8 {
    var raw: [8]u8 = undefined;
    std.mem.writeInt(u64, &raw, value, .big);
    return std.fmt.bytesToHex(raw, .lower);
}

fn fuzzTimestamp(smith: *std.testing.Smith) i64 {
    return switch (smith.valueRangeAtMost(u8, 0, 5)) {
        0 => 0,
        1 => 1,
        2 => -1,
        3 => std.math.maxInt(i64),
        4 => std.math.minInt(i64),
        else => smith.value(i64),
    };
}

fn fuzzNonce(smith: *std.testing.Smith) [nonce_bytes]u8 {
    return switch (smith.valueRangeAtMost(u8, 0, 5)) {
        0 => hexNonceFromU64(0),
        1 => hexNonceFromU64(1),
        2 => hexNonceFromU64(0x0123_4567_89ab_cdef),
        3 => hexNonceFromU64(std.math.maxInt(u64)),
        4 => hexNonceFromU64(smith.value(u64)),
        else => blk: {
            var raw: [nonce_bytes]u8 = undefined;
            std.mem.writeInt(u64, raw[0..8], smith.value(u64), .big);
            std.mem.writeInt(u64, raw[8..16], smith.value(u64), .big);
            break :blk raw;
        },
    };
}

fn fuzzContactName(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [contact_name_fuzz_buffer_bytes]u8 = undefined;
    const input = buffer[0..@intCast(smith.slice(&buffer))];
    const raw_nonce = smith.value(u64);
    const short_len = smith.valueRangeAtMost(u8, 0, 31);
    const ino = smith.value(u64);

    const suffixes = [_][]const u8{ record_suffix, lock_suffix, tmp_suffix };
    var matched: usize = 0;
    inline for (suffixes) |suffix| {
        if (parseName(input, suffix)) |parsed| {
            matched += 1;
            try testing.expect(contact_mod.validId(parsed.id));
            try testing.expect(sys.validHexLower(&parsed.nonce));
            try testing.expectEqual(@intFromPtr(input.ptr), @intFromPtr(parsed.id.ptr));
            try testing.expectEqual(parsed.id.len + 1 + nonce_bytes + suffix.len, input.len);
            var out: [name_buffer_bytes]u8 = undefined;
            const formatted = formatName(&out, parsed.id, &parsed.nonce, suffix);
            try testing.expectEqual(@intFromPtr(&out), @intFromPtr(formatted.ptr));
            try testing.expectEqualStrings(input, formatted);
        }
    }
    try testing.expect(matched <= 1);

    const hex_nonce = hexNonceFromU64(raw_nonce);
    var name_buf: [name_buffer_bytes]u8 = undefined;
    if (contact_mod.validId(input)) {
        try testing.expect(input.len >= 1 and input.len <= contact_mod.max_id_bytes);
        try testing.expect(input[0] != '.');
        try testing.expect(std.mem.findScalar(u8, input, '/') == null);
        try testing.expect(std.mem.findScalar(u8, input, 0) == null);
        inline for (suffixes) |suffix| {
            const formatted = formatName(&name_buf, input, &hex_nonce, suffix);
            const reparsed = parseName(formatted, suffix) orelse return error.TestUnexpectedResult;
            try testing.expectEqualStrings(input, reparsed.id);
            try testing.expectEqualStrings(&hex_nonce, &reparsed.nonce);
        }
        var bad_nonce = hex_nonce;
        const pos = short_len % nonce_bytes;
        bad_nonce[pos] = if (bad_nonce[pos] >= 'a' and bad_nonce[pos] <= 'f')
            bad_nonce[pos] - 'a' + 'A'
        else
            'g';
        const bad_name = std.mem.print(&name_buf, "{s}.{s}{s}", .{ input, &bad_nonce, record_suffix }) catch return error.TestUnexpectedResult;
        try testing.expect(parseName(bad_name, record_suffix) == null);
    } else if (input.len <= contact_mod.max_id_bytes) {
        inline for (suffixes) |suffix| {
            const bad_name = std.mem.print(&name_buf, "{s}.{s}{s}", .{ input, &hex_nonce, suffix }) catch return error.TestUnexpectedResult;
            try testing.expect(parseName(bad_name, suffix) == null);
        }
    }

    var short_uuid: [31]u8 = undefined;
    try testing.expect(sys.normalizeUuid32(input, short_uuid[0..short_len]) == null);
    var uuid_out: [32]u8 = undefined;
    if (sys.normalizeUuid32(input, &uuid_out)) |norm| {
        try testing.expectEqual(@as(usize, 32), norm.len);
        try testing.expectEqual(@intFromPtr(&uuid_out), @intFromPtr(norm.ptr));
        try testing.expect(sys.validHexLower(norm));
        try testing.expect(sys.validScope(norm));

        var again_buf: [32]u8 = undefined;
        const again = sys.normalizeUuid32(norm, &again_buf) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(norm, again);

        var dashed: [38]u8 = undefined;
        var di: usize = 0;
        for (norm, 0..) |c, idx| {
            if (idx == 8 or idx == 12 or idx == 16 or idx == 20) {
                dashed[di] = '-';
                di += 1;
            }
            dashed[di] = std.ascii.toUpper(c);
            di += 1;
        }
        dashed[36] = 0;
        dashed[37] = '\n';
        const from_dashed = sys.normalizeUuid32(&dashed, &again_buf) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(norm, from_dashed);

        try testing.expect(sys.normalizeUuid32(norm[0..31], &again_buf) == null);
        var too_long: [33]u8 = undefined;
        @memcpy(too_long[0..32], norm);
        too_long[32] = '0';
        try testing.expect(sys.normalizeUuid32(&too_long, &again_buf) == null);

        var scope_buf: [sys.max_scope_bytes]u8 = undefined;
        const linux_scope = std.mem.print(&scope_buf, "{s}-{d}", .{ norm, ino }) catch return error.TestUnexpectedResult;
        try testing.expectEqual(@intFromPtr(&scope_buf), @intFromPtr(linux_scope.ptr));
        try testing.expect(sys.validScope(linux_scope));
    }

    if (sys.validScope(input)) {
        try testing.expect(input.len >= 1 and input.len <= sys.max_scope_bytes);
        for (input) |c| {
            try testing.expect((c >= '0' and c <= '9') or (c >= 'a' and c <= 'z') or c == '-');
        }
    }

    const Entry = struct { contact: Contact, nonce: [nonce_bytes]u8 };
    var entries: [3]Entry = undefined;
    for (&entries, 0..) |*entry, idx| {
        var contact = sample("peer");
        contact.started_ms = fuzzTimestamp(smith);
        contact.activity_ms = fuzzTimestamp(smith);
        contact.pid = @intCast(idx + 1);
        contact.state = if (idx % 2 == 0) .idle else .working;
        entry.* = .{ .contact = contact, .nonce = fuzzNonce(smith) };
    }
    for (entries) |a| {
        try testing.expect(!isNewer(a.contact, &a.nonce, a.contact, &a.nonce));
        for (entries) |b| {
            const ab = isNewer(a.contact, &a.nonce, b.contact, &b.nonce);
            const ba = isNewer(b.contact, &b.nonce, a.contact, &a.nonce);
            if (ab) try testing.expect(!ba);
            const same_started = a.contact.started_ms == b.contact.started_ms;
            const same_activity = a.contact.activity_ms == b.contact.activity_ms;
            const same_key = same_started and same_activity and std.mem.eql(u8, &a.nonce, &b.nonce);
            try testing.expectEqual(same_key, !ab and !ba);
            if (a.contact.started_ms > b.contact.started_ms) {
                try testing.expect(ab);
            } else if (same_started and a.contact.activity_ms > b.contact.activity_ms) {
                try testing.expect(ab);
            } else if (same_started and same_activity and std.mem.order(u8, &a.nonce, &b.nonce) == .gt) {
                try testing.expect(ab);
            }
            for (entries) |c| {
                const bc = isNewer(b.contact, &b.nonce, c.contact, &c.nonce);
                const cb = isNewer(c.contact, &c.nonce, b.contact, &b.nonce);
                const ac = isNewer(a.contact, &a.nonce, c.contact, &c.nonce);
                const ca = isNewer(c.contact, &c.nonce, a.contact, &a.nonce);
                if (ab and bc) try testing.expect(ac);
                if (!ab and !ba and !bc and !cb) try testing.expect(!ac and !ca);
            }
        }
    }
}

test "an Intercom contact name, scope, and freshness order keep their laws on fuzzed bytes" {
    @setEvalBranchQuota(100_000);
    var scope_buf: [sys.max_scope_bytes]u8 = undefined;
    if (comptime sys.supported) {
        if (sys.scopeId(&scope_buf)) |scope| {
            try testing.expectEqual(@intFromPtr(&scope_buf), @intFromPtr(scope.ptr));
            try testing.expect(sys.validScope(scope));
            var scope_buf2: [sys.max_scope_bytes]u8 = undefined;
            const scope2 = sys.scopeId(&scope_buf2) orelse return error.TestUnexpectedResult;
            try testing.expectEqualStrings(scope, scope2);
        }
    } else {
        try testing.expect(sys.scopeId(&scope_buf) == null);
    }

    const fuzz_seed = @import("fuzz_seed");
    const seeds = fuzz_seed.slices(.{
        "",
        ".",
        "..",
        ".json",
        ".0123456789abcdef.json",
        "..0123456789abcdef.json",
        ".hidden.0123456789abcdef.json",
        "../escape.0123456789abcdef.json",
        "a/b.0123456789abcdef.json",
        "a\x00b.0123456789abcdef.json",
        "a.0123456789abcdef.json",
        "a.b.c.0123456789abcdef.lock",
        "a.b.c.0123456789abcdef.tmp",
        "a..0123456789abcdef.json",
        "a.0000000000000000.1111111111111111.json",
        "a.0123456789abcdef.fedcba9876543210.json.tmp",
        "a.0123456789ABCDEF.json",
        "a.0123456789abcde.json",
        "a.0123456789abcdef0.json",
        "a.0123456789abcdeg.json",
        fuzzRepeatedA(contact_mod.max_id_bytes, ""),
        fuzzRepeatedA(contact_mod.max_id_bytes + 1, ""),
        fuzzRepeatedA(contact_mod.max_id_bytes, ".0123456789abcdef.json"),
        fuzzRepeatedA(contact_mod.max_id_bytes + 1, ".0123456789abcdef.json"),
        fuzzRepeatedA(contact_mod.max_id_bytes, ".0123456789abcdef.lock"),
        fuzzRepeatedA(contact_mod.max_id_bytes, ".0123456789abcdef.tmp"),
        fuzzRepeatedA(contact_name_fuzz_buffer_bytes, ""),
        "01234567-89AB-CDEF-0123-456789ABCDEF\x00\n",
        "0123456789abcdef0123456789abcdef",
        "  \t----0123456789abcdef0123456789abcdef----\r\n",
        "0123456789abcdef0123456789abcde",
        "0123456789abcdef0123456789abcdef0",
        "0123456789abcdef0123456789abcdeg",
        "0123456789abcdef" ++ "\x00" ++ "0123456789abcdef",
        "0123456789abcdef0123456789abcdef-4026531836",
        fuzzRepeatedA(sys.max_scope_bytes, ""),
        fuzzRepeatedA(sys.max_scope_bytes + 1, ""),
        "Bad-Scope",
        "\xff\x00.",
    }) ++ [_][]const u8{
        // Distinct started_ms across i64 extremes (minInt, 0, maxInt) with max u64 inode.
        fuzz_seed.encode(&.{
            .{ .bytes = "01234567-89ab-cdef-0123-456789abcdef" },
            fuzz_seed.value(u64, 0x0123_4567_89ab_cdef),
            .{ .int = 31 },
            fuzz_seed.value(u64, std.math.maxInt(u64)),
            .{ .int = 4 },
            .{ .int = 3 },
            .{ .int = 3 },
            .{ .int = 0 },
            .{ .int = 0 },
            .{ .int = 0 },
            .{ .int = 3 },
            .{ .int = 4 },
            .{ .int = 0 },
        }),
        // Tied started_ms, tie-broken by activity_ms across minInt, -1, and maxInt.
        fuzz_seed.encode(&.{
            .{ .bytes = "peer-1" },
            fuzz_seed.value(u64, std.math.maxInt(u64)),
            .{ .int = 0 },
            fuzz_seed.value(u64, 0),
            .{ .int = 1 },
            .{ .int = 4 },
            .{ .int = 3 },
            .{ .int = 1 },
            .{ .int = 2 },
            .{ .int = 1 },
            .{ .int = 1 },
            .{ .int = 3 },
            .{ .int = 0 },
        }),
        // Tied started_ms and activity_ms, tie-broken by nonce16.
        fuzz_seed.encode(&.{
            .{ .bytes = "peer-2.0123456789abcdef.json" },
            fuzz_seed.value(u64, 0),
            .{ .int = 15 },
            fuzz_seed.value(u64, 4_026_531_836),
            .{ .int = 0 },
            .{ .int = 0 },
            .{ .int = 0 },
            .{ .int = 0 },
            .{ .int = 0 },
            .{ .int = 1 },
            .{ .int = 0 },
            .{ .int = 0 },
            .{ .int = 3 },
        }),
    };
    try fuzz_seed.expectSeedsReadWhole({}, fuzzContactName, &seeds);
    try std.testing.fuzz({}, fuzzContactName, .{
        .corpus = &(seeds ++ @import("fuzz_corpus").intercom_contact_name.*),
    });
}

test "the intercom_contact_name fuzz target's saved inputs fit its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").intercom_contact_name, contact_name_fuzz_buffer_bytes);
}

test "auditOrRepair is read-only on absent/read-only dirs and detects bad perms, symlinks, and oversized paths" {
    if (comptime !sys.supported) return error.SkipZigTest;
    const io = testing.io;
    const alloc = testing.allocator;

    const fit_len = contact_mod.max_doorbell_bytes - doorbell_path_overhead - "scope1".len;
    var fit_home: [fit_len]u8 = @splat('a');
    fit_home[0] = '/';
    var over_home: [fit_len + 1]u8 = @splat('a');
    over_home[0] = '/';
    try testing.expect(!isOversizedSocketPath(&fit_home, "scope1"));
    try testing.expect(isOversizedSocketPath(&over_home, "scope1"));

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(base);

    const missing = try Io.Dir.path.join(alloc, &.{ base, "missing" });
    defer alloc.free(missing);
    try testing.expectEqual(DoctorReport{}, auditOrRepair(io, missing, "scope1", "studio", false));
    try testing.expect(!exists(tmp.dir, "missing"));

    try tmp.dir.createDir(io, "ro", .fromMode(0o700));
    const ro_dir = try tmp.dir.openDir(io, "ro", .{ .iterate = true });
    defer {
        ro_dir.setPermissions(io, .fromMode(0o700)) catch {
            // Restore write bit so tmpDir cleanup can delete the directory.
        };
        ro_dir.close(io);
    }
    try ro_dir.setPermissions(io, .fromMode(0o500));
    const ro_path = try Io.Dir.path.join(alloc, &.{ base, "ro" });
    defer alloc.free(ro_path);
    try testing.expectEqual(DoctorReport{}, auditOrRepair(io, ro_path, "scope1", "studio", false));
    try testing.expect(!exists(ro_dir, "intercom"));

    try tmp.dir.createDir(io, "no-v2", .fromMode(0o700));
    const no_v2 = try tmp.dir.openDir(io, "no-v2", .{ .iterate = true });
    defer no_v2.close(io);
    try no_v2.createDir(io, "intercom", .fromMode(0o700));
    const no_v2_path = try Io.Dir.path.join(alloc, &.{ base, "no-v2" });
    defer alloc.free(no_v2_path);
    try testing.expectEqual(DoctorReport{}, auditOrRepair(io, no_v2_path, "scope1", "studio", false));
    const no_v2_ic = try no_v2.openDir(io, "intercom", .{ .iterate = true });
    defer no_v2_ic.close(io);
    try testing.expect(!exists(no_v2_ic, "v2"));

    try tmp.dir.createDir(io, "sym-home", .fromMode(0o700));
    const sym_home = try tmp.dir.openDir(io, "sym-home", .{ .iterate = true });
    defer sym_home.close(io);
    try sym_home.createDir(io, "real", .fromMode(0o700));
    try sym_home.symLink(io, "real", "intercom", .{});
    const sym_path = try Io.Dir.path.join(alloc, &.{ base, "sym-home" });
    defer alloc.free(sym_path);
    const sym_report = auditOrRepair(io, sym_path, "scope1", "studio", true);
    try testing.expectEqual(@as(usize, 1), sym_report.bad_permissions);
    try testing.expect(exists(sym_home, "intercom"));

    // Symlinked or 0o755 fx_home itself is rejected without following.
    try tmp.dir.symLink(io, "no-v2", "sym-root", .{});
    const sym_root_path = try Io.Dir.path.join(alloc, &.{ base, "sym-root" });
    defer alloc.free(sym_root_path);
    try testing.expectEqual(@as(usize, 1), auditOrRepair(io, sym_root_path, "scope1", "studio", true).bad_permissions);
    try testing.expectEqual(@as(usize, 1), auditOrRepair(io, "/", "scope1", "studio", false).bad_permissions);

    // Regular file standing in for `intercom` is counted as unsafe (not silently missing).
    try tmp.dir.createDir(io, "file-home", .fromMode(0o700));
    const file_home = try tmp.dir.openDir(io, "file-home", .{ .iterate = true });
    defer file_home.close(io);
    try writeRaw(file_home, "intercom", "not-a-dir");
    const file_home_path = try Io.Dir.path.join(alloc, &.{ base, "file-home" });
    defer alloc.free(file_home_path);
    try testing.expectEqual(@as(usize, 1), auditOrRepair(io, file_home_path, "scope1", "studio", false).bad_permissions);

    const long_seg_buf: [70]u8 = @splat('x');
    const long_seg: []const u8 = &long_seg_buf;
    try tmp.dir.createDir(io, long_seg, .fromMode(0o700));
    const long_dir = try tmp.dir.openDir(io, long_seg, .{ .iterate = true });
    defer long_dir.close(io);
    const long_ic = try sys.openOrCreatePrivateDirAt(long_dir, "intercom");
    defer long_ic.close(io);
    const long_v2 = try sys.openOrCreatePrivateDirAt(long_ic, "v2");
    defer long_v2.close(io);
    const long_path = try Io.Dir.path.join(alloc, &.{ base, long_seg });
    defer alloc.free(long_path);
    const long_report = auditOrRepair(io, long_path, "scope1", "studio", false);
    try testing.expect(long_report.oversized_socket_path);
    try testing.expectEqual(@as(usize, 0), long_report.bad_permissions);
}

test "auditOrRepair removes stale contacts and spool orphans while preserving live, unread, foreign, and lock files" {
    if (comptime !sys.supported) return error.SkipZigTest;
    const io = testing.io;
    const alloc = testing.allocator;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const fx_dir = try sys.openOrCreatePrivateDirAt(tmp.dir, "fx");
    defer {
        fx_dir.setPermissions(io, .fromMode(0o700)) catch {
            // Restore mode so tmpDir cleanup succeeds.
        };
        fx_dir.close(io);
    }
    const fx_path = try fx_dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(fx_path);

    const scope_dirs = try openScopeFolder(io, fx_dir, "scope1");
    defer scope_dirs.close(io);
    const scope_dir = scope_dirs.scope;

    var stale = try Offer.take(io, scope_dir, "stale-1");
    const stale_nonce = stale.nonce;
    try stale.write(io, scope_dir, sample("stale-1"));
    stale.lock.close(io);

    var live = try Offer.take(io, scope_dir, "live-1");
    const live_nonce = live.nonce;
    defer live.withdraw(io, scope_dir);
    try live.write(io, scope_dir, sample("live-1"));

    var foreign_host = try Offer.take(io, scope_dir, "foreign-1");
    const foreign_nonce = foreign_host.nonce;
    var foreign_contact = sample("foreign-1");
    foreign_contact.host = "other-host";
    try foreign_host.write(io, scope_dir, foreign_contact);
    foreign_host.lock.close(io);

    const foreign_scope_dirs = try openScopeFolder(io, fx_dir, "other-scope");
    defer foreign_scope_dirs.close(io);
    var remote = try Offer.take(io, foreign_scope_dirs.scope, "remote-1");
    const remote_nonce = remote.nonce;
    try remote.write(io, foreign_scope_dirs.scope, sample("remote-1"));
    remote.lock.close(io);

    const enq = try spool.enqueue(io, scope_dir, .{
        .msg_id = "0123456789abcdef0123456789abcdef",
        .source = .intercom,
        .from_id = "sender-a",
        .from_name = "round-yak",
        .from_mode = .auto,
        .to_id = "target-b",
        .sent_ms = 1_000,
        .hop = 0,
        .host = "studio",
        .body = "hello",
    }, 1_000);
    try testing.expectEqual(spool.EnqueueResult.queued, enq);

    var drain = spool.DrainSession.open(io, scope_dir, "target-b") orelse return error.TestUnexpectedResult;
    drain.close(io);

    const inbox_root = try scope_dir.openDir(io, "inbox", .{ .iterate = true });
    defer inbox_root.close(io);
    var hash_buf: [64]u8 = undefined;
    var found_hash = false;
    var iit = inbox_root.iterate();
    while (try iit.next(io)) |entry| {
        if (entry.name.len == 64 and sys.validHexLower(entry.name)) {
            @memcpy(&hash_buf, entry.name);
            found_hash = true;
            break;
        }
    }
    try testing.expect(found_hash);
    const inbox_dir = try inbox_root.openDir(io, &hash_buf, .{ .iterate = true });
    defer inbox_dir.close(io);
    const inbox_tmp = try inbox_dir.openDir(io, "tmp", .{ .iterate = true });
    defer inbox_tmp.close(io);
    try writeRaw(inbox_tmp, "orphan.tmp", "tmp");

    const gc_dir = try sys.openOrCreatePrivateDirAt(scope_dir, ".gc");
    defer gc_dir.close(io);
    const gc_sub = try sys.openOrCreatePrivateDirAt(gc_dir, "deadbeef.0123456789abcdef");
    defer gc_sub.close(io);
    try writeRaw(gc_sub, "inner.txt", "x");
    try writeRaw(gc_dir, "stray.tmp", "y");

    var stale_jbuf: [name_buffer_bytes]u8 = undefined;
    var stale_lbuf: [name_buffer_bytes]u8 = undefined;
    var live_jbuf: [name_buffer_bytes]u8 = undefined;
    var live_lbuf: [name_buffer_bytes]u8 = undefined;
    var foreign_jbuf: [name_buffer_bytes]u8 = undefined;
    var foreign_lbuf: [name_buffer_bytes]u8 = undefined;
    var remote_jbuf: [name_buffer_bytes]u8 = undefined;
    var remote_lbuf: [name_buffer_bytes]u8 = undefined;
    const stale_j = formatName(&stale_jbuf, "stale-1", &stale_nonce, record_suffix);
    const stale_l = formatName(&stale_lbuf, "stale-1", &stale_nonce, lock_suffix);
    const live_j = formatName(&live_jbuf, "live-1", &live_nonce, record_suffix);
    const live_l = formatName(&live_lbuf, "live-1", &live_nonce, lock_suffix);
    const foreign_j = formatName(&foreign_jbuf, "foreign-1", &foreign_nonce, record_suffix);
    const foreign_l = formatName(&foreign_lbuf, "foreign-1", &foreign_nonce, lock_suffix);
    const remote_j = formatName(&remote_jbuf, "remote-1", &remote_nonce, record_suffix);
    const remote_l = formatName(&remote_lbuf, "remote-1", &remote_nonce, lock_suffix);

    const ic_dir = try fx_dir.openDir(io, "intercom", .{ .iterate = true });
    defer {
        ic_dir.setPermissions(io, .fromMode(0o700)) catch {
            // Restore mode so tmpDir cleanup succeeds.
        };
        ic_dir.close(io);
    }
    // 0o755 (group/other-readable/executable) is rejected by 0o077 inspection and blocks repair.
    try ic_dir.setPermissions(io, .fromMode(0o755));
    const wide = auditOrRepair(io, fx_path, "scope1", "studio", true);
    try testing.expectEqual(@as(usize, 1), wide.bad_permissions);
    try testing.expectEqual(@as(usize, 0), wide.removed_contacts);
    try testing.expectEqual(@as(usize, 0), wide.removed_orphans);
    try testing.expectEqual(@as(u32, 0o755), (try sys.statFd(ic_dir.handle)).mode & 0o777);

    // Non-private fx_home itself is flagged and blocks repair.
    try ic_dir.setPermissions(io, .fromMode(0o700));
    try fx_dir.setPermissions(io, .fromMode(0o755));
    const wide_home = auditOrRepair(io, fx_path, "scope1", "studio", true);
    try testing.expectEqual(@as(usize, 1), wide_home.bad_permissions);
    try testing.expectEqual(@as(usize, 0), wide_home.removed_contacts);
    try testing.expectEqual(@as(usize, 0), wide_home.removed_orphans);
    try fx_dir.setPermissions(io, .fromMode(0o700));

    // Non-private `.tmp`, `d`, `new`, and `ack` are all inspected and reported.
    const scope_tmp = try scope_dir.openDir(io, tmp_dir_name, .{ .iterate = true });
    defer {
        scope_tmp.setPermissions(io, .fromMode(0o700)) catch {};
        scope_tmp.close(io);
    }
    const scope_d = try sys.openOrCreatePrivateDirAt(scope_dir, doorbell.dir_name);
    defer {
        scope_d.setPermissions(io, .fromMode(0o700)) catch {};
        scope_d.close(io);
    }
    const inbox_new = try inbox_dir.openDir(io, "new", .{ .iterate = true });
    defer {
        inbox_new.setPermissions(io, .fromMode(0o700)) catch {};
        inbox_new.close(io);
    }
    const inbox_ack = try inbox_dir.openDir(io, "ack", .{ .iterate = true });
    defer {
        inbox_ack.setPermissions(io, .fromMode(0o700)) catch {};
        inbox_ack.close(io);
    }
    try scope_tmp.setPermissions(io, .fromMode(0o755));
    try scope_d.setPermissions(io, .fromMode(0o755));
    try inbox_new.setPermissions(io, .fromMode(0o755));
    try inbox_ack.setPermissions(io, .fromMode(0o755));
    const wide_subs = auditOrRepair(io, fx_path, "scope1", "studio", true);
    try testing.expectEqual(@as(usize, 4), wide_subs.bad_permissions);
    try testing.expectEqual(@as(usize, 0), wide_subs.removed_contacts);
    try testing.expectEqual(@as(usize, 0), wide_subs.removed_orphans);
    try scope_tmp.setPermissions(io, .fromMode(0o700));
    try scope_d.setPermissions(io, .fromMode(0o700));
    try inbox_new.setPermissions(io, .fromMode(0o700));
    try inbox_ack.setPermissions(io, .fromMode(0o700));

    // At current time, 0-age `orphan.tmp` is preserved (only the 2 `.gc/` entries are orphans).
    const aged_ns: i128 = @as(i128, Io.Clock.real.now(io).toNanoseconds()) + 2 * std.time.ns_per_hour;
    const ro = auditOrRepair(io, fx_path, "scope1", "studio", false);
    try testing.expectEqual(@as(usize, 0), ro.bad_permissions);
    try testing.expectEqual(@as(usize, 1), ro.stale_contacts);
    try testing.expectEqual(@as(usize, 2), ro.orphan_spool_files);
    try testing.expectEqual(@as(usize, 0), ro.removed_contacts);
    try testing.expectEqual(@as(usize, 0), ro.removed_orphans);
    try testing.expect(exists(scope_dir, stale_j));
    try testing.expect(exists(scope_dir, stale_l));

    const ro_aged = auditOrRepairAt(io, fx_path, "scope1", "studio", false, aged_ns);
    try testing.expectEqual(@as(usize, 3), ro_aged.orphan_spool_files);

    const fixed_now = auditOrRepair(io, fx_path, "scope1", "studio", true);
    try testing.expectEqual(@as(usize, 0), fixed_now.bad_permissions);
    try testing.expectEqual(@as(usize, 1), fixed_now.stale_contacts);
    try testing.expectEqual(@as(usize, 1), fixed_now.removed_contacts);
    try testing.expectEqual(@as(usize, 2), fixed_now.orphan_spool_files);
    try testing.expectEqual(@as(usize, 2), fixed_now.removed_orphans);
    try testing.expect(exists(inbox_tmp, "orphan.tmp"));

    const fixed = auditOrRepairAt(io, fx_path, "scope1", "studio", true, aged_ns);
    try testing.expectEqual(@as(usize, 0), fixed.bad_permissions);
    try testing.expectEqual(@as(usize, 1), fixed.orphan_spool_files);
    try testing.expectEqual(@as(usize, 1), fixed.removed_orphans);

    try testing.expect(!exists(scope_dir, stale_j));
    try testing.expect(!exists(scope_dir, stale_l));
    try testing.expect(exists(scope_dir, live_j));
    try testing.expect(exists(scope_dir, live_l));
    try testing.expect(exists(scope_dir, foreign_j));
    try testing.expect(exists(scope_dir, foreign_l));
    try testing.expect(exists(foreign_scope_dirs.scope, remote_j));
    try testing.expect(exists(foreign_scope_dirs.scope, remote_l));
    try testing.expect(spool.hasPendingMail(io, scope_dir, "target-b"));
    try testing.expect(exists(inbox_dir, "drain.lock"));
    try testing.expect(!exists(inbox_tmp, "orphan.tmp"));
    try testing.expect(!exists(gc_dir, "deadbeef.0123456789abcdef"));
    try testing.expect(!exists(gc_dir, "stray.tmp"));

    const after = auditOrRepairAt(io, fx_path, "scope1", "studio", false, aged_ns);
    try testing.expectEqual(@as(usize, 0), after.bad_permissions);
    try testing.expectEqual(@as(usize, 0), after.stale_contacts);
    try testing.expectEqual(@as(usize, 0), after.orphan_spool_files);

    var held = spool.DrainSession.open(io, scope_dir, "target-b") orelse return error.TestUnexpectedResult;
    defer held.close(io);
    try writeRaw(inbox_tmp, "inflight.tmp", "tmp");
    const busy = auditOrRepairAt(io, fx_path, "scope1", "studio", true, aged_ns);
    try testing.expectEqual(@as(usize, 1), busy.orphan_spool_files);
    try testing.expectEqual(@as(usize, 0), busy.removed_orphans);
    try testing.expect(exists(inbox_tmp, "inflight.tmp"));
    try testing.expect(exists(inbox_dir, "drain.lock"));
}
