//! The lab of tests/tla/drivers/talker/connection.ts: the real Fast Talker
//! route (src/core/talker/route.zig) and attempts (src/core/talker/talker.zig)
//! on one shared fake transport for each of Codex and Grok, each passing its
//! requests through that provider's own serializer, driven one step of
//! tests/tla/talker/TalkerConnection.tla at a time.
//!
//! The driver copies this file to the root of a staged copy of src/ and
//! builds it with `zig build talker-lab`. It reads one command per line on
//! standard input and prints a state as one JSON line for each `dump`:
//!
//!   reset N CM CE GM GE  new attempts with inputs 1..N, the fast_talker entry
//!                        of Codex (model CM, effort CE) and of Grok (GM, GE),
//!                        and a main agent request held on Codex
//!   ask I                input I asks on the active connection
//!   settle I KIND        input I's transport returns KIND (reply, timeout, http)
//!   cancel I             the host cancels input I's attempt
//!   signin P             provider P's sign-in changes
//!   switch               the person switches provider
//!   arrive P             provider P's model catalog answers
//!   mainends             the main request's reply comes
//!   dump                 print the state in the model's terms
//!
//! A model is `main`, `mini`, or `gone`; an effort is `lowest`, a level, or
//! `auto`. Every step finishes before the next one starts, on signals.

const std = @import("std");
const talker = @import("core/talker/talker.zig");
const types = @import("core/shared/types.zig");
const stream_provider = @import("core/agent/stream_provider.zig");
const gateway_step = @import("core/agent/runtime/gateway_step.zig");
const model_catalog = @import("core/gateway/model_catalog.zig");
const fast_talker = @import("core/config/fast_talker.zig");
const providers = @import("builtins/providers.zig");
const openai_codex = @import("gateway/openai_codex.zig");
const openai_codex_models = @import("gateway/openai_codex_models.zig");
const xai_grok = @import("gateway/xai_grok.zig");
const xai_grok_models = @import("gateway/xai_grok_models.zig");

const fixtures = talker.fixtures;
const Allocator = std.mem.Allocator;

const max_inputs = 2;
const main_input: u64 = 99;
const Provider = enum { codex, grok };

const LabError = error{ LabFailed, OutOfMemory };

const Collector = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    queue: [8]talker.Report = undefined,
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

const Start = struct { provider: Provider, account: u32, ready: bool };

const Input = struct {
    attempt: enum { idle, running, ended } = .idle,
    cancelled: bool = false,
    start: ?Start = null,
    settled: []const u8 = "none",
    reason: []const u8 = "none",
    events: u32 = 0,
};

const Entry = struct { model: []const u8, effort: []const u8 };

