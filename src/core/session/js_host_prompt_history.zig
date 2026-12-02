const std = @import("std");
const prompt_history_provider = @import("prompt_history_provider.zig");
const json_decode = @import("../shared/json_decode.zig");

const Allocator = std.mem.Allocator;
const initial_capacity: usize = 4 * 1024;
const max_response_bytes: usize = 1024 * 1024;

extern "fx" fn fx_prompt_history_available() i32;

extern "fx" fn fx_prompt_history_load(
    workspace_ptr: [*]const u8,
    workspace_len: usize,
    limit: usize,
    out_ptr: [*]u8,
    out_cap: usize,
) i32;

extern "fx" fn fx_prompt_history_append(
    timestamp_ms: i64,
    workspace_ptr: [*]const u8,
    workspace_len: usize,
    text_ptr: [*]const u8,
    text_len: usize,
) i32;

extern "fx" fn fx_prompt_history_clear(
    workspace_ptr: [*]const u8,
    workspace_len: usize,
) i32;

pub fn available() bool {
    return fx_prompt_history_available() == 1;
}

pub const provider = prompt_history_provider.Provider{
    .load_recent_fn = loadRecent,
    .append_fn = append,
    .clear_workspace_fn = clearWorkspace,
    .display_name = "embedding SDK",
};

fn loadRecent(
    _: ?*anyopaque,
    alloc: Allocator,
    workspace_root: []const u8,
    limit: usize,
) ![]prompt_history_provider.LoadedEntry {
    var capacity = initial_capacity;
    while (capacity <= max_response_bytes) : (capacity *= 2) {
        const buffer = try alloc.alloc(u8, capacity);
        const result = fx_prompt_history_load(
            workspace_root.ptr,
            workspace_root.len,
            limit,
            buffer.ptr,
            buffer.len,
        );
        if (result == -2) {
            alloc.free(buffer);
            continue;
        }
        if (result < 0) {
            alloc.free(buffer);
            return error.PromptHistoryHostFailure;
        }
        const length: usize = @intCast(result);
        if (length > buffer.len) {
            alloc.free(buffer);
            return error.PromptHistoryHostFailure;
        }
        defer alloc.free(buffer);
        return loadedEntries(alloc, buffer[0..length]);
    }
    return error.PromptHistoryResponseTooLarge;
}

/// The prompts in the host's JSON list, each read only from a JSON string
/// (`json_decode.Text`). Caller owns the entries and their text.
fn loadedEntries(alloc: Allocator, bytes: []const u8) ![]prompt_history_provider.LoadedEntry {
    const parsed = try json_decode.parseFromSlice([]const json_decode.Text, alloc, bytes, .{});
    defer parsed.deinit();
    const entries = try alloc.alloc(prompt_history_provider.LoadedEntry, parsed.value.len);
    errdefer alloc.free(entries);
    var initialized: usize = 0;
    errdefer for (entries[0..initialized]) |entry| alloc.free(entry.text);
    for (parsed.value, 0..) |prompt, index| {
        entries[index] = .{ .text = try alloc.dupe(u8, prompt.text) };
        initialized += 1;
    }
    return entries;
}

fn append(
    _: ?*anyopaque,
    _: Allocator,
    timestamp_ms: i64,
    workspace_root: []const u8,
    text: []const u8,
) !prompt_history_provider.AppendOutcome {
    return switch (fx_prompt_history_append(
        timestamp_ms,
        workspace_root.ptr,
        workspace_root.len,
        text.ptr,
        text.len,
    )) {
        0 => .appended,
        1 => .duplicate,
        2 => .record_too_large,
        else => error.PromptHistoryHostFailure,
    };
}

fn clearWorkspace(
    _: ?*anyopaque,
    _: Allocator,
    workspace_root: []const u8,
) !void {
    if (fx_prompt_history_clear(workspace_root.ptr, workspace_root.len) != 0) {
        return error.PromptHistoryHostFailure;
    }
}

test "a host's prompt history reads each prompt only from a JSON string" {
    const alloc = std.testing.allocator;
    const entries = try loadedEntries(alloc, "[\"first\",\"caf\\u00e9\"]");
    defer {
        for (entries) |entry| alloc.free(entry.text);
        alloc.free(entries);
    }
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("caf\u{e9}", entries[1].text);
    // An array of numbers is no prompt, even when its bytes are UTF-8, such
    // as a terminal's escape sequence.
    for ([_][]const u8{ "[[255]]", "[[27,91,50,74]]", "[\"ok\",[72,105]]" }) |raw| {
        try std.testing.expectError(error.UnexpectedToken, loadedEntries(alloc, raw));
    }
}
