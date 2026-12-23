const std = @import("std");
const js_host_auth = @import("../auth/js_host_auth.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const diagnostics = @import("../workspace/diagnostics.zig");
const io_mod = @import("../shared/io.zig");
const durable_model = @import("../shared/durable_model.zig");
const types = @import("../shared/types.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const tool_result_errors = @import("tool_result_errors.zig");
const model_request_budget = @import("model_request_budget.zig");
const web_search_contract = @import("web_search_contract.zig");
const web_search_policy = @import("web_search_policy.zig");
const web_search_provider = @import("web_search_provider.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const test_builtin_tools = if (@import("builtin").is_test)
    @import("../../builtins/tools.zig")
else
    struct {};

const Allocator = std.mem.Allocator;

const ClockFn = *const fn (*anyopaque) i64;

var default_clock_context: u8 = 0;

pub const Clock = struct {
    ctx: *anyopaque = @ptrCast(&default_clock_context),
    now_fn: ClockFn = defaultNow,

    fn now(self: Clock) i64 {
        return self.now_fn(self.ctx);
    }
};

pub const Config = struct {
    provider: ?web_search_provider.Provider = null,
    clock: Clock = .{},
    policy: ?web_search_policy.WebSearchPolicy = null,
    api_key: []const u8 = "",
    credential_source: ?types.CredentialSource = null,
    gateway_team: ?[]const u8 = null,
    worker_model: []const u8 = "",
    gateway_retry_count: usize = 3,
    gateway_chat_url: []const u8 = "https://ai-gateway.vercel.sh/v4/ai/language-model",
};

pub const Inputs = web_search_provider.Inputs;

/// The largest value each configured text may hold. The key's bound is the one
/// that already caps the largest credential fx stores: the OAuth session
/// snapshot (`src/core/auth/js_host_auth.zig` `max_session_bytes`), which the
/// native auth file read shares (`src/core/auth/oauth_session.zig`
/// `max_auth_file_bytes`). A team slug, a model ID and a gateway URL are far
/// shorter. A value over its bound is refused, and the next search fails with
/// the reason (`src/tools/web/search.zig` `configuredValueMessage`).
pub const Caps = struct {
    pub const api_key = js_host_auth.max_session_bytes;
    pub const gateway_team: usize = 128;
    pub const worker_model: usize = durable_model.max_bytes;
    pub const gateway_chat_url: usize = 512;
};
const max_api_key_bytes = Caps.api_key;
const max_gateway_team_bytes = Caps.gateway_team;
const max_worker_model_bytes = Caps.worker_model;
const max_gateway_chat_url_bytes = Caps.gateway_chat_url;

/// The configured value a `configure` refused because it is over its cap.
pub const Rejected = enum {
    api_key,
    gateway_team,
    worker_model,
    gateway_chat_url,

    fn name(self: Rejected) []const u8 {
        return @tagName(self);
    }
};

/// A configured text the runtime owns. A caller's slice may be freed while
/// another thread snapshots it, so `configure` copies what it sends
/// (`src/core/tooling/web_search_runtime.zig` "web search keeps its own copy
/// of what it is configured with").
fn OwnedText(comptime capacity: usize) type {
    return struct {
        bytes: [capacity]u8 = @splat(0),
        len: usize = 0,

        fn slice(self: *const @This()) []const u8 {
            return self.bytes[0..self.len];
        }

        /// Copies `value`, or clears the buffer and returns which value was
        /// refused when it does not fit, so the runtime can fail the next
        /// search with a message instead of sending none. Zeroes the whole
        /// buffer either way, so no earlier secret stays behind a shorter
        /// value.
        fn set(self: *@This(), value: []const u8, which: Rejected) ?Rejected {
            if (value.len > capacity) {
                self.clear();
                debug_trace.logf("web_search", "configured {s} too long bytes={d} cleared", .{ which.name(), value.len });
                return which;
            }
            std.crypto.secureZero(u8, &self.bytes);
            @memcpy(self.bytes[0..value.len], value);
            self.len = value.len;
            return null;
        }

        fn clear(self: *@This()) void {
            std.crypto.secureZero(u8, &self.bytes);
            self.len = 0;
        }
    };
}

/// What one snapshot of the runtime's texts copies: the sign-in, the team, the
/// model and the URL. The caller frees it with `deinit`.
const OwnedInputs = struct {
    api_key: []u8,
    credential_source: ?types.CredentialSource = null,
    gateway_team: ?[]u8 = null,
    worker_model: []u8,
    gateway_retry_count: usize,
    gateway_chat_url: []u8,
    // The usage pointer and allocator borrow the parent session's lifetime.

    pub fn deinit(self: *OwnedInputs, alloc: Allocator) void {
        alloc.free(self.api_key);
        if (self.gateway_team) |team| alloc.free(team);
        alloc.free(self.worker_model);
        alloc.free(self.gateway_chat_url);
        self.* = undefined;
    }

    fn borrowed(self: *const OwnedInputs) Inputs {
        return .{
            .api_key = self.api_key,
            .credential_source = self.credential_source,
            .gateway_team = self.gateway_team,
            .worker_model = self.worker_model,
            .gateway_retry_count = self.gateway_retry_count,
            .gateway_chat_url = self.gateway_chat_url,
        };
    }
};

pub const ExecutionOutput = web_search_contract.ExecutionOutput;

pub const Runtime = struct {
    provider: ?web_search_provider.Provider,
    clock: Clock,
    policy: web_search_policy.WebSearchPolicy,
    credential_source: ?types.CredentialSource = null,
    gateway_retry_count: usize,
    config_mutex: std.Io.Mutex = .init,
    fallback_cancel_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    api_key_text: OwnedText(max_api_key_bytes) = .{},
    gateway_team_text: OwnedText(max_gateway_team_bytes) = .{},
    worker_model_text: OwnedText(max_worker_model_bytes) = .{},
    gateway_chat_url_text: OwnedText(max_gateway_chat_url_bytes) = .{},
    /// What the last `configure` refused, if any: a snapshot reports it as an
    /// error instead of handing the provider no sign-in or no model.
    rejected: ?Rejected = null,

    pub fn init(config: Config) Runtime {
        var runtime = Runtime{
            .provider = config.provider,
            .clock = config.clock,
            .policy = config.policy orelse if (config.provider) |provider| provider.policy else .{},
            .credential_source = config.credential_source,
            .gateway_retry_count = config.gateway_retry_count,
        };
        // No lock: nothing else can see the runtime before `init` returns.
        var rejected: ?Rejected = null;
        if (runtime.api_key_text.set(config.api_key, .api_key)) |which| rejected = which;
        if (config.gateway_team) |team| {
            if (runtime.gateway_team_text.set(team, .gateway_team)) |which| rejected = which;
        }
        if (runtime.worker_model_text.set(config.worker_model, .worker_model)) |which| rejected = which;
        if (runtime.gateway_chat_url_text.set(config.gateway_chat_url, .gateway_chat_url)) |which| rejected = which;
        runtime.rejected = rejected;
        return runtime;
    }

    /// Zeroes what it sent. Called when no other thread uses the runtime.
    pub fn deinit(self: *Runtime) void {
        self.api_key_text.clear();
        self.gateway_team_text.clear();
        self.worker_model_text.clear();
        self.gateway_chat_url_text.clear();
    }

    /// Copies what the requests that follow send, under the lock a snapshot
    /// takes.
    pub fn configure(self: *Runtime, inputs: Inputs) void {
        self.config_mutex.lockUncancelable(io_mod.getIo());
        defer self.config_mutex.unlock(io_mod.getIo());
        var rejected: ?Rejected = null;
        if (self.api_key_text.set(inputs.api_key, .api_key)) |which| rejected = which;
        self.credential_source = inputs.credential_source;
        if (inputs.gateway_team) |team| {
            if (self.gateway_team_text.set(team, .gateway_team)) |which| rejected = which;
        } else self.gateway_team_text.clear();
        if (self.worker_model_text.set(inputs.worker_model, .worker_model)) |which| rejected = which;
        self.gateway_retry_count = inputs.gateway_retry_count;
        if (self.gateway_chat_url_text.set(inputs.gateway_chat_url, .gateway_chat_url)) |which| rejected = which;
        self.rejected = rejected;
    }

    pub fn dispatchBackend(self: *Runtime) tool_dispatch.WebSearchBackend {
        return .{ .ctx = @ptrCast(self), .execute_fn = executeForDispatch };
    }

    pub fn execute(
        self: *Runtime,
        alloc: Allocator,
        request: web_search_contract.Request,
        cancel_flag: *std.atomic.Value(bool),
    ) !ExecutionOutput {
        return self.executeWithProgress(alloc, request, cancel_flag, .{}, null, null, 0);
    }

    pub fn executeWithProgress(
        self: *Runtime,
        alloc: Allocator,
        input: web_search_contract.Request,
        cancel_flag: *std.atomic.Value(bool),
        gateway_routing: model_capabilities.GatewayRouting,
        on_progress: ?web_search_contract.ProgressFn,
        progress_ctx: ?*anyopaque,
        /// The chat the search belongs to, for its trace record (`diagnostics.openChat`).
        trace_chat: u64,
    ) !ExecutionOutput {
        const started_at_ms = self.clock.now();
        var inputs = try self.inputsSnapshot(alloc);
        defer inputs.deinit(alloc);
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;

        var policy = self.policy;
        if (self.provider) |provider| {
            if (try provider.preferredBackends()) |preferred_backends| {
                policy.preferred_backends = preferred_backends;
            }
        }
        const selected_backend = web_search_policy.selectBackend(policy, .{
            .has_allowed_domains = hasValues(input.allowed_domains),
            .has_blocked_domains = hasValues(input.blocked_domains),
        }) orelse return error.UnsupportedWebSearchFeatures;
        if (!model_request_budget.searchWorkerInputFitsLimit(
            if (self.provider) |provider| provider.input_overhead_bytes else 0,
            input.query,
            input.allowed_domains,
            input.blocked_domains,
            self.policy.max_input_bytes,
        )) return error.WebSearchRequestTooLarge;
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;

        const request = web_search_contract.ProviderRequest{
            .backend = selected_backend.id,
            .query = input.query,
            .allowed_domains = input.allowed_domains,
            .blocked_domains = input.blocked_domains,
            .max_uses = self.policy.max_uses,
            .max_results = self.policy.max_results,
            .max_output_tokens = self.policy.max_output_tokens,
            .max_output_chars = self.policy.max_output_chars,
            .timeout_ms = self.policy.timeout_ms,
            .cancel_flag = cancel_flag,
            .gateway_routing = gateway_routing,
        };

        const transport_started_at_ms = self.clock.now();
        var response = self.executeProvider(alloc, inputs.borrowed(), request, on_progress, progress_ctx) catch |err| {
            if (shouldRecordFailedNetworkCall(err)) {
                recordNetworkCall(trace_chat, inputs.worker_model, transport_started_at_ms, self.clock.now(), 0, null, null, @errorName(err));
            }
            return err;
        };
        defer response.deinit(alloc);

        const transport_finished_at_ms = self.clock.now();
        const usage = response.usage;
        const web_search_requests = if (usage) |value| value.web_search_requests else 0;
        recordNetworkCall(trace_chat, inputs.worker_model, transport_started_at_ms, transport_finished_at_ms, @backingInt(std.http.Status.ok), usage, response.stop_reason, "");
        const results = response.takeContent();
        const duration_ms = elapsedMs(started_at_ms, self.clock.now());
        debug_trace.logf("web_search", "complete backend={s} model={s} duration_ms={d} requests={d} stop_reason={s}", .{
            selected_backend.id.value,
            inputs.worker_model,
            duration_ms,
            web_search_requests,
            response.stop_reason orelse "(none)",
        });
        return .{
            .output = .{
                .query = input.query,
                .results = results,
                .incomplete = hasTerminalIncomplete(results),
                .duration_ms = duration_ms,
                .web_search_requests = web_search_requests,
            },
            .inner_usage = if (usage) |value| value.toolUsage() else null,
        };
    }

    /// What the requests that follow send, owned by the caller: every text is
    /// copied under the config lock, so a `configure` on another thread cannot
    /// rewrite them. The caller frees the result.
    pub fn inputsSnapshot(self: *Runtime, alloc: Allocator) !OwnedInputs {
        self.config_mutex.lockUncancelable(io_mod.getIo());
        defer self.config_mutex.unlock(io_mod.getIo());
        if (self.rejected) |which| return switch (which) {
            .api_key => error.WebSearchSignInTooLong,
            .gateway_team => error.WebSearchTeamTooLong,
            .worker_model => error.WebSearchModelTooLong,
            .gateway_chat_url => error.WebSearchChatUrlTooLong,
        };
        const api_key = try alloc.dupe(u8, self.api_key_text.slice());
        errdefer alloc.free(api_key);
        const gateway_team = if (self.gateway_team_text.len == 0) null else try alloc.dupe(u8, self.gateway_team_text.slice());
        errdefer if (gateway_team) |team| alloc.free(team);
        const worker_model = try alloc.dupe(u8, self.worker_model_text.slice());
        errdefer alloc.free(worker_model);
        const gateway_chat_url = try alloc.dupe(u8, self.gateway_chat_url_text.slice());
        return .{
            .api_key = api_key,
            .credential_source = self.credential_source,
            .gateway_team = gateway_team,
            .worker_model = worker_model,
            .gateway_retry_count = self.gateway_retry_count,
            .gateway_chat_url = gateway_chat_url,
        };
    }

    fn executeProvider(
        self: *Runtime,
        alloc: Allocator,
        inputs: Inputs,
        request: web_search_contract.ProviderRequest,
        on_progress: ?web_search_contract.ProgressFn,
        progress_ctx: ?*anyopaque,
    ) !web_search_contract.ProviderResponse {
        const provider = self.provider orelse return error.MissingWebSearchProvider;
        return provider.execute(alloc, inputs, request, on_progress, progress_ctx);
    }
};

const ProgressForwarder = struct {
    dispatch: tool_dispatch.DispatchContext,

    fn onProgress(raw_ctx: *anyopaque, progress: web_search_contract.Progress) void {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx));
        const sink = self.dispatch.web_search_progress orelse return;
        const update: types.WebSearchProgress = switch (progress) {
            .query_update => |query| .{ .query_started = query },
            .results_received => |entry| .{ .results_received = .{
                .query = entry.query,
                .result_count = entry.result_count,
            } },
        };
        sink.on_progress(sink.context, self.dispatch.tool_call_id, update);
    }
};

fn executeForDispatch(
    raw_ctx: *anyopaque,
    ctx: tool_dispatch.DispatchContext,
    request: web_search_contract.Request,
) anyerror!web_search_contract.ExecutionOutput {
    const self: *Runtime = @ptrCast(@alignCast(raw_ctx));
    var progress_forwarder = ProgressForwarder{ .dispatch = ctx };
    return self.executeWithProgress(
        ctx.allocator,
        request,
        ctx.cancel_flag orelse &self.fallback_cancel_flag,
        ctx.gateway_routing,
        if (ctx.web_search_progress != null) ProgressForwarder.onProgress else null,
        if (ctx.web_search_progress != null) @ptrCast(&progress_forwarder) else null,
        ctx.trace_chat,
    );
}

fn defaultNow(_: *anyopaque) i64 {
    return io_mod.milliTimestamp();
}

fn elapsedMs(started_at_ms: i64, finished_at_ms: i64) u64 {
    if (finished_at_ms <= started_at_ms) return 0;
    return @intCast(finished_at_ms - started_at_ms);
}

fn recordNetworkCall(
    chat: u64,
    model: []const u8,
    started_at_ms: i64,
    finished_at_ms: i64,
    status: u16,
    usage: ?web_search_contract.ProviderUsage,
    stop_reason: ?[]const u8,
    error_name: []const u8,
) void {
    const reported: web_search_contract.ProviderUsage = usage orelse .{};
    var call: diagnostics.NetworkCall = .{
        .kind = .web_search,
        .chat = chat,
        .started_at_ms = started_at_ms,
        .duration_ms = clampU64ToU32(elapsedMs(started_at_ms, finished_at_ms)),
        .status = status,
        .input_tokens = if (reported.input_tokens) |tokens| clampU64ToU32(tokens) else null,
        .output_tokens = if (reported.output_tokens) |tokens| clampU64ToU32(tokens) else null,
        .is_web_search = true,
        .web_search_requests = reported.web_search_requests,
    };
    call.setModel(model);
    if (stop_reason) |reason| call.setTerminalStopReason(reason);
    if (error_name.len > 0) call.setError(error_name);
    diagnostics.recordNetworkCall(call);
}

fn clampU64ToU32(value: u64) u32 {
    return @intCast(@min(value, std.math.maxInt(u32)));
}

fn shouldRecordFailedNetworkCall(err: anyerror) bool {
    return switch (err) {
        error.Cancelled,
        error.ConflictingDomainFilters,
        error.MissingGatewaySearchConfiguration,
        error.MissingWebSearchProvider,
        error.OutOfMemory,
        => false,
        else => true,
    };
}

fn hasValues(maybe_strings: ?[]const []const u8) bool {
    return if (maybe_strings) |strings| strings.len > 0 else false;
}

fn hasTerminalIncomplete(items: []const web_search_contract.ResultItem) bool {
    for (items) |item| {
        if (item == .terminal_incomplete) return true;
    }
    return false;
}

const FakeProvider = struct {
    calls: usize = 0,
    last_backend: ?web_search_contract.SearchBackendId = null,
    preferred_backends: ?[]const web_search_contract.SearchBackendId = null,
    configured_inputs_seen: bool = false,
    response_kind: enum { empty, source, zero_usage, incomplete, interleaved_incomplete } = .empty,
    transport_error: ?enum { cancelled, timeout } = null,

    fn provider(self: *@This()) web_search_provider.Provider {
        return .{
            .context = @ptrCast(self),
            .policy = test_policy,
            .preferred_backends_fn = preferredBackends,
            .execute_fn = executeProvider,
        };
    }

    fn preferredBackends(raw_ctx: ?*anyopaque) !?[]const web_search_contract.SearchBackendId {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx orelse return error.MissingTestProvider));
        return self.preferred_backends;
    }

    fn executeProvider(
        raw_ctx: ?*anyopaque,
        alloc: Allocator,
        inputs: Inputs,
        request: web_search_contract.ProviderRequest,
        on_progress: ?web_search_contract.ProgressFn,
        progress_ctx: ?*anyopaque,
    ) !web_search_contract.ProviderResponse {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx orelse return error.MissingTestProvider));
        self.configured_inputs_seen = std.mem.eql(u8, inputs.api_key, "provider-key") and
            std.mem.eql(u8, inputs.worker_model, "provider/private-worker") and
            inputs.gateway_retry_count == 2 and
            std.mem.eql(u8, inputs.gateway_chat_url, "https://gateway.test/chat");
        return execute(@ptrCast(self), alloc, request, on_progress, progress_ctx);
    }

    fn execute(
        raw_ctx: *anyopaque,
        alloc: Allocator,
        request: web_search_contract.ProviderRequest,
        _: ?web_search_contract.ProgressFn,
        _: ?*anyopaque,
    ) anyerror!web_search_contract.ProviderResponse {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx));
        self.calls += 1;
        self.last_backend = request.backend;
        if (self.transport_error) |transport_error| {
            return switch (transport_error) {
                .cancelled => error.Cancelled,
                .timeout => error.TimeoutExpired,
            };
        }
        return switch (self.response_kind) {
            .empty => .{},
            .source => .{
                .content = try alloc.dupe(web_search_contract.ResultItem, &.{
                    .{ .search = .{
                        .tool_use_id = try alloc.dupe(u8, "search_1"),
                        .content = try alloc.dupe(web_search_contract.Source, &.{
                            .{
                                .title = try alloc.dupe(u8, "Zig release"),
                                .url = try alloc.dupe(u8, "https://ziglang.org/download/"),
                            },
                        }),
                    } },
                }),
                .usage = .{ .input_tokens = 12, .output_tokens = 34, .web_search_requests = 1 },
            },
            .zero_usage => .{ .usage = .{ .input_tokens = 0, .output_tokens = 0, .web_search_requests = 1 } },
            .incomplete => .{
                .content = try alloc.dupe(web_search_contract.ResultItem, &.{
                    .{ .commentary = try alloc.dupe(u8, "partial") },
                    .{ .terminal_incomplete = .{
                        .stop_reason = try alloc.dupe(u8, "max_tokens"),
                        .message = try alloc.dupe(u8, "incomplete"),
                    } },
                }),
                .stop_reason = try alloc.dupe(u8, "max_tokens"),
                .usage = .{ .web_search_requests = 1 },
            },
            .interleaved_incomplete => .{
                .content = try alloc.dupe(web_search_contract.ResultItem, &.{
                    .{ .commentary = try alloc.dupe(u8, "commentary A") },
                    .{ .search = .{
                        .tool_use_id = try alloc.dupe(u8, "search_1"),
                        .content = try alloc.dupe(web_search_contract.Source, &.{
                            .{
                                .title = try alloc.dupe(u8, "Zig release"),
                                .url = try alloc.dupe(u8, "https://ziglang.org/download/"),
                            },
                        }),
                    } },
                    .{ .error_text = try alloc.dupe(u8, "too_many_requests") },
                    .{ .commentary = try alloc.dupe(u8, "commentary B") },
                    .{ .search = .{
                        .tool_use_id = try alloc.dupe(u8, "search_2"),
                        .content = try alloc.dupe(web_search_contract.Source, &.{
                            .{
                                .title = try alloc.dupe(u8, "Release notes"),
                                .url = try alloc.dupe(u8, "https://ziglang.org/release-notes/"),
                            },
                        }),
                    } },
                    .{ .terminal_incomplete = .{
                        .stop_reason = try alloc.dupe(u8, "max_tokens"),
                        .message = try alloc.dupe(u8, "incomplete"),
                    } },
                }),
                .stop_reason = try alloc.dupe(u8, "max_tokens"),
                .usage = .{ .input_tokens = 12, .output_tokens = 34, .web_search_requests = 2 },
            },
        };
    }
};

