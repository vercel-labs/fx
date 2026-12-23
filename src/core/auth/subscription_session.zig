//! A subscription provider's OAuth session, stored as one private file in the
//! fx profile directory and changed only under an advisory lock.

const std = @import("std");
const builtin = @import("builtin");
const text_utils = @import("../shared/text_utils.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const host_target = @import("../hosts/target.zig");
const host = @import("../hosts/host.zig");
const io_mod = @import("../shared/io.zig");
const leased_lock = @import("../shared/leased_lock.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const types = @import("../shared/types.zig");
const oauth_transport = @import("oauth_transport.zig");
const save_gate = @import("save_gate.zig");
const secret = @import("secret.zig");
const session_presence = @import("session_presence.zig");

const Allocator = std.mem.Allocator;
const schema_version: i64 = 1;
const max_auth_file_bytes: usize = 64 * 1024;
const expiry_skew_ms: i64 = 60 * 1000;
/// The lock is leased (`leased_lock`): its holder stamps it before each
/// request to the provider, and each ends within the transport's
/// `default_request_timeout_ms`. A waiting fx gives up
/// `leased_lock.slack_ms` after that, so it waits for another refreshing the
/// session however slowly the provider answers, and one frozen holding the
/// lock (ctrl+z) costs it 17 s.
const mutation_lock_wait_ms: i64 = oauth_transport.default_request_timeout_ms + leased_lock.slack_ms;

const Spec = struct {
    auth_file_name: []const u8,
    mutation_lock_file_name: []const u8,
    /// Provider name that starts each debug trace line.
    trace_label: []const u8,
};

pub const DeleteOutcome = enum {
    deleted,
    missing,
    deleted_not_durable,
};

pub fn refreshDeadlineMs(expires_at_ms: i64) i64 {
    return @max(expires_at_ms -| expiry_skew_ms, 0);
}

/// `invalid_session` and `unavailable` are error literals such as
/// `error.InvalidGrokAuthSession`. Each keeps its own one-error type, so every
/// function returns only the provider errors that can actually reach it.
pub fn Store(comptime spec: Spec, comptime invalid_session: anytype, comptime unavailable: anytype) type {
    return struct {
        pub const Session = struct {
            access_token: []u8,
            refresh_token: []u8,
            expires_at_ms: i64,
            account_id: []u8,

            pub fn deinit(self: *Session, alloc: Allocator) void {
                secret.zeroAndFree(alloc, self.access_token);
                secret.zeroAndFree(alloc, self.refresh_token);
                alloc.free(self.account_id);
                self.* = undefined;
            }

            pub fn expired(self: Session, now_ms: i64) bool {
                return refreshDeadlineMs(self.expires_at_ms) <= now_ms;
            }
        };

        pub const Mutation = struct {
            fx_dir: io_mod.VerifiedDir,
            lock: io_mod.TimedAdvisoryLock,
            /// The lease's last stamp, on the awake clock (`mutation_lock_wait_ms`).
            stamp_ms: i64,

            pub fn requireWritable(self: *Mutation) error{CredentialStorageUnavailable}!void {
                _ = try session_presence.requireWritableInDir(self.fx_dir.dir, spec.auth_file_name);
            }

            /// Stamps the lease again, before a request to the provider: the
            /// request has its whole budget from a fresh stamp.
            pub fn restamp(self: *Mutation) void {
                self.stamp_ms = leased_lock.restamp(self.lock.file, "auth", spec.trace_label ++ " login");
            }

            pub fn deinit(self: *Mutation) void {
                debug_trace.logf("auth", spec.trace_label ++ " login lock released stamp={d} at={d}", .{ self.stamp_ms, io_mod.awakeMilliTimestamp() });
                self.lock.release();
                self.fx_dir.close();
                self.* = undefined;
            }

            pub fn load(self: *Mutation, alloc: Allocator) !?Session {
                return loadFromDir(alloc, &self.fx_dir.dir);
            }

            /// Tests only: the next this many saves fail before they write
            /// anything, as on a full disk, and each counts it down.
            pub var test_failing_saves: if (builtin.is_test) usize else void =
                if (builtin.is_test) 0 else {};

            pub fn save(self: *Mutation, alloc: Allocator, session: Session) !void {
                if (comptime builtin.is_test) {
                    if (test_failing_saves > 0) {
                        test_failing_saves -= 1;
                        return error.NoSpaceLeft;
                    }
                }
                const text = try stringify(alloc, session);
                defer secret.zeroAndFree(alloc, text);
                try validateSerialized(alloc, text);
                try io_mod.durableReplaceVerified(alloc, &self.fx_dir, spec.auth_file_name, text);
            }

            pub fn delete(self: *Mutation) !DeleteOutcome {
                self.fx_dir.dir.deleteFile(io_mod.getIo(), spec.auth_file_name) catch |err| switch (err) {
                    error.FileNotFound => return .missing,
                    else => return err,
                };
                const durable: io_mod.DurableOps = .{};
                durable.sync_dir(durable.ctx, self.fx_dir.dir) catch return .deleted_not_durable;
                return .deleted;
            }
        };

        pub fn presence() host.SecretStorePresence {
            return session_presence.profileFile(spec.auth_file_name, max_auth_file_bytes);
        }

        pub fn requireSignInStorage() error{CredentialStorageUnavailable}!void {
            _ = try session_presence.requireWritableProfileFile(spec.auth_file_name, spec.mutation_lock_file_name);
        }

        pub fn load(alloc: Allocator) !?Session {
            if (comptime host_target.is_wasm) return null;
            const home = io_mod.homeDir() orelse return null;
            var home_dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }) catch |err| {
                debug_trace.logf("auth", spec.trace_label ++ " session load failed step=open_home err={t}", .{err});
                if (err == error.FileNotFound) return null;
                return session_presence.storageError(spec.auth_file_name, err);
            };
            defer home_dir.close(io_mod.getIo());

            var fx_dir = home_dir.openDir(io_mod.getIo(), profile_paths.rootName(), .{
                .iterate = true,
                .follow_symlinks = false,
            }) catch |err| {
                if (err != error.FileNotFound) {
                    debug_trace.logf("auth", spec.trace_label ++ " session load failed step=open_profile err={t}", .{err});
                }
                if (err == error.FileNotFound) return null;
                return session_presence.storageError(spec.auth_file_name, err);
            };
            defer fx_dir.close(io_mod.getIo());
            return loadFromDir(alloc, &fx_dir);
        }

        fn loadFromDir(alloc: Allocator, fx_dir: *std.Io.Dir) !?Session {
            var current = (session_presence.openCurrent(fx_dir.*, spec.auth_file_name) catch |err| {
                debug_trace.logf("auth", spec.trace_label ++ " session load failed step=open_file err={t}", .{err});
                return session_presence.storageError(spec.auth_file_name, err);
            }) orelse return null;
            defer current.file.close(io_mod.getIo());
            var file = current.file;

            const stat = current.stat;
            if (stat.kind != .file or stat.nlink != 1 or stat.permissions.toMode() & 0o077 != 0) {
                debug_trace.logf("auth", spec.trace_label ++ " session load failed step=permissions err=InsecureAuthFile", .{});
                return error.InsecureAuthFile;
            }

            var wiping: secret.Wiping = .init(alloc);
            const bytes = io_mod.readFileToEnd(wiping.allocator(), &file, max_auth_file_bytes + 1) catch |err| return session_presence.storageError(spec.auth_file_name, err);
            defer secret.zeroAndFree(alloc, bytes);
            return parse(alloc, bytes) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    debug_trace.logf("auth", spec.trace_label ++ " session load failed step=parse err={t}", .{err});
                    return invalid_session;
                },
            };
        }

        pub fn saveNewSession(alloc: Allocator, session: Session) !void {
            return saveNewSessionGated(alloc, session, save_gate.open);
        }

        /// Saves a sign-in's new login when `gate` lets it, under the
        /// login's lock, and returns `error.Cancelled` when it does not.
        pub fn saveNewSessionGated(alloc: Allocator, session: Session, gate: save_gate.SaveGate) !void {
            if (comptime host_target.is_wasm) return unavailable;
            var mutation = try beginMutation();
            defer mutation.deinit();
            if (!gate.enter()) return error.Cancelled;
            try mutation.save(alloc, session);
        }

        pub fn beginExistingMutation() !?Mutation {
            if (comptime host_target.is_wasm) return null;
            const home = io_mod.homeDir() orelse return error.HomeNotSet;
            var home_dir = io_mod.VerifiedDir{
                .dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }) catch |err| return session_presence.storageError(spec.auth_file_name, err),
            };
            defer home_dir.close();

            const fx_dir = openExistingPrivateFxDir(&home_dir) catch |err| switch (err) {
                error.FileNotFound => return null,
                else => return session_presence.storageError(spec.auth_file_name, err),
            };
            return try lockMutation(fx_dir);
        }

        fn beginMutation() !Mutation {
            const home = io_mod.homeDir() orelse return error.HomeNotSet;
            var home_dir = io_mod.VerifiedDir{
                .dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }) catch |err| return session_presence.storageError(spec.auth_file_name, err),
            };
            defer home_dir.close();

            const fx_dir = try io_mod.openOrCreateVerifiedPrivateDir(&home_dir, profile_paths.rootName());
            return lockMutation(fx_dir);
        }

        fn lockMutation(open_fx_dir: io_mod.VerifiedDir) !Mutation {
            var fx_dir = open_fx_dir;
            errdefer fx_dir.close();
            const taken = leased_lock.acquire(
                &fx_dir,
                spec.mutation_lock_file_name,
                io_mod.awakeMilliTimestamp(),
                mutation_lock_wait_ms,
                .{},
                "auth",
                spec.trace_label ++ " login",
            ) catch |err| return session_presence.storageError(spec.auth_file_name, err);
            return .{ .fx_dir = fx_dir, .lock = taken.lock, .stamp_ms = taken.stamp_ms };
        }

        pub fn parse(alloc: Allocator, bytes: []const u8) !Session {
            var wiping: secret.Wiping = .init(alloc);
            var parsed = try std.json.parseFromSlice(std.json.Value, wiping.allocator(), bytes, .{});
            defer parsed.deinit();
            if (parsed.value != .object) return invalid_session;
            const object = parsed.value.object;
            const version = object.get("version") orelse return invalid_session;
            if (version != .integer or version.integer != schema_version) return invalid_session;

            const access_token = try dupeRequiredString(alloc, object, "access_token");
            errdefer secret.zeroAndFree(alloc, access_token);
            const refresh_token = try dupeRequiredString(alloc, object, "refresh_token");
            errdefer secret.zeroAndFree(alloc, refresh_token);
            const account_id = try dupeRequiredString(alloc, object, "account_id");
            errdefer alloc.free(account_id);
            if (!types.validCredentialAccountId(account_id)) return invalid_session;
            const expires_at_ms = try requiredInteger(object, "expires_at_ms");
            return .{
                .access_token = access_token,
                .refresh_token = refresh_token,
                .expires_at_ms = expires_at_ms,
                .account_id = account_id,
            };
        }

        /// Refuses an account ID that `parse` would reject, so a saved session
        /// can always be loaded again.
        pub fn stringify(alloc: Allocator, session: Session) ![]u8 {
            if (!types.validCredentialAccountId(session.account_id)) return invalid_session;
            var wiping: secret.Wiping = .init(alloc);
            var out: std.Io.Writer.Allocating = .init(wiping.allocator());
            errdefer out.deinit();
            try out.writer.writeAll("{\"version\":1,\"access_token\":");
            try text_utils.writeJsonCompact(session.access_token, &out.writer);
            try out.writer.writeAll(",\"refresh_token\":");
            try text_utils.writeJsonCompact(session.refresh_token, &out.writer);
            try out.writer.print(",\"expires_at_ms\":{d},\"account_id\":", .{session.expires_at_ms});
            try text_utils.writeJsonCompact(session.account_id, &out.writer);
            try out.writer.writeAll("}\n");
            return out.toOwnedSlice();
        }

        /// Checks that serialized bytes fit `max_auth_file_bytes` and round-trip
        /// through `parse` in wiped memory before persisting them.
        fn validateSerialized(alloc: Allocator, text: []const u8) !void {
            if (text.len > max_auth_file_bytes) return invalid_session;
            var wiping: secret.Wiping = .init(alloc);
            var parsed = parse(wiping.allocator(), text) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return invalid_session,
            };
            parsed.deinit(wiping.allocator());
        }

        fn dupeRequiredString(alloc: Allocator, object: std.json.ObjectMap, key: []const u8) ![]u8 {
            const value = object.get(key) orelse return invalid_session;
            if (value != .string or value.string.len == 0) return invalid_session;
            return alloc.dupe(u8, value.string);
        }

        fn requiredInteger(object: std.json.ObjectMap, key: []const u8) !i64 {
            const value = object.get(key) orelse return invalid_session;
            if (value != .integer) return invalid_session;
            return value.integer;
        }
    };
}

