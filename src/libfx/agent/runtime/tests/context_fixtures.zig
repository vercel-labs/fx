//! Fixtures that engine tests share with their twins on the host side
//! (`src/host/permissions/permission_targets_twins.zig`), which reach them
//! through `lib.agent_test_support.context_fixtures`: context providers,
//! request checks, and the vision approval run.

const std = @import("std");
const types = @import("shared").types;
const context_contract = @import("../../../workspace/workspace.zig").context_contract;

const io_mod = @import("shared").io;
const permissions = @import("../../../permissions/permissions.zig");
const tool_dispatch = @import("../../../tools/tools.zig").tool_dispatch;
const runtime_deps = @import("../deps.zig");
const test_support = @import("support.zig");

const ChatMessage = types.ChatMessage;
const PermissionGrant = types.PermissionGrant;
const ToolCall = types.ToolCall;
const FakeAgentRuntimeDeps = test_support.FakeAgentRuntimeDeps;
const FakeCompletion = test_support.FakeCompletion;
const FakeGateway = test_support.FakeGateway;
const PromptFixture = test_support.PromptFixture;
const runFakePrompt = test_support.runFakePrompt;
const toolCall = test_support.toolCall;

pub const ApplicableContextDelta = struct {
    pub const content = "SCOPED_CONTEXT_DELTA";
    pub const source = "/test/scoped/AGENTS.md";
    pub const endpoint = "/test/scoped";

    pub var expected_target: []const u8 = "";
    pub var cancel_flag: ?*std.atomic.Value(bool) = null;
    pub var select_calls: usize = 0;
    pub var saw_expected_input = false;

    pub fn reset(target: []const u8, maybe_cancel_flag: ?*std.atomic.Value(bool)) void {
        expected_target = target;
        cancel_flag = maybe_cancel_flag;
        select_calls = 0;
        saw_expected_input = false;
    }

    pub fn gather(
        _: std.mem.Allocator,
        _: context_contract.InitialContextInput,
    ) context_contract.ProviderError!context_contract.ProviderContext {
        if (cancel_flag) |flag| flag.store(true, .seq_cst);
        return .{};
    }

    pub fn select(
        alloc: std.mem.Allocator,
        input: context_contract.LaterContextInput,
    ) context_contract.ProviderError!context_contract.ProviderContext {
        select_calls += 1;
        saw_expected_input = input.targets.len == 1 and
            input.targets[0].kind == .file and
            std.mem.eql(u8, input.targets[0].path, expected_target) and
            input.delivered_sources.len == 0 and
            input.evaluated_endpoints.len == 0;
        if (cancel_flag) |flag| flag.store(true, .seq_cst);

        var selected: context_contract.ProviderContext = .{};
        errdefer selected.deinit(alloc);
        selected.content = try alloc.dupe(u8, content);
        selected.delivered_sources = try dupeStrings(alloc, &.{source});
        selected.evaluated_endpoints = try dupeStrings(alloc, &.{endpoint});
        return selected;
    }

    pub fn appendStatic(
        _: context_contract.StaticContextInput,
        _: std.mem.Allocator,
        _: *std.ArrayList(ChatMessage),
    ) context_contract.ProviderError!void {}

    pub fn appendTransient(
        _: context_contract.TransientContextInput,
        _: std.mem.Allocator,
        _: *std.ArrayList(ChatMessage),
    ) context_contract.ProviderError!void {}

    pub fn dupeStrings(
        alloc: std.mem.Allocator,
        strings: []const []const u8,
    ) std.mem.Allocator.Error![][]u8 {
        if (strings.len == 0) return &.{};
        const owned = try alloc.alloc([]u8, strings.len);
        var initialized: usize = 0;
        errdefer {
            for (owned[0..initialized]) |string| alloc.free(string);
            alloc.free(owned);
        }
        for (strings, 0..) |string, index| {
            owned[index] = try alloc.dupe(u8, string);
            initialized += 1;
        }
        return owned;
    }

    pub const registry = context_contract.Registry{ .default_provider = .{
        .id = "test.applicable_context_delta",
        .gather_project_context_fn = gather,
        .select_applicable_project_context_fn = select,
        .append_static_fn = appendStatic,
        .append_transient_fn = appendTransient,
    } };
};

