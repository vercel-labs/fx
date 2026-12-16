//! The lab of tests/tla/drivers/talker/driver.ts: the real Fast Talker
//! attempts (src/core/talker/talker.zig), their shared fake transport, and
//! the real live steering decisions (src/core/live_steering/live_steering.zig),
//! driven one model step at a time.
//!
//! The driver copies this file to the root of a staged copy of src/ and
//! builds it with `zig build talker-lab`. It reads one command per line on
//! standard input and prints a state as one JSON line for each `dump`:
//!
//!   reset N            new attempts and live steering, inputs 1..N accepted
//!   admit I ok|fallback   the host admits input I with that route
//!   observe            the worker publishes the next facts revision
//!   settle I KIND      input I's transport returns KIND (status, redirect,
//!                      clarify, other_tool, bad, http, timeout)
//!   withdraw I         the person withdraws input I; its attempt is cancelled
//!   cancelturn         the person cancels the turn
//!   dump               print the state in the model's terms
//!
//! Every step finishes before the next one starts: an admit waits until its
//! request reaches the transport, and a settle until its attempt reports.
//! Those are the model's atomic steps; the waits use signals.

const std = @import("std");
const talker = @import("core/talker/talker.zig");
const live_steering = @import("core/live_steering/live_steering.zig");
const types = @import("core/shared/types.zig");

const fixtures = talker.fixtures;
const Allocator = std.mem.Allocator;

const max_inputs = 4;
const talker_model = "talker/model";
const strict_order = [_][]const u8{"azure"};
const turn: u64 = 1;

const LabError = error{ LabFailed, OutOfMemory };

const Collector = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    queue: [16]talker.Report = undefined,
    count: usize = 0,

    fn sink(self: *Collector) talker.Sink {
        return .{ .context = self, .report_fn = take };
    }

    fn take(context: *anyopaque, report: talker.Report) void {
        const self: *Collector = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.queue[self.count] = report;
        self.count += 1;
        self.changed.broadcast(self.io);
    }

    /// Waits for the report of input `input` and takes it.
    fn waitFor(self: *Collector, input: u64) talker.Report {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            for (self.queue[0..self.count], 0..) |report, index| {
                if (report.input != input) continue;
                self.queue[index] = self.queue[self.count - 1];
                self.count -= 1;
                return report;
            }
            self.changed.waitUncancelable(self.io, &self.mutex);
        }
    }
};

const AttemptState = enum { idle, running, reported };

const Input = struct {
    attempt_id: live_steering.Id = 0,
    attempt: AttemptState = .idle,
    fell_back: bool = false,
    cancelled: bool = false,
    settled: []const u8 = "none",
    reports: u32 = 0,
    events: u32 = 0,
    shows: u32 = 0,
    asks: u32 = 0,
    notices: u32 = 0,
    posts: u32 = 0,
    usage: u32 = 0,
};

