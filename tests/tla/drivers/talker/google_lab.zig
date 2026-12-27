//! The lab of tests/tla/drivers/talker/google.ts: the real Fast Talker route
//! (src/core/talker/route.zig) and attempts (src/core/talker/talker.zig) on
//! the real Google adapter (src/gateway/google_gemini.zig), which sends each
//! request over loopback HTTP to a server of the lab's own, driven one step
//! of tests/tla/talker/TalkerGoogle.tla at a time.
//!
//! The driver copies this file to the root of a staged copy of src/ and
//! builds it with `zig build talker-lab`. It reads one command per line on
//! standard input and prints a state as one JSON line for each `dump`:
//!
//!   reset N M E   new attempts with inputs 1..N, the fast_talker.google
//!                 entry (model M, effort E), and an AI Gateway entry beside it
//!   ask I         input I asks on the active Google sign-in
//!   settle I KIND Google answers input I's request with KIND (status,
//!                 clarify, malformed, unavailable, expired, quota)
//!   signin R      route R's sign-in changes (key or plan)
//!   switch        the person switches between API key and plan
//!   arrive R      route R's model catalog answers
//!   dump          print the state in the model's terms
//!
//! A model is `main`, `lite`, or `flash`; an effort is `lowest`, a level, or
//! `auto`. Every step finishes before the next one starts, on signals.

const std = @import("std");
const talker = @import("core/talker/talker.zig");
const types = @import("core/shared/types.zig");
const io_mod = @import("core/shared/io.zig");
const model_catalog = @import("core/gateway/model_catalog.zig");
const fast_talker = @import("core/config/fast_talker.zig");
const google_plan_pause = @import("core/auth/google_plan_pause.zig");
const providers = @import("builtins/providers.zig");
const google_gemini = @import("gateway/google_gemini.zig");

const Allocator = std.mem.Allocator;

const max_inputs = 2;
/// Requests one reset's server can take: at most one for each input.
const max_requests = 4;
const Route = enum { key, plan };

const LabError = error{ LabFailed, OutOfMemory };

/// One request the server read, with the input its message names.
const Request = struct {
    input: u64,
    head: []u8,
    body: []u8,
};

/// What the attempts report and what the server reads, behind one lock, so
/// a step can wait for whichever comes first.
const Board = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    reports: [8]talker.Report = undefined,
    report_count: usize = 0,
    requests: [max_requests]Request = undefined,
    request_count: usize = 0,
    /// The answer for each input's request, once the step sets it.
    answers: [max_inputs + 1]?[]const u8 = @splat(null),

    fn sink(self: *Board) talker.Sink {
        return .{ .context = self, .report_fn = take };
    }

    fn take(context: *anyopaque, report: talker.Report) void {
        const self: *Board = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.reports[self.report_count] = report;
        self.report_count += 1;
        self.changed.broadcast(self.io);
    }

    /// Takes input `input`'s report, the caller's to free, once it came.
    fn takeReport(self: *Board, input: u64) talker.Report {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            if (self.reportIndex(input)) |index| return self.removeReport(index);
            self.changed.waitUncancelable(self.io, &self.mutex);
        }
    }

    /// Waits until input `input`'s request reached the server or its report
    /// came. Returns the report when it came first; the caller frees it.
    fn sentOrReported(self: *Board, input: u64) ?talker.Report {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            if (self.reportIndex(input)) |index| return self.removeReport(index);
            for (self.requests[0..self.request_count]) |request| if (request.input == input) return null;
            self.changed.waitUncancelable(self.io, &self.mutex);
        }
    }

    fn reportIndex(self: *Board, input: u64) ?usize {
        for (self.reports[0..self.report_count], 0..) |report, index| if (report.input == input) return index;
        return null;
    }

    fn removeReport(self: *Board, index: usize) talker.Report {
        const report = self.reports[index];
        self.reports[index] = self.reports[self.report_count - 1];
        self.report_count -= 1;
        return report;
    }

    fn answer(self: *Board, input: u64, response: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.answers[input] = response;
        self.changed.broadcast(self.io);
    }

    fn deinit(self: *Board, alloc: Allocator) void {
        for (self.reports[0..self.report_count]) |*report| report.deinit(alloc);
        for (self.requests[0..self.request_count]) |request| {
            alloc.free(request.head);
            alloc.free(request.body);
        }
        self.* = .{ .io = self.io };
    }
};

