//! The consent records for copying a repository to a Vercel destination. A yes
//! to the copy question writes one record of version 2: for one repository, at
//! `{fx_home}/sandbox/consent/repo-{key}.json`, which every worktree of that
//! repository shares, or for every repository, at `global-{key}.json`. Both
//! keys hold the Vercel user id, so another user finds no record. A version 1
//! record at `{fx_home}/sandbox/state/{repo_key}/consent.json`, which fx wrote
//! before scopes, still counts for its one folder and is never rewritten (R3.5).
//! One strict decoder reads both versions, with a fuzz target (R3.2); a record
//! is written atomically only after an explicit yes (R3.4).

const std = @import("std");
const config_write = @import("config_write.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const sha256 = @import("sha256.zig");

const Allocator = std.mem.Allocator;

/// The version fx writes.
pub const format_version: i64 = 2;
/// The version of a folder's record from before scopes, which fx only reads.
pub const legacy_version: i64 = 1;
pub const max_id_bytes: usize = 256;
pub const max_timestamp_bytes: usize = 64;
pub const max_repository_bytes: usize = 4096;
pub const max_bytes: usize = 32 * 1024;
pub const file_name = "consent.json";
const consent_dir = "consent";
const legacy_temp_prefix = ".consent.json.tmp.";
const global_identity = "*";

/// What a yes covers: one repository and all its worktrees, or every repository.
pub const Scope = enum { repository, global };

pub const Record = struct {
    version: i64 = format_version,
    /// Null in a version 1 record, which covers one folder.
    scope: ?Scope = null,
    /// The repository's identity text (`repo_root.Identity.text`), for the repository scope.
    repository: ?[]const u8 = null,
    team_id: []const u8,
    project_id: []const u8,
    confirmed_at: []const u8,
};

/// The record that covers a place for a destination, or none.
pub const Cover = enum { none, folder, repository, global };

/// Where a run is, as the records name it.
pub const Place = struct {
    /// The key of the folder's version 1 record: `repoKey(user_id, realpath(workspace root))`.
    folder_key: []const u8,
    /// The identity text of the repository that holds the folder.
    repository: []const u8,
};

pub const ParseError = error{ InvalidConsent, OutOfMemory };
pub const WriteError = Allocator.Error || error{WriteFailed};

/// The keyed name (spec L5): the first 16 hex digits of the SHA-256 of the
/// user id, a newline, and the canonical text it keys: a workspace root for a
/// state folder and a version 1 record, a repository's identity text, or `*`
/// for every repository.
pub fn repoKey(arena: Allocator, user_id: []const u8, canonical_root: []const u8) Allocator.Error![]const u8 {
    const digest = sha256.hexDigest(try arena.print("{s}\n{s}", .{ user_id, canonical_root }));
    return arena.dupe(u8, digest[0..16]);
}

/// The file name of a version 2 record in `consent/`.
fn scopedFileName(arena: Allocator, user_id: []const u8, scope: Scope, repository: []const u8) Allocator.Error![]const u8 {
    return switch (scope) {
        .repository => arena.print("repo-{s}.json", .{try repoKey(arena, user_id, repository)}),
        .global => arena.print("global-{s}.json", .{try repoKey(arena, user_id, global_identity)}),
    };
}

pub fn parse(arena: Allocator, bytes: []const u8) ParseError!Record {
    if (bytes.len > max_bytes) return error.InvalidConsent;
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidConsent,
    };
    const object = switch (root) {
        .object => |map| map,
        else => return error.InvalidConsent,
    };
    const version_value = object.get("version") orelse return error.InvalidConsent;
    const version = switch (version_value) {
        .integer => |n| n,
        else => return error.InvalidConsent,
    };
    const shared: Record = .{
        .version = version,
        .team_id = try copyRequiredText(arena, object.get("team_id"), max_id_bytes),
        .project_id = try copyRequiredText(arena, object.get("project_id"), max_id_bytes),
        .confirmed_at = try copyRequiredText(arena, object.get("confirmed_at"), max_timestamp_bytes),
    };
    if (version == legacy_version) {
        if (object.count() != 4) return error.InvalidConsent;
        return shared;
    }
    if (version != format_version) return error.InvalidConsent;
    const scope = try parseScope(object.get("scope"));
    var record = shared;
    record.scope = scope;
    switch (scope) {
        .global => if (object.count() != 5) return error.InvalidConsent,
        .repository => {
            if (object.count() != 6) return error.InvalidConsent;
            record.repository = try copyRepository(arena, object.get("repository"));
        },
    }
    return record;
}