pub const EmptyApplicableContext = struct {
    pub var select_calls: usize = 0;
    pub var last_target_count: usize = 0;

    pub fn reset() void {
        select_calls = 0;
        last_target_count = 0;
    }

    pub fn gather(
        _: std.mem.Allocator,
        _: context_contract.InitialContextInput,
    ) context_contract.ProviderError!context_contract.ProviderContext {
        return .{};
    }

    pub fn select(
        _: std.mem.Allocator,
        input: context_contract.LaterContextInput,
    ) context_contract.ProviderError!context_contract.ProviderContext {
        select_calls += 1;
        last_target_count = input.targets.len;
        return .{};
    }

    pub fn appendStatic(
        _: context_contract.StaticContextInput,
        _: std.mem.Allocator,
        _: *std.ArrayList(ChatMessage),
    ) context_contract.ProviderError!void {}

    pub fn appendTransient(
        _: context_contract.TransientContextInput,
        _: std.mem.Allocator,
        _: *std.ArrayList(ChatMessage),
    ) context_contract.ProviderError!void {}

    pub const registry = context_contract.Registry{ .default_provider = .{
        .id = "test.empty_applicable_context",
        .gather_project_context_fn = gather,
        .select_applicable_project_context_fn = select,
        .append_static_fn = appendStatic,
        .append_transient_fn = appendTransient,
    } };
};

pub const FreshnessApplicableContext = struct {
    pub const content = "NEW_SCOPED_CONTEXT";
    pub const source = "/test/new/AGENTS.md";
    pub const endpoint = "/test/new";

    pub var old_target: []const u8 = "";
    pub var new_target: []const u8 = "";
    pub var select_calls: usize = 0;
    pub var first_saw_old_target = false;
    pub var first_saw_new_target = false;
    pub var new_target_selects: usize = 0;

    pub fn reset(old: []const u8, new: []const u8) void {
        old_target = old;
        new_target = new;
        select_calls = 0;
        first_saw_old_target = false;
        first_saw_new_target = false;
        new_target_selects = 0;
    }

    pub fn gather(
        _: std.mem.Allocator,
        _: context_contract.InitialContextInput,
    ) context_contract.ProviderError!context_contract.ProviderContext {
        return .{};
    }

    pub fn select(
        alloc: std.mem.Allocator,
        input: context_contract.LaterContextInput,
    ) context_contract.ProviderError!context_contract.ProviderContext {
        select_calls += 1;
        var saw_new_target = false;
        for (input.targets) |target| {
            if (select_calls == 1 and std.mem.eql(u8, target.path, old_target)) {
                first_saw_old_target = true;
            }
            if (select_calls == 1 and std.mem.eql(u8, target.path, new_target)) {
                first_saw_new_target = true;
            }
            if (std.mem.eql(u8, target.path, new_target)) saw_new_target = true;
        }
        if (saw_new_target) new_target_selects += 1;
        // Answer by target, as the real registry does: the rules apply to the
        // new target until a note delivers them.
        const delivered = for (input.delivered_sources) |delivered_source| {
            if (std.mem.eql(u8, delivered_source, source)) break true;
        } else false;
        if (saw_new_target and !delivered) {
            var selected: context_contract.ProviderContext = .{};
            errdefer selected.deinit(alloc);
            selected.content = try alloc.dupe(u8, content);
            selected.delivered_sources = try ApplicableContextDelta.dupeStrings(alloc, &.{source});
            selected.evaluated_endpoints = try ApplicableContextDelta.dupeStrings(alloc, &.{endpoint});
            return selected;
        }
        return .{};
    }

    pub fn appendStatic(
        _: context_contract.StaticContextInput,
        _: std.mem.Allocator,
        _: *std.ArrayList(ChatMessage),
    ) context_contract.ProviderError!void {}

    pub fn appendTransient(
        _: context_contract.TransientContextInput,
        _: std.mem.Allocator,
        _: *std.ArrayList(ChatMessage),
    ) context_contract.ProviderError!void {}

    pub const registry = context_contract.Registry{ .default_provider = .{
        .id = "test.freshness_applicable_context",
        .gather_project_context_fn = gather,
        .select_applicable_project_context_fn = select,
        .append_static_fn = appendStatic,
        .append_transient_fn = appendTransient,
    } };
};

