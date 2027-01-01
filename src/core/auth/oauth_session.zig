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
const auth_file_name = profile_paths.auth_file_name;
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
/// credential (`sdk/README.md`). So its native addon leaves the login store
/// out, as a wasm host's builds leave out the native one.
const without_login_store = !host_target.is_wasm and build_options.libfx_kernel;

/// Whether this process's key, or else the last key, has a login, or the old
/// record holds one, which a read serves in place. It reads no secret and
/// binds nothing.
pub fn presence() host_contract.SecretStorePresence {
    if (comptime host_target.is_wasm) return oldRecordPresence();
    if (comptime without_login_store) return .missing;
    // An old record file that fx cannot trust, such as one others can read,
    // stays unavailable: a read refuses it.
    const old_file = oldRecordFilePresence();
    if (old_file != .missing) return old_file;
    if (storageBackend() == .macos_keychain) {
        const present = keychainBackend().presence() catch .missing;
        if (present == .present) return .present;
    }
    var store = (LoginStore.open(false) catch return .unavailable) orelse return .missing;
    defer store.close();
    var key: login_store.KeyBuffer = .{};
    if (!boundKey(&key)) {
        // One fx cannot parse names no last key, so a process that binds
        // none has no login until a sign-in rebuilds it
        // (`LoginStore.readIndexForChange`).
        var scratch: [login_store.max_index_read_bytes]u8 = undefined;
        var buffer_first: std.heap.BufferFirstAllocator = .init(&scratch, std.heap.page_allocator);
        const index_alloc = buffer_first.allocator();
        var index = store.readIndex(index_alloc) catch |err| return if (err == error.InvalidLoginIndex) .missing else .unavailable;
        defer index.deinit(index_alloc);
        const last = index.last orelse return .missing;
        key.set(last) catch return .unavailable;
    }
    var scratch: [login_store.max_entry_bytes * 2]u8 = undefined;
    var buffer_first: std.heap.BufferFirstAllocator = .init(&scratch, std.heap.page_allocator);
    const entry_alloc = buffer_first.allocator();
    var entry = (store.readEntry(entry_alloc, key.slice()) catch return .unavailable) orelse return .missing;
    defer entry.deinit(entry_alloc);
    return if (store.credentialPresent(entry.credential)) .present else .missing;
}

