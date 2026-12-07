//! Tests of the host's auto reviewer and permission admission that drive
//! the engine through `lib.zig`: the real reviewer (`auto_classifier.zig`),
//! its prior-result selection, and `tool_admission.zig`'s permission and
//! live revalidation outcomes behind a fake engine host. They test host
//! behavior, so they live with the host; the engine keeps its own tests
//! with a fake reviewer in `src/libfx/agent/runtime/tests/tool_flow.zig`.
//! The list of moved tests is in the L18d map of the libfx plan.

const std = @import("std");
const builtin = @import("builtin");
const lib = @import("../../libfx/lib.zig");
const types = @import("shared").types;
const io_mod = @import("shared").io;
const debug_trace = @import("shared").debug_trace;
const diff = @import("shared").diff;
const builtin_tools = @import("../../builtins/tools.zig");
const permission_auto_classifier = @import("auto_classifier.zig");
const tooling_tool_admission = @import("../tools/tool_admission.zig");

const worker_runtime = lib.worker_runtime;
const session_runtime = lib.session;
const file_mutation_contract = lib.file_mutation_contract;
const tool_dispatch = lib.tool_dispatch;
const runtime_deps = lib.agent_deps;
const runtime_tool_contracts = lib.agent_runtime;
const command_admission = lib.command_admission;
const permissions = lib.permissions;
const permission_prompter = lib.permissions.permission_prompter;
const permission_request = lib.permission_request;
const workspace_access = lib.workspace;
const test_support = lib.agent_test_support;

const ChatMessage = types.ChatMessage;
const PermissionGrant = types.PermissionGrant;
const ToolCall = types.ToolCall;
const FakeCompletion = test_support.FakeCompletion;
const FakeGateway = test_support.FakeGateway;
const FakeAgentRuntimeDeps = test_support.FakeAgentRuntimeDeps;
const PromptFixture = test_support.PromptFixture;
const runFakePrompt = test_support.runFakePrompt;
const readTraceFile = test_support.readTraceFile;
const toolCall = test_support.toolCall;

test "exact caution is reused while the agent continues to a normal completion" {
    const alloc = std.testing.allocator;
    const first = [_]ToolCall{toolCall("blocked-1", "run_command", "{\"command\":\"touch blocked\"}")};
    const second = [_]ToolCall{toolCall("blocked-2", "run_command", "{\"command\":\"touch blocked\"}")};
    const third = [_]ToolCall{toolCall("blocked-3", "run_command", "{\"command\":\"touch blocked\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &first },
        .{ .tool_calls = &second },
        .{ .tool_calls = &third },
        .{ .content = "No further action is needed." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.permission_decisions = &.{.deny};
    hooks.permission_denial_reasons = &.{.review_caution};
    hooks.permission_auto_review_results = &.{.{
        .risk = .high,
        .decision = .caution,
        .rationale = "The requested action needs a safer alternative.",
    }};
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.agent_step_limit = 4;
    var job = fixture.job();
    job.permission_mode = .auto;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    for (gateway.request_bodies.items[1..]) |body| {
        try std.testing.expect(std.mem.find(u8, body, "tool_review_held") != null);
        try std.testing.expect(std.mem.find(u8, body, "approval_request_id") == null);
    }
    try std.testing.expectEqualStrings(
        "No further action is needed.",
        hooks.history_assistant_text.?,
    );
    for (hooks.history_turns.items[0].assistant.execution.tool_steps) |step| {
        for (step.tool_results) |result| try std.testing.expect(result.review_feedback);
    }
    var recovered: std.ArrayList(ChatMessage) = .empty;
    defer recovered.deinit(alloc);
    try session_runtime.appendExecutionMemoryChatMessages(alloc, &recovered, hooks.history_turns.items[0].assistant.execution);
    const pending = [_]ToolCall{toolCall("after-recovery", "run_command", "{\"command\":\"pwd\"}")};
    try recovered.append(alloc, .{ .role = .assistant, .tool_calls = &pending });
    const evidence = try permission_auto_classifier.selectPriorToolResults(alloc, recovered.items, pending[0].id);
    defer alloc.free(evidence.entries);
    try std.testing.expectEqual(@as(usize, 0), evidence.entries.len);
}

test "child live authority keeps exact write_file approval across two generation changes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    const calls = [_]ToolCall{toolCall(
        "write_1",
        "write_file",
        "{\"path\":\"note.txt\",\"content\":\"hello\\n\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{.{ .result = .{ .model_output = "wrote note.txt" } }};

    const Prompter = struct {
        prompts: usize = 0,

        fn request(
            raw: *anyopaque,
            resp_alloc: std.mem.Allocator,
            _: permission_request.PermissionRequest,
            _: ToolCall,
            _: ?*const diff.FileReview,
            _: ?[]const PermissionGrant,
        ) anyerror!permission_request.OwnedPermissionResponse {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.prompts += 1;
            // First prompt approves once; any second prompt denies so a lost
            // exact approval blocks execution instead of silently running.
            const decision: types.ToolPermissionDecision = if (self.prompts == 1) .once else .deny;
            return permission_request.OwnedPermissionResponse.init(resp_alloc, decision, null);
        }

        fn prompter(self: *@This()) permission_prompter.Prompter {
            return .{ .context = @ptrCast(self), .request_fn = request };
        }
    };
    var prompter = Prompter{};

    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const write_tools = [_]tool_dispatch.Tool{builtin_tools.write_file};

    const AdmissionContext = struct {
        workspace_root: []const u8,
        worker: *worker_runtime.WorkerRuntime,
        prompter: *Prompter,
        tools: []const tool_dispatch.Tool,

        fn request(
            raw: *anyopaque,
            arena: std.mem.Allocator,
            call: ToolCall,
            review_turn: permission_auto_classifier.ReviewTurnContext,
            permission_mode: types.PermissionMode,
            local_grants: []const PermissionGrant,
            live_authority: ?runtime_tool_contracts.LiveToolAuthority,
            revalidation: ?runtime_tool_contracts.LivePermissionRevalidation,
            advertised_dynamic_tool_names: []const []const u8,
        ) !command_admission.PermissionOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const input: tooling_tool_admission.Input = .{
                .workspace_root = self.workspace_root,
                .permission_grants = if (live_authority) |live| live.grants else &.{},
                .permission_rules = if (live_authority) |live| live.rules else .{},
                .tool_registry = .{ .tools = self.tools },
                .worker = self.worker,
                .advertised_dynamic_tool_names = advertised_dynamic_tool_names,
                .mcp_runtime = .{},
                .auto_classifier = permission_auto_classifier.Classifier.disabled(),
                .permission_prompter = self.prompter.prompter(),
                .permission_review_turn = review_turn,
            };
            if (revalidation) |rev| return switch (rev) {
                .action => |action| tooling_tool_admission.revalidateLiveActionPermissionOutcome(
                    input,
                    arena,
                    call,
                    permission_mode,
                    local_grants,
                    action.authority,
                    action.human_approval,
                ),
            };
            return tooling_tool_admission.requestPermissionOutcome(
                input,
                arena,
                call,
                permission_mode,
                local_grants,
            );
        }
    };
    var admission = AdmissionContext{
        .workspace_root = workspace,
        .worker = &worker,
        .prompter = &prompter,
        .tools = &write_tools,
    };
    hooks.permission_request_override = .{
        .context = &admission,
        .request_fn = AdmissionContext.request,
    };

    const AuthorityProvider = struct {
        calls: usize = 0,
        const tools = [_][]const u8{"write_file"};

        fn resolve(
            raw: *anyopaque,
            _: std.mem.Allocator,
            _: ToolCall,
            _: []const u8,
            _: []const u8,
            _: tool_dispatch.PermissionTargetKind,
        ) !runtime_deps.ResolvedLiveToolAuthority {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            const generation: u64 = switch (self.calls) {
                1 => 1,
                2 => 2,
                else => 3,
            };
            return .{
                .authority = .{
                    .generation = generation,
                    .root_id = "root",
                    .tools = &tools,
                    .integrations = &.{},
                    .rules = .{},
                    .grants = &.{},
                    .permission_mode = .ask,
                },
                .decision = .ask,
            };
        }
    };
    var authority = AuthorityProvider{};
    hooks.live_tool_authority = .{
        .context = &authority,
        .resolve_fn = AuthorityProvider.resolve,
    };

    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .ask;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 1), prompter.prompts);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqualStrings("write_file", hooks.executed_names.items[0]);
    try std.testing.expectEqual(@as(usize, 4), authority.calls);
}

test "child live authority reprompts and refuses write_file when symlink target changes between checks" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io_mod.getIo(), "dir-a", .default_dir);
    try tmp.dir.createDir(io_mod.getIo(), "dir-b", .default_dir);
    try tmp.dir.symLink(io_mod.getIo(), "dir-a", "link", .{ .is_directory = true });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    const trace_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "permission.trace" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "permission");

    const calls = [_]ToolCall{toolCall(
        "write_link",
        "write_file",
        "{\"path\":\"link/note.txt\",\"content\":\"hello\\n\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();

    const Prompter = struct {
        prompts: usize = 0,

        fn request(
            raw: *anyopaque,
            resp_alloc: std.mem.Allocator,
            _: permission_request.PermissionRequest,
            _: ToolCall,
            _: ?*const diff.FileReview,
            _: ?[]const PermissionGrant,
        ) anyerror!permission_request.OwnedPermissionResponse {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.prompts += 1;
            const decision: types.ToolPermissionDecision = if (self.prompts == 1) .once else .deny;
            return permission_request.OwnedPermissionResponse.init(resp_alloc, decision, null);
        }

        fn prompter(self: *@This()) permission_prompter.Prompter {
            return .{ .context = @ptrCast(self), .request_fn = request };
        }
    };
    var prompter = Prompter{};

    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const write_tools = [_]tool_dispatch.Tool{builtin_tools.write_file};

    const AdmissionContext = struct {
        workspace_root: []const u8,
        worker: *worker_runtime.WorkerRuntime,
        prompter: *Prompter,
        tools: []const tool_dispatch.Tool,

        fn request(
            raw: *anyopaque,
            arena: std.mem.Allocator,
            call: ToolCall,
            review_turn: permission_auto_classifier.ReviewTurnContext,
            permission_mode: types.PermissionMode,
            local_grants: []const PermissionGrant,
            live_authority: ?runtime_tool_contracts.LiveToolAuthority,
            revalidation: ?runtime_tool_contracts.LivePermissionRevalidation,
            advertised_dynamic_tool_names: []const []const u8,
        ) !command_admission.PermissionOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const input: tooling_tool_admission.Input = .{
                .workspace_root = self.workspace_root,
                .permission_grants = if (live_authority) |live| live.grants else &.{},
                .permission_rules = if (live_authority) |live| live.rules else .{},
                .tool_registry = .{ .tools = self.tools },
                .worker = self.worker,
                .advertised_dynamic_tool_names = advertised_dynamic_tool_names,
                .mcp_runtime = .{},
                .auto_classifier = permission_auto_classifier.Classifier.disabled(),
                .permission_prompter = self.prompter.prompter(),
                .permission_review_turn = review_turn,
            };
            if (revalidation) |rev| return switch (rev) {
                .action => |action| tooling_tool_admission.revalidateLiveActionPermissionOutcome(
                    input,
                    arena,
                    call,
                    permission_mode,
                    local_grants,
                    action.authority,
                    action.human_approval,
                ),
            };
            return tooling_tool_admission.requestPermissionOutcome(
                input,
                arena,
                call,
                permission_mode,
                local_grants,
            );
        }
    };
    var admission = AdmissionContext{
        .workspace_root = workspace,
        .worker = &worker,
        .prompter = &prompter,
        .tools = &write_tools,
    };
    hooks.permission_request_override = .{
        .context = &admission,
        .request_fn = AdmissionContext.request,
    };

    const AuthorityProvider = struct {
        calls: usize = 0,
        dir: std.Io.Dir,
        const tools = [_][]const u8{"write_file"};

        fn resolve(
            raw: *anyopaque,
            _: std.mem.Allocator,
            _: ToolCall,
            _: []const u8,
            _: []const u8,
            _: tool_dispatch.PermissionTargetKind,
        ) !runtime_deps.ResolvedLiveToolAuthority {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.calls == 2) {
                // Retarget the symlink to an unapproved directory when generation bumps.
                try self.dir.deleteFile(io_mod.getIo(), "link");
                try self.dir.symLink(io_mod.getIo(), "dir-b", "link", .{ .is_directory = true });
            }
            return .{
                .authority = .{
                    .generation = if (self.calls == 1) 1 else 2,
                    .root_id = "root",
                    .tools = &tools,
                    .integrations = &.{},
                    .rules = .{},
                    .grants = &.{},
                    .permission_mode = .ask,
                },
                .decision = .ask,
            };
        }
    };
    var authority = AuthorityProvider{ .dir = tmp.dir };
    hooks.live_tool_authority = .{
        .context = &authority,
        .resolve_fn = AuthorityProvider.resolve,
    };

    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .ask;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);
    debug_trace.shutdown();

    try std.testing.expectEqual(@as(usize, 2), prompter.prompts);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    const trace = try test_support.readTraceFile(alloc, trace_path, 8192);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "revalidation_reprompt") != null);
    try std.testing.expect(std.mem.find(u8, trace, "reason=target_or_policy_changed") != null);
}

