const std = @import("std");
const text_utils = @import("../../../shared/text_utils.zig");
const debug_trace = @import("../../../shared/debug_trace.zig");
const builtin = @import("builtin");
const agent_stream_provider = @import("../../stream_provider.zig");
const command_admission = @import("../../../permissions/command_admission.zig");
const shell_snapshot = @import("../../../terminal/shell_snapshot.zig");
const permission_auto_classifier = @import("../../../permissions/auto_classifier.zig");
const types = @import("../../../shared/types.zig");
const credentials = @import("../../../auth/credentials.zig");
const session_usage = @import("../../../session_usage/session_usage.zig");
const cache_warmer = @import("../cache_warmer.zig");
const permissions = @import("../../../permissions/permissions.zig");
const worker_runtime = @import("../../worker_runtime.zig");
const builtin_context = @import("../../../../builtins/context.zig");
const builtin_gateway = @import("../../../../builtins/gateway.zig");
const gateway_client = @import("../../../../gateway/client.zig");
const builtin_tools = @import("../../../../builtins/tools.zig");
const session_runtime = @import("../../../session/session.zig");
const session_codec = @import("../../../session/session_codec.zig");
const command_replay_store = @import("../../../session/command_replay_store.zig");
const session_child_store = @import("../../../session/session_child_store.zig");
const lifecycle_hooks = @import("../lifecycle.zig");
const model_capabilities = @import("../../../config/model_capabilities.zig");
const model_catalog = @import("../../../gateway/model_catalog.zig");
const file_mutation = @import("../../../tooling/file_mutation.zig");
const file_mutation_contract = @import("../../../tooling/file_mutation_contract.zig");
const context_contract = @import("../../../workspace/context_contract.zig");
const io_mod = @import("../../../shared/io.zig");
const hooks_host = @import("../../../hooks_host/hooks_host.zig");
const host_hooks = @import("../../../../host/hooks/hooks.zig");
const host_trust = @import("../../../../host/hooks/trust.zig");
const hooks_lib = @import("libfx_hooks");
const folder_trust = @import("../../../folder_trust/folder_trust.zig");
const profile_paths = @import("../../../shared/profile_paths.zig");
const close_latch = @import("../../../shared/close_latch.zig");
const pathing = @import("../../../workspace/pathing.zig");
const tool_dispatch = @import("../../../tooling/tool_dispatch.zig");
const tool_runtime = @import("../../../tooling/tool_runtime.zig");
const command_output_content = @import("../../../tooling/command_output_content.zig");
const testing_write_file = if (builtin.is_test)
    @import("../../../../tools/filesystem/write_file.zig")
else
    struct {};
const testing_edit_file = if (builtin.is_test)
    @import("../../../../tools/filesystem/edit_file.zig")
else
    struct {};

const runtime_config = @import("../config.zig");
const runtime_deps = @import("../deps.zig");
const runtime_lifecycle = @import("../lifecycle.zig");
const runtime_observation = @import("../observation.zig");
const runtime_agent = @import("../agent.zig");
const runtime_orchestrator = @import("../orchestrator.zig");
const runtime_request_recovery = @import("../request_recovery.zig");
const runtime_tool_contracts = @import("../tool_contracts.zig");

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;
const HistoryTurn = types.HistoryTurn;
const PermissionGrant = types.PermissionGrant;
const PermissionMode = types.PermissionMode;
const ToolCall = types.ToolCall;
const ToolPermissionDecision = types.ToolPermissionDecision;
const QueuedPrompt = worker_runtime.QueuedPrompt;
const WorkerEvent = worker_runtime.WorkerEvent;
const AgentRuntimeDeps = runtime_deps.AgentRuntimeDeps;
const Config = runtime_config.Config;
const ToolExecutionResult = runtime_tool_contracts.ToolExecutionResult;
const ToolExecutionRequest = runtime_tool_contracts.ToolExecutionRequest;
const DiffEntryPayload = runtime_tool_contracts.DiffEntryPayload;
const SecondaryPublicationReport = runtime_tool_contracts.SecondaryPublicationReport;

pub const vision_agent_test_tools = [_]tool_dispatch.Tool{builtin_tools.vision};

pub const VisionAgentToolRuntime = struct {
    alloc: Allocator,
    workspace_root: []const u8 = "/tmp/workspace",
    session_id: ?[]const u8 = null,
    agent_stream_provider: agent_stream_provider.Provider = agent_stream_provider.unavailable_provider,
    result_allocator_override: ?Allocator = null,
    execution_count: usize = 0,
    result_count: usize = 0,
    worker: worker_runtime.WorkerRuntime = .{},
    session: session_runtime.SessionRuntime = .{ .max_history_turns = 8 },

    pub fn deinit(self: *VisionAgentToolRuntime) void {
        self.worker.deinit(self.alloc);
        self.session.deinit(self.alloc);
    }

    pub fn delegate(self: *VisionAgentToolRuntime) ExecuteDelegate {
        return .{
            .ctx = self,
            .run = execute,
            .set_agent_stream_provider = setAgentStreamProvider,
        };
    }

    fn setAgentStreamProvider(raw: *anyopaque, provider: agent_stream_provider.Provider) void {
        const self: *VisionAgentToolRuntime = @ptrCast(@alignCast(raw));
        self.agent_stream_provider = provider;
    }

    fn execute(raw: *anyopaque, request: ToolExecutionRequest) !ToolExecutionResult {
        const self: *VisionAgentToolRuntime = @ptrCast(@alignCast(raw));
        self.execution_count += 1;
        var effective_request = request;
        effective_request.result_allocator = self.result_allocator_override orelse
            request.result_allocator;
        const result = try tool_runtime.executeToolCallAuthorized(
            self.context(),
            effective_request,
        );
        self.result_count += 1;
        return result;
    }

    fn context(self: *VisionAgentToolRuntime) tool_runtime.Context {
        return .{
            .workspace_root = self.workspace_root,
            .ignored_list_entries = &.{},
            .max_list_entries = 100,
            .max_read_file_lines = 400,
            .max_read_file_line_len = 2000,
            .max_command_output_bytes = 64 * 1024,
            .agent_settings = .{ .max_tool_result_bytes = 64 * 1024 },
            .api_key = "key",
            .agent_stream_provider = self.agent_stream_provider,
            .model = "anthropic/claude-opus-4.6",
            .gateway_retry_count = 1,
            .gateway_chat_url = "https://example.invalid",
            .agent_step_limit = 8,
            .tool_registry = .{ .tools = vision_agent_test_tools[0..] },
            .permission_mode = .ask,
            .permission_grants = &.{},
            .permission_rules = .{},
            .worker = &self.worker,
            .session = &self.session,
            .session_allocator = self.alloc,
            .context_limits = .{ .image_adapter_output_bytes = .{
                .value = .{ .bytes = 64 * 1024 },
                .source = .command_line,
            } },
            .context_registry = .{ .default_provider = builtin_context.provider },
            .lifecycle_scope = .{
                .kind = .interactive,
                .workspace_root = self.workspace_root,
                .session_id = self.session_id,
            },
            .output_chunk_ctx = undefined,
            .on_output_chunk = discardVisionToolOutput,
        };
    }
};

fn discardVisionToolOutput(
    _: *anyopaque,
    _: ?types.ToolLifecycleId,
    _: command_output_content.Stream,
    _: []const u8,
) anyerror!void {}

pub const test_tools = [_]tool_dispatch.Tool{
    builtin_tools.glob_files,
    builtin_tools.grep_files,
    builtin_tools.read_file,
    builtin_tools.write_file,
    builtin_tools.edit_file,
    builtin_tools.web_fetch,
    builtin_tools.web_search,
    builtin_tools.shell,
    builtin_tools.install_skill,
    builtin_tools.subagent,
    builtin_tools.toolbox,
    builtin_tools.ask_user_question,
    builtin_tools.read_tool_result,
};
const test_tool_registry = tool_dispatch.Registry{ .tools = test_tools[0..] };

fn testExecutionAuthority(call: ToolCall) command_admission.ToolExecutionAuthority {
    if (!std.mem.eql(u8, call.name, "shell")) return .ordinary;
    if (std.mem.find(u8, call.arguments_json, "\"action\":\"run\"") == null) {
        return .ordinary;
    }
    return .{ .run_command = .{ .shell_allowed = .{
        .fingerprint = .{
            .command = call.arguments_json,
            .resolved_cwd = "",
            .target_os = builtin.target.os.tag,
        },
        .source = .interactive_once,
    } } };
}

pub const FakeCompletion = struct {
    status: std.http.Status = .ok,
    daily_limit: bool = false,
    needs_account_change: bool = false,
    err_body: ?[]const u8 = null,
    failure_schema: ?[]const u8 = null,
    failure_request_shape: ?[]const u8 = null,
    renews_credential_on_replay: bool = false,
    retry_after_seconds: ?u64 = null,
    pre_admission_error: ?anyerror = null,
    pre_send_error: ?anyerror = null,
    stream_error: ?anyerror = null,
    /// Recorded with `stream_error`, as a custom connection records the
    /// wait its own bound ended.
    expired_wait: ?agent_stream_provider.ExpiredWait = null,
    stream_error_after_chunks: ?anyerror = null,
    stream_error_after_tool_starts: ?anyerror = null,
    chunks: []const []const u8 = &.{},
    /// How many reasoning blocks start, with no text, before the reasoning chunks.
    reasoning_starts: usize = 0,
    reasoning_chunks: []const []const u8 = &.{},
    content: ?[]const u8 = null,
    provider_state_json: ?[]const u8 = null,
    tool_calls: []const ToolCall = &.{},
    streamed_tool_starts: []const ToolCall = &.{},
    /// Provider-run calls whose final results stream in after the starts.
    streamed_provider_results: []const ToolCall = &.{},
    /// Text the reply streams after its tool starts and provider results.
    chunks_after_tool_starts: []const []const u8 = &.{},
    /// Typed once that text streamed, before the reply ends.
    steer_after_tool_starts: ?*StreamSteer = null,
    provider_result_identity_failure: ?types.ProviderResultIdentityFailure = null,
    provider_failure_cause: ?types.ProviderFailureCause = null,
    provider_failure_detail: ?[]const u8 = null,
    finish_reason: ?types.ProviderFinishReason = null,
    /// The provider's own stop reason, such as Gemini's MALFORMED_FUNCTION_CALL.
    finish_reason_raw: []const u8 = "",
    omit_finish: bool = false,
    usage: types.Usage = .{},
    initial_input_tokens: ?u64 = null,
    generation_id: ?[]const u8 = null,
    /// The model the reply names, when it names one (`config/served_model.zig`).
    served_model: ?[]const u8 = null,
    /// AI Gateway credit paid for the reply because the Token Pass is used up.
    token_pass_used_up: bool = false,
    delivery_ambiguous: bool = false,
    cancel_before_output: bool = false,
    cancel_after_chunks: bool = false,
    cancel_during_tool_stream: bool = false,
    /// Confirmed price receipt kept on `attempt_evidence.stopped_receipt` when
    /// `stream_error_after_chunks` ends the stream.
    stopped_receipt: ?session_usage.Receipt = null,
    repetition_fingerprint: ?[32]u8 = null,
    /// Set while this request is on the wire, before its answer, as when
    /// the user signs in during a resend.
    set_before_answer: ?*std.atomic.Value(bool) = null,
};

/// Fails a model request whose prompt ends on an assistant message, and one the
/// runtime had to continue unless the test expects that repair.
pub fn expectReplyablePromptTail(alloc: Allocator, payload: []const u8, allow_continuation: bool) !void {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, payload, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const prompt = parsed.value.object.get("prompt") orelse return;
    if (prompt != .array or prompt.array.items.len == 0) return;
    const tail = prompt.array.items[prompt.array.items.len - 1];
    if (tail != .object) return;
    const role = tail.object.get("role") orelse return;
    if (role != .string) return;
    if (std.mem.eql(u8, role.string, "assistant")) return error.TestAssistantPrefillRequest;
    if (allow_continuation or !std.mem.eql(u8, role.string, "user")) return;
    const content = tail.object.get("content") orelse return;
    if (content != .array or content.array.items.len != 1 or content.array.items[0] != .object) return;
    const text = content.array.items[0].object.get("text") orelse return;
    if (text == .string and std.mem.eql(u8, text.string, runtime_orchestrator.assistant_tail_continuation_prompt)) {
        return error.TestAssistantTailContinued;
    }
}

/// Admits `text` into `worker` the way the terminal admits a prompt typed
/// while a turn runs; `image` attaches a screenshot, so the prompt cannot
/// join the turn. The worker owns the prompt once it takes it.
fn admitTypedPrompt(alloc: Allocator, worker: *worker_runtime.WorkerRuntime, text: []const u8, image: bool) !void {
    const prompt_text = try alloc.dupe(u8, text);
    errdefer alloc.free(prompt_text);
    const model = try alloc.dupe(u8, "provider/model");
    errdefer alloc.free(model);
    const api_key = try alloc.dupe(u8, "key");
    errdefer alloc.free(api_key);
    const history = try alloc.alloc(types.HistoryTurn, 0);
    errdefer alloc.free(history);
    const grants = try alloc.alloc(types.PermissionGrant, 0);
    errdefer alloc.free(grants);
    const images = try alloc.alloc(types.ImageAttachment, @intFromBool(image));
    errdefer alloc.free(images);
    if (image) {
        const path = try alloc.dupe(u8, "/tmp/steering.png");
        errdefer alloc.free(path);
        images[0] = .{ .path = path, .media_type = try alloc.dupe(u8, "image/png") };
    }
    errdefer for (images) |attachment| {
        alloc.free(attachment.path);
        alloc.free(attachment.media_type);
    };
    try worker.admitInteractivePrompt(alloc, .{
        .author = .user,
        .prompt = prompt_text,
        .images = images,
        .model = model,
        .api_key = api_key,
        .permission_mode = .auto,
        .history = history,
        .grants = grants,
    });
}

/// A prompt the person types into `worker` once, while a reply streams,
/// right after the reply's tool starts and provider results
/// (`FakeCompletion.steer_after_tool_starts`).
pub const StreamSteer = struct {
    alloc: Allocator,
    worker: *worker_runtime.WorkerRuntime,
    text: []const u8,
    image: bool = false,
    admitted: bool = false,
    /// Whether the worker read the turn as working on a step's tools as it came.
    in_tools_phase: bool = false,
    /// Whether its admission asked the turn to stop at once.
    cut_short: bool = false,

    fn admit(self: *StreamSteer) !void {
        if (self.admitted) return;
        self.admitted = true;
        self.in_tools_phase = self.worker.tool_phase_step_id != null;
        try admitTypedPrompt(self.alloc, self.worker, self.text, self.image);
        self.cut_short = self.worker.isCancelRequested();
    }
};

