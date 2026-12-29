//! Fuzz target for the trust file decoder.

const std = @import("std");
const folder_trust = @import("folder_trust.zig");
const testing = std.testing;

test "a trust file loads into folders, approvals, and disabled hooks, or is refused, for fuzzed bytes" {
    try testing.fuzz({}, fuzzTrustLoad, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "{\"version\":1}",
            "{\"version\":1,\"trusted\":[],\"folders\":[\"/work/app\"],\"approved\":[{\"path\":\"/work/app/.fx/hooks.json\",\"hooks_sha256\":\"abababababababababababababababababababababababababababababababab\"}],\"disabled\":[]}",
            "{\"version\":1,\"approved\":[{\"path\":\"/p/hooks.json\",\"workspace\":\"/w\",\"hooks_sha256\":\"ABABABABABABABABABABABABABABABABABABABABABABABABABABABABABABABAB\"}]}",
            "{\"version\":1,\"folders\":[\"/a\",\"/a\"],\"approved\":[{\"path\":\"/a\",\"hooks_sha256\":\"abababababababababababababababababababababababababababababababab\"},{\"path\":\"/a\",\"hooks_sha256\":\"cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd\"}]}",
            "{\"version\":1,\"trusted\":[{\"digest\":\"abababababababababababababababababababababababababababababababab\",\"label\":\"x\",\"by\":\"agent\"}],\"folders\":[\"\"]}",
            "{\"version\":1,\"hooks\":[{\"path\":\"/work/app/.fx/hooks.json\",\"id\":\"guard\",\"sha256\":\"abababababababababababababababababababababababababababababababab\"}]}",
            "{\"version\":1,\"hooks\":[{\"path\":\"/a\",\"id\":\"x\",\"sha256\":\"abababababababababababababababababababababababababababababababab\"},{\"path\":\"/a\",\"id\":\"x\",\"sha256\":\"cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd\"}]}",
            "{\"version\":1,\"future\":{\"hooks\":[1,true,null]},\"hooks\":[{\"path\":\"/p\",\"id\":\"x\",\"sha256\":\"ABABABABABABABABABABABABABABABABABABABABABABABABABABABABABABABAB\"}]}",
        }) ++ @import("fuzz_corpus").hook_trust_load.*),
    });
}

test "every saved input of the hook_trust_load fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").hook_trust_load, hook_trust_load_buffer_bytes);
}

/// The most bytes of an input that `fuzzTrustLoad` reads. A saved input past it
/// reads as empty.
const hook_trust_load_buffer_bytes = 8192;

/// A trust file is outside bytes: anyone with the person's account can edit it. Its bytes parse into a store within
/// the caps or are refused, and a store that parsed writes back as text that parses into the same text again.
fn fuzzTrustLoad(_: void, smith: *testing.Smith) !void {
    const alloc = testing.allocator;
    var buffer: [hook_trust_load_buffer_bytes]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];

    var store = folder_trust.parse(alloc, bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.TrustFileInvalid => return,
    };
    defer store.deinit(alloc);
    try expectWithinTrustInput(&store, bytes.len);

    const once = try folder_trust.render(alloc, &store);
    defer alloc.free(once);
    var again = try folder_trust.parse(alloc, once);
    defer again.deinit(alloc);
    const twice = try folder_trust.render(alloc, &again);
    defer alloc.free(twice);
    try testing.expectEqualStrings(once, twice);
}

/// A parsed store holds at most the entries the parser allows, no two equal folders or approvals, and no text longer
/// than the bytes it came from.
fn expectWithinTrustInput(store: *const folder_trust.Store, input_len: usize) !void {
    try testing.expect(store.folders.items.len <= folder_trust.max_entries);
    try testing.expect(store.approved.items.len <= folder_trust.max_entries);
    try testing.expect(store.disabled.items.len <= folder_trust.max_entries);
    try testing.expect(store.legacy.items.len <= folder_trust.max_entries);
    try testing.expect(store.hooks.items.len <= folder_trust.max_entries);
    try testing.expect(store.unknown_keys.items.len <= input_len);
    for (store.folders.items, 0..) |folder, index| {
        try testing.expect(folder.len > 0 and folder.len <= input_len);
        for (store.folders.items[index + 1 ..]) |other| try testing.expect(!std.mem.eql(u8, folder, other));
    }
    for (store.approved.items) |approval| {
        try testing.expect(approval.path.len > 0 and approval.path.len <= input_len);
        for (approval.hooks_sha256) |c| try testing.expect((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'));
    }
    for (store.disabled.items) |item| {
        try testing.expect(item.workspace.len <= input_len);
        try testing.expect(item.id.len <= input_len);
    }
    for (store.hooks.items, 0..) |approval, index| {
        try testing.expect(approval.path.len > 0 and approval.path.len <= input_len);
        try testing.expect(approval.id.len > 0 and approval.id.len <= input_len);
        for (approval.sha256) |c| try testing.expect((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'));
        for (store.hooks.items[index + 1 ..]) |other| {
            try testing.expect(!(std.mem.eql(u8, approval.path, other.path) and std.mem.eql(u8, approval.id, other.id)));
        }
    }
    for (store.unknown_keys.items) |item| {
        try testing.expect(item.key.len > 0 and item.key.len <= input_len);
        try testing.expect(item.value_json.len <= input_len);
    }
}