/// Opens the existing profile folder in `home_dir` and makes it private.
pub fn openExistingPrivateFxDir(home_dir: *io_mod.VerifiedDir) !io_mod.VerifiedDir {
    const root_name = profile_paths.rootName();
    try io_mod.validateRelativeLeaf(root_name);
    var dir = try home_dir.dir.openDir(io_mod.getIo(), root_name, .{
        .iterate = true,
        .follow_symlinks = false,
    });
    errdefer dir.close(io_mod.getIo());

    const initial_stat = try dir.stat(io_mod.getIo());
    if (initial_stat.kind != .directory) return error.DurablePathUnsafe;
    if (initial_stat.permissions.toMode() & 0o200 == 0) return error.PrivateStatePermissionsUnsupported;
    dir.setPermissions(io_mod.getIo(), std.Io.File.Permissions.fromMode(0o700)) catch {
        return error.PrivateStatePermissionsUnsupported;
    };
    const stat = try dir.stat(io_mod.getIo());
    if (stat.kind != .directory or stat.permissions.toMode() & 0o777 != 0o700) {
        return error.PrivateStatePermissionsUnsupported;
    }
    return .{ .dir = dir };
}

const TestStore = Store(.{
    .auth_file_name = "test-auth.json",
    .mutation_lock_file_name = "test-auth.lock",
    .trace_label = "Test",
}, error.InvalidTestAuthSession, error.TestOAuthUnavailable);

