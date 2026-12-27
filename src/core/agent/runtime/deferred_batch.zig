//! Pure bounded state machine and JSON formatters for tool calls deferred
//! when a running command yields for queued steering (`RULES.md` A2).
//! No I/O, locks, clocks, or globals; callers own all allocated memory.

const std = @import("std");
const agent_frame = @import("../../shared/agent_frame.zig");
const text_utils = @import("../../shared/text_utils.zig");
const types = @import("../../shared/types.zig");
const managed_execution_contract = @import("../../execution/managed_execution_contract.zig");
const file_mutation_contract = @import("../../tooling/file_mutation_contract.zig");

const Allocator = std.mem.Allocator;

pub const batch_id_prefix = "bg-batch-";
const max_batches_per_agent: usize = 8;
const max_queued_calls: usize = managed_execution_contract.max_live_entries;
const max_queued_arg_bytes: usize = 16 * 1024 * 1024;
const max_report_label_bytes: usize = 160;
const max_report_summary_bytes: usize = 512;
const masked_growth: usize = 2;
const completed_ring_cap: usize = max_batches_per_agent * 2;
const EnqueueError = error{ RuntimeStopping, EmptyBatch, QueueFull, OutOfMemory };
const CancelOutcome = enum { stopped, completed, not_found };

/// Fail-closed snapshot of a deferred file mutation target (no in-batch update table).
const MutationGuard = struct {
    canonical_path: []const u8,
    expected_identity: ?file_mutation_contract.FileIdentity = null,
    content_hash: ?[32]u8 = null,
    absent: bool = false,

    /// Caller frees with `deinit`.
    fn clone(self: MutationGuard, alloc: Allocator) Allocator.Error!MutationGuard {
        const path = try alloc.dupe(u8, self.canonical_path);
        return .{ .canonical_path = path, .expected_identity = self.expected_identity, .content_hash = self.content_hash, .absent = self.absent };
    }
    fn deinit(self: MutationGuard, alloc: Allocator) void {
        alloc.free(self.canonical_path);
    }
    fn matches(self: MutationGuard, current: MutationGuard) bool {
        if (!std.mem.eql(u8, self.canonical_path, current.canonical_path) or self.absent != current.absent) return false;
        if (self.absent) return true;
        const a_id = self.expected_identity orelse return false;
        const b_id = current.expected_identity orelse return false;
        if (a_id.device != b_id.device or a_id.inode != b_id.inode or a_id.kind != b_id.kind) return false;
        const a_hash = self.content_hash orelse return false;
        const b_hash = current.content_hash orelse return false;
        return std.mem.eql(u8, &a_hash, &b_hash);
    }
};

const WaitedOn = struct {
    session_id: []const u8,
    state: []const u8,
    exit_code: ?i64 = null,

    fn clone(self: WaitedOn, alloc: Allocator) Allocator.Error!WaitedOn {
        const session_id = try alloc.dupe(u8, self.session_id);
        errdefer alloc.free(session_id);
        const state = try alloc.dupe(u8, self.state);
        return .{ .session_id = session_id, .state = state, .exit_code = self.exit_code };
    }
    fn deinit(self: WaitedOn, alloc: Allocator) void {
        alloc.free(self.session_id);
        alloc.free(self.state);
    }
};

const BatchResultItem = struct { call_id: []const u8, tool: []const u8, status: []const u8, output: []const u8 };

/// Minimal owned carrier for turn-local context passed into a deferred drain.
const CarriedContext = struct {
    root_user_intent_context: ?[]const u8 = null,
    root_user_evidence_complete: bool = false,
    skill_locations: []const []const u8 = &.{},

    fn clone(self: CarriedContext, alloc: Allocator) Allocator.Error!CarriedContext {
        const intent = if (self.root_user_intent_context) |t| try alloc.dupe(u8, t) else null;
        errdefer if (intent) |t| alloc.free(t);
        const skills: []const []const u8 = if (self.skill_locations.len == 0) &.{} else blk: {
            const copy = try alloc.alloc([]const u8, self.skill_locations.len);
            var n: usize = 0;
            errdefer {
                for (copy[0..n]) |s| alloc.free(s);
                alloc.free(copy);
            }
            for (self.skill_locations) |s| {
                copy[n] = try alloc.dupe(u8, s);
                n += 1;
            }
            break :blk copy;
        };
        return .{ .root_user_intent_context = intent, .root_user_evidence_complete = self.root_user_evidence_complete, .skill_locations = skills };
    }
    fn deinit(self: CarriedContext, alloc: Allocator) void {
        if (self.root_user_intent_context) |t| alloc.free(t);
        for (self.skill_locations) |s| alloc.free(s);
        if (self.skill_locations.len > 0) alloc.free(self.skill_locations);
    }
};

