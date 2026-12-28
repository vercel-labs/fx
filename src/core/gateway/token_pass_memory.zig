//! The last answer AI Gateway gave about each team's Token Pass, saved in the
//! profile as `token-pass.json`, so a session knows it from its first frame.
//! A team is named by `token_pass.identity`, a hash that holds no secret.
//! fx checks the answer again as each session starts and saves it when it
//! changes. A missing or unreadable file, or one the profile store refuses,
//! means fx knows nothing yet. Each change reads and rewrites the file under
//! its lock, so two fx that save at once keep both answers. A change that
//! finds a file the store refuses or cannot read leaves it as it is and saves
//! nothing, as the file is only a cache: root and the user then keep each
//! other's answers (`store_file.mayChange`).
const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const store_file = @import("../auth/store.zig");
const token_pass = @import("token_pass.zig");

const Allocator = std.mem.Allocator;

const file_name = "token-pass.json";
const lock_name = "token-pass.lock";
/// Matches `store_file.lock_wait_ms` (2 s): each writer holds the lock across
/// a read, atomic rename, and file and directory `fsync`, so several fx
/// processes saving at once on a busy disk can queue past a few hundred
/// milliseconds before giving up (`error.LockBusy`).
const lock_wait_ms: u64 = store_file.lock_wait_ms;
const max_file_bytes: usize = 16 * 1024;
/// The most teams the file remembers. A new team past this drops the one
/// saved longest ago.
const max_teams: usize = 16;

/// The answer saved for `id`, or null when fx has none or cannot read it.
pub fn load(alloc: Allocator, home: []const u8, id: []const u8) ?token_pass.Answer {
    var fx_dir = openExistingProfile(home) orelse return null;
    defer fx_dir.close(io_mod.getIo());
    var place_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const bytes = readSaved(alloc, fx_dir, store_file.placeOf(&place_buffer, home, &.{file_name})) orelse return null;
    defer alloc.free(bytes);
    return answerIn(alloc, bytes, id);
}

/// Saves `answer` for `id`, keeping the other teams' answers. Writes nothing
/// when the file already holds that answer.
pub fn save(alloc: Allocator, home: []const u8, id: []const u8, answer: token_pass.Answer) !void {
    return saveWaiting(alloc, home, id, answer, lock_wait_ms, null);
}

/// Like `save`, stopping the lock wait with `error.Cancelled` if `cancel_flag`
/// is set.
pub fn saveCancellable(
    alloc: Allocator,
    home: []const u8,
    id: []const u8,
    answer: token_pass.Answer,
    cancel_flag: *const std.atomic.Value(bool),
) !void {
    return saveWaiting(alloc, home, id, answer, lock_wait_ms, cancel_flag);
}

/// `save`, waiting up to `wait_ms` for the lock. The two-writers test waits
/// longer than the other writer's whole run, so it fails only on a lost
/// answer and never on a slow disk.
fn saveWaiting(
    alloc: Allocator,
    home: []const u8,
    id: []const u8,
    answer: token_pass.Answer,
    wait_ms: u64,
    cancel_flag: ?*const std.atomic.Value(bool),
) !void {
    var fx_dir = try openOrCreateProfile(home);
    defer fx_dir.close();
    var place_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const place = store_file.placeOf(&place_buffer, home, &.{file_name});
    var held = if (cancel_flag) |flag|
        try store_file.lockCancellable(&fx_dir, file_name, place, .record, lock_name, wait_ms, flag)
    else
        try store_file.lock(&fx_dir, file_name, place, .record, lock_name, wait_ms);
    defer held.release();
    if (!mayChange(&held)) return;
    const existing = readSaved(alloc, fx_dir.dir, place);
    defer if (existing) |bytes| alloc.free(bytes);
    if (existing) |bytes| {
        if (answerIn(alloc, bytes, id) == answer) return;
    }
    const text = try encodeWith(alloc, existing, id, answer);
    defer alloc.free(text);
    try held.save(alloc, text);
}