const test_primary_backend = web_search_contract.SearchBackendId{ .value = "test.primary" };
const test_secondary_backend = web_search_contract.SearchBackendId{ .value = "test.secondary" };
const test_backend_order = [_]web_search_contract.SearchBackendId{ test_primary_backend, test_secondary_backend };
const test_backend_policies = [_]web_search_policy.BackendPolicy{
    .{
        .id = test_primary_backend,
        .features = .{
            .max_uses = .best_effort,
            .allowed_domains = .pass_through,
            .blocked_domains = .pass_through,
            .ordered_sources = true,
            .usage = true,
            .terminal_incomplete = true,
            .timeout = true,
            .cancellation = true,
            .result_bounds = .post_filter,
        },
    },
    .{
        .id = test_secondary_backend,
        .features = .{
            .max_uses = .best_effort,
            .allowed_domains = .pass_through,
            .blocked_domains = .pass_through,
            .ordered_sources = true,
            .usage = true,
            .terminal_incomplete = true,
            .timeout = true,
            .cancellation = true,
            .result_bounds = .pass_through,
        },
    },
};
const test_policy = web_search_policy.WebSearchPolicy{
    .preferred_backends = &test_backend_order,
    .backend_policies = &test_backend_policies,
};

fn fakeRuntime(fake: *FakeProvider) Runtime {
    return Runtime.init(.{
        .provider = fake.provider(),
        .worker_model = "provider/private-worker",
    });
}

