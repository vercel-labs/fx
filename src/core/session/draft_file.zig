//! The text the person typed in the input box and did not send, kept for one
//! session in one small file, `draft.json`, in that session's own folder, so
//! a quit, a crash, or a restart loses none of it. It holds the box's text as
//! it is, as fx keeps a sent prompt: no masking. The file is the owner's
//! only (0600, in a 0700 folder), is replaced by an atomic rename, and a read
//! refuses one that is not a private regular file. It never reaches a trace,
//! a log line, a report, or an export: only its kind, size, and reason are
//! traced (`RULES.md` R3.8). A draft older than `max_age_ms` is dropped.
//!
//! This file does the I/O for one folder; the app decides when to call it.

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const json_decode = @import("../shared/json_decode.zig");

const Allocator = std.mem.Allocator;

pub const file_name = "draft.json";
const format_version: u32 = 1;
pub const max_age_ms: i64 = 30 * std.time.ms_per_day;
/// The most unsent inputs one draft names (R3.7). Each prompt fx gives back
/// to the box adds one, which leaves once the session log withdraws it.
pub const max_inputs = 16;

const Wire = struct {
    v: u32,
    saved_at_ms: i64,
    text: []const u8,
    /// `Draft.inputs`, left out when empty, so such a draft reads as one
    /// every release wrote.
    inputs: ?[]const u64 = null,
};

/// What a draft file keeps.
pub const Draft = struct {
    /// The box's text. Empty only while `inputs` names prompts the person
    /// cleared from the box, so a reopen does not bring them back.
    text: []const u8,
    /// The unsent inputs of the session log whose text the box holds, by id:
    /// a prompt fx gave back to the box, or one a reopen put there. A reopen
    /// takes each of them from the draft and none again from the log, so a
    /// crash between this file's write and the log's withdrawal shows each
    /// prompt once (`tests/tla/session/GiveBack.tla` OnceAfterReopen).
    inputs: []const u64 = &.{},
};

/// A draft read back. Owns its slices, from the allocator that read it.
pub const Kept = struct {
    text: []u8,
    inputs: []u64,

    pub fn deinit(self: Kept, alloc: Allocator) void {
        alloc.free(self.text);
        alloc.free(self.inputs);
    }
};

/// Replaces the draft in `dir` with `draft`, or removes it when it holds no
/// text and names no input. `io_mod.durableReplaceVerified` writes and
/// syncs it under a temporary name of its own and renames it over the old
/// one, so a crash leaves the old draft or the new one, never a part. `dir`
/// must be a folder only its owner can enter.
pub fn store(alloc: Allocator, io: std.Io, dir: *io_mod.VerifiedDir, draft: Draft, max_bytes: usize, now_ms: i64) !void {
    try io_mod.verifyPrivateDirectory(dir.dir);
    if (draft.text.len == 0 and draft.inputs.len == 0) return remove(io, dir.dir);
    if (draft.text.len > max_bytes or draft.inputs.len > max_inputs) return error.DraftTooLarge;
    const bytes = try encode(alloc, draft, now_ms);
    defer alloc.free(bytes);
    try io_mod.durableReplaceVerified(alloc, dir, file_name, bytes);
}

/// Removes the draft in `dir`, if any. A failure leaves a draft that the
/// next send or clear removes; it is traced by the caller, never shown.
pub fn remove(io: std.Io, dir: std.Io.Dir) void {
    dir.deleteFile(io, file_name) catch |err| switch (err) {
        error.FileNotFound => {},
        // The next store replaces it, and a load past its age drops it.
        else => {},
    };
}

pub const Loaded = union(enum) {
    none,
    /// Caller owns it.
    draft: Kept,
    /// Older than `max_age_ms`: removed.
    expired,
    /// Not a private regular file in a private folder, or not one fx wrote:
    /// left as it is.
    refused,
};

