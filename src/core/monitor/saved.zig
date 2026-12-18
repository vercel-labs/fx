//! The monitors a session had running, saved in the profile as
//! `monitors/<session-id>.json`, so when that session reopens after a quit,
//! session switch, `/close`, Ctrl+G relaunch, or crash, fx can tell the agent
//! which ones were running. fx never runs a saved command by itself: starting a
//! command is the agent's action and goes through the permission rules, so the
//! saved record only builds the note the agent reads. A missing or damaged
//! file means no monitors were running.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const text_utils = @import("../shared/text_utils.zig");
const regex = @import("../regex/regex.zig");

const Allocator = std.mem.Allocator;

const folder_name = "monitors";
const max_file_bytes: usize = 96 * 1024;
const max_entries: usize = 16;
const max_text_bytes: usize = 4096;
const max_id_bytes: usize = 64;
const max_every_bytes: usize = 32;

/// The longest command a monitor may start with, so the record holds it whole.
pub const max_command_bytes: usize = max_text_bytes;

/// The longest reminder prompt a monitor may start with.
pub const max_prompt_bytes: usize = max_text_bytes;

pub const Entry = struct {
    id: []const u8 = "",
    label: []const u8,
    command: []const u8 = "",
    until: ?[]const u8 = null,
    every: ?[]const u8 = null,
    prompt: ?[]const u8 = null,
    next_run_ms: ?i64 = null,
};

/// Monitors read back from a record. Strings live in `arena`.
pub const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    next_id: u64 = 1,
    entries: []Entry,

    pub fn deinit(self: *Loaded) void {
        self.arena.deinit();
    }
};

pub const id_prefix = "monitor-";
pub const legacy_id_prefix = "mon-";

/// Returns the positive number from a current or legacy monitor ID, or null
/// for any other string such as an older `shell-N` ID.
pub fn parseMonitorNumber(id: []const u8) ?u64 {
    const digits = if (std.mem.startsWith(u8, id, id_prefix))
        id[id_prefix.len..]
    else if (std.mem.startsWith(u8, id, legacy_id_prefix))
        id[legacy_id_prefix.len..]
    else
        return null;
    if (digits.len == 0 or digits.len > 20) return null;
    for (digits) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
    }
    const number = std.fmt.parseInt(u64, digits, 10) catch return null;
    if (number == 0) return null;
    return number;
}

/// The record's path, or an error when `session_id` is not a plain id, so a
/// session id can never name another folder.
fn recordPath(alloc: Allocator, home: []const u8, session_id: []const u8) ![]u8 {
    if (session_id.len == 0 or session_id.len > 64) return error.InvalidSessionId;
    for (session_id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return error.InvalidSessionId;
    }
    const name = try fmt_rt.allocPrint(alloc, "{s}.json", .{session_id});
    defer alloc.free(name);
    return profile_paths.rootPath(alloc, home, &.{ folder_name, name });
}

/// Saves `entries` and `next_id` as the session's record, or removes the record
/// when there are no active monitors.
pub fn save(alloc: Allocator, home: []const u8, session_id: []const u8, next_id: u64, entries: []const Entry) !void {
    const path = try recordPath(alloc, home, session_id);
    defer alloc.free(path);
    if (entries.len == 0) return remove(path);
    const text = try encode(alloc, next_id, entries);
    defer alloc.free(text);
    const folder = try profile_paths.rootPath(alloc, home, &.{folder_name});
    defer alloc.free(folder);
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), folder);
    try io_mod.writeFileAtomic(alloc, path, text);
}

/// Removes the session's record. A record that is already gone is fine.
pub fn clear(alloc: Allocator, home: []const u8, session_id: []const u8) void {
    const path = recordPath(alloc, home, session_id) catch return;
    defer alloc.free(path);
    remove(path) catch |err| debug_trace.logf("monitor", "event=record_clear_failed err={s}", .{@errorName(err)});
}

fn remove(path: []const u8) !void {
    std.Io.Dir.cwd().deleteFile(io_mod.getIo(), path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

/// The monitors the session's record holds, or null when it holds none or
/// cannot be read.
pub fn load(alloc: Allocator, home: []const u8, session_id: []const u8) ?Loaded {
    const path = recordPath(alloc, home, session_id) catch return null;
    defer alloc.free(path);
    // A FIFO or device in its place must not stall the restart, so only an
    // existing regular file opens.
    var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), path, .no_follow) catch |err| {
        if (err != error.FileNotFound) debug_trace.logf("monitor", "event=record_unreadable err={s}", .{@errorName(err)});
        return null;
    };
    defer file.close(io_mod.getIo());
    const bytes = io_mod.readFileToEnd(alloc, &file, max_file_bytes + 1) catch |err| {
        debug_trace.logf("monitor", "event=record_unreadable err={s}", .{@errorName(err)});
        return null;
    };
    defer alloc.free(bytes);
    return decode(alloc, bytes);
}