pub const FakeGateway = struct {
    alloc: Allocator,
    completions: []const FakeCompletion,
    index: usize = 0,
    request_bodies: std.ArrayList([]u8) = .empty,
    request_models: std.ArrayList([]u8) = .empty,
    request_api_keys: std.ArrayList([]u8) = .empty,
    /// The Vercel team each request sent, null for none.
    request_teams: std.ArrayList(?[]u8) = .empty,
    request_session_ids: std.ArrayList(?[]u8) = .empty,
    admitted_requests: usize = 0,
    /// Requests whose first byte the turn let go (`DeliveryCertainty.beginDelivery`).
    delivered_requests: usize = 0,
    observe_request: ?*const fn (agent_stream_provider.ModelRequest) anyerror!void = null,
    /// Notes each request it takes in this fake's `send_order`.
    send_order_to: ?*FakeAgentRuntimeDeps = null,
    /// A continued tail means history projection ended on an assistant
    /// message. Only tests of that repair may accept it.
    allow_assistant_tail_continuation: bool = false,
    /// A provider compaction request sends the start of the conversation,
    /// which ends on a reply; the compaction option is what it asks for.
    /// Only tests that answer one with a block may accept it.
    allow_compaction_reply_tail: bool = false,
    /// False builds each request as the custom connections and the direct
    /// routes do, without looking at the cancel; the Gateway's own build
    /// returns `error.Cancelled` once the cancel is set.
    build_sees_cancel: bool = true,
    /// Requests built, by a build that ignores the cancel, after the cancel was set.
    builds_after_cancel: usize = 0,
    /// The person cancels once, while the first request after this many
    /// requests is built; the Gateway's build then sees the cancel, unless
    /// `build_sees_cancel` is false.
    cancel_build_after_requests: ?usize = null,
    /// The person cancels once, during the first build whose body holds this
    /// text, such as the rebuild that leaves an image out; that build sees
    /// the cancel.
    cancel_at_build_with: ?[]const u8 = null,

    pub fn init(alloc: Allocator, completions: []const FakeCompletion) FakeGateway {
        return .{ .alloc = alloc, .completions = completions };
    }

    pub fn deinit(self: *FakeGateway) void {
        for (self.request_bodies.items) |body| self.alloc.free(body);
        self.request_bodies.deinit(self.alloc);
        for (self.request_models.items) |model| self.alloc.free(model);
        self.request_models.deinit(self.alloc);
        for (self.request_api_keys.items) |api_key| self.alloc.free(api_key);
        self.request_api_keys.deinit(self.alloc);
        for (self.request_teams.items) |team| if (team) |value| self.alloc.free(value);
        self.request_teams.deinit(self.alloc);
        for (self.request_session_ids.items) |session_id| {
            if (session_id) |id| self.alloc.free(id);
        }
        self.request_session_ids.deinit(self.alloc);
    }

    pub fn provider(self: *FakeGateway) agent_stream_provider.Provider {
        var result = builtin_gateway.agent_stream_provider;
        result.context = self;
        result.stream_fn = fakeGatewayStream;
        if (!self.build_sees_cancel) result.build_request_fn = buildIgnoringCancel;
        if (self.cancel_build_after_requests != null or self.cancel_at_build_with != null) result.build_request_fn = buildCancelling;
        return result;
    }

    fn buildCancelling(raw: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.RequestData) anyerror![]u8 {
        const self: *FakeGateway = @ptrCast(@alignCast(raw.?));
        if (self.cancel_build_after_requests) |after| if (self.request_bodies.items.len >= after) {
            self.cancel_build_after_requests = null;
            request.budget.?.cancel_flag.?.store(true, .seq_cst);
        };
        const body = if (self.build_sees_cancel)
            try builtin_gateway.buildAgentRequest(alloc, request)
        else
            try buildIgnoringCancel(raw, alloc, request);
        if (self.cancel_at_build_with) |text| if (std.mem.find(u8, body, text) != null) {
            self.cancel_at_build_with = null;
            request.budget.?.cancel_flag.?.store(true, .seq_cst);
            alloc.free(body);
            return error.Cancelled;
        };
        return body;
    }

    fn buildIgnoringCancel(raw: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.RequestData) anyerror![]u8 {
        const self: *FakeGateway = @ptrCast(@alignCast(raw.?));
        if (request.budget) |budget| if (budget.cancel_flag) |flag| if (flag.load(.seq_cst)) {
            self.builds_after_cancel += 1;
        };
        var unchecked = request;
        unchecked.budget = null;
        return builtin_gateway.buildAgentRequest(alloc, unchecked);
    }

    fn stream(
        self: *FakeGateway,
        alloc: Allocator,
        request: agent_stream_provider.ModelRequest,
    ) !agent_stream_provider.Result {
        // The fake stands for the provider and its transport, so it holds
        // once a close saved, as every real request holds where it opens
        // (`net_proxy.open`).
        close_latch.holdWhileClosing("request");
        if (self.observe_request) |observe| try observe(request);
        if (self.send_order_to) |hooks| hooks.noteSendOrder('R');
        const payload = request.prepared_request_body orelse
            try builtin_gateway.buildAgentRequest(alloc, request.data());
        defer if (request.prepared_request_body == null) alloc.free(payload);
        if (!(self.allow_compaction_reply_tail and request.purpose == .compaction)) {
            try expectReplyablePromptTail(alloc, payload, self.allow_assistant_tail_continuation);
        }
        try self.request_bodies.append(self.alloc, try self.alloc.dupe(u8, payload));
        try self.request_models.append(self.alloc, try self.alloc.dupe(u8, request.model));
        try self.request_api_keys.append(self.alloc, try self.alloc.dupe(u8, request.credential.secret() orelse ""));
        // Each copy is the list's once it is in it, so a request that then
        // fails frees it only at `deinit`.
        {
            const team = if (request.credential.tenant()) |value| try self.alloc.dupe(u8, value) else null;
            errdefer if (team) |value| self.alloc.free(value);
            try self.request_teams.append(self.alloc, team);
        }
        {
            const session_id = if (request.session_id) |id| try self.alloc.dupe(u8, id) else null;
            errdefer if (session_id) |id| self.alloc.free(id);
            try self.request_session_ids.append(self.alloc, session_id);
        }
        if (self.index >= self.completions.len) return error.TestUnexpectedGatewayRequest;
        const completion = self.completions[self.index];
        self.index += 1;
        if (completion.set_before_answer) |flag| flag.store(true, .seq_cst);
        if (completion.pre_admission_error) |err| return err;
        try request.admission.admit();
        self.admitted_requests += 1;

        if (completion.pre_send_error) |err| {
            recordNetworkFailureEvidence(request, err);
            return err;
        }
        if (!request.delivery.beginDelivery()) return error.Cancelled;
        self.delivered_requests += 1;

        if (completion.stream_error) |err| {
            recordNetworkFailureEvidence(request, err);
            request.attempt_evidence.expired_wait = completion.expired_wait;
            return err;
        }

        if (completion.cancel_before_output) {
            request.cancel_flag.store(true, .seq_cst);
            return .{ .completed = .{} };
        }

        for (0..completion.reasoning_starts) |_| request.events.emit(.reasoning_started);
        for (completion.reasoning_chunks) |chunk| request.events.emit(.{ .reasoning_delta = chunk });
        for (completion.chunks) |chunk| {
            request.events.emit(.{ .content_delta = chunk });
        }
        if (completion.cancel_after_chunks) request.cancel_flag.store(true, .seq_cst);
        if (completion.stream_error_after_chunks) |err| {
            if (completion.stopped_receipt) |receipt| request.attempt_evidence.stopped_receipt = receipt;
            request.attempt_evidence.repetition_fingerprint = completion.repetition_fingerprint;
            recordNetworkFailureEvidence(request, err);
            return err;
        }
        for (completion.streamed_tool_starts) |call| {
            request.events.emit(.{ .tool_started = .{ .id = call.id, .name = call.name, .provider_executed = call.provenance == .provider_executed } });
        }
        for (completion.streamed_provider_results) |call| request.events.emit(.{ .provider_tool_result = call });
        for (completion.chunks_after_tool_starts) |chunk| request.events.emit(.{ .content_delta = chunk });
        if (completion.steer_after_tool_starts) |steer| try steer.admit();
        if (completion.stream_error_after_tool_starts) |err| {
            recordNetworkFailureEvidence(request, err);
            return err;
        }
        if (completion.cancel_during_tool_stream) {
            request.cancel_flag.store(true, .seq_cst);
            return error.Cancelled;
        }
        if (completion.status != .ok) {
            const err_body = if (completion.err_body) |body| try alloc.dupe(u8, body) else null;
            errdefer if (err_body) |value| alloc.free(value);
            const failure_schema = if (completion.failure_schema) |value| try alloc.dupe(u8, value) else null;
            errdefer if (failure_schema) |value| alloc.free(value);
            const failure_request_shape = if (completion.failure_request_shape) |value| try alloc.dupe(u8, value) else null;
            return .{ .failed = .{
                .kind = gateway_client.httpFailureKind(alloc, .fromHttpStatus(completion.status), err_body),
                .daily_limit = completion.daily_limit,
                .needs_account_change = completion.needs_account_change,
                .http_status = completion.status,
                .detail = err_body,
                .retry_after_seconds = completion.retry_after_seconds,
                .diagnostics = .{
                    .schema = failure_schema,
                    .request_shape = failure_request_shape,
                },
                .renews_credential_on_replay = completion.renews_credential_on_replay,
                .ownership = .owned,
            } };
        }

        return .{ .completed = .{
            .completion = .{
                .content = completion.content,
                .provider_state_json = completion.provider_state_json,
                .tool_calls = completion.tool_calls,
                .provider_result_identity_failure = completion.provider_result_identity_failure,
                .provider_failure_cause = completion.provider_failure_cause,
                .provider_failure_detail = completion.provider_failure_detail,
                .delivery_ambiguous = completion.delivery_ambiguous,
                .finish_reason = if (completion.omit_finish)
                    null
                else
                    completion.finish_reason orelse if (completion.tool_calls.len > 0) .tool_calls else .stop,
                .finish_reason_raw = types.ProviderFinishRaw.init(completion.finish_reason_raw),
                .usage = completion.usage,
                .initial_input_tokens = completion.initial_input_tokens,
                .generation_id = completion.generation_id,
                .served_model = completion.served_model,
                .token_pass_used_up = completion.token_pass_used_up,
            },
        } };
    }

    /// The production classification, recorded as `src/builtins/gateway.zig`
    /// records it for the real gateway.
    fn recordNetworkFailureEvidence(
        request: agent_stream_provider.ModelRequest,
        err: anyerror,
    ) void {
        request.attempt_evidence.network_failure = gateway_client.networkFailureEvidence(
            err,
            request.delivery.load(),
        );
    }
};

pub const ModelCapabilityOverride = struct {
    model: []const u8,
    capabilities: model_capabilities.Capabilities,
};

fn fakeGatewayStream(
    context: ?*anyopaque,
    alloc: Allocator,
    request: agent_stream_provider.ModelRequest,
) !agent_stream_provider.Result {
    const gateway: *FakeGateway = @ptrCast(@alignCast(context.?));
    return gateway.stream(alloc, request);
}

pub const FakeExecPlan = union(enum) {
    result: ToolExecutionResult,
    err: anyerror,
};

pub const ExecuteDelegate = struct {
    ctx: *anyopaque,
    run: *const fn (*anyopaque, ToolExecutionRequest) anyerror!ToolExecutionResult,
    set_agent_stream_provider: ?*const fn (*anyopaque, agent_stream_provider.Provider) void = null,
};

const PermissionRequestOverride = struct {
    context: *anyopaque,
    request_fn: *const fn (
        *anyopaque,
        Allocator,
        ToolCall,
        permission_auto_classifier.ReviewTurnContext,
        PermissionMode,
        []const PermissionGrant,
        ?runtime_tool_contracts.LiveToolAuthority,
        ?runtime_tool_contracts.LivePermissionRevalidation,
        []const []const u8,
    ) anyerror!command_admission.PermissionOutcome,
};

pub const ToolExecutionOverride = struct {
    context: *anyopaque,
    execute_fn: *const fn (
        *anyopaque,
        ToolExecutionRequest,
    ) anyerror!ToolExecutionResult,
};

fn captureReviewAuthority(
    alloc: Allocator,
    review_turn: permission_auto_classifier.ReviewTurnContext,
) ![]u8 {
    var captured: std.ArrayList(u8) = .empty;
    errdefer captured.deinit(alloc);
    if (review_turn.trusted_root_context.len > 0) {
        try captured.appendSlice(alloc, review_turn.trusted_root_context);
        if (!std.mem.endsWith(u8, review_turn.trusted_root_context, "\n")) {
            try captured.append(alloc, '\n');
        }
    }
    return captured.toOwnedSlice(alloc);
}

