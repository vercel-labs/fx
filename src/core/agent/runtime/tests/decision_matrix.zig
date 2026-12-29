const std = @import("std");
const support = @import("support.zig");
const builtin_tools = @import("../../../../builtins/tools.zig");
const types = @import("../../../shared/types.zig");
const io_mod = @import("../../../shared/io.zig");
const file_mutation_contract = @import("../../../tooling/file_mutation_contract.zig");
const permission_auto_classifier = @import("../../../permissions/auto_classifier.zig");
const permission_prompter = @import("../../../permissions/permission_prompter.zig");
const permission_request = @import("../../../permissions/permission_request.zig");
const shell_snapshot = @import("../../../terminal/shell_snapshot.zig");
const shell_resolver = @import("../../../terminal/shell_resolver.zig");
const tooling_tool_admission = @import("../../../tooling/tool_admission.zig");
const tool_dispatch = @import("../../../tooling/tool_dispatch.zig");
const tool_mcp_runtime = @import("../../../tooling/tool_mcp_runtime.zig");
const subagent_authority = @import("../../../subagent/authority.zig");
const subagent_execution = @import("../../../subagent/execution.zig");
const subagent_child_state = @import("../../../subagent/child_state.zig");
const mcp_access = @import("../../../mcp/access_policy.zig");
const lifecycle_hooks = @import("../../../hooks/hooks.zig");
const worker_runtime = @import("../../worker_runtime.zig");
const runtime_agent = @import("../agent.zig");
const runtime_deps = @import("../deps.zig");
const runtime_orchestrator = @import("../orchestrator.zig");
const runtime_tool_contracts = @import("../tool_contracts.zig");
const stream_provider = @import("../../stream_provider.zig");

const Allocator = std.mem.Allocator;
const PermissionGrant = types.PermissionGrant;
const PermissionRule = types.PermissionRule;
const PermissionMode = types.PermissionMode;
const ToolCall = types.ToolCall;

const FakeCompletion = support.FakeCompletion;
const FakeGateway = support.FakeGateway;
const FakeAgentRuntimeDeps = support.FakeAgentRuntimeDeps;
const PromptFixture = support.PromptFixture;

const files_alias = "mcp_files_read_page_1ab767d02ee36b6a";
const files_perm = "mcp_files_read_page";
const files_identity = "5:filesread.page";
const slack_alias = "mcp_slack_post_0f1e2d3c4b5a6978";
const slack_perm = "mcp_slack_post";
const slack_identity = "5:slackpost";

const Decision = enum { allow, ask, deny, unavailable };

const RuleState = enum { none, allow, ask, deny, deny_then_allow };
const GrantState = enum { none, exact, wrong_epoch };
const BRuleState = enum { none, allow_perm, deny_perm, allow_alias, deny_alias, deny_all };
const McpGrant = enum { none, exact, wrong };
const ProfileShape = enum { none, tools_read, mcp_files, mode_full };
const RCase = enum { none, tool_name, permission_name, path_pattern, shell_pattern, bash_only, terminal_only, write_tool_name };

const Kind = enum {
    a_read_in,
    a_read_out,
    a_glob_in,
    a_grep_out,
    a_write_in,
    a_write_out,
    a_edit_in,
    a_edit_out,
    a_shell_run_in,
    a_shell_run_out,
    a_shell_interact,
    a_shell_stop,
    a_subagent,
    r_shell_run_touch,
    b_direct,
    b_open,
    b_run,
    b_bridge,
    c_read,
    c_write,
    c_subagent,
    c_mcp_files,
    c_mcp_slack,
};

const Block = enum { a, b, c, r };

const Config = struct {
    block: Block,
    label: []const u8 = "",
    mode: PermissionMode = .ask,
    r_case: RCase = .none,
    rule_state: RuleState = .none,
    grant_state: GrantState = .none,
    rule_state_b: BRuleState = .none,
    mcp_loaded: bool = true,
    mcp_grant: McpGrant = .none,
    profile_shape: ProfileShape = .none,
    parent_mode: PermissionMode = .ask,
    child_mode: ?PermissionMode = null,
    children_nest: bool = true,
    kinds: []const Kind,
};

const Expected = struct { decision: Decision, reason: []const u8 };

const Observed = struct { id: []u8, decision: Decision };

const RunState = struct {
    alloc: Allocator,
    resolver: *subagent_authority.Resolver,
    child_id: []const u8,
    decisions: std.ArrayList(Observed) = .empty,
    fn deinit(self: *RunState) void {
        for (self.decisions.items) |entry| self.alloc.free(entry.id);
        self.decisions.deinit(self.alloc);
    }
    fn resolveLive(
        raw: *anyopaque,
        alloc: Allocator,
        call: ToolCall,
        workspace_root: []const u8,
        target: []const u8,
        target_kind: tool_dispatch.PermissionTargetKind,
    ) !runtime_deps.ResolvedLiveToolAuthority {
        const self: *RunState = @ptrCast(@alignCast(raw));
        const resolved = try subagent_execution.resolveLiveToolActionFor(
            self.resolver,
            self.child_id,
            null,
            alloc,
            call,
            workspace_root,
            target,
            target_kind,
        );
        const decision: Decision = switch (resolved.decision) {
            .allow => .allow,
            .ask => .ask,
            .deny => .deny,
            .unavailable => .unavailable,
        };
        try self.decisions.append(self.alloc, .{ .id = try self.alloc.dupe(u8, call.id), .decision = decision });
        return resolved;
    }
    fn liveMode(raw: *anyopaque, alloc: Allocator) !PermissionMode {
        const self: *RunState = @ptrCast(@alignCast(raw));
        return subagent_execution.livePermissionModeFor(self.resolver, self.child_id, null, alloc);
    }
};