/// The draft in `dir`. A folder others can enter, or a file that is not the
/// owner's alone, is not a regular file, or does not read as one fx wrote, is
/// refused and never shown. A read that fails, for lack of memory too, is an
/// error, never `.refused`: the file can hold a good draft, which the caller
/// must not write over.
pub fn load(alloc: Allocator, io: std.Io, dir: *io_mod.VerifiedDir, max_bytes: usize, now_ms: i64) !Loaded {
    io_mod.verifyPrivateDirectory(dir.dir) catch return .refused;
    var file = dir.dir.openFile(io, file_name, .{ .mode = .read_only, .allow_directory = false, .follow_symlinks = false, .resolve_beneath = true }) catch |err| switch (err) {
        error.FileNotFound => return .none,
        error.SymLinkLoop, error.IsDir, error.NotDir => return .refused,
        else => return err,
    };
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.nlink != 1 or stat.permissions.toMode() & 0o777 != 0o600) return .refused;
    // The JSON escapes of the text fit in six bytes for each of its bytes.
    const limit = max_bytes *| 6 +| 128;
    if (stat.size > limit) return .refused;
    var reader = file.reader(io, &.{});
    const bytes = reader.interface.allocRemaining(alloc, .limited(limit)) catch |err| switch (err) {
        error.StreamTooLong => return .refused,
        error.OutOfMemory, error.ReadFailed => return err,
    };
    defer alloc.free(bytes);
    const decoded = decode(alloc, bytes, max_bytes, now_ms) catch |err| switch (err) {
        error.BadDraft => return .refused,
        error.OutOfMemory => return err,
    };
    switch (decoded) {
        .expired => remove(io, dir.dir),
        else => {},
    }
    return decoded;
}

pub const DecodeError = error{BadDraft} || Allocator.Error;

/// Reads a draft's bytes. Pure, so it is fuzzed on its own.
pub fn decode(alloc: Allocator, bytes: []const u8, max_bytes: usize, now_ms: i64) DecodeError!Loaded {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const wire = json_decode.parseFromSliceLeaky(Wire, arena.allocator(), bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadDraft,
    };
    if (wire.v != format_version) return error.BadDraft;
    const inputs = wire.inputs orelse &.{};
    if (inputs.len > max_inputs) return error.BadDraft;
    if ((wire.text.len == 0 and inputs.len == 0) or wire.text.len > max_bytes) return error.BadDraft;
    if (!std.unicode.utf8ValidateSlice(wire.text)) return error.BadDraft;
    // The box takes no control characters but line breaks and tabs, so a
    // draft with one, C1 controls such as the 8-bit CSI included, is not
    // fx's, and none reaches the screen (`RULES.md` R4.6).
    var codepoints = std.unicode.Utf8View.initUnchecked(wire.text).iterator();
    while (codepoints.nextCodepoint()) |codepoint| switch (codepoint) {
        '\n', '\t' => {},
        0...8, 11...31, 127...159 => return error.BadDraft,
        else => {},
    };
    if (now_ms -| wire.saved_at_ms > max_age_ms) return .expired;
    const text = try alloc.dupe(u8, wire.text);
    errdefer alloc.free(text);
    return .{ .draft = .{ .text = text, .inputs = try alloc.dupe(u64, inputs) } };
}

fn encode(alloc: Allocator, draft: Draft, now_ms: i64) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const wire: Wire = .{
        .v = format_version,
        .saved_at_ms = now_ms,
        .text = draft.text,
        .inputs = if (draft.inputs.len > 0) draft.inputs else null,
    };
    std.json.Stringify.value(wire, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

const testing = std.testing;
const test_max_bytes: usize = 1024;

/// A session folder as fx makes one: 0700, in a test's own folder.
const PrivateFolder = struct {
    tmp: testing.TmpDir,
    dir: io_mod.VerifiedDir,

    fn init() !PrivateFolder {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDir(testing.io, "session", std.Io.File.Permissions.fromMode(0o700));
        const dir = try tmp.dir.openDir(testing.io, "session", .{ .iterate = true });
        return .{ .tmp = tmp, .dir = .{ .dir = dir } };
    }

    fn deinit(self: *PrivateFolder) void {
        self.dir.close();
        self.tmp.cleanup();
    }

    fn storeText(self: *PrivateFolder, text: []const u8, max_bytes: usize, now_ms: i64) !void {
        return store(testing.allocator, testing.io, &self.dir, .{ .text = text }, max_bytes, now_ms);
    }

    fn loadText(self: *PrivateFolder, now_ms: i64) !Loaded {
        return load(testing.allocator, testing.io, &self.dir, test_max_bytes, now_ms);
    }
};

test "a stored draft reads back as it was typed, keys included, from a 0600 file" {
    var tmp = try PrivateFolder.init();
    defer tmp.deinit();
    const typed = "fix the bug \u{e9}\nmy key is sk-test-123 \"quoted\"";
    try tmp.storeText(typed, test_max_bytes, 1_000);
    const stat = try tmp.dir.dir.statFile(testing.io, file_name, .{});
    try testing.expectEqual(@as(u32, 0o600), stat.permissions.toMode() & 0o777);
    const loaded = try tmp.loadText(2_000);
    defer if (loaded == .draft) loaded.draft.deinit(testing.allocator);
    try testing.expectEqualStrings(typed, loaded.draft.text);
    try testing.expectEqual(@as(usize, 0), loaded.draft.inputs.len);
    // A draft that names no input is written as every release wrote one.
    const bytes = try tmp.dir.dir.readFileAlloc(testing.io, file_name, testing.allocator, .limited(4096));
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.find(u8, bytes, "inputs") == null);
    // No temporary file is left behind.
    var names = tmp.dir.dir.iterate();
    var count: usize = 0;
    while (try names.next(testing.io)) |entry| : (count += 1) try testing.expectEqualStrings(file_name, entry.name);
    try testing.expectEqual(@as(usize, 1), count);
}