pub const FakeAgentRuntimeDeps = struct {
    pub const SteeringEntry = struct {
        text: []const u8,
        author: worker_runtime.MessageAuthor,
    };

    pub const SteeringBatch = struct {
        take_at: usize,
        messages: []const SteeringEntry,
    };

    alloc: Allocator,
    /// `AgentRuntimeDeps.turn_failure_told`.
    turn_failure_told: bool = false,
    agent_stream_provider: agent_stream_provider.Provider = agent_stream_provider.unavailable_provider,
    live_tool_authority: ?runtime_deps.LiveToolAuthorityProvider = null,
    tool_activity_recorder: ?runtime_deps.ToolActivityRecorder = null,
    tool_registry: tool_dispatch.Registry = test_tool_registry,
    context_registry: ?context_contract.Registry = null,
    context_enabled: bool = false,
    image_folder_rules: bool = false,
    root_permission_mode: ?PermissionMode = null,
    cache_warmer: ?*cache_warmer.Warmer = null,
    /// The error `push_event` returns after it frees the event, as a host
    /// whose queue is out of memory does.
    push_event_error: ?anyerror = null,
    /// Records each usage the agent loop saves, as a saved session would.
    record_usages: bool = false,
    recorded_usages: std.ArrayList(types.Usage) = .empty,
    /// Usage reports sent to `deps.report_usage` (the context meter path).
    reported_usages: std.ArrayList(types.Usage) = .empty,
    /// Who billed each recorded reply, its strings owned, or null for usage
    /// tied to no request.
    recorded_sources: std.ArrayList(?session_usage.Source) = .empty,
    validation_mcp_runtime_generation: ?u64 = null,
    validation_mcp_tool_name: ?[]const u8 = null,
    execute_mutex: std.Io.Mutex = .init,
    log: std.ArrayList([]u8) = .empty,
    texts: std.ArrayList([]u8) = .empty,
    assistant_sources: std.ArrayList([]u8) = .empty,
    /// For each `answer_break`, how many `assistant_sources` came before it.
    answer_break_at: std.ArrayList(usize) = .empty,
    system_notices: std.ArrayList([]u8) = .empty,
    /// Notices the core pushes as session notices, such as an effort the
    /// model does not offer. The CLI shows each one as a system notice.
    session_notices: std.ArrayList([]u8) = .empty,
    /// The topic of each session notice, in the same order.
    session_notice_topics: std.ArrayList([]u8) = .empty,
    interactive_notices: std.ArrayList(types.SemanticNotice) = .empty,
    context_notices: std.ArrayList([]u8) = .empty,
    route_recovery_statuses: std.ArrayList(types.RouteRecoveryStatus) = .empty,
    saved_route_recovery_statuses: std.ArrayList(types.RouteRecoveryStatus) = .empty,
    permission_names: std.ArrayList([]u8) = .empty,
    permission_call_ids: std.ArrayList([]u8) = .empty,
    permission_user_intent_contexts: std.ArrayList([]u8) = .empty,
    permission_review_models: std.ArrayList([]u8) = .empty,
    permission_review_target_call_ids: std.ArrayList([]u8) = .empty,
    permission_review_origins: std.ArrayList(permission_auto_classifier.ReviewOrigin) = .empty,
    permission_review_root_authority_counts: std.ArrayList(usize) = .empty,
    permission_review_feedback_counts: std.ArrayList(usize) = .empty,
    permission_review_pending_call_counts: std.ArrayList(usize) = .empty,
    executed_names: std.ArrayList([]u8) = .empty,
    executed_call_ids: std.ArrayList([]u8) = .empty,
    rejected_names: std.ArrayList([]u8) = .empty,
    failed_names: std.ArrayList([]u8) = .empty,
    /// The text each rejected or failed record shows, as ACP's
    /// `tool_call_update` does: the display text, else the model's.
    rejected_shown: std.ArrayList([]u8) = .empty,
    failed_shown: std.ArrayList([]u8) = .empty,
    inner_usage_names: std.ArrayList([]u8) = .empty,
    inner_usages: std.ArrayList(types.ToolUsage) = .empty,
    validated_names: std.ArrayList([]u8) = .empty,
    availability_checked_names: std.ArrayList([]u8) = .empty,
    execution_classification_complete: std.ArrayList(bool) = .empty,
    execution_mcp_runtime_generations: std.ArrayList(?u64) = .empty,
    last_validated_arguments: ?[]u8 = null,
    last_permission_arguments: ?[]u8 = null,
    last_executed_arguments: ?[]u8 = null,
    last_permission_credential: ?[]u8 = null,
    last_execute_credential: ?[]u8 = null,
    last_execute_root_user_intent_context: ?[]u8 = null,
    last_execute_root_user_messages: std.ArrayList([]u8) = .empty,
    last_execute_root_user_evidence_complete: bool = false,
    last_execute_permission_mode: ?PermissionMode = null,
    propagated_grants: std.ArrayList(PermissionGrant) = .empty,
    event_grants: std.ArrayList(PermissionGrant) = .empty,
    /// Makes the shell approval epoch advance once, after the first answer and
    /// before the grant that answer keeps is recorded.
    refresh_before_record: bool = false,
    refresh_count: usize = 0,
    last_execute_grants: std.ArrayList(PermissionGrant) = .empty,
    last_live_authority_generation: ?u64 = null,
    last_live_authority_tool_count: usize = 0,
    last_live_authority_integration_count: usize = 0,
    last_live_authority_rule_count: usize = 0,
    last_live_authority_grant_count: usize = 0,
    last_frozen_file_grants: std.ArrayList(PermissionGrant) = .empty,
    permission_decisions: []const ToolPermissionDecision = &.{},
    permission_auto_review_results: []const ?permission_auto_classifier.Result = &.{},
    permission_denial_reasons: []const types.ToolPermissionDenialReason = &.{},
    permission_feedback: []const []const u8 = &.{},
    permission_errors: []const ?anyerror = &.{},
    permission_human_approvals: []const command_admission.HumanApprovalProvenance = &.{},
    permission_request_override: ?PermissionRequestOverride = null,
    /// When true, `recordUsage` appends `'U'` to `send_order` for ordering checks.
    note_usage_in_send_order: bool = false,
    validate_tool_call_texts_override: ?*const fn (ctx: *anyopaque, arena: Allocator, call: ToolCall) anyerror!runtime_tool_contracts.ToolCallValidationTexts = null,
    permission_wait_index: ?usize = null,
    permission_waiting: ?*std.atomic.Value(bool) = null,
    permission_release: ?*std.atomic.Value(bool) = null,
    tool_execution_override: ?ToolExecutionOverride = null,
    catalog_failure: ?model_catalog.FailureCategory = null,
    permission_failure_names: []const []const u8 = &.{},
    permission_index: usize = 0,
    exec_plans: []const FakeExecPlan = &.{},
    execute_delegate: ?ExecuteDelegate = null,
    exec_index: usize = 0,
    /// Set to true when a tool runs, as Ctrl+G during a step does.
    set_on_exec: ?*std.atomic.Value(bool) = null,
    successful_effect_count: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    execute_timeout_started_ms: std.ArrayList(?i64) = .empty,
    permission_target: []const u8 = "/tmp/workspace/file.txt",
    resolve_permission_target: bool = false,
    tool_display_target: ?[]const u8 = null,
    tool_display_target_after_execute: ?[]const u8 = null,
    tool_display_target_resolve_count: usize = 0,
    swap_link_on_permission: ?[]const u8 = null,
    swap_link_target_on_permission: ?[]const u8 = null,
    swap_link_on_execute_name: ?[]const u8 = null,
    swap_link_on_execute: ?[]const u8 = null,
    swap_link_target_on_execute: ?[]const u8 = null,
    create_file_on_execute_name: ?[]const u8 = null,
    create_file_on_execute_path: ?[]const u8 = null,
    create_file_on_execute_content: []const u8 = "",
    static_context_text: ?[]const u8 = null,
    runtime_context_text: ?[]const u8 = null,
    runtime_context_texts: []const []const u8 = &.{},
    runtime_context_index: usize = 0,
    runtime_context_error: ?anyerror = null,
    last_execute_grant_count: usize = 0,
    command_complete_count: usize = 0,
    route_recovery_clear_count: usize = 0,
    model_calls: std.ArrayList(types.ModelCallRecord) = .empty,
    finish_event_count: usize = 0,
    finish_event_attempt_count: usize = 0,
    finish_event_error: ?anyerror = null,
    finalization_count: usize = 0,
    finalized_turn_id: u64 = 0,
    finalized_outcome: ?types.TurnPresentationOutcome = null,
    finalized_disposition: ?types.ProviderCompletionDisposition = null,
    finalized_failure: ?types.ModelFailureDiagnostic = null,
    finalization_error: ?anyerror = null,
    /// When set, the host stops steering-detached commands, and this is
    /// its answer to whether an interrupted turn was cancelled by the user.
    /// Both hooks write to `log`.
    steering_detached_explicit_cancel: ?bool = null,
    terminal_lease_cleanup_ids: std.ArrayList([]u8) = .empty,
    terminal_lease_cleanup_errors: []const ?anyerror = &.{},
    terminal_lease_cleanup_index: usize = 0,
    finish_assistant_text: ?[]u8 = null,
    finish_presentation_text: ?[]u8 = null,
    finish_user_input_id: ?u64 = null,
    finish_summary: ?types.TurnSummary = null,
    finish_projection: ?types.FinishedPromptProjection = null,
    finish_terminal_outcome: ?types.TurnPresentationOutcome = null,
    finish_synthetic_empty: ?types.SyntheticEmpty = null,
    history_assistant_text: ?[]u8 = null,
    history_propagation_count: usize = 0,
    history_propagation_error: ?anyerror = null,
    background_history_log_path: ?[]u8 = null,
    background_event_log_path: ?[]u8 = null,
    history_turns: std.ArrayList(HistoryTurn) = .empty,
    compaction_prefixes: std.ArrayList(?HistoryTurn) = .empty,
    interrupted_history_count: usize = 0,
    interrupted_event_count: usize = 0,
    interrupted_tool_name: ?[]u8 = null,
    http_status: ?std.http.Status = null,
    http_detail: ?[]u8 = null,
    http_credential_source: ?types.CredentialSource = null,
    diff_count: usize = 0,
    diff_preview: ?[]u8 = null,
    token_updates: std.ArrayList(types.TurnTokenProgress) = .empty,
    /// Every turn phase the runtime published, in order.
    turn_phases: std.ArrayList(types.TurnPhase) = .empty,
    lifecycle_events: std.ArrayList(types.ToolLifecycleEvent) = .empty,
    cancel_on_text: ?*std.atomic.Value(bool) = null,
    cancel_on_text_match: ?[]const u8 = null,
    /// Sets the turn's cancel flag when the context meter reports usage.
    cancel_on_usage: ?*std.atomic.Value(bool) = null,
    cancel_on_auto_retry_status: ?*std.atomic.Value(bool) = null,
    cancel_on_auto_retry_attempt: ?usize = null,
    /// Presses Enter (sets the flag) when a request waits for the user.
    continue_on_need_user: ?*std.atomic.Value(bool) = null,
    /// With `continue_on_need_user`: only a wait whose wording holds this.
    continue_on_need_user_text: ?[]const u8 = null,
    /// Picks `continue_model` (sets the flag) when a request waits for the
    /// user and the wait's wording holds `pick_on_need_user_text`, as the
    /// view's picker does (`session_commands.zig` continueWaitingRequest).
    pick_on_need_user: ?*std.atomic.Value(bool) = null,
    pick_on_need_user_text: ?[]const u8 = null,
    /// Sequence of replacement models picked for root missing-model waits.
    missing_model_picks: []const []const u8 = &.{},
    missing_model_pick_index: usize = 0,
    missing_model_wait_gen: u64 = 0,
    missing_model_wait_active_gen: u64 = 0,
    missing_model_wait_sets: usize = 0,
    missing_model_selected: ?[]const u8 = null,
    missing_model_selected_gen: u64 = 0,
    missing_model_force_stale_gen: bool = false,
    /// The effort and speed each missing-model pick carries; null keeps the
    /// request's own.
    missing_model_settings: ?runtime_deps.PickedSettings = null,
    /// Picks the next of `missing_model_picks` for the open missing-model
    /// wait as soon as its error notice shows, as a person who picks at once
    /// does, and sets the flag: before fx reports the failure to the
    /// recovery module. Needs `enable_interactive_notices`.
    pick_at_error_notice: ?*std.atomic.Value(bool) = null,
    /// Presses Esc (sets the flag) when a wait for the user shows while a
    /// pick claimed for it has no answer left in `pick_at_error_notice`'s
    /// flag: nothing could end that wait but Esc.
    cancel_on_stranded_pick: ?*std.atomic.Value(bool) = null,
    /// Presses Esc (sets the flag) when a request waits for the user.
    cancel_on_need_user: ?*std.atomic.Value(bool) = null,
    /// With `cancel_on_need_user`: only a wait whose status names this many
    /// sends so far and whose wording holds `cancel_on_need_user_text`.
    cancel_on_need_user_attempt: ?usize = null,
    cancel_on_need_user_text: ?[]const u8 = null,
    /// What the host's cancel decided the turn's "Cancelled" line asks
    /// (`AgentRuntimeDeps.cancel_question`); null leaves the hook unset.
    cancel_question: ?types.CancelQuestion = null,
    /// The host's instrumentation, which sees each step start.
    observer: ?*runtime_observation.Observer = null,
    /// Closes the sign-in (sets the flag) when a request waits for one.
    sign_in_closed_on_sign_in_wait: ?*std.atomic.Value(bool) = null,
    /// Records prompts handed back to the composer.
    record_restored_prompt: bool = false,
    cancel_on_permission: ?*std.atomic.Value(bool) = null,
    cancel_on_permission_name: ?[]const u8 = null,
    cancel_on_execute: ?*std.atomic.Value(bool) = null,
    cancel_on_execute_name: ?[]const u8 = null,
    cancel_on_execute_index: ?usize = null,
    cancel_on_execute_delay_ms: u64 = 0,
    ordinary_cancel_on_execute_name: ?[]const u8 = null,
    /// A one-thread host's pulse, such as the browser terminal's.
    cooperative_transport_pulse: ?agent_stream_provider.CooperativePulse = null,
    session_context: ?*session_runtime.SessionRuntime = null,
    validation_not_registered_names: []const []const u8 = &.{},
    validation_failure_names: []const []const u8 = &.{},
    validation_results: []const ?[]const u8 = &.{},
    validation_result_index: usize = 0,
    validation_error: ?anyerror = null,
    availability_failure_names: []const []const u8 = &.{},
    workspace_root: []const u8 = "/tmp/workspace",
    committed_publication_report: SecondaryPublicationReport = .{
        .diff = .published,
        .tracker = .published,
    },
    stream_output_token_error: ?anyerror = null,
    fail_status_finished: bool = false,
    command_replay_output: ?[]const u8 = null,
    command_replay_capability: ?*session_child_store.SessionChildCapability = null,
    last_file_request_allocators_distinct: bool = false,
    /// Answers to the out-of-credits picker, in order; past the end it cancels.
    out_of_credits_choices: []const runtime_deps.OutOfCreditsChoice = &.{},
    out_of_credits_index: usize = 0,
    out_of_credits_count: usize = 0,
    /// The window closes while the out-of-credits picker is up: every
    /// request in flight is closed, as SIGHUP does, before the answer.
    close_window_at_out_of_credits: bool = false,
    /// Set as the out-of-credits card answers, as a message the person sends
    /// right then does.
    cancel_at_out_of_credits: ?*std.atomic.Value(bool) = null,
    /// The Gateway model a subagent's waiting request continues on, as the
    /// view's picker chose it; taken once. Null: the request keeps its model.
    continue_model: ?[]const u8 = null,
    /// Answers to the daily-limit picker, in order; past the end it cancels.
    daily_limit_choices: []const runtime_deps.DailyLimitChoice = &.{},
    daily_limit_index: usize = 0,
    daily_limit_count: usize = 0,
    daily_limit_last_offer_api_key: ?bool = null,
    default_model_capabilities: model_capabilities.Capabilities = .{
        .image_input_support = .non_native,
        .context_window = 1_000_000,
    },
    capability_overrides: []const ModelCapabilityOverride = &.{},
    available_capability_overrides: []const ModelCapabilityOverride = &.{},
    capability_queries: std.ArrayList([]u8) = .empty,
    cancel_on_capability_resolution: ?*std.atomic.Value(bool) = null,
    /// Set, and the question cancelled, at the first capability question only.
    cancel_first_capability_resolution: ?*std.atomic.Value(bool) = null,
    cancel_after_capability_resolution: ?*std.atomic.Value(bool) = null,
    /// The catalog goes down as the turn asks about this model, as an
    /// outage that starts after the turn began: `catalog_failure` reads
    /// `.gateway_unavailable` from then on.
    catalog_down_on_resolving: ?[]const u8 = null,
    credential_refresh_tokens: []const []const u8 = &.{},
    /// The team each refreshed token comes with, by index; past its end, or
    /// null, the refresh keeps the request's team.
    credential_refresh_teams: []const ?[]const u8 = &.{},
    credential_refresh_index: usize = 0,
    /// What `same_fx_login_account` answers; null leaves the hook unset.
    same_fx_login_account_result: ?anyerror!credentials.TurnAccountProof = null,
    /// The turn and new tokens `same_fx_login_account` was asked about, as
    /// "turn>new".
    compared_turn_tokens: std.ArrayList([]u8) = .empty,
    credential_refresh_sources: std.ArrayList(types.CredentialSource) = .empty,
    credential_refresh_modes: std.ArrayList(runtime_deps.CredentialRefreshMode) = .empty,
    /// The rejected token each refresh carried, in the order of the modes.
    credential_refresh_rejected: std.ArrayList(?[]u8) = .empty,
    credential_refresh_error: ?anyerror = null,
    /// A forced refresh finds nothing, as when the refresh token is rejected.
    credential_refresh_fail_force: bool = false,
    /// The login a `.stored` read finds, as another fx process saves one;
    /// those reads are counted here and nowhere else.
    credential_stored_token: ?[]const u8 = null,
    credential_stored_reads: usize = 0,
    /// Only this many forced refreshes work; later ones find nothing, as
    /// when the refresh token is revoked during the turn.
    credential_refresh_force_successes: ?usize = null,
    credential_refresh_force_count: usize = 0,
    last_credential_refresh_expected_account: ?[]u8 = null,
    enable_interactive_notices: bool = false,
    /// Wires `read_capabilities_for_launch_effort`, which answers with the
    /// capabilities `resolve_model_capabilities` gives and this as whether
    /// the catalog was read.
    launch_effort_catalog_read: ?bool = null,
    /// What each `settle_launch_effort` call settled, in order.
    settled_launch_efforts: std.ArrayList(model_capabilities.SettledLaunchEffort) = .empty,
    enable_recovery_checkpoint: bool = false,
    /// Wire `start_workspace_capture` and log each of its steps, and each
    /// tool the turn executes, in order in `capture_log`.
    record_workspace_capture: bool = false,
    capture_log: std.ArrayList([]u8) = .empty,
    /// How many `capture:settle` lines `capture_log` held when the turn was marked.
    settles_when_marked: ?usize = null,
    /// Keeps the recovery module's record, as a host that resumes requests
    /// does.
    enable_recovery_record: bool = false,
    /// The newest record the hook saved; null once cleared.
    recovery_record: ?[32]u8 = null,
    /// The own resend's try and cause the newest saved record went with.
    recovery_own_resend: ?types.OwnResend = null,
    recovery_record_writes: usize = 0,
    recovery_record_clears: usize = 0,
    /// The next record saves through `save_recovery_record` fail, as a
    /// write that does not land.
    recovery_record_save_failures: usize = 0,
    /// The turn has pieces on disk, so a save between sends lands.
    recovery_turn_written: bool = true,
    /// Wires `append_turn_piece` as a session log that keeps the turn open
    /// until its end (`session_log_turns`), counting the pieces it takes.
    enable_session_log: bool = false,
    session_log_pieces: usize = 0,
    /// The next pieces `append_turn_piece` takes fail, as a session log whose
    /// write does not land.
    session_log_piece_failures: usize = 0,
    /// Wires `sync_session_log`, which returns `session_sync_error` when set,
    /// once `session_syncs_before_error` syncs passed.
    enable_session_sync: bool = false,
    session_sync_error: ?anyerror = null,
    session_syncs_before_error: usize = 0,
    session_syncs: usize = 0,
    /// What reached the session, and each request, in order: `T` a turn
    /// piece, `S` a record the module saved, `Y` a sync of the log, `X` a tool
    /// the executor ran, and `R` a request the gateway took
    /// (`FakeGateway.send_order_to`).
    send_order: [64]u8 = @splat(0),
    send_order_count: usize = 0,
    /// Records the session log took with its pieces: a send's record goes in
    /// the write before that send.
    session_log_record_saves: usize = 0,
    /// Wires `save_prompt_images`, counting the saves: a session writes each
    /// prompt image before the request, which opens an image turn on disk.
    enable_prompt_image_save: bool = false,
    prompt_image_saves: usize = 0,
    /// Returned by `save_prompt_images` after it counts the save, as a host
    /// whose save fails returns it; null saves.
    prompt_image_save_error: ?anyerror = null,
    /// How many times the turn was marked as yielded (`mark_turn_yielded`).
    turn_yielded_marks: usize = 0,
    /// The host marks a yielded turn; false is a host that saves no session.
    enable_turn_yield_marks: bool = true,
    /// Returned by `mark_turn_yielded` instead of marking.
    turn_yield_mark_error: ?anyerror = null,
    /// What `hold_for_restart` returns; null is a host with no hold.
    restart_hold_end: ?AgentRuntimeDeps.RestartHoldEnd = null,
    /// How many times a turn held for a restart.
    restart_holds: usize = 0,
    /// The stop request a `go_on` or `cancelled` hold clears, as a cancelled
    /// restart does (`RestartPhase.takeBack`). A prompt sent while the
    /// restart waits cancels it and then the turn, so a turn can see either.
    restart_yield_flag: ?*std.atomic.Value(bool) = null,
    /// `recovery_record_writes` when the turn held, so a test can see the
    /// writes after it.
    recovery_record_writes_at_hold: usize = 0,
    /// Each record save in order: `S` for one the module made, `P` for one a
    /// turn piece carried (`appendSessionLogPiece`). `record_saves_at_hold`
    /// and `checkpoints_at_hold` count them when the turn held.
    record_saves: [64]u8 = @splat(0),
    record_save_count: usize = 0,
    record_saves_at_hold: usize = 0,
    checkpoints_at_hold: usize = 0,
    /// Optional hook invoked for each `appendSessionLogPiece` call after it is accepted.
    on_turn_piece: ?*const fn (progress: runtime_deps.TurnProgress) anyerror!void = null,
    /// Returned by every session writer check; null confirms the writer.
    session_writer_error: ?anyerror = null,
    session_writer_checks: usize = 0,
    recovery_checkpoints: std.ArrayList(session_codec.RecoveryCheckpoint) = .empty,
    recovery_checkpoint_error: ?anyerror = null,
    recovery_checkpoint_error_at: ?usize = null,
    recovery_checkpoint_calls: usize = 0,
    recovery_checkpoint_clears: usize = 0,
    /// Records each prompt the runtime hands back to the composer.
    capture_restored_prompts: bool = false,
    restored_prompts: std.ArrayList([]u8) = .empty,
    /// The host fails each give-back, so the turn keeps its prompt.
    give_back_fails: bool = false,
    /// The input the last give-back said the turn took its prompt from.
    given_back_input_id: ?u64 = null,
    /// Each copy of a prompt the runtime puts in the composer while its
    /// turn keeps the prompt, captured with `capture_restored_prompts`.
    copied_prompts: std.ArrayList([]u8) = .empty,
    cancel_on_recovery_reservation: ?*std.atomic.Value(bool) = null,
    cancel_on_settled_checkpoint: ?*std.atomic.Value(bool) = null,
    route_recovery_status_error_attempt: ?usize = null,
    steering_messages: []const []const u8 = &.{},
    steering_batches: []const SteeringBatch = &.{},
    /// Who wrote the fake's steering messages.
    steering_author: worker_runtime.MessageAuthor = .user,
    steering_take_at: usize = 1,
    steering_take_count: usize = 0,
    /// The steering at `steering_take_at` cannot join the turn, as a
    /// `$skill` or image steer cannot, so the turn hands off to it.
    steering_handoff: bool = false,
    /// How many texts the turn had shown when it last took steering.
    texts_at_steering_take: ?usize = null,
    /// Set as the turn next reads its runtime context, as a cancel that
    /// comes while fx inspects the workspace does.
    cancel_on_runtime_context: ?*std.atomic.Value(bool) = null,
    immediate_steering_messages: []const []const u8 = &.{},
    /// The steering that a second cancel brings, as a person who steers
    /// again does; none by default, so a second cancel interrupts.
    second_immediate_steering_messages: []const []const u8 = &.{},
    immediate_steering_cancel_flag: ?*std.atomic.Value(bool) = null,
    immediate_steering_take_count: usize = 0,
    /// A real worker wired as the app wires it: the turn takes its steering
    /// from it and publishes its events and tool lifecycle to it. Its queue,
    /// events, and taken steering use `alloc`.
    steering_worker: ?*worker_runtime.WorkerRuntime = null,
    /// Whether `steering_worker` read the turn as working on a step's tools as each model request was admitted.
    tools_phase_at_admit: [4]?bool = @splat(null),
    /// Whether `steering_worker` had closed the turn to steering and mail as each model request was admitted.
    steering_closed_at_admit: [4]?bool = @splat(null),
    admitted_by_worker: usize = 0,
    /// Closes `steering_worker`'s queue for the exit as the first model request is about to leave, as an
    /// exit that begins then does, and keeps its count in `exit_count` and what was still queued in
    /// `exit_queue_left`.
    exit_closes_queue_before_admit: bool = false,
    /// As `exit_closes_queue_before_admit`, as the first request is about to send its first byte: after its
    /// admission, before it may reach the provider.
    exit_closes_queue_before_delivery: bool = false,
    exit_count: worker_runtime.ExitQueueCount = .{},
    exit_queue_left: ?usize = null,
    /// A steer the person types into `steering_worker` once, admitted the way
    /// the terminal admits a prompt typed while a turn runs.
    worker_steer: ?WorkerSteer = null,
    /// The `.model` steering takes so far, which `WorkerSteer.after_model_take` counts.
    model_takes: usize = 0,
    /// The `.finalizing` steering takes so far, which `WorkerSteer.after_finalizing_take` counts.
    finalizing_takes: usize = 0,
    /// A host whose main loop holds mail for the turn in a hand-off until it
    /// posts it: what the fake does when an empty reply asks it to wait. Null
    /// leaves the hook unset, as in a host with no hand-off.
    handoff_wait: ?HandoffWait = null,
    handoff_wait_calls: usize = 0,
    handoff_wait_bound_ms: i64 = 0,

    pub const WorkerSteer = struct {
        text: []const u8,
        at: union(enum) {
            /// Right after the turn's nth `.model` take of steering found none.
            after_model_take: usize,
            /// Right after the turn's nth `.finalizing` take of steering found none.
            after_finalizing_take: usize,
            /// Right after the turn's nth `.model` or `.finalizing` take of steering found none.
            after_take: usize,
            /// When the request waits to be sent again.
            retry_wait,
        },
        /// Posts it as a subagent's report, the way mail reaches the worker, instead of typing it.
        mail: bool = false,
        admitted: bool = false,
        /// Whether its admission asked the turn to stop at once.
        cut_short: bool = false,
        /// Whether the worker read the turn as working on a step's tools as it came.
        in_tools_phase: bool = false,
    };

    fn admitWorkerSteer(self: *FakeAgentRuntimeDeps) !void {
        const steer = &self.worker_steer.?;
        const worker = self.steering_worker.?;
        steer.admitted = true;
        steer.in_tools_phase = worker.tool_phase_step_id != null;
        if (steer.mail) {
            try postReport(self.alloc, worker, steer.text);
        } else {
            try admitTypedPrompt(self.alloc, worker, steer.text, false);
        }
        steer.cut_short = worker.isCancelRequested();
    }

    /// Posts `text` into `worker` as a subagent's report. The worker owns the report once it takes it.
    fn postReport(alloc: Allocator, worker: *worker_runtime.WorkerRuntime, text: []const u8) !void {
        const prompt_text = try alloc.dupe(u8, text);
        errdefer alloc.free(prompt_text);
        const model = try alloc.dupe(u8, "provider/model");
        errdefer alloc.free(model);
        const api_key = try alloc.dupe(u8, "key");
        errdefer alloc.free(api_key);
        const history = try alloc.alloc(types.HistoryTurn, 0);
        errdefer alloc.free(history);
        const grants = try alloc.alloc(types.PermissionGrant, 0);
        errdefer alloc.free(grants);
        try worker.postMail(alloc, .{
            .author = .child,
            .mail = .report,
            .prompt = prompt_text,
            .images = &.{},
            .model = model,
            .api_key = api_key,
            .permission_mode = .auto,
            .history = history,
            .grants = grants,
        });
    }

    pub const HandoffWait = struct {
        /// Mail the main loop posts to `steering_worker` while the turn waits.
        /// The worker owns it from then on.
        mail: ?worker_runtime.QueuedPrompt = null,
        answer: AgentRuntimeDeps.HandoffMailWait,
    };

    pub fn init(alloc: Allocator) FakeAgentRuntimeDeps {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *FakeAgentRuntimeDeps) void {
        self.recorded_usages.deinit(self.alloc);
        self.reported_usages.deinit(self.alloc);
        for (self.recorded_sources.items) |recorded| if (recorded) |source| {
            self.alloc.free(source.provider);
            if (source.request_id) |id| self.alloc.free(id);
        };
        self.recorded_sources.deinit(self.alloc);
        freeStringList(self.alloc, &self.capture_log);
        freeStringList(self.alloc, &self.log);
        freeStringList(self.alloc, &self.texts);
        freeStringList(self.alloc, &self.assistant_sources);
        self.answer_break_at.deinit(self.alloc);
        freeStringList(self.alloc, &self.system_notices);
        freeStringList(self.alloc, &self.session_notices);
        freeStringList(self.alloc, &self.session_notice_topics);
        freeStringList(self.alloc, &self.restored_prompts);
        freeStringList(self.alloc, &self.copied_prompts);
        for (self.interactive_notices.items) |notice| types.freeSemanticNotice(self.alloc, notice);
        self.interactive_notices.deinit(self.alloc);
        self.settled_launch_efforts.deinit(self.alloc);
        for (self.model_calls.items) |call| types.freeModelCallRecordStrings(self.alloc, call);
        self.model_calls.deinit(self.alloc);
        freeStringList(self.alloc, &self.context_notices);
        self.route_recovery_statuses.deinit(self.alloc);
        self.saved_route_recovery_statuses.deinit(self.alloc);
        freeStringList(self.alloc, &self.permission_names);
        freeStringList(self.alloc, &self.permission_call_ids);
        freeStringList(self.alloc, &self.permission_user_intent_contexts);
        freeStringList(self.alloc, &self.permission_review_models);
        freeStringList(self.alloc, &self.permission_review_target_call_ids);
        self.permission_review_origins.deinit(self.alloc);
        self.permission_review_root_authority_counts.deinit(self.alloc);
        self.permission_review_feedback_counts.deinit(self.alloc);
        self.permission_review_pending_call_counts.deinit(self.alloc);
        freeStringList(self.alloc, &self.executed_names);
        freeStringList(self.alloc, &self.executed_call_ids);
        freeStringList(self.alloc, &self.rejected_names);
        freeStringList(self.alloc, &self.failed_names);
        freeStringList(self.alloc, &self.rejected_shown);
        freeStringList(self.alloc, &self.failed_shown);
        freeStringList(self.alloc, &self.inner_usage_names);
        self.inner_usages.deinit(self.alloc);
        freeStringList(self.alloc, &self.validated_names);
        freeStringList(self.alloc, &self.availability_checked_names);
        self.execution_classification_complete.deinit(self.alloc);
        self.execution_mcp_runtime_generations.deinit(self.alloc);
        if (self.last_validated_arguments) |value| self.alloc.free(value);
        if (self.last_permission_arguments) |value| self.alloc.free(value);
        if (self.last_executed_arguments) |value| self.alloc.free(value);
        if (self.last_permission_credential) |value| self.alloc.free(value);
        if (self.last_execute_credential) |value| self.alloc.free(value);
        if (self.last_execute_root_user_intent_context) |value| self.alloc.free(value);
        freeStringList(self.alloc, &self.last_execute_root_user_messages);
        freeGrantList(self.alloc, &self.propagated_grants);
        freeGrantList(self.alloc, &self.event_grants);
        freeGrantList(self.alloc, &self.last_execute_grants);
        freeGrantList(self.alloc, &self.last_frozen_file_grants);
        self.execute_timeout_started_ms.deinit(self.alloc);
        if (self.finish_assistant_text) |value| self.alloc.free(value);
        if (self.finish_presentation_text) |value| self.alloc.free(value);
        freeStringList(self.alloc, &self.terminal_lease_cleanup_ids);
        if (self.history_assistant_text) |value| self.alloc.free(value);
        if (self.background_history_log_path) |value| self.alloc.free(value);
        if (self.background_event_log_path) |value| self.alloc.free(value);
        for (self.history_turns.items) |turn| types.freeHistoryTurn(self.alloc, turn);
        self.history_turns.deinit(self.alloc);
        for (self.compaction_prefixes.items) |prefix| if (prefix) |turn| types.freeHistoryTurn(self.alloc, turn);
        self.compaction_prefixes.deinit(self.alloc);
        if (self.interrupted_tool_name) |value| self.alloc.free(value);
        if (self.http_detail) |value| self.alloc.free(value);
        if (self.diff_preview) |value| self.alloc.free(value);
        self.token_updates.deinit(self.alloc);
        self.turn_phases.deinit(self.alloc);
        for (self.lifecycle_events.items) |event| {
            worker_runtime.freeToolLifecycleEvent(self.alloc, event);
        }
        self.lifecycle_events.deinit(self.alloc);
        freeStringList(self.alloc, &self.capability_queries);
        self.credential_refresh_sources.deinit(self.alloc);
        self.credential_refresh_modes.deinit(self.alloc);
        for (self.compared_turn_tokens.items) |pair| self.alloc.free(pair);
        self.compared_turn_tokens.deinit(self.alloc);
        for (self.credential_refresh_rejected.items) |token| if (token) |value| self.alloc.free(value);
        self.credential_refresh_rejected.deinit(self.alloc);
        if (self.last_credential_refresh_expected_account) |value| self.alloc.free(value);
        for (self.recovery_checkpoints.items) |*checkpoint| checkpoint.deinit(self.alloc);
        self.recovery_checkpoints.deinit(self.alloc);
    }

    pub fn deps(self: *FakeAgentRuntimeDeps) AgentRuntimeDeps {
        return .{
            .ctx = self,
            .agent_stream_provider = self.agent_stream_provider,
            .cooperative_transport_pulse = self.cooperative_transport_pulse,
            .tool_registry = self.tool_registry,
            .live_tool_authority = self.live_tool_authority,
            .tool_activity_recorder = self.tool_activity_recorder,
            .context_registry = self.context_registry,
            .context_enabled = self.context_enabled,
            .image_folder_rules = self.image_folder_rules,
            .snapshot_root_permission_mode = if (self.root_permission_mode != null)
                snapshotRootPermissionMode
            else
                null,
            .finalize_turn = finalizeTurn,
            .release_agent_terminal_lease = releaseAgentTerminalLease,
            .turn_ends_by_explicit_cancel = if (self.steering_detached_explicit_cancel != null) turnEndsByExplicitCancel else null,
            .turn_handed_off = turnHandedOff,
            .cancel_question = if (self.cancel_question != null) cancelQuestion else null,
            .stop_steering_detached_commands = if (self.steering_detached_explicit_cancel != null) stopSteeringDetachedCommands else null,
            .append_runtime_context = appendRuntimeContext,
            .append_static_context = appendStaticContext,
            .validate_tool_call_texts = self.validate_tool_call_texts_override orelse &validateToolCallTexts,
            .check_tool_availability = checkToolAvailability,
            .request_tool_permission = requestPermission,
            .resolve_tool_action_display_target = resolveToolActionDisplayTarget,
            .describe_tool_action = describeAction,
            .describe_tool_action_completed = describeCompleted,
            .describe_tool_action_denied = describeDenied,
            .permission_target_for_call = permissionTarget,
            .execute_tool_call = execute,
            .start_workspace_capture = if (self.record_workspace_capture) startWorkspaceCapture else null,
            .publish_committed_file_handoff = publishCommittedFileHandoff,
            .propagate_history_turn = propagateHistory,
            .commit_context_compaction = .{ .commit = commitCompaction },
            .recovery_checkpoint = if (self.enable_recovery_checkpoint) .{
                .set = setRecoveryCheckpoint,
                .clear = clearRecoveryCheckpoint,
            } else null,
            .give_back_prompt = if (self.capture_restored_prompts or self.record_restored_prompt or self.give_back_fails) giveBackPrompt else null,
            .copy_prompt_back = if (self.capture_restored_prompts or self.record_restored_prompt or self.give_back_fails) copyPromptBack else null,
            .confirm_session_writer = confirmSessionWriter,
            .propagate_grant = @This().propagateGrant,
            .push_event = pushEvent,
            .push_text = pushText,
            .push_tool_lifecycle = pushToolLifecycle,
            .push_diff_block = pushDiff,
            .push_system_notice = systemNotice,
            .turn_failure_told = &self.turn_failure_told,
            .push_session_notice = sessionNotice,
            .push_interactive_notice = if (self.enable_interactive_notices) interactiveNotice else null,
            .push_context_notice = contextNotice,
            .push_route_recovery_status = routeRecoveryStatus,
            .save_route_recovery_status = savedRouteRecoveryStatus,
            .push_command_output_complete = commandOutputComplete,
            .push_http_error = httpError,
            .refresh_gateway_credential = refreshGatewayCredential,
            .same_fx_login_account = if (self.same_fx_login_account_result != null) sameFxLoginAccount else null,
            .ask_out_of_credits = askOutOfCredits,
            .continue_selection = if (self.continue_model != null) continueSelection else null,
            .set_missing_model_wait = setMissingModelWait,
            .clear_missing_model_wait = clearMissingModelWait,
            .take_missing_model_selection = takeMissingModelSelection,
            .ask_daily_limit = askDailyLimit,
            .save_recovery_record = if (self.enable_recovery_record) saveRecoveryRecord else null,
            .append_turn_piece = if (self.enable_session_log) appendSessionLogPiece else null,
            .session_log_turns = self.enable_session_log,
            .sync_session_log = if (self.enable_session_sync) syncSessionLog else null,
            .save_prompt_images = if (self.enable_prompt_image_save) savePromptImages else null,
            .mark_turn_yielded = if (self.enable_turn_yield_marks) markTurnYielded else null,
            .hold_for_restart = if (self.restart_hold_end != null) holdForRestart else null,
            .available_model_capabilities = availableModelCapabilities,
            .resolve_model_capabilities = resolveModelCapabilities,
            .read_capabilities_for_launch_effort = if (self.launch_effort_catalog_read != null) readCapabilitiesForLaunchEffort else null,
            .settle_launch_effort = settleLaunchEffort,
            .model_catalog_failure = catalogFailure,
            .admit_model_request = if (self.steering_worker != null) admitWorkerModelRequest else null,
            .deliver_model_request = if (self.steering_worker != null) deliverWorkerModelRequest else null,
            .take_steering_boundary = if (self.steering_worker != null)
                takeWorkerSteeringBoundary
            else if (self.steering_messages.len > 0 or
                self.steering_batches.len > 0 or
                self.immediate_steering_messages.len > 0)
                takeSteeringBoundary
            else
                null,
            .wait_for_handoff_mail = if (self.handoff_wait != null) waitForHandoffMail else null,
            .format_tool_execution_error = formatError,
            .record_tool_call_rejected = recordRejected,
            .record_tool_call_failed = recordFailed,
            .report_usage = reportCapturedUsage,
            .report_inner_tool_usage = reportCapturedInnerToolUsage,
            .cache_warmer = self.cache_warmer,
            .record_usage = if (self.record_usages) recordUsage else null,
        };
    }

    fn waitForHandoffMail(raw: *anyopaque, _: u64, bound_ms: i64) AgentRuntimeDeps.HandoffMailWait {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        const wait = self.handoff_wait.?;
        self.handoff_wait_calls += 1;
        self.handoff_wait_bound_ms = bound_ms;
        if (wait.mail) |mail| {
            self.steering_worker.?.postMail(self.alloc, mail) catch {
                worker_runtime.freeQueuedPrompt(self.alloc, mail);
                return .none;
            };
            self.handoff_wait.?.mail = null;
        }
        return wait.answer;
    }

    fn confirmSessionWriter(raw: *anyopaque) anyerror!void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.session_writer_checks += 1;
        if (self.session_writer_error) |err| return err;
    }

    fn clearRecoveryCheckpoint(raw: *anyopaque) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.recovery_checkpoint_clears += 1;
    }

    fn giveBackPrompt(raw: *anyopaque, prompt: []const u8, taken: ?u64) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        if (self.give_back_fails) return error.TestGiveBackFailed;
        if (self.record_restored_prompt) try self.record("give_back_prompt:{s}", .{prompt});
        self.given_back_input_id = taken;
        if (!self.capture_restored_prompts) return;
        const owned = try self.alloc.dupe(u8, prompt);
        errdefer self.alloc.free(owned);
        try self.restored_prompts.append(self.alloc, owned);
    }

    fn copyPromptBack(raw: *anyopaque, prompt: []const u8, copy: worker_runtime.PromptCopy, _: ?u64) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        if (self.record_restored_prompt) try self.record("copy_prompt_back:{s}:{s}", .{ @tagName(copy), prompt });
        if (!self.capture_restored_prompts) return;
        const owned = try self.alloc.dupe(u8, prompt);
        errdefer self.alloc.free(owned);
        try self.copied_prompts.append(self.alloc, owned);
    }

    fn setRecoveryCheckpoint(
        raw: *anyopaque,
        checkpoint: session_codec.RecoveryCheckpoint,
    ) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.recovery_checkpoint_calls += 1;
        if (self.recovery_checkpoint_error) |err| {
            if (self.recovery_checkpoint_error_at == null or
                self.recovery_checkpoint_error_at.? == self.recovery_checkpoint_calls)
            {
                return err;
            }
        }
        try self.recovery_checkpoints.append(
            self.alloc,
            try checkpoint.dupe(self.alloc),
        );
        if (checkpoint.outstanding_reservation) {
            if (self.cancel_on_recovery_reservation) |cancel_flag| {
                cancel_flag.store(true, .seq_cst);
            }
        } else {
            if (self.cancel_on_settled_checkpoint) |cancel_flag| {
                cancel_flag.store(true, .seq_cst);
            }
        }
    }

    fn snapshotRootPermissionMode(raw: *anyopaque) PermissionMode {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        return self.root_permission_mode.?;
    }

    fn catalogFailure(raw: *anyopaque) ?model_catalog.FailureCategory {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        return self.catalog_failure;
    }

    fn resolveModelCapabilities(raw: *anyopaque, _: Allocator, model: []const u8) !model_capabilities.Capabilities {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        try self.capability_queries.append(self.alloc, try self.alloc.dupe(u8, model));
        if (self.cancel_first_capability_resolution) |cancel_flag| {
            self.cancel_first_capability_resolution = null;
            cancel_flag.store(true, .seq_cst);
            return error.Cancelled;
        }
        if (self.cancel_on_capability_resolution) |cancel_flag| {
            cancel_flag.store(true, .seq_cst);
            return error.Cancelled;
        }
        if (self.catalog_down_on_resolving) |down_model| {
            if (std.mem.eql(u8, down_model, model)) self.catalog_failure = .gateway_unavailable;
        }
        const capabilities = blk: {
            for (self.capability_overrides) |override| {
                if (std.mem.eql(u8, override.model, model)) break :blk override.capabilities;
            }
            break :blk self.default_model_capabilities;
        };
        if (self.cancel_after_capability_resolution) |cancel_flag| {
            cancel_flag.store(true, .seq_cst);
        }
        return capabilities;
    }

    fn readCapabilitiesForLaunchEffort(raw: *anyopaque, model: []const u8) !model_capabilities.CatalogRead {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        return .{
            .capabilities = try resolveModelCapabilities(raw, self.alloc, model),
            .catalog_read = self.launch_effort_catalog_read.?,
        };
    }

    fn settleLaunchEffort(raw: *anyopaque, settled: model_capabilities.SettledLaunchEffort) void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.settled_launch_efforts.append(self.alloc, settled) catch @panic("out of memory in a test");
    }

    fn availableModelCapabilities(raw: *anyopaque, model: []const u8) model_capabilities.Capabilities {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        for (self.available_capability_overrides) |override| {
            if (std.mem.eql(u8, override.model, model)) return override.capabilities;
        }
        return self.default_model_capabilities;
    }

    fn refreshGatewayCredential(raw: *anyopaque, alloc: Allocator, source: types.CredentialSource, mode: runtime_deps.CredentialRefreshMode, expected_account_id: ?[]const u8, rejected_token: ?[]const u8) !?runtime_deps.RefreshedGatewayCredential {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        if (mode == .stored) {
            self.credential_stored_reads += 1;
            const stored = self.credential_stored_token orelse return null;
            if (rejected_token) |rejected| if (std.mem.eql(u8, stored, rejected)) return null;
            return .{ .token = try alloc.dupe(u8, stored) };
        }
        try self.credential_refresh_sources.append(self.alloc, source);
        try self.credential_refresh_modes.append(self.alloc, mode);
        try self.credential_refresh_rejected.ensureUnusedCapacity(self.alloc, 1);
        self.credential_refresh_rejected.appendAssumeCapacity(if (rejected_token) |token| try self.alloc.dupe(u8, token) else null);
        if (self.last_credential_refresh_expected_account) |value| self.alloc.free(value);
        self.last_credential_refresh_expected_account = if (expected_account_id) |account_id|
            try self.alloc.dupe(u8, account_id)
        else
            null;
        if (self.credential_refresh_error) |err| return err;
        if (self.credential_refresh_fail_force and mode == .force) return null;
        if (mode == .force) if (self.credential_refresh_force_successes) |limit| {
            if (self.credential_refresh_force_count >= limit) return null;
            self.credential_refresh_force_count += 1;
        };
        if (self.credential_refresh_index >= self.credential_refresh_tokens.len) return null;
        const index = self.credential_refresh_index;
        const token = self.credential_refresh_tokens[index];
        self.credential_refresh_index += 1;
        const team: ?[]const u8 = if (index < self.credential_refresh_teams.len) self.credential_refresh_teams[index] else null;
        const token_copy = try alloc.dupe(u8, token);
        errdefer alloc.free(token_copy);
        const team_copy = if (team) |value| try alloc.dupe(u8, value) else null;
        errdefer if (team_copy) |value| alloc.free(value);
        return .{
            .token = token_copy,
            .gateway_team = team_copy,
            .gateway_team_label = if (team) |value| try alloc.dupe(u8, value) else null,
        };
    }

    fn sameFxLoginAccount(raw: *anyopaque, _: Allocator, turn_token: []const u8, new_token: []const u8) !credentials.TurnAccountProof {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        try self.compared_turn_tokens.append(self.alloc, try self.alloc.print("{s}>{s}", .{ turn_token, new_token }));
        return self.same_fx_login_account_result.?;
    }

    fn takeSteeringBoundary(
        raw: *anyopaque,
        arena: Allocator,
        _: u64,
        kind: worker_runtime.SteeringBoundaryKind,
    ) !worker_runtime.SteeringBoundaryResult {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        if (self.steering_batches.len > 0 and (kind == .model or kind == .finalizing)) {
            self.steering_take_count += 1;
            for (self.steering_batches) |batch| {
                if (batch.take_at != self.steering_take_count) continue;
                self.texts_at_steering_take = self.texts.items.len;
                const messages = try arena.alloc(worker_runtime.SteeringMessage, batch.messages.len);
                for (batch.messages, messages) |entry, *copy| {
                    copy.* = .{ .text = try arena.dupe(u8, entry.text), .author = entry.author };
                }
                return .{ .continue_turn = messages };
            }
            return .none;
        }
        const source = switch (kind) {
            .model, .finalizing => blk: {
                self.steering_take_count += 1;
                if (self.steering_take_count != self.steering_take_at) return .none;
                if (self.steering_handoff) return .handoff;
                break :blk self.steering_messages;
            },
            .cancelled => blk: {
                self.immediate_steering_take_count += 1;
                const messages = switch (self.immediate_steering_take_count) {
                    1 => self.immediate_steering_messages,
                    2 => self.second_immediate_steering_messages,
                    else => return .interrupt,
                };
                if (messages.len == 0) return .interrupt;
                if (self.immediate_steering_cancel_flag) |flag| flag.store(false, .seq_cst);
                break :blk messages;
            },
            .release => return .none,
        };
        if (source.len == 0) return if (kind == .cancelled) .interrupt else .none;
        self.texts_at_steering_take = self.texts.items.len;
        const messages = try arena.alloc(worker_runtime.SteeringMessage, source.len);
        for (source, messages) |text, *copy| copy.* = .{ .text = try arena.dupe(u8, text), .author = self.steering_author };
        return .{ .continue_turn = messages };
    }

    /// Asks `steering_worker` whether the request may leave, as the app's callback does, after the exit's close
    /// when `exit_closes_queue_before_admit` asks for it.
    fn admitWorkerModelRequest(raw: *anyopaque, turn_id: u64) bool {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        const worker = self.steering_worker.?;
        if (self.admitted_by_worker < self.tools_phase_at_admit.len) {
            self.tools_phase_at_admit[self.admitted_by_worker] = worker.tool_phase_step_id != null;
            self.steering_closed_at_admit[self.admitted_by_worker] = worker.direct_steering_closed;
        }
        self.admitted_by_worker += 1;
        if (self.exit_closes_queue_before_admit and self.exit_queue_left == null) {
            self.exit_queue_left = worker.queuedPromptCount();
            self.exit_count = worker.closeQueueForExit();
        }
        return worker.admitModelRequest(turn_id);
    }

    /// Asks `steering_worker` whether the request may send its first byte, as the app's callback does, after the
    /// exit's close when `exit_closes_queue_before_delivery` asks for it.
    fn deliverWorkerModelRequest(raw: *anyopaque, turn_id: u64) bool {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        const worker = self.steering_worker.?;
        if (self.exit_closes_queue_before_delivery and self.exit_queue_left == null) {
            self.exit_queue_left = worker.queuedPromptCount();
            self.exit_count = worker.closeQueueForExit();
        }
        return worker.deliverModelRequest(turn_id);
    }

    /// Takes steering from `steering_worker` and copies it into the turn's
    /// arena, as the app's callback does.
    fn takeWorkerSteeringBoundary(
        raw: *anyopaque,
        arena: Allocator,
        turn_id: u64,
        kind: worker_runtime.SteeringBoundaryKind,
    ) !worker_runtime.SteeringBoundaryResult {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        const result = try self.steering_worker.?.takeSteeringBoundary(self.alloc, turn_id, kind);
        if (kind == .model) self.model_takes += 1;
        if (kind == .finalizing) self.finalizing_takes += 1;
        if (self.worker_steer) |steer| if (!steer.admitted and result == .none) switch (steer.at) {
            .after_model_take => |nth| if (kind == .model and self.model_takes == nth) try self.admitWorkerSteer(),
            .after_finalizing_take => |nth| if (kind == .finalizing and self.finalizing_takes == nth) try self.admitWorkerSteer(),
            .after_take => |nth| if ((kind == .model or kind == .finalizing) and self.model_takes + self.finalizing_takes == nth) try self.admitWorkerSteer(),
            .retry_wait => {},
        };
        return switch (result) {
            .continue_turn => |owned| blk: {
                defer worker_runtime.freeSteeringMessages(self.alloc, owned);
                const messages = try arena.alloc(worker_runtime.SteeringMessage, owned.len);
                for (owned, messages) |message, *copy| copy.* = .{ .text = try arena.dupe(u8, message.text), .author = message.author, .input_id = message.input_id };
                break :blk .{ .continue_turn = messages };
            },
            .none => .none,
            .handoff => .handoff,
            .interrupt => .interrupt,
        };
    }

    fn appendSessionLogPiece(raw: *anyopaque, progress: runtime_deps.TurnProgress) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        if (self.session_log_piece_failures > 0) {
            self.session_log_piece_failures -= 1;
            return error.SessionCommitFailed;
        }
        self.session_log_pieces += 1;
        if (self.on_turn_piece) |hook| try hook(progress);
        self.noteSendOrder('T');
        if (progress.recovery_record == .save) {
            self.session_log_record_saves += 1;
            self.noteRecordSave('P');
        }
        switch (progress.recovery_record) {
            .save => |saved| if (saved.own_resend) |resend| try self.record("turn_piece:own_resend_try={d}", .{resend.try_number}),
            .keep, .clear => {},
        }
    }

    fn noteRecordSave(self: *FakeAgentRuntimeDeps, kind: u8) void {
        if (self.record_save_count == self.record_saves.len) return;
        self.record_saves[self.record_save_count] = kind;
        self.record_save_count += 1;
    }

    fn noteSendOrder(self: *FakeAgentRuntimeDeps, kind: u8) void {
        if (self.send_order_count == self.send_order.len) return;
        self.send_order[self.send_order_count] = kind;
        self.send_order_count += 1;
    }

    /// `send_order` as it is so far.
    pub fn sendOrder(self: *const FakeAgentRuntimeDeps) []const u8 {
        return self.send_order[0..self.send_order_count];
    }

    fn syncSessionLog(raw: *anyopaque) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.noteSendOrder('Y');
        self.session_syncs += 1;
        if (self.session_sync_error) |err| if (self.session_syncs > self.session_syncs_before_error) return err;
    }

    fn savePromptImages(raw: *anyopaque, _: Allocator, _: []types.ImageAttachment) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.prompt_image_saves += 1;
        if (self.prompt_image_save_error) |err| return err;
    }

    fn saveRecoveryRecord(raw: *anyopaque, write: types.RecoveryRecordWrite) !bool {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        if (!self.recovery_turn_written) return false;
        switch (write) {
            .keep => return false,
            .save => |saved| {
                if (self.recovery_record_save_failures > 0) {
                    self.recovery_record_save_failures -= 1;
                    return error.WriteFailed;
                }
                self.recovery_record = saved.record;
                self.recovery_own_resend = saved.own_resend;
                self.recovery_record_writes += 1;
                self.noteRecordSave('S');
                self.noteSendOrder('S');
            },
            .clear => {
                self.recovery_record = null;
                self.recovery_record_clears += 1;
            },
        }
        return true;
    }

    fn markTurnYielded(raw: *anyopaque) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        if (self.turn_yield_mark_error) |err| return err;
        self.turn_yielded_marks += 1;
        var settles: usize = 0;
        for (self.capture_log.items) |line| {
            if (std.mem.eql(u8, line, "capture:settle")) settles += 1;
        }
        self.settles_when_marked = settles;
    }

    fn holdForRestart(raw: *anyopaque) AgentRuntimeDeps.RestartHoldEnd {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.restart_holds += 1;
        self.recovery_record_writes_at_hold = self.recovery_record_writes;
        self.record_saves_at_hold = self.record_save_count;
        self.checkpoints_at_hold = self.recovery_checkpoints.items.len;
        const end = self.restart_hold_end.?;
        if (end != .stop) if (self.restart_yield_flag) |flag| flag.store(false, .seq_cst);
        return end;
    }

    fn continueSelection(raw: *anyopaque, alloc: Allocator) !?runtime_deps.CurrentSelection {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        const model = self.continue_model orelse return null;
        self.continue_model = null;
        return .{ .provider = .gateway, .model = try alloc.dupe(u8, model) };
    }

    fn setMissingModelWait(raw: *anyopaque, _: runtime_deps.MissingModelWaitInput) u64 {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.missing_model_wait_gen += 1;
        self.missing_model_wait_active_gen = self.missing_model_wait_gen;
        self.missing_model_wait_sets += 1;
        return self.missing_model_wait_gen;
    }

    fn clearMissingModelWait(raw: *anyopaque, generation: u64) void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        if (generation == 0 or self.missing_model_wait_active_gen == generation) {
            self.missing_model_wait_active_gen = 0;
        }
    }

    fn takeMissingModelSelection(raw: *anyopaque, alloc: Allocator, expected_generation: u64) !?runtime_deps.CurrentSelection {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        const model = self.missing_model_selected orelse return null;
        const gen = self.missing_model_selected_gen;
        self.missing_model_selected = null;
        self.missing_model_selected_gen = 0;
        if (gen != expected_generation) return null;
        return .{ .provider = .gateway, .model = try alloc.dupe(u8, model), .settings = self.missing_model_settings };
    }

    fn askOutOfCredits(raw: *anyopaque) !runtime_deps.OutOfCreditsChoice {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.out_of_credits_count += 1;
        if (self.close_window_at_out_of_credits) _ = runtime_request_recovery.RequestRecovery.closeActive();
        if (self.cancel_at_out_of_credits) |flag| flag.store(true, .seq_cst);
        if (self.out_of_credits_index < self.out_of_credits_choices.len) {
            const choice = self.out_of_credits_choices[self.out_of_credits_index];
            self.out_of_credits_index += 1;
            return choice;
        }
        return .cancel;
    }

    fn askDailyLimit(raw: *anyopaque, _: []const u8, offer_api_key: bool) !runtime_deps.DailyLimitChoice {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.daily_limit_count += 1;
        self.daily_limit_last_offer_api_key = offer_api_key;
        if (self.daily_limit_index < self.daily_limit_choices.len) {
            const choice = self.daily_limit_choices[self.daily_limit_index];
            self.daily_limit_index += 1;
            return choice;
        }
        return .cancel;
    }

    fn finalizeTurn(raw: *anyopaque, finished: types.TurnFinished) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.finalization_count += 1;
        self.finalized_turn_id = finished.turn_id;
        self.finalized_outcome = finished.outcome;
        self.finalized_disposition = finished.disposition;
        self.finalized_failure = finished.failure;
        try self.record("event:turn_finished", .{});
        if (self.finalization_error) |err| return err;
    }

    fn turnHandedOff(raw: *anyopaque, turn_id: u64) bool {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        if (self.steering_worker) |worker| return worker.handedOff(turn_id);
        return self.steering_handoff and self.steering_take_count >= self.steering_take_at;
    }

    fn cancelQuestion(raw: *anyopaque, _: u64) types.CancelQuestion {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        return self.cancel_question.?;
    }

    fn turnEndsByExplicitCancel(raw: *anyopaque, _: u64) bool {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.record("hook:explicit_cancel", .{}) catch {};
        return self.steering_detached_explicit_cancel.?;
    }

    fn stopSteeringDetachedCommands(raw: *anyopaque, turn_id: u64) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        try std.testing.expectEqual(self.finalized_turn_id, turn_id);
        try self.record("hook:stop_steering_detached", .{});
    }

    fn releaseAgentTerminalLease(raw: *anyopaque, session_id: []const u8) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        try self.terminal_lease_cleanup_ids.append(
            self.alloc,
            try self.alloc.dupe(u8, session_id),
        );
        const index = self.terminal_lease_cleanup_index;
        self.terminal_lease_cleanup_index += 1;
        if (index < self.terminal_lease_cleanup_errors.len) {
            if (self.terminal_lease_cleanup_errors[index]) |err| return err;
        }
    }

    fn appendStaticContext(raw: *anyopaque, arena: Allocator, messages: *std.ArrayList(ChatMessage)) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        if (self.static_context_text) |text| {
            try messages.append(arena, .{ .role = .system, .content = try arena.dupe(u8, text) });
        }
    }

    fn startWorkspaceCapture(raw: *anyopaque, fresh: bool, step: AgentRuntimeDeps.WorkspaceCaptureStep) void {
        _ = fresh;
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.recordCaptureLog("capture:{s}", .{@tagName(step)});
    }

    fn recordCaptureLog(self: *FakeAgentRuntimeDeps, comptime fmt: []const u8, args: anytype) void {
        self.execute_mutex.lockUncancelable(io_mod.getIo());
        defer self.execute_mutex.unlock(io_mod.getIo());
        // A line lost to a failed allocation fails the test's length check.
        const line = self.alloc.print(fmt, args) catch return;
        self.capture_log.append(self.alloc, line) catch return self.alloc.free(line);
    }

    fn record(self: *FakeAgentRuntimeDeps, comptime fmt: []const u8, args: anytype) !void {
        try self.log.append(self.alloc, try self.alloc.print(fmt, args));
    }

    fn appendRuntimeContext(raw: *anyopaque, arena: Allocator, _: []const u8, messages: *std.ArrayList(ChatMessage)) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        if (self.cancel_on_runtime_context) |flag| {
            self.cancel_on_runtime_context = null;
            flag.store(true, .seq_cst);
        }
        if (self.runtime_context_error) |err| return err;
        if (self.runtime_context_texts.len > 0) {
            const index = @min(self.runtime_context_index, self.runtime_context_texts.len - 1);
            const text = self.runtime_context_texts[index];
            self.runtime_context_index += 1;
            try messages.append(arena, .{ .role = .system, .content = try arena.dupe(u8, text) });
        } else if (self.runtime_context_text) |text| {
            try messages.append(arena, .{ .role = .system, .content = try arena.dupe(u8, text) });
        }
    }

    fn validateToolCallTexts(raw: *anyopaque, arena: Allocator, call: ToolCall) !runtime_tool_contracts.ToolCallValidationTexts {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        try self.validated_names.append(self.alloc, try self.alloc.dupe(u8, call.name));
        if (self.validation_error) |err| return err;
        if (self.last_validated_arguments) |value| self.alloc.free(value);
        self.last_validated_arguments = try self.alloc.dupe(u8, call.arguments_json);
        try self.record("validate:{s}", .{call.name});
        if (self.validation_result_index < self.validation_results.len) {
            const result = self.validation_results[self.validation_result_index];
            self.validation_result_index += 1;
            if (result) |failure| {
                return .{ .result = .{ .failure = try arena.dupe(u8, failure) } };
            }
        }
        for (self.validation_not_registered_names) |name| {
            if (std.mem.eql(u8, name, call.name)) return .{ .result = .not_registered };
        }
        for (self.validation_failure_names) |name| {
            if (std.mem.eql(u8, name, call.name)) {
                return .{ .result = .{ .failure = try arena.print("{s} arguments failed registered-tool validation", .{call.name}) } };
            }
        }
        const mcp_runtime_generation = if (self.validation_mcp_tool_name) |name|
            if (std.mem.eql(u8, name, call.name))
                self.validation_mcp_runtime_generation
            else
                null
        else
            null;
        return .{ .result = .{ .valid = .{
            .mcp_runtime_generation = mcp_runtime_generation,
        } } };
    }

    fn checkToolAvailability(raw: *anyopaque, arena: Allocator, call: ToolCall) !?[]const u8 {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        try self.availability_checked_names.append(self.alloc, try self.alloc.dupe(u8, call.name));
        try self.record("availability:{s}", .{call.name});
        for (self.availability_failure_names) |name| {
            if (std.mem.eql(u8, name, call.name)) {
                return try arena.dupe(u8, tool_dispatch.web_search_unavailable_message);
            }
        }
        return null;
    }

    fn scriptedAutoReview(
        arena: Allocator,
        results: []const ?permission_auto_classifier.Result,
        index: usize,
    ) !?permission_auto_classifier.Result {
        if (index >= results.len) return null;
        const result = results[index] orelse return null;
        return permission_auto_classifier.Result{
            .risk = result.risk,
            .decision = result.decision,
            .rationale = try arena.dupe(u8, result.rationale),
        };
    }

    fn requestPermission(
        raw: *anyopaque,
        arena: Allocator,
        call: ToolCall,
        review_turn: permission_auto_classifier.ReviewTurnContext,
        permission_mode: PermissionMode,
        local_grants: []const PermissionGrant,
        live_authority: ?runtime_tool_contracts.LiveToolAuthority,
        revalidation: ?runtime_tool_contracts.LivePermissionRevalidation,
        advertised_dynamic_tool_names: []const []const u8,
        _: ?[]const u8,
    ) !command_admission.PermissionOutcome {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        if (self.permission_request_override) |override| {
            return override.request_fn(
                override.context,
                arena,
                call,
                review_turn,
                permission_mode,
                local_grants,
                live_authority,
                revalidation,
                advertised_dynamic_tool_names,
            );
        }
        // The name the rules decide: a toolbox open or search is decided as
        // the tool it replaced.
        const permission_name = if (call.toolbox_lookup) |lookup| lookup.permission else call.name;
        try self.permission_names.append(self.alloc, try self.alloc.dupe(u8, permission_name));
        try self.permission_call_ids.append(self.alloc, try self.alloc.dupe(u8, call.id));
        try self.permission_user_intent_contexts.append(
            self.alloc,
            try captureReviewAuthority(self.alloc, review_turn),
        );
        try self.permission_review_models.append(
            self.alloc,
            try self.alloc.dupe(u8, review_turn.model),
        );
        try self.permission_review_target_call_ids.append(
            self.alloc,
            try self.alloc.dupe(u8, review_turn.target_call_id),
        );
        try self.permission_review_origins.append(self.alloc, review_turn.origin);
        try self.permission_review_root_authority_counts.append(
            self.alloc,
            @intFromBool(review_turn.trusted_root_context.len > 0),
        );
        try self.permission_review_feedback_counts.append(
            self.alloc,
            0,
        );
        try self.permission_review_pending_call_counts.append(
            self.alloc,
            review_turn.pending_assistant.tool_calls.len,
        );
        if (self.last_permission_credential) |value| self.alloc.free(value);
        self.last_permission_credential = try self.alloc.dupe(
            u8,
            review_turn.credential.secret() orelse "",
        );
        if (self.last_permission_arguments) |value| self.alloc.free(value);
        self.last_permission_arguments = try self.alloc.dupe(u8, call.arguments_json);
        try self.record("permission:{s}", .{call.name});
        for (self.permission_failure_names) |name| {
            if (std.mem.eql(u8, name, call.name)) {
                return .{ .tool_failure = try arena.dupe(
                    u8,
                    "permission preflight failed",
                ) };
            }
        }
        const permission_index = self.permission_index;
        const decision = if (permission_index < self.permission_decisions.len)
            self.permission_decisions[permission_index]
        else
            ToolPermissionDecision.once;
        const feedback = if (permission_index < self.permission_feedback.len)
            self.permission_feedback[permission_index]
        else
            "";
        const denial_reason = if (decision.isDenied() and permission_index < self.permission_denial_reasons.len)
            self.permission_denial_reasons[permission_index]
        else
            null;
        const auto_review_result = try scriptedAutoReview(
            arena,
            self.permission_auto_review_results,
            permission_index,
        );
        self.permission_index += 1;
        if (self.permission_wait_index == permission_index) {
            if (self.permission_waiting) |waiting| waiting.store(true, .seq_cst);
            const release = self.permission_release orelse
                return error.PermissionPromptUnavailable;
            while (!release.load(.seq_cst)) {
                std.Thread.yield() catch std.atomic.spinLoopHint();
            }
        }
        const execution_authority = if (decision.isDenied()) null else if (revalidation) |request| switch (request) {
            .action => |action| action.authority,
        } else if (file_mutation_contract.isToolName(call.name))
            command_admission.ToolExecutionAuthority{
                .file_mutation = try self.fileMutationAuthorization(
                    arena,
                    call,
                    permission_mode,
                    local_grants,
                ),
            }
        else if (try self.testVisionPathAuthority(arena, call)) |authority|
            command_admission.ToolExecutionAuthority{ .vision_paths = authority }
        else
            testExecutionAuthority(call);
        if (self.swap_link_on_permission) |link| {
            if (self.swap_link_target_on_permission) |target| {
                var cwd = std.Io.Dir.cwd();
                cwd.deleteFile(io_mod.getIo(), link) catch {};
                try cwd.symLink(io_mod.getIo(), target, link, .{ .is_directory = true });
                self.swap_link_on_permission = null;
                self.swap_link_target_on_permission = null;
            }
        }
        if (self.cancel_on_permission) |flag| {
            const should_cancel = if (self.cancel_on_permission_name) |name|
                std.mem.eql(u8, name, call.name)
            else
                true;
            if (should_cancel) flag.store(true, .seq_cst);
        }
        if (permission_index < self.permission_errors.len) {
            if (self.permission_errors[permission_index]) |err| return err;
        }
        return .{
            .decision = decision,
            .execution_authority = execution_authority,
            .human_approval = if (permission_index < self.permission_human_approvals.len)
                self.permission_human_approvals[permission_index]
            else if (decision == .once)
                .{ .kind = .once, .shell_epoch = shell_snapshot.processOwner().approvalEpoch() }
            else if (decision == .always)
                .{ .kind = .always, .shell_epoch = shell_snapshot.processOwner().approvalEpoch() }
            else
                command_admission.no_human_approval,
            .denial_reason = denial_reason,
            .feedback = if (feedback.len == 0) null else try arena.dupe(u8, feedback),
            .auto_review_result = auto_review_result,
        };
    }

    fn testVisionPathAuthority(
        self: *FakeAgentRuntimeDeps,
        arena: Allocator,
        call: ToolCall,
    ) !?command_admission.VisionPathExecutionAuthority {
        if (!std.mem.eql(u8, call.name, "vision")) return null;
        const request = runtime_tool_contracts.vision.parse_vision_request(
            arena,
            call.arguments_json,
        ) catch return null;
        defer request.deinit(arena);
        if (request.paths() == null) return null;

        var targets = try permissions.permissionTargetsForCall(
            arena,
            self.workspace_root,
            call,
            .none,
        );
        defer targets.deinit(arena);
        const execution_targets = try arena.alloc(
            command_admission.VisionPathExecutionTarget,
            targets.items.len,
        );
        for (targets.items, execution_targets) |target, *execution_target| {
            if (!std.mem.eql(u8, target.role, "image")) {
                return error.InvalidToolArguments;
            }
            var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), target.path, .{
                .allow_directory = false,
                .follow_symlinks = false,
            });
            defer file.close(io_mod.getIo());
            const stat = try file.stat(io_mod.getIo());
            execution_target.* = .{
                .canonical_path = try arena.dupe(u8, target.path),
                .identity = pathing.fileIdentity(
                    try pathing.descriptorDevice(file.handle),
                    stat,
                ),
            };
        }
        return .{ .targets = execution_targets };
    }

    fn fileMutationAuthorization(
        self: *FakeAgentRuntimeDeps,
        arena: Allocator,
        call: ToolCall,
        permission_mode: PermissionMode,
        local_grants: []const PermissionGrant,
    ) !file_mutation_contract.FileExecutionAuthorization {
        const kind: file_mutation_contract.Kind =
            if (std.mem.eql(u8, call.name, "write_file"))
                .write
            else if (std.mem.eql(u8, call.name, "edit_file"))
                .edit
            else
                return error.InvalidToolArguments;
        const tool = switch (kind) {
            .write => &builtin_tools.write_file,
            .edit => &builtin_tools.edit_file,
        };
        const decoded = try tool.decode(
            .{ .allocator = arena },
            call.arguments_json,
        );
        const input: file_mutation_contract.FileMutationInput = switch (decoded) {
            .failure => return error.InvalidToolArguments,
            .input => |tool_input| blk: {
                break :blk switch (kind) {
                    .write => testing_write_file.takeFileMutationInput(
                        tool_input,
                        arena,
                    ),
                    .edit => testing_edit_file.takeFileMutationInput(
                        tool_input,
                        arena,
                    ),
                };
            },
        };
        const evaluated = try permissions.evaluateFileMutationTargets(
            arena,
            self.workspace_root,
            input,
            permission_mode,
            .{},
            &.{},
            local_grants,
        );
        const policy_targets = switch (evaluated) {
            .evaluated => |targets| targets,
            .policy_denied, .target_resolution_failure => try syntheticFileMutationTargets(
                arena,
                self.permission_target,
            ),
        };
        const authorization: file_mutation_contract.FileExecutionAuthorization = .{
            .input = input,
            .policy_targets = policy_targets,
            .grant_offer = try permissions.structuredFileGrantOffer(
                arena,
                self.workspace_root,
                call.name,
                policy_targets,
            ),
            .approval_intent = .mutation,
        };
        for (self.last_frozen_file_grants.items) |grant| {
            types.freePermissionGrant(self.alloc, grant);
        }
        self.last_frozen_file_grants.clearRetainingCapacity();
        for (authorization.grant_offer.?.grants) |grant| {
            try appendGrant(
                self.alloc,
                &self.last_frozen_file_grants,
                grant,
            );
        }
        return authorization;
    }

    fn resolveToolActionDisplayTarget(raw: *anyopaque, arena: Allocator, _: ToolCall) !?[]const u8 {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.tool_display_target_resolve_count += 1;
        const value = self.tool_display_target orelse return null;
        return try arena.dupe(u8, value);
    }

    fn describeAction(_: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, _: []const []const u8) ![]const u8 {
        return if (display_target) |target|
            arena.print("start {s} {s}", .{ call.name, target })
        else
            arena.print("start {s}", .{call.name});
    }

    fn describeCompleted(_: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, _: []const []const u8) ![]const u8 {
        return if (display_target) |target|
            arena.print("done {s} {s}", .{ call.name, target })
        else
            arena.print("done {s}", .{call.name});
    }

    fn describeDenied(_: *anyopaque, arena: Allocator, call: ToolCall, _: ?[]const u8, label: []const u8, _: []const []const u8) ![]const u8 {
        return arena.print("{s} {s}", .{ label, call.name });
    }

    fn refreshBeforeRecord(self: *FakeAgentRuntimeDeps) void {
        if (!self.refresh_before_record or self.permission_index == 0) return;
        self.refresh_before_record = false;
        shell_snapshot.processOwner().markDirty(.user_reload);
        self.refresh_count += 1;
    }

    fn permissionTarget(raw: *anyopaque, arena: Allocator, call: ToolCall, _: []const []const u8) ![]const u8 {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.refreshBeforeRecord();
        if (self.resolve_permission_target) {
            return permissions.permissionTargetForCall(
                arena,
                self.permission_target,
                call,
                .none,
            );
        }
        return arena.dupe(u8, self.permission_target);
    }

    fn execute(
        raw: *anyopaque,
        request: ToolExecutionRequest,
    ) !ToolExecutionResult {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        if (self.tool_execution_override) |override| {
            return override.execute_fn(override.context, request);
        }
        const execute_delegate = self.execute_delegate;
        const call = request.call;
        if (self.record_workspace_capture) self.recordCaptureLog("execute:{s}", .{call.name});
        var plan: FakeExecPlan = undefined;
        var should_cancel = false;
        var should_return_ordinary_cancel = false;
        var swap_link: ?[]const u8 = null;
        var swap_target: ?[]const u8 = null;
        var create_file: ?[]const u8 = null;
        var create_content: []const u8 = "";
        {
            self.execute_mutex.lockUncancelable(io_mod.getIo());
            defer self.execute_mutex.unlock(io_mod.getIo());

            try self.executed_names.append(self.alloc, try self.alloc.dupe(u8, call.name));
            try self.executed_call_ids.append(self.alloc, try self.alloc.dupe(u8, call.id));
            try self.execution_classification_complete.append(
                self.alloc,
                request.classification_complete,
            );
            try self.execution_mcp_runtime_generations.append(
                self.alloc,
                request.expected_mcp_runtime_generation,
            );
            try self.execute_timeout_started_ms.append(
                self.alloc,
                request.command_timeout_started_ms,
            );
            if (self.last_executed_arguments) |value| self.alloc.free(value);
            self.last_executed_arguments = try self.alloc.dupe(u8, call.arguments_json);
            if (self.last_execute_credential) |value| self.alloc.free(value);
            self.last_execute_credential = try self.alloc.dupe(u8, request.credential.secret() orelse "");
            if (self.last_execute_root_user_intent_context) |value| self.alloc.free(value);
            self.last_execute_root_user_intent_context = try self.alloc.dupe(
                u8,
                request.root_user_intent_context,
            );
            freeStringList(self.alloc, &self.last_execute_root_user_messages);
            self.last_execute_root_user_messages = .empty;
            for (request.root_user_messages) |message| {
                try self.last_execute_root_user_messages.append(
                    self.alloc,
                    try self.alloc.dupe(u8, message),
                );
            }
            self.last_execute_root_user_evidence_complete =
                request.root_user_evidence_complete;
            self.last_execute_permission_mode = request.permission_mode;
            try self.record("execute:{s}", .{call.name});
            self.last_execute_grant_count = request.session_grants.len;
            for (self.last_execute_grants.items) |grant| {
                types.freePermissionGrant(self.alloc, grant);
            }
            self.last_execute_grants.clearRetainingCapacity();
            for (request.session_grants) |grant| {
                try types.appendPermissionGrantCopy(self.alloc, &self.last_execute_grants, grant);
            }
            if (request.live_authority) |live| {
                self.last_live_authority_generation = live.generation;
                self.last_live_authority_tool_count = live.tools.len;
                self.last_live_authority_integration_count = live.integrations.len;
                self.last_live_authority_rule_count = live.rules.rules.len;
                self.last_live_authority_grant_count = live.grants.len;
            } else {
                self.last_live_authority_generation = null;
                self.last_live_authority_tool_count = 0;
                self.last_live_authority_integration_count = 0;
                self.last_live_authority_rule_count = 0;
                self.last_live_authority_grant_count = 0;
            }
            const execution_index = self.exec_index;
            plan = if (execution_index < self.exec_plans.len)
                self.exec_plans[execution_index]
            else
                .{ .result = .{ .model_output = "ok" } };
            self.exec_index += 1;
            self.noteSendOrder('X');
            if (self.set_on_exec) |flag| flag.store(true, .seq_cst);
            should_cancel = (self.cancel_on_execute_index == null or
                self.cancel_on_execute_index.? == execution_index) and if (self.cancel_on_execute != null)
                if (self.cancel_on_execute_name) |name|
                    std.mem.eql(u8, name, call.name)
                else
                    true
            else
                false;
            should_return_ordinary_cancel = if (self.ordinary_cancel_on_execute_name) |name|
                std.mem.eql(u8, name, call.name)
            else
                false;
            if (self.swap_link_on_execute_name) |name| {
                if (std.mem.eql(u8, name, call.name)) {
                    swap_link = self.swap_link_on_execute;
                    swap_target = self.swap_link_target_on_execute;
                    self.swap_link_on_execute_name = null;
                    self.swap_link_on_execute = null;
                    self.swap_link_target_on_execute = null;
                }
            }
            if (self.create_file_on_execute_name) |name| {
                if (std.mem.eql(u8, name, call.name)) {
                    create_file = self.create_file_on_execute_path;
                    create_content = self.create_file_on_execute_content;
                    self.create_file_on_execute_name = null;
                    self.create_file_on_execute_path = null;
                    self.create_file_on_execute_content = "";
                }
            }
        }

        if (swap_link) |link| {
            const target = swap_target orelse return error.InvalidToolArguments;
            var cwd = std.Io.Dir.cwd();
            cwd.deleteFile(io_mod.getIo(), link) catch {};
            try cwd.symLink(io_mod.getIo(), target, link, .{ .is_directory = true });
        }
        if (create_file) |path| {
            var file = try std.Io.Dir.cwd().createFile(io_mod.getIo(), path, .{});
            defer file.close(io_mod.getIo());
            try file.writeStreamingAll(io_mod.getIo(), create_content);
        }
        if (should_return_ordinary_cancel) return error.Cancelled;
        if (should_cancel) {
            if (self.cancel_on_execute_delay_ms > 0) {
                io_mod.sleep(self.cancel_on_execute_delay_ms * std.time.ns_per_ms);
            }
            self.cancel_on_execute.?.store(true, .seq_cst);
        }
        if (execute_delegate) |delegate| {
            return delegate.run(delegate.ctx, request);
        }
        var result = switch (plan) {
            .result => |result| result,
            .err => |err| return err,
        };
        if (self.command_replay_output) |output| {
            const capture = try command_replay_store.Capture.create(
                request.result_allocator,
                1,
                self.command_replay_capability,
            );
            capture.setPolicyBeforeCapture(.required);
            capture.appendAccepted(request.result_allocator, .stdout, output);
            capture.seal(request.result_allocator);
            result.command_replay_capture = capture;
        }
        if (result.committed_file_handoff != null) {
            self.last_file_request_allocators_distinct =
                request.call_allocator.ptr != request.result_allocator.ptr or
                request.call_allocator.vtable != request.result_allocator.vtable;
            result.model_output = try request.result_allocator.dupe(
                u8,
                result.model_output,
            );
            if (result.tool_result_memory) |*memory| {
                if (memory.output_handle) |handle| {
                    memory.output_handle = try request.result_allocator.dupe(
                        u8,
                        handle,
                    );
                }
                if (memory.preview) |preview| {
                    memory.preview = try request.result_allocator.dupe(
                        u8,
                        preview,
                    );
                }
            }
        }
        if (result.status == .success and !result.cancelled) {
            _ = self.successful_effect_count.fetchAdd(1, .seq_cst);
        }
        if (self.tool_display_target_after_execute) |target| {
            self.tool_display_target = target;
        }
        return result;
    }

    fn publishCommittedFileHandoff(
        raw: *anyopaque,
        _: file_mutation.CommittedFileHandoff,
    ) SecondaryPublicationReport {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.record("publish:committed_file", .{}) catch
            return .{ .diff = .failed, .tracker = .failed };
        return self.committed_publication_report;
    }

    fn reportCapturedUsage(raw: *anyopaque, usage: types.Usage) void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.reported_usages.append(self.alloc, usage) catch return;
        if (self.cancel_on_usage) |flag| {
            self.cancel_on_usage = null;
            flag.store(true, .seq_cst);
        }
    }

    fn reportCapturedInnerToolUsage(raw: *anyopaque, tool_name: []const u8, usage: types.ToolUsage) void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.inner_usage_names.append(self.alloc, self.alloc.dupe(u8, tool_name) catch return) catch return;
        self.inner_usages.append(self.alloc, usage) catch return;
    }

    fn recordUsage(ctx: *anyopaque, reply: session_usage.Reply) anyerror!void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(ctx));
        if (self.note_usage_in_send_order and reply.source == null) self.noteSendOrder('U');
        try self.recorded_usages.append(self.alloc, reply.usage);
        const source = reply.source orelse return self.recorded_sources.append(self.alloc, null);
        const provider = try self.alloc.dupe(u8, source.provider);
        errdefer self.alloc.free(provider);
        const request_id: ?[]const u8 = if (source.request_id) |id| try self.alloc.dupe(u8, id) else null;
        errdefer if (request_id) |id| self.alloc.free(id);
        try self.recorded_sources.append(self.alloc, .{ .provider = provider, .billing = source.billing, .request_id = request_id, .price = source.price });
    }

    fn recordRejected(raw: *anyopaque, _: Allocator, call: ToolCall, model_output: []const u8, display_output: ?[]const u8, _: ?[]const u8, _: debug_trace.TraceContext) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        try self.rejected_names.append(self.alloc, try self.alloc.dupe(u8, call.name));
        try self.rejected_shown.append(self.alloc, try self.alloc.dupe(u8, display_output orelse model_output));
        try self.record("rejected:{s}", .{call.name});
    }

    fn recordFailed(raw: *anyopaque, _: Allocator, call: ToolCall, model_output: []const u8, display_output: ?[]const u8, _: ?[]const u8, _: debug_trace.TraceContext) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        try self.failed_names.append(self.alloc, try self.alloc.dupe(u8, call.name));
        try self.failed_shown.append(self.alloc, try self.alloc.dupe(u8, display_output orelse model_output));
        try self.record("failed:{s}", .{call.name});
    }

    fn commitCompaction(raw: *anyopaque, summary: types.CompactedSummaryHistoryTurn, active_prefix: ?types.AssistantHistoryTurn, _: ?types.ContextHistoryCut) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        const owned = if (active_prefix) |prefix| try types.dupeHistoryTurn(self.alloc, .{ .assistant = prefix }) else null;
        errdefer if (owned) |turn| types.freeHistoryTurn(self.alloc, turn);
        try self.compaction_prefixes.ensureUnusedCapacity(self.alloc, 1);
        try propagateHistory(raw, .{ .compacted_summary = summary });
        self.compaction_prefixes.appendAssumeCapacity(owned);
    }

    fn propagateHistory(raw: *anyopaque, turn: HistoryTurn) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.history_propagation_count += 1;
        if (self.history_propagation_error) |err| return err;
        const copied_turn = try types.dupeHistoryTurn(self.alloc, turn);
        errdefer types.freeHistoryTurn(self.alloc, copied_turn);
        try self.history_turns.append(self.alloc, copied_turn);
        switch (turn) {
            .assistant => |entry| {
                if (self.history_assistant_text) |value| self.alloc.free(value);
                self.history_assistant_text = try self.alloc.dupe(u8, entry.assistant);
                try self.record("history:assistant", .{});
            },
            .interrupted => |entry| {
                self.interrupted_history_count += 1;
                if (entry.tool_call) |tool_call| {
                    if (self.interrupted_tool_name) |value| self.alloc.free(value);
                    self.interrupted_tool_name = try self.alloc.dupe(u8, tool_call.name);
                }
                try self.record("history:interrupted", .{});
            },
            .compacted_summary => {},
        }
    }

    fn propagateGrant(raw: *anyopaque, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        try appendGrant(self.alloc, &self.propagated_grants, .{
            .tool_name = @constCast(tool_name),
            .target_path = @constCast(target_path),
            .shell_epoch = shell_epoch,
        });
        try self.record("propagate_grant:{s}:{s}", .{ tool_name, target_path });
    }

    fn pushEvent(raw: *anyopaque, event: WorkerEvent) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        defer worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
        if (self.push_event_error) |err| return err;
        if (self.steering_worker) |worker| try worker.pushEvent(self.alloc, event);
        switch (event) {
            .model_call => |call| {
                const owned = try types.dupeModelCallRecord(self.alloc, call.*);
                errdefer types.freeModelCallRecordStrings(self.alloc, owned);
                try self.model_calls.append(self.alloc, owned);
                try self.record("model_call:{s}:{s}", .{ @tagName(call.outcome), call.model });
            },
            .turn_phase_update => |update| try self.turn_phases.append(self.alloc, update.phase),
            .open_model_picker => try self.record("event:open_model_picker", .{}),
            .open_google_api_key_picker => try self.record("event:open_google_api_key_picker", .{}),
            .open_provider_picker => try self.record("event:open_provider_picker", .{}),
            .clear_route_recovery_status => {
                self.route_recovery_clear_count += 1;
                try self.record("event:clear_route_recovery_status", .{});
            },
            .finish_prompt => |finished| {
                self.finish_event_attempt_count += 1;
                if (self.finish_event_error) |err| return err;
                self.finish_event_count += 1;
                self.finish_summary = finished.summary;
                self.finish_projection = finished.terminal_projection;
                self.finish_terminal_outcome = finished.terminal_outcome;
                self.finish_synthetic_empty = finished.synthetic_empty;
                if (self.finish_presentation_text) |value| self.alloc.free(value);
                self.finish_presentation_text = null;
                if (finished.presentation_text) |value| {
                    self.finish_presentation_text = try self.alloc.dupe(u8, value);
                }
                switch (finished.turn) {
                    .assistant => |entry| {
                        self.finish_user_input_id = entry.user.input_id;
                        if (self.finish_assistant_text) |value| self.alloc.free(value);
                        self.finish_assistant_text = try self.alloc.dupe(u8, entry.assistant);
                    },
                    .interrupted => |entry| {
                        self.finish_user_input_id = entry.user.input_id;
                        self.interrupted_event_count += 1;
                    },
                    .compacted_summary => {},
                }
                try self.record("event:finish_prompt", .{});
            },
            .session_grant => |grant| {
                try appendGrant(self.alloc, &self.event_grants, grant);
                try self.record("event:session_grant:{s}:{s}", .{ grant.tool_name, grant.target_path });
            },
            .turn_token_update => |update| {
                if (update.output_tokens > 0) {
                    if (self.stream_output_token_error) |err| return err;
                }
                try self.token_updates.append(self.alloc, update);
                try self.record(
                    "event:turn_tokens:{d}:{d}:{s}:{s}",
                    .{
                        update.input_tokens,
                        update.output_tokens,
                        if (update.input_exact) "exact" else "approx",
                        if (update.output_exact) "exact" else "approx",
                    },
                );
            },
            else => {},
        }
    }

    fn pushText(raw: *anyopaque, emission: runtime_deps.TextEmission) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        const text = switch (emission) {
            .assistant_started => return,
            .answer_break => {
                try self.record("text:answer_break", .{});
                try self.answer_break_at.append(self.alloc, self.assistant_sources.items.len);
                return;
            },
            .assistant_source => |text| {
                try self.assistant_sources.append(self.alloc, try self.alloc.dupe(u8, text));
                return;
            },
            .assistant_rendered => |text| text,
            .assistant_restarted => |text| text,
            .operational, .turn_failure, .saved_reply => |text| text,
        };
        try self.texts.append(self.alloc, try self.alloc.dupe(u8, text));
        if (self.cancel_on_text) |flag| {
            const should_cancel = if (self.cancel_on_text_match) |expected|
                std.mem.eql(u8, expected, text)
            else
                true;
            if (should_cancel) flag.store(true, .seq_cst);
        }
        if (std.mem.eql(u8, text, "\n")) {
            try self.record("text:newline", .{});
        } else {
            try self.record("text:{s}", .{text});
        }
    }

    fn pushToolLifecycle(
        raw: *anyopaque,
        event: types.ToolLifecycleEvent,
    ) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        if (self.steering_worker) |worker| try worker.pushEvent(self.alloc, .{ .tool_lifecycle = &event });
        switch (event) {
            .provisional, .authoritative_started => try self.record("status:started", .{}),
            .terminal => |terminal| {
                try self.record("status:finished:{s}", .{terminal.outcome.summary});
                if (self.fail_status_finished) return error.TestStatusPublicationFailure;
            },
            .progress, .command_status, .turn_finished => {},
        }
        const owned = try worker_runtime.dupeToolLifecycleEvent(self.alloc, event);
        errdefer worker_runtime.freeToolLifecycleEvent(self.alloc, owned);
        try self.lifecycle_events.append(self.alloc, owned);
    }

    fn pushDiff(raw: *anyopaque, payload: DiffEntryPayload) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.diff_count += 1;
        if (self.diff_preview) |value| self.alloc.free(value);
        self.diff_preview = try self.alloc.dupe(u8, payload.preview);
        try self.record("diff", .{});
    }

    fn systemNotice(raw: *anyopaque, text: []const u8) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        try self.system_notices.append(self.alloc, try self.alloc.dupe(u8, text));
        try self.record("system_notice:{s}", .{text});
    }

    fn sessionNotice(raw: *anyopaque, topic: []const u8, text: []const u8) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        try self.session_notice_topics.append(self.alloc, try self.alloc.dupe(u8, topic));
        try self.session_notices.append(self.alloc, try self.alloc.dupe(u8, text));
        try self.record("session_notice:{s}:{s}", .{ topic, text });
    }

    fn interactiveNotice(raw: *anyopaque, notice: types.SemanticNotice) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        const owned = try types.dupeSemanticNotice(self.alloc, notice);
        errdefer types.freeSemanticNotice(self.alloc, owned);
        try self.record("interactive_notice:{s}:{s}", .{ notice.topic, notice.body });
        try self.interactive_notices.append(self.alloc, owned);
        if (self.pick_at_error_notice) |flag| {
            if (self.missing_model_wait_active_gen != 0 and self.missing_model_pick_index < self.missing_model_picks.len) {
                self.missing_model_selected = self.missing_model_picks[self.missing_model_pick_index];
                self.missing_model_selected_gen = self.missing_model_wait_active_gen;
                self.missing_model_pick_index += 1;
                flag.store(true, .seq_cst);
            }
        }
    }

    fn contextNotice(raw: *anyopaque, text: []const u8) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        try self.context_notices.append(self.alloc, try self.alloc.dupe(u8, text));
        try self.record("context_notice:{s}", .{text});
    }

    fn savedRouteRecoveryStatus(raw: *anyopaque, status: types.RouteRecoveryStatus) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        try self.saved_route_recovery_statuses.append(self.alloc, status);
    }

    fn routeRecoveryStatus(raw: *anyopaque, status: types.RouteRecoveryStatus) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        // Fails publishing the retrying status of one resend.
        if (status.kind == .retrying and
            self.route_recovery_status_error_attempt == status.attempt)
        {
            return error.TestRouteRecoveryPublicationFailed;
        }
        try self.route_recovery_statuses.append(self.alloc, status);
        if (status.kind == .need_user) {
            const says = struct {
                fn holds(wait: types.RouteRecoveryStatus, text: ?[]const u8) bool {
                    const wanted = text orelse return true;
                    return std.mem.find(u8, wait.text.slice(), wanted) != null;
                }
            }.holds;
            if (self.continue_on_need_user) |flag| if (says(status, self.continue_on_need_user_text)) flag.store(true, .seq_cst);
            if (self.cancel_on_stranded_pick) |cancel| if (self.pick_at_error_notice) |pick| {
                if (self.missing_model_selected != null and !pick.load(.seq_cst)) cancel.store(true, .seq_cst);
            };
            if (self.pick_on_need_user) |flag| if (says(status, self.pick_on_need_user_text)) {
                if (self.missing_model_wait_active_gen != 0 and self.missing_model_pick_index < self.missing_model_picks.len) {
                    self.missing_model_selected = self.missing_model_picks[self.missing_model_pick_index];
                    self.missing_model_selected_gen = if (self.missing_model_force_stale_gen)
                        self.missing_model_wait_active_gen + 99
                    else
                        self.missing_model_wait_active_gen;
                    self.missing_model_pick_index += 1;
                }
                flag.store(true, .seq_cst);
            };
            if (self.cancel_on_need_user) |flag| {
                const attempt_matches = self.cancel_on_need_user_attempt == null or self.cancel_on_need_user_attempt.? == status.attempt;
                const text_matches = if (self.cancel_on_need_user_text) |text| std.mem.find(u8, status.text.slice(), text) != null else true;
                if (attempt_matches and text_matches) flag.store(true, .seq_cst);
            }
            if (status.need) |need| if (need == .sign_in) {
                if (self.sign_in_closed_on_sign_in_wait) |flag| flag.store(true, .seq_cst);
            };
        }
        // Presses Esc while the request waits after the matching attempt.
        if (status.kind == .waiting) {
            if (self.worker_steer) |steer| if (!steer.admitted and steer.at == .retry_wait) try self.admitWorkerSteer();
            if (self.cancel_on_auto_retry_status) |flag| {
                if (self.cancel_on_auto_retry_attempt == null or
                    self.cancel_on_auto_retry_attempt.? == status.attempt)
                {
                    flag.store(true, .seq_cst);
                }
            }
        }
        var label_buf: [types.RouteRecoveryStatus.label_max_bytes]u8 = undefined;
        try self.record("route_recovery_status:{s}:{s}", .{ @tagName(status.kind), status.label(&label_buf) });
    }

    fn commandOutputComplete(raw: *anyopaque, lifecycle_id: ?types.ToolLifecycleId) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.command_complete_count += 1;
        if (lifecycle_id) |id| {
            try self.record("command_output_complete:{d}:{s}", .{ id.turn_id, id.call_id });
        } else {
            try self.record("command_output_complete", .{});
        }
    }

    fn httpError(raw: *anyopaque, status: std.http.Status, detail: []const u8, credential_source: ?types.CredentialSource) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.http_status = status;
        self.http_credential_source = credential_source;
        if (self.http_detail) |value| self.alloc.free(value);
        self.http_detail = try self.alloc.dupe(u8, detail);
        try self.record("http_error", .{});
    }

    fn formatError(_: *anyopaque, arena: Allocator, tool_name: []const u8, err: anyerror) ![]const u8 {
        return arena.print("Tool {s} failed: {s}", .{ tool_name, @errorName(err) });
    }
};

