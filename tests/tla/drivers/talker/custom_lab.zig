//! The lab of tests/tla/drivers/talker/custom.ts: the real Fast Talker route
//! (src/core/talker/route.zig) and attempts (src/core/talker/talker.zig) on a
//! real custom connection (src/gateway/chat_completions.zig,
//! src/gateway/configured_transport.zig), which sends each request over
//! loopback HTTP to a server of the lab's own, driven one step of
//! tests/tla/talker/TalkerCustom.tla at a time.
//!
//! The driver copies this file to the root of a staged copy of src/, builds
//! it with `zig build talker-lab`, and runs it with a private home folder as
//! its one argument. It reads one command per line on standard input and
//! prints a state as one JSON line for each `dump`:
//!
//!   reset N M E F P  new attempts with inputs 1..N, the fast_talker.local
//!                    entry (model M, effort E) with an AI Gateway entry beside
//!                    it, and a connection `local` with fetch_models F (true or
//!                    false) and protocol P (chat, responses, or messages),
//!                    written to the home's settings.json and read as fx
//!                    reads it at launch
//!   ask I            input I asks on the connection
//!   settle I KIND    the server answers input I's request with KIND (status,
//!                    clarify, malformed, failed)
//!   edit             the settings file binds `local` to another base_url, or
//!                    back to the one fx launched with
//!   arrive           the connection's model catalog answers
//!   main             the main agent sends a request at its own effort, high
//!   dump             print the state in the model's terms
//!
//! A model is `main`, `unranked`, `plain`, or `other`; an effort is
//! `lowest`, a level, or `auto`. Every step finishes before the next one
//! starts, on signals.

const std = @import("std");
const talker = @import("core/talker/talker.zig");
const types = @import("core/shared/types.zig");
const io_mod = @import("core/shared/io.zig");
const profile_paths = @import("core/shared/profile_paths.zig");
const model_catalog = @import("core/gateway/model_catalog.zig");
const model_provider = @import("core/config/model_provider.zig");
const configured_provider = @import("core/config/configured_provider.zig");
const fast_talker = @import("core/config/fast_talker.zig");
const stream_provider = @import("core/agent/stream_provider.zig");
const chat_completions = @import("gateway/chat_completions.zig");
const route_testing = @import("gateway/talker_route_testing.zig");

const Allocator = std.mem.Allocator;
const Protocol = route_testing.CustomProtocol;
const replies = route_testing.custom_replies;

const max_inputs = 2;
/// Connections one reset's server can take: each input's request, the main
/// agent's, and the model list's.
const max_requests = 8;
const key = "local-key";
const team = "team-a";

const LabError = error{ LabFailed, OutOfMemory };

/// One Talker request the server read, with the input its message names.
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
    /// Model list requests the server got.
    probes: u32 = 0,
    /// The body of the main agent's last request, owned.
    main_body: ?[]u8 = null,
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
        if (self.main_body) |body| alloc.free(body);
        self.* = .{ .io = self.io };
    }
};