const Lab = struct {
    alloc: Allocator,
    io: std.Io,
    n: usize = 0,
    transport: fixtures.FakeTransport,
    collector: Collector,
    attempts: ?*talker.Attempts = null,
    state: live_steering.State = .{},
    rev: u64 = 0,
    inputs: [max_inputs + 1]Input = @splat(.{}),
    /// The route the next consult takes.
    route_ok: bool = true,

    fn reset(self: *Lab, n: usize) !void {
        self.stop();
        self.transport = .init(self.alloc, self.io);
        self.collector = .{ .io = self.io };
        self.state = .{};
        self.rev = 0;
        self.inputs = @splat(.{});
        self.n = n;
        self.attempts = try talker.Attempts.create(self.alloc, self.io, self.collector.sink());
        for (1..n + 1) |input| {
            const decision = self.state.step(.{ .turn = turn, .input = input, .payload = .{ .accept = .{ .text = 100 + input, .bytes = 21 } } });
            if (decision.@"error") |err| return fail("accept {d}: {t}", .{ input, err });
        }
    }

    fn stop(self: *Lab) void {
        if (self.attempts) |attempts| {
            attempts.destroy();
            self.attempts = null;
            // Reports of the attempts destroy cancelled.
            for (self.collector.queue[0..self.collector.count]) |*report| report.deinit(self.alloc);
            self.transport.deinit();
        }
    }

    fn admit(self: *Lab, input: u64, route_ok: bool) !void {
        self.inputs[input].fell_back = !route_ok;
        self.route_ok = route_ok;
        try self.step(.{ .turn = turn, .input = input, .payload = .{ .admit = .{ .route = 1 } } });
    }

    fn observe(self: *Lab) !void {
        self.rev += 1;
        try self.step(.{ .turn = turn, .payload = .{ .observe = .{ .snapshot = self.rev, .revision = self.rev } } });
    }

    fn settle(self: *Lab, input: u64, kind: []const u8) !void {
        const known = try answerOf(kind);
        self.inputs[input].settled = known.name;
        self.transport.answer(input, known.answer);
        const report = self.collector.waitFor(input);
        try self.take(report);
    }

    fn withdraw(self: *Lab, input: u64) !void {
        try self.step(.{ .turn = turn, .input = input, .payload = .withdraw });
        self.inputs[input].cancelled = true;
        self.attempts.?.cancel(self.inputs[input].attempt_id);
    }

    fn cancelTurn(self: *Lab) !void {
        for (self.inputs[1 .. self.n + 1]) |*held| {
            if (held.attempt == .running) held.cancelled = true;
        }
        try self.step(.{ .turn = turn, .payload = .cancel });
    }

    fn step(self: *Lab, event: live_steering.Event) LabError!void {
        const decision = self.state.step(event);
        if (decision.@"error") |err| switch (err) {
            // Late or refused: live steering changes nothing.
            .stale, .invalid => return,
            else => return fail("step {any}: {t}", .{ event.payload, err }),
        };
        for (decision.effects[0..decision.effect_count]) |effect| try self.carryOut(effect);
    }

    fn carryOut(self: *Lab, effect: live_steering.Effect) LabError!void {
        switch (effect) {
            .receipt, .save => {},
            .consult => |consult| try self.startAttempt(consult),
            .show => |show| self.inputs[show.input].shows += 1,
            .ask => |ask| self.inputs[ask.input].asks += 1,
            .post => |post| self.inputs[post.input].posts += 1,
            .notice => |notice| self.inputs[notice.input].notices += 1,
            .cancel_owned => |owned| self.attempts.?.cancelTurn(owned),
        }
    }

    fn startAttempt(self: *Lab, consult_effect: live_steering.Consult) LabError!void {
        const input = consult_effect.input;
        self.inputs[input].attempt_id = consult_effect.attempt;
        const ask: talker.Ask = .{
            .turn = turn,
            .input = input,
            .attempt = consult_effect.attempt,
            .revision = consult_effect.revision,
            .text = "Use Postgres instead.",
            .connection = .{
                .provider = self.transport.provider(),
                .provider_id = .gateway,
                .credential = .{ .direct = .{ .secret_bytes = "test-key", .source = .ai_gateway_api_key } },
                .provider_order = &strict_order,
                .provider_strict = true,
            },
            .route = if (self.route_ok) .{ .ready = .{ .model = talker_model, .effort = null } } else .fallback,
        };
        if (try self.attempts.?.start(ask)) |immediate| {
            try self.take(immediate);
            return;
        }
        self.inputs[input].attempt = .running;
        self.transport.waitHeld(input);
    }

    fn take(self: *Lab, report_value: talker.Report) LabError!void {
        var report = report_value;
        defer report.deinit(self.alloc);
        const held = &self.inputs[report.input];
        held.attempt = .reported;
        held.reports += 1;
        if ((report.usage.output_tokens orelse 0) > 0) held.usage += 1;
        const event = report.event(200 + report.input) orelse return;
        held.events += 1;
        try self.step(event);
    }

    fn stageOf(self: *const Lab, input: u64) []const u8 {
        for (self.state.slots) |slot| {
            if (slot.input != input) continue;
            return switch (slot.phase) {
                .free => continue,
                else => |phase| @tagName(phase),
            };
        }
        return "gone";
    }

    fn dump(self: *Lab, w: *std.Io.Writer) !void {
        const seen = self.transport.requests();
        try w.print("{{\"rev\":{d},\"inputs\":[", .{self.rev});
        for (1..self.n + 1) |input| {
            const held = self.inputs[input];
            if (input > 1) try w.writeByte(',');
            try w.print(
                "{{\"stage\":\"{s}\",\"attempt\":\"{t}\",\"fellBack\":{},\"cancelled\":{},\"settled\":\"{s}\",\"reports\":{d},\"events\":{d},\"shows\":{d},\"asks\":{d},\"notices\":{d},\"posts\":{d},\"usage\":{d},\"sent\":",
                .{ self.stageOf(input), held.attempt, held.fell_back, held.cancelled, held.settled, held.reports, held.events, held.shows, held.asks, held.notices, held.posts, held.usage },
            );
            try writeSent(w, seen, input);
            try w.writeByte('}');
        }
        try w.writeAll("]}\n");
    }
};