/// The record's text. Caller owns the result.
fn encode(alloc: Allocator, next_id: u64, entries: []const Entry) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    try json.beginObject();
    var min_next: u64 = @max(next_id, 1);
    const bounded = entries[0..@min(entries.len, max_entries)];
    for (bounded) |entry| {
        if (parseMonitorNumber(entry.id)) |number| min_next = @max(min_next, number +| 1);
    }
    try json.objectField("next_id");
    try json.write(min_next);
    try json.objectField("monitors");
    try json.beginArray();
    for (bounded) |entry| {
        try json.beginObject();
        const capped_id = cappedTo(entry.id, max_id_bytes);
        if (capped_id.len > 0) {
            try json.objectField("id");
            try json.write(capped_id);
        }
        try json.objectField("label");
        try json.write(capped(entry.label));
        if (entry.command.len > 0) {
            try json.objectField("command");
            try json.write(capped(entry.command));
        }
        if (entry.until) |pattern| {
            const capped_until = cappedTo(pattern, regex.max_pattern_bytes);
            if (capped_until.len > 0) {
                try json.objectField("until");
                try json.write(capped_until);
            }
        }
        if (entry.every) |every| {
            const capped_every = cappedTo(every, max_every_bytes);
            if (capped_every.len > 0) {
                try json.objectField("every");
                try json.write(capped_every);
            }
        }
        if (entry.prompt) |prompt| {
            const capped_prompt = capped(prompt);
            if (capped_prompt.len > 0) {
                try json.objectField("prompt");
                try json.write(capped_prompt);
            }
        }
        if (entry.next_run_ms) |next_run| {
            if (next_run > 0) {
                try json.objectField("next_run_ms");
                try json.write(next_run);
            }
        }
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
    return out.toOwnedSlice();
}

/// The monitors `bytes` holds, or null when it holds none or is not a
/// record. An entry without a command is skipped. Older records without
/// `next_id`, `id`, or `until` (or with `shell-N` ids) stay readable (R3.5).
fn decode(alloc: Allocator, bytes: []const u8) ?Loaded {
    var loaded: Loaded = .{ .arena = .init(alloc), .entries = &.{} };
    const arena = loaded.arena.allocator();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch {
        debug_trace.logf("monitor", "event=record_ignored reason=malformed", .{});
        loaded.arena.deinit();
        return null;
    };
    if (root != .object) return discard(&loaded);
    var next_id: u64 = 1;
    if (root.object.get("next_id")) |value| {
        if (value == .integer and value.integer > 0) {
            next_id = @intCast(value.integer);
        }
    }
    const list = root.object.get("monitors") orelse return discard(&loaded);
    if (list != .array) return discard(&loaded);
    var entries: std.ArrayList(Entry) = .empty;
    for (list.array.items) |item| {
        if (entries.items.len >= max_entries) break;
        if (item != .object) continue;
        const command = textField(item.object, "command", max_text_bytes) orelse "";
        const every_raw = textField(item.object, "every", max_every_bytes);
        const every = if (every_raw) |value| (if (value.len > 0) value else null) else null;
        const prompt_raw = textField(item.object, "prompt", max_text_bytes);
        const prompt = if (prompt_raw) |value| (if (value.len > 0) value else null) else null;
        // Every entry needs either a command or a reminder prompt with `every`.
        if (command.len == 0 and (prompt == null or every == null)) continue;
        const id = textField(item.object, "id", max_id_bytes) orelse "";
        if (parseMonitorNumber(id)) |number| {
            next_id = @max(next_id, number +| 1);
        }
        const until_raw = textField(item.object, "until", regex.max_pattern_bytes);
        const until = if (until_raw) |pattern| (if (pattern.len > 0) pattern else null) else null;
        const next_run_ms: ?i64 = if (item.object.get("next_run_ms")) |value|
            (if (value == .integer and value.integer > 0) value.integer else null)
        else
            null;
        entries.append(arena, .{
            .id = id,
            .label = textField(item.object, "label", max_text_bytes) orelse "",
            .command = command,
            .until = until,
            .every = every,
            .prompt = prompt,
            .next_run_ms = next_run_ms,
        }) catch return discard(&loaded);
    }
    if (entries.items.len == 0) return discard(&loaded);
    loaded.next_id = next_id;
    loaded.entries = entries.items;
    return loaded;
}