fn parseScope(value: ?std.json.Value) ParseError!Scope {
    const found = value orelse return error.InvalidConsent;
    const text = switch (found) {
        .string => |s| s,
        else => return error.InvalidConsent,
    };
    return std.meta.stringToEnum(Scope, text) orelse error.InvalidConsent;
}

fn copyRequiredText(arena: Allocator, value: ?std.json.Value, max: usize) ParseError![]const u8 {
    const found = value orelse return error.InvalidConsent;
    const text = switch (found) {
        .string => |s| s,
        else => return error.InvalidConsent,
    };
    if (text.len == 0 or text.len > max) return error.InvalidConsent;
    for (text) |byte| {
        if (byte < 0x20 or byte == 0x7f) return error.InvalidConsent;
    }
    return arena.dupe(u8, text);
}

/// The repository text is a path, whose bytes may be anything a folder name holds.
fn copyRepository(arena: Allocator, value: ?std.json.Value) ParseError![]const u8 {
    const found = value orelse return error.InvalidConsent;
    const text = switch (found) {
        .string => |s| s,
        else => return error.InvalidConsent,
    };
    if (text.len == 0 or text.len > max_repository_bytes) return error.InvalidConsent;
    return arena.dupe(u8, text);
}

pub fn encode(arena: Allocator, record: Record) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const written = if (record.scope) |scope| switch (scope) {
        .repository => std.json.Stringify.value(.{
            .version = record.version,
            .scope = @tagName(scope),
            .repository = record.repository orelse "",
            .team_id = record.team_id,
            .project_id = record.project_id,
            .confirmed_at = record.confirmed_at,
        }, .{}, &out.writer),
        .global => std.json.Stringify.value(.{
            .version = record.version,
            .scope = @tagName(scope),
            .team_id = record.team_id,
            .project_id = record.project_id,
            .confirmed_at = record.confirmed_at,
        }, .{}, &out.writer),
    } else std.json.Stringify.value(.{
        .version = record.version,
        .team_id = record.team_id,
        .project_id = record.project_id,
        .confirmed_at = record.confirmed_at,
    }, .{}, &out.writer);
    written catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.written();
}

pub fn matchesDestination(record: Record, team_id: []const u8, project_id: []const u8) bool {
    return std.mem.eql(u8, record.team_id, team_id) and
        std.mem.eql(u8, record.project_id, project_id);
}

/// Whether a record read from the place for `want` says what that place
/// means: a version 1 record in a state folder, or a version 2 record of the
/// scope its file name holds, for the same repository.
fn fitsPlace(record: Record, want: Want) bool {
    return switch (want) {
        .folder => record.version == legacy_version,
        .global => record.version == format_version and record.scope == .global,
        .repository => |repository| record.version == format_version and
            record.scope == .repository and
            std.mem.eql(u8, record.repository orelse return false, repository),
    };
}

const Want = union(enum) {
    folder,
    repository: []const u8,
    global,
};