/// Forgets the answer saved for `id`, as the sign-out of the credential it
/// names does, and keeps the other teams' answers. Writes nothing when the
/// file holds no answer for `id`.
pub fn forget(alloc: Allocator, home: []const u8, id: []const u8) !void {
    return forgetWithCancel(alloc, home, id, null);
}

/// Like `forget`, stopping the lock wait with `error.Cancelled` if
/// `cancel_flag` is set.
pub fn forgetCancellable(
    alloc: Allocator,
    home: []const u8,
    id: []const u8,
    cancel_flag: *const std.atomic.Value(bool),
) !void {
    return forgetWithCancel(alloc, home, id, cancel_flag);
}

fn forgetWithCancel(
    alloc: Allocator,
    home: []const u8,
    id: []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
) !void {
    var root = openExistingProfile(home) orelse return;
    root.close(io_mod.getIo());
    var fx_dir = try openOrCreateProfile(home);
    defer fx_dir.close();
    var place_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const place = store_file.placeOf(&place_buffer, home, &.{file_name});
    var held = if (cancel_flag) |flag|
        try store_file.lockCancellable(&fx_dir, file_name, place, .record, lock_name, lock_wait_ms, flag)
    else
        try store_file.lock(&fx_dir, file_name, place, .record, lock_name, lock_wait_ms);
    defer held.release();
    if (!mayChange(&held)) return;
    const existing = readSaved(alloc, fx_dir.dir, place) orelse return;
    defer alloc.free(existing);
    const text = (try encodeWithout(alloc, existing, id)) orelse return;
    defer alloc.free(text);
    try held.save(alloc, text);
}

/// Whether the change under `held` may rewrite the file. One the store refuses
/// or cannot read, such as another user's, stays, and the change saves
/// nothing.
fn mayChange(held: *store_file.Locked) bool {
    if (store_file.mayChange(held.current())) return true;
    debug_trace.logf("token_pass", "saved answer not written reason=file_left_as_it_is", .{});
    return false;
}

/// fx's folder when it exists, without making it: a read never writes.
fn openExistingProfile(home: []const u8) ?std.Io.Dir {
    var parent = std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{}) catch return null;
    defer parent.close(io_mod.getIo());
    return parent.openDir(io_mod.getIo(), profile_paths.rootName(), .{ .follow_symlinks = false }) catch null;
}

fn openOrCreateProfile(home: []const u8) !io_mod.VerifiedDir {
    var parent = io_mod.VerifiedDir{ .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }) };
    defer parent.close();
    return io_mod.openOrCreateVerifiedPrivateDir(&parent, profile_paths.rootName());
}

/// The saved file's bytes, or null when there is none or the store refuses
/// it. The file holds no secret, so one an older fx left readable by others
/// is read (`store_file.Rule.record`). Caller owns the bytes.
fn readSaved(alloc: Allocator, fx_dir: std.Io.Dir, place: []const u8) ?[]u8 {
    // A FIFO or device in its place must not stall startup: the store opens
    // only an existing regular file.
    return store_file.read(alloc, fx_dir, file_name, place, .record, max_file_bytes + 1) catch |err| {
        debug_trace.logf("token_pass", "saved answers unreadable err={s}", .{@errorName(err)});
        return null;
    };
}

fn parseAnswer(text: []const u8) ?token_pass.Answer {
    return std.meta.stringToEnum(token_pass.Answer, text);
}

/// The answer `bytes` holds for `id`, or null when it holds none or is not
/// a saved-answers file.
fn answerIn(alloc: Allocator, bytes: []const u8, id: []const u8) ?token_pass.Answer {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch {
        debug_trace.logf("token_pass", "saved answers ignored reason=malformed", .{});
        return null;
    };
    defer parsed.deinit();
    const teams = teamsOf(parsed.value) orelse return null;
    const value = teams.get(id) orelse return null;
    if (value != .string) return null;
    return parseAnswer(value.string);
}

