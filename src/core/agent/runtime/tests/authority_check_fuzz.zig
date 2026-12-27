//! Fuzz target for the live-authority permission check: bounded tool-call
//! sequences through the real loop and resolver, with child, MCP, permission,
//! wait, cancel, parallel, error, and allocation-failure operations. Each
//! decision is checked against the independent model here; memory must stay
//! bounded and flat per step; freed memory is poisoned (0x55) so a late read
//! through an old pointer fails at once.
const std = @import("std");
const support = @import("support.zig");
const runtime_deps = @import("../deps.zig");
const authority = @import("../../../subagent/authority.zig");
const child_state = @import("../../../subagent/child_state.zig");
const execution = @import("../../../subagent/execution.zig");
const mcp_access = @import("../../../mcp/access_policy.zig");
const command_admission = @import("../../../permissions/command_admission.zig");
const types = @import("../../../shared/types.zig");
const testing_allocator = @import("../../../shared/testing_allocator.zig");
const permission_auto_classifier = @import("../../../permissions/auto_classifier.zig");
const runtime_tool_contracts = @import("../tool_contracts.zig");
const builtin_tools = @import("../../../../builtins/tools.zig");
const tool_dispatch = @import("../../../tooling/tool_dispatch.zig");
const agent_stream_provider = @import("../../../agent/stream_provider.zig");
const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;
const PermissionMode = types.PermissionMode;
const PermissionAction = types.PermissionAction;
const max_input_bytes = 64;
const max_ops = 8;
const max_pre_mutations = 16;
const max_steps = 8;
const max_calls_per_step = 4;
const max_children = 4;
const max_rules = 4;
const max_grants = 2;
const max_mcp = 4;
const max_alloc_records = 4096;
const max_decision_log = 64;
const per_step_limit_bytes = 4096;
const target_child = "worker-child";
const workspace_root = "/tmp/workspace";
const permission_target = "/tmp/workspace/file.txt";
const host_tools = blk: {
    @setEvalBranchQuota(100_000);
    var names: [128][]const u8 = undefined;
    names[0] = "read_file";
    names[1] = "subagent";
    names[2] = "glob_files";
    names[3] = "grep_files";
    names[4] = "web_fetch";
    names[5] = "toolbox";
    names[6] = "write_file";
    names[7] = "ask_user_question";
    for (8..names.len) |index| names[index] = std.fmt.comptimePrint("fixture_tool_{d}", .{index});
    break :blk names;
};
const host_mcp = [_]McpSpec{
    .{ .alias = "mcp_srv_alpha", .permission = "mcp__srv__alpha", .identity = "3:srvalpha" }, .{ .alias = "mcp_srv_beta", .permission = "mcp__srv__beta", .identity = "3:srvbeta" },
    .{ .alias = "mcp_srv_gamma", .permission = "mcp__srv__gamma", .identity = "3:srvgamma" }, .{ .alias = "mcp_srv_delta", .permission = "mcp__srv__delta", .identity = "3:srvdelta" },
};
const McpSpec = struct { alias: []const u8, permission: []const u8, identity: []const u8 };
const RuleSpec = struct { permission: []const u8, action: PermissionAction };
const GrantSpec = struct { tool_name: []const u8, target_path: []const u8 };
const Decision = enum { allow, ask, deny, unavailable };
const OpKind = enum(u4) { read_file = 0, subagent = 1, mcp = 2, spawn = 3, close = 4, mcp_list_change = 5, permission_setting = 6, held_wait = 7, cancel = 8, parallel_group = 9, fall_to_serial = 10, host_error = 11, failed_allocation = 12, noop = 15 };
const Mutation = union(enum) {
    spawn: struct { persistent: bool, mode: PermissionMode },
    close: struct { target: bool },
    toggle_mcp: u3,
    set_mode: PermissionMode,
    push_rule: struct { permission: []const u8, action: PermissionAction },
    pop_rule,
    add_grant: struct { tool_name: []const u8, target_path: []const u8 },
    remove_grant,
    nest: bool,
    read: bool,
};