test "runtime routes configured inputs and backend selection through provider" {
    const alloc = std.testing.allocator;
    const secondary_only = [_]web_search_contract.SearchBackendId{test_secondary_backend};
    var fake = FakeProvider{ .preferred_backends = &secondary_only };
    var runtime = Runtime.init(.{
        .provider = fake.provider(),
        .api_key = "provider-key",
        .worker_model = "provider/private-worker",
        .gateway_retry_count = 2,
        .gateway_chat_url = "https://gateway.test/chat",
    });
    var cancel_flag = std.atomic.Value(bool).init(false);
    const input = web_search_contract.Request{ .query = "latest Zig release" };

    var output = try runtime.execute(alloc, input, &cancel_flag);
    defer output.deinit(alloc);

    try std.testing.expect(fake.configured_inputs_seen);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expect(test_secondary_backend.eql(fake.last_backend.?));
}

test "empty preferred backend override disables search without falling back or calling provider" {
    const alloc = std.testing.allocator;
    const empty = [_]web_search_contract.SearchBackendId{};
    var fake = FakeProvider{ .preferred_backends = &empty };
    var runtime = Runtime.init(.{
        .provider = fake.provider(),
        .api_key = "provider-key",
        .worker_model = "provider/private-worker",
        .gateway_retry_count = 2,
        .gateway_chat_url = "https://gateway.test/chat",
    });
    defer runtime.deinit();
    var cancel_flag = std.atomic.Value(bool).init(false);
    const input = web_search_contract.Request{ .query = "latest Zig release" };

    try std.testing.expectError(error.UnsupportedWebSearchFeatures, runtime.execute(alloc, input, &cancel_flag));
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}