const Lab = struct {
    alloc: Allocator,
    io: std.Io,
    codex_catalog: std.ArrayList(model_catalog.ModelCatalogEntry),
    grok_catalog: std.ArrayList(model_catalog.ModelCatalogEntry),
    n: usize = 0,
    transports: [2]fixtures.FakeTransport = undefined,
    collector: Collector,
    attempts: ?*talker.Attempts = null,
    settings: fast_talker.Settings = .{},
    entries: [2]Entry = undefined,
    provider: Provider = .codex,
    account: [2]u32 = .{ 1, 1 },
    ready: [2]bool = .{ false, false },
    main: ?std.Io.Future(anyerror!void) = null,
    main_finished: bool = false,
    inputs: [max_inputs + 1]Input = @splat(.{}),
    secrets: [max_inputs + 1][32]u8 = undefined,
    accounts: [max_inputs + 1][32]u8 = undefined,

    fn reset(self: *Lab, n: usize, codex: Entry, grok: Entry) !void {
        self.stop();
        for (&self.transports, [_]stream_provider.BuildRequestFn{
            openai_codex.agent_stream_provider.build_request_fn.?,
            xai_grok.agent_stream_provider.build_request_fn.?,
        }) |*transport, build| {
            transport.* = .init(self.alloc, self.io);
            transport.build_fn = build;
        }
        self.collector = .{ .io = self.io };
        self.n = n;
        self.entries = .{ codex, grok };
        self.provider = .codex;
        self.account = .{ 1, 1 };
        self.ready = .{ false, false };
        self.inputs = @splat(.{});
        self.main_finished = false;
        self.settings = try settingsOf(self.alloc, codex, grok);
        self.attempts = try talker.Attempts.create(self.alloc, self.io, self.collector.sink());
        self.main = try self.io.concurrent(runMain, .{ self.alloc, self.transports[0].provider(), try self.credential(.codex, 0) });
        self.transports[0].waitHeld(main_input);
    }

    fn stop(self: *Lab) void {
        const attempts = self.attempts orelse return;
        attempts.destroy();
        self.attempts = null;
        if (self.main) |*request| {
            request.cancel(self.io) catch {
                // A main request cancelled at reset: its error is expected.
            };
            self.main = null;
        }
        for (self.collector.queue[0..self.collector.count]) |*report| report.deinit(self.alloc);
        for (&self.transports) |*transport| transport.deinit();
        self.settings.deinit(self.alloc);
    }

    /// The active sign-in of `provider`, kept in the input's own buffers
    /// (slot 0 for the main request), which outlive the call.
    fn credential(self: *Lab, provider: Provider, slot: usize) !types.CredentialLease {
        const number = self.account[@backingInt(provider)];
        var secret_writer: std.Io.Writer = .fixed(&self.secrets[slot]);
        var account_writer: std.Io.Writer = .fixed(&self.accounts[slot]);
        secret_writer.print("token-{t}-{d}", .{ provider, number }) catch return fail("sign-in {d} is too long", .{number});
        account_writer.print("acct-{t}-{d}", .{ provider, number }) catch return fail("sign-in {d} is too long", .{number});
        const secret = secret_writer.buffered();
        const account = account_writer.buffered();
        return .{ .direct = .{
            .secret_bytes = secret,
            .source = if (provider == .codex) .chatgpt_subscription else .grok_subscription,
            .account_id = account,
        } };
    }

    fn ask(self: *Lab, input: u64) !void {
        const provider = self.provider;
        const index = @backingInt(provider);
        const held = &self.inputs[input];
        held.start = .{ .provider = provider, .account = self.account[index], .ready = self.ready[index] };
        const catalog: talker.Catalog = .{
            .entries = if (!self.ready[index]) null else if (provider == .codex) self.codex_catalog.items else self.grok_catalog.items,
            .authoritative = if (provider == .codex)
                providers.native.codex.capabilities.authoritative_model_catalog
            else
                providers.native.grok.capabilities.authoritative_model_catalog,
        };
        const provider_id: @import("core/config/model_provider.zig").ProviderId = if (provider == .codex) .codex else .grok;
        const connection: talker.Connection = .{
            .provider = self.transports[index].provider(),
            .provider_id = provider_id,
            .credential = try self.credential(provider, input),
            .session_id = "session-1",
        };
        const route = talker.routeFor(&self.settings, connection, mainModel(provider), catalog);
        const immediate = try self.attempts.?.start(.{
            .turn = 1,
            .input = input,
            .attempt = input,
            .revision = 0,
            .text = "Did the connection test pass?",
            .connection = connection,
            .route = route,
        });
        if (immediate) |report_value| {
            var report = report_value;
            defer report.deinit(self.alloc);
            if (route != .fallback) return fail("ask {d}: ended at once on a ready route", .{input});
            held.attempt = .ended;
            held.reason = "fallback";
            held.events += 1;
            return;
        }
        held.attempt = .running;
        self.transports[index].waitHeld(input);
    }

    fn settle(self: *Lab, input: u64, kind: []const u8) !void {
        const held = &self.inputs[input];
        // Code that left the model's path, such as a planted defect, ends the
        // walk here instead of waiting for a report that cannot come.
        if (held.attempt != .running) return fail("settle {d}: no attempt runs", .{input});
        const answer: fixtures.Answer, const name: []const u8 = if (std.mem.eql(u8, kind, "reply"))
            .{ fixtures.answers.status, "reply" }
        else if (std.mem.eql(u8, kind, "timeout"))
            .{ fixtures.answers.timeout, "timeout" }
        else if (std.mem.eql(u8, kind, "http"))
            .{ fixtures.answers.unavailable, "http" }
        else
            return fail("unknown settle kind {s}", .{kind});
        held.settled = name;
        self.transports[@backingInt(held.start.?.provider)].answer(input, answer);
        var report = self.collector.waitFor(input);
        defer report.deinit(self.alloc);
        held.attempt = .ended;
        held.reason = switch (report.outcome) {
            .cancelled => "cancelled",
            .reply => "reply",
            .failed => |reason| switch (reason) {
                .timeout => "timeout",
                .unavailable => "unavailable",
                else => |other| return fail("settle {d}: failed {t}", .{ input, other }),
            },
        };
        if (report.event(200 + input) != null) held.events += 1;
    }

    fn cancel(self: *Lab, input: u64) !void {
        if (self.inputs[input].attempt != .running) return fail("cancel {d}: no attempt runs", .{input});
        self.inputs[input].cancelled = true;
        self.attempts.?.cancel(input);
    }

    fn mainEnds(self: *Lab) !void {
        self.transports[0].answer(main_input, fixtures.answers.status);
        var request = self.main.?;
        self.main = null;
        try request.await(self.io);
        self.main_finished = true;
    }

    fn dump(self: *Lab, w: *std.Io.Writer) !void {
        try w.print("{{\"provider\":\"{t}\",\"account\":{{\"codex\":{d},\"grok\":{d}}},\"catalog\":{{\"codex\":\"{s}\",\"grok\":\"{s}\"}},", .{
            self.provider, self.account[0], self.account[1], readyName(self.ready[0]), readyName(self.ready[1]),
        });
        try w.print("\"settings\":{{\"codex\":{{\"model\":\"{s}\",\"effort\":\"{s}\"}},\"grok\":{{\"model\":\"{s}\",\"effort\":\"{s}\"}}}},", .{
            self.entries[0].model, self.entries[0].effort, self.entries[1].model, self.entries[1].effort,
        });
        try w.print("\"main\":\"{s}\",\"inputs\":[", .{if (self.main_finished) "finished" else "streaming"});
        for (1..self.n + 1) |input| {
            const held = self.inputs[input];
            if (input > 1) try w.writeByte(',');
            try w.print("{{\"attempt\":\"{t}\",\"cancelled\":{},\"settled\":\"{s}\",\"reason\":\"{s}\",\"events\":{d},\"start\":", .{
                held.attempt, held.cancelled, held.settled, held.reason, held.events,
            });
            if (held.start) |start| {
                try w.print("{{\"provider\":\"{t}\",\"account\":{d},\"catalog\":\"{s}\"}}", .{ start.provider, start.account, readyName(start.ready) });
            } else try w.writeAll("null");
            try w.writeAll(",\"sent\":");
            try self.writeSent(w, input);
            try w.writeByte('}');
        }
        try w.writeAll("]}\n");
    }

    /// What input `input`'s request carried, read back from the transport
    /// that got it and the body that provider's serializer wrote.
    fn writeSent(self: *Lab, w: *std.Io.Writer, input: u64) !void {
        for (&self.transports, [_]Provider{ .codex, .grok }) |*transport, dest| {
            for (transport.requests()) |*seen| {
                if (seen.input != input) continue;
                const wire = seen.wire orelse return fail("input {d}: no wire body", .{input});
                const fresh = std.mem.find(u8, wire, "previous_response_id") == null and
                    std.mem.count(u8, wire, "\"role\":\"user\"") == 1;
                try w.print("{{\"dest\":\"{t}\",\"account\":{d},\"model\":\"{s}\",\"effort\":\"{s}\",\"fresh\":{}}}", .{
                    dest, accountOf(seen.secret orelse ""), modelName(seen.model), effortOf(wire), fresh,
                });
                return;
            }
        }
        try w.writeAll("null");
    }
};