const FileRevalidationPrompter = struct {
    prompts: usize = 0,
    decisions: []const types.ToolPermissionDecision = &.{ .once, .deny },

    fn request(
        raw: *anyopaque,
        resp_alloc: std.mem.Allocator,
        _: permission_request.PermissionRequest,
        _: ToolCall,
        _: ?*const diff.FileReview,
        _: ?[]const PermissionGrant,
    ) anyerror!permission_request.OwnedPermissionResponse {
        const self: *@This() = @ptrCast(@alignCast(raw));
        const idx = @min(self.prompts, self.decisions.len - 1);
        self.prompts += 1;
        return permission_request.OwnedPermissionResponse.init(resp_alloc, self.decisions[idx], null);
    }

    fn prompter(self: *@This()) permission_prompter.Prompter {
        return .{ .context = @ptrCast(self), .request_fn = request };
    }
};

const FileRevalidationAdmission = struct {
    workspace_root: []const u8,
    access_scope: ?workspace_access.AccessScope = null,
    permission_rules: types.PermissionRuleSet = .{},
    worker: *worker_runtime.WorkerRuntime,
    prompter: *FileRevalidationPrompter,
    tools: []const tool_dispatch.Tool,
    auto_classifier: ?permission_auto_classifier.Classifier = null,
    initial_grant_scope: ?file_mutation_contract.FileApprovalScope = null,
    permission_request_hook: ?permission_auto_classifier.PermissionRequestHook = null,

    fn request(
        raw: *anyopaque,
        arena: std.mem.Allocator,
        call: ToolCall,
        review_turn: permission_auto_classifier.ReviewTurnContext,
        permission_mode: types.PermissionMode,
        local_grants: []const PermissionGrant,
        live_authority: ?runtime_tool_contracts.LiveToolAuthority,
        revalidation: ?runtime_tool_contracts.LivePermissionRevalidation,
        advertised_dynamic_tool_names: []const []const u8,
    ) !command_admission.PermissionOutcome {
        const self: *@This() = @ptrCast(@alignCast(raw));
        var turn = review_turn;
        if (self.permission_request_hook) |hook| turn.permission_request_hook = hook;
        const input: tooling_tool_admission.Input = .{
            .workspace_root = self.workspace_root,
            .access_scope = self.access_scope,
            .permission_grants = if (live_authority) |live| live.grants else &.{},
            .permission_rules = if (live_authority) |live| live.rules else self.permission_rules,
            .tool_registry = .{ .tools = self.tools },
            .worker = self.worker,
            .advertised_dynamic_tool_names = advertised_dynamic_tool_names,
            .mcp_runtime = .{},
            .auto_classifier = self.auto_classifier orelse permission_auto_classifier.Classifier.disabled(),
            .permission_prompter = self.prompter.prompter(),
            .permission_review_turn = turn,
        };
        if (revalidation) |rev| return switch (rev) {
            .action => |action| tooling_tool_admission.revalidateLiveActionPermissionOutcome(
                input,
                arena,
                call,
                permission_mode,
                local_grants,
                action.authority,
                action.human_approval,
            ),
        };
        const outcome = try tooling_tool_admission.requestPermissionOutcome(
            input,
            arena,
            call,
            permission_mode,
            local_grants,
        );
        if (self.initial_grant_scope == null) {
            if (outcome.execution_authority) |authority| switch (authority) {
                .file_mutation => |file_auth| {
                    if (file_auth.grant_offer) |offer| {
                        self.initial_grant_scope = offer.scope;
                    }
                },
                else => {},
            };
        }
        return outcome;
    }
};

test "child live authority keeps exact edit_file approval across two generation changes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var f = try tmp.dir.createFile(io_mod.getIo(), "note.txt", .{});
        defer f.close(io_mod.getIo());
        try f.writeStreamingAll(io_mod.getIo(), "before\n");
    }
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    const calls = [_]ToolCall{toolCall(
        "edit_1",
        "edit_file",
        "{\"path\":\"note.txt\",\"old_string\":\"before\",\"new_string\":\"after\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{.{ .result = .{ .model_output = "edited note.txt" } }};

    var prompter = FileRevalidationPrompter{};
    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const edit_tools = [_]tool_dispatch.Tool{builtin_tools.edit_file};
    var admission = FileRevalidationAdmission{
        .workspace_root = workspace,
        .worker = &worker,
        .prompter = &prompter,
        .tools = &edit_tools,
    };
    hooks.permission_request_override = .{
        .context = &admission,
        .request_fn = FileRevalidationAdmission.request,
    };

    const AuthorityProvider = struct {
        calls: usize = 0,
        const tools = [_][]const u8{"edit_file"};

        fn resolve(
            raw: *anyopaque,
            _: std.mem.Allocator,
            _: ToolCall,
            _: []const u8,
            _: []const u8,
            _: tool_dispatch.PermissionTargetKind,
        ) !runtime_deps.ResolvedLiveToolAuthority {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            const generation: u64 = switch (self.calls) {
                1 => 1,
                2 => 2,
                else => 3,
            };
            return .{
                .authority = .{
                    .generation = generation,
                    .root_id = "root",
                    .tools = &tools,
                    .integrations = &.{},
                    .rules = .{},
                    .grants = &.{},
                    .permission_mode = .ask,
                },
                .decision = .ask,
            };
        }
    };
    var authority = AuthorityProvider{};
    hooks.live_tool_authority = .{
        .context = &authority,
        .resolve_fn = AuthorityProvider.resolve,
    };

    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .ask;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 1), prompter.prompts);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqualStrings("edit_file", hooks.executed_names.items[0]);
    try std.testing.expectEqual(@as(usize, 4), authority.calls);
}

test "child live authority reprompts and refuses edit_file when symlink target changes between checks" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io_mod.getIo(), "dir-a", .default_dir);
    try tmp.dir.createDir(io_mod.getIo(), "dir-b", .default_dir);
    inline for (.{ "dir-a/note.txt", "dir-b/note.txt" }) |sub_path| {
        var f = try tmp.dir.createFile(io_mod.getIo(), sub_path, .{});
        defer f.close(io_mod.getIo());
        try f.writeStreamingAll(io_mod.getIo(), "before\n");
    }
    try tmp.dir.symLink(io_mod.getIo(), "dir-a", "link", .{ .is_directory = true });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    const trace_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "edit-permission.trace" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "permission");

    const calls = [_]ToolCall{toolCall(
        "edit_link",
        "edit_file",
        "{\"path\":\"link/note.txt\",\"old_string\":\"before\",\"new_string\":\"after\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();

    var prompter = FileRevalidationPrompter{};
    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const edit_tools = [_]tool_dispatch.Tool{builtin_tools.edit_file};
    var admission = FileRevalidationAdmission{
        .workspace_root = workspace,
        .worker = &worker,
        .prompter = &prompter,
        .tools = &edit_tools,
    };
    hooks.permission_request_override = .{
        .context = &admission,
        .request_fn = FileRevalidationAdmission.request,
    };

    const AuthorityProvider = struct {
        calls: usize = 0,
        dir: std.Io.Dir,
        const tools = [_][]const u8{"edit_file"};

        fn resolve(
            raw: *anyopaque,
            _: std.mem.Allocator,
            _: ToolCall,
            _: []const u8,
            _: []const u8,
            _: tool_dispatch.PermissionTargetKind,
        ) !runtime_deps.ResolvedLiveToolAuthority {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.calls == 2) {
                try self.dir.deleteFile(io_mod.getIo(), "link");
                try self.dir.symLink(io_mod.getIo(), "dir-b", "link", .{ .is_directory = true });
            }
            return .{
                .authority = .{
                    .generation = if (self.calls == 1) 1 else 2,
                    .root_id = "root",
                    .tools = &tools,
                    .integrations = &.{},
                    .rules = .{},
                    .grants = &.{},
                    .permission_mode = .ask,
                },
                .decision = .ask,
            };
        }
    };
    var authority = AuthorityProvider{ .dir = tmp.dir };
    hooks.live_tool_authority = .{
        .context = &authority,
        .resolve_fn = AuthorityProvider.resolve,
    };

    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .ask;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);
    debug_trace.shutdown();

    try std.testing.expectEqual(@as(usize, 2), prompter.prompts);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    const trace = try test_support.readTraceFile(alloc, trace_path, 8192);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "revalidation_reprompt") != null);
    try std.testing.expect(std.mem.find(u8, trace, "reason=target_or_policy_changed") != null);
}