test "storing empty text removes the draft, and a removed draft loads as none" {
    var tmp = try PrivateFolder.init();
    defer tmp.deinit();
    try tmp.storeText("half typed", test_max_bytes, 1_000);
    try tmp.storeText("", test_max_bytes, 1_100);
    try testing.expectEqual(Loaded.none, try tmp.loadText(1_200));
    remove(testing.io, tmp.dir.dir);
}

test "a draft older than thirty days is dropped and removed" {
    var tmp = try PrivateFolder.init();
    defer tmp.deinit();
    try tmp.storeText("old words", test_max_bytes, 0);
    try testing.expectEqual(Loaded.expired, try tmp.loadText(max_age_ms + 1));
    try testing.expectError(error.FileNotFound, tmp.dir.dir.statFile(testing.io, file_name, .{}));
}

test "a draft file others can read, or a folder others can enter, is refused" {
    var tmp = try PrivateFolder.init();
    defer tmp.deinit();
    try tmp.storeText("secret plan", test_max_bytes, 1_000);
    var file = try tmp.dir.dir.openFile(testing.io, file_name, .{ .mode = .read_write });
    try file.setPermissions(testing.io, std.Io.File.Permissions.fromMode(0o644));
    file.close(testing.io);
    try testing.expectEqual(Loaded.refused, try tmp.loadText(2_000));

    try tmp.storeText("private again", test_max_bytes, 3_000);
    try tmp.dir.dir.setPermissions(testing.io, std.Io.File.Permissions.fromMode(0o755));
    try testing.expectEqual(Loaded.refused, try tmp.loadText(3_100));
    try testing.expectError(error.PrivateStatePermissionsUnsupported, tmp.storeText("more", test_max_bytes, 3_200));
}

test "a draft that holds an escape sequence is not fx's and is refused" {
    try testing.expectError(error.BadDraft, decode(testing.allocator, "{\"v\":1,\"saved_at_ms\":0,\"text\":\"\\u001b[2J\"}", test_max_bytes, 1));
    // C1 controls too: U+009B is the 8-bit CSI, and U+0085 a line break the box never takes.
    try testing.expectError(error.BadDraft, decode(testing.allocator, "{\"v\":1,\"saved_at_ms\":0,\"text\":\"a\\u009b2Jb\"}", test_max_bytes, 1));
    try testing.expectError(error.BadDraft, decode(testing.allocator, "{\"v\":1,\"saved_at_ms\":0,\"text\":\"a\u{85}b\"}", test_max_bytes, 1));
    // The characters right after them are text.
    const kept = try decode(testing.allocator, "{\"v\":1,\"saved_at_ms\":0,\"text\":\"\u{a0}\u{e9}\"}", test_max_bytes, 1);
    defer kept.draft.deinit(testing.allocator);
    try testing.expectEqualStrings("\u{a0}\u{e9}", kept.draft.text);
}

/// Reads back the draft a test stored, as the saver's open does.
fn loadStoredDraft(alloc: Allocator, dir: *io_mod.VerifiedDir) anyerror!void {
    switch (try load(alloc, testing.io, dir, test_max_bytes, 2_000)) {
        .draft => |kept| kept.deinit(alloc),
        .none, .expired, .refused => return error.TestExpectedDraft,
    }
}

test "a draft read that runs out of memory fails, and never reads as a draft fx did not write" {
    var tmp = try PrivateFolder.init();
    defer tmp.deinit();
    try tmp.storeText("kept words", test_max_bytes, 1_000);
    try @import("../shared/testing_allocator.zig").expectEachAllocationFailureReturned(loadStoredDraft, .{&tmp.dir});
}

