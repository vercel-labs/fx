//! Sign-in credentials the engine hands fx to keep (AUTH-21): one opaque blob per
//! server name and URL, so a changed URL never gets an old token. They live in
//! the macOS Keychain, or in a private file under `~/.fx/mcp-credentials/`.
//! Either way the directory's advisory lock is held while the store is read
//! and rewritten, so two fx processes don't overwrite each other's entries.
//! A store this fx can't read, damaged or saved by a newer fx, is never
//! written over. One fx refreshes a login at a time, under that login's
//! refresh lock. Why a login was dropped is kept beside the store, under the
//! same lock, while no login is saved under its key (`dropped_logins.zig`).
//!
//! Older stores are never read or taken over: v1's `credentials.json`, and
//! `credentials-v2.json` (Keychain item `FX_MCP_OAUTH_CREDENTIALS_V2`). Builds
//! from before version 2 of the document read a version-2 store as empty and
//! write it back, erasing every login in it, and fx processes still running
//! those builds keep refreshing the logins they hold in memory. A login
//! shared with them would be refreshed apart and signed out, so this store
//! starts empty, in files and a Keychain item no older fx opens, and each
//! server signs in once.
//!
//! TLA+ models: `tests/tla/mcp_host/Credentials.tla`; for logins shared between
//! processes, `tests/tla/mcp_host/SharedLogins.tla`; for processes running
//! older builds beside this one, `tests/tla/mcp_host/MixedBuilds.tla`; for how
//! long the Keychain store's lock is held and waited for,
//! `tests/tla/mcp_host/StoreLockBudget.tla`; and for how long another fx waits
//! for a login's refresh, `tests/tla/mcp_host/RefreshLease.tla`.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const native_keychain = @import("../hosts/native_keychain.zig");
const leased_lock = @import("../shared/leased_lock.zig");
const secret = @import("../auth/secret.zig");
const store_file = @import("../auth/store.zig");

/// Room for `Store.refusalText` and `Store.readFailure`.
pub const refusal_text_bytes = store_file.fix_text_bytes;
const json_decode = @import("../shared/json_decode.zig");
const dropped_logins = @import("dropped_logins.zig");
const login_words = @import("login_words.zig");

const Allocator = std.mem.Allocator;

const file_name = "credentials-v3.json";
/// Not `credentials.lock`, which older builds hold while they read and
/// rewrite their own stores: nothing here waits on them.
const lock_file_name = "credentials-v3.lock";
/// How long the file store waits for its lock: its work under it takes
/// milliseconds.
const lock_deadline_ms: u64 = 2_000;
/// The Keychain store's lock is leased (`Store.lock`): its holder stamps it
/// before each Keychain call, and the call ends within `call_budget_ms`, its
/// own timeout; a waiting fx gives up only `hold_slack_ms` after that.
const call_budget_ms: i64 = native_keychain.keychain_call_ms;
const hold_slack_ms: i64 = leased_lock.slack_ms;
const max_store_bytes: usize = 1024 * 1024;

pub const Backend = enum { keychain, file };

/// What a credential is saved under. A server from a workspace's `.mcp.json`
/// has its own, kept apart from the profile's and from other workspaces'
///: `workspace` is that workspace's root, null for every other server.
pub const Key = struct {
    name: []const u8,
    url: []const u8,
    workspace: ?[]const u8 = null,
    mod_name: ?[]const u8 = null,

    fn matches(k: Key, e: Entry) bool {
        return optEql(k.workspace, e.workspace) and optEql(k.mod_name, e.mod_name) and std.mem.eql(u8, e.name, k.name) and std.mem.eql(u8, e.url, k.url);
    }

    fn optEql(a: ?[]const u8, b: ?[]const u8) bool {
        return if (a) |av| (if (b) |bv| std.mem.eql(u8, av, bv) else false) else b == null;
    }
};

