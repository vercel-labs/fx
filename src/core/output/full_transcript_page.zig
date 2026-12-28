const std = @import("std");

pub const max_source_entries: usize = 256;

pub const Anchor = union(enum) {
    tail,
    entry_index: usize,
    /// A page of an older compaction cycle the transcript reads from the
    /// session log: `back` cycles before the held entries (1 is the newest),
    /// around one of that cycle's entries. `maxInt` is its last entry.
    archive: Archive,
};

const Archive = struct {
    back: u32,
    entry_index: usize,
};

pub const Request = struct {
    screen_epoch: u64 = 0,
    content_revision: u64,
    cols: u16,
    anchor: Anchor,
};

pub const SourceRange = struct {
    start: usize,
    end: usize,

    pub fn len(self: SourceRange) usize {
        return self.end - self.start;
    }
};

/// The page's range when entries cost what they add to the page's render.
/// `entries` has `len()` and `cost(index)`, and no entry costs more than
/// `max_source_entries`, the page's budget. A page takes entries until it
/// spent its budget, so the entry that crosses it is its last: a page that
/// reaches a trimmed command's row holds it, and with it the command's head
/// (`JoinedPageStore.sourceRange`). It always holds its anchor, or its last
/// entry at the tail. Around an anchor, the entries before it get at most
/// half the budget, or what the anchor leaves if less: an entry there that
/// would cost more stays off the page, so the entries after the anchor keep
/// the rest and paging down moves a page at a time. What the end of the
/// document leaves unspent goes further back.
pub fn weightedSourceRange(request: Request, entries: anytype) SourceRange {
    const total = entries.len();
    if (total == 0) return .{ .start = 0, .end = 0 };
    const budget = max_source_entries;
    const requested_index = switch (request.anchor) {
        .tail => {
            var start = total - 1;
            var spent = clampedCost(entries, start);
            spent = extendBack(entries, &start, spent, budget);
            return .{ .start = start, .end = total };
        },
        .entry_index => |index| index,
        .archive => |archive| archive.entry_index,
    };
    const anchor_index = @min(requested_index, total - 1);
    const anchor_cost = clampedCost(entries, anchor_index);
    var start = anchor_index;
    var spent = extendBackWithin(entries, &start, @min(budget / 2, budget - anchor_cost));
    var end = anchor_index + 1;
    spent += anchor_cost;
    while (end < total and spent < budget) {
        spent += clampedCost(entries, end);
        end += 1;
    }
    if (end == total) _ = extendBack(entries, &start, spent, budget);
    return .{ .start = start, .end = end };
}

/// Moves `start` back over the entries before it until the range spent
/// `limit`, and returns what the range spends then.
fn extendBack(entries: anytype, start: *usize, spent: usize, limit: usize) usize {
    var total_spent = spent;
    while (start.* > 0 and total_spent < limit) {
        total_spent += clampedCost(entries, start.* - 1);
        start.* -= 1;
    }
    return total_spent;
}

/// Moves `start` back over the entries before it while the next one still
/// fits in `limit`, and returns what the range spends then.
fn extendBackWithin(entries: anytype, start: *usize, limit: usize) usize {
    var spent: usize = 0;
    while (start.* > 0) {
        const with_next = spent + clampedCost(entries, start.* - 1);
        if (with_next > limit) break;
        spent = with_next;
        start.* -= 1;
    }
    return spent;
}

fn clampedCost(entries: anytype, index: usize) usize {
    return std.math.clamp(entries.cost(index), 1, max_source_entries);
}

pub fn sameRequest(lhs: Request, rhs: Request) bool {
    return lhs.screen_epoch == rhs.screen_epoch and
        lhs.content_revision == rhs.content_revision and
        lhs.cols == rhs.cols and
        std.meta.eql(lhs.anchor, rhs.anchor);
}

pub fn sameSurface(lhs: Request, rhs: Request) bool {
    return lhs.screen_epoch == rhs.screen_epoch and lhs.cols == rhs.cols and std.meta.eql(lhs.anchor, rhs.anchor);
}

