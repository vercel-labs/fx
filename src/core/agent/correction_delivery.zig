//! Which live steering corrections each model request of a worker carries,
//! so the worker can tell live steering that a correction was taken, by the
//! request that carries it, and confirmed, once a response byte of that
//! request came back.
//!
//! A correction joins when a turn takes it: at a step boundary, or as the
//! prompt of the turn it starts. The next request that may reach the
//! provider carries every correction taken that no response confirmed yet,
//! since each request sends the whole turn, so each of them is reported
//! taken again under that request's id. The first response byte confirms
//! them all. A request the client withdraws never reached the provider, so
//! its corrections go to the next request as if no request had carried
//! them.
//!
//! Each correction keeps at most one waiting report of each kind, the
//! latest, so the reports need no allocation and stay bounded: a later
//! `taken` replaces one the host did not read yet, and the host reads
//! `taken` before `confirmed` (`take`). Live steering keeps only the latest
//! request of a taken input, so nothing it needs is lost.
//!
//! No I/O, clock, allocation, or lock: `WorkerRuntime` holds one under its
//! mutex. `tests/tla/live_steering/WorkerDelivery.tla` models it, and
//! `tests/tla/drivers/live_steering/delivery.ts` walks the worker along the
//! model.

const std = @import("std");
const live_steering = @import("../live_steering/live_steering.zig");

/// Live steering never holds more inputs than this, so a worker never
/// tracks more corrections.
pub const max_corrections = live_steering.max_inputs;

pub const Stage = enum { taken, confirmed };

/// One report for live steering: `taken` or `confirmed`, with the model
/// request's id, as `live_steering.Payload` names them.
pub const Report = struct {
    input: live_steering.Id,
    request: live_steering.Id,
    stage: Stage,
};

/// The most reports one `take` returns: a taken and a confirmed one for
/// each correction.
pub const max_reports = 2 * max_corrections;

const Where = enum { unsent, in_flight, unconfirmed, confirmed };

const Entry = struct {
    input: live_steering.Id,
    where: Where,
    /// The latest request that carried the correction.
    request: live_steering.Id = 0,
    report_taken: bool = false,
    report_confirmed: bool = false,
};

pub const Delivery = struct {
    entries: [max_corrections]Entry = undefined,
    len: usize = 0,
    last_request: live_steering.Id = 0,

    /// A turn took correction `input` into its messages. False when the
    /// delivery already tracks `max_corrections`, which live steering's own
    /// bound rules out; the correction still reaches the model, but live
    /// steering never hears it was taken.
    pub fn take(self: *Delivery, input: live_steering.Id) bool {
        if (self.len == max_corrections) return false;
        self.entries[self.len] = .{ .input = input, .where = .unsent };
        self.len += 1;
        return true;
    }

    /// A model request is about to send its first byte. It carries every
    /// correction no response confirmed yet, each now reported taken under
    /// the request's new id. Returns that id.
    pub fn deliver(self: *Delivery) live_steering.Id {
        self.last_request += 1;
        for (self.entries[0..self.len]) |*entry| {
            entry.where = switch (entry.where) {
                .unsent => .in_flight,
                .in_flight, .unconfirmed => .unconfirmed,
                .confirmed => continue,
            };
            entry.request = self.last_request;
            entry.report_taken = true;
        }
        return self.last_request;
    }

    /// The client judged the latest request never reached the provider and
    /// sends it again: the corrections only it carried are unsent again.
    pub fn withdraw(self: *Delivery) void {
        for (self.entries[0..self.len]) |*entry| {
            if (entry.where == .in_flight) entry.where = .unsent;
        }
    }

    /// A response byte of the latest request came back: the provider has
    /// every correction a request carried.
    pub fn confirm(self: *Delivery) void {
        for (self.entries[0..self.len]) |*entry| {
            switch (entry.where) {
                .in_flight, .unconfirmed => {
                    entry.where = .confirmed;
                    entry.report_confirmed = true;
                },
                .unsent, .confirmed => {},
            }
        }
    }

    /// Moves the waiting reports into `out`, in the order the corrections
    /// were taken, each correction's taken before its confirmed, and
    /// forgets each correction once its confirm is read. Returns the
    /// reports written.
    pub fn takeReports(self: *Delivery, out: *[max_reports]Report) []Report {
        var count: usize = 0;
        var kept: usize = 0;
        for (self.entries[0..self.len]) |entry| {
            if (entry.report_taken) {
                out[count] = .{ .input = entry.input, .request = entry.request, .stage = .taken };
                count += 1;
            }
            if (entry.report_confirmed) {
                out[count] = .{ .input = entry.input, .request = entry.request, .stage = .confirmed };
                count += 1;
            }
            if (entry.where == .confirmed and entry.report_confirmed) continue;
            self.entries[kept] = entry;
            self.entries[kept].report_taken = false;
            self.entries[kept].report_confirmed = false;
            kept += 1;
        }
        self.len = kept;
        return out[0..count];
    }

    /// Whether a report waits for the host.
    pub fn hasReports(self: *const Delivery) bool {
        for (self.entries[0..self.len]) |entry| {
            if (entry.report_taken or entry.report_confirmed) return true;
        }
        return false;
    }
};