pub const Store = struct {
    /// The user's home directory, borrowed for the store's lifetime.
    home: []const u8,
    backend: Backend,

    pub fn selectBackendForNamespace(
        os_tag: std.Target.Os.Tag,
        disable_switch: ?[]const u8,
        custom_fx_home: bool,
        default_keychain_available: bool,
    ) Backend {
        return if (native_keychain.mayUseKeychainForNamespace(os_tag, disable_switch, custom_fx_home) and default_keychain_available)
            .keychain
        else
            .file;
    }

    pub fn selectBackend(
        os_tag: std.Target.Os.Tag,
        disable_switch: ?[]const u8,
        default_keychain_available: bool,
    ) Backend {
        return selectBackendForNamespace(os_tag, disable_switch, false, default_keychain_available);
    }

    /// The Keychain on macOS unless it is turned off, isolated by a custom
    /// `FX_HOME`, or unusable, else the file.
    pub fn detect(alloc: Allocator, home: []const u8) Store {
        const available = native_keychain.mayUseKeychain() and
            (native_keychain.userDefaultKeychainAvailable(alloc) catch false);
        return .{ .home = home, .backend = if (available) .keychain else .file };
    }

    /// Where the store is, for a message about one that can't be read: its
    /// file as fx names it, with `~` only under the home folder, held in
    /// `buffer`, or the Keychain item.
    pub fn place(s: Store, buffer: []u8) []const u8 {
        return switch (s.backend) {
            .file => store_file.placeOf(buffer, s.home, &.{ profile_paths.mcp_credentials_dir_name, file_name }),
            .keychain => "the Keychain item " ++ native_keychain.mcp_host_credentials_service_name,
        };
    }

    /// Why the store couldn't be written, for a notice: "<place> couldn't be
    /// written: <why>", held in `buffer`.
    pub fn writeFailure(s: Store, buffer: []u8, err: anyerror) []const u8 {
        var place_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        return std.mem.print(buffer, "{s} couldn't be written: {s}", .{ s.place(&place_buffer), cause(err, "write") }) catch "the saved MCP sign-ins couldn't be written";
    }

    /// Why the store couldn't be read, for a server's status: "<place>
    /// couldn't be read: <why>", held in `buffer`.
    pub fn readFailure(s: Store, buffer: []u8, err: anyerror) []const u8 {
        if (err == error.CredentialStoreUnreadable) if (s.refusalText(buffer)) |text| return text;
        var place_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        return std.mem.print(buffer, "{s} couldn't be read: {s}", .{ s.place(&place_buffer), cause(err, "read") }) catch "the saved MCP sign-ins couldn't be read";
    }

    /// Why fx does not read the store's file and what to do, held in
    /// `buffer`, or null when the store is not a file fx refuses.
    pub fn refusalText(s: Store, buffer: []u8) ?[]const u8 {
        if (s.backend != .file) return null;
        var root = std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(s.home), .{}) catch return null;
        defer root.close(io_mod.getIo());
        var fx_dir = root.openDir(io_mod.getIo(), profile_paths.rootName(), .{ .follow_symlinks = false }) catch return null;
        defer fx_dir.close(io_mod.getIo());
        var dir = fx_dir.openDir(io_mod.getIo(), profile_paths.mcp_credentials_dir_name, .{ .follow_symlinks = false }) catch return null;
        defer dir.close(io_mod.getIo());
        const why = store_file.refusalNow(dir, file_name, .secret) orelse return null;
        var place_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        return store_file.fixText(buffer, s.place(&place_buffer), why);
    }

    /// A store error in words, for an attempt to `verb` the store.
    fn cause(err: anyerror, comptime verb: []const u8) []const u8 {
        return switch (err) {
            // A store over fx's size limit is one fx can't read either.
            error.CredentialStoreUnreadable, error.StreamTooLong => "a newer fx saved it, or it's damaged",
            error.LockBusy => "another fx kept it busy",
            error.AccessDenied => "fx isn't allowed to " ++ verb ++ " it",
            error.PrivateStatePermissionsUnsupported => "its permissions let others read it, or fx can't make them private",
            error.DurablePathUnsafe => "it isn't a plain file",
            error.NoSpaceLeft, error.DiskQuota => "the disk is full",
            error.CredentialStoreTooLarge => "it would be larger than the " ++ std.fmt.comptimePrint("{d}", .{max_store_bytes / (1024 * 1024)}) ++ " MiB fx reads back",
            error.ReadOnlyFileSystem => "its disk is read-only",
            error.KeychainReadFailed, error.KeychainReadTimedOut, error.KeychainReplyTooLarge, error.KeychainWriteFailed, error.KeychainDeleteFailed => "the Keychain refused it or didn't answer",
            else => @errorName(err),
        };
    }

    /// The credential saved under `key`, or null, also when the store can't be
    /// read. The caller owns it and frees it with `secret.zeroAndFree`.
    pub fn get(s: Store, alloc: Allocator, key: Key) !?[]u8 {
        return s.lookup(alloc, key) catch |err| switch (err) {
            error.CredentialStoreUnreadable => null,
            else => err,
        };
    }

    /// `get`, except that a store it can't read fails with
    /// `error.CredentialStoreUnreadable`, so null means none is saved.
    pub fn lookup(s: Store, alloc: Allocator, key: Key) !?[]u8 {
        var locked = try s.lock();
        defer locked.release();
        var doc = try s.read(alloc, &locked);
        defer doc.deinit(alloc);
        const i = doc.find(key) orelse return null;
        return try alloc.dupe(u8, doc.entries.items[i].credential);
    }

    /// Every saved credential from one read of the store, so a host with
    /// many servers reads the Keychain once, not once per server. The
    /// caller frees it with `Snapshot.deinit`.
    pub fn snapshot(s: Store, alloc: Allocator) !Snapshot {
        var locked = try s.lock();
        defer locked.release();
        var doc = try s.read(alloc, &locked);
        errdefer doc.deinit(alloc);
        return .{ .doc = doc, .dropped = readDroppedOrEmpty(alloc, &locked.dir) };
    }

    /// The record of why the last login saved under `key` was dropped, or
    /// null; also when the records can't be read. It reads only the records
    /// file, under the store's lock, never the credentials (on macOS a
    /// Keychain call): the caller has just seen that no login is saved under
    /// `key`, so a record is the store's word on why. The record holds its own
    /// words. Paths that read every credential anyway use
    /// `Snapshot.droppedReason`.
    pub fn droppedRecord(s: Store, alloc: Allocator, key: Key) ?dropped_logins.Record {
        var locked = s.lock() catch |err| {
            debug_trace.logf("mcp", "MCP dropped login not read err={s}", .{@errorName(err)});
            return null;
        };
        defer locked.release();
        var doc = readDroppedOrEmpty(alloc, &locked.dir);
        defer doc.deinit(alloc);
        const record = doc.find(dropped_logins.keyHex(keyDigest(key))) orelse return null;
        return record.*;
    }

    /// Fails with `error.CredentialStoreUnreadable` when the store can't be
    /// read, so a sign-in can stop before it starts.
    pub fn check(s: Store, alloc: Allocator) !void {
        var locked = try s.lock();
        defer locked.release();
        var doc = try s.read(alloc, &locked);
        doc.deinit(alloc);
    }

    /// Saves `credential` under `key`, replacing any earlier one; an
    /// unreadable store fails with `error.CredentialStoreUnreadable`.
    pub fn put(s: Store, alloc: Allocator, key: Key, credential: []const u8) !void {
        var locked = try s.lock();
        defer locked.release();
        var doc = try s.read(alloc, &locked);
        defer doc.deinit(alloc);
        var entry = try Entry.of(alloc, key, credential);
        doc.entries.ensureUnusedCapacity(alloc, 1) catch |err| {
            entry.deinit(alloc);
            return err;
        };
        _ = doc.clear(alloc, key);
        doc.entries.appendAssumeCapacity(entry);
        try s.write(alloc, &locked, doc);
        clearDropped(alloc, &locked.dir, key);
    }

    /// Deletes the credential saved under `key`; false when there was none.
    /// An unreadable store fails with `error.CredentialStoreUnreadable`.
    pub fn remove(s: Store, alloc: Allocator, key: Key) !bool {
        var locked = try s.lock();
        defer locked.release();
        var doc = try s.read(alloc, &locked);
        defer doc.deinit(alloc);
        // A logout or a removed server ends the story of the last login too.
        clearDropped(alloc, &locked.dir, key);
        if (!doc.clear(alloc, key)) return false;
        try s.write(alloc, &locked, doc);
        return true;
    }

    /// Deletes the credential saved under `key` only if it is `own`, the
    /// digest of the one this process had, so one another fx saved since
    /// stays. Readers see the first entry of a key, so that is the one
    /// compared, and every entry of the key goes. False when none was deleted. When it deletes this process's
    /// own, `why` the login was dropped is recorded in the same step
    /// (`dropped_logins`, `tests/tla/mcp_host/SharedLogins.tla`
    /// `DroppedOnlyWhileNoLogin`). Nothing is recorded when the login was
    /// gone already, as after a logout, so the logout stays one
    /// (`LogoutLeavesNoRecord`), nor for a reason that drops no login.
    pub fn removeIfSame(s: Store, alloc: Allocator, key: Key, own: [32]u8, why: login_words.Reason) !bool {
        var locked = try s.lock();
        defer locked.release();
        var doc = try s.read(alloc, &locked);
        defer doc.deinit(alloc);
        const i = doc.find(key) orelse return false;
        if (!std.mem.eql(u8, &digest(doc.entries.items[i].credential), &own)) return false;
        _ = doc.clear(alloc, key);
        try s.write(alloc, &locked, doc);
        if (dropped_logins.Record.of(dropped_logins.keyHex(keyDigest(key)), why)) |record| recordDropped(alloc, &locked.dir, record);
        return true;
    }

    /// The refresh lock of the login saved under `key`, or null while another
    /// fx holds it: one fx refreshes a login at a time, and the others take
    /// what it saved. The lock goes with `release`, or with the process. It
    /// is leased: its holder stamps it now, and again with `restamp` before
    /// each step of the refresh (`refreshHolderStopped`).
    pub fn tryRefreshLock(s: Store, key: Key) !?Locked {
        var dir = try s.openDir();
        errdefer dir.close();
        const name = refreshLockName(key);
        const advisory = io_mod.acquireTimedAdvisoryLock(&dir, &name, 0) catch |err| switch (err) {
            error.LockBusy => {
                dir.close();
                return null;
            },
            else => return err,
        };
        const now = io_mod.awakeMilliTimestamp();
        leased_lock.writeStamp(advisory.file, now, "mcp");
        debug_trace.logf("mcp", "MCP refresh lock taken stamp={d}", .{now});
        return .{ .dir = dir, .lock = advisory, .lease = .{ .kind = .refresh, .stamp_ms = now } };
    }

    /// Whether an fx that began waiting at `started_ms` for the refresh lock
    /// of the login under `key` goes ahead without it: `hold_slack_ms` after
    /// both the holder's step, at most `step_ms` from its stamp, and the
    /// store's lease ran out. A holder waiting its turn for the store, or in
    /// a Keychain call, keeps the store's stamp fresh; one that gives up on
    /// the store stamps the refresh lock before the slack is over
    /// (`tests/tla/mcp_host/RefreshLease.tla` NoGoAheadPastLiveRefresher).
    pub fn refreshHolderStopped(s: Store, key: Key, started_ms: i64, step_ms: i64) bool {
        var dir = s.openDir() catch return true;
        defer dir.close();
        const name = refreshLockName(key);
        return refreshWaitExpired(leased_lock.readStamp(&dir, &name), leased_lock.readStamp(&dir, lock_file_name), started_ms, io_mod.awakeMilliTimestamp(), step_ms);
    }

    pub const Locked = struct {
        dir: io_mod.VerifiedDir,
        lock: io_mod.TimedAdvisoryLock,
        /// The lease and its last stamp, on the awake clock: the Keychain
        /// store's lock and refresh locks have one, the file store's doesn't.
        lease: ?Lease = null,

        pub const Lease = struct { kind: enum { store, refresh }, stamp_ms: i64 };

        /// Stamps a leased lock again, before the next step its holder takes.
        pub fn restamp(l: *Locked) void {
            const lease = if (l.lease) |*lease| lease else return;
            lease.stamp_ms = leased_lock.restamp(l.lock.file, "mcp", switch (lease.kind) {
                .store => "MCP store",
                .refresh => "MCP refresh",
            });
        }

        pub fn release(l: *Locked) void {
            if (l.lease) |lease| debug_trace.logf("mcp", "MCP {s} lock released stamp={d} at={d}", .{
                @tagName(lease.kind),
                lease.stamp_ms,
                io_mod.awakeMilliTimestamp(),
            });
            l.lock.release();
            l.dir.close();
        }
    };

    fn openDir(s: Store) !io_mod.VerifiedDir {
        var home = io_mod.VerifiedDir{ .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(s.home), .{ .iterate = true }) };
        defer home.close();
        var root = try io_mod.openOrCreateVerifiedPrivateDir(&home, profile_paths.rootName());
        defer root.close();
        return io_mod.openOrCreateVerifiedPrivateDir(&root, profile_paths.mcp_credentials_dir_name);
    }

    /// The file store's lock waits `lock_deadline_ms`. The Keychain store's
    /// work under its lock is two calls to `osascript` that can each take
    /// seconds, so that lock is leased (`leased_lock`, `tests/tla/mcp_host/StoreLockBudget.tla`):
    /// the fx that takes it writes the time, on the awake clock, into the lock
    /// file, and again before each Keychain call (`read`, `write`), and each
    /// call ends within `call_budget_ms` of its stamp. A waiting fx gives up
    /// only when the stamp, or its own start if later, is
    /// `call_budget_ms + hold_slack_ms` old, so a live holder is never given
    /// up on however many calls it makes or fx take the lock in turn; one
    /// frozen holding it (ctrl+z) costs a waiter 12 s. A stamp from the
    /// future, a damaged one, or none, as from an older fx, counts as the
    /// waiter's start.
    fn lock(s: Store) !Locked {
        var dir = try s.openDir();
        errdefer dir.close();
        if (s.backend == .file) return .{
            .dir = dir,
            .lock = try io_mod.acquireTimedAdvisoryLock(&dir, lock_file_name, lock_deadline_ms),
        };
        const taken = try leased_lock.acquire(&dir, lock_file_name, io_mod.awakeMilliTimestamp(), call_budget_ms + hold_slack_ms, .{}, "mcp", "MCP store");
        return .{ .dir = dir, .lock = taken.lock, .lease = .{ .kind = .store, .stamp_ms = taken.stamp_ms } };
    }

    /// The store as saved, empty when there is none. One that doesn't parse or
    /// has another version fails with `error.CredentialStoreUnreadable`.
    fn read(s: Store, alloc: Allocator, locked: *Locked) !Doc {
        // The Keychain call has its whole budget from a fresh stamp.
        locked.restamp();
        const bytes = (switch (s.backend) {
            .keychain => native_keychain.loadMcpHostCredentials(alloc) catch |err| switch (err) {
                error.KeychainItemNotFound => null,
                else => return err,
            },
            .file => try readFile(alloc, &locked.dir, s),
        }) orelse return .{};
        defer secret.zeroAndFree(alloc, bytes);
        return Doc.parse(alloc, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                debug_trace.logf("mcp", "MCP credential store unreadable, left as it is err={s}", .{@errorName(err)});
                return error.CredentialStoreUnreadable;
            },
        };
    }

    fn write(s: Store, alloc: Allocator, locked: *Locked, doc: Doc) !void {
        // The document grows around the credentials, so each block its growth gives back, and the last, are wiped.
        var wiping: secret.Wiping = .init(alloc);
        var out: std.Io.Writer.Allocating = .init(wiping.allocator());
        defer out.deinit();
        try doc.encode(&out.writer);
        // A store fx could not read back would lock every login out of it.
        if (out.written().len > max_store_bytes) return error.CredentialStoreTooLarge;
        locked.restamp();
        switch (s.backend) {
            .keychain => try native_keychain.storeMcpHostCredentials(out.written()),
            .file => try io_mod.durableReplaceVerified(alloc, &locked.dir, file_name, out.written()),
        }
    }
};

/// Pure: whether a waiter for a refresh lock goes ahead at `now_ms`, with the
/// refresh lock's stamp `refresh_ms` and the store lock's `store_ms`
/// (`Store.refreshHolderStopped`).
fn refreshWaitExpired(refresh_ms: ?i64, store_ms: ?i64, started_ms: i64, now_ms: i64, step_ms: i64) bool {
    const step_over = leased_lock.stampFrom(refresh_ms, started_ms, now_ms) +| step_ms;
    const lease_over = leased_lock.stampFrom(store_ms, started_ms, now_ms) +| (call_budget_ms + hold_slack_ms);
    return now_ms >= @max(step_over, lease_over) +| hold_slack_ms;
}

/// What tells two saved credentials apart, without keeping either.
pub fn digest(bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return out;
}

/// Older builds lock `refresh-<digest>.lock` for the same login in their own
/// store, and its tokens are not this store's.
const refresh_lock_prefix = "refresh-v3-";
const refresh_lock_suffix = ".lock";
const RefreshLockName = [refresh_lock_prefix.len + 16 + refresh_lock_suffix.len]u8;

/// What names one login in files beside the store, without its name or
/// address: its refresh lock, and the record of why it was dropped.
fn keyDigest(key: Key) [32]u8 {
    var h: std.crypto.hash.sha2.Sha256 = .init(.{});
    for ([_][]const u8{ key.name, key.url, key.workspace orelse "" }) |part| {
        h.update(part);
        h.update(&.{0});
    }
    if (key.mod_name) |mod_name| {
        h.update(mod_name);
        h.update(&.{0});
    }
    var d: [32]u8 = undefined;
    h.final(&d);
    return d;
}

/// The prefix and 16 hex digits of the key's digest: one file per login.
fn refreshLockName(key: Key) RefreshLockName {
    const d = keyDigest(key);
    var name: RefreshLockName = undefined;
    @memcpy(name[0..refresh_lock_prefix.len], refresh_lock_prefix);
    @memcpy(name[refresh_lock_prefix.len..][0..16], &std.fmt.bytesToHex(d[0..8].*, .lower));
    @memcpy(name[refresh_lock_prefix.len + 16 ..], refresh_lock_suffix);
    return name;
}