/// The loopback server Google's adapter sends to. One task waits for each
/// connection; `stop` cancels every task and waits for each.
const Server = struct {
    alloc: Allocator,
    io: std.Io,
    board: *Board,
    listener: std.Io.net.Server,
    group: std.Io.Group = .init,

    fn start(self: *Server, alloc: Allocator, io: std.Io, board: *Board) !void {
        const address: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
        self.* = .{ .alloc = alloc, .io = io, .board = board, .listener = try address.listen(io, .{ .reuse_address = true }) };
        for (0..max_requests) |_| try self.group.concurrent(io, serveOne, .{self});
    }

    fn stop(self: *Server) void {
        self.group.cancel(self.io);
        self.listener.deinit(self.io);
    }

    fn serveOne(self: *Server) void {
        self.serve() catch |err| switch (err) {
            // `stop` ends the tasks that still wait.
            error.Canceled => {},
            else => std.debug.print("lab: the server failed: {t}\n", .{err}),
        };
    }

    fn serve(self: *Server) !void {
        const io = self.io;
        const stream = try self.listener.accept(io);
        defer stream.close(io);
        var read_buffer: [4096]u8 = undefined;
        var reader = stream.reader(io, &read_buffer);
        const input = try self.keep(&reader.interface);
        const response = try self.waitAnswer(input);
        var write_buffer: [4096]u8 = undefined;
        var writer = stream.writer(io, &write_buffer);
        try writer.interface.writeAll(response);
        try writer.interface.flush();
    }

    fn waitAnswer(self: *Server, input: u64) ![]const u8 {
        const board = self.board;
        try board.mutex.lock(self.io);
        defer board.mutex.unlock(self.io);
        while (board.answers[input] == null) try board.changed.wait(self.io, &board.mutex);
        return board.answers[input].?;
    }

    /// Reads one request and keeps it; returns the input it names.
    fn keep(self: *Server, reader: *std.Io.Reader) !u64 {
        var head: std.ArrayList(u8) = .empty;
        defer head.deinit(self.alloc);
        while (!std.mem.endsWith(u8, head.items, "\r\n\r\n")) {
            if (head.items.len > 64 * 1024) return error.LabRequestHeadTooLarge;
            try head.append(self.alloc, try reader.takeByte());
        }
        const owned_head = try head.toOwnedSlice(self.alloc);
        errdefer self.alloc.free(owned_head);
        const length = std.fmt.parseUnsigned(usize, headerOf(owned_head, "content-length") orelse "0", 10) catch return error.LabBadContentLength;
        const body = try self.alloc.alloc(u8, length);
        errdefer self.alloc.free(body);
        try reader.readSliceAll(body);
        const input = inputOf(body) orelse return error.LabRequestWithoutInput;
        if (input == 0 or input > max_inputs) return error.LabRequestWithoutInput;
        const board = self.board;
        board.mutex.lockUncancelable(self.io);
        defer board.mutex.unlock(self.io);
        if (board.request_count == max_requests) return error.LabTooManyRequests;
        board.requests[board.request_count] = .{ .input = input, .head = owned_head, .body = body };
        board.request_count += 1;
        board.changed.broadcast(self.io);
        return input;
    }
};

const Start = struct { route: Route, token: u32, ready: bool, paused: bool };

const Input = struct {
    attempt: enum { idle, running, ended } = .idle,
    start: ?Start = null,
    refused: bool = false,
    settled: []const u8 = "none",
    reason: []const u8 = "none",
    events: u32 = 0,
};

const Entry = struct { model: []const u8, effort: []const u8 };