fn discard(loaded: *Loaded) ?Loaded {
    loaded.arena.deinit();
    return null;
}

fn textField(object: std.json.ObjectMap, name: []const u8, limit: usize) ?[]const u8 {
    const value = object.get(name) orelse return null;
    if (value != .string) return null;
    return cappedTo(value.string, limit);
}

/// `text` cut to the cap on a character boundary, so a cut never splits a
/// UTF-8 sequence.
fn capped(text: []const u8) []const u8 {
    return cappedTo(text, max_text_bytes);
}

fn cappedTo(text: []const u8, limit: usize) []const u8 {
    return text[0..text_utils.utf8BackwardBoundary(text, @min(text.len, limit))];
}

/// What the agent reads when a session reopens with saved monitors: which ones
/// were running before it closed, and that it may start them again. The
/// commands are quoted as data in one JSON string, never as instructions.
/// Caller owns the result.
pub fn note(alloc: Allocator, entries: []const Entry) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    out.writer.writeAll("These monitors were running in this session before it closed and were stopped. After a crash a command may still be running, so check before you start one again. Start them again with the monitor tool if you still need them:\n") catch return error.OutOfMemory;
    for (entries) |entry| {
        out.writer.writeAll("- ") catch return error.OutOfMemory;
        std.json.Stringify.value(.{
            .id = if (entry.id.len > 0) entry.id else null,
            .label = entry.label,
            .command = if (entry.command.len > 0) entry.command else null,
            .every = entry.every,
            .prompt = entry.prompt,
            .until = entry.until,
            .next_run_ms = entry.next_run_ms,
        }, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
        out.writer.writeByte('\n') catch return error.OutOfMemory;
    }
    return out.toOwnedSlice();
}

test "a record an fx that named monitors after their label saved still reads into the restart note" {
    const alloc = std.testing.allocator;
    const text = "{\"monitors\":[{\"id\":\"fx-main-ci\",\"label\":\"fx main CI\",\"command\":\"gh pr checks 9 --watch\"},{\"id\":\"1-415-867-5309-call-back\",\"label\":\"+1 415 867 5309 call back\",\"every\":\"1d\",\"prompt\":\"+1 415 867 5309 call back\"}]}";
    var loaded = decode(alloc, text).?;
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 2), loaded.entries.len);
    // Non-numeric IDs leave the counter at its starting value.
    try std.testing.expectEqual(@as(u64, 1), loaded.next_id);
    const restart = try note(alloc, loaded.entries);
    defer alloc.free(restart);
    try std.testing.expect(std.mem.find(u8, restart, "fx main CI") != null);
}

test "a record reads back what was saved" {
    const text = try encode(std.testing.allocator, 4, &.{
        .{ .id = "mon-1", .label = "ci", .command = "gh pr checks 9 --watch", .until = "merged" },
        .{ .id = "monitor-2", .label = "log \"a\"", .command = "tail -f build.log" },
    });
    defer std.testing.allocator.free(text);
    var loaded = decode(std.testing.allocator, text).?;
    defer loaded.deinit();
    try std.testing.expectEqual(@as(u64, 4), loaded.next_id);
    try std.testing.expectEqual(@as(usize, 2), loaded.entries.len);
    try std.testing.expectEqualStrings("mon-1", loaded.entries[0].id);
    try std.testing.expectEqualStrings("ci", loaded.entries[0].label);
    try std.testing.expectEqualStrings("merged", loaded.entries[0].until.?);
    try std.testing.expectEqualStrings("monitor-2", loaded.entries[1].id);
    try std.testing.expectEqualStrings("tail -f build.log", loaded.entries[1].command);
    try std.testing.expectEqualStrings("log \"a\"", loaded.entries[1].label);
    try std.testing.expect(loaded.entries[1].until == null);
}