test "a refused configured value fails the search before the provider runs" {
    const alloc = std.testing.allocator;
    var fake = FakeProvider{};
    var runtime = fakeRuntime(&fake);
    defer runtime.deinit();
    var cancel_flag = std.atomic.Value(bool).init(false);
    const request = web_search_contract.Request{ .query = "latest Zig release" };

    const too_long = try alloc.alloc(u8, max_api_key_bytes + 1);
    defer alloc.free(too_long);
    @memset(too_long, 'k');
    runtime.configure(.{
        .api_key = too_long,
        .worker_model = "provider/private-worker",
        .gateway_retry_count = 3,
        .gateway_chat_url = "https://gateway.test/chat",
    });
    try std.testing.expectError(error.WebSearchSignInTooLong, runtime.execute(alloc, request, &cancel_flag));
    try std.testing.expectEqual(@as(usize, 0), fake.calls);

    // A valid value of the refused one clears the mark.
    runtime.configure(.{
        .api_key = "provider-key",
        .worker_model = "provider/private-worker",
        .gateway_retry_count = 3,
        .gateway_chat_url = "https://gateway.test/chat",
    });
    var output = try runtime.execute(alloc, request, &cancel_flag);
    defer output.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
}

test "runtime invokes primary backend after allow" {
    const alloc = std.testing.allocator;
    var fake = FakeProvider{};
    var runtime = fakeRuntime(&fake);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const input = web_search_contract.Request{ .query = "latest Zig release" };

    var output = try runtime.execute(alloc, input, &cancel_flag);
    defer output.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expect(test_primary_backend.eql(fake.last_backend.?));
}