const Lab = struct {
    alloc: Allocator,
    io: std.Io,
    table: std.ArrayList(model_catalog.ModelCatalogEntry),
    n: usize = 0,
    board: Board,
    server: ?Server = null,
    base_url: []u8 = &.{},
    environ: std.process.Environ.Map,
    attempts: ?*talker.Attempts = null,
    settings: fast_talker.Settings = .{},
    entry: Entry = undefined,
    route: Route = .key,
    token: [2]u32 = .{ 1, 1 },
    signins: [2]u32 = .{ 0, 0 },
    ready: [2]bool = .{ false, false },
    inputs: [max_inputs + 1]Input = @splat(.{}),
    secrets: [max_inputs + 1][32]u8 = undefined,

    fn reset(self: *Lab, n: usize, entry: Entry) !void {
        self.stop();
        self.board = .{ .io = self.io };
        self.server = @as(Server, undefined);
        try self.server.?.start(self.alloc, self.io, &self.board);
        self.base_url = try self.alloc.print("http://{f}", .{self.server.?.listener.socket.address});
        try self.environ.put(google_gemini.base_url_env, self.base_url);
        io_mod.setEnvironMap(&self.environ);
        google_plan_pause.clear();
        self.n = n;
        self.entry = entry;
        self.route = .key;
        self.token = .{ 1, 1 };
        self.signins = .{ 0, 0 };
        self.ready = .{ false, false };
        self.inputs = @splat(.{});
        self.settings = try settingsOf(self.alloc, entry);
        self.attempts = try talker.Attempts.create(self.alloc, self.io, self.board.sink());
    }

    fn stop(self: *Lab) void {
        const attempts = self.attempts orelse return;
        attempts.destroy();
        self.attempts = null;
        self.server.?.stop();
        self.server = null;
        self.board.deinit(self.alloc);
        self.alloc.free(self.base_url);
        self.settings.deinit(self.alloc);
    }

    /// The active sign-in of `route`, kept in the input's own buffer, which
    /// outlives the call.
    fn credential(self: *Lab, route: Route, input: u64) !types.CredentialLease {
        var writer: std.Io.Writer = .fixed(&self.secrets[input]);
        writer.print("{s}-{d}", .{ if (route == .key) "key" else "token", self.token[@backingInt(route)] }) catch return fail("sign-in too long", .{});
        return .{ .direct = .{
            .secret_bytes = writer.buffered(),
            .source = if (route == .key) .gemini_api_key else .google_subscription,
        } };
    }

    fn ask(self: *Lab, input: u64) !void {
        const route = self.route;
        const index = @backingInt(route);
        const held = &self.inputs[input];
        held.start = .{ .route = route, .token = self.token[index], .ready = self.ready[index], .paused = google_plan_pause.current().paused };
        const connection: talker.Connection = .{
            .provider = providers.native.google.agent_stream.?,
            .provider_id = .google,
            .credential = try self.credential(route, input),
            .session_id = "session-1",
        };
        const catalog: talker.Catalog = .{
            .entries = if (self.ready[index]) self.table.items else null,
            .authoritative = providers.native.google.capabilities.authoritative_model_catalog,
        };
        const route_value = talker.routeFor(&self.settings, connection, mainModel(), catalog);
        const immediate = try self.attempts.?.start(.{
            .turn = 1,
            .input = input,
            .attempt = input,
            .revision = 0,
            .text = "Did the connection test pass?",
            .connection = connection,
            .route = route_value,
        });
        const refusal = immediate orelse self.board.sentOrReported(input);
        if (refusal) |report_value| {
            var report = report_value;
            defer report.deinit(self.alloc);
            if (!std.meta.eql(report.outcome, talker.Outcome{ .failed = .unavailable })) return fail("ask {d}: ended at once with {t}", .{ input, report.outcome });
            held.attempt = .ended;
            held.refused = true;
            held.reason = "unavailable";
            held.events += 1;
            return;
        }
        held.attempt = .running;
    }

    fn settle(self: *Lab, input: u64, kind: []const u8) !void {
        const held = &self.inputs[input];
        // Code that left the model's path, such as a planted defect, ends the
        // walk here instead of waiting for a report that cannot come.
        if (held.attempt != .running) return fail("settle {d}: no attempt runs", .{input});
        const response, const name = responseOf(kind) orelse return fail("unknown settle kind {s}", .{kind});
        held.settled = name;
        self.board.answer(input, response);
        var report = self.board.takeReport(input);
        defer report.deinit(self.alloc);
        held.attempt = .ended;
        held.reason = switch (report.outcome) {
            .cancelled => return fail("settle {d}: cancelled", .{input}),
            .reply => |value| switch (value.intent) {
                .status => "status",
                .clarify => "clarify",
                .redirect => "redirect",
            },
            .failed => |reason| switch (reason) {
                .malformed => "malformed",
                .unavailable => "unavailable",
                else => |other| return fail("settle {d}: failed {t}", .{ input, other }),
            },
        };
        if (report.event(200 + input) != null) held.events += 1;
    }

    fn dump(self: *Lab, w: *std.Io.Writer) !void {
        try w.print("{{\"route\":\"{t}\",\"token\":{{\"key\":{d},\"plan\":{d}}},\"signins\":{{\"key\":{d},\"plan\":{d}}},", .{
            self.route, self.token[0], self.token[1], self.signins[0], self.signins[1],
        });
        try w.print("\"catalog\":{{\"key\":\"{s}\",\"plan\":\"{s}\"}},\"paused\":{},", .{ readyName(self.ready[0]), readyName(self.ready[1]), google_plan_pause.current().paused });
        try w.print("\"settings\":{{\"model\":\"{s}\",\"effort\":\"{s}\"}},\"inputs\":[", .{ self.entry.model, self.entry.effort });
        for (1..self.n + 1) |input| {
            const held = self.inputs[input];
            if (input > 1) try w.writeByte(',');
            try w.print("{{\"attempt\":\"{t}\",\"refused\":{},\"settled\":\"{s}\",\"reason\":\"{s}\",\"events\":{d},\"start\":", .{
                held.attempt, held.refused, held.settled, held.reason, held.events,
            });
            if (held.start) |start| {
                try w.print("{{\"route\":\"{t}\",\"token\":{d},\"catalog\":\"{s}\",\"paused\":{}}}", .{ start.route, start.token, readyName(start.ready), start.paused });
            } else try w.writeAll("null");
            try self.writeSent(w, input);
            try w.writeByte('}');
        }
        try w.writeAll("]}\n");
    }

    /// What input `input`'s request carried, read back from the request the
    /// server got: where it went, whose sign-in, the model, and the level.
    fn writeSent(self: *Lab, w: *std.Io.Writer, input: u64) !void {
        self.board.mutex.lockUncancelable(self.io);
        defer self.board.mutex.unlock(self.io);
        var wires: usize = 0;
        var first: ?Request = null;
        for (self.board.requests[0..self.board.request_count]) |request| {
            if (request.input != input) continue;
            wires += 1;
            if (first == null) first = request;
        }
        try w.writeAll(",\"sent\":");
        if (first) |request| {
            const dest = if (std.mem.startsWith(u8, request.head, "POST /v1beta/interactions:createPerUserQuota ")) "plan" else if (std.mem.startsWith(u8, request.head, "POST /v1beta/interactions ")) "key" else "other";
            const secret = headerOf(request.head, "x-goog-api-key") orelse headerOf(request.head, "authorization") orelse "";
            var arena_state = std.heap.ArenaAllocator.init(self.alloc);
            defer arena_state.deinit();
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), request.body, .{}) catch return fail("input {d}: the body is no JSON", .{input});
            const model = parsed.object.get("model") orelse return fail("input {d}: no model", .{input});
            const level = if (parsed.object.get("generation_config")) |config| config.object.get("thinking_level") else null;
            try w.print("{{\"dest\":\"{s}\",\"token\":{d},\"model\":\"{s}\",\"effort\":\"{s}\"}}", .{
                dest, tokenOf(secret), modelName(model.string), if (level) |value| value.string else "omit",
            });
        } else try w.writeAll("null");
        try w.print(",\"wires\":{d}", .{wires});
    }
};