fn writeSent(w: *std.Io.Writer, seen: []const fixtures.Seen, input: u64) !void {
    for (seen) |*request| {
        if (request.input != input) continue;
        const model = if (std.mem.eql(u8, request.model, talker_model)) "talker" else "reviewer";
        const strict = request.provider_strict and request.provider_order.len == 1 and std.mem.eql(u8, request.provider_order[0], "azure");
        try w.print("{{\"model\":\"{s}\",\"strict\":{},\"rev\":{d},\"tools\":[", .{ model, strict, factsRevision(request.message) });
        for (request.toolNames(), 0..) |name, index| {
            if (index > 0) try w.writeByte(',');
            try w.print("\"{s}\"", .{name});
        }
        try w.writeAll("]}");
        return;
    }
    try w.writeAll("null");
}

fn factsRevision(message: []const u8) u64 {
    const key = "\"facts_revision\":";
    const start = (std.mem.find(u8, message, key) orelse return 999) + key.len;
    const end = std.mem.findScalarPos(u8, message, start, ',') orelse return 999;
    return std.fmt.parseInt(u64, message[start..end], 10) catch 999;
}

/// The transport's answer for `kind`, with a name that outlives the line.
fn answerOf(kind: []const u8) !struct { name: []const u8, answer: fixtures.Answer } {
    const table = .{
        .{ "status", fixtures.answers.status },
        .{ "redirect", fixtures.answers.redirect },
        .{ "clarify", fixtures.answers.clarify },
        .{ "other_tool", fixtures.answers.other_tool },
        .{ "bad", fixtures.answers.bad },
        .{ "http", fixtures.answers.unavailable },
        .{ "timeout", fixtures.answers.timeout },
    };
    inline for (table) |row| if (std.mem.eql(u8, kind, row[0])) return .{ .name = row[0], .answer = row[1] };
    return fail("unknown settle kind {s}", .{kind});
}

fn fail(comptime fmt: []const u8, args: anytype) error{LabFailed} {
    std.debug.print("lab: " ++ fmt ++ "\n", args);
    return error.LabFailed;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = std.heap.smp_allocator;
    var lab: Lab = .{ .alloc = alloc, .io = io, .transport = undefined, .collector = .{ .io = io } };
    defer lab.stop();

    var in_buf: [4096]u8 = undefined;
    var stdin = std.Io.File.stdin().reader(io, &in_buf);
    var out_buf: [64 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);
    const out = &stdout.interface;

    while (stdin.interface.takeDelimiterExclusive('\n')) |line| {
        stdin.interface.toss(1);
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const command = words.next() orelse continue;
        if (std.mem.eql(u8, command, "reset")) {
            try lab.reset(try std.fmt.parseInt(usize, words.next().?, 10));
        } else if (std.mem.eql(u8, command, "admit")) {
            const input = try std.fmt.parseInt(u64, words.next().?, 10);
            try lab.admit(input, std.mem.eql(u8, words.next().?, "ok"));
        } else if (std.mem.eql(u8, command, "observe")) {
            try lab.observe();
        } else if (std.mem.eql(u8, command, "settle")) {
            const input = try std.fmt.parseInt(u64, words.next().?, 10);
            try lab.settle(input, words.next().?);
        } else if (std.mem.eql(u8, command, "withdraw")) {
            try lab.withdraw(try std.fmt.parseInt(u64, words.next().?, 10));
        } else if (std.mem.eql(u8, command, "cancelturn")) {
            try lab.cancelTurn();
        } else if (std.mem.eql(u8, command, "dump")) {
            try lab.dump(out);
        } else return fail("unknown command {s}", .{command});
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => return err,
    }
    try out.flush();
}