pub const QueuedItem = struct {
    identity_call: types.ToolCall,
    group: u32 = 0,
    mutation_guard: ?MutationGuard = null,

    fn clone(self: QueuedItem, alloc: Allocator) Allocator.Error!QueuedItem {
        const call = try types.dupeToolCall(alloc, self.identity_call);
        errdefer types.freeToolCall(alloc, call);
        const guard = if (self.mutation_guard) |g| try g.clone(alloc) else null;
        return .{ .identity_call = call, .group = self.group, .mutation_guard = guard };
    }
    fn deinit(self: QueuedItem, alloc: Allocator) void {
        types.freeToolCall(alloc, self.identity_call);
        if (self.mutation_guard) |g| g.deinit(alloc);
    }
    fn encodedBytes(self: QueuedItem) usize {
        return self.identity_call.name.len +| self.identity_call.id.len +| self.identity_call.arguments_json.len;
    }
};

pub const EnqueueResult = struct { batch_id: u64, generation: u64 };

pub const DeferredBatch = struct {
    batch_id: u64,
    generation: u64,
    turn_id: u64,
    session_generation: u64 = 0,
    ready: bool = false,
    remaining_yield_ms: u64 = 0,
    arg_bytes: usize = 0,
    wait_for_exec_id: ?[]const u8 = null,
    waited_on: ?WaitedOn = null,
    carried_context: CarriedContext = .{},
    items: []QueuedItem = &.{},

    /// Frees every heap allocation owned by this batch using `alloc`.
    pub fn deinit(self: *DeferredBatch, alloc: Allocator) void {
        for (self.items) |item| item.deinit(alloc);
        if (self.items.len > 0) alloc.free(self.items);
        if (self.wait_for_exec_id) |id| alloc.free(id);
        if (self.waited_on) |w| w.deinit(alloc);
        self.carried_context.deinit(alloc);
        self.* = undefined;
    }
};