/// The saved credentials as one read of the store found them.
pub const Snapshot = struct {
    doc: Doc,
    dropped: dropped_logins.Doc = .{},

    /// The credential saved under `key`, or null. Borrowed from the
    /// snapshot until `deinit`.
    pub fn get(s: *const Snapshot, key: Key) ?[]const u8 {
        const i = s.doc.find(key) orelse return null;
        return s.doc.entries.items[i].credential;
    }

    /// Why the last login saved under `key` was dropped, while none is saved
    /// there; null otherwise. Borrowed from the snapshot until `deinit`.
    pub fn droppedReason(s: *const Snapshot, key: Key) ?login_words.Reason {
        if (s.get(key) != null) return null;
        const record = s.dropped.find(dropped_logins.keyHex(keyDigest(key))) orelse return null;
        return record.reason();
    }

    /// Zeroes the credentials and frees them.
    pub fn deinit(s: *Snapshot, alloc: Allocator) void {
        s.doc.deinit(alloc);
        s.dropped.deinit(alloc);
        s.* = undefined;
    }
};

/// The records of dropped logins in the store's directory: none when there is
/// no file, `error.DroppedLoginsUnreadable` for one this fx can't read, which
/// is then never written over (R3.5).
fn readDropped(alloc: Allocator, dir: *io_mod.VerifiedDir) !dropped_logins.Doc {
    var file = io_mod.openExistingReadOnlyRegularFile(dir.dir, dropped_logins.file_name, .no_follow) catch |err| switch (err) {
        error.FileNotFound => return .{},
        error.DurablePathUnsafe => return error.DroppedLoginsUnreadable,
        else => return err,
    };
    defer file.close(io_mod.getIo());
    const bytes = io_mod.readFileToEnd(alloc, &file, dropped_logins.max_file_bytes + 1) catch |err| switch (err) {
        error.StreamTooLong => return error.DroppedLoginsUnreadable,
        else => return err,
    };
    defer alloc.free(bytes);
    return dropped_logins.Doc.parse(alloc, bytes);
}

/// `readDropped`, with none when the file can't be read: the records only
/// say why a login went, so a status without them is still true.
fn readDroppedOrEmpty(alloc: Allocator, dir: *io_mod.VerifiedDir) dropped_logins.Doc {
    return readDropped(alloc, dir) catch |err| {
        debug_trace.logf("mcp", "MCP dropped logins not read err={s}", .{@errorName(err)});
        return .{};
    };
}

/// Records why the login under `record.key` was dropped. A failure loses only
/// those words, so it is logged, not returned.
fn recordDropped(alloc: Allocator, dir: *io_mod.VerifiedDir, record: dropped_logins.Record) void {
    var doc = readDropped(alloc, dir) catch |err| return debug_trace.logf("mcp", "MCP dropped login not recorded err={s}", .{@errorName(err)});
    defer doc.deinit(alloc);
    doc.put(alloc, record) catch |err| return debug_trace.logf("mcp", "MCP dropped login not recorded err={s}", .{@errorName(err)});
    writeDropped(alloc, dir, &doc) catch |err| debug_trace.logf("mcp", "MCP dropped login not recorded err={s}", .{@errorName(err)});
}

/// Forgets why the last login under `key` was dropped. A record that stays
/// after a failure says nothing while a login is saved under its key
/// (`Snapshot.droppedReason`), so a failure is logged, not returned.
fn clearDropped(alloc: Allocator, dir: *io_mod.VerifiedDir, key: Key) void {
    var doc = readDropped(alloc, dir) catch |err| return debug_trace.logf("mcp", "MCP dropped login not cleared err={s}", .{@errorName(err)});
    defer doc.deinit(alloc);
    if (!doc.clear(dropped_logins.keyHex(keyDigest(key)))) return;
    writeDropped(alloc, dir, &doc) catch |err| debug_trace.logf("mcp", "MCP dropped login not cleared err={s}", .{@errorName(err)});
}

/// Replaces the file atomically, private to the user like the store's.
fn writeDropped(alloc: Allocator, dir: *io_mod.VerifiedDir, doc: *const dropped_logins.Doc) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try doc.encode(&out.writer);
    try io_mod.durableReplaceVerified(alloc, dir, dropped_logins.file_name, out.written());
}

/// The store file's bytes, or null when there is none. A path that isn't a
/// regular file, such as a fifo, fails with `error.CredentialStoreUnreadable`
/// instead of waiting for a writer.
fn readFile(alloc: Allocator, dir: *io_mod.VerifiedDir, s: Store) !?[]u8 {
    var place_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    // The read buffer grows around the credentials, and is freed when the file is too large.
    // Its result comes straight from `alloc`.
    var wiping: secret.Wiping = .init(alloc);
    return store_file.read(wiping.allocator(), dir.dir, file_name, s.place(&place_buffer), .secret, max_store_bytes + 1) catch |err| switch (err) {
        error.DurablePathUnsafe, error.CredentialFileRefused => {
            debug_trace.logf("mcp", "MCP credential store refused, left as it is err={s}", .{@errorName(err)});
            return error.CredentialStoreUnreadable;
        },
        else => return err,
    };
}

const Entry = struct {
    name: []u8,
    url: []u8,
    /// The workspace a `.mcp.json` server's credential belongs to; null for others.
    workspace: ?[]u8 = null,
    /// The mod a `.mod` server's credential belongs to; null for others.
    mod_name: ?[]u8 = null,
    credential: []u8,

    /// Copies of `key` and `credential`, owned by `alloc`.
    fn of(alloc: Allocator, key: Key, credential: []const u8) Allocator.Error!Entry {
        const name = try alloc.dupe(u8, key.name);
        errdefer alloc.free(name);
        const url = try alloc.dupe(u8, key.url);
        errdefer alloc.free(url);
        const workspace = if (key.workspace) |w| try alloc.dupe(u8, w) else null;
        errdefer if (workspace) |w| alloc.free(w);
        const mod_name = if (key.mod_name) |m| try alloc.dupe(u8, m) else null;
        errdefer if (mod_name) |m| alloc.free(m);
        return .{ .name = name, .url = url, .workspace = workspace, .mod_name = mod_name, .credential = try alloc.dupe(u8, credential) };
    }

    fn deinit(e: *Entry, alloc: Allocator) void {
        alloc.free(e.name);
        alloc.free(e.url);
        if (e.workspace) |w| alloc.free(w);
        if (e.mod_name) |m| alloc.free(m);
        secret.zeroAndFree(alloc, e.credential);
    }
};

const Doc = struct {
    entries: std.ArrayList(Entry) = .empty,

    fn deinit(d: *Doc, alloc: Allocator) void {
        for (d.entries.items) |*e| e.deinit(alloc);
        d.entries.deinit(alloc);
    }

    /// The document as `Store.write` saves it. Version 2, the format
    /// `credentials-v2.json` holds. No build that reads only version 1 opens
    /// this store: those read a version-2 document as empty and write over
    /// it. A profile server's entry has no workspace field.
    fn encode(d: *const Doc, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try std.json.Stringify.value(.{ .version = 2, .servers = d.entries.items }, .{ .emit_null_optional_fields = false }, w);
    }

    fn find(d: *const Doc, key: Key) ?usize {
        for (d.entries.items, 0..) |e, i| if (key.matches(e)) return i;
        return null;
    }

    /// Drops every entry of `key`; false when there was none. A file that
    /// names a key twice still reads, and readers see only its first entry,
    /// so a later one must not outlive a save, a logout or a drop.
    fn clear(d: *Doc, alloc: Allocator, key: Key) bool {
        var kept: usize = 0;
        for (d.entries.items) |*e| {
            if (key.matches(e.*)) {
                e.deinit(alloc);
                continue;
            }
            d.entries.items[kept] = e.*;
            kept += 1;
        }
        const cleared = kept < d.entries.items.len;
        d.entries.shrinkRetainingCapacity(kept);
        return cleared;
    }

    fn parse(alloc: Allocator, bytes: []const u8) !Doc {
        // An older fx's `imported_v1` flag is ignored. The name, address,
        // mod and credential read only from JSON strings, as fx writes them.
        // The workspace is a folder's path, which need not be UTF-8 and then
        // is saved as an array of numbers, so it reads from either.
        const Saved = struct {
            version: u32,
            servers: []const struct { name: json_decode.Text, url: json_decode.Text, workspace: ?[]const u8 = null, mod_name: ?json_decode.Text = null, credential: json_decode.Text },
        };
        // The parse decodes each escaped credential into the arena, and a parse that fails
        // keeps those copies until the arena goes, so its blocks are wiped.
        var wiping: secret.Wiping = .init(alloc);
        var arena: std.heap.ArenaAllocator = .init(wiping.allocator());
        defer arena.deinit();
        const saved = try json_decode.parseFromSliceLeaky(Saved, arena.allocator(), bytes, .{ .ignore_unknown_fields = true });
        if (saved.version != 1 and saved.version != 2) return error.UnsupportedVersion;
        var doc: Doc = .{};
        errdefer doc.deinit(alloc);
        try doc.entries.ensureTotalCapacity(alloc, saved.servers.len);
        for (saved.servers) |entry| {
            const mod_name = if (entry.mod_name) |name| name.text else null;
            doc.entries.appendAssumeCapacity(try Entry.of(alloc, .{ .name = entry.name.text, .url = entry.url.text, .workspace = entry.workspace, .mod_name = mod_name }, entry.credential.text));
            std.crypto.secureZero(u8, @constCast(entry.credential.text));
        }
        return doc;
    }
};

const testing = std.testing;

fn testHome(tmp: *testing.TmpDir) ![]u8 {
    return io_mod.dirRealpathAlloc(testing.allocator, tmp.dir, ".");
}

test "one snapshot holds every server's credential" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    const store: Store = .{ .home = home, .backend = .file };
    const repo: Key = .{ .name = "linear", .url = "https://mcp.linear.app/mcp", .workspace = "/Users/example/repo" };
    try store.put(testing.allocator, .{ .name = "linear", .url = "https://mcp.linear.app/mcp" }, "{\"access\":\"l1\"}");
    try store.put(testing.allocator, .{ .name = "plain", .url = "https://mcp.plain.com/mcp" }, "{\"access\":\"p1\"}");
    try store.put(testing.allocator, repo, "{\"access\":\"r1\"}");

    var saved = try store.snapshot(testing.allocator);
    defer saved.deinit(testing.allocator);
    try testing.expectEqualStrings("{\"access\":\"l1\"}", saved.get(.{ .name = "linear", .url = "https://mcp.linear.app/mcp" }).?);
    try testing.expectEqualStrings("{\"access\":\"p1\"}", saved.get(.{ .name = "plain", .url = "https://mcp.plain.com/mcp" }).?);
    // A workspace's server has its own, apart from the profile's.
    try testing.expectEqualStrings("{\"access\":\"r1\"}", saved.get(repo).?);
    // A credential is kept per name and URL.
    try testing.expectEqual(@as(?[]const u8, null), saved.get(.{ .name = "plain", .url = "https://mcp.linear.app/mcp" }));
    try testing.expectEqual(@as(?[]const u8, null), saved.get(.{ .name = "slack", .url = "https://mcp.slack.com/mcp" }));
}