fn oldRecordPresence() host_contract.SecretStorePresence {
    const file_presence = session_presence.profileFile(
        auth_file_name,
        max_auth_file_bytes,
    );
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
    if (comptime host_target.is_wasm) return;
    if (comptime without_login_store) return error.CredentialStorageUnavailable;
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
    var store = (LoginStore.open(false) catch |err| {
        debug_trace.logf("auth", "sign-in refused reason=login_store_open err={t}", .{err});
        return error.CredentialStorageUnavailable;
    }) orelse return;
    defer store.close();
    try requireWritableInStore(&store.fx_dir, login_index_lock_name, "index_lock");
    try requireWritableInStore(&store.fx_dir, login_index_file_name, "index");
    var index_scratch: [login_store.max_index_read_bytes]u8 = undefined;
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

const MutationLockProbe = struct {
    fx_dir: std.Io.Dir,
    signaled: bool = false,

    fn tryLock(raw_ctx: ?*anyopaque, file: std.Io.File) anyerror!bool {
        const locked = try file.tryLock(io_mod.getIo(), .exclusive);
        const self: *MutationLockProbe = @ptrCast(@alignCast(raw_ctx.?));
        if (!locked and !self.signaled) {
            signalE2ELockContention(self.fx_dir);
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
    if (stat.kind != .file or stat.nlink != 1 or stat.permissions.toMode() & 0o077 != 0) {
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
    try keychain.store(bytes);
    const persisted = keychain.load(alloc) catch |err| switch (err) {
        error.KeychainItemNotFound => return error.OAuthSessionKeychainWriteMismatch,
        else => return err,
    } orelse return error.OAuthSessionKeychainWriteMismatch;
    defer secret.zeroAndFree(alloc, persisted);
    if (!std.mem.eql(u8, bytes, persisted)) return error.OAuthSessionKeychainWriteMismatch;
}

fn authFileExists(fx_dir: *std.Io.Dir) !bool {
    _ = fx_dir.statFile(io_mod.getIo(), auth_file_name, .{}) catch |err| switch (err) {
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

/// The login key of this fx process. It binds to the index's last key on the
/// first read, and moves only by the person's choice in this process: a
/// sign-in or team pick here. Another process's sign-in never moves it
/// (`LoginPerTeam.tla` `NoSilentMove`). It holds for one profile: a read
/// under another HOME, as each test has, starts unbound.
const ProcessKey = struct {
    mutex: std.Io.Mutex = .init,
    key: login_store.KeyBuffer = .{},
    home: [std.Io.Dir.max_path_bytes]u8 = undefined,
    home_len: usize = 0,
    bound: bool = false,
    /// The account fx checked the old record's login belongs to, for this
    /// process's chats that use that login; null until fx checks or reads
    /// it (`checkOldLogin`).
    old_account: ?login_store.KeyBuffer = null,
    /// The team the old record named when this process took it in place:
    /// the team its chats keep when an older fx moves the record to another
    /// team and fx checks the account is still the same (`OldLoginTeam`).
    old_team: OldLoginTeam = .{},
    /// The issuer names no account for an access token, so fx cannot check
    /// one: the old record's login is used as it is (`OldLoginCheck.learn`).
    old_account_uncheckable: bool = false,
    /// SHA-256 digest of the old record's `(access_token, refresh_token)` pair
    /// while no checked account is known (`old_account == null`), so a rewrite
    /// by another process is not adopted without account proof.
    old_tokens_digest: ?[old_tokens_digest_len]u8 = null,
    /// True after `checkOldLoginAccount` stamped `fx_account` on an unrotated
    /// legacy record via `userinfo` (which verifies only the access token, not
    /// a potentially spliced refresh token); cleared on this process's own save
    /// or `forgetProcessOldLogin`.
    old_rt_unverified: bool = false,
    /// The raw team stored in the old record when an entry naming it was first
    /// read without a checked account, kept separate from `old_team` (which
    /// tracks an in-place take).
    old_record_team: OldLoginTeam = .{},
};
var process_key: ProcessKey = .{};

const old_tokens_digest_len = std.crypto.hash.sha2.Sha256.digest_length;

/// A team as the old record names it: by id, by slug, or both.
const OldLoginTeam = struct {
    id: ?login_store.KeyBuffer = null,
    slug: ?login_store.KeyBuffer = null,

    fn of(session: Session) OldLoginTeam {
        var team: OldLoginTeam = .{};
        if (session.team_id) |value| {
            var buffer: login_store.KeyBuffer = .{};
            if (buffer.set(value)) |_| {
                team.id = buffer;
            } else |_| {}
        }
        if (session.team_slug) |value| {
            var buffer: login_store.KeyBuffer = .{};
            if (buffer.set(value)) |_| {
                team.slug = buffer;
            } else |_| {}
        }
        return team;
    }

    fn known(self: OldLoginTeam) bool {
        return self.id != null or self.slug != null;
    }

    fn matches(self: OldLoginTeam, other: OldLoginTeam) bool {
        if (self.id) |id| {
            if (other.id) |other_id| return std.mem.eql(u8, id.slice(), other_id.slice());
        }
        if (self.slug) |slug| {
            if (other.slug) |other_slug| return std.mem.eql(u8, slug.slice(), other_slug.slice());
        }
        return !self.known() and !other.known();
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

/// Whether the process holds the same profile it bound its key for.
fn sameProcessHome() bool {
    const home = io_mod.homeDir() orelse return false;
    return process_key.bound and std.mem.eql(u8, process_key.home[0..process_key.home_len], home);
}

/// The account fx checked for this process's old login, or null.
fn processOldAccount() ?login_store.KeyBuffer {
    const io = io_mod.getIo();
    process_key.mutex.lockUncancelable(io);
    defer process_key.mutex.unlock(io);
    if (!sameProcessHome()) return null;
    return process_key.old_account;
}

/// Whether `account` is the account fx checked for this process's old login,
/// which every later read of the old record is checked against.
pub fn isProcessOldAccount(account: []const u8) bool {
    var known = processOldAccount() orelse return false;
    return std.mem.eql(u8, known.slice(), account);
}

/// Notes `account` as the account of this process's old login: fx checked
/// it, or read it from a record of the chat's own team.
fn noteProcessOldAccount(account: []const u8) void {
    var buffer: login_store.KeyBuffer = .{};
    buffer.set(account) catch return;
    const io = io_mod.getIo();
    process_key.mutex.lockUncancelable(io);
    defer process_key.mutex.unlock(io);
    if (!sameProcessHome()) return;
    process_key.old_account = buffer;
}

/// The team this process took the old record in place under.
fn processOldTeam() OldLoginTeam {
    const io = io_mod.getIo();
    process_key.mutex.lockUncancelable(io);
    defer process_key.mutex.unlock(io);
    if (!sameProcessHome()) return .{};
    return process_key.old_team;
}

fn noteProcessOldTeam(session: Session) void {
    const team = OldLoginTeam.of(session);
    if (!team.known()) return;
    const io = io_mod.getIo();
    process_key.mutex.lockUncancelable(io);
    defer process_key.mutex.unlock(io);
    if (!sameProcessHome()) return;
    process_key.old_team = team;
}

/// Notes that the issuer names no account for an access token, so a check of
/// the old record's account cannot run in this process.
pub fn noteOldAccountUncheckable() void {
    const io = io_mod.getIo();
    process_key.mutex.lockUncancelable(io);
    defer process_key.mutex.unlock(io);
    process_key.old_account_uncheckable = true;
}

fn oldAccountUncheckable() bool {
    const io = io_mod.getIo();
    process_key.mutex.lockUncancelable(io);
    defer process_key.mutex.unlock(io);
    return process_key.old_account_uncheckable;
}

fn oldTokensDigest(session: Session) [old_tokens_digest_len]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    defer std.crypto.secureZero(u8, std.mem.asBytes(&hash));
    hash.update("fx-old-login-tokens-v1\x00");
    var len_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_buf, session.access_token.len, .little);
    hash.update(&len_buf);
    hash.update(session.access_token);
    std.mem.writeInt(u64, &len_buf, session.refresh_token.len, .little);
    hash.update(&len_buf);
    hash.update(session.refresh_token);
    var digest: [old_tokens_digest_len]u8 = undefined;
    hash.final(&digest);
    return digest;
}

fn clearProcessOldTokensLocked() void {
    if (process_key.old_tokens_digest) |*digest| std.crypto.secureZero(u8, digest);
    process_key.old_tokens_digest = null;
    process_key.old_rt_unverified = false;
}

fn noteProcessOldTokens(session: Session) void {
    const digest = oldTokensDigest(session);
    const io = io_mod.getIo();
    process_key.mutex.lockUncancelable(io);
    defer process_key.mutex.unlock(io);
    if (!sameProcessHome()) return;
    process_key.old_tokens_digest = digest;
    process_key.old_rt_unverified = false;
}

pub fn noteProcessOldRtUnverified() void {
    const io = io_mod.getIo();
    process_key.mutex.lockUncancelable(io);
    defer process_key.mutex.unlock(io);
    if (!sameProcessHome()) return;
    process_key.old_rt_unverified = true;
}

fn isProcessOldRtUnverified() bool {
    const io = io_mod.getIo();
    process_key.mutex.lockUncancelable(io);
    defer process_key.mutex.unlock(io);
    if (!sameProcessHome()) return false;
    return process_key.old_rt_unverified;
}

fn processOldTokensMatch(session: Session) bool {
    const digest = oldTokensDigest(session);
    const io = io_mod.getIo();
    process_key.mutex.lockUncancelable(io);
    defer process_key.mutex.unlock(io);
    if (!sameProcessHome()) return true;
    const expected = process_key.old_tokens_digest orelse return true;
    return std.mem.eql(u8, &expected, &digest);
}

fn processOldRecordTeam() OldLoginTeam {
    const io = io_mod.getIo();
    process_key.mutex.lockUncancelable(io);
    defer process_key.mutex.unlock(io);
    if (!sameProcessHome()) return .{};
    return process_key.old_record_team;
}

fn noteProcessOldRecordTeam(team: OldLoginTeam) void {
    if (!team.known()) return;
    const io = io_mod.getIo();
    process_key.mutex.lockUncancelable(io);
    defer process_key.mutex.unlock(io);
    if (!sameProcessHome()) return;
    process_key.old_record_team = team;
}

/// Forgets the old login's checked account and team, as a sign-in in this
/// process gives its chats a login of their own.
fn forgetProcessOldLogin() void {
    const io = io_mod.getIo();
    process_key.mutex.lockUncancelable(io);
    defer process_key.mutex.unlock(io);
    process_key.old_account = null;
    process_key.old_team = .{};
    process_key.old_record_team = .{};
    clearProcessOldTokensLocked();
}

/// Gives `session` this process's old team in place of the record's, so a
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

fn boundKey(out: *login_store.KeyBuffer) bool {
    const home = io_mod.homeDir() orelse return false;
    const io = io_mod.getIo();
    process_key.mutex.lockUncancelable(io);
    defer process_key.mutex.unlock(io);
    if (!process_key.bound) return false;
    if (!std.mem.eql(u8, process_key.home[0..process_key.home_len], home)) return false;
    out.* = process_key.key;
    return true;
}

/// Makes `key` this process's login key.
fn bindKey(key: []const u8) !void {
    const home = io_mod.homeDir() orelse return error.HomeNotSet;
    if (home.len > process_key.home.len) return error.NameTooLong;
    var buffer: login_store.KeyBuffer = .{};
    try buffer.set(key);
    const io = io_mod.getIo();
    process_key.mutex.lockUncancelable(io);
    defer process_key.mutex.unlock(io);
    // Another profile shares nothing with this one's old login; another key
    // of the same profile, as a team pick gives, no longer reads the old
    // record in place, though its login can still be the old record's.
    if (!sameProcessHome()) {
        process_key.old_account = null;
        process_key.old_account_uncheckable = false;
        process_key.old_team = .{};
        process_key.old_record_team = .{};
        clearProcessOldTokensLocked();
    } else if (!std.mem.eql(u8, process_key.key.slice(), key)) {
        process_key.old_team = .{};
    }
    process_key.key = buffer;
    @memcpy(process_key.home[0..home.len], home);
    process_key.home_len = home.len;
    process_key.bound = true;
    debug_trace.logf("auth", "login key bound key_bytes={d} account={}", .{ key.len, login_store.hasAccount(key) });
}

/// A login read for this process's chats, with what they may do with it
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

/// Whether the old record `session` may reach this process's chats at all, as
/// `checkOldRecordForProcess` decides before any account check: an unbound
/// process takes it, which binds its key, and a bound one only when it names
/// the process's team or the process took the record in place before.
fn oldRecordMayServeProcess(session: Session) bool {
    var bound: login_store.KeyBuffer = .{};
    if (!boundKey(&bound)) {
        const key = sessionKey(session) catch return true;
        bindKey(key.slice()) catch |err| {
            debug_trace.logf("auth", "old login served unbound err={t}", .{err});
        };
        return true;
    }
    if (login_store.hasAccount(bound.slice())) return false;
    return oldRecordNamesKey(session, bound.slice()) or processOldTeam().known();
}

/// What this process's chats may do with the old record `session`, read in
/// place; it takes `session`. A process bound to no key yet takes the record
/// as its first login. A key that names an account is never the record's,
/// and a record of another team serves only a process that took the record
/// in place before an older fx moved it, and only when fx checks the account
/// is the same (`LoginPerTeam.tla` `NoSilentMove`).
fn checkOldRecordForProcess(alloc: Allocator, session: Session) CheckedLogin {
    var owned = session;
    var bound: login_store.KeyBuffer = .{};
    if (!boundKey(&bound)) {
        const key = sessionKey(owned) catch {
            owned.deinit(alloc);
            return .none;
        };
        bindKey(key.slice()) catch |err| {
            debug_trace.logf("auth", "old login served unbound err={t}", .{err});
        };
        bound = key;
    }
    if (login_store.hasAccount(bound.slice())) {
        debug_trace.logf("auth", "old login withheld reason=another_key", .{});
        owned.deinit(alloc);
        return .none;
    }
    const same_team = oldRecordNamesKey(owned, bound.slice());
    const own_team = processOldTeam();
    if (!same_team and !own_team.known()) {
        debug_trace.logf("auth", "old login withheld reason=another_key", .{});
        owned.deinit(alloc);
        return .none;
    }
    const expected = processOldAccount();
    var use = checkOldLogin(owned.fx_account, if (expected) |*value| value.slice() else null, same_team);
    if (use == .use and expected == null and !processOldTokensMatch(owned)) {
        use = .changed;
    }
    switch (use) {
        .use => {},
        .verify, .changed => {
            debug_trace.logf("auth", "old login withheld reason={t} same_team={}", .{ use, same_team });
            owned.deinit(alloc);
            return if (use == .verify) .verify else .changed;
        },
    }
    if (same_team) {
        noteProcessOldTeam(owned);
        if (expected == null) {
            if (owned.fx_account) |account| {
                noteProcessOldAccount(account);
                noteProcessOldTokens(owned);
            } else {
                noteProcessOldTokens(owned);
                noteProcessOldRecordTeam(OldLoginTeam.of(owned));
            }
        }
    } else {
        keepProcessOldTeam(alloc, &owned, own_team) catch {
            owned.deinit(alloc);
            return .none;
        };
        debug_trace.logf("auth", "old login used for the chat's own team reason=same_account", .{});
    }
    if (expected == null and owned.fx_account == null and !oldAccountUncheckable()) return .{ .learn = owned };
    return .{ .use = owned };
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
fn checkOldRecordEntry(alloc: Allocator, session: Session, entry_account: ?[]const u8, raw_team: OldLoginTeam) CheckedLogin {
    var owned = session;
    const process_account = processOldAccount();
    const expected = if (process_account) |*value| value.slice() else entry_account;
    // The process learned one account and the entry's team was picked for
    // another: no record can be both, so the chat waits for the person.
    const disagree = if (process_account) |*value| if (entry_account) |picked| !std.mem.eql(u8, value.slice(), picked) else false else false;
    const known_raw_team = processOldRecordTeam();
    const same_team = process_account != null or !known_raw_team.known() or known_raw_team.matches(raw_team);
    var use: OldLoginUse = if (disagree) .changed else checkOldLogin(owned.fx_account, expected, same_team);
    if (use != .changed and process_account == null and !processOldTokensMatch(owned)) {
        use = .changed;
    }
    if (use != .use) {
        debug_trace.logf("auth", "old login withheld reason={t} entry=true", .{use});
        owned.deinit(alloc);
        return if (use == .verify) .verify else .changed;
    }
    if (expected) |account| {
        if (process_account == null) {
            noteProcessOldAccount(account);
            noteProcessOldTokens(owned);
        }
    } else if (owned.fx_account) |account| {
        noteProcessOldAccount(account);
        noteProcessOldTokens(owned);
    } else {
        noteProcessOldTokens(owned);
        noteProcessOldRecordTeam(raw_team);
        if (!oldAccountUncheckable()) return .{ .learn = owned };
    }
    return .{ .use = owned };
}

/// The old record, read in place, with what this process's chats may do
/// with it (`checkOldRecordForProcess`).
fn loadOldRecordForProcess(alloc: Allocator) !CheckedLogin {
    var session = (try loadOldRecord(alloc)) orelse return .none;
    // A slug no team can have, such as one with control characters, is left
    // out, as an entry leaves it out (`entryOf`); the team id names the team.
    if (session.team_slug) |slug| if (!types.validGatewayTeam(slug)) {
        alloc.free(slug);
        session.team_slug = null;
    };
    return checkOldRecordForProcess(alloc, session);
}

/// This process's login key; null before the first read. The caller owns
/// the result.
pub fn processKey(alloc: Allocator) !?[]u8 {
    var key: login_store.KeyBuffer = .{};
    if (!boundKey(&key)) return null;
    return try alloc.dupe(u8, key.slice());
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

    /// Opens the store, creating its folders when `create`; null when the
    /// profile or the store does not exist and `create` is false.
    fn open(create: bool) !?LoginStore {
        const home = io_mod.homeDir() orelse return error.HomeNotSet;
        var home_dir = io_mod.VerifiedDir{
            .dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }) catch |err| {
                if (err == error.FileNotFound and !create) return null;
                return err;
            },
        };
        defer home_dir.close();
        var fx_dir = (try openPrivateDir(&home_dir, profile_paths.rootName(), create)) orelse return null;
        errdefer fx_dir.close();
        var logins_dir = (try openPrivateDir(&fx_dir, logins_dir_name, create)) orelse {
            fx_dir.close();
            return null;
        };
        errdefer logins_dir.close();
        const credentials_dir = (try openPrivateDir(&fx_dir, credentials_dir_name, create)) orelse {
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

    fn openPrivateDir(parent: *io_mod.VerifiedDir, name: []const u8, create: bool) !?io_mod.VerifiedDir {
        if (create) return try io_mod.openOrCreateVerifiedPrivateDir(parent, name);
        return openExistingPrivateDir(parent, name) catch |err| switch (err) {
            error.FileNotFound => null,
            else => err,
        };
    }

    fn close(self: *LoginStore) void {
        self.credentials_dir.close();
        self.logins_dir.close();
        self.fx_dir.close();
        self.* = undefined;
    }

    fn lockIndex(self: *LoginStore) !io_mod.TimedAdvisoryLock {
        const taken = try leased_lock.acquire(&self.fx_dir, login_index_lock_name, io_mod.awakeMilliTimestamp(), mutation_lock_wait_ms, .{}, "auth", "fx login index");
        return taken.lock;
    }

    fn lockCredential(self: *LoginStore, id: []const u8) !leased_lock.Taken {
        // The old record's lock is `auth.lock` (`lockOldRecord`).
        if (login_store.namesOldRecord(id)) return error.InvalidCredentialId;
        const name = StoreName.of(id, lock_suffix);
        // A test that waits for a holder of this lock sees it as it sees one
        // of `auth.lock` (`FX_TEST_AUTH_LOCK_CONTENTION`).
        var probe = MutationLockProbe{ .fx_dir = self.fx_dir.dir };
        return leased_lock.acquire(&self.credentials_dir, name.slice(), io_mod.awakeMilliTimestamp(), mutation_lock_wait_ms, .{
            .ctx = &probe,
            .try_lock = MutationLockProbe.tryLock,
        }, "auth", "fx login");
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
    /// fails the change (RULES H2). The caller owns the result.
    fn readIndexForChange(self: *LoginStore, alloc: Allocator) !login_store.Index {
        const bytes = (try self.readIndexBytes(alloc)) orelse return .{};
        defer alloc.free(bytes);
        return login_store.parseIndex(alloc, bytes) catch |err| switch (err) {
            error.InvalidLoginIndex => return self.rebuildIndex(alloc, bytes),
            else => return err,
        };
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

    fn writeIndex(self: *LoginStore, alloc: Allocator, index: *const login_store.Index) !void {
        const text = try login_store.stringifyIndex(alloc, index);
        defer alloc.free(text);
        try io_mod.durableReplaceVerifiedWithOps(alloc, &self.fx_dir, login_index_file_name, text, self.durable_ops);
    }

    /// The entry filed under exactly `key`, listed or not; null when none.
    /// The caller owns it.
    fn readEntry(self: *LoginStore, alloc: Allocator, key: []const u8) !?login_store.Entry {
        const name = StoreName.of(key, json_suffix);
        var current = (try session_presence.openCurrent(self.logins_dir.dir, name.slice())) orelse return null;
        defer current.file.close(io_mod.getIo());
        if (current.stat.kind != .file or current.stat.nlink != 1 or current.stat.permissions.toMode() & 0o077 != 0) return error.InsecureAuthFile;
        const bytes = try io_mod.readFileToEnd(alloc, &current.file, login_store.max_entry_bytes + 1);
        defer alloc.free(bytes);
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
                return try parseStoredCredential(alloc, bytes);
            },
            .profile_file => {
                const name = StoreName.of(id, json_suffix);
                var current = (try session_presence.openCurrent(self.credentials_dir.dir, name.slice())) orelse return null;
                defer current.file.close(io_mod.getIo());
                const stat = current.stat;
                if (stat.kind != .file or stat.nlink != 1 or stat.permissions.toMode() & 0o077 != 0) return error.InsecureAuthFile;
                var wiping: secret.Wiping = .init(alloc);
                const bytes = try io_mod.readFileToEnd(wiping.allocator(), &current.file, max_auth_file_bytes);
                defer secret.zeroAndFree(alloc, bytes);
                return try parseStoredCredential(alloc, bytes);
            },
        }
    }

    /// Writes the tokens of `session` as credential `id`, and reads them
    /// back. The caller holds the credential's lock. The old record is
    /// written only under its own lock (`KeyMutation.save`).
    fn writeCredential(self: *LoginStore, alloc: Allocator, id: []const u8, session: Session) !void {
        if (login_store.namesOldRecord(id)) return error.InvalidCredentialId;
        var tokens = session;
        tokens.team_id = null;
        tokens.team_slug = null;
        const text = try stringifyCredential(alloc, tokens);
        defer secret.zeroAndFree(alloc, text);
        switch (self.backend) {
            .macos_keychain => try self.keychain.store_fn(self.keychain.context, id, text),
            .profile_file => {
                try takeTestFailingSave();
                const name = StoreName.of(id, json_suffix);
                try io_mod.durableReplaceVerifiedWithOps(alloc, &self.credentials_dir, name.slice(), text, self.durable_ops);
            },
        }
        var written = (try self.readCredential(alloc, id)) orelse return error.LoginCredentialNotSaved;
        defer written.deinit(alloc);
        if (!sameTokens(written, session)) return error.LoginCredentialNotSaved;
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

    fn credentialPresent(self: *LoginStore, id: []const u8) bool {
        if (login_store.namesOldRecord(id)) return oldRecordPresent();
        switch (self.backend) {
            .macos_keychain => {
                const present = self.keychain.presence_fn(self.keychain.context, id) catch return false;
                return present == .present;
            },
            .profile_file => {
                const name = StoreName.of(id, json_suffix);
                _ = self.credentials_dir.dir.statFile(io_mod.getIo(), name.slice(), .{ .follow_symlinks = false }) catch return false;
                return true;
            },
        }
    }

    fn applyEntryMetadata(alloc: Allocator, session: *Session, entry: login_store.Entry) error{ OutOfMemory, InvalidAuthSession }!void {
        if (entry.account_id) |entry_account| if (session.account_id) |session_account| {
            if (!std.mem.eql(u8, entry_account, session_account)) return error.InvalidAuthSession;
        };
        const team_id = if (entry.team_id) |value| try alloc.dupe(u8, value) else null;
        errdefer if (team_id) |value| alloc.free(value);
        const team_slug = if (entry.team_slug) |value| try alloc.dupe(u8, value) else null;
        errdefer if (team_slug) |value| alloc.free(value);
        const account_id = if (session.account_id == null)
            (if (entry.account_id) |value| try alloc.dupe(u8, value) else null)
        else
            null;
        if (session.team_id) |value| alloc.free(value);
        if (session.team_slug) |value| alloc.free(value);
        session.team_id = team_id;
        session.team_slug = team_slug;
        if (account_id) |value| session.account_id = value;
    }

    /// Reads `key`'s entry while holding `logins.lock`. The caller owns it.
    fn readEntryLocked(self: *LoginStore, alloc: Allocator, key: []const u8) !?login_store.Entry {
        var lock = try self.lockIndex();
        defer lock.release();
        return self.readEntry(alloc, key);
    }

    /// The login filed under `key`: its entry's team and account with its
    /// credential's tokens; null when either is missing. When `raw_old_team` is
    /// non-null and the entry names the old record, it receives the raw team
    /// from the old record before the entry's team replaces it.
    fn readLoginWithRawTeam(self: *LoginStore, alloc: Allocator, key: []const u8, raw_old_team: ?*OldLoginTeam) !?Session {
        return self.readLoginPinned(alloc, key, null, raw_old_team);
    }

    fn readLoginPinned(self: *LoginStore, alloc: Allocator, key: []const u8, expected: ?[]const u8, raw_old_team: ?*OldLoginTeam) !?Session {
        var entry = (if (expected != null) try self.readEntryLocked(alloc, key) else try self.readEntry(alloc, key)) orelse return null;
        defer entry.deinit(alloc);
        if (expected) |id| if (!std.mem.eql(u8, entry.credential, id)) return null;
        var session = (try self.readCredential(alloc, entry.credential)) orelse return null;
        errdefer session.deinit(alloc);
        if (raw_old_team) |out| {
            out.* = if (login_store.namesOldRecord(entry.credential)) OldLoginTeam.of(session) else .{};
        }
        try applyEntryMetadata(alloc, &session, entry);
        return session;
    }

    /// The login filed under `key`, as `readLoginWithRawTeam` reads it, with what this
    /// process's chats may do with it when its entry names the old record
    /// (`checkOldRecordEntry`).
    fn readLoginChecked(self: *LoginStore, alloc: Allocator, key: []const u8) !CheckedLogin {
        var entry = (try self.readEntry(alloc, key)) orelse return .none;
        defer entry.deinit(alloc);
        var session = (try self.readCredential(alloc, entry.credential)) orelse return .none;
        errdefer session.deinit(alloc);
        const names_old = login_store.namesOldRecord(entry.credential);
        const raw_team = if (names_old) OldLoginTeam.of(session) else OldLoginTeam{};
        try applyEntryMetadata(alloc, &session, entry);
        if (!names_old) return .{ .use = session };
        return checkOldRecordEntry(alloc, session, entry.old_record_account, raw_team);
    }

    /// Verifies under `logins.lock` that `key` still exists and names `credential`.
    fn requirePin(self: *LoginStore, alloc: Allocator, key: []const u8, credential: []const u8) !void {
        var current = (try self.readEntry(alloc, key)) orelse return error.LoginCredentialNotSaved;
        defer current.deinit(alloc);
        if (!std.mem.eql(u8, current.credential, credential)) return error.SessionChanged;
    }

    /// Files `entry` under `key` and lists it, as the last key when
    /// `make_last`, and drops `replaced` when there is one. The index changes
    /// under its lock, from the index read in the same hold
    /// (`LoginPerTeam.tla` planted bug `b-stale-index`).
    fn fileEntry(self: *LoginStore, alloc: Allocator, key: []const u8, entry: login_store.Entry, make_last: bool, replaced: ?[]const u8) !void {
        return self.fileEntryPinned(alloc, key, entry, make_last, replaced, null);
    }

    fn fileEntryPinned(self: *LoginStore, alloc: Allocator, key: []const u8, entry: login_store.Entry, make_last: bool, replaced: ?[]const u8, pinned_key: ?[]const u8) !void {
        var lock = try self.lockIndex();
        defer lock.release();
        if (pinned_key) |pk| try self.requirePin(alloc, pk, entry.credential);
        var index = try self.readIndexForChange(alloc);
        defer index.deinit(alloc);
        try self.writeEntry(alloc, key, entry);
        try index.add(alloc, key, make_last);
        if (replaced) |old| {
            try index.remove(alloc, old);
            _ = try self.deleteEntry(old);
        }
        try self.writeIndex(alloc, &index);
    }

    /// Stops listing `key` and every listed key whose entry names
    /// `credential`, and drops their entries: a sign-out ends the sign-in's
    /// tokens, so no team of them stays. True when no listed entry may still
    /// name the credential, so the caller may remove it; an entry fx cannot
    /// read may, so it and the credential stay. Null when `key` is already
    /// missing or moved to another credential.
    fn unfileLogin(self: *LoginStore, alloc: Allocator, key: []const u8, credential: []const u8) !?bool {
        var lock = try self.lockIndex();
        defer lock.release();
        self.requirePin(alloc, key, credential) catch |err| if (err == error.LoginCredentialNotSaved or err == error.SessionChanged) return null else return err;
        var index = try self.readIndexForChange(alloc);
        defer index.deinit(alloc);
        var gone: std.ArrayList([]u8) = .empty;
        defer {
            for (gone.items) |listed| alloc.free(listed);
            gone.deinit(alloc);
        }
        try gone.ensureUnusedCapacity(alloc, index.keys.items.len + 1);
        gone.appendAssumeCapacity(try alloc.dupe(u8, key));
        var unused = true;
        for (index.keys.items) |listed| {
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
        for (gone.items) |listed| try index.remove(alloc, listed);
        try self.writeIndex(alloc, &index);
        for (gone.items) |listed| _ = try self.deleteEntry(listed);
        if (gone.items.len > 1) debug_trace.logf("auth", "sign-out dropped team entries count={d} reason=same_credential", .{gone.items.len - 1});
        return unused;
    }

    /// The credential the entry filed under `key` names, or null when it has
    /// none that fx can read.
    fn entryCredential(self: *LoginStore, alloc: Allocator, key: []const u8) Allocator.Error!?login_store.CredentialBuffer {
        var entry = (self.readEntry(alloc, key) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        }) orelse return null;
        defer entry.deinit(alloc);
        var credential: login_store.CredentialBuffer = .{};
        credential.set(entry.credential) catch return null;
        return credential;
    }

    /// Whether a listed entry names credential `id`. An entry fx cannot read
    /// may name it, so it counts as one that does.
    fn credentialNamed(self: *LoginStore, alloc: Allocator, id: []const u8) !bool {
        var index = try self.readIndex(alloc);
        defer index.deinit(alloc);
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
    fn dropUnusedCredential(self: *LoginStore, alloc: Allocator, id: []const u8) Allocator.Error!void {
        // The old record stays old fx's, named by an entry or not.
        if (login_store.namesOldRecord(id)) return;
        var taken = self.lockCredential(id) catch |err| {
            debug_trace.logf("auth", "unused login credential kept reason=lock err={t}", .{err});
            return;
        };
        defer taken.lock.release();
        const named = self.credentialNamed(alloc, id) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                debug_trace.logf("auth", "unused login credential kept reason=index err={t}", .{err});
                return;
            },
        };
        if (named) return;
        _ = self.deleteCredential(alloc, id) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                debug_trace.logf("auth", "unused login credential kept reason=delete err={t}", .{err});
                return;
            },
        };
        debug_trace.logf("auth", "unused login credential removed", .{});
    }

    /// The key whose entry serves `key`: `key` itself when the index lists
    /// it; else, for a key with no account part, the listed entry whose team
    /// slug is `key` (an old login saved only its team's slug), or the one
    /// listed entry of that team that names an account. Null when none does.
    fn resolveKey(self: *LoginStore, alloc: Allocator, key: []const u8) !?login_store.KeyBuffer {
        var resolved: login_store.KeyBuffer = .{};
        var index = self.readIndex(alloc) catch |err| switch (err) {
            // An index fx cannot use names no key, but the entry filed under
            // exactly `key` still serves it: a process bound to a key keeps
            // its login while the index waits for a change to rebuild it
            // (`readIndexForChange`), or stays a newer fx's (RULES H2). An entry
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
        var matches: usize = 0;
        for (index.keys.items) |listed| {
            // An entry fx cannot read serves no key.
            var entry = (self.readEntry(alloc, listed) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            }) orelse continue;
            defer entry.deinit(alloc);
            const same_slug = entry.team_slug != null and std.mem.eql(u8, entry.team_slug.?, key);
            if (same_slug and entry.account_id == null) {
                try resolved.set(listed);
                return resolved;
            }
            const same_team = same_slug or (entry.team_id != null and std.mem.eql(u8, entry.team_id.?, key));
            if (!same_team or entry.account_id == null) continue;
            matches += 1;
            try resolved.set(listed);
        }
        return if (matches == 1) resolved else null;
    }

    /// The key this process's chats use: the bound one, resolved, or the
    /// index's last, which it binds. Null when there is none.
    fn processKeyFor(self: *LoginStore, alloc: Allocator) !?login_store.KeyBuffer {
        var bound: login_store.KeyBuffer = .{};
        if (boundKey(&bound)) {
            const resolved = (try self.resolveKey(alloc, bound.slice())) orelse return bound;
            if (std.mem.eql(u8, resolved.slice(), bound.slice())) return resolved;
            // The old record serves its own key in place, as an entry of that
            // key would, so another account's sign-in to its team does not
            // take this process's chats (`LoginPerTeam.tla` `NoSilentMove`).
            if (try oldRecordHoldsKey(alloc, bound.slice())) return bound;
            try bindKey(resolved.slice());
            return resolved;
        }
        // An index fx cannot parse names no last key: this process has no
        // login until a sign-in rebuilds it.
        var index = self.readIndex(alloc) catch |err| switch (err) {
            error.InvalidLoginIndex => return null,
            else => return err,
        };
        defer index.deinit(alloc);
        const last = index.last orelse return null;
        var key: login_store.KeyBuffer = .{};
        try key.set(last);
        try bindKey(last);
        return key;
    }
};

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

pub fn optionalBytesEqual(left: ?[]const u8, right: ?[]const u8) bool {
    const left_bytes = left orelse return right == null;
    const right_bytes = right orelse return false;
    return std.mem.eql(u8, left_bytes, right_bytes);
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
    return stat.kind == .file and stat.size == 0;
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
        debug_trace.logf("auth", "empty old login kept step=lock err={t}", .{err});
        return;
    }) orelse return;
    defer legacy.deinit();
    legacy.dropEmpty(alloc, keychain_item);
}

/// Why a sign-in is refused for the login index, with the file's place and
/// what to do, held in `buffer`, at least `store_file.fix_text_bytes`: a
/// newer fx's index (RULES H2), one larger than fx reads, one that is not a
/// plain file of one link, or one open to group or other users. Null when the
/// index reads, is missing, or is one a sign-in rebuilds (`LoginStore.readIndexForChange`).
pub fn loginIndexRefusalText(buffer: []u8) ?[]const u8 {
    if (comptime host_target.is_wasm or without_login_store) return null;
    const home = io_mod.homeDir() orelse return null;
    var store = (LoginStore.open(false) catch return null) orelse return null;
    defer store.close();
    var scratch: [login_store.max_index_read_bytes]u8 = undefined;
    var buffer_first: std.heap.BufferFirstAllocator = .init(&scratch, std.heap.page_allocator);
    const index_alloc = buffer_first.allocator();
    var index = store.readIndex(index_alloc) catch |err| {
        var place_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const place = store_file.placeOf(&place_buffer, home, &.{login_index_file_name});
        return switch (err) {
            error.NewerLoginIndex => std.mem.print(buffer, "{s} was saved by a newer fx, so this fx does not change it. Sign in with the newer fx, or move the file away, then try again.", .{place}) catch null,
            error.LoginIndexTooLarge => std.mem.print(buffer, "{s} is larger than fx reads, so fx does not change it. Move the file away, then try again.", .{place}) catch null,
            error.InsecureAuthFile => store_file.refusalTextIn(buffer, home, login_index_file_name, .secret),
            else => null,
        };
    };
    index.deinit(index_alloc);
    return null;
}

/// Saves a sign-in's new login of `session`: its credential under the credential's lock (the account's own, so a new
/// sign-in of an account renews every team of it, `LoginPerTeam.tla`
/// `SignInReachesAll`), then its entry and the index, which makes it the
/// last key. No other account's credential and no other key's entry
/// changes (`NoLostLogin`). A sign-in passes `gate` under the credential's
/// lock right before the first write, so a cancel either stops the save
/// before it writes anything or comes too late for it
/// (`tests/tla/gemini_auth/GoogleSignInCancel.tla` CancelStaysCancel).
fn fileNewLogin(alloc: Allocator, store: *LoginStore, session: Session, gate: save_gate.SaveGate) !login_store.KeyBuffer {
    const key = try sessionKey(session);
    const credential = try newCredentialId(session);
    const previous = try store.entryCredential(alloc, key.slice());
    {
        var taken = try store.lockCredential(credential.slice());
        defer taken.lock.release();
        if (!gate.enter()) return error.Cancelled;
        try store.writeCredential(alloc, credential.slice(), session);
        store.fileEntry(alloc, key.slice(), entryOf(session, credential.slice()), true, null) catch |err| {
            // No entry names the credential just written, so its live
            // tokens go with the failed sign-in (RULES S3).
            const named = store.credentialNamed(alloc, credential.slice()) catch true;
            if (!named) _ = store.deleteCredential(alloc, credential.slice()) catch |delete_err| {
                debug_trace.logf("auth", "unfiled login credential kept err={t}", .{delete_err});
            };
            return err;
        };
    }
    // The key's earlier login, now named by no entry, holds a live refresh
    // token: it goes, so no copy of it outlives its use (RULES S3).
    if (previous) |old| if (!std.mem.eql(u8, old.slice(), credential.slice())) try store.dropUnusedCredential(alloc, old.slice());
    return key;
}

/// The lock of the old one-login record, `auth.lock`, which old fx takes
/// too; null when the profile is missing.
fn lockOldRecord() !?NativeMutation {
    if (storageBackend() == .macos_keychain and oldRecordPresent()) return try beginMutation();
    return beginExistingNativeMutation();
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
    noteProcessOldTokens(renewed);
}

/// The account an entry that names the old record keeps: the one the record
/// says fx checked, else the entry's own, else the one this process checked.
/// Null when fx never checked one. It borrows from its arguments, as an
/// entry to write borrows (`entryOf`), and may point into `buffer`.
fn oldRecordEntryAccount(record: Session, entry_account: ?[]const u8, buffer: *login_store.KeyBuffer) ?[]u8 {
    if (record.fx_account) |account| return account;
    if (entry_account) |account| return @constCast(account);
    buffer.* = processOldAccount() orelse return null;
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
    expected: ?login_store.KeyBuffer = null,
    /// fx has no account to compare yet: a check only learns it, and a check
    /// that cannot run leaves the login usable.
    learn: bool = false,
    /// True when the record's `(access_token, refresh_token)` pair differs from
    /// the last pair this process trusted on the old record (for example, an
    /// external refresh or spliced refresh token).
    tokens_changed: bool = false,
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
    old_record_account: ?login_store.KeyBuffer = null,
    /// The raw team stored in the old record when `load` last read it.
    raw_old_team: OldLoginTeam = .{},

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
        }
    };

    /// Locks the credential `key`'s entry names; null when it has no entry,
    /// or it names the old record and the profile is missing. Peeks and
    /// re-verifies under `logins.lock` outside the credential/auth lock so the
    /// lock order stays outer -> `logins.lock`.
    fn begin(alloc: Allocator, store: LoginStore, key: login_store.KeyBuffer) !?KeyMutation {
        var owned = store;
        errdefer owned.close();
        const started = io_mod.awakeMilliTimestamp();
        for (0..16) |attempt| {
            if (attempt > 0 and io_mod.awakeMilliTimestamp() -| started >= mutation_lock_wait_ms) return error.LockBusy;
            var credential: login_store.CredentialBuffer = .{};
            {
                var peek = (try owned.readEntryLocked(alloc, key.slice())) orelse break;
                defer peek.deinit(alloc);
                try credential.set(peek.credential);
            }
            var hold: Hold = if (login_store.namesOldRecord(credential.slice())) .{ .old_record = (try lockOldRecord()) orelse break } else blk: {
                const taken = try owned.lockCredential(credential.slice());
                break :blk .{ .credential = .{ .lock = taken.lock, .stamp_ms = taken.stamp_ms } };
            };
            errdefer hold.release();
            var current = try owned.readEntryLocked(alloc, key.slice());
            defer if (current) |*entry| entry.deinit(alloc);
            if (current == null or !std.mem.eql(u8, current.?.credential, credential.slice())) {
                hold.release();
                if (current == null) break;
                continue;
            }
            var old_record_account: ?login_store.KeyBuffer = null;
            if (hold == .old_record) if (current.?.old_record_account) |account| {
                var buffer: login_store.KeyBuffer = .{};
                if (buffer.set(account)) |_| old_record_account = buffer else |_| {}
            };
            return .{ .store = owned, .key = key, .credential = credential, .hold = hold, .old_record_account = old_record_account };
        } else return error.LockBusy;
        owned.close();
        return null;
    }

    pub fn deinit(self: *KeyMutation) void {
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

    /// The login of this key, or null when the store holds none for it.
    pub fn load(self: *KeyMutation, alloc: Allocator) !?Session {
        self.raw_old_team = .{};
        return self.store.readLoginPinned(alloc, self.key.slice(), self.credential.slice(), if (self.hold == .old_record) &self.raw_old_team else null);
    }

    /// Saves `session`. A login for this key, as a renewal saves, writes only
    /// the credential, which every team entry of it reads; the old record
    /// keeps its own team for old fx. A login for another team of the same
    /// tokens, as a team pick saves, files a new entry for that team that
    /// names the same credential and copies no token (`LoginPerTeam.tla`
    /// planted bug `team-pick-copies-token`); it becomes the last key and this
    /// process's, and only the sign-in's own entry with no team goes.
    pub fn save(self: *KeyMutation, alloc: Allocator, session: Session) !void {
        const key = try sessionKey(session);
        const same_key = std.mem.eql(u8, key.slice(), self.key.slice());
        var account_buffer: login_store.KeyBuffer = .{};
        const wanted = self.entryFor(session, &account_buffer);
        self.restamp();
        var entry_unchanged = false;
        const pinned = blk: {
            var lock = try self.store.lockIndex();
            defer lock.release();
            var current = (try self.store.readEntry(alloc, self.key.slice())) orelse return error.LoginCredentialNotSaved;
            defer current.deinit(alloc);
            const ok = std.mem.eql(u8, current.credential, self.credential.slice());
            if (!ok and self.hold != .old_record and !(self.store.credentialNamed(alloc, self.credential.slice()) catch |err| if (err == error.OutOfMemory) return err else true)) return error.SessionChanged;
            entry_unchanged = ok and same_key and sameEntryFields(current, wanted);
            break :blk ok;
        };
        switch (self.hold) {
            .credential => {
                var current = (try self.store.readCredential(alloc, self.credential.slice())) orelse return error.LoginCredentialNotSaved;
                defer current.deinit(alloc);
                if (!sameTokens(current, session)) try self.store.writeCredential(alloc, self.credential.slice(), session);
            },
            .old_record => |*legacy| {
                var record = (try legacy.load(alloc)) orelse return error.LoginCredentialNotSaved;
                defer record.deinit(alloc);
                if (!sameTokens(record, session)) try saveOldRecordTokens(alloc, legacy, record, session);
            },
        }
        if (!pinned) return error.SessionChanged;
        if (entry_unchanged) return;
        const replaced: ?[]const u8 = if (!same_key and login_store.namesNoTeam(self.key.slice())) self.key.slice() else null;
        try self.store.fileEntryPinned(alloc, key.slice(), wanted, true, replaced, self.key.slice());
        if (same_key) return;
        try bindKey(key.slice());
        self.key = key;
    }

    /// The entry for `session` under this credential; one that names the old
    /// record keeps the account fx checked for it (`oldRecordEntryAccount`).
    fn entryFor(self: *const KeyMutation, session: Session, account_buffer: *login_store.KeyBuffer) login_store.Entry {
        var entry = entryOf(session, self.credential.slice());
        if (self.hold == .old_record) {
            const entry_account = if (self.old_record_account) |*value| value.slice() else null;
            entry.old_record_account = oldRecordEntryAccount(session, entry_account, account_buffer);
        }
        return entry;
    }

    /// Removes this key's entry and every entry of the same credential, with
    /// their index lines, then the credential: the sign-out ends those tokens
    /// for every team. Another credential's entries do not change. A sign-out
    /// of a login kept in the old record removes that record, as a sign-out
    /// did before the login store.
    pub fn delete(self: *KeyMutation, alloc: Allocator) !DeleteResult {
        var result: DeleteResult = .{};
        const unused: ?bool = self.store.unfileLogin(alloc, self.key.slice(), self.credential.slice()) catch blk: {
            result.local_cleanup_failed = true;
            break :blk null;
        };
        result.session_deleted = unused != null;
        if (unused orelse false) switch (self.hold) {
            .credential => {
                _ = self.store.deleteCredential(alloc, self.credential.slice()) catch {
                    result.local_cleanup_failed = true;
                };
            },
            .old_record => |*legacy| {
                const deleted = try legacy.delete(alloc);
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

pub const Mutation = if (host_target.is_wasm) HostMutation else StoreMutation;

/// Saves `session` for a process whose login is the old record, under its
/// lock. A renewal saves it in place. A team pick keeps the record's team,
/// which old fx and this profile's other chats use, and files entries that
/// name the old record for the record's team and the picked one, which
/// becomes the last key and this process's; no token is copied
/// (`LoginPerTeam.tla` `NoSilentMove`, `NoSpentRefresh`, `OldLoginKept`).
fn saveOldRecordLogin(alloc: Allocator, legacy: *NativeMutation, session: Session) !void {
    var record = (try legacy.load(alloc)) orelse {
        try legacy.save(alloc, session);
        noteProcessOldTokens(session);
        return;
    };
    defer record.deinit(alloc);
    const own = sessionKey(record) catch {
        try legacy.save(alloc, session);
        noteProcessOldTokens(session);
        return;
    };
    const picked = try sessionKey(session);
    if (std.mem.eql(u8, own.slice(), picked.slice())) {
        try legacy.save(alloc, session);
        noteProcessOldTokens(session);
        return;
    }
    var store = (try LoginStore.open(true)).?;
    defer store.close();
    if (!sameTokens(record, session)) try saveOldRecordTokens(alloc, legacy, record, session);
    // A record with no team yet is a sign-in before its pick: only the
    // picked team's entry is filed, as `KeyMutation.save` drops that entry.
    var account_buffer: login_store.KeyBuffer = .{};
    const account = oldRecordEntryAccount(record, null, &account_buffer);
    if (!login_store.namesNoTeam(own.slice())) {
        var own_entry = entryOf(record, login_store.old_record_credential);
        own_entry.old_record_account = account;
        try store.fileEntry(alloc, own.slice(), own_entry, false, null);
    }
    var picked_entry = entryOf(session, login_store.old_record_credential);
    picked_entry.old_record_account = account;
    try store.fileEntry(alloc, picked.slice(), picked_entry, true, null);
    try bindKey(picked.slice());
    noteProcessOldRecordTeam(OldLoginTeam.of(record));
    debug_trace.logf("auth", "team picked on the old login, kept in place", .{});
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
        switch (self.*) {
            inline else => |*mutation| mutation.deinit(),
        }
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
        const before = session_presence.authStamp(true, true);
        const loaded = switch (self.*) {
            inline else => |*m| try m.load(alloc),
        };
        if (loaded != null) session_presence.noteFxLoginVerified(before);
        return loaded;
    }

    pub fn save(self: *StoreMutation, alloc: Allocator, session: Session) !void {
        switch (self.*) {
            .key => |*mutation| try mutation.save(alloc, session),
            .old_record => |*mutation| try saveOldRecordLogin(alloc, mutation, session),
        }
        session_presence.bumpAuthStamp(null);
    }

    /// How this process's chats may use `session`, the login this mutation
    /// loaded, when it is the old record's, which an older fx can change at
    /// any time (`checkOldLogin`). Any other login is `.use`.
    pub fn oldLoginCheck(self: *StoreMutation, session: Session) OldLoginCheck {
        const process_account = processOldAccount();
        var check: OldLoginCheck = .{ .expected = process_account };
        var same_team = true;
        switch (self.*) {
            .key => |*mutation| {
                if (mutation.hold != .old_record) return .{};
                if (check.expected == null) {
                    check.expected = mutation.old_record_account;
                } else if (mutation.old_record_account) |*picked| {
                    // The process learned one account and the entry's team
                    // was picked for another (`checkOldRecordEntry`).
                    if (!std.mem.eql(u8, check.expectedAccount().?, picked.slice())) {
                        check.use = .changed;
                        return check;
                    }
                }
                if (process_account == null) {
                    const known_raw_team = processOldRecordTeam();
                    same_team = !known_raw_team.known() or known_raw_team.matches(mutation.raw_old_team);
                }
            },
            .old_record => {
                var bound: login_store.KeyBuffer = .{};
                if (boundKey(&bound)) same_team = oldRecordNamesKey(session, bound.slice());
                if (!same_team) check.keep_team = processOldTeam();
            },
        }
        const tokens_match = processOldTokensMatch(session);
        check.tokens_changed = !tokens_match and isProcessOldRtUnverified();
        check.use = checkOldLogin(session.fx_account, check.expectedAccount(), same_team);
        const can_learn = process_account == null and check.expected == null and session.fx_account == null and !oldAccountUncheckable();
        if (check.use != .changed and process_account == null and !tokens_match) {
            check.use = .changed;
            // Keep `learn` so a model-pick account check can still record the
            // turn token's account while `.changed` blocks silent reuse.
            if (can_learn) check.learn = true;
            return check;
        }
        if (check.use == .use and can_learn) {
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

    /// Notes `account`, the account of a token this process's chats already
    /// send, as their account, when `check` has none to compare yet
    /// (`OldLoginCheck.learn`). Unlike `saveOldAccount`, the record is not
    /// marked: its own tokens can be another account's.
    pub fn noteTurnAccount(_: *StoreMutation, check: OldLoginCheck, account: []const u8) void {
        if (!check.learn) return;
        noteProcessOldAccount(account);
    }

    /// Readies `session`, the old record's login, for this process's chats
    /// after `check` lets them use it: it notes the account and team they
    /// keep, and gives `session` their team when the record names another.
    pub fn useOldLogin(self: *StoreMutation, alloc: Allocator, session: *Session, check: OldLoginCheck) Allocator.Error!void {
        if (session.fx_account) |account| {
            noteProcessOldAccount(account);
        } else if (self.holdsOldRecord() and check.expected == null) {
            noteProcessOldTokens(session.*);
            if (self.* == .key) noteProcessOldRecordTeam(self.key.raw_old_team);
        }
        if (check.keep_team) |team| {
            if (team.known()) try keepProcessOldTeam(alloc, session, team);
            debug_trace.logf("auth", "old login used for the chat's own team reason=same_account", .{});
            return;
        }
        if (self.* == .old_record) noteProcessOldTeam(session.*);
    }

    pub fn delete(self: *StoreMutation, alloc: Allocator) !DeleteResult {
        const result = switch (self.*) {
            inline else => |*m| try m.delete(alloc),
        };
        if (result.session_deleted or result.local_cleanup_failed) session_presence.bumpAuthStamp(null);
        return result;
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
            } else |err| debug_trace.logf("auth", "empty old login kept place=file err={t}", .{err});
        }
        if (!keychain_item) return;
        const value = (self.stamped().load(alloc) catch |err| {
            debug_trace.logf("auth", "empty old login kept place=keychain step=load err={t}", .{err});
            return;
        }) orelse return;
        defer secret.zeroAndFree(alloc, value);
        if (value.len != 0) return;
        _ = self.stamped().delete(alloc) catch |err| {
            debug_trace.logf("auth", "empty old login kept place=keychain step=delete err={t}", .{err});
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
            debug_trace.logf("auth", "session migration deferred step=publish err={t}", .{err});
            return false;
        };

        const outcome = deleteAuthFile(&self.fx_dir.dir, .{}) catch |err| {
            const stat = self.fx_dir.dir.statFile(io_mod.getIo(), auth_file_name, .{}) catch |stat_err| switch (stat_err) {
                error.FileNotFound => return error.OAuthSessionCleanupUncertain,
                else => return stat_err,
            };
            if (stat.kind != .file) return error.OAuthSessionCleanupUncertain;
            debug_trace.logf("auth", "session migration deferred step=delete err={t}", .{err});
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

pub const HostMutation = struct {
    store: js_host_auth.SessionStore = js_host_auth.oauth_session_store,
    revision: [js_host_auth.max_revision_bytes]u8 = undefined,
    revision_len: usize = 0,
    exists: bool = false,

    // Host storage validates writes through its revisioned save callback.
    pub fn requireWritable(_: *HostMutation) error{CredentialStorageUnavailable}!void {}

    /// The host serializes its own storage; there is no lock to stamp.
    pub fn restamp(_: *HostMutation) void {}

    pub fn init(store: js_host_auth.SessionStore) HostMutation {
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

    pub fn useOldLogin(_: *HostMutation, _: Allocator, _: *Session, _: OldLoginCheck) Allocator.Error!void {}

    pub fn save(self: *HostMutation, alloc: Allocator, session: Session) !void {
        const text = try stringify(alloc, session);
        defer secret.zeroAndFree(alloc, text);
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
        return switch (try self.store.remove(expected)) {
            .deleted => .{ .session_deleted = true },
            .missing => .{},
        };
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
        if (std.mem.trim(u8, value, " \t\r\n").len > 0) return value;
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

/// The login of this process's key (`ProcessKey`), or the old record's when
/// the login store has none for it; null when there is none, and when it is
/// the old record's and waits for an account check or the person's
/// confirmation (`CheckedLogin`). It never calls the issuer.
pub fn load(alloc: Allocator) !?Session {
    return switch (try loadChecked(alloc)) {
        .use, .learn => |session| session,
        .none, .verify, .changed => null,
    };
}

/// The login of this process's key, as `load` reads it, with what its chats
/// may do with it. A prompt, which may call the issuer, checks a login that
/// is not `.use` before it sends (`credentials.loadFxLoginCredential`).
pub fn loadChecked(alloc: Allocator) !CheckedLogin {
    const before = session_presence.authStamp(true, true);
    const checked = try loadCheckedImpl(alloc);
    if (checked == .use or checked == .learn) session_presence.noteFxLoginVerified(before);
    return checked;
}

fn loadCheckedImpl(alloc: Allocator) !CheckedLogin {
    if (comptime host_target.is_wasm) {
        const session = (try loadFromHost(alloc, js_host_auth.oauth_session_store)) orelse return .none;
        return .{ .use = session };
    }
    if (comptime without_login_store) return .none;
    if (io_mod.homeDir() == null) {
        debug_trace.logf("auth", "session load skipped step=home err=HomeNotSet", .{});
        return .none;
    }
    var store = (LoginStore.open(false) catch |err| {
        // A profile the store cannot open, such as one fx may not write,
        // still serves the old record it holds.
        if (err != error.OutOfMemory and oldRecordPresent()) return loadOldRecordForProcess(alloc);
        return session_presence.storageError(auth_file_name, err);
    }) orelse {
        return if (oldRecordPresent()) loadOldRecordForProcess(alloc) else .none;
    };
    defer store.close();
    const key = (store.processKeyFor(alloc) catch |err| return session_presence.storageError(auth_file_name, err)) orelse {
        return if (oldRecordPresent()) loadOldRecordForProcess(alloc) else .none;
    };
    const filed = store.readLoginChecked(alloc, key.slice()) catch |err| switch (err) {
        error.OutOfMemory, error.InvalidAuthSession => return err,
        else => return session_presence.storageError(auth_file_name, err),
    };
    if (filed != .none) return filed;
    // A process bound to the old record's key, such as one that read it
    // before another fx's sign-in made the store, still reads it in place.
    return if (oldRecordPresent()) loadOldRecordForProcess(alloc) else .none;
}

/// The one-login record as old fx reads it, without the login store.
fn loadOldRecord(alloc: Allocator) !?Session {
    const home = io_mod.homeDir() orelse {
        debug_trace.logf("auth", "session load skipped step=home err=HomeNotSet", .{});
        return null;
    };
    if (storageBackend() == .macos_keychain) {
        if (try openExistingNativeFxDir()) |fx_dir| return loadKeychainProfile(alloc, fx_dir, keychainBackend());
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
    return saveNewSessionGated(alloc, session, save_gate.open);
}

/// Saves a sign-in's new login when `gate` lets it, under its credential's
/// lock in the login store (`fileNewLogin`), and returns `error.Cancelled`
/// when it does not.
pub fn saveNewSessionGated(alloc: Allocator, session: Session, gate: save_gate.SaveGate) !void {
    if (comptime host_target.is_wasm) {
        var mutation = HostMutation.init(js_host_auth.oauth_session_store);
        defer mutation.deinit();
        try mutation.captureRevision(alloc);
        if (!gate.enter()) return error.Cancelled;
        return mutation.save(alloc, session);
    }
    if (comptime without_login_store) return error.CredentialStorageUnavailable;
    saveNewLogin(alloc, session, gate) catch |err| return session_presence.storageError(auth_file_name, err);
}

/// A sign-in in this process: the entry for the login's key, then the index,
/// which makes it the last key. No other key's entry changes
/// (`LoginPerTeam.tla` `NoLostLogin`), and this process's chats use it.
fn saveNewLogin(alloc: Allocator, session: Session, gate: save_gate.SaveGate) !void {
    var store = (try LoginStore.open(true)).?;
    defer store.close();
    const key = try fileNewLogin(alloc, &store, session, gate);
    try bindKey(key.slice());
    forgetProcessOldLogin();
    session_presence.bumpAuthStamp(null);
    session_presence.noteFxLoginVerified(session_presence.authStamp(true, true));
    // The login read back from the store (`writeCredential`).
    dropEmptyOldRecord(alloc);
}

/// The lock of this process's login key, for a renewal, a team pick, or a
/// sign-out of that key alone; null when there is no login store or key.
pub fn beginExistingMutation(alloc: Allocator) !?Mutation {
    if (comptime host_target.is_wasm) {
        return @as(?Mutation, HostMutation.init(js_host_auth.oauth_session_store));
    }
    if (comptime without_login_store) return null;
    return beginKeyMutation(alloc, null) catch |err| return session_presence.storageError(auth_file_name, err);
}

/// The lock of the login `session` holds, by its own key, for a change to
/// that login, such as a team pick from the team list it gave. The key this
/// process uses plays no part: the pick changes the login the person picked
/// from. Null when there is no login store or no login of that key.
pub fn beginSessionMutation(alloc: Allocator, session: Session) !?Mutation {
    if (comptime host_target.is_wasm or without_login_store) return beginExistingMutation(alloc);
    const key = sessionKey(session) catch return beginExistingMutation(alloc);
    return beginKeyMutation(alloc, key.slice()) catch |err| return session_presence.storageError(auth_file_name, err);
}

/// The lock of `wanted`'s login, or of this process's key when `wanted` is
/// null.
fn beginKeyMutation(alloc: Allocator, wanted: ?[]const u8) !?StoreMutation {
    const opened_store = LoginStore.open(false) catch |err| {
        if (err != error.OutOfMemory and oldRecordPresent()) return beginOldRecordMutation(alloc);
        return err;
    };
    if (opened_store) |opened| {
        var store = opened;
        const found = if (wanted) |key| store.resolveKey(alloc, key) else store.processKeyFor(alloc);
        const key = (found catch |err| {
            store.close();
            return err;
        }) orelse {
            store.close();
            return beginOldRecordMutation(alloc);
        };
        if (try KeyMutation.begin(alloc, store, key)) |mutation| return .{ .key = mutation };
    }
    return beginOldRecordMutation(alloc);
}

/// The old record's own lock, `auth.lock`, which old fx takes too, when the
/// login store has no login of this process's key: the old record is renewed
/// and signed out in place there, and a profile with no login at all still has the team fx kept for the
/// next sign-in, which a sign-out forgets. Null when the profile is missing.
fn beginOldRecordMutation(alloc: Allocator) !?StoreMutation {
    var legacy = (try lockOldRecord()) orelse return null;
    errdefer legacy.deinit();
    // Another key's old record is never renewed, picked, or signed out for
    // this process's chats; one fx cannot read stays for its sign-out.
    const loaded = legacy.load(alloc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    if (loaded) |found| {
        var session = found;
        defer session.deinit(alloc);
        if (!oldRecordMayServeProcess(session)) {
            debug_trace.logf("auth", "old login withheld reason=another_key", .{});
            legacy.deinit();
            return null;
        }
    }
    return .{ .old_record = legacy };
}

fn beginExistingNativeMutation() !?NativeMutation {
    const fx_dir = (try openExistingNativeFxDir()) orelse return null;
    return @as(?NativeMutation, try lockMutation(fx_dir));
}

/// The fx profile folder, null when it does not exist.
fn openExistingNativeFxDir() !?io_mod.VerifiedDir {
    const home = io_mod.homeDir() orelse return error.HomeNotSet;
    var home_dir = io_mod.VerifiedDir{
        .dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }) catch |err| return session_presence.storageError(auth_file_name, err),
    };
    defer home_dir.close();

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

    if (try openExistingNativeFxDir()) |fx_dir| return loadKeychainProfile(alloc, fx_dir, keychainBackend());

    return switch (selectResolution(.absent, keychain.state())) {
        .missing => null,
        .keychain => keychain.takeSession().?,
        .storage_error => keychain.storageError(),
        .file_migrate, .file_defer_migration => unreachable,
    };
}

fn beginMutation() !NativeMutation {
    const home = io_mod.homeDir() orelse return error.HomeNotSet;
    var home_dir = io_mod.VerifiedDir{
        .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }),
    };
    defer home_dir.close();

    const fx_dir = try io_mod.openOrCreateVerifiedPrivateDir(&home_dir, profile_paths.rootName());
    return lockMutation(fx_dir);
}

fn lockMutation(open_fx_dir: io_mod.VerifiedDir) !NativeMutation {
    var probe = MutationLockProbe{ .fx_dir = open_fx_dir.dir };
    return lockMutationWithOps(open_fx_dir, mutation_lock_wait_ms, .{
        .ctx = &probe,
        .try_lock = MutationLockProbe.tryLock,
    });
}

fn lockMutationWithOps(
    open_fx_dir: io_mod.VerifiedDir,
    wait_ms: i64,
    ops: io_mod.LockOps,
) !NativeMutation {
    return lockMutationWithBackend(
        open_fx_dir,
        wait_ms,
        ops,
        storageBackend(),
        keychainBackend(),
    );
}

fn lockMutationWithBackend(
    open_fx_dir: io_mod.VerifiedDir,
    wait_ms: i64,
    ops: io_mod.LockOps,
    backend: StorageBackend,
    keychain: KeychainBackend,
) !NativeMutation {
    var fx_dir = open_fx_dir;
    errdefer fx_dir.close();

    const started = io_mod.awakeMilliTimestamp();
    const taken = leased_lock.acquire(
        &fx_dir,
        mutation_lock_file_name,
        started,
        wait_ms,
        ops,
        "auth",
        "fx login",
    ) catch |err| {
        // A lock fx only tries (`wait_ms` 0) is not a wait, and its busy
        // answer is expected.
        if (wait_ms > 0) sign_in_trace.record(.lock_wait, true, "outcome={s} waited_ms={d} limit_ms={d}", .{
            if (err == error.LockBusy) "given_up" else @errorName(err),
            io_mod.awakeMilliTimestamp() - started,
            wait_ms,
        });
        return session_presence.storageError(auth_file_name, err);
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
    const scope = try dupeRequiredString(alloc, object, "scope");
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
        debug_trace.logf("auth", "kept team ignored reason={t}", .{err});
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
fn stringify(alloc: Allocator, session: Session) ![]u8 {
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
    /// Guards `value`, `entries`, counters, and fault flags across concurrent
    /// backend callbacks; never held across `released.waitTimeout`.
    mutex: std.Io.Mutex = .init,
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
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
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
        const io = io_mod.getIo();
        // A read of the login store is a Keychain read as much as one of
        // the old item: tests count both.
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.load_calls += 1;
        }
        self.load_started.set(io);
        if (self.hold_loads.load(.acquire)) self.released.waitTimeout(io, holdTimeout()) catch {
            self.timed_out.store(true, .release);
        };
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.unavailable) return error.KeychainReadFailed;
        if (self.fail_load) |err| return err;
        const value = self.entry(key) orelse return null;
        return try alloc.dupe(u8, value);
    }

    fn entryStoreCallback(raw: ?*anyopaque, key: []const u8, value: []const u8) KeychainError!void {
        const self: *FakeOAuthKeychain = @ptrCast(@alignCast(raw.?));
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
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
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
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
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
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
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.unavailable) return .unavailable;
        return if (self.value != null) .present else .missing;
    }

    fn loadCallback(raw: ?*anyopaque, alloc: Allocator) KeychainError!?[]u8 {
        const self: *FakeOAuthKeychain = @ptrCast(@alignCast(raw.?));
        const io = io_mod.getIo();
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.load_calls += 1;
        }
        self.load_started.set(io);
        if (self.hold_loads.load(.acquire)) self.released.waitTimeout(io, holdTimeout()) catch {
            self.timed_out.store(true, .release);
        };
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.fail_load) |err| return err;
        const value = self.value orelse return null;
        return try alloc.dupe(u8, value);
    }

    fn storeCallback(raw: ?*anyopaque, value: []const u8) KeychainError!void {
        const self: *FakeOAuthKeychain = @ptrCast(@alignCast(raw.?));
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.store_calls += 1;
        if (self.fail_store) return error.KeychainWriteFailed;
        const replacement = try self.alloc.dupe(u8, value);
        if (self.value) |previous| secret.zeroAndFree(self.alloc, previous);
        self.value = replacement;
    }

    fn deleteCallback(raw: ?*anyopaque, _: Allocator) KeychainError!bool {
        const self: *FakeOAuthKeychain = @ptrCast(@alignCast(raw.?));
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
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
    var store = (try LoginStore.open(true)).?;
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
        try store.writeCredential(alloc, credential.slice(), session);
    }
    try store.fileEntry(alloc, key.slice(), entryOf(session, credential.slice()), true, null);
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

    var first = try lockMutationWithOps(
        .{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) },
        0,
        .{},
    );
    defer first.deinit();

    try std.testing.expectError(
        error.LockBusy,
        lockMutationWithOps(
            .{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) },
            0,
            .{},
        ),
    );
}

test "the fx login lock records each wait it makes, and none for a lock it only tries" {
    sign_in_trace.resetForTest();
    defer sign_in_trace.resetForTest();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // A lock fx only tries (wait 0) is no wait: taken or busy, it records nothing.
    var held = try lockMutationWithOps(.{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) }, 0, .{});
    try std.testing.expectError(
        error.LockBusy,
        lockMutationWithOps(.{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) }, 0, .{}),
    );
    var events: [sign_in_trace.ring_capacity]sign_in_trace.Event = undefined;
    try std.testing.expectEqual(@as(usize, 0), sign_in_trace.snapshot(&events));

    // A wait that runs out while another holds the lock gives up.
    try std.testing.expectError(
        error.LockBusy,
        lockMutationWithOps(.{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) }, 50, .{}),
    );
    held.deinit();

    // A free lock is taken; any other lock error is recorded by name.
    var taken = try lockMutationWithOps(.{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) }, 50, .{});
    taken.deinit();
    const Denied = struct {
        fn tryLock(_: ?*anyopaque, _: std.Io.File) anyerror!bool {
            return error.AccessDenied;
        }
    };
    // The caller sees a storage failure; the record keeps the lock's own error.
    try std.testing.expectError(
        error.CredentialStorageUnavailable,
        lockMutationWithOps(.{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) }, 50, .{ .try_lock = Denied.tryLock }),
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
    var store = (try LoginStore.open(true)).?;
    defer store.close();
    _ = try fileNewLogin(alloc, &store, session, save_gate.open);
}

