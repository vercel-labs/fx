//! Bounded, always-on sign-in breadcrumbs for the user-initiated `/trace`
//! report: each wait for the fx login's `auth.lock`, each refresh of the
//! saved login and its request to the issuer, each prompt that stopped for
//! its credential, and each team list with the teams fx cannot use and the
//! team sign-ins it started. A shared trace then shows why a prompt waits for a
//! sign-in even when FX_TRACE is off. Callers supply enum and error names,
//! counts, and durations only, never a token, an account, or a prompt. A
//! second ring keeps only the newest failed events, so a failure stays in the
//! report however many successful events come after it.
const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");

const enabled = debug_trace.local_diagnostics_enabled;

pub const ring_capacity = 32;
/// Failed events kept apart from the window, so later events never push them
/// out.
pub const failure_ring_capacity = 32;
const max_detail_bytes = 256;

pub const Kind = enum {
    /// A wait for the fx login's `auth.lock`, which every fx process that
    /// shares the login takes before it reads, refreshes, or saves it.
    lock_wait,
    /// One refresh of the saved fx login, from taking the lock to its result.
    refresh,
    /// The request to the issuer inside a refresh.
    issuer,
    /// A prompt that stopped for its credential, or went on after a sign-in.
    prompt,
    /// A loaded team list: how many teams, pages, and `limited` teams.
    team_list,
    /// A team fx cannot use as it is, with why (`team_readiness`).
    team_check,
    /// A step-up sign-in for one team, and how it ended.
    team_sso,
    /// A sign-in the person asked to open that fx refused, and why.
    sign_in_start,
    sign_in,
    api_key_validation,
};

pub const Event = struct {
    sequence: u64 = 0,
    timestamp_ms: i64 = 0,
    failed: bool = false,
    kind: Kind = .refresh,
    detail_len: u16 = 0,
    truncated: bool = false,
    /// One byte longer than the kept detail, so a cut can see whether the
    /// next byte continues a UTF-8 sequence.
    detail_buf: [max_detail_bytes + 1]u8 = @splat(0),

    pub fn name(self: *const Event) []const u8 {
        return @tagName(self.kind);
    }

    pub fn detail(self: *const Event) []const u8 {
        return self.detail_buf[0..self.detail_len];
    }
};

pub fn Ring(comptime Item: type, comptime capacity: usize) type {
    return struct {
        const Self = @This();

        events: [capacity]Item = std.mem.zeroes([capacity]Item),
        head: usize = 0,
        stored: usize = 0,
        total: u64 = 0,

        /// Stores `event` as the newest, numbered by this ring's count.
        pub fn append(self: *Self, event: Item) void {
            self.keep(event);
            self.events[(self.head + capacity - 1) % capacity].sequence = self.total;
        }

        /// Stores `event` as the newest with the sequence number it carries.
        pub fn keep(self: *Self, event: Item) void {
            self.total +|= 1;
            self.events[self.head] = event;
            self.head = (self.head + 1) % capacity;
            self.stored = @min(self.stored + 1, capacity);
        }

        pub fn newest(self: *const Self) ?*const Item {
            if (self.stored == 0) return null;
            return &self.events[(self.head + capacity - 1) % capacity];
        }

        pub fn snapshot(self: *const Self, out: []Item) usize {
            const count = @min(self.stored, out.len);
            for (out[0..count], 0..) |*event, index| {
                event.* = self.events[(self.head + capacity - count + index) % capacity];
            }
            return count;
        }
    };
}

/// The screen an agent's prompt is on, for a `prompt` record: `subagent`
/// for a subagent's own view, else `main`.
pub fn screenName(agent: anytype) []const u8 {
    const Agent = @TypeOf(agent.*);
    if (comptime !@hasField(Agent, "role")) return "main";
    return if (agent.role == .subagent) "subagent" else "main";
}

/// Records that the prompt of turn `turn_id` on `agent`'s screen now waits
/// for a sign-in, whichever path held it: only Enter, a sign-in, or a
/// change of source or team sends it on.
pub fn recordPromptWaitsForSignIn(agent: anytype, turn_id: u64) void {
    record(.prompt, true, "outcome=waits_for_sign_in screen={s} turn_id={d}", .{ screenName(agent), turn_id });
}

