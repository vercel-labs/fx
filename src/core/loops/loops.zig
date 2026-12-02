//! The loops one conversation holds for `/loop`: parsing the command, and
//! deciding when each loop is due and what a run's outcome means. It owns no
//! clock and does no I/O; the app passes the time in and starts the runs.
//! The app also passes paired clock samples to save and restore snapshots.

const std = @import("std");
const json_decode = @import("../shared/json_decode.zig");

const Allocator = std.mem.Allocator;

/// The most loops one conversation holds. Each run is a full agent turn and
/// loops never expire, so the cap bounds what a forgotten loop set costs.
pub const max_loops: usize = 10;
pub const min_interval_ms: u64 = 60_000;
/// A loop that waits longer than a year is a typo, not a schedule.
pub const max_interval_ms: u64 = 365 * 24 * 60 * 60_000;
pub const max_prompt_bytes: usize = 4_000;
pub const max_snapshot_bytes: usize = 256 * 1024;
const max_workspace_bytes: usize = 4_096;
const snapshot_version: u32 = 1;
/// Consecutive failed runs after which a loop pauses instead of spending
/// every interval on a failure nobody sees.
pub const pause_after_failures: u8 = 3;

pub const Target = union(enum) { all, id: u32 };

pub const Command = union(enum) {
    list,
    arm: struct { interval_ms: u64, prompt: []const u8 },
    pause: Target,
    resume_loop: Target,
    remove: Target,
};

pub const ParseError = error{ MissingPrompt, InvalidInterval, IntervalTooShort, IntervalTooLong, PromptTooLong, InvalidId };

/// Reads the text after `/loop`. Returned slices borrow `payload`.
pub fn parseCommand(payload: []const u8) ParseError!Command {
    const text = std.mem.trim(u8, payload, " \t");
    if (text.len == 0) return .list;
    const first_end = std.mem.findAny(u8, text, " \t") orelse text.len;
    const first = text[0..first_end];
    const rest = std.mem.trim(u8, text[first_end..], " \t");
    // `remove` matches the verb `/mcp`, `/skills`, and `/workspace` use to
    // delete an item; `pause` keeps the loop for `resume`.
    if (std.mem.eql(u8, first, "pause")) return .{ .pause = try parseTarget(rest) };
    if (std.mem.eql(u8, first, "resume")) return .{ .resume_loop = try parseTarget(rest) };
    if (std.mem.eql(u8, first, "remove")) return .{ .remove = try parseTarget(rest) };
    const interval_ms = try parseInterval(first);
    if (rest.len == 0) return error.MissingPrompt;
    if (rest.len > max_prompt_bytes) return error.PromptTooLong;
    return .{ .arm = .{ .interval_ms = interval_ms, .prompt = rest } };
}

fn parseTarget(text: []const u8) ParseError!Target {
    if (std.mem.eql(u8, text, "all")) return .all;
    return .{ .id = std.fmt.parseInt(u32, text, 10) catch return error.InvalidId };
}

/// Reads an interval such as `90s`, `5m`, `2h`, or `1d`, in milliseconds.
pub fn parseInterval(token: []const u8) ParseError!u64 {
    if (token.len < 2) return error.InvalidInterval;
    const unit_ms: u64 = switch (token[token.len - 1]) {
        's' => 1_000,
        'm' => 60_000,
        'h' => 60 * 60_000,
        'd' => 24 * 60 * 60_000,
        else => return error.InvalidInterval,
    };
    const digits = token[0 .. token.len - 1];
    for (digits) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidInterval;
    const amount = std.fmt.parseInt(u64, digits, 10) catch |err| switch (err) {
        error.Overflow => return error.IntervalTooLong,
        error.InvalidCharacter => return error.InvalidInterval,
    };
    const interval_ms = std.math.mul(u64, amount, unit_ms) catch return error.IntervalTooLong;
    if (interval_ms > max_interval_ms) return error.IntervalTooLong;
    if (interval_ms < min_interval_ms) return error.IntervalTooShort;
    return interval_ms;
}

/// How a run's turn ended. Mirrors `types.TurnPresentationOutcome`; only
/// `failed` counts toward a pause.
pub const Outcome = enum { completed, interrupted, failed, paused };

pub const State = enum { waiting, running, paused };

/// Why a paused loop stopped running, so the list can say what to fix.
pub const PauseReason = enum { user, failures };

pub const Loop = struct {
    id: u32,
    interval_ms: u64,
    /// Owned by `Loops`.
    prompt: []const u8,
    /// Owned by `Loops` when set. Null only for live loops without a binding.
    workspace: ?[]const u8 = null,
    state: State,
    next_due_ms: i64,
    /// The reserved slot for a decoded running loop. It cannot run until rebased.
    recovered_slot_utc_ms: ?i64 = null,
    /// The turn a running loop started; 0 when none is running or while reserving it.
    running_turn_id: u64 = 0,
    runs: u32 = 0,
    consecutive_failures: u8 = 0,
    /// Meaningful only while `state` is `paused`.
    pause_reason: PauseReason = .failures,

    fn clone(self: Loop, alloc: Allocator) error{OutOfMemory}!Loop {
        var copy = self;
        copy.prompt = try alloc.dupe(u8, self.prompt);
        errdefer alloc.free(copy.prompt);
        if (self.workspace) |workspace| copy.workspace = try alloc.dupe(u8, workspace);
        return copy;
    }

    fn free(self: Loop, alloc: Allocator) void {
        alloc.free(self.prompt);
        if (self.workspace) |workspace| alloc.free(workspace);
    }
};