fn expectLoadedToken(alloc: Allocator, expected: []const u8) !void {
    var loaded = (try load(alloc)) orelse return error.TestExpectedLogin;
    defer loaded.deinit(alloc);
    try std.testing.expectEqualStrings(expected, loaded.access_token);
}

fn testIndex(alloc: Allocator) !login_store.Index {
    var store = (try LoginStore.open(false)).?;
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
    try std.testing.expect(sameTokens(session, again) and
        optionalBytesEqual(session.team_id, again.team_id) and
        optionalBytesEqual(session.team_slug, again.team_slug) and
        optionalBytesEqual(session.account_id, again.account_id));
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
    try std.testing.expect(sameTokens(entry, again) and
        optionalBytesEqual(entry.team_id, again.team_id) and
        optionalBytesEqual(entry.team_slug, again.team_slug) and
        optionalBytesEqual(entry.account_id, again.account_id));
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

    var store = (try LoginStore.open(false)).?;
    defer store.close();
    var kept = (try store.readLoginWithRawTeam(alloc, "team_a", null)).?;
    defer kept.deinit(alloc);
    try std.testing.expect(sameTokens(team_a, kept) and
        optionalBytesEqual(team_a.team_id, kept.team_id) and
        optionalBytesEqual(team_a.team_slug, kept.team_slug) and
        optionalBytesEqual(team_a.account_id, kept.account_id));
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

    var loaded = (try load(alloc)).?;
    defer loaded.deinit(alloc);
    try std.testing.expectEqualStrings("old-token", loaded.access_token);
    try std.testing.expectEqualStrings("team_123", loaded.team_id.?);
    try std.testing.expect(loaded.team_slug == null);
    try std.testing.expect(home.exists(".fx/" ++ auth_file_name));
    const key = (try processKey(alloc)).?;
    defer alloc.free(key);
    try std.testing.expectEqualStrings("team_123", key);
    try expectLoadedToken(alloc, "old-token");
}

