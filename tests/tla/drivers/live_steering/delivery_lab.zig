//! The lab of tests/tla/drivers/live_steering/delivery.ts: a real worker
//! (src/core/agent/worker_runtime.zig), the real framing of what its turns
//! take (src/core/agent/runtime/orchestrator.zig append_steering_guidance,
//! src/core/agent/runtime/execution_memory.zig appendCorrection), and the
//! real live steering decisions (src/core/live_steering/live_steering.zig)
//! that read its reports, driven one step of
//! tests/tla/live_steering/WorkerDelivery.tla at a time.
//!
//! The driver copies this file to the root of a staged copy of src/ and
//! builds it with `zig build worker-delivery-lab`. It reads one command per
//! line on standard input and prints the state as one JSON line for each
//! `dump`:
//!
//!   reset N     a new worker and live steering, with corrections 1..N
//!   post        live steering accepts, admits, and redirects the next
//!               correction, and posts it to the worker
//!   mail        a subagent posts its report to the worker
//!   read        the host takes the worker's reports and feeds each to
//!               live steering
//!   start       the idle worker starts a turn with its oldest message
//!   take        the turn takes what waits at a step boundary, or at its
//!               last one in phase final
//!   deliver     a model request is about to send its first byte
//!   withdraw    the client withdraws it, as one that never left
//!   fail        it failed with no response; the turn will retry it
//!   confirm     its first response byte came back
//!   call        the model calls a tool, which starts running
//!   result      the tool finishes
//!   reply       the model replies with no tool call
//!   finish      the turn ends
//!   dump        print the state in the model's terms
//!
//! The lab plays the turn's own steps, as the orchestrator does; the worker,
//! the framing, and live steering are the code under test.

const std = @import("std");
const worker_runtime = @import("core/agent/worker_runtime.zig");
const orchestrator = @import("core/agent/runtime/orchestrator.zig");
const execution_memory = @import("core/agent/runtime/execution_memory.zig");
const live_steering = @import("core/live_steering/live_steering.zig");
const types = @import("core/shared/types.zig");

const Allocator = std.mem.Allocator;
const WorkerRuntime = worker_runtime.WorkerRuntime;

const max_inputs = 8;
const report_text = "report";
const correction_prefix = "correction-";

const Entry = struct { k: []const u8, id: u64 };