/// The loopback server the connection sends to: the base_url fx launched
/// with, the one an edit names, and AI Gateway's chat URL all point here,
/// under their own paths. One task waits for each connection; `stop`
/// cancels every task and waits for each.
const Server = struct {
    alloc: Allocator,
    io: std.Io,
    board: *Board,
    protocol: Protocol,
    listener: std.Io.net.Server,
    group: std.Io.Group = .init,

    fn start(self: *Server, alloc: Allocator, io: std.Io, board: *Board, protocol: Protocol) !void {
        const address: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
        self.* = .{ .alloc = alloc, .io = io, .board = board, .protocol = protocol, .listener = try address.listen(io, .{ .reuse_address = true }) };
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
        // The board owns a kept request, so a cancel of the wait frees nothing.
        const response = switch (try self.keep(&reader.interface)) {
            .now => |response| response,
            .later => |input| try self.waitAnswer(input),
        };
        var write_buffer: [4096]u8 = undefined;
        var writer = stream.writer(io, &write_buffer);
        try writer.interface.writeAll(response);
        try writer.interface.flush();
    }

    /// When to answer a request: at once with this response, or once the
    /// step sets the answer for this input.
    const Answer = union(enum) { now: []const u8, later: u64 };

    /// Reads one request and keeps what the dump reports of it: a model
    /// list and a main request are answered at once, a Talker request once
    /// the step sets its answer.
    fn keep(self: *Server, reader: *std.Io.Reader) !Answer {
        var head: std.ArrayList(u8) = .empty;
        defer head.deinit(self.alloc);
        while (!std.mem.endsWith(u8, head.items, "\r\n\r\n")) {
            if (head.items.len > 64 * 1024) return error.LabRequestHeadTooLarge;
            try head.append(self.alloc, try reader.takeByte());
        }
        const board = self.board;
        if (std.mem.startsWith(u8, head.items, "GET ")) {
            board.mutex.lockUncancelable(self.io);
            defer board.mutex.unlock(self.io);
            board.probes += 1;
            return .{ .now = ok("application/json", model_list) };
        }
        const length = std.fmt.parseUnsigned(usize, headerOf(head.items, "content-length") orelse "0", 10) catch return error.LabBadContentLength;
        const body = try self.alloc.alloc(u8, length);
        errdefer self.alloc.free(body);
        try reader.readSliceAll(body);
        const input = inputOf(body) orelse 0;
        if (input > max_inputs) return error.LabRequestWithoutInput;
        if (input == 0) {
            board.mutex.lockUncancelable(self.io);
            defer board.mutex.unlock(self.io);
            if (board.main_body) |earlier| self.alloc.free(earlier);
            board.main_body = body;
            return .{ .now = mainReply(self.protocol) };
        }
        const owned_head = try head.toOwnedSlice(self.alloc);
        errdefer self.alloc.free(owned_head);
        {
            board.mutex.lockUncancelable(self.io);
            defer board.mutex.unlock(self.io);
            if (board.request_count == max_requests) return error.LabTooManyRequests;
            board.requests[board.request_count] = .{ .input = input, .head = owned_head, .body = body };
            board.request_count += 1;
            board.changed.broadcast(self.io);
        }
        return .{ .later = input };
    }

    fn waitAnswer(self: *Server, input: u64) ![]const u8 {
        const board = self.board;
        try board.mutex.lock(self.io);
        defer board.mutex.unlock(self.io);
        while (board.answers[input] == null) try board.changed.wait(self.io, &board.mutex);
        return board.answers[input].?;
    }
};

const model_list = "{\"object\":\"list\",\"data\":[{\"id\":\"main\",\"object\":\"model\"},{\"id\":\"other\",\"object\":\"model\"}]}";