fn teamsOf(value: std.json.Value) ?std.json.ObjectMap {
    if (value != .object) return null;
    const teams = value.object.get("teams") orelse return null;
    if (teams != .object) return null;
    return teams.object;
}

const Saved = struct { id: []const u8, answer: token_pass.Answer };

/// The answers `teams` holds that fx can read, oldest first, leaving out
/// `skip`. The entries borrow from `teams`.
fn savedAnswers(alloc: Allocator, teams: std.json.ObjectMap, skip: []const u8) !std.ArrayList(Saved) {
    var kept: std.ArrayList(Saved) = .empty;
    errdefer kept.deinit(alloc);
    var it = teams.iterator();
    while (it.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, skip)) continue;
        if (entry.key_ptr.len != token_pass.identity_len) continue;
        if (entry.value_ptr.* != .string) continue;
        const saved = parseAnswer(entry.value_ptr.string) orelse continue;
        try kept.append(alloc, .{ .id = entry.key_ptr.*, .answer = saved });
    }
    return kept;
}

/// The file text for `entries`, oldest first. Caller owns the result.
fn encode(alloc: Allocator, entries: []const Saved) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    try json.beginObject();
    try json.objectField("teams");
    try json.beginObject();
    for (entries) |entry| {
        try json.objectField(entry.id);
        try json.write(@tagName(entry.answer));
    }
    try json.endObject();
    try json.endObject();
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

/// The file text with `id` set to `answer`, after the answers `existing`
/// holds for other teams, oldest first. Caller owns the result.
fn encodeWith(alloc: Allocator, existing: ?[]const u8, id: []const u8, answer: token_pass.Answer) ![]u8 {
    var parsed: ?std.json.Parsed(std.json.Value) = if (existing) |bytes|
        std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch null
    else
        null;
    defer if (parsed) |*value| value.deinit();
    var kept: std.ArrayList(Saved) = if (parsed) |value| if (teamsOf(value.value)) |teams|
        try savedAnswers(alloc, teams, id)
    else
        .empty else .empty;
    defer kept.deinit(alloc);
    const drop = (kept.items.len + 1) -| max_teams;
    try kept.append(alloc, .{ .id = id, .answer = answer });
    return encode(alloc, kept.items[drop..]);
}

/// The file text of `existing` without the answer for `id`, which a
/// sign-out of the credential `id` names removes, or null when `existing`
/// holds no answer for `id` or is no saved-answers file: then fx writes
/// nothing. Caller owns the result.
fn encodeWithout(alloc: Allocator, existing: []const u8, id: []const u8) !?[]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, existing, .{}) catch return null;
    defer parsed.deinit();
    const teams = teamsOf(parsed.value) orelse return null;
    if (teams.get(id) == null) return null;
    var kept = try savedAnswers(alloc, teams, id);
    defer kept.deinit(alloc);
    return try encode(alloc, kept.items);
}

fn testHome(alloc: Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    return io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
}

test "token pass memory: an answer saved for a team loads back for that team only" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(alloc, &tmp);
    defer alloc.free(home);

    var first_buf: [token_pass.identity_len]u8 = undefined;
    var second_buf: [token_pass.identity_len]u8 = undefined;
    const first = token_pass.identity(&first_buf, .api_key, "vck_example_first", null);
    const second = token_pass.identity(&second_buf, .login, "account_example", "example-team");

    try std.testing.expect(load(alloc, home, first) == null);
    try save(alloc, home, first, .has_pass);
    try std.testing.expectEqual(token_pass.Answer.has_pass, load(alloc, home, first).?);
    try std.testing.expect(load(alloc, home, second) == null);

    try save(alloc, home, second, .no_pass);
    try std.testing.expectEqual(token_pass.Answer.no_pass, load(alloc, home, second).?);
    try std.testing.expectEqual(token_pass.Answer.has_pass, load(alloc, home, first).?);

    // A later answer replaces the team's earlier one.
    try save(alloc, home, first, .no_pass);
    try std.testing.expectEqual(token_pass.Answer.no_pass, load(alloc, home, first).?);
    try std.testing.expectEqual(token_pass.Answer.no_pass, load(alloc, home, second).?);
}