test "a saved record keeps next_id, mon-N ids, and until, and reads old shell-N records" {
    const alloc = std.testing.allocator;
    const text = try encode(alloc, 1, &.{
        .{ .id = "mon-3", .label = "PR 123", .command = "gh pr checks 123 --watch", .until = "merged" },
    });
    defer alloc.free(text);
    var loaded = decode(alloc, text).?;
    defer loaded.deinit();
    try std.testing.expectEqual(@as(u64, 4), loaded.next_id);
    try std.testing.expectEqualStrings("mon-3", loaded.entries[0].id);
    try std.testing.expectEqualStrings("merged", loaded.entries[0].until.?);

    const legacy = "{\"monitors\":[{\"id\":\"shell-2\",\"label\":\"ci\",\"command\":\"tail -f log\"}]}";
    var old = decode(alloc, legacy).?;
    defer old.deinit();
    try std.testing.expectEqual(@as(u64, 1), old.next_id);
    try std.testing.expectEqualStrings("shell-2", old.entries[0].id);
    try std.testing.expect(old.entries[0].until == null);
    try std.testing.expectEqualStrings("ci", old.entries[0].label);
    try std.testing.expectEqualStrings("tail -f log", old.entries[0].command);

    const oldest = "{\"monitors\":[{\"label\":\"ci\",\"command\":\"tail -f log\"}]}";
    var oldest_loaded = decode(alloc, oldest).?;
    defer oldest_loaded.deinit();
    try std.testing.expectEqual(@as(u64, 1), oldest_loaded.next_id);
    try std.testing.expectEqualStrings("", oldest_loaded.entries[0].id);
    try std.testing.expect(oldest_loaded.entries[0].until == null);
}

test "parseMonitorNumber parses positive monitor IDs in both formats" {
    try std.testing.expectEqual(@as(?u64, 42), parseMonitorNumber("monitor-42"));
    try std.testing.expectEqual(@as(?u64, null), parseMonitorNumber("monitor-0"));
    try std.testing.expectEqual(@as(?u64, null), parseMonitorNumber("monitor-1x"));
    try std.testing.expectEqual(@as(?u64, 1), parseMonitorNumber("mon-1"));
    try std.testing.expectEqual(@as(?u64, 42), parseMonitorNumber("mon-42"));
    try std.testing.expectEqual(@as(?u64, null), parseMonitorNumber("mon-0"));
    try std.testing.expectEqual(@as(?u64, null), parseMonitorNumber("mon-"));
    try std.testing.expectEqual(@as(?u64, null), parseMonitorNumber("mon--1"));
    try std.testing.expectEqual(@as(?u64, null), parseMonitorNumber("mon-1a"));
    try std.testing.expectEqual(@as(?u64, null), parseMonitorNumber("shell-3"));
}

test "a text cut at the cap never splits a character" {
    const alloc = std.testing.allocator;
    // Byte 4096 falls inside the two bytes of "é".
    const long = text_utils.repeat("a", max_text_bytes - 1) ++ "\u{e9}b";
    const text = try encode(alloc, 1, &.{.{ .label = long, .command = long }});
    defer alloc.free(text);
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    var loaded = decode(alloc, text).?;
    defer loaded.deinit();
    try std.testing.expectEqualStrings(long[0 .. max_text_bytes - 1], loaded.entries[0].command);
    try std.testing.expectEqualStrings(long[0 .. max_text_bytes - 1], loaded.entries[0].label);

    // A record written by hand with a longer command is cut the same way.
    var record: std.ArrayList(u8) = .empty;
    defer record.deinit(alloc);
    try record.print(alloc, "{{\"monitors\":[{{\"command\":\"{s}\"}}]}}", .{long});
    var read = decode(alloc, record.items).?;
    defer read.deinit();
    try std.testing.expect(std.unicode.utf8ValidateSlice(read.entries[0].command));
    try std.testing.expectEqual(max_text_bytes - 1, read.entries[0].command.len);
}

test "a damaged record means no monitors" {
    for ([_][]const u8{ "", "not json", "[]", "{}", "{\"monitors\":3}", "{\"monitors\":[]}", "{\"monitors\":[{\"label\":\"x\"}]}", "{\"monitors\":[7,null]}" }) |bytes| {
        try std.testing.expect(decode(std.testing.allocator, bytes) == null);
    }
}

test "a record keeps at most the cap and skips an entry with no command" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    try text.appendSlice(std.testing.allocator, "{\"monitors\":[{\"label\":\"none\"}");
    for (0..40) |index| try text.print(std.testing.allocator, ",{{\"label\":\"m{d}\",\"command\":\"true\"}}", .{index});
    try text.appendSlice(std.testing.allocator, "]}");
    var loaded = decode(std.testing.allocator, text.items).?;
    defer loaded.deinit();
    try std.testing.expectEqual(max_entries, loaded.entries.len);
    try std.testing.expectEqualStrings("m0", loaded.entries[0].label);
}