test "another fx's sign-in for team B leaves this process on team A" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var team_a = try testLogin(alloc, "token-a", "team_a", null, null);
    defer team_a.deinit(alloc);
    var team_b = try testLogin(alloc, "token-b", "team_b", null, null);
    defer team_b.deinit(alloc);

    try signInAsAnotherFx(alloc, team_a);
    try expectLoadedToken(alloc, "token-a");
    try signInAsAnotherFx(alloc, team_b);
    try expectLoadedToken(alloc, "token-a");
    const key = (try processKey(alloc)).?;
    defer alloc.free(key);
    try std.testing.expectEqualStrings("team_a", key);
}

test "an index change keeps the keys another fx listed after this store opened" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var first = (try LoginStore.open(true)).?;
    defer first.close();
    var second = (try LoginStore.open(true)).?;
    defer second.close();

    try second.fileEntry(alloc, "team_b", .{ .credential = @constCast("cred_b") }, true, null);
    try first.fileEntry(alloc, "team_a", .{ .credential = @constCast("cred_a") }, true, null);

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
        var store = (try LoginStore.open(false)).?;
        defer store.close();
        const credential = try newCredentialId(team_b);
        try store.writeCredential(alloc, credential.slice(), team_b);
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
    try home.tmp.dir.createDirPath(std.testing.io, profile_paths.rootName());
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);
    try writeTestAuthFile(fx_dir, test_session_json);
    try expectLoadedToken(alloc, "access");
    var team_b = try testLogin(alloc, "token-b", "team_b", null, "user_x");
    defer team_b.deinit(alloc);

    try signInAsAnotherFx(alloc, team_b);

    try expectLoadedToken(alloc, "access");
    var mutation = (try beginExistingMutation(alloc)).?;
    defer mutation.deinit();
    try std.testing.expect(mutation == .old_record);
}