/// The record that lets fx copy `place` to the destination for `user_id`:
/// the folder's version 1 record, then the repository's record, then the
/// record for every repository. A record for another destination, a broken
/// one, or one of another version does not count; fx then asks again.
pub fn covers(
    arena: Allocator,
    fx_home: []const u8,
    user_id: []const u8,
    place: Place,
    team_id: []const u8,
    project_id: []const u8,
) Allocator.Error!Cover {
    if (try recordCovers(arena, fx_home, &.{ "state", place.folder_key }, file_name, .folder, team_id, project_id)) return .folder;
    const repository_file = try scopedFileName(arena, user_id, .repository, place.repository);
    if (try recordCovers(arena, fx_home, &.{consent_dir}, repository_file, .{ .repository = place.repository }, team_id, project_id)) return .repository;
    const global_file = try scopedFileName(arena, user_id, .global, "");
    if (try recordCovers(arena, fx_home, &.{consent_dir}, global_file, .global, team_id, project_id)) return .global;
    return .none;
}

fn recordCovers(
    arena: Allocator,
    fx_home: []const u8,
    folders: []const []const u8,
    name: []const u8,
    want: Want,
    team_id: []const u8,
    project_id: []const u8,
) Allocator.Error!bool {
    const bytes = (try readRecordFile(arena, fx_home, folders, name)) orelse return false;
    const record = parse(arena, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidConsent => {
            debug_trace.logf("remote setup", "consent file {s} invalid; asking again", .{name});
            return false;
        },
    };
    return fitsPlace(record, want) and matchesDestination(record, team_id, project_id);
}

/// The bytes of `{fx_home}/sandbox/{folders...}/{name}`, read through real
/// folders and a regular file, never a symlink. Null when any part is missing
/// or cannot be read.
fn readRecordFile(arena: Allocator, fx_home: []const u8, folders: []const []const u8, name: []const u8) Allocator.Error!?[]u8 {
    const zio = io_mod.getIo();
    var home_dir = io_mod.openDirAbsoluteNoFollow(fx_home, .{ .iterate = true }) catch |err| {
        if (err != error.FileNotFound) debug_trace.logf("remote setup", "consent check skipped: {s}", .{@errorName(err)});
        return null;
    };
    defer home_dir.close(zio);
    var home_root: io_mod.VerifiedDir = .{ .dir = home_dir };
    var current = (io_mod.openRealDirIfPresent(&home_root, "sandbox") catch |err| {
        debug_trace.logf("remote setup", "consent sandbox dir unreadable: {s}", .{@errorName(err)});
        return null;
    }) orelse return null;
    defer current.close();
    for (folders) |folder| {
        const next = (io_mod.openRealDirIfPresent(&current, folder) catch |err| {
            debug_trace.logf("remote setup", "consent dir unreadable: {s}", .{@errorName(err)});
            return null;
        }) orelse return null;
        current.close();
        current = next;
    }
    var file = io_mod.openExistingReadOnlyRegularFile(current.dir, name, .no_follow) catch |err| {
        if (err != error.FileNotFound) debug_trace.logf("remote setup", "consent file unreadable: {s}", .{@errorName(err)});
        return null;
    };
    defer file.close(zio);
    return io_mod.readFileToEnd(arena, &file, max_bytes + 1) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("remote setup", "consent file read failed: {s}", .{@errorName(err)});
            return null;
        },
    };
}

/// Writes the version 2 record of a yes: for the repository `repository`
/// names, or for every repository. `repository` is the identity text and is
/// unused for the global scope.
pub fn writeScoped(
    arena: Allocator,
    fx_home: []const u8,
    user_id: []const u8,
    scope: Scope,
    repository: []const u8,
    team_id: []const u8,
    project_id: []const u8,
    now_s: i64,
) WriteError!void {
    const confirmed_at = config_write.isoTime(arena, now_s) catch return error.WriteFailed;
    const bytes = try encode(arena, .{
        .scope = scope,
        .repository = if (scope == .repository) repository else null,
        .team_id = team_id,
        .project_id = project_id,
        .confirmed_at = confirmed_at,
    });
    const name = try scopedFileName(arena, user_id, scope, repository);
    const zio = io_mod.getIo();
    var home_dir = io_mod.openDirAbsoluteNoFollow(fx_home, .{ .iterate = true }) catch return error.WriteFailed;
    defer home_dir.close(zio);
    var sandbox_dir = io_mod.openOrCreateVerifiedPrivateDirFromDir(home_dir, "sandbox") catch return error.WriteFailed;
    defer sandbox_dir.close();
    var records_dir = io_mod.openOrCreateVerifiedPrivateDir(&sandbox_dir, consent_dir) catch return error.WriteFailed;
    defer records_dir.close();

    io_mod.durableReplaceVerified(arena, &records_dir, name, bytes) catch return error.WriteFailed;
    config_write.removeStaleTemps(&records_dir, try arena.print(".{s}.tmp.", .{name}), now_s);
}