const Start = struct { b1: bool, ready: bool };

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
    home: []const u8,
    n: usize = 0,
    board: Board,
    server: ?Server = null,
    environ: std.process.Environ.Map,
    attempts: ?*talker.Attempts = null,
    settings: fast_talker.Settings = .{},
    entry: Entry = undefined,
    fetch: bool = false,
    protocol: Protocol = .chat,
    /// The connections fx read at launch, which every request goes through.
    registry: configured_provider.Registry = .{},
    provider_id: model_provider.ProviderId = .gateway,
    /// The settings file binds `local` to the base_url fx launched with.
    disk_b1: bool = true,
    catalog: ?std.ArrayList(model_catalog.ModelCatalogEntry) = null,
    main_sent: []const u8 = "none",
    inputs: [max_inputs + 1]Input = @splat(.{}),

    fn reset(self: *Lab, n: usize, entry: Entry, fetch: bool, protocol: Protocol) !void {
        self.stop();
        self.board = .{ .io = self.io };
        self.server = @as(Server, undefined);
        try self.server.?.start(self.alloc, self.io, &self.board, protocol);
        const port = self.server.?.listener.socket.address.getPort();
        self.n = n;
        self.entry = entry;
        self.fetch = fetch;
        self.protocol = protocol;
        self.disk_b1 = true;
        self.main_sent = "none";
        self.inputs = @splat(.{});
        try self.environ.put("HOME", self.home);
        try self.environ.put("LOCAL_KEY", key);
        try self.environ.put("LOCAL_TEAM", team);
        const gateway_url = try self.alloc.print("http://127.0.0.1:{d}/gateway/v1/chat/completions", .{port});
        defer self.alloc.free(gateway_url);
        try self.environ.put("FX_TEST_GATEWAY_CHAT_URL", gateway_url);
        io_mod.setEnvironMap(&self.environ);
        const providers = try providersJson(self.alloc, port, "v1", fetch, protocol);
        defer self.alloc.free(providers);
        try self.writeSettings(providers);
        self.registry = try configured_provider.Registry.parse_json(self.alloc, providers);
        self.provider_id = try model_provider.parse("local").?.bind(self.registry);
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
        self.settings.deinit(self.alloc);
        self.registry.deinit(self.alloc);
        if (self.catalog) |*entries| model_catalog.freeModelCatalog(self.alloc, entries);
        self.catalog = null;
    }

    /// Writes `providers` to the home's settings.json, as a person does.
    fn writeSettings(self: *Lab, providers: []const u8) !void {
        const path = try profile_paths.settingsPath(self.alloc, self.home);
        defer self.alloc.free(path);
        if (std.Io.Dir.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(self.io, dir);
        const text = try self.alloc.print("{{\"providers\":{s}}}", .{providers});
        defer self.alloc.free(text);
        var file = try std.Io.Dir.createFileAbsolute(self.io, path, .{ .truncate = true });
        defer file.close(self.io);
        try file.writeStreamingAll(self.io, text);
    }

    fn definition(self: *Lab) *const configured_provider.Definition {
        return self.registry.get("local").?;
    }

    fn provider(self: *Lab) stream_provider.Provider {
        var stream = chat_completions.bundle(self.definition()).agent_stream.?;
        stream.trace_name = "local";
        return stream;
    }

    fn credential() types.CredentialLease {
        return .{ .direct = .{ .secret_bytes = key, .source = .configured } };
    }

    fn edit(self: *Lab) !void {
        self.disk_b1 = !self.disk_b1;
        const port = self.server.?.listener.socket.address.getPort();
        const providers = try providersJson(self.alloc, port, if (self.disk_b1) "v1" else "v2", self.fetch, self.protocol);
        defer self.alloc.free(providers);
        try self.writeSettings(providers);
    }

    /// The connection's catalog, as fx fetches it: the declared models,
    /// and the server's list when fetch_models is on.
    fn arrive(self: *Lab) !void {
        const catalog_provider = chat_completions.bundle(self.definition()).model_catalog.?;
        self.catalog = switch (try catalog_provider.fetch(self.alloc, .{ .endpoint = "" })) {
            .catalog => |entries| entries,
            .failure => return fail("the catalog was refused", .{}),
        };
    }

    fn ask(self: *Lab, input: u64) !void {
        const held = &self.inputs[input];
        held.start = .{ .b1 = self.disk_b1, .ready = self.catalog != null };
        const connection: talker.Connection = .{
            .provider = self.provider(),
            .provider_id = self.provider_id,
            .credential = credential(),
            .session_id = "session-1",
        };
        const catalog: talker.Catalog = .{ .entries = if (self.catalog) |entries| entries.items else null };
        const route = talker.routeFor(&self.settings, connection, "main", catalog);
        const immediate = try self.attempts.?.start(.{
            .turn = 1,
            .input = input,
            .attempt = input,
            .revision = 0,
            .text = "Did the connection test pass?",
            .connection = connection,
            .route = route,
        });
        const refusal = immediate orelse self.board.sentOrReported(input);
        if (refusal) |report_value| {
            var report = report_value;
            defer report.deinit(self.alloc);
            if (!std.meta.eql(report.outcome, talker.Outcome{ .failed = .unavailable })) return fail("ask {d}: ended at once with {t}", .{ input, report.outcome });
            held.attempt = .ended;
            held.refused = true;
            held.reason = "unavailable";
            if (report.event(200 + input) != null) held.events += 1;
            return;
        }
        held.attempt = .running;
    }

    fn settle(self: *Lab, input: u64, kind: []const u8) !void {
        const held = &self.inputs[input];
        // Code that left the model's path, such as a planted defect, ends the
        // walk here instead of waiting for a report that cannot come.
        if (held.attempt != .running) return fail("settle {d}: no attempt runs", .{input});
        const response, const name = responseOf(self.protocol, kind) orelse return fail("unknown settle kind {s}", .{kind});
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

    /// The main agent's request at its own effort, on the same connection.
    fn main(self: *Lab) !void {
        var cancelled = std.atomic.Value(bool).init(false);
        var delivery = stream_provider.DeliveryCertainty.init();
        var evidence: stream_provider.AttemptEvidence = .{};
        var events_context: u8 = 0;
        const instructions = [_]types.ChatMessage{.{ .role = .system, .content = "You are fx." }};
        const messages = [_]types.ChatMessage{.{ .role = .user, .content = "Run bun test tests/db.test.ts." }};
        var result = try self.provider().stream(self.alloc, .{
            .credential = credential(),
            .session_id = "session-1",
            .model = "main",
            .retry_count = 1,
            .instructions = &instructions,
            .messages = &messages,
            .tool_choice = .auto,
            .provider_options = .{ .reasoning = types.ReasoningEffort.literal("high") },
            .trace_ctx = .{},
            .content_capture_limit = null,
            .delivery = &delivery,
            .attempt_evidence = &evidence,
            .events = .{ .context = &events_context, .emit_fn = ignoreEvent },
            .admission = .{ .context = &events_context, .admit_fn = admit },
            .cancel_flag = &cancelled,
        });
        defer result.deinit(self.alloc);
        if (result != .completed) return fail("the main request failed", .{});
        self.board.mutex.lockUncancelable(self.io);
        defer self.board.mutex.unlock(self.io);
        const body = self.board.main_body orelse return fail("the main request reached no server", .{});
        self.main_sent = try levelOf(self.alloc, body);
    }

    fn dump(self: *Lab, w: *std.Io.Writer) !void {
        self.board.mutex.lockUncancelable(self.io);
        const probes = self.board.probes;
        self.board.mutex.unlock(self.io);
        try w.print("{{\"disk\":\"{s}\",\"catalog\":\"{s}\",\"probes\":{d},", .{ bindingName(self.disk_b1), readyName(self.catalog != null), probes });
        try w.print("\"settings\":{{\"model\":\"{s}\",\"effort\":\"{s}\"}},\"fetch\":{},\"protocol\":\"{t}\",\"mainSent\":\"{s}\",\"inputs\":[", .{
            self.entry.model, self.entry.effort, self.fetch, self.protocol, self.main_sent,
        });
        for (1..self.n + 1) |input| {
            const held = self.inputs[input];
            if (input > 1) try w.writeByte(',');
            try w.print("{{\"attempt\":\"{t}\",\"refused\":{},\"settled\":\"{s}\",\"reason\":\"{s}\",\"events\":{d},\"start\":", .{
                held.attempt, held.refused, held.settled, held.reason, held.events,
            });
            if (held.start) |start| {
                try w.print("{{\"disk\":\"{s}\",\"catalog\":\"{s}\"}}", .{ bindingName(start.b1), readyName(start.ready) });
            } else try w.writeAll("null");
            try self.writeSent(w, input);
            try w.writeByte('}');
        }
        try w.writeAll("]}\n");
    }

    /// What input `input`'s request carried, read back from the request the
    /// server got: where it went, its credential, the model, and the level
    /// whose declared fields it sent.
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
            const target = targetOf(request.head);
            const dest, const path = for ([_][2][]const u8{ .{ "/v1", "b1" }, .{ "/v2", "b2" }, .{ "/gateway/v1", "gateway" } }) |row| {
                if (std.mem.startsWith(u8, target, row[0])) break .{ row[1], target[row[0].len..] };
            } else .{ "other", target };
            const kept = std.mem.eql(u8, headerOf(request.head, "authorization") orelse "", "Bearer " ++ key) and
                std.mem.eql(u8, headerOf(request.head, "x-team") orelse "", team);
            var arena_state = std.heap.ArenaAllocator.init(self.alloc);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, request.body, .{}) catch return fail("input {d}: the body is no JSON", .{input});
            const model = parsed.object.get("model") orelse return fail("input {d}: no model", .{input});
            try w.print("{{\"dest\":\"{s}\",\"path\":\"{s}\",\"auth\":\"{s}\",\"model\":\"{s}\",\"effort\":\"{s}\"}}", .{
                dest, path, if (kept) "kept" else "dropped", model.string, try levelOf(arena, request.body),
            });
        } else try w.writeAll("null");
        try w.print(",\"wires\":{d}", .{wires});
    }
};