test "a session id that is not a plain id names no record" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.InvalidSessionId, recordPath(alloc, "/Users/example", ""));
    try std.testing.expectError(error.InvalidSessionId, recordPath(alloc, "/Users/example", "../sessions"));
    try std.testing.expectError(error.InvalidSessionId, recordPath(alloc, "/Users/example", "a/b"));
    const path = try recordPath(alloc, "/Users/example", "Ab-12_xyz");
    defer alloc.free(path);
    try std.testing.expect(std.mem.endsWith(u8, path, "/monitors/Ab-12_xyz.json"));
}

test "the note quotes each command, id, and until as data" {
    const text = try note(std.testing.allocator, &.{.{ .id = "mon-2", .label = "ci", .command = "echo \"hi\"\nrm -rf x", .until = "done" }});
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.find(u8, text, "Start them again") != null);
    try std.testing.expect(std.mem.find(u8, text, "\"id\":\"mon-2\"") != null);
    try std.testing.expect(std.mem.find(u8, text, "\"until\":\"done\"") != null);
    try std.testing.expect(std.mem.find(u8, text, "\"command\":\"echo \\\"hi\\\"\\nrm -rf x\"") != null);
    // One line for the lead and one for the entry.
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "\n"));
}

test "a saved record is loaded, then cleared when the monitors end" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try save(alloc, home, "abc123", 3, &.{.{ .id = "mon-2", .label = "ci", .command = "true", .until = "ok" }});
    var loaded = load(alloc, home, "abc123").?;
    defer loaded.deinit();
    try std.testing.expectEqual(@as(u64, 3), loaded.next_id);
    try std.testing.expectEqualStrings("mon-2", loaded.entries[0].id);
    try std.testing.expectEqualStrings("ok", loaded.entries[0].until.?);
    try std.testing.expect(load(alloc, home, "other") == null);
    try save(alloc, home, "abc123", 3, &.{});
    try std.testing.expect(load(alloc, home, "abc123") == null);
    // Clearing what is gone is fine.
    clear(alloc, home, "abc123");
}

test "a record of exactly max_file_bytes is loaded, and one byte more is not" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try save(alloc, home, "abc123", 3, &.{.{ .id = "mon-2", .label = "ci", .command = "true" }});
    const path = try recordPath(alloc, home, "abc123");
    defer alloc.free(path);
    const saved = try std.Io.Dir.cwd().readFileAlloc(io_mod.getIo(), path, alloc, .limited(max_file_bytes));
    defer alloc.free(saved);
    const text = try alloc.alloc(u8, max_file_bytes + 1);
    defer alloc.free(text);
    @memcpy(text[0..saved.len], saved);
    @memset(text[saved.len..], ' ');

    try io_mod.writeFileAtomic(alloc, path, text[0..max_file_bytes]);
    var loaded = load(alloc, home, "abc123") orelse return error.TestUnexpectedResult;
    defer loaded.deinit();
    try std.testing.expectEqualStrings("mon-2", loaded.entries[0].id);

    try io_mod.writeFileAtomic(alloc, path, text);
    try std.testing.expect(load(alloc, home, "abc123") == null);
}

test "a monitor record reads on fuzzed bytes and what it saves reads back" {
    try std.testing.fuzz({}, fuzzRecord, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"monitors\":[{\"label\":\"ci\",\"command\":\"gh pr checks 1 --watch\"}]}",
            "{\"next_id\":5,\"monitors\":[{\"id\":\"mon-4\",\"label\":\"pr\",\"command\":\"gh pr checks 1 --watch\",\"until\":\"merged\"}]}",
            "{\"monitors\":[{\"id\":\"shell-2\",\"label\":\"old\",\"command\":\"tail -f log\"}]}",
            "{\"monitors\":[{\"label\":3,\"command\":\"x\"},{\"command\":\"\"}]}",
            "{\"monitors\":{}}",
            "not json",
            "\xff\x00{",
        }) ++ @import("fuzz_corpus").monitor_record.*),
    });
}

test "every saved input of the monitor_record fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").monitor_record, max_file_bytes);
}