/// Writes a version 1 record for one folder, as fx did before scopes. fx no
/// longer writes this form; tests use it to make a record an older fx left.
pub fn writeLegacy(
    arena: Allocator,
    fx_home: []const u8,
    key: []const u8,
    team_id: []const u8,
    project_id: []const u8,
    now_s: i64,
) WriteError!void {
    const confirmed_at = config_write.isoTime(arena, now_s) catch return error.WriteFailed;
    const bytes = try encode(arena, .{
        .version = legacy_version,
        .team_id = team_id,
        .project_id = project_id,
        .confirmed_at = confirmed_at,
    });
    const zio = io_mod.getIo();
    var home_dir = io_mod.openDirAbsoluteNoFollow(fx_home, .{ .iterate = true }) catch return error.WriteFailed;
    defer home_dir.close(zio);
    var sandbox_dir = io_mod.openOrCreateVerifiedPrivateDirFromDir(home_dir, "sandbox") catch return error.WriteFailed;
    defer sandbox_dir.close();
    var state_dir = io_mod.openOrCreateVerifiedPrivateDir(&sandbox_dir, "state") catch return error.WriteFailed;
    defer state_dir.close();
    var repo_dir = io_mod.openOrCreateVerifiedPrivateDir(&state_dir, key) catch return error.WriteFailed;
    defer repo_dir.close();

    io_mod.durableReplaceVerified(arena, &repo_dir, file_name, bytes) catch return error.WriteFailed;
    config_write.removeStaleTemps(&repo_dir, legacy_temp_prefix, now_s);
}

const testing = std.testing;

const test_repository = "git:/Users/example/repo/.git";
const test_now_s: i64 = 1_800_000_000;

test "consent records of every version and scope round-trip and match only their own destination" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const records = [_]Record{
        .{ .version = legacy_version, .team_id = "team_1", .project_id = "prj_1", .confirmed_at = "2026-11-28T10:00:00Z" },
        .{ .scope = .repository, .repository = test_repository, .team_id = "team_1", .project_id = "prj_1", .confirmed_at = "2026-11-28T10:00:00Z" },
        .{ .scope = .global, .team_id = "team_1", .project_id = "prj_1", .confirmed_at = "2026-11-28T10:00:00Z" },
    };
    for (records) |record| {
        const parsed = try parse(arena, try encode(arena, record));
        try testing.expectEqual(record.version, parsed.version);
        try testing.expectEqual(record.scope, parsed.scope);
        try testing.expectEqualStrings(record.repository orelse "", parsed.repository orelse "");
        try testing.expectEqualStrings("2026-11-28T10:00:00Z", parsed.confirmed_at);
        try testing.expect(matchesDestination(parsed, "team_1", "prj_1"));
        try testing.expect(!matchesDestination(parsed, "team_2", "prj_1"));
        try testing.expect(!matchesDestination(parsed, "team_1", "prj_2"));
    }
}