const Snapshot = struct {
    version: u32,
    next_id: u32,
    loops: []const Record,

    const Record = struct {
        id: u32,
        prompt: []const u8,
        workspace: []const u8,
        interval_ms: u64,
        state: State,
        due_utc_ms: i64,
        runs: u32,
        consecutive_failures: u8,
        pause_reason: PauseReason,
    };

    fn validate(self: Snapshot) SnapshotError!void {
        if (self.version != snapshot_version) return error.UnsupportedSnapshotVersion;
        if (self.next_id == 0 or self.loops.len > max_loops) return error.InvalidSnapshot;
        for (self.loops, 0..) |loop, i| {
            if (loop.id == 0 or loop.id >= self.next_id) return error.InvalidSnapshot;
            for (self.loops[0..i]) |other| if (other.id == loop.id) return error.InvalidSnapshot;
            if (loop.interval_ms < min_interval_ms or loop.interval_ms > max_interval_ms) return error.InvalidSnapshot;
            if (loop.prompt.len == 0 or loop.prompt.len > max_prompt_bytes or !std.unicode.utf8ValidateSlice(loop.prompt)) return error.InvalidSnapshot;
            const workspace = loop.workspace;
            if (workspace.len == 0 or workspace.len > max_workspace_bytes or workspace[0] != '/' or
                std.mem.findScalar(u8, workspace, 0) != null or !std.unicode.utf8ValidateSlice(workspace)) return error.InvalidSnapshot;
            if (loop.state == .running and loop.runs == 0) return error.InvalidSnapshot;
            const failure_paused = loop.state == .paused and loop.pause_reason == .failures;
            if (failure_paused and loop.consecutive_failures != pause_after_failures) return error.InvalidSnapshot;
            if (!failure_paused and loop.consecutive_failures >= pause_after_failures) return error.InvalidSnapshot;
        }
    }
};

pub const SnapshotError = error{ OutOfMemory, InvalidSnapshot, UnsupportedSnapshotVersion, SnapshotTooLarge };

pub const Finished = struct { id: u32, failed: bool, failures: u8, paused: bool };