const Queue = struct {
    batches: std.ArrayList(DeferredBatch) = .empty,
    next_batch_id: u64 = 1,
    queued_calls: usize = 0,
    queued_arg_bytes: usize = 0,
    closed: bool = false,
    completed: [completed_ring_cap]?EnqueueResult = @splat(null),
    completed_cursor: usize = 0,

    fn deinit(self: *Queue, alloc: Allocator) void {
        self.cancelAll(alloc);
        self.batches.deinit(alloc);
    }
    fn close(self: *Queue, alloc: Allocator) void {
        self.closed = true;
        self.cancelAll(alloc);
    }
    fn hasAny(self: *const Queue) bool {
        return self.batches.items.len > 0;
    }
    fn hasReady(self: *const Queue) bool {
        for (self.batches.items) |b| if (b.ready) return true;
        return false;
    }
    fn hasHandle(self: *const Queue, id: []const u8) bool {
        const parsed = parseBatchId(id) orelse return false;
        for (self.batches.items) |b| if (b.batch_id == parsed) return true;
        return false;
    }
    fn removeAt(self: *Queue, index: usize) DeferredBatch {
        const removed = self.batches.orderedRemove(index);
        self.queued_calls -= removed.items.len;
        self.queued_arg_bytes -= removed.arg_bytes;
        return removed;
    }

    /// Deep-copies `items` and metadata into `alloc`. On error, leaves state unchanged.
    fn enqueue(self: *Queue, alloc: Allocator, turn_id: u64, session_generation: u64, generation: u64, items: []const QueuedItem, wait_for_exec_id: ?[]const u8, remaining_yield_ms: u64, carried_context: CarriedContext) EnqueueError!EnqueueResult {
        if (self.closed) return error.RuntimeStopping;
        if (items.len == 0) return error.EmptyBatch;
        if (self.batches.items.len >= max_batches_per_agent or items.len > max_queued_calls - self.queued_calls) return error.QueueFull;
        var added_bytes: usize = 0;
        for (items) |item| {
            added_bytes +|= item.encodedBytes();
            if (added_bytes > max_queued_arg_bytes - self.queued_arg_bytes) return error.QueueFull;
        }
        try self.batches.ensureUnusedCapacity(alloc, 1);
        const owned_items = try alloc.alloc(QueuedItem, items.len);
        var copied: usize = 0;
        errdefer {
            for (owned_items[0..copied]) |item| item.deinit(alloc);
            alloc.free(owned_items);
        }
        for (items) |item| {
            owned_items[copied] = try item.clone(alloc);
            copied += 1;
        }
        const owned_exec_id = if (wait_for_exec_id) |id| try alloc.dupe(u8, id) else null;
        errdefer if (owned_exec_id) |id| alloc.free(id);
        const owned_carried = try carried_context.clone(alloc);
        errdefer owned_carried.deinit(alloc);

        const batch_id = self.next_batch_id;
        self.next_batch_id += 1;
        self.queued_calls += owned_items.len;
        self.queued_arg_bytes += added_bytes;
        self.batches.appendAssumeCapacity(.{ .batch_id = batch_id, .generation = generation, .turn_id = turn_id, .session_generation = session_generation, .ready = owned_exec_id == null or remaining_yield_ms == 0, .remaining_yield_ms = remaining_yield_ms, .arg_bytes = added_bytes, .wait_for_exec_id = owned_exec_id, .carried_context = owned_carried, .items = owned_items });
        return .{ .batch_id = batch_id, .generation = generation };
    }

    fn markReady(self: *Queue, alloc: Allocator, batch_id: u64, generation: u64, waited_on: ?WaitedOn) Allocator.Error!bool {
        for (self.batches.items) |*batch| {
            if (batch.batch_id != batch_id or batch.generation != generation) continue;
            if (waited_on) |summary| {
                const owned = try summary.clone(alloc);
                if (batch.waited_on) |prev| prev.deinit(alloc);
                batch.waited_on = owned;
            }
            batch.ready = true;
            return true;
        }
        return false;
    }

    /// Removes and returns the first ready batch in insertion order. Caller calls `deinit`.
    fn takeNextReady(self: *Queue) ?DeferredBatch {
        for (self.batches.items, 0..) |batch, index| {
            if (!batch.ready) continue;
            const removed = self.removeAt(index);
            self.completed[self.completed_cursor] = .{ .batch_id = removed.batch_id, .generation = removed.generation };
            self.completed_cursor = (self.completed_cursor + 1) % completed_ring_cap;
            return removed;
        }
        return null;
    }

    fn cancelBatch(self: *Queue, alloc: Allocator, batch_id_str: []const u8, generation: u64) CancelOutcome {
        const parsed = parseBatchId(batch_id_str) orelse return .not_found;
        for (self.batches.items, 0..) |batch, index| {
            if (batch.batch_id != parsed) continue;
            if (batch.generation != generation) return .not_found;
            var removed = self.removeAt(index);
            removed.deinit(alloc);
            return .stopped;
        }
        for (self.completed) |maybe| if (maybe) |e| if (e.batch_id == parsed and e.generation == generation) return .completed;
        return .not_found;
    }

    fn cancelAll(self: *Queue, alloc: Allocator) void {
        for (self.batches.items) |*batch| batch.deinit(alloc);
        self.batches.clearRetainingCapacity();
        self.queued_calls = 0;
        self.queued_arg_bytes = 0;
    }
};

fn parseBatchId(text: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, text, batch_id_prefix)) return null;
    const digits = text[batch_id_prefix.len..];
    if (digits.len == 0 or digits[0] == '0') return null;
    for (digits) |b| if (!std.ascii.isDigit(b)) return null;
    return std.fmt.parseUnsigned(u64, digits, 10) catch null;
}

fn formatBatchId(buf: *[32]u8, batch_id: u64) []const u8 {
    return std.fmt.bufPrint(buf, "{s}{d}", .{ batch_id_prefix, batch_id }) catch unreachable;
}

/// Masks secrets using a 2x scratch buffer before truncating to `cap` bytes on a UTF-8 boundary.
fn maskAndBound(comptime cap: usize, out: *[cap * masked_growth]u8, text: []const u8) []const u8 {
    const masked = text_utils.maskSecretsCutShortInto(out.len, out, text);
    var end = @min(masked.len, cap);
    while (end > 0 and end < masked.len and (masked[end] & 0xc0) == 0x80) : (end -= 1) {}
    return masked[0..end];
}