test "subscription auth session round trips without exposing token fields to structure" {
    const alloc = std.testing.allocator;
    var session = TestStore.Session{
        .access_token = try alloc.dupe(u8, "header.payload.signature"),
        .refresh_token = try alloc.dupe(u8, "refresh"),
        .expires_at_ms = 1234,
        .account_id = try alloc.dupe(u8, "acct_123"),
    };
    defer session.deinit(alloc);

    const encoded = try TestStore.stringify(alloc, session);
    defer secret.zeroAndFree(alloc, encoded);
    var decoded = try TestStore.parse(alloc, encoded);
    defer decoded.deinit(alloc);

    try std.testing.expectEqualStrings(session.access_token, decoded.access_token);
    try std.testing.expectEqualStrings(session.refresh_token, decoded.refresh_token);
    try std.testing.expectEqualStrings(session.account_id, decoded.account_id);
    try std.testing.expectEqual(session.expires_at_ms, decoded.expires_at_ms);
}

test "subscription session refresh deadline keeps a one minute safety margin" {
    try std.testing.expectEqual(@as(i64, 40_000), refreshDeadlineMs(100_000));
    try std.testing.expectEqual(@as(i64, 0), refreshDeadlineMs(10_000));
    try std.testing.expectEqual(@as(i64, 0), refreshDeadlineMs(0));
    try std.testing.expectEqual(@as(i64, 0), refreshDeadlineMs(-1));
    try std.testing.expectEqual(@as(i64, 0), refreshDeadlineMs(std.math.minInt(i64) + expiry_skew_ms));
    try std.testing.expectEqual(@as(i64, 0), refreshDeadlineMs(std.math.minInt(i64) + expiry_skew_ms - 1));
    try std.testing.expectEqual(@as(i64, 0), refreshDeadlineMs(std.math.minInt(i64)));
    try std.testing.expectEqual(@as(i64, std.math.maxInt(i64) - expiry_skew_ms), refreshDeadlineMs(std.math.maxInt(i64)));
}