const Lab = struct {
    alloc: Allocator,
    arena_state: std.heap.ArenaAllocator,
    worker: WorkerRuntime = .{},
    steering: live_steering.State = .{},
    n: u64 = 0,
    next_post: u64 = 1,
    mailed: bool = false,
    turn_id: u64 = 0,
    phase: []const u8 = "none",
    context: std.ArrayList(Entry) = .empty,
    answered: [max_inputs + 1]bool = @splat(false),
    host_err: bool = false,
    interrupts: u64 = 0,
    tools: u64 = 0,
    turns: u64 = 0,

    fn arena(self: *Lab) Allocator {
        return self.arena_state.allocator();
    }

    fn reset(self: *Lab, n: u64) void {
        self.worker.deinit(self.alloc);
        _ = self.arena_state.reset(.free_all);
        self.* = .{ .alloc = self.alloc, .arena_state = self.arena_state, .n = n };
    }

    fn prompt(self: *Lab, text: []const u8) !worker_runtime.QueuedPrompt {
        return .{
            .author = .user,
            .prompt = try self.alloc.dupe(u8, text),
            .images = &.{},
            .model = try self.alloc.dupe(u8, "provider/model"),
            .api_key = try self.alloc.dupe(u8, "key"),
            .permission_mode = .auto,
            .history = try self.alloc.alloc(types.HistoryTurn, 0),
            .grants = try self.alloc.alloc(types.PermissionGrant, 0),
        };
    }

    fn step(self: *Lab, event: live_steering.Event) live_steering.Decision {
        const decision = self.steering.step(event);
        if (decision.@"error" != null) self.host_err = true;
        return decision;
    }

    fn post(self: *Lab) !void {
        const input = self.next_post;
        self.next_post += 1;
        _ = self.step(.{ .turn = 1, .input = input, .payload = .{ .accept = .{ .text = input, .bytes = 16 } } });
        _ = self.step(.{ .turn = 1, .input = input, .payload = .{ .admit = .{ .route = 1 } } });
        const attempt = self.steering.slots[slotOf(&self.steering, input).?].attempt;
        const decision = self.step(.{ .turn = 1, .input = input, .payload = .{ .reviewed = .{ .attempt = attempt, .intent = .redirect, .reply = input, .revision = 0 } } });
        for (decision.effects[0..decision.effect_count]) |effect| switch (effect) {
            .post => |posted| {
                var text_buf: [32]u8 = undefined;
                var queued = try self.prompt(try std.mem.print(&text_buf, correction_prefix ++ "{d}", .{posted.input}));
                queued.correction = .{ .input = posted.input };
                const was_cancel = self.worker.isCancelRequested();
                const was_yield = self.worker.tool_yield_requested.load(.seq_cst);
                try self.worker.postCorrection(self.alloc, queued);
                if ((!was_cancel and self.worker.isCancelRequested()) or (!was_yield and self.worker.tool_yield_requested.load(.seq_cst))) self.interrupts += 1;
            },
            else => {},
        };
    }

    fn mail(self: *Lab) !void {
        var report = try self.prompt(report_text);
        report.author = .child;
        report.mail = .report;
        try self.worker.postMail(self.alloc, report);
        self.mailed = true;
    }

    fn read(self: *Lab) void {
        var out: [worker_runtime.max_correction_reports]worker_runtime.CorrectionReport = undefined;
        for (self.worker.takeCorrectionReports(&out)) |report| {
            const payload: live_steering.Payload = switch (report.stage) {
                .taken => .{ .taken = .{ .request = report.request } },
                .confirmed => .{ .confirmed = .{ .request = report.request } },
            };
            _ = self.step(.{ .turn = 1, .input = report.input, .payload = payload });
        }
    }

    /// Adds the messages the turn's framing made, as the model's entries.
    fn addFramed(self: *Lab, messages: []const types.ChatMessage) !void {
        for (messages) |message| {
            const content = message.content orelse return error.LabFailed;
            const entry: Entry = if (message.recovery_prompt)
                .{ .k = "note", .id = 0 }
            else if (std.mem.eql(u8, content, report_text))
                .{ .k = "child", .id = self.n + 1 }
            else if (execution_memory.isUserSteering(message))
                .{ .k = "user", .id = try correctionId(content) }
            else
                return error.LabFailed;
            try self.context.append(self.arena(), entry);
        }
    }

    fn start(self: *Lab) !void {
        const work = (try self.worker.tryTakeNextWork(self.alloc)) orelse return error.LabFailed;
        const job = work.prompt;
        defer worker_runtime.freeQueuedPrompt(self.alloc, job);
        self.turns += 1;
        self.turn_id = job.turn_id;
        self.phase = "boundary";
        try self.context.append(self.arena(), .{ .k = "turn", .id = self.turns });
        if (job.correction) |correction| {
            try self.context.append(self.arena(), .{ .k = "user", .id = correction.input });
            var messages: std.ArrayList(types.ChatMessage) = .empty;
            try execution_memory.appendCorrection(self.arena(), &messages, .turn_prompt, job.prompt, job.input_id, correction.question, correction.answer);
            try self.addFramed(messages.items);
        } else {
            try self.context.append(self.arena(), .{ .k = "child", .id = self.n + 1 });
        }
    }

    fn take(self: *Lab) !void {
        const kind: worker_runtime.SteeringBoundaryKind = if (std.mem.eql(u8, self.phase, "final")) .finalizing else .model;
        const result = try self.worker.takeSteeringBoundary(self.alloc, self.turn_id, kind);
        const owned = switch (result) {
            .continue_turn => |messages| messages,
            .none, .handoff, .interrupt => return error.LabFailed,
        };
        const guidance = try worker_runtime.moveSteeringMessages(self.arena(), self.alloc, owned);
        var messages: std.ArrayList(types.ChatMessage) = .empty;
        try orchestrator.append_steering_guidance(self.arena(), &messages, guidance);
        try self.addFramed(messages.items);
        self.phase = "boundary";
    }

    fn deliver(self: *Lab) !void {
        if (!self.worker.deliverModelRequest(self.turn_id)) return error.LabFailed;
        self.phase = "request";
    }

    fn confirm(self: *Lab) void {
        for (self.worker.corrections.entries[0..self.worker.corrections.len]) |entry| {
            if (entry.where == .in_flight or entry.where == .unconfirmed) self.answered[entry.input] = true;
        }
        self.worker.confirmModelRequest(self.turn_id);
        self.phase = "stream";
    }

    fn callId(self: *Lab, buf: []u8) ![]const u8 {
        return std.mem.print(buf, "call-{d}", .{self.tools});
    }

    fn call(self: *Lab) !void {
        self.tools += 1;
        var buf: [32]u8 = undefined;
        try self.worker.pushEvent(self.alloc, .{ .tool_lifecycle = &.{ .authoritative_started = .{
            .id = .{ .turn_id = self.turn_id, .call_id = try self.callId(&buf) },
            .reconciles_provisional_call_id = null,
            .tool_name = "shell",
            .activity_kind = .command,
        } } });
        try self.context.append(self.arena(), .{ .k = "call", .id = self.tools });
        self.phase = "tool";
    }

    fn toolEnds(self: *Lab) !void {
        var buf: [32]u8 = undefined;
        try self.worker.pushEvent(self.alloc, .{ .tool_lifecycle = &.{ .terminal = .{
            .id = .{ .turn_id = self.turn_id, .call_id = try self.callId(&buf) },
            .outcome = .{ .kind = .completed, .summary = "completed" },
        } } });
        try self.context.append(self.arena(), .{ .k = "result", .id = self.tools });
        self.phase = "boundary";
    }

    fn finish(self: *Lab) void {
        self.worker.finishProcessing();
        self.phase = "none";
    }

    fn dump(self: *Lab, out: *std.Io.Writer) !void {
        try out.print("{{\"nextPost\":{d},\"mailed\":{},\"turn\":\"{s}\",\"phase\":\"{s}\",\"queue\":[", .{
            self.next_post, self.mailed, if (self.worker.worker_processing) "run" else "idle", self.phase,
        });
        for (self.worker.queued_prompts.items, 0..) |queued, index| {
            if (index > 0) try out.writeAll(",");
            if (queued.correction) |correction| {
                try out.print("{{\"k\":\"user\",\"id\":{d}}}", .{correction.input});
            } else {
                try out.print("{{\"k\":\"child\",\"id\":{d}}}", .{self.n + 1});
            }
        }
        try out.writeAll("],\"context\":[");
        for (self.context.items, 0..) |entry, index| {
            if (index > 0) try out.writeAll(",");
            try out.print("{{\"k\":\"{s}\",\"id\":{d}}}", .{ entry.k, entry.id });
        }
        try out.writeAll("]");
        const delivery = &self.worker.corrections;
        inline for (.{ .{ "unsent", .unsent }, .{ "inflight", .in_flight }, .{ "unconfirmed", .unconfirmed } }) |set| {
            try out.print(",\"{s}\":[", .{set[0]});
            var first = true;
            for (delivery.entries[0..delivery.len]) |entry| {
                if (entry.where != set[1]) continue;
                if (!first) try out.writeAll(",");
                first = false;
                try out.print("{d}", .{entry.input});
            }
            try out.writeAll("]");
        }
        try out.print(",\"req\":{d},\"pending\":[", .{delivery.last_request});
        var first = true;
        for (delivery.entries[0..delivery.len]) |entry| {
            if (!entry.report_taken and !entry.report_confirmed) continue;
            if (!first) try out.writeAll(",");
            first = false;
            try out.print("{{\"i\":{d},\"r\":{d},\"taken\":{},\"confirmed\":{}}}", .{ entry.input, entry.request, entry.report_taken, entry.report_confirmed });
        }
        try out.writeAll("],\"stage\":[");
        for (1..self.n + 1) |input| {
            if (input > 1) try out.writeAll(",");
            const stage, const request = if (input >= self.next_post)
                .{ "none", @as(u64, 0) }
            else if (slotOf(&self.steering, input)) |index|
                .{ @tagName(self.steering.slots[index].phase), self.steering.slots[index].request }
            else
                .{ "confirmed", @as(u64, 0) };
            try out.print("{{\"s\":\"{s}\",\"r\":{d}}}", .{ stage, request });
        }
        try out.writeAll("],\"answered\":[");
        first = true;
        for (1..self.n + 1) |input| {
            if (!self.answered[input]) continue;
            if (!first) try out.writeAll(",");
            first = false;
            try out.print("{d}", .{input});
        }
        try out.print("],\"hostErr\":{},\"interrupts\":{d},\"tools\":{d},\"turns\":{d}}}\n", .{ self.host_err, self.interrupts, self.tools, self.turns });
    }
};