test "consent decoder rejects malformed, wrong-version, wrong-scope, extra-key, empty, and oversized files" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const long_id = try arena.alloc(u8, max_id_bytes + 1);
    @memset(long_id, 'a');
    const long_id_json = try arena.print("{{\"version\":1,\"team_id\":\"{s}\",\"project_id\":\"prj_1\",\"confirmed_at\":\"2026-11-28T10:00:00Z\"}}", .{long_id});
    const long_repository = try arena.alloc(u8, max_repository_bytes + 1);
    @memset(long_repository, 'r');
    const long_repository_json = try arena.print("{{\"version\":2,\"scope\":\"repository\",\"repository\":\"{s}\",\"team_id\":\"team_1\",\"project_id\":\"prj_1\",\"confirmed_at\":\"2026-11-28T10:00:00Z\"}}", .{long_repository});
    const huge = try arena.alloc(u8, max_bytes + 1);
    @memset(huge, ' ');

    const bad_cases = [_][]const u8{
        "",
        "{",
        "[]",
        "null",
        "{}",
        "{\"version\":0,\"team_id\":\"team_1\",\"project_id\":\"prj_1\",\"confirmed_at\":\"2026-11-28T10:00:00Z\"}",
        "{\"version\":3,\"scope\":\"global\",\"team_id\":\"team_1\",\"project_id\":\"prj_1\",\"confirmed_at\":\"2026-11-28T10:00:00Z\"}",
        "{\"version\":1.0,\"team_id\":\"team_1\",\"project_id\":\"prj_1\",\"confirmed_at\":\"2026-11-28T10:00:00Z\"}",
        "{\"version\":\"1\",\"team_id\":\"team_1\",\"project_id\":\"prj_1\",\"confirmed_at\":\"2026-11-28T10:00:00Z\"}",
        "{\"version\":1,\"team_id\":\"team_1\",\"project_id\":\"prj_1\",\"confirmed_at\":\"2026-11-28T10:00:00Z\",\"extra\":1}",
        "{\"version\":1,\"scope\":\"global\",\"team_id\":\"team_1\",\"project_id\":\"prj_1\",\"confirmed_at\":\"2026-11-28T10:00:00Z\"}",
        "{\"version\":1,\"team_id\":\"team_1\",\"project_id\":\"prj_1\"}",
        "{\"version\":1,\"team_id\":\"\",\"project_id\":\"prj_1\",\"confirmed_at\":\"2026-11-28T10:00:00Z\"}",
        "{\"version\":1,\"team_id\":\"team_1\",\"project_id\":\"\",\"confirmed_at\":\"2026-11-28T10:00:00Z\"}",
        "{\"version\":1,\"team_id\":\"team_1\",\"project_id\":\"prj_1\",\"confirmed_at\":\"\"}",
        "{\"version\":1,\"team_id\":\"team\\u0007\",\"project_id\":\"prj_1\",\"confirmed_at\":\"2026-11-28T10:00:00Z\"}",
        "{\"version\":1,\"team_id\":7,\"project_id\":\"prj_1\",\"confirmed_at\":\"2026-11-28T10:00:00Z\"}",
        "{\"version\":2,\"team_id\":\"team_1\",\"project_id\":\"prj_1\",\"confirmed_at\":\"2026-11-28T10:00:00Z\"}",
        "{\"version\":2,\"scope\":\"folder\",\"team_id\":\"team_1\",\"project_id\":\"prj_1\",\"confirmed_at\":\"2026-11-28T10:00:00Z\"}",
        "{\"version\":2,\"scope\":7,\"team_id\":\"team_1\",\"project_id\":\"prj_1\",\"confirmed_at\":\"2026-11-28T10:00:00Z\"}",
        "{\"version\":2,\"scope\":\"repository\",\"team_id\":\"team_1\",\"project_id\":\"prj_1\",\"confirmed_at\":\"2026-11-28T10:00:00Z\"}",
        "{\"version\":2,\"scope\":\"repository\",\"repository\":\"\",\"team_id\":\"team_1\",\"project_id\":\"prj_1\",\"confirmed_at\":\"2026-11-28T10:00:00Z\"}",
        "{\"version\":2,\"scope\":\"repository\",\"repository\":7,\"team_id\":\"team_1\",\"project_id\":\"prj_1\",\"confirmed_at\":\"2026-11-28T10:00:00Z\"}",
        "{\"version\":2,\"scope\":\"global\",\"repository\":\"git:/r\",\"team_id\":\"team_1\",\"project_id\":\"prj_1\",\"confirmed_at\":\"2026-11-28T10:00:00Z\"}",
        "{\"version\":2,\"scope\":\"repository\",\"repository\":\"git:/r\",\"team_id\":\"team_1\",\"project_id\":\"prj_1\",\"confirmed_at\":\"2026-11-28T10:00:00Z\",\"extra\":1}",
        long_id_json,
        long_repository_json,
        huge,
    };
    for (bad_cases) |bytes| {
        try testing.expectError(error.InvalidConsent, parse(arena, bytes));
    }
}