test "runtime invokes secondary backend after allow" {
    const alloc = std.testing.allocator;
    var fake = FakeProvider{};
    var runtime = fakeRuntime(&fake);
    runtime.policy.preferred_backends = &.{test_secondary_backend};
    var cancel_flag = std.atomic.Value(bool).init(false);
    const input = web_search_contract.Request{ .query = "latest Zig release" };

    var output = try runtime.execute(alloc, input, &cancel_flag);
    defer output.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expect(test_secondary_backend.eql(fake.last_backend.?));
}

test "runtime falls back before request when first backend cannot satisfy strict filter" {
    const alloc = std.testing.allocator;
    var fake = FakeProvider{};
    var runtime = fakeRuntime(&fake);
    var unsupported = test_backend_policies[0];
    unsupported.features.allowed_domains = .unsupported;
    const backends = [_]web_search_policy.BackendPolicy{
        unsupported,
        test_backend_policies[1],
    };
    runtime.policy.backend_policies = &backends;
    var cancel_flag = std.atomic.Value(bool).init(false);
    const allowed_domains = [_][]const u8{"ziglang.org"};
    const input = web_search_contract.Request{
        .query = "latest Zig release",
        .allowed_domains = &allowed_domains,
    };

    var output = try runtime.execute(alloc, input, &cancel_flag);
    defer output.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expect(test_secondary_backend.eql(fake.last_backend.?));
}

test "unsupported strict filters perform zero backend search requests" {
    const alloc = std.testing.allocator;
    var fake = FakeProvider{};
    var runtime = fakeRuntime(&fake);
    var unsupported = test_backend_policies[0];
    unsupported.features.allowed_domains = .unsupported;
    runtime.policy.preferred_backends = &.{test_primary_backend};
    runtime.policy.backend_policies = &.{unsupported};
    var cancel_flag = std.atomic.Value(bool).init(false);
    const allowed_domains = [_][]const u8{"ziglang.org"};
    const input = web_search_contract.Request{
        .query = "latest Zig release",
        .allowed_domains = &allowed_domains,
    };

    try std.testing.expectError(error.UnsupportedWebSearchFeatures, runtime.execute(alloc, input, &cancel_flag));
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}

test "oversized worker request performs zero backend search requests" {
    const alloc = std.testing.allocator;
    var fake = FakeProvider{};
    var runtime = fakeRuntime(&fake);
    runtime.policy.max_input_bytes = 8;
    var cancel_flag = std.atomic.Value(bool).init(false);
    const input = web_search_contract.Request{ .query = "latest Zig release" };

    try std.testing.expectError(error.WebSearchRequestTooLarge, runtime.execute(alloc, input, &cancel_flag));
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}

test "cancelled runtime performs zero backend search requests" {
    const alloc = std.testing.allocator;
    var fake = FakeProvider{};
    var runtime = fakeRuntime(&fake);
    var cancel_flag = std.atomic.Value(bool).init(true);
    const input = web_search_contract.Request{ .query = "latest Zig release" };

    try std.testing.expectError(error.Cancelled, runtime.execute(alloc, input, &cancel_flag));
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}

test "missing provider records no network request" {
    const alloc = std.testing.allocator;
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    var runtime = Runtime.init(.{ .policy = test_policy });
    var cancel_flag = std.atomic.Value(bool).init(false);
    const input = web_search_contract.Request{ .query = "latest Zig release" };

    try std.testing.expectError(error.MissingWebSearchProvider, runtime.execute(alloc, input, &cancel_flag));
    var calls: [diagnostics.network_ring_capacity]diagnostics.NetworkCall = undefined;
    try std.testing.expectEqual(@as(usize, 0), diagnostics.snapshotNetworkCalls(&calls));
}

test "runtime normalizes source usage and terminal incomplete state" {
    const alloc = std.testing.allocator;
    var source_fake = FakeProvider{ .response_kind = .source };
    var source_runtime = fakeRuntime(&source_fake);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const input = web_search_contract.Request{ .query = "latest Zig release" };

    var source = try source_runtime.execute(alloc, input, &cancel_flag);
    defer source.deinit(alloc);
    try std.testing.expectEqualStrings("Zig release", source.output.results[0].search.content[0].title);
    try std.testing.expectEqual(@as(u32, 1), source.inner_usage.?.web_search_requests);

    var incomplete_fake = FakeProvider{ .response_kind = .incomplete };
    var incomplete_runtime = fakeRuntime(&incomplete_fake);
    var incomplete = try incomplete_runtime.execute(alloc, input, &cancel_flag);
    defer incomplete.deinit(alloc);
    try std.testing.expect(incomplete.output.incomplete);
    try std.testing.expectEqualStrings("max_tokens", incomplete.output.results[1].terminal_incomplete.stop_reason);
}

test "a web search reply without token counts leaves them out of its trace call" {
    const alloc = std.testing.allocator;
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    var cancel_flag = std.atomic.Value(bool).init(false);
    const input = web_search_contract.Request{ .query = "latest Zig release" };

    var unreported_fake = FakeProvider{ .response_kind = .incomplete };
    var unreported_runtime = fakeRuntime(&unreported_fake);
    var unreported = try unreported_runtime.execute(alloc, input, &cancel_flag);
    defer unreported.deinit(alloc);

    var reported_fake = FakeProvider{ .response_kind = .source };
    var reported_runtime = fakeRuntime(&reported_fake);
    var reported = try reported_runtime.execute(alloc, input, &cancel_flag);
    defer reported.deinit(alloc);

    var calls: [diagnostics.network_ring_capacity]diagnostics.NetworkCall = undefined;
    try std.testing.expectEqual(@as(usize, 2), diagnostics.snapshotNetworkCalls(&calls));
    try std.testing.expectEqual(@as(?u32, null), calls[0].input_tokens);
    try std.testing.expectEqual(@as(?u32, null), calls[0].output_tokens);
    try std.testing.expectEqual(@as(u32, 1), calls[0].web_search_requests);
    try std.testing.expectEqual(@as(?u32, 12), calls[1].input_tokens);
    try std.testing.expectEqual(@as(?u32, 34), calls[1].output_tokens);

    // The tool's usage report, which libfx hooks show, still counts them as zero.
    try std.testing.expectEqual(@as(u64, 0), unreported.inner_usage.?.input_tokens);
    try std.testing.expectEqual(@as(u32, 1), unreported.inner_usage.?.web_search_requests);
}