pub const Loops = struct {
    items: std.ArrayList(Loop) = .empty,
    next_id: u32 = 1,
    /// Test hook: the wait between runs for every loop, in place of each
    /// loop's interval. Lists and notices still show the interval.
    wait_override_ms: ?u64 = null,

    /// Returns an independent set. The caller owns it and calls `deinit`.
    pub fn clone(self: *const Loops, alloc: Allocator) error{OutOfMemory}!Loops {
        var copy: Loops = .{ .next_id = self.next_id, .wait_override_ms = self.wait_override_ms };
        errdefer copy.deinit(alloc);
        try copy.items.ensureTotalCapacity(alloc, self.count());
        for (self.items.items) |loop| copy.items.appendAssumeCapacity(try loop.clone(alloc));
        return copy;
    }

    /// Returns an owned versioned snapshot. Process-monotonic deadlines become UTC slots.
    pub fn encodeSnapshot(self: *const Loops, alloc: Allocator, wall_ms: i64, mono_ms: i64) SnapshotError![]u8 {
        if (self.count() > max_loops) return error.InvalidSnapshot;
        var records: [max_loops]Snapshot.Record = undefined;
        for (self.items.items, records[0..self.count()]) |loop, *record| {
            record.* = .{
                .id = loop.id,
                .prompt = loop.prompt,
                .workspace = loop.workspace orelse return error.InvalidSnapshot,
                .interval_ms = loop.interval_ms,
                .state = if (loop.recovered_slot_utc_ms != null) .running else loop.state,
                .due_utc_ms = loop.recovered_slot_utc_ms orelse try translateSlot(loop.next_due_ms, mono_ms, wall_ms),
                .runs = loop.runs,
                .consecutive_failures = loop.consecutive_failures,
                .pause_reason = loop.pause_reason,
            };
        }
        const snapshot: Snapshot = .{ .version = snapshot_version, .next_id = self.next_id, .loops = records[0..self.count()] };
        try snapshot.validate();
        const encoded = try std.json.Stringify.valueAlloc(alloc, snapshot, .{});
        errdefer alloc.free(encoded);
        if (encoded.len > max_snapshot_bytes) return error.SnapshotTooLarge;
        return encoded;
    }

    /// Loads a snapshot into an independent set. The caller owns it and calls `deinit`.
    pub fn decodeSnapshot(alloc: Allocator, bytes: []const u8, wall_ms: i64, mono_ms: i64, wait_override_ms: ?u64) SnapshotError!Loops {
        if (bytes.len > max_snapshot_bytes) return error.SnapshotTooLarge;
        if (wait_override_ms) |wait| if (wait == 0 or wait > max_interval_ms) return error.InvalidSnapshot;
        const parsed = json_decode.parseFromSlice(Snapshot, alloc, bytes, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidSnapshot,
        };
        defer parsed.deinit();
        const snapshot = parsed.value;
        try snapshot.validate();

        var restored: Loops = .{ .next_id = snapshot.next_id, .wait_override_ms = wait_override_ms };
        errdefer restored.deinit(alloc);
        try restored.items.ensureTotalCapacity(alloc, snapshot.loops.len);
        for (snapshot.loops) |record| {
            const wait_ms = wait_override_ms orelse record.interval_ms;
            const slot = switch (record.state) {
                .paused => record.due_utc_ms,
                .waiting => if (record.due_utc_ms < wall_ms) try nextSlot(record.due_utc_ms, wall_ms, wait_ms) else record.due_utc_ms,
                .running => try nextSlot(record.due_utc_ms, wall_ms, wait_ms),
            };
            const prototype: Loop = .{
                .id = record.id,
                .prompt = record.prompt,
                .workspace = record.workspace,
                .interval_ms = record.interval_ms,
                .state = if (record.state == .running) .waiting else record.state,
                .next_due_ms = try translateSlot(slot, wall_ms, mono_ms),
                .recovered_slot_utc_ms = if (record.state == .running) record.due_utc_ms else null,
                .runs = record.runs,
                .consecutive_failures = record.consecutive_failures,
                .pause_reason = record.pause_reason,
            };
            restored.items.appendAssumeCapacity(try prototype.clone(alloc));
        }
        return restored;
    }

    /// Once turn recovery clears, advance decoded reservations past their original slot.
    pub fn rebaseRecovered(self: *Loops, wall_ms: i64, mono_ms: i64) void {
        for (self.items.items) |*loop| {
            const reserved = loop.recovered_slot_utc_ms orelse continue;
            // If the clock moved outside the representable range, leave the loop held.
            const slot = nextSlot(reserved, wall_ms, self.waitMs(loop.*)) catch continue;
            loop.next_due_ms = translateSlot(slot, wall_ms, mono_ms) catch continue;
            loop.recovered_slot_utc_ms = null;
        }
    }

    /// Copies `prompt`. The first run is due at `now_ms`, so arming shows at
    /// once whether the prompt works; later runs wait one interval each.
    pub fn arm(self: *Loops, alloc: Allocator, interval_ms: u64, prompt: []const u8, now_ms: i64) error{ TooManyLoops, OutOfMemory }!u32 {
        // Reserve the final value as the exhausted cursor; IDs never wrap or repeat.
        if (self.items.items.len >= max_loops or self.next_id == std.math.maxInt(u32)) return error.TooManyLoops;
        const owned = try alloc.dupe(u8, prompt);
        errdefer alloc.free(owned);
        const id = self.next_id;
        try self.items.append(alloc, .{
            .id = id,
            .interval_ms = interval_ms,
            .prompt = owned,
            .state = .waiting,
            .next_due_ms = now_ms,
        });
        self.next_id += 1;
        return id;
    }

    /// Removes the loop `target` names, or every loop; how many it removed.
    pub fn remove(self: *Loops, alloc: Allocator, target: Target) error{UnknownLoop}!usize {
        switch (target) {
            .all => return self.endAll(alloc),
            .id => |id| {
                const index = self.indexOf(id) orelse return error.UnknownLoop;
                self.items.orderedRemove(index).free(alloc);
                return 1;
            },
        }
    }

    /// Pauses the loop `target` names, or every loop not already paused;
    /// how many it paused. A run in progress finishes, but its result no
    /// longer counts, since the loop it belonged to is paused.
    pub fn pause(self: *Loops, target: Target) error{ UnknownLoop, AlreadyPaused }!usize {
        switch (target) {
            .id => |id| {
                const loop = &self.items.items[self.indexOf(id) orelse return error.UnknownLoop];
                if (loop.state == .paused) return error.AlreadyPaused;
                pauseByUser(loop);
                return 1;
            },
            .all => {
                var paused: usize = 0;
                for (self.items.items) |*loop| {
                    if (loop.state == .paused) continue;
                    pauseByUser(loop);
                    paused += 1;
                }
                return paused;
            },
        }
    }

    /// Restarts the paused loop `target` names, or every paused loop, with
    /// the next run due at `now_ms`, so the fix that prompted the resume
    /// shows up without waiting an interval; how many it restarted.
    pub fn resumeLoop(self: *Loops, target: Target, now_ms: i64) error{ UnknownLoop, NotPaused }!usize {
        switch (target) {
            .id => |id| {
                const loop = &self.items.items[self.indexOf(id) orelse return error.UnknownLoop];
                if (loop.state != .paused) return error.NotPaused;
                restart(loop, now_ms);
                return 1;
            },
            .all => {
                var resumed: usize = 0;
                for (self.items.items) |*loop| {
                    if (loop.state != .paused) continue;
                    restart(loop, now_ms);
                    resumed += 1;
                }
                return resumed;
            },
        }
    }

    /// The waiting loop due earliest at `now_ms`, or null.
    pub fn nextDue(self: *Loops, now_ms: i64) ?*Loop {
        return self.findDue(now_ms, null);
    }

    /// The waiting loop due earliest among unbound loops and loops bound here.
    pub fn nextDueInWorkspace(self: *Loops, now_ms: i64, workspace: []const u8) ?*Loop {
        return self.findDue(now_ms, workspace);
    }

    fn findDue(self: *Loops, now_ms: i64, workspace: ?[]const u8) ?*Loop {
        var earliest: ?*Loop = null;
        for (self.items.items) |*loop| {
            if (loop.state != .waiting or loop.recovered_slot_utc_ms != null or loop.next_due_ms > now_ms) continue;
            if (workspace) |here| if (loop.workspace) |bound| if (!std.mem.eql(u8, here, bound)) continue;
            if (earliest == null or loop.next_due_ms < earliest.?.next_due_ms) earliest = loop;
        }
        return earliest;
    }

    pub fn markStarted(self: *Loops, loop: *Loop, turn_id: u64) void {
        _ = self;
        loop.state = .running;
        loop.running_turn_id = turn_id;
        loop.runs +|= 1;
    }

    /// Records how the run that started `turn_id` ended, and schedules the
    /// next run one interval from `now_ms`. Null when no running loop started
    /// that turn, which also ignores a repeated report.
    pub fn noteTurnFinished(self: *Loops, turn_id: u64, outcome: Outcome, now_ms: i64) ?Finished {
        if (turn_id == 0) return null;
        for (self.items.items) |*loop| {
            if (loop.state != .running or loop.running_turn_id != turn_id) continue;
            loop.running_turn_id = 0;
            switch (outcome) {
                .failed => return self.recordFailure(loop, now_ms),
                .completed => loop.consecutive_failures = 0,
                .interrupted, .paused => {},
            }
            loop.state = .waiting;
            loop.next_due_ms = after(now_ms, self.waitMs(loop.*));
            return .{ .id = loop.id, .failed = false, .failures = loop.consecutive_failures, .paused = false };
        }
        return null;
    }

    /// Counts a run that could not be queued as a failure, so a persistent
    /// queue error waits an interval instead of retrying on every pass.
    pub fn noteAdmissionFailed(self: *Loops, loop: *Loop, now_ms: i64) Finished {
        return self.recordFailure(loop, now_ms);
    }

    /// Frees every loop; how many there were.
    pub fn endAll(self: *Loops, alloc: Allocator) usize {
        const ended = self.items.items.len;
        for (self.items.items) |loop| loop.free(alloc);
        self.items.clearRetainingCapacity();
        return ended;
    }

    /// Every loop, paused ones included, as `/loop` lists them.
    pub fn count(self: *const Loops) usize {
        return self.items.items.len;
    }

    pub fn deinit(self: *Loops, alloc: Allocator) void {
        _ = self.endAll(alloc);
        self.items.deinit(alloc);
        self.* = .{};
    }

    fn indexOf(self: *const Loops, id: u32) ?usize {
        for (self.items.items, 0..) |loop, index| if (loop.id == id) return index;
        return null;
    }

    fn waitMs(self: *const Loops, loop: Loop) u64 {
        return self.wait_override_ms orelse loop.interval_ms;
    }

    fn recordFailure(self: *const Loops, loop: *Loop, now_ms: i64) Finished {
        loop.consecutive_failures +|= 1;
        loop.running_turn_id = 0;
        loop.next_due_ms = after(now_ms, self.waitMs(loop.*));
        loop.state = if (loop.consecutive_failures >= pause_after_failures) .paused else .waiting;
        loop.pause_reason = .failures;
        return .{ .id = loop.id, .failed = true, .failures = loop.consecutive_failures, .paused = loop.state == .paused };
    }
};