fn testHome(tmp: *std.testing.TmpDir, arena: Allocator) ![]const u8 {
    try tmp.dir.createDirPath(io_mod.getIo(), "fxhome");
    return io_mod.dirRealpathAlloc(arena, tmp.dir, "fxhome");
}

test "a yes for a repository covers every place in it, and only for its user and destination" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx_home = try testHome(&tmp, arena);
    const first: Place = .{ .folder_key = try repoKey(arena, "usr_1", "/Users/example/repo"), .repository = test_repository };
    const second: Place = .{ .folder_key = try repoKey(arena, "usr_1", "/Users/example/repo-wt2"), .repository = test_repository };
    const other_repository: Place = .{ .folder_key = try repoKey(arena, "usr_1", "/Users/example/other"), .repository = "git:/Users/example/other/.git" };

    try testing.expectEqual(Cover.none, try covers(arena, fx_home, "usr_1", second, "team_1", "prj_1"));
    try writeScoped(arena, fx_home, "usr_1", .repository, test_repository, "team_1", "prj_1", test_now_s);
    try testing.expectEqual(Cover.repository, try covers(arena, fx_home, "usr_1", first, "team_1", "prj_1"));
    try testing.expectEqual(Cover.repository, try covers(arena, fx_home, "usr_1", second, "team_1", "prj_1"));
    try testing.expectEqual(Cover.none, try covers(arena, fx_home, "usr_1", other_repository, "team_1", "prj_1"));
    try testing.expectEqual(Cover.none, try covers(arena, fx_home, "usr_2", second, "team_1", "prj_1"));
    try testing.expectEqual(Cover.none, try covers(arena, fx_home, "usr_1", second, "team_2", "prj_1"));
    try testing.expectEqual(Cover.none, try covers(arena, fx_home, "usr_1", second, "team_1", "prj_2"));

    const name = try scopedFileName(arena, "usr_1", .repository, test_repository);
    const written = try parse(arena, try tmp.dir.readFileAlloc(io_mod.getIo(), try arena.print("fxhome/sandbox/consent/{s}", .{name}), arena, .limited(max_bytes)));
    try testing.expectEqual(format_version, written.version);
    try testing.expectEqual(Scope.repository, written.scope.?);
    try testing.expectEqualStrings(test_repository, written.repository.?);
}

test "a yes for every repository covers each repository of its user and destination" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx_home = try testHome(&tmp, arena);
    const place: Place = .{ .folder_key = try repoKey(arena, "usr_1", "/Users/example/other"), .repository = "git:/Users/example/other/.git" };

    try writeScoped(arena, fx_home, "usr_1", .global, "", "team_1", "prj_1", test_now_s);
    try testing.expectEqual(Cover.global, try covers(arena, fx_home, "usr_1", place, "team_1", "prj_1"));
    try testing.expectEqual(Cover.none, try covers(arena, fx_home, "usr_2", place, "team_1", "prj_1"));
    try testing.expectEqual(Cover.none, try covers(arena, fx_home, "usr_1", place, "team_2", "prj_1"));
}