fn stringifyOwned(alloc: Allocator, prefix: []const u8, payload: anytype) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    out.writer.writeAll(prefix) catch return error.OutOfMemory;
    std.json.Stringify.value(payload, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Formats a single-line JSON receipt for a deferred tool call. Caller frees with `alloc`.
fn formatQueuedReceipt(alloc: Allocator, batch_id: u64, call_id: []const u8, tool: []const u8, group: u32, waited_on_session_id: ?[]const u8) Allocator.Error![]u8 {
    var id_buf: [32]u8 = undefined;
    const handle = formatBatchId(&id_buf, batch_id);
    const tail = if (waited_on_session_id) |w| try alloc.print(" before stopping \"{s}\".", .{w}) else try alloc.dupe(u8, ".");
    defer alloc.free(tail);
    const notice = try alloc.print(
        "New steering arrived, so this call moved to the background in its original order and will still run once earlier calls finish. Calls with the same group number run in parallel; higher groups wait for earlier groups. Do not reissue it, and do not call shell(action=\"interact\") on \"{s}\". To stop all remaining calls in this step, call shell(action=\"stop\", session_id=\"{s}\"){s}",
        .{ handle, handle, tail },
    );
    defer alloc.free(notice);
    return stringifyOwned(alloc, "", .{ .session_id = handle, .batch_id = handle, .call_id = call_id, .tool = tool, .state = "queued", .group = group, .waiting_on = waited_on_session_id, .output_delta = "", .steering_notice = notice });
}

/// Formats `agent_frame.background_tool_header` plus one JSON line. Masks secrets on
/// `agent_label` and `summary_output` before truncation. Caller frees with `alloc`.
fn formatBatchReport(alloc: Allocator, agent_label: []const u8, batch_id: u64, outcome: []const u8, summary_output: []const u8, waited_on: ?WaitedOn, results: []const BatchResultItem) Allocator.Error![]u8 {
    var id_buf: [32]u8 = undefined;
    var label_buf: [max_report_label_bytes * masked_growth]u8 = undefined;
    var summary_buf: [max_report_summary_bytes * masked_growth]u8 = undefined;
    return stringifyOwned(alloc, agent_frame.background_tool_header, .{ .agent = maskAndBound(max_report_label_bytes, &label_buf, agent_label), .child_id = formatBatchId(&id_buf, batch_id), .outcome = outcome, .output = maskAndBound(max_report_summary_bytes, &summary_buf, summary_output), .waited_on = waited_on, .results = results });
}

test "deferred_batch: constants, ids, MutationGuard, and WaitedOn contracts" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqualStrings("bg-batch-", batch_id_prefix);
    try std.testing.expectEqual(@as(usize, 8), max_batches_per_agent);
    try std.testing.expectEqual(managed_execution_contract.max_live_entries, max_queued_calls);
    try std.testing.expectEqual(@as(usize, 16 * 1024 * 1024), max_queued_arg_bytes);
    try std.testing.expectEqual(@as(usize, 16), completed_ring_cap);

    var id_buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("bg-batch-1", formatBatchId(&id_buf, 1));
    try std.testing.expectEqualStrings("bg-batch-42", formatBatchId(&id_buf, 42));
    try std.testing.expectEqual(@as(?u64, 1), parseBatchId("bg-batch-1"));
    try std.testing.expectEqual(@as(?u64, 9876543210), parseBatchId("bg-batch-9876543210"));
    for ([_][]const u8{
        "",
        "bg-batch-",
        "bg-batch-0",
        "bg-batch-01",
        "bg-batch-1_0",
        "bg-batch-1a",
        "bg-batch--1",
        "bg-1",
        "shell-1",
        "bg-batch-99999999999999999999999",
    }) |bad| {
        try std.testing.expectEqual(@as(?u64, null), parseBatchId(bad));
    }

    const id_a: file_mutation_contract.FileIdentity = .{ .device = 1, .inode = 2, .kind = .file };
    const id_b: file_mutation_contract.FileIdentity = .{ .device = 1, .inode = 3, .kind = .file };
    const id_dir: file_mutation_contract.FileIdentity = .{ .device = 1, .inode = 2, .kind = .directory };
    const hash_a: [32]u8 = @splat(0xaa);
    const hash_b: [32]u8 = @splat(0xbb);
    const base: MutationGuard = .{
        .canonical_path = "/repo/a.txt",
        .expected_identity = id_a,
        .content_hash = hash_a,
        .absent = false,
    };
    const cloned = try base.clone(alloc);
    defer cloned.deinit(alloc);
    try std.testing.expect(base.matches(cloned));
    try std.testing.expect(!base.matches(.{ .canonical_path = "/repo/b.txt", .expected_identity = id_a, .content_hash = hash_a }));
    try std.testing.expect(!base.matches(.{ .canonical_path = "/repo/a.txt", .expected_identity = id_b, .content_hash = hash_a }));
    try std.testing.expect(!base.matches(.{ .canonical_path = "/repo/a.txt", .expected_identity = id_dir, .content_hash = hash_a }));
    try std.testing.expect(!base.matches(.{ .canonical_path = "/repo/a.txt", .expected_identity = id_a, .content_hash = hash_b }));
    try std.testing.expect(!base.matches(.{ .canonical_path = "/repo/a.txt", .expected_identity = null, .content_hash = hash_a }));
    try std.testing.expect(!base.matches(.{ .canonical_path = "/repo/a.txt", .expected_identity = id_a, .content_hash = null }));
    try std.testing.expect(!base.matches(.{ .canonical_path = "/repo/a.txt", .absent = true }));

    const absent_guard: MutationGuard = .{ .canonical_path = "/repo/new.txt", .absent = true };
    try std.testing.expect(absent_guard.matches(.{ .canonical_path = "/repo/new.txt", .absent = true }));
    try std.testing.expect(!absent_guard.matches(.{ .canonical_path = "/repo/new.txt", .expected_identity = id_a, .content_hash = hash_a }));

    const waited: WaitedOn = .{ .session_id = "shell-1", .state = "completed", .exit_code = 0 };
    const waited_copy = try waited.clone(alloc);
    defer waited_copy.deinit(alloc);
    try std.testing.expectEqualStrings("shell-1", waited_copy.session_id);
    try std.testing.expectEqualStrings("completed", waited_copy.state);
    try std.testing.expectEqual(@as(?i64, 0), waited_copy.exit_code);
}

