//! Fuzz target `flight_recorder_gaps` (`tests/fuzz/targets.json`). Parsing fuzzed bytes as the eviction summary either
//! refuses them or gives a summary whose rendered bytes, the bytes `write` puts on disk, read back as the same summary.

const std = @import("std");
const testing = std.testing;
const gaps = @import("gaps.zig");
const Summary = gaps.Summary;

const max_input_bytes: usize = 4096;

fn fuzzSummary(_: void, smith: *testing.Smith) !void {
    var input: [max_input_bytes]u8 = undefined;
    const input_len = smith.slice(&input);
    var parsed = Summary.parse(testing.allocator, input[0..input_len]) catch |err| switch (err) {
        error.UnreadableSummary, error.SummaryFormatNewer => return,
        else => |e| return e,
    };
    defer parsed.deinit(testing.allocator);

    const rendered = try parsed.render(testing.allocator);
    defer testing.allocator.free(rendered);
    var again = try Summary.parse(testing.allocator, rendered);
    defer again.deinit(testing.allocator);
    try expectSameSummary(parsed, again);
}

fn expectSameSummary(a: Summary, b: Summary) !void {
    try testing.expectEqual(a.segments, b.segments);
    try testing.expectEqual(a.unreadable, b.unreadable);
    try testing.expectEqual(a.unreadable_summaries, b.unreadable_summaries);
    try testing.expect(std.meta.eql(a.totals, b.totals));
    try testing.expectEqual(a.instances.items.len, b.instances.items.len);
    for (a.instances.items, b.instances.items) |x, y| {
        try testing.expectEqual(x.id, y.id);
        try testing.expectEqual(x.evicted_through, y.evicted_through);
    }
}

test "a flight recorder summary parses or is refused on fuzzed bytes, and a rendered summary reads back the same" {
    try testing.fuzz({}, fuzzSummary, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "{}",
        }) ++ @import("fuzz_corpus").flight_recorder_gaps.*),
    });
}