test "token pass memory: the file holds no secret and keeps the newest teams" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(alloc, &tmp);
    defer alloc.free(home);

    var ids: [max_teams + 2][token_pass.identity_len]u8 = undefined;
    for (&ids, 0..) |*buf, index| {
        var key_buf: [32]u8 = undefined;
        const key = try std.mem.print(&key_buf, "vck_example_key_{d}", .{index});
        _ = token_pass.identity(buf, .api_key, key, null);
        try save(alloc, home, buf, .has_pass);
    }
    // The two teams saved first make room for the newest.
    try std.testing.expect(load(alloc, home, &ids[0]) == null);
    try std.testing.expect(load(alloc, home, &ids[1]) == null);
    for (ids[2..]) |*id| try std.testing.expectEqual(token_pass.Answer.has_pass, load(alloc, home, id).?);

    var fx_dir = openExistingProfile(home).?;
    defer fx_dir.close(io_mod.getIo());
    const bytes = readSaved(alloc, fx_dir, file_name).?;
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "vck_example_key") == null);
}

test "token pass memory: a malformed file reads as no answer and is replaced" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(alloc, &tmp);
    defer alloc.free(home);

    const root = try profile_paths.rootDir(alloc, home);
    defer alloc.free(root);
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), root);
    const path = try profile_paths.rootPath(alloc, home, &.{file_name});
    defer alloc.free(path);
    var id_buf: [token_pass.identity_len]u8 = undefined;
    const id = token_pass.identity(&id_buf, .api_key, "vck_example_key", null);

    for ([_][]const u8{ "not json", "[]", "{\"teams\":[]}", "{\"teams\":{\"x\":\"has_pass\"}}" }) |text| {
        try io_mod.writeFileAtomic(alloc, path, text);
        try std.testing.expect(load(alloc, home, id) == null);
    }
    const unknown_answer = try alloc.print("{{\"teams\":{{\"{s}\":\"maybe\"}}}}", .{id});
    defer alloc.free(unknown_answer);
    try io_mod.writeFileAtomic(alloc, path, unknown_answer);
    try std.testing.expect(load(alloc, home, id) == null);

    try save(alloc, home, id, .has_pass);
    try std.testing.expectEqual(token_pass.Answer.has_pass, load(alloc, home, id).?);
}

/// Writes a saved-answers file that holds `answer` for `id`, padded with
/// spaces to `size` bytes.
fn writePaddedAnswers(alloc: Allocator, home: []const u8, id: []const u8, answer: token_pass.Answer, size: usize) !void {
    const path = try profile_paths.rootPath(alloc, home, &.{file_name});
    defer alloc.free(path);
    const text = try alloc.alloc(u8, size);
    defer alloc.free(text);
    const head = try std.mem.print(text, "{{\"teams\":{{\"{s}\":\"{s}\"}}}}", .{ id, @tagName(answer) });
    @memset(text[head.len..], ' ');
    try io_mod.writeFileAtomic(alloc, path, text);
}

test "token pass memory: a file of exactly the size limit loads, and a save keeps its answer" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(alloc, &tmp);
    defer alloc.free(home);
    const root = try profile_paths.rootDir(alloc, home);
    defer alloc.free(root);
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), root);

    var first_buf: [token_pass.identity_len]u8 = undefined;
    var second_buf: [token_pass.identity_len]u8 = undefined;
    const first = token_pass.identity(&first_buf, .api_key, "vck_example_first", null);
    const second = token_pass.identity(&second_buf, .api_key, "vck_example_second", null);

    try writePaddedAnswers(alloc, home, first, .has_pass, max_file_bytes);
    try std.testing.expectEqual(token_pass.Answer.has_pass, load(alloc, home, first).?);

    try save(alloc, home, second, .no_pass);
    try std.testing.expectEqual(token_pass.Answer.has_pass, load(alloc, home, first).?);
    try std.testing.expectEqual(token_pass.Answer.no_pass, load(alloc, home, second).?);
}