test "child live authority keeps exact external write_file approval across two generation changes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io_mod.getIo(), "workspace", .default_dir);
    try tmp.dir.createDir(io_mod.getIo(), "external", .default_dir);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);
    const ext_target = try std.Io.Dir.path.join(alloc, &.{ external, "note.txt" });
    defer alloc.free(ext_target);
    const args_json = try alloc.print("{{\"path\":\"{s}\",\"content\":\"hello\\n\"}}", .{ext_target});
    defer alloc.free(args_json);

    const ext_entries = [_]workspace_access.Entry{.{
        .path = external,
        .saved = true,
        .command_line = false,
        .available = true,
        .active = true,
    }};
    const scope = workspace_access.AccessScope{
        .primary_directory = workspace,
        .additional_directories = &ext_entries,
    };

    const calls = [_]ToolCall{toolCall("ext_write_1", "write_file", args_json)};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{.{ .result = .{ .model_output = "wrote external note.txt" } }};

    var prompter = FileRevalidationPrompter{};
    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const write_tools = [_]tool_dispatch.Tool{builtin_tools.write_file};
    var admission = FileRevalidationAdmission{
        .workspace_root = workspace,
        .access_scope = scope,
        .worker = &worker,
        .prompter = &prompter,
        .tools = &write_tools,
    };
    hooks.permission_request_override = .{
        .context = &admission,
        .request_fn = FileRevalidationAdmission.request,
    };

    const AuthorityProvider = struct {
        calls: usize = 0,
        const tools = [_][]const u8{"write_file"};

        fn resolve(
            raw: *anyopaque,
            _: std.mem.Allocator,
            _: ToolCall,
            _: []const u8,
            _: []const u8,
            _: tool_dispatch.PermissionTargetKind,
        ) !runtime_deps.ResolvedLiveToolAuthority {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            const generation: u64 = switch (self.calls) {
                1 => 1,
                2 => 2,
                else => 3,
            };
            return .{
                .authority = .{
                    .generation = generation,
                    .root_id = "root",
                    .tools = &tools,
                    .integrations = &.{},
                    .rules = .{},
                    .grants = &.{},
                    .permission_mode = .ask,
                },
                .decision = .ask,
            };
        }
    };
    var authority = AuthorityProvider{};
    hooks.live_tool_authority = .{
        .context = &authority,
        .resolve_fn = AuthorityProvider.resolve,
    };

    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .ask;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expect(admission.initial_grant_scope != null);
    try std.testing.expect(admission.initial_grant_scope.? == .external_tree);
    try std.testing.expectEqual(@as(usize, 1), prompter.prompts);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqualStrings("write_file", hooks.executed_names.items[0]);
    try std.testing.expectEqual(@as(usize, 4), authority.calls);
}

test "child live authority reprompts and refuses external write_file when target moves in the external tree" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io_mod.getIo(), "workspace", .default_dir);
    try tmp.dir.createDir(io_mod.getIo(), "external", .default_dir);
    try tmp.dir.createDir(io_mod.getIo(), "external/dir-a", .default_dir);
    try tmp.dir.createDir(io_mod.getIo(), "external/dir-b", .default_dir);
    try tmp.dir.symLink(io_mod.getIo(), "dir-a", "external/ext_link", .{ .is_directory = true });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);
    const ext_link_target = try std.Io.Dir.path.join(alloc, &.{ external, "ext_link", "note.txt" });
    defer alloc.free(ext_link_target);
    const args_json = try alloc.print("{{\"path\":\"{s}\",\"content\":\"hello\\n\"}}", .{ext_link_target});
    defer alloc.free(args_json);

    const trace_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "ext-retarget.trace" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "permission");

    const ext_entries = [_]workspace_access.Entry{.{
        .path = external,
        .saved = true,
        .command_line = false,
        .available = true,
        .active = true,
    }};
    const scope = workspace_access.AccessScope{
        .primary_directory = workspace,
        .additional_directories = &ext_entries,
    };

    const calls = [_]ToolCall{toolCall(
        "ext_write_link",
        "write_file",
        args_json,
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();

    var prompter = FileRevalidationPrompter{};
    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const write_tools = [_]tool_dispatch.Tool{builtin_tools.write_file};
    var admission = FileRevalidationAdmission{
        .workspace_root = workspace,
        .access_scope = scope,
        .worker = &worker,
        .prompter = &prompter,
        .tools = &write_tools,
    };
    hooks.permission_request_override = .{
        .context = &admission,
        .request_fn = FileRevalidationAdmission.request,
    };

    const AuthorityProvider = struct {
        calls: usize = 0,
        dir: std.Io.Dir,
        const tools = [_][]const u8{"write_file"};

        fn resolve(
            raw: *anyopaque,
            _: std.mem.Allocator,
            _: ToolCall,
            _: []const u8,
            _: []const u8,
            _: tool_dispatch.PermissionTargetKind,
        ) !runtime_deps.ResolvedLiveToolAuthority {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.calls == 2) {
                try self.dir.deleteFile(io_mod.getIo(), "external/ext_link");
                try self.dir.symLink(io_mod.getIo(), "dir-b", "external/ext_link", .{ .is_directory = true });
            }
            return .{
                .authority = .{
                    .generation = if (self.calls == 1) 1 else 2,
                    .root_id = "root",
                    .tools = &tools,
                    .integrations = &.{},
                    .rules = .{},
                    .grants = &.{},
                    .permission_mode = .ask,
                },
                .decision = .ask,
            };
        }
    };
    var authority = AuthorityProvider{ .dir = tmp.dir };
    hooks.live_tool_authority = .{
        .context = &authority,
        .resolve_fn = AuthorityProvider.resolve,
    };

    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .ask;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);
    debug_trace.shutdown();

    try std.testing.expect(admission.initial_grant_scope != null);
    try std.testing.expect(admission.initial_grant_scope.? == .external_tree);
    try std.testing.expectEqual(@as(usize, 2), prompter.prompts);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    const trace = try test_support.readTraceFile(alloc, trace_path, 8192);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "revalidation_reprompt") != null);
    try std.testing.expect(std.mem.find(u8, trace, "reason=target_or_policy_changed") != null);
}

test "O1: orchestrator always on ext_a retargeted to ext_b answered once stores no ext_b grant and asks again" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    try tmp.dir.createDirPath(std.testing.io, "ext_a");
    try tmp.dir.createDirPath(std.testing.io, "ext_b");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const ext_a = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "ext_a");
    defer alloc.free(ext_a);
    const ext_b = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "ext_b");
    defer alloc.free(ext_b);
    try tmp.dir.symLink(std.testing.io, ext_a, "workspace/link", .{ .is_directory = true });

    const first_args = try alloc.print("{{\"path\":\"{s}/link/note.txt\",\"content\":\"hello\\n\"}}", .{workspace});
    defer alloc.free(first_args);
    const second_args = try alloc.print("{{\"path\":\"{s}/second.txt\",\"content\":\"again\\n\"}}", .{ext_b});
    defer alloc.free(second_args);
    const first_call = [_]ToolCall{toolCall("write_ext_1", "write_file", first_args)};
    const second_call = [_]ToolCall{toolCall("write_ext_2", "write_file", second_args)};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &first_call },
        .{ .tool_calls = &second_call },
        .{ .content = "done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{ .{ .result = .{ .model_output = "wrote" } }, .{ .result = .{ .model_output = "wrote2" } } };

    var prompter = FileRevalidationPrompter{ .decisions = &.{ .always, .once, .deny } };
    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const write_tools = [_]tool_dispatch.Tool{builtin_tools.write_file};
    var admission = FileRevalidationAdmission{
        .workspace_root = workspace,
        .worker = &worker,
        .prompter = &prompter,
        .tools = &write_tools,
    };
    hooks.permission_request_override = .{ .context = &admission, .request_fn = FileRevalidationAdmission.request };

    const AuthorityProvider = struct {
        calls: usize = 0,
        tmp_dir: *std.testing.TmpDir,
        ext_b: []const u8,
        hooks_ptr: *FakeAgentRuntimeDeps,
        const tools = [_][]const u8{"write_file"};

        fn resolve(
            raw: *anyopaque,
            _: std.mem.Allocator,
            _: ToolCall,
            _: []const u8,
            _: []const u8,
            _: tool_dispatch.PermissionTargetKind,
        ) !runtime_deps.ResolvedLiveToolAuthority {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.calls == 2) {
                try self.tmp_dir.dir.deleteFile(std.testing.io, "workspace/link");
                try self.tmp_dir.dir.symLink(std.testing.io, self.ext_b, "workspace/link", .{ .is_directory = true });
            }
            const gen: u64 = if (self.calls == 1) 1 else 2;
            return .{
                .authority = .{
                    .generation = gen,
                    .root_id = "root",
                    .tools = &tools,
                    .integrations = &.{},
                    .rules = .{},
                    .grants = self.hooks_ptr.propagated_grants.items,
                    .permission_mode = .ask,
                },
                .decision = .ask,
            };
        }
    };
    var authority = AuthorityProvider{ .tmp_dir = &tmp, .ext_b = ext_b, .hooks_ptr = &hooks };
    hooks.live_tool_authority = .{ .context = &authority, .resolve_fn = AuthorityProvider.resolve };

    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .ask;
    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 0), hooks.propagated_grants.items.len);
    try std.testing.expectEqual(@as(usize, 3), prompter.prompts);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
}