/// The connection's settings at base_url path `version`: a key and an extra
/// header from the environment, and the effort levels each model declares,
/// each sending its own `x_level` field. `main` names high before low, so
/// the order of the settings never gives the lowest level. The caller owns
/// the result.
fn providersJson(alloc: Allocator, port: u16, version: []const u8, fetch: bool, protocol: Protocol) ![]u8 {
    const protocol_name = switch (protocol) {
        .chat => "openai-chat-completions",
        .responses => "openai-responses",
        .messages => "anthropic-messages",
    };
    return alloc.print(
        \\{{"local":{{"protocol":"{s}","base_url":"http://127.0.0.1:{d}/{s}","auth":{{"type":"bearer","env":"LOCAL_KEY"}},"headers":{{"x-team":{{"env":"LOCAL_TEAM"}}}},"fetch_models":{},"model_metadata":{{"main":{{"reasoning_efforts":{{"high":{{"x_level":"high"}},"low":{{"x_level":"low"}}}}}},"unranked":{{"reasoning_efforts":{{"fast":{{"x_level":"fast"}},"deep":{{"x_level":"deep"}}}}}},"plain":{{"reasoning_efforts":{{}}}}}}}}}}
    , .{ protocol_name, port, version, fetch });
}

/// The level whose declared fields a request body carries, or `omit`.
fn levelOf(alloc: Allocator, body: []const u8) ![]const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, alloc, body, .{}) catch return fail("a body is no JSON", .{});
    const level = parsed.object.get("x_level") orelse return "omit";
    for ([_][]const u8{ "low", "high", "fast", "deep", "xhigh" }) |name| {
        if (std.mem.eql(u8, name, level.string)) return name;
    }
    return fail("unknown level {s}", .{level.string});
}