test "a web search keeps a reported zero in its trace call and a failed one reports no counts" {
    const alloc = std.testing.allocator;
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    var cancel_flag = std.atomic.Value(bool).init(false);
    const input = web_search_contract.Request{ .query = "latest Zig release" };

    var zero_fake = FakeProvider{ .response_kind = .zero_usage };
    var zero_runtime = fakeRuntime(&zero_fake);
    var zero = try zero_runtime.execute(alloc, input, &cancel_flag);
    defer zero.deinit(alloc);

    var failing_fake = FakeProvider{ .transport_error = .timeout };
    var failing_runtime = fakeRuntime(&failing_fake);
    try std.testing.expectError(error.TimeoutExpired, failing_runtime.execute(alloc, input, &cancel_flag));

    var calls: [diagnostics.network_ring_capacity]diagnostics.NetworkCall = undefined;
    try std.testing.expectEqual(@as(usize, 2), diagnostics.snapshotNetworkCalls(&calls));
    try std.testing.expectEqual(@as(?u32, 0), calls[0].input_tokens);
    try std.testing.expectEqual(@as(?u32, 0), calls[0].output_tokens);
    try std.testing.expectEqual(@as(?u32, null), calls[1].input_tokens);
    try std.testing.expectEqual(@as(?u32, null), calls[1].output_tokens);
}

test "runtime preserves ordered commentary search errors sources and terminal incomplete state" {
    const alloc = std.testing.allocator;
    var fake = FakeProvider{ .response_kind = .interleaved_incomplete };
    var runtime = fakeRuntime(&fake);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const input = web_search_contract.Request{ .query = "latest Zig release" };

    var output = try runtime.execute(alloc, input, &cancel_flag);
    defer output.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 6), output.output.results.len);
    try std.testing.expectEqualStrings("commentary A", output.output.results[0].commentary);
    try std.testing.expectEqualStrings("search_1", output.output.results[1].search.tool_use_id);
    try std.testing.expectEqualStrings("too_many_requests", output.output.results[2].error_text);
    try std.testing.expectEqualStrings("commentary B", output.output.results[3].commentary);
    try std.testing.expectEqualStrings("search_2", output.output.results[4].search.tool_use_id);
    try std.testing.expectEqualStrings("max_tokens", output.output.results[5].terminal_incomplete.stop_reason);
    try std.testing.expect(output.output.incomplete);
}

test "runtime reports bounded backend timeout" {
    const alloc = std.testing.allocator;
    var fake = FakeProvider{ .transport_error = .timeout };
    var runtime = fakeRuntime(&fake);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const input = web_search_contract.Request{ .query = "latest Zig release" };

    try std.testing.expectError(error.TimeoutExpired, runtime.execute(alloc, input, &cancel_flag));
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
}

var permission_decider_calls: usize = 0;

fn denyPermission(_: *const tool_dispatch.Tool, _: tool_dispatch.ToolInput, _: tool_dispatch.DispatchContext) @import("../permissions/permission_gate.zig").Decision {
    permission_decider_calls += 1;
    return .{ .action = .deny, .reason = "test deny" };
}

fn allowPermission(_: *const tool_dispatch.Tool, _: tool_dispatch.ToolInput, _: tool_dispatch.DispatchContext) @import("../permissions/permission_gate.zig").Decision {
    permission_decider_calls += 1;
    return .{ .action = .allow, .reason = "test allow" };
}

test "denied web_search performs zero backend search requests" {
    const alloc = std.testing.allocator;
    var fake = FakeProvider{};
    var runtime = fakeRuntime(&fake);
    const registry = tool_dispatch.Registry{ .tools = &.{test_builtin_tools.web_search} };

    permission_decider_calls = 0;
    var result = try tool_dispatch.dispatchToolCall(.{
        .allocator = alloc,
        .permission_decider = denyPermission,
        .tool_capabilities = .{ .web_search_runtime_ready = true },
        .web_search_backend = runtime.dispatchBackend(),
    }, registry, .{
        .id = "search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"latest Zig release\"}",
    });
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), permission_decider_calls);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}

test "invalid web_search performs zero backend search requests" {
    const alloc = std.testing.allocator;
    var fake = FakeProvider{};
    var runtime = fakeRuntime(&fake);
    const registry = tool_dispatch.Registry{ .tools = &.{test_builtin_tools.web_search} };

    permission_decider_calls = 0;
    var result = try tool_dispatch.dispatchToolCall(.{
        .allocator = alloc,
        .permission_decider = allowPermission,
        .tool_capabilities = .{ .web_search_runtime_ready = true },
        .web_search_backend = runtime.dispatchBackend(),
    }, registry, .{
        .id = "search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"x\"}",
    });
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 0), permission_decider_calls);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}

test "missing runtime web_search performs zero backend search requests" {
    const alloc = std.testing.allocator;
    const registry = tool_dispatch.Registry{ .tools = &.{test_builtin_tools.web_search} };

    permission_decider_calls = 0;
    var result = try tool_dispatch.dispatchToolCall(.{
        .allocator = alloc,
        .permission_decider = allowPermission,
    }, registry, .{
        .id = "search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"latest Zig release\"}",
    });
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 0), permission_decider_calls);
}

test "allowed web_search invokes selected backend exactly once" {
    const alloc = std.testing.allocator;
    var fake = FakeProvider{ .response_kind = .source };
    var runtime = fakeRuntime(&fake);
    const registry = tool_dispatch.Registry{ .tools = &.{test_builtin_tools.web_search} };

    permission_decider_calls = 0;
    var result = try tool_dispatch.dispatchToolCall(.{
        .allocator = alloc,
        .permission_decider = allowPermission,
        .tool_capabilities = .{ .web_search_runtime_ready = true },
        .web_search_backend = runtime.dispatchBackend(),
    }, registry, .{
        .id = "search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"latest Zig release\"}",
    });
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), permission_decider_calls);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(std.mem.find(u8, result.body, "Zig release") != null);
    try std.testing.expectEqual(@as(u32, 1), result.inner_usage.?.web_search_requests);
    try std.testing.expectEqual(@as(u32, 1), result.web_search_completion.?.searches);
}

test "cancelled registered web_search performs zero backend requests" {
    const alloc = std.testing.allocator;
    var fake = FakeProvider{};
    var runtime = fakeRuntime(&fake);
    const registry = tool_dispatch.Registry{ .tools = &.{test_builtin_tools.web_search} };
    var cancel_flag = std.atomic.Value(bool).init(true);

    permission_decider_calls = 0;
    var result = try tool_dispatch.dispatchToolCall(.{
        .allocator = alloc,
        .cancel_flag = &cancel_flag,
        .permission_decider = allowPermission,
        .tool_capabilities = .{ .web_search_runtime_ready = true },
        .web_search_backend = runtime.dispatchBackend(),
    }, registry, .{
        .id = "search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"latest Zig release\"}",
    });
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), permission_decider_calls);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(.failure, result.status);
    try std.testing.expect(tool_result_errors.isToolExecutionFailedOutput(result.body));
}

