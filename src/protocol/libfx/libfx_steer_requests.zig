//! The steering requests a libfx host sends for a running session: a steer,
//! its withdrawal, a hand-off, and a yield. server.zig parses each request and
//! writes its answer. This file decides what the request does to the session's
//! steering queue, its journal, and the running turn. TLA+ model:
//! `tests/tla/sdk/DurableSteer.tla`.

const std = @import("std");
const lib = @import("../../libfx/lib.zig");
const libfx_journal = @import("libfx_journal.zig");
const libfx_steering = @import("libfx_steering.zig");

const Allocator = std.mem.Allocator;
const debug_trace = lib.debug_trace;
const io_mod = lib.io_mod;

/// What a steering request reads and changes in one session. server.zig fills
/// it from the session it found by id.
pub const SteeringSession = struct {
    /// Owns the steering queue's copies, which outlive the request.
    alloc: Allocator,
    steering: *libfx_steering.Runtime,
    journal: ?*libfx_journal.Journal,
    write_mutex: *std.Io.Mutex,
    cancel_flag: *std.atomic.Value(bool),
    yield_requested: *std.atomic.Value(bool),
    session_id: []const u8,
};

/// Queues a steer, then asks the running reply to stop so the steer can run.
pub fn steer(session: SteeringSession, request_alloc: Allocator, text: []const u8, input_id: ?[]const u8) !void {
    try queueSteer(session, request_alloc, text, input_id);
    // While the model streams a reply, the steer cuts it short, as in the fx
    // CLI. The turn shows the steer when a boundary places it.
    if (session.steering.claimInterrupt(session.cancel_flag)) {
        debug_trace.logf("acp", "libfx steer interrupts the streaming reply bytes={d}", .{text.len});
    }
}

/// Takes back a libfx steer the running turn has not handed to the model:
/// true when it was queued and is now withdrawn, false when it is already placed.
pub fn withdraw(session: SteeringSession, request_alloc: Allocator, input_id: []const u8) !bool {
    session.write_mutex.lockUncancelable(io_mod.getIo());
    defer session.write_mutex.unlock(io_mod.getIo());
    // The journal records the withdraw before the steer leaves memory, so a failed append keeps it queued.
    if (!session.steering.hasInput(input_id)) return false;
    if (session.journal) |journal| try journal.append(request_alloc, session.session_id, .{ .input_withdrawn = input_id });
    return session.steering.withdraw(session.alloc, input_id);
}

/// Asks the running turn to end at its next safe point, so the host can run
/// the steer that could not join it next.
pub fn handoff(session: SteeringSession) void {
    if (session.steering.requestHandoff(session.cancel_flag)) {
        debug_trace.logf("acp", "libfx handoff interrupts the streaming reply", .{});
    }
}

/// Asks the running turn to stop at its next safe point. Only a journal can keep
/// the turn, so a session without one refuses.
pub fn yield(session: SteeringSession) error{NoJournal}!void {
    const journaled = journaled: {
        session.write_mutex.lockUncancelable(io_mod.getIo());
        defer session.write_mutex.unlock(io_mod.getIo());
        break :journaled session.journal != null;
    };
    if (!journaled) return error.NoJournal;
    session.yield_requested.store(true, .seq_cst);
    debug_trace.logf("acp", "libfx yield requested", .{});
}

/// Queues libfx steering. A journaled input is recorded as accepted under
/// the session write mutex, which every progress that places an input also
/// takes, so its acceptance always reaches the host first.
fn queueSteer(session: SteeringSession, request_alloc: Allocator, text: []const u8, input_id: ?[]const u8) !void {
    const id = input_id orelse return session.steering.enqueue(session.alloc, text);
    session.write_mutex.lockUncancelable(io_mod.getIo());
    defer session.write_mutex.unlock(io_mod.getIo());
    session.steering.enqueueInput(session.alloc, text, id) catch |err| switch (err) {
        error.SteeringNotActive => if (keepsLateInputs(session)) try session.steering.holdLateInput(session.alloc, text, id) else return err,
        else => return err,
    };
    const journal = session.journal orelse return;
    journal.append(request_alloc, session.session_id, .{ .input_accepted = .{ .id = id, .text = text } }) catch |err| {
        _ = session.steering.withdraw(session.alloc, id);
        return err;
    };
}

/// Whether a libfx input that arrives after its turn stopped taking input is kept for the next turn. A host
/// that runs withdrawn inputs itself (`hostRunsWithdrawnInputs`) takes the refusal instead.
fn keepsLateInputs(session: SteeringSession) bool {
    const journal = session.journal orelse return true;
    return !journal.host_runs_withdrawn;
}