test "an old record of another team never reaches a process bound to its own key when the store cannot open" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    try home.tmp.dir.createDirPath(std.testing.io, profile_paths.rootName());
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);
    // This process's chats use team A; the old record holds team-id's login,
    // and a file where the store's folder goes keeps the store from opening.
    try bindKey("team_a");
    try writeTestAuthFile(fx_dir, test_session_json);
    try fx_dir.writeFile(std.testing.io, .{ .sub_path = logins_dir_name, .data = "" });

    try std.testing.expect((try load(alloc)) == null);
    try std.testing.expect((try beginExistingMutation(alloc)) == null);
    try std.testing.expect(home.exists(".fx/" ++ auth_file_name));
}

test "an old record still serves a process that binds no key yet when the store cannot open" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    try home.tmp.dir.createDirPath(std.testing.io, profile_paths.rootName());
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);
    try writeTestAuthFile(fx_dir, test_session_json);
    try fx_dir.writeFile(std.testing.io, .{ .sub_path = logins_dir_name, .data = "" });

    try expectLoadedToken(alloc, "access");
    // It is now this process's key, and its mutation reaches the old record.
    var mutation = (try beginExistingMutation(alloc)).?;
    defer mutation.deinit();
    try std.testing.expect(mutation == .old_record);
}

test "a process on the old record stays on it when another fx signs in an account to the same team" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    try home.tmp.dir.createDirPath(std.testing.io, profile_paths.rootName());
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);
    try writeTestAuthFile(fx_dir, test_session_json);
    try expectLoadedToken(alloc, "access");
    var other_account = try testLogin(alloc, "token-x", "team-id", null, "user_x");
    defer other_account.deinit(alloc);

    try signInAsAnotherFx(alloc, other_account);

    try expectLoadedToken(alloc, "access");
    const key = (try processKey(alloc)).?;
    defer alloc.free(key);
    try std.testing.expectEqualStrings("team-id", key);
    var mutation = (try beginExistingMutation(alloc)).?;
    defer mutation.deinit();
    try std.testing.expect(mutation == .old_record);
}

test "a team pick on the old record keeps its team for old fx and other chats, and both teams renew and sign out through it" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    try home.tmp.dir.createDirPath(std.testing.io, profile_paths.rootName());
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);
    try writeTestAuthFile(fx_dir, test_session_json);
    try expectLoadedToken(alloc, "access");
    var picked = try testLogin(alloc, "access", "team_b", "b-slug", null);
    defer picked.deinit(alloc);

    {
        var mutation = (try beginExistingMutation(alloc)).?;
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
        var loaded = (try load(alloc)).?;
        defer loaded.deinit(alloc);
        try std.testing.expectEqualStrings("team_b", loaded.team_id.?);
    }
    // Another chat of the profile stays on the record's team.
    try bindKey("team-id");
    {
        var loaded = (try load(alloc)).?;
        defer loaded.deinit(alloc);
        try std.testing.expectEqualStrings("team-id", loaded.team_id.?);
        try std.testing.expectEqualStrings("access", loaded.access_token);
    }

    // A renewal on team B writes the one copy, and the record keeps its team.
    try bindKey("team_b");
    var renewed = try testLogin(alloc, "renewed", "team_b", "b-slug", null);
    defer renewed.deinit(alloc);
    {
        var mutation = (try beginExistingMutation(alloc)).?;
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
    try bindKey("team-id");
    try expectLoadedToken(alloc, "renewed");

    // A sign-out ends that login for both teams and for old fx, as before.
    {
        var mutation = (try beginExistingMutation(alloc)).?;
        defer mutation.deinit();
        const deleted = try mutation.delete(alloc);
        try std.testing.expect(deleted.session_deleted and !deleted.local_cleanup_failed);
    }
    try std.testing.expect(!home.exists(".fx/" ++ auth_file_name));
    try std.testing.expect(!home.exists(".fx/logins/team-id.json"));
    try std.testing.expect(!home.exists(".fx/logins/team_b.json"));
    try std.testing.expect((try load(alloc)) == null);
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

test "a chat on an old login saved with only its team's slug takes a sign-in for that team saved with its id" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var slug_only = try testLogin(alloc, "token-old", null, "example-team", null);
    defer slug_only.deinit(alloc);
    var by_id = try testLogin(alloc, "token-new", "team_fixture", "example-team", null);
    defer by_id.deinit(alloc);
    try saveNewSession(alloc, slug_only);
    // The slug-only login is retired, and another fx signs in to the team.
    {
        var mutation = (try beginExistingMutation(alloc)).?;
        defer mutation.deinit();
        _ = try mutation.delete(alloc);
    }
    try signInAsAnotherFx(alloc, by_id);
    try expectLoadedToken(alloc, "token-new");
}