fn pauseByUser(loop: *Loop) void {
    loop.state = .paused;
    loop.pause_reason = .user;
    loop.running_turn_id = 0;
    loop.recovered_slot_utc_ms = null;
}

fn restart(loop: *Loop, now_ms: i64) void {
    loop.state = .waiting;
    loop.consecutive_failures = 0;
    loop.next_due_ms = now_ms;
    loop.recovered_slot_utc_ms = null;
}

/// Translate a slot between clocks sampled at the same instant.
fn translateSlot(slot: i64, source_now: i64, destination_now: i64) error{InvalidSnapshot}!i64 {
    return std.math.cast(i64, @as(i128, slot) - source_now + destination_now) orelse error.InvalidSnapshot;
}

/// The first slot on this cadence strictly after both `slot` and `wall_ms`.
fn nextSlot(slot: i64, wall_ms: i64, interval_ms: u64) error{InvalidSnapshot}!i64 {
    const interval: i128 = interval_ms;
    const base = @max(wall_ms, slot);
    const remainder = @mod(@as(i128, base) - slot, interval);
    return std.math.cast(i64, @as(i128, base) + interval - remainder) orelse error.InvalidSnapshot;
}

/// `now_ms` plus `interval_ms`, saturating instead of overflowing.
fn after(now_ms: i64, interval_ms: u64) i64 {
    const interval = std.math.cast(i64, interval_ms) orelse return std.math.maxInt(i64);
    return std.math.add(i64, now_ms, interval) catch std.math.maxInt(i64);
}

const testing = std.testing;
const minute_ms: u64 = 60_000;
const hour_ms: u64 = 60 * minute_ms;

test "parseCommand reads every form" {
    const arm = try parseCommand("1h check X");
    try testing.expectEqual(@as(u64, hour_ms), arm.arm.interval_ms);
    try testing.expectEqualStrings("check X", arm.arm.prompt);
    try testing.expect(try parseCommand("") == .list);
    try testing.expect(try parseCommand("  \t") == .list);
    try testing.expect((try parseCommand("remove all")).remove == .all);
    try testing.expectEqual(@as(u32, 3), (try parseCommand("remove 3")).remove.id);
    try testing.expect((try parseCommand("pause all")).pause == .all);
    try testing.expectEqual(@as(u32, 4), (try parseCommand("pause 4")).pause.id);
    try testing.expectEqual(@as(u32, 2), (try parseCommand("resume 2")).resume_loop.id);
    try testing.expect((try parseCommand("resume all")).resume_loop == .all);
    try testing.expectError(error.InvalidId, parseCommand("remove"));
    try testing.expectError(error.InvalidId, parseCommand("pause"));
    try testing.expectError(error.InvalidId, parseCommand("resume x"));
    // `stop` is not a verb: it reads as an interval, as any other word does.
    try testing.expectError(error.InvalidInterval, parseCommand("stop 1"));
}

test "parseInterval rejects below one minute" {
    try testing.expectError(error.IntervalTooShort, parseInterval("59s"));
    try testing.expectError(error.IntervalTooShort, parseCommand("30s ping"));
    try testing.expectEqual(@as(u64, 90_000), try parseInterval("90s"));
    try testing.expectEqual(@as(u64, 5 * minute_ms), try parseInterval("5m"));
    try testing.expectEqual(@as(u64, 24 * hour_ms), try parseInterval("1d"));
}

test "parseCommand requires a prompt" {
    try testing.expectError(error.MissingPrompt, parseCommand("1h"));
    try testing.expectError(error.MissingPrompt, parseCommand("1h   "));
}

test "parseInterval rejects unknown units" {
    try testing.expectError(error.InvalidInterval, parseInterval("soon"));
    try testing.expectError(error.InvalidInterval, parseInterval("5"));
    try testing.expectError(error.InvalidInterval, parseInterval("m"));
    try testing.expectError(error.InvalidInterval, parseInterval("5w"));
}

test "parseInterval rejects overflow" {
    try testing.expectError(error.IntervalTooLong, parseInterval("99999999d"));
    try testing.expectError(error.IntervalTooLong, parseInterval("99999999999999999999999s"));
}

test "parseCommand rejects an oversized prompt" {
    var payload: [3 + max_prompt_bytes + 1]u8 = undefined;
    @memcpy(payload[0..3], "1h ");
    @memset(payload[3..], 'x');
    try testing.expectError(error.PromptTooLong, parseCommand(&payload));
    try testing.expect(try parseCommand(payload[0 .. 3 + max_prompt_bytes]) == .arm);
}