pub fn previousAnchor(range: SourceRange) ?Anchor {
    if (range.start == 0) return null;
    return .{ .entry_index = range.start - 1 };
}

pub fn nextAnchor(range: SourceRange, total_entries: usize) ?Anchor {
    if (range.end >= total_entries) return null;
    return .{ .entry_index = range.end };
}

const TestUnitCosts = struct {
    total: usize,

    pub fn len(self: TestUnitCosts) usize {
        return self.total;
    }

    pub fn cost(_: TestUnitCosts, _: usize) usize {
        return 1;
    }
};

test "full transcript page range stays bounded at the tail" {
    const request = Request{
        .content_revision = 41,
        .cols = 80,
        .anchor = .tail,
    };
    const range = weightedSourceRange(request, TestUnitCosts{ .total = 10_000 });

    try std.testing.expectEqual(@as(usize, 10_000), range.end);
    try std.testing.expectEqual(max_source_entries, range.len());
}

test "full transcript page range centers an entry without crossing bounds" {
    const middle = weightedSourceRange(.{
        .content_revision = 42,
        .cols = 120,
        .anchor = .{ .entry_index = 5_000 },
    }, TestUnitCosts{ .total = 10_000 });
    try std.testing.expect(middle.start <= 5_000);
    try std.testing.expect(middle.end > 5_000);
    try std.testing.expectEqual(max_source_entries, middle.len());

    const head = weightedSourceRange(.{
        .content_revision = 42,
        .cols = 120,
        .anchor = .{ .entry_index = 0 },
    }, TestUnitCosts{ .total = 3 });
    try std.testing.expectEqual(SourceRange{ .start = 0, .end = 3 }, head);
}

const TestCosts = struct {
    costs: []const usize,

    pub fn len(self: TestCosts) usize {
        return self.costs.len;
    }

    pub fn cost(self: TestCosts, index: usize) usize {
        return self.costs[index];
    }
};

fn rangeCost(costs: []const usize, range: SourceRange) usize {
    var spent: usize = 0;
    for (costs[range.start..range.end]) |cost| spent += std.math.clamp(cost, 1, max_source_entries);
    return spent;
}

test "a weighted page with unit costs is the count page" {
    const ones: [1_000]usize = @splat(1);
    const anchors = [_]Anchor{ .tail, .{ .entry_index = 0 }, .{ .entry_index = 100 }, .{ .entry_index = 500 }, .{ .entry_index = 900 }, .{ .entry_index = 5_000 } };
    for ([_]usize{ 1, 3, 255, 256, 257, 1_000 }) |total| {
        for (anchors) |anchor| {
            const request = Request{ .content_revision = 1, .cols = 80, .anchor = anchor };
            const weighted = weightedSourceRange(request, TestCosts{ .costs = ones[0..total] });
            try std.testing.expectEqual(weightedSourceRange(request, TestUnitCosts{ .total = total }), weighted);
        }
    }
}

test "a weighted page spends its budget on rows, not entries" {
    // Four trimmed runs that each stand for a page of rows, between short rows.
    var costs: [40]usize = @splat(1);
    for ([_]usize{ 5, 15, 25, 35 }) |heavy| costs[heavy] = 4_000;
    const store = TestCosts{ .costs = &costs };

    const tail = weightedSourceRange(.{ .content_revision = 1, .cols = 80, .anchor = .tail }, store);
    try std.testing.expectEqual(@as(usize, 40), tail.end);
    // The tail page reaches the last run, so it holds the run's row.
    try std.testing.expectEqual(@as(usize, 35), tail.start);

    // An anchor that costs the whole budget is a page of its own.
    const heavy = weightedSourceRange(.{ .content_revision = 1, .cols = 80, .anchor = .{ .entry_index = 15 } }, store);
    try std.testing.expectEqual(SourceRange{ .start = 15, .end = 16 }, heavy);
    // A short anchor between runs takes the short rows before it, leaves out
    // the run before, which would spend the budget the rows after it need,
    // and reaches the next run.
    const short = weightedSourceRange(.{ .content_revision = 1, .cols = 80, .anchor = .{ .entry_index = 20 } }, store);
    try std.testing.expectEqual(SourceRange{ .start = 16, .end = 26 }, short);

    // Every page holds its anchor and spends less than twice the budget,
    // and the pages before tile the whole document.
    for (0..costs.len) |index| {
        const range = weightedSourceRange(.{ .content_revision = 1, .cols = 80, .anchor = .{ .entry_index = index } }, store);
        try std.testing.expect(range.start <= index and index < range.end);
        try std.testing.expect(rangeCost(&costs, range) < 2 * max_source_entries);
    }
    var anchor: ?Anchor = .tail;
    var covered_start: usize = costs.len;
    while (anchor) |current| {
        const range = weightedSourceRange(.{ .content_revision = 1, .cols = 80, .anchor = current }, store);
        try std.testing.expect(range.start < covered_start);
        try std.testing.expect(range.end >= covered_start);
        covered_start = range.start;
        anchor = previousAnchor(range);
    }
    try std.testing.expectEqual(@as(usize, 0), covered_start);
}