test "a sign-out removes only this process's key" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var team_a = try testLogin(alloc, "token-a", "team_a", null, null);
    defer team_a.deinit(alloc);
    var team_b = try testLogin(alloc, "token-b", "team_b", null, null);
    defer team_b.deinit(alloc);
    try saveNewSession(alloc, team_a);
    try signInAsAnotherFx(alloc, team_b);

    var mutation = (try beginExistingMutation(alloc)).?;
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
    var account_x = try testLogin(alloc, "token-x", "team_a", null, "user_x");
    defer account_x.deinit(alloc);
    var account_y = try testLogin(alloc, "token-y", "team_a", null, "user_y");
    defer account_y.deinit(alloc);
    try saveNewSession(alloc, account_x);
    try signInAsAnotherFx(alloc, account_y);
    try expectLoadedToken(alloc, "token-x");
    try std.testing.expect(home.exists(".fx/logins/user_x.team_a.json"));
    try std.testing.expect(home.exists(".fx/logins/user_y.team_a.json"));
}

fn entryCredential(alloc: Allocator, key: []const u8) ![]u8 {
    var store = (try LoginStore.open(false)).?;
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

    var store = (try LoginStore.open(false)).?;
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
    var read = (try store.readLoginWithRawTeam(alloc, "team_a", null)).?;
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
    var store = (try LoginStore.open(false)).?;
    defer store.close();
    var on_a = (try store.readLoginWithRawTeam(alloc, "user_x.team_a", null)).?;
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
    var store = (try LoginStore.open(false)).?;
    defer store.close();
    var on_b = (try store.readLoginWithRawTeam(alloc, "user_x.team_b", null)).?;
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
    var store = (try LoginStore.open(false)).?;
    defer store.close();
    var on_x = (try store.readLoginWithRawTeam(alloc, "user_x.team_a", null)).?;
    defer on_x.deinit(alloc);
    try std.testing.expectEqualStrings("token-x", on_x.access_token);
    try std.testing.expect(home.exists(".fx/credentials/user_x.json"));
    try std.testing.expect(home.exists(".fx/credentials/user_y.json"));
}

test "a chat on an old login with no account takes the one sign-in of its team that names an account" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var old = try testLogin(alloc, "token-old", "team_a", null, null);
    defer old.deinit(alloc);
    var with_account = try testLogin(alloc, "token-new", "team_a", null, "user_x");
    defer with_account.deinit(alloc);
    try saveNewSession(alloc, old);
    {
        var mutation = (try beginExistingMutation(alloc)).?;
        defer mutation.deinit();
        _ = try mutation.delete(alloc);
    }
    try signInAsAnotherFx(alloc, with_account);
    try expectLoadedToken(alloc, "token-new");
}

test "a sign-in is refused while the last login's credential or the login index cannot be written" {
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
    var team_b = try testLogin(alloc, "token-b", "team_b", null, null);
    defer team_b.deinit(alloc);
    var team_a = try testLogin(alloc, "token-a", "team_a", null, null);
    defer team_a.deinit(alloc);
    var renewed = try testLogin(alloc, "token-a2", "team_a", null, null);
    defer renewed.deinit(alloc);
    try signInAsAnotherFx(alloc, team_b);
    try signInAsAnotherFx(alloc, team_a);
    try expectLoadedToken(alloc, "token-a");

    try writeTestIndex(&home, "{not json");
    try expectLoadedToken(alloc, "token-a");
    try std.testing.expectEqual(host_contract.SecretStorePresence.present, presence());
    {
        var mutation = (try beginExistingMutation(alloc)).?;
        defer mutation.deinit();
        try mutation.save(alloc, renewed);
    }
    try expectLoadedToken(alloc, "token-a2");

    // The sign-out rebuilds the index without this key.
    {
        var mutation = (try beginExistingMutation(alloc)).?;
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
    var team_a = try testLogin(alloc, "token-a", "team_a", null, null);
    defer team_a.deinit(alloc);
    try signInAsAnotherFx(alloc, team_a);
    try writeTestIndex(&home, "{not json");
    try std.testing.expectEqual(host_contract.SecretStorePresence.missing, presence());
    try std.testing.expect((try load(alloc)) == null);
    try std.testing.expect((try processKey(alloc)) == null);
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

test "login store: index and entry reject group or world permissions and accept 0o600" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var login = try testLogin(alloc, "token-a", "team_a", null, "user_x");
    defer login.deinit(alloc);
    try signInAsAnotherFx(alloc, login);
    var store = (try LoginStore.open(false)).?;
    defer store.close();

    const index_path = ".fx/" ++ login_index_file_name;
    const entry_path = ".fx/" ++ logins_dir_name ++ "/user_x.team_a.json";
    for ([_]std.posix.mode_t{ 0o644, 0o640, 0o604 }) |mode| {
        {
            var file = try home.tmp.dir.openFile(std.testing.io, index_path, .{});
            defer file.close(std.testing.io);
            try file.setPermissions(std.testing.io, .fromMode(mode));
        }
        try std.testing.expectError(error.InsecureAuthFile, store.readIndexBytes(alloc));
        var refusal_buf: [store_file.fix_text_bytes]u8 = undefined;
        const why = loginIndexRefusalText(&refusal_buf) orelse return error.TestExpectedRefusal;
        try std.testing.expect(std.mem.find(u8, why, "chmod 600") != null);
    }
    {
        var file = try home.tmp.dir.openFile(std.testing.io, index_path, .{});
        defer file.close(std.testing.io);
        try file.setPermissions(std.testing.io, .fromMode(0o600));
    }
    const index_bytes = (try store.readIndexBytes(alloc)) orelse return error.TestUnexpectedResult;
    alloc.free(index_bytes);

    for ([_]std.posix.mode_t{ 0o644, 0o640, 0o604 }) |mode| {
        {
            var file = try home.tmp.dir.openFile(std.testing.io, entry_path, .{});
            defer file.close(std.testing.io);
            try file.setPermissions(std.testing.io, .fromMode(mode));
        }
        try std.testing.expectError(error.InsecureAuthFile, store.readEntry(alloc, "user_x.team_a"));
    }
    {
        var file = try home.tmp.dir.openFile(std.testing.io, entry_path, .{});
        defer file.close(std.testing.io);
        try file.setPermissions(std.testing.io, .fromMode(0o600));
    }
    var entry = (try store.readEntry(alloc, "user_x.team_a")) orelse return error.TestUnexpectedResult;
    entry.deinit(alloc);
}

test "login store: entry of exact max_entry_bytes loads and one byte more is rejected" {
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var store = (try LoginStore.open(true)).?;
    defer store.close();

    const head = "{\"version\":2,\"account_id\":\"user_x\",\"team_id\":\"team_a\",\"credential\":\"user_x\"}";
    const full = try alloc.alloc(u8, login_store.max_entry_bytes + 1);
    defer alloc.free(full);
    @memcpy(full[0..head.len], head);
    @memset(full[head.len..], ' ');
    const entry_path = ".fx/" ++ logins_dir_name ++ "/user_x.team_a.json";

    try home.tmp.dir.writeFile(std.testing.io, .{ .sub_path = entry_path, .data = full[0..login_store.max_entry_bytes], .flags = .{ .permissions = .fromMode(0o600) } });
    var entry = (try store.readEntry(alloc, "user_x.team_a")) orelse return error.TestUnexpectedResult;
    defer entry.deinit(alloc);
    try std.testing.expectEqualStrings("user_x", entry.account_id.?);
    try std.testing.expectEqualStrings("team_a", entry.team_id.?);

    try home.tmp.dir.writeFile(std.testing.io, .{ .sub_path = entry_path, .data = full, .flags = .{ .permissions = .fromMode(0o600) } });
    try std.testing.expectError(error.StreamTooLong, store.readEntry(alloc, "user_x.team_a"));
}

test "login store: applyEntryMetadata rejects mismatched account_id and accepts matching or null" {
    const alloc = std.testing.allocator;
    const mismatch: login_store.Entry = .{
        .team_id = @constCast("team_new"),
        .team_slug = @constCast("slug-new"),
        .account_id = @constCast("user_y"),
        .credential = @constCast("user_x"),
    };
    {
        var session = try testLogin(alloc, "token-a", "team_old", "slug-old", "user_x");
        defer session.deinit(alloc);
        try std.testing.expectError(error.InvalidAuthSession, LoginStore.applyEntryMetadata(alloc, &session, mismatch));
        try std.testing.expectEqualStrings("user_x", session.account_id.?);
        try std.testing.expectEqualStrings("team_old", session.team_id.?);
    }
    const Case = struct { session_account: ?[]const u8, entry_account: ?[]const u8, expected: ?[]const u8 };
    for ([_]Case{
        .{ .session_account = "user_x", .entry_account = "user_x", .expected = "user_x" },
        .{ .session_account = "user_x", .entry_account = null, .expected = "user_x" },
        .{ .session_account = null, .entry_account = "user_y", .expected = "user_y" },
        .{ .session_account = null, .entry_account = null, .expected = null },
    }) |case| {
        var session = try testLogin(alloc, "token-a", "team_old", null, case.session_account);
        defer session.deinit(alloc);
        try LoginStore.applyEntryMetadata(alloc, &session, .{
            .team_id = @constCast("team_new"),
            .team_slug = @constCast("slug-new"),
            .account_id = if (case.entry_account) |v| @constCast(v) else null,
            .credential = @constCast("cred_a"),
        });
        try std.testing.expectEqualStrings("team_new", session.team_id.?);
        try std.testing.expectEqualStrings("slug-new", session.team_slug.?);
        try std.testing.expect(optionalBytesEqual(case.expected, session.account_id));
    }

    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var login = try testLogin(alloc, "token-a", "team_a", null, "user_x");
    defer login.deinit(alloc);
    try signInAsAnotherFx(alloc, login);
    var store = (try LoginStore.open(false)).?;
    defer store.close();
    try store.writeEntry(alloc, "user_y.team_a", mismatch);
    try std.testing.expectError(error.InvalidAuthSession, store.readLoginWithRawTeam(alloc, "user_y.team_a", null));
    try std.testing.expectError(error.InvalidAuthSession, store.readLoginChecked(alloc, "user_y.team_a"));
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
    try home.tmp.dir.createDirPath(std.testing.io, profile_paths.rootName());
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);
    try writeTestAuthFile(fx_dir, "{\"version\":1,\"issuer\":\"https://vercel.com\",\"client_id\":\"client\",\"access_token\":\"access\",\"refresh_token\":\"refresh\",\"expires_at_ms\":1,\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\",\"team_slug\":\"team-slug\",\"team_id\":\"team-id\",\"fx_account\":\"user_x\"}");
    try expectLoadedToken(alloc, "access");
    var picked = try testLogin(alloc, "access", "team_b", "b-slug", null);
    defer picked.deinit(alloc);
    {
        var mutation = (try beginExistingMutation(alloc)).?;
        defer mutation.deinit();
        try mutation.save(alloc, picked);
    }
    var store = (try LoginStore.open(false)).?;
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
    try home.tmp.dir.createDirPath(std.testing.io, profile_paths.rootName());
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);
    const record = "{{\"version\":1,\"issuer\":\"https://vercel.com\",\"client_id\":\"client\",\"access_token\":\"access\",\"refresh_token\":\"refresh\",\"expires_at_ms\":1,\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\",\"team_id\":\"{s}\"{s}}}";
    var buffer: [512]u8 = undefined;
    try writeTestAuthFile(fx_dir, try std.mem.print(&buffer, record, .{ "team_a", ",\"fx_account\":\"user_x\"" }));
    try expectLoadedToken(alloc, "access");
    // The older fx picks team B: the record no longer says whose it is.
    try writeTestAuthFile(fx_dir, try std.mem.print(&buffer, record, .{ "team_b", "" }));
    try std.testing.expect((try load(alloc)) == null);
    try std.testing.expect((try loadChecked(alloc)) == .verify);
    {
        var mutation = (try beginExistingMutation(alloc)).?;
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
    var loaded = (try load(alloc)).?;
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
    for ([_][]const u8{ ".fx", ".fx/" ++ logins_dir_name, ".fx/" ++ credentials_dir_name }) |dir| {
        try home.tmp.dir.createDirPath(std.testing.io, dir);
    }
    var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
    defer fx_dir.close(std.testing.io);
    // An older fx wrote the record last, so it says no account.
    try writeTestAuthFile(fx_dir, "{\"version\":1,\"issuer\":\"https://vercel.com\",\"client_id\":\"client\",\"access_token\":\"access\",\"refresh_token\":\"refresh\",\"expires_at_ms\":1,\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\",\"team_id\":\"team_a\"}");
    try home.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".fx/" ++ logins_dir_name ++ "/team_b.json", .data = "{\"version\":2,\"team_id\":\"team_b\",\"old_record_account\":\"user_x\",\"credential\":\"_auth\"}\n", .flags = .{ .permissions = .fromMode(0o600) } });
    try writeTestIndex(&home, "{\"version\":2,\"last\":\"team_b\",\"keys\":[\"team_b\"]}\n");
    try bindKey("team_b");
    // Another chat of this process learned account Y on the record.
    noteProcessOldAccount("user_y");
    try std.testing.expect((try loadChecked(alloc)) == .changed);
    var mutation = (try beginExistingMutation(alloc)).?;
    defer mutation.deinit();
    var session = (try mutation.load(alloc)).?;
    defer session.deinit(alloc);
    try std.testing.expectEqual(OldLoginUse.changed, mutation.oldLoginCheck(session).use);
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

const max_old_login_swap_fuzz_bytes = 512;

fn fuzzOldLoginSwapDigest(_: void, smith: *std.testing.Smith) anyerror!void {
    const alloc = std.testing.allocator;
    var raw_buf: [max_old_login_swap_fuzz_bytes]u8 = undefined;
    const raw_len: usize = @intCast(smith.slice(&raw_buf));
    const raw = raw_buf[0..raw_len];

    // Parsing arbitrary fuzzed bytes as a v1 auth.json must either succeed with
    // a freeable Session or return a structured error without panicking/leaking.
    if (parse(alloc, raw)) |parsed| {
        var owned = parsed;
        defer owned.deinit(alloc);
        _ = oldTokensDigest(owned);
    } else |_| {}

    if (raw.len < 6) return;
    const flags = raw[0];
    const body = raw[1..];
    const a1_len = @min(@as(usize, body[0]) % 32, body.len - 1);
    const rest1 = body[1..];
    const at1 = rest1[0..@min(a1_len, rest1.len)];
    const r1_off = at1.len;
    if (r1_off >= rest1.len) return;
    const r1_len = @as(usize, rest1[r1_off]) % 32;
    const rest2 = rest1[r1_off + 1 ..];
    const rt1 = rest2[0..@min(r1_len, rest2.len)];
    const a2_off = rt1.len;
    if (a2_off >= rest2.len) return;
    const a2_len = @as(usize, rest2[a2_off]) % 32;
    const rest3 = rest2[a2_off + 1 ..];
    const at2 = rest3[0..@min(a2_len, rest3.len)];
    const rt2 = rest3[at2.len..@min(at2.len + 32, rest3.len)];

    const mk = struct {
        fn build(at: []const u8, rt: []const u8, team: ?[]const u8, fx_acct: ?[]const u8) Session {
            return .{
                .issuer = @constCast("https://vercel.com"),
                .client_id = @constCast("client"),
                .access_token = @constCast(at),
                .refresh_token = @constCast(rt),
                .expires_at_ms = 1_900_000_000_000,
                .scope = @constCast("openid"),
                .token_type = @constCast("Bearer"),
                .team_id = if (team) |t| @constCast(t) else null,
                .fx_account = if (fx_acct) |a| @constCast(a) else null,
            };
        }
    }.build;

    const s1 = mk(at1, rt1, "team_1", null);
    const s2_same = mk(at1, rt1, "team_1", null);
    const s2 = mk(at2, rt2, if ((flags & 1) != 0) "team_2" else "team_1", if ((flags & 2) != 0) "acct_b" else null);
    const d1 = oldTokensDigest(s1);
    const d1_same = oldTokensDigest(s2_same);
    try std.testing.expectEqual(d1, d1_same);
    const same_tokens = std.mem.eql(u8, at1, at2) and std.mem.eql(u8, rt1, rt2);
    const d2 = oldTokensDigest(s2);
    try std.testing.expectEqual(same_tokens, std.mem.eql(u8, &d1, &d2));

    // Check unlearned process_key swap detection under an isolated synthetic HOME.
    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HOME", "/tmp/fx-fuzz-old-login-home");
    io_mod.setEnvironMap(&env_map);
    defer io_mod.resetEnvironForTest();
    forgetProcessOldLogin();
    defer forgetProcessOldLogin();

    try bindKey("team_1");
    noteProcessOldTokens(s1);
    noteProcessOldRecordTeam(OldLoginTeam.of(s1));
    try std.testing.expect(processOldTokensMatch(s1));
    try std.testing.expectEqual(same_tokens, processOldTokensMatch(s2));

    // Unlearned _auth entry: any token change or raw team change must fail closed.
    const raw_team_2 = OldLoginTeam.of(s2);
    const duped = try dupeSessionForFuzz(alloc, s2);
    const checked = checkOldRecordEntry(alloc, duped, null, raw_team_2);
    switch (checked) {
        .use, .learn => |owned| {
            var tmp_owned = owned;
            tmp_owned.deinit(alloc);
            try std.testing.expect(same_tokens);
            try std.testing.expect((flags & 1) == 0);
        },
        .changed, .verify, .none => {
            if (same_tokens and (flags & 1) == 0 and (flags & 2) == 0) {
                return error.TestUnexpectedResult;
            }
        },
    }

    // Own refresh updates digest so the same process continues using s2.
    noteProcessOldTokens(s2);
    try std.testing.expect(processOldTokensMatch(s2));
    forgetProcessOldLogin();
}