/// The HTTP response for a settle kind in `protocol`, and the model's name
/// for it.
fn responseOf(protocol: Protocol, kind: []const u8) ?struct { []const u8, []const u8 } {
    inline for (comptime std.enums.values(Protocol)) |shape| if (shape == protocol) {
        const table = [_]struct { []const u8, []const u8 }{
            .{ "status", ok("text/event-stream", replies.text(shape, replies.status_json)) },
            .{ "clarify", ok("text/event-stream", replies.call(shape, "ask_user_question", talker.fixtures.question_args)) },
            .{ "malformed", ok("text/event-stream", replies.text(shape, "Sure, I'll switch to Postgres.")) },
            .{ "failed", refused("404 Not Found", "{\"error\":{\"message\":\"model not found\",\"type\":\"not_found_error\"}}") },
        };
        inline for (table) |row| if (std.mem.eql(u8, row[0], kind)) return .{ row[1], row[0] };
        return null;
    };
    return null;
}

fn mainReply(protocol: Protocol) []const u8 {
    inline for (comptime std.enums.values(Protocol)) |shape| if (shape == protocol) {
        return ok("text/event-stream", replies.text(shape, "The database tests passed."));
    };
    unreachable;
}

fn ok(comptime kind: []const u8, comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ kind, body.len }) ++ body;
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

