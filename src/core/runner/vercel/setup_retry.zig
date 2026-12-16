//! When remote setup sends one of its requests again (R1.5, R3.3). Pure: no I/O, no clock, no
//! allocation. The caller sends, measures, waits, and counts; this file only decides.
//!
//! Only a safe method is sent again, and only after a failure that may pass: no answer (the
//! connection failed or broke, or the request ran past its deadline), a 408, a 429, or a 5xx.
//! A POST is never sent again, because the server may have acted on it. A 401 or 403 is a sign-in
//! failure and is never sent again. `tests/tla/runner/RunnerSetup.tla` `SetupGetCapped` and
//! `NoSetupPostResent` model the cap and the POST rule.
const std = @import("std");

/// The first send and one more.
pub const max_sends: u8 = 2;
/// The pause before the second send.
pub const retry_wait_ms: i64 = 500;
/// The time from the start of the first send to the end of the last one.
pub const budget_ms: i64 = 20_000;
/// A second send that would get less time than this, or than one full deadline when that is
/// shorter, is not sent.
pub const min_retry_deadline_ms: i64 = 1_000;

/// What one send of a request ended with.
pub const Result = union(enum) {
    /// The server answered with this HTTP status.
    status: u16,
    /// No answer came: the connection failed or broke, or the request ran past its deadline.
    no_answer,
    /// The call ended for a reason a second send cannot change: a cancel, a reply over the size
    /// cap, or a path fx could not build.
    stopped,
};

pub const Send = struct {
    method: std.http.Method,
    result: Result,
    /// The sends of this request so far, the one that gave `result` included.
    sends: u8,
    /// From the start of the first send to now.
    elapsed_ms: i64,
    /// The deadline one send gets when the budget allows it.
    request_deadline_ms: i64,
};

pub const Plan = union(enum) {
    /// Keep `result`: it is the answer, or the last failure.
    done,
    /// Wait `wait_ms`, then send the same request again within `deadline_ms`.
    send_again: struct { wait_ms: i64, deadline_ms: i64 },
};

pub fn plan(send: Send) Plan {
    if (!send.method.safe()) return .done;
    if (send.request_deadline_ms <= 0) return .done;
    if (send.sends >= max_sends) return .done;
    if (!mayPass(send.result)) return .done;
    const left_ms = budget_ms - send.elapsed_ms - retry_wait_ms;
    const deadline_ms = @min(send.request_deadline_ms, left_ms);
    if (deadline_ms < @min(min_retry_deadline_ms, send.request_deadline_ms)) return .done;
    return .{ .send_again = .{ .wait_ms = retry_wait_ms, .deadline_ms = deadline_ms } };
}

/// Whether a second send can get another result.
fn mayPass(result: Result) bool {
    return switch (result) {
        .no_answer => true,
        .stopped => false,
        .status => |code| code == 408 or code == 429 or (code >= 500 and code <= 599),
    };
}

// --- Tests ---------------------------------------------------------------

const testing = std.testing;
const full_deadline_ms: i64 = 10_000;

fn firstGet(result: Result) Send {
    return .{ .method = .GET, .result = result, .sends = 1, .elapsed_ms = 7_900, .request_deadline_ms = full_deadline_ms };
}

const again_full: Plan = .{ .send_again = .{ .wait_ms = retry_wait_ms, .deadline_ms = full_deadline_ms } };

test "a GET with no answer, as when its connect timed out, is sent again once with a full deadline" {
    try testing.expectEqual(again_full, plan(firstGet(.no_answer)));
}

test "a GET answered 408, 429, or a 5xx is sent again" {
    for ([_]u16{ 408, 429, 500, 502, 503, 504, 599 }) |code| {
        try testing.expectEqual(again_full, plan(firstGet(.{ .status = code })));
    }
}

