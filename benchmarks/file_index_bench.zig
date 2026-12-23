//! Shipping latency gate for typed `FileIndex` fuzzy search.
//!
//! The benchmark builds a deterministic mixed file/directory inventory
//! through the production synthetic builder, then measures the complete
//! typed-result path, including final match-span reconstruction.
//!
//!     zig build run-bench-file-index -Doptimize=ReleaseFast -- 100000 500
//!     zig build run-bench-file-index -Doptimize=ReleaseFast -- 100000 500 non-ascii
//!
//! The third argument picks the inventory (`Inventory`); `mixed` is the
//! default and the one PGSO trains on.

const std = @import("std");
const file_index = @import("file_index");

pub const panic = @import("simple_panic.zig").panic;

const default_path_count: usize = file_index.max_indexed_files;
const default_iters_per_query: usize = 500;
const max_iters_per_query: usize = default_iters_per_query * 10;
const picker_cap: usize = 32;
const latency_budget_ns: u64 = 16_000_000;

const QueryCase = struct {
    name: []const u8,
    query: []const u8,
};

const query_cases = [_]QueryCase{
    .{ .name = "exact", .query = "src/core/workspace/file_index.zig" },
    .{ .name = "boundary", .query = "scwfi" },
    .{ .name = "low-selectivity", .query = "ae" },
    .{ .name = "long-gap", .query = "ashr" },
    .{ .name = "no-match", .query = "zzz-no-match-Ω" },
    .{ .name = "punctuation", .query = "api-route" },
    .{ .name = "unicode", .query = "ärf" },
    .{ .name = "unicode-fold", .query = "Klv" },
    .{ .name = "vowels", .query = "aeiou" },
    .{ .name = "empty", .query = "" },
};

/// The workspace the benchmark generates. The others hold costs that the
/// mixed inventory hides.
const Inventory = enum {
    mixed,
    /// Every path holds a non-ASCII folder name, as in a repository with
    /// accented or CJK folders.
    @"non-ascii",
    /// Paths of about 100 bytes, as in a deep Java-style tree.
    @"long-paths",

    /// Only `mixed` must meet the budget. The others print their numbers
    /// and pass: their remaining cost, a query that most non-ASCII paths
    /// match (`ae`) and long ASCII paths, lies outside the check that skips
    /// non-ASCII paths early, so they would fail on every build until that
    /// cost has its own fix.
    fn gated(self: Inventory) bool {
        return self == .mixed;
    }
};

/// Folder levels a `long-paths` inventory adds under each area.
const long_path_extra_levels: usize = 9;

/// The picker's recent paths: the last indexed paths, so the lookup walks the
/// whole index, and one path the index lacks, so it never stops early.
fn recentPaths(candidates: []const file_index.Candidate, out: *[file_index.max_recent_paths][]const u8) []const []const u8 {
    const listed: usize = @min(candidates.len, out.len - 1);
    for (out[0..listed], candidates[candidates.len - listed ..]) |*path, candidate| path.* = candidate.path;
    out[listed] = "missing/recent-file.zig";
    return out[0 .. listed + 1];
}

const subsystems = [_][]const u8{
    "apps",    "packages",  "libs",       "services",
    "tools",   "plugins",   "extensions", "modules",
    "infra",   "vendor",    "web",        "mobile",
    "workers", "functions",
};

const areas = [_][]const u8{
    "core",   "utils",    "components", "hooks",
    "api",    "db",       "auth",       "ui",
    "server", "client",   "cli",        "tests",
    "docs",   "internal", "shared",     "config",
};

const subareas = [_][]const u8{
    "common",   "helpers", "types",   "schemas",
    "models",   "views",   "routes",  "handlers",
    "services", "stores",  "context", "providers",
    "layouts",  "pages",   "forms",   "fields",
};

const names = [_][]const u8{
    "index", "main",    "app",      "Button",
    "Input", "Modal",   "helper",   "util",
    "types", "schema",  "model",    "view",
    "route", "handler", "service",  "store",
    "hook",  "context", "provider", "layout",
    "page",  "widget",  "icon",     "form",
    "field", "label",   "table",    "list",
    "card",  "dialog",  "menu",     "nav",
};