const McpFixture = struct {
    loaded: bool,
    fn hasTool(_: *anyopaque, name: []const u8, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) tool_mcp_runtime.LookupError!tool_mcp_runtime.ToolAvailability {
        if (isMcpAlias(name)) return .available;
        return .absent;
    }
    fn permission(raw: *anyopaque, _: Allocator, alias: []const u8, _: types.PermissionRuleSet, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) tool_mcp_runtime.LookupError!tool_mcp_runtime.PermissionLookup {
        const self: *McpFixture = @ptrCast(@alignCast(raw));
        if (!self.loaded) return .no_catalog;
        const rows = [_]struct { alias: []const u8, name: []const u8, id: []const u8 }{
            .{ .alias = files_alias, .name = files_perm, .id = files_identity },
            .{ .alias = slack_alias, .name = slack_perm, .id = slack_identity },
        };
        for (rows) |row| if (std.mem.eql(u8, alias, row.alias)) return .{ .found = .{
            .name = @constCast(row.name),
            .alias = @constCast(row.alias),
            .identity = @constCast(row.id),
        } };
        return .{ .missing = null };
    }
};

fn isMcpAlias(name: []const u8) bool {
    return std.mem.eql(u8, name, files_alias) or std.mem.eql(u8, name, slack_alias);
}

const MatrixPrompter = struct {
    alloc: Allocator,
    prompts: std.ArrayList([]u8) = .empty,
    fn deinit(self: *MatrixPrompter) void {
        for (self.prompts.items) |id| self.alloc.free(id);
        self.prompts.deinit(self.alloc);
    }
    fn request(raw: *anyopaque, resp_alloc: Allocator, _: permission_request.PermissionRequest, call: ToolCall, _: ?*const @import("../../../output/diff.zig").FileReview, _: ?[]const PermissionGrant) anyerror!permission_request.OwnedPermissionResponse {
        const self: *MatrixPrompter = @ptrCast(@alignCast(raw));
        try self.prompts.append(self.alloc, try self.alloc.dupe(u8, call.id));
        return permission_request.OwnedPermissionResponse.init(resp_alloc, .deny, null);
    }
    fn prompter(self: *MatrixPrompter) permission_prompter.Prompter {
        return .{ .context = @ptrCast(self), .request_fn = request, .person_answers = true };
    }
    fn countFor(self: *const MatrixPrompter, id: []const u8) usize {
        var count: usize = 0;
        for (self.prompts.items) |item| if (std.mem.eql(u8, item, id)) {
            count += 1;
        };
        return count;
    }
};

threadlocal var active_admission: ?*AdmissionCtx = null;

const AdmissionCtx = struct {
    alloc: Allocator,
    workspace: []const u8,
    rules: types.PermissionRuleSet,
    grants: []const PermissionGrant,
    worker: *worker_runtime.WorkerRuntime,
    prompter: *MatrixPrompter,
    mcp_fixture: *McpFixture,
    mcp_runtime: tool_mcp_runtime.RuntimeCapabilities = .{},
    tools: []const tool_dispatch.Tool,
    fn inputWithLive(self: *const AdmissionCtx, live_authority: ?runtime_tool_contracts.LiveToolAuthority, local_grants: []const PermissionGrant, advertised_dynamic_tool_names: []const []const u8) tooling_tool_admission.Input {
        return .{ .workspace_root = self.workspace, .permission_grants = if (live_authority) |live| live.grants else local_grants, .permission_rules = if (live_authority) |live| live.rules else self.rules, .session_permission_state = if (live_authority) |live| live.permission_state else null, .tool_registry = .{ .tools = self.tools }, .worker = self.worker, .advertised_dynamic_tool_names = if (live_authority) |live| live.integrations else advertised_dynamic_tool_names, .mcp_runtime = self.mcp_runtime, .auto_classifier = permission_auto_classifier.Classifier.disabled(), .permission_prompter = self.prompter.prompter(), .may_suggest_siblings = true };
    }
    fn request(raw: *anyopaque, arena: Allocator, call: ToolCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?runtime_tool_contracts.LiveToolAuthority, revalidation: ?runtime_tool_contracts.LivePermissionRevalidation, advertised_dynamic_tool_names: []const []const u8) !@import("../../../permissions/command_admission.zig").PermissionOutcome {
        const self: *AdmissionCtx = @ptrCast(@alignCast(raw));
        var input = self.inputWithLive(live_authority, local_grants, advertised_dynamic_tool_names);
        input.permission_review_turn = review_turn;
        if (revalidation) |rev| return switch (rev) {
            .action => |action| tooling_tool_admission.revalidateLiveActionPermissionOutcome(input, arena, call, permission_mode, local_grants, action.authority, action.human_approval),
        };
        return tooling_tool_admission.requestPermissionOutcome(input, arena, call, permission_mode, local_grants);
    }
    fn requestPrepared(raw: *anyopaque, arena: Allocator, call: ToolCall, prepared: *tooling_tool_admission.PreparedFileMutationCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?runtime_tool_contracts.LiveToolAuthority, advertised_dynamic_tool_names: []const []const u8) !@import("../../../permissions/command_admission.zig").PermissionOutcome {
        const self: *AdmissionCtx = @ptrCast(@alignCast(raw));
        var input = self.inputWithLive(live_authority, local_grants, advertised_dynamic_tool_names);
        input.permission_review_turn = review_turn;
        return tooling_tool_admission.requestPreparedFileMutationPermissionOutcome(input, arena, call, prepared, permission_mode, local_grants);
    }
};

fn matrixPermissionTarget(_: *anyopaque, arena: Allocator, call: ToolCall, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
    const ctx = active_admission orelse return error.TestUnexpectedResult;
    if (file_mutation_contract.isToolName(call.name)) {
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, call.arguments_json, .{});
        const path_arg = parsed.object.get("path") orelse return error.InvalidToolArguments;
        if (std.Io.Dir.path.isAbsolute(path_arg.string)) return arena.dupe(u8, path_arg.string);
        return std.Io.Dir.path.join(arena, &.{ ctx.workspace, path_arg.string });
    }
    const input = ctx.inputWithLive(null, ctx.grants, advertised_dynamic_tool_names);
    return tooling_tool_admission.permissionTargetForLiveAuthority(input, arena, call);
}