test "subscription session reads an out-of-range stored expiry as expired" {
    // The auth file's expiry is any JSON integer, so the smallest i64 has to
    // read as expired rather than overflow when the margin is subtracted.
    const alloc = std.testing.allocator;
    var session = try TestStore.parse(alloc,
        \\{"version":1,"access_token":"access","refresh_token":"refresh","expires_at_ms":-9223372036854775808,"account_id":"acct"}
    );
    defer session.deinit(alloc);
    try std.testing.expectEqual(@as(i64, std.math.minInt(i64)), session.expires_at_ms);
    try std.testing.expect(session.expired(0));
}

fn fuzzStoredExpiry(_: void, smith: *std.testing.Smith) !void {
    // The margin matters at both edges of i64 and around zero, so those are
    // drawn as often as anywhere else.
    const expires_at_ms: i64 = switch (smith.valueRangeAtMost(u8, 0, 3)) {
        0 => smith.value(i64),
        1 => std.math.minInt(i64) + smith.valueRangeAtMost(i64, 0, 2 * expiry_skew_ms),
        2 => std.math.maxInt(i64) - smith.valueRangeAtMost(i64, 0, 2 * expiry_skew_ms),
        else => smith.valueRangeAtMost(i64, -2 * expiry_skew_ms, 2 * expiry_skew_ms),
    };
    const now_ms = smith.valueRangeAtMost(i64, 0, std.math.maxInt(i64));
    const deadline = refreshDeadlineMs(expires_at_ms);
    const want: i64 = if (expires_at_ms >= expiry_skew_ms) expires_at_ms - expiry_skew_ms else 0;
    try std.testing.expectEqual(want, deadline);

    // The same answer after the expiry is saved and read back.
    const alloc = std.testing.allocator;
    var session = TestStore.Session{
        .access_token = try alloc.dupe(u8, "access"),
        .refresh_token = try alloc.dupe(u8, "refresh"),
        .expires_at_ms = expires_at_ms,
        .account_id = try alloc.dupe(u8, "acct"),
    };
    defer session.deinit(alloc);
    const encoded = try TestStore.stringify(alloc, session);
    defer secret.zeroAndFree(alloc, encoded);
    var decoded = try TestStore.parse(alloc, encoded);
    defer decoded.deinit(alloc);
    try std.testing.expectEqual(expires_at_ms, decoded.expires_at_ms);
    try std.testing.expectEqual(deadline <= now_ms, decoded.expired(now_ms));
    // An expiry that has passed reads as expired, and one more than the
    // margin ahead does not.
    if (expires_at_ms <= now_ms) try std.testing.expect(decoded.expired(now_ms));
    if (expires_at_ms > now_ms and expires_at_ms - now_ms > expiry_skew_ms) try std.testing.expect(!decoded.expired(now_ms));
}