const CancelKind = enum { resolve, wait };
const Step = struct {
    kind: OpKind,
    calls: [max_calls_per_step]ToolCall = undefined,
    call_count: usize = 0,
    pre_mutations: [max_pre_mutations]Mutation = undefined,
    pre_mutation_count: usize = 0,
    wait_mutation: ?Mutation = null,
    cancel_kind: ?CancelKind = null,
    host_fail: bool = false,
    oom_index: ?usize = null,
    terminates: bool = false,
};
const AllocRecord = struct { ptr: [*]u8, len: usize, step: usize, freed_by_allocator: bool = false };
const DecisionLog = struct { call_id: []const u8, decision: Decision };
const Meter = struct {
    fixture: *Fixture,
    child: Allocator,
    step: usize,
    fn allocator(self: *Meter) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn record(self: *Meter, ptr: [*]u8, len: usize) void {
        if (self.fixture.record_count == max_alloc_records) return;
        self.fixture.records[self.fixture.record_count] = .{ .ptr = ptr, .len = len, .step = self.step };
        self.fixture.record_count += 1;
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Meter = @ptrCast(@alignCast(ctx));
        const memory = self.child.rawAlloc(len, alignment, ra) orelse return null;
        self.record(memory, len);
        return memory;
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *Meter = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(memory, alignment, new_len, ra)) return false;
        if (new_len > memory.len) self.record(memory.ptr + memory.len, new_len - memory.len);
        return true;
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *Meter = @ptrCast(@alignCast(ctx));
        const moved = self.child.rawRemap(memory, alignment, new_len, ra) orelse return null;
        self.record(moved, new_len);
        return moved;
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Meter = @ptrCast(@alignCast(ctx));
        for (self.fixture.records[0..self.fixture.record_count]) |*entry| if (entry.ptr == memory.ptr and entry.len == memory.len and entry.step == self.step) {
            entry.freed_by_allocator = true;
        };
        self.child.rawFree(memory, alignment, ra);
    }
};
const Fixture = struct {
    alloc: Allocator,
    schema_arena: std.heap.ArenaAllocator = undefined,
    parent: child_state.TestParent = undefined,
    resolver: authority.Resolver = undefined,
    mode: PermissionMode = .auto,
    read_present: bool = true,
    rules: [max_rules]RuleSpec = undefined,
    rule_count: usize = 0,
    grants: [max_grants]GrantSpec = .{ .{ .tool_name = "fixture_grant_a", .target_path = "x" }, .{ .tool_name = "fixture_grant_b", .target_path = "x" } },
    grant_count: usize = 2,
    mcp_present: [max_mcp]bool = .{ true, true, false, false },
    view_generation: u64 = 1,
    host_fail_next: bool = false,
    cancel_flag: std.atomic.Value(bool) = .init(false),
    oom_step: ?usize = null,
    oom_index: usize = 0,
    oom_fired: bool = false,
    expect_oom: bool = false,
    expect_error: bool = false,
    children: [max_children]ChildSlot = undefined,
    child_count: usize = 0,
    steps: [max_steps]Step = undefined,
    step_count: usize = 0,
    completions: [max_steps + 1]support.FakeCompletion = undefined,
    current_step: usize = 0,
    request_index: usize = 0,
    audited_through: usize = 0,
    records: [max_alloc_records]AllocRecord = undefined,
    record_count: usize = 0,
    decisions: [max_decision_log]DecisionLog = undefined,
    decision_count: usize = 0,
    decision_ids: [max_decision_log][32]u8 = undefined,
    wait_mutation_armed: bool = false,
    pending_wait_mutation: Mutation = undefined,
    cancel_wait_armed: bool = false,
    cancel_resolve_armed: bool = false,
    fall_flip: bool = false,
    id_storage: [max_steps * max_calls_per_step][16]u8 = undefined,
    id_count: usize = 0,
    dynamic_tools: [max_mcp]agent_stream_provider.DynamicFunctionTool = undefined,
    input: []const u8 = &.{},
    input_hex: [max_input_bytes * 3]u8 = undefined,
    planted_wrong_decision: bool = false,
    mcp_cursor: usize = 0,
    const ChildSlot = struct { id: []const u8, work_id: []const u8, active: bool = true };
    fn pushRule(self: *Fixture, permission: []const u8, action: PermissionAction) void {
        if (self.rule_count == max_rules) {
            var index: usize = 1;
            while (index + 1 < self.rule_count) : (index += 1) self.rules[index] = self.rules[index + 1];
            self.rule_count -= 1;
        }
        self.rules[self.rule_count] = .{ .permission = permission, .action = action };
        self.rule_count += 1;
    }
    fn init(self: *Fixture, alloc: Allocator) !void {
        self.* = .{ .alloc = alloc };
        self.schema_arena = .init(alloc);
        errdefer self.schema_arena.deinit();
        self.pushRule("*", .deny);
        const schema = try std.json.parseFromSliceLeaky(std.json.Value, self.schema_arena.allocator(), "{\"type\":\"object\"}", .{});
        for (host_mcp, 0..) |spec, index| self.dynamic_tools[index] = .{ .name = spec.alias, .description = "Echo", .input_schema = schema };
        try self.parent.init(alloc);
        errdefer self.parent.deinit();
        self.resolver = .{ .children = &self.parent.children, .root_id = self.parent.parent.id(), .host = .{ .context = self, .resolve_fn = hostResolve }, .children_nest = true };
        self.addChildSlot(target_child, "work-worker");
        self.addChildSlot("sibling-1", "work-s1");
        self.addChildSlot("sibling-2", "work-s2");
        var registry = try child_state.Registry.init(alloc, self.parent.parent.id());
        defer registry.deinit(alloc);
        try registry.appendPersistent(alloc, target_child, "worker", "", self.work("work-worker", .auto));
        try registry.appendOneOff(alloc, "sibling-1", self.work("work-s1", .auto));
        try registry.appendOneOff(alloc, "sibling-2", self.work("work-s2", .ask));
        try self.parent.stateStore().save(alloc, registry);
    }
    fn deinit(self: *Fixture) void {
        self.parent.deinit();
        self.schema_arena.deinit();
    }
    fn work(_: *Fixture, id: []const u8, mode: PermissionMode) child_state.ActiveWork {
        return .{ .id = @constCast(id), .message = @constCast("task"), .permission_mode = mode, .created_at_ms = 1 };
    }
    fn addChildSlot(self: *Fixture, id: []const u8, work_id: []const u8) void {
        self.children[self.child_count] = .{ .id = id, .work_id = work_id };
        self.child_count += 1;
    }
    fn hostResolve(raw: ?*anyopaque, alloc: Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
        const self: *Fixture = @ptrCast(@alignCast(raw.?));
        if (self.host_fail_next) return error.HostAuthorityUnavailable;
        var integrations: [max_mcp][]const u8 = undefined;
        var tool_entries: [max_mcp]mcp_access.ToolIdentity = undefined;
        var count: usize = 0;
        for (host_mcp, 0..) |spec, index| if (self.mcp_present[index]) {
            integrations[count] = spec.alias;
            tool_entries[count] = .{ .name = @constCast(spec.alias), .server_name = @constCast("srv"), .permission_name = @constCast(spec.permission), .identity = @constCast(spec.identity) };
            count += 1;
        };
        var server_entries = [_]mcp_access.ServerIdentity{.{ .name = @constCast("srv") }};
        const view = mcp_access.View{ .runtime_generation = self.view_generation, .owner_id = @constCast("root"), .parent_id = @constCast("root"), .servers = server_entries[0..], .tools = tool_entries[0..count] };
        var rule_entries: [max_rules]types.PermissionRule = undefined;
        for (self.rules[0..self.rule_count], 0..) |rule, index| rule_entries[index] = .{ .permission = @constCast(rule.permission), .pattern = @constCast("*"), .action = rule.action };
        var grant_entries: [max_grants]types.PermissionGrant = undefined;
        for (self.grants[0..self.grant_count], 0..) |grant, index| grant_entries[index] = .{ .tool_name = @constCast(grant.tool_name), .target_path = @constCast(grant.target_path), .shell_epoch = 0 };
        const tools_slice = if (self.read_present) host_tools[0..] else host_tools[1..];
        return authority.HostAuthority.captureWithPermissionStateAndMcpView(alloc, tools_slice, integrations[0..count], .{ .rules = rule_entries[0..self.rule_count] }, grant_entries[0..self.grant_count], .{}, &view) catch return error.OutOfMemory;
    }
    fn addDecision(self: *Fixture, call_id: []const u8, decided: Decision) void {
        if (self.decision_count == max_decision_log) return;
        const slot = &self.decision_ids[self.decision_count];
        const copied = @min(call_id.len, slot.len);
        @memcpy(slot[0..copied], call_id[0..copied]);
        self.decisions[self.decision_count] = .{ .call_id = slot[0..copied], .decision = decided };
        self.decision_count += 1;
    }
    fn isPoisoned(ptr: [*]const u8, len: usize) bool {
        if (len == 0) return false;
        for (0..@min(len, 32)) |index| if (@as(*const volatile u8, @ptrCast(ptr + index)).* != 0x55) return false;
        return true;
    }
    fn auditStep(self: *Fixture, step_index: usize) !void {
        if (step_index >= self.step_count or step_index < self.audited_through) return;
        self.audited_through = step_index + 1;
        var held_bytes: usize = 0;
        var held_count: usize = 0;
        for (self.records[0..self.record_count]) |e| {
            if (e.step != step_index or e.freed_by_allocator or isPoisoned(e.ptr, e.len)) continue;
            held_bytes += e.len;
            held_count += 1;
        }
        const flat_fail = held_bytes > per_step_limit_bytes;
        const held_fail = held_count != 0;
        if (!flat_fail and !held_fail) return;
        std.debug.print("authority fuzz: step {d} check2 flat_fail={} bytes={d} limit={d} check3 held_fail={} held={d} input=\"{s}\"\n", .{ step_index, flat_fail, held_bytes, per_step_limit_bytes, held_fail, held_count, self.input_hex[0 .. @min(self.input.len, max_input_bytes) * 3] });
        if (flat_fail and held_fail) return error.StepMemoryNotFlatAndAuthorityHeld;
        if (flat_fail) return error.StepMemoryNotFlat;
        return error.AuthorityHeldAfterStep;
    }
    fn observeModelRequest(self: *Fixture) !void {
        const request = self.request_index;
        self.request_index += 1;
        if (request > 0 and request - 1 < self.step_count) try self.auditStep(request - 1);
        if (request >= self.step_count) return;
        self.current_step = request;
        const step = &self.steps[request];
        self.wait_mutation_armed = false;
        self.cancel_wait_armed = false;
        self.cancel_resolve_armed = false;
        self.fall_flip = false;
        for (step.pre_mutations[0..step.pre_mutation_count]) |mutation| try self.applyMutation(mutation);
        if (step.wait_mutation) |mutation| {
            if (modelDecision(self, step.calls[0]) == .ask) {
                self.wait_mutation_armed = true;
                self.pending_wait_mutation = mutation;
            } else try self.applyMutation(mutation);
        }
        if (step.cancel_kind) |kind| {
            if (kind == .wait and modelDecision(self, step.calls[0]) == .ask) self.cancel_wait_armed = true else self.cancel_resolve_armed = true;
        }
        if (step.kind == .fall_to_serial) self.fall_flip = true;
        if (step.host_fail) self.host_fail_next = true;
        if (step.host_fail) self.expect_error = true;
        if (step.oom_index) |index| {
            self.oom_step = request;
            self.oom_index = index;
            self.oom_fired = false;
            self.expect_oom = true;
        }
    }
    fn applyMutation(self: *Fixture, mutation: Mutation) !void {
        switch (mutation) {
            .spawn => |spawn| {
                if (self.child_count >= max_children or self.child_count != 3) return;
                const id = "sibling-3";
                const work_id = "work-spawn-3";
                var registry = try self.parent.stateStore().load(self.alloc);
                defer registry.deinit(self.alloc);
                // check_alloc_literals: active.deinit below frees both fields
                var active = child_state.ActiveWork{ .id = try self.alloc.dupe(u8, work_id), .message = try self.alloc.dupe(u8, "task"), .permission_mode = spawn.mode, .created_at_ms = 1 };
                defer active.deinit(self.alloc);
                if (spawn.persistent) try registry.appendPersistent(self.alloc, id, "agent-3", "", active) else try registry.appendOneOff(self.alloc, id, active);
                try self.parent.stateStore().save(self.alloc, registry);
                self.children[self.child_count] = .{ .id = id, .work_id = work_id };
                self.child_count += 1;
            },
            .close => |close| {
                if (close.target) self.expect_error = true;
                if (close.target) return self.finishChild(target_child);
                for (self.children[1..self.child_count]) |slot| if (slot.active) return self.finishChild(slot.id);
            },
            .toggle_mcp => |index| {
                self.mcp_present[index] = !self.mcp_present[index];
                self.view_generation += 1;
            },
            .set_mode => |mode| {
                self.mode = mode;
                var registry = try self.parent.stateStore().load(self.alloc);
                defer registry.deinit(self.alloc);
                const child = registry.findById(target_child) orelse return;
                const active = if (child.active) |*value| value else return;
                active.permission_mode = mode;
                registry.generation += 1;
                try self.parent.stateStore().save(self.alloc, registry);
            },
            .push_rule => |rule| self.pushRule(rule.permission, rule.action),
            .pop_rule => {
                if (self.rule_count > 0) self.rule_count -= 1;
            },
            .add_grant => |grant| {
                if (self.grant_count == max_grants) return;
                for (self.grants[0..self.grant_count]) |existing| if (std.mem.eql(u8, existing.tool_name, grant.tool_name)) return;
                self.grants[self.grant_count] = .{ .tool_name = grant.tool_name, .target_path = grant.target_path };
                self.grant_count += 1;
            },
            .remove_grant => {
                if (self.grant_count > 0) self.grant_count -= 1;
            },
            .nest => |nested| {
                self.resolver.children_nest = nested;
            },
            .read => |present| self.read_present = present,
        }
    }
    fn finishChild(self: *Fixture, id: []const u8) !void {
        var registry = try self.parent.stateStore().load(self.alloc);
        defer registry.deinit(self.alloc);
        const child = registry.findById(id) orelse return;
        const active = child.active orelse return;
        var work_buf: [32]u8 = undefined;
        const work_id = try std.fmt.bufPrint(&work_buf, "{s}", .{active.id});
        try registry.finish(self.alloc, id, work_id, .completed, null);
        try self.parent.stateStore().save(self.alloc, registry);
        for (self.children[0..self.child_count]) |*slot| {
            if (std.mem.eql(u8, slot.id, id)) slot.active = false;
        }
    }
    fn targetActive(self: *const Fixture) bool {
        for (self.children[0..self.child_count]) |slot| if (std.mem.eql(u8, slot.id, target_child)) return slot.active;
        return false;
    }
};
fn modelDecision(f: *const Fixture, call: ToolCall) Decision {
    const name = call.name;
    if (isMcpName(name)) {
        const index = mcpIndex(name) orelse return .unavailable;
        const spec = host_mcp[index];
        if (!f.mcp_present[index]) return .unavailable;
        if (f.mode != .yolo and mcpRulesHideModel(f, spec)) return .unavailable;
        if (f.mode == .yolo) return .allow;
        const decided = mcpRuleDecisionModel(f, spec);
        return switch (decided) {
            .allow => .allow,
            .deny => .deny,
            .ask, .none => if (mcpGrantModel(f, spec)) .allow else .ask,
        };
    }
    if (std.mem.eql(u8, name, "subagent") and !f.resolver.children_nest) return .unavailable;
    if (std.mem.eql(u8, name, "read_file") and !f.read_present) return .unavailable;
    if (!containsText(&host_tools, name)) return .unavailable;
    if (f.mode == .yolo) return .allow;
    const permission = if (std.mem.eql(u8, name, "read_file")) "read" else name;
    const rule = ruleDecisionModel(f, permission, name);
    return switch (rule) {
        .allow => .allow,
        .deny => .deny,
        .ask, .none => if (grantDecisionModel(f, permission, name, permission_target)) .allow else .ask,
    };
}
fn containsText(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |entry| if (std.mem.eql(u8, entry, needle)) return true;
    return false;
}
fn isMcpName(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "mcp_");
}
fn mcpIndex(alias: []const u8) ?usize {
    for (host_mcp, 0..) |spec, index| if (std.mem.eql(u8, spec.alias, alias)) return index;
    return null;
}
fn modelMatch(pattern: []const u8, text: []const u8) bool {
    return std.mem.eql(u8, pattern, "*") or std.mem.eql(u8, pattern, text);
}
fn ruleDecisionModel(f: *const Fixture, permission: []const u8, tool_name: []const u8) types.RuleDecision {
    var decided: types.RuleDecision = .none;
    for (f.rules[0..f.rule_count]) |rule| {
        if (!modelMatch(rule.permission, permission) and !modelMatch(rule.permission, tool_name)) continue;
        decided = switch (rule.action) {
            .allow => .allow,
            .ask => .ask,
            .deny => .deny,
        };
    }
    return decided;
}
fn mcpRulesHideModel(f: *const Fixture, spec: McpSpec) bool {
    var last_is_deny = false;
    for (f.rules[0..f.rule_count]) |rule| {
        if (!modelMatch(rule.permission, spec.alias) and !modelMatch(rule.permission, spec.permission)) continue;
        last_is_deny = rule.action == .deny;
    }
    return last_is_deny;
}
fn mcpRuleDecisionModel(f: *const Fixture, spec: McpSpec) types.RuleDecision {
    var decided: types.RuleDecision = .none;
    for (f.rules[0..f.rule_count]) |rule| {
        const on_alias = modelMatch(rule.permission, spec.alias);
        const on_permission = modelMatch(rule.permission, spec.permission);
        if (!on_alias and !on_permission) continue;
        const exact = std.mem.findAny(u8, rule.permission, "*?") == null;
        decided = switch (rule.action) {
            .deny => .deny,
            .ask => .ask,
            .allow => if (on_alias and (exact or on_permission)) .allow else .ask,
        };
    }
    return decided;
}
fn mcpGrantModel(f: *const Fixture, spec: McpSpec) bool {
    const listed = f.mcp_present[mcpIndex(spec.alias) orelse return false];
    const grant_name = if (listed) spec.permission else spec.alias;
    const grant_target = if (listed) spec.identity else spec.alias;
    for (f.grants[0..f.grant_count]) |grant| {
        if (std.mem.eql(u8, grant.tool_name, grant_name) and std.mem.eql(u8, grant.target_path, grant_target)) return true;
    }
    return false;
}
fn grantDecisionModel(f: *const Fixture, permission: []const u8, tool_name: []const u8, target: []const u8) bool {
    for (f.grants[0..f.grant_count]) |grant| {
        if (!modelMatch(grant.tool_name, permission) and !modelMatch(grant.tool_name, tool_name)) continue;
        if (!modelMatch(grant.target_path, target)) continue;
        return true;
    }
    return false;
}
fn toDecision(value: runtime_deps.LiveToolAuthorityDecision) Decision {
    return @fromBackingInt(@intCast(@backingInt(value)));
}
fn fromDecision(value: Decision) runtime_deps.LiveToolAuthorityDecision {
    return @fromBackingInt(@intCast(@backingInt(value)));
}
fn flipDecision(value: Decision) Decision {
    return if (value == .allow) .deny else .allow;
}
fn printInput(f: *const Fixture) void {
    std.debug.print("authority fuzz input ({d} bytes): \"{s}\"\n", .{ f.input.len, f.input_hex[0 .. @min(f.input.len, max_input_bytes) * 3] });
}
var active_fixture: ?*Fixture = null;
fn gatewayObserveRequest(_: agent_stream_provider.ModelRequest) anyerror!void {
    const f = active_fixture orelse return;
    try f.observeModelRequest();
}
fn findCallIndex(step: *const Step, call_id: []const u8) ?usize {
    for (step.calls[0..step.call_count], 0..) |call, index| {
        if (std.mem.eql(u8, call.id, call_id)) return index;
    }
    return null;
}
fn providerResolve(raw: *anyopaque, alloc: Allocator, call: ToolCall, workspace: []const u8, target: []const u8, target_kind: tool_dispatch.PermissionTargetKind) anyerror!runtime_deps.ResolvedLiveToolAuthority {
    const self: *Fixture = @ptrCast(@alignCast(raw));
    const step = &self.steps[self.current_step];
    if (self.fall_flip and step.kind == .fall_to_serial and (findCallIndex(step, call.id) orelse 1) == 0) {
        self.fall_flip = false;
        try self.applyMutation(.{ .set_mode = .ask });
    }
    if (self.cancel_resolve_armed) {
        self.cancel_resolve_armed = false;
        self.cancel_flag.store(true, .seq_cst);
        return error.Cancelled;
    }
    var meter = Meter{ .fixture = self, .child = alloc, .step = self.current_step };
    var effective = meter.allocator();
    var one_shot: testing_allocator.OneShotFailure = undefined;
    const armed_oom = self.oom_step == self.current_step and !self.oom_fired;
    if (armed_oom) {
        self.oom_fired = true;
        self.oom_step = null;
        one_shot = .{ .child = effective, .fail_index = self.oom_index };
        effective = one_shot.allocator();
    }
    var resolved = execution.resolveLiveToolActionFor(&self.resolver, target_child, null, effective, call, workspace, target, target_kind) catch |err| return err;
    if (armed_oom and one_shot.induced) return error.SwallowedOutOfMemoryError;
    var actual = toDecision(resolved.decision);
    if (self.planted_wrong_decision) {
        actual = flipDecision(actual);
        resolved.decision = fromDecision(actual);
    }
    const expected = modelDecision(self, call);
    self.addDecision(call.id, actual);
    if (actual != expected) {
        printInput(self);
        std.debug.print("authority fuzz: decision mismatch call={s} name={s} model={s} actual={s} mode={s}\n", .{ call.id, call.name, @tagName(expected), @tagName(actual), @tagName(self.mode) });
        return error.DecisionMismatch;
    }
    return resolved;
}
fn providerMode(raw: *anyopaque, alloc: Allocator) anyerror!PermissionMode {
    const self: *Fixture = @ptrCast(@alignCast(raw));
    var meter = Meter{ .fixture = self, .child = alloc, .step = self.current_step };
    const mode = try execution.livePermissionModeFor(&self.resolver, target_child, null, meter.allocator());
    const expected: PermissionMode = if (self.targetActive()) self.mode else .ask;
    if (mode != expected) {
        printInput(self);
        std.debug.print("authority fuzz: mode mismatch model={s} actual={s}\n", .{ @tagName(expected), @tagName(mode) });
        return error.ModeMismatch;
    }
    return mode;
}
fn permissionRequest(raw: *anyopaque, _: Allocator, call: ToolCall, _: permission_auto_classifier.ReviewTurnContext, _: PermissionMode, _: []const types.PermissionGrant, _: ?runtime_tool_contracts.LiveToolAuthority, revalidation: ?runtime_tool_contracts.LivePermissionRevalidation, _: []const []const u8) anyerror!command_admission.PermissionOutcome {
    const self: *Fixture = @ptrCast(@alignCast(raw));
    if (self.cancel_wait_armed and revalidation == null) {
        self.cancel_wait_armed = false;
        self.cancel_flag.store(true, .seq_cst);
        return error.Cancelled;
    }
    if (self.wait_mutation_armed and revalidation == null) {
        self.wait_mutation_armed = false;
        try self.applyMutation(self.pending_wait_mutation);
    }
    const expected = modelDecision(self, call);
    if (expected == .deny or expected == .unavailable) return .{ .decision = .policy_denied };
    return .{ .decision = .once, .execution_authority = .ordinary };
}
const read_args = [_][]const u8{ "{\"path\":\"a\"}", "{\"path\":\"b\"}", "{\"path\":\"c\"}", "{\"path\":\"d\"}" };
const subagent_args = "{\"request\":{\"action\":\"message\",\"agent\":\"worker\",\"message\":\"m\"}}";
fn makeCall(f: *Fixture, name: []const u8, args: []const u8) ToolCall {
    const slot = &f.id_storage[f.id_count];
    const id = std.fmt.bufPrint(slot, "c{d}", .{f.id_count}) catch "c";
    f.id_count += 1;
    return .{ .id = id, .name = name, .arguments_json = args };
}
fn mutationFromBits(bits: u4) Mutation {
    const variant: u3 = @truncate(bits & 7);
    const high: u1 = @truncate((bits >> 3) & 1);
    return switch (variant) {
        0 => .{ .set_mode = .ask },
        1 => .{ .set_mode = .auto },
        2 => .{ .set_mode = .yolo },
        3 => .{ .push_rule = .{ .permission = "read", .action = if (high == 1) .allow else .deny } },
        4 => if (high == 1)
            .{ .add_grant = .{ .tool_name = "subagent", .target_path = permission_target } }
        else
            .{ .push_rule = .{ .permission = "read", .action = .ask } },
        5 => if (high == 1)
            .{ .add_grant = .{ .tool_name = "mcp__srv__alpha", .target_path = "3:srvalpha" } }
        else
            .{ .push_rule = .{ .permission = "mcp__srv__alpha", .action = .deny } },
        6 => if (high == 1) .remove_grant else .pop_rule,
        7 => .{ .add_grant = .{
            .tool_name = if (high == 1) "subagent" else "read",
            .target_path = permission_target,
        } },
    };
}
const Builder = struct {
    f: *Fixture,
    pending: [max_ops]Mutation = undefined,
    pending_count: usize = 0,
    stopped: bool = false,
    fn addPending(self: *Builder, mutation: Mutation) void {
        if (self.pending_count == max_ops) return;
        self.pending[self.pending_count] = mutation;
        self.pending_count += 1;
    }
    fn emit(self: *Builder, step_in: Step, extra: []const Mutation) void {
        if (self.stopped or self.f.step_count == max_steps) return;
        var step = step_in;
        var own = step.pre_mutation_count;
        while (own > 0) {
            own -= 1;
            step.pre_mutations[own + self.pending_count] = step.pre_mutations[own];
        }
        for (self.pending[0..self.pending_count], 0..) |mutation, index| step.pre_mutations[index] = mutation;
        step.pre_mutation_count += self.pending_count;
        self.pending_count = 0;
        for (extra, step.pre_mutation_count..) |mutation, index| step.pre_mutations[index] = mutation;
        step.pre_mutation_count += extra.len;
        self.f.steps[self.f.step_count] = step;
        self.f.step_count += 1;
        if (step.terminates) self.stopped = true;
    }
};
fn oneCall(f: *Fixture, kind: OpKind, name: []const u8, args: []const u8) Step {
    var step: Step = .{ .kind = kind };
    step.calls[0] = makeCall(f, name, args);
    step.call_count = 1;
    return step;
}
fn readStep(f: *Fixture, kind: OpKind) Step {
    return oneCall(f, kind, "read_file", read_args[0]);
}
fn addPre(step: *Step, mutation: Mutation) void {
    step.pre_mutations[step.pre_mutation_count] = mutation;
    step.pre_mutation_count += 1;
}
fn waitPrep(step: *Step, permission: []const u8) void {
    addPre(step, .{ .set_mode = .auto });
    addPre(step, .{ .push_rule = .{ .permission = permission, .action = .ask } });
}
fn applyCallFlavor(step: *Step, bits: u4, permission: []const u8, is_mcp: bool, is_subagent: bool) void {
    const b: usize = bits;
    if (b <= 2) return;
    if (b <= 6) {
        waitPrep(step, permission);
        step.wait_mutation = switch (b) {
            3 => .{ .push_rule = .{ .permission = permission, .action = .deny } },
            4 => .remove_grant,
            5 => .{ .close = .{ .target = false } },
            6 => .{ .close = .{ .target = true } },
            else => unreachable,
        };
        return;
    }
    if (b <= 8) {
        const wait = b == 7;
        if (wait) waitPrep(step, permission);
        step.cancel_kind = if (wait) .wait else .resolve;
        step.terminates = true;
        return;
    }
    if (b <= 10) {
        addPre(step, .{ .set_mode = .auto });
        addPre(step, .{ .push_rule = .{ .permission = permission, .action = .deny } });
        return;
    }
    if (is_mcp) {
        addPre(step, .{ .set_mode = .auto });
        addPre(step, .{ .push_rule = .{ .permission = permission, .action = .deny } });
    } else if (is_subagent) {
        addPre(step, .{ .nest = false });
    } else {
        addPre(step, .{ .read = false });
    }
}
fn manyReads(f: *Fixture, kind: OpKind, count: usize) Step {
    var step: Step = .{ .kind = kind };
    for (0..count) |index| step.calls[index] = makeCall(f, "read_file", read_args[index]);
    step.call_count = count;
    return step;
}
fn buildScript(f: *Fixture, input: []const u8) !void {
    var builder = Builder{ .f = f };
    const op_count = @min(input.len, max_ops);
    for (0..op_count) |op_index| {
        if (builder.stopped) break;
        const byte = input[op_index];
        const nibble: u4 = @truncate(byte & 0x0f);
        const kind: OpKind = switch (nibble) {
            13 => .read_file,
            14 => .mcp,
            else => @fromBackingInt(@intCast(nibble)),
        };
        const bits: u4 = @truncate(byte >> 4);
        switch (kind) {
            .read_file, .subagent, .mcp => {
                const is_mcp = kind == .mcp;
                const is_subagent = kind == .subagent;
                var name: []const u8 = "read_file";
                var args: []const u8 = read_args[0];
                var permission: []const u8 = "read";
                if (is_mcp) {
                    const present_choice = @as(usize, bits) >= 3 and @as(usize, bits) <= 8;
                    const alias_index = if (present_choice) f.mcp_cursor % 2 else 2 + (f.mcp_cursor % (max_mcp - 2));
                    f.mcp_cursor += 1;
                    const spec = host_mcp[alias_index];
                    name = spec.alias;
                    args = "{}";
                    permission = spec.permission;
                } else if (is_subagent) {
                    name = "subagent";
                    args = subagent_args;
                    permission = "subagent";
                }
                var step = oneCall(f, kind, name, args);
                applyCallFlavor(&step, bits, permission, is_mcp, is_subagent);
                builder.emit(step, &.{});
            },
            .spawn => builder.addPending(.{ .spawn = .{ .persistent = (bits & 1) == 1, .mode = switch ((bits >> 1) & 3) {
                0 => .ask,
                1 => .auto,
                else => .yolo,
            } } }),
            .close => builder.addPending(.{ .close = .{ .target = (bits & 1) == 1 } }),
            .mcp_list_change => builder.addPending(.{ .toggle_mcp = @truncate(bits & 3) }),
            .permission_setting => builder.addPending(mutationFromBits(bits)),
            .held_wait => {
                var step = readStep(f, kind);
                waitPrep(&step, "read");
                step.wait_mutation = mutationFromBits(bits);
                builder.emit(step, &.{});
            },
            .cancel => {
                var step = readStep(f, kind);
                const wait = (bits & 8) != 0;
                if (wait) waitPrep(&step, "read");
                step.cancel_kind = if (wait) .wait else .resolve;
                step.terminates = true;
                builder.emit(step, &.{});
            },
            .parallel_group => builder.emit(manyReads(f, kind, 2 + (@as(usize, bits) % 3)), &.{}),
            .fall_to_serial => {
                if ((bits & 3) != 0) {
                    var step = readStep(f, .read_file);
                    applyCallFlavor(&step, bits, "read", false, false);
                    builder.emit(step, &.{});
                } else {
                    const extra = [_]Mutation{ .{ .set_mode = .auto }, .{ .push_rule = .{ .permission = "read", .action = .allow } } };
                    builder.emit(manyReads(f, .fall_to_serial, 3), &extra);
                }
            },
            .host_error => {
                var step = readStep(f, kind);
                step.host_fail = true;
                step.terminates = true;
                builder.emit(step, &.{});
            },
            .failed_allocation => {
                var step = readStep(f, kind);
                step.oom_index = @as(usize, bits % 6);
                builder.emit(step, &.{});
            },
            .noop => {},
        }
    }
    if (f.step_count == 0 and op_count > 0) builder.emit(readStep(f, .read_file), &.{});
    for (0..f.step_count) |step_index| {
        f.completions[step_index] = .{ .tool_calls = f.steps[step_index].calls[0..f.steps[step_index].call_count] };
    }
    f.completions[f.step_count] = .{ .content = "done" };
}
fn failDenied(f: *Fixture, entry: DecisionLog) error{DeniedCallExecuted} {
    printInput(f);
    std.debug.print("authority fuzz: call {s} had decision {s} but still executed\n", .{ entry.call_id, @tagName(entry.decision) });
    return error.DeniedCallExecuted;
}
fn checkFinalDecisions(f: *Fixture, hooks: *support.FakeAgentRuntimeDeps) !void {
    for (f.decisions[0..f.decision_count], 0..) |entry, index| {
        var last = true;
        for (f.decisions[index + 1 .. f.decision_count]) |later| last = last and !std.mem.eql(u8, later.call_id, entry.call_id);
        if (!last or (entry.decision != .deny and entry.decision != .unavailable)) continue;
        for (hooks.executed_call_ids.items) |id| if (std.mem.eql(u8, id, entry.call_id)) return failDenied(f, entry);
    }
}
fn runLoop(f: *Fixture) !void {
    var hooks = support.FakeAgentRuntimeDeps.init(f.alloc);
    defer hooks.deinit();
    hooks.live_tool_authority = .{ .context = f, .resolve_fn = providerResolve, .permission_mode_fn = providerMode };
    hooks.permission_request_override = .{ .context = f, .request_fn = permissionRequest };
    hooks.permission_target = permission_target;
    var prompt_fixture = support.PromptFixture{ .workspace_root = workspace_root };
    var config = prompt_fixture.config();
    config.cancel_flag = &f.cancel_flag;
    config.agent_step_limit = 16;
    const advertised_names = [_][]const u8{ "read_file", "subagent" };
    config.advertised_tool_names = &advertised_names;
    const advertised_functions = [_]@TypeOf(builtin_tools.read_file.model_schema){ builtin_tools.read_file.model_schema, builtin_tools.subagent.model_schema };
    config.advertised_functions = &advertised_functions;
    config.initial_dynamic_tools = f.dynamic_tools[0..];
    const job = prompt_fixture.job();
    var gateway = support.FakeGateway.init(f.alloc, f.completions[0 .. f.step_count + 1]);
    defer gateway.deinit();
    gateway.observe_request = gatewayObserveRequest;
    active_fixture = f;
    defer active_fixture = null;
    if (support.runFakePrompt(&gateway, &hooks, config, job)) |_| {} else |err| {
        const expected_oom = f.expect_oom and err == error.OutOfMemory;
        const expected_error = f.expect_error and (err == error.HostAuthorityUnavailable or err == error.ChildNotAttached);
        if (!expected_oom and !expected_error) {
            printInput(f);
            return err;
        }
    }
    try checkFinalDecisions(f, &hooks);
}
fn runCaseWithAllocator(input: []const u8, planted_wrong: bool) !void {
    var f: Fixture = undefined;
    try f.init(std.testing.allocator);
    defer f.deinit();
    f.planted_wrong_decision = planted_wrong;
    f.input = input;
    for (input, 0..) |byte, index| {
        const hex = "0123456789abcdef";
        f.input_hex[index * 3] = hex[(byte >> 4) & 0xf];
        f.input_hex[index * 3 + 1] = hex[byte & 0xf];
        f.input_hex[index * 3 + 2] = ' ';
    }
    try buildScript(&f, input);
    if (f.step_count == 0) return;
    try runLoop(&f);
}
fn runCase(input: []const u8, planted_wrong: bool) !void {
    const saved = std.testing.allocator_instance;
    std.testing.allocator_instance = .init(std.heap.page_allocator, .{ .canary = 0x51f00d01, .check_write_after_free = true, .bucket_size_log2 = 18, .block_size_log2 = 13 });
    const outcome = runCaseWithAllocator(input, planted_wrong);
    const leaks = std.testing.allocator_instance.deinit();
    std.testing.allocator_instance = saved;
    if (leaks != 0) {
        std.debug.print("authority fuzz: {d} leaked allocation(s)\n", .{leaks});
        return error.LeakedAllocation;
    }
    return outcome;
}
/// A planted late read of authority that a step scope freed must see poison.
fn probeFreedAuthority() !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    const stale = try arena.allocator().dupe(u8, "read_file");
    arena.deinit();
    var same = true;
    for (0..9) |index| same = same and @as(*const volatile u8, @ptrCast(stale.ptr + index)).* == "read_file"[index];
    if (same) return error.LateReadPassedByLuck;
    const first = @as(*const volatile u8, @ptrCast(stale.ptr)).*;
    if (first != 0x55) return error.LateReadPassedByLuck;
    std.debug.print("authority fuzz: planted late read saw poison 0x{x:0>2}\n", .{first});
    return error.LateReadOfFreedAuthority;
}
fn fuzzAuthorityCheck(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [max_input_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    try runCase(buffer[0..len], false);
}
test "authority check sequences keep decisions, memory, and lifetimes on fuzzed operations" {
    try std.testing.fuzz({}, fuzzAuthorityCheck, .{ .corpus = &(@import("fuzz_seed").slices(.{ "", "\x00", "\x02", "\x20", "\x90\xa0\xa0", "\x50\x90\xa0", "\x60\x20\x00", "\x70\x80\x00" }) ++ @import("fuzz_corpus").authority_check_sequences.*) });
}
test "every saved input of the authority_check_sequences fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").authority_check_sequences, max_input_bytes);
}
test "a planted wrong decision is caught by the authority model" {
    try std.testing.expectError(error.DecisionMismatch, runCase("\x00", true));
}
test "a planted late read of freed authority sees poison instead of passing by luck" {
    try std.testing.expectError(error.LateReadOfFreedAuthority, probeFreedAuthority());
}