test "a sign-in failure, a missing object, a conflict, and every other answer are kept" {
    for ([_]u16{ 200, 204, 301, 400, 401, 403, 404, 409, 410, 422, 600 }) |code| {
        try testing.expectEqual(Plan.done, plan(firstGet(.{ .status = code })));
    }
}

test "a cancel, a reply over the cap, or a bad path is kept" {
    try testing.expectEqual(Plan.done, plan(firstGet(.stopped)));
}

test "a POST or another method that is not safe is never sent again, whatever it ended with" {
    for ([_]std.http.Method{ .POST, .PUT, .PATCH, .DELETE }) |method| {
        var send = firstGet(.no_answer);
        send.method = method;
        try testing.expectEqual(Plan.done, plan(send));
        send.result = .{ .status = 503 };
        try testing.expectEqual(Plan.done, plan(send));
    }
}

test "a request that was already sent twice is not sent a third time" {
    var send = firstGet(.no_answer);
    send.sends = max_sends;
    try testing.expectEqual(Plan.done, plan(send));
}

test "the second send gets only what is left of the budget, and none when too little is left" {
    var send = firstGet(.no_answer);
    send.elapsed_ms = full_deadline_ms;
    try testing.expectEqual(
        Plan{ .send_again = .{ .wait_ms = retry_wait_ms, .deadline_ms = budget_ms - full_deadline_ms - retry_wait_ms } },
        plan(send),
    );
    send.elapsed_ms = budget_ms - retry_wait_ms - min_retry_deadline_ms + 1;
    try testing.expectEqual(Plan.done, plan(send));
}

test "a send deadline shorter than the floor still gets its full deadline on the second send" {
    var send = firstGet(.no_answer);
    send.request_deadline_ms = 300;
    try testing.expectEqual(Plan{ .send_again = .{ .wait_ms = retry_wait_ms, .deadline_ms = 300 } }, plan(send));
}

test "a send deadline of zero or less never gives a second send" {
    for ([_]i64{ 0, -1, std.math.minInt(i64) / 2 }) |bad_deadline_ms| {
        var send = firstGet(.no_answer);
        send.request_deadline_ms = bad_deadline_ms;
        try testing.expectEqual(Plan.done, plan(send));
    }
}

test "laws: a second send is safe, capped, and ends within the budget, and more time used never adds one" {
    var prng = std.Random.DefaultPrng.init(0x5e7);
    const random = prng.random();
    const methods = [_]std.http.Method{ .GET, .HEAD, .POST, .PUT, .PATCH, .DELETE };
    for (0..20_000) |_| {
        const result: Result = switch (random.uintLessThan(u8, 3)) {
            0 => .{ .status = random.uintLessThan(u16, 700) },
            1 => .no_answer,
            else => .stopped,
        };
        const send: Send = .{
            .method = methods[random.uintLessThan(usize, methods.len)],
            .result = result,
            .sends = random.intRangeAtMost(u8, 1, 4),
            .elapsed_ms = random.intRangeAtMost(i64, 0, budget_ms + 1_000),
            .request_deadline_ms = random.intRangeAtMost(i64, -100, 30_000),
        };
        switch (plan(send)) {
            .done => {
                var later = send;
                later.elapsed_ms += random.intRangeAtMost(i64, 0, 5_000);
                try testing.expectEqual(Plan.done, plan(later));
            },
            .send_again => |again| {
                try testing.expect(send.method.safe());
                try testing.expect(send.sends < max_sends);
                try testing.expect(send.result != .stopped);
                if (send.result == .status) try testing.expect(send.result.status != 401 and send.result.status != 403);
                try testing.expect(again.deadline_ms >= @min(min_retry_deadline_ms, send.request_deadline_ms));
                try testing.expect(again.deadline_ms > 0);
                try testing.expect(again.deadline_ms <= send.request_deadline_ms);
                try testing.expect(send.elapsed_ms + again.wait_ms + again.deadline_ms <= budget_ms);
            },
        }
    }
}
