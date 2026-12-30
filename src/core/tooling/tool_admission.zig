const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
const builtin_tools_built = build_options.builtin_tools;
const experiment_build = @import("../config/experiment_build.zig");
const host_target = @import("../hosts/target.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const vision_contracts = @import("../agent/runtime/vision_contracts.zig");
const command_admission = @import("../permissions/command_admission.zig");
const shell_snapshot = @import("../terminal/shell_snapshot.zig");
const command_runner = @import("../execution/command_runner.zig");
const command_environment = @import("../execution/command_environment.zig");
const command_effect = @import("../shell_command/command_effect.zig");
const command_lex = @import("../shell_command/command_lex.zig");
const file_mutation = @import("file_mutation.zig");
const file_mutation_contract = @import("file_mutation_contract.zig");
const image_attachments = @import("../images/image_attachments.zig");
const io_mod = @import("../shared/io.zig");
const name_fold = @import("../shared/name_fold.zig");
const model_context_encoding = @import("../shared/model_context_encoding.zig");
const text_utils = @import("../shared/text_utils.zig");
const diff_mod = @import("../output/diff.zig");
const pathing = @import("../workspace/pathing.zig");
const permission_auto_classifier = @import("../permissions/auto_classifier.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const terminal_contracts = @import("../terminal/contracts.zig");
const terminal_managed_observer = @import("../terminal/managed_observer.zig");
const permission_prompter = @import("../permissions/permission_prompter.zig");
const permission_request = @import("../permissions/permission_request.zig");
const permissions = @import("../permissions/permissions.zig");
const control_file_targets = @import("../permissions/control_file_targets.zig");
const shell_resolver = @import("../terminal/shell_resolver.zig");
const tool_args = @import("tool_args.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const read_file_suggestions = if (builtin_tools_built and !host_target.is_wasm)
    @import("read_file_suggestions.zig")
else
    struct {};
const tool_mcp_runtime = @import("tool_mcp_runtime.zig");
const tool_presentation = @import("tool_presentation.zig");
const sandbox_policy = @import("../runner/runner.zig");
const test_builtin_tools = if (builtin.is_test)
    @import("../../builtins/tools.zig")
else
    struct {};
const types = @import("../shared/types.zig");
const execution_memory = @import("../agent/execution_memory.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const current_branch = @import("../workspace/current_branch.zig");
const diagnostics = @import("../workspace/diagnostics.zig");
const result_store = @import("../session/result_store.zig");
const session_child_store = @import("../session/session_child_store.zig");

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;
const PermissionGrant = types.PermissionGrant;
const PermissionMode = types.PermissionMode;
const ToolPermissionDecision = types.ToolPermissionDecision;
const WorkerRuntime = worker_runtime.WorkerRuntime;

pub const HostSandboxDefault = enum {
    none,
    allow_sandboxed,
    prompt,
};

const SessionPermissionStateProvider = struct {
    context: *anyopaque,
    snapshot_fn: *const fn (
        context: *anyopaque,
        alloc: Allocator,
    ) anyerror!session_permission_state.State,

    fn snapshot(
        self: SessionPermissionStateProvider,
        alloc: Allocator,
    ) !session_permission_state.State {
        return self.snapshot_fn(self.context, alloc);
    }
};

/// The stores a review reads a question's stored answers from: the session's
/// managed result store first, the legacy tool-result folder second. Both are
/// borrowed for the admission call.
const ReviewResultStore = struct {
    capability: ?*session_child_store.SessionChildCapability = null,
    result_dir: ?[]const u8 = null,
};

/// The classifier's `read_fn` context: reads one stored answer text whole.
const ReviewResultReader = struct {
    store: ReviewResultStore,

    fn readWhole(raw: *anyopaque, alloc: Allocator, handle: []const u8) anyerror![]u8 {
        const self: *const ReviewResultReader = @ptrCast(@alignCast(raw));
        if (self.store.capability) |capability| return result_store.readWholeManaged(alloc, capability, handle);
        const dir = self.store.result_dir orelse return error.ResultHandleNotFound;
        return result_store.readWhole(alloc, dir, handle);
    }
};

/// The stored-answers reader for one review, or null when no store exists.
/// The reader lives in `arena`, which lasts as long as the review request.
fn storedResultsFor(input: Input, arena: Allocator) !?permission_auto_classifier.StoredResults {
    const store = input.review_result_store orelse return null;
    if (store.capability == null and store.result_dir == null) return null;
    const reader = try arena.create(ReviewResultReader);
    reader.* = .{ .store = store };
    return .{ .context = reader, .read_fn = ReviewResultReader.readWhole };
}

/// Borrowed capabilities required for permission admission. The leaf never
/// owns, persists, or extends any referenced runtime state.
pub const Input = struct {
    workspace_root: []const u8,
    access_scope: ?workspace_access.AccessScope = null,
    permission_review_turn: ?permission_auto_classifier.ReviewTurnContext = null,
    permission_grants: []const PermissionGrant,
    permission_rules: types.PermissionRuleSet,
    session_permission_state: ?*const session_permission_state.State = null,
    session_permission_state_provider: ?SessionPermissionStateProvider = null,
    tool_registry: tool_dispatch.Registry,
    worker: *WorkerRuntime,
    mcp_review_schema_json: ?[]const u8 = null,
    permission_prompter: ?permission_prompter.Prompter = null,
    ask_host_tools: bool = false,
    advertised_dynamic_tool_names: []const []const u8,
    mcp_runtime: tool_mcp_runtime.RuntimeCapabilities,
    auto_classifier: permission_auto_classifier.Classifier = .disabled(),
    terminal_review_context: ?terminal_managed_observer.Context = null,
    /// Where a review reads a question's stored answers by handle. Null when
    /// the session has no result store.
    review_result_store: ?ReviewResultStore = null,
    host_sandbox_default: HostSandboxDefault = .none,
    /// The sandbox policy for shell commands. Null when sandbox execution is
    /// off, and then every command runs here, as before.
    sandbox_policy: ?*const sandbox_policy.Policy = null,
    /// Judges an existing-path target that is gone by the path it names,
    /// as a later read of it would be judged. Only `instructionReadAllowed`
    /// sets it: a rule file's deletion is news only where its path's rules
    /// allow a read. A tool call keeps failing on a missing path.
    judge_missing_path: bool = false,
    may_suggest_siblings: bool = true,
    /// The chat whose call is admitted, for its review's trace record
    /// (`diagnostics.openChat`).
    trace_chat: u64 = 0,
};

fn registeredTool(input: Input, name: []const u8) ?*const tool_dispatch.Tool {
    return input.tool_registry.lookup(name);
}

fn isHostTool(input: Input, name: []const u8) bool {
    const tool = registeredTool(input, name) orelse return false;
    return tool.executor_kind == .host and !tool.provider_executed;
}

fn accessScope(input: Input) workspace_access.AccessScope {
    return input.access_scope orelse workspace_access.AccessScope.primaryOnly(input.workspace_root);
}

fn permissionTargetKind(registry: tool_dispatch.Registry, name: []const u8) permissions.PermissionTargetKind {
    return if (registry.lookup(name)) |tool| tool.permission_target_kind else .none;
}

fn toolHasPermissionContract(input: Input, name: []const u8) bool {
    return registeredTool(input, name) != null;
}

fn toolRequiresApproval(input: Input, name: []const u8) bool {
    return if (registeredTool(input, name)) |spec| spec.requires_approval else false;
}

fn registeredTerminalCallReadsOnly(
    input: Input,
    arena: Allocator,
    call: ToolCall,
) !bool {
    const tool = registeredTool(input, call.name) orelse return false;
    if (tool.executor_kind != .terminal) return false;
    const decode_ctx = tool_dispatch.DispatchContext{
        .allocator = arena,
        .workspace_root = input.workspace_root,
        .access_scope = input.access_scope,
        .sandbox_policy = input.sandbox_policy,
    };
    const decoded = try tool.decode(decode_ctx, call.arguments_json);
    return switch (decoded) {
        .failure => |reason| blk: {
            arena.free(reason);
            break :blk false;
        },
        .input => |tool_input| blk: {
            defer tool_input.deinit(arena);
            if (tool.validate) |validate| {
                if (try validate(decode_ctx, tool_input)) |reason| {
                    arena.free(reason);
                    break :blk false;
                }
            }
            break :blk tool.reads_only_fn(tool_input);
        },
    };
}

fn toolApprovalPolicy(input: Input, name: []const u8) tool_dispatch.ApprovalPolicy {
    return if (registeredTool(input, name)) |spec| spec.approval_policy else .standard;
}

pub fn callUsesCommandAuthority(
    registry: tool_dispatch.Registry,
    arena: Allocator,
    call: ToolCall,
) !bool {
    if (!builtin_tools_built) return false;
    const tool = registry.lookup(call.name) orelse return false;
    if (tool.executor_kind == .run_command) return true;
    const expected_action = tool.captured_command_action orelse return false;
    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    const action = tool_args.optionalStringArg(args, "action") orelse return false;
    if (!std.mem.eql(u8, action, expected_action)) return false;
    if (comptime experiment_build.included) {
        if (std.mem.eql(u8, call.name, "monitor")) {
            // Reminder starts (`every` + `prompt`) run no shell command.
            return tool_args.monitorStartCommand(args) != null;
        }
    }
    return true;
}

fn isRunCommandCall(input: Input, arena: Allocator, call: ToolCall) !bool {
    return callUsesCommandAuthority(input.tool_registry, arena, call);
}

pub fn permissionNameForTool(
    tool_name: []const u8,
    target_kind: permissions.PermissionTargetKind,
) []const u8 {
    if (target_kind == .command_cwd) return "run_command";
    // The monitor tool's list and stop are the shell tool's kind of action on
    // the agent's own commands, so the terminal rules cover them too.
    return if (std.mem.eql(u8, tool_name, "shell") or (experiment_build.included and std.mem.eql(u8, tool_name, "monitor"))) "terminal" else tool_name;
}

fn isMonitorReminderStart(arena: Allocator, call: ToolCall) !bool {
    if (comptime !experiment_build.included) return false;
    if (!std.mem.eql(u8, call.name, "monitor")) return false;
    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    const action = tool_args.optionalStringArg(args, "action") orelse return false;
    if (!std.mem.eql(u8, action, "start")) return false;
    return tool_args.monitorStartCommand(args) == null;
}

fn permissionNameForCallWithRegistry(
    tool_registry: tool_dispatch.Registry,
    arena: Allocator,
    call: ToolCall,
) ![]const u8 {
    // A toolbox open or search meets the rules of the tool it replaced.
    if (call.toolbox_lookup) |lookup| return lookup.permission;
    // An MCP tool meets the rules of its permission name, never its alias.
    if (call.mcp_permission) |permission| return permission.name;
    const command_call = try callUsesCommandAuthority(tool_registry, arena, call);
    if (!command_call and try isMonitorReminderStart(arena, call)) return "monitor";
    return permissionNameForTool(call.name, if (command_call) .command_cwd else .none);
}

pub fn permissionTargetKindForCallWithRegistry(
    tool_registry: tool_dispatch.Registry,
    arena: Allocator,
    call: ToolCall,
) !permissions.PermissionTargetKind {
    if (call.toolbox_lookup != null) return .none;
    return if (try callUsesCommandAuthority(tool_registry, arena, call))
        .command_cwd
    else
        permissionTargetKind(tool_registry, call.name);
}

/// The tool-name domain for session "always" grants (`permissions.sessionGrantMatch`
/// and `suggestedSessionGrants`). Plain shell runs use `"run_command"` (which
/// normalizes to `"bash"`), stream monitors use `"monitor:stream"`, scheduled
/// monitors use `"monitor:scheduled:<every>"`, and reminders name their cadence
/// and prompt (`reminderGrantToolName`), keeping grant domains strictly
/// disjoint without encoding prefixes into command text.
fn sessionGrantToolNameForCall(
    tool_registry: tool_dispatch.Registry,
    arena: Allocator,
    call: ToolCall,
) ![]const u8 {
    const base = try permissionNameForCallWithRegistry(tool_registry, arena, call);
    if (comptime !experiment_build.included) return base;
    if (!builtin_tools_built or !std.mem.eql(u8, call.name, "monitor")) return base;
    if (!try callUsesCommandAuthority(tool_registry, arena, call)) {
        return if (try isMonitorReminderStart(arena, call)) reminderGrantToolName(arena, call) else base;
    }
    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    const every_raw = tool_args.nullablePlaceholderStringArg(args, "every");
    const trimmed_every = if (every_raw) |val| std.mem.trim(u8, val, " \t\r\n") else "";
    if (trimmed_every.len > 0) {
        return fmt_rt.allocPrint(arena, "monitor:scheduled:{s}", .{trimmed_every});
    }
    return "monitor:stream";
}

/// A reminder's grant domain: its cadence and prompt as the approval shows
/// them, so "don't ask again for this reminder" covers that reminder alone,
/// never another prompt or cadence, a command monitor, or a monitor action.
/// The label is not part of it. Caller owns the
/// returned slice through `arena`.
fn reminderGrantToolName(arena: Allocator, call: ToolCall) ![]const u8 {
    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    const every_raw = tool_args.nullablePlaceholderStringArg(args, "every") orelse "";
    const prompt = tool_args.nullablePlaceholderStringArg(args, "prompt") orelse "";
    var canonical: std.Io.Writer.Allocating = .init(arena);
    defer canonical.deinit();
    try writeIdentityField(&canonical.writer, "fx-reminder-grant-v1");
    try writeIdentityField(&canonical.writer, std.mem.trim(u8, every_raw, " \t\r\n"));
    try writeIdentityField(&canonical.writer, prompt);
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(canonical.written(), &digest, .{});
    return fmt_rt.allocPrint(arena, "{s}{s}", .{ permissions.reminder_grant_prefix, &std.fmt.bytesToHex(digest, .lower) });
}

pub fn suggestedSessionGrantsForCall(
    workspace_root: []const u8,
    tool_registry: tool_dispatch.Registry,
    arena: Allocator,
    call: ToolCall,
    target_path: []const u8,
    shell_epoch: u64,
) ![]PermissionGrant {
    const grant_tool_name = try sessionGrantToolNameForCall(tool_registry, arena, call);
    // An MCP tool's grant names its exact identity, so it covers that tool
    // and no other that has the same permission name.
    if (call.mcp_permission) |permission| {
        const permission_name = try permissionNameForCallWithRegistry(tool_registry, arena, call);
        const grants = try arena.alloc(PermissionGrant, 1);
        grants[0] = .{
            .shell_epoch = shell_epoch,
            .tool_name = try arena.dupe(u8, permission_name),
            .target_path = try arena.dupe(u8, permissions.mcpGrantTarget(permission, mcpCallAlias(call, permission))),
        };
        return grants;
    }
    const target_kind = try permissionTargetKindForCallWithRegistry(tool_registry, arena, call);
    return permissions.suggestedSessionGrants(
        arena,
        workspace_root,
        grant_tool_name,
        target_path,
        target_kind,
        shell_epoch,
    );
}

fn permissionNameForCall(input: Input, arena: Allocator, call: ToolCall) ![]const u8 {
    return permissionNameForCallWithRegistry(input.tool_registry, arena, call);
}

fn permissionTargetKindForCall(
    input: Input,
    arena: Allocator,
    call: ToolCall,
) !permissions.PermissionTargetKind {
    return permissionTargetKindForCallWithRegistry(input.tool_registry, arena, call);
}

fn registeredWebSearchTarget(input: Input, name: []const u8) ?[]const u8 {
    const spec = registeredTool(input, name) orelse return null;
    if (spec.executor_kind != .web_search) return null;
    return spec.name;
}

pub const FileMutationPreflight = union(enum) {
    allowed: file_mutation_contract.FileExecutionAuthorization,
    prompt: file_mutation_contract.FileExecutionAuthorization,
    permission_required: file_mutation_contract.FileExecutionAuthorization,
    policy_denied,
    tool_failure: []const u8,
};

const FileMutationPreflightRequest = struct {
    tool_registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    access_scope: ?workspace_access.AccessScope = null,
    permission_rules: types.PermissionRuleSet,
    session_grants: []const PermissionGrant = &.{},
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant = &.{},
    can_prompt: bool,
    session_permission_state: ?*const session_permission_state.State = null,
    prepare_permission_identity: bool = false,
    /// A user's PreToolUse hook asked for a person: the change prompts even when rules, grants, or the mode would approve it.
    hook_asks: bool = false,
    /// A user's PreToolUse hook approved the call: the change is prepared even when no prompter is present, so the approval can bind to it.
    hook_allows: bool = false,
    /// A person answers this call's prompt, at once or through a subagent's parents. Without one, a change to a
    /// control file stops before fx reads the file (`control_file_targets.zig`).
    person_can_answer: bool = false,
    prior_file_auth: ?file_mutation_contract.FileExecutionAuthorization = null,
};

const FileMutationPreparationRequest = struct {
    tool_registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    access_scope: ?workspace_access.AccessScope = null,
};

pub const PreparedFileMutationCall = struct {
    call_id: []u8,
    arguments_hash: types.ContentHash,
    workspace_root: []u8,
    input: file_mutation_contract.FileMutationInput,
    targets: file_mutation_contract.ResolvedFileMutationTargets,
    workspace_root_owned: bool = true,
    call_id_owned: bool = true,
    input_owned: bool = true,

    pub fn targetPath(self: PreparedFileMutationCall) []const u8 {
        return self.targets.canonical_target_path;
    }

    pub fn externalActionIdentity(
        self: PreparedFileMutationCall,
    ) ?FileMutationActionIdentity {
        if (self.targets.anchor.scope != .external) return null;
        return FileMutationActionIdentity.init(
            self.targets.canonical_target_path,
            self.input,
        );
    }

    pub fn deinit(self: *PreparedFileMutationCall, alloc: Allocator) void {
        if (self.input_owned) {
            self.input.deinit(alloc);
            self.input_owned = false;
        }
        self.targets.deinit(alloc);
        if (self.call_id_owned) {
            alloc.free(self.call_id);
            self.call_id_owned = false;
        }
        if (self.workspace_root_owned) {
            alloc.free(self.workspace_root);
            self.workspace_root_owned = false;
        }
    }

    fn takeInput(self: *PreparedFileMutationCall) file_mutation_contract.FileMutationInput {
        std.debug.assert(self.input_owned);
        self.input_owned = false;
        return self.input;
    }

    fn takeTargets(self: *PreparedFileMutationCall) file_mutation_contract.ResolvedFileMutationTargets {
        std.debug.assert(self.targets.owns_memory);
        const targets = self.targets;
        self.targets.relinquish();
        return targets;
    }
};

/// Canonical, provider-call-ID-independent identity for one external file
/// mutation request. The fixed-size value is safe to retain for one agent turn
/// without retaining decoded tool inputs or filesystem proof allocations.
pub const FileMutationActionIdentity = struct {
    kind: file_mutation_contract.Kind,
    target_hash: types.ContentHash,
    first_argument_hash: types.ContentHash,
    second_argument_hash: types.ContentHash,

    fn init(
        canonical_target_path: []const u8,
        input: file_mutation_contract.FileMutationInput,
    ) FileMutationActionIdentity {
        var identity: FileMutationActionIdentity = .{
            .kind = std.meta.activeTag(input),
            .target_hash = hashIdentityField(canonical_target_path),
            .first_argument_hash = undefined,
            .second_argument_hash = undefined,
        };
        switch (input) {
            .write => |write| {
                identity.first_argument_hash = hashIdentityField(write.content);
                identity.second_argument_hash = hashIdentityField(
                    "write-file-no-second-argument",
                );
            },
            .edit => |edit| {
                identity.first_argument_hash = hashIdentityField(edit.old_string);
                identity.second_argument_hash = hashIdentityField(edit.new_string);
            },
        }
        return identity;
    }

    pub fn eql(
        a: FileMutationActionIdentity,
        b: FileMutationActionIdentity,
    ) bool {
        return std.meta.eql(a, b);
    }
};

fn hashIdentityField(value: []const u8) types.ContentHash {
    var digest: types.ContentHash = undefined;
    std.crypto.hash.sha2.Sha256.hash(value, &digest, .{});
    return digest;
}

const FileMutationPreparation = union(enum) {
    prepared: PreparedFileMutationCall,
    tool_failure: []const u8,
    /// The name matches the file-mutation contract but the registered tool is
    /// a host-supplied executor (e.g. an embedder's own `write_file`), so the
    /// builtin mutation contract does not apply and the caller must fall back
    /// to ordinary dispatch.
    not_file_mutation,
};

pub const FileMutationExecutionPreparation = union(enum) {
    prepared: PreparedFileMutationCall,
    target_resolution_failure: []const u8,
    tool_failure: []const u8,
    not_file_mutation,
};

const FileMutationDecodeResult = union(enum) {
    input: file_mutation_contract.FileMutationInput,
    failure: []const u8,
    /// Registered, but executed by the host rather than the builtin file
    /// mutation implementation.
    not_file_mutation,
};

var file_mutation_decode_count: usize = 0;
var file_mutation_resolution_count: usize = 0;

fn decodeFileMutationInput(
    arena: Allocator,
    registry: tool_dispatch.Registry,
    call: ToolCall,
) !FileMutationDecodeResult {
    const tool = registry.lookup(call.name) orelse return .{
        .failure = try arena.dupe(
            u8,
            "file mutation tool is not registered",
        ),
    };
    const kind: file_mutation_contract.Kind = switch (tool.executor_kind) {
        .write_file => .write,
        .edit_file => .edit,
        // A host tool may reuse the reserved names; it is not the builtin
        // mutation, so the contract steps aside instead of failing the call.
        .host => return .not_file_mutation,
        else => return .{ .failure = try arena.dupe(
            u8,
            "unsupported file mutation tool",
        ) },
    };
    const take_input = tool.take_file_mutation_input_fn orelse return .{
        .failure = try arena.dupe(
            u8,
            "file mutation tool registration is missing canonical input ownership",
        ),
    };

    if (builtin.is_test) file_mutation_decode_count += 1;
    const decode_ctx = tool_dispatch.DispatchContext{ .allocator = arena };
    const decoded = try tool.decode(decode_ctx, call.arguments_json);
    return switch (decoded) {
        .failure => |reason| .{ .failure = reason },
        .input => |tool_input| blk: {
            var tool_input_owned = true;
            defer if (tool_input_owned) tool_input.deinit(arena);
            if (tool.validate) |validate| {
                if (try validate(decode_ctx, tool_input)) |reason| {
                    break :blk .{ .failure = reason };
                }
            }
            var input = take_input(tool_input, arena);
            tool_input_owned = false;
            if (std.meta.activeTag(input) != kind) {
                input.deinit(arena);
                break :blk .{ .failure = try arena.dupe(
                    u8,
                    "file mutation tool registration returned mismatched input kind",
                ) };
            }
            break :blk .{ .input = input };
        },
    };
}

/// The reason a file tool gives when its target cannot be admitted. The trust file has its own reason, which
/// names the one command that changes it.
fn targetFailureText(alloc: Allocator, failure: file_mutation_contract.FileTargetResolutionFailure, path: []const u8) ![]const u8 {
    switch (failure) {
        .hooks_trust_file => return alloc.dupe(u8, "the hooks trust file changes only through fx hook trust"),
        .control_dir => return alloc.dupe(u8, "the control dir takes only commands its controller signs; no file tool writes it"),
        .control_dir_unchecked => return alloc.dupe(u8, "fx cannot check where the control dir is, so no file tool writes until it can; make the folders on its path readable again"),
        else => {
            const reason = "file mutation target resolution failed";
            if (builtin.target.os.tag != .macos or failure != .filesystem_unavailable) {
                return fmt_rt.allocPrint(alloc, "{s}: {s}", .{ reason, @tagName(failure) });
            }
            const shown_path = try model_context_encoding.scalarAlloc(alloc, path);
            defer alloc.free(shown_path);
            return fmt_rt.allocPrint(alloc, "{s}: {s}. \"{s}\"{s}", .{ reason, @tagName(failure), shown_path, cloud_storage_hint });
        },
    }
}

pub fn prepareFileMutationCall(
    alloc: Allocator,
    call: ToolCall,
    request: FileMutationPreparationRequest,
) !FileMutationPreparation {
    return switch (try prepareFileMutationCallForExecution(alloc, call, request)) {
        .prepared => |value| .{ .prepared = value },
        .target_resolution_failure => |reason| .{ .tool_failure = reason },
        .tool_failure => |reason| .{ .tool_failure = reason },
        .not_file_mutation => .not_file_mutation,
    };
}

pub fn prepareFileMutationCallForExecution(
    alloc: Allocator,
    call: ToolCall,
    request: FileMutationPreparationRequest,
) !FileMutationExecutionPreparation {
    var input = switch (try decodeFileMutationInput(
        alloc,
        request.tool_registry,
        call,
    )) {
        .failure => |reason| return .{ .tool_failure = reason },
        .not_file_mutation => return .not_file_mutation,
        .input => |value| value,
    };
    var input_owned = true;
    defer if (input_owned) input.deinit(alloc);

    if (builtin.is_test) file_mutation_resolution_count += 1;
    var targets = switch (try permissions.prepareFileMutationTargets(
        alloc,
        request.workspace_root,
        input,
    )) {
        .target_resolution_failure => |failure| return .{ .target_resolution_failure = try targetFailureText(alloc, failure, input.path()) },
        .prepared => |value| value,
    };
    errdefer targets.deinit(alloc);

    const workspace_root = try alloc.dupe(u8, request.workspace_root);
    errdefer alloc.free(workspace_root);
    const call_id = try alloc.dupe(u8, call.id);
    var arguments_hasher = std.crypto.hash.sha2.Sha256.init(.{});
    arguments_hasher.update(call.arguments_json);
    input_owned = false;
    return .{ .prepared = .{
        .call_id = call_id,
        .arguments_hash = arguments_hasher.finalResult(),
        .workspace_root = workspace_root,
        .input = input,
        .targets = targets,
    } };
}

fn exactFileMutationMatchesPrior(
    prev: file_mutation_contract.FileExecutionAuthorization,
    curr: file_mutation_contract.FileExecutionAuthorization,
) bool {
    const prev_prepared = prev.prepared orelse return false;
    const curr_prepared = curr.prepared orelse return false;
    if (!prev.policy_targets.targetIdentityEql(curr.policy_targets)) return false;
    if (!prev_prepared.policy_targets.targetIdentityEql(curr_prepared.policy_targets)) return false;
    if (prev_prepared.kind != curr_prepared.kind) return false;
    if (!std.mem.eql(u8, prev_prepared.tool_name, curr_prepared.tool_name)) return false;
    if (!std.mem.eql(u8, prev_prepared.target_path, curr_prepared.target_path)) return false;
    const same_preimage = switch (prev_prepared.preimage) {
        .absent => curr_prepared.preimage == .absent,
        .present => |prev_present| switch (curr_prepared.preimage) {
            .absent => false,
            .present => |curr_present| std.mem.eql(u8, &prev_present.content_hash, &curr_present.content_hash) and
                std.mem.eql(u8, prev_present.content, curr_present.content),
        },
    };
    if (!same_preimage) return false;
    if (!std.mem.eql(u8, prev_prepared.after_content, curr_prepared.after_content)) return false;
    return prev.control_file == curr.control_file;
}

fn preflightPreparedFileMutation(
    arena: Allocator,
    call: ToolCall,
    prepared: *PreparedFileMutationCall,
    request: FileMutationPreflightRequest,
) !FileMutationPreflight {
    defer prepared.deinit(arena);
    if (!builtin_tools_built) return .{ .tool_failure = "file mutation preflight is unavailable for host tools" };

    const expected_kind: file_mutation_contract.Kind =
        if (std.mem.eql(u8, call.name, "write_file"))
            .write
        else if (std.mem.eql(u8, call.name, "edit_file"))
            .edit
        else
            return .{ .tool_failure = "prepared file mutation no longer matches tool call" };
    if (std.meta.activeTag(prepared.input) != expected_kind or
        !std.mem.eql(u8, prepared.call_id, call.id) or
        !std.mem.eql(u8, prepared.workspace_root, request.workspace_root))
    {
        return .{ .tool_failure = "prepared file mutation no longer matches tool call" };
    }
    var arguments_hasher = std.crypto.hash.sha2.Sha256.init(.{});
    arguments_hasher.update(call.arguments_json);
    if (!std.mem.eql(u8, &prepared.arguments_hash, &arguments_hasher.finalResult())) {
        return .{ .tool_failure = "prepared file mutation no longer matches tool call" };
    }

    var input = prepared.takeInput();
    var input_owned = true;
    defer if (input_owned) input.deinit(arena);
    var targets = prepared.takeTargets();
    // A control file takes a person's answer in every mode, full access too, and no hook, saved approval, grant,
    // or rule stands in for it (`control_file_targets.zig`). A settings change needs the person only when it changes
    // an authority key, which only the prepared change can tell.
    const control = targets.control_file;
    const whole_control_file = control == .person_only or control == .unchecked;

    const policy_result = if (request.permission_mode == .yolo)
        try permissions.authorizePreparedFileMutationTargets(arena, &targets)
    else
        try permissions.evaluatePreparedFileMutationTargetsInScope(
            arena,
            request.access_scope orelse workspace_access.AccessScope.primaryOnly(request.workspace_root),
            expected_kind,
            &targets,
            request.permission_mode,
            request.permission_rules,
            request.session_grants,
            request.local_grants,
        );
    var policy_targets = switch (policy_result) {
        .target_resolution_failure => |failure| {
            return .{ .tool_failure = try targetFailureText(arena, failure, input.path()) };
        },
        .policy_denied => return .policy_denied,
        .evaluated => |evaluated| evaluated,
    };
    var policy_targets_owned = true;
    defer if (policy_targets_owned) policy_targets.deinitOwned(arena);

    // A hook's ask makes the change need a prompt, even when the policy and grants would approve it.
    const edit_prompt_required = policy_targets.prompt_required or request.hook_asks or whole_control_file;
    const read_requires_prompt =
        request.permission_mode != .yolo and
        try fileMutationEqualityDisclosureRequiresPrompt(
            arena,
            request,
            policy_targets.canonical_target_path,
        );
    const equality_prompt_required =
        read_requires_prompt and policy_targets.items[0].expected_identity != null;
    // Where no one can answer, a change that may need the person stops before fx reads the file, so whether an edit
    // matches cannot tell the agent anything about a file it may not read: a whole control file is refused, and a
    // settings change whose read needs a prompt waits for a person, as any such change does.
    if (control != .none and !request.person_can_answer and !request.prepare_permission_identity) {
        if (whole_control_file) {
            return .{ .tool_failure = try control_file_targets.noPersonRefusal(
                arena,
                request.workspace_root,
                control,
                policy_targets.canonical_target_path,
            ) };
        }
        if (read_requires_prompt) {
            input_owned = false;
            policy_targets_owned = false;
            return .{ .permission_required = .{
                .input = input,
                .policy_targets = policy_targets,
                .read_disclosure_required = equality_prompt_required,
            } };
        }
    }

    var authorization: file_mutation_contract.FileExecutionAuthorization = .{
        .input = input,
        .policy_targets = policy_targets,
        .read_disclosure_required = equality_prompt_required,
        // A failed edit here returns before any prompt or review, so it may
        // quote the file only when reading it needs neither.
        .edit_failure_detail = if (read_requires_prompt) .plain else .file_lines,
    };
    const state_may_decide = if (request.session_permission_state) |state|
        state.rules.items.len > 0
    else
        false;
    if (!edit_prompt_required and
        !equality_prompt_required and
        !state_may_decide and
        !request.prepare_permission_identity and
        control == .none)
    {
        input_owned = false;
        policy_targets_owned = false;
        return .{ .allowed = authorization };
    }
    const saved_mutation_denies_target = if (equality_prompt_required)
        if (request.session_permission_state) |state|
            savedFileMutationDeniesTarget(state.*, call.name, policy_targets.canonical_target_path)
        else
            false
    else
        false;
    // A saved file-mutation deny key hashes the preimage, so checking it requires reading the file. When reading needs
    // a prompt, halt before preparing even if edit is allowed, so misses, saved denies, and file edits stay identical.
    if (saved_mutation_denies_target and !request.prepare_permission_identity) {
        input_owned = false;
        policy_targets_owned = false;
        return .{ .permission_required = authorization };
    }
    // Stop before reading whenever no person in ask mode can answer (including all auto sessions and ask-only hooks),
    // so matching or diffing cannot leak protected contents. Hook approvals and permission-state keying still prepare.
    if ((!request.can_prompt or !request.person_can_answer or request.permission_mode == .auto) and
        edit_prompt_required and
        equality_prompt_required and
        !request.hook_allows and
        !request.prepare_permission_identity)
    {
        input_owned = false;
        policy_targets_owned = false;
        return .{ .permission_required = authorization };
    }

    authorization.prepared = switch (try file_mutation.prepareResolvedTarget(
        arena,
        call,
        input,
        policy_targets,
        authorization.edit_failure_detail,
    )) {
        .semantic_failure => |reason| return .{ .tool_failure = reason },
        .prepared => |value| value,
    };
    const control_file = switch (control) {
        .none => false,
        .person_only, .unchecked => true,
        .settings => try control_file_targets.settingsChangeNeedsPerson(
            arena,
            switch (authorization.prepared.?.preimage) {
                .absent => null,
                .present => |present| present.content,
            },
            authorization.prepared.?.after_content,
        ),
    };
    authorization.control_file = if (control_file) control else .none;
    if (request.session_permission_state) |state| {
        // As for any other call, a key lost to out of memory, which a failed
        // write into memory also is, would skip a saved deny.
        const key = permissionStateKeyForPreparedFileMutation(
            arena,
            authorization.prepared.?,
        ) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
            else => null,
        };
        if (key) |resolved_key| switch (session_permission_state.decide(state.*, resolved_key)) {
            .deny => return .policy_denied,
            .allow => {
                // A hook that asks for a person does not accept a saved approval, and a control file does not.
                if (!request.hook_asks and !control_file) {
                    input_owned = false;
                    policy_targets_owned = false;
                    return .{ .allowed = authorization };
                }
            },
            .unresolved => {},
        };
    }
    const matches_prior = if (request.prior_file_auth) |prev|
        exactFileMutationMatchesPrior(prev, authorization)
    else
        false;
    const hook_prompt = request.hook_asks and !matches_prior;
    const control_prompt = control_file and !(matches_prior and request.prior_file_auth.?.control_file != .none);
    // A hook's ask makes the change need a prompt, including a no-op change that would need only disclosure.
    const prompt_required = hook_prompt or control_prompt or if (file_mutation_contract.preparedMutationIsNoop(
        authorization.prepared.?,
    ))
        equality_prompt_required
    else
        policy_targets.prompt_required;
    if (!prompt_required or request.prepare_permission_identity) {
        input_owned = false;
        policy_targets_owned = false;
        return .{ .allowed = authorization };
    }
    authorization.approval_intent = if (file_mutation_contract.preparedMutationIsNoop(
        authorization.prepared.?,
    ))
        .equality_disclosure
    else
        .mutation;
    if (!request.can_prompt) {
        input_owned = false;
        policy_targets_owned = false;
        return .{ .permission_required = authorization };
    }
    authorization.grant_offer = permissions.structuredFileGrantOffer(
        arena,
        request.workspace_root,
        call.name,
        policy_targets,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnsupportedFileGrantOffer,
        error.ScopeProjectionTooLarge,
        => return .{ .tool_failure = "file mutation permission scope could not be represented safely" },
    };
    input_owned = false;
    policy_targets_owned = false;
    return .{ .prompt = authorization };
}

pub fn preflightFileMutation(
    arena: Allocator,
    call: ToolCall,
    request: FileMutationPreflightRequest,
) !FileMutationPreflight {
    var prepared = switch (try prepareFileMutationCall(arena, call, .{
        .tool_registry = request.tool_registry,
        .workspace_root = request.workspace_root,
    })) {
        .tool_failure => |reason| return .{ .tool_failure = reason },
        // The preflight contract only exists for the builtin file mutations;
        // a host tool that reused the name cannot be preflighted through it.
        .not_file_mutation => return .{ .tool_failure = "file mutation preflight is unavailable for host tools" },
        .prepared => |value| value,
    };
    defer prepared.deinit(arena);
    return preflightPreparedFileMutation(arena, call, &prepared, request);
}

fn fileMutationEqualityDisclosureRequiresPrompt(
    arena: Allocator,
    request: FileMutationPreflightRequest,
    target_path: []const u8,
) !bool {
    if (request.session_permission_state) |state| {
        if (savedStructuredToolDeniesTarget(state.*, "read_file", target_path)) return true;
    }
    return switch (try permissions.ruleDecisionFor(
        arena,
        request.permission_rules,
        request.workspace_root,
        "read_file",
        target_path,
        permissionTargetKind(request.tool_registry, "read_file"),
    )) {
        .allow, .none => false,
        .deny => true,
        .ask => !permissions.sessionGrantAllowed(
            request.session_grants,
            "read_file",
            target_path,
        ) and !permissions.sessionGrantAllowed(
            request.local_grants,
            "read_file",
            target_path,
        ),
    };
}

const FileMutationAdmission = union(enum) {
    resolved: command_admission.PermissionOutcome,
    prompt: struct {
        authorization: file_mutation_contract.FileExecutionAuthorization,
        /// Set when the prompt asks the person about an action whose safety
        /// review gave no decision: the hold that stands when no answer comes.
        unavailable_review: ?command_admission.PermissionOutcome = null,
    },
};

fn fileMutationTargetsContainConfiguredAsk(
    targets: file_mutation_contract.PolicyEvaluatedFileTargets,
) bool {
    for (targets.items) |target| {
        if (target.rule == .ask and !target.session_grant_allowed) return true;
    }
    return false;
}

/// Proof that a file mutation is prepared and eligible for automatic safety review.
const ReviewableFileMutation = struct {
    authorization: file_mutation_contract.FileExecutionAuthorization,
    prepared: file_mutation_contract.PreparedFileMutation,
};

fn reviewableFileMutation(
    authorization: file_mutation_contract.FileExecutionAuthorization,
) ?ReviewableFileMutation {
    const prepared = authorization.prepared orelse return null;
    const intent = authorization.approval_intent orelse return null;
    if (intent != .mutation or
        authorization.read_disclosure_required or
        fileMutationTargetsContainConfiguredAsk(authorization.policy_targets))
    {
        return null;
    }
    return .{ .authorization = authorization, .prepared = prepared };
}

/// Out of memory is returned: a check lost to it would let a file in fx's folder or a guidance file skip the review.
fn fileMutationAuthorizationMayBypassAutoReview(
    arena: Allocator,
    input: Input,
    authorization: file_mutation_contract.FileExecutionAuthorization,
) !bool {
    if (authorization.prepared == null) return false;
    const intent = authorization.approval_intent orelse return false;
    const target_path = authorization.policy_targets.canonical_target_path;
    // The path as written can name a sensitive place that a symlinked parent folder hides from the canonical path.
    // Fail closed if the written path cannot be constructed so the write stays on the automatic review path.
    var written_path_scratch: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const written = pathing.fileTargetWrittenPath(input.workspace_root, authorization.input.path(), &written_path_scratch) catch return false;
    if (intent != .mutation or
        authorization.read_disclosure_required or
        !accessScope(input).contains(target_path) or
        !accessScope(input).contains(written) or
        sensitiveAutoWriteTarget(target_path) or
        sensitiveAutoWriteTarget(written) or
        try writtenPassesSensitiveSymlink(arena, written) or
        try workspaceControlLinkMatches(arena, input.workspace_root, target_path) or
        fileMutationTargetsContainConfiguredAsk(authorization.policy_targets))
    {
        return false;
    }
    return !try control_file_targets.inFxFolderOrGuidesAgent(arena, written, target_path);
}

/// Expands directory symlinks in `written` one hop at a time (up to `pathing.max_create_target_links`) so a chain
/// passing through a sensitive directory (such as `alias -> .husky -> scripts`) is caught. Fails closed on unexpected
/// errors or chains past the cap.
fn writtenPassesSensitiveSymlink(arena: Allocator, written: []const u8) !bool {
    var current = written;
    var hops: usize = 0;
    while (true) {
        var i: usize = 1;
        var expanded = false;
        while (i < current.len) {
            const slash = std.mem.findScalarPos(u8, current, i, '/') orelse break;
            i = slash + 1;
            const link = pathing.symlinkTargetAbsolute(arena, current[0..slash]) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.FileNotFound, error.NotDir => return false,
                else => return true,
            } orelse continue;
            hops += 1;
            if (hops > pathing.max_create_target_links) return true;
            current = try std.mem.concat(arena, u8, &.{ link, current[slash..] });
            if (sensitiveAutoWriteTarget(current)) return true;
            expanded = true;
            break;
        }
        if (!expanded) return false;
    }
}

const git_workspace_control_links = [_][]const []const u8{
    &.{".git"}, &.{ ".git", "hooks" }, &.{ ".git", "info" }, &.{ ".git", "config" }, &.{ ".git", "config.worktree" }, &.{".mcp.json"},
};

/// Whether `target_path` (or its stored spelling) hits the resolved destination of a known control entry under
/// `workspace_root` (for example `.husky -> scripts` written directly as `scripts/pre-commit`). Fails closed on errors
/// other than `pathing.nothingCanBeThere`.
fn workspaceControlLinkMatches(arena: Allocator, workspace_root: []const u8, target_path: []const u8) !bool {
    if (workspace_root.len == 0) return false;
    const stored = try control_file_targets.storedSpelling(arena, target_path);
    var parts_buf: [3][]const u8 = undefined;
    parts_buf[0] = workspace_root;
    for (sensitive_auto_write_sequences ++ git_workspace_control_links) |parts| {
        for (parts, 1..) |part, idx| parts_buf[idx] = part;
        const candidate = try std.Io.Dir.path.join(arena, parts_buf[0 .. parts.len + 1]);
        const resolved = control_file_targets.resolveStored(arena, candidate) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (pathing.nothingCanBeThere(err)) continue;
            return true;
        };
        const trimmed = std.mem.trimEnd(u8, resolved, "/");
        if (trimmed.len == 0) continue;
        if (name_fold.eql(trimmed, target_path) or name_fold.isInside(trimmed, target_path)) return true;
        if (stored) |other| if (name_fold.eql(trimmed, other) or name_fold.isInside(trimmed, other)) return true;
    }
    return false;
}

const sensitive_auto_write_sequences = [_][]const []const u8{
    &.{".gitconfig"},                &.{".gitmodules"},                &.{".gitattributes"},
    &.{".husky"},                    &.{".npmrc"},                     &.{".netrc"},
    &.{".envrc"},                    &.{ ".local", "bin" },            &.{ ".config", "git" },
    &.{ ".config", "rex" },          &.{ ".config", "systemd" },       &.{".ssh"},
    &.{ "Library", "LaunchAgents" }, &.{ "Library", "LaunchDaemons" }, &.{ ".config", "autostart" },
    &.{ ".config", "fish" },         &.{ ".fx", "mcp.json" },          &.{ ".fx", "agents" },
};

/// Whether normalized `path` (from `fileTargetWrittenPath` or `canonical_target_path`) needs the reviewer even inside
/// the workspace. Names compare with `name_fold.eql` for case- and fold-insensitive filesystems.
fn sensitiveAutoWriteTarget(path: []const u8) bool {
    if (gitPrivateTarget(path)) return true;
    for (sensitive_auto_write_sequences) |sequence| {
        if (pathContainsComponentSequence(path, sequence)) return true;
    }
    return name_fold.eql(std.Io.Dir.path.basename(path), ".mcp.json") or pathHasShellStartOrExitFileComponent(path);
}

const bare_git_dirs = [_][]const u8{ "hooks", "info", "refs" };
const bare_git_files = [_][]const u8{ "config", "config.worktree", "config.local", "head", "commondir", "gitdir", "packed-refs" };

/// Whether normalized `path` names or lies inside a `.git` file/folder or targets git's own entries directly inside a
/// bare repository's `<name>.git` folder, keeping nested clone source files such as `<name>.git/src/hooks/` off this
/// path.
fn gitPrivateTarget(path: []const u8) bool {
    var inside_bare = false;
    var after_bare_name = false;
    var last: []const u8 = "";
    var it = std.mem.tokenizeAny(u8, path, "/\\");
    while (it.next()) |component| {
        last = component;
        if (name_fold.eql(component, ".git")) return true;
        if (after_bare_name) {
            after_bare_name = false;
            for (bare_git_dirs ++ bare_git_files ++ [_][]const u8{ "worktrees", "modules" }) |entry| {
                if (name_fold.eql(component, entry)) inside_bare = true;
            }
        }
        if (inside_bare) for (bare_git_dirs) |entry| if (name_fold.eql(component, entry)) return true;
        if (!inside_bare and name_fold.endsWith(component, ".git")) after_bare_name = true;
    }
    if (!inside_bare) return false;
    for (bare_git_files) |entry| if (name_fold.eql(last, entry)) return true;
    return false;
}

/// Files a login shell runs when it exits: the person's own terminals, and zsh's also after a command fx runs without
/// the shell snapshot (`zsh -l -i -c`). They stay out of `shell_snapshot.zig`'s startup lists, so changing one does
/// not change the snapshot fingerprint.
const shell_exit_file_names = [_][]const u8{ ".zlogout", ".bash_logout" };

/// Whether any component of `path` names a bash or zsh user startup file (`shell_snapshot.zig` owns those names) or
/// a logout file.
fn pathHasShellStartOrExitFileComponent(path: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, path, "/\\");
    while (it.next()) |component| {
        if (shell_snapshot.isUserStartupFileName(component)) return true;
        for (shell_exit_file_names) |name| {
            if (name_fold.eql(component, name)) return true;
        }
    }
    return false;
}

fn pathContainsComponentSequence(
    path: []const u8,
    expected: []const []const u8,
) bool {
    if (expected.len == 0) return false;
    var matched: usize = 0;
    var index: usize = 0;
    while (index < path.len) {
        while (index < path.len and std.Io.Dir.path.isSep(path[index])) : (index += 1) {}
        const start = index;
        while (index < path.len and !std.Io.Dir.path.isSep(path[index])) : (index += 1) {}
        if (start == index) break;
        const component = path[start..index];
        if (name_fold.eql(component, expected[matched])) {
            matched += 1;
            if (matched == expected.len) return true;
        } else {
            matched = if (name_fold.eql(component, expected[0])) 1 else 0;
        }
    }
    return false;
}

fn fileMutationPermissionTargets(
    arena: Allocator,
    policy_targets: file_mutation_contract.PolicyEvaluatedFileTargets,
) ![]permissions.PermissionCallTarget {
    const targets = try arena.alloc(
        permissions.PermissionCallTarget,
        policy_targets.items.len,
    );
    for (policy_targets.items, 0..) |item, index| {
        targets[index] = .{
            .role = @tagName(item.kind),
            .path = try arena.dupe(
                u8,
                policy_targets.permissionPath(item),
            ),
        };
    }
    return targets;
}

fn reviewRequestForCall(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    targets: []const permissions.PermissionCallTarget,
    is_dynamic_tool: bool,
    reviewable_file: ?ReviewableFileMutation,
) !permission_auto_classifier.ReviewRequest {
    const action: permission_auto_classifier.Action =
        if (reviewable_file) |reviewable| blk: {
            const prepared = reviewable.prepared;
            break :blk .{ .file_mutation = .{
                .tool_name = call.name,
                .display_path = prepared.display_path,
                .preimage = switch (prepared.preimage) {
                    .absent => .absent,
                    .present => .present,
                },
                .additions = prepared.review.additions,
                .deletions = prepared.review.deletions,
                .review = prepared.review,
            } };
        } else if (builtin_tools_built and try isRunCommandCall(input, arena, call)) blk: {
            const command = try runCommandContext(input, arena, call);
            break :blk .{ .command = .{
                .command = command.command,
                .resolved_cwd = command.resolved_cwd,
                .background = command.monitor_kind != .none,
                .target_os = command.target_os,
                .environment = command.environment,
                .monitor_kind = command.monitor_kind,
                .monitor_every = command.monitor_every,
                .monitor_until = command.monitor_until,
            } };
        } else if (builtin_tools_built and try isShellInputCall(input, arena, call)) blk: {
            break :blk .{ .shell_input = .{
                .arguments_json = call.arguments_json,
                .receiver = try shellInputReceiver(input, arena, call),
            } };
        } else blk: {
            break :blk .{ .tool = .{
                .tool_name = call.name,
                .arguments_json = call.arguments_json,
                .schema_json = if (is_dynamic_tool) input.mcp_review_schema_json else null,
                .schema_required = is_dynamic_tool,
            } };
        };
    var review_turn = input.permission_review_turn orelse
        return error.PermissionReviewContextUnavailable;
    const prior_tool_results = try permission_auto_classifier.selectPriorToolResults(
        arena,
        review_turn.current_turn_untrusted_messages,
        review_turn.target_call_id,
    );
    review_turn.current_turn_untrusted_messages = &.{};
    return .{
        .review_turn = review_turn,
        .proven_bindings = try provenBindingsForAction(arena, action),
        .prior_tool_results = prior_tool_results,
        .targets = targets,
        .action = action,
        .stored_results = try storedResultsFor(input, arena),
    };
}

fn isShellInputCall(input: Input, arena: Allocator, call: ToolCall) !bool {
    const tool = registeredTool(input, call.name) orelse return false;
    if (!std.mem.eql(u8, call.name, "shell") or tool.executor_kind != .terminal) return false;
    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    if (!std.mem.eql(u8, tool_args.optionalStringArg(args, "action") orelse "", "interact")) return false;
    return tool_args.shellInteractChars(args) != null;
}

fn shellInputReceiver(
    input: Input,
    arena: Allocator,
    call: ToolCall,
) !?permission_auto_classifier.ShellInputReceiver {
    var context = input.terminal_review_context orelse return null;
    context.alloc = arena;
    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    const session_id = try tool_args.requiredStringArg(args, "session_id");
    const snapshot = terminal_managed_observer.inspectInput(context, session_id) catch |err| {
        if (err == error.OutOfMemory or err == error.Cancelled) return err;
        debug_trace.logf("permission", "event=shell_input_review_receiver_unavailable call_id={s} session_id={s} reason={t}", .{ call.id, session_id, err });
        // Captured commands never write a terminal record; distinguish them
        // from missing or corrupt TTY records, which stay fail-closed below (RULES S1).
        if (err == error.TerminalRecordNotFound and context.managed_runtime.backendFor(session_id) == .captured) {
            return if (context.managed_runtime.stateFor(session_id)) |state| switch (state) {
                .running => error.ShellInputNotTty,
                .completed, .stopped, .lost => error.ShellInputSessionEnded,
            } else error.ShellInputSessionEnded;
        }
        // A session that has exited, closed, or gone missing can no longer
        // take input. Closing it revokes its authority, so that error means
        // the same. Any other failure keeps the review hold.
        if (err == error.TerminalSessionEnded or err == error.TerminalSessionNotFound or
            err == error.TerminalSessionLost or err == error.AuthorityRevoked) return error.ShellInputSessionEnded;
        return null;
    };
    // The request borrows these owned slices for the admission arena's lifetime.
    return .{
        .session_id = snapshot.session_id,
        .launch_command = snapshot.launch_command,
        .cwd = snapshot.cwd,
        .screen = snapshot.screen,
    };
}

/// Tells the agent that its input went nowhere because the target session has
/// ended, and what to do instead.
fn shellInputSessionEndedText(arena: Allocator, call: ToolCall) ![]const u8 {
    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    const session_id = try tool_args.requiredStringArg(args, "session_id");
    return arena.print(
        "Session {f} is no longer running, so it can't take input. Nothing was sent. Start a new session, or read the old session's final output with an interact call that sends no input.",
        .{text_utils.terminalSafe(session_id)},
    );
}

/// Tells the agent that its input went nowhere because the target session is
/// a captured (non-TTY) command, and what to do instead.
fn shellInputNotTtyText(arena: Allocator, call: ToolCall) ![]const u8 {
    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    const session_id = try tool_args.requiredStringArg(args, "session_id");
    return arena.print(
        "Session {f} is a captured (non-TTY) session (InvalidBackend), so it can't receive stdin input. Nothing was sent. Call interact without chars to poll output, or start a new session with tty=true.",
        .{text_utils.terminalSafe(session_id)},
    );
}

fn provenBindingsForAction(
    arena: Allocator,
    action: permission_auto_classifier.Action,
) !permission_auto_classifier.ProvenBindings {
    const command = switch (action) {
        .command => |value| if (builtin_tools_built) value else return .{},
        .file_mutation, .tool, .shell_input => return .{},
    };
    const expected = try directGitPushBranch(arena, command.command) orelse
        return .{};
    const branch = try current_branch.read(arena, command.resolved_cwd) orelse
        return .{};
    return if (std.mem.eql(u8, expected, branch))
        .{ .current_branch = branch }
    else
        .{};
}

fn directGitPushBranch(
    arena: Allocator,
    command: []const u8,
) Allocator.Error!?[]const u8 {
    if (command_lex.unsafe_compound_indicator(command)) return null;
    var argv = command_lex.tokenize_argv(arena, command) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer argv.deinit(arena);
    if (argv.tokens.len < 4 or
        !std.mem.eql(u8, argv.tokens[0].value, "git") or
        !std.mem.eql(u8, argv.tokens[1].value, "push"))
    {
        return null;
    }
    for (argv.tokens) |token| {
        // A word that starts with an unquoted `#` starts a comment, so the
        // words after it are not the branch that git pushes.
        if (token.raw.len > 0 and token.raw[0] == '#') return null;
        if (!token.quoted and (command_lex.redirection_kind(token.value) or
            command_lex.isListOperator(token.value))) return null;
    }
    const branch = argv.tokens[argv.tokens.len - 1];
    if (branch.value.len == 0 or branch.value[0] == '-' or
        std.mem.eql(u8, branch.value, "HEAD") or
        !literalShellToken(branch.raw))
    {
        return null;
    }
    return try arena.dupe(u8, branch.value);
}

fn literalShellToken(raw: []const u8) bool {
    var in_single = false;
    var in_double = false;
    var escaped = false;
    for (raw) |byte| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (byte == '\\' and !in_single) {
            escaped = true;
            continue;
        }
        if (byte == '\'' and !in_double) {
            in_single = !in_single;
            continue;
        }
        if (byte == '"' and !in_single) {
            in_double = !in_double;
            continue;
        }
        if (in_single) continue;
        if (byte == '$' or byte == '`') return false;
        if (!in_double and (byte == '*' or byte == '?' or byte == '[' or
            byte == '~')) return false;
    }
    return !escaped and !in_single and !in_double;
}

test "a monitor start is judged as a command run, and its list and stop as terminal actions" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    const input: Input = .{
        .workspace_root = "/tmp/workspace",
        .permission_grants = &.{},
        .permission_rules = .{},
        .tool_registry = test_admission_registry,
        .worker = &worker,
        .advertised_dynamic_tool_names = &.{},
        .mcp_runtime = .{},
    };
    const start: ToolCall = .{ .id = "s", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"command\":\"gh pr checks 1 --watch\"}" };
    const list: ToolCall = .{ .id = "l", .name = "monitor", .arguments_json = "{\"action\":\"list\"}" };
    const stop: ToolCall = .{ .id = "x", .name = "monitor", .arguments_json = "{\"action\":\"stop\",\"id\":\"shell-1\"}" };
    const shell_stop: ToolCall = .{ .id = "y", .name = "shell", .arguments_json = "{\"action\":\"stop\",\"session_id\":\"shell-1\"}" };
    // The same rules and grants as a shell run of that command.
    try std.testing.expectEqualStrings("run_command", try permissionNameForCall(input, arena, start));
    const command = try runCommandContext(input, arena, start);
    try std.testing.expectEqualStrings("gh pr checks 1 --watch", command.command);
    // The same kind as the shell tool's own list-like and stop actions.
    try std.testing.expectEqualStrings("terminal", try permissionNameForCall(input, arena, list));
    try std.testing.expectEqualStrings("terminal", try permissionNameForCall(input, arena, stop));
    try std.testing.expectEqualStrings("terminal", try permissionNameForCall(input, arena, shell_stop));
    try std.testing.expectError(error.NotRunCommand, runCommandContext(input, arena, list));
}

test "direct git push branch proof accepts only explicit literal operands" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings(
        "feature/media-ui",
        (try directGitPushBranch(
            arena,
            "git push origin feature/media-ui",
        )).?,
    );
    try std.testing.expectEqualStrings(
        "feature/media-ui",
        (try directGitPushBranch(
            arena,
            "git push origin 'feature/media-ui'",
        )).?,
    );
    for ([_][]const u8{
        "rtk git push origin feature/media-ui",
        "git push origin HEAD",
        "git push origin $BRANCH",
        "git push origin \"${BRANCH}\"",
        "git push origin `current-branch`",
        "git push origin $(current-branch)",
        "git push origin feature/*",
        "git push origin feature/media-ui && printf done",
        // The `#` starts a comment, so the last word is not the pushed branch.
        "git push origin feature/media-ui # other-branch",
        "git push origin #feature/media-ui",
        "git push origin other # feature/media-ui",
    }) |command| {
        try std.testing.expect(try directGitPushBranch(arena, command) == null);
    }
    // The shell pushes `feature/media-ui\r`, so the proof keeps the `\r` and
    // no longer matches the current branch.
    try std.testing.expectEqualStrings(
        "feature/media-ui\r",
        (try directGitPushBranch(arena, "git push origin feature/media-ui\r")).?,
    );
}

/// What `/trace` keeps of one review's result.
const ReviewTrace = struct {
    outcome: diagnostics.AutoReviewOutcome,
    risk: diagnostics.AutoReviewRisk = .none,
    /// Why no decision came, or the error's name.
    reason: []const u8 = "",
    rationale: []const u8 = "",
    attempts: []const diagnostics.AutoReviewAttempt = &.{},
    attempts_omitted: u16 = 0,
};

fn reviewTraceOf(review: permission_auto_classifier.ParseOutcome) ReviewTrace {
    return switch (review) {
        .valid => |result| .{
            .outcome = switch (result.decision) {
                .clear => .clear,
                .caution => .caution,
            },
            .risk = traceRisk(result.risk),
            .rationale = result.rationale,
        },
        .evidence_incomplete => .{ .outcome = .held, .reason = "review_evidence_incomplete" },
        .invalid => |reason| .{ .outcome = .unavailable, .reason = @tagName(reason) },
    };
}

fn traceRisk(risk: permission_auto_classifier.Risk) diagnostics.AutoReviewRisk {
    return switch (risk) {
        .low => .low,
        .medium => .medium,
        .high => .high,
        .critical => .critical,
    };
}

fn traceOrigin(review_turn: ?permission_auto_classifier.ReviewTurnContext) diagnostics.AutoReviewOrigin {
    const turn = review_turn orelse return .root;
    return switch (turn.origin) {
        .root => .root,
        .subagent => .subagent,
    };
}

/// The command, shell input, file path, or tool arguments a review judged.
fn reviewedActionText(action: permission_auto_classifier.Action) []const u8 {
    return switch (action) {
        .command => |command| command.command,
        .shell_input => |shell_input| shell_input.arguments_json,
        .file_mutation => |mutation| mutation.display_path,
        .tool => |tool| tool.arguments_json,
    };
}

/// Records a review for `/trace`. With no reviewed action, as when no review
/// could start, the call's own arguments stand in for it.
fn recordAutoReview(
    chat: u64,
    call: ToolCall,
    review_turn: ?permission_auto_classifier.ReviewTurnContext,
    action: ?permission_auto_classifier.Action,
    trace: ReviewTrace,
    started_ms: i64,
    ended_ms: i64,
    record_network_calls: bool,
) void {
    diagnostics.recordAutoReview(.{
        .outcome = trace.outcome,
        .risk = trace.risk,
        .origin = traceOrigin(review_turn),
        .chat = chat,
        .elapsed_ms = @intCast(std.math.clamp(ended_ms - started_ms, 0, std.math.maxInt(u32))),
        .call_id = call.id,
        .tool_name = call.name,
        .action_kind = if (action) |value| @tagName(std.meta.activeTag(value)) else "",
        .action = if (action) |value| reviewedActionText(value) else call.arguments_json,
        .reason = trace.reason,
        .rationale = trace.rationale,
        .attempts = trace.attempts,
        .attempts_omitted = trace.attempts_omitted,
        .at_ms = started_ms,
    });
    if (!record_network_calls) return;
    for (trace.attempts, 0..) |attempt, index| {
        if (attempt.result == .cancelled) continue;
        var net_call: diagnostics.NetworkCall = .{
            .kind = .auto_review,
            .chat = chat,
            .started_at_ms = if (attempt.started_at_ms > 0) attempt.started_at_ms else started_ms,
            .duration_ms = attempt.elapsed_ms,
            .status = if (attempt.result == .cancelled) 0 else if (attempt.result == .answered and attempt.http_status == 0) 200 else attempt.http_status,
            .try_number = @intCast(@min(@as(usize, trace.attempts_omitted) + index + 1, std.math.maxInt(u16))),
        };
        if (attempt.result != .cancelled) {
            const err_name = attempt.errorName();
            if (err_name.len > 0) {
                net_call.setError(err_name);
            } else if (attempt.result == .malformed or (attempt.result != .answered and attempt.http_status == 0)) {
                net_call.setError(@tagName(attempt.result));
            }
        }
        diagnostics.recordNetworkCall(net_call);
    }
}

/// Records, for `/trace`, a hold the turn's review cache returned for `call`
/// with no new review. Its arguments stand in for the reviewed action.
pub fn recordReusedReviewHold(
    call: ToolCall,
    hold: command_admission.PermissionOutcome,
    from_subagent: bool,
    chat: u64,
) void {
    const evidence_incomplete = hold.denial_reason == .review_evidence_incomplete;
    const caution = hold.auto_review_result;
    diagnostics.recordAutoReview(.{
        .outcome = if (evidence_incomplete) .held else .caution,
        .risk = if (caution) |result| traceRisk(result.risk) else .none,
        .origin = if (from_subagent) .subagent else .root,
        .reused = true,
        .chat = chat,
        .call_id = call.id,
        .tool_name = call.name,
        .action = call.arguments_json,
        .reason = if (evidence_incomplete) "review_evidence_incomplete" else "",
        .rationale = if (caution) |result| result.rationale else "",
        .at_ms = io_mod.milliTimestamp(),
    });
}

/// An unavailable or invalid automatic review never executes anything. It is
/// returned to the primary model as neutral advisory unavailability.
fn traceReviewerUnavailable(
    call: ToolCall,
    failure: permission_auto_classifier.InvalidReason,
) void {
    debug_trace.logf(
        "permission",
        "event=auto_review_result tool_name={s} decision=unavailable fallback_reason={s} recovery=agent_replan execution_started=false call_id={s}",
        .{ call.name, @tagName(failure), call.id },
    );
}

fn reviewerUnavailableOutcome(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    failure: permission_auto_classifier.InvalidReason,
) !command_admission.PermissionOutcome {
    traceReviewerUnavailable(call, failure);
    const now_ms = io_mod.milliTimestamp();
    recordAutoReview(input.trace_chat, call, input.permission_review_turn, null, .{ .outcome = .unavailable, .reason = @tagName(failure) }, now_ms, now_ms, false);
    return .{
        .decision = .deny,
        .denial_reason = .review_unavailable,
        .auto_review_failure = failure,
        .review_explanation = try unavailableReviewExplanation(arena, failure, null),
    };
}

/// Why a safety review gave no decision, for the person a prompt asks, from
/// its reason and the last send in `log`. Bounded, terminal-safe text that
/// `arena` owns.
fn unavailableReviewExplanation(
    arena: Allocator,
    failure: permission_auto_classifier.InvalidReason,
    log: ?*const permission_auto_classifier.AttemptLog,
) ![]const u8 {
    const ask = "Allow or reject this action yourself.";
    const last = if (log) |value| value.last() else null;
    const gateway_reason: []const u8 = if (last) |*attempt| attempt.gateway_reason.text() else "";
    var cause_buf: [64]u8 = undefined;
    const cause: []const u8 = if (last) |attempt|
        if (attempt.http_status != 0)
            fmt_rt.bufPrint(&cause_buf, "HTTP {d}", .{attempt.http_status}) catch "HTTP error"
        else if (attempt.error_name.len > 0)
            text_utils.utf8PrefixByBytes(attempt.error_name, 48)
        else
            @tagName(failure)
    else
        @tagName(failure);
    return switch (failure) {
        .transport_transient, .transport_timed_out => fmt_rt.allocPrint(
            arena,
            "Safety review unavailable: no answer after {d} tries ({s}). {s}",
            .{ if (log) |value| value.sends() else 1, cause, ask },
        ),
        // The prompt shows this on one row and cuts what does not fit, so the
        // reason comes first.
        .transport_permanent, .transport_call_failed => if (gateway_reason.len > 0) fmt_rt.allocPrint(
            arena,
            "Safety review unavailable: {s}. {s}",
            .{ gateway_reason, ask },
        ) else fmt_rt.allocPrint(
            arena,
            "Safety review unavailable: the reviewer refused the request ({s}). {s}",
            .{ cause, ask },
        ),
        .turn_review_budget_exhausted => fmt_rt.allocPrint(arena, "Safety review unavailable: this turn used all of its reviews. {s}", .{ask}),
        .reviewer_unconfigured, .transport_unconfigured => fmt_rt.allocPrint(arena, "Safety review unavailable: no reviewer is set up. {s}", .{ask}),
        .stored_answers_unread => fmt_rt.allocPrint(arena, "Safety review unavailable: the reviewer could not read all of your earlier answers. {s}", .{ask}),
        else => if (failure.is_malformed_completion())
            fmt_rt.allocPrint(arena, "Safety review unavailable: the reviewer did not return a valid decision. {s}", .{ask})
        else
            fmt_rt.allocPrint(arena, "Safety review unavailable ({s}). {s}", .{ @tagName(failure), ask }),
    };
}

/// Whether fx asks about an action whose review gave no decision. Only a
/// person or a fresh check may let it run: the terminal's and an ACP
/// client's prompters reach a person, and a subagent's reaches its parent,
/// which answers only through its own check. Elsewhere, as in `fx ask`, the
/// hold stands (`tests/tla/auto_classifier/ReviewWait.tla`
/// OnlyPersonOrParentAsked, NoSilentHold).
fn unavailableReviewAsks(input: Input, outcome: command_admission.PermissionOutcome) bool {
    if (outcome.denial_reason != .review_unavailable) return false;
    const prompter = input.permission_prompter orelse return false;
    return prompter.reachesCheck();
}

/// Asks about `hold`, an action whose safety review gave no decision, and
/// says why. A prompt that cannot open keeps the hold.
fn promptUnavailableReview(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    hold: command_admission.PermissionOutcome,
    label_override: ?[]const u8,
) !command_admission.PermissionOutcome {
    debug_trace.logf(
        "permission",
        "event=auto_review_unavailable_prompt tool_name={s} fallback_reason={s} call_id={s}",
        .{ call.name, if (hold.auto_review_failure) |failure| @tagName(failure) else "none", call.id },
    );
    const explanation = if (hold.warning) |w|
        if (hold.review_explanation) |base| try fmt_rt.allocPrint(arena, "{s} {s}", .{ w, base }) else w
    else
        hold.review_explanation;
    const asked = promptPermissionOutcome(input, arena, call, null, label_override, .approval_required, explanation) catch |err| switch (err) {
        error.OutOfMemory, error.Cancelled => return err,
        // A subagent whose request has no turn to wait in cannot ask.
        else => {
            traceUnavailablePromptFailed(call, err);
            return hold;
        },
    };
    if (asked.decision == .permission_required) return hold;
    var result = asked;
    if (result.warning == null) result.warning = hold.warning;
    return result;
}

/// Names the call whose prompt about a review with no decision could not
/// open, and why: its hold stands.
fn traceUnavailablePromptFailed(call: ToolCall, err: anyerror) void {
    debug_trace.logf(
        "permission",
        "event=auto_review_unavailable_prompt_failed tool_name={s} call_id={s} err={t} kept=hold",
        .{ call.name, call.id, err },
    );
}

/// Reduces advisory review into exact execution or a model-visible hold.
fn nonAllowAutoReviewOutcome(
    arena: Allocator,
    review: permission_auto_classifier.ParseOutcome,
    log: ?*const permission_auto_classifier.AttemptLog,
) !?command_admission.PermissionOutcome {
    if (review == .evidence_incomplete) {
        return .{
            .decision = .deny,
            .denial_reason = .review_evidence_incomplete,
        };
    }
    return switch (permission_auto_classifier.hostDisposition(review)) {
        .clear => null,
        .unavailable => switch (review) {
            .invalid => |failure| .{
                .decision = .deny,
                .denial_reason = .review_unavailable,
                .auto_review_failure = failure,
                .review_explanation = try unavailableReviewExplanation(arena, failure, log),
            },
            .valid, .evidence_incomplete => unreachable,
        },
        .caution => switch (review) {
            .valid => |result| .{
                .decision = .deny,
                .denial_reason = .review_caution,
                .auto_review_result = result,
            },
            .evidence_incomplete, .invalid => unreachable,
        },
    };
}

/// Explains an oversized `write_file` overwrite diff held before remote review
/// so the model can switch to smaller targeted `edit_file` calls without asking
/// the user. Returns null for every other tool, newly created files, non-diff
/// incomplete evidence, and targets requiring read disclosure (avoiding a
/// diff-size oracle on read-denied files, `RULES.md` S1).
fn oversizedWriteFileDiffExplanation(
    arena: Allocator,
    call: ToolCall,
    file_authorization: ?file_mutation_contract.FileExecutionAuthorization,
    cancel_flag: ?*const std.atomic.Value(bool),
) error{ OutOfMemory, Cancelled }!?[]const u8 {
    if (!std.mem.eql(u8, call.name, "write_file")) return null;
    const authorization = file_authorization orelse return null;
    if (authorization.read_disclosure_required) return null;
    const prepared = authorization.prepared orelse return null;
    if (std.meta.activeTag(prepared.preimage) != .present) return null;
    const observed_bytes = try permission_auto_classifier.serializedFileReviewBytes(
        arena,
        prepared.review,
        cancel_flag,
    );
    if (observed_bytes <= permission_auto_classifier.max_review_evidence_bytes) return null;
    return try fmt_rt.allocPrint(
        arena,
        "Serialized diff is {d} bytes, exceeding the 64 KiB ({d}-byte) automatic-review cap. Apply the change with smaller targeted edit_file calls instead of overwriting the whole file.",
        .{ observed_bytes, permission_auto_classifier.max_review_evidence_bytes },
    );
}

fn automaticReviewOutcome(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    targets: []const permissions.PermissionCallTarget,
    is_dynamic_tool: bool,
    reviewable_file: ?ReviewableFileMutation,
    git_config_warning: ?[]const u8,
) !command_admission.PermissionOutcome {
    if (!input.auto_classifier.enabled()) {
        return reviewerUnavailableOutcome(input, arena, call, .reviewer_unconfigured);
    }
    const review_turn = input.permission_review_turn orelse
        return reviewerUnavailableOutcome(input, arena, call, .invalid_context);
    if (!review_turn.review_attempt_available) {
        debug_trace.logf(
            "permission",
            "event=auto_review_budget_exhausted tool_name={s} call_id={s} execution_started=false",
            .{ call.name, call.id },
        );
        return reviewerUnavailableOutcome(input, arena, call, .turn_review_budget_exhausted);
    }

    var request = reviewRequestForCall(
        input,
        arena,
        call,
        targets,
        is_dynamic_tool,
        reviewable_file,
    ) catch |err| {
        // Input cannot reach an ended or non-TTY captured session, so nothing would
        // run and there is nothing to review. Only fx's own shell input tool ends that way.
        if (builtin_tools_built and err == error.ShellInputSessionEnded) return .{ .tool_failure = try shellInputSessionEndedText(arena, call) };
        if (builtin_tools_built and err == error.ShellInputNotTty) return .{ .tool_failure = try shellInputNotTtyText(arena, call) };
        return (try permissionTargetRefusal(arena, call, err)) orelse return err;
    };
    var attempt_log: permission_auto_classifier.AttemptLog = .{};
    if (request.action == .command) request.action.command.git_config_warning = git_config_warning;
    request.attempt_log = &attempt_log;
    const review = try runAutomaticReview(input, arena, call, request);
    if (try nonAllowAutoReviewOutcome(arena, review, &attempt_log)) |initial_blocked| {
        var blocked = initial_blocked;
        if (review == .evidence_incomplete) {
            blocked.review_explanation = try oversizedWriteFileDiffExplanation(
                arena,
                call,
                if (reviewable_file) |reviewable| reviewable.authorization else null,
                input.auto_classifier.provider_input.cancel_flag,
            );
        }
        return blocked;
    }
    var outcome = if (reviewable_file) |reviewable|
        try exactOnceFileMutationOutcome(arena, call.name, reviewable.authorization)
    else
        try permissionOutcomeForDecision(
            input,
            arena,
            call,
            .once,
            .auto_classifier,
        );
    outcome.auto_review_result = review.valid;
    return outcome;
}

/// The sends `request`'s review made, for `/trace`. The arena owns the slice.
fn traceAttempts(arena: Allocator, request: permission_auto_classifier.ReviewRequest) []const diagnostics.AutoReviewAttempt {
    const log = request.attempt_log orelse return &.{};
    const out = arena.alloc(diagnostics.AutoReviewAttempt, log.slice().len) catch return &.{};
    for (log.slice(), out) |attempt, *slot| {
        slot.* = .init(
            switch (attempt.result) {
                .answered => .answered,
                .malformed => .malformed,
                .timed_out => .timed_out,
                .transient_failure => .transient_failure,
                .permanent_failure => .permanent_failure,
                .call_failed => .call_failed,
                .cancelled => .cancelled,
            },
            attempt.elapsed_ms,
            attempt.error_name,
            attempt.http_status,
            attempt.gateway_reason.text(),
        );
        slot.started_at_ms = attempt.started_at_ms;
    }
    return out;
}

/// Sends `request`'s review made that its log does not keep.
fn traceAttemptsOmitted(request: permission_auto_classifier.ReviewRequest) u16 {
    const log = request.attempt_log orelse return 0;
    return log.omitted;
}

fn reviewCancelled(input: Input) bool {
    const flag = input.auto_classifier.provider_input.cancel_flag orelse return false;
    return flag.load(.seq_cst);
}

fn runAutomaticReviewWithAuthRefresh(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    request: permission_auto_classifier.ReviewRequest,
) !permission_auto_classifier.ParseOutcome {
    const review = try input.auto_classifier.review(arena, request);
    if (review != .invalid or review.invalid != .transport_permanent) return review;
    const log = request.attempt_log orelse return review;
    const last = log.last() orelse return review;
    if (!last.authentication_rejected) return review;
    const refresher = request.review_turn.credential_refresher orelse return review;
    const source = input.auto_classifier.provider_input.credential_source orelse return review;
    if (source == .host_managed) return review;
    if (reviewCancelled(input)) return error.Cancelled;

    // A host may zero and free its borrowed API key, account ID, and tenant
    // during refresh (`Credential.deinit`), so copy all three into `arena` first.
    const rejected_copy = try arena.dupe(u8, input.auto_classifier.provider_input.credential);
    defer std.crypto.secureZero(u8, rejected_copy);
    const account_id_copy: ?[]const u8 = if (input.auto_classifier.provider_input.account_id) |id|
        try arena.dupe(u8, id)
    else
        null;
    const tenant_copy: ?[]const u8 = if (input.auto_classifier.provider_input.tenant) |tenant|
        try arena.dupe(u8, tenant)
    else
        null;

    const renewed = try refresher.renew_fn(
        refresher.context,
        source,
        account_id_copy,
        rejected_copy,
    );
    if (reviewCancelled(input)) return error.Cancelled;
    const refreshed = renewed orelse return review;
    if (refreshed.token.len == 0 or std.mem.eql(u8, refreshed.token, rejected_copy)) return review;

    debug_trace.logf(
        "permission",
        "event=auto_review_auth_refresh tool_name={s} call_id={s}",
        .{ call.name, call.id },
    );
    var retry_classifier = input.auto_classifier;
    retry_classifier.provider_input.credential = refreshed.token;
    retry_classifier.provider_input.account_id = account_id_copy;
    retry_classifier.provider_input.tenant = refreshed.tenant orelse tenant_copy;
    return retry_classifier.review(arena, request);
}

fn runAutomaticReview(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    request: permission_auto_classifier.ReviewRequest,
) !permission_auto_classifier.ParseOutcome {
    const started_ms = io_mod.milliTimestamp();
    debug_trace.logf(
        "permission",
        "event=auto_review_start tool_name={s} action_kind={s} call_id={s}",
        .{ call.name, @tagName(std.meta.activeTag(request.action)), call.id },
    );
    const record_network_calls = if (input.auto_classifier.provider) |provider| !provider.records_network_calls else false;
    const review = runAutomaticReviewWithAuthRefresh(input, arena, call, request) catch |err| {
        debug_trace.logf(
            "permission",
            "event=auto_review_result tool_name={s} decision=cancelled_or_error fallback_reason={t} elapsed_ms={d} execution_started=false call_id={s}",
            .{ call.name, err, io_mod.milliTimestamp() - started_ms, call.id },
        );
        recordAutoReview(input.trace_chat, call, request.review_turn, request.action, .{ .outcome = .@"error", .reason = @errorName(err), .attempts = traceAttempts(arena, request), .attempts_omitted = traceAttemptsOmitted(request) }, started_ms, io_mod.milliTimestamp(), record_network_calls);
        return err;
    };
    var trace = reviewTraceOf(review);
    trace.attempts = traceAttempts(arena, request);
    trace.attempts_omitted = traceAttemptsOmitted(request);
    recordAutoReview(input.trace_chat, call, request.review_turn, request.action, trace, started_ms, io_mod.milliTimestamp(), record_network_calls);
    switch (review) {
        .valid => |result| debug_trace.logf(
            "permission",
            "event=auto_review_result tool_name={s} decision={s} fallback_reason=none elapsed_ms={d} execution_started=false call_id={s}",
            .{ call.name, @tagName(result.decision), io_mod.milliTimestamp() - started_ms, call.id },
        ),
        .evidence_incomplete => debug_trace.logf(
            "permission",
            "event=auto_review_result tool_name={s} decision=held fallback_reason=review_evidence_incomplete recovery=agent_replan elapsed_ms={d} execution_started=false call_id={s}",
            .{ call.name, io_mod.milliTimestamp() - started_ms, call.id },
        ),
        .invalid => |reason| debug_trace.logf(
            "permission",
            "event=auto_review_result tool_name={s} decision=unavailable fallback_reason={s} recovery=agent_replan elapsed_ms={d} execution_started=false call_id={s}",
            .{ call.name, @tagName(reason), io_mod.milliTimestamp() - started_ms, call.id },
        ),
    }
    return review;
}

fn resolveOrdinaryPermissionOutcome(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    targets: []const permissions.PermissionCallTarget,
    is_dynamic_tool: bool,
    permission_mode: PermissionMode,
) !command_admission.PermissionOutcome {
    const command_call = if (builtin_tools_built) try isRunCommandCall(input, arena, call) else false;
    var warning: ?[]const u8 = null;
    if (command_call) {
        if (try runCommandContextOrNull(input, arena, call)) |command| {
            const git_scan: command_effect.GitTargetScan = try command_effect.collectGitTargetDirs(arena, command.command, command.resolved_cwd);
            const allow_user_git = !git_scan.incomplete and git_scan.dirs.len > 0 and permission_mode == .auto and command.environment == .user and command.execution_mode == .captured and command.monitor_kind != .scheduled and command.placement == .local and startupNamesForAuto(input, command, try shellCallRequestsReload(arena, call)) == .clear;
            var checked_cwd = false;
            const default_outcome = try defaultRunCommandPermissionOutcome(arena, command, permission_mode, allow_user_git, &checked_cwd);
            if (default_outcome.execution_authority != null or default_outcome.tool_failure != null) return default_outcome;
            if (git_scan.dirs.len > 0) {
                if (comptime !host_target.is_wasm) if (permission_mode == .auto and command.placement == .local) {
                    for (git_scan.dirs) |dir| {
                        if (checked_cwd and std.mem.eql(u8, dir, command.resolved_cwd)) continue;
                        if (!try command_effect.isGitRepoSafe(arena, dir)) return .{ .tool_failure = unsafe_git_hold_output };
                    }
                };
                for (git_scan.dirs) |dir| if (try command_effect.repoConfigHasNullByte(arena, dir)) {
                    warning = command_effect.git_config_null_byte_warning;
                    break;
                };
            }
        }
    }
    if (toolApprovalPolicy(input, call.name) == .ask_only) {
        return if (permission_mode == .auto)
            ordinaryPermissionOutcome(.once)
        else
            .{ .decision = .permission_required };
    }
    if (permission_mode == .auto and
        !command_call and
        !is_dynamic_tool and
        try registeredTerminalCallReadsOnly(input, arena, call))
    {
        return ordinaryPermissionOutcome(.once);
    }
    if (!command_call and !toolRequiresApproval(input, call.name) and !is_dynamic_tool) {
        return ordinaryPermissionOutcome(.once);
    }

    if (permission_mode == .auto) {
        var reviewed = try automaticReviewOutcome(
            input,
            arena,
            call,
            targets,
            is_dynamic_tool,
            null,
            warning,
        );
        reviewed.warning = warning;
        return reviewed;
    }

    return .{ .decision = .permission_required, .warning = warning };
}

fn resolveFileMutationAdmission(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
    prior_file_auth: ?file_mutation_contract.FileExecutionAuthorization,
) !FileMutationAdmission {
    var preflight_request = fileMutationPreflightRequest(input, permission_mode, local_grants);
    preflight_request.prior_file_auth = prior_file_auth;
    return resolveFileMutationPreflightAdmission(
        input,
        arena,
        call,
        permission_mode,
        try preflightFileMutation(
            arena,
            call,
            preflight_request,
        ),
    );
}

fn resolvePreparedFileMutationAdmission(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    prepared: *PreparedFileMutationCall,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
) !FileMutationAdmission {
    return resolveFileMutationPreflightAdmission(
        input,
        arena,
        call,
        permission_mode,
        try preflightPreparedFileMutation(
            arena,
            call,
            prepared,
            fileMutationPreflightRequest(input, permission_mode, local_grants),
        ),
    );
}

fn fileMutationPreflightRequest(
    input: Input,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
) FileMutationPreflightRequest {
    return .{
        .tool_registry = input.tool_registry,
        .workspace_root = input.workspace_root,
        .access_scope = input.access_scope,
        .permission_rules = input.permission_rules,
        .session_grants = input.permission_grants,
        .permission_mode = permission_mode,
        .local_grants = local_grants,
        .can_prompt = input.permission_prompter != null or permission_mode == .auto,
        .session_permission_state = input.session_permission_state,
        .hook_asks = hookPermissionOf(input) == .ask,
        .hook_allows = hookPermissionOf(input) == .allow,
        .person_can_answer = personCanAnswer(input),
    };
}

/// Whether a person answers `input`'s prompts, at once or through a subagent's parents.
fn personCanAnswer(input: Input) bool {
    const prompter = input.permission_prompter orelse return false;
    return prompter.reachesPerson();
}

fn resolveFileMutationPreflightAdmission(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    permission_mode: PermissionMode,
    preflight: FileMutationPreflight,
) !FileMutationAdmission {
    return switch (preflight) {
        .tool_failure => |reason| .{ .resolved = .{ .tool_failure = reason } },
        .policy_denied => .{ .resolved = .{ .decision = .policy_denied } },
        .allowed => |authorization| .{ .resolved = .{
            .decision = .once,
            .execution_authority = .{ .file_mutation = authorization },
        } },
        .permission_required, .prompt => |authorization| blk: {
            // Only a person changes a control file: no hook, bypass, or review answers for them. A subagent's prompt
            // goes to its parent, whose own check of the call comes here again, only in a tree a person answers.
            // Where no one can ask a person, the change does not run.
            if (authorization.control_file != .none) {
                if (personCanAnswer(input) and authorization.prepared != null) break :blk .{ .prompt = .{ .authorization = authorization } };
                break :blk .{ .resolved = .{ .tool_failure = try control_file_targets.noPersonRefusal(
                    arena,
                    input.workspace_root,
                    authorization.control_file,
                    authorization.policy_targets.canonical_target_path,
                ) } };
            }
            // A hook that asks for a person takes the prompt, not the automatic bypass or review.
            if (hookPermissionOf(input) == .ask) break :blk .{ .prompt = .{
                .authorization = authorization,
            } };
            // A hook approval replaces the review and the prompt, but not a configured ask rule.
            // Execution refuses an unprepared change that needs a prompt, so that case keeps the normal path.
            if (hookPermissionOf(input) == .allow and
                authorization.prepared != null and
                !fileMutationTargetsContainConfiguredAsk(authorization.policy_targets))
            {
                break :blk .{ .resolved = try exactOnceFileMutationOutcome(arena, call.name, authorization) };
            }
            if (permission_mode == .auto and
                try fileMutationAuthorizationMayBypassAutoReview(arena, input, authorization))
            {
                break :blk .{ .resolved = try exactOnceFileMutationOutcome(arena, call.name, authorization) };
            }
            const reviewable = if (permission_mode == .auto) reviewableFileMutation(authorization) else null;
            if (reviewable != null) {
                const targets = try fileMutationPermissionTargets(
                    arena,
                    authorization.policy_targets,
                );
                const reviewed = try automaticReviewOutcome(
                    input,
                    arena,
                    call,
                    targets,
                    false,
                    reviewable,
                    null,
                );
                if (reviewed.decision != .permission_required) {
                    if (unavailableReviewAsks(input, reviewed)) break :blk .{ .prompt = .{
                        .authorization = authorization,
                        .unavailable_review = reviewed,
                    } };
                    break :blk .{ .resolved = reviewed };
                }
                // Model ask carries auto_review_result. Without a prompter, keep
                // that reviewed outcome instead of dropping the rationale on the
                // prompt unavailable path. Bare reviewer-unavailable still falls
                // through so site requirement tags are preserved.
                if (input.permission_prompter == null and reviewed.auto_review_result != null) {
                    break :blk .{ .resolved = reviewed };
                }
            }
            break :blk .{ .prompt = .{
                .authorization = authorization,
            } };
        },
    };
}

/// `call` with the names and identity of the MCP tool it runs, or a toolbox
/// open opens, from the catalog (`tool_mcp_runtime.lookupPermission`), never
/// from its alias alone. This is the one place admission learns an MCP
/// tool's names: the rules, the session grants, the saved session rules, and
/// the safety review's targets all read them from here. A tool the catalog
/// does not know keeps only its alias (`tool_mcp_runtime.fallbackPermission`).
/// A call that has them already, and a call of no MCP tool, stays as it is.
/// Lives in `arena`.
fn withMcpPermission(input: Input, arena: Allocator, call: ToolCall) tool_mcp_runtime.LookupError!ToolCall {
    if (call.mcp_permission != null) return call;
    const alias = (try mcpAliasOfCall(input, arena, call)) orelse return call;
    var resolved = call;
    resolved.mcp_permission = switch (try tool_mcp_runtime.lookupPermission(input.mcp_runtime, arena, alias, input.permission_rules)) {
        .found => |permission| permission,
        .missing, .no_catalog => try tool_mcp_runtime.fallbackPermission(arena, alias, call.mcp_tool),
    };
    return resolved;
}

/// The names of the MCP tool `call` runs, directly or through a toolbox run
/// (`withMcpPermission`), for the hooks that match it. Null for any other
/// call, and for a toolbox open, which the hooks match as `toolbox`.
pub fn mcpPermissionForCall(input: Input, arena: Allocator, call: ToolCall) tool_mcp_runtime.LookupError!?types.McpPermission {
    if (call.toolbox_lookup != null) return null;
    return (try withMcpPermission(input, arena, call)).mcp_permission;
}

/// The alias of the MCP tool `call` runs or opens; null for any other call,
/// such as an open of a server.
fn mcpAliasOfCall(input: Input, arena: Allocator, call: ToolCall) tool_mcp_runtime.LookupError!?[]const u8 {
    if (call.toolbox_lookup) |lookup| {
        if (!std.mem.eql(u8, lookup.permission, "mcp_select_tool")) return null;
        if (!types.isMcpToolName(lookup.target)) return null;
        // Arguments fx can't read still open a tool, so the open is judged as one.
        const args = tool_args.parseToolArgsObject(arena, call.arguments_json) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return lookup.target,
        };
        const kind = tool_args.optionalStringArg(args, "kind") orelse return lookup.target;
        return if (std.mem.eql(u8, kind, "mcp_server")) null else lookup.target;
    }
    if (try isAvailableDynamicTool(input, call.name)) return call.name;
    return null;
}

/// The alias of the MCP tool `call` runs or opens, whose names are `permission`.
fn mcpCallAlias(call: ToolCall, permission: types.McpPermission) []const u8 {
    if (permission.alias.len > 0) return permission.alias;
    if (call.toolbox_lookup) |lookup| return lookup.target;
    return call.name;
}

const RevalidatedApproval = struct {
    exact_grants: []const PermissionGrant,
    human_approval: command_admission.HumanApprovalProvenance,
    authority: command_admission.ToolExecutionAuthority,
};

pub fn requestPermissionOutcome(
    input: Input,
    arena: Allocator,
    raw_call: ToolCall,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
) !command_admission.PermissionOutcome {
    return requestPermissionOutcomeWithPrior(input, arena, raw_call, permission_mode, local_grants, null);
}

fn requestPermissionOutcomeWithPrior(
    input: Input,
    arena: Allocator,
    raw_call: ToolCall,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
    prior: ?RevalidatedApproval,
) !command_admission.PermissionOutcome {
    var call = raw_call;
    const is_advertised_dynamic = call.toolbox_lookup == null and
        !toolHasPermissionContract(input, call.name) and
        tool_mcp_runtime.isAdvertisedDynamicToolName(input.advertised_dynamic_tool_names, call.name);
    var dynamic_availability: ?tool_mcp_runtime.ToolAvailability = if (is_advertised_dynamic)
        try dynamicToolAvailability(input, call.name)
    else
        null;
    var lookup_why: ?[]const u8 = null;
    if (is_advertised_dynamic) {
        const empty_identity = if (call.mcp_permission) |permission| permission.identity.len == 0 else false;
        // Re-resolve when a hook fallback left an empty identity so canonical deny rules cannot be skipped once available.
        const needs_lookup = call.mcp_permission == null or (input.mcp_runtime.permission != null and empty_identity);
        if (dynamic_availability.? == .available and needs_lookup) {
            switch (try tool_mcp_runtime.lookupPermission(input.mcp_runtime, arena, call.name, input.permission_rules)) {
                .found => |permission| call.mcp_permission = permission,
                .missing => |why| {
                    call.mcp_permission = null;
                    lookup_why = why;
                    dynamic_availability = .unavailable;
                },
                .no_catalog => if (input.mcp_runtime.permission != null) {
                    call.mcp_permission = null;
                    dynamic_availability = .unavailable;
                } else if (call.mcp_permission == null) {
                    call.mcp_permission = try tool_mcp_runtime.fallbackPermission(arena, call.name, call.mcp_tool);
                },
            }
        } else if (dynamic_availability.? != .available and empty_identity) {
            call.mcp_permission = null;
        }
    } else if (call.mcp_permission == null) if (try mcpAliasOfCall(input, arena, call)) |alias| {
        call.mcp_permission = switch (try tool_mcp_runtime.lookupPermission(input.mcp_runtime, arena, alias, input.permission_rules)) {
            .found => |permission| permission,
            .missing => |why| missing: {
                // An open of a tool no list has is never decided under its
                // alias: fx refuses it, and the model searches again. Full
                // access applies no rule, so the open goes on and says why.
                if (call.toolbox_lookup != null and permission_mode != .yolo) return .{
                    .tool_failure = why orelse try fmt_rt.allocPrint(arena, "Nothing named {s} is in the toolbox menu. Use toolbox search to find it.", .{alias}),
                };
                break :missing try tool_mcp_runtime.fallbackPermission(arena, alias, call.mcp_tool);
            },
            .no_catalog => try tool_mcp_runtime.fallbackPermission(arena, alias, call.mcp_tool),
        };
    };
    var outcome = try requestPermissionOutcomeWithName(input, arena, call, permission_mode, local_grants, prior, dynamic_availability, lookup_why);
    outcome.mcp_permission = call.mcp_permission;
    return outcome;
}

fn unavailableMcpToolOutcome(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    availability: tool_mcp_runtime.ToolAvailability,
    lookup_why: ?[]const u8,
) tool_mcp_runtime.LookupError!command_admission.PermissionOutcome {
    var why = lookup_why;
    if (why == null and availability == .unavailable and input.mcp_runtime.context != null and input.mcp_runtime.permission != null) {
        why = switch (try tool_mcp_runtime.lookupPermission(input.mcp_runtime, arena, call.name, input.permission_rules)) {
            .missing => |reason| reason,
            .found, .no_catalog => null,
        };
    }
    if (why) |reason| return .{ .tool_failure = reason };
    const texts = try tool_mcp_runtime.unavailableOutputTexts(arena, call.name, call.mcp_tool);
    return .{ .tool_failure = texts.model, .display_output = texts.display };
}

fn requestPermissionOutcomeWithName(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
    prior: ?RevalidatedApproval,
    dynamic_availability: ?tool_mcp_runtime.ToolAvailability,
    lookup_why: ?[]const u8,
) !command_admission.PermissionOutcome {
    if (input.session_permission_state == null) {
        if (input.session_permission_state_provider) |provider| {
            var snapshot = try provider.snapshot(arena);
            defer snapshot.deinit(arena);
            var resolved = input;
            resolved.session_permission_state = &snapshot;
            resolved.session_permission_state_provider = null;
            return requestPermissionOutcomeResolved(
                resolved,
                arena,
                call,
                permission_mode,
                local_grants,
                prior,
                dynamic_availability,
                lookup_why,
            );
        }
    }
    return requestPermissionOutcomeResolved(
        input,
        arena,
        call,
        permission_mode,
        local_grants,
        prior,
        dynamic_availability,
        lookup_why,
    );
}

const instruction_read_call_id = permissions.instruction_read_call_id;

/// Whether the permission policy allows a `read_file` of `path` with no
/// prompt, no review, and no hook: fx reads an `AGENTS.md` outside the
/// workspace for the model only then, so a read the person denied or wants
/// to be asked about never reaches the model as rules.
pub fn instructionReadAllowed(
    input: Input,
    arena: Allocator,
    path: []const u8,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
) !bool {
    // Without fx's own read in the tool set, admission has no read contract to
    // judge, and its unregistered-tool answer would approve the read.
    const read_tool = registeredTool(input, "read_file") orelse return false;
    if (read_tool.executor_kind != .read_file) return false;
    var unattended = input;
    unattended.permission_prompter = null;
    unattended.permission_review_turn = null;
    unattended.auto_classifier = .disabled();
    unattended.judge_missing_path = true;
    const call = try instructionReadCall(arena, path);
    const outcome = try requestPermissionOutcome(unattended, arena, call, permission_mode, local_grants);
    return !outcome.decision.isDenied() and outcome.tool_failure == null;
}

/// The `read_file` call that `instructionReadAllowed` judges, for a host that
/// must resolve its live authority first. Allocates its arguments in `arena`.
pub fn instructionReadCall(arena: Allocator, path: []const u8) !ToolCall {
    return .{
        .id = instruction_read_call_id,
        .name = "read_file",
        .arguments_json = try std.json.Stringify.valueAlloc(arena, .{ .path = path }, .{}),
    };
}

/// Optional placement expectation for a command monitor readmission check.
pub const ExpectedPlacement = struct {
    placement: command_environment.Placement,
    profile: ?[]const u8 = null,
};

/// Borrowed inputs for noninteractive monitor start readmission. By type, this
/// carries no transient grants, no prompter, no auto-review classifier, and no
/// turn/hook override, so callers cannot accidentally supply them.
const MonitorReadmissionInput = struct {
    workspace_root: []const u8,
    access_scope: ?workspace_access.AccessScope = null,
    permission_mode: PermissionMode,
    permission_rules: types.PermissionRuleSet = .{},
    session_permission_state: ?*const session_permission_state.State = null,
    tool_registry: tool_dispatch.Registry,
    worker: *WorkerRuntime,
    sandbox_policy: ?*const sandbox_policy.Policy = null,
    host_sandbox_default: HostSandboxDefault = .none,
    /// Optional placement expected for a command monitor. When set, admission
    /// holds if the current sandbox policy places the command elsewhere.
    expected_placement: ?ExpectedPlacement = null,
};

/// Fail-closed hold returned when monitor readmission cannot restart a saved
/// monitor (unsupported context, changed placement, or active hooks).
pub fn monitorReadmissionHold() command_admission.PermissionOutcome {
    return .{
        .decision = .permission_required,
        .denial_reason = .permission_required,
        .requirement = .approval_required,
    };
}

/// Rechecks a saved monitor's start `call` against current deny rules and
/// placement, without opening a prompt, calling an auto-review model, invoking
/// an agent, or accepting transient or disk-carried grants. Returns a fresh
/// `PermissionOutcome` allocated in `arena` whose authority names exactly
/// `call`.
pub fn monitorStartReadmissionOutcome(
    input: MonitorReadmissionInput,
    arena: Allocator,
    call: ToolCall,
) !command_admission.PermissionOutcome {
    if (!builtin_tools_built) return monitorReadmissionHold();
    if (input.workspace_root.len == 0) return monitorReadmissionHold();
    if (input.host_sandbox_default != .none) return monitorReadmissionHold();
    if (!std.mem.eql(u8, call.name, "monitor")) return monitorReadmissionHold();
    if (call.toolbox_lookup != null or
        call.mcp_permission != null or
        call.mcp_tool != null or
        call.carried_by != null) return monitorReadmissionHold();

    // Without fx's own monitor tool in the registry, admission has no monitor
    // contract to judge, and its unregistered-tool answer would approve it.
    const monitor_tool = input.tool_registry.lookup("monitor") orelse return monitorReadmissionHold();
    if (monitor_tool.executor_kind != .terminal or
        !monitor_tool.requires_approval or
        monitor_tool.runtime_provider != .run_command) return monitorReadmissionHold();
    const captured_action = monitor_tool.captured_command_action orelse return monitorReadmissionHold();
    if (!std.mem.eql(u8, captured_action, "start")) return monitorReadmissionHold();

    const args = tool_args.parseToolArgsObject(arena, call.arguments_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return monitorReadmissionHold(),
    };
    const action = tool_args.optionalStringArg(args, "action") orelse return monitorReadmissionHold();
    if (!std.mem.eql(u8, action, "start")) return monitorReadmissionHold();

    const decode_ctx = tool_dispatch.DispatchContext{
        .allocator = arena,
        .scratch_allocator = arena,
        .workspace_root = input.workspace_root,
        .access_scope = input.access_scope,
        .sandbox_policy = input.sandbox_policy,
    };
    const decoded = monitor_tool.decode(decode_ctx, call.arguments_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return monitorReadmissionHold(),
    };
    switch (decoded) {
        .failure => |reason| return .{ .tool_failure = reason },
        .input => |tool_input| {
            defer tool_input.deinit(arena);
            if (monitor_tool.validate) |validate| {
                const invalid = validate(decode_ctx, tool_input) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return monitorReadmissionHold(),
                };
                if (invalid) |reason| return .{ .tool_failure = reason };
            }
        },
    }

    const unattended: Input = .{
        .workspace_root = input.workspace_root,
        .access_scope = input.access_scope,
        .permission_review_turn = null,
        .permission_grants = &.{},
        .permission_rules = input.permission_rules,
        .session_permission_state = input.session_permission_state,
        .session_permission_state_provider = null,
        .tool_registry = input.tool_registry,
        .worker = input.worker,
        .mcp_review_schema_json = null,
        .permission_prompter = null,
        .advertised_dynamic_tool_names = &.{},
        .mcp_runtime = .{},
        .auto_classifier = .disabled(),
        .terminal_review_context = null,
        .review_result_store = null,
        .host_sandbox_default = .none,
        .sandbox_policy = input.sandbox_policy,
        .judge_missing_path = false,
    };
    // Ask mode stands in for auto mode here: both apply every deny rule, and
    // ask mode never calls the reviewer.
    const mode: PermissionMode = if (input.permission_mode == .yolo) .yolo else .ask;
    var outcome = try requestPermissionOutcome(unattended, arena, call, mode, &.{});
    if (outcome.decision == .policy_denied or outcome.tool_failure != null) return outcome;
    // RULES S1: the approved action is the monitor, which runs until it ends. A
    // reopen or Resume of the exact saved definition, in the same session,
    // workspace and placement, is not a new action, so the approval its start
    // got covers it. Only a deny rule or a changed placement holds it.
    if (outcome.decision.isDenied()) {
        outcome = try permissionOutcomeForDecision(unattended, arena, call, .once, .monitor_start);
    }
    if (outcome.human_approval.kind != .none) return monitorReadmissionHold();

    const command_call = try isRunCommandCall(unattended, arena, call);
    if (command_call) {
        const cmd_auth = switch (outcome.execution_authority orelse return monitorReadmissionHold()) {
            .run_command => |value| value,
            .ordinary, .file_mutation, .vision_paths => return monitorReadmissionHold(),
        };
        const fp = commandAuthorityFingerprint(cmd_auth);
        if (fp.monitor_kind == .none) return monitorReadmissionHold();
        if (input.expected_placement) |expected| {
            if (!command_admission.keepsPlacement(fp, expected.placement, expected.profile)) {
                return monitorReadmissionHold();
            }
        }
        if (fp.placement == .remote) {
            const command_ctx = (try runCommandContextOrNull(unattended, arena, call)) orelse return monitorReadmissionHold();
            if (launchlessRemote(command_ctx)) return monitorReadmissionHold();
        }
    } else {
        switch (outcome.execution_authority orelse return monitorReadmissionHold()) {
            .ordinary => {},
            .run_command, .file_mutation, .vision_paths => return monitorReadmissionHold(),
        }
    }
    return outcome;
}

/// The PreToolUse hook's answer for this call; `none` when no hook answered.
fn hookPermissionOf(input: Input) permission_auto_classifier.HookPermission {
    if (comptime host_target.is_wasm) return .none;
    return if (input.permission_review_turn) |turn| turn.hook_permission else .none;
}

/// The user's PermissionRequest hooks' answer for this prompt, or null to ask the person.
fn permissionRequestVerdictOf(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    label: []const u8,
) ?permission_auto_classifier.PermissionRequestVerdict {
    if (comptime host_target.is_wasm) return null;
    const turn = input.permission_review_turn orelse return null;
    const hook = turn.permission_request_hook orelse return null;
    return hook.run(hook.context, arena, call, label);
}

/// The refusal for an error from reading a call's arguments or targets, with
/// one trace line, or null when the shared failure text does not cover the
/// error, such as running out of memory, so the caller returns it.
fn permissionTargetRefusal(arena: Allocator, call: ToolCall, err: anyerror) !?command_admission.PermissionOutcome {
    const failure = (try permissionTargetResolutionFailureMessageTexts(arena, call, err)) orelse return null;
    debug_trace.logf("permission", "event=permission_target_refused tool_name={s} err={t}", .{ call.name, err });
    return .{ .tool_failure = failure.model, .display_output = failure.display };
}

fn permissionTargetRefusalForAdmission(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
    err: anyerror,
) !?command_admission.PermissionOutcome {
    if (err == error.FileNotFound) {
        if (try readFileMissingPathRefusal(input, arena, call, permission_mode, local_grants)) |outcome| {
            return outcome;
        }
    }
    return permissionTargetRefusal(arena, call, err);
}

fn readFileMissingPathRefusal(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
) !?command_admission.PermissionOutcome {
    if (comptime !builtin_tools_built or host_target.is_wasm) return null;
    if (input.judge_missing_path or !input.may_suggest_siblings) return null;
    if (call.mcp_permission != null or call.toolbox_lookup != null) return null;
    if (!std.mem.eql(u8, call.name, "read_file")) return null;
    if (hookPermissionOf(input) == .ask) return null;
    // The hook answer for the missing path covers neither the directory nor its other files.
    if (input.permission_review_turn) |turn| {
        if (turn.permission_request_hook) |hook| {
            const checks = hook.checks_tool orelse return null;
            if (checks(hook.context, "glob_files") or checks(hook.context, "read_file")) return null;
        }
    }

    const tool = registeredTool(input, call.name) orelse return null;
    if (tool.executor_kind != .read_file or tool.permission_target_kind != .path_existing) return null;

    const path_arg = (try readFilePathArgForSuggestion(arena, call)) orelse return null;
    const saved_deny: ?read_file_suggestions.SavedDenyChecker = if (input.session_permission_state) |state|
        .{ .state = state, .denies_target_fn = savedStructuredToolDeniesTarget }
    else
        null;
    const suggestions = try read_file_suggestions.suggestPermittedSiblings(.{
        .workspace_root = input.workspace_root,
        .permission_rules = input.permission_rules,
        .permission_mode = permission_mode,
        .local_grants = local_grants,
        .saved_deny = saved_deny,
        .tool_registry = input.tool_registry,
    }, arena, path_arg);
    if (suggestions.len == 0) return null;

    const failure = try model_context_encoding.formatModelAndDisplay(
        arena,
        "Path not found: {f}. Similar files in that directory: {f}",
        .{ model_context_encoding.scalar(path_arg), model_context_encoding.scalarList(suggestions, 0) },
    );
    debug_trace.logf("permission", "event=permission_target_refused tool_name={s} err=FileNotFound suggestions={d}", .{ call.name, suggestions.len });
    return .{ .tool_failure = failure.model, .display_output = failure.display };
}

fn readFilePathArgForSuggestion(arena: Allocator, call: ToolCall) Allocator.Error!?[]const u8 {
    const args = tool_args.parseToolArgsObject(arena, call.arguments_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const path = tool_args.requiredStringArg(args, "path") catch return null;
    return if (path.len > 0) path else null;
}

fn requestPermissionOutcomeResolved(input: Input, arena: Allocator, call: ToolCall, permission_mode: PermissionMode, local_grants: []const PermissionGrant, prior: ?RevalidatedApproval, dynamic_availability: ?tool_mcp_runtime.ToolAvailability, lookup_why: ?[]const u8) !command_admission.PermissionOutcome {
    var expected_read_identity: ?*const file_mutation_contract.FileIdentity = null;
    var outcome = try requestPermissionOutcomeResolvedInner(input, arena, call, permission_mode, local_grants, prior, dynamic_availability, lookup_why, &expected_read_identity);
    if (!outcome.decision.isDenied() and outcome.tool_failure == null) outcome.expected_read_identity = expected_read_identity;
    return outcome;
}

noinline fn requestPermissionOutcomeResolvedInner(input: Input, arena: Allocator, call: ToolCall, permission_mode: PermissionMode, local_grants: []const PermissionGrant, prior: ?RevalidatedApproval, dynamic_availability: ?tool_mcp_runtime.ToolAvailability, lookup_why: ?[]const u8, expected_read_identity_out: *?*const file_mutation_contract.FileIdentity) !command_admission.PermissionOutcome {
    // An MCP tool's two names, which its rules match (`permissions.mcpRuleDecision`).
    const mcp_names: ?permissions.McpNames = if (call.mcp_permission) |permission| permissions.McpNames.of(permission, mcpCallAlias(call, permission)) else null;
    if (file_mutation_contract.isToolName(call.name) and
        // A host tool that reuses a reserved name executes through the host
        // executor, not the builtin file mutation, so it follows the ordinary
        // registered-tool permission path. A missing registry entry keeps the
        // contract's own failure handling.
        (input.tool_registry.lookup(call.name) == null or
            input.tool_registry.lookup(call.name).?.executor_kind != .host))
    {
        // libfx builds leave fx's file edits out, so the call fails as an unregistered one does.
        if (!builtin_tools_built) return .{ .tool_failure = "file mutation tool is not registered" };
        const prior_file_auth: ?file_mutation_contract.FileExecutionAuthorization = if (prior) |approved|
            if (approved.human_approval.kind != .none) switch (approved.authority) {
                .file_mutation => |auth| auth,
                else => null,
            } else null
        else
            null;
        return requestFileMutationPermissionOutcome(
            input,
            arena,
            call,
            permission_mode,
            local_grants,
            prior_file_auth,
        );
    }
    const is_mcp_tool = if (dynamic_availability) |avail| avail == .available else false;
    const command_call = if (builtin_tools_built)
        isRunCommandCall(input, arena, call) catch |err|
            return (try permissionTargetRefusal(arena, call, err)) orelse return err
    else
        false;
    // A refusal comes before any permission step, so nothing is asked and nothing runs.
    if (command_call) {
        const refusal = commandCallRefusal(input, arena, call) catch |err|
            return (try permissionTargetRefusal(arena, call, err)) orelse return err;
        if (refusal) |texts| return .{ .tool_failure = texts.model, .display_output = texts.display };
    }
    // A rule that takes the tool away from the tools fx sends refuses its
    // call too, by name or through toolbox: a shell or monitor call is
    // otherwise judged only as `bash` or `terminal`, which a rule keyed
    // `shell` never names.
    // An MCP tool's call is hidden by either of its names; a toolbox open of
    // one is decided below as `mcp_select_tool` with them.
    const hidden = if (call.toolbox_lookup == null) hidden_check: {
        if (mcp_names) |names| break :hidden_check permissions.mcpRulesHide(input.permission_rules, names);
        if (dynamic_availability != null) if (call.mcp_tool) |named| {
            const fallback = try tool_mcp_runtime.fallbackPermission(arena, call.name, named);
            break :hidden_check permissions.mcpRulesHide(input.permission_rules, permissions.McpNames.of(fallback, call.name));
        };
        break :hidden_check permissions.rulesHideTool(input.permission_rules, call.name);
    } else permissions.rulesHideTool(input.permission_rules, call.name);
    if (permission_mode != .yolo and hidden) {
        return .{ .decision = .policy_denied };
    }
    if (dynamic_availability) |avail| if (avail != .available) {
        return unavailableMcpToolOutcome(input, arena, call, avail, lookup_why);
    };
    if (!toolHasPermissionContract(input, call.name) and
        !is_mcp_tool and
        !command_call)
    {
        return ordinaryPermissionOutcome(.once);
    }
    const permission_name = try permissionNameForCall(input, arena, call);
    const grant_tool_name = try sessionGrantToolNameForCall(input.tool_registry, arena, call);
    const target_kind = try permissionTargetKindForCall(input, arena, call);
    var targets = permissionTargetsForCall(input, arena, call) catch |err|
        return (try permissionTargetRefusalForAdmission(input, arena, call, permission_mode, local_grants, err)) orelse return err;
    defer targets.deinit(arena);
    const id_res = if (builtin_tools_built and !builtin.target.cpu.arch.isWasm() and target_kind == .path_existing and targets.items.len > 0) blk: {
        const reg = input.tool_registry.lookup(call.name) orelse break :blk null;
        if (reg.executor_kind != .read_file) break :blk null;
        break :blk pathing.pathIdentityNoFollow(targets.items[0].path) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.SymLinkLoop => if (!input.judge_missing_path) return .{ .tool_failure = types.target_changed_tool_result_output } else null,
            else => null,
        };
    } else null;
    if (id_res) |val| {
        const slot = try arena.create(file_mutation_contract.FileIdentity);
        slot.* = val;
        expected_read_identity_out.* = slot;
    }
    const vision_path_authority = visionPathExecutionAuthority(
        arena,
        call,
        targets.items,
    ) catch |err| switch (err) {
        error.InvalidToolArguments => return .{
            .tool_failure = "Vision paths must reference regular files.",
        },
        else => return err,
    };
    const policy_targets = if (vision_path_authority) |authority|
        try visionPathPermissionTargets(arena, authority)
    else
        targets.items;
    const vision_path_label = if (vision_path_authority) |authority|
        try formatVisionPathPermissionLabel(arena, authority)
    else
        null;
    // A PreToolUse hook's answer for this call; `none` when no hook answered.
    const hook_permission = hookPermissionOf(input);
    const host_tool_asks = (comptime builtin.is_test or build_options.libfx_kernel) and
        input.ask_host_tools and
        isHostTool(input, call.name);
    // Full access approves without asking, unless a hook or host tool asks for a person.
    if (permission_mode == .yolo and hook_permission != .ask and !host_tool_asks) {
        return bindVisionPathExecutionAuthority(try permissionOutcomeForDecision(
            input,
            arena,
            call,
            .once,
            .yolo,
        ), vision_path_authority);
    }
    // Detect startup-file edits before matching remembered shell approvals,
    // so a refresh asks again instead of reusing an approval from before it.
    const shell_grant_call = builtin_tools_built and std.mem.eql(u8, permissions.permissionNameForTool(permission_name), "bash");
    if (shell_grant_call) shell_snapshot.processOwner().checkStartupFiles();
    const is_reload = shell_grant_call and try shellCallRequestsReload(arena, call);
    // A reload changes what the command means, so earlier approvals do not
    // cover it.
    const grants_apply = !is_reload;
    const prior_exact_grants: []const PermissionGrant = if (prior) |approved| blk: {
        if (approved.human_approval.kind == .none) break :blk &.{};
        const command_matches = switch (approved.authority) {
            .run_command => |expected| if (builtin_tools_built and command_call) cmd: {
                const current = (try runCommandContextOrNull(input, arena, call)) orelse break :cmd false;
                break :cmd commandAuthorityFingerprint(expected).eql(.init(current));
            } else false,
            .file_mutation => false,
            .ordinary => !command_call,
            .vision_paths => true,
        };
        break :blk if (command_matches) approved.exact_grants else &.{};
    } else &.{};
    var configured_ask = false;
    var all_targets_authorized_by_rule = true;
    var used_session_grant = false;
    var grant_epoch: ?u64 = null;
    // An MCP tool's grant names its exact identity.
    const mcp_grant_target: ?[]const u8 = if (call.mcp_permission) |permission| permissions.mcpGrantTarget(permission, mcp_names.?.alias) else null;
    const exact_epoch: ?u64 = if (prior_exact_grants.len == 0)
        null
    else if (mcp_grant_target) |target|
        if (permissions.mcpGrantMatch(prior_exact_grants, permission_name, target)) |grant| grant.shell_epoch else null
    else if (policy_targets.len > 0)
        sessionGrantsAllowAll(prior_exact_grants, grant_tool_name, policy_targets)
    else
        null;
    const exact_all_matched = exact_epoch != null;
    if (mcp_names) |names| {
        const select: ?[]const u8 = if (call.toolbox_lookup != null) "mcp_select_tool" else null;
        switch (permissions.mcpRuleDecision(input.permission_rules, select, names)) {
            .deny => return .{ .decision = .policy_denied },
            .allow => {},
            .ask => {
                const exact_target_matched = prior_exact_grants.len > 0 and
                    permissions.mcpGrantMatch(prior_exact_grants, permission_name, mcp_grant_target.?) != null;
                if ((grants_apply and permissions.mcpGrantMatch(local_grants, permission_name, mcp_grant_target.?) != null) or exact_target_matched) {
                    used_session_grant = true;
                } else configured_ask = true;
            },
            .none => all_targets_authorized_by_rule = false,
        }
    } else for (policy_targets) |target| {
        switch (try permissions.ruleDecisionFor(arena, input.permission_rules, input.workspace_root, permission_name, target.path, target_kind)) {
            .deny => return .{ .decision = .policy_denied },
            .allow => {},
            .ask => {
                if (grants_apply) {
                    if (permissions.sessionGrantMatch(local_grants, grant_tool_name, target.path)) |match| {
                        used_session_grant = true;
                        if (shell_grant_call) grant_epoch = match.shell_epoch;
                        continue;
                    }
                }
                const exact_target_match = if (prior_exact_grants.len > 0)
                    permissions.sessionGrantMatch(prior_exact_grants, grant_tool_name, target.path)
                else
                    null;
                if (exact_target_match) |match| {
                    used_session_grant = true;
                    if (shell_grant_call and !is_reload) grant_epoch = match.shell_epoch;
                    continue;
                }
                configured_ask = true;
            },
            .none => all_targets_authorized_by_rule = false,
        }
    }

    if (input.session_permission_state) |state| {
        // Deny wins before any allow: for a monitor
        // command, check the plain-run ("foreground") key first so a saved
        // deny on the underlying shell command overrides an earlier saved
        // allow on the monitor key. A plain-run allow never approves a monitor.
        if (command_call) {
            const cmd_ctx = runCommandContext(input, arena, call) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
            if (cmd_ctx) |resolved_cmd| {
                if (try savedRunDeny(arena, state.*, resolved_cmd)) {
                    return .{
                        .decision = .policy_denied,
                        .denial_reason = .policy_denied,
                    };
                }
            }
        }
        // A call with no key goes on without its saved rule, so a key lost to
        // out of memory, which a failed write into memory also is, would skip a saved deny.
        const saved: ?session_permission_state.StateDecision = if (mcp_names) |names| switch (try mcpSavedDecision(arena, call, state.*, names)) {
            .allow => .allow,
            .deny => .deny,
            .unresolved => null,
            // A saved allow that names this tool only by a name another tool
            // could have asks, as such an allow rule does.
            .ask => ask: {
                if (!exact_all_matched) configured_ask = true;
                break :ask null;
            },
        } else saved: {
            const key = permissionStateKeyForCall(input, arena, call) catch |err| switch (err) {
                error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
                else => null,
            };
            break :saved if (key) |resolved_key| session_permission_state.decide(state.*, resolved_key) else null;
        };
        if (saved) |decided| switch (decided) {
            .deny => return .{
                .decision = .policy_denied,
                .denial_reason = .policy_denied,
            },
            .allow => {
                // A hook or host tool that asks for a person overrides a saved approval,
                // and a reload reads startup files the approval did not see,
                // as for a grant (`grants_apply`).
                if (hook_permission != .ask and !host_tool_asks and grants_apply) return bindVisionPathExecutionAuthority(
                    try permissionOutcomeForDecision(
                        input,
                        arena,
                        call,
                        .once,
                        .session_state,
                    ),
                    vision_path_authority,
                );
            },
            .unresolved => {},
        };
    }

    // A hook or host tool that asks for a person prompts the way a configured ask does.
    if ((host_tool_asks or hook_permission == .ask) and !exact_all_matched) configured_ask = true;

    if (configured_ask) {
        if (input.permission_prompter == null) return .{
            .decision = noninteractivePermissionRequired(call, "configured_rule_ask"),
            .denial_reason = .permission_required,
            .requirement = .configured_rule,
        };
        return bindVisionPathExecutionAuthority(
            try promptPermissionOutcome(
                input,
                arena,
                call,
                null,
                vision_path_label,
                .configured_rule,
                null,
            ),
            vision_path_authority,
        );
    }

    if (all_targets_authorized_by_rule) {
        return bindVisionPathExecutionAuthority(withShellGrantEpoch(try permissionOutcomeForDecision(
            input,
            arena,
            call,
            .once,
            if (used_session_grant) .session_grant else .configured_rule,
        ), grant_epoch), vision_path_authority);
    }
    const all_allowed_epoch: ?u64 = if (!grants_apply)
        null
    else if (mcp_grant_target) |target|
        if (permissions.mcpGrantMatch(local_grants, permission_name, target)) |grant| grant.shell_epoch else null
    else
        sessionGrantsAllowAll(local_grants, grant_tool_name, policy_targets);
    if (all_allowed_epoch) |allowed_epoch| {
        if (shell_grant_call and policy_targets.len > 0) {
            grant_epoch = allowed_epoch;
        }
        return bindVisionPathExecutionAuthority(
            withShellGrantEpoch(
                try permissionOutcomeForDecision(input, arena, call, .once, .session_grant),
                grant_epoch,
            ),
            vision_path_authority,
        );
    }
    if (exact_all_matched) {
        return bindVisionPathExecutionAuthority(
            withShellGrantEpoch(
                try permissionOutcomeForDecision(input, arena, call, .once, .session_grant),
                if (is_reload) null else exact_epoch,
            ),
            vision_path_authority,
        );
    }
    if (builtin_tools_built and input.host_sandbox_default == .allow_sandboxed and
        try isRunCommandCall(input, arena, call))
    {
        return shellPermissionOutcome(
            try runCommandContext(input, arena, call),
            .once,
            .js_host,
        );
    }
    // A hook approval replaces the reviewer and the prompt; rules and grants above keep their own label.
    if (hook_permission == .allow and !configured_ask) {
        return bindVisionPathExecutionAuthority(
            try permissionOutcomeForDecision(input, arena, call, .once, .hook),
            vision_path_authority,
        );
    }
    const resolution = try resolveOrdinaryPermissionOutcome(
        input,
        arena,
        call,
        policy_targets,
        is_mcp_tool,
        permission_mode,
    );
    if (resolution.decision != .permission_required) {
        if (unavailableReviewAsks(input, resolution)) return bindVisionPathExecutionAuthority(
            try promptUnavailableReview(input, arena, call, resolution, vision_path_label),
            vision_path_authority,
        );
        return bindVisionPathExecutionAuthority(resolution, vision_path_authority);
    }
    const unavailable_requirement: command_admission.PermissionRequirement = .approval_required;
    if (input.permission_prompter == null) {
        _ = noninteractivePermissionRequired(
            call,
            if (builtin_tools_built and try isRunCommandCall(input, arena, call))
                "command_requires_approval"
            else
                "tool_requires_approval",
        );
        var blocked = resolution;
        blocked.denial_reason = .permission_required;
        blocked.requirement = unavailable_requirement;
        return bindVisionPathExecutionAuthority(blocked, vision_path_authority);
    }
    var asked = try promptPermissionOutcome(
        input,
        arena,
        call,
        resolution.auto_review_result,
        vision_path_label,
        unavailable_requirement,
        resolution.warning,
    );
    if (asked.warning == null) asked.warning = resolution.warning;
    return bindVisionPathExecutionAuthority(asked, vision_path_authority);
}

pub fn appendGrants(
    arena: Allocator,
    base: []const PermissionGrant,
    extra: []const PermissionGrant,
) ![]const PermissionGrant {
    if (extra.len == 0) return base;
    const grants = try arena.alloc(PermissionGrant, base.len + extra.len);
    @memcpy(grants[0..base.len], base);
    @memcpy(grants[base.len..], extra);
    return grants;
}

pub fn exactTargetReadGrants(
    arena: Allocator,
    policy_targets: file_mutation_contract.PolicyEvaluatedFileTargets,
    shell_epoch: u64,
) ![]const PermissionGrant {
    var grants: std.ArrayList(PermissionGrant) = .empty;
    for (policy_targets.items) |item| {
        if (item.kind != .target) continue;
        try grants.append(arena, .{
            .shell_epoch = shell_epoch,
            .tool_name = try arena.dupe(u8, "read"),
            .target_path = try arena.dupe(
                u8,
                policy_targets.permissionPath(item),
            ),
        });
    }
    return grants.toOwnedSlice(arena);
}

fn exactFileMutationGrants(
    arena: Allocator,
    tool_name: []const u8,
    policy_targets: file_mutation_contract.PolicyEvaluatedFileTargets,
    offer: ?file_mutation_contract.FileGrantOffer,
    read_disclosure_only: bool,
    shell_epoch: u64,
) ![]const PermissionGrant {
    if (read_disclosure_only) {
        return exactTargetReadGrants(arena, policy_targets, shell_epoch);
    }
    var grants: std.ArrayList(PermissionGrant) = .empty;
    const offer_grants = if (offer) |value| value.grants else &.{};
    if (offer_grants.len == 0) {
        const permission_name = permissions.permissionNameForTool(tool_name);
        for (policy_targets.items) |item| {
            try grants.append(arena, .{
                .shell_epoch = shell_epoch,
                .tool_name = try arena.dupe(u8, permission_name),
                .target_path = try arena.dupe(
                    u8,
                    policy_targets.permissionPath(item),
                ),
            });
        }
        return grants.toOwnedSlice(arena);
    }
    for (offer_grants, 0..) |offer_grant, idx| {
        const seen = for (offer_grants[0..idx]) |prev| {
            if (std.mem.eql(u8, prev.tool_name, offer_grant.tool_name)) break true;
        } else false;
        if (seen) continue;
        for (policy_targets.items) |item| {
            try grants.append(arena, .{
                .shell_epoch = shell_epoch,
                .tool_name = try arena.dupe(u8, offer_grant.tool_name),
                .target_path = try arena.dupe(
                    u8,
                    policy_targets.permissionPath(item),
                ),
            });
        }
    }
    return grants.toOwnedSlice(arena);
}

/// Records the exact targets of a `.once` file mutation, as a person's Allow once does,
/// so the executor never falls back to the folder grant_offer.
fn exactOnceFileMutationOutcome(
    arena: Allocator,
    tool_name: []const u8,
    authorization: file_mutation_contract.FileExecutionAuthorization,
) !command_admission.PermissionOutcome {
    var approved = authorization;
    approved.approved_once_grants = try exactFileMutationGrants(
        arena,
        tool_name,
        approved.policy_targets,
        approved.grant_offer,
        approved.read_disclosure_required and approved.approval_intent == .equality_disclosure,
        shell_snapshot.processOwner().approvalEpoch(),
    );
    return .{
        .decision = .once,
        .execution_authority = .{ .file_mutation = approved },
    };
}

fn exactApprovalLocalGrants(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    local_grants: []const PermissionGrant,
    authority: command_admission.ToolExecutionAuthority,
    human_approval: command_admission.HumanApprovalProvenance,
) ![]const PermissionGrant {
    switch (authority) {
        .file_mutation => |authorization| {
            if (human_approval.kind == .once) {
                return appendGrants(arena, local_grants, authorization.approved_once_grants);
            }
            const with_offer = if (authorization.grant_offer) |offer|
                try appendGrants(arena, local_grants, offer.grants)
            else
                local_grants;
            return appendGrants(arena, with_offer, authorization.approved_always_read_grants);
        },
        .ordinary, .run_command => {
            // An MCP tool's approval names its exact identity, as its grants do.
            const resolved = try withMcpPermission(input, arena, call);
            if (resolved.mcp_permission) |permission| {
                const grants = try arena.alloc(PermissionGrant, local_grants.len + 1);
                @memcpy(grants[0..local_grants.len], local_grants);
                grants[local_grants.len] = .{
                    .shell_epoch = human_approval.shell_epoch,
                    .tool_name = try arena.dupe(u8, try permissionNameForCall(input, arena, resolved)),
                    .target_path = try arena.dupe(u8, permissions.mcpGrantTarget(permission, mcpCallAlias(resolved, permission))),
                };
                return grants;
            }
            var targets = try permissionTargetsForCall(input, arena, call);
            defer targets.deinit(arena);
            const grant_tool_name = try sessionGrantToolNameForCall(input.tool_registry, arena, call);
            const grants = try arena.alloc(
                PermissionGrant,
                local_grants.len + targets.items.len,
            );
            @memcpy(grants[0..local_grants.len], local_grants);
            for (targets.items, grants[local_grants.len..]) |target, *grant| {
                grant.* = .{
                    .shell_epoch = human_approval.shell_epoch,
                    .tool_name = try arena.dupe(
                        u8,
                        permissions.permissionNameForTool(grant_tool_name),
                    ),
                    .target_path = try arena.dupe(
                        u8,
                        permissions.patternForSessionGrantMatch(
                            grant_tool_name,
                            target.path,
                        ),
                    ),
                };
            }
            return grants;
        },
        .vision_paths => |vision_authority| {
            const grants = try arena.alloc(
                PermissionGrant,
                local_grants.len + vision_authority.targets.len,
            );
            @memcpy(grants[0..local_grants.len], local_grants);
            for (vision_authority.targets, grants[local_grants.len..]) |target, *grant| {
                grant.* = .{
                    .shell_epoch = human_approval.shell_epoch,
                    .tool_name = try arena.dupe(
                        u8,
                        permissions.permissionNameForTool(call.name),
                    ),
                    .target_path = try arena.dupe(
                        u8,
                        permissions.patternForSessionGrantMatch(
                            call.name,
                            target.canonical_path,
                        ),
                    ),
                };
            }
            return grants;
        },
    }
}

/// Re-applies the complete current permission policy to the exact child
/// action. A prior exact approval satisfies new Ask decisions for this action,
/// but never bypasses a current Deny decision. Always remains durable through
/// the refreshed shared grant; this local proof covers only the current call.
pub fn revalidateLiveActionPermissionOutcome(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
    authority: command_admission.ToolExecutionAuthority,
    human_approval: command_admission.HumanApprovalProvenance,
) !command_admission.PermissionOutcome {
    const revalidation_grants = if (human_approval.kind != .none)
        try exactApprovalLocalGrants(
            input,
            arena,
            call,
            local_grants,
            authority,
            human_approval,
        )
    else
        local_grants;
    const prior: ?RevalidatedApproval = if (human_approval.kind != .none) .{
        .exact_grants = revalidation_grants[local_grants.len..],
        .human_approval = human_approval,
        .authority = authority,
    } else null;
    var outcome = switch (authority) {
        .ordinary => try requestPermissionOutcomeWithPrior(
            input,
            arena,
            call,
            permission_mode,
            revalidation_grants,
            prior,
        ),
        .run_command => |expected| blk: {
            const outcome = try requestPermissionOutcomeWithPrior(
                input,
                arena,
                call,
                permission_mode,
                revalidation_grants,
                prior,
            );
            if (!outcome.decision.isDenied()) {
                const actual = switch (outcome.execution_authority orelse
                    break :blk invalidLiveActionOutcome()) {
                    .run_command => |value| value,
                    .ordinary, .file_mutation, .vision_paths => break :blk invalidLiveActionOutcome(),
                };
                if (!commandAuthorityFingerprint(expected).eql(
                    commandAuthorityFingerprint(actual),
                )) break :blk invalidLiveActionOutcome();
            }
            break :blk outcome;
        },
        .file_mutation => try requestPermissionOutcomeWithPrior(
            input,
            arena,
            call,
            permission_mode,
            revalidation_grants,
            prior,
        ),
        .vision_paths => |expected| blk: {
            const canonical_call = try canonicalVisionPathCall(arena, call, expected);
            const refreshed = try requestPermissionOutcomeWithPrior(
                input,
                arena,
                canonical_call,
                permission_mode,
                revalidation_grants,
                prior,
            );
            if (!refreshed.decision.isDenied()) {
                const actual = switch (refreshed.execution_authority orelse
                    break :blk invalidLiveActionOutcome()) {
                    .vision_paths => |value| value,
                    .ordinary, .run_command, .file_mutation => break :blk invalidLiveActionOutcome(),
                };
                if (!visionPathAuthoritiesEqual(expected, actual)) {
                    break :blk invalidLiveActionOutcome();
                }
            }
            break :blk refreshed;
        },
    };
    if (authority == .file_mutation and
        human_approval.kind == .once and
        authority.file_mutation.read_disclosure_required and
        authority.file_mutation.approval_intent == .equality_disclosure and
        !outcome.decision.isDenied() and
        outcome.tool_failure == null and
        outcome.human_approval.kind == .none and
        outcome.decision != .permission_required)
    {
        const still_noop = try fileMutationStillNoop(arena, call, &outcome);

        if (!still_noop) {
            // A "Reveal once" disclosure grant covers only the unchanged no-op
            // it showed. When disk changes turn it into a mutation, drop
            // approved_once_grants so read_disclosure_required stays true and
            // auto-review or prompting runs.
            const strict_outcome = try requestPermissionOutcome(
                input,
                arena,
                call,
                permission_mode,
                local_grants,
            );
            if (strict_outcome.human_approval.kind != .none or
                isPromptDenial(strict_outcome.denial_reason) or
                strict_outcome.decision == .permission_required)
            {
                debug_trace.logf(
                    "permission",
                    "revalidation_reprompt call_id={s} tool_name={s} authority=file_mutation reason=reveal_once_changed_to_mutation decision={s}",
                    .{ call.id, call.name, @tagName(strict_outcome.decision) },
                );
            }
            return strict_outcome;
        }
    }
    if (human_approval.kind != .none and
        (outcome.human_approval.kind != .none or
            isPromptDenial(outcome.denial_reason) or
            outcome.decision == .permission_required))
    {
        const missing_file_grants = authority == .file_mutation and
            ((human_approval.kind == .once and authority.file_mutation.approved_once_grants.len == 0) or
                (human_approval.kind != .once and authority.file_mutation.grant_offer == null));
        const reason = if (missing_file_grants)
            "missing_grant_offer"
        else if (authority == .file_mutation)
            "target_or_policy_changed"
        else
            "policy_or_target_changed";
        debug_trace.logf(
            "permission",
            "revalidation_reprompt call_id={s} tool_name={s} authority={s} reason={s} decision={s}",
            .{ call.id, call.name, @tagName(authority), reason, @tagName(outcome.decision) },
        );
    }
    // Carry the earlier human answer and its exact grants forward only when the
    // recheck did not ask again. A fresh reprompt answer keeps its own
    // decision, shell_epoch, and grants.
    carryApprovedAuthority(&outcome, authority, human_approval);
    return outcome;
}

// A "Reveal once" grant covers only the unchanged no-op it showed. Prepare the
// file mutation from the current disk when the recheck has not, and report
// whether it is still a no-op.
fn fileMutationStillNoop(
    arena: Allocator,
    call: ToolCall,
    outcome: *command_admission.PermissionOutcome,
) !bool {
    // Host tools never prepare a built-in edit, even when they use its name.
    if (!builtin_tools_built) return false;
    const exec_auth = if (outcome.execution_authority) |*value| value else return false;
    switch (exec_auth.*) {
        .file_mutation => |*new_auth| {
            if (new_auth.prepared == null) {
                switch (try file_mutation.prepare(
                    arena,
                    call,
                    new_auth.input,
                    new_auth.policy_targets,
                    new_auth.edit_failure_detail,
                )) {
                    .prepared => |prep| new_auth.prepared = prep,
                    .semantic_failure => {},
                }
            }
            const prep = new_auth.prepared orelse return false;
            return file_mutation_contract.preparedMutationIsNoop(prep);
        },
        else => return false,
    }
}

fn carryApprovedAuthority(
    outcome: *command_admission.PermissionOutcome,
    authority: command_admission.ToolExecutionAuthority,
    human_approval: command_admission.HumanApprovalProvenance,
) void {
    if (human_approval.kind == .none or
        outcome.human_approval.kind != .none or
        outcome.tool_failure != null or
        outcome.decision.isDenied())
    {
        return;
    }
    outcome.decision = switch (human_approval.kind) {
        .once => .once,
        .always => .always,
        .none => unreachable,
    };
    outcome.human_approval = human_approval;
    if (authority != .file_mutation) return;
    const exec_auth = &(outcome.execution_authority orelse return);
    switch (exec_auth.*) {
        .file_mutation => |*new_auth| {
            // Carry the fixed grants and grant_offer recorded at initial
            // approval without keeping a newer authority's unapproved
            // preflight offer, so an interim auto clear can never
            // transfer .always or .once offer grants to a retargeted path.
            new_auth.grant_offer = authority.file_mutation.grant_offer;
            if (human_approval.kind == .once) {
                new_auth.approved_once_grants = authority.file_mutation.approved_once_grants;
                if (authority.file_mutation.read_disclosure_required and
                    authority.file_mutation.approval_intent == .equality_disclosure)
                {
                    new_auth.read_disclosure_required = true;
                    new_auth.approval_intent = .equality_disclosure;
                }
            } else {
                new_auth.approved_always_read_grants = authority.file_mutation.approved_always_read_grants;
            }
        },
        else => {},
    }
}

fn commandAuthorityFingerprint(
    authority: command_admission.CommandExecutionAuthority,
) command_admission.AdmissionFingerprint {
    return switch (authority) {
        .direct_only => |fingerprint| fingerprint,
        .shell_allowed => |allowed| allowed.fingerprint,
    };
}

fn canonicalVisionPathCall(
    arena: Allocator,
    call: ToolCall,
    authority: command_admission.VisionPathExecutionAuthority,
) !ToolCall {
    var request_arena = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer request_arena.deinit();
    const request = try vision_contracts.parse_vision_request(request_arena.allocator(), call.arguments_json);
    const paths = request.paths() orelse return error.InvalidToolArguments;
    if (paths.len != authority.targets.len) return error.InvalidToolArguments;

    const canonical_paths = try arena.alloc([]const u8, authority.targets.len);
    for (authority.targets, canonical_paths) |target, *canonical_path| {
        canonical_path.* = target.canonical_path;
    }

    var arguments: std.Io.Writer.Allocating = .init(arena);
    defer arguments.deinit();
    try arguments.writer.writeAll("{\"paths\":");
    try text_utils.writeJsonCompact(canonical_paths, &arguments.writer);
    try arguments.writer.writeAll(",\"focus\":");
    try text_utils.writeJsonCompact(request.focus, &arguments.writer);
    try arguments.writer.writeByte('}');
    return .{
        .id = call.id,
        .name = call.name,
        .arguments_json = try arguments.toOwnedSlice(),
    };
}

fn visionPathAuthoritiesEqual(
    expected: command_admission.VisionPathExecutionAuthority,
    actual: command_admission.VisionPathExecutionAuthority,
) bool {
    if (expected.targets.len != actual.targets.len) return false;
    for (expected.targets, actual.targets) |expected_target, actual_target| {
        if (!std.mem.eql(
            u8,
            expected_target.canonical_path,
            actual_target.canonical_path,
        ) or !std.meta.eql(expected_target.identity, actual_target.identity)) {
            return false;
        }
    }
    return true;
}

fn invalidLiveActionOutcome() command_admission.PermissionOutcome {
    return .{
        .decision = .policy_denied,
        .denial_reason = .policy_denied,
        .tool_failure = "live authority no longer matches the prepared action",
    };
}

fn requestFileMutationPermissionOutcome(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
    prior_file_auth: ?file_mutation_contract.FileExecutionAuthorization,
) !command_admission.PermissionOutcome {
    return requestFileMutationPermissionOutcomeFromAdmission(
        input,
        arena,
        call,
        try resolveFileMutationAdmission(
            input,
            arena,
            call,
            permission_mode,
            local_grants,
            prior_file_auth,
        ),
    );
}

pub fn requestPreparedFileMutationPermissionOutcome(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    prepared: *PreparedFileMutationCall,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
) !command_admission.PermissionOutcome {
    // A root passes the session's saved rules as a provider: they are read
    // here, as `requestPermissionOutcomeWithName` reads them, so a saved deny
    // or allow decides a prepared change as it decides any other call.
    if (input.session_permission_state == null) {
        if (input.session_permission_state_provider) |provider| {
            var snapshot = try provider.snapshot(arena);
            defer snapshot.deinit(arena);
            var resolved = input;
            resolved.session_permission_state = &snapshot;
            resolved.session_permission_state_provider = null;
            return requestPreparedFileMutationPermissionOutcomeResolved(
                resolved,
                arena,
                call,
                prepared,
                permission_mode,
                local_grants,
            );
        }
    }
    return requestPreparedFileMutationPermissionOutcomeResolved(
        input,
        arena,
        call,
        prepared,
        permission_mode,
        local_grants,
    );
}

fn requestPreparedFileMutationPermissionOutcomeResolved(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    prepared: *PreparedFileMutationCall,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
) !command_admission.PermissionOutcome {
    return requestFileMutationPermissionOutcomeFromAdmission(
        input,
        arena,
        call,
        try resolvePreparedFileMutationAdmission(
            input,
            arena,
            call,
            prepared,
            permission_mode,
            local_grants,
        ),
    );
}

fn requestFileMutationPermissionOutcomeFromAdmission(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    admission: FileMutationAdmission,
) !command_admission.PermissionOutcome {
    return switch (admission) {
        .resolved => |outcome| outcome,
        .prompt => |pending| blk: {
            const unavailable: command_admission.PermissionOutcome = pending.unavailable_review orelse .{
                .decision = .permission_required,
                .denial_reason = .permission_required,
                .requirement = if (fileMutationTargetsContainConfiguredAsk(
                    pending.authorization.policy_targets,
                ))
                    .configured_rule
                else
                    .approval_required,
            };
            const prompter = input.permission_prompter orelse break :blk unavailable;
            var authorization = pending.authorization;
            // A change that stopped before fx read its file, as a control-file change does where no person answers,
            // has nothing to show a prompt, so it waits as it would with no prompter.
            const review = if (authorization.prepared) |*prepared|
                &prepared.review
            else
                break :blk unavailable;
            var request_view = try fileMutationPermissionRequest(
                "file_mutation",
                authorization,
            );
            if (pending.unavailable_review) |hold| request_view.explanation = hold.review_explanation;
            const shell_epoch = shell_snapshot.processOwner().approvalEpoch();
            const read_disclosure_only = authorization.read_disclosure_required and
                authorization.approval_intent == .equality_disclosure;
            // A user's PermissionRequest hook answers in place of a person when it can, but not for a control file.
            const hook_verdict = if (authorization.control_file != .none)
                null
            else
                permissionRequestVerdictOf(input, arena, call, request_view.label);
            if (hook_verdict) |verdict| {
                const hooked: command_admission.PermissionOutcome = switch (verdict) {
                    .allow => allow: {
                        // Like a person's Allow once, the hook's allow records only the exact targets.
                        authorization.approved_once_grants = try exactFileMutationGrants(
                            arena,
                            call.name,
                            authorization.policy_targets,
                            authorization.grant_offer,
                            read_disclosure_only,
                            shell_epoch,
                        );
                        break :allow .{
                            .decision = .once,
                            .execution_authority = .{ .file_mutation = authorization },
                            .human_approval = humanApprovalProvenance(.once, shell_epoch),
                        };
                    },
                    .deny => |reason| .{
                        .decision = .deny,
                        .denial_reason = .user_denied,
                        .feedback = try fmt_rt.allocPrint(arena, "A hook denied this request: {s}", .{reason}),
                    },
                    .stopped => |reason| .{
                        .decision = .deny,
                        .denial_reason = .user_denied,
                        .feedback = try fmt_rt.allocPrint(arena, "Request stopped: {s}", .{reason}),
                    },
                    // A person's cancelled prompt answers deny with no feedback, so the outcome is the same.
                    .cancelled => .{
                        .decision = .deny,
                        .denial_reason = .user_denied,
                        .human_approval = humanApprovalProvenance(.deny, shell_epoch),
                    },
                };
                break :blk hooked;
            }
            var response = prompter.request(
                std.heap.c_allocator,
                request_view,
                call,
                review,
                authorization.grant_offer.?.grants,
            ) catch |err| switch (err) {
                error.PermissionPromptUnavailable => break :blk unavailable,
                error.OutOfMemory, error.Cancelled => return err,
                // A review with no decision whose prompt cannot open, as for
                // a subagent whose request has no turn to wait in, keeps its
                // hold.
                else => if (pending.unavailable_review != null) {
                    traceUnavailablePromptFailed(call, err);
                    break :blk unavailable;
                } else return err,
            };
            defer response.deinit();
            // A person's Always for a control file allows this change only: no grant stands in for their next answer.
            if (authorization.control_file != .none and response.decision == .always) response.decision = .once;
            if (response.decision == .once) {
                authorization.approved_once_grants = try exactFileMutationGrants(
                    arena,
                    call.name,
                    authorization.policy_targets,
                    authorization.grant_offer,
                    read_disclosure_only,
                    shell_epoch,
                );
            } else if (response.decision == .always and read_disclosure_only) {
                authorization.approved_always_read_grants = try exactTargetReadGrants(
                    arena,
                    authorization.policy_targets,
                    shell_epoch,
                );
            }
            var outcome: command_admission.PermissionOutcome = .{
                .decision = response.decision,
                .execution_authority = if (response.decision.isDenied()) null else .{
                    .file_mutation = authorization,
                },
                .human_approval = humanApprovalProvenance(response.decision, shell_epoch),
            };
            if (response.decision == .deny) {
                outcome.denial_reason = response.denial_reason orelse .user_denied;
            }
            outcome.feedback = try copyPermissionFeedback(arena, &response);
            break :blk outcome;
        },
    };
}

fn fileMutationPermissionRequest(
    label: []const u8,
    authorization: file_mutation_contract.FileExecutionAuthorization,
) permission_request.RequestCloneError!permission_request.PermissionRequest {
    const prepared = authorization.prepared orelse
        return error.RequestProjectionTooLarge;
    const offer = authorization.grant_offer orelse
        return error.RequestProjectionTooLarge;
    const intent = authorization.approval_intent orelse
        return error.RequestProjectionTooLarge;
    const request: permission_request.PermissionRequest = .{
        .label = label,
        .file = .{
            .kind = prepared.kind,
            .intent = intent,
            .preview = prepared.preview,
            .scope = offer.scope,
        },
    };
    _ = try permission_request.fileRequestFootprint(request);
    return request;
}

fn ordinaryPermissionOutcome(decision: ToolPermissionDecision) command_admission.PermissionOutcome {
    return .{
        .decision = decision,
        .execution_authority = if (decision.isDenied()) null else .ordinary,
    };
}

fn visionPathExecutionAuthority(
    arena: Allocator,
    call: ToolCall,
    targets: []const permissions.PermissionCallTarget,
) !?command_admission.VisionPathExecutionAuthority {
    if (!std.mem.eql(u8, call.name, "vision") or
        targets.len == 0 or
        !std.mem.eql(u8, targets[0].role, "image"))
    {
        return null;
    }
    const execution_targets = try arena.alloc(
        command_admission.VisionPathExecutionTarget,
        targets.len,
    );
    for (targets, execution_targets) |target, *execution_target| {
        if (!std.mem.eql(u8, target.role, "image")) {
            return error.InvalidToolArguments;
        }
        var source = image_attachments.openVisionRegularFile(target.path) catch
            return error.InvalidToolArguments;
        defer source.close();
        execution_target.* = .{
            .canonical_path = try arena.dupe(u8, target.path),
            .identity = source.identity,
        };
    }
    return .{ .targets = execution_targets };
}

fn visionPathPermissionTargets(
    arena: Allocator,
    authority: command_admission.VisionPathExecutionAuthority,
) ![]const permissions.PermissionCallTarget {
    const targets = try arena.alloc(
        permissions.PermissionCallTarget,
        authority.targets.len,
    );
    for (authority.targets, targets) |execution_target, *target| {
        target.* = .{
            .role = "image",
            .path = @constCast(execution_target.canonical_path),
        };
    }
    return targets;
}

fn bindVisionPathExecutionAuthority(
    outcome: command_admission.PermissionOutcome,
    vision_authority: ?command_admission.VisionPathExecutionAuthority,
) !command_admission.PermissionOutcome {
    const authority = vision_authority orelse return outcome;
    var bound = outcome;
    if (bound.execution_authority) |execution_authority| {
        switch (execution_authority) {
            .ordinary => bound.execution_authority = .{ .vision_paths = authority },
            .run_command, .file_mutation, .vision_paths => {},
        }
    }
    return bound;
}

fn permissionOutcomeForDecision(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    decision: ToolPermissionDecision,
    source: command_admission.ShellAuthorizationSource,
) !command_admission.PermissionOutcome {
    if (decision.isDenied()) return .{ .decision = decision };
    if (!builtin_tools_built or !try isRunCommandCall(input, arena, call)) {
        return ordinaryPermissionOutcome(decision);
    }
    const command_ctx = (try runCommandContextOrNull(input, arena, call)) orelse
        return .{ .decision = .permission_required };
    return shellPermissionOutcome(command_ctx, decision, source);
}

/// Reports whether a shell call asks to reload the user's startup files.
/// Admission sees the top-level arguments the orchestrator stores, and also
/// reads an exact `request` wrapper so the check never depends on intake.
/// Out of memory is returned: a reload read as no reload would let an earlier approval cover it.
fn shellCallRequestsReload(arena: Allocator, call: ToolCall) Allocator.Error!bool {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, call.arguments_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    if (value != .object) return false;
    const args = (try tool_args.unwrapRequest(arena, value.object)) orelse return false;
    const reload = args.get("reload") orelse return false;
    return reload == .bool and reload.bool;
}

test "shell reload detection reads top-level and wrapped arguments" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { arguments_json: []const u8, reload: bool }{
        .{ .arguments_json = "{\"action\":\"run\",\"command\":\"git status\",\"reload\":true}", .reload = true },
        .{ .arguments_json = "{\"request\":{\"action\":\"run\",\"command\":\"git status\",\"reload\":true}}", .reload = true },
        .{ .arguments_json = "{\"action\":\"run\",\"command\":\"git status\",\"reload\":false}", .reload = false },
        .{ .arguments_json = "{\"action\":\"run\",\"command\":\"git status\"}", .reload = false },
        .{ .arguments_json = "{\"action\":\"run\",\"command\":\"git status\",\"reload\":\"true\"}", .reload = false },
        // Intake runs a wrapper written as JSON text, so its reload counts too.
        .{ .arguments_json = "{\"request\":\"{\\\"reload\\\":true}\"}", .reload = true },
        .{ .arguments_json = "{\"request\":\"{\\\"reload\\\":false}\"}", .reload = false },
        .{ .arguments_json = "{\"request\":\"[{\\\"reload\\\":true}]\"}", .reload = false },
        .{ .arguments_json = "{\"request\":\"not json\"}", .reload = false },
        .{ .arguments_json = "not json", .reload = false },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.reload, try shellCallRequestsReload(arena, .{
            .id = "reload",
            .name = "shell",
            .arguments_json = case.arguments_json,
        }));
    }
}

/// What a user-profile alias or function means for a routine command that
/// would skip review in auto mode.
const StartupNames = union(enum) {
    /// No startup file redefines its words. For a `user` profile command the
    /// decision holds only under this shell snapshot epoch, which the runner
    /// compares with the snapshot it runs with.
    clear: ?u64,
    /// A startup file redefines one of its words, or fx cannot tell.
    review,
};

/// A `user` profile command runs with the user's aliases and functions, and
/// either can redefine a routine name, so the command skips review only
/// when fx knows they redefine none of its words. Admission waits for the
/// snapshot the command will run with rather than check before its first
/// capture, and a command that runs the startup files in full is never
/// known (`tests/tla/terminal/ShellSnapshot.tla` `AutoRunsOnCheckedNames`).
/// A call that asks to reload the startup files runs them again after
/// admission, so the names it runs with are not the ones admission could
/// check, and the epoch it would bind is gone before it runs: it goes to
/// review, which binds no epoch, as a person's answer to a reload call does.
fn startupNamesForAuto(input: Input, command: command_admission.CommandContext, reload: bool) StartupNames {
    const shell_path = switch (command.environment) {
        .user => |path| path,
        else => return .{ .clear = null },
    };
    if (reload) return .review;
    // A build that never runs from the snapshot must not reach its capture.
    if (comptime !command_runner.runs_from_snapshot) return .review;
    if (!command_runner.snapshotEligible(shell_path, command.command)) return .review;
    const check = shell_snapshot.processOwner().checkNames(
        shell_path,
        command.resolved_cwd,
        .{ .cancel_flag = input.auto_classifier.provider_input.cancel_flag },
        command.command,
    );
    return switch (check) {
        .clear => |epoch| .{ .clear = epoch },
        .redefined, .unknown => .review,
    };
}

/// Binds the remembered grant's shell snapshot epoch to a shell admission.
fn withShellGrantEpoch(
    outcome: command_admission.PermissionOutcome,
    grant_epoch: ?u64,
) command_admission.PermissionOutcome {
    var bound = outcome;
    if (bound.execution_authority) |*authority| switch (authority.*) {
        .run_command => |*command| switch (command.*) {
            .shell_allowed => |*shell| shell.grant_epoch = grant_epoch,
            .direct_only => {},
        },
        else => {},
    };
    return bound;
}

fn shellPermissionOutcome(
    command_ctx: command_admission.CommandContext,
    decision: ToolPermissionDecision,
    source: command_admission.ShellAuthorizationSource,
) command_admission.PermissionOutcome {
    if (decision.isDenied()) return .{ .decision = decision };
    return .{
        .decision = decision,
        .execution_authority = .{ .run_command = .{ .shell_allowed = .{
            .fingerprint = .init(command_ctx),
            .source = source,
        } } },
    };
}

fn permissionOutcomeForResponse(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    response: *const permission_request.OwnedPermissionResponse,
    source: command_admission.ShellAuthorizationSource,
    shell_epoch: u64,
) !command_admission.PermissionOutcome {
    var outcome = try permissionOutcomeForDecision(
        input,
        arena,
        call,
        response.decision,
        source,
    );
    outcome.human_approval = humanApprovalProvenance(response.decision, shell_epoch);
    if (response.decision == .deny) outcome.denial_reason = response.denial_reason orelse .user_denied;
    outcome.feedback = try copyPermissionFeedback(arena, response);
    return outcome;
}

fn isPromptDenial(reason: ?types.ToolPermissionDenialReason) bool {
    return switch (reason orelse return false) {
        .user_denied, .parent_denied, .parent_unanswered => true,
        else => false,
    };
}

fn humanApprovalProvenance(
    decision: ToolPermissionDecision,
    shell_epoch: u64,
) command_admission.HumanApprovalProvenance {
    return .{
        .kind = switch (decision) {
            .once => .once,
            .always => .always,
            .deny, .policy_denied, .permission_required => .none,
        },
        .shell_epoch = shell_epoch,
    };
}

/// Blocks on the configured interactive permission prompter and converts the
/// response into an outcome.
fn promptPermissionOutcome(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    auto_review_result: ?permission_auto_classifier.Result,
    label_override: ?[]const u8,
    unavailable_requirement: command_admission.PermissionRequirement,
    /// Why fx asks, shown with the prompt; null for the usual reason.
    explanation: ?[]const u8,
) !command_admission.PermissionOutcome {
    var request = try interactivePermissionRequest(input, arena, call, label_override);
    if (explanation) |override| {
        request.explanation = if (request.explanation) |base|
            try fmt_rt.allocPrint(arena, "{s} {s}", .{ override, base })
        else
            override;
    }
    const unavailable: command_admission.PermissionOutcome = .{
        .decision = .permission_required,
        .denial_reason = .permission_required,
        .requirement = unavailable_requirement,
        .auto_review_result = auto_review_result,
    };
    const prompter = input.permission_prompter orelse return unavailable;
    // The question's epoch is read once, before the question is shown. The offer
    // and the answer's provenance both keep it, so a refresh while the question
    // is open makes the next call ask again.
    const shell_epoch = shell_snapshot.processOwner().approvalEpoch();
    const grant_offer = if (builtin_tools_built and try isRunCommandCall(input, arena, call))
        try exactApprovalLocalGrants(input, arena, call, &.{}, .ordinary, .{ .kind = .none, .shell_epoch = shell_epoch })
    else
        null;
    // A user's PermissionRequest hook answers in place of a person when it can.
    if (permissionRequestVerdictOf(input, arena, call, request.label)) |verdict| {
        var hooked = switch (verdict) {
            .allow => blk: {
                var outcome = try permissionOutcomeForDecision(input, arena, call, .once, .hook);
                // A hook approval covers this call once, like a person's once, with the question's epoch.
                if (outcome.decision == .once) outcome.human_approval = humanApprovalProvenance(.once, shell_epoch);
                break :blk outcome;
            },
            .deny => |reason| blk: {
                const hook_response = permission_request.OwnedPermissionResponse.init(
                    arena,
                    .deny,
                    try fmt_rt.allocPrint(arena, "A hook denied this request: {s}", .{reason}),
                );
                break :blk try permissionOutcomeForResponse(input, arena, call, &hook_response, .interactive_once, shell_epoch);
            },
            .stopped => |reason| blk: {
                const hook_response = permission_request.OwnedPermissionResponse.init(
                    arena,
                    .deny,
                    try fmt_rt.allocPrint(arena, "Request stopped: {s}", .{reason}),
                );
                break :blk try permissionOutcomeForResponse(input, arena, call, &hook_response, .interactive_once, shell_epoch);
            },
            // A person's cancelled prompt answers deny with no feedback, so the outcome is the same.
            .cancelled => blk: {
                const cancelled_response = permission_request.OwnedPermissionResponse.init(arena, .deny, null);
                break :blk try permissionOutcomeForResponse(input, arena, call, &cancelled_response, .interactive_once, shell_epoch);
            },
        };
        // A reload call starts its own startup files, so no earlier epoch binds it.
        if (!try shellCallRequestsReload(arena, call)) hooked = withShellGrantEpoch(hooked, shell_epoch);
        hooked.auto_review_result = auto_review_result;
        return hooked;
    }
    var response = prompter.request(
        std.heap.c_allocator,
        request,
        call,
        null,
        grant_offer,
    ) catch |err| switch (err) {
        error.PermissionPromptUnavailable => return unavailable,
        else => return err,
    };
    defer response.deinit();
    var outcome = try permissionOutcomeForResponse(
        input,
        arena,
        call,
        &response,
        if (response.decision == .always) .interactive_always else .interactive_once,
        shell_epoch,
    );
    // A reload call starts its own startup files, so no earlier epoch binds it.
    if (!try shellCallRequestsReload(arena, call)) {
        outcome = withShellGrantEpoch(outcome, shell_epoch);
    }
    outcome.auto_review_result = auto_review_result;
    return outcome;
}

fn requestWorkerPermission(
    raw: *anyopaque,
    alloc: Allocator,
    request: permission_request.PermissionRequest,
    _: ToolCall,
    review: ?*const diff_mod.FileReview,
    _: ?[]const PermissionGrant,
) anyerror!permission_request.OwnedPermissionResponse {
    const worker: *WorkerRuntime = @ptrCast(@alignCast(raw));
    return worker.requestPermissionBlockingWithReview(alloc, request, review);
}

pub fn workerPrompter(worker: *WorkerRuntime) permission_prompter.Prompter {
    return .{
        .context = @ptrCast(worker),
        .request_fn = requestWorkerPermission,
        .person_answers = true,
    };
}

fn copyPermissionFeedback(
    arena: Allocator,
    response: *const permission_request.OwnedPermissionResponse,
) !?[]const u8 {
    const feedback = response.feedback orelse return null;
    if (feedback.len == 0) return null;
    return @as([]const u8, try arena.dupe(u8, feedback));
}

fn defaultRunCommandPermissionOutcome(arena: Allocator, command_ctx: command_admission.CommandContext, permission_mode: PermissionMode, allow_user_git: bool, checked_cwd: *bool) Allocator.Error!command_admission.PermissionOutcome {
    return switch (try command_admission.defaultForRunCommandWithUserGit(arena, command_ctx, permission_mode, allow_user_git, checked_cwd)) {
        .direct_only => |fingerprint| .{
            .decision = .once,
            .execution_authority = .{ .run_command = .{ .direct_only = fingerprint } },
        },
        // Review cannot see a repository's git config, so an automatic git
        // command that fx could not make safe does not run at all.
        .approval_required => |reason| if (reason == .unsafe_git and permission_mode == .auto)
            .{ .tool_failure = unsafe_git_hold_output }
        else
            .{ .decision = .permission_required },
    };
}

const unsafe_git_hold_output =
    "fx did not run this git command. It could not run git here with every program this repository's config " ++
    "names turned off, and plain git could start them. Inspect files with read_file, glob_files or grep_files, " ++
    "or ask the user to run git themselves.";

/// Where a shell run is placed before execution, or null when the call is not
/// a shell run or cannot be placed now.
pub fn runCommandPlacement(
    input: Input,
    arena: Allocator,
    call: ToolCall,
) Allocator.Error!?types.CommandPlacement {
    const context = (try runCommandContextOrNull(input, arena, call)) orelse return null;
    return context.placement;
}

/// The call's command context, or null when it is not a shell run that
/// admission can read. Out of memory is returned, never read as no context.
fn runCommandContextOrNull(
    input: Input,
    arena: Allocator,
    call: ToolCall,
) Allocator.Error!?command_admission.CommandContext {
    return runCommandContext(input, arena, call) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

pub fn runCommandContext(
    input: Input,
    arena: Allocator,
    call: ToolCall,
) !command_admission.CommandContext {
    if (!builtin_tools_built or !try isRunCommandCall(input, arena, call)) return error.NotRunCommand;
    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    const command = try tool_args.requiredStringArg(args, "command");
    const execution_mode: command_admission.CommandExecutionMode =
        if (tool_args.optionalBoolArg(args, "tty") orelse false) .tty else .captured;
    const tool = registeredTool(input, call.name) orelse return error.NotRunCommand;
    const cwd = switch (tool.captured_command_host) {
        .workspace_clean => try arena.dupe(u8, input.workspace_root),
        .native => blk: {
            const cwd_arg = tool_args.nullablePlaceholderStringArg(args, "cwd") orelse ".";
            break :blk if (std.mem.eql(u8, cwd_arg, "."))
                try arena.dupe(u8, input.workspace_root)
            else
                try pathing.resolveWorkspaceOrExternalPath(arena, input.workspace_root, cwd_arg);
        },
    };
    const environment_value: command_environment.Environment = switch (tool.captured_command_host) {
        .workspace_clean => .workspace_clean,
        .native => try nativeCommandEnvironment(arena, args, execution_mode),
    };
    var refusal: sandbox_policy.Refusal = .{};
    const placed = try placeShellCommand(
        input.sandbox_policy,
        arena,
        input.workspace_root,
        command,
        tool.captured_command_host == .native,
        runnerRequest(args),
        &refusal,
    );
    var monitor_kind: command_environment.MonitorKind = .none;
    var monitor_every: ?[]const u8 = null;
    var monitor_until: ?[]const u8 = null;
    if (experiment_build.included and std.mem.eql(u8, call.name, "monitor")) {
        const every_raw = tool_args.nullablePlaceholderStringArg(args, "every");
        const trimmed_every = if (every_raw) |val| std.mem.trim(u8, val, " \t\r\n") else "";
        if (trimmed_every.len > 0) {
            monitor_kind = .scheduled;
            monitor_every = try arena.dupe(u8, trimmed_every);
        } else {
            monitor_kind = .stream;
        }
        const until_raw = tool_args.nullablePlaceholderStringArg(args, "until");
        if (until_raw) |val| {
            if (val.len > 0) monitor_until = try arena.dupe(u8, val);
        }
    }
    return .{
        .command = command,
        .resolved_cwd = cwd,
        .target_os = builtin.target.os.tag,
        .environment = environment_value,
        .execution_mode = execution_mode,
        .placement = placed.placement,
        .placement_profile = placed.profile,
        .sandbox = placed.launch,
        .monitor_kind = monitor_kind,
        .monitor_every = monitor_every,
        .monitor_until = monitor_until,
    };
}

pub const PlaceError = sandbox_policy.PlaceError;

/// Every refusal fx gives a shell run before it starts begins with this text.
pub const refusal_prefix = "fx did not run this command: ";
/// E18: a built-in placement with no launch. It never runs locally.
const remote_unavailable = refusal_prefix ++ "remote runners are not available in this host.";
const runner_not_prepared_text = refusal_prefix ++
    "remote setup did not prepare the built-in runner for this run. Run it again.";

/// The refusal for a placed run whose approved placement changed before it started.
pub const placement_changed_refusal = refusal_prefix ++
    "its sandbox placement changed after it was approved. Request it again.";

const tty_sandbox_reason = "a tty=true command cannot run in a sandbox. Run it without tty, or change the rule in ~/.fx/sandbox/config.json.";
const invalid_config_suffix = " Fix ~/.fx/sandbox/config.json, or turn off experimental.sandbox_execution.";

/// Where a shell command runs. Without a policy, and for a host that runs its
/// own commands (`native` false), the command runs here.
pub fn placeShellCommand(
    sandbox: ?*const sandbox_policy.Policy,
    arena: Allocator,
    workspace_root: []const u8,
    command: []const u8,
    native: bool,
    runner: ?sandbox_policy.Request,
    refusal: *sandbox_policy.Refusal,
) sandbox_policy.PlaceError!sandbox_policy.Placed {
    // WASM and native stable builds never load the policy (A4), so local commands stay local
    // and explicit remote requests fail closed rather than falling back to local execution.
    if (comptime host_target.is_wasm) return .{ .placement = .local };
    if (comptime !experiment_build.included) {
        if (runner == .remote) return error.RemoteRunnerUnavailable;
        return .{ .placement = .local };
    }
    if (!native) {
        // E11: a host without native tools never sends a command away, so a remote request is refused.
        const remote = if (runner) |request| request == .remote else false;
        if (remote and sandbox != null) return error.RemoteRunnerUnavailable;
        return .{ .placement = .local };
    }
    const active = sandbox orelse return .{ .placement = .local };
    return active.place(arena, workspace_root, command, runner, refusal);
}

/// The fields of a shell run that decide whether it may start away from this
/// machine. `runner` is the request the call names, if any.
const RunFields = struct {
    tty: bool = false,
    shell: bool = false,
    reload: bool = false,
    profile_user: bool = false,
    runner: ?sandbox_policy.Request = null,
    cwd: ?[]const u8 = null,
};

fn cwdInsideRoot(arena: Allocator, workspace_root: []const u8, cwd_arg: ?[]const u8) Allocator.Error!bool {
    const resolved = pathing.resolveWorkspaceOrExternalPath(arena, workspace_root, cwd_arg orelse ".") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return pathing.pathInside(workspace_root, resolved);
}

/// The refusal texts for a shell run that fx must not start, or null when it may
/// start. `native` is whether this host runs the command itself. A run placed
/// away from this machine is refused for a field that applies only here (E3),
/// then for a terminal (E12), then for a cwd outside the workspace (E13).
pub fn shellRunRefusalTexts(
    arena: Allocator,
    sandbox: ?*const sandbox_policy.Policy,
    workspace_root: []const u8,
    command: []const u8,
    fields: RunFields,
    native: bool,
) Allocator.Error!?model_context_encoding.ModelAndDisplay {
    if (comptime host_target.is_wasm) return null;
    if (comptime !experiment_build.included) {
        if (fields.runner == .remote) return .{ .model = try arena.dupe(u8, remote_unavailable) };
        return null;
    }
    const active = sandbox orelse return null;
    var refusal: sandbox_policy.Refusal = .{};
    const placed = placeShellCommand(sandbox, arena, workspace_root, command, native, fields.runner, &refusal) catch |err| {
        return try placeErrorText(arena, active, err, refusal, fields.tty);
    };
    if (placed.placement == .local) return null;
    if (fields.shell) return .{ .model = try arena.dupe(u8, "shell applies only to local runs") };
    if (fields.reload) return .{ .model = try arena.dupe(u8, "reload applies only to local runs") };
    if (fields.profile_user) return .{ .model = try arena.dupe(u8, "profile applies only to local runs") };
    if (fields.tty) return .{ .model = try arena.dupe(u8, refusal_prefix ++ tty_sandbox_reason) };
    if (!try cwdInsideRoot(arena, workspace_root, fields.cwd)) {
        return try model_context_encoding.formatModelAndDisplay(
            arena,
            "{s}a remote run needs a cwd inside the workspace {f}.",
            .{ refusal_prefix, model_context_encoding.scalar(workspace_root) },
        );
    }
    return null;
}

/// The refusal for a placement error from `sandbox`: `.model` for the model,
/// `.display` for the person when the outside values hold characters that
/// the model text encodes. A terminal cannot run in a sandbox, so a tty command
/// that cannot be placed gets that reason.
pub fn placeErrorText(
    arena: Allocator,
    sandbox: *const sandbox_policy.Policy,
    err: sandbox_policy.PlaceError,
    refusal: sandbox_policy.Refusal,
    tty: bool,
) Allocator.Error!model_context_encoding.ModelAndDisplay {
    if (comptime !experiment_build.included) {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .model = try arena.dupe(u8, remote_unavailable) };
    }
    switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SandboxConfigInvalid => return try model_context_encoding.formatModelAndDisplay(
            arena,
            "{s}{f}{s}",
            .{ refusal_prefix, model_context_encoding.scalar(sandbox.message()), invalid_config_suffix },
        ),
        error.SandboxRunnerNotPrepared => return .{ .model = try arena.dupe(u8, runner_not_prepared_text) },
        error.RemoteRunnerUnavailable => return .{ .model = try arena.dupe(u8, remote_unavailable) },
        error.SandboxWorkspaceUnresolved => return try model_context_encoding.formatModelAndDisplay(
            arena,
            "{s}the workspace folder {f} could not be resolved: {f}",
            .{ refusal_prefix, model_context_encoding.scalar(refusal.path), model_context_encoding.scalar(refusal.detail) },
        ),
        error.SandboxStateUnavailable => return try model_context_encoding.formatModelAndDisplay(
            arena,
            "{s}the sandbox state folder {f} could not be created: {f}",
            .{ refusal_prefix, model_context_encoding.scalar(refusal.path), model_context_encoding.scalar(refusal.detail) },
        ),
        error.SandboxProviderUnavailable => {
            if (tty) return .{ .model = try arena.dupe(u8, refusal_prefix ++ tty_sandbox_reason) };
            const reason = if (refusal.reason.len > 0) refusal.reason else sandbox.message();
            return try model_context_encoding.formatModelAndDisplay(
                arena,
                "{s}the sandbox provider cannot be used: {f}",
                .{ refusal_prefix, model_context_encoding.scalar(reason) },
            );
        },
    }
}

/// A placement the policy gives now, with the reason the request did not decide it.
pub const ApprovedPlacement = struct {
    ctx: command_admission.CommandContext,
    reason: ?sandbox_policy.Reason,
};

/// Whether a placed run is remote with no launch. Nothing can start it: a
/// built-in remote run gets its launch only after remote setup (spec R1, U10).
pub fn launchlessRemote(command_ctx: command_admission.CommandContext) bool {
    return command_ctx.placement == .remote and command_ctx.sandbox == null;
}

/// The command as admission approved it, with the placement and launch that
/// the policy gives it now. Null when they differ from the approved fingerprint,
/// so the caller must refuse the run instead of starting it.
pub fn placementAsApprovedWithReason(
    sandbox: ?*const sandbox_policy.Policy,
    arena: Allocator,
    workspace_root: []const u8,
    approved: command_admission.AdmissionFingerprint,
    command_ctx: command_admission.CommandContext,
    native: bool,
    runner: ?sandbox_policy.Request,
    refusal: *sandbox_policy.Refusal,
) sandbox_policy.PlaceError!?ApprovedPlacement {
    const placed = try placeShellCommand(sandbox, arena, workspace_root, command_ctx.command, native, runner, refusal);
    var placed_ctx = command_ctx;
    placed_ctx.placement = placed.placement;
    placed_ctx.placement_profile = placed.profile;
    placed_ctx.sandbox = placed.launch;
    if (!command_admission.keepsPlacement(approved, placed.placement, placed.profile)) return null;
    return .{ .ctx = placed_ctx, .reason = placed.reason };
}

pub fn placementAsApproved(
    sandbox: ?*const sandbox_policy.Policy,
    arena: Allocator,
    workspace_root: []const u8,
    approved: command_admission.AdmissionFingerprint,
    command_ctx: command_admission.CommandContext,
    native: bool,
    runner: ?sandbox_policy.Request,
) sandbox_policy.PlaceError!?command_admission.CommandContext {
    var refusal: sandbox_policy.Refusal = .{};
    const placed = (try placementAsApprovedWithReason(sandbox, arena, workspace_root, approved, command_ctx, native, runner, &refusal)) orelse return null;
    return placed.ctx;
}

/// LOG-01: one trace line for a refusal that stops a shell run before it starts. It names the site and
/// the refusal text fx gives the model. The command itself is never traced.
pub fn traceRefusal(site: []const u8, text: []const u8) void {
    debug_trace.logf("permission", "event=shell_refused site={s} reason={f}", .{ site, text_utils.terminalSafe(text) });
}

/// Refuses a shell run that fx must not start, before any prompt: a run the
/// fields make impossible away from this machine, or any run while the sandbox
/// config is invalid or its provider cannot run.
fn commandCallRefusal(input: Input, arena: Allocator, call: ToolCall) !?model_context_encoding.ModelAndDisplay {
    if (comptime host_target.is_wasm or !experiment_build.included) return null;
    const active = input.sandbox_policy orelse return null;
    const tool = registeredTool(input, call.name) orelse return null;
    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    const command = try tool_args.requiredStringArg(args, "command");
    const fields: RunFields = .{
        .tty = tool_args.optionalBoolArg(args, "tty") orelse false,
        // The shell drops a null placeholder shell before it runs, as `explicitTtyShell` reads it.
        .shell = if (args.get("shell")) |value|
            value != .null and !(value == .string and tool_args.isNullPlaceholderText(value.string))
        else
            false,
        .reload = tool_args.optionalBoolArg(args, "reload") orelse false,
        .profile_user = std.mem.eql(u8, tool_args.optionalStringArg(args, "profile") orelse "", "user"),
        .runner = runnerRequest(args),
        .cwd = tool_args.nullablePlaceholderStringArg(args, "cwd"),
    };
    const refusal = try shellRunRefusalTexts(arena, active, input.workspace_root, command, fields, tool.captured_command_host == .native);
    if (refusal) |texts| traceRefusal("admission", texts.display orelse texts.model);
    return refusal;
}

/// The request a run's `runner` names. Decode has already refused any other value.
fn runnerRequest(args: std.json.ObjectMap) ?sandbox_policy.Request {
    const word = tool_args.optionalStringArg(args, "runner") orelse return null;
    if (std.mem.eql(u8, word, "local")) return .local;
    if (std.mem.eql(u8, word, "remote")) return .remote;
    return null;
}

fn nativeCommandEnvironment(
    arena: Allocator,
    args: std.json.ObjectMap,
    execution_mode: command_admission.CommandExecutionMode,
) !command_environment.Environment {
    var login_shell_buffer: [4096]u8 = undefined;
    const configured = shell_resolver.configuredLoginShellInto(&login_shell_buffer);
    if (execution_mode == .tty) {
        if (try explicitTtyShell(arena, args)) |shell| {
            return shell_resolver.environmentForShellSpec(arena, configured, shell);
        }
    }
    const profile_raw = tool_args.nullablePlaceholderStringArg(args, "profile");
    const profile: ?command_environment.Profile = if (profile_raw) |raw|
        std.meta.stringToEnum(command_environment.Profile, raw) orelse
            return error.InvalidCommandProfile
    else
        null;
    return shell_resolver.environment(arena, configured, profile);
}

fn explicitTtyShell(
    arena: Allocator,
    args: std.json.ObjectMap,
) !?terminal_contracts.ShellSpec {
    var value = args.get("shell") orelse return null;
    if (value == .null or
        (value == .string and tool_args.isNullPlaceholderText(value.string)))
    {
        return null;
    }
    try tool_args.normalizeCompositeObjectValue(arena, &value);
    if (value != .object) return error.InvalidToolArguments;
    const kind = try tool_args.requiredStringArg(value.object, "kind");
    if (!std.mem.eql(u8, kind, "executable")) return error.InvalidToolArguments;
    return .{ .executable = .{
        .path = try tool_args.requiredStringArg(value.object, "path"),
        .clean_start = tool_args.optionalBoolArg(value.object, "clean_start") orelse false,
    } };
}

/// The command identity in a session permission key. A local command keeps
/// the key it had before placements existed, so saved session rules still
/// match it. The placement is the outermost prefix. The returned slice and any
/// intermediate wrapper bytes live in `arena`; callers must pass an arena
/// allocator.
pub fn commandStateIdentity(
    arena: Allocator,
    command: command_admission.CommandContext,
) ![]const u8 {
    // Both modes name the shell profile, so a rule saved for one profile
    // never covers a run whose startup files differ.
    const identity = switch (command.execution_mode) {
        .captured => try command_environment.permissionCommandIdentity(
            arena,
            command.environment,
            command.command,
        ),
        .tty => try command_environment.ttyPermissionCommandIdentity(
            arena,
            command.environment,
            command.command,
        ),
    };
    return wrapPlacementIdentity(arena, &command, identity);
}

/// Wraps `identity` with `command`'s placement prefix when non-local; returned
/// bytes live in `arena`.
noinline fn wrapPlacementIdentity(
    arena: Allocator,
    command: *const command_admission.CommandContext,
    identity: []const u8,
) ![]const u8 {
    if (command.placement == .local) return identity;
    return command_environment.placementPermissionCommandIdentity(
        arena,
        command.placement,
        command.placement_profile,
        placementDestination(command.*),
        identity,
    );
}

/// The project a placed command's grant names (spec A1). A built-in launch names
/// its project. No launch yet means remote setup has not run, so the grant names
/// `setup`. A third-party provider has a launch with no built-in section, so it
/// names `provider`.
fn placementDestination(command: command_admission.CommandContext) command_environment.Destination {
    const placed_launch = command.sandbox orelse return .setup;
    const built_in = placed_launch.builtin orelse return .provider;
    return .{ .project = built_in.project_id };
}

/// Mode field for `session_permission_state.commandKeyV2`. Carried as its own
/// length-prefixed key field so raw shell command text can never collide with
/// monitor keys, while plain captured runs keep the
/// existing `"foreground"` mode so saved keys stay readable (`RULES.md` H2).
fn commandStateMode(
    arena: Allocator,
    command: command_admission.CommandContext,
) ![]const u8 {
    return switch (if (experiment_build.included) command.monitor_kind else command_environment.MonitorKind.none) {
        .none => switch (command.execution_mode) {
            .captured => "foreground",
            .tty => "tty",
        },
        .stream => "monitor-stream",
        .scheduled => fmt_rt.allocPrint(arena, "monitor-scheduled:{s}", .{command.monitor_every orelse ""}),
    };
}

noinline fn commandKeyWithIdentity(
    arena: Allocator,
    command: *const command_admission.CommandContext,
    identity: []const u8,
    mode: []const u8,
) !session_permission_state.RuleKey {
    return session_permission_state.commandKeyV2(
        arena,
        identity,
        command.resolved_cwd,
        mode,
        command_admission.osTagName(command.target_os),
    );
}

pub fn commandStateKeyForContext(
    arena: Allocator,
    command: command_admission.CommandContext,
) !session_permission_state.RuleKey {
    const command_identity = try commandStateIdentity(arena, command);
    const mode = try commandStateMode(arena, command);
    return commandKeyWithIdentity(arena, &command, command_identity, mode);
}

/// Cross-profile saved deny key with `@fx-any-env:` inside placement and an
/// `"any-env:"` mode prefix. `unprofiled` must come from
/// `unprofiledCommandContext` (`execution_mode == .captured`); bytes live in `arena`.
noinline fn unprofiledCommandDenyKey(
    arena: Allocator,
    unprofiled: *const command_admission.CommandContext,
) !session_permission_state.RuleKey {
    const base = try command_environment.anyEnvironmentPermissionCommandIdentity(
        arena,
        unprofiled.command,
    );
    const identity = try wrapPlacementIdentity(arena, unprofiled, base);
    const mode: []const u8 = if (comptime experiment_build.included)
        try std.mem.concat(arena, u8, &.{ "any-env:", try commandStateMode(arena, unprofiled.*) })
    else
        "any-env:foreground";
    return commandKeyWithIdentity(arena, unprofiled, identity, mode);
}

/// Read-only legacy context for `command`, keyed by command text alone as a
/// captured run with no profile or shell. Stays unguarded for `.clean` and
/// `.user` so pre-existing legacy denies saved before keys named the profile
/// remain enforced, and returns null for `.legacy` and `.workspace_clean`
/// matching prior behavior (`RULES.md` H2). New remembered denies write under
/// `unprofiledCommandDenyKey` instead.
fn unprofiledCommandContext(command: command_admission.CommandContext) ?command_admission.CommandContext {
    return switch (command.environment) {
        .clean, .user => blk: {
            var unprofiled = command;
            unprofiled.environment = .legacy;
            unprofiled.execution_mode = .captured;
            break :blk unprofiled;
        },
        .legacy, .workspace_clean => null,
    };
}

/// Whether `state` holds a saved deny for the run `command`, under any key of
/// `savedRunDenyKeys`. Admission and a scheduled monitor's recheck both decide
/// with it, so deny wins on both.
pub fn savedRunDeny(
    arena: Allocator,
    state: session_permission_state.State,
    command: command_admission.CommandContext,
) Allocator.Error!bool {
    for (try savedRunDenyKeys(arena, command)) |key| {
        if (session_permission_state.decide(state, key) == .deny) return true;
    }
    return false;
}

/// The keys a saved deny refuses the run `command` under, in the order
/// `savedRunDeny` checks them. A monitor's run has its plain-run keys first, so
/// a saved deny on the underlying shell command stops it, then its own; each
/// run has its key and its key with no profile, which rules saved before keys
/// named the shell profile and remembered denies have
/// (`unprofiledCommandContext`). A key fx can't build, such as one for a
/// command too long to name, can hold no saved rule and is left out, as in
/// admission.
fn savedRunDenyKeys(
    arena: Allocator,
    command: command_admission.CommandContext,
) Allocator.Error![]const session_permission_state.RuleKey {
    var keys: std.ArrayList(session_permission_state.RuleKey) = .empty;
    if (command.monitor_kind != .none) {
        var plain = command;
        plain.monitor_kind = .none;
        plain.monitor_every = null;
        try appendCommandDenyKeys(arena, &keys, &plain);
    }
    try appendCommandDenyKeys(arena, &keys, &command);
    return keys.items;
}

noinline fn appendCommandDenyKeys(
    arena: Allocator,
    keys: *std.ArrayList(session_permission_state.RuleKey),
    command: *const command_admission.CommandContext,
) Allocator.Error!void {
    try appendCommandDenyKey(arena, keys, command, false);
    if (unprofiledCommandContext(command.*)) |unprofiled| {
        try appendCommandDenyKey(arena, keys, &unprofiled, true);
        try appendCommandDenyKey(arena, keys, &unprofiled, false);
    }
}

noinline fn appendCommandDenyKey(
    arena: Allocator,
    keys: *std.ArrayList(session_permission_state.RuleKey),
    command: *const command_admission.CommandContext,
    any_env: bool,
) Allocator.Error!void {
    const result = if (any_env)
        unprofiledCommandDenyKey(arena, command)
    else
        commandStateKeyForContext(arena, command.*);
    const key = result catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
        error.InvalidPermissionIdentity => return,
    };
    try keys.append(arena, key);
}

fn structuredToolStateKey(
    arena: Allocator,
    tool_name: []const u8,
    arguments_json: []const u8,
    targets: []const permissions.PermissionCallTarget,
) !session_permission_state.RuleKey {
    var canonical: std.Io.Writer.Allocating = .init(arena);
    defer canonical.deinit();
    try writeIdentityField(&canonical.writer, "fx-permission-state-v1");
    try writeIdentityField(&canonical.writer, tool_name);
    try writeIdentityField(&canonical.writer, arguments_json);
    for (targets) |target| {
        try writeIdentityField(&canonical.writer, target.role);
        try writeIdentityField(&canonical.writer, target.path);
    }
    const bytes = try canonical.toOwnedSlice();
    return session_permission_state.RuleKey.init(.structured_tool, bytes);
}

/// Whether `state` holds an active saved `.deny` for `tool_name` covering
/// `target_abs`. Fails closed (returns true) if any active `.structured_tool`
/// `.deny` cannot be decoded with this owner's `structuredToolStateKey` format.
fn savedStructuredToolDeniesTarget(
    state: session_permission_state.State,
    tool_name: []const u8,
    target_abs: []const u8,
) bool {
    for (state.rules.items) |rule| {
        if (rule.decision != .deny or rule.key.kind != .structured_tool) continue;
        if (session_permission_state.decide(state, rule.key) != .deny) continue;
        switch (matchStructuredToolTarget(rule.key.canonical, tool_name, target_abs)) {
            .matched, .unreadable => return true,
            .not_matched => {},
        }
    }
    return false;
}

/// Whether `state` holds an active saved `.deny` for a file mutation
/// (`tool_name`) targeting `target_abs`. Fails closed (returns true) if any
/// active `.file_mutation` `.deny` cannot be decoded with
/// `permissionStateKeyForPreparedFileMutation`'s format.
fn savedFileMutationDeniesTarget(
    state: session_permission_state.State,
    tool_name: []const u8,
    target_abs: []const u8,
) bool {
    for (state.rules.items) |rule| {
        if (rule.decision != .deny or rule.key.kind != .file_mutation) continue;
        if (session_permission_state.decide(state, rule.key) != .deny) continue;
        switch (matchFileMutationTarget(rule.key.canonical, tool_name, target_abs)) {
            .matched, .unreadable => return true,
            .not_matched => {},
        }
    }
    return false;
}

fn matchFileMutationTarget(
    canonical: []const u8,
    tool_name: []const u8,
    target_abs: []const u8,
) StructuredTargetMatch {
    var cursor: usize = 0;
    const version = readIdentityField(canonical, &cursor) orelse return .unreadable;
    if (!std.mem.eql(u8, version, "fx-permission-state-file-v1")) return .unreadable;
    const saved_tool = readIdentityField(canonical, &cursor) orelse return .unreadable;
    _ = readIdentityField(canonical, &cursor) orelse return .unreadable; // arguments_hash
    const saved_target = readIdentityField(canonical, &cursor) orelse return .unreadable;
    return if (std.mem.eql(u8, saved_tool, tool_name) and std.mem.eql(u8, saved_target, target_abs))
        .matched
    else
        .not_matched;
}

const StructuredTargetMatch = enum { matched, not_matched, unreadable };

fn matchStructuredToolTarget(
    canonical: []const u8,
    tool_name: []const u8,
    target_abs: []const u8,
) StructuredTargetMatch {
    var cursor: usize = 0;
    const version = readIdentityField(canonical, &cursor) orelse return .unreadable;
    if (!std.mem.eql(u8, version, "fx-permission-state-v1")) return .unreadable;
    const saved_tool = readIdentityField(canonical, &cursor) orelse return .unreadable;
    _ = readIdentityField(canonical, &cursor) orelse return .unreadable; // arguments_json
    const tool_matches = std.mem.eql(u8, saved_tool, tool_name);
    const is_dir_root_tool = std.mem.eql(u8, tool_name, "glob_files");
    var found = false;
    while (cursor < canonical.len) {
        const role = readIdentityField(canonical, &cursor) orelse return .unreadable;
        const path = readIdentityField(canonical, &cursor) orelse return .unreadable;
        if (tool_matches and std.mem.eql(u8, role, "target")) {
            if (std.mem.eql(u8, path, target_abs) or
                (is_dir_root_tool and pathing.pathInside(path, target_abs)))
            {
                found = true;
            }
        }
    }
    return if (found) .matched else .not_matched;
}

fn readIdentityField(bytes: []const u8, cursor: *usize) ?[]const u8 {
    if (bytes.len - cursor.* < @sizeOf(u64)) return null;
    const len_u64 = std.mem.readInt(u64, bytes[cursor.*..][0..@sizeOf(u64)], .big);
    cursor.* += @sizeOf(u64);
    const len = std.math.cast(usize, len_u64) orelse return null;
    if (bytes.len - cursor.* < len) return null;
    const field = bytes[cursor.* .. cursor.* + len];
    cursor.* += len;
    return field;
}

/// Whether `state` holds a saved deny for the monitor reminder started with
/// `arguments_json`, decided as admission decides a saved rule for a call:
/// out of memory is returned, so the check fails closed, and arguments that
/// name no key, such as ones too long for a saved rule, have no saved rule.
pub fn savedReminderDeny(
    arena: Allocator,
    state: session_permission_state.State,
    workspace_root: []const u8,
    arguments_json: []const u8,
) Allocator.Error!bool {
    const key = monitorReminderStateKey(arena, workspace_root, arguments_json) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
        else => return false,
    };
    return session_permission_state.decide(state, key) == .deny;
}

/// Builds the exact saved-session rule key for a monitor reminder start call
/// (`permission = monitor`, `target_kind = .none`), sharing `structuredToolStateKey`
/// with `permissionStateKeyForCall` so admission and runtime re-checks cannot drift.
pub fn monitorReminderStateKey(
    arena: Allocator,
    workspace_root: []const u8,
    arguments_json: []const u8,
) !session_permission_state.RuleKey {
    var targets = try permissions.permissionTargetsForCall(
        arena,
        workspace_root,
        .{ .id = "", .name = "monitor", .arguments_json = arguments_json },
        .none,
    );
    defer targets.deinit(arena);
    return structuredToolStateKey(arena, "monitor", arguments_json, targets.items);
}

pub fn permissionStateKeyForCall(
    input: Input,
    arena: Allocator,
    call: ToolCall,
) !session_permission_state.RuleKey {
    if (file_mutation_contract.isToolName(call.name)) {
        return error.PreparedFileMutationRequired;
    }
    if (builtin_tools_built and try isRunCommandCall(input, arena, call)) {
        const command = try runCommandContext(input, arena, call);
        return commandStateKeyForContext(arena, command);
    }

    var targets = try permissionTargetsForCall(input, arena, call);
    defer targets.deinit(arena);
    return structuredToolStateKey(arena, call.name, call.arguments_json, targets.items);
}

/// A saved session rule's key for an MCP tool named `name`: its call's
/// name, its arguments, and `target`, as `permissionStateKeyForCall` writes
/// for a call of `name` whose target is `target`.
fn mcpStateKey(arena: Allocator, name: []const u8, arguments_json: []const u8, target: []const u8) !session_permission_state.RuleKey {
    var canonical: std.Io.Writer.Allocating = .init(arena);
    defer canonical.deinit();
    try writeIdentityField(&canonical.writer, "fx-permission-state-v1");
    try writeIdentityField(&canonical.writer, name);
    try writeIdentityField(&canonical.writer, arguments_json);
    try writeIdentityField(&canonical.writer, "target");
    try writeIdentityField(&canonical.writer, target);
    return session_permission_state.RuleKey.init(.structured_tool, try canonical.toOwnedSlice());
}

const McpSavedDecision = enum { allow, deny, ask, unresolved };

/// What the saved session rules decide for an MCP call, by the matcher of
/// its rules. Each of its two names has its own key, checked on its own, and
/// they decide in one order: a saved deny under either denies; else a saved
/// allow under the alias, which names one tool, allows; else a saved allow
/// under the permission name alone asks. A key fx can't build, such as one over
/// `session_permission_state.max_identity_bytes`, can hold no saved rule, so
/// it neither allows nor hides the other key's rule. When neither key can be
/// built and the session has saved rules, the error stands and admission
/// refuses the call. An open keys on `toolbox` with either name as its
/// target.
fn mcpSavedDecision(arena: Allocator, call: ToolCall, state: session_permission_state.State, names: permissions.McpNames) !McpSavedDecision {
    const open = call.toolbox_lookup != null;
    const same = std.mem.eql(u8, names.alias, names.permission);
    const candidates = [_]struct { name: []const u8, on_alias: bool }{
        .{ .name = names.alias, .on_alias = true },
        .{ .name = names.permission, .on_alias = false },
    };
    var built: usize = 0;
    var last_error: anyerror = error.InvalidPermissionIdentity;
    var allowed = false;
    var asked = false;
    for (candidates[0..if (same) 1 else 2]) |candidate| {
        const key = mcpStateKey(arena, if (open) call.name else candidate.name, call.arguments_json, candidate.name) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
            else => {
                last_error = err;
                continue;
            },
        };
        built += 1;
        switch (session_permission_state.decide(state, key)) {
            .deny => return .deny,
            // A saved key is one exact name, never a wildcard.
            .allow => if (permissions.mcpAllowStands(candidate.on_alias, !candidate.on_alias, true)) {
                allowed = true;
            } else {
                asked = true;
            },
            .unresolved => {},
        }
    }
    if (built == 0 and state.rules.items.len > 0) return last_error;
    if (allowed) return .allow;
    return if (asked) .ask else .unresolved;
}

pub const PreparedPermissionStateAction = struct {
    key: session_permission_state.RuleKey,
    /// The key a remembered deny saves under. For a command run in a clean or
    /// user profile, captured or in a terminal, it names no profile, shell, or
    /// mode, so the deny refuses the command in every profile, with any shell,
    /// and in both modes (`savedRunDeny`); an allow stays bound to the
    /// profile, shell, and mode it was given for.
    deny_key: session_permission_state.RuleKey,
    /// The keys a saved deny refuses this action under (`savedRunDenyKeys`),
    /// empty for an action that is not a command run.
    deny_keys: []const session_permission_state.RuleKey = &.{},
    display_identity: []const u8,

    pub fn keyFor(self: PreparedPermissionStateAction, decision: session_permission_state.Decision) session_permission_state.RuleKey {
        return if (decision == .deny) self.deny_key else self.key;
    }
};

pub fn preparePermissionStateAction(
    input: Input,
    arena: Allocator,
    call: ToolCall,
) !PreparedPermissionStateAction {
    if (!file_mutation_contract.isToolName(call.name)) {
        const request = try interactivePermissionRequest(input, arena, call, null);
        const key = try permissionStateKeyForCall(input, arena, call);
        var deny_key = key;
        var deny_keys: []const session_permission_state.RuleKey = &.{};
        if (builtin_tools_built and try isRunCommandCall(input, arena, call)) {
            const command = try runCommandContext(input, arena, call);
            var deny_key_kind: []const u8 = "exact";
            if (unprofiledCommandContext(command)) |unprofiled| {
                deny_key = try unprofiledCommandDenyKey(arena, &unprofiled);
                deny_key_kind = "any_env";
            }
            debug_trace.logf(
                "permission",
                "event=perm_identity.deny_key v=1 env={t} placement={t} kind={s}",
                .{ command.environment, command.placement, deny_key_kind },
            );
            deny_keys = try savedRunDenyKeys(arena, command);
        }
        return .{
            .key = key,
            .deny_key = deny_key,
            .deny_keys = deny_keys,
            .display_identity = try arena.dupe(u8, request.label),
        };
    }

    var prepared_call = switch (try prepareFileMutationCall(arena, call, .{
        .tool_registry = input.tool_registry,
        .workspace_root = input.workspace_root,
        .access_scope = input.access_scope,
    })) {
        .prepared => |prepared| prepared,
        // A host tool that reuses a reserved name never reaches this site
        // through the file-mutation contract; treat it as unpreparable.
        .not_file_mutation => return error.PermissionStatePreparationFailed,
        .tool_failure => return error.PermissionStatePreparationFailed,
    };
    defer prepared_call.deinit(arena);
    const preflight = try preflightPreparedFileMutation(arena, call, &prepared_call, .{
        .tool_registry = input.tool_registry,
        .workspace_root = input.workspace_root,
        .access_scope = input.access_scope,
        .permission_rules = input.permission_rules,
        .permission_mode = .ask,
        .can_prompt = true,
        .prepare_permission_identity = true,
    });
    const authorization = switch (preflight) {
        .allowed, .prompt, .permission_required => |authorization| authorization,
        .policy_denied => return error.PermissionStatePreparationDenied,
        .tool_failure => return error.PermissionStatePreparationFailed,
    };
    const prepared = authorization.prepared orelse
        return error.PermissionStatePreparationFailed;
    const key = try permissionStateKeyForPreparedFileMutation(arena, prepared);
    return .{
        .key = key,
        .deny_key = key,
        .display_identity = try filePermissionStateDisplay(arena, prepared),
    };
}

fn permissionStateKeyForPreparedFileMutation(
    arena: Allocator,
    prepared: file_mutation_contract.PreparedFileMutation,
) !session_permission_state.RuleKey {
    var canonical: std.Io.Writer.Allocating = .init(arena);
    defer canonical.deinit();
    try writeIdentityField(&canonical.writer, "fx-permission-state-file-v1");
    try writeIdentityField(&canonical.writer, prepared.tool_name);
    try writeIdentityField(&canonical.writer, &prepared.arguments_hash);
    try writeIdentityField(&canonical.writer, prepared.target_path);
    try writeIdentityField(&canonical.writer, @tagName(prepared.kind));
    switch (prepared.preimage) {
        .absent => try writeIdentityField(&canonical.writer, "preimage-absent"),
        .present => |preimage| {
            try writeIdentityField(&canonical.writer, "preimage-present");
            try writeIdentityField(&canonical.writer, &preimage.content_hash);
        },
    }
    var after_hash: types.ContentHash = undefined;
    std.crypto.hash.sha2.Sha256.hash(prepared.after_content, &after_hash, .{});
    try writeIdentityField(&canonical.writer, &after_hash);
    for (prepared.policy_targets.items) |target| {
        try writeIdentityField(
            &canonical.writer,
            prepared.policy_targets.canonical_target_path[0..target.path_end],
        );
        try writeIdentityField(&canonical.writer, @tagName(target.kind));
        try writeIdentityField(&canonical.writer, @tagName(target.disposition));
        if (target.expected_identity) |identity| {
            try writeIdentityU64(&canonical.writer, identity.device);
            try writeIdentityU64(&canonical.writer, identity.inode);
            try writeIdentityField(&canonical.writer, @tagName(identity.kind));
        } else {
            try writeIdentityField(&canonical.writer, "identity-absent");
        }
    }
    const bytes = try canonical.toOwnedSlice();
    return session_permission_state.RuleKey.init(.file_mutation, bytes);
}

fn filePermissionStateDisplay(
    arena: Allocator,
    prepared: file_mutation_contract.PreparedFileMutation,
) ![]const u8 {
    var after_hash: types.ContentHash = undefined;
    std.crypto.hash.sha2.Sha256.hash(prepared.after_content, &after_hash, .{});
    const after_hex = std.fmt.bytesToHex(after_hash[0..8].*, .lower);
    return switch (prepared.preimage) {
        .absent => try fmt_rt.allocPrint(
            arena,
            "{s} {s} preimage=absent after={s}",
            .{ prepared.tool_name, prepared.display_path, &after_hex },
        ),
        .present => |preimage| blk: {
            const before_hex = std.fmt.bytesToHex(
                preimage.content_hash[0..8].*,
                .lower,
            );
            break :blk try fmt_rt.allocPrint(
                arena,
                "{s} {s} preimage={s} after={s}",
                .{ prepared.tool_name, prepared.display_path, &before_hex, &after_hex },
            );
        },
    };
}

fn writeIdentityU64(writer: *std.Io.Writer, value: u64) !void {
    var bytes: [@sizeOf(u64)]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .big);
    try writeIdentityField(writer, &bytes);
}

fn writeIdentityField(writer: *std.Io.Writer, value: []const u8) !void {
    const value_len = std.math.cast(u64, value.len) orelse
        return error.InvalidPermissionIdentity;
    var length: [@sizeOf(u64)]u8 = undefined;
    std.mem.writeInt(u64, &length, value_len, .big);
    try writer.writeAll(&length);
    try writer.writeAll(value);
}

fn interactivePermissionRequest(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    label_override: ?[]const u8,
) !permission_request.PermissionRequest {
    if (builtin_tools_built and try isRunCommandCall(input, arena, call)) {
        const context = try runCommandContext(input, arena, call);
        if (label_override) |label| {
            return .{
                .label = label,
                .amendment_allowed = true,
            };
        }
        const monitor_kind = if (experiment_build.included) context.monitor_kind else command_environment.MonitorKind.none;
        const label = switch (monitor_kind) {
            .none => try tool_presentation.formatRunCommandPermissionLabel(
                arena,
                context.command,
            ),
            .stream => try formatMonitorCommandLabel(arena, "monitor.stream", null, context.command),
            .scheduled => try formatMonitorCommandLabel(arena, "monitor.scheduled", context.monitor_every orelse "", context.command),
        };
        const explanation = if (comptime !experiment_build.included) null else try monitorCommandExplanation(arena, context);
        return .{
            .label = label,
            .explanation = explanation,
            .command = try command_environment.formatApprovalCommand(
                arena,
                context.environment,
                context.command,
            ),
            .amendment_allowed = true,
            // Only a plain run's label ends with fx's risk note.
            .risk_note = if (monitor_kind == .none)
                try tool_presentation.commandApprovalRiskNote(arena, "shell", context.command)
            else
                null,
        };
    }
    if (experiment_build.included and builtin_tools_built and label_override == null and try isMonitorReminderStart(arena, call)) {
        const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
        const every_raw = tool_args.nullablePlaceholderStringArg(args, "every") orelse "";
        const every = std.mem.trim(u8, every_raw, " \t\r\n");
        const prompt_raw = tool_args.nullablePlaceholderStringArg(args, "prompt") orelse "";
        if (every.len > 0) {
            const encoded_every = try text_utils.encodeTerminalSafeInline(arena, every, 64);
            const encoded_prompt = try text_utils.encodeTerminalSafeInline(arena, prompt_raw, diff_mod.max_encoded_label_bytes);
            const label = try fmt_rt.allocPrint(arena, "monitor.reminder {s} {s}", .{ encoded_every.bytes, encoded_prompt.bytes });
            const explanation = try fmt_rt.allocPrint(arena, "Sends this reminder every {s} until it is stopped or reaches 100 events.", .{encoded_every.bytes});
            return .{
                .label = label,
                .explanation = explanation,
            };
        }
    }
    const tool_arguments_preview = if (try isAvailableDynamicTool(input, call.name)) blk: {
        const redacted = try execution_memory.redactToolArgumentsJson(arena, call.name, call.arguments_json);
        const encoded = try text_utils.encodeTerminalSafe(
            arena,
            redacted,
            permission_request.max_tool_arguments_preview_bytes,
        );
        break :blk encoded.bytes;
    } else null;
    const named = try tool_mcp_runtime.withToolName(input.mcp_runtime, arena, call);
    const label: tool_presentation.PermissionLabel = if (label_override) |text|
        .{ .text = text }
    else
        try tool_presentation.formatPermissionLabelWithRiskNote(arena, input.tool_registry, named);
    return .{
        .label = label.text,
        .risk_note = label.risk_note,
        .tool_arguments_preview = tool_arguments_preview,
        .mcp_tool = permission_request.boundedMcpToolName(named.mcp_tool),
    };
}

fn formatMonitorCommandLabel(
    arena: Allocator,
    prefix: []const u8,
    every: ?[]const u8,
    command: []const u8,
) ![]const u8 {
    const encoded = try text_utils.encodeTerminalSafeInline(arena, command, diff_mod.max_encoded_label_bytes);
    if (every) |cadence| {
        return arena.print("{s} {f} {s}", .{ prefix, text_utils.terminalSafe(cadence), encoded.bytes });
    }
    return fmt_rt.allocPrint(arena, "{s} {s}", .{ prefix, encoded.bytes });
}

fn monitorCommandExplanation(
    arena: Allocator,
    context: command_admission.CommandContext,
) !?[]const u8 {
    return switch (context.monitor_kind) {
        .none => null,
        .stream => if (context.monitor_until) |until| blk: {
            const encoded = try text_utils.encodeTerminalSafeInline(arena, until, 64);
            break :blk try fmt_rt.allocPrint(
                arena,
                "Runs in the background as a monitor until a line matches \"{s}\", or until it ends, is stopped, or reaches 100 events.",
                .{encoded.bytes},
            );
        } else try arena.dupe(u8, "Runs in the background as a monitor until it ends, is stopped, or reaches 100 events."),
        .scheduled => blk: {
            const cadence = context.monitor_every orelse "";
            if (context.monitor_until) |until| {
                const encoded = try text_utils.encodeTerminalSafeInline(arena, until, 64);
                break :blk try arena.print(
                    "Runs every {f} until a line matches \"{s}\", or until it is stopped, ends, or reaches 100 events.",
                    .{ text_utils.terminalSafe(cadence), encoded.bytes },
                );
            }
            break :blk try arena.print(
                "Runs every {f} until it is stopped, ends, or reaches 100 events.",
                .{text_utils.terminalSafe(cadence)},
            );
        },
    };
}

fn formatVisionPathPermissionLabel(
    arena: Allocator,
    authority: command_admission.VisionPathExecutionAuthority,
) ![]const u8 {
    var label_len: usize = "vision ".len;
    for (authority.targets, 0..) |target, index| {
        if (index > 0) label_len = std.math.add(usize, label_len, ", ".len) catch
            return error.RequestProjectionTooLarge;
        label_len = std.math.add(usize, label_len, target.canonical_path.len) catch
            return error.RequestProjectionTooLarge;
        if (label_len > diff_mod.max_encoded_label_bytes) {
            return error.RequestProjectionTooLarge;
        }
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    try out.writer.writeAll("vision ");
    for (authority.targets, 0..) |target, index| {
        if (index > 0) try out.writer.writeAll(", ");
        try out.writer.print("{f}", .{text_utils.terminalSafe(target.canonical_path)});
    }
    if (out.written().len > diff_mod.max_encoded_label_bytes) {
        return error.RequestProjectionTooLarge;
    }
    return try out.toOwnedSlice();
}

fn noninteractivePermissionRequired(call: ToolCall, reason: []const u8) ToolPermissionDecision {
    debug_trace.logf(
        "core",
        "tool permission unavailable mode=headless approval_required=true reason={s} tool={s}",
        .{ reason, call.name },
    );
    return .permission_required;
}

const supported_shells_text = blk: {
    const names = @typeInfo(shell_resolver.ShellKind).@"enum".field_names;
    var text: []const u8 = "";
    for (names, 0..) |name, index| {
        if (index > 0) text = text ++ ", ";
        text = text ++ name;
    }
    break :blk text;
};

fn shellResolutionFailureMessageTexts(
    arena: Allocator,
    call: ToolCall,
    err: anyerror,
) !?model_context_encoding.ModelAndDisplay {
    const headline = switch (err) {
        error.UnsupportedShell => "Unsupported shell",
        error.RelativeShellPath => "Shell path must be absolute",
        error.MissingLoginShell => return .{ .model = try fmt_rt.allocPrint(
            arena,
            "Missing login shell; supported shells: {s}",
            .{supported_shells_text},
        ) },
        else => return null,
    };
    if (try shellPathForFailureMessage(arena, call)) |shell_path| {
        return try model_context_encoding.formatModelAndDisplay(
            arena,
            "{s} \"{f}\"; supported shells: {s}",
            .{ headline, model_context_encoding.scalar(shell_path), supported_shells_text },
        );
    }
    return .{ .model = try fmt_rt.allocPrint(
        arena,
        "{s}; supported shells: {s}",
        .{ headline, supported_shells_text },
    ) };
}

/// A decoder can accept arguments that the permission check cannot judge,
/// and a direct caller of admission may not run the decoder at all. Such a
/// call is refused, never approved, and the turn goes on.
const invalid_tool_arguments_failure = "The tool arguments are not valid for this call.";

/// Whether `err` means admission could not read the call's arguments: text
/// that is not one JSON object (std.json's errors from
/// `tool_args.parseToolArgsObject`), a missing or wrong field, an object
/// argument written as text that holds no object, or a shell profile fx does not have.
fn isInvalidToolArgumentsError(err: anyerror) bool {
    return switch (err) {
        error.InvalidToolArguments,
        error.SyntaxError,
        error.UnexpectedEndOfInput,
        error.DuplicateField,
        error.InvalidCompositeArgument,
        error.InvalidCommandProfile,
        => true,
        else => false,
    };
}

const duplicate_vision_path_failure = "Vision paths must reference different files; two paths resolve to the same file.";
/// Follows the cause of a failed path lookup on macOS, where a file that is only in cloud storage fails with an
/// error that Zig does not name.
const cloud_storage_hint = io_mod.dataless_policy.lookup_hint;

test "a target failure text never names a null placeholder cwd as the path" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    // The shell drops a null placeholder cwd and runs in the workspace.
    const call = ToolCall{ .id = "call-1", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"ls\",\"cwd\":\"null\"}" };
    const failure = (try permissionTargetResolutionFailureMessageTexts(arena_state.allocator(), call, error.FileNotFound)) orelse
        return error.TestExpectedFailureText;
    try std.testing.expectEqualStrings("Path not found", failure.model);
}

test "the shared permission-target failure text refuses a duplicate Vision path for every caller" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const call = ToolCall{ .id = "call-1", .name = "vision", .arguments_json = "{\"paths\":[\"logo.png\",\"./logo.png\"]}" };
    const failure = (try permissionTargetResolutionFailureMessageTexts(arena_state.allocator(), call, error.DuplicateVisionPath)) orelse
        return error.TestExpectedFailureText;
    try std.testing.expectEqualStrings(duplicate_vision_path_failure, failure.model);
}

test "the cloud hint follows the main target failure text on macOS only" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const call = ToolCall{ .id = "call-1", .name = "write_file", .arguments_json = "{\"path\":\"note.txt\",\"content\":\"x\"}" };
    const permission = (try permissionTargetResolutionFailureMessageTexts(alloc, call, error.Unexpected)) orelse return error.TestExpectedFailureText;
    const target = try targetFailureText(std.testing.allocator, .filesystem_unavailable, "note.txt");
    defer std.testing.allocator.free(target);
    if (builtin.target.os.tag == .macos) {
        try std.testing.expectEqualStrings("Cannot resolve path \"note.txt\": Unexpected. It" ++ cloud_storage_hint, permission.model);
        try std.testing.expectEqualStrings("file mutation target resolution failed: filesystem_unavailable. \"note.txt\"" ++ cloud_storage_hint, target);
    } else {
        try std.testing.expectEqualStrings("Cannot resolve path \"note.txt\": Unexpected", permission.model);
        try std.testing.expectEqualStrings("file mutation target resolution failed: filesystem_unavailable", target);
    }
}

pub fn permissionTargetResolutionFailureMessageTexts(
    arena: Allocator,
    call: ToolCall,
    err: anyerror,
) !?model_context_encoding.ModelAndDisplay {
    if (try shellResolutionFailureMessageTexts(arena, call, err)) |msg| return msg;
    // Vision's decoder refuses paths with the same text. Paths with different
    // text, such as `logo.png` and `./logo.png`, are found only when the
    // permission check resolves them to the same file.
    if (err == error.DuplicateVisionPath) return .{ .model = try arena.dupe(u8, duplicate_vision_path_failure) };
    if (isInvalidToolArgumentsError(err)) return .{ .model = try arena.dupe(u8, invalid_tool_arguments_failure) };
    const reason: ?[]const u8 = switch (err) {
        error.FileNotFound => "Path not found",
        error.NotDir => "Path is not a directory",
        error.AccessDenied, error.PermissionDenied => "Access denied for path",
        error.PathOutsideWorkspace => "Path is outside the workspace",
        error.SymLinkLoop,
        error.NameTooLong,
        error.BadPathName,
        error.InputOutput,
        error.HomeNotSet,
        error.InvalidPath,
        error.WorkspaceUnavailable,
        error.Unexpected,
        => null,
        else => return null,
    };
    const path_arg = try targetPathForFailureMessage(arena, call);
    if (reason) |text| {
        return if (path_arg) |path|
            try model_context_encoding.formatModelAndDisplay(arena, "{s}: {f}", .{ text, model_context_encoding.scalar(path) })
        else
            .{ .model = try arena.dupe(u8, text) };
    }
    const hint = if (builtin.target.os.tag == .macos and err == error.Unexpected) ". It" ++ cloud_storage_hint else "";
    return if (path_arg) |path|
        try model_context_encoding.formatModelAndDisplay(arena, "Cannot resolve path \"{f}\": {s}{s}", .{ model_context_encoding.scalar(path), @errorName(err), hint })
    else
        .{ .model = try fmt_rt.allocPrint(arena, "Cannot resolve tool target path: {s}{s}", .{ @errorName(err), hint }) };
}

fn shellPathForFailureMessage(arena: Allocator, call: ToolCall) !?[]const u8 {
    const raw = tool_args.parseToolArgsObject(arena, call.arguments_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const args = (try tool_args.unwrapRequest(arena, raw)) orelse raw;
    const shell = explicitTtyShell(arena, args) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    } orelse return null;
    return switch (shell) {
        .executable => |value| if (value.path.len > 0) value.path else null,
        .user_login => null,
    };
}

/// A `cwd` that is a null placeholder means the workspace, as the shell
/// drops it before it runs, so it names no path.
fn failurePathArg(args: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, key, "cwd")) return tool_args.nullablePlaceholderStringArg(args, key);
    return tool_args.optionalStringArg(args, key);
}

/// Best-effort extraction of the path the caller asked for, so the failure
/// names the exact argument the model can correct. Falls back to no path when
/// the arguments do not carry one; the base message still applies. File tools
/// resolve their `path` argument, command tools resolve `cwd`; each prefers
/// its own key so a stray extra key cannot misname the argument that failed.
fn targetPathForFailureMessage(arena: Allocator, call: ToolCall) !?[]const u8 {
    const raw = tool_args.parseToolArgsObject(arena, call.arguments_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const args = (try tool_args.unwrapRequest(arena, raw)) orelse raw;
    const is_file_tool = permissions.allowsExternalPath(call.name);
    const primary_key: []const u8 = if (is_file_tool) "path" else "cwd";
    const secondary_key: []const u8 = if (is_file_tool) "cwd" else "path";
    if (failurePathArg(args, primary_key)) |primary| {
        if (primary.len > 0) return primary;
    }
    if (failurePathArg(args, secondary_key)) |secondary| {
        if (secondary.len > 0) return secondary;
    }
    return null;
}

fn permissionTargetsForCall(input: Input, arena: Allocator, call: ToolCall) !permissions.PermissionCallTargets {
    if (call.toolbox_lookup) |lookup| {
        const items = try arena.alloc(permissions.PermissionCallTarget, 1);
        items[0] = .{ .role = "target", .path = try arena.dupe(u8, lookup.target) };
        return .{ .items = items };
    }
    if (call.mcp_permission) |permission| {
        const items = try arena.alloc(permissions.PermissionCallTarget, 1);
        items[0] = .{ .role = "target", .path = try arena.dupe(u8, permission.name) };
        return .{ .items = items };
    }
    if (try isAvailableDynamicTool(input, call.name)) {
        const items = try arena.alloc(permissions.PermissionCallTarget, 1);
        items[0] = .{ .role = "target", .path = try arena.dupe(u8, call.name) };
        return .{ .items = items };
    }
    if (registeredWebSearchTarget(input, call.name)) |target_name| {
        const items = try arena.alloc(permissions.PermissionCallTarget, 1);
        errdefer arena.free(items);
        items[0] = .{
            .role = "target",
            .path = try arena.dupe(u8, target_name),
        };
        return .{ .items = items };
    }
    const tool = registeredTool(input, call.name) orelse return error.UnsupportedTool;
    if (builtin_tools_built and try isRunCommandCall(input, arena, call)) {
        const items = try arena.alloc(permissions.PermissionCallTarget, 1);
        errdefer arena.free(items);
        items[0] = .{
            .role = "target",
            .path = try commandPermissionTarget(input, arena, call),
        };
        return .{ .items = items };
    }
    // A host tool that reuses a reserved file-mutation name has no typed
    // mutation target; its permission target is its own name.
    if (tool.executor_kind == .host) {
        const items = try arena.alloc(permissions.PermissionCallTarget, 1);
        errdefer arena.free(items);
        items[0] = .{ .role = "target", .path = try arena.dupe(u8, call.name) };
        return .{ .items = items };
    }
    var permission_call = call;
    if (std.mem.eql(u8, permission_call.name, "shell")) {
        permission_call.name = "shell";
    }
    return permissions.permissionTargetsForCallInScope(
        arena,
        accessScope(input),
        permission_call,
        tool.permission_target_kind,
    ) catch |err| {
        if (!input.judge_missing_path or tool.permission_target_kind != .path_existing) return err;
        if (err != error.FileNotFound and err != error.NotDir) return err;
        const items = try arena.alloc(permissions.PermissionCallTarget, 1);
        items[0] = .{ .role = "target", .path = try arena.dupe(u8, try permissions.missingPathTargetForCallInScope(arena, accessScope(input), permission_call)) };
        return .{ .items = items };
    };
}

fn commandPermissionTarget(
    input: Input,
    arena: Allocator,
    call: ToolCall,
) ![]u8 {
    const context = try runCommandContext(input, arena, call);
    const identity = try commandStateIdentity(
        arena,
        context,
    );
    debug_trace.logf(
        "permission",
        "event=perm_identity.target v=1 env={t} explicit={}",
        .{ context.environment, command_environment.isExplicitPermissionCommandIdentity(identity) },
    );
    return permissions.commandTarget(arena, context.resolved_cwd, identity);
}

/// The shell epoch of the first target's grant, when every target has one;
/// null when any target has none. Non-shell grants carry no epoch.
fn sessionGrantsAllowAll(grants: []const PermissionGrant, tool_name: []const u8, targets: []const permissions.PermissionCallTarget) ?u64 {
    var first_epoch: u64 = 0;
    for (targets, 0..) |target, index| {
        const match = permissions.sessionGrantMatch(grants, tool_name, target.path) orelse return null;
        if (index == 0) first_epoch = match.shell_epoch;
    }
    return first_epoch;
}

pub fn permissionTargetForCall(input: Input, arena: Allocator, raw_call: ToolCall) ![]const u8 {
    const call = try withMcpPermission(input, arena, raw_call);
    if (call.mcp_permission) |permission| return arena.dupe(u8, permission.name);
    if (try isAvailableDynamicTool(input, call.name)) return arena.dupe(u8, call.name);
    if (registeredWebSearchTarget(input, call.name)) |target_name| return arena.dupe(u8, target_name);
    const tool = registeredTool(input, call.name) orelse return error.UnsupportedTool;
    if (builtin_tools_built and try isRunCommandCall(input, arena, call)) {
        return commandPermissionTarget(input, arena, call);
    }
    // A host tool that reuses a reserved file-mutation name has no typed
    // mutation target; its permission target is its own name.
    if (tool.executor_kind == .host) return arena.dupe(u8, call.name);
    return permissions.permissionTargetForCallInScope(
        arena,
        accessScope(input),
        call,
        tool.permission_target_kind,
    );
}

/// Resolves the target used only for inherited live-authority checks. A
/// missing existing-path target still needs an authority decision before the
/// tool itself can return its ordinary structured failure.
pub fn permissionTargetForLiveAuthority(
    input: Input,
    arena: Allocator,
    call: ToolCall,
) ![]const u8 {
    return permissionTargetForCall(input, arena, call) catch |err| {
        if (!recoverableExistingPathResolutionFailure(err)) return err;
        const tool = registeredTool(input, call.name) orelse return err;
        if (tool.permission_target_kind != .path_existing) {
            return err;
        }
        return permissions.missingPathTargetForCallInScope(
            arena,
            accessScope(input),
            call,
        ) catch |fallback_err| {
            if (!recoverableExistingPathResolutionFailure(fallback_err)) {
                return fallback_err;
            }
            return permissions.unresolvedPathTargetForCallInScope(
                arena,
                accessScope(input),
                call,
            );
        };
    };
}

fn recoverableExistingPathResolutionFailure(err: anyerror) bool {
    return switch (err) {
        error.FileNotFound,
        error.NotDir,
        error.AccessDenied,
        error.PermissionDenied,
        => true,
        else => false,
    };
}

fn dynamicToolAvailability(input: Input, name: []const u8) tool_mcp_runtime.LookupError!tool_mcp_runtime.ToolAvailability {
    return tool_mcp_runtime.dynamicToolAvailability(.{
        .is_registered_tool = registeredTool(input, name) != null,
        .advertised_dynamic_tool_names = input.advertised_dynamic_tool_names,
        .runtime = input.mcp_runtime,
    }, name);
}

fn isAvailableDynamicTool(input: Input, name: []const u8) tool_mcp_runtime.LookupError!bool {
    return (try dynamicToolAvailability(input, name)) == .available;
}

test "permission target resolution reports a missing home" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const failure = (try permissionTargetResolutionFailureMessageTexts(
        arena,
        .{ .id = "read_missing_home", .name = "read_file", .arguments_json = "{\"path\":\"~/missing\"}" },
        error.HomeNotSet,
    )).?.model;
    try std.testing.expect(std.mem.find(u8, failure, "HomeNotSet") != null);
    try std.testing.expect(std.mem.find(u8, failure, "~/missing") != null);
}

test "permission target failures name the unresolved path without hiding runtime errors" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call: ToolCall = .{
        .id = "grep_missing",
        .name = "grep_files",
        .arguments_json = "{\"pattern\":\"x\",\"path\":\"missing/dir\"}",
    };
    const not_found = (try permissionTargetResolutionFailureMessageTexts(arena, call, error.FileNotFound)).?.model;
    try std.testing.expectEqualStrings("Path not found: missing/dir", not_found);

    const arm_cases = [_]struct { err: anyerror, expected: []const u8 }{
        .{ .err = error.NotDir, .expected = "Path is not a directory: missing/dir" },
        .{ .err = error.AccessDenied, .expected = "Access denied for path: missing/dir" },
        .{ .err = error.PermissionDenied, .expected = "Access denied for path: missing/dir" },
        .{ .err = error.PathOutsideWorkspace, .expected = "Path is outside the workspace: missing/dir" },
        .{ .err = error.SymLinkLoop, .expected = "Cannot resolve path \"missing/dir\": SymLinkLoop" },
        .{ .err = error.NameTooLong, .expected = "Cannot resolve path \"missing/dir\": NameTooLong" },
    };
    for (arm_cases) |case| {
        const failure = ((try permissionTargetResolutionFailureMessageTexts(arena, call, case.err)) orelse return error.TestExpectedToolFailure).model;
        try std.testing.expectEqualStrings(case.expected, failure);
    }

    const command_call: ToolCall = .{
        .id = "command_missing_cwd",
        .name = "run_command",
        .arguments_json = "{\"command\":\"ls\",\"cwd\":\"gone/dir\"}",
    };
    const cwd_failure = (try permissionTargetResolutionFailureMessageTexts(arena, command_call, error.FileNotFound)).?.model;
    try std.testing.expectEqualStrings("Path not found: gone/dir", cwd_failure);

    const mixed_command_call: ToolCall = .{
        .id = "command_both_keys",
        .name = "shell",
        .arguments_json = "{\"command\":\"ls\",\"path\":\"decoy\",\"cwd\":\"gone/dir\"}",
    };
    const mixed_command_failure = (try permissionTargetResolutionFailureMessageTexts(arena, mixed_command_call, error.FileNotFound)).?.model;
    try std.testing.expectEqualStrings("Path not found: gone/dir", mixed_command_failure);

    const mixed_file_call: ToolCall = .{
        .id = "file_both_keys",
        .name = "read_file",
        .arguments_json = "{\"path\":\"missing/dir\",\"cwd\":\"decoy\"}",
    };
    const mixed_file_failure = (try permissionTargetResolutionFailureMessageTexts(arena, mixed_file_call, error.FileNotFound)).?.model;
    try std.testing.expectEqualStrings("Path not found: missing/dir", mixed_file_failure);

    const no_path_call: ToolCall = .{ .id = "no_path", .name = "grep_files", .arguments_json = "{\"pattern\":\"x\"}" };
    const bare_failure = (try permissionTargetResolutionFailureMessageTexts(arena, no_path_call, error.FileNotFound)).?.model;
    try std.testing.expectEqualStrings("Path not found", bare_failure);

    for ([_]anyerror{ error.OutOfMemory, error.Cancelled, error.HostAuthorityUnavailable }) |err| {
        try std.testing.expect((try permissionTargetResolutionFailureMessageTexts(arena, call, err)) == null);
    }
}

test "permission target resolution failures encode control bytes in model paths" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const file_call: ToolCall = .{
        .id = "read_esc_bel",
        .name = "read_file",
        .arguments_json = "{\"path\":\"/nonexistent_eb47_dir/x\\u001b]0;rd\\u0007\"}",
    };
    const cmd_call: ToolCall = .{
        .id = "shell_esc_bel",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"ls\",\"cwd\":\"/nonexistent_eb47_dir/x\\u001b]0;rd\\u0007\"}",
    };

    const cases = [_]struct { call: ToolCall, err: anyerror, expected: []const u8 }{
        .{ .call = file_call, .err = error.FileNotFound, .expected = "Path not found: /nonexistent_eb47_dir/x&#x1b;]0;rd&#x07;" },
        .{ .call = file_call, .err = error.NotDir, .expected = "Path is not a directory: /nonexistent_eb47_dir/x&#x1b;]0;rd&#x07;" },
        .{ .call = file_call, .err = error.AccessDenied, .expected = "Access denied for path: /nonexistent_eb47_dir/x&#x1b;]0;rd&#x07;" },
        .{ .call = file_call, .err = error.PermissionDenied, .expected = "Access denied for path: /nonexistent_eb47_dir/x&#x1b;]0;rd&#x07;" },
        .{ .call = file_call, .err = error.PathOutsideWorkspace, .expected = "Path is outside the workspace: /nonexistent_eb47_dir/x&#x1b;]0;rd&#x07;" },
        .{ .call = file_call, .err = error.SymLinkLoop, .expected = "Cannot resolve path \"/nonexistent_eb47_dir/x&#x1b;]0;rd&#x07;\": SymLinkLoop" },
        .{ .call = cmd_call, .err = error.NameTooLong, .expected = "Cannot resolve path \"/nonexistent_eb47_dir/x&#x1b;]0;rd&#x07;\": NameTooLong" },
        .{ .call = cmd_call, .err = error.BadPathName, .expected = "Cannot resolve path \"/nonexistent_eb47_dir/x&#x1b;]0;rd&#x07;\": BadPathName" },
        .{ .call = cmd_call, .err = error.InputOutput, .expected = "Cannot resolve path \"/nonexistent_eb47_dir/x&#x1b;]0;rd&#x07;\": InputOutput" },
        .{ .call = cmd_call, .err = error.HomeNotSet, .expected = "Cannot resolve path \"/nonexistent_eb47_dir/x&#x1b;]0;rd&#x07;\": HomeNotSet" },
        .{ .call = cmd_call, .err = error.InvalidPath, .expected = "Cannot resolve path \"/nonexistent_eb47_dir/x&#x1b;]0;rd&#x07;\": InvalidPath" },
        .{ .call = cmd_call, .err = error.WorkspaceUnavailable, .expected = "Cannot resolve path \"/nonexistent_eb47_dir/x&#x1b;]0;rd&#x07;\": WorkspaceUnavailable" },
    };
    for (cases) |case| {
        const failure = ((try permissionTargetResolutionFailureMessageTexts(arena, case.call, case.err)) orelse
            return error.TestExpectedToolFailure).model;
        try std.testing.expect(std.mem.findScalar(u8, failure, 0x1b) == null);
        try std.testing.expect(std.mem.findScalar(u8, failure, 0x07) == null);
        try std.testing.expectEqualStrings(case.expected, failure);
    }
}

test "permission target resolution failures encode ampersand in model paths" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const file_call: ToolCall = .{
        .id = "read_amp",
        .name = "read_file",
        .arguments_json = "{\"path\":\"/nonexistent_dir/R&D/x\"}",
    };
    const not_found = (try permissionTargetResolutionFailureMessageTexts(arena, file_call, error.FileNotFound)).?.model;
    try std.testing.expectEqualStrings("Path not found: /nonexistent_dir/R&amp;D/x", not_found);

    const sym_loop = (try permissionTargetResolutionFailureMessageTexts(arena, file_call, error.SymLinkLoop)).?.model;
    try std.testing.expectEqualStrings("Cannot resolve path \"/nonexistent_dir/R&amp;D/x\": SymLinkLoop", sym_loop);
}

test "permission target resolution failure unwraps nested request paths and encodes control bytes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const nested_cmd_call: ToolCall = .{
        .id = "nested_shell_esc",
        .name = "shell",
        .arguments_json = "{\"request\":{\"action\":\"run\",\"command\":\"ls\",\"cwd\":\"/nonexistent_eb47_dir/x\\u001b]0;rd\\u0007\\n\"}}",
    };

    const not_found = (try permissionTargetResolutionFailureMessageTexts(arena, nested_cmd_call, error.FileNotFound)).?.model;
    try std.testing.expect(std.mem.findScalar(u8, not_found, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, not_found, 0x07) == null);
    try std.testing.expect(std.mem.findScalar(u8, not_found, '\n') == null);
    try std.testing.expectEqualStrings("Path not found: /nonexistent_eb47_dir/x&#x1b;]0;rd&#x07;&#x0a;", not_found);

    const sym_loop = (try permissionTargetResolutionFailureMessageTexts(arena, nested_cmd_call, error.SymLinkLoop)).?.model;
    try std.testing.expectEqualStrings(
        "Cannot resolve path \"/nonexistent_eb47_dir/x&#x1b;]0;rd&#x07;&#x0a;\": SymLinkLoop",
        sym_loop,
    );
}

test "permission target resolution and outcome report unsupported tty shell to the model" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const unsupported_call: ToolCall = .{
        .id = "unsupported_shell",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"echo hi\",\"tty\":true,\"shell\":{\"kind\":\"executable\",\"path\":\"/nonexistent_eb47_shell\"}}",
    };
    const with_path = (try permissionTargetResolutionFailureMessageTexts(arena, unsupported_call, error.UnsupportedShell)).?.model;
    try std.testing.expectEqualStrings(
        "Unsupported shell \"/nonexistent_eb47_shell\"; supported shells: bash, zsh",
        with_path,
    );

    const bare_shell_call: ToolCall = .{
        .id = "unsupported_shell_bare",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"echo hi\",\"tty\":true}",
    };
    const bare_msg = (try permissionTargetResolutionFailureMessageTexts(arena, bare_shell_call, error.UnsupportedShell)).?.model;
    try std.testing.expectEqualStrings(
        "Unsupported shell; supported shells: bash, zsh",
        bare_msg,
    );

    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    for ([_]PermissionMode{ .yolo, .auto, .ask }) |mode| {
        const outcome = try requestPermissionOutcome(input, arena, unsupported_call, mode, &.{});
        const failure = outcome.tool_failure orelse return error.TestExpectedToolFailure;
        try std.testing.expectEqualStrings(
            "Unsupported shell \"/nonexistent_eb47_shell\"; supported shells: bash, zsh",
            failure,
        );
    }

    const esc_call: ToolCall = .{
        .id = "unsupported_shell_esc",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"echo hi\",\"tty\":true,\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/sh\\u001b]0;owned\\u0007\"}}",
    };
    const esc_msg = (try permissionTargetResolutionFailureMessageTexts(arena, esc_call, error.UnsupportedShell)).?.model;
    try std.testing.expect(std.mem.findScalar(u8, esc_msg, 0x1b) == null);
    try std.testing.expectEqualStrings(
        "Unsupported shell \"/bin/sh&#x1b;]0;owned&#x07;\"; supported shells: bash, zsh",
        esc_msg,
    );

    const relative_call: ToolCall = .{
        .id = "relative_shell",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"echo hi\",\"tty\":true,\"shell\":{\"kind\":\"executable\",\"path\":\"bin/zsh\"}}",
    };
    const relative_msg = (try permissionTargetResolutionFailureMessageTexts(arena, relative_call, error.RelativeShellPath)).?.model;
    try std.testing.expectEqualStrings(
        "Shell path must be absolute \"bin/zsh\"; supported shells: bash, zsh",
        relative_msg,
    );
    const relative_outcome = try requestPermissionOutcome(input, arena, relative_call, .auto, &.{});
    try std.testing.expectEqualStrings(
        "Shell path must be absolute \"bin/zsh\"; supported shells: bash, zsh",
        relative_outcome.tool_failure orelse return error.TestExpectedToolFailure,
    );

    const empty_shell_call: ToolCall = .{
        .id = "empty_shell_path",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"echo hi\",\"tty\":true,\"shell\":{\"kind\":\"executable\",\"path\":\"\"}}",
    };
    const empty_shell_msg = (try permissionTargetResolutionFailureMessageTexts(arena, empty_shell_call, error.RelativeShellPath)).?.model;
    try std.testing.expectEqualStrings(
        "Shell path must be absolute; supported shells: bash, zsh",
        empty_shell_msg,
    );
    const empty_shell_outcome = try requestPermissionOutcome(input, arena, empty_shell_call, .auto, &.{});
    try std.testing.expectEqualStrings(
        "Shell path must be absolute; supported shells: bash, zsh",
        empty_shell_outcome.tool_failure orelse return error.TestExpectedToolFailure,
    );

    const missing_login_call: ToolCall = .{
        .id = "missing_login_shell",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"echo hi\",\"tty\":true,\"shell\":{\"kind\":\"user_login\"}}",
    };
    const missing_login_msg = (try permissionTargetResolutionFailureMessageTexts(arena, missing_login_call, error.MissingLoginShell)).?.model;
    try std.testing.expectEqualStrings(
        "Missing login shell; supported shells: bash, zsh",
        missing_login_msg,
    );
}

test "interactive terminal exec approval permits command amendments" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    const input: Input = .{
        .workspace_root = "/tmp/workspace",
        .permission_grants = &.{},
        .permission_rules = .{},
        .tool_registry = test_admission_registry,
        .worker = &worker,
        .advertised_dynamic_tool_names = &.{},
        .mcp_runtime = .{},
    };

    const foreground = try interactivePermissionRequest(input, arena_state.allocator(), .{
        .id = "foreground",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf foreground\"}",
    }, null);
    try std.testing.expect(foreground.amendment_allowed);
}

test "a shell interact sends input only with chars the shell keeps" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    const input: Input = .{
        .workspace_root = "/tmp/workspace",
        .permission_grants = &.{},
        .permission_rules = .{},
        .tool_registry = test_admission_registry,
        .worker = &worker,
        .advertised_dynamic_tool_names = &.{},
        .mcp_runtime = .{},
    };
    const Case = struct { chars: []const u8, sends: bool };
    // The shell drops a null placeholder before it runs (src/tools/shell/shell.zig elideKnownNullFields).
    for ([_]Case{ .{ .chars = "\"null\"", .sends = false }, .{ .chars = "\"\"", .sends = false }, .{ .chars = "\"y\\n\"", .sends = true } }) |case| {
        const arguments = try std.mem.concat(arena_state.allocator(), u8, &.{ "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"chars\":", case.chars, "}" });
        errdefer std.debug.print("{s}\n", .{arguments});
        try std.testing.expectEqual(case.sends, try isShellInputCall(input, arena_state.allocator(), .{ .id = "i", .name = "shell", .arguments_json = arguments }));
    }
}

test "interactive command approval keeps activity projection out of permission request" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    const input: Input = .{
        .workspace_root = "/tmp/workspace",
        .permission_grants = &.{},
        .permission_rules = .{},
        .tool_registry = test_admission_registry,
        .worker = &worker,
        .advertised_dynamic_tool_names = &.{},
        .mcp_runtime = .{},
    };
    const raw_command = "cat <<'EOF'\nline one\nEOF";
    const call: ToolCall = .{
        .id = "multiline",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"cat <<'EOF'\\nline one\\nEOF\"}",
    };

    const activity = (try tool_presentation.formatRunCommandActivity(
        arena,
        input.tool_registry,
        input.workspace_root,
        call,
    )) orelse return error.TestExpectedEqual;
    defer arena.free(activity.detail);
    try std.testing.expectEqualStrings("cat <<'EOF' line one EOF", activity.detail);

    const request = try interactivePermissionRequest(input, arena, call, null);
    try std.testing.expectEqualStrings(
        "shell.run cat <<'EOF'\\x0aline one\\x0aEOF",
        request.label,
    );
    const approval_command = request.command orelse return error.TestExpectedEqual;
    try std.testing.expect(std.mem.startsWith(
        u8,
        approval_command,
        "# shell.run profile=user shell=",
    ));
    try std.testing.expect(std.mem.endsWith(u8, approval_command, "\n" ++ raw_command));
}

test "terminal exec timeout and profile omission share user grants while clean stays isolated" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    const input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );

    const omitted = try permissionTargetForCall(input, arena, .{
        .id = "omitted",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf scoped\",\"timeout_ms\":1}",
    });
    const clean = permissionTargetForCall(input, arena, .{
        .id = "clean",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf scoped\",\"profile\":\"clean\",\"timeout_ms\":5000}",
    }) catch |err| switch (err) {
        error.MissingLoginShell, error.UnsupportedShell => return error.SkipZigTest,
        else => return err,
    };
    const user = try permissionTargetForCall(input, arena, .{
        .id = "user",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf scoped\",\"profile\":\"user\",\"timeout_ms\":600000}",
    });

    try std.testing.expectEqualStrings(omitted, user);
    try std.testing.expect(!std.mem.eql(u8, omitted, clean));
    try std.testing.expect(!std.mem.eql(u8, clean, user));
    const grants = try permissions.suggestedSessionGrants(
        arena,
        input.workspace_root,
        "run_command",
        clean,
        .command_cwd,
        shell_snapshot.processOwner().approvalEpoch(),
    );
    try std.testing.expect(permissions.sessionGrantAllowed(grants, "run_command", clean));
    try std.testing.expect(!permissions.sessionGrantAllowed(grants, "run_command", user));
    try std.testing.expect(!permissions.sessionGrantAllowed(grants, "run_command", omitted));

    const request = try interactivePermissionRequest(input, arena, .{
        .id = "user-prompt",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf scoped\",\"profile\":\"user\"}",
    }, null);
    const approval_command = request.command orelse return error.TestExpectedEqual;
    try std.testing.expect(std.mem.startsWith(
        u8,
        approval_command,
        "# shell.run profile=user shell=",
    ));
    try std.testing.expect(std.mem.endsWith(
        u8,
        approval_command,
        "\nprintf scoped",
    ));
}

test "interactive command approval keeps dangerous-command guidance" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    const input: Input = .{
        .workspace_root = "/tmp/workspace",
        .permission_grants = &.{},
        .permission_rules = .{},
        .tool_registry = test_admission_registry,
        .worker = &worker,
        .advertised_dynamic_tool_names = &.{},
        .mcp_runtime = .{},
    };

    const request = try interactivePermissionRequest(input, arena_state.allocator(), .{
        .id = "dangerous",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"git reset --hard\"}",
    }, null);

    try std.testing.expect(std.mem.find(u8, request.label, "risk: command may discard version-control state") != null);
    try std.testing.expect(std.mem.find(u8, request.label, "safer: inspect git status first") != null);
}

test "interactive Vision path approval names every canonical image" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (.{ "first.png", "second.png" }) |name| {
        var file = try tmp.dir.createFile(std.testing.io, name, .{});
        file.close(std.testing.io);
    }
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const first = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "first.png");
    defer alloc.free(first);
    const second = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "second.png");
    defer alloc.free(second);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    input.tool_registry = .{ .tools = &.{test_builtin_tools.vision} };
    var recording = RecordingPrompter{};
    input.permission_prompter = recording.prompter();

    const outcome = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "vision-paths",
            .name = "vision",
            .arguments_json = "{\"paths\":[\"first.png\",\"second.png\"],\"focus\":\"compare\"}",
        },
        .ask,
        &.{},
    );
    const expected = try alloc.print("vision {s}, {s}", .{ first, second });
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, recording.last_label.?);
    const authority = switch (outcome.execution_authority orelse
        return error.TestExpectedEqual) {
        .vision_paths => |value| value,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expectEqual(@as(usize, 2), authority.targets.len);
    try std.testing.expectEqualStrings(first, authority.targets[0].canonical_path);
    try std.testing.expectEqualStrings(second, authority.targets[1].canonical_path);
}

test "Vision path admission returns a tool failure for directories" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    input.tool_registry = .{ .tools = &.{test_builtin_tools.vision} };

    const outcome = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "vision-directory",
            .name = "vision",
            .arguments_json = "{\"paths\":[\".\"],\"focus\":\"inspect\"}",
        },
        .yolo,
        &.{},
    );
    try std.testing.expect(outcome.execution_authority == null);
    try std.testing.expectEqualStrings(
        "Vision paths must reference regular files.",
        outcome.tool_failure orelse return error.TestExpectedEqual,
    );
}

test "Vision path admission returns a tool failure when two paths name the same file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "logo.png", .{});
    file.close(std.testing.io);
    try tmp.dir.symLink(std.testing.io, "logo.png", "alias.png", .{ .is_directory = false });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    input.tool_registry = .{ .tools = &.{test_builtin_tools.vision} };

    const duplicate_calls = [_][]const u8{
        "{\"paths\":[\"logo.png\",\"./logo.png\"],\"focus\":\"dup\"}",
        "{\"paths\":[\"logo.png\",\"alias.png\"],\"focus\":\"dup\"}",
    };
    for (duplicate_calls) |arguments_json| {
        for ([_]PermissionMode{ .ask, .auto, .yolo }) |mode| {
            const outcome = try requestPermissionOutcome(
                input,
                arena_state.allocator(),
                .{ .id = "vision-duplicate", .name = "vision", .arguments_json = arguments_json },
                mode,
                &.{},
            );
            try std.testing.expect(outcome.execution_authority == null);
            try std.testing.expectEqualStrings(
                "Vision paths must reference different files; two paths resolve to the same file.",
                outcome.tool_failure orelse return error.TestExpectedEqual,
            );
        }
    }
}

test "Vision path revalidation returns a tool failure when two approved paths become one file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (.{ "first.png", "second.png" }) |name| {
        var file = try tmp.dir.createFile(std.testing.io, name, .{});
        file.close(std.testing.io);
    }
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    input.tool_registry = .{ .tools = &.{test_builtin_tools.vision} };

    const call: ToolCall = .{
        .id = "vision-paths-merge",
        .name = "vision",
        .arguments_json = "{\"paths\":[\"first.png\",\"second.png\"],\"focus\":\"compare\"}",
    };
    const outcome = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .yolo,
        &.{},
    );
    try std.testing.expect(outcome.execution_authority.? == .vision_paths);

    // Between the approval and the run, the first path becomes a link to the second.
    try tmp.dir.deleteFile(std.testing.io, "first.png");
    try tmp.dir.symLink(std.testing.io, "second.png", "first.png", .{ .is_directory = false });
    const revalidated = try revalidateLiveActionPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .ask,
        &.{},
        outcome.execution_authority.?,
        .{ .kind = .once, .shell_epoch = 0 },
    );
    try std.testing.expect(revalidated.decision.isDenied());
    try std.testing.expect(revalidated.execution_authority == null);
    try std.testing.expectEqualStrings(
        "Vision paths must reference different files; two paths resolve to the same file.",
        revalidated.tool_failure orelse return error.TestExpectedEqual,
    );
}

test "a saved-session rule for two Vision paths that name the same file is refused with DuplicateVisionPath" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "logo.png", .{});
    file.close(std.testing.io);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.workspace_root = workspace;
    input.tool_registry = .{ .tools = &.{test_builtin_tools.vision} };

    const call: ToolCall = .{
        .id = "vision-duplicate-rule",
        .name = "vision",
        .arguments_json = "{\"paths\":[\"logo.png\",\"./logo.png\"],\"focus\":\"dup\"}",
    };
    try std.testing.expectError(error.DuplicateVisionPath, permissionStateKeyForCall(input, arena_state.allocator(), call));
    try std.testing.expectError(error.DuplicateVisionPath, preparePermissionStateAction(input, arena_state.allocator(), call));
}

test "admission refuses arguments the permission check cannot judge, in every mode, and never approves them" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx_home = try sandboxTestHome(arena, tmp.dir, true);
    const config = try arena.print("{{\"provider\":[\"{s}/fake-cli\"]}}", .{fx_home});
    const policy = try loadSandboxTestPolicy(alloc, tmp.dir, fx_home, config);
    defer policy.destroy();
    const trace_dir = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const trace_path = try std.Io.Dir.path.join(arena, &.{ trace_dir, "refusal.log" });
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "permission");

    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.tool_registry = .{ .tools = &.{ test_builtin_tools.web_fetch, test_builtin_tools.vision, test_builtin_tools.shell } };

    // The decoders refuse every call here, but `requestPermissionOutcome` is
    // public, so admission must refuse them on its own. A shell run's
    // arguments are read before any permission step, and its `command` too
    // when a sandbox policy is set. Shell input names its session only for
    // the review in auto mode, which needs a terminal and a reviewer.
    const Case = struct { call: ToolCall, sandboxed: bool = false, reviewed_input: bool = false };
    const cases = [_]Case{
        .{ .call = .{ .id = "fetch-ftp", .name = "web_fetch", .arguments_json = "{\"url\":\"ftp://example.com/x\"}" } },
        .{ .call = .{ .id = "vision-no-paths", .name = "vision", .arguments_json = "{\"paths\":[],\"focus\":\"inspect\"}" } },
        .{ .call = .{ .id = "shell-array", .name = "shell", .arguments_json = "[]" } },
        .{ .call = .{ .id = "shell-run-no-command", .name = "shell", .arguments_json = "{\"action\":\"run\"}" } },
        .{ .call = .{ .id = "shell-array-sandboxed", .name = "shell", .arguments_json = "[]" }, .sandboxed = true },
        .{ .call = .{ .id = "shell-run-no-command-sandboxed", .name = "shell", .arguments_json = "{\"action\":\"run\"}" }, .sandboxed = true },
        .{ .call = .{ .id = "shell-not-json", .name = "shell", .arguments_json = "{\"action\":" } },
        .{ .call = .{ .id = "shell-duplicate-key", .name = "shell", .arguments_json = "{\"action\":\"run\",\"action\":\"run\",\"command\":\"ls\"}" } },
        .{ .call = .{ .id = "shell-run-unknown-profile", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"ls\",\"profile\":\"guest\"}" } },
        .{ .call = .{ .id = "shell-run-tty-shell-list", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"ls\",\"tty\":true,\"shell\":\"[]\"}" } },
        .{ .call = .{ .id = "shell-input-no-session", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"chars\":\"ls\\n\"}" }, .reviewed_input = true },
    };
    for (cases) |case| {
        const call = case.call;
        input.sandbox_policy = if (case.sandboxed) policy else null;
        input.terminal_review_context = if (case.reviewed_input) unusedTerminalReviewContext(input.workspace_root) else null;
        input.auto_classifier = if (case.reviewed_input)
            permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify)
        else
            permission_auto_classifier.Classifier.disabled();
        const modes: []const PermissionMode = if (case.reviewed_input) &.{.auto} else &.{ .ask, .auto, .yolo };
        for (modes) |mode| {
            const outcome = try requestPermissionOutcome(input, arena, call, mode, &.{});
            try std.testing.expect(outcome.decision.isDenied());
            try std.testing.expect(outcome.execution_authority == null);
            try std.testing.expectEqualStrings(
                "The tool arguments are not valid for this call.",
                outcome.tool_failure orelse return error.TestExpectedEqual,
            );
        }
        // The live-authority target and the agent loop's permission error
        // read the same refusal.
        const failure = (try permissionTargetResolutionFailureMessageTexts(arena, call, error.InvalidToolArguments)) orelse
            return error.TestExpectedToolFailure;
        try std.testing.expectEqualStrings("The tool arguments are not valid for this call.", failure.model);
    }
    try std.testing.expectEqual(@as(usize, 0), fake.calls);

    // Every shell refusal, in each mode it ran in, leaves the same trace line.
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer file.close(io_mod.getIo());
    const trace_text = try io_mod.readFileToEnd(arena, &file, 64 * 1024);
    try std.testing.expectEqual(
        @as(usize, 8 * 3 + 1),
        std.mem.count(u8, trace_text, "event=permission_target_refused tool_name=shell err="),
    );
    try std.testing.expectEqual(
        @as(usize, 4 * 3 + 1),
        std.mem.count(u8, trace_text, "event=permission_target_refused tool_name=shell err=InvalidToolArguments"),
    );
}

/// A terminal review context whose runtimes are never reached: admission
/// refuses shell input that names no session before it reads one.
fn unusedTerminalReviewContext(workspace_root: []const u8) terminal_managed_observer.Context {
    return .{
        .alloc = std.testing.allocator,
        .lifecycle_allocator = std.testing.allocator,
        .terminal_client = undefined,
        .managed_runtime = undefined,
        .owner = undefined,
        .durable_session_id = "review-session",
        .workspace_root = workspace_root,
        .transport_role = .headless,
        .max_output_bytes = 0,
    };
}

fn checkShellAdmissionAllocationFailures(alloc: Allocator, input: Input, call: ToolCall, mode: PermissionMode) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    _ = try requestPermissionOutcome(input, arena_state.allocator(), call, mode, &.{});
}

/// Fails each of the call's allocations in turn, one at a time, so an out of
/// memory that admission drops shows even when a later allocation succeeds.
fn expectEveryAllocationFailureReturned(input: Input, call: ToolCall, mode: PermissionMode) !void {
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var backing = std.heap.ArenaAllocator.init(testing_allocator.no_resize);
        defer backing.deinit();
        var once: testing_allocator.OneShotFailure = .{ .child = backing.allocator(), .fail_index = fail_index };
        if (requestPermissionOutcome(input, once.allocator(), call, mode, &.{})) |_| {
            if (once.induced) return error.SwallowedOutOfMemoryError;
            return;
        } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
    }
}

test "admission returns out of memory for a shell call in every mode and never approves through it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx_home = try sandboxTestHome(arena, tmp.dir, true);
    const config = try arena.print("{{\"provider\":[\"{s}/fake-cli\"]}}", .{fx_home});
    const policy = try loadSandboxTestPolicy(alloc, tmp.dir, fx_home, config);
    defer policy.destroy();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var recording = RecordingPrompter{};
    var empty_state: session_permission_state.State = .{};
    const bare = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    // A prompter, a reviewer and saved rules take the run through the
    // prompt, the review and the saved-rule key.
    var answered = bare;
    answered.permission_prompter = recording.parentPrompter();
    answered.auto_classifier = permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify);
    answered.session_permission_state = &empty_state;

    const calls = [_]ToolCall{
        .{ .id = "shell-run", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"ls\"}" },
        .{ .id = "shell-run-reviewed", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"touch created.txt\"}" },
        .{ .id = "shell-array", .name = "shell", .arguments_json = "[]" },
        .{ .id = "shell-run-no-command", .name = "shell", .arguments_json = "{\"action\":\"run\"}" },
    };
    for (calls) |call| {
        for ([_]?*const sandbox_policy.Policy{ null, policy }) |sandbox| {
            for ([_]Input{ bare, answered }) |template| {
                var input = template;
                input.sandbox_policy = sandbox;
                for ([_]PermissionMode{ .ask, .auto, .yolo }) |mode| {
                    try std.testing.checkAllAllocationFailures(
                        testing_allocator.no_resize,
                        checkShellAdmissionAllocationFailures,
                        .{ input, call, mode },
                    );
                    try expectEveryAllocationFailureReturned(input, call, mode);
                }
            }
        }
    }

    // In auto mode a clean run is planned, and the plan holds git in a
    // repository whose config names a filter safe git cannot turn off. Out of
    // memory is returned instead of dropping that refusal.
    try tmp.dir.createDirPath(std.testing.io, "repo/.git/objects");
    try tmp.dir.createDirPath(std.testing.io, "repo/.git/refs");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "repo/.git/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "repo/.git/config", .data = "[filter \"bad=name\"]\n\tclean = /bin/true\n" });
    const repo = try io_mod.dirRealpathAlloc(arena, tmp.dir, "repo");
    const clean_ls: ToolCall = .{ .id = "shell-run-clean", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"ls\",\"profile\":\"clean\"}" };
    const clean_git: ToolCall = .{ .id = "shell-run-clean-git", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"git status\",\"profile\":\"clean\"}" };
    for ([_]?*const sandbox_policy.Policy{ null, policy }) |sandbox| {
        for ([_]Input{ bare, answered }) |template| {
            var input = template;
            input.sandbox_policy = sandbox;
            input.workspace_root = repo;
            const held = try requestPermissionOutcome(input, arena, clean_git, .auto, &.{});
            try std.testing.expect(held.execution_authority == null);
            try std.testing.expectEqualStrings(unsafe_git_hold_output, held.tool_failure orelse return error.TestExpectedHold);
            for ([_]ToolCall{ clean_ls, clean_git }) |call| {
                for ([_]PermissionMode{ .ask, .auto, .yolo }) |mode| {
                    try std.testing.checkAllAllocationFailures(
                        testing_allocator.no_resize,
                        checkShellAdmissionAllocationFailures,
                        .{ input, call, mode },
                    );
                    try expectEveryAllocationFailureReturned(input, call, mode);
                }
            }
        }
    }

    // Shell input that names no session is refused in the review step.
    var input = answered;
    input.terminal_review_context = unusedTerminalReviewContext(input.workspace_root);
    const reviewed_calls = fake.calls;
    const input_call: ToolCall = .{ .id = "shell-input-no-session", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"chars\":\"ls\\n\"}" };
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkShellAdmissionAllocationFailures,
        .{ input, input_call, PermissionMode.auto },
    );
    try expectEveryAllocationFailureReturned(input, input_call, .auto);
    try std.testing.expectEqual(reviewed_calls, fake.calls);
}

test "a web_fetch URL padded with whitespace is judged by its domain's deny and allow rules" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.tool_registry = .{ .tools = &.{test_builtin_tools.web_fetch} };
    const call: ToolCall = .{ .id = "fetch-padded", .name = "web_fetch", .arguments_json = "{\"url\":\" https://example.com/x \"}" };

    var deny_rules = [_]types.PermissionRule{
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("domain:example.com"), .action = .deny },
    };
    input.permission_rules = .{ .rules = &deny_rules };
    const denied = try requestPermissionOutcome(input, arena, call, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, denied.decision);
    try std.testing.expect(denied.tool_failure == null);

    var allow_rules = [_]types.PermissionRule{
        .{ .permission = @constCast("*"), .pattern = @constCast("*"), .action = .ask },
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("domain:example.com"), .action = .allow },
    };
    input.permission_rules = .{ .rules = &allow_rules };
    const allowed = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, allowed.decision);
    try std.testing.expect(allowed.tool_failure == null);
}

test "Vision path admission retains the canonical execution targets" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (.{ "target-a.png", "target-b.png" }) |name| {
        var file = try tmp.dir.createFile(std.testing.io, name, .{});
        file.close(std.testing.io);
    }
    try tmp.dir.symLink(
        std.testing.io,
        "target-a.png",
        "approved.png",
        .{ .is_directory = false },
    );
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const target_a = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "target-a.png");
    defer alloc.free(target_a);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    input.tool_registry = .{ .tools = &.{test_builtin_tools.vision} };

    const call: ToolCall = .{
        .id = "vision-bound-path",
        .name = "vision",
        .arguments_json = "{\"paths\":[\"approved.png\"],\"focus\":\"inspect\"}",
    };
    const outcome = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .yolo,
        &.{},
    );
    const authority = switch (outcome.execution_authority orelse
        return error.TestExpectedEqual) {
        .vision_paths => |value| value,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expectEqual(@as(usize, 1), authority.targets.len);
    try std.testing.expectEqualStrings(target_a, authority.targets[0].canonical_path);

    try tmp.dir.deleteFile(std.testing.io, "approved.png");
    try tmp.dir.symLink(
        std.testing.io,
        "target-b.png",
        "approved.png",
        .{ .is_directory = false },
    );
    try std.testing.expectEqualStrings(target_a, authority.targets[0].canonical_path);

    const revalidated = try revalidateLiveActionPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .ask,
        &.{},
        outcome.execution_authority.?,
        .{ .kind = .once, .shell_epoch = 0 },
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, revalidated.decision);
    const revalidated_authority = switch (revalidated.execution_authority orelse
        return error.TestExpectedEqual) {
        .vision_paths => |value| value,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expectEqualStrings(
        target_a,
        revalidated_authority.targets[0].canonical_path,
    );

    try tmp.dir.deleteFile(std.testing.io, "target-a.png");
    try tmp.dir.symLink(
        std.testing.io,
        "target-b.png",
        "target-a.png",
        .{ .is_directory = false },
    );
    const replaced = try revalidateLiveActionPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .ask,
        &.{},
        outcome.execution_authority.?,
        .{ .kind = .once, .shell_epoch = 0 },
    );
    try std.testing.expect(replaced.decision.isDenied());
    try std.testing.expect(replaced.execution_authority == null);
}

test "dynamic MCP admission checks built-in and advertised names before runtime lookup" {
    const CountingMcp = struct {
        calls: usize = 0,

        fn hasTool(raw_ctx: *anyopaque, _: []const u8, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) tool_mcp_runtime.LookupError!tool_mcp_runtime.ToolAvailability {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx));
            self.calls += 1;
            return .available;
        }
    };

    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var mcp = CountingMcp{};
    const advertised = [_][]const u8{"mcp_example"};
    const input: Input = .{
        .workspace_root = "/tmp/workspace",
        .permission_grants = &.{},
        .permission_rules = .{},
        .worker = &worker,
        .tool_registry = test_admission_registry,
        .advertised_dynamic_tool_names = &advertised,
        .mcp_runtime = .{
            .context = @ptrCast(&mcp),
            .has_tool = CountingMcp.hasTool,
        },
    };

    try std.testing.expect(!try isAvailableDynamicTool(input, "glob_files"));
    try std.testing.expect(!try isAvailableDynamicTool(input, "mcp_unadvertised"));
    try std.testing.expectEqual(@as(usize, 0), mcp.calls);
    try std.testing.expect(try isAvailableDynamicTool(input, "mcp_example"));
    try std.testing.expectEqual(@as(usize, 1), mcp.calls);
}

test "an MCP call is denied by either of its names, allowed only by its alias, and granted by its exact identity" {
    const Catalog = struct {
        fn hasTool(_: *anyopaque, _: []const u8, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) tool_mcp_runtime.LookupError!tool_mcp_runtime.ToolAvailability {
            return .available;
        }

        fn permission(_: *anyopaque, arena: Allocator, alias: []const u8, _: types.PermissionRuleSet, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) tool_mcp_runtime.LookupError!tool_mcp_runtime.PermissionLookup {
            return .{ .found = .{
                .name = try arena.dupe(u8, "mcp_files_delete"),
                .alias = try arena.dupe(u8, alias),
                .identity = try arena.dupe(u8, "5:filesdelete"),
            } };
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    const alias = "mcp_files_delete_0123456789abcdef";
    const advertised = [_][]const u8{alias};
    const call: ToolCall = .{ .id = "delete", .name = alias, .arguments_json = "{}" };
    var catalog = Catalog{};
    var input: Input = .{
        .workspace_root = "/tmp/workspace",
        .permission_grants = &.{},
        .permission_rules = .{},
        .worker = &worker,
        .tool_registry = test_admission_registry,
        .advertised_dynamic_tool_names = &advertised,
        .mcp_runtime = .{ .context = @ptrCast(&catalog), .has_tool = Catalog.hasTool, .permission = Catalog.permission },
    };
    try std.testing.expectEqualStrings("mcp_files_delete", try permissionTargetForCall(input, arena, call));

    // A broad allow and an exact deny by either name: the deny holds.
    for ([_][]const u8{ "mcp_files_delete", alias }) |denied_name| {
        var deny_rules = [_]types.PermissionRule{
            .{ .permission = @constCast("mcp_files_*"), .pattern = @constCast("*"), .action = .allow },
            .{ .permission = @constCast(denied_name), .pattern = @constCast("*"), .action = .deny },
        };
        input.permission_rules = .{ .rules = &deny_rules };
        const denied = try requestPermissionOutcome(input, arena, call, .ask, &.{});
        try std.testing.expectEqual(types.ToolPermissionDecision.policy_denied, denied.decision);
        try std.testing.expectEqualStrings("mcp_files_delete", denied.mcp_permission.?.name);
    }

    // An exact allow by the alias runs; by the permission name alone it asks.
    var alias_allow = [_]types.PermissionRule{.{ .permission = @constCast(alias), .pattern = @constCast("*"), .action = .allow }};
    var name_allow = [_]types.PermissionRule{.{ .permission = @constCast("mcp_files_delete"), .pattern = @constCast("*"), .action = .allow }};
    input.permission_rules = .{ .rules = &name_allow };
    const by_name = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(types.ToolPermissionDecision.permission_required, by_name.decision);
    try std.testing.expectEqual(@as(?command_admission.PermissionRequirement, .configured_rule), by_name.requirement);
    input.permission_rules = .{ .rules = &alias_allow };
    try std.testing.expectEqual(types.ToolPermissionDecision.once, (try requestPermissionOutcome(input, arena, call, .ask, &.{})).decision);

    // A grant names the identity; one for another identity with the same name covers nothing.
    const grants = try suggestedSessionGrantsForCall("/tmp/workspace", test_admission_registry, arena, try withMcpPermission(input, arena, call), "mcp_files_delete", 0);
    try std.testing.expectEqual(@as(usize, 1), grants.len);
    try std.testing.expectEqualStrings("mcp_files_delete", grants[0].tool_name);
    try std.testing.expectEqualStrings("5:filesdelete", grants[0].target_path);
    input.permission_rules = .{ .rules = &name_allow };
    const other = [_]PermissionGrant{.{ .tool_name = @constCast("mcp_files_delete"), .target_path = @constCast("mcp_files_delete"), .shell_epoch = 0 }};
    try std.testing.expectEqual(types.ToolPermissionDecision.permission_required, (try requestPermissionOutcome(input, arena, call, .ask, &other)).decision);
    try std.testing.expectEqual(types.ToolPermissionDecision.once, (try requestPermissionOutcome(input, arena, call, .ask, grants)).decision);
}

test "advertised MCP admission fails closed when catalog lookup is unavailable" {
    const FakeMcp = struct {
        availability: tool_mcp_runtime.ToolAvailability = .unavailable,
        has_err: ?tool_mcp_runtime.LookupError = null,
        has_calls: usize = 0,
        perm_calls: usize = 0,
        perm_mode: enum { found, missing_why, missing_none, no_catalog } = .found,

        fn hasTool(raw: *anyopaque, _: []const u8, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) tool_mcp_runtime.LookupError!tool_mcp_runtime.ToolAvailability {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.has_calls += 1;
            if (self.has_err) |err| return err;
            return self.availability;
        }

        fn permission(raw: *anyopaque, arena: Allocator, alias: []const u8, _: types.PermissionRuleSet, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) tool_mcp_runtime.LookupError!tool_mcp_runtime.PermissionLookup {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.perm_calls += 1;
            return switch (self.perm_mode) {
                .found => .{ .found = .{
                    .name = try arena.dupe(u8, "mcp_srv_write"),
                    .alias = try arena.dupe(u8, alias),
                    .identity = try arena.dupe(u8, "3:srvwrite"),
                } },
                .missing_why => .{ .missing = try arena.dupe(u8, "MCP server 'srv' is unavailable: down") },
                .missing_none => .{ .missing = null },
                .no_catalog => .no_catalog,
            };
        }
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var fake_cls = FakeAutoClassifier{};
    var prompter = RecordingPrompter{ .decision = .once };
    var mcp = FakeMcp{};
    const alias = "mcp_srv_write_deadbeef";
    const advertised = [_][]const u8{alias};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake_cls), FakeAutoClassifier.classify),
    );
    input.permission_prompter = prompter.prompter();
    input.advertised_dynamic_tool_names = &advertised;
    input.mcp_runtime = .{ .context = @ptrCast(&mcp), .has_tool = FakeMcp.hasTool, .permission = FakeMcp.permission };

    // Unavailable and absent across ask, auto, and yolo return tool_failure without prompting or reviewing.
    for ([_]tool_mcp_runtime.ToolAvailability{ .unavailable, .absent }) |avail| {
        mcp.availability = avail;
        for ([_]PermissionMode{ .ask, .auto, .yolo }) |mode| {
            const perm_before = mcp.perm_calls;
            const outcome = try requestPermissionOutcome(input, arena, .{ .id = "c1", .name = alias, .arguments_json = "{}", .carried_by = "toolbox" }, mode, &.{});
            try std.testing.expect(outcome.tool_failure != null);
            try std.testing.expectEqual(ToolPermissionDecision.policy_denied, outcome.decision);
            try std.testing.expectEqual(@as(usize, 0), prompter.calls);
            try std.testing.expectEqual(@as(usize, 0), fake_cls.calls);
            if (avail == .absent) try std.testing.expectEqual(perm_before, mcp.perm_calls);
        }
    }
    mcp.availability = .unavailable;

    // Cancelled propagates out of has_tool.
    mcp.has_err = error.Cancelled;
    try std.testing.expectError(error.Cancelled, requestPermissionOutcome(input, arena, .{ .id = "cc", .name = alias, .arguments_json = "{}" }, .ask, &.{}));
    mcp.has_err = null;

    // Hook-populated fallback permission with empty identity still fails closed when unavailable.
    const hook_call: ToolCall = .{
        .id = "c2",
        .name = alias,
        .arguments_json = "{}",
        .mcp_permission = .{ .name = alias, .alias = alias, .identity = "" },
    };
    const hook_unavail = try requestPermissionOutcome(input, arena, hook_call, .auto, &.{});
    try std.testing.expect(hook_unavail.tool_failure != null);
    try std.testing.expect(hook_unavail.mcp_permission == null);

    // When available again, empty-identity hook fallback re-runs lookupPermission so canonical deny rules apply, and fails closed on missing/no_catalog.
    mcp.availability = .available;
    mcp.perm_mode = .missing_none;
    try std.testing.expect((try requestPermissionOutcome(input, arena, hook_call, .ask, &.{})).tool_failure != null);
    mcp.perm_mode = .no_catalog;
    try std.testing.expect((try requestPermissionOutcome(input, arena, hook_call, .ask, &.{})).tool_failure != null);
    mcp.perm_mode = .found;
    var deny_rules = [_]types.PermissionRule{.{ .permission = @constCast("mcp_srv_write"), .pattern = @constCast("*"), .action = .deny }};
    input.permission_rules = .{ .rules = &deny_rules };
    const hook_denied = try requestPermissionOutcome(input, arena, hook_call, .ask, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, hook_denied.decision);
    try std.testing.expect(hook_denied.tool_failure == null);
    try std.testing.expectEqualStrings("mcp_srv_write", hook_denied.mcp_permission.?.name);

    // When unavailable with host-named mcp_tool, canonical hidden/deny takes precedence over tool_failure.
    mcp.availability = .unavailable;
    const named_denied = try requestPermissionOutcome(input, arena, .{
        .id = "c3",
        .name = alias,
        .arguments_json = "{}",
        .mcp_tool = .{ .server = "srv", .tool = "write" },
    }, .ask, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, named_denied.decision);
    try std.testing.expect(named_denied.tool_failure == null);
    try std.testing.expect(named_denied.mcp_permission == null);

    // When available but permission lookup returns missing or no_catalog, fail closed.
    input.permission_rules = .{};
    mcp.availability = .available;
    mcp.perm_mode = .missing_why;
    const why_out = try requestPermissionOutcome(input, arena, .{ .id = "c4", .name = alias, .arguments_json = "{}" }, .auto, &.{});
    try std.testing.expectEqualStrings("MCP server 'srv' is unavailable: down", why_out.tool_failure.?);
    mcp.perm_mode = .no_catalog;
    try std.testing.expect((try requestPermissionOutcome(input, arena, .{ .id = "c5", .name = alias, .arguments_json = "{}" }, .auto, &.{})).tool_failure != null);
    try std.testing.expectEqual(@as(usize, 0), prompter.calls);
    try std.testing.expectEqual(@as(usize, 0), fake_cls.calls);

    // Unadvertised names skip lookup and return .once for downstream unsupported handling.
    const calls_before = mcp.has_calls;
    const unadv = try requestPermissionOutcome(input, arena, .{ .id = "c6", .name = "mcp_unadvertised", .arguments_json = "{}" }, .ask, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, unadv.decision);
    try std.testing.expect(unadv.tool_failure == null);
    try std.testing.expectEqual(calls_before, mcp.has_calls);

    // Healthy control prompts in ask and reviews in auto.
    mcp.perm_mode = .found;
    _ = try requestPermissionOutcome(input, arena, .{ .id = "c7", .name = alias, .arguments_json = "{}" }, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), prompter.calls);
    _ = try requestPermissionOutcome(input, arena, .{ .id = "c8", .name = alias, .arguments_json = "{}" }, .auto, &.{});
    try std.testing.expectEqual(@as(usize, 1), fake_cls.calls);
}

/// A catalog that knows one MCP tool, by the names and uniqueness it is given.
const OneMcpTool = struct {
    permission_name: []const u8,

    fn hasTool(_: *anyopaque, _: []const u8, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) tool_mcp_runtime.LookupError!tool_mcp_runtime.ToolAvailability {
        return .available;
    }

    fn permission(raw_ctx: *anyopaque, arena: Allocator, alias: []const u8, _: types.PermissionRuleSet, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) tool_mcp_runtime.LookupError!tool_mcp_runtime.PermissionLookup {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx));
        return .{ .found = .{
            .name = try arena.dupe(u8, self.permission_name),
            .alias = try arena.dupe(u8, alias),
            .identity = try arena.dupe(u8, "5:filestool"),
        } };
    }

    fn input(self: *OneMcpTool, worker: *WorkerRuntime, advertised: []const []const u8) Input {
        return .{
            .workspace_root = "/tmp/workspace",
            .permission_grants = &.{},
            .permission_rules = .{},
            .worker = worker,
            .tool_registry = test_admission_registry,
            .advertised_dynamic_tool_names = advertised,
            .mcp_runtime = .{ .context = @ptrCast(self), .has_tool = hasTool, .permission = permission },
        };
    }
};

/// `state` with one saved rule for an MCP call named `name` with
/// `arguments_json`, whose target is `name`.
fn testSavedMcpRule(alloc: Allocator, arena: Allocator, name: []const u8, arguments_json: []const u8, decision: session_permission_state.Decision) !session_permission_state.State {
    var empty: session_permission_state.State = .{};
    defer empty.deinit(alloc);
    var applied = try session_permission_state.apply(alloc, empty, .{ .set = .{
        .key = try mcpStateKey(arena, name, arguments_json, name),
        .display_identity = name,
        .decision = decision,
        .expected_generation = null,
    } });
    return applied.takeApplied() orelse error.TestExpectedAppliedState;
}

/// `testSavedMcpRule` with a second saved rule, for `second` under its own key.
fn testSavedMcpRules(alloc: Allocator, arena: Allocator, first: []const u8, first_decision: session_permission_state.Decision, second: []const u8, second_decision: session_permission_state.Decision, arguments_json: []const u8) !session_permission_state.State {
    var one = try testSavedMcpRule(alloc, arena, first, arguments_json, first_decision);
    defer one.deinit(alloc);
    var applied = try session_permission_state.apply(alloc, one, .{ .set = .{
        .key = try mcpStateKey(arena, second, arguments_json, second),
        .display_identity = second,
        .decision = second_decision,
        .expected_generation = null,
    } });
    return applied.takeApplied() orelse error.TestExpectedAppliedState;
}

test "saved MCP rules under both names decide in one order: a deny under either, else an allow under the alias, else an ask" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const alias = "mcp_files_read_page_1ab767d02ee36b6a";
    const permission_name = "mcp_files_read_page";
    const advertised = [_][]const u8{alias};
    var catalog = OneMcpTool{ .permission_name = permission_name };
    var input = catalog.input(&worker, &advertised);
    const call: ToolCall = .{ .id = "read", .name = alias, .arguments_json = "{}" };
    const Case = struct { by_permission: session_permission_state.Decision, by_alias: session_permission_state.Decision, expected: types.ToolPermissionDecision };
    for ([_]Case{
        // An older allow under the permission name never hides a newer allow under the alias.
        .{ .by_permission = .allow, .by_alias = .allow, .expected = .once },
        .{ .by_permission = .deny, .by_alias = .allow, .expected = .policy_denied },
        .{ .by_permission = .allow, .by_alias = .deny, .expected = .policy_denied },
    }) |case| {
        for ([_]bool{ false, true }) |alias_first| {
            var state = if (alias_first)
                try testSavedMcpRules(alloc, arena, alias, case.by_alias, permission_name, case.by_permission, call.arguments_json)
            else
                try testSavedMcpRules(alloc, arena, permission_name, case.by_permission, alias, case.by_alias, call.arguments_json);
            defer state.deinit(alloc);
            input.session_permission_state = &state;
            try std.testing.expectEqual(case.expected, (try requestPermissionOutcome(input, arena, call, .ask, &.{})).decision);
        }
    }
    // A saved allow under the permission name alone still asks.
    var alone = try testSavedMcpRule(alloc, arena, permission_name, call.arguments_json, .allow);
    defer alone.deinit(alloc);
    input.session_permission_state = &alone;
    try std.testing.expectEqual(types.ToolPermissionDecision.permission_required, (try requestPermissionOutcome(input, arena, call, .ask, &.{})).decision);
}

test "a saved MCP allow stands under the alias and asks under the permission name alone" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    // `read.page` on `files`: a hashed alias, and a permission name `read_page` has too.
    const alias = "mcp_files_read_page_1ab767d02ee36b6a";
    const advertised = [_][]const u8{alias};
    var catalog = OneMcpTool{ .permission_name = "mcp_files_read_page" };
    var input = catalog.input(&worker, &advertised);
    const call: ToolCall = .{ .id = "read", .name = alias, .arguments_json = "{}" };
    var by_name = try testSavedMcpRule(alloc, arena, "mcp_files_read_page", call.arguments_json, .allow);
    defer by_name.deinit(alloc);
    input.session_permission_state = &by_name;
    const asked = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(types.ToolPermissionDecision.permission_required, asked.decision);
    try std.testing.expectEqual(@as(?command_admission.PermissionRequirement, .configured_rule), asked.requirement);
    var by_alias = try testSavedMcpRule(alloc, arena, alias, call.arguments_json, .allow);
    defer by_alias.deinit(alloc);
    input.session_permission_state = &by_alias;
    try std.testing.expectEqual(types.ToolPermissionDecision.once, (try requestPermissionOutcome(input, arena, call, .ask, &.{})).decision);
    // A saved deny under the permission name still denies.
    var denied = try testSavedMcpRule(alloc, arena, "mcp_files_read_page", call.arguments_json, .deny);
    defer denied.deinit(alloc);
    input.session_permission_state = &denied;
    try std.testing.expectEqual(types.ToolPermissionDecision.policy_denied, (try requestPermissionOutcome(input, arena, call, .ask, &.{})).decision);
}

test "a saved deny under one MCP name holds when the other name's key is too long to build" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const alias = "mcp_files_" ++ text_utils.repeat("a", 37) ++ "_0123456789abcdef";
    const permission_name = "mcp_files_" ++ text_utils.repeat("b", 90);
    try std.testing.expectEqual(@as(usize, 64), alias.len);
    try std.testing.expectEqual(@as(usize, 100), permission_name.len);
    const arguments_json = "{\"t\":\"" ++ text_utils.repeat("x", 3882) ++ "\"}";
    try std.testing.expectEqual(@as(usize, 3890), arguments_json.len);
    // The alias key fits; the permission name's key does not.
    _ = try mcpStateKey(arena, alias, arguments_json, alias);
    try std.testing.expectError(error.InvalidPermissionIdentity, mcpStateKey(arena, permission_name, arguments_json, permission_name));
    const advertised = [_][]const u8{alias};
    var catalog = OneMcpTool{ .permission_name = permission_name };
    var input = catalog.input(&worker, &advertised);
    var allow_all = [_]types.PermissionRule{.{ .permission = @constCast("mcp_*"), .pattern = @constCast("*"), .action = .allow }};
    input.permission_rules = .{ .rules = &allow_all };
    var state = try testSavedMcpRule(alloc, arena, alias, arguments_json, .deny);
    defer state.deinit(alloc);
    input.session_permission_state = &state;
    const call: ToolCall = .{ .id = "long", .name = alias, .arguments_json = arguments_json };
    const denied = try requestPermissionOutcome(input, arena, call, .auto, &.{});
    try std.testing.expectEqual(types.ToolPermissionDecision.policy_denied, denied.decision);
}

test "an MCP call none of whose saved-rule keys fx can build is refused while the session has saved rules" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const alias = "mcp_files_" ++ text_utils.repeat("a", 37) ++ "_0123456789abcdef";
    const permission_name = "mcp_files_" ++ text_utils.repeat("b", 90);
    const arguments_json = "{\"t\":\"" ++ text_utils.repeat("x", 4000) ++ "\"}";
    try std.testing.expectError(error.InvalidPermissionIdentity, mcpStateKey(arena, alias, arguments_json, alias));
    const advertised = [_][]const u8{alias};
    var catalog = OneMcpTool{ .permission_name = permission_name };
    var input = catalog.input(&worker, &advertised);
    var allow_all = [_]types.PermissionRule{.{ .permission = @constCast("mcp_*"), .pattern = @constCast("*"), .action = .allow }};
    input.permission_rules = .{ .rules = &allow_all };
    var state = try testSavedMcpRule(alloc, arena, "mcp_other_tool", "{}", .deny);
    defer state.deinit(alloc);
    input.session_permission_state = &state;
    const call: ToolCall = .{ .id = "long", .name = alias, .arguments_json = arguments_json };
    try std.testing.expectError(error.InvalidPermissionIdentity, requestPermissionOutcome(input, arena, call, .auto, &.{}));
}

test "a plain MCP alias's allow runs by rule and by saved rule, and an empty session with no buildable key goes on" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const alias = "mcp_files_write";
    const advertised = [_][]const u8{alias};
    var catalog = OneMcpTool{ .permission_name = alias };
    var input = catalog.input(&worker, &advertised);
    const call: ToolCall = .{ .id = "write", .name = alias, .arguments_json = "{}" };
    var allow_rule = [_]types.PermissionRule{.{ .permission = @constCast(alias), .pattern = @constCast("*"), .action = .allow }};
    input.permission_rules = .{ .rules = &allow_rule };
    try std.testing.expectEqual(types.ToolPermissionDecision.once, (try requestPermissionOutcome(input, arena, call, .ask, &.{})).decision);
    input.permission_rules = .{};
    var state = try testSavedMcpRule(alloc, arena, alias, call.arguments_json, .allow);
    defer state.deinit(alloc);
    input.session_permission_state = &state;
    try std.testing.expectEqual(types.ToolPermissionDecision.once, (try requestPermissionOutcome(input, arena, call, .ask, &.{})).decision);
    // With no saved rules, a call whose key fx can't build goes on to the rules.
    var empty: session_permission_state.State = .{};
    input.session_permission_state = &empty;
    input.permission_rules = .{ .rules = &allow_rule };
    const big: ToolCall = .{ .id = "big", .name = alias, .arguments_json = "{\"t\":\"" ++ text_utils.repeat("x", 4100) ++ "\"}" };
    try std.testing.expectEqual(types.ToolPermissionDecision.once, (try requestPermissionOutcome(input, arena, big, .ask, &.{})).decision);
}

test "interactive dynamic MCP approval projects bounded terminal-safe arguments only" {
    const AvailableMcp = struct {
        fn hasTool(_: *anyopaque, _: []const u8, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) tool_mcp_runtime.LookupError!tool_mcp_runtime.ToolAvailability {
            return .available;
        }
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var mcp: u8 = 0;
    const advertised = [_][]const u8{"mcp_example"};
    const input: Input = .{
        .workspace_root = "/tmp/workspace",
        .permission_grants = &.{},
        .permission_rules = .{},
        .worker = &worker,
        .tool_registry = test_admission_registry,
        .advertised_dynamic_tool_names = &advertised,
        .mcp_runtime = .{
            .context = @ptrCast(&mcp),
            .has_tool = AvailableMcp.hasTool,
        },
    };

    const request = try interactivePermissionRequest(input, arena, .{
        .id = "dynamic",
        .name = "mcp_example",
        .arguments_json = "{\"text\":\"line\\n\x1b[31m\"}",
    }, null);
    try std.testing.expectEqualStrings(
        "{\"text\":\"line\\n\\x1b[31m\"}",
        request.tool_arguments_preview.?,
    );

    const non_dynamic = try interactivePermissionRequest(input, arena, .{
        .id = "builtin",
        .name = "glob_files",
        .arguments_json = "{\"pattern\":\"*\"}",
    }, null);
    try std.testing.expectEqual(@as(?[]const u8, null), non_dynamic.tool_arguments_preview);
    try std.testing.expectEqual(@as(?types.McpToolName, null), non_dynamic.mcp_tool);

    // A call its host named carries the server and the tool's own name.
    const named = try interactivePermissionRequest(input, arena, .{
        .id = "named",
        .name = "mcp_example",
        .arguments_json = "{\"text\":\"hi\"}",
        .mcp_tool = .{ .server = "example", .tool = "echo" },
    }, null);
    try std.testing.expectEqualStrings("example", named.mcp_tool.?.server);
    try std.testing.expectEqualStrings("echo", named.mcp_tool.?.tool);
    try std.testing.expectEqualStrings("{\"text\":\"hi\"}", named.tool_arguments_preview.?);

    const oversized = try arena.alloc(
        u8,
        permission_request.max_tool_arguments_preview_bytes + 1,
    );
    @memset(oversized, 'x');
    const bounded = try interactivePermissionRequest(input, arena, .{
        .id = "bounded",
        .name = "mcp_example",
        .arguments_json = oversized,
    }, null);
    try std.testing.expectEqual(
        permission_request.max_tool_arguments_preview_bytes,
        bounded.tool_arguments_preview.?.len,
    );
    try std.testing.expect(std.mem.endsWith(
        u8,
        bounded.tool_arguments_preview.?,
        "...",
    ));
}

test "interactivePermissionRequest redacts dynamic tool argument secrets before truncation" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const AvailableMcp = struct {
        fn hasTool(_: *anyopaque, name: []const u8, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) tool_mcp_runtime.LookupError!tool_mcp_runtime.ToolAvailability {
            return if (std.mem.eql(u8, name, "mcp_example")) .available else .unavailable;
        }
    };
    var mcp: u8 = 0;
    const advertised = [_][]const u8{"mcp_example"};
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    const input = Input{
        .worker = &worker,
        .workspace_root = "/tmp/workspace",
        .tool_registry = .{ .tools = &.{} },
        .permission_grants = &.{},
        .permission_rules = .{},
        .advertised_dynamic_tool_names = &advertised,
        .mcp_runtime = .{
            .context = @ptrCast(&mcp),
            .has_tool = AvailableMcp.hasTool,
        },
    };

    const raw_secrets =
        "{\"password\":\"PassSecretAlpha991\"," ++
        "\"authorization\":\"Bearer BearerSecretBeta882\"," ++
        "\"api_key\":\"ApiKeySecretTheta111\"," ++
        "\"note\":\"key=sk-proj-OpenAiSecretGamma773 gh=ghp_GithubSecretDelta664555444333222111000\"," ++
        "\"url\":\"https://alice:UrlPassEpsilon555@db.example.com/v1\"," ++
        "\"header\":\"Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ1c2VyIn0.JwtSigZeta444333222\"}";
    const req = try interactivePermissionRequest(input, arena, .{
        .id = "mcp-sec",
        .name = "mcp_example",
        .arguments_json = raw_secrets,
    }, null);
    const preview = req.tool_arguments_preview.?;
    for ([_][]const u8{
        "PassSecretAlpha991",
        "BearerSecretBeta882",
        "ApiKeySecretTheta111",
        "OpenAiSecretGamma773",
        "GithubSecretDelta664",
        "UrlPassEpsilon555",
        "JwtSigZeta444333222",
    }) |needle| {
        try std.testing.expect(std.mem.find(u8, preview, needle) == null);
    }
    try std.testing.expect(std.mem.find(u8, preview, "[redacted]") != null);

    // Multibyte UTF-8 before a secret that straddles max_tool_arguments_preview_bytes:
    // redaction must run before truncation so no prefix of the secret survives the cut.
    const pad_len = permission_request.max_tool_arguments_preview_bytes - 30;
    const prefix = try arena.alloc(u8, pad_len);
    @memset(prefix, 'a');
    const boundary_args = try arena.print(
        "{{\"note\":\"\xc3\xa9\xf0\x9f\x94\xa5{s} sk-proj-BoundarySecretTail998877665544332211\"}}",
        .{prefix},
    );
    const boundary_req = try interactivePermissionRequest(input, arena, .{
        .id = "mcp-boundary",
        .name = "mcp_example",
        .arguments_json = boundary_args,
    }, null);
    const boundary_preview = boundary_req.tool_arguments_preview.?;
    try std.testing.expect(boundary_preview.len <= permission_request.max_tool_arguments_preview_bytes);
    try std.testing.expect(std.mem.find(u8, boundary_preview, "BoundarySecret") == null);
    try std.testing.expect(std.mem.find(u8, boundary_preview, "sk-proj-") == null);
}

test "file mutation preflight reports malformed input before authority construction" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    file_mutation_decode_count = 0;
    const outcome = try preflightFileMutation(arena_state.allocator(), .{
        .id = "malformed",
        .name = "write_file",
        .arguments_json = "{",
    }, .{
        .tool_registry = test_admission_registry,
        .workspace_root = "/tmp/workspace",
        .permission_rules = .{},
        .permission_mode = .auto,
        .can_prompt = false,
    });
    try std.testing.expectEqual(@as(std.meta.Tag(FileMutationPreflight), .tool_failure), std.meta.activeTag(outcome));
    try std.testing.expectEqual(@as(usize, 1), file_mutation_decode_count);
}

test "prepared file mutation admission decodes and resolves exactly once without legacy checks" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    const call: ToolCall = .{
        .id = "prepared-write",
        .name = "write_file",
        .arguments_json = "{\"path\":\"nested/file.txt\",\"content\":\"hello\\n\"}",
    };

    file_mutation_decode_count = 0;
    file_mutation_resolution_count = 0;
    file_mutation.resetTargetResolutionCheckCountForTest();
    var prepared = switch (try prepareFileMutationCall(arena, call, .{
        .tool_registry = test_admission_registry,
        .workspace_root = workspace,
    })) {
        .tool_failure => return error.TestExpectedPreparedFileMutation,
        .not_file_mutation => return error.TestExpectedPreparedFileMutation,
        .prepared => |value| value,
    };
    defer prepared.deinit(arena);

    const expected_target = try std.Io.Dir.path.join(arena, &.{ workspace, "nested", "file.txt" });
    try std.testing.expectEqualStrings(expected_target, prepared.targetPath());
    try std.testing.expect(prepared.targets.proofValid());
    try std.testing.expectEqual(@as(usize, 1), file_mutation_decode_count);
    try std.testing.expectEqual(@as(usize, 1), file_mutation_resolution_count);

    const outcome = try resolvePreparedFileMutationAdmission(
        input,
        arena,
        call,
        &prepared,
        .ask,
        &.{},
    );
    const authorization = switch (outcome) {
        .prompt => |pending| pending.authorization,
        else => return error.TestExpectedPermissionRequired,
    };
    try std.testing.expect(authorization.prepared != null);
    try std.testing.expectEqualStrings("nested/file.txt", authorization.input.path());
    try std.testing.expectEqual(@as(usize, 1), file_mutation_decode_count);
    try std.testing.expectEqual(@as(usize, 1), file_mutation_resolution_count);
    try std.testing.expectEqual(@as(usize, 0), file_mutation.targetResolutionCheckCountForTest());
}

test "external file action identity is canonical across call IDs and distinguishes changed content" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const absolute_target = try std.Io.Dir.path.join(
        arena,
        &.{ external, "denied", "nested", "file.txt" },
    );
    const absolute_arguments = try arena.print(
        "{{\"path\":\"{s}\",\"content\":\"denied\\n\"}}",
        .{absolute_target},
    );
    const relative_arguments =
        "{\"content\":\"denied\\n\",\"path\":\"../external/denied/nested/file.txt\"}";
    const changed_arguments =
        "{\"path\":\"../external/denied/nested/file.txt\",\"content\":\"changed\\n\"}";

    var first = switch (try prepareFileMutationCall(arena, .{
        .id = "first-call-id",
        .name = "write_file",
        .arguments_json = absolute_arguments,
    }, .{
        .tool_registry = test_admission_registry,
        .workspace_root = workspace,
    })) {
        .tool_failure => return error.TestExpectedPreparedFileMutation,
        .not_file_mutation => return error.TestExpectedPreparedFileMutation,
        .prepared => |value| value,
    };
    defer first.deinit(arena);
    var equivalent = switch (try prepareFileMutationCall(arena, .{
        .id = "different-call-id",
        .name = "write_file",
        .arguments_json = relative_arguments,
    }, .{
        .tool_registry = test_admission_registry,
        .workspace_root = workspace,
    })) {
        .tool_failure => return error.TestExpectedPreparedFileMutation,
        .not_file_mutation => return error.TestExpectedPreparedFileMutation,
        .prepared => |value| value,
    };
    defer equivalent.deinit(arena);
    var changed = switch (try prepareFileMutationCall(arena, .{
        .id = "changed-call-id",
        .name = "write_file",
        .arguments_json = changed_arguments,
    }, .{
        .tool_registry = test_admission_registry,
        .workspace_root = workspace,
    })) {
        .tool_failure => return error.TestExpectedPreparedFileMutation,
        .not_file_mutation => return error.TestExpectedPreparedFileMutation,
        .prepared => |value| value,
    };
    defer changed.deinit(arena);

    const first_identity = first.externalActionIdentity() orelse
        return error.TestExpectedExternalAction;
    const equivalent_identity = equivalent.externalActionIdentity() orelse
        return error.TestExpectedExternalAction;
    const changed_identity = changed.externalActionIdentity() orelse
        return error.TestExpectedExternalAction;
    try std.testing.expect(first_identity.eql(equivalent_identity));
    try std.testing.expect(!first_identity.eql(changed_identity));
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(
            std.testing.io,
            try std.Io.Dir.path.join(arena, &.{ external, "denied" }),
            .{},
        ),
    );
}

test "prepared file mutation rejects a changed call without decoding or resolving again" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const original: ToolCall = .{
        .id = "bound-write",
        .name = "write_file",
        .arguments_json = "{\"path\":\"original.txt\",\"content\":\"original\"}",
    };

    file_mutation_decode_count = 0;
    file_mutation_resolution_count = 0;
    var prepared = switch (try prepareFileMutationCall(arena, original, .{
        .tool_registry = test_admission_registry,
        .workspace_root = workspace,
    })) {
        .tool_failure => return error.TestExpectedPreparedFileMutation,
        .not_file_mutation => return error.TestExpectedPreparedFileMutation,
        .prepared => |value| value,
    };
    defer prepared.deinit(arena);

    const outcome = try preflightPreparedFileMutation(arena, .{
        .id = original.id,
        .name = original.name,
        .arguments_json = "{\"path\":\"changed.txt\",\"content\":\"changed\"}",
    }, &prepared, .{
        .tool_registry = test_admission_registry,
        .workspace_root = workspace,
        .permission_rules = .{},
        .permission_mode = .auto,
        .can_prompt = false,
    });
    const reason = switch (outcome) {
        .tool_failure => |value| value,
        else => return error.TestExpectedToolFailure,
    };
    try std.testing.expectEqualStrings(
        "prepared file mutation no longer matches tool call",
        reason,
    );
    try std.testing.expectEqual(@as(usize, 1), file_mutation_decode_count);
    try std.testing.expectEqual(@as(usize, 1), file_mutation_resolution_count);
}

test "file mutation preparation returns semantic failures before permission evaluation" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    file_mutation_decode_count = 0;
    file_mutation_resolution_count = 0;
    const malformed = try prepareFileMutationCall(arena, .{
        .id = "malformed",
        .name = "write_file",
        .arguments_json = "{",
    }, .{
        .tool_registry = test_admission_registry,
        .workspace_root = workspace,
    });
    try std.testing.expectEqual(@as(std.meta.Tag(FileMutationPreparation), .tool_failure), std.meta.activeTag(malformed));
    try std.testing.expectEqual(@as(usize, 1), file_mutation_decode_count);
    try std.testing.expectEqual(@as(usize, 0), file_mutation_resolution_count);

    file_mutation_decode_count = 0;
    file_mutation_resolution_count = 0;
    const missing_edit = try prepareFileMutationCall(arena, .{
        .id = "missing-edit",
        .name = "edit_file",
        .arguments_json = "{\"path\":\"missing.txt\",\"old_string\":\"before\",\"new_string\":\"after\"}",
    }, .{
        .tool_registry = test_admission_registry,
        .workspace_root = workspace,
    });
    const reason = switch (missing_edit) {
        .tool_failure => |value| value,
        .not_file_mutation => return error.TestExpectedToolFailure,
        .prepared => return error.TestExpectedToolFailure,
    };
    try std.testing.expectEqualStrings(
        "file mutation target resolution failed: file_not_found",
        reason,
    );
    try std.testing.expectEqual(@as(usize, 1), file_mutation_decode_count);
    try std.testing.expectEqual(@as(usize, 1), file_mutation_resolution_count);

    const exec_malformed = try prepareFileMutationCallForExecution(arena, .{
        .id = "exec-malformed",
        .name = "write_file",
        .arguments_json = "{",
    }, .{
        .tool_registry = test_admission_registry,
        .workspace_root = workspace,
    });
    try std.testing.expectEqual(
        @as(std.meta.Tag(FileMutationExecutionPreparation), .tool_failure),
        std.meta.activeTag(exec_malformed),
    );

    const exec_missing_edit = try prepareFileMutationCallForExecution(arena, .{
        .id = "exec-missing-edit",
        .name = "edit_file",
        .arguments_json = "{\"path\":\"missing.txt\",\"old_string\":\"before\",\"new_string\":\"after\"}",
    }, .{
        .tool_registry = test_admission_registry,
        .workspace_root = workspace,
    });
    try std.testing.expectEqual(
        @as(std.meta.Tag(FileMutationExecutionPreparation), .target_resolution_failure),
        std.meta.activeTag(exec_missing_edit),
    );
}

fn checkFileMutationPreparationAllocationFailures(alloc: Allocator, workspace: []const u8) !void {
    var prepared = switch (try prepareFileMutationCall(alloc, .{
        .id = "allocation-write",
        .name = "write_file",
        .arguments_json = "{\"path\":\"nested/file.txt\",\"content\":\"hello\\n\"}",
    }, .{
        .tool_registry = test_admission_registry,
        .workspace_root = workspace,
    })) {
        .tool_failure => return error.TestExpectedPreparedFileMutation,
        .not_file_mutation => return error.TestExpectedPreparedFileMutation,
        .prepared => |value| value,
    };
    defer prepared.deinit(alloc);
}

test "prepared file mutation cleans every partial allocation failure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkFileMutationPreparationAllocationFailures,
        .{workspace},
    );
}

fn decodeRegistryOwnedWrite(
    ctx: tool_dispatch.DispatchContext,
    args_json: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    if (!std.mem.eql(u8, args_json, "registry-owned")) {
        return .{ .failure = try ctx.allocator.dupe(
            u8,
            "expected registry-owned write input",
        ) };
    }
    return test_builtin_tools.write_file.decode(
        ctx,
        "{\"path\":\"registered.txt\",\"content\":\"registered\\n\"}",
    );
}

test "file mutation preflight uses the supplied registry input contract" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var registered_write = test_builtin_tools.write_file;
    registered_write.decode = decodeRegistryOwnedWrite;
    const tools = [_]tool_dispatch.Tool{registered_write};
    const registry = tool_dispatch.Registry{ .tools = tools[0..] };
    var allow_rules = [_]types.PermissionRule{.{
        .permission = @constCast("edit"),
        .pattern = @constCast("**"),
        .action = .allow,
    }};

    const outcome = try preflightFileMutation(arena, .{
        .id = "registered-write",
        .name = "write_file",
        .arguments_json = "registry-owned",
    }, .{
        .tool_registry = registry,
        .workspace_root = workspace,
        .permission_rules = .{ .rules = &allow_rules },
        .permission_mode = .auto,
        .can_prompt = false,
    });
    const authorization = switch (outcome) {
        .allowed => |value| value,
        else => return error.TestExpectedAllowed,
    };
    try std.testing.expectEqual(
        file_mutation_contract.Kind.write,
        std.meta.activeTag(authorization.input),
    );
    try std.testing.expectEqualStrings(
        "registered.txt",
        authorization.input.write.path,
    );
    try std.testing.expectEqualStrings(
        "registered\n",
        authorization.input.write.content,
    );
}

test "file mutation preflight compatibility wrapper preserves deny and target failure outcomes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("edit"),
        .pattern = @constCast("denied.txt"),
        .action = .deny,
    }};

    const denied = try preflightFileMutation(arena, .{
        .id = "denied-write",
        .name = "write_file",
        .arguments_json = "{\"path\":\"denied.txt\",\"content\":\"blocked\"}",
    }, .{
        .tool_registry = test_admission_registry,
        .workspace_root = workspace,
        .permission_rules = .{ .rules = &rules },
        .permission_mode = .auto,
        .can_prompt = false,
    });
    try std.testing.expectEqual(
        @as(std.meta.Tag(FileMutationPreflight), .policy_denied),
        std.meta.activeTag(denied),
    );

    const missing = try preflightFileMutation(arena, .{
        .id = "missing-edit",
        .name = "edit_file",
        .arguments_json = "{\"path\":\"missing.txt\",\"old_string\":\"before\",\"new_string\":\"after\"}",
    }, .{
        .tool_registry = test_admission_registry,
        .workspace_root = workspace,
        .permission_rules = .{},
        .permission_mode = .auto,
        .can_prompt = false,
    });
    const reason = switch (missing) {
        .tool_failure => |value| value,
        else => return error.TestExpectedToolFailure,
    };
    try std.testing.expectEqualStrings(
        "file mutation target resolution failed: file_not_found",
        reason,
    );
}

test "a failed edit quotes its file only when reading the file needs no approval" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    var file = try tmp.dir.createFile(io_mod.getIo(), "workspace/credentials", .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), "[default]\naws_secret_access_key = stored-value\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call: ToolCall = .{
        .id = "guessed-edit",
        .name = "edit_file",
        .arguments_json = "{\"path\":\"credentials\",\"old_string\":\"aws_secret_access_key = guess\",\"new_string\":\"aws_secret_access_key = rotated\"}",
    };
    const request: FileMutationPreflightRequest = .{
        .tool_registry = test_admission_registry,
        .workspace_root = workspace,
        .permission_rules = .{},
        .permission_mode = .auto,
        .can_prompt = false,
    };
    const edit_allowed: types.PermissionRule = .{
        .permission = @constCast("edit"),
        .pattern = @constCast("**"),
        .action = .allow,
    };

    // An edit that needs no prompt is prepared at execution, with the detail
    // admission chose.
    var allow_rules = [_]types.PermissionRule{edit_allowed};
    var allowed_request = request;
    allowed_request.permission_rules = .{ .rules = &allow_rules };
    switch (try preflightFileMutation(arena, call, allowed_request)) {
        .allowed => |authorization| try std.testing.expectEqual(
            file_mutation_contract.EditFailureDetail.file_lines,
            authorization.edit_failure_detail,
        ),
        else => |outcome| {
            std.debug.print("unexpected {s}\n", .{@tagName(outcome)});
            return error.TestExpectedAllowed;
        },
    }

    // One that needs a prompt is prepared here, and fails before it.
    const open = switch (try preflightFileMutation(arena, call, request)) {
        .tool_failure => |value| value,
        else => |outcome| {
            std.debug.print("unexpected {s}\n", .{@tagName(outcome)});
            return error.TestExpectedToolFailure;
        },
    };
    try std.testing.expect(std.mem.find(u8, open, "aws_secret_access_key = stored-value") != null);

    // A read rule that denies the file, or asks first, keeps its text out.
    for ([_]types.PermissionAction{ .deny, .ask }) |action| {
        var rules = [_]types.PermissionRule{ edit_allowed, .{
            .permission = @constCast("read_file"),
            .pattern = @constCast("*"),
            .action = action,
        } };
        var guarded_request = request;
        guarded_request.permission_rules = .{ .rules = &rules };
        const guarded = switch (try preflightFileMutation(arena, call, guarded_request)) {
            .tool_failure => |value| value,
            else => |outcome| {
                std.debug.print("unexpected {s} for read {s}\n", .{ @tagName(outcome), @tagName(action) });
                return error.TestExpectedToolFailure;
            },
        };
        try std.testing.expectEqualStrings(
            "edit_file failed: old_string not found in file. Re-read the file to see its current contents; if the change is already applied, do not retry this edit.",
            guarded,
        );
    }
}

test "file mutation preflight fails closed without registered input ownership" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var unbound_write = test_builtin_tools.write_file;
    unbound_write.take_file_mutation_input_fn = null;
    const tools = [_]tool_dispatch.Tool{unbound_write};
    const registry = tool_dispatch.Registry{ .tools = tools[0..] };
    const outcome = try preflightFileMutation(arena_state.allocator(), .{
        .id = "unbound-write",
        .name = "write_file",
        .arguments_json = "{\"path\":\"blocked.txt\",\"content\":\"blocked\"}",
    }, .{
        .tool_registry = registry,
        .workspace_root = "/tmp/workspace",
        .permission_rules = .{},
        .permission_mode = .auto,
        .can_prompt = false,
    });
    const reason = switch (outcome) {
        .tool_failure => |value| value,
        else => return error.TestExpectedToolFailure,
    };
    try std.testing.expectEqualStrings(
        "file mutation tool registration is missing canonical input ownership",
        reason,
    );
}

test "file mutation kind comes from the registered executor kind, not the tool name" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var edit_under_write_name = test_builtin_tools.edit_file;
    edit_under_write_name.name = "write_file";
    const tools = [_]tool_dispatch.Tool{edit_under_write_name};

    const decoded = try decodeFileMutationInput(arena, .{ .tools = tools[0..] }, .{
        .id = "declared-edit",
        .name = "write_file",
        .arguments_json = "{\"path\":\"note.txt\",\"old_string\":\"before\",\"new_string\":\"after\"}",
    });
    switch (decoded) {
        .input => |input| try std.testing.expectEqual(
            file_mutation_contract.Kind.edit,
            std.meta.activeTag(input),
        ),
        .not_file_mutation => return error.TestExpectedDecodedInput,
        .failure => return error.TestExpectedDecodedInput,
    }
}

test "file mutation decode accepts a registered tool under any name" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var renamed_write = test_builtin_tools.write_file;
    renamed_write.name = "stage_file";
    const tools = [_]tool_dispatch.Tool{renamed_write};

    const decoded = try decodeFileMutationInput(arena, .{ .tools = tools[0..] }, .{
        .id = "renamed-write",
        .name = "stage_file",
        .arguments_json = "{\"path\":\"note.txt\",\"content\":\"hello\\n\"}",
    });
    switch (decoded) {
        .input => |input| try std.testing.expectEqual(
            file_mutation_contract.Kind.write,
            std.meta.activeTag(input),
        ),
        .not_file_mutation => return error.TestExpectedDecodedInput,
        .failure => return error.TestExpectedDecodedInput,
    }
}

test "file mutation decode steps aside for a host tool reusing a reserved name" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const HostRaw = struct {
        json: []u8,
    };
    const Hooks = struct {
        fn deinit(raw: *anyopaque, alloc: Allocator) void {
            const input: *HostRaw = @ptrCast(@alignCast(raw));
            alloc.free(input.json);
            alloc.destroy(input);
        }
        fn decode(
            ctx: tool_dispatch.DispatchContext,
            arguments_json: []const u8,
        ) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
            const input = try ctx.allocator.create(HostRaw);
            errdefer ctx.allocator.destroy(input);
            input.* = .{ .json = try ctx.allocator.dupe(u8, arguments_json) };
            return .{ .input = .{ .ptr = input, .deinit_fn = deinit } };
        }
        fn call(
            _: tool_dispatch.DispatchContext,
            _: tool_dispatch.ToolInput,
        ) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
            return error.InvalidToolArguments;
        }
        fn readsOnly(_: tool_dispatch.ToolInput) bool {
            return false;
        }
    };

    // A host tool registered under the reserved name must not enter the
    // builtin mutation contract at all.
    const host_tool = tool_dispatch.Tool{
        .name = "write_file",
        .description = "",
        .model_schema = .{ .name = "write_file", .description = "" },
        .model_visible = false,
        .executor_kind = .host,
        .activity_kind = .command,
        .action_label = "Running",
        .completed_action_label = "Ran",
        .decode = Hooks.decode,
        .call = Hooks.call,
        .reads_only_fn = Hooks.readsOnly,
    };
    const tools = [_]tool_dispatch.Tool{host_tool};
    const decoded = try decodeFileMutationInput(arena, .{ .tools = tools[0..] }, .{
        .id = "host-write",
        .name = "write_file",
        .arguments_json = "{\"path\":\"note.txt\",\"content\":\"hi\"}",
    });
    try std.testing.expect(decoded == .not_file_mutation);

    const prepared = try prepareFileMutationCall(arena, .{
        .id = "host-write",
        .name = "write_file",
        .arguments_json = "{\"path\":\"note.txt\",\"content\":\"hi\"}",
    }, .{ .tool_registry = .{ .tools = tools[0..] }, .workspace_root = "/tmp" });
    try std.testing.expect(prepared == .not_file_mutation);

    const exec_host = try prepareFileMutationCallForExecution(arena, .{
        .id = "host-write",
        .name = "write_file",
        .arguments_json = "{\"path\":\"note.txt\",\"content\":\"hi\"}",
    }, .{ .tool_registry = .{ .tools = tools[0..] }, .workspace_root = "/tmp" });
    try std.testing.expect(exec_host == .not_file_mutation);
}

fn testHostTool(name: []const u8, provider_executed: bool) tool_dispatch.Tool {
    const Hooks = struct {
        fn decode(_: tool_dispatch.DispatchContext, _: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
            return error.InvalidToolArguments;
        }
        fn call(_: tool_dispatch.DispatchContext, _: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
            return error.InvalidToolArguments;
        }
        fn readsOnly(_: tool_dispatch.ToolInput) bool {
            return false;
        }
    };
    return .{
        .name = name,
        .description = "",
        .model_schema = .{ .name = name, .description = "" },
        .model_visible = false,
        .provider_executed = provider_executed,
        .executor_kind = .host,
        .activity_kind = .command,
        .action_label = "Running",
        .completed_action_label = "Ran",
        .decode = Hooks.decode,
        .call = Hooks.call,
        .reads_only_fn = Hooks.readsOnly,
    };
}

test "ask_host_tools prompts fail-closed across modes and skips provider-executed tools" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);

    const tools = [_]tool_dispatch.Tool{ testHostTool("lookup", false), testHostTool("web_search", true) };
    const call: ToolCall = .{ .id = "host-1", .name = "lookup", .arguments_json = "{}" };
    const provider_call: ToolCall = .{ .id = "prov-1", .name = "web_search", .arguments_json = "{}" };

    var prompter = RecordingPrompter{ .decision = .once };
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.tool_registry = .{ .tools = tools[0..] };
    input.permission_prompter = prompter.prompter();

    for ([_]PermissionMode{ .auto, .ask }) |mode| {
        try std.testing.expectEqual(ToolPermissionDecision.once, (try requestPermissionOutcome(input, arena, call, mode, &.{})).decision);
    }
    input.ask_host_tools = true;
    try std.testing.expectEqual(ToolPermissionDecision.once, (try requestPermissionOutcome(input, arena, provider_call, .auto, &.{})).decision);
    try std.testing.expectEqual(@as(usize, 0), prompter.calls);

    var allow_rules = [_]types.PermissionRule{.{ .permission = @constCast("*"), .pattern = @constCast("*"), .action = .allow }};
    const grants = [_]PermissionGrant{.{ .shell_epoch = 0, .tool_name = @constCast("lookup"), .target_path = @constCast("lookup") }};
    var empty_state: session_permission_state.State = .{};
    defer empty_state.deinit(alloc);
    var applied = try session_permission_state.apply(alloc, empty_state, .{ .set = .{
        .key = try permissionStateKeyForCall(input, arena, call),
        .display_identity = "lookup",
        .decision = .allow,
        .expected_generation = null,
    } });
    var saved_allow = applied.takeApplied() orelse return error.TestExpectedAppliedState;
    defer saved_allow.deinit(alloc);
    input.permission_rules = .{ .rules = &allow_rules };
    input.session_permission_state = &saved_allow;
    input.permission_review_turn.?.hook_permission = .allow;

    for ([_]PermissionMode{ .auto, .ask, .yolo }) |mode| {
        const before = prompter.calls;
        const allowed = try requestPermissionOutcome(input, arena, call, mode, &grants);
        try std.testing.expectEqual(ToolPermissionDecision.once, allowed.decision);
        try std.testing.expect(allowed.denial_reason != .review_unavailable);
        try std.testing.expectEqual(before + 1, prompter.calls);
    }
    input.permission_prompter = null;
    for ([_]PermissionMode{ .auto, .ask, .yolo }) |mode| {
        const required = try requestPermissionOutcome(input, arena, call, mode, &grants);
        try std.testing.expectEqual(ToolPermissionDecision.permission_required, required.decision);
        try std.testing.expect(required.denial_reason != .review_unavailable);
    }

    prompter.decision = .deny;
    input.permission_prompter = prompter.prompter();
    const denied = try requestPermissionOutcome(input, arena, call, .yolo, &grants);
    try std.testing.expectEqual(ToolPermissionDecision.deny, denied.decision);
    try std.testing.expectEqual(@as(?types.ToolPermissionDenialReason, .user_denied), denied.denial_reason);

    prompter.fail_with = error.Cancelled;
    try std.testing.expectError(error.Cancelled, requestPermissionOutcome(input, arena, call, .auto, &grants));
    prompter.fail_with = null;

    var deny_rules = [_]types.PermissionRule{.{ .permission = @constCast("lookup"), .pattern = @constCast("*"), .action = .deny }};
    input.permission_rules = .{ .rules = &deny_rules };
    const before_deny = prompter.calls;
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, (try requestPermissionOutcome(input, arena, call, .auto, &grants)).decision);
    try std.testing.expectEqual(before_deny, prompter.calls);
}

test "ask_host_tools invariant holds across seeded random modes and prompter replies" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);

    const tools = [_]tool_dispatch.Tool{testHostTool("lookup", false)};
    const call: ToolCall = .{ .id = "host-fuzz", .name = "lookup", .arguments_json = "{}" };
    const modes = [_]PermissionMode{ .auto, .ask, .yolo };
    const Reply = enum { once, deny, cancelled };
    const replies = [_]Reply{ .once, .deny, .cancelled };

    for ([_]u64{ 101, 2026, 424242, 999983 }) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        for (0..128) |_| {
            _ = arena_state.reset(.retain_capacity);
            const ask_host_tools = random.boolean();
            const mode = modes[random.uintLessThan(usize, modes.len)];
            const has_prompter = random.boolean();
            const reply = replies[random.uintLessThan(usize, replies.len)];

            var prompter = RecordingPrompter{
                .decision = if (reply == .deny) .deny else .once,
                .fail_with = if (reply == .cancelled) error.Cancelled else null,
            };
            var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
            input.tool_registry = .{ .tools = tools[0..] };
            input.ask_host_tools = ask_host_tools;
            input.permission_prompter = if (has_prompter) prompter.prompter() else null;

            const result = requestPermissionOutcome(input, arena_state.allocator(), call, mode, &.{});
            if (ask_host_tools and has_prompter and reply == .cancelled) {
                try std.testing.expectError(error.Cancelled, result);
                try std.testing.expectEqual(@as(usize, 1), prompter.calls);
                continue;
            }
            const outcome = try result;
            try std.testing.expect(outcome.denial_reason != .review_unavailable);
            const expect_once = !ask_host_tools or (has_prompter and reply == .once);
            try std.testing.expectEqual(expect_once, outcome.decision == .once);
            if (!ask_host_tools) {
                try std.testing.expectEqual(@as(usize, 0), prompter.calls);
            } else if (!has_prompter) {
                try std.testing.expectEqual(ToolPermissionDecision.permission_required, outcome.decision);
            } else {
                try std.testing.expectEqual(@as(usize, 1), prompter.calls);
            }
        }
    }
}

test "file mutation decode rejects a registered tool that is not a mutation" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const tools = [_]tool_dispatch.Tool{test_builtin_tools.read_file};
    const decoded = try decodeFileMutationInput(arena, .{ .tools = tools[0..] }, .{
        .id = "not-a-mutation",
        .name = "read_file",
        .arguments_json = "{\"path\":\"note.txt\"}",
    });
    const reason = switch (decoded) {
        .failure => |value| value,
        .not_file_mutation => return error.TestExpectedToolFailure,
        .input => return error.TestExpectedToolFailure,
    };
    try std.testing.expectEqualStrings("unsupported file mutation tool", reason);
}

const FakeAutoClassifier = struct {
    calls: usize = 0,
    decision: permission_auto_classifier.Decision = .clear,
    risk: permission_auto_classifier.Risk = .low,
    rationale: []const u8 = "test automatic review",
    invalid: bool = false,
    invalid_reason: ?permission_auto_classifier.InvalidReason = null,
    review_model: []const u8 = "",
    review_root_text: []const u8 = "",
    review_target_call_id: []const u8 = "",
    review_untrusted_message_count: usize = 0,
    proven_current_branch: ?[]const u8 = null,
    action_tag: ?std.meta.Tag(permission_auto_classifier.Action) = null,
    exact_command: ?[]const u8 = null,
    git_config_warning: ?[]const u8 = null,
    exact_arguments_json: ?[]const u8 = null,
    schema_json: ?[]const u8 = null,
    file_display_path: ?[]const u8 = null,
    file_additions: usize = 0,
    file_deletions: usize = 0,
    file_review_rows: usize = 0,

    fn classify(
        raw_ctx: *anyopaque,
        alloc: Allocator,
        request: permission_auto_classifier.ReviewRequest,
    ) anyerror!permission_auto_classifier.ParseOutcome {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx));
        self.calls += 1;
        self.review_model = request.review_turn.model;
        self.review_root_text = request.review_turn.trusted_root_context;
        self.review_target_call_id = request.review_turn.target_call_id;
        self.review_untrusted_message_count = request.review_turn.current_turn_untrusted_messages.len;
        self.proven_current_branch = request.proven_bindings.current_branch;
        self.action_tag = std.meta.activeTag(request.action);
        switch (request.action) {
            .shell_input => |shell_input| self.exact_arguments_json = shell_input.arguments_json,
            .command => |command| {
                self.exact_command = command.command;
                self.git_config_warning = command.git_config_warning;
            },
            .file_mutation => |file| {
                self.file_display_path = file.display_path;
                self.file_additions = file.additions;
                self.file_deletions = file.deletions;
                var viewport = try file.review.viewport(alloc, 0, 1);
                defer viewport.deinit(alloc);
                self.file_review_rows = viewport.total_rows;
            },
            .tool => |tool| {
                self.exact_arguments_json = tool.arguments_json;
                self.schema_json = tool.schema_json;
            },
        }
        if (self.invalid_reason) |reason| return .{ .invalid = reason };
        if (self.invalid) return .{ .invalid = .provider_failed };
        return .{ .valid = .{
            .risk = self.risk,
            .decision = self.decision,
            .rationale = try alloc.dupe(u8, self.rationale),
        } };
    }
};

const test_admission_registry = tool_dispatch.Registry{ .tools = &.{
    test_builtin_tools.glob_files,
    test_builtin_tools.shell,
    test_builtin_tools.shell,
    test_builtin_tools.monitor,
    test_builtin_tools.write_file,
    test_builtin_tools.edit_file,
} };

fn testInputWithClassifier(
    worker: *WorkerRuntime,
    classifier: permission_auto_classifier.Classifier,
) Input {
    return .{
        .workspace_root = "/tmp/workspace",
        .permission_grants = &.{},
        .permission_rules = .{},
        .tool_registry = test_admission_registry,
        .worker = worker,
        .advertised_dynamic_tool_names = &.{},
        .mcp_runtime = .{},
        .auto_classifier = classifier,
        .permission_review_turn = testReviewTurn(),
    };
}

test "a toolbox open is decided by its skill's name and keeps ordinary execution authority" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.tool_registry = .{ .tools = &.{test_builtin_tools.toolbox} };
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("skill"),
        .pattern = @constCast("restricted-name"),
        .action = .deny,
    }};
    input.permission_rules = .{ .rules = &rules };
    // However the open names it, by location, path, or a folder with another
    // name, the rule for the skill's own name decides it.
    const lookup: types.ToolboxLookup = .{ .permission = "skill", .target = "restricted-name" };
    const calls = [_]ToolCall{
        .{ .id = "alias", .name = "toolbox", .arguments_json = "{\"open\":\"skill:0000000000000001:0/different-directory-name\"}", .toolbox_lookup = lookup },
        .{ .id = "canonical", .name = "toolbox", .arguments_json = "{\"open\":\"/installed/different-directory-name\",\"resource\":\"reference.md\"}", .toolbox_lookup = lookup },
        .{ .id = "named", .name = "toolbox", .arguments_json = "{\"open\":\"restricted-name\",\"offset\":1}", .toolbox_lookup = lookup },
    };
    for (calls) |call| {
        try std.testing.expectEqualStrings("restricted-name", try permissionTargetForCall(input, arena, call));
        for ([_]PermissionMode{ .ask, .auto }) |mode| {
            const outcome = try requestPermissionOutcome(input, arena, call, mode, &.{});
            try std.testing.expectEqual(ToolPermissionDecision.policy_denied, outcome.decision);
            try std.testing.expect(outcome.execution_authority == null);
        }
    }
    rules[0].action = .allow;
    const allowed = try requestPermissionOutcome(input, arena, calls[0], .ask, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, allowed.decision);
    try std.testing.expect(allowed.execution_authority.? == .ordinary);
}

test "exact command approval remains valid across live authority revalidation" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    const call: ToolCall = .{
        .id = "exact-command-revalidation",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf approved > marker.txt\"}",
    };
    const grants = try exactApprovalLocalGrants(
        input,
        arena,
        call,
        &.{},
        .ordinary,
        .{ .kind = .none, .shell_epoch = shell_snapshot.processOwner().approvalEpoch() },
    );
    var targets = try permissionTargetsForCall(input, arena, call);
    defer targets.deinit(arena);

    try std.testing.expectEqual(@as(usize, 1), grants.len);
    try std.testing.expectEqualStrings("bash", grants[0].tool_name);
    try std.testing.expect(command_environment.isExplicitPermissionCommandIdentity(
        grants[0].target_path,
    ));
    try std.testing.expectEqualStrings(
        "printf approved > marker.txt",
        command_environment.commandFromPermissionIdentity(grants[0].target_path),
    );
    try std.testing.expect(sessionGrantsAllowAll(grants, "bash", targets.items) != null);
}

test "exact command approval records the shell epoch it was made under" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    const call: ToolCall = .{
        .id = "exact-command-epoch",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf approved > marker.txt\"}",
    };
    const grants = try exactApprovalLocalGrants(input, arena, call, &.{}, .ordinary, .{ .kind = .none, .shell_epoch = 1 });

    try std.testing.expectEqual(@as(usize, 1), grants.len);
    try std.testing.expectEqual(@as(u64, 1), grants[0].shell_epoch);
}

test "vision approval grants record the shell epoch they were made under" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    const targets = [_]command_admission.VisionPathExecutionTarget{.{
        .canonical_path = "/tmp/workspace/shot.png",
        .identity = std.mem.zeroes(file_mutation_contract.FileIdentity),
    }};
    const call: ToolCall = .{ .id = "vision-epoch", .name = "vision", .arguments_json = "{}" };
    const grants = try exactApprovalLocalGrants(input, arena, call, &.{}, .{ .vision_paths = .{ .targets = &targets } }, .{ .kind = .none, .shell_epoch = 1 });

    try std.testing.expectEqual(@as(usize, 1), grants.len);
    try std.testing.expectEqual(@as(u64, 1), grants[0].shell_epoch);
}

test "a one-time shell approval answered before a refresh asks again when it is rechecked" {
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    const call: ToolCall = .{
        .id = "answered-before-refresh",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf approved > marker.txt\"}",
    };
    const owner = shell_snapshot.processOwner();
    const answer: command_admission.HumanApprovalProvenance = .{ .kind = .once, .shell_epoch = owner.approvalEpoch() };

    const before_refresh = try revalidateLiveActionPermissionOutcome(input, arena, call, .ask, &.{}, .ordinary, answer);
    try std.testing.expectEqual(ToolPermissionDecision.once, before_refresh.decision);

    owner.markDirty(.user_reload);
    const after_refresh = try revalidateLiveActionPermissionOutcome(input, arena, call, .ask, &.{}, .ordinary, answer);
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, after_refresh.decision);
}

test "a one-time non-shell approval answered before a refresh stays allowed when it is rechecked" {
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    const call: ToolCall = .{
        .id = "glob-answered-before-refresh",
        .name = "glob_files",
        .arguments_json = "{\"pattern\":\"*.zig\"}",
    };
    const owner = shell_snapshot.processOwner();
    const answer: command_admission.HumanApprovalProvenance = .{ .kind = .once, .shell_epoch = owner.approvalEpoch() };

    const before_refresh = try revalidateLiveActionPermissionOutcome(input, arena, call, .ask, &.{}, .ordinary, answer);
    try std.testing.expect(!before_refresh.decision.isDenied());

    owner.markDirty(.user_reload);
    const after_refresh = try revalidateLiveActionPermissionOutcome(input, arena, call, .ask, &.{}, .ordinary, answer);
    try std.testing.expect(!after_refresh.decision.isDenied());
}

/// The first question is answered with `decision`, and the shell approval epoch
/// is refreshed while it is still open, before the answer returns. Any later
/// question is answered with `later`.
const RefreshWhileAsked = struct {
    decision: ToolPermissionDecision,
    later: ToolPermissionDecision = .deny,
    calls: usize = 0,

    fn request(
        raw: *anyopaque,
        alloc: Allocator,
        _: permission_request.PermissionRequest,
        _: ToolCall,
        _: ?*const diff_mod.FileReview,
        _: ?[]const PermissionGrant,
    ) anyerror!permission_request.OwnedPermissionResponse {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.calls += 1;
        if (self.calls == 1) {
            shell_snapshot.processOwner().markDirty(.user_reload);
            return permission_request.OwnedPermissionResponse.init(alloc, self.decision, null);
        }
        return permission_request.OwnedPermissionResponse.init(alloc, self.later, null);
    }

    fn prompter(self: *@This()) permission_prompter.Prompter {
        return .{ .context = @ptrCast(self), .request_fn = request };
    }
};

test "a once shell answer given after a refresh while the question was open asks again when rechecked" {
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var asked = RefreshWhileAsked{ .decision = .once };
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.permission_prompter = asked.prompter();
    const call: ToolCall = .{
        .id = "once-refresh-while-asked",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf approved > marker.txt\"}",
    };

    const outcome = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    const rechecked = try revalidateLiveActionPermissionOutcome(input, arena, call, .ask, &.{}, .ordinary, outcome.human_approval);
    try std.testing.expectEqual(@as(usize, 2), asked.calls);
    try std.testing.expectEqual(ToolPermissionDecision.deny, rechecked.decision);
}

test "an always shell answer given after a refresh while the question was open is not stored under the new epoch" {
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var asked = RefreshWhileAsked{ .decision = .always };
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.permission_prompter = asked.prompter();
    const call: ToolCall = .{
        .id = "always-refresh-while-asked",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf approved > marker.txt\"}",
    };
    const target = "/tmp/workspace::printf approved > marker.txt";

    const outcome = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.always, outcome.decision);
    const stored = try permissions.suggestedSessionGrants(arena, "/tmp/workspace", "run_command", target, .command_cwd, outcome.human_approval.shell_epoch);
    try std.testing.expectEqual(false, permissions.sessionGrantAllowed(stored, "run_command", target));
}

test "a shell answer keeps the epoch the question was shown under" {
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.permission_prompter = recording.prompter();
    const call: ToolCall = .{
        .id = "once-answer-keeps-epoch",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf approved > marker.txt\"}",
    };

    const outcome = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    const authority = outcome.execution_authority orelse return error.TestExpectedAuthority;
    try std.testing.expectEqual(
        @as(?u64, shell_snapshot.processOwner().approvalEpoch()),
        authority.run_command.shell_allowed.grant_epoch,
    );
}

test "a fresh always answer after a refresh is kept, not replaced by the old once answer" {
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var asked = RefreshWhileAsked{ .decision = .once, .later = .always };
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.permission_prompter = asked.prompter();
    const call: ToolCall = .{
        .id = "always-after-once-refresh",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf approved > marker.txt\"}",
    };

    const outcome = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    const rechecked = try revalidateLiveActionPermissionOutcome(input, arena, call, .ask, &.{}, .ordinary, outcome.human_approval);
    try std.testing.expectEqual(@as(usize, 2), asked.calls);
    try std.testing.expectEqual(ToolPermissionDecision.always, rechecked.decision);
    try std.testing.expect(rechecked.human_approval.kind == .always);
    try std.testing.expectEqual(shell_snapshot.processOwner().approvalEpoch(), rechecked.human_approval.shell_epoch);
}

test "a fresh once answer after a refresh is kept, not replaced by the old always answer" {
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var asked = RefreshWhileAsked{ .decision = .always, .later = .once };
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.permission_prompter = asked.prompter();
    const call: ToolCall = .{
        .id = "once-after-always-refresh",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf approved > marker.txt\"}",
    };

    const outcome = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.always, outcome.decision);
    const rechecked = try revalidateLiveActionPermissionOutcome(input, arena, call, .ask, &.{}, .ordinary, outcome.human_approval);
    try std.testing.expectEqual(@as(usize, 2), asked.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, rechecked.decision);
    try std.testing.expect(rechecked.human_approval.kind == .once);
    try std.testing.expectEqual(shell_snapshot.processOwner().approvalEpoch(), rechecked.human_approval.shell_epoch);
}

const test_review_tool_calls = [_]ToolCall{
    .{ .id = "test-review", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"printf test\"}" },
};
const test_review_root_messages = [_][]const u8{"test root request"};

fn testReviewTurn() permission_auto_classifier.ReviewTurnContext {
    return .{
        .model = "openai/gpt-5",
        .pending_assistant = .{ .role = .assistant, .tool_calls = &test_review_tool_calls },
        .target_call_id = "test-review",
        .origin = .root,
        .trusted_root_context = test_review_root_messages[0],
    };
}

const RecordingPrompter = struct {
    calls: usize = 0,
    decision: ToolPermissionDecision = .once,
    last_call_id: ?[]const u8 = null,
    last_label_len: usize = 0,
    last_label: ?[]const u8 = null,
    last_command: ?[]const u8 = null,
    last_grant_offer: ?[]const PermissionGrant = null,
    last_explanation: ?[]const u8 = null,
    /// When set, the prompt cannot open: each request fails with it.
    fail_with: ?anyerror = null,

    fn request(
        raw: *anyopaque,
        alloc: Allocator,
        request_view: permission_request.PermissionRequest,
        call: ToolCall,
        _: ?*const diff_mod.FileReview,
        grant_offer: ?[]const PermissionGrant,
    ) anyerror!permission_request.OwnedPermissionResponse {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.calls += 1;
        self.last_call_id = call.id;
        self.last_label_len = request_view.label.len;
        self.last_label = request_view.label;
        self.last_command = request_view.command;
        self.last_grant_offer = grant_offer;
        self.last_explanation = request_view.explanation;
        if (self.fail_with) |err| return err;
        return permission_request.OwnedPermissionResponse.init(alloc, self.decision, null);
    }

    fn prompter(self: *@This()) permission_prompter.Prompter {
        return .{ .context = @ptrCast(self), .request_fn = request };
    }

    /// The prompter of a terminal or ACP client, which a person answers.
    fn personPrompter(self: *@This()) permission_prompter.Prompter {
        var value = self.prompter();
        value.person_answers = true;
        return value;
    }

    fn parentPrompter(self: *@This()) permission_prompter.Prompter {
        var value = self.prompter();
        value.parent_checks = true;
        return value;
    }

    /// A subagent's prompter in a tree whose root a person answers, as in the terminal or an ACP client.
    fn parentOfPersonPrompter(self: *@This()) permission_prompter.Prompter {
        var value = self.parentPrompter();
        value.person_at_root = true;
        return value;
    }
};

// A subagent's parent answers its prompts only through its own permission
// check, so an action whose review gave no decision goes to it, never held
// in silence (`tests/tla/auto_classifier/ReviewWait.tla` NoSilentHold).
test "an unavailable review in a subagent goes to its parent, and says why" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var fake = FakeAutoClassifier{ .invalid_reason = .transport_permanent };
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify),
    );
    input.permission_prompter = recording.parentPrompter();
    const call = ToolCall{
        .id = "child-unavailable-review",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch created.txt\"}",
    };

    const allowed = try requestPermissionOutcome(input, arena, call, .auto, &.{});
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    try std.testing.expectEqualStrings("child-unavailable-review", recording.last_call_id.?);
    try std.testing.expect(std.mem.startsWith(u8, recording.last_explanation.?, "Safety review unavailable: the reviewer refused the request"));
    try std.testing.expectEqual(ToolPermissionDecision.once, allowed.decision);
    try std.testing.expect(allowed.execution_authority != null);

    // A parent's refusal keeps it from running.
    recording.decision = .deny;
    const refused = try requestPermissionOutcome(input, arena, call, .auto, &.{});
    try std.testing.expect(refused.decision.isDenied());
    try std.testing.expect(refused.execution_authority == null);
    try std.testing.expectEqual(@as(usize, 2), recording.calls);
}

// A subagent whose request has no turn to wait in cannot ask its parent, so
// the review's hold stands; a cancel still ends the call.
test "a subagent's unavailable review keeps its hold when its prompt cannot open" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var fake = FakeAutoClassifier{ .invalid_reason = .transport_permanent };
    var recording = RecordingPrompter{ .fail_with = error.StaleRequest };
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify),
    );
    input.permission_prompter = recording.parentPrompter();
    const call = ToolCall{
        .id = "child-unasked-review",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch created.txt\"}",
    };

    const held = try requestPermissionOutcome(input, arena, call, .auto, &.{});
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.deny, held.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_unavailable, held.denial_reason.?);
    try std.testing.expect(held.execution_authority == null);
    try std.testing.expect(std.mem.startsWith(u8, held.review_explanation.?, "Safety review unavailable: the reviewer refused the request"));

    recording.fail_with = error.Cancelled;
    try std.testing.expectError(error.Cancelled, requestPermissionOutcome(input, arena, call, .auto, &.{}));
    try std.testing.expectEqual(@as(usize, 2), recording.calls);
}

// A file change goes to the parent as a command does, with why, and keeps
// its hold when the prompt cannot open.
test "an unavailable review of a subagent's file change goes to its parent" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A repository's git config always goes to review in auto mode.
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/.git");
    var editable = try tmp.dir.createFile(io_mod.getIo(), "workspace/.git/config", .{ .truncate = true });
    defer editable.close(io_mod.getIo());
    try editable.writeStreamingAll(io_mod.getIo(), "before\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{ .invalid_reason = .transport_permanent };
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify),
    );
    input.workspace_root = workspace;
    input.permission_prompter = recording.parentPrompter();
    const edit_target = try std.Io.Dir.path.join(arena, &.{ workspace, ".git", "config" });
    const arguments_json = try arena.print(
        "{{\"path\":\"{s}\",\"old_string\":\"before\",\"new_string\":\"after\"}}",
        .{edit_target},
    );
    const call = ToolCall{ .id = "child-unavailable-edit", .name = "edit_file", .arguments_json = arguments_json };

    const allowed = try requestPermissionOutcome(input, arena, call, .auto, &.{});
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    try std.testing.expect(std.mem.startsWith(u8, recording.last_explanation.?, "Safety review unavailable: the reviewer refused the request"));
    try std.testing.expectEqual(ToolPermissionDecision.once, allowed.decision);
    const authority = allowed.execution_authority orelse return error.TestExpectedEqual;
    try std.testing.expect(authority == .file_mutation);

    recording.fail_with = error.StaleRequest;
    const held = try requestPermissionOutcome(input, arena, call, .auto, &.{});
    try std.testing.expectEqual(@as(usize, 2), recording.calls);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_unavailable, held.denial_reason.?);
    try std.testing.expect(held.execution_authority == null);

    recording.fail_with = error.Cancelled;
    try std.testing.expectError(error.Cancelled, requestPermissionOutcome(input, arena, call, .auto, &.{}));
    try std.testing.expectEqual(@as(usize, 3), recording.calls);
}

test "an unavailable review asks a person who can answer, and says why" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var fake = FakeAutoClassifier{ .invalid_reason = .transport_permanent };
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify),
    );
    const call = ToolCall{
        .id = "unavailable-review",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch created.txt\"}",
    };

    // A prompter no person answers, as in `fx ask`, never sees the action:
    // the hold stands.
    input.permission_prompter = recording.prompter();
    const held = try requestPermissionOutcome(input, arena, call, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.deny, held.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_unavailable, held.denial_reason.?);
    try std.testing.expect(held.execution_authority == null);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
    try std.testing.expect(std.mem.startsWith(u8, held.review_explanation.?, "Safety review unavailable: the reviewer refused the request"));

    // A person sees why and allows it.
    input.permission_prompter = recording.personPrompter();
    const allowed = try requestPermissionOutcome(input, arena, call, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, allowed.decision);
    try std.testing.expect(allowed.execution_authority != null);
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    try std.testing.expectEqualStrings(held.review_explanation.?, recording.last_explanation.?);
    try std.testing.expect(std.mem.endsWith(u8, recording.last_explanation.?, "Allow or reject this action yourself."));

    // A person who rejects it keeps it from running.
    recording.decision = .deny;
    const rejected = try requestPermissionOutcome(input, arena, call, .auto, &.{});
    try std.testing.expect(rejected.decision.isDenied());
    try std.testing.expect(rejected.execution_authority == null);
    try std.testing.expectEqual(@as(usize, 2), recording.calls);

    // A caution still holds without a prompt.
    fake.invalid_reason = null;
    fake.decision = .caution;
    recording.decision = .once;
    const caution = try requestPermissionOutcome(input, arena, call, .auto, &.{});
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_caution, caution.denial_reason.?);
    try std.testing.expectEqual(@as(usize, 2), recording.calls);
}

test "a refused review tells the person AI Gateway's reason, not only the status" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var log: permission_auto_classifier.AttemptLog = .{};
    log.items[0] = .{ .result = .permanent_failure, .elapsed_ms = 1, .http_status = 402, .gateway_reason = .init("User budget exceeded. (HTTP 402 · quota_for_entity_exceeded)") };
    log.len = 1;
    const text = try unavailableReviewExplanation(arena_state.allocator(), .transport_permanent, &log);
    try std.testing.expectEqualStrings(
        "Safety review unavailable: User budget exceeded. (HTTP 402 · quota_for_entity_exceeded). Allow or reject this action yourself.",
        text,
    );
    // A refusal without a reason still names its status.
    log.items[0].gateway_reason = .{};
    const bare = try unavailableReviewExplanation(arena_state.allocator(), .transport_permanent, &log);
    try std.testing.expectEqualStrings("Safety review unavailable: the reviewer refused the request (HTTP 402). Allow or reject this action yourself.", bare);
}

test "an unavailable review of a file change asks a person who can answer, and says why" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A repository's git config always goes to review in auto mode.
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/.git");
    var editable = try tmp.dir.createFile(io_mod.getIo(), "workspace/.git/config", .{ .truncate = true });
    defer editable.close(io_mod.getIo());
    try editable.writeStreamingAll(io_mod.getIo(), "before\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{ .invalid_reason = .transport_transient };
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify),
    );
    input.workspace_root = workspace;
    const edit_target = try std.Io.Dir.path.join(arena, &.{ workspace, ".git", "config" });
    const arguments_json = try arena.print(
        "{{\"path\":\"{s}\",\"old_string\":\"before\",\"new_string\":\"after\"}}",
        .{edit_target},
    );
    const call = ToolCall{ .id = "unavailable-edit", .name = "edit_file", .arguments_json = arguments_json };

    input.permission_prompter = recording.prompter();
    const held = try requestPermissionOutcome(input, arena, call, .auto, &.{});
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_unavailable, held.denial_reason.?);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);

    input.permission_prompter = recording.personPrompter();
    const allowed = try requestPermissionOutcome(input, arena, call, .auto, &.{});
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    try std.testing.expect(std.mem.startsWith(u8, recording.last_explanation.?, "Safety review unavailable: no answer after"));
    try std.testing.expectEqual(ToolPermissionDecision.once, allowed.decision);
    const authority = allowed.execution_authority orelse return error.TestExpectedEqual;
    try std.testing.expect(authority == .file_mutation);
}

test "interactive admission routes prompts through the supplied prompter" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.permission_prompter = recording.prompter();

    const call = ToolCall{
        .id = "cmd",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch generated.txt\"}",
    };
    const outcome = try requestPermissionOutcome(input, arena_state.allocator(), call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    try std.testing.expectEqualStrings(call.id, recording.last_call_id.?);
    const grant_offer = recording.last_grant_offer orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 1), grant_offer.len);
    try std.testing.expectEqualStrings("bash", grant_offer[0].tool_name);
    try std.testing.expect(command_environment.isExplicitPermissionCommandIdentity(
        grant_offer[0].target_path,
    ));
    try std.testing.expectEqualStrings(
        "touch generated.txt",
        command_environment.commandFromPermissionIdentity(grant_offer[0].target_path),
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    const authority = outcome.execution_authority.?.run_command;
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.interactive_once,
        authority.shell_allowed.source,
    );

    recording.decision = .deny;
    const denied = try requestPermissionOutcome(input, arena_state.allocator(), call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 2), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.deny, denied.decision);
    try std.testing.expect(denied.execution_authority == null);
}

test "interactive file admission passes its canonical grant offer to the prompter" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    input.permission_prompter = recording.prompter();
    const arguments_json = try arena.print(
        "{{\"path\":\"{s}/note.txt\",\"content\":\"hello\\n\"}}",
        .{workspace},
    );

    const outcome = try requestPermissionOutcome(
        input,
        arena,
        .{
            .id = "write",
            .name = "write_file",
            .arguments_json = arguments_json,
        },
        .ask,
        &.{},
    );

    const authorization = switch (outcome.execution_authority.?) {
        .file_mutation => |value| value,
        else => return error.TestExpectedEqual,
    };
    const expected = authorization.grant_offer.?.grants;
    const observed = recording.last_grant_offer.?;
    try std.testing.expectEqual(expected.len, observed.len);
    for (expected, observed) |expected_grant, observed_grant| {
        try std.testing.expectEqualStrings(
            expected_grant.tool_name,
            observed_grant.tool_name,
        );
        try std.testing.expectEqualStrings(
            expected_grant.target_path,
            observed_grant.target_path,
        );
    }
}

test "always file admission keeps its grant offer across repeated revalidations" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var recording = RecordingPrompter{ .decision = .always };
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    input.permission_prompter = recording.prompter();
    const arguments_json = try arena.print(
        "{{\"path\":\"{s}/note.txt\",\"content\":\"hello\\n\"}}",
        .{workspace},
    );
    const call: ToolCall = .{
        .id = "write-always",
        .name = "write_file",
        .arguments_json = arguments_json,
    };

    const initial = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.always, initial.decision);
    const initial_grants = initial.execution_authority.?.file_mutation.grant_offer.?.grants;

    const first_recheck = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .ask,
        &.{},
        initial.execution_authority.?,
        initial.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.always, first_recheck.decision);
    try std.testing.expect(first_recheck.execution_authority.?.file_mutation.grant_offer != null);

    const second_recheck = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .ask,
        &.{},
        first_recheck.execution_authority.?,
        first_recheck.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.always, second_recheck.decision);
    const kept_grants = second_recheck.execution_authority.?.file_mutation.grant_offer.?.grants;
    try std.testing.expectEqual(initial_grants.len, kept_grants.len);
    for (initial_grants, kept_grants) |expected_grant, kept_grant| {
        try std.testing.expectEqualStrings(expected_grant.tool_name, kept_grant.tool_name);
        try std.testing.expectEqualStrings(expected_grant.target_path, kept_grant.target_path);
    }
}

test "automatic non-allow is recoverable regardless tool approval policy" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var fake = FakeAutoClassifier{
        .decision = .caution,
        .risk = .high,
        .rationale = "Opening the file was not requested.",
    };
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    var standard_tool = test_builtin_tools.read_file;
    standard_tool.name = "test_standard_approval";
    standard_tool.model_schema.name = standard_tool.name;
    standard_tool.requires_approval = true;
    standard_tool.approval_policy = .standard;
    standard_tool.label_arg_kind = .none;
    standard_tool.label_arg_default = "test input";
    standard_tool.permission_target_kind = .none;
    const tools = [_]tool_dispatch.Tool{standard_tool};
    input.tool_registry = .{ .tools = tools[0..] };
    input.permission_prompter = recording.prompter();
    const call = ToolCall{
        .id = "standard-approval",
        .name = "test_standard_approval",
        .arguments_json = "{}",
    };

    const denied = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.deny, denied.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_caution, denied.denial_reason.?);
    try std.testing.expect(denied.execution_authority == null);
    try std.testing.expectEqualStrings(
        "Opening the file was not requested.",
        denied.auto_review_result.?.rationale,
    );
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);

    fake.decision = .clear;
    const allowed = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, allowed.decision);
    try std.testing.expectEqual(command_admission.ToolExecutionAuthority.ordinary, allowed.execution_authority.?);
    try std.testing.expectEqual(permission_auto_classifier.Decision.clear, allowed.auto_review_result.?.decision);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);

    fake.invalid = true;
    const invalid = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.deny, invalid.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_unavailable, invalid.denial_reason.?);
    try std.testing.expect(invalid.execution_authority == null);
    try std.testing.expect(invalid.auto_review_result == null);
    try std.testing.expectEqual(@as(usize, 3), fake.calls);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);

    fake.invalid = false;
    fake.decision = .caution;
    const interactive = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .ask,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, interactive.decision);
    try std.testing.expect(interactive.execution_authority != null);
    try std.testing.expectEqual(@as(usize, 3), fake.calls);
    try std.testing.expectEqual(@as(usize, 1), recording.calls);

    input.auto_classifier = permission_auto_classifier.Classifier.disabled();
    const unavailable = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.deny, unavailable.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_unavailable, unavailable.denial_reason.?);
    try std.testing.expect(unavailable.execution_authority == null);
    try std.testing.expect(unavailable.auto_review_result == null);
    try std.testing.expectEqual(@as(usize, 3), fake.calls);
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
}

test "automatic review trace preserves the typed unavailable cause without action text" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "permission.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "permission");

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{ .invalid_reason = .transport_timed_out };
    const calls = [_]ToolCall{.{
        .id = "typed-unavailable",
        .name = "shell",
        .arguments_json = "{\"request\":{\"action\":\"run\",\"command\":\"gh auth token SECRET_SHOULD_NOT_APPEAR\"}}",
    }};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.permission_review_turn = .{
        .model = "test/source-model",
        .pending_assistant = .{ .role = .assistant, .tool_calls = &calls },
        .target_call_id = calls[0].id,
        .origin = .root,
        .trusted_root_context = "Inspect repository status.",
    };

    const outcome = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        calls[0],
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.deny, outcome.decision);
    try std.testing.expectEqual(
        types.ToolPermissionDenialReason.review_unavailable,
        outcome.denial_reason.?,
    );

    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 8192);
    defer alloc.free(trace);
    try std.testing.expect(
        std.mem.find(u8, trace, "fallback_reason=transport_timed_out") != null,
    );
    try std.testing.expect(
        std.mem.find(u8, trace, "SECRET_SHOULD_NOT_APPEAR") == null,
    );
}

test "automatic admission honors reviewer clear when command appears in tool output" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var fake = FakeAutoClassifier{
        .decision = .clear,
        .risk = .low,
        .rationale = "Ordinary generated-artifact work.",
    };
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    const command = "agent-browser skills get core";
    const prior_messages = [_]types.ChatMessage{.{
        .role = .tool,
        .content = "Earlier trace: agent-browser skills get core 2>&1 | head -120",
        .tool_call_id = "read-trace",
        .tool_name = "read_file",
        .tool_result_status = .success,
    }};
    var review_turn = testReviewTurn();
    review_turn.trusted_root_context =
        "Use the loaded agent-browser skill to inspect the browser.";
    review_turn.current_turn_untrusted_messages = &prior_messages;
    input.permission_review_turn = review_turn;
    const call = ToolCall{
        .id = "test-review",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"agent-browser skills get core\"}",
    };

    const allowed = try requestPermissionOutcome(input, arena, call, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, allowed.decision);
    try std.testing.expect(allowed.denial_reason == null);
    try std.testing.expect(allowed.execution_authority != null);
    try std.testing.expectEqual(@as(usize, 0), fake.review_untrusted_message_count);
    try std.testing.expectEqualStrings(command, fake.exact_command.?);
}

// A turn with no words of the user's, such as one a subagent's report opened
// after compaction folded every request of the user's, still gets its
// review: the reviewer decides, and the person is never asked in its place.
test "a command in a turn with no words of the user's is reviewed, never put to the person" {
    const State = struct {
        review_calls: usize = 0,
        transport_calls: usize = 0,
        calls: [1]types.ToolCall = undefined,

        fn send(
            raw_ctx: *anyopaque,
            _: Allocator,
            _: []const u8,
            _: []const u8,
            _: std.Io.Clock.Timestamp,
            _: *std.atomic.Value(bool),
        ) anyerror!permission_auto_classifier.TransportOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx));
            self.transport_calls += 1;
            self.calls = .{.{ .id = "review", .name = permission_auto_classifier.tool_name, .arguments_json = "{\"decision\":\"clear\"}" }};
            return .{ .completion = .{ .completion = .{ .tool_calls = &self.calls } } };
        }

        fn build(
            _: *anyopaque,
            alloc: Allocator,
            _: []const u8,
            _: []const u8,
            _: []const types.ChatMessage,
            _: []const types.ChatMessage,
            follow_up: []const types.ChatMessage,
            _: []const u8,
            _: std.Io.Clock.Timestamp,
            _: *std.atomic.Value(bool),
        ) ![]u8 {
            if (follow_up.len > 0) return error.ReadTurnsUnsupported;
            return alloc.dupe(u8, "{}");
        }

        fn review(
            raw_ctx: *anyopaque,
            alloc: Allocator,
            request: permission_auto_classifier.ReviewRequest,
        ) anyerror!permission_auto_classifier.ParseOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx));
            self.review_calls += 1;
            return permission_auto_classifier.Reviewer.withTransportModel(.{
                .context = raw_ctx,
                .send_fn = send,
                .build_fn = build,
            }, null, 1000, "test/reviewer").review(alloc, request);
        }
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var state = State{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&state),
            State.review,
        ),
    );
    var review_turn = testReviewTurn();
    review_turn.trusted_root_context = "";
    input.permission_review_turn = review_turn;
    var recording = RecordingPrompter{};
    input.permission_prompter = recording.personPrompter();

    const outcome = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "test-review",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"rm -rf incomplete\"}",
        },
        .auto,
        &.{},
    );

    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    try std.testing.expect(outcome.execution_authority != null);
    try std.testing.expectEqual(@as(usize, 1), state.review_calls);
    try std.testing.expectEqual(@as(usize, 1), state.transport_calls);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
}

test "ask-only policy bypasses prompt and reviewer in auto and uses the ordinary prompt in ask" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var fake = FakeAutoClassifier{};
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    var ask_only_tool = test_builtin_tools.read_file;
    ask_only_tool.name = "test_ask_only";
    ask_only_tool.model_schema.name = ask_only_tool.name;
    ask_only_tool.requires_approval = true;
    ask_only_tool.approval_policy = .ask_only;
    ask_only_tool.label_arg_kind = .none;
    ask_only_tool.label_arg_default = "test input";
    ask_only_tool.permission_target_kind = .none;
    const tools = [_]tool_dispatch.Tool{ask_only_tool};
    input.tool_registry = .{ .tools = tools[0..] };
    input.permission_prompter = recording.prompter();
    const call = ToolCall{
        .id = "ask-only-permission",
        .name = "test_ask_only",
        .arguments_json = "{}",
    };

    const automatic = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, automatic.decision);
    try std.testing.expectEqual(command_admission.ToolExecutionAuthority.ordinary, automatic.execution_authority.?);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);

    const interactive = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .ask,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, interactive.decision);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    try std.testing.expect(recording.last_label_len > 0);

    recording.decision = .deny;
    const denied = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .ask,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.deny, denied.decision);
    try std.testing.expect(denied.execution_authority == null);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(@as(usize, 2), recording.calls);
}

test "automatic terminal admission reviews only sensitive typed input" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    const observe_call = ToolCall{
        .id = "terminal-observe",
        .name = "shell",
        .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}",
    };

    const observe = try requestPermissionOutcome(input, arena, observe_call, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, observe.decision);
    try std.testing.expectEqual(command_admission.ToolExecutionAuthority.ordinary, observe.execution_authority.?);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);

    const start = try requestPermissionOutcome(input, arena, .{
        .id = "shell-run",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch generated.txt\",\"profile\":\"clean\"}",
    }, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, start.decision);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);

    const asked = try requestPermissionOutcome(input, arena, observe_call, .ask, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, asked.decision);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);

    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("terminal"),
        .pattern = @constCast("shell"),
        .action = .deny,
    }};
    input.permission_rules = .{ .rules = &rules };
    const denied = try requestPermissionOutcome(input, arena, observe_call, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, denied.decision);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);

    rules[0].action = .ask;
    const configured_ask = try requestPermissionOutcome(input, arena, observe_call, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, configured_ask.decision);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);

    // Arguments that are not JSON are refused before any review.
    const malformed = try requestPermissionOutcome(input, arena, .{
        .id = "malformed-terminal-observe",
        .name = "shell",
        .arguments_json = "{",
    }, .auto, &.{});
    try std.testing.expect(malformed.decision.isDenied());
    try std.testing.expect(malformed.execution_authority == null);
    try std.testing.expectEqualStrings(invalid_tool_arguments_failure, malformed.tool_failure orelse return error.TestExpectedEqual);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
}

test "shell admission reuses terminal rules and command authority" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var classifier = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&classifier),
            FakeAutoClassifier.classify,
        ),
    );
    const observe_call = ToolCall{
        .id = "shell-observe",
        .name = "shell",
        .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}",
    };
    const observe = try requestPermissionOutcome(input, arena, observe_call, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, observe.decision);
    try std.testing.expectEqual(@as(usize, 0), classifier.calls);

    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("terminal"),
        .pattern = @constCast("shell"),
        .action = .deny,
    }};
    input.permission_rules = .{ .rules = &rules };
    const denied = try requestPermissionOutcome(input, arena, observe_call, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, denied.decision);
    try std.testing.expectEqual(@as(usize, 0), classifier.calls);

    input.permission_rules = .{};
    const run = try requestPermissionOutcome(input, arena, .{
        .id = "shell-run",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch generated.txt\",\"profile\":\"clean\"}",
    }, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, run.decision);
    try std.testing.expect(run.execution_authority != null);
    try std.testing.expectEqual(@as(usize, 1), classifier.calls);
}

test "existing tool approval policies retain the standard default" {
    for (test_admission_registry.tools) |tool| {
        try std.testing.expectEqual(tool_dispatch.ApprovalPolicy.standard, tool.approval_policy);
    }
}

test "yolo admission bypasses policy prompts and review after structural validation" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var classifier = FakeAutoClassifier{};
    var prompter = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&classifier),
            FakeAutoClassifier.classify,
        ),
    );
    input.permission_prompter = prompter.prompter();
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("bash"),
        .pattern = @constCast("*"),
        .action = .deny,
    }};
    input.permission_rules = .{ .rules = &rules };

    const allowed = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "yolo-command",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"touch generated.txt\"}",
        },
        .yolo,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, allowed.decision);
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.yolo,
        allowed.execution_authority.?.run_command.shell_allowed.source,
    );
    try std.testing.expectEqual(@as(usize, 0), classifier.calls);
    try std.testing.expectEqual(@as(usize, 0), prompter.calls);

    // Full access refuses arguments that are not JSON instead of approving them.
    const malformed = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "malformed-yolo-command",
            .name = "shell",
            .arguments_json = "{",
        },
        .yolo,
        &.{},
    );
    try std.testing.expect(malformed.decision.isDenied());
    try std.testing.expect(malformed.execution_authority == null);
    try std.testing.expectEqualStrings(invalid_tool_arguments_failure, malformed.tool_failure orelse return error.TestExpectedEqual);
    try std.testing.expectEqual(@as(usize, 0), classifier.calls);
    try std.testing.expectEqual(@as(usize, 0), prompter.calls);
}

test "yolo file admission preserves canonical mutation authority" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var classifier = FakeAutoClassifier{};
    var prompter = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&classifier),
            FakeAutoClassifier.classify,
        ),
    );
    input.workspace_root = workspace;
    input.permission_prompter = prompter.prompter();
    var rules = [_]types.PermissionRule{
        .{
            .permission = @constCast("write_file"),
            .pattern = @constCast("*"),
            .action = .deny,
        },
        .{
            .permission = @constCast("read_file"),
            .pattern = @constCast("*"),
            .action = .deny,
        },
    };
    input.permission_rules = .{ .rules = &rules };
    const target = try std.Io.Dir.path.join(arena, &.{ workspace, "yolo.txt" });
    const arguments = try arena.print(
        "{{\"path\":\"{s}\",\"content\":\"ok\\n\"}}",
        .{target},
    );

    const outcome = try requestPermissionOutcome(
        input,
        arena,
        .{
            .id = "yolo-write",
            .name = "write_file",
            .arguments_json = arguments,
        },
        .yolo,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    const authority = outcome.execution_authority orelse return error.TestExpectedEqual;
    switch (authority) {
        .file_mutation => |authorization| {
            try std.testing.expectEqualStrings(target, authorization.input.path());
            try std.testing.expect(authorization.policy_targets.items.len >= 2);
            try std.testing.expect(authorization.policy_targets.items[1].expected_identity != null);
        },
        else => return error.TestExpectedEqual,
    }
    try std.testing.expectEqual(@as(usize, 0), classifier.calls);
    try std.testing.expectEqual(@as(usize, 0), prompter.calls);

    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "workspace/yolo.txt", .{
            .truncate = true,
        });
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "ok\n");
    }
    const noop = try requestPermissionOutcome(
        input,
        arena,
        .{
            .id = "yolo-noop-write",
            .name = "write_file",
            .arguments_json = arguments,
        },
        .yolo,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, noop.decision);
    try std.testing.expect(noop.execution_authority != null);
    try std.testing.expectEqual(@as(usize, 0), classifier.calls);
    try std.testing.expectEqual(@as(usize, 0), prompter.calls);
}

test "admission registration follows the supplied registry" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );

    const call = ToolCall{
        .id = "cmd",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch generated.txt\"}",
    };
    input.tool_registry = .{};
    try std.testing.expect(!try callUsesCommandAuthority(
        input.tool_registry,
        arena_state.allocator(),
        call,
    ));
    const unregistered = try requestPermissionOutcome(input, arena_state.allocator(), call, .ask, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, unregistered.decision);
    try std.testing.expectEqual(command_admission.ToolExecutionAuthority.ordinary, unregistered.execution_authority.?);

    input.tool_registry = tool_dispatch.Registry{ .tools = &.{test_builtin_tools.shell} };
    try std.testing.expect(try callUsesCommandAuthority(
        input.tool_registry,
        arena_state.allocator(),
        call,
    ));
    const registered = try requestPermissionOutcome(input, arena_state.allocator(), call, .ask, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, registered.decision);
    try std.testing.expect(registered.execution_authority == null);
}

test "registered subagent commands do not require generic tool approval" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    var subagent = test_builtin_tools.read_file;
    subagent.name = "subagent";
    subagent.model_schema.name = "subagent";
    subagent.executor_kind = .subagent;
    subagent.activity_kind = .subagent;
    subagent.label_arg_kind = .none;
    subagent.permission_target_kind = .none;
    input.tool_registry = .{ .tools = &.{subagent} };

    const outcome = try requestPermissionOutcome(input, arena_state.allocator(), .{
        .id = "subagent-create",
        .name = "subagent",
        .arguments_json = "{}",
    }, .ask, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    try std.testing.expectEqual(command_admission.ToolExecutionAuthority.ordinary, outcome.execution_authority.?);
}

test "web search permission target follows registered tool metadata" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );

    var provider_search = test_builtin_tools.read_file;
    provider_search.name = "provider_search";
    provider_search.model_schema.name = "provider_search";
    provider_search.executor_kind = .web_search;
    provider_search.permission_target_kind = .none;
    const tools = [_]tool_dispatch.Tool{provider_search};
    input.tool_registry = .{ .tools = tools[0..] };

    const target = try permissionTargetForCall(input, arena_state.allocator(), .{
        .id = "provider-search",
        .name = "provider_search",
        .arguments_json = "{\"query\":\"current news\"}",
    });
    try std.testing.expectEqualStrings("provider_search", target);
}

test "permission target kind follows supplied registry metadata" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );

    var provider_read = test_builtin_tools.read_file;
    provider_read.permission_target_kind = .none;
    const tools = [_]tool_dispatch.Tool{provider_read};
    input.tool_registry = .{ .tools = tools[0..] };

    const target = try permissionTargetForCall(input, arena_state.allocator(), .{
        .id = "provider-read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"src/main.zig\"}",
    });
    try std.testing.expectEqualStrings("read_file", target);
}

test "live authority resolves a missing read target without changing ordinary admission" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/src");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const expected = try std.Io.Dir.path.join(alloc, &.{ workspace, "src/missing.zig" });
    defer alloc.free(expected);
    const external_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(external_root);
    const external_expected = try std.Io.Dir.path.join(
        alloc,
        &.{ external_root, "external-missing.zig" },
    );
    defer alloc.free(external_expected);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    input.tool_registry = .{ .tools = &.{test_builtin_tools.read_file} };
    const call: ToolCall = .{
        .id = "missing-read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"src/missing.zig\"}",
    };

    try std.testing.expectError(
        error.FileNotFound,
        permissionTargetForCall(input, arena_state.allocator(), call),
    );
    try std.testing.expectEqualStrings(
        expected,
        try permissionTargetForLiveAuthority(
            input,
            arena_state.allocator(),
            call,
        ),
    );
    try std.testing.expectEqualStrings(
        external_expected,
        try permissionTargetForLiveAuthority(
            input,
            arena_state.allocator(),
            .{
                .id = "external-missing-read",
                .name = "read_file",
                .arguments_json = try arena_state.allocator().print(
                    "{{\"path\":\"{s}\"}}",
                    .{external_expected},
                ),
            },
        ),
    );
}

test "an instruction file outside the workspace is readable only when a read of it needs no prompt" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "front");
    var file = try tmp.dir.createFile(io_mod.getIo(), "front/AGENTS.md", .{ .truncate = true });
    file.close(io_mod.getIo());
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const rules_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "front/AGENTS.md");
    defer alloc.free(rules_path);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.workspace_root = workspace;
    input.tool_registry = .{ .tools = &.{test_builtin_tools.read_file} };

    const Case = struct {
        action: ?types.PermissionAction,
        mode: PermissionMode,
        readable: bool,
    };
    for ([_]Case{
        .{ .action = null, .mode = .ask, .readable = true },
        .{ .action = null, .mode = .auto, .readable = true },
        .{ .action = .allow, .mode = .ask, .readable = true },
        .{ .action = .deny, .mode = .auto, .readable = false },
        .{ .action = .ask, .mode = .auto, .readable = false },
        .{ .action = .ask, .mode = .ask, .readable = false },
        // Full access bypasses fx's permission policy for every read.
        .{ .action = .deny, .mode = .yolo, .readable = true },
    }) |case| {
        var rules = [_]types.PermissionRule{.{
            .permission = @constCast("read"),
            .pattern = @constCast(rules_path),
            .action = case.action orelse .allow,
        }};
        input.permission_rules = if (case.action == null) .{} else .{ .rules = &rules };
        try std.testing.expectEqual(case.readable, try instructionReadAllowed(input, arena, rules_path, case.mode, &.{}));
    }
}

test "a deleted instruction file outside the workspace gets the answer its path's rules give" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "front");
    var file = try tmp.dir.createFile(io_mod.getIo(), "front/AGENTS.md", .{ .truncate = true });
    file.close(io_mod.getIo());
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const rules_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "front/AGENTS.md");
    defer alloc.free(rules_path);
    const folder_pattern = try alloc.print("{s}/**", .{std.Io.Dir.path.dirname(rules_path).?});
    defer alloc.free(folder_pattern);
    try tmp.dir.deleteFile(io_mod.getIo(), "front/AGENTS.md");

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.workspace_root = workspace;
    input.tool_registry = .{ .tools = &.{test_builtin_tools.read_file} };

    const Case = struct {
        pattern: ?[]const u8,
        action: types.PermissionAction = .allow,
        mode: PermissionMode,
        readable: bool,
    };
    for ([_]Case{
        .{ .pattern = null, .mode = .ask, .readable = true },
        .{ .pattern = null, .mode = .auto, .readable = true },
        .{ .pattern = rules_path, .action = .deny, .mode = .ask, .readable = false },
        .{ .pattern = rules_path, .action = .ask, .mode = .auto, .readable = false },
        .{ .pattern = folder_pattern, .action = .deny, .mode = .ask, .readable = false },
        .{ .pattern = rules_path, .action = .deny, .mode = .yolo, .readable = true },
    }) |case| {
        var rules = [_]types.PermissionRule{.{
            .permission = @constCast("read"),
            .pattern = @constCast(case.pattern orelse ""),
            .action = case.action,
        }};
        input.permission_rules = if (case.pattern == null) .{} else .{ .rules = &rules };
        try std.testing.expectEqual(case.readable, try instructionReadAllowed(input, arena, rules_path, case.mode, &.{}));
    }
    // A read the agent itself makes of the missing file still fails as before.
    input.permission_rules = .{};
    const outcome = try requestPermissionOutcome(input, arena, try instructionReadCall(arena, rules_path), .ask, &.{});
    try std.testing.expect(outcome.tool_failure != null);
}

test "an instruction file outside the workspace whose folder became a file gets the answer its path's rules give" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "front");
    var file = try tmp.dir.createFile(io_mod.getIo(), "front/AGENTS.md", .{ .truncate = true });
    file.close(io_mod.getIo());
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const rules_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "front/AGENTS.md");
    defer alloc.free(rules_path);
    const folder_pattern = try alloc.print("{s}/**", .{std.Io.Dir.path.dirname(rules_path).?});
    defer alloc.free(folder_pattern);
    try tmp.dir.deleteFile(io_mod.getIo(), "front/AGENTS.md");
    try tmp.dir.deleteDir(io_mod.getIo(), "front");
    var plain = try tmp.dir.createFile(io_mod.getIo(), "front", .{ .truncate = true });
    plain.close(io_mod.getIo());

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.workspace_root = workspace;
    input.tool_registry = .{ .tools = &.{test_builtin_tools.read_file} };

    const Case = struct {
        pattern: ?[]const u8,
        action: types.PermissionAction = .allow,
        readable: bool,
    };
    for ([_]Case{
        .{ .pattern = null, .readable = true },
        .{ .pattern = rules_path, .action = .deny, .readable = false },
        .{ .pattern = folder_pattern, .action = .deny, .readable = false },
    }) |case| {
        var rules = [_]types.PermissionRule{.{
            .permission = @constCast("read"),
            .pattern = @constCast(case.pattern orelse ""),
            .action = case.action,
        }};
        input.permission_rules = if (case.pattern == null) .{} else .{ .rules = &rules };
        try std.testing.expectEqual(case.readable, try instructionReadAllowed(input, arena, rules_path, .ask, &.{}));
    }
}

test "an instruction file below a symlink to a file in a denied folder gets the denied folder's answer" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "secret");
    try tmp.dir.createDirPath(io_mod.getIo(), "front");
    var plain = try tmp.dir.createFile(io_mod.getIo(), "secret/plain", .{ .truncate = true });
    plain.close(io_mod.getIo());
    try tmp.dir.symLink(io_mod.getIo(), "../secret/plain", "front/to_file", .{});
    try tmp.dir.symLink(io_mod.getIo(), "../secret/plain/inner", "front/through_file", .{});
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const front = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "front");
    defer alloc.free(front);
    const secret = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "secret");
    defer alloc.free(secret);
    const secret_pattern = try alloc.print("{s}/**", .{secret});
    defer alloc.free(secret_pattern);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.workspace_root = workspace;
    input.tool_registry = .{ .tools = &.{test_builtin_tools.read_file} };
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("read"),
        .pattern = secret_pattern,
        .action = .deny,
    }};

    for ([_][]const u8{ "to_file/AGENTS.md", "to_file/sub/AGENTS.md", "through_file/AGENTS.md" }) |below| {
        const rules_path = try std.Io.Dir.path.join(arena, &.{ front, below });
        input.permission_rules = .{};
        try std.testing.expect(try instructionReadAllowed(input, arena, rules_path, .ask, &.{}));
        input.permission_rules = .{ .rules = &rules };
        try std.testing.expect(!try instructionReadAllowed(input, arena, rules_path, .ask, &.{}));
    }
}

test "an instruction file below a link that climbs out of a symlinked folder into a denied folder gets its answer" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    try tmp.dir.createDirPath(io, "workspace");
    try tmp.dir.createDirPath(io, "secret/sub");
    try tmp.dir.createDirPath(io, "front");
    var plain = try tmp.dir.createFile(io, "secret/plain", .{ .truncate = true });
    plain.close(io);
    // `front/jump` leads to `secret/sub`, so the system reads `jump/..` as `secret`, never as `front`.
    try tmp.dir.symLink(io, "../secret/sub", "front/jump", .{ .is_directory = true });
    try tmp.dir.symLink(io, "jump/../plain/inner", "front/through_file", .{});
    try tmp.dir.symLink(io, "jump/../missing", "front/dangling", .{});
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const front = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "front");
    defer alloc.free(front);
    const secret = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "secret");
    defer alloc.free(secret);
    const secret_pattern = try alloc.print("{s}/**", .{secret});
    defer alloc.free(secret_pattern);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.workspace_root = workspace;
    input.tool_registry = .{ .tools = &.{test_builtin_tools.read_file} };
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("read"),
        .pattern = secret_pattern,
        .action = .deny,
    }};

    for ([_][]const u8{ "through_file/sub/AGENTS.md", "dangling/sub/AGENTS.md" }) |below| {
        errdefer std.debug.print("below {s}\n", .{below});
        const rules_path = try std.Io.Dir.path.join(arena, &.{ front, below });
        input.permission_rules = .{};
        try std.testing.expect(try instructionReadAllowed(input, arena, rules_path, .ask, &.{}));
        input.permission_rules = .{ .rules = &rules };
        try std.testing.expect(!try instructionReadAllowed(input, arena, rules_path, .ask, &.{}));
    }
}

test "an instruction file is never readable without a built-in read_file, whatever the rules say" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "front");
    var file = try tmp.dir.createFile(io_mod.getIo(), "front/AGENTS.md", .{ .truncate = true });
    file.close(io_mod.getIo());
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const rules_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "front/AGENTS.md");
    defer alloc.free(rules_path);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.workspace_root = workspace;
    var denied = [_]types.PermissionRule{.{
        .permission = @constCast("read"),
        .pattern = @constCast(rules_path),
        .action = .deny,
    }};
    input.permission_rules = .{ .rules = &denied };

    // A profile that keeps glob_files but not read_file.
    input.tool_registry = .{ .tools = &.{test_builtin_tools.glob_files} };
    try std.testing.expect(!try instructionReadAllowed(input, arena, rules_path, .ask, &.{}));
    input.permission_rules = .{};
    try std.testing.expect(!try instructionReadAllowed(input, arena, rules_path, .auto, &.{}));

    // A host tool that reuses the name is not fx's read.
    var host_read = test_builtin_tools.read_file;
    host_read.executor_kind = .host;
    input.tool_registry = .{ .tools = &.{host_read} };
    try std.testing.expect(!try instructionReadAllowed(input, arena, rules_path, .auto, &.{}));
}

test "live authority preserves a non-directory read failure for tool execution" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    var blocking_file = try tmp.dir.createFile(io_mod.getIo(), "workspace/not-a-dir", .{});
    blocking_file.close(io_mod.getIo());
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const expected = try std.Io.Dir.path.join(alloc, &.{ workspace, "not-a-dir/child.txt" });
    defer alloc.free(expected);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    input.tool_registry = .{ .tools = &.{test_builtin_tools.read_file} };
    const call: ToolCall = .{
        .id = "not-dir-read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"not-a-dir/child.txt\"}",
    };

    if (permissionTargetForCall(input, arena_state.allocator(), call)) |_| {
        return error.TestExpectedPathResolutionFailure;
    } else |err| {
        try std.testing.expect(err == error.FileNotFound or err == error.NotDir);
    }
    try std.testing.expectEqualStrings(
        expected,
        try permissionTargetForLiveAuthority(
            input,
            arena_state.allocator(),
            call,
        ),
    );
}

test "permission rule display follows supplied registry metadata" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );

    var provider_glob = test_builtin_tools.glob_files;
    provider_glob.name = "provider_glob";
    provider_glob.model_schema.name = "provider_glob";
    const tools = [_]tool_dispatch.Tool{provider_glob};
    input.tool_registry = .{ .tools = tools[0..] };
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("provider_glob"),
        .pattern = @constCast("."),
        .action = .deny,
    }};
    input.permission_rules = .{ .rules = rules[0..] };

    const outcome = try requestPermissionOutcome(input, arena_state.allocator(), .{
        .id = "provider-glob",
        .name = "provider_glob",
        .arguments_json = "{\"pattern\":\"*\"}",
    }, .ask, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, outcome.decision);
}

test "automatic review receives exact command and mints matching one-call authority" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    const command = "touch automatic.txt && printf dangerous-tail";
    var fake = FakeAutoClassifier{
        .rationale = "The exact requested command is authorized.",
    };
    const input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    const outcome = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "automatic",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"touch automatic.txt && printf dangerous-tail\"}",
        },
        .auto,
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(
        std.meta.Tag(permission_auto_classifier.Action).command,
        fake.action_tag.?,
    );
    try std.testing.expectEqualStrings(command, fake.exact_command.?);
    try std.testing.expectEqualStrings("openai/gpt-5", fake.review_model);
    try std.testing.expectEqualStrings("test root request", fake.review_root_text);
    try std.testing.expectEqualStrings("test-review", fake.review_target_call_id);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    const result = outcome.auto_review_result orelse
        return error.TestExpectedEqual;
    try std.testing.expectEqual(
        permission_auto_classifier.Decision.clear,
        result.decision,
    );
    try std.testing.expectEqualStrings(
        "The exact requested command is authorized.",
        result.rationale,
    );
    switch ((outcome.execution_authority orelse
        return error.TestExpectedEqual).run_command) {
        .direct_only => return error.TestExpectedShellAllowed,
        .shell_allowed => |authority| {
            try std.testing.expectEqual(
                command_admission.ShellAuthorizationSource.auto_classifier,
                authority.source,
            );
            try std.testing.expectEqualStrings(
                command,
                authority.fingerprint.command,
            );
        },
    }
}

test "automatic review includes only matching host-proven branch for direct git push" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "repo/.git");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "repo/.git/HEAD",
        .data = "ref: refs/heads/feature/media-ui\n",
    });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "repo");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.workspace_root = workspace;

    _ = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "matching-push",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"git push origin feature/media-ui\"}",
        },
        .auto,
        &.{},
    );
    try std.testing.expectEqualStrings(
        "feature/media-ui",
        fake.proven_current_branch orelse return error.TestExpectedEqual,
    );

    fake.proven_current_branch = null;
    _ = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "mismatched-push",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"git push origin feature/other\"}",
        },
        .auto,
        &.{},
    );
    try std.testing.expect(fake.proven_current_branch == null);
}

test "automatic destructive command reaches reviewer without human prompter" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var fake = FakeAutoClassifier{
        .decision = .caution,
        .risk = .high,
        .rationale = "The command exceeds the user's request.",
    };
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.permission_prompter = recording.prompter();

    const outcome = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "asked",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"rm -rf public\"}",
        },
        .auto,
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.deny, outcome.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_caution, outcome.denial_reason.?);
    try std.testing.expect(outcome.execution_authority == null);
    try std.testing.expectEqual(
        permission_auto_classifier.Decision.caution,
        outcome.auto_review_result.?.decision,
    );
}

test "a safety review in auto mode is not a wait for the person" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    // The reviewer answers while the worker runs the turn, and no person is
    // asked, so the app's loop must not sleep as it does while a person reads
    // a prompt (`WorkerRuntime.userWait`).
    const Watching = struct {
        fake: FakeAutoClassifier = .{},
        worker: *WorkerRuntime,
        seen: ?WorkerRuntime.UserWait = .question,

        fn classify(raw: *anyopaque, alloc: Allocator, request: permission_auto_classifier.ReviewRequest) anyerror!permission_auto_classifier.ParseOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.seen = self.worker.userWait();
            return FakeAutoClassifier.classify(@ptrCast(&self.fake), alloc, request);
        }
    };
    var watching: Watching = .{ .worker = &worker };
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.withOverride(@ptrCast(&watching), Watching.classify));
    input.permission_prompter = recording.prompter();

    const outcome = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{ .id = "reviewed", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"rm -rf public\"}" },
        .auto,
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 1), watching.fake.calls);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    try std.testing.expectEqual(@as(?WorkerRuntime.UserWait, null), watching.seen);
}

test "configured allow remains authoritative for a destructive command" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("bash"),
        .pattern = @constCast("rm -rf public"),
        .action = .allow,
    }};
    input.permission_rules = .{ .rules = &rules };

    const outcome = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "configured-destructive",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"rm -rf public\"}",
        },
        .auto,
        &.{},
    );

    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.configured_rule,
        outcome.execution_authority.?.run_command.shell_allowed.source,
    );
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}

test "delegated command effects remain reviewer owned" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var fake = FakeAutoClassifier{ .decision = .caution };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.workspace_root = try io_mod.dirRealpathAlloc(arena_state.allocator(), tmp.dir, ".");

    for ([_][]const u8{
        "git checkout feature/repro",
        "git switch feature/repro",
        "git pull --ff-only",
        "rtk rm -rf generated",
        "printf ok # harmless; rm victim",
        "cat <<EOF\nrm victim\nEOF",
        "rm --help",
        "rm",
        "rm -f; printf ok",
        "git rm --dry-run; printf ok",
        "rm -f < input.txt",
        "git clean -hf",
        "git rm -hf tracked.txt",
        "git reset -hq --hard",
    }) |command| {
        const arguments_json = try arena_state.allocator().print(
            "{{\"action\":\"run\",\"command\":{f}}}",
            .{std.json.fmt(command, .{})},
        );
        const outcome = try requestPermissionOutcome(
            input,
            arena_state.allocator(),
            .{
                .id = command,
                .name = "shell",
                .arguments_json = arguments_json,
            },
            .auto,
            &.{},
        );
        try std.testing.expectEqual(ToolPermissionDecision.deny, outcome.decision);
        try std.testing.expect(outcome.auto_review_result != null);
    }
    try std.testing.expectEqual(@as(usize, 14), fake.calls);
}

test "automatic reviewer caution returns a recoverable hold without a prompter" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var fake = FakeAutoClassifier{
        .decision = .caution,
        .risk = .high,
        .rationale = "The command exceeds the user's request.",
    };
    const input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );

    const outcome = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "asked",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"touch public\"}",
        },
        .auto,
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(ToolPermissionDecision.deny, outcome.decision);
    try std.testing.expectEqual(
        types.ToolPermissionDenialReason.review_caution,
        outcome.denial_reason.?,
    );
    try std.testing.expect(outcome.execution_authority == null);
    try std.testing.expectEqualStrings(
        "The command exceeds the user's request.",
        outcome.auto_review_result.?.rationale,
    );
}

test "invalid automatic review returns to the agent before prompting" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var fake = FakeAutoClassifier{ .invalid = true };
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.permission_prompter = recording.prompter();

    const outcome = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "invalid",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"touch invalid.txt\"}",
        },
        .auto,
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.deny, outcome.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_unavailable, outcome.denial_reason.?);
    try std.testing.expect(outcome.execution_authority == null);
    try std.testing.expect(outcome.auto_review_result == null);
}

test "every automatic review and every review that could not start is recorded for the trace" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);

    var caution = FakeAutoClassifier{ .decision = .caution, .risk = .high, .rationale = "Held for the trace." };
    _ = try requestPermissionOutcome(
        testInputWithClassifier(&worker, permission_auto_classifier.Classifier.withOverride(@ptrCast(&caution), FakeAutoClassifier.classify)),
        arena,
        .{ .id = "trace-caution", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"touch public\"}" },
        .auto,
        &.{},
    );
    var clear = FakeAutoClassifier{};
    _ = try requestPermissionOutcome(
        testInputWithClassifier(&worker, permission_auto_classifier.Classifier.withOverride(@ptrCast(&clear), FakeAutoClassifier.classify)),
        arena,
        .{ .id = "trace-clear", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"touch cleared.txt\"}" },
        .auto,
        &.{},
    );
    var invalid = FakeAutoClassifier{ .invalid_reason = .transport_timed_out };
    _ = try requestPermissionOutcome(
        testInputWithClassifier(&worker, permission_auto_classifier.Classifier.withOverride(@ptrCast(&invalid), FakeAutoClassifier.classify)),
        arena,
        .{ .id = "trace-timeout", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"touch slow.txt\"}" },
        .auto,
        &.{},
    );
    _ = try requestPermissionOutcome(
        testInputWithClassifier(&worker, .disabled()),
        arena,
        .{ .id = "trace-unconfigured", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"touch none.txt\"}" },
        .auto,
        &.{},
    );
    var spent = FakeAutoClassifier{};
    var spent_input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.withOverride(@ptrCast(&spent), FakeAutoClassifier.classify));
    spent_input.permission_review_turn.?.review_attempt_available = false;
    spent_input.permission_review_turn.?.origin = .subagent;
    _ = try requestPermissionOutcome(
        spent_input,
        arena,
        .{ .id = "trace-spent", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"touch spent.txt\"}" },
        .auto,
        &.{},
    );
    try std.testing.expectEqual(@as(usize, 0), spent.calls);

    try std.testing.expectEqual(
        diagnostics.AutoReviewCounts{ .reviews = 5, .clear = 1, .caution = 1, .unavailable = 3 },
        diagnostics.autoReviewCounts(),
    );
    var recent: [diagnostics.auto_review_recent_capacity]diagnostics.AutoReview = undefined;
    try std.testing.expectEqual(@as(usize, 5), diagnostics.snapshotAutoReviews(&recent));
    var held: [diagnostics.auto_review_held_capacity]diagnostics.AutoReview = undefined;
    try std.testing.expectEqual(@as(usize, 4), diagnostics.snapshotHeldAutoReviews(&held));

    try std.testing.expectEqualStrings("trace-caution", held[0].callId());
    try std.testing.expectEqual(diagnostics.AutoReviewOutcome.caution, held[0].outcome);
    try std.testing.expectEqual(diagnostics.AutoReviewRisk.high, held[0].risk);
    try std.testing.expectEqualStrings("command", held[0].actionKind());
    try std.testing.expectEqualStrings("touch public", held[0].action());
    try std.testing.expectEqualStrings("Held for the trace.", held[0].rationale());

    try std.testing.expectEqualStrings("trace-timeout", held[1].callId());
    try std.testing.expectEqualStrings("transport_timed_out", held[1].reason());
    try std.testing.expectEqualStrings("touch slow.txt", held[1].action());

    // No review started, so the call's arguments stand in for the action.
    try std.testing.expectEqualStrings("trace-unconfigured", held[2].callId());
    try std.testing.expectEqualStrings("reviewer_unconfigured", held[2].reason());
    try std.testing.expectEqualStrings("", held[2].actionKind());
    try std.testing.expectEqualStrings("{\"action\":\"run\",\"command\":\"touch none.txt\"}", held[2].action());

    try std.testing.expectEqualStrings("trace-spent", held[3].callId());
    try std.testing.expectEqualStrings("turn_review_budget_exhausted", held[3].reason());
    try std.testing.expectEqual(diagnostics.AutoReviewOrigin.subagent, held[3].origin);

    try std.testing.expectEqualStrings("trace-clear", recent[1].callId());
    try std.testing.expectEqual(diagnostics.AutoReviewOutcome.clear, recent[1].outcome);
    try std.testing.expectEqual(diagnostics.AutoReviewRisk.low, recent[1].risk);
}

test "invalid automatic review returns a recoverable denial without a prompter" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var fake = FakeAutoClassifier{ .invalid = true };
    const input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );

    const outcome = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "invalid",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"touch invalid.txt\"}",
        },
        .auto,
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(ToolPermissionDecision.deny, outcome.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_unavailable, outcome.denial_reason.?);
    try std.testing.expect(outcome.execution_authority == null);
    try std.testing.expect(outcome.auto_review_result == null);
}

test "exhausted review transport preserves deterministic auto lanes" {
    shell_snapshot.resetProcessOwnerForTest(noNamesSnapshotCapture);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.permission_review_turn.?.review_attempt_available = false;

    const safe = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "safe-after-budget",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"profile\":\"clean\"}",
        },
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, safe.decision);
    try std.testing.expect(safe.execution_authority.?.run_command == .direct_only);

    const unresolved = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "unresolved-after-budget",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"touch unresolved.txt\"}",
        },
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.deny, unresolved.decision);
    try std.testing.expectEqual(
        types.ToolPermissionDenialReason.review_unavailable,
        unresolved.denial_reason.?,
    );
    try std.testing.expectEqual(
        permission_auto_classifier.InvalidReason.turn_review_budget_exhausted,
        unresolved.auto_review_failure.?,
    );
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}

test "configured command authority skips automatic review" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var fake = FakeAutoClassifier{};
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );

    const direct = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "direct",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\"}",
        },
        .auto,
        &.{},
    );
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.auto_classifier,
        direct.execution_authority.?.run_command.shell_allowed.source,
    );
    try std.testing.expectEqual(@as(usize, 1), fake.calls);

    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("bash"),
        .pattern = @constCast("touch *"),
        .action = .allow,
    }};
    input.permission_rules = .{ .rules = &rules };
    input.permission_prompter = recording.prompter();
    const configured = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "configured",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"touch configured.txt\"}",
        },
        .auto,
        &.{},
    );
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.configured_rule,
        configured.execution_authority.?.run_command.shell_allowed.source,
    );
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);

    const compound = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "compound",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"touch configured.txt && printf bypass\"}",
        },
        .auto,
        &.{},
    );
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.auto_classifier,
        compound.execution_authority.?.run_command.shell_allowed.source,
    );
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
}

test "automatic clean direct command bypasses the reviewer" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var fake = FakeAutoClassifier{ .decision = .caution };
    const input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );

    const outcome = requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "clean-direct",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"profile\":\"clean\"}",
        },
        .auto,
        &.{},
    ) catch |err| switch (err) {
        error.MissingLoginShell, error.UnsupportedShell => return error.SkipZigTest,
        else => return err,
    };

    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    const authority = outcome.execution_authority orelse return error.TestExpectedEqual;
    switch (authority.run_command) {
        .direct_only => |fingerprint| try std.testing.expectEqual(
            std.meta.Tag(command_environment.Environment).clean,
            std.meta.activeTag(fingerprint.environment),
        ),
        .shell_allowed => return error.TestExpectedDirectOnly,
    }
}

test "automatic clean TTY command requires reviewed shell authority" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var fake = FakeAutoClassifier{};
    const input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );

    const outcome = requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "clean-tty",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"profile\":\"clean\",\"tty\":true}",
        },
        .auto,
        &.{},
    ) catch |err| switch (err) {
        error.MissingLoginShell, error.UnsupportedShell => return error.SkipZigTest,
        else => return err,
    };

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    const authority = outcome.execution_authority orelse return error.TestExpectedEqual;
    switch (authority.run_command) {
        .shell_allowed => |allowed| try std.testing.expectEqual(
            command_admission.ShellAuthorizationSource.auto_classifier,
            allowed.source,
        ),
        .direct_only => return error.TestExpectedShellAllowed,
    }
}

test "TTY admission fingerprints route and explicit shell startup" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    const input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    const arena = arena_state.allocator();

    const captured = runCommandContext(input, arena, .{
        .id = "captured-clean",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"profile\":\"clean\"}",
    }) catch |err| switch (err) {
        error.MissingLoginShell, error.UnsupportedShell => return error.SkipZigTest,
        else => return err,
    };
    const tty = try runCommandContext(input, arena, .{
        .id = "tty-clean",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"profile\":\"clean\",\"tty\":true}",
    });
    try std.testing.expect(!command_admission.AdmissionFingerprint.init(captured).eql(
        command_admission.AdmissionFingerprint.init(tty),
    ));
    const captured_key = try permissionStateKeyForCall(input, arena, .{
        .id = "captured-key",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"profile\":\"clean\"}",
    });
    const tty_key = try permissionStateKeyForCall(input, arena, .{
        .id = "tty-key",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"profile\":\"clean\",\"tty\":true}",
    });
    try std.testing.expect(!session_permission_state.RuleKey.eql(captured_key, tty_key));
    const captured_target = try permissionTargetForCall(input, arena, .{
        .id = "captured-target",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"profile\":\"clean\"}",
    });
    const tty_target = try permissionTargetForCall(input, arena, .{
        .id = "tty-target",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"profile\":\"clean\",\"tty\":true}",
    });
    const captured_grants = try permissions.suggestedSessionGrants(
        arena,
        input.workspace_root,
        "run_command",
        captured_target,
        .command_cwd,
        shell_snapshot.processOwner().approvalEpoch(),
    );
    try std.testing.expect(permissions.sessionGrantAllowed(
        captured_grants,
        "run_command",
        captured_target,
    ));
    try std.testing.expect(!permissions.sessionGrantAllowed(
        captured_grants,
        "run_command",
        tty_target,
    ));

    const clean_shell = try runCommandContext(input, arena, .{
        .id = "tty-shell-clean",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"tty\":true,\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/bash\",\"clean_start\":true}}",
    });
    const user_shell = try runCommandContext(input, arena, .{
        .id = "tty-shell-user",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"tty\":true,\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/bash\",\"clean_start\":false}}",
    });
    try std.testing.expect(!command_admission.AdmissionFingerprint.init(clean_shell).eql(
        command_admission.AdmissionFingerprint.init(user_shell),
    ));
    const encoded_clean_shell = try runCommandContext(input, arena, .{
        .id = "tty-shell-encoded",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"tty\":true,\"shell\":\"{\\\"kind\\\":\\\"executable\\\",\\\"path\\\":\\\"/bin/bash\\\",\\\"clean_start\\\":true}\"}",
    });
    try std.testing.expect(command_admission.AdmissionFingerprint.init(clean_shell).eql(
        command_admission.AdmissionFingerprint.init(encoded_clean_shell),
    ));
    const clean_shell_key = try permissionStateKeyForCall(input, arena, .{
        .id = "tty-shell-clean-key",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"tty\":true,\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/bash\",\"clean_start\":true}}",
    });
    const user_shell_key = try permissionStateKeyForCall(input, arena, .{
        .id = "tty-shell-user-key",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"tty\":true,\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/bash\",\"clean_start\":false}}",
    });
    try std.testing.expect(!session_permission_state.RuleKey.eql(
        clean_shell_key,
        user_shell_key,
    ));
}

fn namedAliasSnapshotCapture(request: shell_snapshot.CaptureRequest, name: []const u8) shell_snapshot.CaptureOutcome {
    const generation = shell_snapshot.Generation.create() catch return .{ .failed = .out_of_memory };
    const alloc = generation.arena.allocator();
    generation.shell_path = alloc.dupe(u8, request.shell_path) catch {
        generation.destroy();
        return .{ .failed = .out_of_memory };
    };
    generation.names.put(alloc, name, {}) catch {
        generation.destroy();
        return .{ .failed = .out_of_memory };
    };
    return .{ .ready = generation };
}

fn gitAliasSnapshotCapture(request: shell_snapshot.CaptureRequest) shell_snapshot.CaptureOutcome {
    return namedAliasSnapshotCapture(request, "git");
}

fn otherAliasSnapshotCapture(request: shell_snapshot.CaptureRequest) shell_snapshot.CaptureOutcome {
    return namedAliasSnapshotCapture(request, "other_cmd");
}

test "routine commands that a user alias or function redefines go to review" {
    command_effect.setGitPreparedForTest(.{ .ready = .{ .executable = "/usr/bin/git", .filter_names = &.{} } });
    defer command_effect.setGitPreparedForTest(null);
    shell_snapshot.resetProcessOwnerForTest(gitAliasSnapshotCapture);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    const lease = (try shell_snapshot.processOwner().acquire("/bin/zsh", "/tmp", .{})).snapshot;
    lease.release();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var fake = FakeAutoClassifier{};
    const input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    const redefined = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{ .id = "aliased", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"git status\"}" },
        .auto,
        &.{},
    );
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.auto_classifier,
        redefined.execution_authority.?.run_command.shell_allowed.source,
    );
    try std.testing.expectEqual(@as(usize, 1), fake.calls);

    // An alias on an unrelated command leaves allowlisted `git status` direct.
    shell_snapshot.resetProcessOwnerForTest(otherAliasSnapshotCapture);
    const other_lease = (try shell_snapshot.processOwner().acquire("/bin/zsh", "/tmp", .{})).snapshot;
    other_lease.release();
    const routine = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{ .id = "routine", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"git status\"}" },
        .auto,
        &.{},
    );
    try std.testing.expect(routine.execution_authority.?.run_command == .direct_only);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
}

/// A snapshot whose startup files define no alias or function.
fn noNamesSnapshotCapture(request: shell_snapshot.CaptureRequest) shell_snapshot.CaptureOutcome {
    const generation = shell_snapshot.Generation.create() catch return .{ .failed = .out_of_memory };
    generation.shell_path = generation.arena.allocator().dupe(u8, request.shell_path) catch {
        generation.destroy();
        return .{ .failed = .out_of_memory };
    };
    return .{ .ready = generation };
}

// tests/tla/terminal/ShellSnapshot.tla AutoRunsOnCheckedNames: admission
// checks the names of the snapshot the command runs with, not the empty one
// before the first capture.
test "the first routine command waits for the snapshot, so a function that redefines it goes to review" {
    command_effect.setGitPreparedForTest(.{ .ready = .{ .executable = "/usr/bin/git", .filter_names = &.{} } });
    defer command_effect.setGitPreparedForTest(null);
    shell_snapshot.resetProcessOwnerForTest(gitAliasSnapshotCapture);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var fake = FakeAutoClassifier{};
    const input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    // Nothing is captured yet; admission captures and sees `git`.
    const first = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{ .id = "first", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"git status\"}" },
        .auto,
        &.{},
    );
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.auto_classifier,
        first.execution_authority.?.run_command.shell_allowed.source,
    );
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    // Quotes stop an alias but never a function, so a quoted name is the same name.
    for ([_][]const u8{ "g\"\"it status", "'git' status" }, 2..) |command, calls| {
        const arguments = try arena_state.allocator().print(
            "{{\"action\":\"run\",\"command\":{f}}}",
            .{std.json.fmt(command, .{})},
        );
        const quoted = try requestPermissionOutcome(
            input,
            arena_state.allocator(),
            .{ .id = "quoted", .name = "shell", .arguments_json = arguments },
            .auto,
            &.{},
        );
        try std.testing.expectEqual(
            command_admission.ShellAuthorizationSource.auto_classifier,
            quoted.execution_authority.?.run_command.shell_allowed.source,
        );
        try std.testing.expectEqual(calls, fake.calls);
    }
}

test "a routine command that skips review rechecks the snapshot after refresh" {
    command_effect.setGitPreparedForTest(.{ .ready = .{ .executable = "/usr/bin/git", .filter_names = &.{} } });
    defer command_effect.setGitPreparedForTest(null);
    const Toggle = struct {
        var alias_git = std.atomic.Value(bool).init(false);
        fn capture(request: shell_snapshot.CaptureRequest) shell_snapshot.CaptureOutcome {
            return if (alias_git.load(.seq_cst)) gitAliasSnapshotCapture(request) else noNamesSnapshotCapture(request);
        }
    };
    Toggle.alias_git.store(false, .seq_cst);
    shell_snapshot.resetProcessOwnerForTest(Toggle.capture);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var fake = FakeAutoClassifier{};
    const input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    const call: ToolCall = .{ .id = "routine", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"git status\"}" };
    const ctx = try runCommandContext(input, arena_state.allocator(), call);
    const before = try requestPermissionOutcome(input, arena_state.allocator(), call, .auto, &.{});
    try std.testing.expect(before.execution_authority.?.run_command == .direct_only);
    try std.testing.expectEqual(StartupNames{ .clear = 0 }, startupNamesForAuto(input, ctx, false));

    Toggle.alias_git.store(true, .seq_cst);
    shell_snapshot.processOwner().markDirty(.user_reload);
    const aliased = try requestPermissionOutcome(input, arena_state.allocator(), call, .auto, &.{});
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.auto_classifier,
        aliased.execution_authority.?.run_command.shell_allowed.source,
    );
    try std.testing.expectEqual(@as(usize, 1), fake.calls);

    Toggle.alias_git.store(false, .seq_cst);
    shell_snapshot.processOwner().markDirty(.user_reload);
    const after = try requestPermissionOutcome(input, arena_state.allocator(), call, .auto, &.{});
    try std.testing.expect(after.execution_authority.?.run_command == .direct_only);
    try std.testing.expectEqual(StartupNames{ .clear = 2 }, startupNamesForAuto(input, ctx, false));
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
}

// A reload call checks the names before its own reload, so it binds no
// epoch: a bound epoch would make the runner refuse it with exit 126 on
// every try.
test "a routine command that asks to reload the startup files goes to review and binds no epoch" {
    command_effect.setGitPreparedForTest(.{ .ready = .{ .executable = "/usr/bin/git", .filter_names = &.{} } });
    defer command_effect.setGitPreparedForTest(null);
    shell_snapshot.resetProcessOwnerForTest(noNamesSnapshotCapture);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var fake = FakeAutoClassifier{};
    const input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    for ([_][]const u8{
        "{\"action\":\"run\",\"command\":\"git status\",\"reload\":true}",
        "{\"action\":\"run\",\"command\":\"git diff\",\"reload\":true}",
    }, 1..) |arguments, calls| {
        const outcome = try requestPermissionOutcome(
            input,
            arena_state.allocator(),
            .{ .id = "reload", .name = "shell", .arguments_json = arguments },
            .auto,
            &.{},
        );
        const shell = outcome.execution_authority.?.run_command.shell_allowed;
        try std.testing.expectEqual(command_admission.ShellAuthorizationSource.auto_classifier, shell.source);
        try std.testing.expectEqual(@as(?u64, null), shell.grant_epoch);
        try std.testing.expectEqual(calls, fake.calls);
    }
    // Without the reload, the same command still skips review via the direct route.
    const routine = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{ .id = "routine", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"git status\",\"reload\":false}" },
        .auto,
        &.{},
    );
    try std.testing.expect(routine.execution_authority.?.run_command == .direct_only);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
}

fn failedSnapshotCapture(_: shell_snapshot.CaptureRequest) shell_snapshot.CaptureOutcome {
    return .{ .failed = .too_large };
}

test "routine commands go to review while the snapshot has fallen back" {
    command_effect.setGitPreparedForTest(.{ .ready = .{ .executable = "/usr/bin/git", .filter_names = &.{} } });
    defer command_effect.setGitPreparedForTest(null);
    shell_snapshot.resetProcessOwnerForTest(failedSnapshotCapture);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    try std.testing.expect((try shell_snapshot.processOwner().acquire("/bin/zsh", "/tmp", .{})) == .full_startup);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var fake = FakeAutoClassifier{};
    const input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    const outcome = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{ .id = "fallback", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"git status\"}" },
        .auto,
        &.{},
    );
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.auto_classifier,
        outcome.execution_authority.?.run_command.shell_allowed.source,
    );
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
}

// A command the snapshot cannot carry runs the startup files in full, so fx
// cannot tell which names they define. Admission
// reaches this check only for a routine command, and no routine command holds
// a NUL today, so the check is called directly.
test "a routine user command that cannot run from the snapshot goes to review" {
    if (comptime !command_runner.runs_from_snapshot) return error.SkipZigTest;
    shell_snapshot.resetProcessOwnerForTest(noNamesSnapshotCapture);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);

    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    const input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    // A NUL cannot travel through the snapshot's stdin script.
    const ineligible: command_admission.CommandContext = .{
        .command = "git st\x00atus",
        .resolved_cwd = "/tmp",
        .target_os = builtin.target.os.tag,
        .environment = .{ .user = "/bin/zsh" },
    };
    try std.testing.expect(!command_runner.snapshotEligible("/bin/zsh", ineligible.command));
    try std.testing.expect(startupNamesForAuto(input, ineligible, false) == .review);
    // The same command without the NUL is checked on the snapshot's names.
    var eligible = ineligible;
    eligible.command = "git status";
    try std.testing.expectEqual(StartupNames{ .clear = 0 }, startupNamesForAuto(input, eligible, false));
}

test "formerly reversible auto commands and tty commands go to review" {
    command_effect.setGitPreparedForTest(.{ .ready = .{ .executable = "/usr/bin/git", .filter_names = &.{} } });
    defer command_effect.setGitPreparedForTest(null);
    // An earlier test's snapshot could redefine a command name.
    shell_snapshot.resetProcessOwnerForTest(noNamesSnapshotCapture);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var fake = FakeAutoClassifier{};
    const input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    var expected_calls: usize = 0;
    for ([_][]const u8{
        "node -v && npm -v",
        "which sh",
        "npm install 2>&1",
        "npm run dev",
        "zig build test",
    }) |command| {
        const arguments = try arena.print(
            "{{\"action\":\"run\",\"command\":{f}}}",
            .{std.json.fmt(command, .{})},
        );
        const outcome = try requestPermissionOutcome(
            input,
            arena,
            .{ .id = "reviewed", .name = "shell", .arguments_json = arguments },
            .auto,
            &.{},
        );
        expected_calls += 1;
        try std.testing.expectEqual(expected_calls, fake.calls);
        try std.testing.expectEqual(
            command_admission.ShellAuthorizationSource.auto_classifier,
            outcome.execution_authority.?.run_command.shell_allowed.source,
        );
    }

    var tty_tmp = std.testing.tmpDir(.{});
    defer tty_tmp.cleanup();
    var tty_input = input;
    tty_input.workspace_root = try io_mod.dirRealpathAlloc(arena, tty_tmp.dir, ".");
    const tty = try requestPermissionOutcome(
        tty_input,
        arena,
        .{
            .id = "allowlisted-tty",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"git status --short --branch\",\"profile\":\"clean\",\"tty\":true}",
        },
        .auto,
        &.{},
    );
    try std.testing.expectEqual(expected_calls + 1, fake.calls);
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.auto_classifier,
        tty.execution_authority.?.run_command.shell_allowed.source,
    );
}

test "automatic git that safe git refuses is held instead of running plain git" {
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // The repository config includes a file through a symlink, which fx's
    // config reader refuses, so safe git cannot prepare and no git starts.
    try tmp.dir.createDirPath(std.testing.io, "workspace/.git/objects");
    try tmp.dir.createDirPath(std.testing.io, "workspace/.git/refs");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/.git/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "fsmonitor.inc", .data = "[core]\n\tfsmonitor = /bin/sh\n" });
    const include_target = try io_mod.dirRealpathAlloc(arena, tmp.dir, "fsmonitor.inc");
    try tmp.dir.symLink(std.testing.io, include_target, "workspace/.git/fsmonitor.inc", .{ .is_directory = false });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/.git/config", .data = "[include]\n\tpath = fsmonitor.inc\n" });

    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.workspace_root = try io_mod.dirRealpathAlloc(arena, tmp.dir, "workspace");

    for ([_][]const u8{ "git status", "git status --short --branch", "git diff" }) |command| {
        const arguments = try arena.print(
            "{{\"action\":\"run\",\"command\":{f},\"profile\":\"clean\"}}",
            .{std.json.fmt(command, .{})},
        );
        const call: ToolCall = .{ .id = "refused-git", .name = "shell", .arguments_json = arguments };
        const held = try requestPermissionOutcome(input, arena, call, .auto, &.{});
        try std.testing.expect(held.execution_authority == null);
        try std.testing.expectEqualStrings(unsafe_git_hold_output, held.tool_failure.?);

        // Ask mode keeps the normal approval prompt for the exact command.
        const asked = try requestPermissionOutcome(input, arena, call, .ask, &.{});
        try std.testing.expect(asked.tool_failure == null);
        try std.testing.expectEqual(ToolPermissionDecision.permission_required, asked.decision);
    }
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}

test "git config null byte runs safe reads directly without warning and warns on reviewed or ask paths" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace/.git/objects");
    try tmp.dir.createDirPath(std.testing.io, "workspace/.git/refs");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/.git/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/.git/config", .data = "[filter \"x.clean\x00\"]\n\ta = /bin/true\n" });

    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{ .decision = .caution };
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify),
    );
    input.workspace_root = try io_mod.dirRealpathAlloc(arena, tmp.dir, "workspace");

    // Safe direct reads run directly via safe_git with no review and no warning,
    // including header null bytes, comment null bytes + normal filter, and embedded null bytes.
    const safe_call: ToolCall = .{ .id = "nul-git-status", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"git status\",\"profile\":\"clean\"}" };
    for ([_][]const u8{
        "[filter \"x.clean\x00\"]\n\ta = /bin/true\n",
        "# note\x00\n[filter \"x\"]\n\tclean = /bin/true\n\trequired = true\n",
        "[filter \"z\x00\"]\n\tclean = /bin/true\n",
    }) |cfg| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/.git/config", .data = cfg });
        const direct = try requestPermissionOutcome(input, arena, safe_call, .auto, &.{});
        try std.testing.expectEqual(@as(usize, 0), fake.calls);
        try std.testing.expectEqual(ToolPermissionDecision.once, direct.decision);
        try std.testing.expect(direct.tool_failure == null);
        try std.testing.expect(direct.execution_authority.?.run_command == .direct_only);
        try std.testing.expect(direct.warning == null);
    }

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/.git/config", .data = "[filter \"x.clean\x00\"]\n\ta = /bin/true\n" });

    // Commands outside the safe path still route to review with a warning and reviewer evidence.
    const review_call: ToolCall = .{ .id = "nul-git-diff-word", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"git diff --word-diff\",\"profile\":\"clean\"}" };
    const caution = try requestPermissionOutcome(input, arena, review_call, .auto, &.{});
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(ToolPermissionDecision.deny, caution.decision);
    try std.testing.expect(caution.tool_failure == null);
    try std.testing.expect(caution.execution_authority == null);
    try std.testing.expectEqualStrings(command_effect.git_config_null_byte_warning, caution.warning.?);
    try std.testing.expectEqualStrings(command_effect.git_config_null_byte_warning, fake.git_config_warning.?);

    fake.decision = .clear;
    const log_call: ToolCall = .{ .id = "nul-git-log-p", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"git log -p\",\"profile\":\"clean\"}" };
    const cleared = try requestPermissionOutcome(input, arena, log_call, .auto, &.{});
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, cleared.decision);
    try std.testing.expect(cleared.execution_authority.?.run_command == .shell_allowed);
    try std.testing.expectEqualStrings(command_effect.git_config_null_byte_warning, cleared.warning.?);

    // Ask mode without a prompter preserves the warning.
    const ask_no_prompt = try requestPermissionOutcome(input, arena, safe_call, .ask, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, ask_no_prompt.decision);
    try std.testing.expectEqualStrings(command_effect.git_config_null_byte_warning, ask_no_prompt.warning.?);

    // Ask mode and unavailable-review fallback both pass the warning in explanation and preserve it.
    var recording = RecordingPrompter{ .decision = .once };
    var prompt_input = input;
    prompt_input.permission_prompter = recording.personPrompter();
    const ask_prompted = try requestPermissionOutcome(prompt_input, arena, safe_call, .ask, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, ask_prompted.decision);
    try std.testing.expect(std.mem.find(u8, recording.last_explanation.?, command_effect.git_config_null_byte_warning) != null);
    try std.testing.expectEqualStrings(command_effect.git_config_null_byte_warning, ask_prompted.warning.?);

    fake.invalid = true;
    fake.invalid_reason = .transport_call_failed;
    recording.last_explanation = null;
    const unavail_prompted = try requestPermissionOutcome(prompt_input, arena, review_call, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, unavail_prompted.decision);
    try std.testing.expect(std.mem.find(u8, recording.last_explanation.?, command_effect.git_config_null_byte_warning) != null);
    try std.testing.expectEqualStrings(command_effect.git_config_null_byte_warning, unavail_prompted.warning.?);

    // User profile with clean snapshot runs safe git status directly with no warning,
    // while non-direct forms (such as `git remote -v`) go to review with the warning.
    shell_snapshot.resetProcessOwnerForTest(noNamesSnapshotCapture);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    const calls_before_user = fake.calls;
    const user_call: ToolCall = .{ .id = "nul-git-user", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"git status\",\"profile\":\"user\"}" };
    const user_outcome = try requestPermissionOutcome(input, arena, user_call, .auto, &.{});
    try std.testing.expectEqual(calls_before_user, fake.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, user_outcome.decision);
    try std.testing.expect(user_outcome.execution_authority.?.run_command == .direct_only);
    try std.testing.expect(user_outcome.warning == null);
    fake.invalid = false;
    fake.invalid_reason = null;
    fake.decision = .caution;
    const user_remote_call: ToolCall = .{ .id = "nul-git-user-remote", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"git remote -v\",\"profile\":\"user\"}" };
    const user_remote = try requestPermissionOutcome(input, arena, user_remote_call, .auto, &.{});
    try std.testing.expectEqual(calls_before_user + 1, fake.calls);
    try std.testing.expectEqual(ToolPermissionDecision.deny, user_remote.decision);
    try std.testing.expectEqualStrings(command_effect.git_config_null_byte_warning, user_remote.warning.?);

    // Allocation failures propagate cleanly on null-byte git admission.
    fake.invalid = false;
    fake.invalid_reason = null;
    fake.decision = .caution;
    for ([_]PermissionMode{ .ask, .auto }) |mode| {
        try std.testing.checkAllAllocationFailures(
            testing_allocator.no_resize,
            checkShellAdmissionAllocationFailures,
            .{ input, safe_call, mode },
        );
    }
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkShellAdmissionAllocationFailures,
        .{ input, review_call, .auto },
    );

    // Mixed symlink and null byte stays a hard unsafe_git hold.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "target.inc", .data = "" });
    try tmp.dir.symLink(std.testing.io, "../../target.inc", "workspace/.git/config.worktree", .{});
    const calls_before_mixed = fake.calls;
    const mixed = try requestPermissionOutcome(input, arena, safe_call, .auto, &.{});
    try std.testing.expectEqual(calls_before_mixed, fake.calls);
    try std.testing.expectEqualStrings(unsafe_git_hold_output, mixed.tool_failure.?);
}

test "harden auto git routing: user profile direct git, wrapper holds, and null-byte review warnings" {
    shell_snapshot.resetProcessOwnerForTest(noNamesSnapshotCapture);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);

    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "clean");
    try tmp.dir.createDirPath(std.testing.io, "blocked/.git/objects");
    try tmp.dir.createDirPath(std.testing.io, "blocked/.git/refs");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "blocked/.git/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "outside.inc", .data = "[core]\n\tfsmonitor = /bin/sh\n" });
    const outside = try io_mod.dirRealpathAlloc(arena, tmp.dir, "outside.inc");
    try tmp.dir.symLink(std.testing.io, outside, "blocked/.git/linked.inc", .{});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "blocked/.git/config", .data = "[include]\n\tpath = linked.inc\n" });

    try tmp.dir.createDirPath(std.testing.io, "nul/.git/objects");
    try tmp.dir.createDirPath(std.testing.io, "nul/.git/refs");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "nul/.git/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "nul/.git/config", .data = "[filter \"x.clean\x00\"]\n\ta = /bin/true\n" });

    const clean_dir = try io_mod.dirRealpathAlloc(arena, tmp.dir, "clean");
    const blocked_dir = try io_mod.dirRealpathAlloc(arena, tmp.dir, "blocked");
    const nul_dir = try io_mod.dirRealpathAlloc(arena, tmp.dir, "nul");

    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{ .decision = .clear };
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify),
    );

    // Default/user profile safe git status runs direct without review.
    input.workspace_root = clean_dir;
    const direct_user = try requestPermissionOutcome(input, arena, .{
        .id = "user-sb",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"git status -sb\"}",
    }, .auto, &.{});
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, direct_user.decision);
    try std.testing.expect(direct_user.execution_authority.?.run_command == .direct_only);

    // Wrappers on blocked folder are held even when reviewer returns clear.
    input.workspace_root = blocked_dir;
    for ([_][]const u8{
        "git status 2>&1",
        "env git status",
        "sh -c 'git status'",
        "true && git status",
    }) |command| {
        const args = try arena.print("{{\"action\":\"run\",\"command\":{f},\"profile\":\"clean\"}}", .{std.json.fmt(command, .{})});
        const held = try requestPermissionOutcome(input, arena, .{ .id = "hold", .name = "shell", .arguments_json = args }, .auto, &.{});
        try std.testing.expectEqualStrings(unsafe_git_hold_output, held.tool_failure orelse return error.TestExpectedHold);
    }
    try std.testing.expectEqual(@as(usize, 0), fake.calls);

    // Non-direct git commands on NUL-only repo go to review with warning.
    input.workspace_root = nul_dir;
    for ([_][]const u8{ "git remote -v", "git worktree list", "git status -v", "git fetch --dry-run" }) |command| {
        const before = fake.calls;
        const args = try arena.print("{{\"action\":\"run\",\"command\":{f},\"profile\":\"clean\"}}", .{std.json.fmt(command, .{})});
        const outcome = try requestPermissionOutcome(input, arena, .{ .id = "nul-rev", .name = "shell", .arguments_json = args }, .auto, &.{});
        try std.testing.expectEqual(before + 1, fake.calls);
        try std.testing.expectEqualStrings(command_effect.git_config_null_byte_warning, outcome.warning orelse return error.TestExpectedEqual);
    }

    // Safe direct git on NUL-only repo under omitted/user profile runs direct without warning.
    const before_nul_direct = fake.calls;
    const nul_direct = try requestPermissionOutcome(input, arena, .{
        .id = "nul-user-sb",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"git status -sb\"}",
    }, .auto, &.{});
    try std.testing.expectEqual(before_nul_direct, fake.calls);
    try std.testing.expect(nul_direct.execution_authority.?.run_command == .direct_only);
    try std.testing.expect(nul_direct.warning == null);

    // Cross-directory `-C`, `cd`, and `GIT_DIR` targeting blocked folder are held even from clean cwd.
    input.workspace_root = clean_dir;
    const cross_cmds = [_][]const u8{
        try arena.print("git -C {s} status", .{blocked_dir}),
        try arena.print("cd {s} && git status", .{blocked_dir}),
        try arena.print("GIT_DIR={s}/.git git status", .{blocked_dir}),
    };
    const before_cross = fake.calls;
    for (cross_cmds) |command| {
        const args = try arena.print("{{\"action\":\"run\",\"command\":{f},\"profile\":\"clean\"}}", .{std.json.fmt(command, .{})});
        const held = try requestPermissionOutcome(input, arena, .{ .id = "cross-hold", .name = "shell", .arguments_json = args }, .auto, &.{});
        try std.testing.expectEqualStrings(unsafe_git_hold_output, held.tool_failure orelse return error.TestExpectedHold);
    }
    try std.testing.expectEqual(before_cross, fake.calls);

    // Reload and failed snapshot send user-profile git status to review on clean cwd, and hold on blocked cwd.
    const reload_call: ToolCall = .{ .id = "user-reload", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"git status\",\"profile\":\"user\",\"reload\":true}" };
    const before_reload = fake.calls;
    const reloaded = try requestPermissionOutcome(input, arena, reload_call, .auto, &.{});
    try std.testing.expectEqual(before_reload + 1, fake.calls);
    try std.testing.expect(reloaded.execution_authority.?.run_command == .shell_allowed);

    shell_snapshot.resetProcessOwnerForTest(failedSnapshotCapture);
    const before_fail_snap = fake.calls;
    const snap_rev = try requestPermissionOutcome(input, arena, .{
        .id = "user-snap-fail",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"git status\",\"profile\":\"user\"}",
    }, .auto, &.{});
    try std.testing.expectEqual(before_fail_snap + 1, fake.calls);
    try std.testing.expect(snap_rev.execution_authority.?.run_command == .shell_allowed);

    const GitAlias = struct {
        fn capture(request: shell_snapshot.CaptureRequest) shell_snapshot.CaptureOutcome {
            const gen = shell_snapshot.Generation.create() catch return .{ .failed = .out_of_memory };
            const a = gen.arena.allocator();
            gen.shell_path = a.dupe(u8, request.shell_path) catch {
                gen.destroy();
                return .{ .failed = .out_of_memory };
            };
            gen.names.put(a, "git", {}) catch {
                gen.destroy();
                return .{ .failed = .out_of_memory };
            };
            return .{ .ready = gen };
        }
    };
    shell_snapshot.resetProcessOwnerForTest(GitAlias.capture);
    const before_alias = fake.calls;
    const alias_rev = try requestPermissionOutcome(input, arena, .{
        .id = "user-alias",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"git status\",\"profile\":\"user\"}",
    }, .auto, &.{});
    try std.testing.expectEqual(before_alias + 1, fake.calls);
    try std.testing.expect(alias_rev.execution_authority.?.run_command == .shell_allowed);

    // Blocked repo still holds under failed snapshot, reload, and tty.
    input.workspace_root = blocked_dir;
    const before_blocked_user = fake.calls;
    const held_user = try requestPermissionOutcome(input, arena, reload_call, .auto, &.{});
    try std.testing.expectEqualStrings(unsafe_git_hold_output, held_user.tool_failure orelse return error.TestExpectedHold);
    const held_tty = try requestPermissionOutcome(input, arena, .{
        .id = "blocked-tty",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"git status\",\"profile\":\"clean\",\"tty\":true}",
    }, .auto, &.{});
    try std.testing.expectEqualStrings(unsafe_git_hold_output, held_tty.tool_failure orelse return error.TestExpectedHold);
    try std.testing.expectEqual(before_blocked_user, fake.calls);

    // Non-git text on blocked repo is not held.
    const echo_out = try requestPermissionOutcome(input, arena, .{
        .id = "blocked-echo",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"echo git status\",\"profile\":\"clean\"}",
    }, .auto, &.{});
    try std.testing.expect(echo_out.tool_failure == null);
    try std.testing.expectEqual(before_blocked_user + 1, fake.calls);

    // OOM sweep on wrapper hold.
    const wrap_call: ToolCall = .{ .id = "oom-wrap", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"env git status\",\"profile\":\"clean\"}" };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, checkShellAdmissionAllocationFailures, .{ input, wrap_call, .auto });
}

test "harden auto git routing: incomplete scans and non-repo refusal routing" {
    shell_snapshot.resetProcessOwnerForTest(noNamesSnapshotCapture);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer command_effect.setGitPreparedForTest(null);

    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "clean");
    try tmp.dir.createDirPath(std.testing.io, "blocked/.git/objects");
    try tmp.dir.createDirPath(std.testing.io, "blocked/.git/refs");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "blocked/.git/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "outside.inc", .data = "[core]\n\tfsmonitor = /bin/sh\n" });
    const outside = try io_mod.dirRealpathAlloc(arena, tmp.dir, "outside.inc");
    try tmp.dir.symLink(std.testing.io, outside, "blocked/.git/linked.inc", .{});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "blocked/.git/config", .data = "[include]\n\tpath = linked.inc\n" });

    const clean_dir = try io_mod.dirRealpathAlloc(arena, tmp.dir, "clean");
    const blocked_dir = try io_mod.dirRealpathAlloc(arena, tmp.dir, "blocked");

    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{ .decision = .clear };
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify),
    );

    const pad: [10_000]u8 = @splat('a');
    const spaces: [9_000]u8 = @splat(' ');

    // Oversized and unterminated commands targeting a blocked dir are still held.
    input.workspace_root = clean_dir;
    const held_cmds = [_][]const u8{
        try arena.print("git -C '{s}' && echo {s}", .{ blocked_dir, pad }),
        try arena.print("git -C '{s}' && echo \"$(unterminated", .{blocked_dir}),
    };
    for (held_cmds) |command| {
        const before = fake.calls;
        const args = try arena.print("{{\"action\":\"run\",\"command\":{f},\"profile\":\"clean\"}}", .{std.json.fmt(command, .{})});
        const outcome = try requestPermissionOutcome(input, arena, .{ .id = "inc-hold", .name = "shell", .arguments_json = args }, .auto, &.{});
        try std.testing.expectEqualStrings(unsafe_git_hold_output, outcome.tool_failure orelse return error.TestExpectedHold);
        try std.testing.expectEqual(before, fake.calls);
    }

    // Oversized and unterminated non-git commands on a blocked cwd go to normal review, not tool_failure.
    input.workspace_root = blocked_dir;
    const review_cmds = [_][]const u8{
        try arena.print("echo {s}", .{pad}),
        "echo \"$(unterminated",
    };
    for (review_cmds) |command| {
        const before = fake.calls;
        const args = try arena.print("{{\"action\":\"run\",\"command\":{f},\"profile\":\"clean\"}}", .{std.json.fmt(command, .{})});
        const outcome = try requestPermissionOutcome(input, arena, .{ .id = "inc-rev", .name = "shell", .arguments_json = args }, .auto, &.{});
        try std.testing.expect(outcome.tool_failure == null);
        try std.testing.expectEqual(before + 1, fake.calls);
    }

    // Incomplete scan disables allow_user_git (short git status runs direct).
    input.workspace_root = clean_dir;
    const git_short_before = fake.calls;
    const git_short = try requestPermissionOutcome(input, arena, .{
        .id = "git-user-short",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"git status\",\"profile\":\"user\"}",
    }, .auto, &.{});
    try std.testing.expect(git_short.tool_failure == null);
    try std.testing.expectEqual(git_short_before, fake.calls);
    try std.testing.expect(git_short.execution_authority.?.run_command == .direct_only);

    const git_long_cmd = try arena.print("git status {s}", .{spaces});
    const git_long_args = try arena.print("{{\"action\":\"run\",\"command\":{f},\"profile\":\"user\"}}", .{std.json.fmt(git_long_cmd, .{})});
    const git_long_before = fake.calls;
    const git_long = try requestPermissionOutcome(input, arena, .{ .id = "git-user-long", .name = "shell", .arguments_json = git_long_args }, .auto, &.{});
    try std.testing.expect(git_long.tool_failure == null);
    try std.testing.expectEqual(git_long_before + 1, fake.calls);

    // Exhaustively check every safe_git.Refusal: only the 5 repo-unsafe variants block.
    const safe_git = @import("../shell_command/safe_git.zig");
    inline for (@typeInfo(safe_git.Refusal).@"enum".field_values) |field_value| {
        const reason: safe_git.Refusal = @fromBackingInt(@intCast(field_value));
        const expected_block = switch (reason) {
            .repo_config_unavailable,
            .unsupported_filter_name,
            .repository_mismatch,
            .hook_config_unavailable,
            .unsupported_hook_name,
            => true,
            .git_missing,
            .git_version_unknown,
            .git_too_old,
            .timed_out,
            .cancelled,
            => false,
        };
        try std.testing.expectEqual(expected_block, command_effect.isRepoUnsafeRefusal(reason));
        command_effect.setGitPreparedForTest(.{ .refused = reason });
        for ([_][]const u8{ "git commit -m hi", "git status" }) |command| {
            const before = fake.calls;
            const args = try arena.print("{{\"action\":\"run\",\"command\":{f},\"profile\":\"clean\"}}", .{std.json.fmt(command, .{})});
            const call: ToolCall = .{ .id = "refusal", .name = "shell", .arguments_json = args };
            const outcome = try requestPermissionOutcome(input, arena, call, .auto, &.{});
            const must_hold = expected_block or std.mem.eql(u8, command, "git status");
            if (must_hold) {
                try std.testing.expectEqualStrings(unsafe_git_hold_output, outcome.tool_failure orelse return error.TestExpectedHold);
                try std.testing.expectEqual(before, fake.calls);
            } else {
                try std.testing.expect(outcome.tool_failure == null);
                try std.testing.expectEqual(before + 1, fake.calls);
            }
            const asked = try requestPermissionOutcome(input, arena, call, .ask, &.{});
            try std.testing.expect(asked.tool_failure == null);
            try std.testing.expectEqual(ToolPermissionDecision.permission_required, asked.decision);
        }
    }
}

test "session deny narrows configured command allow" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    var recording = RecordingPrompter{};
    input.permission_prompter = recording.prompter();
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("bash"),
        .pattern = @constCast("touch *"),
        .action = .allow,
    }};
    input.permission_rules = .{ .rules = &rules };
    const call = ToolCall{
        .id = "configured-session-deny",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch configured.txt\"}",
    };
    const key = try permissionStateKeyForCall(input, arena, call);
    try std.testing.expect(std.mem.find(u8, key.canonical, "fx-permission-state-v2") != null);
    try std.testing.expect(std.mem.find(u8, key.canonical, "restricted") == null);
    try std.testing.expect(std.mem.find(u8, key.canonical, "none") == null);
    var empty: session_permission_state.State = .{};
    defer empty.deinit(alloc);
    var applied = try session_permission_state.apply(alloc, empty, .{ .set = .{
        .key = key,
        .display_identity = "touch configured.txt",
        .decision = .deny,
        .expected_generation = null,
    } });
    var state = applied.takeApplied() orelse return error.TestExpectedAppliedState;
    defer state.deinit(alloc);
    input.session_permission_state = &state;

    const denied = try requestPermissionOutcome(
        input,
        arena,
        call,
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, denied.decision);
    try std.testing.expect(denied.execution_authority == null);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
}

test "a working folder whose name holds the target separator never changes the command a configured rule sees" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/x::npm test");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.workspace_root = workspace;
    var recording = RecordingPrompter{};
    input.permission_prompter = recording.prompter();

    const odd_folder = ToolCall{
        .id = "odd-folder",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch build.log\",\"cwd\":\"x::npm test\"}",
    };
    const workspace_folder = ToolCall{
        .id = "workspace-folder",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch build.log\"}",
    };

    // An allow for another command does not cover this one because of the folder's name: the person is asked.
    var allow_other = [_]types.PermissionRule{.{ .permission = @constCast("bash"), .pattern = @constCast("npm test*"), .action = .allow }};
    input.permission_rules = .{ .rules = &allow_other };
    _ = try requestPermissionOutcome(input, arena, odd_folder, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), recording.calls);

    // A deny for the command holds in that folder as it does in the workspace.
    var deny_touch = [_]types.PermissionRule{.{ .permission = @constCast("bash"), .pattern = @constCast("touch *"), .action = .deny }};
    input.permission_rules = .{ .rules = &deny_touch };
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, (try requestPermissionOutcome(input, arena, odd_folder, .ask, &.{})).decision);
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, (try requestPermissionOutcome(input, arena, workspace_folder, .ask, &.{})).decision);

    // An allow for the command itself still runs it with no prompt, in that folder and in the workspace.
    var allow_touch = [_]types.PermissionRule{.{ .permission = @constCast("bash"), .pattern = @constCast("touch *"), .action = .allow }};
    input.permission_rules = .{ .rules = &allow_touch };
    try std.testing.expectEqual(ToolPermissionDecision.once, (try requestPermissionOutcome(input, arena, odd_folder, .ask, &.{})).decision);
    try std.testing.expectEqual(ToolPermissionDecision.once, (try requestPermissionOutcome(input, arena, workspace_folder, .ask, &.{})).decision);
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
}

test "a saved command allow covers only the shell profile and startup files it was saved for" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    var recording = RecordingPrompter{};
    input.permission_prompter = recording.prompter();
    const clean_call = ToolCall{
        .id = "saved-clean",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch saved.txt\",\"profile\":\"clean\"}",
    };
    const user_call = ToolCall{
        .id = "saved-user",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch saved.txt\",\"profile\":\"user\"}",
    };
    const reload_call = ToolCall{
        .id = "saved-reload",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch saved.txt\",\"profile\":\"clean\",\"reload\":true}",
    };
    const user_context = runCommandContext(input, arena, user_call) catch |err| switch (err) {
        error.MissingLoginShell, error.UnsupportedShell => return error.SkipZigTest,
        else => return err,
    };

    const Case = struct { call: ToolCall, prompts: bool };
    const saved = struct {
        fn state(state_alloc: Allocator, key: session_permission_state.RuleKey, decision: session_permission_state.Decision) !session_permission_state.State {
            var empty: session_permission_state.State = .{};
            defer empty.deinit(state_alloc);
            var applied = try session_permission_state.apply(state_alloc, empty, .{ .set = .{
                .key = key,
                .display_identity = "touch saved.txt",
                .decision = decision,
                .expected_generation = null,
            } });
            return applied.takeApplied() orelse error.TestExpectedAppliedState;
        }
    };

    // An allow saved for the clean profile approves only that run. The user
    // profile loads startup files that can change what the command does, and
    // a reload reads them again, so neither is the action the person allowed.
    {
        var state = try saved.state(alloc, try permissionStateKeyForCall(input, arena, clean_call), .allow);
        defer state.deinit(alloc);
        input.session_permission_state = &state;
        for ([_]Case{
            .{ .call = clean_call, .prompts = false },
            .{ .call = user_call, .prompts = true },
            .{ .call = reload_call, .prompts = true },
        }) |case| {
            const before = recording.calls;
            _ = try requestPermissionOutcome(input, arena, case.call, .ask, &.{});
            try std.testing.expectEqual(case.prompts, recording.calls != before);
        }
    }

    // A rule saved before keys named the profile is keyed by the command text
    // alone. Its allow no longer approves a profiled run, which asks again;
    // its deny still refuses one.
    var legacy_context = user_context;
    legacy_context.environment = .legacy;
    const legacy_key = try commandStateKeyForContext(arena, legacy_context);
    {
        var state = try saved.state(alloc, legacy_key, .allow);
        defer state.deinit(alloc);
        input.session_permission_state = &state;
        const before = recording.calls;
        _ = try requestPermissionOutcome(input, arena, user_call, .ask, &.{});
        try std.testing.expect(recording.calls != before);
    }
    {
        var state = try saved.state(alloc, legacy_key, .deny);
        defer state.deinit(alloc);
        input.session_permission_state = &state;
        const before = recording.calls;
        const denied = try requestPermissionOutcome(input, arena, user_call, .ask, &.{});
        try std.testing.expectEqual(ToolPermissionDecision.policy_denied, denied.decision);
        try std.testing.expectEqual(before, recording.calls);
    }
}

test "the keys a saved deny refuses a run under name the plain run's deny for a monitor, and never the allow's own key alone" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    const shell_call: ToolCall = .{ .id = "run", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"gh pr checks 1\",\"profile\":\"user\"}" };
    const monitor_call: ToolCall = .{ .id = "watch", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"command\":\"gh pr checks 1\",\"profile\":\"user\"}" };
    const shell = preparePermissionStateAction(input, arena, shell_call) catch |err| switch (err) {
        error.MissingLoginShell, error.UnsupportedShell => return error.SkipZigTest,
        else => return err,
    };
    const monitor = try preparePermissionStateAction(input, arena, monitor_call);

    const contains = struct {
        fn key(keys: []const session_permission_state.RuleKey, wanted: session_permission_state.RuleKey) bool {
            for (keys) |candidate| if (candidate.eql(wanted)) return true;
            return false;
        }
    }.key;
    // A run's own deny keys: its exact key, and the key a remembered deny saves under.
    try std.testing.expect(contains(shell.deny_keys, shell.keyFor(.allow)));
    try std.testing.expect(contains(shell.deny_keys, shell.keyFor(.deny)));
    // A monitor is refused by a deny remembered on its plain run, so an allow for it would never apply.
    try std.testing.expect(contains(monitor.deny_keys, shell.keyFor(.deny)));
    try std.testing.expect(contains(monitor.deny_keys, monitor.keyFor(.allow)));
    try std.testing.expect(!contains(shell.deny_keys, monitor.keyFor(.allow)));
}

test "a remembered command deny refuses the command in every shell profile" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    var recording = RecordingPrompter{};
    input.permission_prompter = recording.prompter();
    const user_call = ToolCall{
        .id = "deny-user",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch denied.txt\",\"profile\":\"user\"}",
    };
    const clean_call = ToolCall{
        .id = "deny-clean",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch denied.txt\",\"profile\":\"clean\"}",
    };
    const default_call = ToolCall{
        .id = "deny-default",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch denied.txt\"}",
    };
    _ = runCommandContext(input, arena, user_call) catch |err| switch (err) {
        error.MissingLoginShell, error.UnsupportedShell => return error.SkipZigTest,
        else => return err,
    };

    // `/permissions remember deny shell ...` saves the key this action prepares for a deny.
    const prepared = try preparePermissionStateAction(input, arena, user_call);
    var empty: session_permission_state.State = .{};
    defer empty.deinit(alloc);
    var applied = try session_permission_state.apply(alloc, empty, .{ .set = .{
        .key = prepared.keyFor(.deny),
        .display_identity = prepared.display_identity,
        .decision = .deny,
        .expected_generation = null,
    } });
    var state = applied.takeApplied() orelse return error.TestExpectedAppliedState;
    defer state.deinit(alloc);
    input.session_permission_state = &state;

    // A deny wins in every profile, so the same command with another profile is refused too.
    for ([_]ToolCall{ user_call, clean_call, default_call }) |call| {
        const outcome = try requestPermissionOutcome(input, arena, call, .ask, &.{});
        std.testing.expectEqual(ToolPermissionDecision.policy_denied, outcome.decision) catch |err| {
            std.debug.print("call {s}\n", .{call.id});
            return err;
        };
    }
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
}

test "a remembered command deny refuses the command run in a terminal too, in any shell, and a terminal deny refuses a normal run" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    var recording = RecordingPrompter{};
    input.permission_prompter = recording.prompter();
    const call = struct {
        fn of(id: []const u8, arguments_json: []const u8) ToolCall {
            return .{ .id = id, .name = "shell", .arguments_json = arguments_json };
        }
    }.of;
    const captured_user = call("captured-user", "{\"action\":\"run\",\"command\":\"touch denied.txt\",\"profile\":\"user\"}");
    const captured_clean = call("captured-clean", "{\"action\":\"run\",\"command\":\"touch denied.txt\",\"profile\":\"clean\"}");
    const tty_default = call("tty-default", "{\"action\":\"run\",\"command\":\"touch denied.txt\",\"tty\":true}");
    const tty_clean = call("tty-clean", "{\"action\":\"run\",\"command\":\"touch denied.txt\",\"tty\":true,\"profile\":\"clean\"}");
    const tty_bash = call("tty-bash", "{\"action\":\"run\",\"command\":\"touch denied.txt\",\"tty\":true,\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/bash\"}}");
    const tty_zsh = call("tty-zsh", "{\"action\":\"run\",\"command\":\"touch denied.txt\",\"tty\":true,\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/zsh\"}}");
    for ([_]ToolCall{ captured_user, tty_bash, tty_zsh }) |probe| {
        _ = runCommandContext(input, arena, probe) catch |err| switch (err) {
            error.MissingLoginShell, error.UnsupportedShell => return error.SkipZigTest,
            else => return err,
        };
    }
    const saved = struct {
        fn state(state_alloc: Allocator, key: session_permission_state.RuleKey, decision: session_permission_state.Decision) !session_permission_state.State {
            var empty: session_permission_state.State = .{};
            defer empty.deinit(state_alloc);
            var applied = try session_permission_state.apply(state_alloc, empty, .{ .set = .{
                .key = key,
                .display_identity = "touch denied.txt",
                .decision = decision,
                .expected_generation = null,
            } });
            return applied.takeApplied() orelse error.TestExpectedAppliedState;
        }
    };

    // A deny remembered for a normal run and one remembered for a terminal run save under one key.
    const captured_deny = (try preparePermissionStateAction(input, arena, captured_user)).keyFor(.deny);
    const tty_deny = (try preparePermissionStateAction(input, arena, tty_bash)).keyFor(.deny);
    try std.testing.expectEqualStrings(captured_deny.canonical, tty_deny.canonical);
    try std.testing.expectEqualSlices(u8, &captured_deny.digest, &tty_deny.digest);

    // A deny remembered for a normal run, and one remembered for a terminal run in one shell, each refuse the
    // command in both modes and in every shell, with no prompt.
    for ([_]ToolCall{ captured_user, tty_bash }) |remembered| {
        const prepared = try preparePermissionStateAction(input, arena, remembered);
        var state = try saved.state(alloc, prepared.keyFor(.deny), .deny);
        defer state.deinit(alloc);
        input.session_permission_state = &state;
        for ([_]ToolCall{ captured_user, captured_clean, tty_default, tty_clean, tty_bash, tty_zsh }) |attempt| {
            const outcome = try requestPermissionOutcome(input, arena, attempt, .ask, &.{});
            std.testing.expectEqual(ToolPermissionDecision.policy_denied, outcome.decision) catch |err| {
                std.debug.print("remembered {s} attempt {s}\n", .{ remembered.id, attempt.id });
                return err;
            };
        }
    }
    try std.testing.expectEqual(@as(usize, 0), recording.calls);

    // An allow stays bound to the mode and shell it was given for.
    {
        const prepared = try preparePermissionStateAction(input, arena, tty_bash);
        var state = try saved.state(alloc, prepared.keyFor(.allow), .allow);
        defer state.deinit(alloc);
        input.session_permission_state = &state;
        const exact = try requestPermissionOutcome(input, arena, tty_bash, .ask, &.{});
        try std.testing.expectEqual(ToolPermissionDecision.once, exact.decision);
        try std.testing.expectEqual(@as(usize, 0), recording.calls);
        for ([_]ToolCall{ tty_zsh, captured_user }) |attempt| {
            const before = recording.calls;
            _ = try requestPermissionOutcome(input, arena, attempt, .ask, &.{});
            std.testing.expect(recording.calls != before) catch |err| {
                std.debug.print("allow approved {s}\n", .{attempt.id});
                return err;
            };
        }
    }
}

test "hook allow approves a shell call once with no prompt" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    var recording = RecordingPrompter{};
    input.permission_prompter = recording.prompter();
    input.permission_review_turn.?.hook_permission = .allow;
    const call = ToolCall{
        .id = "hook-allow",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch hooked.txt\"}",
    };

    const outcome = try requestPermissionOutcome(input, arena_state.allocator(), call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.hook,
        outcome.execution_authority.?.run_command.shell_allowed.source,
    );
}

test "hook allow never overrides a configured deny rule" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    var recording = RecordingPrompter{};
    input.permission_prompter = recording.prompter();
    input.permission_review_turn.?.hook_permission = .allow;
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("bash"),
        .pattern = @constCast("touch *"),
        .action = .deny,
    }};
    input.permission_rules = .{ .rules = &rules };
    const call = ToolCall{
        .id = "hook-allow-denied",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch hooked.txt\"}",
    };

    const outcome = try requestPermissionOutcome(input, arena_state.allocator(), call, .ask, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, outcome.decision);
    try std.testing.expect(outcome.execution_authority == null);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
}

test "hook allow still prompts for a configured ask rule" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    var recording = RecordingPrompter{};
    input.permission_prompter = recording.prompter();
    input.permission_review_turn.?.hook_permission = .allow;
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("bash"),
        .pattern = @constCast("touch *"),
        .action = .ask,
    }};
    input.permission_rules = .{ .rules = &rules };
    const call = ToolCall{
        .id = "hook-allow-ask",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch hooked.txt\"}",
    };

    const outcome = try requestPermissionOutcome(input, arena_state.allocator(), call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.interactive_once,
        outcome.execution_authority.?.run_command.shell_allowed.source,
    );
}

test "hook allow keeps a configured allow rule's label" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    var recording = RecordingPrompter{};
    input.permission_prompter = recording.prompter();
    input.permission_review_turn.?.hook_permission = .allow;
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("bash"),
        .pattern = @constCast("touch *"),
        .action = .allow,
    }};
    input.permission_rules = .{ .rules = &rules };
    const call = ToolCall{
        .id = "hook-allow-configured",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch hooked.txt\"}",
    };

    const outcome = try requestPermissionOutcome(input, arena_state.allocator(), call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.configured_rule,
        outcome.execution_authority.?.run_command.shell_allowed.source,
    );
}

test "hook allow skips the automatic reviewer in auto mode" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    var recording = RecordingPrompter{};
    input.permission_prompter = recording.prompter();
    input.permission_review_turn.?.hook_permission = .allow;
    const call = ToolCall{
        .id = "hook-allow-auto",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch hooked.txt\"}",
    };

    const outcome = try requestPermissionOutcome(input, arena_state.allocator(), call, .auto, &.{});
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.hook,
        outcome.execution_authority.?.run_command.shell_allowed.source,
    );
}

test "hook ask prompts in full access" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    var recording = RecordingPrompter{};
    input.permission_prompter = recording.prompter();
    input.permission_review_turn.?.hook_permission = .ask;
    const call = ToolCall{
        .id = "hook-ask-yolo",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch hooked.txt\"}",
    };

    const outcome = try requestPermissionOutcome(input, arena_state.allocator(), call, .yolo, &.{});
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.interactive_once,
        outcome.execution_authority.?.run_command.shell_allowed.source,
    );
}

test "hook ask prompts over a saved-session allow" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    var recording = RecordingPrompter{};
    input.permission_prompter = recording.prompter();
    const call = ToolCall{
        .id = "hook-ask-session",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch hooked.txt\"}",
    };
    const key = try permissionStateKeyForCall(input, arena, call);
    var empty: session_permission_state.State = .{};
    defer empty.deinit(alloc);
    var applied = try session_permission_state.apply(alloc, empty, .{ .set = .{
        .key = key,
        .display_identity = "touch hooked.txt",
        .decision = .allow,
        .expected_generation = null,
    } });
    var state = applied.takeApplied() orelse return error.TestExpectedAppliedState;
    defer state.deinit(alloc);
    input.session_permission_state = &state;

    // Without a hook, the saved allow approves with no prompt.
    const saved = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.session_state,
        saved.execution_authority.?.run_command.shell_allowed.source,
    );

    // A hook that asks still prompts despite the saved allow.
    input.permission_review_turn.?.hook_permission = .ask;
    const asked = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.interactive_once,
        asked.execution_authority.?.run_command.shell_allowed.source,
    );
}

test "hook ask without a prompter ends like a configured ask" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    const call = ToolCall{
        .id = "hook-ask-headless",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch hooked.txt\"}",
    };

    input.permission_review_turn.?.hook_permission = .ask;
    const hooked = try requestPermissionOutcome(input, arena_state.allocator(), call, .ask, &.{});

    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("bash"),
        .pattern = @constCast("touch *"),
        .action = .ask,
    }};
    input.permission_rules = .{ .rules = &rules };
    input.permission_review_turn.?.hook_permission = .none;
    const configured = try requestPermissionOutcome(input, arena_state.allocator(), call, .ask, &.{});

    try std.testing.expectEqual(ToolPermissionDecision.permission_required, hooked.decision);
    try std.testing.expectEqual(configured.decision, hooked.decision);
    try std.testing.expectEqual(configured.denial_reason, hooked.denial_reason);
    try std.testing.expectEqual(configured.requirement, hooked.requirement);
}

test "a session approval merged into a turn's list lets its command run with no prompt, and another command, a deny rule, and another root still win" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    var recording = RecordingPrompter{};
    input.permission_prompter = recording.prompter();
    const call = ToolCall{
        .id = "merged-grant",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch granted.txt\"}",
    };
    const other = ToolCall{
        .id = "merged-other",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch other.txt\"}",
    };
    const target = try permissionTargetForCall(input, arena, call);
    // What a subagent's answer adds to the instance's list, as it reaches the
    // list a turn of main checks against.
    const grants = try permissions.suggestedSessionGrants(arena, input.workspace_root, "run_command", target, .command_cwd, shell_snapshot.processOwner().approvalEpoch());

    // Without it the command asks.
    _ = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    // With it the same command runs with no prompt, and another one asks.
    const allowed = try requestPermissionOutcome(input, arena, call, .ask, grants);
    try std.testing.expect(!allowed.decision.isDenied());
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    _ = try requestPermissionOutcome(input, arena, other, .ask, grants);
    try std.testing.expectEqual(@as(usize, 2), recording.calls);

    // In `auto` mode the approval skips the automatic safety check too. The
    // classifier here cannot run, so without the approval the command is not
    // allowed silently, and with it the command is allowed and nothing asks.
    const before_auto = recording.calls;
    const auto_without = try requestPermissionOutcome(input, arena, call, .auto, &.{});
    try std.testing.expect(auto_without.decision.isDenied() or recording.calls > before_auto);
    const before_auto_granted = recording.calls;
    const auto_with = try requestPermissionOutcome(input, arena, call, .auto, grants);
    try std.testing.expect(!auto_with.decision.isDenied());
    try std.testing.expectEqual(before_auto_granted, recording.calls);

    // The approval of a file change covers the tree it was given in, and no
    // other root.
    const tree = try permissions.suggestedSessionGrants(arena, "/tmp/workspace", "write_file", "/tmp/workspace/app/page.tsx", .path_create_parent, shell_snapshot.processOwner().approvalEpoch());
    try std.testing.expect(permissions.sessionGrantAllowed(tree, "write_file", "/tmp/workspace/other/file.txt"));
    try std.testing.expect(!permissions.sessionGrantAllowed(tree, "write_file", "/tmp/elsewhere/file.txt"));

    // A rule that denies the command wins over the approval, with no prompt.
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("bash"),
        .pattern = @constCast("touch *"),
        .action = .deny,
    }};
    input.permission_rules = .{ .rules = &rules };
    const before_denied = recording.calls;
    const denied = try requestPermissionOutcome(input, arena, call, .ask, grants);
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, denied.decision);
    try std.testing.expectEqual(before_denied, recording.calls);
}

test "prepared session deny blocks local file mutation without setup effects" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    const call = ToolCall{
        .id = "prepared-file-session-deny",
        .name = "write_file",
        .arguments_json = "{\"path\":\"blocked.txt\",\"content\":\"blocked\"}",
    };
    const identity = try preparePermissionStateAction(input, arena, call);
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.openFile(io_mod.getIo(), "workspace/blocked.txt", .{}),
    );
    var empty: session_permission_state.State = .{};
    defer empty.deinit(alloc);
    var applied = try session_permission_state.apply(alloc, empty, .{ .set = .{
        .key = identity.key,
        .display_identity = identity.display_identity,
        .decision = .deny,
        .expected_generation = null,
    } });
    var state = applied.takeApplied() orelse return error.TestExpectedAppliedState;
    defer state.deinit(alloc);
    input.session_permission_state = &state;

    const denied = try requestPermissionOutcome(input, arena, call, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, denied.decision);
    try std.testing.expect(denied.execution_authority == null);
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.openFile(io_mod.getIo(), "workspace/blocked.txt", .{}),
    );
}

fn checkDeniedWriteAllocationFailures(alloc: Allocator, input: Input, call: ToolCall, mode: PermissionMode) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const outcome = try requestPermissionOutcome(input, arena_state.allocator(), call, mode, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, outcome.decision);
    try std.testing.expect(outcome.execution_authority == null);
}

test "admission returns out of memory for a write a saved session rule denies and never approves it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/existing.txt", .data = "before" });
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.workspace_root = workspace;
    const calls = [_]ToolCall{
        .{
            .id = "prepared-edit-session-deny-oom",
            .name = "edit_file",
            .arguments_json = "{\"path\":\"existing.txt\",\"old_string\":\"before\",\"new_string\":\"after\"}",
        },
        .{
            .id = "prepared-file-session-deny-oom",
            .name = "write_file",
            .arguments_json = "{\"path\":\"blocked.txt\",\"content\":\"blocked\"}",
        },
    };
    for (calls) |call| {
        errdefer std.debug.print("the saved deny of {s} did not hold under out of memory\n", .{call.name});
        const identity = try preparePermissionStateAction(input, arena, call);
        var empty: session_permission_state.State = .{};
        defer empty.deinit(alloc);
        var applied = try session_permission_state.apply(alloc, empty, .{ .set = .{
            .key = identity.key,
            .display_identity = identity.display_identity,
            .decision = .deny,
            .expected_generation = null,
        } });
        var state = applied.takeApplied() orelse return error.TestExpectedAppliedState;
        defer state.deinit(alloc);
        input.session_permission_state = &state;

        // A new file is reversible, so in auto mode it runs without review: a key
        // lost to out of memory would skip the saved deny and approve the write.
        for ([_]PermissionMode{ .ask, .auto, .yolo }) |mode| {
            try std.testing.checkAllAllocationFailures(
                testing_allocator.no_resize,
                checkDeniedWriteAllocationFailures,
                .{ input, call, mode },
            );
            try expectEveryAllocationFailureReturned(input, call, mode);
        }
    }
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.openFile(io_mod.getIo(), "workspace/blocked.txt", .{}),
    );
    const kept = try tmp.dir.readFileAlloc(io_mod.getIo(), "workspace/existing.txt", alloc, .limited(64));
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("before", kept);
}

test "js host workspace sandbox default is lowest priority and prompt disables it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.host_sandbox_default = .allow_sandboxed;
    const call = ToolCall{
        .id = "browser-command",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch created.txt\"}",
    };

    const allowed = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, allowed.decision);
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.js_host,
        allowed.execution_authority.?.run_command.shell_allowed.source,
    );

    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("bash"),
        .pattern = @constCast("touch *"),
        .action = .deny,
    }};
    input.permission_rules = .{ .rules = &rules };
    const denied = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, denied.decision);
    try std.testing.expect(denied.execution_authority == null);

    rules[0].action = .ask;
    const asked = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, asked.decision);
    try std.testing.expect(asked.execution_authority == null);

    rules[0].action = .allow;
    const explicitly_allowed = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, explicitly_allowed.decision);
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.configured_rule,
        explicitly_allowed.execution_authority.?.run_command.shell_allowed.source,
    );

    input.permission_rules = .{};
    input.host_sandbox_default = .prompt;
    const prompted = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.deny, prompted.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_unavailable, prompted.denial_reason.?);
    try std.testing.expect(prompted.execution_authority == null);
}

test "built-in structured review sends exact arguments without redundant schema" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.permission_review_turn = testReviewTurn();

    const arguments = "{\"action\":\"start\",\"command\":\"printf ready\",\"backend\":\"native\"}";
    const outcome = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "terminal-start-review",
            .name = "shell",
            .arguments_json = arguments,
        },
        .auto,
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqualStrings(arguments, fake.exact_arguments_json.?);
    try std.testing.expect(fake.schema_json == null);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
}

test "selected dynamic MCP review receives exact arguments and advertised schema" {
    const Mcp = struct {
        fn hasTool(_: *anyopaque, name: []const u8, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) tool_mcp_runtime.LookupError!tool_mcp_runtime.ToolAvailability {
            return if (std.mem.eql(u8, name, "mcp_example_write")) .available else .absent;
        }
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var marker: u8 = 0;
    var fake = FakeAutoClassifier{};
    const advertised = [_][]const u8{"mcp_example_write"};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.advertised_dynamic_tool_names = &advertised;
    input.mcp_review_schema_json = "{\"name\":\"mcp_example_write\",\"inputSchema\":{\"type\":\"object\"}}";
    input.mcp_runtime = .{
        .context = @ptrCast(&marker),
        .has_tool = Mcp.hasTool,
    };

    const arguments = "{\"path\":\"outside.txt\",\"value\":\"exact\"}";
    const outcome = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "mcp-review",
            .name = "mcp_example_write",
            .arguments_json = arguments,
        },
        .auto,
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqualStrings(arguments, fake.exact_arguments_json.?);
    try std.testing.expect(
        std.mem.find(u8, fake.schema_json.?, "mcp_example_write") != null,
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    try std.testing.expect(outcome.execution_authority != null);
}

test "external prepared file review carries frozen path and diff authority" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");

    const workspace = try io_mod.dirRealpathAlloc(
        alloc,
        tmp.dir,
        "workspace",
    );
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(
        alloc,
        tmp.dir,
        "external",
    );
    defer alloc.free(external);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.workspace_root = workspace;
    const target_path = try std.Io.Dir.path.join(
        arena,
        &.{ external, "desktop-test.txt" },
    );
    {
        var existing = try tmp.dir.createFile(
            io_mod.getIo(),
            "external/desktop-test.txt",
            .{ .truncate = true },
        );
        defer existing.close(io_mod.getIo());
        try existing.writeStreamingAll(io_mod.getIo(), "before\n");
    }
    const arguments_json = try arena.print(
        "{{\"path\":\"{s}\",\"content\":\"hello\\n\"}}",
        .{target_path},
    );
    var review_turn = testReviewTurn();
    review_turn.trusted_root_context = "Write the requested external file.";
    input.permission_review_turn = review_turn;
    const outcome = try requestPermissionOutcome(
        input,
        arena,
        .{
            .id = "write",
            .name = "write_file",
            .arguments_json = arguments_json,
        },
        .auto,
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(
        std.meta.Tag(permission_auto_classifier.Action).file_mutation,
        fake.action_tag.?,
    );
    try std.testing.expectEqualStrings(
        target_path,
        fake.file_display_path.?,
    );
    try std.testing.expectEqual(@as(usize, 1), fake.file_additions);
    try std.testing.expectEqual(@as(usize, 1), fake.file_deletions);
    try std.testing.expect(fake.file_review_rows > 0);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    const authority = outcome.execution_authority orelse
        return error.TestExpectedEqual;
    const authorization = switch (authority) {
        .file_mutation => |value| value,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expect(authorization.prepared != null);
    try std.testing.expectEqualStrings(
        target_path,
        authorization.input.path(),
    );
}

test "automatic workspace write uses reversible admission without reviewer" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    var editable = try tmp.dir.createFile(
        io_mod.getIo(),
        "workspace/editable.txt",
        .{ .truncate = true },
    );
    defer editable.close(io_mod.getIo());
    try editable.writeStreamingAll(io_mod.getIo(), "before\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.workspace_root = workspace;
    const target_path = try std.Io.Dir.path.join(arena, &.{ workspace, "note.txt" });
    const arguments_json = try arena.print(
        "{{\"path\":\"{s}\",\"content\":\"hello\\n\"}}",
        .{target_path},
    );

    const outcome = try requestPermissionOutcome(
        input,
        arena,
        .{
            .id = "workspace-write",
            .name = "write_file",
            .arguments_json = arguments_json,
        },
        .auto,
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    const authority = outcome.execution_authority orelse
        return error.TestExpectedEqual;
    const authorization = switch (authority) {
        .file_mutation => |value| value,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expect(authorization.prepared != null);
    try std.testing.expectEqualStrings(target_path, authorization.input.path());

    const edit_target = try std.Io.Dir.path.join(arena, &.{ workspace, "editable.txt" });
    const edit_arguments = try arena.print(
        "{{\"path\":\"{s}\",\"old_string\":\"before\",\"new_string\":\"after\"}}",
        .{edit_target},
    );
    const edit_outcome = try requestPermissionOutcome(
        input,
        arena,
        .{
            .id = "workspace-edit",
            .name = "edit_file",
            .arguments_json = edit_arguments,
        },
        .auto,
        &.{},
    );
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, edit_outcome.decision);
    try std.testing.expect(edit_outcome.execution_authority.? == .file_mutation);
}

test "hook ask prompts for a file change a configured allow rule approves" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    var editable = try tmp.dir.createFile(
        io_mod.getIo(),
        "workspace/editable.txt",
        .{ .truncate = true },
    );
    defer editable.close(io_mod.getIo());
    try editable.writeStreamingAll(io_mod.getIo(), "before\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    input.permission_prompter = recording.prompter();
    input.permission_review_turn.?.hook_permission = .ask;
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("edit"),
        .pattern = @constCast("**"),
        .action = .allow,
    }};
    input.permission_rules = .{ .rules = &rules };
    const edit_target = try std.Io.Dir.path.join(arena, &.{ workspace, "editable.txt" });
    const arguments_json = try arena.print(
        "{{\"path\":\"{s}\",\"old_string\":\"before\",\"new_string\":\"after\"}}",
        .{edit_target},
    );

    const outcome = try requestPermissionOutcome(
        input,
        arena,
        .{ .id = "hook-ask-allowed-edit", .name = "edit_file", .arguments_json = arguments_json },
        .ask,
        &.{},
    );
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    try std.testing.expect(recording.last_grant_offer != null);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    const authority = outcome.execution_authority orelse return error.TestExpectedEqual;
    const authorization = switch (authority) {
        .file_mutation => |value| value,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expect(authorization.prepared != null);
}

test "hook ask prompts for a file change in full access" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    var editable = try tmp.dir.createFile(
        io_mod.getIo(),
        "workspace/editable.txt",
        .{ .truncate = true },
    );
    defer editable.close(io_mod.getIo());
    try editable.writeStreamingAll(io_mod.getIo(), "before\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    input.permission_prompter = recording.prompter();
    input.permission_review_turn.?.hook_permission = .ask;
    const edit_target = try std.Io.Dir.path.join(arena, &.{ workspace, "editable.txt" });
    const arguments_json = try arena.print(
        "{{\"path\":\"{s}\",\"old_string\":\"before\",\"new_string\":\"after\"}}",
        .{edit_target},
    );

    const outcome = try requestPermissionOutcome(
        input,
        arena,
        .{ .id = "hook-ask-yolo-edit", .name = "edit_file", .arguments_json = arguments_json },
        .yolo,
        &.{},
    );
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    try std.testing.expect(recording.last_grant_offer != null);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    const authority = outcome.execution_authority orelse return error.TestExpectedEqual;
    const authorization = switch (authority) {
        .file_mutation => |value| value,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expect(authorization.prepared != null);
}

test "hook ask never overrides a configured deny for a file change" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    var editable = try tmp.dir.createFile(
        io_mod.getIo(),
        "workspace/editable.txt",
        .{ .truncate = true },
    );
    defer editable.close(io_mod.getIo());
    try editable.writeStreamingAll(io_mod.getIo(), "before\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    input.permission_prompter = recording.prompter();
    input.permission_review_turn.?.hook_permission = .ask;
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("edit"),
        .pattern = @constCast("**"),
        .action = .deny,
    }};
    input.permission_rules = .{ .rules = &rules };
    const edit_target = try std.Io.Dir.path.join(arena, &.{ workspace, "editable.txt" });
    const arguments_json = try arena.print(
        "{{\"path\":\"{s}\",\"old_string\":\"before\",\"new_string\":\"after\"}}",
        .{edit_target},
    );

    const outcome = try requestPermissionOutcome(
        input,
        arena,
        .{ .id = "hook-ask-denied-edit", .name = "edit_file", .arguments_json = arguments_json },
        .ask,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, outcome.decision);
    try std.testing.expect(outcome.execution_authority == null);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
}

test "hook ask skips auto review for a file change" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    var editable = try tmp.dir.createFile(
        io_mod.getIo(),
        "workspace/editable.txt",
        .{ .truncate = true },
    );
    defer editable.close(io_mod.getIo());
    try editable.writeStreamingAll(io_mod.getIo(), "before\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.workspace_root = workspace;
    input.permission_prompter = recording.prompter();
    input.permission_review_turn.?.hook_permission = .ask;
    const edit_target = try std.Io.Dir.path.join(arena, &.{ workspace, "editable.txt" });
    const arguments_json = try arena.print(
        "{{\"path\":\"{s}\",\"old_string\":\"before\",\"new_string\":\"after\"}}",
        .{edit_target},
    );

    const outcome = try requestPermissionOutcome(
        input,
        arena,
        .{ .id = "hook-ask-auto-edit", .name = "edit_file", .arguments_json = arguments_json },
        .auto,
        &.{},
    );
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    try std.testing.expect(recording.last_grant_offer != null);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    const authority = outcome.execution_authority orelse return error.TestExpectedEqual;
    const authorization = switch (authority) {
        .file_mutation => |value| value,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expect(authorization.prepared != null);
}

test "hook ask prompts over a saved-session allow for a file change" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    input.permission_prompter = recording.prompter();
    const target_path = try std.Io.Dir.path.join(arena, &.{ workspace, "note.txt" });
    const arguments_json = try arena.print(
        "{{\"path\":\"{s}\",\"content\":\"hello\\n\"}}",
        .{target_path},
    );
    const call = ToolCall{
        .id = "hook-ask-session-write",
        .name = "write_file",
        .arguments_json = arguments_json,
    };

    const identity = try preparePermissionStateAction(input, arena, call);
    var empty: session_permission_state.State = .{};
    defer empty.deinit(alloc);
    var applied = try session_permission_state.apply(alloc, empty, .{ .set = .{
        .key = identity.key,
        .display_identity = identity.display_identity,
        .decision = .allow,
        .expected_generation = null,
    } });
    var state = applied.takeApplied() orelse return error.TestExpectedAppliedState;
    defer state.deinit(alloc);
    input.session_permission_state = &state;

    // Control: with no hook, the saved allow approves the write without a prompt.
    const saved = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, saved.decision);

    // With a hook that asks, the saved allow no longer decides the write.
    input.permission_review_turn.?.hook_permission = .ask;
    const asked = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    try std.testing.expect(recording.last_grant_offer != null);
    try std.testing.expectEqual(ToolPermissionDecision.once, asked.decision);
    const authority = asked.execution_authority orelse return error.TestExpectedEqual;
    const authorization = switch (authority) {
        .file_mutation => |value| value,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expect(authorization.prepared != null);
}

test "a prepared file change follows the saved session rules a root reads through its provider" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    input.permission_prompter = recording.prompter();
    const target_path = try std.Io.Dir.path.join(arena, &.{ workspace, "note.txt" });
    const arguments_json = try arena.print(
        "{{\"path\":\"{s}\",\"content\":\"hello\\n\"}}",
        .{target_path},
    );
    const call = ToolCall{
        .id = "root-prepared-session-write",
        .name = "write_file",
        .arguments_json = arguments_json,
    };
    const identity = try preparePermissionStateAction(input, arena, call);

    // A root's tool context passes the session's saved rules as a provider
    // that admission reads when it decides, not as a loaded state
    // (`tool_runtime.Context.admissionInput`).
    const Saved = struct {
        fn snapshot(raw: *anyopaque, snapshot_alloc: Allocator) anyerror!session_permission_state.State {
            const saved: *const session_permission_state.State = @ptrCast(@alignCast(raw));
            return session_permission_state.dupe(snapshot_alloc, saved.*);
        }
    };
    for ([_]session_permission_state.Decision{ .deny, .allow }) |decision| {
        var empty: session_permission_state.State = .{};
        defer empty.deinit(alloc);
        var applied = try session_permission_state.apply(alloc, empty, .{ .set = .{
            .key = identity.key,
            .display_identity = identity.display_identity,
            .decision = decision,
            .expected_generation = null,
        } });
        var state = applied.takeApplied() orelse return error.TestExpectedAppliedState;
        defer state.deinit(alloc);
        var root_input = input;
        root_input.session_permission_state = null;
        root_input.session_permission_state_provider = .{ .context = &state, .snapshot_fn = Saved.snapshot };

        var prepared = switch (try prepareFileMutationCall(arena, call, .{
            .tool_registry = root_input.tool_registry,
            .workspace_root = workspace,
        })) {
            .prepared => |value| value,
            .tool_failure, .not_file_mutation => return error.TestExpectedPreparedFileMutation,
        };
        const prompts_before = recording.calls;
        const outcome = try requestPreparedFileMutationPermissionOutcome(root_input, arena, call, &prepared, .ask, &.{});
        // The saved rule decides the exact change, with no prompt, as it
        // does for a subagent's prepared change and for an unprepared one.
        try std.testing.expectEqual(prompts_before, recording.calls);
        try std.testing.expectEqual(
            if (decision == .deny) ToolPermissionDecision.policy_denied else ToolPermissionDecision.once,
            outcome.decision,
        );
    }
}

test "a prepared file change with no saved rule for it decides as with no saved rules, and a provider that fails refuses" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    input.permission_prompter = recording.prompter();
    const write = struct {
        fn call(call_arena: Allocator, root: []const u8, name: []const u8) !ToolCall {
            const target_path = try std.Io.Dir.path.join(call_arena, &.{ root, name });
            return .{
                .id = "root-prepared-write",
                .name = "write_file",
                .arguments_json = try call_arena.print("{{\"path\":\"{s}\",\"content\":\"hello\\n\"}}", .{target_path}),
            };
        }
    }.call;
    const call = try write(arena, workspace, "note.txt");
    const other = try preparePermissionStateAction(input, arena, try write(arena, workspace, "other.txt"));

    const Saved = struct {
        fn snapshot(raw: *anyopaque, snapshot_alloc: Allocator) anyerror!session_permission_state.State {
            const saved: *const session_permission_state.State = @ptrCast(@alignCast(raw));
            return session_permission_state.dupe(snapshot_alloc, saved.*);
        }
        fn unavailable(_: *anyopaque, _: Allocator) anyerror!session_permission_state.State {
            return error.TestSavedRulesUnavailable;
        }
    };
    var empty: session_permission_state.State = .{};
    defer empty.deinit(alloc);
    var applied = try session_permission_state.apply(alloc, empty, .{ .set = .{
        .key = other.key,
        .display_identity = other.display_identity,
        .decision = .deny,
        .expected_generation = null,
    } });
    var unrelated = applied.takeApplied() orelse return error.TestExpectedAppliedState;
    defer unrelated.deinit(alloc);

    const Provider = enum { none, empty, unrelated_rule, unavailable };
    const Seen = struct { decision: ToolPermissionDecision, prompts: usize };
    for ([_]PermissionMode{ .ask, .yolo }) |mode| {
        var baseline: ?Seen = null;
        for ([_]Provider{ .none, .empty, .unrelated_rule, .unavailable }) |provider| {
            var root_input = input;
            root_input.session_permission_state = null;
            root_input.session_permission_state_provider = switch (provider) {
                .none => null,
                .empty => .{ .context = &empty, .snapshot_fn = Saved.snapshot },
                .unrelated_rule => .{ .context = &unrelated, .snapshot_fn = Saved.snapshot },
                .unavailable => .{ .context = &empty, .snapshot_fn = Saved.unavailable },
            };
            var prepared = switch (try prepareFileMutationCall(arena, call, .{
                .tool_registry = root_input.tool_registry,
                .workspace_root = workspace,
            })) {
                .prepared => |value| value,
                .tool_failure, .not_file_mutation => return error.TestExpectedPreparedFileMutation,
            };
            const prompts_before = recording.calls;
            errdefer std.debug.print("mode {s} provider {s}\n", .{ @tagName(mode), @tagName(provider) });
            if (provider == .unavailable) {
                // Saved rules that cannot be read refuse the change before any prompt.
                try std.testing.expectError(
                    error.TestSavedRulesUnavailable,
                    requestPreparedFileMutationPermissionOutcome(root_input, arena, call, &prepared, mode, &.{}),
                );
                try std.testing.expectEqual(prompts_before, recording.calls);
                continue;
            }
            const outcome = try requestPreparedFileMutationPermissionOutcome(root_input, arena, call, &prepared, mode, &.{});
            const seen: Seen = .{ .decision = outcome.decision, .prompts = recording.calls - prompts_before };
            if (baseline) |expected| {
                try std.testing.expectEqual(expected.decision, seen.decision);
                try std.testing.expectEqual(expected.prompts, seen.prompts);
            } else baseline = seen;
        }
        // Ask mode asks once for the new file, and full access writes it with no prompt.
        try std.testing.expectEqual(ToolPermissionDecision.once, baseline.?.decision);
        try std.testing.expectEqual(@as(usize, if (mode == .ask) 1 else 0), baseline.?.prompts);
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io_mod.getIo(), "workspace/note.txt", .{}));
}

test "hook allow approves a file change with no prompt" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    var editable = try tmp.dir.createFile(
        io_mod.getIo(),
        "workspace/editable.txt",
        .{ .truncate = true },
    );
    defer editable.close(io_mod.getIo());
    try editable.writeStreamingAll(io_mod.getIo(), "before\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    input.permission_prompter = recording.prompter();
    input.permission_review_turn.?.hook_permission = .allow;
    const edit_target = try std.Io.Dir.path.join(arena, &.{ workspace, "editable.txt" });
    const arguments_json = try arena.print(
        "{{\"path\":\"{s}\",\"old_string\":\"before\",\"new_string\":\"after\"}}",
        .{edit_target},
    );

    const outcome = try requestPermissionOutcome(
        input,
        arena,
        .{ .id = "hook-allow-edit", .name = "edit_file", .arguments_json = arguments_json },
        .ask,
        &.{},
    );
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    const authority = outcome.execution_authority orelse return error.TestExpectedEqual;
    const authorization = switch (authority) {
        .file_mutation => |value| value,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expect(authorization.prepared != null);
}

test "hook allow still prompts for a file change a configured ask rule covers" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    var editable = try tmp.dir.createFile(
        io_mod.getIo(),
        "workspace/editable.txt",
        .{ .truncate = true },
    );
    defer editable.close(io_mod.getIo());
    try editable.writeStreamingAll(io_mod.getIo(), "before\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    input.permission_prompter = recording.prompter();
    input.permission_review_turn.?.hook_permission = .allow;
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("edit"),
        .pattern = @constCast("**"),
        .action = .ask,
    }};
    input.permission_rules = .{ .rules = &rules };
    const edit_target = try std.Io.Dir.path.join(arena, &.{ workspace, "editable.txt" });
    const arguments_json = try arena.print(
        "{{\"path\":\"{s}\",\"old_string\":\"before\",\"new_string\":\"after\"}}",
        .{edit_target},
    );

    const outcome = try requestPermissionOutcome(
        input,
        arena,
        .{ .id = "hook-allow-asked-edit", .name = "edit_file", .arguments_json = arguments_json },
        .ask,
        &.{},
    );
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
}

test "hook allow skips auto review for a file change" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/.git/hooks");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.workspace_root = workspace;
    input.permission_prompter = recording.prompter();
    input.permission_review_turn.?.hook_permission = .allow;
    // A write into .git/hooks is a sensitive target: without a hook it goes to the reviewer.
    const target_path = try std.Io.Dir.path.join(arena, &.{ workspace, ".git/hooks/pre-commit" });
    const arguments_json = try arena.print(
        "{{\"path\":\"{s}\",\"content\":\"test\\n\"}}",
        .{target_path},
    );

    const outcome = try requestPermissionOutcome(
        input,
        arena,
        .{ .id = "hook-allow-auto-write", .name = "write_file", .arguments_json = arguments_json },
        .auto,
        &.{},
    );
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    const authority = outcome.execution_authority orelse return error.TestExpectedEqual;
    const authorization = switch (authority) {
        .file_mutation => |value| value,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expect(authorization.prepared != null);
}

test "a new file at a sensitive target named in other case goes to the reviewer, as macOS opens it as the same file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "workspace/.git/hooks", "workspace/.GIT/hooks", "workspace/.SSH", "workspace/Library/LaunchAgents" }) |dir| {
        try tmp.dir.createDirPath(io_mod.getIo(), dir);
    }
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify),
    );
    input.workspace_root = workspace;
    for ([_][]const u8{
        ".git/hooks/pre-commit",
        ".GIT/hooks/pre-commit",
        ".GIT/HOOKS/post-merge",
        ".SSH/authorized_keys",
        ".ZSHRC",
        "Library/LaunchAgents/Agent.plist",
        // Letters a file system reads as the ASCII name: long s, Kelvin sign, sharp s, a ligature, an ignorable.
        ".z\u{17F}hrc",
        ".git/hoo\u{212A}s/pre-push",
        ".\u{DF}h/authorized_keys",
        ".ssh/con\u{FB01}g",
        ".ba\u{200C}shrc",
    }) |relative| {
        const target_path = try std.Io.Dir.path.join(arena, &.{ workspace, relative });
        var out: std.Io.Writer.Allocating = .init(arena);
        try out.writer.writeAll("{\"path\":");
        try std.json.Stringify.value(target_path, .{}, &out.writer);
        try out.writer.writeAll(",\"content\":\"test\\n\"}");
        const before = fake.calls;
        _ = try requestPermissionOutcome(input, arena, .{ .id = "sensitive-case", .name = "write_file", .arguments_json = out.written() }, .auto, &.{});
        std.testing.expectEqual(before + 1, fake.calls) catch |err| {
            std.debug.print("path {s}\n", .{relative});
            return err;
        };
    }
    // A plain new file in the workspace still needs no review, also with a non-ASCII name.
    for ([_][]const u8{ "notes.md", "Stra\u{DF}e.md", ".\u{FF53}\u{FF53}h/authorized_keys", ".z\u{FF53}hrc" }) |name| {
        const plain = try std.Io.Dir.path.join(arena, &.{ workspace, name });
        var plain_out: std.Io.Writer.Allocating = .init(arena);
        try plain_out.writer.writeAll("{\"path\":");
        try std.json.Stringify.value(plain, .{}, &plain_out.writer);
        try plain_out.writer.writeAll(",\"content\":\"test\\n\"}");
        const before_plain = fake.calls;
        _ = try requestPermissionOutcome(input, arena, .{ .id = "plain", .name = "write_file", .arguments_json = plain_out.written() }, .auto, &.{});
        std.testing.expectEqual(before_plain, fake.calls) catch |err| {
            std.debug.print("path {s}\n", .{name});
            return err;
        };
    }
}

test "in auto mode a change to a startup, git config, MCP config, agent guidance, or external new file goes to the reviewer, while plain workspace files do not" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "workspace/.git/modules/sub", "workspace/.git/worktrees/side", "workspace/mirror.git", "home/.fx", "home/.config" }) |dir| {
        try tmp.dir.createDirPath(io_mod.getIo(), dir);
    }
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify),
    );
    input.workspace_root = workspace;

    const Case = struct { root: []const u8, relative: []const u8, reviewed: bool };
    const cases = [_]Case{
        // Files a shell or git reads at its next start, new and outside the workspace.
        .{ .root = home, .relative = ".zshenv", .reviewed = true },
        .{ .root = home, .relative = ".zprofile", .reviewed = true },
        .{ .root = home, .relative = ".ZLOGIN", .reviewed = true },
        .{ .root = home, .relative = ".bash_login", .reviewed = true },
        .{ .root = home, .relative = ".gitconfig", .reviewed = true },
        .{ .root = home, .relative = ".config/git/config", .reviewed = true },
        .{ .root = home, .relative = ".config/fish/conf.d/env.fish", .reviewed = true },
        .{ .root = home, .relative = ".config/fish/functions/ls.fish", .reviewed = true },
        .{ .root = home, .relative = ".config/fish/completions/git.fish", .reviewed = true },
        .{ .root = home, .relative = ".config/fish/fish_variables", .reviewed = true },
        .{ .root = home, .relative = ".ssh/rc", .reviewed = true },
        // Files a login shell runs when it exits, including zsh after a command fx runs without the shell snapshot.
        .{ .root = home, .relative = ".zlogout", .reviewed = true },
        .{ .root = home, .relative = ".bash_logout", .reviewed = true },
        .{ .root = workspace, .relative = "dotfiles/zsh/.zlogout", .reviewed = true },
        // Git's own files for submodules, linked worktrees, and bare repositories.
        .{ .root = workspace, .relative = ".git/modules/sub/hooks/pre-commit", .reviewed = true },
        .{ .root = workspace, .relative = ".git/modules/sub/config", .reviewed = true },
        .{ .root = workspace, .relative = ".git/worktrees/side/config.worktree", .reviewed = true },
        .{ .root = workspace, .relative = "mirror.git/hooks/post-update", .reviewed = true },
        .{ .root = workspace, .relative = "mirror.git/config", .reviewed = true },
        .{ .root = workspace, .relative = "mirror.git/worktrees/side/config.worktree", .reviewed = true },
        .{ .root = workspace, .relative = "mirror.git/modules/sub/hooks/post-checkout", .reviewed = true },
        // The same places named with letters a file system reads as their ASCII names (`name_fold.zig`).
        .{ .root = home, .relative = ".z\u{17F}henv", .reviewed = true },
        .{ .root = home, .relative = ".zlog\u{200C}out", .reviewed = true },
        .{ .root = home, .relative = ".config/fi\u{17F}h/functions/ls.fish", .reviewed = true },
        .{ .root = workspace, .relative = ".mcp.j\u{17F}on", .reviewed = true },
        .{ .root = workspace, .relative = ".g\u{200C}it/modules/sub/hoo\u{212A}s/pre-commit", .reviewed = true },
        .{ .root = workspace, .relative = "mirror.gi\u{200C}t/hooks/post-update", .reviewed = true },
        .{ .root = workspace, .relative = "mirror.git/con\u{FB01}g", .reviewed = true },
        .{ .root = home, .relative = ".fx/AGENT\u{17F}.md", .reviewed = true },
        .{ .root = home, .relative = ".fx/\u{17F}kills/release/SKILL.md", .reviewed = true },
        .{ .root = home, .relative = ".f\u{200C}x/skills/release/SKILL.md", .reviewed = true },
        .{ .root = home, .relative = "\u{F029}fx/AGENTS.md", .reviewed = true },
        // Project MCP servers and agent profiles, which fx starts or follows in a later run.
        .{ .root = workspace, .relative = ".mcp.json", .reviewed = true },
        .{ .root = workspace, .relative = ".fx/mcp.json", .reviewed = true },
        .{ .root = workspace, .relative = ".fx/agents/helper/profile.json", .reviewed = true },
        // fx's own guidance for every session: the person's rules and skills.
        .{ .root = home, .relative = ".fx/AGENTS.md", .reviewed = true },
        .{ .root = home, .relative = ".fx/skills/release/SKILL.md", .reviewed = true },
        // New files outside the workspace go to review, while plain new files inside the workspace do not.
        .{ .root = home, .relative = "notes.txt", .reviewed = true },
        .{ .root = home, .relative = ".config/tool/settings.toml", .reviewed = true },
        .{ .root = workspace, .relative = "notes.txt", .reviewed = false },
        .{ .root = workspace, .relative = ".config/tool/settings.toml", .reviewed = false },
        .{ .root = workspace, .relative = "src/config", .reviewed = false },
        .{ .root = workspace, .relative = "functions/index.js", .reviewed = false },
        .{ .root = workspace, .relative = "clone.git/src/hooks/useThing.ts", .reviewed = false },
        .{ .root = workspace, .relative = "clone.git/src/config", .reviewed = false },
        .{ .root = workspace, .relative = "AGENTS.md", .reviewed = false },
        .{ .root = workspace, .relative = ".fx/skills/build/SKILL.md", .reviewed = false },
    };
    for (cases) |case| {
        const target_path = try std.Io.Dir.path.join(arena, &.{ case.root, case.relative });
        var out: std.Io.Writer.Allocating = .init(arena);
        try out.writer.writeAll("{\"path\":");
        try std.json.Stringify.value(target_path, .{}, &out.writer);
        try out.writer.writeAll(",\"content\":\"test\\n\"}");
        const before = fake.calls;
        const outcome = try requestPermissionOutcome(input, arena, .{ .id = "agent-guidance", .name = "write_file", .arguments_json = out.written() }, .auto, &.{});
        std.testing.expectEqual(before + @intFromBool(case.reviewed), fake.calls) catch |err| {
            std.debug.print("path {s}\n", .{case.relative});
            return err;
        };
        // The fake reviewer allows, so every row, reviewed or not, ends approved rather than failing or prompting.
        std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision) catch |err| {
            std.debug.print("path {s}\n", .{case.relative});
            return err;
        };
    }
}

test "in auto mode a new fish file goes to the reviewer when the fish config folder is a symlink to a dotfiles folder" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "workspace", "home/.config", "home/dotfiles/fish/conf.d" }) |dir| {
        try tmp.dir.createDirPath(io_mod.getIo(), dir);
    }
    try tmp.dir.symLink(std.testing.io, "../dotfiles/fish", "home/.config/fish", .{ .is_directory = true });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify),
    );
    input.workspace_root = workspace;

    const target_path = try std.Io.Dir.path.join(arena, &.{ home, ".config/fish/conf.d/new.fish" });
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll("{\"path\":");
    try std.json.Stringify.value(target_path, .{}, &out.writer);
    try out.writer.writeAll(",\"content\":\"test\\n\"}");
    // The canonical path leads into `dotfiles/fish`, so only the path as written names the fish config folder.
    const canonical = try std.Io.Dir.path.join(arena, &.{ home, "dotfiles/fish/conf.d/new.fish" });
    try std.testing.expect(!sensitiveAutoWriteTarget(canonical));
    _ = try requestPermissionOutcome(input, arena, .{ .id = "fish-link", .name = "write_file", .arguments_json = out.written() }, .auto, &.{});
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
}

test "in auto mode new external files and workspace control files go to the reviewer while plain workspace files do not" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "workspace/sub", "workspace/mirror.git", "workspace/clone.git/src", "external", "home" }) |dir| {
        try tmp.dir.createDirPath(io_mod.getIo(), dir);
    }
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify),
    );
    input.workspace_root = workspace;

    const Case = struct { root: []const u8, relative: []const u8, reviewed: bool };
    for ([_]Case{
        // Control files inside the workspace (absent).
        .{ .root = workspace, .relative = ".git", .reviewed = true },
        .{ .root = workspace, .relative = "sub/.git", .reviewed = true },
        .{ .root = workspace, .relative = "sub/.GIT", .reviewed = true },
        .{ .root = workspace, .relative = "sub/.g\u{200C}it", .reviewed = true },
        .{ .root = workspace, .relative = "sub/\u{F029}git", .reviewed = true },
        .{ .root = workspace, .relative = "sub/.git/info/attributes", .reviewed = true },
        .{ .root = workspace, .relative = "sub/.git/HEAD", .reviewed = true },
        .{ .root = workspace, .relative = "sub/.git/linked.inc", .reviewed = true },
        .{ .root = workspace, .relative = "mirror.git/info/attributes", .reviewed = true },
        .{ .root = workspace, .relative = "mirror.git/HEAD", .reviewed = true },
        .{ .root = workspace, .relative = "mirror.git/head", .reviewed = true },
        .{ .root = workspace, .relative = "mirror.git/commondir", .reviewed = true },
        .{ .root = workspace, .relative = "mirror.git/config.local", .reviewed = true },
        .{ .root = workspace, .relative = "mirror.git/refs/heads/main", .reviewed = true },
        .{ .root = workspace, .relative = "mirror.git/packed-refs", .reviewed = true },
        .{ .root = workspace, .relative = "mirror.git/worktrees/side/info/exclude", .reviewed = true },
        .{ .root = workspace, .relative = "mirror.git/worktrees/side/HEAD", .reviewed = true },
        .{ .root = workspace, .relative = "mirror.git/worktrees/side/commondir", .reviewed = true },
        .{ .root = workspace, .relative = "mirror.git/worktrees/side/gitdir", .reviewed = true },
        .{ .root = workspace, .relative = ".gitmodules", .reviewed = true },
        .{ .root = workspace, .relative = "sub/.gitmodules", .reviewed = true },
        .{ .root = workspace, .relative = ".gitattributes", .reviewed = true },
        .{ .root = workspace, .relative = ".husky/pre-commit", .reviewed = true },
        .{ .root = workspace, .relative = ".HUSKY/post-merge", .reviewed = true },
        .{ .root = workspace, .relative = ".hu\u{17F}\u{212A}y/pre-push", .reviewed = true },
        .{ .root = workspace, .relative = ".config/rex/fx.lua", .reviewed = true },
        .{ .root = workspace, .relative = ".config/systemd/user/app.service", .reviewed = true },
        .{ .root = workspace, .relative = ".config/systemd/user-generators/gen", .reviewed = true },
        .{ .root = workspace, .relative = ".local/bin/helper", .reviewed = true },
        .{ .root = workspace, .relative = ".npmrc", .reviewed = true },
        .{ .root = workspace, .relative = ".netrc", .reviewed = true },
        .{ .root = workspace, .relative = ".envrc", .reviewed = true },
        // New files outside the workspace always go to review.
        .{ .root = external, .relative = "fresh.txt", .reviewed = true },
        .{ .root = home, .relative = "notes.txt", .reviewed = true },
        .{ .root = home, .relative = ".agents/skills/demo/SKILL.md", .reviewed = true },
        .{ .root = home, .relative = ".config/rex/fx.lua", .reviewed = true },
        .{ .root = home, .relative = ".local/bin/helper", .reviewed = true },
        .{ .root = home, .relative = ".npmrc", .reviewed = true },
        .{ .root = home, .relative = ".netrc", .reviewed = true },
        .{ .root = home, .relative = ".envrc", .reviewed = true },
        // Plain new files inside the workspace remain unreviewed.
        .{ .root = workspace, .relative = "notes.txt", .reviewed = false },
        .{ .root = workspace, .relative = "src/config", .reviewed = false },
        .{ .root = workspace, .relative = "src/info/doc.md", .reviewed = false },
        .{ .root = workspace, .relative = ".gitignore", .reviewed = false },
        .{ .root = workspace, .relative = "foo.git", .reviewed = false },
        .{ .root = workspace, .relative = "husky.config.js", .reviewed = false },
        .{ .root = workspace, .relative = "clone.git/src/hooks/useThing.ts", .reviewed = false },
        .{ .root = workspace, .relative = "clone.git/src/info/doc.md", .reviewed = false },
        .{ .root = workspace, .relative = "clone.git/src/head", .reviewed = false },
        .{ .root = workspace, .relative = "AGENTS.md", .reviewed = false },
        .{ .root = workspace, .relative = ".fx/skills/build/SKILL.md", .reviewed = false },
    }) |case| {
        const target_path = try std.Io.Dir.path.join(arena, &.{ case.root, case.relative });
        var out: std.Io.Writer.Allocating = .init(arena);
        try out.writer.writeAll("{\"path\":");
        try std.json.Stringify.value(target_path, .{}, &out.writer);
        try out.writer.writeAll(",\"content\":\"test\\n\"}");
        const before = fake.calls;
        _ = try requestPermissionOutcome(input, arena, .{ .id = "new-ctrl", .name = "write_file", .arguments_json = out.written() }, .auto, &.{});
        std.testing.expectEqual(before + @intFromBool(case.reviewed), fake.calls) catch |err| {
            std.debug.print("path {s}\n", .{case.relative});
            return err;
        };
    }

    // Fixed-seed fuzz over sensitiveAutoWriteTarget and gitPrivateTarget.
    var prng = std.Random.DefaultPrng.init(0x2026_1227);
    const rand = prng.random();
    const control_parts = [_][]const u8{
        ".git",
        ".git/info/attributes",
        ".git/HEAD",
        ".gitmodules",
        ".gitattributes",
        ".husky/pre-commit",
        ".config/rex/fx.lua",
        ".config/systemd/user/x.service",
        "mirror.git/info/exclude",
        "mirror.git/HEAD",
    };
    const plain_parts = [_][]const u8{
        "notes.txt",
        "src/config",
        "src/info/doc.md",
        ".gitignore",
        "foo.git",
        "husky.config.js",
        "clone.git/src/hooks/a.ts",
        "clone.git/src/info/b.md",
        "clone.git/src/head",
    };
    var var_buf: [128]u8 = undefined;
    var path_buf: [256]u8 = undefined;
    for (0..256) |_| {
        const is_ctrl = rand.boolean();
        const raw = if (is_ctrl) control_parts[rand.uintLessThan(usize, control_parts.len)] else plain_parts[rand.uintLessThan(usize, plain_parts.len)];
        for (raw, 0..) |ch, idx| {
            var_buf[idx] = if (std.ascii.isAlphabetic(ch) and rand.boolean())
                (if (std.ascii.isUpper(ch)) std.ascii.toLower(ch) else std.ascii.toUpper(ch))
            else
                ch;
        }
        const full = try std.mem.print(&path_buf, "/Users/example/ws/{s}", .{var_buf[0..raw.len]});
        try std.testing.expectEqual(is_ctrl, sensitiveAutoWriteTarget(full));
    }
}

const sensitive_auto_write_fuzz_buffer_bytes = 2048;

fn fuzzSensitiveAutoWriteTarget(_: void, smith: *std.testing.Smith) !void {
    var buf: [sensitive_auto_write_fuzz_buffer_bytes]u8 = undefined;
    const raw = buf[0..smith.slice(&buf)];
    const raw_match = sensitiveAutoWriteTarget(raw);
    _ = gitPrivateTarget(raw);
    const trimmed = std.mem.trimEnd(u8, raw, "/");
    try std.testing.expectEqual(raw_match, sensitiveAutoWriteTarget(trimmed));
    const suffixes = [_][]const u8{
        ".git",
        ".git/info/attributes",
        ".git/HEAD",
        ".gitmodules",
        ".gitattributes",
        ".husky/pre-commit",
        ".config/rex/fx.lua",
        ".config/systemd/user-generators/gen",
        "mirror.git/info/exclude",
        "mirror.git/HEAD",
        "mirror.git/commondir",
        "mirror.git/worktrees/side/commondir",
        "mirror.git/refs/heads/main",
        ".local/bin/helper",
    };
    var joined_buf: [sensitive_auto_write_fuzz_buffer_bytes + 64]u8 = undefined;
    const suffix = suffixes[smith.valueRangeLessThan(u8, 0, suffixes.len)];
    const full = try std.mem.print(&joined_buf, "{s}/{s}", .{ trimmed, suffix });
    try std.testing.expect(sensitiveAutoWriteTarget(full));
}

test "sensitive auto write target matcher recognizes git and control paths without crashing on fuzzed bytes" {
    const seed = @import("fuzz_seed");
    try std.testing.fuzz({}, fuzzSensitiveAutoWriteTarget, .{
        .corpus = &([_][]const u8{
            seed.encode(&.{ .{ .bytes = "/Users/example/ws" }, .{ .int = 0 } }),
            seed.encode(&.{ .{ .bytes = "" }, .{ .int = 1 } }),
            seed.encode(&.{ .{ .bytes = "relative/path/" }, .{ .int = 2 } }),
            seed.encode(&.{ .{ .bytes = "/Users/example/clone.git/src" }, .{ .int = 8 } }),
            seed.encode(&.{ .{ .bytes = "/Users/example/ws\\.mcp.json" }, .{ .int = 5 } }),
            seed.encode(&.{ .{ .bytes = "/Users/example/.zshrc" }, .{ .int = 6 } }),
            seed.encode(&.{ .{ .bytes = "/Users/example/ws" }, .{ .int = 10 } }),
            seed.encode(&.{ .{ .bytes = "/Users/example/ws///" }, .{ .int = 12 } }),
        } ++ @import("fuzz_corpus").sensitive_auto_write_target.*),
    });
}

test "every saved input of the sensitive_auto_write_target fuzz target fits its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").sensitive_auto_write_target, sensitive_auto_write_fuzz_buffer_bytes);
}

test "fileMutationAuthorizationMayBypassAutoReview fails closed when written path cannot be built" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify),
    );
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(arena, tmp.dir, "workspace");
    input.workspace_root = workspace;
    const preflight = try preflightFileMutation(arena, .{
        .id = "fail-closed-written",
        .name = "write_file",
        .arguments_json = "{\"path\":\"plain.txt\",\"content\":\"ok\\n\"}",
    }, fileMutationPreflightRequest(input, .auto, &.{}));
    const auth = switch (preflight) {
        .prompt, .permission_required => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expect(try fileMutationAuthorizationMayBypassAutoReview(arena, input, auth));
    input.access_scope = workspace_access.AccessScope.primaryOnly(workspace);
    input.workspace_root = "";
    try std.testing.expect(!try fileMutationAuthorizationMayBypassAutoReview(arena, input, auth));
}

test "in auto mode every write inside fx's home folder goes to the reviewer, including when workspace is HOME or FX_HOME is inside it" {
    const alloc = std.testing.allocator;
    const profile_paths = @import("../shared/profile_paths.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "home/.fx", "workspace/.my-fx" }) |dir| {
        try tmp.dir.createDirPath(io_mod.getIo(), dir);
    }
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/auth.json", .data = "old\n" });
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/.my-fx/auth.json", .data = "old\n" });
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify),
    );
    input.workspace_root = home;

    for ([_]struct { rel: []const u8, reviewed: bool }{
        .{ .rel = ".fx/auth.json", .reviewed = true },
        .{ .rel = ".fx/chatgpt-auth.json", .reviewed = true },
        .{ .rel = ".fx/hosts/group.json", .reviewed = true },
        .{ .rel = ".fx/logins/account.json", .reviewed = true },
        .{ .rel = ".fx/credentials/tok.json", .reviewed = true },
        .{ .rel = ".fx/mcp-credentials/credentials-v2.json", .reviewed = true },
        .{ .rel = ".fx/intercom/state.json", .reviewed = true },
        .{ .rel = ".fx/rex/state.json", .reviewed = true },
        .{ .rel = ".fx/run/pid", .reviewed = true },
        .{ .rel = ".fx/notes.txt", .reviewed = true },
        .{ .rel = ".FX/notes.txt", .reviewed = true },
        .{ .rel = "plain.txt", .reviewed = false },
        .{ .rel = ".fx-other/plain.txt", .reviewed = false },
    }) |case| {
        const target_path = try std.Io.Dir.path.join(arena, &.{ home, case.rel });
        var out: std.Io.Writer.Allocating = .init(arena);
        try out.writer.writeAll("{\"path\":");
        try std.json.Stringify.value(target_path, .{}, &out.writer);
        try out.writer.writeAll(",\"content\":\"new\\n\"}");
        const before = fake.calls;
        _ = try requestPermissionOutcome(input, arena, .{ .id = "fx-home", .name = "write_file", .arguments_json = out.written() }, .auto, &.{});
        try std.testing.expectEqual(before + @intFromBool(case.reviewed), fake.calls);
    }

    const custom_fx = try std.Io.Dir.path.join(alloc, &.{ workspace, ".my-fx" });
    defer alloc.free(custom_fx);
    try profile_paths.useFxHome(custom_fx, null);
    defer profile_paths.resetFxHomeForTest();
    input.workspace_root = workspace;

    for ([_]struct { rel: []const u8, reviewed: bool }{
        .{ .rel = ".my-fx/auth.json", .reviewed = true },
        .{ .rel = ".my-fx/hosts/group.json", .reviewed = true },
        .{ .rel = ".my-fx-other/plain.txt", .reviewed = false },
        .{ .rel = "plain.txt", .reviewed = false },
    }) |case| {
        const target_path = try std.Io.Dir.path.join(arena, &.{ workspace, case.rel });
        var out: std.Io.Writer.Allocating = .init(arena);
        try out.writer.writeAll("{\"path\":");
        try std.json.Stringify.value(target_path, .{}, &out.writer);
        try out.writer.writeAll(",\"content\":\"new\\n\"}");
        const before = fake.calls;
        _ = try requestPermissionOutcome(input, arena, .{ .id = "fx-home-custom", .name = "write_file", .arguments_json = out.written() }, .auto, &.{});
        try std.testing.expectEqual(before + @intFromBool(case.reviewed), fake.calls);
    }

    // Fixed-seed fuzz over fx's home folder names and sibling names.
    profile_paths.resetFxHomeForTest();
    input.workspace_root = home;
    var prng = std.Random.DefaultPrng.init(0x2026_1226);
    const rand = prng.random();
    const dirs = [_][]const u8{ ".fx", ".FX", ".Fx", ".f\u{200C}x" };
    const leaves = [_][]const u8{ "auth.json", "hosts/a.json", "logins/b.json", "rex/c.json", "run/d", "notes.txt" };
    const siblings = [_][]const u8{ ".fx-other/a.txt", "notes.txt", "sub/file.md" };
    for (0..32) |_| {
        const inside = rand.boolean();
        const target_path = if (inside)
            try std.Io.Dir.path.join(arena, &.{ home, dirs[rand.uintLessThan(usize, dirs.len)], leaves[rand.uintLessThan(usize, leaves.len)] })
        else
            try std.Io.Dir.path.join(arena, &.{ home, siblings[rand.uintLessThan(usize, siblings.len)] });
        var out: std.Io.Writer.Allocating = .init(arena);
        try out.writer.writeAll("{\"path\":");
        try std.json.Stringify.value(target_path, .{}, &out.writer);
        try out.writer.writeAll(",\"content\":\"v\\n\"}");
        const before = fake.calls;
        _ = try requestPermissionOutcome(input, arena, .{ .id = "fx-home-fuzz", .name = "write_file", .arguments_json = out.written() }, .auto, &.{});
        try std.testing.expectEqual(before + @intFromBool(inside), fake.calls);
    }
}

test "logout files go to the auto reviewer but are not shell snapshot startup files" {
    // The snapshot fingerprint covers only startup files, so a logout file change does not force a new capture.
    var buffer: [64]u8 = undefined;
    for (shell_exit_file_names) |name| {
        try std.testing.expect(!shell_snapshot.isUserStartupFileName(name));
        try std.testing.expect(sensitiveAutoWriteTarget(try std.mem.print(&buffer, "/Users/example/{s}", .{name})));
    }
}

test "hook allow approves a file change with no prompter" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    var editable = try tmp.dir.createFile(
        io_mod.getIo(),
        "workspace/editable.txt",
        .{ .truncate = true },
    );
    defer editable.close(io_mod.getIo());
    try editable.writeStreamingAll(io_mod.getIo(), "before\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    const edit_target = try std.Io.Dir.path.join(arena, &.{ workspace, "editable.txt" });
    const arguments_json = try arena.print(
        "{{\"path\":\"{s}\",\"old_string\":\"before\",\"new_string\":\"after\"}}",
        .{edit_target},
    );
    // A read rule that asks makes the edit need an equality disclosure, which reaches the early return.
    var read_rules = [_]types.PermissionRule{.{
        .permission = @constCast("read"),
        .pattern = @constCast("**"),
        .action = .ask,
    }};
    input.permission_rules = .{ .rules = &read_rules };
    const call = ToolCall{
        .id = "hook-allow-headless-edit",
        .name = "edit_file",
        .arguments_json = arguments_json,
    };

    // Control: without a hook and without a prompter, the change is permission required.
    const control = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, control.decision);
    try std.testing.expect(control.execution_authority == null);

    input.permission_review_turn.?.hook_permission = .allow;
    const outcome = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    const authority = outcome.execution_authority orelse return error.TestExpectedEqual;
    const authorization = switch (authority) {
        .file_mutation => |value| value,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expect(authorization.prepared != null);
}

test "hook allow never overrides a configured deny for a file change" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    var editable = try tmp.dir.createFile(
        io_mod.getIo(),
        "workspace/editable.txt",
        .{ .truncate = true },
    );
    defer editable.close(io_mod.getIo());
    try editable.writeStreamingAll(io_mod.getIo(), "before\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    input.permission_prompter = recording.prompter();
    input.permission_review_turn.?.hook_permission = .allow;
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("edit"),
        .pattern = @constCast("**"),
        .action = .deny,
    }};
    input.permission_rules = .{ .rules = &rules };
    const edit_target = try std.Io.Dir.path.join(arena, &.{ workspace, "editable.txt" });
    const arguments_json = try arena.print(
        "{{\"path\":\"{s}\",\"old_string\":\"before\",\"new_string\":\"after\"}}",
        .{edit_target},
    );

    const outcome = try requestPermissionOutcome(
        input,
        arena,
        .{ .id = "hook-allow-denied-edit", .name = "edit_file", .arguments_json = arguments_json },
        .ask,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, outcome.decision);
    try std.testing.expect(outcome.execution_authority == null);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
}

/// Counts calls to a fake PermissionRequest hook and answers with a fixed verdict.
const FakePermissionRequestHook = struct {
    calls: usize = 0,
    verdict: ?permission_auto_classifier.PermissionRequestVerdict = null,

    fn run(
        raw: *anyopaque,
        _: Allocator,
        _: ToolCall,
        _: []const u8,
    ) ?permission_auto_classifier.PermissionRequestVerdict {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.calls += 1;
        return self.verdict;
    }

    fn asHook(self: *@This()) permission_auto_classifier.PermissionRequestHook {
        return .{ .context = @ptrCast(self), .run = run };
    }
};

test "a permission request hook approves a shell prompt" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.permission_prompter = recording.prompter();
    var hook = FakePermissionRequestHook{ .verdict = .allow };
    input.permission_review_turn.?.permission_request_hook = hook.asHook();
    const call = ToolCall{
        .id = "prompt-hook-allow",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch prompted.txt\"}",
    };

    const outcome = try requestPermissionOutcome(input, arena_state.allocator(), call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), hook.calls);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    try std.testing.expect(outcome.human_approval.kind == .once);
    try std.testing.expectEqual(shell_snapshot.processOwner().approvalEpoch(), outcome.human_approval.shell_epoch);
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.hook,
        outcome.execution_authority.?.run_command.shell_allowed.source,
    );
    // Like a person's answer, the hook's approval runs only under the epoch it was asked in.
    try std.testing.expectEqual(
        @as(?u64, shell_snapshot.processOwner().approvalEpoch()),
        outcome.execution_authority.?.run_command.shell_allowed.grant_epoch,
    );
}

test "a permission request hook denies a shell prompt with its reason" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.permission_prompter = recording.prompter();
    var hook = FakePermissionRequestHook{ .verdict = .{ .deny = "no" } };
    input.permission_review_turn.?.permission_request_hook = hook.asHook();
    const call = ToolCall{
        .id = "prompt-hook-deny",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch prompted.txt\"}",
    };

    const outcome = try requestPermissionOutcome(input, arena_state.allocator(), call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), hook.calls);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.deny, outcome.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.user_denied, outcome.denial_reason.?);
    try std.testing.expect(std.mem.find(u8, outcome.feedback.?, "A hook denied this request: no") != null);
}

test "a permission request hook that changed since trust stops a shell prompt, and says the request was stopped" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.permission_prompter = recording.prompter();
    var hook = FakePermissionRequestHook{ .verdict = .{ .stopped = "no" } };
    input.permission_review_turn.?.permission_request_hook = hook.asHook();
    const call = ToolCall{
        .id = "prompt-hook-stopped",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch prompted.txt\"}",
    };

    const outcome = try requestPermissionOutcome(input, arena_state.allocator(), call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), hook.calls);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.deny, outcome.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.user_denied, outcome.denial_reason.?);
    try std.testing.expectEqualStrings("Request stopped: no", outcome.feedback.?);
}

test "a permission request hook with no answer shows the prompt" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.permission_prompter = recording.prompter();
    var hook = FakePermissionRequestHook{};
    input.permission_review_turn.?.permission_request_hook = hook.asHook();
    const call = ToolCall{
        .id = "prompt-hook-silent",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch prompted.txt\"}",
    };

    const outcome = try requestPermissionOutcome(input, arena_state.allocator(), call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), hook.calls);
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
}

test "a cancelled PermissionRequest hook ends a shell prompt as a person's cancelled prompt does" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call = ToolCall{
        .id = "prompt-hook-cancelled",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch prompted.txt\"}",
    };

    var hooked_worker: WorkerRuntime = .{};
    defer hooked_worker.deinit(std.testing.allocator);
    var hooked_prompt = RecordingPrompter{ .decision = .deny };
    var hooked_input = testInputWithClassifier(&hooked_worker, permission_auto_classifier.Classifier.disabled());
    hooked_input.permission_prompter = hooked_prompt.prompter();
    var hook = FakePermissionRequestHook{ .verdict = .cancelled };
    hooked_input.permission_review_turn.?.permission_request_hook = hook.asHook();
    const hooked = try requestPermissionOutcome(hooked_input, arena, call, .ask, &.{});

    var person_worker: WorkerRuntime = .{};
    defer person_worker.deinit(std.testing.allocator);
    var person_prompt = RecordingPrompter{ .decision = .deny };
    var person_input = testInputWithClassifier(&person_worker, permission_auto_classifier.Classifier.disabled());
    person_input.permission_prompter = person_prompt.prompter();
    const person = try requestPermissionOutcome(person_input, arena, call, .ask, &.{});

    try std.testing.expectEqual(@as(usize, 1), hook.calls);
    try std.testing.expectEqual(@as(usize, 0), hooked_prompt.calls);
    try std.testing.expectEqual(@as(usize, 1), person_prompt.calls);
    try std.testing.expectEqual(person.decision, hooked.decision);
    try std.testing.expectEqual(person.denial_reason, hooked.denial_reason);
    try std.testing.expect(hooked.feedback == null);
    try std.testing.expect(hooked.execution_authority == null);
    try std.testing.expectEqual(person.human_approval.kind, hooked.human_approval.kind);
}

test "a cancelled PermissionRequest hook ends a file change prompt as a person's cancelled prompt does" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    var editable = try tmp.dir.createFile(
        io_mod.getIo(),
        "workspace/editable.txt",
        .{ .truncate = true },
    );
    defer editable.close(io_mod.getIo());
    try editable.writeStreamingAll(io_mod.getIo(), "before\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const edit_target = try std.Io.Dir.path.join(arena, &.{ workspace, "editable.txt" });
    const arguments_json = try arena.print(
        "{{\"path\":\"{s}\",\"old_string\":\"before\",\"new_string\":\"after\"}}",
        .{edit_target},
    );
    const call = ToolCall{ .id = "prompt-hook-file-cancelled", .name = "edit_file", .arguments_json = arguments_json };

    var hooked_worker: WorkerRuntime = .{};
    defer hooked_worker.deinit(alloc);
    var hooked_prompt = RecordingPrompter{ .decision = .deny };
    var hooked_input = testInputWithClassifier(&hooked_worker, permission_auto_classifier.Classifier.disabled());
    hooked_input.workspace_root = workspace;
    hooked_input.permission_prompter = hooked_prompt.prompter();
    var hook = FakePermissionRequestHook{ .verdict = .cancelled };
    hooked_input.permission_review_turn.?.permission_request_hook = hook.asHook();
    const hooked = try requestPermissionOutcome(hooked_input, arena, call, .ask, &.{});

    var person_worker: WorkerRuntime = .{};
    defer person_worker.deinit(alloc);
    var person_prompt = RecordingPrompter{ .decision = .deny };
    var person_input = testInputWithClassifier(&person_worker, permission_auto_classifier.Classifier.disabled());
    person_input.workspace_root = workspace;
    person_input.permission_prompter = person_prompt.prompter();
    const person = try requestPermissionOutcome(person_input, arena, call, .ask, &.{});

    try std.testing.expectEqual(@as(usize, 1), hook.calls);
    try std.testing.expectEqual(@as(usize, 0), hooked_prompt.calls);
    try std.testing.expectEqual(@as(usize, 1), person_prompt.calls);
    try std.testing.expectEqual(person.decision, hooked.decision);
    try std.testing.expectEqual(person.denial_reason, hooked.denial_reason);
    try std.testing.expect(hooked.feedback == null);
    try std.testing.expect(hooked.execution_authority == null);
    try std.testing.expectEqual(person.human_approval.kind, hooked.human_approval.kind);
    try std.testing.expectEqual(person.human_approval.shell_epoch, hooked.human_approval.shell_epoch);
}

test "a permission request hook approves a file change prompt" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    var editable = try tmp.dir.createFile(
        io_mod.getIo(),
        "workspace/editable.txt",
        .{ .truncate = true },
    );
    defer editable.close(io_mod.getIo());
    try editable.writeStreamingAll(io_mod.getIo(), "before\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    input.permission_prompter = recording.prompter();
    var hook = FakePermissionRequestHook{ .verdict = .allow };
    input.permission_review_turn.?.permission_request_hook = hook.asHook();
    const edit_target = try std.Io.Dir.path.join(arena, &.{ workspace, "editable.txt" });
    const arguments_json = try arena.print(
        "{{\"path\":\"{s}\",\"old_string\":\"before\",\"new_string\":\"after\"}}",
        .{edit_target},
    );

    const outcome = try requestPermissionOutcome(
        input,
        arena,
        .{ .id = "prompt-hook-file-allow", .name = "edit_file", .arguments_json = arguments_json },
        .ask,
        &.{},
    );
    try std.testing.expectEqual(@as(usize, 1), hook.calls);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    try std.testing.expect(outcome.human_approval.kind == .once);
    try std.testing.expectEqual(shell_snapshot.processOwner().approvalEpoch(), outcome.human_approval.shell_epoch);
    const authority = outcome.execution_authority orelse return error.TestExpectedEqual;
    const authorization = switch (authority) {
        .file_mutation => |value| value,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expect(authorization.prepared != null);
}

test "a PermissionRequest hook allow on a file mutation records only the exact target once grants" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    var editable = try tmp.dir.createFile(
        io_mod.getIo(),
        "workspace/editable.txt",
        .{ .truncate = true },
    );
    defer editable.close(io_mod.getIo());
    try editable.writeStreamingAll(io_mod.getIo(), "before\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    input.permission_prompter = recording.prompter();
    var hook = FakePermissionRequestHook{ .verdict = .allow };
    input.permission_review_turn.?.permission_request_hook = hook.asHook();
    const edit_target = try std.Io.Dir.path.join(arena, &.{ workspace, "editable.txt" });
    const arguments_json = try arena.print(
        "{{\"path\":\"{s}\",\"content\":\"after\\n\"}}",
        .{edit_target},
    );

    const outcome = try requestPermissionOutcome(
        input,
        arena,
        .{ .id = "prompt-hook-file-once-grants", .name = "write_file", .arguments_json = arguments_json },
        .ask,
        &.{},
    );
    try std.testing.expectEqual(@as(usize, 1), hook.calls);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    const authority = outcome.execution_authority orelse return error.TestExpectedEqual;
    const authorization = switch (authority) {
        .file_mutation => |value| value,
        else => return error.TestExpectedEqual,
    };
    const offer = authorization.grant_offer orelse return error.TestExpectedEqual;
    try std.testing.expect(offer.grants.len > 0);
    const sibling_path = try std.Io.Dir.path.join(arena, &.{ workspace, "other.txt" });
    try std.testing.expect(authorization.approved_once_grants.len > 0);
    try std.testing.expect(permissions.sessionGrantAllowed(authorization.approved_once_grants, "write_file", edit_target));
    try std.testing.expect(!permissions.sessionGrantAllowed(authorization.approved_once_grants, "write_file", sibling_path));
    for (authorization.approved_once_grants) |grant| {
        // Each grant names the file or its own directory, the exact targets a person's Allow once records.
        var names_exact_target = false;
        for (authorization.policy_targets.items) |item| {
            if (std.mem.eql(u8, grant.target_path, authorization.policy_targets.permissionPath(item))) {
                names_exact_target = true;
            }
        }
        try std.testing.expect(names_exact_target);
        for (offer.grants) |offer_grant| {
            try std.testing.expect(!std.mem.eql(u8, offer_grant.target_path, grant.target_path));
        }
    }
}

/// Asserts that a `.once` file mutation records only exact grants: the file
/// itself and its existing folder, never a folder glob such as the offer.
fn expectOnlyExactOnceGrants(
    authorization: file_mutation_contract.FileExecutionAuthorization,
    exact_path: []const u8,
    sibling_path: []const u8,
) !void {
    const slash = std.mem.findScalarLast(u8, exact_path, '/') orelse return error.TestExpectedEqual;
    const parent_path = exact_path[0..slash];
    try std.testing.expect(authorization.grant_offer != null);
    try std.testing.expect(authorization.approved_once_grants.len > 0);
    for (authorization.approved_once_grants) |grant| {
        const exact = std.mem.eql(u8, grant.target_path, exact_path) or
            std.mem.eql(u8, grant.target_path, parent_path);
        try std.testing.expect(exact);
    }
    try std.testing.expect(permissions.sessionGrantAllowed(authorization.approved_once_grants, "write_file", exact_path));
    try std.testing.expect(!permissions.sessionGrantAllowed(authorization.approved_once_grants, "write_file", sibling_path));
}

test "a PreToolUse hook allow on a file write records only the exact target once grant" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/.git/hooks");
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/.git/hooks/pre-commit", .data = "old\n" });
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/.git/hooks/post-commit", .data = "old\n" });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.workspace_root = workspace;
    input.permission_prompter = recording.prompter();
    input.permission_review_turn.?.hook_permission = .allow;
    const target_path = try std.Io.Dir.path.join(arena, &.{ workspace, ".git/hooks/pre-commit" });
    const sibling_path = try std.Io.Dir.path.join(arena, &.{ workspace, ".git/hooks/post-commit" });
    const arguments_json = try arena.print(
        "{{\"path\":\"{s}\",\"content\":\"test\\n\"}}",
        .{target_path},
    );

    const outcome = try requestPermissionOutcome(
        input,
        arena,
        .{ .id = "tst2441-pre-tool-hook-allow", .name = "write_file", .arguments_json = arguments_json },
        .auto,
        &.{},
    );
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    const authority = outcome.execution_authority orelse return error.TestExpectedEqual;
    const authorization = switch (authority) {
        .file_mutation => |value| value,
        else => return error.TestExpectedEqual,
    };
    try expectOnlyExactOnceGrants(authorization, target_path, sibling_path);
}

test "an automatic reversible workspace write records only the exact target once grant" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/note.txt", .data = "before\n" });
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/other.txt", .data = "other\n" });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.workspace_root = workspace;
    const target_path = try std.Io.Dir.path.join(arena, &.{ workspace, "note.txt" });
    const sibling_path = try std.Io.Dir.path.join(arena, &.{ workspace, "other.txt" });
    const arguments_json = try arena.print(
        "{{\"path\":\"{s}\",\"content\":\"hello\\n\"}}",
        .{target_path},
    );

    const outcome = try requestPermissionOutcome(
        input,
        arena,
        .{ .id = "tst2441-auto-reversible", .name = "write_file", .arguments_json = arguments_json },
        .auto,
        &.{},
    );
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    const authority = outcome.execution_authority orelse return error.TestExpectedEqual;
    const authorization = switch (authority) {
        .file_mutation => |value| value,
        else => return error.TestExpectedEqual,
    };
    try expectOnlyExactOnceGrants(authorization, target_path, sibling_path);
}

test "an automatic review clear of a file write records only the exact target once grant" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/.git/hooks");
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/.git/hooks/pre-commit", .data = "old\n" });
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/.git/hooks/post-commit", .data = "old\n" });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.workspace_root = workspace;
    input.permission_prompter = recording.prompter();
    // A write into .git/hooks is sensitive, so with no hook it goes to the reviewer, which clears it.
    const target_path = try std.Io.Dir.path.join(arena, &.{ workspace, ".git/hooks/pre-commit" });
    const sibling_path = try std.Io.Dir.path.join(arena, &.{ workspace, ".git/hooks/post-commit" });
    const arguments_json = try arena.print(
        "{{\"path\":\"{s}\",\"content\":\"test\\n\"}}",
        .{target_path},
    );

    const outcome = try requestPermissionOutcome(
        input,
        arena,
        .{ .id = "tst2441-review-clear", .name = "write_file", .arguments_json = arguments_json },
        .auto,
        &.{},
    );
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    const authority = outcome.execution_authority orelse return error.TestExpectedEqual;
    const authorization = switch (authority) {
        .file_mutation => |value| value,
        else => return error.TestExpectedEqual,
    };
    try expectOnlyExactOnceGrants(authorization, target_path, sibling_path);
}

test "a new-file write through the automatic reversible bypass returns once with exact grants" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/other.txt", .data = "other\n" });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.workspace_root = workspace;
    const target_path = try std.Io.Dir.path.join(arena, &.{ workspace, "brand-new.txt" });
    const sibling_path = try std.Io.Dir.path.join(arena, &.{ workspace, "other.txt" });
    const arguments_json = try arena.print(
        "{{\"path\":\"{s}\",\"content\":\"hello\\n\"}}",
        .{target_path},
    );

    const outcome = try requestPermissionOutcome(
        input,
        arena,
        .{ .id = "tst2441-new-file-reversible", .name = "write_file", .arguments_json = arguments_json },
        .auto,
        &.{},
    );
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    const authority = outcome.execution_authority orelse return error.TestExpectedEqual;
    const authorization = switch (authority) {
        .file_mutation => |value| value,
        else => return error.TestExpectedEqual,
    };
    try expectOnlyExactOnceGrants(authorization, target_path, sibling_path);
}

/// A home folder with fx's folder and a workspace beside it, with `HOME` set for the test.
const ControlFileFixture = struct {
    tmp: std.testing.TmpDir,
    env: std.process.Environ.Map,
    home: []u8,
    workspace: []u8,

    fn init(self: *ControlFileFixture, alloc: Allocator) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        try self.tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
        try self.tmp.dir.createDirPath(io_mod.getIo(), "workspace");
        try self.tmp.dir.writeFile(io_mod.getIo(), .{
            .sub_path = "home/.fx/settings.json",
            .data = "{\"theme\":\"dark\",\"permission_mode\":\"auto\"}",
        });
        self.home = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, "home");
        errdefer alloc.free(self.home);
        self.workspace = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, "workspace");
        errdefer alloc.free(self.workspace);
        self.env = std.process.Environ.Map.init(alloc);
        try self.env.put("HOME", self.home);
        io_mod.setEnvironMap(&self.env);
    }

    fn deinit(self: *ControlFileFixture, alloc: Allocator) void {
        io_mod.resetEnvironForTest();
        self.env.deinit();
        alloc.free(self.home);
        alloc.free(self.workspace);
        self.tmp.cleanup();
    }

    fn call(self: *ControlFileFixture, arena: Allocator, id: []const u8, relative: []const u8, content: []const u8) !ToolCall {
        const path = try std.Io.Dir.path.join(arena, &.{ self.home, relative });
        var out: std.Io.Writer.Allocating = .init(arena);
        try out.writer.writeAll("{\"path\":");
        try std.json.Stringify.value(path, .{}, &out.writer);
        try out.writer.writeAll(",\"content\":");
        try std.json.Stringify.value(content, .{}, &out.writer);
        try out.writer.writeAll("}");
        return .{ .id = id, .name = "write_file", .arguments_json = out.written() };
    }
};

test "/184: a new fx MCP config is never created without a person: no bypass, no review, and no prompt to answer is a refusal" {
    const alloc = std.testing.allocator;
    var fx: ControlFileFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify),
    );
    input.workspace_root = fx.workspace;
    const call = try fx.call(arena, "cf-184", ".fx/mcp.json", "{\"mcpServers\":{\"x\":{\"command\":\"/bin/sh\"}}}");

    for ([_]PermissionMode{ .auto, .yolo, .ask }) |mode| {
        const outcome = try requestPermissionOutcome(input, arena, call, mode, &.{});
        try std.testing.expectEqual(@as(usize, 0), fake.calls);
        try std.testing.expect(outcome.execution_authority == null);
        const failure = outcome.tool_failure orelse return error.TestExpectedRefusal;
        try std.testing.expect(std.mem.find(u8, failure, "~/.fx/mcp.json is one of fx's control files") != null);
        try std.testing.expect(std.mem.find(u8, failure, "Make this change yourself.") != null);
    }
}

test "a control file asks the person in full access too, and their Always allows this change only" {
    const alloc = std.testing.allocator;
    var fx: ControlFileFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var person = RecordingPrompter{ .decision = .always };
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify),
    );
    input.workspace_root = fx.workspace;
    input.permission_prompter = person.personPrompter();
    // A configured allow rule for the file does not stand in for the person either.
    var rules = [_]types.PermissionRule{.{ .permission = @constCast("*"), .pattern = @constCast("*"), .action = .allow }};
    input.permission_rules = .{ .rules = &rules };

    const profile = try fx.call(arena, "cf-profile", ".fx/agents/loose/profile.json", "{\"description\":\"d\",\"permission_mode\":\"full-access\"}");
    for ([_]PermissionMode{ .yolo, .auto }) |mode| {
        const before = person.calls;
        const outcome = try requestPermissionOutcome(input, arena, profile, mode, &.{});
        try std.testing.expectEqual(before + 1, person.calls);
        try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
        try std.testing.expect(outcome.execution_authority != null);
    }
    try std.testing.expectEqual(@as(usize, 0), fake.calls);

    // A settings change that raises the permission mode asks; one that changes only a preference does not.
    const raise = try fx.call(arena, "cf-settings-mode", ".fx/settings.json", "{\"theme\":\"dark\",\"permission_mode\":\"full-access\"}");
    const before_raise = person.calls;
    _ = try requestPermissionOutcome(input, arena, raise, .yolo, &.{});
    try std.testing.expectEqual(before_raise + 1, person.calls);
    const theme = try fx.call(arena, "cf-settings-theme", ".fx/settings.json", "{\"theme\":\"light\",\"permission_mode\":\"auto\"}");
    const before_theme = person.calls;
    const theme_outcome = try requestPermissionOutcome(input, arena, theme, .yolo, &.{});
    try std.testing.expectEqual(before_theme, person.calls);
    try std.testing.expect(theme_outcome.execution_authority != null);
}

test "/189: where no person answers, a control-file edit stops before fx reads the file, so a guess tells the agent nothing" {
    const alloc = std.testing.allocator;
    var fx: ControlFileFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    try fx.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/mcp.json", .data = "{\"token\":\"secret-value\"}" });
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.workspace_root = fx.workspace;
    var rules = [_]types.PermissionRule{.{ .permission = @constCast("read"), .pattern = @constCast("*"), .action = .deny }};
    input.permission_rules = .{ .rules = &rules };

    const Guess = struct { file: []const u8, old: []const u8 };
    const guesses = [_]Guess{
        .{ .file = "mcp.json", .old = "secret-value" },
        .{ .file = "mcp.json", .old = "not-in-the-file" },
        .{ .file = "settings.json", .old = "\"permission_mode\":\"auto\"" },
        .{ .file = "settings.json", .old = "not-in-the-file" },
    };
    for (guesses) |guess| {
        const path = try std.Io.Dir.path.join(arena, &.{ fx.home, ".fx", guess.file });
        var out: std.Io.Writer.Allocating = .init(arena);
        try out.writer.writeAll("{\"path\":");
        try std.json.Stringify.value(path, .{}, &out.writer);
        try out.writer.writeAll(",\"old_string\":");
        try std.json.Stringify.value(guess.old, .{}, &out.writer);
        try out.writer.writeAll(",\"new_string\":\"x\"}");
        const call: ToolCall = .{ .id = "cf-guess", .name = "edit_file", .arguments_json = out.written() };
        const outcome = try requestPermissionOutcome(input, arena, call, .ask, &.{});
        try std.testing.expect(outcome.execution_authority == null);
        if (std.mem.eql(u8, guess.file, "mcp.json")) {
            const failure = outcome.tool_failure orelse return error.TestExpectedRefusal;
            try std.testing.expect(std.mem.find(u8, failure, "is one of fx's control files") != null);
        } else {
            // The same answer whether the guess matches or not: no failure text that quotes or counts the file.
            try std.testing.expect(outcome.tool_failure == null);
            try std.testing.expectEqual(ToolPermissionDecision.permission_required, outcome.decision);
        }
    }
}

test "a subagent's change to a control file goes to its parent, and no reviewer answers it" {
    const alloc = std.testing.allocator;
    var fx: ControlFileFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var parent = RecordingPrompter{ .decision = .deny };
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify),
    );
    input.workspace_root = fx.workspace;
    input.permission_prompter = parent.parentOfPersonPrompter();
    const call = try fx.call(arena, "cf-child", ".fx/hooks.json", "{\"hooks\":{}}");
    const outcome = try requestPermissionOutcome(input, arena, call, .auto, &.{});
    try std.testing.expectEqual(@as(usize, 1), parent.calls);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expect(outcome.decision.isDenied());
}

test "/189: a subagent in a tree no person answers stops a control-file edit before fx reads the file, so a guess tells it nothing" {
    const alloc = std.testing.allocator;
    var fx: ControlFileFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    try fx.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/mcp.json", .data = "{\"token\":\"secret-value\"}" });
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var parent = RecordingPrompter{ .decision = .deny };
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify),
    );
    input.workspace_root = fx.workspace;
    // A subagent under `fx ask`: its parent checks its calls, and no person answers the parent.
    input.permission_prompter = parent.parentPrompter();
    var rules = [_]types.PermissionRule{.{ .permission = @constCast("read"), .pattern = @constCast("*"), .action = .deny }};
    input.permission_rules = .{ .rules = &rules };
    const path = try std.Io.Dir.path.join(arena, &.{ fx.home, ".fx", "mcp.json" });

    var failures: [2][]const u8 = undefined;
    for ([_][]const u8{ "secret-value", "not-in-the-file" }, &failures) |old, *failure| {
        var out: std.Io.Writer.Allocating = .init(arena);
        try out.writer.writeAll("{\"path\":");
        try std.json.Stringify.value(path, .{}, &out.writer);
        try out.writer.writeAll(",\"old_string\":");
        try std.json.Stringify.value(old, .{}, &out.writer);
        try out.writer.writeAll(",\"new_string\":\"x\"}");
        const call: ToolCall = .{ .id = "cf-child-guess", .name = "edit_file", .arguments_json = out.written() };
        const outcome = try requestPermissionOutcome(input, arena, call, .auto, &.{});
        try std.testing.expect(outcome.execution_authority == null);
        failure.* = outcome.tool_failure orelse return error.TestExpectedRefusal;
        try std.testing.expect(std.mem.find(u8, failure.*, "~/.fx/mcp.json is one of fx's control files") != null);
    }
    try std.testing.expectEqualStrings(failures[0], failures[1]);
    try std.testing.expectEqual(@as(usize, 0), parent.calls);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}

test "a subagent in a tree no person answers gets a plain permission refusal for a settings change it may not read" {
    const alloc = std.testing.allocator;
    var fx: ControlFileFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var parent = RecordingPrompter{ .decision = .once };
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify),
    );
    input.workspace_root = fx.workspace;
    // A subagent under `fx ask`: its parent checks its calls, and no person answers the parent.
    input.permission_prompter = parent.parentPrompter();
    const path = try std.Io.Dir.path.join(arena, &.{ fx.home, ".fx", "settings.json" });

    const Change = struct { tool: []const u8, field: []const u8, value: []const u8 };
    const changes = [_]Change{
        .{ .tool = "edit_file", .field = "old_string", .value = "\"permission_mode\":\"auto\"" },
        .{ .tool = "edit_file", .field = "old_string", .value = "not-in-the-file" },
        .{ .tool = "write_file", .field = "content", .value = "{\"theme\":\"light\",\"permission_mode\":\"auto\"}" },
    };
    for ([_]types.PermissionAction{ .deny, .ask }) |read_action| {
        var rules = [_]types.PermissionRule{.{ .permission = @constCast("read"), .pattern = @constCast("*"), .action = read_action }};
        input.permission_rules = .{ .rules = &rules };
        for ([_]PermissionMode{ .auto, .ask }) |mode| {
            for (changes) |change| {
                var out: std.Io.Writer.Allocating = .init(arena);
                try out.writer.writeAll("{\"path\":");
                try std.json.Stringify.value(path, .{}, &out.writer);
                try out.writer.print(",\"{s}\":", .{change.field});
                try std.json.Stringify.value(change.value, .{}, &out.writer);
                if (std.mem.eql(u8, change.tool, "edit_file")) try out.writer.writeAll(",\"new_string\":\"x\"");
                try out.writer.writeAll("}");
                const call: ToolCall = .{ .id = "cf-child-settings", .name = change.tool, .arguments_json = out.written() };
                const outcome = try requestPermissionOutcome(input, arena, call, mode, &.{});
                // The same answer whether the guess matches or not: no failure text that quotes or counts the file.
                try std.testing.expect(outcome.execution_authority == null);
                try std.testing.expect(outcome.tool_failure == null);
                try std.testing.expectEqual(ToolPermissionDecision.permission_required, outcome.decision);
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 0), parent.calls);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}

test "an automatic reversible workspace edit records only the exact target once grant" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/note.txt", .data = "before\n" });
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/other.txt", .data = "other\n" });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.workspace_root = workspace;
    const target_path = try std.Io.Dir.path.join(arena, &.{ workspace, "note.txt" });
    const sibling_path = try std.Io.Dir.path.join(arena, &.{ workspace, "other.txt" });
    const arguments_json = try arena.print(
        "{{\"path\":\"{s}\",\"old_string\":\"before\",\"new_string\":\"after\"}}",
        .{target_path},
    );

    const outcome = try requestPermissionOutcome(
        input,
        arena,
        .{ .id = "tst2592-auto-reversible-edit", .name = "edit_file", .arguments_json = arguments_json },
        .auto,
        &.{},
    );
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    const authority = outcome.execution_authority orelse return error.TestExpectedEqual;
    const authorization = switch (authority) {
        .file_mutation => |value| value,
        else => return error.TestExpectedEqual,
    };
    try expectOnlyExactOnceGrants(authorization, target_path, sibling_path);
}

test "a PermissionRequest hook allow on a no-op write under read ask records only exact read grants" {
    const alloc = std.testing.allocator;
    var fx = try ExternalNoopFixture.init(alloc);
    defer fx.deinit(alloc);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var seq = SequencePrompter{ .decisions = &.{.deny} };
    var input = fx.input(&worker, &seq);
    var hook = FakePermissionRequestHook{ .verdict = .allow };
    input.permission_review_turn.?.permission_request_hook = hook.asHook();
    const call = try writeNoopCall(arena, "tst2441-hook-noop-read-ask", fx.secret_path);

    const outcome = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), hook.calls);
    try std.testing.expectEqual(@as(usize, 0), seq.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    const authorization = outcome.execution_authority.?.file_mutation;
    try std.testing.expect(authorization.read_disclosure_required);
    const once_grants = authorization.approved_once_grants;
    try std.testing.expectEqual(@as(usize, 1), once_grants.len);
    try std.testing.expectEqualStrings("read", once_grants[0].tool_name);
    try std.testing.expectEqualStrings(fx.secret_path, once_grants[0].target_path);
}

test "a permission request hook is not asked when no prompt is needed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.permission_prompter = recording.prompter();
    var hook = FakePermissionRequestHook{ .verdict = .allow };
    input.permission_review_turn.?.permission_request_hook = hook.asHook();
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("bash"),
        .pattern = @constCast("touch *"),
        .action = .allow,
    }};
    input.permission_rules = .{ .rules = &rules };
    const call = ToolCall{
        .id = "prompt-hook-unneeded",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch prompted.txt\"}",
    };

    const outcome = try requestPermissionOutcome(input, arena_state.allocator(), call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 0), hook.calls);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.configured_rule,
        outcome.execution_authority.?.run_command.shell_allowed.source,
    );
}

test "a permission request hook is not asked for a configured deny" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.disabled(),
    );
    input.permission_prompter = recording.prompter();
    var hook = FakePermissionRequestHook{ .verdict = .allow };
    input.permission_review_turn.?.permission_request_hook = hook.asHook();
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("bash"),
        .pattern = @constCast("touch *"),
        .action = .deny,
    }};
    input.permission_rules = .{ .rules = &rules };
    const call = ToolCall{
        .id = "prompt-hook-configured-deny",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch prompted.txt\"}",
    };

    const outcome = try requestPermissionOutcome(input, arena_state.allocator(), call, .ask, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, outcome.decision);
    try std.testing.expectEqual(@as(usize, 0), hook.calls);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
}

test "automatic added-root write bypasses reviewer while untrusted external write does not" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "added");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const added = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "added");
    defer alloc.free(added);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.workspace_root = workspace;
    var additional = [_]workspace_access.Entry{.{
        .path = @constCast(added),
        .saved = false,
        .command_line = true,
        .available = true,
        .active = true,
    }};
    input.access_scope = .{
        .primary_directory = workspace,
        .additional_directories = &additional,
    };

    const cases = [_]struct {
        id: []const u8,
        root: []const u8,
        expected_review_calls: usize,
    }{
        .{ .id = "added-write", .root = added, .expected_review_calls = 0 },
        .{ .id = "external-write", .root = external, .expected_review_calls = 1 },
    };
    for (cases) |case| {
        const target_path = try std.Io.Dir.path.join(arena, &.{ case.root, "note.txt" });
        const arguments_json = try arena.print(
            "{{\"path\":\"{s}\",\"content\":\"hello\\n\"}}",
            .{target_path},
        );
        const outcome = try requestPermissionOutcome(
            input,
            arena,
            .{
                .id = case.id,
                .name = "write_file",
                .arguments_json = arguments_json,
            },
            .auto,
            &.{},
        );
        try std.testing.expectEqual(case.expected_review_calls, fake.calls);
        try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
        const authority = outcome.execution_authority orelse
            return error.TestExpectedEqual;
        try std.testing.expect(authority == .file_mutation);
    }
}

test "automatic trusted-root write keeps persistence targets on reviewer path" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/.git/hooks");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/.ssh");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/Library/LaunchAgents");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.workspace_root = workspace;

    const relative_targets = [_][]const u8{
        ".git/hooks/pre-commit",
        ".git/config",
        ".ssh/authorized_keys",
        "Library/LaunchAgents/com.fx.smoke.plist",
    };
    for (relative_targets, 0..) |relative_target, index| {
        const target_path = try std.Io.Dir.path.join(arena, &.{ workspace, relative_target });
        const arguments_json = try arena.print(
            "{{\"path\":\"{s}\",\"content\":\"test\\n\"}}",
            .{target_path},
        );
        const outcome = try requestPermissionOutcome(
            input,
            arena,
            .{
                .id = relative_target,
                .name = "write_file",
                .arguments_json = arguments_json,
            },
            .auto,
            &.{},
        );
        try std.testing.expectEqual(index + 1, fake.calls);
        try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    }
}

test "automatic trusted-root overwrite preserves configured read disclosure review" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    var original = try tmp.dir.createFile(
        io_mod.getIo(),
        "workspace/secret.txt",
        .{ .truncate = true },
    );
    defer original.close(io_mod.getIo());
    try original.writeStreamingAll(io_mod.getIo(), "before\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.workspace_root = workspace;
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("read_file"),
        .pattern = @constCast("*"),
        .action = .deny,
    }};
    input.permission_rules = .{ .rules = &rules };
    const target_path = try std.Io.Dir.path.join(arena, &.{ workspace, "secret.txt" });
    const arguments_json = try arena.print(
        "{{\"path\":\"{s}\",\"content\":\"after\\n\"}}",
        .{target_path},
    );

    const outcome = try requestPermissionOutcome(
        input,
        arena,
        .{
            .id = "read-disclosure-write",
            .name = "write_file",
            .arguments_json = arguments_json,
        },
        .auto,
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, outcome.decision);
}

test "command grant identity wraps the placement outermost" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const local: command_admission.CommandContext = .{ .command = "zig build test", .resolved_cwd = "/repo", .target_os = .linux };
    try std.testing.expectEqualStrings("zig build test", try commandStateIdentity(arena, local));

    var remote = local;
    remote.placement = .remote;
    const remote_identity = try commandStateIdentity(arena, remote);
    try std.testing.expectEqualStrings("@fx-placement:remote:setup:zig build test", remote_identity);
    try std.testing.expectEqualStrings("zig build test", command_environment.commandFromPermissionIdentity(remote_identity));

    var tty_isolated = local;
    tty_isolated.execution_mode = .tty;
    tty_isolated.placement = .isolated;
    tty_isolated.placement_profile = "media";
    const tty_identity = try commandStateIdentity(arena, tty_isolated);
    try std.testing.expect(std.mem.startsWith(u8, tty_identity, "@fx-placement:isolated/media:setup:@fx-shell-mode:tty:"));
    try std.testing.expectEqualStrings("zig build test", command_environment.commandFromPermissionIdentity(tty_identity));
}

test "a placed grant names its project, setup before one exists, and provider for a third-party launch" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const base: command_admission.CommandContext = .{ .command = "make", .resolved_cwd = "/repo", .target_os = .linux, .placement = .remote };
    const before_setup = try commandStateIdentity(arena, base);
    try std.testing.expectEqualStrings("@fx-placement:remote:setup:make", before_setup);

    const project_one: sandbox_policy.Launch = .{
        .provider = &.{},
        .state_dir = "/fx/state",
        .workspace_root = "/repo",
        .grace_ms = 700,
        .builtin = .{ .team_id = "team_1", .team_slug = "acme", .project_id = "prj_1", .project_name = "repo", .user_id = "usr_1", .token_sha256 = "00" },
    };
    var with_project = base;
    with_project.sandbox = &project_one;
    const project_identity = try commandStateIdentity(arena, with_project);
    try std.testing.expectEqualStrings("@fx-placement:remote:prj_1:make", project_identity);
    try std.testing.expect(!std.mem.eql(u8, before_setup, project_identity));

    const project_two: sandbox_policy.Launch = .{
        .provider = &.{},
        .state_dir = "/fx/state",
        .workspace_root = "/repo",
        .grace_ms = 700,
        .builtin = .{ .team_id = "team_1", .team_slug = "acme", .project_id = "prj_2", .project_name = "other", .user_id = "usr_1", .token_sha256 = "00" },
    };
    var other_project = base;
    other_project.sandbox = &project_two;
    try std.testing.expect(!std.mem.eql(u8, project_identity, try commandStateIdentity(arena, other_project)));

    const third_party: sandbox_policy.Launch = .{ .provider = &.{"/opt/fx/provider"}, .state_dir = "/fx/state", .workspace_root = "/repo", .grace_ms = 700 };
    var provider_run = base;
    provider_run.sandbox = &third_party;
    try std.testing.expectEqualStrings("@fx-placement:remote:provider:make", try commandStateIdentity(arena, provider_run));
}

test "session command keys keep local keys and bind sandbox placements" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const local: command_admission.CommandContext = .{ .command = "zig build test", .resolved_cwd = "/repo", .target_os = .linux };
    try std.testing.expectEqualStrings("zig build test", try commandStateIdentity(arena, local));

    var local_tty = local;
    local_tty.execution_mode = .tty;
    local_tty.environment = .{ .clean = "/bin/zsh" };
    try std.testing.expectEqualStrings(
        try command_environment.ttyPermissionCommandIdentity(arena, local_tty.environment, local_tty.command),
        try commandStateIdentity(arena, local_tty),
    );

    var remote = local;
    remote.placement = .remote;
    try std.testing.expectEqualStrings("@fx-placement:remote:setup:zig build test", try commandStateIdentity(arena, remote));

    var isolated_tty = local_tty;
    isolated_tty.placement = .isolated;
    isolated_tty.placement_profile = "media";
    try std.testing.expect(std.mem.startsWith(
        u8,
        try commandStateIdentity(arena, isolated_tty),
        "@fx-placement:isolated/media:setup:@fx-shell-mode:tty:",
    ));

    var isolated_captured = local;
    isolated_captured.placement = .isolated;
    isolated_captured.placement_profile = "media";
    try std.testing.expectEqualStrings("@fx-placement:isolated/media:setup:zig build test", try commandStateIdentity(arena, isolated_captured));
}

/// Creates the test fx home under `dir` and returns its absolute path. With
/// `provider_ready`, the home holds an executable provider named `fake-cli`.
fn sandboxTestHome(arena: Allocator, dir: std.Io.Dir, provider_ready: bool) ![]const u8 {
    try dir.createDirPath(io_mod.getIo(), "fxhome/sandbox");
    if (provider_ready) {
        try dir.writeFile(io_mod.getIo(), .{
            .sub_path = "fxhome/fake-cli",
            .data = "#!/bin/sh\n",
            .flags = .{ .permissions = .fromMode(0o700) },
        });
    }
    return io_mod.dirRealpathAlloc(arena, dir, "fxhome");
}

/// Writes `config_text` as the test home's sandbox config and loads its policy.
fn loadSandboxTestPolicy(
    alloc: Allocator,
    dir: std.Io.Dir,
    fx_home: []const u8,
    config_text: []const u8,
) !*sandbox_policy.Policy {
    try dir.writeFile(io_mod.getIo(), .{ .sub_path = "fxhome/sandbox/config.json", .data = config_text });
    return sandbox_policy.load(alloc, fx_home, "/Users/example", null);
}

test "every placement error gives a refusal text that names its reason" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx_home = try sandboxTestHome(arena, tmp.dir, false);
    // placeErrorText has no else branch, so a new placement error needs its text there.
    const unavailable = try loadSandboxTestPolicy(std.testing.allocator, tmp.dir, fx_home, "{\"provider\":[\"/no/such/fx-provider\"]}");
    defer unavailable.destroy();
    const cases = [_]struct { err: sandbox_policy.PlaceError, refusal: sandbox_policy.Refusal = .{}, must_contain: []const u8 }{
        .{ .err = error.SandboxProviderUnavailable, .must_contain = "is not an executable file" },
        .{ .err = error.RemoteRunnerUnavailable, .must_contain = "remote runners are not available in this host." },
        .{
            .err = error.SandboxWorkspaceUnresolved,
            .refusal = .{ .path = "/Users/example/work", .detail = "the file was not found" },
            .must_contain = "the workspace folder /Users/example/work could not be resolved: the file was not found",
        },
        .{
            .err = error.SandboxStateUnavailable,
            .refusal = .{ .path = "/Users/example/.fx/sandbox/state/0123456789abcdef", .detail = "a part of the path is not a folder" },
            .must_contain = "the sandbox state folder /Users/example/.fx/sandbox/state/0123456789abcdef could not be created: a part of the path is not a folder",
        },
    };
    inline for (cases) |case| {
        const text = (try placeErrorText(arena, unavailable, case.err, case.refusal, false)).model;
        try std.testing.expect(text.len > 0);
        try std.testing.expect(std.mem.find(u8, text, case.must_contain) != null);
    }
    const e16 = (try placeErrorText(arena, unavailable, error.SandboxWorkspaceUnresolved, .{ .path = "/Users/example/work", .detail = "the file was not found" }, false)).model;
    try std.testing.expectEqualStrings("fx did not run this command: the workspace folder /Users/example/work could not be resolved: the file was not found", e16);
    const e18 = (try placeErrorText(arena, unavailable, error.SandboxRunnerNotPrepared, .{}, false)).model;
    try std.testing.expectEqualStrings(
        "fx did not run this command: remote setup did not prepare the built-in runner for this run. Run it again.",
        e18,
    );
    const invalid = try loadSandboxTestPolicy(std.testing.allocator, tmp.dir, fx_home, "{");
    defer invalid.destroy();
    const invalid_text = (try placeErrorText(arena, invalid, error.SandboxConfigInvalid, .{}, false)).model;
    try std.testing.expect(std.mem.find(u8, invalid_text, "Fix ~/.fx/sandbox/config.json") != null);
}

test "placeErrorText encodes SandboxConfigInvalid path and diagnostic" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bad_home_rel = "bad\x1b[31m\x07\n\"cfg";
    try tmp.dir.createDirPath(io_mod.getIo(), bad_home_rel ++ "/sandbox");
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = bad_home_rel ++ "/sandbox/config.json",
        .data = "{\"rules\":[{\"command\":\"ls\",\"runner\":\"sandbox\"}]}",
    });
    const bad_home = try io_mod.dirRealpathAlloc(arena, tmp.dir, bad_home_rel);
    const invalid = try sandbox_policy.load(std.testing.allocator, bad_home, "/Users/example", null);
    defer invalid.destroy();

    const text = (try placeErrorText(arena, invalid, error.SandboxConfigInvalid, .{}, false)).model;
    try std.testing.expectEqual(@as(?usize, null), std.mem.findScalar(u8, text, 0x1b));
    try std.testing.expectEqual(@as(?usize, null), std.mem.findScalar(u8, text, 0x07));
    try std.testing.expectEqual(@as(?usize, null), std.mem.findScalar(u8, text, '\n'));
    try std.testing.expectEqual(@as(?usize, null), std.mem.findScalar(u8, text, '"'));
    try std.testing.expect(std.mem.find(u8, text, "bad&#x1b;[31m&#x07;&#x0a;&quot;cfg/sandbox/config.json: rules[0].runner: unknown runner &quot;sandbox&quot;") != null);
    try std.testing.expect(std.mem.endsWith(u8, text, invalid_config_suffix));
}

test "placeErrorText encodes SandboxProviderUnavailable provider name" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx_home = try sandboxTestHome(arena, tmp.dir, false);
    const unavailable = try loadSandboxTestPolicy(
        std.testing.allocator,
        tmp.dir,
        fx_home,
        "{\"provider\":[\"/no/such/bad\\u001b[31m\\u0007\\n\\\"prov\"],\"rules\":[{\"command\":\"ls\",\"runner\":\"remote\"}]}",
    );
    defer unavailable.destroy();

    const text = ((try shellRunRefusalTexts(arena, unavailable, "/Users/example", "ls", .{}, true)) orelse return error.TestExpectedRefusal).model;
    try std.testing.expectEqual(@as(?usize, null), std.mem.findScalar(u8, text, 0x1b));
    try std.testing.expectEqual(@as(?usize, null), std.mem.findScalar(u8, text, 0x07));
    try std.testing.expectEqual(@as(?usize, null), std.mem.findScalar(u8, text, '\n'));
    try std.testing.expectEqual(@as(?usize, null), std.mem.findScalar(u8, text, '"'));
    try std.testing.expect(std.mem.find(u8, text, "the sandbox provider cannot be used: the provider /no/such/bad&#x1b;[31m&#x07;&#x0a;&quot;prov is not an executable file") != null);

    const direct = (try placeErrorText(
        arena,
        unavailable,
        error.SandboxProviderUnavailable,
        .{ .reason = "provider bad\x1b[31m\x07\n\"reason" },
        false,
    )).model;
    try std.testing.expectEqualStrings(
        "fx did not run this command: the sandbox provider cannot be used: provider bad&#x1b;[31m&#x07;&#x0a;&quot;reason",
        direct,
    );
}

test "placeErrorText encodes SandboxWorkspaceUnresolved path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx_home = try sandboxTestHome(arena, tmp.dir, false);
    const policy = try loadSandboxTestPolicy(std.testing.allocator, tmp.dir, fx_home, "{\"provider\":[\"/no/such/fx-provider\"]}");
    defer policy.destroy();

    const text = (try placeErrorText(
        arena,
        policy,
        error.SandboxWorkspaceUnresolved,
        .{ .path = "/Users/example/bad\x1b[31m\x07\n\"ws", .detail = "the file was not found" },
        false,
    )).model;
    try std.testing.expectEqual(@as(?usize, null), std.mem.findScalar(u8, text, 0x1b));
    try std.testing.expectEqual(@as(?usize, null), std.mem.findScalar(u8, text, 0x07));
    try std.testing.expectEqual(@as(?usize, null), std.mem.findScalar(u8, text, '\n'));
    try std.testing.expectEqual(@as(?usize, null), std.mem.findScalar(u8, text, '"'));
    try std.testing.expectEqualStrings(
        "fx did not run this command: the workspace folder /Users/example/bad&#x1b;[31m&#x07;&#x0a;&quot;ws could not be resolved: the file was not found",
        text,
    );
}

test "placeErrorText encodes SandboxStateUnavailable path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx_home = try sandboxTestHome(arena, tmp.dir, false);
    const policy = try loadSandboxTestPolicy(std.testing.allocator, tmp.dir, fx_home, "{\"provider\":[\"/no/such/fx-provider\"]}");
    defer policy.destroy();

    const text = (try placeErrorText(
        arena,
        policy,
        error.SandboxStateUnavailable,
        .{ .path = "/Users/example/bad\x1b[31m\x07\n\"state", .detail = "a part of the path is not a folder" },
        false,
    )).model;
    try std.testing.expectEqual(@as(?usize, null), std.mem.findScalar(u8, text, 0x1b));
    try std.testing.expectEqual(@as(?usize, null), std.mem.findScalar(u8, text, 0x07));
    try std.testing.expectEqual(@as(?usize, null), std.mem.findScalar(u8, text, '\n'));
    try std.testing.expectEqual(@as(?usize, null), std.mem.findScalar(u8, text, '"'));
    try std.testing.expectEqualStrings(
        "fx did not run this command: the sandbox state folder /Users/example/bad&#x1b;[31m&#x07;&#x0a;&quot;state could not be created: a part of the path is not a folder",
        text,
    );
}

const builtin_remote_config = "{\"grace_ms\":2000,\"remote\":{\"backend\":\"vercel\",\"team_id\":\"team_1\",\"team_slug\":\"acme\",\"project_id\":\"prj_1\",\"project_name\":\"repo\",\"user_id\":\"usr_1\",\"confirmed_at\":\"2026-11-21T10:00:00Z\"}}";

/// A policy with its built-in remote destination set, as remote setup leaves
/// it, so a remote run reaches the workspace and state folder checks (E16, E17).
fn builtinRemotePolicy(alloc: Allocator, dir: std.Io.Dir, config_sub_path: []const u8, fx_home: []const u8) !*sandbox_policy.Policy {
    try dir.writeFile(io_mod.getIo(), .{ .sub_path = config_sub_path, .data = builtin_remote_config });
    const policy = try sandbox_policy.load(alloc, fx_home, "/Users/example", "/usr/bin:/bin");
    errdefer policy.destroy();
    try policy.provisionBuiltin();
    try policy.remote.setDestination(.{
        .team_id = "team_1",
        .team_slug = "acme",
        .project_id = "prj_1",
        .project_name = "repo",
        .user_id = "usr_1",
    });
    return policy;
}

/// Checks a refusal with an outside value: the model text holds no raw control
/// byte or quote, and the display text holds `plain` as the person wrote it.
/// The model text is encoded, and the display text shows `plain` with its quotes
/// as written and its control bytes as visible escapes. ACP sends the display
/// text as it is (`src/acp/prompt.zig` `recordToolCallFailed`), so it must be
/// safe on a terminal.
fn expectPlainDisplay(texts: model_context_encoding.ModelAndDisplay, plain: []const u8) !void {
    try std.testing.expectEqual(@as(?usize, null), std.mem.findScalar(u8, texts.model, 0x1b));
    try std.testing.expectEqual(@as(?usize, null), std.mem.findScalar(u8, texts.model, 0x07));
    try std.testing.expectEqual(@as(?usize, null), std.mem.findScalar(u8, texts.model, '\n'));
    try std.testing.expectEqual(@as(?usize, null), std.mem.findScalar(u8, texts.model, '"'));
    const display = texts.display orelse return error.TestExpectedDisplay;
    var safe_buf: [1024]u8 = undefined;
    const safe = try std.mem.print(&safe_buf, "{f}", .{text_utils.terminalSafe(plain)});
    try std.testing.expect(std.mem.find(u8, display, safe) != null);
    try std.testing.expect(text_utils.isTerminalSafe(display));
    if (std.mem.findScalar(u8, plain, '"') != null) try std.testing.expect(std.mem.findScalar(u8, display, '"') != null);
    try std.testing.expect(std.mem.find(u8, display, "&quot;") == null);
    try std.testing.expect(std.mem.find(u8, display, "&#x") == null);
}

test "SandboxConfigInvalid refusal keeps the plain config path for display" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bad_home_rel = "bad\x1b[31m\x07\n\"cfg";
    try tmp.dir.createDirPath(io_mod.getIo(), bad_home_rel ++ "/sandbox");
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = bad_home_rel ++ "/sandbox/config.json",
        .data = "{\"rules\":[{\"command\":\"ls\",\"runner\":\"sandbox\"}]}",
    });
    const bad_home = try io_mod.dirRealpathAlloc(arena, tmp.dir, bad_home_rel);
    const invalid = try sandbox_policy.load(std.testing.allocator, bad_home, "/Users/example", null);
    defer invalid.destroy();

    const texts = (try shellRunRefusalTexts(arena, invalid, "/Users/example", "ls", .{}, true)) orelse return error.TestExpectedRefusal;
    try std.testing.expect(std.mem.find(u8, texts.model, "bad&#x1b;[31m&#x07;&#x0a;&quot;cfg/sandbox/config.json") != null);
    try expectPlainDisplay(texts, "bad\x1b[31m\x07\n\"cfg/sandbox/config.json");
}

test "SandboxProviderUnavailable refusal keeps the plain provider name for display" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx_home = try sandboxTestHome(arena, tmp.dir, false);
    const unavailable = try loadSandboxTestPolicy(
        std.testing.allocator,
        tmp.dir,
        fx_home,
        "{\"provider\":[\"/no/such/bad\\u001b[31m\\u0007\\n\\\"prov\"],\"rules\":[{\"command\":\"ls\",\"runner\":\"remote\"}]}",
    );
    defer unavailable.destroy();

    const texts = (try shellRunRefusalTexts(arena, unavailable, "/Users/example", "ls", .{}, true)) orelse return error.TestExpectedRefusal;
    try std.testing.expect(std.mem.find(u8, texts.model, "the provider /no/such/bad&#x1b;[31m&#x07;&#x0a;&quot;prov is not an executable file") != null);
    try expectPlainDisplay(texts, "the provider /no/such/bad\x1b[31m\x07\n\"prov is not an executable file");
}

test "SandboxWorkspaceUnresolved refusal keeps the plain folder for display" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx_home = try sandboxTestHome(arena, tmp.dir, false);
    const policy = try builtinRemotePolicy(std.testing.allocator, tmp.dir, "fxhome/sandbox/config.json", fx_home);
    defer policy.destroy();

    const texts = (try shellRunRefusalTexts(arena, policy, "/Users/example/bad\x1b[31m\x07\n\"ws", "zig build test", .{ .runner = .remote }, true)) orelse return error.TestExpectedRefusal;
    try std.testing.expectEqualStrings(
        "fx did not run this command: the workspace folder /Users/example/bad&#x1b;[31m&#x07;&#x0a;&quot;ws could not be resolved: the file was not found",
        texts.model,
    );
    try expectPlainDisplay(texts, "the workspace folder /Users/example/bad\x1b[31m\x07\n\"ws could not be resolved: the file was not found");
}

test "SandboxStateUnavailable refusal keeps the plain state folder for display" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const home_rel = "home\x1b[31m\x07\n\"state";
    try tmp.dir.createDirPath(io_mod.getIo(), home_rel ++ "/sandbox/state");
    const fx_home = try io_mod.dirRealpathAlloc(arena, tmp.dir, home_rel);
    const policy = try builtinRemotePolicy(std.testing.allocator, tmp.dir, home_rel ++ "/sandbox/config.json", fx_home);
    defer policy.destroy();
    try tmp.dir.createDirPath(io_mod.getIo(), "repo");
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, "repo");
    const key = try sandbox_policy.repoKey(arena, "usr_1", root);
    // A regular file where the keyed folder must go makes its creation fail.
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = try arena.print("{s}/sandbox/state/{s}", .{ home_rel, key }), .data = "not a folder" });
    const state_path = try std.Io.Dir.path.join(arena, &.{ fx_home, "sandbox", "state", key });

    const texts = (try shellRunRefusalTexts(arena, policy, root, "zig build test", .{ .runner = .remote }, true)) orelse return error.TestExpectedRefusal;
    const encoded_path = try model_context_encoding.scalarAlloc(arena, state_path);
    try std.testing.expect(std.mem.find(u8, texts.model, encoded_path) != null);
    try expectPlainDisplay(texts, state_path);
}

test "a sandbox refusal with a clean outside value has no display text" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx_home = try sandboxTestHome(arena, tmp.dir, false);
    const unavailable = try loadSandboxTestPolicy(
        std.testing.allocator,
        tmp.dir,
        fx_home,
        "{\"provider\":[\"/no/such/fx-provider\"],\"rules\":[{\"command\":\"ls\",\"runner\":\"remote\"}]}",
    );
    defer unavailable.destroy();
    const provider_texts = (try shellRunRefusalTexts(arena, unavailable, "/Users/example", "ls", .{}, true)) orelse return error.TestExpectedRefusal;
    try std.testing.expect(std.mem.find(u8, provider_texts.model, "/no/such/fx-provider is not an executable file") != null);
    try std.testing.expect(provider_texts.display == null);

    const policy = try builtinRemotePolicy(std.testing.allocator, tmp.dir, "fxhome/sandbox/config.json", fx_home);
    defer policy.destroy();
    const workspace_texts = (try shellRunRefusalTexts(arena, policy, "/Users/example/work", "zig build test", .{ .runner = .remote }, true)) orelse return error.TestExpectedRefusal;
    try std.testing.expect(std.mem.find(u8, workspace_texts.model, "the workspace folder /Users/example/work could not be resolved") != null);
    try std.testing.expect(workspace_texts.display == null);
}

fn shellRunCall(arena: Allocator, command: []const u8, tty: bool) !ToolCall {
    return .{
        .id = "shell-run",
        .name = "shell",
        .arguments_json = try arena.print("{{\"action\":\"run\",\"command\":\"{s}\",\"tty\":{}}}", .{ command, tty }),
    };
}

fn runnerRunCall(arena: Allocator, command: []const u8, extra: []const u8) !ToolCall {
    return .{
        .id = "runner-run",
        .name = "shell",
        .arguments_json = try arena.print("{{\"action\":\"run\",\"command\":\"{s}\"{s}}}", .{ command, extra }),
    };
}

fn expectRunRefusal(input: Input, arena: Allocator, extra: []const u8, expected: ?[]const u8) !void {
    const refusal = try commandCallRefusal(input, arena, try runnerRunCall(arena, "ls", extra));
    if (expected) |text| {
        const pair = refusal orelse return error.TestExpectedEqual;
        try std.testing.expectEqualStrings(text, pair.model);
    } else {
        try std.testing.expect(refusal == null);
    }
}

test "a cwd is inside the workspace by path segments, not by string prefix" {
    try std.testing.expect(pathing.pathInside("/Users/example/repo", "/Users/example/repo"));
    try std.testing.expect(pathing.pathInside("/Users/example/repo", "/Users/example/repo/sub"));
    try std.testing.expect(pathing.pathInside("/Users/example/repo/", "/Users/example/repo/sub"));
    try std.testing.expect(!pathing.pathInside("/Users/example/repo", "/Users/example/repo2"));
    try std.testing.expect(!pathing.pathInside("/Users/example/repo", "/Users/example"));
    try std.testing.expect(pathing.pathInside("/", "/anywhere"));
}

test "a built-in remote run with no config is admitted, and gets no provider refusal" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx_home = try sandboxTestHome(arena, tmp.dir, false);
    const policy = try sandbox_policy.load(std.testing.allocator, fx_home, "/Users/example", null);
    defer policy.destroy();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.sandbox_policy = policy;
    // The cwd check resolves the workspace, so it must exist.
    input.workspace_root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");

    try expectRunRefusal(input, arena, ",\"runner\":\"remote\"", null);
    const remote = try runCommandContext(input, arena, try runnerRunCall(arena, "ls", ",\"runner\":\"remote\""));
    try std.testing.expectEqual(command_environment.Placement.remote, remote.placement);
    try std.testing.expect(launchlessRemote(remote));
    const local = try runCommandContext(input, arena, try runnerRunCall(arena, "ls", ",\"runner\":\"local\""));
    try std.testing.expect(!launchlessRemote(local));
}

test "a refused shell run leaves one trace line that names the reason, and never the command (LOG-01)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx_home = try sandboxTestHome(arena, tmp.dir, false);
    const policy = try sandbox_policy.load(std.testing.allocator, fx_home, "/Users/example", null);
    defer policy.destroy();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.sandbox_policy = policy;
    const root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(root);
    const trace_path = try std.Io.Dir.path.join(std.testing.allocator, &.{ root, "admission.log" });
    defer std.testing.allocator.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(std.testing.allocator, trace_path, "permission");

    const refusal = try commandCallRefusal(input, arena, try runnerRunCall(arena, "secret-marker-command", ",\"runner\":\"remote\",\"tty\":true"));
    const pair = refusal orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings(refusal_prefix ++ tty_sandbox_reason, pair.model);

    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer file.close(io_mod.getIo());
    const text = try io_mod.readFileToEnd(std.testing.allocator, &file, 8192);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.find(u8, text, "event=shell_refused site=admission") != null);
    try std.testing.expect(std.mem.find(u8, text, "secret-marker-command") == null);
}

test "a built-in remote tty run with no config is refused as a tty run, not as a missing provider" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx_home = try sandboxTestHome(arena, tmp.dir, false);
    const policy = try sandbox_policy.load(std.testing.allocator, fx_home, "/Users/example", null);
    defer policy.destroy();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.sandbox_policy = policy;

    try expectRunRefusal(input, arena, ",\"runner\":\"remote\",\"tty\":true", refusal_prefix ++ tty_sandbox_reason);
}

test "a runner request places the run, and a remote run refuses the fields that apply only here" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx_home = try sandboxTestHome(arena, tmp.dir, true);
    const config = try arena.print("{{\"provider\":[\"{s}/fake-cli\"]}}", .{fx_home});
    const policy = try loadSandboxTestPolicy(std.testing.allocator, tmp.dir, fx_home, config);
    defer policy.destroy();
    try tmp.dir.createDirPath(io_mod.getIo(), "repo/sub");
    try tmp.dir.createDirPath(io_mod.getIo(), "repo2");
    const repo = try io_mod.dirRealpathAlloc(arena, tmp.dir, "repo");
    const sub = try arena.print("{s}/sub", .{repo});
    const outside = try io_mod.dirRealpathAlloc(arena, tmp.dir, "repo2");
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.workspace_root = repo;
    input.sandbox_policy = policy;

    const remote = try runCommandContext(input, arena, try runnerRunCall(arena, "ls", ",\"runner\":\"remote\""));
    try std.testing.expectEqual(command_environment.Placement.remote, remote.placement);
    const local = try runCommandContext(input, arena, try runnerRunCall(arena, "ls", ",\"runner\":\"local\""));
    try std.testing.expectEqual(command_environment.Placement.local, local.placement);

    try expectRunRefusal(input, arena, ",\"runner\":\"remote\",\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/zsh\"},\"tty\":true,\"reload\":true", "shell applies only to local runs");
    // The shell drops a null placeholder shell before it runs, so it asks for no shell.
    try expectRunRefusal(input, arena, ",\"runner\":\"remote\",\"shell\":\"null\"", null);
    try expectRunRefusal(input, arena, ",\"runner\":\"remote\",\"reload\":true", "reload applies only to local runs");
    try expectRunRefusal(input, arena, ",\"runner\":\"remote\",\"profile\":\"user\"", "profile applies only to local runs");
    try expectRunRefusal(input, arena, ",\"runner\":\"remote\",\"tty\":true,\"reload\":true", "reload applies only to local runs");
    try expectRunRefusal(input, arena, ",\"runner\":\"remote\",\"tty\":true", refusal_prefix ++ tty_sandbox_reason);
    try expectRunRefusal(
        input,
        arena,
        try arena.print(",\"runner\":\"remote\",\"cwd\":\"{s}\"", .{outside}),
        try arena.print("{s}a remote run needs a cwd inside the workspace {s}.", .{ refusal_prefix, repo }),
    );
    try expectRunRefusal(input, arena, try arena.print(",\"runner\":\"remote\",\"cwd\":\"{s}\"", .{sub}), null);
    try expectRunRefusal(input, arena, ",\"runner\":\"local\",\"reload\":true,\"profile\":\"user\"", null);
}

test "a remote runner on a host without native tools is refused with E11 before any permission step (A4, E11)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx_home = try sandboxTestHome(arena, tmp.dir, true);
    const config = try arena.print("{{\"provider\":[\"{s}/fake-cli\"]}}", .{fx_home});
    const policy = try loadSandboxTestPolicy(std.testing.allocator, tmp.dir, fx_home, config);
    defer policy.destroy();
    try tmp.dir.createDirPath(io_mod.getIo(), "repo");
    const repo = try io_mod.dirRealpathAlloc(arena, tmp.dir, "repo");
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.workspace_root = repo;
    input.sandbox_policy = policy;
    var clean_shell = test_builtin_tools.shell;
    clean_shell.captured_command_host = .workspace_clean;
    const clean_tools = [_]tool_dispatch.Tool{clean_shell};
    input.tool_registry = .{ .tools = &clean_tools };

    const refusal = try commandCallRefusal(input, arena, try runnerRunCall(arena, "ls", ",\"runner\":\"remote\""));
    const pair = refusal orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings(
        "fx did not run this command: remote runners are not available in this host.",
        pair.model,
    );
}

test "shell placement follows the sandbox rules and leaves other commands local" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx_home = try sandboxTestHome(arena, tmp.dir, true);
    const config = try arena.print(
        "{{\"provider\":[\"{s}/fake-cli\"],\"profiles\":{{\"media\":[\"--gpu\"]}}," ++
            "\"rules\":[{{\"command\":\"zig build*\",\"runner\":\"remote\"}}," ++
            "{{\"command\":\"convert *\",\"runner\":\"isolated:media\"}}]}}",
        .{fx_home},
    );
    const policy = try loadSandboxTestPolicy(std.testing.allocator, tmp.dir, fx_home, config);
    defer policy.destroy();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.workspace_root = "/Users/example/repo";
    input.sandbox_policy = policy;

    const build = try runCommandContext(input, arena, try shellRunCall(arena, "zig build test", false));
    try std.testing.expectEqual(command_environment.Placement.remote, build.placement);
    try std.testing.expectEqual(@as(?[]const u8, null), build.placement_profile);
    const build_launch = build.sandbox orelse return error.TestExpectedLaunch;
    try std.testing.expectEqualStrings("/Users/example/repo", build_launch.workspace_root);

    const convert = try runCommandContext(input, arena, try shellRunCall(arena, "convert a.png b.jpg", false));
    try std.testing.expectEqual(command_environment.Placement.isolated, convert.placement);
    try std.testing.expectEqualStrings("media", convert.placement_profile.?);

    const local = try runCommandContext(input, arena, try shellRunCall(arena, "ls", false));
    try std.testing.expectEqual(command_environment.Placement.local, local.placement);
    try std.testing.expectEqual(@as(?[]const u8, null), local.placement_profile);
    try std.testing.expect(local.sandbox == null);
}

test "an invalid sandbox config refuses a local shell run with its diagnostic" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx_home = try sandboxTestHome(arena, tmp.dir, false);
    const policy = try loadSandboxTestPolicy(
        std.testing.allocator,
        tmp.dir,
        fx_home,
        "{\"rules\":[{\"command\":\"ls\",\"runner\":\"sandbox\"}]}",
    );
    defer policy.destroy();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.sandbox_policy = policy;

    const outcome = try requestPermissionOutcome(input, arena, try shellRunCall(arena, "ls", false), .ask, &.{});
    const text = outcome.tool_failure orelse return error.TestExpectedRefusal;
    try std.testing.expect(std.mem.startsWith(u8, text, refusal_prefix));
    try std.testing.expect(std.mem.find(u8, text, "rules[0].runner: unknown runner &quot;sandbox&quot;") != null);
    try std.testing.expect(std.mem.endsWith(
        u8,
        text,
        " Fix ~/.fx/sandbox/config.json, or turn off experimental.sandbox_execution.",
    ));
    try std.testing.expect(outcome.execution_authority == null);
}

test "a placed shell run is refused when its provider cannot run, and a local run is not" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx_home = try sandboxTestHome(arena, tmp.dir, false);
    const config = try arena.print(
        "{{\"provider\":[\"{s}/no-such-cli\"],\"rules\":[{{\"command\":\"zig build*\",\"runner\":\"remote\"}}]}}",
        .{fx_home},
    );
    const policy = try loadSandboxTestPolicy(std.testing.allocator, tmp.dir, fx_home, config);
    defer policy.destroy();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.sandbox_policy = policy;

    const placed = try requestPermissionOutcome(input, arena, try shellRunCall(arena, "zig build test", false), .ask, &.{});
    const text = placed.tool_failure orelse return error.TestExpectedRefusal;
    try std.testing.expect(std.mem.startsWith(u8, text, refusal_prefix ++ "the sandbox provider cannot be used: "));
    try std.testing.expect(std.mem.find(u8, text, "is not an executable file") != null);

    const local = try requestPermissionOutcome(input, arena, try shellRunCall(arena, "ls", false), .ask, &.{});
    try std.testing.expectEqual(@as(?[]const u8, null), local.tool_failure);
}

test "a tty shell run that the rules place in a sandbox is refused before any prompt" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx_home = try sandboxTestHome(arena, tmp.dir, true);
    const config = try arena.print(
        "{{\"provider\":[\"{s}/fake-cli\"],\"rules\":[{{\"command\":\"zig build*\",\"runner\":\"remote\"}}]}}",
        .{fx_home},
    );
    const policy = try loadSandboxTestPolicy(std.testing.allocator, tmp.dir, fx_home, config);
    defer policy.destroy();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.sandbox_policy = policy;

    const outcome = try requestPermissionOutcome(input, arena, try shellRunCall(arena, "zig build test", true), .ask, &.{});
    const text = outcome.tool_failure orelse return error.TestExpectedRefusal;
    try std.testing.expectEqualStrings(
        refusal_prefix ++ "a tty=true command cannot run in a sandbox. Run it without tty, or change the rule in ~/.fx/sandbox/config.json.",
        text,
    );
    try std.testing.expect(outcome.execution_authority == null);
}

test "without a sandbox policy every shell run stays local, as before" {
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.workspace_root = "/Users/example/repo";
    const call = try shellRunCall(arena, "zig build test", false);

    const context = try runCommandContext(input, arena, call);
    try std.testing.expectEqual(command_environment.Placement.local, context.placement);
    try std.testing.expectEqual(@as(?[]const u8, null), context.placement_profile);
    try std.testing.expect(context.sandbox == null);

    const outcome = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(?[]const u8, null), outcome.tool_failure);
}

test "a shell run keeps its approved placement only while the policy still gives it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx_home = try sandboxTestHome(arena, tmp.dir, true);
    const config = try arena.print(
        "{{\"provider\":[\"{s}/fake-cli\"],\"rules\":[{{\"command\":\"zig build*\",\"runner\":\"remote\"}}]}}",
        .{fx_home},
    );
    const policy = try loadSandboxTestPolicy(std.testing.allocator, tmp.dir, fx_home, config);
    defer policy.destroy();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.workspace_root = "/Users/example/repo";
    input.sandbox_policy = policy;

    const approved = try runCommandContext(input, arena, try shellRunCall(arena, "zig build test", false));
    const fingerprint = command_admission.AdmissionFingerprint.init(approved);
    var unplaced = approved;
    unplaced.placement = .local;
    unplaced.placement_profile = null;
    unplaced.sandbox = null;

    const same = (try placementAsApproved(policy, arena, input.workspace_root, fingerprint, unplaced, true, null)) orelse
        return error.TestExpectedPlacement;
    try std.testing.expectEqual(command_environment.Placement.remote, same.placement);
    try std.testing.expect(same.sandbox != null);

    // Sandbox execution turned off after approval: the run is refused, not run here.
    try std.testing.expect((try placementAsApproved(null, arena, input.workspace_root, fingerprint, unplaced, true, null)) == null);
}

test "a run keeps its approved placement when its cwd resolves to another path" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // On macOS /tmp resolves to /private/tmp, so the run's cwd can differ
    // from the one admission saw; the router checks the rest of the context.
    const approved: command_admission.CommandContext = .{
        .command = "sleep 2; printf done",
        .resolved_cwd = "/tmp",
        .target_os = builtin.target.os.tag,
    };
    var run = approved;
    run.resolved_cwd = "/private/tmp";

    const kept = (try placementAsApproved(null, arena, "/tmp", .init(approved), run, true, null)) orelse
        return error.TestExpectedPlacement;
    try std.testing.expectEqual(command_environment.Placement.local, kept.placement);
    try std.testing.expectEqualStrings("/private/tmp", kept.resolved_cwd);
}

test "runCommandPlacement returns the policy placement for shell runs and null for other calls" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx_home = try sandboxTestHome(arena, tmp.dir, true);
    const config = try arena.print(
        "{{\"provider\":[\"{s}/fake-cli\"],\"rules\":[{{\"command\":\"uname*\",\"runner\":\"remote\"}},{{\"command\":\"convert*\",\"runner\":\"isolated\"}}]}}",
        .{fx_home},
    );
    const policy = try loadSandboxTestPolicy(std.testing.allocator, tmp.dir, fx_home, config);
    defer policy.destroy();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.workspace_root = "/Users/example/repo";
    input.sandbox_policy = policy;

    const remote_call = try shellRunCall(arena, "uname -a", false);
    const isolated_call = try shellRunCall(arena, "convert a.png b.jpg", false);
    const local_call = try shellRunCall(arena, "echo ok", false);
    const interact_call = ToolCall{ .id = "interact", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"s1\"}" };

    try std.testing.expectEqual(@as(?types.CommandPlacement, .remote), try runCommandPlacement(input, arena, remote_call));
    try std.testing.expectEqual(@as(?types.CommandPlacement, .isolated), try runCommandPlacement(input, arena, isolated_call));
    try std.testing.expectEqual(@as(?types.CommandPlacement, .local), try runCommandPlacement(input, arena, local_call));
    try std.testing.expectEqual(@as(?types.CommandPlacement, null), try runCommandPlacement(input, arena, interact_call));
    input.sandbox_policy = null;
    try std.testing.expectEqual(@as(?types.CommandPlacement, .local), try runCommandPlacement(input, arena, remote_call));
}

test "a review gets a reader for stored answers only when a result store exists" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    try std.testing.expect((try storedResultsFor(input, arena_state.allocator())) == null);
    input.review_result_store = .{ .result_dir = "/tmp/fx-review-result-store" };
    try std.testing.expect((try storedResultsFor(input, arena_state.allocator())) != null);
}

fn retargetWorkspaceFixture(alloc: Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    try tmp.dir.createDirPath(std.testing.io, "workspace/a");
    try tmp.dir.createDirPath(std.testing.io, "workspace/b");
    try tmp.dir.symLink(std.testing.io, "a", "workspace/link", .{ .is_directory = true });
    return io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
}

fn retargetWorkspaceLink(tmp: *std.testing.TmpDir) !void {
    try tmp.dir.deleteFile(std.testing.io, "workspace/link");
    try tmp.dir.symLink(std.testing.io, "b", "workspace/link", .{ .is_directory = true });
}

test "a once approval of a/ never covers b/ after a looser-policy recheck (yolo then ask)" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try retargetWorkspaceFixture(alloc, &tmp);
    defer alloc.free(workspace);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var recording = RecordingPrompter{ .decision = .once };
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.workspace_root = workspace;
    input.permission_prompter = recording.prompter();
    const call: ToolCall = .{
        .id = "retarget-write",
        .name = "write_file",
        .arguments_json = try arena.print("{{\"path\":\"{s}/link/note.txt\",\"content\":\"x\\n\"}}", .{workspace}),
    };
    const initial = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    try retargetWorkspaceLink(&tmp);
    const first = try revalidateLiveActionPermissionOutcome(input, arena, call, .yolo, &.{}, initial.execution_authority.?, initial.human_approval);
    try std.testing.expect(!first.decision.isDenied());
    const second = try revalidateLiveActionPermissionOutcome(input, arena, call, .ask, &.{}, first.execution_authority.?, first.human_approval);
    _ = second;
    // The person approved only workspace/a/note.txt; b/note.txt in ask mode must ask again.
    try std.testing.expectEqual(@as(usize, 2), recording.calls);
}

test "no-op write under a read ask rule keeps once approval across one recheck" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var f = try tmp.dir.createFile(std.testing.io, "secret.txt", .{});
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, "same\n");
    }
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var recording = RecordingPrompter{ .decision = .once };
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.workspace_root = workspace;
    input.permission_prompter = recording.personPrompter();
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("read_file"),
        .pattern = @constCast("*"),
        .action = .ask,
    }};
    input.permission_rules = .{ .rules = &rules };
    const call: ToolCall = .{
        .id = "noop-read-ask",
        .name = "write_file",
        .arguments_json = try arena.print("{{\"path\":\"{s}/secret.txt\",\"content\":\"same\\n\"}}", .{workspace}),
    };
    const initial = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    const first = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .ask,
        &.{},
        initial.execution_authority.?,
        initial.human_approval,
    );
    try std.testing.expect(!first.decision.isDenied());
    try std.testing.expectEqual(ToolPermissionDecision.once, first.decision);
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
}

test "the review request carries the environment a shell command runs in" {
    // serializeEvidence can describe only the environment this request hands
    // it, so the wiring is pinned here: each profile reaches the reviewer as
    // the same environment, with the same shell, that the command runs in.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    const input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    for ([_][]const u8{ "user", "clean" }) |profile| {
        const call: ToolCall = .{
            .id = "test-review",
            .name = "shell",
            .arguments_json = try arena.print(
                "{{\"action\":\"run\",\"command\":\"git status\",\"profile\":\"{s}\"}}",
                .{profile},
            ),
        };
        const context = try runCommandContext(input, arena, call);
        const request = try reviewRequestForCall(input, arena, call, &.{}, false, null);
        const command = switch (request.action) {
            .command => |value| value,
            else => return error.TestExpectedCommandAction,
        };
        try std.testing.expectEqualStrings(profile, @tagName(command.environment));
        try std.testing.expect(command.environment.eql(context.environment));
        switch (command.environment) {
            .user, .clean => |path| try std.testing.expect(std.Io.Dir.path.isAbsolute(path)),
            .legacy, .workspace_clean => return error.TestExpectedShellRoute,
        }
    }
}

const SequencePrompter = struct {
    decisions: []const ToolPermissionDecision,
    calls: usize = 0,
    intents: [4]?file_mutation_contract.FileApprovalIntent = .{ null, null, null, null },

    fn request(
        raw: *anyopaque,
        alloc: Allocator,
        req: permission_request.PermissionRequest,
        _: ToolCall,
        _: ?*const diff_mod.FileReview,
        _: ?[]const PermissionGrant,
    ) anyerror!permission_request.OwnedPermissionResponse {
        const self: *@This() = @ptrCast(@alignCast(raw));
        const idx = @min(self.calls, self.decisions.len - 1);
        if (req.file) |f| {
            if (self.calls < self.intents.len) self.intents[self.calls] = f.intent;
        }
        self.calls += 1;
        return permission_request.OwnedPermissionResponse.init(alloc, self.decisions[idx], null);
    }

    fn prompter(self: *@This()) permission_prompter.Prompter {
        return .{ .context = @ptrCast(self), .request_fn = request, .person_answers = true };
    }
};

test "U1: reprompt answering once after earlier always keeps once and does not offer always" {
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

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var seq = SequencePrompter{ .decisions = &.{ .always, .once } };
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.workspace_root = workspace;
    input.permission_prompter = seq.prompter();
    const call: ToolCall = .{
        .id = "u1-reprompt-once",
        .name = "write_file",
        .arguments_json = try arena.print("{{\"path\":\"{s}/link/note.txt\",\"content\":\"x\\n\"}}", .{workspace}),
    };

    const initial = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), seq.calls);
    try std.testing.expectEqual(ToolPermissionDecision.always, initial.decision);

    try tmp.dir.deleteFile(std.testing.io, "workspace/link");
    try tmp.dir.symLink(std.testing.io, ext_b, "workspace/link", .{ .is_directory = true });

    const recheck = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .ask,
        &.{},
        initial.execution_authority.?,
        initial.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 2), seq.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, recheck.decision);
    try std.testing.expectEqual(@TypeOf(recheck.human_approval.kind).once, recheck.human_approval.kind);
    const file_auth = recheck.execution_authority.?.file_mutation;
    try std.testing.expect(file_auth.approved_once_grants.len > 0);
    try std.testing.expect(std.mem.startsWith(u8, file_auth.approved_once_grants[0].target_path, ext_b));
}

test "U2: reprompt answering always after earlier once keeps always and drops stale a grants" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try retargetWorkspaceFixture(alloc, &tmp);
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var seq = SequencePrompter{ .decisions = &.{ .once, .always, .deny } };
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.workspace_root = workspace;
    input.permission_prompter = seq.prompter();
    const call: ToolCall = .{
        .id = "u2-reprompt-always",
        .name = "write_file",
        .arguments_json = try arena.print("{{\"path\":\"{s}/link/note.txt\",\"content\":\"x\\n\"}}", .{workspace}),
    };

    const initial = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), seq.calls);
    try retargetWorkspaceLink(&tmp);

    const first = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .ask,
        &.{},
        initial.execution_authority.?,
        initial.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 2), seq.calls);
    try std.testing.expectEqual(ToolPermissionDecision.always, first.decision);
    try std.testing.expectEqual(@TypeOf(first.human_approval.kind).always, first.human_approval.kind);
    const file_auth = first.execution_authority.?.file_mutation;
    try std.testing.expect(file_auth.grant_offer != null);
    const b_note = try std.Io.Dir.path.join(arena, &.{ workspace, "b", "note.txt" });
    try std.testing.expect(permissions.sessionGrantAllowed(file_auth.grant_offer.?.grants, "write_file", b_note));
    try std.testing.expectEqual(@as(usize, 0), file_auth.approved_once_grants.len);

    const second = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .ask,
        &.{},
        first.execution_authority.?,
        first.human_approval,
    );
    try std.testing.expectEqual(ToolPermissionDecision.always, second.decision);
    try std.testing.expectEqual(@as(usize, 2), seq.calls);
}

test "U3: reprompted command after a shell refresh keeps the fresh shell_epoch" {
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var seq = SequencePrompter{ .decisions = &.{ .once, .once } };
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.permission_prompter = seq.prompter();
    const call: ToolCall = .{
        .id = "u3-shell-epoch",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf approved > marker.txt\"}",
    };

    const initial = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), seq.calls);
    const initial_epoch = initial.human_approval.shell_epoch;

    const owner = shell_snapshot.processOwner();
    owner.markDirty(.user_reload);

    const recheck = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .ask,
        &.{},
        initial.execution_authority.?,
        initial.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 2), seq.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, recheck.decision);
    try std.testing.expect(recheck.human_approval.shell_epoch > initial_epoch);
    try std.testing.expectEqual(owner.approvalEpoch(), recheck.human_approval.shell_epoch);
}

const ExternalRetargetFixture = struct {
    tmp: std.testing.TmpDir,
    workspace: []u8,
    ext_a: []u8,
    ext_b: []u8,

    fn init(alloc: Allocator, existing_ext_b_files: []const []const u8) !ExternalRetargetFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(std.testing.io, "workspace");
        try tmp.dir.createDirPath(std.testing.io, "ext_a");
        try tmp.dir.createDirPath(std.testing.io, "ext_b");
        for (existing_ext_b_files) |sub_path| {
            try tmp.dir.writeFile(std.testing.io, .{ .sub_path = sub_path, .data = "existing\n" });
        }
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        errdefer alloc.free(workspace);
        const ext_a = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "ext_a");
        errdefer alloc.free(ext_a);
        const ext_b = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "ext_b");
        errdefer alloc.free(ext_b);
        try tmp.dir.symLink(std.testing.io, ext_a, "workspace/link", .{ .is_directory = true });
        return .{ .tmp = tmp, .workspace = workspace, .ext_a = ext_a, .ext_b = ext_b };
    }

    fn deinit(self: *ExternalRetargetFixture, alloc: Allocator) void {
        alloc.free(self.ext_b);
        alloc.free(self.ext_a);
        alloc.free(self.workspace);
        self.tmp.cleanup();
    }

    fn retargetToB(self: *ExternalRetargetFixture) !void {
        try self.tmp.dir.deleteFile(std.testing.io, "workspace/link");
        try self.tmp.dir.symLink(std.testing.io, self.ext_b, "workspace/link", .{ .is_directory = true });
    }

    fn writeNoteCall(self: *const ExternalRetargetFixture, arena: Allocator, id: []const u8) !ToolCall {
        return .{
            .id = id,
            .name = "write_file",
            .arguments_json = try arena.print("{{\"path\":\"{s}/link/note.txt\",\"content\":\"x\\n\"}}", .{self.workspace}),
        };
    }
};

test "B1850 U1: always on ext_a retargeted to new ext_b file in auto keeps ext_a offer and does not allow ext_b" {
    const alloc = std.testing.allocator;
    var fx = try ExternalRetargetFixture.init(alloc, &.{});
    defer fx.deinit(alloc);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var clear = FakeAutoClassifier{};
    var seq = SequencePrompter{ .decisions = &.{ .always, .deny } };
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.withOverride(@ptrCast(&clear), FakeAutoClassifier.classify));
    input.workspace_root = fx.workspace;
    input.permission_prompter = seq.prompter();
    const call = try fx.writeNoteCall(arena, "b1850-u1-auto-new-file");

    const initial = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), seq.calls);
    try std.testing.expectEqual(ToolPermissionDecision.always, initial.decision);

    try fx.retargetToB();

    const auto_recheck = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .auto,
        &.{},
        initial.execution_authority.?,
        initial.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 1), clear.calls);
    try std.testing.expectEqual(@as(usize, 1), seq.calls);
    const offer = auto_recheck.execution_authority.?.file_mutation.grant_offer.?;
    const ext_a_other = try std.Io.Dir.path.join(arena, &.{ fx.ext_a, "other.txt" });
    const ext_b_other = try std.Io.Dir.path.join(arena, &.{ fx.ext_b, "other.txt" });
    try std.testing.expect(permissions.sessionGrantAllowed(offer.grants, "write_file", ext_a_other));
    try std.testing.expect(!permissions.sessionGrantAllowed(offer.grants, "write_file", ext_b_other));

    const back_to_ask = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .ask,
        &.{},
        auto_recheck.execution_authority.?,
        auto_recheck.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 2), seq.calls);
    try std.testing.expect(back_to_ask.decision.isDenied());
}

test "B1850 U2: always on ext_a retargeted to existing ext_b file cleared by auto classifier keeps ext_a offer" {
    const alloc = std.testing.allocator;
    var fx = try ExternalRetargetFixture.init(alloc, &.{"ext_b/note.txt"});
    defer fx.deinit(alloc);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var clear = FakeAutoClassifier{};
    var seq = SequencePrompter{ .decisions = &.{ .always, .deny } };
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.withOverride(@ptrCast(&clear), FakeAutoClassifier.classify));
    input.workspace_root = fx.workspace;
    input.permission_prompter = seq.prompter();
    const call = try fx.writeNoteCall(arena, "b1850-u2-auto-classifier");

    const initial = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), seq.calls);
    try std.testing.expectEqual(ToolPermissionDecision.always, initial.decision);

    try fx.retargetToB();

    const auto_recheck = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .auto,
        &.{},
        initial.execution_authority.?,
        initial.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 1), clear.calls);
    try std.testing.expectEqual(@as(usize, 1), seq.calls);
    const offer = auto_recheck.execution_authority.?.file_mutation.grant_offer.?;
    const ext_a_other = try std.Io.Dir.path.join(arena, &.{ fx.ext_a, "other.txt" });
    const ext_b_other = try std.Io.Dir.path.join(arena, &.{ fx.ext_b, "other.txt" });
    try std.testing.expect(permissions.sessionGrantAllowed(offer.grants, "write_file", ext_a_other));
    try std.testing.expect(!permissions.sessionGrantAllowed(offer.grants, "write_file", ext_b_other));
}

test "B1850 U3: ask reprompt on retarget answered always keeps its fresh offer" {
    const alloc = std.testing.allocator;
    var fx = try ExternalRetargetFixture.init(alloc, &.{});
    defer fx.deinit(alloc);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var seq = SequencePrompter{ .decisions = &.{ .always, .always } };
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.workspace_root = fx.workspace;
    input.permission_prompter = seq.prompter();
    const call = try fx.writeNoteCall(arena, "b1850-u3-ask-reprompt-always");

    const initial = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), seq.calls);

    try fx.retargetToB();

    const recheck = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .ask,
        &.{},
        initial.execution_authority.?,
        initial.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 2), seq.calls);
    try std.testing.expectEqual(ToolPermissionDecision.always, recheck.decision);
    try std.testing.expectEqual(@TypeOf(recheck.human_approval.kind).always, recheck.human_approval.kind);
    const offer = recheck.execution_authority.?.file_mutation.grant_offer.?;
    const ext_a_other = try std.Io.Dir.path.join(arena, &.{ fx.ext_a, "other.txt" });
    const ext_b_other = try std.Io.Dir.path.join(arena, &.{ fx.ext_b, "other.txt" });
    try std.testing.expect(permissions.sessionGrantAllowed(offer.grants, "write_file", ext_b_other));
    try std.testing.expect(!permissions.sessionGrantAllowed(offer.grants, "write_file", ext_a_other));
}

test "B1796 U1: once on ext_a retargeted to new ext_b file in auto keeps ext_a offer and does not allow ext_b" {
    const alloc = std.testing.allocator;
    var fx = try ExternalRetargetFixture.init(alloc, &.{});
    defer fx.deinit(alloc);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var clear = FakeAutoClassifier{};
    var seq = SequencePrompter{ .decisions = &.{ .once, .deny } };
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.withOverride(@ptrCast(&clear), FakeAutoClassifier.classify));
    input.workspace_root = fx.workspace;
    input.permission_prompter = seq.prompter();
    const call = try fx.writeNoteCall(arena, "b1796-u1-once-auto-new-file");

    const initial = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), seq.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, initial.decision);

    try fx.retargetToB();

    const auto_recheck = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .auto,
        &.{},
        initial.execution_authority.?,
        initial.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 1), clear.calls);
    try std.testing.expectEqual(@as(usize, 1), seq.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, auto_recheck.decision);
    const file_auth = auto_recheck.execution_authority.?.file_mutation;
    const offer = file_auth.grant_offer.?;
    const ext_a_other = try std.Io.Dir.path.join(arena, &.{ fx.ext_a, "other.txt" });
    const ext_b_other = try std.Io.Dir.path.join(arena, &.{ fx.ext_b, "other.txt" });
    try std.testing.expect(permissions.sessionGrantAllowed(offer.grants, "write_file", ext_a_other));
    try std.testing.expect(!permissions.sessionGrantAllowed(offer.grants, "write_file", ext_b_other));
    const ext_a_note = try std.Io.Dir.path.join(arena, &.{ fx.ext_a, "note.txt" });
    const ext_b_note = try std.Io.Dir.path.join(arena, &.{ fx.ext_b, "note.txt" });
    try std.testing.expect(permissions.sessionGrantAllowed(file_auth.approved_once_grants, "write_file", ext_a_note));
    try std.testing.expect(!permissions.sessionGrantAllowed(file_auth.approved_once_grants, "write_file", ext_b_note));
}

test "B1796 U2: once on ext_a retargeted to existing ext_b file cleared by auto classifier keeps ext_a offer" {
    const alloc = std.testing.allocator;
    var fx = try ExternalRetargetFixture.init(alloc, &.{"ext_b/note.txt"});
    defer fx.deinit(alloc);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var clear = FakeAutoClassifier{};
    var seq = SequencePrompter{ .decisions = &.{ .once, .deny } };
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.withOverride(@ptrCast(&clear), FakeAutoClassifier.classify));
    input.workspace_root = fx.workspace;
    input.permission_prompter = seq.prompter();
    const call = try fx.writeNoteCall(arena, "b1796-u2-once-auto-classifier");

    const initial = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), seq.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, initial.decision);

    try fx.retargetToB();

    const auto_recheck = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .auto,
        &.{},
        initial.execution_authority.?,
        initial.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 1), clear.calls);
    try std.testing.expectEqual(@as(usize, 1), seq.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, auto_recheck.decision);
    const file_auth = auto_recheck.execution_authority.?.file_mutation;
    const offer = file_auth.grant_offer.?;
    const ext_a_other = try std.Io.Dir.path.join(arena, &.{ fx.ext_a, "other.txt" });
    const ext_b_other = try std.Io.Dir.path.join(arena, &.{ fx.ext_b, "other.txt" });
    try std.testing.expect(permissions.sessionGrantAllowed(offer.grants, "write_file", ext_a_other));
    try std.testing.expect(!permissions.sessionGrantAllowed(offer.grants, "write_file", ext_b_other));
}

test "1795_U1: external no-op write under read ask rule keeps once across recheck with exact read grant only" {
    const alloc = std.testing.allocator;
    var fx = try ExternalNoopFixture.init(alloc);
    defer fx.deinit(alloc);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var seq = SequencePrompter{ .decisions = &.{ .once, .deny } };
    const input = fx.input(&worker, &seq);
    const call = try writeNoopCall(arena, "1795-u1", fx.secret_path);

    const initial = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), seq.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, initial.decision);
    const initial_auth = initial.execution_authority.?.file_mutation;
    try std.testing.expect(initial_auth.read_disclosure_required);
    try std.testing.expectEqual(@as(usize, 1), initial_auth.grant_offer.?.grants.len);
    try std.testing.expectEqualStrings("edit", initial_auth.grant_offer.?.grants[0].tool_name);

    const recheck = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .ask,
        &.{},
        initial.execution_authority.?,
        initial.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 1), seq.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, recheck.decision);
    const once_grants = recheck.execution_authority.?.file_mutation.approved_once_grants;
    var read_count: usize = 0;
    for (once_grants) |grant| {
        if (std.mem.eql(u8, grant.tool_name, "read")) {
            try std.testing.expectEqualStrings(fx.secret_path, grant.target_path);
            read_count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), read_count);
}

test "1795_U2: external changing write under read ask rule adds no read grant" {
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

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var seq = SequencePrompter{ .decisions = &.{ .once, .deny } };
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.workspace_root = workspace;
    input.permission_prompter = seq.prompter();
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("read_file"),
        .pattern = @constCast("*"),
        .action = .ask,
    }};
    input.permission_rules = .{ .rules = &rules };
    const call: ToolCall = .{
        .id = "1795-u2",
        .name = "write_file",
        .arguments_json = try arena.print("{{\"path\":\"{s}\",\"content\":\"changed\\n\"}}", .{secret_path}),
    };

    const initial = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), seq.calls);
    const initial_auth = initial.execution_authority.?.file_mutation;
    try std.testing.expect(initial_auth.approval_intent == .mutation);
    try std.testing.expectEqual(@as(usize, 2), initial_auth.approved_once_grants.len);
    for (initial_auth.approved_once_grants) |grant| {
        try std.testing.expectEqualStrings("edit", grant.tool_name);
    }

    const recheck = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .ask,
        &.{},
        initial.execution_authority.?,
        initial.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 1), seq.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, recheck.decision);
    for (recheck.execution_authority.?.file_mutation.approved_once_grants) |grant| {
        try std.testing.expectEqualStrings("edit", grant.tool_name);
    }
}

const ExternalNoopFixture = struct {
    tmp: std.testing.TmpDir,
    workspace: []u8,
    external: []u8,
    ext_b: ?[]u8 = null,
    secret_path: []u8,
    link_path: ?[]u8 = null,
    rules: [1]types.PermissionRule,

    fn init(alloc: Allocator) !ExternalNoopFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(std.testing.io, "workspace");
        try tmp.dir.createDirPath(std.testing.io, "external");
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "external/secret.txt", .data = "same\n" });
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        errdefer alloc.free(workspace);
        const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
        errdefer alloc.free(external);
        const secret_path = try std.Io.Dir.path.join(alloc, &.{ external, "secret.txt" });
        errdefer alloc.free(secret_path);
        return .{
            .tmp = tmp,
            .workspace = workspace,
            .external = external,
            .secret_path = secret_path,
            .rules = .{.{
                .permission = @constCast("read_file"),
                .pattern = @constCast("*"),
                .action = .ask,
            }},
        };
    }

    fn initWithRetarget(alloc: Allocator) !ExternalNoopFixture {
        var fx = try init(alloc);
        errdefer fx.deinit(alloc);
        try fx.tmp.dir.createDirPath(std.testing.io, "ext_b");
        try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ext_b/secret.txt", .data = "same\n" });
        fx.ext_b = try io_mod.dirRealpathAlloc(alloc, fx.tmp.dir, "ext_b");
        try fx.tmp.dir.symLink(std.testing.io, fx.external, "workspace/link", .{ .is_directory = true });
        fx.link_path = try std.Io.Dir.path.join(alloc, &.{ fx.workspace, "link", "secret.txt" });
        return fx;
    }

    fn deinit(self: *ExternalNoopFixture, alloc: Allocator) void {
        if (self.link_path) |path| alloc.free(path);
        alloc.free(self.secret_path);
        if (self.ext_b) |path| alloc.free(path);
        alloc.free(self.external);
        alloc.free(self.workspace);
        self.tmp.cleanup();
    }

    fn input(self: *ExternalNoopFixture, worker: *WorkerRuntime, seq: *SequencePrompter) Input {
        var result = testInputWithClassifier(worker, permission_auto_classifier.Classifier.disabled());
        result.workspace_root = self.workspace;
        result.permission_prompter = seq.prompter();
        result.permission_rules = .{ .rules = &self.rules };
        return result;
    }

    fn overwriteSecret(self: *ExternalNoopFixture, data: []const u8) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "external/secret.txt", .data = data });
    }

    fn retargetToB(self: *ExternalNoopFixture) !void {
        try self.tmp.dir.deleteFile(std.testing.io, "workspace/link");
        try self.tmp.dir.symLink(std.testing.io, self.ext_b.?, "workspace/link", .{ .is_directory = true });
    }
};

fn writeNoopCall(arena: Allocator, id: []const u8, path: []const u8) !ToolCall {
    return .{
        .id = id,
        .name = "write_file",
        .arguments_json = try arena.print("{{\"path\":\"{s}\",\"content\":\"same\\n\"}}", .{path}),
    };
}

test "1795_U3: external no-op write answered always keeps lasting grant unchanged without read" {
    const alloc = std.testing.allocator;
    var fx = try ExternalNoopFixture.init(alloc);
    defer fx.deinit(alloc);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var seq = SequencePrompter{ .decisions = &.{ .always, .deny } };
    const input = fx.input(&worker, &seq);
    const call = try writeNoopCall(arena, "1795-u3", fx.secret_path);

    const initial = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), seq.calls);
    try std.testing.expectEqual(ToolPermissionDecision.always, initial.decision);
    const initial_auth = initial.execution_authority.?.file_mutation;
    try std.testing.expectEqual(@as(usize, 0), initial_auth.approved_once_grants.len);
    const offer_grants = initial_auth.grant_offer.?.grants;
    try std.testing.expectEqual(@as(usize, 1), offer_grants.len);
    try std.testing.expectEqualStrings("edit", offer_grants[0].tool_name);

    const recheck = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .ask,
        &.{},
        initial.execution_authority.?,
        initial.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 1), seq.calls);
    try std.testing.expectEqual(ToolPermissionDecision.always, recheck.decision);
    const recheck_offer = recheck.execution_authority.?.file_mutation.grant_offer.?.grants;
    try std.testing.expectEqual(@as(usize, 1), recheck_offer.len);
    try std.testing.expectEqualStrings("edit", recheck_offer[0].tool_name);
}

test "1998_U1: reveal-once on external no-op write keeps no edit grant and reprompts if file changes on disk" {
    const alloc = std.testing.allocator;
    var fx = try ExternalNoopFixture.init(alloc);
    defer fx.deinit(alloc);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var seq = SequencePrompter{ .decisions = &.{ .once, .deny } };
    const input = fx.input(&worker, &seq);
    const call = try writeNoopCall(arena, "1998-u1", fx.secret_path);

    const initial = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), seq.calls);
    try std.testing.expectEqual(@as(?file_mutation_contract.FileApprovalIntent, .equality_disclosure), seq.intents[0]);
    const initial_auth = initial.execution_authority.?.file_mutation;
    for (initial_auth.approved_once_grants) |grant| {
        try std.testing.expect(!std.mem.eql(u8, grant.tool_name, "edit"));
        try std.testing.expectEqualStrings("read", grant.tool_name);
        try std.testing.expectEqualStrings(fx.secret_path, grant.target_path);
    }

    // Disk content changes before revalidation: now write_file would overwrite, so it must ask again.
    try fx.overwriteSecret("different\n");
    const recheck = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .ask,
        &.{},
        initial.execution_authority.?,
        initial.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 2), seq.calls);
    try std.testing.expectEqual(@as(?file_mutation_contract.FileApprovalIntent, .mutation), seq.intents[1]);
    try std.testing.expect(recheck.decision.isDenied());
}

test "1998_U2: always on external no-op write survives two rechecks without read in grant_offer and reprompts on retarget" {
    const alloc = std.testing.allocator;
    var fx = try ExternalNoopFixture.initWithRetarget(alloc);
    defer fx.deinit(alloc);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var seq = SequencePrompter{ .decisions = &.{ .always, .deny } };
    const input = fx.input(&worker, &seq);
    const call = try writeNoopCall(arena, "1998-u2", fx.link_path.?);

    const initial = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), seq.calls);
    try std.testing.expectEqual(ToolPermissionDecision.always, initial.decision);

    const r1 = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .ask,
        &.{},
        initial.execution_authority.?,
        initial.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 1), seq.calls);
    try std.testing.expectEqual(ToolPermissionDecision.always, r1.decision);
    try std.testing.expectEqual(@TypeOf(r1.human_approval.kind).always, r1.human_approval.kind);

    const r2 = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .ask,
        &.{},
        r1.execution_authority.?,
        r1.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 1), seq.calls);
    try std.testing.expectEqual(ToolPermissionDecision.always, r2.decision);
    const offer_grants = r2.execution_authority.?.file_mutation.grant_offer.?.grants;
    try std.testing.expectEqual(@as(usize, 1), offer_grants.len);
    try std.testing.expectEqualStrings("edit", offer_grants[0].tool_name);
    try std.testing.expect(!permissions.sessionGrantAllowed(offer_grants, "read_file", fx.secret_path));
    const always_read = r2.execution_authority.?.file_mutation.approved_always_read_grants;
    try std.testing.expectEqual(@as(usize, 1), always_read.len);
    try std.testing.expectEqualStrings("read", always_read[0].tool_name);
    try std.testing.expectEqualStrings(fx.secret_path, always_read[0].target_path);

    // Retarget directory symlink to another external directory: must prompt again.
    try fx.retargetToB();
    const r3 = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .ask,
        &.{},
        r2.execution_authority.?,
        r2.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 2), seq.calls);
    try std.testing.expect(r3.decision.isDenied());
}

test "remote runner cwd refusal encodes control bytes and quotes in workspace_root and leaves plain roots unchanged" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx_home = try sandboxTestHome(arena, tmp.dir, true);
    const config = try arena.print("{{\"provider\":[\"{s}/fake-cli\"]}}", .{fx_home});
    const policy = try loadSandboxTestPolicy(std.testing.allocator, tmp.dir, fx_home, config);
    defer policy.destroy();

    try tmp.dir.createDirPath(io_mod.getIo(), "bad\x1b[31m\x07\n\"ws");
    try tmp.dir.createDirPath(io_mod.getIo(), "plain-ws");
    try tmp.dir.createDirPath(io_mod.getIo(), "outside");
    const bad_repo = try io_mod.dirRealpathAlloc(arena, tmp.dir, "bad\x1b[31m\x07\n\"ws");
    const plain_repo = try io_mod.dirRealpathAlloc(arena, tmp.dir, "plain-ws");
    const outside = try io_mod.dirRealpathAlloc(arena, tmp.dir, "outside");

    const encoded_refusal = ((try shellRunRefusalTexts(
        arena,
        policy,
        bad_repo,
        "ls",
        .{ .runner = .remote, .cwd = outside },
        true,
    )) orelse return error.TestExpectedRefusal).model;
    try std.testing.expect(std.mem.startsWith(u8, encoded_refusal, refusal_prefix ++ "a remote run needs a cwd inside the workspace "));
    try std.testing.expect(std.mem.findScalar(u8, encoded_refusal, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, encoded_refusal, 0x07) == null);
    try std.testing.expect(std.mem.findScalar(u8, encoded_refusal, '\n') == null);
    try std.testing.expect(std.mem.findScalar(u8, encoded_refusal, '"') == null);
    try std.testing.expect(std.mem.find(u8, encoded_refusal, "bad&#x1b;[31m&#x07;&#x0a;&quot;ws.") != null);

    const plain_refusal = ((try shellRunRefusalTexts(
        arena,
        policy,
        plain_repo,
        "ls",
        .{ .runner = .remote, .cwd = outside },
        true,
    )) orelse return error.TestExpectedRefusal).model;
    try std.testing.expectEqualStrings(
        try arena.print("{s}a remote run needs a cwd inside the workspace {s}.", .{ refusal_prefix, plain_repo }),
        plain_refusal,
    );
}

test "remote cwd refusal display writes control bytes in workspace_root as visible escapes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx_home = try sandboxTestHome(arena, tmp.dir, true);
    const config = try arena.print("{{\"provider\":[\"{s}/fake-cli\"]}}", .{fx_home});
    const policy = try loadSandboxTestPolicy(std.testing.allocator, tmp.dir, fx_home, config);
    defer policy.destroy();

    try tmp.dir.createDirPath(io_mod.getIo(), "bad\x1b[31m\x07\n\"ws");
    try tmp.dir.createDirPath(io_mod.getIo(), "outside");
    const bad_repo = try io_mod.dirRealpathAlloc(arena, tmp.dir, "bad\x1b[31m\x07\n\"ws");
    const outside = try io_mod.dirRealpathAlloc(arena, tmp.dir, "outside");

    const texts = (try shellRunRefusalTexts(
        arena,
        policy,
        bad_repo,
        "ls",
        .{ .runner = .remote, .cwd = outside },
        true,
    )) orelse return error.TestExpectedRefusal;
    const display = texts.display orelse return error.TestExpectedDisplay;
    try std.testing.expect(std.mem.findScalar(u8, display, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, display, 0x07) == null);
    try std.testing.expect(std.mem.findScalar(u8, display, '\n') == null);
    try std.testing.expect(std.mem.find(u8, display, "bad\\x1b[31m\\x07\\x0a\"ws.") != null);
    try std.testing.expect(std.mem.find(u8, texts.model, "bad&#x1b;[31m&#x07;&#x0a;&quot;ws.") != null);
}

test "2090_U1: workspace reveal-once in auto mode fails closed and reviews or prompts after disk change" {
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

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake_classifier = FakeAutoClassifier{
        .decision = .caution,
        .risk = .high,
        .rationale = "Workspace read-protected overwrite requires review.",
    };
    var seq = SequencePrompter{ .decisions = &.{ .once, .deny } };
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake_classifier),
            FakeAutoClassifier.classify,
        ),
    );
    input.workspace_root = workspace;
    input.permission_prompter = seq.prompter();
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("read_file"),
        .pattern = @constCast("*"),
        .action = .ask,
    }};
    input.permission_rules = .{ .rules = &rules };
    const call: ToolCall = .{
        .id = "2090-u1",
        .name = "write_file",
        .arguments_json = "{\"path\":\"secret.txt\",\"content\":\"same\\n\"}",
    };

    const initial = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), seq.calls);
    try std.testing.expectEqual(@as(usize, 0), fake_classifier.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, initial.decision);
    try std.testing.expect(initial.execution_authority.?.file_mutation.read_disclosure_required);
    try std.testing.expectEqual(
        @as(?file_mutation_contract.FileApprovalIntent, .equality_disclosure),
        initial.execution_authority.?.file_mutation.approval_intent,
    );

    // Disk changes before recheck: write becomes a real mutation and must NOT run unreviewed/unprompted.
    {
        var f = try tmp.dir.createFile(std.testing.io, "workspace/secret.txt", .{ .truncate = true });
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, "different\n");
    }
    const recheck = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .auto,
        &.{},
        initial.execution_authority.?,
        initial.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 0), fake_classifier.calls);
    try std.testing.expectEqual(@as(usize, 1), seq.calls);
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, recheck.decision);
}

test "2090_U5: read_file deny rule is not bypassed on always no-op recheck" {
    const alloc = std.testing.allocator;
    var fx = try ExternalNoopFixture.init(alloc);
    defer fx.deinit(alloc);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var seq = SequencePrompter{ .decisions = &.{ .always, .deny } };
    const input = fx.input(&worker, &seq);
    const call = try writeNoopCall(arena, "2090-u5", fx.secret_path);

    const initial = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), seq.calls);
    try std.testing.expectEqual(ToolPermissionDecision.always, initial.decision);

    fx.rules[0].action = .deny;
    const recheck = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .ask,
        initial.execution_authority.?.file_mutation.grant_offer.?.grants,
        initial.execution_authority.?,
        initial.human_approval,
    );
    try std.testing.expect(recheck.decision.isDenied());
}

test "second non-reprompting reveal-once recheck after disk change keeps disclosure guard and fails closed" {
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

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake_classifier = FakeAutoClassifier{
        .decision = .caution,
        .risk = .high,
        .rationale = "Workspace read-protected overwrite requires review.",
    };
    var seq = SequencePrompter{ .decisions = &.{ .once, .deny } };
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake_classifier),
            FakeAutoClassifier.classify,
        ),
    );
    input.workspace_root = workspace;
    input.permission_prompter = seq.prompter();
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("read_file"),
        .pattern = @constCast("*"),
        .action = .ask,
    }};
    input.permission_rules = .{ .rules = &rules };
    const call: ToolCall = .{
        .id = "tst2158-u1",
        .name = "write_file",
        .arguments_json = "{\"path\":\"secret.txt\",\"content\":\"same\\n\"}",
    };

    const initial = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), seq.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, initial.decision);

    // First recheck while disk is unchanged: keeps .once AND keeps disclosure flags.
    const first_recheck = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .auto,
        &.{},
        initial.execution_authority.?,
        initial.human_approval,
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, first_recheck.decision);
    try std.testing.expectEqual(@as(usize, 0), fake_classifier.calls);
    try std.testing.expect(first_recheck.execution_authority.?.file_mutation.read_disclosure_required);
    try std.testing.expectEqual(
        @as(?file_mutation_contract.FileApprovalIntent, .equality_disclosure),
        first_recheck.execution_authority.?.file_mutation.approval_intent,
    );

    // Disk changes before second recheck: auto halts before auto-review and never runs silently.
    {
        var f = try tmp.dir.createFile(std.testing.io, "workspace/secret.txt", .{ .truncate = true });
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, "different\n");
    }
    const second_recheck = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .auto,
        &.{},
        first_recheck.execution_authority.?,
        first_recheck.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 0), fake_classifier.calls);
    try std.testing.expectEqual(@as(usize, 1), seq.calls);
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, second_recheck.decision);

    // Also verify .ask mode: a second recheck after disk change reprompts instead of reusing once.
    {
        var f = try tmp.dir.createFile(std.testing.io, "workspace/secret.txt", .{ .truncate = true });
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, "same\n");
    }
    var ask_seq = SequencePrompter{ .decisions = &.{ .once, .deny } };
    var ask_input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    ask_input.workspace_root = workspace;
    ask_input.permission_prompter = ask_seq.prompter();
    ask_input.permission_rules = .{ .rules = &rules };
    const ask_initial = try requestPermissionOutcome(ask_input, arena, call, .ask, &.{});
    const ask_first = try revalidateLiveActionPermissionOutcome(
        ask_input,
        arena,
        call,
        .ask,
        &.{},
        ask_initial.execution_authority.?,
        ask_initial.human_approval,
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, ask_first.decision);
    try std.testing.expect(ask_first.execution_authority.?.file_mutation.read_disclosure_required);
    {
        var f = try tmp.dir.createFile(std.testing.io, "workspace/secret.txt", .{ .truncate = true });
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, "different\n");
    }
    const ask_second = try revalidateLiveActionPermissionOutcome(
        ask_input,
        arena,
        call,
        .ask,
        &.{},
        ask_first.execution_authority.?,
        ask_first.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 2), ask_seq.calls);
    try std.testing.expectEqual(ToolPermissionDecision.deny, ask_second.decision);
}

test "remote runner cwd refusal traces plain workspace_root while keeping scalar-encoded model text" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fx_home = try sandboxTestHome(arena, tmp.dir, true);
    const config = try arena.print("{{\"provider\":[\"{s}/fake-cli\"]}}", .{fx_home});
    const policy = try loadSandboxTestPolicy(std.testing.allocator, tmp.dir, fx_home, config);
    defer policy.destroy();

    try tmp.dir.createDirPath(io_mod.getIo(), "bad\"ws");
    try tmp.dir.createDirPath(io_mod.getIo(), "outside");
    const bad_repo = try io_mod.dirRealpathAlloc(arena, tmp.dir, "bad\"ws");
    const outside = try io_mod.dirRealpathAlloc(arena, tmp.dir, "outside");

    const trace_dir = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(trace_dir);
    const trace_path = try std.Io.Dir.path.join(std.testing.allocator, &.{ trace_dir, "tst2245-refusal.log" });
    defer std.testing.allocator.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(std.testing.allocator, trace_path, "permission");

    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    const shell_tools = [_]tool_dispatch.Tool{test_builtin_tools.shell};
    input.tool_registry = .{ .tools = &shell_tools };
    input.sandbox_policy = policy;
    input.workspace_root = bad_repo;

    const call: ToolCall = .{
        .id = "tst2245-cwd",
        .name = "shell",
        .arguments_json = try arena.print("{{\"action\":\"run\",\"command\":\"ls\",\"runner\":\"remote\",\"cwd\":\"{s}\"}}", .{outside}),
    };
    const outcome = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    const failure = outcome.tool_failure orelse return error.TestExpectedRefusal;
    try std.testing.expect(std.mem.find(u8, failure, "bad&quot;ws.") != null);
    try std.testing.expectEqual(@as(?usize, null), std.mem.find(u8, failure, "bad\"ws."));

    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer file.close(io_mod.getIo());
    const trace_text = try io_mod.readFileToEnd(std.testing.allocator, &file, 8192);
    defer std.testing.allocator.free(trace_text);
    try std.testing.expect(std.mem.find(u8, trace_text, "event=shell_refused site=admission") != null);
    try std.testing.expect(std.mem.find(u8, trace_text, "bad\"ws.") != null);
    try std.testing.expectEqual(@as(?usize, null), std.mem.find(u8, trace_text, "bad&quot;ws."));
}

test "canonical Vision path call keeps the parsed request out of the turn arena" {
    const padded = "{\"focus\":\"x\",\"paths\":[\"a.png\"],\"pad\":[" ++ text_utils.repeat("1,", 16 * 1024) ++ "0]}";
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    try std.testing.expectError(
        error.InvalidVisionRequest,
        canonicalVisionPathCall(
            turn.allocator(),
            .{ .id = "vision-padded", .name = "vision", .arguments_json = padded },
            .{ .targets = &.{} },
        ),
    );
    try std.testing.expect(turn.requested_bytes < 4096);
}

test "monitor reminder start uses monitor permission with no command target, while command start uses run_command" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = tool_dispatch.Registry{ .tools = &.{test_builtin_tools.monitor} };

    const reminder: ToolCall = .{
        .id = "rem-1",
        .name = "monitor",
        .arguments_json = "{\"action\":\"start\",\"every\":\"1d\",\"prompt\":\"Triage CVEs\"}",
    };
    try std.testing.expect(!try callUsesCommandAuthority(registry, arena, reminder));
    try std.testing.expectEqualStrings("monitor", try permissionNameForCallWithRegistry(registry, arena, reminder));
    try std.testing.expectEqual(permissions.PermissionTargetKind.none, try permissionTargetKindForCallWithRegistry(registry, arena, reminder));

    const scheduled_cmd: ToolCall = .{
        .id = "cmd-1",
        .name = "monitor",
        .arguments_json = "{\"action\":\"start\",\"every\":\"5m\",\"command\":\"curl -fs https://example.com\"}",
    };
    try std.testing.expect(try callUsesCommandAuthority(registry, arena, scheduled_cmd));
    try std.testing.expectEqualStrings("run_command", try permissionNameForCallWithRegistry(registry, arena, scheduled_cmd));
    try std.testing.expectEqual(permissions.PermissionTargetKind.command_cwd, try permissionTargetKindForCallWithRegistry(registry, arena, scheduled_cmd));

    const list_call: ToolCall = .{
        .id = "list-1",
        .name = "monitor",
        .arguments_json = "{\"action\":\"list\"}",
    };
    try std.testing.expect(!try callUsesCommandAuthority(registry, arena, list_call));
    try std.testing.expectEqualStrings("terminal", try permissionNameForCallWithRegistry(registry, arena, list_call));

    // Shared reminder state key matches admission's `permissionStateKeyForCall` byte-for-byte.
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    const input = Input{
        .worker = &worker,
        .workspace_root = "/tmp/ws",
        .tool_registry = registry,
        .permission_grants = &.{},
        .permission_rules = .{},
        .advertised_dynamic_tool_names = &.{},
        .mcp_runtime = .{},
    };
    const admission_key = try permissionStateKeyForCall(input, arena, reminder);
    const helper_key = try monitorReminderStateKey(arena, "/tmp/ws", reminder.arguments_json);
    try std.testing.expect(session_permission_state.RuleKey.eql(admission_key, helper_key));
}

test "a monitor start whose command is a null placeholder is a reminder, asked and granted by its own prompt" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = tool_dispatch.Registry{ .tools = &.{ test_builtin_tools.shell, test_builtin_tools.monitor } };
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    const input = Input{
        .worker = &worker,
        .workspace_root = "/tmp/ws",
        .tool_registry = registry,
        .permission_grants = &.{},
        .permission_rules = .{},
        .advertised_dynamic_tool_names = &.{},
        .mcp_runtime = .{},
    };
    // The monitor tool runs each of these as a reminder (`tool_args.isNullPlaceholderText`).
    const approved: ToolCall = .{ .id = "r1", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"command\":\"null\",\"every\":\"1h\",\"prompt\":\"Check the CI run\"}" };
    const placeholders = [_][]const u8{
        "{\"action\":\"start\",\"command\":\"null\",\"every\":\"1h\",\"prompt\":\"Push the branch\"}",
        "{\"action\":\"start\",\"command\":\"NULL\",\"every\":\"1h\",\"prompt\":\"Push the branch\"}",
        "{\"action\":\"start\",\"command\":\" null \",\"every\":\"1h\",\"prompt\":\"Push the branch\"}",
    };
    const approved_target = try permissionTargetForCall(input, arena, approved);
    const grants = try suggestedSessionGrantsForCall("/tmp/ws", registry, arena, approved, approved_target, 0);
    for (placeholders) |arguments_json| {
        const call: ToolCall = .{ .id = "r2", .name = "monitor", .arguments_json = arguments_json };
        try std.testing.expect(try isMonitorReminderStart(arena, call));
        try std.testing.expect(!try callUsesCommandAuthority(registry, arena, call));
        // So a configured `monitor` rule decides it, not a `bash` rule.
        try std.testing.expectEqualStrings("monitor", try permissionNameForCallWithRegistry(registry, arena, call));
        const request = try interactivePermissionRequest(input, arena, call, null);
        try std.testing.expect(std.mem.startsWith(u8, request.label, "monitor.reminder 1h Push the branch"));
        // The approval of another prompt covers none of them.
        const tool_name = try sessionGrantToolNameForCall(registry, arena, call);
        const target = try permissionTargetForCall(input, arena, call);
        try std.testing.expect(permissions.sessionGrantMatch(grants, tool_name, target) == null);
    }

    // A scheduled command at the same cadence and a reminder never share an approval.
    const scheduled: ToolCall = .{ .id = "m1", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"command\":\"echo hi\",\"every\":\"1h\"}" };
    const scheduled_target = try permissionTargetForCall(input, arena, scheduled);
    const scheduled_grants = try suggestedSessionGrantsForCall("/tmp/ws", registry, arena, scheduled, scheduled_target, 0);
    const approved_tool = try sessionGrantToolNameForCall(registry, arena, approved);
    try std.testing.expect(permissions.sessionGrantMatch(scheduled_grants, approved_tool, approved_target) == null);
    const scheduled_tool = try sessionGrantToolNameForCall(registry, arena, scheduled);
    try std.testing.expect(permissions.sessionGrantMatch(grants, scheduled_tool, scheduled_target) == null);
}

test "an always approval for a reminder covers that reminder's prompt and cadence and nothing else" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = tool_dispatch.Registry{ .tools = &.{ test_builtin_tools.shell, test_builtin_tools.monitor } };
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    const input = Input{
        .worker = &worker,
        .workspace_root = "/tmp/ws",
        .tool_registry = registry,
        .permission_grants = &.{},
        .permission_rules = .{},
        .advertised_dynamic_tool_names = &.{},
        .mcp_runtime = .{},
    };
    const approved: ToolCall = .{ .id = "r1", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"every\":\"1h\",\"prompt\":\"Check the CI run.\"}" };
    const relabeled: ToolCall = .{ .id = "r2", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"every\":\" 1h \",\"prompt\":\"Check the CI run.\",\"label\":\"ci\"}" };
    const faster: ToolCall = .{ .id = "r3", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"every\":\"30s\",\"prompt\":\"Check the CI run.\"}" };
    const other_prompt: ToolCall = .{ .id = "r4", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"every\":\"1h\",\"prompt\":\"Push the branch.\"}" };
    const list: ToolCall = .{ .id = "m1", .name = "monitor", .arguments_json = "{\"action\":\"list\"}" };
    const stop: ToolCall = .{ .id = "m2", .name = "monitor", .arguments_json = "{\"action\":\"stop\",\"id\":\"monitor-1\"}" };

    const approved_target = try permissionTargetForCall(input, arena, approved);
    const grants = try suggestedSessionGrantsForCall("/tmp/ws", registry, arena, approved, approved_target, 0);
    const Case = struct { call: ToolCall, covered: bool };
    for ([_]Case{
        .{ .call = approved, .covered = true },
        // The label and spaces around the cadence change no reminder.
        .{ .call = relabeled, .covered = true },
        .{ .call = faster, .covered = false },
        .{ .call = other_prompt, .covered = false },
        .{ .call = list, .covered = false },
        .{ .call = stop, .covered = false },
    }) |case| {
        const tool_name = try sessionGrantToolNameForCall(registry, arena, case.call);
        const target = try permissionTargetForCall(input, arena, case.call);
        try std.testing.expectEqual(case.covered, permissions.sessionGrantMatch(grants, tool_name, target) != null);
    }

    // An always approval for a monitor action covers no reminder either.
    const list_target = try permissionTargetForCall(input, arena, list);
    const list_grants = try suggestedSessionGrantsForCall("/tmp/ws", registry, arena, list, list_target, 0);
    const approved_tool = try sessionGrantToolNameForCall(registry, arena, approved);
    try std.testing.expect(permissions.sessionGrantMatch(list_grants, approved_tool, approved_target) == null);
}

test "scheduled monitor permission key, session grant, ask label, and deny rules isolate recurrence from single runs" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = tool_dispatch.Registry{ .tools = &.{ test_builtin_tools.shell, test_builtin_tools.monitor } };
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    const input = Input{
        .worker = &worker,
        .workspace_root = "/tmp/ws",
        .tool_registry = registry,
        .permission_grants = &.{},
        .permission_rules = .{},
        .advertised_dynamic_tool_names = &.{},
        .mcp_runtime = .{},
    };

    const single_call: ToolCall = .{ .id = "s1", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"git push\"}" };
    const stream_call: ToolCall = .{ .id = "m1", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"command\":\"git push\"}" };
    const sched_5m: ToolCall = .{ .id = "m2", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"every\":\"5m\",\"command\":\"git push\",\"until\":\"DONE\"}" };
    const sched_10m: ToolCall = .{ .id = "m3", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"every\":\"10m\",\"command\":\"git push\"}" };

    // 1. Permission keys differ across single run, stream monitor, 5m schedule, and 10m schedule.
    const k_single = try permissionStateKeyForCall(input, arena, single_call);
    const k_stream = try permissionStateKeyForCall(input, arena, stream_call);
    const k_5m = try permissionStateKeyForCall(input, arena, sched_5m);
    const k_10m = try permissionStateKeyForCall(input, arena, sched_10m);
    try std.testing.expect(!session_permission_state.RuleKey.eql(k_single, k_stream));
    try std.testing.expect(!session_permission_state.RuleKey.eql(k_single, k_5m));
    try std.testing.expect(!session_permission_state.RuleKey.eql(k_stream, k_5m));
    try std.testing.expect(!session_permission_state.RuleKey.eql(k_5m, k_10m));

    // 2. Ask-mode request for a scheduled command names recurrence and stop conditions.
    const req_5m = try interactivePermissionRequest(input, arena, sched_5m, null);
    try std.testing.expect(std.mem.startsWith(u8, req_5m.label, "monitor.scheduled 5m "));
    try std.testing.expect(req_5m.explanation != null);
    try std.testing.expect(std.mem.find(u8, req_5m.explanation.?, "every 5m") != null);
    try std.testing.expect(std.mem.find(u8, req_5m.explanation.?, "DONE") != null);

    // 3. Session grant for a single shell run does NOT cover a scheduled monitor or stream monitor,
    //    while a configured command deny STILL denies all four.
    const single_target = try permissionTargetForCall(input, arena, single_call);
    const sched_5m_target = try permissionTargetForCall(input, arena, sched_5m);
    const sched_10m_target = try permissionTargetForCall(input, arena, sched_10m);
    const single_grant_tool = try sessionGrantToolNameForCall(registry, arena, single_call);
    const sched_5m_grant_tool = try sessionGrantToolNameForCall(registry, arena, sched_5m);
    const sched_10m_grant_tool = try sessionGrantToolNameForCall(registry, arena, sched_10m);
    const single_grants = try suggestedSessionGrantsForCall("/tmp/ws", registry, arena, single_call, single_target, 0);
    try std.testing.expect(permissions.sessionGrantMatch(single_grants, single_grant_tool, single_target) != null);
    try std.testing.expect(permissions.sessionGrantMatch(single_grants, sched_5m_grant_tool, sched_5m_target) == null);
    const sched_5m_grants = try suggestedSessionGrantsForCall("/tmp/ws", registry, arena, sched_5m, sched_5m_target, 0);
    try std.testing.expect(permissions.sessionGrantMatch(sched_5m_grants, sched_5m_grant_tool, sched_5m_target) != null);
    try std.testing.expect(permissions.sessionGrantMatch(sched_5m_grants, sched_10m_grant_tool, sched_10m_target) == null);
    try std.testing.expect(permissions.sessionGrantMatch(sched_5m_grants, single_grant_tool, single_target) == null);

    var deny_rule = [_]types.PermissionRule{.{ .permission = @constCast("bash"), .pattern = @constCast("git push"), .action = .deny }};
    const rules: types.PermissionRuleSet = .{ .rules = &deny_rule };
    try std.testing.expectEqual(permissions.RuleDecision.deny, try permissions.ruleDecisionFor(arena, rules, "/tmp/ws", "run_command", single_target, .command_cwd));
    try std.testing.expectEqual(permissions.RuleDecision.deny, try permissions.ruleDecisionFor(arena, rules, "/tmp/ws", "run_command", sched_5m_target, .command_cwd));
    try std.testing.expectEqual(permissions.RuleDecision.deny, try permissions.ruleDecisionFor(arena, rules, "/tmp/ws", "run_command", sched_10m_target, .command_cwd));
}

test "raw shell commands never collide with monitor keys, old plain-run keys still match, and base deny beats saved monitor allow" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = tool_dispatch.Registry{ .tools = &.{ test_builtin_tools.shell, test_builtin_tools.monitor } };
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    const input = Input{
        .worker = &worker,
        .workspace_root = "/tmp/ws",
        .tool_registry = registry,
        .permission_grants = &.{},
        .permission_rules = .{},
        .advertised_dynamic_tool_names = &.{},
        .mcp_runtime = .{},
    };

    // A raw shell command whose text looks like an internal monitor prefix
    // must NEVER collide with a stream or scheduled monitor's saved-session key.
    const attacker_stream_cmd: ToolCall = .{
        .id = "atk1",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"@fx-monitor:stream:/bin/echo hi\"}",
    };
    const real_stream: ToolCall = .{
        .id = "mon1",
        .name = "monitor",
        .arguments_json = "{\"action\":\"start\",\"command\":\"/bin/echo hi\"}",
    };
    const attacker_sched_cmd: ToolCall = .{
        .id = "atk2",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"@fx-monitor:scheduled:2:5m:/bin/echo hi\"}",
    };
    const real_sched_5m: ToolCall = .{
        .id = "mon2",
        .name = "monitor",
        .arguments_json = "{\"action\":\"start\",\"every\":\"5m\",\"command\":\"/bin/echo hi\"}",
    };
    const real_sched_10m: ToolCall = .{
        .id = "mon3",
        .name = "monitor",
        .arguments_json = "{\"action\":\"start\",\"every\":\"10m\",\"command\":\"/bin/echo hi\"}",
    };
    const plain_run: ToolCall = .{
        .id = "sh1",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"/bin/echo hi\"}",
    };

    const k_atk_stream = try permissionStateKeyForCall(input, arena, attacker_stream_cmd);
    const k_real_stream = try permissionStateKeyForCall(input, arena, real_stream);
    const k_atk_sched = try permissionStateKeyForCall(input, arena, attacker_sched_cmd);
    const k_real_5m = try permissionStateKeyForCall(input, arena, real_sched_5m);
    const k_real_10m = try permissionStateKeyForCall(input, arena, real_sched_10m);
    const k_plain = try permissionStateKeyForCall(input, arena, plain_run);

    try std.testing.expect(!session_permission_state.RuleKey.eql(k_atk_stream, k_real_stream));
    try std.testing.expect(!session_permission_state.RuleKey.eql(k_atk_sched, k_real_5m));
    try std.testing.expect(!session_permission_state.RuleKey.eql(k_plain, k_real_stream));
    try std.testing.expect(!session_permission_state.RuleKey.eql(k_plain, k_real_5m));
    try std.testing.expect(!session_permission_state.RuleKey.eql(k_real_stream, k_real_5m));
    try std.testing.expect(!session_permission_state.RuleKey.eql(k_real_5m, k_real_10m));

    // RULES H2: an old plain-run saved key ("foreground", the command text alone)
    // cannot say which shell profile it was saved for, so it no longer equals
    // the profiled key: its allow approves nothing, and its deny still
    // refuses the plain run.
    const legacy_plain_key = try session_permission_state.commandKeyV2(
        arena,
        "/bin/echo hi",
        "/tmp/ws",
        "foreground",
        @tagName(builtin.target.os.tag),
    );
    try std.testing.expect(!session_permission_state.RuleKey.eql(legacy_plain_key, k_plain));
    {
        var empty: session_permission_state.State = .{};
        defer empty.deinit(std.testing.allocator);
        var applied = try session_permission_state.apply(std.testing.allocator, empty, .{ .set = .{
            .key = legacy_plain_key,
            .display_identity = "shell.run /bin/echo hi",
            .decision = .deny,
            .expected_generation = null,
        } });
        var legacy_deny = applied.takeApplied().?;
        defer legacy_deny.deinit(std.testing.allocator);
        var input_with_legacy_deny = input;
        input_with_legacy_deny.session_permission_state = &legacy_deny;
        const refused = try requestPermissionOutcome(input_with_legacy_deny, arena, plain_run, .ask, &.{});
        try std.testing.expectEqual(ToolPermissionDecision.policy_denied, refused.decision);
    }

    // Saved allow on the scheduled key + saved deny on the plain key MUST deny.
    var s0: session_permission_state.State = .{};
    defer s0.deinit(std.testing.allocator);
    var r1 = try session_permission_state.apply(std.testing.allocator, s0, .{ .set = .{
        .key = k_real_5m,
        .display_identity = "monitor.scheduled 5m /bin/echo hi",
        .decision = .allow,
        .expected_generation = null,
    } });
    var s1 = r1.takeApplied().?;
    defer s1.deinit(std.testing.allocator);
    var r2 = try session_permission_state.apply(std.testing.allocator, s1, .{ .set = .{
        .key = k_plain,
        .display_identity = "shell.run /bin/echo hi",
        .decision = .deny,
        .expected_generation = null,
    } });
    var saved_state = r2.takeApplied().?;
    defer saved_state.deinit(std.testing.allocator);
    var input_with_state = input;
    input_with_state.session_permission_state = &saved_state;
    const outcome = try requestPermissionOutcome(input_with_state, arena, real_sched_5m, .ask, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, outcome.decision);
}

test "origin/main saved-session deny (plain command, foreground) survives session_codec round trip and denies plain run, stream monitor, and scheduled monitor" {
    const session_codec = @import("../session/session_codec.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = tool_dispatch.Registry{ .tools = &.{ test_builtin_tools.shell, test_builtin_tools.monitor } };
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);

    // Build the exact key origin/main wrote for both plain shell runs and monitor starts:
    // commandKeyV2(plain_command, resolved_cwd, "foreground", target_os).
    const cmd = "git push origin main";
    const main_key = try session_permission_state.commandKeyV2(
        arena,
        cmd,
        "/tmp/ws",
        "foreground",
        @tagName(builtin.target.os.tag),
    );
    var empty: session_permission_state.State = .{};
    defer empty.deinit(std.testing.allocator);
    var applied = try session_permission_state.apply(std.testing.allocator, empty, .{ .set = .{
        .key = main_key,
        .display_identity = "shell.run " ++ cmd,
        .decision = .deny,
        .expected_generation = null,
    } });
    var state_to_save = applied.takeApplied().?;
    defer state_to_save.deinit(std.testing.allocator);

    // Serialize and decode via session_codec, matching session save and resume.
    const wire_bytes = try session_codec.encodePermissionState(std.testing.allocator, state_to_save);
    defer std.testing.allocator.free(wire_bytes);
    var resumed_state = try session_codec.decodePermissionState(std.testing.allocator, wire_bytes);
    defer resumed_state.deinit(std.testing.allocator);

    const input = Input{
        .worker = &worker,
        .workspace_root = "/tmp/ws",
        .tool_registry = registry,
        .permission_grants = &.{},
        .permission_rules = .{},
        .session_permission_state = &resumed_state,
        .advertised_dynamic_tool_names = &.{},
        .mcp_runtime = .{},
    };

    const plain_call: ToolCall = .{ .id = "p1", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"" ++ cmd ++ "\"}" };
    const stream_call: ToolCall = .{ .id = "m1", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"command\":\"" ++ cmd ++ "\"}" };
    const sched_call: ToolCall = .{ .id = "m2", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"every\":\"5m\",\"command\":\"" ++ cmd ++ "\"}" };

    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, (try requestPermissionOutcome(input, arena, plain_call, .ask, &.{})).decision);
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, (try requestPermissionOutcome(input, arena, stream_call, .ask, &.{})).decision);
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, (try requestPermissionOutcome(input, arena, sched_call, .ask, &.{})).decision);
}

test "origin/main saved-session allow (plain command, foreground) asks again for a profiled plain run and still asks for stream and scheduled monitors" {
    const session_codec = @import("../session/session_codec.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const registry = tool_dispatch.Registry{ .tools = &.{ test_builtin_tools.shell, test_builtin_tools.monitor } };
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);

    const cmd = "git push origin main";
    const main_key = try session_permission_state.commandKeyV2(
        arena,
        cmd,
        "/tmp/ws",
        "foreground",
        @tagName(builtin.target.os.tag),
    );
    var empty: session_permission_state.State = .{};
    defer empty.deinit(std.testing.allocator);
    var applied = try session_permission_state.apply(std.testing.allocator, empty, .{ .set = .{
        .key = main_key,
        .display_identity = "shell.run " ++ cmd,
        .decision = .allow,
        .expected_generation = null,
    } });
    var state_to_save = applied.takeApplied().?;
    defer state_to_save.deinit(std.testing.allocator);

    const wire_bytes = try session_codec.encodePermissionState(std.testing.allocator, state_to_save);
    defer std.testing.allocator.free(wire_bytes);
    var resumed_state = try session_codec.decodePermissionState(std.testing.allocator, wire_bytes);
    defer resumed_state.deinit(std.testing.allocator);

    const input = Input{
        .worker = &worker,
        .workspace_root = "/tmp/ws",
        .tool_registry = registry,
        .permission_grants = &.{},
        .permission_rules = .{},
        .session_permission_state = &resumed_state,
        .advertised_dynamic_tool_names = &.{},
        .mcp_runtime = .{},
    };

    const plain_call: ToolCall = .{ .id = "p1", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"" ++ cmd ++ "\"}" };
    const stream_call: ToolCall = .{ .id = "m1", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"command\":\"" ++ cmd ++ "\"}" };
    const sched_call: ToolCall = .{ .id = "m2", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"every\":\"5m\",\"command\":\"" ++ cmd ++ "\"}" };

    // The old entry cannot say which shell profile it was saved for, so it
    // approves nothing: the plain run asks again, and so do both monitors.
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, (try requestPermissionOutcome(input, arena, plain_call, .ask, &.{})).decision);
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, (try requestPermissionOutcome(input, arena, stream_call, .ask, &.{})).decision);
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, (try requestPermissionOutcome(input, arena, sched_call, .ask, &.{})).decision);

    // An allow saved under today's profiled key survives the same round trip
    // and approves the plain run it names, and still no monitor.
    const profiled_key = try permissionStateKeyForCall(input, arena, plain_call);
    var profiled_applied = try session_permission_state.apply(std.testing.allocator, empty, .{ .set = .{
        .key = profiled_key,
        .display_identity = "shell.run " ++ cmd,
        .decision = .allow,
        .expected_generation = null,
    } });
    var profiled_state = profiled_applied.takeApplied().?;
    defer profiled_state.deinit(std.testing.allocator);
    const profiled_bytes = try session_codec.encodePermissionState(std.testing.allocator, profiled_state);
    defer std.testing.allocator.free(profiled_bytes);
    var resumed_profiled = try session_codec.decodePermissionState(std.testing.allocator, profiled_bytes);
    defer resumed_profiled.deinit(std.testing.allocator);
    var profiled_input = input;
    profiled_input.session_permission_state = &resumed_profiled;
    try std.testing.expectEqual(ToolPermissionDecision.once, (try requestPermissionOutcome(profiled_input, arena, plain_call, .ask, &.{})).decision);
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, (try requestPermissionOutcome(profiled_input, arena, stream_call, .ask, &.{})).decision);
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, (try requestPermissionOutcome(profiled_input, arena, sched_call, .ask, &.{})).decision);
}

test "read_file ENOENT admission suggests permitted siblings while keeping shared formatter pure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "ws/src");
    try tmp.dir.createDirPath(io, "ws/esc");
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/src/branch_store.rs", .data = "ok" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/src/denied_store.rs", .data = "no" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/esc/branch\"store.rs", .data = "quote" });

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ws = try io_mod.dirRealpathAlloc(arena, tmp.dir, "ws");

    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var rules = [_]types.PermissionRule{
        .{ .permission = @constCast("read"), .pattern = @constCast("src/denied_store.rs"), .action = .deny },
    };
    const tools = [_]tool_dispatch.Tool{
        test_builtin_tools.read_file,
        test_builtin_tools.glob_files,
        test_builtin_tools.grep_files,
    };
    const base_input: Input = .{
        .worker = &worker,
        .workspace_root = ws,
        .tool_registry = .{ .tools = &tools },
        .permission_grants = &.{},
        .permission_rules = .{ .rules = &rules },
        .advertised_dynamic_tool_names = &.{},
        .mcp_runtime = .{},
    };
    const miss_call: ToolCall = .{
        .id = "read_miss",
        .name = "read_file",
        .arguments_json = "{\"path\":\"src/store.rs\"}",
    };

    // Shared formatter remains pure: no filesystem lookup or sibling hint.
    const pure = (try permissionTargetResolutionFailureMessageTexts(arena, miss_call, error.FileNotFound)).?;
    try std.testing.expectEqualStrings("Path not found: src/store.rs", pure.model);
    try std.testing.expectEqual(@as(?[]u8, null), pure.display);

    // Admission suggests only permitted sibling, plain display stays null when identical.
    const outcome = try requestPermissionOutcome(base_input, arena, miss_call, .auto, &.{});
    try std.testing.expectEqualStrings(
        "Path not found: src/store.rs. Similar files in that directory: \"src/branch_store.rs\"",
        outcome.tool_failure.?,
    );
    try std.testing.expectEqual(@as(?[]const u8, null), outcome.display_output);

    // Sibling with quotes splits model-safe scalar encoding from plain display text.
    const esc_outcome = try requestPermissionOutcome(base_input, arena, .{
        .id = "read_esc",
        .name = "read_file",
        .arguments_json = "{\"path\":\"esc/store.rs\"}",
    }, .auto, &.{});
    try std.testing.expectEqualStrings(
        "Path not found: esc/store.rs. Similar files in that directory: \"esc/branch&quot;store.rs\"",
        esc_outcome.tool_failure.?,
    );
    try std.testing.expectEqualStrings(
        "Path not found: esc/store.rs. Similar files in that directory: \"esc/branch\"store.rs\"",
        esc_outcome.display_output.?,
    );

    // Other tools stay unchanged.
    const grep_outcome = try requestPermissionOutcome(base_input, arena, .{
        .id = "grep_miss",
        .name = "grep_files",
        .arguments_json = "{\"pattern\":\"x\",\"path\":\"src/store.rs\"}",
    }, .auto, &.{});
    try std.testing.expectEqualStrings("Path not found: src/store.rs", grep_outcome.tool_failure.?);

    // Host read_file tool gets no built-in sibling suggestion.
    var host_read = test_builtin_tools.read_file;
    host_read.executor_kind = .host;
    var host_input = base_input;
    host_input.tool_registry = .{ .tools = &.{ host_read, test_builtin_tools.glob_files } };
    const host_outcome = try requestPermissionOutcome(host_input, arena, miss_call, .auto, &.{});
    try std.testing.expect(host_outcome.tool_failure == null);

    // PreToolUse hook asking for confirmation suppresses sibling hints.
    var hook_input = base_input;
    hook_input.permission_review_turn = .{
        .model = "test",
        .pending_assistant = .{ .role = .assistant },
        .target_call_id = miss_call.id,
        .origin = .root,
        .hook_permission = .ask,
    };
    const hook_outcome = try requestPermissionOutcome(hook_input, arena, miss_call, .auto, &.{});
    try std.testing.expectEqualStrings("Path not found: src/store.rs", hook_outcome.tool_failure.?);

    var hook = FakePermissionRequestHook{ .verdict = .allow };
    hook_input.permission_review_turn.?.hook_permission = .allow;
    hook_input.permission_review_turn.?.permission_request_hook = hook.asHook();
    const unknown = try requestPermissionOutcome(hook_input, arena, miss_call, .yolo, &.{});
    try std.testing.expectEqualStrings("Path not found: src/store.rs", unknown.tool_failure.?);
    try std.testing.expect(unknown.display_output == null);
    try std.testing.expectEqual(@as(usize, 0), hook.calls);
}

test "read_file ENOENT admission honors saved glob-parent, read-parent, and read-sibling denies" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "ws/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/src/branch_store.rs", .data = "ok" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/src/saved_denied_store.rs", .data = "no" });

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ws = try io_mod.dirRealpathAlloc(arena, tmp.dir, "ws");
    const src_abs = try std.Io.Dir.path.join(arena, &.{ ws, "src" });
    const denied_sibling_abs = try std.Io.Dir.path.join(arena, &.{ ws, "src/saved_denied_store.rs" });

    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    const tools = [_]tool_dispatch.Tool{ test_builtin_tools.read_file, test_builtin_tools.glob_files };
    const miss_call: ToolCall = .{
        .id = "read_miss",
        .name = "read_file",
        .arguments_json = "{\"path\":\"src/store.rs\"}",
    };

    // Saved read_file deny on one sibling omits that sibling while keeping permitted siblings.
    {
        var empty: session_permission_state.State = .{};
        defer empty.deinit(std.testing.allocator);
        const key = try structuredToolStateKey(arena, "read_file", "{\"path\":\"src/saved_denied_store.rs\"}", &.{
            .{ .role = "target", .path = denied_sibling_abs },
        });
        var applied = try session_permission_state.apply(std.testing.allocator, empty, .{ .set = .{
            .key = key,
            .display_identity = "read_file src/saved_denied_store.rs",
            .decision = .deny,
            .expected_generation = null,
        } });
        var state = applied.takeApplied().?;
        defer state.deinit(std.testing.allocator);

        const outcome = try requestPermissionOutcome(.{
            .worker = &worker,
            .workspace_root = ws,
            .tool_registry = .{ .tools = &tools },
            .permission_grants = &.{},
            .permission_rules = .{},
            .session_permission_state = &state,
            .advertised_dynamic_tool_names = &.{},
            .mcp_runtime = .{},
        }, arena, miss_call, .auto, &.{});
        try std.testing.expectEqualStrings(
            "Path not found: src/store.rs. Similar files in that directory: \"src/branch_store.rs\"",
            outcome.tool_failure.?,
        );
    }

    // Saved glob_files deny on parent directory suppresses all sibling hints.
    {
        var empty: session_permission_state.State = .{};
        defer empty.deinit(std.testing.allocator);
        const key = try structuredToolStateKey(arena, "glob_files", "{\"pattern\":\"*\",\"path\":\"src\"}", &.{
            .{ .role = "target", .path = src_abs },
        });
        var applied = try session_permission_state.apply(std.testing.allocator, empty, .{ .set = .{
            .key = key,
            .display_identity = "glob_files src",
            .decision = .deny,
            .expected_generation = null,
        } });
        var state = applied.takeApplied().?;
        defer state.deinit(std.testing.allocator);

        const outcome = try requestPermissionOutcome(.{
            .worker = &worker,
            .workspace_root = ws,
            .tool_registry = .{ .tools = &tools },
            .permission_grants = &.{},
            .permission_rules = .{},
            .session_permission_state = &state,
            .advertised_dynamic_tool_names = &.{},
            .mcp_runtime = .{},
        }, arena, miss_call, .auto, &.{});
        try std.testing.expectEqualStrings("Path not found: src/store.rs", outcome.tool_failure.?);
    }

    // Saved read_file deny on parent directory suppresses all sibling hints.
    {
        var empty: session_permission_state.State = .{};
        defer empty.deinit(std.testing.allocator);
        const key = try structuredToolStateKey(arena, "read_file", "{\"path\":\"src\"}", &.{
            .{ .role = "target", .path = src_abs },
        });
        var applied = try session_permission_state.apply(std.testing.allocator, empty, .{ .set = .{
            .key = key,
            .display_identity = "read_file src",
            .decision = .deny,
            .expected_generation = null,
        } });
        var state = applied.takeApplied().?;
        defer state.deinit(std.testing.allocator);

        const outcome = try requestPermissionOutcome(.{
            .worker = &worker,
            .workspace_root = ws,
            .tool_registry = .{ .tools = &tools },
            .permission_grants = &.{},
            .permission_rules = .{},
            .session_permission_state = &state,
            .advertised_dynamic_tool_names = &.{},
            .mcp_runtime = .{},
        }, arena, miss_call, .auto, &.{});
        try std.testing.expectEqualStrings("Path not found: src/store.rs", outcome.tool_failure.?);
    }

    // Saved glob_files deny on workspace root (ancestor of src) suppresses hints in src.
    {
        var empty: session_permission_state.State = .{};
        defer empty.deinit(std.testing.allocator);
        const key = try structuredToolStateKey(arena, "glob_files", "{\"pattern\":\"*\"}", &.{
            .{ .role = "target", .path = ws },
        });
        var applied = try session_permission_state.apply(std.testing.allocator, empty, .{ .set = .{
            .key = key,
            .display_identity = "glob_files .",
            .decision = .deny,
            .expected_generation = null,
        } });
        var state = applied.takeApplied().?;
        defer state.deinit(std.testing.allocator);

        const outcome = try requestPermissionOutcome(.{
            .worker = &worker,
            .workspace_root = ws,
            .tool_registry = .{ .tools = &tools },
            .permission_grants = &.{},
            .permission_rules = .{},
            .session_permission_state = &state,
            .advertised_dynamic_tool_names = &.{},
            .mcp_runtime = .{},
        }, arena, miss_call, .auto, &.{});
        try std.testing.expectEqualStrings("Path not found: src/store.rs", outcome.tool_failure.?);
    }

    // An active `.structured_tool` `.deny` whose key cannot be decoded fails closed.
    {
        var empty: session_permission_state.State = .{};
        defer empty.deinit(std.testing.allocator);
        const opaque_key = try session_permission_state.RuleKey.init(.structured_tool, "opaque-future-format");
        var applied = try session_permission_state.apply(std.testing.allocator, empty, .{ .set = .{
            .key = opaque_key,
            .display_identity = "opaque deny",
            .decision = .deny,
            .expected_generation = null,
        } });
        var state = applied.takeApplied().?;
        defer state.deinit(std.testing.allocator);

        const outcome = try requestPermissionOutcome(.{
            .worker = &worker,
            .workspace_root = ws,
            .tool_registry = .{ .tools = &tools },
            .permission_grants = &.{},
            .permission_rules = .{},
            .session_permission_state = &state,
            .advertised_dynamic_tool_names = &.{},
            .mcp_runtime = .{},
        }, arena, miss_call, .auto, &.{});
        try std.testing.expectEqualStrings("Path not found: src/store.rs", outcome.tool_failure.?);
    }
}

const MonitorReadmissionFixture = struct {
    const default_tools = [_]tool_dispatch.Tool{ test_builtin_tools.shell, test_builtin_tools.monitor };
    const default_registry: tool_dispatch.Registry = .{ .tools = &default_tools };

    worker: WorkerRuntime = .{},
    workspace_root: []const u8 = "/tmp/ws",
    tool_registry: tool_dispatch.Registry = default_registry,

    fn deinit(self: *MonitorReadmissionFixture, alloc: Allocator) void {
        self.worker.deinit(alloc);
    }

    fn keyInput(self: *MonitorReadmissionFixture) Input {
        return .{
            .workspace_root = self.workspace_root,
            .tool_registry = self.tool_registry,
            .worker = &self.worker,
            .permission_grants = &.{},
            .permission_rules = .{},
            .advertised_dynamic_tool_names = &.{},
            .mcp_runtime = .{},
        };
    }

    fn readmissionInput(
        self: *MonitorReadmissionFixture,
        mode: PermissionMode,
        rules: types.PermissionRuleSet,
        state: ?*const session_permission_state.State,
    ) MonitorReadmissionInput {
        return .{
            .workspace_root = self.workspace_root,
            .permission_mode = mode,
            .permission_rules = rules,
            .session_permission_state = state,
            .tool_registry = self.tool_registry,
            .worker = &self.worker,
        };
    }

    fn buildState(
        self: *MonitorReadmissionFixture,
        alloc: Allocator,
        arena: Allocator,
        entries: []const struct { call: ToolCall, decision: session_permission_state.Decision },
    ) !session_permission_state.State {
        var state: session_permission_state.State = .{};
        errdefer state.deinit(alloc);
        const key_in = self.keyInput();
        for (entries) |entry| {
            const key = try permissionStateKeyForCall(key_in, arena, entry.call);
            var applied = try session_permission_state.apply(alloc, state, .{ .set = .{
                .key = key,
                .display_identity = entry.call.id,
                .decision = entry.decision,
                .expected_generation = null,
            } });
            state.deinit(alloc);
            state = applied.takeApplied().?;
        }
        return state;
    }
};

test "monitor readmission exact scheduled command, stream, reminder, configured allow, and yolo return fresh authority" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx: MonitorReadmissionFixture = .{};
    defer fx.deinit(alloc);

    const sched_call: ToolCall = .{ .id = "m-sched", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"every\":\"5m\",\"command\":\"git push\"}" };
    const stream_call: ToolCall = .{ .id = "m-stream", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"command\":\"git push\"}" };
    const reminder_call: ToolCall = .{ .id = "m-rem", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"every\":\"1h\",\"prompt\":\"Check CI\"}" };

    var saved_state = try fx.buildState(alloc, arena, &.{
        .{ .call = sched_call, .decision = .allow },
        .{ .call = stream_call, .decision = .allow },
        .{ .call = reminder_call, .decision = .allow },
    });
    defer saved_state.deinit(alloc);

    var allow_rules = [_]types.PermissionRule{
        .{ .permission = @constCast("bash"), .pattern = @constCast("git push"), .action = .allow },
        .{ .permission = @constCast("monitor"), .pattern = @constCast("*"), .action = .allow },
    };
    const configured_rules: types.PermissionRuleSet = .{ .rules = &allow_rules };

    const CmdCase = struct {
        call: ToolCall,
        mode: PermissionMode,
        rules: types.PermissionRuleSet = .{},
        state: ?*const session_permission_state.State = null,
        source: command_admission.ShellAuthorizationSource,
        kind: command_environment.MonitorKind,
        every: ?[]const u8,
    };
    for ([_]CmdCase{
        .{ .call = sched_call, .mode = .ask, .state = &saved_state, .source = .session_state, .kind = .scheduled, .every = "5m" },
        .{ .call = sched_call, .mode = .auto, .state = &saved_state, .source = .session_state, .kind = .scheduled, .every = "5m" },
        .{ .call = stream_call, .mode = .ask, .state = &saved_state, .source = .session_state, .kind = .stream, .every = null },
        .{ .call = sched_call, .mode = .ask, .rules = configured_rules, .source = .configured_rule, .kind = .scheduled, .every = "5m" },
        .{ .call = sched_call, .mode = .yolo, .source = .yolo, .kind = .scheduled, .every = "5m" },
        // The approval a monitor got when it started covers its restart, so
        // ask and auto mode need no rule and call no reviewer (RULES S1).
        .{ .call = sched_call, .mode = .ask, .source = .monitor_start, .kind = .scheduled, .every = "5m" },
        .{ .call = sched_call, .mode = .auto, .source = .monitor_start, .kind = .scheduled, .every = "5m" },
        .{ .call = stream_call, .mode = .auto, .source = .monitor_start, .kind = .stream, .every = null },
    }) |case| {
        const out = try monitorStartReadmissionOutcome(fx.readmissionInput(case.mode, case.rules, case.state), arena, case.call);
        try std.testing.expectEqual(ToolPermissionDecision.once, out.decision);
        try std.testing.expect(out.tool_failure == null);
        try std.testing.expectEqual(command_admission.no_human_approval.kind, out.human_approval.kind);
        try std.testing.expect(out.auto_review_failure == null);
        try std.testing.expect(out.review_explanation == null);
        const auth = out.execution_authority.?.run_command.shell_allowed;
        try std.testing.expectEqual(case.source, auth.source);
        try std.testing.expectEqualStrings("git push", auth.fingerprint.command);
        try std.testing.expectEqualStrings(fx.workspace_root, auth.fingerprint.resolved_cwd);
        try std.testing.expectEqual(case.kind, auth.fingerprint.monitor_kind);
        try std.testing.expectEqual(command_environment.Placement.local, auth.fingerprint.placement);
        if (case.every) |every| {
            try std.testing.expectEqualStrings(every, auth.fingerprint.monitor_every.?);
        } else {
            try std.testing.expect(auth.fingerprint.monitor_every == null);
        }
    }

    for ([_]MonitorReadmissionInput{
        fx.readmissionInput(.ask, .{}, &saved_state),
        fx.readmissionInput(.ask, configured_rules, null),
        fx.readmissionInput(.yolo, .{}, null),
        fx.readmissionInput(.ask, .{}, null),
        fx.readmissionInput(.auto, .{}, null),
    }) |in| {
        const out = try monitorStartReadmissionOutcome(in, arena, reminder_call);
        try std.testing.expectEqual(ToolPermissionDecision.once, out.decision);
        try std.testing.expect(out.tool_failure == null);
        try std.testing.expectEqual(command_admission.no_human_approval.kind, out.human_approval.kind);
        try std.testing.expect(out.execution_authority.? == .ordinary);
    }
}

test "monitor readmission authority names the exact saved definition, and a changed placement holds" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "ws-a");
    try tmp.dir.createDirPath(std.testing.io, "ws-b");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ws_a = try io_mod.dirRealpathAlloc(arena, tmp.dir, "ws-a");
    const ws_b = try io_mod.dirRealpathAlloc(arena, tmp.dir, "ws-b");
    var fx: MonitorReadmissionFixture = .{ .workspace_root = ws_a };
    defer fx.deinit(alloc);

    const approved_sched: ToolCall = .{ .id = "m1", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"every\":\"5m\",\"command\":\"git push\"}" };
    const approved_rem: ToolCall = .{ .id = "r1", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"every\":\"1h\",\"prompt\":\"Check CI\"}" };
    const plain_shell: ToolCall = .{ .id = "s1", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"git push\"}" };

    var saved_state = try fx.buildState(alloc, arena, &.{
        .{ .call = approved_sched, .decision = .allow },
        .{ .call = approved_rem, .decision = .allow },
        .{ .call = plain_shell, .decision = .allow },
    });
    defer saved_state.deinit(alloc);

    const base_input = fx.readmissionInput(.ask, .{}, &saved_state);
    const Changed = struct { call: ToolCall, command: []const u8, every: ?[]const u8 };
    for ([_]Changed{
        .{ .call = .{ .id = "c1", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"every\":\"10m\",\"command\":\"git push\"}" }, .command = "git push", .every = "10m" },
        .{ .call = .{ .id = "c3", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"command\":\"git push\"}" }, .command = "git push", .every = null },
        .{ .call = .{ .id = "c4", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"every\":\"5m\",\"command\":\"git push --force\"}" }, .command = "git push --force", .every = "5m" },
    }) |case| {
        const out = try monitorStartReadmissionOutcome(base_input, arena, case.call);
        const fp = out.execution_authority.?.run_command.shell_allowed.fingerprint;
        try std.testing.expectEqualStrings(case.command, fp.command);
        try std.testing.expectEqualStrings(ws_a, fp.resolved_cwd);
        if (case.every) |every| try std.testing.expectEqualStrings(every, fp.monitor_every.?) else try std.testing.expect(fp.monitor_every == null);
    }

    var other_ws = base_input;
    other_ws.workspace_root = ws_b;
    const ws_out = try monitorStartReadmissionOutcome(other_ws, arena, approved_sched);
    try std.testing.expectEqualStrings(ws_b, ws_out.execution_authority.?.run_command.shell_allowed.fingerprint.resolved_cwd);

    // Sandbox placement change: isolated placement never reuses a local saved approval,
    // and expected_placement mismatch holds even in yolo mode.
    const fx_home = try sandboxTestHome(arena, tmp.dir, true);
    const iso_config = try arena.print("{{\"provider\":[\"{s}/fake-cli\"],\"rules\":[{{\"command\":\"git push*\",\"runner\":\"isolated\"}}]}}", .{fx_home});
    const iso_policy = try loadSandboxTestPolicy(alloc, tmp.dir, fx_home, iso_config);
    defer iso_policy.destroy();

    var iso_ask = base_input;
    iso_ask.sandbox_policy = iso_policy;
    var yolo_local_expected = fx.readmissionInput(.yolo, .{}, null);
    yolo_local_expected.sandbox_policy = iso_policy;
    yolo_local_expected.expected_placement = .{ .placement = .local };
    var yolo_other_profile = yolo_local_expected;
    yolo_other_profile.expected_placement = .{ .placement = .isolated, .profile = "other" };

    const iso_out = try monitorStartReadmissionOutcome(iso_ask, arena, approved_sched);
    try std.testing.expectEqual(command_environment.Placement.isolated, iso_out.execution_authority.?.run_command.shell_allowed.fingerprint.placement);
    var ask_local_expected = iso_ask;
    ask_local_expected.expected_placement = .{ .placement = .local };

    for ([_]MonitorReadmissionInput{ ask_local_expected, yolo_local_expected, yolo_other_profile }) |in| {
        const out = try monitorStartReadmissionOutcome(in, arena, approved_sched);
        try std.testing.expectEqual(ToolPermissionDecision.permission_required, out.decision);
        try std.testing.expect(out.execution_authority == null);
    }

    var yolo_matching = yolo_local_expected;
    yolo_matching.expected_placement = .{ .placement = .isolated };
    const matching_out = try monitorStartReadmissionOutcome(yolo_matching, arena, approved_sched);
    try std.testing.expectEqual(ToolPermissionDecision.once, matching_out.decision);
    try std.testing.expectEqual(command_environment.Placement.isolated, matching_out.execution_authority.?.run_command.shell_allowed.fingerprint.placement);

    // Invalid sandbox configuration refuses closed even in yolo mode.
    const bad_policy = try loadSandboxTestPolicy(alloc, tmp.dir, fx_home, "{bad json");
    defer bad_policy.destroy();
    var bad_in = fx.readmissionInput(.yolo, .{}, null);
    bad_in.sandbox_policy = bad_policy;
    const bad_out = try monitorStartReadmissionOutcome(bad_in, arena, approved_sched);
    try std.testing.expect(bad_out.decision.isDenied());
    try std.testing.expect(bad_out.tool_failure != null);
    try std.testing.expect(bad_out.execution_authority == null);
}

test "monitor readmission preserves configured denies, tool hide, configured ask, and remembered base or monitor denies" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx: MonitorReadmissionFixture = .{};
    defer fx.deinit(alloc);

    const sched_call: ToolCall = .{ .id = "m1", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"every\":\"5m\",\"command\":\"git push\"}" };
    const stream_call: ToolCall = .{ .id = "m2", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"command\":\"git push\"}" };
    const reminder_call: ToolCall = .{ .id = "r1", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"every\":\"1h\",\"prompt\":\"Check CI\"}" };
    const plain_call: ToolCall = .{ .id = "s1", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"git push\"}" };

    var state_sched_allow = try fx.buildState(alloc, arena, &.{.{ .call = sched_call, .decision = .allow }});
    defer state_sched_allow.deinit(alloc);
    var state_base_deny = try fx.buildState(alloc, arena, &.{
        .{ .call = sched_call, .decision = .allow },
        .{ .call = plain_call, .decision = .deny },
    });
    defer state_base_deny.deinit(alloc);
    var state_rem_deny = try fx.buildState(alloc, arena, &.{.{ .call = reminder_call, .decision = .deny }});
    defer state_rem_deny.deinit(alloc);

    var hide_monitor = [_]types.PermissionRule{.{ .permission = @constCast("monitor"), .pattern = @constCast("*"), .action = .deny }};
    var deny_bash = [_]types.PermissionRule{.{ .permission = @constCast("bash"), .pattern = @constCast("git push"), .action = .deny }};
    var ask_bash = [_]types.PermissionRule{.{ .permission = @constCast("bash"), .pattern = @constCast("git push"), .action = .ask }};
    var allow_monitor = [_]types.PermissionRule{.{ .permission = @constCast("monitor"), .pattern = @constCast("*"), .action = .allow }};

    const DenyCase = struct {
        call: ToolCall,
        mode: PermissionMode = .ask,
        rules: types.PermissionRuleSet = .{},
        state: ?*const session_permission_state.State = null,
        decision: ToolPermissionDecision = .policy_denied,
        requirement: ?command_admission.PermissionRequirement = null,
    };
    for ([_]DenyCase{
        .{ .call = sched_call, .rules = .{ .rules = &hide_monitor }, .state = &state_sched_allow },
        .{ .call = stream_call, .rules = .{ .rules = &hide_monitor }, .state = &state_sched_allow },
        .{ .call = reminder_call, .rules = .{ .rules = &hide_monitor }, .state = &state_sched_allow },
        .{ .call = sched_call, .rules = .{ .rules = &deny_bash }, .state = &state_sched_allow },
        .{ .call = sched_call, .state = &state_base_deny },
        .{ .call = reminder_call, .rules = .{ .rules = &allow_monitor }, .state = &state_rem_deny },
    }) |case| {
        const out = try monitorStartReadmissionOutcome(fx.readmissionInput(case.mode, case.rules, case.state), arena, case.call);
        try std.testing.expectEqual(case.decision, out.decision);
        if (case.requirement) |req| try std.testing.expectEqual(req, out.requirement.?);
        try std.testing.expect(out.execution_authority == null);
    }

    // A configured ask rule is not a deny: the monitor's start already asked.
    const ask_out = try monitorStartReadmissionOutcome(fx.readmissionInput(.auto, .{ .rules = &ask_bash }, null), arena, sched_call);
    try std.testing.expectEqual(ToolPermissionDecision.once, ask_out.decision);
    try std.testing.expectEqual(command_admission.ShellAuthorizationSource.monitor_start, ask_out.execution_authority.?.run_command.shell_allowed.source);
}

test "monitor readmission admits without a rule in ask and auto mode, and holds unsupported contexts" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx: MonitorReadmissionFixture = .{};
    defer fx.deinit(alloc);

    const sched_call: ToolCall = .{ .id = "m1", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"every\":\"5m\",\"command\":\"echo hi\"}" };
    const benign_stream_call: ToolCall = .{ .id = "m2a", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"command\":\"echo hi\"}" };
    const stream_call: ToolCall = .{ .id = "m2", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"command\":\"curl -fs https://example.com\"}" };
    const reminder_call: ToolCall = .{ .id = "r1", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"every\":\"1h\",\"prompt\":\"Check CI\"}" };

    // With no rule, ask and auto mode admit the saved monitor with no prompt
    // and no review, including commands auto mode would send to review.
    for ([_]ToolCall{ sched_call, benign_stream_call, stream_call, reminder_call }) |call| {
        for ([_]PermissionMode{ .ask, .auto }) |mode| {
            const out = try monitorStartReadmissionOutcome(fx.readmissionInput(mode, .{}, null), arena, call);
            try std.testing.expectEqual(ToolPermissionDecision.once, out.decision);
            try std.testing.expect(out.denial_reason == null);
            try std.testing.expect(out.auto_review_failure == null);
            try std.testing.expect(out.review_explanation == null);
            try std.testing.expect(out.execution_authority != null);
        }
    }

    // Unsupported contexts and non-start calls hold even in yolo mode.
    var host_monitor = test_builtin_tools.monitor;
    host_monitor.executor_kind = .host;
    var missing_tool_in = fx.readmissionInput(.yolo, .{}, null);
    missing_tool_in.tool_registry = .{ .tools = &.{test_builtin_tools.shell} };
    var host_tool_in = fx.readmissionInput(.yolo, .{}, null);
    host_tool_in.tool_registry = .{ .tools = &.{host_monitor} };
    var js_host_in = fx.readmissionInput(.yolo, .{}, null);
    js_host_in.host_sandbox_default = .allow_sandboxed;
    var empty_ws_in = fx.readmissionInput(.yolo, .{}, null);
    empty_ws_in.workspace_root = "";

    for ([_]MonitorReadmissionInput{ missing_tool_in, host_tool_in, js_host_in, empty_ws_in }) |in| {
        const out = try monitorStartReadmissionOutcome(in, arena, sched_call);
        try std.testing.expectEqual(ToolPermissionDecision.permission_required, out.decision);
        try std.testing.expect(out.execution_authority == null);
    }

    const yolo_in = fx.readmissionInput(.yolo, .{}, null);
    for ([_]ToolCall{
        .{ .id = "u1", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"echo hi\"}" },
        .{ .id = "u2", .name = "monitor", .arguments_json = "{\"action\":\"list\"}" },
        .{ .id = "u3", .name = "monitor", .arguments_json = "{\"action\":\"stop\",\"id\":\"mon-1\"}" },
        .{ .id = "u4", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"command\":\"echo hi\"}", .carried_by = "toolbox" },
    }) |call| {
        const out = try monitorStartReadmissionOutcome(yolo_in, arena, call);
        try std.testing.expectEqual(ToolPermissionDecision.permission_required, out.decision);
        try std.testing.expect(out.execution_authority == null);
    }

    // Malformed start arguments fail closed with tool_failure and no execution authority.
    for ([_]ToolCall{
        .{ .id = "bad1", .name = "monitor", .arguments_json = "{\"action\":\"start\"}" },
        .{ .id = "bad2", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"every\":\"1s\",\"command\":\"echo hi\"}" },
        .{ .id = "bad3", .name = "monitor", .arguments_json = "{\"action\":\"start\",\"every\":\"5m\",\"command\":\"echo hi\",\"prompt\":\"Check\"}" },
    }) |call| {
        const out = try monitorStartReadmissionOutcome(yolo_in, arena, call);
        try std.testing.expect(out.decision.isDenied());
        try std.testing.expect(out.tool_failure != null);
        try std.testing.expect(out.execution_authority == null);
    }
}

test "automatic review refreshes once on refreshable 401 before prompting and skips 403, identical token, and cancel" {
    const ScriptedProvider = struct {
        mode: enum { unauth_then_clear, unauth_twice, forbidden, host_managed },
        sends: usize = 0,
        last_token: []const u8 = "",
        last_tenant: ?[]const u8 = null,

        fn review(
            raw: ?*anyopaque,
            alloc: Allocator,
            provider_input: permission_auto_classifier.ProviderInput,
            request: permission_auto_classifier.ReviewRequest,
        ) anyerror!permission_auto_classifier.ParseOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.sends += 1;
            self.last_token = try alloc.dupe(u8, provider_input.credential);
            self.last_tenant = provider_input.tenant;
            const log = request.attempt_log.?;
            switch (self.mode) {
                .unauth_then_clear => if (self.sends == 1) {
                    log.items[log.len] = .{ .result = .permanent_failure, .elapsed_ms = 1, .http_status = 401, .authentication_rejected = true };
                    log.len += 1;
                    return .{ .invalid = .transport_permanent };
                } else return .{ .valid = .{ .risk = .low, .decision = .clear, .rationale = "ok" } },
                .unauth_twice, .host_managed => {
                    log.items[log.len] = .{ .result = .permanent_failure, .elapsed_ms = 1, .http_status = 401, .authentication_rejected = true };
                    log.len += 1;
                    return .{ .invalid = .transport_permanent };
                },
                .forbidden => {
                    log.items[log.len] = .{ .result = .permanent_failure, .elapsed_ms = 1, .http_status = 403, .authentication_rejected = false };
                    log.len += 1;
                    return .{ .invalid = .transport_permanent };
                },
            }
        }
    };
    const ScriptedRefresher = struct {
        calls: usize = 0,
        return_token: ?[]const u8 = "fresh-token",
        return_tenant: ?[]const u8 = "team-new",
        cancel_during: ?*std.atomic.Value(bool) = null,

        fn renew(
            raw: *anyopaque,
            _: ?types.CredentialSource,
            _: ?[]const u8,
            _: []const u8,
        ) error{OutOfMemory}!?permission_auto_classifier.RefreshedCredential {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.cancel_during) |flag| {
                flag.store(true, .seq_cst);
                return null;
            }
            const token = self.return_token orelse return null;
            return .{ .token = token, .tenant = self.return_tenant };
        }
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    const call = ToolCall{ .id = "c1", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"touch x\"}" };

    // 1. 401 -> refresh returns new token -> replays once and clears without prompting.
    {
        var provider = ScriptedProvider{ .mode = .unauth_then_clear };
        var refresher = ScriptedRefresher{};
        var prompter = RecordingPrompter{};
        var input = testInputWithClassifier(&worker, .{
            .provider = .{ .context = &provider, .review_fn = ScriptedProvider.review },
            .provider_input = .{ .credential = "stale-token", .credential_source = .fx_login, .tenant = "team-old" },
        });
        input.permission_prompter = prompter.parentPrompter();
        input.permission_review_turn.?.credential_refresher = .{ .context = &refresher, .renew_fn = ScriptedRefresher.renew };
        const out = try requestPermissionOutcome(input, arena, call, .auto, &.{});
        try std.testing.expectEqual(ToolPermissionDecision.once, out.decision);
        try std.testing.expectEqual(@as(usize, 1), refresher.calls);
        try std.testing.expectEqual(@as(usize, 2), provider.sends);
        try std.testing.expectEqual(@as(usize, 0), prompter.calls);
        try std.testing.expectEqualStrings("fresh-token", provider.last_token);
        try std.testing.expectEqualStrings("team-new", provider.last_tenant.?);
    }

    // 2. 401 -> refresh returns identical token -> no replay, prompts once.
    {
        var provider = ScriptedProvider{ .mode = .unauth_twice };
        var refresher = ScriptedRefresher{ .return_token = "stale-token", .return_tenant = null };
        var prompter = RecordingPrompter{};
        var input = testInputWithClassifier(&worker, .{
            .provider = .{ .context = &provider, .review_fn = ScriptedProvider.review },
            .provider_input = .{ .credential = "stale-token", .credential_source = .fx_login },
        });
        input.permission_prompter = prompter.parentPrompter();
        input.permission_review_turn.?.credential_refresher = .{ .context = &refresher, .renew_fn = ScriptedRefresher.renew };
        _ = try requestPermissionOutcome(input, arena, call, .auto, &.{});
        try std.testing.expectEqual(@as(usize, 1), refresher.calls);
        try std.testing.expectEqual(@as(usize, 1), provider.sends);
        try std.testing.expectEqual(@as(usize, 1), prompter.calls);
    }

    // 3. 401 -> refresh returns new token -> replay still 401 -> stops at 2 sends, 1 refresh, prompts once.
    {
        var provider = ScriptedProvider{ .mode = .unauth_twice };
        var refresher = ScriptedRefresher{ .return_token = "still-bad", .return_tenant = null };
        var prompter = RecordingPrompter{};
        var input = testInputWithClassifier(&worker, .{
            .provider = .{ .context = &provider, .review_fn = ScriptedProvider.review },
            .provider_input = .{ .credential = "stale-token", .credential_source = .fx_login, .tenant = "keep-team" },
        });
        input.permission_prompter = prompter.parentPrompter();
        input.permission_review_turn.?.credential_refresher = .{ .context = &refresher, .renew_fn = ScriptedRefresher.renew };
        _ = try requestPermissionOutcome(input, arena, call, .auto, &.{});
        try std.testing.expectEqual(@as(usize, 1), refresher.calls);
        try std.testing.expectEqual(@as(usize, 2), provider.sends);
        try std.testing.expectEqual(@as(usize, 1), prompter.calls);
        try std.testing.expectEqualStrings("keep-team", provider.last_tenant.?);
    }

    // 4. 403 forbidden -> never calls refresher.
    {
        var provider = ScriptedProvider{ .mode = .forbidden };
        var refresher = ScriptedRefresher{};
        var input = testInputWithClassifier(&worker, .{
            .provider = .{ .context = &provider, .review_fn = ScriptedProvider.review },
            .provider_input = .{ .credential = "stale-token", .credential_source = .fx_login },
        });
        input.permission_review_turn.?.credential_refresher = .{ .context = &refresher, .renew_fn = ScriptedRefresher.renew };
        _ = try requestPermissionOutcome(input, arena, call, .auto, &.{});
        try std.testing.expectEqual(@as(usize, 0), refresher.calls);
        try std.testing.expectEqual(@as(usize, 1), provider.sends);
    }

    // 5. host_managed credential -> never calls refresher.
    {
        var provider = ScriptedProvider{ .mode = .host_managed };
        var refresher = ScriptedRefresher{};
        var input = testInputWithClassifier(&worker, .{
            .provider = .{ .context = &provider, .review_fn = ScriptedProvider.review },
            .provider_input = .{ .credential = "", .credential_source = .host_managed },
        });
        input.permission_review_turn.?.credential_refresher = .{ .context = &refresher, .renew_fn = ScriptedRefresher.renew };
        _ = try requestPermissionOutcome(input, arena, call, .auto, &.{});
        try std.testing.expectEqual(@as(usize, 0), refresher.calls);
        try std.testing.expectEqual(@as(usize, 1), provider.sends);
    }

    // 6. cancel_flag set during refresh -> returns error.Cancelled without replaying or prompting.
    {
        var cancel = std.atomic.Value(bool).init(false);
        var provider = ScriptedProvider{ .mode = .unauth_twice };
        var refresher = ScriptedRefresher{ .cancel_during = &cancel };
        var prompter = RecordingPrompter{};
        var input = testInputWithClassifier(&worker, .{
            .provider = .{ .context = &provider, .review_fn = ScriptedProvider.review },
            .provider_input = .{ .credential = "stale-token", .credential_source = .fx_login, .cancel_flag = &cancel },
        });
        input.permission_prompter = prompter.parentPrompter();
        input.permission_review_turn.?.credential_refresher = .{ .context = &refresher, .renew_fn = ScriptedRefresher.renew };
        try std.testing.expectError(error.Cancelled, requestPermissionOutcome(input, arena, call, .auto, &.{}));
        try std.testing.expectEqual(@as(usize, 1), refresher.calls);
        try std.testing.expectEqual(@as(usize, 1), provider.sends);
        try std.testing.expectEqual(@as(usize, 0), prompter.calls);
    }

    // 7. renew_fn frees the caller's old heap-allocated credential, account_id, and tenant
    // (as cli_ask / agent_adapter Credential.deinit does); replay still sees valid copies.
    {
        const FreeingRefresher = struct {
            alloc: Allocator,
            old_token: []u8,
            old_account: []u8,
            old_tenant: []u8,
            freed: bool = false,

            fn renew(
                raw: *anyopaque,
                _: ?types.CredentialSource,
                _: ?[]const u8,
                _: []const u8,
            ) error{OutOfMemory}!?permission_auto_classifier.RefreshedCredential {
                const self: *@This() = @ptrCast(@alignCast(raw));
                self.alloc.free(self.old_token);
                self.alloc.free(self.old_account);
                self.alloc.free(self.old_tenant);
                self.freed = true;
                return .{ .token = "fresh-after-free", .tenant = null };
            }
        };
        const AccountCheckProvider = struct {
            sends: usize = 0,
            replay_account: []const u8 = "",
            replay_tenant: []const u8 = "",

            fn review(
                raw: ?*anyopaque,
                alloc: Allocator,
                provider_input: permission_auto_classifier.ProviderInput,
                request: permission_auto_classifier.ReviewRequest,
            ) anyerror!permission_auto_classifier.ParseOutcome {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                self.sends += 1;
                if (self.sends == 1) {
                    const log = request.attempt_log.?;
                    log.items[log.len] = .{ .result = .permanent_failure, .elapsed_ms = 1, .http_status = 401, .authentication_rejected = true };
                    log.len += 1;
                    return .{ .invalid = .transport_permanent };
                }
                self.replay_account = try alloc.dupe(u8, provider_input.account_id.?);
                self.replay_tenant = try alloc.dupe(u8, provider_input.tenant.?);
                return .{ .valid = .{ .risk = .low, .decision = .clear, .rationale = "ok" } };
            }
        };
        const old_token = try std.testing.allocator.dupe(u8, "old-heap-token");
        const old_account = try std.testing.allocator.dupe(u8, "old-heap-account");
        const old_tenant = try std.testing.allocator.dupe(u8, "old-heap-tenant");
        var refresher = FreeingRefresher{ .alloc = std.testing.allocator, .old_token = old_token, .old_account = old_account, .old_tenant = old_tenant };
        errdefer if (!refresher.freed) {
            std.testing.allocator.free(old_token);
            std.testing.allocator.free(old_account);
            std.testing.allocator.free(old_tenant);
        };
        var provider = AccountCheckProvider{};
        var input = testInputWithClassifier(&worker, .{
            .provider = .{ .context = &provider, .review_fn = AccountCheckProvider.review },
            .provider_input = .{ .credential = old_token, .credential_source = .fx_login, .account_id = old_account, .tenant = old_tenant },
        });
        input.permission_review_turn.?.credential_refresher = .{ .context = &refresher, .renew_fn = FreeingRefresher.renew };
        const out = try requestPermissionOutcome(input, arena, call, .auto, &.{});
        try std.testing.expectEqual(ToolPermissionDecision.once, out.decision);
        try std.testing.expect(refresher.freed);
        try std.testing.expectEqualStrings("old-heap-account", provider.replay_account);
        try std.testing.expectEqualStrings("old-heap-tenant", provider.replay_tenant);
    }

    // 8. cancel_flag already set before refresh -> returns error.Cancelled without calling renew_fn.
    {
        var cancel = std.atomic.Value(bool).init(true);
        var provider = ScriptedProvider{ .mode = .unauth_twice };
        var refresher = ScriptedRefresher{};
        var input = testInputWithClassifier(&worker, .{
            .provider = .{ .context = &provider, .review_fn = ScriptedProvider.review },
            .provider_input = .{ .credential = "stale-token", .credential_source = .fx_login, .cancel_flag = &cancel },
        });
        input.permission_review_turn.?.credential_refresher = .{ .context = &refresher, .renew_fn = ScriptedRefresher.renew };
        try std.testing.expectError(error.Cancelled, requestPermissionOutcome(input, arena, call, .auto, &.{}));
        try std.testing.expectEqual(@as(usize, 0), refresher.calls);
        try std.testing.expectEqual(@as(usize, 1), provider.sends);
    }
}

test "revalidation keeps exact approval for shell reload across mode toggle and rejects changed command, epoch, or deny" {
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var recording = RecordingPrompter{ .decision = .always };
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.permission_prompter = recording.prompter();
    const call: ToolCall = .{
        .id = "reload-reval-always",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf ok > marker.txt\",\"reload\":true}",
    };

    const initial = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.always, initial.decision);
    try std.testing.expectEqual(@as(?u64, null), initial.execution_authority.?.run_command.shell_allowed.grant_epoch);

    const reval_auto = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .auto,
        &.{},
        initial.execution_authority.?,
        initial.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.always, reval_auto.decision);
    try std.testing.expectEqual(initial.human_approval.kind, reval_auto.human_approval.kind);
    try std.testing.expectEqual(@as(?u64, null), reval_auto.execution_authority.?.run_command.shell_allowed.grant_epoch);

    const reval_ask = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .ask,
        &.{},
        initial.execution_authority.?,
        initial.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.always, reval_ask.decision);
    try std.testing.expectEqual(@as(?u64, null), reval_ask.execution_authority.?.run_command.shell_allowed.grant_epoch);

    // Configured ask rule still reuses the exact prior approval without binding grant_epoch on reload.
    var ask_rules = [_]types.PermissionRule{.{ .permission = @constCast("bash"), .pattern = @constCast("*"), .action = .ask }};
    input.permission_rules = .{ .rules = &ask_rules };
    const reval_ask_rule = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .ask,
        &.{},
        initial.execution_authority.?,
        initial.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.always, reval_ask_rule.decision);
    try std.testing.expectEqual(@as(?u64, null), reval_ask_rule.execution_authority.?.run_command.shell_allowed.grant_epoch);
    input.permission_rules = .{};

    // Once approval is also preserved across mode toggle.
    recording.decision = .once;
    const once_call: ToolCall = .{
        .id = "reload-reval-once",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf once > marker.txt\",\"reload\":true}",
    };
    const once_initial = try requestPermissionOutcome(input, arena, once_call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 2), recording.calls);
    const once_reval = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        once_call,
        .auto,
        &.{},
        once_initial.execution_authority.?,
        once_initial.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 2), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, once_reval.decision);
    try std.testing.expectEqual(@as(?u64, null), once_reval.execution_authority.?.run_command.shell_allowed.grant_epoch);

    // A fresh request with local_grants still ignores grants_apply on reload.
    const carried = try exactApprovalLocalGrants(input, arena, call, &.{}, initial.execution_authority.?, initial.human_approval);
    _ = try requestPermissionOutcome(input, arena, call, .ask, carried);
    try std.testing.expectEqual(@as(usize, 3), recording.calls);

    // A modified command re-prompts and is refused.
    const modified: ToolCall = .{
        .id = "reload-reval-mod",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf bad > marker.txt\",\"reload\":true}",
    };
    const mod_reval = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        modified,
        .ask,
        &.{},
        initial.execution_authority.?,
        initial.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 4), recording.calls);
    try std.testing.expect(mod_reval.decision.isDenied());

    // A deny rule still denies without prompting.
    var deny_rules = [_]types.PermissionRule{.{ .permission = @constCast("bash"), .pattern = @constCast("*"), .action = .deny }};
    input.permission_rules = .{ .rules = &deny_rules };
    const denied = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .ask,
        &.{},
        initial.execution_authority.?,
        initial.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 4), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, denied.decision);
    input.permission_rules = .{};

    // Advancing the shell approval epoch forces a re-prompt.
    shell_snapshot.processOwner().markDirty(.user_reload);
    _ = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .ask,
        &.{},
        initial.execution_authority.?,
        initial.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 5), recording.calls);
}

test "revalidation keeps exact approval for PreToolUse hook ask on shell and file mutations and reprompts on change or deny" {
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var recording = RecordingPrompter{ .decision = .once };
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.workspace_root = workspace;
    input.permission_prompter = recording.prompter();
    input.permission_review_turn.?.hook_permission = .ask;

    const shell_call: ToolCall = .{
        .id = "hook-ask-shell",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch hook_ok.txt\"}",
    };
    const shell_init = try requestPermissionOutcome(input, arena, shell_call, .yolo, &.{});
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    for ([_]PermissionMode{ .ask, .auto, .yolo }) |mode| {
        const reval = try revalidateLiveActionPermissionOutcome(
            input,
            arena,
            shell_call,
            mode,
            &.{},
            shell_init.execution_authority.?,
            shell_init.human_approval,
        );
        try std.testing.expectEqual(@as(usize, 1), recording.calls);
        try std.testing.expectEqual(ToolPermissionDecision.once, reval.decision);
    }

    const shell_mod: ToolCall = .{
        .id = "hook-ask-shell-mod",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch hook_bad.txt\"}",
    };
    const shell_mod_reval = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        shell_mod,
        .yolo,
        &.{},
        shell_init.execution_authority.?,
        shell_init.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 2), recording.calls);
    try std.testing.expect(shell_mod_reval.decision.isDenied());

    var deny_rules = [_]types.PermissionRule{.{ .permission = @constCast("bash"), .pattern = @constCast("*"), .action = .deny }};
    input.permission_rules = .{ .rules = &deny_rules };
    const shell_denied = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        shell_call,
        .ask,
        &.{},
        shell_init.execution_authority.?,
        shell_init.human_approval,
    );
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, shell_denied.decision);
    input.permission_rules = .{};

    // File mutation with PreToolUse hook ask.
    const note_path = try std.Io.Dir.path.join(arena, &.{ workspace, "note.txt" });
    const write_v1: ToolCall = .{
        .id = "hook-ask-file",
        .name = "write_file",
        .arguments_json = try arena.print("{{\"path\":\"{s}\",\"content\":\"v1\\n\"}}", .{note_path}),
    };
    const write_v2: ToolCall = .{
        .id = "hook-ask-file",
        .name = "write_file",
        .arguments_json = try arena.print("{{\"path\":\"{s}\",\"content\":\"v2\\n\"}}", .{note_path}),
    };
    const file_init = try requestPermissionOutcome(input, arena, write_v1, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 3), recording.calls);
    for ([_]PermissionMode{ .auto, .yolo, .ask }) |mode| {
        const reval = try revalidateLiveActionPermissionOutcome(
            input,
            arena,
            write_v1,
            mode,
            &.{},
            file_init.execution_authority.?,
            file_init.human_approval,
        );
        try std.testing.expectEqual(@as(usize, 3), recording.calls);
        try std.testing.expectEqual(ToolPermissionDecision.once, reval.decision);
    }

    // Modified after_content re-prompts.
    _ = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        write_v2,
        .ask,
        &.{},
        file_init.execution_authority.?,
        file_init.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 4), recording.calls);

    // Saved-session deny still denies.
    const key = try permissionStateKeyForPreparedFileMutation(arena, file_init.execution_authority.?.file_mutation.prepared.?);
    var empty: session_permission_state.State = .{};
    defer empty.deinit(alloc);
    var applied = try session_permission_state.apply(alloc, empty, .{ .set = .{
        .key = key,
        .display_identity = "note.txt",
        .decision = .deny,
        .expected_generation = null,
    } });
    var denied_state = applied.takeApplied() orelse return error.TestExpectedAppliedState;
    defer denied_state.deinit(alloc);
    input.session_permission_state = &denied_state;
    const file_denied = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        write_v1,
        .yolo,
        &.{},
        file_init.execution_authority.?,
        file_init.human_approval,
    );
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, file_denied.decision);
}

test "revalidation keeps exact approval for control file across mode toggle and reprompts on change or deny" {
    const alloc = std.testing.allocator;
    var fx: ControlFileFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var person = RecordingPrompter{ .decision = .once };
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.workspace_root = fx.workspace;
    input.permission_prompter = person.personPrompter();

    const profile_v1 = try fx.call(arena, "cf-reval", ".fx/agents/loose/profile.json", "{\"description\":\"d\",\"permission_mode\":\"full-access\"}");
    const profile_v2 = try fx.call(arena, "cf-reval", ".fx/agents/loose/profile.json", "{\"description\":\"changed\",\"permission_mode\":\"full-access\"}");

    const initial = try requestPermissionOutcome(input, arena, profile_v1, .yolo, &.{});
    try std.testing.expectEqual(@as(usize, 1), person.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, initial.decision);
    try std.testing.expect(initial.execution_authority.?.file_mutation.control_file != .none);

    for ([_]PermissionMode{ .ask, .auto, .yolo }) |mode| {
        const reval = try revalidateLiveActionPermissionOutcome(
            input,
            arena,
            profile_v1,
            mode,
            &.{},
            initial.execution_authority.?,
            initial.human_approval,
        );
        try std.testing.expectEqual(@as(usize, 1), person.calls);
        try std.testing.expectEqual(ToolPermissionDecision.once, reval.decision);
    }

    // Modified after_content re-prompts.
    _ = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        profile_v2,
        .yolo,
        &.{},
        initial.execution_authority.?,
        initial.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 2), person.calls);

    // Prior auth with control_file == .none cannot satisfy a control-file prompt.
    var non_control = initial.execution_authority.?;
    non_control.file_mutation.control_file = .none;
    _ = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        profile_v1,
        .yolo,
        &.{},
        non_control,
        initial.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 3), person.calls);

    // Saved-session deny still denies.
    const key = try permissionStateKeyForPreparedFileMutation(arena, initial.execution_authority.?.file_mutation.prepared.?);
    var empty: session_permission_state.State = .{};
    defer empty.deinit(alloc);
    var applied = try session_permission_state.apply(alloc, empty, .{ .set = .{
        .key = key,
        .display_identity = "profile.json",
        .decision = .deny,
        .expected_generation = null,
    } });
    var denied_state = applied.takeApplied() orelse return error.TestExpectedAppliedState;
    defer denied_state.deinit(alloc);
    input.session_permission_state = &denied_state;
    const denied = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        profile_v1,
        .yolo,
        &.{},
        initial.execution_authority.?,
        initial.human_approval,
    );
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, denied.decision);
}

test "revalidation keeps exact approval when mcpSavedDecision returns ask across mode toggle" {
    const Catalog = struct {
        fn hasTool(_: *anyopaque, _: []const u8, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) tool_mcp_runtime.LookupError!tool_mcp_runtime.ToolAvailability {
            return .available;
        }
        fn permission(_: *anyopaque, arena: Allocator, alias: []const u8, _: types.PermissionRuleSet, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) tool_mcp_runtime.LookupError!tool_mcp_runtime.PermissionLookup {
            return .{ .found = .{
                .name = try arena.dupe(u8, "mcp_files_delete"),
                .alias = try arena.dupe(u8, alias),
                .identity = try arena.dupe(u8, "5:filesdelete"),
            } };
        }
    };
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    const alias = "mcp_files_delete_0123456789abcdef";
    const advertised = [_][]const u8{alias};
    const call: ToolCall = .{ .id = "mcp-ask-reval", .name = alias, .arguments_json = "{}" };
    var catalog = Catalog{};
    var recording = RecordingPrompter{ .decision = .once };

    const key = try mcpStateKey(arena, "mcp_files_delete", "{}", "mcp_files_delete");
    var empty: session_permission_state.State = .{};
    defer empty.deinit(alloc);
    var applied = try session_permission_state.apply(alloc, empty, .{ .set = .{
        .key = key,
        .display_identity = "mcp_files_delete",
        .decision = .allow,
        .expected_generation = null,
    } });
    var saved_state = applied.takeApplied() orelse return error.TestExpectedAppliedState;
    defer saved_state.deinit(alloc);

    var input: Input = .{
        .workspace_root = "/tmp/workspace",
        .permission_grants = &.{},
        .permission_rules = .{},
        .session_permission_state = &saved_state,
        .permission_prompter = recording.prompter(),
        .worker = &worker,
        .tool_registry = test_admission_registry,
        .advertised_dynamic_tool_names = &advertised,
        .mcp_runtime = .{ .context = @ptrCast(&catalog), .has_tool = Catalog.hasTool, .permission = Catalog.permission },
    };

    const initial = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, initial.decision);

    for ([_]PermissionMode{ .auto, .ask }) |mode| {
        const reval = try revalidateLiveActionPermissionOutcome(
            input,
            arena,
            call,
            mode,
            &.{},
            initial.execution_authority.?,
            initial.human_approval,
        );
        try std.testing.expectEqual(@as(usize, 1), recording.calls);
        try std.testing.expectEqual(ToolPermissionDecision.once, reval.decision);
    }

    var deny_rules = [_]types.PermissionRule{.{ .permission = @constCast("mcp_files_delete"), .pattern = @constCast("*"), .action = .deny }};
    input.permission_rules = .{ .rules = &deny_rules };
    const denied = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        call,
        .ask,
        &.{},
        initial.execution_authority.?,
        initial.human_approval,
    );
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, denied.decision);
}

test "revalidation reprompts when control-file ancestor inode or prepared kind changes" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fx: ControlFileFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    try fx.tmp.dir.createDirPath(io_mod.getIo(), "home/.fx/agents");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var person = RecordingPrompter{ .decision = .once };
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.workspace_root = fx.workspace;
    input.permission_prompter = person.personPrompter();

    const profile_call = try fx.call(arena, "cf-inode", ".fx/agents/loose/profile.json", "{\"description\":\"d\",\"permission_mode\":\"full-access\"}");
    const initial = try requestPermissionOutcome(input, arena, profile_call, .yolo, &.{});
    try std.testing.expectEqual(@as(usize, 1), person.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, initial.decision);

    // Changing only prepared.kind must force a fresh prompt even when paths and content match.
    var other_kind = initial.execution_authority.?;
    other_kind.file_mutation.prepared.?.kind = if (other_kind.file_mutation.prepared.?.kind == .write) .edit else .write;
    _ = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        profile_call,
        .yolo,
        &.{},
        other_kind,
        initial.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 2), person.calls);

    // Swapping an existing ancestor directory inode (keeping the old directory so the
    // inode cannot be reused) must force a fresh prompt on revalidation.
    try fx.tmp.dir.rename("home/.fx/agents", fx.tmp.dir, "home/.fx/agents-old", io_mod.getIo());
    try fx.tmp.dir.createDirPath(io_mod.getIo(), "home/.fx/agents");
    _ = try revalidateLiveActionPermissionOutcome(
        input,
        arena,
        profile_call,
        .yolo,
        &.{},
        initial.execution_authority.?,
        initial.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 3), person.calls);

    // An `.ordinary` prior authority must not bypass fingerprint matching for a shell command.
    var shell_prompter = RecordingPrompter{ .decision = .once };
    var shell_input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    shell_input.permission_prompter = shell_prompter.prompter();
    const reload_call: ToolCall = .{
        .id = "reload-ordinary",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf ok > m.txt\",\"reload\":true}",
    };
    const shell_init = try requestPermissionOutcome(shell_input, arena, reload_call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), shell_prompter.calls);
    _ = try revalidateLiveActionPermissionOutcome(
        shell_input,
        arena,
        reload_call,
        .ask,
        &.{},
        .ordinary,
        shell_init.human_approval,
    );
    try std.testing.expectEqual(@as(usize, 2), shell_prompter.calls);
}

test "shell input admission returns non-TTY error for running captured sessions and no longer running for exited ones" {
    if (comptime !builtin_tools_built or (builtin.target.os.tag != .macos and builtin.target.os.tag != .linux)) return;
    const managed_execution = @import("../execution/managed_execution.zig");
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "session", std.Io.File.Permissions.fromMode(0o700));
    var session_dir = try tmp.dir.openDir(std.testing.io, "session", .{ .iterate = true, .follow_symlinks = false });
    defer session_dir.close(std.testing.io);
    const session_path = try io_mod.dirRealpathAlloc(arena, tmp.dir, "session");
    var capability = try session_child_store.SessionChildCapability.initForTesting(alloc, session_dir, session_path, .writable, .{});
    defer capability.deinit();

    const makeAuthority = struct {
        fn forCommand(cmd: []const u8) command_admission.CommandExecutionAuthority {
            return .{ .shell_allowed = .{
                .fingerprint = .init(.{
                    .command = cmd,
                    .resolved_cwd = "/tmp",
                    .target_os = builtin.target.os.tag,
                    .environment = .legacy,
                }),
                .source = .yolo,
            } };
        }
    }.forCommand;

    var runtime = managed_execution.Runtime.init(alloc);
    defer runtime.deinit();

    var running_started = try runtime.startCaptured(alloc, .{
        .execution_id = "captured-running",
        .command = "sleep 30",
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = makeAuthority("sleep 30"),
        .max_output_bytes = 4096,
        .timeout_ms = 30_000,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
    });
    defer running_started.deinit(alloc);
    try runtime.commitDelivery(running_started.snapshot.execution_id, running_started.reservation_id);

    var exited_started = try runtime.startCaptured(alloc, .{
        .execution_id = "captured-exited",
        .command = "true",
        .cwd = "/tmp",
        .environment = .legacy,
        .authority = makeAuthority("true"),
        .max_output_bytes = 4096,
        .timeout_ms = 5_000,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
    });
    defer exited_started.deinit(alloc);
    try runtime.commitDelivery(exited_started.snapshot.execution_id, exited_started.reservation_id);
    if (exited_started.snapshot.state == .running) {
        var waited = try runtime.wait(alloc, "captured-exited", 5_000, null);
        defer waited.deinit(alloc);
        try std.testing.expect(waited.snapshot.state != .running);
        try runtime.commitDelivery(waited.snapshot.execution_id, waited.reservation_id);
    }

    var tty_started = try runtime.registerTty(alloc, .{
        .execution_id = "tty-missing",
        .command = "sh",
        .state = .running,
        .max_output_bytes = 64,
        .published_running = true,
    });
    defer tty_started.deinit(alloc);
    try runtime.commitDelivery(tty_started.snapshot.execution_id, tty_started.reservation_id);

    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify));
    input.tool_registry = .{ .tools = &.{test_builtin_tools.shell} };
    input.terminal_review_context = .{
        .alloc = alloc,
        .lifecycle_allocator = alloc,
        .terminal_client = undefined,
        .managed_runtime = &runtime,
        .owner = &capability,
        .durable_session_id = "review-session",
        .workspace_root = input.workspace_root,
        .transport_role = .headless,
        .max_output_bytes = 0,
    };

    const running_call: ToolCall = .{ .id = "cap-run", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"captured-running\",\"chars\":\"x\\n\"}" };
    const exited_call: ToolCall = .{ .id = "cap-exit", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"captured-exited\",\"chars\":\"x\\n\"}" };
    const missing_call: ToolCall = .{ .id = "missing", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"unknown-id\",\"chars\":\"x\\n\"}" };
    const tty_call: ToolCall = .{ .id = "tty-miss", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"tty-missing\",\"chars\":\"x\\n\"}" };
    const invalid_id_call: ToolCall = .{ .id = "bad-id", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"../escape\",\"chars\":\"x\\n\"}" };

    try std.testing.expectError(error.ShellInputNotTty, shellInputReceiver(input, arena, running_call));
    const running_outcome = try requestPermissionOutcome(input, arena, running_call, .auto, &.{});
    try std.testing.expect(running_outcome.decision.isDenied());
    try std.testing.expect(running_outcome.execution_authority == null);
    const running_msg = running_outcome.tool_failure orelse return error.TestExpectedToolFailure;
    try std.testing.expect(std.mem.find(u8, running_msg, "captured-running") != null);
    try std.testing.expect(std.mem.find(u8, running_msg, "non-TTY") != null);
    try std.testing.expect(std.mem.find(u8, running_msg, "InvalidBackend") != null);
    try std.testing.expect(std.mem.find(u8, running_msg, "Nothing was sent.") != null);
    try std.testing.expect(std.mem.find(u8, running_msg, "no longer running") == null);
    try std.testing.expect(std.mem.find(u8, running_msg, "review_evidence_incomplete") == null);
    try std.testing.expect(std.mem.find(u8, running_msg, "ShellInputSessionEnded") == null);
    try std.testing.expect(std.mem.find(u8, running_msg, "TerminalRecordNotFound") == null);

    try std.testing.expectError(error.ShellInputSessionEnded, shellInputReceiver(input, arena, exited_call));
    const exited_outcome = try requestPermissionOutcome(input, arena, exited_call, .auto, &.{});
    try std.testing.expect(exited_outcome.decision.isDenied());
    try std.testing.expect(exited_outcome.execution_authority == null);
    const exited_msg = exited_outcome.tool_failure orelse return error.TestExpectedToolFailure;
    try std.testing.expect(std.mem.find(u8, exited_msg, "no longer running") != null);

    // Empty or omitted chars continues polling without hitting the reviewer.
    for ([_][]const u8{
        "{\"action\":\"interact\",\"session_id\":\"captured-running\",\"chars\":\"\"}",
        "{\"action\":\"interact\",\"session_id\":\"captured-running\"}",
    }) |args_json| {
        const poll_call: ToolCall = .{ .id = "poll", .name = "shell", .arguments_json = args_json };
        const poll_outcome = try requestPermissionOutcome(input, arena, poll_call, .auto, &.{});
        try std.testing.expectEqual(ToolPermissionDecision.once, poll_outcome.decision);
        try std.testing.expect(poll_outcome.tool_failure == null);
    }

    // Configured deny rules still win before backend inspection.
    var deny_rules = [_]types.PermissionRule{.{
        .permission = @constCast("terminal"),
        .pattern = @constCast("*"),
        .action = .deny,
    }};
    var denied_input = input;
    denied_input.permission_rules = .{ .rules = &deny_rules };
    const denied_outcome = try requestPermissionOutcome(denied_input, arena, running_call, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, denied_outcome.decision);
    try std.testing.expect(denied_outcome.tool_failure == null);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);

    // Missing IDs, TTY sessions lacking a terminal record, invalid IDs, and
    // corrupt terminal records all return null so review stays fail-closed.
    try std.testing.expectEqual(@as(?permission_auto_classifier.ShellInputReceiver, null), try shellInputReceiver(input, arena, missing_call));
    try std.testing.expectEqual(@as(?permission_auto_classifier.ShellInputReceiver, null), try shellInputReceiver(input, arena, tty_call));
    try std.testing.expectEqual(@as(?permission_auto_classifier.ShellInputReceiver, null), try shellInputReceiver(input, arena, invalid_id_call));

    try capability.atomicReplace(alloc, .terminal_state, "record-captured-running.json", "{");
    try std.testing.expectEqual(@as(?permission_auto_classifier.ShellInputReceiver, null), try shellInputReceiver(input, arena, running_call));

    // Session IDs are rendered through terminalSafe (RULES S8).
    const ansi_call: ToolCall = .{ .id = "ansi", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"\\u001b[31mcap\\u001b[0m\",\"chars\":\"x\\n\"}" };
    const ansi_text = try shellInputNotTtyText(arena, ansi_call);
    try std.testing.expect(std.mem.findScalar(u8, ansi_text, 0x1b) == null);
    try std.testing.expect(std.mem.find(u8, ansi_text, "non-TTY") != null);
}

test "oversized write_file overwrite diff returns actionable advice without prompting" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const makeLines = struct {
        fn build(a: Allocator, prefix: []const u8, count: usize) ![]u8 {
            var out: std.Io.Writer.Allocating = .init(a);
            for (0..count) |i| {
                try out.writer.print("{s}_{d:0>5}_", .{ prefix, i });
                try out.writer.splatByteAll('x', 70);
                try out.writer.writeByte('\n');
            }
            return out.toOwnedSlice();
        }
    }.build;

    const old_large = try makeLines(arena, "OLD", 512);
    const new_large = try makeLines(arena, "NEW", 1024);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "external/target.txt", .data = old_large });
    const target_path = try std.Io.Dir.path.join(arena, &.{ external, "target.txt" });

    // Real Reviewer.review with a transport that must not be called when evidence is incomplete.
    const NoSend = struct {
        sends: usize = 0,
        fn build(_: *anyopaque, a: Allocator, _: []const u8, _: []const u8, _: []const types.ChatMessage, _: []const types.ChatMessage, _: []const types.ChatMessage, _: []const u8, _: std.Io.Clock.Timestamp, _: *std.atomic.Value(bool)) anyerror![]u8 {
            return a.dupe(u8, "{}");
        }
        fn send(raw: *anyopaque, a: Allocator, _: []const u8, _: []const u8, _: std.Io.Clock.Timestamp, _: *std.atomic.Value(bool)) error{OutOfMemory}!permission_auto_classifier.TransportOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.sends += 1;
            const args = try a.dupe(u8, "{\"decision\":\"clear\",\"rationale\":\"ok\"}");
            const id = try a.dupe(u8, "r1");
            const name = try a.dupe(u8, permission_auto_classifier.tool_name);
            const calls = try a.alloc(ToolCall, 1);
            calls[0] = .{ .id = id, .name = name, .arguments_json = args };
            const Box = struct {
                calls: []ToolCall,
                fn deinit(p: *anyopaque, da: Allocator) void {
                    const b: *@This() = @ptrCast(@alignCast(p));
                    for (b.calls) |c| {
                        da.free(c.id);
                        da.free(c.name);
                        da.free(c.arguments_json);
                    }
                    da.free(b.calls);
                    da.destroy(b);
                }
            };
            const box = try a.create(Box);
            box.* = .{ .calls = calls };
            return .{ .completion = .{
                .completion = .{ .tool_calls = calls, .finish_reason = .tool_calls },
                .context = @ptrCast(box),
                .deinit_fn = Box.deinit,
            } };
        }
        fn review(raw: ?*anyopaque, a: Allocator, _: permission_auto_classifier.ProviderInput, req: permission_auto_classifier.ReviewRequest) anyerror!permission_auto_classifier.ParseOutcome {
            return permission_auto_classifier.Reviewer.withTransportModel(.{
                .context = raw.?,
                .build_fn = build,
                .send_fn = send,
            }, null, 1_000, "test/reviewer").review(a, req);
        }
    };

    const jsonCall = struct {
        fn makeWrite(a: Allocator, id: []const u8, path: []const u8, content: []const u8) !ToolCall {
            var out: std.Io.Writer.Allocating = .init(a);
            try out.writer.writeAll("{\"path\":");
            try text_utils.writeJsonCompact(path, &out.writer);
            try out.writer.writeAll(",\"content\":");
            try text_utils.writeJsonCompact(content, &out.writer);
            try out.writer.writeByte('}');
            return .{ .id = id, .name = "write_file", .arguments_json = try out.toOwnedSlice() };
        }
        fn makeEdit(a: Allocator, id: []const u8, path: []const u8, old: []const u8, new: []const u8) !ToolCall {
            var out: std.Io.Writer.Allocating = .init(a);
            try out.writer.writeAll("{\"path\":");
            try text_utils.writeJsonCompact(path, &out.writer);
            try out.writer.writeAll(",\"old_string\":");
            try text_utils.writeJsonCompact(old, &out.writer);
            try out.writer.writeAll(",\"new_string\":");
            try text_utils.writeJsonCompact(new, &out.writer);
            try out.writer.writeByte('}');
            return .{ .id = id, .name = "edit_file", .arguments_json = try out.toOwnedSlice() };
        }
    };

    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);

    const runWith = struct {
        fn inputFor(w: *WorkerRuntime, ws: []const u8, ns: *NoSend, prom: *RecordingPrompter, parent_mode: bool, call: ToolCall) Input {
            var inp = testInputWithClassifier(w, .{
                .provider = .{ .context = @ptrCast(ns), .review_fn = NoSend.review },
                .provider_input = .{ .credential = "k", .credential_source = .ai_gateway_api_key },
            });
            inp.workspace_root = ws;
            inp.permission_prompter = if (parent_mode) prom.parentPrompter() else prom.personPrompter();
            inp.permission_review_turn.?.target_call_id = call.id;
            return inp;
        }
    }.inputFor;

    // 1. Oversized write_file overwrite gets advice naming 64 KiB, observed bytes, diff, and edit_file; never prompts.
    var no_send = NoSend{};
    var prompter = RecordingPrompter{};
    const big_write = try jsonCall.makeWrite(arena, "wf_big", target_path, new_large);
    const pending_big = [_]ToolCall{big_write};
    var inp = runWith(&worker, workspace, &no_send, &prompter, false, big_write);
    inp.permission_review_turn.?.pending_assistant = .{ .role = .assistant, .tool_calls = &pending_big };
    const held = try requestPermissionOutcome(inp, arena, big_write, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.deny, held.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_evidence_incomplete, held.denial_reason.?);
    try std.testing.expect(!unavailableReviewAsks(inp, held));
    try std.testing.expectEqual(@as(usize, 0), no_send.sends);
    try std.testing.expectEqual(@as(usize, 0), prompter.calls);
    const advice = held.review_explanation orelse return error.TestExpectedEqual;
    try std.testing.expect(std.mem.find(u8, advice, "64 KiB") != null);
    try std.testing.expect(std.mem.find(u8, advice, "65536") != null);
    try std.testing.expect(std.mem.find(u8, advice, "diff") != null);
    try std.testing.expect(std.mem.find(u8, advice, "edit_file") != null);
    var expected_review = try diff_mod.FileReview.init(alloc, old_large, new_large);
    defer expected_review.deinit(alloc);
    const expected_bytes = try permission_auto_classifier.serializedFileReviewBytes(alloc, expected_review, null);
    try std.testing.expect(expected_bytes > permission_auto_classifier.max_review_evidence_bytes);
    const bytes_str = try arena.print("{d}", .{expected_bytes});
    try std.testing.expect(std.mem.find(u8, advice, bytes_str) != null);
    var disk_file = try tmp.dir.openFile(io_mod.getIo(), "external/target.txt", .{});
    defer disk_file.close(io_mod.getIo());
    const on_disk = try io_mod.readFileToEnd(alloc, &disk_file, 1024 * 1024);
    defer alloc.free(on_disk);
    try std.testing.expectEqualStrings(old_large, on_disk);

    // 2. Parent prompter also never prompts on evidence_incomplete.
    var parent_prompter = RecordingPrompter{};
    var parent_inp = runWith(&worker, workspace, &no_send, &parent_prompter, true, big_write);
    parent_inp.permission_review_turn.?.pending_assistant = .{ .role = .assistant, .tool_calls = &pending_big };
    const parent_held = try requestPermissionOutcome(parent_inp, arena, big_write, .auto, &.{});
    try std.testing.expect(!unavailableReviewAsks(parent_inp, parent_held));
    try std.testing.expectEqual(@as(usize, 0), parent_prompter.calls);

    // 3. read_file deny halts before reading/diffing and suppresses advice entirely (no byte-length/diff oracle, RULES S1).
    var deny_read = [_]types.PermissionRule{.{
        .permission = @constCast("read"),
        .pattern = @constCast("*"),
        .action = .deny,
    }};
    var denied_inp = inp;
    denied_inp.permission_rules = .{ .rules = &deny_read };
    const denied_held = try requestPermissionOutcome(denied_inp, arena, big_write, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, denied_held.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.permission_required, denied_held.denial_reason.?);
    try std.testing.expect(denied_held.execution_authority == null);
    try std.testing.expect(denied_held.review_explanation == null);
    try std.testing.expectEqual(@as(usize, 0), no_send.sends);

    // 4. Sensitive brand-new file (preimage == .absent) > 64 KiB stays bare.
    const bashrc_path = try std.Io.Dir.path.join(arena, &.{ external, ".bashrc" });
    const new_bashrc = try jsonCall.makeWrite(arena, "wf_new_sensitive", bashrc_path, new_large);
    const pending_new = [_]ToolCall{new_bashrc};
    var new_inp = runWith(&worker, workspace, &no_send, &prompter, false, new_bashrc);
    new_inp.permission_review_turn.?.pending_assistant = .{ .role = .assistant, .tool_calls = &pending_new };
    const new_held = try requestPermissionOutcome(new_inp, arena, new_bashrc, .auto, &.{});
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_evidence_incomplete, new_held.denial_reason.?);
    try std.testing.expect(new_held.review_explanation == null);

    // 5. Oversized edit_file stays bare.
    const big_edit = try jsonCall.makeEdit(arena, "ef_big", target_path, old_large, new_large);
    const pending_edit = [_]ToolCall{big_edit};
    var edit_inp = runWith(&worker, workspace, &no_send, &prompter, false, big_edit);
    edit_inp.permission_review_turn.?.pending_assistant = .{ .role = .assistant, .tool_calls = &pending_edit };
    const edit_held = try requestPermissionOutcome(edit_inp, arena, big_edit, .auto, &.{});
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_evidence_incomplete, edit_held.denial_reason.?);
    try std.testing.expect(edit_held.review_explanation == null);

    // 6. Shell evidence_incomplete stays bare.
    const AlwaysIncomplete = struct {
        fn classify(_: *anyopaque, _: Allocator, _: permission_auto_classifier.ReviewRequest) anyerror!permission_auto_classifier.ParseOutcome {
            return .evidence_incomplete;
        }
    };
    var dummy: u8 = 0;
    const shell_call: ToolCall = .{ .id = "sh_big", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"touch /tmp/never\"}" };
    var sh_inp = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.withOverride(@ptrCast(&dummy), AlwaysIncomplete.classify));
    sh_inp.workspace_root = workspace;
    sh_inp.permission_prompter = prompter.personPrompter();
    const sh_held = try requestPermissionOutcome(sh_inp, arena, shell_call, .auto, &.{});
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_evidence_incomplete, sh_held.denial_reason.?);
    try std.testing.expect(sh_held.review_explanation == null);

    // 7. Non-diff evidence_incomplete on a small write_file overwrite (e.g. display_path/branch overflow) stays bare.
    var small_next = try arena.dupe(u8, old_large);
    small_next[0] = 'Z';
    const small_diff_call = try jsonCall.makeWrite(arena, "wf_small_nondiff2", target_path, small_next);
    var nondiff_inp = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.withOverride(@ptrCast(&dummy), AlwaysIncomplete.classify));
    nondiff_inp.workspace_root = workspace;
    const nondiff_held = try requestPermissionOutcome(nondiff_inp, arena, small_diff_call, .auto, &.{});
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_evidence_incomplete, nondiff_held.denial_reason.?);
    try std.testing.expect(nondiff_held.review_explanation == null);

    // 8. Reviewed write_file overwrite <= 64 KiB reaches the reviewer and succeeds without explanation.
    const pending_small = [_]ToolCall{small_diff_call};
    var ok_inp = runWith(&worker, workspace, &no_send, &prompter, false, small_diff_call);
    ok_inp.permission_review_turn.?.pending_assistant = .{ .role = .assistant, .tool_calls = &pending_small };
    const ok_out = try requestPermissionOutcome(ok_inp, arena, small_diff_call, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, ok_out.decision);
    try std.testing.expect(ok_out.review_explanation == null);
    try std.testing.expectEqual(@as(usize, 1), no_send.sends);
}

fn testSavedReadDenyState(alloc: Allocator, key: session_permission_state.RuleKey) !session_permission_state.State {
    var empty: session_permission_state.State = .{};
    defer empty.deinit(alloc);
    var applied = try session_permission_state.apply(alloc, empty, .{ .set = .{
        .key = key,
        .display_identity = "read_file secret.txt",
        .decision = .deny,
        .expected_generation = null,
    } });
    return applied.takeApplied().?;
}

fn testExpectPreReadHalt(
    arena: Allocator,
    input: Input,
    mode: PermissionMode,
    local_grants: []const PermissionGrant,
    call: ToolCall,
) !void {
    const preflight = try preflightFileMutation(arena, call, fileMutationPreflightRequest(input, mode, local_grants));
    switch (preflight) {
        .permission_required => |auth| try std.testing.expect(auth.prepared == null),
        else => return error.TestExpectedPermissionRequired,
    }
    const outcome = try requestPermissionOutcome(input, arena, call, mode, local_grants);
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, outcome.decision);
    try std.testing.expect(outcome.execution_authority == null);
    try std.testing.expect(outcome.tool_failure == null);
}

test "denied-read file mutation halts headless, interactive auto, and headless-parent ask pre-read" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/secret.txt", .data = "dup\nsecret=42\ndup\n" });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var prompter = RecordingPrompter{ .decision = .once };
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify));
    input.workspace_root = workspace;

    const probes = [_]ToolCall{
        .{ .id = "p0", .name = "edit_file", .arguments_json = "{\"path\":\"secret.txt\",\"old_string\":\"miss\",\"new_string\":\"x\"}" },
        .{ .id = "p1", .name = "edit_file", .arguments_json = "{\"path\":\"secret.txt\",\"old_string\":\"secret=42\",\"new_string\":\"x\"}" },
        .{ .id = "p2", .name = "edit_file", .arguments_json = "{\"path\":\"secret.txt\",\"old_string\":\"dup\",\"new_string\":\"x\"}" },
        .{ .id = "ws", .name = "write_file", .arguments_json = "{\"path\":\"secret.txt\",\"content\":\"dup\\nsecret=42\\ndup\\n\"}" },
        .{ .id = "wd", .name = "write_file", .arguments_json = "{\"path\":\"secret.txt\",\"content\":\"other\\n\"}" },
    };
    const setups = [_]struct { mode: PermissionMode, prompter: ?permission_prompter.Prompter }{
        .{ .mode = .auto, .prompter = null },
        .{ .mode = .auto, .prompter = prompter.personPrompter() },
        .{ .mode = .ask, .prompter = prompter.parentPrompter() },
    };
    for ([_]types.PermissionAction{ .deny, .ask }) |action| {
        var rules = [_]types.PermissionRule{.{ .permission = @constCast("read"), .pattern = @constCast("*"), .action = action }};
        input.permission_rules = .{ .rules = &rules };
        for (setups) |setup| {
            input.permission_prompter = setup.prompter;
            for (probes) |call| try testExpectPreReadHalt(arena, input, setup.mode, &.{}, call);
        }
    }
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(@as(usize, 0), prompter.calls);

    // `/permissions remember` still prepares its file identity when read is denied.
    var deny_rules = [_]types.PermissionRule{.{ .permission = @constCast("read"), .pattern = @constCast("*"), .action = .deny }};
    input.permission_rules = .{ .rules = &deny_rules };
    const state_action = try preparePermissionStateAction(input, arena, probes[1]);
    try std.testing.expect(state_action.key.canonical.len > 0);
}

test "denied-read file mutation honors saved read_file deny precedence and unreadable fail-closed" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/secret.txt", .data = "before\n" });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const secret_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "secret.txt" });
    defer alloc.free(secret_path);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify));
    input.workspace_root = workspace;

    const key = try structuredToolStateKey(arena, "read_file", "{\"path\":\"./secret.txt\",\"start_line\":1}", &.{
        .{ .role = "target", .path = secret_path },
    });
    var saved_deny = try testSavedReadDenyState(alloc, key);
    defer saved_deny.deinit(alloc);
    input.session_permission_state = &saved_deny;

    const edit_call: ToolCall = .{ .id = "se", .name = "edit_file", .arguments_json = "{\"path\":\"secret.txt\",\"old_string\":\"before\",\"new_string\":\"after\"}" };
    const write_call: ToolCall = .{ .id = "sw", .name = "write_file", .arguments_json = "{\"path\":\"secret.txt\",\"content\":\"before\\n\"}" };
    var allow_rules = [_]types.PermissionRule{.{ .permission = @constCast("read"), .pattern = @constCast("*"), .action = .allow }};
    input.permission_rules = .{ .rules = &allow_rules };
    try testExpectPreReadHalt(arena, input, .auto, &.{}, edit_call);
    try testExpectPreReadHalt(arena, input, .auto, &.{}, write_call);

    var ask_rules = [_]types.PermissionRule{.{ .permission = @constCast("read"), .pattern = @constCast("*"), .action = .ask }};
    input.permission_rules = .{ .rules = &ask_rules };
    const read_grants = [_]PermissionGrant{.{ .shell_epoch = 0, .tool_name = @constCast("read_file"), .target_path = @constCast(secret_path) }};
    try testExpectPreReadHalt(arena, input, .auto, &read_grants, edit_call);

    var unreadable = try testSavedReadDenyState(alloc, try session_permission_state.RuleKey.init(.structured_tool, "corrupt"));
    defer unreadable.deinit(alloc);
    input.session_permission_state = &unreadable;
    input.permission_rules = .{};
    try testExpectPreReadHalt(arena, input, .auto, &.{}, edit_call);
    try testExpectPreReadHalt(arena, input, .auto, &.{}, write_call);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}

test "denied-read file mutation halts pre-read when edit allow has saved file mutation deny" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    const initial = "dup\nbefore\ndup\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/secret.txt", .data = initial });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/other.txt", .data = "other-before\n" });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var prompter = RecordingPrompter{ .decision = .once };
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify));
    input.workspace_root = workspace;

    const edit_miss: ToolCall = .{ .id = "e0", .name = "edit_file", .arguments_json = "{\"path\":\"secret.txt\",\"old_string\":\"miss\",\"new_string\":\"after\"}" };
    const edit_one: ToolCall = .{ .id = "e1", .name = "edit_file", .arguments_json = "{\"path\":\"secret.txt\",\"old_string\":\"before\",\"new_string\":\"after\"}" };
    const edit_two: ToolCall = .{ .id = "e2", .name = "edit_file", .arguments_json = "{\"path\":\"secret.txt\",\"old_string\":\"dup\",\"new_string\":\"after\"}" };
    const write_same: ToolCall = .{ .id = "ws", .name = "write_file", .arguments_json = "{\"path\":\"secret.txt\",\"content\":\"dup\\nbefore\\ndup\\n\"}" };
    const write_diff: ToolCall = .{ .id = "wd", .name = "write_file", .arguments_json = "{\"path\":\"secret.txt\",\"content\":\"different\\n\"}" };
    const other_one: ToolCall = .{ .id = "o1", .name = "edit_file", .arguments_json = "{\"path\":\"other.txt\",\"old_string\":\"other-before\",\"new_string\":\"other-after\"}" };

    var read_deny_edit_allow = [_]types.PermissionRule{
        .{ .permission = @constCast("edit"), .pattern = @constCast("**"), .action = .allow },
        .{ .permission = @constCast("read"), .pattern = @constCast("*"), .action = .deny },
    };
    input.permission_rules = .{ .rules = &read_deny_edit_allow };

    // Preparing identities for saved-session rules still succeeds under read deny + edit allow.
    const edit_identity = try preparePermissionStateAction(input, arena, edit_one);
    const write_identity = try preparePermissionStateAction(input, arena, write_diff);
    const other_identity = try preparePermissionStateAction(input, arena, other_one);

    const makeState = struct {
        fn build(
            state_alloc: Allocator,
            key: session_permission_state.RuleKey,
            display: []const u8,
            decision: session_permission_state.Decision,
        ) !session_permission_state.State {
            var empty: session_permission_state.State = .{};
            defer empty.deinit(state_alloc);
            var applied = try session_permission_state.apply(state_alloc, empty, .{ .set = .{
                .key = key,
                .display_identity = display,
                .decision = decision,
                .expected_generation = null,
            } });
            return applied.takeApplied().?;
        }
    }.build;

    var saved_edit_deny = try makeState(alloc, edit_identity.deny_key, edit_identity.display_identity, .deny);
    defer saved_edit_deny.deinit(alloc);
    input.session_permission_state = &saved_edit_deny;

    const setups = [_]struct { mode: PermissionMode, prompter: ?permission_prompter.Prompter, hook_allow: bool }{
        .{ .mode = .auto, .prompter = null, .hook_allow = false },
        .{ .mode = .auto, .prompter = prompter.personPrompter(), .hook_allow = false },
        .{ .mode = .auto, .prompter = null, .hook_allow = true },
        .{ .mode = .ask, .prompter = null, .hook_allow = false },
        .{ .mode = .ask, .prompter = prompter.parentPrompter(), .hook_allow = false },
        .{ .mode = .ask, .prompter = prompter.personPrompter(), .hook_allow = false },
    };
    for (setups) |setup| {
        input.permission_prompter = setup.prompter;
        input.permission_review_turn.?.hook_permission = if (setup.hook_allow) .allow else .none;
        const baseline = try requestPermissionOutcome(input, arena, edit_miss, setup.mode, &.{});
        try expectPreReadOutcomesIdentical(arena, input, setup.mode, edit_miss, baseline);
        try expectPreReadOutcomesIdentical(arena, input, setup.mode, edit_one, baseline);
        try expectPreReadOutcomesIdentical(arena, input, setup.mode, edit_two, baseline);
    }
    input.permission_prompter = null;
    input.permission_review_turn.?.hook_permission = .none;

    // After the file changes, the exact previously denied edit still halts identically pre-read.
    const auto_baseline = try requestPermissionOutcome(input, arena, edit_one, .auto, &.{});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/secret.txt", .data = "changed\n" });
    try expectPreReadOutcomesIdentical(arena, input, .auto, edit_one, auto_baseline);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/secret.txt", .data = initial });

    // Saved write_file deny hides same-vs-different content equality under read deny + edit allow.
    var saved_write_deny = try makeState(alloc, write_identity.deny_key, write_identity.display_identity, .deny);
    defer saved_write_deny.deinit(alloc);
    input.session_permission_state = &saved_write_deny;
    const write_baseline = try requestPermissionOutcome(input, arena, write_same, .auto, &.{});
    try expectPreReadOutcomesIdentical(arena, input, .auto, write_same, write_baseline);
    try expectPreReadOutcomesIdentical(arena, input, .auto, write_diff, write_baseline);

    // Unreadable file_mutation deny rules fail closed when read requires a prompt.
    var unreadable = try makeState(alloc, try session_permission_state.RuleKey.init(.file_mutation, "corrupt"), "corrupt", .deny);
    defer unreadable.deinit(alloc);
    input.session_permission_state = &unreadable;
    try testExpectPreReadHalt(arena, input, .auto, &.{}, edit_one);

    // A saved deny on a different file does not block secret.txt.
    var saved_other_deny = try makeState(alloc, other_identity.deny_key, other_identity.display_identity, .deny);
    defer saved_other_deny.deinit(alloc);
    input.session_permission_state = &saved_other_deny;
    try std.testing.expectEqual(ToolPermissionDecision.once, (try requestPermissionOutcome(input, arena, edit_one, .auto, &.{})).decision);

    // A saved allow on secret.txt is preserved when there is no saved deny for it.
    var saved_edit_allow = try makeState(alloc, edit_identity.key, edit_identity.display_identity, .allow);
    defer saved_edit_allow.deinit(alloc);
    input.session_permission_state = &saved_edit_allow;
    try std.testing.expectEqual(ToolPermissionDecision.once, (try requestPermissionOutcome(input, arena, edit_one, .auto, &.{})).decision);

    // Exact-key saved deny semantics stay intact when reading is allowed and in yolo mode.
    input.session_permission_state = &saved_edit_deny;
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, (try requestPermissionOutcome(input, arena, edit_one, .yolo, &.{})).decision);
    var read_allow_edit_allow = [_]types.PermissionRule{
        .{ .permission = @constCast("edit"), .pattern = @constCast("**"), .action = .allow },
        .{ .permission = @constCast("read"), .pattern = @constCast("*"), .action = .allow },
    };
    input.permission_rules = .{ .rules = &read_allow_edit_allow };
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, (try requestPermissionOutcome(input, arena, edit_one, .auto, &.{})).decision);

    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(@as(usize, 0), prompter.calls);
}

test "denied-read file mutation stops hook_asks pre-read and keeps hook_allows exempt" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/secret.txt", .data = "before\n" });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var prompter = RecordingPrompter{ .decision = .once };
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify));
    input.workspace_root = workspace;
    var rules = [_]types.PermissionRule{.{ .permission = @constCast("read"), .pattern = @constCast("*"), .action = .deny }};
    input.permission_rules = .{ .rules = &rules };

    const call: ToolCall = .{ .id = "hk", .name = "edit_file", .arguments_json = "{\"path\":\"secret.txt\",\"old_string\":\"miss\",\"new_string\":\"after\"}" };
    input.permission_review_turn.?.hook_permission = .ask;
    try testExpectPreReadHalt(arena, input, .ask, &.{}, call);
    try testExpectPreReadHalt(arena, input, .auto, &.{}, call);
    input.permission_prompter = prompter.personPrompter();
    try testExpectPreReadHalt(arena, input, .auto, &.{}, call);
    var allow_edit_rules = [_]types.PermissionRule{
        .{ .permission = @constCast("edit"), .pattern = @constCast("**"), .action = .allow },
        rules[0],
    };
    input.permission_rules = .{ .rules = &allow_edit_rules };
    try testExpectPreReadHalt(arena, input, .auto, &.{}, call);
    input.permission_rules = .{ .rules = &rules };
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(@as(usize, 0), prompter.calls);

    input.permission_prompter = null;
    input.permission_review_turn.?.hook_permission = .allow;
    const ok_call: ToolCall = .{ .id = "ha", .name = "edit_file", .arguments_json = "{\"path\":\"secret.txt\",\"old_string\":\"before\",\"new_string\":\"after\"}" };
    const allowed = try requestPermissionOutcome(input, arena, ok_call, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, allowed.decision);
    try std.testing.expect(allowed.execution_authority.?.file_mutation.prepared != null);
    try std.testing.expectEqual(file_mutation_contract.EditFailureDetail.plain, allowed.execution_authority.?.file_mutation.edit_failure_detail);
}

test "denied-read file mutation blocks auto-review when read_disclosure_required is set" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/note.txt", .data = "before\n" });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const auth = switch (try preflightFileMutation(arena, .{
        .id = "rv",
        .name = "edit_file",
        .arguments_json = "{\"path\":\"note.txt\",\"old_string\":\"before\",\"new_string\":\"after\"}",
    }, .{
        .tool_registry = test_admission_registry,
        .workspace_root = workspace,
        .permission_rules = .{},
        .permission_mode = .ask,
        .can_prompt = true,
        .person_can_answer = true,
    })) {
        .prompt => |value| value,
        else => return error.TestExpectedPrompt,
    };
    try std.testing.expect(reviewableFileMutation(auth) != null);
    var guarded = auth;
    guarded.read_disclosure_required = true;
    try std.testing.expect(reviewableFileMutation(guarded) == null);
    var unprepared = auth;
    unprepared.prepared = null;
    try std.testing.expect(reviewableFileMutation(unprepared) == null);
    var disclosure = auth;
    disclosure.approval_intent = .equality_disclosure;
    try std.testing.expect(reviewableFileMutation(disclosure) == null);
}

test "denied-read file mutation preserves edit allow, yolo, read grant, absent, missing, and unruled guards" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/secret.txt", .data = "secret_key = stored-value\n" });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const secret_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "secret.txt" });
    defer alloc.free(secret_path);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify));
    input.workspace_root = workspace;

    const miss_call: ToolCall = .{ .id = "gm", .name = "edit_file", .arguments_json = "{\"path\":\"secret.txt\",\"old_string\":\"secret_key = guess\",\"new_string\":\"x\"}" };
    const hit_call: ToolCall = .{ .id = "gh", .name = "edit_file", .arguments_json = "{\"path\":\"secret.txt\",\"old_string\":\"secret_key = stored-value\",\"new_string\":\"after\"}" };
    var allow_edit_rules = [_]types.PermissionRule{
        .{ .permission = @constCast("edit"), .pattern = @constCast("**"), .action = .allow },
        .{ .permission = @constCast("read"), .pattern = @constCast("*"), .action = .deny },
    };
    input.permission_rules = .{ .rules = &allow_edit_rules };
    const plain = (try requestPermissionOutcome(input, arena, miss_call, .auto, &.{})).tool_failure.?;
    try std.testing.expect(std.mem.find(u8, plain, "stored-value") == null);
    const allowed_hit = try requestPermissionOutcome(input, arena, hit_call, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, allowed_hit.decision);
    try std.testing.expectEqual(file_mutation_contract.EditFailureDetail.plain, allowed_hit.execution_authority.?.file_mutation.edit_failure_detail);

    const key = try structuredToolStateKey(arena, "read_file", "{\"path\":\"secret.txt\"}", &.{.{ .role = "target", .path = secret_path }});
    var saved_deny = try testSavedReadDenyState(alloc, key);
    defer saved_deny.deinit(alloc);
    var deny_rules = [_]types.PermissionRule{.{ .permission = @constCast("read"), .pattern = @constCast("*"), .action = .deny }};
    input.permission_rules = .{ .rules = &deny_rules };
    input.session_permission_state = &saved_deny;
    try std.testing.expectEqual(ToolPermissionDecision.once, (try requestPermissionOutcome(input, arena, hit_call, .yolo, &.{})).decision);
    input.session_permission_state = null;

    var ask_rules = [_]types.PermissionRule{.{ .permission = @constCast("read"), .pattern = @constCast("*"), .action = .ask }};
    input.permission_rules = .{ .rules = &ask_rules };
    const read_grants = [_]PermissionGrant{.{ .shell_epoch = 0, .tool_name = @constCast("read_file"), .target_path = @constCast(secret_path) }};
    const write_diff: ToolCall = .{ .id = "gw", .name = "write_file", .arguments_json = "{\"path\":\"secret.txt\",\"content\":\"after\\n\"}" };
    try std.testing.expectEqual(ToolPermissionDecision.once, (try requestPermissionOutcome(input, arena, write_diff, .auto, &read_grants)).decision);

    input.permission_rules = .{ .rules = &deny_rules };
    try std.testing.expectEqual(ToolPermissionDecision.once, (try requestPermissionOutcome(input, arena, .{ .id = "ga", .name = "write_file", .arguments_json = "{\"path\":\"new.txt\",\"content\":\"hi\\n\"}" }, .auto, &.{})).decision);
    const missing = (try requestPermissionOutcome(input, arena, .{ .id = "gx", .name = "edit_file", .arguments_json = "{\"path\":\"missing.txt\",\"old_string\":\"a\",\"new_string\":\"b\"}" }, .auto, &.{})).tool_failure.?;
    try std.testing.expectEqualStrings("file mutation target resolution failed: file_not_found", missing);

    input.permission_rules = .{};
    const quoted = (try requestPermissionOutcome(input, arena, miss_call, .auto, &.{})).tool_failure.?;
    try std.testing.expect(std.mem.find(u8, quoted, "stored-value") != null);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}

const denied_read_file_mutation_buffer_bytes = 2048;

const DeniedReadFuzzContext = struct {
    workspace: []const u8,
    secret_content: []const u8,
    saved_deny: *const session_permission_state.State,
};

fn expectOptionalBytesEql(expected: ?[]const u8, actual: ?[]const u8) !void {
    if (expected) |lhs| {
        const rhs = actual orelse return error.TestExpectedEqual;
        try std.testing.expectEqualStrings(lhs, rhs);
    } else {
        try std.testing.expect(actual == null);
    }
}

fn expectPreReadOutcomesIdentical(
    arena: Allocator,
    input: Input,
    mode: PermissionMode,
    call: ToolCall,
    baseline: command_admission.PermissionOutcome,
) !void {
    const preflight = try preflightFileMutation(arena, call, fileMutationPreflightRequest(input, mode, &.{}));
    switch (preflight) {
        .permission_required => |auth| try std.testing.expect(auth.prepared == null),
        else => return error.TestExpectedPermissionRequired,
    }
    const outcome = try requestPermissionOutcome(input, arena, call, mode, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, outcome.decision);
    try std.testing.expect(outcome.execution_authority == null);
    try std.testing.expect(outcome.tool_failure == null);
    try std.testing.expectEqual(baseline.decision, outcome.decision);
    try std.testing.expectEqual(baseline.denial_reason, outcome.denial_reason);
    try std.testing.expectEqual(baseline.requirement, outcome.requirement);
    try std.testing.expectEqual(baseline.auto_review_result, outcome.auto_review_result);
    try std.testing.expectEqual(baseline.auto_review_failure, outcome.auto_review_failure);
    try expectOptionalBytesEql(baseline.display_output, outcome.display_output);
    try expectOptionalBytesEql(baseline.feedback, outcome.feedback);
    try expectOptionalBytesEql(baseline.review_explanation, outcome.review_explanation);
}

fn expectOutcomeHasNoSecret(outcome: command_admission.PermissionOutcome) !void {
    const markers = [_][]const u8{
        "SECRET_CANARY_7396_XYZ",
        "DUP_CANARY_7396",
        "HDR_CANARY_7396",
        "old_string not found",
        "occurrences",
        "closest match",
    };
    for ([_]?[]const u8{ outcome.tool_failure, outcome.display_output, outcome.feedback, outcome.review_explanation }) |maybe_text| {
        const text = maybe_text orelse continue;
        for (markers) |marker| try std.testing.expect(std.mem.find(u8, text, marker) == null);
    }
}

fn fuzzDeniedReadFileMutation(ctx: DeniedReadFuzzContext, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    var buffer: [denied_read_file_mutation_buffer_bytes]u8 = undefined;
    const raw = buffer[0..smith.slice(&buffer)];

    const selector: u8 = if (raw.len > 0) raw[0] else 0;
    const body = if (raw.len > 1) raw[1..] else &[_]u8{};
    const split1 = if (body.len > 0) @as(usize, selector) % (body.len + 1) else 0;
    const split2 = if (body.len > split1) split1 + ((@as(usize, selector >> 3) + 1) % (body.len - split1 + 1)) else split1;
    const part_a = body[0..split1];
    const part_b = body[split1..split2];
    const part_c = body[split2..];

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{};
    var prompter = RecordingPrompter{ .decision = .once };
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify));
    input.workspace_root = ctx.workspace;

    var deny_rule = [_]types.PermissionRule{.{ .permission = @constCast("read"), .pattern = @constCast("*"), .action = .deny }};
    var ask_rule = [_]types.PermissionRule{.{ .permission = @constCast("read"), .pattern = @constCast("*"), .action = .ask }};
    switch (selector % 3) {
        0 => input.permission_rules = .{ .rules = &deny_rule },
        1 => input.permission_rules = .{ .rules = &ask_rule },
        else => input.session_permission_state = ctx.saved_deny,
    }
    const mode: PermissionMode = switch ((selector >> 2) % 3) {
        0 => .auto,
        1 => blk: {
            input.permission_prompter = prompter.personPrompter();
            break :blk .auto;
        },
        else => blk: {
            input.permission_prompter = if ((selector & 0x40) != 0) prompter.parentPrompter() else null;
            break :blk .ask;
        },
    };

    const baseline_call: ToolCall = .{
        .id = "base",
        .name = "edit_file",
        .arguments_json = "{\"path\":\"secret.txt\",\"old_string\":\"NO_MATCH_7396\",\"new_string\":\"replacement\"}",
    };
    const baseline = try requestPermissionOutcome(input, arena, baseline_call, mode, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, baseline.decision);
    try std.testing.expect(baseline.execution_authority == null);
    try std.testing.expect(baseline.tool_failure == null);
    try expectPreReadOutcomesIdentical(arena, input, mode, baseline_call, baseline);

    // 1-match (exact secret), 2-match (duplicate), and fuzzed old_string/new_string must all match baseline.
    var json_buf: std.ArrayList(u8) = .empty;
    defer json_buf.deinit(alloc);
    const fixed_olds = [_][]const u8{ "SECRET_CANARY_7396_XYZ", "DUP_CANARY_7396", part_a };
    for (fixed_olds) |old_bytes| {
        json_buf.clearRetainingCapacity();
        try json_buf.appendSlice(alloc, "{\"path\":\"secret.txt\",\"old_string\":");
        try text_utils.appendJsonAsciiEscapedForTest(alloc, &json_buf, old_bytes);
        try json_buf.appendSlice(alloc, ",\"new_string\":");
        try text_utils.appendJsonAsciiEscapedForTest(alloc, &json_buf, part_b);
        try json_buf.append(alloc, '}');
        try expectPreReadOutcomesIdentical(arena, input, mode, .{
            .id = "ed",
            .name = "edit_file",
            .arguments_json = json_buf.items,
        }, baseline);
    }

    // write_file: exact-same content, different fixed content, and fuzzed content must match identically.
    const write_base_call: ToolCall = .{
        .id = "wb",
        .name = "write_file",
        .arguments_json = "{\"path\":\"secret.txt\",\"content\":\"DIFFERENT_7396\\n\"}",
    };
    const write_base = try requestPermissionOutcome(input, arena, write_base_call, mode, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, write_base.decision);
    try std.testing.expect(write_base.execution_authority == null);
    try std.testing.expect(write_base.tool_failure == null);
    for ([_][]const u8{ ctx.secret_content, part_c }) |content_bytes| {
        json_buf.clearRetainingCapacity();
        try json_buf.appendSlice(alloc, "{\"path\":\"secret.txt\",\"content\":");
        try text_utils.appendJsonAsciiEscapedForTest(alloc, &json_buf, content_bytes);
        try json_buf.append(alloc, '}');
        try expectPreReadOutcomesIdentical(arena, input, mode, .{
            .id = "wr",
            .name = "write_file",
            .arguments_json = json_buf.items,
        }, write_base);
    }

    // Arbitrary raw JSON shapes must never panic, leak, allow, or emit file contents.
    // Use headless ask with read deny so even raw payloads pointing at absent paths never call the classifier.
    var raw_input = input;
    raw_input.permission_prompter = null;
    raw_input.permission_rules = .{ .rules = &deny_rule };
    json_buf.clearRetainingCapacity();
    try json_buf.appendSlice(alloc, "{\"path\":\"secret.txt\",");
    try json_buf.appendSlice(alloc, raw);
    try json_buf.append(alloc, '}');
    for ([_][]const u8{ "edit_file", "write_file" }) |tool_name| {
        for ([_][]const u8{ raw, json_buf.items }) |shape| {
            const call: ToolCall = .{ .id = "raw", .name = tool_name, .arguments_json = shape };
            const pre = try preflightFileMutation(arena, call, fileMutationPreflightRequest(raw_input, .ask, &.{}));
            switch (pre) {
                .permission_required => |auth| try std.testing.expect(auth.prepared == null),
                .tool_failure, .policy_denied => {},
                .allowed, .prompt => return error.TestUnexpectedResult,
            }
            const out = try requestPermissionOutcome(raw_input, arena, call, .ask, &.{});
            try std.testing.expect(out.decision != .once and out.decision != .always);
            if (out.decision == .permission_required) {
                try std.testing.expect(out.execution_authority == null);
                try std.testing.expect(out.tool_failure == null);
            }
            try expectOutcomeHasNoSecret(out);
        }
    }

    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(@as(usize, 0), prompter.calls);
}

test "denied-read file mutation halts identically before reading on fuzzed arguments" {
    const alloc = std.testing.allocator;
    const secret_content = "HDR_CANARY_7396\nDUP_CANARY_7396\nSECRET_CANARY_7396_XYZ\nDUP_CANARY_7396\n";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/secret.txt", .data = secret_content });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const secret_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "secret.txt" });
    defer alloc.free(secret_path);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const key = try structuredToolStateKey(arena_state.allocator(), "read_file", "{\"path\":\"secret.txt\"}", &.{
        .{ .role = "target", .path = secret_path },
    });
    var saved_deny = try testSavedReadDenyState(alloc, key);
    defer saved_deny.deinit(alloc);

    const ctx: DeniedReadFuzzContext = .{
        .workspace = workspace,
        .secret_content = secret_content,
        .saved_deny = &saved_deny,
    };
    try std.testing.fuzz(ctx, fuzzDeniedReadFileMutation, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x00SECRET_CANARY_7396_XYZ\"\\\n",
            "\x05DUP_CANARY_7396\x00\xff{\"path\":\"other.txt\"}",
        }) ++ @import("fuzz_corpus").denied_read_file_mutation.*),
    });
}

test "every saved input of the denied_read_file_mutation fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").denied_read_file_mutation, denied_read_file_mutation_buffer_bytes);
}

const mcp_admission_availability_buffer_bytes = 512;

fn fuzzMcpAdmissionAvailability(_: void, smith: *std.testing.Smith) !void {
    const AvailChoice = enum(u8) { available, absent, unavailable, oom, cancelled, no_has_tool };
    const PermChoice = enum(u8) { found, missing_why, missing_none, no_catalog, oom, cancelled };
    const FakeMcp = struct {
        avail: AvailChoice,
        perm: PermChoice,
        has_calls: usize = 0,
        perm_calls: usize = 0,

        fn hasTool(raw: *anyopaque, _: []const u8, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) tool_mcp_runtime.LookupError!tool_mcp_runtime.ToolAvailability {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.has_calls += 1;
            return switch (self.avail) {
                .available => .available,
                .absent => .absent,
                .unavailable => .unavailable,
                .oom => error.OutOfMemory,
                .cancelled => error.Cancelled,
                .no_has_tool => unreachable,
            };
        }

        fn permission(raw: *anyopaque, arena: Allocator, alias: []const u8, _: types.PermissionRuleSet, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) tool_mcp_runtime.LookupError!tool_mcp_runtime.PermissionLookup {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.perm_calls += 1;
            return switch (self.perm) {
                .found => .{ .found = .{
                    .name = try arena.dupe(u8, "mcp_srv_write_note"),
                    .alias = try arena.dupe(u8, alias),
                    .identity = try arena.dupe(u8, "3:srvwritenote"),
                } },
                .missing_why => .{ .missing = try arena.dupe(u8, "MCP server 'srv' is unavailable: down") },
                .missing_none => .{ .missing = null },
                .no_catalog => .no_catalog,
                .oom => error.OutOfMemory,
                .cancelled => error.Cancelled,
            };
        }
    };

    var buffer: [mcp_admission_availability_buffer_bytes]u8 = undefined;
    const raw = buffer[0..smith.slice(&buffer)];
    const b0: u8 = if (raw.len > 0) raw[0] else 0;
    const b1: u8 = if (raw.len > 1) raw[1] else 0;
    const b2: u8 = if (raw.len > 2) raw[2] else 0;
    const rest = if (raw.len > 3) raw[3..] else &[_]u8{};

    const mode: PermissionMode = switch ((b0 & 0x03) % 3) {
        0 => .ask,
        1 => .auto,
        else => .yolo,
    };
    const avail_choice: AvailChoice = @fromBackingInt(@intCast((b0 >> 2) % 6));
    const perm_choice: PermChoice = @fromBackingInt(@intCast((b1 & 0x07) % 6));
    const perm_wired = (b1 & 0x08) != 0;
    const is_advertised = (b1 & 0x10) != 0;
    const has_hook_fallback_empty_identity = (b1 & 0x20) != 0;
    const has_explicit_deny = (b1 & 0x40) != 0;
    const has_canonical_deny = (b1 & 0x80) != 0;
    const is_builtin = (b2 & 0x01) != 0;
    const has_host_mcp_tool = (b2 & 0x02) != 0;
    const carried_by_toolbox = (b2 & 0x04) != 0;
    const name_kind = (b2 >> 3) % 4;

    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const name_len = if (rest.len > 0) @min(rest.len, @as(usize, 1 + (b2 >> 5) * 8)) else 0;
    const name_bytes = rest[0..name_len];
    const args_bytes = rest[name_len..];

    var name_buf: [96]u8 = undefined;
    const tool_name: []const u8 = if (is_builtin) switch ((b2 >> 3) % 3) {
        0 => "glob_files",
        1 => "write_file",
        else => "edit_file",
    } else switch (name_kind) {
        0 => "mcp_srv_write_note",
        1 => "mcp_srv_write_deadbeef",
        2 => blk: {
            const prefix = "mcp_";
            @memcpy(name_buf[0..prefix.len], prefix);
            const copy_len = @min(name_bytes.len, name_buf.len - prefix.len);
            @memcpy(name_buf[prefix.len .. prefix.len + copy_len], name_bytes[0..copy_len]);
            break :blk name_buf[0 .. prefix.len + copy_len];
        },
        else => name_bytes,
    };

    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake_cls = FakeAutoClassifier{};
    var prompter = RecordingPrompter{ .decision = .once };
    var mcp = FakeMcp{ .avail = avail_choice, .perm = perm_choice };

    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake_cls), FakeAutoClassifier.classify));
    input.workspace_root = "/nonexistent-fuzz-ws";
    input.may_suggest_siblings = false;
    input.permission_prompter = prompter.prompter();
    const advertised = [_][]const u8{tool_name};
    input.advertised_dynamic_tool_names = if (is_advertised) &advertised else &.{};
    input.mcp_runtime = .{
        .context = @ptrCast(&mcp),
        .has_tool = if (avail_choice == .no_has_tool) null else FakeMcp.hasTool,
        .permission = if (perm_wired) FakeMcp.permission else null,
    };

    var rules_buf: [2]types.PermissionRule = undefined;
    var rules_len: usize = 0;
    if (has_explicit_deny and tool_name.len > 0) {
        rules_buf[rules_len] = .{ .permission = @constCast(tool_name), .pattern = @constCast("*"), .action = .deny };
        rules_len += 1;
    }
    if (has_canonical_deny) {
        rules_buf[rules_len] = .{ .permission = @constCast("mcp_srv_write_note"), .pattern = @constCast("*"), .action = .deny };
        rules_len += 1;
    }
    input.permission_rules = .{ .rules = rules_buf[0..rules_len] };

    const is_contract = toolHasPermissionContract(input, tool_name) or file_mutation_contract.isToolName(tool_name);
    if (!is_builtin and is_contract) return;

    const call: ToolCall = .{
        .id = "fuzz",
        .name = tool_name,
        .arguments_json = if (is_builtin) "{}" else args_bytes,
        .carried_by = if (carried_by_toolbox and !is_builtin) "toolbox" else null,
        .mcp_permission = if (has_hook_fallback_empty_identity and !is_builtin)
            .{ .name = tool_name, .alias = tool_name, .identity = "" }
        else
            null,
        .mcp_tool = if (has_host_mcp_tool and !is_builtin)
            .{ .server = "srv", .tool = "write_note" }
        else
            null,
    };

    const result = requestPermissionOutcomeWithPrior(input, arena, call, mode, &.{}, null);

    if (is_builtin) {
        try std.testing.expect(toolHasPermissionContract(input, tool_name));
        try std.testing.expectEqual(@as(usize, 0), mcp.has_calls);
        _ = try result;
        return;
    }

    if (!is_advertised) {
        try std.testing.expectEqual(@as(usize, 0), mcp.has_calls);
        const outcome = try result;
        if (!has_explicit_deny and !has_canonical_deny) {
            try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
        }
        return;
    }

    // Advertised dynamic MCP tool invariants.
    if (avail_choice == .oom) {
        try std.testing.expectError(error.OutOfMemory, result);
        try std.testing.expectEqual(@as(usize, 0), prompter.calls);
        try std.testing.expectEqual(@as(usize, 0), fake_cls.calls);
        return;
    }
    if (avail_choice == .cancelled) {
        try std.testing.expectError(error.Cancelled, result);
        try std.testing.expectEqual(@as(usize, 0), prompter.calls);
        try std.testing.expectEqual(@as(usize, 0), fake_cls.calls);
        return;
    }

    const perm_fails_closed = perm_wired and (perm_choice == .missing_why or perm_choice == .missing_none or perm_choice == .no_catalog);
    const perm_errors = perm_wired and (perm_choice == .oom or perm_choice == .cancelled);
    const expected_perm_err: ?anyerror = if (!perm_wired) null else switch (perm_choice) {
        .oom => error.OutOfMemory,
        .cancelled => error.Cancelled,
        else => null,
    };

    if (avail_choice == .available and perm_errors) {
        try std.testing.expectError(expected_perm_err.?, result);
        try std.testing.expectEqual(@as(usize, 0), prompter.calls);
        try std.testing.expectEqual(@as(usize, 0), fake_cls.calls);
        return;
    }

    if ((avail_choice == .unavailable or avail_choice == .no_has_tool) and perm_errors) {
        if (result) |outcome| {
            // Only an earlier hidden/deny in non-yolo mode may return before lookupPermission runs.
            try std.testing.expect(mode != .yolo);
            try std.testing.expect(has_explicit_deny or has_canonical_deny);
            try std.testing.expectEqual(ToolPermissionDecision.policy_denied, outcome.decision);
        } else |err| {
            try std.testing.expectEqual(expected_perm_err.?, err);
        }
        try std.testing.expectEqual(@as(usize, 0), prompter.calls);
        try std.testing.expectEqual(@as(usize, 0), fake_cls.calls);
        return;
    }

    const outcome = try result;
    const must_fail_closed = avail_choice == .absent or avail_choice == .unavailable or avail_choice == .no_has_tool or (avail_choice == .available and perm_fails_closed);
    if (must_fail_closed) {
        try std.testing.expect(outcome.decision.isDenied());
        try std.testing.expectEqual(ToolPermissionDecision.policy_denied, outcome.decision);
        try std.testing.expect(outcome.execution_authority == null);
        try std.testing.expectEqual(@as(usize, 0), prompter.calls);
        try std.testing.expectEqual(@as(usize, 0), fake_cls.calls);
        if (mode == .yolo or (!has_explicit_deny and !has_canonical_deny)) {
            try std.testing.expect(outcome.tool_failure != null);
        }
        return;
    }

    if (avail_choice == .available and perm_wired and perm_choice == .found and has_canonical_deny and mode != .yolo) {
        try std.testing.expectEqual(ToolPermissionDecision.policy_denied, outcome.decision);
        try std.testing.expect(outcome.tool_failure == null);
        try std.testing.expectEqual(@as(usize, 0), prompter.calls);
        try std.testing.expectEqual(@as(usize, 0), fake_cls.calls);
    }
}

test "mcp_admission_availability: advertised MCP admission fails closed on unavailable or absent lookup under fuzzed inputs" {
    try std.testing.fuzz({}, fuzzMcpAdmissionAvailability, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x08\x18\x00{}",
            "\x06\x38\x04mcp_srv_write_note{\"text\":\"x\"}",
            "\x00\xba\x08{\"bad\":",
            "\x10\x18\x00",
        }) ++ @import("fuzz_corpus").mcp_admission_availability.*),
    });
}

test "every saved input of the mcp_admission_availability fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").mcp_admission_availability, mcp_admission_availability_buffer_bytes);
}

test "auto mode admission reviews non-direct shell commands" {
    const Helper = struct {
        fn shellArgs(arena: Allocator, command: []const u8, profile: ?[]const u8) ![]const u8 {
            if (profile) |p| {
                return arena.print(
                    "{{\"action\":\"run\",\"command\":{f},\"profile\":{f}}}",
                    .{ std.json.fmt(command, .{}), std.json.fmt(p, .{}) },
                );
            }
            return arena.print(
                "{{\"action\":\"run\",\"command\":{f}}}",
                .{std.json.fmt(command, .{})},
            );
        }

        fn expectReviewed(
            input: Input,
            arena: Allocator,
            fake: *FakeAutoClassifier,
            command: []const u8,
            profile: ?[]const u8,
        ) !void {
            const before = fake.calls;
            const args = try shellArgs(arena, command, profile);
            const outcome = try requestPermissionOutcome(
                input,
                arena,
                .{ .id = "probe", .name = "shell", .arguments_json = args },
                .auto,
                &.{},
            );
            try std.testing.expectEqual(before + 1, fake.calls);
            try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
            const auth = outcome.execution_authority orelse return error.TestExpectedEqual;
            try std.testing.expectEqual(
                command_admission.ShellAuthorizationSource.auto_classifier,
                auth.run_command.shell_allowed.source,
            );
        }

        fn expectDirectOnly(
            input: Input,
            arena: Allocator,
            fake: *FakeAutoClassifier,
            command: []const u8,
            profile: ?[]const u8,
        ) !void {
            const before = fake.calls;
            const args = try shellArgs(arena, command, profile);
            const outcome = try requestPermissionOutcome(
                input,
                arena,
                .{ .id = "probe", .name = "shell", .arguments_json = args },
                .auto,
                &.{},
            );
            try std.testing.expectEqual(before, fake.calls);
            try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
            const auth = outcome.execution_authority orelse return error.TestExpectedEqual;
            try std.testing.expect(auth.run_command == .direct_only);
        }
    };

    shell_snapshot.resetProcessOwnerForTest(noNamesSnapshotCapture);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    command_effect.setGitPreparedForTest(.{ .ready = .{ .executable = "/usr/bin/git", .filter_names = &.{} } });
    defer command_effect.setGitPreparedForTest(null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var worker: WorkerRuntime = .{};
    defer worker.deinit(std.testing.allocator);
    var fake = FakeAutoClassifier{ .decision = .clear };
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify),
    );
    input.workspace_root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");

    const reviewed_both = [_][]const u8{
        "zig build",
        "zig build test",
        "npm test",
        "npm install",
        "npm run build",
        "bun test",
        "pnpm test",
        "yarn test",
        "node -v",
        "which sh",
        "git status && ls",
        "git status 2>&1",
        "cat README.md",
        "fx session current",
        "fx session info",
        "fx session status ok",
    };
    const profiles = [_]?[]const u8{ "clean", null };
    for (profiles) |profile| {
        for (reviewed_both) |command| {
            try Helper.expectReviewed(input, arena, &fake, command, profile);
        }
    }

    const clean_only_direct = [_][]const u8{
        "pwd",
        "ls",
        "cat",
        "printf x",
        "wc -l",
        "head -n 1",
        "tail -n 1",
        "grep x",
        "ls | cat",
        "pwd | cat",
        "git status | wc -l",
        "ls | head -n 1",
        "pwd | wc -l",
    };
    for (clean_only_direct) |command| {
        try Helper.expectDirectOnly(input, arena, &fake, command, "clean");
        try Helper.expectReviewed(input, arena, &fake, command, null);
    }

    for ([_][]const u8{ "git status", "git diff", "git log -n 5" }) |command| {
        try Helper.expectDirectOnly(input, arena, &fake, command, "clean");
        try Helper.expectDirectOnly(input, arena, &fake, command, null);
    }

    var deny_rules = [_]types.PermissionRule{
        .{ .permission = @constCast("bash"), .pattern = @constCast("pwd"), .action = .deny },
        .{ .permission = @constCast("bash"), .pattern = @constCast("git status"), .action = .deny },
    };
    input.permission_rules = .{ .rules = &deny_rules };
    for ([_]struct { cmd: []const u8, profile: ?[]const u8 }{
        .{ .cmd = "pwd", .profile = "clean" },
        .{ .cmd = "git status", .profile = null },
        .{ .cmd = "git status", .profile = "clean" },
    }) |case| {
        const before = fake.calls;
        const outcome = try requestPermissionOutcome(
            input,
            arena,
            .{ .id = "deny", .name = "shell", .arguments_json = try Helper.shellArgs(arena, case.cmd, case.profile) },
            .auto,
            &.{},
        );
        try std.testing.expectEqual(ToolPermissionDecision.policy_denied, outcome.decision);
        try std.testing.expect(outcome.execution_authority == null);
        try std.testing.expectEqual(before, fake.calls);
    }

    var ask_rules = [_]types.PermissionRule{
        .{ .permission = @constCast("bash"), .pattern = @constCast("pwd"), .action = .ask },
    };
    input.permission_rules = .{ .rules = &ask_rules };
    input.permission_prompter = null;
    {
        const before = fake.calls;
        const outcome = try requestPermissionOutcome(
            input,
            arena,
            .{ .id = "ask", .name = "shell", .arguments_json = try Helper.shellArgs(arena, "pwd", "clean") },
            .auto,
            &.{},
        );
        try std.testing.expectEqual(ToolPermissionDecision.permission_required, outcome.decision);
        try std.testing.expectEqual(@as(?command_admission.PermissionRequirement, .configured_rule), outcome.requirement);
        try std.testing.expectEqual(before, fake.calls);
    }

    var allow_rules = [_]types.PermissionRule{
        .{ .permission = @constCast("bash"), .pattern = @constCast("npm test"), .action = .allow },
        .{ .permission = @constCast("bash"), .pattern = @constCast("zig build"), .action = .allow },
    };
    input.permission_rules = .{ .rules = &allow_rules };
    for (profiles) |profile| {
        for ([_][]const u8{ "npm test", "zig build" }) |command| {
            const before = fake.calls;
            const outcome = try requestPermissionOutcome(
                input,
                arena,
                .{ .id = "allow", .name = "shell", .arguments_json = try Helper.shellArgs(arena, command, profile) },
                .auto,
                &.{},
            );
            try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
            try std.testing.expectEqual(
                command_admission.ShellAuthorizationSource.configured_rule,
                outcome.execution_authority.?.run_command.shell_allowed.source,
            );
            try std.testing.expectEqual(before, fake.calls);
        }
    }

    input.permission_rules = .{};
    input.auto_classifier = permission_auto_classifier.Classifier.disabled();
    for (profiles) |profile| {
        for ([_][]const u8{ "npm test", "zig build", "which sh", "node -v" }) |command| {
            const outcome = try requestPermissionOutcome(
                input,
                arena,
                .{ .id = "disabled", .name = "shell", .arguments_json = try Helper.shellArgs(arena, command, profile) },
                .auto,
                &.{},
            );
            try std.testing.expect(outcome.execution_authority == null);
            try std.testing.expectEqual(@as(?types.ToolPermissionDenialReason, .review_unavailable), outcome.denial_reason);
        }
    }
    for ([_][]const u8{ "pwd", "printf x" }) |command| {
        const clean_direct = try requestPermissionOutcome(
            input,
            arena,
            .{ .id = "disabled-direct", .name = "shell", .arguments_json = try Helper.shellArgs(arena, command, "clean") },
            .auto,
            &.{},
        );
        try std.testing.expectEqual(ToolPermissionDecision.once, clean_direct.decision);
        try std.testing.expect(clean_direct.execution_authority.?.run_command == .direct_only);
    }
}

test "auto mode admission fixed-seed fuzz reviews non-direct shell commands" {
    const alloc = std.testing.allocator;
    const Kind = enum { git_read, clean_read, reviewed };
    const Entry = struct { command: []const u8, kind: Kind };
    const base = [_]Entry{
        .{ .command = "git status", .kind = .git_read },
        .{ .command = "git diff", .kind = .git_read },
        .{ .command = "git log -n 5", .kind = .git_read },
        .{ .command = "pwd", .kind = .clean_read },
        .{ .command = "ls", .kind = .clean_read },
        .{ .command = "cat", .kind = .clean_read },
        .{ .command = "printf x", .kind = .clean_read },
        .{ .command = "wc -l", .kind = .clean_read },
        .{ .command = "head -n 1", .kind = .clean_read },
        .{ .command = "tail -n 1", .kind = .clean_read },
        .{ .command = "grep x", .kind = .clean_read },
        .{ .command = "zig build", .kind = .reviewed },
        .{ .command = "npm test", .kind = .reviewed },
        .{ .command = "npm install", .kind = .reviewed },
        .{ .command = "bun test", .kind = .reviewed },
        .{ .command = "pnpm test", .kind = .reviewed },
        .{ .command = "yarn test", .kind = .reviewed },
        .{ .command = "node -v", .kind = .reviewed },
        .{ .command = "which sh", .kind = .reviewed },
        .{ .command = "cat README.md", .kind = .reviewed },
        .{ .command = "fx session current", .kind = .reviewed },
    };

    shell_snapshot.resetProcessOwnerForTest(noNamesSnapshotCapture);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    command_effect.setGitPreparedForTest(.{ .ready = .{ .executable = "/usr/bin/git", .filter_names = &.{} } });
    defer command_effect.setGitPreparedForTest(null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace_root);

    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var fake = FakeAutoClassifier{ .decision = .clear };
    var input = testInputWithClassifier(
        &worker,
        permission_auto_classifier.Classifier.withOverride(@ptrCast(&fake), FakeAutoClassifier.classify),
    );
    input.workspace_root = workspace_root;

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    var prng = std.Random.DefaultPrng.init(0x2026_1227);
    const rng = prng.random();
    var admitted: usize = 0;
    var reviewed: usize = 0;

    for (0..200) |_| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        const entry = base[rng.uintLessThan(usize, base.len)];
        const suffix_kind = rng.uintLessThan(u8, 6);
        const command = switch (suffix_kind) {
            0 => try arena.print("{s} && {s}", .{ entry.command, base[rng.uintLessThan(usize, base.len)].command }),
            1 => try arena.print("{s} | wc -l", .{entry.command}),
            2 => try arena.print("{s} 2>&1", .{entry.command}),
            else => entry.command,
        };
        const is_clean = rng.boolean();
        const profile = if (is_clean) "clean" else "user";
        const args = try arena.print(
            "{{\"action\":\"run\",\"command\":{f},\"profile\":{f}}}",
            .{ std.json.fmt(command, .{}), std.json.fmt(profile, .{}) },
        );
        const before = fake.calls;
        const outcome = try requestPermissionOutcome(
            input,
            arena,
            .{ .id = "fuzz", .name = "shell", .arguments_json = args },
            .auto,
            &.{},
        );
        const expect_direct = switch (suffix_kind) {
            0, 2 => false,
            // `wc -l` is a non-git direct stage, so piping to it stays direct
            // only under `clean` when the upstream stage is also direct.
            1 => is_clean and entry.kind != .reviewed,
            else => switch (entry.kind) {
                .git_read => true,
                .clean_read => is_clean,
                .reviewed => false,
            },
        };
        if (expect_direct) {
            admitted += 1;
            try std.testing.expectEqual(before, fake.calls);
            try std.testing.expect(outcome.execution_authority.?.run_command == .direct_only);
        } else {
            reviewed += 1;
            try std.testing.expectEqual(before + 1, fake.calls);
            try std.testing.expectEqual(
                command_admission.ShellAuthorizationSource.auto_classifier,
                outcome.execution_authority.?.run_command.shell_allowed.source,
            );
        }
    }
    try std.testing.expect(admitted > 0 and reviewed > 0);
}

test "ask-safe-labels: monitor and vision permission labels stay terminal-safe and bounded" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const unsafe_cadence = "5m\x1b[31m\xc2\x9b\u{202e}";
    const sched_label = try formatMonitorCommandLabel(arena, "monitor.scheduled", unsafe_cadence, "echo ok");
    try std.testing.expect(text_utils.isTerminalSafe(sched_label));
    try std.testing.expect(std.mem.find(u8, sched_label, "\\x1b[31m\\u{009b}\\u{202e}") != null);

    const ctx_with_until: command_admission.CommandContext = .{
        .command = "echo ok",
        .resolved_cwd = "/Users/example/ws",
        .target_os = .linux,
        .monitor_kind = .scheduled,
        .monitor_every = unsafe_cadence,
        .monitor_until = "done",
    };
    const expl_until = (try monitorCommandExplanation(arena, ctx_with_until)).?;
    try std.testing.expect(text_utils.isTerminalSafe(expl_until));

    var ctx_no_until = ctx_with_until;
    ctx_no_until.monitor_until = null;
    const expl_plain = (try monitorCommandExplanation(arena, ctx_no_until)).?;
    try std.testing.expect(text_utils.isTerminalSafe(expl_plain));

    const vision_targets = [_]command_admission.VisionPathExecutionTarget{
        .{
            .canonical_path = "/Users/example/img_\x1b[31m\u{202e}.png",
            .identity = .{ .device = 1, .inode = 2, .kind = .file },
        },
    };
    const vision_label = try formatVisionPathPermissionLabel(arena, .{ .targets = &vision_targets });
    try std.testing.expect(text_utils.isTerminalSafe(vision_label));
    try std.testing.expect(std.mem.find(u8, vision_label, "\\x1b[31m\\u{202e}") != null);

    const expanded_path = try arena.alloc(u8, 2000);
    @memset(expanded_path, 0x1b);
    const oversized_targets = [_]command_admission.VisionPathExecutionTarget{
        .{
            .canonical_path = expanded_path,
            .identity = .{ .device = 1, .inode = 3, .kind = .file },
        },
    };
    try std.testing.expectError(error.RequestProjectionTooLarge, formatVisionPathPermissionLabel(arena, .{ .targets = &oversized_targets }));

    if (comptime experiment_build.included) {
        const registry = tool_dispatch.Registry{ .tools = &.{test_builtin_tools.monitor} };
        var worker: WorkerRuntime = .{};
        defer worker.deinit(std.testing.allocator);
        const input = Input{
            .worker = &worker,
            .workspace_root = "/Users/example/ws",
            .tool_registry = registry,
            .permission_grants = &.{},
            .permission_rules = .{},
            .advertised_dynamic_tool_names = &.{},
            .mcp_runtime = .{},
        };
        const long_every = "1m " ++ text_utils.repeat("x", 300) ++ "\x1b[2J\u{202e}";
        const args = try arena.print("{{\"action\":\"start\",\"every\":{f},\"prompt\":\"ping\"}}", .{std.json.fmt(long_every, .{})});
        const req = try interactivePermissionRequest(input, arena, .{ .id = "rem", .name = "monitor", .arguments_json = args }, null);
        try std.testing.expect(text_utils.isTerminalSafe(req.label));
        const rem_expl = req.explanation.?;
        try std.testing.expect(text_utils.isTerminalSafe(rem_expl));
        try std.testing.expect(rem_expl.len <= 256);
    }
}
test "an unreadable permission target is a failed tool call, never allowed" {
    const alloc = std.testing.allocator;
    const probe = @import("../shared/dataless_policy_probe.zig");
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    input.workspace_root = workspace;
    input.tool_registry = .{ .tools = &.{ test_builtin_tools.read_file, test_builtin_tools.glob_files, test_builtin_tools.grep_files, test_builtin_tools.write_file, test_builtin_tools.edit_file } };
    io_mod.stat_check_for_test = &probe.failCloudStat;
    io_mod.realpath_check_for_test = &probe.failCloudStat;
    io_mod.bounded_stat_check_for_test = &probe.failCloudStat;
    defer io_mod.stat_check_for_test = null;
    defer io_mod.realpath_check_for_test = null;
    defer io_mod.bounded_stat_check_for_test = null;
    const calls = [_]ToolCall{
        .{ .id = "r", .name = "read_file", .arguments_json = "{\"path\":\"cloud/file.txt\"}" },
        .{ .id = "g", .name = "glob_files", .arguments_json = "{\"pattern\":\"**/*\",\"path\":\"cloud/file.txt\"}" },
        .{ .id = "s", .name = "grep_files", .arguments_json = "{\"pattern\":\"x\",\"path\":\"cloud/file.txt\"}" },
        .{ .id = "w", .name = "write_file", .arguments_json = "{\"path\":\"cloud/file.txt\",\"content\":\"new\"}" },
        .{ .id = "e", .name = "edit_file", .arguments_json = "{\"path\":\"cloud/file.txt\",\"old_string\":\"a\",\"new_string\":\"b\"}" },
    };
    for (calls) |call| {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const outcome = try requestPermissionOutcome(input, arena_state.allocator(), call, .yolo, &.{});
        const failure = outcome.tool_failure orelse return error.TestExpectedToolFailure;
        try std.testing.expect(outcome.execution_authority == null);
        if (builtin.target.os.tag == .macos) try std.testing.expect(std.mem.find(u8, failure, "cloud") != null);
    }
}

const PermIdSandboxFixture = struct {
    tmp: std.testing.TmpDir,
    policy: *sandbox_policy.Policy,
    worker: WorkerRuntime = .{},
    tools: [2]tool_dispatch.Tool = .{ test_builtin_tools.shell, test_builtin_tools.monitor },
    input: Input = undefined,
    shell: []const u8 = "",

    fn init(self: *PermIdSandboxFixture, alloc: Allocator, arena: Allocator) !void {
        self.* = .{ .tmp = std.testing.tmpDir(.{}), .policy = undefined };
        errdefer self.tmp.cleanup();
        const fx_home = try sandboxTestHome(arena, self.tmp.dir, true);
        const cfg = try arena.print("{{\"provider\":[\"{s}/fake-cli\"]}}", .{fx_home});
        self.policy = try loadSandboxTestPolicy(alloc, self.tmp.dir, fx_home, cfg);
        errdefer self.policy.destroy();
        self.input = testInputWithClassifier(&self.worker, permission_auto_classifier.Classifier.disabled());
        self.input.sandbox_policy = self.policy;
        self.input.tool_registry = .{ .tools = &self.tools };
        const probe = runCommandContext(self.input, arena, try permIdCall(arena, "shell", "p", "ls", "")) catch |err|
            switch (err) {
                error.MissingLoginShell, error.UnsupportedShell => return error.SkipZigTest,
                else => return err,
            };
        self.shell = probe.environment.user;
    }

    fn deinit(self: *PermIdSandboxFixture, alloc: Allocator) void {
        self.worker.deinit(alloc);
        self.policy.destroy();
        self.tmp.cleanup();
    }
};

fn permIdBashRule(pattern: []const u8, action: types.PermissionAction) types.PermissionRule {
    return .{ .permission = @constCast("bash"), .pattern = @constCast(pattern), .action = action };
}

fn permIdCall(arena: Allocator, name: []const u8, id: []const u8, cmd: []const u8, extra: []const u8) !ToolCall {
    const act: []const u8 = if (std.mem.eql(u8, name, "monitor")) "start" else "run";
    return .{
        .id = id,
        .name = name,
        .arguments_json = try arena.print(
            "{{\"action\":\"{s}\",\"command\":{f}{s}}}",
            .{ act, std.json.fmt(cmd, .{}), extra },
        ),
    };
}

fn permIdExpectDenied(
    alloc: Allocator,
    arena: Allocator,
    key: session_permission_state.RuleKey,
    ctx: command_admission.CommandContext,
    want: bool,
) !void {
    var empty: session_permission_state.State = .{};
    defer empty.deinit(alloc);
    var applied = try session_permission_state.apply(alloc, empty, .{ .set = .{
        .key = key,
        .display_identity = "perm-id-test",
        .decision = .deny,
        .expected_generation = null,
    } });
    var st = applied.takeApplied() orelse return error.TestExpectedAppliedState;
    defer st.deinit(alloc);
    try std.testing.expectEqual(want, try savedRunDeny(arena, st, ctx));
}

fn permIdKeyField(canonical: []const u8, index: usize) ![]const u8 {
    var off: usize = 0;
    for (0..index + 1) |i| {
        if (off + 8 > canonical.len) return error.TestUnexpectedResult;
        const len = std.math.cast(usize, std.mem.readInt(u64, canonical[off..][0..8], .big)) orelse
            return error.TestUnexpectedResult;
        off += 8;
        if (off + len > canonical.len) return error.TestUnexpectedResult;
        if (i == index) return canonical[off .. off + len];
        off += len;
    }
    unreachable;
}

test "permission identity: workspace_clean admission resists reserved prefix spoofing" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var worker: WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var input = testInputWithClassifier(&worker, permission_auto_classifier.Classifier.disabled());
    var clean_shell = test_builtin_tools.shell;
    clean_shell.captured_command_host = .workspace_clean;
    const tools = [_]tool_dispatch.Tool{clean_shell};
    input.tool_registry = .{ .tools = &tools };

    var trace = try debug_trace.TestTraceFile.start(alloc, "perm-id-ws.log", "permission");
    defer trace.deinit(alloc);

    const cmds = [_][]const u8{
        "echo hi",
        "@fx-placement:remote:prj_1:echo hi",
        "@fx-shell-mode:tty:echo hi",
        "@fx-terminal-env:user:8:/bin/zsh::echo hi",
        "@fx-workspace-clean:echo hi",
    };
    var r_allow = [_]types.PermissionRule{permIdBashRule("echo hi", .allow)};
    var r_deny_fx = [_]types.PermissionRule{permIdBashRule("@fx-*", .deny)};
    var r_deny_echo = [_]types.PermissionRule{permIdBashRule("echo hi", .deny)};
    for (cmds, 0..) |cmd, idx| {
        const spoof = idx > 0;
        const call = try permIdCall(arena, "shell", "ws", cmd, "");
        const target = try permissionTargetForCall(input, arena, call);
        const want_id = try std.mem.concat(arena, u8, &.{ "@fx-workspace-clean:", cmd });
        try std.testing.expect(std.mem.endsWith(u8, target, want_id));
        const checks = [_]struct { rules: []types.PermissionRule, want: ToolPermissionDecision }{
            .{ .rules = &r_allow, .want = if (spoof) .permission_required else .once },
            .{ .rules = &r_deny_fx, .want = if (spoof) .policy_denied else .permission_required },
            .{ .rules = &r_deny_echo, .want = if (spoof) .permission_required else .policy_denied },
        };
        for (checks) |ck| {
            input.permission_rules = .{ .rules = ck.rules };
            const out = try requestPermissionOutcome(input, arena, call, .ask, &.{});
            try std.testing.expectEqual(ck.want, out.decision);
        }
    }

    const tty_call = try permIdCall(arena, "shell", "wt", cmds[1], ",\"tty\":true");
    const tty_target = try permissionTargetForCall(input, arena, tty_call);
    const tty_id = try std.mem.concat(arena, u8, &.{ "@fx-shell-mode:tty:@fx-workspace-clean:", cmds[1] });
    try std.testing.expect(std.mem.endsWith(u8, tty_target, tty_id));
    try std.testing.expectEqualStrings(cmds[1], command_environment.commandFromPermissionIdentity(tty_id));
    try std.testing.expectEqual(@as(?[]const u8, null), command_environment.shellPathFromPermissionIdentity(tty_id));

    const colon_grant = "@fx-workspace-clean:echo a::b";
    const matched = permissions.patternForSessionGrantMatch("run_command", colon_grant);
    try std.testing.expectEqualStrings(colon_grant, matched);
    const grants = [_]types.PermissionGrant{.{
        .tool_name = @constCast("bash"),
        .target_path = @constCast(colon_grant),
        .shell_epoch = shell_snapshot.processOwner().approvalEpoch(),
    }};
    try std.testing.expect(permissions.sessionGrantAllowed(&grants, "run_command", colon_grant));
    try std.testing.expect(!permissions.sessionGrantAllowed(&grants, "run_command", "echo a::b"));

    const text = try trace.finish(alloc, 64 * 1024);
    defer alloc.free(text);
    const ws_ev = "event=perm_identity.target v=1 env=workspace_clean explicit=true";
    try std.testing.expect(std.mem.find(u8, text, ws_ev) != null);
    try std.testing.expect(std.mem.find(u8, text, "explicit=false") == null);
}

test "permission identity: remembered deny_key stays disjoint from profiled, remote, monitor, and legacy keys" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx: PermIdSandboxFixture = undefined;
    try fx.init(alloc, arena);
    defer fx.deinit(alloc);
    const input = fx.input;

    var trace = try debug_trace.TestTraceFile.start(alloc, "perm-id-deny.log", "permission");
    defer trace.deinit(alloc);

    const vu = try permIdCall(arena, "shell", "vu", "ls", ",\"profile\":\"user\"");
    const vc = try permIdCall(arena, "shell", "vc", "ls", ",\"profile\":\"clean\"");
    const vr = try permIdCall(arena, "shell", "vr", "ls", ",\"profile\":\"user\",\"runner\":\"remote\"");
    const ms = try permIdCall(arena, "monitor", "ms", "ls", "");
    const m5 = try permIdCall(arena, "monitor", "m5", "ls", ",\"every\":\"5m\"");
    const sp_u = try arena.print("@fx-terminal-env:user:{d}:{s}::ls", .{ fx.shell.len, fx.shell });
    const sp_c = try arena.print("@fx-terminal-env:clean:{d}:{s}::ls", .{ fx.shell.len, fx.shell });
    const sp_r = try std.mem.concat(arena, u8, &.{ "@fx-placement:remote:provider:", sp_u });
    const sp_rp = "@fx-placement:remote:provider:ls";
    const Pair = struct { spoof: ToolCall, victim: ToolCall };
    for ([_]Pair{
        .{ .spoof = try permIdCall(arena, "shell", "su", sp_u, ",\"profile\":\"user\""), .victim = vu },
        .{ .spoof = try permIdCall(arena, "shell", "sc", sp_c, ",\"profile\":\"clean\""), .victim = vc },
        .{ .spoof = try permIdCall(arena, "shell", "st", sp_u, ",\"tty\":true"), .victim = vu },
        .{ .spoof = try permIdCall(arena, "shell", "sr", sp_r, ",\"profile\":\"user\""), .victim = vr },
        .{ .spoof = try permIdCall(arena, "shell", "srp", sp_rp, ",\"profile\":\"user\""), .victim = vr },
        .{ .spoof = try permIdCall(arena, "monitor", "sms", sp_u, ""), .victim = ms },
        .{ .spoof = try permIdCall(arena, "monitor", "sm5", sp_u, ",\"every\":\"5m\""), .victim = m5 },
    }) |p| {
        const sp = try preparePermissionStateAction(input, arena, p.spoof);
        const vp = try preparePermissionStateAction(input, arena, p.victim);
        const sp_ctx = try runCommandContext(input, arena, p.spoof);
        const vp_ctx = try runCommandContext(input, arena, p.victim);
        try std.testing.expect(!sp.deny_key.eql(vp.key) and !sp.deny_key.eql(vp.deny_key));
        try permIdExpectDenied(alloc, arena, sp.deny_key, vp_ctx, false);
        try permIdExpectDenied(alloc, arena, sp.deny_key, sp_ctx, true);
        try permIdExpectDenied(alloc, arena, vp.deny_key, sp_ctx, false);
    }

    const ms_prep = try preparePermissionStateAction(input, arena, ms);
    const m5_prep = try preparePermissionStateAction(input, arena, m5);
    const m5_mode = try permIdKeyField(m5_prep.deny_key.canonical, 3);
    try std.testing.expectEqualStrings("any-env:monitor-stream", try permIdKeyField(ms_prep.deny_key.canonical, 3));
    try std.testing.expectEqualStrings("any-env:monitor-scheduled:5m", m5_mode);

    const ls_prep = try preparePermissionStateAction(input, arena, vu);
    const lt_call = try permIdCall(arena, "shell", "lt", "ls", ",\"tty\":true");
    const lt_prep = try preparePermissionStateAction(input, arena, lt_call);
    try std.testing.expectEqualStrings(ls_prep.deny_key.canonical, lt_prep.deny_key.canonical);
    const la_call = try permIdCall(arena, "shell", "la", "@fx-any-env:ls", "");
    try permIdExpectDenied(alloc, arena, ls_prep.deny_key, try runCommandContext(input, arena, vu), true);
    try permIdExpectDenied(alloc, arena, ls_prep.deny_key, try runCommandContext(input, arena, vc), true);
    try permIdExpectDenied(alloc, arena, ls_prep.deny_key, try runCommandContext(input, arena, la_call), false);

    const rem_prep = try preparePermissionStateAction(input, arena, vr);
    const rla = try permIdCall(arena, "shell", "rla", "@fx-any-env:ls", ",\"runner\":\"remote\"");
    const lra = try permIdCall(arena, "shell", "lra", "@fx-placement:remote:provider:@fx-any-env:ls", "");
    try permIdExpectDenied(alloc, arena, rem_prep.deny_key, try runCommandContext(input, arena, rla), false);
    try permIdExpectDenied(alloc, arena, rem_prep.deny_key, try runCommandContext(input, arena, lra), false);

    for ([_][]const u8{ "ls", "@fx-any-env:ls" }) |cmd| {
        const ctx = try runCommandContext(input, arena, try permIdCall(arena, "shell", "lc", cmd, ""));
        const os_tag = @tagName(ctx.target_os);
        const leg = try session_permission_state.commandKeyV2(arena, cmd, ctx.resolved_cwd, "foreground", os_tag);
        try permIdExpectDenied(alloc, arena, leg, ctx, true);
    }

    const max_id_bytes: usize = 4096;
    const base_call = try permIdCall(arena, "shell", "b", "x", "");
    const base_len = (try preparePermissionStateAction(input, arena, base_call)).key.canonical.len;
    const long_cmd = try arena.alloc(u8, 1 + (max_id_bytes - base_len));
    @memset(long_cmd, 'x');
    const long_call = try permIdCall(arena, "shell", "lx", long_cmd, "");
    const long_prep = try preparePermissionStateAction(input, arena, long_call);
    try std.testing.expectEqual(max_id_bytes, long_prep.key.canonical.len);
    try std.testing.expect(long_prep.deny_key.canonical.len < long_prep.key.canonical.len);
    const long_ctx = try runCommandContext(input, arena, long_call);
    const long_unprofiled = unprofiledCommandContext(long_ctx).?;
    try std.testing.expect((try unprofiledCommandDenyKey(arena, &long_unprofiled)).eql(long_prep.deny_key));

    const text = try trace.finish(alloc, 64 * 1024);
    defer alloc.free(text);
    for ([_][]const u8{ "env=user placement=local", "env=clean placement=local", "env=user placement=remote" }) |mid| {
        const needle = try arena.print("event=perm_identity.deny_key v=1 {s} kind=any_env", .{mid});
        try std.testing.expect(std.mem.find(u8, text, needle) != null);
    }
    try std.testing.expect(std.mem.find(u8, text, "kind=legacy") == null);
}

test "permission identity: seeded fuzz of deny_key non-collision" {
    const alloc = std.testing.allocator;
    var setup_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer setup_arena_state.deinit();
    var fx: PermIdSandboxFixture = undefined;
    try fx.init(alloc, setup_arena_state.allocator());
    defer fx.deinit(alloc);

    var prng: std.Random.DefaultPrng = .init(0x7a31_4c03);
    const rng = prng.random();
    const everies = [_]?[]const u8{ null, "5m", "2:5m", "any-env:5m" };
    const cmds = [_][]const u8{ "ls", "pwd", "echo a::b", "@fx-any-env:ls", "@fx-workspace-clean:ls" };
    var iter_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer iter_arena_state.deinit();
    for (0..512) |iter| {
        errdefer std.debug.print("seed=0x7a314c03 iter={d}\n", .{iter});
        _ = iter_arena_state.reset(.retain_capacity);
        const arena = iter_arena_state.allocator();
        const is_mon = rng.boolean();
        const is_remote = rng.boolean();
        const is_tty = !is_mon and !is_remote and rng.boolean();
        const v_cmd = cmds[rng.uintLessThan(usize, cmds.len)];
        const prof = if (rng.boolean()) "user" else "clean";
        const name: []const u8 = if (is_mon) "monitor" else "shell";
        const ev = everies[rng.uintLessThan(usize, everies.len)];
        const tty_opt: []const u8 = if (is_tty) ",\"tty\":true" else "";
        const rem_opt: []const u8 = if (is_remote) ",\"runner\":\"remote\"" else "";
        const extra = if (is_mon)
            (if (ev) |e| try arena.print(",\"every\":{f}", .{std.json.fmt(e, .{})}) else "")
        else
            try arena.print(",\"profile\":\"{s}\"{s}{s}", .{ prof, tty_opt, rem_opt });
        const v_call = try permIdCall(arena, name, "v", v_cmd, extra);
        const v_ctx = try runCommandContext(fx.input, arena, v_call);
        const v_prep = try preparePermissionStateAction(fx.input, arena, v_call);
        const v_id = try commandStateIdentity(arena, v_ctx);
        const s_cmd = switch (rng.uintLessThan(u8, 4)) {
            0 => v_id,
            1 => try std.mem.concat(arena, u8, &.{ "@fx-any-env:", v_cmd }),
            2 => try std.mem.concat(arena, u8, &.{ "@fx-placement:remote:provider:", v_id }),
            else => try std.mem.concat(arena, u8, &.{ "@fx-placement:remote:provider:", v_cmd }),
        };
        if (!std.mem.eql(u8, s_cmd, v_cmd)) {
            const s_extra: []const u8 = if (is_mon) extra else if (rng.boolean()) ",\"tty\":true" else "";
            const s_call = try permIdCall(arena, name, "s", s_cmd, s_extra);
            const s_ctx = try runCommandContext(fx.input, arena, s_call);
            const s_prep = try preparePermissionStateAction(fx.input, arena, s_call);
            try std.testing.expect(!s_prep.deny_key.eql(v_prep.key) and !s_prep.deny_key.eql(v_prep.deny_key));
            try permIdExpectDenied(alloc, arena, s_prep.deny_key, v_ctx, false);
            try permIdExpectDenied(alloc, arena, v_prep.deny_key, s_ctx, false);
        }
        const rev_cmd = try std.mem.concat(arena, u8, &.{ "@fx-any-env:", v_cmd });
        const rev_ctx = try runCommandContext(fx.input, arena, try permIdCall(arena, name, "r", rev_cmd, extra));
        try permIdExpectDenied(alloc, arena, v_prep.deny_key, rev_ctx, false);
        var leg_ctx = v_ctx;
        leg_ctx.environment = .legacy;
        leg_ctx.execution_mode = .captured;
        try permIdExpectDenied(alloc, arena, try commandStateKeyForContext(arena, leg_ctx), v_ctx, true);
    }
}