pub const PromptFixture = struct {
    images: [0]types.ImageAttachment = .{},
    history: [0]HistoryTurn = .{},
    grants: [0]PermissionGrant = .{},
    cancel_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    workspace_root: []const u8 = "/tmp/workspace",
    /// The turn settings each `job` carries.
    settings: worker_runtime.AgentTurnSettings = .{},

    pub fn job(self: *PromptFixture) QueuedPrompt {
        return .{
            .author = .user,
            .prompt = @constCast("user prompt"),
            .images = self.images[0..],
            .model = @constCast("anthropic/claude-opus-4.6"),
            .api_key = @constCast("key"),
            .credential_source = .ai_gateway_api_key,
            .permission_mode = .ask,
            .history = self.history[0..],
            .grants = self.grants[0..],
            .agent_settings = self.settings,
        };
    }

    pub fn config(self: *PromptFixture) Config {
        return .{
            .system_prompt = "system",
            .gateway_retry_count = 1,
            .gateway_chat_url = "https://example.invalid",
            .agent_step_limit = 8,
            .cancel_flag = &self.cancel_flag,
            .recovery_retry_budget_ms = null,
            .workspace_root = self.workspace_root,
        };
    }
};

pub fn testLifecycleContext(
    view: lifecycle_hooks.RuntimeView,
    alloc: Allocator,
    workspace_root: []const u8,
) runtime_lifecycle.LifecycleContext {
    return .{
        .view = view,
        .scope = .{
            .kind = .interactive,
            .workspace_root = workspace_root,
            .session_id = "test-session",
        },
        .outcome_allocator = alloc,
    };
}