test "deferred_batch: queue lifecycle, first-ready order, cancellation, and caps" {
    const alloc = std.testing.allocator;
    const makeItem = struct {
        fn call(id: []const u8, name: []const u8, args: []const u8) QueuedItem {
            return .{ .identity_call = .{ .id = id, .name = name, .arguments_json = args }, .group = 1 };
        }
    }.call;

    // Lifecycle, first-ready selection, stale generation, cancel outcomes.
    {
        var q: Queue = .{};
        defer q.deinit(alloc);
        try std.testing.expect(!q.hasAny());
        try std.testing.expect(!q.hasReady());
        try std.testing.expect(q.takeNextReady() == null);
        try std.testing.expectError(EnqueueError.EmptyBatch, q.enqueue(alloc, 1, 1, 10, &.{}, null, 0, .{}));

        const skills = [_][]const u8{ "/skills/one", "/skills/two" };
        const carried: CarriedContext = .{
            .root_user_intent_context = "check files",
            .root_user_evidence_complete = true,
            .skill_locations = &skills,
        };
        const items1 = [_]QueuedItem{.{
            .identity_call = .{ .id = "c1", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" },
            .group = 1,
            .mutation_guard = .{ .canonical_path = "/repo/a.txt", .absent = true },
        }};
        const r1 = try q.enqueue(alloc, 1, 1, 10, &items1, "shell-1", 5_000, carried);
        const r2 = try q.enqueue(alloc, 1, 1, 10, &.{makeItem("c2", "read_file", "{\"path\":\"b.txt\"}")}, "shell-2", 5_000, .{});
        const r3 = try q.enqueue(alloc, 1, 1, 10, &.{makeItem("c3", "write_file", "{\"path\":\"c.txt\"}")}, null, 0, .{});
        try std.testing.expect(q.hasAny());
        try std.testing.expect(q.hasReady());
        try std.testing.expect(q.hasHandle("bg-batch-1"));
        try std.testing.expect(!q.hasHandle("bg-batch-0"));

        // r3 (no barrier) is ready immediately before unready r1 and r2.
        var b3: DeferredBatch = q.takeNextReady().?;
        defer b3.deinit(alloc);
        try std.testing.expectEqual(r3.batch_id, b3.batch_id);
        try std.testing.expect(!q.hasReady());

        // Stale generation is ignored on markReady and cancelBatch.
        try std.testing.expect(!try q.markReady(alloc, r2.batch_id, 999, .{ .session_id = "shell-2", .state = "completed", .exit_code = 0 }));
        try std.testing.expectEqual(CancelOutcome.not_found, q.cancelBatch(alloc, "bg-batch-2", 999));

        // Marking r2 ready with waited_on (and replacing waited_on) yields r2 before unready r1.
        try std.testing.expect(try q.markReady(alloc, r2.batch_id, r2.generation, .{ .session_id = "shell-2", .state = "running" }));
        try std.testing.expect(try q.markReady(alloc, r2.batch_id, r2.generation, .{ .session_id = "shell-2", .state = "completed", .exit_code = 2 }));
        var b2 = q.takeNextReady().?;
        defer b2.deinit(alloc);
        try std.testing.expectEqual(r2.batch_id, b2.batch_id);
        try std.testing.expectEqual(@as(?i64, 2), b2.waited_on.?.exit_code);
        try std.testing.expectEqual(CancelOutcome.completed, q.cancelBatch(alloc, "bg-batch-2", r2.generation));
        try std.testing.expectEqual(CancelOutcome.not_found, q.cancelBatch(alloc, "bg-batch-2", 999));

        // Cancel waiting r1 -> stopped, then not_found.
        try std.testing.expectEqual(CancelOutcome.stopped, q.cancelBatch(alloc, "bg-batch-1", r1.generation));
        try std.testing.expectEqual(CancelOutcome.not_found, q.cancelBatch(alloc, "bg-batch-1", r1.generation));
        try std.testing.expect(!q.hasAny());
        try std.testing.expectEqual(@as(usize, 0), q.queued_calls);
        try std.testing.expectEqual(@as(usize, 0), q.queued_arg_bytes);

        // Completed ring evicts oldest after completed_ring_cap entries.
        const first_ring = try q.enqueue(alloc, 2, 1, 20, &.{makeItem("k0", "read_file", "{}")}, null, 0, .{});
        var taken0 = q.takeNextReady().?;
        taken0.deinit(alloc);
        for (0..completed_ring_cap) |_| {
            _ = try q.enqueue(alloc, 2, 1, 20, &.{makeItem("k", "read_file", "{}")}, "shell-x", 0, .{});
            var taken = q.takeNextReady().?;
            taken.deinit(alloc);
        }
        var old_buf: [32]u8 = undefined;
        try std.testing.expectEqual(CancelOutcome.not_found, q.cancelBatch(alloc, formatBatchId(&old_buf, first_ring.batch_id), first_ring.generation));

        // close cancels remaining batches and rejects future enqueues.
        _ = try q.enqueue(alloc, 3, 1, 30, &.{makeItem("z", "read_file", "{}")}, "shell-z", 1_000, .{});
        q.close(alloc);
        try std.testing.expect(!q.hasAny());
        try std.testing.expectError(EnqueueError.RuntimeStopping, q.enqueue(alloc, 3, 1, 30, &.{makeItem("z", "read_file", "{}")}, null, 0, .{}));
    }

    // Batch count cap (8).
    {
        var q: Queue = .{};
        defer q.deinit(alloc);
        for (0..max_batches_per_agent) |_| {
            _ = try q.enqueue(alloc, 1, 1, 1, &.{makeItem("c", "read_file", "{}")}, "s", 10, .{});
        }
        try std.testing.expectError(EnqueueError.QueueFull, q.enqueue(alloc, 1, 1, 1, &.{makeItem("c", "read_file", "{}")}, "s", 10, .{}));
        try std.testing.expectEqual(max_batches_per_agent, q.batches.items.len);
        q.cancelAll(alloc);
        try std.testing.expectEqual(@as(usize, 0), q.queued_calls);
    }

    // Total call count cap (64).
    {
        var q: Queue = .{};
        defer q.deinit(alloc);
        var half: [max_queued_calls / 2]QueuedItem = undefined;
        for (&half) |*slot| slot.* = makeItem("c", "read_file", "{}");
        _ = try q.enqueue(alloc, 1, 1, 1, &half, "s", 10, .{});
        _ = try q.enqueue(alloc, 1, 1, 1, &half, "s", 10, .{});
        try std.testing.expectError(EnqueueError.QueueFull, q.enqueue(alloc, 1, 1, 1, &.{makeItem("extra", "read_file", "{}")}, "s", 10, .{}));
        try std.testing.expectEqual(max_queued_calls, q.queued_calls);
    }

    // Total argument byte cap (16 MiB) leaves queue unchanged on rejection.
    {
        var q: Queue = .{};
        defer q.deinit(alloc);
        const chunk = try alloc.alloc(u8, max_queued_arg_bytes / 2);
        defer alloc.free(chunk);
        @memset(chunk, 'a');
        const big_items = [_]QueuedItem{
            makeItem("1", "write_file", chunk),
            makeItem("2", "write_file", chunk),
            makeItem("3", "write_file", chunk),
        };
        try std.testing.expectError(EnqueueError.QueueFull, q.enqueue(alloc, 1, 1, 1, &big_items, null, 0, .{}));
        try std.testing.expect(!q.hasAny());
        try std.testing.expectEqual(@as(usize, 0), q.queued_arg_bytes);
    }
}

test "deferred_batch: maskAndBound and JSON receipt/report formatters" {
    const alloc = std.testing.allocator;

    // Secret masking before truncation.
    var mask_buf: [64 * masked_growth]u8 = undefined;
    const secret_input = "TOKEN=\"a\"'b\n\x1b'&0sk_live_H...";
    const masked = maskAndBound(64, &mask_buf, secret_input);
    try std.testing.expect(std.mem.find(u8, masked, "[redacted]") != null);
    try std.testing.expect(std.mem.find(u8, masked, "sk_live_H") == null);

    // UTF-8-safe truncation never splits a multi-byte scalar.
    var utf8_buf: [3 * masked_growth]u8 = undefined;
    const cut = maskAndBound(3, &utf8_buf, "ab\xc3\xa9");
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut));
    try std.testing.expectEqualStrings("ab", cut);

    // Receipt: with and without waited_on_session_id, single-line JSON, output_delta "".
    const receipt = try formatQueuedReceipt(alloc, 3, "call_\"2\"\n", "read_file", 1, "shell-1");
    defer alloc.free(receipt);
    try std.testing.expect(std.mem.findScalar(u8, receipt, '\n') == null);
    var parsed_r = try std.json.parseFromSlice(std.json.Value, alloc, receipt, .{});
    defer parsed_r.deinit();
    try std.testing.expectEqualStrings("bg-batch-3", parsed_r.value.object.get("session_id").?.string);
    try std.testing.expectEqualStrings("bg-batch-3", parsed_r.value.object.get("batch_id").?.string);
    try std.testing.expectEqualStrings("call_\"2\"\n", parsed_r.value.object.get("call_id").?.string);
    try std.testing.expectEqualStrings("queued", parsed_r.value.object.get("state").?.string);
    try std.testing.expectEqualStrings("shell-1", parsed_r.value.object.get("waiting_on").?.string);
    try std.testing.expectEqualStrings("", parsed_r.value.object.get("output_delta").?.string);

    const receipt_no_wait = try formatQueuedReceipt(alloc, 4, "c4", "read_file", 2, null);
    defer alloc.free(receipt_no_wait);
    try std.testing.expect(std.mem.find(u8, receipt_no_wait, "\"waiting_on\"") == null);

    // Report: header + single JSON line, masks agent/output, handles exit_code present vs omitted.
    const items = [_]BatchResultItem{.{
        .call_id = "c2",
        .tool = "read_file",
        .status = "success",
        .output = "line1\nline2\"q\"",
    }};
    const report = try formatBatchReport(alloc, "Read " ++ secret_input, 3, "completed", "Summary " ++ secret_input, .{ .session_id = "shell-1", .state = "completed", .exit_code = 0 }, &items);
    defer alloc.free(report);
    try std.testing.expect(std.mem.startsWith(u8, report, agent_frame.background_tool_header));
    const json_line = report[agent_frame.background_tool_header.len..];
    try std.testing.expect(std.mem.findScalar(u8, json_line, '\n') == null);
    try std.testing.expect(std.mem.find(u8, json_line, "sk_live_H") == null);
    var parsed_rep = try std.json.parseFromSlice(std.json.Value, alloc, json_line, .{});
    defer parsed_rep.deinit();
    try std.testing.expectEqualStrings("bg-batch-3", parsed_rep.value.object.get("child_id").?.string);
    try std.testing.expectEqual(@as(i64, 0), parsed_rep.value.object.get("waited_on").?.object.get("exit_code").?.integer);

    const report_no_code = try formatBatchReport(alloc, "Read a.txt", 3, "completed", "ok", .{ .session_id = "shell-1", .state = "running" }, &items);
    defer alloc.free(report_no_code);
    try std.testing.expect(std.mem.find(u8, report_no_code, "\"exit_code\"") == null);
}