test "a store that can't be written says where and why in words" {
    var buffer: [320]u8 = undefined;
    const file: Store = .{ .home = "/home/example", .backend = .file };
    try testing.expectEqualStrings("~/.fx/mcp-credentials/credentials-v3.json couldn't be written: another fx kept it busy", file.writeFailure(&buffer, error.LockBusy));
    try testing.expectEqualStrings("~/.fx/mcp-credentials/credentials-v3.json couldn't be written: fx isn't allowed to write it", file.writeFailure(&buffer, error.AccessDenied));
    try testing.expectEqualStrings("~/.fx/mcp-credentials/credentials-v3.json couldn't be written: a newer fx saved it, or it's damaged", file.writeFailure(&buffer, error.StreamTooLong));
    try testing.expectEqualStrings("~/.fx/mcp-credentials/credentials-v3.json couldn't be written: the disk is full", file.writeFailure(&buffer, error.NoSpaceLeft));
    try testing.expectEqualStrings("~/.fx/mcp-credentials/credentials-v3.json couldn't be written: it would be larger than the 1 MiB fx reads back", file.writeFailure(&buffer, error.CredentialStoreTooLarge));
    const keychain: Store = .{ .home = "/home/example", .backend = .keychain };
    try testing.expectEqualStrings("the Keychain item " ++ native_keychain.mcp_host_credentials_service_name ++ " couldn't be written: the Keychain refused it or didn't answer", keychain.writeFailure(&buffer, error.KeychainWriteFailed));
}

test "a store that can't be read says where and why in words" {
    var buffer: [320]u8 = undefined;
    const keychain: Store = .{ .home = "/home/example", .backend = .keychain };
    try testing.expectEqualStrings("the Keychain item " ++ native_keychain.mcp_host_credentials_service_name ++ " couldn't be read: the Keychain refused it or didn't answer", keychain.readFailure(&buffer, error.KeychainReadFailed));
    const file: Store = .{ .home = "/home/example", .backend = .file };
    try testing.expectEqualStrings("~/.fx/mcp-credentials/credentials-v3.json couldn't be read: a newer fx saved it, or it's damaged", file.readFailure(&buffer, error.CredentialStoreUnreadable));
    try testing.expectEqualStrings("~/.fx/mcp-credentials/credentials-v3.json couldn't be read: fx isn't allowed to read it", file.readFailure(&buffer, error.AccessDenied));
}

test "a credential is kept per server name and URL, replaced, and removed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    const store: Store = .{ .home = home, .backend = .file };

    try testing.expectEqual(@as(?[]u8, null), try store.get(testing.allocator, .{ .name = "linear", .url = "https://mcp.linear.app/mcp" }));
    try store.put(testing.allocator, .{ .name = "linear", .url = "https://mcp.linear.app/mcp" }, "{\"access\":\"a1\"}");
    try store.put(testing.allocator, .{ .name = "linear", .url = "https://other.example/mcp" }, "{\"access\":\"b1\"}");
    try store.put(testing.allocator, .{ .name = "linear", .url = "https://mcp.linear.app/mcp" }, "{\"access\":\"a2\"}");

    const first = (try store.get(testing.allocator, .{ .name = "linear", .url = "https://mcp.linear.app/mcp" })).?;
    defer secret.zeroAndFree(testing.allocator, first);
    try testing.expectEqualStrings("{\"access\":\"a2\"}", first);
    const other = (try store.get(testing.allocator, .{ .name = "linear", .url = "https://other.example/mcp" })).?;
    defer secret.zeroAndFree(testing.allocator, other);
    try testing.expectEqualStrings("{\"access\":\"b1\"}", other);

    try testing.expect(try store.remove(testing.allocator, .{ .name = "linear", .url = "https://mcp.linear.app/mcp" }));
    try testing.expect(!try store.remove(testing.allocator, .{ .name = "linear", .url = "https://mcp.linear.app/mcp" }));
    try testing.expectEqual(@as(?[]u8, null), try store.get(testing.allocator, .{ .name = "linear", .url = "https://mcp.linear.app/mcp" }));
}

test "a workspace server's credential is its workspace's own, apart from the profile's and other workspaces'" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    const store: Store = .{ .home = home, .backend = .file };
    const url = "https://mcp.example.com/mcp";
    const profile: Key = .{ .name = "github", .url = url };
    const repo_a: Key = .{ .name = "github", .url = url, .workspace = "/Users/example/a" };
    const repo_b: Key = .{ .name = "github", .url = url, .workspace = "/Users/example/b" };

    try store.put(testing.allocator, profile, "{\"access\":\"mine\"}");
    // The profile's login never reaches a workspace's server, nor one
    // workspace's another's.
    try testing.expectEqual(@as(?[]u8, null), try store.get(testing.allocator, repo_a));
    try store.put(testing.allocator, repo_a, "{\"access\":\"a\"}");
    try testing.expectEqual(@as(?[]u8, null), try store.get(testing.allocator, repo_b));
    const a = (try store.get(testing.allocator, repo_a)).?;
    defer secret.zeroAndFree(testing.allocator, a);
    try testing.expectEqualStrings("{\"access\":\"a\"}", a);
    const mine = (try store.get(testing.allocator, profile)).?;
    defer secret.zeroAndFree(testing.allocator, mine);
    try testing.expectEqualStrings("{\"access\":\"mine\"}", mine);

    // Only the workspace's entry names one; the profile's is saved as before.
    const bytes = try tmp.dir.readFileAlloc(testing.io, test_path, testing.allocator, .limited(1 << 16));
    defer testing.allocator.free(bytes);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\"workspace\""));
    try testing.expect(std.mem.find(u8, bytes, "\"workspace\":\"/Users/example/a\"") != null);

    // Removing under one key leaves the others.
    try testing.expect(!try store.remove(testing.allocator, repo_b));
    try testing.expect(!try store.removeIfSame(testing.allocator, repo_b, digest("{\"access\":\"a\"}"), .{}));
    try testing.expect(try store.remove(testing.allocator, repo_a));
    const still = (try store.get(testing.allocator, profile)).?;
    defer secret.zeroAndFree(testing.allocator, still);
    try testing.expectEqualStrings("{\"access\":\"mine\"}", still);
}

/// v1's store with a login for linear, and one the engine can't use.
fn writeV1(home: []const u8) !void {
    var home_dir = io_mod.VerifiedDir{ .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), home, .{ .iterate = true }) };
    defer home_dir.close();
    var root = try io_mod.openOrCreateVerifiedPrivateDir(&home_dir, profile_paths.root_dir_name);
    defer root.close();
    var dir = try io_mod.openOrCreateVerifiedPrivateDir(&root, profile_paths.mcp_credentials_dir_name);
    defer dir.close();
    const entry =
        \\"endpoint":"https://mcp.linear.app/mcp","resource":"https://mcp.linear.app/mcp","issuer":"https://linear.app",
        \\"client_id":"c1","client_secret":null,"access_token":"v1-access","refresh_token":"v1-refresh","scope":"read",
        \\"token_endpoint_auth_method":"none","authorization_endpoint":"https://linear.app/oauth/authorize",
        \\"token_endpoint":"https://linear.app/oauth/token","revocation_endpoint":null,"expires_at_ms":null
    ;
    try io_mod.durableReplaceVerified(testing.allocator, &dir, profile_paths.mcp_credentials_file_name, "{\"version\":1,\"credentials\":[" ++
        "{\"server_identity\":\"linear\",\"token_type\":\"Bearer\"," ++ entry ++ "}," ++
        "{\"server_identity\":\"bound\",\"token_type\":\"DPoP\"," ++ entry ++ "}]}");
}

test "v1's logins aren't taken over, and an older fx's store with its flag is read as before" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    try writeV1(home);
    const store: Store = .{ .home = home, .backend = .file };
    const linear: Key = .{ .name = "linear", .url = "https://mcp.linear.app/mcp" };
    try testing.expectEqual(@as(?[]u8, null), try store.get(testing.allocator, linear));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, test_path, .{}));
    // An older fx wrote its flag; the login is found, and the flag goes.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = test_path, .data = "{\"version\":1,\"imported_v1\":true,\"servers\":[{\"name\":\"linear\",\"url\":\"https://mcp.linear.app/mcp\",\"credential\":\"{}\"}]}", .flags = .{ .permissions = .fromMode(0o600) } });
    const got = (try store.get(testing.allocator, linear)) orelse return error.TestUnexpectedResult;
    defer secret.zeroAndFree(testing.allocator, got);
    try testing.expectEqualStrings("{}", got);
    try store.put(testing.allocator, .{ .name = "plain", .url = "https://mcp.plain.com/mcp" }, "{}");
    const bytes = try tmp.dir.readFileAlloc(testing.io, test_path, testing.allocator, .limited(1 << 16));
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.find(u8, bytes, "imported_v1") == null);
}

test "credentials-v2.json's logins aren't taken over, and an older fx rewriting it never reaches this store" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    const store: Store = .{ .home = home, .backend = .file };
    const plain: Key = .{ .name = "plain", .url = "https://mcp.plain.com/mcp" };
    const v2_path = ".fx/" ++ profile_paths.mcp_credentials_dir_name ++ "/credentials-v2.json";
    try tmp.dir.createDirPath(testing.io, ".fx/" ++ profile_paths.mcp_credentials_dir_name);
    const v2 = "{\"version\":2,\"servers\":[{\"name\":\"plain\",\"url\":\"https://mcp.plain.com/mcp\",\"credential\":\"{\\\"access\\\":\\\"v2\\\"}\"}]}";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = v2_path, .data = v2 });

    // The V2 login is never read, so the server signs in again here.
    try testing.expectEqual(@as(?[]u8, null), try store.get(testing.allocator, plain));
    try store.put(testing.allocator, plain, "{\"access\":\"v3\"}");

    // An older fx reads version 2 as empty and writes its own store back.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = v2_path, .data = "{\"version\":1,\"imported_v1\":true,\"servers\":[]}" });
    const kept = (try store.get(testing.allocator, plain)) orelse return error.TestUnexpectedResult;
    defer secret.zeroAndFree(testing.allocator, kept);
    try testing.expectEqualStrings("{\"access\":\"v3\"}", kept);
    const old = try tmp.dir.readFileAlloc(testing.io, v2_path, testing.allocator, .limited(1 << 16));
    defer testing.allocator.free(old);
    try testing.expectEqualStrings("{\"version\":1,\"imported_v1\":true,\"servers\":[]}", old);

    // Its refresh lock is apart from the one an older fx takes for its own copy.
    const lock_name = refreshLockName(plain);
    try testing.expect(std.mem.startsWith(u8, &lock_name, "refresh-v3-"));
    try testing.expect(std.mem.endsWith(u8, &lock_name, ".lock"));
}