pub fn runFakePrompt(gateway: *FakeGateway, hooks: *FakeAgentRuntimeDeps, config: Config, job: QueuedPrompt) !void {
    return runFakePromptWithLifecycle(
        gateway,
        hooks,
        config,
        job,
        testLifecycleContext(
            lifecycle_hooks.RuntimeView.empty(),
            hooks.alloc,
            config.workspace_root,
        ),
    );
}

pub fn runFakePromptWithLifecycle(
    gateway: *FakeGateway,
    hooks: *FakeAgentRuntimeDeps,
    config: Config,
    job: QueuedPrompt,
    lifecycle: runtime_lifecycle.LifecycleContext,
) !void {
    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(hooks.alloc);
    try runFakePromptOnAgent(&agent, gateway, hooks, config, job, lifecycle);
}

/// Runs `job` on `agent`, which keeps what it learned for the next prompt.
pub fn runFakePromptOnAgent(
    agent: *runtime_agent.Agent,
    gateway: *FakeGateway,
    hooks: *FakeAgentRuntimeDeps,
    config: Config,
    job: QueuedPrompt,
    lifecycle: runtime_lifecycle.LifecycleContext,
) !void {
    hooks.workspace_root = config.workspace_root;
    var deps = hooks.deps();
    deps.agent_stream_provider = gateway.provider();
    if (hooks.observer) |observer| deps.observer = observer;
    if (hooks.execute_delegate) |delegate| {
        if (delegate.set_agent_stream_provider) |set_provider| {
            set_provider(delegate.ctx, deps.agent_stream_provider);
        }
    }
    try agent.restoreHistory(hooks.alloc, job.history);
    try runtime_orchestrator.processAgentPrompt(
        agent,
        &deps,
        null,
        lifecycle,
        config,
        job,
    );
}