/// The request line's target, such as `/v1/chat/completions`.
fn targetOf(head: []const u8) []const u8 {
    const line_end = std.mem.find(u8, head, "\r\n") orelse head.len;
    var words = std.mem.tokenizeScalar(u8, head[0..line_end], ' ');
    _ = words.next();
    return words.next() orelse "";
}

/// The input a Talker request's message names; the message is JSON text
/// inside the body's own JSON.
fn inputOf(body: []const u8) ?u64 {
    const marker = "{\\\"input\\\":";
    const start = (std.mem.find(u8, body, marker) orelse return null) + marker.len;
    var end = start;
    while (end < body.len and std.ascii.isDigit(body[end])) end += 1;
    return std.fmt.parseInt(u64, body[start..end], 10) catch null;
}

fn bindingName(b1: bool) []const u8 {
    return if (b1) "b1" else "b2";
}

fn readyName(ready: bool) []const u8 {
    return if (ready) "ready" else "unread";
}

fn ignoreEvent(_: *anyopaque, _: stream_provider.Event) void {}

fn admit(_: *anyopaque) anyerror!void {}

/// The profile's `fast_talker` value with the `local` entry and an AI
/// Gateway entry beside it, read by the real parser. The main model is
/// `main`, so a `main` entry model leaves the model unset.
fn settingsOf(alloc: Allocator, entry: Entry) !fast_talker.Settings {
    var text: std.Io.Writer.Allocating = .init(alloc);
    defer text.deinit();
    const w = &text.writer;
    try w.writeAll("{\"gateway\":{\"model\":\"other\",\"effort\":\"high\"},\"local\":{");
    var fields: usize = 0;
    if (!std.mem.eql(u8, entry.model, "main")) {
        try w.print("\"model\":\"{s}\"", .{entry.model});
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

fn fail(comptime fmt: []const u8, args: anytype) error{LabFailed} {
    std.debug.print("lab: " ++ fmt ++ "\n", args);
    return error.LabFailed;
}

pub fn main(init: std.process.Init) !void {
    // fx's own Io, with its TCP connect, which the adapter's requests use.
    io_mod.setIo(init.io);
    const io = io_mod.getIo();
    const alloc = std.heap.smp_allocator;
    var args = try init.minimal.args.iterateAllocator(alloc);
    defer args.deinit();
    _ = args.next();
    const home = args.next() orelse return fail("usage: talker_lab <home folder>", .{});
    var lab: Lab = .{
        .alloc = alloc,
        .io = io,
        .home = home,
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
            const fetch = std.mem.eql(u8, words.next().?, "true");
            const protocol = std.meta.stringToEnum(Protocol, words.next().?) orelse return fail("unknown protocol", .{});
            // The words live in the read buffer, which the next line reuses.
            try lab.reset(n, try keep(entry), fetch, protocol);
        } else if (std.mem.eql(u8, command, "ask")) {
            try lab.ask(try std.fmt.parseInt(u64, words.next().?, 10));
        } else if (std.mem.eql(u8, command, "settle")) {
            const input = try std.fmt.parseInt(u64, words.next().?, 10);
            try lab.settle(input, words.next().?);
        } else if (std.mem.eql(u8, command, "edit")) {
            try lab.edit();
        } else if (std.mem.eql(u8, command, "arrive")) {
            try lab.arrive();
        } else if (std.mem.eql(u8, command, "main")) {
            try lab.main();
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
    const words = [_][]const u8{ "main", "unranked", "plain", "other", "lowest", "low", "high", "fast", "xhigh", "auto" };
    var kept: Entry = undefined;
    inline for (.{ "model", "effort" }) |field| {
        @field(kept, field) = for (words) |word| {
            if (std.mem.eql(u8, word, @field(entry, field))) break word;
        } else return fail("unknown entry word {s}", .{@field(entry, field)});
    }
    return kept;
}