test "an old folder record still counts for its own folder only, and fx leaves it as it was" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx_home = try testHome(&tmp, arena);
    const folder_key = try repoKey(arena, "usr_1", "/Users/example/repo");
    const place: Place = .{ .folder_key = folder_key, .repository = test_repository };
    const sibling: Place = .{ .folder_key = try repoKey(arena, "usr_1", "/Users/example/repo-wt2"), .repository = test_repository };

    try writeLegacy(arena, fx_home, folder_key, "team_1", "prj_1", test_now_s);
    const legacy_path = try arena.print("fxhome/sandbox/state/{s}/consent.json", .{folder_key});
    const before = try tmp.dir.readFileAlloc(io_mod.getIo(), legacy_path, arena, .limited(max_bytes));
    try testing.expectEqual(Cover.folder, try covers(arena, fx_home, "usr_1", place, "team_1", "prj_1"));
    try testing.expectEqual(Cover.none, try covers(arena, fx_home, "usr_1", sibling, "team_1", "prj_1"));
    try writeScoped(arena, fx_home, "usr_1", .repository, test_repository, "team_1", "prj_1", test_now_s);
    try testing.expectEqualStrings(before, try tmp.dir.readFileAlloc(io_mod.getIo(), legacy_path, arena, .limited(max_bytes)));
}

test "a record under another file name, of another version, or behind a symlink does not count" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx_home = try testHome(&tmp, arena);
    const zio = io_mod.getIo();
    const place: Place = .{ .folder_key = try repoKey(arena, "usr_1", "/Users/example/evil"), .repository = "folder:/Users/example/evil" };

    // Another repository's record copied to this repository's name: its text names the other one.
    try writeScoped(arena, fx_home, "usr_1", .repository, test_repository, "team_1", "prj_1", test_now_s);
    const source = try arena.print("fxhome/sandbox/consent/{s}", .{try scopedFileName(arena, "usr_1", .repository, test_repository)});
    const copy = try arena.print("fxhome/sandbox/consent/{s}", .{try scopedFileName(arena, "usr_1", .repository, place.repository)});
    try tmp.dir.writeFile(zio, .{ .sub_path = copy, .data = try tmp.dir.readFileAlloc(zio, source, arena, .limited(max_bytes)) });
    try testing.expectEqual(Cover.none, try covers(arena, fx_home, "usr_1", place, "team_1", "prj_1"));

    // A version 1 body in the global record's place.
    const global = try arena.print("fxhome/sandbox/consent/{s}", .{try scopedFileName(arena, "usr_1", .global, "")});
    try tmp.dir.writeFile(zio, .{ .sub_path = global, .data = "{\"version\":1,\"team_id\":\"team_1\",\"project_id\":\"prj_1\",\"confirmed_at\":\"2026-11-28T10:00:00Z\"}" });
    try testing.expectEqual(Cover.none, try covers(arena, fx_home, "usr_1", place, "team_1", "prj_1"));

    // The consent folder replaced by a symlink to a folder that holds a global record.
    try tmp.dir.createDirPath(zio, "elsewhere");
    try tmp.dir.writeFile(zio, .{
        .sub_path = try arena.print("elsewhere/{s}", .{try scopedFileName(arena, "usr_1", .global, "")}),
        .data = try encode(arena, .{ .scope = .global, .team_id = "team_1", .project_id = "prj_1", .confirmed_at = "2026-11-28T10:00:00Z" }),
    });
    try tmp.dir.deleteTree(zio, "fxhome/sandbox/consent");
    try tmp.dir.symLink(zio, "../../elsewhere", "fxhome/sandbox/consent", .{ .is_directory = true });
    try testing.expectEqual(Cover.none, try covers(arena, fx_home, "usr_1", place, "team_1", "prj_1"));
}