test "weighted pages tile forward past entries that cost the whole budget" {
    // Trimmed runs right after each other, after short rows, and at the end.
    var costs: [600]usize = @splat(1);
    const heavy_entries = [_]usize{ 5, 15, 25, 35, 300, 301, 450, 599 };
    for (heavy_entries) |heavy| costs[heavy] = 4_000;
    const store = TestCosts{ .costs = &costs };

    var anchor: ?Anchor = .{ .entry_index = 0 };
    var covered_end: usize = 0;
    var pages: usize = 0;
    while (anchor) |current| {
        const range = weightedSourceRange(.{ .content_revision = 1, .cols = 80, .anchor = current }, store);
        try std.testing.expect(range.start <= covered_end);
        try std.testing.expect(range.end > covered_end);
        // Below the anchor a page spends its whole budget, unless it reaches
        // the end, so paging down never stalls one entry at a time.
        if (range.end < costs.len) {
            try std.testing.expect(rangeCost(&costs, .{ .start = covered_end, .end = range.end }) >= max_source_entries);
        }
        covered_end = range.end;
        pages += 1;
        anchor = nextAnchor(range, costs.len);
    }
    try std.testing.expectEqual(costs.len, covered_end);
    const document_cost = rangeCost(&costs, .{ .start = 0, .end = costs.len });
    try std.testing.expect(pages <= document_cost / max_source_entries + 1);
}

test "a weighted page holds entries that cost more than the budget" {
    const costs = [_]usize{ 1_000_000, 1, 1_000_000 };
    const store = TestCosts{ .costs = &costs };
    const tail = weightedSourceRange(.{ .content_revision = 1, .cols = 80, .anchor = .tail }, store);
    try std.testing.expectEqual(SourceRange{ .start = 2, .end = 3 }, tail);
    const middle = weightedSourceRange(.{ .content_revision = 1, .cols = 80, .anchor = .{ .entry_index = 1 } }, store);
    try std.testing.expectEqual(SourceRange{ .start = 1, .end = 3 }, middle);
    const empty = weightedSourceRange(.{ .content_revision = 1, .cols = 80, .anchor = .tail }, TestCosts{ .costs = &.{} });
    try std.testing.expectEqual(@as(usize, 0), empty.len());
}

test "full transcript page request identity includes revision width and anchor" {
    const request = Request{
        .content_revision = 73,
        .cols = 96,
        .anchor = .tail,
    };
    try std.testing.expect(sameRequest(request, .{
        .content_revision = 73,
        .cols = 96,
        .anchor = .tail,
    }));
    try std.testing.expect(!sameRequest(request, .{
        .content_revision = 72,
        .cols = 96,
        .anchor = .tail,
    }));
    try std.testing.expect(!sameRequest(request, .{
        .content_revision = 73,
        .cols = 80,
        .anchor = .tail,
    }));
    try std.testing.expect(!sameRequest(request, .{
        .content_revision = 73,
        .cols = 96,
        .anchor = .{ .entry_index = 42 },
    }));
}