test "the store is the one no older fx opens" {
    try testing.expectEqualStrings("credentials-v3.json", file_name);
    try testing.expectEqualStrings("credentials-v3.lock", lock_file_name);
    try testing.expectEqualStrings("FX_MCP_OAUTH_CREDENTIALS_V3", native_keychain.mcp_host_credentials_service_name);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings("the Keychain item FX_MCP_OAUTH_CREDENTIALS_V3", (Store{ .home = "/Users/example", .backend = .keychain }).place(&buffer));
    try testing.expectEqualStrings("~/.fx/mcp-credentials/credentials-v3.json", (Store{ .home = "/Users/example", .backend = .file }).place(&buffer));
    // With FX_HOME outside the home folder, the store names its real place.
    try profile_paths.useFxHome("/srv/fx-profile", "/Users/example");
    defer profile_paths.resetFxHomeForTest();
    try testing.expectEqualStrings("/srv/fx-profile/mcp-credentials/credentials-v3.json", (Store{ .home = "/Users/example", .backend = .file }).place(&buffer));
}

test "MCP credential backend selection uses file when FX_DISABLE_KEYCHAIN is on" {
    try testing.expectEqual(Backend.keychain, Store.selectBackend(.macos, null, true));
    try testing.expectEqual(Backend.keychain, Store.selectBackend(.macos, "0", true));
    try testing.expectEqual(Backend.file, Store.selectBackend(.macos, "1", true));
    try testing.expectEqual(Backend.file, Store.selectBackend(.macos, "true", true));
    try testing.expectEqual(Backend.file, Store.selectBackend(.macos, null, false));
    try testing.expectEqual(Backend.file, Store.selectBackend(.linux, null, true));
    try testing.expectEqual(Backend.keychain, Store.selectBackendForNamespace(.macos, null, false, true));
    try testing.expectEqual(Backend.file, Store.selectBackendForNamespace(.macos, null, true, true));

    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("HOME", "/Users/example");
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    try profile_paths.useFxHome("/srv/fx-custom", "/Users/example");
    defer profile_paths.resetFxHomeForTest();
    try testing.expectEqual(Backend.file, Store.detect(testing.allocator, "/Users/example").backend);
}

/// A document that parses is saved as version 2 and reads back the same, so
/// a write never leaves a store this fx can't read.
fn fuzzStoreDocument(_: void, smith: *std.testing.Smith) !void {
    var buffer: [2048]u8 = undefined;
    const len = smith.sliceWeightedBytes(&buffer, &.{
        .rangeAtMost(u8, 0x20, 0x7e, 8),
        .rangeAtMost(u8, 0x00, 0xff, 1),
        .value(u8, '{', 4),
        .value(u8, '}', 4),
        .value(u8, '[', 3),
        .value(u8, ']', 3),
        .value(u8, '"', 4),
        .value(u8, '\\', 2),
        .value(u8, ':', 3),
        .value(u8, ',', 3),
    });
    var doc = Doc.parse(testing.allocator, buffer[0..len]) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    defer doc.deinit(testing.allocator);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try doc.encode(&out.writer);
    var again = try Doc.parse(testing.allocator, out.written());
    defer again.deinit(testing.allocator);
    try testing.expectEqual(doc.entries.items.len, again.entries.items.len);
    for (doc.entries.items, again.entries.items) |a, b| {
        try testing.expectEqualStrings(a.name, b.name);
        try testing.expectEqualStrings(a.url, b.url);
        try testing.expectEqualStrings(a.credential, b.credential);
        try testing.expectEqualStrings(a.workspace orelse "", b.workspace orelse "");
        try testing.expectEqual(a.workspace == null, b.workspace == null);
        try testing.expectEqualStrings(a.mod_name orelse "", b.mod_name orelse "");
        try testing.expectEqual(a.mod_name == null, b.mod_name == null);
    }
}

test "a saved server's name, address, mod and credential read only from JSON strings, and its workspace from either" {
    const alloc = testing.allocator;
    const saved = "{\"version\":2,\"servers\":[{\"name\":\"github\",\"url\":\"https://mcp.example.com/mcp\",\"workspace\":\"/w\",\"mod_name\":\"alpha\",\"credential\":\"{}\"}]}";
    // `parse` wipes the credential in the bytes it reads, so each parse gets
    // its own copy.
    const whole = try alloc.dupe(u8, saved);
    defer alloc.free(whole);
    var doc = try Doc.parse(alloc, whole);
    doc.deinit(alloc);
    // Each as an array of its bytes, which `encode` never writes.
    for ([_][2][]const u8{
        .{ "\"github\"", "[103,105,116,104,117,98]" },
        .{ "\"https://mcp.example.com/mcp\"", "[104,116,116,112,115]" },
        .{ "\"alpha\"", "[97,108,112,104,97]" },
        .{ "\"{}\"", "[123,125]" },
    }) |swap| {
        const bytes = try std.mem.replaceOwned(u8, alloc, saved, swap[0], swap[1]);
        defer alloc.free(bytes);
        try testing.expectError(error.UnexpectedToken, Doc.parse(alloc, bytes));
    }
    // A workspace whose path is not UTF-8 is saved as an array of numbers,
    // and reads back.
    const bytes = try std.mem.replaceOwned(u8, alloc, saved, "\"/w\"", "[47,255]");
    defer alloc.free(bytes);
    var read = try Doc.parse(alloc, bytes);
    defer read.deinit(alloc);
    try testing.expectEqualSlices(u8, "/\xff", read.entries.items[0].workspace.?);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try read.encode(&out.writer);
    var again = try Doc.parse(alloc, out.written());
    defer again.deinit(alloc);
    try testing.expectEqualSlices(u8, "/\xff", again.entries.items[0].workspace.?);
}

test "a store document that parses always saves back readable" {
    try std.testing.fuzz({}, fuzzStoreDocument, .{
        // Its first read is a slice, so each seed is saved with its length.
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"version\":2,\"servers\":[]}",
            "{\"version\":1,\"imported_v1\":true,\"servers\":[{\"name\":\"linear\",\"url\":\"https://mcp.linear.app/mcp\",\"credential\":\"{}\"}]}",
            "{\"version\":2,\"servers\":[{\"name\":\"github\",\"url\":\"https://mcp.example.com/mcp\",\"workspace\":\"/Users/example/a\",\"credential\":\"{\\\"access\\\":\\\"a\\\"}\"}]}",
            "{\"version\":2,\"servers\":[{\"name\":\"\\u00e9\",\"url\":\"\",\"credential\":\"\\n\\t\\\"\"}]}",
            "{\"version\":3,\"servers\":[]}",
            // A name as an array of its bytes, which fx never writes, and a
            // workspace path that is not UTF-8, which it does.
            "{\"version\":2,\"servers\":[{\"name\":[103],\"url\":\"u\",\"credential\":\"{}\"}]}",
            "{\"version\":2,\"servers\":[{\"name\":\"g\",\"url\":\"u\",\"workspace\":[47,255],\"credential\":\"{}\"}]}",
            // A mod server's login.
            "{\"version\":2,\"servers\":[{\"name\":\"fs\",\"url\":\"https://a.example/mcp\",\"mod_name\":\"alpha\",\"credential\":\"{}\"}]}",
            "not json",
        }) ++ @import("fuzz_corpus").mcp_credential_store.*),
    });
}

test "every saved input of the mcp_credential_store fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlices(@import("fuzz_corpus").mcp_credential_store);
}

test "one fx holds a login's refresh lock at a time, and each login has its own" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    const store: Store = .{ .home = home, .backend = .file };
    const plain: Key = .{ .name = "plain", .url = "https://mcp.plain.com/mcp" };
    var held = (try store.tryRefreshLock(plain)) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(?Store.Locked, null), try store.tryRefreshLock(plain));
    // Another login's, and the store itself, aren't held by it.
    var other = (try store.tryRefreshLock(.{ .name = "plain", .url = "https://mcp.plain.com/mcp", .workspace = "/Users/example/a" })) orelse return error.TestUnexpectedResult;
    other.release();
    try store.put(testing.allocator, plain, "{}");
    held.release();
    var again = (try store.tryRefreshLock(plain)) orelse return error.TestUnexpectedResult;
    again.release();
}

test "a waiter gives up only once the holder's stamp, or its own start if later, is 12 s old" {
    const started: i64 = 1_000_000;
    const wait = call_budget_ms + hold_slack_ms;
    // No stamp: timed from its own start.
    try testing.expect(!leased_lock.expired(null, started, started + wait - 1, wait));
    try testing.expect(leased_lock.expired(null, started, started + wait, wait));
    // A holder that took the lock after the waiter started gets its own 12 s.
    const taken = started + 9_000;
    try testing.expect(!leased_lock.expired(taken, started, taken + wait - 1, wait));
    try testing.expect(leased_lock.expired(taken, started, taken + wait, wait));
    // A stamp from before the waiter started, or from the future, counts as its start.
    try testing.expect(leased_lock.expired(started - 60_000, started, started + wait, wait));
    try testing.expect(!leased_lock.expired(started - 60_000, started, started + wait - 1, wait));
    try testing.expect(!leased_lock.expired(started + wait + 5, started, started + wait - 1, wait));
    try testing.expect(leased_lock.expired(std.math.maxInt(i64), started, started + wait, wait));
    try testing.expect(leased_lock.expired(std.math.minInt(i64), started, started + wait, wait));
}

/// For any stamp in the lock file and any time a waiter checks, it gives up
/// no sooner than 12 s after its start, never within 12 s of a stamp written
/// since it started, and always once both are 12 s old. A refresh lock's
/// waiter, with that stamp as the store's and another as the refresh lock's,
/// goes ahead no sooner than both rules allow from its start, never while
/// either stamp is fresh, and always once both are old.
fn fuzzLockWait(_: void, smith: *std.testing.Smith) !void {
    const started = smith.valueRangeAtMost(i64, 0, 1 << 40);
    const now = started + smith.valueRangeAtMost(i64, 0, 4 * (call_budget_ms + hold_slack_ms));
    const stamp: ?i64 = switch (smith.valueRangeAtMost(u8, 0, 3)) {
        0 => null,
        1 => smith.value(i64),
        2 => started + smith.valueRangeAtMost(i64, -2 * call_budget_ms, 4 * call_budget_ms),
        else => now - smith.valueRangeAtMost(i64, 0, 2 * (call_budget_ms + hold_slack_ms)),
    };
    // The stamp as the lock file holds it, read back.
    var bytes: [8]u8 = undefined;
    if (stamp) |t| std.mem.writeInt(i64, &bytes, t, .little);
    const read_back: ?i64 = if (stamp != null) std.mem.readInt(i64, &bytes, .little) else null;
    try testing.expectEqual(stamp, read_back);

    const wait = call_budget_ms + hold_slack_ms;
    const expired = leased_lock.expired(read_back, started, now, wait);
    if (expired) try testing.expect(now - started >= wait);
    const live = if (read_back) |t| t > started and t <= now else false;
    if (live and now - read_back.? < wait) try testing.expect(!expired);
    const from = if (live) read_back.? else started;
    if (now - from >= wait) try testing.expect(expired);

    const step = smith.valueRangeAtMost(i64, 0, 60_000);
    const refresh: ?i64 = switch (smith.valueRangeAtMost(u8, 0, 3)) {
        0 => null,
        1 => smith.value(i64),
        2 => started + smith.valueRangeAtMost(i64, -2 * step, 4 * step),
        else => now - smith.valueRangeAtMost(i64, 0, 2 * (step + hold_slack_ms)),
    };
    const ahead = refreshWaitExpired(refresh, read_back, started, now, step);
    if (ahead) try testing.expect(now - started >= @max(step, wait) + hold_slack_ms);
    const refresh_live = if (refresh) |t| t > started and t <= now else false;
    if (refresh_live and now - refresh.? < step + hold_slack_ms) try testing.expect(!ahead);
    if (live and now - read_back.? < wait + hold_slack_ms) try testing.expect(!ahead);
    const refresh_from = if (refresh_live) refresh.? else started;
    if (now - refresh_from >= step + hold_slack_ms and now - from >= wait + hold_slack_ms) try testing.expect(ahead);
}