fn oracleValid(arena: Allocator, bytes: []const u8) ?Record {
    if (bytes.len > max_bytes) return null;
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch return null;
    if (root != .object) return null;
    const version = root.object.get("version") orelse return null;
    if (version != .integer) return null;
    const team_id = oracleText(root.object.get("team_id"), max_id_bytes) orelse return null;
    const project_id = oracleText(root.object.get("project_id"), max_id_bytes) orelse return null;
    const confirmed_at = oracleText(root.object.get("confirmed_at"), max_timestamp_bytes) orelse return null;
    const shared: Record = .{ .version = version.integer, .team_id = team_id, .project_id = project_id, .confirmed_at = confirmed_at };
    if (version.integer == legacy_version) return if (root.object.count() == 4) shared else null;
    if (version.integer != format_version) return null;
    const scope_value = root.object.get("scope") orelse return null;
    if (scope_value != .string) return null;
    var record = shared;
    if (std.mem.eql(u8, scope_value.string, "global")) {
        if (root.object.count() != 5) return null;
        record.scope = .global;
        return record;
    }
    if (!std.mem.eql(u8, scope_value.string, "repository") or root.object.count() != 6) return null;
    const repository = root.object.get("repository") orelse return null;
    if (repository != .string or repository.string.len == 0 or repository.string.len > max_repository_bytes) return null;
    record.scope = .repository;
    record.repository = repository.string;
    return record;
}

fn oracleText(value: ?std.json.Value, max: usize) ?[]const u8 {
    const found = value orelse return null;
    if (found != .string) return null;
    if (found.string.len == 0 or found.string.len > max) return null;
    for (found.string) |byte| {
        if (byte < 0x20 or byte == 0x7f) return null;
    }
    return found.string;
}

fn expectSameRecord(want: Record, got: Record) !void {
    try testing.expectEqual(want.version, got.version);
    try testing.expectEqual(want.scope, got.scope);
    try testing.expectEqualStrings(want.repository orelse "", got.repository orelse "");
    try testing.expectEqualStrings(want.team_id, got.team_id);
    try testing.expectEqualStrings(want.project_id, got.project_id);
    try testing.expectEqualStrings(want.confirmed_at, got.confirmed_at);
}

fn fuzzConsentRecord(_: void, smith: *std.testing.Smith) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const raw = try arena.alloc(u8, max_bytes + 1);
    const bytes = raw[0..smith.slice(raw)];

    const expected = oracleValid(arena, bytes);
    const parsed = parse(arena, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidConsent => {
            if (expected != null) return error.TestUnexpectedResult;
            return;
        },
    };
    try expectSameRecord(expected orelse return error.TestUnexpectedResult, parsed);
    try expectSameRecord(parsed, try parse(arena, try encode(arena, parsed)));
}

test "a consent record parses or is refused on fuzzed bytes, and what parses writes back the same" {
    try std.testing.fuzz({}, fuzzConsentRecord, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"version\":1,\"team_id\":\"team_1\",\"project_id\":\"prj_1\",\"confirmed_at\":\"2026-11-28T10:00:00Z\"}",
            "{\"version\":2,\"scope\":\"repository\",\"repository\":\"git:/r/.git\",\"team_id\":\"team_1\",\"project_id\":\"prj_1\",\"confirmed_at\":\"2026-11-28T10:00:00Z\"}",
            "{\"version\":2,\"scope\":\"global\",\"team_id\":\"team_1\",\"project_id\":\"prj_1\",\"confirmed_at\":\"2026-11-28T10:00:00Z\"}",
            "{\"version\":3,\"team_id\":\"team_1\",\"project_id\":\"prj_1\",\"confirmed_at\":\"2026-11-28T10:00:00Z\"}",
            "{}",
            "",
        }) ++ @import("fuzz_corpus").vercel_consent_record.*),
    });
}

test "every saved input of the vercel_consent_record fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlices(@import("fuzz_corpus").vercel_consent_record);
}