test "a draft names the unsent inputs its text holds, and with no text keeps only them" {
    var tmp = try PrivateFolder.init();
    defer tmp.deinit();
    try store(testing.allocator, testing.io, &tmp.dir, .{ .text = "  given back\n", .inputs = &.{ 7, 9 } }, test_max_bytes, 1_000);
    const loaded = try tmp.loadText(1_100);
    defer if (loaded == .draft) loaded.draft.deinit(testing.allocator);
    try testing.expectEqualStrings("  given back\n", loaded.draft.text);
    try testing.expectEqualSlices(u64, &.{ 7, 9 }, loaded.draft.inputs);

    // The person cleared the box: the draft still names the prompts it took,
    // so a reopen does not bring them back from the log.
    try store(testing.allocator, testing.io, &tmp.dir, .{ .text = "", .inputs = &.{7} }, test_max_bytes, 1_200);
    const cleared = try tmp.loadText(1_300);
    defer if (cleared == .draft) cleared.draft.deinit(testing.allocator);
    try testing.expectEqualStrings("", cleared.draft.text);
    try testing.expectEqualSlices(u64, &.{7}, cleared.draft.inputs);

    // A draft an older fx wrote names none.
    const older = try decode(testing.allocator, "{\"v\":1,\"saved_at_ms\":0,\"text\":\"typed\"}", test_max_bytes, 1);
    defer older.draft.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), older.draft.inputs.len);
}

test "a draft that names more inputs than one box can hold is not fx's" {
    var many: [max_inputs + 1]u64 = undefined;
    for (&many, 1..) |*id, value| id.* = value;
    var tmp = try PrivateFolder.init();
    defer tmp.deinit();
    try testing.expectError(error.DraftTooLarge, store(testing.allocator, testing.io, &tmp.dir, .{ .text = "x", .inputs = &many }, test_max_bytes, 1_000));
    try testing.expectError(error.BadDraft, decode(testing.allocator, "{\"v\":1,\"saved_at_ms\":0,\"text\":\"x\",\"inputs\":[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17]}", test_max_bytes, 1));
    // An id that is not a whole positive number is not fx's either.
    try testing.expectError(error.BadDraft, decode(testing.allocator, "{\"v\":1,\"saved_at_ms\":0,\"text\":\"x\",\"inputs\":[-1]}", test_max_bytes, 1));
}

test "a draft past the input limit is not stored" {
    var tmp = try PrivateFolder.init();
    defer tmp.deinit();
    try testing.expectError(error.DraftTooLarge, tmp.storeText("12345", 4, 1_000));
}

test "a draft file reads on fuzzed bytes without trusting them" {
    try testing.fuzz({}, fuzzDecode, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "{}",
            "{\"v\":1,\"saved_at_ms\":0,\"text\":\"hello\"}",
            "{\"v\":1,\"saved_at_ms\":0,\"text\":\"\"}",
            "{\"v\":2,\"saved_at_ms\":0,\"text\":\"hello\"}",
            "{\"v\":1,\"saved_at_ms\":-9223372036854775808,\"text\":\"x\"}",
            "{\"v\":1,\"saved_at_ms\":0,\"text\":\"\\u001b[2J\"}",
            "{\"v\":1,\"saved_at_ms\":0,\"text\":[255]}",
            "{\"v\":1,\"saved_at_ms\":0,\"text\":\"\",\"inputs\":[7]}",
            "{\"v\":1,\"saved_at_ms\":0,\"text\":\"x\",\"inputs\":[-1]}",
        }) ++ @import("fuzz_corpus").draft_file.*),
    });
}

test "every saved input of the draft_file fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").draft_file, fuzz_buffer_bytes);
}

/// The most bytes of an input that `fuzzDecode` reads. A saved input past it
/// reads as empty.
const fuzz_buffer_bytes = 512;

fn fuzzDecode(_: void, smith: *testing.Smith) !void {
    var buffer: [fuzz_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const decoded = decode(testing.allocator, buffer[0..len], 64, 0) catch return;
    switch (decoded) {
        .draft => |kept| {
            defer kept.deinit(testing.allocator);
            const text = kept.text;
            try testing.expect((text.len > 0 or kept.inputs.len > 0) and text.len <= 64 and kept.inputs.len <= max_inputs);
            try testing.expect(std.unicode.utf8ValidateSlice(text));
            var codepoints = std.unicode.Utf8View.initUnchecked(text).iterator();
            while (codepoints.nextCodepoint()) |codepoint| try testing.expect(codepoint == '\n' or codepoint == '\t' or (codepoint >= 32 and !(codepoint >= 127 and codepoint <= 159)));
        },
        .none, .expired, .refused => {},
    }
}