var mutex: std.Io.Mutex = .init;
// Zero-initialized storage stays in .bss; unused slots are never read.
var ring: Ring(Event, ring_capacity) = std.mem.zeroes(Ring(Event, ring_capacity));
var failures: Ring(Event, failure_ring_capacity) = std.mem.zeroes(Ring(Event, failure_ring_capacity));

/// Records one sign-in event. Any thread may call it: a prompt's refresh runs
/// on its own thread and a request's on the worker's.
pub fn record(kind: Kind, failed: bool, comptime fmt: []const u8, args: anytype) void {
    if (comptime !enabled) return;
    var event: Event = .{
        .timestamp_ms = io_mod.milliTimestamp(),
        .failed = failed,
        .kind = kind,
    };
    var writer: std.Io.Writer = .fixed(&event.detail_buf);
    writer.print(fmt, args) catch {
        event.truncated = true;
    };
    keepDetail(&event, writer.buffered().len);
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    ring.append(event);
    // Under the same lock, and with the window's sequence number, so a kept
    // failure and its line in the window carry the same `sequence`.
    if (event.failed) failures.keep(ring.newest().?.*);
}

/// Cuts the formatted detail back to `max_detail_bytes`, on a UTF-8 boundary.
fn keepDetail(event: *Event, written: usize) void {
    const kept = text_utils.utf8PrefixByBytes(event.detail_buf[0..written], max_detail_bytes);
    if (kept.len < written) event.truncated = true;
    event.detail_len = @intCast(kept.len);
}

/// Copies the newest events into `out`, oldest first.
pub fn snapshot(out: []Event) usize {
    if (comptime !enabled) return 0;
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    return ring.snapshot(out);
}

/// Copies the newest kept failed events into `out`, oldest first. Later
/// events never remove them; only newer failures and `resetForTest` do.
pub fn snapshotFailures(out: []Event) usize {
    if (comptime !enabled) return 0;
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    return failures.snapshot(out);
}

/// Events recorded this session, including any the window no longer holds.
pub fn total() u64 {
    if (comptime !enabled) return 0;
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    return ring.total;
}

/// Failed events recorded this session, including any the failure ring no
/// longer holds.
pub fn failureCount() u64 {
    if (comptime !enabled) return 0;
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    return failures.total;
}

pub fn resetForTest() void {
    if (comptime !builtin.is_test) @compileError("resetForTest is test-only");
    if (comptime !enabled) return;
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    ring.head = 0;
    ring.stored = 0;
    ring.total = 0;
    failures.head = 0;
    failures.stored = 0;
    failures.total = 0;
}

test "sign-in events keep the newest window and every recent failure" {
    resetForTest();
    defer resetForTest();
    record(.refresh, true, "outcome=failed err={s}", .{"Timeout"});
    for (0..ring_capacity) |index| record(.lock_wait, false, "outcome=taken waited_ms={d}", .{index});

    var events: [ring_capacity]Event = undefined;
    try std.testing.expectEqual(@as(usize, ring_capacity), snapshot(&events));
    try std.testing.expectEqualStrings("lock_wait", events[0].name());
    try std.testing.expectEqualStrings("outcome=taken waited_ms=0", events[0].detail());
    try std.testing.expectEqual(@as(u64, 2), events[0].sequence);
    try std.testing.expectEqual(@as(u64, ring_capacity + 1), total());

    var kept: [failure_ring_capacity]Event = undefined;
    try std.testing.expectEqual(@as(usize, 1), snapshotFailures(&kept));
    try std.testing.expectEqualStrings("refresh", kept[0].name());
    try std.testing.expectEqualStrings("outcome=failed err=Timeout", kept[0].detail());
    try std.testing.expectEqual(@as(u64, 1), kept[0].sequence);
    try std.testing.expectEqual(@as(u64, 1), failureCount());
}

test "sign-in failures past the kept ring replace the oldest, and all are counted" {
    resetForTest();
    defer resetForTest();
    for (0..failure_ring_capacity + 2) |index| record(.issuer, true, "outcome=failed n={d}", .{index});

    var kept: [failure_ring_capacity]Event = undefined;
    try std.testing.expectEqual(@as(usize, failure_ring_capacity), snapshotFailures(&kept));
    try std.testing.expectEqualStrings("outcome=failed n=2", kept[0].detail());
    try std.testing.expectEqual(@as(u64, 3), kept[0].sequence);
    try std.testing.expectEqual(@as(u64, failure_ring_capacity + 2), failureCount());
}