test "O2: orchestrator once on a retargeted to b answered always stores b grant and skips later prompt" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace/a");
    try tmp.dir.createDirPath(std.testing.io, "workspace/b");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const b_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace/b");
    defer alloc.free(b_dir);
    try tmp.dir.symLink(std.testing.io, "a", "workspace/link", .{ .is_directory = true });

    const first_args = try alloc.print("{{\"path\":\"{s}/link/note.txt\",\"content\":\"hello\\n\"}}", .{workspace});
    defer alloc.free(first_args);
    const second_args = try alloc.print("{{\"path\":\"{s}/second.txt\",\"content\":\"again\\n\"}}", .{b_dir});
    defer alloc.free(second_args);
    const first_call = [_]ToolCall{toolCall("write_ws_1", "write_file", first_args)};
    const second_call = [_]ToolCall{toolCall("write_ws_2", "write_file", second_args)};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &first_call },
        .{ .tool_calls = &second_call },
        .{ .content = "done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{ .{ .result = .{ .model_output = "wrote" } }, .{ .result = .{ .model_output = "wrote2" } } };

    var prompter = FileRevalidationPrompter{ .decisions = &.{ .once, .always, .deny } };
    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const write_tools = [_]tool_dispatch.Tool{builtin_tools.write_file};
    var admission = FileRevalidationAdmission{
        .workspace_root = workspace,
        .worker = &worker,
        .prompter = &prompter,
        .tools = &write_tools,
    };
    hooks.permission_request_override = .{ .context = &admission, .request_fn = FileRevalidationAdmission.request };

    const AuthorityProvider = struct {
        calls: usize = 0,
        tmp_dir: *std.testing.TmpDir,
        hooks_ptr: *FakeAgentRuntimeDeps,
        const tools = [_][]const u8{"write_file"};

        fn resolve(
            raw: *anyopaque,
            _: std.mem.Allocator,
            _: ToolCall,
            _: []const u8,
            _: []const u8,
            _: tool_dispatch.PermissionTargetKind,
        ) !runtime_deps.ResolvedLiveToolAuthority {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.calls == 2) {
                try self.tmp_dir.dir.deleteFile(std.testing.io, "workspace/link");
                try self.tmp_dir.dir.symLink(std.testing.io, "b", "workspace/link", .{ .is_directory = true });
            }
            const gen: u64 = switch (self.calls) {
                1 => 1,
                2, 3 => 2,
                4 => 3,
                else => 4,
            };
            return .{
                .authority = .{
                    .generation = gen,
                    .root_id = "root",
                    .tools = &tools,
                    .integrations = &.{},
                    .rules = .{},
                    .grants = self.hooks_ptr.propagated_grants.items,
                    .permission_mode = .ask,
                },
                .decision = .ask,
            };
        }
    };
    var authority = AuthorityProvider{ .tmp_dir = &tmp, .hooks_ptr = &hooks };
    hooks.live_tool_authority = .{ .context = &authority, .resolve_fn = AuthorityProvider.resolve };

    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .ask;
    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expect(hooks.propagated_grants.items.len > 0);
    const second_target = try std.Io.Dir.path.join(alloc, &.{ b_dir, "second.txt" });
    defer alloc.free(second_target);
    try std.testing.expect(permissions.sessionGrantAllowed(hooks.propagated_grants.items, "write_file", second_target));
    try std.testing.expectEqual(@as(usize, 2), prompter.prompts);
    try std.testing.expectEqual(@as(usize, 2), hooks.executed_names.items.len);
}

test "O3: one call answered once on a, reprompted always on b, survives another authority bump without a third prompt" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace/a");
    try tmp.dir.createDirPath(std.testing.io, "workspace/b");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const b_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace/b");
    defer alloc.free(b_dir);
    try tmp.dir.symLink(std.testing.io, "a", "workspace/link", .{ .is_directory = true });

    const args_json = try alloc.print("{{\"path\":\"{s}/link/note.txt\",\"content\":\"hello\\n\"}}", .{workspace});
    defer alloc.free(args_json);
    const calls = [_]ToolCall{toolCall("write_ws_1", "write_file", args_json)};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{.{ .result = .{ .model_output = "wrote" } }};

    var prompter = FileRevalidationPrompter{ .decisions = &.{ .once, .always, .deny } };
    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const write_tools = [_]tool_dispatch.Tool{builtin_tools.write_file};
    var admission = FileRevalidationAdmission{
        .workspace_root = workspace,
        .worker = &worker,
        .prompter = &prompter,
        .tools = &write_tools,
    };
    hooks.permission_request_override = .{ .context = &admission, .request_fn = FileRevalidationAdmission.request };

    const AuthorityProvider = struct {
        calls: usize = 0,
        tmp_dir: *std.testing.TmpDir,
        const tools = [_][]const u8{"write_file"};

        fn resolve(
            raw: *anyopaque,
            _: std.mem.Allocator,
            _: ToolCall,
            _: []const u8,
            _: []const u8,
            _: tool_dispatch.PermissionTargetKind,
        ) !runtime_deps.ResolvedLiveToolAuthority {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.calls == 2) {
                try self.tmp_dir.dir.deleteFile(std.testing.io, "workspace/link");
                try self.tmp_dir.dir.symLink(std.testing.io, "b", "workspace/link", .{ .is_directory = true });
            }
            // Gen 1 -> Gen 2 (retarget to b/, reprompt -> .always) -> Gen 3 (another
            // authority change on the same target b/ before execution).
            const gen: u64 = switch (self.calls) {
                1 => 1,
                2 => 2,
                else => 3,
            };
            return .{
                .authority = .{
                    .generation = gen,
                    .root_id = "root",
                    .tools = &tools,
                    .integrations = &.{},
                    .rules = .{},
                    .grants = &.{},
                    .permission_mode = .ask,
                },
                .decision = .ask,
            };
        }
    };
    var authority = AuthorityProvider{ .tmp_dir = &tmp };
    hooks.live_tool_authority = .{ .context = &authority, .resolve_fn = AuthorityProvider.resolve };

    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .ask;
    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 2), prompter.prompts);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expect(hooks.propagated_grants.items.len > 0);
    const b_note = try std.Io.Dir.path.join(alloc, &.{ b_dir, "note.txt" });
    defer alloc.free(b_note);
    try std.testing.expect(permissions.sessionGrantAllowed(hooks.propagated_grants.items, "write_file", b_note));
}

test "B1850 O1: orchestrator always on ext_a retargeted to ext_b in auto must not persist ext_b grant" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    try tmp.dir.createDirPath(std.testing.io, "ext_a");
    try tmp.dir.createDirPath(std.testing.io, "ext_b");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const ext_a = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "ext_a");
    defer alloc.free(ext_a);
    const ext_b = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "ext_b");
    defer alloc.free(ext_b);
    try tmp.dir.symLink(std.testing.io, ext_a, "workspace/link", .{ .is_directory = true });

    const first_args = try alloc.print("{{\"path\":\"{s}/link/note.txt\",\"content\":\"hello\\n\"}}", .{workspace});
    defer alloc.free(first_args);
    const second_args = try alloc.print("{{\"path\":\"{s}/second.txt\",\"content\":\"again\\n\"}}", .{ext_b});
    defer alloc.free(second_args);
    const first_call = [_]ToolCall{toolCall("write_ext_1", "write_file", first_args)};
    const second_call = [_]ToolCall{toolCall("write_ext_2", "write_file", second_args)};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &first_call },
        .{ .tool_calls = &second_call },
        .{ .content = "done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{ .{ .result = .{ .model_output = "wrote" } }, .{ .result = .{ .model_output = "wrote2" } } };

    var prompter = FileRevalidationPrompter{ .decisions = &.{ .always, .deny } };
    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const write_tools = [_]tool_dispatch.Tool{builtin_tools.write_file};
    var admission = FileRevalidationAdmission{
        .workspace_root = workspace,
        .worker = &worker,
        .prompter = &prompter,
        .tools = &write_tools,
    };
    hooks.permission_request_override = .{ .context = &admission, .request_fn = FileRevalidationAdmission.request };

    const AuthorityProvider = struct {
        calls: usize = 0,
        tmp_dir: *std.testing.TmpDir,
        ext_b: []const u8,
        hooks_ptr: *FakeAgentRuntimeDeps,
        const tools = [_][]const u8{"write_file"};

        fn resolve(
            raw: *anyopaque,
            _: std.mem.Allocator,
            _: ToolCall,
            _: []const u8,
            _: []const u8,
            _: tool_dispatch.PermissionTargetKind,
        ) !runtime_deps.ResolvedLiveToolAuthority {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.calls == 2) {
                try self.tmp_dir.dir.deleteFile(std.testing.io, "workspace/link");
                try self.tmp_dir.dir.symLink(std.testing.io, self.ext_b, "workspace/link", .{ .is_directory = true });
            }
            const gen: u64 = switch (self.calls) {
                1 => 1,
                2, 3 => 2,
                else => 3,
            };
            return .{
                .authority = .{
                    .generation = gen,
                    .root_id = "root",
                    .tools = &tools,
                    .integrations = &.{},
                    .rules = .{},
                    .grants = self.hooks_ptr.propagated_grants.items,
                    .permission_mode = if (self.calls == 2 or self.calls == 3) .auto else .ask,
                },
                .decision = .ask,
            };
        }
    };
    var authority = AuthorityProvider{ .tmp_dir = &tmp, .ext_b = ext_b, .hooks_ptr = &hooks };
    hooks.live_tool_authority = .{ .context = &authority, .resolve_fn = AuthorityProvider.resolve };

    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .ask;
    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    const ext_b_second = try std.Io.Dir.path.join(alloc, &.{ ext_b, "second.txt" });
    defer alloc.free(ext_b_second);
    try std.testing.expect(!permissions.sessionGrantAllowed(hooks.propagated_grants.items, "write_file", ext_b_second));
    try std.testing.expectEqual(@as(usize, 2), prompter.prompts);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
}

test "B1850 O2: orchestrator always on ext_a retargeted to existing ext_b file cleared by auto classifier asks in ask mode" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    try tmp.dir.createDirPath(std.testing.io, "ext_a");
    try tmp.dir.createDirPath(std.testing.io, "ext_b");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ext_b/note.txt", .data = "existing\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ext_b/second.txt", .data = "existing2\n" });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const ext_a = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "ext_a");
    defer alloc.free(ext_a);
    const ext_b = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "ext_b");
    defer alloc.free(ext_b);
    try tmp.dir.symLink(std.testing.io, ext_a, "workspace/link", .{ .is_directory = true });

    const first_args = try alloc.print("{{\"path\":\"{s}/link/note.txt\",\"content\":\"hello\\n\"}}", .{workspace});
    defer alloc.free(first_args);
    const second_args = try alloc.print("{{\"path\":\"{s}/second.txt\",\"content\":\"again\\n\"}}", .{ext_b});
    defer alloc.free(second_args);
    const first_call = [_]ToolCall{toolCall("write_ext_1", "write_file", first_args)};
    const second_call = [_]ToolCall{toolCall("write_ext_2", "write_file", second_args)};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &first_call },
        .{ .tool_calls = &second_call },
        .{ .content = "done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{ .{ .result = .{ .model_output = "wrote" } }, .{ .result = .{ .model_output = "wrote2" } } };

    const ClearClassifier = struct {
        calls: usize = 0,
        fn classify(raw: *anyopaque, resp_alloc: std.mem.Allocator, _: permission_auto_classifier.ReviewRequest) anyerror!permission_auto_classifier.ParseOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return .{ .valid = .{
                .risk = .low,
                .decision = .clear,
                .rationale = try resp_alloc.dupe(u8, "test clear"),
            } };
        }
    };
    var clear = ClearClassifier{};
    var prompter = FileRevalidationPrompter{ .decisions = &.{ .always, .deny } };
    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const write_tools = [_]tool_dispatch.Tool{builtin_tools.write_file};
    var admission = FileRevalidationAdmission{
        .workspace_root = workspace,
        .worker = &worker,
        .prompter = &prompter,
        .tools = &write_tools,
        .auto_classifier = permission_auto_classifier.Classifier.withOverride(@ptrCast(&clear), ClearClassifier.classify),
    };
    hooks.permission_request_override = .{ .context = &admission, .request_fn = FileRevalidationAdmission.request };

    const AuthorityProvider = struct {
        calls: usize = 0,
        tmp_dir: *std.testing.TmpDir,
        ext_b: []const u8,
        hooks_ptr: *FakeAgentRuntimeDeps,
        const tools = [_][]const u8{"write_file"};

        fn resolve(
            raw: *anyopaque,
            _: std.mem.Allocator,
            _: ToolCall,
            _: []const u8,
            _: []const u8,
            _: tool_dispatch.PermissionTargetKind,
        ) !runtime_deps.ResolvedLiveToolAuthority {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.calls == 2) {
                try self.tmp_dir.dir.deleteFile(std.testing.io, "workspace/link");
                try self.tmp_dir.dir.symLink(std.testing.io, self.ext_b, "workspace/link", .{ .is_directory = true });
            }
            const gen: u64 = switch (self.calls) {
                1 => 1,
                2, 3 => 2,
                else => 3,
            };
            return .{
                .authority = .{
                    .generation = gen,
                    .root_id = "root",
                    .tools = &tools,
                    .integrations = &.{},
                    .rules = .{},
                    .grants = self.hooks_ptr.propagated_grants.items,
                    .permission_mode = if (self.calls == 2 or self.calls == 3) .auto else .ask,
                },
                .decision = .ask,
            };
        }
    };
    var authority = AuthorityProvider{ .tmp_dir = &tmp, .ext_b = ext_b, .hooks_ptr = &hooks };
    hooks.live_tool_authority = .{ .context = &authority, .resolve_fn = AuthorityProvider.resolve };

    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .ask;
    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    const ext_b_second = try std.Io.Dir.path.join(alloc, &.{ ext_b, "second.txt" });
    defer alloc.free(ext_b_second);
    try std.testing.expectEqual(@as(usize, 1), clear.calls);
    try std.testing.expect(!permissions.sessionGrantAllowed(hooks.propagated_grants.items, "write_file", ext_b_second));
    try std.testing.expectEqual(@as(usize, 2), prompter.prompts);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
}