test "arm refuses an eleventh loop" {
    var loops: Loops = .{};
    defer loops.deinit(testing.allocator);
    for (1..max_loops + 1) |n| {
        try testing.expectEqual(@as(u32, @intCast(n)), try loops.arm(testing.allocator, hour_ms, "p", 0));
    }
    try testing.expectError(error.TooManyLoops, loops.arm(testing.allocator, hour_ms, "p", 0));
    _ = try loops.remove(testing.allocator, .{ .id = 4 });
    // An id is never reused after stop.
    try testing.expectEqual(@as(u32, 11), try loops.arm(testing.allocator, hour_ms, "p", 0));
}

test "remove reports unknown ids" {
    var loops: Loops = .{};
    defer loops.deinit(testing.allocator);
    _ = try loops.arm(testing.allocator, hour_ms, "p", 0);
    try testing.expectError(error.UnknownLoop, loops.remove(testing.allocator, .{ .id = 7 }));
    try testing.expectEqual(@as(usize, 1), try loops.remove(testing.allocator, .{ .id = 1 }));
    try testing.expectEqual(@as(usize, 0), loops.count());
}

test "remove all removes every loop" {
    var loops: Loops = .{};
    defer loops.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), try loops.remove(testing.allocator, .all));
    _ = try loops.arm(testing.allocator, hour_ms, "a", 0);
    _ = try loops.arm(testing.allocator, hour_ms, "b", 0);
    try testing.expectEqual(@as(usize, 2), try loops.remove(testing.allocator, .all));
    try testing.expectEqual(@as(usize, 0), loops.count());
}

test "backlog collapses to one run" {
    var loops: Loops = .{};
    defer loops.deinit(testing.allocator);
    const t0: i64 = 1_000;
    _ = try loops.arm(testing.allocator, hour_ms, "p", t0);
    // The first run is due the moment the loop is armed.
    try testing.expect(loops.nextDue(t0 - 1) == null);
    try testing.expectEqual(t0, loops.items.items[0].next_due_ms);
    const due = loops.nextDue(t0 + 5 * hour_ms).?;
    loops.markStarted(due, 42);
    try testing.expect(loops.nextDue(t0 + 5 * hour_ms) == null);
    const finished_at: i64 = t0 + 6 * hour_ms;
    const finished = loops.noteTurnFinished(42, .completed, finished_at).?;
    try testing.expect(!finished.failed);
    // Fixed delay: due one interval after the run finished, not on the old grid.
    try testing.expectEqual(finished_at + hour_ms, loops.items.items[0].next_due_ms);
    try testing.expect(loops.nextDue(finished_at + hour_ms - 1) == null);
    try testing.expectEqual(@as(u32, 1), loops.items.items[0].runs);
}

test "one loop per tick, earliest due first" {
    var loops: Loops = .{};
    defer loops.deinit(testing.allocator);
    _ = try loops.arm(testing.allocator, 2 * hour_ms, "late", 10);
    _ = try loops.arm(testing.allocator, hour_ms, "early", 0);
    const first = loops.nextDue(3 * hour_ms).?;
    try testing.expectEqualStrings("early", first.prompt);
    loops.markStarted(first, 1);
    const second = loops.nextDue(3 * hour_ms).?;
    try testing.expectEqualStrings("late", second.prompt);
}

test "three failures pause" {
    var loops: Loops = .{};
    defer loops.deinit(testing.allocator);
    _ = try loops.arm(testing.allocator, minute_ms, "p", 0);
    var now: i64 = 0;
    var turn: u64 = 1;
    for (1..pause_after_failures + 1) |n| {
        now += minute_ms;
        loops.markStarted(loops.nextDue(now).?, turn);
        const finished = loops.noteTurnFinished(turn, .failed, now).?;
        try testing.expect(finished.failed);
        try testing.expectEqual(@as(u8, @intCast(n)), finished.failures);
        try testing.expectEqual(n == pause_after_failures, finished.paused);
        turn += 1;
    }
    try testing.expectEqual(State.paused, loops.items.items[0].state);
    try testing.expect(loops.nextDue(now + 10 * minute_ms) == null);
}

test "a completed run resets failures" {
    var loops: Loops = .{};
    defer loops.deinit(testing.allocator);
    _ = try loops.arm(testing.allocator, minute_ms, "p", 0);
    const outcomes = [_]Outcome{ .failed, .failed, .completed, .failed, .failed };
    var now: i64 = 0;
    for (outcomes, 1..) |outcome, turn| {
        now += minute_ms;
        loops.markStarted(loops.nextDue(now).?, turn);
        _ = loops.noteTurnFinished(turn, outcome, now).?;
    }
    try testing.expectEqual(@as(u8, 2), loops.items.items[0].consecutive_failures);
    try testing.expectEqual(State.waiting, loops.items.items[0].state);
}

test "interrupted does not count as failure" {
    var loops: Loops = .{};
    defer loops.deinit(testing.allocator);
    _ = try loops.arm(testing.allocator, minute_ms, "p", 0);
    loops.markStarted(loops.nextDue(minute_ms).?, 9);
    _ = loops.noteTurnFinished(9, .failed, minute_ms).?;
    loops.markStarted(loops.nextDue(2 * minute_ms).?, 10);
    const interrupted = loops.noteTurnFinished(10, .interrupted, 2 * minute_ms).?;
    try testing.expect(!interrupted.failed);
    try testing.expectEqual(@as(u8, 1), interrupted.failures);
    loops.markStarted(loops.nextDue(3 * minute_ms).?, 11);
    _ = loops.noteTurnFinished(11, .paused, 3 * minute_ms).?;
    try testing.expectEqual(@as(u8, 1), loops.items.items[0].consecutive_failures);
    try testing.expectEqual(State.waiting, loops.items.items[0].state);
}