fn snapshotCurrent(_: *anyopaque, _: Allocator, _: []const u8, _: types.McpToolBinding) anyerror!tool_mcp_runtime.DefinitionSnapshot {
    return .current;
}

fn validateTexts(_: *anyopaque, _: Allocator, call: ToolCall) anyerror!runtime_tool_contracts.ToolCallValidationTexts {
    return .{ .result = .{ .valid = .{ .mcp_runtime_generation = if (isMcpAlias(call.name)) 1 else null } } };
}

const Harness = struct {
    workspace: []u8,
    outside: []u8,
    fx_home: []u8,
    shell_identity: []u8,
    epoch: u64,
    schema: std.json.Parsed(std.json.Value),
    next_child: usize = 0,
    total_configs: usize = 0,
    total_decisions: usize = 0,
    fn buildCall(self: *Harness, arena: Allocator, kind: Kind) !ToolCall {
        const id = @tagName(kind);
        return switch (kind) {
            .a_read_in, .c_read => .{ .id = id, .name = "read_file", .arguments_json = "{\"path\":\"in.txt\"}" },
            .a_read_out => .{ .id = id, .name = "read_file", .arguments_json = try arena.print("{{\"path\":\"{s}/read.txt\"}}", .{self.outside}) },
            .a_glob_in => .{ .id = id, .name = "glob_files", .arguments_json = "{\"pattern\":\"*\",\"path\":\".\"}" },
            .a_grep_out => .{ .id = id, .name = "grep_files", .arguments_json = try arena.print("{{\"pattern\":\"needle\",\"path\":\"{s}\"}}", .{self.outside}) },
            .a_write_in, .c_write => .{ .id = id, .name = "write_file", .arguments_json = "{\"path\":\"written.txt\",\"content\":\"hi\"}" },
            .a_write_out => .{ .id = id, .name = "write_file", .arguments_json = try arena.print("{{\"path\":\"{s}/written.txt\",\"content\":\"hi\"}}", .{self.outside}) },
            .a_edit_in => .{ .id = id, .name = "edit_file", .arguments_json = "{\"path\":\"edit.txt\",\"old_string\":\"old\",\"new_string\":\"new\"}" },
            .a_edit_out => .{ .id = id, .name = "edit_file", .arguments_json = try arena.print("{{\"path\":\"{s}/edit.txt\",\"old_string\":\"old\",\"new_string\":\"new\"}}", .{self.outside}) },
            .a_shell_run_in => .{ .id = id, .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"echo hi\"}" },
            .a_shell_run_out => .{ .id = id, .name = "shell", .arguments_json = try arena.print("{{\"action\":\"run\",\"cwd\":\"{s}\",\"command\":\"echo hi\"}}", .{self.outside}) },
            .a_shell_interact => .{ .id = id, .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}" },
            .a_shell_stop => .{ .id = id, .name = "shell", .arguments_json = "{\"action\":\"stop\",\"session_id\":\"shell-1\"}" },
            .a_subagent, .c_subagent => .{ .id = id, .name = "subagent", .arguments_json = "{\"action\":\"status\"}" },
            .r_shell_run_touch => .{ .id = id, .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"touch x\"}" },
            .b_direct => .{ .id = id, .name = files_alias, .arguments_json = "{}" },
            .b_open => .{ .id = id, .name = "toolbox", .arguments_json = try arena.print("{{\"open\":\"{s}\"}}", .{files_alias}) },
            .b_run => .{ .id = id, .name = "toolbox", .arguments_json = try arena.print("{{\"run\":\"{s}\",\"arguments\":{{}}}}", .{files_alias}) },
            .b_bridge => .{ .id = id, .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"fx mcp call files read_page\"}" },
            .c_mcp_files => .{ .id = id, .name = files_alias, .arguments_json = "{}" },
            .c_mcp_slack => .{ .id = id, .name = slack_alias, .arguments_json = "{}" },
        };
    }
};

fn requiresApproval(kind: Kind) bool {
    return switch (kind) {
        .a_read_in, .a_read_out, .a_glob_in, .a_grep_out, .a_subagent, .c_read, .c_subagent => false,
        .a_write_in, .a_write_out, .a_edit_in, .a_edit_out, .a_shell_run_in, .a_shell_run_out, .a_shell_interact, .a_shell_stop, .r_shell_run_touch, .c_write, .b_bridge => true,
        .b_direct, .b_open, .b_run, .c_mcp_files, .c_mcp_slack => true,
    };
}

fn ruleAction(state: RuleState) ?types.PermissionAction {
    return switch (state) {
        .none => null,
        .allow, .deny_then_allow => .allow,
        .ask => .ask,
        .deny => .deny,
    };
}

fn makeRules(arena: Allocator, state: RuleState) !types.PermissionRuleSet {
    const perms = [_][]const u8{ "read", "glob", "grep", "edit", "bash", "terminal", "subagent" };
    if (state == .none) return .{};
    if (state == .deny_then_allow) {
        const list = try arena.alloc(PermissionRule, perms.len * 2);
        for (perms, 0..) |perm, i| {
            list[i * 2] = .{ .permission = @constCast(perm), .pattern = @constCast("*"), .action = .deny };
            list[i * 2 + 1] = .{ .permission = @constCast(perm), .pattern = @constCast("*"), .action = .allow };
        }
        return .{ .rules = list };
    }
    const action = ruleAction(state).?;
    const list = try arena.alloc(PermissionRule, perms.len);
    for (perms, 0..) |perm, i| list[i] = .{ .permission = @constCast(perm), .pattern = @constCast("*"), .action = action };
    return .{ .rules = list };
}