test "B1796 O1: orchestrator once on ext_a retargeted to new ext_b file in auto must not pass ext_b offer to execution grants" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    try tmp.dir.createDirPath(std.testing.io, "ext_a");
    try tmp.dir.createDirPath(std.testing.io, "ext_b");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const ext_a = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "ext_a");
    defer alloc.free(ext_a);
    const ext_b = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "ext_b");
    defer alloc.free(ext_b);
    try tmp.dir.symLink(std.testing.io, ext_a, "workspace/link", .{ .is_directory = true });

    const first_args = try alloc.print("{{\"path\":\"{s}/link/note.txt\",\"content\":\"hello\\n\"}}", .{workspace});
    defer alloc.free(first_args);
    const first_call = [_]ToolCall{toolCall("write_ext_1", "write_file", first_args)};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &first_call },
        .{ .content = "done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{.{ .result = .{ .model_output = "wrote" } }};

    var prompter = FileRevalidationPrompter{ .decisions = &.{ .once, .deny } };
    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const write_tools = [_]tool_dispatch.Tool{builtin_tools.write_file};
    var admission = FileRevalidationAdmission{
        .workspace_root = workspace,
        .worker = &worker,
        .prompter = &prompter,
        .tools = &write_tools,
    };
    hooks.permission_request_override = .{ .context = &admission, .request_fn = FileRevalidationAdmission.request };

    const AuthorityProvider = struct {
        calls: usize = 0,
        tmp_dir: *std.testing.TmpDir,
        ext_b: []const u8,
        hooks_ptr: *FakeAgentRuntimeDeps,
        const tools = [_][]const u8{"write_file"};

        fn resolve(
            raw: *anyopaque,
            _: std.mem.Allocator,
            _: ToolCall,
            _: []const u8,
            _: []const u8,
            _: tool_dispatch.PermissionTargetKind,
        ) !runtime_deps.ResolvedLiveToolAuthority {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.calls == 2) {
                try self.tmp_dir.dir.deleteFile(std.testing.io, "workspace/link");
                try self.tmp_dir.dir.symLink(std.testing.io, self.ext_b, "workspace/link", .{ .is_directory = true });
            }
            const gen: u64 = switch (self.calls) {
                1 => 1,
                else => 2,
            };
            return .{
                .authority = .{
                    .generation = gen,
                    .root_id = "root",
                    .tools = &tools,
                    .integrations = &.{},
                    .rules = .{},
                    .grants = self.hooks_ptr.propagated_grants.items,
                    .permission_mode = if (self.calls >= 2) .auto else .ask,
                },
                .decision = .ask,
            };
        }
    };
    var authority = AuthorityProvider{ .tmp_dir = &tmp, .ext_b = ext_b, .hooks_ptr = &hooks };
    hooks.live_tool_authority = .{ .context = &authority, .resolve_fn = AuthorityProvider.resolve };

    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .ask;
    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    const ext_b_other = try std.Io.Dir.path.join(alloc, &.{ ext_b, "other.txt" });
    defer alloc.free(ext_b_other);
    try std.testing.expectEqual(@as(usize, 0), hooks.propagated_grants.items.len);
    try std.testing.expect(!permissions.sessionGrantAllowed(hooks.last_execute_grants.items, "write_file", ext_b_other));
    try std.testing.expectEqual(@as(usize, 1), prompter.prompts);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
}

test "1795_O1: orchestrator external no-op write under read ask answered once survives recheck without second prompt or session grant" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    try tmp.dir.createDirPath(std.testing.io, "external");
    {
        var f = try tmp.dir.createFile(std.testing.io, "external/secret.txt", .{});
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, "same\n");
    }
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);
    const secret_path = try std.Io.Dir.path.join(alloc, &.{ external, "secret.txt" });
    defer alloc.free(secret_path);

    const args_json = try alloc.print("{{\"path\":\"{s}\",\"content\":\"same\\n\"}}", .{secret_path});
    defer alloc.free(args_json);
    const calls = [_]ToolCall{toolCall("noop_ext_write", "write_file", args_json)};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{.{ .result = .{ .model_output = "matches" } }};

    var prompter = FileRevalidationPrompter{ .decisions = &.{ .once, .deny } };
    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const write_tools = [_]tool_dispatch.Tool{builtin_tools.write_file};
    var admission = FileRevalidationAdmission{
        .workspace_root = workspace,
        .worker = &worker,
        .prompter = &prompter,
        .tools = &write_tools,
    };
    hooks.permission_request_override = .{ .context = &admission, .request_fn = FileRevalidationAdmission.request };

    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("read_file"),
        .pattern = @constCast("*"),
        .action = .ask,
    }};
    const AuthorityProvider = struct {
        calls: usize = 0,
        rules: []types.PermissionRule,
        const tools = [_][]const u8{"write_file"};

        fn resolve(
            raw: *anyopaque,
            _: std.mem.Allocator,
            _: ToolCall,
            _: []const u8,
            _: []const u8,
            _: tool_dispatch.PermissionTargetKind,
        ) !runtime_deps.ResolvedLiveToolAuthority {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            const gen: u64 = if (self.calls == 1) 1 else 2;
            return .{
                .authority = .{
                    .generation = gen,
                    .root_id = "root",
                    .tools = &tools,
                    .integrations = &.{},
                    .rules = .{ .rules = self.rules },
                    .grants = &.{},
                    .permission_mode = .ask,
                },
                .decision = .ask,
            };
        }
    };
    var authority = AuthorityProvider{ .rules = &rules };
    hooks.live_tool_authority = .{ .context = &authority, .resolve_fn = AuthorityProvider.resolve };

    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .ask;
    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 1), prompter.prompts);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.propagated_grants.items.len);
}