test "a repeated turn_finished is ignored" {
    var loops: Loops = .{};
    defer loops.deinit(testing.allocator);
    _ = try loops.arm(testing.allocator, minute_ms, "p", 0);
    loops.markStarted(loops.nextDue(minute_ms).?, 5);
    try testing.expect(loops.noteTurnFinished(5, .failed, minute_ms) != null);
    try testing.expect(loops.noteTurnFinished(5, .failed, minute_ms) == null);
    try testing.expect(loops.noteTurnFinished(99, .failed, minute_ms) == null);
    try testing.expectEqual(@as(u8, 1), loops.items.items[0].consecutive_failures);
}

test "admission failure counts and reschedules" {
    var loops: Loops = .{};
    defer loops.deinit(testing.allocator);
    _ = try loops.arm(testing.allocator, minute_ms, "p", 0);
    var now: i64 = 0;
    for (1..pause_after_failures + 1) |n| {
        now += minute_ms;
        const due = loops.nextDue(now).?;
        const finished = loops.noteAdmissionFailed(due, now);
        try testing.expectEqual(@as(u8, @intCast(n)), finished.failures);
        try testing.expectEqual(n == pause_after_failures, finished.paused);
        if (!finished.paused) {
            try testing.expectEqual(now + minute_ms, loops.items.items[0].next_due_ms);
            try testing.expect(loops.nextDue(now) == null);
        }
    }
    try testing.expectEqual(State.paused, loops.items.items[0].state);
}

test "resume refuses a running loop" {
    var loops: Loops = .{};
    defer loops.deinit(testing.allocator);
    _ = try loops.arm(testing.allocator, minute_ms, "p", 0);
    try testing.expectError(error.NotPaused, loops.resumeLoop(.{ .id = 1 }, 0));
    try testing.expectError(error.UnknownLoop, loops.resumeLoop(.{ .id = 2 }, 0));
}

test "resume restarts a paused loop" {
    var loops: Loops = .{};
    defer loops.deinit(testing.allocator);
    _ = try loops.arm(testing.allocator, minute_ms, "p", 0);
    for (0..pause_after_failures) |_| _ = loops.noteAdmissionFailed(&loops.items.items[0], 0);
    try testing.expectEqual(State.paused, loops.items.items[0].state);
    _ = try loops.resumeLoop(.{ .id = 1 }, 100);
    try testing.expectEqual(State.waiting, loops.items.items[0].state);
    try testing.expectEqual(@as(u8, 0), loops.items.items[0].consecutive_failures);
    // A resumed loop runs at once, so the fix shows up without waiting.
    try testing.expectEqual(@as(i64, 100), loops.items.items[0].next_due_ms);
}

test "pause keeps a loop until resume, and says who paused it" {
    var loops: Loops = .{};
    defer loops.deinit(testing.allocator);
    _ = try loops.arm(testing.allocator, minute_ms, "a", 0);
    _ = try loops.arm(testing.allocator, minute_ms, "b", 0);
    try testing.expectError(error.UnknownLoop, loops.pause(.{ .id = 9 }));
    try testing.expectEqual(@as(usize, 1), try loops.pause(.{ .id = 1 }));
    try testing.expectError(error.AlreadyPaused, loops.pause(.{ .id = 1 }));
    try testing.expectEqual(State.paused, loops.items.items[0].state);
    try testing.expectEqual(PauseReason.user, loops.items.items[0].pause_reason);
    // A paused loop never comes due, but it stays listed and counted.
    try testing.expectEqualStrings("b", loops.nextDue(10 * minute_ms).?.prompt);
    try testing.expectEqual(@as(usize, 2), loops.count());
    // `all` pauses the rest and skips the loop already paused.
    try testing.expectEqual(@as(usize, 1), try loops.pause(.all));
    try testing.expect(loops.nextDue(10 * minute_ms) == null);
    try testing.expectEqual(@as(usize, 0), try loops.pause(.all));
}

test "pausing a running loop drops that run's result" {
    var loops: Loops = .{};
    defer loops.deinit(testing.allocator);
    _ = try loops.arm(testing.allocator, minute_ms, "p", 0);
    loops.markStarted(loops.nextDue(0).?, 7);
    _ = try loops.pause(.{ .id = 1 });
    try testing.expect(loops.noteTurnFinished(7, .failed, 1) == null);
    try testing.expectEqual(@as(u8, 0), loops.items.items[0].consecutive_failures);
    try testing.expectEqual(State.paused, loops.items.items[0].state);
}

test "resume all restarts every paused loop at once" {
    var loops: Loops = .{};
    defer loops.deinit(testing.allocator);
    _ = try loops.arm(testing.allocator, minute_ms, "a", 0);
    _ = try loops.arm(testing.allocator, minute_ms, "b", 0);
    _ = try loops.arm(testing.allocator, minute_ms, "c", 0);
    _ = try loops.pause(.{ .id = 1 });
    for (0..pause_after_failures) |_| _ = loops.noteAdmissionFailed(&loops.items.items[1], 0);
    try testing.expectEqual(PauseReason.failures, loops.items.items[1].pause_reason);
    try testing.expectEqual(@as(usize, 2), try loops.resumeLoop(.all, 500));
    for (loops.items.items) |loop| try testing.expectEqual(State.waiting, loop.state);
    try testing.expectEqual(@as(i64, 500), loops.items.items[0].next_due_ms);
    try testing.expectEqual(@as(usize, 0), try loops.resumeLoop(.all, 500));
}

test "count includes paused loops and endAll empties the list" {
    var loops: Loops = .{};
    defer loops.deinit(testing.allocator);
    _ = try loops.arm(testing.allocator, minute_ms, "a", 0);
    _ = try loops.arm(testing.allocator, minute_ms, "b", 0);
    for (0..pause_after_failures) |_| _ = loops.noteAdmissionFailed(&loops.items.items[0], 0);
    try testing.expectEqual(@as(usize, 2), loops.count());
    try testing.expectEqual(@as(usize, 2), loops.endAll(testing.allocator));
    try testing.expectEqual(@as(usize, 0), loops.count());
}