test "token pass memory: a file one byte past the size limit reads as no answer" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(alloc, &tmp);
    defer alloc.free(home);
    const root = try profile_paths.rootDir(alloc, home);
    defer alloc.free(root);
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), root);

    var id_buf: [token_pass.identity_len]u8 = undefined;
    const id = token_pass.identity(&id_buf, .api_key, "vck_example_key", null);

    try writePaddedAnswers(alloc, home, id, .has_pass, max_file_bytes + 1);
    try std.testing.expect(load(alloc, home, id) == null);
}

test "token pass memory: a FIFO in place of the file reads as no answer" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(alloc, &tmp);
    defer alloc.free(home);
    const root = try profile_paths.rootDir(alloc, home);
    defer alloc.free(root);
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), root);
    const path = try profile_paths.rootPath(alloc, home, &.{file_name});
    defer alloc.free(path);
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_z = try std.mem.printSentinel(&path_buf, "{s}", .{path}, 0);
    if (mkfifo(path_z, 0o600) != 0) return error.SkipZigTest;

    var id_buf: [token_pass.identity_len]u8 = undefined;
    const id = token_pass.identity(&id_buf, .api_key, "vck_example_key", null);
    try std.testing.expect(load(alloc, home, id) == null);
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "token pass memory: a saved-answers file reads and rewrites on fuzzed bytes" {
    // Each body with the least answer (no pass) and with has_pass.
    const tails: []const []const @import("fuzz_seed").Read = &.{ &.{}, &.{comptime @import("fuzz_seed").value(bool, true)} };
    const seeds = @import("fuzz_seed").slicesThen(.{
        "{\"teams\":{\"0123456789abcdef0123456789abcdef\":\"has_pass\"}}",
        "{\"teams\":{\"0123456789abcdef0123456789abcdef\":\"maybe\",\"x\":\"no_pass\"}}",
        "{\"teams\":[]}",
        "not json",
        "\xff\x00{",
    }, tails);
    try @import("fuzz_seed").expectSeedsReadWhole({}, fuzzSavedAnswers, &seeds);
    try std.testing.fuzz({}, fuzzSavedAnswers, .{ .corpus = &(seeds ++ @import("fuzz_corpus").token_pass_memory.*) });
}

test "every saved input of the token_pass_memory fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").token_pass_memory, max_file_bytes);
}

fn fuzzSavedAnswers(_: void, smith: *std.testing.Smith) anyerror!void {
    const alloc = std.testing.allocator;
    var buffer: [max_file_bytes]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    const id = "0123456789abcdef0123456789abcdef";
    _ = answerIn(alloc, bytes, id);
    const answer: token_pass.Answer = if (smith.value(bool)) .has_pass else .no_pass;
    const text = try encodeWith(alloc, bytes, id, answer);
    defer alloc.free(text);
    // What fx writes reads back with the new answer and stays within what
    // it reads.
    try std.testing.expectEqual(answer, answerIn(alloc, text, id).?);
    try std.testing.expect(text.len <= max_file_bytes);
}

fn savedPath(alloc: Allocator, home: []const u8) ![]u8 {
    return profile_paths.rootPath(alloc, home, &.{file_name});
}

fn permissionBits(path: []const u8) !u32 {
    const stat = try std.Io.Dir.cwd().statFile(io_mod.getIo(), path, .{ .follow_symlinks = false });
    return @intCast(stat.permissions.toMode() & 0o777);
}

test "token pass memory: the file is written private to the user" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(alloc, &tmp);
    defer alloc.free(home);
    var id_buf: [token_pass.identity_len]u8 = undefined;
    const id = token_pass.identity(&id_buf, .api_key, "vck_example_private", null);

    try save(alloc, home, id, .has_pass);
    const path = try savedPath(alloc, home);
    defer alloc.free(path);
    try std.testing.expectEqual(@as(u32, 0o600), try permissionBits(path));
}