test "1998_O1: orchestrator always on external no-op write survives recheck with edit grant and prompts on symlink retarget" {
    const alloc = std.testing.allocator;

    // Part A: external no-op write answered .always keeps 1 prompt, executes, and stores edit-only session grant.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(std.testing.io, "workspace");
        try tmp.dir.createDirPath(std.testing.io, "external");
        {
            var f = try tmp.dir.createFile(std.testing.io, "external/secret.txt", .{});
            defer f.close(std.testing.io);
            try f.writeStreamingAll(std.testing.io, "same\n");
        }
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        defer alloc.free(workspace);
        const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
        defer alloc.free(external);
        const secret_path = try std.Io.Dir.path.join(alloc, &.{ external, "secret.txt" });
        defer alloc.free(secret_path);

        const args_json = try alloc.print("{{\"path\":\"{s}\",\"content\":\"same\\n\"}}", .{secret_path});
        defer alloc.free(args_json);
        const calls = [_]ToolCall{toolCall("noop_always_ext", "write_file", args_json)};
        const completions = [_]FakeCompletion{
            .{ .tool_calls = &calls },
            .{ .content = "done" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.exec_plans = &.{.{ .result = .{ .model_output = "matches" } }};

        var prompter = FileRevalidationPrompter{ .decisions = &.{ .always, .once } };
        var worker: worker_runtime.WorkerRuntime = .{};
        defer worker.deinit(alloc);
        const write_tools = [_]tool_dispatch.Tool{builtin_tools.write_file};
        var admission = FileRevalidationAdmission{
            .workspace_root = workspace,
            .worker = &worker,
            .prompter = &prompter,
            .tools = &write_tools,
        };
        hooks.permission_request_override = .{ .context = &admission, .request_fn = FileRevalidationAdmission.request };

        var rules = [_]types.PermissionRule{.{
            .permission = @constCast("read_file"),
            .pattern = @constCast("*"),
            .action = .ask,
        }};
        const AuthorityProvider = struct {
            calls: usize = 0,
            rules: []types.PermissionRule,
            const tools = [_][]const u8{"write_file"};

            fn resolve(
                raw: *anyopaque,
                _: std.mem.Allocator,
                _: ToolCall,
                _: []const u8,
                _: []const u8,
                _: tool_dispatch.PermissionTargetKind,
            ) !runtime_deps.ResolvedLiveToolAuthority {
                const self: *@This() = @ptrCast(@alignCast(raw));
                self.calls += 1;
                const generation: u64 = switch (self.calls) {
                    1 => 1,
                    2 => 2,
                    else => 3,
                };
                return .{
                    .authority = .{
                        .generation = generation,
                        .root_id = "root",
                        .tools = &tools,
                        .integrations = &.{},
                        .rules = .{ .rules = self.rules },
                        .grants = &.{},
                        .permission_mode = .ask,
                    },
                    .decision = .ask,
                };
            }
        };
        var authority = AuthorityProvider{ .rules = &rules };
        hooks.live_tool_authority = .{ .context = &authority, .resolve_fn = AuthorityProvider.resolve };

        var fixture = PromptFixture{ .workspace_root = workspace };
        var job = fixture.job();
        job.permission_mode = .ask;
        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        try std.testing.expectEqual(@as(usize, 1), prompter.prompts);
        try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
        try std.testing.expectEqual(@as(usize, 1), hooks.propagated_grants.items.len);
        try std.testing.expect(permissions.sessionGrantAllowed(hooks.propagated_grants.items, "write_file", secret_path));
        try std.testing.expect(!permissions.sessionGrantAllowed(hooks.propagated_grants.items, "read_file", secret_path));
    }

    // Part B: retargeting symlink to another external file before recheck must prompt again.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(std.testing.io, "workspace");
        try tmp.dir.createDirPath(std.testing.io, "ext_a");
        try tmp.dir.createDirPath(std.testing.io, "ext_b");
        {
            var f = try tmp.dir.createFile(std.testing.io, "ext_a/secret.txt", .{});
            defer f.close(std.testing.io);
            try f.writeStreamingAll(std.testing.io, "same\n");
        }
        {
            var f = try tmp.dir.createFile(std.testing.io, "ext_b/secret.txt", .{});
            defer f.close(std.testing.io);
            try f.writeStreamingAll(std.testing.io, "same\n");
        }
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        defer alloc.free(workspace);
        const ext_a = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "ext_a");
        defer alloc.free(ext_a);
        const ext_b = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "ext_b");
        defer alloc.free(ext_b);
        try tmp.dir.symLink(std.testing.io, ext_a, "workspace/link", .{ .is_directory = true });
        const link_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "link", "secret.txt" });
        defer alloc.free(link_path);

        const args_json = try alloc.print("{{\"path\":\"{s}\",\"content\":\"same\\n\"}}", .{link_path});
        defer alloc.free(args_json);
        const calls = [_]ToolCall{toolCall("noop_retarget_ext", "write_file", args_json)};
        const completions = [_]FakeCompletion{
            .{ .tool_calls = &calls },
            .{ .content = "done" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.exec_plans = &.{.{ .result = .{ .model_output = "denied" } }};

        var prompter = FileRevalidationPrompter{ .decisions = &.{ .always, .deny } };
        var worker: worker_runtime.WorkerRuntime = .{};
        defer worker.deinit(alloc);
        const write_tools = [_]tool_dispatch.Tool{builtin_tools.write_file};
        var admission = FileRevalidationAdmission{
            .workspace_root = workspace,
            .worker = &worker,
            .prompter = &prompter,
            .tools = &write_tools,
        };
        hooks.permission_request_override = .{ .context = &admission, .request_fn = FileRevalidationAdmission.request };

        var rules = [_]types.PermissionRule{.{
            .permission = @constCast("read_file"),
            .pattern = @constCast("*"),
            .action = .ask,
        }};
        const AuthorityProvider = struct {
            calls: usize = 0,
            tmp_dir: *std.testing.TmpDir,
            ext_b: []const u8,
            rules: []types.PermissionRule,
            const tools = [_][]const u8{"write_file"};

            fn resolve(
                raw: *anyopaque,
                _: std.mem.Allocator,
                _: ToolCall,
                _: []const u8,
                _: []const u8,
                _: tool_dispatch.PermissionTargetKind,
            ) !runtime_deps.ResolvedLiveToolAuthority {
                const self: *@This() = @ptrCast(@alignCast(raw));
                self.calls += 1;
                if (self.calls == 2) {
                    try self.tmp_dir.dir.deleteFile(std.testing.io, "workspace/link");
                    try self.tmp_dir.dir.symLink(std.testing.io, self.ext_b, "workspace/link", .{ .is_directory = true });
                }
                return .{
                    .authority = .{
                        .generation = if (self.calls == 1) 1 else 2,
                        .root_id = "root",
                        .tools = &tools,
                        .integrations = &.{},
                        .rules = .{ .rules = self.rules },
                        .grants = &.{},
                        .permission_mode = .ask,
                    },
                    .decision = .ask,
                };
            }
        };
        var authority = AuthorityProvider{ .tmp_dir = &tmp, .ext_b = ext_b, .rules = &rules };
        hooks.live_tool_authority = .{ .context = &authority, .resolve_fn = AuthorityProvider.resolve };

        var fixture = PromptFixture{ .workspace_root = workspace };
        var job = fixture.job();
        job.permission_mode = .ask;
        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        try std.testing.expectEqual(@as(usize, 2), prompter.prompts);
        try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.propagated_grants.items.len);
    }
}

test "1998_O2: main-agent reveal-once on external no-op write passes exact target read grant and no edit grant to executor" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    try tmp.dir.createDirPath(std.testing.io, "external");
    {
        var f = try tmp.dir.createFile(std.testing.io, "external/secret.txt", .{});
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, "same\n");
    }
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);
    const secret_path = try std.Io.Dir.path.join(alloc, &.{ external, "secret.txt" });
    defer alloc.free(secret_path);

    const args_json = try alloc.print("{{\"path\":\"{s}\",\"content\":\"same\\n\"}}", .{secret_path});
    defer alloc.free(args_json);
    const calls = [_]ToolCall{toolCall("noop_main_once", "write_file", args_json)};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{.{ .result = .{ .model_output = "matches" } }};

    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("read_file"),
        .pattern = @constCast("*"),
        .action = .ask,
    }};
    var prompter = FileRevalidationPrompter{ .decisions = &.{.once} };
    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const write_tools = [_]tool_dispatch.Tool{builtin_tools.write_file};
    var admission = FileRevalidationAdmission{
        .workspace_root = workspace,
        .permission_rules = .{ .rules = &rules },
        .worker = &worker,
        .prompter = &prompter,
        .tools = &write_tools,
    };
    hooks.permission_request_override = .{
        .context = &admission,
        .request_fn = FileRevalidationAdmission.request,
    };

    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .ask;
    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 1), prompter.prompts);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.propagated_grants.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.last_execute_grants.items.len);
    try std.testing.expectEqualStrings("read", hooks.last_execute_grants.items[0].tool_name);
    try std.testing.expectEqualStrings(secret_path, hooks.last_execute_grants.items[0].target_path);
    try std.testing.expect(permissions.sessionGrantAllowed(hooks.last_execute_grants.items, "read_file", secret_path));
    try std.testing.expect(!permissions.sessionGrantAllowed(hooks.last_execute_grants.items, "write_file", secret_path));
}

test "2090_O1: orchestrator auto mode workspace reveal-once does not execute changed write without review" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    {
        var f = try tmp.dir.createFile(std.testing.io, "workspace/secret.txt", .{});
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, "same\n");
    }
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    const calls = [_]ToolCall{toolCall("noop_ws_write", "write_file", "{\"path\":\"secret.txt\",\"content\":\"same\\n\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{.{ .result = .{ .model_output = "matches" } }};

    const FakeAutoClassifier = struct {
        calls: usize = 0,
        fn classify(
            raw: *anyopaque,
            review_alloc: std.mem.Allocator,
            _: permission_auto_classifier.ReviewRequest,
        ) anyerror!permission_auto_classifier.ParseOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return .{ .valid = .{
                .risk = .high,
                .decision = .caution,
                .rationale = try review_alloc.dupe(u8, "held changed write"),
            } };
        }
    };
    var classifier = FakeAutoClassifier{};

    var prompter = FileRevalidationPrompter{ .decisions = &.{.once} };
    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const write_tools = [_]tool_dispatch.Tool{builtin_tools.write_file};
    var admission = FileRevalidationAdmission{
        .workspace_root = workspace,
        .worker = &worker,
        .prompter = &prompter,
        .tools = &write_tools,
        .auto_classifier = permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&classifier),
            FakeAutoClassifier.classify,
        ),
    };
    hooks.permission_request_override = .{
        .context = &admission,
        .request_fn = FileRevalidationAdmission.request,
    };

    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("read_file"),
        .pattern = @constCast("*"),
        .action = .ask,
    }};
    const AuthorityProvider = struct {
        calls: usize = 0,
        tmp_dir: *std.testing.TmpDir,
        rules: []types.PermissionRule,
        const tools = [_][]const u8{"write_file"};

        fn resolve(
            raw: *anyopaque,
            _: std.mem.Allocator,
            _: ToolCall,
            _: []const u8,
            _: []const u8,
            _: tool_dispatch.PermissionTargetKind,
        ) !runtime_deps.ResolvedLiveToolAuthority {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.calls == 2) {
                var f = try self.tmp_dir.dir.createFile(std.testing.io, "workspace/secret.txt", .{ .truncate = true });
                defer f.close(std.testing.io);
                try f.writeStreamingAll(std.testing.io, "different\n");
            }
            const generation: u64 = switch (self.calls) {
                1 => 1,
                else => 2,
            };
            return .{
                .authority = .{
                    .generation = generation,
                    .root_id = "root",
                    .tools = &tools,
                    .integrations = &.{},
                    .rules = .{ .rules = self.rules },
                    .grants = &.{},
                    .permission_mode = .auto,
                },
                .decision = .ask,
            };
        }
    };
    var authority = AuthorityProvider{ .tmp_dir = &tmp, .rules = &rules };
    hooks.live_tool_authority = .{ .context = &authority, .resolve_fn = AuthorityProvider.resolve };

    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .auto;
    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 1), prompter.prompts);
    try std.testing.expect(classifier.calls >= 1);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
}

test "FXC-2158_O1: live-authority revalidated reveal-once passes exact target read grant only and never widens or persists across later calls" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    try tmp.dir.createDirPath(std.testing.io, "external");
    {
        var f = try tmp.dir.createFile(std.testing.io, "external/secret.txt", .{});
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, "same\n");
    }
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);
    const secret_path = try std.Io.Dir.path.join(alloc, &.{ external, "secret.txt" });
    defer alloc.free(secret_path);
    const other_path = try std.Io.Dir.path.join(alloc, &.{ external, "other.txt" });
    defer alloc.free(other_path);

    const noop_args = try alloc.print("{{\"path\":\"{s}\",\"content\":\"same\\n\"}}", .{secret_path});
    defer alloc.free(noop_args);
    const mutate_args = try alloc.print("{{\"path\":\"{s}\",\"content\":\"changed\\n\"}}", .{secret_path});
    defer alloc.free(mutate_args);
    const call1 = [_]ToolCall{toolCall("fxc2158-o1-noop", "write_file", noop_args)};
    const call2 = [_]ToolCall{toolCall("fxc2158-o1-mutate", "write_file", mutate_args)};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &call1 },
        .{ .tool_calls = &call2 },
        .{ .content = "done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{.{ .result = .{ .model_output = "matches" } }};

    var prompter = FileRevalidationPrompter{ .decisions = &.{ .once, .deny } };
    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const write_tools = [_]tool_dispatch.Tool{builtin_tools.write_file};
    var admission = FileRevalidationAdmission{
        .workspace_root = workspace,
        .worker = &worker,
        .prompter = &prompter,
        .tools = &write_tools,
    };
    hooks.permission_request_override = .{
        .context = &admission,
        .request_fn = FileRevalidationAdmission.request,
    };

    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("read_file"),
        .pattern = @constCast("*"),
        .action = .ask,
    }};
    const AuthorityProvider = struct {
        calls: usize = 0,
        rules: []types.PermissionRule,
        const tools = [_][]const u8{"write_file"};

        fn resolve(
            raw: *anyopaque,
            _: std.mem.Allocator,
            _: ToolCall,
            _: []const u8,
            _: []const u8,
            _: tool_dispatch.PermissionTargetKind,
        ) !runtime_deps.ResolvedLiveToolAuthority {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            const gen: u64 = switch (self.calls) {
                1 => 1,
                2, 3 => 2,
                else => 3,
            };
            return .{
                .authority = .{
                    .generation = gen,
                    .root_id = "root",
                    .tools = &tools,
                    .integrations = &.{},
                    .rules = .{ .rules = self.rules },
                    .grants = &.{},
                    .permission_mode = .ask,
                },
                .decision = .ask,
            };
        }
    };
    var authority = AuthorityProvider{ .rules = &rules };
    hooks.live_tool_authority = .{ .context = &authority, .resolve_fn = AuthorityProvider.resolve };

    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .ask;
    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    // Call 1 prompted once and executed after revalidation; Call 2 (real mutation on the same path) prompted again and was denied.
    try std.testing.expectEqual(@as(usize, 2), prompter.prompts);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.propagated_grants.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.last_execute_grants.items.len);
    try std.testing.expectEqualStrings("read", hooks.last_execute_grants.items[0].tool_name);
    try std.testing.expectEqualStrings(secret_path, hooks.last_execute_grants.items[0].target_path);
    try std.testing.expect(permissions.sessionGrantAllowed(hooks.last_execute_grants.items, "read_file", secret_path));
    try std.testing.expect(!permissions.sessionGrantAllowed(hooks.last_execute_grants.items, "read_file", other_path));
    try std.testing.expect(!permissions.sessionGrantAllowed(hooks.last_execute_grants.items, "write_file", secret_path));
}