test "a screen name says which view the prompt is on" {
    const Role = enum { instance, subagent };
    const WithRole = struct { role: Role };
    const WithoutRole = struct {};
    try std.testing.expectEqualStrings("main", screenName(&WithRole{ .role = .instance }));
    try std.testing.expectEqualStrings("subagent", screenName(&WithRole{ .role = .subagent }));
    try std.testing.expectEqualStrings("main", screenName(&WithoutRole{}));
}

test "sign-in events from several threads at once are all counted, in order" {
    resetForTest();
    defer resetForTest();
    const writers = 4;
    const per_writer = 250;
    const Worker = struct {
        fn write(index: usize) void {
            for (0..per_writer) |n| record(.lock_wait, n % 4 == 0, "writer={d} n={d}", .{ index, n });
        }
        /// Reads both rings in turn. Its buffer has one slot past the larger
        /// ring, so a ring that held more than its capacity shows it.
        fn read(done: *std.atomic.Value(bool), ordered: *std.atomic.Value(bool)) void {
            var events: [@max(ring_capacity, failure_ring_capacity) + 1]Event = undefined;
            while (!done.load(.acquire)) {
                if (!holdsInOrder(events[0..snapshot(&events)], ring_capacity)) ordered.store(false, .release);
                const kept = events[0..snapshotFailures(&events)];
                if (!holdsInOrder(kept, failure_ring_capacity)) ordered.store(false, .release);
                for (kept[0..@min(kept.len, failure_ring_capacity)]) |event| {
                    if (!event.failed) ordered.store(false, .release);
                }
            }
        }
        /// Whether a snapshot of a ring of `capacity` holds at most that
        /// many events, each newer than the one before it.
        fn holdsInOrder(events: []const Event, capacity: usize) bool {
            if (events.len > capacity) return false;
            if (events.len < 2) return true;
            for (1..events.len) |i| {
                if (events[i].sequence <= events[i - 1].sequence) return false;
            }
            return true;
        }
    };
    var done: std.atomic.Value(bool) = .init(false);
    var ordered: std.atomic.Value(bool) = .init(true);
    {
        // Joins every thread on each exit, a failed spawn included, before the
        // stack values they point at go away.
        const reader = try std.Thread.spawn(.{}, Worker.read, .{ &done, &ordered });
        defer reader.join();
        defer done.store(true, .release);
        var threads: [writers]std.Thread = undefined;
        var spawned: usize = 0;
        defer for (threads[0..spawned]) |thread| thread.join();
        while (spawned < writers) : (spawned += 1) {
            threads[spawned] = try std.Thread.spawn(.{}, Worker.write, .{spawned});
        }
    }

    try std.testing.expect(ordered.load(.acquire));
    // The ring is the process's own, and a refresh thread that an earlier test
    // left running can add its events, so the counts are lower bounds.
    try std.testing.expect(total() >= writers * per_writer);
    try std.testing.expect(failureCount() >= writers * per_writer / 4);
    // One slot past the larger ring, as the reader's.
    var events: [@max(ring_capacity, failure_ring_capacity) + 1]Event = undefined;
    try std.testing.expectEqual(@as(usize, ring_capacity), snapshot(&events));
    try std.testing.expect(events[ring_capacity - 1].sequence >= writers * per_writer);
    try std.testing.expectEqual(@as(usize, failure_ring_capacity), snapshotFailures(&events));
    for (events[0..failure_ring_capacity]) |event| try std.testing.expect(event.failed);
}

test "sign-in events cut a long detail on a character boundary" {
    resetForTest();
    defer resetForTest();
    const long: [max_detail_bytes + 10]u8 = @splat('x');
    record(.issuer, true, "{s}", .{long});
    var events: [1]Event = undefined;
    try std.testing.expectEqual(@as(usize, 1), snapshot(&events));
    try std.testing.expect(events[0].truncated);
    try std.testing.expectEqual(@as(u16, max_detail_bytes), events[0].detail_len);

    resetForTest();
    try std.testing.expectEqual(@as(usize, 0), snapshot(&events));
    try std.testing.expectEqual(@as(u64, 0), failureCount());
}