fn slotOf(state: *const live_steering.State, input: u64) ?usize {
    for (state.slots, 0..) |slot, index| {
        if (slot.phase != .free and slot.input == input) return index;
    }
    return null;
}

fn correctionId(content: []const u8) !u64 {
    const start = std.mem.find(u8, content, correction_prefix) orelse return error.LabFailed;
    var end = start + correction_prefix.len;
    while (end < content.len and std.ascii.isDigit(content[end])) end += 1;
    return std.fmt.parseInt(u64, content[start + correction_prefix.len .. end], 10);
}

fn fail(comptime format: []const u8, args: anytype) error{LabFailed} {
    std.debug.print(format ++ "\n", args);
    return error.LabFailed;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = std.heap.smp_allocator;
    var lab: Lab = .{ .alloc = alloc, .arena_state = .init(alloc) };
    defer lab.worker.deinit(alloc);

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
            lab.reset(try std.fmt.parseInt(u64, words.next().?, 10));
        } else if (std.mem.eql(u8, command, "post")) {
            try lab.post();
        } else if (std.mem.eql(u8, command, "mail")) {
            try lab.mail();
        } else if (std.mem.eql(u8, command, "read")) {
            lab.read();
        } else if (std.mem.eql(u8, command, "start")) {
            try lab.start();
        } else if (std.mem.eql(u8, command, "take")) {
            try lab.take();
        } else if (std.mem.eql(u8, command, "deliver")) {
            try lab.deliver();
        } else if (std.mem.eql(u8, command, "withdraw")) {
            lab.worker.withdrawModelRequest(lab.turn_id);
            lab.phase = "resend";
        } else if (std.mem.eql(u8, command, "fail")) {
            lab.phase = "resend";
        } else if (std.mem.eql(u8, command, "confirm")) {
            lab.confirm();
        } else if (std.mem.eql(u8, command, "call")) {
            try lab.call();
        } else if (std.mem.eql(u8, command, "result")) {
            try lab.toolEnds();
        } else if (std.mem.eql(u8, command, "reply")) {
            lab.phase = "final";
        } else if (std.mem.eql(u8, command, "finish")) {
            lab.finish();
        } else if (std.mem.eql(u8, command, "dump")) {
            try lab.dump(out);
        } else return fail("unknown command {s}", .{command});
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => return err,
    }
    try out.flush();
}