test "wait override schedules runs without changing the interval" {
    var loops: Loops = .{ .wait_override_ms = 500 };
    defer loops.deinit(testing.allocator);
    _ = try loops.arm(testing.allocator, hour_ms, "p", 0);
    try testing.expectEqual(@as(u64, hour_ms), loops.items.items[0].interval_ms);
    loops.markStarted(loops.nextDue(500).?, 1);
    _ = loops.noteTurnFinished(1, .completed, 600).?;
    try testing.expectEqual(@as(i64, 1_100), loops.items.items[0].next_due_ms);
}

test "loop snapshot restores future and skipped slots and preserves paused records" {
    var loops: Loops = .{};
    defer loops.deinit(testing.allocator);
    _ = try armTestLoop(&loops, "overdue", 60_100);
    _ = try armTestLoop(&loops, "future", 240_200);
    _ = try armTestLoop(&loops, "exact", 200_100);
    const paused_id = try armTestLoop(&loops, "quiet \"prompt\"", 0);
    loops.markStarted(&loops.items.items[3], 7);
    _ = try loops.pause(.{ .id = paused_id });
    const failed_id = try armTestLoop(&loops, "broken", 0);
    for (0..pause_after_failures) |_| _ = loops.noteAdmissionFailed(&loops.items.items[4], 100);
    const removed_id = try armTestLoop(&loops, "removed", 0);
    _ = try loops.remove(testing.allocator, .{ .id = removed_id });

    const saved = try loops.encodeSnapshot(testing.allocator, 1_000, 100);
    defer testing.allocator.free(saved);
    var loaded = try Loops.decodeSnapshot(testing.allocator, saved, 201_000, 500, null);
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(@as(i64, 40_500), loaded.items.items[0].next_due_ms);
    try testing.expectEqual(@as(i64, 40_600), loaded.items.items[1].next_due_ms);
    try testing.expectEqual(@as(i64, 500), loaded.items.items[2].next_due_ms);
    try testing.expectEqual(paused_id, loaded.items.items[3].id);
    try testing.expectEqual(State.paused, loaded.items.items[3].state);
    try testing.expectEqual(PauseReason.user, loaded.items.items[3].pause_reason);
    try testing.expectEqual(@as(u32, 1), loaded.items.items[3].runs);
    try testing.expectEqualStrings("quiet \"prompt\"", loaded.items.items[3].prompt);
    try testing.expectEqualStrings("/example", loaded.items.items[3].workspace.?);
    try testing.expectEqual(failed_id, loaded.items.items[4].id);
    try testing.expectEqual(State.paused, loaded.items.items[4].state);
    try testing.expectEqual(PauseReason.failures, loaded.items.items[4].pause_reason);
    try testing.expectEqual(pause_after_failures, loaded.items.items[4].consecutive_failures);
    try testing.expectEqual(removed_id + 1, loaded.next_id);
}

test "loop snapshot rebases a reserved slot only after recovery clears" {
    var loops: Loops = .{ .wait_override_ms = 500 };
    defer loops.deinit(testing.allocator);
    const id = try armTestLoop(&loops, "reserved", 100);
    loops.markStarted(loops.nextDue(100).?, 91);
    const saved = try loops.encodeSnapshot(testing.allocator, 1_000, 100);
    defer testing.allocator.free(saved);
    var loaded = try Loops.decodeSnapshot(testing.allocator, saved, 900, 50, 500);
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(State.waiting, loaded.items.items[0].state);
    try testing.expectEqual(@as(u64, 0), loaded.items.items[0].running_turn_id);
    try testing.expect(loaded.nextDue(1_000) == null);

    // A second exit before recovery clears must not turn the reservation into a waiting slot.
    var cloned = try loaded.clone(testing.allocator);
    defer cloned.deinit(testing.allocator);
    try testing.expect(cloned.items.items[0].workspace.?.ptr != loaded.items.items[0].workspace.?.ptr);
    try testing.expect(cloned.items.items[0].prompt.ptr != loaded.items.items[0].prompt.ptr);
    const saved_again = try cloned.encodeSnapshot(testing.allocator, 950, 100);
    defer testing.allocator.free(saved_again);
    try testing.expectEqualStrings(saved, saved_again);

    // Even when the saved slot is still in the future, skip it.
    loaded.rebaseRecovered(950, 100);
    try testing.expect(loaded.nextDue(649) == null);
    try testing.expectEqual(id, loaded.nextDue(650).?.id);
    // Recovery takes long enough to pass multiple slots and clears exactly on one.
    cloned.rebaseRecovered(2_500, 400);
    try testing.expect(cloned.nextDue(899) == null);
    try testing.expectEqual(id, cloned.nextDue(900).?.id);
    cloned.markStarted(cloned.nextDue(900).?, 92);
    _ = cloned.noteTurnFinished(92, .completed, 925).?;
    try testing.expectEqual(@as(i64, 1_425), cloned.items.items[0].next_due_ms);
    try testing.expectEqual(@as(u32, 2), cloned.items.items[0].runs);
}

test "loop workspace hold does not block later eligible loops" {
    var loops: Loops = .{};
    defer loops.deinit(testing.allocator);
    const held_id = try armTestLoop(&loops, "held", 0);
    const local_id = try loops.arm(testing.allocator, minute_ms, "live", 1);
    try testing.expect(loops.nextDueInWorkspace(0, "/other") == null);
    try testing.expectEqual(local_id, loops.nextDueInWorkspace(1, "/other").?.id);
    try testing.expectEqual(held_id, loops.nextDueInWorkspace(1, "/example").?.id);
}

const snapshot_test_record =
    \\{"id":1,"prompt":"check","workspace":"/example","interval_ms":60000,"state":"running","due_utc_ms":1000,"runs":1,"consecutive_failures":0,"pause_reason":"failures"}
;
const snapshot_test_valid = "{\"version\":1,\"next_id\":2,\"loops\":[" ++ snapshot_test_record ++ "]}";