fn syntheticFileMutationTargets(
    arena: Allocator,
    target_path: []const u8,
) !file_mutation_contract.PolicyEvaluatedFileTargets {
    const canonical_target_path = try arena.dupe(u8, target_path);
    const items = try arena.alloc(file_mutation_contract.EvaluatedPermissionTarget, 1);
    items[0] = .{
        .kind = .target,
        .disposition = .target_entry,
        .path_end = canonical_target_path.len,
        .expected_identity = null,
        .rule = .ask,
        .session_grant_allowed = true,
    };
    return .{
        .canonical_target_path = canonical_target_path,
        .anchor = .{
            .scope = .workspace,
            .path_end = canonical_target_path.len,
            .identity = .{
                .device = 0,
                .inode = 0,
                .kind = .directory,
            },
            .relative_components = &.{},
        },
        .traversal_directories = &.{},
        .items = items,
        .prompt_required = true,
    };
}

fn freeStringList(alloc: Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |item| alloc.free(item);
    list.deinit(alloc);
}

fn appendGrant(alloc: Allocator, list: *std.ArrayList(PermissionGrant), grant: PermissionGrant) !void {
    try types.appendPermissionGrantCopy(alloc, list, grant);
}

fn freeGrantList(alloc: Allocator, list: *std.ArrayList(PermissionGrant)) void {
    for (list.items) |grant| {
        types.freePermissionGrant(alloc, grant);
    }
    list.deinit(alloc);
}