/// The HTTP response for a settle kind, and the model's name for it.
fn responseOf(kind: []const u8) ?struct { []const u8, []const u8 } {
    const created = "event: interaction.created\ndata: {\"event_type\":\"interaction.created\",\"interaction\":{\"id\":\"\",\"status\":\"in_progress\",\"object\":\"interaction\"}}\n\n";
    const done = "event: done\ndata: [DONE]\n\n";
    const text_reply = struct {
        fn of(comptime json_text: []const u8) []const u8 {
            return created ++
                "event: step.start\ndata: {\"event_type\":\"step.start\",\"index\":0,\"step\":{\"type\":\"model_output\"}}\n\n" ++
                "event: step.delta\ndata: {\"event_type\":\"step.delta\",\"index\":0,\"delta\":{\"type\":\"text\",\"text\":" ++ json_text ++ "}}\n\n" ++
                "event: step.stop\ndata: {\"event_type\":\"step.stop\",\"index\":0}\n\n" ++
                "event: interaction.completed\ndata: {\"event_type\":\"interaction.completed\",\"interaction\":{\"id\":\"\",\"status\":\"completed\",\"usage\":{\"total_input_tokens\":120,\"total_output_tokens\":18}}}\n\n" ++ done;
        }
    };
    const question = created ++
        "event: step.start\ndata: {\"event_type\":\"step.start\",\"index\":0,\"step\":{\"type\":\"function_call\",\"id\":\"call_1\",\"name\":\"ask_user_question\",\"arguments\":" ++ talker.fixtures.question_args ++ "}}\n\n" ++
        "event: step.stop\ndata: {\"event_type\":\"step.stop\",\"index\":0}\n\n" ++
        "event: interaction.completed\ndata: {\"event_type\":\"interaction.completed\",\"interaction\":{\"id\":\"\",\"status\":\"requires_action\",\"usage\":{\"total_input_tokens\":120,\"total_output_tokens\":18}}}\n\n" ++ done;
    const table = [_]struct { []const u8, []const u8 }{
        .{ "status", ok(text_reply.of("\"{\\\"intent\\\":\\\"status\\\",\\\"reply\\\":\\\"It's still running.\\\"}\"")) },
        .{ "clarify", ok(question) },
        .{ "malformed", ok(text_reply.of("\"Sure, I'll switch to Postgres.\"")) },
        .{ "unavailable", refused("503 Service Unavailable", "{\"error\":{\"code\":503,\"message\":\"The model is overloaded.\",\"status\":\"UNAVAILABLE\"}}") },
        .{ "expired", refused("401 Unauthorized", "{\"error\":{\"code\":401,\"message\":\"Request had invalid authentication credentials.\",\"status\":\"UNAUTHENTICATED\"}}") },
        .{ "quota", refused("429 Too Many Requests", "{\"error\":{\"code\":\"too_many_requests\",\"message\":\"You have reached your monthly allowance.\"}}") },
    };
    inline for (table) |row| if (std.mem.eql(u8, row[0], kind)) return .{ row[1], row[0] };
    return null;
}