fn makeRulesR(arena: Allocator, case: RCase) !types.PermissionRuleSet {
    const spec: ?struct { perm: []const u8, pattern: []const u8 } = switch (case) {
        .none => null,
        .tool_name => .{ .perm = "read_file", .pattern = "*" },
        .permission_name => .{ .perm = "read", .pattern = "*" },
        .path_pattern => .{ .perm = "read", .pattern = "in.txt" },
        .shell_pattern => .{ .perm = "bash", .pattern = "echo *" },
        .bash_only => .{ .perm = "bash", .pattern = "*" },
        .terminal_only => .{ .perm = "terminal", .pattern = "*" },
        .write_tool_name => .{ .perm = "write_file", .pattern = "*" },
    };
    const chosen = spec orelse return .{};
    const list = try arena.alloc(PermissionRule, 1);
    list[0] = .{ .permission = @constCast(chosen.perm), .pattern = @constCast(chosen.pattern), .action = .allow };
    return .{ .rules = list };
}

fn makeRulesB(arena: Allocator, state: BRuleState) !types.PermissionRuleSet {
    if (state == .none) return .{};
    const rule = switch (state) {
        .none => unreachable,
        .allow_perm => PermissionRule{ .permission = @constCast(files_perm), .pattern = @constCast("*"), .action = .allow },
        .deny_perm => PermissionRule{ .permission = @constCast(files_perm), .pattern = @constCast("*"), .action = .deny },
        .allow_alias => PermissionRule{ .permission = @constCast(files_alias), .pattern = @constCast("*"), .action = .allow },
        .deny_alias => PermissionRule{ .permission = @constCast(files_alias), .pattern = @constCast("*"), .action = .deny },
        .deny_all => PermissionRule{ .permission = @constCast("mcp_*"), .pattern = @constCast("*"), .action = .deny },
    };
    const list = try arena.alloc(PermissionRule, 1);
    list[0] = rule;
    return .{ .rules = list };
}

fn makeGrantsB(arena: Allocator, grant: McpGrant) ![]const PermissionGrant {
    if (grant == .none) return &.{};
    const list = try arena.alloc(PermissionGrant, 1);
    list[0] = .{
        .tool_name = @constCast(files_perm),
        .target_path = @constCast(if (grant == .exact) files_identity else "5:filesread.pag*"),
        .shell_epoch = 0,
    };
    return list;
}

fn makeGrants(arena: Allocator, h: *Harness, cfg: Config, kinds: []const Kind) ![]const PermissionGrant {
    if (cfg.grant_state == .none) return &.{};
    const epoch: u64 = if (cfg.grant_state == .exact) h.epoch else h.epoch + 1;
    var list: std.ArrayList(PermissionGrant) = .empty;
    for (kinds) |kind| {
        const tool_name: []const u8 = switch (kind) {
            .a_read_in, .a_read_out => "read",
            .a_glob_in => "glob",
            .a_grep_out => "grep",
            .a_write_in, .a_write_out, .a_edit_in, .a_edit_out => "edit",
            .a_shell_run_in, .a_shell_run_out => "bash",
            .a_shell_interact, .a_shell_stop => "terminal",
            .a_subagent => "subagent",
            else => continue,
        };
        const target: []const u8 = switch (kind) {
            .a_read_in => try arena.print("{s}/in.txt", .{h.workspace}),
            .a_read_out => try arena.print("{s}/read.txt", .{h.outside}),
            .a_glob_in => h.workspace,
            .a_grep_out => h.outside,
            .a_write_in, .a_edit_in => try arena.print("{s}/**", .{h.workspace}),
            .a_write_out, .a_edit_out => try arena.print("{s}/**", .{h.outside}),
            .a_shell_run_in, .a_shell_run_out => h.shell_identity,
            .a_shell_interact, .a_shell_stop => "shell",
            .a_subagent => "subagent",
            else => unreachable,
        };
        try list.append(arena, .{ .tool_name = @constCast(tool_name), .target_path = @constCast(target), .shell_epoch = epoch });
    }
    return list.items;
}

fn modeRank(mode: PermissionMode) u2 {
    return @backingInt(mode);
}

fn expectedA(cfg: Config, kind: Kind) Expected {
    if (cfg.mode == .yolo) return .{ .decision = .allow, .reason = "full access allows every visible tool" };
    const rule = switch (cfg.rule_state) {
        .none => types.RuleDecision.none,
        .allow => types.RuleDecision.allow,
        .ask => types.RuleDecision.ask,
        .deny => types.RuleDecision.deny,
        .deny_then_allow => types.RuleDecision.allow,
    };
    if (rule == .deny) return .{ .decision = .deny, .reason = "deny rule wins" };
    if (rule == .allow) return .{ .decision = .allow, .reason = "allow rule wins" };
    const grant_matches = switch (cfg.grant_state) {
        .none => false,
        .exact => true,
        .wrong_epoch => switch (kind) {
            .a_shell_run_in, .a_shell_run_out => false,
            else => true,
        },
    };
    if (grant_matches) return .{ .decision = .allow, .reason = "exact session grant matches; shell epoch only retires command grants" };
    return .{ .decision = .ask, .reason = "no allow, deny, or matching grant" };
}

fn bRuleDecision(state: BRuleState, is_open: bool, loaded: bool) types.RuleDecision {
    if (state == .none) return .none;
    if (is_open) return if (state == .deny_all) .deny else .none;
    return switch (state) {
        .none => unreachable,
        .allow_perm => if (loaded) .ask else .none,
        .deny_perm => if (loaded) .deny else .none,
        .allow_alias => .allow,
        .deny_alias => .deny,
        .deny_all => .deny,
    };
}