fn dupeSessionForFuzz(alloc: Allocator, s: Session) !Session {
    const iss = try alloc.dupe(u8, s.issuer);
    errdefer alloc.free(iss);
    const cid = try alloc.dupe(u8, s.client_id);
    errdefer alloc.free(cid);
    const access_token = try alloc.dupe(u8, s.access_token);
    errdefer alloc.free(access_token);
    const refresh_token = try alloc.dupe(u8, s.refresh_token);
    errdefer alloc.free(refresh_token);
    const scope = try alloc.dupe(u8, s.scope);
    errdefer alloc.free(scope);
    const token_type = try alloc.dupe(u8, s.token_type);
    errdefer alloc.free(token_type);
    const team_id = if (s.team_id) |t| try alloc.dupe(u8, t) else null;
    errdefer if (team_id) |t| alloc.free(t);
    const fx_account = if (s.fx_account) |a| try alloc.dupe(u8, a) else null;
    return .{
        .issuer = iss,
        .client_id = cid,
        .access_token = access_token,
        .refresh_token = refresh_token,
        .expires_at_ms = s.expires_at_ms,
        .scope = scope,
        .token_type = token_type,
        .team_id = team_id,
        .fx_account = fx_account,
    };
}

test "old_login_swap_digest: unlearned legacy auth.json digest and raw team checks reject swaps on fuzzed bytes" {
    const seeds = @import("fuzz_seed").slices(.{
        "{\"version\":1,\"issuer\":\"https://vercel.com\",\"client_id\":\"c\",\"access_token\":\"a\",\"refresh_token\":\"r\",\"expires_at_ms\":1,\"scope\":\"openid\",\"token_type\":\"Bearer\",\"team_id\":\"team_1\"}",
        "\x00\x01a\x02bc\x02ab\x01c",
        "\x01\x03tok\x02rt\x03tokrt",
        "\x02\x03tok\x02rt\x03tokrt",
        "\x03\x03tok\x03rt1\x03tokrt2",
    });
    try std.testing.fuzz({}, fuzzOldLoginSwapDigest, .{
        .corpus = &(seeds ++ @import("fuzz_corpus").old_login_swap_digest.*),
    });
}

test "every saved input of the old_login_swap_digest fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").old_login_swap_digest, max_old_login_swap_fuzz_bytes);
}

fn testEntry(cred: []const u8, team_id: ?[]const u8, team_slug: ?[]const u8, old_account: ?[]const u8) login_store.Entry {
    return .{ .team_id = if (team_id) |v| @constCast(v) else null, .team_slug = if (team_slug) |v| @constCast(v) else null, .old_record_account = if (old_account) |v| @constCast(v) else null, .credential = @constCast(cred) };
}

fn testWriteCred(alloc: Allocator, store: *LoginStore, id: []const u8, token: []const u8) !void {
    var session = try testLogin(alloc, token, null, null, null);
    defer session.deinit(alloc);
    try store.writeCredential(alloc, id, session);
}

fn expectCredToken(alloc: Allocator, store: *LoginStore, id: []const u8, expected: []const u8) !void {
    var session = (try store.readCredential(alloc, id)) orelse return error.TestExpectedNonNull;
    defer session.deinit(alloc);
    try std.testing.expectEqualStrings(expected, session.access_token);
}

fn expectEntryCred(alloc: Allocator, store: *LoginStore, key: []const u8, expected: []const u8) !void {
    var entry = (try store.readEntry(alloc, key)) orelse return error.TestExpectedNonNull;
    defer entry.deinit(alloc);
    try std.testing.expectEqualStrings(expected, entry.credential);
}

fn expectBoundKey(expected: []const u8) !void {
    var buf: login_store.KeyBuffer = .{};
    try std.testing.expect(boundKey(&buf) and std.mem.eql(u8, expected, buf.slice()));
}

fn testBeginKey(alloc: Allocator, key: []const u8) anyerror!?KeyMutation {
    var buf: login_store.KeyBuffer = .{};
    try buf.set(key);
    const store = (try LoginStore.open(false)) orelse return null;
    return KeyMutation.begin(alloc, store, buf);
}

fn testRemoveEntryUnderLock(alloc: Allocator, store: *LoginStore, key: []const u8) !void {
    var index = try store.readIndexForChange(alloc);
    defer index.deinit(alloc);
    try index.remove(alloc, key);
    try store.writeIndex(alloc, &index);
    _ = try store.deleteEntry(key);
}

const KeyMutationTestHold = union(enum) {
    lock: io_mod.TimedAdvisoryLock,
    key: KeyMutation,
    old: NativeMutation,
    fn release(self: *KeyMutationTestHold) void {
        switch (self.*) {
            .lock => |*l| l.release(),
            .key => |*k| k.deinit(),
            .old => |*o| o.deinit(),
        }
    }
};

fn testBeginWhileHeld(alloc: Allocator, key: []const u8, hold_in: KeyMutationTestHold, ctx: anytype, comptime on_busy: anytype) !?KeyMutation {
    const testing_event = @import("../shared/testing_event.zig");
    var hold = hold_in;
    var worker: KeyMutationTestWorker = .{ .alloc = alloc, .key = key };
    defer worker.deinit();
    {
        var busy: std.Io.Event = .unset;
        leased_lock.test_busy_event.store(&busy, .release);
        defer leased_lock.test_busy_event.store(null, .release);
        var task = io_mod.getIo().concurrent(KeyMutationTestWorker.run, .{&worker}) catch |err| {
            hold.release();
            return err;
        };
        defer task.await(io_mod.getIo());
        defer hold.release();
        try std.testing.expect(testing_event.setInTime(&busy));
        try on_busy(&hold, ctx);
    }
    return worker.take();
}

const KeyMutationTestWorker = struct {
    alloc: Allocator,
    key: []const u8,
    done: std.atomic.Value(bool) = .init(false),
    result: anyerror!?KeyMutation = null,
    fn run(self: *KeyMutationTestWorker) void {
        self.result = testBeginKey(self.alloc, self.key);
        self.done.store(true, .seq_cst);
        if (leased_lock.test_busy_event.load(.seq_cst)) |ev| ev.set(io_mod.getIo());
    }
    fn take(self: *KeyMutationTestWorker) !?KeyMutation {
        const out = self.result;
        self.result = null;
        return out;
    }
    fn deinit(self: *KeyMutationTestWorker) void {
        if (self.take() catch null) |found| {
            var owned = found;
            owned.deinit();
        }
    }
};

const KeyMutationTestSaveHook = struct {
    alloc: Allocator,
    key: []const u8,
    new_cred: ?[]const u8,
    fired: bool = false,
    fn syncFile(raw: ?*anyopaque, _: std.Io.File) anyerror!void {
        const self: *KeyMutationTestSaveHook = @ptrCast(@alignCast(raw.?));
        if (self.fired) return;
        self.fired = true;
        var store = (try LoginStore.open(false)) orelse return error.TestExpectedNonNull;
        defer store.close();
        if (self.new_cred) |cred| {
            try testWriteCred(self.alloc, &store, cred, "tok-2");
            try store.fileEntry(self.alloc, self.key, testEntry(cred, if (login_store.namesNoTeam(self.key)) null else self.key, null, null), true, null);
        } else _ = try store.unfileLogin(self.alloc, self.key, "c1");
    }
};

test "KeyMutation.begin waits on logins.lock, returns null on delete, retries on swing, and caps at 16" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const testing_event = @import("../shared/testing_event.zig");
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var store = (try LoginStore.open(true)).?;
    defer store.close();
    const Ctx = struct { a: Allocator, s: *LoginStore };
    const ctx: Ctx = .{ .a = alloc, .s = &store };

    // Deleted while waiting on logins.lock.
    try testWriteCred(alloc, &store, "c1", "tok-1");
    try store.fileEntry(alloc, "team_a", testEntry("c1", "team_a", null, null), true, null);
    try std.testing.expect((try testBeginWhileHeld(alloc, "team_a", .{ .lock = try store.lockIndex() }, ctx, struct {
        fn f(_: *KeyMutationTestHold, c: Ctx) !void {
            try testRemoveEntryUnderLock(c.a, c.s, "team_a");
        }
    }.f)) == null);

    // Deleted via holder while blocked on cred.lock.
    try store.fileEntry(alloc, "team_a", testEntry("c1", "team_a", null, null), true, null);
    try std.testing.expect((try testBeginWhileHeld(alloc, "team_a", .{ .key = (try testBeginKey(alloc, "team_a")).? }, alloc, struct {
        fn f(h: *KeyMutationTestHold, a: Allocator) !void {
            try std.testing.expect((try h.key.delete(a)).session_deleted);
        }
    }.f)) == null);

    // Swung c1 -> c2 while blocked on c1.lock.
    try testWriteCred(alloc, &store, "c1", "tok-1");
    try store.fileEntry(alloc, "team_a", testEntry("c1", "team_a", null, null), true, null);
    {
        var got = (try testBeginWhileHeld(alloc, "team_a", .{ .lock = (try store.lockCredential("c1")).lock }, ctx, struct {
            fn f(_: *KeyMutationTestHold, c: Ctx) !void {
                var c2_lock = try c.s.lockCredential("c2");
                defer c2_lock.lock.release();
                try testWriteCred(c.a, c.s, "c2", "tok-2");
                try c.s.fileEntry(c.a, "team_a", testEntry("c2", "team_a", null, null), true, null);
            }
        }.f)).?;
        defer got.deinit();
        try std.testing.expectEqualStrings("c2", got.credential.slice());
        var loaded = (try got.load(alloc)).?;
        defer loaded.deinit(alloc);
        try std.testing.expectEqualStrings("tok-2", loaded.access_token);
    }

    // 16 consecutive swings while blocked return LockBusy.
    try testWriteCred(alloc, &store, "s0", "tok-0");
    try store.fileEntry(alloc, "team_a", testEntry("s0", "team_a", null, null), true, null);
    var w2: KeyMutationTestWorker = .{ .alloc = alloc, .key = "team_a" };
    defer w2.deinit();
    var swings: usize = 0;
    {
        var busy: [48]std.Io.Event = @splat(.unset);
        leased_lock.test_busy_event.store(&busy[0], .seq_cst);
        defer leased_lock.test_busy_event.store(null, .release);
        var held = try store.lockCredential("s0");
        const thread = std.Thread.spawn(.{}, KeyMutationTestWorker.run, .{&w2}) catch |err| {
            held.lock.release();
            return err;
        };
        defer thread.join();
        defer held.lock.release();
        try std.testing.expect(testing_event.setInTime(&busy[0]));
        while (swings < busy.len - 1 and !w2.done.load(.seq_cst)) {
            var id_buf: [16]u8 = undefined;
            const next_id = try std.mem.print(&id_buf, "s{d}", .{swings + 1});
            var next: ?leased_lock.Taken = try store.lockCredential(next_id);
            defer if (next) |*n| n.lock.release();
            try testWriteCred(alloc, &store, next_id, next_id);
            try store.fileEntry(alloc, "team_a", testEntry(next_id, "team_a", null, null), true, null);
            held.lock.release();
            held = next.?;
            next = null;
            swings += 1;
            leased_lock.test_busy_event.store(&busy[swings], .seq_cst);
            if (w2.done.load(.seq_cst)) break;
            try std.testing.expect(testing_event.setInTime(&busy[swings]));
        }
    }
    try std.testing.expect(swings >= 16);
    try std.testing.expectError(error.LockBusy, w2.take());
}