test "a stored subscription expiry reads as expired or live on fuzzed values" {
    const fuzz_seed = @import("fuzz_seed");
    // An expiry is how it is drawn (0 any value, 1 near the least i64, 2 near the most, else near zero)
    // and what that reads, then now.
    const seeds = [_][]const u8{
        "",
        // Exactly the margin, read at zero.
        fuzz_seed.encode(&.{ .{ .int = 3 }, fuzz_seed.ranged(i64, expiry_skew_ms), fuzz_seed.ranged(i64, 0) }),
        // A date in 2100, read half a margin before it.
        fuzz_seed.encode(&.{ .{ .int = 0 }, fuzz_seed.value(i64, 4102444800000), fuzz_seed.ranged(i64, 4102444800000 - expiry_skew_ms / 2) }),
        // Near the least i64, read a second in.
        fuzz_seed.encode(&.{ .{ .int = 1 }, fuzz_seed.ranged(i64, 5), fuzz_seed.ranged(i64, 1000) }),
        // Near the most i64, read at the end of time.
        fuzz_seed.encode(&.{ .{ .int = 2 }, fuzz_seed.ranged(i64, 2 * expiry_skew_ms), fuzz_seed.ranged(i64, std.math.maxInt(i64)) }),
    };
    try fuzz_seed.expectSeedsReadWhole({}, fuzzStoredExpiry, &seeds);
    try std.testing.fuzz({}, fuzzStoredExpiry, .{ .corpus = &(seeds ++ @import("fuzz_corpus").subscription_expiry.*) });
}

test "subscription session refuses to save an account ID it could not load" {
    const alloc = std.testing.allocator;
    var session = TestStore.Session{
        .access_token = try alloc.dupe(u8, "access"),
        .refresh_token = try alloc.dupe(u8, "refresh"),
        .expires_at_ms = 1000,
        .account_id = try alloc.dupe(u8, "acct\r\ninjected"),
    };
    defer session.deinit(alloc);
    try std.testing.expectError(error.InvalidTestAuthSession, TestStore.stringify(alloc, session));
}