fn expectedB(cfg: Config, kind: Kind) Expected {
    if (kind == .b_bridge) return if (cfg.mode == .yolo) .{ .decision = .allow, .reason = "bridge is a shell run; full access allows it" } else .{ .decision = .ask, .reason = "bridge is a shell run; no bash rule or grant in block B" };
    if (cfg.mode == .yolo) return .{ .decision = .allow, .reason = "full access allows visible MCP paths and ignores rules" };
    if (kind == .b_open) return if (cfg.rule_state_b == .deny_all) .{ .decision = .deny, .reason = "mcp_* deny matches mcp_select_tool open" } else .{ .decision = .ask, .reason = "open is decided as mcp_select_tool; no rule names it and no open grant exists" };
    const hidden = switch (cfg.rule_state_b) {
        .deny_all, .deny_alias => true,
        .deny_perm => cfg.mcp_loaded,
        else => false,
    };
    if (hidden) return .{ .decision = .unavailable, .reason = "resolver drops an MCP integration hidden by a deny rule outside full access" };
    const listed = cfg.mcp_loaded;
    return switch (bRuleDecision(cfg.rule_state_b, false, listed)) {
        .deny => .{ .decision = .deny, .reason = "MCP deny rule names the tool" },
        .allow => if (listed) .{ .decision = .allow, .reason = "exact alias allow stands for a listed MCP tool" } else .{ .decision = .ask, .reason = "allow of an unlisted MCP tool asks because its names are unknown" },
        .ask, .none => if (cfg.mcp_grant == .exact and listed) .{ .decision = .allow, .reason = "exact MCP grant matches the listed tool's identity" } else .{ .decision = .ask, .reason = "MCP allow by permission name alone, no rule, missing grant, or unlisted exact identity" },
    };
}

fn cVisible(cfg: Config, kind: Kind) bool {
    return switch (kind) {
        .c_read => true,
        .c_write => cfg.profile_shape != .tools_read,
        .c_subagent => cfg.children_nest and cfg.profile_shape != .tools_read,
        .c_mcp_files => true,
        .c_mcp_slack => cfg.profile_shape != .mcp_files,
        else => unreachable,
    };
}

fn cEffectiveMode(cfg: Config) PermissionMode {
    if (cfg.child_mode) |own| return own;
    const inherited = cfg.parent_mode;
    const requested: PermissionMode = if (cfg.profile_shape == .mode_full) .yolo else inherited;
    return if (modeRank(requested) > modeRank(inherited)) inherited else requested;
}

fn expectedC(cfg: Config, kind: Kind) Expected {
    if (!cVisible(cfg, kind)) return .{ .decision = .unavailable, .reason = "profile tools/MCP scope or second-level nesting hides the tool" };
    if (cEffectiveMode(cfg) == .yolo) return .{ .decision = .allow, .reason = "effective child mode is full access" };
    return .{ .decision = .ask, .reason = "no rules or grants; effective mode asks or runs auto" };
}

const Effect = struct { prompt: bool, exec: bool };

fn expectedEffect(cfg: Config, kind: Kind, decision: Decision) Effect {
    if (decision == .deny or decision == .unavailable) return .{ .prompt = false, .exec = false };
    if (decision == .allow) return .{ .prompt = false, .exec = true };
    const run_or_prompt = if (!requiresApproval(kind)) Effect{ .prompt = false, .exec = true } else Effect{ .prompt = true, .exec = false };
    return switch (cfg.block) {
        .a => if (cfg.rule_state == .ask) (if (cfg.mode == .auto and (kind == .a_edit_in or kind == .a_edit_out)) Effect{ .prompt = false, .exec = false } else Effect{ .prompt = true, .exec = false }) else if (cfg.mode == .auto and (kind == .a_write_in or kind == .a_edit_in or kind == .a_shell_interact or kind == .a_shell_run_in)) Effect{ .prompt = false, .exec = true } else if (cfg.mode == .auto and requiresApproval(kind)) Effect{ .prompt = false, .exec = false } else run_or_prompt,
        .b => if (kind != .b_bridge and (kind == .b_open or (cfg.rule_state_b == .allow_alias and !cfg.mcp_loaded))) Effect{ .prompt = false, .exec = true } else if (cfg.mode == .auto and (kind == .b_bridge or cfg.rule_state_b != .allow_perm or !cfg.mcp_loaded)) Effect{ .prompt = false, .exec = false } else Effect{ .prompt = true, .exec = false },
        .c => if (cEffectiveMode(cfg) == .auto and kind == .c_write) Effect{ .prompt = false, .exec = true } else if (cEffectiveMode(cfg) == .auto and requiresApproval(kind)) Effect{ .prompt = false, .exec = false } else run_or_prompt,
        .r => .{ .prompt = requiresApproval(kind), .exec = !requiresApproval(kind) },
    };
}

fn expectedR(cfg: Config, kind: Kind) Expected {
    const allowed = switch (cfg.r_case) {
        .none => false,
        .tool_name => kind == .a_read_in or kind == .a_read_out,
        .permission_name, .path_pattern => kind == .a_read_in,
        .shell_pattern => kind == .a_shell_run_in or kind == .a_shell_run_out,
        .bash_only => kind == .a_shell_run_in,
        .terminal_only => kind == .a_shell_interact,
        .write_tool_name => kind == .a_write_in,
    };
    if (allowed) return .{ .decision = .allow, .reason = "the rule matches this tool name, permission name, path, command, or shell identity" };
    return .{ .decision = .ask, .reason = "no rule matches this tool name, permission name, path, command, or shell identity" };
}

fn expectedGrouped(cfg: Config, kind: Kind) Expected {
    return switch (cfg.block) {
        .a => expectedA(cfg, kind),
        .b => expectedB(cfg, kind),
        .c => expectedC(cfg, kind),
        .r => expectedR(cfg, kind),
    };
}

fn callById(run: *RunState, id: []const u8) ?Decision {
    var found: ?Decision = null;
    for (run.decisions.items) |entry| {
        if (std.mem.eql(u8, entry.id, id)) found = entry.decision;
    }
    return found;
}