fn ok(comptime events: []const u8) []const u8 {
    return std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{events.len}) ++ events;
}

fn refused(comptime status: []const u8, comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint("HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ status, body.len }) ++ body;
}

fn headerOf(head: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], name)) return std.mem.trim(u8, line[colon + 1 ..], " \t");
    }
    return null;
}

/// The input a Talker request's message names; the message is JSON text
/// inside the body's own JSON.
fn inputOf(body: []const u8) ?u64 {
    const key = "{\\\"input\\\":";
    const start = (std.mem.find(u8, body, key) orelse return null) + key.len;
    var end = start;
    while (end < body.len and std.ascii.isDigit(body[end])) end += 1;
    return std.fmt.parseInt(u64, body[start..end], 10) catch null;
}

fn readyName(ready: bool) []const u8 {
    return if (ready) "ready" else "unread";
}

fn mainModel() []const u8 {
    return "gemini-4-hydrogen";
}

const model_ids = [_][2][]const u8{ .{ "main", "gemini-4-hydrogen" }, .{ "helium", "gemini-helium" }, .{ "lite", "gemini-3.5-flash-lite" }, .{ "flash", "gemini-3.8-flash" } };

/// The model's name for a model id the lab sends.
fn modelName(id: []const u8) []const u8 {
    for (model_ids) |row| if (std.mem.eql(u8, row[1], id)) return row[0];
    return "other";
}

fn modelId(name: []const u8) ![]const u8 {
    for (model_ids) |row| if (std.mem.eql(u8, row[0], name)) return row[1];
    return fail("unknown model {s}", .{name});
}

/// The sign-in number in `key-<n>` or `Bearer token-<n>`.
fn tokenOf(secret: []const u8) u32 {
    const dash = std.mem.findScalarLast(u8, secret, '-') orelse return 0;
    return std.fmt.parseInt(u32, secret[dash + 1 ..], 10) catch 0;
}