test "FXC-2158_O2: orchestrator second recheck after unchanged recheck and disk change reaches auto-review without executing" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    {
        var f = try tmp.dir.createFile(std.testing.io, "workspace/secret.txt", .{});
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, "same\n");
    }
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    const calls = [_]ToolCall{toolCall("fxc2158-o2-dbl", "write_file", "{\"path\":\"secret.txt\",\"content\":\"same\\n\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{.{ .result = .{ .model_output = "matches" } }};

    const FakeAutoClassifier = struct {
        calls: usize = 0,
        fn classify(
            raw: *anyopaque,
            review_alloc: std.mem.Allocator,
            _: permission_auto_classifier.ReviewRequest,
        ) anyerror!permission_auto_classifier.ParseOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return .{ .valid = .{
                .risk = .high,
                .decision = .caution,
                .rationale = try review_alloc.dupe(u8, "held changed write on second recheck"),
            } };
        }
    };
    var classifier = FakeAutoClassifier{};

    var prompter = FileRevalidationPrompter{ .decisions = &.{.once} };
    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const write_tools = [_]tool_dispatch.Tool{builtin_tools.write_file};
    var admission = FileRevalidationAdmission{
        .workspace_root = workspace,
        .worker = &worker,
        .prompter = &prompter,
        .tools = &write_tools,
        .auto_classifier = permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&classifier),
            FakeAutoClassifier.classify,
        ),
    };
    hooks.permission_request_override = .{
        .context = &admission,
        .request_fn = FileRevalidationAdmission.request,
    };

    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("read_file"),
        .pattern = @constCast("*"),
        .action = .ask,
    }};
    const AuthorityProvider = struct {
        calls: usize = 0,
        tmp_dir: *std.testing.TmpDir,
        rules: []types.PermissionRule,
        const tools = [_][]const u8{"write_file"};

        fn resolve(
            raw: *anyopaque,
            _: std.mem.Allocator,
            _: ToolCall,
            _: []const u8,
            _: []const u8,
            _: tool_dispatch.PermissionTargetKind,
        ) !runtime_deps.ResolvedLiveToolAuthority {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            // Call 2 (gen 2): disk is still unchanged -> 1st recheck passes as .once.
            // Call 3 (gen 3): disk changes before 2nd recheck -> must hit auto-review.
            if (self.calls == 3) {
                var f = try self.tmp_dir.dir.createFile(std.testing.io, "workspace/secret.txt", .{ .truncate = true });
                defer f.close(std.testing.io);
                try f.writeStreamingAll(std.testing.io, "different\n");
            }
            const generation: u64 = switch (self.calls) {
                1 => 1,
                2 => 2,
                else => 3,
            };
            return .{
                .authority = .{
                    .generation = generation,
                    .root_id = "root",
                    .tools = &tools,
                    .integrations = &.{},
                    .rules = .{ .rules = self.rules },
                    .grants = &.{},
                    .permission_mode = .auto,
                },
                .decision = .ask,
            };
        }
    };
    var authority = AuthorityProvider{ .tmp_dir = &tmp, .rules = &rules };
    hooks.live_tool_authority = .{ .context = &authority, .resolve_fn = AuthorityProvider.resolve };

    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .auto;
    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 1), prompter.prompts);
    try std.testing.expect(classifier.calls >= 1);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
}

test "FXC-2158_O3: reveal-once on ext_a retargeted to ext_b in auto never passes edit ext_a/** grant to executor" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    try tmp.dir.createDirPath(std.testing.io, "ext_a");
    try tmp.dir.createDirPath(std.testing.io, "ext_b");
    {
        var f = try tmp.dir.createFile(std.testing.io, "ext_a/note.txt", .{});
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, "same\n");
    }
    {
        var f = try tmp.dir.createFile(std.testing.io, "ext_b/note.txt", .{});
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, "same\n");
    }
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const ext_a = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "ext_a");
    defer alloc.free(ext_a);
    const ext_b = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "ext_b");
    defer alloc.free(ext_b);
    try tmp.dir.symLink(std.testing.io, ext_a, "workspace/link", .{ .is_directory = true });

    const first_args = try alloc.print("{{\"path\":\"{s}/link/note.txt\",\"content\":\"same\\n\"}}", .{workspace});
    defer alloc.free(first_args);
    const first_call = [_]ToolCall{toolCall("fxc2158-o3-retarget", "write_file", first_args)};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &first_call },
        .{ .content = "done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{.{ .result = .{ .model_output = "matches" } }};

    var prompter = FileRevalidationPrompter{ .decisions = &.{ .once, .deny } };
    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const write_tools = [_]tool_dispatch.Tool{builtin_tools.write_file};
    var admission = FileRevalidationAdmission{
        .workspace_root = workspace,
        .worker = &worker,
        .prompter = &prompter,
        .tools = &write_tools,
    };
    hooks.permission_request_override = .{
        .context = &admission,
        .request_fn = FileRevalidationAdmission.request,
    };

    const ext_a_pat = try std.Io.Dir.path.join(alloc, &.{ ext_a, "**" });
    defer alloc.free(ext_a_pat);
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("read_file"),
        .pattern = ext_a_pat,
        .action = .ask,
    }};
    const AuthorityProvider = struct {
        calls: usize = 0,
        tmp_dir: *std.testing.TmpDir,
        ext_b: []const u8,
        rules: []types.PermissionRule,
        const tools = [_][]const u8{"write_file"};

        fn resolve(
            raw: *anyopaque,
            _: std.mem.Allocator,
            _: ToolCall,
            _: []const u8,
            _: []const u8,
            _: tool_dispatch.PermissionTargetKind,
        ) !runtime_deps.ResolvedLiveToolAuthority {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.calls == 2) {
                try self.tmp_dir.dir.deleteFile(std.testing.io, "workspace/link");
                try self.tmp_dir.dir.symLink(std.testing.io, self.ext_b, "workspace/link", .{ .is_directory = true });
            }
            const gen: u64 = switch (self.calls) {
                1 => 1,
                else => 2,
            };
            return .{
                .authority = .{
                    .generation = gen,
                    .root_id = "root",
                    .tools = &tools,
                    .integrations = &.{},
                    .rules = .{ .rules = self.rules },
                    .grants = &.{},
                    .permission_mode = if (self.calls >= 2) .auto else .ask,
                },
                .decision = .ask,
            };
        }
    };
    var authority = AuthorityProvider{ .tmp_dir = &tmp, .ext_b = ext_b, .rules = &rules };
    hooks.live_tool_authority = .{ .context = &authority, .resolve_fn = AuthorityProvider.resolve };

    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .ask;
    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    const ext_a_note = try std.Io.Dir.path.join(alloc, &.{ ext_a, "note.txt" });
    defer alloc.free(ext_a_note);
    const ext_a_other = try std.Io.Dir.path.join(alloc, &.{ ext_a, "other.txt" });
    defer alloc.free(ext_a_other);
    const ext_b_other = try std.Io.Dir.path.join(alloc, &.{ ext_b, "other.txt" });
    defer alloc.free(ext_b_other);
    try std.testing.expectEqual(@as(usize, 0), hooks.propagated_grants.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.last_execute_grants.items.len);
    for (hooks.last_execute_grants.items) |grant| {
        try std.testing.expectEqualStrings("read", grant.tool_name);
    }
    try std.testing.expect(!permissions.sessionGrantAllowed(hooks.last_execute_grants.items, "write_file", ext_a_note));
    try std.testing.expect(!permissions.sessionGrantAllowed(hooks.last_execute_grants.items, "write_file", ext_a_other));
    try std.testing.expect(!permissions.sessionGrantAllowed(hooks.last_execute_grants.items, "write_file", ext_b_other));
}

/// Answers every PermissionRequest prompt with `allow` and counts the asks.
const AllowingPermissionRequestHook = struct {
    calls: usize = 0,

    fn run(
        raw: *anyopaque,
        _: std.mem.Allocator,
        _: ToolCall,
        _: []const u8,
    ) ?permission_auto_classifier.PermissionRequestVerdict {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.calls += 1;
        return .allow;
    }

    fn asHook(self: *@This()) permission_auto_classifier.PermissionRequestHook {
        return .{ .context = @ptrCast(self), .run = run };
    }
};

test "FXC-2336_O1: a PermissionRequest hook allow passes the exact target grant, not the folder offer, to the executor" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    try tmp.dir.createDirPath(std.testing.io, "external");
    {
        var f = try tmp.dir.createFile(std.testing.io, "external/secret.txt", .{});
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, "before\n");
    }
    {
        var f = try tmp.dir.createFile(std.testing.io, "external/other.txt", .{});
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, "other\n");
    }
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);
    const secret_path = try std.Io.Dir.path.join(alloc, &.{ external, "secret.txt" });
    defer alloc.free(secret_path);
    const other_path = try std.Io.Dir.path.join(alloc, &.{ external, "other.txt" });
    defer alloc.free(other_path);

    const mutate_args = try alloc.print("{{\"path\":\"{s}\",\"content\":\"changed\\n\"}}", .{secret_path});
    defer alloc.free(mutate_args);
    const call1 = [_]ToolCall{toolCall("fxc2336-o1-hook-allow", "write_file", mutate_args)};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &call1 },
        .{ .content = "done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{.{ .result = .{ .model_output = "matches" } }};

    // The person would deny, so an executed call proves the hook answered in their place.
    var prompter = FileRevalidationPrompter{ .decisions = &.{.deny} };
    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const write_tools = [_]tool_dispatch.Tool{builtin_tools.write_file};
    var permission_hook = AllowingPermissionRequestHook{};
    var admission = FileRevalidationAdmission{
        .workspace_root = workspace,
        .worker = &worker,
        .prompter = &prompter,
        .tools = &write_tools,
        .permission_request_hook = permission_hook.asHook(),
    };
    hooks.permission_request_override = .{
        .context = &admission,
        .request_fn = FileRevalidationAdmission.request,
    };

    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .ask;
    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 1), permission_hook.calls);
    try std.testing.expectEqual(@as(usize, 0), prompter.prompts);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expect(permissions.sessionGrantAllowed(hooks.last_execute_grants.items, "write_file", secret_path));
    try std.testing.expect(!permissions.sessionGrantAllowed(hooks.last_execute_grants.items, "write_file", other_path));
}