test "the store and refresh locks' wait rules hold for fuzzed stamps and times" {
    const fuzz_seed = @import("fuzz_seed");
    const wait = call_budget_ms + hold_slack_ms;
    // The start, how long after it now is, the store lock's stamp (by how it is drawn), the refresh
    // step, and the refresh lock's stamp.
    const seeds = [_][]const u8{
        "",
        // A stamp a moment old while the waiter is still inside the wait, and no refresh stamp.
        fuzz_seed.encode(&.{ fuzz_seed.ranged(i64, 1_000_000), fuzz_seed.ranged(i64, call_budget_ms), .{ .int = 3 }, fuzz_seed.ranged(i64, 10), fuzz_seed.ranged(i64, 5_000), .{ .int = 0 } }),
        // A stamp taken after the start but long ago, and a refresh stamp from just now.
        fuzz_seed.encode(&.{ fuzz_seed.ranged(i64, 1_000_000), fuzz_seed.ranged(i64, 4 * wait), .{ .int = 2 }, fuzz_seed.ranged(i64, call_budget_ms), fuzz_seed.ranged(i64, 1_000), .{ .int = 3 }, fuzz_seed.ranged(i64, 0) }),
        // Stamps at the ends of i64, read as they are.
        fuzz_seed.encode(&.{ fuzz_seed.ranged(i64, 1 << 40), fuzz_seed.ranged(i64, wait), .{ .int = 1 }, fuzz_seed.value(i64, std.math.maxInt(i64)), fuzz_seed.ranged(i64, 60_000), .{ .int = 1 }, fuzz_seed.value(i64, std.math.minInt(i64)) }),
        // No store stamp, now exactly a wait after the start, and a refresh stamp from before it.
        fuzz_seed.encode(&.{ fuzz_seed.ranged(i64, 0), fuzz_seed.ranged(i64, wait), .{ .int = 0 }, fuzz_seed.ranged(i64, 2_000), .{ .int = 2 }, fuzz_seed.ranged(i64, -4_000) }),
    };
    try fuzz_seed.expectSeedsReadWhole({}, fuzzLockWait, &seeds);
    try std.testing.fuzz({}, fuzzLockWait, .{ .corpus = &(seeds ++ @import("fuzz_corpus").mcp_store_lock_wait.*) });
}

test "the Keychain store's lock is stamped when taken and before each call, and a waiter that has waited 12 s behind a frozen holder gives up" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    // `lock` itself makes no Keychain call.
    const store: Store = .{ .home = home, .backend = .keychain };
    const before = io_mod.awakeMilliTimestamp();
    var held = try store.lock();
    const after = io_mod.awakeMilliTimestamp();
    const stamp = leased_lock.readStamp(&held.dir, lock_file_name) orelse return error.TestUnexpectedResult;
    try testing.expect(stamp >= before and stamp <= after);
    try testing.expectEqual(stamp, held.lease.?.stamp_ms);
    // Each Keychain call gets a fresh stamp: one 11 s into the hold is now.
    leased_lock.writeStamp(held.lock.file, after - 11_000, "mcp");
    held.restamp();
    const again = leased_lock.readStamp(&held.dir, lock_file_name).?;
    try testing.expect(again >= after and again == held.lease.?.stamp_ms);

    // A holder frozen with the lock for 13 s, and a waiter that has waited
    // as long: it gives up without waiting more.
    leased_lock.writeStamp(held.lock.file, after - 13_000, "mcp");
    {
        var dir = try store.openDir();
        defer dir.close();
        const asked = io_mod.awakeMilliTimestamp();
        try testing.expectError(error.LockBusy, leased_lock.acquire(&dir, lock_file_name, asked - 13_000, call_budget_ms + hold_slack_ms, .{}, "mcp", "MCP store"));
        try testing.expect(io_mod.awakeMilliTimestamp() - asked < 1_000);
        // One that started 1 s ago keeps waiting, for its own 12 s.
        try testing.expect(!leased_lock.expired(leased_lock.readStamp(&dir, lock_file_name), asked - 1_000, io_mod.awakeMilliTimestamp(), call_budget_ms + hold_slack_ms));
    }
    held.release();

    // Once it is free, the next holder stamps it again.
    var next = try store.lock();
    defer next.release();
    try testing.expect(leased_lock.readStamp(&next.dir, lock_file_name).? >= after);
}

test "the file store's lock writes no stamp, before a call or after" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    const store: Store = .{ .home = home, .backend = .file };
    var held = try store.lock();
    defer held.release();
    try testing.expect(held.lease == null);
    held.restamp();
    try testing.expectEqual(@as(?i64, null), leased_lock.readStamp(&held.dir, lock_file_name));
}

test "a refresh lock is stamped when taken and before each step" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    const store: Store = .{ .home = home, .backend = .file };
    const key: Key = .{ .name = "plain", .url = "https://mcp.plain.com/mcp" };
    const name = refreshLockName(key);
    const before = io_mod.awakeMilliTimestamp();
    var held = (try store.tryRefreshLock(key)) orelse return error.TestUnexpectedResult;
    defer held.release();
    const taken = leased_lock.readStamp(&held.dir, &name) orelse return error.TestUnexpectedResult;
    try testing.expect(taken >= before and taken == held.lease.?.stamp_ms);
    leased_lock.writeStamp(held.lock.file, before - 40_000, "mcp");
    // 40 s old, with no store stamp: a waiter that started as long ago goes ahead.
    try testing.expect(store.refreshHolderStopped(key, before - 40_000, 30_000));
    held.restamp();
    try testing.expect(leased_lock.readStamp(&held.dir, &name).? >= before);
    try testing.expect(!store.refreshHolderStopped(key, before - 40_000, 30_000));
}

test "a refresh lock's waiter goes ahead 2 s after both the holder's step and the store's lease ran out" {
    const started: i64 = 1_000_000;
    const step: i64 = 30_000;
    const lease = call_budget_ms + hold_slack_ms;
    // No stamps, as with an older fx: 32 s from its own start.
    try testing.expect(!refreshWaitExpired(null, null, started, started + step + hold_slack_ms - 1, step));
    try testing.expect(refreshWaitExpired(null, null, started, started + step + hold_slack_ms, step));
    // A refresh sent after it started gets its whole step.
    const sent = started + 20_000;
    try testing.expect(!refreshWaitExpired(sent, null, started, sent + step + hold_slack_ms - 1, step));
    try testing.expect(refreshWaitExpired(sent, null, started, sent + step + hold_slack_ms, step));
    // The holder waits its turn for the store, or is in a Keychain call: the
    // store's stamp is fresh, however old the refresh lock's.
    const store_stamp = started + 60_000;
    try testing.expect(!refreshWaitExpired(started, store_stamp, started, store_stamp + lease + hold_slack_ms - 1, step));
    try testing.expect(refreshWaitExpired(started, store_stamp, started, store_stamp + lease + hold_slack_ms, step));
    // Future or damaged stamps count as its start.
    try testing.expect(refreshWaitExpired(std.math.maxInt(i64), std.math.minInt(i64), started, started + step + hold_slack_ms, step));
    try testing.expect(!refreshWaitExpired(started + 90_000, null, started, started + step + hold_slack_ms - 1, step));
}

const test_path = ".fx/" ++ profile_paths.mcp_credentials_dir_name ++ "/" ++ file_name;

const dropped_test_path = ".fx/" ++ profile_paths.mcp_credentials_dir_name ++ "/" ++ dropped_logins.file_name;

test "a store file that names a key twice keeps no copy alive: a put leaves one entry, and a remove or a drop takes every one" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer alloc.free(home);
    const store: Store = .{ .home = home, .backend = .file };
    const key: Key = .{ .name = "datadog", .url = "https://mcp.datadoghq.com/mcp" };
    const other: Key = .{ .name = "plain", .url = "https://mcp.plain.com/mcp" };
    const refused: login_words.Reason = .{ .kind = .refresh_refused, .code = "invalid_grant", .status = 400, .at_ms = 1_765_000_000_000 };
    // The file is readable, so fx writes it; a second entry of a key must not outlive what is done to the first.
    const twice = "{\"version\":2,\"servers\":[" ++
        "{\"name\":\"datadog\",\"url\":\"https://mcp.datadoghq.com/mcp\",\"credential\":\"first\"}," ++
        "{\"name\":\"plain\",\"url\":\"https://mcp.plain.com/mcp\",\"credential\":\"p1\"}," ++
        "{\"name\":\"datadog\",\"url\":\"https://mcp.datadoghq.com/mcp\",\"credential\":\"second\"}]}";
    try store.put(alloc, other, "p1");
    const Check = struct {
        fn saved(st: Store, k: Key, want: ?[]const u8) !void {
            const got = try st.lookup(testing.allocator, k);
            defer if (got) |c| secret.zeroAndFree(testing.allocator, c);
            if (want) |w| try testing.expectEqualStrings(w, got orelse return error.TestUnexpectedResult) else try testing.expect(got == null);
        }
    };

    // A logout takes every entry of the key.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = test_path, .data = twice, .flags = .{ .permissions = .fromMode(0o600) } });
    try testing.expect(try store.remove(alloc, key));
    try Check.saved(store, key, null);
    try Check.saved(store, other, "p1");

    // A drop of the login readers see, the first, takes every entry of the key.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = test_path, .data = twice, .flags = .{ .permissions = .fromMode(0o600) } });
    try testing.expect(try store.removeIfSame(alloc, key, digest("first"), refused));
    try Check.saved(store, key, null);
    _ = try store.remove(alloc, key);

    // The hidden second is no login of this fx's: readers see the first, which stays.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = test_path, .data = twice, .flags = .{ .permissions = .fromMode(0o600) } });
    try testing.expect(!try store.removeIfSame(alloc, key, digest("second"), refused));
    try Check.saved(store, key, "first");

    // A save leaves one entry of the key: one remove after it leaves none.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = test_path, .data = twice, .flags = .{ .permissions = .fromMode(0o600) } });
    try store.put(alloc, key, "new");
    try Check.saved(store, key, "new");
    const bytes = try tmp.dir.readFileAlloc(testing.io, test_path, alloc, .limited(1 << 16));
    defer alloc.free(bytes);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "mcp.datadoghq.com"));
    try testing.expect(try store.remove(alloc, key));
    try Check.saved(store, key, null);
    try Check.saved(store, other, "p1");
}