test "deferred_batch: fixed-seed random queue sequence invariants" {
    const alloc = std.testing.allocator;
    const seed: u64 = 0xdefe_1234_9876_5432;
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    const ModelBatch = struct { id: u64, gen: u64, calls: usize, ready: bool };
    var model: std.ArrayList(ModelBatch) = .empty;
    defer model.deinit(alloc);
    var q: Queue = .{};
    defer q.deinit(alloc);
    var gen: u64 = 1;

    for (0..250) |step| {
        errdefer std.debug.print("seed=0x{x} step={d}\n", .{ seed, step });
        const op = rng.intRangeLessThan(u8, 0, 5);
        switch (op) {
            0 => {
                const n = rng.intRangeAtMost(usize, 1, 4);
                var items: [4]QueuedItem = undefined;
                for (0..n) |i| items[i] = .{ .identity_call = .{ .id = "c", .name = "read_file", .arguments_json = "{}" } };
                const wait_id: ?[]const u8 = if (rng.boolean()) "shell-1" else null;
                const rem: u64 = if (wait_id != null) 1_000 else 0;
                if (q.enqueue(alloc, 1, 1, gen, items[0..n], wait_id, rem, .{})) |res| {
                    try model.append(alloc, .{ .id = res.batch_id, .gen = res.generation, .calls = n, .ready = wait_id == null });
                } else |err| {
                    try std.testing.expectEqual(EnqueueError.QueueFull, err);
                }
            },
            1 => if (model.items.len > 0) {
                const idx = rng.intRangeLessThan(usize, 0, model.items.len);
                const stale = rng.boolean();
                const ok = try q.markReady(alloc, model.items[idx].id, if (stale) model.items[idx].gen + 1 else model.items[idx].gen, null);
                try std.testing.expectEqual(!stale, ok);
                if (!stale) model.items[idx].ready = true;
            },
            2 => {
                const expected_idx: ?usize = blk: {
                    for (model.items, 0..) |m, i| if (m.ready) break :blk i;
                    break :blk null;
                };
                if (q.takeNextReady()) |taken_val| {
                    var taken = taken_val;
                    defer taken.deinit(alloc);
                    const idx = expected_idx orelse return error.TestUnexpectedResult;
                    try std.testing.expectEqual(model.items[idx].id, taken.batch_id);
                    _ = model.orderedRemove(idx);
                } else {
                    try std.testing.expectEqual(@as(?usize, null), expected_idx);
                }
            },
            3 => if (model.items.len > 0) {
                const idx = rng.intRangeLessThan(usize, 0, model.items.len);
                var buf: [32]u8 = undefined;
                const handle = formatBatchId(&buf, model.items[idx].id);
                const outcome = q.cancelBatch(alloc, handle, model.items[idx].gen);
                try std.testing.expectEqual(CancelOutcome.stopped, outcome);
                _ = model.orderedRemove(idx);
            },
            else => {
                q.cancelAll(alloc);
                model.clearRetainingCapacity();
                gen += 1;
            },
        }
        var expected_calls: usize = 0;
        var expected_ready = false;
        for (model.items) |m| {
            expected_calls += m.calls;
            if (m.ready) expected_ready = true;
        }
        try std.testing.expectEqual(model.items.len > 0, q.hasAny());
        try std.testing.expectEqual(expected_ready, q.hasReady());
        try std.testing.expectEqual(expected_calls, q.queued_calls);
    }
}