test "token pass memory: a file an older fx left readable by others still loads and is saved private" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(alloc, &tmp);
    defer alloc.free(home);
    var first_buf: [token_pass.identity_len]u8 = undefined;
    const first = token_pass.identity(&first_buf, .api_key, "vck_example_older", null);
    var second_buf: [token_pass.identity_len]u8 = undefined;
    const second = token_pass.identity(&second_buf, .api_key, "vck_example_newer", null);

    try tmp.dir.createDirPath(io_mod.getIo(), ".fx");
    const older = try std.mem.concat(alloc, u8, &.{ "{\"teams\":{\"", first, "\":\"has_pass\"}}\n" });
    defer alloc.free(older);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = ".fx/" ++ file_name, .data = older, .flags = .{ .permissions = .fromMode(0o644) } });

    try std.testing.expectEqual(token_pass.Answer.has_pass, load(alloc, home, first).?);
    try save(alloc, home, second, .no_pass);
    try std.testing.expectEqual(token_pass.Answer.has_pass, load(alloc, home, first).?);
    const path = try savedPath(alloc, home);
    defer alloc.free(path);
    try std.testing.expectEqual(@as(u32, 0o600), try permissionBits(path));
}

test "token pass memory: a file with another hard link reads as no answer, and a save or forget leaves it as it is" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(alloc, &tmp);
    defer alloc.free(home);
    var first_buf: [token_pass.identity_len]u8 = undefined;
    const first = token_pass.identity(&first_buf, .api_key, "vck_example_linked", null);
    var second_buf: [token_pass.identity_len]u8 = undefined;
    const second = token_pass.identity(&second_buf, .api_key, "vck_example_other", null);

    try save(alloc, home, first, .has_pass);
    try std.Io.Dir.hardLink(tmp.dir, ".fx/" ++ file_name, tmp.dir, "elsewhere", io_mod.getIo(), .{});
    const linked = try tmp.dir.readFileAlloc(io_mod.getIo(), "elsewhere", alloc, .limited(max_file_bytes));
    defer alloc.free(linked);

    try std.testing.expect(load(alloc, home, first) == null);
    // A cache: the save skips the file, as does a sign-out's forget.
    try save(alloc, home, second, .no_pass);
    try forget(alloc, home, first);
    const after = try tmp.dir.readFileAlloc(io_mod.getIo(), "elsewhere", alloc, .limited(max_file_bytes));
    defer alloc.free(after);
    try std.testing.expectEqualStrings(linked, after);
    const in_place = try tmp.dir.readFileAlloc(io_mod.getIo(), ".fx/" ++ file_name, alloc, .limited(max_file_bytes));
    defer alloc.free(in_place);
    try std.testing.expectEqualStrings(linked, in_place);
}

/// The other writer holds the lock for at most its own few saves. A slow CI
/// disk can still outlast `store_file.lock_wait_ms` (2 s) across 16 back-to-back
/// writes; this wait outlasts the other writer on any disk.
const writer_lock_wait_ms: u64 = 60_000;

/// Writes `count` answers, each for its own team, starting at team `first`.
const ConcurrentWriter = struct {
    home: []const u8,
    first: usize,
    count: usize,
    failures: *std.atomic.Value(usize),

    fn run(self: ConcurrentWriter) void {
        for (self.first..self.first + self.count) |index| {
            var id_buf: [token_pass.identity_len]u8 = undefined;
            saveWaiting(std.heap.smp_allocator, self.home, writerTeam(&id_buf, index), .has_pass, writer_lock_wait_ms, null) catch {
                _ = self.failures.fetchAdd(1, .seq_cst);
            };
        }
    }
};

fn writerTeam(buf: *[token_pass.identity_len]u8, index: usize) []const u8 {
    var key_buf: [48]u8 = undefined;
    const key = std.mem.print(&key_buf, "vck_example_writer_{d}", .{index}) catch unreachable;
    return token_pass.identity(buf, .api_key, key, null);
}