test "a dropped login's reason is kept in a private file while no login is saved, and a save, a logout or a remove clears it" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer alloc.free(home);
    const store: Store = .{ .home = home, .backend = .file };
    const key: Key = .{ .name = "datadog", .url = "https://mcp.datadoghq.com/mcp" };
    const other: Key = .{ .name = "plain", .url = "https://mcp.plain.com/mcp" };
    const refused: login_words.Reason = .{ .kind = .refresh_refused, .code = "invalid_grant", .status = 400, .at_ms = 1_765_000_000_000 };
    const credential = "{\"access\":\"secret-access\",\"refresh\":\"secret-refresh\"}";

    try store.put(alloc, key, credential);
    try store.put(alloc, other, "{\"access\":\"p1\"}");
    // This fx's own login is dropped: it goes, and why it went is kept in the same step.
    try testing.expect(try store.removeIfSame(alloc, key, digest(credential), refused));
    const stat = try tmp.dir.statFile(testing.io, dropped_test_path, .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    const bytes = try tmp.dir.readFileAlloc(testing.io, dropped_test_path, alloc, .limited(dropped_logins.max_file_bytes));
    defer alloc.free(bytes);
    // No token, name, or address goes in: the record names its login by the key's digest.
    for ([_][]const u8{ "secret", "datadog", "mcp.datadoghq.com" }) |word| try testing.expect(std.mem.find(u8, bytes, word) == null);
    {
        var saved = try store.snapshot(alloc);
        defer saved.deinit(alloc);
        const why = saved.droppedReason(key).?;
        try testing.expectEqual(login_words.Reason.Kind.refresh_refused, why.kind);
        try testing.expectEqualStrings("invalid_grant", why.code.?);
        try testing.expectEqual(@as(u16, 400), why.status);
        try testing.expectEqual(refused.at_ms, why.at_ms);
        try testing.expect(saved.droppedReason(other) == null);
    }
    // A new login clears it.
    try store.put(alloc, key, "{\"access\":\"new\"}");
    {
        var saved = try store.snapshot(alloc);
        defer saved.deinit(alloc);
        try testing.expect(saved.droppedReason(key) == null);
        try testing.expect(saved.dropped.find(dropped_logins.keyHex(keyDigest(key))) == null);
    }
    // A drop whose login another fx replaced since leaves that login and records nothing.
    try testing.expect(!try store.removeIfSame(alloc, key, digest(credential), refused));
    {
        var saved = try store.snapshot(alloc);
        defer saved.deinit(alloc);
        try testing.expect(saved.dropped.find(dropped_logins.keyHex(keyDigest(key))) == null);
    }
    // A logout removed the login before this fx's refused refresh came back: the drop records nothing,
    // so the logout stays a logout (`tests/tla/mcp_host/SharedLogins.tla` LogoutLeavesNoRecord).
    _ = try store.remove(alloc, key);
    try testing.expect(!try store.removeIfSame(alloc, key, digest(credential), refused));
    {
        var saved = try store.snapshot(alloc);
        defer saved.deinit(alloc);
        try testing.expect(saved.droppedReason(key) == null);
        try testing.expect(saved.dropped.find(dropped_logins.keyHex(keyDigest(key))) == null);
    }
    // A logout or a removed server clears a record, saved login or not.
    try store.put(alloc, key, credential);
    try testing.expect(try store.removeIfSame(alloc, key, digest(credential), refused));
    {
        var saved = try store.snapshot(alloc);
        defer saved.deinit(alloc);
        try testing.expect(saved.droppedReason(key) != null);
    }
    try testing.expect(!try store.remove(alloc, key));
    {
        var saved = try store.snapshot(alloc);
        defer saved.deinit(alloc);
        try testing.expect(saved.droppedReason(key) == null);
    }
    // One read of the record, for a fx that has just seen no login saved: the credentials aren't read,
    // so a store that can't be read doesn't hide the record.
    try store.put(alloc, key, credential);
    try testing.expect(try store.removeIfSame(alloc, key, digest(credential), refused));
    const stored = try tmp.dir.readFileAlloc(testing.io, test_path, alloc, .limited(1 << 16));
    defer alloc.free(stored);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = test_path, .data = "not json", .flags = .{ .permissions = .fromMode(0o600) } });
    try testing.expectEqual(login_words.Reason.Kind.refresh_refused, store.droppedRecord(alloc, key).?.reason().kind);
    try testing.expect(store.droppedRecord(alloc, other) == null);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = test_path, .data = stored, .flags = .{ .permissions = .fromMode(0o600) } });
    _ = try store.remove(alloc, key);
    // A reason that drops no login records nothing.
    try store.put(alloc, key, credential);
    try testing.expect(try store.removeIfSame(alloc, key, digest(credential), .{ .kind = .more_scopes, .at_ms = 1 }));
    {
        var saved = try store.snapshot(alloc);
        defer saved.deinit(alloc);
        try testing.expect(saved.droppedReason(key) == null);
    }
}

test "a records file this fx can't read is never written over, and the logins still work" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer alloc.free(home);
    const store: Store = .{ .home = home, .backend = .file };
    const key: Key = .{ .name = "datadog", .url = "https://mcp.datadoghq.com/mcp" };
    try store.put(alloc, key, "{\"access\":\"a\"}");
    for ([_][]const u8{ "not json", "{\"version\":2,\"dropped\":[]}" }) |unreadable| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = dropped_test_path, .data = unreadable });
        try testing.expect(try store.removeIfSame(alloc, key, digest("{\"access\":\"a\"}"), .{ .kind = .refresh_refused, .at_ms = 1 }));
        try store.put(alloc, key, "{\"access\":\"a\"}");
        _ = try store.remove(alloc, key);
        try store.put(alloc, key, "{\"access\":\"a\"}");
        var saved = try store.snapshot(alloc);
        defer saved.deinit(alloc);
        try testing.expectEqualStrings("{\"access\":\"a\"}", saved.get(key).?);
        const left = try tmp.dir.readFileAlloc(testing.io, dropped_test_path, alloc, .limited(1024));
        defer alloc.free(left);
        try testing.expectEqualStrings(unreadable, left);
    }
}

test "the credential file is private, and one this fx can't read is never written over" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    const store: Store = .{ .home = home, .backend = .file };
    const url = "https://mcp.plain.com/mcp";

    try store.put(testing.allocator, .{ .name = "plain", .url = url }, "{\"access\":\"p1\"}");
    const stat = try tmp.dir.statFile(testing.io, test_path, .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    const found = (try store.lookup(testing.allocator, .{ .name = "plain", .url = url })).?;
    defer testing.allocator.free(found);
    try testing.expectEqualStrings("{\"access\":\"p1\"}", found);
    try testing.expectEqual(@as(?[]u8, null), try store.lookup(testing.allocator, .{ .name = "linear", .url = url }));

    // A damaged file, then one a newer fx saved: no login is found, though
    // `lookup` says it can't tell, a sign-in or sign-out fails, and the
    // file stays as it was.
    for ([_][]const u8{
        "not json",
        "{\"version\":3,\"imported_v1\":true,\"servers\":[{\"name\":\"plain\",\"url\":\"https://mcp.plain.com/mcp\",\"credential\":\"{}\"}]}",
    }) |bytes| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = test_path, .data = bytes, .flags = .{ .permissions = .fromMode(0o600) } });
        try testing.expectEqual(@as(?[]u8, null), try store.get(testing.allocator, .{ .name = "plain", .url = url }));
        try testing.expectError(error.CredentialStoreUnreadable, store.lookup(testing.allocator, .{ .name = "plain", .url = url }));
        try testing.expectError(error.CredentialStoreUnreadable, store.check(testing.allocator));
        try testing.expectError(error.CredentialStoreUnreadable, store.put(testing.allocator, .{ .name = "plain", .url = url }, "{\"access\":\"p2\"}"));
        try testing.expectError(error.CredentialStoreUnreadable, store.remove(testing.allocator, .{ .name = "plain", .url = url }));
        const after = try tmp.dir.readFileAlloc(testing.io, test_path, testing.allocator, .limited(1 << 16));
        defer testing.allocator.free(after);
        try testing.expectEqualStrings(bytes, after);
    }

    // A fifo in its place is unreadable the same way, and nothing waits for a
    // writer to open it.
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;
    try tmp.dir.deleteFile(testing.io, test_path);
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const fifo = try std.mem.printSentinel(&path_buf, "{s}/{s}", .{ home, test_path }, 0);
    if (mkfifo(fifo, 0o600) != 0) return error.SkipZigTest;
    try testing.expectEqual(@as(?[]u8, null), try store.get(testing.allocator, .{ .name = "plain", .url = url }));
    try testing.expectError(error.CredentialStoreUnreadable, store.lookup(testing.allocator, .{ .name = "plain", .url = url }));
    try testing.expectError(error.CredentialStoreUnreadable, store.check(testing.allocator));
    try testing.expectError(error.CredentialStoreUnreadable, store.put(testing.allocator, .{ .name = "plain", .url = url }, "{\"access\":\"p2\"}"));
    try testing.expectError(error.CredentialStoreUnreadable, store.remove(testing.allocator, .{ .name = "plain", .url = url }));
    try testing.expectEqual(std.Io.File.Kind.named_pipe, (try tmp.dir.statFile(testing.io, test_path, .{ .follow_symlinks = false })).kind);
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "a refused login removes only its own: one another fx saved since stays" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    const store: Store = .{ .home = home, .backend = .file };
    const url = "https://mcp.linear.app/mcp";

    try store.put(testing.allocator, .{ .name = "linear", .url = url }, "{\"access\":\"mine\"}");
    const mine = digest("{\"access\":\"mine\"}");
    // Another fx signs in and saves its own.
    try store.put(testing.allocator, .{ .name = "linear", .url = url }, "{\"access\":\"theirs\"}");
    try testing.expect(!try store.removeIfSame(testing.allocator, .{ .name = "linear", .url = url }, mine, .{}));
    const kept = (try store.get(testing.allocator, .{ .name = "linear", .url = url })).?;
    defer secret.zeroAndFree(testing.allocator, kept);
    try testing.expectEqualStrings("{\"access\":\"theirs\"}", kept);
    try testing.expect(try store.removeIfSame(testing.allocator, .{ .name = "linear", .url = url }, digest("{\"access\":\"theirs\"}"), .{}));
    try testing.expectEqual(@as(?[]u8, null), try store.get(testing.allocator, .{ .name = "linear", .url = url }));
}

