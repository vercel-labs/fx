const std = @import("std");
const text_utils = @import("../shared/text_utils.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const host_contract = @import("../hosts/host.zig");
const host_target = @import("../hosts/target.zig");
const native_keychain = @import("../hosts/native_keychain.zig");
const io_mod = @import("../shared/io.zig");
const leased_lock = @import("../shared/leased_lock.zig");
const oauth_transport = @import("oauth_transport.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const js_host_auth = @import("js_host_auth.zig");
const save_gate = @import("save_gate.zig");
const secret = @import("secret.zig");
const session_presence = @import("session_presence.zig");
const sign_in_trace = @import("sign_in_trace.zig");
const types = @import("../shared/types.zig");
const url_authority = @import("../shared/url_authority.zig");

const Allocator = std.mem.Allocator;

pub const issuer = "https://vercel.com";
pub const client_id_env = "FX_OAUTH_CLIENT_ID";
pub const default_client_id = "cl_zzh5hiOZbwJ9bfqEcYqPIJv3TaPaEYL0";
const e2e_issuer_url_env = "FX_TEST_OAUTH_ISSUER_URL";
pub const auth_file_name = profile_paths.auth_file_name;
/// Keeps the Vercel team of the last fx login that fx retired, so a later
/// sign-in in any fx process starts on the person's team. It holds the team's
/// id and slug only, never a token.
pub const kept_team_file_name = "vercel-team.json";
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

pub fn selectStoresInKeychain(os_tag: std.Target.Os.Tag, disable_switch: ?[]const u8) bool {
    return selectStorageBackend(os_tag, disable_switch) == .macos_keychain;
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

/// Tests only: the next this many saves to the profile file fail before they
/// write anything, as on a full disk, and each counts it down.
pub var test_failing_saves: if (builtin.is_test) usize else void =
    if (builtin.is_test) 0 else {};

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

pub fn presence() host_contract.SecretStorePresence {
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

pub fn requireSignInStorage() error{CredentialStorageUnavailable}!void {
    if (comptime host_target.is_wasm) return;
    const file_exists = try session_presence.requireWritableProfileFile(auth_file_name, mutation_lock_file_name);
    try requireSignInDestination(storageBackend(), file_exists, keychainBackend());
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

    pub fn deinit(self: *Session, alloc: Allocator) void {
        alloc.free(self.issuer);
        alloc.free(self.client_id);
        secret.zeroAndFree(alloc, self.access_token);
        secret.zeroAndFree(alloc, self.refresh_token);
        alloc.free(self.scope);
        alloc.free(self.token_type);
        if (self.team_slug) |value| alloc.free(value);
        if (self.team_id) |value| alloc.free(value);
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

pub const Mutation = if (host_target.is_wasm) HostMutation else NativeMutation;

const NativeMutation = struct {
    fx_dir: io_mod.VerifiedDir,
    lock: io_mod.TimedAdvisoryLock,
    /// The lease's last stamp, on the awake clock (`mutation_lock_wait_ms`).
    stamp_ms: i64,
    backend: StorageBackend,
    keychain: KeychainBackend,
    authority: Authority = .unresolved,

    pub fn requireWritable(self: *Mutation) error{CredentialStorageUnavailable}!void {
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

    pub fn deinit(self: *Mutation) void {
        debug_trace.logf("auth", "fx login lock released stamp={d} at={d}", .{ self.stamp_ms, io_mod.awakeMilliTimestamp() });
        self.lock.release();
        self.fx_dir.close();
        self.* = undefined;
    }

    pub fn load(self: *Mutation, alloc: Allocator) !?Session {
        if (self.backend == .profile_file) {
            self.authority = .profile_file;
            return loadFromDir(alloc, &self.fx_dir.dir);
        }
        return self.loadKeychainResolved(alloc);
    }

    pub fn save(self: *Mutation, alloc: Allocator, session: Session) !void {
        if (self.backend == .macos_keychain) {
            return self.saveKeychainResolved(alloc, session);
        }
        self.authority = .profile_file;
        return self.saveFile(alloc, session);
    }

    fn saveFile(self: *Mutation, alloc: Allocator, session: Session) !void {
        if (comptime builtin.is_test) {
            if (test_failing_saves > 0) {
                test_failing_saves -= 1;
                return error.NoSpaceLeft;
            }
        }
        const text = try stringify(alloc, session);
        defer secret.zeroAndFree(alloc, text);
        try io_mod.durableReplaceVerified(alloc, &self.fx_dir, auth_file_name, text);
    }

    /// Keeps the team of a login fx is about to retire, so a later sign-in
    /// starts on it. A login without a team to keep (`hasKeepableTeam`) is
    /// refused; forget the kept team for it instead.
    pub fn keepTeam(self: *Mutation, alloc: Allocator, team_id: ?[]const u8, team_slug: ?[]const u8) !void {
        const text = (try stringifyKeptTeam(alloc, team_id, team_slug)) orelse return error.NoKeepableTeam;
        defer alloc.free(text);
        try io_mod.durableReplaceVerified(alloc, &self.fx_dir, kept_team_file_name, text);
    }

    /// Forgets the kept team, as a sign-out does. True when there was one.
    pub fn forgetTeam(self: *Mutation) !bool {
        self.fx_dir.dir.deleteFile(io_mod.getIo(), kept_team_file_name) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        return true;
    }

    pub fn delete(self: *Mutation, alloc: Allocator) !DeleteResult {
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

    fn loadKeychainResolved(self: *Mutation, alloc: Allocator) !?Session {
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

    fn saveKeychainResolved(self: *Mutation, alloc: Allocator, session: Session) !void {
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

    fn publishAndCleanup(self: *Mutation, alloc: Allocator, session: Session) !bool {
        publishAndVerifyKeychain(alloc, self.stamped(), session) catch |err| {
            debug_trace.logf("auth", "session migration deferred step=publish err={s}", .{@errorName(err)});
            return false;
        };

        const outcome = deleteAuthFile(&self.fx_dir.dir, .{}) catch |err| {
            const stat = self.fx_dir.dir.statFile(io_mod.getIo(), auth_file_name, .{}) catch |stat_err| switch (stat_err) {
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

pub fn load(alloc: Allocator) !?Session {
    if (comptime host_target.is_wasm) return loadFromHost(alloc, js_host_auth.oauth_session_store);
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

/// Saves a sign-in's new login when `gate` lets it, under the fx login lock,
/// and returns `error.Cancelled` when it does not.
pub fn saveNewSessionGated(alloc: Allocator, session: Session, gate: save_gate.SaveGate) !void {
    if (comptime host_target.is_wasm) {
        var mutation = HostMutation.init(js_host_auth.oauth_session_store);
        defer mutation.deinit();
        try mutation.captureRevision(alloc);
        if (!gate.enter()) return error.Cancelled;
        return mutation.save(alloc, session);
    }
    var mutation = try beginMutation();
    defer mutation.deinit();
    if (!gate.enter()) return error.Cancelled;
    try mutation.save(alloc, session);
}

pub fn beginExistingMutation() !?Mutation {
    if (comptime host_target.is_wasm) {
        return @as(?Mutation, HostMutation.init(js_host_auth.oauth_session_store));
    }
    if (storageBackend() == .macos_keychain) {
        return @as(?Mutation, beginMutation() catch |err| return session_presence.storageError(auth_file_name, err));
    }
    return beginExistingNativeMutation() catch |err| return session_presence.storageError(auth_file_name, err);
}

fn beginExistingNativeMutation() !?Mutation {
    const fx_dir = (try openExistingNativeFxDir()) orelse return null;
    return @as(?Mutation, try lockMutation(fx_dir));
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

fn beginMutation() !Mutation {
    const home = io_mod.homeDir() orelse return error.HomeNotSet;
    var home_dir = io_mod.VerifiedDir{
        .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }),
    };
    defer home_dir.close();

    const fx_dir = try io_mod.openOrCreateVerifiedPrivateDir(&home_dir, profile_paths.rootName());
    return lockMutation(fx_dir);
}

fn lockMutation(open_fx_dir: io_mod.VerifiedDir) !Mutation {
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
) !Mutation {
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
) !Mutation {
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
    var dir = try home_dir.dir.openDir(io_mod.getIo(), profile_paths.rootName(), .{
        .iterate = true,
        .follow_symlinks = false,
    });
    errdefer dir.close(io_mod.getIo());

    const initial_stat = try dir.stat(io_mod.getIo());
    if (initial_stat.kind != .directory) return error.DurablePathUnsafe;
    if (initial_stat.permissions.toMode() & 0o200 == 0) {
        return error.PrivateStatePermissionsUnsupported;
    }
    dir.setPermissions(io_mod.getIo(), std.Io.File.Permissions.fromMode(0o700)) catch {
        return error.PrivateStatePermissionsUnsupported;
    };
    const stat = try dir.stat(io_mod.getIo());
    if (stat.kind != .directory) return error.DurablePathUnsafe;
    if (stat.permissions.toMode() & 0o777 != 0o700) {
        return error.PrivateStatePermissionsUnsupported;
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

pub fn parse(alloc: Allocator, bytes: []const u8) !Session {
    var wiping: secret.Wiping = .init(alloc);
    var parsed = try std.json.parseFromSlice(std.json.Value, wiping.allocator(), bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidAuthSession;
    const object = parsed.value.object;
    const version = object.get("version") orelse return error.InvalidAuthSession;
    if (version != .integer or version.integer != schema_version) return error.InvalidAuthSession;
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
    };
}

/// A team read back from `kept_team_file_name`: each value is a valid team
/// name (`types.validGatewayTeam`), and at least one is set.
pub const KeptTeam = struct {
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
    if (comptime host_target.is_wasm) return null;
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

    var current = (try session_presence.openCurrent(fx_dir, kept_team_file_name)) orelse return null;
    defer current.file.close(io_mod.getIo());
    const stat = current.stat;
    if (stat.kind != .file or stat.nlink != 1 or stat.permissions.toMode() & 0o077 != 0) return error.InsecureKeptTeamFile;
    const bytes = try io_mod.readFileToEnd(alloc, &current.file, max_kept_team_file_bytes);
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

pub fn stringify(alloc: Allocator, session: Session) ![]u8 {
    var wiping: secret.Wiping = .init(alloc);
    var out: std.Io.Writer.Allocating = .init(wiping.allocator());
    errdefer out.deinit();
    const writer = &out.writer;
    try writer.writeAll("{\"version\":1");
    try writeField(writer, "issuer", session.issuer);
    try writeField(writer, "client_id", session.client_id);
    try writeField(writer, "access_token", session.access_token);
    try writeField(writer, "refresh_token", session.refresh_token);
    try writer.print(",\"expires_at_ms\":{d}", .{session.expires_at_ms});
    try writeField(writer, "scope", session.scope);
    try writeField(writer, "token_type", session.token_type);
    if (session.team_slug) |value| try writeField(writer, "team_slug", value);
    if (session.team_id) |value| try writeField(writer, "team_id", value);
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
/// fx can call it from two threads at once, such as a launch read beside a
/// request's own read, so the counters are atomic and the callbacks read and
/// change `value` and the failure fields under `lock`. A test sets those
/// fields before the loads it starts, or while a load waits for `release`,
/// which orders the write before the load goes on (FXC-4472).
pub const FakeOAuthKeychain = struct {
    alloc: Allocator,
    value: ?[]u8 = null,
    load_calls: std.atomic.Value(usize) = .init(0),
    store_calls: std.atomic.Value(usize) = .init(0),
    delete_calls: std.atomic.Value(usize) = .init(0),
    /// The loads that waited for `release`.
    held_loads: std.atomic.Value(usize) = .init(0),
    lock: std.Io.Mutex = .init,
    fail_store: bool = false,
    fail_delete: bool = false,
    unavailable: bool = false,
    /// The error each load gives, as from an item the Keychain holds but
    /// does not hand over.
    fail_load: ?native_keychain.Error = null,
    /// Each load waits for `release`, as a slow Keychain helper does, for
    /// `hold_limit_ms` at most. Atomic: a test turns it off while a load
    /// that read it on another thread still waits. A load reads it before
    /// it sets `load_started`, so a test that waited for that and then turns
    /// it off changes only the loads after it.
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

    pub fn loadCalls(self: *const FakeOAuthKeychain) usize {
        return self.load_calls.load(.acquire);
    }

    pub fn storeCalls(self: *const FakeOAuthKeychain) usize {
        return self.store_calls.load(.acquire);
    }

    pub fn deleteCalls(self: *const FakeOAuthKeychain) usize {
        return self.delete_calls.load(.acquire);
    }

    pub fn heldLoads(self: *const FakeOAuthKeychain) usize {
        return self.held_loads.load(.acquire);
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
        self.* = undefined;
    }

    /// Puts this Keychain in place of the macOS Keychain for every fx login
    /// read and write until `uninstall`; `self` must stay in place until then.
    pub fn install(self: *FakeOAuthKeychain) void {
        comptime std.debug.assert(builtin.is_test);
        test_keychain = self.backend();
    }

    pub fn uninstall() void {
        test_keychain = null;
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
        self.lock.lockUncancelable(io_mod.getIo());
        defer self.lock.unlock(io_mod.getIo());
        if (self.unavailable) return .unavailable;
        return if (self.value != null) .present else .missing;
    }

    fn loadCallback(raw: ?*anyopaque, alloc: Allocator) KeychainError!?[]u8 {
        const self: *FakeOAuthKeychain = @ptrCast(@alignCast(raw.?));
        _ = self.load_calls.fetchAdd(1, .acq_rel);
        // Whether this load holds is decided before a test can see that it
        // started, so a test that then turns holds off cannot change it.
        const holds = self.hold_loads.load(.acquire);
        if (holds) _ = self.held_loads.fetchAdd(1, .acq_rel);
        self.load_started.set(io_mod.getIo());
        if (holds) self.released.waitTimeout(io_mod.getIo(), holdTimeout()) catch {
            self.timed_out.store(true, .release);
        };
        self.lock.lockUncancelable(io_mod.getIo());
        defer self.lock.unlock(io_mod.getIo());
        if (self.fail_load) |err| return err;
        const value = self.value orelse return null;
        return try alloc.dupe(u8, value);
    }

    fn storeCallback(raw: ?*anyopaque, value: []const u8) KeychainError!void {
        const self: *FakeOAuthKeychain = @ptrCast(@alignCast(raw.?));
        _ = self.store_calls.fetchAdd(1, .acq_rel);
        self.lock.lockUncancelable(io_mod.getIo());
        defer self.lock.unlock(io_mod.getIo());
        if (self.fail_store) return error.KeychainWriteFailed;
        const replacement = try self.alloc.dupe(u8, value);
        if (self.value) |previous| secret.zeroAndFree(self.alloc, previous);
        self.value = replacement;
    }

    fn deleteCallback(raw: ?*anyopaque, _: Allocator) KeychainError!bool {
        const self: *FakeOAuthKeychain = @ptrCast(@alignCast(raw.?));
        _ = self.delete_calls.fetchAdd(1, .acq_rel);
        self.lock.lockUncancelable(io_mod.getIo());
        defer self.lock.unlock(io_mod.getIo());
        if (self.fail_delete) return error.KeychainDeleteFailed;
        const previous = self.value orelse return false;
        secret.zeroAndFree(self.alloc, previous);
        self.value = null;
        return true;
    }
};

test "a fake Keychain counts every load when two threads load at once" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var fake = FakeOAuthKeychain{ .alloc = std.testing.allocator };
    defer fake.deinit();
    const loads_per_thread = 20_000;
    const Loader = struct {
        fn run(keychain: *FakeOAuthKeychain) void {
            for (0..loads_per_thread) |_| {
                const loaded = FakeOAuthKeychain.loadCallback(keychain, std.testing.allocator) catch unreachable;
                std.debug.assert(loaded == null);
            }
        }
    };
    // A launch read and a request's own read can reach the Keychain at once
    // (FXC-4472).
    const other = try std.Thread.spawn(.{}, Loader.run, .{&fake});
    Loader.run(&fake);
    other.join();
    try std.testing.expectEqual(@as(usize, 2 * loads_per_thread), fake.loadCalls());
}

test "a fake Keychain load that started holding still holds when the test then turns holds off" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fake = FakeOAuthKeychain{
        .alloc = alloc,
        .value = try alloc.dupe(u8, test_keychain_login_json),
        .hold_loads = .init(true),
    };
    defer fake.deinit();
    const Loader = struct {
        fn run(keychain: *FakeOAuthKeychain, loaded: *?[]u8) void {
            loaded.* = FakeOAuthKeychain.loadCallback(keychain, std.testing.allocator) catch null;
        }
    };
    var loaded: ?[]u8 = null;
    const thread = try std.Thread.spawn(.{}, Loader.run, .{ &fake, &loaded });
    try fake.awaitLoadStarted();
    // Turning holds off is for the loads after this one: the load that
    // started already decided to hold (FXC-4472).
    fake.hold_loads.store(false, .release);
    fake.release();
    thread.join();
    defer if (loaded) |value| secret.zeroAndFree(alloc, value);
    try std.testing.expectEqual(@as(usize, 1), fake.heldLoads());
    try std.testing.expectEqual(@as(usize, 1), fake.loadCalls());
    try std.testing.expect(!fake.timed_out.load(.acquire));
    try std.testing.expectEqualStrings(test_keychain_login_json, loaded.?);
}

fn writeTestAuthFile(dir: std.Io.Dir, contents: []const u8) !void {
    var file = try dir.createFile(std.testing.io, auth_file_name, .{
        .truncate = true,
        .permissions = std.Io.File.Permissions.fromMode(0o600),
    });
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, contents);
}

fn testKeychainMutation(dir: std.Io.Dir, keychain: KeychainBackend) !Mutation {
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
    try std.testing.expectEqual(@as(usize, 1), fake.storeCalls());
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
    try std.testing.expectEqual(@as(usize, 0), fake.storeCalls());
    _ = try tmp.dir.statFile(std.testing.io, auth_file_name, .{});
    holder.deinit();

    var free = (try loadKeychainProfile(alloc, .{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) }, fake.backend())).?;
    defer free.deinit(alloc);
    try std.testing.expectEqualStrings("access", free.access_token);
    try std.testing.expectEqual(@as(usize, 1), fake.storeCalls());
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
    try std.testing.expectEqual(@as(usize, 0), fake.storeCalls());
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
    try std.testing.expectEqual(@as(usize, 2), fake.storeCalls());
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
    try std.testing.expectEqual(@as(usize, 1), fake.deleteCalls());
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
    sign_in_trace.reset();
    defer sign_in_trace.reset();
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