const SearchConfigStress = struct {
    runtime: *Runtime,
    inputs: Inputs,

    fn run(self: SearchConfigStress) void {
        for (0..2000) |_| self.runtime.configure(self.inputs);
    }
};

test "web_search runtime updates its worker model during configuration" {
    var runtime = Runtime.init(.{});
    runtime.configure(.{
        .api_key = "key",
        .worker_model = "provider/model",
        .gateway_retry_count = 2,
        .gateway_chat_url = "https://gateway.test/chat",
    });

    var live = try runtime.inputsSnapshot(std.testing.allocator);
    defer live.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("provider/model", live.worker_model);
    try std.testing.expectEqualStrings("key", live.api_key);
    try std.testing.expectEqual(@as(usize, 2), runtime.gateway_retry_count);
    try std.testing.expectEqualStrings("https://gateway.test/chat", live.gateway_chat_url);
}

test "web_search input snapshots stay coherent during parallel reconfiguration" {
    var runtime = Runtime.init(.{});
    const inputs_a = Inputs{
        .api_key = "key-a",
        .worker_model = "model-a",
        .gateway_retry_count = 1,
        .gateway_chat_url = "https://a.invalid/chat",
    };
    const inputs_b = Inputs{
        .api_key = "key-b",
        .worker_model = "model-b",
        .gateway_retry_count = 2,
        .gateway_chat_url = "https://b.invalid/chat",
    };
    runtime.configure(inputs_a);

    const thread_a = try std.Thread.spawn(.{}, SearchConfigStress.run, .{SearchConfigStress{ .runtime = &runtime, .inputs = inputs_a }});
    defer thread_a.join();
    const thread_b = try std.Thread.spawn(.{}, SearchConfigStress.run, .{SearchConfigStress{ .runtime = &runtime, .inputs = inputs_b }});
    defer thread_b.join();

    for (0..2000) |_| {
        var snapshot = try runtime.inputsSnapshot(std.testing.allocator);
        defer snapshot.deinit(std.testing.allocator);
        const matches_a = std.mem.eql(u8, snapshot.api_key, inputs_a.api_key) and
            std.mem.eql(u8, snapshot.worker_model, inputs_a.worker_model) and
            snapshot.gateway_retry_count == inputs_a.gateway_retry_count and
            std.mem.eql(u8, snapshot.gateway_chat_url, inputs_a.gateway_chat_url);
        const matches_b = std.mem.eql(u8, snapshot.api_key, inputs_b.api_key) and
            std.mem.eql(u8, snapshot.worker_model, inputs_b.worker_model) and
            snapshot.gateway_retry_count == inputs_b.gateway_retry_count and
            std.mem.eql(u8, snapshot.gateway_chat_url, inputs_b.gateway_chat_url);
        try std.testing.expect(matches_a or matches_b);
    }
}

test "web search keeps its own copy of what it is configured with" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(.{
        .api_key = "first-key",
        .gateway_team = "team-a",
        .worker_model = "m",
        .gateway_chat_url = "https://gateway.test/chat",
    });
    defer runtime.deinit();

    const caller_key = try alloc.dupe(u8, "caller-key");
    runtime.configure(.{
        .api_key = caller_key,
        .gateway_team = "team-b",
        .worker_model = "m",
        .gateway_retry_count = 3,
        .gateway_chat_url = "https://gateway.test/chat",
    });
    var live = try runtime.inputsSnapshot(alloc);
    defer live.deinit(alloc);
    try std.testing.expectEqualStrings("caller-key", live.api_key);
    try std.testing.expect(live.api_key.ptr != caller_key.ptr);
    alloc.free(caller_key);
    try std.testing.expectEqualStrings("caller-key", live.api_key);
    try std.testing.expectEqualStrings("team-b", live.gateway_team.?);
}

test "a value too long for the runtime clears it instead of keeping the old one" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(tmp_root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ tmp_root, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "web_search");
    defer debug_trace.resetForTest();
    var runtime = Runtime.init(.{
        .api_key = "first-key",
        .worker_model = "first-model",
        .gateway_chat_url = "https://gateway.test/chat",
    });
    defer runtime.deinit();
    const too_long = try alloc.alloc(u8, max_api_key_bytes + 1);
    defer alloc.free(too_long);
    @memset(too_long, 'a');

    runtime.configure(.{
        .api_key = too_long,
        .worker_model = too_long,
        .gateway_retry_count = 3,
        .gateway_chat_url = "https://gateway.test/chat",
    });

    // The value is cleared, and the next snapshot says which one, so a search
    // fails with a message instead of sending nothing (the model is the last
    // refused value here, so it is the one named).
    try std.testing.expectError(error.WebSearchModelTooLong, runtime.inputsSnapshot(alloc));

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "configured api_key too long bytes=") != null);
    try std.testing.expect(std.mem.find(u8, trace, "configured worker_model too long bytes=") != null);
    try std.testing.expect(std.mem.find(u8, trace, " cleared") != null);
}

fn readTraceFileForTest(alloc: Allocator, trace_path: []const u8) ![]u8 {
    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &trace_file, 64 * 1024);
}

test "a value exactly at the cap is kept, for the key and the model" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(.{});
    defer runtime.deinit();
    const key_at_cap = try alloc.alloc(u8, max_api_key_bytes);
    defer alloc.free(key_at_cap);
    @memset(key_at_cap, 'k');
    const model_at_cap = try alloc.alloc(u8, max_worker_model_bytes);
    defer alloc.free(model_at_cap);
    @memset(model_at_cap, 'm');

    runtime.configure(.{
        .api_key = key_at_cap,
        .worker_model = model_at_cap,
        .gateway_retry_count = 3,
        .gateway_chat_url = "https://gateway.test/chat",
    });

    var live = try runtime.inputsSnapshot(alloc);
    defer live.deinit(alloc);
    try std.testing.expectEqual(max_api_key_bytes, live.api_key.len);
    try std.testing.expectEqual(max_worker_model_bytes, live.worker_model.len);
    try std.testing.expectEqual(key_at_cap[0], live.api_key[0]);
    try std.testing.expectEqual(model_at_cap[0], live.worker_model[0]);
}

test "web search keeps a worker model of 300 and 1024 bytes" {
    const alloc = std.testing.allocator;
    inline for (.{ 300, 1024 }) |len| {
        var runtime = Runtime.init(.{});
        defer runtime.deinit();
        const model = try alloc.alloc(u8, len);
        defer alloc.free(model);
        @memset(model, 'm');
        runtime.configure(.{
            .api_key = "key",
            .worker_model = model,
            .gateway_retry_count = 3,
            .gateway_chat_url = "https://gateway.test/chat",
        });
        var live = try runtime.inputsSnapshot(alloc);
        defer live.deinit(alloc);
        try std.testing.expectEqual(@as(usize, len), live.worker_model.len);
    }
}