test "mod credentials stay separate per mod_name, and old entries without mod_name read as non-mod" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    const store: Store = .{ .home = home, .backend = .file };
    const url = "https://mcp.linear.app/mcp";

    // Seed an older v2 entry without `mod_name`.
    const dir_rel = ".fx/" ++ profile_paths.mcp_credentials_dir_name;
    try tmp.dir.createDirPath(testing.io, dir_rel);
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = dir_rel ++ "/" ++ file_name,
        .data = "{\"version\":2,\"servers\":[{\"name\":\"linear\",\"url\":\"https://mcp.linear.app/mcp\",\"credential\":\"{\\\"access\\\":\\\"profile\\\"}\"}]}",
        .flags = .{ .permissions = .fromMode(0o600) },
    });

    const profile_key: Key = .{ .name = "linear", .url = url };
    const alpha_key: Key = .{ .name = "linear", .url = url, .mod_name = "alpha" };
    const beta_key: Key = .{ .name = "linear", .url = url, .mod_name = "beta" };

    // Older entry matches only non-mod key.
    const old_got = (try store.get(testing.allocator, profile_key)).?;
    defer secret.zeroAndFree(testing.allocator, old_got);
    try testing.expectEqualStrings("{\"access\":\"profile\"}", old_got);
    try testing.expectEqual(@as(?[]u8, null), try store.get(testing.allocator, alpha_key));

    // Separate mod logins coexist on the same server name and URL.
    try store.put(testing.allocator, alpha_key, "{\"access\":\"a\"}");
    try store.put(testing.allocator, beta_key, "{\"access\":\"b\"}");
    var snap = try store.snapshot(testing.allocator);
    defer snap.deinit(testing.allocator);
    try testing.expectEqualStrings("{\"access\":\"profile\"}", snap.get(profile_key).?);
    try testing.expectEqualStrings("{\"access\":\"a\"}", snap.get(alpha_key).?);
    try testing.expectEqualStrings("{\"access\":\"b\"}", snap.get(beta_key).?);
    try testing.expect(!std.mem.eql(u8, &refreshLockName(profile_key), &refreshLockName(alpha_key)));
    try testing.expect(!std.mem.eql(u8, &refreshLockName(alpha_key), &refreshLockName(beta_key)));
}

test "a saved MCP sign-ins file open to others or with another hard link is refused, names the fix, and is never written over" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    const store: Store = .{ .home = home, .backend = .file };
    const key: Key = .{ .name = "linear", .url = "https://mcp.linear.app/mcp" };
    const saved = "{\"access\":\"fxsentinel-d4-3-mcp\"}";
    try store.put(testing.allocator, key, saved);
    var buffer: [320]u8 = undefined;

    var file = try tmp.dir.openFile(testing.io, test_path, .{ .mode = .read_write });
    try file.setPermissions(testing.io, .fromMode(0o644));
    file.close(testing.io);
    try testing.expectError(error.CredentialStoreUnreadable, store.lookup(testing.allocator, key));
    try testing.expectError(error.CredentialStoreUnreadable, store.put(testing.allocator, key, "{\"access\":\"other\"}"));
    const open_text = store.readFailure(&buffer, error.CredentialStoreUnreadable);
    try testing.expect(std.mem.find(u8, open_text, "chmod 600 ~/.fx/mcp-credentials/credentials-v3.json") != null);
    try testing.expect(std.mem.find(u8, open_text, "fxsentinel") == null);
    const kept = try tmp.dir.readFileAlloc(testing.io, test_path, testing.allocator, .limited(1 << 16));
    defer testing.allocator.free(kept);
    try testing.expect(std.mem.find(u8, kept, "fxsentinel-d4-3-mcp") != null);

    file = try tmp.dir.openFile(testing.io, test_path, .{ .mode = .read_write });
    try file.setPermissions(testing.io, .fromMode(0o600));
    file.close(testing.io);
    try std.Io.Dir.hardLink(tmp.dir, test_path, tmp.dir, "elsewhere", testing.io, .{});
    try testing.expectError(error.CredentialStoreUnreadable, store.lookup(testing.allocator, key));
    try testing.expect(std.mem.find(u8, store.readFailure(&buffer, error.CredentialStoreUnreadable), "another hard link") != null);

    try tmp.dir.deleteFile(testing.io, "elsewhere");
    const again = (try store.lookup(testing.allocator, key)).?;
    defer secret.zeroAndFree(testing.allocator, again);
    try testing.expectEqualStrings(saved, again);
}

// --- Wiped store reads, writes and parses (R4.8, `tests/tla/secret/SecretWipe.tla` NoSecretReleased) ---
// A `ReleaseScan` tells a wipe from a free only in ReleaseFast and ReleaseSmall, where a free
// does not overwrite the block.

const testing_allocator = @import("../shared/testing_allocator.zig");
const wipe_needle = "SECRET_MARK_mcp_store";
const wipe_key: Key = .{ .name = "linear", .url = "https://mcp.linear.app/mcp" };
const wipe_padding: [10_000]u8 = @splat('x');

test "reading the store file gives back no block that still holds a credential" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    const store: Store = .{ .home = home, .backend = .file };
    // The padding comes after the credential, so the read buffer grows after it holds it.
    const credential = wipe_needle ++ wipe_padding;
    try store.put(testing.allocator, wipe_key, credential);

    var scan: testing_allocator.ReleaseScan = .{ .needle = wipe_needle };
    const got = (try store.lookup(scan.allocator(), wipe_key)).?;
    const read_back = std.mem.eql(u8, credential, got);
    secret.zeroAndFree(scan.allocator(), got);
    try testing.expect(read_back);
    try scan.expectWiped();
}

test "writing the store gives back no block that still holds a credential" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    const store: Store = .{ .home = home, .backend = .file };
    // The newline is escaped, so the writer writes the needle, then grows for the padding.
    const credential = wipe_needle ++ "\n" ++ wipe_padding;

    var scan: testing_allocator.ReleaseScan = .{ .needle = wipe_needle };
    try store.put(scan.allocator(), wipe_key, credential);
    try scan.expectWiped();

    const got = (try store.lookup(testing.allocator, wipe_key)).?;
    defer secret.zeroAndFree(testing.allocator, got);
    try testing.expectEqualStrings(credential, got);
}

test "a store file whose parse fails after an escaped credential gives back no block that still holds it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    const store: Store = .{ .home = home, .backend = .file };
    // The file never holds the needle: its first letter is escaped, so only the parse's
    // decoded copy does. The document ends before it closes, so the parse fails after it.
    const cut = "{\"version\":2,\"servers\":[{\"name\":\"linear\",\"url\":\"https://mcp.linear.app/mcp\",\"credential\":\"\\u0053" ++ wipe_needle[1..] ++ "\"}";
    var dir = try store.openDir();
    defer dir.close();
    try dir.dir.writeFile(io_mod.getIo(), .{ .sub_path = file_name, .data = cut, .flags = .{ .permissions = .fromMode(0o600) } });

    var scan: testing_allocator.ReleaseScan = .{ .needle = wipe_needle };
    try testing.expectError(error.CredentialStoreUnreadable, store.lookup(scan.allocator(), wipe_key));
    try scan.expectWiped();
}

test "a store file too long to read gives back no block that still holds a credential" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(&tmp);
    defer testing.allocator.free(home);
    const store: Store = .{ .home = home, .backend = .file };
    // The credential comes first, so the read buffer holds it before the file runs past the limit.
    const too_long = try testing.allocator.alloc(u8, max_store_bytes + 1);
    defer testing.allocator.free(too_long);
    @memset(too_long, 'x');
    @memcpy(too_long[0..wipe_needle.len], wipe_needle);
    var dir = try store.openDir();
    defer dir.close();
    try dir.dir.writeFile(io_mod.getIo(), .{ .sub_path = file_name, .data = too_long, .flags = .{ .permissions = .fromMode(0o600) } });

    var scan: testing_allocator.ReleaseScan = .{ .needle = wipe_needle };
    try testing.expectError(error.StreamTooLong, store.lookup(scan.allocator(), wipe_key));
    try scan.expectWiped();
}

test "a store write of exactly max_store_bytes is saved, and one that would be larger is refused and leaves the file as it was" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = testing.allocator;
    const home = try testHome(&tmp);
    defer alloc.free(home);
    const store: Store = .{ .home = home, .backend = .file };
    const key: Key = .{ .name = "big", .url = "https://mcp.big.example/mcp" };
    const credential = try alloc.alloc(u8, max_store_bytes + 1);
    defer alloc.free(credential);
    @memset(credential, 'a');

    // The credential needs no escape, so each byte of it is one byte of the file.
    try store.put(alloc, key, credential[0..1]);
    const one = (try tmp.dir.statFile(testing.io, test_path, .{})).size;
    const fits = 1 + max_store_bytes - @as(usize, @intCast(one));
    try store.put(alloc, key, credential[0..fits]);
    try testing.expectEqual(@as(u64, max_store_bytes), (try tmp.dir.statFile(testing.io, test_path, .{})).size);
    const saved = (try store.lookup(alloc, key)).?;
    defer secret.zeroAndFree(alloc, saved);
    try testing.expectEqual(fits, saved.len);

    try testing.expectError(error.CredentialStoreTooLarge, store.put(alloc, key, credential[0 .. fits + 1]));
    try testing.expectEqual(@as(u64, max_store_bytes), (try tmp.dir.statFile(testing.io, test_path, .{})).size);
    const kept = (try store.lookup(alloc, key)).?;
    defer secret.zeroAndFree(alloc, kept);
    try testing.expectEqual(fits, kept.len);
}

test "the credential store and the dropped logins each read a file of exactly their limit" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = testing.allocator;
    const home = try testHome(&tmp);
    defer alloc.free(home);
    const store: Store = .{ .home = home, .backend = .file };
    var dir = try store.openDir();
    defer dir.close();

    const full = try alloc.alloc(u8, max_store_bytes);
    defer alloc.free(full);
    @memset(full, ' ');
    try dir.dir.writeFile(testing.io, .{ .sub_path = file_name, .data = full, .flags = .{ .permissions = .fromMode(0o600) } });
    const read = (try readFile(alloc, &dir, store)).?;
    defer secret.zeroAndFree(alloc, read);
    try testing.expectEqual(max_store_bytes, read.len);

    var empty: std.Io.Writer.Allocating = .init(alloc);
    defer empty.deinit();
    const none: dropped_logins.Doc = .{};
    try none.encode(&empty.writer);
    const dropped = try alloc.alloc(u8, dropped_logins.max_file_bytes);
    defer alloc.free(dropped);
    @memcpy(dropped[0..empty.written().len], empty.written());
    @memset(dropped[empty.written().len..], ' ');
    try dir.dir.writeFile(testing.io, .{ .sub_path = dropped_logins.file_name, .data = dropped });
    var doc = try readDropped(alloc, &dir);
    defer doc.deinit(alloc);
    try testing.expectEqual(@as(usize, 0), doc.records.items.len);
}