fn expectReports(delivery: *Delivery, expected: []const Report) !void {
    var out: [max_reports]Report = undefined;
    try std.testing.expectEqualSlices(Report, expected, delivery.takeReports(&out));
}

test "a correction is taken by the request that carries it and confirmed by its first response byte" {
    var delivery: Delivery = .{};
    try std.testing.expect(delivery.take(7));
    try expectReports(&delivery, &.{});
    const request = delivery.deliver();
    try expectReports(&delivery, &.{.{ .input = 7, .request = request, .stage = .taken }});
    delivery.confirm();
    try expectReports(&delivery, &.{.{ .input = 7, .request = request, .stage = .confirmed }});
    // Once its confirm is read, later requests carry it in the turn's
    // history, but nothing reports it again.
    _ = delivery.deliver();
    delivery.confirm();
    try expectReports(&delivery, &.{});
    try std.testing.expectEqual(@as(usize, 0), delivery.len);
}

test "a retry reports every unconfirmed correction again under its own id" {
    var delivery: Delivery = .{};
    _ = delivery.take(1);
    const first = delivery.deliver();
    try expectReports(&delivery, &.{.{ .input = 1, .request = first, .stage = .taken }});
    // The first attempt failed with no response byte; the turn took another
    // correction before the retry.
    _ = delivery.take(2);
    const retry = delivery.deliver();
    try expectReports(&delivery, &.{
        .{ .input = 1, .request = retry, .stage = .taken },
        .{ .input = 2, .request = retry, .stage = .taken },
    });
    delivery.confirm();
    try expectReports(&delivery, &.{
        .{ .input = 1, .request = retry, .stage = .confirmed },
        .{ .input = 2, .request = retry, .stage = .confirmed },
    });
}

test "a withdrawn request gives its corrections to the next one" {
    var delivery: Delivery = .{};
    _ = delivery.take(3);
    _ = delivery.deliver();
    delivery.withdraw();
    // Nothing reached the provider, so a confirm now has nothing to confirm.
    delivery.confirm();
    const resend = delivery.deliver();
    delivery.confirm();
    // The host read nothing in between: one taken, the latest, then the confirm.
    try expectReports(&delivery, &.{
        .{ .input = 3, .request = resend, .stage = .taken },
        .{ .input = 3, .request = resend, .stage = .confirmed },
    });
}

test "a correction taken during a request waits for the next one" {
    var delivery: Delivery = .{};
    _ = delivery.take(1);
    const carried = delivery.deliver();
    _ = delivery.take(2);
    delivery.confirm();
    try expectReports(&delivery, &.{
        .{ .input = 1, .request = carried, .stage = .taken },
        .{ .input = 1, .request = carried, .stage = .confirmed },
    });
    try std.testing.expect(!delivery.hasReports());
    const next = delivery.deliver();
    try expectReports(&delivery, &.{.{ .input = 2, .request = next, .stage = .taken }});
}

test "the delivery holds live steering's bound of corrections, and one past it is refused" {
    var delivery: Delivery = .{};
    for (0..max_corrections) |index| try std.testing.expect(delivery.take(index + 1));
    try std.testing.expect(!delivery.take(max_corrections + 1));
    const request = delivery.deliver();
    delivery.confirm();
    var out: [max_reports]Report = undefined;
    const reports = delivery.takeReports(&out);
    try std.testing.expectEqual(max_reports, reports.len);
    try std.testing.expectEqual(Report{ .input = max_corrections, .request = request, .stage = .confirmed }, reports[max_reports - 1]);
    try std.testing.expect(delivery.take(max_corrections + 1));
}