test "token pass memory: two writers at once lose no team's answer" {
    const alloc = std.testing.allocator;
    const per_writer = max_teams / 2;
    const rounds = 20;
    for (0..rounds) |_| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try testHome(alloc, &tmp);
        defer alloc.free(home);
        var failures = std.atomic.Value(usize).init(0);
        const a = try std.Thread.spawn(.{}, ConcurrentWriter.run, .{ConcurrentWriter{ .home = home, .first = 0, .count = per_writer, .failures = &failures }});
        const b = try std.Thread.spawn(.{}, ConcurrentWriter.run, .{ConcurrentWriter{ .home = home, .first = per_writer, .count = per_writer, .failures = &failures }});
        a.join();
        b.join();
        try std.testing.expectEqual(@as(usize, 0), failures.load(.seq_cst));
        var lost: usize = 0;
        for (0..2 * per_writer) |index| {
            var id_buf: [token_pass.identity_len]u8 = undefined;
            if (load(alloc, home, writerTeam(&id_buf, index)) == null) lost += 1;
        }
        try std.testing.expectEqual(@as(usize, 0), lost);
    }
}

test "token pass memory: a save gives up while another fx holds the lock, and writes nothing" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(alloc, &tmp);
    defer alloc.free(home);
    var fx_dir = try openOrCreateProfile(home);
    defer fx_dir.close();
    var other = try io_mod.acquireTimedAdvisoryLock(&fx_dir, lock_name, 0);
    defer other.release();
    var id_buf: [token_pass.identity_len]u8 = undefined;
    const id = token_pass.identity(&id_buf, .api_key, "vck_example_waiting", null);
    try std.testing.expectError(error.LockBusy, save(alloc, home, id, .has_pass));
    try std.testing.expect(load(alloc, home, id) == null);
}

test "token pass memory: a save waits past brief multi-writer disk contention and keeps the answer" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(alloc, &tmp);
    defer alloc.free(home);
    var fx_dir = try openOrCreateProfile(home);
    defer fx_dir.close();

    var id_buf: [token_pass.identity_len]u8 = undefined;
    const id = token_pass.identity(&id_buf, .api_key, "vck_example_contended", null);

    var other = try io_mod.acquireTimedAdvisoryLock(&fx_dir, lock_name, 0);
    var released = false;
    defer if (!released) other.release();

    const Saver = struct {
        home: []const u8,
        id: []const u8,
        done: std.atomic.Value(bool) = .init(false),
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            save(std.heap.smp_allocator, self.home, self.id, .has_pass) catch |err| {
                self.err = err;
            };
            self.done.store(true, .release);
        }
    };

    var saver: Saver = .{ .home = home, .id = id };
    var sleeps = io_mod.lockSleeps();
    const thread = try std.Thread.spawn(.{}, Saver.run, .{&saver});

    // Hold the lock across 25 poll sleeps (~250 ms), longer than the old 200 ms
    // limit that dropped an answer when several writers synced on a busy disk.
    for (0..25) |_| {
        if (saver.done.load(.acquire)) break;
        if (!io_mod.lockSleptSince(sleeps, 200)) break;
        sleeps = io_mod.lockSleeps();
    }
    other.release();
    released = true;
    thread.join();

    try std.testing.expectEqual(@as(?anyerror, null), saver.err);
    try std.testing.expectEqual(token_pass.Answer.has_pass, load(alloc, home, id).?);
}

test "token pass memory: a sign-out removes the signed-out credential's answer and keeps every other" {
    const alloc = std.testing.allocator;
    const x = "0123456789abcdef0123456789abcdef";
    const y = "fedcba9876543210fedcba9876543210";
    const z = "00000000000000000000000000000000";
    const existing = "{\"teams\":{\"" ++ y ++ "\":\"no_pass\",\"" ++ x ++ "\":\"has_pass\",\"" ++ z ++ "\":\"has_pass\"}}";
    const text = (try encodeWithout(alloc, existing, x)).?;
    defer alloc.free(text);
    try std.testing.expect(answerIn(alloc, text, x) == null);
    try std.testing.expectEqual(token_pass.Answer.no_pass, answerIn(alloc, text, y).?);
    try std.testing.expectEqual(token_pass.Answer.has_pass, answerIn(alloc, text, z).?);
    // The others keep their order, oldest first.
    try std.testing.expect(std.mem.find(u8, text, y).? < std.mem.find(u8, text, z).?);
}