pub fn expectBodyContains(gateway: *const FakeGateway, index: usize, needle: []const u8) !void {
    try std.testing.expect(index < gateway.request_bodies.items.len);
    try std.testing.expect(std.mem.find(u8, gateway.request_bodies.items[index], needle) != null);
}

pub fn expectBodyNotContains(gateway: *const FakeGateway, index: usize, needle: []const u8) !void {
    try std.testing.expect(index < gateway.request_bodies.items.len);
    try std.testing.expect(std.mem.find(u8, gateway.request_bodies.items[index], needle) == null);
}
pub fn expectBodyContainsInOrder(gateway: *const FakeGateway, index: usize, needles: []const []const u8) !void {
    try std.testing.expect(index < gateway.request_bodies.items.len);
    const body = gateway.request_bodies.items[index];
    var cursor: usize = 0;
    for (needles) |needle| {
        const found = std.mem.findPos(u8, body, cursor, needle) orelse return error.TestExpectedBodyNeedleMissing;
        cursor = found + needle.len;
    }
}

pub fn expectSingleTerminalOutcome(
    events: []const types.ToolLifecycleEvent,
    call_id: []const u8,
    expected_kind: types.ToolOutcomeKind,
) !void {
    var matches: usize = 0;
    for (events) |event| {
        if (event != .terminal) continue;
        const terminal = event.terminal;
        if (!std.mem.eql(u8, terminal.id.call_id, call_id)) continue;
        matches += 1;
        try std.testing.expectEqual(expected_kind, terminal.outcome.kind);
    }
    try std.testing.expectEqual(@as(usize, 1), matches);
}