test "saving and loading a subscription session gives back no block that still holds its tokens" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    // A short token, and one long enough to outgrow a buffer that grows.
    var long: [1200]u8 = @splat('x');
    @memcpy(long[0.."SECRET_MARK".len], "SECRET_MARK");
    for ([_][]const u8{ "SECRET_MARK", &long }) |token| {
        const session: TestStore.Session = .{
            .access_token = @constCast(token),
            .refresh_token = @constCast(token),
            .expires_at_ms = 1234,
            .account_id = @constCast("acct_test"),
        };
        {
            var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
            const alloc = scan.allocator();
            const text = try TestStore.stringify(alloc, session);
            var loaded = try TestStore.parse(alloc, text);
            secret.zeroAndFree(alloc, text);
            loaded.deinit(alloc);
            try scan.expectWiped();
        }
        {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const text = try TestStore.stringify(std.testing.allocator, session);
            defer secret.zeroAndFree(std.testing.allocator, text);
            var file = try tmp.dir.createFile(std.testing.io, "test-auth.json", .{
                .truncate = true,
                .permissions = std.Io.File.Permissions.fromMode(0o600),
            });
            defer file.close(std.testing.io);
            try file.writeStreamingAll(std.testing.io, text);
            var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
            const alloc = scan.allocator();
            var loaded = (try TestStore.loadFromDir(alloc, &tmp.dir)).?;
            loaded.deinit(alloc);
            try scan.expectWiped();
        }
    }
}

test "a subscription auth file of exactly max_auth_file_bytes loads" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const head = "{\"version\":1,\"access_token\":\"access\",\"refresh_token\":\"refresh\",\"expires_at_ms\":1,\"account_id\":\"acct\"}";
    const full = try alloc.alloc(u8, max_auth_file_bytes);
    defer alloc.free(full);
    @memcpy(full[0..head.len], head);
    @memset(full[head.len..], ' ');
    var file = try tmp.dir.createFile(std.testing.io, "test-auth.json", .{ .truncate = true, .permissions = std.Io.File.Permissions.fromMode(0o600) });
    try file.writeStreamingAll(std.testing.io, full);
    file.close(std.testing.io);

    var loaded = (try TestStore.loadFromDir(alloc, &tmp.dir)).?;
    defer loaded.deinit(alloc);
    try std.testing.expectEqualStrings("access", loaded.access_token);
}

test "subscription session save validates size limit and round-trip parse before writing" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    // Compute exact access_token length so serialized bytes equal max_auth_file_bytes.
    const base_session: TestStore.Session = .{
        .access_token = @constCast("a"),
        .refresh_token = @constCast("refresh"),
        .expires_at_ms = 1234,
        .account_id = @constCast("acct_test_1"),
    };
    const base_text = try TestStore.stringify(alloc, base_session);
    defer secret.zeroAndFree(alloc, base_text);
    const exact_len = 1 + (max_auth_file_bytes - base_text.len);

    const exact_token = try alloc.alloc(u8, exact_len);
    defer secret.zeroAndFree(alloc, exact_token);
    @memset(exact_token, 'a');
    @memcpy(exact_token[0.."SECRET_MARK".len], "SECRET_MARK");

    const over_token = try alloc.alloc(u8, exact_len + 1);
    defer secret.zeroAndFree(alloc, over_token);
    @memset(over_token, 'b');

    // One byte over the limit is rejected without creating the auth file.
    var over_session = base_session;
    over_session.access_token = over_token;
    try std.testing.expectError(error.InvalidTestAuthSession, TestStore.saveNewSession(alloc, over_session));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, ".fx/test-auth.json", .{}));

    // Empty access_token fails round-trip parse before writing.
    var empty_session = base_session;
    empty_session.access_token = @constCast("");
    try std.testing.expectError(error.InvalidTestAuthSession, TestStore.saveNewSession(alloc, empty_session));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, ".fx/test-auth.json", .{}));

    // Exactly max_auth_file_bytes succeeds, loads back, and wipes validation buffers.
    var exact_session = base_session;
    exact_session.access_token = exact_token;
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    try TestStore.saveNewSession(scan.allocator(), exact_session);
    try scan.expectWiped();

    var loaded = (try TestStore.load(alloc)) orelse return error.TestUnexpectedResult;
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(exact_len, loaded.access_token.len);
    try std.testing.expectEqualStrings("acct_test_1", loaded.account_id);
}