test "token pass memory: a sign-out of a credential with no answer, or over an empty or broken file, writes nothing" {
    const alloc = std.testing.allocator;
    const x = "0123456789abcdef0123456789abcdef";
    const y = "fedcba9876543210fedcba9876543210";
    for ([_][]const u8{
        "{\"teams\":{\"" ++ y ++ "\":\"has_pass\"}}",
        "{\"teams\":{}}",
        "",
        "not json",
        "[]",
        "{\"teams\":[]}",
    }) |existing| {
        try std.testing.expect((try encodeWithout(alloc, existing, x)) == null);
    }
}

test "token pass memory: forget removes one team's saved answer under the lock and keeps the others" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(alloc, &tmp);
    defer alloc.free(home);
    var gone_buf: [token_pass.identity_len]u8 = undefined;
    const gone = token_pass.identity(&gone_buf, .api_key, "vck_example_gone", null);
    var kept_buf: [token_pass.identity_len]u8 = undefined;
    const kept = token_pass.identity(&kept_buf, .api_key, "vck_example_kept", null);

    // No profile at all: nothing to forget, and nothing made.
    try forget(alloc, home, gone);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io_mod.getIo(), ".fx", .{}));

    try save(alloc, home, gone, .has_pass);
    try save(alloc, home, kept, .no_pass);
    try forget(alloc, home, gone);
    try std.testing.expect(load(alloc, home, gone) == null);
    try std.testing.expectEqual(token_pass.Answer.no_pass, load(alloc, home, kept).?);
    try forget(alloc, home, gone);
    try std.testing.expectEqual(token_pass.Answer.no_pass, load(alloc, home, kept).?);
}

test "token pass memory: forget waits past brief multi-writer disk contention and removes only that team's answer" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try testHome(alloc, &tmp);
    defer alloc.free(home);

    var gone_buf: [token_pass.identity_len]u8 = undefined;
    const gone = token_pass.identity(&gone_buf, .api_key, "vck_example_contended_gone", null);
    var kept_buf: [token_pass.identity_len]u8 = undefined;
    const kept = token_pass.identity(&kept_buf, .api_key, "vck_example_contended_kept", null);
    try save(alloc, home, gone, .has_pass);
    try save(alloc, home, kept, .no_pass);

    var fx_dir = try openOrCreateProfile(home);
    defer fx_dir.close();
    var other = try io_mod.acquireTimedAdvisoryLock(&fx_dir, lock_name, 0);
    var released = false;
    defer if (!released) other.release();

    const Forgetter = struct {
        home: []const u8,
        id: []const u8,
        done: std.atomic.Value(bool) = .init(false),
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            forget(std.heap.smp_allocator, self.home, self.id) catch |err| {
                self.err = err;
            };
            self.done.store(true, .release);
        }
    };

    var forgetter: Forgetter = .{ .home = home, .id = gone };
    var sleeps = io_mod.lockSleeps();
    const thread = try std.Thread.spawn(.{}, Forgetter.run, .{&forgetter});

    // Hold the lock across 25 poll sleeps (~250 ms), longer than the old 200 ms
    // limit that dropped sign-out cleanups on a busy disk.
    for (0..25) |_| {
        if (forgetter.done.load(.acquire)) break;
        if (!io_mod.lockSleptSince(sleeps, 200)) break;
        sleeps = io_mod.lockSleeps();
    }
    other.release();
    released = true;
    thread.join();

    try std.testing.expectEqual(@as(?anyerror, null), forgetter.err);
    try std.testing.expect(load(alloc, home, gone) == null);
    try std.testing.expectEqual(token_pass.Answer.no_pass, load(alloc, home, kept).?);
}