fn wasExecuted(hooks: *const FakeAgentRuntimeDeps, id: []const u8) bool {
    for (hooks.executed_call_ids.items) |item| {
        if (std.mem.eql(u8, item, id)) return true;
    }
    return false;
}

fn runLabeled(h: *Harness, alloc: Allocator, comptime fmt: []const u8, args: anytype, cfg: Config) !void {
    const label = try alloc.print(fmt, args);
    defer alloc.free(label);
    var labeled = cfg;
    labeled.label = label;
    runConfig(h, labeled) catch |err| {
        std.debug.print("CONFIG {s} failed: {s}\n", .{ label, @errorName(err) });
        return err;
    };
}

fn runConfig(h: *Harness, cfg: Config) !void {
    const alloc = std.testing.allocator;
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    h.total_configs += 1;
    h.next_child += 1;
    const child_id = try alloc.print("matrix-child-{d}", .{h.next_child});
    defer alloc.free(child_id);
    var local_parent: subagent_child_state.TestParent = undefined;
    try local_parent.init(alloc);
    defer local_parent.deinit();
    var registry = try subagent_child_state.Registry.init(alloc, local_parent.parent.id());
    defer registry.deinit(alloc);
    var work = subagent_child_state.ActiveWork{ .id = try alloc.print("work-{d}", .{h.next_child}), .message = try alloc.dupe(u8, "matrix"), .permission_mode = .ask, .created_at_ms = 1 };
    defer work.deinit(alloc);
    try registry.appendOneOff(alloc, child_id, work);
    if (cfg.profile_shape != .none) {
        const name: []const u8 = switch (cfg.profile_shape) {
            .none => unreachable,
            .tools_read => "tools_read",
            .mcp_files => "mcp_files",
            .mode_full => "mode_full",
        };
        try registry.setProfile(alloc, child_id, name);
    }
    try local_parent.stateStore().save(alloc, registry);
    const rules = switch (cfg.block) {
        .a => try makeRules(scratch, cfg.rule_state),
        .b => try makeRulesB(scratch, cfg.rule_state_b),
        .c => types.PermissionRuleSet{},
        .r => try makeRulesR(scratch, cfg.r_case),
    };
    const grants = switch (cfg.block) {
        .a => try makeGrants(scratch, h, cfg, cfg.kinds),
        .b => try makeGrantsB(scratch, cfg.mcp_grant),
        .c => &.{},
        .r => &.{},
    };
    var host_tools: std.ArrayList([]const u8) = .empty;
    for (support.test_tools) |tool| try host_tools.append(scratch, tool.name);
    try host_tools.appendSlice(scratch, &.{ "mcp_select_tool", "capability_search", "skill" });
    const host_integrations: []const []const u8 = &.{ files_alias, slack_alias };
    var servers = [_]mcp_access.ServerIdentity{ .{ .name = @constCast("files") }, .{ .name = @constCast("slack") } };
    var mcp_tools_loaded = [_]mcp_access.ToolIdentity{
        .{ .name = @constCast(files_alias), .server_name = @constCast("files"), .permission_name = @constCast(files_perm), .identity = @constCast(files_identity) },
        .{ .name = @constCast(slack_alias), .server_name = @constCast("slack"), .permission_name = @constCast(slack_perm), .identity = @constCast(slack_identity) },
    };
    var no_tools = [_]mcp_access.ToolIdentity{};
    const mcp_block = cfg.block == .b or cfg.block == .c;
    var view = mcp_access.View{ .runtime_generation = 1, .owner_id = @constCast("root"), .parent_id = @constCast("root"), .servers = &servers, .tools = if (!mcp_block or cfg.mcp_loaded) &mcp_tools_loaded else &no_tools };
    var host_ctx = HostCtx{ .tools = host_tools.items, .integrations = host_integrations, .rules = rules, .grants = grants, .view = if (mcp_block) &view else null, .parent_mode = cfg.parent_mode, .own_mode = cfg.child_mode, .child_id = child_id };
    var cache = subagent_authority.ProfileCache{ .alloc = alloc, .roots = .{ .home = h.fx_home, .workspace_root = null } };
    defer cache.deinit();
    var resolver = subagent_authority.Resolver{ .children = &local_parent.children, .root_id = local_parent.parent.id(), .host = .{ .context = &host_ctx, .resolve_fn = HostCtx.resolve, .parent_permission_mode_fn = HostCtx.parentMode, .child_permission_mode_fn = if (cfg.child_mode != null) HostCtx.ownMode else null }, .profiles = &cache, .children_nest = cfg.children_nest };
    var run = RunState{ .alloc = alloc, .resolver = &resolver, .child_id = child_id };
    defer run.deinit();
    var prompter = MatrixPrompter{ .alloc = alloc };
    defer prompter.deinit();
    var mcp_fixture = McpFixture{ .loaded = cfg.mcp_loaded };
    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var admission = AdmissionCtx{ .alloc = alloc, .workspace = h.workspace, .rules = rules, .grants = grants, .worker = &worker, .prompter = &prompter, .mcp_fixture = &mcp_fixture, .tools = support.test_tools[0..] };
    admission.mcp_runtime = .{ .context = @ptrCast(&mcp_fixture), .has_tool = McpFixture.hasTool, .permission = if (mcp_block and cfg.mcp_loaded) McpFixture.permission else null, .access = .unrestricted };
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.live_tool_authority = .{ .context = &run, .resolve_fn = RunState.resolveLive, .permission_mode_fn = RunState.liveMode };
    hooks.permission_request_override = .{ .context = &admission, .request_fn = AdmissionCtx.request };
    if (mcp_block) hooks.validate_tool_call_texts_override = validateTexts;
    const calls = try scratch.alloc(ToolCall, cfg.kinds.len);
    for (cfg.kinds, 0..) |kind, i| calls[i] = try h.buildCall(scratch, kind);
    const completions = try scratch.alloc(FakeCompletion, calls.len + 1);
    for (calls, 0..) |_, i| completions[i] = .{ .tool_calls = calls[i .. i + 1] };
    completions[calls.len] = .{ .content = "done" };
    var gateway = FakeGateway.init(alloc, completions);
    defer gateway.deinit();
    var deps = hooks.deps();
    deps.agent_stream_provider = gateway.provider();
    deps.permission_target_for_call = matrixPermissionTarget;
    deps.request_prepared_file_mutation_permission = AdmissionCtx.requestPrepared;
    deps.snapshot_mcp_definition = snapshotCurrent;
    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);
    var fixture = PromptFixture{ .workspace_root = h.workspace };
    var config = fixture.config();
    config.agent_step_limit = calls.len + 4;
    if (mcp_block) {
        const dynamic = try scratch.alloc(stream_provider.DynamicFunctionTool, 2);
        const rows = [_]struct { alias: []const u8, description: []const u8 }{
            .{ .alias = files_alias, .description = "read a page" },
            .{ .alias = slack_alias, .description = "post a message" },
        };
        for (dynamic, rows) |*tool, row| tool.* = .{ .name = row.alias, .description = row.description, .input_schema = h.schema.value, .mcp_binding = .{ .runtime_generation = 1, .connection_generation = 1, .catalog_generation = 1, .auth_generation = 1 } };
        config.initial_dynamic_tools = dynamic;
        config.advertised_tool_names = &.{ "read_file", "write_file", "edit_file", "glob_files", "grep_files", "shell", "subagent", "toolbox" };
        config.advertised_functions = &.{ builtin_tools.read_file.model_schema, builtin_tools.write_file.model_schema, builtin_tools.edit_file.model_schema, builtin_tools.glob_files.model_schema, builtin_tools.grep_files.model_schema, builtin_tools.shell.model_schema, builtin_tools.subagent.model_schema, builtin_tools.toolbox.model_schema };
    }
    var job = fixture.job();
    job.permission_mode = cfg.mode;
    const lifecycle = support.testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, h.workspace);
    active_admission = &admission;
    defer active_admission = null;
    try runtime_orchestrator.processAgentPrompt(&agent, &deps, null, lifecycle, config, job);
    for (cfg.kinds) |kind| {
        const id = @tagName(kind);
        const actual = callById(&run, id) orelse {
            std.debug.print("CONFIG {s} call {s}: no live decision\n", .{ cfg.label, id });
            return error.TestMissingDecision;
        };
        const expected = expectedGrouped(cfg, kind);
        h.total_decisions += 1;
        if (actual != expected.decision) {
            std.debug.print("CONFIG {s} call {s}: expected {s} ({s}) got {s}\n", .{ cfg.label, id, @tagName(expected.decision), expected.reason, @tagName(actual) });
            return error.TestDecisionMismatch;
        }
        const prompted = prompter.countFor(id) > 0;
        const executed = wasExecuted(&hooks, id);
        const effect = expectedEffect(cfg, kind, expected.decision);
        if (prompted != effect.prompt or executed != effect.exec) {
            std.debug.print("CONFIG {s} call {s}: decision {s} expected prompt={} exec={} got prompt={} exec={}\n", .{ cfg.label, id, @tagName(actual), effect.prompt, effect.exec, prompted, executed });
            return error.TestEffectMismatch;
        }
    }
}