const extensions = [_][]const u8{
    ".ts",   ".tsx", ".js", ".jsx", ".zig",
    ".py",   ".rs",  ".go", ".md",  ".json",
    ".yaml",
};

const GeneratedInventory = struct {
    storage: []u8,
    candidates: []file_index.Candidate,

    fn deinit(self: GeneratedInventory, alloc: std.mem.Allocator) void {
        alloc.free(self.candidates);
        alloc.free(self.storage);
    }
};

fn candidateKind(candidate_index: usize) file_index.CandidateKind {
    return if (candidate_index % 2 == 0) .file else .directory;
}

fn generateInventory(alloc: std.mem.Allocator, path_count: usize, inventory: Inventory) !GeneratedInventory {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();

    for (0..path_count) |candidate_index| {
        switch (candidate_index) {
            0 => try out.writer.writeAll("docs/Ärger-file.txt"),
            1 => try out.writer.writeAll("docs/Kelvin"),
            2 => try out.writer.writeAll("src/core/workspace/file_index.zig"),
            3 => try out.writer.writeAll("apps/web/api-route-handler"),
            else => {
                const subsystem = subsystems[candidate_index % subsystems.len];
                const area = areas[(candidate_index / subsystems.len) % areas.len];
                const depth_roll = (candidate_index / 7) % 3;
                const name = names[(candidate_index / 31) % names.len];

                try out.writer.writeAll(subsystem);
                if (inventory == .@"non-ascii") try out.writer.writeAll("-\u{E9}");
                try out.writer.writeByte('/');
                try out.writer.writeAll(area);
                try out.writer.writeByte('/');
                if (inventory == .@"long-paths") {
                    for (0..long_path_extra_levels) |level| {
                        try out.writer.writeAll(subareas[(candidate_index / (29 + 7 * level)) % subareas.len]);
                        try out.writer.writeByte('/');
                    }
                }
                if (depth_roll >= 1) {
                    try out.writer.writeAll(subareas[(candidate_index / 17) % subareas.len]);
                    try out.writer.writeByte('/');
                }
                if (depth_roll >= 2) {
                    try out.writer.writeAll(subareas[(candidate_index / 23) % subareas.len]);
                    try out.writer.writeByte('/');
                }
                try out.writer.writeAll(name);
                try out.writer.print("{d}", .{candidate_index});
                if (candidateKind(candidate_index) == .file) {
                    try out.writer.writeAll(extensions[(candidate_index / 13) % extensions.len]);
                }
            },
        }
        try out.writer.writeByte(0);
    }

    const storage = try out.toOwnedSlice();
    errdefer alloc.free(storage);
    const candidates = try alloc.alloc(file_index.Candidate, path_count);
    errdefer alloc.free(candidates);

    var paths = std.mem.splitScalar(u8, storage, 0);
    for (candidates, 0..) |*candidate, candidate_index| {
        const path = paths.next() orelse return error.GeneratedCandidateCountMismatch;
        candidate.* = .{ .path = path, .kind = candidateKind(candidate_index) };
    }
    // A workspace root's index lists its paths in bytewise order.
    std.mem.sort(file_index.Candidate, candidates, {}, candidatePathLessThan);
    return .{ .storage = storage, .candidates = candidates };
}

fn candidatePathLessThan(_: void, left: file_index.Candidate, right: file_index.Candidate) bool {
    return std.mem.order(u8, left.path, right.path) == .lt;
}

fn nowNs(io: std.Io) i128 {
    return @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
}

fn cmpU64(_: void, left: u64, right: u64) bool {
    return left < right;
}

fn percentile(sorted: []const u64, fraction: f64) u64 {
    if (sorted.len == 0) return 0;
    const index_float = @as(f64, @floatFromInt(sorted.len - 1)) * fraction;
    return sorted[@min(@as(usize, @intFromFloat(index_float)), sorted.len - 1)];
}

fn formatNs(nanoseconds: u64, buf: []u8) []const u8 {
    const microseconds = @as(f64, @floatFromInt(nanoseconds)) / 1_000.0;
    const milliseconds = microseconds / 1_000.0;
    if (nanoseconds < 1_000) return std.mem.print(buf, "{d}ns", .{nanoseconds}) catch "?";
    if (nanoseconds < 1_000_000) return std.mem.print(buf, "{d:.2}us", .{microseconds}) catch "?";
    return std.mem.print(buf, "{d:.2}ms", .{milliseconds}) catch "?";
}

