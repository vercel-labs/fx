const std = @import("std");
const contracts = @import("contracts.zig");

const RecordEvidence = enum {
    valid,
};

const HostEvidence = enum {
    absent,
};

pub const ProcessEvidence = enum {
    matched,
    missing,
    mismatched,
    unavailable,
};

pub const Input = struct {
    record: RecordEvidence,
    lifecycle: contracts.Lifecycle,
    termination_present: bool,
    host: HostEvidence,
    process: ProcessEvidence,
};

pub const Disposition = enum {
    retain_final,
    finalize_exited,
    mark_lost,
};

pub const Decision = struct {
    disposition: Disposition,
    lifecycle: contracts.Lifecycle,
};

/// Decides what happens to a terminal record a process finds. The terminal
/// lifecycle is modeled in `tests/tla/terminal/TerminalLifecycle.tla`.
pub fn reconcile(input: Input) Decision {
    if (input.lifecycle == .exited or input.lifecycle == .lost or
        input.lifecycle == .closed)
    {
        return .{
            .disposition = .retain_final,
            .lifecycle = input.lifecycle,
        };
    }
    if (input.termination_present) {
        return .{
            .disposition = .finalize_exited,
            .lifecycle = .exited,
        };
    }
    return .{
        .disposition = .mark_lost,
        .lifecycle = .lost,
    };
}

test "recovery retains only a matching process behind the same host" {
    const host_absent = reconcile(.{
        .record = .valid,
        .lifecycle = .running,
        .termination_present = false,
        .host = .absent,
        .process = .matched,
    });
    try std.testing.expectEqual(Disposition.mark_lost, host_absent.disposition);
    try std.testing.expectEqual(contracts.Lifecycle.lost, host_absent.lifecycle);

    const mismatched = reconcile(.{
        .record = .valid,
        .lifecycle = .starting,
        .termination_present = false,
        .host = .absent,
        .process = .mismatched,
    });
    try std.testing.expectEqual(Disposition.mark_lost, mismatched.disposition);
}

test "recovery finalizes durable termination and preserves completed records" {
    const exited = reconcile(.{
        .record = .valid,
        .lifecycle = .running,
        .termination_present = true,
        .host = .absent,
        .process = .missing,
    });
    try std.testing.expectEqual(Disposition.finalize_exited, exited.disposition);
    try std.testing.expectEqual(contracts.Lifecycle.exited, exited.lifecycle);

    const closed = reconcile(.{
        .record = .valid,
        .lifecycle = .closed,
        .termination_present = false,
        .host = .absent,
        .process = .missing,
    });
    try std.testing.expectEqual(Disposition.retain_final, closed.disposition);
}