fn runMain(alloc: Allocator, provider: stream_provider.Provider, credential: types.CredentialLease) anyerror!void {
    var delivery = stream_provider.DeliveryCertainty.init();
    var evidence: stream_provider.AttemptEvidence = .{};
    var cancelled = std.atomic.Value(bool).init(false);
    var events_context: u8 = 0;
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = "{\"input\":99,\"text\":\"Run the database tests.\"}" }};
    var result = try gateway_step.streamModelCompletion(provider, alloc, .{
        .credential = credential,
        .session_id = "session-1",
        .model = "gpt-main",
        .retry_count = 1,
        .messages = &messages,
        .tool_choice = .auto,
        .provider_options = .{ .reasoning = types.ReasoningEffort.literal("high") },
        .trace_ctx = .{},
        .content_capture_limit = null,
        .delivery = &delivery,
        .attempt_evidence = &evidence,
        .events = .{ .context = &events_context, .emit_fn = ignoreEvent },
        .cancel_flag = &cancelled,
    });
    result.deinit(alloc);
}

fn ignoreEvent(_: *anyopaque, _: stream_provider.Event) void {}

fn readyName(ready: bool) []const u8 {
    return if (ready) "ready" else "unread";
}

fn mainModel(provider: Provider) []const u8 {
    return if (provider == .codex) "gpt-main" else "grok-main";
}

/// The model's name for a model id the lab sends.
fn modelName(id: []const u8) []const u8 {
    for ([_][]const u8{ "main", "mini", "gone" }) |name| {
        if (std.mem.endsWith(u8, id, name)) return name;
    }
    return "other";
}

fn modelId(provider: Provider, name: []const u8) ![]const u8 {
    const table = [_][3][]const u8{ .{ "main", "gpt-main", "grok-main" }, .{ "mini", "gpt-mini", "grok-mini" }, .{ "gone", "gpt-gone", "grok-gone" } };
    for (table) |row| if (std.mem.eql(u8, row[0], name)) return row[@as(usize, @backingInt(provider)) + 1];
    return fail("unknown model {s}", .{name});
}