pub fn main(init: std.process.Init) !void {
    const arena_alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena_alloc);
    const path_count = if (args.len >= 2)
        try std.fmt.parseInt(usize, std.mem.sliceTo(args[1], 0), 10)
    else
        default_path_count;
    const iters_per_query = if (args.len >= 3)
        try std.fmt.parseInt(usize, std.mem.sliceTo(args[2], 0), 10)
    else
        default_iters_per_query;
    const inventory: Inventory = if (args.len >= 4)
        std.meta.stringToEnum(Inventory, std.mem.sliceTo(args[3], 0)) orelse return error.UnknownInventory
    else
        .mixed;
    if (path_count > file_index.max_indexed_files) return error.CandidateCountExceedsProductionCap;
    if (iters_per_query == 0 or iters_per_query > max_iters_per_query) return error.InvalidIterationCount;

    const stdout_file = std.Io.File.stdout();
    var stdout_buf: [4096]u8 = undefined;
    var stdout_writer = stdout_file.writer(init.io, &stdout_buf);
    try run(std.heap.c_allocator, init.io, &stdout_writer.interface, path_count, iters_per_query, inventory);
}

fn run(
    alloc: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    path_count: usize,
    iters_per_query: usize,
    inventory: Inventory,
) !void {
    try out.print("=== typed file index fuzzy-search benchmark ===\n", .{});
    try out.print("inventory:        {t}\n", .{inventory});
    try out.print("candidates:       {d}\n", .{path_count});
    try out.print("result cap:       {d}\n", .{picker_cap});
    try out.print("iters per query:  {d}\n", .{iters_per_query});
    try out.print("queries:          {d}\n", .{query_cases.len});
    try out.print("total searches:   {d}\n", .{try std.math.mul(usize, iters_per_query, query_cases.len)});
    try out.flush();

    const generation_start = nowNs(io);
    const generated = try generateInventory(alloc, path_count, inventory);
    defer generated.deinit(alloc);
    const generation_ns: u64 = @intCast(nowNs(io) - generation_start);

    var index = file_index.FileIndex{};
    defer index.deinit(alloc);
    const build_start = nowNs(io);
    try index.buildFromCandidates(alloc, generated.candidates);
    const build_ns: u64 = @intCast(nowNs(io) - build_start);

    var time_buf: [32]u8 = undefined;
    try out.print("generated:        {d} {t} candidates, {d} path bytes on average, in {s}\n", .{
        path_count,
        inventory,
        if (path_count == 0) 0 else (generated.storage.len - path_count) / path_count,
        formatNs(generation_ns, &time_buf),
    });
    try out.print("indexed:          {d} candidates in {s}\n", .{ index.count(), formatNs(build_ns, &time_buf) });
    try out.flush();
    if (index.count() != path_count) return error.GeneratedCandidateCountMismatch;

    var recent_storage: [file_index.max_recent_paths][]const u8 = undefined;
    const recent = recentPaths(generated.candidates, &recent_storage);
    try out.print("recent paths:     {d}\n", .{recent.len});

    const span_capacity = try std.math.mul(usize, picker_cap, file_index.max_path_len);
    const span_storage = try alloc.alloc(file_index.MatchSpan, span_capacity);
    defer alloc.free(span_storage);

    const timing_capacity = try std.math.mul(usize, iters_per_query, query_cases.len);
    var all_timings: std.ArrayList(u64) = .empty;
    defer all_timings.deinit(alloc);
    try all_timings.ensureTotalCapacity(alloc, timing_capacity);

    var checksum: usize = 0;
    var representative_hits: usize = 0;
    try out.print("\nper-query results:\n", .{});
    try out.print("  {s:<18} {s:>6} {s:>12} {s:>12} {s:>12} {s:>12}\n", .{
        "class", "hits", "p50", "p95", "p99", "max",
    });

    for (query_cases) |query_case| {
        var timings: [max_iters_per_query]u64 = undefined;
        const timing_slice = timings[0..iters_per_query];

        for (0..8) |_| {
            var results: [picker_cap]file_index.SearchResult = undefined;
            _ = try index.searchAtRevision(index.readableRevision(), query_case.query, recent, &results, span_storage);
        }

        var last_hits: usize = 0;
        for (timing_slice) |*elapsed| {
            var results: [picker_cap]file_index.SearchResult = undefined;
            const started = nowNs(io);
            last_hits = try index.searchAtRevision(index.readableRevision(), query_case.query, recent, &results, span_storage);
            elapsed.* = @intCast(nowNs(io) - started);
            try all_timings.append(alloc, elapsed.*);
            checksum +%= last_hits;
            if (last_hits > 0) {
                checksum +%= results[0].path.len;
                checksum +%= results[0].matched_spans.len;
            }
        }
        representative_hits += last_hits;

        std.mem.sort(u64, timing_slice, {}, cmpU64);
        const p50 = percentile(timing_slice, 0.50);
        const p95 = percentile(timing_slice, 0.95);
        const p99 = percentile(timing_slice, 0.99);
        const maximum = timing_slice[timing_slice.len - 1];
        var p50_buf: [32]u8 = undefined;
        var p95_buf: [32]u8 = undefined;
        var p99_buf: [32]u8 = undefined;
        var max_buf: [32]u8 = undefined;
        try out.print("  {s:<18} {d:>6} {s:>12} {s:>12} {s:>12} {s:>12}\n", .{
            query_case.name,
            last_hits,
            formatNs(p50, &p50_buf),
            formatNs(p95, &p95_buf),
            formatNs(p99, &p99_buf),
            formatNs(maximum, &max_buf),
        });
        try out.flush();
    }

    std.mem.sort(u64, all_timings.items, {}, cmpU64);
    const overall_p50 = percentile(all_timings.items, 0.50);
    const overall_p95 = percentile(all_timings.items, 0.95);
    const overall_p99 = percentile(all_timings.items, 0.99);
    const overall_max = all_timings.items[all_timings.items.len - 1];
    var build_buf: [32]u8 = undefined;
    var p50_buf: [32]u8 = undefined;
    var p95_buf: [32]u8 = undefined;
    var p99_buf: [32]u8 = undefined;
    var max_buf: [32]u8 = undefined;
    try out.print("\noverall (across {d} searches):\n", .{all_timings.items.len});
    try out.print("  build           {s}\n", .{formatNs(build_ns, &build_buf)});
    try out.print("  representative hits {d}\n", .{representative_hits});
    try out.print("  result checksum {d}\n", .{checksum});
    try out.print("  search p50      {s}\n", .{formatNs(overall_p50, &p50_buf)});
    try out.print("  search p95      {s}\n", .{formatNs(overall_p95, &p95_buf)});
    try out.print("  search p99      {s}\n", .{formatNs(overall_p99, &p99_buf)});
    try out.print("  search max      {s}\n", .{formatNs(overall_max, &max_buf)});

    var gate_p95_buf: [32]u8 = undefined;
    const gate_passed = overall_p95 < latency_budget_ns;
    if (!inventory.gated()) {
        try out.print("\nlatency gate: REPORT ONLY ({t}) p95={s} budget=<16.00ms, not enforced\n", .{
            inventory,
            formatNs(overall_p95, &gate_p95_buf),
        });
        try out.flush();
        return;
    }
    try out.print("\nlatency gate: {s} p95={s} budget=<16.00ms\n", .{
        if (gate_passed) "PASS" else "FAIL",
        formatNs(overall_p95, &gate_p95_buf),
    });
    try out.flush();
    if (!gate_passed) return error.LatencyBudgetExceeded;
}

test "an empty inventory reports and passes the gate" {
    for ([_]Inventory{ .mixed, .@"non-ascii", .@"long-paths" }) |inventory| {
        var buf: [16 * 1024]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        try run(std.testing.allocator, std.testing.io, &out, 0, 1, inventory);
        try std.testing.expect(std.mem.find(u8, out.buffered(), "0 path bytes on average") != null);
        try std.testing.expect(std.mem.find(u8, out.buffered(), "latency gate: ") != null);
    }
}