test "loop snapshot keeps a pause applied while turn recovery is pending" {
    const alloc = testing.allocator;
    var pending = try Loops.decodeSnapshot(alloc, snapshot_test_valid, 2_000, 100, null);
    defer pending.deinit(alloc);
    try testing.expectEqual(@as(?i64, 1_000), pending.items.items[0].recovered_slot_utc_ms);
    _ = try pending.pause(.{ .id = 1 });
    const saved = try pending.encodeSnapshot(alloc, 2_000, 100);
    defer alloc.free(saved);
    var paused = try Loops.decodeSnapshot(alloc, saved, 3_000, 50, null);
    defer paused.deinit(alloc);
    try testing.expectEqual(State.paused, paused.items.items[0].state);
    try testing.expectEqual(PauseReason.user, paused.items.items[0].pause_reason);
    try testing.expectEqual(@as(?i64, null), paused.items.items[0].recovered_slot_utc_ms);
    _ = try paused.resumeLoop(.{ .id = 1 }, 50);
    try testing.expect(paused.nextDue(50) != null);
}

test "loop snapshot keeps the ID cursor after the final loop is removed" {
    const alloc = testing.allocator;
    var loops: Loops = .{};
    defer loops.deinit(alloc);
    const id = try armTestLoop(&loops, "removed", 1);
    _ = try loops.remove(alloc, .{ .id = id });
    const saved = try loops.encodeSnapshot(alloc, 2_000, 100);
    defer alloc.free(saved);
    var empty = try Loops.decodeSnapshot(alloc, saved, 3_000, 50, null);
    defer empty.deinit(alloc);
    try testing.expectEqual(@as(usize, 0), empty.count());
    try testing.expectEqual(id + 1, try armTestLoop(&empty, "new", 50));
}

test "loop snapshot rejects invalid versions, records and clock conversions" {
    const alloc = testing.allocator;
    try testing.expectError(error.UnsupportedSnapshotVersion, Loops.decodeSnapshot(alloc, "{\"version\":2,\"next_id\":1,\"loops\":[]}", 0, 0, null));
    const malformed = [_][]const u8{
        "{\"version\":1,\"next_id\":0,\"loops\":[]}",
        "{\"version\":1,\"next_id\":1,\"loops\":[" ++ snapshot_test_record ++ "]}",
        "{\"version\":1,\"next_id\":2,\"loops\":[" ++ snapshot_test_record ++ "," ++ snapshot_test_record ++ "]}",
        "{\"version\":1,\"next_id\":2,\"loops\":[" ++ snapshot_test_record ++ "]",
    };
    for (malformed) |bytes| try testing.expectError(error.InvalidSnapshot, Loops.decodeSnapshot(alloc, bytes, 0, 0, null));
    try testing.expectError(error.InvalidSnapshot, Loops.decodeSnapshot(alloc, snapshot_test_valid, 0, 0, 0));
    try testing.expectError(error.InvalidSnapshot, Loops.decodeSnapshot(alloc, snapshot_test_valid, 0, std.math.maxInt(i64), null));
    try testing.expectError(error.InvalidSnapshot, Loops.decodeSnapshot(alloc, snapshot_test_valid, std.math.maxInt(i64), 0, null));
}

test "loop snapshot caps escaped output and raw input" {
    const alloc = testing.allocator;
    const oversized = try alloc.alloc(u8, max_snapshot_bytes + 1);
    defer alloc.free(oversized);
    @memset(oversized, ' ');
    try testing.expectError(error.SnapshotTooLarge, Loops.decodeSnapshot(alloc, oversized, 0, 0, null));

    var loops: Loops = .{};
    defer loops.deinit(alloc);
    const prompt: [max_prompt_bytes]u8 = @splat(1);
    var workspace: [max_workspace_bytes]u8 = @splat(1);
    workspace[0] = '/';
    for (0..max_loops) |i| {
        _ = try loops.arm(alloc, minute_ms, &prompt, 0);
        loops.items.items[i].workspace = try alloc.dupe(u8, &workspace);
    }
    try testing.expectError(error.SnapshotTooLarge, loops.encodeSnapshot(alloc, 0, 0));
}

test "saved loop snapshot fuzz seeds are valid slice inputs" {
    try @import("fuzz_seed").expectSavedSlices(@import("fuzz_corpus").loop_snapshot);
}

test "loop snapshots parse or are refused on fuzzed bytes" {
    try testing.fuzz({}, fuzzSnapshot, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            snapshot_test_valid,
            "{\"version\":1,\"next_id\":3,\"loops\":[]}",
            "{\"version\":2,\"next_id\":1,\"loops\":[]}",
            "\xff\x00{[",
        }) ++ @import("fuzz_corpus").loop_snapshot.*),
    });
}

fn fuzzSnapshot(_: void, smith: *testing.Smith) !void {
    var buffer: [8 * 1024]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    const alloc = testing.allocator;
    var decoded = Loops.decodeSnapshot(alloc, bytes, 2_000, 10, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer decoded.deinit(alloc);
    const encoded = try decoded.encodeSnapshot(alloc, 2_000, 10);
    defer alloc.free(encoded);
    var again = try Loops.decodeSnapshot(alloc, encoded, 2_000, 10, null);
    defer again.deinit(alloc);
    const canonical = try again.encodeSnapshot(alloc, 2_000, 10);
    defer alloc.free(canonical);
    try testing.expectEqualStrings(encoded, canonical);
    again.rebaseRecovered(2_000, 10);
    for (decoded.items.items, again.items.items) |before, after_recovery| {
        if (before.recovered_slot_utc_ms) |_| {
            try testing.expect(after_recovery.recovered_slot_utc_ms == null);
            try testing.expect(after_recovery.next_due_ms > 10);
        }
    }
}

fn armTestLoop(loops: *Loops, prompt: []const u8, now_ms: i64) !u32 {
    const id = try loops.arm(testing.allocator, minute_ms, prompt, now_ms);
    loops.items.items[loops.count() - 1].workspace = try testing.allocator.dupe(u8, "/example");
    return id;
}
