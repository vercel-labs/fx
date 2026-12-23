const std = @import("std");
const text_utils = @import("../shared/text_utils.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const host_contract = @import("../hosts/host.zig");
const host_target = @import("../hosts/target.zig");
const build_options = @import("build_options");
const native_keychain = @import("../hosts/native_keychain.zig");
const io_mod = @import("../shared/io.zig");
const leased_lock = @import("../shared/leased_lock.zig");
const oauth_transport = @import("oauth_transport.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const js_host_auth = @import("js_host_auth.zig");
const login_store = @import("login_store.zig");
const save_gate = @import("save_gate.zig");
const secret = @import("secret.zig");
const session_presence = @import("session_presence.zig");
const sign_in_trace = @import("sign_in_trace.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const store_file = @import("store.zig");
const types = @import("../shared/types.zig");
const url_authority = @import("../shared/url_authority.zig");

const Allocator = std.mem.Allocator;

pub const issuer = "https://vercel.com";
const client_id_env = "FX_OAUTH_CLIENT_ID";
pub const default_client_id = "cl_zzh5hiOZbwJ9bfqEcYqPIJv3TaPaEYL0";
const e2e_issuer_url_env = "FX_TEST_OAUTH_ISSUER_URL";
pub const auth_file_name = profile_paths.auth_file_name;
/// Keeps the Vercel team of the last fx login that fx retired, so a later
/// sign-in in any fx process starts on the person's team. It holds the team's
/// id and slug only, never a token.
const kept_team_file_name = "vercel-team.json";
/// The old record's field for the account fx checked (`Session.fx_account`).
const old_account_field = "fx_account";
const max_kept_team_file_bytes = 1024;

/// True when a login has a team `Mutation.keepTeam` can keep: a team id or
/// slug that is a valid team name.
pub fn hasKeepableTeam(team_id: ?[]const u8, team_slug: ?[]const u8) bool {
    return keepableTeamValue(team_id) != null or keepableTeamValue(team_slug) != null;
}

fn keepableTeamValue(value: ?[]const u8) ?[]const u8 {
    const team = value orelse return null;
    return if (types.validGatewayTeam(team)) team else null;
}
const schema_version: i64 = 1;
/// A login store credential: the old record's fields, and `account_id`.
const entry_schema_version: i64 = 2;
const max_auth_file_bytes: usize = 64 * 1024;
const expiry_skew_ms: i64 = 60 * 1000;
const mutation_lock_file_name = "auth.lock";
/// The lock is leased (`leased_lock`): its holder stamps it before each
/// Keychain call and each request to the issuer, and each ends within
/// `mutation_step_ms`, the longer of their timeouts. A waiting fx gives up
/// `leased_lock.slack_ms` after that, so it waits for another refreshing the
/// login however slowly, and one frozen holding the lock (ctrl+z) costs it 17 s.
const mutation_step_ms: i64 = @max(native_keychain.keychain_call_ms, oauth_transport.default_request_timeout_ms);
const mutation_lock_wait_ms: i64 = mutation_step_ms + leased_lock.slack_ms;
const e2e_lock_contention_file_name = "auth-lock-contention";

const StorageBackend = enum {
    profile_file,
    macos_keychain,
};

const FileState = enum { absent, valid, unusable };
const KeychainState = enum { absent, valid, invalid, unavailable };
const Resolution = enum {
    missing,
    file_migrate,
    file_defer_migration,
    keychain,
    storage_error,
};

const Authority = enum { unresolved, missing, profile_file, keychain };

const KeychainError = Allocator.Error || native_keychain.Error;

const KeychainBackend = struct {
    context: ?*anyopaque = null,
    load_fn: *const fn (?*anyopaque, Allocator) KeychainError!?[]u8,
    store_fn: *const fn (?*anyopaque, []const u8) KeychainError!void,
    delete_fn: *const fn (?*anyopaque, Allocator) KeychainError!bool,
    presence_fn: *const fn (?*anyopaque) native_keychain.Error!host_contract.SecretStorePresence,

    fn load(self: KeychainBackend, alloc: Allocator) KeychainError!?[]u8 {
        return self.load_fn(self.context, alloc);
    }

    fn store(self: KeychainBackend, value: []const u8) KeychainError!void {
        return self.store_fn(self.context, value);
    }

    fn delete(self: KeychainBackend, alloc: Allocator) KeychainError!bool {
        return self.delete_fn(self.context, alloc);
    }

    fn presence(self: KeychainBackend) native_keychain.Error!host_contract.SecretStorePresence {
        return self.presence_fn(self.context);
    }
};

const native_keychain_backend: KeychainBackend = .{
    .load_fn = nativeKeychainLoad,
    .store_fn = nativeKeychainStore,
    .delete_fn = nativeKeychainDelete,
    .presence_fn = nativeKeychainPresence,
};

fn nativeKeychainPresence(_: ?*anyopaque) native_keychain.Error!host_contract.SecretStorePresence {
    return native_keychain.oauthSessionPresence();
}

fn nativeKeychainLoad(_: ?*anyopaque, alloc: Allocator) KeychainError!?[]u8 {
    return native_keychain.loadOAuthSession(alloc);
}

fn nativeKeychainStore(_: ?*anyopaque, value: []const u8) KeychainError!void {
    return native_keychain.storeOAuthSession(value);
}

fn nativeKeychainDelete(_: ?*anyopaque, alloc: Allocator) KeychainError!bool {
    return native_keychain.deleteOAuthSession(alloc);
}

fn selectStorageBackend(os_tag: std.Target.Os.Tag, disable_switch: ?[]const u8) StorageBackend {
    return if (native_keychain.mayUseKeychainFor(os_tag, disable_switch)) .macos_keychain else .profile_file;
}

/// Whether the fx login is kept in the macOS Keychain rather than the profile file.
pub fn storesInKeychain() bool {
    // A test's fake Keychain stands in for the login item alone. The other
    // fx login items, such as the kept sign-outs, stay in the profile file,
    // so no test reaches the host account's Keychain through them.
    if (comptime builtin.is_test) return false;
    return storageBackend() == .macos_keychain;
}

/// Tests only: the fake Keychain a test of a whole flow puts in place of the
/// macOS Keychain (`FakeOAuthKeychain.install`).
var test_keychain: ?KeychainBackend = null;

/// Tests only: the next this many saves to the profile file, of the old
/// record or of a login store credential, fail before they write anything,
/// as on a full disk, and each counts it down.
pub var test_failing_saves: if (builtin.is_test) usize else void =
    if (builtin.is_test) 0 else {};

fn takeTestFailingSave() error{NoSpaceLeft}!void {
    if (comptime !builtin.is_test) return;
    if (test_failing_saves == 0) return;
    test_failing_saves -= 1;
    return error.NoSpaceLeft;
}

fn storageBackend() StorageBackend {
    // A temporary HOME does not isolate the host account's macOS Keychain.
    // Keychain-specific tests inject their backend explicitly.
    if (comptime builtin.is_test) return if (test_keychain != null) .macos_keychain else .profile_file;
    return if (native_keychain.mayUseKeychain()) .macos_keychain else .profile_file;
}

fn keychainBackend() KeychainBackend {
    if (comptime builtin.is_test) {
        if (test_keychain) |fake| return fake;
    }
    return native_keychain_backend;
}

/// Asks only for presence, so the WebAssembly builds, which reach
/// `presence` but never write the Keychain, leave out the native writers.
fn keychainPresence() native_keychain.Error!host_contract.SecretStorePresence {
    if (comptime builtin.is_test) {
        if (test_keychain) |fake| return fake.presence();
    }
    return native_keychain.oauthSessionPresence();
}

/// libfx never reads or writes fx's saved login: its hosts pass every
/// credential (`sdk/README.md`). So libfx builds leave the login store out,
/// while non-libfx wasm hosts keep `HostMutation`.
const without_login_store = build_options.libfx_kernel;

/// Whether the index's last key has a login, or the old record holds one, which
/// a read serves in place. Reads no secret and binds nothing.
pub fn presence() host_contract.SecretStorePresence {
    return presenceWith(null);
}

/// Whether `binding`'s key (or else the index's last key) has a login, or the
/// old record holds one, which a read serves in place. Reads no secret and
/// binds nothing.
pub fn presenceWith(binding: ?*RouteBinding) host_contract.SecretStorePresence {
    if (comptime without_login_store) return .missing;
    if (comptime host_target.is_wasm) return oldRecordPresence();
    // An old record file that fx cannot trust, such as one others can read,
    // stays unavailable: a read refuses it.
    const old_file = oldRecordFilePresence();
    if (old_file != .missing) return old_file;
    if (storageBackend() == .macos_keychain) {
        const present = keychainBackend().presence() catch .missing;
        if (present == .present) return .present;
    }
    var store = (LoginStore.open(.read_only) catch return .unavailable) orelse return .missing;
    defer store.close();
    var key: login_store.KeyBuffer = .{};
    const has_bound = if (binding) |b| b.readKey(&key) else false;
    if (!has_bound) {
        // A corrupt or unreadable index cannot confirm whether a login exists,
        // so report `.unavailable` rather than `.missing`.
        var scratch: [4096]u8 = undefined;
        var buffer_first: std.heap.BufferFirstAllocator = .init(&scratch, std.heap.page_allocator);
        const index_alloc = buffer_first.allocator();
        var index = store.readIndex(index_alloc) catch return .unavailable;
        defer index.deinit(index_alloc);
        const last = index.last orelse return .missing;
        key.set(last) catch return .unavailable;
    }
    var scratch: [login_store.max_entry_bytes * 2]u8 = undefined;
    var buffer_first: std.heap.BufferFirstAllocator = .init(&scratch, std.heap.page_allocator);
    const entry_alloc = buffer_first.allocator();
    var entry = (store.readEntry(entry_alloc, key.slice()) catch return .unavailable) orelse return .missing;
    defer entry.deinit(entry_alloc);
    const cred = store.credentialPresence(entry.credential);
    if (cred == .missing and !login_store.namesOldRecord(entry.credential)) return .unavailable;
    return cred;
}

fn oldRecordPresence() host_contract.SecretStorePresence {
    const file_presence = oldRecordFilePresence();
    if (storageBackend() == .profile_file or file_presence == .present) {
        return file_presence;
    }
    const keychain_presence = keychainPresence() catch
        return .unavailable;
    if (keychain_presence == .present) return .present;
    if (file_presence == .missing and keychain_presence == .missing) {
        return .missing;
    }
    return .unavailable;
}

/// Refuses a sign-in that fx could not save over the current login, whatever
/// account signs in next: the old record's files, and the login store's
/// (`requireWritableLoginStore`).
pub fn requireSignInStorage() error{CredentialStorageUnavailable}!void {
    if (comptime without_login_store) return error.CredentialStorageUnavailable;
    if (comptime host_target.is_wasm) return;
    const file_exists = try session_presence.requireWritableProfileFile(auth_file_name, mutation_lock_file_name);
    try requireSignInDestination(storageBackend(), file_exists, keychainBackend());
    try requireWritableLoginStore();
}

/// A sign-in writes the login store's lock and index, and replaces the login
/// of the last key: its entry, and its credential's lock and file. Refuses
/// when one of them exists and cannot be written, or its folder cannot be
/// written. A missing file is fine; so is a store that does not exist yet,
/// since the profile folder was checked. The Keychain holds the credential
/// when fx uses it, which `requireSignInDestination` checks.
fn requireWritableLoginStore() error{CredentialStorageUnavailable}!void {
    var store = (LoginStore.open(.read_only) catch |err| {
        debug_trace.logf("auth", "sign-in refused reason=login_store_open err={t}", .{err});
        return error.CredentialStorageUnavailable;
    }) orelse return;
    defer store.close();
    try requireWritableInStore(&store.fx_dir, login_index_lock_name, "index_lock");
    try requireWritableInStore(&store.fx_dir, login_index_file_name, "index");
    var index_scratch: [4096]u8 = undefined;
    var index_buffer_first: std.heap.BufferFirstAllocator = .init(&index_scratch, std.heap.page_allocator);
    const index_alloc = index_buffer_first.allocator();
    var index = store.readIndex(index_alloc) catch |err| switch (err) {
        // One fx cannot parse names no last login, and the sign-in's save
        // rebuilds it from the entries (`LoginStore.readIndexForChange`).
        error.InvalidLoginIndex, error.OutOfMemory => {
            debug_trace.logf("auth", "sign-in storage check skipped the last login reason=index err={t}", .{err});
            return;
        },
        // A newer fx's index, one larger than fx reads, or one fx may not
        // read stays as it is, so the save could not list the sign-in:
        // refused before the device sign-in starts. The refusal names the
        // file (`loginIndexRefusalText`).
        else => {
            debug_trace.logf("auth", "sign-in refused reason=login_index err={t}", .{err});
            return error.CredentialStorageUnavailable;
        },
    };
    defer index.deinit(index_alloc);
    const last = index.last orelse return;
    const entry_name = StoreName.of(last, json_suffix);
    try requireWritableInStore(&store.logins_dir, entry_name.slice(), "entry");
    var entry_scratch: [login_store.max_entry_bytes * 2]u8 = undefined;
    var entry_buffer_first: std.heap.BufferFirstAllocator = .init(&entry_scratch, std.heap.page_allocator);
    const entry_alloc = entry_buffer_first.allocator();
    var entry = (store.readEntry(entry_alloc, last) catch |err| {
        debug_trace.logf("auth", "sign-in storage check skipped the last login reason=entry err={t}", .{err});
        return;
    }) orelse return;
    defer entry.deinit(entry_alloc);
    if (!login_store.validKey(entry.credential)) return;
    const lock_name = StoreName.of(entry.credential, lock_suffix);
    try requireWritableInStore(&store.credentials_dir, lock_name.slice(), "credential_lock");
    if (store.backend == .profile_file) {
        const credential_name = StoreName.of(entry.credential, json_suffix);
        try requireWritableInStore(&store.credentials_dir, credential_name.slice(), "credential");
    }
}

/// `what` names the kind of file, never its name, which holds a login key.
fn requireWritableInStore(dir: *io_mod.VerifiedDir, name: []const u8, what: []const u8) error{CredentialStorageUnavailable}!void {
    _ = session_presence.requireWritableInDir(dir.dir, name) catch |err| {
        debug_trace.logf("auth", "sign-in refused reason=login_store_file file={s}", .{what});
        return err;
    };
}

fn requireSignInDestination(backend: StorageBackend, file_exists: bool, keychain: KeychainBackend) error{CredentialStorageUnavailable}!void {
    if (backend == .profile_file or file_exists) return;
    const available = keychain.presence() catch return error.CredentialStorageUnavailable;
    if (available == .unavailable) return error.CredentialStorageUnavailable;
}

fn selectResolution(file: FileState, keychain: KeychainState) Resolution {
    return switch (file) {
        .valid => if (keychain == .unavailable) .file_defer_migration else .file_migrate,
        .absent => switch (keychain) {
            .absent => .missing,
            .valid => .keychain,
            .invalid, .unavailable => .storage_error,
        },
        .unusable => switch (keychain) {
            .valid => .keychain,
            .absent, .invalid, .unavailable => .storage_error,
        },
    };
}

pub fn refresh_deadline_ms(expires_at_ms: i64) i64 {
    return expires_at_ms -| expiry_skew_ms;
}

/// Shared start timestamp and cancellation flag carried across lock retries so
/// a moving entry cannot reset the wait budget (J-18).
const LockBudget = struct {
    started: i64,
    wait_ms: i64 = mutation_lock_wait_ms,
    cancel_flag: ?*const std.atomic.Value(bool) = null,

    fn start(wait_ms: i64, cancel_flag: ?*const std.atomic.Value(bool)) LockBudget {
        return .{
            .started = io_mod.awakeMilliTimestamp(),
            .wait_ms = wait_ms,
            .cancel_flag = cancel_flag,
        };
    }

    fn expired(self: LockBudget) bool {
        return io_mod.awakeMilliTimestamp() -| self.started >= self.wait_ms;
    }

    fn isCancelled(self: LockBudget) bool {
        const flag = self.cancel_flag orelse return false;
        return flag.load(.acquire);
    }
};

/// Stack-backed relative store path recorded for `session_presence.storageError`
/// debug traces so v2 failures name the actual file instead of `auth.json`.
const TracePath = struct {
    bytes: [login_store.max_key_bytes + 32]u8 = undefined,
    len: usize = 0,

    fn from(name: []const u8) TracePath {
        var path: TracePath = .{};
        path.set(name);
        return path;
    }

    fn set(self: *TracePath, name: []const u8) void {
        const n = @min(name.len, self.bytes.len);
        @memcpy(self.bytes[0..n], name[0..n]);
        self.len = n;
    }

    fn setStore(self: *TracePath, dir: []const u8, name: []const u8, suffix: []const u8) void {
        const formatted = std.mem.print(&self.bytes, "{s}/{s}{s}", .{ dir, name, suffix }) catch {
            self.set(login_index_file_name);
            return;
        };
        self.len = formatted.len;
    }

    fn slice(self: *const TracePath) []const u8 {
        return self.bytes[0..self.len];
    }
};

fn restampOptional(lock_file: ?std.Io.File, stamp_ms: ?*i64) void {
    const file = lock_file orelse return;
    const now = leased_lock.restamp(file, "auth", "fx login");
    if (stamp_ms) |slot| slot.* = now;
}

/// Tests only: runs in `KeyMutation.beginWithBudgetOptions` right after peeking
/// `key`'s entry under `logins.lock` and before locking that credential, so a
/// test can move `key` to another credential mid-acquire.
var test_on_pin_acquire: if (builtin.is_test) ?*const fn (std.Io.Dir, usize) void else void =
    if (builtin.is_test) null else {};

const MutationLockProbe = struct {
    fx_dir: ?std.Io.Dir = null,
    cancel_flag: ?*const std.atomic.Value(bool) = null,
    signaled: bool = false,

    fn tryLock(raw_ctx: ?*anyopaque, file: std.Io.File) anyerror!bool {
        const self: *MutationLockProbe = @ptrCast(@alignCast(raw_ctx.?));
        if (self.cancel_flag) |flag| {
            if (flag.load(.acquire)) return error.Cancelled;
        }
        const locked = try file.tryLock(io_mod.getIo(), .exclusive);
        if (!locked and !self.signaled) {
            if (self.fx_dir) |dir| signalE2ELockContention(dir);
            self.signaled = true;
        }
        return locked;
    }
};

fn signalE2ELockContention(fx_dir: std.Io.Dir) void {
    const enabled = io_mod.getenv("FX_TEST_AUTH_LOCK_CONTENTION") orelse return;
    if (!std.mem.eql(u8, enabled, "1")) return;
    var file = fx_dir.createFile(io_mod.getIo(), e2e_lock_contention_file_name, .{
        .truncate = true,
        .permissions = std.Io.File.Permissions.fromMode(0o600),
    }) catch return;
    defer file.close(io_mod.getIo());
    file.writeStreamingAll(io_mod.getIo(), "contended\n") catch {};
}

const DeleteOutcome = enum {
    deleted,
    missing,
    deleted_not_durable,
};

pub const DeleteResult = struct {
    session_deleted: bool = false,
    local_cleanup_failed: bool = false,
};

pub const Session = struct {
    issuer: []u8,
    client_id: []u8,
    access_token: []u8,
    refresh_token: []u8,
    expires_at_ms: i64,
    scope: []u8,
    token_type: []u8,
    team_slug: ?[]u8 = null,
    team_id: ?[]u8 = null,
    /// The Vercel account the login belongs to, from the `sub` claim of the
    /// sign-in's ID token; null for a login saved before fx read it. It is
    /// part of the login's key (`login_store.keyFor`).
    account_id: ?[]u8 = null,
    /// The Vercel account fx checked these tokens belong to, kept only in the
    /// old one-login record (`old_account_field`). Old fx keeps no such field
    /// and drops it whenever it writes the record, so a record without it was
    /// last written by an older fx: a renewal, a sign-in, or a team pick
    /// there (`checkOldLogin`).
    fx_account: ?[]u8 = null,

    pub fn deinit(self: *Session, alloc: Allocator) void {
        alloc.free(self.issuer);
        alloc.free(self.client_id);
        secret.zeroAndFree(alloc, self.access_token);
        secret.zeroAndFree(alloc, self.refresh_token);
        alloc.free(self.scope);
        alloc.free(self.token_type);
        if (self.team_slug) |value| alloc.free(value);
        if (self.team_id) |value| alloc.free(value);
        if (self.account_id) |value| alloc.free(value);
        if (self.fx_account) |value| alloc.free(value);
        self.* = undefined;
    }

    pub fn expired(self: Session, now_ms: i64) bool {
        return refresh_deadline_ms(self.expires_at_ms) <= now_ms;
    }
};

const FileObservation = union(enum) {
    absent,
    valid: Session,
    unusable,

    fn state(self: FileObservation) FileState {
        return switch (self) {
            .absent => .absent,
            .valid => .valid,
            .unusable => .unusable,
        };
    }

    fn takeSession(self: *FileObservation) ?Session {
        return switch (self.*) {
            .valid => |session| blk: {
                self.* = .absent;
                break :blk session;
            },
            else => null,
        };
    }

    fn deinit(self: *FileObservation, alloc: Allocator) void {
        switch (self.*) {
            .valid => |*session| session.deinit(alloc),
            else => {},
        }
        self.* = .absent;
    }
};

const KeychainObservation = union(enum) {
    absent,
    valid: Session,
    invalid,
    unavailable: KeychainError,

    fn state(self: KeychainObservation) KeychainState {
        return switch (self) {
            .absent => .absent,
            .valid => .valid,
            .invalid => .invalid,
            .unavailable => .unavailable,
        };
    }

    fn takeSession(self: *KeychainObservation) ?Session {
        return switch (self.*) {
            .valid => |session| blk: {
                self.* = .absent;
                break :blk session;
            },
            else => null,
        };
    }

    fn storageError(self: KeychainObservation) (KeychainError || error{
        InvalidOAuthKeychainSession,
        InvalidOAuthStorageState,
    }) {
        return switch (self) {
            .invalid => error.InvalidOAuthKeychainSession,
            .unavailable => |err| err,
            else => error.InvalidOAuthStorageState,
        };
    }

    fn deinit(self: *KeychainObservation, alloc: Allocator) void {
        switch (self.*) {
            .valid => |*session| session.deinit(alloc),
            else => {},
        }
        self.* = .absent;
    }
};

fn observeAuthFile(alloc: Allocator, fx_dir: *std.Io.Dir) !FileObservation {
    var current = (session_presence.openCurrent(fx_dir.*, auth_file_name) catch |err| {
        debug_trace.logf("auth", "session load failed source=file step=open err={t}", .{err});
        return .unusable;
    }) orelse return .absent;
    defer current.file.close(io_mod.getIo());
    var file = current.file;

    const stat = current.stat;
    if (stat.kind != .file or stat.nlink != 1 or stat.permissions.toMode() & 0o077 != 0 or stat.size > max_auth_file_bytes) {
        debug_trace.logf("auth", "session load failed source=file step=permissions err=InsecureAuthFile", .{});
        return .unusable;
    }

    var wiping: secret.Wiping = .init(alloc);
    const bytes = io_mod.readFileToEnd(wiping.allocator(), &file, max_auth_file_bytes + 1) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            debug_trace.logf("auth", "session load failed source=file step=read err={t}", .{err});
            return .unusable;
        },
    };
    defer secret.zeroAndFree(alloc, bytes);
    const session = parse(alloc, bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            debug_trace.logf("auth", "session load failed source=file step=parse err={t}", .{err});
            return .unusable;
        },
    };
    return .{ .valid = session };
}

fn observeKeychain(alloc: Allocator, keychain: KeychainBackend) !KeychainObservation {
    const maybe_bytes = keychain.load(alloc) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.KeychainItemNotFound => return .absent,
        else => return .{ .unavailable = err },
    };
    const bytes = maybe_bytes orelse return .absent;
    defer secret.zeroAndFree(alloc, bytes);
    if (bytes.len > max_auth_file_bytes) return .invalid;
    const session = parse(alloc, bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .invalid,
    };
    return .{ .valid = session };
}

fn publishAndVerifyKeychain(alloc: Allocator, keychain: KeychainBackend, session: Session) !void {
    const bytes = try stringify(alloc, session);
    defer secret.zeroAndFree(alloc, bytes);
    try validateSerializedSession(alloc, bytes, schema_version);
    try keychain.store(bytes);
    const persisted = keychain.load(alloc) catch |err| switch (err) {
        error.KeychainItemNotFound => return error.OAuthSessionKeychainWriteMismatch,
        else => return err,
    } orelse return error.OAuthSessionKeychainWriteMismatch;
    defer secret.zeroAndFree(alloc, persisted);
    if (!std.mem.eql(u8, bytes, persisted)) return error.OAuthSessionKeychainWriteMismatch;
}

fn authFileExists(fx_dir: *std.Io.Dir) !bool {
    _ = fx_dir.statFile(io_mod.getIo(), auth_file_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

// ---------------------------------------------------------------- login store
//
// One Vercel login per login key, side by side (`tests/tla/auth/LoginPerTeam.tla`,
// design B, with tokens kept once per account). An entry per key,
// `logins/<key>.json`, names the login's team, account, and credential and
// holds no secret; the index, `logins.json`, lists the keys and names the one
// a new process starts on. Both change under `logins.lock`. The tokens are in
// the credential an entry names, `credentials/<id>.json` or the Keychain item
// `FX_OAUTH_LOGIN_V2.<id>`, renewed under `credentials/<id>.lock`: one per
// account, since a Vercel token belongs to the sign-in and the team is only
// a request header. A sign-in writes only its own entry and its account's
// credential (`NoLostLogin`), a team pick adds an entry for the same
// credential and copies no token (`NoSpentRefresh`), and a process reads only
// the key its chats use (`NoSilentMove`). The old one-login record stays old
// fx's: a new fx reads and renews it in place, under the lock old fx takes,
// and never moves or copies it, since an old fx that still runs reads only
// that record (`OldLoginKept`, planted bug `b-move-legacy`). A team pick on
// it files entries that name it (`login_store.old_record_credential`).

const logins_dir_name = "logins";
const credentials_dir_name = "credentials";
const login_index_file_name = "logins.json";
const login_index_lock_name = "logins.lock";
const old_record_ended_file_name = "auth-ended";
/// Where a rebuild keeps the bytes of an index fx could not parse.
const login_index_unreadable_name = "logins.json.unreadable";
const json_suffix = ".json";
const lock_suffix = ".lock";

/// A file name: a valid key or credential id, and a suffix.
const StoreName = struct {
    bytes: [login_store.max_key_bytes + 8]u8 = undefined,
    len: usize = 0,

    fn of(name: []const u8, suffix: []const u8) StoreName {
        std.debug.assert(login_store.validKey(name));
        var store_name: StoreName = .{};
        @memcpy(store_name.bytes[0..name.len], name);
        @memcpy(store_name.bytes[name.len..][0..suffix.len], suffix);
        store_name.len = name.len + suffix.len;
        return store_name;
    }

    fn slice(self: *const StoreName) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// The Keychain items of the login store's credentials, one per id.
const CredentialKeychain = struct {
    context: ?*anyopaque = null,
    load_fn: *const fn (?*anyopaque, Allocator, []const u8) KeychainError!?[]u8,
    store_fn: *const fn (?*anyopaque, []const u8, []const u8) KeychainError!void,
    delete_fn: *const fn (?*anyopaque, Allocator, []const u8) KeychainError!bool,
    presence_fn: *const fn (?*anyopaque, []const u8) native_keychain.Error!host_contract.SecretStorePresence,
};

const native_credential_keychain: CredentialKeychain = .{
    .load_fn = nativeCredentialLoad,
    .store_fn = nativeCredentialStore,
    .delete_fn = nativeCredentialDelete,
    .presence_fn = nativeCredentialPresence,
};

fn nativeCredentialLoad(_: ?*anyopaque, alloc: Allocator, id: []const u8) KeychainError!?[]u8 {
    return native_keychain.loadLoginEntry(alloc, id) catch |err| switch (err) {
        error.KeychainItemNotFound => null,
        else => err,
    };
}

fn nativeCredentialStore(_: ?*anyopaque, id: []const u8, value: []const u8) KeychainError!void {
    return native_keychain.storeLoginEntry(id, value);
}

fn nativeCredentialDelete(_: ?*anyopaque, alloc: Allocator, id: []const u8) KeychainError!bool {
    return native_keychain.deleteLoginEntry(alloc, id);
}

fn nativeCredentialPresence(_: ?*anyopaque, id: []const u8) native_keychain.Error!host_contract.SecretStorePresence {
    return native_keychain.loginEntryPresence(id);
}

/// Tests only: the credentials of the fake Keychain (`FakeOAuthKeychain.install`).
var test_credential_keychain: ?CredentialKeychain = null;

fn credentialKeychain() CredentialKeychain {
    if (comptime builtin.is_test) {
        if (test_credential_keychain) |fake| return fake;
    }
    return native_credential_keychain;
}

/// The login key bound to one vault or runtime instance. It binds to the
/// index's last key on the first read, and moves only by explicit choice: a
/// sign-in or team pick through this binding. Another process's sign-in never
/// moves it (`LoginPerTeam.tla` `NoSilentMove`). It holds for one profile: a
/// read under another HOME, as each test has, starts unbound.
pub const RouteBinding = struct {
    mutex: std.Io.Mutex = .init,
    key: login_store.KeyBuffer = .{},
    home_digest: [32]u8 = @splat(0),
    bound: bool = false,
    /// The account fx checked the old record's login belongs to, for chats
    /// using that login under this binding; null until fx checks or reads it
    /// (`checkOldLogin`).
    old_account: ?login_store.CredentialBuffer = null,
    /// The team the old record named when this binding took it in place: the
    /// team its chats keep when an older fx moves the record to another team
    /// and fx checks the account is still the same (`OldLoginTeam`).
    old_team: OldLoginTeam = .{},
    /// The issuer names no account for an access token, so fx cannot check
    /// one: the old record's login is used as it is (`OldLoginCheck.learn`).
    old_account_uncheckable: bool = false,

    const Snapshot = struct {
        key: login_store.KeyBuffer,
        home_digest: [32]u8,
        bound: bool,
        old_account: ?login_store.CredentialBuffer,
        old_team: OldLoginTeam,
        old_account_uncheckable: bool,
    };

    pub fn init() RouteBinding {
        return .{};
    }

    fn hashHome(home: []const u8) [32]u8 {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(home, &digest, .{});
        return digest;
    }

    /// Makes `key` this binding's login key for the active HOME.
    pub fn bind(self: *RouteBinding, key: []const u8) !void {
        const home = io_mod.homeDir() orelse return error.HomeNotSet;
        var buffer: login_store.KeyBuffer = .{};
        try buffer.set(key);
        const digest = hashHome(home);
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        // Another profile shares nothing with this one's old login; another key
        // of the same profile, as a team pick gives, no longer reads the old
        // record in place, though its login can still be the old record's.
        if (!self.sameHomeLocked(digest)) {
            self.old_account = null;
            self.old_account_uncheckable = false;
            self.old_team = .{};
        } else if (!std.mem.eql(u8, self.key.slice(), key)) {
            self.old_team = .{};
        }
        self.key = buffer;
        self.home_digest = digest;
        self.bound = true;
        debug_trace.logf("auth", "login key bound key_bytes={d} account={}", .{ key.len, login_store.hasAccount(key) });
    }

    /// Returns a copy of the bound login key, or null before the first read or
    /// under another HOME. The caller owns the result.
    pub fn keyAlloc(self: *RouteBinding, alloc: Allocator) !?[]u8 {
        var key: login_store.KeyBuffer = .{};
        if (!self.readKey(&key)) return null;
        return try alloc.dupe(u8, key.slice());
    }

    /// Resets this binding to unbound, clearing remembered old-login metadata.
    pub fn clear(self: *RouteBinding) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.key = .{};
        self.home_digest = @splat(0);
        self.bound = false;
        self.old_account = null;
        self.old_team = .{};
        self.old_account_uncheckable = false;
    }

    /// Whether this binding currently holds a key for the active HOME.
    pub fn isBound(self: *RouteBinding) bool {
        const home = io_mod.homeDir() orelse return false;
        const digest = hashHome(home);
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.sameHomeLocked(digest);
    }

    pub const StorageKind = enum { unbound, legacy, keyed, busy };

    /// Non-blocking snapshot of whether this binding targets a legacy or keyed
    /// login for the active HOME. Returns `.busy` if the mutex is contended.
    pub fn tryStorageKind(self: *RouteBinding) StorageKind {
        const home = io_mod.homeDir() orelse return .unbound;
        const digest = hashHome(home);
        if (!self.mutex.tryLock()) return .busy;
        defer self.mutex.unlock(io_mod.getIo());
        if (!self.sameHomeLocked(digest)) return .unbound;
        if (self.old_account != null or
            self.old_account_uncheckable or
            self.old_team.id != null or
            self.old_team.slug != null or
            std.mem.eql(u8, self.key.slice(), "_"))
        {
            return .legacy;
        }
        return .keyed;
    }

    fn snapshot(self: *RouteBinding) Snapshot {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return .{
            .key = self.key,
            .home_digest = self.home_digest,
            .bound = self.bound,
            .old_account = self.old_account,
            .old_team = self.old_team,
            .old_account_uncheckable = self.old_account_uncheckable,
        };
    }

    fn applyLocked(self: *RouteBinding, state: Snapshot) void {
        self.key = state.key;
        self.home_digest = state.home_digest;
        self.bound = state.bound;
        self.old_account = state.old_account;
        self.old_team = state.old_team;
        self.old_account_uncheckable = state.old_account_uncheckable;
    }

    /// Copies `other`'s binding state into `self` when `self` is unbound and
    /// `other` is bound, without holding both mutexes at once. When `self` is
    /// already bound to the same profile and key, adopts any missing legacy
    /// `old_account` or `old_team` metadata without changing `self.key` or
    /// overwriting differing values.
    pub fn adoptIfUnbound(self: *RouteBinding, other: *RouteBinding) void {
        if (self == other) return;
        const state = other.snapshot();
        if (!state.bound) return;
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!self.bound) {
            self.applyLocked(state);
            return;
        }
        if (!std.mem.eql(u8, &self.home_digest, &state.home_digest)) return;
        if (!std.mem.eql(u8, self.key.slice(), state.key.slice())) return;
        if (self.old_account) |*existing| {
            if (state.old_account) |*incoming| {
                if (!std.mem.eql(u8, existing.slice(), incoming.slice())) return;
            }
        } else if (state.old_account) |incoming| {
            self.old_account = incoming;
        }
        const id_conflicts = if (self.old_team.id) |*existing|
            (if (state.old_team.id) |*incoming| !std.mem.eql(u8, existing.slice(), incoming.slice()) else false)
        else
            false;
        const slug_conflicts = if (self.old_team.slug) |*existing|
            (if (state.old_team.slug) |*incoming| !std.mem.eql(u8, existing.slice(), incoming.slice()) else false)
        else
            false;
        if (!id_conflicts and !slug_conflicts) {
            if (self.old_team.id == null) self.old_team.id = state.old_team.id;
            if (self.old_team.slug == null) self.old_team.slug = state.old_team.slug;
        }
        if (self.old_account == null and state.old_account_uncheckable) {
            self.old_account_uncheckable = true;
        }
    }

    /// Copies `other`'s binding state into `self` unconditionally, without
    /// holding both mutexes at once.
    pub fn copyFrom(self: *RouteBinding, other: *RouteBinding) void {
        if (self == other) return;
        const state = other.snapshot();
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.applyLocked(state);
    }

    fn sameHomeLocked(self: *const RouteBinding, home_digest: [32]u8) bool {
        return self.bound and std.mem.eql(u8, &self.home_digest, &home_digest);
    }

    fn readKey(self: *RouteBinding, out: *login_store.KeyBuffer) bool {
        const home = io_mod.homeDir() orelse return false;
        const digest = hashHome(home);
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!self.sameHomeLocked(digest)) return false;
        out.* = self.key;
        return true;
    }

    fn oldAccount(self: *RouteBinding) ?login_store.CredentialBuffer {
        const home = io_mod.homeDir() orelse return null;
        const digest = hashHome(home);
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!self.sameHomeLocked(digest)) return null;
        return self.old_account;
    }

    fn noteOldAccount(self: *RouteBinding, account: []const u8) void {
        const home = io_mod.homeDir() orelse return;
        var buffer: login_store.CredentialBuffer = .{};
        buffer.set(account) catch return;
        const digest = hashHome(home);
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!self.sameHomeLocked(digest)) return;
        self.old_account = buffer;
    }

    fn oldTeam(self: *RouteBinding) OldLoginTeam {
        const home = io_mod.homeDir() orelse return .{};
        const digest = hashHome(home);
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!self.sameHomeLocked(digest)) return .{};
        return self.old_team;
    }

    fn noteOldTeam(self: *RouteBinding, session: Session) void {
        const home = io_mod.homeDir() orelse return;
        const team = OldLoginTeam.of(session);
        if (!team.known()) return;
        const digest = hashHome(home);
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!self.sameHomeLocked(digest)) return;
        self.old_team = team;
    }

    fn markOldAccountUncheckable(self: *RouteBinding) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.old_account_uncheckable = true;
    }

    fn isOldAccountUncheckable(self: *RouteBinding) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.old_account_uncheckable;
    }

    fn forgetOldLogin(self: *RouteBinding) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.old_account = null;
        self.old_team = .{};
    }
};

/// A team as the old record names it: by id, by slug, or both.
const OldLoginTeam = struct {
    id: ?login_store.CredentialBuffer = null,
    slug: ?login_store.CredentialBuffer = null,

    fn of(session: Session) OldLoginTeam {
        var team: OldLoginTeam = .{};
        if (session.team_id) |value| {
            var buffer: login_store.CredentialBuffer = .{};
            if (buffer.set(value)) |_| {
                team.id = buffer;
            } else |_| {}
        }
        if (session.team_slug) |value| {
            var buffer: login_store.CredentialBuffer = .{};
            if (buffer.set(value)) |_| {
                team.slug = buffer;
            } else |_| {}
        }
        return team;
    }

    fn known(self: OldLoginTeam) bool {
        return self.id != null or self.slug != null;
    }
};

/// What a chat does with the old record's login, which an older fx can
/// change at any time: renew it, sign in again, or pick another team.
const OldLoginUse = enum {
    /// The chat sends with it, under the chat's own team.
    use,
    /// Only a check of the account its tokens belong to decides: the record
    /// does not say, as an older fx wrote it last.
    verify,
    /// The chat must not send with it: it holds another account's login, or
    /// one fx cannot check for the chat's team. The chat waits for the
    /// person to confirm their account (`error.OldFxLoginChanged`).
    changed,
};

/// Decides `OldLoginUse` from the account the record says fx checked
/// (`record_account`), the account the chat's login was checked as
/// (`expected`), and whether the record still names the chat's team. A chat
/// with no checked account takes the record of its own team as it is: it has
/// nothing to compare, and the record is the login it started with.
fn checkOldLogin(record_account: ?[]const u8, expected: ?[]const u8, same_team: bool) OldLoginUse {
    const known = expected orelse return if (same_team) .use else .changed;
    const account = record_account orelse return .verify;
    return if (std.mem.eql(u8, account, known)) .use else .changed;
}

/// Whether `account` is the account fx checked for `binding`'s old login,
/// which every later read of the old record is checked against.
pub fn isProcessOldAccountWith(account: []const u8, binding: ?*RouteBinding) bool {
    const b = binding orelse return false;
    var known = b.oldAccount() orelse return false;
    return std.mem.eql(u8, known.slice(), account);
}

/// Notes that the issuer names no account for an access token, so a check of
/// the old record's account cannot run under `binding`.
pub fn noteOldAccountUncheckableWith(binding: ?*RouteBinding) void {
    if (binding) |b| b.markOldAccountUncheckable();
}

/// Gives `session` this binding's old team in place of the record's, so a
/// chat keeps its team when an older fx moved the record to another.
fn keepProcessOldTeam(alloc: Allocator, session: *Session, team: OldLoginTeam) Allocator.Error!void {
    const id = if (team.id) |value| try alloc.dupe(u8, value.slice()) else null;
    errdefer if (id) |value| alloc.free(value);
    const slug = if (team.slug) |value| try alloc.dupe(u8, value.slice()) else null;
    if (session.team_id) |value| alloc.free(value);
    if (session.team_slug) |value| alloc.free(value);
    session.team_id = id;
    session.team_slug = slug;
}

/// A login read for this binding's chats, with what they may do with it
/// when it is the old record's (`checkOldLogin`).
pub const CheckedLogin = union(enum) {
    none,
    /// The chats send with it.
    use: Session,
    /// The chats may send with it, but fx has not checked the account of the
    /// old record's tokens yet: a prompt checks it first, which later checks
    /// compare against.
    learn: Session,
    /// It waits for fx to check its account (`OldLoginUse.verify`).
    verify,
    /// It waits for the person to confirm their account (`OldLoginUse.changed`).
    changed,
};

/// Whether the old record `session` names `key`'s team, by its team id or
/// the slug it was saved under. An old record names no account.
fn oldRecordNamesKey(session: Session, key: []const u8) bool {
    if (login_store.hasAccount(key)) return false;
    const own = sessionKey(session) catch return false;
    if (std.mem.eql(u8, own.slice(), key)) return true;
    if (session.team_slug) |slug| return std.mem.eql(u8, slug, key);
    return false;
}

/// Whether the old record `session` may reach `binding`'s chats at all, as
/// `checkOldRecordForProcess` decides before any account check: an unbound
/// binding takes it (binding its key), and a bound one only when it names the
/// binding's team or the binding took the record in place before.
fn oldRecordMayServeProcess(session: Session, binding: ?*RouteBinding) bool {
    const b = binding orelse return true;
    var bound: login_store.KeyBuffer = .{};
    if (!b.readKey(&bound)) {
        const key = sessionKey(session) catch return true;
        b.bind(key.slice()) catch |err| {
            debug_trace.logf("auth", "old login served unbound err={s}", .{@errorName(err)});
        };
        return true;
    }
    if (login_store.hasAccount(bound.slice())) return false;
    return oldRecordNamesKey(session, bound.slice()) or b.oldTeam().known();
}

/// What `binding`'s chats may do with the old record `session`, read in
/// place; it takes `session`. A binding with no key yet takes the record
/// as its first login. A key that names an account is never the record's,
/// and a record of another team serves only a binding that took the record
/// in place before an older fx moved it, and only when fx checks the account
/// is the same (`LoginPerTeam.tla` `NoSilentMove`).
fn checkOldRecordForProcess(alloc: Allocator, session: Session, binding: ?*RouteBinding) CheckedLogin {
    var owned = session;
    var bound: login_store.KeyBuffer = .{};
    const is_bound = if (binding) |b| b.readKey(&bound) else false;
    if (!is_bound) {
        const key = sessionKey(owned) catch {
            owned.deinit(alloc);
            return .none;
        };
        if (binding) |b| b.bind(key.slice()) catch |err| {
            debug_trace.logf("auth", "old login served unbound err={s}", .{@errorName(err)});
        };
        bound = key;
    }
    if (login_store.hasAccount(bound.slice())) {
        debug_trace.logf("auth", "old login withheld reason=another_key", .{});
        owned.deinit(alloc);
        return .none;
    }
    const same_team = oldRecordNamesKey(owned, bound.slice());
    const own_team: OldLoginTeam = if (binding) |b| b.oldTeam() else .{};
    if (!same_team and !own_team.known()) {
        debug_trace.logf("auth", "old login withheld reason=another_key", .{});
        owned.deinit(alloc);
        return .none;
    }
    const expected = if (binding) |b| b.oldAccount() else null;
    const use = checkOldLogin(owned.fx_account, if (expected) |*value| value.slice() else null, same_team);
    switch (use) {
        .use => {},
        .verify, .changed => {
            debug_trace.logf("auth", "old login withheld reason={t} same_team={}", .{ use, same_team });
            owned.deinit(alloc);
            return if (use == .verify) .verify else .changed;
        },
    }
    if (same_team) {
        if (binding) |b| {
            b.noteOldTeam(owned);
            if (expected == null) if (owned.fx_account) |account| b.noteOldAccount(account);
        }
    } else {
        keepProcessOldTeam(alloc, &owned, own_team) catch {
            owned.deinit(alloc);
            return .none;
        };
        debug_trace.logf("auth", "old login used for the chat's own team reason=same_account", .{});
    }
    const uncheckable = if (binding) |b| b.isOldAccountUncheckable() else false;
    if (expected == null and owned.fx_account == null and !uncheckable) return .{ .learn = owned };
    return .{ .use = owned };
}

fn oldRecordDigest(session: Session) [64]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    defer std.crypto.secureZero(u8, std.mem.asBytes(&hasher));
    hasher.update("v1\x00");
    hasher.update(session.access_token);
    hasher.update("\x00");
    hasher.update(session.refresh_token);
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn writeOldRecordEndedMarker(alloc: Allocator, fx_dir: *io_mod.VerifiedDir, session: Session) !void {
    const hex = oldRecordDigest(session);
    var line: [65]u8 = undefined;
    @memcpy(line[0..64], &hex);
    line[64] = '\n';
    try io_mod.durableReplaceVerified(alloc, fx_dir, old_record_ended_file_name, &line);
}

fn deleteEndedMarkerInDir(fx_dir: std.Io.Dir) void {
    fx_dir.deleteFile(io_mod.getIo(), old_record_ended_file_name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => debug_trace.logf("auth", "ended marker delete failed err={s}", .{@errorName(err)}),
    };
}

const EndedMarkerBytes = struct {
    buf: [66]u8 = undefined,
    len: usize = 0,
    fn slice(self: *const @This()) []const u8 {
        return self.buf[0..self.len];
    }
};

fn readEndedMarker(fx_dir: std.Io.Dir) ?EndedMarkerBytes {
    var file = io_mod.openExistingReadOnlyRegularFile(fx_dir, old_record_ended_file_name, .no_follow) catch return null;
    defer file.close(io_mod.getIo());
    const stat = file.stat(io_mod.getIo()) catch return null;
    if (stat.kind != .file or stat.nlink != 1) return null;
    var reader_buf: [66]u8 = undefined;
    var reader = file.reader(io_mod.getIo(), &reader_buf);
    var out: EndedMarkerBytes = .{};
    const n = reader.interface.readSliceShort(&out.buf) catch return null;
    if (n == out.buf.len) return null;
    out.len = n;
    return out;
}

/// Whether the last listed v2 fx login in `logins.json` was retired after a
/// terminal refresh refusal. Never creates or changes permissions on the
/// profile folder.
pub fn v2EndedMarkerPresent() bool {
    return v2EndedMarkerPresentWith(null);
}

/// Whether `binding`'s key is listed in `ended_keys` in `logins.json`, or (when
/// unbound) whether `last_ended` is true. Never creates or changes permissions
/// on the profile folder.
pub fn v2EndedMarkerPresentWith(binding: ?*RouteBinding) bool {
    if (comptime without_login_store or host_target.is_wasm) return false;
    var store = (LoginStore.open(.read_only) catch return false) orelse return false;
    defer store.close();
    var scratch: [4096]u8 = undefined;
    var buffer_first: std.heap.BufferFirstAllocator = .init(&scratch, std.heap.page_allocator);
    const alloc = buffer_first.allocator();
    var index = store.readIndex(alloc) catch return false;
    defer index.deinit(alloc);
    var key: login_store.KeyBuffer = .{};
    if (binding) |b| if (b.readKey(&key)) {
        return index.containsEnded(key.slice());
    };
    return index.last_ended;
}

/// Clears v2 ended state in `logins.json` (under `logins.lock`, when set) and
/// removes any legacy `auth-ended` marker from the existing profile folder.
/// Never creates or changes permissions on the folder when nothing in the index
/// needs updating.
pub fn clearEndedMarker() void {
    if (comptime without_login_store or host_target.is_wasm) return;
    {
        var fx_dir = (openExistingNativeFxDir(false) catch return) orelse return;
        defer fx_dir.close();
        deleteEndedMarkerInDir(fx_dir.dir);
    }
    var scratch: [4096]u8 = undefined;
    var buffer_first: std.heap.BufferFirstAllocator = .init(&scratch, std.heap.page_allocator);
    const alloc = buffer_first.allocator();
    const has_ended = blk: {
        var ro_store = (LoginStore.open(.read_only) catch return) orelse return;
        defer ro_store.close();
        var index = ro_store.readIndex(alloc) catch return;
        defer index.deinit(alloc);
        break :blk index.ended_keys.items.len > 0 or index.last_ended;
    };
    if (!has_ended) return;
    var store = (LoginStore.open(.write_existing) catch return) orelse return;
    defer store.close();
    var lock = store.lockIndex() catch return;
    defer lock.release();
    var loaded = store.readIndexForChange(alloc) catch return;
    defer loaded.index.deinit(alloc);
    if (loaded.index.clearEnded(alloc) or loaded.needs_write) {
        store.writeIndex(alloc, &loaded.index) catch |err| {
            debug_trace.logf("auth", "ended index clear failed err={s}", .{@errorName(err)});
        };
    }
}

fn isOldRecordEnded(session: Session) bool {
    var fx_dir = (openExistingNativeFxDir(false) catch return false) orelse return false;
    defer fx_dir.close();
    const marker = readEndedMarker(fx_dir.dir) orelse return false;
    const raw = marker.slice();
    if (raw.len != 65 or raw[64] != '\n') return false;
    const expected = oldRecordDigest(session);
    return std.mem.eql(u8, raw[0..64], &expected);
}

/// Whether the old record holds a login of `key`, by its team id or the slug
/// it was saved under. An old record names no account, so a key that names
/// one is never its.
fn oldRecordHoldsKey(alloc: Allocator, key: []const u8) Allocator.Error!bool {
    if (login_store.hasAccount(key) or !oldRecordPresent()) return false;
    var session = (loadOldRecord(alloc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    }) orelse return false;
    defer session.deinit(alloc);
    if (isOldRecordEnded(session)) return false;
    const own = sessionKey(session) catch return false;
    if (std.mem.eql(u8, own.slice(), key)) return true;
    if (session.team_slug) |slug| return std.mem.eql(u8, slug, key);
    return false;
}

/// What this process's chats may do with a login whose entry names the old
/// record: the record holds the tokens, and the entry the team and the
/// account fx checked when the team was picked (`entry_account`), unless
/// this process checked one since. It takes `session`, which has the entry's
/// team.
fn checkOldRecordEntry(alloc: Allocator, session: Session, entry_account: ?[]const u8, binding: ?*RouteBinding) CheckedLogin {
    var owned = session;
    const process_account = if (binding) |b| b.oldAccount() else null;
    const expected = if (process_account) |*value| value.slice() else entry_account;
    // The binding learned one account and the entry's team was picked for
    // another: no record can be both, so the chat waits for the person.
    const disagree = if (process_account) |*value| if (entry_account) |picked| !std.mem.eql(u8, value.slice(), picked) else false else false;
    const use: OldLoginUse = if (disagree) .changed else checkOldLogin(owned.fx_account, expected, true);
    if (use != .use) {
        debug_trace.logf("auth", "old login withheld reason={t} entry=true", .{use});
        owned.deinit(alloc);
        return if (use == .verify) .verify else .changed;
    }
    const uncheckable = if (binding) |b| b.isOldAccountUncheckable() else false;
    if (expected) |account| {
        if (process_account == null) if (binding) |b| b.noteOldAccount(account);
    } else if (owned.fx_account) |account| {
        if (binding) |b| b.noteOldAccount(account);
    } else if (!uncheckable) {
        return .{ .learn = owned };
    }
    return .{ .use = owned };
}

/// The old record, read in place, with what `binding`'s chats may do with it
/// (`checkOldRecordForProcess`).
fn loadOldRecordForProcess(alloc: Allocator, binding: ?*RouteBinding) !CheckedLogin {
    var session = (try loadOldRecord(alloc)) orelse return .none;
    if (isOldRecordEnded(session)) {
        session.deinit(alloc);
        return error.InvalidGrant;
    }
    // A slug no team can have, such as one with control characters, is left
    // out, as an entry leaves it out (`entryOf`); the team id names the team.
    if (session.team_slug) |slug| if (!types.validGatewayTeam(slug)) {
        alloc.free(slug);
        session.team_slug = null;
    };
    return checkOldRecordForProcess(alloc, session, binding);
}

/// The login store's folders, open. Reads take no lock: every write replaces
/// a file in one rename or an item in one call, so a read sees the value
/// from before or after it.
const LoginStore = struct {
    fx_dir: io_mod.VerifiedDir,
    logins_dir: io_mod.VerifiedDir,
    credentials_dir: io_mod.VerifiedDir,
    backend: StorageBackend,
    keychain: CredentialKeychain,
    /// Tests stand in a failing disk here.
    durable_ops: io_mod.DurableOps = .{},

    const OpenMode = enum { read_only, write_existing, create_if_missing };

    const UnfileResult = enum { removed_unused, removed_still_used, not_removed };
    const UnfileMode = enum { delete, retire };
    const IndexForChange = struct {
        index: login_store.Index,
        needs_write: bool,
    };

    /// Opens the store according to `mode`; null when the profile or the store
    /// does not exist and `mode != .create_if_missing`.
    fn open(mode: OpenMode) !?LoginStore {
        const home = io_mod.homeDir() orelse return error.HomeNotSet;
        var home_dir = io_mod.VerifiedDir{
            .dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }) catch |err| {
                if (err == error.FileNotFound and mode != .create_if_missing) return null;
                return err;
            },
        };
        defer home_dir.close();
        var fx_dir = (try openPrivateDir(&home_dir, profile_paths.rootName(), mode)) orelse return null;
        errdefer fx_dir.close();
        var logins_dir = (try openPrivateDir(&fx_dir, logins_dir_name, mode)) orelse {
            fx_dir.close();
            return null;
        };
        errdefer logins_dir.close();
        const credentials_dir = (try openPrivateDir(&fx_dir, credentials_dir_name, mode)) orelse {
            logins_dir.close();
            fx_dir.close();
            return null;
        };
        return .{
            .fx_dir = fx_dir,
            .logins_dir = logins_dir,
            .credentials_dir = credentials_dir,
            .backend = storageBackend(),
            .keychain = credentialKeychain(),
        };
    }

    fn openPrivateDir(parent: *io_mod.VerifiedDir, name: []const u8, mode: OpenMode) !?io_mod.VerifiedDir {
        return switch (mode) {
            // Never `chmod` existing directories on read-only opens.
            .read_only => io_mod.openRealDirIfPresent(parent, name),
            .write_existing => openExistingPrivateDir(parent, name) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            },
            .create_if_missing => try io_mod.openOrCreateVerifiedPrivateDir(parent, name),
        };
    }

    fn close(self: *LoginStore) void {
        self.credentials_dir.close();
        self.logins_dir.close();
        self.fx_dir.close();
        self.* = undefined;
    }

    fn lockIndex(self: *LoginStore) !io_mod.TimedAdvisoryLock {
        return self.lockIndexWith(LockBudget.start(mutation_lock_wait_ms, null));
    }

    fn lockIndexWith(self: *LoginStore, budget: LockBudget) !io_mod.TimedAdvisoryLock {
        const attempt_started = io_mod.awakeMilliTimestamp();
        if (budget.isCancelled()) {
            if (budget.wait_ms > 0) sign_in_trace.record(.lock_wait, true, "lock=index outcome=Cancelled waited_ms={d} limit_ms={d}", .{
                io_mod.awakeMilliTimestamp() -| attempt_started,
                budget.wait_ms,
            });
            return error.Cancelled;
        }
        var probe: MutationLockProbe = .{ .cancel_flag = budget.cancel_flag };
        const taken = leased_lock.acquireWithCancel(&self.fx_dir, login_index_lock_name, budget.started, budget.wait_ms, .{
            .ctx = &probe,
            .try_lock = MutationLockProbe.tryLock,
        }, "auth", "fx login index", budget.cancel_flag) catch |err| {
            if (budget.wait_ms > 0) sign_in_trace.record(.lock_wait, true, "lock=index outcome={s} waited_ms={d} limit_ms={d}", .{
                if (err == error.LockBusy) "given_up" else @errorName(err),
                io_mod.awakeMilliTimestamp() -| attempt_started,
                budget.wait_ms,
            });
            return err;
        };
        if (budget.wait_ms > 0) sign_in_trace.record(.lock_wait, false, "lock=index outcome=taken waited_ms={d}", .{taken.stamp_ms -| attempt_started});
        return taken.lock;
    }

    fn lockCredential(self: *LoginStore, id: []const u8) !leased_lock.Taken {
        return self.lockCredentialWith(id, LockBudget.start(mutation_lock_wait_ms, null));
    }

    fn lockCredentialWith(self: *LoginStore, id: []const u8, budget: LockBudget) !leased_lock.Taken {
        // The old record's lock is `auth.lock` (`lockOldRecord`).
        if (login_store.namesOldRecord(id)) return error.InvalidCredentialId;
        const attempt_started = io_mod.awakeMilliTimestamp();
        if (budget.isCancelled()) {
            if (budget.wait_ms > 0) sign_in_trace.record(.lock_wait, true, "lock=credential outcome=Cancelled waited_ms={d} limit_ms={d}", .{
                io_mod.awakeMilliTimestamp() -| attempt_started,
                budget.wait_ms,
            });
            return error.Cancelled;
        }
        const name = StoreName.of(id, lock_suffix);
        // A test that waits for a holder of this lock sees it as it sees one
        // of `auth.lock` (`FX_TEST_AUTH_LOCK_CONTENTION`).
        var probe: MutationLockProbe = .{ .fx_dir = self.fx_dir.dir, .cancel_flag = budget.cancel_flag };
        const taken = leased_lock.acquireWithCancel(&self.credentials_dir, name.slice(), budget.started, budget.wait_ms, .{
            .ctx = &probe,
            .try_lock = MutationLockProbe.tryLock,
        }, "auth", "fx login", budget.cancel_flag) catch |err| {
            if (budget.wait_ms > 0) sign_in_trace.record(.lock_wait, true, "lock=credential outcome={s} waited_ms={d} limit_ms={d}", .{
                if (err == error.LockBusy) "given_up" else @errorName(err),
                io_mod.awakeMilliTimestamp() -| attempt_started,
                budget.wait_ms,
            });
            return err;
        };
        if (budget.wait_ms > 0) sign_in_trace.record(.lock_wait, false, "lock=credential outcome=taken waited_ms={d}", .{taken.stamp_ms -| attempt_started});
        return taken;
    }

    /// The index; an empty one when there is none. The caller owns it.
    fn readIndex(self: *LoginStore, alloc: Allocator) !login_store.Index {
        const bytes = (try self.readIndexBytes(alloc)) orelse return .{};
        defer alloc.free(bytes);
        return login_store.parseIndex(alloc, bytes);
    }

    /// The index's bytes, null when there is none; `error.LoginIndexTooLarge`
    /// for one larger than fx reads, before it reads any. The caller owns them.
    fn readIndexBytes(self: *LoginStore, alloc: Allocator) !?[]u8 {
        var current = (try session_presence.openCurrent(self.fx_dir.dir, login_index_file_name)) orelse return null;
        defer current.file.close(io_mod.getIo());
        if (current.stat.kind != .file or current.stat.nlink != 1 or current.stat.permissions.toMode() & 0o077 != 0) return error.InsecureAuthFile;
        if (current.stat.size > login_store.max_index_bytes) return error.LoginIndexTooLarge;
        // `readFileToEnd` refuses a file of exactly its limit.
        return try io_mod.readFileToEnd(alloc, &current.file, login_store.max_index_bytes + 1);
    }

    /// The index for a change made under its lock (`fileEntry`,
    /// `unfileLogin`). An index fx cannot parse, such as garbage or an empty
    /// file, holds no login of its own: every login is in its entry, and
    /// entries change only under this lock. So it is rebuilt from the entries
    /// in `logins/`, with no last key, and its bytes are kept beside it in
    /// `logins.json.unreadable`; the change then writes the rebuilt index.
    /// A newer fx's index or one larger than fx reads stays as it is and
    /// fails the change (R3.5). The caller owns the result.
    fn readIndexForChange(self: *LoginStore, alloc: Allocator) !IndexForChange {
        const bytes = (try self.readIndexBytes(alloc)) orelse return .{ .index = .{}, .needs_write = true };
        defer alloc.free(bytes);
        const index = login_store.parseIndex(alloc, bytes) catch |err| switch (err) {
            error.InvalidLoginIndex => return .{ .index = try self.rebuildIndex(alloc, bytes), .needs_write = true },
            else => return err,
        };
        return .{ .index = index, .needs_write = false };
    }

    /// The index of every entry in `logins/`, after `unparsed`, the bytes of
    /// the index it replaces, are kept beside it. The caller holds the index
    /// lock and owns the result.
    fn rebuildIndex(self: *LoginStore, alloc: Allocator, unparsed: []const u8) !login_store.Index {
        // An empty file holds nothing to keep.
        const keep = unparsed.len > 0;
        if (keep) try io_mod.durableReplaceVerifiedWithOps(alloc, &self.fx_dir, login_index_unreadable_name, unparsed, self.durable_ops);
        var keys = try self.entryKeys(alloc);
        defer {
            for (keys.items) |key| alloc.free(key);
            keys.deinit(alloc);
        }
        var index: login_store.Index = .{};
        errdefer index.deinit(alloc);
        for (keys.items) |key| try index.add(alloc, key, false);
        debug_trace.logf("auth", "login index rebuilt from entries file={s} reason={s} kept={s} keys={d}", .{
            login_index_file_name,
            if (keep) "unparsable" else "empty",
            if (keep) login_index_unreadable_name else "none",
            index.keys.items.len,
        });
        return index;
    }

    /// The keys of the entries in `logins/`, sorted: each file whose name is
    /// a valid key and `.json`. More than an index lists is
    /// `error.TooManyLogins`. The caller owns them.
    fn entryKeys(self: *LoginStore, alloc: Allocator) !std.ArrayList([]u8) {
        var keys: std.ArrayList([]u8) = .empty;
        errdefer {
            for (keys.items) |key| alloc.free(key);
            keys.deinit(alloc);
        }
        var it = self.logins_dir.dir.iterate();
        while (try it.next(io_mod.getIo())) |item| {
            if (item.kind != .file and item.kind != .unknown) continue;
            if (!std.mem.endsWith(u8, item.name, json_suffix)) continue;
            const key = item.name[0 .. item.name.len - json_suffix.len];
            if (!login_store.validKey(key)) continue;
            if (keys.items.len >= login_store.max_index_keys) return error.TooManyLogins;
            const owned = try alloc.dupe(u8, key);
            errdefer alloc.free(owned);
            try keys.append(alloc, owned);
        }
        sort_utils.sort([]u8, keys.items, {}, sort_utils.lessThanOwnedBytes);
        return keys;
    }

    /// Whether `logins/` holds an entry file for exactly `key`.
    fn entryFilePresent(self: *LoginStore, key: []const u8) bool {
        if (!login_store.validKey(key)) return false;
        const name = StoreName.of(key, json_suffix);
        _ = self.logins_dir.dir.statFile(io_mod.getIo(), name.slice(), .{ .follow_symlinks = false }) catch return false;
        return true;
    }

    fn serializeIndex(alloc: Allocator, index: *const login_store.Index) ![]u8 {
        const text = try login_store.stringifyIndex(alloc, index);
        if (text.len > login_store.max_index_bytes) {
            alloc.free(text);
            return error.LoginIndexTooLarge;
        }
        return text;
    }

    fn writeIndexBytes(self: *LoginStore, alloc: Allocator, text: []const u8) !void {
        try io_mod.durableReplaceVerifiedWithOps(alloc, &self.fx_dir, login_index_file_name, text, self.durable_ops);
    }

    fn writeIndex(self: *LoginStore, alloc: Allocator, index: *const login_store.Index) !void {
        const text = try serializeIndex(alloc, index);
        defer alloc.free(text);
        try self.writeIndexBytes(alloc, text);
    }

    /// The entry filed under exactly `key`, listed or not; null when none.
    /// Rejects entries whose `account_id` disagrees with `key`'s account prefix.
    /// The caller owns it.
    fn readEntry(self: *LoginStore, alloc: Allocator, key: []const u8) !?login_store.Entry {
        var entry = (try self.readEntryUnchecked(alloc, key)) orelse return null;
        if (login_store.hasAccount(key) and accountIdsConflict(entry.account_id, keyAccountPrefix(key))) {
            entry.deinit(alloc);
            debug_trace.logf("auth", "login entry load failed step=account_mismatch", .{});
            return error.InvalidAuthSession;
        }
        return entry;
    }

    fn readEntryUnchecked(self: *LoginStore, alloc: Allocator, key: []const u8) !?login_store.Entry {
        const name = StoreName.of(key, json_suffix);
        var current = (try session_presence.openCurrent(self.logins_dir.dir, name.slice())) orelse return null;
        defer current.file.close(io_mod.getIo());
        if (current.stat.kind != .file or current.stat.nlink != 1 or current.stat.permissions.toMode() & 0o077 != 0) return error.InsecureAuthFile;
        if (current.stat.size > login_store.max_entry_bytes) return error.StreamTooLong;
        // `readFileToEnd` refuses a file of exactly its limit (J-18).
        const bytes = try io_mod.readFileToEnd(alloc, &current.file, login_store.max_entry_bytes + 1);
        defer alloc.free(bytes);
        if (bytes.len > login_store.max_entry_bytes) return error.StreamTooLong;
        return login_store.parseEntry(alloc, bytes) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                debug_trace.logf("auth", "login entry load failed step=parse err={t}", .{err});
                return error.InvalidAuthSession;
            },
        };
    }

    /// Writes `entry` under `key`. The caller holds the index lock.
    fn writeEntry(self: *LoginStore, alloc: Allocator, key: []const u8, entry: login_store.Entry) !void {
        const text = try login_store.stringifyEntry(alloc, entry);
        defer alloc.free(text);
        if (text.len > login_store.max_entry_bytes) return error.InvalidLoginEntry;
        var round_trip = try login_store.parseEntry(alloc, text);
        round_trip.deinit(alloc);
        const name = StoreName.of(key, json_suffix);
        try io_mod.durableReplaceVerifiedWithOps(alloc, &self.logins_dir, name.slice(), text, self.durable_ops);
    }

    fn deleteEntry(self: *LoginStore, key: []const u8) !bool {
        const name = StoreName.of(key, json_suffix);
        return self.deleteFile(&self.logins_dir, name.slice());
    }

    fn deleteFile(self: *LoginStore, dir: *io_mod.VerifiedDir, name: []const u8) !bool {
        dir.dir.deleteFile(io_mod.getIo(), name) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        try self.durable_ops.sync_dir(self.durable_ops.ctx, dir.dir);
        return true;
    }

    /// The tokens of credential `id`, as a login with no team; null when
    /// there are none. The caller owns it.
    fn readCredential(self: *LoginStore, alloc: Allocator, id: []const u8) !?Session {
        if (login_store.namesOldRecord(id)) return loadOldRecord(alloc);
        switch (self.backend) {
            .macos_keychain => {
                const bytes = (try self.keychain.load_fn(self.keychain.context, alloc, id)) orelse return null;
                defer secret.zeroAndFree(alloc, bytes);
                if (bytes.len > max_auth_file_bytes) return error.StreamTooLong;
                return try parseStoredCredential(alloc, bytes);
            },
            .profile_file => {
                const name = StoreName.of(id, json_suffix);
                var current = (try session_presence.openCurrent(self.credentials_dir.dir, name.slice())) orelse return null;
                defer current.file.close(io_mod.getIo());
                const stat = current.stat;
                if (stat.kind != .file or stat.nlink != 1 or stat.permissions.toMode() & 0o077 != 0) return error.InsecureAuthFile;
                if (stat.size > max_auth_file_bytes) return error.StreamTooLong;
                var wiping: secret.Wiping = .init(alloc);
                // `readFileToEnd` refuses a file of exactly its limit (J-18).
                const bytes = try io_mod.readFileToEnd(wiping.allocator(), &current.file, max_auth_file_bytes + 1);
                defer secret.zeroAndFree(alloc, bytes);
                if (bytes.len > max_auth_file_bytes) return error.StreamTooLong;
                return try parseStoredCredential(alloc, bytes);
            },
        }
    }

    /// Writes the tokens of `session` as credential `id`, and reads them
    /// back. The caller holds the credential's lock. The old record is
    /// written only under its own lock (`KeyMutation.save`).
    fn writeCredentialWithLock(
        self: *LoginStore,
        alloc: Allocator,
        id: []const u8,
        session: Session,
        lock_file: ?std.Io.File,
        stamp_ms: ?*i64,
    ) !void {
        if (login_store.namesOldRecord(id)) return error.InvalidCredentialId;
        var tokens = session;
        tokens.team_id = null;
        tokens.team_slug = null;
        const text = try stringifyCredential(alloc, tokens);
        defer secret.zeroAndFree(alloc, text);
        try validateSerializedSession(alloc, text, entry_schema_version);
        switch (self.backend) {
            .macos_keychain => {
                restampOptional(lock_file, stamp_ms);
                try self.keychain.store_fn(self.keychain.context, id, text);
            },
            .profile_file => {
                try takeTestFailingSave();
                const name = StoreName.of(id, json_suffix);
                try io_mod.durableReplaceVerifiedWithOps(alloc, &self.credentials_dir, name.slice(), text, self.durable_ops);
            },
        }
        if (self.backend == .macos_keychain) restampOptional(lock_file, stamp_ms);
        var written = (try self.readCredential(alloc, id)) orelse return error.LoginCredentialNotSaved;
        defer written.deinit(alloc);
        if (!sameTokens(written, session)) return error.LoginCredentialNotSaved;
    }

    /// Deletes credential `id` unless `expected_account_id` is non-null and a
    /// readable credential at `id` belongs to a different account.
    fn deleteCredentialIfAccountMatches(
        self: *LoginStore,
        alloc: Allocator,
        id: []const u8,
        expected_account_id: ?[]const u8,
    ) !bool {
        if (login_store.namesOldRecord(id)) return false;
        if (expected_account_id != null) {
            const maybe_existing = self.readCredential(alloc, id) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // Missing or unreadable credentials must still be removable on cleanup.
                else => null,
            };
            if (maybe_existing) |existing| {
                var owned = existing;
                defer owned.deinit(alloc);
                if (accountIdsConflict(owned.account_id, expected_account_id)) {
                    debug_trace.logf("auth", "credential delete skipped reason=account_mismatch", .{});
                    return false;
                }
            }
        }
        return self.deleteCredential(alloc, id);
    }

    /// Deletes credential `id`. The old record goes only by a sign-out under
    /// its own lock (`KeyMutation.delete`), so it stays here.
    fn deleteCredential(self: *LoginStore, alloc: Allocator, id: []const u8) !bool {
        if (login_store.namesOldRecord(id)) return false;
        switch (self.backend) {
            .macos_keychain => return self.keychain.delete_fn(self.keychain.context, alloc, id),
            .profile_file => {
                const name = StoreName.of(id, json_suffix);
                return self.deleteFile(&self.credentials_dir, name.slice());
            },
        }
    }

    fn logCredentialPresenceUnavailable(id: []const u8, reason: []const u8) host_contract.SecretStorePresence {
        var tp: TracePath = .from(auth_file_name);
        tp.setStore(credentials_dir_name, id, json_suffix);
        debug_trace.logf("auth", "credential presence unavailable file={s} reason={s}", .{ tp.slice(), reason });
        return .unavailable;
    }

    fn checkCredentialFileStat(id: []const u8, stat: std.Io.File.Stat) ?host_contract.SecretStorePresence {
        if (stat.kind != .file) return logCredentialPresenceUnavailable(id, "not_regular_file");
        if (stat.nlink != 1) return logCredentialPresenceUnavailable(id, "hardlinked");
        if (stat.permissions.toMode() & 0o077 != 0) return logCredentialPresenceUnavailable(id, "insecure_permissions");
        if (stat.size == 0) return logCredentialPresenceUnavailable(id, "empty");
        if (stat.size > max_auth_file_bytes) return logCredentialPresenceUnavailable(id, "too_large");
        return null;
    }

    fn credentialPresence(self: *LoginStore, id: []const u8) host_contract.SecretStorePresence {
        if (login_store.namesOldRecord(id)) return oldRecordPresence();
        switch (self.backend) {
            .macos_keychain => return self.keychain.presence_fn(self.keychain.context, id) catch |err|
                logCredentialPresenceUnavailable(id, @errorName(err)),
            .profile_file => {
                const name = StoreName.of(id, json_suffix);
                const opened = session_presence.openCurrent(self.credentials_dir.dir, name.slice()) catch |err|
                    return logCredentialPresenceUnavailable(id, @errorName(err));
                if (opened) |current| {
                    var file = current.file;
                    defer file.close(io_mod.getIo());
                    if (checkCredentialFileStat(id, current.stat)) |bad| return bad;
                    return .present;
                }
                return .missing;
            },
        }
    }

    fn readLoginFromEntry(self: *LoginStore, alloc: Allocator, entry: login_store.Entry, trace_path: ?*TracePath) !?Session {
        if (trace_path) |tp| {
            if (login_store.namesOldRecord(entry.credential)) {
                tp.set(auth_file_name);
            } else {
                tp.setStore(credentials_dir_name, entry.credential, json_suffix);
            }
        }
        var session = (try self.readCredential(alloc, entry.credential)) orelse return null;
        errdefer session.deinit(alloc);
        if (!login_store.namesOldRecord(entry.credential) and accountIdsConflict(entry.account_id, session.account_id)) {
            debug_trace.logf("auth", "login credential load failed step=account_mismatch", .{});
            return error.InvalidAuthSession;
        }
        try applyEntryMetadata(alloc, &session, entry);
        return session;
    }

    /// The login filed under `key`, as `readLogin` reads it, with what this
    /// process's chats may do with it when its entry names the old record
    /// (`checkOldRecordEntry`).
    fn readLoginChecked(self: *LoginStore, alloc: Allocator, key: []const u8, trace_path: ?*TracePath, binding: ?*RouteBinding) !CheckedLogin {
        if (trace_path) |tp| tp.setStore(logins_dir_name, key, json_suffix);
        var entry = (try self.readEntry(alloc, key)) orelse return .none;
        defer entry.deinit(alloc);
        const session = (try self.readLoginFromEntry(alloc, entry, trace_path)) orelse return .none;
        if (!login_store.namesOldRecord(entry.credential)) return .{ .use = session };
        return checkOldRecordEntry(alloc, session, entry.old_record_account, binding);
    }

    /// Files `entry` under `key` and lists it, as the last key when
    /// `make_last`, and drops `replaced` when there is one. The index changes
    /// under its lock, from the index read in the same hold
    /// (`LoginPerTeam.tla` planted bug `b-stale-index`). When
    /// `expected_credential` is non-null, verifies the existing entry still
    /// points to it before modifying anything. Returns the previous credential
    /// if it differs from `entry.credential` and is now unreferenced, so the
    /// caller can drop it after releasing its credential lock.
    fn fileEntry(
        self: *LoginStore,
        alloc: Allocator,
        key: []const u8,
        entry: login_store.Entry,
        make_last: bool,
        replaced: ?[]const u8,
        expected_credential: ?[]const u8,
    ) !?OrphanCredential {
        return self.fileEntryWithPin(alloc, key, entry, make_last, replaced, replaced orelse key, expected_credential);
    }

    fn restoreEntryAfterIndexFailure(
        self: *LoginStore,
        alloc: Allocator,
        key: []const u8,
        prior_entry: ?login_store.Entry,
        was_listed: bool,
    ) void {
        if (prior_entry) |prior| {
            self.writeEntry(alloc, key, prior) catch |restore_err| {
                debug_trace.logf("auth", "login entry restore after index failure failed err={s}", .{@errorName(restore_err)});
            };
        } else if (!was_listed) {
            _ = self.deleteEntry(key) catch |delete_err| {
                debug_trace.logf("auth", "unindexed login entry cleanup failed err={s}", .{@errorName(delete_err)});
            };
        }
    }

    fn hasGrantEntry(self: *LoginStore, alloc: Allocator, key: []const u8) !bool {
        var lock = try self.lockIndex();
        defer lock.release();
        var existing = (self.readEntryUnchecked(alloc, key) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        }) orelse return false;
        defer existing.deinit(alloc);
        return login_store.isGrantId(existing.credential);
    }

    fn fileEntryWithPin(
        self: *LoginStore,
        alloc: Allocator,
        key: []const u8,
        entry: login_store.Entry,
        make_last: bool,
        replaced: ?[]const u8,
        pinned_key: []const u8,
        expected_credential: ?[]const u8,
    ) !?OrphanCredential {
        if (!login_store.validKey(key)) return error.InvalidLoginKey;
        var lock = try self.lockIndex();
        defer lock.release();
        const loaded_index = try self.readIndexForChange(alloc);
        var index = loaded_index.index;
        defer index.deinit(alloc);

        if (expected_credential) |expected| {
            var pinned = (self.readEntry(alloc, pinned_key) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.SessionChanged,
            }) orelse return error.SessionChanged;
            defer pinned.deinit(alloc);
            if (!std.mem.eql(u8, pinned.credential, expected)) return error.SessionChanged;
        }

        const replaced_same = if (replaced) |old| std.mem.eql(u8, old, key) else false;
        const effective_replaced: ?[]const u8 = if (replaced) |old| (if (replaced_same) null else old) else null;
        const replaced_present = if (effective_replaced) |old| index.contains(old) else false;
        const was_listed = index.contains(key);
        const next_count = index.keys.items.len - @intFromBool(replaced_present) - @intFromBool(was_listed) + 1;
        if (next_count > login_store.max_index_keys) return error.TooManyLogins;

        var previous: ?OrphanCredential = null;
        var prior_entry: ?login_store.Entry = null;
        defer if (prior_entry) |*owned| owned.deinit(alloc);
        var existing_entry_valid = false;
        if (self.readEntryUnchecked(alloc, key) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Missing or unreadable prior entry has no account to compare or credential to orphan.
            else => null,
        }) |existing| {
            prior_entry = existing;
            const owned_existing = prior_entry.?;
            if (accountIdsConflict(owned_existing.account_id, entry.account_id)) {
                debug_trace.logf("auth", "login entry save refused reason=account_mismatch", .{});
                return error.SessionChanged;
            }
            // Pinned team picks and legacy old-record picks cannot overwrite an
            // existing isolated SSO grant; full re-login passes no pin.
            const protect_grant = expected_credential != null or login_store.namesOldRecord(entry.credential);
            if (protect_grant and
                login_store.isGrantId(owned_existing.credential) and
                !std.mem.eql(u8, owned_existing.credential, entry.credential))
            {
                debug_trace.logf("auth", "login entry save refused reason=isolated_grant", .{});
                return error.SessionChanged;
            }
            previous = orphanFromEntry(owned_existing, key, entry.credential);
            existing_entry_valid = !(login_store.hasAccount(key) and accountIdsConflict(owned_existing.account_id, keyAccountPrefix(key)));
        }
        if (previous == null) if (effective_replaced) |old| {
            if (self.readEntry(alloc, old) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // Missing or unreadable replaced entry yields no orphan credential to drop.
                else => null,
            }) |old_entry| {
                var owned_old = old_entry;
                defer owned_old.deinit(alloc);
                previous = orphanFromEntry(owned_old, old, entry.credential);
            }
        };

        const was_last = if (index.last) |last| std.mem.eql(u8, last, key) else false;
        const was_ended = index.containsEnded(key);
        const ended_after_self = index.ended_keys.items.len - @intFromBool(was_ended);
        const removed_from_ended = was_ended or (!was_listed and next_count + ended_after_self > login_store.max_index_keys);
        const cleared_last_ended = index.last_ended;

        if (effective_replaced) |old| try index.remove(alloc, old);
        try index.add(alloc, key, make_last);

        // Serialize and size-check the index before writing any entry.
        const write_index = loaded_index.needs_write or
            replaced_present or
            !was_listed or
            (make_last and !was_last) or
            removed_from_ended or
            cleared_last_ended;
        const index_text: ?[]u8 = if (write_index) try serializeIndex(alloc, &index) else null;
        defer if (index_text) |text| alloc.free(text);

        if (was_listed and existing_entry_valid and effective_replaced == null) {
            if (index_text) |text| try self.writeIndexBytes(alloc, text);
            try self.writeEntry(alloc, key, entry);
        } else {
            try self.writeEntry(alloc, key, entry);
            if (index_text) |text| {
                self.writeIndexBytes(alloc, text) catch |err| {
                    // A post-rename failure means the new index is already live.
                    if (err != error.DurableReplacePostRenameFailed) {
                        self.restoreEntryAfterIndexFailure(alloc, key, prior_entry, was_listed);
                    }
                    return err;
                };
            }
            if (effective_replaced) |old| {
                _ = try self.deleteEntry(old);
            }
        }

        if (previous) |*prev| {
            if (try self.credentialNamedInIndex(alloc, &index, prev.id.slice())) {
                return null;
            }
        }
        return previous;
    }

    /// Stops listing `key` and every listed key whose entry names
    /// `credential`, and drops their entries: a sign-out ends the sign-in's
    /// tokens, so no team of them stays. Verifies under `logins.lock` that
    /// `key` still names `credential` before removing anything. When `mode` is
    /// `.retire`, moves the removed keys into `ended_keys` and sets
    /// `last_ended` in the same atomic `logins.json` rename. Returns
    /// `.removed_unused` when no listed entry may still name the credential, so
    /// the caller may remove it; `.removed_still_used` when `key` was removed
    /// but another unreadable entry may still name it; `.not_removed` when
    /// `key` is absent or moved to another credential. Propagates `readEntry`
    /// errors for `key`.
    fn unfileLogin(
        self: *LoginStore,
        alloc: Allocator,
        key: []const u8,
        credential: []const u8,
        mode: UnfileMode,
        entry_delete_failed: ?*bool,
    ) !UnfileResult {
        var lock = try self.lockIndex();
        defer lock.release();
        var own = (try self.readEntry(alloc, key)) orelse return .not_removed;
        defer own.deinit(alloc);
        if (!std.mem.eql(u8, own.credential, credential)) return .not_removed;

        var loaded = try self.readIndexForChange(alloc);
        defer loaded.index.deinit(alloc);
        var gone: std.ArrayList([]u8) = .empty;
        defer {
            for (gone.items) |listed| alloc.free(listed);
            gone.deinit(alloc);
        }
        try gone.ensureUnusedCapacity(alloc, loaded.index.keys.items.len + 1);
        gone.appendAssumeCapacity(try alloc.dupe(u8, key));
        var unused = true;
        for (loaded.index.keys.items) |listed| {
            if (std.mem.eql(u8, listed, key)) continue;
            var other = (self.readEntry(alloc, listed) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    unused = false;
                    continue;
                },
            }) orelse continue;
            defer other.deinit(alloc);
            if (std.mem.eql(u8, other.credential, credential)) gone.appendAssumeCapacity(try alloc.dupe(u8, listed));
        }
        for (gone.items) |listed| try loaded.index.remove(alloc, listed);
        if (mode == .retire) {
            if (loaded.index.keys.items.len < login_store.max_index_keys) {
                for (gone.items) |listed| _ = try loaded.index.addEnded(alloc, listed);
            }
            loaded.index.last_ended = loaded.index.keys.items.len == 0;
        }
        try self.writeIndex(alloc, &loaded.index);
        for (gone.items) |listed| {
            _ = self.deleteEntry(listed) catch |err| {
                debug_trace.logf("auth", "fx login delete local_cleanup_failed step=entry err={s}", .{@errorName(err)});
                if (entry_delete_failed) |flag| flag.* = true;
            };
        }
        if (gone.items.len > 1) debug_trace.logf("auth", "sign-out dropped team entries count={d} reason=same_credential", .{gone.items.len - 1});
        return if (unused) .removed_unused else .removed_still_used;
    }

    /// Whether a listed entry names credential `id` while the caller already
    /// holds `logins.lock`. Propagates `OutOfMemory`; treats any other read
    /// failure conservatively as still referenced.
    fn credentialNamedUnderIndexLock(self: *LoginStore, alloc: Allocator, id: []const u8) Allocator.Error!bool {
        var index = self.readIndex(alloc) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return true,
        };
        defer index.deinit(alloc);
        return self.credentialNamedInIndex(alloc, &index, id);
    }

    /// Whether a listed entry names credential `id`. Acquires `logins.lock` so
    /// the caller observes a consistent index and entry set (J-18). An entry fx
    /// cannot read may name it, so it counts as one that does.
    fn credentialNamed(self: *LoginStore, alloc: Allocator, id: []const u8) !bool {
        var lock = try self.lockIndex();
        defer lock.release();
        var index = try self.readIndex(alloc);
        defer index.deinit(alloc);
        return self.credentialNamedInIndex(alloc, &index, id);
    }

    /// Whether any listed entry other than `excluded_key` names credential `id`.
    /// Acquires `logins.lock` so the caller observes a consistent index.
    fn credentialNamedByOther(self: *LoginStore, alloc: Allocator, id: []const u8, excluded_key: []const u8) !bool {
        var lock = try self.lockIndex();
        defer lock.release();
        var index = try self.readIndex(alloc);
        defer index.deinit(alloc);
        for (index.keys.items) |listed| {
            if (std.mem.eql(u8, listed, excluded_key)) continue;
            var entry = (self.readEntry(alloc, listed) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            }) orelse continue;
            defer entry.deinit(alloc);
            if (std.mem.eql(u8, entry.credential, id)) return true;
        }
        return false;
    }

    fn credentialNamedInIndex(self: *LoginStore, alloc: Allocator, index: *const login_store.Index, id: []const u8) Allocator.Error!bool {
        for (index.keys.items) |listed| {
            var entry = (self.readEntry(alloc, listed) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return true,
            }) orelse continue;
            defer entry.deinit(alloc);
            if (std.mem.eql(u8, entry.credential, id)) return true;
        }
        return false;
    }

    /// Removes credential `id` under its lock when no listed entry names it
    /// any more. The login that replaced it is saved either way, so a busy
    /// lock or a failed read or delete keeps the file, and the trace says so.
    fn dropUnusedCredential(self: *LoginStore, alloc: Allocator, id: []const u8, expected_account_id: ?[]const u8) Allocator.Error!void {
        // The old record stays old fx's, named by an entry or not.
        if (login_store.namesOldRecord(id)) return;
        var taken = self.lockCredential(id) catch |err| {
            debug_trace.logf("auth", "unused login credential kept reason=lock err={s}", .{@errorName(err)});
            return;
        };
        defer taken.lock.release();
        const named = self.credentialNamed(alloc, id) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                debug_trace.logf("auth", "unused login credential kept reason=index err={s}", .{@errorName(err)});
                return;
            },
        };
        if (named) return;
        if (self.backend == .macos_keychain) restampOptional(taken.lock.file, &taken.stamp_ms);
        const removed = self.deleteCredentialIfAccountMatches(alloc, id, expected_account_id) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                debug_trace.logf("auth", "unused login credential kept reason=delete err={s}", .{@errorName(err)});
                return;
            },
        };
        if (removed) debug_trace.logf("auth", "unused login credential removed", .{});
    }

    /// The key whose entry serves `key`: `key` itself when the index lists it;
    /// else, for a key with no account part and a known `expected_old_account`,
    /// the unique listed entry for that team (by slug or id) whose `account_id`
    /// equals `expected_old_account` (`F-014`, `J-23`). Null when `key` is
    /// missing and `expected_old_account` is null or matches 0 or 2+ entries.
    fn resolveKey(self: *LoginStore, alloc: Allocator, key: []const u8, expected_old_account: ?[]const u8) !?login_store.KeyBuffer {
        var resolved: login_store.KeyBuffer = .{};
        var index = self.readIndex(alloc) catch |err| switch (err) {
            // An index fx cannot use names no key, but the entry filed under
            // exactly `key` still serves it: a binding to a key keeps its login
            // while the index waits for a change to rebuild it
            // (`readIndexForChange`), or stays a newer fx's (R3.5). An entry
            // holds no secret and is read-only here.
            error.InvalidLoginIndex, error.NewerLoginIndex, error.LoginIndexTooLarge => {
                debug_trace.logf("auth", "login index unusable, key served by its entry err={t}", .{err});
                if (!self.entryFilePresent(key)) return null;
                try resolved.set(key);
                return resolved;
            },
            else => return err,
        };
        defer index.deinit(alloc);
        if (index.contains(key)) {
            try resolved.set(key);
            return resolved;
        }
        if (login_store.hasAccount(key)) return null;
        const expected = expected_old_account orelse return null;
        var matches: usize = 0;
        for (index.keys.items) |listed| {
            // An entry fx cannot read serves no key.
            var entry = (self.readEntry(alloc, listed) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            }) orelse continue;
            defer entry.deinit(alloc);
            const account = entry.account_id orelse continue;
            if (!std.mem.eql(u8, account, expected)) continue;
            const same_slug = entry.team_slug != null and std.mem.eql(u8, entry.team_slug.?, key);
            const same_team = same_slug or (entry.team_id != null and std.mem.eql(u8, entry.team_id.?, key));
            if (!same_team) continue;
            matches += 1;
            try resolved.set(listed);
        }
        return if (matches == 1) resolved else null;
    }

    /// The key `binding`'s chats use: the bound one, resolved against
    /// `binding.oldAccount()`, or the index's last, which it binds. Null when
    /// there is none.
    fn processKeyFor(self: *LoginStore, alloc: Allocator, binding: ?*RouteBinding) !?login_store.KeyBuffer {
        var bound: login_store.KeyBuffer = .{};
        if (binding) |b| if (b.readKey(&bound)) {
            const expected_buf = b.oldAccount();
            const expected: ?[]const u8 = if (expected_buf) |*value| value.slice() else null;
            const resolved = (try self.resolveKey(alloc, bound.slice(), expected)) orelse return bound;
            if (std.mem.eql(u8, resolved.slice(), bound.slice())) return resolved;
            // The old record serves its own key in place, as an entry of that
            // key would, so another account's sign-in to its team does not
            // take this binding's chats (`LoginPerTeam.tla` `NoSilentMove`).
            if (try oldRecordHoldsKey(alloc, bound.slice())) return bound;
            try b.bind(resolved.slice());
            return resolved;
        };
        // An index fx cannot parse names no last key: this binding has no
        // login until a sign-in rebuilds it.
        var index = self.readIndex(alloc) catch |err| switch (err) {
            error.InvalidLoginIndex => return null,
            else => return err,
        };
        defer index.deinit(alloc);
        const last = index.last orelse return null;
        var key: login_store.KeyBuffer = .{};
        try key.set(last);
        if (binding) |b| try b.bind(last);
        return key;
    }
};

fn applyEntryMetadata(alloc: Allocator, session: *Session, entry: login_store.Entry) Allocator.Error!void {
    if (session.team_id) |value| alloc.free(value);
    if (session.team_slug) |value| alloc.free(value);
    session.team_id = null;
    session.team_slug = null;
    if (entry.team_id) |value| session.team_id = try alloc.dupe(u8, value);
    if (entry.team_slug) |value| session.team_slug = try alloc.dupe(u8, value);
    if (session.account_id == null) if (entry.account_id) |value| {
        session.account_id = try alloc.dupe(u8, value);
    };
}

fn parseStoredCredential(alloc: Allocator, bytes: []const u8) !Session {
    return parseCredential(alloc, bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            debug_trace.logf("auth", "login credential load failed step=parse err={t}", .{err});
            return error.InvalidAuthSession;
        },
    };
}

/// The key `session` is filed under.
fn sessionKey(session: Session) !login_store.KeyBuffer {
    var key: login_store.KeyBuffer = .{};
    try login_store.keyFor(&key, session.account_id, session.team_id, session.team_slug);
    return key;
}

/// The credential a new login of `session`'s account uses: the account's
/// own, or a new one for a login that names no account.
fn newCredentialId(session: Session) !login_store.CredentialBuffer {
    var random: [8]u8 = undefined;
    io_mod.getIo().random(&random);
    var credential: login_store.CredentialBuffer = .{};
    try login_store.credentialFor(&credential, session.account_id, random);
    return credential;
}

/// A fresh per-team SSO grant credential id (`g<16hex>`).
fn newGrantCredentialId() login_store.CredentialBuffer {
    var random: [login_store.grant_credential_hex_digits / 2]u8 = undefined;
    io_mod.getIo().random(&random);
    var credential: login_store.CredentialBuffer = .{};
    login_store.makeGrantId(&credential, random);
    return credential;
}

/// The entry that files `session` under its key, naming `credential`.
/// Borrows from `session`.
fn entryOf(session: Session, credential: []const u8) login_store.Entry {
    return .{
        .team_id = session.team_id,
        // A slug the store cannot name, such as one with control characters
        // an old record kept, is left out; the team id names the team.
        .team_slug = if (session.team_slug) |slug| (if (types.validGatewayTeam(slug)) slug else null) else null,
        .account_id = session.account_id,
        .credential = @constCast(credential),
    };
}

/// Whether two entries name the same team, account, and credential.
fn sameEntryFields(left: login_store.Entry, right: login_store.Entry) bool {
    return optionalBytesEqual(left.team_id, right.team_id) and
        optionalBytesEqual(left.team_slug, right.team_slug) and
        optionalBytesEqual(left.account_id, right.account_id) and
        std.mem.eql(u8, left.credential, right.credential);
}

/// Whether two logins hold the same tokens and expiry.
fn sameTokens(left: Session, right: Session) bool {
    return std.mem.eql(u8, left.access_token, right.access_token) and
        std.mem.eql(u8, left.refresh_token, right.refresh_token) and
        left.expires_at_ms == right.expires_at_ms;
}

/// Whether two logins hold the same tokens, expiry, team, and account.
fn sameEntry(left: Session, right: Session) bool {
    return sameTokens(left, right) and
        optionalBytesEqual(left.team_id, right.team_id) and
        optionalBytesEqual(left.team_slug, right.team_slug) and
        optionalBytesEqual(left.account_id, right.account_id);
}

fn optionalBytesEqual(left: ?[]const u8, right: ?[]const u8) bool {
    const left_bytes = left orelse return right == null;
    const right_bytes = right orelse return false;
    return std.mem.eql(u8, left_bytes, right_bytes);
}

fn accountIdsConflict(left: ?[]const u8, right: ?[]const u8) bool {
    const a = left orelse return false;
    const b = right orelse return false;
    return !std.mem.eql(u8, a, b);
}

fn keyAccountPrefix(key: []const u8) ?[]const u8 {
    const split = std.mem.findScalar(u8, key, '.') orelse return null;
    return key[0..split];
}

const OrphanCredential = struct {
    id: login_store.CredentialBuffer,
    account_id: ?login_store.CredentialBuffer = null,

    fn accountId(self: *const OrphanCredential) ?[]const u8 {
        return if (self.account_id) |*value| value.slice() else null;
    }
};

fn orphanFromEntry(entry: login_store.Entry, key: []const u8, new_credential: []const u8) ?OrphanCredential {
    if (login_store.namesOldRecord(entry.credential) or std.mem.eql(u8, entry.credential, new_credential)) return null;
    var id: login_store.CredentialBuffer = .{};
    id.set(entry.credential) catch return null;
    var account_id: ?login_store.CredentialBuffer = null;
    if (entry.account_id orelse keyAccountPrefix(key)) |account| {
        var buf: login_store.CredentialBuffer = .{};
        if (buf.set(account)) |_| {
            account_id = buf;
        } else |_| {
            // Unrepresentable account id cannot be compared safely; leave unset.
        }
    }
    return .{ .id = id, .account_id = account_id };
}

/// Whether the old one-login record may hold a login. It reads no secret, so
/// a read path can ask it about once a second.
fn oldRecordPresent() bool {
    if (oldRecordFilePresence() != .missing) return true;
    if (storageBackend() != .macos_keychain) return false;
    const present = keychainBackend().presence() catch return false;
    return present == .present;
}

/// The old record file's presence. A file of no bytes holds no login, so it
/// is none, as the profile store counts one (`store.presence`); counted as
/// unavailable, it hid every login of the store from every read. A sign-in
/// removes it (`dropEmptyOldRecord`).
fn oldRecordFilePresence() host_contract.SecretStorePresence {
    const found = session_presence.profileFile(auth_file_name, max_auth_file_bytes);
    if (found == .unavailable and oldRecordFileEmpty()) return .missing;
    return found;
}

/// Whether the old record is a plain file of no bytes. It opens no file.
fn oldRecordFileEmpty() bool {
    if (comptime host_target.is_wasm) return false;
    const home = io_mod.homeDir() orelse return false;
    var home_dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{}) catch return false;
    defer home_dir.close(io_mod.getIo());
    var fx_dir = home_dir.openDir(io_mod.getIo(), profile_paths.rootName(), .{ .follow_symlinks = false }) catch return false;
    defer fx_dir.close(io_mod.getIo());
    return authFileEmptyIn(fx_dir);
}

fn authFileEmptyIn(fx_dir: std.Io.Dir) bool {
    const stat = fx_dir.statFile(io_mod.getIo(), auth_file_name, .{ .follow_symlinks = false }) catch return false;
    return stat.kind == .file and stat.nlink == 1 and stat.permissions.toMode() & 0o077 == 0 and stat.size == 0;
}

/// Removes an old record that holds nothing once a sign-in's login reads
/// back from the store: an `auth.json` of no bytes, and on macOS an old
/// Keychain item whose value is empty. Reads count it as no login already
/// (`oldRecordFilePresence`), so this only tidies the profile. It runs under
/// the old record's lock, which old fx takes to write it, so a login that
/// one saves meanwhile stays; a failure leaves the record in place.
fn dropEmptyOldRecord(alloc: Allocator) void {
    if (comptime host_target.is_wasm) return;
    // Presence reads no value, so a sign-in with no old item asks the
    // Keychain for none.
    const keychain_item = storageBackend() == .macos_keychain and
        (keychainBackend().presence() catch .unavailable) == .present;
    if (!keychain_item and !oldRecordFileEmpty()) return;
    var legacy = (beginExistingNativeMutation() catch |err| {
        debug_trace.logf("auth", "empty old login kept step=lock err={s}", .{@errorName(err)});
        return;
    }) orelse return;
    defer legacy.deinit();
    legacy.dropEmpty(alloc, keychain_item);
}

/// Why a sign-in is refused for the login index, with the file's place and
/// what to do, held in `buffer`, at least `store_file.fix_text_bytes`: a
/// newer fx's index (R3.5), one larger than fx reads, or one that is not a
/// plain file of one link. Null when the index reads, is missing, or is one
/// a sign-in rebuilds (`LoginStore.readIndexForChange`).
pub fn loginIndexRefusalText(buffer: []u8) ?[]const u8 {
    if (comptime host_target.is_wasm or without_login_store) return null;
    const home = io_mod.homeDir() orelse return null;
    var store = (LoginStore.open(.read_only) catch return null) orelse return null;
    defer store.close();
    var scratch: [4096]u8 = undefined;
    var buffer_first: std.heap.BufferFirstAllocator = .init(&scratch, std.heap.page_allocator);
    const index_alloc = buffer_first.allocator();
    var index = store.readIndex(index_alloc) catch |err| {
        var place_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const place = store_file.placeOf(&place_buffer, home, &.{login_index_file_name});
        return switch (err) {
            error.NewerLoginIndex => std.mem.print(buffer, "{s} was saved by a newer fx, so this fx does not change it. Sign in with the newer fx, or move the file away, then try again.", .{place}) catch null,
            error.LoginIndexTooLarge => std.mem.print(buffer, "{s} is larger than fx reads, so fx does not change it. Move the file away, then try again.", .{place}) catch null,
            error.InsecureAuthFile => store_file.refusalTextIn(buffer, home, login_index_file_name, .record),
            else => null,
        };
    };
    index.deinit(index_alloc);
    return null;
}

/// Outcome returned by `saveNewSessionGatedDetailedWith`.
pub const SaveOutcome = struct {
    /// True when a non-SSO sign-in overwrote an existing credential referenced
    /// by at least one other listed login entry.
    replaced_shared_credential: bool = false,
};

const FiledLogin = struct {
    key: login_store.KeyBuffer,
    replaced_shared_credential: bool = false,
};

/// Saves a sign-in's new login of `session`: its credential under the credential's lock (the account's own, so a new
/// sign-in of an account renews every team of it, `LoginPerTeam.tla`
/// `SignInReachesAll`), then its entry and the index, which makes it the
/// last key. No other account's credential and no other key's entry
/// changes (`NoLostLogin`). A sign-in passes `gate` under the credential's
/// lock right before the first write, so a cancel either stops the save
/// before it writes anything or comes too late for it
/// (`tests/tla/gemini_auth/GoogleSignInCancel.tla` CancelStaysCancel).
fn fileNewLoginWithCredential(
    alloc: Allocator,
    store: *LoginStore,
    session: Session,
    credential: login_store.CredentialBuffer,
    check_shared: bool,
    gate: save_gate.SaveGate,
    trace_path: ?*TracePath,
) !FiledLogin {
    const key = try sessionKey(session);
    var replaced_shared = false;
    const previous = blk: {
        if (trace_path) |tp| tp.setStore(credentials_dir_name, credential.slice(), lock_suffix);
        var taken = try store.lockCredentialWith(credential.slice(), LockBudget.start(mutation_lock_wait_ms, gate.cancel_flag));
        defer taken.lock.release();
        if (!gate.enter()) return error.Cancelled;
        if (check_shared) {
            replaced_shared = store.credentialNamedByOther(alloc, credential.slice(), key.slice()) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => false,
            };
        }
        if (trace_path) |tp| tp.setStore(credentials_dir_name, credential.slice(), json_suffix);
        if (store.backend == .macos_keychain) restampOptional(taken.lock.file, &taken.stamp_ms);
        var previous_credential: ?Session = store.readCredential(alloc, credential.slice()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Absent or unreadable prior credentials leave no snapshot to compare or restore.
            else => null,
        };
        defer if (previous_credential) |*prev| prev.deinit(alloc);
        if (previous_credential) |existing| {
            if (accountIdsConflict(existing.account_id, session.account_id)) {
                debug_trace.logf("auth", "login credential save refused reason=account_mismatch", .{});
                return error.SessionChanged;
            }
        }
        try store.writeCredentialWithLock(alloc, credential.slice(), session, taken.lock.file, &taken.stamp_ms);
        if (trace_path) |tp| tp.set(login_index_file_name);
        const prev = store.fileEntry(alloc, key.slice(), entryOf(session, credential.slice()), true, null, null) catch |err| {
            // The entry or index rename already succeeded; do not roll back or drop the credential.
            if (err == error.DurableReplacePostRenameFailed) return err;
            const named = store.credentialNamed(alloc, credential.slice()) catch true;
            if (named) {
                if (previous_credential) |prior| {
                    if (store.backend == .macos_keychain) restampOptional(taken.lock.file, &taken.stamp_ms);
                    store.writeCredentialWithLock(alloc, credential.slice(), prior, taken.lock.file, &taken.stamp_ms) catch |restore_err| {
                        debug_trace.logf("auth", "previous login credential restore failed err={s}", .{@errorName(restore_err)});
                    };
                }
            } else {
                // No entry names the credential just written, so its live
                // tokens go with the failed sign-in (R4.8).
                if (store.backend == .macos_keychain) restampOptional(taken.lock.file, &taken.stamp_ms);
                _ = store.deleteCredentialIfAccountMatches(alloc, credential.slice(), session.account_id) catch |delete_err| {
                    debug_trace.logf("auth", "unfiled login credential kept err={s}", .{@errorName(delete_err)});
                };
            }
            return err;
        };
        deleteEndedMarkerInDir(store.fx_dir.dir);
        break :blk prev;
    };
    // The key's earlier login, now named by no entry, holds a live refresh
    // token: drop it after releasing `credential`'s lock (R4.8).
    if (previous) |*old| if (!std.mem.eql(u8, old.id.slice(), credential.slice())) try store.dropUnusedCredential(alloc, old.id.slice(), old.accountId());
    return .{
        .key = key,
        .replaced_shared_credential = replaced_shared,
    };
}

/// The lock of the old one-login record, `auth.lock`, which old fx takes
/// too; null when the profile is missing.
fn lockOldRecordWith(budget: LockBudget) !?NativeMutation {
    if (budget.isCancelled()) return error.Cancelled;
    if (storageBackend() == .macos_keychain and oldRecordPresent()) return try beginMutationWith(budget);
    return beginExistingNativeMutationWith(budget);
}

/// Saves the tokens of `session` in the old record and keeps the record's own
/// team, which old fx reads: one copy of the login, renewed in place under
/// the record's lock (`LoginPerTeam.tla` `NoSpentRefresh`, `OldLoginKept`).
fn saveOldRecordTokens(alloc: Allocator, legacy: *NativeMutation, record: Session, session: Session) !void {
    var renewed = session;
    renewed.team_id = record.team_id;
    renewed.team_slug = record.team_slug;
    renewed.account_id = record.account_id;
    try legacy.save(alloc, renewed);
}

/// The account an entry that names the old record keeps: the one the record
/// says fx checked, else the entry's own, else the one this process checked.
/// Null when fx never checked one. It borrows from its arguments, as an
/// entry to write borrows (`entryOf`), and may point into `buffer`.
fn oldRecordEntryAccount(record: Session, entry_account: ?[]const u8, binding: ?*RouteBinding, buffer: *login_store.CredentialBuffer) ?[]u8 {
    if (record.fx_account) |account| return account;
    if (entry_account) |account| return @constCast(account);
    const b = binding orelse return null;
    buffer.* = b.oldAccount() orelse return null;
    return buffer.bytes[0..buffer.len];
}

/// Saves in the old record that fx checked its tokens belong to `account`,
/// under its lock; the tokens and the team old fx reads stay.
fn saveOldRecordAccount(alloc: Allocator, legacy: *NativeMutation, account: []const u8) !void {
    var record = (try legacy.load(alloc)) orelse return error.LoginCredentialNotSaved;
    defer record.deinit(alloc);
    if (record.fx_account) |saved| if (std.mem.eql(u8, saved, account)) return;
    const owned = try alloc.dupe(u8, account);
    if (record.fx_account) |saved| alloc.free(saved);
    record.fx_account = owned;
    try legacy.save(alloc, record);
}

/// How the chats of this process may use the login a mutation holds, when it
/// is the old record's (`StoreMutation.oldLoginCheck`).
pub const OldLoginCheck = struct {
    use: OldLoginUse = .use,
    /// The account the chats' login was checked as, if any.
    expected: ?login_store.CredentialBuffer = null,
    /// fx has no account to compare yet: a check only learns it, and a check
    /// that cannot run leaves the login usable.
    learn: bool = false,
    /// The team the chats keep in place of the record's.
    keep_team: ?OldLoginTeam = null,

    pub fn expectedAccount(self: *const OldLoginCheck) ?[]const u8 {
        return if (self.expected) |*value| value.slice() else null;
    }
};

/// The lock of the credential this process's login key uses: a renewal, a
/// team pick, or a sign-out of that key alone.
const KeyMutation = struct {
    store: LoginStore,
    key: login_store.KeyBuffer,
    credential: login_store.CredentialBuffer,
    hold: Hold,
    /// The entry's `old_record_account`, when it names the old record.
    old_record_account: ?login_store.CredentialBuffer = null,
    /// Unreferenced credentials replaced by `StoreMutation.save`, dropped by
    /// `StoreMutation.deinit` only after `hold` is released (not in
    /// `KeyMutation.deinit`, J-18).
    pending_orphans: [2]?OrphanCredential = .{ null, null },
    /// Optional caller-owned binding updated on team picks and old-login checks.
    /// Null when the caller passed no binding (never points to stack storage).
    binding: ?*RouteBinding = null,

    /// The credential's own lock, or the old record's when the entry names
    /// it (`login_store.old_record_credential`).
    const Hold = union(enum) {
        credential: struct {
            lock: io_mod.TimedAdvisoryLock,
            /// The lease's last stamp, on the awake clock (`mutation_lock_wait_ms`).
            stamp_ms: i64,
        },
        old_record: NativeMutation,

        fn release(self: *Hold) void {
            switch (self.*) {
                .credential => |*held| held.lock.release(),
                .old_record => |*legacy| legacy.deinit(),
            }
            self.* = undefined;
        }
    };

    /// Locks the credential `key`'s entry names and verifies the pin still
    /// holds; retries under the single shared `budget` when the entry moves
    /// (`J-18`) and `retry_on_swing` is true. Null when `key` has no entry, or
    /// it names the old record and the profile is missing.
    fn beginWithBudgetOptions(
        alloc: Allocator,
        store: LoginStore,
        key: login_store.KeyBuffer,
        budget: LockBudget,
        trace_path: ?*TracePath,
        retry_on_swing: bool,
        swung: *bool,
    ) !?KeyMutation {
        swung.* = false;
        var owned = store;
        errdefer owned.close();
        var attempt: usize = 0;
        while (true) : (attempt += 1) {
            if (budget.isCancelled()) return error.Cancelled;
            if (attempt > 0 and budget.expired()) return error.LockBusy;

            // Peek under a brief `logins.lock` and release before taking the
            // credential lock so lock order stays `cred/auth.lock -> logins.lock`.
            var credential: login_store.CredentialBuffer = .{};
            {
                if (trace_path) |tp| tp.set(login_index_lock_name);
                var idx_lock = try owned.lockIndexWith(budget);
                defer idx_lock.release();
                if (trace_path) |tp| tp.setStore(logins_dir_name, key.slice(), json_suffix);
                var peek = (try owned.readEntry(alloc, key.slice())) orelse {
                    owned.close();
                    return null;
                };
                defer peek.deinit(alloc);
                try credential.set(peek.credential);
            }

            if (comptime builtin.is_test) {
                if (test_on_pin_acquire) |hook| hook(owned.fx_dir.dir, attempt);
            }

            var held: ?Hold = if (login_store.namesOldRecord(credential.slice())) blk: {
                if (trace_path) |tp| tp.set(mutation_lock_file_name);
                const legacy = (try lockOldRecordWith(budget)) orelse {
                    owned.close();
                    return null;
                };
                break :blk .{ .old_record = legacy };
            } else blk: {
                if (trace_path) |tp| tp.setStore(credentials_dir_name, credential.slice(), lock_suffix);
                const taken = try owned.lockCredentialWith(credential.slice(), budget);
                break :blk .{ .credential = .{ .lock = taken.lock, .stamp_ms = taken.stamp_ms } };
            };
            errdefer if (held) |*h| h.release();

            var old_record_account: ?login_store.CredentialBuffer = null;
            const PinStatus = enum { pinned, moved, missing };
            const status: PinStatus = blk: {
                if (trace_path) |tp| tp.set(login_index_lock_name);
                var idx_lock = try owned.lockIndexWith(budget);
                defer idx_lock.release();
                if (trace_path) |tp| tp.setStore(logins_dir_name, key.slice(), json_suffix);
                var current = (try owned.readEntry(alloc, key.slice())) orelse break :blk .missing;
                defer current.deinit(alloc);
                if (!std.mem.eql(u8, current.credential, credential.slice())) break :blk .moved;
                if (login_store.namesOldRecord(credential.slice())) {
                    if (current.old_record_account) |account| {
                        var buffer: login_store.CredentialBuffer = .{};
                        if (buffer.set(account)) |_| {
                            old_record_account = buffer;
                        } else |_| {}
                    }
                }
                break :blk .pinned;
            };
            switch (status) {
                .pinned => {
                    const active = held.?;
                    held = null;
                    return .{
                        .store = owned,
                        .key = key,
                        .credential = credential,
                        .hold = active,
                        .old_record_account = old_record_account,
                    };
                },
                .missing => {
                    if (held) |*h| h.release();
                    held = null;
                    owned.close();
                    return null;
                },
                .moved => {
                    if (held) |*h| h.release();
                    held = null;
                    if (!retry_on_swing) {
                        debug_trace.logf("auth", "login mutation skipped reason=credential_replaced", .{});
                        swung.* = true;
                        owned.close();
                        return null;
                    }
                },
            }
            if (budget.isCancelled()) return error.Cancelled;
            if (budget.expired()) return error.LockBusy;
            io_mod.sleep(1 * std.time.ns_per_ms);
        }
    }

    pub fn deinit(self: *KeyMutation) void {
        debug_trace.logf("auth", "fx login lock released kind={s}", .{@tagName(self.hold)});
        self.hold.release();
        self.store.close();
        self.* = undefined;
    }

    pub fn requireWritable(self: *KeyMutation) error{CredentialStorageUnavailable}!void {
        switch (self.hold) {
            .credential => {
                if (self.store.backend != .profile_file) return;
                const name = StoreName.of(self.credential.slice(), json_suffix);
                _ = try session_presence.requireWritableInDir(self.store.credentials_dir.dir, name.slice());
            },
            .old_record => |*legacy| try legacy.requireWritable(),
        }
    }

    /// Stamps the lease again, before a request to the issuer.
    pub fn restamp(self: *KeyMutation) void {
        switch (self.hold) {
            .credential => |*held| held.stamp_ms = leased_lock.restamp(held.lock.file, "auth", "fx login"),
            .old_record => |*legacy| legacy.restamp(),
        }
    }

    /// The login of this key, verified against the pinned credential and read
    /// directly under the held lock; null when the entry is gone, moved to
    /// another credential, or the credential is missing.
    pub fn load(self: *KeyMutation, alloc: Allocator) !?Session {
        var entry = blk: {
            var idx_lock = try self.store.lockIndex();
            defer idx_lock.release();
            break :blk (try self.store.readEntry(alloc, self.key.slice())) orelse return null;
        };
        defer entry.deinit(alloc);
        if (!std.mem.eql(u8, entry.credential, self.credential.slice())) return null;
        self.restamp();
        var session = (switch (self.hold) {
            .credential => try self.store.readCredential(alloc, self.credential.slice()),
            .old_record => |*legacy| try legacy.load(alloc),
        }) orelse return null;
        errdefer session.deinit(alloc);
        if (!login_store.namesOldRecord(entry.credential) and accountIdsConflict(entry.account_id, session.account_id)) {
            debug_trace.logf("auth", "login credential load failed step=account_mismatch", .{});
            return error.InvalidAuthSession;
        }
        try applyEntryMetadata(alloc, &session, entry);
        return session;
    }

    /// Saves `session`. A login for this key, as a renewal saves, writes only
    /// the credential, which every team entry of it reads; the old record
    /// keeps its own team for old fx. A login for another team of the same
    /// tokens, as a team pick saves, files a new entry for that team that
    /// names the same credential and copies no token (`LoginPerTeam.tla`
    /// planted bug `team-pick-copies-token`); it becomes the last key and this
    /// process's, and only the sign-in's own entry with no team goes. Returns
    /// any previously filed credential that is now unreferenced so the caller
    /// drops it after releasing `self.hold` (`J-18`).
    pub fn save(self: *KeyMutation, alloc: Allocator, session: Session) !?OrphanCredential {
        const key = try sessionKey(session);
        const same_key = std.mem.eql(u8, key.slice(), self.key.slice());
        if (!same_key and
            login_store.isGrantId(self.credential.slice()) and
            !login_store.namesNoTeam(self.key.slice()))
        {
            return error.SessionChanged;
        }
        var account_buffer: login_store.CredentialBuffer = .{};
        const wanted = self.entryFor(session, &account_buffer);
        self.restamp();

        // Check the pin once under `logins.lock`. Never roll back rotated
        // tokens to a spent refresh token if the pin swung or a later index
        // update fails.
        const PinCheck = enum { pinned, swung, missing, io_failed };
        var pin: PinCheck = .pinned;
        var entry_unchanged = false;
        var should_persist_tokens = self.hold == .old_record;
        if (self.store.lockIndex()) |taken_lock| {
            var idx_lock = taken_lock;
            defer idx_lock.release();
            if (self.store.readEntry(alloc, self.key.slice())) |maybe_pinned| {
                if (maybe_pinned) |pinned_entry| {
                    var pinned = pinned_entry;
                    defer pinned.deinit(alloc);
                    if (std.mem.eql(u8, pinned.credential, self.credential.slice())) {
                        pin = .pinned;
                        should_persist_tokens = true;
                        if (same_key) entry_unchanged = sameEntryFields(pinned, wanted);
                    } else {
                        pin = .swung;
                        if (!should_persist_tokens) {
                            should_persist_tokens = try self.store.credentialNamedUnderIndexLock(alloc, self.credential.slice());
                        }
                    }
                } else {
                    pin = .missing;
                    if (!should_persist_tokens) {
                        should_persist_tokens = try self.store.credentialNamedUnderIndexLock(alloc, self.credential.slice());
                    }
                }
            } else |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                debug_trace.logf("auth", "login save pin read failed err={s}", .{@errorName(err)});
                pin = .io_failed;
                if (same_key) should_persist_tokens = true;
            }
        } else |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            debug_trace.logf("auth", "login save pin lock failed err={s}", .{@errorName(err)});
            pin = .io_failed;
            if (same_key) should_persist_tokens = true;
        }

        if (should_persist_tokens) {
            self.restamp();
            switch (self.hold) {
                .credential => |*held| {
                    var current = (try self.store.readCredential(alloc, self.credential.slice())) orelse {
                        return if (pin == .swung) error.SessionChanged else error.LoginCredentialNotSaved;
                    };
                    defer current.deinit(alloc);
                    if (!sameTokens(current, session)) {
                        try self.store.writeCredentialWithLock(alloc, self.credential.slice(), session, held.lock.file, &held.stamp_ms);
                    }
                },
                .old_record => |*legacy| {
                    var record = (try legacy.load(alloc)) orelse {
                        return if (pin == .swung) error.SessionChanged else error.LoginCredentialNotSaved;
                    };
                    defer record.deinit(alloc);
                    if (!sameTokens(record, session)) {
                        try saveOldRecordTokens(alloc, legacy, record, session);
                    }
                },
            }
        }

        switch (pin) {
            .pinned => {},
            .swung => return error.SessionChanged,
            .missing, .io_failed => return error.LoginCredentialNotSaved,
        }
        if (same_key) {
            // A pick of the same team, by its id, still saves the slug it
            // has now; a renewal changes no entry and so writes none.
            if (entry_unchanged) return null;
            return try self.store.fileEntryWithPin(alloc, key.slice(), wanted, true, null, self.key.slice(), self.credential.slice());
        }
        const replaced: ?[]const u8 = if (login_store.namesNoTeam(self.key.slice())) self.key.slice() else null;
        const orphan = try self.store.fileEntryWithPin(alloc, key.slice(), wanted, true, replaced, self.key.slice(), self.credential.slice());
        if (self.binding) |binding| try binding.bind(key.slice());
        self.key = key;
        return orphan;
    }

    /// The entry for `session` under this credential; one that names the old
    /// record keeps the account fx checked for it (`oldRecordEntryAccount`).
    fn entryFor(self: *const KeyMutation, session: Session, account_buffer: *login_store.CredentialBuffer) login_store.Entry {
        var entry = entryOf(session, self.credential.slice());
        if (self.hold == .old_record) {
            const entry_account = if (self.old_record_account) |*value| value.slice() else null;
            entry.old_record_account = oldRecordEntryAccount(session, entry_account, self.binding, account_buffer);
        }
        return entry;
    }

    /// Removes this key's entry and every entry of the same credential, with
    /// their index lines, then the credential: the sign-out ends those tokens
    /// for every team. Another credential's entries do not change. A sign-out
    /// of a login kept in the old record removes that record, as a sign-out
    /// did before the login store.
    pub fn delete(self: *KeyMutation, alloc: Allocator) !DeleteResult {
        return self.deleteWithMode(alloc, .delete);
    }

    /// Like `delete`, except removed keys are recorded in `ended_keys` and
    /// `last_ended` is set in the same atomic `logins.json` rename before any
    /// entry or credential file is deleted.
    pub fn retire(self: *KeyMutation, alloc: Allocator) !DeleteResult {
        return self.deleteWithMode(alloc, .retire);
    }

    fn deleteWithMode(self: *KeyMutation, alloc: Allocator, mode: LoginStore.UnfileMode) !DeleteResult {
        var result: DeleteResult = .{};
        var entry_delete_failed = false;
        const unfiled: LoginStore.UnfileResult = self.store.unfileLogin(alloc, self.key.slice(), self.credential.slice(), mode, &entry_delete_failed) catch |err| blk: {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            debug_trace.logf("auth", "fx login delete local_cleanup_failed step=unfile err={s}", .{@errorName(err)});
            sign_in_trace.record(.sign_in, true, "outcome=local_cleanup_failed step=unfile err={s}", .{@errorName(err)});
            result.local_cleanup_failed = true;
            break :blk .not_removed;
        };
        if (entry_delete_failed) result.local_cleanup_failed = true;
        result.session_deleted = unfiled != .not_removed;
        if (unfiled == .removed_unused) switch (self.hold) {
            .credential => {
                self.restamp();
                _ = self.store.deleteCredentialIfAccountMatches(alloc, self.credential.slice(), keyAccountPrefix(self.key.slice())) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    debug_trace.logf("auth", "fx login delete local_cleanup_failed step=credential err={s}", .{@errorName(err)});
                    sign_in_trace.record(.sign_in, true, "outcome=local_cleanup_failed step=credential err={s}", .{@errorName(err)});
                    result.local_cleanup_failed = true;
                };
            },
            .old_record => |*legacy| {
                const deleted = legacy.delete(alloc) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    debug_trace.logf("auth", "fx login delete local_cleanup_failed step=old_record err={s}", .{@errorName(err)});
                    sign_in_trace.record(.sign_in, true, "outcome=local_cleanup_failed step=old_record err={s}", .{@errorName(err)});
                    result.local_cleanup_failed = true;
                    return result;
                };
                if (deleted.local_cleanup_failed) result.local_cleanup_failed = true;
            },
        };
        return result;
    }

    /// Keeps the team of a login fx is about to retire (`NativeMutation.keepTeam`).
    pub fn keepTeam(self: *KeyMutation, alloc: Allocator, team_id: ?[]const u8, team_slug: ?[]const u8) !void {
        const text = (try stringifyKeptTeam(alloc, team_id, team_slug)) orelse return error.NoKeepableTeam;
        defer alloc.free(text);
        try io_mod.durableReplaceVerified(alloc, &self.store.fx_dir, kept_team_file_name, text);
    }

    /// Forgets the kept team, as a sign-out does. True when there was one.
    pub fn forgetTeam(self: *KeyMutation) !bool {
        self.store.fx_dir.dir.deleteFile(io_mod.getIo(), kept_team_file_name) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        return true;
    }
};

pub const Mutation = if (without_login_store) DisabledMutation else if (host_target.is_wasm) HostMutation else StoreMutation;

const DisabledMutation = struct {
    pub fn deinit(_: *DisabledMutation) void {}
    pub fn requireWritable(_: *DisabledMutation) error{CredentialStorageUnavailable}!void {
        return error.CredentialStorageUnavailable;
    }
    pub fn restamp(_: *DisabledMutation) void {}
    pub fn load(_: *DisabledMutation, _: Allocator) !?Session {
        return null;
    }
    pub fn save(_: *DisabledMutation, _: Allocator, _: Session) !void {
        return error.CredentialStorageUnavailable;
    }
    pub fn oldLoginCheck(_: *DisabledMutation, _: Session) OldLoginCheck {
        return .{};
    }
    pub fn saveOldAccount(_: *DisabledMutation, _: Allocator, _: *Session, _: []const u8) !void {}
    pub fn noteTurnAccount(_: *DisabledMutation, _: OldLoginCheck, _: []const u8) void {}
    pub fn holdsOldRecord(_: *const DisabledMutation) bool {
        return false;
    }
    pub fn isOldRecord(_: *const DisabledMutation) bool {
        return false;
    }
    pub fn markEnded(_: *DisabledMutation, _: Allocator) !void {}
    pub fn useOldLogin(_: *DisabledMutation, _: Allocator, _: *Session, _: OldLoginCheck) Allocator.Error!void {}
    pub fn delete(_: *DisabledMutation, _: Allocator) !DeleteResult {
        return .{};
    }
    pub fn retire(_: *DisabledMutation, _: Allocator) !DeleteResult {
        return .{};
    }
    pub fn keepTeam(_: *DisabledMutation, _: Allocator, _: ?[]const u8, _: ?[]const u8) !void {}
    pub fn forgetTeam(_: *DisabledMutation) !bool {
        return false;
    }
};

/// Saves `session` for a process whose login is the old record, under its
/// lock. A renewal saves it in place. A team pick keeps the record's team,
/// which old fx and this profile's other chats use, and files entries that
/// name the old record for the record's team and the picked one, which
/// becomes the last key and this process's; no token is copied
/// (`LoginPerTeam.tla` `NoSilentMove`, `NoSpentRefresh`, `OldLoginKept`).
fn saveOldRecordLogin(alloc: Allocator, legacy: *NativeMutation, session: Session) ![2]?OrphanCredential {
    var orphans: [2]?OrphanCredential = .{ null, null };
    var record = (try legacy.load(alloc)) orelse {
        try legacy.save(alloc, session);
        return orphans;
    };
    defer record.deinit(alloc);
    const own = sessionKey(record) catch {
        try legacy.save(alloc, session);
        return orphans;
    };
    const picked = try sessionKey(session);
    if (std.mem.eql(u8, own.slice(), picked.slice())) {
        try legacy.save(alloc, session);
        return orphans;
    }
    var store = (try LoginStore.open(.create_if_missing)).?;
    defer store.close();
    if (!sameTokens(record, session)) try saveOldRecordTokens(alloc, legacy, record, session);
    // A record with no team yet is a sign-in before its pick: only the
    // picked team's entry is filed, as `KeyMutation.save` drops that entry.
    var account_buffer: login_store.CredentialBuffer = .{};
    const account = oldRecordEntryAccount(record, null, legacy.binding, &account_buffer);
    // Refuse overwriting an existing isolated SSO grant before filing either entry.
    if (try store.hasGrantEntry(alloc, picked.slice())) return error.SessionChanged;
    if (!login_store.namesNoTeam(own.slice())) {
        var own_entry = entryOf(record, login_store.old_record_credential);
        own_entry.old_record_account = account;
        orphans[0] = try store.fileEntry(alloc, own.slice(), own_entry, false, null, null);
    }
    var picked_entry = entryOf(session, login_store.old_record_credential);
    picked_entry.old_record_account = account;
    orphans[1] = try store.fileEntry(alloc, picked.slice(), picked_entry, true, null, null);
    if (legacy.binding) |binding| try binding.bind(picked.slice());
    debug_trace.logf("auth", "team picked on the old login, kept in place", .{});
    return orphans;
}

fn recordOrphan(slots: *[2]?OrphanCredential, orphan: OrphanCredential) void {
    for (slots) |*slot| {
        if (slot.*) |*existing| {
            if (std.mem.eql(u8, existing.id.slice(), orphan.id.slice())) return;
        } else {
            slot.* = orphan;
            return;
        }
    }
}

/// Drops credentials replaced during a `StoreMutation.save` only after the
/// mutation's own credential/auth lock has been released (J-18). Kept `noinline`
/// so normal `deinit` paths do not allocate the stack scratch buffer.
noinline fn dropOrphanCredentials(orphans: [2]?OrphanCredential) void {
    var scratch: [4096]u8 = undefined;
    var buffer_first: std.heap.BufferFirstAllocator = .init(&scratch, std.heap.page_allocator);
    const alloc = buffer_first.allocator();
    var store = (LoginStore.open(.write_existing) catch |err| {
        debug_trace.logf("auth", "unused login credential kept reason=open err={s}", .{@errorName(err)});
        return;
    }) orelse return;
    defer store.close();
    for (&orphans) |*maybe_orphan| {
        const orphan = if (maybe_orphan.*) |*value| value else continue;
        store.dropUnusedCredential(alloc, orphan.id.slice(), orphan.accountId()) catch |err| {
            debug_trace.logf("auth", "unused login credential kept reason=drop err={s}", .{@errorName(err)});
        };
    }
}

/// The lock of the login a change goes to: this process's key in the login
/// store, or the old one-login record when the store has no login of that
/// key. The old record stays old fx's: a sign-out removes it, as before the
/// store, a renewal saves it in place, and a team pick files entries that
/// name it (`saveOldRecordLogin`).
const StoreMutation = union(enum) {
    key: KeyMutation,
    old_record: NativeMutation,

    pub fn deinit(self: *StoreMutation) void {
        const orphans: [2]?OrphanCredential = switch (self.*) {
            .key => |*mutation| mutation.pending_orphans,
            .old_record => |*mutation| mutation.pending_orphans,
        };
        switch (self.*) {
            inline else => |*mutation| mutation.deinit(),
        }
        if (orphans[0] != null or orphans[1] != null) dropOrphanCredentials(orphans);
    }

    pub fn requireWritable(self: *StoreMutation) error{CredentialStorageUnavailable}!void {
        switch (self.*) {
            inline else => |*mutation| return mutation.requireWritable(),
        }
    }

    pub fn restamp(self: *StoreMutation) void {
        switch (self.*) {
            inline else => |*mutation| mutation.restamp(),
        }
    }

    pub fn load(self: *StoreMutation, alloc: Allocator) !?Session {
        switch (self.*) {
            .key => |*mutation| return mutation.load(alloc),
            .old_record => |*mutation| return mutation.load(alloc),
        }
    }

    pub fn save(self: *StoreMutation, alloc: Allocator, session: Session) !void {
        switch (self.*) {
            .key => |*mutation| {
                if (try mutation.save(alloc, session)) |orphan| {
                    recordOrphan(&mutation.pending_orphans, orphan);
                }
            },
            .old_record => |*mutation| {
                const orphans = try saveOldRecordLogin(alloc, mutation, session);
                for (orphans) |maybe_orphan| {
                    if (maybe_orphan) |orphan| recordOrphan(&mutation.pending_orphans, orphan);
                }
            },
        }
    }

    fn bindingPtr(self: *const StoreMutation) ?*RouteBinding {
        return switch (self.*) {
            .key => |*mutation| mutation.binding,
            .old_record => |*mutation| mutation.binding,
        };
    }

    /// How `binding`'s chats may use `session`, the login this mutation
    /// loaded, when it is the old record's, which an older fx can change at
    /// any time (`checkOldLogin`). Any other login is `.use`.
    pub fn oldLoginCheck(self: *StoreMutation, session: Session) OldLoginCheck {
        const binding = self.bindingPtr();
        var check: OldLoginCheck = .{ .expected = if (binding) |b| b.oldAccount() else null };
        var same_team = true;
        switch (self.*) {
            .key => |*mutation| {
                if (mutation.hold != .old_record) return .{};
                if (check.expected == null) {
                    check.expected = mutation.old_record_account;
                } else if (mutation.old_record_account) |*picked| {
                    // The binding learned one account and the entry's team
                    // was picked for another (`checkOldRecordEntry`).
                    if (!std.mem.eql(u8, check.expectedAccount().?, picked.slice())) {
                        check.use = .changed;
                        return check;
                    }
                }
            },
            .old_record => {
                var bound: login_store.KeyBuffer = .{};
                if (binding) |b| if (b.readKey(&bound)) {
                    same_team = oldRecordNamesKey(session, bound.slice());
                };
                if (!same_team) check.keep_team = if (binding) |b| b.oldTeam() else .{};
            },
        }
        check.use = checkOldLogin(session.fx_account, check.expectedAccount(), same_team);
        const uncheckable = if (binding) |b| b.isOldAccountUncheckable() else false;
        if (check.use == .use and check.expected == null and session.fx_account == null and !uncheckable) {
            check.use = .verify;
            check.learn = true;
        }
        return check;
    }

    /// Saves in the old record that fx checked its tokens belong to
    /// `account`, and in `session`, which this mutation loaded.
    pub fn saveOldAccount(self: *StoreMutation, alloc: Allocator, session: *Session, account: []const u8) !void {
        const legacy = switch (self.*) {
            .key => |*mutation| switch (mutation.hold) {
                .old_record => |*legacy| legacy,
                .credential => return,
            },
            .old_record => |*legacy| legacy,
        };
        try saveOldRecordAccount(alloc, legacy, account);
        const owned = try alloc.dupe(u8, account);
        if (session.fx_account) |saved| alloc.free(saved);
        session.fx_account = owned;
    }

    /// Whether this mutation holds the old record, whose every read this
    /// process checks against its old-login account (`checkOldLogin`).
    pub fn holdsOldRecord(self: *const StoreMutation) bool {
        return switch (self.*) {
            .key => |*mutation| mutation.hold == .old_record,
            .old_record => true,
        };
    }

    /// Whether this mutation operates on the legacy `auth.json` record.
    pub fn isOldRecord(self: *const StoreMutation) bool {
        return self.holdsOldRecord();
    }

    /// Ends the login in the v2 store while leaving legacy `auth.json` (and its
    /// Keychain item) untouched on disk (`J-21`). For `.key` with `.old_record`
    /// hold, unfiles the store entries pinned to `_auth`. For `.old_record`,
    /// preserves `auth.json` intact without altering `entry_version`.
    pub fn markEnded(self: *StoreMutation, alloc: Allocator) !void {
        switch (self.*) {
            .key => |*mutation| switch (mutation.hold) {
                .old_record => |*legacy| {
                    if (try legacy.load(alloc)) |loaded| {
                        var owned = loaded;
                        defer owned.deinit(alloc);
                        try writeOldRecordEndedMarker(alloc, &mutation.store.fx_dir, owned);
                    }
                    _ = try mutation.store.unfileLogin(alloc, mutation.key.slice(), mutation.credential.slice(), .delete, null);
                    debug_trace.logf("auth", "old login store entries unfiled; legacy auth.json preserved", .{});
                },
                .credential => {},
            },
            .old_record => |*legacy| {
                if (try legacy.load(alloc)) |loaded| {
                    var owned = loaded;
                    defer owned.deinit(alloc);
                    try writeOldRecordEndedMarker(alloc, &legacy.fx_dir, owned);
                }
                debug_trace.logf("auth", "old login marked ended; legacy auth.json preserved", .{});
            },
        }
    }

    /// Notes `account`, the account of a token this process's chats already
    /// send, as their account, when `check` has none to compare yet
    /// (`OldLoginCheck.learn`). Unlike `saveOldAccount`, the record is not
    /// marked: its own tokens can be another account's.
    pub fn noteTurnAccount(self: *StoreMutation, check: OldLoginCheck, account: []const u8) void {
        if (!check.learn) return;
        if (self.bindingPtr()) |b| b.noteOldAccount(account);
    }

    /// Readies `session`, the old record's login, for this binding's chats
    /// after `check` lets them use it: it notes the account and team they
    /// keep, and gives `session` their team when the record names another.
    pub fn useOldLogin(self: *StoreMutation, alloc: Allocator, session: *Session, check: OldLoginCheck) Allocator.Error!void {
        if (session.fx_account) |account| if (self.bindingPtr()) |b| b.noteOldAccount(account);
        if (check.keep_team) |team| {
            if (team.known()) try keepProcessOldTeam(alloc, session, team);
            debug_trace.logf("auth", "old login used for the chat's own team reason=same_account", .{});
            return;
        }
        if (self.* == .old_record) if (self.bindingPtr()) |b| b.noteOldTeam(session.*);
    }

    pub fn delete(self: *StoreMutation, alloc: Allocator) !DeleteResult {
        switch (self.*) {
            .key => |*mutation| return mutation.delete(alloc),
            .old_record => |*mutation| return mutation.delete(alloc),
        }
    }

    pub fn retire(self: *StoreMutation, alloc: Allocator) !DeleteResult {
        switch (self.*) {
            .key => |*mutation| return mutation.retire(alloc),
            .old_record => |*mutation| return mutation.delete(alloc),
        }
    }

    pub fn keepTeam(self: *StoreMutation, alloc: Allocator, team_id: ?[]const u8, team_slug: ?[]const u8) !void {
        switch (self.*) {
            .key => |*mutation| return mutation.keepTeam(alloc, team_id, team_slug),
            .old_record => |*mutation| return mutation.keepTeam(alloc, team_id, team_slug),
        }
    }

    pub fn forgetTeam(self: *StoreMutation) !bool {
        switch (self.*) {
            .key => |*mutation| return mutation.forgetTeam(),
            .old_record => |*mutation| return mutation.forgetTeam(),
        }
    }
};

const NativeMutation = struct {
    fx_dir: io_mod.VerifiedDir,
    lock: io_mod.TimedAdvisoryLock,
    /// The lease's last stamp, on the awake clock (`mutation_lock_wait_ms`).
    stamp_ms: i64,
    backend: StorageBackend,
    keychain: KeychainBackend,
    authority: Authority = .unresolved,
    /// Unreferenced credentials replaced by `saveOldRecordLogin`, dropped by
    /// `StoreMutation.deinit` only after `lock` is released (`J-18`).
    pending_orphans: [2]?OrphanCredential = .{ null, null },
    /// Optional caller-owned binding updated on team picks and old-login checks.
    /// Null when the caller passed no binding (never points to stack storage).
    binding: ?*RouteBinding = null,

    pub fn requireWritable(self: *NativeMutation) error{CredentialStorageUnavailable}!void {
        if (self.backend == .profile_file or self.authority == .profile_file) {
            _ = try session_presence.requireWritableInDir(self.fx_dir.dir, auth_file_name);
        }
    }

    /// Stamps the lease again, before a request to the issuer: the request
    /// has its whole budget from a fresh stamp. Keychain calls stamp it
    /// themselves (`stamped`).
    pub fn restamp(self: *NativeMutation) void {
        self.stamp_ms = leased_lock.restamp(self.lock.file, "auth", "fx login");
    }

    /// `keychain`, stamping the lease before each call.
    fn stamped(self: *NativeMutation) KeychainBackend {
        return .{
            .context = self,
            .load_fn = stampedLoad,
            .store_fn = stampedStore,
            .delete_fn = stampedDelete,
            .presence_fn = stampedPresence,
        };
    }

    fn stampedLoad(context: ?*anyopaque, alloc: Allocator) KeychainError!?[]u8 {
        const self: *NativeMutation = @ptrCast(@alignCast(context.?));
        self.restamp();
        return self.keychain.load(alloc);
    }

    fn stampedStore(context: ?*anyopaque, value: []const u8) KeychainError!void {
        const self: *NativeMutation = @ptrCast(@alignCast(context.?));
        self.restamp();
        return self.keychain.store(value);
    }

    fn stampedDelete(context: ?*anyopaque, alloc: Allocator) KeychainError!bool {
        const self: *NativeMutation = @ptrCast(@alignCast(context.?));
        self.restamp();
        return self.keychain.delete(alloc);
    }

    fn stampedPresence(context: ?*anyopaque) native_keychain.Error!host_contract.SecretStorePresence {
        const self: *NativeMutation = @ptrCast(@alignCast(context.?));
        self.restamp();
        return self.keychain.presence();
    }

    pub fn deinit(self: *NativeMutation) void {
        debug_trace.logf("auth", "fx login lock released stamp={d} at={d}", .{ self.stamp_ms, io_mod.awakeMilliTimestamp() });
        self.lock.release();
        self.fx_dir.close();
        self.* = undefined;
    }

    pub fn load(self: *NativeMutation, alloc: Allocator) !?Session {
        if (self.backend == .profile_file) {
            self.authority = .profile_file;
            return loadFromDir(alloc, &self.fx_dir.dir);
        }
        return self.loadKeychainResolved(alloc);
    }

    pub fn save(self: *NativeMutation, alloc: Allocator, session: Session) !void {
        if (self.backend == .macos_keychain) {
            return self.saveKeychainResolved(alloc, session);
        }
        self.authority = .profile_file;
        return self.saveFile(alloc, session);
    }

    fn saveFile(self: *NativeMutation, alloc: Allocator, session: Session) !void {
        try takeTestFailingSave();
        const text = try stringify(alloc, session);
        defer secret.zeroAndFree(alloc, text);
        try validateSerializedSession(alloc, text, schema_version);
        try io_mod.durableReplaceVerified(alloc, &self.fx_dir, auth_file_name, text);
    }

    /// Keeps the team of a login fx is about to retire, so a later sign-in
    /// starts on it. A login without a team to keep (`hasKeepableTeam`) is
    /// refused; forget the kept team for it instead.
    pub fn keepTeam(self: *NativeMutation, alloc: Allocator, team_id: ?[]const u8, team_slug: ?[]const u8) !void {
        const text = (try stringifyKeptTeam(alloc, team_id, team_slug)) orelse return error.NoKeepableTeam;
        defer alloc.free(text);
        try io_mod.durableReplaceVerified(alloc, &self.fx_dir, kept_team_file_name, text);
    }

    /// Forgets the kept team, as a sign-out does. True when there was one.
    pub fn forgetTeam(self: *NativeMutation) !bool {
        self.fx_dir.dir.deleteFile(io_mod.getIo(), kept_team_file_name) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        return true;
    }

    /// `dropEmptyOldRecord` under this lock: the file when it is still a
    /// plain file of no bytes, and the Keychain item, when `keychain_item`,
    /// only when its value is empty. A record with a login stays.
    fn dropEmpty(self: *NativeMutation, alloc: Allocator, keychain_item: bool) void {
        if (authFileEmptyIn(self.fx_dir.dir)) {
            if (deleteAuthFile(&self.fx_dir.dir, .{})) |outcome| {
                debug_trace.logf("auth", "empty old login removed place=file outcome={t}", .{outcome});
            } else |err| debug_trace.logf("auth", "empty old login kept place=file err={s}", .{@errorName(err)});
        }
        if (!keychain_item) return;
        // Re-check presence under the lock: another process may have removed
        // the item, and `native_keychain.loadOAuthSession` reports an existing
        // 0-byte item as `error.KeychainItemNotFound`.
        const still_present = (self.stamped().presence() catch |err| {
            debug_trace.logf("auth", "empty old login kept place=keychain step=presence err={s}", .{@errorName(err)});
            return;
        }) == .present;
        if (!still_present) return;
        const maybe_value = self.stamped().load(alloc) catch |err| switch (err) {
            error.KeychainItemNotFound => null,
            else => {
                debug_trace.logf("auth", "empty old login kept place=keychain step=load err={s}", .{@errorName(err)});
                return;
            },
        };
        if (maybe_value) |value| {
            defer secret.zeroAndFree(alloc, value);
            if (value.len != 0) return;
        }
        _ = self.stamped().delete(alloc) catch |err| {
            debug_trace.logf("auth", "empty old login kept place=keychain step=delete err={s}", .{@errorName(err)});
            return;
        };
        debug_trace.logf("auth", "empty old login removed place=keychain", .{});
    }

    pub fn delete(self: *NativeMutation, alloc: Allocator) !DeleteResult {
        var result: DeleteResult = .{};
        if (self.backend == .macos_keychain) {
            const deleted = self.stamped().delete(alloc) catch blk: {
                result.local_cleanup_failed = true;
                break :blk false;
            };
            result.session_deleted = result.session_deleted or deleted;
        }

        const file_outcome = deleteAuthFile(&self.fx_dir.dir, .{}) catch {
            result.local_cleanup_failed = true;
            return result;
        };
        switch (file_outcome) {
            .missing => {},
            .deleted => result.session_deleted = true,
            .deleted_not_durable => {
                result.session_deleted = true;
                result.local_cleanup_failed = true;
            },
        }
        if (!result.local_cleanup_failed) deleteEndedMarkerInDir(self.fx_dir.dir);
        self.authority = .missing;
        return result;
    }

    fn loadKeychainResolved(self: *NativeMutation, alloc: Allocator) !?Session {
        var file = try observeAuthFile(alloc, &self.fx_dir.dir);
        defer file.deinit(alloc);
        var keychain = try observeKeychain(alloc, self.stamped());
        defer keychain.deinit(alloc);

        switch (selectResolution(file.state(), keychain.state())) {
            .missing => {
                self.authority = .missing;
                return null;
            },
            .keychain => {
                self.authority = .keychain;
                return keychain.takeSession().?;
            },
            .file_defer_migration => {
                self.authority = .profile_file;
                return file.takeSession().?;
            },
            .file_migrate => {
                var session = file.takeSession().?;
                errdefer session.deinit(alloc);
                const migrated = try self.publishAndCleanup(alloc, session);
                self.authority = if (migrated) .keychain else .profile_file;
                return session;
            },
            .storage_error => return keychain.storageError(),
        }
    }

    fn saveKeychainResolved(self: *NativeMutation, alloc: Allocator, session: Session) !void {
        if (self.authority == .unresolved) {
            self.authority = if (try authFileExists(&self.fx_dir.dir)) .profile_file else .keychain;
        }

        switch (self.authority) {
            .profile_file => {
                try self.saveFile(alloc, session);
                const migrated = try self.publishAndCleanup(alloc, session);
                if (migrated) self.authority = .keychain;
            },
            .keychain, .missing => {
                try publishAndVerifyKeychain(alloc, self.stamped(), session);
                self.authority = .keychain;
            },
            .unresolved => unreachable,
        }
    }

    fn publishAndCleanup(self: *NativeMutation, alloc: Allocator, session: Session) !bool {
        publishAndVerifyKeychain(alloc, self.stamped(), session) catch |err| {
            debug_trace.logf("auth", "session migration deferred step=publish err={s}", .{@errorName(err)});
            return false;
        };

        const outcome = deleteAuthFile(&self.fx_dir.dir, .{}) catch |err| {
            const stat = self.fx_dir.dir.statFile(io_mod.getIo(), auth_file_name, .{ .follow_symlinks = false }) catch |stat_err| switch (stat_err) {
                error.FileNotFound => return error.OAuthSessionCleanupUncertain,
                else => return stat_err,
            };
            if (stat.kind != .file) return error.OAuthSessionCleanupUncertain;
            debug_trace.logf("auth", "session migration deferred step=delete err={s}", .{@errorName(err)});
            return false;
        };
        return switch (outcome) {
            .deleted => true,
            .missing => blk: {
                try io_mod.syncVerifiedDir(self.fx_dir.dir);
                break :blk true;
            },
            .deleted_not_durable => error.OAuthSessionCleanupUncertain,
        };
    }
};

const HostMutation = struct {
    store: js_host_auth.SessionStore = js_host_auth.oauth_session_store,
    revision: [js_host_auth.max_revision_bytes]u8 = undefined,
    revision_len: usize = 0,
    exists: bool = false,

    // Host storage validates writes through its revisioned save callback.
    pub fn requireWritable(_: *HostMutation) error{CredentialStorageUnavailable}!void {}

    /// The host serializes its own storage; there is no lock to stamp.
    pub fn restamp(_: *HostMutation) void {}

    fn init(store: js_host_auth.SessionStore) HostMutation {
        return .{ .store = store };
    }

    pub fn deinit(self: *HostMutation) void {
        @memset(&self.revision, 0);
        self.* = undefined;
    }

    pub fn load(self: *HostMutation, alloc: Allocator) !?Session {
        var stored = (self.store.load(alloc) catch |err| return session_presence.storageError(auth_file_name, err)) orelse {
            self.exists = false;
            self.revision_len = 0;
            return null;
        };
        defer stored.deinit(alloc);
        try self.captureStoredRevision(stored.revision);
        return @as(?Session, try parseStoredSession(alloc, stored.bytes));
    }

    /// A host keeps one login and no old record (`StoreMutation.oldLoginCheck`).
    pub fn oldLoginCheck(_: *HostMutation, _: Session) OldLoginCheck {
        return .{};
    }

    pub fn saveOldAccount(_: *HostMutation, _: Allocator, _: *Session, _: []const u8) !void {}

    pub fn noteTurnAccount(_: *HostMutation, _: OldLoginCheck, _: []const u8) void {}

    pub fn holdsOldRecord(_: *const HostMutation) bool {
        return false;
    }

    pub fn isOldRecord(_: *const HostMutation) bool {
        return false;
    }

    pub fn markEnded(_: *HostMutation, _: Allocator) !void {}

    pub fn useOldLogin(_: *HostMutation, _: Allocator, _: *Session, _: OldLoginCheck) Allocator.Error!void {}

    pub fn save(self: *HostMutation, alloc: Allocator, session: Session) !void {
        const text = try stringify(alloc, session);
        defer secret.zeroAndFree(alloc, text);
        try validateSerializedSession(alloc, text, schema_version);
        const expected = if (self.exists) self.revision[0..self.revision_len] else null;
        const revision = try self.store.commit(alloc, text, expected);
        defer alloc.free(revision);
        try self.captureStoredRevision(revision);
    }

    /// A host keeps no files, so a sign-in there starts only on the saved
    /// login's team.
    pub fn keepTeam(_: *HostMutation, _: Allocator, _: ?[]const u8, _: ?[]const u8) !void {}

    pub fn forgetTeam(_: *HostMutation) !bool {
        return false;
    }

    pub fn delete(self: *HostMutation, _: Allocator) !DeleteResult {
        const expected = if (self.exists) self.revision[0..self.revision_len] else null;
        const outcome = try self.store.remove(expected);
        self.exists = false;
        self.revision_len = 0;
        return switch (outcome) {
            .deleted => .{ .session_deleted = true },
            .missing => .{},
        };
    }

    pub fn retire(self: *HostMutation, alloc: Allocator) !DeleteResult {
        return self.delete(alloc);
    }

    fn captureRevision(self: *HostMutation, alloc: Allocator) !void {
        var stored = (try self.store.load(alloc)) orelse {
            self.exists = false;
            self.revision_len = 0;
            return;
        };
        defer stored.deinit(alloc);
        try self.captureStoredRevision(stored.revision);
    }

    fn captureStoredRevision(self: *HostMutation, revision: []const u8) !void {
        if (revision.len > self.revision.len) return error.OAuthSessionRevisionTooLarge;
        @memcpy(self.revision[0..revision.len], revision);
        self.revision_len = revision.len;
        self.exists = true;
    }
};

pub fn configuredClientId() ?[]const u8 {
    if (io_mod.getenv(client_id_env)) |value| {
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        if (trimmed.len > 0) return trimmed;
    }
    return if (default_client_id.len == 0) null else default_client_id;
}

pub fn configuredIssuerUrl() ![]const u8 {
    return selectIssuerUrl(io_mod.getenv(e2e_issuer_url_env));
}

pub fn isLoopbackE2EIssuer(url: []const u8) bool {
    return !std.mem.eql(u8, url, issuer) and isLoopbackHttpUrl(url, true);
}

pub fn validateE2EEndpoint(issuer_url: []const u8, endpoint: []const u8) !void {
    if (isLoopbackE2EIssuer(issuer_url) and !isLoopbackHttpUrl(endpoint, false)) {
        return error.InvalidE2EOAuthEndpoint;
    }
}

fn selectIssuerUrl(override: ?[]const u8) ![]const u8 {
    const raw = override orelse return issuer;
    const candidate = std.mem.trimEnd(u8, raw, "/");
    if (!isLoopbackHttpUrl(candidate, true)) return error.InvalidE2EOAuthIssuer;
    return candidate;
}

fn isLoopbackHttpUrl(url: []const u8, require_origin: bool) bool {
    // std.http writes the path into the request line as it is, so a CR or LF there would start a header.
    if (url_authority.hasSpaceOrControl(url)) return false;
    if (url_authority.bracketedAuthorityIsBad(url) or url_authority.authorityPortIsBad(url)) return false;
    const uri = std.Uri.parse(url) catch return false;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") or
        uri.user != null or
        uri.password != null or
        uri.port == null or
        (require_origin and (!uri.path.isEmpty() or uri.query != null or uri.fragment != null)))
    {
        return false;
    }

    const host_component = uri.host orelse return false;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = host_component.toRaw(&host_buf) catch return false;
    return std.mem.eql(u8, host, "127.0.0.1") or
        std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "[::1]");
}

/// The login of the index's last key, or the old record's when the login store
/// has none for it; null when there is none, and when it is the old record's
/// and waits for an account check or the person's confirmation (`CheckedLogin`).
/// Delegates to `loadWith(alloc, null)` without retaining a binding.
pub fn load(alloc: Allocator) !?Session {
    return loadWith(alloc, null);
}

/// The login of `binding`'s key (`RouteBinding`), or the old record's when the
/// login store has none for it; null when there is none or when the old record
/// awaits an account check or confirmation. Never calls the issuer.
pub fn loadWith(alloc: Allocator, binding: ?*RouteBinding) !?Session {
    return switch (try loadCheckedWith(alloc, binding)) {
        .use, .learn => |session| session,
        .none, .verify, .changed => null,
    };
}

/// The login of `binding`'s key, as `loadWith` reads it, with what its chats
/// may do with it. A prompt, which may call the issuer, checks a login that
/// is not `.use` before it sends (`credentials.loadFxLoginCredential`).
pub fn loadCheckedWith(alloc: Allocator, binding: ?*RouteBinding) !CheckedLogin {
    if (comptime without_login_store) return .none;
    if (comptime host_target.is_wasm) {
        const session = (try loadFromHost(alloc, js_host_auth.oauth_session_store)) orelse return .none;
        return .{ .use = session };
    }
    if (io_mod.homeDir() == null) {
        debug_trace.logf("auth", "session load skipped step=home err=HomeNotSet", .{});
        return .none;
    }
    var store = (LoginStore.open(.read_only) catch |err| {
        // A profile the store cannot open, such as one fx may not write,
        // still serves the old record it holds.
        if (err != error.OutOfMemory and oldRecordPresent()) return loadOldRecordForProcess(alloc, binding);
        return session_presence.storageError(login_index_file_name, err);
    }) orelse {
        return if (oldRecordPresent()) loadOldRecordForProcess(alloc, binding) else .none;
    };
    defer store.close();
    const key = (store.processKeyFor(alloc, binding) catch |err| return session_presence.storageError(login_index_file_name, err)) orelse {
        return if (oldRecordPresent()) loadOldRecordForProcess(alloc, binding) else .none;
    };
    var trace_path: TracePath = .from(login_index_file_name);
    const filed = store.readLoginChecked(alloc, key.slice(), &trace_path, binding) catch |err| switch (err) {
        error.OutOfMemory, error.InvalidAuthSession => return err,
        else => return session_presence.storageError(trace_path.slice(), err),
    };
    if (filed != .none) return filed;
    // A binding to the old record's key, such as one that read it before
    // another fx's sign-in made the store, still reads it in place.
    return if (oldRecordPresent()) loadOldRecordForProcess(alloc, binding) else .none;
}

/// Reads the stored login listed for `(account_id, team_id, team_slug)` without
/// changing `logins.json` or any `RouteBinding`. Returns `null` when the store,
/// listed entry, or credential is absent, or when the entry's legacy old record
/// is marked ended. Returns `error.SessionChanged` when the stored account
/// conflicts with `account_id`. Caller owns any returned `Session`.
pub fn loadStoredTeam(
    alloc: Allocator,
    account_id: ?[]const u8,
    team_id: ?[]const u8,
    team_slug: ?[]const u8,
) !?Session {
    if (comptime without_login_store or host_target.is_wasm) return null;
    if (io_mod.homeDir() == null) return null;
    var key: login_store.KeyBuffer = .{};
    try login_store.keyFor(&key, account_id, team_id, team_slug);
    var store = (LoginStore.open(.read_only) catch |err| return session_presence.storageError(login_index_file_name, err)) orelse return null;
    defer store.close();
    var trace_path: TracePath = .from(login_index_file_name);
    var index = store.readIndex(alloc) catch |err| switch (err) {
        error.InvalidLoginIndex => return null,
        else => return session_presence.storageError(trace_path.slice(), err),
    };
    defer index.deinit(alloc);
    if (!index.contains(key.slice())) return null;
    trace_path.setStore(logins_dir_name, key.slice(), json_suffix);
    var entry = (store.readEntryUnchecked(alloc, key.slice()) catch |err| switch (err) {
        error.OutOfMemory, error.InvalidAuthSession => return err,
        else => return session_presence.storageError(trace_path.slice(), err),
    }) orelse return null;
    defer entry.deinit(alloc);
    if (accountIdsConflict(entry.account_id, account_id)) return error.SessionChanged;
    if (login_store.namesOldRecord(entry.credential) and accountIdsConflict(entry.old_record_account, account_id)) {
        return error.SessionChanged;
    }
    var session = (store.readLoginFromEntry(alloc, entry, &trace_path) catch |err| switch (err) {
        error.OutOfMemory, error.InvalidAuthSession => return err,
        else => return session_presence.storageError(trace_path.slice(), err),
    }) orelse return null;
    errdefer session.deinit(alloc);
    if (accountIdsConflict(session.account_id, account_id)) return error.SessionChanged;
    if (login_store.namesOldRecord(entry.credential) and isOldRecordEnded(session)) {
        session.deinit(alloc);
        return null;
    }
    return session;
}

/// Switches `logins.json`'s `last` key and `binding` (when non-null) to an
/// already-listed login for `(account_id, team_id, team_slug)` without copying
/// or rewriting any credential. Verifies entry and credential presence and
/// `!accountIdsConflict` under `logins.lock`. Returns `false` when the store,
/// listed entry, or credential is absent (or its legacy old record is ended),
/// or `error.SessionChanged` on an account conflict.
pub fn switchToStoredTeamWith(
    alloc: Allocator,
    account_id: ?[]const u8,
    team_id: ?[]const u8,
    team_slug: ?[]const u8,
    binding: ?*RouteBinding,
) !bool {
    if (comptime without_login_store or host_target.is_wasm) return false;
    if (io_mod.homeDir() == null) return false;
    var key: login_store.KeyBuffer = .{};
    try login_store.keyFor(&key, account_id, team_id, team_slug);
    var store = (LoginStore.open(.write_existing) catch |err| return session_presence.storageError(login_index_file_name, err)) orelse return false;
    defer store.close();
    var trace_path: TracePath = .from(login_index_lock_name);
    var lock = store.lockIndex() catch |err| return session_presence.storageError(trace_path.slice(), err);
    defer lock.release();
    trace_path.set(login_index_file_name);
    var index = store.readIndex(alloc) catch |err| switch (err) {
        error.InvalidLoginIndex => return false,
        else => return session_presence.storageError(trace_path.slice(), err),
    };
    defer index.deinit(alloc);
    if (!index.contains(key.slice())) return false;
    trace_path.setStore(logins_dir_name, key.slice(), json_suffix);
    var entry = (store.readEntryUnchecked(alloc, key.slice()) catch |err| switch (err) {
        error.OutOfMemory, error.InvalidAuthSession => return err,
        else => return session_presence.storageError(trace_path.slice(), err),
    }) orelse return false;
    defer entry.deinit(alloc);
    if (accountIdsConflict(entry.account_id, account_id)) return error.SessionChanged;
    if (login_store.namesOldRecord(entry.credential)) {
        if (accountIdsConflict(entry.old_record_account, account_id)) return error.SessionChanged;
        if (loadOldRecord(alloc) catch |err| switch (err) {
            error.OutOfMemory, error.InvalidAuthSession => return err,
            else => return session_presence.storageError(auth_file_name, err),
        }) |legacy| {
            var owned_legacy = legacy;
            defer owned_legacy.deinit(alloc);
            if (isOldRecordEnded(owned_legacy)) return false;
        } else return false;
    } else {
        switch (store.credentialPresence(entry.credential)) {
            .present => {},
            .missing => return false,
            .unavailable => return error.CredentialStorageUnavailable,
        }
    }
    const already_last = if (index.last) |last| std.mem.eql(u8, last, key.slice()) else false;
    if (!already_last) {
        trace_path.set(login_index_file_name);
        try index.add(alloc, key.slice(), true);
        store.writeIndex(alloc, &index) catch |err| return session_presence.storageError(trace_path.slice(), err);
    }
    if (binding) |b| {
        b.bind(key.slice()) catch |err| return session_presence.storageError(login_index_file_name, err);
        b.forgetOldLogin();
    }
    return true;
}

/// The one-login record as old fx reads it, without the login store.
fn loadOldRecord(alloc: Allocator) !?Session {
    const home = io_mod.homeDir() orelse {
        debug_trace.logf("auth", "session load skipped step=home err=HomeNotSet", .{});
        return null;
    };
    if (storageBackend() == .macos_keychain) {
        if (try openExistingNativeFxDir(false)) |fx_dir| return loadKeychainProfile(alloc, fx_dir, keychainBackend());
        return loadKeychainWithoutProfile(alloc);
    }
    var home_dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }) catch |err| {
        debug_trace.logf("auth", "session load failed step=open_home err={t}", .{err});
        if (err == error.FileNotFound) return null;
        return session_presence.storageError(auth_file_name, err);
    };
    defer home_dir.close(io_mod.getIo());

    var fx_dir = home_dir.openDir(io_mod.getIo(), profile_paths.rootName(), .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| {
        debug_trace.logf("auth", "session load failed step=open_profile err={t}", .{err});
        if (err == error.FileNotFound) return null;
        return session_presence.storageError(auth_file_name, err);
    };
    defer fx_dir.close(io_mod.getIo());

    return loadFromDir(alloc, &fx_dir);
}

fn loadFromHost(alloc: Allocator, store: js_host_auth.SessionStore) !?Session {
    var stored = (store.load(alloc) catch |err| return session_presence.storageError(auth_file_name, err)) orelse return null;
    defer stored.deinit(alloc);
    return try parseStoredSession(alloc, stored.bytes);
}

fn loadFromDir(alloc: Allocator, fx_dir: *std.Io.Dir) !?Session {
    var current = (session_presence.openCurrent(fx_dir.*, auth_file_name) catch |err| {
        debug_trace.logf("auth", "session load failed step=open_file err={t}", .{err});
        return session_presence.storageError(auth_file_name, err);
    }) orelse return null;
    defer current.file.close(io_mod.getIo());

    const stat = current.stat;
    if (stat.kind != .file or stat.nlink != 1 or stat.permissions.toMode() & 0o077 != 0) {
        debug_trace.logf("auth", "session load failed step=permissions err=InsecureAuthFile", .{});
        return error.InsecureAuthFile;
    }

    if (stat.size > max_auth_file_bytes) return session_presence.storageError(auth_file_name, error.StreamTooLong);
    var wiping: secret.Wiping = .init(alloc);
    const bytes = io_mod.readFileToEnd(wiping.allocator(), &current.file, max_auth_file_bytes + 1) catch |err| return session_presence.storageError(auth_file_name, err);
    defer secret.zeroAndFree(alloc, bytes);
    return try parseStoredSession(alloc, bytes);
}

fn parseStoredSession(alloc: Allocator, bytes: []const u8) !Session {
    return parse(alloc, bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            debug_trace.logf("auth", "session load failed step=parse err={t}", .{err});
            return error.InvalidAuthSession;
        },
    };
}

pub fn saveNewSession(alloc: Allocator, session: Session) !void {
    return saveNewSessionWith(alloc, session, null);
}

pub fn saveNewSessionWith(alloc: Allocator, session: Session, binding: ?*RouteBinding) !void {
    _ = try saveNewSessionGatedDetailedWith(alloc, session, save_gate.open, binding);
}

/// Saves a sign-in's new login when `gate` lets it, delegating to
/// `saveNewSessionGatedDetailedWith` without retaining a binding.
pub fn saveNewSessionGated(alloc: Allocator, session: Session, gate: save_gate.SaveGate) !void {
    _ = try saveNewSessionGatedDetailedWith(alloc, session, gate, null);
}

/// Saves a sign-in's new login when `gate` lets it, returning whether a
/// non-SSO sign-in overwrote an existing credential referenced by at least one
/// other listed login entry.
pub fn saveNewSessionGatedDetailedWith(
    alloc: Allocator,
    session: Session,
    gate: save_gate.SaveGate,
    binding: ?*RouteBinding,
) !SaveOutcome {
    if (comptime without_login_store) return error.CredentialStorageUnavailable;
    if (comptime host_target.is_wasm) {
        var mutation = HostMutation.init(js_host_auth.oauth_session_store);
        defer mutation.deinit();
        try mutation.captureRevision(alloc);
        if (!gate.enter()) return error.Cancelled;
        try mutation.save(alloc, session);
        if (binding) |b| {
            if (sessionKey(session)) |key| {
                b.bind(key.slice()) catch |err| {
                    debug_trace.logf("auth", "host login key not bound err={s}", .{@errorName(err)});
                };
            } else |_| {
                // Host storage keeps a single session even without a store key.
            }
            b.forgetOldLogin();
        }
        return .{};
    }
    var trace_path: TracePath = .from(login_index_file_name);
    return saveNewLogin(alloc, session, gate, &trace_path, binding) catch |err| return session_presence.storageError(trace_path.slice(), err);
}

/// Saves an SSO re-authentication login under a freshly minted per-team grant
/// credential (`g<16hex>`), leaving sibling entries' shared account credential
/// untouched. Binds `binding` (when non-null) to the saved login key and
/// returns the new grant credential id. Returns `error.Cancelled` when `gate`
/// refuses or cancels the save.
pub fn saveSsoGrantWith(
    alloc: Allocator,
    session: Session,
    gate: save_gate.SaveGate,
    binding: ?*RouteBinding,
) !login_store.CredentialBuffer {
    if (comptime without_login_store) return error.CredentialStorageUnavailable;
    const grant = newGrantCredentialId();
    if (comptime host_target.is_wasm) {
        _ = try saveNewSessionGatedDetailedWith(alloc, session, gate, binding);
        return grant;
    }
    if (gate.cancel_flag.load(.acquire)) return error.Cancelled;
    var trace_path: TracePath = .from(login_index_file_name);
    var store = (LoginStore.open(.create_if_missing) catch |err| return session_presence.storageError(trace_path.slice(), err)).?;
    defer store.close();
    const filed = fileNewLoginWithCredential(alloc, &store, session, grant, false, gate, &trace_path) catch |err| {
        return session_presence.storageError(trace_path.slice(), err);
    };
    if (binding) |b| {
        b.bind(filed.key.slice()) catch |err| return session_presence.storageError(trace_path.slice(), err);
        b.forgetOldLogin();
    }
    dropEmptyOldRecord(alloc);
    return grant;
}

/// A sign-in under `binding`: the entry for the login's key, then the index,
/// which makes it the last key. No other key's entry changes
/// (`LoginPerTeam.tla` `NoLostLogin`), and `binding`'s chats use it.
fn saveNewLogin(
    alloc: Allocator,
    session: Session,
    gate: save_gate.SaveGate,
    trace_path: *TracePath,
    binding: ?*RouteBinding,
) !SaveOutcome {
    var store = (try LoginStore.open(.create_if_missing)).?;
    defer store.close();
    const credential = try newCredentialId(session);
    const check_shared = session.account_id != null;
    const filed = try fileNewLoginWithCredential(alloc, &store, session, credential, check_shared, gate, trace_path);
    if (binding) |b| {
        try b.bind(filed.key.slice());
        b.forgetOldLogin();
    }
    // The login read back from the store (`writeCredential`).
    dropEmptyOldRecord(alloc);
    return .{ .replaced_shared_credential = filed.replaced_shared_credential };
}

/// Delegates to `beginExistingMutationWith(alloc, null)` without retaining a binding.
pub fn beginExistingMutation(alloc: Allocator) !?Mutation {
    return beginExistingMutationWith(alloc, null);
}

/// The lock of `binding`'s login key (or else the index's last key), for a
/// renewal, a team pick, or a sign-out of that key alone; null when there is
/// no login store or key.
pub fn beginExistingMutationWith(alloc: Allocator, binding: ?*RouteBinding) !?Mutation {
    if (comptime without_login_store) return null;
    if (comptime host_target.is_wasm) {
        return @as(?Mutation, HostMutation.init(js_host_auth.oauth_session_store));
    }
    var trace_path: TracePath = .from(login_index_file_name);
    return beginKeyMutation(alloc, null, &trace_path, binding, true) catch |err| return session_presence.storageError(trace_path.slice(), err);
}

/// Like `beginExistingMutationWith`, except when another process replaces the
/// entry's credential while logout waits on the lock it returns `null` rather
/// than retrying and revoking the brand-new credential.
pub fn beginLogoutMutationWith(alloc: Allocator, binding: ?*RouteBinding) !?Mutation {
    if (comptime without_login_store) return null;
    if (comptime host_target.is_wasm) {
        return @as(?Mutation, HostMutation.init(js_host_auth.oauth_session_store));
    }
    var trace_path: TracePath = .from(login_index_file_name);
    return beginKeyMutation(alloc, null, &trace_path, binding, false) catch |err| return session_presence.storageError(trace_path.slice(), err);
}

/// Delegates to `beginSessionMutationWith(alloc, session, null)` without retaining a binding.
pub fn beginSessionMutation(alloc: Allocator, session: Session) !?Mutation {
    return beginSessionMutationWith(alloc, session, null);
}

/// The lock of the login `session` holds, by its own key, for a change to
/// that login, such as a team pick from the team list it gave. Null when there
/// is no login store or no login of that key.
pub fn beginSessionMutationWith(alloc: Allocator, session: Session, binding: ?*RouteBinding) !?Mutation {
    if (comptime host_target.is_wasm or without_login_store) return beginExistingMutationWith(alloc, binding);
    const key = sessionKey(session) catch return beginExistingMutationWith(alloc, binding);
    var trace_path: TracePath = .from(login_index_file_name);
    return beginKeyMutation(alloc, key.slice(), &trace_path, binding, true) catch |err| return session_presence.storageError(trace_path.slice(), err);
}

/// The lock of `wanted`'s login, or of `binding`'s key when `wanted` is null.
fn beginKeyMutation(alloc: Allocator, wanted: ?[]const u8, trace_path: *TracePath, binding: ?*RouteBinding, retry_on_swing: bool) !?StoreMutation {
    const is_logout = !retry_on_swing;
    const budget = LockBudget.start(mutation_lock_wait_ms, null);
    const opened_store = LoginStore.open(.write_existing) catch |err| {
        if (err != error.OutOfMemory and oldRecordPresent()) {
            trace_path.set(auth_file_name);
            return beginOldRecordMutationWith(alloc, budget, binding, is_logout, false);
        }
        return err;
    };
    if (opened_store) |opened| {
        var store = opened;
        trace_path.set(login_index_file_name);
        const expected_buf = if (binding) |b| b.oldAccount() else null;
        const expected: ?[]const u8 = if (expected_buf) |*value| value.slice() else null;
        const found = if (wanted) |key| store.resolveKey(alloc, key, expected) else store.processKeyFor(alloc, binding);
        const key = (found catch |err| {
            store.close();
            return err;
        }) orelse {
            store.close();
            trace_path.set(auth_file_name);
            return beginOldRecordMutationWith(alloc, budget, binding, is_logout, false);
        };
        var swung = false;
        if (try KeyMutation.beginWithBudgetOptions(alloc, store, key, budget, trace_path, retry_on_swing, &swung)) |started| {
            var mutation = started;
            mutation.binding = binding;
            return .{ .key = mutation };
        }
        if (swung) return null;
    }
    trace_path.set(auth_file_name);
    return beginOldRecordMutationWith(alloc, budget, binding, is_logout, is_logout and opened_store == null);
}

/// The old record's own lock, `auth.lock`, which old fx takes too, when the
/// login store has no login of `binding`'s key: the old record is renewed
/// and signed out in place there, and a profile with no login at all still has the team fx kept for the
/// next sign-in, which a sign-out forgets. Null when the profile is missing,
/// or when `binding` is bound to a key and the old record is unreadable (`F-033`).
fn beginOldRecordMutationWith(
    alloc: Allocator,
    budget: LockBudget,
    binding: ?*RouteBinding,
    allow_ended: bool,
    allow_unreadable_when_bound: bool,
) !?StoreMutation {
    var legacy = (try lockOldRecordWith(budget)) orelse return null;
    errdefer legacy.deinit();
    // Another key's old record is never renewed, picked, or signed out for
    // `binding`'s chats; an unreadable old record is only touched when
    // `binding` is unbound (`F-033`), or during an explicit logout when no
    // keyed login store exists.
    var unreadable = false;
    const loaded = legacy.load(alloc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => blk: {
            unreadable = true;
            break :blk null;
        },
    };
    if (unreadable and !allow_unreadable_when_bound) {
        var bound: login_store.KeyBuffer = .{};
        if (binding) |b| if (b.readKey(&bound)) {
            debug_trace.logf("auth", "unreadable old login withheld reason=bound_key", .{});
            legacy.deinit();
            return null;
        };
    }
    if (loaded) |found| {
        var session = found;
        defer session.deinit(alloc);
        if (!allow_ended and isOldRecordEnded(session)) {
            debug_trace.logf("auth", "old login withheld reason=ended", .{});
            legacy.deinit();
            return null;
        }
        if (!oldRecordMayServeProcess(session, binding)) {
            debug_trace.logf("auth", "old login withheld reason=another_key", .{});
            legacy.deinit();
            return null;
        }
    }
    legacy.binding = binding;
    return .{ .old_record = legacy };
}

fn beginExistingNativeMutation() !?NativeMutation {
    return beginExistingNativeMutationWith(LockBudget.start(mutation_lock_wait_ms, null));
}

fn beginExistingNativeMutationWith(budget: LockBudget) !?NativeMutation {
    const fx_dir = (try openExistingNativeFxDir(true)) orelse return null;
    return @as(?NativeMutation, try lockMutationWith(fx_dir, budget));
}

/// The fx profile folder, null when it does not exist. Only enforces `0700`
/// permissions when `for_write` is true; read-only callers never `chmod`.
fn openExistingNativeFxDir(for_write: bool) !?io_mod.VerifiedDir {
    const home = io_mod.homeDir() orelse return error.HomeNotSet;
    var home_dir = io_mod.VerifiedDir{
        .dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }) catch |err| return session_presence.storageError(auth_file_name, err),
    };
    defer home_dir.close();

    if (!for_write) {
        return io_mod.openRealDirIfPresent(&home_dir, profile_paths.rootName()) catch |err| session_presence.storageError(auth_file_name, err);
    }
    return openExistingPrivateFxDir(&home_dir) catch |err| switch (err) {
        error.FileNotFound => null,
        else => session_presence.storageError(auth_file_name, err),
    };
}

/// Reads the login in `fx_dir` and `keychain`, and takes `fx_dir`. Under the
/// fx login lock, when it is free, a valid profile file also migrates into the
/// Keychain. A read never waits for the lock: while another fx process holds
/// it, such as through a refresh's token request, the read takes the file and
/// the Keychain as they are and leaves the migration to a later load. Writers
/// replace the file in one rename and the Keychain item in one call, so the
/// read gets the login from before or after the write.
fn loadKeychainProfile(alloc: Allocator, fx_dir: io_mod.VerifiedDir, keychain: KeychainBackend) !?Session {
    var read_dir = fx_dir;
    defer read_dir.close();
    const lock_dir: io_mod.VerifiedDir = .{
        .dir = read_dir.dir.openDir(io_mod.getIo(), ".", .{ .iterate = true }) catch |err| return session_presence.storageError(auth_file_name, err),
    };
    var mutation = lockMutationWithBackend(lock_dir, 0, .{}, .macos_keychain, keychain) catch |err| {
        if (err != error.LockBusy) return err;
        debug_trace.logf("auth", "session load read without the fx login lock reason=lock_busy", .{});
        return loadKeychainUnlocked(alloc, &read_dir.dir, keychain);
    };
    defer mutation.deinit();
    return mutation.load(alloc);
}

/// The login as the profile file and the Keychain hold it now, read without
/// the fx login lock. A valid file wins, as under the lock, but does not
/// migrate.
fn loadKeychainUnlocked(alloc: Allocator, fx_dir: *std.Io.Dir, keychain: KeychainBackend) !?Session {
    var file = try observeAuthFile(alloc, fx_dir);
    defer file.deinit(alloc);
    var observed = try observeKeychain(alloc, keychain);
    defer observed.deinit(alloc);
    return switch (selectResolution(file.state(), observed.state())) {
        .missing => null,
        .keychain => observed.takeSession().?,
        .file_migrate, .file_defer_migration => file.takeSession().?,
        .storage_error => observed.storageError(),
    };
}

fn loadKeychainWithoutProfile(alloc: Allocator) !?Session {
    var keychain = try observeKeychain(alloc, keychainBackend());
    defer keychain.deinit(alloc);

    if (try openExistingNativeFxDir(false)) |fx_dir| return loadKeychainProfile(alloc, fx_dir, keychainBackend());

    return switch (selectResolution(.absent, keychain.state())) {
        .missing => null,
        .keychain => keychain.takeSession().?,
        .storage_error => keychain.storageError(),
        .file_migrate, .file_defer_migration => unreachable,
    };
}

fn beginMutationWith(budget: LockBudget) !NativeMutation {
    const home = io_mod.homeDir() orelse return error.HomeNotSet;
    var home_dir = io_mod.VerifiedDir{
        .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }),
    };
    defer home_dir.close();

    const fx_dir = try io_mod.openOrCreateVerifiedPrivateDir(&home_dir, profile_paths.rootName());
    return lockMutationWith(fx_dir, budget);
}

fn lockMutationWith(open_fx_dir: io_mod.VerifiedDir, budget: LockBudget) !NativeMutation {
    var probe: MutationLockProbe = .{ .fx_dir = open_fx_dir.dir, .cancel_flag = budget.cancel_flag };
    return lockMutationWithStarted(
        open_fx_dir,
        budget.started,
        budget.wait_ms,
        .{
            .ctx = &probe,
            .try_lock = MutationLockProbe.tryLock,
        },
        storageBackend(),
        keychainBackend(),
        budget.cancel_flag,
    );
}

fn lockMutationWithBackend(
    open_fx_dir: io_mod.VerifiedDir,
    wait_ms: i64,
    ops: io_mod.LockOps,
    backend: StorageBackend,
    keychain: KeychainBackend,
) !NativeMutation {
    return lockMutationWithStarted(open_fx_dir, io_mod.awakeMilliTimestamp(), wait_ms, ops, backend, keychain, null);
}

fn lockMutationWithStarted(
    open_fx_dir: io_mod.VerifiedDir,
    started: i64,
    wait_ms: i64,
    ops: io_mod.LockOps,
    backend: StorageBackend,
    keychain: KeychainBackend,
    cancel_flag: ?*const std.atomic.Value(bool),
) !NativeMutation {
    var fx_dir = open_fx_dir;
    errdefer fx_dir.close();

    const taken = leased_lock.acquireWithCancel(
        &fx_dir,
        mutation_lock_file_name,
        started,
        wait_ms,
        ops,
        "auth",
        "fx login",
        cancel_flag,
    ) catch |err| {
        // A lock fx only tries (`wait_ms` 0) is not a wait, and its busy
        // answer is expected.
        if (wait_ms > 0) sign_in_trace.record(.lock_wait, true, "outcome={s} waited_ms={d} limit_ms={d}", .{
            if (err == error.LockBusy) "given_up" else @errorName(err),
            io_mod.awakeMilliTimestamp() - started,
            wait_ms,
        });
        return session_presence.storageError(mutation_lock_file_name, err);
    };
    if (wait_ms > 0) sign_in_trace.record(.lock_wait, false, "outcome=taken waited_ms={d}", .{taken.stamp_ms - started});
    var lock = taken.lock;
    errdefer lock.release();

    return .{
        .fx_dir = fx_dir,
        .lock = lock,
        .stamp_ms = taken.stamp_ms,
        .backend = backend,
        .keychain = keychain,
    };
}

fn openExistingPrivateFxDir(home_dir: *io_mod.VerifiedDir) !io_mod.VerifiedDir {
    return openExistingPrivateDir(home_dir, profile_paths.rootName());
}

/// The private folder `name` in `parent`, as `openOrCreateVerifiedPrivateDir`
/// makes it; `error.FileNotFound` when there is none.
fn openExistingPrivateDir(parent: *io_mod.VerifiedDir, name: []const u8) !io_mod.VerifiedDir {
    try io_mod.validateRelativeLeaf(name);
    var dir = try parent.dir.openDir(io_mod.getIo(), name, .{
        .iterate = true,
        .follow_symlinks = false,
    });
    errdefer dir.close(io_mod.getIo());

    const initial_stat = try dir.stat(io_mod.getIo());
    if (initial_stat.kind != .directory) return error.DurablePathUnsafe;
    const initial_mode = initial_stat.permissions.toMode() & 0o7777;
    if (initial_mode & 0o200 == 0) {
        return error.PrivateStatePermissionsUnsupported;
    }
    if (initial_mode != 0o700) {
        dir.setPermissions(io_mod.getIo(), std.Io.File.Permissions.fromMode(0o700)) catch {
            return error.PrivateStatePermissionsUnsupported;
        };
        const stat = try dir.stat(io_mod.getIo());
        if (stat.kind != .directory) return error.DurablePathUnsafe;
        if (stat.permissions.toMode() & 0o777 != 0o700) {
            return error.PrivateStatePermissionsUnsupported;
        }
    }
    return .{ .dir = dir };
}

fn deleteAuthFile(fx_dir: *std.Io.Dir, ops: io_mod.DurableOps) !DeleteOutcome {
    fx_dir.deleteFile(io_mod.getIo(), auth_file_name) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => return err,
    };
    ops.sync_dir(ops.ctx, fx_dir.*) catch return .deleted_not_durable;
    return .deleted;
}

/// Reads the old one-login record (`auth.json`, `FX_OAUTH_SESSION_V1`).
pub fn parse(alloc: Allocator, bytes: []const u8) !Session {
    return parseVersion(alloc, bytes, schema_version);
}

/// Reads one credential of the login store: a login's tokens and account.
fn parseCredential(alloc: Allocator, bytes: []const u8) !Session {
    return parseVersion(alloc, bytes, entry_schema_version);
}

fn parseVersion(alloc: Allocator, bytes: []const u8, expected_version: i64) !Session {
    var wiping: secret.Wiping = .init(alloc);
    var parsed = try std.json.parseFromSlice(std.json.Value, wiping.allocator(), bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidAuthSession;
    const object = parsed.value.object;
    const version = object.get("version") orelse return error.InvalidAuthSession;
    if (version != .integer or version.integer != expected_version) return error.InvalidAuthSession;
    const saved_issuer = try requiredString(object, "issuer");
    if (!std.mem.eql(u8, saved_issuer, issuer) and !isLoopbackE2EIssuer(saved_issuer)) {
        return error.InvalidAuthSession;
    }

    const expires_at_ms = try requiredInteger(object, "expires_at_ms");
    const owned_issuer = try alloc.dupe(u8, saved_issuer);
    errdefer alloc.free(owned_issuer);
    const client_id = try dupeRequiredString(alloc, object, "client_id");
    errdefer alloc.free(client_id);
    const access_token = try dupeRequiredString(alloc, object, "access_token");
    errdefer secret.zeroAndFree(alloc, access_token);
    const refresh_token = try dupeRequiredString(alloc, object, "refresh_token");
    errdefer secret.zeroAndFree(alloc, refresh_token);
    // Accept empty `scope` on read for existing saved records (R3.5).
    const scope = try dupeStringAllowEmpty(alloc, object, "scope");
    errdefer alloc.free(scope);
    const token_type = try dupeRequiredString(alloc, object, "token_type");
    errdefer alloc.free(token_type);
    const team_slug = try dupeOptionalString(alloc, object, "team_slug");
    errdefer if (team_slug) |value| alloc.free(value);
    const team_id = try dupeOptionalString(alloc, object, "team_id");
    errdefer if (team_id) |value| alloc.free(value);
    const account_id = try dupeOptionalString(alloc, object, "account_id");
    errdefer if (account_id) |value| alloc.free(value);
    if (account_id) |value| if (!types.validGatewayTeam(value)) return error.InvalidAuthSession;
    // A checked account no team name could be, as fx never writes, counts as
    // none: the record is still old fx's login.
    const fx_account: ?[]u8 = if (expected_version != schema_version) null else blk: {
        const value = object.get(old_account_field) orelse break :blk null;
        if (value != .string or !types.validGatewayTeam(value.string)) break :blk null;
        break :blk try alloc.dupe(u8, value.string);
    };
    errdefer if (fx_account) |value| alloc.free(value);

    return .{
        .issuer = owned_issuer,
        .client_id = client_id,
        .access_token = access_token,
        .refresh_token = refresh_token,
        .expires_at_ms = expires_at_ms,
        .scope = scope,
        .token_type = token_type,
        .team_slug = team_slug,
        .team_id = team_id,
        .account_id = account_id,
        .fx_account = fx_account,
    };
}

/// A team read back from `kept_team_file_name`: each value is a valid team
/// name (`types.validGatewayTeam`), and at least one is set.
const KeptTeam = struct {
    id: ?[]u8 = null,
    slug: ?[]u8 = null,

    pub fn deinit(self: *KeptTeam, alloc: Allocator) void {
        if (self.id) |value| alloc.free(value);
        if (self.slug) |value| alloc.free(value);
        self.* = .{};
    }
};

/// The team `Mutation.keepTeam` kept, or null when there is none or it cannot
/// be used; the trace says why, without the team. It reads without the login
/// lock: `keepTeam` replaces the file in one rename, so a reader sees either
/// the old file or the new one.
pub fn loadKeptTeam(alloc: Allocator) ?KeptTeam {
    if (comptime host_target.is_wasm or without_login_store) return null;
    return readKeptTeam(alloc) catch |err| {
        debug_trace.logf("auth", "kept team ignored reason={s}", .{@errorName(err)});
        return null;
    };
}

fn readKeptTeam(alloc: Allocator) !?KeptTeam {
    const home = io_mod.homeDir() orelse return null;
    var home_dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer home_dir.close(io_mod.getIo());
    var fx_dir = home_dir.openDir(io_mod.getIo(), profile_paths.rootName(), .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer fx_dir.close(io_mod.getIo());
    return readKeptTeamIn(alloc, fx_dir);
}

/// The kept team saved in the profile folder `fx_dir`, or null when none is saved.
fn readKeptTeamIn(alloc: Allocator, fx_dir: std.Io.Dir) !?KeptTeam {
    var current = (try session_presence.openCurrent(fx_dir, kept_team_file_name)) orelse return null;
    defer current.file.close(io_mod.getIo());
    const stat = current.stat;
    if (stat.kind != .file or stat.nlink != 1 or stat.permissions.toMode() & 0o077 != 0) return error.InsecureKeptTeamFile;
    const bytes = try io_mod.readFileToEnd(alloc, &current.file, max_kept_team_file_bytes + 1);
    defer alloc.free(bytes);
    return try parseKeptTeam(alloc, bytes);
}

/// Reads a kept-team file. Every value must be a valid team name and at least
/// one must be set; anything else is `error.InvalidKeptTeam`.
fn parseKeptTeam(alloc: Allocator, bytes: []const u8) !KeptTeam {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidKeptTeam,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidKeptTeam;
    const id = try keptTeamValue(parsed.value.object, "team_id");
    const slug = try keptTeamValue(parsed.value.object, "team_slug");
    if (id == null and slug == null) return error.InvalidKeptTeam;
    const id_copy = if (id) |value| try alloc.dupe(u8, value) else null;
    errdefer if (id_copy) |value| alloc.free(value);
    const slug_copy = if (slug) |value| try alloc.dupe(u8, value) else null;
    return .{ .id = id_copy, .slug = slug_copy };
}

fn keptTeamValue(object: std.json.ObjectMap, key: []const u8) error{InvalidKeptTeam}!?[]const u8 {
    const value = object.get(key) orelse return null;
    if (value == .null) return null;
    if (value != .string or !types.validGatewayTeam(value.string)) return error.InvalidKeptTeam;
    return value.string;
}

/// The kept-team file for a team, or null when neither value is a valid team
/// name.
fn stringifyKeptTeam(alloc: Allocator, team_id: ?[]const u8, team_slug: ?[]const u8) !?[]u8 {
    const id = keepableTeamValue(team_id);
    const slug = keepableTeamValue(team_slug);
    if (id == null and slug == null) return null;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const writer = &out.writer;
    try writer.writeAll("{");
    if (id) |value| {
        try text_utils.writeJsonCompact("team_id", writer);
        try writer.writeAll(":");
        try text_utils.writeJsonCompact(value, writer);
    }
    if (slug) |value| {
        if (id != null) try writer.writeAll(",");
        try text_utils.writeJsonCompact("team_slug", writer);
        try writer.writeAll(":");
        try text_utils.writeJsonCompact(value, writer);
    }
    try writer.writeAll("}\n");
    return try out.toOwnedSlice();
}

fn fuzzParseKeptTeam(_: void, smith: *std.testing.Smith) anyerror!void {
    const alloc = std.testing.allocator;
    var buffer: [max_kept_team_file_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    var kept = parseKeptTeam(alloc, buffer[0..len]) catch |err| switch (err) {
        error.InvalidKeptTeam => return,
        else => return err,
    };
    defer kept.deinit(alloc);
    try std.testing.expect(kept.id != null or kept.slug != null);
    if (kept.id) |value| try std.testing.expect(types.validGatewayTeam(value));
    if (kept.slug) |value| try std.testing.expect(types.validGatewayTeam(value));
    // What fx writes for that team reads back as the same team.
    const text = (try stringifyKeptTeam(alloc, kept.id, kept.slug)).?;
    defer alloc.free(text);
    var again = try parseKeptTeam(alloc, text);
    defer again.deinit(alloc);
    try std.testing.expectEqualDeep(kept.id, again.id);
    try std.testing.expectEqualDeep(kept.slug, again.slug);
}

test "a kept team file reads as valid team names or is refused on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzParseKeptTeam, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"team_id\":\"team_456\",\"team_slug\":\"other-team\"}\n",
            "{\"team_slug\":\"other-team\"}",
            "{\"team_id\":\"team 456;\"}",
            "{\"team_id\":null,\"team_slug\":null}",
            "[\"team_456\"]",
            "{\"team_id\":\"\xe2\x80\xaeteam\"}",
        }) ++ @import("fuzz_corpus").kept_team_file.*),
    });
}

test "every saved input of the kept_team_file fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").kept_team_file, max_kept_team_file_bytes);
}

/// Writes the old one-login record, as old fx reads it.
pub fn stringify(alloc: Allocator, session: Session) ![]u8 {
    return stringifyVersion(alloc, session, schema_version);
}

/// Writes one credential of the login store, as `parseCredential` reads it.
fn stringifyCredential(alloc: Allocator, session: Session) ![]u8 {
    return stringifyVersion(alloc, session, entry_schema_version);
}

fn stringifyVersion(alloc: Allocator, session: Session, version: i64) Allocator.Error![]u8 {
    return writeVersion(alloc, session, version) catch |err| switch (err) {
        // The allocating writer fails only when its allocation does.
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
    };
}

fn writeVersion(alloc: Allocator, session: Session, version: i64) ![]u8 {
    var wiping: secret.Wiping = .init(alloc);
    var out: std.Io.Writer.Allocating = .init(wiping.allocator());
    errdefer out.deinit();
    const writer = &out.writer;
    try writer.print("{{\"version\":{d}", .{version});
    try writeField(writer, "issuer", session.issuer);
    try writeField(writer, "client_id", session.client_id);
    try writeField(writer, "access_token", session.access_token);
    try writeField(writer, "refresh_token", session.refresh_token);
    try writer.print(",\"expires_at_ms\":{d}", .{session.expires_at_ms});
    try writeField(writer, "scope", session.scope);
    try writeField(writer, "token_type", session.token_type);
    if (session.team_slug) |value| try writeField(writer, "team_slug", value);
    if (session.team_id) |value| try writeField(writer, "team_id", value);
    // The old record never holds `account_id`, which old fx would not read;
    // the account fx checked goes in its own field, which old fx ignores.
    if (version != schema_version) if (session.account_id) |value| try writeField(writer, "account_id", value);
    if (version == schema_version) if (session.fx_account) |value| try writeField(writer, old_account_field, value);
    try writer.writeAll("}\n");
    return out.toOwnedSlice();
}

fn writeField(writer: *std.Io.Writer, name: []const u8, value: []const u8) !void {
    try writer.writeAll(",");
    try text_utils.writeJsonCompact(name, writer);
    try writer.writeAll(":");
    try text_utils.writeJsonCompact(value, writer);
}

/// Checks that serialized bytes fit `max_auth_file_bytes` and round-trip
/// through `parseVersion` in wiped memory before persisting them.
fn validateSerializedSession(alloc: Allocator, text: []const u8, expected_version: i64) !void {
    if (text.len > max_auth_file_bytes) return error.InvalidAuthSession;
    var wiping: secret.Wiping = .init(alloc);
    var round_trip = parseVersion(wiping.allocator(), text, expected_version) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidAuthSession,
    };
    round_trip.deinit(wiping.allocator());
}

fn dupeStringAllowEmpty(alloc: Allocator, object: std.json.ObjectMap, key: []const u8) ![]u8 {
    const value = object.get(key) orelse return error.InvalidAuthSession;
    if (value != .string) return error.InvalidAuthSession;
    return alloc.dupe(u8, value.string);
}

fn dupeRequiredString(alloc: Allocator, object: std.json.ObjectMap, key: []const u8) ![]u8 {
    return alloc.dupe(u8, try requiredString(object, key));
}

fn requiredString(object: std.json.ObjectMap, key: []const u8) ![]const u8 {
    const value = object.get(key) orelse return error.InvalidAuthSession;
    if (value != .string or value.string.len == 0) return error.InvalidAuthSession;
    return value.string;
}

fn dupeOptionalString(alloc: Allocator, object: std.json.ObjectMap, key: []const u8) !?[]u8 {
    const value = object.get(key) orelse return null;
    if (value == .null) return null;
    if (value != .string or value.string.len == 0) return error.InvalidAuthSession;
    return try alloc.dupe(u8, value.string);
}

fn requiredInteger(object: std.json.ObjectMap, key: []const u8) !i64 {
    const value = object.get(key) orelse return error.InvalidAuthSession;
    if (value != .integer) return error.InvalidAuthSession;
    return value.integer;
}

const test_session_json = "{\"version\":1,\"issuer\":\"https://vercel.com\",\"client_id\":\"client\",\"access_token\":\"access\",\"refresh_token\":\"refresh\",\"expires_at_ms\":1,\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\",\"team_slug\":\"team-slug\",\"team_id\":\"team-id\"}";

const HostStoreTestState = struct {
    record: ?[]const u8 = test_session_json,
    revision: []const u8 = "7",
    next_revision: []const u8 = "8",
    force_conflict: bool = false,
    commit_count: usize = 0,
    remove_count: usize = 0,
    expected_revision_matched: bool = false,
    committed_format_matched: bool = false,

    fn provider(self: *@This()) js_host_auth.SessionStore {
        return .{
            .context = self,
            .load_fn = HostStoreTestState.load,
            .commit_fn = HostStoreTestState.commit,
            .remove_fn = HostStoreTestState.remove,
        };
    }

    fn load(raw: ?*anyopaque, alloc: Allocator) !?js_host_auth.StoredSession {
        const self = state(raw);
        const record = self.record orelse return null;
        const bytes = try alloc.dupe(u8, record);
        errdefer secret.zeroAndFree(alloc, bytes);
        return .{
            .bytes = bytes,
            .revision = try alloc.dupe(u8, self.revision),
        };
    }

    fn commit(
        raw: ?*anyopaque,
        alloc: Allocator,
        bytes: []const u8,
        expected_revision: ?[]const u8,
    ) ![]u8 {
        const self = state(raw);
        self.commit_count += 1;
        self.expected_revision_matched = expected_revision != null and
            std.mem.eql(u8, expected_revision.?, self.revision);
        self.committed_format_matched = std.mem.eql(u8, bytes, test_session_json ++ "\n");
        if (self.force_conflict) return error.OAuthSessionRevisionConflict;
        self.revision = self.next_revision;
        return alloc.dupe(u8, self.revision);
    }

    fn remove(raw: ?*anyopaque, expected_revision: ?[]const u8) !js_host_auth.RemoveOutcome {
        const self = state(raw);
        self.remove_count += 1;
        self.expected_revision_matched = expected_revision != null and
            std.mem.eql(u8, expected_revision.?, self.revision);
        if (self.force_conflict) return error.OAuthSessionRevisionConflict;
        if (self.record == null) return .missing;
        self.record = null;
        return .deleted;
    }

    fn state(raw: ?*anyopaque) *@This() {
        return @ptrCast(@alignCast(raw.?));
    }
};

fn check_parse_allocation_failures(alloc: Allocator) !void {
    var session = try parse(alloc, test_session_json);
    defer session.deinit(alloc);
}

fn check_load_allocation_failures(alloc: Allocator, dir: *std.Io.Dir) !void {
    var session = (try loadFromDir(alloc, dir)) orelse return error.TestUnexpectedMissingSession;
    defer session.deinit(alloc);
}

test "oauth session stringifies and parses" {
    var session = Session{
        .issuer = try std.testing.allocator.dupe(u8, issuer),
        .client_id = try std.testing.allocator.dupe(u8, "client"),
        .access_token = try std.testing.allocator.dupe(u8, "access"),
        .refresh_token = try std.testing.allocator.dupe(u8, "refresh"),
        .expires_at_ms = 1234,
        .scope = try std.testing.allocator.dupe(u8, "openid offline_access"),
        .token_type = try std.testing.allocator.dupe(u8, "Bearer"),
        .team_slug = try std.testing.allocator.dupe(u8, "vercel-labs"),
        .team_id = try std.testing.allocator.dupe(u8, "team_123"),
    };
    defer session.deinit(std.testing.allocator);

    const text = try stringify(std.testing.allocator, session);
    defer secret.zeroAndFree(std.testing.allocator, text);
    var parsed = try parse(std.testing.allocator, text);
    defer parsed.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(issuer, parsed.issuer);
    try std.testing.expectEqualStrings("client", parsed.client_id);
    try std.testing.expectEqualStrings("access", parsed.access_token);
    try std.testing.expectEqualStrings("vercel-labs", parsed.team_slug.?);
    try std.testing.expectEqualStrings("team_123", parsed.team_id.?);
}

test "OAuth storage backend selection is platform scoped and explicitly disableable" {
    try std.testing.expectEqual(StorageBackend.macos_keychain, selectStorageBackend(.macos, null));
    try std.testing.expectEqual(StorageBackend.macos_keychain, selectStorageBackend(.macos, "0"));
    try std.testing.expectEqual(StorageBackend.profile_file, selectStorageBackend(.macos, "1"));
    try std.testing.expectEqual(StorageBackend.profile_file, selectStorageBackend(.macos, "true"));
    try std.testing.expectEqual(StorageBackend.profile_file, selectStorageBackend(.linux, null));
    try std.testing.expectEqual(StorageBackend.profile_file, selectStorageBackend(.windows, null));
}

test "OAuth test builds use profile file storage" {
    try std.testing.expectEqual(StorageBackend.profile_file, storageBackend());
}

test "OAuth source resolution covers every file and Keychain state" {
    const cases = [_]struct {
        file: FileState,
        keychain: KeychainState,
        expected: Resolution,
    }{
        .{ .file = .absent, .keychain = .absent, .expected = .missing },
        .{ .file = .absent, .keychain = .valid, .expected = .keychain },
        .{ .file = .absent, .keychain = .invalid, .expected = .storage_error },
        .{ .file = .absent, .keychain = .unavailable, .expected = .storage_error },
        .{ .file = .valid, .keychain = .absent, .expected = .file_migrate },
        .{ .file = .valid, .keychain = .valid, .expected = .file_migrate },
        .{ .file = .valid, .keychain = .invalid, .expected = .file_migrate },
        .{ .file = .valid, .keychain = .unavailable, .expected = .file_defer_migration },
        .{ .file = .unusable, .keychain = .valid, .expected = .keychain },
        .{ .file = .unusable, .keychain = .absent, .expected = .storage_error },
        .{ .file = .unusable, .keychain = .invalid, .expected = .storage_error },
        .{ .file = .unusable, .keychain = .unavailable, .expected = .storage_error },
    };

    for (cases) |case| {
        try std.testing.expectEqual(case.expected, selectResolution(case.file, case.keychain));
    }
}

const alternate_test_session_json = "{\"version\":1,\"issuer\":\"https://vercel.com\",\"client_id\":\"client\",\"access_token\":\"keychain-access\",\"refresh_token\":\"keychain-refresh\",\"expires_at_ms\":2,\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\"}";

/// Tests only: a saved fx login that `FakeOAuthKeychain` can hold, for the
/// token `keychain-access` and the team `team_fixture`, which does not
/// expire before 2100.
pub const test_keychain_login_json = "{\"version\":1,\"issuer\":\"https://vercel.com\",\"client_id\":\"client\"," ++
    "\"access_token\":\"keychain-access\",\"refresh_token\":\"refresh\",\"expires_at_ms\":4102444800000," ++
    "\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\",\"team_id\":\"team_fixture\"}";

/// Tests only: whether a test put `FakeOAuthKeychain` in place of the macOS
/// Keychain.
pub fn testKeychainInstalled() bool {
    comptime std.debug.assert(builtin.is_test);
    return test_keychain != null;
}

/// An in-memory Keychain for tests, which counts the calls that reach it.
pub const FakeOAuthKeychain = struct {
    alloc: Allocator,
    /// The old one-login item.
    value: ?[]u8 = null,
    /// The login store's credential items, one per credential id.
    entries: std.ArrayList(struct { key: []u8, value: []u8 }) = .empty,
    load_calls: usize = 0,
    store_calls: usize = 0,
    delete_calls: usize = 0,
    fail_store: bool = false,
    fail_delete: bool = false,
    unavailable: bool = false,
    /// The error each load gives, as from an item the Keychain holds but
    /// does not hand over.
    fail_load: ?native_keychain.Error = null,
    /// The error each presence check gives, as on a Keychain timeout or read error.
    fail_presence: ?native_keychain.Error = null,
    /// Each load waits for `release`, as a slow Keychain helper does, for
    /// `hold_limit_ms` at most. Atomic: a test turns it off while a load
    /// that read it on another thread still waits.
    hold_loads: std.atomic.Value(bool) = .init(false),
    released: std.Io.Event = .unset,
    load_started: std.Io.Event = .unset,
    /// Set when a load gave up waiting before the test released it.
    timed_out: std.atomic.Value(bool) = .init(false),

    /// Long enough that no load outwaits a test that releases it.
    pub const hold_limit_ms: i64 = 5_000;

    pub fn release(self: *FakeOAuthKeychain) void {
        self.released.set(io_mod.getIo());
    }

    /// Waits until a load reached this Keychain, for `hold_limit_ms` at most.
    pub fn awaitLoadStarted(self: *FakeOAuthKeychain) error{LoadNeverStarted}!void {
        self.load_started.waitTimeout(io_mod.getIo(), holdTimeout()) catch return error.LoadNeverStarted;
    }

    fn holdTimeout() std.Io.Timeout {
        return .{ .duration = .{ .raw = .fromMilliseconds(hold_limit_ms), .clock = .awake } };
    }

    pub fn deinit(self: *FakeOAuthKeychain) void {
        if (self.value) |value| secret.zeroAndFree(self.alloc, value);
        for (self.entries.items) |item| {
            self.alloc.free(item.key);
            secret.zeroAndFree(self.alloc, item.value);
        }
        self.entries.deinit(self.alloc);
        self.* = undefined;
    }

    /// Removes every item, the old one and the login store's, as a Keychain
    /// that holds no login.
    pub fn forgetAll(self: *FakeOAuthKeychain) void {
        if (self.value) |value| secret.zeroAndFree(self.alloc, value);
        self.value = null;
        for (self.entries.items) |item| {
            self.alloc.free(item.key);
            secret.zeroAndFree(self.alloc, item.value);
        }
        self.entries.clearRetainingCapacity();
    }

    /// Puts this Keychain in place of the macOS Keychain for every fx login
    /// read and write until `uninstall`, the old one-login item and the login
    /// store's items alike; `self` must stay in place until then.
    pub fn install(self: *FakeOAuthKeychain) void {
        comptime std.debug.assert(builtin.is_test);
        test_keychain = self.backend();
        test_credential_keychain = self.entryBackend();
    }

    pub fn uninstall() void {
        test_keychain = null;
        test_credential_keychain = null;
    }

    /// The login store credential item `key`, or null. Borrowed until the next write.
    pub fn entry(self: *const FakeOAuthKeychain, key: []const u8) ?[]const u8 {
        for (self.entries.items) |item| if (std.mem.eql(u8, item.key, key)) return item.value;
        return null;
    }

    fn entryBackend(self: *FakeOAuthKeychain) CredentialKeychain {
        return .{
            .context = self,
            .load_fn = entryLoadCallback,
            .store_fn = entryStoreCallback,
            .delete_fn = entryDeleteCallback,
            .presence_fn = entryPresenceCallback,
        };
    }

    fn entryLoadCallback(raw: ?*anyopaque, alloc: Allocator, key: []const u8) KeychainError!?[]u8 {
        const self: *FakeOAuthKeychain = @ptrCast(@alignCast(raw.?));
        // A read of the login store is a Keychain read as much as one of
        // the old item: tests count both.
        self.load_calls += 1;
        self.load_started.set(io_mod.getIo());
        if (self.hold_loads.load(.acquire)) self.released.waitTimeout(io_mod.getIo(), holdTimeout()) catch {
            self.timed_out.store(true, .release);
        };
        if (self.unavailable) return error.KeychainReadFailed;
        if (self.fail_load) |err| return err;
        const value = self.entry(key) orelse return null;
        if (value.len == 0) return null;
        return try alloc.dupe(u8, value);
    }

    fn entryStoreCallback(raw: ?*anyopaque, key: []const u8, value: []const u8) KeychainError!void {
        const self: *FakeOAuthKeychain = @ptrCast(@alignCast(raw.?));
        if (self.fail_store) return error.KeychainWriteFailed;
        const replacement = try self.alloc.dupe(u8, value);
        errdefer secret.zeroAndFree(self.alloc, replacement);
        for (self.entries.items) |*item| if (std.mem.eql(u8, item.key, key)) {
            secret.zeroAndFree(self.alloc, item.value);
            item.value = replacement;
            return;
        };
        const owned_key = try self.alloc.dupe(u8, key);
        errdefer self.alloc.free(owned_key);
        try self.entries.append(self.alloc, .{ .key = owned_key, .value = replacement });
    }

    fn entryDeleteCallback(raw: ?*anyopaque, _: Allocator, key: []const u8) KeychainError!bool {
        const self: *FakeOAuthKeychain = @ptrCast(@alignCast(raw.?));
        if (self.fail_delete) return error.KeychainDeleteFailed;
        for (self.entries.items, 0..) |item, position| if (std.mem.eql(u8, item.key, key)) {
            self.alloc.free(item.key);
            secret.zeroAndFree(self.alloc, item.value);
            _ = self.entries.orderedRemove(position);
            return true;
        };
        return false;
    }

    fn entryPresenceCallback(raw: ?*anyopaque, key: []const u8) native_keychain.Error!host_contract.SecretStorePresence {
        const self: *FakeOAuthKeychain = @ptrCast(@alignCast(raw.?));
        if (self.fail_presence) |err| return err;
        if (self.unavailable) return .unavailable;
        return if (self.entry(key) != null) .present else .missing;
    }

    fn backend(self: *FakeOAuthKeychain) KeychainBackend {
        return .{
            .context = self,
            .load_fn = loadCallback,
            .store_fn = storeCallback,
            .delete_fn = deleteCallback,
            .presence_fn = presenceCallback,
        };
    }

    fn presenceCallback(raw: ?*anyopaque) native_keychain.Error!host_contract.SecretStorePresence {
        const self: *FakeOAuthKeychain = @ptrCast(@alignCast(raw.?));
        if (self.fail_presence) |err| return err;
        if (self.unavailable) return .unavailable;
        return if (self.value != null) .present else .missing;
    }

    fn loadCallback(raw: ?*anyopaque, alloc: Allocator) KeychainError!?[]u8 {
        const self: *FakeOAuthKeychain = @ptrCast(@alignCast(raw.?));
        self.load_calls += 1;
        self.load_started.set(io_mod.getIo());
        if (self.hold_loads.load(.acquire)) self.released.waitTimeout(io_mod.getIo(), holdTimeout()) catch {
            self.timed_out.store(true, .release);
        };
        if (self.fail_load) |err| return err;
        const value = self.value orelse return null;
        // Mirror `native_keychain.loadOAuthSession`, which returns
        // `error.KeychainItemNotFound` when an existing Keychain item is 0 bytes.
        if (value.len == 0) return error.KeychainItemNotFound;
        return try alloc.dupe(u8, value);
    }

    fn storeCallback(raw: ?*anyopaque, value: []const u8) KeychainError!void {
        const self: *FakeOAuthKeychain = @ptrCast(@alignCast(raw.?));
        self.store_calls += 1;
        if (self.fail_store) return error.KeychainWriteFailed;
        const replacement = try self.alloc.dupe(u8, value);
        if (self.value) |previous| secret.zeroAndFree(self.alloc, previous);
        self.value = replacement;
    }

    fn deleteCallback(raw: ?*anyopaque, _: Allocator) KeychainError!bool {
        const self: *FakeOAuthKeychain = @ptrCast(@alignCast(raw.?));
        self.delete_calls += 1;
        if (self.fail_delete) return error.KeychainDeleteFailed;
        const previous = self.value orelse return false;
        secret.zeroAndFree(self.alloc, previous);
        self.value = null;
        return true;
    }
};

/// Tests only: saves `login_json`, the old record's or an entry's JSON, in
/// the login store of the current HOME as the last key, as an earlier fx
/// left it: in `keychain`'s items when there is one, else in the profile
/// file store. It binds no key and counts no Keychain call.
pub fn seedLoginForTest(alloc: Allocator, keychain: ?*FakeOAuthKeychain, login_json: []const u8) !void {
    comptime std.debug.assert(builtin.is_test);
    var session = parse(alloc, login_json) catch try parseCredential(alloc, login_json);
    defer session.deinit(alloc);
    const key = try sessionKey(session);
    const credential = try newCredentialId(session);
    var store = (try LoginStore.open(.create_if_missing)).?;
    defer store.close();
    if (keychain) |fake| {
        var tokens = session;
        tokens.team_id = null;
        tokens.team_slug = null;
        const text = try stringifyCredential(alloc, tokens);
        defer secret.zeroAndFree(alloc, text);
        try FakeOAuthKeychain.entryStoreCallback(fake, credential.slice(), text);
    } else {
        store.backend = .profile_file;
        try store.writeCredentialWithLock(alloc, credential.slice(), session, null, null);
    }
    _ = try store.fileEntry(alloc, key.slice(), entryOf(session, credential.slice()), true, null, null);
}

fn writeTestAuthFile(dir: std.Io.Dir, contents: []const u8) !void {
    var file = try dir.createFile(std.testing.io, auth_file_name, .{
        .truncate = true,
        .permissions = std.Io.File.Permissions.fromMode(0o600),
    });
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, contents);
}

fn testKeychainMutation(dir: std.Io.Dir, keychain: KeychainBackend) !NativeMutation {
    return lockMutationWithBackend(
        .{ .dir = try dir.openDir(std.testing.io, ".", .{ .iterate = true }) },
        0,
        .{},
        .macos_keychain,
        keychain,
    );
}

test "the fx login lock is stamped before each Keychain call made under it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // The Keychain, recording the lock's stamp as each call finds it. Each
    // call takes 3 ms, so a stamp written before the next one shows.
    const Probe = struct {
        fake: FakeOAuthKeychain,
        dir: std.Io.Dir,
        stamps: std.ArrayList(i64) = .empty,

        fn backend(self: *@This()) KeychainBackend {
            return .{ .context = self, .load_fn = probeLoad, .store_fn = probeStore, .delete_fn = probeDelete, .presence_fn = probePresence };
        }

        fn record(self: *@This()) void {
            var dir: io_mod.VerifiedDir = .{ .dir = self.dir };
            const stamp = leased_lock.readStamp(&dir, mutation_lock_file_name) orelse return;
            self.stamps.append(std.testing.allocator, stamp) catch return;
            io_mod.sleep(3 * std.time.ns_per_ms);
        }

        fn probeLoad(raw: ?*anyopaque, a: Allocator) KeychainError!?[]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.record();
            return FakeOAuthKeychain.loadCallback(&self.fake, a);
        }

        fn probeStore(raw: ?*anyopaque, value: []const u8) KeychainError!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.record();
            return FakeOAuthKeychain.storeCallback(&self.fake, value);
        }

        fn probeDelete(raw: ?*anyopaque, a: Allocator) KeychainError!bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.record();
            return FakeOAuthKeychain.deleteCallback(&self.fake, a);
        }

        fn probePresence(raw: ?*anyopaque) native_keychain.Error!host_contract.SecretStorePresence {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return FakeOAuthKeychain.presenceCallback(&self.fake);
        }
    };
    var probe: Probe = .{ .fake = .{ .alloc = alloc }, .dir = tmp.dir };
    defer probe.fake.deinit();
    defer probe.stamps.deinit(alloc);

    var mutation = try testKeychainMutation(tmp.dir, probe.backend());
    defer mutation.deinit();
    const taken = mutation.stamp_ms;
    var session = try parse(alloc, test_session_json);
    defer session.deinit(alloc);
    // A save writes the login, then reads it back: two calls, two stamps.
    try mutation.save(alloc, session);
    try std.testing.expectEqual(@as(usize, 2), probe.stamps.items.len);
    try std.testing.expect(probe.stamps.items[0] >= taken);
    try std.testing.expect(probe.stamps.items[1] > probe.stamps.items[0]);
    try std.testing.expectEqual(probe.stamps.items[1], mutation.stamp_ms);
}

test "OAuth migration keeps a valid file authoritative until verified cleanup" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestAuthFile(tmp.dir, test_session_json);

    var fake = FakeOAuthKeychain{
        .alloc = alloc,
        .value = try alloc.dupe(u8, alternate_test_session_json),
    };
    defer fake.deinit();
    var mutation = try testKeychainMutation(tmp.dir, fake.backend());
    defer mutation.deinit();

    var loaded = (try mutation.load(alloc)).?;
    defer loaded.deinit(alloc);
    try std.testing.expectEqualStrings("access", loaded.access_token);
    try std.testing.expectEqual(@as(usize, 1), fake.store_calls);
    try std.testing.expectEqual(Authority.keychain, mutation.authority);
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(std.testing.io, auth_file_name, .{}),
    );

    var persisted = try parse(alloc, fake.value.?);
    defer persisted.deinit(alloc);
    try std.testing.expectEqualStrings("access", persisted.access_token);

    secret.zeroAndFree(alloc, loaded.access_token);
    loaded.access_token = try alloc.dupe(u8, "keychain-only-update");
    try mutation.save(alloc, loaded);
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(std.testing.io, auth_file_name, .{}),
    );
    var updated = try parse(alloc, fake.value.?);
    defer updated.deinit(alloc);
    try std.testing.expectEqualStrings("keychain-only-update", updated.access_token);
}

test "a Keychain login read never waits for another process's fx login lock and migrates once the lock is free" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestAuthFile(tmp.dir, test_session_json);
    var fake = FakeOAuthKeychain{ .alloc = alloc };
    defer fake.deinit();

    // Another fx process holds the lock, as through a refresh's token request.
    var holder = try testKeychainMutation(tmp.dir, fake.backend());
    const started = io_mod.milliTimestamp();
    var busy = (try loadKeychainProfile(alloc, .{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) }, fake.backend())).?;
    defer busy.deinit(alloc);
    try std.testing.expect(io_mod.milliTimestamp() - started < 1_000);
    try std.testing.expectEqualStrings("access", busy.access_token);
    // Without the lock the file is read as it is: it does not migrate.
    try std.testing.expectEqual(@as(usize, 0), fake.store_calls);
    _ = try tmp.dir.statFile(std.testing.io, auth_file_name, .{});
    holder.deinit();

    var free = (try loadKeychainProfile(alloc, .{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) }, fake.backend())).?;
    defer free.deinit(alloc);
    try std.testing.expectEqualStrings("access", free.access_token);
    try std.testing.expectEqual(@as(usize, 1), fake.store_calls);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, auth_file_name, .{}));
}

test "a Keychain login read while another process holds the fx login lock returns the Keychain login" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fake = FakeOAuthKeychain{ .alloc = alloc, .value = try alloc.dupe(u8, alternate_test_session_json) };
    defer fake.deinit();
    var holder = try testKeychainMutation(tmp.dir, fake.backend());
    defer holder.deinit();

    var loaded = (try loadKeychainProfile(alloc, .{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) }, fake.backend())).?;
    defer loaded.deinit(alloc);
    var expected = try parse(alloc, alternate_test_session_json);
    defer expected.deinit(alloc);
    try std.testing.expectEqualStrings(expected.access_token, loaded.access_token);
    try std.testing.expectEqual(@as(usize, 0), fake.store_calls);
}

test "new OAuth login replaces an existing file before deferred migration" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestAuthFile(tmp.dir, test_session_json);

    var fake = FakeOAuthKeychain{ .alloc = alloc, .fail_store = true };
    defer fake.deinit();
    var mutation = try testKeychainMutation(tmp.dir, fake.backend());
    defer mutation.deinit();
    var replacement = try parse(alloc, alternate_test_session_json);
    defer replacement.deinit(alloc);

    try mutation.save(alloc, replacement);
    var persisted = (try loadFromDir(alloc, &tmp.dir)).?;
    defer persisted.deinit(alloc);
    try std.testing.expectEqualStrings("keychain-access", persisted.access_token);
    try std.testing.expectEqual(Authority.profile_file, mutation.authority);
}

test "OAuth migration preserves and updates the file when Keychain publication fails" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestAuthFile(tmp.dir, test_session_json);

    var fake = FakeOAuthKeychain{ .alloc = alloc, .fail_store = true };
    defer fake.deinit();
    var mutation = try testKeychainMutation(tmp.dir, fake.backend());
    defer mutation.deinit();

    var loaded = (try mutation.load(alloc)).?;
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(Authority.profile_file, mutation.authority);
    secret.zeroAndFree(alloc, loaded.access_token);
    loaded.access_token = try alloc.dupe(u8, "updated-access");
    try mutation.save(alloc, loaded);

    var persisted = (try loadFromDir(alloc, &tmp.dir)).?;
    defer persisted.deinit(alloc);
    try std.testing.expectEqualStrings("updated-access", persisted.access_token);
    try std.testing.expectEqual(@as(usize, 2), fake.store_calls);
}

test "OAuth refresh preflight honors file authority after Keychain migration fails" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestAuthFile(tmp.dir, test_session_json);
    var file = try tmp.dir.openFile(std.testing.io, auth_file_name, .{});
    defer file.close(std.testing.io);
    try file.setPermissions(std.testing.io, std.Io.File.Permissions.fromMode(0o400));
    defer file.setPermissions(std.testing.io, std.Io.File.Permissions.fromMode(0o600)) catch {};
    var fake = FakeOAuthKeychain{ .alloc = alloc, .fail_store = true };
    defer fake.deinit();
    var mutation = try testKeychainMutation(tmp.dir, fake.backend());
    defer mutation.deinit();
    var loaded = (try mutation.load(alloc)).?;
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(Authority.profile_file, mutation.authority);
    try std.testing.expectError(error.CredentialStorageUnavailable, mutation.requireWritable());
}

test "OAuth sign-in requires Keychain availability only when Keychain is the destination" {
    var fake = FakeOAuthKeychain{ .alloc = std.testing.allocator, .unavailable = true };
    defer fake.deinit();
    try std.testing.expectError(error.CredentialStorageUnavailable, requireSignInDestination(.macos_keychain, false, fake.backend()));
    try requireSignInDestination(.macos_keychain, true, fake.backend());
    try requireSignInDestination(.profile_file, false, fake.backend());
    fake.unavailable = false;
    try requireSignInDestination(.macos_keychain, false, fake.backend());
}

test "OAuth resolver reports an unusable file when no Keychain credential exists" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestAuthFile(tmp.dir, "not-json");
    var fake = FakeOAuthKeychain{ .alloc = alloc };
    defer fake.deinit();
    var mutation = try testKeychainMutation(tmp.dir, fake.backend());
    defer mutation.deinit();
    try std.testing.expectError(error.InvalidOAuthStorageState, mutation.load(alloc));
}

test "OAuth resolver uses valid Keychain state without deleting an unusable file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestAuthFile(tmp.dir, "not-json");

    var fake = FakeOAuthKeychain{
        .alloc = alloc,
        .value = try alloc.dupe(u8, alternate_test_session_json),
    };
    defer fake.deinit();
    var mutation = try testKeychainMutation(tmp.dir, fake.backend());
    defer mutation.deinit();

    var loaded = (try mutation.load(alloc)).?;
    defer loaded.deinit(alloc);
    try std.testing.expectEqualStrings("keychain-access", loaded.access_token);
    _ = try tmp.dir.statFile(std.testing.io, auth_file_name, .{});
}

test "OAuth resolver reports invalid Keychain state when no valid file exists" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fake = FakeOAuthKeychain{
        .alloc = alloc,
        .value = try alloc.dupe(u8, "not-json"),
    };
    defer fake.deinit();
    var mutation = try testKeychainMutation(tmp.dir, fake.backend());
    defer mutation.deinit();

    try std.testing.expectError(error.InvalidOAuthKeychainSession, mutation.load(alloc));
}

test "OAuth logout deletion attempts Keychain and file cleanup independently" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestAuthFile(tmp.dir, test_session_json);
    var fake = FakeOAuthKeychain{
        .alloc = alloc,
        .value = try alloc.dupe(u8, alternate_test_session_json),
        .fail_delete = true,
    };
    defer fake.deinit();
    var mutation = try testKeychainMutation(tmp.dir, fake.backend());
    defer mutation.deinit();

    const result = try mutation.delete(alloc);
    try std.testing.expect(result.session_deleted);
    try std.testing.expect(result.local_cleanup_failed);
    try std.testing.expectEqual(@as(usize, 1), fake.delete_calls);
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(std.testing.io, auth_file_name, .{}),
    );
}

test "JS host OAuth session load commit and remove preserve the native format and revision" {
    var state: HostStoreTestState = .{};
    var loaded = (try loadFromHost(std.testing.allocator, state.provider())).?;
    defer loaded.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("access", loaded.access_token);

    var mutation = HostMutation.init(state.provider());
    defer mutation.deinit();
    var current = (try mutation.load(std.testing.allocator)).?;
    defer current.deinit(std.testing.allocator);
    try mutation.save(std.testing.allocator, current);
    try std.testing.expectEqual(@as(usize, 1), state.commit_count);
    try std.testing.expect(state.expected_revision_matched);
    try std.testing.expect(state.committed_format_matched);

    const deleted = try mutation.delete(std.testing.allocator);
    try std.testing.expect(deleted.session_deleted);
    try std.testing.expect(!deleted.local_cleanup_failed);
    try std.testing.expectEqual(@as(usize, 1), state.remove_count);
    try std.testing.expect(state.expected_revision_matched);
}

test "JS host OAuth session revision conflict does not take session ownership" {
    var state = HostStoreTestState{ .force_conflict = true };
    var mutation = HostMutation.init(state.provider());
    defer mutation.deinit();
    var current = (try mutation.load(std.testing.allocator)).?;
    defer current.deinit(std.testing.allocator);
    const access_token = current.access_token.ptr;

    try std.testing.expectError(
        error.OAuthSessionRevisionConflict,
        mutation.save(std.testing.allocator, current),
    );
    try std.testing.expectEqual(access_token, current.access_token.ptr);
    try std.testing.expectEqualStrings("access", current.access_token);
    try std.testing.expectEqual(@as(usize, 1), state.commit_count);
}

test "oauth session parse cleans up allocation failures" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, check_parse_allocation_failures, .{});
}

test "oauth session parse rejects non-object JSON" {
    try std.testing.expectError(error.InvalidAuthSession, parse(std.testing.allocator, "[]"));
}

test "oauth session loading propagates allocation failures" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var file = try tmp.dir.createFile(std.testing.io, auth_file_name, .{
        .permissions = std.Io.File.Permissions.fromMode(0o600),
    });
    try file.writeStreamingAll(
        std.testing.io,
        test_session_json,
    );
    file.close(std.testing.io);

    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        check_load_allocation_failures,
        .{&tmp.dir},
    );
}

test "OAuth mutation loads report auth file open failures" {
    if (comptime @import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.symLink(std.testing.io, "missing-auth-target", auth_file_name, .{ .is_directory = false });

    try std.testing.expectError(
        error.CredentialStorageUnavailable,
        loadFromDir(std.testing.allocator, &tmp.dir),
    );
}

test "OAuth mutation distinguishes an invalid session from an absent session" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, auth_file_name, .{
        .permissions = std.Io.File.Permissions.fromMode(0o600),
    });
    try file.writeStreamingAll(std.testing.io, "{\"version\":2}\n");
    file.close(std.testing.io);

    try std.testing.expectError(
        error.InvalidAuthSession,
        loadFromDir(std.testing.allocator, &tmp.dir),
    );
}

test "oauth session rejects invalid saved issuers" {
    try std.testing.expectError(
        error.InvalidAuthSession,
        parse(
            std.testing.allocator,
            "{\"version\":1,\"issuer\":\"https://example.com\",\"client_id\":\"client\",\"access_token\":\"access\",\"refresh_token\":\"refresh\",\"expires_at_ms\":1234,\"scope\":\"openid\",\"token_type\":\"Bearer\"}",
        ),
    );
}

test "oauth session treats near-expiry as expired" {
    var session = Session{
        .issuer = try std.testing.allocator.dupe(u8, issuer),
        .client_id = try std.testing.allocator.dupe(u8, "client"),
        .access_token = try std.testing.allocator.dupe(u8, "access"),
        .refresh_token = try std.testing.allocator.dupe(u8, "refresh"),
        .expires_at_ms = 100_000,
        .scope = try std.testing.allocator.dupe(u8, "openid"),
        .token_type = try std.testing.allocator.dupe(u8, "Bearer"),
    };
    defer session.deinit(std.testing.allocator);
    try std.testing.expect(session.expired(50_000));
    try std.testing.expect(!session.expired(1));
    try std.testing.expect(session.expired(std.math.maxInt(i64)));
}

const DeleteSyncProbe = struct {
    sync_count: usize = 0,
    fail: bool = false,

    fn syncDir(raw_ctx: ?*anyopaque, _: std.Io.Dir) anyerror!void {
        const self: *DeleteSyncProbe = @ptrCast(@alignCast(raw_ctx.?));
        self.sync_count += 1;
        if (self.fail) return error.InjectedSyncFailure;
    }
};

test "OAuth session deletion reports deleted and missing files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var file = try tmp.dir.createFile(std.testing.io, auth_file_name, .{});
    file.close(std.testing.io);

    var probe: DeleteSyncProbe = .{};
    const ops = io_mod.DurableOps{
        .ctx = &probe,
        .sync_dir = DeleteSyncProbe.syncDir,
    };
    const deleted = try deleteAuthFile(&tmp.dir, ops);
    try std.testing.expectEqual(DeleteOutcome.deleted, deleted);
    try std.testing.expectEqual(@as(usize, 1), probe.sync_count);
    const missing = try deleteAuthFile(&tmp.dir, ops);
    try std.testing.expectEqual(DeleteOutcome.missing, missing);
    try std.testing.expectEqual(@as(usize, 1), probe.sync_count);
}

test "OAuth session deletion reports directory sync failure after unlink" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var file = try tmp.dir.createFile(std.testing.io, auth_file_name, .{});
    file.close(std.testing.io);

    var probe = DeleteSyncProbe{ .fail = true };
    const ops = io_mod.DurableOps{
        .ctx = &probe,
        .sync_dir = DeleteSyncProbe.syncDir,
    };
    const outcome = try deleteAuthFile(&tmp.dir, ops);
    try std.testing.expectEqual(DeleteOutcome.deleted_not_durable, outcome);
    try std.testing.expectEqual(@as(usize, 1), probe.sync_count);
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(std.testing.io, auth_file_name, .{}),
    );

    probe.fail = false;
    const missing = try deleteAuthFile(&tmp.dir, ops);
    try std.testing.expectEqual(DeleteOutcome.missing, missing);
    try std.testing.expectEqual(@as(usize, 1), probe.sync_count);
}

test "OAuth session mutation lock serializes independent handles" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var first = try lockMutationWithBackend(
        .{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) },
        0,
        .{},
        storageBackend(),
        keychainBackend(),
    );
    defer first.deinit();

    try std.testing.expectError(
        error.LockBusy,
        lockMutationWithBackend(
            .{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) },
            0,
            .{},
            storageBackend(),
            keychainBackend(),
        ),
    );
}

test "the fx login lock records each wait it makes, and none for a lock it only tries" {
    sign_in_trace.reset();
    defer sign_in_trace.reset();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // A lock fx only tries (wait 0) is no wait: taken or busy, it records nothing.
    var held = try lockMutationWithBackend(.{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) }, 0, .{}, storageBackend(), keychainBackend());
    try std.testing.expectError(
        error.LockBusy,
        lockMutationWithBackend(.{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) }, 0, .{}, storageBackend(), keychainBackend()),
    );
    var events: [sign_in_trace.ring_capacity]sign_in_trace.Event = undefined;
    try std.testing.expectEqual(@as(usize, 0), sign_in_trace.snapshot(&events));

    // A wait that runs out while another holds the lock gives up.
    try std.testing.expectError(
        error.LockBusy,
        lockMutationWithBackend(.{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) }, 50, .{}, storageBackend(), keychainBackend()),
    );
    held.deinit();

    // A free lock is taken; any other lock error is recorded by name.
    var taken = try lockMutationWithBackend(.{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) }, 50, .{}, storageBackend(), keychainBackend());
    taken.deinit();
    const Denied = struct {
        fn tryLock(_: ?*anyopaque, _: std.Io.File) anyerror!bool {
            return error.AccessDenied;
        }
    };
    // The caller sees a storage failure; the record keeps the lock's own error.
    try std.testing.expectError(
        error.CredentialStorageUnavailable,
        lockMutationWithBackend(.{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) }, 50, .{ .try_lock = Denied.tryLock }, storageBackend(), keychainBackend()),
    );

    try std.testing.expectEqual(@as(usize, 3), sign_in_trace.snapshot(&events));
    try std.testing.expect(events[0].failed);
    try std.testing.expect(std.mem.startsWith(u8, events[0].detail(), "outcome=given_up waited_ms="));
    try std.testing.expect(std.mem.endsWith(u8, events[0].detail(), " limit_ms=50"));
    try std.testing.expect(!events[1].failed);
    try std.testing.expect(std.mem.startsWith(u8, events[1].detail(), "outcome=taken waited_ms="));
    try std.testing.expect(events[2].failed);
    try std.testing.expect(std.mem.startsWith(u8, events[2].detail(), "outcome=AccessDenied waited_ms="));
    for (events[0..3]) |*event| try std.testing.expectEqualStrings("lock_wait", event.name());
}

test "oauth E2E issuer override accepts loopback HTTP only" {
    try std.testing.expectEqualStrings(
        "http://127.0.0.1:43123",
        try selectIssuerUrl("http://127.0.0.1:43123"),
    );
    try std.testing.expectEqualStrings(
        "http://localhost:43123",
        try selectIssuerUrl("http://localhost:43123"),
    );
    try std.testing.expectError(
        error.InvalidE2EOAuthIssuer,
        selectIssuerUrl("https://example.com"),
    );
    try std.testing.expectError(
        error.InvalidE2EOAuthIssuer,
        selectIssuerUrl("http://127.0.0.1:43123@evil.example"),
    );
    try validateE2EEndpoint(
        "http://127.0.0.1:43123",
        "http://localhost:43123/oauth/token",
    );
    try std.testing.expectError(
        error.InvalidE2EOAuthEndpoint,
        validateE2EEndpoint("http://127.0.0.1:43123", "https://example.com/oauth/token"),
    );
}

test "oauth E2E issuer override refuses a bracketed host with text after it" {
    try std.testing.expectEqualStrings("http://[::1]:43123", try selectIssuerUrl("http://[::1]:43123"));
    for ([_][]const u8{ "http://[::1]evil.test:43123", "http://[::1]x:43123", "http://[]:43123" }) |url| {
        try std.testing.expectError(error.InvalidE2EOAuthIssuer, selectIssuerUrl(url));
    }
    try validateE2EEndpoint("http://127.0.0.1:43123", "http://[::1]:43123/oauth/token");
    try std.testing.expectError(
        error.InvalidE2EOAuthEndpoint,
        validateE2EEndpoint("http://127.0.0.1:43123", "http://[::1]evil.test:43123/oauth/token"),
    );
}

test "oauth E2E endpoint refuses a space or a control byte, which std.http would write into the request line" {
    for ([_][]const u8{
        "http://127.0.0.1:43123/oauth/token\r\nX-Injected: 1",
        "http://127.0.0.1:43123/oauth/to\nken",
        "http://127.0.0.1:43123/oauth/to ken",
        "http://localhost:43123/oauth/to\tken",
        "http://[::1]:43123/oauth/to\x7fken",
    }) |endpoint| {
        validateE2EEndpoint("http://127.0.0.1:43123", endpoint) catch |err| {
            try std.testing.expectEqual(error.InvalidE2EOAuthEndpoint, err);
            continue;
        };
        std.debug.print("endpoint {f}\n", .{std.zig.fmtString(endpoint)});
        return error.TestUnexpectedResult;
    }
    try validateE2EEndpoint("http://127.0.0.1:43123", "http://127.0.0.1:43123/oauth/to%20ken");
}

test "saving and loading an auth session gives back no block that still holds its tokens" {
    // A short token, and one long enough to outgrow a buffer that grows.
    var long: [1200]u8 = @splat('x');
    @memcpy(long[0.."SECRET_MARK".len], "SECRET_MARK");
    for ([_][]const u8{ "SECRET_MARK", &long }) |token| {
        const session: Session = .{
            .issuer = @constCast(issuer),
            .client_id = @constCast("cl_test"),
            .access_token = @constCast(token),
            .refresh_token = @constCast(token),
            .expires_at_ms = 1234,
            .scope = @constCast("openid offline_access"),
            .token_type = @constCast("Bearer"),
        };
        {
            var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
            const alloc = scan.allocator();
            const text = try stringify(alloc, session);
            var loaded = try parse(alloc, text);
            secret.zeroAndFree(alloc, text);
            loaded.deinit(alloc);
            try scan.expectWiped();
        }
        {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const text = try stringify(std.testing.allocator, session);
            defer secret.zeroAndFree(std.testing.allocator, text);
            try writeTestAuthFile(tmp.dir, text);
            var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
            const alloc = scan.allocator();
            var observation = try observeAuthFile(alloc, &tmp.dir);
            try std.testing.expect(observation == .valid);
            observation.deinit(alloc);
            try scan.expectWiped();
        }
    }
}

test "a saved auth session that fails midway gives back no block that still holds its tokens" {
    var long: [1200]u8 = @splat('x');
    @memcpy(long[0.."SECRET_MARK".len], "SECRET_MARK");
    const session: Session = .{
        .issuer = @constCast(issuer),
        .client_id = @constCast("cl_test"),
        .access_token = &long,
        .refresh_token = &long,
        .expires_at_ms = 1234,
        .scope = @constCast("openid offline_access"),
        .token_type = @constCast("Bearer"),
    };
    // Fail each allocation in turn, until one run needs no failed allocation.
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        var failing = std.testing.FailingAllocator.init(scan.allocator(), .{ .fail_index = fail_index });
        const alloc = failing.allocator();
        const text = stringify(alloc, session) catch |err| {
            // The writer reports a failed allocation as a failed write.
            if (err != error.OutOfMemory and err != error.WriteFailed) return err;
            try std.testing.expectEqual(@as(usize, 0), scan.holding);
            continue;
        };
        secret.zeroAndFree(alloc, text);
        try scan.expectWiped();
        break;
    }
    try std.testing.expect(fail_index > 1);
}

// ------------------------------------------------------- login store tests

/// A temporary HOME with the profile file store, for a test of the login
/// store. Its own HOME also starts this process's login key unbound.
const StoreTestHome = struct {
    tmp: std.testing.TmpDir,
    path: []u8,
    env: std.process.Environ.Map,

    fn init(alloc: Allocator) !StoreTestHome {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
        errdefer alloc.free(path);
        var env = std.process.Environ.Map.init(alloc);
        errdefer env.deinit();
        try env.put("HOME", path);
        try env.put("FX_DISABLE_KEYCHAIN", "1");
        return .{ .tmp = tmp, .path = path, .env = env };
    }

    /// Call once the value is in its final place.
    fn install(self: *StoreTestHome) void {
        io_mod.setEnvironMap(&self.env);
    }

    fn deinit(self: *StoreTestHome, alloc: Allocator) void {
        io_mod.resetEnvironForTest();
        self.env.deinit();
        alloc.free(self.path);
        self.tmp.cleanup();
    }

    fn exists(self: *StoreTestHome, sub_path: []const u8) bool {
        _ = self.tmp.dir.statFile(std.testing.io, sub_path, .{}) catch return false;
        return true;
    }
};

fn testLogin(alloc: Allocator, token: []const u8, team_id: ?[]const u8, team_slug: ?[]const u8, account_id: ?[]const u8) !Session {
    var session: Session = .{
        .issuer = try alloc.dupe(u8, issuer),
        .client_id = try alloc.dupe(u8, "client"),
        .access_token = try alloc.dupe(u8, token),
        .refresh_token = try alloc.print("{s}-refresh", .{token}),
        .expires_at_ms = 4_102_444_800_000,
        .scope = try alloc.dupe(u8, "openid offline_access"),
        .token_type = try alloc.dupe(u8, "Bearer"),
    };
    errdefer session.deinit(alloc);
    if (team_id) |value| session.team_id = try alloc.dupe(u8, value);
    if (team_slug) |value| session.team_slug = try alloc.dupe(u8, value);
    if (account_id) |value| session.account_id = try alloc.dupe(u8, value);
    return session;
}

/// What another fx process does when it signs in: it writes the credential,
/// files the entry as the last key, and binds nothing in this process.
fn signInAsAnotherFx(alloc: Allocator, session: Session) !void {
    var store = (try LoginStore.open(.create_if_missing)).?;
    defer store.close();
    const credential = try newCredentialId(session);
    _ = try fileNewLoginWithCredential(alloc, &store, session, credential, false, save_gate.open, null);
}

fn expectLoadedToken(alloc: Allocator, expected: []const u8) !void {
    return expectLoadedTokenWith(alloc, null, expected);
}

fn expectLoadedTokenWith(alloc: Allocator, binding: ?*RouteBinding, expected: []const u8) !void {
    var loaded = (try loadWith(alloc, binding)) orelse return error.TestExpectedLogin;
    defer loaded.deinit(alloc);
    try std.testing.expectEqualStrings(expected, loaded.access_token);
}

fn testIndex(alloc: Allocator) !login_store.Index {
    var store = (try LoginStore.open(.read_only)).?;
    defer store.close();
    return store.readIndex(alloc);
}

test "a login store credential writes back what it read, with its account" {
    const alloc = std.testing.allocator;
    var session = try testLogin(alloc, "token-a", "team_a", "a-slug", "user_x");
    defer session.deinit(alloc);
    const text = try stringifyCredential(alloc, session);
    defer secret.zeroAndFree(alloc, text);
    var again = try parseCredential(alloc, text);
    defer again.deinit(alloc);
    try std.testing.expect(sameEntry(session, again));
    try std.testing.expect(std.mem.startsWith(u8, text, "{\"version\":2,"));
}

test "a login store credential refuses the old record's version and an account that is not a valid name" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.InvalidAuthSession, parseCredential(alloc, test_session_json));
    const bad_account = "{\"version\":2,\"issuer\":\"https://vercel.com\",\"client_id\":\"client\",\"access_token\":\"a\",\"refresh_token\":\"r\",\"expires_at_ms\":1,\"scope\":\"openid\",\"token_type\":\"Bearer\",\"account_id\":\"a.b\"}";
    try std.testing.expectError(error.InvalidAuthSession, parseCredential(alloc, bad_account));
}

/// The bytes one saved input of the login_credential fuzz target holds at most.
const max_fuzz_entry_bytes = 4096;

fn fuzzParseCredential(_: void, smith: *std.testing.Smith) anyerror!void {
    const alloc = std.testing.allocator;
    var buffer: [max_fuzz_entry_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    var entry = parseCredential(alloc, buffer[0..len]) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    defer entry.deinit(alloc);
    if (entry.account_id) |value| try std.testing.expect(types.validGatewayTeam(value));
    // What fx writes for that entry reads back as the same login.
    const text = try stringifyCredential(alloc, entry);
    defer secret.zeroAndFree(alloc, text);
    var again = try parseCredential(alloc, text);
    defer again.deinit(alloc);
    try std.testing.expect(sameEntry(entry, again));
    try std.testing.expectEqualStrings(entry.issuer, again.issuer);
    try std.testing.expectEqualStrings(entry.scope, again.scope);
}

test "a login store credential parses or is refused on fuzzed bytes, and what parses writes back the same" {
    try std.testing.fuzz({}, fuzzParseCredential, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"version\":2,\"issuer\":\"https://vercel.com\",\"client_id\":\"c\",\"access_token\":\"a\",\"refresh_token\":\"r\",\"expires_at_ms\":1,\"scope\":\"openid\",\"token_type\":\"Bearer\",\"team_slug\":\"s\",\"team_id\":\"team_a\",\"account_id\":\"user_x\"}\n",
            "{\"version\":2,\"issuer\":\"https://vercel.com\",\"client_id\":\"c\",\"access_token\":\"a\",\"refresh_token\":\"r\",\"expires_at_ms\":-9223372036854775808,\"scope\":\"s\",\"token_type\":\"Bearer\"}",
            "{\"version\":2,\"issuer\":\"https://evil.example\",\"client_id\":\"c\",\"access_token\":\"a\",\"refresh_token\":\"r\",\"expires_at_ms\":1,\"scope\":\"s\",\"token_type\":\"Bearer\"}",
            "{\"version\":2,\"issuer\":\"https://vercel.com\",\"client_id\":\"c\",\"access_token\":\"a\",\"refresh_token\":\"r\",\"expires_at_ms\":1,\"scope\":\"s\",\"token_type\":\"Bearer\",\"account_id\":\"\xe2\x80\xae\"}",
            test_session_json,
            "[]",
        }) ++ @import("fuzz_corpus").login_credential.*),
    });
}

test "every saved input of the login_credential fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").login_credential, max_fuzz_entry_bytes);
}

test "a sign-in for team B writes only team B's entry and keeps team A's login" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var team_a = try testLogin(alloc, "token-a", "team_a", "a-slug", null);
    defer team_a.deinit(alloc);
    var team_b = try testLogin(alloc, "token-b", "team_b", "b-slug", null);
    defer team_b.deinit(alloc);

    try saveNewSession(alloc, team_a);
    try signInAsAnotherFx(alloc, team_b);

    var store = (try LoginStore.open(.read_only)).?;
    defer store.close();
    var kept_entry = (try store.readEntry(alloc, "team_a")).?;
    defer kept_entry.deinit(alloc);
    var kept = (try store.readLoginFromEntry(alloc, kept_entry, null)).?;
    defer kept.deinit(alloc);
    try std.testing.expect(sameEntry(team_a, kept));
    var index = try store.readIndex(alloc);
    defer index.deinit(alloc);
    try std.testing.expect(index.contains("team_a") and index.contains("team_b"));
    try std.testing.expectEqualStrings("team_b", index.last.?);
}

test "a new sign-in for a team leaves no copy of that team's earlier tokens" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var first = try testLogin(alloc, "token-1", "team_a", null, null);
    defer first.deinit(alloc);
    var second = try testLogin(alloc, "token-2", "team_a", null, null);
    defer second.deinit(alloc);
    var other = try testLogin(alloc, "token-b", "team_b", null, null);
    defer other.deinit(alloc);

    try signInAsAnotherFx(alloc, first);
    try signInAsAnotherFx(alloc, other);
    try signInAsAnotherFx(alloc, second);
    try expectLoadedToken(alloc, "token-2");
    // Team A's new login and team B's, and no copy of team A's first one.
    var dir = try home.tmp.dir.openDir(std.testing.io, ".fx/" ++ credentials_dir_name, .{ .iterate = true });
    defer dir.close(std.testing.io);
    var it = dir.iterate();
    var credentials: usize = 0;
    while (try it.next(std.testing.io)) |item| {
        if (std.mem.endsWith(u8, item.name, json_suffix)) credentials += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), credentials);
}

fn credentialFileCount(home: *StoreTestHome) !usize {
    var dir = try home.tmp.dir.openDir(std.testing.io, ".fx/" ++ credentials_dir_name, .{ .iterate = true });
    defer dir.close(std.testing.io);
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(std.testing.io)) |item| {
        if (std.mem.endsWith(u8, item.name, json_suffix)) count += 1;
    }
    return count;
}

test "a sign-in whose entry cannot be filed leaves no credential with its tokens" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var team_a = try testLogin(alloc, "token-a", "team_a", null, null);
    defer team_a.deinit(alloc);
    var team_b = try testLogin(alloc, "token-b", "team_b", null, null);
    defer team_b.deinit(alloc);
    try signInAsAnotherFx(alloc, team_a);
    // A folder where team B's entry goes: its write fails.
    try home.tmp.dir.createDirPath(std.testing.io, ".fx/logins/team_b.json/blocked");

    try std.testing.expect(std.meta.isError(signInAsAnotherFx(alloc, team_b)));
    try std.testing.expectEqual(@as(usize, 1), try credentialFileCount(&home));
    try expectLoadedToken(alloc, "token-a");
}

test "a sign-out with no saved login still forgets the team kept for the next sign-in" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var team_a = try testLogin(alloc, "token-a", "team_a", null, null);
    defer team_a.deinit(alloc);
    try signInAsAnotherFx(alloc, team_a);
    {
        var mutation = (try beginExistingMutation(alloc)).?;
        defer mutation.deinit();
        try mutation.keepTeam(alloc, "team_a", null);
        _ = try mutation.delete(alloc);
    }
    try std.testing.expect(home.exists(".fx/" ++ kept_team_file_name));
    // The login is gone, and a later sign-out still reaches the kept team.
    var mutation = (try beginExistingMutation(alloc)).?;
    defer mutation.deinit();
    try std.testing.expect((try mutation.load(alloc)) == null);
    try std.testing.expect(try mutation.forgetTeam());
    try std.testing.expect(!home.exists(".fx/" ++ kept_team_file_name));
}

test "an old login whose team slug cannot be a store name is read in place under its team id" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    try home.tmp.dir.createDirPath(std.testing.io, profile_paths.rootName());
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);
    try writeTestAuthFile(fx_dir, "{\"version\":1,\"issuer\":\"https://vercel.com\",\"client_id\":\"client\",\"access_token\":\"old-token\",\"refresh_token\":\"r\",\"expires_at_ms\":4102444800000,\"scope\":\"openid\",\"token_type\":\"Bearer\",\"team_id\":\"team_123\",\"team_slug\":\"bad\\u001bslug\"}\n");

    var binding: RouteBinding = .init();
    var loaded = (try loadWith(alloc, &binding)).?;
    defer loaded.deinit(alloc);
    try std.testing.expectEqualStrings("old-token", loaded.access_token);
    try std.testing.expectEqualStrings("team_123", loaded.team_id.?);
    try std.testing.expect(loaded.team_slug == null);
    try std.testing.expect(home.exists(".fx/" ++ auth_file_name));
    const key = (try binding.keyAlloc(alloc)).?;
    defer alloc.free(key);
    try std.testing.expectEqualStrings("team_123", key);
    try expectLoadedTokenWith(alloc, &binding, "old-token");
}

test "another fx's sign-in for team B leaves this process on team A" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var binding: RouteBinding = .init();
    var team_a = try testLogin(alloc, "token-a", "team_a", null, null);
    defer team_a.deinit(alloc);
    var team_b = try testLogin(alloc, "token-b", "team_b", null, null);
    defer team_b.deinit(alloc);

    try signInAsAnotherFx(alloc, team_a);
    try expectLoadedTokenWith(alloc, &binding, "token-a");
    try signInAsAnotherFx(alloc, team_b);
    try expectLoadedTokenWith(alloc, &binding, "token-a");
    const key = (try binding.keyAlloc(alloc)).?;
    defer alloc.free(key);
    try std.testing.expectEqualStrings("team_a", key);
}

test "an index change keeps the keys another fx listed after this store opened" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var first = (try LoginStore.open(.create_if_missing)).?;
    defer first.close();
    var second = (try LoginStore.open(.create_if_missing)).?;
    defer second.close();

    _ = try second.fileEntry(alloc, "team_b", .{ .credential = @constCast("cred_b") }, true, null, null);
    _ = try first.fileEntry(alloc, "team_a", .{ .credential = @constCast("cred_a") }, true, null, null);

    var index = try testIndex(alloc);
    defer index.deinit(alloc);
    try std.testing.expect(index.contains("team_b"));
    try std.testing.expect(index.contains("team_a"));
    try std.testing.expectEqualStrings("team_a", index.last.?);
}

test "a sign-in that stops between its entry and the index leaves every other login in place, and a later sign-in lists it" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var team_a = try testLogin(alloc, "token-a", "team_a", null, null);
    defer team_a.deinit(alloc);
    var team_b = try testLogin(alloc, "token-b", "team_b", null, null);
    defer team_b.deinit(alloc);
    try saveNewSession(alloc, team_a);

    // The other fx wrote team B's entry and stopped before the index.
    {
        var store = (try LoginStore.open(.write_existing)).?;
        defer store.close();
        const credential = try newCredentialId(team_b);
        try store.writeCredentialWithLock(alloc, credential.slice(), team_b, null, null);
        try store.writeEntry(alloc, "team_b", entryOf(team_b, credential.slice()));
    }
    var index = try testIndex(alloc);
    try std.testing.expect(!index.contains("team_b"));
    try std.testing.expectEqualStrings("team_a", index.last.?);
    index.deinit(alloc);
    try expectLoadedToken(alloc, "token-a");

    try signInAsAnotherFx(alloc, team_b);
    index = try testIndex(alloc);
    defer index.deinit(alloc);
    try std.testing.expect(index.contains("team_b"));
}

const FullDisk = struct {
    fn syncFile(_: ?*anyopaque, _: std.Io.File) anyerror!void {
        return error.NoSpaceLeft;
    }
};

test "a renewal the full disk cannot save keeps the saved login" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var first = try testLogin(alloc, "token-a1", "team_a", null, null);
    defer first.deinit(alloc);
    var renewed = try testLogin(alloc, "token-a2", "team_a", null, null);
    defer renewed.deinit(alloc);
    try saveNewSession(alloc, first);

    var mutation = (try beginExistingMutation(alloc)).?;
    defer mutation.deinit();
    mutation.key.store.durable_ops = .{ .sync_file = FullDisk.syncFile };
    try std.testing.expectError(error.DurableReplacePreRenameFailed, mutation.save(alloc, renewed));
    try expectLoadedToken(alloc, "token-a1");
}

test "a new fx reads the old record's login in place and leaves the record to old fx" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    try home.tmp.dir.createDirPath(std.testing.io, profile_paths.rootName());
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);
    try writeTestAuthFile(fx_dir, test_session_json);

    try expectLoadedToken(alloc, "access");
    const kept = try fx_dir.readFileAlloc(std.testing.io, auth_file_name, alloc, .limited(max_auth_file_bytes));
    defer alloc.free(kept);
    try std.testing.expectEqualStrings(test_session_json, kept);
    try std.testing.expect(!home.exists(".fx/logins/team-id.json"));
    try std.testing.expect(!home.exists(".fx/" ++ login_index_file_name));
}

test "a new fx renews the old record in place under the lock old fx takes, and old fx reads the renewal" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    try home.tmp.dir.createDirPath(std.testing.io, profile_paths.rootName());
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);
    try writeTestAuthFile(fx_dir, test_session_json);
    try expectLoadedToken(alloc, "access");
    var renewed = try testLogin(alloc, "renewed", "team-id", null, null);
    defer renewed.deinit(alloc);

    {
        var mutation = (try beginExistingMutation(alloc)).?;
        defer mutation.deinit();
        try std.testing.expect(mutation == .old_record);
        try mutation.save(alloc, renewed);
    }
    // What old fx reads: the one-login record, now with the renewed tokens.
    var old_fx_view = (try loadOldRecord(alloc)).?;
    defer old_fx_view.deinit(alloc);
    try std.testing.expectEqualStrings("renewed", old_fx_view.access_token);
    try expectLoadedToken(alloc, "renewed");
    try std.testing.expect(!home.exists(".fx/" ++ login_index_file_name));
}

test "an old fx's sign-in beside a new fx's login stays the old fx's, and each fx keeps its own login" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var team_b = try testLogin(alloc, "token-b", "team_b", null, "user_x");
    defer team_b.deinit(alloc);
    try saveNewSession(alloc, team_b);
    try expectLoadedToken(alloc, "token-b");

    // An old fx that still runs signs in again: it writes only the old record.
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);
    try writeTestAuthFile(fx_dir, test_session_json);

    // Every later read and renewal of this new fx leaves that record alone.
    try expectLoadedToken(alloc, "token-b");
    {
        var mutation = (try beginExistingMutation(alloc)).?;
        defer mutation.deinit();
        try std.testing.expect(mutation == .key);
    }
    try expectLoadedToken(alloc, "token-b");
    var old_fx_view = (try loadOldRecord(alloc)).?;
    defer old_fx_view.deinit(alloc);
    try std.testing.expectEqualStrings("access", old_fx_view.access_token);
    try std.testing.expect(!home.exists(".fx/logins/team-id.json"));
}

test "a process on the old record keeps it after another fx's sign-in makes the login store" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var binding: RouteBinding = .init();
    try home.tmp.dir.createDirPath(std.testing.io, profile_paths.rootName());
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);
    try writeTestAuthFile(fx_dir, test_session_json);
    try expectLoadedTokenWith(alloc, &binding, "access");
    var team_b = try testLogin(alloc, "token-b", "team_b", null, "user_x");
    defer team_b.deinit(alloc);

    try signInAsAnotherFx(alloc, team_b);

    try expectLoadedTokenWith(alloc, &binding, "access");
    var mutation = (try beginExistingMutationWith(alloc, &binding)).?;
    defer mutation.deinit();
    try std.testing.expect(mutation == .old_record);
}

test "an old record of another team never reaches a process bound to its own key when the store cannot open" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var binding: RouteBinding = .init();
    try home.tmp.dir.createDirPath(std.testing.io, profile_paths.rootName());
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);
    // This binding's chats use team A; the old record holds team-id's login,
    // and a file where the store's folder goes keeps the store from opening.
    try binding.bind("team_a");
    try writeTestAuthFile(fx_dir, test_session_json);
    try fx_dir.writeFile(std.testing.io, .{ .sub_path = logins_dir_name, .data = "" });

    try std.testing.expect((try loadWith(alloc, &binding)) == null);
    try std.testing.expect((try beginExistingMutationWith(alloc, &binding)) == null);
    try std.testing.expect(home.exists(".fx/" ++ auth_file_name));
}

test "an old record still serves a process that binds no key yet when the store cannot open" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var binding: RouteBinding = .init();
    try home.tmp.dir.createDirPath(std.testing.io, profile_paths.rootName());
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);
    try writeTestAuthFile(fx_dir, test_session_json);
    try fx_dir.writeFile(std.testing.io, .{ .sub_path = logins_dir_name, .data = "" });

    try expectLoadedTokenWith(alloc, &binding, "access");
    // It is now this binding's key, and its mutation reaches the old record.
    var mutation = (try beginExistingMutationWith(alloc, &binding)).?;
    defer mutation.deinit();
    try std.testing.expect(mutation == .old_record);
}

test "a process on the old record stays on it when another fx signs in an account to the same team" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var binding: RouteBinding = .init();
    try home.tmp.dir.createDirPath(std.testing.io, profile_paths.rootName());
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);
    try writeTestAuthFile(fx_dir, test_session_json);
    try expectLoadedTokenWith(alloc, &binding, "access");
    var other_account = try testLogin(alloc, "token-x", "team-id", null, "user_x");
    defer other_account.deinit(alloc);

    try signInAsAnotherFx(alloc, other_account);

    try expectLoadedTokenWith(alloc, &binding, "access");
    const key = (try binding.keyAlloc(alloc)).?;
    defer alloc.free(key);
    try std.testing.expectEqualStrings("team-id", key);
    var mutation = (try beginExistingMutationWith(alloc, &binding)).?;
    defer mutation.deinit();
    try std.testing.expect(mutation == .old_record);
}

test "a team pick on the old record keeps its team for old fx and other chats, and both teams renew and sign out through it" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var binding: RouteBinding = .init();
    try home.tmp.dir.createDirPath(std.testing.io, profile_paths.rootName());
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);
    try writeTestAuthFile(fx_dir, test_session_json);
    try expectLoadedTokenWith(alloc, &binding, "access");
    var picked = try testLogin(alloc, "access", "team_b", "b-slug", null);
    defer picked.deinit(alloc);

    {
        var mutation = (try beginExistingMutationWith(alloc, &binding)).?;
        defer mutation.deinit();
        try std.testing.expect(mutation == .old_record);
        try mutation.save(alloc, picked);
    }
    // Old fx still reads its record, on its own team.
    {
        var old_fx_view = (try loadOldRecord(alloc)).?;
        defer old_fx_view.deinit(alloc);
        try std.testing.expectEqualStrings("team-id", old_fx_view.team_id.?);
        try std.testing.expectEqualStrings("access-refresh", old_fx_view.refresh_token);
    }
    for ([_][]const u8{ "team-id", "team_b" }) |key| {
        const credential = try entryCredential(alloc, key);
        defer alloc.free(credential);
        try std.testing.expectEqualStrings(login_store.old_record_credential, credential);
    }
    try std.testing.expectEqual(@as(usize, 0), try credentialFileCount(&home));
    {
        var loaded = (try loadWith(alloc, &binding)).?;
        defer loaded.deinit(alloc);
        try std.testing.expectEqualStrings("team_b", loaded.team_id.?);
    }
    // Another chat of the profile stays on the record's team.
    try binding.bind("team-id");
    {
        var loaded = (try loadWith(alloc, &binding)).?;
        defer loaded.deinit(alloc);
        try std.testing.expectEqualStrings("team-id", loaded.team_id.?);
        try std.testing.expectEqualStrings("access", loaded.access_token);
    }

    // A renewal on team B writes the one copy, and the record keeps its team.
    try binding.bind("team_b");
    var renewed = try testLogin(alloc, "renewed", "team_b", "b-slug", null);
    defer renewed.deinit(alloc);
    {
        var mutation = (try beginExistingMutationWith(alloc, &binding)).?;
        defer mutation.deinit();
        try std.testing.expect(mutation == .key and mutation.key.hold == .old_record);
        try mutation.save(alloc, renewed);
    }
    {
        var old_fx_view = (try loadOldRecord(alloc)).?;
        defer old_fx_view.deinit(alloc);
        try std.testing.expectEqualStrings("renewed", old_fx_view.access_token);
        try std.testing.expectEqualStrings("team-id", old_fx_view.team_id.?);
    }
    try binding.bind("team-id");
    try expectLoadedTokenWith(alloc, &binding, "renewed");

    // A sign-out ends that login for both teams and for old fx, as before.
    {
        var mutation = (try beginExistingMutationWith(alloc, &binding)).?;
        defer mutation.deinit();
        const deleted = try mutation.delete(alloc);
        try std.testing.expect(deleted.session_deleted and !deleted.local_cleanup_failed);
    }
    try std.testing.expect(!home.exists(".fx/" ++ auth_file_name));
    try std.testing.expect(!home.exists(".fx/logins/team-id.json"));
    try std.testing.expect(!home.exists(".fx/logins/team_b.json"));
    try std.testing.expect((try loadWith(alloc, &binding)) == null);
}

test "a sign-in for a team whose entry names the old record replaces the entry and leaves the record to old fx" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    try home.tmp.dir.createDirPath(std.testing.io, profile_paths.rootName());
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);
    try writeTestAuthFile(fx_dir, test_session_json);
    try expectLoadedToken(alloc, "access");
    var picked = try testLogin(alloc, "access", "team_b", null, null);
    defer picked.deinit(alloc);
    {
        var mutation = (try beginExistingMutation(alloc)).?;
        defer mutation.deinit();
        try mutation.save(alloc, picked);
    }
    var fresh = try testLogin(alloc, "token-b", "team_b", null, null);
    defer fresh.deinit(alloc);

    try saveNewSession(alloc, fresh);

    try expectLoadedToken(alloc, "token-b");
    const credential = try entryCredential(alloc, "team_b");
    defer alloc.free(credential);
    try std.testing.expect(!login_store.namesOldRecord(credential));
    var old_fx_view = (try loadOldRecord(alloc)).?;
    defer old_fx_view.deinit(alloc);
    try std.testing.expectEqualStrings("access", old_fx_view.access_token);
}

test "a login that names the old record after old fx signed out reads as signed out" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    try home.tmp.dir.createDirPath(std.testing.io, profile_paths.rootName());
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);
    try writeTestAuthFile(fx_dir, test_session_json);
    try expectLoadedToken(alloc, "access");
    var picked = try testLogin(alloc, "access", "team_b", null, null);
    defer picked.deinit(alloc);
    {
        var mutation = (try beginExistingMutation(alloc)).?;
        defer mutation.deinit();
        try mutation.save(alloc, picked);
    }

    // Old fx signs out: its record goes.
    try fx_dir.deleteFile(std.testing.io, auth_file_name);

    try std.testing.expect((try load(alloc)) == null);
    try std.testing.expectEqual(host_contract.SecretStorePresence.missing, presence());
    var mutation = (try beginExistingMutation(alloc)).?;
    defer mutation.deinit();
    try std.testing.expect((try mutation.load(alloc)) == null);
}

test "a new fx reads the old Keychain item in place and neither copies nor deletes it" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var keychain: FakeOAuthKeychain = .{ .alloc = alloc, .value = try alloc.dupe(u8, test_session_json) };
    defer keychain.deinit();
    keychain.install();
    defer FakeOAuthKeychain.uninstall();

    try expectLoadedToken(alloc, "access");
    try expectLoadedToken(alloc, "access");
    try std.testing.expectEqualStrings(test_session_json, keychain.value.?);
    try std.testing.expectEqual(@as(usize, 0), keychain.delete_calls);
    try std.testing.expectEqual(@as(usize, 0), keychain.entries.items.len);
}

test "a team pick moves the sign-in's login from no team to the picked team's key" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var signed_in = try testLogin(alloc, "token-new", null, null, null);
    defer signed_in.deinit(alloc);
    var picked = try testLogin(alloc, "token-new", "team_b", "b-slug", null);
    defer picked.deinit(alloc);
    try saveNewSession(alloc, signed_in);

    var mutation = (try beginExistingMutation(alloc)).?;
    try mutation.save(alloc, picked);
    mutation.deinit();

    try std.testing.expect(home.exists(".fx/logins/team_b.json"));
    try std.testing.expect(!home.exists(".fx/logins/" ++ login_store.no_team ++ ".json"));
    var index = try testIndex(alloc);
    defer index.deinit(alloc);
    try std.testing.expectEqualStrings("team_b", index.last.?);
    try std.testing.expect(!index.contains(login_store.no_team));
    try expectLoadedToken(alloc, "token-new");
}

test "a chat on an old login saved with only its team's slug rebinds only to a matching checked account" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var binding: RouteBinding = .init();
    var slug_only = try testLogin(alloc, "token-old", null, "example-team", null);
    defer slug_only.deinit(alloc);
    var by_id = try testLogin(alloc, "token-new", "team_fixture", "example-team", null);
    defer by_id.deinit(alloc);
    var with_account = try testLogin(alloc, "token-acct", "team_fixture", "example-team", "acct_test_1");
    defer with_account.deinit(alloc);
    try saveNewSessionWith(alloc, slug_only, &binding);
    // The slug-only login is retired, and another fx signs in to the team.
    {
        var mutation = (try beginExistingMutationWith(alloc, &binding)).?;
        defer mutation.deinit();
        _ = try mutation.delete(alloc);
    }
    try signInAsAnotherFx(alloc, by_id);
    try std.testing.expect((try loadWith(alloc, &binding)) == null);
    try signInAsAnotherFx(alloc, with_account);
    try std.testing.expect((try loadWith(alloc, &binding)) == null);
    binding.noteOldAccount("acct_test_1");
    try expectLoadedTokenWith(alloc, &binding, "token-acct");
}

test "a sign-out removes only this process's key" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var binding: RouteBinding = .init();
    var team_a = try testLogin(alloc, "token-a", "team_a", null, null);
    defer team_a.deinit(alloc);
    var team_b = try testLogin(alloc, "token-b", "team_b", null, null);
    defer team_b.deinit(alloc);
    try saveNewSessionWith(alloc, team_a, &binding);
    try signInAsAnotherFx(alloc, team_b);

    var mutation = (try beginExistingMutationWith(alloc, &binding)).?;
    const result = try mutation.delete(alloc);
    mutation.deinit();
    try std.testing.expect(result.session_deleted);
    try std.testing.expect(!home.exists(".fx/logins/team_a.json"));
    try std.testing.expect(home.exists(".fx/logins/team_b.json"));
    var index = try testIndex(alloc);
    defer index.deinit(alloc);
    try std.testing.expect(!index.contains("team_a"));
    try std.testing.expect(index.contains("team_b"));
}

test "a team pick drops the sign-in's no-team entry of its account, and a sign-out removes every team of that login" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var signed_in = try testLogin(alloc, "token-x", null, null, "acct_x");
    defer signed_in.deinit(alloc);
    var team_a = try testLogin(alloc, "token-x", "team_a", null, "acct_x");
    defer team_a.deinit(alloc);
    var team_b = try testLogin(alloc, "token-x", "team_b", null, "acct_x");
    defer team_b.deinit(alloc);
    var account_y = try testLogin(alloc, "token-y", "team_a", null, "acct_y");
    defer account_y.deinit(alloc);
    try signInAsAnotherFx(alloc, account_y);
    try saveNewSession(alloc, signed_in);
    try std.testing.expect(home.exists(".fx/logins/acct_x._.json"));

    {
        var mutation = (try beginExistingMutation(alloc)).?;
        defer mutation.deinit();
        try mutation.save(alloc, team_a);
    }
    try std.testing.expect(!home.exists(".fx/logins/acct_x._.json"));
    {
        var index = try testIndex(alloc);
        defer index.deinit(alloc);
        try std.testing.expect(!index.contains("acct_x._"));
    }
    {
        var mutation = (try beginExistingMutation(alloc)).?;
        defer mutation.deinit();
        try mutation.save(alloc, team_b);
    }
    try std.testing.expectEqual(@as(usize, 2), try credentialFileCount(&home));

    {
        var mutation = (try beginExistingMutation(alloc)).?;
        defer mutation.deinit();
        const result = try mutation.delete(alloc);
        try std.testing.expect(result.session_deleted);
        try std.testing.expect(!result.local_cleanup_failed);
    }
    // No team of account X's login stays, and account Y's login is whole.
    try std.testing.expect(!home.exists(".fx/logins/acct_x.team_a.json"));
    try std.testing.expect(!home.exists(".fx/logins/acct_x.team_b.json"));
    try std.testing.expect(!home.exists(".fx/" ++ credentials_dir_name ++ "/acct_x.json"));
    try std.testing.expectEqual(@as(usize, 1), try credentialFileCount(&home));
    var index = try testIndex(alloc);
    defer index.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), index.keys.items.len);
    try std.testing.expectEqualStrings("acct_y.team_a", index.keys.items[0]);
}

test "logins of two accounts on one team are kept side by side" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var binding: RouteBinding = .init();
    var account_x = try testLogin(alloc, "token-x", "team_a", null, "user_x");
    defer account_x.deinit(alloc);
    var account_y = try testLogin(alloc, "token-y", "team_a", null, "user_y");
    defer account_y.deinit(alloc);
    try saveNewSessionWith(alloc, account_x, &binding);
    try signInAsAnotherFx(alloc, account_y);
    try expectLoadedTokenWith(alloc, &binding, "token-x");
    try std.testing.expect(home.exists(".fx/logins/user_x.team_a.json"));
    try std.testing.expect(home.exists(".fx/logins/user_y.team_a.json"));
}

fn entryCredential(alloc: Allocator, key: []const u8) ![]u8 {
    var store = (try LoginStore.open(.read_only)).?;
    defer store.close();
    var entry = (try store.readEntry(alloc, key)).?;
    defer entry.deinit(alloc);
    return alloc.dupe(u8, entry.credential);
}

test "a team pick of the same team id saves the slug the team has now, and a renewal writes no entry" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var login = try testLogin(alloc, "token-a", "team_a", "old-slug", null);
    defer login.deinit(alloc);
    try signInAsAnotherFx(alloc, login);

    var store = (try LoginStore.open(.read_only)).?;
    defer store.close();
    const entry_name = "logins/team_a.json";
    var dir = try home.tmp.dir.openDir(std.testing.io, ".fx", .{});
    defer dir.close(std.testing.io);
    const before = try dir.readFileAlloc(std.testing.io, entry_name, alloc, .limited(4096));
    defer alloc.free(before);
    {
        // A renewal: new tokens, the same team.
        var mutation = (try beginExistingMutation(alloc)).?;
        defer mutation.deinit();
        var renewed = (try mutation.load(alloc)).?;
        defer renewed.deinit(alloc);
        secret.zeroAndFree(alloc, renewed.access_token);
        renewed.access_token = try alloc.dupe(u8, "token-a2");
        try mutation.save(alloc, renewed);
    }
    const after_renewal = try dir.readFileAlloc(std.testing.io, entry_name, alloc, .limited(4096));
    defer alloc.free(after_renewal);
    try std.testing.expectEqualStrings(before, after_renewal);
    {
        // The team's slug changed; a pick of the team saves the new one.
        var mutation = (try beginExistingMutation(alloc)).?;
        defer mutation.deinit();
        var picked = (try mutation.load(alloc)).?;
        defer picked.deinit(alloc);
        alloc.free(picked.team_slug.?);
        picked.team_slug = try alloc.dupe(u8, "new-slug");
        try mutation.save(alloc, picked);
    }
    var read_entry = (try store.readEntry(alloc, "team_a")).?;
    defer read_entry.deinit(alloc);
    var read = (try store.readLoginFromEntry(alloc, read_entry, null)).?;
    defer read.deinit(alloc);
    try std.testing.expectEqualStrings("new-slug", read.team_slug.?);
    try std.testing.expectEqualStrings("token-a2", read.access_token);
}

test "a team pick on a working login files a second entry that names the same credential and copies no token" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var team_a = try testLogin(alloc, "token-1", "team_a", null, "user_x");
    defer team_a.deinit(alloc);
    var team_b = try testLogin(alloc, "token-1", "team_b", null, "user_x");
    defer team_b.deinit(alloc);
    try saveNewSession(alloc, team_a);

    var mutation = (try beginExistingMutation(alloc)).?;
    try mutation.save(alloc, team_b);
    mutation.deinit();

    const credential_a = try entryCredential(alloc, "user_x.team_a");
    defer alloc.free(credential_a);
    const credential_b = try entryCredential(alloc, "user_x.team_b");
    defer alloc.free(credential_b);
    try std.testing.expectEqualStrings(credential_a, credential_b);
    try std.testing.expect(home.exists(".fx/credentials/user_x.json"));
    var index = try testIndex(alloc);
    defer index.deinit(alloc);
    try std.testing.expect(index.contains("user_x.team_a"));
    try std.testing.expectEqualStrings("user_x.team_b", index.last.?);
}

test "a renewal for one team reaches every team entry of that account" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var team_a = try testLogin(alloc, "token-1", "team_a", null, "user_x");
    defer team_a.deinit(alloc);
    var team_b = try testLogin(alloc, "token-1", "team_b", null, "user_x");
    defer team_b.deinit(alloc);
    var renewed_b = try testLogin(alloc, "token-2", "team_b", null, "user_x");
    defer renewed_b.deinit(alloc);
    try saveNewSession(alloc, team_a);
    {
        var mutation = (try beginExistingMutation(alloc)).?;
        defer mutation.deinit();
        try mutation.save(alloc, team_b);
    }
    {
        var mutation = (try beginExistingMutation(alloc)).?;
        defer mutation.deinit();
        try mutation.save(alloc, renewed_b);
    }
    var store = (try LoginStore.open(.read_only)).?;
    defer store.close();
    var entry_a = (try store.readEntry(alloc, "user_x.team_a")).?;
    defer entry_a.deinit(alloc);
    var on_a = (try store.readLoginFromEntry(alloc, entry_a, null)).?;
    defer on_a.deinit(alloc);
    try std.testing.expectEqualStrings("token-2", on_a.access_token);
    try std.testing.expectEqualStrings("team_a", on_a.team_id.?);
}

test "a new sign-in of the same account reaches every team entry of that account" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var team_a = try testLogin(alloc, "token-1", "team_a", null, "user_x");
    defer team_a.deinit(alloc);
    var team_b = try testLogin(alloc, "token-1", "team_b", null, "user_x");
    defer team_b.deinit(alloc);
    var signed_in_again = try testLogin(alloc, "token-new", "team_a", null, "user_x");
    defer signed_in_again.deinit(alloc);
    try saveNewSession(alloc, team_a);
    {
        var mutation = (try beginExistingMutation(alloc)).?;
        defer mutation.deinit();
        try mutation.save(alloc, team_b);
    }
    try signInAsAnotherFx(alloc, signed_in_again);
    var store = (try LoginStore.open(.read_only)).?;
    defer store.close();
    var entry_b = (try store.readEntry(alloc, "user_x.team_b")).?;
    defer entry_b.deinit(alloc);
    var on_b = (try store.readLoginFromEntry(alloc, entry_b, null)).?;
    defer on_b.deinit(alloc);
    try std.testing.expectEqualStrings("token-new", on_b.access_token);
}

test "a sign-in of another account leaves the first account's credential and entries as they were" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var account_x = try testLogin(alloc, "token-x", "team_a", null, "user_x");
    defer account_x.deinit(alloc);
    var account_y = try testLogin(alloc, "token-y", "team_a", null, "user_y");
    defer account_y.deinit(alloc);
    try saveNewSession(alloc, account_x);
    try signInAsAnotherFx(alloc, account_y);
    var store = (try LoginStore.open(.read_only)).?;
    defer store.close();
    var entry_x = (try store.readEntry(alloc, "user_x.team_a")).?;
    defer entry_x.deinit(alloc);
    var on_x = (try store.readLoginFromEntry(alloc, entry_x, null)).?;
    defer on_x.deinit(alloc);
    try std.testing.expectEqualStrings("token-x", on_x.access_token);
    try std.testing.expect(home.exists(".fx/credentials/user_x.json"));
    try std.testing.expect(home.exists(".fx/credentials/user_y.json"));
}

test "a chat on an old login with no account rebinds only to a sign-in matching its checked account" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var binding: RouteBinding = .init();
    var old = try testLogin(alloc, "token-old", "team_a", null, null);
    defer old.deinit(alloc);
    var with_account = try testLogin(alloc, "token-new", "team_a", null, "acct_test_1");
    defer with_account.deinit(alloc);
    try saveNewSessionWith(alloc, old, &binding);
    {
        var mutation = (try beginExistingMutationWith(alloc, &binding)).?;
        defer mutation.deinit();
        _ = try mutation.delete(alloc);
    }
    try signInAsAnotherFx(alloc, with_account);
    try std.testing.expect((try loadWith(alloc, &binding)) == null);
    binding.noteOldAccount("acct_test_2");
    try std.testing.expect((try loadWith(alloc, &binding)) == null);
    binding.noteOldAccount("acct_test_1");
    try expectLoadedTokenWith(alloc, &binding, "token-new");
}

test "a sign-in is refused while the last login's credential or the login index cannot be written" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var login = try testLogin(alloc, "token-a", "team_a", null, "user_x");
    defer login.deinit(alloc);
    try signInAsAnotherFx(alloc, login);
    try requireSignInStorage();

    var credentials = try home.tmp.dir.openDir(std.testing.io, ".fx/credentials", .{});
    defer credentials.close(std.testing.io);
    {
        var file = try credentials.openFile(std.testing.io, "user_x.json", .{});
        defer file.close(std.testing.io);
        try file.setPermissions(std.testing.io, std.Io.File.Permissions.fromMode(0o400));
    }
    try std.testing.expectError(error.CredentialStorageUnavailable, requireSignInStorage());

    // A missing credential is fine while its folder can be written.
    try credentials.deleteFile(std.testing.io, "user_x.json");
    try requireSignInStorage();

    // A read-only index refuses too.
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, ".fx", .{});
    defer fx_dir.close(std.testing.io);
    var index_file = try fx_dir.openFile(std.testing.io, "logins.json", .{});
    defer index_file.close(std.testing.io);
    try index_file.setPermissions(std.testing.io, std.Io.File.Permissions.fromMode(0o400));
    try std.testing.expectError(error.CredentialStorageUnavailable, requireSignInStorage());
}

/// A Vercel sign-in's login after its team pick: ids and a slug of the
/// lengths Vercel gives, so its entry is as large as a real one.
fn fullSizeTestLogin(alloc: Allocator, team_slug: []const u8) !Session {
    return testLogin(alloc, "token-a", "team_" ++ text_utils.repeat("t", 24), team_slug, text_utils.repeat("a", 24));
}

test "presence reads a login entry of real size that another fx filed" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "example-team-slug-of-26-ch", text_utils.repeat("s", 128) }) |team_slug| {
        var home = try StoreTestHome.init(alloc);
        defer home.deinit(alloc);
        home.install();
        var login = try fullSizeTestLogin(alloc, team_slug);
        defer login.deinit(alloc);
        try signInAsAnotherFx(alloc, login);
        try std.testing.expectEqual(host_contract.SecretStorePresence.present, presence());
        try expectLoadedToken(alloc, "token-a");
    }
}

test "a sign-in is refused while the last login's credential of real size cannot be written" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var login = try fullSizeTestLogin(alloc, "example-team-slug-of-26-ch");
    defer login.deinit(alloc);
    try signInAsAnotherFx(alloc, login);
    try requireSignInStorage();

    var credentials = try home.tmp.dir.openDir(std.testing.io, ".fx/credentials", .{});
    defer credentials.close(std.testing.io);
    var file = try credentials.openFile(std.testing.io, text_utils.repeat("a", 24) ++ ".json", .{});
    defer file.close(std.testing.io);
    try file.setPermissions(std.testing.io, std.Io.File.Permissions.fromMode(0o400));
    try std.testing.expectError(error.CredentialStorageUnavailable, requireSignInStorage());
}

test "presence reads a login index with every key fx lists at the longest a key can be" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var login = try testLogin(alloc, "token-a", "team_a", null, "user_x");
    defer login.deinit(alloc);
    try signInAsAnotherFx(alloc, login);

    var index: std.ArrayList(u8) = .empty;
    defer index.deinit(alloc);
    try index.appendSlice(alloc, "{\"version\":2,\"keys\":[");
    for (0..login_store.max_index_keys - 1) |n| {
        try index.print(alloc, "\"{d:0>128}.{s}\",", .{ n, text_utils.repeat("k", 128) });
    }
    const last = "user_x.team_a";
    try index.print(alloc, "\"{s}\"],\"last\":\"{s}\"}}", .{ last, last });
    try std.testing.expect(index.items.len <= login_store.max_index_bytes);
    try writeTestIndex(&home, index.items);
    try std.testing.expectEqual(host_contract.SecretStorePresence.present, presence());
}

fn writeTestIndex(home: *StoreTestHome, bytes: []const u8) !void {
    try home.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".fx/" ++ login_index_file_name, .data = bytes, .flags = .{ .permissions = .fromMode(0o600) } });
}

test "an empty old record holds no login, never hides the store's login, and a sign-in removes it" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    try home.tmp.dir.createDirPath(std.testing.io, profile_paths.rootName());
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);
    try writeTestAuthFile(fx_dir, "");
    try std.testing.expectEqual(host_contract.SecretStorePresence.missing, presence());
    try std.testing.expect((try load(alloc)) == null);
    try requireSignInStorage();

    // A login another fx saved beside it serves this process.
    var team_b = try testLogin(alloc, "token-b", "team_b", null, null);
    defer team_b.deinit(alloc);
    try signInAsAnotherFx(alloc, team_b);
    try std.testing.expectEqual(host_contract.SecretStorePresence.present, presence());
    try expectLoadedToken(alloc, "token-b");
    try std.testing.expect(home.exists(".fx/" ++ auth_file_name));

    // This process's sign-in removes it once its login reads back.
    var team_a = try testLogin(alloc, "token-a", "team_a", null, "acct_n");
    defer team_a.deinit(alloc);
    try saveNewSession(alloc, team_a);
    try std.testing.expect(!home.exists(".fx/" ++ auth_file_name));
    try expectLoadedToken(alloc, "token-a");
}

test "a sign-in leaves an old record fx cannot read when it is not empty" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    try home.tmp.dir.createDirPath(std.testing.io, profile_paths.rootName());
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);
    try writeTestAuthFile(fx_dir, "{not json");
    try std.testing.expectEqual(host_contract.SecretStorePresence.present, presence());
    var team_a = try testLogin(alloc, "token-a", "team_a", null, "acct_n");
    defer team_a.deinit(alloc);
    try saveNewSession(alloc, team_a);
    try std.testing.expect(home.exists(".fx/" ++ auth_file_name));
    try expectLoadedToken(alloc, "token-a");
}

test "a sign-in removes an empty old Keychain item once its login reads back, and keeps one that holds bytes" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var keychain: FakeOAuthKeychain = .{ .alloc = alloc, .value = try alloc.dupe(u8, "") };
    defer keychain.deinit();
    keychain.install();
    defer FakeOAuthKeychain.uninstall();
    var team_a = try testLogin(alloc, "token-a", "team_a", null, "acct_n");
    defer team_a.deinit(alloc);

    try saveNewSession(alloc, team_a);
    try std.testing.expect(keychain.value == null);
    try std.testing.expectEqual(@as(usize, 1), keychain.delete_calls);
    try expectLoadedToken(alloc, "token-a");

    keychain.value = try alloc.dupe(u8, "{not json");
    try saveNewSession(alloc, team_a);
    try std.testing.expectEqualStrings("{not json", keychain.value.?);
    try std.testing.expectEqual(@as(usize, 1), keychain.delete_calls);
}

test "a sign-in rebuilds an index fx cannot parse from the entries and keeps its bytes beside it" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var team_a = try testLogin(alloc, "token-a", "team_a", null, null);
    defer team_a.deinit(alloc);
    var team_b = try testLogin(alloc, "token-b", "team_b", null, "user_x");
    defer team_b.deinit(alloc);
    var team_c = try testLogin(alloc, "token-c", "team_c", null, null);
    defer team_c.deinit(alloc);
    try signInAsAnotherFx(alloc, team_a);
    try signInAsAnotherFx(alloc, team_b);

    // Garbage, an empty file, and an older version.
    for ([_][]const u8{ "{not json", "", "{\"version\":1,\"last\":null,\"keys\":[]}" }) |unparsed| {
        try writeTestIndex(&home, unparsed);
        // The first round has none to delete.
        home.tmp.dir.deleteFile(std.testing.io, ".fx/" ++ login_index_unreadable_name) catch {};
        var buffer: [store_file.fix_text_bytes]u8 = undefined;
        try std.testing.expect(loginIndexRefusalText(&buffer) == null);
        try requireSignInStorage();
        try saveNewSession(alloc, team_c);

        var index = try testIndex(alloc);
        defer index.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 3), index.keys.items.len);
        for ([_][]const u8{ "team_a", "user_x.team_b", "team_c" }) |key| try std.testing.expect(index.contains(key));
        try std.testing.expectEqualStrings("team_c", index.last.?);
        if (unparsed.len == 0) {
            try std.testing.expect(!home.exists(".fx/" ++ login_index_unreadable_name));
        } else {
            const kept = try home.tmp.dir.readFileAlloc(std.testing.io, ".fx/" ++ login_index_unreadable_name, alloc, .limited(4096));
            defer alloc.free(kept);
            try std.testing.expectEqualStrings(unparsed, kept);
        }
    }
}

test "a process bound to a key keeps its login, its renewal, and its sign-out while the index cannot be parsed" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var binding: RouteBinding = .init();
    var team_b = try testLogin(alloc, "token-b", "team_b", null, null);
    defer team_b.deinit(alloc);
    var team_a = try testLogin(alloc, "token-a", "team_a", null, null);
    defer team_a.deinit(alloc);
    var renewed = try testLogin(alloc, "token-a2", "team_a", null, null);
    defer renewed.deinit(alloc);
    try signInAsAnotherFx(alloc, team_b);
    try signInAsAnotherFx(alloc, team_a);
    try expectLoadedTokenWith(alloc, &binding, "token-a");

    try writeTestIndex(&home, "{not json");
    try expectLoadedTokenWith(alloc, &binding, "token-a");
    try std.testing.expectEqual(host_contract.SecretStorePresence.present, presenceWith(&binding));
    {
        var mutation = (try beginExistingMutationWith(alloc, &binding)).?;
        defer mutation.deinit();
        try mutation.save(alloc, renewed);
    }
    try expectLoadedTokenWith(alloc, &binding, "token-a2");

    // The sign-out rebuilds the index without this key.
    {
        var mutation = (try beginExistingMutationWith(alloc, &binding)).?;
        defer mutation.deinit();
        const deleted = try mutation.delete(alloc);
        try std.testing.expect(deleted.session_deleted);
    }
    var index = try testIndex(alloc);
    defer index.deinit(alloc);
    try std.testing.expect(!index.contains("team_a"));
    try std.testing.expect(index.contains("team_b"));
    try std.testing.expect(home.exists(".fx/" ++ login_index_unreadable_name));
}

test "a process that binds no key has no login while the index cannot be parsed" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var binding: RouteBinding = .init();
    var team_a = try testLogin(alloc, "token-a", "team_a", null, null);
    defer team_a.deinit(alloc);
    try signInAsAnotherFx(alloc, team_a);
    try writeTestIndex(&home, "{not json");
    try std.testing.expectEqual(host_contract.SecretStorePresence.unavailable, presenceWith(&binding));
    try std.testing.expect((try loadWith(alloc, &binding)) == null);
    try std.testing.expect((try binding.keyAlloc(alloc)) == null);
}

test "a newer fx's index and one larger than fx reads refuse a sign-in before it starts, name the file, and stay as they are" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var team_a = try testLogin(alloc, "token-a", "team_a", null, null);
    defer team_a.deinit(alloc);
    var team_b = try testLogin(alloc, "token-b", "team_b", null, "user_x");
    defer team_b.deinit(alloc);
    try signInAsAnotherFx(alloc, team_a);
    const too_large = try alloc.alloc(u8, login_store.max_index_bytes + 1);
    defer alloc.free(too_large);
    @memset(too_large, ' ');
    const Case = struct { bytes: []const u8, words: []const u8 };
    for ([_]Case{
        .{ .bytes = "{\"version\":3,\"last\":\"team_a\",\"keys\":[\"team_a\"]}", .words = " was saved by a newer fx, so this fx does not change it." },
        .{ .bytes = too_large, .words = " is larger than fx reads, so fx does not change it." },
    }) |case| {
        try writeTestIndex(&home, case.bytes);
        try std.testing.expectError(error.CredentialStorageUnavailable, requireSignInStorage());
        var buffer: [store_file.fix_text_bytes]u8 = undefined;
        const why = loginIndexRefusalText(&buffer) orelse return error.TestExpectedRefusal;
        try std.testing.expect(std.mem.startsWith(u8, why, "~/.fx/logins.json"));
        try std.testing.expect(std.mem.find(u8, why, case.words) != null);
        try std.testing.expectError(error.CredentialStorageUnavailable, saveNewSession(alloc, team_b));
        const after = try home.tmp.dir.readFileAlloc(std.testing.io, ".fx/" ++ login_index_file_name, alloc, .limited(login_store.max_index_bytes + 16));
        defer alloc.free(after);
        try std.testing.expectEqualStrings(case.bytes, after);
        try std.testing.expect(!home.exists(".fx/" ++ login_index_unreadable_name));
    }
}

test "an OAuth auth file of exactly max_auth_file_bytes loads, as its presence says" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const full = try alloc.alloc(u8, max_auth_file_bytes);
    defer alloc.free(full);
    @memcpy(full[0..test_session_json.len], test_session_json);
    @memset(full[test_session_json.len..], ' ');
    try writeTestAuthFile(tmp.dir, full);

    var loaded = (try loadFromDir(alloc, &tmp.dir)).?;
    defer loaded.deinit(alloc);
    try std.testing.expectEqualStrings("access", loaded.access_token);
    var observed = try observeAuthFile(alloc, &tmp.dir);
    var session = observed.takeSession() orelse return error.TestUnexpectedResult;
    session.deinit(alloc);
}

test "a kept team file of exactly max_kept_team_file_bytes loads, and one byte more is refused" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const team = "{\"team_slug\":\"acme\"}";
    const full = try alloc.alloc(u8, max_kept_team_file_bytes + 1);
    defer alloc.free(full);
    @memcpy(full[0..team.len], team);
    @memset(full[team.len..], ' ');
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = kept_team_file_name, .data = full[0..max_kept_team_file_bytes], .flags = .{ .permissions = .fromMode(0o600) } });

    var kept = (try readKeptTeamIn(alloc, tmp.dir)) orelse return error.TestUnexpectedResult;
    defer kept.deinit(alloc);
    try std.testing.expectEqualStrings("acme", kept.slug.?);

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = kept_team_file_name, .data = full, .flags = .{ .permissions = .fromMode(0o600) } });
    try std.testing.expectError(error.StreamTooLong, readKeptTeamIn(alloc, tmp.dir));
}

test "an old login is used, checked, or held by the account fx checked and the team it names" {
    // No checked account: the chat's own team is the login it started with.
    try std.testing.expectEqual(OldLoginUse.use, checkOldLogin(null, null, true));
    try std.testing.expectEqual(OldLoginUse.use, checkOldLogin("user_x", null, true));
    try std.testing.expectEqual(OldLoginUse.changed, checkOldLogin(null, null, false));
    try std.testing.expectEqual(OldLoginUse.changed, checkOldLogin("user_x", null, false));
    // A checked account: the record's must match, whatever team it names.
    for ([_]bool{ true, false }) |same_team| {
        try std.testing.expectEqual(OldLoginUse.use, checkOldLogin("user_x", "user_x", same_team));
        try std.testing.expectEqual(OldLoginUse.changed, checkOldLogin("user_y", "user_x", same_team));
        try std.testing.expectEqual(OldLoginUse.verify, checkOldLogin(null, "user_x", same_team));
    }
}

test "only the old record keeps the account fx checked, and an older fx's rewrite drops it" {
    const alloc = std.testing.allocator;
    const record = "{\"version\":1,\"issuer\":\"https://vercel.com\",\"client_id\":\"c\",\"access_token\":\"a\",\"refresh_token\":\"r\",\"expires_at_ms\":1,\"scope\":\"s\",\"token_type\":\"Bearer\",\"team_id\":\"team_a\",\"fx_account\":\"user_x\"}";
    var session = try parse(alloc, record);
    defer session.deinit(alloc);
    try std.testing.expectEqualStrings("user_x", session.fx_account.?);
    const written = try stringify(alloc, session);
    defer secret.zeroAndFree(alloc, written);
    try std.testing.expect(std.mem.find(u8, written, "\"fx_account\":\"user_x\"") != null);
    // A store credential never holds it.
    const credential = try stringifyCredential(alloc, session);
    defer secret.zeroAndFree(alloc, credential);
    try std.testing.expect(std.mem.find(u8, credential, "fx_account") == null);
    // One no team could have counts as none, and the record still reads.
    var odd = try parse(alloc, "{\"version\":1,\"issuer\":\"https://vercel.com\",\"client_id\":\"c\",\"access_token\":\"a\",\"refresh_token\":\"r\",\"expires_at_ms\":1,\"scope\":\"s\",\"token_type\":\"Bearer\",\"fx_account\":\"a.b\"}");
    defer odd.deinit(alloc);
    try std.testing.expect(odd.fx_account == null);
}

test "a team pick on the old record keeps the account fx checked in both entries" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var binding: RouteBinding = .init();
    try home.tmp.dir.createDirPath(std.testing.io, profile_paths.rootName());
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);
    try writeTestAuthFile(fx_dir, "{\"version\":1,\"issuer\":\"https://vercel.com\",\"client_id\":\"client\",\"access_token\":\"access\",\"refresh_token\":\"refresh\",\"expires_at_ms\":1,\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\",\"team_slug\":\"team-slug\",\"team_id\":\"team-id\",\"fx_account\":\"user_x\"}");
    try expectLoadedTokenWith(alloc, &binding, "access");
    var picked = try testLogin(alloc, "access", "team_b", "b-slug", null);
    defer picked.deinit(alloc);
    {
        var mutation = (try beginExistingMutationWith(alloc, &binding)).?;
        defer mutation.deinit();
        try mutation.save(alloc, picked);
    }
    var store = (try LoginStore.open(.read_only)).?;
    defer store.close();
    for ([_][]const u8{ "team-id", "team_b" }) |key| {
        var entry = (try store.readEntry(alloc, key)).?;
        defer entry.deinit(alloc);
        try std.testing.expectEqualStrings(login_store.old_record_credential, entry.credential);
        try std.testing.expectEqualStrings("user_x", entry.old_record_account.?);
    }
}

test "an older fx's team pick reaches a chat on its own team only after fx checks the account" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var binding: RouteBinding = .init();
    try home.tmp.dir.createDirPath(std.testing.io, profile_paths.rootName());
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);
    const record = "{{\"version\":1,\"issuer\":\"https://vercel.com\",\"client_id\":\"client\",\"access_token\":\"access\",\"refresh_token\":\"refresh\",\"expires_at_ms\":1,\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\",\"team_id\":\"{s}\"{s}}}";
    var buffer: [512]u8 = undefined;
    try writeTestAuthFile(fx_dir, try std.mem.print(&buffer, record, .{ "team_a", ",\"fx_account\":\"user_x\"" }));
    try expectLoadedTokenWith(alloc, &binding, "access");
    // The older fx picks team B: the record no longer says whose it is.
    try writeTestAuthFile(fx_dir, try std.mem.print(&buffer, record, .{ "team_b", "" }));
    try std.testing.expect((try loadWith(alloc, &binding)) == null);
    try std.testing.expect((try loadCheckedWith(alloc, &binding)) == .verify);
    {
        var mutation = (try beginExistingMutationWith(alloc, &binding)).?;
        defer mutation.deinit();
        var session = (try mutation.load(alloc)).?;
        defer session.deinit(alloc);
        const check = mutation.oldLoginCheck(session);
        try std.testing.expectEqual(OldLoginUse.verify, check.use);
        try std.testing.expectEqualStrings("user_x", check.expectedAccount().?);
        try mutation.saveOldAccount(alloc, &session, "user_x");
        try mutation.useOldLogin(alloc, &session, check);
        try std.testing.expectEqualStrings("team_a", session.team_id.?);
    }
    // Checked, it serves the chat's own team; the record keeps team B.
    var loaded = (try loadWith(alloc, &binding)).?;
    defer loaded.deinit(alloc);
    try std.testing.expectEqualStrings("team_a", loaded.team_id.?);
    var old_fx_view = (try loadOldRecord(alloc)).?;
    defer old_fx_view.deinit(alloc);
    try std.testing.expectEqualStrings("team_b", old_fx_view.team_id.?);
    try std.testing.expectEqualStrings("user_x", old_fx_view.fx_account.?);
}

test "a chat whose process learned one account and whose team was picked for another waits, whatever the record says" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var binding: RouteBinding = .init();
    for ([_][]const u8{ ".fx", ".fx/" ++ logins_dir_name, ".fx/" ++ credentials_dir_name }) |dir| {
        try home.tmp.dir.createDirPath(std.testing.io, dir);
    }
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);
    // An older fx wrote the record last, so it says no account.
    try writeTestAuthFile(fx_dir, "{\"version\":1,\"issuer\":\"https://vercel.com\",\"client_id\":\"client\",\"access_token\":\"access\",\"refresh_token\":\"refresh\",\"expires_at_ms\":1,\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\",\"team_id\":\"team_a\"}");
    try home.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".fx/" ++ logins_dir_name ++ "/team_b.json", .data = "{\"version\":2,\"team_id\":\"team_b\",\"old_record_account\":\"user_x\",\"credential\":\"_auth\"}\n", .flags = .{ .permissions = .fromMode(0o600) } });
    try writeTestIndex(&home, "{\"version\":2,\"last\":\"team_b\",\"keys\":[\"team_b\"]}\n");
    try binding.bind("team_b");
    // Another chat under this binding learned account Y on the record.
    binding.noteOldAccount("user_y");
    try std.testing.expect((try loadCheckedWith(alloc, &binding)) == .changed);
    var mutation = (try beginExistingMutationWith(alloc, &binding)).?;
    defer mutation.deinit();
    var session = (try mutation.load(alloc)).?;
    defer session.deinit(alloc);
    try std.testing.expectEqual(OldLoginUse.changed, mutation.oldLoginCheck(session).use);
}

test "configuredClientId trims ASCII whitespace and treats blank values as unset" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    try home.env.put(client_id_env, "  \tcl_custom_123\r\n ");
    home.install();
    try std.testing.expectEqualStrings("cl_custom_123", configuredClientId().?);

    try home.env.put(client_id_env, " \t\r\n ");
    try std.testing.expectEqualStrings(default_client_id, configuredClientId().?);
}

test "HostMutation.delete resets exists and revision_len on deleted and missing" {
    var state: HostStoreTestState = .{};
    var mutation = HostMutation.init(state.provider());
    defer mutation.deinit();
    var loaded = (try mutation.load(std.testing.allocator)).?;
    defer loaded.deinit(std.testing.allocator);
    try std.testing.expect(mutation.exists);
    try std.testing.expect(mutation.revision_len > 0);
    try std.testing.expect(!mutation.isOldRecord());
    try mutation.markEnded(std.testing.allocator);

    // Failed delete must not clear revision tracking.
    state.force_conflict = true;
    try std.testing.expectError(error.OAuthSessionRevisionConflict, mutation.delete(std.testing.allocator));
    try std.testing.expect(mutation.exists);
    try std.testing.expect(mutation.revision_len > 0);

    state.force_conflict = false;
    const deleted = try mutation.delete(std.testing.allocator);
    try std.testing.expect(deleted.session_deleted);
    try std.testing.expect(!mutation.exists);
    try std.testing.expectEqual(@as(usize, 0), mutation.revision_len);

    // Missing outcome also clears stale state.
    try mutation.captureStoredRevision("stale");
    const missing = try mutation.delete(std.testing.allocator);
    try std.testing.expect(!missing.session_deleted);
    try std.testing.expect(!mutation.exists);
    try std.testing.expectEqual(@as(usize, 0), mutation.revision_len);
}

test "presence rejects insecure, empty, and non-regular v2 credentials and Keychain errors as unavailable" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var login = try testLogin(alloc, "token-1", "team_a", null, "acct_test_1");
    defer login.deinit(alloc);
    try signInAsAnotherFx(alloc, login);
    try std.testing.expectEqual(host_contract.SecretStorePresence.present, presence());

    // Group/world-readable v2 credential file -> unavailable.
    var creds = try home.tmp.dir.openDir(std.testing.io, ".fx/" ++ credentials_dir_name, .{});
    defer creds.close(std.testing.io);
    {
        var f = try creds.openFile(std.testing.io, "acct_test_1.json", .{});
        defer f.close(std.testing.io);
        try f.setPermissions(std.testing.io, .fromMode(0o644));
    }
    try std.testing.expectEqual(host_contract.SecretStorePresence.unavailable, presence());

    // 0-byte private v2 credential file -> unavailable.
    try creds.writeFile(std.testing.io, .{
        .sub_path = "acct_test_1.json",
        .data = "",
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    try std.testing.expectEqual(host_contract.SecretStorePresence.unavailable, presence());

    // FIFO in place of v2 credential file -> unavailable without blocking.
    if (comptime builtin.link_libc) {
        const Posix = struct {
            extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
        };
        try creds.deleteFile(std.testing.io, "acct_test_1.json");
        var fifo_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const fifo = try std.mem.printSentinel(&fifo_buf, "{s}/.fx/" ++ credentials_dir_name ++ "/acct_test_1.json", .{home.path}, 0);
        if (Posix.mkfifo(fifo, 0o600) == 0) {
            defer creds.deleteFile(std.testing.io, "acct_test_1.json") catch {}; // remove FIFO so later writeFile does not block
            try std.testing.expectEqual(host_contract.SecretStorePresence.unavailable, presence());
        }
    }

    // Keychain presence error (old record and v2 credential) -> unavailable.
    var keychain: FakeOAuthKeychain = .{ .alloc = alloc, .fail_presence = error.KeychainReadTimedOut };
    defer keychain.deinit();
    keychain.install();
    defer FakeOAuthKeychain.uninstall();
    try std.testing.expectEqual(host_contract.SecretStorePresence.unavailable, presence());

    // Trace filename reports actual v2 path rather than auth.json.
    FakeOAuthKeychain.uninstall();
    try creds.writeFile(std.testing.io, .{
        .sub_path = "acct_test_1.json",
        .data = "x",
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    {
        var f = try creds.openFile(std.testing.io, "acct_test_1.json", .{});
        defer f.close(std.testing.io);
        try f.setPermissions(std.testing.io, .fromMode(0o644));
    }
    var trace_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const trace_file = try std.mem.print(&trace_path_buf, "{s}/auth-trace.log", .{home.path});
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_file, "auth");
    const saved_index = "{\"version\":2,\"last\":\"acct_test_1.team_a\",\"keys\":[\"acct_test_1.team_a\"]}\n";
    try writeTestIndex(&home, "{\"version\":3,\"last\":\"acct_test_1.team_a\",\"keys\":[\"acct_test_1.team_a\"]}");
    try std.testing.expectError(error.CredentialStorageUnavailable, load(alloc));
    try writeTestIndex(&home, saved_index);
    try std.testing.expectError(error.CredentialStorageUnavailable, load(alloc));
    debug_trace.shutdown();
    var tf = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_file, .{});
    defer tf.close(std.testing.io);
    const trace = try io_mod.readFileToEnd(alloc, &tf, 64 * 1024);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "file=logins.json") != null);
    try std.testing.expect(std.mem.find(u8, trace, "file=credentials/acct_test_1.json") != null);
    try std.testing.expect(std.mem.find(u8, trace, "file=auth.json") == null);
}

test "read-only open, presence, and load never chmod an existing 0755 directory to 0700" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var login = try testLogin(alloc, "token-1", "team_a", null, "acct_test_1");
    defer login.deinit(alloc);
    try signInAsAnotherFx(alloc, login);

    const dirs = [_][]const u8{ ".fx", ".fx/" ++ logins_dir_name, ".fx/" ++ credentials_dir_name };
    for (dirs) |sub| {
        var d = try home.tmp.dir.openDir(std.testing.io, sub, .{ .iterate = true });
        defer d.close(std.testing.io);
        try d.setPermissions(std.testing.io, .fromMode(0o755));
    }

    try std.testing.expectEqual(host_contract.SecretStorePresence.present, presence());
    var loaded = (try load(alloc)) orelse return error.TestUnexpectedResult;
    loaded.deinit(alloc);
    var store = (try LoginStore.open(.read_only)) orelse return error.TestUnexpectedResult;
    store.close();

    for (dirs) |sub| {
        const stat = try home.tmp.dir.statFile(std.testing.io, sub, .{ .follow_symlinks = false });
        try std.testing.expectEqual(@as(u32, 0o755), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
    }
}

test "v2 entry and credential reads accept exact 2048B and 65536B limits, empty scope, and pre-write validation" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var store = (try LoginStore.open(.create_if_missing)).?;
    defer store.close();

    // Exact 2048B entry succeeds; 2049B fails with StreamTooLong.
    const entry_head = "{\"version\":2,\"account_id\":\"acct_test_1\",\"team_id\":\"team_a\",\"credential\":\"acct_test_1\"}";
    const entry_buf = try alloc.alloc(u8, login_store.max_entry_bytes + 1);
    defer alloc.free(entry_buf);
    @memcpy(entry_buf[0..entry_head.len], entry_head);
    @memset(entry_buf[entry_head.len..], ' ');
    try home.tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".fx/" ++ logins_dir_name ++ "/acct_test_1.team_a.json",
        .data = entry_buf[0..login_store.max_entry_bytes],
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    var entry = (try store.readEntry(alloc, "acct_test_1.team_a")) orelse return error.TestUnexpectedResult;
    entry.deinit(alloc);
    try home.tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".fx/" ++ logins_dir_name ++ "/acct_test_1.team_a.json",
        .data = entry_buf,
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    try std.testing.expectError(error.StreamTooLong, store.readEntry(alloc, "acct_test_1.team_a"));

    // Exact 65536B credential succeeds (with empty scope); 65537B fails with StreamTooLong.
    const cred_head = "{\"version\":2,\"issuer\":\"https://vercel.com\",\"client_id\":\"client\",\"access_token\":\"tok\",\"refresh_token\":\"ref\",\"expires_at_ms\":1,\"scope\":\"\",\"token_type\":\"Bearer\",\"account_id\":\"acct_test_1\"}";
    const cred_buf = try alloc.alloc(u8, max_auth_file_bytes + 1);
    defer alloc.free(cred_buf);
    @memcpy(cred_buf[0..cred_head.len], cred_head);
    @memset(cred_buf[cred_head.len..], ' ');
    try home.tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".fx/" ++ credentials_dir_name ++ "/acct_test_1.json",
        .data = cred_buf[0..max_auth_file_bytes],
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    var cred = (try store.readCredential(alloc, "acct_test_1")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("", cred.scope);
    cred.deinit(alloc);
    try home.tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".fx/" ++ credentials_dir_name ++ "/acct_test_1.json",
        .data = cred_buf,
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    try std.testing.expectError(error.StreamTooLong, store.readCredential(alloc, "acct_test_1"));

    // v1 empty scope also reads; non-string scope is rejected.
    var v1_empty = try parse(alloc, "{\"version\":1,\"issuer\":\"https://vercel.com\",\"client_id\":\"c\",\"access_token\":\"a\",\"refresh_token\":\"r\",\"expires_at_ms\":1,\"scope\":\"\",\"token_type\":\"Bearer\"}");
    try std.testing.expectEqualStrings("", v1_empty.scope);
    v1_empty.deinit(alloc);
    try std.testing.expectError(error.InvalidAuthSession, parse(alloc, "{\"version\":1,\"issuer\":\"https://vercel.com\",\"client_id\":\"c\",\"access_token\":\"a\",\"refresh_token\":\"r\",\"expires_at_ms\":1,\"scope\":null,\"token_type\":\"Bearer\"}"));

    // Pre-write validation rejects invalid and oversized payloads before store_fn.
    var keychain: FakeOAuthKeychain = .{ .alloc = alloc };
    defer keychain.deinit();
    var kc_store = store;
    kc_store.backend = .macos_keychain;
    kc_store.keychain = keychain.entryBackend();
    var bad = try testLogin(alloc, "a", "team_a", null, "acct_test_1");
    defer bad.deinit(alloc);
    const bad_saved = bad.access_token;
    defer bad.access_token = bad_saved;
    bad.access_token = @constCast("");
    try std.testing.expectError(error.InvalidAuthSession, kc_store.writeCredentialWithLock(alloc, "acct_test_1", bad, null, null));
    bad.access_token = bad_saved;
    try std.testing.expectEqual(@as(usize, 0), keychain.entries.items.len);

    var tokens_only = bad;
    tokens_only.team_id = null;
    tokens_only.team_slug = null;
    const base_text = try stringifyCredential(alloc, tokens_only);
    defer secret.zeroAndFree(alloc, base_text);
    const exact_len = 1 + (max_auth_file_bytes - base_text.len);
    const over = try alloc.alloc(u8, exact_len + 1);
    defer secret.zeroAndFree(alloc, over);
    @memset(over, 'x');
    const v1_base_text = try stringify(alloc, bad);
    defer secret.zeroAndFree(alloc, v1_base_text);
    const v1_exact_len = 1 + (max_auth_file_bytes - v1_base_text.len);
    const v1_over = try alloc.alloc(u8, v1_exact_len + 1);
    defer secret.zeroAndFree(alloc, v1_over);
    @memset(v1_over, 'x');
    bad.access_token = v1_over;
    try std.testing.expectError(error.InvalidAuthSession, publishAndVerifyKeychain(alloc, keychain.backend(), bad));
    try std.testing.expectEqual(@as(usize, 0), keychain.store_calls);
    bad.access_token = over;
    try std.testing.expectError(error.InvalidAuthSession, kc_store.writeCredentialWithLock(alloc, "acct_test_1", bad, null, null));
    try std.testing.expectEqual(@as(usize, 0), keychain.entries.items.len);
    bad.access_token = over[0..exact_len];
    try kc_store.writeCredentialWithLock(alloc, "acct_test_1", bad, null, null);
    try std.testing.expectEqual(@as(usize, 1), keychain.entries.items.len);
}

test "unfileLogin and fileEntry enforce credential pin, capacity with index.contains, and rollback-free order" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var store = (try LoginStore.open(.create_if_missing)).?;
    defer store.close();

    var login_a = try testLogin(alloc, "tok-a", "team_a", null, "acct_test_1");
    defer login_a.deinit(alloc);
    try store.writeCredentialWithLock(alloc, "acct_test_1", login_a, null, null);
    _ = try store.fileEntry(alloc, "acct_test_1.team_a", entryOf(login_a, "acct_test_1"), true, null, null);

    // unfileLogin with mismatched credential leaves the entry untouched and returns .not_removed.
    try std.testing.expectEqual(LoginStore.UnfileResult.not_removed, try store.unfileLogin(alloc, "acct_test_1.team_a", "acct_other", .delete, null));
    try std.testing.expect(home.exists(".fx/" ++ logins_dir_name ++ "/acct_test_1.team_a.json"));

    // fileEntry with mismatched expected_credential fails with SessionChanged.
    try std.testing.expectError(
        error.SessionChanged,
        store.fileEntry(alloc, "acct_test_1.team_a", entryOf(login_a, "acct_test_2"), true, null, "acct_other"),
    );

    // Fill index to max_index_keys.
    var key_buf: [64]u8 = undefined;
    for (1..login_store.max_index_keys) |i| {
        const k = try std.mem.print(&key_buf, "acct_test_1.team_{d}", .{i});
        _ = try store.fileEntry(alloc, k, entryOf(login_a, "acct_test_1"), false, null, null);
    }
    // Adding a brand new key fails before writing its entry file.
    try std.testing.expectError(
        error.TooManyLogins,
        store.fileEntry(alloc, "acct_test_1.overflow", entryOf(login_a, "acct_test_1"), true, null, null),
    );
    try std.testing.expect(!home.exists(".fx/" ++ logins_dir_name ++ "/acct_test_1.overflow.json"));

    // Updating an existing key at full capacity succeeds (index.contains(key) == true).
    const prev = try store.fileEntry(alloc, "acct_test_1.team_a", entryOf(login_a, "acct_test_1"), true, null, "acct_test_1");
    try std.testing.expect(prev == null);

    // Replacing an existing key with a new key at full capacity succeeds and removes replaced entry.
    _ = try store.fileEntry(alloc, "acct_test_1.team_new", entryOf(login_a, "acct_test_1"), true, "acct_test_1.team_1", "acct_test_1");
    try std.testing.expect(home.exists(".fx/" ++ logins_dir_name ++ "/acct_test_1.team_new.json"));
    try std.testing.expect(!home.exists(".fx/" ++ logins_dir_name ++ "/acct_test_1.team_1.json"));
}

test "KeyMutation.beginWithBudget retries moved pins under shared budget, honors cancel_flag, and KeyMutation.load verifies pin" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    {
        var store = (try LoginStore.open(.create_if_missing)).?;
        defer store.close();
        var c1 = try testLogin(alloc, "tok-1", "team_a", null, "acct_test_1");
        defer c1.deinit(alloc);
        var c2 = try testLogin(alloc, "tok-2", "team_a", null, "acct_test_2");
        defer c2.deinit(alloc);
        try store.writeCredentialWithLock(alloc, "acct_test_1", c1, null, null);
        try store.writeCredentialWithLock(alloc, "acct_test_2", c2, null, null);
        _ = try store.fileEntry(alloc, "team_a", .{ .team_id = @constCast("team_a"), .credential = @constCast("acct_test_1") }, true, null, null);
    }

    const Hook = struct {
        var mode: enum { move_once, flip_forever } = .move_once;
        fn run(fx_dir: std.Io.Dir, attempt: usize) void {
            const next = switch (mode) {
                .move_once => if (attempt == 0) "acct_test_2" else return,
                // Entry starts on acct_test_1, so flip to acct_test_2 on even attempts and back on odd attempts.
                .flip_forever => if (attempt % 2 == 0) "acct_test_2" else "acct_test_1",
            };
            var buf: [128]u8 = undefined;
            const body = std.mem.print(&buf, "{{\"version\":2,\"team_id\":\"team_a\",\"credential\":\"{s}\"}}\n", .{next}) catch return;
            fx_dir.writeFile(std.testing.io, .{
                .sub_path = logins_dir_name ++ "/team_a.json",
                .data = body,
                .flags = .{ .permissions = .fromMode(0o600) },
            }) catch {}; // test hook ignores I/O error; assertion below fails
        }
    };
    defer test_on_pin_acquire = null;
    test_on_pin_acquire = Hook.run;

    var key: login_store.KeyBuffer = .{};
    try key.set("team_a");
    {
        const store = (try LoginStore.open(.write_existing)).?;
        var swung = false;
        var mutation = (try KeyMutation.beginWithBudgetOptions(alloc, store, key, LockBudget.start(5_000, null), null, true, &swung)) orelse return error.TestUnexpectedResult;
        defer mutation.deinit();
        try std.testing.expectEqualStrings("acct_test_2", mutation.credential.slice());
        var loaded = (try mutation.load(alloc)) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("tok-2", loaded.access_token);
        loaded.deinit(alloc);

        // If the entry moves after acquire, KeyMutation.load returns null rather than reading unlocked acct_test_1.
        try home.tmp.dir.writeFile(std.testing.io, .{
            .sub_path = ".fx/" ++ logins_dir_name ++ "/team_a.json",
            .data = "{\"version\":2,\"team_id\":\"team_a\",\"credential\":\"acct_test_1\"}\n",
            .flags = .{ .permissions = .fromMode(0o600) },
        });
        try std.testing.expect((try mutation.load(alloc)) == null);
    }

    // Cancelled budget stops immediately.
    const cancelled: std.atomic.Value(bool) = .init(true);
    {
        const store = (try LoginStore.open(.write_existing)).?;
        var swung = false;
        try std.testing.expectError(error.Cancelled, KeyMutation.beginWithBudgetOptions(alloc, store, key, LockBudget.start(5_000, &cancelled), null, true, &swung));
    }

    // Shared budget prevents infinite retry when entry flips on every attempt.
    Hook.mode = .flip_forever;
    {
        const store = (try LoginStore.open(.write_existing)).?;
        var swung = false;
        try std.testing.expectError(error.LockBusy, KeyMutation.beginWithBudgetOptions(alloc, store, key, LockBudget.start(25, null), null, true, &swung));
    }
}

test "StoreMutation drops replaced orphan credential after deinit, F-033 blocks unreadable auth.json when bound, and markEnded preserves auth.json" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var binding: RouteBinding = .init();

    // Unreadable auth.json is refused when bound (F-033).
    try home.tmp.dir.createDirPath(std.testing.io, profile_paths.rootName());
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);
    try writeTestAuthFile(fx_dir, "{corrupt");
    try binding.bind("acct_test_1.team_a");
    try std.testing.expect((try beginExistingMutationWith(alloc, &binding)) == null);
    try std.testing.expect(home.exists(".fx/" ++ auth_file_name));

    // isOldRecord and markEnded preserve legacy auth.json while unfiling _auth entry.
    try writeTestAuthFile(fx_dir, test_session_json);
    {
        var store = (try LoginStore.open(.create_if_missing)).?;
        defer store.close();
        _ = try store.fileEntry(alloc, "team_legacy", .{ .team_id = @constCast("team_legacy"), .credential = @constCast(login_store.old_record_credential) }, true, null, null);
    }
    try binding.bind("team_legacy");
    {
        var mutation = (try beginExistingMutationWith(alloc, &binding)).?;
        defer mutation.deinit();
        try std.testing.expect(mutation.isOldRecord());
        try mutation.markEnded(alloc);
    }
    try std.testing.expect(!home.exists(".fx/" ++ logins_dir_name ++ "/team_legacy.json"));
    try std.testing.expect(home.exists(".fx/" ++ auth_file_name));

    // Direct .old_record mutation is withheld while the ended marker matches, then opens once cleared.
    try binding.bind("team-id");
    try std.testing.expect((try beginExistingMutationWith(alloc, &binding)) == null);
    try fx_dir.deleteFile(std.testing.io, old_record_ended_file_name);
    {
        var mutation = (try beginExistingMutationWith(alloc, &binding)).?;
        defer mutation.deinit();
        try std.testing.expect(mutation == .old_record);
        try std.testing.expect(mutation.isOldRecord());
        try mutation.markEnded(alloc);
    }
    try std.testing.expect(home.exists(".fx/" ++ auth_file_name));

    // Replacing a key's credential during StoreMutation.save drops the orphan only after deinit.
    {
        var store = (try LoginStore.open(.create_if_missing)).?;
        defer store.close();
        var old_login = try testLogin(alloc, "tok-old", "team_b", null, "acct_old");
        defer old_login.deinit(alloc);
        var keep_login = try testLogin(alloc, "tok-keep", "team_a", null, "acct_test_1");
        defer keep_login.deinit(alloc);
        try store.writeCredentialWithLock(alloc, "acct_old", old_login, null, null);
        try store.writeCredentialWithLock(alloc, "acct_test_1", keep_login, null, null);
        _ = try store.fileEntry(alloc, "team_b", .{ .team_id = @constCast("team_b"), .credential = @constCast("acct_old") }, false, null, null);
        _ = try store.fileEntry(alloc, "team_a", .{ .team_id = @constCast("team_a"), .credential = @constCast("acct_test_1") }, true, null, null);
    }
    try binding.bind("team_a");
    var picked = try testLogin(alloc, "tok-keep", "team_b", null, null);
    defer picked.deinit(alloc);
    {
        var mutation = (try beginExistingMutationWith(alloc, &binding)).?;
        var active = true;
        defer if (active) mutation.deinit();
        try std.testing.expect(!mutation.isOldRecord());
        try mutation.save(alloc, picked);
        // Still holding acct_test_1.lock: orphan acct_old.json is not dropped yet.
        try std.testing.expect(home.exists(".fx/" ++ credentials_dir_name ++ "/acct_old.json"));
        mutation.deinit();
        active = false;
    }
    try std.testing.expect(!home.exists(".fx/" ++ credentials_dir_name ++ "/acct_old.json"));
}

test "FakeOAuthKeychain returns KeychainItemNotFound for 0-byte items while dropEmptyOldRecord removes them" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var keychain: FakeOAuthKeychain = .{ .alloc = alloc, .value = try alloc.dupe(u8, "") };
    defer keychain.deinit();
    keychain.install();
    defer FakeOAuthKeychain.uninstall();

    try std.testing.expectEqual(host_contract.SecretStorePresence.present, try keychain.backend().presence());
    try std.testing.expectError(error.KeychainItemNotFound, keychain.backend().load(alloc));

    try home.tmp.dir.createDirPath(std.testing.io, profile_paths.rootName());
    dropEmptyOldRecord(alloc);
    try std.testing.expect(keychain.value == null);
    try std.testing.expectEqual(@as(usize, 1), keychain.delete_calls);
}

test "LoginStore.resolveKey requires a matching expected_old_account for accountless fallback (F-014)" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();

    var store = (try LoginStore.open(.create_if_missing)).?;
    defer store.close();
    var acct_a = try testLogin(alloc, "tok-a", "team_1", "team-one", "acct_test_1");
    defer acct_a.deinit(alloc);
    var acct_b = try testLogin(alloc, "tok-b", "team_1", "team-one", "acct_test_2");
    defer acct_b.deinit(alloc);
    var legacy = try testLogin(alloc, "tok-legacy", "team_a", "team-a-slug", null);
    defer legacy.deinit(alloc);
    try store.writeCredentialWithLock(alloc, "acct_test_1", acct_a, null, null);
    try store.writeCredentialWithLock(alloc, "acct_test_2", acct_b, null, null);
    try store.writeCredentialWithLock(alloc, "c0001020304050607", legacy, null, null);
    _ = try store.fileEntry(alloc, "acct_test_1.team_1", entryOf(acct_a, "acct_test_1"), false, null, null);
    _ = try store.fileEntry(alloc, "acct_test_2.team_1", entryOf(acct_b, "acct_test_2"), false, null, null);
    _ = try store.fileEntry(alloc, "team_a", entryOf(legacy, "c0001020304050607"), true, null, null);

    // Exact index match still succeeds without an expected account.
    const exact = (try store.resolveKey(alloc, "team_a", null)).?;
    try std.testing.expectEqualStrings("team_a", exact.slice());
    // Fallback returns null when expected_old_account is null, even for accountless slug or unique/multiple named entries.
    try std.testing.expect((try store.resolveKey(alloc, "team-a-slug", null)) == null);
    try std.testing.expect((try store.resolveKey(alloc, "team_1", null)) == null);
    try std.testing.expect((try store.resolveKey(alloc, "team_1", "acct_test_3")) == null);
    // Matching expected_old_account resolves only that account's entry.
    const matched = (try store.resolveKey(alloc, "team_1", "acct_test_1")).?;
    try std.testing.expectEqualStrings("acct_test_1.team_1", matched.slice());
}

test "saveSsoGrantWith isolates a per-team grant credential and leaves sibling account credentials untouched" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();

    var binding: RouteBinding = .init();
    var team_1 = try testLogin(alloc, "tok-shared", "team_1", null, "acct_test_1");
    defer team_1.deinit(alloc);
    var team_2 = try testLogin(alloc, "tok-shared", "team_2", null, "acct_test_1");
    defer team_2.deinit(alloc);
    var sso_team_2 = try testLogin(alloc, "tok-sso-2", "team_2", null, "acct_test_1");
    defer sso_team_2.deinit(alloc);
    var non_sso_team_2 = try testLogin(alloc, "tok-replaced", "team_2", null, "acct_test_1");
    defer non_sso_team_2.deinit(alloc);

    const first_outcome = try saveNewSessionGatedDetailedWith(alloc, team_1, save_gate.open, &binding);
    try std.testing.expect(!first_outcome.replaced_shared_credential);
    {
        var mutation = (try beginExistingMutationWith(alloc, &binding)).?;
        defer mutation.deinit();
        try mutation.save(alloc, team_2);
    }

    // Closed gate cancels cleanly without writing a grant credential.
    const ClosedGate = struct {
        fn enter(_: ?*anyopaque) bool {
            return false;
        }
    };
    const not_cancelled = std.atomic.Value(bool).init(false);
    const closed_gate: save_gate.SaveGate = .{
        .context = null,
        .enter_fn = ClosedGate.enter,
        .cancel_flag = &not_cancelled,
    };
    try std.testing.expectError(error.Cancelled, saveSsoGrantWith(alloc, sso_team_2, closed_gate, &binding));

    // Open gate mints a fresh g<16hex> grant and updates only acct_test_1.team_2.
    const grant = try saveSsoGrantWith(alloc, sso_team_2, save_gate.open, &binding);
    try std.testing.expect(login_store.isGrantId(grant.slice()));
    const cred_1 = try entryCredential(alloc, "acct_test_1.team_1");
    defer alloc.free(cred_1);
    const cred_2 = try entryCredential(alloc, "acct_test_1.team_2");
    defer alloc.free(cred_2);
    try std.testing.expectEqualStrings("acct_test_1", cred_1);
    try std.testing.expectEqualStrings(grant.slice(), cred_2);

    var store = (try LoginStore.open(.read_only)).?;
    defer store.close();
    var entry_1 = (try store.readEntry(alloc, "acct_test_1.team_1")).?;
    defer entry_1.deinit(alloc);
    var on_1 = (try store.readLoginFromEntry(alloc, entry_1, null)).?;
    defer on_1.deinit(alloc);
    var entry_2 = (try store.readEntry(alloc, "acct_test_1.team_2")).?;
    defer entry_2.deinit(alloc);
    var on_2 = (try store.readLoginFromEntry(alloc, entry_2, null)).?;
    defer on_2.deinit(alloc);
    try std.testing.expectEqualStrings("tok-shared", on_1.access_token);
    try std.testing.expectEqualStrings("tok-sso-2", on_2.access_token);

    // A non-SSO sign-in targeting acct_test_1 reports overwriting the shared credential.
    const shared_outcome = try saveNewSessionGatedDetailedWith(alloc, non_sso_team_2, save_gate.open, &binding);
    try std.testing.expect(shared_outcome.replaced_shared_credential);
}

test "two RouteBinding instances hold distinct login keys concurrently without interfering" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();

    var login_a = try testLogin(alloc, "tok-a", "team_1", null, "acct_test_1");
    defer login_a.deinit(alloc);
    var login_b = try testLogin(alloc, "tok-b", "team_2", null, "acct_test_2");
    defer login_b.deinit(alloc);
    try signInAsAnotherFx(alloc, login_a);
    try signInAsAnotherFx(alloc, login_b);

    var binding_a: RouteBinding = .init();
    var binding_b: RouteBinding = .init();
    try std.testing.expect(!binding_a.isBound());
    try std.testing.expect(!binding_b.isBound());

    try binding_a.bind("acct_test_1.team_1");
    try binding_b.bind("acct_test_2.team_2");
    try std.testing.expect(binding_a.isBound());
    try std.testing.expect(binding_b.isBound());

    try expectLoadedTokenWith(alloc, &binding_a, "tok-a");
    try expectLoadedTokenWith(alloc, &binding_b, "tok-b");
    const key_a = (try binding_a.keyAlloc(alloc)).?;
    defer alloc.free(key_a);
    const key_b = (try binding_b.keyAlloc(alloc)).?;
    defer alloc.free(key_b);
    try std.testing.expectEqualStrings("acct_test_1.team_1", key_a);
    try std.testing.expectEqualStrings("acct_test_2.team_2", key_b);

    binding_a.clear();
    try std.testing.expect(!binding_a.isBound());
    try std.testing.expect(binding_b.isBound());
}

fn fuzzCredentialRoundtripSize(_: void, smith: *std.testing.Smith) anyerror!void {
    const alloc = std.testing.allocator;
    var buffer: [max_fuzz_entry_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const bytes = buffer[0..len];

    // v1 session record validation and round-trip.
    if (validateSerializedSession(alloc, bytes, schema_version)) {
        try std.testing.expect(bytes.len <= max_auth_file_bytes);
        var session = try parse(alloc, bytes);
        defer session.deinit(alloc);
        const serialized = try stringify(alloc, session);
        defer secret.zeroAndFree(alloc, serialized);
        try std.testing.expect(serialized.len <= max_auth_file_bytes);
        try validateSerializedSession(alloc, serialized, schema_version);
        var again = try parse(alloc, serialized);
        defer again.deinit(alloc);
        try std.testing.expect(sameEntry(session, again));
        try std.testing.expectEqualStrings(session.issuer, again.issuer);
        try std.testing.expectEqualStrings(session.scope, again.scope);
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    }

    // v2 credential record validation and round-trip.
    if (validateSerializedSession(alloc, bytes, entry_schema_version)) {
        try std.testing.expect(bytes.len <= max_auth_file_bytes);
        var entry = try parseCredential(alloc, bytes);
        defer entry.deinit(alloc);
        const serialized = try stringifyCredential(alloc, entry);
        defer secret.zeroAndFree(alloc, serialized);
        try std.testing.expect(serialized.len <= max_auth_file_bytes);
        try validateSerializedSession(alloc, serialized, entry_schema_version);
        var again = try parseCredential(alloc, serialized);
        defer again.deinit(alloc);
        try std.testing.expect(sameEntry(entry, again));
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    }
}

test "credential_roundtrip_size: serialized session validation and round-trip hold on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzCredentialRoundtripSize, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "{}",
            test_session_json,
            "{\"version\":2,\"issuer\":\"https://vercel.com\",\"client_id\":\"c\",\"access_token\":\"a\",\"refresh_token\":\"r\",\"expires_at_ms\":1,\"scope\":\"openid\",\"token_type\":\"Bearer\",\"account_id\":\"user_x\"}\n",
            "{\"version\":99,\"issuer\":\"https://vercel.com\",\"client_id\":\"c\",\"access_token\":\"a\",\"refresh_token\":\"r\",\"expires_at_ms\":1,\"scope\":\"openid\",\"token_type\":\"Bearer\"}",
        }) ++ @import("fuzz_corpus").credential_roundtrip_size.*),
    });
}

test "KeyMutation.delete leaves session_deleted false on swung, corrupt, or missing entry" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();

    var login_a = try testLogin(alloc, "tok-a", "team_a", null, "acct_test_1");
    defer login_a.deinit(alloc);
    try saveNewSession(alloc, login_a);

    // Swung entry: entry now names acct_test_2 -> session_deleted = false, credential kept.
    {
        var binding: RouteBinding = .init();
        try binding.bind("acct_test_1.team_a");
        var mutation = (try beginExistingMutationWith(alloc, &binding)).?;
        defer mutation.deinit();
        try home.tmp.dir.writeFile(std.testing.io, .{
            .sub_path = ".fx/" ++ logins_dir_name ++ "/acct_test_1.team_a.json",
            .data = "{\"version\":2,\"account_id\":\"acct_test_1\",\"team_id\":\"team_a\",\"credential\":\"acct_test_2\"}\n",
            .flags = .{ .permissions = .fromMode(0o600) },
        });
        const res = try mutation.delete(alloc);
        try std.testing.expect(!res.session_deleted);
        try std.testing.expect(!res.local_cleanup_failed);
        try std.testing.expect(home.exists(".fx/" ++ credentials_dir_name ++ "/acct_test_1.json"));
    }

    // Corrupt entry -> local_cleanup_failed = true, session_deleted = false, credential kept.
    try saveNewSession(alloc, login_a);
    {
        var binding: RouteBinding = .init();
        try binding.bind("acct_test_1.team_a");
        var mutation = (try beginExistingMutationWith(alloc, &binding)).?;
        defer mutation.deinit();
        try home.tmp.dir.writeFile(std.testing.io, .{
            .sub_path = ".fx/" ++ logins_dir_name ++ "/acct_test_1.team_a.json",
            .data = "{corrupt",
            .flags = .{ .permissions = .fromMode(0o600) },
        });
        const res = try mutation.delete(alloc);
        try std.testing.expect(!res.session_deleted);
        try std.testing.expect(res.local_cleanup_failed);
        try std.testing.expect(home.exists(".fx/" ++ credentials_dir_name ++ "/acct_test_1.json"));
    }

    // Missing entry -> session_deleted = false, no error, credential kept.
    try saveNewSession(alloc, login_a);
    {
        var binding: RouteBinding = .init();
        try binding.bind("acct_test_1.team_a");
        var mutation = (try beginExistingMutationWith(alloc, &binding)).?;
        defer mutation.deinit();
        try home.tmp.dir.deleteFile(std.testing.io, ".fx/" ++ logins_dir_name ++ "/acct_test_1.team_a.json");
        const res = try mutation.delete(alloc);
        try std.testing.expect(!res.session_deleted);
        try std.testing.expect(!res.local_cleanup_failed);
        try std.testing.expect(home.exists(".fx/" ++ credentials_dir_name ++ "/acct_test_1.json"));
    }
}

test "beginLogoutMutationWith with bound key refuses unreadable auth.json when LoginStore.open fails" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();

    try home.tmp.dir.createDirPath(std.testing.io, profile_paths.rootName());
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);
    try writeTestAuthFile(fx_dir, "{corrupt");
    try fx_dir.writeFile(std.testing.io, .{
        .sub_path = logins_dir_name,
        .data = "not-a-dir",
        .flags = .{ .permissions = .fromMode(0o600) },
    });

    var binding: RouteBinding = .init();
    try binding.bind("acct_test_1.team_a");
    try std.testing.expect((try beginLogoutMutationWith(alloc, &binding)) == null);
    try std.testing.expect(home.exists(".fx/" ++ auth_file_name));
}

test "LoginStore.open write_existing returns null when missing and tightens 0755 dirs while read_only leaves 0755" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();

    try std.testing.expect((try LoginStore.open(.write_existing)) == null);
    try std.testing.expect(!home.exists(".fx"));

    var created = (try LoginStore.open(.create_if_missing)) orelse return error.TestUnexpectedResult;
    created.close();

    const dirs = [_][]const u8{ ".fx", ".fx/" ++ logins_dir_name, ".fx/" ++ credentials_dir_name };
    for (dirs) |sub| {
        var d = try home.tmp.dir.openDir(std.testing.io, sub, .{ .iterate = true });
        defer d.close(std.testing.io);
        try d.setPermissions(std.testing.io, .fromMode(0o755));
    }

    var ro = (try LoginStore.open(.read_only)) orelse return error.TestUnexpectedResult;
    ro.close();
    for (dirs) |sub| {
        const stat = try home.tmp.dir.statFile(std.testing.io, sub, .{ .follow_symlinks = false });
        try std.testing.expectEqual(@as(u32, 0o755), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
    }

    var rw = (try LoginStore.open(.write_existing)) orelse return error.TestUnexpectedResult;
    rw.close();
    for (dirs) |sub| {
        const stat = try home.tmp.dir.statFile(std.testing.io, sub, .{ .follow_symlinks = false });
        try std.testing.expectEqual(@as(u32, 0o700), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
    }
}

test "presenceWith returns unavailable when a v2 entry references a missing credential file" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();

    var login = try testLogin(alloc, "tok-1", "team_a", null, "acct_test_1");
    defer login.deinit(alloc);
    try saveNewSession(alloc, login);
    try std.testing.expectEqual(host_contract.SecretStorePresence.present, presence());

    try home.tmp.dir.deleteFile(std.testing.io, ".fx/" ++ credentials_dir_name ++ "/acct_test_1.json");
    try std.testing.expectEqual(host_contract.SecretStorePresence.unavailable, presence());
}

test "account_id mismatch blocks entry load, credential load, KeyMutation.load, overwrite, and delete" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();

    try std.testing.expect(accountIdsConflict("acct_a", "acct_b"));
    try std.testing.expect(!accountIdsConflict("acct_a", "acct_a"));
    try std.testing.expect(!accountIdsConflict(null, "acct_a"));
    try std.testing.expect(!accountIdsConflict("acct_a", null));

    var store = (try LoginStore.open(.create_if_missing)).?;
    defer store.close();

    var acct_a = try testLogin(alloc, "tok-a", "team_1", null, "acct_a");
    defer acct_a.deinit(alloc);
    try store.writeCredentialWithLock(alloc, "acct_a", acct_a, null, null);
    _ = try store.fileEntry(alloc, "acct_a.team_1", entryOf(acct_a, "acct_a"), true, null, null);

    // Entry key account prefix mismatch is rejected by readEntry.
    try home.tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".fx/" ++ logins_dir_name ++ "/acct_b.team_1.json",
        .data = "{\"version\":2,\"account_id\":\"acct_a\",\"team_id\":\"team_1\",\"credential\":\"acct_a\"}\n",
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    try std.testing.expectError(error.InvalidAuthSession, store.readEntry(alloc, "acct_b.team_1"));

    // Entry-to-credential account mismatch is rejected by readLoginFromEntry and KeyMutation.load.
    try home.tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".fx/" ++ logins_dir_name ++ "/acct_c.team_1.json",
        .data = "{\"version\":2,\"account_id\":\"acct_c\",\"team_id\":\"team_1\",\"credential\":\"acct_a\"}\n",
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    var entry_c = (try store.readEntry(alloc, "acct_c.team_1")).?;
    defer entry_c.deinit(alloc);
    try std.testing.expectError(error.InvalidAuthSession, store.readLoginFromEntry(alloc, entry_c, null));

    try writeTestIndex(&home, "{\"version\":2,\"last\":\"acct_c.team_1\",\"keys\":[\"acct_c.team_1\"]}\n");
    var binding: RouteBinding = .init();
    try binding.bind("acct_c.team_1");
    {
        var mutation = (try beginExistingMutationWith(alloc, &binding)).?;
        defer mutation.deinit();
        try std.testing.expectError(error.InvalidAuthSession, mutation.load(alloc));
    }

    // fileNewLoginWithCredential refuses overwriting a credential owned by another account.
    var acct_other = try testLogin(alloc, "tok-other", "team_1", null, "acct_other");
    defer acct_other.deinit(alloc);
    var cred_a: login_store.CredentialBuffer = .{};
    try cred_a.set("acct_a");
    try std.testing.expectError(
        error.SessionChanged,
        fileNewLoginWithCredential(alloc, &store, acct_other, cred_a, false, save_gate.open, null),
    );
    var kept = (try store.readCredential(alloc, "acct_a")).?;
    defer kept.deinit(alloc);
    try std.testing.expectEqualStrings("tok-a", kept.access_token);

    // fileEntry refuses overwriting an entry whose existing account_id conflicts,
    // including when the existing file has a mismatched prefix (as on case-folded paths).
    var acct_b = try testLogin(alloc, "tok-b", "team_1", null, "acct_b");
    defer acct_b.deinit(alloc);
    try std.testing.expectError(
        error.SessionChanged,
        store.fileEntry(alloc, "acct_b.team_1", entryOf(acct_b, "acct_b"), true, null, null),
    );
    try std.testing.expectError(
        error.SessionChanged,
        store.fileEntry(alloc, "acct_a.team_1", entryOf(acct_b, "acct_b"), true, null, null),
    );

    // deleteCredentialIfAccountMatches, KeyMutation.delete, and dropUnusedCredential
    // skip deleting a credential owned by a different account.
    try std.testing.expect(!try store.deleteCredentialIfAccountMatches(alloc, "acct_a", "acct_other"));
    try std.testing.expect(home.exists(".fx/" ++ credentials_dir_name ++ "/acct_a.json"));

    {
        var mutation = (try beginExistingMutationWith(alloc, &binding)).?;
        defer mutation.deinit();
        _ = try mutation.delete(alloc);
    }
    try std.testing.expect(home.exists(".fx/" ++ credentials_dir_name ++ "/acct_a.json"));

    try store.dropUnusedCredential(alloc, "acct_a", "acct_other");
    try std.testing.expect(home.exists(".fx/" ++ credentials_dir_name ++ "/acct_a.json"));
    try store.dropUnusedCredential(alloc, "acct_a", "acct_a");
    try std.testing.expect(!home.exists(".fx/" ++ credentials_dir_name ++ "/acct_a.json"));
}

test "fileNewLoginWithCredential restores previous shared credential when fileEntry fails" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();

    var team_1 = try testLogin(alloc, "tok-old", "team_1", null, "acct_test_1");
    defer team_1.deinit(alloc);
    var team_2 = try testLogin(alloc, "tok-new", "team_2", null, "acct_test_1");
    defer team_2.deinit(alloc);
    try saveNewSession(alloc, team_1);

    // Block writing the sibling team's entry so fileEntry fails after writeCredentialWithLock.
    try home.tmp.dir.createDirPath(std.testing.io, ".fx/" ++ logins_dir_name ++ "/acct_test_1.team_2.json/blocked");

    const CountSync = struct {
        calls: usize = 0,
        fn syncFile(raw: ?*anyopaque, file: std.Io.File) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            return (io_mod.DurableOps{}).sync_file(null, file);
        }
    };
    var counter: CountSync = .{};
    var store = (try LoginStore.open(.write_existing)).?;
    defer store.close();
    store.durable_ops = .{ .ctx = &counter, .sync_file = CountSync.syncFile };

    var cred: login_store.CredentialBuffer = .{};
    try cred.set("acct_test_1");
    try std.testing.expect(std.meta.isError(fileNewLoginWithCredential(alloc, &store, team_2, cred, true, save_gate.open, null)));
    try std.testing.expect(counter.calls >= 2);

    var loaded = (try load(alloc)) orelse return error.TestUnexpectedResult;
    defer loaded.deinit(alloc);
    try std.testing.expectEqualStrings("tok-old", loaded.access_token);
    try std.testing.expectEqualStrings("tok-old-refresh", loaded.refresh_token);
}

test "KeyMutation.save rejects switching teams on an isolated SSO grant while allowing renewal and initial pick" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();

    var binding: RouteBinding = .init();
    var no_team = try testLogin(alloc, "tok-sso-0", null, null, "acct_test_1");
    defer no_team.deinit(alloc);
    var team_1 = try testLogin(alloc, "tok-sso-1", "team_1", null, "acct_test_1");
    defer team_1.deinit(alloc);
    var team_1_renewed = try testLogin(alloc, "tok-sso-2", "team_1", null, "acct_test_1");
    defer team_1_renewed.deinit(alloc);
    var team_2 = try testLogin(alloc, "tok-hijack", "team_2", null, "acct_test_1");
    defer team_2.deinit(alloc);

    const grant = try saveSsoGrantWith(alloc, no_team, save_gate.open, &binding);
    try std.testing.expect(login_store.isGrantId(grant.slice()));

    // Initial pick from acct_test_1._ onto team_1 is allowed and keeps the grant.
    {
        var mutation = (try beginExistingMutationWith(alloc, &binding)).?;
        defer mutation.deinit();
        try mutation.save(alloc, team_1);
    }
    const picked_cred = try entryCredential(alloc, "acct_test_1.team_1");
    defer alloc.free(picked_cred);
    try std.testing.expectEqualStrings(grant.slice(), picked_cred);

    // Same-team renewal is allowed.
    {
        var mutation = (try beginExistingMutationWith(alloc, &binding)).?;
        defer mutation.deinit();
        try mutation.save(alloc, team_1_renewed);
    }
    try expectLoadedTokenWith(alloc, &binding, "tok-sso-2");

    // Switching to another team on the isolated grant fails without overwriting tokens.
    {
        var mutation = (try beginExistingMutationWith(alloc, &binding)).?;
        defer mutation.deinit();
        try std.testing.expectError(error.SessionChanged, mutation.save(alloc, team_2));
    }
    try std.testing.expect(!home.exists(".fx/" ++ logins_dir_name ++ "/acct_test_1.team_2.json"));
    try expectLoadedTokenWith(alloc, &binding, "tok-sso-2");
}

test "readIndexBytes and readEntry reject 0644 and 0666 permissions" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();

    var login = try testLogin(alloc, "tok-1", "team_a", null, "acct_test_1");
    defer login.deinit(alloc);
    try saveNewSession(alloc, login);

    var store = (try LoginStore.open(.read_only)).?;
    defer store.close();
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);

    for ([_]std.Io.File.Permissions{ .fromMode(0o644), .fromMode(0o666) }) |perms| {
        {
            var index_file = try fx_dir.openFile(std.testing.io, login_index_file_name, .{});
            defer index_file.close(std.testing.io);
            try index_file.setPermissions(std.testing.io, perms);
        }
        try std.testing.expectError(error.InsecureAuthFile, store.readIndexBytes(alloc));
        try std.testing.expectEqual(host_contract.SecretStorePresence.unavailable, presence());
        try std.testing.expectError(error.CredentialStorageUnavailable, load(alloc));
        {
            var index_file = try fx_dir.openFile(std.testing.io, login_index_file_name, .{});
            defer index_file.close(std.testing.io);
            try index_file.setPermissions(std.testing.io, .fromMode(0o600));
        }

        const entry_rel = logins_dir_name ++ "/acct_test_1.team_a.json";
        {
            var entry_file = try fx_dir.openFile(std.testing.io, entry_rel, .{});
            defer entry_file.close(std.testing.io);
            try entry_file.setPermissions(std.testing.io, perms);
        }
        try std.testing.expectError(error.InsecureAuthFile, store.readEntry(alloc, "acct_test_1.team_a"));
        try std.testing.expectEqual(host_contract.SecretStorePresence.unavailable, presence());
        try std.testing.expectError(error.CredentialStorageUnavailable, load(alloc));
        {
            var entry_file = try fx_dir.openFile(std.testing.io, entry_rel, .{});
            defer entry_file.close(std.testing.io);
            try entry_file.setPermissions(std.testing.io, .fromMode(0o600));
        }
    }

    try std.testing.expectEqual(host_contract.SecretStorePresence.present, presence());
    try expectLoadedToken(alloc, "tok-1");
}

test "v2 ended state lives in logins.json while auth-ended stays strictly legacy 64-hex" {
    if (comptime build_options.libfx_kernel) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();

    // Missing profile directory: never creates `.fx`.
    try std.testing.expect(!v2EndedMarkerPresent());
    clearEndedMarker();
    try std.testing.expect(!home.exists(".fx"));

    try home.tmp.dir.createDirPath(std.testing.io, profile_paths.rootName());
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{ .iterate = true });
    defer fx_dir.close(std.testing.io);
    if (comptime builtin.target.os.tag != .windows and builtin.target.os.tag != .wasi) {
        try fx_dir.setPermissions(std.testing.io, .fromMode(0o755));
        try std.testing.expect(!v2EndedMarkerPresent());
        clearEndedMarker();
        const stat = try home.tmp.dir.statFile(std.testing.io, profile_paths.rootName(), .{ .follow_symlinks = false });
        try std.testing.expectEqual(@as(u32, 0o755), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
    }

    // Neither a legacy 64-hex digest nor a literal "v2\n" in auth-ended sets v2 ended state.
    const legacy_line = text_utils.repeat("a", 64) ++ "\n";
    try fx_dir.writeFile(std.testing.io, .{
        .sub_path = old_record_ended_file_name,
        .data = legacy_line,
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    try std.testing.expect(!v2EndedMarkerPresent());
    try fx_dir.writeFile(std.testing.io, .{
        .sub_path = old_record_ended_file_name,
        .data = "v2\n",
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    try std.testing.expect(!v2EndedMarkerPresent());

    var login_a = try testLogin(alloc, "tok-1", "team_a", null, "acct_test_1");
    defer login_a.deinit(alloc);
    var login_b = try testLogin(alloc, "tok-2", "team_b", null, "acct_test_2");
    defer login_b.deinit(alloc);
    try saveNewSession(alloc, login_a);
    try std.testing.expect(!home.exists(".fx/" ++ old_record_ended_file_name));

    try saveNewSession(alloc, login_b);
    // Preserve an existing legacy auth-ended file while retiring a v2 login.
    try fx_dir.writeFile(std.testing.io, .{
        .sub_path = old_record_ended_file_name,
        .data = legacy_line,
        .flags = .{ .permissions = .fromMode(0o600) },
    });

    // Retiring one of two logins adds it to ended_keys with last_ended=false.
    var binding_a: RouteBinding = .init();
    try binding_a.bind("acct_test_1.team_a");
    {
        var mutation = (try beginExistingMutationWith(alloc, &binding_a)).?;
        defer mutation.deinit();
        const res = try mutation.retire(alloc);
        try std.testing.expect(res.session_deleted);
        try std.testing.expect(!res.local_cleanup_failed);
    }
    try std.testing.expect(!v2EndedMarkerPresent());
    try std.testing.expect(v2EndedMarkerPresentWith(&binding_a));
    const kept_marker = try fx_dir.readFileAlloc(std.testing.io, old_record_ended_file_name, alloc, .limited(128));
    defer alloc.free(kept_marker);
    try std.testing.expectEqualStrings(legacy_line, kept_marker);

    // Filing a fresh login for the retired key removes it from ended_keys.
    try saveNewSession(alloc, login_a);
    try std.testing.expect(!v2EndedMarkerPresentWith(&binding_a));
    {
        var idx = try testIndex(alloc);
        defer idx.deinit(alloc);
        try std.testing.expect(!idx.containsEnded("acct_test_1.team_a"));
        try std.testing.expect(!idx.last_ended);
    }

    // Delete acct_test_2 so retiring acct_test_1 leaves keys empty (last_ended=true),
    // even when deleting the entry file fails after logins.json is updated.
    {
        var binding_b: RouteBinding = .init();
        try binding_b.bind("acct_test_2.team_b");
        var mutation = (try beginExistingMutationWith(alloc, &binding_b)).?;
        defer mutation.deinit();
        _ = try mutation.delete(alloc);
    }
    if (comptime builtin.target.os.tag != .windows and builtin.target.os.tag != .wasi) {
        try fx_dir.writeFile(std.testing.io, .{
            .sub_path = old_record_ended_file_name,
            .data = legacy_line,
            .flags = .{ .permissions = .fromMode(0o600) },
        });
        var mutation = (try beginExistingMutationWith(alloc, &binding_a)).?;
        defer mutation.deinit();
        const FailDelete = struct {
            sync_calls: usize = 0,
            fn syncDir(raw: ?*anyopaque, dir: std.Io.Dir) anyerror!void {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                self.sync_calls += 1;
                // Call 1 is logins.json (succeeds); call 2 is deleteEntry sync_dir (fails).
                if (self.sync_calls == 2) return error.DirectorySyncFailed;
                return (io_mod.DurableOps{}).sync_dir(null, dir);
            }
        };
        var ops_state: FailDelete = .{};
        mutation.key.store.durable_ops = .{ .ctx = &ops_state, .sync_dir = FailDelete.syncDir };
        const res = try mutation.retire(alloc);
        try std.testing.expect(res.session_deleted);
        try std.testing.expect(res.local_cleanup_failed);
        try std.testing.expect(v2EndedMarkerPresent());
        try std.testing.expect(v2EndedMarkerPresentWith(&binding_a));
        const still_legacy = try fx_dir.readFileAlloc(std.testing.io, old_record_ended_file_name, alloc, .limited(128));
        defer alloc.free(still_legacy);
        try std.testing.expectEqualStrings(legacy_line, still_legacy);
    } else {
        var mutation = (try beginExistingMutationWith(alloc, &binding_a)).?;
        defer mutation.deinit();
        _ = try mutation.retire(alloc);
        try std.testing.expect(v2EndedMarkerPresent());
    }

    // clearEndedMarker clears logins.json ended state and removes auth-ended.
    clearEndedMarker();
    try std.testing.expect(!v2EndedMarkerPresent());
    try std.testing.expect(!v2EndedMarkerPresentWith(&binding_a));
    try std.testing.expect(!home.exists(".fx/" ++ old_record_ended_file_name));

    // isOldRecordEnded requires an exact 64-hex line ending in '\n' and rejects symlinks.
    try writeTestAuthFile(fx_dir, test_session_json);
    var parsed_legacy = try parse(alloc, test_session_json);
    defer parsed_legacy.deinit(alloc);
    const digest = oldRecordDigest(parsed_legacy);
    var exact_line: [65]u8 = undefined;
    @memcpy(exact_line[0..64], &digest);
    exact_line[64] = '\n';
    try fx_dir.writeFile(std.testing.io, .{
        .sub_path = old_record_ended_file_name,
        .data = &exact_line,
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    try std.testing.expect(isOldRecordEnded(parsed_legacy));

    // Missing trailing newline or extra line is rejected.
    try fx_dir.writeFile(std.testing.io, .{
        .sub_path = old_record_ended_file_name,
        .data = &digest,
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    try std.testing.expect(!isOldRecordEnded(parsed_legacy));
    var with_extra: [68]u8 = undefined;
    @memcpy(with_extra[0..65], &exact_line);
    @memcpy(with_extra[65..68], "v2\n");
    try fx_dir.writeFile(std.testing.io, .{
        .sub_path = old_record_ended_file_name,
        .data = &with_extra,
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    try std.testing.expect(!isOldRecordEnded(parsed_legacy));

    // NativeMutation.delete removes auth-ended once the legacy record is deleted.
    try fx_dir.writeFile(std.testing.io, .{
        .sub_path = old_record_ended_file_name,
        .data = &exact_line,
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    {
        var mutation = (try beginLogoutMutationWith(alloc, null)).?;
        defer mutation.deinit();
        _ = try mutation.delete(alloc);
    }
    try std.testing.expect(!home.exists(".fx/" ++ old_record_ended_file_name));

    if (comptime builtin.target.os.tag != .windows and builtin.target.os.tag != .wasi) {
        try fx_dir.writeFile(std.testing.io, .{
            .sub_path = "marker-target",
            .data = &exact_line,
            .flags = .{ .permissions = .fromMode(0o600) },
        });
        defer fx_dir.deleteFile(std.testing.io, "marker-target") catch {}; // cleanup temp symlink target
        try fx_dir.symLink(std.testing.io, "marker-target", old_record_ended_file_name, .{ .is_directory = false });
        defer fx_dir.deleteFile(std.testing.io, old_record_ended_file_name) catch {}; // cleanup temp symlink
        try std.testing.expect(!isOldRecordEnded(parsed_legacy));
    }
}

test "lockIndexWith and lockCredentialWith report per-acquisition waited_ms under an older LockBudget" {
    if (comptime build_options.libfx_kernel) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();

    var store = (try LoginStore.open(.create_if_missing)).?;
    defer store.close();

    sign_in_trace.reset();
    defer sign_in_trace.reset();
    const stale_budget: LockBudget = .{
        .started = io_mod.awakeMilliTimestamp() -| 500,
        .wait_ms = 5_000,
    };
    var idx_lock = try store.lockIndexWith(stale_budget);
    idx_lock.release();
    var cred_lock = try store.lockCredentialWith("acct_test_1", stale_budget);
    cred_lock.lock.release();

    var events: [sign_in_trace.ring_capacity]sign_in_trace.Event = undefined;
    try std.testing.expectEqual(@as(usize, 2), sign_in_trace.snapshot(&events));
    const prefixes = [_][]const u8{
        "lock=index outcome=taken waited_ms=",
        "lock=credential outcome=taken waited_ms=",
    };
    for (events[0..2], prefixes) |*event, prefix| {
        const detail = event.detail();
        try std.testing.expect(std.mem.startsWith(u8, detail, prefix));
        const waited_ms = try std.fmt.parseInt(i64, detail[prefix.len..], 10);
        try std.testing.expect(waited_ms >= 0 and waited_ms < 250);
    }
}

test "openExistingPrivateDir strips sticky and setgid mode bits back to 0o700" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var parent = io_mod.VerifiedDir{
        .dir = try tmp.dir.openDir(io, ".", .{ .iterate = true, .follow_symlinks = false }),
    };
    defer parent.close();

    // Rejects empty, dot, dot-dot, and nested paths before opening or changing parent mode.
    try parent.dir.setPermissions(io, .fromMode(0o755));
    for ([_][]const u8{ "", ".", "..", "a/b" }) |bad| {
        try std.testing.expectError(error.DurablePathUnsafe, openExistingPrivateDir(&parent, bad));
    }
    const parent_after = try parent.dir.stat(io);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o755), parent_after.permissions.toMode() & 0o777);

    for ([_]std.posix.mode_t{ 0o1700, 0o2700 }) |mode| {
        const name = if (mode == 0o1700) "sticky" else "setgid";
        try parent.dir.createDirPath(io, name);
        {
            var raw = try parent.dir.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
            defer raw.close(io);
            raw.setPermissions(io, std.Io.File.Permissions.fromMode(mode)) catch return error.SkipZigTest;
            const before = try raw.stat(io);
            if ((before.permissions.toMode() & 0o7777) != mode) continue;
        }
        var verified = try openExistingPrivateDir(&parent, name);
        defer verified.close();
        const after = try verified.dir.stat(io);
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), after.permissions.toMode() & 0o7777);
    }
}

test "KeyMutation.save persists rotated tokens for referenced credentials and old_record without rolling back" {
    if (comptime build_options.libfx_kernel) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();

    // Sibling entry still references acct_test_1 when team_1's pin swings: persist RT1, return SessionChanged.
    var team_1 = try testLogin(alloc, "tok-0", "team_1", "slug-1", "acct_test_1");
    defer team_1.deinit(alloc);
    var team_2 = try testLogin(alloc, "tok-0", "team_2", "slug-2", "acct_test_1");
    defer team_2.deinit(alloc);
    var renewed_1 = try testLogin(alloc, "tok-rt1", "team_1", "slug-1", "acct_test_1");
    defer renewed_1.deinit(alloc);
    var binding_1: RouteBinding = .init();
    try saveNewSessionWith(alloc, team_1, &binding_1);
    {
        var mutation = (try beginExistingMutationWith(alloc, &binding_1)).?;
        defer mutation.deinit();
        try mutation.save(alloc, team_2);
    }
    try binding_1.bind("acct_test_1.team_1");
    {
        var mutation = (try beginExistingMutationWith(alloc, &binding_1)).?;
        defer mutation.deinit();
        try home.tmp.dir.writeFile(std.testing.io, .{
            .sub_path = ".fx/" ++ logins_dir_name ++ "/acct_test_1.team_1.json",
            .data = "{\"version\":2,\"account_id\":\"acct_test_1\",\"team_id\":\"team_1\",\"credential\":\"acct_other\"}\n",
            .flags = .{ .permissions = .fromMode(0o600) },
        });
        try std.testing.expectError(error.SessionChanged, mutation.save(alloc, renewed_1));
    }
    var binding_2: RouteBinding = .init();
    try binding_2.bind("acct_test_1.team_2");
    var sibling = (try loadWith(alloc, &binding_2)) orelse return error.TestExpectedLogin;
    defer sibling.deinit(alloc);
    try std.testing.expectEqualStrings("tok-rt1-refresh", sibling.refresh_token);

    // When no listed entry references the credential, a swung pin skips writing tokens.
    var solo = try testLogin(alloc, "tok-solo-0", "team_s", null, "acct_solo");
    defer solo.deinit(alloc);
    var solo_renewed = try testLogin(alloc, "tok-solo-1", "team_s", null, "acct_solo");
    defer solo_renewed.deinit(alloc);
    var solo_binding: RouteBinding = .init();
    try saveNewSessionWith(alloc, solo, &solo_binding);
    {
        var mutation = (try beginExistingMutationWith(alloc, &solo_binding)).?;
        defer mutation.deinit();
        try home.tmp.dir.writeFile(std.testing.io, .{
            .sub_path = ".fx/" ++ logins_dir_name ++ "/acct_solo.team_s.json",
            .data = "{\"version\":2,\"account_id\":\"acct_solo\",\"team_id\":\"team_s\",\"credential\":\"acct_other\"}\n",
            .flags = .{ .permissions = .fromMode(0o600) },
        });
        try std.testing.expectError(error.SessionChanged, mutation.save(alloc, solo_renewed));
    }
    {
        var store = (try LoginStore.open(.read_only)).?;
        defer store.close();
        var cred = (try store.readCredential(alloc, "acct_solo")).?;
        defer cred.deinit(alloc);
        try std.testing.expectEqualStrings("tok-solo-0-refresh", cred.refresh_token);
    }

    // For .old_record hold, rotated tokens are still written even when the entry pin swings.
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);
    try writeTestAuthFile(fx_dir, test_session_json);
    {
        var store = (try LoginStore.open(.write_existing)).?;
        defer store.close();
        _ = try store.fileEntry(alloc, "team_legacy", .{ .team_id = @constCast("team_legacy"), .credential = @constCast(login_store.old_record_credential) }, false, null, null);
    }
    var legacy_binding: RouteBinding = .init();
    try legacy_binding.bind("team_legacy");
    var legacy_renewed = try testLogin(alloc, "tok-old-rt1", "team_legacy", null, null);
    defer legacy_renewed.deinit(alloc);
    {
        var mutation = (try beginExistingMutationWith(alloc, &legacy_binding)).?;
        defer mutation.deinit();
        try home.tmp.dir.writeFile(std.testing.io, .{
            .sub_path = ".fx/" ++ logins_dir_name ++ "/team_legacy.json",
            .data = "{\"version\":2,\"team_id\":\"team_legacy\",\"credential\":\"acct_other\"}\n",
            .flags = .{ .permissions = .fromMode(0o600) },
        });
        try std.testing.expectError(error.SessionChanged, mutation.save(alloc, legacy_renewed));
    }
    var legacy_after = (try loadOldRecord(alloc)).?;
    defer legacy_after.deinit(alloc);
    try std.testing.expectEqualStrings("tok-old-rt1-refresh", legacy_after.refresh_token);
    try std.testing.expectEqualStrings("team-id", legacy_after.team_id.?);

    // Post-write fileEntryWithPin failure (slug update blocked) never rolls back rotated tokens.
    var team_2_slug = try testLogin(alloc, "tok-rt2", "team_2", "slug-2-new", "acct_test_1");
    defer team_2_slug.deinit(alloc);
    {
        var mutation = (try beginExistingMutationWith(alloc, &binding_2)).?;
        defer mutation.deinit();
        const FailSecondSync = struct {
            calls: usize = 0,
            fn syncFile(raw: ?*anyopaque, file: std.Io.File) anyerror!void {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                self.calls += 1;
                if (self.calls == 2) return error.NoSpaceLeft;
                return (io_mod.DurableOps{}).sync_file(null, file);
            }
        };
        var state: FailSecondSync = .{};
        mutation.key.store.durable_ops = .{ .ctx = &state, .sync_file = FailSecondSync.syncFile };
        try std.testing.expectError(error.DurableReplacePreRenameFailed, mutation.save(alloc, team_2_slug));
    }
    var sibling_after = (try loadWith(alloc, &binding_2)) orelse return error.TestExpectedLogin;
    defer sibling_after.deinit(alloc);
    try std.testing.expectEqualStrings("tok-rt2-refresh", sibling_after.refresh_token);
}

test "fileEntryWithPin orders index before entry for in-place updates and preserves entry on post-rename failure" {
    if (comptime build_options.libfx_kernel) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();

    var store = (try LoginStore.open(.create_if_missing)).?;
    defer store.close();
    var login_a = try testLogin(alloc, "tok-a", "team_a", "slug-a", "acct_1");
    defer login_a.deinit(alloc);
    var login_b = try testLogin(alloc, "tok-b", "team_b", "slug-b", "acct_1");
    defer login_b.deinit(alloc);
    var login_c = try testLogin(alloc, "tok-c", "team_c", "slug-c", "acct_1");
    defer login_c.deinit(alloc);
    try store.writeCredentialWithLock(alloc, "acct_1", login_a, null, null);
    _ = try store.fileEntry(alloc, "acct_1.team_a", entryOf(login_a, "acct_1"), true, null, null);
    _ = try store.fileEntry(alloc, "acct_1.team_b", entryOf(login_b, "acct_1"), true, null, null);

    // In-place overwrite when make_last changes last: index writes before entry; failure leaves entry intact.
    const FailNthFile = struct {
        fail_on: usize,
        calls: usize = 0,
        fn syncFile(raw: ?*anyopaque, file: std.Io.File) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            if (self.calls == self.fail_on) return error.NoSpaceLeft;
            return (io_mod.DurableOps{}).sync_file(null, file);
        }
    };
    var fail_first: FailNthFile = .{ .fail_on = 1 };
    store.durable_ops = .{ .ctx = &fail_first, .sync_file = FailNthFile.syncFile };
    var login_a_new = try testLogin(alloc, "tok-a", "team_a", "slug-a-2", "acct_1");
    defer login_a_new.deinit(alloc);
    try std.testing.expectError(
        error.DurableReplacePreRenameFailed,
        store.fileEntry(alloc, "acct_1.team_a", entryOf(login_a_new, "acct_1"), true, null, "acct_1"),
    );
    try std.testing.expectEqual(@as(usize, 1), fail_first.calls);
    store.durable_ops = .{};
    var kept_a = (try store.readEntry(alloc, "acct_1.team_a")).?;
    defer kept_a.deinit(alloc);
    try std.testing.expectEqualStrings("slug-a", kept_a.team_slug.?);

    // New entry: pre-rename index failure removes the newly written unindexed entry.
    var fail_second: FailNthFile = .{ .fail_on = 2 };
    store.durable_ops = .{ .ctx = &fail_second, .sync_file = FailNthFile.syncFile };
    try std.testing.expectError(
        error.DurableReplacePreRenameFailed,
        store.fileEntry(alloc, "acct_1.team_c", entryOf(login_c, "acct_1"), true, null, null),
    );
    store.durable_ops = .{};
    try std.testing.expect(!home.exists(".fx/" ++ logins_dir_name ++ "/acct_1.team_c.json"));

    // New entry via fileNewLoginWithCredential: post-rename index failure keeps entry and credential.
    const FailNthDir = struct {
        fail_on: usize,
        calls: usize = 0,
        fn syncDir(raw: ?*anyopaque, dir: std.Io.Dir) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            if (self.calls == self.fail_on) return error.DirectorySyncFailed;
            return (io_mod.DurableOps{}).sync_dir(null, dir);
        }
    };
    var login_d = try testLogin(alloc, "tok-d", "team_d", null, "acct_d");
    defer login_d.deinit(alloc);
    var cred_d: login_store.CredentialBuffer = .{};
    try cred_d.set("acct_d");
    var fail_dir: FailNthDir = .{ .fail_on = 3 };
    store.durable_ops = .{ .ctx = &fail_dir, .sync_dir = FailNthDir.syncDir };
    try std.testing.expectError(
        error.DurableReplacePostRenameFailed,
        fileNewLoginWithCredential(alloc, &store, login_d, cred_d, false, save_gate.open, null),
    );
    store.durable_ops = .{};
    try std.testing.expect(home.exists(".fx/" ++ credentials_dir_name ++ "/acct_d.json"));
    try std.testing.expect(home.exists(".fx/" ++ logins_dir_name ++ "/acct_d.team_d.json"));
    var idx = try store.readIndex(alloc);
    defer idx.deinit(alloc);
    try std.testing.expect(idx.contains("acct_d.team_d"));
}

test "isolated SSO grants block pinned and old-record overwrites while loadStoredTeam and switchToStoredTeamWith switch cleanly" {
    if (comptime build_options.libfx_kernel) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();

    var binding: RouteBinding = .init();
    var team_1 = try testLogin(alloc, "tok-shared", "team_1", "one", "acct_1");
    defer team_1.deinit(alloc);
    var team_2 = try testLogin(alloc, "tok-sso", "team_2", "two", "acct_1");
    defer team_2.deinit(alloc);
    try saveNewSessionWith(alloc, team_1, &binding);
    const grant = try saveSsoGrantWith(alloc, team_2, save_gate.open, &binding);
    try std.testing.expect(login_store.isGrantId(grant.slice()));

    // Pinned overwrite of a grant entry with a different credential fails with SessionChanged.
    {
        var store = (try LoginStore.open(.write_existing)).?;
        defer store.close();
        try std.testing.expectError(
            error.SessionChanged,
            store.fileEntryWithPin(alloc, "acct_1.team_2", entryOf(team_2, "acct_1"), true, null, "acct_1.team_1", "acct_1"),
        );
        // Same-credential update (slug change) is allowed.
        var team_2_slug = try testLogin(alloc, "tok-sso", "team_2", "two-new", "acct_1");
        defer team_2_slug.deinit(alloc);
        _ = try store.fileEntryWithPin(alloc, "acct_1.team_2", entryOf(team_2_slug, grant.slice()), true, null, "acct_1.team_2", grant.slice());
    }

    // loadStoredTeam reads team_1 without moving binding or index.last.
    {
        var loaded = (try loadStoredTeam(alloc, "acct_1", "team_1", "one")) orelse return error.TestExpectedLogin;
        defer loaded.deinit(alloc);
        try std.testing.expectEqualStrings("tok-shared", loaded.access_token);
        var idx = try testIndex(alloc);
        defer idx.deinit(alloc);
        try std.testing.expectEqualStrings("acct_1.team_2", idx.last.?);
    }
    try std.testing.expect((try loadStoredTeam(alloc, "acct_1", "team_missing", null)) == null);
    try std.testing.expect(!try switchToStoredTeamWith(alloc, "acct_1", "team_missing", null, &binding));

    // switchToStoredTeamWith moves last and binding from the grant team back to team_1.
    try std.testing.expect(try switchToStoredTeamWith(alloc, "acct_1", "team_1", "one", &binding));
    {
        var idx = try testIndex(alloc);
        defer idx.deinit(alloc);
        try std.testing.expectEqualStrings("acct_1.team_1", idx.last.?);
        const bound_key = (try binding.keyAlloc(alloc)).?;
        defer alloc.free(bound_key);
        try std.testing.expectEqualStrings("acct_1.team_1", bound_key);
    }

    // Account conflict on the listed entry is rejected with SessionChanged.
    try home.tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".fx/" ++ logins_dir_name ++ "/acct_1.team_1.json",
        .data = "{\"version\":2,\"account_id\":\"acct_other\",\"team_id\":\"team_1\",\"credential\":\"acct_1\"}\n",
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    try std.testing.expectError(error.SessionChanged, loadStoredTeam(alloc, "acct_1", "team_1", null));
    try std.testing.expectError(error.SessionChanged, switchToStoredTeamWith(alloc, "acct_1", "team_1", null, &binding));

    // saveOldRecordLogin refuses to overwrite an existing grant entry.
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);
    try writeTestAuthFile(fx_dir, test_session_json);
    var legacy_sso = try testLogin(alloc, "tok-legacy-sso", "team_sso", null, null);
    defer legacy_sso.deinit(alloc);
    const legacy_grant = try saveSsoGrantWith(alloc, legacy_sso, save_gate.open, null);
    var legacy_binding: RouteBinding = .init();
    try legacy_binding.bind("team-id");
    {
        var mutation = (try beginExistingMutationWith(alloc, &legacy_binding)).?;
        defer mutation.deinit();
        try std.testing.expectError(error.SessionChanged, mutation.save(alloc, legacy_sso));
    }
    const still_grant = try entryCredential(alloc, "team_sso");
    defer alloc.free(still_grant);
    try std.testing.expectEqualStrings(legacy_grant.slice(), still_grant);
    try std.testing.expect(!home.exists(".fx/" ++ logins_dir_name ++ "/team-id.json"));

    // Full non-SSO re-login (expected_credential == null) still replaces a grant entry.
    var team_2_plain = try testLogin(alloc, "tok-plain", "team_2", "two", "acct_1");
    defer team_2_plain.deinit(alloc);
    try saveNewSessionWith(alloc, team_2_plain, &binding);
    const replaced_cred = try entryCredential(alloc, "acct_1.team_2");
    defer alloc.free(replaced_cred);
    try std.testing.expectEqualStrings("acct_1", replaced_cred);
}

test "RouteBinding.adoptIfUnbound preserves bound key and adopts missing legacy metadata without overwriting conflicts" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();

    var target: RouteBinding = .init();
    var source: RouteBinding = .init();
    try target.bind("team_a");
    try source.bind("team_a");
    source.noteOldAccount("acct_1");
    var s1 = try testLogin(alloc, "tok-1", "team_a", "slug-a", null);
    defer s1.deinit(alloc);
    source.noteOldTeam(s1);

    target.adoptIfUnbound(&source);
    const key = (try target.keyAlloc(alloc)).?;
    defer alloc.free(key);
    try std.testing.expectEqualStrings("team_a", key);
    const adopted_acct = target.oldAccount().?;
    try std.testing.expectEqualStrings("acct_1", adopted_acct.slice());
    const adopted_team = target.oldTeam();
    const adopted_id = adopted_team.id.?;
    const adopted_slug = adopted_team.slug.?;
    try std.testing.expectEqualStrings("team_a", adopted_id.slice());
    try std.testing.expectEqualStrings("slug-a", adopted_slug.slice());

    var conflicting: RouteBinding = .init();
    try conflicting.bind("team_a");
    conflicting.noteOldAccount("acct_2");
    var s2 = try testLogin(alloc, "tok-2", "team_b", "slug-b", null);
    defer s2.deinit(alloc);
    conflicting.noteOldTeam(s2);
    target.adoptIfUnbound(&conflicting);
    const kept_acct = target.oldAccount().?;
    try std.testing.expectEqualStrings("acct_1", kept_acct.slice());
    const kept_team = target.oldTeam();
    const kept_id = kept_team.id.?;
    const kept_slug = kept_team.slug.?;
    try std.testing.expectEqualStrings("team_a", kept_id.slice());
    try std.testing.expectEqualStrings("slug-a", kept_slug.slice());

    var other_target: RouteBinding = .init();
    try other_target.bind("team_other");
    other_target.adoptIfUnbound(&source);
    const other_key = (try other_target.keyAlloc(alloc)).?;
    defer alloc.free(other_key);
    try std.testing.expectEqualStrings("team_other", other_key);
    try std.testing.expect(other_target.oldAccount() == null);
    try std.testing.expect(!other_target.oldTeam().known());
}
