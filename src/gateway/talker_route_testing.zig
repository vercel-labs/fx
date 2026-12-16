//! The harness the Fast Talker tests of the Codex, Grok, and Google routes
//! share:
//! real attempts (`src/core/talker/talker.zig`) sent on the route's real
//! transport to a loopback `responses_test_server.Server`, with AI Gateway's
//! chat URL on a trap server that must get no request, and a main agent
//! request on the same route that runs beside them.

const std = @import("std");
const types = @import("../core/shared/types.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");
const model_catalog = @import("../core/gateway/model_catalog.zig");
const model_provider = @import("../core/config/model_provider.zig");
const fast_talker = @import("../core/config/fast_talker.zig");
const talker = @import("../core/talker/talker.zig");
const raw_answer_testing = @import("raw_answer_testing.zig");
const test_server = @import("responses_test_server.zig");

const Allocator = std.mem.Allocator;

pub const Reply = test_server.Reply;
pub const Request = test_server.Request;
pub const textEvents = test_server.textEvents;

/// The replies the tests send, as Responses event streams.
pub const replies = struct {
    pub const status = textEvents("{\"intent\":\"status\",\"reply\":\"It's still running.\"}");
    pub const main = textEvents("The database tests passed.");
};

pub const Route = struct {
    provider: stream_provider.Provider,
    provider_id: model_provider.ProviderId,
    /// The variable that points the route at a loopback server.
    endpoint_env: []const u8,
    /// What that variable names on the server: the endpoint itself, or the
    /// base the adapter adds its own path to.
    endpoint_path: []const u8 = "/responses",
    /// The catalog's entries, or null while it has not answered.
    catalog: ?[]const model_catalog.ModelCatalogEntry,
    authoritative: bool,
    /// The main agent's model.
    main_model: []const u8,
};

/// A sign-in on the route. Borrowed.
pub fn signIn(source: types.CredentialSource, token: []const u8, account: []const u8) types.CredentialLease {
    return .{ .direct = .{ .secret_bytes = token, .source = source, .account_id = account } };
}

pub const session_id = "session-1";

pub const Harness = struct {
    alloc: Allocator,
    io: std.Io,
    route: Route,
    server: *test_server.Server,
    trap: *test_server.Server,
    urls: [2][]u8,
    env: *raw_answer_testing.Env,
    collector: Collector,
    attempts: *talker.Attempts,

    /// Points the route at a server that answers its requests with
    /// `answers`, in the order they come. The caller frees the result with
    /// `stop`.
    pub fn start(alloc: Allocator, io: std.Io, route: Route, answers: []const Reply) !*Harness {
        const self = try alloc.create(Harness);
        errdefer alloc.destroy(self);
        const server = try test_server.Server.start(alloc, io, answers);
        errdefer server.stop();
        const trap = try test_server.Server.start(alloc, io, &.{.silent});
        errdefer trap.stop();
        const url = try server.url(alloc, route.endpoint_path);
        errdefer alloc.free(url);
        const trap_url = try trap.url(alloc, "/v1/chat/completions");
        errdefer alloc.free(trap_url);
        const env = try raw_answer_testing.Env.install(alloc, &.{
            .{ route.endpoint_env, url },
            .{ "FX_TEST_GATEWAY_CHAT_URL", trap_url },
        });
        errdefer env.deinit();
        self.* = .{
            .alloc = alloc,
            .io = io,
            .route = route,
            .server = server,
            .trap = trap,
            .urls = .{ url, trap_url },
            .env = env,
            .collector = .{ .io = io },
            .attempts = undefined,
        };
        self.attempts = try talker.Attempts.create(alloc, io, self.collector.sink());
        return self;
    }

    pub fn stop(self: *Harness) void {
        self.attempts.destroy();
        self.collector.deinit(self.alloc);
        self.server.stop();
        self.trap.stop();
        self.env.deinit();
        for (self.urls) |url| self.alloc.free(url);
        self.alloc.destroy(self);
    }

    /// The route a steer with `settings` takes on `connection`.
    fn routeOf(self: *Harness, settings: *const fast_talker.Settings, connection: talker.Connection) fast_talker.Route {
        return talker.routeFor(settings, connection, self.route.main_model, .{
            .entries = self.route.catalog,
            .authoritative = self.route.authoritative,
        });
    }

    /// Starts input `input`'s attempt on `credential`, with the route the
    /// profile's `fast_talker` value `settings_json` resolves. Fails when the
    /// attempt ends before it sends.
    pub fn ask(self: *Harness, input: u64, settings_json: []const u8, credential: types.CredentialLease) !void {
        var immediate = (try self.startAsk(input, settings_json, credential)) orelse return;
        immediate.deinit(self.alloc);
        return error.TestAttemptEndedAtOnce;
    }

    /// Fails unless input `input`'s route falls back: its attempt reports
    /// `unavailable` at once and sends nothing.
    pub fn expectFallback(self: *Harness, input: u64, settings_json: []const u8, credential: types.CredentialLease) !void {
        const sent = self.server.received().len;
        var immediate = (try self.startAsk(input, settings_json, credential)) orelse return error.TestAttemptStarted;
        defer immediate.deinit(self.alloc);
        try std.testing.expectEqual(talker.Outcome{ .failed = .unavailable }, immediate.outcome);
        try std.testing.expectEqual(sent, self.server.received().len);
    }

    fn startAsk(self: *Harness, input: u64, settings_json: []const u8, credential: types.CredentialLease) !?talker.Report {
        var settings = try parseSettings(self.alloc, settings_json);
        // The route borrows the settings; `start` copies what it keeps.
        defer settings.deinit(self.alloc);
        const connection: talker.Connection = .{
            .provider = self.route.provider,
            .provider_id = self.route.provider_id,
            .credential = credential,
            .session_id = session_id,
            // A strict AI Gateway list, which no other route may send.
            .provider_order = &.{"azure"},
            .provider_strict = true,
        };
        return self.attempts.start(.{
            .turn = 1,
            .input = input,
            .attempt = input,
            .revision = 0,
            .text = "Did the connection test pass?",
            .connection = connection,
            .route = self.routeOf(&settings, connection),
        });
    }

    /// Waits for input `input`'s report. The caller frees it with
    /// `Report.deinit` and `alloc`.
    pub fn report(self: *Harness, input: u64) talker.Report {
        return self.collector.waitFor(input);
    }

    /// Fails when any request reached AI Gateway.
    pub fn expectNoGatewayRequest(self: *Harness) !void {
        try std.testing.expectEqual(@as(usize, 0), self.trap.received().len);
    }

    /// Starts a main agent request on `credential` beside the attempts.
    pub fn startMain(self: *Harness, credential: types.CredentialLease) !MainStream {
        var main: MainStream = .{};
        main.future = try self.io.concurrent(runMain, .{ self.alloc, self.route, credential });
        return main;
    }
};