test "KeyMutation.save, load, and delete honor credential pin across swing, sign-out, and cross-key pick" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const testing_event = @import("../shared/testing_event.zig");
    const alloc = std.testing.allocator;
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var store = (try LoginStore.open(true)).?;
    defer store.close();

    var rot_a = try testLogin(alloc, "tok-1-rot", "team_a", null, null);
    defer rot_a.deinit(alloc);
    var slug_a = try testLogin(alloc, "tok-1-rot", "team_a", "new-slug", null);
    defer slug_a.deinit(alloc);
    var pick_b = try testLogin(alloc, "tok-1-rot", "team_b", "b-slug", null);
    defer pick_b.deinit(alloc);
    // Same-key swing with no sibling: rejects, leaves c1 untouched, load returns null, delete keeps c2.
    try testWriteCred(alloc, &store, "c1", "tok-1");
    try store.fileEntry(alloc, "team_a", testEntry("c1", "team_a", null, null), true, null);
    try bindKey("team_a");
    {
        var m = (try testBeginKey(alloc, "team_a")).?;
        defer m.deinit();
        try testWriteCred(alloc, &store, "c2", "tok-2");
        try store.fileEntry(alloc, "team_a", testEntry("c2", "team_a", null, null), true, null);
        try std.testing.expect((try m.load(alloc)) == null);
        try std.testing.expectError(error.SessionChanged, m.save(alloc, rot_a));
        try expectEntryCred(alloc, &store, "team_a", "c2");
        try expectCredToken(alloc, &store, "c1", "tok-1");
        const deleted = try m.delete(alloc);
        try std.testing.expect(!deleted.session_deleted and !deleted.local_cleanup_failed);
        try expectEntryCred(alloc, &store, "team_a", "c2");
    }
    try expectLoadedToken(alloc, "tok-2");
    // Same-key swing while sibling team_b still names c1: preserves rotated token on c1, keeps team_a -> c2.
    try store.fileEntry(alloc, "team_a", testEntry("c1", "team_a", null, null), true, null);
    try store.fileEntry(alloc, "team_b", testEntry("c1", "team_b", null, null), false, null);
    {
        var m = (try testBeginKey(alloc, "team_a")).?;
        defer m.deinit();
        try store.fileEntry(alloc, "team_a", testEntry("c2", "team_a", null, null), true, null);
        try std.testing.expectError(error.SessionChanged, m.save(alloc, rot_a));
        try expectEntryCred(alloc, &store, "team_a", "c2");
        try expectCredToken(alloc, &store, "c1", "tok-1-rot");
    }
    // Sign-out while save waits on logins.lock after c1 -> c2 swing: does not resurrect team_a or overwrite c1.
    try testWriteCred(alloc, &store, "c1", "tok-1");
    try store.fileEntry(alloc, "team_a", testEntry("c1", "team_a", null, null), true, null);
    {
        var m = (try testBeginKey(alloc, "team_a")).?;
        defer m.deinit();
        try store.fileEntry(alloc, "team_a", testEntry("c2", "team_a", null, null), true, null);
        const Runner = struct {
            m: *KeyMutation,
            alloc: Allocator,
            session: Session,
            err: ?anyerror = null,
            fn run(self: *@This()) void {
                self.m.save(self.alloc, self.session) catch |e| {
                    self.err = e;
                };
            }
        };
        var runner: Runner = .{ .m = &m, .alloc = alloc, .session = rot_a };
        {
            var busy: std.Io.Event = .unset;
            leased_lock.test_busy_event.store(&busy, .release);
            defer leased_lock.test_busy_event.store(null, .release);
            var idx_lock = try store.lockIndex();
            const thread = std.Thread.spawn(.{}, Runner.run, .{&runner}) catch |err| {
                idx_lock.release();
                return err;
            };
            defer thread.join();
            defer idx_lock.release();
            try std.testing.expect(testing_event.setInTime(&busy));
            try testRemoveEntryUnderLock(alloc, &store, "team_a");
            _ = try store.deleteCredential(alloc, "c2");
        }
        try std.testing.expectEqual(@as(?anyerror, error.LoginCredentialNotSaved), runner.err);
        try std.testing.expect((try m.load(alloc)) == null);
    }
    var idx = try testIndex(alloc);
    defer idx.deinit(alloc);
    try std.testing.expect(!home.exists(".fx/logins/team_a.json") and !idx.contains("team_a"));
    try expectCredToken(alloc, &store, "c1", "tok-1");
    // Deleted credential file under pinned entry: save does not resurrect c1.
    try store.fileEntry(alloc, "team_a", testEntry("c1", "team_a", null, null), true, null);
    {
        var m = (try testBeginKey(alloc, "team_a")).?;
        defer m.deinit();
        _ = try store.deleteCredential(alloc, "c1");
        try std.testing.expectError(error.LoginCredentialNotSaved, m.save(alloc, rot_a));
        try std.testing.expect((try store.readCredential(alloc, "c1")) == null);
    }
    // Mid-save window on same-key slug update: swing and delete caught by fileEntryPinned.
    for ([_]?[]const u8{ "c2", null }) |new_cred| {
        try testWriteCred(alloc, &store, "c1", "tok-1");
        try store.fileEntry(alloc, "team_a", testEntry("c1", "team_a", null, null), true, null);
        var m = (try testBeginKey(alloc, "team_a")).?;
        defer m.deinit();
        var hook: KeyMutationTestSaveHook = .{ .alloc = alloc, .key = "team_a", .new_cred = new_cred };
        m.store.durable_ops = .{ .ctx = &hook, .sync_file = KeyMutationTestSaveHook.syncFile };
        const expected: anyerror = if (new_cred != null) error.SessionChanged else error.LoginCredentialNotSaved;
        try std.testing.expectError(expected, m.save(alloc, slug_a));
        try std.testing.expect(hook.fired);
        if (new_cred) |cred| try expectEntryCred(alloc, &store, "team_a", cred) else try std.testing.expect(!home.exists(".fx/logins/team_a.json"));
    }
    // Cross-key pick after swing/unfile/mid-save swing: never resurrects team_b, deletes c2's "_", or calls bindKey.
    _ = try store.unfileLogin(alloc, "team_b", "c1");
    for ([_]u8{ 0, 1, 2 }) |mode| {
        try testWriteCred(alloc, &store, "c1", "tok-1");
        const start_key: []const u8 = if (mode == 0) "team_a" else login_store.no_team;
        try store.fileEntry(alloc, start_key, testEntry("c1", if (mode == 0) "team_a" else null, null, null), true, null);
        try bindKey(start_key);
        var m = (try testBeginKey(alloc, start_key)).?;
        defer m.deinit();
        var hook: KeyMutationTestSaveHook = .{ .alloc = alloc, .key = login_store.no_team, .new_cred = "c2" };
        if (mode == 0) {
            _ = try store.unfileLogin(alloc, "team_a", "c1");
            try std.testing.expectError(error.LoginCredentialNotSaved, m.save(alloc, pick_b));
        } else {
            if (mode == 1) {
                try testWriteCred(alloc, &store, "c2", "tok-2");
                try store.fileEntry(alloc, login_store.no_team, testEntry("c2", null, null, null), true, null);
            } else m.store.durable_ops = .{ .ctx = &hook, .sync_file = KeyMutationTestSaveHook.syncFile };
            try std.testing.expectError(error.SessionChanged, m.save(alloc, pick_b));
            if (mode == 2) try std.testing.expect(hook.fired);
            try expectEntryCred(alloc, &store, login_store.no_team, "c2");
        }
        try std.testing.expect(!home.exists(".fx/logins/team_b.json"));
        try expectBoundKey(start_key);
    }
}

test "KeyMutation preserves legacy auth.json and Keychain logins across renewal and _auth races" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const old_cred = login_store.old_record_credential;
    var ren_old = try testLogin(alloc, "old-rot", "team-id", null, null);
    defer ren_old.deinit(alloc);
    var ren_b1 = try testLogin(alloc, "b-rot-1", "team_b", null, null);
    defer ren_b1.deinit(alloc);
    var ren_b2 = try testLogin(alloc, "b-rot-2", "team_b", null, null);
    defer ren_b2.deinit(alloc);

    // Pure legacy auth.json without logins/: renew in place and delete without creating logins.json.
    {
        var home = try StoreTestHome.init(alloc);
        defer home.deinit(alloc);
        home.install();
        try home.tmp.dir.createDirPath(std.testing.io, profile_paths.rootName());
        var fx_dir = try home.tmp.dir.openDir(std.testing.io, profile_paths.rootName(), .{});
        defer fx_dir.close(std.testing.io);
        try writeTestAuthFile(fx_dir, test_session_json);
        var m = (try beginExistingMutation(alloc)).?;
        defer m.deinit();
        try std.testing.expect(m == .old_record);
        try m.save(alloc, ren_old);
        try std.testing.expect(!home.exists(".fx/" ++ login_index_file_name));
        try expectLoadedToken(alloc, "old-rot");
        try std.testing.expect((try m.delete(alloc)).session_deleted and !home.exists(".fx/" ++ auth_file_name));
    }

    // Legacy auth.json + team_b -> _auth: auth.lock races, save after swing, and deleted-record guard.
    {
        var home = try StoreTestHome.init(alloc);
        defer home.deinit(alloc);
        home.install();
        var store = (try LoginStore.open(true)).?;
        defer store.close();
        try writeTestAuthFile(store.fx_dir.dir, test_session_json);
        const Ctx = struct { a: Allocator, s: *LoginStore, mode: u8 };
        for ([_]u8{ 0, 1, 2 }) |mode| {
            try store.fileEntry(alloc, "team_b", testEntry(old_cred, "team_b", null, "user_old"), true, null);
            const res = try testBeginWhileHeld(alloc, "team_b", .{ .old = (try lockOldRecord()).? }, Ctx{ .a = alloc, .s = &store, .mode = mode }, struct {
                fn f(_: *KeyMutationTestHold, c: Ctx) !void {
                    if (c.mode == 0) {
                        try c.s.fileEntry(c.a, "team_b", testEntry(old_cred, "team_b", null, "user_new"), true, null);
                    } else if (c.mode == 1) {
                        try testWriteCred(c.a, c.s, "c2", "tok-2");
                        try c.s.fileEntry(c.a, "team_b", testEntry("c2", "team_b", null, null), true, null);
                    } else _ = try c.s.unfileLogin(c.a, "team_b", old_cred);
                }
            }.f);
            if (mode == 2) try std.testing.expect(res == null) else {
                var got = res.?;
                defer got.deinit();
                try std.testing.expect(if (mode == 0) got.hold == .old_record else got.hold == .credential);
                try std.testing.expectEqualStrings(if (mode == 0) "user_new" else "c2", if (mode == 0) got.old_record_account.?.slice() else got.credential.slice());
            }
        }
        try store.fileEntry(alloc, "team_b", testEntry(old_cred, "team_b", null, null), true, null);
        var m = (try testBeginKey(alloc, "team_b")).?;
        defer m.deinit();
        try store.fileEntry(alloc, "team_b", testEntry("c2", "team_b", null, null), true, null);
        try std.testing.expectError(error.SessionChanged, m.save(alloc, ren_b2));
        try expectEntryCred(alloc, &store, "team_b", "c2");
        try expectCredToken(alloc, &store, old_cred, "b-rot-2");
        try std.testing.expect(!(try m.delete(alloc)).session_deleted and home.exists(".fx/" ++ auth_file_name));
        try store.fx_dir.dir.deleteFile(std.testing.io, auth_file_name);
        try std.testing.expectError(error.LoginCredentialNotSaved, m.save(alloc, ren_b2));
        try std.testing.expect(!home.exists(".fx/" ++ auth_file_name));
    }

    // FakeOAuthKeychain: _auth + team_b renewal and _auth -> c2 swing.
    {
        var home = try StoreTestHome.init(alloc);
        defer home.deinit(alloc);
        home.install();
        var keychain: FakeOAuthKeychain = .{ .alloc = alloc, .value = try alloc.dupe(u8, test_session_json) };
        defer keychain.deinit();
        keychain.install();
        defer FakeOAuthKeychain.uninstall();
        var store = (try LoginStore.open(true)).?;
        defer store.close();
        try store.fileEntry(alloc, "team_b", testEntry(old_cred, "team_b", null, null), true, null);
        var m = (try testBeginKey(alloc, "team_b")).?;
        defer m.deinit();
        try m.save(alloc, ren_b1);
        try expectCredToken(alloc, &store, old_cred, "b-rot-1");
        try testWriteCred(alloc, &store, "c2", "tok-2");
        try store.fileEntry(alloc, "team_b", testEntry("c2", "team_b", null, null), true, null);
        try std.testing.expect((try m.load(alloc)) == null);
        try std.testing.expectError(error.SessionChanged, m.save(alloc, ren_b2));
        try expectEntryCred(alloc, &store, "team_b", "c2");
        try expectCredToken(alloc, &store, old_cred, "b-rot-2");
        try std.testing.expect(!(try m.delete(alloc)).session_deleted and keychain.value != null);
    }
}

test "fuzz KeyMutation pin invariants across fixed-seed state-machine steps" {
    const alloc = std.testing.allocator;
    const keys = [_][]const u8{ login_store.no_team, "team_a", "team_b" };
    const old_cred = login_store.old_record_credential;
    const Slot = struct { m: KeyMutation, cid: u16 };
    const helpers = struct {
        fn keyIdx(key: []const u8) usize {
            for (keys, 0..) |k, i| if (std.mem.eql(u8, k, key)) return i;
            unreachable;
        }
        fn slotHolds(items: *const [3]?Slot, cid: u16) bool {
            for (items) |*s| if (s.*) |open| if (open.cid == cid) return true;
            return false;
        }
        fn modelHas(items: [3]?u16, cid: u16) bool {
            for (items) |mc| if (mc != null and mc.? == cid) return true;
            return false;
        }
        fn credName(buf: *[16]u8, cid: u16) ![]const u8 {
            if (cid == 0) return old_cred;
            return try std.mem.print(buf, "c{d}", .{cid});
        }
    };
    var home = try StoreTestHome.init(alloc);
    defer home.deinit(alloc);
    home.install();
    var store = (try LoginStore.open(true)).?;
    defer store.close();
    try bindKey("team_a");
    var slots: [3]?Slot = .{ null, null, null };
    defer for (&slots) |*s| if (s.*) |*open| open.m.deinit();
    var model: [3]?u16 = .{ null, null, null };
    var cred_exists: [128]bool = @splat(false);
    var next_cred: u16 = 1;
    var prng: std.Random.DefaultPrng = .init(0x4b4d_5049_4e5f_0001);
    const rng = prng.random();
    for (0..180) |step| {
        const ki = rng.uintLessThan(usize, keys.len);
        const si = rng.uintLessThan(usize, slots.len);
        const op = rng.uintLessThan(u8, 6);
        var id_buf: [16]u8 = undefined;
        var tok_buf: [24]u8 = undefined;
        const tok = try std.mem.print(&tok_buf, "t{d}", .{step});
        if (op == 0 and next_cred < cred_exists.len) {
            const cid = next_cred;
            next_cred += 1;
            const name = try helpers.credName(&id_buf, cid);
            try testWriteCred(alloc, &store, name, tok);
            try store.fileEntry(alloc, keys[ki], testEntry(name, if (ki == 0) null else keys[ki], null, null), true, null);
            cred_exists[cid] = true;
            model[ki] = cid;
        } else if (op == 1 and !helpers.slotHolds(&slots, 0)) {
            if (!cred_exists[0]) try writeTestAuthFile(store.fx_dir.dir, test_session_json);
            cred_exists[0] = true;
            try store.fileEntry(alloc, keys[ki], testEntry(old_cred, if (ki == 0) null else keys[ki], null, null), true, null);
            model[ki] = 0;
        } else if (op == 2) {
            if (slots[si]) |*open| open.m.deinit();
            slots[si] = null;
            if (model[ki]) |cid| {
                if (!helpers.slotHolds(&slots, cid)) {
                    var m = (try testBeginKey(alloc, keys[ki])).?;
                    errdefer m.deinit();
                    try std.testing.expectEqualStrings(try helpers.credName(&id_buf, cid), m.credential.slice());
                    slots[si] = .{ .m = m, .cid = cid };
                }
            } else try std.testing.expect((try testBeginKey(alloc, keys[ki])) == null);
        } else if (op >= 3) if (slots[si]) |*open| {
            const mki = helpers.keyIdx(open.m.key.slice());
            const pinned = model[mki] != null and model[mki].? == open.cid;
            if (op == 3) {
                var loaded = try open.m.load(alloc);
                defer if (loaded) |*l| l.deinit(alloc);
                try std.testing.expectEqual(pinned and cred_exists[open.cid], loaded != null);
            } else if (op == 4) {
                var before: login_store.KeyBuffer = .{};
                try std.testing.expect(boundKey(&before));
                var sess = try testLogin(alloc, tok, if (ki == 0) null else keys[ki], if (ki != 0 and rng.boolean()) "alt" else null, null);
                defer sess.deinit(alloc);
                if (model[mki] == null or (pinned and !cred_exists[open.cid])) {
                    try std.testing.expectError(error.LoginCredentialNotSaved, open.m.save(alloc, sess));
                    try expectBoundKey(before.slice());
                } else if (!pinned) {
                    const err: anyerror = if ((open.cid == 0 or helpers.modelHas(model, open.cid)) and !cred_exists[open.cid]) error.LoginCredentialNotSaved else error.SessionChanged;
                    try std.testing.expectError(err, open.m.save(alloc, sess));
                    try expectBoundKey(before.slice());
                } else {
                    try open.m.save(alloc, sess);
                    model[ki] = open.cid;
                    if (ki != mki and mki == 0) model[0] = null;
                }
            } else {
                try std.testing.expectEqual(pinned, (try open.m.delete(alloc)).session_deleted);
                if (pinned) {
                    for (&model) |*mc| if (mc.* != null and mc.*.? == open.cid) {
                        mc.* = null;
                    };
                    cred_exists[open.cid] = false;
                }
                open.m.deinit();
                slots[si] = null;
            }
        };
        var idx = try store.readIndex(alloc);
        defer idx.deinit(alloc);
        for (keys, 0..) |k, i| {
            try std.testing.expectEqual(model[i] != null, idx.contains(k));
            if (model[i]) |cid| try expectEntryCred(alloc, &store, k, try helpers.credName(&id_buf, cid)) else try std.testing.expect((try store.readEntry(alloc, k)) == null);
        }
    }
}
