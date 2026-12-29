const std = @import("std");
const command_contract = @import("command_contract.zig");

pub const max_live_entries: usize = 64;
pub const max_tombstones: usize = 32;
pub const default_yield_time_ms: u32 = 30_000;
pub const max_yield_time_ms: u32 = 30_000;
pub const min_captured_run_yield_time_ms: u32 = 10_000;
pub const default_wait_ceiling_ms: u32 = 5_000;
pub const max_wait_ceiling_ms: u32 = 300_000;
pub const min_captured_interact_yield_time_ms: u32 = 30_000;

pub const Backend = enum {
    captured,
    tty,
};

pub const Persistence = enum {
    process,
    session,
};

pub const State = union(enum) {
    starting,
    running,
    stopping,
    completed: command_contract.CommandStatus,
    stopped: ?command_contract.CommandStatus,
    lost,

    pub fn isTerminal(self: State) bool {
        return switch (self) {
            .completed, .stopped, .lost => true,
            .starting, .running, .stopping => false,
        };
    }
};

const Event = union(enum) {
    child_started,
    stop_requested,
    process_terminated: command_contract.CommandStatus,
    output_drained,
};

pub const CompletionBarrier = struct {
    status: ?command_contract.CommandStatus = null,
    output_drained: bool = false,

    pub fn observe(self: CompletionBarrier, event: Event) CompletionBarrier {
        var next = self;
        switch (event) {
            .process_terminated => |status| next.status = status,
            .output_drained => next.output_drained = true,
            .child_started, .stop_requested => {},
        }
        return next;
    }

    pub fn completedStatus(self: CompletionBarrier) ?command_contract.CommandStatus {
        if (!self.output_drained) return null;
        return self.status;
    }
};

const Transition = struct {
    state: State,
    barrier: CompletionBarrier,
};

pub fn transition(
    state: State,
    barrier: CompletionBarrier,
    event: Event,
) Transition {
    if (state.isTerminal()) return .{ .state = state, .barrier = barrier };

    const next_barrier = barrier.observe(event);
    if (next_barrier.completedStatus()) |status| {
        return .{
            .state = switch (state) {
                .stopping => .{ .stopped = status },
                .starting, .running => .{ .completed = status },
                .completed, .stopped, .lost => unreachable,
            },
            .barrier = next_barrier,
        };
    }

    return .{
        .state = switch (event) {
            .child_started => switch (state) {
                .starting => .running,
                .running, .stopping => state,
                .completed, .stopped, .lost => unreachable,
            },
            .stop_requested => switch (state) {
                .starting, .running => .stopping,
                .stopping => .stopping,
                .completed, .stopped, .lost => unreachable,
            },
            .process_terminated, .output_drained => state,
        },
        .barrier = next_barrier,
    };
}

const Admission = enum {
    admit,
    capacity_exhausted,
};

pub fn decideAdmission(live_count: usize) Admission {
    return if (live_count < max_live_entries) .admit else .capacity_exhausted;
}

const OutputRange = struct {
    start: u64,
    end: u64,
};

const Reservation = struct {
    waiter_id: u64,
    range: OutputRange,
};

pub const DeliveryState = struct {
    committed: u64 = 0,
    reservation: ?Reservation = null,

    pub fn prepare(
        self: DeliveryState,
        waiter_id: u64,
        observed_end: u64,
    ) error{ ExecutionBusy, InvalidOutputRange }!DeliveryState {
        if (self.reservation != null) return error.ExecutionBusy;
        if (observed_end < self.committed) return error.InvalidOutputRange;
        var next = self;
        next.reservation = .{
            .waiter_id = waiter_id,
            .range = .{ .start = self.committed, .end = observed_end },
        };
        return next;
    }

    pub fn commit(
        self: DeliveryState,
        waiter_id: u64,
    ) error{UnknownReservation}!DeliveryState {
        const reservation = self.reservation orelse return error.UnknownReservation;
        if (reservation.waiter_id != waiter_id) return error.UnknownReservation;
        return .{ .committed = reservation.range.end };
    }

    pub fn cancel(
        self: DeliveryState,
        waiter_id: u64,
    ) error{UnknownReservation}!DeliveryState {
        const reservation = self.reservation orelse return error.UnknownReservation;
        if (reservation.waiter_id != waiter_id) return error.UnknownReservation;
        return .{ .committed = self.committed };
    }
};

test "completion requires process status and output drain in either order" {
    const status = command_contract.CommandStatus{ .exit_code = 0 };
    var first = transition(.running, .{}, .{ .process_terminated = status });
    try std.testing.expect(!first.state.isTerminal());
    first = transition(first.state, first.barrier, .output_drained);
    try std.testing.expect(first.state.isTerminal());

    var second = transition(.running, .{}, .output_drained);
    try std.testing.expect(!second.state.isTerminal());
    second = transition(second.state, second.barrier, .{ .process_terminated = status });
    try std.testing.expect(second.state.isTerminal());
}

test "stop is idempotent and terminal states absorb later effects" {
    var current = transition(.running, .{}, .stop_requested);
    try std.testing.expectEqual(State.stopping, current.state);
    current = transition(current.state, current.barrier, .stop_requested);
    try std.testing.expectEqual(State.stopping, current.state);
    current = transition(
        current.state,
        current.barrier,
        .{ .process_terminated = .{ .signal = 15 } },
    );
    try std.testing.expect(!current.state.isTerminal());
    current = transition(current.state, current.barrier, .output_drained);
    try std.testing.expect(current.state.isTerminal());
    const absorbed = transition(current.state, current.barrier, .child_started);
    try std.testing.expectEqual(current.state, absorbed.state);
}

test "capacity and zero yield decisions happen before effects" {
    try std.testing.expectEqual(@as(usize, 64), max_live_entries);
    try std.testing.expectEqual(Admission.admit, decideAdmission(max_live_entries - 1));
    try std.testing.expectEqual(Admission.capacity_exhausted, decideAdmission(max_live_entries));
}

test "managed execution defaults preserve ordinary and interactive observation windows" {
    try std.testing.expectEqual(@as(u32, 30_000), default_yield_time_ms);
    try std.testing.expectEqual(@as(u32, 5_000), default_wait_ceiling_ms);
}

test "delivery reservation prevents duplicate output and cancellation does not commit" {
    const initial = DeliveryState{ .committed = 3 };
    const reserved = try initial.prepare(11, 9);
    try std.testing.expectError(error.ExecutionBusy, reserved.prepare(12, 9));
    const cancelled = try reserved.cancel(11);
    try std.testing.expectEqual(@as(u64, 3), cancelled.committed);
    const replayed = try cancelled.prepare(12, 9);
    try std.testing.expectEqual(OutputRange{ .start = 3, .end = 9 }, replayed.reservation.?.range);
    const committed = try replayed.commit(12);
    try std.testing.expectEqual(@as(u64, 9), committed.committed);
}