/// Scoped rules that apply to one target path until a note delivers them, as
/// a project instruction file behaves for the folder that holds the target.
pub const CreatedFileScopedContext = struct {
    pub const content = "CREATED_FILE_SCOPED_CONTEXT";
    pub const source = "/test/created/AGENTS.md";
    pub const endpoint = "/test/created";

    pub var scoped_target: []const u8 = "";
    pub var select_calls: usize = 0;

    pub fn reset(target: []const u8) void {
        scoped_target = target;
        select_calls = 0;
    }

    pub fn gather(
        _: std.mem.Allocator,
        _: context_contract.InitialContextInput,
    ) context_contract.ProviderError!context_contract.ProviderContext {
        return .{};
    }

    pub fn select(
        alloc: std.mem.Allocator,
        input: context_contract.LaterContextInput,
    ) context_contract.ProviderError!context_contract.ProviderContext {
        select_calls += 1;
        for (input.targets) |target| {
            if (!std.mem.eql(u8, target.path, scoped_target)) continue;
            for (input.delivered_sources) |delivered| {
                if (std.mem.eql(u8, delivered, source)) return .{};
            }
            var selected: context_contract.ProviderContext = .{};
            errdefer selected.deinit(alloc);
            selected.content = try alloc.dupe(u8, content);
            selected.delivered_sources = try ApplicableContextDelta.dupeStrings(alloc, &.{source});
            selected.evaluated_endpoints = try ApplicableContextDelta.dupeStrings(alloc, &.{endpoint});
            return selected;
        }
        return .{};
    }

    pub fn appendStatic(
        _: context_contract.StaticContextInput,
        _: std.mem.Allocator,
        _: *std.ArrayList(ChatMessage),
    ) context_contract.ProviderError!void {}

    pub fn appendTransient(
        _: context_contract.TransientContextInput,
        _: std.mem.Allocator,
        _: *std.ArrayList(ChatMessage),
    ) context_contract.ProviderError!void {}

    pub const registry = context_contract.Registry{ .default_provider = .{
        .id = "test.created_file_scoped_context",
        .gather_project_context_fn = gather,
        .select_applicable_project_context_fn = select,
        .append_static_fn = appendStatic,
        .append_transient_fn = appendTransient,
    } };
};

pub fn lifecycleCallId(event: types.ToolLifecycleEvent) ?[]const u8 {
    return switch (event) {
        .provisional => |value| value.id.call_id,
        .authoritative_started => |value| value.id.call_id,
        .progress => |value| value.id.call_id,
        .terminal => |value| value.id.call_id,
        .turn_finished => null,
    };
}

/// The leading system messages of a Gateway request body: the instructions.
pub fn leadingSystemContents(alloc: std.mem.Allocator, body: []const u8) !std.ArrayList([]const u8) {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, alloc, body, .{});
    var contents: std.ArrayList([]const u8) = .empty;
    for (parsed.object.get("prompt").?.array.items) |message| {
        if (!std.mem.eql(u8, message.object.get("role").?.string, "system")) break;
        try contents.append(alloc, message.object.get("content").?.string);
    }
    return contents;
}

pub fn expectSameInstructions(alloc: std.mem.Allocator, a: []const u8, b: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const first = try leadingSystemContents(arena_state.allocator(), a);
    const second = try leadingSystemContents(arena_state.allocator(), b);
    try std.testing.expectEqual(first.items.len, second.items.len);
    for (first.items, second.items) |x, y| try std.testing.expectEqualStrings(x, y);
}

/// The request ends with a tool result whose text ends with a rules block
/// holding `rule`, and no system message follows the instructions (D93).
pub fn expectRulesOnLastToolResult(alloc: std.mem.Allocator, body: []const u8, rule: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), body, .{});
    const prompt = parsed.object.get("prompt").?.array.items;
    var in_conversation = false;
    for (prompt) |message| {
        const is_system = std.mem.eql(u8, message.object.get("role").?.string, "system");
        if (!is_system) in_conversation = true;
        try std.testing.expect(!(is_system and in_conversation));
    }
    const last = prompt[prompt.len - 1].object;
    try std.testing.expectEqualStrings("tool", last.get("role").?.string);
    const parts = last.get("content").?.array.items;
    const output = parts[parts.len - 1].object.get("output").?.object.get("value").?.string;
    try std.testing.expect(std.mem.find(u8, output, rule) != null);
    try std.testing.expect(std.mem.endsWith(u8, output, "</scoped-rules>"));
}