/// The text shown just before the first text that holds `needle` is a
/// newline, which ends the text shown before it.
pub fn expectNewlineBeforeText(hooks: *const FakeAgentRuntimeDeps, needle: []const u8) !void {
    for (hooks.texts.items, 0..) |text, index| {
        if (std.mem.find(u8, text, needle) == null) continue;
        try std.testing.expect(index > 0);
        try std.testing.expectEqualStrings("\n", hooks.texts.items[index - 1]);
        return;
    }
    return error.TestExpectedTextMissing;
}

fn countPromptContentText(value: std.json.Value, needle: []const u8) usize {
    return switch (value) {
        .string => |text| std.mem.count(u8, text, needle),
        .array => |array| count: {
            var total: usize = 0;
            for (array.items) |part| {
                if (part != .object) continue;
                if (part.object.get("text")) |text| {
                    if (text == .string) total += std.mem.count(u8, text.string, needle);
                }
                if (part.object.get("output")) |output| {
                    if (output == .object) {
                        if (output.object.get("value")) |value_text| {
                            if (value_text == .string) total += std.mem.count(u8, value_text.string, needle);
                        }
                    }
                }
            }
            break :count total;
        },
        else => 0,
    };
}

pub fn countPromptEntryText(entry: std.json.Value, needle: []const u8) usize {
    if (entry != .object) return 0;
    const content = entry.object.get("content") orelse return 0;
    return countPromptContentText(content, needle);
}
pub fn expectGatewayPromptFinalUserText(gateway: *const FakeGateway, index: usize, expected_text: []const u8) !void {
    const alloc = std.testing.allocator;
    try std.testing.expect(index < gateway.request_bodies.items.len);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, gateway.request_bodies.items[index], .{});
    defer parsed.deinit();

    const prompt = parsed.value.object.get("prompt").?.array.items;
    try std.testing.expect(prompt.len > 0);
    var i = prompt.len;
    while (i > 0) {
        i -= 1;
        const entry = prompt[i];
        if (entry != .object) continue;
        const role = entry.object.get("role") orelse continue;
        if (role != .string or !std.mem.eql(u8, role.string, @tagName(types.ChatRole.user))) continue;
        try std.testing.expectEqual(@as(usize, 1), countPromptEntryText(entry, expected_text));
        return;
    }
    return error.TestExpectedPromptMessageMissing;
}

/// Fails unless every message of `previous_body`'s prompt opens `next_body`'s
/// prompt, byte for byte and in order: the next request extends the previous
/// one, so the provider's prompt cache still covers all of it.
pub fn expectPromptExtends(previous_body: []const u8, next_body: []const u8) !void {
    const alloc = std.testing.allocator;
    var previous = try std.json.parseFromSlice(std.json.Value, alloc, previous_body, .{});
    defer previous.deinit();
    var next = try std.json.parseFromSlice(std.json.Value, alloc, next_body, .{});
    defer next.deinit();
    const previous_prompt = previous.value.object.get("prompt").?.array.items;
    const next_prompt = next.value.object.get("prompt").?.array.items;
    try std.testing.expect(next_prompt.len >= previous_prompt.len);
    for (previous_prompt, next_prompt[0..previous_prompt.len]) |earlier, later| {
        var earlier_bytes: std.Io.Writer.Allocating = .init(alloc);
        defer earlier_bytes.deinit();
        try text_utils.writeJsonCompact(earlier, &earlier_bytes.writer);
        var later_bytes: std.Io.Writer.Allocating = .init(alloc);
        defer later_bytes.deinit();
        try text_utils.writeJsonCompact(later, &later_bytes.writer);
        try std.testing.expectEqualStrings(earlier_bytes.written(), later_bytes.written());
    }
}

pub fn countText(hooks: *const FakeAgentRuntimeDeps, needle: []const u8) usize {
    var count: usize = 0;
    for (hooks.texts.items) |text| {
        if (std.mem.eql(u8, text, needle)) count += 1;
    }
    return count;
}

pub fn countNeedle(haystack: []const u8, needle: []const u8) usize {
    var count: usize = 0;
    var pos: usize = 0;
    while (std.mem.findPos(u8, haystack, pos, needle)) |found| {
        count += 1;
        pos = found + needle.len;
    }
    return count;
}

pub fn readTraceFile(alloc: Allocator, trace_path: []const u8, max_bytes: usize) ![]u8 {
    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &trace_file, max_bytes);
}

pub fn textContains(hooks: *const FakeAgentRuntimeDeps, needle: []const u8) bool {
    for (hooks.texts.items) |text| {
        if (std.mem.find(u8, text, needle) != null) return true;
    }
    return false;
}

/// Whether the host was told that later answer text starts a new answer
/// between two pieces of answer text, not only after the last one.
pub fn answerBreakBetweenTexts(hooks: *const FakeAgentRuntimeDeps) bool {
    for (hooks.answer_break_at.items) |at| {
        if (at > 0 and at < hooks.assistant_sources.items.len) return true;
    }
    return false;
}

pub fn logIndex(hooks: *const FakeAgentRuntimeDeps, needle: []const u8) ?usize {
    for (hooks.log.items, 0..) |entry, i| {
        if (std.mem.eql(u8, entry, needle)) return i;
    }
    return null;
}

pub fn toolCall(id: []const u8, name: []const u8, args: []const u8) ToolCall {
    return .{ .id = id, .name = name, .arguments_json = args };
}

/// Sets the turn's cancel flag once, in the first pulse after the host ran
/// `executions` tool calls, as steering that cancels the turn does once.
pub const SteerAfterExecutionsPulse = struct {
    cancel_flag: *std.atomic.Value(bool),
    hooks: *const FakeAgentRuntimeDeps,
    executions: usize,
    fired: bool = false,

    pub fn run(raw: *anyopaque) anyerror!void {
        const self: *SteerAfterExecutionsPulse = @ptrCast(@alignCast(raw));
        if (self.fired or self.hooks.executed_names.items.len < self.executions) return;
        self.fired = true;
        self.cancel_flag.store(true, .seq_cst);
    }
};

/// A temp profile and workspace for a user hooks runtime, set up as the user-hook tests set them up.
pub const UserStopFixture = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    workspace: []u8,
    env: std.process.Environ.Map,

    pub fn init(alloc: std.mem.Allocator) !UserStopFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
        try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        errdefer alloc.free(home);
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        errdefer alloc.free(workspace);
        var env = std.process.Environ.Map.init(alloc);
        errdefer env.deinit();
        try env.put("PATH", "/usr/bin:/bin");
        return .{ .tmp = tmp, .home = home, .workspace = workspace, .env = env };
    }

    pub fn deinit(self: *UserStopFixture, alloc: std.mem.Allocator) void {
        alloc.free(self.home);
        alloc.free(self.workspace);
        self.env.deinit();
        self.tmp.cleanup();
        self.* = undefined;
    }

    /// Starts a v2 hook that runs one shell command for `event`.
    pub fn startCommand(self: *UserStopFixture, alloc: std.mem.Allocator, event: []const u8, command: []const u8) !host_hooks.Hooks {
        const file_path = try profile_paths.rootPath(alloc, self.home, &.{"hooks.json"});
        defer alloc.free(file_path);
        var escaped_cmd: std.ArrayList(u8) = .empty;
        defer escaped_cmd.deinit(alloc);
        for (command) |byte| {
            if (byte == '"' or byte == '\\') try escaped_cmd.append(alloc, '\\');
            try escaped_cmd.append(alloc, byte);
        }
        const hooks_json = try std.fmt.allocPrint(alloc, "{{\"hooks\":{{\"{s}\":[{{\"id\":\"test-hook\",\"command\":\"/bin/sh\",\"args\":[\"-c\",\"{s}\"]}}]}}}}", .{ event, escaped_cmd.items });
        defer alloc.free(hooks_json);
        try io_mod.writeFileAtomic(alloc, file_path, hooks_json);
        try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), file_path, std.Io.File.Permissions.fromMode(0o600), .{});
        const tag: hooks_lib.Tag = if (std.mem.eql(u8, event, "Stop")) .stop else if (std.mem.eql(u8, event, "PreToolUse")) .pre_tool_use else if (std.mem.eql(u8, event, "PostToolUse")) .post_tool_use else if (std.mem.eql(u8, event, "UserPromptSubmit")) .user_prompt_submit else if (std.mem.eql(u8, event, "SessionStart")) .session_start else unreachable;
        const args = [_][]const u8{ "-c", command };
        const hook: hooks_lib.Hook = .{ .event = tag, .id = "test-hook", .command = "/bin/sh", .args = &args, .timeout = 60, .if_broken = .block };
        var store: folder_trust.Store = .{};
        defer store.deinit(alloc);
        _ = try store.approveHook(alloc, file_path, hook.id, host_trust.hookHash(hook));
        const trust_file = try folder_trust.path(alloc, self.home);
        defer alloc.free(trust_file);
        try folder_trust.save(alloc, trust_file, &store);
        return try host_hooks.Hooks.init(alloc, .{ .enabled = true, .home = self.home, .place = .elsewhere });
    }

    /// Writes the profile's hooks file, then starts a user hooks runtime that reads it.
    pub fn startRuntime(self: *UserStopFixture, alloc: std.mem.Allocator, hooks_json: []const u8) !runtime_lifecycle.UserHooksRuntime {
        const file_path = try profile_paths.rootPath(alloc, self.home, &.{"hooks.json"});
        defer alloc.free(file_path);
        try io_mod.writeFileAtomic(alloc, file_path, hooks_json);
        try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), file_path, std.Io.File.Permissions.fromMode(0o600), .{});
        try self.trustHooks(alloc);
        var runtime = try runtime_lifecycle.UserHooksRuntime.init(alloc, .{
            .enabled = true,
            .home = self.home,
            .workspace_root = self.workspace,
        });
        runtime.native.base_env = &self.env;
        runtime.refresh();
        return runtime;
    }

    /// Approves the fixture's hook files, as `fx hook trust` does, so the runtime runs their hooks.
    pub fn trustHooks(self: *const UserStopFixture, alloc: std.mem.Allocator) !void {
        var listed = try hooks_host.folder_trust.review(alloc, .{ .home = self.home, .workspace_root = self.workspace });
        defer listed.deinit();
        _ = try folder_trust.apply(alloc, self.home, &listed);
    }
};

pub const StopHookMode = enum { allow, continue_once, always_continue };

/// A user Stop hook in a temp profile, logging each input under the workspace.
pub const UserStopHook = struct {
    fixture: UserStopFixture,
    hooks: host_hooks.Hooks,

    pub fn init(alloc: std.mem.Allocator, mode: StopHookMode, reason: []const u8) !UserStopHook {
        var fixture = try UserStopFixture.init(alloc);
        errdefer fixture.deinit(alloc);
        const script_path = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "stop.sh" });
        defer alloc.free(script_path);
        const log_path = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "stop-hook.log" });
        defer alloc.free(log_path);
        const body = switch (mode) {
            .allow => try std.fmt.allocPrint(alloc, "cat >> '{s}'; printf '\\n' >> '{s}'", .{ log_path, log_path }),
            .continue_once => try std.fmt.allocPrint(alloc, "input=$(cat)\nprintf '%s\\n' \"$input\" >> '{s}'\ncase \"$input\" in\n  *'\"continuation_active\":true'*) printf '%s' '{{}}' ;;\n  *) printf '%s' '{{\"decision\":\"continue\",\"reason\":\"{s}\"}}' ;;\nesac\n", .{ log_path, reason }),
            .always_continue => try std.fmt.allocPrint(alloc, "input=$(cat)\nprintf '%s\\n' \"$input\" >> '{s}'\nprintf '%s' '{{\"decision\":\"continue\",\"reason\":\"{s}\"}}'", .{ log_path, reason }),
        };
        defer alloc.free(body);
        const text = try std.fmt.allocPrint(alloc, "#!/bin/sh\n{s}\n", .{body});
        defer alloc.free(text);
        try io_mod.writeFileAtomic(alloc, script_path, text);
        try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), script_path, std.Io.File.Permissions.fromMode(0o755), .{});
        const file_path = try profile_paths.rootPath(alloc, fixture.home, &.{"hooks.json"});
        defer alloc.free(file_path);
        var escaped: std.ArrayList(u8) = .empty;
        defer escaped.deinit(alloc);
        for (script_path) |byte| {
            if (byte == '"' or byte == '\\') try escaped.append(alloc, '\\');
            try escaped.append(alloc, byte);
        }
        const hooks_json = try std.fmt.allocPrint(alloc, "{{\"hooks\":{{\"Stop\":[{{\"id\":\"test-hook\",\"command\":\"/bin/sh\",\"args\":[\"{s}\"]}}]}}}}", .{escaped.items});
        defer alloc.free(hooks_json);
        try io_mod.writeFileAtomic(alloc, file_path, hooks_json);
        try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), file_path, std.Io.File.Permissions.fromMode(0o600), .{});
        const args = [_][]const u8{script_path};
        const hook: hooks_lib.Hook = .{ .event = .stop, .id = "test-hook", .command = "/bin/sh", .args = &args, .timeout = 60, .if_broken = .block };
        var store: folder_trust.Store = .{};
        defer store.deinit(alloc);
        _ = try store.approveHook(alloc, file_path, hook.id, host_trust.hookHash(hook));
        const trust_file = try folder_trust.path(alloc, fixture.home);
        defer alloc.free(trust_file);
        try folder_trust.save(alloc, trust_file, &store);
        const hooks = try host_hooks.Hooks.init(alloc, .{ .enabled = true, .home = fixture.home, .place = .elsewhere });
        return .{ .fixture = fixture, .hooks = hooks };
    }

    pub fn deinit(self: *UserStopHook, alloc: std.mem.Allocator) void {
        self.hooks.deinit();
        self.fixture.deinit(alloc);
    }

    pub fn lifecycle(self: *UserStopHook, alloc: std.mem.Allocator) runtime_lifecycle.LifecycleContext {
        var context = testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, self.fixture.workspace);
        context.scope.session_id = "stop-test-session";
        context.hooks = &self.hooks;
        return context;
    }

    /// How many times the Stop hook ran.
    pub fn runs(self: *UserStopHook, alloc: std.mem.Allocator) !usize {
        const text = try self.log(alloc);
        defer alloc.free(text);
        return countNeedle(text, "\n");
    }

    /// What the Stop hook was given, one JSON input per run, or "" when it never ran.
    pub fn log(self: *UserStopHook, alloc: std.mem.Allocator) ![]u8 {
        return readHookOutput(alloc, &self.fixture, "workspace/stop-hook.log") catch |err| switch (err) {
            error.FileNotFound => alloc.dupe(u8, ""),
            else => err,
        };
    }
};

/// A hooks file whose one hook for `event` runs `command`.
/// The hook file that runs `command` for `event`. The command is escaped as a JSON string, so a
/// command with quotes or backslashes still makes a file the loader can read.
pub fn startEventHooksJson(alloc: std.mem.Allocator, event: []const u8, command: []const u8) ![]u8 {
    var escaped: std.ArrayList(u8) = .empty;
    defer escaped.deinit(alloc);
    for (command) |byte| {
        if (byte == '"' or byte == '\\') try escaped.append(alloc, '\\');
        try escaped.append(alloc, byte);
    }
    return std.mem.concat(alloc, u8, &.{ "{\"hooks\":{\"", event, "\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"", escaped.items, "\"}]}]}}" });
}

/// Reads what a test hook wrote, from under the fixture's tmp dir.
pub fn readHookOutput(alloc: std.mem.Allocator, fixture: *UserStopFixture, name: []const u8) ![]u8 {
    var file = try fixture.tmp.dir.openFile(io_mod.getIo(), name, .{});
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, 65536);
}