const HostCtx = struct {
    tools: []const []const u8,
    integrations: []const []const u8,
    rules: types.PermissionRuleSet,
    grants: []const PermissionGrant,
    view: ?*const mcp_access.View,
    parent_mode: ?PermissionMode,
    own_mode: ?PermissionMode,
    child_id: []const u8,
    fn resolve(raw: ?*anyopaque, alloc: Allocator, _: []const u8) subagent_authority.HostResolveError!subagent_authority.HostAuthority {
        const self: *HostCtx = @ptrCast(@alignCast(raw.?));
        return subagent_authority.HostAuthority.captureWithPermissionStateAndMcpView(alloc, self.tools, self.integrations, self.rules, self.grants, .{}, self.view) catch return error.OutOfMemory;
    }
    fn parentMode(raw: ?*anyopaque, _: Allocator, _: []const u8) ?PermissionMode {
        const self: *HostCtx = @ptrCast(@alignCast(raw.?));
        return self.parent_mode;
    }
    fn ownMode(raw: ?*anyopaque, child_id: []const u8) ?PermissionMode {
        const self: *HostCtx = @ptrCast(@alignCast(raw.?));
        return if (std.mem.eql(u8, child_id, self.child_id)) self.own_mode else null;
    }
};

// Proves unchanged decisions across the matrix; it also passes on code that
// keeps the live-authority copies until the turn ends.
test "permission decision matrix: built-in tools, modes, rules, grants, MCP, profiles, nesting" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "ws", "outside", "fxhome/.fx/agents/tools_read", "fxhome/.fx/agents/mcp_files", "fxhome/.fx/agents/mode_full" }) |dir| {
        try tmp.dir.createDirPath(io_mod.getIo(), dir);
    }
    const files = [_]struct { p: []const u8, d: []const u8 }{
        .{ .p = "ws/in.txt", .d = "hello\n" },
        .{ .p = "ws/edit.txt", .d = "old\n" },
        .{ .p = "outside/read.txt", .d = "outside\n" },
        .{ .p = "outside/edit.txt", .d = "old\n" },
        .{ .p = "fxhome/.fx/agents/tools_read/profile.json", .d = "{\"description\":\"Tools subset\",\"tools\":[\"read_file\"]}" },
        .{ .p = "fxhome/.fx/agents/mcp_files/profile.json", .d = "{\"description\":\"MCP subset\",\"mcp_servers\":[\"files\"]}" },
        .{ .p = "fxhome/.fx/agents/mode_full/profile.json", .d = "{\"description\":\"Mode override\",\"permission_mode\":\"full-access\"}" },
    };
    for (files) |f| try tmp.dir.writeFile(std.testing.io, .{ .sub_path = f.p, .data = f.d });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "ws");
    defer alloc.free(workspace);
    const outside = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "outside");
    defer alloc.free(outside);
    const fx_home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "fxhome");
    defer alloc.free(fx_home);
    var env_arena = std.heap.ArenaAllocator.init(alloc);
    defer env_arena.deinit();
    var shell_buf: [4096]u8 = undefined;
    const configured = shell_resolver.configuredLoginShellInto(&shell_buf);
    const env = try shell_resolver.environment(env_arena.allocator(), configured, null);
    const shell_path = switch (env) {
        .user => |path| path,
        .clean => |path| path,
        else => return error.TestUnexpectedResult,
    };
    const shell_identity = try alloc.print("@fx-terminal-env:user:{d}:{s}::echo hi", .{ shell_path.len, shell_path });
    defer alloc.free(shell_identity);
    shell_snapshot.processOwner().checkStartupFiles();
    const epoch = shell_snapshot.processOwner().approvalEpoch();
    var parsed_schema = try std.json.parseFromSlice(std.json.Value, alloc, "{\"type\":\"object\",\"properties\":{}}", .{});
    defer parsed_schema.deinit();
    var harness = Harness{ .workspace = workspace, .outside = outside, .fx_home = fx_home, .shell_identity = shell_identity, .epoch = epoch, .schema = parsed_schema };
    const a_kinds = [_]Kind{ .a_read_in, .a_read_out, .a_glob_in, .a_grep_out, .a_write_in, .a_write_out, .a_edit_in, .a_edit_out, .a_shell_run_in, .a_shell_run_out, .a_shell_interact, .a_shell_stop, .a_subagent };
    const modes = [_]PermissionMode{ .ask, .auto, .yolo };
    const rule_states = [_]RuleState{ .none, .allow, .ask, .deny, .deny_then_allow };
    const grant_states = [_]GrantState{ .none, .exact, .wrong_epoch };
    for (modes) |mode| for (rule_states) |rule_state| for (grant_states) |grant_state| {
        try runLabeled(&harness, alloc, "A-{s}-{s}-{s}", .{ @tagName(mode), @tagName(rule_state), @tagName(grant_state) }, .{ .block = .a, .mode = mode, .parent_mode = mode, .rule_state = rule_state, .grant_state = grant_state, .kinds = &a_kinds });
    };
    const b_kinds = [_]Kind{ .b_direct, .b_open, .b_run, .b_bridge };
    const b_rule_states = [_]BRuleState{ .none, .allow_perm, .deny_perm, .allow_alias, .deny_alias, .deny_all };
    for (modes) |mode| {
        for (b_rule_states) |rule_state| for ([_]bool{ true, false }) |loaded| {
            try runLabeled(&harness, alloc, "B-{s}-{s}-{s}", .{ @tagName(mode), @tagName(rule_state), if (loaded) "loaded" else "unloaded" }, .{ .block = .b, .mode = mode, .parent_mode = mode, .rule_state_b = rule_state, .mcp_loaded = loaded, .kinds = &b_kinds });
        };
        for ([_]McpGrant{ .exact, .wrong }) |grant| for ([_]bool{ true, false }) |loaded| {
            try runLabeled(&harness, alloc, "B-{s}-grant-{s}-{s}", .{ @tagName(mode), @tagName(grant), if (loaded) "loaded" else "unloaded" }, .{ .block = .b, .mode = mode, .parent_mode = mode, .mcp_grant = grant, .mcp_loaded = loaded, .kinds = &b_kinds });
        };
    }
    const c_kinds = [_]Kind{ .c_read, .c_write, .c_subagent, .c_mcp_files, .c_mcp_slack };
    const child_modes = [_]?PermissionMode{ null, .ask, .yolo };
    const profile_shapes = [_]ProfileShape{ .none, .tools_read, .mcp_files, .mode_full };
    for (modes) |parent_mode| for (child_modes) |child_mode| for (profile_shapes) |shape| for ([_]bool{ true, false }) |nested| {
        try runLabeled(&harness, alloc, "C-{s}-{s}-{s}-{s}", .{ @tagName(parent_mode), if (child_mode) |own| @tagName(own) else "inherit", @tagName(shape), if (nested) "L1" else "L2" }, .{ .block = .c, .mode = parent_mode, .parent_mode = parent_mode, .child_mode = child_mode, .profile_shape = shape, .children_nest = nested, .kinds = &c_kinds });
    };
    const RSpec = struct { case: RCase, kinds: []const Kind };
    const r_specs = [_]RSpec{
        .{ .case = .tool_name, .kinds = &.{ .a_read_in, .a_read_out, .a_glob_in } },
        .{ .case = .permission_name, .kinds = &.{ .a_read_in, .a_grep_out } },
        .{ .case = .path_pattern, .kinds = &.{ .a_read_in, .a_read_out } },
        .{ .case = .shell_pattern, .kinds = &.{ .a_shell_run_in, .a_shell_run_out, .r_shell_run_touch } },
        .{ .case = .bash_only, .kinds = &.{ .a_shell_run_in, .a_shell_interact } },
        .{ .case = .terminal_only, .kinds = &.{ .a_shell_run_in, .a_shell_interact } },
        .{ .case = .write_tool_name, .kinds = &.{ .a_write_in, .a_edit_in } },
    };
    for (r_specs) |spec| try runLabeled(&harness, alloc, "R-{s}", .{@tagName(spec.case)}, .{ .block = .r, .r_case = spec.case, .kinds = spec.kinds });
    std.debug.print("matrix: {d} configurations, {d} decisions\n", .{ harness.total_configs, harness.total_decisions });
}