test "full transcript page surface ignores revisions but not width or anchor" {
    const original = Request{
        .content_revision = 73,
        .cols = 96,
        .anchor = .tail,
    };
    var changed = original;
    changed.content_revision = 74;
    try std.testing.expect(sameSurface(original, changed));

    changed.cols = 80;
    try std.testing.expect(!sameSurface(original, changed));
    changed.cols = original.cols;
    changed.anchor = .{ .entry_index = 42 };
    try std.testing.expect(!sameSurface(original, changed));
}

test "full transcript page navigation stops at document boundaries" {
    const previous = previousAnchor(.{ .start = 256, .end = 512 });
    try std.testing.expect(previous != null);
    try std.testing.expectEqual(
        Anchor{ .entry_index = 255 },
        previous.?,
    );
    try std.testing.expect(previousAnchor(.{ .start = 0, .end = 256 }) == null);

    const next = nextAnchor(.{ .start = 256, .end = 512 }, 1_000);
    try std.testing.expect(next != null);
    try std.testing.expectEqual(
        Anchor{ .entry_index = 512 },
        next.?,
    );
    try std.testing.expect(nextAnchor(.{ .start = 744, .end = 1_000 }, 1_000) == null);
}

test "an archive page ranges over its own cycle's entries" {
    const request = Request{
        .content_revision = 1,
        .cols = 80,
        .anchor = .{ .archive = .{ .back = 2, .entry_index = std.math.maxInt(usize) } },
    };
    const tail = weightedSourceRange(request, TestUnitCosts{ .total = 1000 });
    try std.testing.expectEqual(@as(usize, 1000), tail.end);
    try std.testing.expectEqual(max_source_entries, tail.len());
    var middle = request;
    middle.anchor.archive.entry_index = 500;
    const range = weightedSourceRange(middle, TestUnitCosts{ .total = 1000 });
    try std.testing.expect(range.start <= 500 and 500 < range.end);
    try std.testing.expect(!sameRequest(request, middle));
}

test "full transcript screen isolation: screen_epoch mismatch splits sameRequest and sameSurface" {
    const first = Request{ .screen_epoch = 1, .content_revision = 19, .cols = 80, .anchor = .tail };
    const other_epoch = Request{ .screen_epoch = 2, .content_revision = 19, .cols = 80, .anchor = .tail };
    try std.testing.expect(sameRequest(first, first) and sameSurface(first, first));
    try std.testing.expect(!sameRequest(first, other_epoch) and !sameSurface(first, other_epoch));

    var prng = std.Random.DefaultPrng.init(0x7415_cafe);
    const rng = prng.random();
    const randReq = struct {
        fn next(r: std.Random) Request {
            const anchor: Anchor = switch (r.uintLessThan(u8, 3)) {
                0 => .tail,
                1 => .{ .entry_index = r.uintLessThan(usize, 8) },
                else => .{ .archive = .{ .back = r.uintLessThan(u32, 4), .entry_index = r.uintLessThan(usize, 8) } },
            };
            return .{ .screen_epoch = r.uintLessThan(u64, 4), .content_revision = r.uintLessThan(u64, 4), .cols = 40 + r.uintLessThan(u16, 4), .anchor = anchor };
        }
    }.next;
    for (0..4096) |_| {
        const a = randReq(rng);
        const b = randReq(rng);
        try std.testing.expect(sameRequest(a, a) and sameSurface(a, a));
        try std.testing.expectEqual(sameRequest(a, b), sameRequest(b, a));
        try std.testing.expectEqual(sameSurface(a, b), sameSurface(b, a));
        if (a.screen_epoch != b.screen_epoch) {
            try std.testing.expect(!sameRequest(a, b) and !sameSurface(a, b));
        } else {
            try std.testing.expectEqual(a.cols == b.cols and std.meta.eql(a.anchor, b.anchor), sameSurface(a, b));
            try std.testing.expectEqual(sameSurface(a, b) and a.content_revision == b.content_revision, sameRequest(a, b));
        }
    }
}