const CountingClearClassifier = struct {
    calls: usize = 0,

    fn classify(raw: *anyopaque, resp_alloc: std.mem.Allocator, _: permission_auto_classifier.ReviewRequest) anyerror!permission_auto_classifier.ParseOutcome {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.calls += 1;
        return .{ .valid = .{
            .risk = .low,
            .decision = .clear,
            .rationale = try resp_alloc.dupe(u8, "test clear"),
        } };
    }
};

test "FXC-2441: an automatic reversible write passes only the exact target grant, not the folder offer, to the executor" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/note.txt", .data = "before\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/other.txt", .data = "other\n" });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const note_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "note.txt" });
    defer alloc.free(note_path);
    const other_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "other.txt" });
    defer alloc.free(other_path);

    const write_args = try alloc.print("{{\"path\":\"{s}\",\"content\":\"hello\\n\"}}", .{note_path});
    defer alloc.free(write_args);
    const call1 = [_]ToolCall{toolCall("fxc2441-o1-auto-reversible", "write_file", write_args)};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &call1 },
        .{ .content = "done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{.{ .result = .{ .model_output = "wrote" } }};

    var counter = CountingClearClassifier{};
    var prompter = FileRevalidationPrompter{ .decisions = &.{.deny} };
    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const write_tools = [_]tool_dispatch.Tool{builtin_tools.write_file};
    var admission = FileRevalidationAdmission{
        .workspace_root = workspace,
        .worker = &worker,
        .prompter = &prompter,
        .tools = &write_tools,
        .auto_classifier = permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&counter),
            CountingClearClassifier.classify,
        ),
    };
    hooks.permission_request_override = .{
        .context = &admission,
        .request_fn = FileRevalidationAdmission.request,
    };

    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .auto;
    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 0), counter.calls);
    try std.testing.expectEqual(@as(usize, 0), prompter.prompts);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expect(hooks.last_execute_grants.items.len > 0);
    for (hooks.last_execute_grants.items) |grant| {
        // The file itself, and its existing folder as an exact entry, never the folder glob.
        const exact = std.mem.eql(u8, grant.target_path, note_path) or
            std.mem.eql(u8, grant.target_path, workspace);
        try std.testing.expect(exact);
    }
    try std.testing.expect(permissions.sessionGrantAllowed(hooks.last_execute_grants.items, "write_file", note_path));
    try std.testing.expect(!permissions.sessionGrantAllowed(hooks.last_execute_grants.items, "write_file", other_path));
}

test "FXC-2336_O2: a person's Allow once on a changing write passes only the exact target grant" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    try tmp.dir.createDirPath(std.testing.io, "external");
    {
        var f = try tmp.dir.createFile(std.testing.io, "external/secret.txt", .{});
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, "before\n");
    }
    {
        var f = try tmp.dir.createFile(std.testing.io, "external/other.txt", .{});
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, "other\n");
    }
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);
    const secret_path = try std.Io.Dir.path.join(alloc, &.{ external, "secret.txt" });
    defer alloc.free(secret_path);
    const other_path = try std.Io.Dir.path.join(alloc, &.{ external, "other.txt" });
    defer alloc.free(other_path);

    const mutate_args = try alloc.print("{{\"path\":\"{s}\",\"content\":\"changed\\n\"}}", .{secret_path});
    defer alloc.free(mutate_args);
    const call1 = [_]ToolCall{toolCall("fxc2336-o2-person-once", "write_file", mutate_args)};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &call1 },
        .{ .content = "done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{.{ .result = .{ .model_output = "matches" } }};

    var prompter = FileRevalidationPrompter{ .decisions = &.{.once} };
    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const write_tools = [_]tool_dispatch.Tool{builtin_tools.write_file};
    var admission = FileRevalidationAdmission{
        .workspace_root = workspace,
        .worker = &worker,
        .prompter = &prompter,
        .tools = &write_tools,
    };
    hooks.permission_request_override = .{
        .context = &admission,
        .request_fn = FileRevalidationAdmission.request,
    };

    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .ask;
    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 1), prompter.prompts);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expect(permissions.sessionGrantAllowed(hooks.last_execute_grants.items, "write_file", secret_path));
    try std.testing.expect(!permissions.sessionGrantAllowed(hooks.last_execute_grants.items, "write_file", other_path));
}

test "FXC-2245: read_file failure with quote shows plain text in TUI row and detail while keeping model text and literal entities untouched" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/a.txt", .data = "literal &quot; here\n" });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    const calls = [_]ToolCall{
        toolCall("call_read", "read_file", "{\"path\":\"nowhere\\\"dir\"}"),
        toolCall("call_fetch", "web_fetch", "{\"url\":\"https://example.com\",\"bad\\\"field\":1}"),
        toolCall("call_grep", "grep_files", "{\"pattern\":\"x\",\"path\":\".\"}"),
    };
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls, .streamed_tool_starts = &calls },
        .{ .content = "Done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();

    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    const exec_plans = [_]test_support.FakeExecPlan{.{ .result = .{
        .status = .failure,
        .model_output = "grep_files failed: literal &quot; here",
        .status_detail = "preflight failed",
        .failure_kind = .preflight,
    } }};
    hooks.exec_plans = &exec_plans;

    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const tools = [_]tool_dispatch.Tool{ builtin_tools.read_file, builtin_tools.web_fetch, builtin_tools.grep_files };
    const AdmissionContext = struct {
        workspace_root: []const u8,
        worker: *worker_runtime.WorkerRuntime,
        tools: []const tool_dispatch.Tool,

        fn request(
            raw: *anyopaque,
            arena: std.mem.Allocator,
            call: ToolCall,
            review_turn: permission_auto_classifier.ReviewTurnContext,
            permission_mode: types.PermissionMode,
            local_grants: []const PermissionGrant,
            _: ?runtime_tool_contracts.LiveToolAuthority,
            _: ?runtime_tool_contracts.LivePermissionRevalidation,
            advertised_dynamic_tool_names: []const []const u8,
        ) !command_admission.PermissionOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (std.mem.eql(u8, call.name, "grep_files")) {
                return .{ .decision = .once, .execution_authority = .ordinary };
            }
            return tooling_tool_admission.requestPermissionOutcome(.{
                .workspace_root = self.workspace_root,
                .permission_grants = &.{},
                .permission_rules = .{},
                .tool_registry = .{ .tools = self.tools },
                .worker = self.worker,
                .advertised_dynamic_tool_names = advertised_dynamic_tool_names,
                .mcp_runtime = .{},
                .auto_classifier = permission_auto_classifier.Classifier.disabled(),
                .permission_review_turn = review_turn,
            }, arena, call, permission_mode, local_grants);
        }
    };
    var admission = AdmissionContext{
        .workspace_root = workspace,
        .worker = &worker,
        .tools = &tools,
    };
    hooks.permission_request_override = .{
        .context = &admission,
        .request_fn = AdmissionContext.request,
    };
    hooks.tool_registry = .{ .tools = &tools };
    hooks.workspace_root = workspace;
    hooks.permission_decisions = &.{.once};
    hooks.validate_tool_call_texts_override = struct {
        fn validate(_: *anyopaque, arena: std.mem.Allocator, call: ToolCall) !runtime_tool_contracts.ToolCallValidationTexts {
            var rt_tools = [_]tool_dispatch.Tool{ builtin_tools.read_file, builtin_tools.web_fetch, builtin_tools.grep_files };
            var dispatch_output: ?[]u8 = null;
            const res = try tool_dispatch.validateRegisteredToolCall(.{
                .allocator = arena,
                .scratch_allocator = arena,
                .workspace_root = ".",
                .display_output_sink = &dispatch_output,
            }, .{ .tools = &rt_tools }, call);
            return switch (res) {
                .not_registered => .{ .result = .not_registered },
                .valid => .{ .result = .{ .valid = .{} } },
                .failure => |reason| .{ .result = .{ .failure = reason }, .display_output = dispatch_output },
            };
        }
    }.validate;

    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .auto;
    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    // Model text stays byte-for-byte scalar-encoded.
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    const second_req = gateway.request_bodies.items[1];
    try std.testing.expect(std.mem.find(u8, second_req, "Path not found: nowhere&quot;dir") != null);
    try std.testing.expectEqual(@as(?usize, null), std.mem.find(u8, second_req, "Path not found: nowhere\"dir"));
    try std.testing.expect(std.mem.find(u8, second_req, "web_fetch field \\\"bad&quot;field\\\" is not allowed") != null);

    // Live TUI row and Ctrl+O detail show plain quote for read_file & web_fetch,
    // while grep_files keeps its literal &quot; untouched.
    var saw_read_terminal = false;
    var saw_fetch_terminal = false;
    var saw_grep_terminal = false;
    for (hooks.lifecycle_events.items) |event| {
        if (event != .terminal) continue;
        const term = event.terminal;
        if (std.mem.find(u8, term.outcome.summary, "read_file") != null) {
            saw_read_terminal = true;
            try std.testing.expect(std.mem.find(u8, term.outcome.summary, "Path not found: nowhere\"dir") != null);
            try std.testing.expectEqual(@as(?usize, null), std.mem.find(u8, term.outcome.summary, "&quot;"));
            const detail_text = term.result orelse return error.TestExpectedToolResult;
            try std.testing.expectEqualStrings("Path not found: nowhere\"dir", detail_text);
        } else if (std.mem.find(u8, term.outcome.summary, "web_fetch") != null) {
            saw_fetch_terminal = true;
            const detail_text = term.result orelse return error.TestExpectedToolResult;
            try std.testing.expectEqualStrings("web_fetch field \"bad\"field\" is not allowed", detail_text);
        } else if (std.mem.find(u8, term.outcome.summary, "grep_files") != null) {
            saw_grep_terminal = true;
            try std.testing.expect(std.mem.find(u8, term.outcome.summary, "literal &quot; here") != null);
            const detail_text = term.result orelse return error.TestExpectedToolResult;
            try std.testing.expect(std.mem.find(u8, detail_text, "literal &quot; here") != null);
        }
    }
    try std.testing.expect(saw_read_terminal);
    try std.testing.expect(saw_fetch_terminal);
    try std.testing.expect(saw_grep_terminal);
}