test "deferred_batch: enqueue, markReady, and formatters stay leak-free on OOM" {
    const Sweep = struct {
        fn run(a: Allocator) !void {
            var q: Queue = .{};
            defer q.deinit(a);
            const skills = [_][]const u8{"/skills/a"};
            const items = [_]QueuedItem{.{
                .identity_call = .{ .id = "c1", .name = "edit_file", .arguments_json = "{\"path\":\"a.txt\"}" },
                .group = 1,
                .mutation_guard = .{ .canonical_path = "/repo/a.txt", .absent = true },
            }};
            const res = try q.enqueue(a, 1, 1, 1, &items, "shell-1", 100, .{
                .root_user_intent_context = "intent",
                .skill_locations = &skills,
            });
            _ = try q.markReady(a, res.batch_id, res.generation, .{ .session_id = "shell-1", .state = "completed", .exit_code = 0 });
            const receipt = try formatQueuedReceipt(a, res.batch_id, "c1", "edit_file", 1, "shell-1");
            a.free(receipt);
            const rep = try formatBatchReport(a, "Edited a.txt", res.batch_id, "completed", "ok", .{ .session_id = "shell-1", .state = "completed", .exit_code = 0 }, &.{.{ .call_id = "c1", .tool = "edit_file", .status = "success", .output = "ok" }});
            a.free(rep);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Sweep.run, .{});
}