fn parseSettings(alloc: Allocator, text: []const u8) !fast_talker.Settings {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, text, .{});
    defer parsed.deinit();
    return fast_talker.parse(alloc, parsed.value);
}

/// The main agent's request, run as its own task.
pub const MainStream = struct {
    future: std.Io.Future(MainResult) = undefined,

    /// Waits for the main request's text. The caller frees it.
    pub fn finish(self: *MainStream, io: std.Io) ![]u8 {
        return self.future.await(io);
    }
};

const MainResult = anyerror![]u8;

fn runMain(alloc: Allocator, route: Route, credential: types.CredentialLease) MainResult {
    var delivery = stream_provider.DeliveryCertainty.init();
    var evidence: stream_provider.AttemptEvidence = .{};
    var cancelled = std.atomic.Value(bool).init(false);
    var events_context: u8 = 0;
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = "You are fx." }};
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = "Run bun test tests/db.test.ts." }};
    var result = try route.provider.stream(alloc, .{
        .credential = credential,
        .session_id = session_id,
        .model = route.main_model,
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
    defer result.deinit(alloc);
    return switch (result) {
        .completed => |completed| alloc.dupe(u8, completed.completion.content orelse ""),
        .failed => error.TestMainRequestFailed,
    };
}

fn ignoreEvent(_: *anyopaque, _: stream_provider.Event) void {}

fn admit(_: *anyopaque) anyerror!void {}

/// Takes the reports of the harness's attempts, and wakes the test on each.
const Collector = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    queue: [8]talker.Report = undefined,
    count: usize = 0,

    fn sink(self: *Collector) talker.Sink {
        return .{ .context = self, .report_fn = take };
    }

    fn take(context: *anyopaque, value: talker.Report) void {
        const self: *Collector = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.queue[self.count] = value;
        self.count += 1;
        self.changed.broadcast(self.io);
    }

    fn waitFor(self: *Collector, input: u64) talker.Report {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            for (self.queue[0..self.count], 0..) |queued, index| {
                if (queued.input != input) continue;
                self.queue[index] = self.queue[self.count - 1];
                self.count -= 1;
                return queued;
            }
            self.changed.waitUncancelable(self.io, &self.mutex);
        }
    }

    fn deinit(self: *Collector, alloc: Allocator) void {
        for (self.queue[0..self.count]) |*queued| queued.deinit(alloc);
    }
};

/// How many times `needle` occurs in `haystack`.
pub fn count(haystack: []const u8, needle: []const u8) usize {
    return std.mem.count(u8, haystack, needle);
}