fn fuzzRecord(_: void, smith: *std.testing.Smith) anyerror!void {
    const alloc = std.testing.allocator;
    var buffer: [max_file_bytes]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    var loaded = decode(alloc, bytes) orelse return;
    defer loaded.deinit();
    try std.testing.expect(loaded.entries.len >= 1 and loaded.entries.len <= max_entries);
    try std.testing.expect(loaded.next_id >= 1);
    const text = try encode(alloc, loaded.next_id, loaded.entries);
    defer alloc.free(text);
    var again = decode(alloc, text).?;
    defer again.deinit();
    try std.testing.expectEqual(loaded.next_id, again.next_id);
    try std.testing.expectEqual(loaded.entries.len, again.entries.len);
    for (loaded.entries, again.entries) |first, second| {
        try std.testing.expectEqualStrings(first.id, second.id);
        try std.testing.expectEqualStrings(first.command, second.command);
        try std.testing.expectEqualStrings(first.label, second.label);
        if (first.until) |pattern| {
            try std.testing.expectEqualStrings(pattern, second.until.?);
        } else {
            try std.testing.expect(second.until == null);
        }
        if (first.every) |value| {
            try std.testing.expectEqualStrings(value, second.every.?);
        } else {
            try std.testing.expect(second.every == null);
        }
        if (first.prompt) |value| {
            try std.testing.expectEqualStrings(value, second.prompt.?);
        } else {
            try std.testing.expect(second.prompt == null);
        }
        try std.testing.expectEqual(first.next_run_ms, second.next_run_ms);
    }
    const reminder = try note(alloc, loaded.entries);
    defer alloc.free(reminder);
}

test "scheduled command and reminder records round-trip and stay compatible with legacy records" {
    const alloc = std.testing.allocator;
    const text = try encode(alloc, 7, &.{
        .{ .id = "mon-2", .label = "health", .command = "curl -fs https://example.com/health", .every = "5m", .next_run_ms = 1_765_400_000_000 },
        .{ .id = "mon-3", .label = "triage", .prompt = "Triage today's CVEs", .every = "1d", .next_run_ms = 1_765_486_400_000 },
    });
    defer alloc.free(text);
    var loaded = decode(alloc, text).?;
    defer loaded.deinit();
    try std.testing.expectEqual(@as(u64, 7), loaded.next_id);
    try std.testing.expectEqual(@as(usize, 2), loaded.entries.len);
    try std.testing.expectEqualStrings("5m", loaded.entries[0].every.?);
    try std.testing.expectEqual(@as(?i64, 1_765_400_000_000), loaded.entries[0].next_run_ms);
    try std.testing.expectEqualStrings("Triage today's CVEs", loaded.entries[1].prompt.?);
    try std.testing.expectEqualStrings("1d", loaded.entries[1].every.?);
    try std.testing.expectEqualStrings("", loaded.entries[1].command);

    const restart = try note(alloc, loaded.entries);
    defer alloc.free(restart);
    try std.testing.expect(std.mem.find(u8, restart, "\"every\":\"5m\"") != null);
    try std.testing.expect(std.mem.find(u8, restart, "\"prompt\":\"Triage today's CVEs\"") != null);
    try std.testing.expect(std.mem.find(u8, restart, "\"next_run_ms\":1765486400000") != null);

    // Old pre-schedule shell-N record stays readable (RULES.md R3.5).
    var old = decode(alloc, "{\"monitors\":[{\"id\":\"shell-2\",\"label\":\"ci\",\"command\":\"gh pr checks 1 --watch\"}]}").?;
    defer old.deinit();
    try std.testing.expectEqual(@as(usize, 1), old.entries.len);
    try std.testing.expectEqualStrings("shell-2", old.entries[0].id);
    try std.testing.expect(old.entries[0].every == null);
    try std.testing.expect(old.entries[0].prompt == null);
    try std.testing.expect(old.entries[0].next_run_ms == null);
}

test "restart note wording fits quit, switch, close, restart, and crash" {
    const alloc = std.testing.allocator;
    const text = try note(alloc, &.{
        .{ .id = "mon-1", .label = "ci", .command = "gh pr checks 9 --watch", .until = "merged" },
    });
    defer alloc.free(text);
    try std.testing.expect(std.mem.find(u8, text, "fx restarted") == null);
    try std.testing.expect(std.mem.find(u8, text, "were running in this session before it closed") != null);
    try std.testing.expect(std.mem.find(u8, text, "\"id\":\"mon-1\"") != null);
    try std.testing.expect(std.mem.find(u8, text, "\"until\":\"merged\"") != null);
}
