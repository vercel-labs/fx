//! Fuzz target `flight_recorder_gaps` (`tests/fuzz/targets.json`). Parsing fuzzed bytes as the eviction summary either
//! refuses them or gives a summary whose rendered bytes, the bytes `write` puts on disk, read back as the same summary.
//! Counting one more evicted segment for each listed instance keeps every watermark and never overflows.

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
    try expectNamesVersion(testing.allocator, input[0..input_len]);

    const rendered = try parsed.render(testing.allocator);
    defer testing.allocator.free(rendered);
    var again = try Summary.parse(testing.allocator, rendered);
    defer again.deinit(testing.allocator);
    try expectSameSummary(parsed, again);

    try expectWatermarksHold(testing.allocator, &parsed);
}

/// A summary that parses must name a format version, and it must be the one this build writes. The check reads the
/// bytes with `std.json` alone, so it does not repeat the parser's own rules.
fn expectNamesVersion(gpa: std.mem.Allocator, bytes: []const u8) !void {
    const Named = struct { version: u64 };
    const named = try std.json.parseFromSlice(Named, gpa, bytes, .{ .ignore_unknown_fields = true });
    defer named.deinit();
    try testing.expectEqual(@as(u64, gaps.version), named.value.version);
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

/// For each listed instance, counts one more evicted segment at the largest index any entry names for it, with the
/// largest counts. The watermark must then skip that index, and nothing may overflow.
fn expectWatermarksHold(gpa: std.mem.Allocator, summary: *Summary) !void {
    const max = std.math.maxInt(u64);
    const max_counts: gaps.Counts = .{ .events = max, .frames = max, .dropped = max, .missing = max, .torn = max };
    var i: usize = 0;
    while (i < summary.instances.items.len) : (i += 1) {
        const id = summary.instances.items[i].id;
        var through: u64 = 0;
        for (summary.instances.items) |entry| {
            if (entry.id == id) through = @max(through, entry.evicted_through);
        }
        try testing.expect(summary.skips(id, through));
        try summary.addEvicted(gpa, id, through, max_counts);
        try testing.expect(summary.skips(id, through));
        try summary.addEvicted(gpa, id, through, null);
        try testing.expect(summary.skips(id, through));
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

test "every saved input of the flight_recorder_gaps fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").flight_recorder_gaps, max_input_bytes);
}