/// The profile's `fast_talker` value with the Google entry and an AI
/// Gateway entry beside it, read by the real parser.
fn settingsOf(alloc: Allocator, entry: Entry) !fast_talker.Settings {
    var text: std.Io.Writer.Allocating = .init(alloc);
    defer text.deinit();
    const w = &text.writer;
    try w.writeAll("{\"gateway\":{\"model\":\"gemini-3.8-flash\",\"effort\":\"high\"},\"google\":{");
    var fields: usize = 0;
    if (!std.mem.eql(u8, entry.model, "main")) {
        try w.print("\"model\":\"{s}\"", .{try modelId(entry.model)});
        fields += 1;
    }
    if (!std.mem.eql(u8, entry.effort, "lowest")) {
        if (fields > 0) try w.writeByte(',');
        try w.print("\"effort\":\"{s}\"", .{entry.effort});
    }
    try w.writeAll("}}");
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, text.written(), .{});
    defer parsed.deinit();
    return fast_talker.parse(alloc, parsed.value);
}

fn routeOf(word: []const u8) !Route {
    return std.meta.stringToEnum(Route, word) orelse fail("unknown route {s}", .{word});
}

fn fail(comptime fmt: []const u8, args: anytype) error{LabFailed} {
    std.debug.print("lab: " ++ fmt ++ "\n", args);
    return error.LabFailed;
}

pub fn main(init: std.process.Init) !void {
    // fx's own Io, with its TCP connect, which the adapter's requests use.
    io_mod.setIo(init.io);
    const io = io_mod.getIo();
    const alloc = std.heap.smp_allocator;
    const table_provider = providers.native.google.model_catalog.?;
    var lab: Lab = .{
        .alloc = alloc,
        .io = io,
        // Google's table: the plan's catalog, and an API key's whose live
        // list failed. What it lists never changes a Google level.
        .table = switch (try table_provider.fetch_fn(null, alloc, .{ .endpoint = "" })) {
            .catalog => |catalog| catalog,
            .failure => return fail("the table was refused", .{}),
        },
        .board = .{ .io = io },
        .environ = std.process.Environ.Map.init(alloc),
    };
    defer lab.stop();

    var in_buf: [4096]u8 = undefined;
    var stdin = std.Io.File.stdin().reader(io, &in_buf);
    var out_buf: [64 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);
    const out = &stdout.interface;
    // A step that fails still leaves the states before it for the driver,
    // which compares them first and names the first one that differs.
    run(&lab, &stdin.interface, out) catch |err| {
        try out.flush();
        return err;
    };
    try out.flush();
}

fn run(lab: *Lab, in: *std.Io.Reader, out: *std.Io.Writer) !void {
    while (in.takeDelimiterExclusive('\n')) |line| {
        in.toss(1);
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const command = words.next() orelse continue;
        if (std.mem.eql(u8, command, "reset")) {
            const n = try std.fmt.parseInt(usize, words.next().?, 10);
            const entry: Entry = .{ .model = words.next().?, .effort = words.next().? };
            // The words live in the read buffer, which the next line reuses.
            try lab.reset(n, try keep(entry));
        } else if (std.mem.eql(u8, command, "ask")) {
            try lab.ask(try std.fmt.parseInt(u64, words.next().?, 10));
        } else if (std.mem.eql(u8, command, "settle")) {
            const input = try std.fmt.parseInt(u64, words.next().?, 10);
            try lab.settle(input, words.next().?);
        } else if (std.mem.eql(u8, command, "signin")) {
            const route = @backingInt(try routeOf(words.next().?));
            lab.token[route] += 1;
            lab.signins[route] += 1;
        } else if (std.mem.eql(u8, command, "switch")) {
            lab.route = if (lab.route == .key) .plan else .key;
        } else if (std.mem.eql(u8, command, "arrive")) {
            lab.ready[@backingInt(try routeOf(words.next().?))] = true;
        } else if (std.mem.eql(u8, command, "dump")) {
            try lab.dump(out);
        } else return fail("unknown command {s}", .{command});
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => return err,
    }
}

/// The static name for a model or effort word.
fn keep(entry: Entry) !Entry {
    const words = [_][]const u8{ "main", "helium", "lite", "flash", "lowest", "minimal", "low", "high", "auto" };
    var kept: Entry = undefined;
    inline for (.{ "model", "effort" }) |field| {
        @field(kept, field) = for (words) |word| {
            if (std.mem.eql(u8, word, @field(entry, field))) break word;
        } else return fail("unknown entry word {s}", .{@field(entry, field)});
    }
    return kept;
}