/// The request ends with a tool result whose text ends with the reminder
/// line for `rules` in `scope`, and no system message follows the
/// instructions.
pub fn expectReminderOnLastToolResult(alloc: std.mem.Allocator, body: []const u8, rules: []const u8, scope: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    const prompt = parsed.object.get("prompt").?.array.items;
    var in_conversation = false;
    for (prompt) |message| {
        const is_system = std.mem.eql(u8, message.object.get("role").?.string, "system");
        if (!is_system) in_conversation = true;
        try std.testing.expect(!(is_system and in_conversation));
    }
    const last = prompt[prompt.len - 1].object;
    try std.testing.expectEqualStrings("tool", last.get("role").?.string);
    const parts = last.get("content").?.array.items;
    const output = parts[parts.len - 1].object.get("output").?.object.get("value").?.string;
    const line = try arena.print("<scoped-rules-reminder from=\"{s}\" scope=\"{s}\">The rules fx added earlier for this folder still apply.</scoped-rules-reminder>", .{ rules, scope });
    try std.testing.expect(std.mem.endsWith(u8, output, line));
}

pub fn expectGrantListsEqual(
    expected: []const PermissionGrant,
    actual: []const PermissionGrant,
) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |expected_grant, actual_grant| {
        try std.testing.expectEqualStrings(
            expected_grant.tool_name,
            actual_grant.tool_name,
        );
        try std.testing.expectEqualStrings(
            expected_grant.target_path,
            actual_grant.target_path,
        );
    }
}

/// A subagent's live authority over one tool. The tool is allowed and asks,
/// as it does for a subagent in `ask` mode, so every call reaches approval.
pub const AskingChildAuthority = struct {
    tool: []const u8,

    pub fn resolve(
        raw: *anyopaque,
        _: std.mem.Allocator,
        _: ToolCall,
        _: []const u8,
        _: []const u8,
        _: tool_dispatch.PermissionTargetKind,
    ) !runtime_deps.ResolvedLiveToolAuthority {
        const self: *@This() = @ptrCast(@alignCast(raw));
        return .{
            .authority = .{
                .generation = 1,
                .root_id = "root",
                .tools = (&self.tool)[0..1],
                .integrations = &.{},
                .rules = .{ .rules = &.{} },
                .grants = &.{},
                .permission_mode = .auto,
            },
            .decision = .ask,
        };
    }
};

/// What a subagent's approval of a call that reads an image kept, as the turn
/// reported it. The call's authority is the one for image paths, which stores
/// its grants in a branch of its own.
pub const VisionApprovalGrants = struct {
    executed: usize,
    propagated: usize,
    events: usize,
    covers_image: bool,
};

/// Runs a vision call on a real image under `decision`. `use_host_disk`, when
/// set, lets a host-side twin fill the fake host with the host's resolvers.
pub fn visionApproval(
    decision: types.ToolPermissionDecision,
    live: bool,
    use_host_disk: ?*const fn (*FakeAgentRuntimeDeps) void,
) !VisionApprovalGrants {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "photo.png",
        .data = "\x89PNG\r\n\x1a\nimage bytes",
    });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const image_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "photo.png");
    defer alloc.free(image_path);

    const calls = [_]ToolCall{toolCall(
        "child_call",
        "vision",
        "{\"paths\":[\"photo.png\"],\"focus\":\"read the image\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    if (use_host_disk) |use| use(&hooks);
    hooks.permission_decisions = &.{decision};
    var authority = AskingChildAuthority{ .tool = "vision" };
    if (live) hooks.live_tool_authority = .{ .context = &authority, .resolve_fn = AskingChildAuthority.resolve };
    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.permission_mode = .ask;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    return .{
        .executed = hooks.executed_names.items.len,
        .propagated = hooks.propagated_grants.items.len,
        .events = hooks.event_grants.items.len,
        .covers_image = permissions.sessionGrantAllowed(hooks.propagated_grants.items, "vision", image_path),
    };
}