/// The sign-in number in `token-<provider>-<n>`.
fn accountOf(secret: []const u8) u32 {
    const dash = std.mem.findScalarLast(u8, secret, '-') orelse return 0;
    return std.fmt.parseInt(u32, secret[dash + 1 ..], 10) catch 0;
}

/// The effort a Responses body names, or `omit`.
fn effortOf(wire: []const u8) []const u8 {
    const key = "\"reasoning\":{\"effort\":\"";
    const start = (std.mem.find(u8, wire, key) orelse return "omit") + key.len;
    const end = std.mem.findScalarPos(u8, wire, start, '"') orelse return "omit";
    return wire[start..end];
}

/// The profile's `fast_talker` value for the two entries, read by the real parser.
fn settingsOf(alloc: Allocator, codex: Entry, grok: Entry) !fast_talker.Settings {
    var text: std.Io.Writer.Allocating = .init(alloc);
    defer text.deinit();
    const w = &text.writer;
    try w.writeByte('{');
    for ([_]Provider{ .codex, .grok }, [_]Entry{ codex, grok }, 0..) |provider, entry, index| {
        if (index > 0) try w.writeByte(',');
        try w.print("\"{t}\":{{", .{provider});
        var fields: usize = 0;
        if (!std.mem.eql(u8, entry.model, "main")) {
            try w.print("\"model\":\"{s}\"", .{try modelId(provider, entry.model)});
            fields += 1;
        }
        if (!std.mem.eql(u8, entry.effort, "lowest")) {
            if (fields > 0) try w.writeByte(',');
            try w.print("\"effort\":\"{s}\"", .{entry.effort});
        }
        try w.writeByte('}');
    }
    try w.writeByte('}');
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, text.written(), .{});
    defer parsed.deinit();
    return fast_talker.parse(alloc, parsed.value);
}

fn catalogOf(result: model_catalog.ProviderResult) !std.ArrayList(model_catalog.ModelCatalogEntry) {
    return switch (result) {
        .catalog => |catalog| catalog,
        .failure => fail("the fixture catalog was refused", .{}),
    };
}

fn providerOf(word: []const u8) !Provider {
    return std.meta.stringToEnum(Provider, word) orelse fail("unknown provider {s}", .{word});
}

fn fail(comptime fmt: []const u8, args: anytype) error{LabFailed} {
    std.debug.print("lab: " ++ fmt ++ "\n", args);
    return error.LabFailed;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = std.heap.smp_allocator;
    var lab: Lab = .{
        .alloc = alloc,
        .io = io,
        .codex_catalog = try catalogOf(try openai_codex_models.catalogFromBody(alloc, fixtures.codex_catalog)),
        .grok_catalog = try catalogOf(try xai_grok_models.catalogFromBodies(alloc, fixtures.grok_catalog, null)),
        .collector = .{ .io = io },
    };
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
            const n = try std.fmt.parseInt(usize, words.next().?, 10);
            const codex: Entry = .{ .model = words.next().?, .effort = words.next().? };
            const grok: Entry = .{ .model = words.next().?, .effort = words.next().? };
            // The words live in the read buffer, which the next line reuses.
            try lab.reset(n, try keep(codex), try keep(grok));
        } else if (std.mem.eql(u8, command, "ask")) {
            try lab.ask(try std.fmt.parseInt(u64, words.next().?, 10));
        } else if (std.mem.eql(u8, command, "settle")) {
            const input = try std.fmt.parseInt(u64, words.next().?, 10);
            try lab.settle(input, words.next().?);
        } else if (std.mem.eql(u8, command, "cancel")) {
            try lab.cancel(try std.fmt.parseInt(u64, words.next().?, 10));
        } else if (std.mem.eql(u8, command, "signin")) {
            lab.account[@backingInt(try providerOf(words.next().?))] += 1;
        } else if (std.mem.eql(u8, command, "switch")) {
            lab.provider = if (lab.provider == .codex) .grok else .codex;
        } else if (std.mem.eql(u8, command, "arrive")) {
            lab.ready[@backingInt(try providerOf(words.next().?))] = true;
        } else if (std.mem.eql(u8, command, "mainends")) {
            try lab.mainEnds();
        } else if (std.mem.eql(u8, command, "dump")) {
            try lab.dump(out);
        } else return fail("unknown command {s}", .{command});
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => return err,
    }
    try out.flush();
}

/// The static name for a model or effort word.
fn keep(entry: Entry) !Entry {
    const words = [_][]const u8{ "main", "mini", "gone", "lowest", "low", "high", "auto" };
    var kept: Entry = undefined;
    inline for (.{ "model", "effort" }) |field| {
        @field(kept, field) = for (words) |word| {
            if (std.mem.eql(u8, word, @field(entry, field))) break word;
        } else return fail("unknown entry word {s}", .{@field(entry, field)});
    }
    return kept;
}