test "web search refuses a worker model of 1025 bytes" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(.{});
    defer runtime.deinit();
    const model = try alloc.alloc(u8, 1025);
    defer alloc.free(model);
    @memset(model, 'm');
    runtime.configure(.{
        .api_key = "key",
        .worker_model = model,
        .gateway_retry_count = 3,
        .gateway_chat_url = "https://gateway.test/chat",
    });
    try std.testing.expectError(error.WebSearchModelTooLong, runtime.inputsSnapshot(alloc));
}

test "a team and a chat URL exactly at their caps are kept" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(.{});
    defer runtime.deinit();
    const team_at_cap = try alloc.alloc(u8, max_gateway_team_bytes);
    defer alloc.free(team_at_cap);
    @memset(team_at_cap, 't');
    const url_at_cap = try alloc.alloc(u8, max_gateway_chat_url_bytes);
    defer alloc.free(url_at_cap);
    @memset(url_at_cap, 'u');

    runtime.configure(.{
        .api_key = "key",
        .gateway_team = team_at_cap,
        .worker_model = "m",
        .gateway_retry_count = 3,
        .gateway_chat_url = url_at_cap,
    });

    var live = try runtime.inputsSnapshot(alloc);
    defer live.deinit(alloc);
    try std.testing.expectEqual(max_gateway_team_bytes, live.gateway_team.?.len);
    try std.testing.expectEqual(max_gateway_chat_url_bytes, live.gateway_chat_url.len);
}

test "a team and a chat URL one byte over their caps are cleared and named" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(.{
        .api_key = "key",
        .gateway_team = "team-a",
        .worker_model = "m",
        .gateway_chat_url = "https://gateway.test/chat",
    });
    defer runtime.deinit();
    const team_too_long = try alloc.alloc(u8, max_gateway_team_bytes + 1);
    defer alloc.free(team_too_long);
    @memset(team_too_long, 't');

    runtime.configure(.{
        .api_key = "key",
        .gateway_team = team_too_long,
        .worker_model = "m",
        .gateway_retry_count = 3,
        .gateway_chat_url = "https://gateway.test/chat",
    });
    try std.testing.expectError(error.WebSearchTeamTooLong, runtime.inputsSnapshot(alloc));

    const url_too_long = try alloc.alloc(u8, max_gateway_chat_url_bytes + 1);
    defer alloc.free(url_too_long);
    @memset(url_too_long, 'u');
    runtime.configure(.{
        .api_key = "key",
        .worker_model = "m",
        .gateway_retry_count = 3,
        .gateway_chat_url = url_too_long,
    });
    try std.testing.expectError(error.WebSearchChatUrlTooLong, runtime.inputsSnapshot(alloc));
}

test "a configure with a null team leaves the runtime holding no team" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(.{
        .api_key = "key",
        .gateway_team = "team-a",
        .worker_model = "m",
        .gateway_chat_url = "https://gateway.test/chat",
    });
    defer runtime.deinit();

    runtime.configure(.{
        .api_key = "key",
        .gateway_team = null,
        .worker_model = "m",
        .gateway_retry_count = 3,
        .gateway_chat_url = "https://gateway.test/chat",
    });

    var live = try runtime.inputsSnapshot(alloc);
    defer live.deinit(alloc);
    try std.testing.expect(live.gateway_team == null);
}

test "a configure and a snapshot share the runtime's own copy" {
    const alloc = std.testing.allocator;
    // Both threads race, and the snapshotter can finish every round before the
    // configurer's first `configure` takes the lock, so the runtime starts with
    // every value already set. Each snapshot must then hold all of them.
    const Threads = struct {
        const rounds: usize = 200;
        const api_key = "sign-in-key";
        const gateway_team = "team";
        const worker_model = "m";
        const gateway_chat_url = "https://gateway.test/chat";

        fn configure(rt: *Runtime, a: Allocator, finished: *std.atomic.Value(usize)) void {
            for (0..rounds) |_| {
                // The runtime copies this key, so it is freed at once, while
                // the snapshotter may still be reading the previous one.
                const key = a.dupe(u8, api_key) catch return;
                rt.configure(.{
                    .api_key = key,
                    .gateway_team = gateway_team,
                    .worker_model = worker_model,
                    .gateway_retry_count = 3,
                    .gateway_chat_url = gateway_chat_url,
                });
                a.free(key);
                _ = finished.fetchAdd(1, .monotonic);
            }
        }

        fn snapshot(
            rt: *Runtime,
            a: Allocator,
            intact: *std.atomic.Value(usize),
            failed: *std.atomic.Value(usize),
        ) void {
            for (0..rounds) |_| {
                // A thread cannot `try`, so a failure is counted here and the
                // test asserts the count after `join`.
                var live = rt.inputsSnapshot(a) catch {
                    _ = failed.fetchAdd(1, .monotonic);
                    continue;
                };
                const complete = holdsEveryValue(&live);
                live.deinit(a);
                if (complete) {
                    _ = intact.fetchAdd(1, .monotonic);
                } else {
                    _ = failed.fetchAdd(1, .monotonic);
                }
            }
        }

        /// A snapshot taken between two configures still holds all four values
        /// the runtime was set up with: never torn and never empty.
        fn holdsEveryValue(live: *const OwnedInputs) bool {
            const team = live.gateway_team orelse return false;
            return std.mem.eql(u8, live.api_key, api_key) and
                std.mem.eql(u8, team, gateway_team) and
                std.mem.eql(u8, live.worker_model, worker_model) and
                std.mem.eql(u8, live.gateway_chat_url, gateway_chat_url);
        }
    };

    var runtime = Runtime.init(.{
        .api_key = Threads.api_key,
        .gateway_team = Threads.gateway_team,
        .worker_model = Threads.worker_model,
        .gateway_chat_url = Threads.gateway_chat_url,
    });
    defer runtime.deinit();

    var configures = std.atomic.Value(usize).init(0);
    var intact = std.atomic.Value(usize).init(0);
    var failures = std.atomic.Value(usize).init(0);
    // Both threads join once when this block ends, so a failing assertion
    // below cannot join one twice.
    {
        const configurer = try std.Thread.spawn(.{}, Threads.configure, .{ &runtime, alloc, &configures });
        defer configurer.join();
        const snapshotter = try std.Thread.spawn(.{}, Threads.snapshot, .{ &runtime, alloc, &intact, &failures });
        defer snapshotter.join();
    }

    try std.testing.expectEqual(Threads.rounds, configures.load(.monotonic));
    try std.testing.expectEqual(Threads.rounds, intact.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), failures.load(.monotonic));
}
